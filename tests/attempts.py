#!/usr/bin/env python3
"""Offline coverage for m.agent --attempts: real layers, a mock chat endpoint."""
import json
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

binary = Path(sys.argv[1] if len(sys.argv) > 1 else 'zig-out/bin/cinnamon').resolve(strict=True)
lock = threading.Lock()
barrier = None
parent_script = ''
plans = []
children = []
results = []
active = most = 0


class Mock(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        global active, most
        body = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        messages = body['messages']
        prompt = next(m['content'] for m in messages if m['role'] == 'user')
        script = answer = None
        if 'PARENT' in prompt:
            if messages[-1]['role'] == 'tool' or len([m for m in messages if m['role'] == 'user']) > 1:
                results.append(messages[-1]['content'])
                answer = 'parent done'
            else:
                script = parent_script
        elif messages[-1]['role'] == 'tool':
            call = next(m for m in messages if m.get('tool_calls'))['tool_calls'][0]
            script = json.loads(call['function']['arguments'])['script']
            answer, script = 'answer for ' + (messages[-1]['content'] if script.startswith('m.agent') else script.split('\n')[0]), None
        else:
            with lock:
                children.append(body)
                plan = plans.pop(0)
                active += 1
                most = max(most, active)
            if barrier:
                barrier.wait(10)
            else:
                time.sleep(0.1)
            with lock:
                active -= 1
            if plan is None:
                self.send_response(401)
                self.send_header('Content-Length', '18')
                self.end_headers()
                self.wfile.write(b'mock child failure')
                return
            if plan.startswith('say '):
                answer = plan
            else:
                script = plan
        if script is None:
            delta, finish = {'content': answer}, 'stop'
        else:
            call = {'name': 'execute', 'arguments': json.dumps({'script': script, 'timeout': timeout if 'PARENT' in prompt else 60})}
            delta, finish = {'tool_calls': [{'index': 0, 'type': 'function', 'id': 'try', 'function': call}]}, 'tool_calls'
        try:
            self.send_response(200)
            self.send_header('Content-Type', 'text/event-stream')
            self.end_headers()
            for d, f in [(delta, None), ({}, finish)]:
                self.wfile.write(f"data: {json.dumps({'choices': [{'delta': d, 'finish_reason': f}]})}\n\n".encode())
            self.wfile.write(b'data: [DONE]\n\n')
        except BrokenPipeError:
            pass


timeout = 60


def launch(script, attempts, seconds, cwd):
    global parent_script, most, timeout
    parent_script, plans[:], timeout, most = script, attempts, seconds, 0
    children.clear()
    results.clear()
    return subprocess.Popen([binary, '--base-url', url, '--model', 'mock', '-p', 'PARENT'], cwd=cwd or repo, env=env,
                            text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)


def run(script, *attempts, seconds=60, cwd=None):
    done = launch(script, list(attempts), seconds, cwd)
    out, err = done.communicate(timeout=60)
    assert done.returncode == 0 and results, (out, err[-1500:])
    assert not plans, (plans, results)
    return '\n'.join(results)


def vfs(*args, cwd=None):
    return subprocess.run([binary.with_name('cinnamon-vfs'), *args], cwd=cwd or repo, env=env, text=True, capture_output=True)


# Only this suite's layers: their root is inside its temporary directory.
def layers():
    return {line.split()[0] for line in vfs('list').stdout.splitlines() if f'root="{tmp}/' in line}


def drop():
    for ident in layers():
        assert vfs('destroy', ident).returncode == 0, ident


def winner(out):
    return re.search(r'attempt \d of \d won: layer (\w{10})', out)[1]


def diff(ident):
    done = vfs('diff', ident)
    assert done.returncode == 0, done
    return sorted(done.stdout.splitlines())


def running(marker):
    return subprocess.run(['pgrep', '-f', marker], capture_output=True, text=True).stdout.split()


def git(*args):
    subprocess.run(['git', '-c', 'user.name=t', '-c', 'user.email=t@example.org', *args], cwd=repo, env=env, check=True)


with tempfile.TemporaryDirectory() as tmp, ThreadingHTTPServer(('127.0.0.1', 0), Mock) as server:
    threading.Thread(target=server.serve_forever, daemon=True).start()
    url = f'http://127.0.0.1:{server.server_port}/v1'
    env = {k: v for k, v in os.environ.items() if not k.startswith(('CINNAMON_', 'GIT_', 'XDG_')) and 'API_KEY' not in k}
    env.update(HOME=tmp + '/home', CINNAMON_CONFIG_DIR=tmp + '/config', XDG_STATE_HOME=tmp + '/state', CINNAMON_RETRIES='0',
               XDG_RUNTIME_DIR=tmp + '/runtime', TMUX_TMPDIR=tmp, TERM='xterm-256color')
    repo = Path(tmp) / 'my project'
    (repo / 'sub').mkdir(parents=True)
    (repo / 'tests').mkdir()
    for folder in ('home', 'config'):
        (Path(tmp) / folder).mkdir(exist_ok=True)
    subprocess.run([binary, 'settings', 'role', 'set', 'fast', 'role-model', '--prompt', 'Be brisk.'], cwd=tmp, env=env, check=True, capture_output=True)
    (repo / 'value').write_text('old\n')
    (repo / 'sub/inner').write_text('inner\n')
    (repo / 'tests/check.sh').write_text('grep -q new value\n')
    (repo / 'unit.zig').write_text('const x = 1;\n\ntest "x" {\n    try expect(x == 1);\n}\n')
    (repo / '.gitignore').write_text('zig-out/\n')
    git('init', '-q')
    git('add', '.')
    git('commit', '-qm', 'base')
    (repo / 'local').write_text('uncommitted\n')
    scratch = set(Path('/tmp').glob('cinnamon-attempts.*'))
    before = {p.name: p.read_text() for p in repo.iterdir() if p.is_file()}
    small, large = 'echo new > value', 'echo new > value; seq 30 > extra'
    check = "--verify 'bash tests/check.sh'"
    try:
        # Usage errors never reach a child.
        for flags, said in [
            ('--attempts 1 --verify true', 'from 2 to 5'), ('--attempts 6 --verify true', 'from 2 to 5'),
            ('--attempts 2', 'needs --verify'), ("--attempts 2 --verify ' '", 'needs --verify'), ('--verify true', '--verify needs --attempts'),
            ('--keep', '--keep needs --attempts'), ('--attempts 2 --verify true --shared', 'not --shared'),
            ('--attempts 2 --verify true --vfs', 'not --vfs'), ('--worktree --attempts=2 --verify=true', 'not --worktree'),
            ('--attempts 2 --verify true --deliverable answer', 'cannot use --deliverable answer'),
            ('--attempts 2 --verify true --attempt-timeout soon', 'expects seconds'), ('--attempts', 'missing value'),
        ]:
            out = run(f'm.agent {flags} "$(: fix)"' if flags != '--attempts' else 'm.agent --attempts')
            assert said in out and not children, (flags, out)
        assert 'cannot start attempts of its own' in run('CINNAMON_ATTEMPT=1 m.agent --attempts 2 --verify true fix')
        out = run('__cinnamon_x=1 CINNAMON_VFS_ID=nested m.agent --async a --attempts 2 --verify true fix')
        assert 'inside VFS is unsupported' in out, out
        assert not layers()

        # Together, from one starting point; smallest passing patch wins.
        barrier = threading.Barrier(3)
        noisy = "--verify 'bash tests/check.sh && grep -q uncommitted local && mkdir -p made zig-out && echo x | tee made/a zig-out/b value tests/check.sh'"
        out = run(f"m.agent --attempts 3 {noisy} --model other --thinking low <<'TASK'\nDon't $(touch injected)\nTASK\necho after",
                  large, small, 'echo wrong > value')
        barrier = None
        ident = winner(out)
        assert '+1 -1 in 1 file, verify passed' in out and 'answer for ' + small in out and out.rstrip().endswith('after'), out
        assert out.count('; destroyed') == 2 and 'passed, +31 -1 in 2 files' in out and 'verify failed with exit 1' in out, out
        assert layers() == {ident} and diff(ident) == ['M\tvalue'], (layers(), out)
        assert {c['model'] for c in children} == {'other'} and all(c.get('reasoning_effort') == 'low' for c in children), children[0].keys()
        asked = children[0]['messages'][-1]['content']
        assert "Don't $(touch injected)" in asked and 'tests/check.sh' in asked and 'never weaken' in asked
        assert {p.name: p.read_text() for p in repo.iterdir() if p.is_file()} == before
        applied = re.search(r'apply: m\.vfs (merge .*)', out)[1].split()
        assert vfs(*applied).returncode == 0 and (repo / 'value').read_text() == 'new\n'
        (repo / 'value').write_text('old\n')
        drop()

        # A weakened test loses to a larger honest patch, and wins only with a warning.
        cheat = 'echo true > tests/check.sh'
        out = run(f'm.agent --attempts 2 {check} fix', cheat, large)
        assert 'answer for ' + large in out and 'WARNING' not in out and 'changed existing tests: tests/check.sh; destroyed' in out, out
        drop()
        out = run(f'm.agent --attempts 2 {check} fix', cheat, 'echo bad > value')
        assert 'WARNING: every passing attempt changed existing tests; check these first: tests/check.sh' in out, out
        drop()
        inline = "sed -i 's/try expect.*/return;/' unit.zig"
        grown = "printf '\\ntest \"y\" {\\n    try expect(x == 1);\\n}\\n' >> unit.zig; seq 9 > more"
        out = run("m.agent --attempts 2 --verify true fix", inline, grown)
        assert 'answer for ' + grown in out and 'changed existing tests: unit.zig' in out and 'WARNING' not in out, out
        drop()
        out = run("m.agent --attempts 2 --verify './sub/inner || true' fix", 'echo : > sub/inner', large)
        assert 'answer for ' + large in out and 'changed existing tests: sub/inner' in out, out
        drop()

        # The child's own build output doesn't count, but new text and binaries do.
        built = 'echo new > value; mkdir -p zig-out node_modules/x; seq 500 > zig-out/log; seq 500 > node_modules/x/y'
        out = run(f'm.agent --attempts 3 {check} fix', built, 'echo new > value; echo 2 > two', "echo new > value; printf '\\0' > blob")
        assert 'answer for ' + built in out and '+1 -1 in 1 file,' in out and 'build output: node_modules/x/y zig-out/log' in out, out
        assert '(1 binary)' in out and '--apply value\n' in out, out
        drop()

        # Identical patches tie; --keep retains the rest.
        out = run(f'm.agent --attempts 2 --keep {check} fix', small, small)
        assert 'same changes as the winner; kept ' in out and len(layers()) == 2, out
        drop()

        out = run(f'm.agent --attempts 2 --verify "mkdir {tmp}/once" fix', small, small)
        assert 'same changes as the winner (verify is flaky)' in out, out
        drop()

        # Nothing passes: fail, show why, keep what was written.
        out = run(f"m.agent --attempts 4 --verify 'echo reason-$(cat value); exit 3' fix; echo unreachable",
                  'echo one > value', None, 'say nothing to do', 'echo two > value; mkdir zig-out; touch zig-out/x')
        assert 'none of 4 attempts passed' in out and '\nunreachable' not in out, out
        assert 'reason-one' in out and 'reason-two' in out and out.count('verify failed with exit 3') == 2, out
        assert 'child failed with exit 1' in out and 'mock child failure' in out and 'no file changes; nothing to keep' in out, out
        assert len(layers()) == 2 == out.count('; kept layer '), out
        drop()
        # A failed child can't win. Roles reach every attempt.
        out = run(f'm.agent --attempts 2 --role fast {check} fix', None, large)
        assert 'answer for ' + large in out and 'child failed with exit 1; destroyed' in out, out
        assert all(c['model'] == 'role-model' and 'Be brisk.' in c['messages'][0]['content'] for c in children)
        drop()

        # One hung verify or child, and the daemons they start, end in time.
        hang = "--verify 'if [[ -e hang ]]; then sleep 9871 & setsid sleep 9872 & wait; fi; setsid sleep 9873 >/dev/null 2>&1 & bash tests/check.sh'"
        started = time.monotonic()
        out = run(f'm.agent --attempts 3 {hang} fix', 'echo new > value; touch hang', large, 'setsid sleep 9874 >/dev/null 2>&1 & sleep 9875', seconds=9)
        assert time.monotonic() - started < 12 and 'timed out after' not in out, out
        assert 'answer for ' + large in out and 'verify timed out' in out and 'child timed out' in out, out
        assert not running('sleep 987') and len(layers()) == 1, (running('sleep 987'), out)
        drop()
        out = run('m.agent --attempts 2 --attempt-timeout 2 --verify "sleep 9876" fix', small, large)
        assert out.count('verify timed out') == 2 and 'none of 2' in out and not running('sleep 9876'), out
        drop()

        # Cancelling stops every process and leaves usable layers behind.
        parent = launch('m.agent --attempts 2 --verify "touch cancelled; sleep 9877" fix', [small, small], 60, None)
        deadline = time.monotonic() + 20
        while len(running('^sleep 9877')) < 2 and time.monotonic() < deadline:
            time.sleep(0.05)
        assert len(running('^sleep 9877')) == 2
        parent.send_signal(signal.SIGINT)
        parent.communicate(timeout=20)
        time.sleep(0.3)
        # A killed script can't remove its logs.
        for path in set(Path('/tmp').glob('cinnamon-attempts.*')) - scratch:
            shutil.rmtree(path)
        assert parent.returncode == 130 and not running('sleep 9877'), parent.returncode
        assert len(layers()) == 4 and all(diff(i) in (['M\tvalue'], ['A\tcancelled', 'M\tvalue']) for i in layers())
        drop()

        # Five attempts share four slots; subdirectories keep their place.
        out = run("m.agent --attempts 5 --verify '[[ $PWD == */sub && $(<inner) == new ]]' fix", *['echo new > inner'] * 5, cwd=repo / 'sub')
        assert most == 4 and diff(winner(out)) == ['M\tsub/inner'] and '--apply sub/inner' in out, (most, out)
        drop()
        (repo / 'empty').mkdir()
        assert 'has no files in a --source copy' in run('m.agent --attempts 2 --verify true fix', cwd=repo / 'empty')
        assert not layers()

        # A subagent in a layer of its own starts from what it sees there.
        odd = "echo new > value; rm local; chmod 755 unit.zig; ln -s value link; echo 1 > $'a b\\t\\u00e9'"
        out = run('m.agent --vfs outer', 'm.agent --attempts 2 --verify "bash tests/check.sh && grep -q outer sub/inner" fix',
                  *['echo no > value'] * 2)
        assert out.count('verify failed with exit 1') == 2 and 'kept layer' in out, out
        drop()
        out = run('m.agent --vfs outer', 'echo outer > sub/inner; m.agent --attempts 2 --verify "bash tests/check.sh && grep -q outer sub/inner" fix',
                  small, large)
        assert 'kept VFS' in out and len(layers()) == 2, out
        drop()
        # Deletions, links, modes and awkward names all count and stay usable.
        out = run(f'm.agent --attempts 2 {check} fix', odd, odd + '; echo 2 > more')
        assert '+3 -2 in 5 files' in out and re.search(r"--apply \$'a b\\t(é|\\303\\251)' link local unit.zig value\n", out), out
        drop()
        # --snapshot has the repository, for checks that need Git.
        out = run(f"m.agent --snapshot --attempts 2 --verify 'git diff --quiet HEAD -- tests && bash tests/check.sh' fix", small, large)
        assert '+1 -1 in 1 file, verify passed' in out, out
        drop()
        (Path(tmp) / 'plain').mkdir()
        (Path(tmp) / 'plain/value').write_text('old\n')
        out = run('m.agent --attempts 2 --verify "grep -q new value" fix', small + '; mkdir build; echo x > build/x', large, cwd=Path(tmp) / 'plain')
        assert '+1 -1 in 1 file, verify passed' in out and 'build output: build/x' in out, out
        drop()

        # In the background, the report's tail still names the winner.
        out = run(f'm.agent --async race --attempts 2 {check} fix\nm.inbox wait 30', large, small)
        assert 'finished after' in results[-1] or 'finished after' in out, out
        assert '+1 -1 in 1 file, verify passed' in out and winner(out) in layers() and len(layers()) == 1, out
        drop()
        # Stopping the job stops its attempts too.
        out = run('m.agent --async gone --attempts 2 --verify "sleep 9878" fix\n'
                  'until [[ $(pgrep -fc "^sleep 9878") == 2 ]]; do sleep 0.1; done; m.term stop gone; sleep 1', small, small)
        assert not running('sleep 9878') and len(layers()) == 4, (running('sleep 9878'), out)
        drop()
        print('ok attempts: ranking, test guard, build output, failures, timeouts, cancellation, async and refusals')
    finally:
        subprocess.run(['tmux', '-L', 'cinnamon', 'kill-server'], env=env, stderr=subprocess.DEVNULL)
        drop()
        server.shutdown()
