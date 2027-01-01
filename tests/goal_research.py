"""Offline PTY replay: /autoresearch discovers, measures and validates a mesh point."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
from http.server import ThreadingHTTPServer

import pexpect
from goal_clarify import Chat, latest_user, sse


class Mock(Chat):
    def do_POST(self):
        messages = json.loads(self.rfile.read(int(self.headers['Content-Length'])))['messages']
        self.server.chats.append(messages)
        turn = len(self.server.chats)
        if turn == 1:
            script = """cat > autoresearch.metrics <<'LOG'
metric loss lower
baseline 4
#axis constant zero two
#point baseline 0
#budget 2
#require check
#challenge baseline check pass
LOG
m.tradeoff --search autoresearch.metrics"""
        elif turn == 2:
            script = """cat >> autoresearch.metrics <<'LOG'
#trial exact baseline use two
#point exact 1
LOG
m.verify loss python3 -c 'assert (2 - 2)**2 == 0'
cat >> autoresearch.metrics <<'LOG'
exact 0
#challenge exact check pass
#result exact kept
LOG
m.tradeoff --search autoresearch.metrics"""
        else:
            self.respond(sse({'content': 'Checked both points.\nGOAL: DONE'}, 'stop'), 'text/event-stream')
            return
        call = {'index': 0, 'id': f't{turn}', 'type': 'function',
                'function': {'name': 'execute', 'arguments': json.dumps({'script': script})}}
        self.respond(sse({'tool_calls': [call]}, 'tool_calls'), 'text/event-stream')


def main():
    binary = str(Path(sys.argv[1] if len(sys.argv) > 1 else 'zig-out/bin/sairen').resolve())
    with tempfile.TemporaryDirectory() as root, ThreadingHTTPServer(('127.0.0.1', 0), Mock) as server:
        server.chats = []
        env = dict(PATH=os.environ['PATH'], HOME=root, SAIREN_CONFIG_DIR=root,
                   XDG_STATE_HOME=root, XDG_RUNTIME_DIR=root, TERM='xterm-256color',
                   SAIREN_DECIDER='off', SAIREN_CLASSIFY='off')
        args = ['--base-url', f'http://127.0.0.1:{server.server_port}/v1', '--model', 'mock-1']
        subprocess.run([binary, 'settings', 'trust', 'add'], cwd=root, env=env,
                       check=True, stdout=subprocess.DEVNULL)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            with pexpect.spawn(binary, args, env=env, cwd=root, dimensions=(40, 160),
                               encoding='utf8', timeout=15) as proc:
                proc.expect_exact('Ask sairen')
                proc.send('/autoresearch minimize squared error for constant zero or two\r')
                proc.expect_exact('Autoresearch done in')
                assert len(server.chats) == 3
                assert 'm.tradeoff --search' in latest_user(server.chats[0])
                for messages, expected in zip(server.chats[1:], ['"next_id":1', '"status":"EXHAUSTED"']):
                    assert expected in messages[-1]['content'], messages[-1]
                assert '"validated":["exact"]' in server.chats[-1][-1]['content']
                proc.send('/exit\r')
                proc.expect(pexpect.EOF)
        finally:
            server.shutdown()
    print('ok /autoresearch PTY, two real m.tradeoff calls and validated exhaustion')


if __name__ == '__main__':
    main()
