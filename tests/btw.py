#!/usr/bin/env python3
"""A /btw side question is answered by a separate headless agent in a panel.

Usage: python3 tests/btw.py [path-to-sairen]
"""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import json
import os
import pexpect
import subprocess
import sys
import tempfile
import threading


class Side(BaseHTTPRequestHandler):
    """Answers each request with the next queued step: text, or a callable."""

    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def respond(self, data, kind):
        self.send_response(200)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        try:
            self.wfile.write(data)
            self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError):
            pass

    def do_GET(self):
        self.respond(b'{"data":[{"id":"mock-1","context_window":200000}]}', "application/json")

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        with self.server.lock:
            self.server.requests.append(body)
            step = self.server.steps.pop(0) if self.server.steps else "no step"
        if callable(step):
            return step(self)
        events = [{"choices": [{"delta": {"content": step}, "finish_reason": None}]},
                  {"choices": [{"delta": {}, "finish_reason": "stop"}]}]
        payload = "".join(f"data: {json.dumps(e)}\n\n" for e in events) + "data: [DONE]\n\n"
        self.respond(payload.encode(), "text/event-stream")


def main():
    binary = str(Path(sys.argv[1] if len(sys.argv) > 1 else "zig-out/bin/cin").resolve())
    server = ThreadingHTTPServer(("127.0.0.1", 0), Side)
    server.daemon_threads = True
    server.steps, server.requests, server.lock = [], [], threading.Lock()
    threading.Thread(target=server.serve_forever, daemon=True).start()
    url = f"http://127.0.0.1:{server.server_port}/v1"
    args = ["--base-url", url, "--model", "mock-1"]
    try:
        with tempfile.TemporaryDirectory() as root:
            env = {k: v for k, v in os.environ.items()
                   if not k.startswith("SAIREN_") and "API_KEY" not in k}
            env.update(HOME=root, SAIREN_CONFIG_DIR=root, XDG_STATE_HOME=root, XDG_RUNTIME_DIR=root,
                       TERM="xterm-256color", PATH=os.environ["PATH"],
                       SAIREN_DECIDER="off", SAIREN_CLASSIFY="off")
            subprocess.run([binary, "settings", "trust", "add"], env=env, cwd=root, check=True,
                           stdout=subprocess.DEVNULL)

            # The side agent on its own: one headless turn over the payload,
            # with the question last and no tools to call.
            payload = {
                "question": "which file did we read?",
                "context": "The conversation so far.\n\nUser:\nread parser.py\n\nAssistant:\nRead parser.py.",
                "pinned": {"provider": None, "base_url": url, "model": "mock-1", "protocol": "chat"},
            }
            fd = os.memfd_create("sairen-btw-test", 0)
            os.write(fd, json.dumps(payload).encode())
            server.steps.append("src/parser.py.")
            side = subprocess.run([binary, "--sairen-btw", str(fd)], env=env, cwd=root,
                                  pass_fds=(fd,), capture_output=True, text=True, timeout=30)
            os.close(fd)
            body = server.requests[0]
            flat = json.dumps(body["messages"])
            assert side.returncode == 0, side.stderr
            assert side.stdout.strip() == "src/parser.py.", repr(side.stdout)
            assert "tools" not in body, body.keys()
            assert "side question" in body["messages"][0]["content"], body["messages"][0]
            assert "read parser.py" in flat and "which file did we read?" in flat, flat
            assert flat.index("read parser.py") < flat.index("which file did we read?"), flat
            assert not list(Path(root).glob("**/sessions/*")), "a side question should not save a session"

            with pexpect.spawn(binary, args, env=env, cwd=root, dimensions=(40, 120),
                               encoding="utf8", timeout=10) as proc:
                proc.expect_exact("Ask cinnamon")
                # A bare /btw explains itself and closes like any panel.
                proc.send("/btw\r")
                proc.expect_exact("asks a little side agent")
                proc.send("\x1b")
                proc.expect_exact("Ask cinnamon")

                # The panel answers from the conversation, in the session's
                # own model, without the session sending anything itself.
                server.steps.append("Read src/parser.py.")
                proc.send("read parser.py\r")
                proc.expect_exact("Read src/parser.py.")
                proc.expect_exact("Ask cinnamon")
                before = len(server.requests)
                server.steps.append("src/parser.py.")
                proc.send("/btw which file did you read?\r")
                proc.expect_exact("which file did you read?")
                proc.expect_exact("src/parser.py.")
                proc.expect_exact("Esc close")
                assert len(server.requests) == before + 1, server.requests[before:]
                asked = server.requests[-1]
                text = json.dumps(asked["messages"])
                assert "tools" not in asked, asked.keys()
                assert "Read src/parser.py." in text and "which file did you read?" in text, text
                proc.send("\x1b")
                proc.expect_exact("Ask cinnamon")

                # A turn in flight keeps going while the side question is put
                # and answered over the top of it.
                release = threading.Event()
                started = threading.Event()

                def slow(handler):
                    handler.send_response(200)
                    handler.send_header("Content-Type", "text/event-stream")
                    handler.send_header("Transfer-Encoding", "chunked")
                    handler.end_headers()
                    def chunk(data):
                        handler.wfile.write(f"{len(data):x}\r\n".encode() + data + b"\r\n")
                        handler.wfile.flush()
                    chunk(f"data: {json.dumps({'choices': [{'delta': {'content': 'partial-'}, 'finish_reason': None}]})}\n\n".encode())
                    started.set()
                    release.wait(10)
                    chunk(f"data: {json.dumps({'choices': [{'delta': {'content': 'done.'}, 'finish_reason': 'stop'}]})}\n\n".encode())
                    chunk(b"data: [DONE]\n\n")
                    chunk(b"")

                server.steps.append(slow)
                proc.send("long task\r")
                assert started.wait(10), "the main turn never reached the provider"
                proc.expect_exact("partial-")
                server.steps.append("Side answer.")
                proc.send("/btw anything to add?\r")
                proc.expect_exact("anything to add?")
                proc.expect_exact("Side answer.")
                assert len(server.requests) == before + 3, server.requests[before:]
                # The panel is closed with Esc and the work finishes behind it.
                proc.send("\x1b")
                release.set()
                proc.expect_exact("done.")
                proc.expect_exact("Ask cinnamon")
                proc.send("/exit\r")
                proc.expect(pexpect.EOF)
                assert proc.exitstatus == 0, proc.exitstatus
        print("ok btw side agent and panel")
    finally:
        server.shutdown()


if __name__ == "__main__":
    main()
