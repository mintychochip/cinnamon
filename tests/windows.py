#!/usr/bin/env python3
"""Runs cin.exe on Windows against a mock provider: tools, streaming, stopping
a script, and the interactive screen in a pseudo console.

Needs Windows (or Wine), Git for Windows and only the standard library:
    python tests/windows.py [zig-out/bin/cin.exe] [TEST ...]
"""
import ctypes
from ctypes import wintypes
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import threading
import time

EXE = str(Path(sys.argv[1] if len(sys.argv) > 1 else 'zig-out/bin/cin.exe').resolve())


class Handler(BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'

    def log_message(self, *args):
        pass

    def reply(self, kind, data):
        self.send_response(200)
        self.send_header('Content-Type', kind)
        self.send_header('Content-Length', str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        self.reply('application/json', b'{"data":[{"id":"mock-1","context_window":200000}]}')

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        server = self.server
        server.requests.append(body)
        last = body['messages'][-1]
        if last.get('role') == 'tool':
            server.results.append(last['content'])
        step = server.steps.pop(0) if server.steps else 'done'
        if isinstance(step, tuple):
            name, args = step
            deltas = [{'tool_calls': [{'index': 0, 'id': f'call-{len(server.requests)}', 'type': 'function',
                                       'function': {'name': name, 'arguments': json.dumps(args)}}]}]
            finish = 'tool_calls'
        else:
            deltas = [{'content': piece} for piece in re.findall(r'.{1,6}', step, re.S)]
            finish = 'stop'
        events = [{'choices': [{'delta': d, 'finish_reason': None}]} for d in deltas]
        events.append({'choices': [{'delta': {}, 'finish_reason': finish}]})
        self.send_response(200)
        self.send_header('Content-Type', 'text/event-stream')
        self.send_header('Connection', 'close')
        self.end_headers()
        try:
            # In pieces with gaps, so the client has to wait on the socket.
            for event in events:
                self.wfile.write(f'data: {json.dumps(event)}\n\n'.encode())
                self.wfile.flush()
                time.sleep(server.gap)
            self.wfile.write(b'data: [DONE]\n\n')
        except OSError:
            server.dropped.set()
        self.close_connection = True


class Mock:
    def __init__(self, *steps, gap=0.02):
        self.server = ThreadingHTTPServer(('127.0.0.1', 0), Handler)
        self.server.daemon_threads = True
        self.server.steps, self.server.gap = list(steps), gap
        self.server.requests, self.server.results = [], []
        self.server.dropped = threading.Event()
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.home = tempfile.TemporaryDirectory(ignore_cleanup_errors=True)
        self.root = self.home.name
        self.cwd = os.path.join(self.root, 'my project')
        os.mkdir(self.cwd)

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.server.shutdown()
        self.home.cleanup()

    def env(self, **extra):
        return {**os.environ, 'HOME': self.root, 'USERPROFILE': self.root, 'SAIREN_CONFIG_DIR': self.root,
                'XDG_STATE_HOME': self.root, 'SAIREN_DECIDER': 'off', 'SAIREN_CLASSIFY': '0', **extra}

    def args(self, *more):
        return [EXE, *more, '--base-url', f'http://127.0.0.1:{self.server.server_port}/v1', '--model', 'mock-1']

    def run(self, *more, timeout=60, **extra):
        return subprocess.run(self.args('-p', 'run', *more), env=self.env(**extra), cwd=self.cwd, stdin=subprocess.DEVNULL,
                              capture_output=True, timeout=timeout)


def check(ok, *why):
    if not ok:
        raise AssertionError(' '.join(str(w) for w in why))


def script(text, **more):
    return ('execute', {'script': text, **more})


# -- Headless -------------------------------------------------------------------

def test_reply():
    with Mock('Grüße, 世界 from the mock.') as m:
        r = m.run()
        check(r.returncode == 0 and 'Grüße, 世界 from the mock.' in r.stdout.decode('utf-8'), r)


def test_tools():
    with Mock(script('echo "one é"; printf "a\\nb\\n" > made.txt; cat made.txt; pwd'),
              ('write', {'path': 'sub/new.txt', 'content': 'first\nsecond\n'}),
              ('edit', {'path': 'sub/new.txt', 'old': 'second', 'new': 'changed'}),
              ('read', {'path': 'sub/new.txt'}),
              script('exit 3'),
              script('m.parallel <<\'JOBS\'\necho left\n---\necho right\nJOBS\nm.verify unit true')) as m:
        r = m.run()
        got = m.server.results
        check(r.returncode == 0 and len(got) == 6, r, got)
        check('one é' in got[0] and 'a\nb' in got[0], got[0])
        check(Path(m.cwd, 'sub/new.txt').read_bytes() == b'first\nchanged\n', got[1:3])
        check('changed' in got[3], got[3])
        check('exit' in got[4] and '3' in got[4], got[4])
        check('left' in got[5] and 'right' in got[5], got[5])


def test_many_calls():
    # Every call opens handles; they have to come back.
    with Mock(*[script(f'echo n{i}') for i in range(60)], gap=0) as m:
        r = m.run(timeout=240)
        check(r.returncode == 0 and len(m.server.results) == 60 and 'n59' in m.server.results[-1], r, m.server.results[-1:])


def test_timeout_kills_tree():
    beat = 'while :; do date +%s%N > beat; sleep 0.2; done'
    with Mock(script(f"bash -c '{beat}' & {beat.replace('beat', 'beat2')}", timeout=3)) as m:
        r = m.run()
        check('timed out' in m.server.results[0], r, m.server.results)
        time.sleep(1)
        before = [Path(m.cwd, f).read_text() for f in ('beat', 'beat2')]
        time.sleep(1.5)
        check(before == [Path(m.cwd, f).read_text() for f in ('beat', 'beat2')], 'a stopped script kept running')


def test_secret():
    # The value reaches the command and is hidden from what the model reads.
    with Mock(script("m.secret run API_KEY=.env -- bash -c 'echo \"got:$API_KEY:${#API_KEY}\"; exit 4'")) as m:
        Path(m.cwd, '.env').write_text('API_KEY=s3cr3t-Value-98765\n')
        r = m.run()
        got = m.server.results[0]
        check('got:' in got and ':18' in got and 's3cr3t' not in got and '4' in got.splitlines()[-1], r, got)


def test_subagent():
    with Mock(script("m.agent --shared <<'TASK'\nsay hi\nTASK"), 'hi from the child', 'parent done') as m:
        r = m.run(timeout=120)
        check('hi from the child' in m.server.results[0], r, m.server.results)


# -- Interactive ----------------------------------------------------------------

class COORD(ctypes.Structure):
    _fields_ = [('X', ctypes.c_short), ('Y', ctypes.c_short)]


class STARTUPINFOEX(ctypes.Structure):
    _fields_ = [('cb', wintypes.DWORD), ('r1', wintypes.LPWSTR), ('desktop', wintypes.LPWSTR), ('title', wintypes.LPWSTR),
                ('n', wintypes.DWORD * 7), ('flags', wintypes.DWORD), ('show', wintypes.WORD), ('cb2', wintypes.WORD),
                ('r2', ctypes.c_void_p), ('std', wintypes.HANDLE * 3), ('attrs', ctypes.c_void_p)]


class PROCESS(ctypes.Structure):
    _fields_ = [('process', wintypes.HANDLE), ('thread', wintypes.HANDLE), ('pid', wintypes.DWORD), ('tid', wintypes.DWORD)]


class Screen:
    """cin.exe in a pseudo console, which is what Windows Terminal gives it."""

    def __init__(self, mock, cols=100, rows=30):
        k = self.k = ctypes.WinDLL('kernel32', use_last_error=True)
        k.CreatePseudoConsole.argtypes = [COORD, wintypes.HANDLE, wintypes.HANDLE, wintypes.DWORD, ctypes.POINTER(ctypes.c_void_p)]
        k.ResizePseudoConsole.argtypes = [ctypes.c_void_p, COORD]
        k.ClosePseudoConsole.argtypes = [ctypes.c_void_p]
        k.UpdateProcThreadAttribute.argtypes = [ctypes.c_void_p, wintypes.DWORD, ctypes.c_size_t, ctypes.c_void_p,
                                                ctypes.c_size_t, ctypes.c_void_p, ctypes.c_void_p]
        in_r, self.input = wintypes.HANDLE(), wintypes.HANDLE()
        self.output, out_w = wintypes.HANDLE(), wintypes.HANDLE()
        check(k.CreatePipe(ctypes.byref(in_r), ctypes.byref(self.input), None, 0), 'CreatePipe')
        check(k.CreatePipe(ctypes.byref(self.output), ctypes.byref(out_w), None, 0), 'CreatePipe')
        self.pc = ctypes.c_void_p()
        check(k.CreatePseudoConsole(COORD(cols, rows), in_r, out_w, 0, ctypes.byref(self.pc)) == 0, 'CreatePseudoConsole')
        size = ctypes.c_size_t()
        k.InitializeProcThreadAttributeList(None, 1, 0, ctypes.byref(size))
        self.attrs = ctypes.create_string_buffer(size.value)
        check(k.InitializeProcThreadAttributeList(self.attrs, 1, 0, ctypes.byref(size)), 'attributes')
        check(k.UpdateProcThreadAttribute(self.attrs, 0, 0x20016, self.pc, ctypes.sizeof(ctypes.c_void_p), None, None), 'attribute')
        info = STARTUPINFOEX(cb=ctypes.sizeof(STARTUPINFOEX), flags=0x100, attrs=ctypes.addressof(self.attrs))
        self.proc = PROCESS()
        line = ctypes.create_unicode_buffer(subprocess.list2cmdline(mock.args()))
        block = ctypes.create_unicode_buffer('\0'.join(f'{a}={b}' for a, b in sorted(mock.env(TERM='xterm-256color').items())) + '\0\0')
        check(k.CreateProcessW(None, line, None, None, False, 0x80000 | 0x400, block, mock.cwd, ctypes.byref(info),
                               ctypes.byref(self.proc)), 'CreateProcess', ctypes.get_last_error())
        k.CloseHandle(in_r)
        k.CloseHandle(out_w)
        self.seen = b''
        threading.Thread(target=self.pump, daemon=True).start()

    def pump(self):
        buf, got = ctypes.create_string_buffer(65536), wintypes.DWORD()
        while self.k.ReadFile(self.output, buf, len(buf), ctypes.byref(got), None) and got.value:
            self.seen += buf.raw[:got.value]

    def text(self, since=0):
        raw = self.seen[since:].decode('utf-8', 'replace')
        raw = re.sub(r'\x1b\][^\x07\x1b]*(\x07|\x1b\\)', '', raw)
        raw = re.sub(r'\x1b\[\d*C', ' ', raw)
        return re.sub(r'\x1b(\[[0-9;?<>=]*[ -/]*[@-~]|[()].|[=>78])', '', raw)

    def type(self, text):
        data, wrote = text.encode(), wintypes.DWORD()
        check(self.k.WriteFile(self.input, data, len(data), ctypes.byref(wrote), None), 'WriteFile')

    def wait(self, want, timeout=20, since=0):
        end = time.monotonic() + timeout
        while time.monotonic() < end:
            if want in self.text(since):
                return
            time.sleep(0.05)
        raise AssertionError(f'no {want!r} on the screen; last:\n{self.text()[-3000:]}')

    def ready(self):
        """Answers the folder question, which starts on Exit."""
        self.wait('Do you trust this folder?')
        self.type('y')
        self.wait('› Trust and remember')
        self.type('\r')
        self.wait('mock-1')
        time.sleep(0.5)

    def exited(self, timeout=10):
        if self.k.WaitForSingleObject(self.proc.process, int(timeout * 1000)) != 0:
            return None
        code = wintypes.DWORD()
        self.k.GetExitCodeProcess(self.proc.process, ctypes.byref(code))
        return code.value

    def close(self):
        if self.exited(0) is None:
            self.k.TerminateProcess(self.proc.process, 1)
        self.k.ClosePseudoConsole(self.pc)


def test_screen():
    with Mock('Hello from the mock.', 'Second answer.') as m:
        s = Screen(m)
        try:
            s.ready()
            s.type('hi thére 世界')
            s.wait('thére 世界')
            s.type('\x7f\x7f')
            s.type('\r')
            s.wait('Hello from the mock.')
            check(m.server.requests[0]['messages'][-1]['content'].strip().endswith('hi thére'), m.server.requests[0]['messages'][-1])
            mark = len(s.seen)
            check(s.k.ResizePseudoConsole(s.pc, COORD(60, 20)) == 0, 'resize')
            end = time.monotonic() + 5
            while len(s.seen) == mark and time.monotonic() < end:
                time.sleep(0.05)
            check(len(s.seen) > mark, 'nothing was redrawn after a resize')
            s.type('again\r')
            s.wait('Second answer.', since=mark)
            s.type('/exit\r')
            check(s.exited() == 0, 'exit', s.exited(0), s.text()[-1500:])
        finally:
            s.close()


def stop_with(key):
    with session(script('echo going > started; while :; do date +%s%N > beat; sleep 0.2; done'), 'After the cancel.') as (m, s):
        beat = Path(m.cwd, 'beat')
        s.type('loop\r')
        end = time.monotonic() + 20
        while not beat.exists() and time.monotonic() < end:
            time.sleep(0.05)
        check(beat.exists(), 'the script never ran', s.text()[-2000:])
        s.type(key)
        time.sleep(2)
        before = beat.read_text()
        time.sleep(1)
        check(before == beat.read_text(), 'the script kept running')
        check(s.exited(0) is None, 'stopping the turn ended the program')
        s.type('next\r')
        s.wait('After the cancel.')


def test_ctrl_c():
    stop_with('\x03')


def test_escape():
    stop_with('\x1b')


def session(*steps):
    """A screen that's past the folder question, closed at the end."""
    from contextlib import contextmanager

    @contextmanager
    def opened():
        with Mock(*steps) as m:
            s = Screen(m)
            try:
                s.ready()
                yield m, s
            finally:
                s.close()
    return opened()


def test_trust_path():
    with Mock() as m:
        s = Screen(m)
        try:
            s.wait('Do you trust this folder?')
            check('C:\\Users' in s.text() and 'C:\\\\Users' not in s.text(), s.text()[-1500:])
            s.type('\r')
            check(s.exited() == 1, 'the default answer is to exit', s.exited(0))
        finally:
            s.close()


def test_tasks():
    # Bash sends these over fd 3.
    with session(script("m.todo <<'LIST'\nfirst thing\nsecond thing\nLIST\nm.todo 1\nsleep 1"), 'All done.') as (m, s):
        s.type('go\r')
        s.wait('first thing')
        s.wait('All done.')


def test_ask():
    # And this one comes from cin.exe, which can't inherit fd 3 from Bash.
    with session(script("m.ask 'Which colour?' red green"), 'Thanks.') as (m, s):
        s.type('go\r')
        s.wait('Which colour?')
        time.sleep(0.3)
        s.type('\x1b[B')
        time.sleep(0.3)
        s.type('\r')
        s.wait('Thanks.')
        check('green' in m.server.results[0] or 'red' in m.server.results[0], m.server.results)


def test_btw():
    with session('First answer.', 'Side answer.') as (m, s):
        s.type('hello\r')
        s.wait('First answer.')
        s.type('/btw what was that\r')
        s.wait('Side answer.')
        check('First answer.' in json.dumps(m.server.requests[-1]), m.server.requests[-1]['messages'][-1])


def test_paste_image():
    draw = ('Add-Type -AssemblyName System.Windows.Forms, System.Drawing; '
            '[Windows.Forms.Clipboard]::SetImage((New-Object Drawing.Bitmap 20, 10))')
    if subprocess.run(['powershell', '-NoProfile', '-STA', '-Command', draw], timeout=60).returncode != 0:
        return print('      (no clipboard here, so nothing was pasted)')
    with session('A picture.') as (m, s):
        s.type('look \x1bv')
        # Typed while the clipboard is being read, so it waits its turn.
        s.type('\r')
        s.wait('A picture.')
        check('data:image/png;base64,iVBOR' in json.dumps(m.server.requests[0]), s.text()[-1500:])


def test_reload():
    with session('First answer.', 'After the reload.') as (m, s):
        s.type('hello\r')
        s.wait('First answer.')
        mark = len(s.seen)
        s.type('/reload\r')
        s.wait('mock-1', since=mark)
        time.sleep(1)
        s.type('and now\r')
        s.wait('After the reload.', since=mark)
        check('First answer.' in json.dumps(m.server.requests[-1]), 'the conversation was lost')
        s.type('/exit\r')
        check(s.exited() == 0, 'exit', s.exited(0), s.text()[-1500:])
        left = list(Path(tempfile.gettempdir()).glob('sairen-stash-*'))
        check(not left, left)


def main():
    names = sys.argv[2:] or [n for n in globals() if n.startswith('test_')]
    failed = []
    for name in names:
        began = time.monotonic()
        try:
            globals()[name]()
            print(f'ok    {name} ({time.monotonic() - began:.1f}s)', flush=True)
        except Exception as e:
            failed.append(name)
            print(f'FAIL  {name} ({time.monotonic() - began:.1f}s): {type(e).__name__}: {str(e)[:2500]}', flush=True)
    return 1 if failed else 0


if __name__ == '__main__':
    sys.stdout.reconfigure(encoding='utf-8', errors='replace')
    sys.exit(main())
