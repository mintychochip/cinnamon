#!/usr/bin/env python3
"""A one-shot review cannot inherit or complete a paused goal."""
from http.server import HTTPServer
from pathlib import Path
import os
import pexpect
import subprocess
import sys
import tempfile
import threading

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'bench'))
from goal_evidence import Chat


def main():
    binary = str(Path(sys.argv[1] if len(sys.argv) > 1 else 'zig-out/bin/cinnamon').resolve())
    with tempfile.TemporaryDirectory() as root, HTTPServer(('127.0.0.1', 0), Chat) as server:
        env = dict(HOME=root, CINNAMON_CONFIG_DIR=root, XDG_STATE_HOME=root, XDG_RUNTIME_DIR=root,
                   TERM='xterm-256color', PATH=os.environ['PATH'], CINNAMON_DECIDER='off', CINNAMON_CLASSIFY='off')
        args = ['--base-url', f'http://127.0.0.1:{server.server_port}/v1', '--model', 'mock-1']
        subprocess.run([binary, 'settings', 'trust', 'add'], env=env, cwd=root, check=True,
                       stdout=subprocess.DEVNULL)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        server.report = 'All checks passed.'  # Deliberately wrong, followed by GOAL: DONE.
        server.calls = 0
        try:
            with pexpect.spawn(binary, args, env=env, cwd=root, dimensions=(40, 160),
                               encoding='utf8', timeout=10) as proc:
                proc.expect_exact('Ask cinnamon')
                proc.send('/verify\r')
                proc.expect_exact('Usage: /verify')
                assert server.calls == 0
                server.script = 'm.verify unit false || :'
                proc.send('/goal --verify Check arithmetic\r')
                proc.expect_exact('Goal paused:')
                assert server.calls == 2
                for command, script, expected in [
                    ('/verify', 'm.verify unit test 4 = 4', 'unit [passed]'),
                    ('./verify Check addition', 'm.verify math false || :', 'math [failed] exit 1'),
                    ('/verify Check files', [('write', {'path': 'observed.txt', 'content': 'changed\n'})], 'No checks recorded.'),
                ]:
                    server.calls = 0
                    server.script = script
                    proc.send(command + '\r')
                    proc.expect_exact('Verification: edits observed' if isinstance(script, list) else 'Verification checks:')
                    proc.expect_exact(expected)
                    proc.send('/eval\r')
                    proc.expect_exact('unit [failed] exit 1')
                    assert server.calls == 2, server.calls
                proc.send('/exit\r')
                proc.expect(pexpect.EOF)
        finally:
            server.shutdown()


if __name__ == '__main__':
    main()
