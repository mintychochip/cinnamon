#!/usr/bin/env python3
"""Changed tests and risky edits earn one note each, at no extra request."""
from http.server import ThreadingHTTPServer
from pathlib import Path
import json
import os
import subprocess
import sys
import tempfile
import threading

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'bench'))
from goal_evidence import Chat

TEST = 'lines in an existing test file'
REVIEW = 'Consider a review with fresh eyes'
OLD = 'def test_a():\n    assert f(1) == 1\n\n\ndef test_b():\n    assert f(2) == 2\n'
CODE = 'm.write a.py <<< x=1\n'
LOOSEN = "m.edit tests/test_a.py 'f(1) == 1' 'f(1)'\n"
CHECK = '\nm.verify unit test -s a.py'
BIG = "m.write a.py <<< \"$(seq 200 | sed 's/^/x = /')\"\n"
AUTH = 'm.write src/auth.py <<< x=1\n'
SPREAD = """import sys
s = open('tests/test_a.py').read()
sys.stdout.write('import f\\n' + s.replace('def test_b', 'def test_c():\\n    pass\\n\\n\\ndef test_b') + '# end\\n')"""

# Each case lists the scripts, then what each result should carry.
CASES = [
    ('test and code', [CODE + LOOSEN], [TEST]),
    ('code in a later script', [LOOSEN, CODE, 'true'], ['', TEST, '']),
    ('test alone', [LOOSEN], ['']),
    ('new test file', [CODE + "m.write tests/test_n.py <<< 'assert 1'\nm.edit tests/test_n.py 'assert 1' 'assert 2'"], ['']),
    ('added test', [CODE + "m.edit tests/test_a.py 'def test_b' $'def test_c():\\n    pass\\n\\n\\ndef test_b'"], ['']),
    ('tests added by a rewrite', [CODE + f'new=$(python3 -c "{SPREAD}")\nm.write tests/test_a.py <<<"$new"'], ['']),
    ('test lost in a rewrite', [CODE + 'm.write tests/test_a.py <<< "$(head -2 tests/test_a.py)"'], [TEST]),
    ('from a subfolder', [CODE + "cd tests\nm.edit test_a.py 'f(1) == 1' 'f(1)'"], [TEST]),
    ('large and checked', [BIG + CHECK, 'true'], [REVIEW, '']),
    ('large but unchecked', [BIG], ['']),
    ('checked later', [BIG, CHECK], ['', REVIEW]),
    ('small and checked', [CODE + CHECK], ['']),
    ('small change by a rewrite', ["sed -n p big.py | sed 's/= 7$/= 0/' > new\nm.write big.py < new\nm.verify unit test -s big.py"], ['']),
    ('sensitive and checked', [AUTH + 'm.verify unit test -s src/auth.py'], [REVIEW]),
    ('not about auth', ['m.write src/author.py <<< x=1\nm.verify unit test -s src/author.py'], ['']),
    ('one at a time', [BIG + LOOSEN + CHECK, 'true', 'true'], [TEST, REVIEW, '']),
    ('failed script', [BIG + LOOSEN + CHECK + '\nfalse', 'true'], ['', TEST]),
    ('already reviewed', ['m.agent --shared --role review look', BIG + CHECK], ['', '']),
    ('review turned off', [BIG + CHECK], ['m.agent with the original request']),
    ('in a subagent', ["m.agent --shared <<'T'\nCHILD " + json.dumps(BIG + CHECK) + '\nT'], ['']),
]


class Mock(Chat):
    """Plays the scripts to the main agent, and a script to a child that has one."""

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        messages = body['messages']
        task = next(str(m['content']) for m in messages if m['role'] == 'user')
        results = [str(m['content']) for m in messages if m['role'] == 'tool']
        if task == 'go':
            self.server.bodies.append(results)
            scripts = self.server.scripts
        else:
            self.server.children.append(results)
            scripts = [json.loads(task.splitlines()[0][6:])] if task.startswith('CHILD ') else []
        if len(results) < len(scripts):
            call = {'name': 'execute', 'arguments': json.dumps({'script': scripts[len(results)]})}
            delta = {'tool_calls': [{'index': 0, 'id': f'c{len(results)}', 'type': 'function', 'function': call}]}
            finish = 'tool_calls'
        else:
            delta, finish = {'content': 'Done.'}, 'stop'
        events = [{'choices': [{'delta': delta, 'finish_reason': None}]}, {'choices': [{'delta': {}, 'finish_reason': finish}]}]
        self.respond((''.join(f'data: {json.dumps(e)}\n\n' for e in events) + 'data: [DONE]\n\n').encode(), 'text/event-stream')


def main():
    binary = str(Path(sys.argv[1] if len(sys.argv) > 1 else 'zig-out/bin/cinnamon').resolve())
    with ThreadingHTTPServer(('127.0.0.1', 0), Mock) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            for name, scripts, wanted in CASES:
                with tempfile.TemporaryDirectory() as tmp:
                    # The folders above a project say nothing about its files.
                    root = Path(tmp) / 'tests' / 'auth'
                    (root / 'tests').mkdir(parents=True)
                    (root / 'tests/test_a.py').write_text(OLD)
                    (root / 'big.py').write_text(''.join(f'x{i} = {i}\n' for i in range(400)))
                    roles = {'review': None if name == 'review turned off' else {'model': 'mock-1'}}
                    (Path(tmp) / 'settings.json').write_text(json.dumps({'roles': roles}))
                    env = dict(HOME=tmp, CINNAMON_CONFIG_DIR=tmp, XDG_STATE_HOME=tmp, XDG_RUNTIME_DIR=tmp,
                               PATH=os.environ['PATH'], LAYA_API_BASE='http://127.0.0.1:9', CINNAMON_RETRIES='0')
                    server.bodies, server.children, server.scripts = [], [], scripts
                    run = subprocess.run([binary, '--base-url', f'http://127.0.0.1:{server.server_port}/v1',
                                          '--model', 'mock-1', '-p', 'go'], env=env, cwd=root,
                                         capture_output=True, text=True, timeout=60)
                    assert run.returncode == 0, (name, run.stderr)
                    # One request per script and one for the answer.
                    assert len(server.bodies) == len(scripts) + 1, (name, len(server.bodies))
                    results = server.bodies[-1]
                    assert len(results) == len(wanted), (name, results)
                    for text, want in zip(results, wanted):
                        assert text.count(TEST) + text.count(REVIEW) == bool(want) and want in text, (name, want, results)
                        assert 'touched\t' not in text, (name, results)
                    if name in ('already reviewed', 'in a subagent'):
                        assert server.children, (name, results)
                        assert REVIEW not in str(server.children), (name, server.children)
                    print('ok', name)
        finally:
            server.shutdown()


if __name__ == '__main__':
    main()
