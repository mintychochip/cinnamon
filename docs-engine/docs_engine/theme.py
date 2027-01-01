"""Colours for the local page, built from the docs site's own theme.

Each palette starts from one accent and one paper colour. Text shades are pushed
until they are readable, so a new preset can't produce faint text.
"""
from __future__ import annotations

import json
import re
from typing import Any

from .config import DocsConfig

# The docs site's presets (docs/lib/theme.ts): accent, dark accent, paper, dark paper.
PRESETS = {
    "tide": ("#0b6e75", "#5cc4cc", "#fcfcfa", "#121416"),
    "ember": ("#b23c17", "#ff9466", "#fffcfa", "#171311"),
    "moss": ("#39702f", "#93cc82", "#fbfcf9", "#111511"),
    "iris": ("#5646c4", "#aca1ff", "#fcfcff", "#121219"),
    "rose": ("#b02a5b", "#ff8fb3", "#fffbfc", "#181215"),
    "mono": ("#1c1d1f", "#f2f2f0", "#ffffff", "#0c0c0d"),
}
READABLE = 4.5
HEX = re.compile(r"#[0-9a-f]{6}", re.I)


def _channels(color: str) -> list[int]:
    return [int(color[i : i + 2], 16) for i in (1, 3, 5)]


def mix(base: str, over: str, amount: float) -> str:
    return "#" + "".join(f"{round(b + (o - b) * amount):02x}" for b, o in zip(_channels(base), _channels(over)))


def contrast(a: str, b: str) -> float:
    def light(color: str) -> float:
        parts = [c / 255 for c in _channels(color)]
        r, g, b = (v / 12.92 if v <= 0.04045 else ((v + 0.055) / 1.055) ** 2.4 for v in parts)
        return 0.2126 * r + 0.7152 * g + 0.0722 * b

    low, high = sorted((light(a), light(b)))
    return (high + 0.05) / (low + 0.05)


def _toward(color: str, pole: str, behind: list[str]) -> str:
    """Move `color` toward `pole` until it is readable on every background in `behind`."""
    for step in range(41):
        shade = mix(color, pole, step / 40)
        if min(contrast(shade, b) for b in behind) >= READABLE:
            return shade
    return pole


def palette(accent: str, paper: str, dark: bool) -> dict[str, str]:
    text = "#ececea" if dark else "#191a1c"
    pole = "#ffffff" if dark else "#000000"
    shade = lambda amount: mix(paper, text, amount)
    surface = shade(0.035) if dark else mix(paper, "#ffffff", 0.7)
    # The theme shows in the frame around the text, which itself stays neutral.
    side = mix(shade(0.015), accent, 0.05 if dark else 0.04)
    raised = mix(shade(0.05 if dark else 0.035), accent, 0.06 if dark else 0.04)
    soft = mix(paper, accent, 0.16 if dark else 0.1)
    good, warn, bad = ("#7fd39a", "#f0c060", "#ff9a92") if dark else ("#17683a", "#865006", "#a32621")
    tint = 0.15 if dark else 0.1
    backs = [paper, surface, side, raised]
    accent = _toward(accent, pole, [*backs, soft])
    out = {
        "bg": paper, "surface": surface, "side": side, "surface-2": raised,
        "border": shade(0.12 if dark else 0.1), "border-strong": shade(0.24 if dark else 0.2),
        "text": text,
        "muted": _toward(shade(0.74), pole, [*backs, soft]),
        "faint": _toward(shade(0.56), pole, [*backs, soft]),
        "accent": accent, "accent-soft": soft, "accent-border": mix(paper, accent, 0.4),
        "on-accent": max(("#ffffff", "#101214"), key=lambda c: contrast(accent, c)),
        "ink": text, "on-ink": paper,
    }
    for name, color in (("pass", good), ("warn", warn), ("fail", bad)):
        back = mix(paper, color, tint)
        out[name], out[f"{name}-bg"] = _toward(color, pole, [*backs, back]), back
    return out


def load(cfg: DocsConfig) -> dict[str, Any]:
    """Presets plus the docs site's choices. A broken theme file means the defaults."""
    presets = dict(PRESETS)
    try:
        site = json.loads((cfg.root / cfg.backend.get("docs_dir", "docs") / "theme.json").read_text(encoding="utf-8"))
        name = site.get("preset") if site.get("preset") in PRESETS else "tide"
        custom = site.get("colors") or {}
        given = [custom.get(k) for k in ("primary", "dark", "backgroundLight", "backgroundDark")]
        if given[0] and not given[1]:
            given[1] = given[0]
        if any(given):
            base = PRESETS[name]
            presets["site"] = tuple(g.lower() if isinstance(g, str) and HEX.fullmatch(g) else b for g, b in zip(given, base))
            name = "site"
        mode = (site.get("appearance") or {}).get("default", "system")
    except (OSError, ValueError, AttributeError):
        name, mode = "tide", "system"
    return {"presets": presets, "color": name, "mode": mode if mode in {"system", "light", "dark"} else "system"}


def css(theme: dict[str, Any]) -> str:
    rules = []
    for name, (light, dark, paper, night) in theme["presets"].items():
        for mode, values in (("light", palette(light, paper, False)), ("dark", palette(dark, night, True))):
            body = "".join(f"--{k}:{v};" for k, v in values.items())
            rules.append(f'html[data-color="{name}"][data-theme="{mode}"]{{{body}color-scheme:{mode}}}')
    return "\n".join(rules)
