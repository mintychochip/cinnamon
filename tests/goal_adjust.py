#!/usr/bin/env python3
"""A blocked goal keeps amendments, not incidental replies, across turns."""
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
            if 'semantic' in req['questions']:
                assert set(req['questions']) == {'semantic', 'questions', 'delegation', 'web_search'}
                n = len(self.server.decisions)
                answers: dict[str, object] = {'semantic': {'noul': .96 if n == 3 else .02}}
                for key in ('questions', 'delegation', 'web_search'):
                    block = (n == 1 and key == 'questions') or (n == 3 and key == 'delegation')
                    pick = 'block' if block else 'keep'
                    answers[key] = {'choice': pick, 'probabilities': {pick: .97}}
            else:
                reject = self.server.local and len(self.server.decisions) == 4
                answers = {'gap': {'noul': .98 if reject else .01}, 'coverage': {'noul': .99}}
            self.respond(json.dumps({'answers': answers, 'usage': {'truncated': False}}).encode(), 'application/json')
            return
        self.server.chats.append(req['messages'])
        n = len(self.server.chats)
        if n == 7 and not self.server.local:
            self.server.started.set()
            assert self.server.release.wait(10)
        if n == 5 or (n == 8 and not self.server.local):
            delta = {'tool_calls': [{'index': 0, 'id': 'ask', 'type': 'function', 'function': {
                'name': 'execute', 'arguments': json.dumps({'script':
                    ('m.agent --help || :; m.batch --help || :; ' if n == 5 else '') + 'm.ask Which?'})}}]}
        else:
            delta = {'content': 'Need input.\nGOAL: BLOCKED' if n < 4 else
                     'Working.' if n == 4 else 'Verified parser.\nGOAL: DONE'}
        finish = 'tool_calls' if 'tool_calls' in delta else 'stop'
        events = [{'choices': [{'delta': delta, 'finish_reason': None}]},
                  {'choices': [{'delta': {}, 'finish_reason': finish}]}]
        body = ''.join(f'data: {json.dumps(e)}\n\n' for e in events) + 'data: [DONE]\n\n'
        self.respond(body.encode(), 'text/event-stream')



def run(local):
    binary = str(Path(sys.argv[1] if len(sys.argv) > 1 else 'zig-out/bin/sairen').resolve())
    with tempfile.TemporaryDirectory() as root, ThreadingHTTPServer(('127.0.0.1', 0), Mock) as server:
        server.chats, server.decisions = [], []
        server.local = local
        server.started, server.release = threading.Event(), threading.Event()
        url = f'http://127.0.0.1:{server.server_port}'
        env = dict(PATH=os.environ['PATH'], HOME=root, SAIREN_CONFIG_DIR=root,
                   XDG_STATE_HOME=root, XDG_RUNTIME_DIR=root, TERM='xterm-256color',
                   SAIREN_DECIDER=url, SAIREN_CLASSIFY='off')
        if not local:
            env['SAIREN_GOAL_REVIEW'] = '1'
        subprocess.run([binary, 'settings', 'trust', 'add'], cwd=root, env=env, check=True)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            with pexpect.spawn(binary, ['--base-url', url + '/v1', '--model', 'mock-1'],
                               env=env, cwd=root, dimensions=(40, 160), encoding='utf8', timeout=10) as proc:
                proc.expect_exact('Ask sairen')
                quiet = 'Leave me out of the decisions from here on'
                extra = 'Also cover empty input and do the work yourself'
                for text in ('/goal Test parser', quiet, '8080'):
                    proc.send(text + '\r')
                    proc.expect_exact('Goal blocked.')
                assert len(server.decisions) == 2, server.decisions
                proc.send(extra + '\r')
                proc.expect_exact('Goal paused: review found' if local else 'Goal done in')
                assert len(server.decisions) == 4
                for state in (latest_user(server.chats[4]), server.decisions[-1]['state']):
                    assert all(s in state for s in ('Test parser', quiet, extra)), state
                    assert '8080' not in state, state
                assert 'm.ask disabled' in str(server.chats[5][-1]), server.chats[5][-1]
                for helper in ('m.agent', 'm.batch'):
                    assert helper + ' disabled' in str(server.chats[5][-1]), server.chats[5][-1]
                if local:
                    # Default goals also gate new requirements. The first
                    # report failed review; resume retries the same objective.
                    proc.send('/goal\r')
                    proc.expect_exact('Blocked helpers: m.ask, m.agent, m.batch')
                    proc.expect_exact('Semantic review: updated requirements')
                    proc.send('/goal resume\r')
                    proc.expect_exact('Goal done in')
                    assert extra in server.decisions[-1]['state']
                    assert len(server.decisions) == 5
                    proc.send('/exit\r')
                    proc.expect(pexpect.EOF)
                    return

                # Steer before the mock finishes. Even a pending DONE must
                # yield to the new instruction before the next tool runs.
                proc.send('/goal Check again\r')
                assert server.started.wait(5)
                proc.send('Do not talk to me again\r')
                proc.expect_exact('Queued')
                server.release.set()
                proc.expect_exact('Goal done in')
                assert 'm.ask disabled' in str(server.chats[8][-1]), server.chats[8][-1]
                assert 'Do not talk to me again' in server.decisions[-1]['state']
                assert len(server.decisions) == 5  # only the final review
                proc.send('/exit\r')
                proc.expect(pexpect.EOF)
        finally:
            server.shutdown()


if __name__ == '__main__':
    run(local=False)
    run(local=True)
