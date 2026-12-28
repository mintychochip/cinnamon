#!/usr/bin/env python3
"""End-to-end checks against a mock OpenAI-compatible provider.

Usage: python3 tests/e2e.py [path-to-mcode]
"""
import fcntl
import json
import os
import pty
import select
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

MCODE = str(Path(sys.argv[1] if len(sys.argv) > 1 else "zig-out/bin/mcode").resolve())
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
    (status, body) tuple, or a callable(handler) for slow streams."""

    def __init__(self):
        self.steps, self.requests, self.gets, self.connections = [], [], [], 0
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
                body = json.dumps({"data": [{"id": "mock-1"}, {"id": "mock-2"}]}).encode()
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

            def error(self, status, message):
                body = json.dumps({"error": {"message": message}}).encode()
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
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
tmp = Path(tempfile.mkdtemp(prefix="mcode-e2e-"))
env = {k: v for k, v in os.environ.items()
       if "API_KEY" not in k and not k.startswith("MCODE_") and k != "HF_TOKEN"}
env["GROQ_API_KEY"] = "must-not-leak"
env["TERM"] = "xterm-256color"
env["MCODE_CONFIG_DIR"] = str(tmp / "config")
env["XDG_STATE_HOME"] = str(tmp / "state")  # traces are on by default
base = [MCODE, "--base-url", mock.url, "--model", "mock-1"]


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
    [text("Looking. ")] + execute("c1", """m.parallel <<'JOBS'
m.edit f.txt beta gamma
---
m.edit g.txt one two
---
printf 'status ok\\n'
JOBS
m.read f.txt
"""),
    reply("Done."),
])
r = run("-p", "change beta to gamma and one to two")
check("tool loop exit", r.returncode == 0, r.stderr)
check("one turn edited both files",
      (tmp / "f.txt").read_text() == "alpha\ngamma\n"
      and (tmp / "g.txt").read_text() == "two\n" and len(mock.requests) == 2,
      mock.requests)
check("answer on stdout, tools on stderr",
      r.stdout == "Looking. \nDone.\n" and "[execute]" in r.stderr, repr((r.stdout, r.stderr)))
body = mock.requests[1][0]
messages = body["messages"]
check("the model only sees execute and search",
      [t["function"]["name"] for t in body["tools"]] == ["execute", "search"]
      and "m.edit PATH OLD NEW" in messages[0]["content"]
      and '"required":["path","old","new"]' not in messages[0]["content"], body)
check("history pairs tool results",
      [m["role"] for m in messages] == ["system", "user", "assistant", "tool"]
      and messages[3]["content"].endswith("status ok\nalpha\ngamma\n"), messages)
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
      and r.stderr.index("│ driver ├") < r.stderr.index("[execute]")
      and r.stderr.count("answer") == 2
      and mock.requests[1][0]["messages"][-1]["content"].endswith("checked\n"),
      repr((r.stdout, r.stderr, mock.requests)))
check("execute schema offers mmd",
      "mmd" in mock.requests[0][0]["tools"][0]["function"]["parameters"]["properties"]
      and "execute's optional mmd" in mock.requests[0][0]["messages"][0]["content"],
      mock.requests[0][0])

# --- search, then a guide stop ----------------------------------------------
# A vague query finds the edit function and its schema. The failing check
# then stops the script for a decision, so nothing after it runs until the
# model has seen the evidence and chosen the fix.
(tmp / "h.txt").write_text("teh cat\n")
mock.reset([
    tool_call("c1", "search", json.dumps({"query": "fix a typo in a sentence"})),
    execute("c2", "out=$(echo 'check failed: teh is not a word'; exit 1) "
                  "|| m.guide 'check failed' <<<\"$out\"\ntouch downstream-ran\n"),
    execute("c3", "m.edit h.txt teh the"),
    reply("Fixed."),
])
r = run("-p", "fix the typo")
check("search found the edit function and its schema",
      "m.edit PATH OLD NEW" in mock.requests[1][0]["messages"][3]["content"]
      and '"required":["path","old","new"]' in mock.requests[1][0]["messages"][3]["content"],
      mock.requests[1][0]["messages"])
check("guide stopped the script and the next turn fixed the file",
      r.returncode == 0
      and mock.requests[2][0]["messages"][5]["content"]
      == "[guide: check failed]\ncheck failed: teh is not a word\n"
      and not (tmp / "downstream-ran").exists()
      and (tmp / "h.txt").read_text() == "the cat\n",
      (r.returncode, r.stderr, mock.requests))

# --- subagents ----------------------------------------------------------------
# Subagents are this binary again, with a fresh context that still carries
# AGENTS.md. A parallel block runs them together and returns final answers.
(tmp / "AGENTS.md").write_text("Always frob the widget.")

# --- constrained examiner mode (--no-tools / --system-file / --json-object) ---
sys_path = tmp / "system.txt"
sys_path.write_text("Constrained policy prompt only.")
r_ver = run("--version")
check("--version prints mcode version and exits 0",
      r_ver.returncode == 0 and r_ver.stdout.startswith("mcode "),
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
           environ={**env, "MCODE_TRACE": "0"})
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
r_sv = run("--serve", "--json-object", stdin=serve_input, environ={**env, "MCODE_TRACE": "0"})
sv_events = [json.loads(line) for line in r_sv.stdout.splitlines() if line.strip()]
sv_done_count = sum(1 for e in sv_events if e.get("type") == "done")
check("--serve handles multiple turns in one process without tools or AGENTS.md",
      r_sv.returncode == 0
      and len(mock.requests) == 2
      and sv_done_count == 2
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
              and [t["function"]["name"] for t in c["tools"]] == ["execute", "search"]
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
    execute("c3", "m.edit s.txt old new\nm.agent 'too deep'\n"),
    reply("grandchild answer"),
    reply("child answer"),
    reply("Done."),
])
r = run("-p", "delegate")
check("nested subagents work to depth two and return answers only",
      r.returncode == 0 and len(mock.requests) == 6
      and "You are a subagent at depth 2 of 2" in mock.requests[2][0]["messages"][0]["content"]
      and "edited s.txt" in mock.requests[3][0]["messages"][3]["content"]
      and "subagents stop at depth 2" in mock.requests[3][0]["messages"][3]["content"]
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

# --- AGENTS.md, piped stdin, malformed arguments ---------------------------
(tmp / "AGENTS.md").write_text("Always frob the widget.")
mock.reset([tool_call("c1", "execute", "{not json"), reply("Recovered.")])
r = run("-p", "summarize", stdin="piped context\n")
check("malformed arguments go back to the model",
      r.returncode == 0 and "invalid arguments" in mock.requests[1][0]["messages"][3]["content"],
      r.stderr)
first = mock.requests[0][0]["messages"]
check("AGENTS.md sits beside the system prompt, piped stdin included",
      "Work through execute" in first[0]["content"]
      and "Project instructions (AGENTS.md):\nAlways frob" in first[0]["content"]
      and first[1]["content"] == "summarize\n\npiped context\n", first)
check("malformed arguments not echoed back",
      mock.requests[1][0]["messages"][2]["tool_calls"][0]["function"]["arguments"] == "{}")
(tmp / "AGENTS.md").unlink()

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
traced = {**env, "XDG_STATE_HOME": str(trace_state)}  # no flag: the v1 default
failing = "printf 'héllo \"quoted\" \\\\ \\377\\nsecond\\n'; exit 7"
mock.reset([
    [chunk({"reasoning": "trace-reasoning-secret"})] + execute("c1", failing),
    execute("c2", "m.agent 'child task'"),
    execute("c3", "printf 'nested\\n'"),
    reply("child answer"),
    reply("Done."),
])
r = run("--json", "trace-prompt-secret", environ=traced)
trace_dir = trace_state / "mcode/traces"
files = sorted(trace_dir.glob("*.jsonl"))
records = [json.loads(line) for f in files for line in f.read_text().splitlines()]
roots = sorted((x for x in records if x["depth"] == 0),
               key=lambda x: int(x["id"].rsplit(":", 1)[1]))
child = next(x for x in records if x["depth"] == 1)
schema = {"version", "started_ms", "elapsed_ms", "depth", "id", "run_id",
          "provider", "model", "call_id", "name", "arguments", "ok", "output"}
check("default traces keep the exact schema and provider result in private files",
      "MCODE_TRACE" not in traced and r.returncode == 0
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

untraced = tmp / "trace-off"
mock.reset([execute("c1", "printf 'ran\\n'"), reply("Done.")])
r = run("-p", "go", environ={**traced, "MCODE_TRACE": "0",
                             "XDG_STATE_HOME": str(untraced)})
check("MCODE_TRACE=0 creates no state and doesn't ask for usage",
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
usage_state = tmp / "usage-state"
usage_config = tmp / "usage-broken-config"
usage_config.mkdir()
(usage_config / "auth.json").write_text("not json")
usage_env = {**env, "XDG_STATE_HOME": str(usage_state),
             "MCODE_CONFIG_DIR": str(usage_config)}

def usage_cli(*args, stdin=None):
    return subprocess.run([MCODE, "usage", *args], cwd=tmp, env=usage_env,
                          input=stdin, capture_output=True, text=True, timeout=10)

mock.reset([])
r = usage_cli(stdin="this isn't a prompt")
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
                                               "MCODE_CONFIG_DIR": env["MCODE_CONFIG_DIR"]})
check("chat usage is requested on every logical request",
      r.returncode == 0 and len(mock.requests) == 3
      and all(q[0]["stream_options"] == {"include_usage": True}
              for q in mock.requests),
      (r.returncode, r.stderr, mock.requests))

live_env = {**usage_env, "MCODE_CONFIG_DIR": env["MCODE_CONFIG_DIR"]}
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

# Failed and unfinished responses may have cost something, but mcode has no
# completed provider record for either and mustn't invent one.
mock.reset([(401, "bad key"), [text("never finished")],
            [{"error": {"message": "mid-stream boom"}}]])
failures = [run("-p", "go", environ=live_env) for _ in range(3)]

usage_dir = usage_state / "mcode/usage"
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

first_report = usage_cli()
check("usage text marks lower bounds and repeated reads don't grow it",
      first_report.returncode == 0
      and first_report.stdout == usage_cli().stdout
      and "1,505+" in first_report.stdout
      and "custom/mock-1" in first_report.stdout
      and "1 of 8 requests reported no token counts" in first_report.stdout
      and "Skipped 2 incomplete or malformed" in first_report.stdout
      and "not a provider's remaining quota" in first_report.stdout,
      first_report.stdout)
bad = usage_cli("extra")
bad_flag = usage_cli("--bogus")
help_run = subprocess.run([MCODE, "--help"], cwd=tmp, env=live_env,
                          capture_output=True, text=True, timeout=10)
check("usage rejects arguments before work and appears in help",
      bad.returncode == bad_flag.returncode == 2
      and "unexpected argument extra" in bad.stderr
      and "unexpected argument --bogus" in bad_flag.stderr
      and "mcode usage [--json]" in help_run.stdout and not mock.requests,
      (bad, bad_flag, help_run.stdout))

# A strict endpoint needn't name the optional field it rejected. The same
# logical request succeeds without it, later tool turns and the child
# process don't probe again, and counts the endpoint volunteers still count.
strict_state = tmp / "usage-strict-state"
strict_env = {**live_env, "XDG_STATE_HOME": str(strict_state)}
mock.reset([
    (400, "invalid request"),
    execute("c1", "m.agent 'child task'") + [chat_usage(20, 5, 25)],
    reply("child answer") + [chat_usage(10, 2, 12)],
    reply("Strict done."),
])
r = run("-p", "go", environ=strict_env)
strict_usage = subprocess.run(
    [MCODE, "usage", "--json"], cwd=tmp, env=strict_env,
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

# --- harness arms -----------------------------------------------------------
# A keeps the sparse error. B reaches a child and its tool worker through
# the inherited environment, and the stats side channel counts both agents.
(tmp / "timeout.txt").write_text(
    "fn initialize() {\n    timeout = 30;\n}\nfn reconnect() {\n    timeout = 30;\n}\n")
ambiguous = "m.edit timeout.txt 'timeout = 30;' 'timeout = 5;'"
mock.reset([execute("c1", ambiguous), reply("Seen.")])
r = run("-p", "change reconnect", environ={**env, "MCODE_HARNESS": "a",
                                             "MCODE_STATS_DIR": str(tmp / "stats-a")})
stats_a = [json.loads(f.read_text()) for f in (tmp / "stats-a").glob("*.json")]
check("arm A keeps the current prompt and sparse edit error",
      r.returncode == 0
      and "next decision" not in mock.requests[0][0]["messages"][0]["content"]
      and "initialize" not in mock.requests[1][0]["messages"][3]["content"]
      and stats_a == [{"depth": 0, "model_requests": 2, "tool_calls": 1,
                       "execute_calls": 1, "search_calls": 0, "tool_failures": 1}],
      (r.returncode, r.stderr, mock.requests, stats_a))

mock.reset([execute("c1", "m.agent 'child task'"),
            execute("c2", ambiguous), reply("child seen"), reply("Done.")])
r = run("-p", "change reconnect", environ={**env, "MCODE_HARNESS": "b",
                                             "MCODE_STATS_DIR": str(tmp / "stats-b")})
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
r = run("-p", "inspect the marker", environ={**env, "MCODE_HARNESS": "explore"})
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
=== mcode new ===
B
G
EDIT
"""), reply("Done.")])
r = run("-p", "replace the block", environ={**env, "MCODE_HARNESS": "edit"})
check("edit accepts one heredoc for an exact multiline replacement",
      r.returncode == 0 and (tmp / "replace.txt").read_text() == "alpha\nB\nG\n"
      and "m.replace PATH" in mock.requests[0][0]["messages"][0]["content"]
      and "m.check" not in mock.requests[0][0]["messages"][0]["content"],
      (r.returncode, r.stderr, mock.requests))

(tmp / "tests").mkdir(exist_ok=True)
(tmp / "tests/test_variant.py").write_text(
    "import unittest\nclass T(unittest.TestCase):\n    def test_ok(self): self.assertTrue(True)\n")
mock.reset([execute("c1", "cd tests && m.check"), reply("Checked.")])
r = run("-p", "check it", environ={**env, "MCODE_HARNESS": "verify"})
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
r = run("-p", "check it", environ={**env, "MCODE_HARNESS": "verify"})
check("verify returns a failing suite to the model",
      r.returncode == 0 and "FAILED" in mock.requests[1][0]["messages"][3]["content"],
      (r.returncode, r.stderr, mock.requests))

mock.reset([execute("c1", "if type m.check >/dev/null 2>&1 || type m.replace >/dev/null 2>&1; then exit 9; fi\nprintf isolated"), reply("A.")])
r = run("-p", "go", environ={**env, "MCODE_HARNESS": "a"})
check("arm A exposes neither candidate helper",
      r.returncode == 0 and "isolated" in mock.requests[1][0]["messages"][3]["content"],
      (r.returncode, r.stderr, mock.requests))

mock.reset([])
r = run("-p", "go", environ={**env, "MCODE_HARNESS": "c"})
check("an unknown harness arm is a usage error before any request",
      r.returncode == 2 and "MCODE_HARNESS must be a, b, explore, edit, or verify" in r.stderr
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
    return subprocess.Popen(argv, cwd=tmp, env=env if environ is None else environ,
                            stdin=fd, stdout=fd, stderr=fd, preexec_fn=claim)


proc = spawn_tty(slave)
os.close(slave)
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


startup = read_until("double Ctrl-C exits")
check("interactive startup clears before the banner",
      startup.index(b"\x1b[H\x1b[2J") < startup.index("◆ mcode".encode())
      and b"\x1b[3J" not in startup, startup)
send("asd")
read_until("asd")
send(b"\x03")
cleared = read_until("Ask mcode…")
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
send(b"\x03")                        # Ctrl-C during bash
read_until("interrupted")
check("script cancel is prompt", time.time() - start < 3, time.time() - start)
send("still alive?\r")
read_until("Tool cancel recovered.")
history = mock.requests[5][0]["messages"]
check("cancelled tool still gets a result",
      history[-2]["role"] == "tool" and "interrupted" in history[-2]["content"], history[-2])

send("/help\r")
seen = read_until("You can also use ./, as in ./new")
send("./model\r")
read_until("custom/mock-1")
send("/new please\r")
read_until("Usage: /new")
send("/comamnd\r")
read_until("Unknown command: /comamnd")
read_until("Type /help to list commands.")
send("./wat please\r")
read_until("Unknown command: ./wat")
check("/help, ./model, bad usage and unknown commands stay local",
      len(mock.requests) == 6
      and all(s in seen for s in (b"Start a fresh conversation", b"Clear screen",
                                  b"Show provider and model", b"Show recorded token usage",
                                  b"List commands",
                                  b"Exit mcode (also /quit)")), seen)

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
read_until("\x1b[H\x1b[2J")          # /new clears back to the banner
read_until("◆ mcode")
check("paths, pasted commands and /clear keep context",
      mock.requests[6][0]["messages"][-1]["content"] == "/tmp/file"
      and mock.requests[7][0]["messages"][-1]["content"] == "/new\nplease explain"
      and all(any(m.get("content") == "hello" for m in mock.requests[i][0]["messages"])
              for i in (6, 7, 8))
      and len(mock.requests) == 9)

send("fresh one\r")
read_until("Fresh one.")
send("/new\r")
read_until("\x1b[H\x1b[2J")          # /new clears back to the banner
read_until("◆ mcode")
send("/new\r")                       # resetting an empty conversation is fine
read_until("\x1b[H\x1b[2J")          # /new clears back to the banner
read_until("◆ mcode")
send("fresh two\r")
read_until("Fresh two.")
first, fresh = mock.requests[0][0], mock.requests[10][0]
check("./new and /new keep only the system prefix",
      mock.requests[9][0]["messages"][1:] == [{"role": "user", "content": "fresh one"}]
      and fresh["messages"] == [first["messages"][0],
                                {"role": "user", "content": "fresh two"}]
      and fresh["model"] == first["model"] and fresh["tools"] == first["tools"],
      fresh["messages"])

send("/help\r")
read_until("You can also use ./, as in ./new")
send("\x1b[A")                       # Up recalls the prompt, not the command
read_until("fresh two")
send(b"\x03")                        # clear the line
send("./quit\r")
check("./quit exits 0", proc.wait(timeout=5) == 0)

# /usage reads the same local records after each response, so the current
# session is already in the transcript report and neither form costs a turn.
usage_tty_state = tmp / "usage-tty-state"
mock.reset([reply("Counted.") + [chat_usage(
    12345, 678, 13023, cached=10000, written=200, reasoning=90)]])
master, slave = pty.openpty()
fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))
proc = spawn_tty(slave, environ={**env, "XDG_STATE_HOME": str(usage_tty_state)})
os.close(slave)
buf = b""
read_until("double Ctrl-C exits")
send("/us")
completion = read_until("Show recorded token usage")
send(b"\x03")
read_until("Ask mcode…")
send("/usage\r")
empty_usage = read_until("Local history, not remaining provider quota:")
send("go\r")
read_until("Counted.")
chart_now = int(time.time() * 1000)
chart_records = [
    {"version": 1, "timestamp_ms": chart_now - 73 * 3600000,
     "provider": "old", "model": "model",
     "tokens": {"input": 6000, "output": 500, "total": 6500}},
    {"version": 1, "timestamp_ms": chart_now - 36 * 3600000,
     "provider": "old", "model": "model", "tokens": {}},
]
(usage_tty_state / "mcode/usage").mkdir(parents=True, exist_ok=True)
(usage_tty_state / "mcode/usage/seeded.jsonl").write_text(
    "".join(json.dumps(x) + "\n" for x in chart_records))
send("./usage\r")
report = read_until("Local history, not remaining provider quota:")
send("/usage --json\r")
read_until("Usage: /usage")
send("/exit\r")
check("/usage completes, stays local and includes the current session",
      proc.wait(timeout=5) == 0 and len(mock.requests) == 1
      and b"/usage" in completion
      and b"No usage recorded yet." in empty_usage
      and "13,023 last 24h · 19,523+ last 7d · 19,523+ all time · 3 requests".encode() in report
      and b"13k" in report and "█".encode() in report and b"?" in report
      and b"-13d" in report and b"-7d" in report and b"now" in report
      and b"Each column covers 24 hours; the rightmost ends now." in report
      and b"? marks requests whose provider reported no total." in report
      and "12,345 input · 10,000 cache read · 200 cache write".encode() in report
      and "678 output · 90 reasoning".encode() in report
      and "custom/mock-1 · 1 request · 13,023 tokens".encode() in report
      and "old/model · 2 requests · 6,500+ tokens".encode() in report,
      (completion, empty_usage, report, mock.requests))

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
read_until("double Ctrl-C exits")
send("start\r")
read_until("Enter steers")
send("\x1b[200~use blue\nwith care\x1b[201~\rand keep testx\x7fs\runsent draft")
read_until("unsent draft")
wait_requests(1)
check("typing shows while the model is silent", len(mock.requests) == 1, len(mock.requests))
gate.set()
read_until("Steered answer.")
read_until("double Ctrl-C exits")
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
    execute("b1", "until [ -e agents-go ]; do sleep .02; done"),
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
read_until("double Ctrl-C exits")
send("delegate quietly\r")
seen = read_until("inspect auth")
read_until("inspect tools")
read_until("agents-go")
send("still typing")
seen += collect(.55)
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

# Double Ctrl-C at a prompt exits, keeping the slave open so its termios
# can be compared afterwards.
master2, slave2 = pty.openpty()
before = termios.tcgetattr(slave2)
proc = spawn_tty(slave2)
time.sleep(0.3)
os.write(master2, b"\x03")           # first tap arms the exit window
time.sleep(0.2)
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
     {"type": "content_block_start", "index": 1, "content_block": {"type": "tool_use", "id": "toolu_1", "name": "execute"}},
     {"type": "content_block_delta", "index": 1, "delta": {"type": "input_json_delta", "partial_json": "{\"script\": \"m.read f.t"}},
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
      and "Work through execute" in body["system"]
      and "Project instructions (AGENTS.md):\nAlways frob" in body["system"]
      and [t["name"] for t in body["tools"]] == ["execute", "search"]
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
      body["store"] is False and [t["name"] for t in body["tools"]] == ["execute", "search"]
      and "Work through execute" in body["input"][0]["content"][0]["text"]
      and "Project instructions (AGENTS.md):\nAlways frob" in body["input"][0]["content"][0]["text"]
      and ("function_call", None) in kinds and ("function_call_output", None) in kinds
      and "responses" in body["input"][-1]["output"], body)
(tmp / "AGENTS.md").unlink()

# --- credential store -----------------------------------------------------------
def bare(*args, stdin=None):
    return subprocess.run([MCODE, *args], cwd=tmp, env=env, input=stdin,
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
    "claude", "chatgpt", "copilot", "openrouter", "anthropic", "openai",
    "google", "xai", "deepseek", "mistral", "groq", "cerebras", "together",
    "fireworks", "nvidia", "huggingface", "moonshot", "zai", "baseten",
    "deepinfra", "inception", "minimax", "nebius", "novita", "ollama-cloud",
    "ovhcloud", "sambanova", "scaleway", "siliconflow", "venice", "vercel",
    "ollama", "lmstudio", "llamacpp",
]
check("providers lists exactly 34 providers with auth methods",
      provider_ids == expected_providers and len(set(provider_ids)) == 34
      and "*  groq" in r.stdout and "key saved" in r.stdout
      and "oauth/key" in r.stdout and "local/key" in r.stdout
      and "NVIDIA_API_KEY" in r.stdout and "AI_GATEWAY_API_KEY" in r.stdout,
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
key_providers = expected_providers[3:]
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
    if r.returncode != 0 or r.stdout != "mock-1\nmock-2\n":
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

# The reported bug: NVIDIA is the saved default and has a key, but no model
# was ever chosen. Bare mcode must still open and use the catalog default.
r = bare("login", "nvidia", "--base-url", mock.url, "--api-key", "-",
         stdin="fake-nvidia\n")
check("NVIDIA login needs no model",
      r.returncode == 0 and "Model: qwen/qwen4-35b-a3b" in r.stdout
      and "model" not in json.loads(auth_file.read_text())["providers"]["nvidia"],
      (r.stdout, r.stderr, auth_file.read_text()))
mock.reset([reply("NVIDIA worked.")])
master, slave = pty.openpty()
fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))
proc = spawn_tty(slave, [MCODE])
os.close(slave)
buf = b""
header = read_until("double Ctrl-C exits")
send("go\r")
read_until("NVIDIA worked.")
send(b"\x03")
time.sleep(0.2)
send(b"\x03")
# A tap that lands idle but before raw mode exits 130 from the signal
# handler; the editor's double tap returns 0. Either way it exits.
check("bare mcode opens with NVIDIA and no saved model",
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

# --- settings -----------------------------------------------------------------
# An isolated config and state directory, so saved defaults can't borrow
# the credential store above or leave traces in its state.
settings_state = tmp / "settings-state"
settings_env = {**env, "MCODE_CONFIG_DIR": str(tmp / "settings-config"),
                "XDG_STATE_HOME": str(settings_state)}
settings_file = tmp / "settings-config" / "settings.json"

def configured(*args, stdin=None, environ=None):
    return subprocess.run([MCODE, *args], cwd=tmp,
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
configured("-p", "go", environ={**settings_env, "MCODE_MODEL": "env-model"})
check("flag and environment models win once without rewriting settings",
      [body["model"] for body, _ in mock.requests] == ["flag-model", "env-model"]
      and settings_file.read_text() == before, mock.requests)
r = configured("settings", environ={
    **settings_env, "MCODE_API_KEY": "env-secret",
    "MCODE_BASE_URL": "https://user:url-secret@example.com/v1?key=query-secret"})
check("settings list never prints environment credentials",
      r.returncode == 0 and "<private or invalid URL>" in r.stdout
      and "secret" not in r.stdout + r.stderr, (r.stdout, r.stderr))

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
    configured("-p", "go", environ={**settings_env, "MCODE_PROVIDER": "nvidia"})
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
      and "secret" not in "".join(r.stdout + r.stderr for r in bad)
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
settings_gate = threading.Event()
def gated_settings(handler):
    settings_gate.wait(15)
    handler.sse(reply("Work finished."))
mock.reset([gated_settings, reply("After overlay.")])
master, slave = pty.openpty()
fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))
proc = spawn_tty(slave, [MCODE], environ=settings_env)
os.close(slave)
buf = b""
read_until("double Ctrl-C exits")
send("/set")
seen = read_until("Log in to providers and choose a model")
send(b"\x03")
read_until("Ask mcode…")
# The panel opens from the composer's own input poll while the request
# is gated. Its model catalog comes from the endpoint in a child, so
# neither the running turn nor the composer waits for the other.
send("work please\r")
read_until("Enter steers")
send("/settings\r")
panel = read_until("Esc close")
in_flight = len(mock.requests) == 1
send("\x1b[B\r")                       # model: fetch the live catalog
catalog = read_until("Type to filter") + read_until("mock-2")
catalog_in_flight = (not settings_gate.is_set() and len(mock.gets) == 1
                     and mock.gets[0][0] == "/v1/models")
send("\x1b[B\r")                       # mock-1 started selected; choose mock-2
read_until("Saved mock-2")
send(b"\x1b")
read_until("Enter steers")
settings_gate.set()
read_until("Work finished.")
# Provider login uses the same panel: L relogs Groq with a hidden key,
# keeps its gateway, then goes straight to that gateway's catalog.
send("/settings\r")
read_until("Provider login")
send("\r")
read_until("Choose a provider")
send("\x1b[B" * 10 + "l")              # Groq
read_until("Paste or type the API key")
send("new-secret\r")
login_output = read_until("Type to filter")
send("\x1b[B\r")
read_until("Saved groq/mock-2")
send(b"\x1b")
read_until("Ask mcode…")
send("which model?\r")
read_until("After overlay.")
send("/exit\r")
saved = json.loads(settings_file.read_text())
credentials = json.loads((tmp / "settings-config" / "auth.json").read_text())
check("/settings only logs in and chooses live catalog models",
      proc.wait(timeout=5) == 0 and b"/settings" in seen and in_flight
      and catalog_in_flight and b"Provider login" in panel and b"Model" in panel
      and not any(word in panel for word in (b"base-url", b"protocol", b"trace"))
      and "this session keeps running".encode() in panel
      and b"mock-1" in catalog and b"mock-2" in catalog
      and b"new-secret" not in login_output
      and [body["model"] for body, _ in mock.requests] == ["mock-1", "mock-1"]
      and saved == {"provider": "groq", "model": "mock-2", "trace": False}
      and credentials["providers"]["groq"]["key"] == "new-secret"
      and credentials["providers"]["groq"]["base_url"] == mock.url
      and len(mock.gets) == 2
      and mock.gets[1][1].get("Authorization") == "Bearer new-secret",
      (seen, panel, catalog, login_output, mock.requests, mock.gets, saved))

# A tiny terminal, so bottom anchoring is asserted on screen rows rather
# than on the arithmetic believed to imply them: line feeds scroll real
# rows into scrollback, relative moves clamp, and erases do what xterm's do.
import re, unicodedata
class Screen:
    def __init__(self, rows, cols):
        self.rows, self.cols = rows, cols
        self.grid = [[" "] * cols for _ in range(rows)]
        self.scrollback, self.r, self.c = [], 0, 0
    def resize(self, rows):
        self.grid = (self.grid + [[" "] * self.cols for _ in range(rows)])[-rows:]
        self.rows, self.r = rows, min(self.r, rows - 1)
    def lines(self):
        return ["".join(x).rstrip() for x in self.grid]
    def feed(self, data):
        s = data.decode("utf-8", "replace")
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
                elif cmd == "H": self.r = self.c = 0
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
                if self.c + w > self.cols: self.feed("\r\n")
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
lines = pump("double Ctrl-C exits")
check("the idle composer sits at the bottom under the banner",
      "◆ mcode" in lines[0] and lines[12].startswith("╭") and "Ask mcode…" in lines[13]
      and lines[14].startswith("╰") and "double Ctrl-C exits" in lines[15], lines)
send("go wide\r")
lines = pump("Waiting for model")
check("the spinner lives in the footer while the model waits",
      "Waiting for model" in lines[15] and "Enter steers" in lines[15]
      and lines[12].startswith("╭") and "› go wide" in lines[2], lines)
bottom_gate.set()
lines = pump("Running until")
check("tools keep their row and the footer names the command",
      "Running until" in lines[15] and lines[12].startswith("╭")
      and any("Running" in x and "until" in x for x in lines[3:12]), lines)
send("/")
lines = pump("Start a fresh")
check("a menu grows upward, never past the bottom",
      "Running until" in lines[15] and any(x.startswith("╭") for x in lines[:12]), lines)
send(b"\x1b")
pump(settle=.3)
send(b"\x7f")
(tmp / "go-bottom").touch()
lines = pump("tall line 29", settle=.4)
blank_run = run = 0
for x in screen.scrollback:
    run = run + 1 if not x else 0
    blank_run = max(blank_run, run)
check("a tall turn scrolls transcript, not padding, into scrollback",
      lines[12].startswith("╭") and "double Ctrl-C exits" in lines[15]
      and any("tall line 0" in x for x in screen.scrollback) and blank_run <= 2,
      (lines, screen.scrollback))
fcntl.ioctl(master, termios.TIOCSWINSZ, struct.pack("HHHH", 10, 80, 0, 0))
screen.resize(10)
proc.send_signal(signal.SIGWINCH)
lines = pump("double Ctrl-C exits")
check("a height-only resize re-anchors the composer",
      lines[6].startswith("╭") and "double Ctrl-C exits" in lines[9], lines)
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

mock.server.shutdown()
print(f"\n{passed} checks passed")
