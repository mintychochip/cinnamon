"""Shadow roots and staged proposals: build edits away from the repo, then apply them safely."""
from __future__ import annotations

import difflib
import json
from pathlib import Path
import shutil
from typing import Any

from .config import DocsConfig
from .extract import sha256_bytes

# Build output and dependencies inside docs_dir that no run reads or proposes.
SKIP_DIRS = frozenset({"node_modules", ".next", ".source", "out", ".git", "__pycache__"})


class ProposalError(Exception):
    """A proposal can't be applied; nothing in the working tree was changed."""


def docs_dir(cfg: DocsConfig) -> Path:
    return cfg.root / cfg.backend.get("docs_dir", cfg.backend["content_dir"])


def proposal_path(cfg: DocsConfig, run_id: str) -> Path:
    return cfg.state_dir / "proposals" / run_id


def make_shadow(cfg: DocsConfig, shadow: Path) -> DocsConfig:
    """Mirror the repo at `shadow`: docs are copied, everything else is a symlink.

    The generator's top-level directory is copied too, because scripts find the
    repo through their own resolved path. Generators must only write in docs_dir.
    """
    copied = {docs_dir(cfg).relative_to(cfg.root).parts[0]}
    if script := cfg.backend.get("generator_script"):
        copied.add(Path(script).parts[0])
    state_top = cfg.state_dir.relative_to(cfg.root).parts[0]
    for entry in cfg.root.iterdir():
        if entry.name in {".git", state_top} - copied:
            continue
        target = shadow / entry.name
        if entry.name in copied and entry.is_dir():
            shutil.copytree(entry, target, symlinks=True, ignore=lambda _d, names: SKIP_DIRS & set(names))
        else:
            target.symlink_to(entry)
    work = DocsConfig(root=shadow, config_path=cfg.config_path, raw=cfg.raw)
    work.state_dir.mkdir(parents=True, exist_ok=True)
    return work


def read_docs(cfg: DocsConfig) -> dict[str, bytes]:
    out: dict[str, bytes] = {}
    base = docs_dir(cfg)
    for directory, dirs, files in base.walk():
        dirs[:] = [d for d in dirs if d not in SKIP_DIRS]
        for name in files:
            path = directory / name
            if path.is_file() and not path.is_symlink():
                out[path.relative_to(cfg.root).as_posix()] = path.read_bytes()
    return out


def changed_docs(before: dict[str, bytes], after: dict[str, bytes]) -> dict[str, bytes]:
    return {p: data for p, data in sorted(after.items()) if before.get(p) != data}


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


def save_proposal(
    cfg: DocsConfig,
    run_id: str,
    before: dict[str, bytes],
    changes: dict[str, bytes],
    ledger_entries: dict[str, Any],
) -> Path:
    pdir = proposal_path(cfg, run_id)
    files = []
    for path, data in changes.items():
        target = pdir / "files" / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(data)
        files.append({"path": path, "base_sha": sha256_bytes(before[path]) if path in before else None})
    (pdir / "patch.diff").write_text(render_diff(before, changes), encoding="utf-8")
    manifest = {"schema_version": 1, "run_id": run_id, "files": files, "ledger": ledger_entries}
    (pdir / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
    return pdir


def load_proposal(cfg: DocsConfig, run_id: str) -> tuple[dict[str, str | None], dict[str, bytes], dict[str, Any]]:
    pdir = proposal_path(cfg, run_id)
    try:
        manifest = json.loads((pdir / "manifest.json").read_text(encoding="utf-8"))
        bases = {f["path"]: f["base_sha"] for f in manifest["files"]}
        changes = {path: (pdir / "files" / path).read_bytes() for path in bases}
    except (OSError, ValueError, KeyError) as exc:
        raise ProposalError(f"proposal files for {run_id} are missing or unreadable") from exc
    return bases, changes, manifest.get("ledger", {})


def write_changes(
    cfg: DocsConfig, bases: dict[str, str | None], changes: dict[str, bytes]
) -> dict[Path, bytes | None]:
    """Write changes only if every target still matches its base; return backups for restore()."""
    allowed = docs_dir(cfg).resolve()
    backups: dict[Path, bytes | None] = {}
    for rel in changes:
        path = cfg.root / rel
        if not path.resolve().is_relative_to(allowed):
            raise ProposalError(f"{rel} is outside the docs directory")
        current = path.read_bytes() if path.exists() else None
        if (sha256_bytes(current) if current is not None else None) != bases[rel]:
            raise ProposalError(f"{rel} changed since this proposal was made; run a new update")
        backups[path] = current
    try:
        for rel, data in changes.items():
            path = cfg.root / rel
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(data)
    except OSError:
        restore(backups)
        raise
    return backups


def restore(backups: dict[Path, bytes | None]) -> None:
    for path, data in backups.items():
        if data is None:
            path.unlink(missing_ok=True)
        else:
            path.write_bytes(data)
