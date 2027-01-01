#!/usr/bin/env python3
"""First-token hedging against mock providers the test controls.

One server plays both models, because the fallback role names no provider
and so runs on the parent's endpoint; the model field routes each request.
Timings keep a full second between the threshold and anything scheduled
around it, and a stalled model waits for its socket to close rather than
for a clock, so a loaded host shouldn't make this flaky.

Usage: python3 tests/hedge.py [path-to-cinnamon]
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
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

CINNAMON = str(Path(sys.argv[1] if len(sys.argv) > 1 else "zig-out/bin/cinnamon").resolve(strict=True))
passed = 0
THRESHOLD = 1.0  # seconds, as saved in the settings below


def check(name, ok, detail=""):
    global passed
    if not ok:
        raise AssertionError(f"{name}: {detail}")
    passed += 1
    print(f"ok {name}")


def chunk(delta=None, finish=None):
    return {"choices": [{"delta": delta or {}, "finish_reason": finish}]}


def text(s):
    return chunk({"content": s})


def reply(s, total=None):
    events = [text(s), chunk({}, "stop")]
    if total is not None:
        events.append({"choices": [], "usage": {"prompt_tokens": total - 10, "completion_tokens": 10, "total_tokens": total}})
    return events


def tool(script, total=None, ident="c1"):
    call = {"index": 0, "id": ident, "type": "function",
            "function": {"name": "execute", "arguments": json.dumps({"script": script})}}
    events = [chunk({"tool_calls": [call]}, "tool_calls")]
    if total is not None:
        events.append({"choices": [], "usage": {"prompt_tokens": total - 10, "completion_tokens": 10, "total_tokens": total}})
    return events


class Mock:
    plan = None
    requests, gone, ports, headers = [], [], [], []

    @staticmethod
    def reset(plan):
        Mock.plan, Mock.requests, Mock.gone, Mock.ports, Mock.headers = plan, [], [], [], []

    @staticmethod
    def models():
        return [r["model"] for r in Mock.requests]


def wait_gone(handler, model, seconds=30):
    """True when the client closed the request, False when the time ran out."""
    end = time.time() + seconds
    while time.time() < end:
        if select.select([handler.connection], [], [], 0.05)[0]:
            try:
                data = handler.connection.recv(1, socket.MSG_PEEK)
            except OSError:
                data = b""
            if not data:
                Mock.gone.append(model)
                return True
            return False  # the client sent more, which no case here does
    return False


def later(handler, model, seconds, events):
    """Answer after a delay, unless the client goes away first."""
    if not wait_gone(handler, model, seconds):
        handler.sse(events)


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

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
            self.send_chunk(f"data: {json.dumps(event)}\n\n".encode())
        if done:
            self.send_chunk(b"data: [DONE]\n\n")
        self.send_chunk(b"")

    def error(self, status, message="overloaded"):
        body = json.dumps({"error": {"message": message}}).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        priced = {"prompt": "0.000001", "completion": "0.00001"}
        body = json.dumps({"data": [{"id": "mock-1", "context_window": 200000, "pricing": priced},
                                    {"id": "fast-1", "pricing": priced}, {"id": "bare"}]}).encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        Mock.requests.append(body)
        Mock.headers.append(dict(self.headers))
        Mock.ports.append(self.client_address[1])
        try:
            Mock.plan(body, self)
        except (BrokenPipeError, ConnectionResetError):
            pass


server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
server.daemon_threads = True
server.handle_error = lambda *args: None
threading.Thread(target=server.serve_forever, daemon=True).start()
url = f"http://127.0.0.1:{server.server_port}/v1"
tmp = Path(tempfile.mkdtemp(prefix="cinnamon-hedge-test-")).resolve()
work = tmp / "work"
work.mkdir()
env = {k: v for k, v in os.environ.items() if not k.startswith(("CINNAMON_", "GIT_", "XDG_")) and "API_KEY" not in k}
env.update(HOME=str(tmp), XDG_CONFIG_HOME=str(tmp / "config"), XDG_STATE_HOME=str(tmp / "state"),
           XDG_RUNTIME_DIR=str(tmp / "runtime"), TMUX_TMPDIR=str(tmp), CINNAMON_TRACE="0",
           CINNAMON_RETRIES="0", CINNAMON_DECIDER="off", CINNAMON_CLASSIFY="off", TERM="xterm-256color",
           OPENROUTER_API_KEY="mock-key")
custom = ["--base-url", url, "--model", "mock-1"]


def run(*args, select=custom, timeout=60):
    return subprocess.run([CINNAMON, *select, *args], cwd=work, env=env, text=True,
                          capture_output=True, timeout=timeout, input="")


def settings(*args):
    return subprocess.run([CINNAMON, "settings", *args], cwd=work, env=env, text=True, capture_output=True)


def settled():
    """Let a mock thread notice a closed socket before the check reads it."""
    end = time.time() + 5
    while time.time() < end and not Mock.gone:
        time.sleep(0.05)
    return Mock.gone


def slow_then(answer, seconds=2.5):
    def plan(body, h):
        if body["model"] == "fast-1":
            h.sse(reply("LOSER"))
        else:
            later(h, body["model"], seconds, reply(answer))
    return plan


try:
    # --- the settings ---------------------------------------------------------
    check("hedging is off by default", settings("get", "hedge").stdout == "off\n", settings("get", "hedge"))
    check("the threshold has a default", settings("get", "hedge-after").stdout == "8s\n", settings("get", "hedge-after"))
    check("a bad threshold is refused", settings("set", "hedge-after", "soon").returncode == 2)
    check("a role that doesn't exist is refused", settings("set", "hedge-role", "nope").returncode != 0,
          settings("set", "hedge-role", "nope"))
    settings("set", "hedge-after", "1s")
    settings("role", "set", "fast", "fast-1", "--description", "the fallback")

    # Off, with a fallback configured: the slow model is left alone.
    settings("set", "hedge-role", "fast")
    Mock.reset(slow_then("slow but done"))
    r = run("-p", "x")
    check("nothing hedges while it's off", r.returncode == 0 and r.stdout == "slow but done\n"
          and Mock.models() == ["mock-1"], (r, Mock.models()))

    # On, with no fallback configured.
    settings("set", "hedge", "on")
    settings("unset", "hedge-role")
    Mock.reset(slow_then("still slow"))
    r = run("-p", "x")
    check("nothing hedges without a fallback", r.returncode == 0 and r.stdout == "still slow\n"
          and Mock.models() == ["mock-1"], (r, Mock.models()))
    settings("set", "hedge-role", "fast")

    # A prompt answer never starts a second request, and neither does a
    # stream that sent its first token and then took its time.
    Mock.reset(lambda body, h: h.sse(reply("quick")))
    r = run("-p", "x")
    check("a prompt answer isn't hedged", r.stdout == "quick\n" and Mock.models() == ["mock-1"], (r, Mock.models()))

    turns = {"n": 0}

    def two_turns(body, h):
        turns["n"] += 1
        h.sse(tool("true") if turns["n"] == 1 else reply("done"))

    Mock.reset(two_turns)
    r = run("-p", "x")
    check("a prompt tool loop keeps its pooled connection", r.stdout == "done\n"
          and len(set(Mock.ports)) == 1, (r, Mock.ports))

    def thinking(h):
        h.sse_head()
        h.send_chunk(f"data: {json.dumps(text('Working. '))}\n\n".encode())
        time.sleep(THRESHOLD + 1.5)
        h.send_chunk(f"data: {json.dumps(text('Done.'))}\n\n".encode())
        h.send_chunk(f"data: {json.dumps(chunk({}, 'stop'))}\n\n".encode())
        h.send_chunk(b"data: [DONE]\n\n")
        h.send_chunk(b"")

    Mock.reset(lambda body, h: h.sse(reply("LOSER")) if body["model"] == "fast-1" else thinking(h))
    r = run("-p", "x")
    check("the race stops at the first token", r.stdout == "Working. Done.\n"
          and Mock.models() == ["mock-1"], (r, Mock.models()))

    # --- the fallback wins ------------------------------------------------------
    # The primary stalls before its headers and would have run a script of
    # its own; the fallback's tool call is the one that runs, and the next
    # request goes back to the primary with only the fallback in its history.
    seen = {"mock-1": 0}

    def fallback_wins(body, h):
        if body["model"] == "fast-1":
            h.sse(tool("echo fallback >> ran", 600))
            return
        seen["mock-1"] += 1
        if seen["mock-1"] == 1:
            wait_gone(h, "mock-1")  # stalled until cinnamon closes it
        else:
            h.sse(reply("finished", 700))

    Mock.reset(fallback_wins)
    started = time.time()
    r = run("-p", "do it")
    elapsed = time.time() - started
    check("the fallback answers a stalled request", r.returncode == 0 and r.stdout == "finished\n"
          and Mock.models() == ["mock-1", "fast-1", "mock-1"], (r, Mock.models()))
    check("it didn't wait for the stalled model", elapsed < 10, elapsed)
    check("the stalled request was really closed", settled() == ["mock-1"], Mock.gone)
    check("only the winner's tool call ran", (work / "ran").read_text() == "fallback\n")
    history = json.dumps(Mock.requests[2]["messages"])
    check("the history holds the winner and no loser", "fallback >> ran" in history
          and "LOSER" not in history and "LOSER" not in r.stdout + r.stderr, history[-800:])
    check("the notice names the hedge, the winner and the cancelled cost",
          "hedged after 1s" in r.stderr and "custom/fast-1 answered first" in r.stderr
          and "cancelled" in r.stderr and "about" in r.stderr and "tokens" in r.stderr, r.stderr)

    # --- the primary wins after all ---------------------------------------------
    def primary_wins(body, h):
        if body["model"] == "fast-1":
            # Would have run its own script, long after the primary replied.
            later(h, "fast-1", 20, tool("echo loser >> ran"))
        else:
            later(h, "mock-1", THRESHOLD + 1.5, reply("mine after all", 500))

    Mock.reset(primary_wins)
    r = run("--json", "x")
    events = [json.loads(line) for line in r.stdout.splitlines()]
    said = "".join(e.get("text", "") for e in events if e["type"] == "text")
    notices = [e["message"] for e in events if e["type"] == "notice"]
    check("a primary that wakes up keeps the turn", r.returncode == 0 and said == "mine after all"
          and Mock.models() == ["mock-1", "fast-1"], (r, Mock.models(), events))
    check("the fallback was really closed", settled() == ["fast-1"], Mock.gone)
    check("no loser text or tool call survives", (work / "ran").read_text() == "fallback\n"
          and "loser" not in r.stdout)
    check("--json carries the hedge as a notice event",
          any("custom/mock-1 answered first" in n for n in notices), events)

    # A fallback that refuses leaves the primary to finish on its own.
    Mock.reset(lambda body, h: h.error(500) if body["model"] == "fast-1"
               else later(h, "mock-1", THRESHOLD + 1.2, reply("on my own")))
    r = run("-p", "x")
    check("a refused fallback doesn't take the turn down", r.returncode == 0
          and r.stdout == "on my own\n" and Mock.models() == ["mock-1", "fast-1"], (r, Mock.models()))

    # --- bookkeeping isn't a first token -----------------------------------------
    # Anthropic sends message_start at once and may then queue for a long
    # time, so the threshold has to measure content rather than bytes.
    def anthropic(body, h):
        h.sse_head()
        h.send_chunk(b'data: {"type": "message_start", "message": {"usage": {"input_tokens": 321}}}\n\n')
        if body["model"] != "fast-1":
            wait_gone(h, body["model"])
            return
        for event in [
            {"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": ""}},
            {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "claude-ish"}},
            {"type": "message_delta", "delta": {"stop_reason": "end_turn"}, "usage": {"output_tokens": 3}},
            {"type": "message_stop"},
        ]:
            h.send_chunk(f"data: {json.dumps(event)}\n\n".encode())
        h.send_chunk(b"")

    Mock.reset(anthropic)
    r = run("--protocol", "anthropic", "-p", "x")
    check("message_start doesn't count as a first token", r.returncode == 0 and r.stdout == "claude-ish\n"
          and Mock.models() == ["mock-1", "fast-1"] and settled() == ["mock-1"], (r, Mock.models(), Mock.gone))

    # --- spending -----------------------------------------------------------------
    # The fallback reports 600 tokens, which alone wouldn't reach a limit of
    # 1,000. Only counting the cancelled request's input as well stops the
    # run before its next request.
    seen = {"mock-1": 0}
    Mock.reset(fallback_wins)
    r = run("--limit-tokens", "1000", "-p", "do it")
    check("both requests count toward the limit", r.returncode == 3
          and Mock.models() == ["mock-1", "fast-1"] and "token limit reached" in r.stderr,
          (r, Mock.models()))

    # A cost limit can't price the fallback, so the hedge doesn't start.
    settings("role", "set", "unpriced", "bare")
    settings("set", "hedge-role", "unpriced")
    Mock.reset(slow_then("priced only"))
    r = run("--limit-cost", "1", "-p", "x", select=["--provider", "openrouter", "--base-url", url, "--model", "mock-1"])
    check("an unpriced fallback isn't hedged to under a cost limit", r.returncode == 0
          and r.stdout == "priced only\n" and Mock.models() == ["mock-1"], (r, Mock.models()))
    settings("set", "hedge-role", "fast")
    Mock.reset(lambda body, h: h.sse(reply("both priced", 600)) if body["model"] == "fast-1" else wait_gone(h, "mock-1"))
    r = run("--limit-cost", "1", "-p", "x", select=["--provider", "openrouter", "--base-url", url, "--model", "mock-1"])
    check("a cost limit prices the cancelled request too", r.returncode == 0 and "$" in r.stderr
          and "openrouter/fast-1 answered first" in r.stderr, r)

    # A primary that fails outright after the threshold leaves the
    # fallback it already started to finish the job.
    def primary_fails(body, h):
        if body["model"] == "fast-1":
            later(h, "fast-1", 1.2, reply("rescued"))
        elif not wait_gone(h, "mock-1", THRESHOLD + 0.6):
            h.error(500, "primary gave up")

    Mock.reset(primary_fails)
    r = run("-p", "x")
    check("a failing primary hands over to the fallback", r.returncode == 0 and r.stdout == "rescued\n", r)

    # Responses bookkeeping isn't a first token either.
    def responses(body, h):
        h.sse_head()
        h.send_chunk(b'data: {"type": "response.created", "response": {"reasoning": {"effort": "high"}}}\n\n')
        if body["model"] != "fast-1":
            wait_gone(h, body["model"])
            return
        for event in [{"type": "response.output_text.delta", "delta": "responses-ish"},
                      {"type": "response.completed", "response": {"usage": {"input_tokens": 10, "output_tokens": 2}}}] :
            h.send_chunk(f"data: {json.dumps(event)}\n\n".encode())
        h.send_chunk(b"")

    Mock.reset(responses)
    r = run("--protocol", "responses", "-p", "x")
    check("response.created doesn't count as a first token", r.returncode == 0
          and r.stdout == "responses-ish\n" and settled() == ["mock-1"], (r, Mock.gone))

    # Reasoning is signed to the model that thought it, in both directions.
    seen = {"mock-1": 0}

    def thinking_history(body, h):
        if body["model"] == "fast-1":
            h.sse([chunk({"reasoning_content": "FALLTHINK"})] + tool("true", ident="c2"))
            return
        seen["mock-1"] += 1
        if seen["mock-1"] == 1:
            h.sse([chunk({"reasoning_content": "SECRETTHINK"})] + tool("true", ident="c1"))
        elif seen["mock-1"] == 2:
            wait_gone(h, "mock-1")
        else:
            h.sse(reply("clean history"))

    Mock.reset(thinking_history)
    r = run("-p", "x")
    fallback_body = json.dumps(next(b for b in Mock.requests if b["model"] == "fast-1"))
    last = json.dumps(Mock.requests[-1])
    check("neither model is sent the other's reasoning", r.stdout == "clean history\n"
          and "SECRETTHINK" not in fallback_body and "FALLTHINK" not in last
          and "c2" in last, (r, fallback_body[-500:], last[-500:]))

    # Ctrl-C stops both requests, not just the one in this process.
    Mock.reset(lambda body, h: wait_gone(h, body["model"]))
    proc = subprocess.Popen([CINNAMON, *custom, "-p", "x"], cwd=work, env=env, text=True,
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE, stdin=subprocess.DEVNULL)
    end = time.time() + 20
    while len(Mock.requests) < 2 and time.time() < end:
        time.sleep(0.05)
    proc.send_signal(2)
    out, err = proc.communicate(timeout=20)
    end = time.time() + 5
    while len(Mock.gone) < 2 and time.time() < end:
        time.sleep(0.05)
    check("interrupting a race closes both requests", proc.returncode == 130
          and sorted(Mock.gone) == ["fast-1", "mock-1"], (proc.returncode, out, err, Mock.gone))

    # An expired fallback sign-in isn't renewed inline. Holding the
    # credential lock stands in for a slow token server, the way
    # tests/signin.py does it: resolving the fallback in the request
    # would wait here, past the primary's own answer and the timeout.
    config_dir = tmp / "config" / "cinnamon"
    config_dir.mkdir(parents=True, exist_ok=True)

    def save_claude(access, expires):
        entry = {"type": "oauth", "access": access, "refresh": "r", "expires": expires,
                 "base_url": url, "model": "claude-sonnet-4-6"}
        part = config_dir / "auth.json.new"
        part.write_text(json.dumps({"providers": {"claude": entry}}))
        part.replace(config_dir / "auth.json")

    save_claude("old", 1)
    settings("role", "set", "expired", "claude-sonnet-4-6", "--provider", "claude")
    settings("set", "hedge-role", "expired")
    lock = open(config_dir / "auth.json.lock", "w")
    fcntl.flock(lock, fcntl.LOCK_EX)
    try:
        Mock.reset(slow_then("primary anyway"))
        started = time.time()
        r = run("-p", "x", timeout=12)
        elapsed = time.time() - started
    finally:
        # Fresh before the lock goes, so the renewal child reloads a good
        # token under it and nothing here reaches a real token server.
        save_claude("new", int(time.time()) + 3600)
        lock.close()
    check("an expired fallback doesn't block the request on renewal",
          r.returncode == 0 and r.stdout == "primary anyway\n" and elapsed < 8
          and Mock.models() == ["mock-1"] and "renewing it" in r.stderr,
          (r, elapsed, Mock.models()))
    # OpenCode Go routes by conversation and refuses a request that
    # names none, so the fallback has to hear about the conversation
    # the primary is having rather than a fresh one per race.
    (config_dir / "auth.json").write_text(json.dumps({"providers": {
        "opencode-go": {"type": "api_key", "key": "go-key", "base_url": url}}}))
    settings("role", "set", "go", "go-1", "--provider", "opencode-go")
    settings("set", "hedge-role", "go")
    Mock.reset(lambda body, h: h.sse(reply("go answered")) if body["model"] == "go-1"
               else wait_gone(h, body["model"]))
    r = run("-p", "x", select=["--provider", "opencode-go", "--model", "mock-1"])
    go_sessions = [h.get("x-opencode-session", "") for h in Mock.headers]
    check("a Go fallback answers the same conversation",
          r.returncode == 0 and r.stdout == "go answered\n" and Mock.models() == ["mock-1", "go-1"]
          and len(go_sessions) == 2 and go_sessions[0] == go_sessions[1]
          and re.fullmatch(r"ses_[0-9a-f]{32}", go_sessions[0])
          and all(h.get("Authorization") == "Bearer go-key" for h in Mock.headers),
          (r, Mock.models(), go_sessions))
    settings("set", "hedge-role", "fast")

    # --- the other surfaces ---------------------------------------------------------
    def subagent(body, h):
        said = json.dumps(body["messages"])
        if "child task" in said and not any(m["role"] == "tool" for m in body["messages"]):
            if body["model"] == "fast-1":
                h.sse(reply("child answer"))
            else:
                wait_gone(h, "mock-1")
        elif any(m["role"] == "tool" for m in body["messages"]):
            h.sse(reply("root done"))
        else:
            h.sse(tool("m.agent --shared child task"))

    Mock.reset(subagent)
    r = run("-p", "delegate")
    check("a subagent's stalled request hedges too", r.returncode == 0 and "root done" in r.stdout
          and "fast-1" in Mock.models() and settled() == ["mock-1"], (r, Mock.models(), Mock.gone))

    class Client:
        def __init__(self):
            self.p = subprocess.Popen([CINNAMON, "acp", *custom], cwd=work, env=env, text=True,
                                      stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
            self.next = 0
            self.call("initialize", protocolVersion=1)
            self.session = self.call("session/new", cwd=str(work), mcpServers=[])[0]["result"]["sessionId"]

        def call(self, method, **params):
            self.next += 1
            self.p.stdin.write(json.dumps({"jsonrpc": "2.0", "id": self.next, "method": method, "params": params}) + "\n")
            self.p.stdin.flush()
            said = ""
            for line in self.p.stdout:
                m = json.loads(line)
                if m.get("id") == self.next and "method" not in m:
                    return m, said
                said += line
            raise AssertionError("cmn acp ended")

    Mock.reset(lambda body, h: h.sse(reply("editor answer")) if body["model"] == "fast-1" else wait_gone(h, "mock-1"))
    c = Client()
    m, said = c.call("session/prompt", sessionId=c.session, prompt=[{"type": "text", "text": "hi"}])
    c.p.stdin.close()
    c.p.wait(10)
    check("an editor session hedges and hears about it", "editor answer" in said
          and "custom/fast-1 answered first" in said and settled() == ["mock-1"], (said, Mock.gone))

    # The terminal, where the composer shares every wait with the socket.
    subprocess.run([CINNAMON, "settings", "trust", "add"], cwd=work, env=env, check=True, capture_output=True)
    Mock.reset(lambda body, h: h.sse(reply("terminal answer")) if body["model"] == "fast-1" else wait_gone(h, "mock-1"))
    pid, fd = pty.fork()
    if pid == 0:
        os.chdir(work)
        os.execve(CINNAMON, [CINNAMON, *custom], env)
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 200, 0, 0))
    screen = ""

    def expect(wanted, seconds=30):
        global screen
        end = time.time() + seconds
        while time.time() < end:
            if select.select([fd], [], [], 0.1)[0]:
                screen += os.read(fd, 65536).decode(errors="replace")
            plain = " ".join(re.sub(r"\x1b\[[0-9;?<>=]*[ -/]*[@-~]|\x1b\][^\x07\x1b]*(\x07|\x1b\\)", "", screen).split())
            if wanted in plain:
                return True
        return False

    time.sleep(1)
    os.write(fd, b"hello\r")
    ok = expect("terminal answer") and expect("custom/fast-1 answered first", 5)
    check("the terminal hedges under its composer", ok and settled() == ["mock-1"],
          (screen[-3000:], Mock.models(), Mock.gone))
    os.write(fd, b"/exit\r")
    try:
        while os.read(fd, 65536):
            pass
    except OSError:
        pass
    os.waitpid(pid, 0)

    print(f"{passed} checks passed")
finally:
    subprocess.run(["tmux", "-L", "cinnamon", "kill-server"], env=env, stderr=subprocess.DEVNULL)
    server.shutdown()
    shutil.rmtree(tmp, ignore_errors=True)
