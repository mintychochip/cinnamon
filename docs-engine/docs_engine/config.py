"""Load and validate Mintlify-style docs.json configuration."""
from __future__ import annotations

from dataclasses import dataclass
import json
from pathlib import Path
from typing import Any

VALID_MODES = frozenset({"generated", "assisted", "editorial"})


@dataclass(frozen=True)
class DocsConfig:
    root: Path
    config_path: Path
    raw: dict[str, Any]

    @property
    def name(self) -> str:
        return self.raw["name"]

    @property
    def tagline(self) -> str:
        return self.raw.get("tagline", "")

    @property
    def backend(self) -> dict[str, Any]:
        return self.raw["backend"]

    @property
    def content_dir(self) -> Path:
        return self.root / self.backend["content_dir"]

    @property
    def nav_file(self) -> Path:
        return self.root / self.backend["nav_file"]

    @property
    def state_dir(self) -> Path:
        return self.root / self.raw.get("state_dir", "docs-engine/.state")

    @property
    def output_dir(self) -> Path:
        return self.root / self.raw.get("output_dir", "docs-engine/out")

    @property
    def viewer_mirror(self) -> Path | None:
        mirror = self.raw.get("viewer_mirror")
        return self.root / mirror if mirror else None

    @property
    def navigation(self) -> list[dict[str, Any]]:
        return self.raw["navigation"]

    @property
    def pages(self) -> dict[str, dict[str, Any]]:
        return self.raw["pages"]

    @property
    def extractors(self) -> dict[str, Any]:
        return self.raw.get("extractors", {})

    @property
    def policy(self) -> dict[str, Any]:
        return self.raw.get("policy", {})

    @property
    def model(self) -> dict[str, Any]:
        """Which provider and model `cin` uses, unless a run names others."""
        return self.raw.get("model", {})

    def nav_page_order(self) -> list[str]:
        order: list[str] = []
        for section in self.navigation:
            order.extend(section.get("pages", []))
        return order

    def group_for_page(self, slug: str) -> str:
        for section in self.navigation:
            if slug in section.get("pages", []):
                return section.get("group", "Docs")
        return "Docs"

    def page_path(self, slug: str) -> Path:
        return self.content_dir / f"{slug}.mdx"


def load_config(config_path: Path, root: Path | None = None) -> DocsConfig:
    resolved = config_path.resolve()
    raw = json.loads(resolved.read_text(encoding="utf-8"))
    if root is None:
        # Assume config lives at <root>/docs-engine/docs.json by default.
        root = resolved.parents[1] if resolved.parent.name == "docs-engine" else resolved.parent
    cfg = DocsConfig(root=root.resolve(), config_path=resolved, raw=raw)
    errors = validate_config_schema(cfg)
    if errors:
        raise ValueError("invalid docs.json: " + "; ".join(errors))
    return cfg


def validate_config_schema(cfg: DocsConfig) -> list[str]:
    errors: list[str] = []
    for key in ("name", "backend", "navigation", "pages"):
        if key not in cfg.raw:
            errors.append(f"missing required key '{key}'")
    backend = cfg.raw.get("backend", {})
    for key in ("content_dir", "nav_file"):
        if key not in backend:
            errors.append(f"backend missing required key '{key}'")
    for slug, meta in cfg.raw.get("pages", {}).items():
        mode = meta.get("mode")
        if mode not in VALID_MODES:
            errors.append(f"page '{slug}' has invalid mode {mode!r}")
        sources = meta.get("sources")
        if not isinstance(sources, list):
            errors.append(f"page '{slug}' must declare 'sources' list")
    nav_order = cfg.nav_page_order()
    if len(nav_order) != len(set(nav_order)):
        errors.append("navigation contains duplicate page slugs")
    for slug in nav_order:
        if slug not in cfg.pages:
            errors.append(f"navigation page '{slug}' missing from 'pages' map")
    for slug in cfg.pages:
        if slug not in nav_order:
            errors.append(f"configured page '{slug}' missing from 'navigation'")
    return errors


def parse_frontmatter(text: str) -> tuple[dict[str, str], str]:
    """Parse simple YAML frontmatter (title/description) without external deps."""
    if not text.startswith("---\n"):
        return {}, text
    end = text.find("\n---\n", 4)
    if end == -1:
        return {}, text
    header = text[4:end]
    body = text[end + 5 :]
    meta: dict[str, str] = {}
    for line in header.splitlines():
        if ":" not in line:
            continue
        k, v = line.split(":", 1)
        val = v.strip()
        if len(val) >= 2 and val[0] == val[-1] and val[0] in ('"', "'"):
            val = val[1:-1]
        meta[k.strip()] = val
    return meta, body


def load_meta_nav(meta_path: Path) -> list[dict[str, Any]]:
    """Read Fumadocs meta.json into normalized navigation groups."""
    data = json.loads(meta_path.read_text(encoding="utf-8"))
    groups: list[dict[str, Any]] = []
    current_group = "Docs"
    current_pages: list[str] = []
    for entry in data.get("pages", []):
        if entry.startswith("---") and entry.endswith("---"):
            if current_pages:
                groups.append({"group": current_group, "pages": current_pages})
                current_pages = []
            current_group = entry.strip("-").strip()
        else:
            current_pages.append(entry)
    if current_pages:
        groups.append({"group": current_group, "pages": current_pages})
    return groups
