#!/usr/bin/env python3
"""The skills setting, checked against the requests cinnamon really sends."""
import http.server
import json
import os
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

import pexpect

CINNAMON = str(Path(sys.argv[1] if len(sys.argv) > 1 else "zig-out/bin/cinnamon").resolve())
systems = []


class Provider(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["content-length"])))
        systems.append(body["messages"][0]["content"])
        self.send_response(200)
        self.send_header("content-type", "text/event-stream")
        self.end_headers()
        self.wfile.write(b'data: {"choices":[{"delta":{"content":"answered"},"finish_reason":"stop"}]}\n\ndata: [DONE]\n\n')

    def do_GET(self):
        self.send_error(404)

    def log_message(self, *_):
        pass


def skill(root, name, description):
    folder = root / name
    folder.mkdir(parents=True)
    (folder / "SKILL.md").write_text(f"---\ndescription: {description}\n---\nBODY OF {name}\n")


def check(name, ok, detail=""):
    print(("ok    " if ok else "FAIL  ") + name)
    if not ok:
        raise SystemExit(str(detail)[-3000:])


def has(system):
    assert "BODY OF" not in system
    ours, mine = "- ours: project skill" in system, "- mine: personal skill" in system
    # Claude's folders follow the same setting as the shared ones.
    assert ("- claude-ours: claude project" in system, "- claude-mine: claude personal" in system) == (ours, mine)
    return ours, mine


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Provider)
threading.Thread(target=server.serve_forever, daemon=True).start()

with tempfile.TemporaryDirectory(prefix="cinnamon-skills-") as tmp:
    tmp = Path(tmp).resolve()
    project = tmp / "project"
    skill(project / ".agents/skills", "ours", "project skill")
    skill(tmp / "home/.agents/skills", "mine", "personal skill")
    skill(project / ".claude/skills", "claude-ours", "claude project")
    skill(tmp / "home/.claude/skills", "claude-mine", "claude personal")
    config = tmp / "config"
    config.mkdir()
    settings = config / "settings.json"
    base = {"base_url": f"http://127.0.0.1:{server.server_port}/v1", "model": "m", "decider": "off",
            "notify": False, "christmas": "off", "trusted_folders": {str(project): True}}
    settings.write_text(json.dumps(base))
    settings.chmod(0o600)
    env = {k: v for k, v in os.environ.items() if not k.startswith("CINNAMON_")}
    env.update(HOME=str(tmp / "home"), CINNAMON_CONFIG_DIR=str(config), XDG_STATE_HOME=str(tmp / "state"),
               TERM="xterm-256color", CINNAMON_CLASSIFY="off")

    def cinnamon(*args, **extra):
        return subprocess.run([CINNAMON, *args], cwd=project, env={**env, **extra}, stdin=subprocess.DEVNULL,
                              capture_output=True, text=True, timeout=20)

    def asked(**extra):
        r = cinnamon("-p", "hi", **extra)
        assert r.returncode == 0, r.stderr
        return has(systems[-1])

    check("project skills are listed by default, personal ones aren't", asked() == (True, False), systems)
    check("CINNAMON_SKILLS wins for one run", asked(CINNAMON_SKILLS="all") == (True, True)
          and asked(CINNAMON_SKILLS="off") == (False, False) and "skills" not in json.loads(settings.read_text()))
    r = cinnamon("-p", "hi", CINNAMON_SKILLS="personal")
    check("a misspelled CINNAMON_SKILLS is an error", r.returncode == 2 and "CINNAMON_SKILLS" in r.stderr, r)
    check("the saved choice applies", cinnamon("settings", "set", "skills", "all").returncode == 0
          and asked() == (True, True))
    cinnamon("settings", "set", "skills", "off")
    check("off lists none", asked() == (False, False))
    check("a wrong value is refused", cinnamon("settings", "set", "skills", "mine").returncode != 0)
    cinnamon("settings", "unset", "skills")
    check("unset returns to project", cinnamon("settings", "get", "skills").stdout == "project\n")

    strict = project / ".agents/skills/strict"
    strict.mkdir()
    (strict / "SKILL.md").write_text("---\nroles: [review]\ndescription: review only\n---\nBODY OF strict\n")

    def strict_listed(*args):
        r = cinnamon(*args, "-p", "hi")
        assert r.returncode == 0, r.stderr
        assert has(systems[-1]) == (True, False)
        return "- strict: review only" in systems[-1]

    cinnamon("settings", "role", "set", "review", "m")
    cinnamon("settings", "role", "set", "scout", "m")
    check("a skill for one role reaches only that role", strict_listed("--cinnamon-agent", "--cinnamon-role", "review")
          and not strict_listed("--cinnamon-agent", "--cinnamon-role", "scout")
          and not strict_listed("--cinnamon-agent") and not strict_listed(), systems)

    def prompt(chat, text):
        count = len(systems)
        chat.send(text + "\r")
        deadline = time.monotonic() + 15
        while len(systems) == count:
            assert time.monotonic() < deadline, "no request"
            settle(chat, .1)
        settle(chat, .8)
        return has(systems[-1])

    def settle(chat, seconds):
        end = time.monotonic() + seconds
        while time.monotonic() < end:
            try:
                chat.read_nonblocking(65536, timeout=.1)
            except pexpect.TIMEOUT:
                pass

    def choose(chat, key):
        chat.send("/settings skills\r")
        settle(chat, .6)
        chat.send(key)
        settle(chat, .2)
        chat.send("\r")
        settle(chat, .4)
        chat.send("\x1b")
        settle(chat, .6)

    chat = pexpect.spawn(CINNAMON, cwd=str(project), env=env, dimensions=(40, 100), timeout=15)
    settle(chat, 1.5)
    choose(chat, "\x1b[B")
    check("the panel saves the choice", json.loads(settings.read_text()).get("skills") == "all", settings.read_text())
    check("a change before the first prompt applies at once", prompt(chat, "one") == (True, True))
    choose(chat, "\x1b[B")
    check("a change mid-conversation leaves its prompt alone", prompt(chat, "two") == (True, True))
    chat.send("/new\r")
    settle(chat, .8)
    check("the next conversation picks it up", prompt(chat, "three") == (False, False))
    chat.close(force=True)
print("skills: all checks passed")
