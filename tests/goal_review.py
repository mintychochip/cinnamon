#!/usr/bin/env python3
"""Standalone PTY coverage for /goal --review evidence verification."""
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
    protocol_version = 'HTTP/1.1'

    def do_GET(self):
        if self.path == '/health':
            self.respond(b'{"loaded":true}', 'application/json')
        else:
            super().do_GET()

    def do_POST(self):
        if self.path != '/v1/systemone':
            return super().do_POST()
        request = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        self.server.reviews.append(request)
        answers = {key: {'noul': (0.1 if key == self.server.weak else 0.95)}
                   for key in request['questions']}
        reply = {'answers': answers, 'usage': {'truncated': self.server.truncated}}
        self.respond(json.dumps(reply).encode(), 'application/json')


def run_case(binary, name, script, report, *, weak=None, truncated=False,
             expected='Goal paused:', eval_text=None, post=True,
             goal='Verify addition; Verify subtraction'):
    with tempfile.TemporaryDirectory(prefix='cinnamon-goal-review-') as root:
        env = dict(PATH=os.environ['PATH'], HOME=root, CINNAMON_CONFIG_DIR=root,
                   XDG_STATE_HOME=root, XDG_RUNTIME_DIR=root, TERM='xterm-256color', CINNAMON_CLASSIFY='off')
        subprocess.run([binary, 'settings', 'trust', 'add'], cwd=root, env=env,
                       check=True, stdout=subprocess.DEVNULL)
        with ThreadingHTTPServer(('127.0.0.1', 0), Mock) as server:
            server.calls, server.reviews = 0, []
            server.script, server.report = script, report
            server.weak, server.truncated = weak, truncated
            threading.Thread(target=server.serve_forever, daemon=True).start()
            local_url = f'http://127.0.0.1:{server.server_port}'
            env['CINNAMON_DECIDER'] = local_url
            args = ['--base-url', local_url + '/v1', '--model', 'mock-1']
            try:
                with pexpect.spawn(binary, args, env=env, cwd=root,
                                   dimensions=(40, 160), encoding='utf8', timeout=10) as proc:
                    proc.expect_exact('Ask cinnamon')
                    proc.delaybeforesend = None
                    proc.send('/goal --review ' + goal + '\r')
                    proc.expect_exact(expected)
                    if eval_text:
                        proc.send('/eval\r')
                        proc.expect_exact(eval_text)
                    assert server.calls == 2, (name, server.calls)
                    assert len(server.reviews) == (1 if post else 0), (name, server.reviews)
                    if post:
                        request = server.reviews[0]
                        assert set(request['questions']) == {'test1', 'report1', 'test2', 'report2'}, request
                        state = request['state']
                        for term in ('Verify addition', 'Verify subtraction', 'python3', 'assert', report):
                            assert term in state, (name, term, state)
                        assert 'GOAL: DONE' not in state
                    proc.send('/exit\r')
                    proc.expect(pexpect.EOF)
            finally:
                server.shutdown()


def main():
    binary = str(Path(sys.argv[1] if len(sys.argv) > 1 else 'zig-out/bin/cinnamon').resolve())
    both = ("m.verify goal1 python3 -c 'assert 2 + 2 == 4'\n"
            "m.verify goal2 python3 -c 'assert 9 - 4 == 5'")
    report = 'Verified addition and subtraction; both commands passed.'
    run_case(binary, 'positive', both, report,
             expected='Goal done in')
    run_case(binary, 'weak subtraction', both, report, weak='test2',
             eval_text='goal2: weak check')
    run_case(binary, 'report gap', both, 'Subtraction verified; addition omitted.',
             weak='report1', eval_text='goal1: report gap')
    run_case(binary, 'truncated', both, report, truncated=True,
             expected='Goal paused: completion review unavailable')
    run_case(binary, 'direct file', 'echo hello > answer.txt; m.verify goal1 test -s answer.txt',
             'Created answer.txt.', goal='Create answer.txt', expected='Goal done in', post=False)
    run_case(binary, 'missing label',
             "m.verify other python3 -c 'assert 2 + 2 == 4'\n"
             "m.verify goal2 python3 -c 'assert 9 - 4 == 5'", report, post=False)
    run_case(binary, 'fake verify', 'm.verify goal1 true\nm.verify goal2 test 5 = 5', report,
             post=False, eval_text='goal1 [trivial]')


if __name__ == '__main__':
    main()
