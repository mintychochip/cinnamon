#!/usr/bin/env python3
"""End-to-end checks against a mock OpenAI-compatible provider.

Usage: python3 tests/e2e.py [path-to-mcode]
"""
import atexit
import urllib.error
import urllib.request
import base64
import fcntl
import json
import os
import pty
import re
import select
import shutil
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import termios
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

MCODE = str(Path(sys.argv[1] if len(sys.argv) > 1 else "zig-out/bin/mcode").resolve())
passed = 0


def check(name, condition, detail=""):
    global passed
    if not condition:
        raise AssertionError(f"{name}: {detail}")
    passed += 1
    print(f"ok {name}")


def chunk(delta=None, finish=None):
    return {"choices": [{"delta": delta or {}, "finish_reason": finish}]}


def text(s):
    return chunk({"content": s})


def finish(reason="stop"):
    return chunk({}, reason)


def tool_call(ident, name, arguments, index=0):
    """A tool call whose arguments arrive in two fragments."""
    half = len(arguments) // 2
    return [
        chunk({"tool_calls": [{"index": index, "id": ident, "type": "function",
                               "function": {"name": name, "arguments": arguments[:half]}}]}),
        chunk({"tool_calls": [{"index": index, "function": {"arguments": arguments[half:]}}]}),
        finish("tool_calls"),
    ]


def execute(ident, script, mmd=None):
    arguments = {"script": script}
    if mmd is not None:
        arguments["mmd"] = mmd
    return tool_call(ident, "execute", json.dumps(arguments))


def reply(s):
    return [text(s), finish()]


def delayed(s, seconds):
    def step(handler):
        time.sleep(seconds)
        handler.sse(reply(s))
    return step


class Mock:
    """Serves queued steps. A step is a list of SSE events, a
    (status, body[, headers]) tuple, or a callable(handler) for slow streams."""

    def __init__(self):
        self.steps, self.requests, self.gets, self.connections = [], [], [], 0
        self.models = [{"id": "mock-1", "context_window": 200000}, {"id": "mock-2"}]
        mock = self

        class Handler(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, *args):
                pass

            def setup(self):
                super().setup()
                mock.connections += 1

            def send_chunk(self, data):
                self.wfile.write(f"{len(data):x}\r\n".encode() + data + b"\r\n")
                self.wfile.flush()

            def sse_head(self):
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.send_header("Transfer-Encoding", "chunked")
                self.end_headers()

            def sse(self, events, done=True):
                self.sse_head()
                for event in events:
                    payload = event if isinstance(event, str) else json.dumps(event)
                    self.send_chunk(f"data: {payload}\n\n".encode())
                if done:
                    self.send_chunk(b"data: [DONE]\n\n")
                self.send_chunk(b"")

            def do_GET(self):
                mock.gets.append((self.path, dict(self.headers)))
                body = json.dumps({"status": "ok", "loaded": ["english"]} if self.path == "/health"
                                  else {"data": mock.models}).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def do_POST(self):
                body = self.rfile.read(int(self.headers["Content-Length"]))
                mock.requests.append((json.loads(body), dict(self.headers)))
                if not mock.steps:
                    return self.error(500, "unexpected request")
                step = mock.steps.pop(0)
                try:
                    if callable(step):
                        step(self)
                    elif isinstance(step, tuple):
                        self.error(*step)
                    else:
                        self.sse(step)
                except (BrokenPipeError, ConnectionResetError):
                    pass

            def error(self, status, message, headers=None):
                body = json.dumps({"error": {"message": message}}).encode()
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                for name, value in (headers or {}).items():
                    self.send_header(name, value)
                self.end_headers()
                self.wfile.write(body)

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.server.daemon_threads = True
        self.server.handle_error = lambda *args: None  # clients cancel on purpose
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.url = f"http://127.0.0.1:{self.server.server_port}/v1"

    def reset(self, steps):
        self.steps, self.requests, self.gets, self.connections = list(steps), [], [], 0


mock = Mock()
tmp = Path(tempfile.mkdtemp(prefix="mcode-e2e-"))
atexit.register(shutil.rmtree, tmp, ignore_errors=True)  # /tmp is often a small tmpfs
env = {k: v for k, v in os.environ.items()
       if "API_KEY" not in k and not k.startswith("MCODE_") and k != "HF_TOKEN"}
env["GROQ_API_KEY"] = "must-not-leak"
env["TERM"] = "xterm-256color"
env["LAYA_API_BASE"] = "http://127.0.0.1:9"  # not a Laya the developer runs
env["MCODE_CONFIG_DIR"] = str(tmp / "config")
env["XDG_STATE_HOME"] = str(tmp / "state")  # traces are on by default
env["XDG_RUNTIME_DIR"] = str(tmp / "runtime")  # apart from the agents you're running
base = [MCODE, "--base-url", mock.url, "--model", "mock-1"]


def run(*args, stdin=None, timeout=10, environ=None):
    return subprocess.run(base + list(args), cwd=tmp,
                          env=env if environ is None else environ, input=stdin,
                          capture_output=True, text=True, timeout=timeout)


def slow_stream(handler):
    handler.sse_head()
    handler.send_chunk(f"data: {json.dumps(text('partial-'))}\n\n".encode())
    time.sleep(30)


def roles(*args, stdin=None):
    return subprocess.run([MCODE, *args], cwd=tmp, env=role_env, input=stdin,
                          capture_output=True, text=True, timeout=10)
def deciding_with(answer):
    def step(handler):
        decide_paths.append(handler.path)
        data = json.dumps({"answers": {"q": answer}, "usage": {"input_tokens": 9}}).encode()
        handler.send_response(200)
        handler.send_header("Content-Type", "application/json")
        handler.send_header("Content-Length", str(len(data)))
        handler.end_headers()
        handler.wfile.write(data)
    return step
def delayed_tool(handler):
    handler.connection.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    time.sleep(.04)
    handler.sse_head()
    handler.send_chunk(f"data: {json.dumps(chunk({}))}\n\n".encode())
    time.sleep(.04)
    for event in execute("c1", "printf 'ran\\n'")[:-1]:
        handler.send_chunk(f"data: {json.dumps(event)}\n\n".encode())
    time.sleep(.04)
    handler.send_chunk(f"data: {json.dumps(finish('tool_calls'))}\n\n".encode())
    usage = {"choices": [], "usage": {"prompt_tokens": 20,
             "completion_tokens": 5, "total_tokens": 25}}
    handler.send_chunk(f"data: {json.dumps(usage)}\n\n".encode())
    handler.send_chunk(b"data: [DONE]\n\n")
    handler.send_chunk(b"")
def usage_cli(*args, stdin=None):
    return subprocess.run([MCODE, "usage", *args], cwd=tmp, env=usage_env,
                          input=stdin, capture_output=True, text=True, timeout=10)
def chat_usage(prompt, completion, total, cached=None, written=None, reasoning=None):
    value = {"prompt_tokens": prompt, "completion_tokens": completion,
             "total_tokens": total}
    details = {}
    if cached is not None:
        details["cached_tokens"] = cached
    if written is not None:
        details["cache_write_tokens"] = written
    if details:
        value["prompt_tokens_details"] = details
    if reasoning is not None:
        value["completion_tokens_details"] = {"reasoning_tokens": reasoning}
    return {"choices": [], "usage": value}
def spawn_tty(fd, argv=base, environ=None):
    def claim():
        os.setsid()
        fcntl.ioctl(fd, termios.TIOCSCTTY, 0)
    return subprocess.Popen(argv, cwd=tmp, env=env if environ is None else environ,
                            stdin=fd, stdout=fd, stderr=fd, preexec_fn=claim)
def read_until(needle, timeout=8):
    global buf
    deadline = time.time() + timeout
    while needle.encode() not in buf:
        if time.time() > deadline:
            raise AssertionError(f"timed out waiting for {needle!r}; got {buf[-500:]!r}")
        ready, _, _ = select.select([master], [], [], 0.1)
        if ready:
            buf += os.read(master, 65536)
    at = buf.index(needle.encode()) + len(needle)
    seen, buf = buf[:at], buf[at:]
    return seen
def collect(seconds):
    global buf
    deadline = time.time() + seconds
    while time.time() < deadline:
        ready, _, _ = select.select([master], [], [], .05)
        if ready:
            buf += os.read(master, 65536)
    seen, buf = buf, b""
    return seen
def wait_requests(count):
    # Bytes on the socket aren't a recorded request yet. Without this,
    # Ctrl-C can win the race and leave the mock's delayed step queued
    # for the next prompt.
    deadline = time.time() + 8
    while len(mock.requests) < count:
        if time.time() > deadline:
            raise AssertionError(f"timed out waiting for {count} requests; got {len(mock.requests)}")
        time.sleep(.01)
def send(data):
    os.write(master, data.encode() if isinstance(data, str) else data)
def install_reload(data):
    # Like a build: a new file renamed over the running one.
    staged = tmp / "reload-staged"
    staged.write_bytes(data)
    staged.chmod(0o755)
    os.replace(staged, reload_bin)
def gated(handler):
    gate.wait(15)
    handler.sse(reply("First answer."))
def paced_agents(handler):
    time.sleep(.35)
    handler.sse(execute("a1", """m.parallel <<'JOBS'
m.agent <<'TASK'
inspect auth
TASK
---
m.agent <<'TASK'
inspect tools
TASK
JOBS
""") + [{"choices": [], "usage": {"completion_tokens": 80}}])
def queue_first(handler):
    queue_gate.wait(15)
    handler.sse(reply("First done."))
def drain2(seconds):
    # A real terminal reads its frames; an unread PTY would fill with
    # the banner's animation and block the editor before it saw a key.
    deadline = time.time() + seconds
    while time.time() < deadline:
        ready, _, _ = select.select([master2], [], [], .02)
        if ready: os.read(master2, 65536)
def bare(*args, stdin=None):
    return subprocess.run([MCODE, *args], cwd=tmp, env=env, input=stdin,
                          capture_output=True, text=True, timeout=10)
def routed(i, ident):
    path, headers = mock.gets[i]
    if path != "/v1/models":
        return False
    if ident == "anthropic":
        return headers.get("x-api-key") == f"fake-{ident}"
    return headers.get("Authorization") == f"Bearer fake-{ident}"
def run_usage(environ, *args):
    return subprocess.run([MCODE, "usage", *args], cwd=tmp, env=environ,
                          capture_output=True, text=True, timeout=10)
def configured(*args, stdin=None, environ=None):
    return subprocess.run([MCODE, *args], cwd=tmp,
                          env=settings_env if environ is None else environ,
                          input=stdin, capture_output=True, text=True, timeout=10)
def gated_settings(handler):
    settings_gate.wait(15)
    handler.sse(reply("Work finished."))
import re, unicodedata
class Screen:
    def __init__(self, rows, cols):
        self.rows, self.cols = rows, cols
        self.grid = [[" "] * cols for _ in range(rows)]
        self.scrollback, self.r, self.c = [], 0, 0
    def resize(self, rows):
        self.grid = (self.grid + [[" "] * self.cols for _ in range(rows)])[-rows:]
        self.rows, self.r = rows, min(self.r, rows - 1)
    def lines(self):
        return ["".join(x).rstrip() for x in self.grid]
    def feed(self, data):
        s = data.decode("utf-8", "replace")
        i = 0
        while i < len(s):
            if s[i] == "\x1b":
                m = re.match(r"\x1b\[([?0-9;]*)([A-Za-z@`])", s[i:])
                if not m: i += 1; continue
                params, cmd = m.group(1).lstrip("?"), m.group(2); i += m.end()
                n = int(params.split(";")[0]) if params.split(";")[0] else 1
                if cmd == "A": self.r = max(0, self.r - n)
                elif cmd == "B": self.r = min(self.rows - 1, self.r + n)
                elif cmd == "C": self.c = min(self.cols - 1, self.c + n)
                elif cmd == "H": self.r = self.c = 0
                elif cmd == "K":
                    for c in range(self.c, self.cols): self.grid[self.r][c] = " "
                elif cmd == "J":
                    if n == 2: self.grid = [[" "] * self.cols for _ in range(self.rows)]
                    else:
                        for c in range(self.c, self.cols): self.grid[self.r][c] = " "
                        for r in range(self.r + 1, self.rows): self.grid[r] = [" "] * self.cols
                continue
            ch, i = s[i], i + 1
            if ch == "\r": self.c = 0
            elif ch == "\n":
                if self.r == self.rows - 1:
                    self.scrollback.append("".join(self.grid.pop(0)).rstrip())
                    self.grid.append([" "] * self.cols)
                else: self.r += 1
            elif ch >= " ":
                w = 2 if unicodedata.east_asian_width(ch) in "WF" else 1
                if self.c + w > self.cols: self.feed("\r\n")
                self.grid[self.r][self.c] = ch
                for c in range(self.c + 1, min(self.c + w, self.cols)): self.grid[self.r][c] = ""
                self.c = min(self.cols - 1, self.c + w) if self.c + w == self.cols else self.c + w
def gated_tool(handler):
    bottom_gate.wait(15)
    handler.sse(execute("b1", "until [ -e go-bottom ]; do sleep .02; done; printf done"))
def gated_tiny(handler):
    tiny_gate.wait(15)
    handler.sse(reply("Tiny answer."))
def pump(needle=None, settle=.2):
    deadline = time.time() + (8 if needle else settle)
    while True:
        ready, _, _ = select.select([master], [], [], .05)
        if ready: screen.feed(os.read(master, 65536))
        if needle and any(needle in x for x in screen.lines()):
            needle, deadline = None, time.time() + settle
        if time.time() > deadline:
            if needle: raise AssertionError(f"no {needle!r} on screen: {screen.lines()}")
            return screen.lines()
def anthropic_truncated_tool(ident="toolu_trunc"):
    def step(handler):
        handler.sse_head()
        events = [
            ("message_start", {"type": "message_start", "message": {"usage": {"input_tokens": 10}}}),
            ("content_block_start", {"type": "content_block_start", "index": 0, "content_block": {"type": "tool_use", "id": ident, "name": "execute", "input": {}}}),
            ("message_delta", {"type": "message_delta", "delta": {"stop_reason": "max_tokens"}, "usage": {"output_tokens": 16384}}),
            ("message_stop", {"type": "message_stop"}),
        ]
        for name, data in events:
            handler.send_chunk(f"event: {name}\ndata: {json.dumps(data)}\n\n".encode())
        handler.send_chunk(b"")
    return step
def gated_anthropic_truncated_tool(handler):
    trunc_gate.wait(15)
    anthropic_truncated_tool("toolu_trunc_final")(handler)
def anthropic_text(message):
    def step(handler):
        handler.sse_head()
        events = [
            ("message_start", {"type": "message_start", "message": {"usage": {"input_tokens": 5}}}),
            ("content_block_start", {"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": ""}}),
            ("content_block_delta", {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": message}}),
            ("message_delta", {"type": "message_delta", "delta": {"stop_reason": "end_turn"}, "usage": {"output_tokens": 3}}),
            ("message_stop", {"type": "message_stop"}),
        ]
        for name, data in events:
            handler.send_chunk(f"event: {name}\ndata: {json.dumps(data)}\n\n".encode())
        handler.send_chunk(b"")
    return step
def anthropic_execute(ident, script):
    return [
        {"type": "content_block_start", "index": 0,
         "content_block": {"type": "tool_use", "id": ident, "name": "execute"}},
        {"type": "content_block_delta", "index": 0,
         "delta": {"type": "input_json_delta", "partial_json": json.dumps({"script": script})}},
        {"type": "message_delta", "delta": {"stop_reason": "tool_use"}},
        {"type": "message_stop"},
    ]
def caps(body):
    return {k: body[k] for k in cap_names if k in body}
def capped_run(ident, *args):
    return subprocess.run([MCODE, "--provider", ident, "--base-url", mock.url, "--model", "m", *args, "-p", "go"],
                          cwd=tmp, env=cap_env, capture_output=True, text=True, timeout=15)
def cut_call(ident, tokens, reason="length"):
    return [chunk({"tool_calls": [{"index": 0, "id": ident, "type": "function",
                                   "function": {"name": "execute", "arguments": '{"scr'}}]}),
            {**finish(reason), "usage": {"prompt_tokens": 5, "completion_tokens": tokens}}]
def cap_case(ident, steps, *args):
    mock.reset(steps)
    r = capped_run(ident, *args)
    return r.returncode, [caps(b).get("max_tokens", caps(b).get("max_completion_tokens")) for b, _ in mock.requests]
def muse_run(*args, stdin=None, environ=None):
    return subprocess.run([MCODE, *args], cwd=tmp, env=environ or muse_env, input=stdin,
                          capture_output=True, text=True, timeout=20)
def muse_calls():
    return [json.loads(line) for line in muse_log.read_text().splitlines()] if muse_log.exists() else []
# Live m.todo panel, /todo toggle mid-turn, resize compaction, persistence,
# settling to a single line, and /new reset.
(tmp / "todo-go").unlink(missing_ok=True)
todo_script = "\n".join([
    "m.todo <<'LIST'",
    "Read auth code",
    "Add refresh",
    "Run tests",
    "LIST",
    "m.todo 2",
    "until [ -e todo-go ]; do sleep .02; done",
])
mock.reset([
    execute("td1", todo_script),
    reply("Still working."),
    execute("td2", "m.todo done"),
    reply("All finished."),
    execute("td3", "m.todo <<'LIST'\nStale task\nLIST"),
    reply("Left unfinished."),
    reply("Fresh turn."),
])
master, slave = pty.openpty()
fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 16, 80, 0, 0))
proc = spawn_tty(slave)
os.close(slave)
screen = Screen(16, 80)
pump("Ask mcode…")
send("start tasks\r")
lines = pump("Add refresh")
# The progress line is the frame's bottom edge, so the composer sits
# exactly where it sat without a list: frame at 12, edge at 14.
check("m.todo renders live panel above the composer and progress in its bottom edge",
      any("Tasks 1/3" in x for x in lines[6:12])
      and "▸ Add refresh" in "".join(lines[9:12])
      and any("✓ Read auth code" in x for x in lines[:12])
      and any("▸ Add refresh" in x for x in lines[:12])
      and lines[12].startswith("╭")
      and lines[14].startswith("╰━━━━") and " 1/3 · 33% ─╯" in lines[14],
      lines)
# /todo hides and restores the panel while the turn is running without steering.
send("/todo\r")
lines = pump(settle=.3)
todo_hidden_ok = (not any("Tasks 1/3" in x for x in lines) and lines[12].startswith("╭")
                  and " 1/3 · 33% ─╯" in lines[14])
send("/todo\r")
lines = pump("Tasks 1/3")
todo_shown_ok = any("▸ Add refresh" in x for x in lines[:12])
check("/todo hides and shows the panel while a turn is running",
      todo_hidden_ok and todo_shown_ok, lines)
# Short resize compacts the panel to a single line while keeping the composer anchored.
fcntl.ioctl(master, termios.TIOCSWINSZ, struct.pack("HHHH", 6, 80, 0, 0))
screen.resize(6)
proc.send_signal(signal.SIGWINCH)
lines = pump("Tasks 1/3")
check("short screen compacts the task panel cleanly",
      any("Tasks 1/3 · Add refresh" in x for x in lines)
      and any("Ask mcode…" in x for x in lines)
      and any(" 1/3 · 33% ─╯" in x for x in lines),
      lines)
fcntl.ioctl(master, termios.TIOCSWINSZ, struct.pack("HHHH", 16, 80, 0, 0))
screen.resize(16)
proc.send_signal(signal.SIGWINCH)
pump(settle=.25)
(tmp / "todo-go").touch()
lines = pump("Still working.")
check("unfinished task list settles into scrollback and does not send /todo as steering",
      sum("Tasks 1/3" in x for x in screen.scrollback + lines) == 1
      and any(" 1/3 · 33% ─╯" in x for x in lines)
      and all("/todo" not in json.dumps(b) for b, _ in mock.requests),
      (lines, screen.scrollback, mock.requests))
send("finish tasks\r")
lines = pump("All finished.")
check("completed task list settles to one summary line and clears the progress line",
      any("✓ 3 tasks" in x for x in screen.scrollback + lines)
      and not any("% ─╯" in x for x in lines),
      (lines, screen.scrollback))
send("leave stale\r")
pump("Left unfinished.")
send("/new\r")
pump(settle=.4)
send("after new\r")
lines = pump("Fresh turn.")
check("/new clears unfinished tasks",
      not any("Stale task" in x or "% ─╯" in x for x in lines),
      lines)
send("/exit\r")
check("the todo session exits cleanly", proc.wait(timeout=5) == 0)

# Interrupted turn retains unfinished tasks, and a subagent calling m.todo
# cannot overwrite the parent's list.
(tmp / "todo-int").unlink(missing_ok=True)
parent_script = "\n".join([
    "m.todo <<'LIST'",
    "Parent first",
    "Parent second",
    "LIST",
    "m.agent <<'TASK'",
    "set child task",
    "TASK",
    "touch todo-int",
    "sleep 30",
])
child_script = "m.todo <<'LIST'\nChild hijacked\nLIST"
resume_gate = threading.Event()
def gated_resume(handler):
    resume_gate.wait(15)
    handler.sse(reply("After interrupt."))
mock.reset([
    execute("ti1", parent_script),
    execute("tc1", child_script),
    reply("Child finished."),
    gated_resume,
])
master, slave = pty.openpty()
fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 16, 80, 0, 0))
proc = spawn_tty(slave)
os.close(slave)
screen = Screen(16, 80)
pump("Ask mcode…")
send("run parent\r")
deadline = time.time() + 10
while not (tmp / "todo-int").exists() and time.time() < deadline:
    ready, _, _ = select.select([master], [], [], .05)
    if ready: screen.feed(os.read(master, 65536))
lines = pump("Parent first")
subagent_isolated = not any("Child hijacked" in x for x in screen.scrollback + lines)
send(b"\x03")
# The settled tasks can push the notice into scrollback, so look there too.
deadline = time.time() + 8
while not any("interrupted" in x for x in screen.scrollback + screen.lines()):
    if time.time() > deadline:
        raise AssertionError(f"no 'interrupted' in transcript: {screen.scrollback + screen.lines()}")
    pump(settle=.05)
lines = pump()
settled_count = sum("Tasks 0/2" in x for x in screen.scrollback + lines)
check("subagent m.todo cannot overwrite parent and interrupt retains unfinished tasks",
      subagent_isolated
      and settled_count == 1
      and any("▸ Parent first" in x for x in screen.scrollback + lines)
      and not any("Child hijacked" in x for x in screen.scrollback + lines),
      (settled_count, lines, screen.scrollback))
send("resume\r")
lines = pump("Waiting for model")
resumed_count = sum("Tasks 0/2" in x for x in screen.scrollback + lines)
check("unfinished tasks return live on the turn after an interrupt",
      resumed_count == settled_count + 1
      and any("Tasks 0/2" in x for x in lines[:12])
      and any("▸ Parent first" in x for x in lines[:12]),
      (settled_count, resumed_count, lines, screen.scrollback))
resume_gate.set()
pump("After interrupt.")
send("/exit\r")
check("the interrupted-todo session exits cleanly", proc.wait(timeout=5) == 0)

