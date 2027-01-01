"""One unattended update for a clean CI checkout. The pull request is the review."""
from __future__ import annotations

from pathlib import Path
import re
import subprocess
from typing import Any

from .config import DocsConfig, load_config
from .gaps import find_uncovered, run_gap_cycle
from .worker import approve_run, load_runs, run_worker_cycle


class CiError(Exception):
    """Nothing should be published; the same commits are handled by a later run."""


def _plain(text: str, limit: int = 300) -> str:
    """Model text for a public page: one line, no mentions, links, images or HTML."""
    text = re.sub(r"[@<>\[\]()#|`]", " ", text)
    text = re.sub(r"https?:\S+", " ", text)
    return " ".join(text.split())[:limit]


def _added_since(root: Path, base: str) -> set[str]:
    proc = subprocess.run(
        ["git", "diff", "--name-only", "-z", "--diff-filter=A", f"{base}...HEAD"],
        cwd=root, capture_output=True, text=True, timeout=30,
    )
    if proc.returncode != 0:
        raise CiError(f"cannot compare with {base}: {proc.stderr.strip()[:200]}")
    return {f for f in proc.stdout.split("\0") if f}


def run_ci(cfg: DocsConfig, base: str, provider: str = "", model: str = "") -> str:
    """Update docs for base...HEAD in the working tree; return the pull request body."""
    added = _added_since(cfg.root, base)
    srn = dict(cfg.updates.get("srn", {}))
    if provider:
        srn |= {"provider": provider, "model": model}
    limit = int(cfg.updates.get("ci_max_pages", 12))
    settings = {**cfg.updates, "srn": srn, "max_pages_per_run": limit, "max_pages_per_day": 1000}

    def configured(raw: dict[str, Any]) -> DocsConfig:
        return DocsConfig(root=cfg.root, config_path=cfg.config_path, raw={**raw, "updates": settings})

    cfg = configured(cfg.raw)
    run = run_worker_cycle(cfg, trigger="ci", isolation="inplace", runner="srn", base=base, rebuild_viewer=False)
    if not run["verify_ok"] or run["failed"]:
        raise CiError("update failed: " + "; ".join(run["errors"]))

    drafts: list[dict[str, Any]] = []
    left: list[str] = []
    new = added & set(find_uncovered(cfg))
    if new:
        found = run_gap_cycle(cfg, trigger="ci", only=new)
        if found["failed"]:
            raise CiError("drafting failed: " + "; ".join(found["errors"]))
        left = found["waiting"]
        for draft in [r for r in reversed(load_runs(cfg, limit=0)) if r.get("kind") == "draft" and r["review_status"] == "pending"]:
            approve_run(configured(load_config(cfg.config_path, root=cfg.root).raw), draft["run_id"], note="opened as a pull request")
            drafts.append(draft)

    lines = [
        f"Docs for the source changes in `{base[:12]}...{run['git_head']}`, written by docs-engine.",
        "",
        "Each edit uses known flags and commands, compiles and passes the docs checks. "
        "Those checks can't tell whether a sentence is true, so read it before merging.",
    ]

    def section(title: str, rows: list[str]) -> None:
        if rows:
            lines.extend(["", f"### {title}", "", *(f"- {r}" for r in rows)])

    section("Updated", [f"`{s}`: {_plain(run['notes'].get(s, '')) or 'refreshed from source'}" for s in run["updated"]])
    section("Regenerated", [f"`{p}`" for p in run["regenerated"]])
    section("New", [f"{_plain(d['title'])}: {_plain(d.get('summary', '')) or 'see the diff'}" for d in drafts])
    section("Needs a person", [
        *(f"`{s}` is hand-written and its source changed" for s in run["skipped"]),
        *(f"`{s}`: the suggested edit failed a check and was dropped" for s in run["rejected"]),
        *(f"`{s}` was not checked, because this run reached its limit" for s in run["deferred"]),
        *(f"`{s}` has new source that is not documented yet" for s in left),
    ])
    return "\n".join(lines) + "\n"
