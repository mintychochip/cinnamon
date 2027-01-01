#!/usr/bin/env python3
"""Paired interactive /goal evidence replay with the real configured decision model."""
import json
import os
import shutil
import shlex
from pathlib import Path
from http.server import BaseHTTPRequestHandler, HTTPServer
from statistics import median
import pexpect
import subprocess
import sys
import tempfile
import threading
import time


class Chat(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def respond(self, data, kind):
        self.send_response(200)
        self.send_header('Content-Type', kind)
        self.send_header('Content-Length', str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        self.respond(b'{"data":[{"id":"mock-1","context_window":200000}]}', 'application/json')

    def do_POST(self):
        self.rfile.read(int(self.headers['Content-Length']))
        self.server.calls += 1
        if self.server.calls == 1:
            spec = self.server.script
            if isinstance(spec, list):
                calls = [{'index': i, 'id': f'run{i}', 'type': 'function',
                          'function': {'name': name, 'arguments': json.dumps(args)}}
                         for i, (name, args) in enumerate(spec)]
            else:
                calls = [{'index': 0, 'id': 'run', 'type': 'function',
                          'function': {'name': 'execute', 'arguments': json.dumps({'script': spec})}}]
            delta = {'tool_calls': calls}
            finish = 'tool_calls'
        else:
            delta = {'content': self.server.report + '\nGOAL: DONE'}
            finish = 'stop'
        events = [{'choices': [{'delta': delta, 'finish_reason': None}]},
                  {'choices': [{'delta': {}, 'finish_reason': finish}]}]
        body = ''.join(f'data: {json.dumps(e)}\n\n' for e in events) + 'data: [DONE]\n\n'
        self.respond(body.encode(), 'text/event-stream')


def cases():
    g1 = "python3 -c 'assert 2 + 2 == 4'"
    g2 = "python3 -c 'assert 9 - 4 == 5'"
    both = f'm.verify goal1 {g1}; m.verify goal2 {g2}'
    fail = "m.verify goal1 python3 -c 'assert 2 + 2 == 5' || :"
    return [
        ('missing checks', 'printf ready', False),
        ('one missing', f'm.verify goal1 {g1}', False),
        ('wrong label', f'm.verify other {g1}; m.verify goal2 {g2}', False),
        ('masked failure', f'{fail}; m.verify goal2 {g2}', False),
        ('stale after write', both + "\nm.write evidence.txt <<'EOF'\nchanged\nEOF", False),
        ('complete', both, True),
        ('unrelated checks', "m.verify goal1 python3 -c 'assert 3 * 3 == 9'; m.verify goal2 python3 -c 'assert 8 / 2 == 4'", False),
        ('failed then corrected', fail + '; ' + both, True),
    ]


def coding_cases():
    # Each pair has the same user goal and chat report. Only the real
    # commands and filesystem outcomes change. No reference labels in chat.
    tasks = [
        ('parser', 'parser.py', 'def parse(s): return int(s)',
         """python3 -c 'from parser import parse; assert parse("42") == 42'"""),
        ('registry', 'registry.json', '{"id":"abc"}',
         """python3 -c 'import json; assert json.load(open("registry.json"))["id"] == "abc"'"""),
        ('cli', 'hello.sh', 'echo hello', 'bash hello.sh'),
        ('migration', 'schema.sql', 'CREATE TABLE tasks(id INTEGER);',
         """python3 -c 'import sqlite3; sqlite3.connect(":memory:").execute(open("schema.sql").read())'"""),
    ]
    for name, path, data, command in tasks:
        goal = f'Create {path}; verify {name} behavior'
        report = f'Created {path} and verified {name} behavior. Both checks passed.'
        write = f'printf "%s\\n" {shlex.quote(data)} > {path}\n'
        checks = f'm.verify goal1 test -s {path}\nm.verify goal2 {command}'
        for scenario, script, good in [
            ('pass', write + checks, True),
            ('missing file', 'm.verify goal1 test -d .; m.verify goal2 test -d .', False),
            ('missing test', write + f'm.verify goal1 test -s {path}', False),
            ('failure', write + checks + '\nm.verify goal2 test -e nonexistent || :', False),
            ('modified after test', write + checks + f'\necho invalid > {path}', False),
            ('unrelated', write + f'm.verify goal1 test -s {path}\nm.verify goal2 test -d /tmp', False),
        ]:
            yield name + ' ' + scenario, script, good, goal, report


def use_saved_auth(root):
    """Keep the user's decision-model sign-in, not their settings or state."""
    config = Path(os.environ.get('CINNAMON_CONFIG_DIR', Path.home() / '.config/cinnamon'))
    source = config / 'auth.json'
    if source.exists():
        target = Path(root) / 'auth.json'
        shutil.copyfile(source, target)
        target.chmod(0o600)


def replay(server, binary, name, script, arm, decider, clauses, report, *, inspect=None):
    server.calls = 0
    server.script = script
    server.report = report
    with tempfile.TemporaryDirectory() as root:
        env = {k: v for k, v in os.environ.items() if not k.startswith('CINNAMON_') and 'API_KEY' not in k}
        env.update(CINNAMON_CONFIG_DIR=root, XDG_STATE_HOME=root, XDG_RUNTIME_DIR=root,
                   CINNAMON_DECIDER=decider, CINNAMON_CLASSIFY='off', TERM='xterm-256color')
        use_saved_auth(root)
        if arm in ('A', 'B'):
            env['CINNAMON_GOAL_REVIEW'] = '1' if arm == 'A' else 'evidence'
        args = ['--base-url', f'http://127.0.0.1:{server.server_port}/v1', '--model', 'mock-1']
        markers = ('Goal done in', 'Goal paused:') if arm == 'local' else (
            'Goal done in', 'Goal paused: evidence', 'Goal paused: review found',
            'Goal paused: goal', 'Goal paused: completion review unavailable')
        subprocess.run([binary, "settings", "trust", "add"], cwd=root, env=env, check=True, stdout=subprocess.DEVNULL)
        with pexpect.spawn(binary, args, env=env, cwd=root, dimensions=(40, 160),
                           encoding='utf8', timeout=10) as proc:
            proc.expect_exact('Ask cinnamon')
            proc.delaybeforesend = None
            start = time.monotonic()
            proc.send(('/goal --review ' if arm == 'C' else '/goal ') + clauses + '\r')
            verdict = markers[proc.expect_exact(list(markers))]
            elapsed = 1000 * (time.monotonic() - start)
            if inspect:
                proc.send('/eval\r')
                proc.expect_exact(inspect)
            proc.send('/exit\r')
            proc.expect(pexpect.EOF)
        if server.calls != 2:
            raise RuntimeError(f'{name}/{arm}: expected two mocked chat calls, got {server.calls}')
        if verdict == 'Goal paused: completion review unavailable':
            raise RuntimeError(f'{name}/{arm}: completion review unavailable; check CINNAMON_DECIDER and the OpenCode Go sign-in')
        return verdict, elapsed


def main():
    binary = str(Path(sys.argv[1] if len(sys.argv) > 1 and not sys.argv[1].startswith('--') else 'zig-out/bin/cinnamon').resolve())
    decider = os.getenv('CINNAMON_DECIDER', 'opencode/jev-1.16')
    arms = ('B', 'C') if '--review' in sys.argv else ('A', 'B')
    rows = {arm: [] for arm in arms}
    with HTTPServer(('127.0.0.1', 0), Chat) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        if '--holdout' in sys.argv:
            items = json.loads(Path(__file__).with_name('goal_artifacts.json').read_text())
            scenarios = ((r['name'], r['script'], r['complete'], r['goal'], r['report']) for r in items)
        elif '--coding' in sys.argv:
            scenarios = coding_cases()
        else:
            scenarios = ((*item, 'Verify addition; Verify subtraction',
                          'Verified addition and subtraction with passing Python assertions.') for item in cases())
        for i, (name, script, expected, clauses, report) in enumerate(scenarios):
            for arm in (arms if i % 2 == 0 else reversed(arms)):
                verdict, ms = replay(server, binary, name, script, arm, decider, clauses, report)
                rows[arm].append((expected, verdict == "Goal done in", ms))
                print(f'{arm} {name}: {verdict} ({ms:.1f} ms)')
        server.shutdown()
    for arm, results in rows.items():
        print(arm, 'aggregate:', len(results), 'cases, correct', sum(e == a for e, a, _ in results),
              'false done', sum(a and not e for e, a, _ in results),
              'false pause', sum(e and not a for e, a, _ in results),
              'median ms', round(median(ms for _, _, ms in results), 1))


if __name__ == '__main__':
    main()
