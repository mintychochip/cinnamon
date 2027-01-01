#!/usr/bin/env python3
"""An expired sign-in renews behind the composer instead of before it.

Usage: python3 tests/signin.py [path-to-cinnamon]

Holding the credential lock stands in for a slow token server: whoever wants
to renew has to wait for it, and nothing here reaches a real provider.
"""
import fcntl
import json
import os
import pty
import select
import shutil
import struct
import subprocess
import sys
import tempfile
import termios
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

CINNAMON = str(Path(sys.argv[1] if len(sys.argv) > 1 else "zig-out/bin/cinnamon").resolve())
tmp = Path(tempfile.mkdtemp(prefix="cinnamon-signin-"))
config = tmp / "config"
config.mkdir()
requests = []


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        body = b'{"data":[]}'
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        requests.append((self.headers.get("Authorization"), body))
        events = [
            {"type": "message_start", "message": {"usage": {"input_tokens": 5, "output_tokens": 1}}},
            {"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": ""}},
            {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": f"Reply{len(requests)}done."}},
            {"type": "content_block_stop", "index": 0},
            {"type": "message_delta", "delta": {"stop_reason": "end_turn"}, "usage": {"output_tokens": 3}},
            {"type": "message_stop"},
        ]
        out = "".join(f"event: {e['type']}\ndata: {json.dumps(e)}\n\n" for e in events).encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Content-Length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)


server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
server.daemon_threads = True
threading.Thread(target=server.serve_forever, daemon=True).start()
url = f"http://127.0.0.1:{server.server_port}/v1"
env = {k: v for k, v in os.environ.items() if "API_KEY" not in k and not k.startswith("CINNAMON_")}
env.update(TERM="xterm-256color", CINNAMON_CONFIG_DIR=str(config), CINNAMON_CHRISTMAS="0", CINNAMON_WPM="0", CINNAMON_CLASSIFY="off",
           XDG_STATE_HOME=str(tmp / "state"), XDG_RUNTIME_DIR=str(tmp / "runtime"))


def save(access, expires, refresh="r"):
    entry = {"type": "oauth", "access": access, "expires": expires, "base_url": url, "model": "claude-sonnet-4-6"}
    if refresh:
        entry["refresh"] = refresh
    part = config / "auth.json.new"
    part.write_text(json.dumps({"default": "claude", "providers": {"claude": entry}}))
    part.replace(config / "auth.json")


def check(name, good, detail=""):
    if not good:
        raise AssertionError(f"{name}: {detail}")
    print(f"ok {name}")


class Session:
    def __init__(self, *args):
        self.lock = open(config / "auth.json.lock", "w")
        fcntl.flock(self.lock, fcntl.LOCK_EX)
        self.master, slave = pty.openpty()
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 30, 100, 0, 0))

        def claim():
            os.setsid()
            fcntl.ioctl(slave, termios.TIOCSCTTY, 0)
        self.started = time.monotonic()
        self.proc = subprocess.Popen([CINNAMON, *args], cwd=tmp, env=env, stdin=slave, stdout=slave, stderr=slave, preexec_fn=claim)
        os.close(slave)
        self.buf = b""

    def until(self, needle, timeout=8):
        end = time.monotonic() + timeout
        while needle.encode() not in self.buf:
            if time.monotonic() > end:
                raise AssertionError(f"timed out waiting for {needle!r}; got {self.buf[-900:]!r}")
            if select.select([self.master], [], [], .05)[0]:
                self.buf += os.read(self.master, 65536)
        self.buf = self.buf[self.buf.index(needle.encode()) + len(needle):]

    def send(self, text):
        os.write(self.master, text.encode())

    def release(self):
        self.lock.close()

    def exit(self):
        self.send("/exit\r")
        return self.proc.wait(timeout=5)


try:
    subprocess.run([CINNAMON, "settings", "trust", "add"], cwd=tmp, env=env, check=True, stdout=subprocess.DEVNULL)
    later = int(time.time()) + 3600

    save("old", 1)
    s = Session()
    s.until("Ask cinnamon")
    check("the composer opens while the sign-in is still being renewed", time.monotonic() - s.started < 3)
    s.send("first\r")
    s.until("Renewing sign-in")
    check("nothing is sent with the expired token", not requests)
    s.send("\x1b")
    s.until("Not sent")
    check("Esc stops the wait and keeps the session", s.proc.poll() is None and not requests)
    s.send(".\r")
    s.until("Renewing sign-in")
    save("new", later)
    s.release()
    s.until("Reply1done.")
    check("the prompt goes out once, with the renewed token", [a for a, _ in requests] == ["Bearer new"], requests)
    check("the session exits cleanly", s.exit() == 0)

    save("old", 1)
    s = Session("from the shell")
    s.until("Renewing sign-in")
    save("newer", later)
    s.release()
    s.until("Reply2done.")
    check("a prompt on the command line waits for the renewal too", requests[-1][0] == "Bearer newer", requests)
    s.exit()

    save("old", 1)
    s = Session("--continue")
    s.until("Resumed")
    s.send("more\r")
    s.until("Renewing sign-in")
    save("dead", 1, refresh=None)
    s.release()
    s.until("sign-in expired")
    s.until("Type /login to sign in")
    check("a renewal that fails says so and sends nothing", len(requests) == 2 and s.proc.poll() is None, requests)
    save("back", later)
    s.send(".\r")
    s.until("Reply3done.")
    check("a resumed conversation survives a failed renewal",
          requests[-1][0] == "Bearer back" and "from the shell" in json.dumps(requests[-1][1]["messages"]), requests[-1])
    s.exit()

    save("old", 1)
    s = Session()
    s.until("Ask cinnamon")
    check("quitting doesn't wait for the renewal", s.exit() == 0)
    s.release()
finally:
    shutil.rmtree(tmp, ignore_errors=True)
