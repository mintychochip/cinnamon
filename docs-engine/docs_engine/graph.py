"""Impact graph, freshness ledger, and compact maintenance packet builder."""
from __future__ import annotations

from fnmatch import fnmatch
import json
from pathlib import Path
import subprocess
from typing import Any

from .config import DocsConfig


def _ledger_path(cfg: DocsConfig) -> Path:
    return cfg.state_dir / "ledger.json"


def load_ledger(cfg: DocsConfig) -> dict[str, Any]:
    path = _ledger_path(cfg)
    if path.exists():
        return json.loads(path.read_text(encoding="utf-8"))
    return {"schema_version": 1, "git_head": "", "pages": {}}


def save_ledger(cfg: DocsConfig, ledger: dict[str, Any]) -> Path:
    cfg.state_dir.mkdir(parents=True, exist_ok=True)
    path = _ledger_path(cfg)
    path.write_text(json.dumps(ledger, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    return path


def seed_ledger_from_facts(cfg: DocsConfig, facts: dict[str, Any]) -> dict[str, Any]:
    """Create a baseline ledger marking current pages and source hashes as reviewed."""
    source_hashes = facts["source_hashes"]
    pages_state: dict[str, Any] = {}
    for page in facts["pages"]:
        pages_state[page["slug"]] = {
            "page_sha": page["sha"],
            "mode": page["mode"],
            "sources": {src: source_hashes.get(src, "missing") for src in page["sources"]},
            "last_head": facts["git_head"],
            "last_status": "fresh",
        }
    return {
        "schema_version": 1,
        "git_head": facts["git_head"],
        "pages": pages_state,
    }


def detect_changed_files(
    root: Path, base: str | None = None, explicit: list[str] | None = None
) -> list[str]:
    if explicit is not None:
        return sorted({p.replace("\\", "/").removeprefix("./") for p in explicit if p})
    try:
        if base:
            proc = subprocess.run(
                ["git", "diff", "--name-only", f"{base}...HEAD"],
                cwd=root,
                capture_output=True,
                text=True,
                timeout=10,
            )
            if proc.returncode == 0:
                return sorted(
                    line.strip() for line in proc.stdout.splitlines() if line.strip()
                )
        # Fallback: uncommitted working-tree changes (tracked + staged).
        proc = subprocess.run(
            ["git", "diff", "--name-only", "HEAD"],
            cwd=root,
            capture_output=True,
            text=True,
            timeout=10,
        )
        if proc.returncode == 0:
            return sorted(
                {line.strip() for line in proc.stdout.splitlines() if line.strip()} | set(_untracked(root, []))
            )
    except OSError:
        pass
    return []


def _untracked(root: Path, paths: list[str]) -> list[str]:
    """Files git doesn't know yet; `git diff` leaves them out."""
    proc = subprocess.run(
        ["git", "ls-files", "-z", "-o", "--exclude-standard", "--", *paths],
        cwd=root, capture_output=True, text=True, timeout=10,
    )
    return [f for f in proc.stdout.split("\0") if f] if proc.returncode == 0 else []


def _git_diff_excerpt(
    root: Path, paths: list[str], base: str | None, max_lines: int, since: str = ""
) -> str:
    """Diff against `base`, or the working tree against `since` (the last reviewed commit)."""
    if not paths:
        return ""
    cmd = ["git", "diff", "--no-color", "-U2"]
    if base:
        cmd.append(f"{base}...HEAD")
    else:
        known = since and subprocess.run(
            ["git", "cat-file", "-e", f"{since}^{{commit}}"], cwd=root, capture_output=True, timeout=10
        ).returncode == 0
        cmd.append(since if known else "HEAD")
    cmd.append("--")
    cmd.extend(paths)
    try:
        proc = subprocess.run(
            cmd, cwd=root, capture_output=True, text=True, timeout=10
        )
        if proc.returncode != 0:
            return ""
        lines = proc.stdout.splitlines()
        for path in [] if base else _untracked(root, paths):
            new = (root / path).read_text(encoding="utf-8", errors="ignore").splitlines()
            lines += [f"diff --git a/{path} b/{path}", "new file", f"+++ b/{path}", *("+" + l for l in new)]
        if len(lines) > max_lines:
            return "\n".join(lines[:max_lines] + [f"... ({len(lines) - max_lines} more lines truncated)"])
        return "\n".join(lines)
    except OSError:
        return ""


def _source_matches(binding: str, changed: str) -> bool:
    if binding == changed:
        return True
    if changed.startswith(binding.rstrip("/") + "/"):
        return True
    if any(ch in binding for ch in "*?["):
        return fnmatch(changed, binding)
    return False


def build_plan(
    cfg: DocsConfig,
    facts: dict[str, Any],
    base: str | None = None,
    explicit_changed: list[str] | None = None,
) -> dict[str, Any]:
    """Compute reverse index, page freshness, uncovered items, and updater packets."""
    ledger = load_ledger(cfg)
    has_ledger = bool(ledger.get("pages"))
    ignore_globs = cfg.policy.get("ignore_globs", [])
    max_diff = int(cfg.policy.get("max_packet_diff_lines", 180))

    raw_changed = detect_changed_files(cfg.root, base=base, explicit=explicit_changed)
    changed_files = [
        p
        for p in raw_changed
        if not any(fnmatch(p, pat) for pat in ignore_globs)
    ]

    # Reverse index: source path -> list of bound page slugs.
    reverse_index: dict[str, list[str]] = {}
    for page in facts["pages"]:
        for src in page["sources"]:
            reverse_index.setdefault(src, []).append(page["slug"])

    source_hashes = facts["source_hashes"]
    packets_dir = cfg.state_dir / "packets"
    packets_dir.mkdir(parents=True, exist_ok=True)
    # Clear old packets so the directory reflects the current plan cleanly.
    for old in packets_dir.glob("*.json"):
        old.unlink()

    page_plans: list[dict[str, Any]] = []
    packets: list[dict[str, Any]] = []

    for page in facts["pages"]:
        slug = page["slug"]
        mode = page["mode"]
        sources = page["sources"]
        prev = ledger.get("pages", {}).get(slug, {})
        prev_sources = prev.get("sources", {})

        changed_by_git = [
            src
            for src in sources
            if any(_source_matches(src, ch) for ch in changed_files)
            # Uncommitted but already reviewed at this exact content.
            and not (
                explicit_changed is None
                and base is None
                and prev_sources.get(src) == source_hashes.get(src, "missing")
            )
        ]
        changed_by_hash = (
            [
                src
                for src in sources
                if prev_sources.get(src) != source_hashes.get(src, "missing")
            ]
            if prev  # A page with no entry has no baseline to differ from.
            else []
        )
        drifted_sources = sorted(set(changed_by_git) | set(changed_by_hash))

        if not page["exists"]:
            status = "missing_page"
        elif drifted_sources:
            if mode == "generated":
                status = "generated_drift"
            elif mode == "editorial":
                status = "stale_editorial"
            else:
                status = "impacted_assisted"
        else:
            status = "fresh"

        packet_path = ""
        if status in {"impacted_assisted", "stale_editorial"}:
            diff_targets = drifted_sources
            diff_excerpt = _git_diff_excerpt(cfg.root, diff_targets, base, max_diff, prev.get("last_head", ""))
            packet = {
                "schema_version": 1,
                "slug": slug,
                "mode": mode,
                "page_path": page["path"],
                "page_sha": page["sha"],
                "page_lines": page["lines"],
                "drifted_sources": drifted_sources,
                "git_base": base or "HEAD",
                "diff_excerpt": diff_excerpt,
                "grounding": {
                    "known_flags_count": len(facts["known_tokens"]["flags"]),
                    "known_commands_count": len(facts["known_tokens"]["slash_commands"]),
                    "deny_unknown_tokens": bool(cfg.policy.get("deny_unknown_tokens", True)),
                    "allow_up_to_date": bool(cfg.policy.get("require_up_to_date_marker", True)),
                },
            }
            pfile = packets_dir / f"{slug}.json"
            pfile.write_text(json.dumps(packet, indent=2) + "\n", encoding="utf-8")
            packet_path = pfile.relative_to(cfg.root).as_posix()
            packets.append(packet)

        page_plans.append(
            {
                "slug": slug,
                "title": page["title"],
                "group": page["group"],
                "mode": mode,
                "status": status,
                "sources": sources,
                "drifted_sources": drifted_sources,
                "packet_path": packet_path,
                "words": page["words"],
                "page_sha": page["sha"],
            }
        )

    # Uncovered items extracted from source without any doc mention.
    uncovered = {
        "slash_commands": [
            c["name"] for c in facts["slash_commands"] if not c["href"]
        ],
        "settings_keys": [
            k["name"] for k in facts["settings_keys"] if not k["doc_ref"]
        ],
        "env_vars": [
            e["name"] for e in facts["env_vars"] if not e["documented"]
        ],
    }

    counts = {
        "fresh": sum(1 for p in page_plans if p["status"] == "fresh"),
        "impacted_assisted": sum(1 for p in page_plans if p["status"] == "impacted_assisted"),
        "stale_editorial": sum(1 for p in page_plans if p["status"] == "stale_editorial"),
        "generated_drift": sum(1 for p in page_plans if p["status"] == "generated_drift"),
        "missing_page": sum(1 for p in page_plans if p["status"] == "missing_page"),
        "packets": len(packets),
    }

    plan = {
        "schema_version": 1,
        "git_head": facts["git_head"],
        "base_ref": base or "HEAD",
        "ledger_seeded": has_ledger,
        "changed_files": changed_files,
        "changed_files_ignored_count": len(raw_changed) - len(changed_files),
        "reverse_index": reverse_index,
        "counts": counts,
        "pages": page_plans,
        "packets": packets,
        "uncovered": uncovered,
    }
    cfg.state_dir.mkdir(parents=True, exist_ok=True)
    (cfg.state_dir / "plan.json").write_text(
        json.dumps(plan, indent=2, ensure_ascii=False) + "\n", encoding="utf-8"
    )
    return plan
