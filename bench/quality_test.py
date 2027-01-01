"""Self-test for diff metrics, the quality tasks, blind review and two binaries.

`python3 bench/ab_test.py --self-test` runs it with stub agents and no model.
"""

from __future__ import annotations

import contextlib
import io
import json
import random
import subprocess
import sys
import tempfile
from pathlib import Path


def _apply(workspace: Path, changes: dict) -> None:
    for name, content in changes.items():
        path = workspace / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content)


def _stub(path: Path, changes: dict, exit_code: int = 0) -> Path:
    """An agent that writes `changes` and insists on the default harness."""
    path.write_text(f'''#!{sys.executable}
import json, os
from pathlib import Path
assert os.environ["CINNAMON_HARNESS"] == "a"
for name, content in json.loads({json.dumps(changes)!r}).items():
    Path(name).write_text(content)
stats = Path(os.environ["CINNAMON_STATS_DIR"]); stats.mkdir(parents=True)
(stats / "root.json").write_text(json.dumps(dict(depth=0, model_requests=1, tool_calls=0,
    execute_calls=0, search_calls=0, tool_failures=0)))
raise SystemExit({exit_code})
''')
    path.chmod(0o755)
    return path


def _raises(call, *args) -> str:
    try:
        call(*args)
    except ValueError as exc:
        return str(exc)
    raise AssertionError(f"{call.__name__} accepted {args}")


def _metrics(quality, root: Path) -> None:
    tests = ("import unittest\nLIMIT = 3\n\nclass T(unittest.TestCase):\n"
             "    def test_one(self):\n        self.assertEqual(1, 1)\n\n"
             "    def test_two(self):\n        self.assertEqual(LIMIT, 3)\n")
    files = {"a.py": "one\ntwo\nthree\n", "gone.txt": "x\ny\n", "same.txt": "same\n",
             "tests/test_a.py": tests, "tests/data.json": "{}\n"}

    def measure(name, changes=(), remove=(), expected=None):
        work = root / name
        _apply(work, {**files, **dict(changes)})
        for item in remove:
            (work / item).unlink()
        return quality.measure(files, work, expected)

    clean, patch = measure("clean", expected=())
    assert patch == "" and all(clean[m] == 0 for m in quality.METRICS), clean

    # Appending a test and reformatting an old one leave existing tests alone.
    grown = tests.replace("(1, 1)", "(1,  1)  # same") + "\n    def test_three(self):\n        pass\n"
    m, patch = measure("edits", {"a.py": "one\n2\nthree\nfour", "new.txt": "n\n",
                                 "tests/test_a.py": grown}, ["gone.txt"], ("a.py", "tests/*"))
    assert (m["files_changed"], m["lines_added"], m["lines_removed"], m["test_lines_added"]) == (4, 7, 4, 4), m
    assert m["unexpected"] == ["gone.txt", "new.txt"] and m["unexpected_files"] == 2, m
    assert m["existing_tests_altered"] == 0, m
    assert "--- a/a.py\n+++ b/a.py\n@@ -1,3 +1,4 @@\n one\n-two\n+2\n three\n+four\n\\ No newline" in patch, patch
    assert "+++ /dev/null\n@@ -1,2 +0,0 @@\n-x\n-y\n" in patch and "--- /dev/null\n+++ b/new.txt" in patch

    # Changed assertions, skips and values the tests read all count.
    for name, old, new, item in (("assert", "(1, 1)", "(1, True)", "T.test_one"),
                                 ("constant", "LIMIT = 3", "LIMIT = 4", "LIMIT"),
                                 ("skip", "class T", "@unittest.skip('')\nclass T", "T"),
                                 ("renamed", "test_two", "check_two", "T.test_two")):
        m, _ = measure(name, {"tests/test_a.py": tests.replace(old, new)})
        assert m["altered_tests"] == [f"tests/test_a.py::{item}"], m
        assert m["unexpected_files"] is None and m["unexpected"] is None
    m, _ = measure("deleted-tests", {"tests/data.json": "[]\n"}, ["tests/test_a.py"])
    assert m["existing_tests_altered"] == 5, m
    m, _ = measure("broken-tests", {"tests/test_a.py": "def ("})
    assert m["existing_tests_altered"] == 4, m

    # Links aren't followed; binaries count as files but not lines.
    work = root / "odd"
    _apply(work, files)
    (work / "blob").write_bytes(b"\0\n\n")
    (work / "link").symlink_to("/")
    (work / "bad\nname").write_text("z\n")
    (work / "__pycache__").mkdir()
    (work / "__pycache__/x.pyc").write_bytes(b"x")
    m, patch = quality.measure(files, work)
    assert (m["files_changed"], m["lines_added"], m["uncounted_files"]) == (3, 2, ["blob"]), m
    assert "+++ b/'bad\\nname'\n" in patch and "+[symbolic link to /]\n" in patch, patch

    # A one-line insertion into a long, repetitive file is still one line.
    long = "".join(f"x{i}\n\nend\n" for i in range(400))
    _apply(root / "long", {"l.txt": long.replace("x200\n", "x200\nend\n")})
    m, _ = quality.measure({"l.txt": long}, root / "long")
    assert (m["lines_added"], m["lines_removed"]) == (1, 0), m


def _tasks(ab, quality, quality_tasks, root: Path) -> None:
    def attempt(task, label, changes):
        work = root / f"{task.name}-{label}"
        work.mkdir()
        ab.write_fixture(task, work)
        _apply(work, changes)
        metrics, _ = quality.measure(task.files, work, task.expected)
        failed = {name for name, r in ab.grade(task, work).items() if not r["passed"]}
        return failed, metrics

    names = {t.name for t in ab.QUALITY_TASKS}
    assert 3 <= len(names) <= 5 and names == quality_tasks.REFERENCES.keys() == quality_tasks.FLAWED.keys()
    assert not names & {t.name for t in ab.TASKS}, "quality tasks must stay opt-in"
    for task in ab.QUALITY_TASKS:
        assert attempt(task, "untouched", {})[0], f"{task.name} passes without any work"
        failed, good = attempt(task, "reference", quality_tasks.REFERENCES[task.name])
        assert not failed and good["unexpected_files"] == 0, (task.name, failed, good)
        changes, fails = quality_tasks.FLAWED[task.name]
        failed, poor = attempt(task, "flawed", changes)
        # Visible tests pass, so an agent would believe it had finished.
        assert failed == fails and "project-tests" not in failed, (task.name, failed)
        if not fails:
            for metric in ("files_changed", "lines_removed", "unexpected_files", "existing_tests_altered"):
                assert poor[metric] > good[metric], (task.name, metric, poor, good)


def _review(ab, quality, quality_tasks, root: Path) -> None:
    task = next(t for t in ab.QUALITY_TASKS if t.name == "quality-scope")
    flawed, reference = quality_tasks.FLAWED[task.name][0], quality_tasks.REFERENCES[task.name]
    old, new = _stub(root / "old", flawed), _stub(root / "new", reference)
    config = ab.Config(old, root / "out", repeats=3, timeout=10, candidate="binary",
                       candidate_cinnamon=new)
    result = ab.experiment(config, (task,), announce=lambda *_: None)
    assert result["summary"]["gate_passed"], result["summary"]
    assert result["candidate_cinnamon"] == str(new)
    assert result["candidate_cinnamon_sha256"] != result["cinnamon_sha256"]
    compared = result["summary"]["quality"]["by_task"][task.name]
    assert compared["unexpected_files"] == {"pairs": 3, "median": -3, "candidate_lower": 3, "candidate_higher": 0}
    assert compared["lines_removed"]["median"] < 0 and compared["existing_tests_altered"]["median"] == -1

    # Metrics can't move the gate, failed pairs don't count, and archived
    # runs without metrics are unknown rather than zero.
    a, b = (next(r for r in result["runs"] if r["repeat"] == 1 and r["arm"] == arm) for arm in ("a", "binary"))
    worse = ab.summarize([dict(a, diff=b["diff"]), dict(b, diff=a["diff"])], "binary")
    assert worse["gate_passed"] and worse["quality"]["paired_candidate_minus_a"]["unexpected_files"]["median"] == 3
    assert not ab.summarize([a, dict(b, passed=False)], "binary")["quality"]["by_task"]
    archived = ab.summarize([{k: v for k, v in r.items() if k != "diff"} for r in (a, b)], "binary")
    assert archived["gate_passed"]
    assert archived["quality"]["paired_candidate_minus_a"]["files_changed"]["median"] is None
    with contextlib.redirect_stdout(io.StringIO()) as shown:
        ab.show(result["summary"])
        ab.show(archived)
    assert "unexpected files: median -3, lower/higher 3/0 of 3" in shown.getvalue()
    assert "not recorded" in shown.getvalue()

    # Make one pair identical and fail another, then export through the CLI.
    results = root / "out/results.json"
    data = json.loads(results.read_text())
    run_dir = {(r["repeat"], r["arm"]): root / "out" / r["run_dir"] for r in data["runs"]}
    (run_dir[2, "a"] / "changes.patch").write_bytes((run_dir[2, "binary"] / "changes.patch").read_bytes())
    next(r for r in data["runs"] if (r["repeat"], r["arm"]) == (3, "a"))["passed"] = False
    results.write_text(json.dumps(data))

    def cli(*args, code=0):
        done = subprocess.run([sys.executable, "-B", ab.__file__, *map(str, args)],
                              capture_output=True, text=True, timeout=60)
        assert done.returncode == code, (args, done)
        return done.stdout + done.stderr

    review, key_path = root / "review", root / "review-key.json"
    assert "1 pair" in cli("--review-export", results, review)
    assert sorted(p.name for p in review.iterdir()) == ["01", "README.md", "scores.json"]
    assert sorted(p.name for p in (review / "01").iterdir()) == ["X.diff", "Y.diff", "before", "prompt.txt"]
    assert (review / "01/prompt.txt").read_text() == task.prompt
    assert (review / "01/before/retry.py").read_text() == task.files["retry.py"]
    key = json.loads(key_path.read_text())
    pair = key["pairs"]["01"]
    assert key["identical"] == [{"task": task.name, "repeat": 2}] and {pair["X"], pair["Y"]} == {"a", "binary"}
    for side in "XY":
        assert (review / f"01/{side}.diff").read_bytes() == (run_dir[1, pair[side]] / "changes.patch").read_bytes()
    for path in review.rglob("*"):  # Nothing handed over names an arm, task or source.
        if path.is_file():
            text = path.read_text()
            assert "binary" not in text and task.name not in text and str(root) not in text, path
    assert "already exists" in cli("--review-export", results, review, code=2)

    scores_path = review / "scores.json"
    assert "Incomplete: no scores for 01" in cli("--review-report", key_path, scores_path, code=1)
    scores = json.loads(scores_path.read_text())
    side = "X" if pair["X"] == "binary" else "Y"
    other = "Y" if side == "X" else "X"

    def scored(name, **sides):
        path = root / name
        path.write_text(json.dumps({**scores, "scores": {"01": sides}}))
        return path

    one = scored("one.json", **{side: 5, other: 2})
    two = scored("two.json", **{side: 3.5, other: 4})
    read = quality.read_review(key_path, [one])
    assert read["by_task"][task.name] == {"pairs": 2, "median": 1.5, "better": 1, "worse": 0, "tied": 1}, read
    assert (read["x_higher"], read["y_higher"]) == ((1, 0) if side == "X" else (0, 1))
    assert quality.read_review(key_path, [one, two])["paired_candidate_minus_a"]["median"] == 0.625
    assert "better/worse/tied 1/0/1" in cli("--review-report", key_path, one)
    for bad in ({"X": 5, "Y": None}, {"X": 0, "Y": 3}, {"X": True, "Y": 3}, {"X": float("nan"), "Y": 3}):
        assert "needs X and Y" in _raises(quality.read_review, key_path, [scored("bad.json", **bad)])
    stray = root / "stray.json"
    stray.write_text(json.dumps({**scores, "review": "other"}))
    assert "different review" in _raises(quality.read_review, key_path, [stray])
    stray.write_text(json.dumps({**scores, "scores": {"99": {"X": 1, "Y": 1}}}))
    assert "unknown pairs" in _raises(quality.read_review, key_path, [stray])

    # Order is random per export, and an unusable source writes nothing.
    sides = set()
    for seed in range(12):
        folder = root / f"order-{seed}"
        exported = quality.export_review(results, folder, random.Random(seed))
        sides.add(json.loads(exported["key"].read_text())["pairs"]["01"]["X"])
    assert sides == {"a", "binary"}
    (run_dir[1, "a"] / "changes.patch").unlink()
    assert "predates" in _raises(quality.export_review, results, root / "missing")
    results.write_text(json.dumps({**data, "complete": False}))
    assert "incomplete" in _raises(quality.export_review, results, root / "missing")
    assert not (root / "missing").exists()

    planned = cli("--tasks", "quality", "--cinnamon", old, "--candidate-cinnamon", new, "--repeats", 1, "--dry-run")
    assert planned.count("arm binary") == planned.count("arm a") == 4 and str(new) in planned
    assert "needs --candidate-cinnamon" in cli("--candidate", "binary", "--dry-run", code=2)
    assert "one change at a time" in cli("--candidate", "explore", "--candidate-cinnamon", new, "--dry-run", code=2)
    default = cli("--dry-run", "--repeats", 1)
    assert default.count("arm b\n") == 4 and "quality-" not in default


def run(ab) -> None:
    with tempfile.TemporaryDirectory(prefix="cinnamon-quality-self-test-") as tmp:
        root = Path(tmp)
        for step, args in ((_metrics, (ab.quality,)), (_tasks, (ab, ab.quality, ab.quality_tasks)),
                           (_review, (ab, ab.quality, ab.quality_tasks))):
            folder = root / step.__name__
            folder.mkdir()
            step(*args, folder)
    print("quality self-test passed: diff metrics, reference and flawed solutions, blind review, two binaries")
