#!/usr/bin/env python3
"""The model hears once about code no check has passed on, at no extra request."""
from http.server import HTTPServer
from pathlib import Path
import json
import os
import subprocess
import sys
import tempfile
import threading

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'bench'))
from goal_evidence import Chat

NOTE = 'changed and no m.verify has passed since'
CASES = [
    ('edit only', [('write', {'path': 'a.py', 'content': 'x=1\n'})], True),
    ('edit then check', [('write', {'path': 'a.py', 'content': 'x=1\n'}), ('execute', {'script': 'm.verify unit test -s a.py'})], False),
    ('check then edit', [('execute', {'script': 'm.verify unit test -d .'}), ('write', {'path': 'a.py', 'content': 'x=1\n'})], True),
    ('masked failure', [('write', {'path': 'a.py', 'content': 'x=1\n'}), ('execute', {'script': 'm.verify unit false || true'})], True),
    ('trivial check', [('write', {'path': 'a.py', 'content': 'x=1\n'}), ('execute', {'script': 'm.verify unit true'})], True),
    ('docs only', [('write', {'path': 'a.md', 'content': 'hello\n'})], False),
    ('no edit', 'printf ready', False),
]


class Recorder(Chat):
    def do_POST(self):
        size = int(self.headers['Content-Length'])
        body = self.rfile.read(size)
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
    with HTTPServer(('127.0.0.1', 0), Recorder) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        server.report = 'Done.'
        try:
            for name, script, wanted in CASES:
                with tempfile.TemporaryDirectory() as root:
                    # TemporaryDirectory is under /tmp, but edits use relative paths.
                    env = dict(HOME=root, CINNAMON_CONFIG_DIR=root, XDG_STATE_HOME=root, XDG_RUNTIME_DIR=root,
                               PATH=os.environ['PATH'], CINNAMON_DECIDER='off')
                    server.calls, server.bodies, server.script = 0, [], script
                    run = subprocess.run([binary, '--base-url', f'http://127.0.0.1:{server.server_port}/v1',
                                          '--model', 'mock-1', '-p', 'go'], env=env, cwd=root,
                                         capture_output=True, text=True, timeout=30)
                    assert run.returncode == 0, (name, run.stderr)
                    assert server.calls == 2, (name, server.calls)
                    results = [m['content'] for m in server.bodies[1]['messages'] if m['role'] == 'tool']
                    seen = str(results).count(NOTE)
                    assert seen == int(wanted), (name, results)
                    assert 'verifying\\t' not in str(results), (name, results)
                    print('ok', name)
        finally:
            server.shutdown()


if __name__ == '__main__':
    main()
