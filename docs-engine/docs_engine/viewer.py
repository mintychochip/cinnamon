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
    --bg: #ffffff;
    --surface: #ffffff;
    --surface-2: #f5f6f5;
    --border: #e9ebea;
    --border-strong: #d7dbd9;
    --text: #121715;
    --muted: #485450;
    --faint: #6b7672;
    --accent: #0a7a4e;
    --accent-soft: #e9f7ef;
    --accent-border: #a9dcc2;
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
    --shadow: none;
    --radius: 12px;
    --side: #fafbfa; --ink: #121715; --on-ink: #ffffff;
    --font: Inter, -apple-system, BlinkMacSystemFont, "Segoe UI", Inter, Roboto, Helvetica, Arial, sans-serif;
    --mono: ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, "Liberation Mono", monospace;
  }
  [data-theme="dark"] {
    --bg: #0d0e0d;
    --surface: #141615;
    --surface-2: #1c1f1d;
    --border: #2e3330;
    --border-strong: #4a514d;
    --text: #eef1ef;
    --muted: #a9b2ae;
    --faint: #868f8b;
    --accent: #4cc38a;
    --accent-soft: rgba(76,195,138,0.13);
    --accent-border: rgba(76,195,138,0.35);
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
    --side: #111312; --ink: #f3f5f4; --on-ink: #111412;
    --code-bg: #090b0c;
    --code-text: #e5e7eb;
    --shadow: none;
  }
  * { box-sizing: border-box; }
  html, body {
    margin: 0; padding: 0;
    background: var(--bg); color: var(--text);
    font-family: var(--font);
    font-size: 14px;
    line-height: 1.5;
    min-height: 100%;
  }
  a { color: var(--accent); text-decoration: none; }
  a:hover { text-decoration: underline; }
  code, pre { font-family: var(--mono); }
  button { font-family: inherit; cursor: pointer; }

  /* Sidebar */
  body { display: grid; grid-template-columns: 256px minmax(0, 1fr); }
  .side {
    position: sticky; top: 0; height: 100vh; overflow-y: auto; z-index: 40;
    background: var(--side); border-right: 1px solid var(--border);
    padding: 14px 12px; display: flex; flex-direction: column; gap: 14px;
  }
  .brand { display: flex; align-items: center; gap: 9px; padding: 2px 6px; font-weight: 550; font-size: 15px; letter-spacing: -0.01em; }
  .brand-mark { width: 22px; height: 22px; border-radius: 6px; background: var(--ink); color: var(--on-ink); font-size: 12px; font-weight: 600; display: grid; place-items: center; }
  .side-btn { margin-left: auto; width: 30px; height: 30px; display: grid; place-items: center; background: none; border: 0; border-radius: 7px; color: var(--faint); }
  .side-btn:hover { background: var(--surface-2); color: var(--text); }
  #side-menu { display: none; }
  .ico { width: 16px; height: 16px; flex: none; fill: none; stroke: currentColor; stroke-width: 1.6; stroke-linecap: round; stroke-linejoin: round; }
  .search-btn { display: flex; align-items: center; gap: 8px; width: 100%; height: 34px; padding: 0 8px 0 10px; background: var(--surface); border: 1px solid var(--border); border-radius: 8px; color: var(--faint); font-size: 13.5px; }
  .search-btn:hover { border-color: var(--border-strong); }
  .kbd { margin-left: auto; font-size: 11px; border: 1px solid var(--border); border-radius: 4px; padding: 1px 5px; }
  .tabs { display: grid; gap: 2px; }
  .tab {
    display: flex; align-items: center; gap: 10px; width: 100%; min-height: 34px; padding: 0 8px;
    background: none; border: 0; border-radius: 8px; color: var(--muted); font-size: 14px; font-weight: 500; text-align: left;
  }
  .tab:hover { background: var(--surface-2); color: var(--text); }
  .tab.active { background: var(--accent-soft); color: var(--accent); }
  .tab-more > summary { list-style: none; cursor: pointer; } .tab-more > summary::-webkit-details-marker { display: none; }
  .tab-more > div { display: grid; gap: 2px; padding-left: 26px; }
  .tab-more[open] > summary .chev { transform: rotate(90deg); } .chev { margin-left: auto; width: 14px; height: 14px; }
  body:not([data-view="autopilot"]) #side-list { display: none; }
  .side-head { display: flex; align-items: center; justify-content: space-between; padding: 10px 4px 4px 8px; font-size: 13px; font-weight: 500; color: var(--faint); }
  .side-head select { font: inherit; font-size: 13px; color: var(--muted); background: none; border: 0; padding: 4px 2px; border-radius: 6px; cursor: pointer; }
  .side-day { padding: 8px 8px 4px; font-size: 12px; color: var(--faint); }
  .side-item { display: grid; gap: 1px; width: 100%; padding: 8px; background: none; border: 0; border-radius: 8px; text-align: left; color: var(--text); }
  .side-item:hover { background: var(--surface-2); } .side-item.active { background: var(--surface-2); box-shadow: inset 2px 0 0 var(--accent); border-radius: 3px 8px 8px 3px; }
  .side-item strong { font-size: 13.5px; font-weight: 500; line-height: 1.4; }
  .side-item span { font-size: 12.5px; color: var(--faint); }
  .side-none { padding: 4px 8px; font-size: 13px; color: var(--faint); margin: 0; }
  :focus-visible { outline: 2px solid var(--accent); outline-offset: 2px; }
  @media (max-width: 860px) {
    body { display: block; }
    .side { position: static; height: auto; border-right: 0; border-bottom: 1px solid var(--border); padding: 10px 14px; gap: 10px; }
    .side-btn, #side-menu { width: 40px; height: 40px; } #side-menu { display: grid; margin-left: 0; }
    .side:not(.open) > :not(.brand) { display: none; }
  }

  .icon-btn {
    background: var(--surface-2); border: 1px solid var(--border);
    color: var(--text); border-radius: 8px; padding: 5px 10px; font-size: 12.5px;
  }
  .icon-btn:hover { border-color: var(--border-strong); }

  /* Layout Containers */
  .view { display: none; }
  .view.active { display: block; }
  .container { max-width: 1080px; margin: 0 auto; padding: 36px 28px 64px; }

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
    grid-template-columns: 230px minmax(0, 1fr) 230px;
    min-height: 100vh;
  }
  .docs-sidebar {
    border-right: 1px solid var(--border);
    padding: 16px 12px 40px;
    position: sticky; top: 0; height: 100vh; overflow-y: auto;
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
    position: sticky; top: 0; height: 100vh; overflow-y: auto;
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
  #view-autopilot { font-size: 15px; line-height: 1.6; letter-spacing: -0.005em; }
  #view-autopilot p { margin: 0 0 12px; }
  .ap-quiet { color: var(--muted); } .ap-faint { color: var(--faint); font-size: 13px; }
  .ap-b { display: inline-flex; align-items: center; justify-content: center; gap: 7px; height: 36px; padding: 0 14px; border-radius: 9px; font-size: 14px; font-weight: 500; white-space: nowrap; border: 1px solid var(--border-strong); background: var(--surface); color: var(--text); }
  .ap-b:hover:not(:disabled) { background: var(--surface-2); text-decoration: none; }
  .ap-b.ink { background: var(--ink); border-color: var(--ink); color: var(--on-ink); } .ap-b.ink:hover:not(:disabled) { background: var(--ink); opacity: 0.88; }
  .ap-b:disabled, .ap-send:disabled { opacity: 0.45; cursor: default; }
  .ap-toast { padding: 10px 14px; margin: 0 0 20px !important; border: 1px solid var(--border-strong); border-radius: 10px; font-size: 14px; }

  .ap-head { position: sticky; top: 0; z-index: 10; display: flex; align-items: center; gap: 16px; min-height: 64px; padding: 12px 24px; background: var(--bg); border-bottom: 1px solid var(--border); }
  .ap-head > div:first-child { min-width: 0; flex: 1; }
  .ap-head strong { display: block; font-weight: 550; font-size: 15px; line-height: 1.35; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
  .ap-head span { font-size: 13px; color: var(--faint); }
  .ap-do { display: flex; gap: 8px; }
  .ap-state { padding: 4px 10px; border-radius: 7px; font-size: 13px !important; font-weight: 500; background: var(--surface-2); } .ap-state.ok { background: var(--accent-soft); color: var(--accent) !important; }

  .ap-open { min-height: 100vh; display: flex; flex-direction: column; }
  .ap-thread { flex: 1; width: 100%; max-width: 728px; margin: 0 auto; padding: 36px 24px 40px; }
  .ap-msg { display: grid; grid-template-columns: 28px minmax(0, 1fr); gap: 0 12px; margin-bottom: 32px; }
  .ap-face { width: 28px; height: 28px; border-radius: 8px; display: grid; place-items: center; background: var(--accent-soft); color: var(--accent); }
  .ap-who { font-size: 14px; line-height: 28px; margin-bottom: 6px; } .ap-who b { font-weight: 550; } .ap-who span { color: var(--faint); font-size: 13px; margin-left: 6px; }
  .ap-where { color: var(--faint); font-size: 14px; margin-bottom: 4px !important; } .ap-where b { font-weight: 500; color: var(--accent); }
  .ap-msg h1 { margin: 2px 0 16px; font-size: 24px; font-weight: 550; line-height: 1.3; letter-spacing: -0.02em; text-wrap: balance; }
  .ap-now { font-size: 17px; line-height: 1.55; margin-bottom: 14px !important; text-wrap: pretty; }
  .ap-aside { color: var(--muted); margin-bottom: 8px !important; text-wrap: pretty; } .ap-aside b { font-weight: 550; color: var(--text); }
  .ap-exact { margin-top: 22px; } .ap-exact:empty { display: none; }
  .ap-decide { display: flex; align-items: center; flex-wrap: wrap; gap: 8px; margin: 22px 0 26px; } .ap-decide .ap-b { height: 40px; padding: 0 18px; } .ap-decide .ap-faint { margin-left: 4px; }
  .ap-in h3 { margin: 18px 0 8px; font-size: 13px; font-weight: 550; color: var(--faint); } .ap-in h3:first-child { margin-top: 4px; }
  .ap-box { border: 1px solid var(--border); border-radius: 12px; overflow: hidden; }
  .ap-box > * + * { border-top: 1px solid var(--border); }
  .ap-box summary { display: flex; align-items: center; gap: 10px; min-height: 46px; padding: 0 14px; cursor: pointer; list-style: none; font-size: 14px; }
  .ap-box summary::-webkit-details-marker { display: none; } .ap-box summary:hover { background: var(--surface-2); } .ap-box summary .ico { color: var(--faint); }
  .ap-box details[open] > summary .chev { transform: rotate(90deg); }
  .ap-box summary b { font-weight: 500; } .ap-num { margin-left: auto; font-size: 13px; color: var(--faint); font-variant-numeric: tabular-nums; } .ap-num + .chev { margin-left: 0; }
  .ap-num i { font-style: normal; color: var(--pass); } .ap-num u { text-decoration: none; color: var(--fail); margin-left: 6px; }
  .ap-in { padding: 6px 16px 16px 40px; font-size: 14.5px; }
  .ap-in ul { margin: 0; padding: 0; list-style: none; } .ap-in li + li { margin-top: 12px; } .ap-in li { overflow-wrap: anywhere; }
  .ap-change { overflow-wrap: anywhere; }
  .ap-change ins { text-decoration: none; background: var(--pass-bg); border-radius: 3px; padding: 2px 1px; } .ap-change del { background: var(--fail-bg); color: var(--fail); border-radius: 3px; padding: 2px 1px; } .ap-skip { color: var(--faint); }
  .ap-you { display: flex; flex-direction: column; align-items: flex-end; margin-bottom: 32px; }
  .ap-you > div { max-width: 82%; padding: 10px 15px; border-radius: 14px; background: var(--surface-2); white-space: pre-wrap; overflow-wrap: anywhere; } .ap-you span { margin-top: 5px; }
  .ap-says { white-space: pre-wrap; overflow-wrap: anywhere; }
  .ap-bar { display: flex; gap: 4px; max-width: 320px; margin: 4px 0 10px; } .ap-bar i { flex: 1; height: 4px; border-radius: 2px; background: var(--border-strong); }
  .ap-bar i.done, .ap-bar i.active { background: var(--accent); } .ap-bar i.failed { background: var(--fail); } .ap-bar i.active { animation: ap-pulse 1.4s ease-in-out infinite; }
  @keyframes ap-pulse { 50% { opacity: 0.3; } } @media (prefers-reduced-motion: reduce) { .ap-bar i.active { animation: none; } }
  .ap-foot { position: sticky; bottom: 0; background: linear-gradient(transparent, var(--bg) 22px); padding: 22px 0 20px; }
  .ap-foot > form { max-width: 728px; margin: 0 auto; padding: 0 24px 0 64px; }
  .ap-composer { display: flex; align-items: flex-end; gap: 8px; padding: 8px 8px 8px 16px; background: var(--surface); border: 1px solid var(--border-strong); border-radius: 14px; }
  .ap-composer:focus-within { border-color: var(--accent); }
  .ap-composer textarea { flex: 1; min-width: 0; height: 36px; max-height: 180px; padding: 6px 0; font: inherit; line-height: 24px; color: var(--text); background: none; border: 0; outline: 0; resize: none; field-sizing: content; }
  .ap-composer textarea::placeholder { color: var(--faint); }
  .ap-send { flex: none; width: 36px; height: 36px; display: grid; place-items: center; border: 0; border-radius: 9px; background: var(--ink); color: var(--on-ink); }

  .ap-home { max-width: 824px; margin: 0 auto; padding: 48px 28px 72px; }
  .ap-title { display: flex; align-items: flex-start; justify-content: space-between; gap: 20px; margin-bottom: 28px; }
  .ap-home h1 { margin: 0 0 4px; font-size: 26px; font-weight: 550; letter-spacing: -0.02em; line-height: 1.25; }
  .ap-home h2 { margin: 40px 0 12px; font-size: 16px; font-weight: 550; letter-spacing: -0.01em; }
  .ap-row { display: flex; align-items: center; gap: 14px; padding: 16px 18px; }
  .ap-row > div { flex: 1; min-width: 0; } .ap-row b { font-weight: 550; } .ap-row p { margin: 0 !important; font-size: 14px; }
  .ap-switch { flex: none; width: 42px; height: 24px; padding: 2px; border: 0; border-radius: 99px; background: var(--border-strong); transition: background 0.15s; }
  .ap-switch::before { content: ""; display: block; width: 20px; height: 20px; border-radius: 50%; background: #fff; transition: transform 0.15s; }
  .ap-switch[aria-checked="true"] { background: var(--accent); } .ap-switch[aria-checked="true"]::before { transform: translateX(18px); }
  .ap-badge { padding: 2px 9px; border-radius: 6px; font-size: 12.5px; font-weight: 500; background: var(--surface-2); color: var(--muted); } .ap-badge.ok { background: var(--accent-soft); color: var(--accent); } .ap-badge.bad { background: var(--fail-bg); color: var(--fail); }
  .ap-rules { margin: 0; padding: 4px 18px 4px 34px; } .ap-rules li { padding: 9px 0; }
  @media (max-width: 860px) {
    .ap-open { min-height: calc(100vh - 62px); }
    .ap-head { flex-wrap: wrap; padding: 12px 16px; gap: 10px; } .ap-head strong { white-space: normal; } .ap-do { width: 100%; } .ap-do .ap-b { flex: 1; height: 42px; }
    .ap-thread { padding: 24px 16px; } .ap-msg { grid-template-columns: minmax(0, 1fr); } .ap-msg > .ap-face { display: none; } .ap-foot { padding: 20px 0 14px; } .ap-foot > form { padding: 0 16px; } .ap-decide .ap-b { flex: 1; height: 44px; } .ap-decide .ap-faint { flex: 1 1 100%; margin: 0; }
    .ap-home { padding: 28px 16px 56px; } .ap-in { padding-left: 16px; } .ap-send { width: 40px; height: 40px; }
  }
  .json-pre {
    background: var(--code-bg); color: var(--code-text);
    padding: 14px; border-radius: 8px; font-size: 12px; overflow-x: auto; margin: 0;
  }
</style>
</head>
<body>

<aside class="side" aria-label="Main">
  <div class="brand">
    <span class="brand-mark" aria-hidden="true">S</span>
    <span id="brand-name">Docs</span>
    <button class="side-btn" id="theme-toggle" type="button" aria-label="Switch between light and dark"><svg class="ico" viewBox="0 0 20 20" aria-hidden="true"><circle cx="10" cy="10" r="3.2"/><path d="M10 2.5v1.8M10 15.7v1.8M2.5 10h1.8M15.7 10h1.8M4.7 4.7L6 6M14 14l1.3 1.3M15.3 4.7L14 6M6 14l-1.3 1.3"/></svg></button>
    <button class="side-btn" id="side-menu" type="button" aria-label="Menu" aria-expanded="false"><svg class="ico" viewBox="0 0 20 20" aria-hidden="true"><path d="M3 6h14M3 10h14M3 14h14"/></svg></button>
  </div>
  <button class="search-btn" id="open-search" type="button"><svg class="ico" viewBox="0 0 20 20" aria-hidden="true"><circle cx="9" cy="9" r="5.5"/><path d="M13.2 13.2L17 17"/></svg><span>Search</span><span class="kbd">Ctrl K</span></button>
  <nav class="tabs" aria-label="Views">
    <button class="tab" data-view="autopilot" type="button"><svg class="ico" viewBox="0 0 20 20" aria-hidden="true"><path d="M10 2.5l1.9 5.6 5.6 1.9-5.6 1.9L10 17.5l-1.9-5.6L2.5 10l5.6-1.9z"/></svg>Autopilot</button>
    <button class="tab" data-view="docs" type="button"><svg class="ico" viewBox="0 0 20 20" aria-hidden="true"><path d="M10 5.2C8.3 4 6 3.6 3 3.8v11.4c3-.2 5.3.2 7 1.4 1.7-1.2 4-1.6 7-1.4V3.8c-3-.2-5.3.2-7 1.4zm0 0v11.4"/></svg>Docs</button>
    <details class="tab-more">
      <summary class="tab"><svg class="ico" viewBox="0 0 20 20" aria-hidden="true"><path d="M3 5.5h8M15 5.5h2M3 14.5h2M9 14.5h8M13 3.5v4M7 12.5v4"/></svg>Tools<svg class="ico chev" viewBox="0 0 20 20" aria-hidden="true"><path d="M8 5l5 5-5 5"/></svg></summary>
      <div>
        <button class="tab" data-view="overview" type="button">Overview</button>
        <button class="tab" data-view="pipeline" type="button">Pages and sources</button>
        <button class="tab" data-view="runs" type="button">Local runs</button>
        <button class="tab" data-view="facts" type="button">Extracted facts</button>
        <button class="tab" data-view="verify" type="button">Docs checks</button>
      </div>
    </details>
  </nav>
  <div id="side-list"></div>
</aside>

<main>
  <section id="view-autopilot" class="view"></section>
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
    document.body.dataset.view = view;
    closeMenu();
    document.querySelectorAll('.tab').forEach(btn => btn.classList.toggle('active', btn.dataset.view === view));
    document.querySelectorAll('.view').forEach(sec => sec.classList.toggle('active', sec.id === `view-${view}`));
    if (view === 'autopilot') loadAutopilot();
    if (view === 'docs') renderDocs(slug || currentSlug);
    if (view === 'pipeline') renderPipeline();
    if (view === 'runs') renderRuns();
    if (view === 'facts') renderFacts();
    if (view === 'verify') renderVerify();
    window.scrollTo({ top: 0, behavior: 'instant' });
  };
  document.querySelectorAll('.tab').forEach(btn => {
    if (btn.dataset.view) btn.addEventListener('click', () => {
      if (btn.dataset.view === 'autopilot') { apSel = null; apNote = ''; }
      switchView(btn.dataset.view);
    });
  });
  const side = document.querySelector('.side'), menu = document.getElementById('side-menu');
  function closeMenu() { const m = document.getElementById('side-menu'); document.querySelector('.side').classList.remove('open'); m.setAttribute('aria-expanded', 'false'); }
  menu.addEventListener('click', () => menu.setAttribute('aria-expanded', String(side.classList.toggle('open'))));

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

  // Autopilot: the docs agent on GitHub
  let apData = null, apError = '', apSeen = '', apDraft = '', apNote = '', apBusy = false, apSel, apFilter = 'OPEN', apQueued = 0;
  const ago = (iso) => {
    const s = Math.max(0, (Date.now() - Date.parse(iso)) / 1000);
    if (s < 60) return 'just now';
    if (s < 3600) return `${Math.floor(s / 60)} min ago`;
    if (s < 86400) return `${Math.floor(s / 3600)} h ago`;
    return `${Math.floor(s / 86400)} d ago`;
  };
  const webUrl = (u) => /^https:\/\/github\.com\//.test(u || '') ? esc(u) : '#';

  async function loadAutopilot() {
    if (!isHttp) { apError = 'Open this page from the local service to see Autopilot: docsync daemon start'; renderAutopilot(); return; }
    if (!apData) renderAutopilot();
    try {
      const res = await fetch('/api/autopilot');
      const data = await res.json();
      if (res.ok) { apData = data; apError = ''; } else apError = data.error || 'GitHub could not be read.';
    } catch (_) { apError = 'The local service is not answering.'; }
    renderAutopilot();
  }
  setInterval(() => { if (currentView === 'autopilot' && !document.hidden && !apBusy) loadAutopilot(); }, 8000);

  async function apAct(action, body, question) {
    if (question && !confirm(question)) return;
    apBusy = true; apNote = 'Working…'; renderAutopilot(true);
    try {
      const res = await fetch(`/api/autopilot/${action}`, { method: 'POST', headers: authHeaders(), body: JSON.stringify(body || {}) });
      const data = await res.json();
      apNote = data.message || data.error || '';
      if (res.ok && action === 'run') { apQueued = Date.now(); apNote = ''; }
      if (res.ok && action === 'comment') apDraft = '';
      if (res.ok && (action === 'merge' || action === 'close')) apSel = null;
    } catch (err) { apNote = `Could not reach the local service: ${err.message}`; }
    apBusy = false;
    await loadAutopilot();
    renderAutopilot(true);
    const shownNote = apNote;
    setTimeout(() => { if (apNote === shownNote) { apNote = ''; renderAutopilot(); } }, 12000);
  }

  const ICON = {"spark": "<path d=\"M10 2.5l1.9 5.6 5.6 1.9-5.6 1.9L10 17.5l-1.9-5.6L2.5 10l5.6-1.9z\"/>", "chev": "<path d=\"M8 5l5 5-5 5\"/>", "file": "<path d=\"M5 2.8h6.5L15.5 7v10.2H5zM11.5 2.8V7h4\"/>", "check": "<path d=\"M4 10.5l4 4 8-9\"/>", "eye": "<path d=\"M2.5 10S5.3 5 10 5s7.5 5 7.5 5-2.8 5-7.5 5-7.5-5-7.5-5z\"/><circle cx=\"10\" cy=\"10\" r=\"2\"/>", "warn": "<path d=\"M10 3l7.5 13.5h-15zM10 8.2v3.6M10 14.2v.1\"/>", "link": "<path d=\"M8.5 11.5l3-3M7.5 9L5 11.5a2.5 2.5 0 003.5 3.5L11 12.5M9 7.500l2.500-2.500A2.500 2.500 0 0115 8.500L12.500 11\"/>", "up": "<path d=\"M10 16V4.500M5 9.500l5-5 5 5\"/>"};
  const ico = (name, extra = '') => `<svg class="ico ${extra}" viewBox="0 0 20 20" aria-hidden="true">${ICON[name]}</svg>`;
  const pageName = (path) => {
    const slug = (path.match(/([^/]+)\.mdx$/) || [])[1];
    if (!slug) return '';
    return (docs[slug] && docs[slug].title) || slug.replace(/-/g, ' ').replace(/^./, c => c.toUpperCase());
  };
  const listNames = (names) => names.length < 2 ? names.join('') : `${names.slice(0, -1).join(', ')} and ${names[names.length - 1]}`;
  // Markdown as a reader sees it.
  const readable = (line) => line
    .replace(/`|\*\*/g, '')
    .replace(/\[([^\]]+)\]\([^)]*\)/g, '$1')
    .replace(/^#+\s+/, '')
    .replace(/^(\s*)[-*]\s+/, '$1• ');

  // Words that differ, with a little of the sentence around them.
  function wordDiff(before, after) {
    const a = readable(before).split(/(\s+)/), b = readable(after).split(/(\s+)/);
    if (a.length * b.length > 4e6) return `<del>${esc(readable(before))}</del> <ins>${esc(readable(after))}</ins>`;
    const w = b.length + 1, len = new Uint16Array((a.length + 1) * w);
    for (let i = a.length - 1; i >= 0; i--) for (let j = b.length - 1; j >= 0; j--)
      len[i * w + j] = a[i] === b[j] ? len[(i + 1) * w + j + 1] + 1 : Math.max(len[(i + 1) * w + j], len[i * w + j + 1]);
    const parts = [];
    const add = (kind, word) => {
      const last = parts[parts.length - 1];
      if (last && last.kind === kind) last.words.push(word); else parts.push({ kind, words: [word] });
    };
    let i = 0, j = 0;
    while (i < a.length || j < b.length) {
      if (i < a.length && j < b.length && a[i] === b[j]) { add('same', a[i]); i++; j++; }
      else if (i < a.length && (j >= b.length || len[(i + 1) * w + j] >= len[i * w + j + 1])) add('del', a[i++]);
      else add('ins', b[j++]);
    }
    if (!parts.some(p => p.kind !== 'same' && p.words.join('').trim())) return '<span class="ap-quiet">Formatting only.</span>';
    const keep = 28, skip = '<span class="ap-skip"> … </span>';
    return parts.map((p, n) => {
      if (p.kind !== 'same') {
        const text = p.words.join(''), bare = text.trim();
        return bare ? `${/^\s/.test(text) ? ' ' : ''}<${p.kind}>${esc(bare)}</${p.kind}>${/\s$/.test(text) ? ' ' : ''}` : ' ';
      }
      const first = n === 0, last = n === parts.length - 1;
      if (p.words.length <= keep * (first || last ? 1 : 2) + 6) return esc(p.words.join(''));
      const head = first ? '' : esc(p.words.slice(0, keep).join('')), tail = last ? '' : esc(p.words.slice(-keep).join(''));
      return head + skip + tail;
    }).join('');
  }

  function pageChanges(diff) {
    const pages = [], other = [];
    String(diff || '').split(/^diff --git /m).slice(1).forEach(part => {
      const lines = part.replace(/\n$/, '').split('\n');
      const path = (lines[0].match(/ b\/(.+)$/) || [])[1] || '';
      const at = lines.findIndex(l => l.startsWith('@@')), body0 = at < 0 ? [] : lines.slice(at);
      const plus = body0.filter(l => l[0] === '+').length, minus = body0.filter(l => l[0] === '-').length;
      if (!path.endsWith('.mdx')) { other.push({ path, plus, minus }); return; }
      const isNew = lines.some(l => l.startsWith('new file')), gone = lines.some(l => l.startsWith('deleted file'));
      const start = lines.findIndex(l => l.startsWith('@@'));
      let heading = '', shownHeading = null, del = [], ins = [], count = 0;
      const out = [];
      const flush = () => {
        if (!del.length && !ins.length) return;
        if (heading !== shownHeading && heading && !isNew) out.push(`<p class="ap-quiet">In “${esc(readable(heading))}”</p>`);
        shownHeading = heading;
        for (let k = 0; k < Math.max(del.length, ins.length); k++) {
          count++;
          const html = k < del.length && k < ins.length ? wordDiff(del[k], ins[k])
            : k < ins.length ? `<ins>${esc(readable(ins[k]))}</ins>` : `<del>${esc(readable(del[k]))}</del>`;
          out.push(`<p class="ap-change">${html}</p>`);
        }
        del = []; ins = [];
      };
      if (!isNew && !gone) (start < 0 ? [] : lines.slice(start)).forEach(l => {
        const text = l.slice(1);
        if (l[0] === '-') { if (ins.length) flush(); if (text.trim()) del.push(text); }
        else if (l[0] === '+') { if (text.trim()) ins.push(text); }
        else if (l[0] !== '\\') {
          flush();
          const found = l.startsWith('@@') ? (l.match(/@@.*@@ (#+ .+)/) || [])[1] : /^ #{1,4} /.test(l) ? text : '';
          if (found) heading = found;
        }
      });
      flush();
      let html = out.slice(0, 16).join('');
      if (out.length > 16) html += `<details><summary>Show the rest of this page's changes</summary>${out.slice(16).join('')}</details>`;
      if (isNew) {
        const body = lines.slice(start + 1).filter(l => l[0] === '+').map(l => l.slice(1)).join('\n');
        html = `<div class="prose">${renderMdx(body.replace(/^---\n[\s\S]*?\n---\n/, '')).html}</div>`;
        const title = (body.match(/^title:\s*"?(.+?)"?\s*$/m) || [])[1];
        pages.push({ name: title || pageName(path), plus, minus, what: 'New page', html });
      } else pages.push({ name: pageName(path), plus, minus, small: !gone && count < 4, what: gone ? 'This page would be removed' : count === 1 ? '1 change' : `${count} changes`, html });
    });
    return { pages, other };
  }

  function prSections(body) {
    const out = { intro: '' };
    String(body || '').split(/^### /m).forEach((part, i) => {
      if (!i) { out.intro = part; return; }
      const nl = part.indexOf('\n');
      out[part.slice(0, nl).trim()] = part.slice(nl + 1);
    });
    return out;
  }
  const bullets = (text) => (String(text || '').match(/^- .+$/gm) || []).map(l => l.slice(2));

  const suggestionTitle = (p) => (p.plain && p.plain.headline) || p.title;
  const counts = (f) => `<span class="ap-num"><i>+${f.plus}</i><u>−${f.minus}</u></span>`;
  const liveRun = () => apData && apData.runs.find(r => r.status !== 'completed');

  function progress(run) {
    const steps = run.stages || [], at = Math.max(0, steps.findIndex(st => st.state === 'active'));
    return `<div class="ap-bar" aria-hidden="true">${steps.map(st => `<i class="${esc(st.state)}"></i>`).join('')}</div>
      <p>${steps.length ? esc(steps[at].label) : 'Starting'}<span class="ap-faint">, step ${at + 1} of ${steps.length || 5}. Usually about 3 minutes. <a href="${webUrl(run.url)}" target="_blank" rel="noreferrer">Watch on GitHub</a></span></p>`;
  }

  function renderSuggestions() {
    const box = document.getElementById('side-list');
    if (!apData) { box.innerHTML = ''; return; }
    const names = { OPEN: 'Open', MERGED: 'Accepted', CLOSED: 'Dismissed', ALL: 'All' };
    const list = apData.pulls.filter(p => apFilter === 'ALL' || p.state === apFilter);
    let day = '';
    box.innerHTML = `<div class="side-head"><span id="sug-label">Suggestions</span><select id="ap-filter" aria-label="Show suggestions">${Object.entries(names).map(([k, v]) => `<option value="${k}" ${k === apFilter ? 'selected' : ''}>${v}</option>`).join('')}</select></div>`
      + (list.map(p => {
        const d = new Date(p.createdAt), today = new Date(), gap = Math.round((new Date(today.toDateString()) - new Date(d.toDateString())) / 864e5);
        const label = gap === 0 ? 'Today' : gap === 1 ? 'Yesterday' : d.toLocaleDateString([], { month: 'short', day: 'numeric' });
        const head = label === day ? '' : `<div class="side-day">${esc(label)}</div>`; day = label;
        return `${head}<button class="side-item ${apSel === p.number ? 'active' : ''}" data-sug="${esc(p.number)}" type="button" ${apSel === p.number ? 'aria-current="page"' : ''}><strong>${esc(suggestionTitle(p))}</strong><span>#${esc(p.number)}${p.state === 'OPEN' ? '' : `, ${p.state === 'MERGED' ? 'accepted' : 'dismissed'}`}</span></button>`;
      }).join('') || `<p class="side-none">${apFilter === 'OPEN' ? 'Nothing is waiting for you.' : 'None yet.'}</p>`);
    document.getElementById('ap-filter').addEventListener('change', (e) => { apFilter = e.target.value; renderSuggestions(); document.getElementById('ap-filter').focus(); });
    box.querySelectorAll('[data-sug]').forEach(b => b.addEventListener('click', () => { apSel = Number(b.dataset.sug); apNote = ''; closeMenu(); renderAutopilot(true); window.scrollTo(0, 0); }));
  }

  function suggestionView(pr, keep) {
    const open = pr.state === 'OPEN', live = open ? liveRun() : null, s = prSections(pr.body);
    const change = pageChanges(pr.diff);
    const proof = bullets(s.Evidence).map(l => l.match(/^[^:]+: (.*?)\s*\(`([^`]+):(\d+)`\)$/)).filter(Boolean);
    const checked = bullets(s.Checked).map(l => l.match(/^`([^`]+)`(?:: (.*))?$/)).filter(Boolean);
    const person = bullets(s['Needs a person']);
    const listed = bullets(s['Changed files']).map(l => l.replace(/`/g, ''));
    const row = (name, icon, label, count, inside, startOpen) => `<details ${keep(name, startOpen)}><summary>${ico(icon)}<b>${label}</b>${count}${ico('chev', 'chev')}</summary><div class="ap-in">${inside}</div></details>`;
    const exact = (p) => p.what === 'New page' ? p.html : `${p.html}<p class="ap-faint" style="margin:12px 0 0;">Green is new. Red is removed.</p>`;
    const files = change.pages.map((p, i) => row(`page${i}`, 'file', p.what === 'New page' ? `New page: ${esc(p.name)}` : 'Exact wording' + (change.pages.length > 1 ? `: ${esc(p.name)}` : ''), `<span class="ap-num">${p.what === 'New page' ? '' : esc(p.what)}</span>`, exact(p), p.small && change.pages.length < 3)).join('')
      + (!pr.diff && listed.length ? row('files', 'file', `${listed.length} files changed`, '', `<ul>${listed.map(f => `<li>${esc(pageName(f) || f)}</li>`).join('')}</ul>`) : '');
    const how = (proof.length ? `<h3>Found in your code</h3><ul>${proof.map(([, claim, file, line]) => `<li>${esc(claim.replace(/\s+\./g, '.'))} <a href="https://github.com/${esc(apData.repo)}/blob/${esc(pr.headRefOid)}/${esc(file)}#L${line}" target="_blank" rel="noreferrer">See the code</a></li>`).join('')}</ul>` : '')
      + (checked.length ? `<h3>Also looked at</h3><ul>${checked.map(([, area, why]) => `<li>${esc(why || '')}<br><span class="ap-faint">${esc(area)}</span></li>`).join('')}</ul>` : '')
      + (change.other.length ? `<h3>Also updated</h3><p class="ap-quiet" style="margin:0;">The links between docs pages and the code they describe. <span class="ap-faint">${esc(change.other.map(f => f.path).join(', '))}</span></p>` : '');
    const person1 = person.length ? row('person', 'warn', 'Needs a closer look', `<span class="ap-num">${person.length}</span>`, `<ul>${person.map(l => `<li>${inlineMd(l)}</li>`).join('')}</ul>`, true) : '';
    const say = (html, when, anchor = '') => `<div class="ap-msg"${anchor}><div class="ap-face">${ico('spark')}</div><div><div class="ap-who"><b>Autopilot</b>${when ? `<span>${when}</span>` : ''}</div>${html}</div></div>`;
    const where = listNames(change.pages.map(p => p.name)) || listNames([...new Set(listed.map(pageName).filter(Boolean))]);
    const intro = `${where ? `<p class="ap-where">${open ? 'Suggested edit to' : 'Edit to'} <b>${esc(where)}</b></p>` : ''}` + (pr.plain ? `<h1>${esc(pr.plain.headline)}</h1><p class="ap-now">${esc(pr.plain.now)}</p><p class="ap-aside"><b>Before:</b> ${esc(pr.plain.before)}</p><p class="ap-aside"><b>Why:</b> ${esc(pr.plain.why)}</p>`
      : `<h1>${esc(pr.title)}</h1>${open ? '<p class="ap-quiet">Writing a short summary…</p>' : ''}`);
    const clash = pr.mergeable === 'CONFLICTING';
    const decide = !open ? '' : `<div class="ap-decide">
        <button class="ap-b ink" id="ap-merge" type="button" ${apBusy || live || clash ? 'disabled' : ''}>Accept and publish</button>
        <button class="ap-b" id="ap-close" type="button" ${apBusy ? 'disabled' : ''}>Dismiss</button>
        ${live ? '<span class="ap-faint">You can accept this when the current check finishes.</span>' : ''}</div>`;
    const actions = `${open ? '' : `<span class="ap-state ${pr.state === 'MERGED' ? 'ok' : ''}">${pr.state === 'MERGED' ? 'Accepted' : 'Dismissed'}</span>`}<a class="ap-b" href="${webUrl(pr.url)}" target="_blank" rel="noreferrer">View on GitHub</a>`;
    return `<div class="ap-open">
      <div class="ap-head"><div><strong>${where ? `Edit to ${esc(where)}` : 'Docs update'}</strong><span>Suggestion #${esc(pr.number)} for ${esc(apData.repo)}</span></div><div class="ap-do">${actions}</div></div>
      <div class="ap-thread">
        <div role="status">${apNote || apError ? `<p class="ap-toast">${esc(apNote || apError)}</p>` : ''}</div>
        ${say(`${intro}<div class="ap-box ap-exact">${files}${person1}</div>${decide}${how ? `<div class="ap-box">${row('how', 'check', 'How it checked this', '', how)}</div>` : ''}`, ago(pr.createdAt))}
        ${pr.comments.map(c => c.agent ? say(`<div class="ap-says">${esc(readable(c.body))}</div>`, ago(c.at))
          : `<div class="ap-you"><div>${esc(readable(c.body))}</div><span class="ap-faint">${esc(c.author)}, ${ago(c.at)}${c.team ? '' : '. Not on your team, so Autopilot ignores this'}</span></div>`).join('')}
        ${live ? say(progress(live), live.kind === 'revise' ? 'working on your comment' : 'checking new code') : ''}
        ${open && clash ? say(`<p>This clashes with newer changes on main. <a href="${webUrl(pr.url)}" target="_blank" rel="noreferrer">Resolve it on GitHub</a>, then you can accept it.</p>`) : ''}
      </div>
      ${open ? `<div class="ap-foot"><form id="ap-form"><div class="ap-composer">
        <textarea id="ap-reply" rows="1" aria-label="Ask for a change" placeholder="Ask for a change"></textarea>
        <button class="ap-send" type="submit" aria-label="Send" ${apBusy ? 'disabled' : ''}>${ico('up')}</button></div></form></div>` : ''}
    </div>`;
  }

  function homeView(keep) {
    const live = liveRun(), queued = !live && Date.now() - apQueued < 45000, waiting = apData.pulls.filter(p => p.state === 'OPEN'), on = apData.enabled !== false;
    const done = apData.runs.filter(r => r.status === 'completed' && (r.conclusion !== 'success' || (r.result || {}).decision));
    const line = (r) => {
      const res = r.result || {}, names = [...new Set((res.changed_files || []).map(pageName).filter(Boolean))], failed = r.conclusion !== 'success';
      const [title, badge, tone] = failed ? ['Could not finish', 'Will retry', 'bad']
        : res.decision === 'no_change' ? [(res.audit_pages || []).length ? 'Fact-checked some pages' : 'Checked new code', 'No change needed', '']
        : res.decision === 'revised' ? ['Made the change you asked for', 'Revised', 'ok']
        : res.decision === 'capped' ? ['Stopped after too many revisions', 'Needs you', 'bad']
        : [`Suggested a change to ${listNames(names) || 'the docs'}`, 'Suggested', 'ok'];
      const why = r.event === 'push' ? `New code: ${r.displayTitle}` : r.event === 'schedule' ? 'Daily check' : r.event === 'workflow_dispatch' ? 'You started this check' : '';
      return `<details ${keep(`run${r.databaseId}`)}><summary><b>${esc(title)}</b><span class="ap-badge ${tone}">${esc(badge)}</span><span class="ap-num">${ago(r.createdAt)}</span>${ico('chev', 'chev')}</summary>
        <div class="ap-in" style="padding-left:16px;">${why ? `<p class="ap-quiet">${esc(why)}</p>` : ''}${res.summary ? `<p>${esc(res.summary)}</p>` : ''}
        ${(res.checked || []).length ? `<ul>${res.checked.map(c => `<li>${esc(c.reason)}<br><span class="ap-faint">${esc(c.area)}</span></li>`).join('')}</ul>` : ''}
        <p style="margin:12px 0 0;"><a href="${webUrl(r.url)}" target="_blank" rel="noreferrer">See the log on GitHub</a></p></div></details>`;
    };
    return `<div class="ap-home">
      <div class="ap-title"><div><h1>Autopilot</h1><p class="ap-quiet" style="margin:0;">Keeps your docs in step with your code.</p></div>
        <button class="ap-b" id="ap-run" type="button" ${apBusy || live || queued || !on ? 'disabled' : ''}>${live ? 'Checking…' : queued ? 'Starting…' : 'Check now'}</button></div>
      <div role="status">${apNote || apError ? `<p class="ap-toast">${esc(apNote || apError)}</p>` : ''}</div>
      <div class="ap-box">
        <div class="ap-row"><div class="ap-face" style="flex:none;">${ico('spark')}</div><div><b id="ap-on">Autopilot is ${on ? 'on' : 'paused'}</b><p class="ap-quiet">${on ? 'Checks every push and once a day. You approve every change.' : 'New code isn’t checked. It catches up when you turn this on.'}</p></div>
          <button class="ap-switch" id="ap-switch" type="button" role="switch" aria-checked="${on}" aria-labelledby="ap-on" ${apBusy || apData.enabled == null ? 'disabled' : ''}></button></div>
        ${live ? `<div style="padding:16px 18px 6px;">${progress(live)}</div>` : ''}
      </div>
      <h2>Waiting for you</h2>
      <div class="ap-box">${waiting.map(p => `<div class="ap-row"><div><b>${esc(suggestionTitle(p))}</b><p class="ap-quiet">${esc((p.plain && p.plain.now) || p.title)}</p></div><button class="ap-b ink" data-open-sug="${esc(p.number)}" type="button">Review</button></div>`).join('') || '<div class="ap-row"><p class="ap-quiet">Nothing. Your docs are up to date.</p></div>'}</div>
      <h2>Activity</h2>
      <div class="ap-box">${done.map(line).join('') || '<div class="ap-row"><p class="ap-quiet">No checks yet. Push to main to start the first one.</p></div>'}</div>
      <h2>Writing rules</h2>
      <div class="ap-box">${apData.preferences.length ? `<ul class="ap-rules">${apData.preferences.map(p => `<li>${esc(p)}</li>`).join('')}</ul>` : '<div class="ap-row"><p class="ap-quiet">None yet. Say “always” or “never” when you ask for a change, and Autopilot remembers it.</p></div>'}</div>
    </div>`;
  }

  function renderAutopilot(force = false) {
    const el = document.getElementById('view-autopilot');
    const key = JSON.stringify([apData, apError, apNote, apSel]);
    if (!force && key === apSeen) return;
    apSeen = key;
    if (!apData) {
      renderSuggestions();
      el.innerHTML = `<div class="ap-home"><h1>${apError ? 'Autopilot can’t be shown' : 'Autopilot'}</h1><p class="ap-quiet">${esc(apError || 'Reading from GitHub…')}</p></div>`;
      return;
    }
    if (apSel === undefined) apSel = (apData.pulls.find(p => p.state === 'OPEN') || { number: null }).number;
    const pr = apData.pulls.find(p => p.number === apSel);
    renderSuggestions();
    const was = document.getElementById('ap-reply'), caret = was && document.activeElement === was ? [was.selectionStart, was.selectionEnd] : null;
    const shown = new Map([...el.querySelectorAll('details[data-keep]')].map(d => [d.dataset.keep, d.open]));
    const keep = (name, start = false) => { const id = `${apSel}:${name}`; return `data-keep="${esc(id)}" ${(shown.has(id) ? shown.get(id) : start) ? 'open' : ''}`; };
    el.innerHTML = pr ? suggestionView(pr, keep) : homeView(keep);
    const on = (id, type, fn) => { const b = document.getElementById(id); if (b) b.addEventListener(type, fn); };
    on('ap-run', 'click', () => apAct('run', {}));
    on('ap-switch', 'click', () => apAct(apData.enabled ? 'pause' : 'resume', {}, apData.enabled ? 'Pause Autopilot? New code won’t be checked until you turn it back on.' : ''));
    el.querySelectorAll('[data-open-sug]').forEach(b => b.addEventListener('click', () => { apSel = Number(b.dataset.openSug); apNote = ''; renderAutopilot(true); window.scrollTo(0, 0); }));
    if (!pr) return;
    on('ap-close', 'click', () => apAct('close', { number: pr.number }, 'Dismiss this suggestion without using it?'));
    on('ap-merge', 'click', () => apAct('merge', { number: pr.number, sha: pr.headRefOid }, 'Accept this and publish it to your docs site?'));
    const box = document.getElementById('ap-reply');
    if (!box) return;
    const send = () => { if (apDraft.trim() && !apBusy) apAct('comment', { number: pr.number, text: apDraft }); };
    box.value = apDraft;
    if (caret) { box.focus(); box.setSelectionRange(...caret); }
    box.addEventListener('input', () => { apDraft = box.value; });
    box.addEventListener('keydown', (e) => { if (e.key === 'Enter' && !e.shiftKey && !e.isComposing) { e.preventDefault(); send(); } });
    on('ap-form', 'submit', (e) => { e.preventDefault(); send(); });
  }

  function authHeaders() {
    const headers = { 'Content-Type': 'application/json' };
    const token = sessionStorage.getItem('docsync-token');
    if (token) headers.Authorization = `Bearer ${token}`;
    return headers;
  }

  async function post(url, body = {}) {
    const send = () => {
      return fetch(url, { method: 'POST', headers: authHeaders(), body: JSON.stringify(body) });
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
  if (isHttp) switchView('autopilot');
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
