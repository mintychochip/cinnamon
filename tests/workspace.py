#!/usr/bin/env python3
"""A second terminal can observe a turn without interrupting it or calling a model."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
from http.server import ThreadingHTTPServer

import pexpect

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from bench.goal_evidence import Chat


class MockServer(ThreadingHTTPServer):
    calls = 0
    script = "m.todo <<'TASKS'\nInspect\nCheck output\nTASKS\nm.todo 2\nsleep 2\nm.ask 'Keep the change?' Yes No\nm.todo done"
    report = 'Work complete.'


def main():
    binary = str(Path(sys.argv[1] if len(sys.argv) > 1 else 'zig-out/bin/cin').resolve())
    with tempfile.TemporaryDirectory() as root, MockServer(('127.0.0.1', 0), Chat) as server:
        env = dict(PATH=os.environ['PATH'], HOME=root, SAIREN_CONFIG_DIR=root,
                   XDG_STATE_HOME=root, XDG_RUNTIME_DIR=root, TERM='xterm-256color',
                   SAIREN_DECIDER='off', SAIREN_CLASSIFY='off', SAIREN_CHRISTMAS='0')
        subprocess.run([binary, 'settings', 'trust', 'add'], cwd=root, env=env,
                       check=True, stdout=subprocess.DEVNULL)
        threading.Thread(target=server.serve_forever, daemon=True).start()

        def terminal():
            args = ['--base-url', f'http://127.0.0.1:{server.server_port}/v1', '--model', 'mock-1']
            return pexpect.spawn(binary, args, cwd=root, env=env, dimensions=(40, 100),
                                 encoding='utf8', timeout=10)

        try:
            with terminal() as observer, terminal() as worker:
                observer.expect_exact('Ask cinnamon')
                worker.expect_exact('Ask cinnamon')
                observer.send('/workspace\r')
                observer.expect_exact('Workspace · 2 live')
                observer.expect_exact('(you)')
                observer.send('i')
                observer.expect_exact('#' + str(worker.pid))
                observer.send('i')
                observer.expect_exact('Show IDs')
                observer.setwinsize(20, 44)
                observer.expect_exact('Workspace · 2 live')
                worker.send('Review changes\r')
                observer.expect_exact('Working')
                observer.expect_exact('Review changes')
                observer.expect_exact('Step 2/2 · Check output')
                # The question text is also shown in the tool preview. Wait
                # for the actual state change and drain the worker's PTY.
                worker.expect_exact('\x1b]2;? Review changes')
                observer.expect_exact('Needs attention')
                observer.expect_exact('Waiting for your reply')
                worker.send('\r')
                worker.expect_exact('\x1b]2;✓ Review changes')
                # Differential frames can paint the completed step before
                # the final response changes the section heading.
                first = observer.expect_exact(['Finished', '2/2 steps complete'])
                observer.expect_exact(['2/2 steps complete', 'Finished'][first])
                worker.send('/quit\r')
                worker.expect(pexpect.EOF)
                observer.expect_exact('Workspace · 1 live')
                observer.send('q')
                observer.expect_exact('Ask cinnamon')
                observer.send('/quit\r')
                observer.expect(pexpect.EOF)
                assert server.calls == 2, server.calls
        finally:
            server.shutdown()
    print('workspace: live progress, waiting, finished, disconnect and close passed')


if __name__ == '__main__':
    main()
