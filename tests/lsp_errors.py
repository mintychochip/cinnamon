#!/usr/bin/env python3
"""An edit's result carries the errors it caused, at no extra request (run after zig build)."""
from http.server import HTTPServer
from pathlib import Path
import json
import os
import subprocess
import sys
import tempfile
import threading
import time

import pexpect

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'bench'))
from goal_evidence import Chat

NOTE = '[cinnamon: language server:'
# A word like BADx is an error, and `mode` in the project says how to answer.
SERVER = r'''#!/usr/bin/env python3
import json, os, re, sys, threading, time
open('pid', 'w').write(str(os.getpid()))
lock = threading.Lock()
def send(**m):
    body = json.dumps({'jsonrpc': '2.0', **m}).encode()
    with lock:
        sys.stdout.buffer.write(b'Content-Length: %d\r\n\r\n' % len(body) + body)
        sys.stdout.buffer.flush()
def publish(uri, text, version):
    found = [(1, i, f"Property '{w}' does not exist") for i, line in enumerate(text.split('\n')) for w in re.findall(r'BAD\w+', line)]
    found.append((2, 0, 'only a warning'))
    params = {'uri': uri, 'diagnostics': [{'severity': s, 'message': m, 'range': {'start': {'line': i, 'character': 0}, 'end': {'line': i, 'character': 1}}} for s, i, m in found]}
    if version is not None:
        params['version'] = version
    send(method='textDocument/publishDiagnostics', params=params)
while line := sys.stdin.buffer.readline():
    size = int(line.split(b':')[1])
    sys.stdin.buffer.readline()
    m = json.loads(sys.stdin.buffer.read(size))
    method, p = m.get('method'), m.get('params') or {}
    with open('log', 'a') as log:
        log.write(f'{method}\n')
    mode = open('mode').read().strip()
    if method == 'initialize':
        send(id=m['id'], result={'capabilities': {'semanticTokensProvider': {'legend': {'tokenTypes': ['parameter']}}}})
    elif method == 'textDocument/semanticTokens/full':
        if mode != 'mute':
            send(id=m['id'], result={'data': []})
    elif method in ('textDocument/didOpen', 'textDocument/didChange'):
        doc = p['textDocument']
        uri, version = doc['uri'], doc['version']
        text = doc['text'] if 'text' in doc else p['contentChanges'][0]['text']
        if mode == 'crash':
            publish(uri, text, version)
            os._exit(1)
        if mode == 'late':
            threading.Timer(.6, publish, (uri, text, version)).start()
        elif mode == 'stale':
            publish(uri, text, version - 1)
        elif mode == 'recovers':
            publish(uri, text + '\nBADstale', version - 1)
            publish(uri, text, version)
        elif mode == 'unversioned':
            publish(uri, text, None)
        else:
            publish(uri, text, version)
            if mode == 'others' and uri.endswith('a.ts'):
                publish(uri.replace('a.ts', 'b.ts'), open('b.ts').read(), None)
'''
READ = 'm.read a.ts\nsleep 0.6'
ADD = "m.edit a.ts '// here' 'x.BADnew'"
NEW = '1 new error: "a.ts":3 "Property \'BADnew\' does not exist"]'

# Each step is a script, the mode it runs in, and what its result says.
CASES = [
    ('new, old, fixed', [
        (READ, 'on', None), (ADD, 'on', NEW),
        ("m.edit a.ts 'one' $'zero\\none'", 'on', None),
        ("m.edit a.ts 'x.BADnew' 'x'", 'on', None),
        ("m.edit a.ts 'y.BADold' 'y'", 'on', None),
        ("m.edit a.ts 'x' 'x.BADnew'", 'on', '1 new error: "a.ts":4')]),
    ('no baseline', [('m.write new.ts <<< x.BADone', 'on', '1 error now, with no earlier check to compare: "new.ts":1')]),
    ('at most five', [(READ, 'on', None), ("m.write a.ts < <(printf 'BAD%s\\n' a b c d e f g)", 'on', '7 new errors:')]),
    ('deletion', [(READ, 'on', None), ("m.edit a.ts $'\\n// here' ''", 'on', None)]),
    ('late', [(READ, 'late', None), (ADD, 'late', None), ("m.edit a.ts one two", 'late', None)]),
    ('late, then a longer script', [(READ, 'late', None), (ADD + '\nsleep 0.8', 'late', NEW)]),
    ('stale version', [(READ, 'on', None), (ADD, 'stale', None)]),
    ('stale, then current', [(READ, 'on', None), (ADD, 'recovers', NEW)]),
    ('no versions', [(READ, 'unversioned', None), (ADD, 'unversioned', NEW)]),
    ('crash', [(READ, 'on', None), (ADD, 'crash', None), ("m.edit a.ts one two", 'on', None)]),
    ('resting', [(READ, 'on', None), (ADD, 'mute', None)]),
    ('another file', [(READ, 'others', None), ('sleep 0.1; printf x.BADthere > b.ts\n' + "m.edit a.ts one two", 'others',
                      '1 new error: "b.ts":1 "Property \'BADthere\'')]),
    ('changed again by a command', [(READ, 'on', None), (ADD + "\nsed -i s/BADnew/ok/ a.ts", 'on', None)]),
    ('fixed by a later edit', [(READ, 'on', None), (ADD + "\nm.edit a.ts BADnew ok", 'on', None)]),
    ('two files', [(READ, 'on', None), (ADD + "\nm.write c.ts <<< BADc", 'on', NEW[:-1])]),
    ('a failed script', [(READ, 'on', None), (ADD + '\nfalse', 'on', NEW)]),
    ('nothing to ask about', [(READ, 'on', None), ('m.write a.md <<< BADx', 'on', None), ('printf ready', 'on', None)]),
]


class Model(Chat):
    def do_POST(self):
        s = self.server
        body = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        if s.calls:
            s.waits.append(time.time() - float((s.root / 'end').read_text()))
        s.bodies.append(body)
        s.calls += 1
        if s.calls <= len(s.steps):
            script, mode, _ = s.steps[s.calls - 1]
            (s.root / 'mode').write_text(mode)
            script = "trap 'date +%s.%N > end' EXIT\n" + script
            delta = {'tool_calls': [{'index': 0, 'id': f'run{s.calls}', 'type': 'function',
                     'function': {'name': 'execute', 'arguments': json.dumps({'script': script})}}]}
            finish = 'tool_calls'
        else:
            delta, finish = {'content': 'All-finished.'}, 'stop'
        events = [{'choices': [{'delta': delta, 'finish_reason': None}]},
                  {'choices': [{'delta': {}, 'finish_reason': finish}]}]
        self.respond((''.join(f'data: {json.dumps(e)}\n\n' for e in events) + 'data: [DONE]\n\n').encode(), 'text/event-stream')


def session(server, binary, steps, *flags):
    with tempfile.TemporaryDirectory() as home, tempfile.TemporaryDirectory() as where:
        root = server.root = Path(where).resolve()
        bin_ = Path(home) / 'bin'
        bin_.mkdir()
        (bin_ / 'typescript-language-server').write_text(SERVER)
        (bin_ / 'typescript-language-server').chmod(0o755)
        (root / 'a.ts').write_text('one\ny.BADold\n// here\n')
        (root / 'b.ts').write_text('fine\n')
        (root / 'mode').write_text('on')
        server.steps, server.calls, server.bodies, server.waits = steps, 0, [], []
        env = dict(HOME=home, CINNAMON_CONFIG_DIR=home, XDG_STATE_HOME=home, XDG_RUNTIME_DIR=home, TERM='xterm-256color',
                   PATH=f"{bin_}:{os.environ['PATH']}", LAYA_API_BASE='http://127.0.0.1:9')
        subprocess.run([binary, 'settings', 'trust', 'add'], cwd=root, env=env, check=True, stdout=subprocess.DEVNULL)
        args = ['--base-url', f'http://127.0.0.1:{server.server_port}/v1', '--model', 'mock-1', *flags]
        if '-p' in flags:
            subprocess.run([binary, *args, 'go'], cwd=root, env=env, check=True, stdout=subprocess.DEVNULL, timeout=30)
        else:
            with pexpect.spawn(binary, args, env=env, cwd=str(root), dimensions=(40, 160), encoding='utf8', timeout=20) as chat:
                chat.expect_exact('Ask cinnamon')
                chat.send('go\r')
                chat.expect_exact('All-finished.')
                chat.send('/exit\r')
                chat.expect(pexpect.EOF)
        assert server.calls == len(steps) + 1, server.calls
        results = [m['content'] for m in server.bodies[-1]['messages'] if m['role'] == 'tool']
        log = (root / 'log').read_text().split() if (root / 'log').exists() else []
        if (root / 'pid').exists():
            try:
                os.kill(int((root / 'pid').read_text()), 0)
                raise AssertionError('the server outlived its session')
            except ProcessLookupError:
                pass
        return results, server.waits, log


def main():
    binary = str(Path(sys.argv[1] if len(sys.argv) > 1 else 'zig-out/bin/cinnamon').resolve())
    with HTTPServer(('127.0.0.1', 0), Model) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            for name, steps in CASES:
                results, waits, log = session(server, binary, steps)
                for (_, _, wanted), result in zip(steps, results, strict=True):
                    assert result.count(NOTE) == int(wanted is not None) and (wanted or '') in result, (name, wanted, results)
                    assert 'only a warning' not in result and 'BADstale' not in result, (name, results)
                took = ' '.join(f'{w * 1000:.0f}' for w in waits)
                # The rest is the session's own work around a result.
                assert max(waits) < .25 + .15, (name, took)
                if name == 'late':
                    assert waits[2] < .15, ('a slow server is waited for once', took)
                if name == 'at most five':
                    assert results[-1].count('does not exist') == 5 and '; 2 more]' in results[-1], results
                if name == 'two files':
                    assert '1 error now, with no earlier check to compare: "c.ts":1' in results[-1], results
                if name == 'nothing to ask about':
                    assert max(waits[1:]) < .15 and 'textDocument/didChange' not in log, (took, log)
                print(f'ok {name} (ms after each script: {took})')
            for name, flags in (('-p', ['-p']), ('sandbox', ['--sandbox'])):
                results, _, log = session(server, binary, [('m.write new.ts <<< x.BADone', 'on', None)], *flags)
                assert NOTE not in str(results) and not log, (name, results, log)
                print('ok no server with', name)
        finally:
            server.shutdown()


if __name__ == '__main__':
    main()
