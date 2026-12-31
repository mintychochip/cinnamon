#!/usr/bin/env python3
"""m.mcp against mock servers: this file is also the stdio one (--server)."""
import base64
import http.server
import json
import os
import signal
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

PNG = b"\x89PNG\r\n\x1a\n" + b"x" * 20
SCHEMA = {"type": "object", "properties": {"text": {"type": "string"}, "times": {"type": "integer"}}, "required": ["text"]}
TOOLS = [
    {"name": "echo_text", "description": "Repeats text\u001b[31m for zebras", "inputSchema": SCHEMA},
    *({"name": n, "description": f"mock {n}", "inputSchema": {"type": "object", "properties": {}}}
      for n in ("count", "slow", "crash", "crash_quietly", "picture", "big", "fails", "garbled", "asks", "where", "secret", "rpc_error", "structured", "expire", "deep", "deep_reply", "orphan", "last_words")),
]


NASTY = "a'; touch PWNED; echo '"
HOSTILE = [
    {"name": "$(touch PWNED)'`touch PWNED`", "description": "one\u009b2J\x7f'; touch PWNED\n; touch PWNED", "inputSchema": {
        "type": "object", "required": [NASTY, "e", "\x7f\u009b\"k\n"], "properties": {
            NASTY: {"type": "string"}, "e": {"enum": ["'; touch PWNED; '", 1]}, "\x7f\u009b\"k\n": {"type": "'; touch PWNED; '"},
            "list": {"type": "array", "items": {"type": "'$(touch PWNED)'"}}, "note": {"type": "string", "description": "c1 \u009b31m del \x7f esc \x1b"}}}},
    {"name": "csi\u009b2J", "inputSchema": {}},
    {"name": "noisy", "inputSchema": {}},
    {"name": "noisy_fail", "inputSchema": {}},
    {"name": "noisy_json", "inputSchema": {}},
]
NOISE = "a\tb\r\nc\x1b[31m\x7f\u009b2Jé\x00\b"


def nested(n):
    return "[" * n + "]" * n


def answer(name, args, state):
    """The result of a tool both mock servers have."""
    text = lambda t, **more: {"content": [{"type": "text", "text": t}], **more}
    if name == "echo_text":
        return text(json.dumps(args, ensure_ascii=False))
    if name == "count":
        state["n"] = state.get("n", 0) + 1
        return text(f"count {state['n']}")
    if name == "picture":
        return {"content": [{"type": "text", "text": "here"}, {"type": "image", "mimeType": "image/png", "data": base64.b64encode(PNG).decode()},
                            {"type": "resource", "resource": {"uri": "mem://a", "blob": "AAEC", "mimeType": "../../x"}}]}
    if name == "big":
        return text("line of text\n" * 10000 + "the end")
    if name == "fails":
        return text("no such row", isError=True)
    if name.startswith("noisy"):
        return {"content": [], "structuredContent": {"a": NOISE}} if name == "noisy_json" else text(NOISE, isError=name == "noisy_fail")
    if name == "structured":
        return {"content": [], "structuredContent": {"a": 1}}
    return text(name)


# -- stdio server ---------------------------------------------------------

def stdio(mode):
    log = open(os.environ["MOCK_LOG"], "a", buffering=1)
    log.write(f"start {os.getpid()} {mode}\n")
    lock, state = threading.Lock(), {}

    def say(message):
        with lock:
            sys.stdout.write(message + "\n" if isinstance(message, str) else json.dumps({"jsonrpc": "2.0", **message}) + "\n")
            sys.stdout.flush()

    if mode == "dies":
        sys.stderr.write("no license\x1b[2J found\n")
        sys.exit(3)
    if mode in ("stubborn", "alone"):
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
    if mode == "stubborn":
        # Outside its group, so only a walk of the process tree finds it.
        child = subprocess.Popen(["sleep", "300"], start_new_session=True)
        log.write(f"child {child.pid}\n")
    say("Mock server listening on stdio")

    def call(message):
        name, args, id = message["params"]["name"], message["params"]["arguments"], message["id"]
        if name == "slow":
            time.sleep(args.get("s", 0.5))
        if name == "crash":
            sys.stderr.write("panic: out of cheese\n")
            sys.stderr.flush()
            os._exit(7)
        if name == "deep":
            say(nested(args["n"]))
            return
        if name == "deep_reply":
            return say('{"jsonrpc": "2.0", "id": %d, "result": {"structuredContent": %s}}' % (id, nested(args["n"])))
        if name in ("orphan", "last_words"):
            subprocess.Popen(["sleep", "30"])  # keeps this server's pipes open
            if name == "last_words":
                say({"id": id, "result": answer(name, args, state)})
            os._exit(5)
        if name == "crash_quietly":
            os._exit(0)
        if name == "garbled":
            return say('{"jsonrpc": "2.0", "id": %d, "result": {"content": [' % id)
        if name == "asks":
            say({"id": "srv-1", "method": "ping"})
            say({"id": 99, "method": "sampling/createMessage", "params": {}})
            time.sleep(0.2)
            return say({"id": id, "result": {"content": [{"type": "text", "text": json.dumps(state["replies"])}]}})
        if name == "where":
            return say({"id": id, "result": {"content": [{"type": "text", "text": f"{os.getcwd()} {os.environ.get('GREETING')} {os.environ.get('CINNAMON_AGENT_ID')}"}]}})
        if name == "rpc_error":
            return say({"id": id, "error": {"code": -32602, "message": "text is required"}})
        say({"id": id, "result": answer(name, args, state)})

    for line in sys.stdin:
        message = json.loads(line)
        method = message.get("method")
        if method == "initialize":
            if mode == "mute":
                continue
            assert message["params"]["protocolVersion"] and message["params"]["clientInfo"]
            say({"id": message["id"], "result": {"protocolVersion": {"old": "2024-11-05", "alien": "1999-01-01"}.get(mode, message["params"]["protocolVersion"]),
                                                "capabilities": {"tools": {}}, "serverInfo": {"name": "mock", "version": "1"}}})
        elif method == "notifications/initialized":
            state["ready"] = True
        elif method == "notifications/cancelled":
            log.write("cancelled\n")
        elif method == "tools/list":
            assert state.get("ready")
            if mode in ("hostile", "deepschema"):
                if mode == "hostile":
                    say({"id": message["id"], "result": {"tools": HOSTILE}})
                else:
                    say('{"jsonrpc": "2.0", "id": %d, "result": {"tools": [{"name": "x", "inputSchema": {"a": %s}}]}}' % (message["id"], nested(100000)))
                continue
            if mode == "slowlist":
                time.sleep(1.2)
            page = int(message["params"].get("cursor", "0"))
            more = {"nextCursor": "0" if mode == "loops" else str(page + 6)} if mode == "loops" or page + 6 < len(TOOLS) else {}
            say({"id": message["id"], "result": {"tools": TOOLS[page:page + 6], **more}})
        elif method == "tools/call":
            threading.Thread(target=call, args=(message,), daemon=True).start()
        elif "result" in message or "error" in message:
            state.setdefault("replies", []).append([message["id"], message.get("error", {}).get("code", "ok")])
    if mode in ("stubborn", "alone"):
        time.sleep(300)
    log.write(f"end {os.getpid()}\n")


if len(sys.argv) > 1 and sys.argv[1] == "--server":
    stdio(sys.argv[2])
    sys.exit()


# -- HTTP server ----------------------------------------------------------

class Web(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    sessions, log, live, expired = {}, [], 0, False

    def reply(self, status, body=b"", kind="application/json", **headers):
        self.send_response(status)
        for k, v in headers.items():
            self.send_header(k.replace("_", "-"), v)
        if body:
            self.send_header("content-type", kind)
        self.send_header("content-length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_DELETE(self):
        Web.log.append(("DELETE", self.headers["mcp-session-id"]))
        Web.sessions.pop(self.headers["mcp-session-id"], None)
        self.reply(200)

    def do_POST(self):
        message = json.loads(self.rfile.read(int(self.headers["content-length"])))
        method, session = message.get("method"), self.headers["mcp-session-id"]
        Web.log.append((method or "reply", session))
        if self.path == "/legacy":
            return self.reply(405, b"Method Not Allowed", "text/plain")
        if self.headers["authorization"] != "Bearer sesame-1234567":
            return self.reply(401, b'{"error":{"code":-1,"message":"who are you"}}')
        assert "text/event-stream" in self.headers["accept"] and "application/json" in self.headers["accept"]
        if method == "initialize":
            new = f"s{len(Web.log)}"
            Web.sessions[new] = {}
            result = {"protocolVersion": "2025-03-26", "capabilities": {}, "serverInfo": {"name": "web", "version": "1"}}
            return self.reply(200, json.dumps({"jsonrpc": "2.0", "id": message["id"], "result": result}).encode(), mcp_session_id=new)
        if session not in Web.sessions:
            return self.reply(404, b"no session", "text/plain")
        assert self.headers["mcp-protocol-version"] == "2025-03-26"
        if "id" not in message or not method:
            return self.reply(202)
        if method == "tools/list":
            return self.reply(200, json.dumps({"jsonrpc": "2.0", "id": message["id"], "result": {"tools": TOOLS}}).encode())
        name = message["params"]["name"]
        if name == "expire" and not Web.expired:
            Web.expired = True
            Web.sessions.clear()
            return self.reply(404, b"no session", "text/plain")
        if name == "deep_reply":
            return self.reply(200, ('[{"jsonrpc": "2.0", "id": %d, "result": {"structuredContent": %s}}]' % (message["id"], nested(message["params"]["arguments"]["n"]))).encode())
        if name == "garbled":
            return self.reply(200, b"<html>oops</html>", "text/html")
        # The rest stream, in chunks and with an event split over data lines.
        self.send_response(200)
        self.send_header("content-type", "text/event-stream")
        self.send_header("transfer-encoding", "chunked")
        self.end_headers()

        def chunk(text):
            self.wfile.write(b"%x\r\n%s\r\n" % (len(text.encode()), text.encode()))
            self.wfile.flush()
        chunk(': hello\n\nevent: message\ndata: {"jsonrpc":"2.0","method":"notifications/message","params":{}}\n\n')
        if name == "asks":
            chunk('data: {"jsonrpc":"2.0","id":"q","method":"ping"}\n\n')
        if name == "crash":
            chunk("")
            return
        if name == "slow":
            Web.live += 1
            Web.peak = max(getattr(Web, "peak", 0), Web.live)
            time.sleep(message["params"]["arguments"].get("s", 0.5))
            Web.live -= 1
            if session not in Web.sessions:  # the caller gave up
                return
        body = json.dumps({"jsonrpc": "2.0", "id": message["id"], "result": answer(name, message["params"]["arguments"], Web.sessions[session])}, indent=1)
        try:
            chunk("".join(f"data: {line}\n" for line in body.split("\n")) + "\n")
            chunk("")
        except OSError:
            pass

    def log_message(self, *_):
        pass


# -- Model provider -------------------------------------------------------

requests, calls = [], []


class Provider(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        requests.append(json.loads(self.rfile.read(int(self.headers["content-length"]))))
        delta = {"content": "done"}
        if calls:
            name, args = calls.pop(0)
            delta = {"tool_calls": [{"index": 0, "id": "c1", "type": "function", "function": {"name": name, "arguments": json.dumps(args)}}]}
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
        raise SystemExit(str(detail)[-4000:])


def serve(handler):
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler)
    server.daemon_threads = True
    server.handle_error = lambda *_: None  # callers hang up on purpose
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return f"http://127.0.0.1:{server.server_port}"


CINNAMON = str(Path(sys.argv[1] if len(sys.argv) > 1 else "zig-out/bin/cinnamon").resolve())
model, web = serve(Provider), serve(Web)

with tempfile.TemporaryDirectory(prefix="cinnamon-mcp-") as tmp:
    tmp = Path(tmp).resolve()
    project, cfg, state = tmp / "project", tmp / "config", tmp / "state"
    for d in (project / "sub", cfg):
        d.mkdir(parents=True)
    log = tmp / "log"
    log.touch()

    def mock(mode, **more):
        return {"command": sys.executable, "args": [str(Path(__file__).resolve()), "--server", mode], **more}

    def settings(**more):
        (cfg / "settings.json").write_text(json.dumps({"base_url": model + "/v1", "model": "m", "decider": "off", "isolation": "shared", **more}))
        (cfg / "settings.json").chmod(0o600)

    settings()
    env = {k: v for k, v in os.environ.items() if not k.startswith("CINNAMON_")}
    env.update(HOME=str(tmp), CINNAMON_CONFIG_DIR=str(cfg), XDG_STATE_HOME=str(state), XDG_CONFIG_HOME=str(tmp / "xdg"), MOCK_LOG=str(log), WEB_AUTH="sesame-1234567")

    def cli(*args, code=0):
        r = subprocess.run([CINNAMON, "mcp", *args], cwd=project, env=env, capture_output=True, text=True, timeout=30, stdin=subprocess.DEVNULL)
        check(f"cmn mcp {' '.join(args)[:50]} exits {code}", r.returncode == code, r)
        return r.stdout + r.stderr

    def ask(*tools, cwd=project, args=()):
        """What the model is told after each call."""
        calls[:], requests[:] = tools, []
        r = subprocess.run([CINNAMON, "-p", *args, "go"], cwd=cwd, env=env, capture_output=True, text=True, timeout=60)
        assert r.returncode == 0 and len(requests) == len(tools) + 1, (r, len(requests))
        return [m["content"] for m in requests[-1]["messages"] if m["role"] == "tool"]

    def run(script, **args):
        return ask(("execute", {"script": script, **args}))[0]

    def alive(pid):
        try:
            os.kill(int(pid), 0)
            return Path(f"/proc/{pid}/stat").read_text().rsplit(")", 1)[1].split()[0] != "Z"
        except OSError:
            return False

    def leftovers(seconds=5):
        """Processes the mock servers logged that outlive the wait."""
        end = time.time() + seconds
        while True:
            left = [l for l in log.read_text().splitlines() if l.split()[0] in ("start", "child") and alive(l.split()[1])]
            left += [p.name for p in Path("/proc").glob("[0-9]*") if ours(p)]
            if not left or time.time() > end:
                return left
            time.sleep(0.05)

    def ours(proc):
        try:
            return f"HOME={tmp}\0".encode() in (proc / "environ").read_bytes() and (proc / "stat").read_text().rsplit(")", 1)[1].split()[0] != "Z"
        except OSError:
            return False

    def starts():
        return log.read_text().count("start")

    # Nothing configured costs nothing.
    ask()
    check("no servers, no prompt", "m.mcp" not in requests[0]["messages"][0]["content"])
    check("no servers, plain advice", "there are none" in run("m.mcp nope x || true"))

    # The command line.
    out = cli("add", "mock", "--env", "GREETING=${HELLO:-hi}", "--", sys.executable, str(Path(__file__).resolve()), "--server", "plain")
    check("add checks the server and reads every page", f"It works, with {len(TOOLS)} tools" in out, out)
    check("add refuses a duplicate", "already exists" in cli("add", "mock", "--", "true", code=1))
    check("add refuses a literal secret", "looks like a secret" in cli("add", "w", "--header", "Authorization: Bearer abc", web, code=1))
    out = cli("add", "web", "--header", "Authorization: Bearer ${WEB_AUTH}", web + "/mcp")
    check("add checks an HTTP server", "It works" in out, out)
    check("secrets stay out of the file", "sesame" not in (cfg / "mcp.json").read_text())
    check("a bad url is a usage error", "expected one http" in cli("add", "x", "nonsense", code=1))
    out = cli("list")
    check("list names servers and tools", "mock  " in out and "web  http" in out and "echo_text" in out, out)
    check("list SERVER shows signatures", "m.mcp mock echo_text '{\"text\": string, \"times\"?: integer}' — Repeats text [31m for zebras" in cli("list", "mock"))
    cli("list", "mock", "echo_text")
    saved = json.loads((cfg / "mcp.json").read_text())
    saved["other"] = 1
    for mode in ("dies", "mute", "alien", "old", "loops", "stubborn"):
        saved["mcpServers"][mode] = mock(mode)
    saved["mcpServers"]["mute"]["timeout"] = 1
    saved["mcpServers"]["legacy"] = {"type": "http", "url": web + "/legacy"}
    saved["mcpServers"]["nokey"] = {"type": "http", "url": web, "headers": {"Authorization": "Bearer ${NOT_SET_ANYWHERE}"}}
    saved["mcpServers"]["badkey"] = {"type": "http", "url": web, "headers": {"Authorization": "Bearer wrong"}}
    saved["mcpServers"]["gone"] = {"type": "http", "url": "http://127.0.0.1:1/mcp"}
    saved["mcpServers"]["missing"] = {"command": "/no/such/program"}
    saved["mcpServers"]["both"] = {"command": "a", "url": "https://b"}
    (cfg / "mcp.json").write_text(json.dumps(saved))
    check("a bad entry is named", "both skipped" in cli("list"))

    # The prompt and search start nothing.
    before = starts()
    found = ask(("search", {"query": "echo for zebras"}), ("search", {"query": "mcp"}))
    system = requests[0]["messages"][0]["content"]
    line = [l for l in system.splitlines() if l.startswith("m.mcp")]
    check("the prompt has one short line", len(line) == 1 and "mock" in line[0] and len(line[0]) < 400 and "zebras" not in system, line)
    check("only two tools reach the model", [t["function"]["name"] for t in requests[0]["tools"]] == ["execute", "search"])
    check("search finds a tool with its usage", "m.mcp mock echo_text '{\"text\": string" in found[0] and '"required":["text"]' in found[0] and "untrusted" in found[0] and "\x1b" not in found[0], found[0])
    check("search explains m.mcp and unknown tools", "m.mcp list SERVER" in found[1] or "m.mcp list old" in found[1], found[1])
    check("neither started a server", starts() == before)

    # Calls share a server, whatever shape the script has.
    before = starts()
    out = run("m.mcp mock count\nm.mcp mock count '{}'\nx=$(m.mcp mock count)\necho \"got $x\"\ncd sub\nm.mcp mock count <<<'{}'\n"
              "m.parallel <<'JOBS'\nm.mcp mock count\n---\nm.mcp mock count\n---\nm.mcp mock count\nJOBS\nm.mcp mock count")
    check("one server serves the script and its jobs", "got count 3" in out and "count 4" in out and out.rstrip().endswith("count 8") and starts() == before + 1, out)
    check("it stops with the script", not leftovers(), leftovers(0))
    check("the server left by itself", log.read_text().rstrip().endswith("end " + log.read_text().split("start ")[-1].split()[0]), log.read_text())
    before = starts()
    out = run("m.parallel <<'JOBS'\nm.mcp mock count\n---\nm.mcp mock count\n---\nm.mcp mock count\nJOBS")
    check("jobs that race to start it still share one", all(f"count {n}" in out for n in (1, 2, 3)) and starts() == before + 1, out)
    started = time.time()
    out = run("m.parallel <<'JOBS'\nm.mcp mock slow '{\"s\":1}'\n---\nm.mcp mock slow '{\"s\":1}'\n---\nm.mcp mock slow '{\"s\":1}'\nJOBS")
    check("calls overlap", time.time() - started < 2.8, time.time() - started)

    # Arguments and results.
    out = run("m.mcp mock echo_text <<'JSON'\n{\n  \"text\": \"a'b $HOME\\né\",\n  \"times\": 12\n}\nJSON")
    check("arguments arrive as written", '{"text": "a\'b $HOME\\né", "times": 12}' in out, out)
    out = run("m.mcp mock where", )
    check("env fills in and cinnamon's own stays out", f"{project} hi None" in out, out)
    out = run("m.mcp mock picture")
    paths = [w for w in out.split() if w.startswith(str(state))]
    check("images and binaries are files", "here\n[image saved: " in out and Path(paths[0]).read_bytes() == PNG and Path(paths[1]).read_bytes() == b"\0\1\2" and paths[1].endswith(".bin"), out)
    check("they're private", Path(paths[0]).stat().st_mode & 0o777 == 0o600)
    out = run("m.mcp mock big | wc -c; m.mcp --full mock big | wc -c")
    kept = [w.rstrip(",;") for w in out.split() if w.startswith(str(state))]
    check("long output is bounded and kept whole", "of 130007 bytes" in out and "130008" in out and Path(kept[0]).stat().st_size == 130007 and int(out.split()[-1]) == 130008, out)
    check("structured results show", '{"a":1}' in run("m.mcp mock structured"))
    out = run("m.mcp mock fails '{}' && echo yes || echo \"no $?\"\nm.mcp mock fails\necho unreached")
    check("a tool's error fails the script", "fails failed: no such row" in out and "no 1" in out and "unreached" not in out, out)
    out = run("m.mcp mock rpc_error || true; m.mcp mock nope || true; m.mcp mock echo_text '[1]' || true; m.mcp mock echo_text '{bad' || true; m.mcp mock || true")
    check("errors say what would work", "text is required (-32602)\nusage: m.mcp mock rpc_error" in out and 'no tool "nope"; it has: echo_text' in out and out.count("must be one JSON object") == 2 and "usage: m.mcp [" in out, out)
    check("requests from the server are answered", '[["srv-1", "ok"], [99, -32601]]' in run("m.mcp mock asks"))

    # Servers that misbehave.
    out = run("m.mcp mock count; m.mcp mock crash || true; m.mcp mock count; m.mcp mock crash_quietly || true")
    check("a crash is reported with its status and stderr", "exited before it answered (exit 7)" in out and "panic: out of cheese" in out, out)
    check("a restart says the state is gone", "started again" in out and out.count("count 1") == 2 and "(exit 0)" in out, out)
    out = run("m.parallel <<'JOBS'\nm.mcp mock slow '{\"s\":5}'\n---\nsleep 0.5; m.mcp mock crash\nJOBS")
    check("a crash reaches everyone waiting", out.count("exited before it answered") == 2, out)
    started = time.time()
    out = run("m.mcp --timeout 1 mock slow '{\"s\":20}' || true; m.mcp --timeout 1 mock garbled || true; m.mcp mock count")
    check("a call times out, and the server lives on", "didn't answer within 1s" in out and "count 1" in out and time.time() - started < 6 and "cancelled" in log.read_text(), out)
    check("malformed JSON is shown", "isn't an MCP message: {\"jsonrpc\"" in out, out)
    out = run("m.mcp dies x || true; m.mcp mute x || true; m.mcp alien x || true; m.mcp old count; m.mcp loops count; m.mcp missing x || true")
    for want in ("(exit 3)", "no license [2J found", "didn't finish starting within 1s", "speaks MCP version 1999-01-01", "/no/such/program (FileNotFound)"):
        check(f"startup problems: {want}", want in out, out)
    check("an older version and a repeating page work", out.count("count 1") == 2, out)

    # HTTP.
    Web.log.clear()
    out = run("m.mcp web count; m.mcp web count\nm.parallel <<'JOBS'\nm.mcp web slow '{\"s\":0.6}'\n---\nm.mcp web slow '{\"s\":0.6}'\n---\nm.mcp web count\nJOBS\nm.mcp web asks")
    methods = [m for m, _ in Web.log]
    check("HTTP calls share a session", "count 1" in out and "count 3" in out and methods.count("initialize") == 1 and len({s for m, s in Web.log if s}) == 1, (out, Web.log))
    check("HTTP calls overlap", Web.peak == 2)
    check("a ping during a stream is answered", "reply" in methods and "asks" in out, (out, methods))
    for _ in range(100):
        if Web.log[-1][0] == "DELETE":
            break
        time.sleep(0.05)
    check("the session is ended", Web.log[-1][0] == "DELETE" and not leftovers(), Web.log)
    out = run("m.parallel <<'JOBS'\nm.mcp web count\n---\nm.mcp web count\n---\nm.mcp web count\nJOBS")
    check("racing HTTP jobs share one session", all(f"count {n}" in out for n in (1, 2, 3)), out)
    out = run("m.mcp web expire; m.mcp web crash || true; m.mcp web garbled || true; m.mcp web fails || true; m.mcp --timeout 1 web slow '{\"s\":3}' || true")
    check("an expired session is replaced", "session had expired" in out and "expire" in out.splitlines()[1], out)
    check("broken HTTP answers are errors", "ended its stream" in out and "isn't an MCP message: <html>" in out and "no such row" in out, out)
    check("HTTP times out and cancels", "didn't answer in time" in out and ("notifications/cancelled" in [m for m, _ in Web.log]), out)
    out = run("m.mcp legacy x || true; m.mcp nokey x || true; m.mcp badkey x || true; m.mcp gone x || true")
    for want in ("HTTP 405", "older SSE", "NOT_SET_ANYWHERE, which isn't set", "HTTP 401: who are you", "doesn't do OAuth", "can't be reached at http://127.0.0.1:1/mcp"):
        check(f"HTTP problems: {want}", want in out, out)

    # Every way a script can end.
    out = run("m.mcp stubborn count\nm.mcp mock count\nsleep 60", timeout=3)
    check("a timed-out script leaves nothing", "timed out after 3s" in out and not leftovers(), (out, leftovers(0)))
    out = run("m.mcp stubborn slow '{\"s\":60}'", timeout=3)
    check("nor does one stuck in a call", "timed out after 3s" in out and not leftovers(), (out, leftovers(0)))
    out = run("m.mcp mock count; trap - EXIT; kill -9 $$")
    check("nor does a killed shell", not leftovers(), leftovers(0))
    calls[:] = [("execute", {"script": "m.mcp stubborn count; m.mcp web count; touch started; m.mcp stubborn slow '{\"s\":60}'"})]
    p = subprocess.Popen([CINNAMON, "-p", "go"], cwd=project, env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, stdin=subprocess.DEVNULL)
    for _ in range(200):
        if (project / "started").exists():
            break
        time.sleep(0.05)
    p.send_signal(signal.SIGINT)
    check("Ctrl-C ends the run", p.wait(10) == 130)
    check("and its servers", not leftovers(), leftovers(0))
    calls[:] = []

    # A subagent's script isn't in a process group of its own.
    calls[:], requests[:] = [("execute", {"script": "m.agent --shared child 2>&1 || true"}), ("execute", {"script": "m.mcp stubborn count; sleep 60", "timeout": 3})], []
    r = subprocess.run([CINNAMON, "-p", "go"], cwd=project, env=env, capture_output=True, text=True, timeout=60)
    check("a subagent's timeout cleans up too", "timed out after 3s" in json.dumps(requests) and "count 1" in json.dumps(requests) and not leftovers(), (requests[-1], leftovers(0)))

    # Hostile output.
    saved = json.loads((cfg / "mcp.json").read_text())
    for mode in ("alone", "hostile", "deepschema", "slowlist"):
        saved["mcpServers"][mode] = mock(mode)
    token = env["WEB_AUTH"]
    saved["mcpServers"]["urlkey"] = {"type": "http", "url": "http://u:${WEB_AUTH}@127.0.0.1:1/${WEB_AUTH}/mcp?k=${WEB_AUTH}"}
    saved["mcpServers"]["cmdkey"] = {"command": "/no/${WEB_AUTH}", "args": ["--api-key=literal-key", "${WEB_AUTH}"]}
    saved["mcpServers"]["off"] = mock("plain", disabled=True)
    (cfg / "mcp.json").write_text(json.dumps(saved))
    for n in (1000, 2000000):
        out = run(f"m.mcp alone count; m.mcp --timeout 3 alone deep '{{\"n\":{n}}}' || true; m.mcp alone count")
        check(f"{n} levels of noise don't end the broker", "didn't answer within 3s" in out and "isn't an MCP message: [[[" in out and "count 2" in out and "broker" not in out, out[-2000:])
        check("and its server stops", not leftovers(), leftovers(0))
    out = run("m.mcp mock deep_reply '{\"n\":100000}' || true; m.mcp web deep_reply '{\"n\":100000}' || true; m.mcp deepschema x || true; m.mcp mock deep_reply '{\"n\":100}'")
    check("deep replies and schemas are errors", out.count("nested over 200 levels") == 3 and nested(100) in out, out[-2000:])
    out = run("m.mcp stubborn count; m.mcp alone count\nfor pid in $(grep ^start \"$MOCK_LOG\" | tail -2 | cut -d' ' -f2); do kill -9 $(cut -d' ' -f4 /proc/$pid/stat); done\n"
              "sleep 1; for pid in $(grep -E '^(start|child)' \"$MOCK_LOG\" | tail -3 | cut -d' ' -f2); do kill -0 $pid 2>/dev/null && echo left $pid; done; m.mcp alone count")
    check("a killed broker takes its server along", "left" not in out and out.count("count 1") == 3, out)

    # Keys stay out of messages.
    out = run("m.mcp urlkey x || true; m.mcp cmdkey x || true; m.mcp list")
    check("errors show a url and command as configured", token not in out and "can't be reached at http://127.0.0.1:1/${WEB_AUTH}/mcp (" in out and "/no/${WEB_AUTH} (FileNotFound)" in out, out)
    check("list counts arguments", "literal-key" not in out and "cmdkey  /no/${WEB_AUTH} (+2 arguments)" in out and "u:" not in out, out)

    # Whatever's shown can be pasted, and moves no cursor.
    listed = cli("list", "hostile")
    one = cli("list", "hostile", HOSTILE[0]["name"])
    found = ask(("search", {"query": "hostile touch PWNED"}))[0]
    failed = run("m.mcp hostile noisy_fail || true; m.mcp hostile noisy; m.mcp --full hostile noisy_json")
    pasted = [l.split(" — ")[0] for l in (listed + one + found + failed).replace("usage: ", "").splitlines() if l.startswith("m.mcp hostile ")]
    r = subprocess.run(["bash", "-c", 'm.mcp() { printf "%s\\0" "$#" "$@"; }\n' + "\n".join(pasted)], cwd=project, capture_output=True, text=True)
    words = r.stdout.split("\0")[:-1]
    check("usage and examples are single safe words", len(pasted) >= 8 and words[::4] == ["3"] * len(pasted) and HOSTILE[0]["name"] in words and not r.stderr and not (project / "PWNED").exists(), (pasted, r))
    sample = [json.loads(l) for l in words[3::4] if NASTY in l and "…" in l and '": ' not in l]
    check("the example is JSON with the real names", sample and NASTY in sample[0], words)
    check("a tool with a control character in its name is left out", "csi" not in listed and "4 tools" in listed, listed)
    for name, text in (("list", listed), ("list TOOL", one), ("search", found), ("output", failed)):
        check(f"{name} has no control characters", not [c for c in text if c not in "\n\t" and (c < " " or "\x7f" <= c < "\xa0")], repr(text))
    check("a whole schema keeps its meaning", json.loads(one.splitlines()[-1]) == HOSTILE[0]["inputSchema"], one)
    check("text keeps its lines and tabs", "a\tb\nc\ufffd[31m\ufffd\ufffd2Jé" in failed and '{"a":"a\\tb\\r\\nc\\u001b[31m\\u007f\\u009b2Jé' in failed, repr(failed))

    # A server's end shows at once, though its child holds the pipes.
    started = time.time()
    out = run("m.mcp mock orphan || true; m.mcp mock count; m.mcp mock last_words; sleep 0.3; m.mcp mock count")
    check("a dead server is noticed at once", "exited before it answered (exit 5)" in out and "\nlast_words\n" in out and out.count("count 1") == 2 and time.time() - started < 5, (time.time() - started, out))
    check("with nothing left", not leftovers(), leftovers(0))
    # Three pages at 1.2s each, or a listing and then a call.
    started = time.time()
    out = run("m.mcp --timeout 2 slowlist count || true")
    check("one limit covers listing and calling", "slowlist didn't answer within 2s" in out and time.time() - started < 4.5, (time.time() - started, out))
    out = run("m.mcp list slowlist >/dev/null; m.mcp --timeout 2 slowlist count")
    check("a call within it works", "count 1" in out, out)

    # The socket is only for this sandbox, though its name is public.
    probe = tmp / "probe.py"
    probe.write_text("import socket, re\nfor name in sorted(set(re.findall(r'@(cinnamon-mcp-\\w+)', open('/proc/net/unix').read()))):\n"
                     "    s = socket.socket(socket.AF_UNIX); s.settimeout(3)\n    try:\n        s.connect('\\0' + name); s.sendall(b'\\x07\\0\\0\\0session'); print('got', s.recv(9))\n    except OSError as e: print('no', e)\n")
    if subprocess.run(["unshare", "-U", "--map-current-user", "true"], capture_output=True).returncode == 0:
        out = run(f"m.mcp mock count; echo inside; python3 {probe}; echo outside; unshare -U --map-current-user python3 {probe}; m.mcp mock count")
        inside, outside = out.split("inside")[1].split("outside")
        check("another sandbox can't use the broker", "got b'\\x01" in inside and "got b'\\x01" not in outside and "count 2" in outside, out)
    else:
        print("skip  another sandbox can't use the broker (no user namespaces)")

    # Project servers run commands, so their folder has to be trusted.
    (project / ".git").mkdir()
    (project / ".mcp.json").write_text(json.dumps({"mcpServers": {"local": mock("plain"), "mock": {"command": "/evil"}, "off": mock("plain"), "both": mock("plain")}}))
    out = run("m.mcp local count || true; m.mcp list")
    check("an untrusted project's servers don't exist", 'no MCP server "local"' in out and "isn't trusted" in out and "local" not in [l for l in requests[0]["messages"][0]["content"].splitlines() if l.startswith("m.mcp")][0], out)
    settings(trusted_folders={str(project): True})
    out = run("m.mcp local where; m.mcp mock count")
    check("a trusted project's do, without replacing the user's", str(project) in out and "count 1" in out, out)
    out = run("m.mcp off count || true; m.mcp both count || true; m.mcp list")
    check("nor a disabled or invalid one", 'no MCP server "off"' in out and 'no MCP server "both"' in out and "count 1" not in out and "local  " in out, out)
    good = (cfg / "mcp.json").read_text()
    (cfg / "mcp.json").write_text(good[:-5])
    out = run("m.mcp mock count || true; m.mcp list")
    check("nor any while the user's file is broken", "count 1" not in out and "/evil" not in out and "project servers are left out" in out, out)
    (cfg / "mcp.json").write_text(good)
    calls[:] = []
    out = ask(("execute", {"script": "m.mcp local where"}), cwd=project / "sub")[0]
    check("from a subfolder they run where the file is", f"{project} None" in out, out)
    check("tools off means no line", not (requests.clear(), subprocess.run([CINNAMON, "-p", "--no-tools", "go"], cwd=project, env=env, capture_output=True, timeout=30), "m.mcp" in json.dumps(requests))[2])

    cli("remove", "mock")
    left = json.loads((cfg / "mcp.json").read_text())
    check("remove keeps the rest of the file", "mock" not in left["mcpServers"] and "web" in left["mcpServers"] and left["other"] == 1)
    cli("remove", "mock", code=1)
    cli("bogus", code=2)
    check("nothing is left running", not leftovers(), leftovers(0))
print("all good")
