#!/usr/bin/env python3
"""Keys entered in the composer, followed everywhere they could leak to."""
import http.server
import json
import os
import re
import sys
import tempfile
import threading
import time
from pathlib import Path

import pexpect

CINNAMON = str(Path(sys.argv[1] if len(sys.argv) > 1 else "zig-out/bin/cinnamon").resolve())
KEY = "sk-ant-api03-Ab12Cd34Ef56Gh78Ij90Kl"  # made up
TYPED = "ghp_Zz98Yy76Xx54Ww32Vv10UuTt98Ss76Rr54Qq"  # made up
requests, scripts = [], []


class Provider(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers["content-length"])).decode()
        requests.append(body)
        delta = {"content": "answered"}
        # Only the main agent's first request of a turn runs the next script.
        if scripts and json.loads(body)["messages"][-1]["role"] == "user":
            script = scripts.pop(0)
            if callable(script):
                script = script(body)
            delta = {"tool_calls": [{"index": 0, "id": f"c{len(requests)}", "type": "function", "function": {
                "name": "execute", "arguments": json.dumps({"script": script})}}]}
        self.send_response(200)
        self.send_header("content-type", "text/event-stream")
        self.end_headers()
        event = {"choices": [{"delta": delta, "finish_reason": "tool_calls" if "tool_calls" in delta else "stop"}]}
        self.wfile.write(f"data: {json.dumps(event)}\n\ndata: [DONE]\n\n".encode())

    def do_GET(self):
        self.send_error(404)

    def log_message(self, *_):
        pass


def check(name, ok, detail=""):
    print(("ok    " if ok else "FAIL  ") + name, flush=True)
    if not ok:
        raise SystemExit(str(detail)[-3000:])


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Provider)
threading.Thread(target=server.serve_forever, daemon=True).start()

with tempfile.TemporaryDirectory(prefix="cinnamon-secrets-") as tmp:
    tmp = Path(tmp).resolve()
    project, config, state = tmp / "project", tmp / "config", tmp / "state"
    project.mkdir()
    config.mkdir()
    settings = config / "settings.json"
    settings.write_text(json.dumps({
        "base_url": f"http://127.0.0.1:{server.server_port}/v1", "model": "m", "decider": "off", "notify": False,
        "christmas": "off", "isolation": "shared", "trusted_folders": {str(project): True}}))
    settings.chmod(0o600)
    env = {k: v for k, v in os.environ.items() if not k.startswith(("CINNAMON_", "SECRET_"))}
    env.update(HOME=str(tmp), CINNAMON_CONFIG_DIR=str(config), XDG_STATE_HOME=str(state), TERM="xterm-256color", CINNAMON_CLASSIFY="off")
    chat = pexpect.spawn(CINNAMON, cwd=str(project), env=env, dimensions=(40, 100), timeout=15)
    screen = b""

    def settle(seconds):
        global screen
        end = time.monotonic() + seconds
        while time.monotonic() < end:
            try:
                screen += chat.read_nonblocking(65536, timeout=.05)
            except pexpect.TIMEOUT:
                pass

    def until(what, ready, seconds=20):
        end = time.monotonic() + seconds
        while not ready():
            if time.monotonic() > end:
                raise SystemExit(f"timed out waiting for {what}\n{screen[-2000:]!r}")
            settle(.1)

    def paste(text):
        chat.send(b"\x1b[200~" + text.encode() + b"\x1b[201~")
        settle(.4)

    def turn(count=1):
        before = len(requests)
        chat.send("\r")
        until("requests", lambda: len(requests) >= before + count)
        settle(.8)
        return requests[before:]

    def named(body, label):
        return re.search(re.escape(f"[Secret {label}, hidden; scripts can use $") + r"(SECRET_[0-9A-F]{6})\]", body)[1]

    def leaked(*values):
        files = [p for p in state.rglob("*") if p.is_file()]
        text = "\n".join(requests) + "\n".join(p.read_text(errors="replace") for p in files)
        return [v for v in values if v in text]

    settle(1.5)
    paste(f"save this: {KEY}")
    check("a pasted key shows as a lock", "🔒".encode() in screen and b"Anthropic API key" in screen
          and KEY.encode() not in screen, screen[-1500:])

    def use(body):
        name = named(body, "Anthropic API key")
        return (f"printf 'KEY=%s\\n' \"${name}\" > .env; cat .env; env | grep SECRET_; "
                f"m.agent --shared 'child task'; echo finished")

    # The child asks first, and answers with a script of its own.
    scripts += [use, "env | grep SECRET_; echo child ran"]
    turn(4)
    check("a script can use the real value", (project / ".env").read_text() == f"KEY={KEY}\n")
    check("neither script output nor a subagent's shows it to the model", not leaked(KEY)
          and any("child ran" in r for r in requests) and any("KEY=[Secret Anthropic API key" in r for r in requests),
          leaked(KEY) or requests[-1])

    chat.send(f"export GITHUB_TOKEN={TYPED}")
    settle(.4)
    sent = turn()[0]
    check("a typed key is hidden on Enter", named(sent, "GitHub token") and not leaked(TYPED), sent)

    chat.send("!printf %s ")
    paste(f"'{KEY}'")
    chat.send(" | wc -c > size; cat .env")
    settle(.3)
    chat.send("\r")
    until("the command", lambda: (project / "size").exists())
    settle(.6)
    chat.send("what happened")
    turn()
    check("a ! command runs with the real value and reports it hidden",
          (project / "size").read_text().strip() == str(len(KEY)) and not leaked(KEY), requests[-1])

    chat.send("/reload\r")
    settle(2.5)
    name = named(requests[0], "Anthropic API key")
    scripts.append(f'printf %s "${name}" > after')
    chat.send("again")
    turn(2)
    check("a reload keeps the value for scripts", (project / "after").read_text() == KEY)
    check("nothing on disk or on the wire holds a key", not leaked(KEY, TYPED), leaked(KEY, TYPED))

    # --to keeps this away from the real keyring.
    scripts.append(f"m.secret save CLAUDE_KEY=env:{name} --to kept.env")
    chat.send("save it as CLAUDE_KEY")
    turn(2)
    check("a pasted key can be saved without the model seeing it", (project / "kept.env").read_text() == f"CLAUDE_KEY={KEY}\n"
          and not leaked(KEY), requests[-1])

    chat.send("/settings\r")
    settle(.6)
    chat.send("hide secrets")
    settle(.3)
    chat.send("\r")
    settle(.4)
    check("the panel turns it off", json.loads(settings.read_text()).get("secrets") is False)
    chat.send("\x1b")
    settle(.3)
    chat.send("\x1b")
    settle(.8)
    paste("off now: ghp_Of12Fo34Ff56Of78Fo90FfOf12Fo34Ff56Of")
    check("off sends keys as they are", "ghp_Of12Fo34Ff56Of78Fo90FfOf12Fo34Ff56Of" in turn()[0])
    chat.close(force=True)
print("secrets: all checks passed")
