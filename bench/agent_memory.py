#!/usr/bin/env python3
"""Offline Linux RSS soak: python3 bench/agent_memory.py [binary] --waves 12 --children 4.

Sample cinnamon only, at synchronized request boundaries (not lifetime peaks).
Summed child RSS counts shared pages once per process. No disk-size proxy.
"""
import argparse
from collections import Counter
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import tempfile
import threading


def rss(pid):
    for line in Path(f'/proc/{pid}/smaps_rollup').read_text().splitlines():
        if line.startswith('Rss:'):
            return int(line.split()[1])
    raise RuntimeError(f'no RSS for pid {pid}')


def check(condition, detail):
    if not condition:
        raise RuntimeError(detail)


class Mock(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        try:
            body = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
            script, text = reply(body['model'], body['messages'])
        except Exception as exc:
            errors.append(exc)
            barrier.abort()
            self.send_error(400)
            return
        if script:
            fn = {'name': 'execute', 'arguments': json.dumps({'script': script})}
            call = {'index': 0, 'type': 'function', 'id': f'call{len(body["messages"])}', 'function': fn}
            delta, finish = {'tool_calls': [call]}, 'tool_calls'
        else:
            delta, finish = {'content': text}, 'stop'
        self.send_response(200)
        self.send_header('Content-Type', 'text/event-stream')
        self.end_headers()
        for d, f in [(delta, None), ({}, finish)]:
            chunk = {'choices': [{'delta': d, 'finish_reason': f}]}
            self.wfile.write(f'data: {json.dumps(chunk)}\n\n'.encode())
        self.wfile.write(b'data: [DONE]\n\n')


def sample():
    # All children are blocked waiting for their final SSE response.
    for entry in Path('/proc').glob('[0-9]*'):
        try:
            if entry.joinpath('cwd').readlink() != repo:
                continue
            if b'--cinnamon-agent' in entry.joinpath('cmdline').read_bytes().split(b'\0'):
                live.append(int(entry.name))
        except (FileNotFoundError, PermissionError, ProcessLookupError):
            continue
    check(len(live) == args.children, f'expected {args.children} simultaneous agents, got {live}')
    samples.append((rss(parent.pid), [rss(pid) for pid in live]))


def names(wave):
    return [f'child-{wave}-{i}' for i in range(args.children)]


def reply(model, messages):
    with lock:
        turn = counts[model]
        counts[model] += 1
        wave = counts['root'] - 1
    tools = [m['content'] for m in messages if m['role'] == 'tool']
    check(len(tools) == turn, (model, turn, tools[-1:]))
    if model == 'root':
        idle = rss(parent.pid)
        if turn:
            answers = re.findall(r'done-child-\d+-\d+', tools[-1])
            check(answers == ['done-' + name for name in names(turn - 1)], tools[-1])
            check(len(samples) == turn, samples)
            for pid in live:
                check(not Path(f'/proc/{pid}').exists(), f'child {pid} survived wave {turn}')
            live.clear()
            active, children = samples[-1]
            print(f'wave={turn} parent_active={active} children={children} sum={sum(children)} '
                  f'parent_after={idle} survivors=0', flush=True)
        else:
            print(f'RSS KiB: parent_initial={idle}', flush=True)
        if turn == args.waves:
            return None, 'soak complete'
        jobs = '\n---\n'.join(f'm.agent --shared --model {name} {name}' for name in names(turn))
        return f"m.parallel <<'JOBS'\n{jobs}\nJOBS", None

    check(model in names(wave) and turn <= args.calls, (model, wave, turn))
    if turn:
        check(tools[-1].count(f'ok-{model}-{turn}\n') == 1, tools[-1][-300:])
    if turn == args.calls:
        barrier.wait(timeout=15)
        return None, 'done-' + model
    # Keep nontrivial tool output in every child's conversation until the sample.
    return f"printf '%08192d\\nok-{model}-{turn + 1}\\n' 1", None


parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('binary', type=Path, nargs='?', default=os.getenv('SOAK_EXE', 'zig-out/bin/cinnamon'))
parser.add_argument('--waves', type=int, default=12)
parser.add_argument('--children', type=int, default=4)
parser.add_argument('--calls', type=int, default=3, help='execute calls per child')
args = parser.parse_args()
if min(args.waves, args.children) < 2 or args.calls < 1:
    parser.error('need at least two waves, two children and one call')
exe = args.binary.resolve(strict=True)
lock = threading.Lock()
counts = Counter()
errors, live, samples = [], [], []
barrier = threading.Barrier(args.children, action=sample)
with tempfile.TemporaryDirectory() as tmp, ThreadingHTTPServer(('127.0.0.1', 0), Mock) as server:
    repo = Path(tmp).resolve() / 'project'
    repo.mkdir()
    env = dict(PATH=os.environ['PATH'], HOME=tmp, TMPDIR=tmp, CINNAMON_CONFIG_DIR=tmp + '/config',
               XDG_STATE_HOME=tmp + '/state', XDG_RUNTIME_DIR=tmp + '/runtime', TMUX_TMPDIR=tmp,
               TERM='xterm-256color')
    url = f'http://127.0.0.1:{server.server_port}/v1'
    parent = subprocess.Popen([exe, '--base-url', url, '--model', 'root', '-p', 'rss soak'],
                              env=env, cwd=repo, start_new_session=True, stdin=subprocess.DEVNULL,
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        output, _ = parent.communicate(timeout=150)
    finally:
        if parent.poll() is None:
            os.killpg(parent.pid, signal.SIGKILL)
            parent.wait()
        server.shutdown()
    if errors:
        raise errors[0]
    check(parent.returncode == 0 and 'soak complete' in output, output[-2000:])
    expected = {name: args.calls + 1 for wave in range(args.waves) for name in names(wave)}
    expected['root'] = args.waves + 1
    check(counts == expected and len(samples) == args.waves, counts)
    total = args.waves * args.children
    print(f'ok requests={sum(counts.values())} parent_calls={args.waves} children={total} '
          f'child_calls={total * args.calls} reaped={total}')
