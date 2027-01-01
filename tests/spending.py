#!/usr/bin/env python3
"""Spending limits against a mock provider: no real model, key or setting.

Usage: python3 tests/spending.py [path-to-sairen]
"""
import base64
import fcntl
import json
import os
import pty
import re
import select
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import termios
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

SAIREN = str(Path(sys.argv[1] if len(sys.argv) > 1 else "zig-out/bin/sairen").resolve(strict=True))
passed = 0


def check(name, ok, detail=""):
    global passed
    if not ok:
        raise AssertionError(f"{name}: {detail}")
    passed += 1
    print(f"ok {name}")


def say(text, total=0, **usage):
    """An answer, or with a list, one script. No usage chunk when total is None."""
    if isinstance(text, list):
        call = {"index": 0, "id": "c", "type": "function",
                "function": {"name": "execute", "arguments": json.dumps({"script": text[0]})}}
        events = [{"choices": [{"delta": {"tool_calls": [call]}, "finish_reason": "tool_calls"}]}]
    else:
        events = [{"choices": [{"delta": {"content": text}, "finish_reason": "stop"}]}]
    if total is not None and "usage" in usage:
        events.append({"choices": [], "usage": usage["usage"]})
    elif total is not None:
        events.append({"choices": [], "usage": {"prompt_tokens": total - 10, "completion_tokens": 10, "total_tokens": total, **usage}})
    return events


class Mock(BaseHTTPRequestHandler):
    respond = None
    requests, gets = [], []
    pricing = {"prompt": "0.000001", "completion": "0.00001"}

    def log_message(self, *args):
        pass

    def do_GET(self):
        Mock.gets.append(self.path)
        body = json.dumps({"data": [{"id": "mock", "context_window": 1000, "pricing": Mock.pricing},
                                     {"id": "go-mock", "type": "chat", "cost": {"text": {
                                         "input": {"price": 1, "cache": {"read": 0.1}},
                                         "output": {"price": 10}}}},
                                     {"id": "bare"}]}).encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        Mock.requests.append(body)
        events = Mock.respond(body)
        if events == ["silent"]:  # taken, but the connection ends before any headers
            return
        if isinstance(events[0], int):
            self.send_response(events[0])
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        cut = events[-1] == "cut"
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        for event in events[:-1] if cut else events:
            self.wfile.write(f"data: {json.dumps(event)}\n\n".encode())
        if not cut:
            self.wfile.write(b"data: [DONE]\n\n")


def queue(*steps):
    steps = list(steps)
    Mock.requests.clear()
    Mock.gets.clear()
    Mock.respond = lambda body: steps.pop(0)
    return steps


def prompt(body):
    return next(m["content"] for m in body["messages"] if m["role"] == "user")


def ledgers():
    return set(Path("/tmp").glob("sairen-spending.*"))


server = ThreadingHTTPServer(("127.0.0.1", 0), Mock)
server.daemon_threads = True
server.handle_error = lambda *args: None
threading.Thread(target=server.serve_forever, daemon=True).start()
url = f"http://127.0.0.1:{server.server_port}/v1"
tmp = Path(tempfile.mkdtemp(prefix="sairen-spending-test-")).resolve()
work = tmp / "work"
work.mkdir()
env = {k: v for k, v in os.environ.items() if not k.startswith(("SAIREN_", "GIT_", "XDG_")) and "API_KEY" not in k}
env.update(HOME=str(tmp), XDG_CONFIG_HOME=str(tmp / "config"), XDG_STATE_HOME=str(tmp / "state"), XDG_RUNTIME_DIR=str(tmp / "runtime"),
           TMUX_TMPDIR=str(tmp), SAIREN_TRACE="0", SAIREN_RETRIES="0", SAIREN_DECIDER="off", SAIREN_CLASSIFY="off",
           TERM="xterm-256color", OPENROUTER_API_KEY="mock-key", OPENCODE_API_KEY="mock-key")
custom = ["--base-url", url, "--model", "mock"]
router = ["--provider", "openrouter", "--base-url", url, "--model", "mock"]
go = ["--provider", "opencode-go", "--base-url", url, "--model", "go-mock"]


def run(*args, select=custom, stdin=None, **extra):
    return subprocess.run([SAIREN, *select, *args], cwd=work, env=env | extra, text=True, capture_output=True, timeout=60, input=stdin or "")


before = ledgers()
try:
    # --- one process ----------------------------------------------------------
    left = queue(say(["echo one > one"], 600), say(["sleep 0.3; echo two > two"], 600), say("never", 1))
    r = run("--limit-tokens", "1k", "-p", "work")
    check("a run stops before the request after its limit, with its own exit status",
          r.returncode == 3 and len(Mock.requests) == 2 and len(left) == 1, r)
    check("the script the last reply asked for still finished", (work / "two").read_text() == "two\n")
    check("the message says what was spent and how to go on",
          "token limit reached: this run and its subagents used 1,200 of 1,000 tokens" in r.stderr
          and "higher --limit-tokens" in r.stderr, r.stderr)
    check("usage is requested with tracing off, and nothing is traced",
          Mock.requests[0]["stream_options"] == {"include_usage": True} and not list(tmp.glob("state/sairen/traces/*")))
    queue(say("ok", 5000))
    r = run("--limit-tokens", "1k", "-p", "work")
    check("a request in flight can overshoot and its answer is kept", r.returncode == 0 and r.stdout == "ok\n", r)

    queue(say(["true"], 600), say(["true"], 600))
    r = run("--limit-tokens", "1000", "--json", "work")
    last = json.loads(r.stdout.splitlines()[-1])
    check("--json ends with an error event and the same status",
          r.returncode == 3 and last["type"] == "error" and "1,200 of 1,000" in last["message"], r)

    queue(say("x" * 400, None), say("never"))
    r = run("--limit-tokens", "50", "--serve", stdin='{"prompt":"a"}\n{"prompt":"b"}\n')
    check("unreported usage is estimated, and --serve stops too",
          r.returncode == 3 and len(Mock.requests) == 1 and "used about " in r.stdout, r)

    queue(say(["m.agent --shared child || echo child-failed"], 100),
          [{"choices": [{"delta": {"content": "x" * 4000}}]}, "cut"], say(["true"], 100))
    r = run("--limit-tokens", "1000", "-p", "work")
    check("a reply cut off midway still counts", r.returncode == 3 and "used about " in r.stderr and len(Mock.requests) == 2, (r, len(Mock.requests)))

    # The mock's requests are far more than 1,000 tokens, so one estimate ends these.
    children = "for i in 1 2 3; do m.agent --shared child $i || true; done"
    for how, events in {
        "that ends empty": ["cut"],
        "with only an error event": [{"error": {"message": "overloaded"}}],
        "that gets no answer at all": ["silent"],
    }.items():
        left = queue(say([children], 100), events, say("never"), say("never"), say("never"))
        r = run("--limit-tokens", "1000", "-p", "work")
        check(f"a request {how} counts its input", r.returncode == 3 and "used about " in r.stderr and len(left) == 3, (r, left))

    left = queue(say([children], 100), [401], [401], [401], say("done", 100))
    r = run("--limit-tokens", "1000", "-p", "work")
    check("a refused request doesn't count", r.returncode == 0 and not left, (r, left))

    hung = threading.Event()

    def hang(body):
        if prompt(body) == "nested":
            hung.wait(20)
            return ["silent"]
        return say([f'timeout -s INT 2 "$__sairen_exe" --base-url {url} --model mock -p nested || true'], 100)

    queue()
    Mock.respond = hang
    r = run("--limit-tokens", "1000", "-p", "root")
    hung.set()
    check("a request interrupted before its answer counts", r.returncode == 3 and "used about " in r.stderr and len(Mock.requests) == 2, (r, len(Mock.requests)))

    for how, limit, counts, said in (
        ("all zeros", "1000", {"prompt_tokens": 0, "completion_tokens": 0, "total_tokens": 0}, "used about "),
        ("a zero total beside its parts", "600", {"prompt_tokens": 590, "completion_tokens": 10, "total_tokens": 0}, "used 600 of 600"),
        ("a total below its parts", "600", {"prompt_tokens": 590, "completion_tokens": 10, "total_tokens": 5}, "used 600 of 600"),
        ("only a total", "600", {"total_tokens": 600}, "used 600 of 600"),
        ("only cached input", "600", {"prompt_tokens": 0, "completion_tokens": 10, "prompt_tokens_details": {"cached_tokens": 590}}, "used 600 of 600"),
    ):
        left = queue(say(["true"], usage=counts), say("never"))
        r = run("--limit-tokens", limit, "-p", "work")
        check(f"usage with {how} counts", r.returncode == 3 and said in r.stderr and len(left) == 1, (r, left))

    for bad in (["--limit-tokens", "0"], ["--limit-tokens", "lots"], ["--limit-cost", "-1"], ["--limit-cost"]):
        check(f"rejects {' '.join(bad)}", run("-p", "x", *bad).returncode == 2)

    # --- subagents ------------------------------------------------------------
    gate = threading.Barrier(8)

    def parallel(body):
        if prompt(body).startswith("child"):
            if len(body["messages"]) == 2:
                gate.wait(20)  # all eight are in flight at once
                return say(["true"], 100)
            return say("child done", 100)
        if len(body["messages"]) == 2:
            return say(["m.parallel <<'JOBS'\n" + "\n---\n".join(f"m.agent --shared child {i}" for i in range(8)) + "\nJOBS\necho after > after"], 100)
        return say(["true"], 100)

    queue()
    Mock.respond = parallel
    r = run("--limit-tokens", "1750", "-p", "root")
    check("eight parallel subagents share one total without losing any",
          r.returncode == 3 and len(Mock.requests) == 18 and "1,800 of 1,750 tokens" in r.stderr and (work / "after").exists(),
          (r, len(Mock.requests)))

    gate = threading.Barrier(8)
    queue()
    Mock.respond = parallel
    r = run("--limit-tokens", "200", "-p", "root")
    check("subagents stop at the shared limit, past it only by what was in flight",
          r.returncode == 3 and len(Mock.requests) == 9 and "900 of 200 tokens" in r.stderr, (r, len(Mock.requests)))

    script = f"""rc=0; "$__sairen_exe" --base-url {url} --model mock --limit-tokens 9m -p nested >out 2>err || rc=$?
echo "$rc" > rc; m.agent --shared child 2>>err || echo "$?" >> rc"""
    queue(say([script], 100), say(["true"], 950), say("never"), say("never"))
    r = run("--limit-tokens", "1000", "-p", "root")
    check("a nested run can't raise the limit, and its script carries on",
          r.returncode == 3 and len(Mock.requests) == 2 and (work / "rc").read_text() == "3\n3\n"
          and "1,050 of 1,000" in (work / "err").read_text() and "No more model requests" in (work / "err").read_text(), (r, (work / "err").read_text()))

    script = f"""rc=0; "$__sairen_exe" --base-url {url} --model mock --limit-tokens 150 -p nested || rc=$?; echo "$rc" > rc"""
    queue(say([script], 100), say(["true"], 200), say("parent done", 100))
    r = run("--limit-tokens", "1000", "-p", "root")
    check("a nested run can have a smaller limit of its own", r.returncode == 0 and (work / "rc").read_text() == "3\n", r)

    # Isolated and background subagents run elsewhere but count here.
    for args in (["init", "-q"], ["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "x", "--allow-empty"]):
        subprocess.run(["git", *args], cwd=work, env=env, check=True)
    modes = ["--worktree"]
    if shutil.which("bwrap") and "--overlay-src" in subprocess.check_output(["bwrap", "--help"], text=True):
        modes.append("--vfs")
    if shutil.which("tmux"):
        modes.append("--shared --async bg")
    for mode in modes:
        wait = "\nm.inbox wait 20" if "--async" in mode else ""
        queue(say([f"m.agent {mode} child{wait}"], 100), say("child", 950), say("never"))
        r = run("--limit-tokens", "1000", "-p", "root")
        check(f"m.agent {mode} counts toward the run", r.returncode == 3 and "1,050 of 1,000" in r.stderr, r)

    if "--vfs" in modes:
        def tries(body):
            text = prompt(body)
            if text.startswith("fix"):
                return say(["echo new > value"], 100) if len(body["messages"]) == 2 else say("done", 100)
            return say(["m.agent --attempts 2 --verify 'grep -q new value' fix"], 100)

        queue()
        Mock.respond = tries
        r = run("--limit-tokens", "500", "-p", "root")
        check("every attempt counts toward the run", r.returncode == 3 and len(Mock.requests) == 5 and "500 of 500" in r.stderr, (r, len(Mock.requests)))
        for line in subprocess.run([Path(SAIREN).with_name("sairen-vfs"), "list"], cwd=work, env=env, text=True, capture_output=True).stdout.splitlines():
            if f'root="{tmp}/' in line:
                subprocess.run([Path(SAIREN).with_name("sairen-vfs"), "destroy", line.split()[0]], cwd=work, env=env, check=True, capture_output=True)

        script = f"""base=$(m.vfs create); fork=$(m.vfs fork "$base")
m.vfs run "$fork" {SAIREN} --base-url {url} --model mock -p nested
m.vfs destroy "$fork"; m.vfs destroy "$base\""""
        queue(say([script], 100), say("nested", 950), say("never"))
        r = run("--limit-tokens", "1000", "-p", "root")
        check("a run in a fork counts too", r.returncode == 3 and "1,050 of 1,000" in r.stderr, r)

    if shutil.which("tmux"):
        nested = f"{SAIREN} --base-url {url} --model mock -p nested"
        for how, script in {
            "m.term start": f"m.term start t1 '{nested}'\nm.term wait t1",
            "m.term send": f"m.term start t2\nm.term wait t2\nm.term send t2 '{nested}'\nm.term wait t2",
            "a finished job's terminal": f"m.term job t3 true\nm.inbox wait 20\nm.term wait t3\nm.term send t3 '{nested}'\nm.term wait t3",
        }.items():
            queue(say([script], 100), say(["true"], 950), say("never"), say("never"))
            r = run("--limit-tokens", "1000", "-p", "root")
            check(f"sairen started through {how} counts toward the run",
                  r.returncode == 3 and len(Mock.requests) == 2 and "1,050 of 1,000" in r.stderr, (r, len(Mock.requests)))
        queue(say(["m.term start old\nm.term wait old"], 100), say("done", 100))
        run("-p", "root")
        script = f"m.term send old '{nested}'\nm.term wait old"
        queue(say([script], 100), say(["true"], 950), say("never"), say("never"))
        r = run("--limit-tokens", "1000", "-p", "root")
        check("so does one sent to a terminal older than the limit", r.returncode == 3 and len(Mock.requests) == 2, (r, len(Mock.requests)))
        left = queue(say([script], 100), say("nested", 5000), say("done", 100))
        r = run("-p", "root")
        check("a terminal sheds an ended limit once a run has none", r.returncode == 0 and not left, (r, left))

    (tmp / "config/sairen").mkdir(parents=True, exist_ok=True)
    store = tmp / "config/sairen/auth.json"
    store.write_text(json.dumps({"providers": {"chatgpt": {"type": "oauth", "access": "mock", "account_id": "mock", "base_url": url}}}))
    store.chmod(0o600)
    for model, mode, expected in (
        ("gpt-6.3-astra", None, "default"),
        ("gpt-6-astra", "standard", "default"),
        ("gpt-6.3-astra", "none", None),
        ("gpt-6.3-astra", "ultrafast", "ultrafast"),
        ("gpt-6", None, None),
    ):
        queue([{"type": "response.output_text.delta", "delta": "OK"},
               {"type": "response.completed", "response": {"service_tier": "ultrafast"}}])
        args = ["--mode", mode] if mode else []
        r = run(*args, "-p", "go", select=["--provider", "chatgpt", "--model", model])
        check(f"ChatGPT {model} mode {mode!r} requests {expected!r} and warns on a tier mismatch",
              r.returncode == 0 and [b.get("service_tier") for b in Mock.requests] == [expected]
              and ("provider reported ultrafast" in r.stderr) == (expected == "default"), r)

    # A search that Codex bills for without searching.
    queue(say(["m.web_search --provider codex zig || true"], 100),
          [{"type": "response.completed", "response": {"usage": {"input_tokens": 900, "output_tokens": 50, "total_tokens": 950}}}], say("never"))
    r = run("--limit-tokens", "1000", "-p", "root")
    check("a web search that fails after its reply counts", r.returncode == 3 and "1,050 of 1,000" in r.stderr, r)
    store.unlink()

    # --- cost -----------------------------------------------------------------
    queue(say("never"))
    r = run("--limit-cost", "1", "-p", "x")
    check("an unknown price is refused before any request",
          r.returncode == 1 and not Mock.requests and "custom/mock" in r.stderr and "--limit-tokens N" in r.stderr, r)
    r = run("--limit-cost", "1", "-p", "x", select=router[:-1] + ["bare"])
    check("a listed model without a price is refused too", r.returncode == 1 and not Mock.requests, r)

    queue(say(["m.agent --shared child"], 100, cost=0.004), say("child", 100, cost=0.0075), say("never"))
    r = run("--limit-cost", "0.01", "-p", "root", select=router)
    check("reported costs add up across subagents",
          r.returncode == 3 and "cost limit reached" in r.stderr and "and $0.0115 of $0.0100" in r.stderr, r)
    check("subagents on the same model reuse its price", len(Mock.gets) == 1, Mock.gets)

    queue(say(["true"], 1010), say("never"))  # 1000 in, 10 out: $0.0011 at the listed price
    r = run("--limit-cost", "$0.001", "-p", "root", select=router)
    check("without a reported cost, listed prices are used and said to be approximate",
          r.returncode == 3 and "about $0.0011 of $0.0010" in r.stderr, r)

    queue(say(["true"], 1010, cost=0), say("never"))
    r = run("--limit-cost", "0.001", "-p", "root", select=router)
    check("a zero charge for a priced model uses the listed price", r.returncode == 3 and "about $0.0011" in r.stderr, r)

    # Go charges nothing inside its allowance, so a limit held to `cost`
    # would never stop a run. Its list cost is the exact figure, and
    # the catalog's per-million prices stand in where a reply has none.
    queue(say(["true"], 100, cost=0, opencode={"billing_source": "go", "list_cost": 0.0011}), say("never"))
    r = run("--limit-cost", "0.001", "-p", "root", select=go)
    check("a Go run is held to its list cost, not its zero charge",
          r.returncode == 3 and "and $0.0011 of $0.0010" in r.stderr, r)
    queue(say(["true"], 1010), say("never"))
    r = run("--limit-cost", "0.001", "-p", "root", select=go)
    check("Go catalog prices stand in where a reply reports none",
          r.returncode == 3 and "about $0.0011 of $0.0010" in r.stderr, r)

    # --- the saved setting ------------------------------------------------------
    def settings(*args):
        return subprocess.run([SAIREN, "settings", *args], env=env, text=True, capture_output=True)

    check("limits default to none", settings("get", "limit-tokens").stdout == settings("get", "limit-cost").stdout == "none\n")
    check("the setting is checked", settings("set", "limit-tokens", "many").returncode == 2)
    settings("set", "limit-tokens", "1k")
    queue(say(["true"], 1000), say("never"))
    check("a saved limit applies", run("-p", "x").returncode == 3 and len(Mock.requests) == 1)
    queue(say(["true"], 1000), say("done", 10))
    check("a flag wins over it", run("--limit-tokens", "none", "-p", "x").returncode == 0)

    # --- goals --------------------------------------------------------------------
    class Client:
        def __init__(self, *args, model="mock"):
            self.p = subprocess.Popen([SAIREN, "acp", "--base-url", url, "--model", model, *args], cwd=work, env=env, text=True,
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
                update = m.get("params", {}).get("update", {})
                if update.get("sessionUpdate") == "agent_message_chunk":
                    said += update["content"]["text"]
            raise AssertionError("srn acp ended")

        def prompt(self, text, *blocks):
            m, said = self.call("session/prompt", sessionId=self.session, prompt=[{"type": "text", "text": text}, *blocks])
            return said + json.dumps(m)

    settings("unset", "limit-tokens")
    c = Client("--limit-tokens", "1000")
    queue(say("hello", 5000), say(["true"], 600), say(["true"], 600), say("never"))
    check("ordinary turns aren't limited", "hello" in c.prompt("hi"))
    said = c.prompt("/goal ship it")
    check("a goal pauses at its limit and says how to go on",
          len(Mock.requests) == 3 and "1,200 of 1,000 tokens" in said and "/goal resume allows as much again" in said, said)
    said = c.prompt("/goal")
    check("the paused goal is kept, with what it used", "paused: ship it" in said and "Used 1,200 of 1,000 tokens" in said, said)
    queue(say("Shipped.\nGOAL: DONE", 100))
    said = c.prompt("/goal resume")
    check("resuming it grants more and finishes", "Goal done" in said and "ship it" in json.dumps(Mock.requests[0]), said)
    c.p.stdin.close()
    c.p.wait(10)

    c = Client("--limit-tokens", "1000")
    queue(say(["true"], 600), say("I need a key.\nGOAL: BLOCKED", 600))
    said = c.prompt("/goal ship it")
    check("a goal can go over and block without being refused", len(Mock.requests) == 2 and "limit reached" not in said, said)
    queue(say("Shipped.\nGOAL: DONE", 100))
    said = c.prompt("/goal resume")
    check("then a single resume is enough", "Goal done" in said and "limit reached" not in said, said)
    c.p.stdin.close()
    c.p.wait(10)

    # 400 kB of base64 isn't 100,000 tokens. "bare" has no window to compact for.
    png = b"\x89PNG\r\n\x1a\n\0\0\0\rIHDR" + struct.pack(">II", 800, 600) + os.urandom(300_000)
    picture = {"type": "image", "mimeType": "image/png", "data": base64.b64encode(png).decode()}
    c = Client("--limit-tokens", "80k", model="bare")
    queue(say(["true"], None), say("Seen.\nGOAL: DONE", None))
    said = c.prompt("/goal describe this ", picture)
    check("an image isn't estimated by the length of its base64",
          len(json.dumps(Mock.requests[0])) > 400_000 and len(Mock.requests) == 2 and "limit reached" not in said, (said, len(Mock.requests)))
    c.p.stdin.close()
    c.p.wait(10)

    # The mock's window is 1,000 tokens, so a long history compacts midway.
    c = Client("--limit-tokens", "3000")
    served = []

    def compacting(body):
        summary = "tools" in body and "summar" in json.dumps(body["messages"][-1]).lower()
        served.append((900 if summary else 700, summary))
        return say("What happened so far.", 900) if summary else say(["seq 3000"], 700)

    queue()
    Mock.respond = compacting
    said = c.prompt("/goal ship it")
    total = sum(n for n, _ in served)
    check("compaction requests count toward the goal",
          any(summary for _, summary in served) and total - served[-1][0] < 3000 <= total and f"used {total:,} of 3,000" in said, (served, said))
    c.p.stdin.close()
    c.p.wait(10)

    # The terminal has its own goal loop.
    subprocess.run([SAIREN, "settings", "trust", "add"], cwd=work, env=env, check=True, capture_output=True)

    def terminal():
        global screen
        screen = ""
        pid, fd = pty.fork()
        if pid == 0:
            os.chdir(work)
            os.execve(SAIREN, [SAIREN, *custom, "--limit-tokens", "1000"], env)
        fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 200, 0, 0))
        time.sleep(1)
        return pid, fd

    def finish():
        try:
            while os.read(fd, 65536):
                pass
        except OSError:
            pass
        os.waitpid(pid, 0)

    def expect(wanted, seconds=20):
        """Plain text, without the styling or the wrapping."""
        global screen
        end = time.time() + seconds
        while time.time() < end:
            if select.select([fd], [], [], 0.1)[0]:
                screen += os.read(fd, 65536).decode(errors="replace")
            if wanted in " ".join(re.sub(r"\x1b\[[0-9;?<>=]*[ -/]*[@-~]|\x1b\][^\x07\x1b]*(\x07|\x1b\\\\)", "", screen).split()):
                return True
        return False

    pid, fd = terminal()
    queue(say(["true"], 600), say(["true"], 600), say("never"))
    os.write(fd, b"/goal ship it\r")
    ok = expect("1,200 of 1,000 tokens") and expect("Goal paused")
    check("a goal pauses in the terminal too", ok and len(Mock.requests) == 2, (screen[-3000:], len(Mock.requests)))
    held = ledgers() - before
    os.write(fd, b"/reload\r")
    end = time.time() + 20
    while time.time() < end and ledgers() & held:
        expect("\0", 0.2)
    check("/reload doesn't leave the old total", len(held) == 1 and not ledgers() & held, held)
    os.write(fd, b"/exit\r")
    finish()

    # --- totals of processes that were killed ---------------------------------------
    pid, fd = terminal()
    queue(say("Which one?\nGOAL: BLOCKED", 100))
    os.write(fd, b"/goal ship it\r")
    expect("blocked")
    held = ledgers() - before
    time.sleep(0.5)
    os.kill(pid, signal.SIGTERM)
    finish()
    hung = threading.Event()

    def stuck(body):
        hung.set()
        time.sleep(1)
        return ["silent"]

    queue()
    Mock.respond = stuck
    p = subprocess.Popen([SAIREN, *custom, "--limit-tokens", "1000", "-p", "x"], cwd=work, env=env, stdin=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    hung.wait(20)
    held |= ledgers() - before
    p.kill()
    p.wait()
    queue(say("done", 10))
    r = run("--limit-tokens", "1000", "-p", "x")
    check("the next run with a limit clears what killed ones left", len(held) == 2 and r.returncode == 0 and not ledgers() - before, (held, ledgers() - before))

    if "--shared --async bg" in modes:
        held = threading.Event()
        asked = threading.Event()

        def outlive(body):
            text = prompt(body)
            if text == "x":
                return say("other run", 10)
            if text == "grandchild":
                return say("fine", 950)
            if text == "root":
                return say(["m.agent --shared --async late child"], 100) if len(body["messages"]) == 2 else say("root done", 100)
            if len(body["messages"]) == 2:
                asked.set()
                held.wait(20)
                return say(["m.agent --shared grandchild > late"], 100)
            return say("never", 100)

        queue()
        Mock.respond = outlive
        r = run("--limit-tokens", "1000", "-p", "root")
        asked.wait(20)
        kept = ledgers() - before
        run("--limit-tokens", "1000", "-p", "x")
        still = ledgers() - before
        held.set()
        end = time.time() + 20
        while time.time() < end and ledgers() - before:
            time.sleep(0.1)
        texts = [prompt(b) for b in Mock.requests]
        check("a total still in use is kept, and holds a job that outlives its run",
              r.returncode == 0 and len(kept) == 1 and still == kept and (work / "late").read_text() == "fine\n"
              and texts.count("child") == 1 and texts.count("grandchild") == 1, (r, kept, still, texts))

    time.sleep(0.2)
    check("no totals are left behind", ledgers() <= before, ledgers() - before)
    print(f"{passed} checks passed")
finally:
    subprocess.run(["tmux", "-L", "sairen", "kill-server"], env=env, stderr=subprocess.DEVNULL)
    server.shutdown()
    shutil.rmtree(tmp, ignore_errors=True)
