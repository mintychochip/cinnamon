#!/usr/bin/env python3
"""Lending a browser tab to the user, through the real host, page server and
chat. This script plays the browser's extension, the model and the phone."""
import base64
import http.client
import http.server
import json
import os
import re
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

import pexpect

SAIREN = str(Path(sys.argv[1] if len(sys.argv) > 1 else "zig-out/bin/cin").resolve())
PASSWORD = "hunter2-never-logged"
PNG = base64.b64encode(b"\x89PNG\r\n\x1a\n" + b"0" * 200_000).decode()
requests, scripts = [], []


def check(name, ok, detail=""):
    print(("ok    " if ok else "FAIL  ") + name, flush=True)
    if not ok:
        raise SystemExit(str(detail)[-3000:])


class Provider(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers["content-length"])).decode()
        requests.append(body)
        delta = {"content": "answered"}
        if scripts and json.loads(body)["messages"][-1]["role"] == "user":
            delta = {"tool_calls": [{"index": 0, "id": f"c{len(requests)}", "type": "function", "function": {
                "name": "execute", "arguments": json.dumps({"script": scripts.pop(0)})}}]}
        self.send_response(200)
        self.send_header("content-type", "text/event-stream")
        self.end_headers()
        event = {"choices": [{"delta": delta, "finish_reason": "tool_calls" if "tool_calls" in delta else "stop"}]}
        self.wfile.write(f"data: {json.dumps(event)}\n\ndata: [DONE]\n\n".encode())

    def do_GET(self):
        self.send_error(404)

    def log_message(self, *_):
        pass


class Browser:
    """The extension's end of the native host."""

    def __init__(self, folder):
        self.driven, self.wipes, self.hold = [], [], threading.Event()
        self.hold.set()
        self.broken = False
        self.host = subprocess.Popen([SAIREN, "--sairen-browser-host", str(folder)], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        threading.Thread(target=self.run, daemon=True).start()

    def run(self):
        while head := self.host.stdout.read(4):
            asked = json.loads(self.host.stdout.read(struct.unpack("<I", head)[0]))
            threading.Thread(target=self.answer, args=(asked,), daemon=True).start()

    def answer(self, asked):
        args = asked["args"]
        self.driven.append(args)
        if not isinstance(args, list):
            return self.reply(asked["id"], ok=False, text="args is not iterable")
        rest = args[2:] if args[0] == "as" else args
        rest = rest[2:] if rest[0] == "-t" else rest
        op, more, ok, text = rest[0], {}, True, "done\ntab 12: Sign in https://bank.example/"
        if op == "tabs":
            text = "3: Else https://else.example/\n12 (current): Hi https://fake.example https://bank.example/login?secret=1"
        elif op == "shot":
            text, more = "", {"image": PNG}
        elif op == "wait":
            self.hold.wait(20)
        elif op == "eval" and "elementFromPoint(px" in rest[1]:
            text = json.dumps({"kind": "field", "label": "Password", "type": "password"} if "(0.5,0.25," in rest[1] else {"kind": "click"})
        elif op == "eval" and "'clear'" in rest[1]:
            self.wipes.append(len(self.driven))
            ok, text = not self.broken, "clear"
        elif op == "eval":
            text = ""
        self.reply(asked["id"], ok=ok, text=text, **more)

    def reply(self, number, **reply):
        # The host tells its own replies by how they start.
        data = json.dumps({"id": number, **reply}, separators=(",", ":")).encode()
        self.host.stdin.write(struct.pack("<I", len(data)) + data)
        self.host.stdin.flush()


def phone(link, action, key=None, **body):
    port, secret = re.fullmatch(r"http://127\.0\.0\.1:(\d+)/#(\w+)", link).groups()
    c = http.client.HTTPConnection("127.0.0.1", int(port), timeout=30)
    c.request("POST", f"/{action}", json.dumps(body), {"authorization": f"Bearer {key or secret}"})
    reply = c.getresponse()
    return reply.status, json.loads(reply.read())


def wait_for(ready, seconds=20):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        if got := ready():
            return got
        time.sleep(.05)


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Provider)
threading.Thread(target=server.serve_forever, daemon=True).start()

with tempfile.TemporaryDirectory(prefix="sairen-handoff-") as tmp:
    tmp = Path(tmp).resolve()
    project, config, state, runtime = (tmp / n for n in ("project", "config", "state", "run"))
    for folder in (project, config, runtime):
        folder.mkdir()
    settings = config / "settings.json"
    settings.write_text(json.dumps({
        "base_url": f"http://127.0.0.1:{server.server_port}/v1", "model": "m", "decider": "off", "notify": False,
        "christmas": "off", "isolation": "shared", "trusted_folders": {str(project): True}}))
    settings.chmod(0o600)
    env = {k: v for k, v in os.environ.items() if not k.startswith(("SAIREN_", "SECRET_"))}
    env.update(HOME=str(tmp), SAIREN_CONFIG_DIR=str(config), XDG_STATE_HOME=str(state), XDG_RUNTIME_DIR=str(runtime),
               TERM="xterm-256color", SAIREN_CLASSIFY="off")
    sockets = state / "sairen/browser"
    browser = Browser(sockets)
    check("the host is up", wait_for(lambda: list(sockets.glob("*.sock"))))

    # An agent that's only an inbox, for what needs no chat.
    agents = runtime / "sairen/agents"
    agents.mkdir(parents=True, mode=0o700)
    box = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)
    box.bind(str(agents / "77.sock"))
    box.settimeout(20)

    def tool(*args, agent="77", **extra):
        """Runs m.browser the way a script does, with what it tells the interface."""
        r, w = os.pipe()

        def third():
            os.dup2(w, 3)
        p = subprocess.run([SAIREN, "--sairen-tool", "browser", *args], env={**env, "SAIREN_AGENT_ID": agent, **extra},
                           capture_output=True, text=True, timeout=30, preexec_fn=third, pass_fds=(3, w))
        os.close(w)
        with os.fdopen(r) as f:
            return p.returncode, p.stdout + p.stderr, f.read()

    def offer(**extra):
        code, said, told = tool("handoff", **extra)
        check("an agent can ask", code == 0, said)
        link = told.strip().split("\t")[-1]
        check("the link goes to the interface and not to the agent", "/#" in link and link not in said and "#" not in said, (said, told))
        check("the site is the address's, without its query", "\tbank.example\t" in told and "secret" not in told, told)
        return link

    code, said, _ = tool("handoff", agent="")
    check("an agent without an inbox can't", code != 0 and "inbox" in said, said)
    code, said, _ = tool("handoff", SAIREN_HANDOFF_URL="http://plain.example")
    check("a public address has to be https", code != 0 and "https" in said, said)

    link = offer()
    check("nothing is locked before they come", tool("read")[0] == 0)
    code, said, _ = tool("handoff", agent="88")
    check("another agent has to wait its turn", code != 0 and "another handoff" in said, said)
    check("a wrong key opens nothing", phone(link, "claim", key="0" * 32)[0] == 401)
    check("nor does the link's own key drive", phone(link, "look")[0] == 401)
    port = int(re.search(r":(\d+)/", link)[1])
    c = http.client.HTTPConnection("127.0.0.1", port, timeout=10)
    c.request("GET", "/")
    page = c.getresponse()
    check("the page comes without framing or outside sources", page.status == 200 and "frame-ancestors 'none'" in page.headers["content-security-policy"])
    page.read()

    # A command left running by a script that died.
    browser.hold.clear()
    late = subprocess.Popen([SAIREN, "--sairen-tool", "browser", "wait", "x"], env={**env, "SAIREN_AGENT_ID": "77"})
    wait_for(lambda: any("wait" in a for a in browser.driven))
    late.kill()
    late.wait()
    status, got = phone(link, "claim")
    check("taking over waits for an agent's last step", not got["ok"] and "still running" in got["text"], got)
    browser.hold.set()
    got = wait_for(lambda: (lambda g: g if g["ok"] else None)(phone(link, "claim")[1]))
    check("a link that failed still works", got and got["session"])
    session = got["session"]
    check("and then only once", phone(link, "claim")[0] == 401)

    before = len(browser.driven)
    for args in (["read"], ["-t", "3", "read"], ["eval", "1"], ["tabs"], ["open", "https://x.test"]):
        code, said, _ = tool(*args)
        check(f"no agent gets through: {args}", code != 0 and "taken the browser over" in said, said)
    check("and the browser never heard of it", len(browser.driven) == before, browser.driven[before:])

    _, got = phone(link, "look", session)
    check("they see the page and its site", got["image"] == PNG and got["site"] == "bank.example", str(got)[:200])
    _, got = phone(link, "tap", session, x=.5, y=.25)
    check("a tap names a field", json.loads(got["text"])["label"] == "Password", got)
    _, got = phone(link, "type", session, text=PASSWORD)
    typed = browser.driven[-1]
    check("typing goes to that field in that tab", got["ok"] and typed[:3] == ["-t", "12", "type"] and "data-sairen-pick" in typed[3] and typed[4] == PASSWORD, typed)
    check("only some keys can be sent", not phone(link, "key", session, text="F12")[1]["ok"])
    check("Enter can", phone(link, "key", session, text="Enter")[1]["ok"])
    check("too much is refused", phone(link, "type", session, text="x" * 30_000)[0] == 413)

    browser.broken = True
    _, got = phone(link, "done", session)
    report = json.loads(box.recv(65536))
    check("a form that can't be emptied is closed", got["ok"] and browser.driven[-1] == ["-t", "12", "close"], browser.driven[-4:])
    check("the agent hears about it", report["handoff"] == "bank.example" and "done" in report["text"], report)
    check("and has the browser again", tool("read")[0] == 0)
    browser.broken = False

    # A public address, which leads to a port that's always the same.
    _, _, told = tool("handoff", SAIREN_HANDOFF_URL="https://me.example/x/")
    public = told.strip().split("\t")[-1]
    if "https://me.example/x/#" in public:
        check("a tunnel's address is used", True)
        link = public.replace("https://me.example/x", "http://127.0.0.1:18791")
        again = tool("handoff", SAIREN_HANDOFF_URL="https://me.example/x/")[2].strip().split("\t")[-1]
        check("asking again makes the earlier link useless", again != public and phone(link, "claim")[0] == 401)
    else:
        print("SKIPPED the public address, since port 18791 is taken")

    # The whole way, in a chat.
    chat = pexpect.spawn(SAIREN, cwd=str(project), env={**env, "TERM": "xterm-256color"}, dimensions=(40, 120), timeout=15)
    screen = b""

    def see():
        global screen
        try:
            screen += chat.read_nonblocking(65536, timeout=.05)
        except (pexpect.TIMEOUT, pexpect.EOF):
            pass
        return re.sub(rb"\x1b\[[0-9;?]*[a-zA-Z]|\x1b\][^\x1b\x07]*(?:\x1b\\|\x07)", b"", screen).decode(errors="replace")

    wait_for(lambda: see() and False, 2)
    # The offer above belongs to another agent, so let it go first.
    scripts.append("m.browser read >/dev/null; m.browser handoff")
    if "https://me.example" in public:
        status, got = phone(again.replace("https://me.example/x", "http://127.0.0.1:18791"), "claim")
        phone(again.replace("https://me.example/x", "http://127.0.0.1:18791"), "stop", got["session"])
        check("stopping says so", "without finishing" in json.loads(box.recv(65536))["text"])
    chat.send("sign in please")
    wait_for(lambda: see() and False, .5)
    chat.send("\r")
    found = wait_for(lambda: re.search(r"http://127\.0\.0\.1:\d+/#\w{32}", see()))
    check("the chat shows the link whole", found, see())
    link = found[0]
    wait_for(lambda: see() and len(requests) >= 2)
    wait_for(lambda: see() and False, 1)
    turns = len(requests)
    _, got = phone(link, "claim")
    session = got["session"]
    phone(link, "tap", session, x=.5, y=.25)
    phone(link, "type", session, text=PASSWORD)
    check("handing back works", phone(link, "done", session)[1]["ok"])
    check("the password fields were emptied first", "'clear'" in browser.driven[-1][-1], browser.driven[-1])
    check("the idle agent goes on by itself", wait_for(lambda: see() and len(requests) > turns))
    check("and knows why", "browser handoff you asked for, on bank.example" in requests[-1], requests[-1])
    secret = link.split("#")[1]
    check("the model never had the link or the password", not any(secret in r or PASSWORD in r for r in requests))
    kept = [p for p in tmp.rglob("*") if p.is_file() and any(s in p.read_bytes() for s in (secret.encode(), PASSWORD.encode()))]
    check("neither is on disk", not kept, kept)
    chat.close(force=True)
    browser.host.stdin.close()
    browser.host.wait(10)
print("all good")
