#!/usr/bin/env python3
"""End-to-end checks against a mock OpenAI-compatible provider.

Usage: python3 tests/e2e.py [path-to-sairen]
"""
import atexit
import urllib.error
import urllib.request
import base64
import fcntl
import json
import os
import pty
import re
import select
import shutil
import signal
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

SAIREN = str(Path(sys.argv[1] if len(sys.argv) > 1 else "zig-out/bin/cin").resolve())
passed = 0


def check(name, condition, detail=""):
    global passed
    if not condition:
        raise AssertionError(f"{name}: {detail}")
    passed += 1
    print(f"ok {name}")


def chunk(delta=None, finish=None):
    return {"choices": [{"delta": delta or {}, "finish_reason": finish}]}


def text(s):
    return chunk({"content": s})


def finish(reason="stop"):
    return chunk({}, reason)


def tool_call(ident, name, arguments, index=0):
    """A tool call whose arguments arrive in two fragments."""
    half = len(arguments) // 2
    return [
        chunk({"tool_calls": [{"index": index, "id": ident, "type": "function",
                               "function": {"name": name, "arguments": arguments[:half]}}]}),
        chunk({"tool_calls": [{"index": index, "function": {"arguments": arguments[half:]}}]}),
        finish("tool_calls"),
    ]


def call_tool(ident, name, **kwargs):
    return tool_call(ident, name, json.dumps(kwargs))


def execute(ident, script, mmd=None):
    arguments = {"script": script}
    if mmd is not None:
        arguments["mmd"] = mmd
    return tool_call(ident, "execute", json.dumps(arguments))


def reply(s):
    return [text(s), finish()]


def delayed(s, seconds):
    def step(handler):
        time.sleep(seconds)
        handler.sse(reply(s))
    return step


class Mock:
    """Serves queued steps. A step is a list of SSE events, a
    (status, body[, headers]) tuple, or a callable(handler) for slow streams."""

    def __init__(self):
        self.steps, self.requests, self.gets, self.connections = [], [], [], 0
        self.plan, self.go_plan = {}, {}
        self.models = [{"id": "mock-1", "context_window": 200000}, {"id": "mock-2"}]
        mock = self

        class Handler(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, *args):
                pass

            def setup(self):
                super().setup()
                mock.connections += 1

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
                    payload = event if isinstance(event, str) else json.dumps(event)
                    self.send_chunk(f"data: {payload}\n\n".encode())
                if done:
                    self.send_chunk(b"data: [DONE]\n\n")
                self.send_chunk(b"")

            def do_GET(self):
                mock.gets.append((self.path, dict(self.headers)))
                body = json.dumps({"status": "ok", "loaded": ["english"]} if self.path == "/health"
                                  else mock.plan if self.path == "/api/oauth/usage"
                                  else mock.go_plan if self.path == "/v1/usage"
                                  else {"data": mock.models}).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def do_POST(self):
                body = self.rfile.read(int(self.headers["Content-Length"]))
                mock.requests.append((json.loads(body), dict(self.headers)))
                if not mock.steps:
                    return self.error(500, "unexpected request")
                step = mock.steps.pop(0)
                try:
                    if callable(step):
                        step(self)
                    elif isinstance(step, tuple):
                        self.error(*step)
                    else:
                        self.sse(step)
                except (BrokenPipeError, ConnectionResetError):
                    pass

            def error(self, status, message, headers=None):
                body = json.dumps({"error": {"message": message}}).encode()
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                for name, value in (headers or {}).items():
                    self.send_header(name, value)
                self.end_headers()
                self.wfile.write(body)

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.server.daemon_threads = True
        self.server.handle_error = lambda *args: None  # clients cancel on purpose
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.url = f"http://127.0.0.1:{self.server.server_port}/v1"

    def reset(self, steps):
        self.steps, self.requests, self.gets, self.connections = list(steps), [], [], 0


mock = Mock()
tmp = Path(tempfile.mkdtemp(prefix="sairen-e2e-"))
atexit.register(shutil.rmtree, tmp, ignore_errors=True)  # /tmp is often a small tmpfs
env = {k: v for k, v in os.environ.items()
       if "API_KEY" not in k and not k.startswith("SAIREN_") and k != "HF_TOKEN"}
# Exercise login without opening provider setup pages on the user's desktop.
open_bin = tmp / "mock-openers"
open_bin.mkdir()
for name in ("xdg-open", "open"):
    opener = open_bin / name
    opener.write_text('#!/bin/sh\nprintf "%s\\n" "$1" >> "$0.urls"\n')
    opener.chmod(0o755)
env["PATH"] = f"{open_bin}:{env['PATH']}"
env["GROQ_API_KEY"] = "must-not-leak"
env["TERM"] = "xterm-256color"
env["SAIREN_CHRISTMAS"] = "0"  # Generic terminal snapshots must not depend on the test date.
env["SAIREN_DECIDER"] = "off"  # keep tests off the network
env["SAIREN_CLASSIFY"] = "off"  # no extra classifier child against the mock
env["SAIREN_CONFIG_DIR"] = str(tmp / "config")
env["XDG_STATE_HOME"] = str(tmp / "state")  # traces are on by default
env["XDG_RUNTIME_DIR"] = str(tmp / "runtime")  # apart from the agents you're running
base = [SAIREN, "--base-url", mock.url, "--model", "mock-1"]


def run(*args, stdin=None, timeout=10, environ=None):
    return subprocess.run(base + list(args), cwd=tmp,
                          env=env if environ is None else environ, input=stdin,
                          capture_output=True, text=True, timeout=timeout)


def slow_stream(handler):
    handler.sse_head()
    handler.send_chunk(f"data: {json.dumps(text('partial-'))}\n\n".encode())
    time.sleep(30)


# --- tool loop -------------------------------------------------------------
# Two independent edits and a command share one turn; the read that depends
# on them waits for the block, not for the model.
(tmp / "f.txt").write_text("alpha\nbeta\n")
(tmp / "g.txt").write_text("one\n")
mock.reset([
    [text("Looking. ")] + tool_call("c1", "edit", json.dumps({"path": "f.txt", "old": "beta", "new": "gamma"}))[:-1]
    + tool_call("c2", "edit", json.dumps({"path": "g.txt", "old": "one", "new": "two"}), index=1)[:-1]
    + tool_call("c3", "execute", json.dumps({"script": "printf 'status ok\\n'"}), index=2),
    tool_call("c4", "read", json.dumps({"path": "f.txt"})),
    reply("Done."),
])
r = run("-p", "change beta to gamma and one to two")
check("tool loop exit", r.returncode == 0, r.stderr)
check("one turn edited both files",
      (tmp / "f.txt").read_text() == "alpha\ngamma\n"
      and (tmp / "g.txt").read_text() == "two\n" and len(mock.requests) == 3,
      mock.requests)
check("answer on stdout, tools on stderr",
      r.stdout == "Looking. \nDone.\n" and "[Edit]" in r.stderr and "[Execute]" in r.stderr, repr((r.stdout, r.stderr)))
body = mock.requests[2][0]
messages = body["messages"]
check("the model sees read, write, edit, patch, execute and search",
      [t["function"]["name"] for t in body["tools"]] == ["execute", "search", "read", "write", "edit", "patch"]
      and "m.edit PATH OLD NEW" not in messages[0]["content"], body)
check("history pairs tool results",
      [m["role"] for m in messages] == ["system", "user", "assistant", "tool", "tool", "tool", "assistant", "tool"]
      and messages[-1]["content"] == "alpha\ngamma\n", messages)
check("connection reused", mock.connections == 1, mock.connections)
check("custom URL gets no preset key",
      all("Authorization" not in h for _, h in mock.requests))

# An execute diagram is display detail: the script and its result don't
# change, headless stdout stays the answer, and the drawing joins tools.
mock.reset([
    execute("c1", "printf 'checked\\n'", mmd="""flowchart LR
 driver -->|input| oracle -->|answer| compare
 driver -->|input| subject -->|answer| compare"""),
    reply("Diagram done."),
])
r = run("-p", "show the harness")
check("execute mmd draws above the tool line",
      r.stdout == "Diagram done.\n"
      and r.stderr.count("│ driver ├") == 1
      and r.stderr.index("│ driver ├") < r.stderr.index("[Execute]")
      and r.stderr.count("answer") == 2
      and mock.requests[1][0]["messages"][-1]["content"].endswith("checked\n"),
      repr((r.stdout, r.stderr, mock.requests)))
check("execute schema offers mmd",
      "mmd" in mock.requests[0][0]["tools"][0]["function"]["parameters"]["properties"]
      and "execute's optional mmd" in mock.requests[0][0]["messages"][0]["content"],
      mock.requests[0][0])

# A real shell worker, not just a catalog entry. Include a string decoy.
(tmp / "inspect.zig").write_text('fn answer() void {}\nfn caller() void { answer(); }\nconst text = "answer";\n')
mock.reset([execute("c1", "m.inspect answer inspect.zig"), reply("Found.")])
r = run("-p", "look up answer")
lookup = mock.requests[-1][0]["messages"][-1]["content"]
check("m.inspect is advertised and finds Zig callers without string matches",
      r.returncode == 0 and "m.inspect SYMBOL" in mock.requests[0][0]["messages"][0]["content"]
      and "[declaration]" in lookup and "[call]" in lookup and "caller:" in lookup
      and "const text" not in lookup, lookup)

# --- search, then a guide stop ----------------------------------------------
# A vague query finds the edit function and its schema. The failing check
# then stops the script for a decision, so nothing after it runs until the
# model has seen the evidence and chosen the fix.
(tmp / "h.txt").write_text("teh cat\n")
mock.reset([
    tool_call("c1", "search", json.dumps({"query": "fix a typo in a sentence"})),
    execute("c2", "out=$(echo 'check failed: teh is not a word'; exit 1) "
                  "|| m.guide 'check failed' <<<\"$out\"\ntouch downstream-ran\n"),
    call_tool("c3", "edit", path="h.txt", old="teh", new="the"),
    reply("Fixed."),
])
r = run("-p", "fix the typo")
check("search found the edit function and its schema",
      "edit({path, old, new})" in mock.requests[1][0]["messages"][3]["content"]
      and '"required":["path","old","new"]' in mock.requests[1][0]["messages"][3]["content"],
      mock.requests[1][0]["messages"])
check("guide stopped the script and the next turn fixed the file",
      r.returncode == 0
      and mock.requests[2][0]["messages"][5]["content"]
      == "[guide: check failed]\ncheck failed: teh is not a word\n"
      and not (tmp / "downstream-ran").exists()
      and (tmp / "h.txt").read_text() == "the cat\n",
      (r.returncode, r.stderr, mock.requests))

# --- planning the model chooses ----------------------------------------------
# A multi-part prompt earns a suggestion judged locally, in the prompt the
# model was going to read anyway. Exploration comes first, then the plan
# tops the first changing script: sairen shows it before that script runs,
# the work follows in the same script, and planning costs no extra request.
(tmp / "plan.txt").write_text("old\n")
plan_script = """m.plan <<'PLAN'
goal: move token handling behind one seam
approach: change the owner first, then the callers that read it
1. Change the seam — plan.txt holds the value
2. Check the callers — nothing else spells it out
verify: read plan.txt back
risks: a caller could keep the old shape
PLAN
python3 -c 'from pathlib import Path; p=Path("plan.txt"); p.write_text(p.read_text().replace("old","new"))'
m.todo done
"""
mock.reset([
    call_tool("c1", "read", path="plan.txt"),
    execute("c2", plan_script),
    reply("Planned and done."),
])
r = run("-p", "refactor the token handling across settings, docs and tests")
check("a suggested plan precedes execution without an extra turn",
      r.returncode == 0 and len(mock.requests) == 3
      and (tmp / "plan.txt").read_text() == "new\n"
      and r.stdout == "Planned and done.\n"
      and "Planned verification: read plan.txt back" in mock.requests[2][0]["messages"][-2]["content"]
      and "Plan — move token handling behind one seam" in r.stderr
      and r.stderr.index("Plan —") < r.stderr.rindex("[Execute]"),
      (r.returncode, r.stdout, r.stderr, mock.requests))
check("the suggestion rides the prompt and leaves the call to the model",
      "[cinnamon: this looks multi-part enough that a plan may help, though the call is yours."
      in mock.requests[0][0]["messages"][1]["content"]
      and "m.plan <<'PLAN'" in mock.requests[0][0]["messages"][0]["content"],
      mock.requests[0][0]["messages"])

# Routine work gets no suggestion, and the model can still plan on its own
# judgment. A thin plan runs nothing that followed it, which the corrected
# script proves by finding the old text still there.
(tmp / "plan2.txt").write_text("old\n")
mock.reset([
    execute("c1", "m.plan <<'PLAN'\ngoal: fix it\n1. Edit it\n2. Check it\n"
                  "verify: read it back\nPLAN\necho bad > plan2.txt\n"),
    execute("c2", plan_script.replace("plan.txt", "plan2.txt")),
    reply("Fixed."),
])
r = run("--json", "fix the label in plan2.txt")
events = [json.loads(line) for line in r.stdout.splitlines() if line.strip()]
plans = [e for e in events if e.get("type") == "plan"]
check("a thin plan runs nothing, then the model's own plan carries the work",
      r.returncode == 0 and len(mock.requests) == 3
      and mock.requests[0][0]["messages"][1]["content"] == "fix the label in plan2.txt"
      and "no approach" in mock.requests[1][0]["messages"][-1]["content"]
      and "nothing in this script ran" in mock.requests[1][0]["messages"][-1]["content"]
      and (tmp / "plan2.txt").read_text() == "new\n"
      and len(plans) == 1 and plans[0]["revision"] == 1
      and plans[0]["steps"][0] == {"title": "Change the seam",
                                    "detail": "plan2.txt holds the value", "after": []}
      and events.index(plans[0]) < max(i for i, e in enumerate(events)
                                        if e.get("type") == "tool_start"),
      (r.returncode, r.stdout, r.stderr, mock.requests))

# The other suggestion comes from evidence. Two failing scripts put one
# sentence on the result the model already has to read, and it can stop,
# plan, and carry on without sairen spending a turn on the advice either.
(tmp / "plan3.txt").write_text("old\n")
mock.reset([
    execute("c1", "printf 'first failure\\n' >&2; exit 1"),
    execute("c2", "printf 'second failure\\n' >&2; exit 1"),
    execute("c3", plan_script.replace("plan.txt", "plan3.txt")),
    reply("Recovered."),
])
r = run("-p", "fix the check")
check("repeated failures suggest a plan on the next tool result",
      r.returncode == 0 and len(mock.requests) == 4
      and "two scripts have failed without a plan"
      in mock.requests[2][0]["messages"][-1]["content"]
      and "two scripts have failed" not in mock.requests[1][0]["messages"][-1]["content"]
      and (tmp / "plan3.txt").read_text() == "new\n",
      (r.returncode, r.stderr, mock.requests))

# --- subagents ----------------------------------------------------------------
# Subagents are this binary again, with a fresh context that still carries
# AGENTS.md. A parallel block runs them together and returns final answers.
(tmp / "AGENTS.md").write_text("Always frob the widget.")

# --- constrained examiner mode (--no-tools / --system-file / --json-object) ---
sys_path = tmp / "system.txt"
sys_path.write_text("Constrained policy prompt only.")
r_ver = run("--version")
check("--version prints cinnamon version and exits 0",
      r_ver.returncode == 0 and r_ver.stdout.startswith("cinnamon "),
      (r_ver.returncode, r_ver.stdout, r_ver.stderr))

mock.reset([
    [
        text('{"verdict":"insufficient evidence"}'),
        *tool_call("ignored_1", "execute", json.dumps({"script": "touch " + str(tmp / "should-not-run")})),
        {"choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}],
         "usage": {"prompt_tokens": 13, "completion_tokens": 9, "total_tokens": 22}},
    ],
])
r_nt = run("--no-tools", "--json", "--json-object", "--system-file", str(sys_path), '{"candidate":1}',
           environ={**env, "SAIREN_TRACE": "0"})
nt_events = [json.loads(line) for line in r_nt.stdout.splitlines() if line.strip()]
nt_req = mock.requests[0][0]
check("constrained mode omits tools, AGENTS.md, ignores stray calls, emits usage",
      r_nt.returncode == 0
      and "tools" not in nt_req
      and nt_req.get("response_format") == {"type": "json_object"}
      and nt_req["messages"][0]["content"] == "Constrained policy prompt only."
      and "Always frob" not in nt_req["messages"][0]["content"]
      and nt_req.get("stream_options") == {"include_usage": True}
      and not (tmp / "should-not-run").exists()
      and any(e.get("type") == "usage" and e.get("total") == 22 and e.get("model") == "mock-1" for e in nt_events)
      and not any(e.get("type") in ("tool_start", "tool_end") for e in nt_events)
      and nt_events[-1] == {"type": "done"},
      (r_nt.returncode, r_nt.stderr, nt_req, nt_events))

# --- persistent headless --serve mode ----------------------------------------
mock.reset([
    reply('{"turn":1}'),
    reply('{"turn":2}'),
])
serve_input = "\n".join([
    json.dumps({"system": "Policy A.", "prompt": "first", "reset": True}),
    json.dumps({"system": "Policy A.", "prompt": "second", "reset": True}),
]) + "\n"
r_sv = run("--serve", "--json-object", stdin=serve_input, environ={**env, "SAIREN_TRACE": "0"})
sv_events = [json.loads(line) for line in r_sv.stdout.splitlines() if line.strip()]
sv_done_count = sum(1 for e in sv_events if e.get("type") in ("done", "turn"))
check("--serve handles multiple turns in one process without tools or AGENTS.md",
      r_sv.returncode == 0
      and len(mock.requests) == 2
      and sv_done_count == 2
      and all(e.get("type") == "turn" for e in sv_events)
      and all("tools" not in b and b["messages"][0]["content"] == "Policy A." for b, _ in mock.requests)
      and [b["messages"][1]["content"] for b, _ in mock.requests] == ["first", "second"],
      (r_sv.returncode, r_sv.stderr, mock.requests, sv_events))

mock.reset([
    execute("c1", """m.parallel <<'JOBS'
m.agent <<'TASK'
review auth
TASK
---
m.agent <<'TASK'
review tools
TASK
JOBS
"""),
    delayed("child done.", 0.6),
    delayed("child done.", 0.6),
    reply("Joined."),
])
start = time.time()
r = run("-p", "review both")
elapsed = time.time() - start
children = [body for body, _ in mock.requests[1:3]]
check("parallel subagents overlap and keep a fresh full context",
      r.returncode == 0 and elapsed < 1.0 and len(mock.requests) == 4
      and {c["messages"][1]["content"].strip() for c in children} == {"review auth", "review tools"}
      and all("You are a subagent at depth 1 of 2" in c["messages"][0]["content"]
              and "Always frob" in c["messages"][0]["content"]
              and [t["function"]["name"] for t in c["tools"]] == ["execute", "search", "read", "write", "edit", "patch"]
              and c["model"] == "mock-1" for c in children)
      and mock.requests[3][0]["messages"][3]["content"] == "child done.\nchild done.\n",
      (r.returncode, elapsed, r.stderr, mock.requests))
(tmp / "AGENTS.md").unlink()

# One level further in, the child can still use tools, while its own attempt
# to delegate is refused. The parent receives the final answer and nothing
# about looking or tool activity.
(tmp / "s.txt").write_text("old\n")
mock.reset([
    execute("c1", "m.agent 'child task'"),
    [text("Looking. ")] + execute("c2", "m.agent <<'TASK'\ngrandchild task\nTASK\n"),
    tool_call("c3", "edit", json.dumps({"path": "s.txt", "old": "old", "new": "new"}))[:-1]
    + tool_call("c4", "execute", json.dumps({"script": "m.agent 'too deep'\n"}), index=1),
    reply("grandchild answer"),
    reply("child answer"),
    reply("Done."),
])
r = run("-p", "delegate")
check("nested subagents work to depth two and return answers only",
      r.returncode == 0 and len(mock.requests) == 6
      and "You are a subagent at depth 2 of 2" in mock.requests[2][0]["messages"][0]["content"]
      and "edited s.txt" in mock.requests[3][0]["messages"][3]["content"]
      and "subagents stop at depth 2" in mock.requests[3][0]["messages"][4]["content"]
      and mock.requests[5][0]["messages"][3]["content"] == "child answer\n"
      and (tmp / "s.txt").read_text() == "new\n",
      (r.returncode, r.stderr, mock.requests))

mock.reset([
    execute("c1", "m.agent 'boom'\ntouch downstream-agent\n"),
    (401, "child key bad"),
    reply("Seen."),
])
r = run("-p", "delegate")
check("a failed subagent stops dependent work with its error",
      r.returncode == 0
      and "HTTP 401: child key bad" in mock.requests[2][0]["messages"][3]["content"]
      and not (tmp / "downstream-agent").exists(),
      (r.returncode, r.stderr, mock.requests))

# A role puts a subagent on another model, or another provider with its own
# key. What the parent learned about its endpoint must not follow it there.
role_env = {**env, "SAIREN_CONFIG_DIR": str(tmp / "role-config"), "SAIREN_API_KEY": "parent-key"}


def roles(*args, stdin=None):
    return subprocess.run([SAIREN, *args], cwd=tmp, env=role_env, input=stdin,
                          capture_output=True, text=True, timeout=10)


elsewhere = Mock()
try:
    for args, stdin in ((("login", "groq", "--base-url", elsewhere.url, "--api-key", "-"), "groq-key\n"),
                        (("settings", "role", "set", "fast", "mock-2", "--description", "simple lookups",
                          "--prompt", "Answer briefly.\nCite files."), None),
                        (("settings", "role", "set", "deep", "big-1", "--provider", "groq"), None)):
        r = roles(*args, stdin=stdin)
        assert r.returncode == 0, (args, r.stdout, r.stderr)
    r = roles("settings", "role")
    check("settings lists roles", r.stdout.startswith("role default: the provider's default model (groq) — what cinnamon starts on")
          and "role fast: mock-2 (parent's provider) — simple lookups" in r.stdout
          and "role deep: big-1 (groq)" in r.stdout, (r.stdout, r.stderr))
    r = roles("settings", "role", "set", "default", "other")
    check("default can't be saved as a second role",
          r.returncode == 1 and "default is the model cinnamon starts on" in r.stderr, (r.stdout, r.stderr))
    r = roles("settings", "role", "set", "bad", "m", "--provider", "nope")
    check("a role with an unknown provider isn't saved",
          r.returncode == 1 and "unknown provider" in r.stderr
          and "bad" not in roles("settings", "role").stdout, (r.stdout, r.stderr))

    mock.reset([
        (400, "unknown field stream_options"),
        execute("c1", "m.agent --role fast 'look'\nm.agent --role deep <<'TASK'\nreview\nTASK\nm.agent --role default 'plain'\n"),
        reply("fast answer"), reply("plain answer"), reply("Done."),
    ])
    elsewhere.reset([reply("deep answer")])
    r = run("-p", "delegate", environ=role_env)
    check("roles pick the subagent's model, provider and key",
          r.returncode == 0
          and [b["model"] for b, _ in mock.requests] == ["mock-1", "mock-1", "mock-2", "mock-1", "mock-1"]
          and mock.requests[4][0]["messages"][3]["content"] == "fast answer\ndeep answer\nplain answer\n"
          and mock.requests[2][0]["messages"][1]["content"].strip() == "look"
          and "fast — mock-2: simple lookups" in mock.requests[1][0]["messages"][0]["content"]
          and [b["model"] for b, _ in elsewhere.requests] == ["big-1"]
          and elsewhere.requests[0][1].get("Authorization") == "Bearer groq-key",
          (r.returncode, r.stderr, mock.requests, elsewhere.requests))
    systems = [b["messages"][0]["content"] for b, _ in mock.requests + elsewhere.requests]
    check("a role prompt reaches only that role's subagent",
          ["Answer briefly.\nCite files." in s for s in systems]
          == [False, False, True, False, False, False], systems)
    check("only a role on another endpoint probes for usage again",
          "stream_options" not in mock.requests[2][0]
          and "stream_options" in elsewhere.requests[0][0],
          (mock.requests[2], elsewhere.requests))

    r = roles("settings", "role", "set", "task", "--prompt", "Small edits only.")
    assert r.returncode == 0, (r.stdout, r.stderr)
    elsewhere.models = [{"id": m} for m in ("embed-9", "wide-5-pro", "wide-4-pro", "wide-4-flash", "wide-5-flash")]
    def picked(extra=(), judge=None):
        mock.reset([execute("c1", "m.agent --role task 'look'\n"), *extra, reply("Done.")])
        elsewhere.reset(([judge] if judge else []) + [reply("picked answer")])
        return run("-p", "delegate", environ={**role_env, "SAIREN_DECIDER": elsewhere.url} if judge else role_env)
    r = picked()
    check("a role without a model gets one by its words, asking no model",
          r.returncode == 0 and len(mock.requests) == 2
          and [b["model"] for b, _ in elsewhere.requests] == ["wide-5-flash"]
          and "Small edits only." in elsewhere.requests[0][0]["messages"][0]["content"],
          (r.stderr, mock.requests, elsewhere.requests))
    r = picked()
    check("the ranking is reused without listing models again",
          r.returncode == 0 and len(elsewhere.requests) == 1
          and not mock.gets and not elsewhere.gets, (r.stderr, mock.requests, mock.gets))
    roles("settings", "role", "set", "task", "--prompt", "Small edits, says the word list.")
    def judge(handler):
        data = json.dumps({"answers": {"need": {"probabilities": {"light": .2, "strong": .8}},
                                       "simple": {"noul": .1}}}).encode()
        handler.send_response(200)
        handler.send_header("Content-Length", str(len(data)))
        handler.end_headers()
        handler.wfile.write(data)
    r = picked(judge=judge)
    check("the configured decision model judges the role instead of the word list",
          r.returncode == 0 and len(elsewhere.requests) == 2
          and elsewhere.requests[0][0]["state"] == "Kind of work: Small edits, says the word list."
          and elsewhere.requests[1][0]["model"] == "wide-5-pro"
          and "m.decide" in mock.requests[0][0]["messages"][0]["content"], (r.stderr, elsewhere.requests))
    # The page's event stream shows a pick step by step.
    watcher = subprocess.Popen([SAIREN, "watch", "--no-open"], env=role_env, stdout=subprocess.PIPE, text=True)
    try:
        address = watcher.stdout.readline().split()[-1]
        roles("settings", "role", "set", "task", "--prompt", "Small edits, watched.")
        assert picked().returncode == 0
        page = urllib.request.urlopen(address, timeout=5).read().decode()
        events = []
        with urllib.request.urlopen(address + "events", timeout=5) as stream:
            while not events or events[-1]["ev"] != "end":
                line = stream.readline().decode()
                if line.startswith('data: {"at"'):
                    events.append(json.loads(line[6:])["event"])
        try:
            urllib.request.urlopen(address.rsplit("/", 2)[0] + "/", timeout=5)
            guarded = False
        except urllib.error.HTTPError as e:
            guarded = e.code == 404
        seen = {e["ev"]: e.get("data") for e in events}
        check("srn watch streams a role's judgement, ranking and run",
              guarded and "<title>cin watch</title>" in page
              and [e["ev"] for e in events if e["ev"] in ("start", "listed", "judge", "rank", "pick", "model", "end")]
              == ["start", "listed", "judge", "rank", "pick", "model", "end"]
              and seen["start"] == {"role": "task", "task": "look", "auto": True}
              and seen["judge"]["kind"] == "light" and {"word": "Small", "strong": False} in seen["judge"]["words"]
              and seen["rank"][seen["pick"]["index"]]["model"] == "wide-5-flash"
              and seen["end"] == {"ok": True}, events)
    finally:
        watcher.kill()
        watcher.wait()
    mock.models, elsewhere.models = [{"id": "embed-1"}], [{"id": "embed-2"}]
    roles("settings", "role", "set", "task", "--prompt", "Something else.")
    r = picked([reply("parent answer")])
    check("without a usable pick the subagent keeps its parent's model",
          r.returncode == 0 and len(mock.requests) == 3 and not elsewhere.requests
          and mock.requests[1][0]["model"] == "mock-1"
          and "Something else." in mock.requests[1][0]["messages"][0]["content"], (r.stderr, mock.requests))
    mock.models = [{"id": "mock-1", "context_window": 200000}, {"id": "mock-2"}]
    roles("settings", "role", "unset", "task")

    mock.reset([execute("c1", "m.agent --provider groq --model other-1 'look'\nm.agent --model=mock-2 'look'\n"
                              "m.agent --role fast --provider groq --model other-2 'look'\n"),
                reply("here"), reply("Done.")])
    elsewhere.reset([reply("there"), reply("with role")])
    r = run("-p", "compare", environ=role_env)
    check("a subagent can be given any provider and model for one run",
          r.returncode == 0
          and mock.requests[2][0]["messages"][3]["content"] == "there\nhere\nwith role\n"
          and [b["model"] for b, _ in mock.requests] == ["mock-1", "mock-2", "mock-1"]
          and [b["model"] for b, _ in elsewhere.requests] == ["other-1", "other-2"]
          and elsewhere.requests[0][1].get("Authorization") == "Bearer groq-key"
          and ["Answer briefly." in b["messages"][0]["content"] for b, _ in elsewhere.requests] == [False, True],
          (r.stderr, mock.requests, elsewhere.requests))
    mock.reset([execute("c1", "m.agent --provider groq 'look'\n"), reply("Seen.")])
    r = run("-p", "compare", environ=role_env)
    check("a provider without a model is refused before any request",
          len(mock.requests) == 2 and "needs --model" in mock.requests[1][0]["messages"][3]["content"],
          (r.stderr, mock.requests))

    mock.reset([execute("c1", "m.agent --role nope 'look'\ntouch after-role\n"), reply("Seen.")])
    r = run("-p", "delegate", environ=role_env)
    check("an unknown role names the real ones and sends nothing",
          r.returncode == 0 and len(mock.requests) == 2
          and 'no role "nope"; choose from: default, fast, deep' in mock.requests[1][0]["messages"][3]["content"]
          and not (tmp / "after-role").exists(), (r.stderr, mock.requests))
finally:
    elsewhere.server.shutdown()
mock.reset([reply("Plain.")])
run("-p", "go")
check("the built-in roles are offered without any setup",
      all(f"  {name} — model picked to suit it" in mock.requests[0][0]["messages"][0]["content"]
          for name in ("task", "designer", "review", "scout"))
      and "m.decide" not in mock.requests[0][0]["messages"][0]["content"], mock.requests)

# A decision model answers typed questions for scripts over System One.
def deciding_with(answer):
    def step(handler):
        decide_paths.append(handler.path)
        data = json.dumps({"answers": {"q": answer}, "usage": {"input_tokens": 9}}).encode()
        handler.send_response(200)
        handler.send_header("Content-Type", "application/json")
        handler.send_header("Content-Length", str(len(data)))
        handler.end_headers()
        handler.wfile.write(data)
    return step
decide_paths = []
decide_env = {k: v for k, v in env.items() if k != "SAIREN_DECIDER"}
decide_env.update(SAIREN_CONFIG_DIR=str(tmp / "decide-config"), SAIREN_API_KEY="chat-key",
                  SAIREN_DECIDER_API_KEY="decide-key")
r = subprocess.run([SAIREN, "settings", "set", "decider", mock.url + "#tiny"], env=decide_env,
                   capture_output=True, text=True, timeout=10)
assert r.returncode == 0, r.stderr
mock.reset([
    execute("d1", "kind=$(m.decide 'What failed?' build='compile error' test <<<'x.c:1: error')\necho \"kind=$kind\"\n"
                  "echo ok | m.decide 'Is it broken?'\n"
                  "m.decide --min .9 'Sure?' a b <<<text || echo unsure\n"),
    deciding_with({"type": "choice", "choice": "build", "probabilities": {"build": .8, "test": .2}}),
    deciding_with({"type": "noul", "noul": .1}),
    deciding_with({"type": "choice", "choice": "a", "probabilities": {"a": .6, "b": .4}}),
    reply("Decided."),
])
r = run("-p", "go", environ=decide_env)
asked = mock.requests[1][0]
check("m.decide branches a script on a decision model's answer",
      r.returncode == 0 and decide_paths == ["/v1/systemone"] * 3
      and asked == {"state": "x.c:1: error\n", "model": "tiny", "questions": {"q": {
          "type": "choice", "instructions": "What failed?",
          "criteria": {"build": "compile error", "test": "test"}}}}
      and mock.requests[1][1].get("Authorization") == "Bearer decide-key"
      and "m.decide" in mock.requests[0][0]["messages"][0]["content"]
      and all(x in mock.requests[4][0]["messages"][3]["content"]
              for x in ("kind=build\nno\n", "unsure: a at 0.60", "\nunsure\n")),
      (r.stderr, decide_paths, mock.requests))

# --- AGENTS.md, piped stdin, malformed arguments ---------------------------
(tmp / "AGENTS.md").write_text("Always frob the widget.")
mock.reset([tool_call("c1", "execute", "{not json"), reply("Recovered.")])
r = run("-p", "summarize", stdin="piped context\n")
check("malformed arguments go back to the model",
      r.returncode == 0 and "invalid arguments" in mock.requests[1][0]["messages"][3]["content"],
      r.stderr)
first = mock.requests[0][0]["messages"]
check("AGENTS.md sits beside the system prompt, piped stdin included",
      "Use the read, write, edit and patch tools directly" in first[0]["content"]
      and "Project instructions (AGENTS.md):\nAlways frob" in first[0]["content"]
      and first[1]["content"] == "summarize\n\npiped context\n", first)
check("malformed arguments not echoed back",
      mock.requests[1][0]["messages"][2]["tool_calls"][0]["function"]["arguments"] == "{}")
(tmp / "CLAUDE.md").write_text("Claude rule.")
mock.reset([reply("Both."), reply("One.")])
run("-p", "hi")
(tmp / "AGENTS.md").unlink()
run("-p", "hi")
both, one = (mock.requests[i][0]["messages"][0]["content"] for i in (0, 1))
check("CLAUDE.md is used only without an AGENTS.md",
      "(AGENTS.md):\nAlways frob" in both and "Claude rule." not in both
      and "(CLAUDE.md):\nClaude rule." in one, (both, one))
(tmp / "CLAUDE.md").unlink()

# --- Plugins ----------------------------------------------------------------
(tmp / "config" / "plugins" / "it's-not-valid").mkdir(parents=True)
plugin = tmp / "config" / "plugins" / "shout"
plugin.mkdir()
(plugin / "shout.sh").write_text("#!/bin/sh\nprintf '%s|' \"$@\"; tr a-z A-Z\n")
(plugin / "shout.sh").chmod(0o755)
(plugin / "plugin.json").write_text(json.dumps({
    "description": "Loud text", "instructions": "Shout sparingly.",
    "tools": [{"name": "shout", "usage": "WORD", "description": "uppercases stdin",
               "run": "shout.sh", "concepts": "loud"}],
    "commands": [{"name": "louder", "description": "Say it louder", "prompt": "Louder: $ARGUMENTS!"}]}))
mock.reset([execute("p1", "cd /\nm.parallel <<'JOBS'\nm.shout 'a b' c <<<hello\nJOBS"),
            tool_call("p2", "search", json.dumps({"query": "loud"})), reply("Shouted.")])
r = run("-p", "go")
system = mock.requests[0][0]["messages"][0]["content"]
check("a plugin tool runs from a script with its arguments and stdin",
      r.returncode == 0 and "a b|c|HELLO" in mock.requests[1][0]["messages"][-1]["content"], (r.stderr, mock.requests))
check("plugins reach the prompt and search",
      "m.shout WORD — uppercases stdin" in system and "Shout sparingly." in system
      and "m.shout WORD" in mock.requests[2][0]["messages"][-1]["content"], system)
check("an invalid plugin is reported and skipped", "names are 1 to 32" in r.stderr, r.stderr)
mock.reset([reply("Plain.")])
r = run("--no-tools", "-p", "go")
check("--no-tools leaves plugins out",
      "shout" not in json.dumps(mock.requests[0][0]) and "plugin" not in r.stderr, r.stderr)
r = subprocess.run([SAIREN, "plugins"], cwd=tmp, env=env, capture_output=True, text=True, timeout=10)
check("srn plugins lists them", r.returncode == 1 and "m.shout" in r.stdout and "/louder" in r.stdout, r)
alias = subprocess.run([SAIREN, "extensions"], cwd=tmp, env=env, capture_output=True, text=True, timeout=10)
check("srn extensions reports the same plugins and errors", (alias.returncode, alias.stdout, alias.stderr) == (r.returncode, r.stdout, r.stderr), alias)
shutil.rmtree(tmp / "config" / "plugins")

# --- JSONL ------------------------------------------------------------------
mock.reset([[chunk({"reasoning": "hmm"}), text("Hi")] + tool_call("c1", "nope", "{}"),
            reply("Bye")])
r = run("--json", "go")
events = [json.loads(line) for line in r.stdout.splitlines()]
check("json events parse and cover the turn",
      [e["type"] for e in events] ==
      ["reasoning", "text", "tool_start", "tool_end", "text", "done"]
      and not events[3]["ok"] and "unknown tool" in events[3]["output"], events)

# --- tool traces ------------------------------------------------------------
# The versioned schema is what a future exporter reads, so pin its keys and
# the exact provider result, not just that a file appeared. A child gets its
# own file and names the spawning call as its parent.
trace_state = tmp / "trace-state"
traced = {**env, "XDG_STATE_HOME": str(trace_state), "SAIREN_PROMPT_CACHE_KEY": "1"}  # custom endpoints stay unkeyed
failing = "printf 'héllo \"quoted\" \\\\ \\377\\nsecond\\n'; exit 7"
mock.reset([
    [chunk({"reasoning": "trace-reasoning-secret"})] + execute("c1", failing),
    execute("c2", "m.agent 'child task'"),
    execute("c3", "printf 'nested\\n'"),
    reply("child answer"),
    reply("Done."),
])
r = run("--json", "trace-prompt-secret", environ=traced)
trace_dir = trace_state / "sairen/traces"
files = sorted(trace_dir.glob("*.jsonl"))
records = [json.loads(line) for f in files for line in f.read_text().splitlines()]
roots = sorted((x for x in records if x["depth"] == 0),
               key=lambda x: int(x["id"].rsplit(":", 1)[1]))
child = next(x for x in records if x["depth"] == 1)
schema = {"version", "started_ms", "elapsed_ms", "depth", "id", "run_id", "task_id", "trigger", "turn", "cwd",
          "provider", "model", "call_id", "name", "arguments", "ok", "output"}
check("default traces keep the exact schema and provider result in private files",
      "SAIREN_TRACE" not in traced and r.returncode == 0
      and len(files) == 2 and len(records) == 3
      and trace_dir.stat().st_mode & 0o777 == 0o700
      and all(f.stat().st_mode & 0o777 == 0o600 for f in files)
      and all(set(x) == schema | ({"parent_id"} if x["depth"] else set())
              and x["version"] == 1 and x["provider"] == "custom"
              and x["model"] == "mock-1" and isinstance(x["started_ms"], int)
              and isinstance(x["elapsed_ms"], int) for x in records)
      and roots[0]["arguments"] == json.dumps({"script": failing})
      and roots[0]["output"] == mock.requests[1][0]["messages"][3]["content"]
      and roots[0]["call_id"] == "c1" and not roots[0]["ok"]
      and "�" in roots[0]["output"]
      and not any(s in "".join(f.read_text() for f in files)
                  for s in ("trace-prompt-secret", "trace-reasoning-secret")),
      (r.returncode, r.stderr, records))
check("a subagent trace shares the run and names its parent call",
      len({x["run_id"] for x in records}) == 1
      and [x["id"] for x in roots] == [f"{roots[0]['run_id']}:{i}" for i in (1, 2)]
      and child["parent_id"] == roots[1]["id"] and child["ok"]
      and child["output"] == mock.requests[3][0]["messages"][3]["content"] == "nested\n"
      and {f.stem for f in files}
          == {roots[0]["run_id"], child["id"].rsplit(":", 1)[0]},
      records)

request_dir = trace_state / "sairen/requests"
request_files = sorted(request_dir.glob("*.jsonl"))
request_records = [json.loads(line) for f in request_files
                   for line in f.read_text().splitlines()]
request_roots = sorted((x for x in request_records if x["depth"] == 0),
                       key=lambda x: x["request"])
request_children = sorted((x for x in request_records if x["depth"] == 1),
                          key=lambda x: x["request"])
check("request traces identify child inference without prompts or reasoning",
      len(request_files) == 2 and len(request_records) == 5
      and request_dir.stat().st_mode & 0o777 == 0o700
      and all(f.stat().st_mode & 0o777 == 0o600 for f in request_files)
      and [x["request"] for x in request_roots] == [1, 2, 3]
      and [x["request"] for x in request_children] == [1, 2]
      and len({x["run_id"] for x in request_records}) == 1
      and len({x["task_id"] for x in request_records + records}) == 1
      and all(x["trigger"] == ("delegate" if x["depth"] else "user") for x in request_records + records)
      and request_roots[1]["stable_prefix_bytes"] > 0
      and all(x["prompt_cache_routed"] is False for x in request_records)
      and all("prompt_cache_key" not in body for body, _ in mock.requests)
      and all(x["parent_id"] == roots[1]["id"] for x in request_children)
      and all("parent_id" not in x and x["attempt"] == 1 and x["ok"]
              and x["head_ms"] <= x["first_event_ms"] <= x["first_content_ms"]
              <= x["finished_ms"] <= x["elapsed_ms"] and x["request_bytes"] > 0
              for x in request_roots)
      and not any(s in "".join(f.read_text() for f in request_files)
                  for s in ("trace-prompt-secret", "trace-reasoning-secret")),
      request_records)

timing_state = tmp / "request-timing-state"
def delayed_tool(handler):
    handler.connection.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    time.sleep(.04)
    handler.sse_head()
    handler.send_chunk(f"data: {json.dumps(chunk({}))}\n\n".encode())
    time.sleep(.04)
    for event in execute("c1", "printf 'ran\\n'")[:-1]:
        handler.send_chunk(f"data: {json.dumps(event)}\n\n".encode())
    time.sleep(.04)
    handler.send_chunk(f"data: {json.dumps(finish('tool_calls'))}\n\n".encode())
    usage = {"choices": [], "usage": {"prompt_tokens": 20,
             "completion_tokens": 5, "total_tokens": 25}}
    handler.send_chunk(f"data: {json.dumps(usage)}\n\n".encode())
    handler.send_chunk(b"data: [DONE]\n\n")
    handler.send_chunk(b"")
mock.reset([(400, "invalid request"), delayed_tool,
            (429, "slow down", {"retry-after-ms": "40"}), reply("Done.")])
r = run("-p", "go", environ={**env, "XDG_STATE_HOME": str(timing_state)})
timed = [json.loads(line) for f in (timing_state / "sairen/requests").glob("*.jsonl")
         for line in f.read_text().splitlines()]
timed.sort(key=lambda x: (x["request"], x["attempt"]))
check("request timing separates head, first content, generation and retries",
      r.returncode == 0 and len(timed) == 4
      and [(x["request"], x["attempt"], x.get("status"), x["ok"]) for x in timed]
          == [(1, 1, 400, False), (1, 2, 200, True),
              (2, 1, 429, False), (2, 2, 200, True)]
      and timed[1]["head_ms"] >= 30
      and timed[1]["first_event_ms"] < timed[1]["first_content_ms"]
      and timed[1]["first_content_ms"] - timed[1]["head_ms"] >= 30
      and timed[1]["finished_ms"] - timed[1]["first_content_ms"] >= 30
      and timed[1]["tokens"]["input"] == 20
      and timed[2]["retry_delay_ms"] >= 40
      and timed[3]["started_ms"] - timed[2]["started_ms"] - timed[2]["elapsed_ms"] >= 35
      and any(x["connection_reused"] for x in timed[1:]),
      (r.returncode, r.stderr, timed))

untraced = tmp / "trace-off"
mock.reset([execute("c1", "printf 'ran\\n'"), reply("Done.")])
r = run("-p", "go", environ={**traced, "SAIREN_TRACE": "0",
                             "XDG_STATE_HOME": str(untraced)})
check("SAIREN_TRACE=0 creates no state and doesn't ask for usage",
      r.returncode == 0 and not untraced.exists()
      and all("stream_options" not in q[0] for q in mock.requests),
      (r.returncode, r.stderr, mock.requests))

blocked = tmp / "trace-blocked"
blocked.write_text("not a directory")
mock.reset([execute("c1", "printf 'one\\n'"), execute("c2", "printf 'two\\n'"),
            reply("Done.")])
r = run("--json", "go", environ={**traced, "XDG_STATE_HOME": str(blocked)})
events = [json.loads(line) for line in r.stdout.splitlines()]
check("trace and usage storage failures warn once each and leave the run alone",
      r.returncode == 0 and r.stderr.count("tool trace not saved") == 1
      and r.stderr.count("request trace not saved") == 1
      and r.stderr.count("usage not saved") == 1
      and [m["content"] for m in mock.requests[2][0]["messages"]
           if m["role"] == "tool"] == ["one\n", "two\n"]
      and [e["type"] for e in events]
          == ["tool_start", "tool_end"] * 2 + ["text", "done"],
      (r.returncode, r.stderr, events))

# --- usage ------------------------------------------------------------------
# One record per completed response, including plain answers and children.
# Chat counts are cumulative, Anthropic cache counts sit outside its raw
# input, and missing counts remain missing rather than becoming zeroes.
# Avoid ./usage path completions in the terminal tests below.
usage_state = tmp / "state-usage"
usage_config = tmp / "broken-config-usage"
usage_config.mkdir()
(usage_config / "auth.json").write_text("not json")
usage_env = {**env, "XDG_STATE_HOME": str(usage_state),
             "SAIREN_CONFIG_DIR": str(usage_config)}

def usage_cli(*args, stdin=None):
    return subprocess.run([SAIREN, "usage", *args], cwd=tmp, env=usage_env,
                          input=stdin, capture_output=True, text=True, timeout=10)

mock.reset([])
r = usage_cli("--tokens", stdin="this isn't a prompt")
empty_json = json.loads(usage_cli("--json").stdout)
check("usage with no history is explicit, local and credential-free",
      r.returncode == 0 and "No usage recorded yet." in r.stdout
      and empty_json["periods"]["all_time"]["requests"] == 0
      and empty_json["models"] == [] and not mock.requests,
      (r.returncode, r.stdout, r.stderr, empty_json))

def chat_usage(prompt, completion, total, cached=None, written=None, reasoning=None):
    value = {"prompt_tokens": prompt, "completion_tokens": completion,
             "total_tokens": total}
    details = {}
    if cached is not None:
        details["cached_tokens"] = cached
    if written is not None:
        details["cache_write_tokens"] = written
    if details:
        value["prompt_tokens_details"] = details
    if reasoning is not None:
        value["completion_tokens_details"] = {"reasoning_tokens": reasoning}
    return {"choices": [], "usage": value}

mock.reset([
    [chat_usage(10, 2, 12)] + execute("c1", "m.agent 'child task'")
    + [chat_usage(100, 30, 130, cached=40, written=5, reasoning=7)],
    reply("child answer") + [chat_usage(50, 10, 60, cached=10)],
    reply("Done."),  # completed, but this provider response reports nothing
])
r = run("-p", "usage-prompt-secret", environ={**usage_env,
                                               "SAIREN_CONFIG_DIR": env["SAIREN_CONFIG_DIR"]})
check("chat usage is requested on every logical request",
      r.returncode == 0 and len(mock.requests) == 3
      and all(q[0]["stream_options"] == {"include_usage": True}
              for q in mock.requests),
      (r.returncode, r.stderr, mock.requests))

live_env = {**usage_env, "SAIREN_CONFIG_DIR": env["SAIREN_CONFIG_DIR"]}
mock.reset([[
    {"type": "message_start", "message": {"usage": {
        "input_tokens": 10, "cache_creation_input_tokens": 5,
        "cache_read_input_tokens": 40, "output_tokens": 1}}},
    {"type": "content_block_delta", "index": 0,
     "delta": {"type": "text_delta", "text": "Anthropic."}},
    {"type": "message_delta", "delta": {"stop_reason": "end_turn"},
     "usage": {"output_tokens": 30}},
    {"type": "message_stop"},
]])
r = run("--model", "claude-mock", "--protocol", "anthropic", "-p", "go",
        environ=live_env)
anthropic_request = mock.requests[0][0]
mock.reset([
    [{"type": "response.output_text.delta", "delta": "Responses."},
     {"type": "response.completed", "response": {"usage": {
         "input_tokens": 80, "input_tokens_details": {"cached_tokens": 60},
         "output_tokens": 20, "output_tokens_details": {"reasoning_tokens": 9},
         "total_tokens": 100}}}],
    [{"type": "response.output_text.delta", "delta": "Cut off."},
     {"type": "response.incomplete", "response": {"usage": {
         "input_tokens": 20, "output_tokens": 5, "total_tokens": 25}}}],
])
r2 = run("--model", "responses-mock", "--protocol", "responses", "-p", "go",
         environ=live_env)
r3 = run("--model", "responses-mock", "--protocol", "responses", "-p", "go",
         environ=live_env)
check("Anthropic and Responses don't get chat stream options",
      r.returncode == r2.returncode == r3.returncode == 0
      and "stream_options" not in anthropic_request
      and all("stream_options" not in q[0] for q in mock.requests),
      (r.stderr, r2.stderr, r3.stderr, mock.requests))

# Failed and unfinished responses may have cost something, but sairen has no
# completed provider record for either and mustn't invent one.
mock.reset([(401, "bad key"), [text("never finished")],
            [{"error": {"message": "mid-stream boom"}}]])
failures = [run("-p", "go", environ=live_env) for _ in range(3)]

usage_dir = usage_state / "sairen/usage"
now_ms = int(time.time() * 1000)
seeded = [
    {"version": 1, "timestamp_ms": now_ms - 2 * 86400000, "provider": "old",
     "model": "model", "tokens": {"input": 200, "output": 20, "total": 220}},
    {"version": 1, "timestamp_ms": now_ms - 8 * 86400000, "provider": "old",
     "model": "model", "tokens": {"input": 1000, "output": 100, "total": 1100}},
]
(usage_dir / "seeded.jsonl").write_text(
    "".join(json.dumps(x) + "\n" for x in seeded)
    + "not json\n" + '{"version":1,"timestamp_ms":')
usage_files = sorted(usage_dir.glob("*.jsonl"))
usage_text = "".join(f.read_text() for f in usage_files)
mock.reset([])
report = json.loads(usage_cli("--json", stdin="still not a prompt").stdout)
periods = report["periods"]
models = {(m["provider"], m["model"]): m for m in report["models"]}
check("usage totals every protocol and child exactly once, by period",
      [f.returncode for f in failures] == [1, 1, 1]
      and periods["last_24_hours"]["requests"] == 6
      and periods["last_24_hours"]["tokens"]["total"] == 400
      and periods["last_7_days"]["requests"] == 7
      and periods["last_7_days"]["tokens"]["total"] == 620
      and periods["all_time"]["requests"] == 8
      and periods["all_time"]["unreported_requests"] == 1
      and periods["all_time"]["tokens"] == {
          "input": 1505, "cache_read": 150, "cache_write": 10,
          "output": 215, "reasoning": 16, "total": 1720}
      and periods["all_time"]["reported_requests"] == {
          "input": 7, "cache_read": 4, "cache_write": 2,
          "output": 7, "reasoning": 2, "total": 7}
      and report["skipped_records"] == 2 and report["unreadable_files"] == 0
      and models[("custom", "mock-1")]["requests"] == 3
      and models[("custom", "mock-1")]["tokens"]["total"] == 190
      and models[("custom", "claude-mock")]["tokens"] == {
          "input": 55, "cache_read": 40, "cache_write": 5,
          "output": 30, "reasoning": None, "total": 85}
      and models[("custom", "responses-mock")]["requests"] == 2
      and models[("custom", "responses-mock")]["tokens"]["total"] == 125
      and not mock.requests,
      (failures, report))
check("usage files are private and carry no prompt or credential",
      usage_dir.stat().st_mode & 0o777 == 0o700
      and all(f.stat().st_mode & 0o777 == 0o600 for f in usage_files
              if f.name != "seeded.jsonl")
      and "usage-prompt-secret" not in usage_text
      and "must-not-leak" not in usage_text,
      usage_text)

limits = subprocess.run([SAIREN, "usage"], cwd=tmp, env={**env, "XDG_STATE_HOME": str(usage_state)},
                        capture_output=True, text=True, timeout=10)
check("usage defaults to plans even with recorded history",
      limits.returncode == 0 and limits.stdout.startswith("Plan limits\n")
      and "Token usage" not in limits.stdout and "custom/mock-1" not in limits.stdout, limits)
first_report = usage_cli("--tokens")
check("usage text marks lower bounds and repeated reads don't grow it",
      first_report.returncode == 0
      and first_report.stdout == usage_cli("--tokens").stdout
      and "1,505+" in first_report.stdout
      and "custom/mock-1" in first_report.stdout
      and "1 of 8 requests reported no token counts" in first_report.stdout
      and "Skipped 2 incomplete or malformed" in first_report.stdout
      and "not a provider's remaining quota" in first_report.stdout,
      first_report.stdout)
bad = usage_cli("extra")
bad_flag = usage_cli("--bogus")
help_run = subprocess.run([SAIREN, "--help"], cwd=tmp, env=live_env,
                          capture_output=True, text=True, timeout=10)
check("usage rejects arguments before work and appears in help",
      bad.returncode == bad_flag.returncode == 2
      and "unexpected argument extra" in bad.stderr
      and "unexpected argument --bogus" in bad_flag.stderr
      and "cin usage [--tokens] [--plans] [--json]" in help_run.stdout and not mock.requests,
      (bad, bad_flag, help_run.stdout))

# A strict endpoint needn't name the optional field it rejected. The same
# logical request succeeds without it, later tool turns and the child
# process don't probe again, and counts the endpoint volunteers still count.
strict_state = tmp / "state-strict-usage"
strict_env = {**live_env, "XDG_STATE_HOME": str(strict_state)}
mock.reset([
    (400, "invalid request"),
    execute("c1", "m.agent 'child task'") + [chat_usage(20, 5, 25)],
    reply("child answer") + [chat_usage(10, 2, 12)],
    reply("Strict done."),
])
r = run("-p", "go", environ=strict_env)
strict_usage = subprocess.run(
    [SAIREN, "usage", "--json"], cwd=tmp, env=strict_env,
    capture_output=True, text=True, timeout=10)
check("a strict chat endpoint loses stream options, not the run",
      r.returncode == 0 and "Strict done." in r.stdout
      and len(mock.requests) == 4
      and mock.requests[0][0]["stream_options"] == {"include_usage": True}
      and all("stream_options" not in q[0] for q in mock.requests[1:])
      and json.loads(strict_usage.stdout)["periods"]["all_time"]["requests"] == 3
      and json.loads(strict_usage.stdout)["periods"]["all_time"]["tokens"]["total"] == 37,
      (r.returncode, r.stdout, r.stderr, mock.requests, strict_usage.stdout))
mock.reset([(422, "additional properties aren't allowed"), reply("422 done.")])
r = run("-p", "go", environ=strict_env)
check("422 validation failures get the same usage fallback",
      r.returncode == 0 and len(mock.requests) == 2
      and "stream_options" not in mock.requests[1][0], (r.stderr, mock.requests))
mock.reset([(401, "bad key")])
r = run("-p", "go", environ=strict_env)
check("authentication failures aren't retried as usage problems",
      r.returncode == 1 and len(mock.requests) == 1, (r.stderr, mock.requests))

# --- rate limits ------------------------------------------------------------
mock.reset([(429, "slow down", {"Retry-After": "1"}), (529, "busy", {"retry-after-ms": "50"}), reply("Made it.")])
start = time.time()
r = run("-p", "go")
check("rate limits and overloads are retried after the requested wait",
      r.returncode == 0 and r.stdout.strip() == "Made it." and time.time() - start >= 1
      and len(mock.requests) == 3 and mock.requests[0][0] == mock.requests[2][0]
      and "Rate limited (HTTP 429), retrying in" in r.stderr
      and "Provider overloaded (HTTP 529)" in r.stderr, (r, mock.requests))
for name, step, extra in [
    ("a wait past the budget fails at once", (429, "daily limit", {"Retry-After": "3600"}), {}),
    ("an exhausted quota isn't retried", (429, "insufficient_quota"), {}),
    ("SAIREN_RETRIES=0 turns retries off", (429, "slow down", {"Retry-After": "1"}), {"SAIREN_RETRIES": "0"}),
]:
    mock.reset([step, reply("too late")])
    r = run("-p", "go", environ=dict(env, **extra))
    check(name, r.returncode == 1 and len(mock.requests) == 1 and "HTTP 429: " + step[1] in r.stderr, r)
mock.reset([(429, "slow down", {"retry-after-ms": "20"})] * 3)
r = run("--json", "go", environ=dict(env, SAIREN_RETRIES="2"))
check("exhausted retries report the last error with its status",
      r.returncode == 1 and len(mock.requests) == 3 and json.loads(r.stdout)["status"] == 429, r)
mock.reset([execute("c1", "m.agent 'child'"), (429, "slow down", {"retry-after-ms": "50"}),
            reply("child answer"), reply("Done.")])
r = run("-p", "delegate")
check("a subagent's retry stays out of the parent's context",
      r.returncode == 0 and mock.requests[3][0]["messages"][3]["content"] == "child answer\n", (r, mock.requests))
mock.reset([(429, "slow down", {"Retry-After": "30"})])
proc = subprocess.Popen(base + ["-p", "go"], cwd=tmp, env=env, stdin=subprocess.DEVNULL,
                        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
line = proc.stderr.readline()
start = time.time()
proc.send_signal(signal.SIGINT)
proc.communicate(timeout=5)
check("SIGINT cancels a retry wait promptly",
      proc.returncode == 130 and time.time() - start < 2 and "retrying in" in line, (proc.returncode, line))

# --- harness arms -----------------------------------------------------------
# A keeps the sparse error. B reaches a child and its tool worker through
# the inherited environment, and the stats side channel counts both agents.
(tmp / "timeout.txt").write_text(
    "fn initialize() {\n    timeout = 30;\n}\nfn reconnect() {\n    timeout = 30;\n}\n")
ambiguous = ("edit", {"path": "timeout.txt", "old": "timeout = 30;", "new": "timeout = 5;"})
mock.reset([call_tool("c1", ambiguous[0], **ambiguous[1]), reply("Seen.")])
r = run("-p", "change reconnect", environ={**env, "SAIREN_HARNESS": "a",
                                             "SAIREN_STATS_DIR": str(tmp / "stats-a")})
stats_a = [json.loads(f.read_text()) for f in (tmp / "stats-a").glob("*.json")]
check("arm A keeps the current prompt and sparse edit error",
      r.returncode == 0
      and "next decision" not in mock.requests[0][0]["messages"][0]["content"]
      and "initialize" not in mock.requests[1][0]["messages"][3]["content"]
      and stats_a == [{"depth": 0, "model_requests": 2, "tool_calls": 1,
                       "execute_calls": 0, "search_calls": 0, "tool_failures": 1}],
      (r.returncode, r.stderr, mock.requests, stats_a))

mock.reset([execute("c1", "m.agent 'child task'"),
            call_tool("c2", ambiguous[0], **ambiguous[1]), reply("child seen"), reply("Done.")])
r = run("-p", "change reconnect", environ={**env, "SAIREN_HARNESS": "b",
                                             "SAIREN_STATS_DIR": str(tmp / "stats-b")})
stats_b = [json.loads(f.read_text()) for f in (tmp / "stats-b").glob("*.json")]
prompts = [mock.requests[i][0]["messages"][0]["content"] for i in (0, 1)]
check("arm B contracts and edit context reach child agents, with all requests counted",
      r.returncode == 0
      and all("next decision" in p and "not a resumable pause" in p for p in prompts)
      and "initialize" in mock.requests[2][0]["messages"][3]["content"]
      and "reconnect" in mock.requests[2][0]["messages"][3]["content"]
      and {s["depth"] for s in stats_b} == {0, 1}
      and sum(s["model_requests"] for s in stats_b) == 4
      and sum(s["tool_calls"] for s in stats_b) == 2
      and sum(s["tool_failures"] for s in stats_b) == 1
      and "timeout = 5" not in (tmp / "timeout.txt").read_text(),
      (r.returncode, r.stderr, mock.requests, stats_b))

# Each named candidate starts from A and exposes only its own interface.
(tmp / "aaa_explore.py").write_text("EXPLORE_MARKER = 41\n")
(tmp / ".env").write_text("TOKEN=explore-secret\n")
mock.reset([reply("Seen.")])
r = run("-p", "inspect the marker", environ={**env, "SAIREN_HARNESS": "explore"})
messages = mock.requests[0][0]["messages"]
check("explore adds a bounded project snapshot to the first request only as data",
      r.returncode == 0 and "inspect the marker" in messages[1]["content"]
      and "EXPLORE_MARKER" in messages[1]["content"]
      and "explore-secret" not in json.dumps(messages)
      and "m.replace" not in messages[0]["content"]
      and "m.check" not in messages[0]["content"]
      and "next decision" not in messages[0]["content"],
      (r.returncode, r.stderr, messages))

(tmp / "replace.txt").write_text("alpha\nbeta\ngamma\n")
mock.reset([execute("c1", """if m.replace replace.txt <<'EDIT'
beta
EDIT
then exit 9
fi
m.replace replace.txt <<'EDIT'
beta
gamma
=== cinnamon new ===
B
G
EDIT
"""), reply("Done.")])
r = run("-p", "replace the block", environ={**env, "SAIREN_HARNESS": "edit"})
check("edit accepts one heredoc for an exact multiline replacement",
      r.returncode == 0 and (tmp / "replace.txt").read_text() == "alpha\nB\nG\n"
      and "m.replace PATH" in mock.requests[0][0]["messages"][0]["content"]
      and "m.check" not in mock.requests[0][0]["messages"][0]["content"],
      (r.returncode, r.stderr, mock.requests))

# One patch body works directly and in a shell batch that checks the result.
patch_path = tmp / "patch variant.txt"
original = "first\nsecond\nthird\n"
patch_path.write_text(original)
anchors = subprocess.run([SAIREN, "--sairen-tool", "read", "--hash", patch_path.name],
                         cwd=tmp, env=env, capture_output=True, text=True, timeout=10, check=True)
first, _, last = re.findall(r"^(\d+#[0-9a-f]{4})\|", anchors.stdout, re.M)
patch_body = f"@ {first}-{last}\nafter\n"
patch_script = f"""m.patch_file '{patch_path.name}' <<'PATCH'
{patch_body}PATCH
m.verify patch-check grep -qx after '{patch_path.name}'
"""
patch_state = tmp / "patch-variant-state"
patch_env = {**env, "SAIREN_HARNESS": "sread_tool", "XDG_STATE_HOME": str(patch_state)}
mock.reset([
    tool_call("direct-patch", "patch_file", json.dumps({"path": patch_path.name, "patch": patch_body})),
    reply("Patched directly."),
])
r = run("-p", "patch it directly", environ=patch_env)
check("native patch accepts an endpoint-checked range",
      r.returncode == 0 and patch_path.read_text() == "after\n", (r.returncode, r.stderr))
patch_path.write_text(original)
mock.reset([execute("batched-patch", patch_script), reply("Patched and checked.")])
r = run("-p", "patch and verify together", environ=patch_env)
check("m.patch_file and m.verify finish in one execute call",
      r.returncode == 0 and patch_path.read_text() == "after\n" and len(mock.requests) == 2,
      (r.returncode, r.stderr))
patch_path.write_text(original.replace("first", "stale"))
mock.reset([execute("stale-patch", patch_script), reply("Stale anchor.")])
r = run("-p", "try a stale patch", environ=patch_env)
patch_traces = {record["call_id"]: record for path in (patch_state / "sairen/traces").glob("*.jsonl")
                for record in map(json.loads, path.read_text().splitlines())}
check("stale m.patch_file stops before verification and does not write",
      r.returncode == 0 and patch_path.read_text() == "stale\nsecond\nthird\n"
      and not patch_traces["stale-patch"]["ok"]
      and "anchor mismatch" in patch_traces["stale-patch"]["output"]
      and not patch_traces["stale-patch"].get("checks")
      and not patch_traces["stale-patch"].get("edited_files"), patch_traces)
check("direct and batched patch both record the edited file; only the batch records verification",
      patch_traces["direct-patch"]["edited_files"] == [patch_path.name]
      and not patch_traces["direct-patch"].get("checks")
      and patch_traces["batched-patch"]["ok"]
      and patch_traces["batched-patch"]["edited_files"] == [patch_path.name]
      and patch_traces["batched-patch"]["checks"] == ["patch-check:exit=0"], patch_traces)
no_patch = subprocess.run([SAIREN, "--sairen-tool", "patch_file", patch_path.name],
                          cwd=tmp, env={**env, "SAIREN_HARNESS": "a"}, input=patch_body,
                          capture_output=True, text=True, timeout=10)
check("the default harness cannot invoke the experimental patch worker",
      no_patch.returncode == 1 and "only available in the sread_tool experiment" in no_patch.stderr,
      no_patch.stderr)

(tmp / "tests").mkdir(exist_ok=True)
(tmp / "tests/test_variant.py").write_text(
    "import unittest\nclass T(unittest.TestCase):\n    def test_ok(self): self.assertTrue(True)\n")
mock.reset([execute("c1", "cd tests && m.check"), reply("Checked.")])
r = run("-p", "check it", environ={**env, "SAIREN_HARNESS": "verify"})
check("verify runs the conventional suite from the original directory",
      r.returncode == 0
      and "m.check" in mock.requests[0][0]["messages"][0]["content"]
      and "m.replace" not in mock.requests[0][0]["messages"][0]["content"]
      and "python3 -m unittest discover -s tests -v" in mock.requests[1][0]["messages"][3]["content"]
      and "OK" in mock.requests[1][0]["messages"][3]["content"],
      (r.returncode, r.stderr, mock.requests))
(tmp / "tests/test_variant.py").write_text(
    "import unittest\nclass T(unittest.TestCase):\n    def test_bad(self): self.assertTrue(False)\n")
mock.reset([execute("c1", "m.check"), reply("Failed as expected.")])
r = run("-p", "check it", environ={**env, "SAIREN_HARNESS": "verify"})
check("verify returns a failing suite to the model",
      r.returncode == 0 and "FAILED" in mock.requests[1][0]["messages"][3]["content"],
      (r.returncode, r.stderr, mock.requests))

(tmp / "quant-demo/src").mkdir(parents=True)
(tmp / "quant-demo/src/auth.py").write_text(
    "def refresh_session_token(credential):\n    return rotate(credential)\n")
(tmp / "quant-demo/src/logs.py").write_text(
    "def rotate_logs():\n    return archive()\n")
(tmp / "quant-demo/credentials.json").write_text('{"refresh": "hunter2"}\n')
mock.reset([execute("c1", "cd quant-demo && m.find -k 2 'refresh session token' "
                          "'rotate logs archive'"), reply("Found.")])
r = run("-p", "where do tokens refresh", environ={**env, "SAIREN_HARNESS": "quant"})
found = mock.requests[1][0]["messages"][3]["content"]
check("quant answers every query from one index build",
      r.returncode == 0
      and "m.find [-k N]" in mock.requests[0][0]["messages"][0]["content"]
      and "m.grep" not in mock.requests[0][0]["messages"][0]["content"]
      and found.count("[quant: ") == 1
      and found.startswith('Find "refresh session token"\n  0.')
      and "  src/auth.py:1  refresh_session_token\n" in found
      and 'Find "rotate logs archive"\n  0.' in found
      and "  src/logs.py:1  rotate_logs\n" in found
      and "def refresh_session_token" not in found
      and "hunter2" not in found,
      (r.returncode, r.stderr, mock.requests))
mock.reset([execute("c1", "declare -F m.find || echo no-find\n"
                          "\"$__sairen_exe\" --sairen-tool find token || true"),
            reply("Seen.")])
r = run("-p", "look around", environ={**env, "SAIREN_HARNESS": "a"})
check("arm A has no m.find and can't reach the index directly",
      r.returncode == 0
      and "m.find" not in mock.requests[0][0]["messages"][0]["content"]
      and "no-find" in mock.requests[1][0]["messages"][3]["content"]
      and "only available in the quant experiment"
      in mock.requests[1][0]["messages"][3]["content"],
      (r.returncode, r.stderr, mock.requests))

project = tmp / "fast-grep"
(project / "frontend/src/views/Adopt/start").mkdir(parents=True)
(project / "sub").mkdir()
(project / "frontend/src/views/Adopt/start/CommunityGlobe.tsx").write_text(
    "\n".join([*(f"line {i}" for i in range(1, 20)), "scrollIntoView()",
               *(f"line {i}" for i in range(21, 45)), "scrollIntoView()"]))
(project / "other.txt").write_text("hit\n-n literal\n-removed\na.b\naxb\na\nb\nhit\n")
(project / "empty.txt").write_text("")
(project / "sub/nested.txt").write_text("hit\n")
(project / "binary.bin").write_bytes(b"hit\0x\n")
(project / "invalid.txt").write_bytes(b"hit\xff\n")
(project / "large.txt").write_bytes(b"x\n" * 70000 + b"hit\n")
(project / "many.txt").write_text("hit\n" * 20000)
(project / "unicode.txt").write_text("hit — café\nſit\nıtem\nKelvin\n", encoding="utf-8")
(project / "bin").mkdir()
(project / "bin/grep").write_text("#!/bin/sh\nprintf 'wrapper grep\\n'\n")
(project / "bin/grep").chmod(0o755)
mock.reset([execute("c1", """cd fast-grep
declare -F grep >/dev/null
same_grep() {
  local label=$1; shift
  local expected=0 actual=0
  command grep "$@" >expected.out 2>expected.err || expected=$?
  grep "$@" >actual.out 2>actual.err || actual=$?
  if (( actual != expected )) || ! cmp -s expected.out actual.out || ! cmp -s expected.err actual.err; then
    printf 'grep mismatch: %s (status %s vs %s)\\n' "$label" "$actual" "$expected" >&2
    diff -u expected.out actual.out >&2 || true
    diff -u expected.err actual.err >&2 || true
    return 1
  fi
}
source=frontend/src/views/Adopt/start/CommunityGlobe.tsx
pattern=scrollIntoView
same_grep example -n "$pattern" -B12 -A5 "$source"
same_grep context-zero -C0 hit other.txt
same_grep context-A-then-C -A0 -C2 hit other.txt
same_grep context-C-then-A -C2 -A0 hit other.txt
same_grep context-B-then-C -B0 -C2 hit other.txt
same_grep context-C-then-B -C2 -B0 hit other.txt
same_grep miss absent other.txt
same_grep empty-pattern '' other.txt
same_grep empty-file hit empty.txt
same_grep fixed -Fn a.b other.txt
same_grep dash-pattern -- -n other.txt
same_grep quiet -q hit other.txt
same_grep quiet-miss -q absent other.txt
same_grep count -c hit other.txt
same_grep count-empty -c hit empty.txt
same_grep count-context -c -B2 hit other.txt
same_grep list -l hit other.txt
same_grep list-missing -L absent other.txt
same_grep list-last-wins -l -L hit other.txt
same_grep quiet-beats-count -q -c hit other.txt
same_grep regex '^-' other.txt
same_grep ignore-case -in HIT other.txt
same_grep ignore-case-unicode -in HIT unicode.txt
same_grep ignore-case-long-s -in sit unicode.txt
same_grep ignore-case-dotless-i -in item unicode.txt
same_grep ignore-case-kelvin -in kelvin unicode.txt
same_grep anchor-start -n '^hit' other.txt
same_grep anchor-end -n 'hit$' other.txt
same_grep anchor-both -n '^hit$' other.txt
same_grep anchor-miss '^hitx$' other.txt
same_grep anchored-context -n -B1 '^hit' other.txt
same_grep invert -vn hit other.txt
same_grep invert-context -v -B1 hit other.txt
same_grep invert-count -vc hit other.txt
same_grep invert-all-miss -v absent other.txt
same_grep empty-anchor '^$' other.txt
same_grep recursive -r hit sub
same_grep multiple hit other.txt sub/nested.txt
same_grep missing hit missing.txt
same_grep directory hit sub
same_grep binary hit binary.bin
same_grep invalid hit invalid.txt
same_grep large hit large.txt
same_grep unknown --definitely-not-an-option hit other.txt
same_grep bad-context -A many hit other.txt
printf 'diff\\n-removed\\n+added\\n' | command grep '^-' >expected.out 2>expected.err
printf 'diff\\n-removed\\n+added\\n' | grep '^-' >actual.out 2>actual.err
cmp expected.out actual.out && cmp expected.err actual.err
printf 'x\\n' | grep absent || true
status=0; grep absent other.txt >redirect.out || status=$?; (( status == 1 ))
grep hit many.txt | head -1 >/dev/null
mkfifo fifo; printf 'hit\\n' >fifo & grep hit fifo >/dev/null
status=0; grep hit other.txt >/dev/full 2>actual.err || status=$?; (( status == 2 ))
command grep hit other.txt >/dev/full 2>expected.err || true
cmp expected.err actual.err
"$(type -P grep)" -n hit other.txt >/dev/null
[[ $(PATH="$PWD/bin:$PATH" grep hit other.txt) == 'wrapper grep' ]]
(exec grep -n hit other.txt) >/dev/null
(set -x; grep hit other.txt >/dev/null) 2>trace.out
if command grep -q __sairen_grep trace.out; then exit 9; fi
m.parallel <<'JOBS'
grep -n hit other.txt
---
printf -- '-removed\\n' | grep '^-'
JOBS
printf 'fast grep parity\\n'
"""), reply("Grepped.")])
r = run("-p", "search it", environ={**env, "LC_ALL": "C.UTF-8"})
check("plain grep matches system grep through execute without a prompt hint",
      r.returncode == 0
      and "fast grep parity" in mock.requests[1][0]["messages"][3]["content"]
      and "-removed" in mock.requests[1][0]["messages"][3]["content"]
      and "fast_grep" not in mock.requests[0][0]["messages"][0]["content"],
      (r.returncode, r.stderr, mock.requests))

# Literal pipelines use one supervised child. A declined later stage must
# discard the earlier output before Bash replays the original batch.
for script, expected in [
    ("grep -n hit fast-grep/other.txt | head -1", "1:hit\n"),
    ("grep absent fast-grep/other.txt | wc -l\ncat fast-grep/other.txt", "0\n[exited with code 1]"),
    ("head -1 fast-grep/other.txt\ngrep hit fast-grep/large.txt", "hit\nhit\n"),
]:
    mock.reset([execute("c1", script), reply("Inspected.")])
    r = run("-p", "inspect", environ={**env, "LC_ALL": "C.UTF-8"})
    result = mock.requests[1][0]["messages"][3]["content"]
    check("literal pipeline: " + script.splitlines()[0],
          r.returncode == 0 and result.strip() == expected.strip(), (r.returncode, result))

(tmp / "bash-env").write_text("grep() { printf 'custom grep\\n'; }\n")
mock.reset([execute("c1", "grep anything"), reply("Custom.")])
r = run("-p", "search it", environ={**env, "BASH_ENV": str(tmp / "bash-env")})
check("a grep function from the environment wins over the built-in one",
      r.returncode == 0 and "custom grep" in mock.requests[1][0]["messages"][3]["content"],
      (r.returncode, r.stderr, mock.requests))

mock.reset([execute("c1", "if type m.check >/dev/null 2>&1 || type m.replace >/dev/null 2>&1; then exit 9; fi\nprintf isolated"), reply("A.")])
r = run("-p", "go", environ={**env, "SAIREN_HARNESS": "a"})
check("arm A exposes neither candidate helper",
      r.returncode == 0 and "isolated" in mock.requests[1][0]["messages"][3]["content"],
      (r.returncode, r.stderr, mock.requests))

mock.reset([])
r = run("-p", "go", environ={**env, "SAIREN_HARNESS": "c"})
check("an unknown harness arm is a usage error before any request",
      r.returncode == 2 and "SAIREN_HARNESS must be a, b, explore, edit, or verify" in r.stderr
      and not mock.requests, (r.returncode, r.stderr, mock.requests))

# --- provider failures -------------------------------------------------------
mock.reset([(401, "bad key, friend")])
r = run("-p", "go")
check("401 exits 1 with the server message",
      r.returncode == 1 and "HTTP 401: bad key, friend" in r.stderr, (r.returncode, r.stderr))

mock.reset([[text("truncated with no finish")]])
r = run("-p", "go")
check("stream without a finish reason is an error", r.returncode == 1, r.stderr)

mock.reset([[{"error": {"message": "mid-stream boom"}}]])
r = run("--json", "go")
check("in-stream error object exits 1",
      r.returncode == 1 and json.loads(r.stdout)["message"] == "mid-stream boom", r.stdout)

# --- SIGINT during a stream ---------------------------------------------------
mock.reset([slow_stream])
proc = subprocess.Popen(base + ["-p", "go"], cwd=tmp, env=env,
                        stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
time.sleep(0.5)
start = time.time()
proc.send_signal(signal.SIGINT)
out, err = proc.communicate(timeout=5)
check("headless SIGINT exits 130 promptly",
      proc.returncode == 130 and time.time() - start < 2 and "partial-" in out,
      (proc.returncode, time.time() - start, out, err))

# --- interactive ---------------------------------------------------------------
mock.reset([
    reply("Hello there."),                       # edited first prompt
    reply("Pasted."),                            # bracketed paste
    slow_stream,                                 # cancelled mid-stream
    reply("Recovered after cancel."),            # history still valid
    execute("c1", "sleep 30"),                  # cancelled tool
    reply("Tool cancel recovered."),
    reply("Path kept."),                         # a path is still a prompt
    reply("Multiline kept."),                    # pasted /new block is a prompt
    delayed("Clear kept context.", 0.5),         # ./new queues during this turn
    reply("Fresh one."),
    reply("Fresh two."),
])
master, slave = pty.openpty()
fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 40, 0, 0))
def spawn_tty(fd, argv=base, environ=None):
    def claim():
        os.setsid()
        fcntl.ioctl(fd, termios.TIOCSCTTY, 0)
    # Keep headless leak-check sentinels out of interactive catalog warmup:
    # neither of these environment keys has a mock endpoint attached.
    child_env = (env if environ is None else environ).copy()
    for key, sentinel in (("GROQ_API_KEY", "must-not-leak"), ("META_API_KEY", "must-not-bill")):
        if child_env.get(key) == sentinel:
            del child_env[key]
    return subprocess.Popen(argv, cwd=tmp, env=child_env,
                            stdin=fd, stdout=fd, stderr=fd, preexec_fn=claim)


def folder_trust(action, environ=env, cwd=tmp):
    return subprocess.check_output([SAIREN, "settings", "trust", action], cwd=cwd, env=environ, text=True)


proc = spawn_tty(slave, base + ["do not send"])
buf = b""


def read_until(needle, timeout=8):
    global buf
    deadline = time.time() + timeout
    while needle.encode() not in buf:
        if time.time() > deadline:
            raise AssertionError(f"timed out waiting for {needle!r}; got {buf[-500:]!r}")
        ready, _, _ = select.select([master], [], [], 0.1)
        if ready:
            buf += os.read(master, 65536)
    at = buf.index(needle.encode()) + len(needle)
    seen, buf = buf[:at], buf[at:]
    return seen


def collect(seconds):
    global buf
    deadline = time.time() + seconds
    while time.time() < deadline:
        ready, _, _ = select.select([master], [], [], .05)
        if ready:
            buf += os.read(master, 65536)
    seen, buf = buf, b""
    return seen


def wait_requests(count):
    # Bytes on the socket aren't a recorded request yet. Without this,
    # Ctrl-C can win the race and leave the mock's delayed step queued
    # for the next prompt.
    deadline = time.time() + 8
    while len(mock.requests) < count:
        if time.time() > deadline:
            raise AssertionError(f"timed out waiting for {count} requests; got {len(mock.requests)}")
        time.sleep(.01)


def send(data):
    os.write(master, data.encode() if isinstance(data, str) else data)


question = read_until("Esc Quit")
send("\r")
check("folder trust defaults to exit before sending the initial prompt",
      str(tmp.resolve()).encode() in question and "› Exit".encode() in question
      and proc.wait(timeout=5) == 1
      and not mock.requests and not folder_trust("list"), question)
folder_trust("add")
folder_trust("remove")
# ./model requires a saved endpoint, not just the current session's flags.
picker_config = tmp / "picker-config"
picker_config.mkdir()
(picker_config / "settings.json").write_text(json.dumps({"base_url": mock.url, "model": "mock-1"}))
picker_env = {**env, "SAIREN_CONFIG_DIR": str(picker_config)}
proc = spawn_tty(slave, environ=picker_env)
os.close(slave)
read_until("Esc Quit")
send(b"\x1b[A")
read_until("› Trust and remember")
send("\r")
startup = read_until("Ask cinnamon…")
check("approval remembers the exact folder", folder_trust("list", picker_env).splitlines() == [str(tmp.resolve())])
folder_trust("add")  # Subsequent terminal cases use the default test config.
collect(.1)                          # a read can end partway through a frame
# Nobody has typed anything, so anything the terminal sends now is the
# idle screen failing to hold still.
animated = b""
deadline = time.time() + .45
while time.time() < deadline:
    ready, _, _ = select.select([master], [], [], .05)
    if ready: animated += os.read(master, 65536)
check("interactive startup clears before a composer that holds still",
      startup.index(b"\x1b[H\x1b[2J") < startup.index(b"Ask cinnamon")
      and b"\x1b[3J" not in startup and not animated,
      (startup, animated))
send("asd")
read_until("asd")
send(b"\x03")
cleared = read_until("Ask cinnamon…")
check("Ctrl-C clears the draft without echoing it into scrollback", b"asd" not in cleared, cleared)
send("hellp\x7fo\r")                 # backspace before submitting
read_until("Hello there.")
check("pty editing", mock.requests[0][0]["messages"][1]["content"] == "hello")

send("\x1b[200~a pasted prompt long enough to wrap several times\nwith a second line\x1b[201~\r")
read_until("Pasted.")
check("bracketed paste keeps newlines",
      "long enough to wrap several times\nwith a second line"
      in mock.requests[1][0]["messages"][-1]["content"])

send("slow please\r")
read_until("partial-")
send(b"\x03")                        # Ctrl-C during the stream
read_until("interrupted")
send("again\r")
read_until("Recovered after cancel.")
history = mock.requests[3][0]["messages"]
check("cancelled stream leaves valid history",
      "partial-\n[interrupted" in history[-2]["content"], history[-2])

send("sleep please\r")
read_until("sleep 30")
start = time.time()
send(b"\x1b")                        # Esc during bash
read_until("interrupted")
check("script cancel is prompt", time.time() - start < 3, time.time() - start)
send("still alive?\r")
read_until("Tool cancel recovered.")
history = mock.requests[5][0]["messages"]
check("cancelled tool still gets a result",
      history[-2]["role"] == "tool" and "interrupted" in history[-2]["content"], history[-2])

send("/help\r")
seen = read_until("Type ./ or ../ for paths")
send("./model\r")
model_panel = read_until("session custom/mock-1") + collect(.2)
send(b"\x1b")                              # the picker is the first page, so Esc closes it
read_until("Ask cinnamon…")
send("/new please\r")
read_until("Usage: /new")
send("/comamnd\r")
read_until("Unknown command: /comamnd")
read_until("Type /help to list commands.")
check("/help, ./model, bad usage and unknown commands stay local",
      # At 40 columns the loading footer clips the Tab hint. Check the tabs themselves.
      len(mock.requests) == 6 and all(tab in model_panel for tab in (b"LLM", b"Decision", b"Roles"))
      and all(s in seen for s in (b"Start a fresh conversation", b"Clear screen",
                                  b"Pick a model and edit", b"Logins, theme and token",
                                  b"Show what fills the", b"for roles) and searches settings",
                                  b"List commands",
                                  b"Exit cinnamon (also /quit)")), seen)

send("/tmp/file\r")
read_until("Path kept.")
send("\x1b[200~/new\nplease explain\x1b[201~\r")
read_until("Multiline kept.")
send("/clear\r")
read_until("\x1b[H\x1b[2J")
send("after clear\r")
time.sleep(0.1)
send(" ./new \r")                    # waits for the running turn, then resets
read_until("Clear kept context.")
read_until("\x1b[H\x1b[2J")          # /new clears back to the composer
read_until("Ask cinnamon…")
check("paths, pasted commands and /clear keep context",
      mock.requests[6][0]["messages"][-1]["content"] == "/tmp/file"
      and mock.requests[7][0]["messages"][-1]["content"] == "/new\nplease explain"
      and all(any(m.get("content") == "hello" for m in mock.requests[i][0]["messages"])
              for i in (6, 7, 8))
      and len(mock.requests) == 9)

send("./wat fresh one\r")            # not a command, so a path in a prompt
read_until("Fresh one.")
send("/new\r")
read_until("\x1b[H\x1b[2J")          # /new clears back to the composer
read_until("Ask cinnamon…")
send("/new\r")                       # resetting an empty conversation is fine
read_until("\x1b[H\x1b[2J")          # /new clears back to the composer
read_until("Ask cinnamon…")
send("fresh two\r")
read_until("Fresh two.")
first, fresh = mock.requests[0][0], mock.requests[10][0]
check("./new and /new keep only the system prefix",
      mock.requests[9][0]["messages"][1:] == [{"role": "user", "content": "./wat fresh one"}]
      and fresh["messages"] == [first["messages"][0],
                                {"role": "user", "content": "fresh two"}]
      and fresh["model"] == first["model"] and fresh["tools"] == first["tools"],
      fresh["messages"])

send("/help\r")
read_until("Type ./ or ../ for paths")
send("\x1b[A")                       # Up recalls the prompt, not the command
read_until("fresh two")
send(b"\x03")                        # clear the line
send("./quit\r")
check("./quit exits 0", proc.wait(timeout=5) == 0)

# Ctrl-V attaches the clipboard's image; the tools are stand-ins.
clip = tmp / "clip"
clip.mkdir()
png = b"\x89PNG\r\n\x1a\n" + b"\0" * 32
(clip / "image.png").write_bytes(png)
(clip / "wl-paste").write_text(f"""#!/bin/sh
case "$*" in
  *--list-types*) cat {clip}/types ;;
  *image/png*) cat {clip}/image.png ;;
  *) exit 1 ;;
esac
""")
(clip / "wl-paste").chmod(0o755)
(clip / "types").write_text("text/plain\n")
mock.reset([reply("Saw it.")])
master, slave = pty.openpty()
fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))
proc = spawn_tty(slave, environ={**env, "PATH": f"{clip}:{env['PATH']}", "WAYLAND_DISPLAY": "wayland-test", "DISPLAY": ""})
os.close(slave)
buf = b""
read_until("Ask cinnamon…")
send(b"\x16")
read_until("No supported image in the clipboard")
(clip / "types").write_text("text/html\nimage/png\n")
send(b"what is \x16")
read_until("\uf03e")
send("?\r")
read_until("Saw it.")
content = mock.requests[0][0]["messages"][-1]["content"]
check("Ctrl-V sends the clipboard image with the prompt",
      content[0] == {"type": "image_url", "image_url": {
          "url": "data:image/png;base64," + base64.b64encode(png).decode()}}
      and re.fullmatch(r"what is \[Image [0-9a-f]{16}\.png\]\?", content[1]["text"]), content)
send("/exit\r")
check("image session exits 0", proc.wait(timeout=5) == 0)

# `.` continues and `!` runs Bash; only `.` costs a request.
mock.reset([(404, "boom"), reply("Resent fine."), reply("Continued fine."),
            delayed("Slow done.", 0.5)])
master, slave = pty.openpty()
fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))
proc = spawn_tty(slave)
os.close(slave)
buf = b""
read_until("Ask cinnamon…")
send(".\r")
read_until("Nothing to continue yet.")
send("!\r")
read_until("Usage: !command")
send("!")
read_until("Bash mode")
send("echo out-$((40+2)); echo err-$((40+3)) >&2; exit 3\r")
read_until("out-42")
read_until("err-43")
read_until("[exited with code 3]")
check("! runs Bash without a request", len(mock.requests) == 0, mock.requests)
start = time.time()
send("!echo up-$((1+1)); sleep 30\r")
read_until("Running")
time.sleep(0.3)
send(b"\x03")
read_until("[interrupted by the user]")
check("Ctrl-C cancels a ! command", time.time() - start < 5)
time.sleep(2.1)                      # leave the double Ctrl-C window
send("look at that\r")
read_until("boom", timeout=30)
collect(.3)
failed_count = len(mock.requests)
send(".\r")
read_until("Resent fine.")
sent = mock.requests[-1][0]["messages"]
check(". resends a prompt that failed, and ! output is in context",
      sent[-1] == {"role": "user", "content": "look at that"}
      and "out-42\nerr-43\n[exited with code 3]" in sent[1]["content"]
      and "up-2" in sent[2]["content"] and len(sent) == 4, sent)
send(".\r")
read_until("Continued fine.")
check(". continues the conversation",
      mock.requests[-1][0]["messages"][-1] == {"role": "user", "content": "continue"}
      and len(mock.requests) == failed_count + 2, mock.requests[-1][0]["messages"])
send("slow\r")
wait_requests(failed_count + 3)
send("!echo queued-$((3+4))\r")
read_until("Slow done.")
read_until("queued-7")
check("! waits for the running turn", len(mock.requests) == failed_count + 3)
send("/quit\r")
check("quit after shortcuts", proc.wait(timeout=5) == 0)

# /reload execs the binary on disk, in place, with the conversation.
reload_bin = tmp / "reload-sairen"


def install_reload(data):
    # Like a build: a new file renamed over the running one.
    staged = tmp / "reload-staged"
    staged.write_bytes(data)
    staged.chmod(0o755)
    os.replace(staged, reload_bin)


good_build = Path(SAIREN).read_bytes()
install_reload(good_build)
(tmp / "reload-note.txt").write_text("helper-still-works\n")
mock.reset([reply("Before reload."), execute("r1", "m.inspect answer inspect.zig && cat reload-note.txt"), reply("Helper ran."),
            reply("After reload."), reply("Again reloaded.")])
master, slave = pty.openpty()
fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))
cooked = termios.tcgetattr(slave)
proc = spawn_tty(slave, argv=[str(reload_bin)] + base[1:])
buf = b""
read_until("Ask cinnamon…")
send("remember me\r")
read_until("Before reload.")
install_reload(b"#!/bin/sh\necho broken build >&2\nexit 1\n")
send("use a helper\r")
read_until("Helper ran.")
check("m.* helpers survive a rebuild that replaces the binary",
      "helper-still-works" in mock.requests[2][0]["messages"][-1]["content"],
      mock.requests[2][0]["messages"][-1])
send("/reload\r")
read_until("Not reloaded:")
read_until("broken build")
install_reload(good_build)
send("/reload\rtyped ahead\r")        # the second prompt crosses the exec
read_until("Updated · now on the build")
read_until("After reload.")
before, after = mock.requests[2][0], mock.requests[3][0]
check("/reload refuses a broken build, then keeps the conversation and typeahead",
      after["messages"][:len(before["messages"])] == before["messages"]
      and after["messages"][-1] == {"role": "user", "content": "typed ahead"}
      and after["model"] == before["model"], after["messages"])
send("/reload\r")
read_until("Reloaded · same build")
send("\x1b[A")
read_until("typed ahead")
send("\r")
read_until("Again reloaded.")
check("/reload repeats and keeps prompt history",
      len(mock.requests[4][0]["messages"]) == len(after["messages"]) + 2)
send("/quit\r")
check("a reloaded session exits 0 with the terminal restored",
      proc.wait(timeout=5) == 0 and termios.tcgetattr(slave) == cooked)
os.close(slave)

# /new takes a rebuild along, and stays in the process without one.
install_reload(good_build)
mock.reset([reply("Old talk."), reply("Same build."), reply("New build.")])
master, slave = pty.openpty()
fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))
proc = spawn_tty(slave, argv=[str(reload_bin)] + base[1:])
buf = b""
read_until("Ask cinnamon…")
send("forget me\r")
read_until("Old talk.")
buf = b""
send("/new\r")
send("unchanged\r")
read_until("Same build.")
check("/new without a rebuild doesn't restart", "Updated · now on".encode() not in buf, buf[-2000:])
install_reload(good_build)
time.sleep(.5)                        # the last turn has to be over
send("/new\r")
read_until("Updated · now on the build installed just now. New conversation.")
send("fresh\r")
read_until("New build.")
said = [m["content"] for m in mock.requests[-1][0]["messages"] if m["role"] == "user"]
check("/new restarts into a rebuilt binary with an empty conversation", said == ["fresh"], said)
send("/quit\r")
check("the restarted session exits 0", proc.wait(timeout=5) == 0)
os.close(slave)

# Conversations outlive their terminal: --continue and /resume.
resume_state = tmp / "resume-state"
# --continue refuses model flags, so the endpoint comes from the environment.
resume_env = {**env, "XDG_STATE_HOME": str(resume_state),
              "SAIREN_BASE_URL": base[base.index("--base-url") + 1], "SAIREN_MODEL": "mock-1"}
resume_dir = resume_state / "sairen" / "sessions"


def resume_tty(*args):
    global master, slave, buf
    master, slave = pty.openpty()
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))
    buf = b""
    return spawn_tty(slave, argv=[SAIREN, *args], environ=resume_env)


mock.reset([reply("First answer."), reply("Second answer."), reply("Other answer."),
            reply("Third answer."), reply("Fourth answer.")])
proc = resume_tty("--continue")
read_until("no saved conversation to continue")
check("--continue with nothing saved exits 1", proc.wait(timeout=5) == 1)
os.close(slave)
r = run("--continue", "-p", "go", environ=resume_env)
check("--continue refuses a headless run", r.returncode == 2, r.stderr)
proc = resume_tty("--continue", "--model", "other")
read_until("keeps the conversation's own model")
check("--continue refuses model flags", proc.wait(timeout=5) == 2)
os.close(slave)

proc = resume_tty()
read_until("Ask cinnamon…")
send("alpha topic\r")
read_until("\x1b]2;◉ alpha topic\x1b\\")
read_until("First answer.")
read_until("\x1b]2;✓ alpha topic\x1b\\")
deadline = time.time() + 5
while not list(resume_dir.glob("*.json")) and time.time() < deadline:
    time.sleep(.02)
proc.kill()                                  # a closed terminal says no goodbye
proc.wait(timeout=5)
os.close(slave)
saved_files = list(resume_dir.glob("*.json"))
check("a finished turn is saved privately",
      len(saved_files) == 1 and saved_files[0].stat().st_mode & 0o777 == 0o600
      and resume_dir.stat().st_mode & 0o777 == 0o700, saved_files)

proc = resume_tty("--continue")
read_until("Resumed: alpha topic")
read_until("\x1b]2;○ alpha topic\x1b\\")
send("more alpha\r")
read_until("\x1b]2;◉ alpha topic\x1b\\")
read_until("Second answer.")
said = [m["content"] for m in mock.requests[1][0]["messages"][1:]]
check("--continue keeps the conversation after a kill",
      said == ["alpha topic", "First answer.", "more alpha"], said)
first_proc, first_slave = proc, slave
proc = resume_tty("--continue")
read_until("no saved conversation to continue")
check("--continue leaves a conversation open elsewhere alone", proc.wait(timeout=5) == 1)
os.close(slave)

proc = resume_tty()
read_until("Ask cinnamon…")
send("beta topic\r")
read_until("Other answer.")
send("/resume\r")
read_until("Resume a conversation")
read_until("alpha topic")
send("\r")
read_until("open in another terminal")
first_proc.kill()
first_proc.wait(timeout=5)
os.close(first_slave)
send("/resume\r")
read_until("Resume a conversation")
send("\r")
read_until("Resumed: alpha topic")
send("still alpha\r")
read_until("Third answer.")
said = [m["content"] for m in mock.requests[3][0]["messages"][1:]]
check("/resume swaps in the chosen conversation once it's free",
      said == ["alpha topic", "First answer.", "more alpha", "Second answer.", "still alpha"], said)
send("/reload\r")
read_until("Reloaded · same build")
send("after reload\r")
read_until("Fourth answer.")
send("/quit\r")
check("a resumed session exits 0", proc.wait(timeout=5) == 0)
os.close(slave)
titles = sorted(json.loads(p.read_text().split("\n")[0])["title"] for p in resume_dir.glob("*.json"))
check("resuming and reloading add to the same saved conversation", titles == ["alpha topic", "beta topic"], titles)

# /compact, and the automatic version at 80% of the window.
def said_by(index, role="user"):
    return [m["content"] for m in mock.requests[index][0]["messages"] if m["role"] == role]


def sized(steps, tokens):
    return steps + [chat_usage(tokens, 10, tokens + 10)]


noisy = "seq 1 3000"
mock.reset([
    execute("k1", noisy), reply("Numbers read."),
    execute("k2", "echo not a summary"),                       # refuses to summarize
    reply("SUMMARY-ONE of the numbers"), reply("Carried on."),
    execute("k3", noisy), sized(reply("Nearly full."), 170000),
    sized(reply("SUMMARY-TWO of it all"), 9000), sized(reply("Room again."), 6000),
    sized(execute("k4", noisy), 175000),                       # fills up mid-turn
    sized(reply("SUMMARY-THREE mid-turn"), 9000), sized(reply("Turn finished."), 6000),
])
proc = resume_tty()
read_until("Ask cinnamon…")
send("/compact\r")
read_until("Nothing to compact yet.")
check("/compact with no conversation costs no request", not mock.requests)
send("count for me\r")
read_until("Numbers read.")
send("/compact\r")
read_until("the model didn't write a summary")
send("/compact keep the primes\r")
seen = read_until("compacted from about")
read_until("/resume has the full")
ask = mock.requests[3][0]["messages"]
check("a failed summary leaves the conversation alone, and a retry carries the focus",
      ask[:-1] == mock.requests[2][0]["messages"][:-1] and "keep the primes" in ask[-1]["content"]
      and ask[:-1][:4] == mock.requests[1][0]["messages"], ask[-1])
check("the summary stays out of the transcript", b"SUMMARY-ONE" not in seen, seen)
send("go on\r")
read_until("Carried on.")
roles = [m["role"] for m in mock.requests[4][0]["messages"]]
check("/compact replaces old turns with the summary and the last request",
      roles == ["system", "user", "assistant", "user"]
      and "SUMMARY-ONE" in said_by(4)[0] and "count for me" in said_by(4)[0]
      and said_by(4)[-1] == "go on" and "2999" not in json.dumps(mock.requests[4][0]["messages"][1:]),
      mock.requests[4][0]["messages"][1:])
send("fill it\r")
read_until("Nearly full.")
collect(.5)                                  # the window lookup is a child process
send("paint it blue\r")
read_until("Room again.")
check("a nearly full context compacts before the next prompt",
      len(mock.requests) == 9 and "about to be compacted" in said_by(7)[-1]
      and "SUMMARY-TWO" in said_by(8)[0] and said_by(8)[-1] == "paint it blue"
      and "paint it blue" not in json.dumps(mock.requests[7][0]["messages"]), said_by(8))
send("long task\r")
read_until("Turn finished.")
last = mock.requests[11][0]["messages"]
check("a turn that fills the context compacts and carries on",
      len(mock.requests) == 12 and [m["role"] for m in last] == ["system", "user"]
      and "SUMMARY-THREE" in last[1]["content"] and "long task" in last[1]["content"]
      and "in the middle of this work" in last[1]["content"], last[1:])
send("/resume\r")
read_until("Resume a conversation")
read_until("count for me (before compacting)")
send("\x1b")
collect(.3)
send("/quit\r")
check("a compacted session exits 0", proc.wait(timeout=5) == 0)
os.close(slave)
archived = [p.read_text() for p in resume_dir.glob("*.json") if "(before compacting)" in p.read_text().split("\n")[0]]
check("every compaction keeps the full conversation", len(archived) == 3 and any("2999" in a for a in archived), len(archived))

# A handoff starts a separate session even when history is too small to compact.
mock.reset([execute("h1", "echo RAW-ONLY"), reply("Original answer."),
            execute("invalid", "echo not-a-summary"), reply("BRIEF-ONE"),
            reply("Next answer."), reply("BRIEF-TWO"), reply("Continued work.")])
proc = resume_tty()
read_until("Ask cinnamon…")
send("/handoff\r")
read_until("Nothing to hand off yet.")
check("empty handoff makes no request", not mock.requests)
send("original handoff task\r")
read_until("Original answer.")
send("/handoff\r")
read_until("the model didn't write a summary")
send("/handoff test parser edge cases\r")
read_until("Next answer.")
check("failed handoff keeps the original; retry sends the next task",
      mock.requests[2][0]["messages"][:-1] == mock.requests[3][0]["messages"][:-1]
      and "test parser edge cases" in said_by(3)[-1])
check("fresh turn carries only the brief, request and next task",
      "BRIEF-ONE" in said_by(4)[0] and "original handoff task" in said_by(4)[0]
      and said_by(4)[-1] == "test parser edge cases"
      and "RAW-ONLY" not in json.dumps(mock.requests[4][0]["messages"][1:]))
send("/handoff\r")
read_until("Continued work.")
check("bare handoff continues the latest real request",
      "BRIEF-TWO" in said_by(6)[0] and "test parser edge cases" in said_by(6)[0]
      and said_by(6)[-1] == "continue" and len(mock.requests) == 7)
send("/quit\r")
check("handoff session exits cleanly", proc.wait(timeout=5) == 0)
os.close(slave)
branches = [p.read_text() for p in resume_dir.glob("*.json")]
check("original and both handoffs are saved separately",
      any("RAW-ONLY" in b and "Original answer." in b and "BRIEF-ONE" not in b for b in branches)
      and any("BRIEF-ONE" in b and "Next answer." in b and "BRIEF-TWO" not in b for b in branches)
      and any("BRIEF-TWO" in b and "Continued work." in b for b in branches))

proc = resume_tty("--continue")
read_until("Resumed: Handoff: test parser edge cases")
send("/quit\r")
check("--continue reopens the latest handoff", proc.wait(timeout=5) == 0)
os.close(slave)

# The selector runs on demand below the threshold, and automatically at pressure.
mock.reset([execute("a1", noisy), execute("a2", noisy), execute("a3", "echo third"),
            reply("Ready for cleanup."), reply("NORMAL-BRIEF"),
            execute("a4", noisy), reply("More numbers."), sized(reply("RAW-RECENT"), 190000),
            sized(reply("PRESSURE-BRIEF"), 3000), reply("Kept working.")])
proc = resume_tty()
read_until("Ask cinnamon…")
send("read some numbers\r")
read_until("Ready for cleanup.")
send("/compact auto\r")
read_until("trimmed older tool output")
check("on-demand auto trims locally first", len(mock.requests) == 4)
send("/compact auto\r")
read_until("compacted from about")
check("auto uses an ordinary summary when nothing else can be trimmed",
      len(mock.requests) == 5 and "about to be compacted" in said_by(4)[-1]
      and "handoff to a fresh session" not in said_by(4)[-1])
send("read more numbers\r")
read_until("More numbers.")
send("preserve this request\r")
read_until("RAW-RECENT")
collect(.5)
send("finish now\r")
read_until("Kept working.")
check("critical auto uses one handoff brief and continues without replaying the tail",
      len(mock.requests) == 10 and "handoff to a fresh session" in said_by(8)[-1]
      and "PRESSURE-BRIEF" in said_by(9)[0] and "preserve this request" in said_by(9)[0]
      and said_by(9)[-1] == "finish now" and "RAW-RECENT" not in json.dumps(mock.requests[9][0]))
send("/quit\r")
check("auto session exits cleanly", proc.wait(timeout=5) == 0)
os.close(slave)

# AGENTS.md from the repository root down, wherever in it sairen starts.
nested = tmp / "above" / "repo"
deep = nested / "src" / "ui"
deep.mkdir(parents=True)
(nested / ".git").mkdir()
(tmp / "above" / "AGENTS.md").write_text("Rule above the repository.")
(nested / "AGENTS.md").write_text("Rule from the root.\n")


def run_in(where, *args):
    return subprocess.run(base + list(args), cwd=where, env=env, capture_output=True, text=True, timeout=10)


def rules_in(index):
    """The working directory and its rules, without the orientation between."""
    text = mock.requests[index][0]["messages"][0]["content"].split("\nWorking directory: ")[1]
    at = text.find("\n\nProject instructions")
    return text.split("\n")[0] + (text[at:] if at >= 0 else "")


folder_trust("add", cwd=deep)
mock.reset([execute("n0", "m.agent --shared <<<'look'"), reply("Child."), reply("Unread.")])
r = run_in(deep, "-p", "hi")
check("trusting a subfolder doesn't let the repository's AGENTS.md in, for subagents either",
      r.returncode == 0 and f"folder not trusted: {nested}/AGENTS.md" in r.stderr
      and [rules_in(i) for i in (0, 1)] == [str(deep)] * 2, (r, mock.requests))
mock.reset([reply("Asked.")])
master, slave = pty.openpty()
fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 200, 0, 0))
proc = spawn_tty(slave, argv=["env", "-C", str(deep)] + base)
os.close(slave)
buf = b""
seen = read_until("folder not trusted")
read_until("Ask cinnamon…")
send("hi\r")
read_until("Asked.")
send("/quit\r")
check("a session says which AGENTS.md needs its folder trusted, and leaves it out",
      proc.wait(timeout=5) == 0 and b"Do you trust" not in seen and rules_in(0) == str(deep), (seen, rules_in(0)))
for trusted in (nested, nested / "src"):
    folder_trust("add", cwd=trusted)
mock.reset([reply("One.")])
r = run_in(deep, "-p", "hi")
check("a subfolder gets a trusted repository's AGENTS.md, and nothing above it",
      r.returncode == 0 and r.stderr == ""
      and rules_in(0) == f"{deep}\n\nProject instructions ({nested}/AGENTS.md):\nRule from the root.\n", (r, rules_in(0)))
(nested / "src" / "AGENTS.md").symlink_to("../AGENTS.md")
(deep / "AGENTS.md").write_text("Rule for the UI.")
both = (f"{deep}\n\nProject instructions, outermost first. Where they conflict, the deeper file wins."
        f"\n\n{nested}/src/AGENTS.md:\nRule from the root.\n\n\n{deep}/AGENTS.md:\nRule for the UI.")
mock.reset([execute("n1", "m.agent --shared <<<'look'"), reply("Child."), reply("Parent."), reply("Bare.")])
r = run_in(deep, "-p", "hi")
r_nt = run_in(deep, "--no-tools", "-p", "hi")
check("nested AGENTS.md files are labelled in order, once each, for subagents too",
      r.returncode == 0 and rules_in(0) == both and rules_in(1) == both
      and "You are a subagent" in mock.requests[1][0]["messages"][0]["content"], (r, mock.requests))
check("--no-tools leaves nested AGENTS.md out",
      r_nt.returncode == 0 and "Rule" not in json.dumps(mock.requests[3][0]), mock.requests[3])
(nested / "src" / "AGENTS.md").unlink()
(nested / "AGENTS.md").write_text("r" * 200000)
(deep / "AGENTS.md").write_text("u" * 100000)
mock.reset([reply("Fits.")])
r = run_in(deep, "-p", "hi")
check("AGENTS.md files that don't fit together leave out the outer one and say so",
      r.returncode == 0 and f"{nested}/AGENTS.md" in r.stderr and "Left out" in r.stderr
      and rules_in(0) == f"{deep}\n\nProject instructions (AGENTS.md):\n" + "u" * 100000, r)
mock.reset([reply("Before the edit."), reply("After the edit.")])
master, slave = pty.openpty()
fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 100, 0, 0))
proc = spawn_tty(slave, argv=["env", "-C", str(deep)] + base)
os.close(slave)
buf = b""
read_until("Left out")
read_until("Ask cinnamon…")
send("first\r")
read_until("Before the edit.")
(nested / "AGENTS.md").write_text("Rule from the root.\n")
(deep / "AGENTS.md").write_text("Rule for the UI, edited.")
send("/reload\r")
seen = read_until("Reloaded · same build")
send("second\r")
read_until("After the edit.")
send("/context\r")
report = re.sub(rb"\x1b\[[0-9;?]*[A-Za-z]", b"", read_until("Estimated at 4 bytes per token"))
send("/quit\r")
check("/reload reads every AGENTS.md again, and /context counts them",
      proc.wait(timeout=5) == 0 and b"Left out" not in seen and b"AGENTS.md" in report
      and rules_in(1) == f"{deep}\n\nProject instructions, outermost first. Where they conflict, the deeper file wins."
      f"\n\n{nested}/AGENTS.md:\nRule from the root.\n\n\n{deep}/AGENTS.md:\nRule for the UI, edited.",
      (seen, report, rules_in(1)))
# What goes wrong around a session doesn't end it, or cost it anything saved.
(nested / "AGENTS.md").unlink()
(nested / "AGENTS.md").mkdir()
mock.reset([reply("Skipped.")])
r = run_in(deep, "-p", "hi")
check("a bad AGENTS.md further up is skipped and named",
      r.returncode == 0 and f"can't be read: {nested}/AGENTS.md (it's a directory)" in r.stderr
      and rules_in(0).endswith("(AGENTS.md):\nRule for the UI, edited."), r)
(nested / "AGENTS.md").rmdir()
(deep / "AGENTS.md").write_text("u" * (256 * 1024))
mock.reset([])
r = run_in(deep, "-p", "hi")
check("a bad AGENTS.md right here stops the start with the reason",
      r.returncode == 1 and r.stderr == f"cinnamon: can't read {deep}/AGENTS.md: it's 256 KB or more\n" and not mock.requests, r)
(deep / "AGENTS.md").write_text("Rule for the UI.")
rough_env = {**resume_env, "XDG_STATE_HOME": str(tmp / "rough-state")}
rough_dir = tmp / "rough-state" / "sairen" / "sessions"


def rough_tty(*args):
    global master, slave, buf
    master, slave = pty.openpty()
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 160, 0, 0))
    buf = b""
    return spawn_tty(slave, argv=["env", "-C", str(deep), SAIREN, *args], environ=rough_env)


def rough_saves(count):
    deadline = time.time() + 5
    while True:
        saves = {p.name: p.read_text() for p in rough_dir.glob("*.json")}
        if len(saves) >= count or time.time() > deadline:
            return saves
        time.sleep(.02)


mock.reset([
    execute("w1", "seq 1 3000"), reply("Numbers read."), reply("SHORT-SUMMARY"), reply("After it."),
    reply("Other talk."), reply("Back again."), reply("Still here."),
])
proc = rough_tty()
read_until("Ask cinnamon…")
send("count for me\r")
read_until("Numbers read.")
full = rough_saves(1)
hidden = rough_dir.with_name("hidden")
rough_dir.rename(hidden)
rough_dir.write_text("in the way")           # so nothing can be saved, even as root
send("/compact\r")
read_until("the full conversation couldn't be saved")
read_until("compacted from about")
send("/resume\r")
seen = read_until("couldn't be listed (")
check("/resume says when the conversations can't be listed", b"saved conversations" in seen, seen)
rough_dir.unlink()
hidden.rename(rough_dir)
send("go on\r")
read_until("After it.")
saves = rough_saves(2)
check("a summary never replaces the full conversation when that couldn't be saved again",
      len(full) == 1 and len(saves) == 2 and all(saves[name] == body for name, body in full.items())
      and sum("SHORT-SUMMARY" in body for body in saves.values()) == 1
      and [json.loads(body.split("\n")[0])["title"] for body in saves.values()] == ["count for me"] * 2, list(saves))
send("/new\r")
read_until("Ask cinnamon…")
send("other topic\r")
read_until("Other talk.")
rough_saves(3)
(deep / "AGENTS.md").unlink()
(deep / "AGENTS.md").mkdir()
send("/resume\r")
read_until("Resume a conversation")
send("\r")
read_until("Resumed: count for me")
seen = read_until("keeps the instructions it had")
send("carry on\r")
read_until("Back again.")
check("/resume with a bad AGENTS.md keeps the rules it had and says so",
      f"{deep}/AGENTS.md (it's a directory)".encode() in re.sub(rb"\x1b\[[0-9;?]*[A-Za-z]", b"", seen)
      and rules_in(-1).endswith("(AGENTS.md):\nRule for the UI."), (seen, rules_in(-1)))
send("/resume\r")
read_until("Resume a conversation")
send("\r")
# The picker can paint the previous Resumed: notice and warning below
# its frame. Only count warnings after the new session clears the screen.
read_until("\x1b[H\x1b[2J")
seen = read_until("Resumed: ")
send("and now\r")
seen += read_until("Still here.")
check("the same bad AGENTS.md is mentioned once",
      b"instructions it had" not in seen and rules_in(-1).endswith("Rule for the UI."), seen)
send("/quit\r")
check("a session that met all of that exits 0", proc.wait(timeout=5) == 0)
os.close(slave)
(deep / "AGENTS.md").rmdir()
shutil.rmtree(rough_dir)
rough_dir.write_text("in the way")
proc = rough_tty("--continue")
seen = read_until("can't list the saved conversations in ")
code = proc.wait(timeout=5)
seen += collect(.2)
check("--continue says when the conversations can't be listed", code == 1 and b"error:" not in seen, (code, seen))
os.close(slave)
rough_dir.unlink()

for sig, codes in ((signal.SIGTERM, (130,)), (signal.SIGSEGV, (-signal.SIGSEGV, -signal.SIGABRT))):
    master, slave = pty.openpty()
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))
    cooked = termios.tcgetattr(slave)
    buf = b""
    proc = spawn_tty(slave, environ={**env, "SAIREN_MOUSE": "1"})
    seen = read_until("Ask cinnamon…") + collect(.2)
    raw_mode = termios.tcgetattr(slave) != cooked
    proc.send_signal(sig)
    code = proc.wait(timeout=20)
    seen += collect(.2)
    modes_off = all(seen.rfind(b"\x1b[?%dl" % mode) > seen.rfind(b"\x1b[?%dh" % mode) >= 0 for mode in (1003, 1004, 2004))
    check(f"{sig.name} leaves the terminal as it was, pastes included",
          raw_mode and code in codes and modes_off and termios.tcgetattr(slave) == cooked, (code, modes_off, seen[-300:]))
    os.close(slave)

# Notifications: only for a user who looked away from ten seconds of work, or
# from a question. The long turns overlap, so they cost one wait between them.
class Away:
    sessions = []

    def __init__(self, prompt, step, extra=None):
        self.gate, self.raw, self.at = threading.Event(), b"", 0
        def held(handler):
            self.gate.wait(30)
            handler.error(*step) if isinstance(step, tuple) else handler.sse(step)
        mock.steps.append(held)
        self.fd, slave = pty.openpty()
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))
        self.proc = spawn_tty(slave, environ={**away_env, **(extra or {})})
        os.close(slave)
        self.sessions.append(self)
        self.until("Ask cinnamon…")
        count = len(mock.requests)
        self.send(prompt + "\r")
        wait_requests(count + 1)

    def send(self, data):
        os.write(self.fd, data.encode())

    @classmethod
    def drain(cls, seconds):
        deadline = time.time() + seconds
        while (left := deadline - time.time()) > 0:
            for fd in select.select([s.fd for s in cls.sessions], [], [], min(left, .05))[0]:
                session = next(s for s in cls.sessions if s.fd == fd)
                try:
                    session.raw += os.read(fd, 65536)
                except OSError:
                    cls.sessions.remove(session)

    def until(self, needle):
        deadline = time.time() + 8
        while (found := self.raw.find(needle.encode(), self.at)) < 0:
            if time.time() > deadline:
                raise AssertionError(f"timed out waiting for {needle!r}; got {self.raw[-500:]!r}")
            self.drain(.05)
        start, self.at = self.at, found + len(needle.encode())
        return self.raw[start:self.at]

    def alerts(self):
        return [x.decode() for x in re.findall(rb"\x1b\]9;(.*?)\x1b", self.raw)]


away_env = {k: v for k, v in env.items()
            if k not in ("TMUX", "STY", "LC_TERMINAL", "VTE_VERSION", "KONSOLE_VERSION")}
away_env["TERM_PROGRAM"] = "iTerm.app"
quiet_config = tmp / "quiet-config"
r = subprocess.run([SAIREN, "settings", "set", "notify", "off"], capture_output=True, text=True,
                   env={**env, "SAIREN_CONFIG_DIR": str(quiet_config)})
check("notifications can be turned off from the shell",
      r.returncode == 0 and json.loads((quiet_config / "settings.json").read_text()) == {"notify": False}, r.stderr)
folder_trust("add", {**env, "SAIREN_CONFIG_DIR": str(quiet_config)})
mock.reset([])
away = Away("long one", reply("Long done."))
back = Away("came back", reply("Back done."))
unsure = Away("no reports", reply("Unsure done."))
stopped = Away("stop me", reply("Never shown."))
failing = Away("fail", (403, "forbidden"), {"TMUX": "/tmp/none,1,1"})
looping = Away("/goal loop it", reply("Turn one."))
queueing = Away("first", reply("First done."))
quiet = Away("say nothing", reply("Quiet done."), {"SAIREN_CONFIG_DIR": str(quiet_config)})
picking = Away("then pick", reply("Then pick."))
# Both keys are read at the end of a long turn, the second by the check for
# a late focus report rather than by the prompt.
picking.send("/resume\r\r")
for session in (away, back, stopped, failing, looping, queueing, quiet):
    session.send("\x1b[O")
back.send("\x1b[I")
queueing.send("-> second\r")
Away.drain(10.3)
away.gate.set()
away.until("Long done.")
mock.steps.append(reply("Second done."))
queueing.gate.set()
queueing.until("Second done.")
mock.steps.append(reply("GOAL: DONE"))
looping.gate.set()
looping.until("Goal done in 2 turns.")
stopped.send("\x1b")
stopped.until("interrupted")
picking.gate.set()
picking.until("Then pick.")
picking.until("esumed: ")
check("a choice typed ahead of a long turn's end needs no further key", True)
for session, seen in ((back, "Back done."), (unsure, "Unsure done."), (failing, "forbidden"), (quiet, "Quiet done.")):
    session.gate.set()
    session.until(seen)
Away.drain(.5)
stopped.gate.set()
here = f" · {tmp.name}"
check("a long turn tells a user who looked away, once",
      len(away.alerts()) == 1 and re.fullmatch(r"cinnamon: finished in 1\ds" + re.escape(here), away.alerts()[0])
      and b"\x07" not in away.raw, away.alerts())
check("no notification when focused, unknown, stopped or turned off",
      not any(s.alerts() for s in (back, unsure, stopped, quiet)),
      [s.alerts() for s in (back, unsure, stopped, quiet)])
check("the setting also stops focus reports", b"\x1b[?1004h" in away.raw and b"\x1b[?1004" not in quiet.raw)
check("tmux gets a wrapped notification and a bell",
      re.search(rb"\x1bPtmux;\x1b\x1b\]9;cinnamon: failed after 1\ds.*?\x1b\x1b\\\x1b\\\x07", failing.raw), failing.raw[-600:])
check("a goal notifies at its end, not between turns",
      len(looping.alerts()) == 1 and looping.alerts()[0].startswith("cinnamon: goal done in 1"), looping.alerts())
check("queued prompts notify once, after the last",
      len(queueing.alerts()) == 1 and queueing.raw.index(b"Second done.") < queueing.raw.index(b"\x1b]9;"),
      queueing.alerts())

before = len(away.raw)
away.send("\x1b[I\x1b[O")
Away.drain(.4)
check("focus reports don't redraw an idle prompt", len(away.raw) == before, away.raw[before:])
mock.steps += [execute("n1", "x=$(m.ask 'Ship it?' yes no); echo \"got $x\""), reply("Asked.")]
away.send("ask me\r")
away.until("Ship it?")
away.until("\x1b]9;cinnamon has a question" + here)
away.send("\x1b[I\x1b[O\r")
away.until("Asked.")
Away.drain(.3)
check("a question notifies at once and a short turn doesn't, with reports kept out of the answer",
      len(away.alerts()) == 2 and "got yes" in mock.requests[-1][0]["messages"][-1]["content"],
      (away.alerts(), mock.requests[-1][0]["messages"][-1]))
away.send("/reload\r")
seen = away.until("Reloaded · same build")
check("/reload turns focus reports off before it hands over",
      0 <= seen.rfind(b"\x1b[?1004l") < seen.rfind(b"\x1b[?1004h"), seen[-600:])
unsure.proc.send_signal(signal.SIGTERM)
for session in (away, back, stopped, failing, looping, queueing, quiet, picking):
    session.send("/quit\r")
codes = [s.proc.wait(timeout=5) for s in (away, back, stopped, failing, looping, queueing, quiet, picking, unsure)]
Away.drain(.3)
check("focus reporting is off after every kind of exit",
      codes == [0] * 8 + [130]
      and all(s.raw.rfind(b"\x1b[?1004l") > s.raw.rfind(b"\x1b[?1004h") for s in (away, back, unsure, failing)), codes)
mock.reset([reply("Headless.")])
master, slave = pty.openpty()
proc = spawn_tty(slave, argv=base + ["-p", "go"], environ=away_env)
os.close(slave)
buf = b""
seen = read_until("Headless.")
proc.wait(timeout=5)
check("headless output on a terminal carries none of it", b"\x1b[?1004" not in seen + buf and b"\x1b]" not in seen + buf, seen)
# A reply sits one step off the background the terminal reports, and stays
# plain when it reports none.
ask = b"\x1b]11;?\x1b\\"
for answer, colorterm in ((b"\x1b]11;rgb:1010/1414/1515\x1b\\", "truecolor"), (b"", "truecolor"), (b"", "")):
    mock.reset([reply("Soft reply.")])
    master, slave = pty.openpty()
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))
    proc = spawn_tty(slave, environ={**env, "COLORTERM": colorterm})
    os.close(slave)
    buf = b""
    startup = read_until("Ask cinnamon…") + collect(.2)
    os.write(master, b"shade " + answer + b"it\r")
    seen = read_until("Soft reply.") + collect(.4)
    shaded = b"48;2;23;29;30" in seen
    check(f"a reply's shade follows the terminal: {colorterm or 'no truecolor'}, {'answered' if answer else 'silent'}",
          startup.count(ask) == (1 if colorterm else 0) and shaded == bool(answer)
          and mock.requests[-1][0]["messages"][-1]["content"] == "shade it", (startup[-300:], seen[-600:], mock.requests[-1][0]["messages"][-1]))
    os.write(master, b"/quit\r")
    proc.wait(timeout=5)
    os.close(master)
# /undo and /diff: what turns changed, by whatever means, without a request.
undo_repo = tmp / "undo-repo"
(undo_repo / "sub").mkdir(parents=True)
undo_git = {**env, "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"}
undo_state = tmp / "undo-state"
undo_env = {**undo_git, "XDG_STATE_HOME": str(undo_state)}
folder_trust("add", undo_env, undo_repo / "sub")


def in_undo_repo(script):
    return subprocess.run(["bash", "-euc", script], cwd=undo_repo, env=undo_git, check=True, capture_output=True).stdout


def undo_tty(argv=base):
    global master, slave, buf
    master, slave = pty.openpty()
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 100, 0, 0))
    buf = b""

    def claim():
        os.setsid()
        fcntl.ioctl(slave, termios.TIOCSCTTY, 0)
    started = subprocess.Popen(argv, cwd=undo_repo / "sub", env=undo_env, stdin=slave, stdout=slave, stderr=slave, preexec_fn=claim)
    read_until("Ask cinnamon…")
    return started


def undo_plain(data):
    return re.sub(rb"\x1b\[[0-9;?]*[A-Za-z]", b"", data).decode(errors="replace")


in_undo_repo("""git init -q -b main; git config user.name t; git config user.email t@localhost
printf '* text=auto eol=crlf\n' > .gitattributes; printf 'one\r\ntwo\r\n' > crlf; printf 'one\ntwo\n' > edited
printf gone > gone; printf keep > mine; git add -A 2>/dev/null; git commit -qm one 2>/dev/null; printf loose > loose""")
undo_look = "find . -path ./.git -prune -o -type f -printf '%m %P\\n' -exec sha256sum {} \\; | sort"
undo_git_look = "find .git -type f -printf '%T@ %p\\n' -exec sha256sum {} \\; | sort"
undo_before, undo_git_before = in_undo_repo(undo_look), in_undo_repo(undo_git_look)
mock.reset([
    execute("u1", "cd ..; sed -i 's/two/2/' crlf edited; rm gone loose; printf 'fresh\\n' > 'new file'; chmod +x mine"), reply("First pass."),
    execute("u2", "cd ..; printf 'three\\n' >> edited; printf 'more\\n' > second"), reply("Second pass."),
    reply("Only talk."), reply("Noted."),
    execute("u3", "cd ..; sleep .4; printf 'late\\n' > late"), reply("Third pass."),
])
proc = undo_tty()
send("/undo\r")
read_until("Nothing to undo")
send("first\r")
read_until("First pass.")
# Streamed text precedes the end of a turn. Wait for the idle prompt so
# the next input starts a new undo record instead of steering this one.
read_until("Ask cinnamon…")
send("second\r")
read_until("Second pass.")
read_until("Ask cinnamon…")
send("talk\r")
read_until("Only talk.")
undo_asked = len(mock.requests)
send("/diff\r")
seen = undo_plain(read_until("now executable") + collect(.5))
check("/diff shows every change since the session started without a request",
      len(mock.requests) == undo_asked and all(t in seen for t in
      ("2 added, 3 changed, 2 deleted", "Edit     edited", "Write    new file", "deleted     loose", "+ fresh", "- two", "mine")), seen)
# Somebody else gets to a file first.
(undo_repo / "second").write_text("theirs\n")
send("/undo\r")
read_until("Undo the last turn")
seen = undo_plain(read_until("Esc cancel"))
check("/undo lists what it would do and what it won't", "edited" in seen and "left alone" in seen and "second" in seen, seen)
send("\x1b")
collect(.3)
check("Esc leaves every file alone", "three" in (undo_repo / "edited").read_text())
send("/undo\r")
read_until("Undo the last turn")
send("\r")
read_until("Undid")
seen = undo_plain(collect(.3))
check("/undo reverts the last turn and leaves a file changed since",
      (undo_repo / "edited").read_text() == "one\n2\n" and (undo_repo / "second").read_text() == "theirs\n")
undo_backups = undo_state / "sairen" / "undo-backup"
undo_kept = list(undo_backups.iterdir())
check("/undo keeps what it replaced, privately, and says where",
      len(undo_kept) == 1 and undo_kept[0].name in re.sub(r"\s", "", seen) and (undo_kept[0] / "edited").read_text() == "one\n2\nthree\n"
      and all(p.stat().st_mode & 0o777 == (0o700 if p.is_dir() else 0o600) for p in [undo_backups, *undo_backups.rglob("*")]), seen)
(undo_repo / "second").unlink()
send("/undo\r")
read_until("Undo the last turn")
send("\r")
read_until("Undid")
collect(.3)
check("/undo again steps back to the exact bytes the session started with",
      in_undo_repo(undo_look) == undo_before, (in_undo_repo(undo_look), undo_before))
check("/undo and /diff never touch .git", in_undo_repo(undo_git_look) == undo_git_before and len(mock.requests) == undo_asked)
send("/diff\r")
read_until("No files have changed since this session started")
send("carry on\r")
read_until("Noted.")
noted = [m["content"] for m in mock.requests[-1][0]["messages"] if m["role"] == "user"]
check("the next prompt tells the model what was undone",
      noted[-1] == "carry on" and "I used /undo" in noted[-2] and "- new file (removed)" in noted[-2]
      and "- edited (restored)" in noted[-3] and "- second (changed since)" in noted[-3], noted)
send("third\r")
wait_requests(undo_asked + 2)
collect(.2)
send("/undo\r")                              # typed during the turn
read_until("Third pass.")
read_until("Undo the last turn")
send("\r")
read_until("Undid")
collect(.2)
check("/undo typed during a turn waits for it", not (undo_repo / "late").exists())
undo_private = undo_state / "sairen" / "undo"
check("snapshots are private", undo_private.stat().st_mode & 0o777 == 0o700
      and all(p.stat().st_mode & 0o777 == 0o700 for p in undo_private.iterdir() if p.is_dir()))
proc.kill()
proc.wait(timeout=5)
os.close(slave)
left_behind = {p.name for p in undo_private.iterdir()}
undo_backed_up = sorted(p.name for p in undo_backups.iterdir())
os.utime(undo_backups / undo_backed_up[0], (time.time() - 31 * 86400,) * 2)
proc = undo_tty()
check("backups outlive the session and go after 30 days",
      len(undo_backed_up) == 3 and sorted(p.name for p in undo_backups.iterdir()) == undo_backed_up[1:], undo_backed_up)
check("the next session clears what a killed one left", left_behind and not left_behind & {p.name for p in undo_private.iterdir()}, left_behind)
send("/quit\r")
check("a session deletes its own snapshots", proc.wait(timeout=5) == 0 and not list(undo_private.iterdir()), list(undo_private.iterdir()))
os.close(slave)
mock.reset([reply("Fine.")])
proc = resume_tty()
read_until("Ask cinnamon…")
send("hello\r")
read_until("Fine.")
for name in ("undo", "diff"):
    send(f"/{name}\r")
    read_until("in a git repository")
check("outside a repository both commands say so and turns run as before", len(mock.requests) == 1)
send("/quit\r")
proc.wait(timeout=5)
os.close(slave)

# A git that's slow, broken or missing holds up nothing but itself.
undo_bin = tmp / "undo-bin"
undo_bin.mkdir()
(undo_bin / "git").write_text(f"""#!/bin/sh
case $(cat {undo_bin}/mode) in
slow) case "$*" in *exclude-standard*) sleep 1.2;; esac;;
broken) echo 'fatal: out of luck' >&2; exit 1;;
hold-*) case "$*" in *$(sed s/hold-// {undo_bin}/mode)*)
    touch {undo_bin}/held
    while grep -q hold- {undo_bin}/mode; do sleep .02; done;; esac;;
esac
exec {shutil.which("git")} "$@"
""")
(undo_bin / "git").chmod(0o755)
(undo_bin / "mode").write_text("slow")
undo_env["PATH"] = f"{undo_bin}:{env['PATH']}"
mock.reset([
    execute("s1", "cd ..; printf 'over\\n' > edited"), reply("Slow pass."),
    execute("s2", "cd ..; printf 'again\\n' > edited"), reply("Broken pass."),
    execute("s3", "cd ..; printf 'third\\n' > edited"), reply("Still broken."),
])
undo_started = time.time()
proc = undo_tty()
send("go\r")
wait_requests(1)
undo_waited = time.time() - undo_started
read_until("Slow pass.")
check("a slow first snapshot holds up neither the prompt nor the request", undo_waited < 1, undo_waited)
send("/undo\r")
read_until("Undo the last turn")
send("\r")
read_until("Undid")
collect(.3)
check("the first tool waited for the files as they were", in_undo_repo(undo_look) == undo_before)
(undo_bin / "mode").write_text("broken")
send("go\r")
seen = undo_plain(read_until("Broken pass.") + collect(.5))
send("go\r")
seen += undo_plain(read_until("Still broken.") + collect(.5))
send("/undo\r")
seen += undo_plain(read_until("couldn't be recorded"))
check("a failing snapshot is said once and never blocks a turn",
      len(mock.requests) == 6 and seen.count("out of luck") == 1 and (undo_repo / "edited").read_text() == "third\n", seen)
send("/quit\r")
check("a session with failed snapshots exits 0", proc.wait(timeout=5) == 0)
os.close(slave)


# Snapshots held up at the worst moments. What isn't the turn's stays.
def undo_until(what, ready):
    deadline = time.time() + 8
    while not ready():
        if time.time() > deadline:
            raise AssertionError(f"timed out waiting for {what}")
        collect(.02)


def undo_last():
    send("/undo\r")
    listed = undo_plain(read_until("Esc cancel"))
    send("\r")
    return listed + undo_plain(read_until("from the last turn") + collect(.3))


def undo_file(name):
    path = undo_repo / name
    return path.read_text() if path.exists() else None


def undo_hold(what):
    """For a turn's script: the snapshot after it stops there."""
    return f"rm -f {undo_bin}/held; echo hold-{what} > {undo_bin}/mode; "


in_undo_repo("printf old > edited; printf old > zz; mkdir ro; printf old > ro/f")
(undo_bin / "mode").write_text("fast")
mock.reset([execute("t1", "cd ..; printf turn > edited"), reply("First turn.")])
proc = undo_tty()
undo_until("the first snapshot", lambda: list(undo_private.glob("*/reply")))
collect(.3)
(undo_repo / "zz").write_text("saved before the prompt")
send("go\r")
read_until("First turn.")
undo_last()
check("/undo keeps what was saved between the session's start and the prompt",
      (undo_file("edited"), undo_file("zz")) == ("old", "saved before the prompt"), undo_file("zz"))
send("/quit\r")
proc.wait(timeout=5)
os.close(slave)

# The session's first snapshot is still busy when the prompt goes out. The
# turn's own has to start and finish while the model answers, and only then
# does somebody save a file, before the turn has run anything.
undo_ready = []


def undo_answer(script):
    def step(handler):
        deadline = time.time() + 4
        while time.time() < deadline and not undo_ready:
            began = [re.search(rb"\0b(\d+)\0", p.read_bytes()) for p in undo_private.glob("*/reply")]
            if any(b and int(b[1]) > undo_sent for b in began): undo_ready.append(True)
            time.sleep(.01)
        (undo_repo / "zz").write_text("saved before the first tool")
        handler.sse(execute("t0", script))
    return step


in_undo_repo("""mkdir -p pkg/deep; printf 1 > pkg/a; printf 2 > pkg/deep/b; : > pkg/empty; printf 3 > name; printf 4 > script; printf 5 > swap""")
undo_whole = in_undo_repo(undo_look + "; find . -path ./.git -prune -o -type d -print | sort")
(undo_bin / "mode").write_text("hold-write-tree")
(undo_bin / "held").unlink(missing_ok=True)
mock.reset([undo_answer("""cd ..; mv pkg lib; mv name lib/name; chmod +x script; rm swap; mkdir swap; printf 6 > swap/new
sed -i s/old/new/ edited; printf 7 > added; rm mine; mv script edited2; cp edited2 script"""), reply("Many changes.")])
proc = undo_tty()
undo_until("the first snapshot to be busy", (undo_bin / "held").exists)
undo_sent = time.time_ns()
send("go\r")
wait_requests(1)
(undo_bin / "mode").write_text("fast")
read_until("Many changes.")
check("a turn's own snapshot runs while the model answers", undo_ready == [True])
seen = undo_last()
check("/undo keeps a file saved between the prompt and the first tool",
      undo_file("zz") == "saved before the first tool" and "older than the turn's first tool" in seen, seen)
(undo_repo / "zz").write_text("saved before the prompt")
check("an ordinary turn's edits, additions, deletions and renames are undone completely",
      in_undo_repo(undo_look + "; find . -path ./.git -prune -o -type d -print | sort") == undo_whole and "Undid" in seen, seen)
send("/quit\r")
proc.wait(timeout=5)
os.close(slave)
in_undo_repo("rm -r pkg name script swap")
(undo_bin / "held").unlink(missing_ok=True)

(undo_bin / "mode").write_text("hold-write-tree")
mock.reset([
    execute("t1", "cd ..; printf turn > edited"), reply("First turn."),
    execute("t2", "cd ..; printf turn > edited; " + undo_hold("exclude-standard") + "sleep .4"), reply("Second turn."),
    execute("t3", "cd ..; printf third > edited"), reply("Third turn."),
    execute("t4", "cd ..; printf fourth > second; " + undo_hold("exclude-standard")), reply("Fourth turn."),
    execute("t5", "cd ..; printf fifth > ro/f; chmod 555 ro"), reply("Fifth turn."),
])
install_reload(good_build)
proc = undo_tty([str(reload_bin)] + base[1:])
undo_until("a snapshot that has read the files", (undo_bin / "held").exists)
(undo_repo / "zz").write_text("saved during the first snapshot")
send("go\r")
wait_requests(1)
(undo_bin / "mode").write_text("fast")
read_until("First turn.")
undo_last()
check("a snapshot started before the turn isn't used for it",
      (undo_file("edited"), undo_file("zz")) == ("old", "saved during the first snapshot"), undo_file("zz"))
(undo_bin / "held").unlink()
send("go\r")
wait_requests(3)
collect(.2)
send("!cd ..; printf mine > shell\r")        # typed during the turn
undo_until("the snapshot after the turn", (undo_bin / "held").exists)
(undo_repo / "zz").write_text("saved after the turn")
collect(.5)
check("a !command waits for the snapshot after the turn", undo_file("shell") is None)
(undo_bin / "mode").write_text("fast")
undo_until("the command", lambda: undo_file("shell") == "mine")
seen = undo_last()
check("/undo keeps the command's file and one saved while the snapshot was taken",
      (undo_file("edited"), undo_file("shell"), undo_file("zz")) == ("old", "mine", "saved after the turn")
      and "changed after the turn ended" in seen
      and not re.search(r"(?:added|changed|deleted|restored|removed|left alone)\s+shell\b", seen), seen)
send("go\r")
read_until("Third turn.")
send("go\r")
read_until("Fourth turn.")
undo_until("the snapshot after the turn", (undo_bin / "held").exists)
install_reload(b"#!/bin/sh\nexit 1\n")
send("/reload\r")
read_until("Not reloaded:")
install_reload(good_build)
(undo_bin / "mode").write_text("fast")
seen = undo_last()
check("a refused /reload doesn't lose the last turn",
      "second" in seen and (undo_file("second"), undo_file("edited")) == (None, "third"), seen)
if os.geteuid() != 0:
    send("go\r")
    read_until("Fifth turn.")
    first_try, second_try = undo_last(), undo_last()
    check("a turn that can't be undone is given up on after a second try",
          "Only undid 0 files" in first_try and "earlier contents are in the backup" in first_try and "/undo again" not in first_try
          and "/undo again looks at the turn before it" in second_try, second_try)
    undo_last()
    check("and the turn before it is in reach", undo_file("edited") == "old", undo_file("edited"))
    (undo_repo / "ro").chmod(0o755)
send("/quit\r")
proc.wait(timeout=5)
os.close(slave)
(undo_bin / "git").unlink()
for tool in ("bash", "cat", "env"):
    (undo_bin / tool).symlink_to(shutil.which(tool))
undo_env["PATH"] = str(undo_bin)
mock.reset([execute("n1", "echo fine"), reply("No git needed.")])
proc = undo_tty()
send("go\r")
read_until("No git needed.")
send("/undo\r")
read_until("git isn't installed")
send("/quit\r")
check("without git a session works and /undo says why it can't", proc.wait(timeout=5) == 0)
os.close(slave)
# Evidence belongs to the files it was gathered on, and /undo to this tree.
undo_env.update(PATH=env["PATH"], SAIREN_GOAL_REVIEW="evidence")
mock.reset([
    execute("g1", "cd ..; printf goal > edited; m.verify goal1 true; m.verify goal2 true"), reply("Need you.\nGOAL: BLOCKED"),
    execute("w1", "cd ..; m.agent --worktree 'edit apart'"), execute("w2", "printf child > isolated"), reply("Child done."),
    reply("Apart pass."),
])
proc = undo_tty()
send("/goal alpha works; beta works\r")
read_until("Goal blocked")
send("/goal\r")
seen = undo_plain(read_until("goal2 [passed]"))
undo_last()
send("/goal\r")
seen += undo_plain(read_until("goal2 [stale]"))
check("/undo makes passed goal evidence stale", "goal1 [passed]" in seen and "goal1 [stale]" in seen, seen)
send("/goal clear\r")
send("go\r")
read_until("Apart pass.")
send("/undo\r")
seen = undo_plain(read_until("Nothing to undo") + collect(.3))
undo_trees = [x.split()[0] for x in in_undo_repo("git worktree list").decode().splitlines()[1:]]
check("a subagent's isolated edit is neither in this tree nor claimed by /undo",
      len(undo_trees) == 1 and (Path(undo_trees[0]) / "isolated").read_text() == "child"
      and undo_file("isolated") is None and "isolated" not in seen, (undo_trees, seen))
in_undo_repo(f"git worktree remove --force {undo_trees[0]}")
send("/quit\r")
proc.wait(timeout=5)
os.close(slave)

# /usage stays plan-only before and after a recorded response.
usage_tty_state = tmp / "state-tty-usage"
mock.reset([reply("Counted.") + [chat_usage(
    12345, 678, 13023, cached=10000, written=200, reasoning=90)]])
master, slave = pty.openpty()
fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))
proc = spawn_tty(slave, environ={**env, "XDG_STATE_HOME": str(usage_tty_state)})
os.close(slave)
buf = b""
read_until("Ask cinnamon…")
send("/us")
completion = read_until("Show plan limits")
send(b"\x03")
read_until("Ask cinnamon…")
send("/context\r")
empty_context = read_until("Estimated at 4 bytes per token")
def usage_modal(command):
    send(command + "\r")
    panel = read_until("Esc close", timeout=3)
    send(b"\x1b")
    read_until("Ask cinnamon…")
    return panel

empty_usage = usage_modal("/usage")
send("go\r")
read_until("Counted.")
send("/context\r")
context_raw = read_until("Estimated by size from the last reported input count.")
context_report = re.sub(rb"\x1b\[[0-9;?]*[A-Za-z]", b"", context_raw)
report = usage_modal("./usage")
report = re.sub(rb"\x1b\[[0-9;?]*[A-Za-z]", b"", report)
send("/usage --json\r")
report += read_until("Usage: /usage")
send("/exit\r")
check("/context shows the window; /usage and ./usage show only plans",
      proc.wait(timeout=5) == 0 and len(mock.requests) == 1
      and b"/usage" in completion
      and b"No usage recorded yet." not in empty_usage
      and b"No provider you're signed in to reports any." in empty_usage
      and b"User messages" not in empty_context and b"Context window" not in report
      and b"of 200k tokens" in context_report and b"Free space" in context_report
      and len(mock.gets) == 1 and mock.gets[0][0] == "/v1/models"
      and all(x in context_report for x in (b"System prompt", b"Tool definitions", b"User messages", b"Replies"))
      and "▆▆ ▆▆ ▆▆".encode() in context_report
      and b"Plan limits" in report and b"Token usage" not in report
      and b"13,023" not in report and b"Local history" not in report,
      (completion, empty_usage, report, mock.requests))

# /usage asks a signed-in provider about its plan, then leaves it alone.
plan_config, plan_state = tmp / "plan-config", tmp / "plan-state"
plan_config.mkdir()
(plan_config / "auth.json").write_text(json.dumps({"default": "claude", "providers": {
    "claude": {"type": "oauth", "access": "plan-token", "base_url": mock.url},
    "opencode-go": {"type": "api_key", "key": "go-token", "base_url": mock.url}}}))
plan_env = {**env, "SAIREN_CONFIG_DIR": str(plan_config), "XDG_STATE_HOME": str(plan_state)}
folder_trust("add", plan_env)
plan_cache = plan_state / "sairen/picks/plan.usage.json"
def plan_usage():
    global buf
    master_fd, slave = pty.openpty()
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 100, 0, 0))
    globals()["master"] = master_fd
    child = spawn_tty(slave, environ=plan_env)
    os.close(slave)
    buf = b""
    read_until("Ask cinnamon…")
    send("/usage\r")
    seen = re.sub(rb"\x1b\[[0-9;?]*[A-Za-z]", b"", read_until("50% left") + collect(.1))
    send(b"\x1b")
    read_until("Ask cinnamon…")
    send("/exit\r")
    child.wait(timeout=5)
    return seen.decode(errors="replace")
def plan_gets():
    return [headers for path, headers in mock.gets if path == "/api/oauth/usage"]
mock.reset([])
mock.plan = {"five_hour": {"utilization": 12, "resets_at": "2999-01-01T00:00:00Z"}, "seven_day": {"utilization": 83, "resets_at": None}}
mock.go_plan = {"usage": {name: {"status": "ok", "percent": used, "resetsAt": "2999-01-01T00:00:00.000Z"}
                          for name, used in (("rolling", 30), ("weekly", 100), ("monthly", 50))}}
seen = plan_usage()
again = plan_usage()
shell_limits = subprocess.check_output([SAIREN, "usage"], cwd=tmp, env=plan_env, text=True, timeout=10)
check("/usage and srn usage share plan limits without token history",
      all("Claude Pro/Max" in x and "88% left · resets in" in x and "17% left" in x
          and "OpenCode Go" in x and "70% left" in x and "0% left" in x and "50% left" in x
          and "Monthly" in x and "Token usage" not in x and "Local history" not in x
          for x in (seen, again, shell_limits))
      and len(plan_gets()) == 1 and plan_gets()[0]["Authorization"] == "Bearer plan-token"
      and [h["Authorization"] for p, h in mock.gets if p == "/v1/usage"] == ["Bearer go-token"]
      and "plan-token" not in plan_cache.read_text() and "go-token" not in plan_cache.read_text(),
      (seen, again, mock.gets))
kept = json.loads(plan_cache.read_text())
for plan in kept["plans"]:
    plan["at"] -= 10 * 60000
    plan["tried"] = 0
plan_cache.write_text(json.dumps(kept))
mock.plan, mock.go_plan = {}, {}
stale = plan_usage()
plan_usage()
check("a failed plan check keeps the last answer, says its age and backs off",
      "checked 10m ago" in stale and "88% left" in stale and "Couldn't check: reported no limits" in stale
      and len(plan_gets()) == 2, (stale, mock.gets))

# Steering: the socket and child waits both watch stdin, so the composer
# refreshes during silence instead of on the next provider/tool event.
# Gates, not sleeps: the response and tool finish only when released.
gate = threading.Event()
def gated(handler):
    gate.wait(15)
    handler.sse(reply("First answer."))
mock.reset([
    gated,
    reply("Steered answer."),
    reply("Draft sent."),
    execute("s1", "until [ -e go ]; do sleep .02; done"),
    reply("Tool steered."),
    delayed("Never arrives.", 5),
    reply("After cancel."),
])
master, slave = pty.openpty()
fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))
proc = spawn_tty(slave)
os.close(slave)
buf = b""
read_until("Ask cinnamon…")
send("start\r")
read_until("Enter steers")
send("\x1b[200~use blue\nwith care\x1b[201~\rand keep testx\x7fs\runsent draft")
read_until("unsent draft")
wait_requests(1)
check("typing shows while the model is silent", len(mock.requests) == 1, len(mock.requests))
gate.set()
read_until("Steered answer.")
read_until("custom/mock-1")
messages = mock.requests[1][0]["messages"]
check("final-answer steering shares one request, in order",
      messages[-3:] == [{"role": "assistant", "content": "First answer."},
                        {"role": "user", "content": "use blue\nwith care"},
                        {"role": "user", "content": "and keep tests"}]
      and all("unsent" not in str(m.get("content")) for m in messages),
      messages)
send("\r")
read_until("Draft sent.")
check("unsent draft survives the turn",
      mock.requests[2][0]["messages"][-1] == {"role": "user", "content": "unsent draft"})

send("tool please\r")
read_until("until [ -e go ]")
send("tool guidance\r")
read_until("Queued")
check("typing shows while a tool is silent", len(mock.requests) == 4, len(mock.requests))
(tmp / "go").write_text("")
read_until("Tool steered.")
messages = mock.requests[4][0]["messages"]
check("tool result precedes steering, exactly once",
      messages[-2]["role"] == "tool"
      and messages[-1] == {"role": "user", "content": "tool guidance"}
      and sum(m.get("content") == "tool guidance" for m in messages) == 1,
      messages[-3:])

read_until("custom/mock-1")  # an earlier "Enter steers" may still be buffered
send("cancel please\r")
read_until("Enter steers")
send("lost guidance\r")
read_until("Queued")
wait_requests(6)
send(b"\x03")
read_until("Queued guidance not sent")
send("after cancel\r")
read_until("After cancel.")
check("cancel doesn't send queued guidance later",
      len(mock.requests) == 7
      and all("lost guidance" not in str(m.get("content"))
              for m in mock.requests[6][0]["messages"]),
      mock.requests[6][0]["messages"])
send("/quit\r")
check("steering session exits 0", proc.wait(timeout=5) == 0)

# File work shows inline through fd 3, while the model's result stays as it was.
(tmp / "inline.txt").write_text("first\nold line\nlast\n")
mock.reset([
    tool_call("i1", "read", json.dumps({"path": "inline.txt"}))[:-1]
    + tool_call("i1e", "edit", json.dumps({"path": "inline.txt", "old": "old line", "new": "new line"}), index=1)[:-1]
    + tool_call("i1w", "write", json.dumps({"path": "made.txt", "content": "hello\n"}), index=2)[:-1]
    + tool_call("i1x", "execute", json.dumps({"script": "exec 3>own.txt\nprintf 'ok\\n'\n"}), index=3),
    execute("i2", "m.agent 'child edit'"),
    tool_call("i3", "read", json.dumps({"path": "inline.txt"}))[:-1]
    + tool_call("i3e", "edit", json.dumps({"path": "inline.txt", "old": "first", "new": "1st"}), index=1),
    reply("child done."),
    reply("Inline done."),
])
master, slave = pty.openpty()
fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))
proc = spawn_tty(slave)
os.close(slave)
buf = b""
read_until("Ask cinnamon…")
send("show the work\r")
seen = re.sub(rb"\x1b\[[?0-9;]*[A-Za-z]", b"", read_until("Inline done."))
check("reads and edits show inline, a subagent's edits included",
      all(re.search(x.encode(), seen) for x in (
          "✓ Read     inline\\.txt:1-3", "✓ Edit     inline\\.txt +\\+1 -1", "2 - old line", "2 \\+ new line",
          "✓ Write    made\\.txt +1 line", "1 \\+ hello", "✓ Edit     inline\\.txt  subagent +\\+1 -1", "1 \\+ 1st"))
      and seen.count(b"Read     inline.txt:") == 1, seen)
check("a finished subagent shows its model, then its task below",
      re.search("✓ Subagent  Mock 1 · .*\\s+child edit\\s".encode(), seen) and b"system prompt" not in seen, seen)
check("inline rendering leaves the script's own fd 3 alone",
      (tmp / "own.txt").read_text() == "", mock.requests[1][0]["messages"][-2:])
send("/quit\r")
check("inline session exits 0", proc.wait(timeout=5) == 0)

# A language server colours what a script adds, and can't hold a session up.
lsp_bin = tmp / "lsp-bin"
lsp_bin.mkdir()
(lsp_bin / "zls").write_text("""#!/usr/bin/env python3
import json, os, sys, time
open(os.environ["FAKE_LSP_PID"], "w").write(str(os.getpid()))
if os.environ["FAKE_LSP"] == "silent":
    time.sleep(60)
def send(**m):
    body = json.dumps({"jsonrpc": "2.0", **m}).encode()
    sys.stdout.buffer.write(b"Content-Length: %d\\r\\n\\r\\n" % len(body) + body)
    sys.stdout.buffer.flush()
while line := sys.stdin.buffer.readline():
    size = int(line.split(b":")[1])
    sys.stdin.buffer.readline()
    m = json.loads(sys.stdin.buffer.read(size))
    if m.get("method") == "initialize":
        send(id=m["id"], result={"capabilities": {"semanticTokensProvider": {"legend": {"tokenTypes": ["parameter"]}}}})
    elif m.get("method") == "textDocument/semanticTokens/full":
        send(id="ask", method="workspace/configuration", params={"items": [{}]})
        send(id=m["id"], result={"data": [0, 6, 6, 0, 0]})
""")
(lsp_bin / "zls").chmod(0o755)
for kind in ("works", "silent"):
    lsp_pid = tmp / f"lsp-{kind}.pid"
    mock.reset([call_tool("l1", "write", path="colour.zig", content="const wanted = 1;\n"), reply("Coloured.")])
    master, slave = pty.openpty()
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))
    proc = spawn_tty(slave, environ={**env, "PATH": f"{lsp_bin}:{env['PATH']}", "FAKE_LSP": kind, "FAKE_LSP_PID": str(lsp_pid)})
    os.close(slave)
    buf = b""
    read_until("Ask cinnamon…")
    send("colour it\r")
    seen = read_until("Coloured.")
    check(f"a language server that {kind} leaves the card readable, coloured when it answers",
          b"1 + const wanted = 1;" in re.sub(rb"\x1b\[[?0-9;]*[A-Za-z]", b"", seen)
          and (b"38;5;180" in seen) == (kind == "works"), seen)
    send("/quit\r")
    check("the session exits 0", proc.wait(timeout=5) == 0)
    try:
        os.kill(int(lsp_pid.read_text()), 0)
        alive = True
    except ProcessLookupError:
        alive = False
    check("its server goes with it", not alive)

# Only an interactive session has cards to colour.
for flags in (["-p"], ["--json"]):
    lsp_pid = tmp / "lsp-headless.pid"
    mock.reset([tool_call("l1", "write", json.dumps({"path": "colour.zig", "content": "const wanted = 1;\n"}))[:-1]
                + tool_call("l1a", "execute", json.dumps({"script": "m.agent 'child write'"}), index=1),
                call_tool("l2", "write", path="child.zig", content="const wanted = 1;\n"),
                reply("Child wrote."), reply("Wrote.")])
    r = run(*flags, "write it", environ={**env, "PATH": f"{lsp_bin}:{env['PATH']}",
                                         "FAKE_LSP": "works", "FAKE_LSP_PID": str(lsp_pid)})
    check(f"{flags[0]} and its subagents never start a language server",
          r.returncode == 0 and len(mock.requests) == 4 and (tmp / "child.zig").exists()
          and not lsp_pid.exists(), (r.returncode, r.stderr))
    (tmp / "child.zig").unlink()

# A terminal outlives its script and turn, and the user can join the same one.
if shutil.which("tmux"):
    term_dir = tempfile.mkdtemp(prefix="sairen-tmux-")
    term_env = {**env, "TMUX_TMPDIR": term_dir}
    try:
        mock.reset([
            execute("t1", "m.term start job 'read -r word; echo got-$word'\nm.term send job blue\nm.term wait job got-blue 10"),
            execute("t2", "m.term wait job; m.term list; m.term read nope"),
            reply("Terminal done."),
        ])
        r = run("-p", "use a terminal", environ=term_env, timeout=30)
        results = [m["content"] for m in mock.requests[2][0]["messages"] if m["role"] == "tool"]
        check("a terminal keeps its screen between turns",
              r.returncode == 0 and "got-blue" in results[0] and "got-blue" in results[1]
              and "job\tdetached" in results[1] and 'no terminal "nope"' in results[1]
              and "m.term start NAME" in mock.requests[0][0]["messages"][0]["content"]
              and "m.browser" not in mock.requests[0][0]["messages"][0]["content"], (r.stderr, results))
        # A background job reports to the agent that started it.
        mock.reset([
            execute("j1", "export WORD=blue\nm.term job build 'sleep .5; pwd; echo $WORD-$((40+2)); false | true'\n"
                          "m.term job build true || true\nm.term list\nm.term wait build '' 5 >/dev/null\nm.term list\nm.inbox wait 5"),
            execute("j2", "m.term job build 'seq 100'\nm.inbox wait 5"),
            execute("j3", "m.term job job true || true\nm.term job slow 'sleep 60'\nm.term stop slow"),
            reply("Built."),
        ])
        r = run("-p", "build in the background", environ=term_env, timeout=30)
        last = mock.requests[-1][0]["messages"]
        results = [m["content"] for m in last if m["role"] == "tool"]
        reports = [m["content"] for m in last if m["role"] == "user" and "background job build" in m["content"]]
        check("a job reports its status and output to its agent",
              r.returncode == 0 and len(reports) == 2 and "The job failed with exit 1 after " in reports[0]
              and str(tmp) in reports[0] and "blue-42" in reports[0], (r.stderr, results, reports))
        check("a running job is listed, waited for and not replaced",
              "\tjob running" in results[0] and "still running" in results[0]
              and "\tjob failed with exit 1 after " in results[0], results)
        check("a finished job's name can be reused, and only its last lines come back",
              "The job finished after " in reports[1] and reports[1].endswith("\n99\n100")
              and "\n70\n" not in reports[1] and "blue-42" not in reports[1], reports)
        check("a job can't take over a terminal, and stopping one is silent",
              "isn't a finished job" in results[2] and "stopped slow" in results[2]
              and not any("background job slow" in str(m["content"]) for m in last), results)

        mock.reset([execute("j4", "m.term job nightly 'sleep 1; echo compiled'"), reply("Started it."), reply("Saw the build.")])
        master, slave = pty.openpty()
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 100, 0, 0))
        proc = spawn_tty(slave, environ=term_env)
        os.close(slave)
        buf = b""
        read_until("Ask cinnamon…")
        send("start the build\r")
        read_until("Started it.")
        read_until("NIGHTLY > finished after")
        read_until("Saw the build.")
        check("a finished job starts a turn in an idle session",
              len(mock.requests) == 3 and mock.requests[2][0]["messages"][-1]["content"].endswith("compiled"), mock.requests[-1])
        collect(.3)
        if shutil.which("timeout") or shutil.which("gtimeout"):
            mock.reset([
                execute("w1", "m.term watch login 12 'echo private-output; test -f verified'"),
                reply("Waiting for verification."), reply("Verification received."),
            ])
            send("watch verification\r")
            read_until("Waiting for verification.")
            (tmp / "verified").touch()
            read_until("Verification received.")
            report = mock.requests[-1][0]["messages"][-1]["content"]
            check("verification wakes an idle session once without forwarding check output",
                  len(mock.requests) == 3 and report.endswith("check passed")
                  and "private-output" not in report, report)
        collect(.3)
        send("/quit\r")
        check("a session with a job exits cleanly", proc.wait(timeout=5) == 0)
        if shutil.which("timeout") or shutil.which("gtimeout"):
            mock.reset([
                execute("w2", "m.term watch stuck 1 'sleep 30'\nm.inbox wait 5"),
                execute("w3", "m.term watch broken 10 'exit 7'\nm.inbox wait 5"),
                execute("w4", "m.term watch cancel 12 'echo $$ > probe.pid; exec sleep 10'\n"
                              "for i in {1..50}; do test -s probe.pid && break; sleep .05; done\n"
                              "m.term stop cancel\nsleep .5\n"
                              "if ! kill -0 $(cat probe.pid) 2>/dev/null; then echo probe-stopped; fi"),
                reply("Not verified."),
            ])
            r = run("-p", "check watcher failures", environ=term_env, timeout=20)
            reports = [m["content"] for m in mock.requests[-1][0]["messages"]
                       if m["role"] == "user" and "background job" in m["content"]]
            check("a hung check times out and a permanent error stops immediately",
                  r.returncode == 0 and len(reports) == 2 and "watch timed out" in reports[0]
                  and "check failed with exit 7" in reports[1], reports)
            check("stopping a watch terminates its active check",
                  (tmp / "probe.pid").exists() and "probe-stopped" in mock.requests[-1][0]["messages"][-1]["content"],
                  mock.requests[-1][0]["messages"][-1])
        master, slave = pty.openpty()
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))
        proc = spawn_tty(slave, [SAIREN, "terminal", "job"], term_env)
        os.close(slave)
        buf = b""
        read_until("got-blue")
        send("echo from-$((40+2))\r")
        read_until("from-42")
        send(b"\x02d")
        check("srn terminal joins the same terminal and can leave it", proc.wait(timeout=5) == 0)
    finally:
        subprocess.run(["tmux", "-L", "sairen", "kill-server"], env=term_env, capture_output=True)
        shutil.rmtree(term_dir, ignore_errors=True)

# Live work: a silent request, then parallel children blocked in their own
# scripts. Their tasks and commands come back through fd 3; the terminal
# keeps ticking without taking the composer away.
def paced_agents(handler):
    time.sleep(.35)
    handler.sse(execute("a1", """m.parallel <<'JOBS'
m.agent <<'TASK'
inspect auth
TASK
---
m.agent <<'TASK'
inspect tools
TASK
JOBS
""") + [{"choices": [], "usage": {"completion_tokens": 80}}])
mock.reset([
    paced_agents,
    execute("b1", "until [ -e agents-go ]; do sleep .02; done")
        + [{"choices": [], "usage": {"prompt_tokens": 33900, "completion_tokens": 100}}],
    execute("b2", "until [ -e agents-go ]; do sleep .02; done"),
    reply("child done."),
    reply("child done."),
    reply("Agents joined."),
])
master, slave = pty.openpty()
fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))
proc = spawn_tty(slave)
os.close(slave)
buf = b""
read_until("Ask cinnamon…")
send("delegate quietly\r")
seen = read_until("inspect auth")
read_until("inspect tools")
read_until("agents-go")
send("still typing")
seen += collect(.55)
if b"17%" not in seen:
    seen += read_until("17%")
check("a subagent row shows its share of the context window", b"17%" in seen, seen)
check("silent tools and subagents keep showing their work",
      b"Waiting for model" in seen and b"Running" in seen
      and b"tok/s" in seen and b"inspect auth" in seen
      and b"inspect tools" in seen and b"agents-go" in seen
      and b"still typing" in seen
      and sum(glyph.encode() in seen for glyph in "⠋⠙⠸⢰⣠⣄⡆⠇") >= 4,
      seen)
(tmp / "agents-go").write_text("")
read_until("Agents joined.")
# Ordinary keys queue safely across the turn boundary; a signal here
# would race the switch back to prompt mode.
send("\x7f" * len("still typing") + "/quit\r")
check("live subagents still return only their answers",
      proc.wait(timeout=5) == 0 and len(mock.requests) == 6
      and mock.requests[5][0]["messages"][3]["content"] ==
          "child done.\nchild done.\n",
      mock.requests)

# Queueing: a draft starting with -> is held until the turn is over,
# then every task gets a turn of its own. A cancelled turn drops the queue.
queue_gate = threading.Event()
def queue_first(handler):
    queue_gate.wait(15)
    handler.sse(reply("First done."))
mock.reset([queue_first, reply("Second done."), reply("Third done."),
            delayed("Never arrives.", 5), reply("Must not run.")])
master, slave = pty.openpty()
fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 100, 0, 0))
proc = spawn_tty(slave)
os.close(slave)
buf = b""
read_until("Ask cinnamon…")
send("start\r")
read_until("-> queues")
send("-> second task")
read_until("Queue · ")
send("\r")
read_until("1 queued")
send("-> third task")
read_until("Queue · ")
send("\r")
read_until("2 queued")
queue_gate.set()
read_until("Second done.")
read_until("Third done.")
read_until("custom/mock-1")
bodies = [json.dumps(r[0]) for r in mock.requests]
check("queued tasks run after the turn, one turn each, in order",
      len(bodies) == 3 and "second task" not in bodies[0]
      and "second task" in bodies[1] and "third task" not in bodies[1]
      and "third task" in bodies[2], bodies)
send("slow\r")
read_until("-> queues")
send("-> dropped task")
read_until("Queue · ")
send("\r")
read_until("1 queued")
send(b"\x03")
read_until("not sent")
time.sleep(0.3)
send("/exit\r")
check("a cancelled turn drops its queue",
      proc.wait(timeout=5) == 0 and len(mock.requests) <= 4
      and "dropped task" not in json.dumps([r[0] for r in mock.requests]), mock.requests)

# Double Ctrl-C at a prompt exits, keeping the slave open so its termios
# can be compared afterwards.
master2, slave2 = pty.openpty()
before = termios.tcgetattr(slave2)
proc = spawn_tty(slave2)
def drain2(seconds):
    # A real terminal reads its frames; an unread PTY would fill up
    # and block the editor before it saw a key.
    deadline = time.time() + seconds
    while time.time() < deadline:
        ready, _, _ = select.select([master2], [], [], .02)
        if ready: os.read(master2, 65536)
drain2(0.3)
os.write(master2, b"\x03")           # first tap arms the exit window
drain2(0.2)
os.write(master2, b"\x03")           # second exits
code = proc.wait(timeout=5)
check("double ctrl-c exits", code in (0, -signal.SIGINT, 130), code)
check("terminal restored after double ctrl-c",
      termios.tcgetattr(slave2) == before,
      (before, termios.tcgetattr(slave2)))

# Commands exist only at the interactive prompt, not in headless input.
mock.reset([reply("Headless slash.")])
r = run("-p", "/new", stdin="./script")
check("headless slash text stays a prompt",
      r.returncode == 0 and "Headless slash." in r.stdout
      and mock.requests[0][0]["messages"][-1]["content"] == "/new\n\n./script",
      (r.returncode, r.stdout, r.stderr, mock.requests))

# --- Anthropic Messages -------------------------------------------------------
(tmp / "AGENTS.md").write_text("Always frob the widget.")
mock.reset([
    [{"type": "message_start"},
     {"type": "content_block_start", "index": 0, "content_block": {"type": "thinking"}},
     {"type": "content_block_delta", "index": 0, "delta": {"type": "thinking_delta", "thinking": "hmm"}},
     {"type": "content_block_start", "index": 1, "content_block": {"type": "tool_use", "id": "toolu_1", "name": "read"}},
     {"type": "content_block_delta", "index": 1, "delta": {"type": "input_json_delta", "partial_json": "{\"path\": \"f.t"}},
     {"type": "content_block_delta", "index": 1, "delta": {"type": "input_json_delta", "partial_json": "xt\"}"}},
     {"type": "message_delta", "delta": {"stop_reason": "tool_use"}},
     {"type": "message_stop"}],
    [{"type": "content_block_start", "index": 0, "content_block": {"type": "text"}},
     {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "Anthropic done."}},
     {"type": "message_delta", "delta": {"stop_reason": "end_turn"}},
     {"type": "message_stop"}],
])
r = run("--protocol", "anthropic", "-p", "read it")
check("anthropic tool loop", r.returncode == 0 and "Anthropic done." in r.stdout, (r.returncode, r.stdout, r.stderr))
body = mock.requests[1][0]
check("anthropic history shape",
      "input_schema" in body["tools"][0] and isinstance(body["system"], str)
      and "Use the read, write, edit and patch tools directly" in body["system"]
      and "Project instructions (AGENTS.md):\nAlways frob" in body["system"]
      and [t["name"] for t in body["tools"]] == ["execute", "search", "read", "write", "edit", "patch"]
      and body["tools"][-1].get("cache_control") == {"type": "ephemeral"}
      and mock.requests[0][0]["messages"][0]["content"][0].get("cache_control") == {"type": "ephemeral"}
      and "cache_control" not in body["messages"][0]["content"][0]
      and body["messages"][2]["content"][0].get("cache_control") == {"type": "ephemeral"}
      and body["messages"][1]["content"][-1]["type"] == "tool_use"
      and body["messages"][2]["content"][0]["tool_use_id"] == "toolu_1"
      and "gamma" in body["messages"][2]["content"][0]["content"], body)

# --- OpenAI Responses ---------------------------------------------------------
mock.reset([
    [{"type": "response.created"},
     {"type": "response.output_item.added", "output_index": 1,
      "item": {"type": "function_call", "call_id": "call_1", "name": "execute", "arguments": ""}},
     {"type": "response.function_call_arguments.delta", "output_index": 1, "delta": "{\"script\": \"echo resp"},
     {"type": "response.function_call_arguments.delta", "output_index": 1, "delta": "onses\"}"},
     {"type": "response.completed"}],
    [{"type": "response.output_text.delta", "delta": "Responses done."},
     {"type": "response.completed"}],
])
r = run("--protocol", "responses", "-p", "run it")
check("responses tool loop", r.returncode == 0 and "Responses done." in r.stdout, (r.returncode, r.stdout, r.stderr))
body = mock.requests[1][0]
kinds = [(i.get("type"), i.get("role")) for i in body["input"]]
check("responses history shape",
      body["store"] is False and [t["name"] for t in body["tools"]] == ["execute", "search", "read", "write", "edit", "patch"]
      and "Use the read, write, edit and patch tools directly" in body["input"][0]["content"][0]["text"]
      and "Project instructions (AGENTS.md):\nAlways frob" in body["input"][0]["content"][0]["text"]
      and ("function_call", None) in kinds and ("function_call_output", None) in kinds
      and "responses" in body["input"][-1]["output"], body)
(tmp / "AGENTS.md").unlink()

# --- credential store -----------------------------------------------------------
def bare(*args, stdin=None):
    return subprocess.run([SAIREN, *args], cwd=tmp, env=env, input=stdin,
                          capture_output=True, text=True, timeout=10)

r = bare("login", "groq", "--base-url", mock.url, "--model", "mock-1", "--api-key", "-", stdin="secret-key\n")
check("api key login", r.returncode == 0 and "Signed in to Groq" in r.stdout, (r.stdout, r.stderr))
auth_file = tmp / "config" / "auth.json"
check("credential file is 0600", auth_file.stat().st_mode & 0o777 == 0o600, oct(auth_file.stat().st_mode))
r = bare("providers")
provider_ids = []
for line in r.stdout.splitlines()[1:]:
    if not line.strip():
        break
    fields = line.split()
    provider_ids.append(fields[1] if fields[0] == "*" else fields[0])
expected_providers = [
    "claude", "chatgpt", "copilot", "muse-code", "antigravity", "mistral-vibe",
    "openrouter", "opencode-go",
    "anthropic", "openai",
    "google", "xai", "deepseek", "mistral", "groq", "cerebras", "together",
    "fireworks", "fireworks-nexus", "nvidia", "huggingface", "moonshot", "zai", "baseten",
    "deepinfra", "inception", "minimax", "nebius", "novita", "ollama-cloud",
    "ovhcloud", "sambanova", "scaleway", "siliconflow", "venice", "vercel",
    "muse", "stepfun", "stepfun-plan",
    "ollama", "lmstudio", "llamacpp",
]
check("providers lists the complete catalog once with auth methods",
      provider_ids == expected_providers and len(set(provider_ids)) == len(expected_providers)
      and "*  groq" in r.stdout and "key saved" in r.stdout
      and "oauth/key" in r.stdout and "local/key" in r.stdout
      and "NVIDIA_API_KEY" in r.stdout and "AI_GATEWAY_API_KEY" in r.stdout
      and "OPENCODE_API_KEY" in r.stdout,
      r.stdout)
r = bare("models", "groq")
check("models lists endpoint models", r.stdout == "mock-1\nmock-2\n", (r.stdout, r.stderr))
mock.reset([execute("c1", "m.agent 'child task'"), reply("child answer"),
            reply("Saved key worked.")])
r = bare("-p", "go")
check("saved default provider and its subagent resolve the same key",
      r.returncode == 0 and "Saved key worked." in r.stdout
      and len(mock.requests) == 3
      and all(h.get("Authorization") == "Bearer secret-key" for _, h in mock.requests)
      and all(body["model"] == "mock-1" for body, _ in mock.requests),
      (r.stdout, r.stderr, mock.requests))
r = bare("login", "groq", "--api-key", "argv-secret")
check("argv keys refused", r.returncode == 2)
r = bare("logout", "groq")
check("logout", r.returncode == 0 and "groq" not in json.loads(auth_file.read_text())["providers"])

# Account-only providers are covered with synthetic OAuth credentials in the
# Zig tests. Every provider that accepts a key, including local servers,
# logs in here and must send that exact key to its models endpoint.
mock.reset([])
key_providers = expected_providers[expected_providers.index("openrouter"):]
failures = []
for ident in key_providers:
    args = ["login", ident, "--base-url", mock.url]
    if ident in {"ollama", "lmstudio", "llamacpp"}:
        args += ["--model", "local-model"]
    r = bare(*args, "--api-key", "-", stdin=f"fake-{ident}\n")
    if r.returncode != 0 or "Model:" not in r.stdout:
        failures.append((ident, "login", r.returncode, r.stdout, r.stderr))
        continue
    r = bare("models", ident)
    prefix = "auto\n" if ident == "fireworks-nexus" else ""
    if r.returncode != 0 or r.stdout != prefix + "mock-1\nmock-2\n":
        failures.append((ident, "models", r.returncode, r.stdout, r.stderr))
def routed(i, ident):
    path, headers = mock.gets[i]
    if path != "/v1/models":
        return False
    if ident == "anthropic":
        return headers.get("x-api-key") == f"fake-{ident}"
    return headers.get("Authorization") == f"Bearer fake-{ident}"
check("all key and local providers log in and route credentials",
      not failures and len(mock.gets) == len(key_providers)
      and all(routed(i, ident) for i, ident in enumerate(key_providers)),
      (failures, mock.gets))

for ident, model in (("fireworks", "accounts/fireworks/models/glm-5p3-flash"),
                     ("fireworks-nexus", "auto")):
    mock.reset([reply("ok")])
    r = bare("--provider", ident, "-p", "go")
    check(f"{ident} keeps its own default model and key",
          r.returncode == 0 and len(mock.requests) == 1
          and mock.requests[0][0]["model"] == model
          and mock.requests[0][1].get("Authorization") == f"Bearer fake-{ident}",
          (r.stdout, r.stderr, mock.requests))

# OpenCode Go refuses a request that doesn't name its conversation, and
# its catalog carries decision and embedding models beside the chat ones.
mock.models = [
    {"id": "glm-5.3-flash", "type": "chat", "limit": {"context": 1000000, "output": 131072},
     "capabilities": {"reasoning": {"supported": True, "effort": ["low", "high", "max"]}}},
    {"id": "claude-haiku-5-5", "type": "chat",
     "capabilities": {"reasoning": {"supported": True, "toggle": True,
                                     "effort": ["low", "medium", "high", "xhigh", "max"]}}},
    {"id": "minimax-m3", "type": "chat",
     "capabilities": {"reasoning": {"supported": True, "toggle": True}}},
    {"id": "jev-1.16", "type": "decision"},
    {"id": "text-embedding-3-small", "type": "embedding"},
]
r = bare("models", "opencode-go")
levels = bare("models", "--sairen-levels", "opencode-go")
decisions = bare("models", "--sairen-decision", "opencode-go")
check("Go lists only its chat models, with the levels it publishes",
      r.stdout == "glm-5.3-flash\nclaude-haiku-5-5\nminimax-m3\n"
      and levels.stdout == "glm-5.3-flash\tlow,high,max\n"
                            "claude-haiku-5-5\toff,low,medium,high,xhigh,max\n"
                            "minimax-m3\toff,on\n"
      and decisions.stdout == "jev-1.16\n",
      (r.stdout, levels.stdout, levels.stderr, decisions.stdout, decisions.stderr))
mock.models = [{"id": "mock-1", "context_window": 200000}, {"id": "mock-2"}]
# The parent reasons, delegates, then continues. Its two requests are one
# conversation and the child's is another, and DeepSeek-style reasoning
# has to go back with the tool call it led to.
mock.reset([[chunk({"reasoning_content": "go reasoning"}), *execute("c1", "m.agent 'child task'")],
            reply("child answer"), reply("Go worked.")])
r = bare("--provider", "opencode-go", "--thinking", "low", "-p", "go")
sessions = [h.get("x-opencode-session", "") for _, h in mock.requests]
check("Go requests name one conversation each, subagents included",
      r.returncode == 0 and "Go worked." in r.stdout and len(mock.requests) == 3
      and all(re.fullmatch(r"ses_[0-9a-f]{32}", s) for s in sessions)
      and sessions[0] == sessions[2] != sessions[1]
      and all(h.get("Authorization") == "Bearer fake-opencode-go" for _, h in mock.requests)
      and all(h.get("user-agent") == "cinnamon" for _, h in mock.requests)
      and all(body["model"] == "glm-5.3-flash" for body, _ in mock.requests)
      and mock.requests[0][0]["reasoning_effort"] == "low"
      and any(m.get("reasoning_content") == "go reasoning"
              for m in mock.requests[2][0]["messages"]),
      (r.stdout, r.stderr, sessions, mock.requests))
# Nobody else gets the header, however the conversation was reached.
mock.reset([reply("plain")])
r = run("-p", "go")
check("a provider that never asked gets no session header",
      r.returncode == 0 and "x-opencode-session" not in mock.requests[0][1], mock.requests)

# The reported bug: NVIDIA is the saved default and has a key, but no model
# was ever chosen. Bare sairen must still open and use the catalog default.
r = bare("login", "nvidia", "--base-url", mock.url, "--api-key", "-",
         stdin="fake-nvidia\n")
check("NVIDIA login needs no model",
      r.returncode == 0 and "Model: qwen/qwen4-35b-a3b" in r.stdout
      and "model" not in json.loads(auth_file.read_text())["providers"]["nvidia"],
      (r.stdout, r.stderr, auth_file.read_text()))
mock.reset([reply("NVIDIA worked.")])
master, slave = pty.openpty()
fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))
proc = spawn_tty(slave, [SAIREN])
os.close(slave)
buf = b""
header = read_until("nvidia/qwen/qwen4-35b-a3b")
send("go\r")
read_until("NVIDIA worked.")
send(b"\x03")
time.sleep(0.2)
send(b"\x03")
# A tap that lands idle but before raw mode exits 130 from the signal
# handler; the editor's double tap returns 0. Either way it exits.
check("bare cinnamon opens with NVIDIA and no saved model",
      proc.wait(timeout=5) in (0, 130)
      and b"nvidia/qwen/qwen4-35b-a3b" in header
      and mock.requests[0][0]["model"] == "qwen/qwen4-35b-a3b"
      and mock.requests[0][1].get("Authorization") == "Bearer fake-nvidia",
      (header, mock.requests))

bare("login", "nvidia", "--base-url", mock.url, "--model", "saved-model",
     "--api-key", "-", stdin="fake-nvidia\n")
mock.reset([reply("Saved.")])
r = bare("-p", "go")
check("saved NVIDIA model beats the default",
      r.returncode == 0 and mock.requests[0][0]["model"] == "saved-model", r.stderr)
mock.reset([reply("Explicit.")])
r = bare("--model", "explicit-model", "-p", "go")
check("explicit NVIDIA model beats the saved model",
      r.returncode == 0 and mock.requests[0][0]["model"] == "explicit-model", r.stderr)

# Listing models doesn't need a model, with or without a provider ID.
bare("logout", "ollama")
bare("login", "ollama", "--base-url", mock.url, stdin="")
r = bare("models")
check("models works for a local default with no model",
      r.returncode == 0 and r.stdout == "mock-1\nmock-2\n", (r.stdout, r.stderr))

# A bare --base-url names the endpoint, not the saved default, and the
# custom endpoint doesn't get a catalog credential.
other = Mock()
try:
    gets_before = len(mock.gets)
    r = bare("models", "--base-url", other.url)
    check("bare models queries its --base-url without a catalog key",
          r.returncode == 0 and r.stdout == "mock-1\nmock-2\n"
          and len(mock.gets) == gets_before
          and len(other.gets) == 1 and other.gets[0][0] == "/v1/models"
          and "Authorization" not in other.gets[0][1]
          and "x-api-key" not in other.gets[0][1],
          (r.stdout, r.stderr, mock.gets, other.gets))
finally:
    other.server.shutdown()

# --- inference modes ------------------------------------------------------------
def run_usage(environ, *args):
    return subprocess.run([SAIREN, "usage", *args], cwd=tmp, env=environ,
                          capture_output=True, text=True, timeout=10)

r = bare("modes")
check("modes covers every provider",
      r.returncode == 0 and [l.split()[0] for l in r.stdout.splitlines()[1:len(expected_providers) + 1]] == expected_providers,
      r.stdout)
sent = {}
for ident, mode, model in (
        ("openai", "flex", "m"), ("groq", "priority", "m"), ("fireworks", "spot", "m"),
        ("fireworks", "ultrafast", "accounts/fireworks/models/x"),
        ("google", "standard", "m"), ("vercel", "priority", "m"),
        ("huggingface", "fast", "a/b")):
    mock.reset([reply("Mode ran.")])
    r = bare("--provider", ident, "--base-url", mock.url, "--model", model, "--mode", mode, "-p", "go")
    body = mock.requests[0][0] if mock.requests else {}
    sent[ident, mode] = (r.returncode, body.get("model"), body.get("service_tier"), body.get("providerOptions"))
check("each provider gets its own form of a mode", sent == {
    ("openai", "flex"): (0, "m", "flex", None),
    ("groq", "priority"): (0, "m", "performance", None),
    ("fireworks", "spot"): (0, "m", "spot", None),
    ("fireworks", "ultrafast"): (0, "accounts/fireworks/routers/x-ultrafast", None, None),
    ("google", "standard"): (0, "m", "standard", None),
    ("vercel", "priority"): (0, "m", None, {"gateway": {"serviceTier": "priority"}}),
    ("huggingface", "fast"): (0, "a/b:fastest", None, None)}, sent)
mock.reset([(400, "unknown field stream_options"), execute("c1", "m.agent 'child task'"),
            reply("child"), reply("Parent done.")])
r = run("--mode", "flex", "-p", "go", environ={**env, "SAIREN_MODE": "spot"})
check("the flag beats SAIREN_MODE, survives the usage retry, and reaches subagents",
      r.returncode == 0 and len(mock.requests) == 4
      and all(b.get("service_tier") == "flex" for b, _ in mock.requests), (r.stderr, mock.requests))
mock.reset([])
r = bare("--provider", "deepseek", "--base-url", mock.url, "--mode", "flex", "-p", "go")
check("an unsupported mode fails before any request",
      r.returncode == 1 and "no flex mode" in r.stderr and not mock.requests, r.stderr)
mock.reset([[{**chunk({"content": "Downgraded."}), "service_tier": "default"}, finish()]])
r = run("--mode", "flex", "-p", "go")
check("a downgrade is reported", r.returncode == 0 and "provider reported default" in r.stderr, r.stderr)
mock.reset([(403, "not enabled")])
r = bare("--provider", "groq", "--base-url", mock.url, "--model", "m", "--mode", "flex", "-p", "go")
mock.reset([(404, "no such model")])
v = bare("--provider", "novita", "--base-url", mock.url, "--model", "m", "--mode", "fast", "-p", "go")
check("a refusal names the mode and any swapped model",
      "HTTP 403 in flex mode: not enabled" in r.stderr
      and "HTTP 404 in fast mode as m-highspeed: no such model" in v.stderr, (r.stderr, v.stderr))
mode_env = {**env, "XDG_STATE_HOME": str(tmp / "mode-state")}
flexed = {**chunk({"content": "Cheap."}), "service_tier": "flex"}
downgraded = {**chunk({"content": "Full price."}), "service_tier": "default"}
mock.reset([[flexed, finish()], [downgraded, finish()], reply("Plain.")])
run("--mode", "flex", "-p", "go", environ=mode_env)
run("--mode", "flex", "-p", "go", environ=mode_env)
run("-p", "go", environ=mode_env)
split = json.loads(run_usage(mode_env, "--json").stdout)["models"]
check("usage separates modes and downgrades",
      sorted((m.get("mode", ""), m.get("served", ""), m["requests"]) for m in split)
      == [("", "", 1), ("flex", "", 1), ("flex", "default", 1)]
      and "[flex, served default]" in run_usage(mode_env, "--tokens").stdout, split)
r = subprocess.run([SAIREN, "--sairen-window"], cwd=tmp, env=env, capture_output=True, text=True, timeout=10,
                   input=json.dumps({"url": mock.url + "/models", "model": "mock-1-fast",
                                     "base_model": "mock-1", "user_agent": "t", "headers": []}))
check("an unlisted variant uses its base model's context limit", r.stdout == "200000\n", (r.stdout, r.stderr))
mock.reset([(498, "capacity_exceeded", {"Retry-After": "0.01"}), reply("Capacity came back.")])
r = run("--mode", "flex", "-p", "go")
check("exhausted flex capacity is retried in the same mode",
      r.returncode == 0 and [b.get("service_tier") for b, _ in mock.requests] == ["flex"] * 2, r.stderr)

mock.reset([reply("First answer."), reply("Second answer.")])
master, slave = pty.openpty()
fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))
proc = spawn_tty(slave)
os.close(slave)
buf = b""
read_until("Ask cinnamon…")
send("one\r")
read_until("First answer.")
send("/mode flex\r")
read_until("flex")
time.sleep(0.2)
send("two\r")
read_until("Second answer.")
send("/exit\r")
one, two = (b for b, _ in mock.requests)
check("/mode switches mid-conversation without touching the history",
      proc.wait(timeout=5) == 0 and "service_tier" not in one and two.get("service_tier") == "flex"
      and two["messages"][:len(one["messages"])] == one["messages"], (one, two))


# --- thinking -----------------------------------------------------------------
r = bare("thinking")
check("thinking covers every provider",
      r.returncode == 0 and [l.split()[0] for l in r.stdout.splitlines()[1:len(expected_providers) + 1]] == expected_providers
      and "auto, off, low, medium, high, max" in r.stdout, r.stdout)
sent = {}
for ident, level, model in (
        ("openrouter", "xhigh", "some/model"), ("zai", "low", "glm-5.3-flash"),
        ("novita", "off", "qwen/qwen4-35b-a3b"), ("siliconflow", "high", "Qwen/Qwen3.6-35B-A3B"),
        ("inception", "instant", "mercury-3"), ("deepseek", "off", "deepseek-flash"),
        ("mistral", "high", "mistral-small-latest"), ("nvidia", "off", "qwen/qwen4-35b-a3b")):
    mock.reset([reply("Thought.")])
    r = bare("--provider", ident, "--base-url", mock.url, "--model", model, "--thinking", level, "-p", "go")
    body = mock.requests[0][0] if mock.requests else {}
    sent[ident] = (r.returncode, {k: body.get(k) for k in
                   ("reasoning_effort", "reasoning", "thinking", "enable_thinking",
                    "thinking_budget", "chat_template_kwargs") if k in body})
check("each provider gets its own form of a level", sent == {
    "openrouter": (0, {"reasoning": {"effort": "xhigh"}}),
    "zai": (0, {"thinking": {"type": "enabled"}, "reasoning_effort": "low"}),
    "novita": (0, {"enable_thinking": False}),
    "siliconflow": (0, {"enable_thinking": True, "thinking_budget": 16384}),
    "inception": (0, {"reasoning_effort": "instant"}),
    "deepseek": (0, {"reasoning_effort": "none"}),
    "mistral": (0, {"reasoning_effort": "high"}),
    "nvidia": (0, {"chat_template_kwargs": {"enable_thinking": False}})}, sent)
mock.reset([])
r = run("--protocol", "anthropic", "--model", "claude-sonnet-4-6", "--thinking", "xhigh", "-p", "go")
check("a level in a model's gap fails before any request",
      r.returncode == 1 and "has no xhigh thinking" in r.stderr
      and "auto, off, low, medium, high, max" in r.stderr and not mock.requests, r.stderr)

# Signed thinking returns in order, empty text and all, because dropping
# it is what used to lose Claude's reasoning at every tool call.
mock.reset([
    [{"type": "message_start"},
     {"type": "content_block_start", "index": 0, "content_block": {"type": "thinking", "thinking": "", "signature": ""}},
     {"type": "content_block_delta", "index": 0, "delta": {"type": "signature_delta", "signature": "sig-1"}},
     {"type": "content_block_start", "index": 1, "content_block": {"type": "tool_use", "id": "toolu_1", "name": "execute"}},
     {"type": "content_block_delta", "index": 1, "delta": {"type": "input_json_delta", "partial_json": '{"script": "echo hi"}'}},
     {"type": "message_delta", "delta": {"stop_reason": "tool_use"}},
     {"type": "message_stop"}],
    [{"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "Claude done."}},
     {"type": "message_stop"}],
])
r = run("--protocol", "anthropic", "--model", "claude-sonnet-4-6", "--thinking", "max", "-p", "go")
one, two = (b for b, _ in mock.requests)
check("adaptive thinking and effort go out, and the signed block comes back",
      r.returncode == 0 and one["thinking"] == {"type": "adaptive"}
      and one["output_config"] == {"effort": "max"}
      and two["messages"][1]["content"][0] == {"type": "thinking", "thinking": "", "signature": "sig-1"}
      and two["messages"][1]["content"][1]["type"] == "tool_use", (r.stderr, one, two))
mock.reset([
    [{"type": "response.output_item.done", "output_index": 0,
      "item": {"type": "reasoning", "id": "rs_1", "summary": [], "encrypted_content": "blob"}},
     {"type": "response.output_item.added", "output_index": 1,
      "item": {"type": "function_call", "call_id": "call_1", "name": "execute", "arguments": '{"script": "echo hi"}'}},
     {"type": "response.completed"}],
    [{"type": "response.output_text.delta", "delta": "Responses done."},
     {"type": "response.completed"}],
])
r = run("--protocol", "responses", "--model", "gpt-5.6-sol", "--thinking", "xhigh", "-p", "go")
one, two = (b for b, _ in mock.requests)
check("Responses effort goes out and encrypted reasoning returns",
      r.returncode == 0 and one["reasoning"] == {"effort": "xhigh"}
      and {"type": "reasoning", "id": "rs_1", "summary": [], "encrypted_content": "blob"} in two["input"],
      (r.stderr, one, two))

# A subagent keeps its parent's level, and --thinking sets its own.
mock.reset([execute("c1", "m.agent 'child'\nm.agent --thinking low 'quick'"),
            reply("child"), reply("quick"), reply("Parent done.")])
r = run("--thinking", "high", "-p", "go", environ={**env, "SAIREN_THINKING": "off"})
check("the flag beats SAIREN_THINKING, reaches subagents, and m.agent can lower it",
      r.returncode == 0
      and [b.get("reasoning_effort") for b, _ in mock.requests] == ["high", "high", "low", "high"],
      (r.stderr, mock.requests))

# The catalog names a model's levels where the table can't keep up.
mock.models = [{"id": "mock-1", "context_window": 200000,
                "reasoning": {"supported_efforts": ["low", "high", "max"], "mandatory": False}},
               {"id": "mock-2"}]
r = subprocess.run([SAIREN, "--sairen-window"], cwd=tmp, env=env, capture_output=True, text=True, timeout=10,
                   input=json.dumps({"url": mock.url + "/models", "provider": "openrouter", "model": "mock-1",
                                     "base_model": "mock-1", "user_agent": "t", "headers": []}))
check("the window lookup also brings published thinking levels",
      r.stdout == "200000\nlow,high,max\n", (r.stdout, r.stderr))
mock.models = [{"id": "mock-1", "context_window": 200000}, {"id": "mock-2"}]

# Shift-Tab in the composer, with a draft already typed.
mock.reset([reply("First answer."), reply("Second answer.")])
master, slave = pty.openpty()
fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))
proc = spawn_tty(slave)
os.close(slave)
buf = b""
read_until("Ask cinnamon…")
send("one")
send("\x1b[Z\x1b[Z")          # auto -> off -> minimal
read_until("Thinking: minimal")
send("\r")
read_until("First answer.")
send("/thinking high\r")
read_until("custom/mock-1 · high")
send("two\r")
read_until("Second answer.")
send("/thinking xhigh\r")
read_until("custom/mock-1 · xhigh")
send("/exit\r")
one, two = (b for b, _ in mock.requests)
check("Shift-Tab cycles thinking without touching the draft, and /thinking sets it",
      proc.wait(timeout=5) == 0 and one.get("reasoning_effort") == "minimal"
      and one["messages"][-1]["content"] == "one" and two.get("reasoning_effort") == "high"
      and two["messages"][:len(one["messages"])] == one["messages"], (one, two))


# A saved level, a role's own, and a model change that can't keep it.
think_env = {**env, "SAIREN_CONFIG_DIR": str(tmp / "thinking-config")}
def thought(*args):
    return subprocess.run([SAIREN, *args], cwd=tmp, env=think_env,
                          capture_output=True, text=True, timeout=10)
for args in (("settings", "set", "base-url", mock.url), ("settings", "set", "model", "mock-1"),
             ("settings", "set", "thinking", "high"),
             ("settings", "role", "set", "deep", "mock-2", "--thinking", "max", "--prompt", "Think hard.")):
    r = thought(*args)
    assert r.returncode == 0, (args, r.stdout, r.stderr)
mock.reset([execute("c1", "m.agent --role deep 'look'"), reply("child"), reply("Parent.")])
r = thought("-p", "go")
check("a saved level runs the session and a role keeps its own",
      r.returncode == 0 and [b.get("reasoning_effort") for b, _ in mock.requests] == ["high", "max", "high"]
      and "high thinking" in thought("settings").stdout, (r.stderr, mock.requests))

# --- settings -----------------------------------------------------------------
# An isolated config and state directory, so saved defaults can't borrow
# the credential store above or leave traces in its state.
settings_state = tmp / "settings-state"
settings_env = {**env, "SAIREN_CONFIG_DIR": str(tmp / "settings-config"),
                "XDG_STATE_HOME": str(settings_state)}
settings_file = tmp / "settings-config" / "settings.json"

def configured(*args, stdin=None, environ=None):
    return subprocess.run([SAIREN, *args], cwd=tmp,
                          env=settings_env if environ is None else environ,
                          input=stdin, capture_output=True, text=True, timeout=10)

r = configured("settings")
check("missing settings list defaults without creating a file",
      r.returncode == 0 and "login default" in r.stdout
      and "on" in r.stdout and str(settings_file) in r.stdout
      and not settings_file.exists(), (r.stdout, r.stderr))
check("settings get reports an unset key and a default",
      configured("settings", "get", "provider").returncode == 1
      and configured("settings", "get", "trace").stdout == "on\n")

for args in (("set", "base-url", mock.url), ("set", "model", "mock-1"),
             ("set", "trace", "off")):
    r = configured("settings", *args)
    assert r.returncode == 0, (args, r.stdout, r.stderr)
check("settings file is private and persists across processes",
      settings_file.stat().st_mode & 0o777 == 0o600
      and configured("settings", "get", "base-url").stdout == mock.url + "\n"
      and configured("settings", "get", "model").stdout == "mock-1\n",
      oct(settings_file.stat().st_mode))
r = configured("providers")
check("providers names a saved custom endpoint",
      r.returncode == 0 and "custom endpoint is selected" in r.stdout, r.stdout)
mock.reset([reply("Saved endpoint.")])
r = configured("-p", "go")
check("saved endpoint and model run without a catalog key or traces",
      r.returncode == 0 and "Saved endpoint." in r.stdout
      and mock.requests[0][0]["model"] == "mock-1"
      and "Authorization" not in mock.requests[0][1]
      and "x-api-key" not in mock.requests[0][1]
      and not settings_state.exists(), (r.stdout, r.stderr, mock.requests))

before = settings_file.read_text()
mock.reset([reply("Flag."), reply("Environment.")])
configured("--model", "flag-model", "-p", "go")
configured("-p", "go", environ={**settings_env, "SAIREN_MODEL": "env-model"})
check("flag and environment models win once without rewriting settings",
      [body["model"] for body, _ in mock.requests] == ["flag-model", "env-model"]
      and settings_file.read_text() == before, mock.requests)
r = configured("settings", environ={
    **settings_env, "SAIREN_API_KEY": "env-secret",
    "SAIREN_BASE_URL": "https://user:url-secret@example.com/v1?key=query-secret"})
check("settings list never prints environment credentials",
      r.returncode == 0 and "<private or invalid URL>" in r.stdout
      and "-secret" not in r.stdout + r.stderr, (r.stdout, r.stderr))

configured("settings", "set", "protocol", "responses")
mock.reset([[{"type": "response.output_text.delta", "delta": "Responses saved."},
             {"type": "response.completed"}]])
r = configured("-p", "go")
check("saved protocol reaches the saved endpoint",
      r.returncode == 0 and "Responses saved." in r.stdout
      and "input" in mock.requests[0][0], (r.stdout, r.stderr, mock.requests))

other = Mock()
try:
    other.reset([reply("One-off chat.")])
    r = configured("--base-url", other.url, "--model", "once", "-p", "go")
    check("a one-off endpoint doesn't inherit the saved protocol",
          r.returncode == 0 and "messages" in other.requests[0][0]
          and "Authorization" not in other.requests[0][1], (r.stderr, other.requests))

    configured("login", "groq", "--base-url", other.url,
               "--model", "credential-model", "--api-key", "-",
               stdin="secret-groq\n")
    configured("login", "nvidia", "--base-url", mock.url,
               "--api-key", "-", stdin="fake-nvidia\n")
    # Login moved the selection to NVIDIA, so put the endpoint back
    # before checking what an explicit provider inherits from it.
    configured("settings", "set", "base-url", mock.url)
    configured("settings", "set", "model", "mock-1")
    configured("settings", "set", "protocol", "responses")
    mock.reset([])
    other.reset([reply("Explicit provider.")])
    r = configured("--provider", "groq", "-p", "go")
    check("explicit provider inherits no saved endpoint, protocol, or model",
          r.returncode == 0 and not mock.requests
          and other.requests[0][1].get("Authorization") == "Bearer secret-groq"
          and other.requests[0][0]["model"] == "credential-model",
          (r.stdout, r.stderr, mock.requests, other.requests))

    configured("settings", "set", "model", "claude-sonnet-4-6")
    r = configured("settings", "set", "provider", "groq")
    saved = json.loads(settings_file.read_text())
    check("setting a provider clears the endpoint and its model",
          r.returncode == 0
          and "custom endpoint and model were cleared" in r.stdout
          and saved["provider"] == "groq" and "model" not in saved
          and "base_url" not in saved and "protocol" not in saved, (r.stdout, saved))
    r = configured("providers")
    providers_ok = "*  groq" in r.stdout
    other.reset([])
    r = configured("models")
    other.reset([reply("Saved provider.")])
    run_r = configured("-p", "go")
    check("providers, models, and runs share the saved provider",
          providers_ok and r.stdout == "mock-1\nmock-2\n"
          and other.requests[0][1].get("Authorization") == "Bearer secret-groq"
          and other.requests[0][0]["model"] == "credential-model"
          and run_r.returncode == 0, (r.stdout, r.stderr, other.requests))

    configured("settings", "set", "model", "groq-model")
    mock.reset([reply("One-off."), reply("Environment selection.")])
    configured("--provider", "nvidia", "-p", "go")
    configured("-p", "go", environ={**settings_env, "SAIREN_PROVIDER": "nvidia"})
    check("one-off selections don't inherit the saved model",
          [body["model"] for body, _ in mock.requests]
          == ["qwen/qwen4-35b-a3b", "qwen/qwen4-35b-a3b"], mock.requests)

    r = configured("login", "nvidia", "--base-url", mock.url,
                   "--api-key", "-", stdin="fake-nvidia\n")
    saved = json.loads(settings_file.read_text())
    mock.reset([reply("Login selected it.")])
    run_r = configured("-p", "go")
    check("login updates the saved selection it claims to make",
          r.returncode == 0 and "now the default provider" in r.stdout
          and saved["provider"] == "nvidia" and "model" not in saved
          and run_r.returncode == 0
          and mock.requests[0][0]["model"] == "qwen/qwen4-35b-a3b"
          and mock.requests[0][1].get("Authorization") == "Bearer fake-nvidia",
          (r.stdout, r.stderr, saved, mock.requests))
finally:
    other.server.shutdown()

configured("settings", "unset", "provider")
mock.reset([reply("Login default again.")])
r = configured("-p", "go")
check("clearing settings restores the login and provider defaults",
      r.returncode == 0
      and mock.requests[0][0]["model"] == "qwen/qwen4-35b-a3b"
      and mock.requests[0][1].get("Authorization") == "Bearer fake-nvidia",
      (r.stdout, r.stderr, mock.requests))

before = settings_file.read_text()
bad = [configured("settings", *args) for args in (
    ("set", "api-key", "argv-secret"),
    ("set", "provider", "nope"),
    ("set", "base-url", "https://user:url-secret@example.com/v1"),
    ("set", "protocol", "grpc"),
    ("set", "model"),
    ("wat",),
)]
check("invalid settings are usage errors and don't touch the file",
      all(r.returncode == 2 for r in bad)
      and "-secret" not in "".join(r.stdout + r.stderr for r in bad)
      and settings_file.read_text() == before,
      [(r.returncode, r.stdout, r.stderr) for r in bad])
data = json.loads(before)
data["future"] = {"kept": [1, True]}
settings_file.write_text(json.dumps(data))
configured("settings", "set", "trace", "off")
check("unknown settings keys survive a write",
      json.loads(settings_file.read_text())["future"] == {"kept": [1, True]})
broken = '{"provider": "groq", "base_url": "https://example.com/v1"}\n'
settings_file.write_text(broken)
r = configured("settings", "set", "trace", "on")
check("a malformed settings file isn't overwritten",
      r.returncode == 1 and "can't both be set" in r.stderr
      and settings_file.read_text() == broken
      and configured("settings", "--help").returncode == 0,
      (r.stdout, r.stderr))

settings_file.write_text(json.dumps(
    {"base_url": mock.url, "model": "mock-1", "trace": False}))
(tmp / "settings-config" / "auth.json").write_text(json.dumps(
    {"default": "groq", "providers": {"groq": {
        "type": "api_key", "key": "old-secret", "base_url": mock.url,
        "model": "mock-1"}}}))
folder_trust("add", settings_env)
settings_gate = threading.Event()
def gated_settings(handler):
    settings_gate.wait(15)
    handler.sse(reply("Work finished."))
mock.reset([gated_settings, reply("After overlay.")
            + [{"choices": [], "usage": {"prompt_tokens": 1200, "completion_tokens": 80}}]])
master, slave = pty.openpty()
fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))
proc = spawn_tty(slave, [SAIREN], environ=settings_env)
os.close(slave)
buf = b""
read_until("Ask cinnamon…")
send("/set")
seen = read_until("Logins, theme and token stats")
send(b"\x03")
read_until("Ask cinnamon…")
# Both panels open from the composer's own input poll while the request
# is gated. Typing in settings searches settings — roles aren't there
# to find — and the model catalog comes from the endpoints in a child,
# so neither the running turn nor the composer waits for the other.
send("work please\r")
read_until("Enter steers")
wait_requests(1)
send("/settings\r")
panel = read_until("Esc close")
in_flight = len(mock.requests) == 1
send("roles")
searched = read_until("Nothing here matches that") + collect(.2)
send(b"\x1b")                              # clears the query, doesn't close
read_until("Provider login")
send(b"\x1b")
collect(.3)
send("/model\r")
screens = read_until("custom/mock-1")
# The tabs are above the session label and need not repaint when models arrive.
catalog = screens + read_until("Type to filter") + collect(.3)
catalog_in_flight = (not settings_gate.is_set() and len(mock.gets) == 2
                     and all(path == "/v1/models" for path, _ in mock.gets))
send("\t")                                # decision category
read_until("SAIREN_DECIDER overrides the saved value")
send("\t")                                # roles, with the catalog kept
screens += read_until("what cinnamon starts on") + collect(.2)
send("\t")                                # and back to the picker
read_until("Type to filter")
collect(.2)
send("\x1b[B\r")                       # custom/mock-1 started selected; choose custom/mock-2
read_until("Saved custom/mock-2")
send(b"\x1b")
read_until("Add a role")
send(b"\x1b")
collect(.3)
settings_gate.set()
read_until("Work finished.")
# Provider login uses the same panel: L relogs Groq with a hidden key,
# keeps its gateway, then goes straight to that gateway's catalog.
send("/settings\r")
read_until("Provider login")
send("\r")
read_until("Choose a provider")
send("groq")
read_until(f"1 of {len(expected_providers)}")
send("\x0c")                              # Ctrl-L signs in again
read_until("Paste or type the API key")
check("Groq setup uses the mock browser",
      any("https://console.groq.com/keys" in log.read_text().splitlines()
          for log in open_bin.glob("*.urls")))
send("new-secret\r")
login_output = read_until("Type to filter")
send("\x1b[B\r")
read_until("Saved groq/mock-2")
send(b"\x1b")
read_until("Ask cinnamon…")
send("which model?\r")
read_until("After overlay.")
read_until("↑1.2k ↓80")
send("/settings\r")
read_until("Token stats")
send("token")                             # typing searches settings, not models
read_until("Search: token")
collect(.2)
send("\r")
read_until("Enter toggle")
send("\r")
read_until("Token stats off")
send(b"\x1b")                              # back to the settings search
read_until("Search: token")
send(b"\x1b")                              # clears "token"
read_until("Provider login")
send(b"\x1b")
settled = (read_until("Ask cinnamon…") + collect(.3)).decode(errors="replace")
stats_hidden = "↑1.2k" not in settled and "━" not in settled
interactive_asked = all("stream_options" in body for body, _ in mock.requests)
send("/exit\r")
saved = json.loads(settings_file.read_text())
credentials = json.loads((tmp / "settings-config" / "auth.json").read_text())
settings_checks = {
    "exit": proc.wait(timeout=5) == 0, "seen": b"/settings" in seen,
    "in_flight": in_flight, "catalog_in_flight": catalog_in_flight,
    "panel": all(x in panel for x in (b"Provider login", b"Search: type a setting", b"/model picks models and roles")),
    "no_roles_row": b"Model roles" not in panel,
    "searched": b"Search: roles" in searched,
    "screens": b"what cinnamon starts on" in screens and b"custom/mock-1" in screens,
    "grouped": all(x in catalog for x in (b"Custom endpoint", b"Groq", b"All", b"LLM", b"Decision", b"Roles", b"Tab decision", b"mock-1", b"mock-2")),
    "no_repeated_provider": b"groq/mock-1" not in catalog,
    "no_auto": b"picks one to suit" not in catalog and b"Thinking" in catalog,
    "no_shell_settings": not any(word in panel for word in (b"base-url", b"protocol", b"trace")),
    "key_hidden": b"new-secret" not in login_output,
    # The default picked in /model moves the conversation under way.
    "requests": [body["model"] for body, _ in mock.requests] == ["mock-1", "mock-2"],
    "saved": saved == {"provider": "groq", "model": "mock-2", "trace": False, "stats": False,
                       "trusted_folders": {str(tmp.resolve()): True}},
    "credentials": credentials["providers"]["groq"]["key"] == "new-secret" and credentials["providers"]["groq"]["base_url"] == mock.url,
    # Two catalogs and the relogin's, plus the context meter's one window
    # lookup for each model the session was on, if it got there in time.
    "gets": 4 <= len(mock.gets) <= 6,
    "moved_to_new_login": mock.requests[-1][1].get("Authorization") == "Bearer new-secret",
}
check("settings searches settings while /model groups live catalogs by provider",
      all(settings_checks.values()), (settings_checks, [b["model"] for b,_ in mock.requests], [(path, h.get("Authorization")) for path,h in mock.gets]))

before_roles = settings_file.read_text()
mock.reset([reply("Knows roles.")])
master, slave = pty.openpty()
fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))
proc = spawn_tty(slave, [SAIREN], environ=settings_env)
os.close(slave)
buf = b""
read_until("Ask cinnamon…")          # stats are off, so there's no meter to wait for
send("/settings roles\r")
read_until("Add a role")
send("a")
read_until("A short name")
send("audit\r")
read_until("What is it for?")
send("Finds real bugs\r")
read_until("Added")
send("\r")
read_until("groq/mock-1")
send("mock-1\r")
read_until("Saved groq/mock-1")
send(b"\x1b")
read_until("Add a role")
send(b"\x1b")                              # /settings roles opened /model, so this closes
read_until("Ask cinnamon…")
send("hello\r")
read_until("Knows roles.")
send("/exit\r")
proc.wait(timeout=5)
check("the panel adds a role, picks its model, and tells the model about it",
      json.loads(settings_file.read_text())["roles"]
      == {"audit": {"provider": "groq", "model": "mock-1", "description": "Finds real bugs"}}
      and "audit — mock-1: Finds real bugs" in mock.requests[0][0]["messages"][0]["content"],
      (settings_file.read_text(), mock.requests))
settings_file.write_text(before_roles)

check("token stats show by the composer and turn off in place",
      stats_hidden and interactive_asked, (stats_hidden, mock.requests))
configured("settings", "set", "stats", "on")
mock.reset([reply("Plain."), reply("JSON.")])
headless = [configured("-p", "go"), configured("--json", "go")]
check("headless runs ignore token stats even when they're on",
      len(mock.requests) == 2
      and all("stream_options" not in body for body, _ in mock.requests)
      and all(r.returncode == 0 and "tok/s" not in r.stdout + r.stderr for r in headless),
      (mock.requests, [(r.stdout, r.stderr) for r in headless]))

# A theme previews in the panel, repaints the visible transcript when it
# closes, and comes back next start. Headless bytes don't move.
bad_theme = configured("settings", "set", "theme", "chartreuse")
mock.reset([reply("Themed.")])
master, slave = pty.openpty()
fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 90, 0, 0))
proc = spawn_tty(slave, [SAIREN], environ={**settings_env, "COLORTERM": "truecolor"})
os.close(slave)
buf = b""
read_until("Ask cinnamon…")
send("!echo shell before the theme\r")
read_until("shell before the theme")
collect(.4)        # let the command settle before opening the panel
send("/settings themes\r")
read_until("fix the failing test")
send("\x1b[B\x1b[B")                     # Terminal -> Mocha -> Dracula
preview = read_until("Dark and vivid") + collect(.25)
send(b"\x1b")                              # back without keeping it
restored = read_until("colours for the chat") + collect(.25)
send(b"\x1b")
read_until("Ask cinnamon…")
send("/settings themes\r")
read_until("fix the failing test")
send("\x1b[B\x1b[B")
read_until("Dark and vivid")
collect(.25)
send("\r")
read_until("Theme Dracula")
collect(.25)
send(b"\x1b")
repainted = read_until("Ask cinnamon…") + collect(.25)
send("/exit\r")
theme_exit = proc.wait(timeout=5)
master, slave = pty.openpty()
fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 90, 0, 0))
proc = spawn_tty(slave, [SAIREN], environ={**settings_env, "COLORTERM": "truecolor"})
os.close(slave)
buf = b""
restarted = read_until("Ask cinnamon…")
send("/exit\r")
headless_themed = configured("-p", "go")
# The submitted prompt is the real session, not the sample beside the
# list: hovering a theme has to repaint its rail before anything is
# kept, and Esc has to bring its saved colours back just as promptly.
# The preview's page is the only background anywhere in this; once the
# panel closes, the transcript has none at all.
check("the panel previews a theme on the session itself, and the next start keeps it",
      bad_theme.returncode == 2 and "dracula" in bad_theme.stderr
      and b"38;2;139;233;253" in preview
      and b"shell before the theme" in preview and b"38;2;189;147;249" in preview
      and "▎".encode() in preview and b"48;2;40;42;54" in preview
      and b"shell before the theme" in restored and b"38;5;141" in restored
      and b"48;2;" not in restored
      and b"38;2;189;147;249" in repainted and b"shell before the theme" in repainted
      and b"48;2;" not in repainted and b"48;5;" not in repainted
      and theme_exit == 0 and proc.wait(timeout=5) == 0
      and json.loads(settings_file.read_text())["theme"] == "dracula"
      and b"38;2;189;147;249" in restarted
      and headless_themed.returncode == 0 and "\x1b" not in headless_themed.stdout,
      (bad_theme.stdout, bad_theme.stderr, preview[-400:], restored[-400:], repainted[-400:],
       restarted[:400], headless_themed.stdout, settings_file.read_text()))
configured("settings", "unset", "theme")

# /theme switches directly, opens the guided builder, vibes up theme.json
# via the write tool, and srn theme / srn theme check report on it.
theme_json = settings_file.parent / "theme.json"
missing_check = configured("theme", "check")
mock.reset([
    call_tool("theme1", "write", path=str(theme_json), content=json.dumps({
        "name": "Amber CRT",
        "base": "#120f08",
        "accent": "#ffb347",
    })),
    reply("Wrote Amber CRT."),
])
master, slave = pty.openpty()
fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 90, 0, 0))
proc = spawn_tty(slave, [SAIREN], environ={**settings_env, "COLORTERM": "truecolor"})
os.close(slave)
buf = b""
read_until("Ask cinnamon…")
send("/theme dracula\r")
direct_out = read_until("Dracula")
send("/theme warm amber CRT glow\r")
vibe_out = read_until("WCAG") + collect(.3)
if "Ask cinnamon…".encode() not in vibe_out:
    read_until("Ask cinnamon…")
send("/exit\r")
vibe_exit = proc.wait(timeout=5)
vibe_req = json.dumps(mock.requests[0][0])
theme_show = configured("theme", "--bg", "#0b0d12")
theme_ok = configured("theme", "check", "--bg", "#0b0d12")
theme_mismatch = configured("theme", "check", "--bg", "#fdf6e3")
theme_json.write_text(json.dumps({"name": "Low", "base": "#120f08", "accent": "#ffb347", "muted": "#2a241a"}))
theme_low_wcag = configured("theme", "check")
theme_json.write_text("{bad")
theme_bad = configured("theme", "check")
theme_json.unlink()
configured("settings", "unset", "theme")
check("/theme switches directly, vibes up theme.json, and srn theme checks WCAG + terminal bg",
      missing_check.returncode == 2
      and "Theme Dracula" in undo_plain(direct_out)
      and "write" in vibe_req and str(theme_json) in vibe_req and "warm amber CRT glow" in vibe_req
      and "WCAG AA" in vibe_req
      and "Theme Amber CRT applied" in undo_plain(vibe_out) and b"WCAG" in vibe_out
      and vibe_exit == 0
      and json.loads(settings_file.read_text())["theme"] == "custom"
      and theme_show.returncode == 0 and "Amber CRT" in theme_show.stdout and "#ffb347" in theme_show.stdout
      and "wcag:" in theme_show.stdout and "term bg:  #0b0d12" in theme_show.stdout
      and theme_ok.returncode == 0 and "ok: Amber CRT" in theme_ok.stdout and "WCAG" in theme_ok.stdout
      and theme_mismatch.returncode == 2 and "polarity mismatch" in theme_mismatch.stderr
      and theme_low_wcag.returncode == 2 and "muted" in theme_low_wcag.stderr
      and theme_bad.returncode == 2,
      (missing_check.returncode, missing_check.stderr, direct_out[-200:], vibe_out[-300:],
       theme_show.stdout, theme_ok.stdout, theme_mismatch.stderr, theme_low_wcag.stderr,
       theme_bad.returncode, theme_bad.stderr))

# A tiny terminal, so bottom anchoring is asserted on screen rows rather
# than on the arithmetic believed to imply them: line feeds scroll real
# rows into scrollback, relative moves clamp, and erases do what xterm's do.
import re, unicodedata
class Screen:
    def __init__(self, rows, cols):
        self.rows, self.cols = rows, cols
        self.grid = [[" "] * cols for _ in range(rows)]
        self.scrollback, self.r, self.c = [], 0, 0
        self.top, self.bottom = 0, rows - 1
    def resize(self, rows):
        self.grid = (self.grid + [[" "] * self.cols for _ in range(rows)])[-rows:]
        self.rows, self.r = rows, min(self.r, rows - 1)
        self.top, self.bottom = 0, rows - 1
    def lines(self):
        return ["".join(x).rstrip() for x in self.grid]
    def feed(self, data):
        # A read can end inside an escape or a character; keep that part.
        data = getattr(self, "partial", b"") + data
        cut = re.search(rb"(?:\x1b(?:\[[?0-9;]*)?|[\xc0-\xff][\x80-\xbf]*)$", data)
        if cut:
            try: data[cut.start():].decode(); whole = data[cut.start()] != 0x1b
            except UnicodeDecodeError: whole = False
            if whole: cut = None
        self.partial = data[cut.start():] if cut else b""
        s = data[:cut.start() if cut else None].decode("utf-8", "replace")
        i = 0
        while i < len(s):
            if s[i] == "\x1b":
                m = re.match(r"\x1b\[([?0-9;]*)([A-Za-z@`])", s[i:])
                if not m: i += 1; continue
                params, cmd = m.group(1).lstrip("?"), m.group(2); i += m.end()
                n = int(params.split(";")[0]) if params.split(";")[0] else 1
                if cmd == "A": self.r = max(0, self.r - n)
                elif cmd == "B": self.r = min(self.rows - 1, self.r + n)
                elif cmd == "C": self.c = min(self.cols - 1, self.c + n)
                elif cmd == "H":
                    at = [int(x or 1) for x in (params + ";1").split(";")[:2]]
                    self.r, self.c = min(self.rows, at[0]) - 1, min(self.cols, at[1]) - 1
                elif cmd == "r" and not m.group(1).startswith("?"):
                    at = [int(x) if x else None for x in (params + ";").split(";")[:2]]
                    self.top, self.bottom = (at[0] or 1) - 1, (at[1] or self.rows) - 1
                    self.r = self.c = 0
                elif cmd in "LM" and self.top <= self.r <= self.bottom:
                    for _ in range(min(n, self.bottom - self.r + 1)):
                        self.grid.pop(self.bottom if cmd == "L" else self.r)
                        self.grid.insert(self.r if cmd == "L" else self.bottom, [" "] * self.cols)
                elif cmd == "K":
                    for c in range(self.c, self.cols): self.grid[self.r][c] = " "
                elif cmd == "J":
                    if n == 2: self.grid = [[" "] * self.cols for _ in range(self.rows)]
                    else:
                        for c in range(self.c, self.cols): self.grid[self.r][c] = " "
                        for r in range(self.r + 1, self.rows): self.grid[r] = [" "] * self.cols
                continue
            ch, i = s[i], i + 1
            if ch == "\r": self.c = 0
            elif ch == "\n":
                if self.r == self.rows - 1:
                    self.scrollback.append("".join(self.grid.pop(0)).rstrip())
                    self.grid.append([" "] * self.cols)
                else: self.r += 1
            elif ch >= " ":
                w = 2 if unicodedata.east_asian_width(ch) in "WF" else 1
                if self.c + w > self.cols: self.feed(b"\r\n")
                self.grid[self.r][self.c] = ch
                for c in range(self.c + 1, min(self.c + w, self.cols)): self.grid[self.r][c] = ""
                self.c = min(self.cols - 1, self.c + w) if self.c + w == self.cols else self.c + w

bottom_gate, tiny_gate = threading.Event(), threading.Event()
def gated_tool(handler):
    bottom_gate.wait(15)
    handler.sse(execute("b1", "until [ -e go-bottom ]; do sleep .02; done; printf done"))
def gated_tiny(handler):
    tiny_gate.wait(15)
    handler.sse(reply("Tiny answer."))
mock.reset([gated_tool, reply("\n".join(f"tall line {n}" for n in range(30))), gated_tiny])
(tmp / "go-bottom").unlink(missing_ok=True)
master, slave = pty.openpty()
fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 16, 80, 0, 0))
proc = spawn_tty(slave)
os.close(slave)
screen = Screen(16, 80)
def pump(needle=None, settle=.2):
    deadline = time.time() + (8 if needle else settle)
    while True:
        ready, _, _ = select.select([master], [], [], .05)
        if ready: screen.feed(os.read(master, 65536))
        if needle and any(needle in x for x in screen.lines()):
            needle, deadline = None, time.time() + settle
        if time.time() > deadline:
            if needle: raise AssertionError(f"no {needle!r} on screen: {screen.lines()}")
            return screen.lines()
lines = pump("Ask cinnamon…")
check("a fresh session shows only the idle composer",
      not any(x.strip() for x in lines[:12])
      and lines[12].startswith("╭") and "Ask cinnamon…" in lines[13]
      and lines[14].startswith("╰") and "━" not in lines[14]
      and "Ctrl-C" not in lines[15] and "/help" not in lines[15], lines)
send("go wide\r")
lines = pump("Waiting for model")
check("the composer's border says the model is waiting",
      lines[12].startswith("╭─ Waiting for model") and "Enter steers" in lines[15] and any(x.startswith("▎ go wide") for x in lines[:12]), lines)
send("/usage\r")
opened = pump("Esc close")
check("usage sits at the top during a turn with live status below",
      "Usage" in opened[1] and any("Waiting for model" in x for x in opened[6:]), opened)
send(b"\x1b")
pump("Enter steers")
bottom_gate.set()
lines = pump("Running until")
check("tools keep their row and the border names the command",
      lines[12].startswith("╭─ Running until")
      and any("Running" in x and "until" in x for x in lines[1:12]), lines)
send("/")
lines = pump("Start a fresh")
check("a menu grows upward, never past the bottom",
      # After the first response, token stats can displace the steering hint.
      "custom/mock-1" in lines[15] and "/new" in lines[10]
      and lines[7].startswith("╭─ Running until"), lines)
send(b"\x1b")
pump(settle=.3)
send(b"\x7f")
(tmp / "go-bottom").touch()
lines = pump("tall line 29", settle=.4)
blank_run = streak = 0
for x in screen.scrollback:
    streak = streak + 1 if not x else 0
    blank_run = max(blank_run, streak)
check("a tall turn scrolls transcript, not padding, into scrollback",
      lines[12].startswith("╭") and "━" in lines[14] and "ctx" not in lines[15]
      and any("tall line 0" in x for x in screen.scrollback) and blank_run <= 2,
      (lines, screen.scrollback))
send("/usage\r")
opened = pump("Esc close")
check("usage starts at the top with the latest conversation below",
      "Usage" in opened[1] and any("tall line 29" in x for x in opened[6:]), opened)
send(b"\x1b")
pump("Ask cinnamon…")
send("/settings\r")
opened = pump(settle=.6)
send(b"\x1b")
lines = pump("Ask cinnamon…", settle=.6)
check("settings leaves conversation below and Esc restores the composer",
      "Settings" in opened[0] and any("tall line 29" in x for x in opened[-4:])
      and any("tall line 29" in x for x in lines[8:12]) and lines[12].startswith("╭"), (opened, lines))
fcntl.ioctl(master, termios.TIOCSWINSZ, struct.pack("HHHH", 10, 80, 0, 0))
screen.resize(10)
proc.send_signal(signal.SIGWINCH)
lines = pump("Ask cinnamon…")
check("a height-only resize re-anchors the composer",
      lines[6].startswith("╭") and "━" in lines[8], lines)
check("a resize keeps the end of the transcript above the composer",
      "tall line 29" in lines[4] and "tall line 25" in lines[0], lines)
fcntl.ioctl(master, termios.TIOCSWINSZ, struct.pack("HHHH", 16, 80, 0, 0))
screen.resize(16)
proc.send_signal(signal.SIGWINCH)
pump("Ask cinnamon…", settle=.4)
send("/christmas\r")
pump("Christmas mode", settle=.6)
send("/settings\r")
pump(settle=.6)
send(b"\x1b")
lines = pump("Ask cinnamon…", settle=.6)
check("snow leaves the transcript its rows after a full-screen panel closes",
      any("tall line 2" in x for x in lines[:12]) and lines[12].startswith("╭"), lines)
send("/christmas\r")
pump(settle=.6)
fcntl.ioctl(master, termios.TIOCSWINSZ, struct.pack("HHHH", 3, 80, 0, 0))
screen.resize(3)
proc.send_signal(signal.SIGWINCH)
pump(settle=.3)
send("x\r")
lines = pump("Waiting for model")
check("a tiny screen keeps the plain prompt and still shows the phase",
      "›" in lines[2] and any("Waiting for model" in x for x in lines[:2]), lines)
tiny_gate.set()
pump("Tiny answer.")
send("/exit\r")
check("the anchored session exits cleanly", proc.wait(timeout=5) == 0)

# Hovering a folded write lights its fold row, and a click opens it in place.
body = "\n".join(f"fold {n}" for n in range(1, 31))
mock.reset([call_tool("w1", "write", path="folded.txt", content=body + "\n"), reply("After the fold."),
            tool_call("w2", "write", json.dumps({"path": "small.txt", "content": "\n".join(str(i) for i in range(1, 10)) + "\n"}))[:-1]
            + tool_call("w2b", "write", json.dumps({"path": "last.txt", "content": "last\n"}), index=1)[:-1]
            + tool_call("w2x", "execute", json.dumps({"script": "until [ -e go-fold ]; do sleep .02; done"}), index=2),
            reply("Small done.")])
(tmp / "go-fold").unlink(missing_ok=True)
master, slave = pty.openpty()
fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))
proc = spawn_tty(slave)
os.close(slave)
screen = Screen(24, 80)
raw = modes = b""
real_feed = screen.feed
def noting(data):
    global raw, modes
    if isinstance(data, bytes): raw += data; modes += data
    real_feed(data if isinstance(data, bytes) else data.encode())
screen.feed = noting
def mouse(button, row, up=False):
    # A terminal reports nothing while the mode is off.
    if modes.rfind(b"\x1b[?1003h") > modes.rfind(b"\x1b[?1003l"): send(f"\x1b[<{button};12;{row + 1}{'m' if up else 'M'}")
def row_of(needle):
    return next(i for i, x in enumerate(screen.lines()) if needle in x)
def click(needle):
    row = row_of(needle)
    mouse(0, row)
    mouse(0, row, up=True)
pump("Ask cinnamon…")
send(b"\x07settings")
pump("Commands: settings")
send("\r")
lines = pump("/settings")
check("the palette inserts a command without executing it",
      not any("Provider login" in line or "Commands:" in line for line in lines), lines)
send("\r")
pump("Provider login")
click("Token stats")
lines = pump()
check("a settings click selects without opening", "›" in lines[row_of("Token stats")] and any("Provider login" in line for line in lines), lines)
mouse(64, row_of("Token stats"))
lines = pump()
check("the settings wheel moves selection", "›" not in lines[row_of("Token stats")], lines)
send(b"\x1b")
pump("Ask cinnamon…")
send("write it\r")
folded = pump("After the fold.", settle=.5)
check("a long write folds", any("… 24 more lines" in x for x in folded), folded)
mouse(35, row_of("24 more lines"))
lines = pump("click to expand")
changed = [i for i in range(24) if lines[i] != folded[i]]
check("hovering a fold redraws that row alone", changed == [row_of("click to expand")], (changed, lines))
mouse(35, 0)
check("leaving a fold puts it back", pump() == folded, screen.lines())
click("24 more lines")
lines = pump("show less")
history = screen.scrollback + lines
check("a click opens the fold, whole and in order, through scrollback",
      [x.split("+ ")[1] for x in history if "+ fold " in x] == body.split("\n")
      and sum("Write    folded.txt" in x for x in history) == 1
      and sum("After the fold." in x for x in history) == 1
      and lines[20].startswith("╭") and lines[22].startswith("╰"), history)
previous_rows = screen.scrollback[-3:]
mouse(64, 10)
scrolled = pump()
check("the wheel moves the rows by a notch and leaves the composer alone",
      scrolled[:20] == previous_rows + lines[:17]
      and scrolled[20:] == lines[20:], (previous_rows, lines, scrolled))
click("show less")
lines = pump("24 more lines")
check("a click in the scrolled view folds it again above the same composer",
      not any("fold 15" in x for x in lines) and any("After the fold." in x for x in lines)
      and lines[20].startswith("╭") and lines[22].startswith("╰"), lines)
# While a tool runs, with rows after the card and live ones under it.
send("again\r")
pump("Write    last.txt", settle=.5)
rows = lambda: [x for x in screen.lines()[:19] if "Running" not in x]
before = rows()
click("… 3 more lines")
lines = pump("show less", settle=.4)
check("a card opens under a running tool and keeps the rows after it",
      [x.split("+ ")[1] for x in lines[row_of("Write    small.txt") + 1:row_of("show less")]] == list("123456789")
      and row_of("Write    last.txt") > row_of("show less") and lines[20].startswith("╭"), lines)
click("show less")
mouse(35, 0)
pump("… 3 more lines", settle=.4)
check("closing it brings back the same rows", [x for x in rows() if x] == [x for x in before if x][-len([x for x in rows() if x]):], (before, rows()))
(tmp / "go-fold").write_text("")
pump("Small done.", settle=.4)
raw = b""
mouse(64, 3)
pump()
check("the wheel scrolls without giving up the mouse", b"\x1b[?1003l" not in raw, raw)
send("x")
lines = pump()
check("a key after scrolling is typed under the latest rows",
      any("Small done." in x for x in lines) and "› x" in lines[21] and b"\x1b[?1003l" not in raw, lines)
raw = b""
proc.send_signal(signal.SIGTERM)
proc.wait(timeout=5)
try: pump()
except OSError: pass                    # the pty closed with it
check("a killed session leaves mouse reporting off", b"\x1b[?1003l" in raw, raw)

# A truncated Anthropic tool_use gets one recovery request, not a blind loop.
def anthropic_truncated_tool(ident="toolu_trunc"):
    def step(handler):
        handler.sse_head()
        events = [
            ("message_start", {"type": "message_start", "message": {"usage": {"input_tokens": 10}}}),
            ("content_block_start", {"type": "content_block_start", "index": 0, "content_block": {"type": "tool_use", "id": ident, "name": "execute", "input": {}}}),
            ("message_delta", {"type": "message_delta", "delta": {"stop_reason": "max_tokens"}, "usage": {"output_tokens": 16384}}),
            ("message_stop", {"type": "message_stop"}),
        ]
        for name, data in events:
            handler.send_chunk(f"event: {name}\ndata: {json.dumps(data)}\n\n".encode())
        handler.send_chunk(b"")
    return step

mock.reset([anthropic_truncated_tool("toolu_trunc_1"), anthropic_truncated_tool("toolu_trunc_2")])
r_trunc = subprocess.run(
    [SAIREN, "--base-url", mock.url, "--protocol", "anthropic", "--model", "claude-mock", "--json", "-p", "go"],
    cwd=tmp, env=env, capture_output=True, text=True, timeout=15,
)
trunc_events = [json.loads(line) for line in r_trunc.stdout.splitlines() if line.strip()]
check("repeated truncated Anthropic tool_use stops after one recovery without UnexpectedEndOfInput",
      r_trunc.returncode == 0
      and len(mock.requests) == 2
      and any(e.get("type") == "notice" and "output limit" in e.get("message", "") for e in trunc_events)
      and sum(e.get("type") == "tool_end" and not e.get("ok") and "output limit" in e.get("output", "") for e in trunc_events) == 2
      and "UnexpectedEndOfInput" not in r_trunc.stdout,
      (r_trunc.returncode, r_trunc.stdout, r_trunc.stderr, len(mock.requests)))

# Steering queued during the final truncated Anthropic tool_use is discarded
# (with notice) rather than leaking into the next unrelated turn.
trunc_gate = threading.Event()
def gated_anthropic_truncated_tool(handler):
    trunc_gate.wait(15)
    anthropic_truncated_tool("toolu_trunc_final")(handler)
def anthropic_text(message):
    def step(handler):
        handler.sse_head()
        events = [
            ("message_start", {"type": "message_start", "message": {"usage": {"input_tokens": 5}}}),
            ("content_block_start", {"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": ""}}),
            ("content_block_delta", {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": message}}),
            ("message_delta", {"type": "message_delta", "delta": {"stop_reason": "end_turn"}, "usage": {"output_tokens": 3}}),
            ("message_stop", {"type": "message_stop"}),
        ]
        for name, data in events:
            handler.send_chunk(f"event: {name}\ndata: {json.dumps(data)}\n\n".encode())
        handler.send_chunk(b"")
    return step
mock.reset([anthropic_truncated_tool("toolu_trunc_first"), gated_anthropic_truncated_tool, anthropic_text("Second answer.")])
master, slave = pty.openpty()
fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 16, 80, 0, 0))
proc = spawn_tty(slave, [SAIREN, "--base-url", mock.url, "--protocol", "anthropic", "--model", "claude-mock"])
os.close(slave)
screen = Screen(16, 80)
pump("Ask cinnamon…")
send("first turn\r")
wait_requests(2)
send("stale guidance\r")
pump("Queued")
trunc_gate.set()
lines = pump("Queued guidance not sent")
first_reqs = len(mock.requests)
send("second turn\r")
lines2 = pump("Second answer.")
check("steering queued during the final truncated tool call is discarded and does not leak",
      first_reqs == 2
      and len(mock.requests) == 3
      and any("output limit" in x for x in screen.scrollback + lines)
      and any("Queued guidance not sent" in x for x in screen.scrollback + lines)
      and all("stale guidance" not in json.dumps(b) for b, _ in mock.requests),
      (first_reqs, len(mock.requests), lines, lines2, screen.scrollback, mock.requests))
send("/exit\r")
check("the truncated-steering session exits cleanly", proc.wait(timeout=5) == 0)

# Claude can hit max_tokens before streaming even one byte of the next
# script. A turn with work behind it should recover without replaying it.
def anthropic_execute(ident, script):
    return [
        {"type": "content_block_start", "index": 0,
         "content_block": {"type": "tool_use", "id": ident, "name": "execute"}},
        {"type": "content_block_delta", "index": 0,
         "delta": {"type": "input_json_delta", "partial_json": json.dumps({"script": script})}},
        {"type": "message_delta", "delta": {"stop_reason": "tool_use"}},
        {"type": "message_stop"},
    ]

mock.reset([
    anthropic_execute("before", "printf before >> recovery"),
    anthropic_execute("probe", "exit 1"),
    anthropic_truncated_tool(),
    anthropic_execute("smaller", "printf after >> recovery"),
    anthropic_text("Recovered."),
])
recovered = subprocess.run(base + ["--protocol", "anthropic", "-p", "continue the edits"],
                           cwd=tmp, env=env, capture_output=True, text=True, timeout=15)
check("an empty cutoff mid-turn asks for a smaller call and runs only the replacement",
      recovered.returncode == 0 and recovered.stdout == "Recovered.\n"
      and len(mock.requests) == 5 and (tmp / "recovery").read_text() == "beforeafter",
      (recovered.stdout, recovered.stderr, len(mock.requests)))
retry_history = mock.requests[3][0]["messages"]
skipped = retry_history[-1]["content"][0]
check("the retry pairs the empty tool_use with an actionable error",
      retry_history[-2]["content"][0]["input"] == {}
      and skipped["tool_use_id"] == "toolu_trunc" and skipped["is_error"]
      and "not run" in skipped["content"] and "smaller" in skipped["content"], retry_history)

# The cap has to leave room for a large script on models that allow one.
for model, extra, cap in (("claude-opus-5-6", [], 128000),
                          ("claude-mock", [], 16384),
                          ("claude-opus-5-6", ["--max-tokens", "77"], 77)):
    mock.reset([anthropic_text("Capped.")])
    capped = subprocess.run(
        [SAIREN, "--base-url", mock.url, "--protocol", "anthropic", "--model", model, *extra, "-p", "go"],
        cwd=tmp, env=env, capture_output=True, text=True, timeout=15)
    check(f"{model} {' '.join(extra)} sends max_tokens {cap}",
          capped.returncode == 0 and mock.requests[0][0]["max_tokens"] == cap,
          (capped.stdout, capped.stderr, [b.get("max_tokens") for b, _ in mock.requests]))

# Every keyed provider gets its own field name, with and without a flag.
short = {"groq", "fireworks", "fireworks-nexus", "nvidia", "baseten", "inception", "novita", "siliconflow"}
plain_name = {"google", "deepseek", "mistral", "together", "nvidia", "huggingface", "zai",
              "deepinfra", "novita", "siliconflow", "lmstudio", "ollama", "ollama-cloud",
              "stepfun", "stepfun-plan"}
cap_names = ("max_tokens", "max_completion_tokens", "max_output_tokens")
def caps(body):
    return {k: body[k] for k in cap_names if k in body}
def capped_run(ident, *args):
    return subprocess.run([SAIREN, "--provider", ident, "--base-url", mock.url, "--model", "m", *args, "-p", "go"],
                          cwd=tmp, env=cap_env, capture_output=True, text=True, timeout=15)
cap_env = {**env, "SAIREN_CONFIG_DIR": str(tmp / "cap-config")}
wrong = []
for ident in key_providers:
    if ident == "anthropic":
        continue
    login = subprocess.run([SAIREN, "login", ident, "--base-url", mock.url, "--model", "m", "--api-key", "-"],
                           cwd=tmp, env=cap_env, input="k\n", capture_output=True, text=True, timeout=15)
    name = "max_tokens" if ident in plain_name else "max_completion_tokens"
    for args, wanted in (((), {name: 32768} if ident in short else {}), (("--max-tokens", "77"), {name: 77})):
        mock.reset([reply("ok")])
        r = capped_run(ident, *args)
        got = [caps(b) for b, _ in mock.requests]
        if r.returncode != 0 or got != [wanted]:
            wrong.append((ident, args, got, login.stderr, r.stderr))
check("every keyed provider sends its own cap field and default", not wrong, wrong)

def cut_call(ident, tokens, reason="length"):
    return [chunk({"tool_calls": [{"index": 0, "id": ident, "type": "function",
                                   "function": {"name": "execute", "arguments": '{"scr'}}]}),
            {**finish(reason), "usage": {"prompt_tokens": 5, "completion_tokens": tokens}}]
def cap_case(ident, steps, *args):
    mock.reset(steps)
    r = capped_run(ident, *args)
    return r.returncode, [caps(b).get("max_tokens", caps(b).get("max_completion_tokens")) for b, _ in mock.requests]
too_big = (400, "max_completion_tokens must be less than or equal to 16384")
for name, got, wanted in (
        ("a cutoff raises the cap for the recovery request",
         cap_case("cerebras", [cut_call("a", 16000), reply("ok")]), (0, [None, 65536])),
        ("a refused raise steps down",
         cap_case("cerebras", [cut_call("a", 16000), too_big, reply("ok")]), (0, [None, 65536, 32768])),
        ("a cutoff above the raised cap doesn't lower it",
         cap_case("xai", [cut_call("a", 128000), reply("ok")]), (0, [None, None])),
        ("a refused default steps down and stays down",
         cap_case("groq", [too_big, execute("a", "true"), reply("ok")]), (0, [32768, 16384, 16384])),
        ("a size limit drops the cap",
         cap_case("groq", [(413, "Request too large"), reply("ok")]), (0, [32768, None])),
        ("a user's cap is neither raised nor lowered",
         cap_case("groq", [cut_call("a", 77), too_big, too_big], "--max-tokens", "77"), (1, [77, 77, 77])),
        ("Mistral's model_length is a cutoff",
         cap_case("mistral", [cut_call("a", 9000, "model_length"), reply("ok")]), (0, [None, 65536])),
        ("Z.AI's full context is a cutoff",
         cap_case("zai", [cut_call("a", 9000, "model_context_window_exceeded"), reply("ok")]), (0, [None, 65536]))):
    check(name, got == wanted, (got, wanted))
# Anthropic can't go without a cap, so stepping down ends in the error.
mock.reset([(400, "max_tokens: 16384 > 8192"), anthropic_text("ok")])
r = subprocess.run(base + ["--protocol", "anthropic", "-p", "go"], cwd=tmp, env=env,
                   capture_output=True, text=True, timeout=15)
check("a refused Anthropic cap steps down",
      r.returncode == 0 and [b["max_tokens"] for b, _ in mock.requests] == [16384, 8192], (r.stderr, mock.requests))

# Muse Code runs as its own client; a stand-in for `muse` records each call.
muse_bin = tmp / "muse-bin"
muse_bin.mkdir()
(muse_bin / "muse").write_text("""#!/usr/bin/env python3
import json, os, signal, sys, time
a = sys.argv[1:]
log = os.environ["MUSE_LOG"]
if a == ["usage"]: sys.exit(0 if os.path.exists(log + ".in") else 1)
if a == ["login"]: open(log + ".in", "w").close(); print("Approve code AB-12"); sys.exit(0)
if a == ["exec", "--list-models"]: print("muse-spark-1.3\\nmuse-wonder-1.0"); sys.exit(0)
o = dict(zip(a[2::2], a[3::2]))
prompt = open(o["--prompt-file"]).read()
images = [a[i + 1] for i, x in enumerate(a) if x == "--image"]
for p in images:  # the real muse refuses the whole turn over one of these
    try: open(p, "rb").read()
    except OSError as e: print(f"failed to read --image {p}: {e.strerror} (os error {e.errno})", file=sys.stderr); sys.exit(1)
with open(log, "a") as f: f.write(json.dumps([o["--session-id"], o["--model"], prompt, "META_API_KEY" in os.environ, os.environ.get("SAIREN_AGENT_ID", ""), os.environ.get("SAIREN_EXE", ""), images, o.get("--reasoning-effort")]) + "\\n")
if "inbox-" in prompt:
    # Muse Code's own shell, which is the only way it can reach the inbox.
    import subprocess
    exe = os.environ["SAIREN_EXE"]
    subprocess.run([exe, "inbox", "name", "muse-lexer-split", "Splitting from Muse"], check=True)
    if "inbox-send-test" in prompt:
        subprocess.run([exe, "inbox", "send", "fix-auth-refresh", "Token.tag from Muse"], check=True)
    if "inbox-self-test" in prompt:
        shell = {k: v for k, v in os.environ.items() if k != "SAIREN_AGENT_ID"}
        subprocess.run([exe, "inbox", "send", "muse-lexer-split", "shell mail while busy"], env=shell, check=True)
def say(t, **p): print(json.dumps({"payload_type": t, "payload": p}), flush=True)
if "fail" in prompt.split(): say("run.terminal.failed", reason="out of quota"); sys.exit(1)
if "hang" in prompt.split():
    signal.signal(signal.SIGINT, lambda *_: (open(log + ".int", "w").close(), os._exit(130)))
    say("run.output.delta", text="Partial."); time.sleep(60)
say("task.lifecycle.proposed", event={"task_id": "t", "task_kind": "tool.bash"})
say("task.lifecycle.started", event={"task_id": "t", "background_target": {"tool_call_id": "c"}})
say("tool.result", call_id="c", text=json.dumps({"command": "cat data.txt", "description": "Read the data file", "exit_code": 0, "output": "41"}), correlation_facts={"tool_name": "bash", "outcome": "success"})
answer = "```mmd\\nflowchart LR\\n script -->|nodes| tree[tree.js]\\n```" if "draw-the-architecture" in prompt else "Muse answer."
say("run.output.delta", text=answer)
say("run.usage", models=[{"model": o["--model"], "input_tokens": 9, "output_tokens": 2}])
say("run.terminal.completed", text=answer)
""")
(muse_bin / "muse").chmod(0o755)
muse_log = tmp / "muse.log"
muse_env = {**env, "PATH": f"{muse_bin}:{env['PATH']}", "MUSE_LOG": str(muse_log),
            "META_API_KEY": "must-not-bill", "SAIREN_CONFIG_DIR": str(tmp / "muse-config")}
def muse_run(*args, stdin=None, environ=None):
    return subprocess.run([SAIREN, *args], cwd=tmp, env=environ or muse_env, input=stdin,
                          capture_output=True, text=True, timeout=20)
def muse_calls():
    return [json.loads(line) for line in muse_log.read_text().splitlines()] if muse_log.exists() else []
r = muse_run("login", "muse-code")
check("muse-code signs in through muse", r.returncode == 0 and "Approve code AB-12" in r.stdout
      and "Signed in to Muse Code" in r.stdout, (r.stdout, r.stderr))
check("muse-code lists muse's models", muse_run("models", "muse-code").stdout == "muse-spark-1.3\nmuse-wonder-1.0\n")
r = muse_run("--json", "-p", "read it")
events = [json.loads(line) for line in r.stdout.splitlines()]
check("a muse-code turn shows its tools and answer",
      r.returncode == 0 and [e["type"] for e in events] == ["tool_start", "tool_end", "text", "done"]
      and events[0]["display"] == "Read the data file"
      and json.loads(events[0]["arguments"]) == {"command": "cat data.txt", "description": "Read the data file"} and events[1]["output"] == "41", (r.stdout, r.stderr))
check("muse gets the prompt without the billed key",
      len(muse_calls()) == 1 and muse_calls()[0][1] == "muse-spark-1.3"
      and muse_calls()[0][2].endswith("read it") and not muse_calls()[0][3], muse_calls())
# Muse's own prompt tells it to draw with text characters, since it can't
# know this transcript renders Mermaid. Without this it hand-draws boxes.
check("muse knows the transcript draws mermaid, without sairen's tools",
      "```mmd works too" in muse_calls()[0][2] and "Don't hand-draw" in muse_calls()[0][2]
      and "execute's optional mmd" not in muse_calls()[0][2], muse_calls()[0][2])
# A marker is plain text, so a pasted transcript can quote sairen's own
# example and name a file that never existed here. The readable picture
# still goes, the missing and corrupt ones just warn, and the turn runs
# instead of dying on --image and failing again on every `.` resend.
image_dir = Path(env["XDG_STATE_HOME"]) / "sairen" / "images"
image_dir.mkdir(parents=True, exist_ok=True)
real_image = image_dir / "1111111111111111.png"
real_image.write_bytes(png)
(image_dir / "2222222222222222.png").write_text("not a picture")
r = muse_run("-p", "look at [Image 0123456789abcdef.png] and [Image 1111111111111111.png]"
             " and [Image 2222222222222222.png]")
check("a marker without a readable image doesn't stop a muse turn",
      r.returncode == 0 and "Muse answer." in r.stdout
      and "image 0123456789abcdef.png not sent (FileNotFound)" in r.stderr
      and "image 2222222222222222.png not sent (not a supported image)" in r.stderr
      and muse_calls()[-1][6] == [str(real_image)]
      and muse_calls()[-1][2].endswith("[Image 2222222222222222.png]"),
      (r.returncode, r.stdout, r.stderr, muse_calls()))
r = muse_run("--thinking", "ultra", "-p", "think hard")
check("muse-code takes its own effort tier, and auto leaves it alone",
      r.returncode == 0 and muse_calls()[-1][7] == "ultra" and muse_calls()[0][7] is None, muse_calls())
r = muse_run("-p", "please fail now")
check("a failed muse turn says why", r.returncode == 1 and "out of quota" in r.stderr, (r.stdout, r.stderr))
r = muse_run("--no-tools", "-p", "x")
check("muse-code refuses to run without tools", r.returncode == 1 and "always has its own tools" in r.stderr, r.stderr)
bare_bin = tmp / "bare-bin"
bare_bin.mkdir()
(bare_bin / "env").symlink_to(shutil.which("env"))
r = muse_run("-p", "x", environ={**muse_env, "PATH": str(bare_bin)})
check("a missing muse command is named", r.returncode == 1 and "isn't installed" in r.stderr, r.stderr)

folder_trust("add", muse_env)
muse_log.unlink()
master, slave = pty.openpty()
fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 20, 90, 0, 0))
proc = spawn_tty(slave, [SAIREN], muse_env)
os.close(slave)
screen = Screen(20, 90)
pump("Ask cinnamon…")
send("first question\r")
lines = pump("Muse answer.")
check("the TUI shows what muse ran", any("Read the data file" in x for x in screen.scrollback + lines)
      and not any("cat data.txt" in x for x in screen.scrollback + lines), lines)
pump(settle=.3)
send("hang here\r")
pump("Partial.")
send(b"\x03")
deadline = time.time() + 8
while not Path(str(muse_log) + ".int").exists() and time.time() < deadline:
    pump(settle=.1)
check("Ctrl-C lets muse stop itself", Path(str(muse_log) + ".int").exists())
pump(settle=.5)
send("second question\r")
deadline = time.time() + 8
while len(muse_calls()) < 3 and time.time() < deadline:
    pump(settle=.1)
calls = muse_calls()
check("one muse session carries the conversation, and only news is sent",
      len(calls) == 3 and len({c[0] for c in calls}) == 1 and calls[2][2] == "second question", calls)
pump(settle=.5)
send("/new\r")
pump(settle=.5)
send("third question\r")
deadline = time.time() + 8
while len(muse_calls()) < 4 and time.time() < deadline:
    pump(settle=.1)
check("/new starts another muse session", len(muse_calls()) == 4 and muse_calls()[3][0] != calls[0][0], muse_calls())
pump(settle=.5)
send("draw-the-architecture\r")
lines = pump("tree.js")
check("a muse mmd fence draws in the TUI instead of staying source",
      any("tree.js" in x for x in screen.scrollback + lines)
      and not any("flowchart" in x for x in screen.scrollback + lines), lines)
pump(settle=.5)
send("/exit\r")
check("the muse-code session exits cleanly", proc.wait(timeout=5) == 0)

# Antigravity models run in Google's own client the same way, with a stand-in
# for `agy` that names each conversation itself, as the real one does.
agy_bin = tmp / "agy-bin"
agy_bin.mkdir()
(agy_bin / "agy").write_text(r"""#!/usr/bin/env python3
import json, os, signal, sys, time
a = sys.argv[1:]
log = os.environ["AGY_LOG"]
if a == ["login", "--status"]: sys.exit(0 if os.path.exists(log + ".in") else 1)
if a == ["login"]: open(log + ".in", "w").close(); print("Opening the browser"); sys.exit(0)
if a == ["usage", "--json"]:
    print(json.dumps({"command": {"data": {"groups": [{"name": "Gemini Models", "buckets": [{"id": "gemini-weekly", "name": "Weekly Limit Remaining",
        "description": "It will fully refresh in 3 days, 2 hours.", "remaining_fraction": 0.4}]}, {"name": "Claude and GPT models", "buckets": [
        {"id": "3p-5h", "name": "Five Hour Limit Remaining", "remaining_fraction": 1}]}]}}}))
    sys.exit(0)
if a == ["models"]:
    print("Fetching available models...")
    for m in ("gemini-4-carbon-medium", "gemini-4-carbon-low", "claude-opus-5-5-high"): print(m + "\t" + m.title())
    sys.exit(0)
if a and a[0] == "acp":
    # The interactive half: JSON-RPC, one process for the whole session.
    sid = None; settings = {}; made = 0
    def put(**m): print(json.dumps({"jsonrpc": "2.0", **m}), flush=True)
    def update(kind, **u): put(method="session/update", params={"sessionId": sid, "update": {"sessionUpdate": kind, **u}})
    def note(**m):
        with open(log, "a") as f: f.write(json.dumps({"pid": os.getpid(), "args": a, "sid": sid, **m}) + "\n")
    for line in sys.stdin:
        m = json.loads(line); method = m.get("method"); p = m.get("params", {})
        if method == "initialize": put(id=m["id"], result={"protocolVersion": 1}); note(init=p)
        elif method == "session/new": made += 1; sid = f"conv-{os.getpid()}-{made}"; put(id=m["id"], result={"sessionId": sid}); note(new=p)
        elif method == "session/resume":
            if os.path.exists(log + ".lost"): put(id=m["id"], error={"code": -32603, "message": "Failed to read session"}); continue
            sid = p["sessionId"]; put(id=m["id"], result={"sessionId": sid}); note(resumed=sid)
        elif method == "session/set_config_option":
            settings[p["configId"]] = p["value"]
            put(id=m["id"], result={"configOptions": [{"id": "thought_level", "currentValue": settings.get("thought_level", "high")}]})
        elif method == "session/prompt":
            text = p["prompt"][0]["text"]; words = text.split(); why = "end_turn"
            note(prompt=text, settings=dict(settings), kinds=[b["type"] for b in p["prompt"]])
            if "vanish" in words: os._exit(1)
            if "question" in words:
                # Like the real one, a form if the client takes them and chat if not.
                q = lambda title, *names: {"type": "string", "title": title, "oneOf": [{"const": str(i), "title": n} for i, n in enumerate(names, 1)]}
                fields = {"q1": q("Which color?", "(Recommended) Blue", "Green"), "q1_other": {"type": "string", "title": "Other"}}
                if "two" in words: fields.update(q2=q("Which size?", "Small", "Large"), q2_other={"type": "string", "title": "Other"})
                if "several" in words: fields = {"q1": {"type": "array", "title": "Which sizes?", "items": {"anyOf": [{"const": "1", "title": "Small"}, {"const": "2", "title": "Large"}]}}, "q1_other": {"type": "string", "title": "Other"}}
                if "unsupported" in words: fields = {"q1": {"type": "integer", "title": "How many?"}}
                put(id="f1", method="elicitation/create", params={"sessionId": sid, "mode": "form",
                    "message": "The agent has 2 questions." if "two" in words else fields["q1"]["title"], "requestedSchema": {"type": "object", "properties": fields}})
                m2 = json.loads(sys.stdin.readline()); note(form=m2.get("result"), refused="error" in m2)
                update("agent_message_chunk", content={"type": "text", "text": "Asking in chat." if "error" in m2 else "Heard you."})
                put(id=m["id"], result={"stopReason": "end_turn"}); continue
            if "hang" in words:
                update("agent_message_chunk", content={"type": "text", "text": "Partial."})
                while json.loads(sys.stdin.readline()).get("method") != "session/cancel": pass
                open(log + ".int", "w").close(); why = "cancelled"
            else:
                raw = {"CommandLine": "cat data.txt"}; call = {"toolCallId": f"call-{m['id']}", "name": "run_command", "title": "cat data.txt", "rawInput": raw}
                update("tool_call", status="in_progress", **call)
                allowed = True
                if "permit" in words:
                    put(id="p1", method="session/request_permission", params={"sessionId": sid, "toolCall": call, "options": [
                        {"optionId": "yes-id", "name": "Allow", "kind": "allow_once"}, {"optionId": "no-id", "name": "Deny", "kind": "reject_once"}]})
                    outcome = json.loads(sys.stdin.readline())["result"]["outcome"]; note(outcome=outcome)
                    allowed = outcome.get("optionId") == "yes-id"
                out = "Command exited with code 0.\n\nCommand output:\n41\r\n" if allowed else "denied"
                update("tool_call_update", status="completed" if allowed else "failed", content=[{"type": "content", "content": {"type": "text", "text": out}}], **call)
                if "edit" in words:
                    e = {"toolCallId": f"edit-{m['id']}", "name": "edit_file", "rawInput": {"Path": os.path.join(os.getcwd(), "fruit.txt")}}
                    update("tool_call", status="in_progress", **e)
                    update("tool_call_update", status="completed", content=[{"type": "diff", "path": e["rawInput"]["Path"], "oldText": "one\nbanana\n", "newText": "one\nmango\n"}], **e)
                update("agent_message_chunk", content={"type": "text", "text": "Ran it." if allowed else "Not allowed."})
            update("usage_update", used=18000, size=1000000)
            put(id=m["id"], result={"stopReason": why, "usage": {"inputTokens": 9, "cachedReadTokens": 4, "outputTokens": 2, "thoughtTokens": 1}})
    note(closed=True)
    sys.exit(0)
o = dict(x[2:].split("=", 1) for x in a if "=" in x)
prompt = json.loads(sys.stdin.read())["message"]["content"]
calls = sum(1 for _ in open(log)) if os.path.exists(log) else 0
cid = o.get("conversation") or f"conv-{calls}"
with open(log, "a") as f: f.write(json.dumps([o, a, prompt, cid]) + "\n")
def say(event, body, **top): print(json.dumps({"event": event, **top, event: body}), flush=True)
def step(i, state, kind, **more): say("step_update", {"conversation_id": cid, "step_index": i, "state": state, "step_type": kind, **more})
say("init", {"model": o["model"], "cwd": os.getcwd(), "permission_mode": "request-review"}, conversation_id=cid)
if "fail" in prompt.split():
    say("result", {"conversation_id": cid, "status": "ERROR", "error": "weekly limit reached\nsecond line"}); sys.exit(1)
info = {"name": "run_command", "parameters": {"CommandLine": "cat data.txt"}}
step(1, "ACTIVE", "tool", tool_name="run_command", tool_info=info)
step(1, "DONE", "tool", tool_name="run_command", tool_info={**info, "output": "Command exited with code 0.\n\nCommand output:\n41\r\n"})
step(2, "ACTIVE", "agent_response", text_delta="Agy answer.")
step(2, "DONE", "agent_response", text_delta="\n", usage={"input_tokens": 9, "cache_read_tokens": 4, "output_tokens": 2, "thinking_tokens": 1})
say("result", {"conversation_id": cid, "status": "SUCCESS", "response": "Agy answer.\n"})
""")
(agy_bin / "agy").chmod(0o755)
agy_log = tmp / "agy.log"
agy_env = {**env, "PATH": f"{agy_bin}:{env['PATH']}", "AGY_LOG": str(agy_log),
           "SAIREN_CONFIG_DIR": str(tmp / "agy-config")}
def agy_run(*args, environ=None):
    return subprocess.run([SAIREN, *args], cwd=tmp, env=environ or agy_env, stdin=subprocess.DEVNULL,
                          capture_output=True, text=True, timeout=20)
def agy_calls():
    return [json.loads(line) for line in agy_log.read_text().splitlines()] if agy_log.exists() else []
r = agy_run("login", "antigravity")
check("antigravity signs in through agy", r.returncode == 0 and "Opening the browser" in r.stdout
      and "Signed in to Antigravity" in r.stdout, (r.stdout, r.stderr))
check("antigravity lists each model once", agy_run("models", "antigravity").stdout == "gemini-4-carbon\nclaude-opus-5-5\n")
r = agy_run("models", "--sairen-levels", "antigravity")
check("the picker gets each antigravity model's levels",
      r.stdout == "gemini-4-carbon\tlow,medium\nclaude-opus-5-5\thigh\n", (r.stdout, r.stderr))
r = agy_run("--sairen-plan", "antigravity")
check("agy's two sets of limits stay apart", {(w["scope"], w["used"]) for w in json.loads(r.stdout)["windows"]} >= {("all", 60), ("others", 0)}, (r.stdout, r.stderr))
r = agy_run("--json", "-p", "read it")
events = [json.loads(line) for line in r.stdout.splitlines()]
check("an antigravity turn shows its tools and answer",
      r.returncode == 0 and [e["type"] for e in events] == ["tool_start", "tool_end", "text", "done"]
      and json.loads(events[0]["arguments"]) == {"CommandLine": "cat data.txt"}
      and events[1]["output"] == "41\n" and events[2]["text"] == "Agy answer.", (r.stdout, r.stderr))
check("agy starts its own conversation, approving everything by default",
      len(agy_calls()) == 1 and agy_calls()[0][0]["model"] == "gemini-4-carbon"
      and not {"conversation", "effort"} & agy_calls()[0][0].keys()
      and "--dangerously-skip-permissions" in agy_calls()[0][1]
      and agy_calls()[0][2].endswith("read it"), agy_calls())
r = agy_run("--model", "gemini-4-carbon-low", "--thinking", "high", "-p", "think")
check("a level replaces the one in an antigravity model's name",
      r.returncode == 0 and agy_calls()[-1][0]["model"] == "gemini-4-carbon"
      and agy_calls()[-1][0]["effort"] == "high", (r.stderr, agy_calls()))
for approval, wanted in (("ask", []), ("auto", ["--mode=auto"]), ("full", ["--dangerously-skip-permissions"])):
    agy_run("settings", "set", "agy-approval", approval)
    agy_run("-p", "approvals")
    given = [x for x in agy_calls()[-1][1] if x.startswith("--mode=") or "skip-permissions" in x]
    check(f"headless agy gets {approval} approval", given == wanted, given)
agy_run("settings", "unset", "agy-approval")
r = agy_run("-p", "please fail now")
check("a failed antigravity turn says why", r.returncode == 1 and "weekly limit reached" in r.stderr
      and "second line" not in r.stderr, (r.stdout, r.stderr))
r = agy_run("--no-tools", "-p", "x")
check("antigravity refuses to run without tools", r.returncode == 1 and "always has its own tools" in r.stderr, r.stderr)
r = agy_run("-p", "x", environ={**agy_env, "PATH": str(bare_bin)})
check("a missing agy command is named", r.returncode == 1 and "agy command isn't installed" in r.stderr, r.stderr)

folder_trust("add", agy_env)
agy_log.unlink()
def agy_tty(*args):
    global proc, screen, master
    master, slave = pty.openpty()
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 100, 0, 0))
    proc = spawn_tty(slave, [SAIREN, *args], agy_env)
    os.close(slave)
    screen = Screen(24, 100)
    pump("Ask cinnamon…")
def agy_seen(key):
    return [c for c in agy_calls() if key in c]
def agy_until(ready):
    deadline = time.time() + 8
    while not ready() and time.time() < deadline: pump(settle=.1)
    pump(settle=.5)
agy_tty()
send("hang here\r")
pump("Partial.")
send(b"\x03")
agy_until(lambda: Path(str(agy_log) + ".int").exists())
check("Ctrl-C cancels the agy turn", Path(str(agy_log) + ".int").exists())
send("permit second\r")
lines = pump("Let Antigravity run this command?", settle=.5)
check("an agy command waits for the user, shown whole", any("cat data.txt" in x for x in lines)
      and any("› 2. Deny" in x for x in lines) and not agy_seen("outcome"), lines)
send("yes")                                # meant for the composer; answers nothing
pump(settle=.3)
check("typing doesn't answer an approval", not agy_seen("outcome"), agy_calls())
send("\r")
pump("Not allowed.")
check("Enter alone denies", agy_seen("outcome")[-1]["outcome"] == {"outcome": "selected", "optionId": "no-id"}, agy_calls())
pump(settle=.5)
send("permit third edit\r")
pump("Let Antigravity run this command?", settle=.5)
send("1")
pump("Ran it.")
pump(settle=.5)
check("choosing Allow allows that one", agy_seen("outcome")[-1]["outcome"] == {"outcome": "selected", "optionId": "yes-id"}, agy_calls())
shown = screen.scrollback + screen.lines()
check("an agy edit draws its diff", any("banana" in x for x in shown) and any("mango" in x for x in shown), shown)
send("permit fourth\r")
pump("Let Antigravity run this command?", settle=.5)
send(b"\x1b")
agy_until(lambda: len(agy_seen("outcome")) == 3)
check("Esc on an approval denies it", agy_seen("outcome")[-1]["outcome"]["optionId"] == "no-id", agy_calls())
asked = agy_seen("prompt")
check("one agy process and conversation carry the session, and only news is sent",
      len(asked) == 4 and len({c["pid"] for c in asked}) == 1 and len({c["sid"] for c in asked}) == 1
      and asked[1]["prompt"] == "permit second" and asked[0]["settings"] == {"model": "gemini-4-carbon"}, asked)
start = agy_seen("init")[0]
check("cinnamon names itself to agy, which approves everything by default", start["args"] == ["acp", "--dangerously-skip-permissions"]
      and start["init"]["clientInfo"]["name"] == "cinnamon" and "_meta" not in start["init"]
      and agy_seen("new")[0]["new"]["mcpServers"] == [], start)
check("cinnamon tells agy it takes questions as forms", start["init"]["clientCapabilities"] == {"elicitation": {"form": {}}}, start)
def agy_ask(prompt, *steps, ends="Heard you."):
    before = len(agy_seen("form"))
    send(prompt + "\r")
    for wait, keys in steps:
        shown = pump(wait, settle=.4)
        send(keys)
    agy_until(lambda: len(agy_seen("form")) > before)
    pump(ends, settle=.5)
    return agy_seen("form")[-1], shown if steps else screen.lines()
got, lines = agy_ask("question one", ("Which color?", "2"))
check("an agy question comes up as choices", any("› 1. (Recommended) Blue" in x for x in lines) and any("2. Green" in x for x in lines)
      and any("Type another answer" in x for x in lines), lines)
check("choosing one answers agy", got["form"] == {"action": "accept", "content": {"q1": "2"}}, got)
got, _ = agy_ask("question two", ("1 of 2 — Which color?", "purple\r"), ("2 of 2 — Which size?", "\x1b"))
check("a typed answer reaches agy and Esc skips one question", got["form"] == {"action": "accept", "content": {"q1_other": "purple"}}, got)
got, _ = agy_ask("question again", ("Which color?", "\x1b"))
check("Esc on the only question cancels it", got["form"] == {"action": "cancel"}, got)
got, lines = agy_ask("question several", ("Which sizes?", " "), ("[x] 1. Small", "2\r"))
check("a multi-select agy question toggles choices and submits an array", any("[x] 1. Small" in x for x in lines) and got["form"] == {"action": "accept", "content": {"q1": ["1", "2"]}}, (got, lines))
got, _ = agy_ask("question unsupported", ends="Asking in chat.")
check("a question the composer can't show goes back to chat", got["refused"], got)
# The picker moves the live conversation to another model, levels included.
send("/model\r")
pump("claude-opus-5-5", settle=.3)
send("opus")
lines = pump("Filter: opus", settle=.3)
check("the picker shows an agy model's own levels", any("Thinking" in x and "high" in x and "from its catalog" in x and "medium" not in x for x in lines), lines)
send("\r")
pump("Saved antigravity/claude-opus-5-5")
send(b"\x1b")
pump(settle=.5)
send(b"\x1b")
pump(settle=.5)
send("on another model\r")
agy_until(lambda: agy_seen("prompt")[-1]["prompt"] == "on another model")
moved = agy_seen("prompt")[-1]
check("switching models keeps the agy conversation", moved["prompt"] == "on another model" and moved["sid"] == asked[0]["sid"]
      and moved["pid"] == asked[0]["pid"] and moved["settings"]["model"] == "claude-opus-5-5", moved)
send("\x1b[Z")
pump("Thinking: high")
send("with a level\r")
agy_until(lambda: agy_seen("prompt")[-1]["prompt"] == "with a level")
check("Shift-Tab sets agy's thinking level", agy_seen("prompt")[-1]["settings"].get("thought_level", "high") == "high", agy_calls())
send("/context\r")
pump("18k of 1m tokens", settle=.4)
send("/usage\r")
lines = pump("100% left", settle=.4)
shown = [x for x in screen.scrollback + lines if "left" in x or "tokens" in x and "used" in x]
check("/context shows agy's own count and /usage its plan limits", any("18k of 1m tokens" in x for x in shown)
      and any("40% left · refreshes in 3 days, 2 hours" in x for x in shown) and any("100% left" in x for x in shown), shown[-30:])
send(b"\x1b")
pump("Ask cinnamon…")
send("vanish now\r")
pump("agy stopped before the turn was complete")
pump(settle=.5)
send("after the crash\r")
pump("Ran it.")
pump(settle=.5)
check("a new agy process picks the conversation up again",
      agy_seen("resumed")[-1]["resumed"] == asked[0]["sid"] and agy_seen("prompt")[-1]["pid"] != asked[0]["pid"], agy_calls())
# Leaving full approval takes a new process; ask and auto share one.
def approve(choice, moves):
    send("/settings agy\r")
    pump("What Antigravity runs without asking", settle=.3)
    send(moves + "\r")
    pump("Saved · applies from", settle=.3)
    send(b"\x1b")
    pump(settle=.5)
    send(f"now {choice}\r")
    agy_until(lambda: agy_seen("prompt")[-1]["prompt"] == f"now {choice}")
    return agy_seen("prompt")[-1]
full = agy_seen("prompt")[-1]
asks, autos, again = approve("ask", "\x1b[A\x1b[A"), approve("auto", "\x1b[B"), approve("full", "\x1b[B")
check("changing agy's approvals keeps the conversation",
      {c["sid"] for c in (full, asks, autos, again)} == {full["sid"]}
      and asks["pid"] != full["pid"] and autos["pid"] == asks["pid"] and again["pid"] != autos["pid"], agy_calls())
check("agy is told each approval choice",
      asks["args"] == ["acp"] and asks["settings"]["mode"] == "default" and autos["settings"]["mode"] == "auto"
      and again["args"] == ["acp", "--dangerously-skip-permissions"] and "mode" not in again["settings"], agy_calls())
send("/new\r")
pump(settle=.5)
send("fresh start\r")
agy_until(lambda: agy_seen("prompt")[-1]["prompt"].endswith("fresh start"))
check("/new starts another agy conversation", agy_seen("prompt")[-1]["sid"] not in (None, asked[0]["sid"]), agy_calls())
Path(str(agy_log) + ".lost").touch()
send("vanish again\r")
pump("agy stopped before the turn was complete")
pump(settle=.5)
send("still there\r")
pump("no longer has this conversation")
pump("Ran it.")
pump(settle=.5)
last = agy_seen("prompt")[-1]
check("a conversation agy lost starts over with the instructions",
      last["prompt"].endswith("still there") and "Working directory" in last["prompt"], last)
pid = last["pid"]
send("/exit\r")
check("the antigravity session exits cleanly", proc.wait(timeout=5) == 0)
deadline = time.time() + 5
while Path(f"/proc/{pid}").exists() and "Z" not in Path(f"/proc/{pid}/stat").read_text() and time.time() < deadline: time.sleep(.05)
check("agy ends with sairen", not Path(f"/proc/{pid}").exists() or ") Z" in Path(f"/proc/{pid}/stat").read_text())

# Live m.todo panel, /todo toggle mid-turn, resize compaction, persistence,
# settling to a single line, and /new reset.
(tmp / "todo-go").unlink(missing_ok=True)
todo_script = "\n".join([
    "m.todo <<'LIST'",
    "Read auth code",
    "Add refresh",
    "Run tests",
    "LIST",
    "m.todo 2",
    "until [ -e todo-go ]; do sleep .02; done",
])
mock.reset([
    execute("td1", todo_script),
    reply("Still working."),
    execute("td2", "m.todo done"),
    reply("All finished."),
    execute("td3", "m.todo <<'LIST'\nStale task\nLIST"),
    reply("Left unfinished."),
    reply("Fresh turn."),
])
master, slave = pty.openpty()
fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 16, 80, 0, 0))
proc = spawn_tty(slave)
os.close(slave)
screen = Screen(16, 80)
pump("Ask cinnamon…")
send("start tasks\r")
lines = pump("Add refresh")
# The progress line is the frame's bottom edge, so the composer sits
# exactly where it sat without a list: frame at 12, edge at 14.
def running(line, task):
    # A live task turns with the tool rows' spinner.
    return any(f"{glyph} {task}" in line for glyph in "⠋⠙⠸⢰⣠⣄⡆⠇")
check("m.todo renders live panel above the composer and progress in its bottom edge",
      any("Tasks 1/3" in x for x in lines[6:12])
      and any(running(x, "Add refresh") for x in lines[9:12])
      and any("✓ Read auth code" in x for x in lines[:12])
      and any(running(x, "Add refresh") for x in lines[:12])
      and lines[12].startswith("╭")
      and lines[14].startswith("╰━━━━") and " 1/3 · 33% ─╯" in lines[14],
      lines)
# /todo hides and restores the panel while the turn is running without steering.
send("/todo\r")
lines = pump(settle=.3)
todo_hidden_ok = (not any("Tasks 1/3" in x for x in lines) and lines[12].startswith("╭")
                  and " 1/3 · 33% ─╯" in lines[14])
send("/todo\r")
lines = pump("Tasks 1/3")
todo_shown_ok = any(running(x, "Add refresh") for x in lines[:12])
check("/todo hides and shows the panel while a turn is running",
      todo_hidden_ok and todo_shown_ok, lines)
# Short resize compacts the panel to a single line while keeping the composer anchored.
fcntl.ioctl(master, termios.TIOCSWINSZ, struct.pack("HHHH", 6, 80, 0, 0))
screen.resize(6)
proc.send_signal(signal.SIGWINCH)
lines = pump("Tasks 1/3")
check("short screen compacts the task panel cleanly",
      any("Tasks 1/3 · Add refresh" in x for x in lines)
      and any("Ask cinnamon…" in x for x in lines)
      and any(" 1/3 · 33% ─╯" in x for x in lines),
      lines)
fcntl.ioctl(master, termios.TIOCSWINSZ, struct.pack("HHHH", 16, 80, 0, 0))
screen.resize(16)
proc.send_signal(signal.SIGWINCH)
pump(settle=.25)
(tmp / "todo-go").touch()
lines = pump("Still working.")
check("unfinished task list settles into scrollback and does not send /todo as steering",
      sum("Tasks 1/3" in x for x in screen.scrollback + lines) == 1
      and any(" 1/3 · 33% ─╯" in x for x in lines)
      and all("/todo" not in json.dumps(b) for b, _ in mock.requests),
      (lines, screen.scrollback, mock.requests))
send("finish tasks\r")
lines = pump("All finished.")
check("completed task list settles to one summary line and clears the progress line",
      any("✓ 3 tasks" in x for x in screen.scrollback + lines)
      and not any("% ─╯" in x for x in lines),
      (lines, screen.scrollback))
send("leave stale\r")
pump("Left unfinished.")
send("/new\r")
pump(settle=.4)
send("after new\r")
lines = pump("Fresh turn.")
check("/new clears unfinished tasks",
      not any("Stale task" in x or "% ─╯" in x for x in lines),
      lines)
send("/exit\r")
check("the todo session exits cleanly", proc.wait(timeout=5) == 0)

# Driving a browser shows above the composer: what it does, then where. The
# stand-in below answers on the socket the browser extension's host opens.
browser_dir = tmp / "state/sairen/browser"
browser_dir.mkdir(parents=True, exist_ok=True)
browser_click = threading.Event()
browser_read = threading.Event()
browser_server = socket.socket(socket.AF_UNIX)
browser_server.bind(str(browser_dir / "1.sock"))
browser_server.listen()


def fake_browser():
    while True:
        try: conn, _ = browser_server.accept()
        except OSError: return
        with conn:
            head = conn.recv(4)
            if len(head) < 4: continue
            args = json.loads(conn.recv(struct.unpack("<I", head)[0]))
            # The extension unwraps the agent's ownership prefix before dispatch.
            if args[0] == "as":
                args = args[2:]
            page = "\ntab 7: My Shop http://shop.test/cart?token=sekrit"
            if args[0] == "click": browser_click.wait(8)
            said = {"open": "opened" + page, "type": 'filled [2 text "Email"]' + page,
                    "click": 'clicked [3 button "Buy"]' + page}.get(args[0], "ok")
            body = json.dumps({"id": 1, "ok": True, "text": said}).encode()
            conn.sendall(struct.pack("<I", len(body)) + body)


threading.Thread(target=fake_browser, daemon=True).start()


def after_click(handler):
    browser_read.wait(8)
    handler.sse(reply("Bought it."))


mock.reset([
    execute("b1", "m.browser open 'http://me:pw@shop.test/cart?token=sekrit'\nm.browser type Email hunter2\nm.browser click 3"),
    after_click,
])
master, slave = pty.openpty()
fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 18, 80, 0, 0))
proc = spawn_tty(slave)
os.close(slave)
screen = Screen(18, 80)
pump("Ask cinnamon…")
send("buy it\r")
lines = pump("clicking control 3")
at = next(i for i, x in enumerate(lines) if "clicking control 3" in x)
check("a browser being driven shows its action and page above the composer",
      "Browser" in lines[at] and "shop.test/cart · My Shop" in lines[at + 1]
      and lines[at + 3].startswith("╭"), lines)
browser_click.set()
lines = pump('clicked button "Buy"')
check("the browser stays on screen while the model thinks",
      any("shop.test/cart · My Shop" in x and "Browser" not in x for x in lines)
      and any("3 steps" in x for x in lines), lines)
browser_read.set()
lines = pump("Bought it.", settle=.4)
seen = screen.scrollback + lines
check("the browser settles to one line and shows no typed text or URL secrets",
      sum("Browser" in x for x in seen) == 1
      and any("✓ Browser  shop.test/cart · 3 steps · tab still connected" in x for x in seen)
      and not any(s in x for x in seen for s in ("hunter2", "sekrit", "me:pw")), seen)
send("/exit\r")
check("the browser session exits cleanly", proc.wait(timeout=5) == 0)
browser_server.close()
(browser_dir / "1.sock").unlink(missing_ok=True)

# Steps that name what they wait for run side by side, and the panel shows
# what's running without the dependencies behind it.
(tmp / "graph-go").unlink(missing_ok=True)
mock.reset([
    execute("tg1", "m.todo <<'LIST'\nBridge\nCore\nFrontend [after 1]\nVerify [after 2,3]\nLIST\nm.todo 2 3\n"
                   "until [ -e graph-go ]; do sleep .02; done\nm.todo done 3"),
    reply("Core is left."),
])
master, slave = pty.openpty()
fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 18, 80, 0, 0))
proc = spawn_tty(slave)
os.close(slave)
screen = Screen(18, 80)
pump("Ask cinnamon…")
send("release it\r")
lines = pump("2 running")
check("independent tasks are in progress together",
      any("Tasks 1/4 · 2 running" in x for x in lines) and any(running(x, "Core") for x in lines)
      and any(running(x, "Frontend") for x in lines), lines)
(tmp / "graph-go").touch()
lines = pump("Core is left.")
shown = screen.scrollback + lines
check("finishing one branch leaves the other running",
      any("Tasks 2/4" in x for x in shown) and any("✓ Frontend" in x for x in shown)
      and any("▸ Core" in x for x in shown) and any(x.rstrip().endswith("· Verify") for x in shown), shown)
send("/exit\r")
proc.wait(timeout=5)
os.close(master)

# Interrupted turn retains unfinished tasks, and a subagent calling m.todo
# cannot overwrite the parent's list.
(tmp / "todo-int").unlink(missing_ok=True)
parent_script = "\n".join([
    "m.todo <<'LIST'",
    "Parent first",
    "Parent second",
    "LIST",
    "m.agent <<'TASK'",
    "set child task",
    "TASK",
    "touch todo-int",
    "sleep 30",
])
child_script = "m.todo <<'LIST'\nChild hijacked\nLIST"
resume_gate = threading.Event()
def gated_resume(handler):
    resume_gate.wait(15)
    handler.sse(reply("After interrupt."))
mock.reset([
    execute("ti1", parent_script),
    execute("tc1", child_script),
    reply("Child finished."),
    gated_resume,
])
master, slave = pty.openpty()
fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 16, 80, 0, 0))
proc = spawn_tty(slave)
os.close(slave)
screen = Screen(16, 80)
pump("Ask cinnamon…")
send("run parent\r")
deadline = time.time() + 10
while not (tmp / "todo-int").exists() and time.time() < deadline:
    ready, _, _ = select.select([master], [], [], .05)
    if ready: screen.feed(os.read(master, 65536))
lines = pump("Parent first")
subagent_isolated = not any("Child hijacked" in x for x in screen.scrollback + lines)
send(b"\x03")
# The settled tasks can push the notice into scrollback, so look there too.
deadline = time.time() + 8
while not any("interrupted" in x for x in screen.scrollback + screen.lines()):
    if time.time() > deadline:
        raise AssertionError(f"no 'interrupted' in transcript: {screen.scrollback + screen.lines()}")
    pump(settle=.05)
lines = pump()
settled_count = sum("Tasks 0/2" in x for x in screen.scrollback + lines)
check("subagent m.todo cannot overwrite parent and interrupt retains unfinished tasks",
      subagent_isolated
      and settled_count == 1
      and any("▸ Parent first" in x for x in screen.scrollback + lines)
      and not any("Child hijacked" in x for x in screen.scrollback + lines),
      (settled_count, lines, screen.scrollback))
send("resume\r")
lines = pump("Waiting for model")
resumed_count = sum("Tasks 0/2" in x for x in screen.scrollback + lines)
check("unfinished tasks return live on the turn after an interrupt",
      resumed_count == settled_count + 1
      and any("Tasks 0/2" in x for x in lines[:12])
      and any("▸ Parent first" in x for x in lines[:12]),
      (settled_count, resumed_count, lines, screen.scrollback))
resume_gate.set()
pump("After interrupt.")
send("/exit\r")
check("the interrupted-todo session exits cleanly", proc.wait(timeout=5) == 0)

# --- m.ask -----------------------------------------------------------------
# Headless runs neither advertise the question nor wait for one.
mock.reset([execute("hask", "m.ask 'Which release?' stable preview"), reply("No user.")])
r = subprocess.run(base + ["-p", "ask please"], cwd=tmp, env=env,
                   capture_output=True, text=True, timeout=10)
check("headless m.ask fails promptly and stays out of the prompt",
      r.returncode == 0
      and "m.ask QUESTION" not in mock.requests[0][0]["messages"][0]["content"]
      and "m.ask requires an interactive parent session" in mock.requests[1][0]["messages"][-1]["content"],
      (r.returncode, r.stdout, mock.requests))

def ask_tools(index=-1):
    return [m["content"] for m in mock.requests[index][0]["messages"] if m["role"] == "tool"]

for gate in ("ask-go", "ask-settings", "ask-typed", "ask-exit"):
    (tmp / gate).unlink(missing_ok=True)
choice_script = "choice=$(m.ask 'Which release should I prepare?' stable preview)\nprintf 'selected=%s\\n' \"$choice\""
draft_script = ("until [ -e ask-go ]; do sleep .02; done\n"
                "name=$(m.ask 'Name the branch?')\nprintf 'name=%s\\n' \"$name\"")
settings_script = ("until [ -e ask-settings ]; do sleep .02; done\n"
                   "when=$(m.ask 'Question behind settings?' now later)\nprintf 'settings=%s\\n' \"$when\"")
typed_script = ("until [ -e ask-typed ]; do sleep .02; done\n"
                "choice=$(m.ask 'Typed ahead choice?' keep drop)\nprintf 'typed=%s\\n' \"$choice\"")
exit_script = ("until [ -e ask-exit ]; do sleep .02; done\n"
               "choice=$(m.ask 'One last choice?' keep drop)\nprintf 'last=%s\\n' \"$choice\"")
mock.reset([
    tool_call("as0", "search", json.dumps({"query": "ask the user to choose"})),
    tool_call("as1", "execute", json.dumps({"script": choice_script, "timeout": 1})),
    reply("Release done."),
    execute("as2", "color=$(m.ask 'Which color?' blue green)\nprintf 'color=%s\\n' \"$color\""),
    reply("Color done."),
    execute("as3", draft_script), reply("Name done."),
    execute("as4", "choice=$(m.ask 'Deploy now?' yes no) || { printf 'ask failed cleanly\\n'; exit 0; }"),
    reply("Cancel done."),
    execute("as5", "m.ask 'Only one?' solo || true\nm.parallel <<'JOBS' || true\nm.ask 'In parallel?' a b\nJOBS\nprintf 'errors handled\\n'"),
    reply("Errors done."),
    execute("as6", "(m.ask 'First queued question?' alpha beta >ask-one.txt) &\nsleep .15\n(m.ask 'Second queued question?' gamma delta >ask-two.txt) &\nwait\nprintf 'one=%s two=%s\\n' \"$(cat ask-one.txt)\" \"$(cat ask-two.txt)\""),
    reply("Queue done."),
    execute("as7", settings_script), reply("Settings question done."),
    execute("as8", "m.agent <<'TASK'\ntry asking\nTASK"),
    execute("as9", "m.ask 'Child question?' a b || true\nprintf 'child handled\\n'"),
    reply("Child finished."), reply("Subagent done."),
    execute("as10", typed_script), reply("Typed turn done."), reply("Next task done."),
    execute("as11", exit_script), reply("Exit answer."),
])
master, slave = pty.openpty()
fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 20, 80, 0, 0))
proc = spawn_tty(slave)
os.close(slave)
screen = Screen(20, 80)
pump("Ask cinnamon…")
send("ask me\r")
lines = pump("Which release should I prepare?")
check("m.ask stays at the bottom of the terminal",
      lines[-1].startswith("╰") and any("Which release should I prepare?" in x for x in lines[-10:]), lines)
check("m.ask draws choices in the composer and search can find it",
      any("1. stable" in x for x in lines) and any("2. preview" in x for x in lines)
      and any("Type another answer" in x for x in lines)
      and "m.ask QUESTION" in ask_tools(1)[-1],
      (lines, mock.requests[1][0]["messages"]))
time.sleep(1.2)  # past the script's one-second timeout, on purpose
send("\x1b[B\r")
lines = pump("Release done.")
check("a choice resumes the same script and answering time doesn't time it out",
      "selected=preview" in ask_tools()[-1]
      and any("› preview" in x for x in screen.scrollback + lines)
      and any("Ask cinnamon…" in x for x in lines),
      (ask_tools(), lines, screen.scrollback))

send("color\r")
pump("Which color?")
send("burnt orange\r")
pump("Color done.")
check("typing from a choice sends another answer",
      "color=burnt orange" in ask_tools()[-1], ask_tools())

send("name it\r")
pump("ask-go")
send("keep this draft")
pump("keep this draft")
(tmp / "ask-go").touch()
pump("Name the branch?")
send("feature/ask\r")
lines = pump("Name done.")
check("free text answers and the chat draft waits underneath",
      "name=feature/ask" in ask_tools()[-1]
      and any("keep this draft" in x for x in lines),
      (ask_tools(), lines))
send(b"\x15")  # Ctrl-U clears the restored draft

send("deploy\r")
pump("Deploy now?")
send(b"\x1b")
pump("Cancel done.")
check("Esc fails m.ask distinctly instead of answering emptily",
      "the user cancelled the question" in ask_tools()[-1]
      and "ask failed cleanly" in ask_tools()[-1], ask_tools())

send("bad questions\r")
pump("Errors done.")
check("invalid and parallel m.ask calls fail without a prompt",
      "at least two choices" in ask_tools()[-1]
      and "run m.ask outside m.parallel" in ask_tools()[-1]
      and "errors handled" in ask_tools()[-1], ask_tools())

send("two questions\r")
lines = pump("First queued question?")
send("2")
lines = pump("Second queued question?")
send("\r")
pump("Queue done.")
check("concurrent questions queue and keep their own answers",
      "one=beta two=gamma" in ask_tools()[-1], ask_tools())

send("settings first\r")
pump("ask-settings")
send("/settings\r")
pump("Provider login")
(tmp / "ask-settings").touch()
time.sleep(.4)
lines = pump()
settings_kept_keyboard = any("Provider login" in x for x in lines)
send(b"\x1b")
lines = pump("Question behind settings?")
check("a question waiting behind settings returns to the bottom",
      lines[-1].startswith("╰") and any("Question behind settings?" in x for x in lines[-10:]), lines)
send("\r")
pump("Settings question done.")
check("settings keeps the keyboard and the question waits behind it",
      settings_kept_keyboard and "settings=now" in ask_tools()[-1], ask_tools())

send("delegate\r")
pump("Subagent done.")
child_tools = ask_tools(-2)
check("a subagent can't reach the terminal with m.ask",
      any("m.ask requires an interactive parent session" in x for x in child_tools)
      and not any("Child question?" in x for x in screen.lines()),
      (child_tools, screen.lines()))

# Typeahead behind a queued command isn't an answer to a question the
# user hadn't seen yet: some of it sits undecoded, the rest in the kernel.
send("typed ahead\r")
pump("ask-typed")
send("/new\rbuffered ")
pump()
send("next task\r")
pump()
(tmp / "ask-typed").touch()
pump("Typed ahead choice?")
send("\r")
pump("Next task done.")
check("trailing typeahead survives the question in order",
      "typed=keep" in ask_tools(-2)[-1]
      and mock.requests[-1][0]["messages"][-1] == {"role": "user", "content": "buffered next task"},
      (ask_tools(-2), mock.requests[-1][0]["messages"]))

# A command queued before the question arrives still runs after the turn.
send("last one\r")
pump("ask-exit")
send("/exit\r")
(tmp / "ask-exit").touch()
pump("One last choice?")
send("\r")
exited = proc.wait(timeout=5)
check("the queued /exit runs after the answered turn",
      "last=keep" in ask_tools()[-1] and exited == 0, ask_tools())

# A dead sign-in must not keep sairen from opening: /login is the fix, and
# the same session has to pick the new credential up.
dead_dir = tmp / "dead-config"
dead_dir.mkdir()
(dead_dir / "auth.json").write_text(json.dumps({"default": "claude", "providers": {
    "claude": {"type": "oauth", "access": "dead", "expires": 1},
    "groq": {"type": "api_key", "key": "dead-key", "base_url": mock.url, "model": "mock-1"}}}))
dead_env = {**settings_env, "SAIREN_CONFIG_DIR": str(dead_dir)}
for name in ("SAIREN_PROVIDER", "SAIREN_MODEL", "SAIREN_BASE_URL", "SAIREN_API_KEY"):
    dead_env.pop(name, None)
r = configured("-p", "hi", stdin="", environ=dead_env)
check("a dead sign-in still fails a one-shot run",
      r.returncode == 1 and "sign-in expired" in r.stderr, (r.stdout, r.stderr))
folder_trust("add", dead_env)
mock.reset([reply("Back online.")])
master, slave = pty.openpty()
fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 30, 100, 0, 0))
proc = spawn_tty(slave, [SAIREN, "first prompt"], environ=dead_env)
os.close(slave)
buf = b""
opened = read_until("Type /login to sign in")
read_until("not signed in")
send("still there?\r")
read_until("sign-in expired")
read_until("Type /login to sign in")
blocked_requests = len(mock.requests)
send("/login\r")
read_until("Choose a provider to sign in to")
send("groq")       # which has a saved key
read_until(f"1 of {len(expected_providers)}")
send("\r")
read_until("Paste or type the API key")
send("live-key\r")
read_until("mock-2")
(tmp / "AGENTS.md").mkdir()   # connecting reads it again, and can't
send("\x1b[B\r")   # the model chosen here is the one this session uses
read_until("(it's a directory)")
read_until("groq/mock-2")
(tmp / "AGENTS.md").rmdir()
check("a sign-in with a bad AGENTS.md connects and says so without another key", proc.poll() is None)
send("/model\r")
read_until("groq/mock-2")
send(b"\x1b")
collect(.2)
send("hello again\r")
read_until("Back online.")
send("/exit\r")
check("cinnamon opens with a dead sign-in and /login reconnects the session",
      proc.wait(timeout=5) == 0 and b"sign-in expired" in opened
      and blocked_requests == 0 and len(mock.requests) == 1
      and mock.requests[0][1].get("Authorization") == "Bearer live-key"
      and mock.requests[0][0]["model"] == "mock-2"
      and [m["content"] for m in mock.requests[0][0]["messages"][1:]] == ["hello again"],
      (opened, blocked_requests, mock.requests))

mock.reset([(429, "slow down", {"Retry-After": "20"}), reply("After the limit.")])
master, slave = pty.openpty()
fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))
proc = spawn_tty(slave)
os.close(slave)
buf = b""
read_until("Ask cinnamon…")
send("go\r")
read_until("Rate limited, retrying in")
send("draft kept")
read_until("draft kept")
send(b"\x03")
read_until("interrupted")
send("\r")
read_until("After the limit.")
send("/exit\r")
check("the footer counts down, keeps the composer live, and Ctrl-C cancels",
      proc.wait(timeout=5) == 0 and len(mock.requests) == 2
      and mock.requests[1][0]["messages"][-1]["content"] == "draft kept", mock.requests)

# A stale list is nudged on a tool result, and a finished goal closes it.
mock.reset([
    execute("n1", "m.todo <<'LIST'\nWrite it\nCheck it\nLIST"),
    execute("n2", "echo one"),
    execute("n3", "echo two"),
    reply("Half way."),
    reply("All checked.\n\nGOAL: DONE"),
])
master, slave = pty.openpty()
fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 30, 100, 0, 0))
proc = spawn_tty(slave)
os.close(slave)
screen = Screen(30, 100)
pump("Ask cinnamon…")
send("/goal tidy up\r")
lines = pump("Goal done in 2 turns.")
nudged = [json.dumps(b["messages"][-1]) for b, _ in mock.requests]
check("a task list left still is nudged on the next tool result",
      len(nudged) == 5 and ["the task list still shows" in m for m in nudged] == [False, False, False, True, False]
      and "Write it" in nudged[3], nudged)
shown = screen.scrollback + lines
check("the nudge stays out of the terminal", not any("still shows" in x for x in shown), shown)
check("only a finished goal closes the list",
      sum("Tasks 0/2" in x or "Tasks 1/2" in x for x in shown) == 1 and any("✓ 2 tasks" in x for x in shown), shown)
send("/exit\r")
check("the nudge session exits cleanly", proc.wait(timeout=5) == 0)

# /goal: turns follow each other until a verdict, and what the user types
# goes ahead of the next one.
goal_gate = threading.Event()


def goal_held(handler):
    goal_gate.wait(15)
    handler.sse(reply("Still going."))


mock.reset([
    execute("g1", "echo step"), reply("Part one."),
    reply("Checked.\n\nGOAL: DONE"),
    reply("Which port?\nGOAL: BLOCKED"), reply("Port set."), reply("GOAL: DONE"),
    goal_held, slow_stream, reply("Aside answered."),
    (403, "forbidden"), reply("Idle one."), reply("Idle two."),
    reply("Clean."),
])
master, slave = pty.openpty()
fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 30, 100, 0, 0))
proc = spawn_tty(slave)
os.close(slave)
buf = b""


def goal_prompt(i):
    return mock.requests[i][0]["messages"][-1]["content"]


read_until("Ask cinnamon…")
send("/goal\r")
read_until("No goal.")
check("/goal alone costs no request", not mock.requests, mock.requests)
send("\x1b[200~/goal fix the parser\nand test it\x1b[201~\r")
read_until("Goal done in 2 turns.")
check("a goal continues until the model says it's done",
      len(mock.requests) == 3
      and all("fix the parser\nand test it" in goal_prompt(i) for i in (0, 2))
      and "Goal mode is on" in goal_prompt(0) and "isn't marked finished" in goal_prompt(2),
      mock.requests)
send("/goal serve it\r")
read_until("Goal blocked. Your next prompt")
send("8080\r")
read_until("Goal done in 2 turns.")
check("answering a blocked goal continues it",
      len(mock.requests) == 6 and goal_prompt(4) == "8080" and "serve it" in goal_prompt(5),
      [m["content"] for m in mock.requests[-1][0]["messages"]])
send("/goal long haul\r")
wait_requests(7)
send("/goal pause\r")
read_until("Queued")
goal_gate.set()
read_until("Goal paused. /goal resume continues it.")
collect(.3)
check("/goal pause typed during a turn stops the next one", len(mock.requests) == 7, len(mock.requests))
send("/goal resume\r")
read_until("partial-")
send(b"\x03")
read_until("Goal paused. /goal resume continues it.")
send("an aside\r")
read_until("Aside answered.")
collect(.3)
check("Ctrl-C pauses a goal, and an aside leaves it paused",
      len(mock.requests) == 9 and goal_prompt(8) == "an aside", len(mock.requests))
send(".\r")
read_until("Goal paused. /goal resume continues it.")
collect(.3)
check("a provider error pauses a goal", len(mock.requests) == 10, len(mock.requests))
send("/goal resume\r")
read_until("no tool calls for two turns")
collect(.3)
check("a goal that only talks pauses", len(mock.requests) == 12, len(mock.requests))
send("/new\r")
send("plain\r")
read_until("Clean.")
collect(.3)
send("/quit\r")
check("/new drops the goal",
      proc.wait(timeout=5) == 0 and len(mock.requests) == 13
      and [m["content"] for m in mock.requests[12][0]["messages"][1:]] == ["plain"], mock.requests[-1])

# /autoresearch: the same loop with its own instructions.
mock.reset([
    execute("r1", "echo baseline"), reply("Baseline logged."),
    execute("r2", "echo faster"), reply("Target met.\n\nGOAL: DONE"),
    slow_stream,
])
master, slave = pty.openpty()
fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 30, 100, 0, 0))
proc = spawn_tty(slave)
os.close(slave)
buf = b""
read_until("Ask cinnamon…")
send("/autoresearch\r")
read_until("No autoresearch.")
check("/autoresearch alone costs no request", not mock.requests, mock.requests)
send("\x1b[200~/autoresearch halve parse time\nkeep tests green\x1b[201~\r")
read_until("Autoresearch done in 2 turns.")
check("autoresearch runs experiments until its target is met",
      len(mock.requests) == 4
      and all("halve parse time\nkeep tests green" in goal_prompt(i) and "autoresearch.md" in goal_prompt(i) for i in (0, 2))
      and "Autoresearch mode is on" in goal_prompt(0) and "run the next experiment" in goal_prompt(2),
      mock.requests)
send("/autoresearch shrink the binary\r")
read_until("partial-")
send(b"\x03")
read_until("Autoresearch paused. /autoresearch resume continues it.")
send("/autoresearch clear\r")
read_until("Autoresearch cleared.")
collect(.3)
send("/quit\r")
check("Ctrl-C pauses autoresearch and clear drops it",
      proc.wait(timeout=5) == 0 and len(mock.requests) == 5, len(mock.requests))

# --- Plugin commands ----------------------------------------------------------
plugin = tmp / "config" / "plugins" / "shout"
plugin.mkdir(parents=True)
(plugin / "plugin.json").write_text(json.dumps({
    "commands": [{"name": "louder", "description": "Say it louder", "prompt": "Louder: $ARGUMENTS!"}]}))
(plugin.parent / "broken").mkdir()
mock.reset([reply("Heard you.")])
master, slave = pty.openpty()
fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 100, 0, 0))
proc = spawn_tty(slave)
os.close(slave)
buf = b""
read_until("plugin broken skipped")
read_until("Ask cinnamon…")
for spelling in ("./extensions", "/extensions"):
    send(spelling + "\r")
    read_until("Extensions")
    read_until("Say it louder")
    read_until("plugin broken skipped")
    read_until("Use /reload")
    check(f"{spelling} lists loaded and skipped plugins locally", not mock.requests, mock.requests)
send("/help\r")
read_until("From plugins")
read_until("Say it louder")
send("/louder good morning\r")
read_until("Heard you.")
check("a plugin command sends its prompt",
      len(mock.requests) == 1 and mock.requests[0][0]["messages"][-1]["content"] == "Louder: good morning!",
      mock.requests)
collect(.3)
send("/quit\r")
check("a session with plugins exits cleanly", proc.wait(timeout=5) == 0)

# --- Messages between agents --------------------------------------------------
def inbox_cli(*args, stdin=""):
    return subprocess.run([SAIREN, "inbox", *args], cwd=tmp, env=env, input=stdin,
                          capture_output=True, text=True, timeout=10)


def headless(prompt):
    return subprocess.run([*base, "-p", prompt], cwd=tmp, env=env, capture_output=True, text=True, timeout=15)


# A busy agent gets a message with its next request, and wait stops for one.
mock.reset([
    execute("i1", "m.inbox name 'Parser rewrite' 'Splitting the lexer'\nm.inbox list\n"
                  "(sleep .3; env -u SAIREN_AGENT_ID \"$__sairen_exe\" inbox send parser-rewrite 'from a shell') >/dev/null &\n"
                  "m.inbox wait 5"),
    reply("Got it."),
])
r = headless("please rewrite the old parser")
last = mock.requests[-1][0]["messages"]
check("an agent names itself and a message follows its tool result",
      r.returncode == 0 and len(mock.requests) == 2
      and "m.inbox name NAME" in mock.requests[0][0]["messages"][0]["content"]
      and "parser-rewrite (you) · working " in last[3]["content"] and f"{tmp.name} — " in last[3]["content"] and "Splitting the lexer" in last[3]["content"]
      and "a message arrived" in last[3]["content"]
      and last[4]["role"] == "user" and last[4]["content"].endswith("from a shell"), (r.stderr, last))
check("an agent that exits leaves the list", "no agents are running" in inbox_cli().stdout)

mock.reset([reply("Ready.")])
master, slave = pty.openpty()
fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 30, 100, 0, 0))
proc = spawn_tty(slave)
os.close(slave)
buf = b""
read_until("Ask cinnamon…")
send("please fix the auth refresh\r")
read_until("Ready.")
collect(.3)
listed = inbox_cli("list").stdout
check("the first prompt names a session", f"{tmp.name} — " in listed and "your folder" in listed and "fix-auth-refresh · idle " in listed, listed)
send("half a draft")
collect(.3)
mock.reset([
    execute("i2", "m.inbox name lexer-split\nm.inbox send fix-auth-refresh $'Token.kind is now Token.tag\\n\\nThe parser moved with it.'"),
    reply("Mail handled."), reply("Mail handled."),
])
r = headless("tell the other agent")
shown = read_until("📬") + read_until("LEXER_SPLIT > Token.kind is now Token.tag …")
shown += read_until("Mail handled.")
wait_requests(3)
got = [b["messages"][-1]["content"] for b, _ in mock.requests if "another cinnamon agent" in b["messages"][-1]["content"]]
check("a message starts a turn in an idle session",
      r.returncode == 0 and len(got) == 1 and "lexer-split (id " in got[0]
      and got[0].endswith("Token.kind is now Token.tag\n\nThe parser moved with it.")
      and b"The parser moved with it." not in shown,
      (r.stderr, mock.requests))
collect(.3)
mock.reset([reply("Draft kept.")])
send(" finished\r")
read_until("Draft kept.")
check("a message leaves the draft alone",
      mock.requests[0][0]["messages"][-1]["content"] == "half a draft finished", mock.requests)
collect(.3)
mock.reset([reply(f"Round {i}.") for i in range(1, 11)] + [reply("User back.")])
for i in range(1, 11):
    inbox_cli("send", "fix-auth-refresh", stdin=f"ping {i}\n")
    read_until(f"Round {i}.")
read_until("New messages wait until your next prompt")
inbox_cli("send", "fix-auth-refresh", "ping 11")
collect(.5)
stopped = len(mock.requests)
send("carry on\r")
read_until("User back.")
collect(.5)
last = mock.requests[-1][0]["messages"]
# The held-back message rides that prompt. It doesn't get a turn of its own.
check("messages can't keep a session running without the user",
      stopped == 10 and len(mock.requests) == 11 and last[-2]["content"] == "carry on"
      and last[-1]["content"].endswith("ping 11"), (stopped, len(mock.requests), last[-2:]))
collect(.3)
send("/quit\r")
check("a session with an inbox exits cleanly",
      proc.wait(timeout=5) == 0 and "no agents are running" in inbox_cli().stdout)
r = inbox_cli("send", "nobody", "hi")
check("a message to nobody fails", r.returncode == 1 and "no running agent" in r.stderr, r.stderr)

# Muse Code runs its own tools, so it reaches the inbox from its shell, and
# mail that lands during its turn is the next thing it reads.
before = len(muse_calls())
r = muse_run("-p", "inbox-self-test")
calls = muse_calls()[before:]
check("a headless muse-code agent names itself and reads its mail",
      r.returncode == 0 and len(calls) == 2
      and '"$SAIREN_EXE" inbox name' in calls[0][2] and "never poll" in calls[0][2]
      and calls[0][4].isdigit() and calls[0][5].endswith("/exe")
      and calls[1][2].endswith("shell mail while busy") and calls[0][0] == calls[1][0],
      (r.returncode, r.stderr, calls))
check("the muse agent that exits leaves the list", "no agents are running" in inbox_cli().stdout)

mock.reset([reply("Ready again.")])
master, slave = pty.openpty()
fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 30, 100, 0, 0))
proc = spawn_tty(slave)
os.close(slave)
buf = b""
read_until("Ask cinnamon…")
send("please fix the auth refresh\r")
read_until("Ready again.")
collect(.3)
mock.reset([reply("Muse mail handled.")])
r = muse_run("-p", "inbox-send-test")
read_until("📬")
read_until("MUSE_LEXER_SPLIT > Token.tag from Muse")
read_until("Muse mail handled.")
got = mock.requests[-1][0]["messages"][-1]["content"]
check("a muse-code agent's message carries its name and a way back",
      r.returncode == 0 and "another cinnamon agent, muse-lexer-split (id " in got
      and "use m.inbox send " in got and got.endswith("Token.tag from Muse"), (r.stderr, got))
collect(.3)
send("/quit\r")
check("both sessions leave nothing behind",
      proc.wait(timeout=5) == 0 and "no agents are running" in inbox_cli().stdout)

# --- footer logo -----------------------------------------------------------
# A terminal with graphics placeholders gets the provider's logo and a
# readable model name; the exact ID stays in /model, and a plain terminal
# never sees an image transmission at all.
footer_config = tmp / "footer-config"
footer_config.mkdir()
(footer_config / "auth.json").write_text(json.dumps({"default": "anthropic", "providers": {
    "anthropic": {"type": "api_key", "key": "fake", "base_url": mock.url}}}))
for term, drawn in (("xterm-ghostty", True), ("xterm-256color", False)):
    master, slave = pty.openpty()
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 100, 0, 0))
    graphics_env = {**env, "TERM": term, "SAIREN_CONFIG_DIR": str(footer_config)}
    folder_trust("add", graphics_env)
    graphics_env.pop("TMUX", None)
    proc = spawn_tty(slave, [SAIREN, "--provider", "anthropic", "--model", "claude-opus-5-6"],
                     environ=graphics_env)
    os.close(slave)
    buf = b""
    startup = read_until("Ask cinnamon…") + collect(.2)
    if drawn:
        check("ghostty footer draws the logo beside a readable name",
              b"\x1b_Ga=T,U=1,q=2,f=32,s=64,v=64,c=2,r=1,i=" in startup
              # Two cells for the logo and two for the thinking level's body.
              and b"s=36,v=36,c=2,r=1,i=" in startup
              and startup.decode("utf-8", "replace").count(chr(0x10eeee)) == 4
              and b"Claude Opus 5.6" in startup
              and b"anthropic/claude-opus-5-6" not in startup, startup[-800:])
        # Clearing deletes the terminal's images, so the logo goes out again.
        send(b"\x0c")
        cleared = collect(.5)
        send("/model\r")
        shown = read_until("session anthropic/claude-opus-5-6")
        send(b"\x1b")                          # cancels the catalog and closes the picker
        collect(.2)
        check("a clear resends the logo and /model keeps the exact ID",
              b"\x1b_Ga=T,U=1" in cleared and b"Claude Opus 5.6" in cleared
              and b"anthropic/claude-opus-5-6" in shown, cleared[-800:])
    else:
        check("a plain terminal keeps the exact footer",
              b"\x1b_G" not in startup and b"anthropic/claude-opus-5-6" in startup,
              startup[-800:])
    send("/quit\r")
    check(f"footer session exits cleanly on {term}", proc.wait(timeout=5) == 0)

mock.server.shutdown()
print(f"\n{passed} checks passed")
