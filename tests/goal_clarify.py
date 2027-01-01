#!/usr/bin/env python3
"""PTY coverage for inline GOAL: DEFINE self-clarification alignment checks."""
import json
import os
from pathlib import Path
import pexpect
import subprocess
import sys
import tempfile
import threading
from http.server import ThreadingHTTPServer
from goal_chat import Chat, latest_user


class Mock(Chat):
    def do_POST(self):
        req = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        if self.path == '/v1/systemone':
            self.server.decisions.append(req)
            assert set(req['questions']) == {'aligned', 'clear'}, req
            if self.server.mode == 'aligned':
                answers = {'aligned': {'noul': 0.92}, 'clear': {'noul': 0.88}}
            else:
                answers = {'aligned': {'noul': 0.25}, 'clear': {'noul': 0.9}}
            reply = {'answers': answers, 'usage': {'truncated': self.server.truncated}}
            self.respond(json.dumps(reply).encode(), 'application/json')
            return
        self.server.chats.append(req['messages'])
        n = len(self.server.chats)
        if n == 1:
            content = (
                'Explored parser.\n'
                'GOAL: DEFINE\n'
                'Handle empty input in parse() without panicking and verify with tests.\n'
                'END GOAL\n'
                'Still working.'
            )
        elif n == 2:
            content = 'Done.\nGOAL: DONE'
        else:
            content = 'GOAL: DONE'
        events = [
            {'choices': [{'delta': {'content': content}, 'finish_reason': None}]},
            {'choices': [{'delta': {}, 'finish_reason': 'stop'}]},
        ]
        body = ''.join(f'data: {json.dumps(e)}\n\n' for e in events) + 'data: [DONE]\n\n'
        self.respond(body.encode(), 'text/event-stream')


def run_case(binary, mode, *, truncated=False, expected_notice, expected_prompt, expected_status=None):
    with tempfile.TemporaryDirectory(prefix='sairen-goal-clarify-') as root:
        env = dict(PATH=os.environ['PATH'], HOME=root, SAIREN_CONFIG_DIR=root,
                   XDG_STATE_HOME=root, XDG_RUNTIME_DIR=root, TERM='xterm-256color',
                   SAIREN_CLASSIFY='off')
        subprocess.run([binary, 'settings', 'trust', 'add'], cwd=root, env=env,
                       check=True, stdout=subprocess.DEVNULL)
        with ThreadingHTTPServer(('127.0.0.1', 0), Mock) as server:
            server.chats, server.decisions = [], []
            server.mode, server.truncated = mode, truncated
            threading.Thread(target=server.serve_forever, daemon=True).start()
            url = f'http://127.0.0.1:{server.server_port}'
            env['SAIREN_DECIDER'] = url
            try:
                with pexpect.spawn(binary, ['--base-url', url + '/v1', '--model', 'mock-1'],
                                   env=env, cwd=root, dimensions=(40, 160), encoding='utf8', timeout=10) as proc:
                    proc.expect_exact('Ask sairen')
                    proc.send('/goal Fix parser\r')
                    proc.expect_exact(expected_notice)
                    proc.expect_exact('Goal done in')
                    assert len(server.decisions) == 1, (mode, server.decisions)
                    state = json.loads(server.decisions[0]['state'])
                    assert state['objective'] == 'Fix parser', state
                    assert 'Handle empty input' in state['proposed'], state
                    assert len(server.chats) == 2, (mode, len(server.chats))
                    second = latest_user(server.chats[1])
                    assert expected_prompt in second, second
                    assert 'Fix parser' in second, second
                    if expected_status:
                        proc.send('/goal Fix parser\r')
                        proc.send('/goal\r')
                        proc.expect_exact(expected_status)
                    proc.send('/exit\r')
                    proc.expect(pexpect.EOF)
            finally:
                server.shutdown()


def main():
    binary = str(Path(sys.argv[1] if len(sys.argv) > 1 else 'zig-out/bin/sairen').resolve())
    run_case(binary, 'aligned',
             expected_notice='Goal clarified and aligned.',
             expected_prompt='Clarified goal (aligned with original):')
    run_case(binary, 'misaligned',
             expected_notice='Goal clarification rejected:',
             expected_prompt='was not aligned with the original goal')
    run_case(binary, 'aligned', truncated=True,
             expected_notice='Goal clarification unavailable;',
             expected_prompt='Goal clarification review was unavailable.')


if __name__ == '__main__':
    main()
