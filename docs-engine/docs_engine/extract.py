"""Deterministic source extractors emitting normalized facts.json IR."""
from __future__ import annotations

from datetime import datetime, timezone
import hashlib
import json
from pathlib import Path
import re
import subprocess
from typing import Any

from .config import DocsConfig, parse_frontmatter


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()[:16]


def sha256_path(path: Path) -> str:
    if path.is_file():
        return sha256_bytes(path.read_bytes())
    if path.is_dir():
        h = hashlib.sha256()
        for child in sorted(p for p in path.rglob("*") if p.is_file()):
            rel = child.relative_to(path).as_posix()
            h.update(rel.encode("utf-8"))
            h.update(b"\0")
            h.update(child.read_bytes())
            h.update(b"\0")
        return h.hexdigest()[:16]
    return "missing"


def git_head(root: Path) -> str:
    try:
        proc = subprocess.run(
            ["git", "rev-parse", "--short", "HEAD"],
            cwd=root,
            capture_output=True,
            text=True,
            timeout=5,
        )
        if proc.returncode == 0:
            return proc.stdout.strip()
    except OSError:
        pass
    return "unknown"


def _zig_multiline(root: Path, path: Path, declaration: str) -> list[str]:
    lines = path.read_text(encoding="utf-8").splitlines()
    start = next(i for i, line in enumerate(lines) if line.strip() == declaration)
    out: list[str] = []
    for line in lines[start + 1 :]:
        stripped = line.strip()
        if stripped == ";":
            return out
        if '@import("tools/modeling.zig").usage' in line:
            out.extend(
                _zig_multiline(
                    root, root / "src/tools/modeling.zig", "pub const usage ="
                )
            )
            continue
        marker = line.lstrip()
        if marker.startswith("\\\\"):
            out.append(marker[2:])
        elif out:
            raise ValueError(f"unrecognized concatenation in {path}: {line}")
    raise ValueError(f"unclosed multiline string in {path}")


def extract_cli(root: Path, cfg: dict[str, Any]) -> dict[str, Any]:
    main_path = root / cfg["main_path"]
    if not main_path.exists():
        return {"usage": "", "commands": [], "options": []}
    lines = _zig_multiline(root, main_path, "const usage =")
    paragraphs: list[list[str]] = []
    current: list[str] = []
    for line in lines + [""]:
        if line:
            current.append(line)
        elif current:
            paragraphs.append(current)
            current = []

    usage_line = ""
    commands: list[dict[str, str]] = []
    options: list[dict[str, str]] = []
    for paragraph in paragraphs:
        first = paragraph[0].strip()
        if first.startswith("usage:"):
            usage_line = first
            for row in paragraph[1:]:
                s = row.strip()
                if s:
                    parts = re.split(r"\s{2,}", s, maxsplit=1)
                    commands.append(
                        {
                            "syntax": parts[0],
                            "description": parts[1] if len(parts) > 1 else "",
                        }
                    )
        elif first.startswith("-"):
            item_flag = ""
            item_desc = ""
            for row in paragraph:
                s = row.strip()
                if s.startswith("-"):
                    if item_flag:
                        options.append({"flag": item_flag, "description": item_desc.strip()})
                    match = re.match(
                        r"^((?:-[A-Za-z], )?--?[A-Za-z-]+(?: (?:[A-Z][A-Z0-9_-]*|[a-z]+\|[a-z]+))?)\s+(.*)$",
                        s,
                    )
                    if match:
                        item_flag = match.group(1)
                        item_desc = match.group(2)
                    else:
                        item_flag = s.split()[0]
                        item_desc = s[len(item_flag) :].strip()
                else:
                    item_desc += " " + s
            if item_flag:
                options.append({"flag": item_flag, "description": item_desc.strip()})
    return {
        "usage": usage_line,
        "commands": commands,
        "options": options,
    }


def _zig_string(text: str) -> str:
    return json.loads('"' + text + '"')


def extract_slash_commands(
    root: Path, cfg: dict[str, Any], content_dir: Path
) -> list[dict[str, str]]:
    interactive = root / cfg["interactive_path"]
    if not interactive.exists():
        return []
    text = interactive.read_text(encoding="utf-8")
    start = text.index("const commands = [_]struct")
    end = text.index("\n};", start)
    table = text[start:end]
    pattern = re.compile(
        r'\.\{ \.action = \.(@?"[a-z]+"|[a-z]+), \.description = "((?:\\.|[^"\\])*)"(?: \+\+ Typing\.range)? \}'
    )
    typing_path = root / cfg.get("typing_path", "src/ui/typing.zig")
    speed_range = ""
    if typing_path.exists():
        m = re.search(
            r'pub const range = "([^"]+)"', typing_path.read_text(encoding="utf-8")
        )
        if m:
            speed_range = m.group(1)

    pages = {p.stem: p.read_text(encoding="utf-8") for p in content_dir.glob("*.mdx")}
    catalog_slug = cfg.get("catalog_page", "slash-commands")
    commands: list[dict[str, str]] = []
    for match in pattern.finditer(table):
        name = match.group(1).removeprefix('@"').removesuffix('"')
        desc = _zig_string(match.group(2))
        if "Reply speed: " in desc and speed_range:
            desc += speed_range
        href = ""
        if re.search(rf'<a id="{re.escape(name)}"', pages.get(catalog_slug, "")):
            href = f"/{catalog_slug}/#{name}"
        else:
            for slug, body in sorted(pages.items()):
                if re.search(rf"`/{re.escape(name)}(?:\s|[^a-z0-9_-])", body):
                    has_anchor = bool(
                        re.search(rf'<a id="{re.escape(name)}"', body)
                    )
                    href = f"/{slug}/#{name}" if has_anchor else f"/{slug}/"
                    break
        commands.append({"name": name, "description": desc, "href": href})
    return commands


def extract_settings_keys(
    root: Path, cfg: dict[str, Any], content_dir: Path
) -> list[dict[str, str]]:
    path = root / cfg["path"]
    if not path.exists():
        return []
    text = path.read_text(encoding="utf-8")
    try:
        start = text.index("pub const Key = enum {")
    except ValueError:
        return []
    body = text[start:]
    # Read lines until the first blank-separated method declaration or closing brace.
    lines = body.splitlines()[1:]
    keys: list[dict[str, str]] = []
    doc_buf: list[str] = []
    for line in lines:
        stripped = line.strip()
        if stripped.startswith("pub fn ") or stripped.startswith("fn ") or stripped == "};":
            break
        if stripped.startswith("///"):
            doc_buf.append(stripped[3:].strip())
            continue
        m = re.match(r"^([a-z][a-z0-9_]*),$", stripped)
        if m:
            raw_name = m.group(1)
            keys.append(
                {
                    "id": raw_name,
                    "name": raw_name.replace("_", "-"),
                    "description": " ".join(doc_buf),
                    "file": cfg["path"],
                }
            )
            doc_buf = []
        elif not stripped:
            continue
    # Check whether each key is mentioned in settings.mdx or any doc page.
    target_slug = cfg.get("target_page", "settings")
    target_text = (
        (content_dir / f"{target_slug}.mdx").read_text(encoding="utf-8")
        if (content_dir / f"{target_slug}.mdx").exists()
        else ""
    )
    all_text = "\n".join(p.read_text(encoding="utf-8") for p in content_dir.glob("*.mdx"))
    for entry in keys:
        cli_name = entry["name"]
        raw_name = entry["id"]
        if cli_name in target_text or raw_name in target_text:
            entry["doc_ref"] = f"/{target_slug}/"
        elif cli_name in all_text or raw_name in all_text:
            entry["doc_ref"] = "other"
        else:
            entry["doc_ref"] = ""
    return keys


def extract_env_vars(
    root: Path, cfg: dict[str, Any], content_dir: Path
) -> list[dict[str, Any]]:
    scan_root = root / cfg.get("root", "src")
    prefix = cfg.get("prefix", "SAIREN_")
    if not scan_root.exists():
        return []
    pat = re.compile(rf"\b({re.escape(prefix)}[A-Z0-9_]+)\b")
    found: dict[str, set[str]] = {}
    for file_path in sorted(scan_root.rglob("*.zig")):
        rel = file_path.relative_to(root).as_posix()
        text = file_path.read_text(encoding="utf-8", errors="ignore")
        for match in pat.finditer(text):
            name = match.group(1)
            found.setdefault(name, set()).add(rel)

    doc_texts = {
        p.stem: p.read_text(encoding="utf-8") for p in sorted(content_dir.glob("*.mdx"))
    }
    env_list: list[dict[str, Any]] = []
    # Variables the program sets for its own child processes aren't user settings.
    for name in sorted(set(found) - set(cfg.get("internal", []))):
        doc_pages = [slug for slug, body in doc_texts.items() if name in body]
        env_list.append(
            {
                "name": name,
                "files": sorted(found[name]),
                "doc_pages": doc_pages,
                "documented": bool(doc_pages),
            }
        )
    return env_list


def extract_pages_index(cfg: DocsConfig) -> list[dict[str, Any]]:
    entries: list[dict[str, Any]] = []
    for slug in cfg.nav_page_order():
        page_meta = cfg.pages[slug]
        path = cfg.page_path(slug)
        exists = path.exists()
        raw = path.read_text(encoding="utf-8") if exists else ""
        fm, body = parse_frontmatter(raw) if exists else ({}, "")
        headings = [
            {"level": len(m.group(1)), "text": m.group(2).strip()}
            for m in re.finditer(r"^(#{2,4})\s+(.+?)\s*$", body, re.MULTILINE)
        ]
        entries.append(
            {
                "slug": slug,
                "group": cfg.group_for_page(slug),
                "mode": page_meta["mode"],
                "title": fm.get("title", slug),
                "description": fm.get("description", ""),
                "path": path.relative_to(cfg.root).as_posix(),
                "exists": exists,
                "sha": sha256_bytes(raw.encode("utf-8")) if exists else "missing",
                "words": len(body.split()),
                "lines": len(raw.splitlines()),
                "headings": headings,
                "sources": list(page_meta.get("sources", [])),
                "generator": page_meta.get("generator", ""),
            }
        )
    return entries


def extract_facts(cfg: DocsConfig) -> dict[str, Any]:
    """Run all deterministic extractors and return normalized facts IR."""
    ext = cfg.extractors
    cli = (
        extract_cli(cfg.root, ext["cli_usage"])
        if "cli_usage" in ext
        else {"usage": "", "commands": [], "options": []}
    )
    commands = (
        extract_slash_commands(cfg.root, ext["slash_commands"], cfg.content_dir)
        if "slash_commands" in ext
        else []
    )
    settings_keys = (
        extract_settings_keys(cfg.root, ext["settings_keys"], cfg.content_dir)
        if "settings_keys" in ext
        else []
    )
    env_vars = (
        extract_env_vars(cfg.root, ext["env_vars"], cfg.content_dir)
        if "env_vars" in ext
        else []
    )
    pages = extract_pages_index(cfg)

    all_sources: set[str] = set()
    for p in pages:
        all_sources.update(p["sources"])
    source_hashes = {src: sha256_path(cfg.root / src) for src in sorted(all_sources)}

    known_flags: set[str] = set()
    for opt in cli.get("options", []):
        for tok in re.findall(r"--[a-z][a-z0-9-]*", opt["flag"]):
            known_flags.add(tok)
    known_commands = {f"/{c['name']}" for c in commands}

    return {
        "schema_version": 1,
        "generated_at": datetime.now(timezone.utc).isoformat(timespec="seconds"),
        "git_head": git_head(cfg.root),
        "project": cfg.name,
        "cli": cli,
        "slash_commands": commands,
        "settings_keys": settings_keys,
        "env_vars": env_vars,
        "pages": pages,
        "source_hashes": source_hashes,
        "known_tokens": {
            "flags": sorted(known_flags),
            "slash_commands": sorted(known_commands),
            "env_vars": [e["name"] for e in env_vars],
            "settings_keys": [k["name"] for k in settings_keys],
        },
        "summary": {
            "pages": len(pages),
            "modes": {
                "generated": sum(1 for p in pages if p["mode"] == "generated"),
                "assisted": sum(1 for p in pages if p["mode"] == "assisted"),
                "editorial": sum(1 for p in pages if p["mode"] == "editorial"),
            },
            "cli_commands": len(cli.get("commands", [])),
            "cli_options": len(cli.get("options", [])),
            "slash_commands": len(commands),
            "slash_commands_documented": sum(1 for c in commands if c["href"]),
            "settings_keys": len(settings_keys),
            "settings_keys_documented": sum(1 for k in settings_keys if k["doc_ref"]),
            "env_vars": len(env_vars),
            "env_vars_documented": sum(1 for e in env_vars if e["documented"]),
        },
    }


def write_facts(cfg: DocsConfig, facts: dict[str, Any]) -> Path:
    cfg.state_dir.mkdir(parents=True, exist_ok=True)
    out = cfg.state_dir / "facts.json"
    out.write_text(json.dumps(facts, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    return out
