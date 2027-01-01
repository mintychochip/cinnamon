"""Everything the agent leaves behind is checked here, outside its sandbox.

Its checkout is untrusted. Only named docs files are taken from it, and they are
read for anything that could run code before any tool opens them.
"""
from __future__ import annotations

import difflib
import json
from pathlib import Path
import re
import subprocess
import tempfile
from typing import Any

from . import decisions, readable
from .config import DocsConfig, load_config, parse_frontmatter
from .context import (
    ALLOWED_DOC_FILES,
    ALLOWED_DOC_PREFIXES,
    AutopilotError,
    is_allowed_doc_path,
    sanitize_public_text,
)
from .decisions import Decider
from .extract import extract_facts, sha256_bytes
from .verify import verify_all

# Build output and dependencies inside docs that no run reads or proposes.
SKIP_DIRS = frozenset({"node_modules", ".next", ".source", "out", ".git", "__pycache__"})


def render_diff(before: dict[str, bytes], changes: dict[str, bytes]) -> str:
    chunks: list[str] = []
    for path, data in changes.items():
        old = before.get(path)
        try:
            old_lines = (old or b"").decode("utf-8").splitlines(keepends=True)
            new_lines = data.decode("utf-8").splitlines(keepends=True)
        except UnicodeDecodeError:
            chunks.append(f"Binary file {path} changed\n")
            continue
        source = "/dev/null" if old is None else f"a/{path}"
        for line in difflib.unified_diff(old_lines, new_lines, fromfile=source, tofile=f"b/{path}"):
            chunks.append(line if line.endswith("\n") else line + "\n\\ No newline at end of file\n")
    return "".join(chunks)


def run_generator(cfg: DocsConfig, work_root: Path) -> list[str]:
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


UNCLEAR_TITLE = 0.3
SURE_GROUP = 0.6


def _snapshot_tree(root: Path, include_all: bool = False) -> dict[str, bytes]:
    """Read file contents for diffing.

    When include_all is False, only docs-allowlisted files are read.
    When include_all is True, every non-skipped file in the repo is tracked (to catch disallowed writes).
    """
    out: dict[str, bytes] = {}
    if not include_all:
        for prefix in ALLOWED_DOC_PREFIXES:
            base = root / prefix.rstrip("/")
            if not base.exists():
                continue
            for directory, dirs, files in base.walk():
                dirs[:] = [d for d in dirs if d not in SKIP_DIRS]
                for name in files:
                    p = directory / name
                    if p.is_file() and not p.is_symlink():
                        out[p.relative_to(root).as_posix()] = p.read_bytes()
        for rel in ALLOWED_DOC_FILES:
            p = root / rel
            if p.is_file() and not p.is_symlink():
                out[rel] = p.read_bytes()
        return out

    for directory, dirs, files in root.walk():
        dirs[:] = [d for d in dirs if d not in SKIP_DIRS]
        for name in files:
            p = directory / name
            if p.is_file() and not p.is_symlink():
                out[p.relative_to(root).as_posix()] = p.read_bytes()
    return out


def _snapshot_hashes(root: Path) -> dict[str, str]:
    """Lightweight sha256 map of every non-skipped file to detect writes outside docs."""
    out: dict[str, str] = {}
    for directory, dirs, files in root.walk():
        dirs[:] = [d for d in dirs if d not in SKIP_DIRS]
        for name in files:
            p = directory / name
            if p.is_file() and not p.is_symlink():
                out[p.relative_to(root).as_posix()] = sha256_bytes(p.read_bytes())
    return out


def _prepare_workspace(root: Path, dest: Path) -> None:
    """Create an isolated checkout of `root` at HEAD with docs/node_modules symlinked read-only."""
    proc = subprocess.run(
        ["git", "clone", "--quiet", "--local", "--no-hardlinks", str(root), str(dest)],
        capture_output=True,
        text=True,
        timeout=60,
    )
    if proc.returncode != 0:
        raise AutopilotError(f"failed to create isolated workspace: {proc.stderr.strip()[:200]}")
    # Reuse installed node_modules if present so the agent can run mdx/docs checks offline.
    # Under `srn --sandbox`, the target outside the workspace stays kernel read-only.
    src_nm = root / "docs" / "node_modules"
    dst_nm = dest / "docs" / "node_modules"
    if src_nm.is_dir() and not dst_nm.exists():
        dst_nm.symlink_to(src_nm.resolve())


def collect_changes(
    before_hashes: dict[str, str],
    before_docs: dict[str, bytes],
    agent_root: Path,
) -> tuple[dict[str, bytes | None], list[str]]:
    """Separate allowed docs edits from any disallowed files touched by the agent.

    Returns (allowed_changes, blocked_paths).
    A value of None in allowed_changes represents a deleted file.
    """
    after_hashes = _snapshot_hashes(agent_root)
    blocked: list[str] = []
    changed_paths = sorted(
        {p for p in set(before_hashes) | set(after_hashes) if before_hashes.get(p) != after_hashes.get(p)}
    )
    for rel in changed_paths:
        if not is_allowed_doc_path(rel):
            blocked.append(rel)

    # Also catch any symlink planted inside allowed docs paths.
    for prefix in ALLOWED_DOC_PREFIXES:
        base = agent_root / prefix.rstrip("/")
        if not base.exists():
            continue
        for directory, dirs, files in base.walk():
            dirs[:] = [d for d in dirs if d not in SKIP_DIRS]
            for name in files:
                p = directory / name
                if p.is_symlink():
                    rel = p.relative_to(agent_root).as_posix()
                    if rel not in blocked:
                        blocked.append(rel)

    after_docs = _snapshot_tree(agent_root, include_all=False)
    allowed: dict[str, bytes | None] = {}
    for rel in sorted(set(before_docs) | set(after_docs)):
        if is_allowed_doc_path(rel) and before_docs.get(rel) != after_docs.get(rel):
            allowed[rel] = after_docs.get(rel)
    return allowed, sorted(blocked)


def render_allowed_diff(before_docs: dict[str, bytes], changes: dict[str, bytes | None]) -> str:
    """Render unified diff including added, modified, and deleted docs files."""
    chunks: list[str] = []
    for rel, data in sorted(changes.items()):
        if data is not None:
            chunks.append(render_diff(before_docs, {rel: data}))
        else:
            old = before_docs.get(rel)
            if old is None:
                continue
            try:
                old_lines = old.decode("utf-8").splitlines(keepends=True)
            except UnicodeDecodeError:
                chunks.append(f"Binary file {rel} deleted\n")
                continue
            import difflib

            for line in difflib.unified_diff(old_lines, [], fromfile=f"a/{rel}", tofile="/dev/null"):
                chunks.append(line if line.endswith("\n") else line + "\n\\ No newline at end of file\n")
    return "".join(chunks)


def _apply_changes_to_dir(target_root: Path, changes: dict[str, bytes | None]) -> None:
    resolved_root = target_root.resolve()
    for rel, data in changes.items():
        if not is_allowed_doc_path(rel):
            raise AutopilotError(f"refusing to apply disallowed path: {rel}")
        dst = (target_root / rel).resolve()
        if not dst.is_relative_to(resolved_root):
            raise AutopilotError(f"path escapes workspace: {rel}")
        if data is None:
            dst.unlink(missing_ok=True)
        else:
            dst.parent.mkdir(parents=True, exist_ok=True)
            dst.write_bytes(data)


def _token_warnings(
    cfg_root: Path,
    before_docs: dict[str, bytes],
    changes: dict[str, bytes | None],
    facts: dict[str, Any],
) -> tuple[list[str], list[str]]:
    """Check newly introduced /commands, SAIREN_* env vars, and --flags.

    Unknown slash commands and SAIREN_* vars absent from facts/source are hard errors.
    Unknown --flags absent from both facts.json and src/ are returned as warnings so
    valid subcommand flags aren't falsely rejected while hallucinated flags stand out.
    """
    src_corpus_parts: list[str] = []
    for sub in ("src", "README.md"):
        p = cfg_root / sub
        if p.is_file():
            src_corpus_parts.append(p.read_text(encoding="utf-8", errors="ignore"))
        elif p.is_dir():
            for child in p.rglob("*"):
                if child.is_file() and child.suffix in {".zig", ".bash", ".js", ".ts", ".py", ".md"}:
                    src_corpus_parts.append(child.read_text(encoding="utf-8", errors="ignore"))
    corpus = "\n".join(src_corpus_parts)

    known_flags = set(facts.get("known_tokens", {}).get("flags", []))
    known_cmds = set(facts.get("known_tokens", {}).get("slash_commands", []))
    known_env = set(facts.get("known_tokens", {}).get("env_vars", []))

    flag_pat = re.compile(r"`(--[a-z][a-z0-9-]*)")
    cmd_pat = re.compile(r"`(/[a-z][a-z0-9_-]*)(?:\s|[^a-z0-9_/-])")
    env_pat = re.compile(r"\bSAIREN_[A-Z0-9_]+\b")

    hard_errors: list[str] = []
    warnings: list[str] = []

    def in_corpus(tok: str) -> bool:
        return re.search(rf"(?<![\w-]){re.escape(tok)}(?![\w-])", corpus) is not None

    for rel, raw_new in sorted(changes.items()):
        if raw_new is None or not rel.endswith(".mdx"):
            continue
        old_text = before_docs.get(rel, b"").decode("utf-8", errors="ignore")
        new_text = raw_new.decode("utf-8", errors="ignore")

        bad_cmds = sorted(
            c for c in set(cmd_pat.findall(new_text)) - set(cmd_pat.findall(old_text))
            if c not in known_cmds and not in_corpus(c)
        )
        bad_env = sorted(
            e for e in set(env_pat.findall(new_text)) - set(env_pat.findall(old_text))
            if e not in known_env and e not in corpus
        )
        unknown_flags = sorted(
            f for f in set(flag_pat.findall(new_text)) - set(flag_pat.findall(old_text))
            if f not in known_flags and not in_corpus(f)
        )
        if bad_cmds:
            hard_errors.append(f"{rel}: unknown slash commands not in source: {', '.join(bad_cmds)}")
        if bad_env:
            hard_errors.append(f"{rel}: unknown env vars not in source: {', '.join(bad_env)}")
        if unknown_flags:
            warnings.append(f"{rel}: flags not found in CLI help or source: {', '.join(unknown_flags)}")
    return hard_errors, warnings


def _structure_errors(root: Path, before_docs: dict[str, bytes], changes: dict[str, bytes | None]) -> list[str]:
    """Refuse edits that could run code, before anything reads them."""
    errors: list[str] = []
    rel = "docs-engine/docs.json"
    if rel in changes:
        try:
            old = json.loads((root / rel).read_text(encoding="utf-8"))
            new = json.loads(changes[rel] or b"")
            fixed = lambda d: {k: v for k, v in d.items() if k not in {"navigation", "pages"}}
            if fixed(old) != fixed(new):
                errors.append("docs.json: only `navigation` and `pages` may change")
        except (ValueError, AttributeError):
            errors.append("docs.json is not valid JSON")
    for rel, data in changes.items():
        if data is None or not rel.endswith(".mdx"):
            continue
        before = set(before_docs.get(rel, b"").decode("utf-8", "ignore").splitlines())
        fenced = False
        for line in data.decode("utf-8", "ignore").splitlines():
            if line.lstrip().startswith("```"):
                fenced = not fenced
            elif not fenced and line not in before and re.match(r"\s*(import|export)\s", line):
                errors.append(f"{rel}: pages can't add import or export lines")
                break
    return errors


def check_evidence(root: Path, report: dict[str, Any], pages: list[str]) -> tuple[list[str], list[dict[str, Any]]]:
    """Look up each cited quote in the source. Returns (errors, confirmed rows)."""
    errors: list[str] = []
    rows: list[dict[str, Any]] = []
    flat = lambda s: " ".join(s.split())
    items = report.get("evidence")
    for item in items[:60] if isinstance(items, list) else []:
        if not isinstance(item, dict):
            continue
        name, quote = str(item.get("file", "")), flat(str(item.get("quote", "")))
        claim = sanitize_public_text(str(item.get("claim", "")), 240)
        path = (root / name).resolve()
        if (
            not path.is_relative_to(root.resolve())
            or not path.is_file()
            or name.startswith(("docs/", "docs-engine/", ".git/"))
            or name.endswith((".md", ".mdx"))
        ):
            errors.append(f"evidence must cite a source file, not {name or '(none)'}")
            continue
        text = path.read_text(encoding="utf-8", errors="ignore")
        if len(quote) < 8 or quote not in flat(text):
            errors.append(f"quote not found in {name}: {quote[:120]}")
            continue
        words = [n for n, content in enumerate(text.splitlines(), 1) for _ in content.split()]
        body = flat(text)
        line = words[body[: body.index(quote)].count(" ")]
        rows.append({"quote": quote[:1500], "page": Path(str(item.get("page", ""))).stem, "claim": claim, "file": path.relative_to(root.resolve()).as_posix(), "line": line})
    cited = {r["page"] for r in rows}
    errors += [f"{p}: no confirmed evidence for this page's edits" for p in pages if Path(p).stem not in cited]
    return errors, rows


def _nav(raw: bytes | None) -> dict[str, str]:
    try:
        return {slug: g["group"] for g in json.loads(raw or b"{}").get("navigation", []) for slug in g["pages"]}
    except (ValueError, KeyError, TypeError, AttributeError):
        return {}


def title_problem(title: str) -> str:
    """Rules for a title someone scans in a sidebar."""
    if len(title.split()) > 4:
        return f'the title "{title}" is longer than four words'
    if re.match(r"(the|a|an|how|while|when|inside|about|using)\b", title, re.I):
        return f'the title "{title}" reads like a book chapter; start with what the reader does, or name the thing'
    return ""


def placement_notes(cfg: DocsConfig, before: dict[str, bytes], changes: dict[str, bytes | None], decider: Decider) -> list[str]:
    """Advice about the name and the group of pages this edit adds."""
    rel = "docs-engine/docs.json"
    old, new = _nav(before.get(rel)), _nav(changes.get(rel))
    holds = {g["group"]: g.get("holds") or g.get("question") or g["group"] for g in cfg.navigation}
    notes = []
    for slug in sorted(set(new) - set(old)):
        raw = changes.get(f"docs/content/docs/{slug}.mdx")
        if not raw:
            continue
        meta, body = parse_frontmatter(raw.decode("utf-8", "ignore"))
        title = meta.get("title", slug)
        if problem := title_problem(title):
            notes.append(f"{slug}: {problem}")
        elif (clear := decisions.clear_title(decider, title)) is not None and clear < UNCLEAR_TITLE:
            notes.append(f'{slug}: a new reader may not understand the title "{title}" on its own')
        about = f"Page: {title}\n{meta.get('description', '')}\nSections: {'; '.join(re.findall(r'^## (.+)$', body, re.M))[:600]}"
        pick = decisions.best_group(decider, about, holds)
        if pick and pick[0] != new[slug] and pick[1] >= SURE_GROUP:
            notes.append(f'{slug}: this page probably belongs under "{pick[0]}", not "{new[slug]}"')
    return notes


def validate_changes(
    cfg: DocsConfig,
    before_docs: dict[str, bytes],
    changes: dict[str, bytes | None],
) -> tuple[list[str], list[str]]:
    """Validate ONLY allowed docs changes against a clean copy of the repo.

    Returns (errors, warnings). Empty errors means safe to publish.
    """
    if not changes:
        return [], []
    if errors := _structure_errors(cfg.root, before_docs, changes):
        return errors, []
    warnings: list[str] = []
    with tempfile.TemporaryDirectory(prefix="docs-validate-") as tmp:
        val_root = Path(tmp) / "repo"
        _prepare_workspace(cfg.root, val_root)
        _apply_changes_to_dir(val_root, changes)

        val_cfg_path = val_root / "docs-engine/docs.json"
        if not val_cfg_path.exists():
            val_cfg_path = cfg.config_path
        try:
            val_cfg = load_config(val_cfg_path, root=val_root)
        except Exception as exc:
            return [f"invalid docs.json: {exc}"], []

        facts = extract_facts(val_cfg)
        report = verify_all(val_cfg, facts)
        if not report["ok"]:
            for check in report["checks"]:
                if check["status"] == "fail":
                    detail = check["detail"]
                    items = check.get("items") or []
                    if items:
                        detail += " (" + ", ".join(items[:6]) + ")"
                    errors.append(f"{check['title']}: {detail}")

        # Compile every added or modified MDX page when docs dependencies exist.
        check_mjs = Path(__file__).resolve().parents[1] / "mdx_check.mjs"
        real_docs = val_root / val_cfg.backend.get("docs_dir", "docs")
        if check_mjs.exists() and (real_docs / "package.json").exists() and (real_docs / "node_modules").exists():
            for rel, data in sorted(changes.items()):
                if data is None or not rel.endswith(".mdx"):
                    continue
                proc = subprocess.run(
                    ["node", str(check_mjs), str(real_docs), str(val_root / rel)],
                    capture_output=True,
                    text=True,
                    timeout=60,
                )
                if proc.returncode != 0:
                    errors.append(f"MDX compile failed for {rel}: {(proc.stderr or proc.stdout).strip()[:300]}")

        tok_errors, tok_warnings = _token_warnings(val_root, before_docs, changes, facts)
        errors.extend(tok_errors)
        warnings.extend(tok_warnings)

    return errors, warnings


def _dense_blocks(cfg: DocsConfig, slug: str, limit: int = 5) -> list[str]:
    return readable.heavy(cfg.page_path(slug).read_text(encoding="utf-8"))[:limit]


def _heaviest_page(cfg: DocsConfig) -> str:
    """The page with the most text a reader would skip. Hand-written essays are left alone."""
    pages = [s for s in cfg.nav_page_order() if cfg.pages[s]["mode"] == "assisted" and cfg.page_path(s).exists()]
    weight = {s: sum(readable.words(b) for b in readable.heavy(cfg.page_path(s).read_text(encoding="utf-8"))) for s in pages}
    best = max(pages, key=weight.__getitem__, default="")
    return best if best and weight[best] else ""


def _drop_ignored(root: Path, paths: list[str]) -> list[str]:
    """Checks the agent runs leave ignored state files behind; those aren't edits."""
    if not paths:
        return []
    proc = subprocess.run(
        ["git", "check-ignore", "-z", "--stdin"], cwd=root, input="\0".join(paths), capture_output=True, text=True, timeout=20
    )
    return sorted(set(paths) - set(proc.stdout.split("\0")))
