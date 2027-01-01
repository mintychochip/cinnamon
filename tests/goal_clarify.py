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


CLARIFIED = 'Handle empty input in parse() without panicking and verify with tests.'
SECOND_PROPOSAL = 'Rewrite the entire parser in another language.'
REVIEW_CLARIFIED = 'Run unit assertions for addition and subtraction and inspect results.'


def sse(delta, finish):
    events = [
        {'choices': [{'delta': delta, 'finish_reason': None}]},
        {'choices': [{'delta': {}, 'finish_reason': finish}]},
    ]
    return (''.join(f'data: {json.dumps(e)}\n\n' for e in events) + 'data: [DONE]\n\n').encode()


class Mock(Chat):
    def do_POST(self):
        req = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        if self.path == '/v1/systemone':
            self.server.decisions.append(req)
            if 'semantic' in req['questions']:
                assert set(req['questions']) == {'semantic', 'questions', 'delegation', 'web_search'}, req
                answers = {'semantic': {'noul': 0.96}}
                for key in ('questions', 'delegation', 'web_search'):
                    answers[key] = {'choice': 'keep', 'probabilities': {'keep': 0.97}}
                reply = {'answers': answers, 'usage': {'truncated': False}}
            elif 'gap' in req['questions']:
                assert set(req['questions']) == {'gap', 'coverage'}, req
                reply = {'answers': {'gap': {'noul': 0.05}, 'coverage': {'noul': 0.95}},
                         'usage': {'truncated': False}}
            else:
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
        scenario = self.server.scenario

        if scenario == 'tool_dedupe_steer':
            if n == 1:
                delta = {
                    'content': f'Explored parser.\nGOAL: DEFINE\n{CLARIFIED}\nEND GOAL\nRunning check.',
                    'tool_calls': [{'index': 0, 'id': 'c1', 'type': 'function', 'function': {
                        'name': 'execute', 'arguments': json.dumps({'script': 'printf explored'})}}],
                }
                self.respond(sse(delta, 'tool_calls'), 'text/event-stream')
                return
            if n == 2:
                content = f'GOAL: DEFINE\n{SECOND_PROPOSAL}\nEND GOAL\nContinuing.'
            elif n == 3:
                content = 'Need input.\nGOAL: BLOCKED'
            elif n == 4:
                content = 'Updated scope acknowledged.\nGOAL: BLOCKED'
            else:
                content = 'Done.\nGOAL: DONE'
            self.respond(sse({'content': content}, 'stop'), 'text/event-stream')
            return

        if scenario == 'rejected_or_unavailable':
            if n == 1:
                content = f'Explored parser.\nGOAL: DEFINE\n{SECOND_PROPOSAL}\nEND GOAL\nContinuing.'
            else:
                content = 'Need input.\nGOAL: BLOCKED'
            self.respond(sse({'content': content}, 'stop'), 'text/event-stream')
            return

        if scenario == 'save_restore':
            if n == 1:
                delta = {
                    'content': f'Checking arithmetic.\nGOAL: DEFINE\n{REVIEW_CLARIFIED}\nEND GOAL\n',
                    'tool_calls': [{'index': 0, 'id': 'v1', 'type': 'function', 'function': {
                        'name': 'execute', 'arguments': json.dumps({'script': "m.verify goal1 python3 -c 'assert 2 + 2 == 4'"})}}],
                }
                self.respond(sse(delta, 'tool_calls'), 'text/event-stream')
                return
            self.respond(sse({'content': 'Waiting for review.\nGOAL: BLOCKED'}, 'stop'), 'text/event-stream')
            return

        raise AssertionError(f'unexpected scenario {scenario}')


def make_env(root, url):
    return dict(PATH=os.environ['PATH'], HOME=root, SAIREN_CONFIG_DIR=root,
                XDG_STATE_HOME=root, XDG_RUNTIME_DIR=root, TERM='xterm-256color',
                SAIREN_CLASSIFY='off', SAIREN_DECIDER=url)


def run_tool_dedupe_and_steer(binary):
    with tempfile.TemporaryDirectory(prefix='sairen-goal-clarify-') as root, \
            ThreadingHTTPServer(('127.0.0.1', 0), Mock) as server:
        server.chats, server.decisions = [], []
        server.scenario, server.mode, server.truncated = 'tool_dedupe_steer', 'aligned', False
        url = f'http://127.0.0.1:{server.server_port}'
        env = make_env(root, url)
        subprocess.run([binary, 'settings', 'trust', 'add'], cwd=root, env=env,
                       check=True, stdout=subprocess.DEVNULL)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            with pexpect.spawn(binary, ['--base-url', url + '/v1', '--model', 'mock-1'],
                               env=env, cwd=root, dimensions=(40, 160), encoding='utf8', timeout=10) as proc:
                proc.delaybeforesend = None
                proc.expect_exact('Ask cinnamon')
                proc.send('/goal Fix parser\r')
                proc.expect_exact('Goal clarified and aligned.')
                proc.expect_exact('Goal blocked.')

                # First GOAL: DEFINE ran alongside the tool call; second proposal
                # after acceptance must NOT trigger another decider request.
                assert len(server.decisions) == 1, server.decisions
                state = json.loads(server.decisions[0]['state'])
                assert state['objective'] == 'Fix parser', state
                assert state['proposed'] == CLARIFIED, state
                assert len(server.chats) == 3, len(server.chats)
                turn2 = latest_user(server.chats[2])
                assert 'Fix parser' in turn2, turn2
                assert 'Clarified goal (aligned with original):' in turn2, turn2
                assert CLARIFIED in turn2, turn2
                assert SECOND_PROPOSAL not in turn2, turn2

                # /goal status shows original objective + accepted clarification only.
                proc.send('/goal\r')
                proc.expect_exact('Goal blocked;')
                proc.expect_exact('Fix parser')
                proc.expect_exact('Clarified goal (aligned):')
                proc.expect_exact(CLARIFIED)

                # Semantic steering clears the previously accepted clarification.
                proc.send('Also reject negative lengths\r')
                proc.expect_exact('Goal blocked.')
                assert len(server.decisions) == 2, server.decisions
                assert 'semantic' in server.decisions[1]['questions'], server.decisions[1]
                steered = latest_user(server.chats[3])
                assert 'Also reject negative lengths' in steered, steered
                proc.send('/goal\r')
                proc.expect_exact('Goal blocked;')
                proc.expect_exact('Fix parser')
                proc.expect_exact('Also reject negative lengths')
                proc.expect_exact('Semantic review: updated requirements')
                assert 'Clarified goal (aligned):' not in proc.before, proc.before
                assert CLARIFIED not in proc.before, proc.before

                # Resuming builds a fresh goal.message() without the cleared clarification.
                proc.send('/goal resume\r')
                proc.expect_exact('Goal done in')
                assert len(server.decisions) == 3, server.decisions
                assert 'gap' in server.decisions[2]['questions'], server.decisions[2]
                review_state = server.decisions[2]['state']
                assert 'Fix parser' in review_state, review_state
                assert 'Also reject negative lengths' in review_state, review_state
                assert CLARIFIED not in review_state, review_state
                resumed = latest_user(server.chats[4])
                assert 'Fix parser' in resumed, resumed
                assert 'Also reject negative lengths' in resumed, resumed
                assert 'Clarified goal (aligned with original):' not in resumed, resumed
                assert CLARIFIED not in resumed, resumed

                proc.send('/exit\r')
                proc.expect(pexpect.EOF)
        finally:
            server.shutdown()


def run_rejected_or_unavailable(binary, mode, *, truncated, expected_notice, expected_status, expected_prompt):
    with tempfile.TemporaryDirectory(prefix='sairen-goal-clarify-') as root, \
            ThreadingHTTPServer(('127.0.0.1', 0), Mock) as server:
        server.chats, server.decisions = [], []
        server.scenario, server.mode, server.truncated = 'rejected_or_unavailable', mode, truncated
        url = f'http://127.0.0.1:{server.server_port}'
        env = make_env(root, url)
        subprocess.run([binary, 'settings', 'trust', 'add'], cwd=root, env=env,
                       check=True, stdout=subprocess.DEVNULL)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            with pexpect.spawn(binary, ['--base-url', url + '/v1', '--model', 'mock-1'],
                               env=env, cwd=root, dimensions=(40, 160), encoding='utf8', timeout=10) as proc:
                proc.delaybeforesend = None
                proc.expect_exact('Ask cinnamon')
                proc.send('/goal Fix parser\r')
                proc.expect_exact(expected_notice)
                proc.expect_exact('Goal blocked.')

                assert len(server.decisions) == 1, (mode, server.decisions)
                assert len(server.chats) == 2, (mode, len(server.chats))
                state = json.loads(server.decisions[0]['state'])
                assert state['objective'] == 'Fix parser', state
                assert state['proposed'] == SECOND_PROPOSAL, state

                second = latest_user(server.chats[1])
                assert 'Fix parser' in second, second
                assert expected_prompt in second, second
                assert SECOND_PROPOSAL not in second, second

                proc.send('/goal\r')
                proc.expect_exact('Goal blocked;')
                proc.expect_exact('Fix parser')
                proc.expect_exact(expected_status)
                assert SECOND_PROPOSAL not in proc.before, proc.before
                proc.send('/exit\r')
                proc.expect(pexpect.EOF)
        finally:
            server.shutdown()


def run_save_restore(binary):
    objective = 'Verify addition; Verify subtraction'
    with tempfile.TemporaryDirectory(prefix='sairen-goal-clarify-') as root, \
            ThreadingHTTPServer(('127.0.0.1', 0), Mock) as server:
        server.chats, server.decisions = [], []
        server.scenario, server.mode, server.truncated = 'save_restore', 'aligned', False
        url = f'http://127.0.0.1:{server.server_port}'
        env = make_env(root, url)
        subprocess.run([binary, 'settings', 'trust', 'add'], cwd=root, env=env,
                       check=True, stdout=subprocess.DEVNULL)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            with pexpect.spawn(binary, ['--base-url', url + '/v1', '--model', 'mock-1'],
                               env=env, cwd=root, dimensions=(40, 160), encoding='utf8', timeout=10) as proc:
                proc.delaybeforesend = None
                proc.expect_exact('Ask cinnamon')
                proc.send(f'/goal --review {objective}\r')
                proc.expect_exact('Goal clarified and aligned.')
                proc.expect_exact('Goal blocked.')
                assert len(server.decisions) == 1, server.decisions
                assert len(server.chats) == 2, len(server.chats)

                proc.send('/goal\r')
                proc.expect_exact('Goal blocked;')
                proc.expect_exact(objective)
                proc.expect_exact('Clarified goal (aligned):')
                proc.expect_exact(REVIEW_CLARIFIED)

                proc.send('/reload\r')
                proc.expect_exact('Evidence goal restored paused')
                proc.send('/goal\r')
                proc.expect_exact('Goal paused;')
                proc.expect_exact(objective)
                proc.expect_exact('Clarified goal (aligned):')
                proc.expect_exact(REVIEW_CLARIFIED)
                proc.expect_exact('goal1 [stale]')
                proc.expect_exact('goal2 [missing]')
                proc.send('/exit\r')
                proc.expect(pexpect.EOF)

            with pexpect.spawn(binary, ['--continue'],
                               env=env, cwd=root, dimensions=(40, 160), encoding='utf8', timeout=10) as proc:
                proc.delaybeforesend = None
                proc.expect_exact('Ask cinnamon')
                proc.send('/goal\r')
                proc.expect_exact('Goal paused;')
                proc.expect_exact(objective)
                proc.expect_exact('Clarified goal (aligned):')
                proc.expect_exact(REVIEW_CLARIFIED)
                proc.expect_exact('goal1 [stale]')
                proc.expect_exact('goal2 [missing]')
                assert len(server.decisions) == 1, server.decisions
                assert len(server.chats) == 2, len(server.chats)
                proc.send('/exit\r')
                proc.expect(pexpect.EOF)
        finally:
            server.shutdown()


def main():
    binary = str(Path(sys.argv[1] if len(sys.argv) > 1 else 'zig-out/bin/cin').resolve())
    run_tool_dedupe_and_steer(binary)
    run_rejected_or_unavailable(
        binary, 'misaligned', truncated=False,
        expected_notice='Goal clarification rejected:',
        expected_status='Clarification: rejected (kept original goal)',
        expected_prompt='was not aligned with the original goal',
    )
    run_rejected_or_unavailable(
        binary, 'aligned', truncated=True,
        expected_notice='Goal clarification unavailable;',
        expected_status='Clarification: unavailable (kept original goal)',
        expected_prompt='Goal clarification review was unavailable.',
    )
    run_save_restore(binary)


if __name__ == '__main__':
    main()
