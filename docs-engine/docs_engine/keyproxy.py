"""Keep the model key away from the agent.

srn talks to this local server with a throwaway token; the server swaps in the
real key and forwards to one fixed provider. Commands the agent runs have no
network, and neither the key nor a sign-in file is anywhere they can read.
"""
from __future__ import annotations

from contextlib import contextmanager
import hmac
import http.client
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import secrets
import threading
from typing import Iterator
from urllib.parse import urlsplit

# OpenAI-compatible endpoints, by srn provider ID.
ENDPOINTS = {
    "opencode-go": "https://opencode.ai/inference/go/openai/v1",
    "openai": "https://api.openai.com/v1",
    "openrouter": "https://openrouter.ai/api/v1",
}
ROUTES = {("POST", "/chat/completions"), ("GET", "/models")}
DROP = {"host", "authorization", "x-api-key", "connection", "content-length", "transfer-encoding", "accept-encoding"}


@contextmanager
def key_proxy(upstream: str, key: str) -> Iterator[tuple[str, str]]:
    """Yield (base URL, throwaway token) for the lifetime of one agent run."""
    target = urlsplit(upstream.rstrip("/"))
    token = "docs-" + secrets.token_hex(16)
    extra = {"Authorization": f"Bearer {key}"}
    if target.hostname == "opencode.ai":
        # srn sends this itself only when it knows it is talking to OpenCode.
        extra["x-opencode-session"] = secrets.token_hex(16)

    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, *args: object) -> None:
            return

        def _forward(self) -> None:
            route = (self.command, self.path.split("?")[0])
            if not hmac.compare_digest(self.headers.get("Authorization", ""), f"Bearer {token}") or route not in ROUTES:
                self.send_error(403)
                return
            body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
            headers = {k: v for k, v in self.headers.items() if k.lower() not in DROP}
            headers |= extra
            kind = http.client.HTTPSConnection if target.scheme == "https" else http.client.HTTPConnection
            reply = None
            for _ in range(2):
                conn = kind(target.netloc, timeout=330)
                try:
                    conn.request(self.command, target.path + self.path, body or None, headers)
                    reply = conn.getresponse()
                    break
                except (OSError, http.client.HTTPException):
                    conn.close()
            if reply is None:
                # srn retries a 503, but gives up when a connection just closes.
                self.send_response(503)
                self.send_header("Retry-After", "2")
                self.send_header("Content-Length", "0")
                self.send_header("Connection", "close")
                self.end_headers()
                return
            try:
                self.send_response(reply.status)
                for name, value in reply.getheaders():
                    if name.lower() not in {"connection", "transfer-encoding", "content-length", "set-cookie"}:
                        self.send_header(name, value)
                self.send_header("Transfer-Encoding", "chunked")
                self.send_header("Connection", "close")
                self.end_headers()
                while chunk := reply.read1(65536):
                    self.wfile.write(b"%x\r\n%s\r\n" % (len(chunk), chunk))
                    self.wfile.flush()
                self.wfile.write(b"0\r\n\r\n")
            except (OSError, http.client.HTTPException):
                self.close_connection = True  # Cut off mid-reply: the missing end marker says so.
            finally:
                conn.close()

        do_GET = do_POST = _forward

    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        yield f"http://127.0.0.1:{server.server_address[1]}", token
    finally:
        server.shutdown()
        server.server_close()
