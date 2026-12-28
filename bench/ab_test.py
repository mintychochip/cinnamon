#!/usr/bin/env python3
"""Compare the default mcode harness with one candidate on fresh fixtures.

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
import time
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path

if __package__:
    from . import order_batch, shipment_rules
else:
    import order_batch
    import shipment_rules


@dataclass(frozen=True)
class Task:
    name: str
    prompt: str
    files: dict[str, str]
    checks: dict[str, str]  # Named Python checks held outside the fixture


@dataclass(frozen=True)
class Config:
    mcode: Path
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


def run_agent(config: Config, task: Task, workspace: Path, run_dir: Path, arm: str):
    env = dict(os.environ)
    # An inherited child-agent identity would corrupt both depth and traces.
    for name in ("MCODE_AGENT_DEPTH", "MCODE_TRACE_RUN", "MCODE_TRACE_PARENT"):
        env.pop(name, None)
    env.update(
        MCODE_HARNESS=arm,
        MCODE_STATS_DIR=str(run_dir / "stats"),
        XDG_STATE_HOME=str(run_dir / "state"),
    )
    command = [str(config.mcode), *config.provider_args, "-p", task.prompt]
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
    (run_dir / "stdout.txt").write_bytes(stdout)
    (run_dir / "stderr.txt").write_bytes(stderr)
    return started, finished, None if timed_out else process.returncode, timed_out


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


def read_tokens(run_dir: Path, requests: int) -> dict:
    # Usage is per completed response, in separate files for parent and children.
    # Missing records cannot be distinguished from unreported usage by summing.
    unknown = {"input_tokens": None, "output_tokens": None}
    totals = {"input": 0, "output": 0}
    count = 0
    try:
        for path in (run_dir / "state/mcode/usage").glob("*.jsonl"):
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
    return {"input_tokens": totals["input"], "output_tokens": totals["output"]}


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
                   "\nprint('mcode: check completed')\n")
        env = {k: v for k, v in os.environ.items()
               if not k.startswith(("PYTHON", "MCODE_"))}
        process = subprocess.Popen(
            [sys.executable, "-I", "-B", "-c", program], cwd=workspace, env=env,
            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
            start_new_session=True,
        )
        try:
            output, _ = process.communicate(timeout=30)
            ok = process.returncode == 0 and output.rstrip().endswith(b"mcode: check completed")
            detail = "" if ok else output[-2000:].decode(errors="replace") or "check exited early"
        except subprocess.TimeoutExpired:
            os.killpg(process.pid, signal.SIGKILL)
            process.communicate()
            ok, detail = False, "independent check timed out"
        results[name] = {"passed": ok, "detail": detail}
    return results


def run_one(config: Config, task: Task, repeat: int, arm: str) -> dict:
    run_dir = config.output / task.name / f"repeat-{repeat + 1}" / arm
    # mcode puts the cwd in the system prompt, so the agent must never work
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
            started, finished, exit_code, timed_out = run_agent(config, task, work, scratch, arm)
            if not attempts:
                first_start = started
            attempts.append(finished - started)
            stderr = (scratch / "stderr.txt").read_bytes()
            failed = not timed_out and exit_code != 0
            throttled = failed and re.search(rb"(?m)^mcode: HTTP 429\b", stderr)
            # provider.zig uses this exact prefix only for non-HTTP request
            # errors. Auth, protocol, and model failures don't get a restart.
            transport = failed and re.search(rb"(?m)^mcode: request failed: [A-Za-z]+$", stderr)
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
            for name in ("stats", "state"):
                if (scratch / name).is_dir():
                    shutil.copytree(scratch / name, run_dir / name, symlinks=True)
            for name in ("stdout.txt", "stderr.txt"):
                shutil.copy2(scratch / name, run_dir / name)
        break
    workspace = run_dir / "workspace"
    stats, processes, stats_complete = read_stats(run_dir, timed_out)

    after = hashes(workspace)
    checks = grade(task, workspace)
    passed = exit_code == 0 and bool(checks) and all(c["passed"] for c in checks.values())
    return {
        "task": task.name, "repeat": repeat + 1, "arm": arm,
        "passed": passed, "checks": checks,
        "elapsed_seconds": finished - first_start, "attempt_seconds": attempts,
        "wall_seconds": attempts[-1], "exit_code": exit_code, "timed_out": timed_out,
        "stats_complete": stats_complete, "agent_processes": len(processes),
        "rate_limit_retries": rate_limit_retries,
        "transport_retries": transport_retries,
        **stats,
        **read_tokens(run_dir, stats["model_requests"] if stats_complete else 0),
        "changed_files": sorted(k for k in before.keys() | after.keys()
                                if before.get(k) != after.get(k)),
        "run_dir": str(run_dir.relative_to(config.output)),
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
            "median_elapsed_seconds_passing": median(r["elapsed_seconds"] for r in passing),
            "median_wall_seconds_passing": median(r["wall_seconds"] for r in unretried),
            "median_model_requests_passing": median(r["model_requests"] for r in complete),
            "median_input_tokens_passing": median(r["input_tokens"] for r in complete if r["input_tokens"] is not None),
            "median_output_tokens_passing": median(r["output_tokens"] for r in complete if r["output_tokens"] is not None),
            "rate_limit_retries": sum(r["rate_limit_retries"] for r in own),
            "transport_retries": sum(r["transport_retries"] for r in own),
        }

    by_key = {(r["task"], r["repeat"], r["arm"]): r for r in runs}
    keys = sorted({(r["task"], r["repeat"]) for r in runs})
    pairs = []
    regressions = []
    for task, repeat in keys:
        a = by_key.get((task, repeat, "a"))
        b = by_key.get((task, repeat, candidate))
        if a and a["passed"] and b and not b["passed"]:
            regressions.append({"task": task, "repeat": repeat})
        if a and b and all(r["passed"] and r["stats_complete"] for r in (a, b)):
            pairs.append((a, b))
    # The runner invents sleeps and restarts after 429s and transport
    # failures; mcode itself had exited. Those failures don't erase a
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
        for field in ("input_tokens", "output_tokens"):
            deltas = [b[field] - a[field] for a, b in group
                      if a[field] is not None and b[field] is not None]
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
    binary_hash = sha256(config.mcode.read_bytes())

    def save() -> dict:
        result = {
            "created_utc": datetime.now(timezone.utc).isoformat(),
            "mcode": str(config.mcode), "mcode_sha256": binary_hash,
            "provider_args": list(config.provider_args),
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
        # Older schedules predate transport restarts and token summaries.
        run.setdefault("transport_retries", 0)
        if "input_tokens" not in run:
            run.update(read_tokens(path.parent / run["run_dir"],
                                   run["model_requests"] if run["stats_complete"] else 0))
    return summarize(runs, result["summary"]["candidate"])


def show(summary: dict) -> None:
    def seconds(value):
        return "—" if value is None else f"{value:.2f}s"

    def tokens(value):
        return "—" if value is None else f"{value:g}"

    print("\nPassing medians: elapsed is descriptive runner time; last attempt uses unretried runs only.")
    for arm, s in summary["arms"].items():
        print(f"{arm}: {s['passed']}/{s['runs']} passed, "
              f"elapsed {seconds(s['median_elapsed_seconds_passing'])}, "
              f"last attempt {seconds(s['median_wall_seconds_passing'])}, "
              f"requests {s['median_model_requests_passing']}, "
              f"tokens in/out {tokens(s['median_input_tokens_passing'])}/{tokens(s['median_output_tokens_passing'])}, "
              f"retries 429={s['rate_limit_retries']} transport={s['transport_retries']}")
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
    print("Small samples describe these runs; they don't prove a general improvement.")


def self_test() -> None:
    with tempfile.TemporaryDirectory(prefix="mcode-ab-self-test-") as tmp:
        root = Path(tmp)
        stub = root / "mcode"
        stub.write_text(f'''#!{sys.executable}
import json, os, sys
from pathlib import Path
marker = Path({str(root / "throttled-once")!r})
if not marker.exists():
    marker.touch(); print("mcode: HTTP 429: Too Many Requests", file=sys.stderr); raise SystemExit(1)
transport = Path({str(root / "transport-once")!r})
if not transport.exists():
    transport.touch(); Path("partial.txt").write_text("discard me\\n"); print("mcode: request failed: NameServerFailure", file=sys.stderr); raise SystemExit(1)
Path("result.txt").write_text("done\\n")
stats = Path(os.environ["MCODE_STATS_DIR"]); stats.mkdir(parents=True)
usage = Path(os.environ["XDG_STATE_HOME"]) / "mcode/usage"; usage.mkdir(parents=True)
input_tokens = 100 if os.environ["MCODE_HARNESS"] == "explore" else 200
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
                                   rate_limit_wait=0.02, transport_wait=0.01, candidate="explore"),
                            tasks=(task,), announce=lambda *_: None)
        runs = result["runs"]
        assert len(runs) == 4 and all(r["passed"] for r in runs)
        assert all(r["model_requests"] == 3 and r["agent_processes"] == 2 for r in runs)
        assert all(r["input_tokens"] == (300 if r["arm"] == "explore" else 600)
                   and r["output_tokens"] == 30 for r in runs)
        assert len({r["run_dir"] for r in runs}) == 4
        for r in runs:
            saved = root / "out" / r["run_dir"]
            cwd = (saved / "stdout.txt").read_text()
            assert "synthetic" not in cwd and "repeat" not in cwd, cwd
            assert (saved / "workspace/result.txt").is_file()
            assert not (saved / "workspace/partial.txt").exists()
            assert (saved / "stats").is_dir()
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
        usage_dir = root / "usage-case/state/mcode/usage"
        usage_dir.mkdir(parents=True)
        (usage_dir / "one.jsonl").write_text(
            json.dumps({"version": 1, "tokens": {"input": 10, "output": 2}}) + "\n" +
            json.dumps({"version": 1, "tokens": {"input": 15}}) + "\n")
        assert read_tokens(root / "usage-case", 2) == {"input_tokens": 25, "output_tokens": None}
        assert read_tokens(root / "usage-case", 3) == {"input_tokens": None, "output_tokens": None}
        assert read_tokens(root / "usage-case", 0) == {"input_tokens": None, "output_tokens": None}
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
        broken.write_text(f"#!{sys.executable}\nimport sys; print('mcode: request failed: NameServerFailure', file=sys.stderr); raise SystemExit(1)\n")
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
        (root / "out/old.json").write_text(json.dumps(saved))
        old = saved_summary(root / "out/old.json")
        assert old["paired_candidate_minus_a"] == result["summary"]["paired_candidate_minus_a"]
        assert all(not arm["transport_retries"] for arm in old["arms"].values())
        saved["complete"] = False
        (root / "out/incomplete.json").write_text(json.dumps(saved))
        try:
            saved_summary(root / "out/incomplete.json")
        except ValueError:
            pass
        else:
            raise AssertionError("incomplete schedule was reported")
    print("self-test passed: fresh pairs, child stats and tokens, saved reports, independent check, summary")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--mcode", default="zig-out/bin/mcode")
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
    parser.add_argument("--candidate", choices=("b", "explore", "edit", "verify"), default="b",
                        help="compare this variant against a (default: b)")
    parser.add_argument("--tasks", help="comma-separated names; default four short tasks; shipment-rules and order-batch are opt-in")
    parser.add_argument("--output", type=Path)
    parser.add_argument("--report", type=Path, metavar="RESULTS_JSON",
                        help="report a completed schedule from disk without calling a model")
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
    if args.self_test:
        self_test()
        return 0
    if args.repeats < 1 or args.timeout <= 0 or args.rate_limit_wait < 0 or args.rate_limit_retries < 0 or args.transport_retries < 0:
        parser.error("--repeats and --timeout must be positive; retry settings cannot be negative")

    tasks = TASKS
    if args.tasks:
        wanted = args.tasks.split(",")
        known = {t.name: t for t in (*TASKS, MEDIUM_TASK, LONG_TASK)}
        if len(set(wanted)) != len(wanted):
            parser.error("duplicate task; use --repeats instead")
        unknown = [name for name in wanted if name not in known]
        if unknown:
            parser.error(f"unknown tasks {unknown}; choose from {sorted(known)}")
        tasks = tuple(known[name] for name in wanted)

    found = shutil.which(args.mcode) if "/" not in args.mcode else args.mcode
    mcode = Path(found or args.mcode).resolve()
    output = (args.output or Path("bench/results") /
              datetime.now().strftime("%Y%m%d-%H%M%S")).resolve()
    provider_args = []
    for flag, value in (("--provider", args.provider), ("--model", args.model),
                        ("--base-url", args.base_url), ("--protocol", args.protocol)):
        if value:
            provider_args += [flag, value]
    config = Config(mcode, output, args.repeats, args.timeout, args.seed,
                    tuple(provider_args), rate_limit_wait=args.rate_limit_wait,
                    rate_limit_retries=args.rate_limit_retries,
                    transport_retries=args.transport_retries, candidate=args.candidate)

    planned = schedule(tasks, args.repeats, args.seed, args.candidate)
    print(f"{len(planned)} unsandboxed model runs: {len(tasks)} tasks × "
          f"{args.repeats} repeats × 2 arms, timeout {args.timeout:g}s each.")
    print(f"binary: {mcode}\noutput: {output}")
    if args.dry_run:
        for task, repeat, arm in planned:
            print(f"  {task.name} repeat {repeat + 1} arm {arm}")
        return 0
    if not mcode.is_file() or not os.access(mcode, os.X_OK):
        parser.error(f"mcode isn't executable: {mcode} (build it first)")
    if output.exists() and any(output.iterdir()):
        parser.error(f"output already has results: {output}")
    output.mkdir(parents=True, exist_ok=True)
    result = experiment(config, tasks)
    show(result["summary"])
    print(f"\nFull results: {output / 'results.json'}")
    return 0 if result["summary"]["gate_passed"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
