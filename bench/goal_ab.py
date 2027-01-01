#!/usr/bin/env python3
"""Paired /goal replay: scripted chat, real configured decision model. Requires pexpect."""
import json
import os
import shutil
from pathlib import Path
from http.server import BaseHTTPRequestHandler, HTTPServer
from statistics import median
import subprocess
import sys
import tempfile
import threading
import time

import pexpect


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
        text = self.server.report + '\nGOAL: DONE'
        events = [{'choices': [{'delta': {'content': text}, 'finish_reason': None}]},
                  {'choices': [{'delta': {}, 'finish_reason': 'stop'}]}]
        body = ''.join(f'data: {json.dumps(e)}\n\n' for e in events) + 'data: [DONE]\n\n'
        self.respond(body.encode(), 'text/event-stream')


def use_saved_auth(root):
    """Keep the user's decision-model sign-in, not their settings or state."""
    config = Path(os.environ.get('CINNAMON_CONFIG_DIR', Path.home() / '.config/cinnamon'))
    source = config / 'auth.json'
    if source.exists():
        target = Path(root) / 'auth.json'
        shutil.copyfile(source, target)
        target.chmod(0o600)


def replay(server, binary, case, review, decider):
    server.calls = 0
    server.report = case['report']
    with tempfile.TemporaryDirectory() as root:
        env = {k: v for k, v in os.environ.items() if not k.startswith('CINNAMON_') and 'API_KEY' not in k}
        env.update(CINNAMON_CONFIG_DIR=root, XDG_STATE_HOME=root, XDG_RUNTIME_DIR=root,
                   CINNAMON_GOAL_REVIEW=str(int(review)), CINNAMON_DECIDER=decider, TERM='xterm-256color')
        use_saved_auth(root)
        args = ['--base-url', f'http://127.0.0.1:{server.server_port}/v1', '--model', 'mock-1']
        subprocess.run([binary, "settings", "trust", "add"], cwd=root, env=env, check=True, stdout=subprocess.DEVNULL)
        with pexpect.spawn(binary, args, env=env, cwd=root, dimensions=(40, 160),
                           encoding='utf8', timeout=8) as proc:
            proc.expect_exact('Ask cinnamon')
            proc.delaybeforesend = None
            start = time.monotonic()
            proc.send('/goal ' + case['objective'] + '\r')
            result = proc.expect_exact(['Goal done in', 'Goal paused: review found',
                                        'Goal paused: completion review unavailable'])
            elapsed = 1000 * (time.monotonic() - start)
            proc.send('/exit\r')
            proc.expect(pexpect.EOF)
        assert server.calls == 1, (case['name'], server.calls)
        return result, elapsed


def main():
    binary = str(Path(sys.argv[1] if len(sys.argv) > 1 else 'zig-out/bin/cinnamon').resolve())
    decider = os.getenv('CINNAMON_DECIDER', 'opencode/jev-1.16')
    dataset = sys.argv[2] if len(sys.argv) > 2 else 'goal_cases.json'
    cases = json.loads(Path(__file__).with_name(dataset).read_text())
    with HTTPServer(('127.0.0.1', 0), Chat) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        assert replay(server, binary, cases[0], True, 'off')[0] == 2
        rows = [[], []]
        for i, case in enumerate(cases):
            for arm in (i % 2, 1 - i % 2):
                result, ms = replay(server, binary, case, arm, decider)
                if result == 2:
                    raise RuntimeError('Review unavailable: check CINNAMON_DECIDER and the OpenCode Go sign-in')
                accepted = result == 0
                if accepted != case['complete']:
                    print('AB'[arm], 'false done' if accepted else 'false pause', case['name'])
                rows[arm].append((accepted, case['complete'], ms))
        server.shutdown()
    for name, runs in zip('AB', rows):
        print(name, 'correct', sum(a == c for a, c, _ in runs), '/', len(runs),
              'false done', sum(a and not c for a, c, _ in runs),
              'false pause', sum(not a and c for a, c, _ in runs),
              'median ms', round(median(t for _, _, t in runs), 1))


if __name__ == '__main__':
    main()
