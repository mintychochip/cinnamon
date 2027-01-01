#!/usr/bin/env python3
"""Interactive goal persistence and resume integration test."""
import os
from pathlib import Path
import pexpect
import subprocess
import sys
import tempfile
import threading
from http.server import HTTPServer

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'bench'))
from goal_evidence import Chat


def main():
    binary = str(Path(sys.argv[1] if len(sys.argv) > 1 else 'zig-out/bin/cinnamon').resolve())
    with tempfile.TemporaryDirectory(prefix='cinnamon-goal-resume-') as root:
        env = {k: v for k, v in os.environ.items()
               if not k.startswith('CINNAMON_') and 'API_KEY' not in k and k != 'HF_TOKEN'}
        env.update(CINNAMON_CONFIG_DIR=root, XDG_STATE_HOME=root, XDG_RUNTIME_DIR=root,
                   CINNAMON_GOAL_REVIEW='evidence', CINNAMON_DECIDER='off', CINNAMON_CLASSIFY='off',
                   TERM='xterm-256color')
        server = HTTPServer(('127.0.0.1', 0), Chat)
        server.calls = 0
        server.report = "Verified both requirements."
        server.script = "m.verify goal1 python3 -c 'assert 2+2==4'"
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            subprocess_args = ['--base-url', f'http://127.0.0.1:{server.server_port}/v1',
                               '--model', 'mock-1']
            subprocess.run([binary, 'settings', 'trust', 'add'], cwd=root, env=env,
                           check=True, stdout=subprocess.DEVNULL)
            with pexpect.spawn(binary, subprocess_args, env=env, cwd=root,
                               dimensions=(40, 160), encoding='utf8', timeout=10) as proc:
                proc.expect_exact('Ask cinnamon')
                proc.delaybeforesend = None
                proc.send('/goal Verify addition; Verify subtraction\r')
                proc.expect_exact('Goal paused: evidence')
                proc.send('/reload\r')
                proc.expect_exact('Evidence goal restored paused')
                proc.send('/goal\r')
                proc.expect_exact('goal1 [stale]')
                proc.expect_exact('goal2 [missing]')
                proc.send('/exit\r')
                proc.expect(pexpect.EOF)

            del env['CINNAMON_GOAL_REVIEW']
            with pexpect.spawn(binary, ['--continue'], env=env, cwd=root,
                               dimensions=(40, 160), encoding='utf8', timeout=10) as proc:
                proc.expect_exact('Ask cinnamon')
                proc.delaybeforesend = None
                proc.send('/goal\r')
                proc.expect_exact('goal1 [stale]')
                proc.expect_exact('goal2 [missing]')
                if server.calls != 2:
                    raise AssertionError(f'continue unexpectedly made chat calls: {server.calls}')
                proc.send('/new\r')
                proc.expect_exact('Ask cinnamon')
                proc.send('/goal\r')
                proc.expect_exact('No goal.')
                proc.send('/resume\r')
                proc.expect_exact('Resume a conversation')
                proc.send('\r')
                proc.expect_exact('Evidence goal restored paused')
                proc.send('/goal\r')
                proc.expect_exact('goal1 [stale]')
                proc.expect_exact('goal2 [missing]')
                assert server.calls == 2
                # Supplying only the missing check must not revive an old pass.
                server.calls = 0
                server.script = "m.verify goal2 python3 -c 'assert 9-4==5'"
                proc.send('/goal resume\r')
                proc.expect_exact('Goal paused: evidence for goal1 is stale')
                assert server.calls == 2
                proc.send('/goal clear\r')
                proc.expect_exact('Goal cleared.')
                proc.send('/exit\r')
                proc.expect(pexpect.EOF)

            with pexpect.spawn(binary, ['--continue'], env=env, cwd=root,
                               dimensions=(40, 160), encoding='utf8', timeout=10) as proc:
                proc.expect_exact('Ask cinnamon')
                proc.delaybeforesend = None
                proc.send('/goal\r')
                proc.expect_exact('No goal.')
                proc.send('/exit\r')
                proc.expect(pexpect.EOF)
        finally:
            server.shutdown()
            server.server_close()


if __name__ == '__main__':
    main()
