"""Agentic docs loop, after the behavior Mintlify describes for Autopilot.

An srn agent with tools researches the change in a sandboxed checkout, decides
whether docs need an edit, and cites the source behind each claim. Everything it
leaves behind is untrusted: only docs files are taken, and they are checked out
here, outside the sandbox, before a patch is written for a separate publish job.
"""
from __future__ import annotations

from contextlib import nullcontext
from datetime import date, datetime, timezone
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
from typing import Any

from . import decisions, readable
from .checks import (
    _dense_blocks,
    _drop_ignored,
    _heaviest_page,
    _prepare_workspace,
    _snapshot_hashes,
    _snapshot_tree,
    check_evidence,
    collect_changes,
    placement_notes,
    render_allowed_diff,
    run_generator,
    validate_changes,
)
from .config import DocsConfig
from .context import (
    AutopilotError,
    REVISION_MARKER_RE,
    _load_json,
    _load_json_list,
    autopilot_settings,
    collect_changed_files,
    collect_commits,
    extract_code_owners,
    format_preferences_file,
    load_preferences,
    merge_preferences,
    parse_revision_round,
    preferences_path,
    sanitize_public_text,
)
from .decisions import Decider
from .extract import git_head
from .keyproxy import ENDPOINTS, key_proxy
from .prompts import _build_repair_prompt, _build_revise_prompt, _build_run_prompt

# Where the decision model's answers start to count, from tests on this repository's
# own history: no change readers could see scored below NOTICEABLE, and no true
# claim scored below DOUBTFUL.
NOTICEABLE = 0.2
DOUBTFUL = 0.25


def quiet_commits(cfg: DocsConfig, commits: list[dict[str, Any]], decider: Decider) -> list[dict[str, str]] | None:
    """If no commit is likely to matter to readers, say so per commit. None means the agent should look."""
    if not decider.ready or not commits or len(commits) > 30:
        return None

    def odds(commit: dict[str, Any]) -> float | None:
        show = lambda *args: subprocess.run(
            ["git", "show", "--format=", *args, commit["sha"]], cwd=cfg.root, capture_output=True, text=True, errors="ignore", timeout=30
        ).stdout
        change = f"{commit['subject']}\n{commit['body']}\nFiles:\n{show('--stat=100')[:1500]}\nDiff:\n{show('-U1')[:10_000]}"
        return decisions.noticeable(decider, change)

    found = decisions.each(odds, commits)
    if any(p is None or p >= NOTICEABLE for p in found):
        return None
    gen = cfg.backend.get("generator_script")
    if gen and (cfg.root / gen).exists():
        if subprocess.run(["python3", str(cfg.root / gen), "--check"], cwd=cfg.root, capture_output=True, timeout=30).returncode != 0:
            return None  # Reference pages are out of date whatever the commits look like.
    return [
        {"area": f"{c['sha']} {c['subject']}"[:100], "reason": f"Readers are unlikely to notice this change ({p:.0%} chance)."}
        for c, p in zip(commits, found)
    ]


def parse_agent_report(output: str) -> dict[str, Any]:
    """Extract the trailing JSON report from an agent's stdout."""
    text = output.strip()
    if not text:
        return {}
    # Prefer fenced ```json ... ``` blocks from the end.
    for m in reversed(list(re.finditer(r"```(?:json)?\s*\n(.*?)\n```", text, re.DOTALL))):
        try:
            obj = json.loads(m.group(1).strip())
            if isinstance(obj, dict) and ("decision" in obj or "summary" in obj):
                return obj
        except ValueError:
            continue
    # Fallback: try full output as JSON.
    try:
        obj = json.loads(text)
        if isinstance(obj, dict):
            return obj
    except ValueError:
        pass
    # Fallback: find last balanced top-level JSON object containing "decision" or "summary".
    decoder = json.JSONDecoder()
    for idx in range(len(text) - 1, -1, -1):
        if text[idx] != "{":
            continue
        try:
            obj, _ = decoder.raw_decode(text[idx:])
            if isinstance(obj, dict) and ("decision" in obj or "summary" in obj):
                return obj
        except ValueError:
            continue
    return {}


def invoke_agent(
    workspace: Path,
    prompt: str,
    *,
    mode: str,
    repair: bool = False,
    runner: str = "srn",
    runner_cmd: list[str] | None = None,
    srn_settings: dict[str, Any] | None = None,
    sandbox: bool = True,
    sandbox_network: str = "off",
    limit_tokens: str = "1500k",
    limit_cost: str = "",
    timeout_s: int = 900,
    env: dict[str, str] | None = None,
    endpoint: str = "",
) -> str:
    """Run an agent with tools inside `workspace` and return its final stdout message."""
    if runner == "command":
        if not runner_cmd:
            raise AutopilotError("command runner requires --runner-cmd")
        payload = json.dumps({"mode": mode, "workspace": str(workspace), "prompt": prompt, "repair": repair})
        proc = subprocess.run(
            runner_cmd,
            input=payload,
            cwd=workspace,
            capture_output=True,
            text=True,
            timeout=timeout_s,
            env=env,
        )
        if proc.returncode != 0:
            raise AutopilotError(f"agent command exited {proc.returncode}: {(proc.stderr or proc.stdout).strip()[-400:]}")
        return proc.stdout

    if runner != "srn":
        raise AutopilotError(f"unsupported autopilot runner: {runner}")

    settings = srn_settings or {}
    # Note: deliberately NO --no-tools and NO --system-file (which implies --no-tools),
    # so the agent can actually read source files, tests, docs, and run checks inside the sandbox.
    cmd = ["cin", "-p"]
    if sandbox:
        cmd.extend(["--sandbox", "--sandbox-network", sandbox_network])
    if endpoint:
        cmd.extend(["--base-url", endpoint])
    for key in ("model", "thinking") if endpoint else ("provider", "model", "thinking"):
        if settings.get(key):
            cmd.extend([f"--{key}", str(settings[key])])
    if limit_tokens:
        cmd.extend(["--limit-tokens", str(limit_tokens)])
    if limit_cost:
        cmd.extend(["--limit-cost", str(limit_cost)])

    proc = subprocess.run(
        cmd,
        input=prompt,
        cwd=workspace,
        capture_output=True,
        text=True,
        timeout=timeout_s,
        env=env,
    )
    if proc.returncode != 0:
        raise AutopilotError(f"srn agent exited {proc.returncode}: {(proc.stderr or proc.stdout).strip()[-400:]}")
    return proc.stdout


def _render_pr_body(
    *,
    base: str,
    head: str,
    decision: str,
    report: dict[str, Any],
    changed_doc_paths: list[str],
    owners: list[str],
    warnings: list[str],
    blocked_paths: list[str],
    repair_rounds: int,
    is_daily: bool,
    evidence: list[dict[str, Any]],
) -> str:
    trigger_label = "daily check" if is_daily else "commits on main"
    summary = sanitize_public_text(str(report.get("summary", "")), 400)
    lines = [
        f"Docs autopilot check ({trigger_label}) for `{base[:12]}...{head[:12]}`.",
        "",
    ]
    if summary:
        lines.extend([summary, ""])
    if decision == "no_change":
        lines.append("Result: no documentation changes needed.")
    else:
        lines.append(
            "Reply with review comments on this PR and the autopilot will revise it "
            "(up to the configured round limit). Read carefully before merging."
        )
    if owners:
        lines.extend(["", f"Code owners: {', '.join(sanitize_public_text(o, 40) for o in owners)}"])
    if changed_doc_paths:
        lines.extend(["", "### Changed files", ""])
        lines.extend(f"- `{p}`" for p in changed_doc_paths)

    if evidence:
        lines.extend(["", "### Evidence", "", "Each quote was found in the source. Whether it proves the claim is for you to judge.", ""])
        lines.extend(
            f"- {e['page']}: {e['claim']} (`{e['file']}:{e['line']}`)" + (" **Check this one.**" if e.get("doubtful") else "") for e in evidence[:40]
        )

    checked = report.get("checked")
    if isinstance(checked, list) and checked:
        lines.extend(["", "### Checked", ""])
        for row in checked[:20]:
            if isinstance(row, dict):
                area = sanitize_public_text(str(row.get("area", "")), 100)
                reason = sanitize_public_text(str(row.get("reason", "")), 220)
                if area:
                    lines.append(f"- `{area}`: {reason}" if reason else f"- `{area}`")

    needs_review = [sanitize_public_text(str(x), 240) for x in (report.get("needs_review") or []) if str(x).strip()]
    if warnings or blocked_paths or needs_review:
        lines.extend(["", "### Needs a person", ""])
        for item in needs_review[:15]:
            lines.append(f"- {item}")
        for w in warnings[:10]:
            lines.append(f"- Warning: {sanitize_public_text(w, 240)}")
        for b in blocked_paths[:10]:
            lines.append(f"- Ignored out-of-scope edit attempt: `{sanitize_public_text(b, 120)}`")
    if repair_rounds:
        lines.extend(["", f"_Validation repair rounds used: {repair_rounds}_"])
    return "\n".join(lines) + "\n"


def _render_revision_reply(
    *,
    decision: str,
    report: dict[str, Any],
    changed_doc_paths: list[str],
    revision_round: int,
    max_revisions: int,
    warnings: list[str],
    blocked_paths: list[str],
    added_preferences: list[str],
) -> str:
    marker = f"<!-- docs-autopilot-revision: {revision_round} -->"
    summary = sanitize_public_text(str(report.get("summary", "")), 400) or (
        "Updated docs based on review feedback." if changed_doc_paths else "No changes made."
    )
    lines = [marker, f"**Autopilot revision {revision_round}/{max_revisions}:** {summary}"]
    changes = [sanitize_public_text(str(x), 220) for x in (report.get("changes") or []) if str(x).strip()]
    if changes:
        lines.extend(["", *(f"- {c}" for c in changes[:15])])
    elif changed_doc_paths:
        lines.extend(["", *(f"- `{p}`" for p in changed_doc_paths)])
    if added_preferences:
        lines.extend(["", "Saved for future PRs:"])
        lines.extend(f"- {p}" for p in added_preferences)
    if warnings:
        lines.extend(["", *(f"- Warning: {sanitize_public_text(w, 240)}" for w in warnings[:10])])
    if blocked_paths:
        lines.extend(["", *(f"- Ignored out-of-scope edit attempt: `{sanitize_public_text(b, 120)}`" for b in blocked_paths[:10])])
    if decision == "no_change" and not changed_doc_paths:
        lines.extend(["", "_No files changed in this round._"])
    return "\n".join(lines) + "\n"


def _write_outputs(out_dir: Path | None, patch: str, body: str, meta: dict[str, Any], body_name: str = "body.md") -> None:
    if out_dir is None:
        return
    key = os.environ.get("DOCS_API_KEY", "")
    if key and any(key in text for text in (patch, body, json.dumps(meta))):
        raise AutopilotError("the model key appeared in the output; nothing was written")
    out_dir.mkdir(parents=True, exist_ok=True)
    (out_dir / "docs.patch").write_text(patch, encoding="utf-8")
    (out_dir / body_name).write_text(body, encoding="utf-8")
    (out_dir / "meta.json").write_text(json.dumps(meta, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")


def _audit_pages(cfg: DocsConfig, count: int, today: date | None = None) -> list[str]:
    """Rotate through the pages, so each one is rechecked regularly."""
    pages = [s for s in cfg.nav_page_order() if cfg.pages[s]["mode"] != "generated"]
    start = (today or datetime.now(timezone.utc).date()).toordinal() * count
    return [pages[(start + i) % len(pages)] for i in range(min(count, len(pages)))]


def _agent_loop(
    cfg: DocsConfig, prompt: str, *, mode: str, max_repair_rounds: int, srn_settings: dict[str, Any],
    decider: Decider, rewriting: bool = False, **invoke: Any
) -> dict[str, Any]:
    """Run the agent and its repair rounds; return checked results or raise AutopilotError."""
    key = os.environ.get("DOCS_API_KEY", "")
    env = {k: os.environ[k] for k in ("PATH", "LANG", "LC_ALL", "TERM", "USER") if k in os.environ}
    pref_rel = preferences_path(cfg).relative_to(cfg.root).as_posix()
    with tempfile.TemporaryDirectory(prefix="docs-autopilot-") as tmp:
        agent_root = Path(tmp) / "workspace"
        _prepare_workspace(cfg.root, agent_root)
        before_hashes = _snapshot_hashes(agent_root)
        before_docs = _snapshot_tree(agent_root)
        run_generator(cfg, agent_root)
        generated = _snapshot_tree(agent_root)

        proxy: Any = nullcontext(("", ""))
        if key and invoke["runner"] == "srn":
            upstream = os.environ.get("DOCS_BASE_URL") or ENDPOINTS.get(str(srn_settings.get("provider", "")))
            if not upstream:
                raise AutopilotError(f"no endpoint known for provider {srn_settings.get('provider')!r}; set DOCS_BASE_URL")
            if not srn_settings.get("model"):
                raise AutopilotError("set DOCS_MODEL: a key-proxied run needs an explicit model")
            proxy = key_proxy(upstream, key)
            home = Path(tmp) / "home"
            home.mkdir()
            env["HOME"] = str(home)
        else:  # A local run uses the sign-in srn already has.
            env |= {k: os.environ[k] for k in ("HOME", "XDG_CONFIG_HOME", "XDG_STATE_HOME", "XDG_RUNTIME_DIR") if k in os.environ}

        rounds = 0
        current = prompt
        judged: dict[tuple[str, str], float | None] = {}
        with proxy as (endpoint, token):
            if token:
                # Releases before the rename read the second name.
                env |= {"SAIREN_API_KEY": token, "CINNAMON_API_KEY": token}
            while True:
                try:
                    output = invoke_agent(
                        agent_root, current, mode=mode, repair=rounds > 0, srn_settings=srn_settings, env=env, endpoint=endpoint, **invoke
                    )
                except subprocess.TimeoutExpired as exc:
                    raise AutopilotError(f"the agent ran out of time after {exc.timeout:.0f} s") from exc
                report = parse_agent_report(output)
                changes, blocked = collect_changes(before_hashes, before_docs, agent_root)
                if changes.pop(pref_rel, None) is not None:  # Only checked preference_notes reach that file.
                    blocked.append(pref_rel)
                pages = [
                    p for p, data in changes.items()
                    if p.endswith(".mdx") and data is not None and data != generated.get(p)
                ]
                errors, warnings = validate_changes(cfg, before_docs, changes)
                found, evidence = check_evidence(cfg.root, report, pages if mode == "run" else [])
                errors += found
                if report.get("decision") not in {"no_change", "updated", "revised"}:
                    errors.append("the final message has no JSON report with a decision")
                elif mode == "run" and not pages and not report.get("checked"):
                    errors.append("no_change needs `checked`: say what you looked at and why it needs no edit")
                elif mode == "revise" and not pages and not str(report.get("summary", "")).strip():
                    errors.append("say in `summary` why no edit was needed")
                # Style gets one chance to improve, but never holds back a correct update.
                style = []
                kept = "\n".join(d.decode("utf-8", "ignore") for d in changes.values() if d)
                for page in pages:
                    old, new = before_docs.get(page, b"").decode("utf-8", "ignore"), changes[page].decode("utf-8", "ignore")
                    style += [f"{Path(page).stem}: {w}" for w in readable.added_weight(old, new)]
                    if rewriting and (gone := readable.lost_facts(old, kept)):
                        style.append(f"{Path(page).stem}: these disappeared, so restore each one unless the source says it is wrong: {', '.join(gone[:25])}")
                style += placement_notes(cfg, before_docs, changes, decider)
                fresh = [k for k in dict.fromkeys((e["claim"], e["quote"]) for e in evidence) if k not in judged]
                judged |= zip(fresh, decisions.each(lambda k: decisions.supports(decider, *k), fresh))
                for e in evidence:
                    odds = judged[e["claim"], e["quote"]]
                    e["doubtful"] = odds is not None and odds < DOUBTFUL
                    if e["doubtful"]:
                        style.append(f"{e['page']}: the quote from {e['file']}:{e['line']} may not show that \"{e['claim']}\". Correct the claim, or cite the code that proves it")
                if not (errors or style) or rounds >= max_repair_rounds:
                    warnings += style
                    break
                rounds += 1
                current = _build_repair_prompt(prompt, errors + style, warnings)
    if errors:
        raise AutopilotError("validation failed: " + "; ".join(errors))
    return {
        "report": report, "changes": changes, "blocked": _drop_ignored(cfg.root, blocked),
        "warnings": warnings, "evidence": evidence, "rounds": rounds, "before": before_docs,
    }


def run_autopilot(
    cfg: DocsConfig,
    base: str,
    *,
    head: str = "HEAD",
    pr_context_path: Path | None = None,
    runner: str = "srn",
    runner_cmd: list[str] | None = None,
    sandbox: bool = True,
    sandbox_network: str = "off",
    provider: str = "",
    model: str = "",
    thinking: str = "",
    out_dir: Path | None = None,
    trigger: str = "autopilot",
    is_daily: bool = False,
    max_repair_rounds: int | None = None,
    only_pages: list[str] | None = None,
    decider: Decider | None = None,
) -> dict[str, Any]:
    """Run one Mintlify Autopilot-style check + draft cycle for base...head."""
    settings = autopilot_settings(cfg)
    srn_settings = dict(cfg.model)
    if provider:
        srn_settings["provider"] = provider
    if model:
        srn_settings["model"] = model
    if thinking:
        srn_settings["thinking"] = thinking
    limit_tokens = str(settings.get("limit_tokens", "1500k"))
    limit_cost = str(settings.get("limit_cost", ""))
    if max_repair_rounds is None:
        max_repair_rounds = int(settings.get("max_repair_rounds", 1))
    timeout_s = int(settings.get("timeout_s", 900))

    commits = collect_commits(cfg.root, base, head)
    changed_files = collect_changed_files(cfg.root, base, head)
    context = _load_json(pr_context_path)
    pr_context = _load_json_list(pr_context_path)
    past_prs = [p for p in context.get("past_docs_prs") or [] if isinstance(p, dict)]
    owners = extract_code_owners(commits, pr_context)
    preferences = load_preferences(cfg)
    resolved = subprocess.run(
        ["git", "rev-parse", "--short=12", head], cwd=cfg.root, capture_output=True, text=True, timeout=10
    )
    head_sha = resolved.stdout.strip() or git_head(cfg.root)
    audit_pages: list[str] = []
    dense: dict[str, list[str]] = {}
    if not commits and not changed_files and is_daily:
        audit_pages = only_pages or _audit_pages(cfg, int(settings.get("daily_pages", 2)))
        if unknown := [p for p in audit_pages if p not in cfg.pages]:
            raise AutopilotError(f"no such page: {', '.join(unknown)}")
        heavy_pages = only_pages or [p for p in [_heaviest_page(cfg)] if p]
        dense = {p: found for p in heavy_pages if (found := _dense_blocks(cfg, p))}
        audit_pages = list(dict.fromkeys([*audit_pages, *dense]))

    if not commits and not changed_files and not audit_pages:
        meta = {
            "decision": "no_change",
            "reason": "no commits or changed files in range",
            "base": base,
            "head": head_sha,
            "owners": [],
            "reviewers": [],
            "changed_files": [],
            "blocked_paths": [],
            "warnings": [],
            "repair_rounds": 0,
            "title": "",
        }
        body = f"Docs autopilot check for `{base[:12]}...{head_sha}`: no source changes in range.\n"
        _write_outputs(out_dir, "", body, meta)
        return meta

    decider = decider or Decider(str(srn_settings.get("provider", "")))
    if quiet := quiet_commits(cfg, commits, decider):
        meta = {
            "decision": "no_change", "summary": "Nothing in these commits changes what readers see or do.", "base": base, "head": head_sha,
            "owners": owners, "reviewers": [], "changed_files": [], "checked": quiet, "evidence": [], "audit_pages": [],
            "blocked_paths": [], "warnings": [], "repair_rounds": 0, "title": "", "decided_by": "decision model",
        }
        body = _render_pr_body(
            base=base, head=head_sha, decision="no_change", report=meta, changed_doc_paths=[], owners=[], warnings=[],
            blocked_paths=[], repair_rounds=0, is_daily=False, evidence=[],
        )
        _write_outputs(out_dir, "", body, meta)
        return meta

    prompt = _build_run_prompt(
        cfg, base, head, commits, changed_files, pr_context, preferences, is_daily, audit_pages, past_prs, dense
    )
    done = _agent_loop(
        cfg, prompt, mode="run", decider=decider, rewriting=bool(dense), max_repair_rounds=max_repair_rounds, srn_settings=srn_settings, runner=runner,
        runner_cmd=runner_cmd, sandbox=sandbox, sandbox_network=sandbox_network,
        limit_tokens=limit_tokens, limit_cost=limit_cost, timeout_s=timeout_s,
    )
    report, changes, before_docs = done["report"], done["changes"], done["before"]
    blocked_paths, warnings, repair_rounds = done["blocked"], done["warnings"], done["rounds"]

    changed_doc_paths = sorted(changes)
    decision = "updated" if changed_doc_paths else "no_change"
    patch = render_allowed_diff(before_docs, changes) if changed_doc_paths else ""
    body = _render_pr_body(
        base=base,
        head=head_sha,
        decision=decision,
        report=report,
        changed_doc_paths=changed_doc_paths,
        owners=owners,
        warnings=warnings,
        blocked_paths=blocked_paths,
        repair_rounds=repair_rounds,
        is_daily=bool(audit_pages),
        evidence=done["evidence"],
    )
    stems = [Path(p).stem for p in changed_doc_paths if p.endswith(".mdx")]
    title = (("Update docs: " + ", ".join(stems))[:90] if stems else "Update docs navigation") if changes else ""
    meta = {
        "decision": decision,
        "summary": sanitize_public_text(str(report.get("summary", "")), 300),
        "base": base,
        "head": head_sha,
        "owners": owners,
        "reviewers": owners if decision == "updated" else [],
        "evidence": done["evidence"],
        "audit_pages": audit_pages,
        "changed_files": changed_doc_paths,
        "checked": report.get("checked") if isinstance(report.get("checked"), list) else [],
        "blocked_paths": blocked_paths,
        "warnings": warnings,
        "repair_rounds": repair_rounds,
        "title": title,
    }
    _write_outputs(out_dir, patch, body, meta, body_name="body.md")
    return meta


def run_autopilot_revise(
    cfg: DocsConfig,
    comments_path: Path,
    *,
    base_branch: str = "main",
    pr_number: int = 0,
    revision_round: int | None = None,
    max_revisions: int | None = None,
    runner: str = "srn",
    runner_cmd: list[str] | None = None,
    sandbox: bool = True,
    sandbox_network: str = "off",
    provider: str = "",
    model: str = "",
    thinking: str = "",
    out_dir: Path | None = None,
    trigger: str = "autopilot_revise",
    max_repair_rounds: int | None = None,
    decider: Decider | None = None,
) -> dict[str, Any]:
    """Revise an open docs PR branch in response to reviewer comments, enforcing a hard round cap."""
    settings = autopilot_settings(cfg)
    if max_revisions is None:
        max_revisions = int(settings.get("max_revisions", 3))
    if max_repair_rounds is None:
        max_repair_rounds = int(settings.get("max_repair_rounds", 1))
    comments = _load_json_list(comments_path)
    if revision_round is None:
        # gh_context counts rounds from the bot's own comments, which it then leaves out of the list.
        counted = _load_json(comments_path).get("next_round")
        revision_round = max(parse_revision_round(comments) + 1, counted if isinstance(counted, int) else 1)

    if revision_round > max_revisions:
        reply = (
            f"<!-- docs-autopilot-revision: {max_revisions} -->\n"
            f"**Autopilot paused:** reached the limit of {max_revisions} automated revision rounds on this PR. "
            "Please take over directly or open a fresh PR for further edits.\n"
        )
        meta = {
            "decision": "capped",
            "revision_round": revision_round,
            "max_revisions": max_revisions,
            "changed_files": [],
            "blocked_paths": [],
            "warnings": [],
            "added_preferences": [],
            "repair_rounds": 0,
        }
        _write_outputs(out_dir, "", reply, meta, body_name="reply.md")
        return meta

    srn_settings = dict(cfg.model)
    if provider:
        srn_settings["provider"] = provider
    if model:
        srn_settings["model"] = model
    if thinking:
        srn_settings["thinking"] = thinking
    limit_tokens = str(settings.get("limit_tokens", "1500k"))
    limit_cost = str(settings.get("limit_cost", ""))
    timeout_s = int(settings.get("timeout_s", 900))

    decider = decider or Decider(str(srn_settings.get("provider", "")))

    # Filter out bot/marker comments from what we feed the agent.
    human_comments = [
        c
        for c in comments
        if not REVISION_MARKER_RE.search(str(c.get("body", "")))
        and not str(c.get("author", "")).lower().endswith("[bot]")
    ]

    diff_proc = subprocess.run(
        ["git", "diff", "--no-color", f"{base_branch}...HEAD", "--", "docs/content", "docs-engine/docs.json"],
        cwd=cfg.root,
        capture_output=True,
        text=True,
        timeout=30,
    )
    current_diff = diff_proc.stdout if diff_proc.returncode == 0 else ""
    preferences = load_preferences(cfg)
    prompt = _build_revise_prompt(
        cfg, base_branch, pr_number, human_comments, current_diff, preferences, revision_round, max_revisions
    )

    done = _agent_loop(
        cfg, prompt, mode="revise", decider=decider, max_repair_rounds=max_repair_rounds, srn_settings=srn_settings, runner=runner,
        runner_cmd=runner_cmd, sandbox=sandbox, sandbox_network=sandbox_network,
        limit_tokens=limit_tokens, limit_cost=limit_cost, timeout_s=timeout_s,
    )
    report, changes, before_docs = done["report"], done["changes"], done["before"]
    blocked_paths, warnings, repair_rounds = done["blocked"], done["warnings"], done["rounds"]
    pref_rel = preferences_path(cfg).relative_to(cfg.root).as_posix()

    added_preferences: list[str] = []
    raw_notes = report.get("preference_notes")
    if isinstance(raw_notes, list) and raw_notes:
        said = "\n".join(str(c.get("body", ""))[:600] for c in human_comments if not c.get("handled"))
        # Don't turn a one-off fix into a rule for every future page.
        raw_notes = [n for n in raw_notes if isinstance(n, str) and ((odds := decisions.standing_rule(decider, said, n)) is None or odds >= 0.5)]
        merged = merge_preferences(preferences, raw_notes)
        if merged != preferences:
            added_preferences = merged[len(preferences) :]
            changes[pref_rel] = format_preferences_file(merged).encode("utf-8")

    changed_doc_paths = sorted(changes)
    decision = "revised" if changed_doc_paths else "no_change"
    patch = render_allowed_diff(before_docs, changes) if changed_doc_paths else ""
    reply = _render_revision_reply(
        decision=decision,
        report=report,
        changed_doc_paths=changed_doc_paths,
        revision_round=revision_round,
        max_revisions=max_revisions,
        warnings=warnings,
        blocked_paths=blocked_paths,
        added_preferences=added_preferences,
    )
    meta = {
        "decision": decision,
        "revision_round": revision_round,
        "max_revisions": max_revisions,
        "summary": sanitize_public_text(str(report.get("summary", "")), 300),
        "changed_files": changed_doc_paths,
        "added_preferences": added_preferences,
        "blocked_paths": blocked_paths,
        "warnings": warnings,
        "repair_rounds": repair_rounds,
    }
    _write_outputs(out_dir, patch, reply, meta, body_name="reply.md")
    return meta
