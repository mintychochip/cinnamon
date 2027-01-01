#!/usr/bin/env python3
"""A passing check runs once per set of inputs, and only a pass is kept.

The check appends to a file outside the repository, so each real run is
visible and a cached pass can't fake one. A mocked local model supplies
the scripts; no real model or network service is involved.
"""
from http.server import HTTPServer
from pathlib import Path
import json
import os
import shlex
import stat
import subprocess
import sys
import tempfile
import threading

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'bench'))
from goal_evidence import Chat

NOTE = 'changed and no m.verify has passed since'
MARKER = 'cache-secret-marker'


class Recorder(Chat):
    def do_POST(self):
        body = self.rfile.read(int(self.headers['Content-Length']))
        self.server.bodies.append(json.loads(body))

        class Again:
            def read(self, n):
                return body
        self.rfile, kept = Again(), self.rfile
        try:
            super().do_POST()
        finally:
            self.rfile = kept


def main():
    binary = str(Path(sys.argv[1] if len(sys.argv) > 1 else 'zig-out/bin/cinnamon').resolve())
    with tempfile.TemporaryDirectory() as scratch, \
            HTTPServer(('127.0.0.1', 0), Recorder) as server:
        root = Path(scratch)
        repo, count, flag = root / 'repo', root / 'count', root / 'fail'
        repo.mkdir()
        counter = root / 'counter.py'
        counter.write_text(
            'import pathlib, sys\n'
            'count, flag = map(pathlib.Path, sys.argv[1:3])\n'
            "count.write_text((count.read_text() if count.exists() else '') + 'run\\n')\n"
            "print('real check output')\n"
            'sys.exit(3 if flag.exists() else 0)\n')
        env = dict(HOME=str(root), CINNAMON_CONFIG_DIR=str(root / 'config'),
                   XDG_STATE_HOME=str(root / 'state'), XDG_CACHE_HOME=str(root / 'cache'),
                   XDG_RUNTIME_DIR=str(root), PATH=os.environ['PATH'],
                   GIT_CONFIG_NOSYSTEM='1', GIT_CONFIG_GLOBAL='/dev/null',
                   CINNAMON_DECIDER='off')

        def git(cwd, *args):
            subprocess.run(['git', '-C', str(cwd), '-c', 'user.name=A',
                            '-c', 'user.email=a@example.com', *args],
                           env=env, check=True, capture_output=True)

        (repo / 'a.py').write_text('x=1\n')
        (repo / '.gitignore').write_text('ignored.txt\nout/\n__pycache__/\n')
        git(repo, 'init', '-q', '-b', 'main')
        git(repo, 'add', '-A')
        git(repo, 'commit', '-qm', 'start')
        command = 'python3 ' + ' '.join(map(shlex.quote, map(str, (counter, count, flag)))) \
            + ' ' + MARKER

        threading.Thread(target=server.serve_forever, daemon=True).start()
        server.report = 'Done.'

        def run(script, cwd=repo, **extra):
            server.calls, server.bodies, server.script = 0, [], script
            result = subprocess.run(
                [binary, '--base-url', f'http://127.0.0.1:{server.server_port}/v1',
                 '--model', 'mock-1', '-p', 'go'],
                env={**env, **extra}, cwd=cwd, capture_output=True, text=True, timeout=30)
            assert result.returncode == 0, (script, result.stderr)
            assert server.calls == 2, (script, server.calls)
            return str([m['content'] for m in server.bodies[1]['messages']
                        if m['role'] == 'tool'])

        def runs():
            return count.read_text().count('run') if count.exists() else 0

        try:
            # The first pass is real. The second script rewrites a.py with
            # the bytes it already had, so the inputs are identical: the
            # command must not run, under a new label or any other, and
            # the cached pass must still settle the unchecked edit.
            assert 'real check output' in run(f'm.verify unit {command}')
            assert runs() == 1
            text = run([('write', {'path': 'a.py', 'content': 'x=1\n'}), ('execute', {'script': f'm.verify again {command}'})])
            assert runs() == 1, text
            assert 'cached pass' in text and 'real check output' not in text, text
            assert NOTE not in text, text
            print('ok identical inputs do not rerun, and evidence still lands')

            # Anything the check could read in the tree moves the key.
            run([('write', {'path': 'a.py', 'content': 'x=2\n'}), ('execute', {'script': f'm.verify unit {command}'})])
            assert runs() == 2
            run([('write', {'path': 'new.py', 'content': 'y=1\n'}), ('execute', {'script': f'm.verify unit {command}'})])
            assert runs() == 3
            run(f"printf 'secret=1\\n' > ignored.txt\nm.verify unit {command}")
            assert runs() == 4
            run(f'CHECK_FLAVOR=other m.verify unit {command} || :')
            assert runs() == 5
            print('ok tracked, untracked, ignored and environment changes rerun')

            # The bypass reruns the plain inputs and refreshes the entry,
            # so the plain check after it is cached again.
            run(f'CINNAMON_NO_CHECK_CACHE=1 m.verify unit {command}')
            assert runs() == 6
            assert 'cached pass' in run(f'm.verify unit {command}')
            assert runs() == 6
            print('ok the bypass reruns')

            # A failure is never kept. One found through the bypass also
            # drops the stale pass, so the next plain checks really run
            # and really fail, twice.
            flag.touch()
            run(f'CINNAMON_NO_CHECK_CACHE=1 m.verify unit {command} || :')
            assert runs() == 7
            for expected in (8, 9):
                text = run(f'm.verify unit {command} || :')
                assert runs() == expected, text
                assert 'cached pass' not in text, text
            flag.unlink()
            print('ok failures never come back cached')

            # m.check goes through m.verify, so its suite is cached and
            # recorded the same way. The ignored bytecode directory is
            # seeded, the way any tree that has been tested before has it.
            suite, suite_count = root / 'suite', root / 'suite-count'
            (suite / 'tests' / '__pycache__').mkdir(parents=True)
            (suite / 'tests' / '__pycache__' / 'seed').touch()
            (suite / '.gitignore').write_text('__pycache__/\n')
            (suite / 'tests' / 'test_count.py').write_text(
                'import pathlib, unittest\n'
                'class T(unittest.TestCase):\n'
                '    def test_it(self):\n'
                f'        p = pathlib.Path({str(suite_count)!r})\n'
                "        p.write_text((p.read_text() if p.exists() else '') + 'run\\n')\n")
            git(suite, 'init', '-q', '-b', 'main')
            git(suite, 'add', '-A')
            git(suite, 'commit', '-qm', 'start')
            run('m.check', cwd=suite, CINNAMON_HARNESS='verify')
            text = run('m.check', cwd=suite, CINNAMON_HARNESS='verify')
            assert suite_count.read_text().count('run') == 1, text
            assert 'cached pass' in text, text
            print('ok m.check shares the cache')

            # Entries hold a key and a time, never output or arguments,
            # and only this user can read them.
            cache = root / 'cache' / 'cinnamon' / 'checks'
            assert stat.S_IMODE(cache.stat().st_mode) == 0o700
            entries = [p for p in cache.iterdir() if p.is_file()]
            assert entries
            for entry in entries:
                assert stat.S_IMODE(entry.stat().st_mode) == 0o600, entry
                assert MARKER not in entry.name + entry.read_text()
                assert 'real check output' not in entry.read_text()
            print('ok entries are private and hold no output')
        finally:
            server.shutdown()


if __name__ == '__main__':
    main()
