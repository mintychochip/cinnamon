"""What a run knows before it starts: commits, discussions, comments and saved rules."""
from __future__ import annotations

import json
from pathlib import Path
import re
import subprocess
from typing import Any

from .config import DocsConfig

ALLOWED_DOC_PREFIXES = ("docs/content/", "docs/lib/")


# Keep in step with the allowlist in ci/common.sh. No code: a script here would run outside the sandbox.
ALLOWED_PATH_RE = re.compile(
    r"docs/content/docs/(?:[a-z0-9][a-z0-9-]*\.mdx|meta\.json)|docs/lib/generated-commands\.ts"
    r"|docs-engine/(?:docs\.json|preferences\.md)"
)


ALLOWED_DOC_FILES = frozenset({"docs-engine/docs.json", "docs-engine/preferences.md"})
PREFERENCES_DEFAULT = "docs-engine/preferences.md"
REVISION_MARKER_RE = re.compile(r"<!--\s*docs-autopilot-revision:\s*(\d+)\s*-->")
GITHUB_LOGIN_RE = re.compile(r"^[A-Za-z0-9](?:[A-Za-z0-9-]{0,37}[A-Za-z0-9])?$")
NOREPLY_RE = re.compile(r"^(?:\d+\+)?([A-Za-z0-9-]+)@users\.noreply\.github\.com$", re.IGNORECASE)
MAX_PREFERENCES = 50
MAX_PR_ITEMS = 25
MAX_TEXT_PER_ITEM = 1500
MAX_CONTEXT_CHARS = 30_000


class AutopilotError(Exception):
    """Run failed safely; nothing should be published and the sync marker must not advance."""


def is_allowed_doc_path(rel_path: str) -> bool:
    """Whether the agent may change this repository path."""
    return ALLOWED_PATH_RE.fullmatch(rel_path) is not None


def sanitize_public_text(text: str, limit: int = 300) -> str:
    """Keep model text safe for public PR bodies and comments (one line, no mentions/links/HTML)."""
    text = re.sub(r"https?:\S+", " ", text)
    text = re.sub(r"[@<>\[\]()#|`]", " ", text)
    return " ".join(text.split())[:limit]


def _sanitize_data_block(text: str, limit: int = MAX_TEXT_PER_ITEM) -> str:
    """Trim untrusted PR/comment text and neutralize fake closing delimiter tags."""
    cleaned = re.sub(r"</?(?:pr_context|review_comments|preferences|validation_errors|commits|changed_files|past_docs_prs)>", "", text, flags=re.I)
    return cleaned.strip()[:limit]


def autopilot_settings(cfg: DocsConfig) -> dict[str, Any]:
    raw = cfg.raw.get("autopilot", {})
    return raw if isinstance(raw, dict) else {}


def preferences_path(cfg: DocsConfig) -> Path:
    rel = autopilot_settings(cfg).get("preferences_file", PREFERENCES_DEFAULT)
    if not isinstance(rel, str) or not is_allowed_doc_path(rel):
        rel = PREFERENCES_DEFAULT
    return cfg.root / rel


def load_preferences(cfg: DocsConfig) -> list[str]:
    path = preferences_path(cfg)
    if not path.is_file():
        return []
    out: list[str] = []
    for line in path.read_text(encoding="utf-8", errors="ignore").splitlines():
        s = line.strip()
        if s.startswith("- "):
            item = s[2:].strip()
            if item:
                out.append(item)
    return out[:MAX_PREFERENCES]


def format_preferences_file(notes: list[str]) -> str:
    header = [
        "# Documentation preferences",
        "",
        "Standing style and accuracy rules learned from PR review comments.",
        "Edit or remove lines freely; Autopilot reads this file on every run.",
        "",
    ]
    body = [f"- {n}" for n in notes[:MAX_PREFERENCES]]
    return "\n".join(header + body) + "\n"


def merge_preferences(existing: list[str], new_notes: list[str]) -> list[str]:
    """Append sanitized, deduplicated standing rules, keeping the file bounded."""
    seen = {n.casefold() for n in existing}
    merged = list(existing)
    for raw in new_notes:
        if not isinstance(raw, str):
            continue
        clean = sanitize_public_text(raw, limit=200)
        if not clean or len(clean) < 8:
            continue
        if clean.casefold() not in seen:
            seen.add(clean.casefold())
            merged.append(clean)
    return merged[-MAX_PREFERENCES:]


def parse_revision_round(comments: list[dict[str, Any]]) -> int:
    """Count completed automated revisions from marker comments."""
    highest = 0
    for c in comments:
        body = str(c.get("body", ""))
        for m in REVISION_MARKER_RE.finditer(body):
            highest = max(highest, int(m.group(1)))
    return highest


def collect_commits(root: Path, base: str, head: str = "HEAD") -> list[dict[str, Any]]:
    """Return commits in base...head with sha, author, email, subject, body."""
    fmt = "%H%x1f%an%x1f%ae%x1f%s%x1f%b%x1e"
    proc = subprocess.run(
        ["git", "log", "--no-merges", f"--pretty=format:{fmt}", f"{base}..{head}"],
        cwd=root,
        capture_output=True,
        text=True,
        timeout=30,
    )
    if proc.returncode != 0:
        raise AutopilotError(f"cannot inspect git log {base}..{head}: {proc.stderr.strip()[:200]}")
    commits: list[dict[str, Any]] = []
    for chunk in proc.stdout.split("\x1e"):
        chunk = chunk.strip("\n\r")
        if not chunk:
            continue
        parts = chunk.split("\x1f")
        if len(parts) < 4:
            continue
        commits.append(
            {
                "sha": parts[0][:12],
                "author": parts[1].strip(),
                "email": parts[2].strip(),
                "subject": parts[3].strip(),
                "body": (parts[4].strip() if len(parts) > 4 else "")[:600],
            }
        )
    return commits


def collect_changed_files(root: Path, base: str, head: str = "HEAD") -> list[str]:
    proc = subprocess.run(
        ["git", "diff", "--name-only", "-z", f"{base}...{head}"],
        cwd=root,
        capture_output=True,
        text=True,
        timeout=30,
    )
    if proc.returncode != 0:
        raise AutopilotError(f"cannot compare {base}...{head}: {proc.stderr.strip()[:200]}")
    return sorted({f for f in proc.stdout.split("\0") if f})


def _is_valid_reviewer_login(login: str) -> bool:
    if not login or login.lower().endswith("[bot]") or login.lower() in {"github-actions", "dependabot", "renovate"}:
        return False
    return bool(GITHUB_LOGIN_RE.match(login))


def extract_code_owners(commits: list[dict[str, Any]], pr_context: list[dict[str, Any]]) -> list[str]:
    """Identify code owners (GitHub logins) from merged PR authors and commit noreply emails."""
    counts: dict[str, int] = {}
    order: list[str] = []

    def add(login: str, weight: int = 1) -> None:
        login = login.strip().lstrip("@")
        if not _is_valid_reviewer_login(login):
            return
        key = login.casefold()
        if key not in counts:
            order.append(login)
            counts[key] = 0
        counts[key] += weight

    for pr in pr_context:
        author = str(pr.get("author", ""))
        add(author, weight=2)
    for c in commits:
        m = NOREPLY_RE.match(c.get("email", ""))
        if m:
            add(m.group(1), weight=1)

    return sorted(order, key=lambda l: -counts[l.casefold()])[:5]


def _load_json(path: Path | None) -> dict[str, Any]:
    try:
        data = json.loads(path.read_text(encoding="utf-8")) if path else {}
    except (OSError, ValueError):
        return {}
    return data if isinstance(data, dict) else {}


def _load_json_list(path: Path | None) -> list[dict[str, Any]]:
    if path is None or not path.exists():
        return []
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return []
    if isinstance(data, dict):
        for key in ("prs", "comments", "items"):
            if isinstance(data.get(key), list):
                return [x for x in data[key] if isinstance(x, dict)]
        return []
    return [x for x in data if isinstance(x, dict)] if isinstance(data, list) else []


def _format_pr_context(pr_context: list[dict[str, Any]]) -> str:
    if not pr_context:
        return "(no merged PR discussions provided)"
    blocks: list[str] = []
    total = 0
    for pr in pr_context[:MAX_PR_ITEMS]:
        num = pr.get("number", "?")
        title = _sanitize_data_block(str(pr.get("title", "")), 200)
        author = _sanitize_data_block(str(pr.get("author", "")), 60)
        body = _sanitize_data_block(str(pr.get("body", "")), 900)
        lines = [f"PR #{num} by {author}: {title}"]
        if body:
            lines.append(f"  Body: {body}")
        for c in (pr.get("comments") or [])[:6]:
            if isinstance(c, dict):
                cb = _sanitize_data_block(str(c.get("body", "")), 400)
                ca = _sanitize_data_block(str(c.get("author", "")), 60)
                if cb:
                    lines.append(f"  Comment ({ca}): {cb}")
        block = "\n".join(lines)
        if total + len(block) > MAX_CONTEXT_CHARS:
            blocks.append("... (additional PR context truncated)")
            break
        blocks.append(block)
        total += len(block)
    return "\n\n".join(blocks)


def _format_review_comments(comments: list[dict[str, Any]]) -> str:
    if not comments:
        return "(no review comments provided)"
    blocks: list[str] = []
    total = 0
    # Newest first, so the request that started this round is never the one cut off.
    for c in reversed(comments[-MAX_PR_ITEMS:]):
        kind = str(c.get("kind", "comment"))
        author = _sanitize_data_block(str(c.get("author", "")), 60)
        body = _sanitize_data_block(str(c.get("body", "")), MAX_TEXT_PER_ITEM)
        if not body:
            continue
        loc = ""
        if c.get("path"):
            loc = f" on {c['path']}" + (f":{c['line']}" if c.get("line") else "")
        state = "already handled in an earlier round" if c.get("handled") else "NEW"
        block = f"[{state}; {kind}{loc}] {author}:\n{body}"
        if total + len(block) > MAX_CONTEXT_CHARS:
            blocks.append("... (additional comments truncated)")
            break
        blocks.append(block)
        total += len(block)
    return "\n\n".join(blocks) if blocks else "(no actionable review comments)"


def _format_commits(commits: list[dict[str, Any]]) -> str:
    if not commits:
        return "(no non-merge commits in range)"
    lines = []
    for c in commits[:40]:
        line = f"- {c['sha']} ({c['author']}): {c['subject']}"
        if c.get("body"):
            line += "\n  " + c["body"].replace("\n", "\n  ")[:300]
        lines.append(line)
    if len(commits) > 40:
        lines.append(f"... ({len(commits) - 40} more commits)")
    return "\n".join(lines)
