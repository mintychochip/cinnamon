#!/usr/bin/env python3
"""Offline integration coverage for m.batch and isolated patch scheduling."""
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

binary = Path(sys.argv[1] if len(sys.argv) > 1 else 'zig-out/bin/cinnamon').resolve(strict=True)
barrier = None
lock = threading.Lock()
first_children = 0
third_started = threading.Event()


class Mock(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        global first_children
        body = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        messages = body['messages']
        global result
        call = None
        prompt = next(m['content'] for m in messages if m['role'] == 'user')
        if messages[-1]['role'] == 'tool':
            if prompt.startswith('Run '):
                result = messages[-1]['content']
                if 'merged ' in result:
                    owners = subprocess.check_output([binary,'inbox','owners','a.txt'],cwd=repo,env=env,text=True)
                    result += '\nOWNER: ' + owners
        elif prompt.startswith('Run '):
            call = {'name': 'execute', 'arguments': json.dumps({'script': prompt[4:]})}
        elif prompt.startswith('Edit only these exact paths:'):
            target = prompt.split(': ',1)[1].split('. Source-only',1)[0]
            with lock:
                first_children += 1
            if barrier is not None:
                barrier.wait(timeout=10)
            if 'hold-first' in prompt:
                assert third_started.wait(timeout=8)
            if 'release-first' in prompt:
                third_started.set()
            if 'rogue' in prompt:
                target = 'rogue.txt'
            if 'write-v1' in prompt:
                call = {'name': 'write', 'arguments': json.dumps({'path': target, 'content': 'from one\n'})}
            elif 'write-v2' in prompt:
                call = {'name': 'write', 'arguments': json.dumps({'path': target, 'content': 'from two\n'})}
            elif 'no-patch' not in prompt:
                call = {'name': 'write', 'arguments': json.dumps({'path': target, 'content': f'new {target[0]}\n'})}
        if call is None:
            delta, finish = {'content': 'done'}, 'stop'
        else:
            delta, finish = {'tool_calls': [{'index': 0, 'type': 'function', 'id': 'batch-test', 'function': call}]}, 'tool_calls'
        self.send_response(200)
        self.send_header('Content-Type', 'text/event-stream')
        self.end_headers()
        for d, f in [(delta, None), ({}, finish)]:
            self.wfile.write(f"data: {json.dumps({'choices': [{'delta': d, 'finish_reason': f}]})}\n\n".encode())
        self.wfile.write(b'data: [DONE]\n\n')


def invoke(tasks, apply=True, jobs=2, extra=''):
    global result
    result = ''
    parts = [f'm.batch --jobs {jobs}']
    if apply:
        parts.append('--apply')
    if extra:
        parts.append(extra)
    script = ' '.join(parts) + " <<'TASKS'\n" + tasks + "\nTASKS"
    out = subprocess.run([binary, '--base-url', url, '--model', 'mock', '-p', 'Run ' + script],
                         cwd=repo, env=env, text=True, capture_output=True, timeout=30)
    layers.update(re.findall(r'workspace=([a-zA-Z0-9]{10})',result))
    assert out.returncode == 0 and result, out.stderr[-1200:]
    return result


with tempfile.TemporaryDirectory() as tmp, ThreadingHTTPServer(('127.0.0.1', 0), Mock) as server:
    threading.Thread(target=server.serve_forever, daemon=True).start()
    url = f'http://127.0.0.1:{server.server_port}/v1'
    env = {k: v for k, v in os.environ.items() if not k.startswith(('CINNAMON_', 'GIT_')) and 'API_KEY' not in k}
    env.update(CINNAMON_CONFIG_DIR=tmp + '/config', XDG_STATE_HOME=tmp + '/state',
               XDG_RUNTIME_DIR=tmp + '/runtime', TMUX_TMPDIR=tmp, TERM='xterm-256color')
    repo = Path(tmp) / 'repo'
    repo.mkdir()
    subprocess.run(['git', 'init', '-q'], cwd=repo, env=env, check=True)
    subprocess.run(['git', '-c', 'user.name=test', '-c', 'user.email=t@example.org', 'commit', '-qm', 'base', '--allow-empty'], cwd=repo, env=env, check=True)
    (repo / 'a.txt').write_text('old a\n')
    (repo / 'b.txt').write_text('old b\n')
    subprocess.run(['git', 'add', '.'], cwd=repo, env=env, check=True)
    subprocess.run(['git', '-c', 'user.name=test', '-c', 'user.email=t@example.org', 'commit', '-qm', 'files'], cwd=repo, env=env, check=True)
    layers = set()
    try:
        tasks = 'a.txt | write a\nb.txt | write b'
        barrier = threading.Barrier(2)
        preview = invoke(tasks, False)
        assert first_children == 2 and not barrier.broken and len(layers) == 2 and 'preview only' in preview, preview
        assert (repo / 'a.txt').read_text() == 'old a\n' and (repo / 'b.txt').read_text() == 'old b\n'
        barrier = None
        assert 'overlapping claims' in invoke('a.txt | first\na.txt/child | second')
        assert first_children == 2
        assert 'child failed' in invoke('a.txt | no-patch\nb.txt | never-start', jobs=1)
        assert first_children == 3
        if subprocess.call(['bash', '-c', '(( BASH_VERSINFO[0]*100+BASH_VERSINFO[1] >= 501 ))']) == 0:
            preview = invoke('a.txt | hold-first\nb.txt | write b\nc.txt | release-first', False)
            assert 'preview only' in preview and third_started.is_set(), preview
        failed = invoke('a.txt | write a\nb.txt | rogue')
        assert 'undeclared or unsupported change' in failed, failed
        assert (repo / 'a.txt').read_text() == 'old a\n' and not (repo / 'rogue.txt').exists()
        applied = invoke(tasks)
        assert 'OWNER: ' in applied and 'no other recent editor' not in applied, applied
        report = json.loads(subprocess.check_output([binary,'trace','analyze','--last','1','--json'],env=env))['tasks'][0]
        assert sorted(report['root_edited_files']) == ['a.txt','b.txt'], report
        assert sorted(report['child_edited_files']) == ['a.txt','b.txt'], report
        for letter in 'ab':
            assert (repo / f'{letter}.txt').read_text() == f'new {letter}\n', applied

        # Reset parent before testing --verify, --allow-overlap and --conflict.
        def reset():
            subprocess.run(['git', 'checkout', '--', 'a.txt', 'b.txt'], cwd=repo, env=env, check=True)

        reset()
        blocked = invoke(tasks, apply=True, extra="--verify 'false'")
        assert 'verify failed; not applying' in blocked, blocked
        assert (repo / 'a.txt').read_text() == 'old a\n' and (repo / 'b.txt').read_text() == 'old b\n'

        passed = invoke(tasks, apply=True, extra="--verify 'grep -qx \"new a\" a.txt && grep -qx \"new b\" b.txt'")
        assert 'verify failed' not in passed, passed
        assert (repo / 'a.txt').read_text() == 'new a\n' and (repo / 'b.txt').read_text() == 'new b\n'

        reset()
        before_bad = first_children
        bad_conflict = invoke(tasks, apply=False, extra='--conflict bogus')
        assert '--conflict requires fail, ours or theirs' in bad_conflict, bad_conflict
        assert first_children == before_bad

        overlap = 'a.txt | write-v1\na.txt | write-v2'
        reset()
        fail_overlap = invoke(overlap, apply=True, extra="--allow-overlap --conflict fail --verify 'true'")
        assert 'verify failed; not applying' in fail_overlap, fail_overlap
        assert (repo / 'a.txt').read_text() == 'old a\n', fail_overlap

        reset()
        ours_overlap = invoke(overlap, apply=True, extra='--allow-overlap --conflict ours')
        assert 'apply stopped' not in ours_overlap, ours_overlap
        assert (repo / 'a.txt').read_text() == 'from one\n', ours_overlap

        reset()
        theirs_overlap = invoke(overlap, apply=True, extra='--allow-overlap --conflict theirs')
        assert 'apply stopped' not in theirs_overlap, theirs_overlap
        assert (repo / 'a.txt').read_text() == 'from two\n', theirs_overlap

        print('ok batch concurrency, preview, apply, verify gate, overlap/conflict policies and undeclared-edit blocking')
    finally:
        for ident in layers:
            subprocess.run([binary.with_name('cinnamon-vfs'), 'destroy', ident], cwd=repo, env=env, check=True)
        server.shutdown()
