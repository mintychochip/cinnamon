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
CODE = ('write', {'path': 'a.py', 'content': 'x=1\n'})
LOOSEN = ('edit', {'path': 'tests/test_a.py', 'old': 'f(1) == 1', 'new': 'f(1)'})
CHECK = ('execute', {'script': 'm.verify unit test -s a.py'})
BIG = ('write', {'path': 'a.py', 'content': ''.join(f'x = {i}\n' for i in range(1, 201))})
AUTH = ('write', {'path': 'src/auth.py', 'content': 'x=1\n'})
SPREAD_CONTENT = 'import f\n' + OLD.replace('def test_b', 'def test_c():\n    pass\n\n\ndef test_b') + '# end\n'

# Each case lists the turns (each a list of (tool, args) calls or a script string), then what each turn's last result should carry.
CASES = [
    ('test and code', [[CODE, LOOSEN]], [TEST]),
    ('code in a later script', [[LOOSEN], [CODE], 'true'], ['', TEST, '']),
    ('test alone', [[LOOSEN]], ['']),
    ('new test file', [[CODE, ('write', {'path': 'tests/test_n.py', 'content': 'assert 1\n'}), ('edit', {'path': 'tests/test_n.py', 'old': 'assert 1', 'new': 'assert 2'})]], ['']),
    ('added test', [[CODE, ('edit', {'path': 'tests/test_a.py', 'old': 'def test_b', 'new': 'def test_c():\n    pass\n\n\ndef test_b'})]], ['']),
    ('tests added by a rewrite', [[CODE, ('write', {'path': 'tests/test_a.py', 'content': SPREAD_CONTENT})]], ['']),
    ('test lost in a rewrite', [[CODE, ('write', {'path': 'tests/test_a.py', 'content': ''.join(OLD.splitlines(True)[:2])})]], [TEST]),
    ('large and checked', [[BIG, CHECK], 'true'], [REVIEW, '']),
    ('large but unchecked', [[BIG]], ['']),
    ('checked later', [[BIG], [CHECK]], ['', REVIEW]),
    ('small and checked', [[CODE, CHECK]], ['']),
    ('small change by a rewrite', [[('write', {'path': 'big.py', 'content': ''.join(f'x{i} = {0 if i == 7 else i}\n' for i in range(400))}), CHECK]], ['']),
    ('sensitive and checked', [[AUTH, ('execute', {'script': 'm.verify unit test -s src/auth.py'})]], [REVIEW]),
    ('not about auth', [[('write', {'path': 'src/author.py', 'content': 'x=1\n'}), ('execute', {'script': 'm.verify unit test -s src/author.py'})]], ['']),
    ('one at a time', [[BIG, LOOSEN, CHECK], 'true', 'true'], [TEST, REVIEW, '']),
    ('failed script', [[BIG, LOOSEN, ('execute', {'script': 'm.verify unit test -s a.py\nfalse'})], 'true'], ['', TEST]),
    ('already reviewed', ['m.agent --shared --role review look', [BIG, CHECK]], ['', '']),
    ('review turned off', [[BIG, CHECK]], ['m.agent with the original request']),
    ('in a subagent', ["m.agent --shared <<'T'\nCHILD " + json.dumps([[BIG[0], BIG[1]], [CHECK[0], CHECK[1]]]) + '\nT'], ['']),
]


class Mock(Chat):
    """Plays the scripts to the main agent, and a script to a child that has one."""

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        messages = body['messages']
        task = next(str(m['content']) for m in messages if m['role'] == 'user')
        results = [str(m['content']) for m in messages if m['role'] == 'tool']
        if task == 'go':
            self.server.bodies.append(messages)
            scripts = self.server.scripts
        else:
            self.server.children.append(results)
            scripts = [json.loads(task.splitlines()[0][6:])] if task.startswith('CHILD ') else []
        turn = sum(1 for m in messages if m['role'] == 'assistant')
        if turn < len(scripts):
            spec = scripts[turn]
            if isinstance(spec, list):
                calls = [{'index': i, 'id': f'c{turn}_{i}', 'type': 'function',
                          'function': {'name': name, 'arguments': json.dumps(args)}}
                         for i, (name, args) in enumerate(spec)]
            else:
                calls = [{'index': 0, 'id': f'c{turn}', 'type': 'function',
                          'function': {'name': 'execute', 'arguments': json.dumps({'script': spec})}}]
            delta, finish = {'tool_calls': calls}, 'tool_calls'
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
                               PATH=os.environ['PATH'], CINNAMON_DECIDER='off', CINNAMON_RETRIES='0')
                    server.bodies, server.children, server.scripts = [], [], scripts
                    run = subprocess.run([binary, '--base-url', f'http://127.0.0.1:{server.server_port}/v1',
                                          '--model', 'mock-1', '-p', 'go'], env=env, cwd=root,
                                         capture_output=True, text=True, timeout=60)
                    assert run.returncode == 0, (name, run.stderr)
                    # One request per turn and one for the answer.
                    assert len(server.bodies) == len(scripts) + 1, (name, len(server.bodies))
                    turn_results = []
                    for m in server.bodies[-1]:
                        if m['role'] == 'tool':
                            turn_results[-1].append(str(m['content']))
                        elif m['role'] == 'assistant' and m.get('tool_calls'):
                            turn_results.append([])
                    results = ['\n'.join(r) for r in turn_results]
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
