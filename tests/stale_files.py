#!/usr/bin/env python3
"""Files changed under the model arrive as a diff, at no extra request.

The mock provider itself changes files between requests, the way another
agent or an editor would: a hook runs when a request arrives, before the
reply goes back, so the next request is the first one that can know.
"""
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
import json
import os
import subprocess
import sys
import tempfile
import threading

NOTE = 'files changed on disk since you read them'
LINES = 'alpha\nbravo\ncharlie\ndelta\necho\nfoxtrot\ngolf\n'


class Chat(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def respond(self, data, kind):
        self.send_response(200)
        self.send_header('Content-Type', kind)
        self.send_header('Content-Length', str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        self.respond(b'{"data":[{"id":"mock-1","context_window":200000}]}', 'application/json')

    def do_POST(self):
        body = self.rfile.read(int(self.headers['Content-Length']))
        self.server.calls += 1
        self.server.bodies.append(json.loads(body))
        hook = self.server.hooks.get(self.server.calls)
        if hook:
            hook()
        if self.server.calls <= len(self.server.scripts):
            spec = self.server.scripts[self.server.calls - 1]
            if isinstance(spec, list):
                calls = [{'index': i, 'id': f'run{self.server.calls}_{i}', 'type': 'function',
                          'function': {'name': name, 'arguments': json.dumps(args)}}
                         for i, (name, args) in enumerate(spec)]
            else:
                calls = [{'index': 0, 'id': f'run{self.server.calls}', 'type': 'function',
                          'function': {'name': 'execute', 'arguments': json.dumps({'script': spec})}}]
            delta = {'tool_calls': calls}
            finish = 'tool_calls'
        else:
            delta = {'content': 'Done.'}
            finish = 'stop'
        events = [{'choices': [{'delta': delta, 'finish_reason': None}]},
                  {'choices': [{'delta': {}, 'finish_reason': finish}]}]
        text = ''.join(f'data: {json.dumps(e)}\n\n' for e in events) + 'data: [DONE]\n\n'
        self.respond(text.encode(), 'text/event-stream')


def notes(body):
    return [m['content'] for m in body['messages']
            if isinstance(m.get('content'), str) and NOTE in m['content']]


def main():
    binary = str(Path(sys.argv[1] if len(sys.argv) > 1 else 'zig-out/bin/cinnamon').resolve())
    with HTTPServer(('127.0.0.1', 0), Chat) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()

        def run(name, files, scripts, hooks=None):
            with tempfile.TemporaryDirectory() as home, tempfile.TemporaryDirectory() as root:
                for path, text in files.items():
                    Path(root, path).parent.mkdir(parents=True, exist_ok=True)
                    Path(root, path).write_text(text)
                env = dict(HOME=home, CINNAMON_CONFIG_DIR=home, XDG_STATE_HOME=home,
                           XDG_RUNTIME_DIR=home, PATH=os.environ['PATH'],
                           CINNAMON_DECIDER='off')
                server.calls, server.bodies, server.scripts = 0, [], scripts
                server.hooks = {at: (lambda fn=fn: fn(Path(root))) for at, fn in (hooks or {}).items()}
                got = subprocess.run([binary, '--base-url', f'http://127.0.0.1:{server.server_port}/v1',
                                      '--model', 'mock-1', '-p', 'go'], env=env, cwd=root,
                                     capture_output=True, text=True, timeout=30)
                assert got.returncode == 0, (name, got.stderr)
                # One request per script, plus the answer: the note rides a
                # request that was happening anyway.
                assert server.calls == len(scripts) + 1, (name, server.calls)
                assert 'seen\t' not in got.stdout + got.stderr, (name, got.stderr)
                return server.bodies

        try:
            # A small change to each file read, one of them from a
            # subdirectory, comes back as a diff with its path.
            def changed(root):
                (root / 'notes.txt').write_text(LINES.replace('charlie', 'charlie changed')
                                                .replace('delta\n', 'delta\ninserted line\n'))
                (root / 'sub/inner.txt').write_text('inner one\ninner two changed\n')
            bodies = run('small diff', {'notes.txt': LINES, 'sub/inner.txt': 'inner one\ninner two\n'},
                         [[('read', {'path': 'notes.txt'}), ('read', {'path': 'sub/inner.txt', 'hash': True})], 'printf ok'], {2: changed})
            assert not notes(bodies[1]), bodies[1]
            (note,) = notes(bodies[2])
            for wanted in ('"notes.txt" changed:', '@@ -', ' alpha', '-charlie', '+charlie changed',
                           '+inserted line', '"sub/inner.txt" changed:', '-inner two', '+inner two changed'):
                assert wanted in note, (wanted, note)
            print('ok small diff')

            # The model's own edit moves the baseline, so a later diff
            # covers only what somebody else did.
            bodies = run('own edit', {'notes.txt': LINES},
                         [[('read', {'path': 'notes.txt'})],
                          [('edit', {'path': 'notes.txt', 'old': 'bravo', 'new': 'bravo mine'}),
                           ('write', {'path': 'made.txt', 'content': 'made one\nmade two\n'})],
                          'printf ok'],
                         {3: lambda root: ((root / 'notes.txt').write_text(
                             (root / 'notes.txt').read_text().replace('golf', 'golf theirs')),
                             (root / 'made.txt').write_text('made one\nmade two theirs\n'))})
            assert not notes(bodies[2]), bodies[2]
            (note,) = notes(bodies[3])
            assert '+golf theirs' in note and '+made two theirs' in note and 'bravo mine' not in note, note
            print('ok own edit')

            # A rewrite is a plain instruction to reread, with none of the
            # new text in it.
            big = ''.join(f'line {i:03d} original content here\n' for i in range(120))
            bodies = run('large change', {'big.txt': big}, [[('read', {'path': 'big.txt'})], 'printf ok'],
                         {2: lambda root: (root / 'big.txt').write_text(big.replace('original', 'replaced-token'))})
            (note,) = notes(bodies[2])
            assert '"big.txt" changed' in note and 'reread' in note, note
            assert 'replaced-token' not in note and '@@' not in note, note
            print('ok large change')

            bodies = run('deletion', {'notes.txt': LINES}, [[('read', {'path': 'notes.txt'})], 'printf ok'],
                         {2: lambda root: (root / 'notes.txt').unlink()})
            (note,) = notes(bodies[2])
            assert '"notes.txt" was deleted' in note, note
            print('ok deletion')

            # A touched file with the same contents adds nothing.
            bodies = run('unchanged', {'notes.txt': LINES}, [[('read', {'path': 'notes.txt'})], 'printf ok'],
                         {2: lambda root: os.utime(root / 'notes.txt', (2_000_000_000, 2_000_000_000))})
            assert not any(notes(b) for b in bodies), bodies
            print('ok unchanged')

            # A cat inside a script isn't a read cinnamon can claim.
            bodies = run('cat only', {'notes.txt': LINES}, ['cat notes.txt', 'printf ok'],
                         {2: lambda root: (root / 'notes.txt').write_text(LINES + 'hotel\n')})
            assert not any(notes(b) for b in bodies), bodies
            print('ok cat only')

            # Only the lines read come back as a diff; a change elsewhere
            # is named without its text.
            many = ''.join(f'line {i:02d} original\n' for i in range(1, 61))
            def elsewhere(root):
                (root / 'many.txt').write_text(many.replace('line 12 original', 'line 12 inside')
                                               .replace('line 50 original', 'line 50 outside-token'))
            bodies = run('range read', {'many.txt': many}, [[('read', {'path': 'many.txt', 'offset': 10, 'limit': 5})], 'printf ok'], {2: elsewhere})
            (note,) = notes(bodies[2])
            assert '+line 12 inside' in note and 'outside the lines you read' in note, note
            assert 'outside-token' not in note, note
            print('ok range read')

            # An env file and a file that stopped being text get the reread
            # note rather than bytes.
            def hidden(root):
                (root / '.env').write_text('API_KEY=sk-newsecretvalue1234567890\n')
                (root / 'notes.txt').write_bytes(b'alpha\x00\xff binary now\n')
            bodies = run('env and binary',
                         {'.env': 'API_KEY=sk-oldsecretvalue1234567890\n', 'notes.txt': LINES},
                         [[('read', {'path': '.env'}), ('read', {'path': 'notes.txt'})], 'printf ok'], {2: hidden})
            (note,) = notes(bodies[2])
            assert '".env" changed' in note and '"notes.txt" changed' in note, note
            assert note.count('reread') == 2 and 'secretvalue' not in note, note
            print('ok env and binary')
            # Between turns is where an editor usually lands. The editor
            # protocol gives a second prompt without a terminal, and its
            # one request carries the diff.
            with tempfile.TemporaryDirectory() as home, tempfile.TemporaryDirectory() as root:
                Path(root, 'notes.txt').write_text(LINES)
                env = dict(HOME=home, CINNAMON_CONFIG_DIR=home, XDG_STATE_HOME=home,
                           XDG_RUNTIME_DIR=home, PATH=os.environ['PATH'],
                           CINNAMON_DECIDER='off')
                server.calls, server.bodies = 0, []
                server.scripts, server.hooks = [[('read', {'path': 'notes.txt'})]], {}
                proc = subprocess.Popen([binary, 'acp', '--base-url',
                                         f'http://127.0.0.1:{server.server_port}/v1', '--model', 'mock-1'],
                                        cwd=root, env=env, stdin=subprocess.PIPE,
                                        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
                ident = 0

                def call(method, **params):
                    nonlocal ident
                    ident += 1
                    proc.stdin.write(json.dumps({'jsonrpc': '2.0', 'id': ident, 'method': method,
                                                 'params': params}) + '\n')
                    proc.stdin.flush()
                    while True:
                        line = proc.stdout.readline()
                        assert line, proc.stderr.read()
                        message = json.loads(line)
                        if message.get('id') == ident:
                            return message['result']

                try:
                    call('initialize', protocolVersion=1, clientCapabilities={})
                    session = call('session/new', cwd=root, mcpServers=[])['sessionId']
                    call('session/prompt', sessionId=session,
                         prompt=[{'type': 'text', 'text': 'read it'}])
                    assert server.calls == 2 and not any(notes(b) for b in server.bodies)
                    Path(root, 'notes.txt').write_text(LINES.replace('echo', 'echo in an editor'))
                    call('session/prompt', sessionId=session,
                         prompt=[{'type': 'text', 'text': 'carry on'}])
                    assert server.calls == 3, server.calls
                    (note,) = notes(server.bodies[2])
                    assert '-echo' in note and '+echo in an editor' in note, note
                    print('ok between turns')
                finally:
                    proc.stdin.close()
                    proc.wait(timeout=10)
        finally:
            server.shutdown()


if __name__ == '__main__':
    main()
