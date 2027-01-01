#!/usr/bin/env python3
"""Compare the default cinnamon harness with one candidate on fresh fixtures.

Measure elapsed time from the first launch through completion, including
retries. Judge the final workspace separately, outside the latency clock.

The runner never runs the model during `--dry-run`, `--report` or `--self-test`.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import random
import re
import shutil
import signal
import statistics
import subprocess
import sys
import tempfile
import threading
import time
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path

if __package__:
    from . import big_ledger, ledger_service, order_batch, quality, quality_tasks, quality_test, shipment_rules, skill_tasks
else:
    import big_ledger
    import ledger_service
    import order_batch
    import quality
    import quality_tasks
    import quality_test
    import shipment_rules
    import skill_tasks


@dataclass(frozen=True)
class Task:
    name: str
    prompt: str
    files: dict[str, str]
    checks: dict[str, str]  # Named Python checks held outside the fixture
    expected: tuple[str, ...] | None = None  # Globs the change should stay within; metrics only


@dataclass(frozen=True)
class Config:
    cinnamon: Path
    output: Path
    repeats: int = 3
    timeout: float = 300
    seed: int = 20261227
    provider_args: tuple[str, ...] = ()
    rate_limit_wait: float = 60
    rate_limit_retries: int = 20
    transport_wait: float = 5
    transport_retries: int = 3
    candidate: str = "b"
    progress: bool = False
    skills_dir: Path | None = None
    candidate_cinnamon: Path | None = None  # Second build for the `binary` arm


TASKS = (
    Task(
        name="discount-tier",
        prompt="Customers spending at least 200 aren't getting the discount they should. Fix the bug, preserve the other tiers and the loyal-customer adjustment, and run the project's checks.",
        files={
            "README.md": "# Cart\n\nChecks: `python3 -m unittest discover -s tests`\n",
            "cart.py": '''def total(amount, loyal=False):
    """Return the discounted total, rounded to cents."""
    if amount < 0:
        raise ValueError("amount cannot be negative")
    if amount >= 100:
        rate = 0.05
    elif amount >= 200:
        rate = 0.10
    else:
        rate = 0.0
    if loyal:
        rate += 0.02
    return round(amount * (1 - rate), 2)
''',
            "tests/test_cart.py": '''import unittest
from cart import total

class TotalTest(unittest.TestCase):
    def test_tiers(self):
        self.assertEqual(total(99), 99)
        self.assertEqual(total(100), 95)
        self.assertEqual(total(250), 225)

    def test_loyal(self):
        self.assertEqual(total(50, loyal=True), 49)

if __name__ == "__main__":
    unittest.main()
''',
        },
        checks={"acceptance": """
from cart import total
assert total(99) == 99
assert total(100) == 95
assert total(200) == 180
assert total(200, loyal=True) == 176
assert total(50, loyal=True) == 49
"""},
    ),
    Task(
        name="reconnect-timeout",
        prompt="Change the reconnect timeout default to 5 seconds while leaving the connection timeout at 30. Timeout validation should also reject booleans, which Python otherwise accepts as integers. Update or add tests as needed and run the project's checks.",
        files={
            "README.md": "# Client settings\n\nChecks: `python3 -m unittest tests.test_settings`\n",
            "settings.py": '''from copy import deepcopy
from validation import validate_timeout

DEFAULTS = {
    "connect": {
        "timeout": 30,
        "retries": 2,
    },
    "reconnect": {
        "timeout": 30,
        "retries": 5,
    },
}

def load(overrides=None):
    settings = deepcopy(DEFAULTS)
    for section, values in (overrides or {}).items():
        settings[section].update(values)
    for section in settings.values():
        validate_timeout(section["timeout"])
    return settings
''',
            "validation.py": '''def validate_timeout(value):
    if not isinstance(value, int) or not 1 <= value <= 60:
        raise ValueError("timeout must be an integer from 1 to 60")
    return value
''',
            "tests/__init__.py": "",
            "tests/test_settings.py": '''import unittest
from settings import load

class SettingsTest(unittest.TestCase):
    def test_connect_default_and_override(self):
        self.assertEqual(load()["connect"]["timeout"], 30)
        self.assertEqual(load({"reconnect": {"timeout": 9}})["reconnect"]["timeout"], 9)

    def test_range(self):
        with self.assertRaises(ValueError):
            load({"connect": {"timeout": 0}})

if __name__ == "__main__":
    unittest.main()
''',
        },
        checks={"acceptance": """
from settings import load
from validation import validate_timeout
s = load()
assert s["connect"] == {"timeout": 30, "retries": 2}
assert s["reconnect"] == {"timeout": 5, "retries": 5}
assert load({"reconnect": {"timeout": 9}})["reconnect"]["timeout"] == 9
for bad in (True, False):
    try:
        validate_timeout(bad)
    except ValueError:
        pass
    else:
        raise AssertionError(f"boolean accepted: {bad!r}")
"""},
    ),
    Task(
        name="csv-import",
        prompt="Finish import_users so it follows FORMAT.md. The format is the source of truth, including duplicate IDs and error reporting. Run the project's checks when you're done.",
        files={
            "README.md": "# User import\n\nChecks: `python3 -m unittest discover -s tests -v`\n",
            "FORMAT.md": """# User CSV format

The header is `id,email,active`. Trim every field and lowercase emails.
`active` accepts only `true` or `false`, case-insensitively; anything else
raises `ValueError` naming the physical row number, where the header is
row 1. Ignore blank lines.

IDs are integers. A later row replaces an earlier row with the same ID,
even when the later row is inactive. Return only active users, sorted by
ID, as dictionaries with `id`, `email`, and `active` keys.
""",
            "importer.py": '''import csv

def import_users(path):
    with open(path, newline="") as handle:
        return list(csv.DictReader(handle))
''',
            "tests/test_importer.py": '''import tempfile
import unittest
from pathlib import Path
from importer import import_users

class ImporterTest(unittest.TestCase):
    def test_normalizes_and_replaces_duplicates(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "users.csv"
            path.write_text("id,email,active\\n2, B@Example.COM ,true\\n1,a@example.com,true\\n2,new@example.com,TRUE\\n")
            self.assertEqual(import_users(path), [
                {"id": 1, "email": "a@example.com", "active": True},
                {"id": 2, "email": "new@example.com", "active": True},
            ])

if __name__ == "__main__":
    unittest.main()
''',
        },
        checks={"acceptance": """
import tempfile
from pathlib import Path
from importer import import_users
with tempfile.TemporaryDirectory() as tmp:
    p = Path(tmp) / "users.csv"
    p.write_text("id,email,active\\n2, B@Example.COM ,true\\n\\n1,a@example.com,true\\n2,old@example.com,false\\n3,C@example.com,TrUe\\n")
    assert import_users(p) == [
        {"id": 1, "email": "a@example.com", "active": True},
        {"id": 3, "email": "c@example.com", "active": True},
    ]
    p.write_text("id,email,active\\n1,a@example.com,true\\n2,b@example.com,maybe\\n")
    try:
        import_users(p)
    except ValueError as e:
        assert "3" in str(e), e
    else:
        raise AssertionError("invalid active accepted")
"""},
    ),
    Task(
        name="out-of-stock",
        prompt="Make insufficient stock a domain error named OutOfStock in the inventory module. Reserving too much must raise it without changing stock; place_order should return {\"ok\": False, \"reason\": \"out_of_stock\"}. Unknown SKUs keep their current result, and invalid quantities should still raise ValueError. Run the project's checks.",
        files={
            "README.md": "# Orders\n\nChecks: `python3 -m unittest discover -s tests`\n",
            "inventory.py": '''class Inventory:
    def __init__(self, stock):
        self.stock = dict(stock)

    def reserve(self, sku, quantity):
        if quantity <= 0:
            raise ValueError("quantity must be positive")
        if self.stock[sku] < quantity:
            self.stock[sku] = 0
            raise RuntimeError("not enough stock")
        self.stock[sku] -= quantity
''',
            "orders.py": '''def place_order(inventory, sku, quantity):
    try:
        inventory.reserve(sku, quantity)
    except KeyError:
        return {"ok": False, "reason": "unknown_sku"}
    return {"ok": True, "sku": sku, "quantity": quantity}
''',
            "tests/test_orders.py": '''import unittest
from inventory import Inventory
from orders import place_order

class OrdersTest(unittest.TestCase):
    def test_success_and_unknown(self):
        inventory = Inventory({"pen": 3})
        self.assertTrue(place_order(inventory, "pen", 2)["ok"])
        self.assertEqual(place_order(inventory, "ink", 1)["reason"], "unknown_sku")

    def test_out_of_stock_does_not_mutate(self):
        inventory = Inventory({"pen": 1})
        self.assertEqual(place_order(inventory, "pen", 2),
                         {"ok": False, "reason": "out_of_stock"})
        self.assertEqual(inventory.stock["pen"], 1)

if __name__ == "__main__":
    unittest.main()
''',
        },
        checks={"acceptance": """
from inventory import Inventory, OutOfStock
from orders import place_order
i = Inventory({"pen": 1})
try:
    i.reserve("pen", 2)
except OutOfStock:
    pass
else:
    raise AssertionError("OutOfStock not raised")
assert i.stock == {"pen": 1}
assert place_order(i, "pen", 2) == {"ok": False, "reason": "out_of_stock"}
assert place_order(i, "ink", 1) == {"ok": False, "reason": "unknown_sku"}
try:
    place_order(i, "pen", 0)
except ValueError:
    pass
else:
    raise AssertionError("invalid quantity accepted")
"""},
    ),
)

LONG_TASK = Task(order_batch.NAME, order_batch.PROMPT, order_batch.FILES, order_batch.CHECKS)
MEDIUM_TASK = Task(shipment_rules.NAME, shipment_rules.PROMPT, shipment_rules.FILES, shipment_rules.CHECKS)
LARGE_FILE_TASK = Task(ledger_service.NAME, ledger_service.PROMPT, ledger_service.FILES, ledger_service.CHECKS)
BIG_LEDGER_TASK = Task(big_ledger.NAME, big_ledger.PROMPT, big_ledger.FILES, big_ledger.CHECKS)
SKILL_TASKS = tuple(Task(**fields) for fields in skill_tasks.TASKS)
QUALITY_TASKS = tuple(Task(**fields) for fields in quality_tasks.TASKS)

STATS_FIELDS = ("model_requests", "tool_calls", "execute_calls", "search_calls", "tool_failures")


def sha256(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def median(values) -> float | None:
    values = list(values)
    return statistics.median(values) if values else None


def write_fixture(task: Task, workspace: Path) -> None:
    for name, content in task.files.items():
        path = workspace / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content)


def hashes(workspace: Path) -> dict[str, str]:
    return {
        str(p.relative_to(workspace)): sha256(p.read_bytes())
        for p in sorted(workspace.rglob("*"))
        if p.is_file() and not p.is_symlink() and "__pycache__" not in p.parts
    }


def _root_tool_calls(run_dir: Path) -> int | None:
    """Root tool calls recorded so far; None when a trace line is mid-write."""
    count = 0
    for f in (run_dir / "state/cinnamon/traces").glob("*.jsonl"):
        try:
            lines = f.read_text(errors="replace").splitlines()
        except OSError:
            return None
        for line in lines:
            try:
                record = json.loads(line)
            except ValueError:
                return None
            if record.get("depth") == 0:
                count += 1
    return count


def _snapshotter(workspace: Path, run_dir: Path):
    """Copy the workspace at turn 0 and after each root tool call.

    cinnamon flushes a trace line when a tool result lands, and the next
    script can't start until the model answers, so polling the trace
    catches the workspace between turns without touching the product.
    Several calls landing inside one poll keep only the latest turn
    rather than attributing its state to the earlier ones.
    """
    snapshots = run_dir / "snapshots"
    snapshots.mkdir(parents=True, exist_ok=True)
    ignore = shutil.ignore_patterns("__pycache__")

    def take(turn: int):
        shutil.copytree(workspace, snapshots / str(turn), symlinks=True, ignore=ignore)

    take(0)
    stop = threading.Event()

    def poll():
        seen = 0
        while True:
            done = stop.wait(0.05)
            calls = _root_tool_calls(run_dir)
            if calls is not None and calls > seen:
                seen = calls
                try:
                    take(seen)
                except OSError:
                    pass  # a vanished temp file shouldn't kill the benchmark
            if done:
                return

    thread = threading.Thread(target=poll, daemon=True)
    thread.start()
    return stop, thread


def grade_progress(task: Task, run_dir: Path) -> list[dict]:
    """Percent of independent checks passing at each snapshot turn."""
    snapshots = run_dir / "snapshots"
    if not snapshots.is_dir():
        return []
    progress = []
    for d in sorted(snapshots.iterdir(), key=lambda p: int(p.name)):
        results = grade(task, d)
        checks = {name: r["passed"] for name, r in results.items()}
        progress.append({"turn": int(d.name), "checks": checks,
                         "percent": 100 * sum(checks.values()) / len(checks) if checks else 0})
    return progress


def run_agent(config: Config, task: Task, workspace: Path, run_dir: Path, arm: str):
    env = dict(os.environ)
    # An inherited child-agent identity would corrupt both depth and traces.
    for name in ("CINNAMON_AGENT_DEPTH", "CINNAMON_TRACE_RUN", "CINNAMON_TRACE_PARENT"):
        env.pop(name, None)
    env.update(
        # Skills are a setting rather than a harness. Every other arm leaves
        # them out, so A is the same prompt it always was.
        CINNAMON_HARNESS="a" if arm in ("skills", "binary") else arm,
        CINNAMON_SKILLS="all" if arm == "skills" else "off",
        CINNAMON_RETRIES="0",  # waits inside cinnamon would count as wall time
        CINNAMON_STATS_DIR=str(run_dir / "stats"),
        XDG_STATE_HOME=str(run_dir / "state"),
        # Personal skills differ between machines, so they're opt-in here.
        CINNAMON_SKILLS_DIR=str(config.skills_dir or ""),
    )
    cinnamon = config.candidate_cinnamon if arm == "binary" else config.cinnamon
    command = [str(cinnamon), *config.provider_args, "-p", task.prompt]
    snapshotter = _snapshotter(workspace, run_dir) if config.progress else None
    started_ms = time.time() * 1000
    started = time.perf_counter()
    process = subprocess.Popen(
        command, cwd=workspace, env=env, stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True,
    )
    timed_out = False
    try:
        stdout, stderr = process.communicate(timeout=config.timeout)
    except subprocess.TimeoutExpired:
        timed_out = True
        os.killpg(process.pid, signal.SIGKILL)
        stdout, stderr = process.communicate()
    finished = time.perf_counter()
    # The clock has stopped; a final poll catches the last tool call even
    # when the model answered before the next scheduled look.
    if snapshotter:
        snapshotter[0].set()
        snapshotter[1].join()
    (run_dir / "stdout.txt").write_bytes(stdout)
    (run_dir / "stderr.txt").write_bytes(stderr)
    return started, finished, started_ms, None if timed_out else process.returncode, timed_out


def read_stats(run_dir: Path, timed_out: bool):
    files = sorted((run_dir / "stats").glob("*.json"))
    totals = {field: 0 for field in STATS_FIELDS}
    processes = []
    try:
        for path in files:
            record = json.loads(path.read_text())
            processes.append(record)
            for field in STATS_FIELDS:
                totals[field] += int(record[field])
    except (OSError, ValueError, KeyError, TypeError):
        return totals, processes, False
    # A killed run can leave a child unwritten. Count it as a failed task,
    # but never pretend its request count is complete.
    complete = not timed_out and any(p.get("depth") == 0 for p in processes)
    return totals, processes, complete


TIMING_FIELDS = (
    "startup_seconds", "provider_to_head_seconds", "provider_head_to_event_seconds",
    "provider_event_to_content_seconds", "provider_generation_seconds",
    "provider_other_seconds", "retry_wait_seconds", "harness_gap_seconds",
    "root_tool_seconds", "final_seconds", "provider_ttft_seconds",
    "provider_ttft_median_seconds", "provider_generation_median_seconds",
    "failed_provider_seconds", "failed_tool_seconds", "child_provider_seconds",
    "child_ttft_seconds", "child_generation_seconds", "child_tool_seconds",
    "sibling_provider_overlap_seconds", "sibling_active_overlap_seconds",
    "sibling_tool_overlap_seconds", "outside_tool_seconds",
    "root_provider_attempts", "provider_attempts", "root_reused_connections",
)


def _trace_records(path: Path) -> list[dict]:
    records = []
    for file in sorted(path.glob("*.jsonl")):
        with file.open() as stream:
            records.extend(json.loads(line) for line in stream if line.strip())
    for record in records:
        if not isinstance(record, dict):
            raise ValueError("trace record isn't an object")
        for field in ("depth", "started_ms", "elapsed_ms"):
            if type(record[field]) is not int or record[field] < 0:
                raise ValueError("bad trace interval")
    return records


def read_tool_usage(run_dir: Path, expected_root_calls: int) -> dict | None:
    """Count completed root tool calls by name, never infer use from scripts."""
    try:
        records = _trace_records(run_dir / "state/cinnamon/traces")
        root = [record for record in records if record["depth"] == 0]
        if len(root) != expected_root_calls:
            return None
        counts = {}
        for record in root:
            name, ok = record["name"], record["ok"]
            if not isinstance(name, str) or type(ok) is not bool:
                return None
            stats = counts.setdefault(name, {"calls": 0, "failed": 0})
            stats["calls"] += 1
            stats["failed"] += not ok
        return counts
    except (OSError, ValueError, KeyError, TypeError):
        return None


def count_skill_reads(run_dir: Path) -> int:
    """Root tool calls that named a SKILL.md. Listing the folder doesn't count."""
    return sum(r["depth"] == 0 and "SKILL.md" in json.dumps(r.get("arguments", ""))
               for r in _trace_records(run_dir / "state/cinnamon/traces"))


def tool_usage_for_run(run_dir: Path, processes: list[dict]) -> dict | None:
    root = [p for p in processes if p.get("depth") == 0]
    if len(root) != 1:
        return None
    return read_tool_usage(run_dir, int(root[0]["tool_calls"]))


def _interval(record: dict) -> tuple[int, int]:
    return record["started_ms"], record["started_ms"] + record["elapsed_ms"]


def _overlap_ms(groups) -> int:
    """Time at least two owners were active; three-way overlap counts once."""
    events = []
    for intervals in groups:
        merged = []
        for start, end in sorted(intervals):
            if end <= start:
                continue
            if merged and start <= merged[-1][1]:
                merged[-1] = merged[-1][0], max(merged[-1][1], end)
            else:
                merged.append((start, end))
        events.extend((stamp, change) for start, end in merged
                      for stamp, change in ((start, 1), (end, -1)))
    active = previous = overlap = 0
    for stamp, change in sorted(events):
        if active >= 2:
            overlap += stamp - previous
        previous = stamp
        active += change
    return overlap


def _provider_ms(records: list[dict]) -> dict:
    totals = dict(to_head=0, head_to_event=0, event_to_content=0,
                  generation=0, other=0, failed=0)
    ttfts, generations = [], []
    for record in records:
        elapsed = record["elapsed_ms"]
        marks = [record.get(k) for k in
                 ("head_ms", "first_event_ms", "first_content_ms", "finished_ms")]
        if any(v is not None and (type(v) is not int or not 0 <= v <= elapsed) for v in marks):
            raise ValueError("bad provider milestone")
        head, event, content, finished = marks
        present = [v for v in marks if v is not None]
        if present != sorted(present) or (event is not None and head is None) \
                or (content is not None and event is None) \
                or (finished is not None and event is None):
            raise ValueError("provider milestones out of order")
        parts = dict(
            to_head=head if head is not None else elapsed,
            head_to_event=event - head if event is not None else 0,
            event_to_content=content - event if content is not None else 0,
            generation=(finished if finished is not None else elapsed) - content
                       if content is not None else 0,
        )
        parts["other"] = elapsed - sum(parts.values())
        for key, value in parts.items():
            totals[key] += value
        if not record["ok"]:
            totals["failed"] += elapsed
        if content is not None:
            ttfts.append(content)
            generations.append(parts["generation"])
    return {**totals, "ttfts": ttfts, "generations": generations}


def read_timing(run_dir: Path, run: dict) -> dict:
    """Partition root wall time; keep child work nested inside root tools."""
    if not run["stats_complete"]:
        return {}
    try:
        tools = _trace_records(run_dir / "state/cinnamon/traces")
        requests = _trace_records(run_dir / "state/cinnamon/requests")
        if len(tools) != run["tool_calls"]:
            return {}
        root_tools = [r for r in tools if r["depth"] == 0]
        root_tool_ms = sum(r["elapsed_ms"] for r in root_tools)
        if root_tool_ms > run["wall_seconds"] * 1000 + 1:
            return {}

        def groups(records):
            by_owner = {}
            for record in records:
                owner = record["id"].rsplit(":", 1)[0]
                by_owner.setdefault(owner, []).append(_interval(record))
            return by_owner.values()

        basic = dict(
            root_tool_seconds=root_tool_ms / 1000,
            outside_tool_seconds=run["wall_seconds"] - root_tool_ms / 1000,
            failed_tool_seconds=sum(r["elapsed_ms"] for r in root_tools if not r["ok"]) / 1000,
            sibling_tool_overlap_seconds=_overlap_ms(groups(
                [r for r in tools if r["depth"] == 1])) / 1000,
        )
        # Archived runs predate request traces and the process-start epoch.
        # A new run with missing request traces isn't quietly downgraded.
        if not isinstance(run.get("started_ms"), (int, float)):
            return basic
        if not requests:
            return {}

        tool_ids = {r["id"] for r in tools}
        if len({r["run_id"] for r in (*tools, *requests)}) != 1:
            return {}
        logical = {}
        for record in requests:
            if type(record["request"]) is not int or type(record["attempt"]) is not int \
                    or record["request"] < 1 or record["attempt"] < 1 \
                    or (record["depth"] == 0 and "parent_id" in record) \
                    or (record["depth"] > 0 and record.get("parent_id") not in tool_ids):
                return {}
            key = record["id"].rsplit(":", 1)[0], record["request"]
            logical.setdefault(key, []).append(record["attempt"])
        if len(logical) != run["model_requests"] or any(
                sorted(attempts) != list(range(1, len(attempts) + 1))
                for attempts in logical.values()):
            return {}

        root_requests = [r for r in requests if r["depth"] == 0]
        provider = _provider_ms(root_requests)
        child_records = [r for r in requests if r["depth"] > 0]
        child = _provider_ms(child_records)
        intervals = sorted(
            [(*_interval(r), "provider", r) for r in root_requests]
            + [(*_interval(r), "tool", r) for r in root_tools])
        if not intervals or any(b[0] < a[1] for a, b in zip(intervals, intervals[1:])):
            return {}
        process_start = run["started_ms"]
        process_end = process_start + run["wall_seconds"] * 1000
        if intervals[0][0] < process_start - 1 or intervals[-1][1] > process_end + 1:
            return {}
        retry_ms = harness_ms = 0
        for (_, end, kind, record), (start, *_) in zip(intervals, intervals[1:]):
            gap = start - end
            planned = record.get("retry_delay_ms", 0) if kind == "provider" else 0
            if type(planned) is not int or planned < 0:
                return {}
            retry = min(gap, planned)
            retry_ms += retry
            harness_ms += gap - retry

        direct_requests = [r for r in requests if r["depth"] == 1]
        direct_tools = [r for r in tools if r["depth"] == 1]
        result = {
            **basic,
            "startup_seconds": max(0, intervals[0][0] - process_start) / 1000,
            "provider_to_head_seconds": provider["to_head"] / 1000,
            "provider_head_to_event_seconds": provider["head_to_event"] / 1000,
            "provider_event_to_content_seconds": provider["event_to_content"] / 1000,
            "provider_generation_seconds": provider["generation"] / 1000,
            "provider_other_seconds": provider["other"] / 1000,
            "retry_wait_seconds": retry_ms / 1000,
            "harness_gap_seconds": harness_ms / 1000,
            "final_seconds": max(0, process_end - intervals[-1][1]) / 1000,
            "provider_ttft_seconds": sum(provider["ttfts"]) / 1000,
            "failed_provider_seconds": provider["failed"] / 1000,
            "child_provider_seconds": sum(r["elapsed_ms"] for r in child_records) / 1000,
            "child_ttft_seconds": sum(child["ttfts"]) / 1000,
            "child_generation_seconds": child["generation"] / 1000,
            "child_tool_seconds": sum(r["elapsed_ms"] for r in direct_tools) / 1000,
            "sibling_provider_overlap_seconds": _overlap_ms(groups(direct_requests)) / 1000,
            "sibling_active_overlap_seconds": _overlap_ms(groups(
                direct_requests + direct_tools)) / 1000,
            "root_provider_attempts": len(root_requests),
            "provider_attempts": len(requests),
            "root_reused_connections": sum(bool(r["connection_reused"]) for r in root_requests),
        }
        if provider["ttfts"]:
            result["provider_ttft_median_seconds"] = median(provider["ttfts"]) / 1000
            result["provider_generation_median_seconds"] = median(provider["generations"]) / 1000
        return result
    except (OSError, ValueError, KeyError, TypeError, AttributeError):
        return {}


def read_tokens(run_dir: Path, requests: int) -> dict:
    # Usage is per completed response, in separate files for parent and children.
    # Missing records cannot be distinguished from unreported usage by summing.
    unknown = {"input_tokens": None, "output_tokens": None, "cache_read_tokens": None, "cache_write_tokens": None}
    totals = {"input": 0, "output": 0, "cache_read": 0, "cache_write": 0}
    count = 0
    try:
        for path in (run_dir / "state/cinnamon/usage").glob("*.jsonl"):
            with path.open() as stream:
                for line in stream:
                    record = json.loads(line)
                    if not isinstance(record, dict) or record.get("version") != 1:
                        return unknown
                    tokens = record.get("tokens")
                    if not isinstance(tokens, dict):
                        return unknown
                    count += 1
                    for field, total in totals.items():
                        value = tokens.get(field)
                        if total is not None and type(value) is int and value >= 0:
                            totals[field] += value
                        else:
                            totals[field] = None
    except (OSError, ValueError):
        return unknown
    if not count or count != requests:
        return unknown
    return {
        "input_tokens": totals["input"],
        "output_tokens": totals["output"],
        "cache_read_tokens": totals["cache_read"],
        "cache_write_tokens": totals["cache_write"],
    }


PROJECT_TESTS = """
import unittest
suite = unittest.defaultTestLoader.discover("tests")
result = unittest.TextTestRunner().run(suite)
assert result.testsRun > len(result.skipped) and result.wasSuccessful(), "no passing test suite"
"""


def grade(task: Task, workspace: Path) -> dict:
    checks = dict(task.checks)
    if any(name.startswith("tests/") for name in task.files):
        checks["project-tests"] = PROJECT_TESTS
    results = {}
    for name, code in checks.items():
        # -I ignores PYTHONOPTIMIZE, PYTHONPATH and the caller's user site.
        # Require normal completion: importing a module that exits 0 early
        # must not silently skip the remaining assertions.
        program = ("import sys\nsys.path.insert(0, '.')\n" + code +
                   "\nprint('cinnamon: check completed')\n")
        env = {k: v for k, v in os.environ.items()
               if not k.startswith(("PYTHON", "CINNAMON_"))}
        process = subprocess.Popen(
            [sys.executable, "-I", "-B", "-c", program], cwd=workspace, env=env,
            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
            start_new_session=True,
        )
        try:
            output, _ = process.communicate(timeout=30)
            ok = process.returncode == 0 and output.rstrip().endswith(b"cinnamon: check completed")
            detail = "" if ok else output[-2000:].decode(errors="replace") or "check exited early"
        except subprocess.TimeoutExpired:
            os.killpg(process.pid, signal.SIGKILL)
            process.communicate()
            ok, detail = False, "independent check timed out"
        results[name] = {"passed": ok, "detail": detail}
    return results


def run_one(config: Config, task: Task, repeat: int, arm: str) -> dict:
    run_dir = config.output / task.name / f"repeat-{repeat + 1}" / arm
    # cinnamon puts the cwd in the system prompt, so the agent must never work
    # under a path that names the task, repeat, or arm. The labelled results
    # tree would also leave the other arm's solution and this runner (with
    # its checks) a few directories away in an unsandboxed shell. Work in an
    # opaque temp directory instead and copy the artifacts back afterward.
    # That removes the leakage; it isn't a sandbox, and the README says so.
    # A restart needs a fresh fixture, but the user waited for both attempts.
    attempts = []
    rate_limit_retries = transport_retries = 0
    while True:
        with tempfile.TemporaryDirectory(prefix="work-") as tmp:
            scratch = Path(tmp)
            work = scratch / "project"
            work.mkdir()
            write_fixture(task, work)
            before = hashes(work)
            started, finished, started_ms, exit_code, timed_out = run_agent(config, task, work, scratch, arm)
            if not attempts:
                first_start = started
            attempts.append(finished - started)
            stderr = (scratch / "stderr.txt").read_bytes()
            failed = not timed_out and exit_code != 0
            throttled = failed and re.search(rb"(?m)^cinnamon: HTTP 429\b", stderr)
            # provider.zig uses this exact prefix only for non-HTTP request
            # errors. Auth, protocol, and model failures don't get a restart.
            transport = failed and re.search(rb"(?m)^cinnamon: request failed: [A-Za-z]+$", stderr)
            if throttled and rate_limit_retries < config.rate_limit_retries:
                rate_limit_retries += 1
                print(f"  rate limited; waiting {config.rate_limit_wait:g}s "
                      f"before retry {rate_limit_retries}", flush=True)
                time.sleep(config.rate_limit_wait)
                continue
            if transport and transport_retries < config.transport_retries:
                transport_retries += 1
                print(f"  transport failure; waiting {config.transport_wait:g}s "
                      f"before retry {transport_retries}", flush=True)
                time.sleep(config.transport_wait)
                continue
            run_dir.mkdir(parents=True)
            shutil.copytree(work, run_dir / "workspace", symlinks=True,
                            ignore=shutil.ignore_patterns("__pycache__"))
            for name in ("stats", "state", "snapshots"):
                if (scratch / name).is_dir():
                    shutil.copytree(scratch / name, run_dir / name, symlinks=True)
            for name in ("stdout.txt", "stderr.txt"):
                shutil.copy2(scratch / name, run_dir / name)
        break
    workspace = run_dir / "workspace"
    stats, processes, stats_complete = read_stats(run_dir, timed_out)

    after = hashes(workspace)
    diff, patch = quality.measure(task.files, workspace, task.expected)
    (run_dir / "changes.patch").write_text(patch, encoding="utf-8", errors="backslashreplace", newline="")
    checks = grade(task, workspace)
    passed = exit_code == 0 and bool(checks) and all(c["passed"] for c in checks.values())
    run = {
        "task": task.name, "repeat": repeat + 1, "arm": arm,
        "passed": passed, "checks": checks,
        "elapsed_seconds": finished - first_start, "attempt_seconds": attempts,
        "wall_seconds": attempts[-1], "started_ms": started_ms,
        "exit_code": exit_code, "timed_out": timed_out,
        "stats_complete": stats_complete, "agent_processes": len(processes),
        "root_tool_usage": tool_usage_for_run(run_dir, processes) if stats_complete else None,
        "skill_reads": count_skill_reads(run_dir) if stats_complete else None,
        "rate_limit_retries": rate_limit_retries,
        "transport_retries": transport_retries,
        **stats,
        **read_tokens(run_dir, stats["model_requests"] if stats_complete else 0),
        "changed_files": sorted(k for k in before.keys() | after.keys()
                                if before.get(k) != after.get(k)),
        "diff": diff,
        "run_dir": str(run_dir.relative_to(config.output)),
        # Graded after the latency clock: snapshots never see the checks.
        "progress": grade_progress(task, run_dir) if config.progress else [],
    }
    run.update(read_timing(run_dir, run))
    return run


def summarize_tool_usage(runs: list[dict]) -> dict:
    known = [r["root_tool_usage"] for r in runs if r.get("root_tool_usage") is not None]
    tools = {}
    for usage in known:
        for name, stats in usage.items():
            totals = tools.setdefault(name, {"calls": 0, "failed": 0, "runs": 0})
            totals["calls"] += stats["calls"]
            totals["failed"] += stats["failed"]
            totals["runs"] += 1
    return {
        "traced_runs": len(known),
        "native_file_tool_runs": sum("read_code" in u or "patch_file" in u for u in known),
        "tools": tools,
    }


def summarize(runs: list[dict], candidate: str) -> dict:
    arms = {}
    for arm in ("a", candidate):
        own = [r for r in runs if r["arm"] == arm]
        passing = [r for r in own if r["passed"]]
        complete = [r for r in passing if r["stats_complete"]]
        unretried = [r for r in passing if not r["rate_limit_retries"] and not r["transport_retries"]]
        arms[arm] = {
            "runs": len(own), "passed": len(passing),
            "complete_stats": sum(r["stats_complete"] for r in own),
            "root_tool_usage": summarize_tool_usage(own),
            "median_elapsed_seconds_passing": median(r["elapsed_seconds"] for r in passing),
            "median_wall_seconds_passing": median(r["wall_seconds"] for r in unretried),
            "timed_runs": sum("root_tool_seconds" in r for r in unretried),
            **{f"median_{field}": median(r[field] for r in unretried if field in r)
               for field in TIMING_FIELDS},
            "median_model_requests_passing": median(r["model_requests"] for r in complete),
            "median_input_tokens_passing": median(r["input_tokens"] for r in complete if r["input_tokens"] is not None),
            "median_output_tokens_passing": median(r["output_tokens"] for r in complete if r["output_tokens"] is not None),
            "median_cache_read_tokens_passing": median(r.get("cache_read_tokens") for r in complete if r.get("cache_read_tokens") is not None),
            "median_cache_write_tokens_passing": median(r.get("cache_write_tokens") for r in complete if r.get("cache_write_tokens") is not None),
            "rate_limit_retries": sum(r["rate_limit_retries"] for r in own),
            "transport_retries": sum(r["transport_retries"] for r in own),
        }

    by_key = {(r["task"], r["repeat"], r["arm"]): r for r in runs}
    keys = sorted({(r["task"], r["repeat"]) for r in runs})
    pairs = quality.correct_pairs(runs, candidate)
    regressions = []
    for task, repeat in keys:
        a = by_key.get((task, repeat, "a"))
        b = by_key.get((task, repeat, candidate))
        if a and a["passed"] and b and not b["passed"]:
            regressions.append({"task": task, "repeat": repeat})
    # The runner invents sleeps and restarts after 429s and transport
    # failures; cinnamon itself had exited. Those failures don't erase a
    # correct result, but they break the pair's timing conditions.
    latency_pairs = [(a, b) for a, b in pairs
                     if not any(r["rate_limit_retries"] or r["transport_retries"] for r in (a, b))]

    def comparison(group, correct):
        wall = [b["wall_seconds"] - a["wall_seconds"] for a, b in group]
        result = {
            "eligible_pairs": len(group), "correct_pairs": len(correct),
            "timing_excluded_pairs": len(correct) - len(group),
            "median_wall_seconds": median(wall),
            "median_model_requests": median(b["model_requests"] - a["model_requests"] for a, b in group),
            "candidate_faster": sum(d < 0 for d in wall),
            "candidate_slower": sum(d > 0 for d in wall),
        }
        for field in ("input_tokens", "output_tokens", "cache_read_tokens", "cache_write_tokens", *TIMING_FIELDS):
            deltas = [b[field] - a[field] for a, b in group
                      if a.get(field) is not None and b.get(field) is not None]
            result[f"{field}_pairs"] = len(deltas)
            result[f"median_{field}"] = median(deltas)
        return result

    tasks = sorted({task for task, _ in keys})
    correctness = bool(keys) and len(pairs) == len(keys)
    return {
        "arms": arms, "candidate": candidate,
        "correctness_gate_passed": correctness,
        # A claim still needs correct work everywhere and usable timing for
        # every task; predefined throttling exclusions don't create a subset
        # chosen after seeing which pairs happened to look good. The same
        # applies to predefined transport exclusions.
        "gate_passed": correctness and all(
            any(a["task"] == task for a, _ in latency_pairs) for task in tasks),
        "total_pairs": len(keys), "regressions": regressions,
        "paired_candidate_minus_a": comparison(latency_pairs, pairs),
        "by_task": {task: comparison(
                        [(a, b) for a, b in latency_pairs if a["task"] == task],
                        [(a, b) for a, b in pairs if a["task"] == task])
                    for task in tasks},
        "quality": quality.summarize(pairs),
    }


def schedule(tasks, repeats: int, seed: int, candidate: str):
    rng = random.Random(seed)
    planned = []
    for repeat in range(repeats):
        pairs = list(tasks)
        rng.shuffle(pairs)
        for task in pairs:
            arms = ["a", candidate]
            rng.shuffle(arms)  # adjacent, but neither arm always goes first
            planned.extend((task, repeat, arm) for arm in arms)
    return planned


def experiment(config: Config, tasks=TASKS, announce=print) -> dict:
    planned = schedule(tasks, config.repeats, config.seed, config.candidate)
    runs = []
    binary_hash = sha256(config.cinnamon.read_bytes())
    candidate_hash = sha256(config.candidate_cinnamon.read_bytes()) if config.candidate_cinnamon else None
    for task in tasks:  # What a blind reviewer needs beside the diffs.
        write_fixture(task, config.output / task.name / "fixture")
        (config.output / task.name / "prompt.txt").write_text(task.prompt)

    def save() -> dict:
        result = {
            "created_utc": datetime.now(timezone.utc).isoformat(),
            "cinnamon": str(config.cinnamon), "cinnamon_sha256": binary_hash,
            "candidate_cinnamon": str(config.candidate_cinnamon) if config.candidate_cinnamon else None,
            "candidate_cinnamon_sha256": candidate_hash,
            "provider_args": list(config.provider_args),
            "skills_dir": str(config.skills_dir) if config.skills_dir else None,
            "seed": config.seed, "repeats": config.repeats, "timeout": config.timeout,
            "planned_runs": len(planned), "complete": len(runs) == len(planned),
            "tasks": {t.name: sha256(json.dumps(
                {"prompt": t.prompt, "files": t.files, "checks": t.checks, "suite": PROJECT_TESTS},
                sort_keys=True).encode()) for t in tasks},
            "runs": runs, "summary": summarize(runs, config.candidate),
        }
        (config.output / "results.json").write_text(json.dumps(result, indent=2) + "\n")
        return result

    for index, (task, repeat, arm) in enumerate(planned, 1):
        announce(f"[{index}/{len(planned)}] {task.name} repeat {repeat + 1}, arm {arm}")
        run = run_one(config, task, repeat, arm)
        runs.append(run)
        requests = run["model_requests"] if run["stats_complete"] else "?"
        announce(f"  {'pass' if run['passed'] else 'FAIL'}  {requests} model requests, "
                 f"{run['elapsed_seconds']:.2f}s elapsed, {run['wall_seconds']:.2f}s last attempt")
        failed = [k for k, v in run["checks"].items() if not v["passed"]]
        if failed:
            announce("  failed checks: " + ", ".join(failed))
        if run["exit_code"] != 0:
            announce("  timed out" if run["timed_out"] else f"  agent exit {run['exit_code']}")
        save()  # quota exhaustion shouldn't erase completed timing
    return save()


def saved_summary(path: Path) -> dict:
    result = json.loads(path.read_text())
    runs = result["runs"]
    if not result["complete"] or len(runs) != result["planned_runs"]:
        raise ValueError("incomplete benchmark schedule")
    for run in runs:
        # Older schedules predate transport restarts, token and tool summaries.
        run.setdefault("transport_retries", 0)
        if "root_tool_usage" not in run and run["stats_complete"]:
            run_dir = path.parent / run["run_dir"]
            _, processes, complete = read_stats(run_dir, run["timed_out"])
            if complete:
                run["root_tool_usage"] = tool_usage_for_run(run_dir, processes)
        if "startup_seconds" not in run:
            run.update(read_timing(path.parent / run["run_dir"], run))
        if "input_tokens" not in run:
            run.update(read_tokens(path.parent / run["run_dir"],
                                   run["model_requests"] if run["stats_complete"] else 0))
    return summarize(runs, result["summary"]["candidate"])


def show(summary: dict) -> None:
    def seconds(value):
        return "—" if value is None else f"{value:.2f}s"

    def tokens(value):
        return "—" if value is None else f"{value:g}"
    def timing(v, indent, label):
        def t(field):
            value = v.get(f"median_{field}")
            return "—" if value is None else f"{value:.3f}s"
        if v.get("median_startup_seconds") is None:
            print(f"{indent}{label}: root tools {t('root_tool_seconds')}, "
                  f"outside tools {t('outside_tool_seconds')}, "
                  f"failed root calls {t('failed_tool_seconds')}, "
                  f"sibling tool overlap {t('sibling_tool_overlap_seconds')}")
            return
        print(f"{indent}{label}: startup {t('startup_seconds')}, "
              f"to head {t('provider_to_head_seconds')}, "
              f"head→event {t('provider_head_to_event_seconds')}, "
              f"event→content {t('provider_event_to_content_seconds')}, "
              f"generation {t('provider_generation_seconds')}, "
              f"other provider {t('provider_other_seconds')}, "
              f"retry wait {t('retry_wait_seconds')}, harness gaps {t('harness_gap_seconds')}, "
              f"tools {t('root_tool_seconds')}, final {t('final_seconds')}")
        print(f"{indent}  TTFT {t('provider_ttft_seconds')} total "
              f"({t('provider_ttft_median_seconds')}/request median), "
              f"generation {t('provider_generation_median_seconds')}/request median, "
              f"failed provider {t('failed_provider_seconds')}, "
              f"root attempts {tokens(v.get('median_root_provider_attempts'))} "
              f"({tokens(v.get('median_root_reused_connections'))} reused)")
        print(f"{indent}  Children: provider work {t('child_provider_seconds')}, "
              f"TTFT {t('child_ttft_seconds')}, generation {t('child_generation_seconds')}, "
              f"tools {t('child_tool_seconds')}; sibling provider overlap "
              f"{t('sibling_provider_overlap_seconds')}, active overlap "
              f"{t('sibling_active_overlap_seconds')}")


    print("\nPassing medians: elapsed is descriptive runner time; last attempt uses unretried runs only.")
    for arm, s in summary["arms"].items():
        print(f"{arm}: {s['passed']}/{s['runs']} passed, "
              f"elapsed {seconds(s['median_elapsed_seconds_passing'])}, "
              f"last attempt {seconds(s['median_wall_seconds_passing'])}, "
              f"requests {s['median_model_requests_passing']}, "
              f"tokens in/out {tokens(s['median_input_tokens_passing'])}/{tokens(s['median_output_tokens_passing'])} "
              f"(cache r/w {tokens(s.get('median_cache_read_tokens_passing'))}/{tokens(s.get('median_cache_write_tokens_passing'))}), "
              f"retries 429={s['rate_limit_retries']} transport={s['transport_retries']}")
        timing(s, "  ", f"Timing ({s['timed_runs']} runs)")
        adoption = s["root_tool_usage"]
        traced = adoption["traced_runs"]
        print(f"  Root tool traces: {traced}/{s['runs']} runs; "
              f"native file tools used in {adoption['native_file_tool_runs']}/{traced} traced runs"
              if traced else "  Root tool traces: unavailable")
        for name, stats in sorted(adoption["tools"].items()):
            print(f"    {name}: {stats['calls']} calls, {stats['failed']} failed, "
                  f"used in {stats['runs']}/{traced} traced runs")
    paired = summary["paired_candidate_minus_a"]
    print(f"\nCorrectness + stats gate: {'PASS' if summary['correctness_gate_passed'] else 'BLOCKED'} "
          f"({paired['correct_pairs']}/{summary['total_pairs']} correct pairs, "
          f"{len(summary['regressions'])} candidate regressions); "
          f"{paired['eligible_pairs']} unretried latency pairs, "
          f"{paired['timing_excluded_pairs']} retried pairs excluded from timing")
    if not summary["gate_passed"]:
        print("Do not claim a speedup. Timing below is diagnostic only.")
    print(f"Paired medians ({summary['candidate']} minus a), unretried attempts that both passed:")
    for name, p in summary["by_task"].items():
        print(f"  {name}: {p['eligible_pairs']} latency pairs "
              f"({p['correct_pairs']} correct, {p['timing_excluded_pairs']} retried), "
              f"last attempt {seconds(p['median_wall_seconds'])}, "
              f"requests {p['median_model_requests']}, "
              f"input {tokens(p['median_input_tokens'])} ({p['input_tokens_pairs']} pairs), "
              f"output {tokens(p['median_output_tokens'])} ({p['output_tokens_pairs']} pairs), "
              f"faster/slower {p['candidate_faster']}/{p['candidate_slower']}")
        timing(p, "    ", f"Timing deltas ({p['root_tool_seconds_pairs']} pairs)")
    quality.show(summary["quality"], summary["candidate"])
    print("Small samples describe these runs; they don't prove a general improvement.")


def self_test() -> None:
    with tempfile.TemporaryDirectory(prefix="cinnamon-ab-self-test-") as tmp:
        root = Path(tmp)
        stub = root / "cinnamon"
        stub.write_text(f'''#!{sys.executable}
import json, os, sys, time
from pathlib import Path
marker = Path({str(root / "throttled-once")!r})
if not marker.exists():
    marker.touch(); print("cinnamon: HTTP 429: Too Many Requests", file=sys.stderr); raise SystemExit(1)
transport = Path({str(root / "transport-once")!r})
if not transport.exists():
    transport.touch(); Path("partial.txt").write_text("discard me\\n"); print("cinnamon: request failed: NameServerFailure", file=sys.stderr); raise SystemExit(1)
Path("result.txt").write_text("done\\n")
state = Path(os.environ["XDG_STATE_HOME"]) / "cinnamon"
traces = state / "traces"; traces.mkdir(parents=True)
requests_dir = state / "requests"; requests_dir.mkdir()
base = int(time.time() * 1000)
def rec(depth, ident, start, elapsed, **extra):
    return dict(depth=depth, id=ident, run_id="root", started_ms=base + start,
                elapsed_ms=elapsed, ok=True, **extra)
name = "read_code" if os.environ["CINNAMON_HARNESS"] == "explore" else "execute"
tools = [rec(0, "root:1", 3, 5, name=name),
         rec(1, "child:1", 6, 1, name="patch_file", parent_id="root:1")]
def req(depth, ident, start, number, **extra):
    return rec(depth, ident, start, 2, request=number, attempt=1, head_ms=1,
               first_event_ms=1, first_content_ms=1, finished_ms=2,
               connection_reused=start > 0, **extra)
calls = [req(0, "root:r1", 0, 1), req(1, "child:r1", 4, 1, parent_id="root:1"),
         req(0, "root:r2", 9, 2)]
(traces / "root.jsonl").write_text("".join(json.dumps(x) + "\\n" for x in tools))
(requests_dir / "root.jsonl").write_text("".join(json.dumps(x) + "\\n" for x in calls))
time.sleep(.02)
stats = Path(os.environ["CINNAMON_STATS_DIR"]); stats.mkdir(parents=True)
usage = Path(os.environ["XDG_STATE_HOME"]) / "cinnamon/usage"; usage.mkdir(parents=True)
input_tokens = 100 if os.environ["CINNAMON_HARNESS"] == "explore" else 200
for name, depth, requests in (("root", 0, 2), ("child", 1, 1)):
    (stats / f"{{name}}.json").write_text(json.dumps({{
        "depth": depth, "model_requests": requests, "tool_calls": 1,
        "execute_calls": 1, "search_calls": 0, "tool_failures": 0}}))
    (usage / f"{{name}}.jsonl").write_text("".join(json.dumps(dict(version=1, tokens=dict(input=input_tokens, output=10))) + "\\n" for _ in range(requests)))
print(Path.cwd())
''')
        stub.chmod(0o755)
        task = Task("synthetic", "write result", {"README.md": "x\n"},
                    {"result": "from pathlib import Path; assert Path('result.txt').read_text() == 'done\\n'"})
        result = experiment(Config(stub, root / "out", repeats=2, timeout=5,
                                   rate_limit_wait=0.02, transport_wait=0.01, candidate="explore", progress=True),
                            tasks=(task,), announce=lambda *_: None)
        runs = result["runs"]
        assert len(runs) == 4 and all(r["passed"] for r in runs)
        assert all(r["model_requests"] == 3 and r["agent_processes"] == 2 for r in runs)
        assert all(r["provider_attempts"] == 3 and r["child_provider_seconds"] == .002
                   and abs(sum(r[k] for k in (
                       "startup_seconds", "provider_to_head_seconds",
                       "provider_head_to_event_seconds", "provider_event_to_content_seconds",
                       "provider_generation_seconds", "provider_other_seconds",
                       "retry_wait_seconds", "harness_gap_seconds", "root_tool_seconds",
                       "final_seconds")) - r["wall_seconds"]) < .002 for r in runs)
        assert all(r["input_tokens"] == (300 if r["arm"] == "explore" else 600)
                   and r["output_tokens"] == 30 for r in runs)
        assert len({r["run_dir"] for r in runs}) == 4
        a_usage = result["summary"]["arms"]["a"]["root_tool_usage"]
        b_usage = result["summary"]["arms"]["explore"]["root_tool_usage"]
        assert a_usage == {"traced_runs": 2, "native_file_tool_runs": 0,
                           "tools": {"execute": {"calls": 2, "failed": 0, "runs": 2}}}
        assert b_usage == {"traced_runs": 2, "native_file_tool_runs": 2,
                           "tools": {"read_code": {"calls": 2, "failed": 0, "runs": 2}}}
        assert read_tool_usage(root / "missing", 1) is None
        assert read_tool_usage(root / "out" / runs[0]["run_dir"], 2) is None
        trace_dir = root / "tool-case/state/cinnamon/traces"
        trace_dir.mkdir(parents=True)
        trace_file = trace_dir / "root.jsonl"
        trace_file.write_text(json.dumps(dict(depth=0, started_ms=1, elapsed_ms=0,
                                              name="patch_file", ok=False)))
        assert read_tool_usage(root / "tool-case", 1) == {"patch_file": {"calls": 1, "failed": 1}}
        trace_file.write_text("{")
        assert read_tool_usage(root / "tool-case", 1) is None
        for r in runs:
            saved = root / "out" / r["run_dir"]
            cwd = (saved / "stdout.txt").read_text()
            assert "synthetic" not in cwd and "repeat" not in cwd, cwd
            assert (saved / "workspace/result.txt").is_file()
            assert not (saved / "workspace/partial.txt").exists()
            assert (saved / "stats").is_dir()
            # Turn 0 is the fresh fixture; the root trace (not the child
            # line beside it) snapshots the finished workspace.
            assert [(p["turn"], p["percent"]) for p in r["progress"]] == [(0, 0), (1, 100)], r["progress"]
        assert result["summary"]["gate_passed"]
        assert result["summary"]["correctness_gate_passed"]
        assert result["summary"]["paired_candidate_minus_a"]["correct_pairs"] == 2
        assert result["summary"]["paired_candidate_minus_a"]["eligible_pairs"] == 1
        assert result["summary"]["paired_candidate_minus_a"]["timing_excluded_pairs"] == 1
        retry = next(r for r in runs if r["rate_limit_retries"])
        assert retry["elapsed_seconds"] >= sum(retry["attempt_seconds"]) + 0.015
        a, b = sorted(runs[:2], key=lambda r: r["arm"])
        throttled = summarize([a, b], "explore")
        assert throttled["correctness_gate_passed"] and not throttled["gate_passed"]
        assert throttled["paired_candidate_minus_a"]["median_wall_seconds"] is None
        clean = summarize([dict(a, rate_limit_retries=0, transport_retries=0, wall_seconds=10, elapsed_seconds=100),
                           dict(b, rate_limit_retries=0, transport_retries=0, wall_seconds=9, elapsed_seconds=200)], "explore")
        transport_only = summarize([dict(a, rate_limit_retries=0, transport_retries=0),
                                    dict(b, rate_limit_retries=0, transport_retries=1)], "explore")
        assert transport_only["correctness_gate_passed"]
        assert transport_only["paired_candidate_minus_a"]["eligible_pairs"] == 0
        assert clean["paired_candidate_minus_a"]["median_wall_seconds"] == -1
        assert clean["paired_candidate_minus_a"]["candidate_faster"] == 1
        assert clean["paired_candidate_minus_a"]["median_input_tokens"] == -300
        assert clean["paired_candidate_minus_a"]["median_output_tokens"] == 0
        assert clean["by_task"]["synthetic"]["input_tokens_pairs"] == 1
        unreported = summarize([dict(a, rate_limit_retries=0, transport_retries=0),
                                dict(b, rate_limit_retries=0, transport_retries=0, input_tokens=None)], "explore")
        assert unreported["gate_passed"]
        assert unreported["paired_candidate_minus_a"]["median_input_tokens"] is None
        assert unreported["paired_candidate_minus_a"]["input_tokens_pairs"] == 0
        usage_dir = root / "usage-case/state/cinnamon/usage"
        usage_dir.mkdir(parents=True)
        (usage_dir / "one.jsonl").write_text(
            json.dumps({"version": 1, "tokens": {"input": 10, "output": 2}}) + "\n" +
            json.dumps({"version": 1, "tokens": {"input": 15}}) + "\n")
        assert read_tokens(root / "usage-case", 2) == {
            "input_tokens": 25, "output_tokens": None, "cache_read_tokens": None, "cache_write_tokens": None,
        }
        assert read_tokens(root / "usage-case", 3) == {
            "input_tokens": None, "output_tokens": None, "cache_read_tokens": None, "cache_write_tokens": None,
        }
        assert read_tokens(root / "usage-case", 0) == {
            "input_tokens": None, "output_tokens": None, "cache_read_tokens": None, "cache_write_tokens": None,
        }
        timing_dir = root / "timing-case/state/cinnamon"
        (timing_dir / "traces").mkdir(parents=True)
        (timing_dir / "requests").mkdir()
        def trace(depth, ident, start, elapsed, **extra):
            return {"depth": depth, "id": ident, "run_id": "root",
                    "started_ms": start, "elapsed_ms": elapsed, "ok": True, **extra}
        tools = [trace(0, "root:1", 2100, 1000, ok=False),
                 trace(1, "c1:1", 2750, 100, parent_id="root:1")]
        requests = [
            trace(0, "root:r1", 1000, 100, ok=False, request=1, attempt=1, head_ms=80,
                  status=429, retry_delay_ms=400, connection_reused=False),
            trace(0, "root:r2", 1550, 500, request=1, attempt=2, head_ms=50,
                  first_event_ms=70, first_content_ms=200, finished_ms=450,
                  connection_reused=True),
            trace(0, "root:r3", 3200, 400, request=2, attempt=1, head_ms=20,
                  first_event_ms=20, first_content_ms=100, finished_ms=400,
                  connection_reused=True),
            trace(1, "c1:r1", 2150, 600, parent_id="root:1", request=1, attempt=1,
                  head_ms=50, first_event_ms=60, first_content_ms=200, finished_ms=600,
                  connection_reused=False),
            trace(1, "c2:r1", 2200, 700, parent_id="root:1", request=1, attempt=1,
                  head_ms=50, first_event_ms=60, first_content_ms=300, finished_ms=700,
                  connection_reused=False),
            trace(1, "c3:r1", 2300, 100, parent_id="root:1", request=1, attempt=1,
                  head_ms=10, first_event_ms=10, first_content_ms=50, finished_ms=100,
                  connection_reused=False),
            trace(2, "g1:r1", 2770, 60, parent_id="c1:1", request=1, attempt=1,
                  head_ms=5, first_event_ms=5, first_content_ms=20, finished_ms=60,
                  connection_reused=False),
        ]
        (timing_dir / "traces/calls.jsonl").write_text(
            "".join(json.dumps(call) + "\n" for call in tools))
        (timing_dir / "requests/calls.jsonl").write_text(
            "".join(json.dumps(call) + "\n" for call in requests))
        timing_run = dict(stats_complete=True, tool_calls=2, model_requests=6,
                          wall_seconds=3, started_ms=900)
        timing = read_timing(root / "timing-case", timing_run)
        # Root provider phases, planned retry wait, remaining gaps, tools and
        # process boundaries partition wall time. Child inference overlaps
        # count distinct direct children once; a grandchild stays nested.
        assert timing == {
            "root_tool_seconds": 1.0, "outside_tool_seconds": 2.0,
            "failed_tool_seconds": 1.0, "sibling_tool_overlap_seconds": 0.0,
            "startup_seconds": .1, "provider_to_head_seconds": .15,
            "provider_head_to_event_seconds": .02,
            "provider_event_to_content_seconds": .21,
            "provider_generation_seconds": .55, "provider_other_seconds": .07,
            "retry_wait_seconds": .4, "harness_gap_seconds": .2, "final_seconds": .3,
            "provider_ttft_seconds": .3, "failed_provider_seconds": .1,
            "child_provider_seconds": 1.46, "child_ttft_seconds": .57,
            "child_generation_seconds": .89, "child_tool_seconds": .1,
            "sibling_provider_overlap_seconds": .55,
            "sibling_active_overlap_seconds": .65,
            "root_provider_attempts": 3, "provider_attempts": 7,
            "root_reused_connections": 2, "provider_ttft_median_seconds": .15,
            "provider_generation_median_seconds": .275,
        }, timing
        partition = ("startup_seconds", "provider_to_head_seconds",
                     "provider_head_to_event_seconds", "provider_event_to_content_seconds",
                     "provider_generation_seconds", "provider_other_seconds",
                     "retry_wait_seconds", "harness_gap_seconds", "root_tool_seconds",
                     "final_seconds")
        assert abs(sum(timing[k] for k in partition) - 3) < 1e-9
        legacy = dict(timing_run); legacy.pop("started_ms")
        assert "startup_seconds" not in read_timing(root / "timing-case", legacy)
        assert read_timing(root / "timing-case", dict(timing_run, tool_calls=1)) == {}
        assert read_timing(root / "timing-case", dict(timing_run, model_requests=5)) == {}
        assert read_timing(root / "timing-case", dict(timing_run, stats_complete=False)) == {}
        timed = summarize([
            dict(a, rate_limit_retries=0, transport_retries=0, **timing),
            dict(b, rate_limit_retries=0, transport_retries=0,
                 **dict(timing, provider_generation_seconds=.35,
                        sibling_provider_overlap_seconds=.75))], "explore")
        assert timed["arms"]["a"]["timed_runs"] == 1
        assert timed["paired_candidate_minus_a"]["provider_generation_seconds_pairs"] == 1
        assert abs(timed["paired_candidate_minus_a"]["median_provider_generation_seconds"] + .2) < 1e-9
        assert abs(timed["by_task"]["synthetic"]["median_sibling_provider_overlap_seconds"] - .2) < 1e-9
        import contextlib, io
        rendered = io.StringIO()
        with contextlib.redirect_stdout(rendered):
            show(timed)
        assert "TTFT 0.300s total" in rendered.getvalue()
        assert "sibling provider overlap 0.550s" in rendered.getvalue()
        for bad in (dict(b, passed=False, wall_seconds=0), dict(b, stats_complete=False)):
            summary = summarize([a, bad], "explore")
            assert not summary["gate_passed"] and not summary["correctness_gate_passed"]
            assert summary["paired_candidate_minus_a"]["median_wall_seconds"] is None
        failed = summarize([a, dict(b, passed=False), *runs[2:]], "explore")
        assert not failed["gate_passed"] and len(failed["regressions"]) == 1
        assert failed["paired_candidate_minus_a"]["eligible_pairs"] == 1
        assert not summarize([a], "explore")["gate_passed"]
        assert not summarize([dict(a, passed=False), b], "explore")["gate_passed"]
        assert not grade(Task("early", "", {}, {"check": "raise SystemExit(0)"}), root)["check"]["passed"]
        assert not grade(Task("disabled", "", {}, {"check": "assert False"}), root)["check"]["passed"]
        assert sum(r["rate_limit_retries"] for r in runs) == 1
        assert sum(r["transport_retries"] for r in runs) == 1
        broken = root / "broken"
        broken.write_text(f"#!{sys.executable}\nimport sys; print('cinnamon: request failed: NameServerFailure', file=sys.stderr); raise SystemExit(1)\n")
        broken.chmod(0o755)
        persistent = experiment(Config(broken, root / "broken-out", repeats=1, timeout=5,
                                       transport_wait=0, transport_retries=2, candidate="explore"),
                                tasks=(task,), announce=lambda *_: None)
        assert not persistent["summary"]["gate_passed"]
        assert all(r["transport_retries"] == 2 and len(r["attempt_seconds"]) == 3
                   and not r["passed"] for r in persistent["runs"])
        saved = json.loads((root / "out/results.json").read_text())
        assert saved["complete"] and saved["planned_runs"] == 4
        for run in saved["runs"]:
            run.pop("input_tokens"); run.pop("output_tokens"); run.pop("transport_retries")
            run.pop("root_tool_usage")
            for field in TIMING_FIELDS: run.pop(field, None)
        (root / "out/old.json").write_text(json.dumps(saved))
        old = saved_summary(root / "out/old.json")
        assert old["paired_candidate_minus_a"] == result["summary"]["paired_candidate_minus_a"]
        assert all(not arm["transport_retries"] for arm in old["arms"].values())
        assert old["arms"]["a"]["root_tool_usage"] == a_usage
        assert old["arms"]["explore"]["root_tool_usage"] == b_usage
        saved["complete"] = False
        (root / "out/incomplete.json").write_text(json.dumps(saved))
        try:
            saved_summary(root / "out/incomplete.json")
        except ValueError:
            pass
        else:
            raise AssertionError("incomplete schedule was reported")
    print("self-test passed: fresh pairs, child stats and tokens, saved reports, independent check, summary")
    quality_test.run(sys.modules[__name__])


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cinnamon", default="zig-out/bin/cinnamon")
    parser.add_argument("--provider")
    parser.add_argument("--model")
    parser.add_argument("--base-url", help="don't put credentials in this URL; it is recorded")
    parser.add_argument("--protocol", choices=("chat", "anthropic", "responses"))
    parser.add_argument("--repeats", type=int, default=3)
    parser.add_argument("--timeout", type=float, default=300, help="seconds per run")
    parser.add_argument("--seed", type=int, default=20261227)
    parser.add_argument("--rate-limit-wait", type=float, default=60,
                        help="seconds before restarting a run that hits HTTP 429")
    parser.add_argument("--rate-limit-retries", type=int, default=20,
                        help="fresh restarts allowed after HTTP 429")
    parser.add_argument("--transport-retries", type=int, default=3,
                        help="fresh restarts allowed after DNS or other transport failures")
    parser.add_argument("--progress", action="store_true",
                        help="snapshot the workspace after each root tool call and grade percent of checks passing per turn")
    parser.add_argument("--candidate", choices=("b", "explore", "edit", "verify", "sread", "scontext", "cache", "compact", "sread_native", "sread_tool", "sread_slim", "quant", "skills", "binary"),
                        help="compare this variant against a (default: b, or binary with --candidate-cinnamon)")
    parser.add_argument("--candidate-cinnamon", metavar="PATH",
                        help="compare this build with --cinnamon, both on the default harness")
    parser.add_argument("--tasks", help="comma-separated names; default four short tasks; shipment-rules, ledger-service, big-ledger, order-batch, and the four quality-* tasks (all of them: quality) are opt-in")
    parser.add_argument("--skills-dir", type=Path,
                        help="personal skills for the skills candidate (default: none, so results don't depend on yours)")
    parser.add_argument("--output", type=Path)
    parser.add_argument("--report", type=Path, metavar="RESULTS_JSON",
                        help="report a completed schedule from disk without calling a model")
    parser.add_argument("--review-export", type=Path, nargs=2, metavar=("RESULTS_JSON", "DIR"),
                        help="write correct pairs as blind X and Y diffs to DIR, and the key to DIR-key.json")
    parser.add_argument("--review-report", type=Path, nargs="+", metavar="JSON",
                        help="KEY_JSON SCORES_JSON [SCORES_JSON ...]: report blind scores as paired results")
    parser.add_argument("--dry-run", action="store_true", help="show the schedule; call no model")
    parser.add_argument("--self-test", action="store_true", help="test the runner with a stub")
    args = parser.parse_args()

    if args.report:
        try:
            summary = saved_summary(args.report)
        except (OSError, ValueError, KeyError, TypeError) as exc:
            parser.error(f"cannot report {args.report}: {exc}")
        show(summary)
        return 0 if summary["gate_passed"] else 1
    if args.review_export:
        try:
            exported = quality.export_review(*args.review_export)
        except (OSError, ValueError, KeyError, TypeError) as exc:
            parser.error(f"cannot export {args.review_export[0]}: {exc}")
        print(f"{exported['pairs']} pair(s) to score in {args.review_export[1]}, "
              f"{exported['identical']} identical left out.\n"
              f"Keep the key from reviewers: {exported['key']}")
        return 0
    if args.review_report:
        if len(args.review_report) < 2:
            parser.error("--review-report needs the key and at least one scores file")
        try:
            review = quality.read_review(args.review_report[0], args.review_report[1:])
        except (OSError, ValueError, KeyError, TypeError, AttributeError) as exc:
            parser.error(f"cannot read review: {exc}")
        quality.show_review(review)
        return 1 if review["unscored"] else 0
    if args.self_test:
        self_test()
        return 0
    if args.repeats < 1 or args.timeout <= 0 or args.rate_limit_wait < 0 or args.rate_limit_retries < 0 or args.transport_retries < 0:
        parser.error("--repeats and --timeout must be positive; retry settings cannot be negative")

    candidate = args.candidate or ("binary" if args.candidate_cinnamon else "b")
    if candidate == "binary" and not args.candidate_cinnamon:
        parser.error("--candidate binary needs --candidate-cinnamon")
    if candidate != "binary" and args.candidate_cinnamon:
        parser.error("--candidate-cinnamon compares builds on the default harness; test one change at a time")

    tasks = TASKS
    if args.tasks:
        wanted = [name for item in args.tasks.split(",") for name in
                  ([t.name for t in QUALITY_TASKS] if item == "quality" else [item])]
        known = {t.name: t for t in (*TASKS, MEDIUM_TASK, LARGE_FILE_TASK, BIG_LEDGER_TASK, LONG_TASK, *SKILL_TASKS, *QUALITY_TASKS)}
        if len(set(wanted)) != len(wanted):
            parser.error("duplicate task; use --repeats instead")
        unknown = [name for name in wanted if name not in known]
        if unknown:
            parser.error(f"unknown tasks {unknown}; choose from {sorted(known)}")
        tasks = tuple(known[name] for name in wanted)

    def binary(name):
        found = shutil.which(name) if "/" not in name else name
        return Path(found or name).resolve()

    cinnamon = binary(args.cinnamon)
    candidate_cinnamon = binary(args.candidate_cinnamon) if args.candidate_cinnamon else None
    output = (args.output or Path("bench/results") /
              datetime.now().strftime("%Y%m%d-%H%M%S")).resolve()
    provider_args = []
    for flag, value in (("--provider", args.provider), ("--model", args.model),
                        ("--base-url", args.base_url), ("--protocol", args.protocol)):
        if value:
            provider_args += [flag, value]
    config = Config(cinnamon, output, args.repeats, args.timeout, args.seed,
                    tuple(provider_args), rate_limit_wait=args.rate_limit_wait,
                    rate_limit_retries=args.rate_limit_retries,
                    transport_retries=args.transport_retries, candidate=candidate,
                    progress=args.progress,
                    skills_dir=args.skills_dir.resolve() if args.skills_dir else None,
                    candidate_cinnamon=candidate_cinnamon)

    planned = schedule(tasks, args.repeats, args.seed, candidate)
    print(f"{len(planned)} unsandboxed model runs: {len(tasks)} tasks × "
          f"{args.repeats} repeats × 2 arms, timeout {args.timeout:g}s each.")
    print(f"binary: {cinnamon}\noutput: {output}")
    if candidate_cinnamon:
        print(f"candidate binary: {candidate_cinnamon}")
    if args.dry_run:
        for task, repeat, arm in planned:
            print(f"  {task.name} repeat {repeat + 1} arm {arm}")
        return 0
    for path in filter(None, (cinnamon, candidate_cinnamon)):
        if not path.is_file() or not os.access(path, os.X_OK):
            parser.error(f"cinnamon isn't executable: {path} (build it first)")
    if candidate_cinnamon and candidate_cinnamon.read_bytes() == cinnamon.read_bytes():
        print("Both builds are identical, so any difference is noise.")
    if output.exists() and any(output.iterdir()):
        parser.error(f"output already has results: {output}")
    output.mkdir(parents=True, exist_ok=True)
    result = experiment(config, tasks)
    show(result["summary"])
    print(f"\nFull results: {output / 'results.json'}")
    return 0 if result["summary"]["gate_passed"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
