# Write prompts (/the-prompt)

<a id="the-prompt" className="command-anchor" />

The composer stays anchored at the bottom of the terminal with shortcuts for searching commands, editing multiline drafts, steering active runs, and checking live progress.

## Command palette and lists [#command-palette-and-lists]

Press `Ctrl-G` at an empty prompt to search commands (including plugin commands) by name or description. Use arrow keys, clicks, or the scroll wheel to select, and press `Enter` to insert the command without running it. Edit it or press `Enter` again to submit, or press `Esc` to close.

In `/resume` and the main `/settings` lists, clicking a row selects it without activating it and the wheel moves the selection. The wheel also scrolls the `/undo` file preview; only plain `Enter` confirms.

## Editing a draft [#editing-a-draft]

Pasted text keeps its line breaks, tall drafts scroll inside the composer, and browsing history preserves your unfinished text.

- **New line:** `Alt-Enter`, `Shift-Enter`, or `Ctrl-J` (use `Ctrl-J` if your terminal sends `Shift-Enter` as plain `Enter`).
- **Wrapped lines and history:** `Up` and `Down` move through wrapped lines before history; `Shift-Up` and `Shift-Down` jump straight to history. `Page Up` recalls the oldest entry and `Page Down` returns to your draft.
- **Words:** `Ctrl-Left`/`Ctrl-Right` (or `Alt-B`/`Alt-F`) move by word. `Ctrl-W` deletes the previous word; `Alt-D` deletes the next.
- **Lines:** `Ctrl-A` and `Ctrl-E` jump to start and end of the line. `Ctrl-U` and `Ctrl-K` delete from the cursor to the start and end.
- **Paths:** type `./` or `../` for path suggestions. Use arrows to choose, `Tab` to complete, and `Esc` to dismiss.

## Steer or queue [#steer-or-queue]

- **Steer the active run:** press `Enter`. Your message is delivered in order with the next model request, after any tool results.
- **Queue a separate turn:** prefix your message with `->`. The arrow disappears and the frame color changes to indicate queue mode. `Backspace` at the start of the draft turns queue mode off, leaving `-` for the next `Backspace`.

Queued tasks appear above the frame and run in order after the current turn finishes. `Esc`, `Ctrl-C`, or a failed run drops the queue; press `Up` to recall what it held.

## During a turn [#during-a-turn]

While running, the composer footer shows a spinner with the current phase or command, elapsed time, and live token rate (estimated from streamed text until the provider reports final counts).

In Ghostty and kitty outside `tmux`, the live mark changes with the activity (for example, a page for reading, a flask for testing, or an hourglass while waiting), and parallel tasks can display different marks. Sairen selects from 30 animations based on phase, tool name, and visible labels without making an extra model call. Other terminals use the text spinner.

Tools and subagents show live rows above the composer. The spacing that holds the composer down never enters scrollback. The top border displays the project directory and Git branch, and unsent drafts stay intact when the run ends.

While a turn is running:

- **Wait for the turn to end:** conversation-changing commands such as `/new`.
- **Available immediately:** `/model`, `/login`, `/settings`, `/todo`, `/pet`, `/pin`, `/modeling`, `/unpin`, the bare panels `/help`, `/usage`, `/context`, `/eval`, and `/extensions`, plus `/btw QUESTION` (opens a panel with a side agent's answer).

## When idle [#when-idle]

The footer shows the active connection on the left and context usage along its bottom edge. Ghostty and kitty render provider logos in color instead of text names, and simplify model IDs where possible:

- `claude-opus-5-6` displays as `Claude Opus 5.6`.
- `accounts/fireworks/models/glm-5p3-flash` displays as `GLM-5.3 Flash`.

IDs without a clean pattern (snapshot dates, routing variants, internal codenames) stay verbatim. Other terminals (including `tmux`) and custom endpoints show the exact `provider/model`, which `/model` also displays in its picker.