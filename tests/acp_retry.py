#!/usr/bin/env python3
"""ACP stall detection and automatic retry tests for agy acp and vibe-acp.

Verifies:
1. agy acp silent stall before output -> cancels, restarts fresh process, resumes session, retries and succeeds.
2. agy acp silent stall on setup RPC (initialize) -> restarts and succeeds.
3. agy acp silent stall AFTER output streamed -> aborts cleanly without duplicating output; next turn resumes.
4. agy acp transient JSON-RPC 429 error -> retries and succeeds.
5. agy acp long-running active tool exceeding SAIREN_STALL_MS -> does not spuriously stall.
6. vibe-acp silent stall before output -> restarts fresh process, retries and succeeds.

Usage: python3 tests/acp_retry.py [path-to-sairen]
"""
import fcntl
import json
import os
import pty
import re
import select
import shutil
import struct
import subprocess
import sys
import tempfile
import termios
import time
from pathlib import Path

SAIREN = str(Path(sys.argv[1] if len(sys.argv) > 1 else "zig-out/bin/sairen").resolve(strict=True))
ANSI = re.compile(rb"\x1b\[[0-9;?]*[a-zA-Z]|\x1b\][^\x07]*\x07")


def clean(data: bytes) -> str:
    return ANSI.sub(b"", data).decode(errors="replace")


def write_mock_agy(path: Path):
    path.write_text(r"""#!/usr/bin/env python3
import json, os, sys, time

args = sys.argv[1:]
log = os.environ["AGY_LOG"]
state_dir = os.environ["AGY_STATE"]


def bump(name):
    p = os.path.join(state_dir, name)
    n = int(open(p).read()) if os.path.exists(p) else 0
    n += 1
    open(p, "w").write(str(n))
    return n


if args == ["login", "--status"]:
    sys.exit(0)
if args == ["login"]:
    print("Opening the browser")
    sys.exit(0)
if args == ["models"]:
    print("gemini-4-carbon-high\tGemini 4 Carbon (High)")
    sys.exit(0)
if args == ["usage", "--json"]:
    print(json.dumps({"command": {"data": {"groups": []}}}))
    sys.exit(0)
if args and args[0] == "acp":
    sid = None
    made = 0

    def put(**m):
        print(json.dumps({"jsonrpc": "2.0", **m}), flush=True)

    def update(kind, **u):
        put(method="session/update", params={"sessionId": sid, "update": {"sessionUpdate": kind, **u}})

    def note(**m):
        with open(log, "a") as f:
            f.write(json.dumps({"pid": os.getpid(), "sid": sid, **m}) + "\n")

    for line in sys.stdin:
        m = json.loads(line)
        method = m.get("method")
        p = m.get("params", {})
        if method == "initialize":
            n = bump("init")
            note(method="initialize", count=n)
            if os.path.exists(os.path.join(state_dir, "stall_init_once")) and n == 1:
                time.sleep(30)
                sys.exit(0)
            put(id=m["id"], result={"protocolVersion": 1})
        elif method == "session/new":
            made += 1
            sid = f"conv-{os.getpid()}-{made}"
            note(method="session/new", sid=sid)
            put(id=m["id"], result={"sessionId": sid})
        elif method == "session/resume":
            sid = p["sessionId"]
            note(method="session/resume", sid=sid)
            put(id=m["id"], result={"sessionId": sid})
        elif method == "session/set_config_option":
            put(id=m["id"], result={"configOptions": [{"id": "thought_level", "currentValue": "high"}]})
        elif method == "session/cancel":
            note(method="session/cancel")
        elif method == "session/prompt":
            text = p["prompt"][0]["text"]
            words = text.split()
            note(method="session/prompt", text=text)
            if "stall_once" in words:
                n = bump("stall_once")
                if n == 1:
                    # Wait silently until cancelled or killed.
                    for cancel_line in sys.stdin:
                        cm = json.loads(cancel_line)
                        if cm.get("method") == "session/cancel":
                            note(method="session/cancel_seen")
                            time.sleep(30)
                    sys.exit(0)
                update("agent_message_chunk", content={"type": "text", "text": "Recovered after stall."})
                put(id=m["id"], result={"stopReason": "end_turn"})
            elif "mid_stall" in words:
                update("agent_message_chunk", content={"type": "text", "text": "Halfway there."})
                time.sleep(30)
                sys.exit(0)
            elif "rate_once" in words:
                n = bump("rate_once")
                if n == 1:
                    put(id=m["id"], error={"code": -32603, "message": "HTTP 429 Too Many Requests"})
                    continue
                update("agent_message_chunk", content={"type": "text", "text": "Recovered after 429."})
                put(id=m["id"], result={"stopReason": "end_turn"})
            elif "slow_tool" in words:
                call = {"toolCallId": f"call-{m['id']}", "name": "run_command", "title": "sleep", "rawInput": {"CommandLine": "sleep 2"}}
                update("tool_call", status="in_progress", **call)
                # Exceeds SAIREN_STALL_MS (1200ms) while tool is actively running.
                time.sleep(2.0)
                update("tool_call_update", status="completed", content=[{"type": "content", "content": {"type": "text", "text": "Command exited with code 0.\n\nCommand output:\nok\n"}}], **call)
                update("agent_message_chunk", content={"type": "text", "text": "Tool finished fine."})
                put(id=m["id"], result={"stopReason": "end_turn"})
            else:
                update("agent_message_chunk", content={"type": "text", "text": f"Echo: {words[-1]}"})
                put(id=m["id"], result={"stopReason": "end_turn"})
    sys.exit(0)
sys.exit(1)
""")
    path.chmod(0o755)


def write_mock_vibe(path: Path):
    path.write_text(r"""#!/usr/bin/env python3
import json, os, sys, time

log = os.environ["VIBE_LOG"]
state_dir = os.environ["VIBE_STATE"]


def bump(name):
    p = os.path.join(state_dir, name)
    n = int(open(p).read()) if os.path.exists(p) else 0
    n += 1
    open(p, "w").write(str(n))
    return n


sid = None
made = 0


def put(**m):
    print(json.dumps({"jsonrpc": "2.0", **m}), flush=True)


def update(kind, **u):
    put(method="session/update", params={"sessionId": sid, "update": {"sessionUpdate": kind, **u}})


def note(**m):
    with open(log, "a") as f:
        f.write(json.dumps({"pid": os.getpid(), "sid": sid, **m}) + "\n")


for line in sys.stdin:
    m = json.loads(line)
    method = m.get("method")
    p = m.get("params", {})
    if method == "initialize":
        put(id=m["id"], result={"protocolVersion": 1})
    elif method == "session/new":
        made += 1
        sid = f"vibe-{os.getpid()}-{made}"
        note(method="session/new", sid=sid)
        put(id=m["id"], result={
            "sessionId": sid,
            "configOptions": [{"id": "model", "options": [{"value": "mistral-large-4-0"}]}],
        })
    elif method == "session/load":
        sid = p["sessionId"]
        note(method="session/load", sid=sid)
        put(id=m["id"], result={"sessionId": sid})
    elif method == "session/set_config_option":
        put(id=m["id"], result={})
    elif method == "session/cancel":
        note(method="session/cancel")
    elif method == "session/prompt":
        text = p["prompt"][0]["text"]
        n = bump("vibe_prompt")
        note(method="session/prompt", attempt=n, text=text)
        if n == 1:
            time.sleep(30)
            sys.exit(0)
        update("agent_message_chunk", content={"type": "text", "text": "Vibe recovered."})
        put(id=m["id"], result={"stopReason": "end_turn"})
""")
    path.chmod(0o755)


def make_env(tmp: Path, mock_bin: Path, extra: dict):
    env = {
        k: v for k, v in os.environ.items()
        if not k.startswith(("SAIREN_", "GIT_", "XDG_")) and "API_KEY" not in k
    }
    env.update(
        HOME=str(tmp),
        PATH=f"{mock_bin}:{os.environ['PATH']}",
        SAIREN_CONFIG_DIR=str(tmp / "config"),
        XDG_CONFIG_HOME=str(tmp / "xdg-config"),
        XDG_STATE_HOME=str(tmp / "state"),
        XDG_RUNTIME_DIR=str(tmp / "runtime"),
        SAIREN_TRACE="0",
        SAIREN_DECIDER="off",
        SAIREN_CLASSIFY="off",
        SAIREN_LSP="0",
        TERM="xterm-256color",
    )
    env.update(extra)
    return env


def run_agy_tests():
    tmp = Path(tempfile.mkdtemp(prefix="sairen-acp-retry-agy-")).resolve()
    try:
        mock_bin = tmp / "bin"
        mock_bin.mkdir()
        write_mock_agy(mock_bin / "agy")
        state = tmp / "state-agy"
        state.mkdir()
        log = tmp / "agy.log"
        env = make_env(tmp, mock_bin, {
            "AGY_LOG": str(log),
            "AGY_STATE": str(state),
            "SAIREN_STALL_MS": "1200",
            "SAIREN_RETRIES": "3",
        })

        # Login to antigravity + trust cwd
        r = subprocess.run([SAIREN, "login", "antigravity"], cwd=tmp, env=env, capture_output=True, text=True, timeout=10)
        assert r.returncode == 0, (r.stdout, r.stderr)
        r = subprocess.run([SAIREN, "settings", "trust", "add"], cwd=tmp, env=env, capture_output=True, text=True, timeout=10)
        assert r.returncode == 0, (r.stdout, r.stderr)

        # Case 1: initialize stalls once on startup, then recovers on retry.
        (state / "stall_init_once").write_text("1")

        master, slave = pty.openpty()
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 30, 100, 0, 0))
        proc = subprocess.Popen(
            [SAIREN],
            cwd=tmp,
            env=env,
            stdin=slave,
            stdout=slave,
            stderr=slave,
            start_new_session=True,
            preexec_fn=lambda: fcntl.ioctl(0, termios.TIOCSCTTY, 0),
        )
        os.close(slave)
        seen = bytearray()

        def until(pred, seconds=20):
            end = time.time() + seconds
            while time.time() < end:
                if pred(clean(bytes(seen))):
                    return True
                if select.select([master], [], [], 0.05)[0]:
                    try:
                        seen.extend(os.read(master, 65536))
                    except OSError:
                        break
            return pred(clean(bytes(seen)))

        def entries():
            return [json.loads(line) for line in log.read_text().splitlines()] if log.exists() else []

        try:
            assert until(lambda s: "Ask sairen" in s, 10), f"TUI did not start: {clean(bytes(seen))[-600:]!r}"

            # 1) First turn triggers init stall -> retry -> succeeds.
            os.write(master, b"hello first\r")
            assert until(lambda s: "Echo: first" in s, 15), f"init stall did not recover: {clean(bytes(seen))[-900:]!r}"
            inits = [e for e in entries() if e.get("method") == "initialize"]
            assert len(inits) == 2 and inits[0]["pid"] != inits[1]["pid"], f"expected respawn after init stall: {inits}"
            first_sid = [e for e in entries() if e.get("method") == "session/new"][-1]["sid"]
            print("ok agy acp retries after setup RPC stall")

            # 2) Follow-up turn stalls silently on session/prompt -> cancels, respawns, resumes conversation, succeeds.
            mark = len(seen)
            os.write(master, b"stall_once please\r")
            assert until(lambda s: "Recovered after stall." in clean(bytes(seen[mark:])), 15), (
                f"prompt stall did not recover: {clean(bytes(seen[mark:]))[-900:]!r}"
            )
            txt = clean(bytes(seen[mark:]))
            assert "ACP stalled, retrying in" in txt, f"expected retry countdown in TUI: {txt[-900:]!r}"
            resumes = [e for e in entries() if e.get("method") == "session/resume"]
            assert resumes and resumes[-1]["sid"] == first_sid, f"expected session/resume on {first_sid}: {entries()}"
            cancels = [e for e in entries() if e.get("method") == "session/cancel_seen"]
            assert len(cancels) >= 1, f"expected session/cancel sent on stall: {entries()}"
            print("ok agy acp cancels, restarts, resumes, and retries after silent prompt stall")

            # 3) Transient JSON-RPC 429 error -> retries and succeeds.
            mark = len(seen)
            os.write(master, b"rate_once please\r")
            assert until(lambda s: "Recovered after 429." in clean(bytes(seen[mark:])), 15), (
                f"429 did not recover: {clean(bytes(seen[mark:]))[-900:]!r}"
            )
            txt = clean(bytes(seen[mark:]))
            assert "Rate limited, retrying in" in txt, f"expected rate-limit retry countdown: {txt[-900:]!r}"
            print("ok agy acp retries after transient JSON-RPC 429 error")

            # 4) Active tool running longer than SAIREN_STALL_MS must NOT trigger stall watchdog.
            mark = len(seen)
            os.write(master, b"slow_tool please\r")
            assert until(lambda s: "Tool finished fine." in clean(bytes(seen[mark:])), 15), (
                f"long tool call failed or stalled: {clean(bytes(seen[mark:]))[-900:]!r}"
            )
            assert "ACP stalled" not in clean(bytes(seen[mark:])), f"tool call spuriously stalled: {clean(bytes(seen[mark:]))[-900:]!r}"
            print("ok agy acp pauses stall watchdog while tool call is active")

            # 5) Mid-turn stall AFTER streaming output -> aborts cleanly (no retry/duplication), next turn recovers.
            mark = len(seen)
            os.write(master, b"mid_stall please\r")
            assert until(lambda s: "stopped responding" in clean(bytes(seen[mark:])), 15), (
                f"mid-turn stall did not abort: {clean(bytes(seen[mark:]))[-900:]!r}"
            )
            txt = clean(bytes(seen[mark:]))
            mid_prompts = [e for e in entries() if e.get("method") == "session/prompt" and "mid_stall" in e.get("text", "")]
            assert len(mid_prompts) == 1, f"mid-turn stall resent prompt: {mid_prompts}"
            assert "Halfway there." in txt, f"mid-turn stall lost partial output: {txt[-900:]!r}"
            assert "ACP stalled, retrying in" not in txt, f"mid-turn stall should not auto-retry: {txt[-900:]!r}"
            mark = len(seen)
            os.write(master, b"after_mid ok\r")
            assert until(lambda s: "Echo: ok" in clean(bytes(seen[mark:])), 15), (
                f"session did not recover on turn after mid-turn stall: {clean(bytes(seen[mark:]))[-900:]!r}"
            )
            print("ok agy acp aborts mid-stream stall without resending and resumes next turn")

            os.write(master, b"/exit\r")
            proc.wait(timeout=5)
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait()
            os.close(master)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def run_vibe_test():
    tmp = Path(tempfile.mkdtemp(prefix="sairen-acp-retry-vibe-")).resolve()
    try:
        mock_bin = tmp / "bin"
        mock_bin.mkdir()
        write_mock_vibe(mock_bin / "vibe-acp")
        state = tmp / "state-vibe"
        state.mkdir()
        log = tmp / "vibe.log"
        env = make_env(tmp, mock_bin, {
            "VIBE_LOG": str(log),
            "VIBE_STATE": str(state),
            "SAIREN_STALL_MS": "1200",
            "SAIREN_RETRIES": "2",
        })
        r = subprocess.run([SAIREN, "login", "mistral-vibe"], cwd=tmp, env=env, capture_output=True, text=True, timeout=10)
        assert r.returncode == 0, (r.stdout, r.stderr)
        r = subprocess.run([SAIREN, "-p", "hello vibe"], cwd=tmp, env=env, capture_output=True, text=True, timeout=20)
        assert r.returncode == 0, (r.stdout, r.stderr)
        assert "Vibe recovered." in r.stdout, (r.stdout, r.stderr)
        assert "ACP stalled, retrying in" in r.stderr, (r.stdout, r.stderr)
        prompts = [json.loads(line) for line in log.read_text().splitlines() if json.loads(line).get("method") == "session/prompt"]
        assert len(prompts) == 2 and prompts[0]["pid"] != prompts[1]["pid"], prompts
        print("ok vibe-acp restarts and retries after silent stall")
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    run_agy_tests()
    run_vibe_test()
