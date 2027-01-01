#!/usr/bin/env python3
"""Ordinary chat should enforce goal evidence and resume on a follow-up."""
import json
import os
from pathlib import Path
import pexpect
import subprocess
import sys
import tempfile
import threading
from http.server import ThreadingHTTPServer

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'bench'))
from goal_evidence import Chat


class Mock(Chat):
    protocol_version = 'HTTP/1.1'  # Laya discovery requires an HTTP/1.1 200.

    def do_GET(self):
        if self.path == '/health':
            self.server.health += 1
            self.respond(b'{"loaded":true}', 'application/json')
        else:
            super().do_GET()

    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        if self.path == '/v1/systemone':
            self.server.reviews.append(request)
            answers = {key: {'noul': 0.99} for key in request['questions']}
            reply = {'answers': answers, 'usage': {'truncated': False}}
            self.respond(json.dumps(reply).encode(), 'application/json')
            return

        self.server.chats.append(request['messages'])
        turn = len(self.server.chats)
        if turn in (1, 3, 6, 9, 11):
            if turn == 6:
                calls = [{'index': 0, 'id': f'run{turn}', 'type': 'function', 'function': {'name': 'execute', 'arguments': json.dumps({'script': "m.agent --shared <<'TASK'\ninspect the registry only\nTASK"})}}]
            elif turn == 9:
                calls = [{'index': 0, 'id': f'run{turn}', 'type': 'function', 'function': {'name': 'execute', 'arguments': json.dumps({'script': 'echo before > gamma.txt; m.verify goal1 test -s gamma.txt; echo after > gamma.txt'})}}]
            elif turn == 11:
                calls = [{'index': 0, 'id': f'run{turn}', 'type': 'function', 'function': {'name': 'execute', 'arguments': json.dumps({'script': 'm.verify goal1 test -s gamma.txt'})}}]
            else:
                name = 'alpha.txt' if turn == 1 else 'beta.txt'
                calls = [
                    {'index': 0, 'id': f'run{turn}w', 'type': 'function', 'function': {'name': 'write', 'arguments': json.dumps({'path': name, 'content': 'data\n'})}},
                    {'index': 1, 'id': f'run{turn}v', 'type': 'function', 'function': {'name': 'execute', 'arguments': json.dumps({'script': f'm.verify goal1 grep -q data alpha.txt; m.verify goal2 grep -q data {name}'})}},
                ]
            delta = {'tool_calls': calls}
            finish = 'tool_calls'
        else:
            replies = {2: 'All done.\nGOAL: DONE', 4: 'Verified both files.\nGOAL: DONE',
                       5: 'This project creates text files.', 7: 'Registry done.',
                       8: 'Everything is complete.\nGOAL: DONE',
                       10: 'Created gamma.txt.\nGOAL: DONE', 12: 'Rechecked gamma.txt.\nGOAL: DONE'}
            delta = {'content': replies.get(turn, 'Unexpected turn.\nGOAL: BLOCKED')}
            finish = 'stop'
        events = [{'choices': [{'delta': delta, 'finish_reason': None}]},
                  {'choices': [{'delta': {}, 'finish_reason': finish}]}]
        body = ''.join(f'data: {json.dumps(e)}\n\n' for e in events) + 'data: [DONE]\n\n'
        self.respond(body.encode(), 'text/event-stream')


def latest_user(messages):
    # Do not count labels from the original request or past tool calls.
    for message in reversed(messages):
        if message['role'] == 'user':
            return json.dumps(message['content'])
        if message['role'] in ('assistant', 'tool'):
            break
    raise AssertionError('Missing fresh user message')


def main():
    binary = str(Path(sys.argv[1] if len(sys.argv) > 1 else 'zig-out/bin/cinnamon').resolve())
    with tempfile.TemporaryDirectory(prefix='cinnamon-goal-chat-') as root, \
            ThreadingHTTPServer(('127.0.0.1', 0), Mock) as server:
        server.chats = []
        server.reviews = []
        server.health = 0
        url = f'http://127.0.0.1:{server.server_port}'
        env = dict(PATH=os.environ['PATH'], HOME=root, CINNAMON_CONFIG_DIR=root,
                   XDG_STATE_HOME=root, XDG_RUNTIME_DIR=root, TERM='xterm-256color',
                   CINNAMON_GOAL_REVIEW='evidence', CINNAMON_DECIDER=url, CINNAMON_CLASSIFY='off')
        args = ['--base-url', url + '/v1', '--model', 'mock-1']
        subprocess.run([binary, 'settings', 'trust', 'add'], cwd=root, env=env,
                       check=True, stdout=subprocess.DEVNULL)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            with pexpect.spawn(binary, args, env=env, cwd=root, dimensions=(40, 160),
                               encoding='utf8', timeout=10) as proc:
                proc.expect_exact('Ask cinnamon')
                proc.delaybeforesend = None
                proc.send('Please create alpha.txt and write beta.txt\r')
                proc.expect_exact('Goal paused: evidence')
                assert len(server.chats) == 2, len(server.chats)
                first = latest_user(server.chats[0])
                assert all(s in first for s in ('goal1', 'goal2', 'm.verify')), first
                assert Path(root, 'alpha.txt').read_text().strip() == 'data'
                assert not Path(root, 'beta.txt').exists()
                # No decision model is asked before evidence is present.
                assert not server.reviews, server.reviews

                proc.send('please finish it\r')
                proc.expect_exact('Goal done in')
                assert len(server.chats) == 4, len(server.chats)
                followup = latest_user(server.chats[2])
                assert 'goal1' in followup and 'goal2' in followup, followup
                assert Path(root, 'beta.txt').read_text().strip() == 'data'
                assert len(server.reviews) == 1, server.reviews
                review = server.reviews[0]
                assert set(review['questions']) == {'goal1', 'goal2', 'match1', 'match2'}, review
                assert all(name in review['state'] for name in ('alpha.txt', 'beta.txt')), review

                proc.send('/new\r')
                proc.expect_exact('Ask cinnamon')
                proc.send('What does this project do?\r')
                proc.expect_exact('This project creates text files.')
                proc.send('/goal\r')
                proc.expect_exact('No goal.')
                assert len(server.chats) == 5, len(server.chats)
                assert 'goal1' not in latest_user(server.chats[4])
                proc.send('Implement registry storage, workspace snapshots and merge conflict detection\r')
                proc.expect_exact('Goal paused: evidence for goal1 is missing')
                assert len(server.chats) == 8, len(server.chats)
                child = latest_user(server.chats[6])
                for term in ('inspect the registry only', 'Parent acceptance criteria', 'goal1', 'goal2', 'goal3', 'merge conflict detection'):
                    assert term in child, child
                assert len(server.reviews) == 1, server.reviews
                proc.send('/goal clear\r')
                proc.expect_exact('Goal cleared.')
                proc.send('Create gamma.txt\r')
                proc.expect_exact('Goal paused: evidence for goal1 is stale')
                proc.send('recheck it\r')
                proc.expect_exact('Goal done in')
                assert len(server.chats) == 12 and len(server.reviews) == 1
                proc.send('/exit\r')
                proc.expect(pexpect.EOF)
        finally:
            server.shutdown()


if __name__ == '__main__':
    main()
