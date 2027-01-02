# Charts and panels (/bar-charts)

<a id="bar-charts" className="command-anchor" />

A `chart` code fence in a reply renders as horizontal bars by default, or as a Braille line chart with `type: line`. The model is instructed to use one when you ask for metric results or compare measurements, and `/autoresearch` requests one per metric after each kept change or saved frontier version:

````markdown
```chart
title: Parse time
unit: ms
better: lower
baseline: 142.0 ±3.1
simd scan: 98.2 ±1.5 kept
arena reuse: 141.0 dropped
```
````

For continuous series or trends over time, set `type: line`:

````markdown
```chart
type: line
title: CPU
unit: %
Mon: 46
Tue: 58
Wed: 64
Thu: 79
Fri: 52
Sat: 28
Sun: 24
```
````

## Format and options [#format-and-options]

| Line | Required | Description |
| --- | --- | --- |
| `type: bar` / `line` | No | Chart style. Defaults to `bar`; `line` draws a Braille curve (requires at least 2 points). |
| `title: TEXT` | No | Heading displayed above the chart. |
| `unit: TEXT` | No | Shared unit for all points. |
| `better: lower` / `higher` | No | Treats the first point as the baseline and colours bars (or the line and overall change) by direction from it. |
| `label: value [±noise] [note]` | Yes | One bar or point, with optional uncertainty and a short note (up to 40 points per chart). |

## Rendering rules [#rendering-rules]

- With `better:` set, the first point is the baseline and later bars show their change from it: **green** for better, **red** for worse, and **dim** when the change falls within the larger of the two noises. On a line chart, the curve and header delta take the colour of the change from first to last point.
- Bars and non-negative line charts start at zero, and all points share one unit.
- Narrow terminals drop notes first, then change percentages on bar charts, and thin X-axis labels on line charts.
- If a chart still does not fit, or fails to parse, it stays as raw source. Headless output also keeps the source.

## Responsive panels [#responsive-panels]

Use one `panels` fence for related charts and plain text. Start each panel with `## Name` for text or `## chart: Name` for the chart format above. Don't nest fences. For example, with illustrative data:

````markdown
```panels
## chart: Latency
unit: ms
median: 21
p95: 45
## chart: Memory
unit: MiB
idle: 32
peak: 64
## chart: Requests
read: 90
write: 10
## Notes
Sample from the morning run.
```
````

At 66 available content columns, four panels form a two-by-two grid. In a narrower pane, click a tab to switch panels. Widening the pane and narrowing it again preserves the selection.

For a shared switch, put a `# View` heading before each group. Supply the data for each view; switches don't run commands or calculate new values. Keep panels in the same order to stay on the same tab when switching.

````markdown
```panels
# Morning
## Status
Completed
## Notes
Cold cache
# Evening
## Status
Completed
## Notes
Warm cache
```
````

Without mouse support, or if the labels don't fit, the transcript shows the groups or panels in sequence instead of hiding them. A fence accepts up to 16 panels total and 16 KiB of source. Invalid groups, unrenderable charts and layouts over 256 rows fall back to source.