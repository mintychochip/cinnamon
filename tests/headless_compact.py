#!/usr/bin/env python3
"""Compaction in -p, --json and subagent runs, against a mock provider."""
import json
import os
import signal
import subprocess
import sys
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

CINNAMON = str(Path(sys.argv[1] if len(sys.argv) > 1 else "zig-out/bin/cinnamon").resolve(strict=True))
TASK = 'Port the parser; keep "quotes" and the API. TASK-MARK'
TOO_LONG = {"error": {"message": "This model's maximum context length is exceeded.", "code": "context_length_exceeded"}}
# One tool result is about 40 KB, so about 10k tokens. A summary of the
# scripts' own text is the only thing that can shrink a BULKY step.
READ = "head -c 40000 /dev/zero | tr '\\0' x"
BULKY = ": " + "y" * 40000

requests, gets = [], []
window = None       # what /models lists
limit = None        # characters the provider accepts
rounds = 0          # tool calls before the final answer
stall = 0           # seconds before /models answers
in_stream = False   # refuse after a 200 instead of with a 400
refusal = TOO_LONG  # what a refusal says
quirk = None        # takes a request's body; an answer here replaces the usual one
script = READ
summary = "SUMMARY-MARK state of the work"


def is_summary(body):
    return "about to be compacted" in json.dumps((body.get("messages") or body["input"])[-1])


class Mock(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def answer(self, status, kind, data):
        try:
            self.send_response(status)
            self.send_header("Content-Type", kind)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
        except ConnectionError:
            pass  # The run ended first.

    def do_GET(self):
        gets.append(self.path)
        time.sleep(stall)
        model = {"id": "mock"} | ({"context_window": window} if window else {})
        self.answer(200, "application/json", json.dumps({"data": [model]}).encode())

    def do_POST(self):
        raw = self.rfile.read(int(self.headers["Content-Length"]))
        body = json.loads(raw)
        refused = limit is not None and len(raw) > limit
        odd = quirk(body) if quirk else None
        requests.append({"body": body, "summary": is_summary(body), "refused": refused or odd is not None, "size": len(raw)})
        if odd:
            return self.answer(*odd)
        if refused and in_stream:
            failed = {"type": "response.failed", "response": {"status": "failed", "error": {
                "code": "context_length_exceeded", "message": "Your input exceeds the context window of this model."}}}
            return self.answer(200, "text/event-stream", f"data: {json.dumps(failed)}\n\n".encode())
        if refused:
            return self.answer(400, "application/json", json.dumps(refusal).encode())
        if requests[-1]["summary"]:
            if summary is None:
                return self.answer(400, "application/json", b'{"error":{"message":"no summary today"}}')
            text, call = summary, None
        else:
            done = sum(not r["summary"] and not r["refused"] for r in requests)
            text, call = ("FINAL-ANSWER", None) if done > rounds else ("", json.dumps(
                {"script": script if isinstance(script, str) else script[done - 1]}))
            time.sleep(.15)  # A model takes longer than the lookup beside it.
        self.answer(200, "text/event-stream", "".join(f"data: {json.dumps(e)}\n\n" for e in events(self.path, text, call)).encode())


def events(path, text, call):
    ident = f"call{len(requests)}"
    if path.endswith("/chat/completions"):
        delta = {"content": text} if call is None else {"tool_calls": [
            {"index": 0, "id": ident, "type": "function", "function": {"name": "execute", "arguments": call}}]}
        return [{"choices": [{"delta": delta, "finish_reason": None}]},
                {"choices": [{"delta": {}, "finish_reason": "stop" if call is None else "tool_calls"}]}]
    if path.endswith("/messages"):
        block, delta = ({"type": "text", "text": ""}, {"type": "text_delta", "text": text}) if call is None else (
            {"type": "tool_use", "id": ident, "name": "execute", "input": {}}, {"type": "input_json_delta", "partial_json": call})
        return [{"type": "message_start", "message": {"usage": {"input_tokens": 0}}},
                {"type": "content_block_start", "index": 0, "content_block": block},
                {"type": "content_block_delta", "index": 0, "delta": delta},
                {"type": "content_block_stop", "index": 0},
                {"type": "message_delta", "delta": {"stop_reason": "end_turn" if call is None else "tool_use"}, "usage": {}},
                {"type": "message_stop"}]
    if call is None:
        return [{"type": "response.output_text.delta", "output_index": 0, "delta": text},
                {"type": "response.completed", "response": {"status": "completed"}}]
    item = {"type": "function_call", "call_id": ident, "name": "execute", "arguments": call}
    return [{"type": "response.output_item.added", "output_index": 0, "item": item | {"arguments": ""}},
            {"type": "response.function_call_arguments.delta", "output_index": 0, "delta": call},
            {"type": "response.output_item.done", "output_index": 0, "item": item},
            {"type": "response.completed", "response": {"status": "completed"}}]


def check(name, ok, detail=""):
    print(("ok    " if ok else "FAIL  ") + name, flush=True)
    if not ok:
        kinds = [(r["size"], "summary" if r["summary"] else "", "refused" if r["refused"] else "") for r in requests]
        raise SystemExit(f"{kinds}\n{gets}\n{str(detail)[-3000:]}")


def cinnamon(mode, calls, setting=None, listed=None, accepts=None, does=READ, says="SUMMARY-MARK state", task=TASK, protocol="chat"):
    global window, limit, rounds, script, summary
    window, limit, rounds, script, summary = listed, accepts, calls, does, says
    requests.clear()
    gets.clear()
    settings.write_text(json.dumps({"compaction": setting} if setting else {}))
    settings.chmod(0o600)
    r = subprocess.run([CINNAMON, "--base-url", url, "--protocol", protocol, "--model", "mock", *mode],
                       cwd=project, env=env, input=task, text=True, capture_output=True, timeout=60)
    r.last = json.dumps(requests[-1]["body"])
    r.summaries = sum(q["summary"] for q in requests)
    r.refusals = sum(q["refused"] for q in requests)
    return r


def valid(r):
    """Every call still has its result, and the task is there as written."""
    messages = requests[-1]["body"]["messages"]
    called = [c["id"] for m in messages for c in m.get("tool_calls") or []]
    return called == [m["tool_call_id"] for m in messages if m["role"] == "tool"] and any(
        m["role"] == "user" and TASK in m["content"] for m in messages)


PRINT, JSON, AGENT = ["-p"], ["--json"], ["--cinnamon-agent"]

with tempfile.TemporaryDirectory(prefix="cinnamon-headless-") as tmp, ThreadingHTTPServer(("127.0.0.1", 0), Mock) as server:
    threading.Thread(target=server.serve_forever, daemon=True).start()
    url = f"http://127.0.0.1:{server.server_port}/v1"
    project = Path(tmp) / "project"
    settings = Path(tmp) / "config/settings.json"
    for folder in (project, settings.parent, Path(tmp) / "home"):
        folder.mkdir()
    env = {k: v for k, v in os.environ.items() if not k.startswith(("CINNAMON_", "XDG_")) and "API_KEY" not in k}
    env.update(HOME=f"{tmp}/home", CINNAMON_CONFIG_DIR=str(settings.parent), XDG_STATE_HOME=f"{tmp}/state",
               XDG_RUNTIME_DIR=f"{tmp}/runtime", CINNAMON_TRACE="0", TERM="xterm-256color")

    r = cinnamon(PRINT, 1, listed=60000, does="echo hi")
    check("a short run asks for no window and sends nothing extra",
          r.returncode == 0 and r.stdout == "FINAL-ANSWER\n" and len(requests) == 2 and not gets, r)

    r = cinnamon(PRINT, 8, listed=60000)
    check("-p trims old output before the window fills, without a model request",
          r.returncode == 0 and r.stdout == "FINAL-ANSWER\n" and len(requests) == 9 and len(gets) == 1
          and "trimmed older tool output" in r.stderr and valid(r)
          and max(q["size"] for q in requests) < 4 * 60000, r)

    r = cinnamon(PRINT, 12, listed=60000, does=BULKY)
    check("-p summarizes when trimming can't help, more than once, and keeps the task",
          r.returncode == 0 and r.stdout == "FINAL-ANSWER\n" and r.summaries >= 2 and "SUMMARY-MARK" in r.last
          and "compacted from about" in r.stderr and valid(r), r)

    r = cinnamon(JSON, 7, setting="compact", listed=60000)
    lines = [json.loads(line) for line in r.stdout.splitlines()]
    check("--json reports it as a notice event", r.returncode == 0 and r.summaries == 1 and valid(r)
          and any(e["type"] == "notice" and "compacted from" in e["message"] for e in lines)
          and "".join(e["text"] for e in lines if e["type"] == "text") == "FINAL-ANSWER" and lines[-1]["type"] == "done", r)

    # The last step is the one that compacts, so its notice comes after every tool.
    for calls in (4, 5, 6):
        r = cinnamon(AGENT, calls, setting="compact", listed=60000)
        if r.summaries:
            break
    check("a subagent's answer carries no notice", r.returncode == 0 and r.summaries == 1 and valid(r)
          and r.stdout == "FINAL-ANSWER\n" and "compacted from" in r.stderr, r)

    long = TASK + "\n" + "z" * 30000 + "\nEND-MARK"
    r = cinnamon(PRINT, 7, setting="handoff", listed=60000, task=long)
    check("a long task survives word for word", r.returncode == 0 and r.summaries == 1
          and json.dumps(long)[1:-1] in r.last, r)

    r = cinnamon(PRINT, 7, setting="off", listed=60000)
    check("off neither looks up the window nor compacts",
          r.returncode == 0 and len(requests) == 8 and not gets and "trimmed" not in r.last, r)
    r = cinnamon(PRINT, 7, setting="off", accepts=200000)
    check("off leaves a refusal alone", r.returncode == 1 and r.refusals == 1 and r.summaries == 0
          and "maximum context length" in r.stderr and r.stdout == "", r)

    r = cinnamon(PRINT, 6, setting="compact", listed=60000, says=None)
    check("a failed summary leaves the run going", r.returncode == 0 and r.stdout == "FINAL-ANSWER\n"
          and r.summaries >= 1 and "couldn't compact" in r.stderr and valid(r), r)

    r = cinnamon(PRINT, 12, accepts=200000)
    check("an unlisted window: one refusal is recovered, then its size is remembered",
          r.returncode == 0 and r.stdout == "FINAL-ANSWER\n" and r.refusals == 1 and r.summaries == 0
          and len(requests) == 14 and len(gets) == 1 and "no longer fits" in r.stderr and valid(r), r)

    for protocol in ("anthropic", "responses"):
        r = cinnamon(PRINT, 7, accepts=200000, protocol=protocol)
        check(f"{protocol}: a refusal is recovered by trimming", r.returncode == 0 and r.stdout == "FINAL-ANSWER\n"
              and r.refusals == 1 and r.summaries == 0 and "TASK-MARK" in r.last, r)
    in_stream = True
    r = cinnamon(PRINT, 7, accepts=200000, protocol="responses")
    check("a refusal inside a 200 stream counts too", r.returncode == 0 and r.stdout == "FINAL-ANSWER\n" and r.refusals == 1, r)
    in_stream = False

    # Nothing here can shrink but the model's own calls, so the summary
    # request is refused too.
    r = cinnamon(JSON, 7, accepts=200000, does=BULKY)
    lines = [json.loads(line) for line in r.stdout.splitlines()]
    check("a refused summary ends the run with the first refusal, once", r.returncode == 1 and r.refusals == 2
          and lines[-1]["type"] == "error" and "maximum context length" in lines[-1]["message"]
          and lines[-1]["status"] == 400, r)

    stall = 8
    started = time.monotonic()
    r = cinnamon(PRINT, 4, listed=60000)
    check("a catalog that doesn't answer holds nothing up", r.returncode == 0 and len(gets) == 1
          and time.monotonic() - started < 6, r)
    stall = 0

    r = cinnamon(PRINT, 7, setting="compact", accepts=200000)
    check("an unlisted window with compact summarizes what trimming left",
          r.returncode == 0 and r.refusals == 1 and r.summaries == 1 and "SUMMARY-MARK" in r.last and valid(r), r)

    r = cinnamon(PRINT, 7, setting="compact", accepts=200000, says=None)
    check("a summary that fails after a refusal reports the refusal", r.returncode == 1 and r.refusals == 1
          and r.summaries == 1 and "couldn't compact: HTTP 400: no summary today" in r.stderr
          and r.stderr.rstrip().endswith("maximum context length is exceeded."), r)

    # The task mentions a context window, and the refusal echoes it.
    env["CINNAMON_TRACE"] = "1"
    quirk = lambda body: (422, "application/json", json.dumps({"detail": [{
        "loc": ["body", "stream_options"], "msg": "Extra inputs are not permitted", "input": body}]}).encode()) if "stream_options" in body else None
    r = cinnamon(PRINT, 1, does="echo hi", task=TASK + " Explain the context window.")
    check("a refused stream_options that echoes the task is still dropped", r.returncode == 0
          and r.stdout == "FINAL-ANSWER\n" and r.refusals == 1 and "no longer fits" not in r.stderr, r)
    env["CINNAMON_TRACE"] = "0"

    slow = "Too many tokens, please wait before trying again."
    tpm = "Request too large on tokens per minute (TPM); reduce the length of the messages"
    for name, protocol, answer in (
            ("a 429 in a 200 stream", "chat", (200, "text/event-stream",
             f"data: {json.dumps({'error': {'code': 429, 'message': slow}})}\n\n".encode())),
            ("a throttled response", "responses", (200, "text/event-stream", f"data: {json.dumps({'type': 'response.failed', 'response': {'error': {'code': 'rate_limit_exceeded', 'message': slow}}})}\n\n".encode())),
            ("a per-minute 413", "chat", (413, "application/json",
             json.dumps({"error": {"code": "rate_limit_exceeded", "message": tpm}}).encode()))):
        quirk = lambda body: answer if len(requests) == 5 else None
        r = cinnamon(PRINT, 7, protocol=protocol)
        check(f"{name} never compacts", r.returncode == 1 and r.refusals == 1 and len(requests) == 6
              and "trimmed" not in r.last + r.stderr and "no longer fits" not in r.stderr, r)
    quirk = None

    long = TASK + "\n" + "z" * 40000 + "\nEND-MARK"
    r = cinnamon(PRINT, 8, setting="compact", accepts=280000, task=long)
    check("after a refusal a long task is measured against the untrimmed conversation", r.returncode == 0
          and r.refusals == 1 and r.summaries == 1 and json.dumps(long)[1:-1] in r.last, r)

    # The refused size is well past the limit, so trimming only the older
    # output looks like enough and isn't.
    steps = [READ, "echo hi", "head -c 49000 /dev/zero | tr '\\0' x"]
    cinnamon(PRINT, 3, setting="off", does=steps)
    r = cinnamon(PRINT, 3, accepts=requests[2]["size"] + 2000, does=steps)
    check("the one retry trims the newest output too", r.returncode == 0 and r.refusals == 1
          and r.summaries == 0 and valid(r), r)

    r = cinnamon(PRINT, 1, setting="shake", accepts=45000)
    check("shake trims the only result after a refusal", r.returncode == 0 and r.refusals == 1
          and r.summaries == 0 and "trimmed" in r.last and valid(r), r)

    # A lower max_tokens is tried first, since that loses nothing.
    refusal = {"type": "error", "error": {"type": "invalid_request_error", "message": "input length and `max_tokens` exceed "
               "context limit: 190000 + 16384 > 200000, decrease input length or `max_tokens` and try again"}}
    r = cinnamon(PRINT, 7, accepts=200000, protocol="anthropic")
    check("Anthropic's input plus max_tokens refusal is recovered", r.returncode == 0 and r.stdout == "FINAL-ANSWER\n"
          and r.summaries == 0 and "no longer fits" in r.stderr and "TASK-MARK" in r.last, r)
    refusal = TOO_LONG

    stall = 30
    query = {"url": f"{url}/models", "model": "mock", "user_agent": "test", "headers": [], "timeout_ms": 500, "parent": os.getpid()}
    try:
        late = subprocess.run([CINNAMON, "--cinnamon-window"], input=json.dumps(query), env=env, text=True, capture_output=True, timeout=5)
    except subprocess.TimeoutExpired as e:
        late = e
    check("the window lookup gives up on its own", getattr(late, "returncode", None) == -signal.SIGALRM, late)

    window, limit, rounds, script = None, None, 2, ["echo hi", "sleep 20"]
    requests.clear()
    gets.clear()
    run = subprocess.Popen([CINNAMON, "--base-url", url, "--model", "mock", "-p"], cwd=project, env=env, text=True,
                           stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    # Big enough that the lookup starts once the first step is done.
    run.stdin.write(TASK + "z" * 70000)
    run.stdin.close()

    def lookups():
        found = []
        for entry in Path("/proc").glob("[0-9]*"):
            try:
                if (b"--cinnamon-window" in (entry / "cmdline").read_bytes()
                        and f"HOME={tmp}/home\0".encode() in (entry / "environ").read_bytes()):
                    found.append(int(entry.name))
            except OSError:
                pass
        return found

    def until(done):
        end = time.monotonic() + 5
        while not done() and time.monotonic() < end:
            time.sleep(.05)
        return done()

    began = until(lambda: gets and lookups())
    run.kill()
    run.wait()
    ended = until(lambda: not lookups())
    for pid in lookups():
        os.kill(pid, signal.SIGKILL)
    check("a killed run takes its window lookup with it", began and ended, (began, ended))
    stall = 0

    r = cinnamon(PRINT, 3, accepts=1000)
    check("a prompt that never fit isn't retried", r.returncode == 1 and len(requests) == 1, r)
