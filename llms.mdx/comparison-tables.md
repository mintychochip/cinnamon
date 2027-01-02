# Comparison tables (/comparison-tables)

<a id="comparison-tables" className="command-anchor" />

A Markdown table with a field column and two or more columns of status marks renders as a comparison grid. The model is instructed to use one whenever it compares options:

```markdown
| Field | A | B |
|---|---|---|
| Works today | ✓ | ✗ needs work |
| Readable elsewhere | ✓ | ◐ source only |
```

## Status marks [#status-marks]

| Mark | Colour | Meaning |
| --- | --- | --- |
| `✓` | Green | Supported / passes |
| `◐` | Yellow | Partial |
| `✗` | Red | Not supported / fails |

Marks are centred unless the table specifies column alignment.

## Notes and fallbacks [#notes-and-fallbacks]

- Text after a mark folds into a `▸ 2 notes` row beneath the table. Click it to reveal notes inside their cells, and click again to hide them.
- With `SAIREN_MOUSE=0`, notes always stay visible.
- Tables with a single status column, or with mixed non-mark values, keep all text visible.
- Like write cards, a table that has scrolled into the terminal's own scrollback can no longer be toggled there.
- Headless output keeps the raw Markdown.