"""Isolated self-updating documentation worker cycle (Mintlify Runner Worker model)."""
from __future__ import annotations

from datetime import datetime, timezone
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import time
from typing import Any
import uuid

from .config import DocsConfig
from .extract import extract_facts, git_head, sha256_bytes, write_facts
from .graph import build_plan, load_ledger, save_ledger
from .proposals import (
    ProposalError,
    changed_docs,
    docs_dir,
    load_proposal,
    make_shadow,
    read_docs,
    render_diff,
    restore,
    save_proposal,
    write_changes,
)
from .updater import run_sync
from .verify import verify_all
from .viewer import build_viewer


def _runs_path(cfg: DocsConfig) -> Path:
    return cfg.state_dir / "runs.jsonl"


def _memory_path(cfg: DocsConfig) -> Path:
    return cfg.state_dir / "memory.json"


def load_runs(cfg: DocsConfig, limit: int = 50) -> list[dict[str, Any]]:
    path = _runs_path(cfg)
    if not path.exists():
        return []
    rows: list[dict[str, Any]] = []
    for line in path.read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            rows.append(json.loads(line))
        except json.JSONDecodeError:
            continue
    return list(reversed(rows[-limit:]))


def pending_runs(cfg: DocsConfig) -> list[dict[str, Any]]:
    return [r for r in load_runs(cfg, limit=0) if r.get("review_status") == "pending"]


def _write_runs(cfg: DocsConfig, runs_oldest_first: list[dict[str, Any]]) -> None:
    cfg.state_dir.mkdir(parents=True, exist_ok=True)
    text = "\n".join(json.dumps(r, ensure_ascii=False) for r in runs_oldest_first)
    tmp = _runs_path(cfg).with_suffix(".tmp")
    tmp.write_text((text + "\n") if text else "", encoding="utf-8")
    tmp.replace(_runs_path(cfg))


def append_run(cfg: DocsConfig, record: dict[str, Any]) -> None:
    cfg.state_dir.mkdir(parents=True, exist_ok=True)
    with _runs_path(cfg).open("a", encoding="utf-8") as fh:
        fh.write(json.dumps(record, ensure_ascii=False) + "\n")
    _update_memory(cfg)


def _update_memory(cfg: DocsConfig) -> dict[str, Any]:
    """Maintain shared-memory summary (Mintlify-style execution & review metrics)."""
    runs = load_runs(cfg, limit=500)
    total = len(runs)
    accepted = sum(1 for r in runs if r.get("review_status") == "approved")
    rejected_review = sum(1 for r in runs if r.get("review_status") == "rejected")
    mem = {
        "schema_version": 1,
        "updated_at": datetime.now(timezone.utc).isoformat(timespec="seconds"),
        "total_runs": total,
        "successful_runs": sum(1 for r in runs if r.get("verify_ok")),
        "total_regenerated": sum(len(r.get("regenerated", [])) for r in runs),
        "total_updated": sum(len(r.get("updated", [])) for r in runs),
        "total_up_to_date": sum(len(r.get("up_to_date", [])) for r in runs),
        "total_rollbacks": sum(1 for r in runs if r.get("rolled_back")),
        "review": {
            "approved": accepted,
            "rejected": rejected_review,
            "pending": sum(1 for r in runs if r.get("review_status") == "pending"),
            "accept_rate": round(accepted / (accepted + rejected_review), 3)
            if (accepted + rejected_review) > 0
            else None,
        },
        "last_run_id": runs[0]["run_id"] if runs else "",
        "last_trigger": runs[0]["trigger"] if runs else "",
    }
    _memory_path(cfg).write_text(json.dumps(mem, indent=2) + "\n", encoding="utf-8")
    return mem


def load_memory(cfg: DocsConfig) -> dict[str, Any]:
    path = _memory_path(cfg)
    if path.exists():
        try:
            return json.loads(path.read_text(encoding="utf-8"))
        except json.JSONDecodeError:
            pass
    return _update_memory(cfg)


def record_review_decision(cfg: DocsConfig, run_id: str, decision: str, note: str = "") -> dict[str, Any] | None:
    if decision not in {"approved", "rejected"}:
        raise ValueError("decision must be 'approved' or 'rejected'")
    path = _runs_path(cfg)
    if not path.exists():
        return None
    rows: list[dict[str, Any]] = []
    target: dict[str, Any] | None = None
    for line in path.read_text(encoding="utf-8").splitlines():
        if not line.strip():
            continue
        item = json.loads(line)
        if item.get("run_id") == run_id:
            item["review_status"] = decision
            item["reviewed_at"] = datetime.now(timezone.utc).isoformat(timespec="seconds")
            if note:
                item["review_note"] = note
            target = item
        rows.append(item)
    if target is None:
        return None
    _write_runs(cfg, rows)
    _update_memory(cfg)
    return target


def _failed_checks(report: dict[str, Any]) -> str:
    return "; ".join(f"{c['title']}: {c['detail']}" for c in report["checks"] if c["status"] == "fail")


def _source_state(cfg: DocsConfig, facts: dict[str, Any], slug: str) -> dict[str, str]:
    return {s: facts["source_hashes"].get(s, "missing") for s in cfg.pages[slug]["sources"]}


def calls_left_today(cfg: DocsConfig) -> int:
    today = datetime.now(timezone.utc).date().isoformat()
    used = sum(r.get("runner_calls", 0) for r in load_runs(cfg, limit=0) if r.get("timestamp", "").startswith(today))
    return int(cfg.updates.get("max_pages_per_day", 40)) - used


def _limit_packets(
    cfg: DocsConfig, facts: dict[str, Any], packets: list[dict[str, Any]]
) -> tuple[list[dict[str, Any]], list[str]]:
    """Keep a paid runner within its page limits; return (packets, deferred slugs)."""
    room = min(int(cfg.updates.get("max_pages_per_run", 4)), calls_left_today(cfg))
    attempts = load_ledger(cfg).get("attempts", {})
    keep: list[dict[str, Any]] = []
    deferred: list[str] = []
    for packet in packets:
        slug = packet["slug"]
        if packet["mode"] != "assisted":
            keep.append(packet)
            continue
        tried = attempts.get(slug, {})
        if tried.get("count", 0) >= 2 and tried.get("sources") == _source_state(cfg, facts, slug):
            continue  # Twice refused for this exact source; wait for the source to change.
        if room > 0:
            keep.append(packet)
            room -= 1
        else:
            deferred.append(slug)
    return keep, deferred


def _count_attempts(cfg: DocsConfig, facts: dict[str, Any], slugs: list[str]) -> None:
    if not slugs:
        return
    ledger = load_ledger(cfg)
    attempts = ledger.setdefault("attempts", {})
    for slug in slugs:
        sources = _source_state(cfg, facts, slug)
        old = attempts.get(slug, {})
        attempts[slug] = {"sources": sources, "count": old.get("count", 0) + 1 if old.get("sources") == sources else 1}
    save_ledger(cfg, ledger)


def _page_problem(work_cfg: DocsConfig, real_docs: Path, slug: str) -> str:
    """Why this page can't be published, or an empty string."""
    check = Path(__file__).resolve().parents[1] / "mdx_check.mjs"
    if (real_docs / "package.json").exists():
        proc = subprocess.run(
            ["node", str(check), str(real_docs), str(work_cfg.page_path(slug))],
            capture_output=True, text=True, timeout=60,
        )
        if proc.returncode != 0:
            return "MDX does not compile: " + proc.stderr.strip()[:300]
    report = verify_all(work_cfg, extract_facts(work_cfg))
    return "" if report["ok"] else _failed_checks(report)


def _merge_ledger(cfg: DocsConfig, entries: dict[str, Any]) -> None:
    if not entries:
        return
    ledger = load_ledger(cfg)
    ledger.setdefault("pages", {}).update(entries)
    save_ledger(cfg, ledger)


def _refresh_state(cfg: DocsConfig, base: str | None = None, rebuild_viewer: bool = True) -> dict[str, Any]:
    """Recompute facts, plan, verify and viewer so they describe the real working tree."""
    facts = extract_facts(cfg)
    write_facts(cfg, facts)
    plan = build_plan(cfg, facts, base=base)
    report = verify_all(cfg, facts)
    if rebuild_viewer:
        build_viewer(cfg, facts, plan, report)
    return plan


def approve_run(cfg: DocsConfig, run_id: str, note: str = "") -> dict[str, Any] | None:
    """Apply a pending staged proposal to the working tree, then record the approval.

    A worktree run is already committed on its branch, so approval only records
    the decision and a person merges the branch.
    """
    run = next((r for r in load_runs(cfg, limit=0) if r.get("run_id") == run_id), None)
    if run is None:
        return None
    if run.get("review_status") != "pending":
        raise ProposalError(f"run is {run.get('review_status', 'none')}, not pending")
    if run.get("kind") == "draft":
        from .gaps import apply_draft

        cfg = apply_draft(cfg, run_id)
    elif run.get("isolation") == "stage":
        bases, changes, entries = load_proposal(cfg, run_id)
        backups = write_changes(cfg, bases, changes)
        try:
            report = verify_all(cfg, extract_facts(cfg))
            if not report["ok"]:
                raise ProposalError("verification failed, nothing applied: " + _failed_checks(report))
            _merge_ledger(cfg, entries)
        except Exception:
            restore(backups)
            raise
    updated = record_review_decision(cfg, run_id, "approved", note=note)
    _refresh_state(cfg)
    return updated


def _supersede_pending(cfg: DocsConfig, run_id: str, files: list[str]) -> None:
    rows = list(reversed(load_runs(cfg, limit=0)))
    for row in rows:
        if row.get("review_status") == "pending" and row.get("isolation") == "stage" and set(files) & set(row.get("files", [])):
            row["review_status"] = "superseded"
            row["superseded_by"] = run_id
    _write_runs(cfg, rows)


def _render_auto_block(kind: str, facts: dict[str, Any]) -> str | None:
    """Deterministic zero-LLM markdown generator for explicit auto-sync blocks."""
    if kind == "settings":
        rows = facts.get("settings_keys", [])
        lines = [f"- `{k['name']}` — {k['description']}" if k.get("description") else f"- `{k['name']}`" for k in rows]
        return "\n".join(lines) if lines else "- _No settings keys extracted._"
    if kind == "cli_flags":
        rows = facts.get("cli", {}).get("options", [])
        lines = [f"- `{o['flag']}` — {o['description']}" if o.get("description") else f"- `{o['flag']}`" for o in rows]
        return "\n".join(lines) if lines else "- _No CLI options extracted._"
    if kind == "slash_commands":
        rows = facts.get("slash_commands", [])
        lines = [f"- `/{c['name']}` — {c['description']}" for c in rows]
        return "\n".join(lines) if lines else "- _No slash commands extracted._"
    if kind == "env_vars":
        rows = facts.get("env_vars", [])
        lines = [f"- `{e['name']}` ({', '.join(e['files'][:2])})" for e in rows]
        return "\n".join(lines) if lines else "- _No environment variables extracted._"
    return None


AUTO_BLOCK_RE = re.compile(
    # {/* ... */} is the MDX comment form; <!-- ... --> only works in plain Markdown.
    r"((?:<!--|\{/\*)\s*docs-engine:auto:([a-z0-9_]+)\s*(?:-->|\*/\})\n)(.*?)"
    r"(\n(?:<!--|\{/\*)\s*/docs-engine:auto:\2\s*(?:-->|\*/\}))",
    re.DOTALL,
)


def apply_auto_blocks(text: str, facts: dict[str, Any]) -> tuple[str, list[str]]:
    """Refresh any <!-- docs-engine:auto:<kind> --> regions strictly from facts IR."""
    updated_kinds: list[str] = []

    def repl(match: re.Match[str]) -> str:
        open_tag, kind, old_body, close_tag = match.groups()
        new_body = _render_auto_block(kind, facts)
        if new_body is None or new_body == old_body:
            return match.group(0)
        updated_kinds.append(kind)
        return f"{open_tag}{new_body}{close_tag}"

    return AUTO_BLOCK_RE.sub(repl, text), updated_kinds


def _run_generator_script(cfg: DocsConfig, work_root: Path) -> list[str]:
    """Run configured deterministic generator script (e.g. generate-references.py)."""
    gen_script = cfg.backend.get("generator_script")
    if not gen_script:
        return []
    script_path = work_root / gen_script
    if not script_path.exists():
        return []
    proc = subprocess.run(
        ["python3", str(script_path)],
        cwd=work_root,
        capture_output=True,
        text=True,
        timeout=30,
    )
    if proc.returncode != 0:
        raise RuntimeError(f"generator failed: {(proc.stderr or proc.stdout).strip()[:300]}")
    changed: list[str] = []
    for line in proc.stdout.splitlines():
        if line.startswith("generated "):
            changed.append(line.removeprefix("generated ").strip())
    return changed


def _create_worktree(repo_root: Path, run_id: str) -> tuple[Path, str]:
    branch = f"docsync/{run_id}"
    wt_root = repo_root / ".git" / "docsync-worktrees" / run_id
    # Use a sibling inside /tmp if .git isn't writable or keep under state dir cleanly.
    if wt_root.exists():
        shutil.rmtree(wt_root)
    wt_root.parent.mkdir(parents=True, exist_ok=True)
    proc = subprocess.run(
        ["git", "worktree", "add", "-b", branch, str(wt_root), "HEAD"],
        cwd=repo_root,
        capture_output=True,
        text=True,
        timeout=20,
    )
    if proc.returncode != 0:
        raise RuntimeError(f"git worktree add failed: {proc.stderr.strip()}")
    return wt_root, branch


def _cleanup_worktree(repo_root: Path, wt_root: Path, branch: str, keep_branch: bool) -> None:
    subprocess.run(
        ["git", "worktree", "remove", "--force", str(wt_root)],
        cwd=repo_root,
        capture_output=True,
        text=True,
        timeout=15,
    )
    if wt_root.exists():
        shutil.rmtree(wt_root, ignore_errors=True)
    if not keep_branch:
        subprocess.run(
            ["git", "branch", "-D", branch],
            cwd=repo_root,
            capture_output=True,
            text=True,
            timeout=10,
        )


def _commit_worktree(wt_root: Path, docs: Path, message: str) -> str:
    subprocess.run(["git", "add", "-A", "--", str(docs)], cwd=wt_root, check=True, capture_output=True, timeout=10)
    status = subprocess.run(
        ["git", "diff", "--cached", "--name-only"], cwd=wt_root, capture_output=True, text=True, timeout=10
    )
    if not status.stdout.strip():
        return ""
    env = dict(os.environ)
    env.setdefault("GIT_AUTHOR_NAME", "docsync")
    env.setdefault("GIT_AUTHOR_EMAIL", "docsync@local")
    env.setdefault("GIT_COMMITTER_NAME", "docsync")
    env.setdefault("GIT_COMMITTER_EMAIL", "docsync@local")
    subprocess.run(
        ["git", "commit", "-m", message],
        cwd=wt_root,
        env=env,
        check=True,
        capture_output=True,
        timeout=15,
    )
    head = subprocess.run(
        ["git", "rev-parse", "--short", "HEAD"], cwd=wt_root, capture_output=True, text=True, timeout=5
    )
    return head.stdout.strip()


def run_worker_cycle(
    cfg: DocsConfig,
    trigger: str = "manual",
    isolation: str = "stage",
    runner: str = "mock",
    runner_cmd: list[str] | None = None,
    auto_regen: bool = True,
    auto_blocks: bool = True,
    base: str | None = None,
    explicit_changed: list[str] | None = None,
    rebuild_viewer: bool = True,
) -> dict[str, Any]:
    """Execute one complete self-updating documentation run in the current worker process."""
    if isolation not in {"stage", "inplace", "worktree"}:
        raise ValueError(f"unsupported isolation mode: {isolation}")

    started = time.monotonic()
    ts = datetime.now(timezone.utc).isoformat(timespec="seconds")
    run_id = datetime.now(timezone.utc).strftime("%Y%m%d-%H%M%S") + "-" + uuid.uuid4().hex[:6]

    wt_root: Path | None = None
    shadow: tempfile.TemporaryDirectory[str] | None = None
    branch = commit_sha = proposal_dir = diff_text = ""
    keep_branch = rolled_back = False
    review_status = "none"
    regenerated: list[str] = []
    auto_block_updates: list[str] = []
    updated_slugs: list[str] = []
    by_status: dict[str, list[str]] = {"up_to_date": [], "rejected": [], "skipped": []}
    errors: list[str] = []
    deferred: list[str] = []
    failed: list[str] = []
    notes: dict[str, str] = {}
    runner_calls = 0
    changes: dict[str, bytes] = {}
    changed_files = explicit_changed or []
    verify_report: dict[str, Any] = {"ok": False, "counts": {"pass": 0, "warn": 0, "fail": 1}}

    try:
        # 1. Work away from the repo: a branch worktree, or a shadow copy of the docs.
        if isolation == "worktree":
            wt_root, branch = _create_worktree(cfg.root, run_id)
            work_cfg = DocsConfig(root=wt_root, config_path=cfg.config_path, raw=cfg.raw)
        else:
            shadow = tempfile.TemporaryDirectory(prefix="docsync-")
            work_cfg = make_shadow(cfg, Path(shadow.name))
        before = read_docs(work_cfg)

        # 2. Regenerate deterministic pages.
        if auto_regen:
            regenerated = _run_generator_script(work_cfg, work_cfg.root)
        facts = extract_facts(work_cfg)
        facts["git_head"] = git_head(cfg.root)

        # 3. Refresh explicit <!-- docs-engine:auto:<kind> --> blocks from facts IR.
        if auto_blocks:
            for page in facts["pages"]:
                path = work_cfg.page_path(page["slug"])
                if page["mode"] == "generated" or not path.exists():
                    continue
                old_text = path.read_text(encoding="utf-8")
                new_text, kinds = apply_auto_blocks(old_text, facts)
                if kinds:
                    path.write_text(new_text, encoding="utf-8")
                    auto_block_updates.append(f"{page['slug']} ({','.join(kinds)})")
                    updated_slugs.append(page["slug"])

        # 4. Plan impacted pages against the real repo and its ledger, then run the updater.
        plan = build_plan(cfg, facts, base=base, explicit_changed=explicit_changed)
        changed_files = plan["changed_files"]
        packets = plan["packets"]
        if runner != "mock":
            packets, deferred = _limit_packets(cfg, facts, packets)
            runner_calls = sum(1 for p in packets if p["mode"] == "assisted")
        pages_before = {
            p["slug"]: work_cfg.page_path(p["slug"]).read_bytes()
            for p in packets
            if work_cfg.page_path(p["slug"]).exists()
        }
        results = run_sync(work_cfg, facts, {"packets": packets}, runner=runner, command=runner_cmd, apply=True)

        # Check each model edit on its own, so one bad page can't sink the others.
        edited = {r.slug: work_cfg.page_path(r.slug).read_bytes() for r in results if r.status == "updated"}
        for slug in edited:
            work_cfg.page_path(slug).write_bytes(pages_before[slug])
        for r in results:
            if r.slug in edited:
                path = work_cfg.page_path(r.slug)
                path.write_bytes(edited[r.slug])
                if problem := _page_problem(work_cfg, docs_dir(cfg), r.slug):
                    path.write_bytes(pages_before[r.slug])
                    r.status, r.reason = "rejected", problem
        for r in results:
            if r.status == "updated" and r.slug not in updated_slugs:
                updated_slugs.append(r.slug)
            elif r.status in by_status:
                by_status[r.status].append(r.slug)
            if r.status == "updated":
                notes[r.slug] = r.reason
            if r.status == "error":
                failed.append(r.slug)
            if r.status in {"rejected", "error"}:
                errors.append(f"{r.slug}: {r.reason}")
        _count_attempts(cfg, facts, by_status["rejected"])
        # The mock runner reviews nothing, so it never marks a source as reviewed.
        entries = {} if runner == "mock" else load_ledger(work_cfg).get("pages", {})
        reviewed = {slug: e for slug, e in entries.items() if slug in by_status["up_to_date"]}
        # Remember where unaffected pages stand, so a later commit still shows as a change.
        if explicit_changed is None and base is None:
            known = load_ledger(cfg).get("pages", {})
            for page in plan["pages"]:
                slug = page["slug"]
                if page["status"] == "fresh" and slug not in known:
                    reviewed[slug] = {
                        "page_sha": page["page_sha"],
                        "mode": page["mode"],
                        "sources": _source_state(cfg, facts, slug),
                        "last_head": facts["git_head"],
                        "last_status": "baseline",
                    }
        proposed = {r.slug: entries[r.slug] for r in results if r.status == "updated" and r.slug in entries}

        # 5. Verify the edited copy, never the untouched repo.
        after = read_docs(work_cfg)
        changes = changed_docs(before, after)
        diff_text = render_diff(before, changes)
        verify_report = verify_all(work_cfg, extract_facts(work_cfg))

        # 6. Publish verified changes the way this isolation mode calls for.
        if not verify_report["ok"]:
            errors.append("verification failed, edits discarded: " + _failed_checks(verify_report))
            rolled_back = bool(changes) and isolation != "stage"
        elif changes:
            files = list(changes)
            if isolation == "worktree" and wt_root is not None:
                commit_sha = _commit_worktree(
                    wt_root, docs_dir(work_cfg), f"docs: self-update ({', '.join(updated_slugs or regenerated)}) [{run_id}]"
                )
                keep_branch = bool(commit_sha)
                review_status = "pending" if commit_sha else "none"
            elif isolation == "inplace":
                now = read_docs(cfg)
                for rel in files:
                    if now.get(rel) != before.get(rel):  # Someone edited it meanwhile; theirs wins.
                        del changes[rel]
                        slug = Path(rel).stem
                        proposed.pop(slug, None)
                        errors.append(f"{slug}: edited during the run, update skipped")
                if changes:
                    diff_text = render_diff(before, changes)
                    bases = {p: sha256_bytes(before[p]) if p in before else None for p in changes}
                    write_changes(cfg, bases, changes)
                    review_status = "auto_applied"
                reviewed |= proposed
            else:
                runs = load_runs(cfg, limit=0)
                was_rejected = any(
                    r.get("review_status") == "rejected" and r.get("diff_sha") == sha256_bytes(diff_text.encode())
                    for r in runs
                )
                waiting = trigger == "scheduled_audit" and any(
                    r.get("review_status") == "pending" and set(files) & set(r.get("files", [])) for r in runs
                )
                # Don't re-ask about a rejected edit, or let an audit replace one under review.
                if not was_rejected and not waiting:
                    pdir = save_proposal(cfg, run_id, before, changes, proposed)
                    proposal_dir = pdir.relative_to(cfg.root).as_posix()
                    _supersede_pending(cfg, run_id, files)
                    review_status = "pending"
        if verify_report["ok"]:
            _merge_ledger(cfg, reviewed)
    except Exception as exc:
        errors.append(str(exc))
        verify_report = {"ok": False, "counts": {"pass": 0, "warn": 0, "fail": 1}}
    finally:
        if wt_root is not None:
            _cleanup_worktree(cfg.root, wt_root, branch, keep_branch=keep_branch)
        if shadow is not None:
            shadow.cleanup()

    record = {
        "schema_version": 1,
        "run_id": run_id,
        "timestamp": ts,
        "pid": os.getpid(),
        "trigger": trigger,
        "isolation": isolation,
        "runner": runner,
        "duration_ms": int((time.monotonic() - started) * 1000),
        "changed_files": changed_files,
        "files": list(changes),
        "regenerated": regenerated,
        "auto_block_updates": auto_block_updates,
        "updated": updated_slugs,
        "up_to_date": by_status["up_to_date"],
        "rejected": by_status["rejected"],
        "skipped": by_status["skipped"],
        "deferred": deferred,
        "failed": failed,
        "notes": notes,
        "git_head": git_head(cfg.root),
        "runner_calls": runner_calls,
        "errors": errors,
        "verify_ok": bool(verify_report["ok"]),
        "verify_counts": verify_report["counts"],
        "rolled_back": rolled_back,
        "branch": branch if keep_branch else "",
        "commit_sha": commit_sha,
        "proposal_dir": proposal_dir,
        "diff_sha": sha256_bytes(diff_text.encode()) if diff_text else "",
        "diff_preview": diff_text[:6000],
        "review_status": review_status,
    }
    # A timer finding nothing isn't history; logging it would bury real runs.
    if trigger != "scheduled_audit" or changes or not record["verify_ok"]:
        append_run(cfg, record)
    try:
        _refresh_state(cfg, base=base, rebuild_viewer=rebuild_viewer)
    except Exception as exc:  # The run is already recorded; a stale viewer isn't a failed run.
        print(f"state refresh failed: {exc}", file=sys.stderr)
    return record
