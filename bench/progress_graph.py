#!/usr/bin/env python3
"""Graph task completion per turn from A/B results.json files.

Each run needs `progress`: snapshots of percent of independent checks
passing after N root tool calls (see ab_test.py --progress). Any harness
that can emit the same runs[]/progress shape can join the chart later.
Finished runs hold their final value, so the x axis is turns spent.
Solid: mean check completion. Dashed: share of runs fully passing.

Usage: progress_graph.py OUT.svg LABEL=results.json [LABEL=results.json ...]
Labels name panels; arms inside a file become series.
"""
import json, sys
from html import escape
from pathlib import Path

COLORS = ("#2563eb", "#dc2626", "#059669", "#d97706")

def series(runs, arm, last):
    own = [r for r in runs if r["arm"] == arm and r.get("progress")]
    checks, solved = [], []
    for turn in range(last + 1):
        vals = []
        for r in own:
            seen = [p["percent"] for p in r["progress"] if p["turn"] <= turn]
            vals.append(seen[-1] if seen else 0)
        checks.append(sum(vals) / len(vals) if vals else 0)
        solved.append(100 * sum(v == 100 for v in vals) / len(vals) if vals else 0)
    return checks, solved, len(own)

def main():
    out, specs = Path(sys.argv[1]), sys.argv[2:]
    panels = []
    for spec in specs:
        label, _, path = spec.partition("=")
        data = json.loads(Path(path).read_text())
        runs = [r for r in data["runs"] if r.get("progress")]
        last = max(p["turn"] for r in runs for p in r["progress"])
        arms = sorted({r["arm"] for r in runs}, key=lambda a: (a != "a", a))
        panels.append((label, last, [(a, *series(runs, a, last)) for a in arms]))
        for arm, checks, solved, n in panels[-1][2]:
            print(label, arm, f"n={n}", "checks%", [round(v,1) for v in checks],
                  "solved%", [round(v,1) for v in solved])
    w, ph, pad = 880, 300, 56
    parts = [f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {w} {ph*len(panels)+30}" font-family="system-ui,sans-serif" font-size="14">']
    for i, (label, last, arms) in enumerate(panels):
        y0, h = i * ph + 44, ph - 84
        X = lambda t: pad + (w - pad - 190) * t / max(last, 1)
        Y = lambda v: y0 + h * (1 - v / 100)
        parts.append(f'<text x="{pad}" y="{y0-16}" font-weight="600">{escape(label)} — % complete by tool turn</text>')
        for v in (0, 25, 50, 75, 100):
            parts.append(f'<line x1="{pad}" y1="{Y(v):.1f}" x2="{X(last):.1f}" y2="{Y(v):.1f}" stroke="#888" stroke-opacity=".3"/>'
                         f'<text x="{pad-8}" y="{Y(v)+5:.1f}" text-anchor="end" fill="#666">{v}</text>')
        for t in range(last + 1):
            parts.append(f'<text x="{X(t):.1f}" y="{y0+h+22}" text-anchor="middle" fill="#666">{t}</text>')
        for j, (arm, checks, solved, n) in enumerate(arms):
            c = COLORS[j % len(COLORS)]
            for vals, dash in ((checks, ""), (solved, ' stroke-dasharray="5 4"')):
                pts = " ".join(f"{X(t):.1f},{Y(v):.1f}" for t, v in enumerate(vals))
                parts.append(f'<polyline points="{pts}" fill="none" stroke="{c}" stroke-width="2.5"{dash}/>')
                parts += [f'<circle cx="{X(t):.1f}" cy="{Y(v):.1f}" r="3" fill="{c}"/>' for t, v in enumerate(vals)]
            ly = y0 + 14 + j * 44
            parts.append(f'<line x1="{X(last)+16:.0f}" y1="{ly}" x2="{X(last)+44:.0f}" y2="{ly}" stroke="{c}" stroke-width="2.5"/>'
                         f'<text x="{X(last)+50:.0f}" y="{ly+5}">{escape(arm)} (n={n})</text>'
                         f'<text x="{X(last)+50:.0f}" y="{ly+23}" fill="#666" font-size="12">dashed: fully solved</text>')
    parts.append("</svg>")
    out.write_text("\n".join(parts) + "\n")
    print(out)

if __name__ == "__main__":
    main()
