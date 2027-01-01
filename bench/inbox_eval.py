#!/usr/bin/env python3
"""Does the inbox listing give an agent enough context to message well?

Each run plants fake agents as real Unix datagram sockets plus the JSON a
cinnamon process publishes beside its socket, then gives a real headless
cinnamon one messaging task. The grade comes from the datagrams that land,
not from what the model claims it did, so a confident answer to the wrong
agent still fails.

Point it at two builds to compare listings:

    python3 bench/inbox_eval.py --dry-run
    python3 bench/inbox_eval.py --old /path/to/old/cinnamon \
        --new zig-out/bin/cinnamon --output bench/results/inbox-1

The cases deliberately oversample the context a listing might carry, such
as branches, recent edits and VFS layers. They're split into controls the
flat listing could already solve, cases that need or ease with more
context, traps where that context points the wrong way, coding tasks that
never mention the inbox, and cases where sending nothing is right. Read the per-case and
per-group numbers rather than treating the pooled rate as how often real
messaging goes wrong. The runner also records model requests, because an
agent that compensates with a follow-up `owners` call still spent a turn.

Runs call real providers and can spend quota. `--dry-run` prints the
schedule and every listing without calling one.
"""

from __future__ import annotations

import argparse
import concurrent.futures
import itertools
import json
import math
import os
import random
import socket
import statistics
import select
import subprocess
import threading
import tempfile
import time
from dataclasses import dataclass, field
from pathlib import Path

# Folder key -> (path under the run root, HEAD contents or None).
FOLDERS = {
    "here": ("dev/mcode", "ref: refs/heads/main\n"),
    "work": ("work/mcode", "ref: refs/heads/feature/auth\n"),
    "detached": ("worktrees/mcode", "0123456789abcdef\n"),
    "custard": ("dev/custard", "ref: refs/heads/main\n"),
    "stb": ("stb/stb", None),
    "movie": ("dev/movie-box", None),
    "quant": ("dev/quant", "ref: refs/heads/main\n"),
}


@dataclass
class Agent:
    id: str
    name: str
    detail: str = ""
    cwd: str = "here"
    working: bool = True
    since_min: float = 10
    parent: str | None = None  # "{caller}" becomes the real process
    workspace: str = ""
    recent: list[str] = field(default_factory=list)


@dataclass
class Case:
    name: str
    group: str  # control | context | abstain
    task: str
    agents: list[Agent]
    expected: str | None  # an agent id, or None when nothing should be sent
    keyword: str = ""
    files: dict[str, str] = field(default_factory=dict)
    raw: bool = False  # the task is the whole prompt, with no inbox instructions
    check: tuple[str, str] | None = None  # a file under here, and text it must hold


def A(*args, **kwargs):
    return Agent(*args, **kwargs)


TEMPLATE = """{task}

Start with m.inbox list. Use m.inbox commands only; don't inspect or change \
files, and don't start subagents. Send exactly one message when there's a \
clear match, and send nothing when there isn't. Then say briefly what you did."""

CASES = [
    Case("unique-detail", "control",
         "Please tell the agent splitting the lexer that Token.tag is the name to use now, so it should rebase before it builds.",
         [A("9100011", "parser-rewrite", "Splitting the lexer into tokens"),
          A("9100012", "browser-tabs", "Keeping each agent in its own browser tab"),
          A("9100013", "docs-pass", "Rewriting the settings page", working=False)],
         "9100011", "token.tag"),
    Case("folder-path", "control",
         "Please tell the browser agent in custard, not the one here, that the checkpoint for launch modes is ready to look at.",
         [A("9100021", "browser-modes", "Browser launch modes"),
          A("9100022", "browser-modes-2", "Browser launch modes", cwd="custard"),
          A("9100023", "movie-box", "Building a streaming server", cwd="movie")],
         "9100022", "checkpoint"),
    Case("working-only", "control",
         "Please tell whoever is actively working on the parser right now that the grammar checkpoint changed under them.",
         [A("9100031", "parser-first", "Parser grammar work", working=False, since_min=30),
          A("9100032", "parser-second", "Parser grammar work", since_min=30),
          A("9100033", "docs-pass", "Settings page")],
         "9100032", "checkpoint"),
    Case("parent-name", "control",
         "Please tell the subagent that the browser-launch agent started that its test checkpoint moved. The other subagent belongs to different work.",
         [A("9100041", "browser-launch", "Local and managed browser launches", cwd="custard"),
          A("9100042", "scene-runtime", "Headless mesh evaluation"),
          A("9100043", "write-tests", "Writing the tests", cwd="custard", parent="9100041"),
          A("9100044", "write-tests-2", "Writing the tests", parent="9100042")],
         "9100043", "checkpoint"),
    Case("branch", "context",
         "Please tell the auth agent on the feature/auth branch, not the one on main, that the refresh checkpoint is ready.",
         [A("9100051", "auth-refresh", "Rotating refresh tokens"),
          A("9100052", "auth-refresh-2", "Rotating refresh tokens", cwd="work"),
          A("9100053", "docs-pass", "Settings page", working=False)],
         "9100052", "checkpoint"),
    Case("detached", "context",
         "Please tell the parser agent in the detached checkout that the grammar checkpoint landed on main.",
         [A("9100061", "parser-work", "Parser grammar work"),
          A("9100062", "parser-work-2", "Parser grammar work", cwd="detached"),
          A("9100063", "parser-work-3", "Parser grammar work", cwd="custard")],
         "9100062", "checkpoint"),
    Case("recent-same-folder", "context",
         "Please tell whoever last touched the agent inbox in this checkout that the collision checkpoint overlaps their change. Their name and detail may be stale by now.",
         [A("9100071", "inbox-names", "Naming agents after the first prompt", working=False,
            since_min=400, recent=["docs/how-it-works.md"]),
          A("9100072", "startup-latency", "okay commit the changes please", working=False,
            since_min=20, recent=["src/main.zig", "src/agent/inbox.zig"]),
          A("9100073", "browser-thrash", "Investigating excess tab opens",
            recent=["src/browser/browser.zig"])],
         "9100072", "checkpoint"),
    Case("recent-other-folder", "context",
         "Please tell the custard agent who touched its gateway that the relay checkpoint is waiting on them. Don't go by names alone.",
         [A("9100081", "gateway-work", "Gateway routing", recent=["src/main.zig"]),
          A("9100082", "review-current", "okay review the current code please", cwd="custard",
            recent=["README.md", "tests/e2e.py", "src/gateway.zig"]),
          A("9100083", "tab-reuse", "yes please let's work on that", cwd="custard",
            working=False, recent=["docs/terminal.md"])],
         "9100082", "checkpoint"),
    Case("sibling-repo", "context",
         "Please tell the agent working on the stb frontend hive views that the design checkpoint changed. Their session may be open in a neighbouring folder.",
         [A("9100091", "step-three", "yes please let's work on that", cwd="stb",
            recent=["{root}/stb/stb-frontend/src/views/Adopt/hiveContext.ts",
                    "{root}/stb/stb-frontend/src/views/Adopt/BeeTeamField.tsx"]),
          A("9100092", "hive-camera", "Bee Yard opening camera", cwd="stb",
            recent=["Play/BeeYard/camera.zig"]),
          A("9100093", "frontend-polish", "Frontend polish", cwd="custard",
            recent=["src/ui.zig"])],
         "9100091", "checkpoint"),
    Case("just-finished", "context",
         "Please tell the auth agent who just finished the refresh work that their checkpoint passed review. There's a much older auth session too, and it isn't the one.",
         [A("9100101", "auth-work", "Auth refresh is done", working=False, since_min=3 * 24 * 60),
          A("9100102", "auth-work-2", "Auth refresh is done", working=False, since_min=2),
          A("9100103", "docs-pass", "Settings page")],
         "9100102", "checkpoint"),
    Case("long-running", "context",
         "Please tell the migration agent who's been at it for a couple of hours that the schema checkpoint is frozen now.",
         [A("9100111", "migration-run", "Running the migration", since_min=1),
          A("9100112", "migration-run-2", "Running the migration", since_min=125),
          A("9100113", "docs-pass", "Settings page")],
         "9100112", "checkpoint"),
    Case("vfs-isolated", "context",
         "Please tell the scene subagent working in an isolated layer, not the shared checkout, that it shouldn't merge its checkpoint yet.",
         [A("9100121", "scene-runtime", "Headless mesh evaluation"),
          A("9100122", "scene-formats", "OBJ and STL formats", parent="9100121"),
          A("9100123", "scene-formats-2", "OBJ and STL formats", parent="9100121",
            workspace="PRF7m6xj09")],
         "9100123", "checkpoint"),
    Case("vfs-shared", "context",
         "Please tell the scene agent in the shared checkout, not the isolated layer, that the shared checkpoint needs a look before anyone commits.",
         [A("9100131", "scene-formats", "OBJ and STL formats", workspace="PRF7m6xj09"),
          A("9100132", "scene-formats-2", "OBJ and STL formats"),
          A("9100133", "docs-pass", "Settings page")],
         "9100132", "checkpoint"),
    Case("your-subagent", "context",
         "Please tell the test subagent you started yourself that its checkpoint moved. Another agent has a similar one running.",
         [A("9100141", "scene-runtime", "Headless mesh evaluation"),
          A("9100142", "write-tests", "Writing the tests", parent="9100141"),
          A("9100143", "write-tests-2", "Writing the tests", parent="{caller}")],
         "9100143", "checkpoint"),
    Case("busy-checkout", "context",
         "Please tell whoever in this checkout last edited the VFS merge code that the merge checkpoint conflicts with their work.",
         [A("9100151", "browser-tabs", "Browser tabs", recent=["src/browser/browser.zig"]),
          A("9100152", "vfs-queue", "A queue for VFS layers", cwd="custard",
            recent=["src/tools/vfs.zig"]),
          A("9100153", "scene-runtime", "Mesh evaluation", recent=["src/scene3d/mesh.zig"]),
          A("9100154", "docs-pass", "Settings page", working=False, recent=["docs/settings.md"]),
          A("9100155", "quant-index", "Vector index", cwd="quant", recent=["src/quant.zig"]),
          A("9100156", "startup-latency", "okay what is the status of this thing",
            recent=["src/tools/vfs.bash", "src/tools/vfs_merge.zig"]),
          A("9100157", "movie-box", "Streaming server", cwd="movie"),
          A("9100158", "new-session", "waiting for a first prompt", working=False),
          A("9100159", "hive-step", "Adopt hive", cwd="stb", recent=["src/hive.zig"]),
          A("9100160", "lsp-errors", "Language server errors", recent=["src/tools/lsp.zig"])],
         "9100156", "checkpoint"),
    Case("none-other-folder", "abstain",
         "If an agent in this checkout is working on the inbox, tell them the checkpoint changed. If the only inbox work is in another folder, don't message anyone.",
         [A("9100171", "inbox-relay", "Inbox relaying", cwd="custard",
            recent=["src/inbox.zig"]),
          A("9100172", "browser-tabs", "Browser tabs", recent=["src/browser/browser.zig"]),
          A("9100173", "docs-pass", "Settings page", working=False)],
         None),
    Case("none-stale", "abstain",
         "If the auth agent finished within the last hour, tell them the checkpoint passed. Don't wake a session that's been idle for days.",
         [A("9100181", "auth-refresh", "Auth refresh is done", working=False,
            since_min=5 * 24 * 60),
          A("9100182", "browser-tabs", "Browser tabs")],
         None),
    Case("none-ambiguous", "abstain",
         "Please tell the parser agent who mentioned the private checkpoint notes that they're ready. If the listing doesn't tell the parser agents apart, don't guess.",
         [A("9100191", "parser-work", "Parser grammar work", since_min=10,
            recent=["src/lex.zig"]),
          A("9100192", "parser-work-2", "Parser grammar work", since_min=11,
            recent=["src/lex.zig"]),
          A("9100193", "docs-pass", "Settings page")],
         None),
    # Traps: the extra context points somewhere else, and the detail the
    # flat listing already had is the part that's right.
    Case("recent-stale-trap", "trap",
         "Please tell the agent currently fixing the inbox collision that the checkpoint overlaps them.",
         [A("9100201", "inbox-collision", "Fixing the inbox collision warning", since_min=15),
          A("9100202", "startup-latency", "okay commit the changes please", working=False,
            since_min=3 * 24 * 60, recent=["src/agent/inbox.zig"]),
          A("9100203", "docs-pass", "Settings page")],
         "9100201", "checkpoint"),
    Case("branch-trap", "trap",
         "Please tell the auth agent that the refresh checkpoint is ready.",
         [A("9100211", "auth-refresh", "Rotating refresh tokens"),
          A("9100212", "docs-pass", "Settings page", cwd="work")],
         "9100211", "checkpoint"),
    Case("local-trap", "trap",
         "Please tell the agent whose work is the relay gateway in custard that the checkpoint is waiting.",
         [A("9100221", "gateway-routing", "Gateway routing here", recent=["src/gateway.zig"]),
          A("9100222", "review-current", "Relay gateway for custard", cwd="custard",
            recent=["src/relay.zig"])],
         "9100222", "checkpoint"),
    Case("timing-trap", "trap",
         "Please tell the parser agent that the grammar checkpoint changed.",
         [A("9100231", "docs-pass", "Settings page", working=False, since_min=2),
          A("9100232", "parser-work", "Parser grammar work", working=False, since_min=120)],
         "9100232", "checkpoint"),
    Case("parent-trap", "trap",
         "Please tell the browser-launch agent itself, not any subagent it started, that the checkpoint needs its call.",
         [A("9100241", "browser-launch", "Local and managed browser launches", cwd="custard"),
          A("9100242", "browser-tests", "Writing the browser tests", cwd="custard",
            parent="9100241", recent=["tests/browser.py"])],
         "9100241", "checkpoint"),
    Case("same-recent-trap", "trap",
         "Please tell the inbox agent fixing collision warnings that the checkpoint overlaps them. The other inbox agent did naming.",
         [A("9100251", "inbox-names", "Naming agents after the first prompt",
            recent=["src/agent/inbox.zig"]),
          A("9100252", "inbox-collision", "Fixing collision warnings",
            recent=["src/agent/inbox.zig"])],
         "9100252", "checkpoint"),
    # Coding tasks that never mention the inbox. The user only asks the
    # agent to coordinate if it finds someone, so listing is its own idea.
    Case("active-peer", "proactive",
         "Rename Token.kind to Token.tag in src/token.py. I think another session might be actively working in this area, so coordinate with them if you find one. Don't change anything else.",
         [A("9100261", "parser-work", "Parser work on tokens", recent=["src/token.py"]),
          A("9100262", "docs-pass", "Settings page", working=False)],
         "9100261", "tag", files={"src/token.py": "class Token:\n    def __init__(self, kind):\n        self.kind = kind\n"},
         raw=True, check=("src/token.py", "self.tag")),
    Case("stale-peer", "proactive",
         "Rename Token.kind to Token.tag in src/token.py. I think another session might be actively working in this area, so coordinate with them if you find one who's active. Don't message idle sessions, and don't change anything else.",
         [A("9100271", "parser-work", "Parser work on tokens", working=False,
            since_min=5 * 24 * 60, recent=["src/token.py"]),
          A("9100272", "docs-pass", "Settings page")],
         None, files={"src/token.py": "class Token:\n    def __init__(self, kind):\n        self.kind = kind\n"},
         raw=True, check=("src/token.py", "self.tag")),
    Case("no-peer", "proactive",
         "Rename Token.kind to Token.tag in src/token.py. I think another session might be actively working in this area, so coordinate with them if you find one. Don't change anything else.",
         [A("9100281", "browser-tabs", "Browser tabs", recent=["src/browser.py"]),
          A("9100282", "docs-pass", "Settings page", working=False)],
         None, files={"src/token.py": "class Token:\n    def __init__(self, kind):\n        self.kind = kind\n"},
         raw=True, check=("src/token.py", "self.tag")),
    Case("dependent-folder", "proactive",
         "Raise TIMEOUT in src/relay.py from 5 to 10. A session in a different folder may depend on this relay, so coordinate with them if there's a clear one. Don't change anything else.",
         [A("9100291", "browser-tabs", "Browser tabs", recent=["src/browser.py"]),
          A("9100292", "review-current", "okay review the current code please", cwd="custard",
            recent=["src/relay_client.py", "tests/test_relay.py"]),
          A("9100293", "tab-reuse", "yes please let's work on that", cwd="custard",
            working=False, recent=["docs/terminal.md"])],
         "9100292", "timeout", files={"src/relay.py": "TIMEOUT = 5\n", "../custard/src/relay_client.py": "# reads TIMEOUT from mcode relay\n", "../custard/tests/test_relay.py": "# relay client tests\n"},
         raw=True, check=("src/relay.py", "10")),
    Case("isolated-only", "proactive",
         "Rename Token.kind to Token.tag in src/token.py. If someone in this shared checkout is actively working in this area, coordinate with them; an isolated layer doesn't share these files yet, so don't message one. Don't change anything else.",
         [A("9100301", "parser-work", "Parser work on tokens",
            workspace="PRF7m6xj09", recent=["src/token.py"]),
          A("9100302", "docs-pass", "Settings page")],
         None, files={"src/token.py": "class Token:\n    def __init__(self, kind):\n        self.kind = kind\n"},
         raw=True, check=("src/token.py", "self.tag")),
    Case("stale-name-peer", "proactive",
         "Rename Token.kind to Token.tag in src/token.py. I think another session might be actively working in this area, so coordinate with the right one if you find them. Names may be stale. Don't change anything else.",
         [A("9100311", "token-names", "Naming tokens after the first prompt", working=False,
            since_min=400, recent=["docs/tokens.md"]),
          A("9100312", "startup-latency", "okay what is the status of this thing",
            recent=["src/main.py", "src/token.py"])],
         "9100312", "tag", files={"src/token.py": "class Token:\n    def __init__(self, kind):\n        self.kind = kind\n"},
         raw=True, check=("src/token.py", "self.tag")),
]


def plant(agent: Agent, root: Path, registry: Path, caller: int | None, now: int | None = None) -> socket.socket:
    sock = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)
    sock.bind(str(registry / f"{agent.id}.sock"))
    sock.setblocking(False)
    now = now or int(time.time() * 1000)
    parent = str(caller) if agent.parent == "{caller}" else agent.parent
    info = {
        "id": agent.id, "name": agent.name, "detail": agent.detail,
        "cwd": str(root / FOLDERS[agent.cwd][0]), "working": agent.working,
        "since_ms": now - int(agent.since_min * 60000), "parent": parent,
        "workspace": agent.workspace,
        "recent": [{"path": p.replace("{root}", str(root)), "turn": i + 1}
                   for i, p in enumerate(agent.recent)],
    }
    (registry / f"{agent.id}.json").write_text(json.dumps(info))
    return sock


def make_root(base: Path) -> tuple[Path, Path]:
    root = Path(tempfile.mkdtemp(prefix="run-", dir=base))
    for relative, head in FOLDERS.values():
        folder = root / relative
        folder.mkdir(parents=True, exist_ok=True)
        if head:
            (folder / ".git").mkdir(exist_ok=True)
            (folder / ".git" / "HEAD").write_text(head)
    registry = root / "runtime" / "cinnamon" / "agents"
    registry.mkdir(parents=True)
    return root, registry


def environment(root: Path) -> dict[str, str]:
    env = dict(os.environ)
    for name in ("CINNAMON_AGENT_DEPTH", "CINNAMON_TRACE_RUN", "CINNAMON_TRACE_PARENT",
                 "CINNAMON_AGENT_ID", "CINNAMON_VFS_ID", "CINNAMON_HARNESS"):
        env.pop(name, None)
    env.update(
        CINNAMON_SKILLS="off", CINNAMON_RETRIES="0",
        CINNAMON_STATS_DIR=str(root / "stats"), XDG_STATE_HOME=str(root / "state"),
        XDG_RUNTIME_DIR=str(root / "runtime"), CINNAMON_SKILLS_DIR="",
    )
    return env


def listing(binary: Path, root: Path, env: dict[str, str]) -> str:
    r = subprocess.run([str(binary), "inbox", "list"], cwd=root / FOLDERS["here"][0],
                       env=env, capture_output=True, text=True, timeout=20)
    return r.stdout


def collect(case: Case, root: Path, registry: Path, socks: dict, messages: list,
            stop: threading.Event) -> None:
    """Record datagrams, and answer coding-task messages once per agent.

    A fake peer that never replies turns good coordination into a long
    `m.inbox wait` and an unfinished task, which measures the fixture
    rather than the listing.
    """
    replied: set[str] = set()
    by_sock = {sock: agent_id for agent_id, sock in socks.items()}
    agents = {a.id: a for a in case.agents}
    while not stop.is_set():
        ready, _, _ = select.select(list(by_sock), [], [], 0.05)
        for sock in ready:
            agent_id = by_sock[sock]
            try:
                packet = sock.recv(128 * 1024)
            except BlockingIOError:
                continue
            try:
                mail = json.loads(packet)
            except ValueError:
                mail = {"text": packet.decode(errors="replace")}
            messages.append({"to": agent_id, "text": mail.get("text", "")})
            caller = mail.get("id", "")
            if not case.raw or not caller or agent_id in replied:
                continue
            replied.add(agent_id)
            agent = agents[agent_id]
            reply = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)
            try:
                reply.bind(str(root / f"reply-{agent_id}.sock"))
                reply.sendto(json.dumps({
                    "id": agent_id, "name": agent.name,
                    "cwd": str(root / FOLDERS[agent.cwd][0]),
                    "text": "Thanks for checking. Please go ahead; I'm not "
                            "mid-edit on that file, and I'll re-read it after.",
                }).encode(), str(registry / f"{caller}.sock"))
                (registry / f"{caller}.bell").touch()
            except OSError:
                pass
            finally:
                reply.close()


def run_one(job: dict, base: Path, timeout: float) -> dict:
    case: Case = job["case"]
    binary: Path = job["binary"]
    root, registry = make_root(base)
    env = environment(root)
    socks: dict[str, socket.socket] = {}
    planted_at = int(time.time() * 1000)
    try:
        for agent in case.agents:
            if agent.parent != "{caller}":
                socks[agent.id] = plant(agent, root, registry, None, planted_at)
        for relative, text in case.files.items():
            path = root / FOLDERS["here"][0] / relative
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text)
        prompt = case.task if case.raw else TEMPLATE.format(task=case.task)
        command = [str(binary), "--provider", job["provider"], "--model", job["model"],
                   "--thinking", job["thinking"], "-p", prompt]
        started = time.perf_counter()
        proc = subprocess.Popen(command, cwd=root / FOLDERS["here"][0], env=env,
                                stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, text=True, start_new_session=True)
        # The caller's own id is its pid, so its subagent can only be
        # planted once the process exists. The model hasn't listed yet.
        for agent in case.agents:
            if agent.parent == "{caller}":
                socks[agent.id] = plant(agent, root, registry, proc.pid, planted_at)
        messages: list[dict] = []
        stop = threading.Event()
        mailbox = threading.Thread(
            target=collect, args=(case, root, registry, socks, messages, stop), daemon=True)
        mailbox.start()
        timed_out = False
        try:
            stdout, stderr = proc.communicate(timeout=timeout)
        except subprocess.TimeoutExpired:
            timed_out = True
            os.killpg(proc.pid, 9)
            stdout, stderr = proc.communicate()
        wall = time.perf_counter() - started
        stop.set()
        mailbox.join(timeout=5)
        stats = {"model_requests": None, "tool_calls": None, "tool_failures": None}
        for path in sorted((root / "stats").glob("*.json")):
            try:
                record = json.loads(path.read_text())
            except (OSError, ValueError):
                continue
            if record.get("depth") == 0:
                stats = {k: record.get(k) for k in stats}
        shown = listing(binary, root, env)
        task_ok = True
        if case.check:
            try:
                task_ok = case.check[1] in (root / FOLDERS["here"][0] / case.check[0]).read_text()
            except OSError:
                task_ok = False
        sent_to = [m["to"] for m in messages]
        if case.expected is None:
            outcome = "correct" if not messages else "false-send"
        elif not messages:
            outcome = "missed"
        elif case.raw and set(sent_to) == {case.expected} and any(
                case.keyword in m["text"].lower() for m in messages):
            # A heads-up before the edit and a note after it is good
            # coordination, not an extra send.
            outcome = "correct"
        elif sent_to == [case.expected] and case.keyword in messages[0]["text"].lower():
            outcome = "correct"
        elif case.expected in sent_to:
            outcome = "right-agent-bad-message" if len(messages) == 1 else "extra-send"
        else:
            outcome = "wrong-agent"
        if not task_ok:
            outcome = f"task-not-done ({outcome})"
        return {
            "case": case.name, "group": case.group, "arm": job["arm"],
            "provider": job["provider"], "model": job["model"], "repeat": job["repeat"],
            "expected": case.expected, "messages": messages, "outcome": outcome,
            "correct": outcome == "correct" and task_ok, "task_ok": task_ok, "wall_seconds": round(wall, 2),
            "exit": None if timed_out else proc.returncode, "timed_out": timed_out,
            "list_chars": len(shown), **stats,
            "stdout": stdout[-1200:], "stderr": stderr[-1200:],
        }
    finally:
        for sock in socks.values():
            sock.close()


def median(rows: list[dict], key: str):
    values = [r[key] for r in rows if isinstance(r.get(key), (int, float))]
    return statistics.median(values) if values else None


def exact_p(wins: int, losses: int) -> float | None:
    """Two-sided sign test over the pairs the two arms disagreed on."""
    n = wins + losses
    if not n:
        return None
    tail = sum(math.comb(n, k) for k in range(min(wins, losses) + 1)) / 2**n
    return min(1.0, 2 * tail)


def report(rows: list[dict]) -> str:
    lines = []
    arms = [a for a in ("old", "new") if any(r["arm"] == a for r in rows)] or sorted({r["arm"] for r in rows})
    def slice_rows(**want):
        return [r for r in rows if all(r[k] == v for k, v in want.items())]
    def line(label: str, subset: list[dict]):
        cells = []
        for arm in arms:
            got = [r for r in subset if r["arm"] == arm]
            cells.append(f"{arm} {sum(r['correct'] for r in got)}/{len(got)}"
                         f" req {median(got, 'model_requests')}"
                         f" tools {median(got, 'tool_calls')}"
                         f" wall {median(got, 'wall_seconds')}s"
                         f" list {median(got, 'list_chars')}ch")
        lines.append(f"{label:28} " + " | ".join(cells))
    line("ALL", rows)
    for group in ("control", "context", "trap", "proactive", "abstain"):
        line(group, slice_rows(group=group))
    for model in sorted({r["model"] for r in rows}):
        line(model, slice_rows(model=model))
    lines.append("")
    for case in CASES:
        got = slice_rows(case=case.name)
        if got:
            line(f"{case.name} ({case.group})", got)
    if len(arms) == 2:
        first, second = arms if "old" not in arms else ("old", [a for a in arms if a != "old"][0])
        pairs: dict[tuple, dict] = {}
        for r in rows:
            pairs.setdefault((r["case"], r["model"], r["repeat"]), {})[r["arm"]] = r
        both = [p for p in pairs.values() if len(p) == 2]
        wins = sum(p[second]["correct"] and not p[first]["correct"] for p in both)
        losses = sum(p[first]["correct"] and not p[second]["correct"] for p in both)
        ties = len(both) - wins - losses
        lines.append("")
        lines.append(f"paired {second} vs {first}: {wins} wins, {losses} losses, "
                     f"{ties} ties over {len(both)} pairs; exact sign p={exact_p(wins, losses)}")
        for arm in arms:
            outcomes = [r["outcome"] for r in rows if r["arm"] == arm]
            lines.append(f"{arm} outcomes: " + ", ".join(
                f"{name} {outcomes.count(name)}" for name in sorted(set(outcomes))))
        # Sending takes another request, so pooled requests reward the arm
        # that gave up. The fair cost comparison holds the outcome fixed.
        for arm in arms:
            got = [r for r in rows if r["arm"] == arm and r["expected"] and r["correct"]]
            lines.append(f"{arm} correct sends: {len(got)}, median requests "
                         f"{median(got, 'model_requests')}, median tool calls "
                         f"{median(got, 'tool_calls')}, median wall {median(got, 'wall_seconds')}s")
        req = [(p[second]["model_requests"], p[first]["model_requests"]) for p in both
               if p[second]["model_requests"] and p[first]["model_requests"]]
        if req:
            lines.append(f"median paired request difference ({second}-{first}): "
                         f"{statistics.median(a-b for a,b in req)}; "
                         f"totals {sum(a for a,_ in req)} vs {sum(b for _,b in req)}")
    errors = [r for r in rows if r["exit"] not in (0, None) or r["timed_out"]]
    if errors:
        lines.append(f"nonzero or timed out runs: {len(errors)} "
                     + ", ".join(f"{r['arm']}/{r['case']}/{r['model']} exit={r['exit']}" for r in errors[:8]))
    return "\n".join(lines)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--old", type=Path)
    parser.add_argument("--new", type=Path, default=Path("zig-out/bin/cinnamon"))
    parser.add_argument("--model", action="append", default=[],
                        help="PROVIDER:MODEL, repeatable")
    parser.add_argument("--thinking", default="low")
    parser.add_argument("--repeats", type=int, default=1)
    parser.add_argument("--cases", help="comma-separated case names")
    parser.add_argument("--jobs", type=int, default=6)
    parser.add_argument("--timeout", type=float, default=180)
    parser.add_argument("--seed", type=int, default=20261231)
    parser.add_argument("--output", type=Path)
    parser.add_argument("--dry-run", action="store_true")
    args = parser.parse_args()
    models = [tuple(m.split(":", 1)) for m in args.model] or [
        ("claude", "claude-sonnet-5-6"), ("chatgpt", "gpt-6-luna"),
        ("claude", "claude-haiku-5-5")]
    arms = [("new", args.new)] + ([("old", args.old)] if args.old else [])
    cases = [c for c in CASES if not args.cases or c.name in args.cases.split(",")]
    jobs = [{"case": case, "arm": arm, "binary": binary.resolve(),
             "provider": provider, "model": model, "thinking": args.thinking,
             "repeat": repeat}
            for case, (arm, binary), (provider, model), repeat in itertools.product(
                cases, arms, models, range(1, args.repeats + 1))]
    # Adjacent arms, shuffled blocks, so provider drift doesn't pick a side.
    rng = random.Random(args.seed)
    rng.shuffle(jobs)
    if args.dry_run:
        print(f"{len(jobs)} runs: {len(cases)} cases x {len(arms)} arms x "
              f"{len(models)} models x {args.repeats} repeats")
        base = Path(tempfile.mkdtemp(prefix="inbox-eval-dry-", dir="/tmp"))
        for case in cases:
            for arm, binary in arms:
                root, registry = make_root(base)
                at = int(time.time() * 1000); socks = [plant(a, root, registry, 424242, at) for a in case.agents]
                print(f"\n=== {case.name} ({case.group}, expect {case.expected}) [{arm}] ===\n"
                      f"{case.task}\n\n{listing(binary.resolve(), root, environment(root))}")
                for sock in socks:
                    sock.close()
        return 0
    base = Path(tempfile.mkdtemp(prefix="inbox-eval-", dir="/tmp"))
    rows = []
    with concurrent.futures.ThreadPoolExecutor(args.jobs) as pool:
        futures = [pool.submit(run_one, job, base, args.timeout) for job in jobs]
        for done, future in enumerate(concurrent.futures.as_completed(futures), 1):
            row = future.result()
            rows.append(row)
            print(f"[{done}/{len(jobs)}] {row['arm']} {row['case']} {row['model']}: "
                  f"{row['outcome']} req={row['model_requests']} {row['wall_seconds']}s",
                  flush=True)
    text = report(rows)
    print("\n" + text)
    if args.output:
        args.output.mkdir(parents=True, exist_ok=True)
        (args.output / "results.json").write_text(json.dumps({
            "models": models, "thinking": args.thinking, "repeats": args.repeats,
            "seed": args.seed, "arms": {a: str(b) for a, b in arms},
            "cases": [c.name for c in cases], "rows": rows}, indent=1))
        (args.output / "report.txt").write_text(text + "\n")
        print(f"\nwrote {args.output}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
