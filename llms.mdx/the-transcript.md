# Understand the screen (/the-transcript)

<a id="the-transcript" className="command-anchor" />

Sairen renders replies, diffs, and tool activity in a structured terminal layout designed to stay compact and easy to scan.

## Reading changes [#reading-changes]

Replies sit one small step off your terminal's own background, with a clear gap above each heading. Sairen asks the terminal for that colour once at startup so the shade keeps its tint; without an answer, or without `COLORTERM=truecolor`, replies stay plain.

Edits and writes highlight added lines in green and removed lines in red, with a stronger tint on the specific words that changed within a replaced line. Unchanged lines keep your terminal's background. Between sections of a diff, a label like `… 194 lines` counts the unchanged lines that were skipped. If a narrow row would clip a change, both lines skip ahead to it.

Each prompt has a rail in the composer's frame colour along its left edge. Your messages appear in soft grey with blue file names, while the composer stays plain as you type. The model is asked to bold the single phrase worth seeing if you read nothing else.

## Tool status and colours [#tool-status-and-colours]

A spinner marks work in progress. Mail carries a `[mailbox]` tag, and code and commands use syntax colours. Every tool row settles into the same layout—`Read`, `Search`, `Execute`, `Edit`, or `Write`—showing a quiet `✓` or red `✗`, the verb, and its target in a shared column. Line counts, `+1 -1`, and command durations over one second align on the right (no farther than column 100).

| Colour | Meaning |
| --- | --- |
| Cyan verb | Looked (read, search, list) |
| Orange verb | Changed a file |
| Green verb | Ran a command |
| Red verb + heavy red bar | Failed (with blue locations, red errors, yellow warnings, green passes, dim exit line) |
| Blue | File names and diagnostic locations |

A `log` or `traceback` fence in a reply uses the same diagnostic colours. The theme picker previews each scheme against the background it asks for. Without `COLORTERM=truecolor`, colours map to the nearest 256-colour entry, and `NO_COLOR` drops reply and diff backgrounds.

## Replies and diagrams [#replies-and-diagrams]

Replies render as Markdown across the terminal width, wrapping by words as they stream. Reasoning appears only as `thinking…` in the composer footer.

| Fence tag | Rendered output |
| --- | --- |
| `mermaid` / `mmd` | Terminal flowchart when the fence closes (an `execute` call's optional `mmd` detail can carry the same source) |
| `chart` | Horizontal [bar or line chart](./bar-charts.mdx#bar-charts) |
| `panels` | [Text and charts](./bar-charts.mdx#responsive-panels) in tabs or a two-column grid, with an optional shared switch |
| `md` / `markdown` | Rendered Markdown with highlighted nested code fences |
| `log` / `traceback` | Diagnostic colours matching failed tool output |

With mouse reporting on, click a panel tab or shared switch to change views. If the panel does not fit, Sairen shows its source instead.

Code fences highlight keywords, types, strings, and comments for common languages—from Go, Odin, Zig, Rust, and C to Python, TypeScript, SQL, and HTML. See `src/tui/languages.zig` for the full list; adding a language is one entry there. In Ghostty and Kitty, the fence label shows the language's colour icon from `src/tui/language_icons.zig`; other terminals and languages without an icon show the language name.

## Tool results [#tool-results]

Each tool call runs on one live line and settles in place with its outcome. Successful output stays out of scrollback except under a Muse Code Bash row; failures keep their diagnostic tail.

Shell rows describe the work instead of echoing the raw command:

- **Classifier labels:** When enabled in `/settings`, the tool classifier gives otherwise unlabeled `Execute` calls a short title.
- **Muse Code Bash rows:** Muse Code sends the model's short label with each Bash result, so the row settles with `Inspect footer metrics` as its title, the actions it ran underneath, and the first two output lines. Click the title or `+12 lines` to expand up to 200 lines. Because Muse only sends the label with the result, the row stays generic while running.
- **Sairen scripts and unlabeled calls:** Actions display inline, such as `read src/tui.zig:2002–2145 · search "metrics" in src · zig build test`.
- **Grouped reads, searches, and listings:** These settle under `Read`, `Search`, and `List`—one per line—leaving only other actions under `Execute`. Multiple slices of one file collapse onto one line (for example, `src/tui.zig  5 parts, 702 lines`), counting the requested lines, while a single slice keeps its range.
- **Web searches:** `Web` lists linked titles and sites—five per search, or three if a script runs more than two searches—pulled directly from the search even when a script pipes or captures the text. Subagent searches stay with the subagent.

Section markers, output caps, and chatter redirections are stripped from the row. Inline programs show the file name and size instead of the body, and long batches count omitted steps while keeping the final check.

Mutating commands keep their exact flags, including `sed -i`, `rm -rf`, and `git reset --hard`. Redirections name their target file, and failed labelled calls also list their actions.

## File previews [#file-previews]

While a script runs, each `read` displays its file and line range, and each `edit` or `write` shows up to 24 added and 16 removed lines. A write longer than 7 lines folds to its first and last three; hover its header or fold row and click to toggle it open or closed in place.

Subagents show their edits and writes, not their reads. None of these display choices change what the model receives. Headless tool lines use the same readable layout, while `--json` keeps every full event including the exact command arguments.

## Links and selection [#links-and-selection]

Click a link in a reply—in tables or prose—to open web URLs in your default browser and files or folders in your system handler. Links whose target does not exist, or that name a program, lose their underline. Ctrl-click also works when forwarded by the terminal. Dragging does not open links.

- **Scrolling:** The wheel scrolls recent transcript rows while keeping links and cards clickable. While scrolled up, new output waits without shifting what you are reading; scroll back to the bottom or type to catch up.
- **Text selection:** Drag to highlight text. Keep the left button held and scroll the wheel to extend selection beyond visible rows, then release to copy in terminals supporting OSC 52 clipboard writes. The highlight stays put and new output waits until you click, scroll, press Esc, or type.
- **Ghostty native controls:** Use Shift-drag for native selection and Shift-wheel for older terminal scrollback.
- **Disable mouse reporting:** Set `SAIREN_MOUSE=0` to leave the mouse to the terminal (cards remain folded).