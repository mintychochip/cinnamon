#!/usr/bin/env python3
"""Real job runner and isolated workspaces, offline mock chat endpoint."""
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

binary = Path(sys.argv[1] if len(sys.argv) > 1 else 'zig-out/bin/cinnamon').resolve(strict=True)
requests = []
steps = []


class Mock(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        requests.append(json.loads(self.rfile.read(int(self.headers['Content-Length']))))
        step = steps.pop(0)
        if isinstance(step, str):
            delta, finish = {'content': step}, 'stop'
        elif isinstance(step, list) and step and isinstance(step[0], tuple):
            calls = [{'index': i, 'type': 'function', 'id': f'task{i}',
                      'function': {'name': name, 'arguments': json.dumps(args)}}
                     for i, (name, args) in enumerate(step)]
            delta, finish = {'tool_calls': calls}, 'tool_calls'
        else:
            fn = {'name': 'execute', 'arguments': json.dumps({'script': step[0]})}
            delta = {'tool_calls': [{'index': 0, 'type': 'function', 'id': 'task', 'function': fn}]}
            finish = 'tool_calls'
        self.send_response(200)
        self.send_header('Content-Type', 'text/event-stream')
        self.end_headers()
        for d, f in [(delta, None), ({}, finish)]:
            chunk = {'choices': [{'delta': d, 'finish_reason': f}]}
            self.wfile.write(f'data: {json.dumps(chunk)}\n\n'.encode())
        self.wfile.write(b'data: [DONE]\n\n')


def run(script, *child):
    requests.clear()
    steps[:] = [[script], *child, 'parent done']
    result = subprocess.run([binary, '--base-url', url, '--model', 'mock', '-p', 'test delegation'],
                            cwd=repo, env=env, text=True, capture_output=True, timeout=25)
    assert result.returncode == 0 and not steps, (result, steps)
    return '\n'.join(m['content'] for m in requests[-1]['messages'] if m['role'] in ('tool', 'user'))


with tempfile.TemporaryDirectory() as tmp, ThreadingHTTPServer(('127.0.0.1', 0), Mock) as server:
    threading.Thread(target=server.serve_forever, daemon=True).start()
    url = f'http://127.0.0.1:{server.server_port}/v1'
    env = {k: v for k, v in os.environ.items() if not k.startswith(('CINNAMON_', 'GIT_')) and 'API_KEY' not in k}
    env.update(CINNAMON_CONFIG_DIR=tmp + '/config', XDG_STATE_HOME=tmp + '/state',
               XDG_RUNTIME_DIR=tmp + '/runtime', TMUX_TMPDIR=tmp, TERM='xterm-256color')
    repo = Path(tmp) / 'child project'
    repo.mkdir()
    try:
        assert 'requires --vfs' in run('m.agent --deliverable patch nope')
        assert 'requires isolation' in run('m.agent --shared --deliverable patch nope')
        assert 'expects answer or patch' in run('m.agent --deliverable bad nope')
        assert 'inside VFS is unsupported' in run('CINNAMON_VFS_ID=nested m.agent --async nested nope')
        assert 'answer ok' in run('m.agent --shared --deliverable answer review', 'answer ok')
        for args in [['init', '-q'], ['-c', 'user.name=test', '-c', 'user.email=t@example.org',
                                    'commit', '-qm', 'base', '--allow-empty']]:
            subprocess.run(['git', *args], env=env, cwd=repo, check=True)
        out = run('m.agent --worktree --deliverable patch fix', 'only prose')
        assert 'patch deliverable missing' in out, out
        out = run('''m.agent --async build --worktree --deliverable patch --model=other <<'TASK'
Don't run $(touch injected)
Fix the file.
TASK
echo parent-continued
m.inbox wait 12''', [('write', {'path': 'file', 'content': 'new\n'}), ('execute', {'script': 'm.verify child test -s file'})], 'child answer')
        assert 'parent-continued' in out and 'child answer' in out and 'finished after' in out, out
        assert 'PATH: rg=' in requests[0]['messages'][0]['content']
        def latest():
            return json.loads(subprocess.check_output([binary, 'trace', 'analyze', '--last', '1', '--json'], env=env))['tasks'][0]
        task = latest()
        assert task['root']['requests'] == task['children']['requests'] == 2, task
        assert task['checks'] == ['child:exit=0'] and task['edited_files'] == ['file'], task
        assert requests[1]['model'] == 'other'
        assert 'depth 1 of 2' in requests[1]['messages'][0]['content']
        assert "Don't run $(touch injected)\nFix the file." in requests[1]['messages'][-1]['content']
        assert not (repo / 'injected').exists() and not (repo / 'file').exists()
        run_steps = [[('write', {'path': 'local', 'content': 'data\n'}),
                      ('execute', {'script': 'm.verify test false || :\nm.verify lint true\nm.todo done'})], 'parent done']
        requests.clear()
        steps[:] = run_steps
        result = subprocess.run([binary, '--base-url', url, '--model', 'mock', '-p', 'test delegation'],
                                cwd=repo, env=env, text=True, capture_output=True, timeout=25)
        assert result.returncode == 0 and not steps, (result, steps)
        current = latest()
        assert current['task_id'] != task['task_id'] and current['plan_done'], current
        assert current['checks'] == ['test:exit=1', 'lint:exit=0'] and current['edited_files'] == ['local'], current
        out = run('m.agent --async missing --worktree --deliverable=patch fix\nm.inbox wait 12', 'no changes')
        assert 'failed with exit 1' in out and 'patch deliverable missing' in out, out
        print('ok async answer, context, quoting, patch success and missing deliverable')
        if shutil.which('bwrap') and '--overlay-src' in subprocess.check_output(['bwrap', '--help'], text=True):
            (repo / 'file').write_text('before\n')
            for value, missing in [('before', True), ('after', False)]:
                out = run('m.agent --snapshot --deliverable patch fix', [f'echo {value} > file'], 'done')
                layer = re.search(r'kept VFS: (/tmp/cinnamon-vfs\.\w{10});', out)
                assert layer and ('patch deliverable missing' in out) == missing, out
                shutil.rmtree(layer[1])
                assert (repo / 'file').read_text() == 'before\n'
            print('ok VFS actual changes vs copy-up')
    finally:
        subprocess.run(['tmux', '-L', 'cinnamon', 'kill-server'], env=env, stderr=subprocess.DEVNULL)
        for entry in (repo / '.git/worktrees').glob('*/gitdir'):
            path = Path(entry.read_text().strip()).parent
            if re.fullmatch(r'/tmp/cinnamon-agent\.\w{10}', str(path)):
                shutil.rmtree(path)
        server.shutdown()
