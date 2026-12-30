#!/usr/bin/env python3
"""Offline Linux interactive RSS soak with real m.edit, ZLS, and /new."""
import argparse
from http.server import HTTPServer
import json
import os
from pathlib import Path
import pexpect
import shutil
import subprocess
import tempfile
import threading

from goal_evidence import Chat


class Provider(Chat):
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        self.server.calls += 1
        turn = (self.server.calls + 1) // 2
        last = body['messages'][-1]
        if last['role'] == 'user':
            script = (f"m.edit sample.zig 'const value = {turn-1};' 'const value = {turn};'\n"
                      f"printf '%08192d\\nverified-{turn}\\n' 1")
            fn = {'name': 'execute', 'arguments': json.dumps({'script': script})}
            call = {'index': 0, 'id': f'edit{turn}', 'type': 'function', 'function': fn}
            delta, finish = {'tool_calls': [call]}, 'tool_calls'
        elif last['role'] == 'tool' and f'verified-{turn}\n' in last['content']:
            delta, finish = {'content': f'CompletedTurn{turn:06d}.'}, 'stop'
        else:
            self.send_error(400, 'unexpected tool result')
            return
        events = [{'choices': [{'delta': d, 'finish_reason': f}]}
                  for d, f in [(delta, None), ({}, finish)]]
        data = ''.join(f'data: {json.dumps(e)}\n\n' for e in events) + 'data: [DONE]\n\n'
        self.respond(data.encode(), 'text/event-stream')


def sample(pid, turn):
    proc = Path(f'/proc/{pid}')
    stats = {line.split(':')[0]: int(line.split()[1]) for line in (proc / 'status').read_text().splitlines()
             if line.startswith(('VmRSS:', 'VmHWM:'))}
    children = (proc / 'task' / str(pid) / 'children').read_text().split()
    names = []
    for child in children:
        try:
            status = Path(f'/proc/{child}/status').read_text().splitlines()
        except FileNotFoundError:
            continue
        if any(line.startswith('State:\tZ') for line in status):
            raise RuntimeError(f'unreaped child: {child}')
        names.append(status[0].split()[-1])
    if 'zls' not in names:
        raise RuntimeError(f'expected ZLS, got {names}')
    fds = len(list((proc / 'fd').iterdir()))
    print(f"turn={turn} rss_kib={stats['VmRSS']} peak_kib={stats['VmHWM']} fds={fds} children={names}", flush=True)
    return stats['VmRSS'], fds


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('binary', type=Path, nargs='?', default='zig-out/bin/cinnamon')
    parser.add_argument('--cycles', type=int, default=10)
    parser.add_argument('--turns', type=int, default=25, help='turns between /new commands')
    args = parser.parse_args()
    if args.cycles < 2 or args.turns < 1 or not shutil.which('zls'):
        parser.error('need zls, at least two cycles, and at least one turn')
    exe = str(args.binary.resolve(strict=True))
    with tempfile.TemporaryDirectory() as root, HTTPServer(('127.0.0.1', 0), Provider) as server:
        cwd = Path(root) / 'work'
        cwd.mkdir()
        source = cwd / 'sample.zig'
        source.write_text('const value = 0;\n' + ''.join(f'const entry{i} = {i};\n' for i in range(1500)))
        env = dict(PATH=os.environ['PATH'], HOME=root, TERM='xterm-256color',
                   XDG_STATE_HOME=root, XDG_RUNTIME_DIR=root, CINNAMON_CONFIG_DIR=root, CINNAMON_LSP='1')
        subprocess.run([exe, 'settings', 'trust', 'add'], cwd=cwd, env=env, check=True, stdout=subprocess.DEVNULL)
        server.calls = 0
        threading.Thread(target=server.serve_forever, daemon=True).start()
        url = f'http://127.0.0.1:{server.server_port}/v1'
        samples = []
        try:
            with pexpect.spawn(exe, ['--base-url', url, '--model', 'mock-1'], env=env, cwd=str(cwd),
                               dimensions=(40, 160), encoding='utf8', timeout=12) as p:
                p.delaybeforesend = None
                p.expect_exact('Ask cinnamon')
                for cycle in range(args.cycles):
                    if cycle:
                        p.send('/new\r')
                        p.expect_exact('Ask cinnamon')
                    for i in range(args.turns):
                        turn = cycle * args.turns + i + 1
                        p.send(f'change value to {turn}\r')
                        p.expect_exact(f'CompletedTurn{turn:06d}.')
                        p.expect_exact('Ask cinnamon')
                    samples.append(sample(p.pid, turn))
                p.send('/exit\r')
                p.expect(pexpect.EOF)
            if p.exitstatus != 0 or server.calls != turn * 2 or not source.read_text().startswith(f'const value = {turn};'):
                raise RuntimeError('unexpected process status, request count or final edit')
            print(f'ok turns={turn} requests={server.calls} rss_delta_kib={samples[-1][0]-samples[0][0]}')
        finally:
            server.shutdown()


if __name__ == '__main__':
    main()
