#!/usr/bin/env python3
"""Collect read-only GitHub PR discussions and review comments as JSON data for autopilot."""
from __future__ import annotations

import argparse
import json
from pathlib import Path
import re
import subprocess
import sys
from typing import Any

REVISION_MARKER_RE = re.compile(r"<!--\s*docs-autopilot-revision:\s*(\d+)\s*-->")


TRUSTED = {"OWNER", "MEMBER", "COLLABORATOR"}


def _trusted(item: dict[str, Any]) -> bool:
    """Only the team steers the agent; anyone can comment on a public repository."""
    return (item.get("user") or {}).get("type") != "Bot" and item.get("author_association") in TRUSTED


def _gh_json(args: list[str]) -> Any:
    proc = subprocess.run(["gh", *args], capture_output=True, text=True, timeout=30)
    if proc.returncode != 0:
        raise RuntimeError(f"gh {' '.join(args[:3])} failed: {proc.stderr.strip()[:200]}")
    out = proc.stdout.strip()
    return json.loads(out) if out else None


def _commit_shas(repo_root: Path, base: str, head: str) -> list[str]:
    proc = subprocess.run(
        ["git", "rev-list", "--max-count=30", f"{base}..{head}"],
        cwd=repo_root,
        capture_output=True,
        text=True,
        timeout=30,
    )
    if proc.returncode != 0:
        return []
    return [line.strip() for line in proc.stdout.splitlines() if line.strip()]


def collect_pr_range(repo_root: Path, repo: str, base: str, head: str) -> list[dict[str, Any]]:
    """Collect deduplicated merged PR metadata & review comments for commits in base..head."""
    seen: set[int] = set()
    prs: list[dict[str, Any]] = []
    for sha in _commit_shas(repo_root, base, head):
        try:
            items = _gh_json(["api", f"repos/{repo}/commits/{sha}/pulls"]) or []
        except RuntimeError:
            continue
        if not isinstance(items, list):
            continue
        for pr in items:
            if not isinstance(pr, dict):
                continue
            num = pr.get("number")
            if not isinstance(num, int) or num in seen:
                continue
            seen.add(num)
            comments: list[dict[str, str]] = []
            try:
                issue_comments = _gh_json(["api", f"repos/{repo}/issues/{num}/comments?per_page=10"]) or []
                for c in issue_comments if isinstance(issue_comments, list) else []:
                    user = c.get("user") or {}
                    if not _trusted(c):
                        continue
                    body = str(c.get("body") or "").strip()
                    if body:
                        comments.append({"author": str(user.get("login") or ""), "body": body[:600]})
            except RuntimeError:
                pass
            try:
                reviews = _gh_json(["api", f"repos/{repo}/pulls/{num}/reviews?per_page=10"]) or []
                for r in reviews if isinstance(reviews, list) else []:
                    user = r.get("user") or {}
                    if not _trusted(r):
                        continue
                    body = str(r.get("body") or "").strip()
                    if body:
                        comments.append({"author": str(user.get("login") or ""), "body": body[:600]})
            except RuntimeError:
                pass
            prs.append(
                {
                    "number": num,
                    "title": str(pr.get("title") or "")[:240],
                    "author": str((pr.get("user") or {}).get("login") or ""),
                    "body": str(pr.get("body") or "")[:1200],
                    "comments": comments[:10],
                }
            )
            if len(prs) >= 20:
                return prs
    return prs


def collect_past_docs_prs(repo: str) -> list[dict[str, Any]]:
    """How the team treated recent docs pull requests: merged or closed, and what they said."""
    owner = repo.split("/")[0]
    try:
        items = _gh_json(["api", f"repos/{repo}/pulls?state=closed&head={owner}:docs/auto-update&per_page=6"]) or []
    except RuntimeError:
        return []
    past: list[dict[str, Any]] = []
    for pr in items if isinstance(items, list) else []:
        said: list[str] = []
        for kind in ("issues", "pulls"):
            try:
                rows = _gh_json(["api", f"repos/{repo}/{kind}/{pr['number']}/comments?per_page=20"]) or []
            except (RuntimeError, KeyError):
                continue
            said += [str(c.get("body") or "").strip()[:400] for c in rows if isinstance(c, dict) and _trusted(c)]
        past.append({"title": str(pr.get("title") or "")[:200], "merged": bool(pr.get("merged_at")), "comments": [s for s in said if s][-4:]})
    return past


def collect_pr_comments(repo: str, pr_number: int) -> dict[str, Any]:
    """Collect issue comments, review summaries, and inline diff comments for one PR."""
    comments: list[dict[str, Any]] = []
    highest_round = 0
    last_round_at = ""

    # 1. Conversation comments
    issue_comments = _gh_json(["api", "--paginate", f"repos/{repo}/issues/{pr_number}/comments"]) or []
    for c in issue_comments if isinstance(issue_comments, list) else []:
        user = c.get("user") or {}
        body = str(c.get("body") or "").strip()
        if user.get("type") == "Bot":
            for m in REVISION_MARKER_RE.finditer(body):
                highest_round = max(highest_round, int(m.group(1)))
                last_round_at = max(last_round_at, str(c.get("created_at") or ""))
        if not body or not _trusted(c):
            continue
        comments.append(
            {
                "kind": "comment",
                "author": str(user.get("login") or ""),
                "body": body,
                "created_at": str(c.get("created_at") or ""),
            }
        )

    # 2. Review bodies (approve / request changes / comment)
    reviews = _gh_json(["api", "--paginate", f"repos/{repo}/pulls/{pr_number}/reviews"]) or []
    for r in reviews if isinstance(reviews, list) else []:
        user = r.get("user") or {}
        body = str(r.get("body") or "").strip()
        if not body or not _trusted(r):
            continue
        comments.append(
            {
                "kind": f"review:{str(r.get('state') or 'COMMENTED').lower()}",
                "author": str(user.get("login") or ""),
                "body": body,
                "created_at": str(r.get("submitted_at") or ""),
            }
        )

    # 3. Inline diff review comments
    inline = _gh_json(["api", "--paginate", f"repos/{repo}/pulls/{pr_number}/comments"]) or []
    for c in inline if isinstance(inline, list) else []:
        user = c.get("user") or {}
        body = str(c.get("body") or "").strip()
        if not body or not _trusted(c):
            continue
        comments.append(
            {
                "kind": "inline",
                "author": str(user.get("login") or ""),
                "path": str(c.get("path") or ""),
                "line": c.get("line") or c.get("original_line"),
                "body": body,
                "created_at": str(c.get("created_at") or ""),
            }
        )

    comments.sort(key=lambda item: item.get("created_at", ""))
    for c in comments:
        c["handled"] = bool(last_round_at) and c["created_at"] <= last_round_at
    return {"comments": comments, "next_round": highest_round + 1}


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Collect read-only GitHub PR context for docs autopilot.")
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_range = sub.add_parser("pr-range")
    p_range.add_argument("--repo", required=True)
    p_range.add_argument("--base", required=True)
    p_range.add_argument("--head", default="HEAD")
    p_range.add_argument("--out", type=Path, required=True)

    p_comments = sub.add_parser("pr-comments")
    p_comments.add_argument("--repo", required=True)
    p_comments.add_argument("--pr", type=int, required=True)
    p_comments.add_argument("--out", type=Path, required=True)

    args = parser.parse_args(argv)
    if args.cmd == "pr-range":
        prs = collect_pr_range(Path.cwd(), args.repo, args.base, args.head)
        args.out.parent.mkdir(parents=True, exist_ok=True)
        args.out.write_text(json.dumps({"prs": prs, "past_docs_prs": collect_past_docs_prs(args.repo)}, indent=2) + "\n", encoding="utf-8")
        print(f"collected {len(prs)} merged PR(s)")
        return 0

    data = collect_pr_comments(args.repo, args.pr)
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")
    print(f"collected {len(data['comments'])} comment(s), next_round={data['next_round']}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
