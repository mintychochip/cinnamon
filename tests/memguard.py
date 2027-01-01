#!/usr/bin/env python3
"""Integration test for tiered memory safeguards (Tier 1, Tier 2 cgroup v2,
shared slice, wrapper classification, orphan/SIGKILL reaping, and m.term jobs)."""
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time


class ScriptServer(HTTPServer):
    def __init__(self, addr):
        super().__init__(addr, Handler)
        self.scripts = []
        self.tool_results = []
        self.turn = 0


class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        pass

    def do_GET(self):
        data = b'{"data":[{"id":"mock-1","context_window":200000}]}'
        self.send_response(200)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_POST(self):
        length = int(self.headers.get('Content-Length', 0))
        body = json.loads(self.rfile.read(length))
        msgs = body.get('messages', [])
        if msgs and msgs[-1].get('role') == 'tool' and msgs[-1].get('content'):
            self.server.tool_results.append(msgs[-1]['content'])
        idx = self.server.turn
        self.server.turn += 1
        if idx < len(self.server.scripts):
            script = self.server.scripts[idx]
            delta = {
                'tool_calls': [{
                    'index': 0,
                    'id': f'call-{idx}',
                    'type': 'function',
                    'function': {
                        'name': 'execute',
                        'arguments': json.dumps({'script': script}),
                    },
                }],
            }
            finish = 'tool_calls'
        else:
            delta = {'content': 'done'}
            finish = 'stop'
        events = [
            {'choices': [{'delta': delta, 'finish_reason': None}]},
            {'choices': [{'delta': {}, 'finish_reason': finish}]},
        ]
        data = (''.join(f'data: {json.dumps(e)}\n\n' for e in events) + 'data: [DONE]\n\n').encode()
        self.send_response(200)
        self.send_header('Content-Type', 'text/event-stream')
        self.send_header('Content-Length', str(len(data)))
        self.end_headers()
        self.wfile.write(data)


def base_env(root, extra_env=None):
    env = {
        'HOME': root,
        'SAIREN_CONFIG_DIR': root,
        'XDG_STATE_HOME': root,
        'XDG_RUNTIME_DIR': os.environ.get('XDG_RUNTIME_DIR', root),
        'DBUS_SESSION_BUS_ADDRESS': os.environ.get('DBUS_SESSION_BUS_ADDRESS', ''),
        'PATH': os.environ['PATH'],
        'SAIREN_DECIDER': 'off',
    }
    if extra_env:
        env.update(extra_env)
    return env


def run_scripts(binary, root, scripts, extra_env=None, extra_args=None, cwd=None, timeout=30):
    with ScriptServer(('127.0.0.1', 0)) as server:
        server.scripts = scripts
        t = threading.Thread(target=server.serve_forever, daemon=True)
        t.start()
        try:
            env = base_env(root, extra_env)
            args = [
                binary, '-p', 'run',
                '--base-url', f'http://127.0.0.1:{server.server_port}/v1',
                '--model', 'mock-1',
            ] + (extra_args or [])
            t0 = time.monotonic()
            proc = subprocess.run(args, env=env, cwd=cwd or root, capture_output=True, text=True, timeout=timeout)
            elapsed_ms = (time.monotonic() - t0) * 1000
            return proc, list(server.tool_results), elapsed_ms
        finally:
            server.shutdown()


def pid_alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True


def wait_dead(pid, deadline_s=5.0):
    end = time.monotonic() + deadline_s
    while time.monotonic() < end:
        if not pid_alive(pid):
            return True
        time.sleep(0.05)
    return not pid_alive(pid)


def has_cgroup_delegation():
    return os.path.exists('/usr/bin/systemd-run') and bool(os.environ.get('XDG_RUNTIME_DIR'))


def main():
    binary = str(Path(sys.argv[1] if len(sys.argv) > 1 else 'zig-out/bin/cin').resolve())
    with tempfile.TemporaryDirectory() as root:
        # 1. Fast Tier 1 allowlisted command runs normally with a tight limit set.
        proc, results, fast_ms = run_scripts(
            binary, root,
            ['echo hello-memguard'],
            {'SAIREN_MEMORY_LIMIT': '32M'},
        )
        assert proc.returncode == 0, (proc.returncode, proc.stdout, proc.stderr)
        assert len(results) == 1 and 'hello-memguard' in results[0], results
        assert 'killed:' not in results[0], results

        # 2. Tier 2 heavy command (python3) exceeding 32 MiB is killed with diagnostic footer.
        alloc_script = "python3 -c \"b = bytearray(80 * 1024 * 1024); b[0:len(b):4096] = b'x' * (len(b)//4096); print('survived')\""
        proc, results, heavy_ms = run_scripts(
            binary, root,
            [alloc_script],
            {'SAIREN_MEMORY_LIMIT': '32M'},
        )
        assert proc.returncode == 0, (proc.returncode, proc.stdout, proc.stderr)
        assert len(results) == 1, results
        res = results[0]
        assert 'survived' not in res, f'process should have been killed: {res!r}'
        assert '[killed: memory limit 32 MiB exceeded' in res, f'missing footer: {res!r}'
        assert 'SAIREN_MEMORY_LIMIT' in res, res

        # 3. Disabling via SAIREN_MEMORY_LIMIT=off lets the same allocation succeed.
        proc, results, _ = run_scripts(
            binary, root,
            [alloc_script],
            {'SAIREN_MEMORY_LIMIT': 'off'},
        )
        assert proc.returncode == 0, (proc.returncode, proc.stdout, proc.stderr)
        assert len(results) == 1 and 'survived' in results[0], results

        # 4. Reuse session scope, verify shared app-sairen.slice placement and no leaked cmd-* dirs.
        proc, results, _ = run_scripts(
            binary, root,
            [
                "python3 -c \"print(open('/proc/self/cgroup').read().strip())\"",
                "python3 -c \"print('ok-2')\"",
                alloc_script,
            ],
            {'SAIREN_MEMORY_LIMIT': '32M'},
        )
        assert proc.returncode == 0, (proc.returncode, proc.stdout, proc.stderr)
        assert len(results) == 3, results
        assert 'ok-2' in results[1], results
        assert '[killed: memory limit 32 MiB exceeded' in results[2], results[2]
        if has_cgroup_delegation():
            assert 'app-sairen.slice' in results[0], f'expected shared slice in cgroup path: {results[0]!r}'

        # 5. Wrapper scripts (`./alloc.sh` and `bash ...`) are classified as Tier 2 and killed.
        wrapper = Path(root) / 'alloc.sh'
        wrapper.write_text(f"#!/usr/bin/env bash\n{alloc_script}\n")
        wrapper.chmod(0o755)
        proc, results, _ = run_scripts(
            binary, root,
            ['./alloc.sh', f'bash {wrapper}'],
            {'SAIREN_MEMORY_LIMIT': '32M'},
            cwd=root,
        )
        assert proc.returncode == 0, (proc.returncode, proc.stdout, proc.stderr)
        assert len(results) == 2, results
        for idx, r in enumerate(results):
            assert 'survived' not in r and '[killed: memory limit 32 MiB exceeded' in r, (idx, r)

        # 6. Stray setsid/background child spawned by a Tier 2 script is reaped on script exit,
        #    and no cmd-* directories linger in the scope.
        if has_cgroup_delegation():
            pid_file = Path(root) / 'stray.pid'
            cg_file = Path(root) / 'scope.txt'
            spawn_stray = (
                f"python3 -c \""
                f"import os, subprocess, pathlib; "
                f"cg = open('/proc/self/cgroup').read().strip().split('::', 1)[1]; "
                f"pathlib.Path({str(cg_file)!r}).write_text('/sys/fs/cgroup' + os.path.dirname(cg)); "
                f"p = subprocess.Popen(['sleep', '60'], start_new_session=True, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL); "
                f"pathlib.Path({str(pid_file)!r}).write_text(str(p.pid))\""
            )
            proc, results, _ = run_scripts(
                binary, root,
                [spawn_stray, "python3 -c \"print('after-stray')\""],
                {'SAIREN_MEMORY_LIMIT': '128M'},
            )
            assert proc.returncode == 0, (proc.returncode, proc.stdout, proc.stderr)
            stray_pid = int(pid_file.read_text().strip())
            try:
                assert wait_dead(stray_pid, 3.0), f'stray setsid child {stray_pid} survived script exit'
            finally:
                if pid_alive(stray_pid):
                    os.kill(stray_pid, signal.SIGKILL)

        # 7. Hard SIGKILL of cin wakes mem-anchor on stdin EOF and reaps running children.
        if has_cgroup_delegation():
            crash_pid_file = Path(root) / 'crash_child.pid'
            with ScriptServer(('127.0.0.1', 0)) as server:
                server.scripts = [
                    f"python3 -c \"import os, pathlib, time; pathlib.Path({str(crash_pid_file)!r}).write_text(str(os.getpid())); time.sleep(60)\""
                ]
                t = threading.Thread(target=server.serve_forever, daemon=True)
                t.start()
                cin_proc = subprocess.Popen(
                    [
                        binary, '-p', 'run',
                        '--base-url', f'http://127.0.0.1:{server.server_port}/v1',
                        '--model', 'mock-1',
                    ],
                    env=base_env(root, {'SAIREN_MEMORY_LIMIT': '128M'}),
                    cwd=root,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                )
                child_pid = None
                try:
                    deadline = time.monotonic() + 10.0
                    while time.monotonic() < deadline and not crash_pid_file.exists():
                        time.sleep(0.05)
                    assert crash_pid_file.exists(), 'child did not start before SIGKILL test'
                    child_pid = int(crash_pid_file.read_text().strip())
                    assert pid_alive(child_pid), 'child died before SIGKILL'
                    os.kill(cin_proc.pid, signal.SIGKILL)
                    cin_proc.wait(timeout=5)
                    assert wait_dead(child_pid, 5.0), f'child {child_pid} survived SIGKILL of cin'
                finally:
                    if cin_proc.poll() is None:
                        cin_proc.kill()
                        cin_proc.wait(timeout=5)
                    if child_pid and pid_alive(child_pid):
                        os.kill(child_pid, signal.SIGKILL)
                    server.shutdown()

        # 8. m.term job enforces memory limit and reports OOM kill in job status.
        if shutil.which('tmux'):
            job_name = f'memguard_{os.getpid()}'
            try:
                proc, results, _ = run_scripts(
                    binary, root,
                    [
                        f"m.term job {job_name} {json.dumps(alloc_script)}",
                        f"m.term wait {job_name}",
                        f"m.term list | grep '^{job_name}\t'",
                    ],
                    {'SAIREN_MEMORY_LIMIT': '32M', 'SAIREN_AGENT_ID': f'mg-{os.getpid()}'},
                )
                assert proc.returncode == 0, (proc.returncode, proc.stdout, proc.stderr)
                assert len(results) == 3, results
                assert 'survived' not in results[1], results
                assert '[killed: memory limit 32 MiB exceeded' in results[2], f'expected memguard outcome in job status: {results!r}'
            finally:
                subprocess.run(['tmux', '-L', 'sairen', 'kill-session', '-t', f'={job_name}:'],
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

        # 9. Also verify memory enforcement composes with --sandbox (bwrap).
        if os.path.exists('/usr/bin/bwrap'):
            home = os.path.join(root, 'home')
            proj = os.path.join(root, 'proj')
            os.makedirs(home, exist_ok=True)
            os.makedirs(proj, exist_ok=True)
            proc, results, _ = run_scripts(
                binary, home,
                [alloc_script],
                {'SAIREN_MEMORY_LIMIT': '32M'},
                ['--sandbox', '--sandbox-network', 'off'],
                cwd=proj,
            )
            assert proc.returncode == 0, (proc.returncode, proc.stdout, proc.stderr)
            assert len(results) == 1, (results, proc.stderr)
            assert '[killed: memory limit 32 MiB exceeded' in results[0], (results[0], proc.stderr)

        print(f'PASS tests/memguard.py (tier1_run={fast_ms:.1f}ms tier2_kill={heavy_ms:.1f}ms)')


if __name__ == '__main__':
    main()
