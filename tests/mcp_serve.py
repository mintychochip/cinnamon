#!/usr/bin/env python3
"""Integration tests for `cinnamon mcp serve` over stdio JSON-RPC 2.0."""

import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
BIN = Path(os.environ.get("SAIREN_BIN", ROOT / "zig-out" / "bin" / "cin"))


class McpClient:
    def __init__(self, args=()):
        self.proc = subprocess.Popen(
            [str(BIN), "mcp", "serve", *args],
            cwd=str(ROOT),
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            bufsize=1,
        )

    def send(self, msg):
        line = json.dumps(msg, separators=(",", ":"))
        assert "\n" not in line
        self.proc.stdin.write(line + "\n")
        self.proc.stdin.flush()

    def recv(self):
        raw = self.proc.stdout.readline()
        assert raw, f"unexpected EOF; stderr={self.proc.stderr.read()!r}"
        assert raw.endswith("\n"), f"missing trailing newline: {raw!r}"
        return json.loads(raw)

    def call(self, msg):
        self.send(msg)
        return self.recv()

    def close(self):
        self.proc.stdin.close()
        rc = self.proc.wait(timeout=5)
        stderr = self.proc.stderr.read()
        return rc, stderr


def assert_schema(schema):
    assert schema["type"] == "object"
    assert isinstance(schema["properties"], dict)
    assert isinstance(schema["required"], list)
    for req in schema["required"]:
        assert req in schema["properties"]
    # Keep schemas inside the portable subset accepted by agy / Gemini / Vibe.
    for forbidden in ("$ref", "$defs", "oneOf", "anyOf", "allOf"):
        assert forbidden not in schema, f"unexpected keyword {forbidden} in {schema}"


def test_default_server():
    with tempfile.TemporaryDirectory() as tmp:
        todo_file = Path(tmp) / "todos.json"
        goal_file = Path(tmp) / "goal.json"
        c = McpClient(args=("--todo-file", str(todo_file), "--goal-file", str(goal_file)))
        try:
            init = c.call({
                "jsonrpc": "2.0",
                "id": 1,
                "method": "initialize",
                "params": {
                    "protocolVersion": "2025-06-18",
                    "capabilities": {},
                    "clientInfo": {"name": "test", "version": "0"},
                },
            })
            assert init["id"] == 1
            assert init["result"]["protocolVersion"] == "2025-06-18"
            assert "tools" in init["result"]["capabilities"]
            assert init["result"]["serverInfo"]["name"] == "cinnamon-codemode"

            # Notification must not elicit any reply.
            c.send({"jsonrpc": "2.0", "method": "notifications/initialized"})

            ping = c.call({"jsonrpc": "2.0", "id": "p-1", "method": "ping"})
            assert ping == {"jsonrpc": "2.0", "id": "p-1", "result": {}}

            listed = c.call({"jsonrpc": "2.0", "id": 2, "method": "tools/list"})
            tools = listed["result"]["tools"]
            assert [t["name"] for t in tools] == ["execute", "search", "todo", "goal"]
            for t in tools:
                assert t["description"]
                assert_schema(t["inputSchema"])
            assert "disabled" in tools[0]["description"]
            assert tools[1]["annotations"]["readOnlyHint"] is True

            # Search works without spawning a shell.
            sr = c.call({
                "jsonrpc": "2.0",
                "id": 3,
                "method": "tools/call",
                "params": {"name": "search", "arguments": {"query": "inspect zig"}},
            })
            assert sr["result"]["isError"] is False
            assert "m.inspect" in sr["result"]["content"][0]["text"]

            # Execute supports m.parallel, m.inspect, and m.todo over fd 3 without leaking raw TSV.
            ex = c.call({
                "jsonrpc": "2.0",
                "id": 4,
                "method": "tools/call",
                "params": {
                    "name": "execute",
                    "arguments": {
                        "script": (
                            "m.todo <<'LIST'\n"
                            "Read server\n"
                            "Edit tests\n"
                            "Verify [after 1,2]\n"
                            "LIST\n"
                            "m.parallel <<'JOBS'\n"
                            "echo job-a\n"
                            "---\n"
                            "echo job-b\n"
                            "JOBS\n"
                            "m.inspect handleMessageWithSession src/tools/mcp/serve.zig | head -n 5\n"
                        ),
                        "timeout": 30,
                    },
                },
            })
            assert ex["result"]["isError"] is False, ex
            text = ex["result"]["content"][0]["text"]
            assert "job-a" in text and "job-b" in text
            assert "handleMessageWithSession" in text
            assert "todo\t" not in text, f"raw fd 3 todo TSV leaked: {text!r}"
            assert "Tasks (0/3 done):" in text
            assert "[*] 1. Read server" in text

            snap = json.loads(todo_file.read_text())
            assert snap["count"] == 3 and snap["doneCount"] == 0 and snap["done"] is False
            assert snap["entries"][0]["status"] == "in_progress"
            assert snap["entries"][2]["after"] == [1, 2]

            # Direct todo tool shares the exact same session state as m.todo.
            t_finish = c.call({
                "jsonrpc": "2.0",
                "id": 40,
                "method": "tools/call",
                "params": {"name": "todo", "arguments": {"action": "finish", "steps": [1]}},
            })
            assert t_finish["result"]["isError"] is False
            assert "Tasks (1/3 done):" in t_finish["result"]["content"][0]["text"]

            t_add = c.call({
                "jsonrpc": "2.0",
                "id": 41,
                "method": "tools/call",
                "params": {"name": "todo", "arguments": {"action": "add", "items": ["Report [after 3]"]}},
            })
            assert t_add["result"]["isError"] is False
            assert "Tasks (1/4 done):" in t_add["result"]["content"][0]["text"]

            # m.todo inside a subsequent execute sees and updates the added item.
            ex_todo = c.call({
                "jsonrpc": "2.0",
                "id": 42,
                "method": "tools/call",
                "params": {"name": "execute", "arguments": {"script": "m.todo 2\necho stepped"}},
            })
            assert ex_todo["result"]["isError"] is False
            ex_todo_text = ex_todo["result"]["content"][0]["text"]
            assert "stepped" in ex_todo_text
            assert "[*] 2. Edit tests" in ex_todo_text

            t_list = c.call({
                "jsonrpc": "2.0",
                "id": 43,
                "method": "tools/call",
                "params": {"name": "todo", "arguments": {"action": "list"}},
            })
            assert "Tasks (1/4 done):" in t_list["result"]["content"][0]["text"]

            t_done = c.call({
                "jsonrpc": "2.0",
                "id": 44,
                "method": "tools/call",
                "params": {"name": "todo", "arguments": {"action": "done"}},
            })
            assert "Tasks (4/4 done):" in t_done["result"]["content"][0]["text"]
            assert json.loads(todo_file.read_text())["done"] is True

            t_bad = c.call({
                "jsonrpc": "2.0",
                "id": 45,
                "method": "tools/call",
                "params": {"name": "todo", "arguments": {"action": "finish", "steps": [9]}},
            })
            assert t_bad["result"]["isError"] is True

            t_clear = c.call({
                "jsonrpc": "2.0",
                "id": 46,
                "method": "tools/call",
                "params": {"name": "todo", "arguments": {"action": "clear"}},
            })
            assert t_clear["result"]["content"][0]["text"] == "No tasks."
            assert json.loads(todo_file.read_text())["count"] == 0

            # Goal mode tracks m.verify over fd 3 and enforces require_verify on done.
            g_set = c.call({
                "jsonrpc": "2.0",
                "id": 50,
                "method": "tools/call",
                "params": {
                    "name": "goal",
                    "arguments": {
                        "action": "set",
                        "kind": "goal",
                        "objective": "verify sample check passes",
                        "require_verify": True,
                    },
                },
            })
            assert g_set["result"]["isError"] is False
            assert json.loads(goal_file.read_text())["state"] == "active"

            # Trivial m.verify passes shell exit 0 but does not satisfy require_verify.
            ex_triv = c.call({
                "jsonrpc": "2.0",
                "id": 51,
                "method": "tools/call",
                "params": {"name": "execute", "arguments": {"script": "m.verify trivial true"}},
            })
            assert ex_triv["result"]["isError"] is False
            assert "verify\t" not in ex_triv["result"]["content"][0]["text"]
            assert "trivial [trivial]" in ex_triv["result"]["content"][0]["text"]

            g_early = c.call({
                "jsonrpc": "2.0",
                "id": 52,
                "method": "tools/call",
                "params": {"name": "goal", "arguments": {"action": "done"}},
            })
            assert g_early["result"]["isError"] is True
            assert json.loads(goal_file.read_text())["state"] == "paused"

            # Real failing m.verify fails done; repairing the same label lets done succeed.
            g_res = c.call({
                "jsonrpc": "2.0",
                "id": 53,
                "method": "tools/call",
                "params": {"name": "goal", "arguments": {"action": "resume"}},
            })
            assert g_res["result"]["isError"] is False

            ex_fail = c.call({
                "jsonrpc": "2.0",
                "id": 54,
                "method": "tools/call",
                "params": {"name": "execute", "arguments": {"script": "m.verify smoke python3 -c 'import sys; sys.exit(1)' || true"}},
            })
            assert "smoke [failed]" in ex_fail["result"]["content"][0]["text"]

            g_fail = c.call({
                "jsonrpc": "2.0",
                "id": 55,
                "method": "tools/call",
                "params": {"name": "goal", "arguments": {"action": "done"}},
            })
            assert g_fail["result"]["isError"] is True
            assert "smoke" in g_fail["result"]["content"][0]["text"]

            ex_pass = c.call({
                "jsonrpc": "2.0",
                "id": 56,
                "method": "tools/call",
                "params": {"name": "execute", "arguments": {"script": "m.verify smoke python3 -c 'print(1)'"}},
            })
            assert ex_pass["result"]["isError"] is False
            assert "smoke [passed]" in ex_pass["result"]["content"][0]["text"]

            g_done = c.call({
                "jsonrpc": "2.0",
                "id": 57,
                "method": "tools/call",
                "params": {"name": "goal", "arguments": {"action": "done", "note": "smoke passed"}},
            })
            assert g_done["result"]["isError"] is False
            assert "Goal done" in g_done["result"]["content"][0]["text"]

            # Autoresearch mode returns research rules and works with m.tradeoff --charts.
            ar_set = c.call({
                "jsonrpc": "2.0",
                "id": 58,
                "method": "tools/call",
                "params": {
                    "name": "goal",
                    "arguments": {
                        "action": "set",
                        "kind": "autoresearch",
                        "objective": "reduce latency without hurting memory",
                    },
                },
            })
            assert ar_set["result"]["isError"] is False
            ar_text = ar_set["result"]["content"][0]["text"]
            assert "m.tradeoff --charts autoresearch.metrics" in ar_text
            assert json.loads(goal_file.read_text())["kind"] == "autoresearch"

            ex_ar = c.call({
                "jsonrpc": "2.0",
                "id": 59,
                "method": "tools/call",
                "params": {
                    "name": "execute",
                    "arguments": {
                        "script": (
                            "m.tradeoff --charts <<'EOF'\n"
                            "metric latency lower ms\n"
                            "metric memory lower MB\n"
                            "baseline 140±3 28±0.5\n"
                            "exp1 98±1.5 29±0.5 ref=autoresearch/p-exp1 note=batch\n"
                            "EOF\n"
                        )
                    },
                },
            })
            assert ex_ar["result"]["isError"] is False
            assert "```chart" in ex_ar["result"]["content"][0]["text"]
            assert "exp1" in ex_ar["result"]["content"][0]["text"]

            ar_done = c.call({
                "jsonrpc": "2.0",
                "id": 60,
                "method": "tools/call",
                "params": {"name": "goal", "arguments": {"action": "done", "note": "kept exp1"}},
            })
            assert ar_done["result"]["isError"] is False
            assert "Autoresearch done" in ar_done["result"]["content"][0]["text"]

            # Nested agents are gated off by default.
            gated = c.call({
                "jsonrpc": "2.0",
                "id": 5,
                "method": "tools/call",
                "params": {"name": "execute", "arguments": {"script": "m.agent 'hi'"}},
            })
            assert gated["result"]["isError"] is True
            assert "disabled" in gated["result"]["content"][0]["text"]

            # Large request line (>16KB read buffer) round-trips cleanly.
            payload = "x" * 24000
            big = c.call({
                "jsonrpc": "2.0",
                "id": 6,
                "method": "tools/call",
                "params": {"name": "execute", "arguments": {"script": f"printf '%s' '{payload}' | wc -c"}},
            })
            assert big["result"]["isError"] is False, big
            assert big["result"]["content"][0]["text"].strip() == "24000"

            # Structured errors for invalid args, unknown tools, bad JSON, unknown method.
            bad_args = c.call({
                "jsonrpc": "2.0",
                "id": 7,
                "method": "tools/call",
                "params": {"name": "execute", "arguments": {}},
            })
            assert bad_args["result"]["isError"] is True

            unknown_tool = c.call({
                "jsonrpc": "2.0",
                "id": 8,
                "method": "tools/call",
                "params": {"name": "does_not_exist", "arguments": {}},
            })
            assert unknown_tool["error"]["code"] == -32602

            c.proc.stdin.write("{not-json\n")
            c.proc.stdin.flush()
            bad_json = c.recv()
            assert bad_json["id"] is None
            assert bad_json["error"]["code"] == -32700

            unknown_method = c.call({"jsonrpc": "2.0", "id": 9, "method": "prompts/list"})
            assert unknown_method["error"]["code"] == -32601

            rc, stderr = c.close()
            assert rc == 0, f"expected exit 0, got {rc}; stderr={stderr!r}"
            assert stderr == "", f"unexpected stderr: {stderr!r}"
        except Exception:
            c.proc.kill()
            raise


def test_allow_agent_flag():
    c = McpClient(args=("--allow-agent",))
    try:
        listed = c.call({"jsonrpc": "2.0", "id": 1, "method": "tools/list"})
        desc = listed["result"]["tools"][0]["description"]
        assert "m.agent" in desc and "m.batch" in desc
        assert "disabled" not in desc
        rc, stderr = c.close()
        assert rc == 0, f"expected exit 0, got {rc}; stderr={stderr!r}"
    except Exception:
        c.proc.kill()
        raise


def main():
    if not BIN.exists():
        print(f"missing binary: {BIN} (run zig build)", file=sys.stderr)
        return 1
    test_default_server()
    test_allow_agent_flag()
    print("mcp_serve.py: OK")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
