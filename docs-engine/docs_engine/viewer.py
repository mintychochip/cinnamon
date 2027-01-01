"""Generate a self-contained Mintlify-style HTML viewer from live docs-engine state."""
from __future__ import annotations

import json
from pathlib import Path
from typing import Any

from .config import DocsConfig, parse_frontmatter


def _safe_json_for_script(data: Any) -> str:
    text = json.dumps(data, ensure_ascii=False)
    return (
        text.replace("</", "<\\/")
        .replace("\u2028", "\\u2028")
        .replace("\u2029", "\\u2029")
    )


def _load_runs_and_memory(cfg: DocsConfig) -> tuple[list[dict[str, Any]], dict[str, Any], dict[str, Any]]:
    runs_file = cfg.state_dir / "runs.jsonl"
    runs: list[dict[str, Any]] = []
    if runs_file.exists():
        for line in runs_file.read_text(encoding="utf-8").splitlines():
            if line.strip():
                try:
                    runs.append(json.loads(line))
                except json.JSONDecodeError:
                    pass
    runs = list(reversed([r for r in runs[:-40] if r.get("review_status") == "pending"] + runs[-40:]))
    mem_file = cfg.state_dir / "memory.json"
    memory = json.loads(mem_file.read_text(encoding="utf-8")) if mem_file.exists() else {}
    daemon_file = cfg.state_dir / "daemon.json"
    daemon = json.loads(daemon_file.read_text(encoding="utf-8")) if daemon_file.exists() else {"running": False}
    return runs, memory, daemon


def _collect_viewer_payload(
    cfg: DocsConfig,
    facts: dict[str, Any],
    plan: dict[str, Any],
    verify: dict[str, Any],
) -> dict[str, Any]:
    docs_content: dict[str, dict[str, Any]] = {}
    for page in facts["pages"]:
        slug = page["slug"]
        path = cfg.page_path(slug)
        if not path.exists():
            docs_content[slug] = {
                "title": page["title"],
                "description": page["description"],
                "body": "_Page file is missing on disk._",
            }
            continue
        raw = path.read_text(encoding="utf-8")
        fm, body = parse_frontmatter(raw)
        docs_content[slug] = {
            "title": fm.get("title", page["title"]),
            "description": fm.get("description", page["description"]),
            "body": body,
        }

    runs, memory, daemon = _load_runs_and_memory(cfg)
    return {
        "project": {
            "name": cfg.name,
            "tagline": cfg.tagline,
            "backend": cfg.backend.get("type", "fumadocs"),
            "repo_url": cfg.raw.get("repository", {}).get("url", ""),
            "branch": cfg.raw.get("repository", {}).get("branch", "main"),
            "site_output": cfg.backend.get("site_output", "zig-out/docs"),
        },
        "navigation": cfg.navigation,
        "facts": facts,
        "plan": plan,
        "verify": verify,
        "docs": docs_content,
        "runs": runs,
        "memory": memory,
        "daemon": daemon,
    }


HTML_TEMPLATE = r"""<!DOCTYPE html>
<html lang="en" data-theme="light">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>__TITLE__ — Docs Engine Viewer</title>
<style>
  :root {
    --bg: #fafaf8;
    --surface: #ffffff;
    --surface-2: #f3f2ee;
    --border: #e5e3dc;
    --border-strong: #cfccc2;
    --text: #161614;
    --muted: #5d5c55;
    --faint: #84827a;
    --accent: #0f766e;
    --accent-soft: #e6f4f2;
    --accent-border: #9ad0c9;
    --pass: #166534;
    --pass-bg: #eaf7ee;
    --warn: #92400e;
    --warn-bg: #fef5e7;
    --fail: #991b1b;
    --fail-bg: #fdecec;
    --gen: #1d4ed8;
    --gen-bg: #eaf1fe;
    --ed: #6b21a8;
    --ed-bg: #f4ecfd;
    --code-bg: #181a1b;
    --code-text: #f3f4f6;
    --shadow: 0 1px 2px rgba(0,0,0,0.04), 0 8px 24px rgba(0,0,0,0.03);
    --radius: 10px;
    --font: -apple-system, BlinkMacSystemFont, "Segoe UI", Inter, Roboto, Helvetica, Arial, sans-serif;
    --mono: ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, "Liberation Mono", monospace;
  }
  [data-theme="dark"] {
    --bg: #0f1112;
    --surface: #15181a;
    --surface-2: #1c2023;
    --border: #262b2f;
    --border-strong: #373f45;
    --text: #eceee8;
    --muted: #a1a7a1;
    --faint: #737a75;
    --accent: #2dd4bf;
    --accent-soft: rgba(45,212,191,0.12);
    --accent-border: rgba(45,212,191,0.35);
    --pass: #4ade80;
    --pass-bg: rgba(74,222,128,0.12);
    --warn: #fbbf24;
    --warn-bg: rgba(251,191,36,0.12);
    --fail: #f87171;
    --fail-bg: rgba(248,113,113,0.14);
    --gen: #60a5fa;
    --gen-bg: rgba(96,165,250,0.14);
    --ed: #c084fc;
    --ed-bg: rgba(192,132,252,0.14);
    --code-bg: #090b0c;
    --code-text: #e5e7eb;
    --shadow: 0 1px 2px rgba(0,0,0,0.25), 0 8px 24px rgba(0,0,0,0.2);
  }
  * { box-sizing: border-box; }
  html, body {
    margin: 0; padding: 0;
    background: var(--bg); color: var(--text);
    font-family: var(--font);
    font-size: 14px;
    line-height: 1.5;
    height: 100%;
  }
  a { color: var(--accent); text-decoration: none; }
  a:hover { text-decoration: underline; }
  code, pre { font-family: var(--mono); }
  button { font-family: inherit; cursor: pointer; }

  /* Topbar */
  .topbar {
    position: sticky; top: 0; z-index: 40;
    height: 54px;
    background: color-mix(in srgb, var(--surface) 92%, transparent);
    backdrop-filter: blur(10px);
    border-bottom: 1px solid var(--border);
    display: flex; align-items: center; gap: 14px;
    padding: 0 18px;
  }
  .brand {
    display: flex; align-items: center; gap: 9px;
    font-weight: 650; font-size: 15px; letter-spacing: -0.01em;
    white-space: nowrap;
  }
  .brand-mark {
    width: 24px; height: 24px; border-radius: 7px;
    background: linear-gradient(135deg, var(--accent), #0d9488);
    color: #fff; font-size: 12px; font-weight: 700;
    display: inline-flex; align-items: center; justify-content: center;
  }
  .brand-sub {
    font-weight: 500; font-size: 12px; color: var(--faint);
    border-left: 1px solid var(--border); padding-left: 9px;
  }
  .tabs {
    display: flex; align-items: center; gap: 2px;
    margin-left: 8px;
    overflow-x: auto;
  }
  .tab {
    background: transparent; border: none; color: var(--muted);
    padding: 7px 11px; border-radius: 7px; font-size: 13px; font-weight: 550;
    white-space: nowrap;
    transition: background .12s, color .12s;
  }
  .tab:hover { background: var(--surface-2); color: var(--text); }
  .tab.active { background: var(--accent-soft); color: var(--accent); }
  .spacer { flex: 1; }
  .search-btn {
    display: flex; align-items: center; gap: 8px;
    background: var(--surface-2); border: 1px solid var(--border);
    color: var(--muted); border-radius: 8px; padding: 5px 10px; font-size: 12.5px;
    min-width: 170px;
  }
  .search-btn:hover { border-color: var(--border-strong); color: var(--text); }
  .kbd {
    margin-left: auto; font-family: var(--mono); font-size: 10.5px;
    border: 1px solid var(--border-strong); border-radius: 4px; padding: 1px 4px;
    color: var(--faint);
  }
  .icon-btn {
    background: var(--surface-2); border: 1px solid var(--border);
    color: var(--text); border-radius: 8px; padding: 5px 10px; font-size: 12.5px;
  }
  .icon-btn:hover { border-color: var(--border-strong); }

  /* Layout Containers */
  .view { display: none; }
  .view.active { display: block; }
  .container { max-width: 1240px; margin: 0 auto; padding: 24px 20px 64px; }

  /* Pills & Badges */
  .pill {
    display: inline-flex; align-items: center; gap: 5px;
    font-size: 11.5px; font-weight: 600;
    padding: 2px 8px; border-radius: 999px;
    white-space: nowrap;
  }
  .pill.pass, .pill.fresh { background: var(--pass-bg); color: var(--pass); }
  .pill.warn, .pill.impacted_assisted, .pill.stale_editorial { background: var(--warn-bg); color: var(--warn); }
  .pill.fail, .pill.generated_drift, .pill.missing_page { background: var(--fail-bg); color: var(--fail); }
  .pill.generated { background: var(--gen-bg); color: var(--gen); }
  .pill.assisted { background: var(--accent-soft); color: var(--accent); }
  .pill.editorial { background: var(--ed-bg); color: var(--ed); }
  .pill.neutral { background: var(--surface-2); color: var(--muted); }
  .dot { width: 7px; height: 7px; border-radius: 50%; display: inline-block; }
  .dot.generated { background: var(--gen); }
  .dot.assisted { background: var(--accent); }
  .dot.editorial { background: var(--ed); }

  /* Cards & Grids */
  .hero {
    display: flex; flex-wrap: wrap; align-items: flex-start; justify-content: space-between;
    gap: 16px; margin-bottom: 20px;
  }
  .hero h1 { margin: 0; font-size: 24px; letter-spacing: -0.02em; }
  .hero p { margin: 4px 0 0; color: var(--muted); max-width: 78ch; }
  .kpi-grid {
    display: grid; gap: 12px;
    grid-template-columns: repeat(auto-fit, minmax(190px, 1fr));
    margin-bottom: 20px;
  }
  .card {
    background: var(--surface); border: 1px solid var(--border);
    border-radius: var(--radius); padding: 16px;
    box-shadow: var(--shadow);
  }
  .kpi-label { font-size: 12px; color: var(--muted); font-weight: 550; }
  .kpi-val { font-size: 26px; font-weight: 700; letter-spacing: -0.02em; margin-top: 4px; }
  .kpi-sub { font-size: 12px; color: var(--faint); margin-top: 3px; }
  .section-title {
    font-size: 14px; font-weight: 650; margin: 0 0 12px;
    display: flex; align-items: center; justify-content: space-between; gap: 8px;
  }

  /* Pipeline Strip */
  .pipeline-strip {
    display: grid; gap: 10px;
    grid-template-columns: repeat(auto-fit, minmax(160px, 1fr));
    margin-bottom: 20px;
  }
  .stage {
    background: var(--surface); border: 1px solid var(--border);
    border-radius: var(--radius); padding: 13px 14px;
    position: relative;
  }
  .stage-step { font-size: 10.5px; text-transform: uppercase; letter-spacing: 0.06em; color: var(--faint); font-weight: 700; }
  .stage-name { font-weight: 650; font-size: 14px; margin: 3px 0; }
  .stage-meta { font-size: 12px; color: var(--muted); }
  .split-bar {
    display: flex; height: 10px; border-radius: 999px; overflow: hidden;
    background: var(--surface-2); margin: 10px 0 8px;
  }
  .two-col { display: grid; gap: 16px; grid-template-columns: 1.25fr 1fr; }
  @media (max-width: 900px) { .two-col { grid-template-columns: 1fr; } }

  /* Docs Reader 3-column layout */
  .docs-shell {
    display: grid;
    grid-template-columns: 260px minmax(0, 1fr) 260px;
    min-height: calc(100vh - 54px);
  }
  .docs-sidebar {
    border-right: 1px solid var(--border);
    padding: 16px 12px 40px;
    position: sticky; top: 54px; height: calc(100vh - 54px); overflow-y: auto;
    background: var(--surface);
  }
  .nav-filter {
    width: 100%; padding: 7px 10px; border-radius: 8px;
    border: 1px solid var(--border); background: var(--surface-2); color: var(--text);
    font-size: 12.5px; margin-bottom: 12px;
  }
  .nav-group { font-size: 11px; font-weight: 700; text-transform: uppercase; letter-spacing: 0.06em; color: var(--faint); padding: 12px 8px 4px; }
  .nav-item {
    display: flex; align-items: center; justify-content: space-between; gap: 8px;
    width: 100%; text-align: left; border: none; background: transparent;
    color: var(--muted); padding: 6px 8px; border-radius: 7px; font-size: 13px;
  }
  .nav-item:hover { background: var(--surface-2); color: var(--text); }
  .nav-item.active { background: var(--accent-soft); color: var(--accent); font-weight: 600; }
  .docs-main {
    padding: 28px 40px 80px;
    max-width: 820px; width: 100%; margin: 0 auto;
  }
  .docs-aside {
    border-left: 1px solid var(--border);
    padding: 22px 16px 40px;
    position: sticky; top: 54px; height: calc(100vh - 54px); overflow-y: auto;
  }
  .toc-link {
    display: block; font-size: 12.5px; color: var(--muted); padding: 3px 0;
  }
  .toc-link.l3 { padding-left: 12px; font-size: 12px; }
  .toc-link:hover { color: var(--accent); text-decoration: none; }
  .source-chip {
    display: block; font-family: var(--mono); font-size: 11.5px;
    padding: 4px 7px; border-radius: 6px;
    background: var(--surface-2); border: 1px solid var(--border);
    margin-bottom: 5px; word-break: break-all;
  }
  @media (max-width: 1120px) {
    .docs-shell { grid-template-columns: 230px minmax(0, 1fr); }
    .docs-aside { display: none; }
  }
  @media (max-width: 780px) {
    .docs-shell { grid-template-columns: 1fr; }
    .docs-sidebar { position: static; height: auto; border-right: none; border-bottom: 1px solid var(--border); }
    .docs-main { padding: 20px 16px 56px; }
    .search-btn { min-width: auto; }
    .search-btn span.lbl, .search-btn .kbd { display: none; }
  }

  /* Rendered MDX prose */
  .prose h1 { font-size: 28px; margin: 0 0 8px; letter-spacing: -0.025em; }
  .prose .doc-desc { font-size: 15px; color: var(--muted); margin: 0 0 20px; padding-bottom: 16px; border-bottom: 1px solid var(--border); }
  .prose h2 { font-size: 20px; margin: 28px 0 10px; letter-spacing: -0.015em; }
  .prose h3 { font-size: 16px; margin: 22px 0 8px; }
  .prose h4 { font-size: 14px; margin: 18px 0 6px; }
  .prose p { margin: 0 0 12px; color: var(--text); }
  .prose ul, .prose ol { margin: 0 0 14px; padding-left: 22px; }
  .prose li { margin-bottom: 5px; }
  .prose code {
    font-size: 12.5px; background: var(--surface-2); border: 1px solid var(--border);
    padding: 1px 5px; border-radius: 5px;
  }
  .code-wrap { position: relative; margin: 14px 0; }
  .code-lang {
    position: absolute; top: 8px; left: 12px;
    font-size: 10.5px; text-transform: uppercase; letter-spacing: 0.05em;
    color: #9ca3af; font-family: var(--mono);
  }
  .copy-btn {
    position: absolute; top: 6px; right: 8px;
    background: rgba(255,255,255,0.1); color: #e5e7eb; border: 1px solid rgba(255,255,255,0.15);
    border-radius: 6px; padding: 3px 8px; font-size: 11px;
  }
  .copy-btn:hover { background: rgba(255,255,255,0.18); }
  .prose pre {
    background: var(--code-bg); color: var(--code-text);
    padding: 32px 14px 14px; border-radius: 9px; overflow-x: auto;
    margin: 0; font-size: 12.5px; line-height: 1.55;
  }
  .prose pre code { background: transparent; border: none; padding: 0; color: inherit; font-size: inherit; }
  .callout {
    border-radius: 9px; padding: 12px 14px; margin: 14px 0;
    border-left: 3px solid var(--accent); background: var(--accent-soft);
    font-size: 13.5px;
  }
  .callout.warn { border-left-color: var(--warn); background: var(--warn-bg); }
  .prose blockquote {
    margin: 12px 0; padding: 6px 14px; border-left: 3px solid var(--border-strong);
    color: var(--muted);
  }
  .prose table {
    width: 100%; border-collapse: collapse; margin: 14px 0; font-size: 13px;
    display: block; overflow-x: auto;
  }
  .prose th, .prose td {
    border: 1px solid var(--border); padding: 7px 10px; text-align: left;
  }
  .prose th { background: var(--surface-2); font-weight: 600; }
  .catalog-box {
    border: 1px solid var(--border); border-radius: 9px; padding: 12px 14px;
    background: var(--surface); margin: 14px 0;
  }
  .catalog-grid {
    display: grid; grid-template-columns: repeat(auto-fill, minmax(220px, 1fr));
    gap: 8px; margin-top: 10px;
  }
  .catalog-item {
    border: 1px solid var(--border); border-radius: 7px; padding: 7px 9px;
    background: var(--surface-2); font-size: 12px;
  }
  .img-placeholder {
    border: 1px dashed var(--border-strong); border-radius: 8px;
    padding: 10px 12px; color: var(--muted); font-size: 12.5px; margin: 12px 0;
    background: var(--surface-2);
  }

  /* Tables & Filter Bars */
  .toolbar { display: flex; flex-wrap: wrap; gap: 8px; align-items: center; margin-bottom: 14px; }
  .chip-btn {
    border: 1px solid var(--border); background: var(--surface); color: var(--muted);
    padding: 5px 11px; border-radius: 999px; font-size: 12.5px; font-weight: 550;
  }
  .chip-btn:hover { color: var(--text); border-color: var(--border-strong); }
  .chip-btn.active { background: var(--accent-soft); color: var(--accent); border-color: var(--accent-border); }
  .input {
    border: 1px solid var(--border); background: var(--surface); color: var(--text);
    padding: 6px 10px; border-radius: 8px; font-size: 13px; min-width: 220px;
  }
  .data-table-wrap { overflow-x: auto; border: 1px solid var(--border); border-radius: var(--radius); background: var(--surface); }
  .data-table { width: 100%; border-collapse: collapse; font-size: 13px; }
  .data-table th, .data-table td { padding: 10px 12px; border-bottom: 1px solid var(--border); text-align: left; vertical-align: top; }
  .data-table tr:last-child td { border-bottom: none; }
  .data-table th { background: var(--surface-2); font-size: 12px; color: var(--muted); font-weight: 650; }
  .data-table tr:hover td { background: color-mix(in srgb, var(--surface-2) 60%, transparent); }

  /* Check rows */
  .check-row {
    background: var(--surface); border: 1px solid var(--border);
    border-radius: var(--radius); padding: 13px 16px; margin-bottom: 10px;
  }
  .check-head { display: flex; align-items: center; gap: 10px; justify-content: space-between; flex-wrap: wrap; }
  .check-items {
    margin: 10px 0 0; padding: 8px 12px; background: var(--surface-2);
    border-radius: 7px; font-family: var(--mono); font-size: 12px;
    max-height: 220px; overflow-y: auto;
  }

  /* Modal (Search & Packet Inspector) */
  .modal-backdrop {
    display: none; position: fixed; inset: 0; z-index: 100;
    background: rgba(0,0,0,0.45); backdrop-filter: blur(2px);
    align-items: flex-start; justify-content: center; padding: 64px 16px 24px;
  }
  .modal-backdrop.open { display: flex; }
  .modal {
    width: 100%; max-width: 680px; background: var(--surface);
    border: 1px solid var(--border); border-radius: 12px;
    box-shadow: 0 24px 64px rgba(0,0,0,0.3); overflow: hidden;
    max-height: 82vh; display: flex; flex-direction: column;
  }
  .modal-head { padding: 12px 14px; border-bottom: 1px solid var(--border); display: flex; align-items: center; gap: 10px; }
  .modal-input {
    flex: 1; border: none; outline: none; background: transparent;
    color: var(--text); font-size: 14px;
  }
  .modal-body { padding: 10px; overflow-y: auto; }
  .search-hit {
    display: block; width: 100%; text-align: left; border: none; background: transparent;
    color: var(--text); padding: 9px 11px; border-radius: 8px;
  }
  .search-hit:hover { background: var(--surface-2); }
  .search-hit small { color: var(--muted); display: block; margin-top: 2px; }
  .json-pre {
    background: var(--code-bg); color: var(--code-text);
    padding: 14px; border-radius: 8px; font-size: 12px; overflow-x: auto; margin: 0;
  }
</style>
</head>
<body>

<header class="topbar">
  <div class="brand">
    <span class="brand-mark">S</span>
    <span id="brand-name">Docs</span>
    <span class="brand-sub">docs-engine viewer</span>
  </div>
  <nav class="tabs" aria-label="Views">
    <button class="tab active" data-view="overview">Overview</button>
    <button class="tab" data-view="docs">Docs</button>
    <button class="tab" data-view="pipeline">Pipeline</button>
    <button class="tab" data-view="runs">Runs</button>
    <button class="tab" data-view="facts">Facts IR</button>
    <button class="tab" data-view="verify">Verify</button>
  </nav>
  <div class="spacer"></div>
  <button class="search-btn" id="open-search" type="button">
    <span class="lbl">Search docs &amp; facts...</span>
    <span class="kbd">⌘K</span>
  </button>
  <button class="icon-btn" id="theme-toggle" type="button" aria-label="Toggle theme">Dark</button>
</header>

<main>
  <section id="view-overview" class="view active container"></section>
  <section id="view-docs" class="view">
    <div class="docs-shell">
      <aside class="docs-sidebar">
        <input class="nav-filter" id="nav-filter" type="search" placeholder="Filter pages...">
        <div id="docs-nav"></div>
      </aside>
      <article class="docs-main prose" id="docs-article"></article>
      <aside class="docs-aside" id="docs-aside"></aside>
    </div>
  </section>
  <section id="view-pipeline" class="view container"></section>
  <section id="view-runs" class="view container"></section>
  <section id="view-facts" class="view container"></section>
  <section id="view-verify" class="view container"></section>
</main>

<div class="modal-backdrop" id="search-modal" role="dialog" aria-modal="true" aria-label="Search">
  <div class="modal">
    <div class="modal-head">
      <input class="modal-input" id="search-input" type="search" placeholder="Search pages, /commands, --flags, settings, SAIREN_* env vars...">
      <button class="icon-btn" id="close-search" type="button">Esc</button>
    </div>
    <div class="modal-body" id="search-results"></div>
  </div>
</div>

<div class="modal-backdrop" id="packet-modal" role="dialog" aria-modal="true" aria-label="Maintenance packet">
  <div class="modal">
    <div class="modal-head">
      <strong id="packet-title" style="flex:1;font-size:14px;">Packet</strong>
      <button class="icon-btn" id="close-packet" type="button">Close</button>
    </div>
    <div class="modal-body" id="packet-body"></div>
  </div>
</div>

<script id="viewer-data" type="application/json">__DATA__</script>
<script>
(() => {
  const DATA = JSON.parse(document.getElementById('viewer-data').textContent);
  const { project, navigation, facts, plan, verify, docs } = DATA;
  let runsData = DATA.runs || [];
  let memoryData = DATA.memory || {};
  let daemonData = DATA.daemon || { running: false };
  const isHttp = location.protocol === 'http:' || location.protocol === 'https:';
  const pagePlanMap = Object.fromEntries(plan.pages.map(p => [p.slug, p]));
  const packetMap = Object.fromEntries(plan.packets.map(p => [p.slug, p]));

  document.getElementById('brand-name').textContent = project.name;

  const esc = (s) => String(s ?? '').replace(/[&<>"']/g, (c) => (
    { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]
  ));

  const slugify = (text) => String(text)
    .replace(/\[([^\]]+)\]\([^)]*\)/g, '$1')
    .replace(/[`*[\]]/g, '')
    .toLowerCase()
    .replace(/[^a-z0-9_ -]/g, '')
    .trim()
    .replace(/\s+/g, '-');

  // Theme handling
  const savedTheme = localStorage.getItem('docs-viewer-theme') || 'light';
  const applyTheme = (t) => {
    document.documentElement.dataset.theme = t;
    document.getElementById('theme-toggle').textContent = t === 'dark' ? 'Light' : 'Dark';
    localStorage.setItem('docs-viewer-theme', t);
  };
  applyTheme(savedTheme);
  document.getElementById('theme-toggle').addEventListener('click', () => {
    applyTheme(document.documentElement.dataset.theme === 'dark' ? 'light' : 'dark');
  });

  // View switching
  let currentView = 'overview';
  let currentSlug = 'index';
  let factsTab = 'slash';
  let pipelineFilter = 'all';

  const switchView = (view, slug) => {
    currentView = view;
    document.querySelectorAll('.tab').forEach(btn => btn.classList.toggle('active', btn.dataset.view === view));
    document.querySelectorAll('.view').forEach(sec => sec.classList.toggle('active', sec.id === `view-${view}`));
    if (view === 'docs') renderDocs(slug || currentSlug);
    if (view === 'pipeline') renderPipeline();
    if (view === 'runs') renderRuns();
    if (view === 'facts') renderFacts();
    if (view === 'verify') renderVerify();
    window.scrollTo({ top: 0, behavior: 'instant' });
  };
  document.querySelectorAll('.tab').forEach(btn => {
    btn.addEventListener('click', () => switchView(btn.dataset.view));
  });

  // Overview
  function renderOverview() {
    const s = facts.summary;
    const pc = plan.counts;
    const vc = verify.counts;
    const totalPages = Math.max(s.pages, 1);
    const genPct = Math.round((s.modes.generated / totalPages) * 100);
    const astPct = Math.round((s.modes.assisted / totalPages) * 100);
    const edPct = 100 - genPct - astPct;
    const statusBadge = verify.ok
      ? `<span class="pill pass">Gate passing (${vc.pass} pass, ${vc.warn} warn)</span>`
      : `<span class="pill fail">Gate failing (${vc.fail} fail)</span>`;

    const uncoveredTotal =
      plan.uncovered.slash_commands.length +
      plan.uncovered.settings_keys.length +
      plan.uncovered.env_vars.length;

    const el = document.getElementById('view-overview');
    el.innerHTML = `
      <div class="hero">
        <div>
          <h1>${esc(project.name)} Docs Engine</h1>
          <p>${esc(project.tagline)} Self-maintaining control plane connected to the <code>${esc(project.backend)}</code> backend (HEAD <code>${esc(facts.git_head)}</code>).</p>
        </div>
        <div style="display:flex;gap:8px;align-items:center;flex-wrap:wrap;">
          ${statusBadge}
          <button class="icon-btn" id="cta-open-docs" type="button">Browse docs</button>
        </div>
      </div>

      <div class="pipeline-strip">
        <div class="stage">
          <div class="stage-step">01 Config</div>
          <div class="stage-name">docs.json</div>
          <div class="stage-meta">${s.pages} bound pages in ${navigation.length} groups</div>
        </div>
        <div class="stage">
          <div class="stage-step">02 Extract</div>
          <div class="stage-name">facts.json IR</div>
          <div class="stage-meta">${s.cli_options} flags · ${s.slash_commands} cmds · ${s.settings_keys} keys</div>
        </div>
        <div class="stage">
          <div class="stage-step">03 Plan</div>
          <div class="stage-name">Impact graph</div>
          <div class="stage-meta">${pc.packets} packet(s) · ${plan.changed_files.length} changed file(s)</div>
        </div>
        <div class="stage">
          <div class="stage-step">04 Sync</div>
          <div class="stage-name">Guarded updater</div>
          <div class="stage-meta">UP_TO_DATE fast path + token check</div>
        </div>
        <div class="stage">
          <div class="stage-step">05 Verify</div>
          <div class="stage-name">Hard gate</div>
          <div class="stage-meta">${vc.pass} pass · ${vc.warn} warn · ${vc.fail} fail</div>
        </div>
      </div>

      <div class="kpi-grid">
        <div class="card">
          <div class="kpi-label">Managed pages</div>
          <div class="kpi-val">${s.pages}</div>
          <div class="kpi-sub">${pc.fresh} fresh · ${pc.impacted_assisted} impacted · ${pc.stale_editorial} editorial drift</div>
        </div>
        <div class="card">
          <div class="kpi-label">Slash commands covered</div>
          <div class="kpi-val">${s.slash_commands_documented}/${s.slash_commands}</div>
          <div class="kpi-sub">Extracted from interactive.zig</div>
        </div>
        <div class="card">
          <div class="kpi-label">Settings keys covered</div>
          <div class="kpi-val">${s.settings_keys_documented}/${s.settings_keys}</div>
          <div class="kpi-sub">Extracted from settings.zig</div>
        </div>
        <div class="card">
          <div class="kpi-label">Env vars covered</div>
          <div class="kpi-val">${s.env_vars_documented}/${s.env_vars}</div>
          <div class="kpi-sub">SAIREN_* across src/</div>
        </div>
      </div>

      <div class="two-col">
        <div class="card">
          <div class="section-title">
            <span>Page ownership split</span>
            <span style="font-size:12px;color:var(--muted);font-weight:500;">${Object.keys(facts.source_hashes).length} tracked sources</span>
          </div>
          <div class="split-bar">
            <div style="width:${genPct}%;background:var(--gen);" title="Generated"></div>
            <div style="width:${astPct}%;background:var(--accent);" title="Assisted"></div>
            <div style="width:${edPct}%;background:var(--ed);" title="Editorial"></div>
          </div>
          <div style="display:flex;gap:16px;flex-wrap:wrap;font-size:12.5px;color:var(--muted);margin-bottom:14px;">
            <span><span class="dot generated"></span> Generated: <strong>${s.modes.generated}</strong> (overwrite from source)</span>
            <span><span class="dot assisted"></span> Assisted: <strong>${s.modes.assisted}</strong> (surgical diff updates)</span>
            <span><span class="dot editorial"></span> Editorial: <strong>${s.modes.editorial}</strong> (flag only)</span>
          </div>
          <div class="section-title" style="margin-top:16px;">Verification summary</div>
          ${verify.checks.map(c => `
            <div style="display:flex;align-items:center;justify-content:space-between;gap:10px;padding:7px 0;border-bottom:1px solid var(--border);">
              <span><strong>${esc(c.title)}</strong> <span style="color:var(--faint);font-size:12px;">${esc(c.detail)}</span></span>
              <span class="pill ${c.status}">${c.status}</span>
            </div>
          `).join('')}
        </div>

        <div class="card">
          <div class="section-title">
            <span>Uncovered symbols</span>
            <span class="pill ${uncoveredTotal ? 'warn' : 'pass'}">${uncoveredTotal} total</span>
          </div>
          <p style="margin:0 0 12px;color:var(--muted);font-size:12.5px;">Items extracted from <code>src/</code> that aren't yet mentioned in the docs.</p>
          <div style="margin-bottom:12px;">
            <strong style="font-size:12.5px;">Slash commands (${plan.uncovered.slash_commands.length})</strong>
            <div style="margin-top:6px;display:flex;flex-wrap:wrap;gap:5px;">
              ${plan.uncovered.slash_commands.length
                ? plan.uncovered.slash_commands.map(x => `<span class="pill fail">/${esc(x)}</span>`).join('')
                : `<span class="pill pass">All covered</span>`}
            </div>
          </div>
          <div style="margin-bottom:12px;">
            <strong style="font-size:12.5px;">Settings keys (${plan.uncovered.settings_keys.length})</strong>
            <div style="margin-top:6px;display:flex;flex-wrap:wrap;gap:5px;">
              ${plan.uncovered.settings_keys.length
                ? plan.uncovered.settings_keys.map(x => `<span class="pill warn">${esc(x)}</span>`).join('')
                : `<span class="pill pass">All covered</span>`}
            </div>
          </div>
          <div>
            <strong style="font-size:12.5px;">Env vars (${plan.uncovered.env_vars.length})</strong>
            <div style="margin-top:6px;display:flex;flex-wrap:wrap;gap:5px;">
              ${plan.uncovered.env_vars.slice(0, 18).map(x => `<span class="pill neutral">${esc(x)}</span>`).join('')}
              ${plan.uncovered.env_vars.length > 18 ? `<button class="chip-btn" id="jump-env" type="button">+${plan.uncovered.env_vars.length - 18} more</button>` : ''}
              ${!plan.uncovered.env_vars.length ? `<span class="pill pass">All covered</span>` : ''}
            </div>
          </div>
          <div style="margin-top:16px;padding-top:12px;border-top:1px solid var(--border);font-size:12px;color:var(--faint);">
            Generated at ${esc(facts.generated_at)} · Backend output: <code>${esc(project.site_output)}</code>
          </div>
        </div>
      </div>
    `;
    document.getElementById('cta-open-docs').addEventListener('click', () => switchView('docs', 'index'));
    const jumpEnv = document.getElementById('jump-env');
    if (jumpEnv) jumpEnv.addEventListener('click', () => { factsTab = 'env'; switchView('facts'); });
  }

  // Inline Markdown formatter
  function inlineMd(text) {
    let s = esc(text);
    // Inline code first via placeholders
    const codes = [];
    s = s.replace(/`([^`]+)`/g, (_, code) => {
      codes.push(`<code>${code}</code>`);
      return `\u0000C${codes.length - 1}\u0000`;
    });
    // Images
    s = s.replace(/!\[([^\]]*)\]\(([^)\s]+)\)/g, (_, alt, src) => `<div class="img-placeholder">Media: <strong>${alt || src}</strong> (<code>${src}</code>)</div>`);
    // Links
    s = s.replace(/\[([^\]]+)\]\(([^)\s]+)\)/g, (_, label, href) => {
      if (href.startsWith('http://') || href.startsWith('https://')) {
        return `<a href="${href}" target="_blank" rel="noreferrer">${label}</a>`;
      }
      const m = href.match(/^\.\/([a-z0-9-]+)\.mdx(?:#([a-z0-9_-]+))?$/i) || href.match(/^\/([a-z0-9-]+)\/(?:#([a-z0-9_-]+))?$/i);
      if (m && docs[m[1]]) {
        return `<a href="#doc:${m[1]}" data-doc-link="${m[1]}">${label}</a>`;
      }
      return `<a href="${href}">${label}</a>`;
    });
    // Bold & italic
    s = s.replace(/\*\*([^*]+)\*\*/g, '<strong>$1</strong>');
    s = s.replace(/\*([^*]+)\*/g, '<em>$1</em>');
    // Restore inline code
    s = s.replace(/\u0000C(\d+)\u0000/g, (_, i) => codes[Number(i)]);
    return s;
  }

  function renderMdx(body) {
    const lines = body.replace(/\r\n/g, '\n').split('\n');
    const out = [];
    const toc = [];
    let i = 0;
    while (i < lines.length) {
      const line = lines[i];
      if (!line.trim()) { i++; continue; }

      // Fenced code block
      const fence = line.match(/^```(\S*)/);
      if (fence) {
        const lang = fence[1] || 'text';
        const buf = [];
        i++;
        while (i < lines.length && !lines[i].startsWith('```')) {
          buf.push(lines[i]);
          i++;
        }
        i++;
        const codeId = `code-${out.length}`;
        out.push(`<div class="code-wrap"><span class="code-lang">${esc(lang)}</span><button class="copy-btn" data-copy="${codeId}" type="button">Copy</button><pre><code id="${codeId}">${esc(buf.join('\n'))}</code></pre></div>`);
        continue;
      }

      // Callout component
      const callout = line.match(/^<Callout(?:\s+type="([^"]+)")?\s*>/);
      if (callout) {
        const kind = callout[1] === 'warn' ? 'warn' : 'info';
        const buf = [];
        i++;
        while (i < lines.length && !lines[i].trim().startsWith('</Callout>')) {
          buf.push(lines[i]);
          i++;
        }
        i++;
        out.push(`<div class="callout ${kind}">${buf.map(l => inlineMd(l)).join('<br>')}</div>`);
        continue;
      }

      // CommandCatalog component
      if (line.trim().startsWith('<CommandCatalog')) {
        out.push(`<div class="catalog-box"><strong>All ${facts.slash_commands.length} slash commands</strong> <span style="color:var(--faint);font-size:12px;">(rendered live from facts.json)</span><div class="catalog-grid">${facts.slash_commands.map(c => `<div class="catalog-item"><code>/${esc(c.name)}</code><div style="color:var(--muted);margin-top:2px;">${esc(c.description)}</div></div>`).join('')}</div></div>`);
        i++; continue;
      }

      // Skip standalone anchor tags but keep ID
      const anchor = line.trim().match(/^<a id="([^"]+)"[^>]*\/>$/);
      if (anchor) {
        out.push(`<span id="${esc(anchor[1])}"></span>`);
        i++; continue;
      }

      // Headings
      const h = line.match(/^(#{1,4})\s+(.+?)\s*$/);
      if (h) {
        const lvl = h[1].length;
        const text = h[2];
        const id = slugify(text);
        if (lvl === 2 || lvl === 3) toc.push({ lvl, text: text.replace(/`/g, ''), id });
        out.push(`<h${lvl} id="${esc(id)}">${inlineMd(text)}</h${lvl}>`);
        i++; continue;
      }

      // Markdown table
      if (line.includes('|') && i + 1 < lines.length && /^\|?[\s:|-]+\|[\s:|-]*$/.test(lines[i + 1].trim())) {
        const splitRow = (r) => r.trim().replace(/^\||\|$/g, '').split('|').map(c => c.trim());
        const headers = splitRow(line);
        i += 2;
        const rows = [];
        while (i < lines.length && lines[i].includes('|') && lines[i].trim()) {
          rows.push(splitRow(lines[i]));
          i++;
        }
        out.push(`<table><thead><tr>${headers.map(c => `<th>${inlineMd(c)}</th>`).join('')}</tr></thead><tbody>${rows.map(r => `<tr>${r.map(c => `<td>${inlineMd(c)}</td>`).join('')}</tr>`).join('')}</tbody></table>`);
        continue;
      }

      // Blockquote
      if (line.startsWith('>')) {
        const buf = [];
        while (i < lines.length && lines[i].startsWith('>')) {
          buf.push(lines[i].replace(/^>\s?/, ''));
          i++;
        }
        out.push(`<blockquote>${buf.map(l => inlineMd(l)).join('<br>')}</blockquote>`);
        continue;
      }

      // Bullet list
      if (/^\s*[-*]\s+/.test(line)) {
        const items = [];
        while (i < lines.length && /^\s*[-*]\s+/.test(lines[i])) {
          items.push(lines[i].replace(/^\s*[-*]\s+/, ''));
          i++;
        }
        out.push(`<ul>${items.map(it => `<li>${inlineMd(it)}</li>`).join('')}</ul>`);
        continue;
      }

      // Ordered list
      if (/^\s*\d+\.\s+/.test(line)) {
        const items = [];
        while (i < lines.length && /^\s*\d+\.\s+/.test(lines[i])) {
          items.push(lines[i].replace(/^\s*\d+\.\s+/, ''));
          i++;
        }
        out.push(`<ol>${items.map(it => `<li>${inlineMd(it)}</li>`).join('')}</ol>`);
        continue;
      }

      // Skip bare MDX import/export statements outside code fences
      if (/^(?:import|export)\s+/.test(line.trim()) && /from\s+['"]/.test(line)) {
        i++; continue;
      }

      // Skip bare JSX/HTML tags
      if (/^\s*<\/?[A-Z][A-Za-z0-9]*[^>]*>\s*$/.test(line)) {
        i++; continue;
      }

      // Paragraph
      const pbuf = [];
      while (i < lines.length && lines[i].trim() && !/^(#{1,4}\s|```|<Callout|<CommandCatalog|<a id=|>|\s*[-*]\s|\s*\d+\.\s)/.test(lines[i])) {
        pbuf.push(lines[i].trim());
        i++;
      }
      if (pbuf.length) out.push(`<p>${inlineMd(pbuf.join(' '))}</p>`);
      else i++;
    }
    return { html: out.join('\n'), toc };
  }

  function renderDocsNav(filter = '') {
    const q = filter.trim().toLowerCase();
    const navEl = document.getElementById('docs-nav');
    navEl.innerHTML = navigation.map(sec => {
      const items = sec.pages.filter(slug => {
        if (!q) return true;
        const doc = docs[slug] || { title: slug };
        return slug.toLowerCase().includes(q) || doc.title.toLowerCase().includes(q);
      });
      if (!items.length) return '';
      return `
        <div class="nav-group">${esc(sec.group)}</div>
        ${items.map(slug => {
          const doc = docs[slug] || { title: slug };
          const meta = pagePlanMap[slug];
          return `<button class="nav-item ${slug === currentSlug ? 'active' : ''}" data-slug="${esc(slug)}" type="button">
            <span>${esc(doc.title)}</span>
            <span class="dot ${meta ? meta.mode : 'assisted'}" title="${meta ? meta.mode : ''}"></span>
          </button>`;
        }).join('')}
      `;
    }).join('');
    navEl.querySelectorAll('.nav-item').forEach(btn => {
      btn.addEventListener('click', () => renderDocs(btn.dataset.slug));
    });
  }
  document.getElementById('nav-filter').addEventListener('input', (e) => renderDocsNav(e.target.value));

  function renderDocs(slug) {
    if (!docs[slug]) slug = 'index';
    currentSlug = slug;
    renderDocsNav(document.getElementById('nav-filter').value);
    const doc = docs[slug];
    const meta = pagePlanMap[slug];
    const { html, toc } = renderMdx(doc.body);
    const article = document.getElementById('docs-article');
    article.innerHTML = `
      <div style="display:flex;align-items:center;gap:8px;margin-bottom:8px;flex-wrap:wrap;">
        <span class="pill neutral">${esc(meta ? meta.group : 'Docs')}</span>
        <span class="pill ${meta ? meta.mode : 'assisted'}">${esc(meta ? meta.mode : 'assisted')}</span>
        <span class="pill ${meta ? meta.status : 'fresh'}">${esc(meta ? meta.status : 'fresh')}</span>
      </div>
      <h1>${esc(doc.title)}</h1>
      <p class="doc-desc">${esc(doc.description)}</p>
      ${html}
    `;
    article.querySelectorAll('[data-doc-link]').forEach(a => {
      a.addEventListener('click', (e) => {
        e.preventDefault();
        renderDocs(a.dataset.docLink);
        window.scrollTo({ top: 0, behavior: 'instant' });
      });
    });
    article.querySelectorAll('.copy-btn').forEach(btn => {
      btn.addEventListener('click', () => {
        const node = document.getElementById(btn.dataset.copy);
        if (!node) return;
        const text = node.textContent;
        if (navigator.clipboard && navigator.clipboard.writeText) {
          navigator.clipboard.writeText(text).catch(() => {});
        }
        const prev = btn.textContent;
        btn.textContent = 'Copied';
        setTimeout(() => btn.textContent = prev, 1200);
      });
    });

    const aside = document.getElementById('docs-aside');
    const pkt = packetMap[slug];
    aside.innerHTML = `
      <div style="font-size:11px;font-weight:700;text-transform:uppercase;letter-spacing:0.06em;color:var(--faint);margin-bottom:8px;">Source bindings</div>
      ${(meta?.sources || []).map(src => `<span class="source-chip">${esc(src)}</span>`).join('')}
      <div style="font-size:12px;color:var(--muted);margin:10px 0 14px;">
        SHA <code>${esc(meta?.page_sha || '')}</code> · ${meta?.words || 0} words
      </div>
      ${pkt ? `<button class="icon-btn" id="open-current-packet" style="width:100%;margin-bottom:16px;" type="button">Inspect maintenance packet</button>` : ''}
      <div style="font-size:11px;font-weight:700;text-transform:uppercase;letter-spacing:0.06em;color:var(--faint);margin:14px 0 6px;">On this page</div>
      ${toc.length
        ? toc.map(t => `<a class="toc-link ${t.lvl === 3 ? 'l3' : ''}" href="#${esc(t.id)}">${esc(t.text)}</a>`).join('')
        : `<span style="font-size:12px;color:var(--faint);">No section headings</span>`}
    `;
    const pktBtn = document.getElementById('open-current-packet');
    if (pktBtn) pktBtn.addEventListener('click', () => openPacketModal(slug));
  }

  // Pipeline view
  function renderPipeline() {
    const el = document.getElementById('view-pipeline');
    const filters = [
      ['all', `All (${plan.pages.length})`],
      ['fresh', `Fresh (${plan.counts.fresh})`],
      ['impacted_assisted', `Impacted (${plan.counts.impacted_assisted})`],
      ['stale_editorial', `Editorial drift (${plan.counts.stale_editorial})`],
      ['generated_drift', `Generated drift (${plan.counts.generated_drift})`],
    ];
    const rows = plan.pages.filter(p => pipelineFilter === 'all' || p.status === pipelineFilter);
    el.innerHTML = `
      <div class="hero">
        <div>
          <h1>Self-maintenance pipeline</h1>
          <p>Source-to-page dependency graph and freshness plan (base <code>${esc(plan.base_ref)}</code>, ledger ${plan.ledger_seeded ? 'seeded' : 'not seeded yet'}).</p>
        </div>
        <span class="pill neutral">${plan.packets.length} active packet(s)</span>
      </div>

      <div class="toolbar">
        ${filters.map(([k, lbl]) => `<button class="chip-btn ${pipelineFilter === k ? 'active' : ''}" data-pfilter="${k}" type="button">${esc(lbl)}</button>`).join('')}
      </div>

      <div class="data-table-wrap">
        <table class="data-table">
          <thead>
            <tr>
              <th>Page</th>
              <th>Mode</th>
              <th>Status</th>
              <th>Bound sources</th>
              <th>Packet</th>
            </tr>
          </thead>
          <tbody>
            ${rows.map(p => `
              <tr>
                <td>
                  <a href="#doc:${esc(p.slug)}" data-open-doc="${esc(p.slug)}"><strong>${esc(p.title)}</strong></a>
                  <div style="font-size:11.5px;color:var(--faint);"><code>${esc(p.slug)}.mdx</code> · ${p.words}w</div>
                </td>
                <td><span class="pill ${p.mode}">${esc(p.mode)}</span></td>
                <td><span class="pill ${p.status}">${esc(p.status)}</span></td>
                <td>${p.sources.map(s => `<span style="display:inline-block;font-family:var(--mono);font-size:11px;padding:2px 6px;border-radius:5px;background:var(--surface-2);border:1px solid var(--border);margin:1px 3px 2px 0;">${esc(s)}</span>`).join('')}</td>
                <td>${p.packet_path ? `<button class="icon-btn" data-open-packet="${esc(p.slug)}" type="button">Inspect</button>` : `<span style="color:var(--faint);font-size:12px;">—</span>`}</td>
              </tr>
            `).join('')}
          </tbody>
        </table>
      </div>
    `;
    el.querySelectorAll('[data-pfilter]').forEach(btn => {
      btn.addEventListener('click', () => { pipelineFilter = btn.dataset.pfilter; renderPipeline(); });
    });
    el.querySelectorAll('[data-open-doc]').forEach(a => {
      a.addEventListener('click', (e) => { e.preventDefault(); switchView('docs', a.dataset.openDoc); });
    });
    el.querySelectorAll('[data-open-packet]').forEach(btn => {
      btn.addEventListener('click', () => openPacketModal(btn.dataset.openPacket));
    });
  }

  // Runs & Separate Worker view (Mintlify Dispatcher / Shared Memory)
  async function refreshLiveDaemon() {
    if (!isHttp) return;
    try {
      const [stRes, rnRes] = await Promise.all([fetch('/api/status'), fetch('/api/runs')]);
      if (stRes.ok) daemonData = await stRes.json();
      if (rnRes.ok) {
        const d = await rnRes.json();
        runsData = d.runs || [];
        const shown = new Set(runsData.map(r => r.run_id));
        runsData = runsData.concat((d.pending || []).filter(r => !shown.has(r.run_id)));
        memoryData = d.memory || {};
      }
      if (currentView === 'runs') renderRuns(true);
    } catch (_) {}
  }

  async function post(url, body = {}) {
    const send = () => {
      const headers = { 'Content-Type': 'application/json' };
      const token = sessionStorage.getItem('docsync-token');
      if (token) headers.Authorization = `Bearer ${token}`;
      return fetch(url, { method: 'POST', headers, body: JSON.stringify(body) });
    };
    try {
      let res = await send();
      if (res.status === 401) {
        const token = prompt('This daemon needs its access token:');
        if (!token) return;
        sessionStorage.setItem('docsync-token', token);
        res = await send();
        if (res.status === 401) sessionStorage.removeItem('docsync-token');
      }
      if (!res.ok) {
        const data = await res.json().catch(() => ({}));
        alert(data.error || `Request failed (${res.status})`);
      }
    } catch (err) {
      alert(`Could not reach the daemon: ${err.message}`);
    } finally {
      await refreshLiveDaemon();
    }
  }

  function openDiffModal(run) {
    document.getElementById('packet-title').textContent = run.title || `Run diff: ${run.run_id} (${run.isolation})`;
    const body = run.diff_preview
      ? run.diff_preview
      : (run.regenerated && run.regenerated.length
          ? 'Regenerated:\n' + run.regenerated.join('\n')
          : 'No file diff emitted in this run.');
    document.getElementById('packet-body').innerHTML = `<pre class="json-pre">${esc(body)}</pre>`;
    packetModal.classList.add('open');
  }

  function renderRuns(skipFetch = false) {
    const el = document.getElementById('view-runs');
    const rev = memoryData.review || {};
    const acceptTxt = rev.accept_rate == null ? '—' : `${Math.round(rev.accept_rate * 100)}%`;
    const daemonBadge = daemonData.running
      ? `<span class="pill pass">Daemon running (PID ${esc(daemonData.pid)})</span>`
      : `<span class="pill neutral">${isHttp ? 'Daemon stopped' : 'Static snapshot (run docsync serve for live control)'}</span>`;

    const waiting = runsData.map((r, idx) => [r, idx]).filter(([r]) => r.review_status === 'pending');
    const reviewButtons = (r) => isHttp ? `
      <button class="icon-btn" data-run-approve="${esc(r.run_id)}" type="button">Approve</button>
      <button class="icon-btn" data-run-reject="${esc(r.run_id)}" type="button">Reject</button>` : '';
    const waitingCard = waiting.length ? `
      <div class="card" style="margin-bottom:16px;">
        <div class="section-title"><span>Waiting for your review (${waiting.length})</span></div>
        ${waiting.map(([r, idx]) => `
          <div style="display:flex;gap:12px;align-items:center;justify-content:space-between;flex-wrap:wrap;padding:10px 0;border-top:1px solid var(--line, var(--border));">
            <div style="flex:1 1 320px;min-width:0;">
              <strong>${esc(r.title || (r.files || []).join(', ') || r.run_id)}</strong>
              ${r.summary ? `<div style="color:var(--muted);font-size:13px;">${esc(r.summary)}</div>` : ''}
            </div>
            <div style="display:flex;gap:6px;">
              <button class="icon-btn" data-run-diff="${idx}" type="button">Read</button>
              ${reviewButtons(r)}
            </div>
          </div>`).join('')}
      </div>` : '';

    el.innerHTML = `
      <div class="hero">
        <div>
          <h1>Separate worker &amp; run history</h1>
          <p>Mintlify-style dispatcher → isolated worker subprocess → verify gate (+ rollback) → branch/proposal → shared memory (<code>runs.jsonl</code>).</p>
        </div>
        <div style="display:flex;gap:8px;align-items:center;flex-wrap:wrap;">
          ${daemonBadge}
          ${isHttp ? `<button class="icon-btn" id="btn-trigger-run" type="button">Run self-update now</button>` : ''}
        </div>
      </div>

      <div class="kpi-grid">
        <div class="card">
          <div class="kpi-label">Total worker runs</div>
          <div class="kpi-val">${memoryData.total_runs || runsData.length}</div>
          <div class="kpi-sub">${memoryData.successful_runs || 0} passed verify</div>
        </div>
        <div class="card">
          <div class="kpi-label">Regenerated / Updated</div>
          <div class="kpi-val">${memoryData.total_regenerated || 0} / ${memoryData.total_updated || 0}</div>
          <div class="kpi-sub">${memoryData.total_up_to_date || 0} UP_TO_DATE no-ops</div>
        </div>
        <div class="card">
          <div class="kpi-label">Auto-rollbacks</div>
          <div class="kpi-val">${memoryData.total_rollbacks || 0}</div>
          <div class="kpi-sub">Blocked by verify gate</div>
        </div>
        <div class="card">
          <div class="kpi-label">Review accept rate</div>
          <div class="kpi-val">${acceptTxt}</div>
          <div class="kpi-sub">${rev.approved || 0} approved · ${rev.rejected || 0} rejected · ${rev.pending || 0} pending</div>
        </div>
      </div>

      ${waitingCard}

      <div class="card">
        <div class="section-title">
          <span>Shared memory audit trail</span>
          <span style="font-size:12px;color:var(--faint);font-weight:500;">${esc(daemonData.isolation || 'stage')} isolation · ${esc(daemonData.runner || 'mock')} runner</span>
        </div>
        ${runsData.length ? `
          <div class="data-table-wrap">
            <table class="data-table">
              <thead>
                <tr>
                  <th>Run / PID</th>
                  <th>Trigger &amp; Mode</th>
                  <th>Outcome</th>
                  <th>Verify</th>
                  <th>Review</th>
                  <th>Actions</th>
                </tr>
              </thead>
              <tbody>
                ${runsData.map((r, idx) => `
                  <tr>
                    <td>
                      ${r.title ? `<strong>${esc(r.title)}</strong><br>` : ''}<code>${esc(r.run_id)}</code>
                      <div style="font-size:11.5px;color:var(--faint);">PID ${esc(r.pid)} · ${esc(r.duration_ms)}ms</div>
                    </td>
                    <td>
                      <span class="pill neutral">${esc(r.trigger)}</span>
                      <span class="pill generated">${esc(r.isolation)}</span>
                      ${r.branch ? `<div style="font-size:11px;margin-top:3px;"><code>${esc(r.branch)}</code></div>` : ''}
                    </td>
                    <td style="font-size:12px;">
                      regen: <strong>${(r.regenerated || []).length}</strong> ·
                      updated: <strong>${(r.updated || []).length}</strong> ·
                      up_to_date: <strong>${(r.up_to_date || []).length}</strong>
                      ${(r.errors || []).length ? `<div style="color:var(--muted);white-space:normal;">${esc(r.errors.join(' · ').slice(0, 300))}</div>` : ''}
                      ${r.rolled_back ? `<div><span class="pill fail">rolled back</span></div>` : ''}
                    </td>
                    <td><span class="pill ${r.verify_ok ? 'pass' : 'fail'}">${r.verify_ok ? 'pass' : 'fail'}</span></td>
                    <td><span class="pill ${r.review_status === 'approved' ? 'pass' : (r.review_status === 'rejected' ? 'fail' : (r.review_status === 'pending' ? 'warn' : 'neutral'))}">${esc(r.review_status || 'none')}</span></td>
                    <td style="white-space:nowrap;">
                      <button class="icon-btn" data-run-diff="${idx}" type="button">Diff</button>
                    </td>
                  </tr>
                `).join('')}
              </tbody>
            </table>
          </div>
        ` : `<p style="color:var(--muted);margin:0;">No worker runs recorded yet. Start with <code>python3 docs-engine/docsync daemon start</code> or run <code>python3 docs-engine/docsync worker-run</code>.</p>`}
      </div>
    `;

    el.querySelectorAll('[data-run-diff]').forEach(btn => {
      btn.addEventListener('click', () => openDiffModal(runsData[Number(btn.dataset.runDiff)]));
    });
    const trigBtn = document.getElementById('btn-trigger-run');
    if (trigBtn) {
      trigBtn.addEventListener('click', async () => {
        trigBtn.disabled = true;
        trigBtn.textContent = 'Running...';
        await post('/api/trigger?wait=1', { trigger: 'viewer_ui', wait: true });
      });
    }
    el.querySelectorAll('[data-run-approve]').forEach(btn => {
      btn.addEventListener('click', async () => {
        btn.disabled = true;
        await post(`/api/runs/${encodeURIComponent(btn.dataset.runApprove)}/approve`);
      });
    });
    el.querySelectorAll('[data-run-reject]').forEach(btn => {
      btn.addEventListener('click', async () => {
        btn.disabled = true;
        await post(`/api/runs/${encodeURIComponent(btn.dataset.runReject)}/reject`);
      });
    });
    if (!skipFetch) refreshLiveDaemon();
  }

  // Facts IR view
  function renderFacts() {
    const el = document.getElementById('view-facts');
    const tabs = [
      ['slash', `Slash commands (${facts.slash_commands.length})`],
      ['cli', `CLI flags (${facts.cli.options.length})`],
      ['settings', `Settings keys (${facts.settings_keys.length})`],
      ['env', `Env vars (${facts.env_vars.length})`],
    ];
    let bodyHtml = '';
    if (factsTab === 'slash') {
      bodyHtml = `<div class="data-table-wrap"><table class="data-table"><thead><tr><th>Command</th><th>Description</th><th>Doc link</th></tr></thead><tbody>` +
        facts.slash_commands.map(c => `<tr data-row><td><code>/${esc(c.name)}</code></td><td>${esc(c.description)}</td><td>${c.href ? `<span class="pill pass">${esc(c.href)}</span>` : `<span class="pill fail">missing</span>`}</td></tr>`).join('') +
        `</tbody></table></div>`;
    } else if (factsTab === 'cli') {
      bodyHtml = `<div class="data-table-wrap"><table class="data-table"><thead><tr><th>Flag</th><th>Description</th></tr></thead><tbody>` +
        facts.cli.options.map(o => `<tr data-row><td><code>${esc(o.flag)}</code></td><td>${esc(o.description)}</td></tr>`).join('') +
        `</tbody></table></div>`;
    } else if (factsTab === 'settings') {
      bodyHtml = `<div class="data-table-wrap"><table class="data-table"><thead><tr><th>Key</th><th>Description</th><th>Status</th></tr></thead><tbody>` +
        facts.settings_keys.map(k => `<tr data-row><td><code>${esc(k.name)}</code></td><td>${esc(k.description || '—')}</td><td>${k.doc_ref ? `<span class="pill pass">documented</span>` : `<span class="pill warn">uncovered</span>`}</td></tr>`).join('') +
        `</tbody></table></div>`;
    } else {
      bodyHtml = `<div class="data-table-wrap"><table class="data-table"><thead><tr><th>Variable</th><th>Source files</th><th>Docs</th></tr></thead><tbody>` +
        facts.env_vars.map(e => `<tr data-row><td><code>${esc(e.name)}</code></td><td>${e.files.slice(0, 3).map(f => `<code style="font-size:11.5px;">${esc(f)}</code>`).join(' ')}</td><td>${e.documented ? e.doc_pages.map(p => `<a href="#doc:${esc(p)}" data-open-doc="${esc(p)}" class="pill pass">${esc(p)}</a>`).join(' ') : `<span class="pill neutral">internal/uncovered</span>`}</td></tr>`).join('') +
        `</tbody></table></div>`;
    }

    el.innerHTML = `
      <div class="hero">
        <div>
          <h1>Facts IR explorer</h1>
          <p>Deterministic source-of-truth extracted directly from Zig source files (used for generation and LLM grounding).</p>
        </div>
      </div>
      <div class="toolbar">
        ${tabs.map(([k, lbl]) => `<button class="chip-btn ${factsTab === k ? 'active' : ''}" data-ftab="${k}" type="button">${esc(lbl)}</button>`).join('')}
        <div class="spacer"></div>
        <input class="input" id="facts-filter" type="search" placeholder="Filter current table...">
      </div>
      ${bodyHtml}
    `;
    el.querySelectorAll('[data-ftab]').forEach(btn => {
      btn.addEventListener('click', () => { factsTab = btn.dataset.ftab; renderFacts(); });
    });
    el.querySelectorAll('[data-open-doc]').forEach(a => {
      a.addEventListener('click', (e) => { e.preventDefault(); switchView('docs', a.dataset.openDoc); });
    });
    document.getElementById('facts-filter').addEventListener('input', (e) => {
      const q = e.target.value.trim().toLowerCase();
      el.querySelectorAll('[data-row]').forEach(tr => {
        tr.style.display = !q || tr.textContent.toLowerCase().includes(q) ? '' : 'none';
      });
    });
  }

  // Verify view
  function renderVerify() {
    const el = document.getElementById('view-verify');
    const vc = verify.counts;
    el.innerHTML = `
      <div class="hero">
        <div>
          <h1>Verification gate</h1>
          <p>Deterministic integrity checks run before any doc update is accepted or merged.</p>
        </div>
        <span class="pill ${verify.ok ? 'pass' : 'fail'}">${vc.pass} pass · ${vc.warn} warn · ${vc.fail} fail</span>
      </div>
      ${verify.checks.map(c => `
        <div class="check-row">
          <div class="check-head">
            <div>
              <strong>${esc(c.title)}</strong>
              <span style="color:var(--faint);font-size:12px;margin-left:6px;"><code>${esc(c.id)}</code></span>
              <div style="color:var(--muted);font-size:13px;margin-top:2px;">${esc(c.detail)}</div>
            </div>
            <span class="pill ${c.status}">${esc(c.status)}</span>
          </div>
          ${c.items && c.items.length ? `<div class="check-items">${c.items.map(it => esc(it)).join('\n')}</div>` : ''}
        </div>
      `).join('')}
    `;
  }

  // Packet modal
  const packetModal = document.getElementById('packet-modal');
  function openPacketModal(slug) {
    const pkt = packetMap[slug];
    if (!pkt) return;
    document.getElementById('packet-title').textContent = `Maintenance packet: ${slug}.mdx`;
    document.getElementById('packet-body').innerHTML = `<pre class="json-pre">${esc(JSON.stringify(pkt, null, 2))}</pre>`;
    packetModal.classList.add('open');
  }
  document.getElementById('close-packet').addEventListener('click', () => packetModal.classList.remove('open'));
  packetModal.addEventListener('click', (e) => { if (e.target === packetModal) packetModal.classList.remove('open'); });

  // Global search modal
  const searchModal = document.getElementById('search-modal');
  const searchInput = document.getElementById('search-input');
  const searchResults = document.getElementById('search-results');

  const searchIndex = [
    ...facts.pages.map(p => ({ kind: 'page', title: p.title, sub: `${p.group} · ${p.mode}`, key: p.slug, text: `${p.title} ${p.description} ${p.slug}`.toLowerCase() })),
    ...facts.slash_commands.map(c => ({ kind: 'cmd', title: `/${c.name}`, sub: c.description, key: c.href, text: `/${c.name} ${c.description}`.toLowerCase() })),
    ...facts.cli.options.map(o => ({ kind: 'flag', title: o.flag, sub: o.description, key: 'command-line', text: `${o.flag} ${o.description}`.toLowerCase() })),
    ...facts.settings_keys.map(k => ({ kind: 'setting', title: k.name, sub: k.description || 'setting key', key: 'settings', text: `${k.name} ${k.id} ${k.description}`.toLowerCase() })),
    ...facts.env_vars.map(e => ({ kind: 'env', title: e.name, sub: e.files.slice(0, 2).join(', '), key: e.doc_pages[0] || '', text: e.name.toLowerCase() })),
  ];

  function renderSearch(q) {
    const query = q.trim().toLowerCase();
    const hits = query
      ? searchIndex.filter(it => it.text.includes(query)).slice(0, 25)
      : searchIndex.slice(0, 12);
    if (!hits.length) {
      searchResults.innerHTML = `<div style="padding:18px;text-align:center;color:var(--muted);">No matches for "${esc(q)}".</div>`;
      return;
    }
    searchResults.innerHTML = hits.map((h, idx) => `
      <button class="search-hit" data-hit="${idx}" type="button">
        <div style="display:flex;align-items:center;justify-content:space-between;gap:8px;">
          <strong>${esc(h.title)}</strong>
          <span class="pill neutral">${esc(h.kind)}</span>
        </div>
        <small>${esc(h.sub)}</small>
      </button>
    `).join('');
    searchResults.querySelectorAll('.search-hit').forEach(btn => {
      btn.addEventListener('click', () => {
        const hit = hits[Number(btn.dataset.hit)];
        closeSearch();
        if (hit.kind === 'page') switchView('docs', hit.key);
        else if (hit.kind === 'flag') switchView('docs', 'command-line');
        else if (hit.kind === 'setting') switchView('docs', 'settings');
        else if (hit.kind === 'cmd') {
          const m = (hit.key || '').match(/^\/([a-z0-9-]+)\//);
          if (m) switchView('docs', m[1]);
          else { factsTab = 'slash'; switchView('facts'); }
        } else if (hit.kind === 'env') {
          if (hit.key) switchView('docs', hit.key);
          else { factsTab = 'env'; switchView('facts'); }
        }
      });
    });
  }
  const openSearch = () => {
    searchModal.classList.add('open');
    searchInput.value = '';
    renderSearch('');
    setTimeout(() => searchInput.focus(), 10);
  };
  const closeSearch = () => searchModal.classList.remove('open');
  document.getElementById('open-search').addEventListener('click', openSearch);
  document.getElementById('close-search').addEventListener('click', closeSearch);
  searchModal.addEventListener('click', (e) => { if (e.target === searchModal) closeSearch(); });
  searchInput.addEventListener('input', (e) => renderSearch(e.target.value));
  document.addEventListener('keydown', (e) => {
    if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === 'k') {
      e.preventDefault();
      if (searchModal.classList.contains('open')) closeSearch();
      else openSearch();
    } else if (e.key === 'Escape') {
      closeSearch();
      packetModal.classList.remove('open');
    }
  });

  renderOverview();
})();
</script>
</body>
</html>
"""


def build_viewer(
    cfg: DocsConfig,
    facts: dict[str, Any],
    plan: dict[str, Any],
    verify: dict[str, Any],
    out_path: Path | None = None,
) -> Path:
    payload = _collect_viewer_payload(cfg, facts, plan, verify)
    html = (
        HTML_TEMPLATE
        .replace("__TITLE__", cfg.name)
        .replace("__DATA__", _safe_json_for_script(payload))
    )
    target = out_path or (cfg.output_dir / "viewer.html")
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_text(html, encoding="utf-8")

    mirror = cfg.viewer_mirror if out_path is None else None
    if mirror is not None:
        mirror.parent.mkdir(parents=True, exist_ok=True)
        mirror.write_text(html, encoding="utf-8")
    return target
