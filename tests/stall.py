#!/usr/bin/env python3
"""The composer stays alive while a provider stalls before its response.

Two local servers: one accepts a TLS connection and never answers the
handshake, and one stops reading partway through a large request.

Usage: python3 tests/stall.py [path-to-cinnamon]
"""
import fcntl
import json
import os
import pty
import re
import select
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import termios
import threading
import time
from pathlib import Path

CINNAMON = str(Path(sys.argv[1] if len(sys.argv) > 1 else "zig-out/bin/cinnamon").resolve(strict=True))
held = []


def listener(serve):
    s = socket.socket()
    s.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4096)
    s.bind(("127.0.0.1", 0))
    s.listen(8)

    def accept():
        while True:
            conn, _ = s.accept()
            held.append(conn)
            threading.Thread(target=serve, args=(conn,), daemon=True).start()

    threading.Thread(target=accept, daemon=True).start()
    return s.getsockname()[1]


stuck = threading.Event()
posts = []


def silent(conn):
    stuck.set()


def half_call(conn):
    """Streams half a tool call, then goes silent with the reply open."""
    f = conn.makefile("rb")
    while True:
        line = f.readline()
        if not line:
            return
        length = 0
        head = line
        while line not in (b"\r\n", b""):
            if line.lower().startswith(b"content-length:"):
                length = int(line.split(b":")[1])
            line = f.readline()
        if head.startswith(b"GET"):
            conn.sendall(b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n")
            continue
        f.read(length)
        call = {"index": 0, "id": "c1", "type": "function", "function": {
            "name": "execute", "arguments": json.dumps({"script": "true"})[:12]}}
        event = {"choices": [{"delta": {"tool_calls": [call]}}]}
        head_bytes = b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n"
        conn.sendall(head_bytes + b"data: " + json.dumps(event).encode() + b"\n\n")
        stuck.set()
        return  # never finishes the reply


def stalls_first_then_answers(served):
    """The first reply is a silent 200; later ones complete the turn."""
    state = {"turns": 0}

    def serve(conn):
        f = conn.makefile("rb")
        while True:
            line = f.readline()
            if not line:
                return
            length = 0
            head = line
            while line not in (b"\r\n", b""):
                if line.lower().startswith(b"content-length:"):
                    length = int(line.split(b":")[1])
                line = f.readline()
            if head.startswith(b"GET"):
                conn.sendall(b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n")
                continue
            f.read(length)
            state["turns"] += 1
            posts.append(length)
            if state["turns"] == 1:
                conn.sendall(b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n"
                             b"Connection: close\r\n\r\n")
                stuck.set()
                return  # silent until the watchdog gives up
            served(conn, state["turns"])
    return serve


def complete(conn, turn=None):
    """Answers one request: a tool call on odd turns, a plain reply after."""
    if turn is None or turn % 2 == 1:
        delta = {"tool_calls": [{"index": 0, "id": "c1", "type": "function", "function": {
            "name": "execute", "arguments": json.dumps({"script": "true"})}}]}
        finish = "tool_calls"
    else:
        delta = {"content": "done"}
        finish = "stop"
    event = {"choices": [{"delta": delta, "finish_reason": finish}]}
    body = b"data: " + json.dumps(event).encode() + b"\n\ndata: [DONE]\n\n"
    conn.sendall(b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n"
                 b"Connection: close\r\n\r\n" + body)
    conn.close()


def half_reader(conn):
    """Answers one turn with a huge tool call, then stops reading its echo."""
    f = conn.makefile("rb")
    while True:
        line = f.readline()
        if not line:
            return
        length = 0
        head = line
        while line not in (b"\r\n", b""):
            if line.lower().startswith(b"content-length:"):
                length = int(line.split(b":")[1])
            line = f.readline()
        if head.startswith(b"GET"):
            conn.sendall(b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n")
            continue
        posts.append(length)
        if length > 4_000_000:
            stuck.set()
            return
        f.read(length)
        call = {"index": 0, "id": "c1", "type": "function", "function": {
            "name": "execute", "arguments": json.dumps({"script": "true #" + "x" * 8_000_000})}}
        event = {"choices": [{"delta": {"tool_calls": [call]}, "finish_reason": "tool_calls"}]}
        body = f"data: {json.dumps(event)}\n\ndata: [DONE]\n\n".encode()
        conn.sendall(b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n"
                     b"Content-Length: %d\r\n\r\n" % len(body) + body)


def case(name, url, extra_env=None, expect=None):
    stuck.clear()
    posts.clear()
    tmp = Path(tempfile.mkdtemp(prefix="cinnamon-stall-test-")).resolve()
    env = {k: v for k, v in os.environ.items()
           if not k.startswith(("CINNAMON_", "GIT_", "XDG_")) and "API_KEY" not in k}
    env.update(HOME=str(tmp), XDG_CONFIG_HOME=str(tmp / "config"), XDG_STATE_HOME=str(tmp / "state"),
               XDG_RUNTIME_DIR=str(tmp / "runtime"), TMUX_TMPDIR=str(tmp), CINNAMON_TRACE="0",
               CINNAMON_RETRIES="0", CINNAMON_DECIDER="off", CINNAMON_CLASSIFY="off", TERM="xterm-256color",
               OPENROUTER_API_KEY="mock-key")
    env.update(extra_env or {})
    master, slave = pty.openpty()
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 30, 90, 0, 0))
    proc = subprocess.Popen([CINNAMON, "--base-url", url, "--model", "mock-1", "go"], cwd=tmp, env=env,
                            stdin=slave, stdout=slave, stderr=slave, start_new_session=True,
                            preexec_fn=lambda: fcntl.ioctl(0, termios.TIOCSCTTY, 0))
    os.close(slave)
    seen = bytearray()

    def until(done, seconds):
        end = time.time() + seconds
        while time.time() < end:
            if done():
                return True
            if select.select([master], [], [], 0.05)[0]:
                try:
                    seen.extend(os.read(master, 65536))
                except OSError:
                    break
        return done()

    try:
        if not until(lambda: b"Esc Exit" in seen, 10):
            raise AssertionError(f"{name}: no trust dialog")
        os.write(master, b"\x1b[A")
        until(lambda: False, 0.3)
        os.write(master, b"\r")
        if not until(stuck.is_set, 30):
            raise AssertionError(f"{name}: never stalled: {re.sub(rb'\x1b\[[0-9;?]*[a-zA-Z]', b'', bytes(seen))[-900:].decode(errors='replace')!r} {posts}")
        until(lambda: False, 1)
        mark = len(seen)
        os.write(master, b"zqj")
        if not until(lambda: all(c in seen[mark:] for c in (b"z", b"q", b"j")), 5):
            raise AssertionError(f"{name}: frozen, typing wasn't echoed: {bytes(seen[mark:])!r}")
        if expect is not None:
            # The watchdog must end the wait on its own, one way or the other.
            if not until(lambda: expect(bytes(seen)), 30):
                raise AssertionError(f"{name}: the stall never resolved: "
                                     f"{re.sub(rb'\x1b\[[0-9;?]*[a-zA-Z]', b'', bytes(seen))[-900:].decode(errors='replace')!r}")
            print(f"ok {name}")
            return
        os.write(master, b"\x03")
        mark = len(seen)
        if not until(lambda: b"nterrupted" in seen[mark:], 5):
            raise AssertionError(f"{name}: Ctrl-C didn't cancel: {bytes(seen[-1500:])!r}")
        print(f"ok {name}")
    finally:
        proc.kill()
        proc.wait()
        os.close(master)
        shutil.rmtree(tmp, ignore_errors=True)


failed = 0
for name, url, extra_env, expect in (
    ("silent TLS handshake", f"https://127.0.0.1:{listener(silent)}/v1", None, None),
    ("stalled upload", f"http://127.0.0.1:{listener(half_reader)}/v1", None, None),
    ("silent mid-stream tool call", f"http://127.0.0.1:{listener(half_call)}/v1",
     {"CINNAMON_STALL_MS": "2000", "CINNAMON_RETRIES": "0"},
     lambda seen: b"stopped streaming" in seen),
    ("silent 200 is resent", f"http://127.0.0.1:{listener(stalls_first_then_answers(complete))}/v1",
     {"CINNAMON_STALL_MS": "2000", "CINNAMON_RETRIES": "2"},
     lambda seen: b"done" in seen and len(posts) >= 2),
):
    try:
        case(name, url, extra_env, expect)
    except AssertionError as e:
        failed += 1
        print(f"FAIL {e}")
sys.exit(1 if failed else 0)
