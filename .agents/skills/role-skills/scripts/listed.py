#!/usr/bin/env python3
"""Show which roles have a project skill listed in their system prompt.

Usage, from the repo root: listed.py SKILL [CUSTOM_ROLE ...]
Uses a local fake provider and temporary settings. $CINNAMON overrides the binary.
"""
import http.server
import json
import os
import subprocess
import sys
import tempfile
import threading
from pathlib import Path

if len(sys.argv) < 2 or sys.argv[1].startswith("-"):
    sys.exit(__doc__)
skill = sys.argv[1]
roles = list(dict.fromkeys(["default", "task", "designer", "review", "scout", *sys.argv[2:]]))
binary = str(Path(os.environ.get("CINNAMON", "zig-out/bin/cinnamon")).resolve())
systems = []


class Provider(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["content-length"])))
        systems.append(body["messages"][0]["content"])
        self.send_response(200)
        self.send_header("content-type", "text/event-stream")
        self.end_headers()
        self.wfile.write(b'data: {"choices":[{"delta":{"content":"ok"},"finish_reason":"stop"}]}\n\ndata: [DONE]\n\n')

    def do_GET(self):
        self.send_error(404)

    def log_message(self, *_):
        pass


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Provider)
threading.Thread(target=server.serve_forever, daemon=True).start()
seen = False
with tempfile.TemporaryDirectory(prefix="cinnamon-listed-") as tmp:
    config = Path(tmp) / "config"
    config.mkdir()
    settings = config / "settings.json"
    settings.write_text(json.dumps({
        "base_url": f"http://127.0.0.1:{server.server_port}/v1", "model": "m",
        "decider": "off", "notify": False, "trusted_folders": {os.getcwd(): True}}))
    settings.chmod(0o600)
    env = {k: v for k, v in os.environ.items() if not k.startswith("CINNAMON_")}
    env.update(HOME=tmp, CINNAMON_CONFIG_DIR=str(config), XDG_STATE_HOME=str(Path(tmp) / "state"))

    def run(*args):
        r = subprocess.run([binary, *args], env=env, stdin=subprocess.DEVNULL,
                           capture_output=True, text=True, timeout=30)
        if r.returncode:
            sys.exit(f"{' '.join(args)} failed:\n{r.stderr[-2000:]}")

    for role in roles:
        flags = []
        if role != "default":
            run("settings", "role", "set", role, "m")
            flags = ["--cinnamon-agent", "--cinnamon-role", role]
        count = len(systems)
        run(*flags, "-p", "hi")
        if len(systems) == count:
            sys.exit(f"{role}: no request reached the fake provider")
        line = next((x for x in systems[-1].splitlines()
                     if x == f"- {skill}" or x.startswith(f"- {skill}: ")), None)
        seen |= line is not None
        print(f"{role}: " + (f"listed  {line}" if line else "hidden"))
if not seen:
    sys.exit(f"No checked role sees {skill}: check its folder name, frontmatter and roles.")
