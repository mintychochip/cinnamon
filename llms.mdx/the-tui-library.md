# Terminal UI library (/the-tui-library)

<a id="the-tui-library" className="command-anchor" />

Sairen's terminal UI is a standalone Zig library exported as `tui` from `build.zig`, powering both the inline prompt and live streaming output. Everything runs on Linux using only the Zig standard library: no libc, no threads, and no allocation per frame once the largest frame has been drawn.

## Adding the dependency [#adding-the-dependency]

Add this repository to `build.zig.zon`, then import the `tui` module in `build.zig`:

```zig
const sairen = b.dependency("sairen", .{
    .target = target,
    .optimize = optimize,
});
exe.root_module.addImport("tui", sairen.module("tui"));
```

See the worked session example at the top of `src/tui.zig` to get started quickly.

## Sessions and drawing [#sessions-and-drawing]

| Type | What it handles |
| --- | --- |
| `Session` | Owns raw modes and reads keyboard, mouse, paste, focus, and resize events. Restores the terminal on exit, including alternate screen, mouse reporting, and bracketed paste. |
| `Canvas` | Composes clipped cells with styles and wide characters, resending only rows that changed. Resolves named and indexed colors at write time, so `setPalette` recolors even previously composed rows (default color and exact RGB stay untouched). |
| `Editor` | Multiline inline prompt with history and completion. `Editor.mouse` reports clicks on finished rows to the transcript's owner, while `Region.patch` and `Region.rewind` redraw rows still on screen. |

`Editor` accepts nested completion choices separated by a single space, such as `/autoresearch pause`. An exact command, with or without a trailing space, shows its direct subcommands without selecting one. `Enter` still submits the draft. Use the arrow keys to select a subcommand and `Enter` to complete it, or press `Tab` to complete the first suggestion. Typing a subcommand prefix filters the list.

## Layout and overlays [#layout-and-overlays]

Layout splits fixed, percentage, and flexible areas. Built-in widgets cover wrapped text, panels, scrolling lists, tables, tabs, progress bars, scrollbars, status bars, and checkboxes.

- **`Rect.dock` and `Rect.anchor`** attach fixed bars to any edge (`top`, `bottom`, `left`, `right`) or place overlays at any of nine anchor points with padding and clamping.
- **`fitColumns` and `grid`** compute responsive column counts and row-major cells, collapsing to one column on narrow panes and expanding into grids such as 2×2 when space allows.
- **`overlay` and `Layers`** clear a clipped backdrop for elements drawn on top of content and hit-test pointer events front-to-back so topmost controls claim clicks first.
- **`SplitPane.draw`** returns two child views. Forward axis arrows or divider drags to it, including the mouse release even outside its bounds.
- **`Breadcrumbs`** navigates a clipped trail.
- **`Accordion`** toggles caller-owned sections via keyboard or header click.
- **`Tooltip` and `ToastStack`** should be drawn last, over content. Tooltips accept local anchor cells. Toasts borrow their text until expiry or eviction — pass absolute monotonic milliseconds to `push(text, deadline)` and `draw(view, now)`.

## Lists and navigation [#lists-and-navigation]

`List` and `Table` accept keyboard navigation through `handleKey`; custom views can call `navigate` with their own page size.

`List`, `Table`, and `Tabs` handle left clicks through `handleMouse(view, mouse)`, and lists and tables also support the scroll wheel. Pass the same view used for drawing plus canvas-relative coordinates; `mouseIn` converts them to view-local cells.

- **`Viewport`** handles custom rows without selection: call `Viewport.resize(total, height)` and draw `top..end()`. `handleKey` scrolls by row or page, or jumps to either end.
- **`TreeView`** mutates caller-owned preorder flat node lists through `handleKey` and renders with `draw`. Right expands or enters a branch; Left collapses it or moves to its parent.
- **`MultiSelect`** toggles the current item with `Space` and selects or clears all items with `Ctrl+A`, drawing caller-owned state with `draw`.

## Input and actions [#input-and-actions]

| Widget | Behavior |
| --- | --- |
| `TextInput` | Edits a single UTF-8 line. |
| `SearchPicker` | Filters records by label while leaving row drawing to the caller. |
| `Toggle` / `RadioGroup` / `Segmented` | `Toggle` and `RadioGroup` commit a choice with `Space` or `Enter`; `Segmented` is a compact single-row picker (e.g. `7d │ 30d`) with `width()`, arrow/cycle keys, and click selection. |
| `Dialog` | `Dialog.draw` returns the body between heading and footer for custom content; `Dialog.handleKey` accepts plain `Enter` and cancels on `Escape` or `Ctrl+C`. |
| `Button`, `Dropdown.init(labels)`, `ContextMenu.init(labels)` | Return an `ActionResult` from `handleKey` and `handleMouse`. Read the committed index from `selected` on `.commit`; `Escape` cancels a preview. |

## Markdown and diagrams [#markdown-and-diagrams]

`Markdown` renders both complete documents and streamed lines — supporting headings, lists, quotes, tables, links, emphasis, and literal code.

- **Tables** align columns as rows stream in, wrap the widest columns, and collapse into one card per row when the pane is too narrow to hold columns side by side.
- **Fenced SVG diagrams** render as half-block cells as soon as the fence closes.
- **Acyclic Mermaid flowcharts** render as node cards joined by rounded connectors. On narrow panes, the renderer drops cards, rotates the chart, and finally stacks it downward with wrapped labels — width alone never forces a fallback to code. Subgraphs, classes, and styling flatten away without losing the drawing.
- **`chart` fences** render as bar charts.

Invalid, cyclic, or unsupported source stays readable as code.

You can also use `Svg` directly for static diagrams. It supports paths, shapes, transforms, strokes, transparency, labels, gradients, style sheets, clips, masks, patterns, and markers — excluding embedded images and animation.