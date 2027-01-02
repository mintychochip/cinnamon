#!/usr/bin/env python3
"""Drives `srn acp` as a client would, against a mock provider.

Usage: python3 tests/acp.py [path-to-sairen]
"""
import base64
import json
import os
import queue
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

SAIREN = str(Path(sys.argv[1] if len(sys.argv) > 1 else "zig-out/bin/cin").resolve())
passed = 0


def check(name, ok, detail=""):
    global passed
    if not ok:
        raise AssertionError(f"{name}: {detail}")
    passed += 1
    print(f"ok {name}")


def text(s):
    return {"choices": [{"delta": {"content": s}, "finish_reason": None}]}


def finish(reason="stop"):
    return {"choices": [{"delta": {}, "finish_reason": reason}]}


def tool_call(ident, name, arguments, index=0):
    call = {"index": index, "id": ident, "type": "function",
            "function": {"name": name, "arguments": json.dumps(arguments)}}
    return call


def calls(*items):
    return [{"choices": [{"delta": {"tool_calls": list(items)}, "finish_reason": None}]}, finish("tool_calls")]


def execute(ident, script):
    return calls(tool_call(ident, "execute", {"script": script}))


steps, requests = [], []


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def do_GET(self):
        body = json.dumps({"data": [{"id": "mock-1", "context_window": 200000}, {"id": "mock-2"}]}).encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        requests.append(json.loads(self.rfile.read(int(self.headers["Content-Length"]))))
        step = steps.pop(0) if steps else (500, "unexpected request")
        if isinstance(step, tuple):
            body = json.dumps({"error": {"message": step[1]}}).encode()
            self.send_response(step[0])
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Connection", "close")
        self.end_headers()
        try:
            for event in step:
                if event == "hang":
                    time.sleep(20)
                    return
                self.wfile.write(f"data: {json.dumps(event)}\n\n".encode())
                self.wfile.flush()
            self.wfile.write(b"data: [DONE]\n\n")
        except OSError:
            pass
        self.close_connection = True


server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
server.daemon_threads = True
server.handle_error = lambda *args: None
threading.Thread(target=server.serve_forever, daemon=True).start()

tmp = Path(tempfile.mkdtemp(prefix="sairen-acp-")).resolve()
(tmp / "a").mkdir()
(tmp / "b").mkdir()
(tmp / "b" / "marker.txt").write_text("here")
for args in (["init", "-q"], ["add", "."], ["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "x"]):
    subprocess.run(["git", *args], cwd=tmp / "b", check=True)
plugin = tmp / "config" / "plugins" / "greet"
plugin.mkdir(parents=True)
(plugin / "plugin.json").write_text(json.dumps({"description": "d", "commands": [{"name": "greet", "description": "Say hello", "prompt": "Greet $ARGUMENTS warmly"}]}))
env = {k: v for k, v in os.environ.items() if not k.startswith("SAIREN_") and not k.endswith("_API_KEY")}
env.update(HOME=str(tmp), SAIREN_CONFIG_DIR=str(tmp / "config"), XDG_STATE_HOME=str(tmp / "state"),
           XDG_RUNTIME_DIR=str(tmp / "runtime"), SAIREN_RETRIES="0", SAIREN_DECIDER="off")
url = f"http://127.0.0.1:{server.server_port}/v1"


class Client:
    def __init__(self):
        self.p = subprocess.Popen([SAIREN, "acp", "--base-url", url, "--model", "mock-1"], cwd=tmp / "a", env=env,
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.lines, self.next, self.updates = queue.Queue(), 0, []
        self.asked, self.answer, self.think = [], None, 0
        threading.Thread(target=self.read, daemon=True).start()

    def read(self):
        for line in self.p.stdout:
            self.lines.put(json.loads(line))
        self.lines.put(None)

    def send(self, **message):
        self.p.stdin.write((json.dumps({"jsonrpc": "2.0", **message}) + "\n").encode())
        self.p.stdin.flush()

    def start(self, method, **params):
        self.next += 1
        self.send(id=self.next, method=method, params=params)
        return self.next

    def finish(self, ident, timeout=20):
        while True:
            m = self.lines.get(timeout=timeout)
            assert m is not None, self.p.stderr.read().decode()
            if m.get("method") == "session/update":
                self.updates.append(m["params"])
            elif m.get("method") == "session/request_permission":
                self.asked.append(m)
                time.sleep(self.think)
                pick = next((o["optionId"] for o in m["params"]["options"] if o["name"] == self.answer), None)
                self.send(id=m["id"], result={"outcome": {"outcome": "selected", "optionId": pick} if pick else {"outcome": "cancelled"}})
            elif m.get("id") == ident:
                return m

    def call(self, method, **params):
        self.updates = []
        return self.finish(self.start(method, **params))

    def until(self, kind):
        while True:
            m = self.lines.get(timeout=20)
            self.updates.append(m["params"])
            if m["params"]["update"]["sessionUpdate"] == kind:
                return m["params"]["update"]

    def ask(self, session, words):
        return self.call("session/prompt", sessionId=session, prompt=[{"type": "text", "text": words}])

    def of(self, kind):
        return [u["update"] for u in self.updates if u["update"]["sessionUpdate"] == kind]

    def said(self, kind="agent_message_chunk"):
        return "".join(u["content"]["text"] for u in self.of(kind))

    def stop(self):
        self.p.stdin.close()
        return self.p.wait(10)


def option(result, ident):
    return next(o for o in result["configOptions"] if o["id"] == ident)


try:
    c = Client()
    r = c.call("initialize", protocolVersion=1, clientCapabilities={})["result"]
    check("initialize offers resuming and images", r["protocolVersion"] == 1 and r["agentCapabilities"]["loadSession"]
          and r["agentCapabilities"]["promptCapabilities"]["image"]
          and r["agentInfo"]["name"] == "cinnamon"
          and re.fullmatch(r"\d+\.\d+\.\d+", r["agentInfo"]["version"]), r)

    r = c.call("session/new", cwd=str(tmp / "b"), mcpServers=[])["result"]
    sid = r["sessionId"]
    check("a new session lists its model and thinking levels",
          option(r, "model")["currentValue"] == "custom/mock-1" and option(r, "thinking")["currentValue"] == "auto", r)
    listed = {x["name"]: x for x in c.until("available_commands_update")["availableCommands"]}
    check("commands follow the session, plugins included", {"goal", "undo", "diff", "compact", "context", "usage", "help", "greet"} <= set(listed)
          and "clear" not in listed and listed["goal"]["input"]["hint"], listed)

    steps[:] = [execute("call_0", "m.todo <<'L'\nlook\nreport\nL\ncat marker.txt; m.todo done"), [text("It says "), text("here."), finish()]]
    r = c.ask(sid, "what's in the marker?")
    check("a turn streams its answer and ends", r["result"]["stopReason"] == "end_turn" and c.said() == "It says here.", (r, c.updates))
    start, end = c.of("tool_call")[0], c.of("tool_call_update")[0]
    check("a script runs in the session's directory and shows its command and output",
          start["kind"] == "execute" and "cat marker.txt" in start["rawInput"]["command"]
          and start["toolCallId"] == end["toolCallId"] and end["status"] == "completed"
          and "here" in end["content"][0]["content"]["text"], (start, end))
    plans = c.of("plan")
    check("the task list arrives as a plan", [e["status"] for e in plans[0]["entries"]] == ["in_progress", "pending"]
          and all(e["status"] == "completed" for e in plans[-1]["entries"]), plans)
    check("the system prompt names the session's directory", str(tmp / "b") in requests[0]["messages"][0]["content"])

    steps[:] = [execute("call_0", "exit 3"), [text("Failed."), finish()]]
    c.ask(sid, "fail")
    again = c.of("tool_call")[0]
    check("a repeated call id stays distinct and a failure says so",
          again["toolCallId"] != start["toolCallId"] and c.of("tool_call_update")[0]["status"] == "failed", c.updates)

    long = "\n".join(f"line {i}" for i in range(40))
    steps[:] = [calls(tool_call("call_e", "edit", {"path": "marker.txt", "old": "here", "new": "there"}, 0),
                      tool_call("call_w", "write", {"path": "long.txt", "content": long + "\n"}, 1)),
                [text("Edited."), finish()]]
    c.ask(sid, "edit")
    cards = {u["title"]: u for u in c.of("tool_call") if u["kind"] == "edit"}
    diff = cards["Edit marker.txt"]["content"][0]
    check("an edit shows as a diff", (diff["oldText"], diff["newText"], diff["path"]) == ("here\n", "there\n", str(tmp / "b" / "marker.txt")), cards)
    check("a long write shows whole", cards["Write long.txt"]["content"][0]["newText"] == long + "\n", cards)

    steps[:] = [execute("call_s", "m.agent --shared <<<'review it'"), execute("call_c", "true"), [text("Fine."), finish()], [text("Done."), finish()]]
    c.ask(sid, "delegate")
    row = next(u for u in c.of("tool_call") if u["title"] == "Subagent: review it")
    ends = [u for u in c.of("tool_call_update") if u["toolCallId"] == row["toolCallId"]]
    check("a subagent has a row that finishes", ends[-1]["status"] == "completed" and "- true" in ends[-1]["content"][0]["content"]["text"], ends)

    for answer, think, expect in (("Yes, go", 0, "got Yes, go"), (None, 0, "refused"), ("No", 2.5, "got No")):
        c.answer, c.think, c.asked = answer, think, []
        script = json.dumps({"script": "if a=$(m.ask 'Ship it?' 'Yes, go' No); then echo \"got $a\"; else echo refused; fi", "timeout": 2})
        call = {"index": 0, "id": "q", "type": "function", "function": {"name": "execute", "arguments": script}}
        steps[:] = [[{"choices": [{"delta": {"tool_calls": [call]}, "finish_reason": None}]}, finish("tool_calls")], [text("ok"), finish()]]
        c.ask(sid, "ask me")
        out = c.of("tool_call_update")[-1]["content"][0]["content"]["text"]
        check(f"m.ask reaches the client: {expect}" + (", however long it takes" if think else ""),
              expect in out and c.asked[0]["params"]["toolCall"]["title"] == "Ship it?", (out, c.asked))
    c.think = 0

    # Commands answer without a model request.
    count = len(requests)
    for words, expect in (("/help", "/goal"), ("/clear", "terminal's screen"), ("/login", "cin login"), ("/wat now", "Unknown command: /wat"),
                          ("/model", "custom/mock-1"), ("/thinking", "Thinking: auto"), ("/mode", "Mode: none"), ("/context", "**Context:**"), ("/usage", "Plan limits"),
                          ("/goal", "Nothing running"), ("/eval", "No current goal"), ("/extensions", "greet"), ("/diff", "marker.txt")):
        r = c.ask(sid, words)
        check(f"{words} answers by itself", expect in c.said() and r["result"]["stopReason"] == "end_turn", (r, c.said()))
    c.ask(sid, "!echo from-shell")
    check("! runs a command", "from-shell" in c.of("tool_call_update")[-1]["content"][0]["content"]["text"], c.updates)
    c.ask(sid, "/thinking high")
    check("/thinking tells the client's menu", option(c.of("config_option_update")[0], "thinking")["currentValue"] == "high", c.updates)
    c.ask(sid, "/thinking auto")
    check("none of them reached the model", len(requests) == count)

    steps[:] = [[text("Hello."), finish()]]
    c.ask(sid, "/greet Ada")
    check("a plugin command sends its prompt", "Greet Ada warmly" in json.dumps(requests[-1]["messages"][-1])
          and "from-shell" in json.dumps(requests[-1]["messages"]), requests[-1]["messages"][-1])

    before = (tmp / "b" / "marker.txt").read_text()
    steps[:] = [calls(tool_call("call_u", "edit", {"path": "marker.txt", "old": "there", "new": "elsewhere"})), [text("ok"), finish()]]
    c.ask(sid, "edit it")
    c.answer, c.asked = "Keep them", []
    c.ask(sid, "/undo")
    check("/undo asks first and takes no for an answer", "marker.txt" in json.dumps(c.asked) and (tmp / "b" / "marker.txt").read_text() != before, (c.asked, c.said()))
    c.answer = "Undo"
    c.ask(sid, "/undo")
    check("/undo puts the file back", (tmp / "b" / "marker.txt").read_text() == before, c.said())

    steps[:] = [execute("call_g", "true"), [text("Halfway."), finish()], execute("call_h", "true"), [text("All met.\n\nGOAL: DONE"), finish()]]
    r = c.ask(sid, "/goal finish it")
    check("a goal keeps going until it's done", not steps and "Goal done in 2 turns" in c.said() and r["result"]["stopReason"] == "end_turn", (r, c.said()))
    steps[:] = [[text("part"), "hang"]]
    ident = c.start("session/prompt", sessionId=sid, prompt=[{"type": "text", "text": "/goal again"}])
    c.until("agent_message_chunk")
    c.send(method="session/cancel", params={"sessionId": sid})
    c.updates = []
    r = c.finish(ident)
    check("cancel pauses a goal", r["result"]["stopReason"] == "cancelled" and "Goal paused" in c.said(), (r, c.updates))
    c.ask(sid, "/goal clear")

    steps[:] = [execute("call_v", "m.verify unit true"), [text("Looks right."), finish()]]
    c.ask(sid, "/verify the marker")
    check("/verify reports its checks", "Verification checks" in c.said() and "unit" in c.said(), c.said())

    saved = lambda: len(list((tmp / "state").rglob("sessions/*.json")))
    files = saved()
    other = c.call("session/new", cwd=str(tmp / "b"), mcpServers=[])["result"]["sessionId"]
    steps[:] = [[text("One."), finish()], [text("Two."), finish()]]
    c.ask(other, "first topic")
    c.ask(other, "/new")
    c.ask(other, "second topic")
    check("/new forgets here and keeps a copy", "first topic" not in json.dumps(requests[-1]["messages"]) and saved() == files + 2, saved() - files)
    c.call("session/load", sessionId=sid, cwd=str(tmp / "b"), mcpServers=[])

    # Cancel during a model stream, then during a script, then with no turn.
    steps[:] = [[text("part"), "hang"]]
    ident = c.start("session/prompt", sessionId=sid, prompt=[{"type": "text", "text": "stream"}])
    c.until("agent_message_chunk")
    began = time.time()
    c.send(method="session/cancel", params={"sessionId": sid})
    r = c.finish(ident)
    check("cancel stops a stream", r["result"]["stopReason"] == "cancelled" and time.time() - began < 3, r)
    steps[:] = [execute("call_9", "sleep 30")]
    ident = c.start("session/prompt", sessionId=sid, prompt=[{"type": "text", "text": "sleep"}])
    c.until("tool_call")
    time.sleep(0.3)
    began = time.time()
    c.send(method="session/cancel", params={"sessionId": sid})
    r = c.finish(ident)
    check("cancel stops a script", r["result"]["stopReason"] == "cancelled" and time.time() - began < 3, r)
    for _ in range(5):
        c.send(method="session/cancel", params={"sessionId": sid})
    steps[:] = [[text("Still here."), finish()]]
    r = c.ask(sid, "still there?")
    check("a late cancel doesn't touch the next turn", r["result"]["stopReason"] == "end_turn" and c.said() == "Still here.", r)

    steps[:] = [(401, "mock refused")]
    r = c.ask(sid, "refuse")
    check("a provider error is the prompt's error", "mock refused" in r["error"]["message"], r)

    png = base64.b64decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==")
    steps[:] = [[text("A dot."), finish()]]
    r = c.call("session/prompt", sessionId=sid, prompt=[{"type": "text", "text": "what is this?"},
               {"type": "image", "mimeType": "image/png", "data": base64.b64encode(png).decode()}])
    check("an attached image reaches the model", "data:image/png;base64," in json.dumps(requests[-1]["messages"][-1]), r)

    r = c.call("session/set_config_option", sessionId=sid, configId="model", value="custom/mock-2")
    steps[:] = [[text("Two."), finish()]]
    c.ask(sid, "which model?")
    check("switching the model keeps the conversation", option(r["result"], "model")["currentValue"] == "custom/mock-2"
          and requests[-1]["model"] == "mock-2" and "marker" in json.dumps(requests[-1]["messages"]), r)
    r = c.call("session/set_config_option", sessionId=sid, configId="thinking", value="high")
    check("thinking can be changed", option(r["result"], "thinking")["currentValue"] == "high", r)
    r = c.call("session/set_config_option", sessionId=sid, configId="thinking", value="sideways")
    check("an unknown level is refused", r["error"]["code"] == -32602, r)
    check("an unknown method is refused", c.call("session/nope")["error"]["code"] == -32601)
    check("another session's id is refused", "error" in c.ask("0" * 16, "hi"))
    check("closing stdin ends the server", c.stop() == 0)

    c = Client()
    c.call("initialize", protocolVersion=1)
    r = c.call("session/load", sessionId=sid, cwd=str(tmp / "b"), mcpServers=[])
    check("a new process resumes the session on its model", option(r["result"], "model")["currentValue"] == "custom/mock-2", r)
    old = {u["toolCallId"] for u in c.of("tool_call")}
    check("resuming replays both sides and the tools", c.said("user_message_chunk").startswith("what's in the marker?")
          and "It says here." in c.said() and old and old >= {u["toolCallId"] for u in c.of("tool_call_update")}, c.updates)
    steps[:] = [[text("Yes."), finish()]]
    c.ask(sid, "remember?")
    check("the resumed model has the history", "what's in the marker?" in json.dumps(requests[-1]["messages"]))
    r = c.call("session/load", sessionId="f" * 16, cwd=str(tmp / "b"), mcpServers=[])
    check("a session that was never saved is an error", r["error"]["code"] == -32002, r)

    # Leaving mid-turn must not leave the script or the server behind.
    r = c.call("session/load", sessionId=sid, cwd=str(tmp / "b"), mcpServers=[])
    steps[:] = [execute("call_1", f"echo $$ > {tmp}/pid; sleep 30")]
    c.start("session/prompt", sessionId=sid, prompt=[{"type": "text", "text": "sleep"}])
    c.until("tool_call")
    while not (tmp / "pid").exists() or not (tmp / "pid").read_text().strip():
        time.sleep(0.02)
    c.stop()
    pid = int((tmp / "pid").read_text())
    try:
        os.kill(pid, 0)
        alive = "Z" not in Path(f"/proc/{pid}/stat").read_text().rsplit(")", 1)[1][:3]
    except (ProcessLookupError, FileNotFoundError):
        alive = False
    check("a client that leaves takes the running script with it", not alive)

    c = Client()
    c.call("initialize", protocolVersion=1)
    c.p.send_signal(signal.SIGTERM)
    check("SIGTERM ends an idle server", c.p.wait(5) == 130)
    print(f"{passed} checks passed")
finally:
    shutil.rmtree(tmp, ignore_errors=True)
