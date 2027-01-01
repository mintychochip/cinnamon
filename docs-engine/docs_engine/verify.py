"""Deterministic verification gate (zero LLM, fast, CI-ready)."""
from __future__ import annotations

import json
from pathlib import Path
import re
import subprocess
from typing import Any
from urllib.parse import urlsplit

from .config import DocsConfig, load_meta_nav, parse_frontmatter


def _heading_slug(text: str) -> str:
    text = re.sub(r"\[([^\]]+)\]\([^)]*\)", r"\1", text)
    text = text.replace("`", "").replace("*", "").replace("[", "").replace("]", "")
    return re.sub(r"[^a-z0-9_ -]", "", text.lower()).strip().replace(" ", "-")


def _collect_anchors(body: str) -> tuple[set[str], list[str]]:
    anchors: list[str] = []
    # Explicit HTML anchor ids (e.g. <a id="sandbox" ... />)
    for m in re.finditer(r'\bid="([^"]+)"', body):
        anchors.append(m.group(1))
    # Markdown headings (skip fenced code blocks).
    in_fence = False
    for line in body.splitlines():
        if line.strip().startswith("```"):
            in_fence = not in_fence
            continue
        if in_fence:
            continue
        m = re.match(r"^#{1,6}\s+(.+?)\s*$", line)
        if m:
            s = _heading_slug(m.group(1))
            if s:
                anchors.append(s)
    seen: set[str] = set()
    dups: list[str] = []
    for a in anchors:
        if a in seen:
            dups.append(a)
        seen.add(a)
    return seen, dups


def verify_all(cfg: DocsConfig, facts: dict[str, Any]) -> dict[str, Any]:
    """Run all deterministic documentation integrity checks."""
    checks: list[dict[str, Any]] = []

    def add(check_id: str, title: str, status: str, detail: str, items: list[str] | None = None) -> None:
        checks.append(
            {
                "id": check_id,
                "title": title,
                "status": status,  # pass | warn | fail
                "detail": detail,
                "items": items or [],
            }
        )

    # 1. Navigation parity between docs.json and Fumadocs meta.json.
    if cfg.nav_file.exists():
        meta_groups = load_meta_nav(cfg.nav_file)
        docs_order = cfg.nav_page_order()
        meta_order = [p for g in meta_groups for p in g["pages"]]
        if docs_order == meta_order:
            add("nav_parity", "Navigation parity", "pass", f"{len(docs_order)} pages match {cfg.nav_file.name}")
        else:
            missing = sorted(set(meta_order) - set(docs_order))
            extra = sorted(set(docs_order) - set(meta_order))
            add(
                "nav_parity",
                "Navigation parity",
                "fail",
                "docs.json navigation differs from meta.json",
                [f"missing in docs.json: {x}" for x in missing]
                + [f"extra in docs.json: {x}" for x in extra],
            )
    else:
        add("nav_parity", "Navigation parity", "warn", f"nav file not found: {cfg.nav_file.name}")

    # 2. Content files exist and no orphan .mdx files.
    disk_slugs = sorted(p.stem for p in cfg.content_dir.glob("*.mdx"))
    nav_slugs = set(cfg.nav_page_order())
    missing_files = sorted(nav_slugs - set(disk_slugs))
    orphan_files = sorted(set(disk_slugs) - nav_slugs)
    if not missing_files and not orphan_files:
        add("page_files", "Page files & orphans", "pass", f"{len(disk_slugs)} MDX pages present, 0 orphans")
    else:
        add(
            "page_files",
            "Page files & orphans",
            "fail",
            f"{len(missing_files)} missing, {len(orphan_files)} orphan pages",
            [f"missing: {s}.mdx" for s in missing_files] + [f"orphan: {s}.mdx" for s in orphan_files],
        )

    # 3. Frontmatter completeness (title + description).
    bad_fm: list[str] = []
    for slug in sorted(nav_slugs & set(disk_slugs)):
        fm, _ = parse_frontmatter(cfg.page_path(slug).read_text(encoding="utf-8"))
        if not fm.get("title") or not fm.get("description"):
            bad_fm.append(slug)
    if not bad_fm:
        add("frontmatter", "Frontmatter metadata", "pass", "All pages have title and description")
    else:
        add("frontmatter", "Frontmatter metadata", "fail", f"{len(bad_fm)} pages missing title/description", bad_fm)

    # 4. Source bindings exist on disk.
    missing_sources: list[str] = []
    total_bindings = 0
    for slug, meta in sorted(cfg.pages.items()):
        for src in meta.get("sources", []):
            total_bindings += 1
            if not (cfg.root / src).exists():
                missing_sources.append(f"{slug} -> {src}")
    if not missing_sources:
        add("source_bindings", "Source bindings", "pass", f"{total_bindings} bindings verified on disk")
    else:
        add("source_bindings", "Source bindings", "fail", f"{len(missing_sources)} broken source paths", missing_sources)

    # 5. Legacy .md links and internal broken page/anchor links.
    legacy_links: list[str] = []
    broken_links: list[str] = []
    page_anchors: dict[str, set[str]] = {}
    dup_anchor_items: list[str] = []
    page_bodies: dict[str, str] = {}

    for slug in sorted(nav_slugs & set(disk_slugs)):
        raw = cfg.page_path(slug).read_text(encoding="utf-8")
        _, body = parse_frontmatter(raw)
        page_bodies[slug] = body
        anchors, dups = _collect_anchors(body)
        page_anchors[slug] = anchors
        if dups:
            dup_anchor_items.extend(f"{slug}#{d}" for d in dups)

    for slug, body in page_bodies.items():
        in_fence = False
        for lineno, line in enumerate(body.splitlines(), 1):
            if line.strip().startswith("```"):
                in_fence = not in_fence
                continue
            if in_fence:
                continue
            if re.search(r"\]\((?![a-z]+://)[^)]*\.md(?:#|\))", line):
                legacy_links.append(f"{slug}.mdx:{lineno}")
            for m in re.finditer(r"(?<!!)\[[^\]]+\]\(([^)\s]+)\)", line):
                href = m.group(1)
                parsed = urlsplit(href)
                if parsed.scheme or parsed.netloc:
                    continue
                if parsed.path.endswith(".mdx"):
                    target_slug = Path(parsed.path).stem
                    if target_slug not in page_anchors:
                        broken_links.append(f"{slug}.mdx:{lineno} -> {href}")
                    elif parsed.fragment and parsed.fragment not in page_anchors[target_slug]:
                        broken_links.append(f"{slug}.mdx:{lineno} -> {href} (missing anchor)")
                elif not parsed.path and parsed.fragment:
                    if parsed.fragment not in page_anchors[slug]:
                        broken_links.append(f"{slug}.mdx:{lineno} -> {href} (missing anchor)")

    if not legacy_links:
        add("legacy_links", "Legacy .md links", "pass", "0 legacy relative .md links")
    else:
        add("legacy_links", "Legacy .md links", "fail", f"{len(legacy_links)} legacy .md links", legacy_links)

    if not broken_links:
        add("internal_links", "Internal links & anchors", "pass", "All checked MDX links and fragments resolve")
    else:
        add("internal_links", "Internal links & anchors", "fail", f"{len(broken_links)} broken links/anchors", broken_links[:20])

    if not dup_anchor_items:
        add("anchors", "Unique anchor IDs", "pass", "No duplicate heading/anchor IDs")
    else:
        add("anchors", "Unique anchor IDs", "warn", f"{len(dup_anchor_items)} duplicate anchors", dup_anchor_items[:20])

    # 6. Slash command coverage against facts IR.
    undoc_cmds = [c["name"] for c in facts.get("slash_commands", []) if not c["href"]]
    total_cmds = len(facts.get("slash_commands", []))
    if total_cmds == 0:
        add("slash_coverage", "Slash command coverage", "warn", "No slash commands extracted")
    elif not undoc_cmds:
        add("slash_coverage", "Slash command coverage", "pass", f"{total_cmds}/{total_cmds} commands documented")
    else:
        add(
            "slash_coverage",
            "Slash command coverage",
            "fail",
            f"{len(undoc_cmds)} undocumented slash commands",
            [f"/{c}" for c in undoc_cmds],
        )

    # 7. Settings keys & env var coverage (informational warnings, not hard fails yet).
    undoc_settings = [k["name"] for k in facts.get("settings_keys", []) if not k["doc_ref"]]
    total_settings = len(facts.get("settings_keys", []))
    if not undoc_settings:
        add("settings_coverage", "Settings key coverage", "pass", f"{total_settings}/{total_settings} keys documented")
    else:
        add(
            "settings_coverage",
            "Settings key coverage",
            "warn",
            f"{total_settings - len(undoc_settings)}/{total_settings} keys mentioned in docs",
            undoc_settings,
        )

    undoc_env = [e["name"] for e in facts.get("env_vars", []) if not e["documented"]]
    total_env = len(facts.get("env_vars", []))
    if not undoc_env:
        add("env_coverage", "Environment var coverage", "pass", f"{total_env}/{total_env} env vars documented")
    else:
        add(
            "env_coverage",
            "Environment var coverage",
            "warn",
            f"{total_env - len(undoc_env)}/{total_env} SAIREN_* vars mentioned in docs",
            undoc_env,
        )

    # 8. Generated references check (reuses existing backend script when configured).
    gen_script = cfg.backend.get("generator_script")
    if gen_script and (cfg.root / gen_script).exists():
        proc = subprocess.run(
            ["python3", str(cfg.root / gen_script), "--check"],
            cwd=cfg.root,
            capture_output=True,
            text=True,
            timeout=20,
        )
        msg = (proc.stdout + proc.stderr).strip() or "checked"
        add(
            "generated_refs",
            "Generated reference drift",
            "pass" if proc.returncode == 0 else "fail",
            msg,
        )

    counts = {
        "pass": sum(1 for c in checks if c["status"] == "pass"),
        "warn": sum(1 for c in checks if c["status"] == "warn"),
        "fail": sum(1 for c in checks if c["status"] == "fail"),
    }
    report = {
        "schema_version": 1,
        "ok": counts["fail"] == 0,
        "counts": counts,
        "checks": checks,
    }
    cfg.state_dir.mkdir(parents=True, exist_ok=True)
    (cfg.state_dir / "verify.json").write_text(
        json.dumps(report, indent=2, ensure_ascii=False) + "\n", encoding="utf-8"
    )
    return report
