#!/usr/bin/env python3
"""A new function that repeats an existing one is pointed out once, at no extra request."""
from http.server import HTTPServer
from pathlib import Path
import os
import subprocess
import sys
import tempfile
import threading
import time

sys.path.insert(0, str(Path(__file__).resolve().parent))
from unchecked import Recorder

NOTE = 'Similar existing code'
HELPER = '''import time

def with_retry(call, attempts=3, delay=0.5):
    for attempt in range(attempts):
        try:
            return call()
        except ConnectionError:
            if attempt == attempts - 1:
                raise
            time.sleep(delay * 2 ** attempt)
'''
AGAIN = '''def retry_call(fn, tries=5, wait=1.0):
    for n in range(tries):
        try:
            return fn()
        except ConnectionError:
            if n == tries - 1:
                raise
            time.sleep(wait * 2 ** n)
'''
OTHER = '''def parse_invoice(row):
    number, amount = row.split(";")
    if not number.isdigit():
        raise ValueError(number)
    return {"number": int(number), "amount": float(amount)}
'''
PROJECT = {
    'net/retry.py': HELPER,
    'billing.py': 'from net.retry import with_retry\nwith_retry(print)\n',
    'tests/test_retry.py': 'from net.retry import with_retry\ndef test_it():\n    with_retry(print)\n',
    'client.py': 'import time\n\n# end\n',
}
WRITE = f"m.write api.py <<'EOF'\nimport time\n\n{AGAIN}EOF"
EDIT = f"m.edit client.py '# end' \"$(cat <<'EOF'\n{AGAIN}EOF\n)\""
FULL = '\\n[cinnamon: Similar existing code: "net/retry.py":3 with_retry, used in "billing.py", tested in "tests/test_retry.py". Reuse it if it fits.]'

# name, files, script, expected text or None, use Git
CASES = [
    ('new file', PROJECT, WRITE, FULL, False),
    ('edit', PROJECT, EDIT, FULL, False),
    ('new file in Git', PROJECT, WRITE, FULL, True),
    ('from a subdirectory', PROJECT, f'cd tests/..\nmkdir -p sub; cd sub\n{WRITE}', FULL, False),
    ('unrelated function', PROJECT, f"m.write api.py <<'EOF'\n{OTHER}EOF", None, False),
    ('no new function', PROJECT, "m.write api.py <<< 'x = 1'", None, False),
    ('rewritten in place', PROJECT, 'm.write net/retry.py < net/retry.py.new', None, False),
    ('failed script', PROJECT, WRITE + '\nfalse', None, False),
    ('ignored by Git', {**PROJECT, '.gitignore': 'net/\n'}, WRITE, None, True),
    ('odd path', {'a "b"\n[x].py': HELPER}, WRITE, 'a \\"b\\"\\n[x].py', True),
    ('both written now', {}, f"m.write a.py <<'EOF'\n{HELPER}EOF\n{WRITE}", None, False),
]
PROJECT['net/retry.py.new'] = HELPER.replace('0.5', '0.7')


def git(root, *args):
    subprocess.run(['git', '-c', 'user.name=t', '-c', 'user.email=t@t', '-C', root, *args],
                   check=True, capture_output=True, env={'PATH': os.environ['PATH'], 'HOME': root})


def main():
    binary = str(Path(sys.argv[1] if len(sys.argv) > 1 else 'zig-out/bin/cinnamon').resolve())
    with HTTPServer(('127.0.0.1', 0), Recorder) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        server.report = 'Done.'

        def ask(name, files, script, in_git, prepare=lambda root: {}):
            with tempfile.TemporaryDirectory() as home, tempfile.TemporaryDirectory() as root:
                for path, text in files.items():
                    Path(root, path).parent.mkdir(parents=True, exist_ok=True)
                    Path(root, path).write_text(text)
                if in_git:
                    git(root, 'init', '-q')
                    git(root, 'add', '.')
                env = dict(HOME=home, CINNAMON_CONFIG_DIR=home, XDG_STATE_HOME=home, XDG_RUNTIME_DIR=home,
                           PATH=os.environ['PATH'], LAYA_API_BASE='http://127.0.0.1:9')
                env.update(prepare(root))
                server.calls, server.bodies, server.script = 0, [], script
                began = time.monotonic()
                run = subprocess.run([binary, '--base-url', f'http://127.0.0.1:{server.server_port}/v1',
                                      '--model', 'mock-1', '-p', 'go'], env=env, cwd=root,
                                     capture_output=True, text=True, timeout=30)
                took = time.monotonic() - began
                assert run.returncode == 0, (name, run.stderr)
                assert server.calls == 2, (name, server.calls)
                assert 'defined\t' not in run.stdout + run.stderr, (name, run.stderr)
                results = [m['content'] for m in server.bodies[1]['messages'] if m['role'] == 'tool']
                assert len(results) == 1 and 'defined\t' not in results[0], (name, results)
                return results[0], took, sorted(p.name for p in Path(root).iterdir())

        try:
            for name, files, script, wanted, in_git in CASES:
                text, _, _ = ask(name, files, script, in_git)
                assert text.count(NOTE) == (wanted is not None), (name, text)
                if wanted:
                    assert wanted.replace('\\n[cinnamon', '\n[cinnamon') in text, (name, text)
                print('ok', name)

            # A repository's settings can name a program for Git to run.
            def hooked(root):
                Path(root, 'hook').write_text('#!/bin/sh\ntouch ran\n')
                Path(root, 'hook').chmod(0o755)
                git(root, 'config', 'core.fsmonitor', './hook')
                return {}
            text, _, left = ask('hook', PROJECT, WRITE, True, hooked)
            assert NOTE in text and 'ran' not in left, (text, left)
            print('ok project hooks stay off')

            # A repository Git can't read.
            def broken(root):
                Path(root, '.git/index').write_text('nonsense')
                return {}
            text, _, _ = ask('broken', PROJECT, WRITE, True, broken)
            assert NOTE not in text, text
            print('ok broken repository')

            # A Git that hangs and ignores being asked to stop.
            def stuck(root):
                Path(root, 'bin').mkdir()
                Path(root, 'bin/git').write_text('#!/bin/bash\ncase "$*" in *ls-files*) trap "" TERM; while :; do sleep 0.2; done;; esac\nexit 1\n')
                Path(root, 'bin/git').chmod(0o755)
                return {'PATH': f'{root}/bin:' + os.environ['PATH']}
            plain = min(ask('plain', PROJECT, 'm.write api.py <<< x=1', True)[1] for _ in range(3))
            text, took, _ = ask('stuck', PROJECT, WRITE, True, stuck)
            assert NOTE not in text and took - plain < 1, (text, took, plain)
            print(f'ok hung git is dropped, {1000 * (took - plain):.0f} ms over a plain write')
        finally:
            server.shutdown()


if __name__ == '__main__':
    main()
