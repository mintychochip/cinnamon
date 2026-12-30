# Noah

A minimal coding agent harness in Zig: one agent loop, two tools, and an
interactive terminal mode plus headless text and JSON modes. No
dependencies beyond the Zig standard library, no libc, no threads.

    zig build --release=small
    ./zig-out/bin/noah

Without arguments on a terminal it opens an interactive session. With
`-p`, `--json`, or piped input or output, it answers one prompt and exits.

    noah -p "fix the failing test"          # answer on stdout
    noah --json "summarize src/" | jq .     # one JSON event per line
    git diff | noah -p "review this"        # piped stdin joins the prompt
    noah "start with this prompt"           # interactive, prompt runs first

At the interactive prompt, type `/help` to list commands. Both `/new` and
`./new` start a fresh conversation with the same model and project
instructions, clearing the screen and any active task list. `/todo` hides or
shows the live task panel, even while a turn is running. Prompts are still
available with Up, but the model no longer sees the previous turns.

Christmas mode starts automatically in December. Snow falls across the welcome
screen around a centered Noah banner. Send a prompt and the banner shrinks
to a single greeting in the transcript. To disable Christmas mode, choose **Off**
in `/settings christmas` or run `noah settings set christmas off`. **Auto**
restores the December default; **On** enables it year-round. `/christmas`
still toggles it just for the current session. When the saved setting is Auto,
`NOAH_CHRISTMAS=1` or `0` can override the calendar for one launch.

Snow piles up above the idle composer. Hover over the bank to pack nearby
snow into a ball. Drag it along the bank to grow it, or flick it and let go
to send it rolling. With
`NOAH_MOUSE=0`, snow still falls but the bank is not interactive.

`/pet` shows or hides a small pixel person who stands on the idle composer.
He blinks, wanders about and waves when clicked. The choice is saved; `noah
settings set pet on` does the same. He steps out while a turn runs, while a
preview is pinned, and in panes too short to spare his seven rows.

**Upgrading from x2, mcode or pengu.**

The command is now `noah`, with a `noah-vfs` helper. Update shell aliases and
scripts, and rename any `X2_*`, `MCODE_*` or `PENGU_*` environment variables to
`NOAH_*`.

To keep your logins, settings, and sessions, exit the old harness. Back up its
`x2`, `mcode` or `pengu` directories under `${XDG_CONFIG_HOME:-$HOME/.config}` and
`${XDG_STATE_HOME:-$HOME/.local/state}`, then move them to `noah` in those same
locations. Do not replace an existing `noah` directory. If you use a custom
config directory, point `NOAH_CONFIG_DIR` at it instead. If you installed the
browser extension, run `x2 browser uninstall` (or the `mcode` or `pengu` equivalent)
before moving the data, then run `noah browser install` after upgrading.

The transcript paints a background only behind the lines an edit or write
adds (green) and removes (red), stronger behind the words that changed within
a replaced line; everything else sits on your terminal's. When a narrow row
would clip the change, both lines skip ahead to it. Your prompts keep a rail in the composer's frame colour
down their left edge, which is what makes a turn findable once it has
scrolled away, and everything else leans on its marker: a spinner while
work runs, a check or a red rail when it ends, an `[mailbox]` tag for mail,
and syntax colours in code and commands. In a tool row the verb says what
kind of work it was: cyan looked, orange changed something, green ran it,
and file names are blue. Failure output colours locations blue, errors red,
warnings yellow and passes green, and dims the exit line; a `log` or
`traceback` fence in a reply gets the same. The theme picker's preview is
the other exception, since a scheme should be judged on the terminal it
asks for. Without `COLORTERM=truecolor` colours take the nearest
256-colour entry, and `NO_COLOR` drops the diff backgrounds.

The transcript keeps the conversation in front. Replies render as Markdown
in a gutter across the terminal's width, wrapped by words as they stream, while
reasoning appears only as `thinking…` in the composer footer. A `mermaid` or
`mmd` fence becomes a terminal flowchart when it closes, and `execute` can
carry the same source in its optional `mmd` detail when the branches belong
with that call. Every agent gets told, Muse included, since its
own prompt would otherwise have it hand-draw boxes in a text fence. A `chart` fence becomes a bar chart, described
[below](#bar-charts). An `md` or `markdown` fence renders its contents, with
nested code fences highlighted. Code fences colour keywords, types, strings
and comments for the common languages, from Go, Odin, Zig, Rust and C to
Python, TypeScript, SQL and HTML; `src/tui/languages.zig` has the whole list, and
a new language is one entry there. In Ghostty and Kitty the fence's label is
the language's colour icon, from `src/tui/language_icons.zig`; other terminals
and languages without an icon show the name. A tool call runs
as one live line and settles in place with its outcome; successful output
doesn't enter scrollback, and failures keep their diagnostic tail. A shell
row says what the work was rather than repeating the shell that did it.
Muse Code already sends the model's short label with each Bash result, so
that row settles as `Inspect footer metrics`, while noah's own scripts
and any call without a usable label become actions such as `read
src/tui.zig:2002–2145 · search "metrics" in src · zig build test`. Section
markers, output caps and chatter redirections don't reach the row, an
inline program gives the file it names and its size instead of its body,
and a long batch counts what it left out while keeping the check it ended
with. Changes aren't paraphrased, because the flags are the news: `sed
-i`, `rm -rf` and `git reset --hard` stay exact, a redirection names its
file, and a failed labelled call names its actions too, since a label
alone can't be debugged. Muse only reports the label with the result, so
a Bash row stays generic while it's still running. While a
script runs, each `m.read` shows its file and line range, and each `m.edit`
and `m.write` shows the lines it changed, up to 24 added and 16 removed.
A write longer than 7 lines folds to its first and last three. Hover its
header or fold row and click to open it in place, and click again to close it.
Click a web link in a reply to open it in your default browser. Ctrl-click
also works when the terminal forwards it. Dragging does not open links.
The wheel scrolls recent transcript rows while links and cards stay clickable.
While you’re scrolled up, new output waits without moving the rows you’re
reading. Scroll back to the bottom or type to catch up. Drag to highlight
visible text. Release to copy it in terminals that allow OSC 52 clipboard
writes. The highlight holds the view still until you click, scroll, press
Esc or type. In Ghostty, use Shift-drag for native selection and Shift-wheel
for older terminal scrollback.
`NOAH_MOUSE=0` leaves the mouse alone, and cards stay folded.
Subagents show their edits and writes but not their reads. This is only for
you: the model gets the same results as before, headless tool lines use the
same readable display, and `--json` still carries every full event, exact
command included in the arguments.

Press Ctrl-G at an empty prompt to search commands by name or description,
including plugin commands. Arrows, clicks and the wheel select; Enter inserts
the command without running it. Edit it or press Enter again to submit.
Escape closes the palette. In `/resume` and the main `/settings` lists,
clicking a row selects it without activating it, and the wheel moves the
selection. The wheel scrolls the `/undo` file preview; only plain Enter confirms.

The prompt is a small inline editor. Alt- or Shift-Enter adds a line, the
arrows move within a multiline draft before they reach history, and going
back through history keeps the draft you were typing. Ctrl- and Alt-arrows
move by word, pasted text keeps its line breaks, and a draft taller than the
screen scrolls within the prompt instead of losing its top. The composer
stays editable even while the model or a tool is silent. Press Enter to
steer the current run: your messages go to the model in order with the
next request, after any tool results. Start a prompt with `->` to
queue it instead: the arrow leaves the text, the frame changes color and says
so, and Backspace at the start of the draft turns it off again, leaving the `-` for
the next Backspace. Waiting tasks
are listed above the frame, and each queued task starts its own turn, in order, once the
current run finishes. Esc, Ctrl-C or a failed run drops the queue, and Up recalls
what it held. The composer stays fixed at the bottom
of the terminal, idle and during turns alike, and its footer carries the
spinner: the current phase or command, elapsed time, and the provider's
token rate when reported. Tools and subagents keep their own live rows above
it, and the gap that holds the composer down never reaches scrollback. The top
edge of the frame names the project directory and its git branch. An unsent draft
stays in place when the run ends. Local commands wait until the run finishes,
except `/model`, `/login` and `/settings`, which open over the composer right
away.

While the session is idle, that footer names the connection on the left and
its bottom edge shows how full the context is. Ghostty and
kitty can draw real images, so there the provider's logo, in its own
colours, stands in for its name and the model reads as a name rather than an ID: `claude-opus-5-6`
becomes `Claude Opus 5.6`, and `accounts/fireworks/models/glm-5p3-flash`
becomes `GLM-5.3 Flash`. An ID that doesn't have a plain shape — a snapshot
date, a routing variant, an internal codename — stays exactly as the
provider spelled it. Other terminals, tmux included, and custom endpoints
keep the exact `provider/model`, which `/model` also always shows in its
picker.

Ctrl-V pastes an image from the clipboard, using `wl-paste` on Wayland or
`xclip` on X11. It shows as a small picture icon in your text, and
the model gets the picture along with it. The icon needs a Nerd Font, which
Ghostty has built in. You can paste several, and Backspace
removes one whole. PNG, JPEG, WebP and GIF up to 3.75 MB work, and the
model has to accept images. Copies stay in `~/.local/state/noah/images`
(under `$XDG_STATE_HOME` if set) until you delete them. Your terminal's own
paste shortcut still pastes text.

A reply can show a local file too: `![caption](path)` on its own line draws
PNG, JPEG, GIF, BMP, SVG and CAD models in the transcript, as real pixels in
Ghostty and kitty and as half-block cells elsewhere. STEP, IGES, STL, OBJ,
PLY, OFF, AMF, 3MF and glTF models are drawn from the front right and above,
in their own colours where the file has them; DXF and other flat drawings are
seen straight on. Everything is read natively, so no CAD program is needed.
Models can be up to 64 MB. A file that can't be drawn, DWG and SolidWorks
or other native CAD files included, stays a link.

For an export that changes while the agent works, use `/pin path/to/part.step`
(or have the agent call `m.pin path/to/part.step` in an interactive script).
One fixed image area above the composer follows saves at that path, even
between turns. Only the image changes: updates add no captions, revision
labels or transcript entries. Ghostty and kitty draw real pixels; other
terminals use half-block cells. Pin before exporting if you like. Missing or
incomplete saves leave the last good image in place.
`/unpin` or `m.pin --clear` removes it. A pin follows files visible to this
terminal, not unmerged edits in an isolated subagent workspace. Use ordinary
image Markdown for a snapshot you want in the transcript.

You can also pin a changing PNG, JPEG or BMP, or play a local video with
`/pin demo.mp4` (also WebM, MOV, MKV, AVI, TS, M4V and animated GIF).
For a live feed, type `/pin http://localhost:8080/live.m3u8` with a direct
HTTP(S) media URL, not a web page. Only the slash command accepts URLs;
`m.pin` stays local. Video needs `ffmpeg` on PATH and plays silently at
8 frames per second. Outside tmux, Kitty and Ghostty get 384×192 pixel frames; other
terminals use up to 80×40 half-block pixels, depending on window size.
The final frame stays visible.
Pin again to replay or reconnect, or `/unpin` to stop.

To try it, pin `/pin /tmp/bracket.step` and run
`python3 examples/live-step/revisions.py bracket /tmp/bracket.step` from another
shell. The same demo also accepts `enclosure` and `knob`.

- `/clear` clears the screen without resetting the conversation (Ctrl-L).
- `/handoff [next task]` starts a fresh conversation and immediately
  continues the work. For example, `/handoff test the parser on empty files`
  asks for a summary focused on that task, then sends the task as your next
  prompt. Without a task, noah sends `continue`. The new conversation gets
  the summary and the last request (up to 8 KiB), not raw tool results or
  old turns. The files and working directory stay the same. This costs one
  summary request plus the normal work turn. The original stays in `/resume`;
  if it cannot be saved or the summary fails, noah does not switch.
- `/shake` trims older tool output locally, without a model request. It keeps
  the two newest batches intact. For older results of at least 4 KiB, it
  keeps the beginning and end, marking the gap. Prompts, replies and tool
  calls stay intact. This can invalidate the prompt cache. As with `/compact`,
  noah tries to save the full conversation for `/resume` first.
- `/compact` has the model summarize the older part of the conversation to
  free context. Add what matters most after it, as in
  `/compact keep the API decisions`. The latest request stays word for word,
  unless it exceeds 8 KiB. Small recent turns also stay intact.
- `/compact auto` chooses a method now. With a known context window, the
  same selector runs by default at 80% usage, between turns or mid-turn.
  It tries `/shake` first. If trimming would bring usage to 70% or less,
  no model request is needed. Otherwise it summarizes the original context:
  below 90% it keeps small recent turns, and at 90% or above it uses a
  handoff brief without replaying old turns. Unlike `/handoff`, this does
  not launch a new task. Without a known window, `/compact auto` trims if
  possible and otherwise uses a normal summary.
  Each summary costs one request and a prompt cache miss. A summary can
  lose details, so noah saves the full conversation first and lists it
  in `/resume`. If that save fails,
  noah says so, and an earlier one stays as it was. If the summary fails,
  the conversation stays as it was.
- `/goal TEXT` works toward a goal across as many turns as it takes. When
  the model stops without saying the goal is done or blocked, noah starts
  the next turn. Steer it as usual by typing. Esc or Ctrl-C pauses it right away;
  `/goal pause` waits for the current turn. `/goal resume` or `.` continues,
  `/goal` shows the goal, and `/goal clear` drops it. If the model is blocked
  on you, your next prompt continues the goal. It also pauses after a
  provider error, two turns without a tool call, or 50 turns. The model
  normally judges completion itself, but an unresolved failed `m.verify`
  pauses a completion claim. Rerun the same label to resolve it.
- `/goal --verify TEXT` also requires at least one fresh passing `m.verify`
  from the parent after the last observed edit. `/eval` or `./eval` shows the
  current checks or the last completed local checks until the next goal or
  reset. Neither command requests another model turn. Up to 32 distinct labels
  are tracked per goal; exceeding that pauses completion. Direct `true`, `:`,
  `echo` and `printf` are not evidence. This checks execution, not whether
  the command tests the right behavior. For a single explicit file objective
  such as `/goal --verify Create result.txt`, Noah also checks the requested
  transition and compares file contents at verification and completion. Run
  `m.verify file test -s result.txt` from the project root, passing the path
  as a separate argument. This uses the same simple relative regular file
  limits as evidence mode below. Other raw shell edits can go undetected.
  Use evidence mode below for per-requirement review instead.
- `/goal --review TEXT` opts into a local second opinion on completion.
  For example, `/goal --review Search returns relevant matches; empty queries show no results`.
  Separate up to eight requirements with semicolons or newlines. Noah requires
  a fresh `m.verify goalN` per requirement and settles direct file checks
  locally as in evidence mode below. Missing, failed, stale and trivial checks
  pause before model review. For other checks, one loopback Laya request asks
  whether each command exercises the requested behavior and whether the report
  accounts for it. Both scores must reach 0.7; this threshold is experimental.
  `/eval` shows the first weak check or report gap; `/goal resume` continues.
  The reviewer receives the criteria, shell-expanded commands and final report,
  not stdout, source code or chat history. Keep secrets out of those fields.
  A missing reviewer, timeout, oversized input or incomplete response pauses
  the goal. A passing review is not independent execution of the tests.
- `/verify [TEXT]` requests a single verification turn in this conversation.
  Without text it checks the current goal or most recent task. It requests
  non-destructive checks, not fixes, and shows observed `m.verify` results
  separately from the model’s report. It does not resume or complete a paused
  goal. This is an instruction to the model, not a read-only sandbox.
- `NOAH_GOAL_REVIEW=1` selects report-only review instead of the default local
  policy (an explicit `--verify` still requires a check). A proposed
  `GOAL: DONE` in `/goal` sends the original objective and final report to
  the configured decision model (which may be remote). It asks about missing
  work and coverage in one request. A disputed claim, unavailable model,
  timeout (2 seconds), or oversized/truncated input pauses the goal instead
  of clearing it. Use `/goal resume` to continue or `/goal clear` to drop it.
  This experimental check can miss omissions: it reads claims, not files or
  tool results. It does not review ordinary chat or `/autoresearch`.
  `/new` starts without a goal. `/reload` drops ordinary goals; Up recalls them.
- `NOAH_GOAL_REVIEW=evidence` tracks an objective in interactive chat.
  For direct English requests like `Please create alpha.txt and write beta.txt`,
  local rules extract up to eight criteria from a prompt of at most 4096 bytes.
  There is no classification request or automatic next turn. Follow-ups carry
  the original criteria until completion or `/goal clear`; `/goal pause` stops
  attaching them. `/goal resume` or `.` explicitly starts the goal loop.
  The heuristic can miss requests or split a phrase incorrectly. Set an
  explicit `/goal` to replace the scope or when the prompt exceeds the limits.
  Direct `m.agent` children receive the criteria as context (up to 2 KiB,
  including when using another provider), never the authority to complete them.
  The parent must run its own checks.
  Separate up to eight requirements with semicolons or newlines, e.g.
  `/goal Verify registry creation; verify merge conflict detection`.
  The agent gets stable labels `goal1`, `goal2`, etc. `/goal` shows the
  latest check status for each. `m.verify goal1 COMMAND ...` must exit zero;
  later observed edits (`m.edit`, `m.write`) or failed tool calls invalidate
  prior passes. Missing checks pause completion without a model call.
  For a direct file instruction such as `Update README.md` or `Delete old.txt`,
  noah compares the original file, its state at check exit, and its current
  contents. Only simple relative regular files up to 16 MiB are supported;
  symlinks are not followed. A matching `test -s`, `test -f`, `test -e` or
  negated deletion check can be settled locally. Other checks use one batched
  Laya request to judge relevance, not to establish that the command ran.
  This sends criteria and shell-expanded check arguments, not stdout or the
  final report. Keep secrets out of arguments. Requires a loopback HTTP Laya
  endpoint; unavailable or truncated reviews pause. Checks survive pause and
  context compaction. An unfinished evidence goal follows its conversation
  through `/reload`, `/resume` and `noah --continue`, even if the new shell
  lacks the flag. It reopens paused, with old passes marked stale. Run `/goal`
  to inspect it, `/goal resume` to recheck, or `/goal clear` to discard it.
  Goal metadata stores the objective, statuses and file baseline hashes, not expanded arguments;
  the normal chat history can still contain commands and their output.
  Shell reports are not tamper-proof:
  raw shell writes may go unnoticed and a passing command may test too little.
- `/autoresearch TEXT` improves something you can measure, such as
  `/autoresearch make the parser benchmark faster without breaking the tests`.
  The model picks a metric and measures a baseline, then tries one idea at a
  time, keeping only changes that beat the noise and pass the checks. It's told
  to work on an `autoresearch/` branch in its own git worktree, and to log
  every result, failures included, in `autoresearch.md` there. It runs on the
  `/goal` loop, so steering, `pause`, `resume`, `clear`, Esc and the
  50-turn pause work the same, and only one of the two can be active. Without a target
  or limit in TEXT it keeps experimenting until it pauses. These rules are
  instructions to the model, not a sandbox, and every turn uses tokens.
- `/wpm` shows the reply speed. Set it for this session with `/wpm 180`
  (30–600 words per minute), or use `/wpm 0` for instant output. Set
  `NOAH_WPM` to change the startup default of 180. Interactive replies
  pause at punctuation and catch up on long bursts. Tools and piped output
  do not wait for playback.
- `/model` opens the model picker itself, for the model noah starts on.
  Every signed-in provider sits under its own heading, typing filters, and
  Tab reaches the model roles. The highlighted model's thinking levels sit
  under the list, and Shift-Tab cycles them. `/model roles` starts at that list, and
  `/model review` starts at that role's picker.
- `/usage` shows what fills the current context, then recorded token use,
  including responses from the current session.
- `/login` picks a provider to sign in to, and `/login claude` goes straight
  to that provider's sign-in. Type to search the list; Ctrl-L there signs in
  again. Both use the same panel as `/settings`. If a saved
  sign-in has expired or been revoked, noah still opens and says so; sign
  in with `/login` and the session connects right away. The highlighted
  provider's logo shows beside the list and its sign-in when the panel is
  wide enough.
- `/settings` opens a panel over the composer, even while noah is
  working. It contains provider logins, the decision model, themes, and
  switches for token stats and notifications, and typing searches those settings. Models and
  roles live in `/model` instead. Choosing the default model there moves
  this session to it, mid-turn from the next prompt, and keeps the
  conversation. A model on a different API (say Anthropic to OpenAI), or a
  move to or from Muse Code or Antigravity, can't read it, so that one
  starts with `/new`.
- `/resume` lists the other conversations saved from this directory, and
  Enter reopens one with its model and your prompts. Type to filter by title,
  use ↑/↓ or Page Up/Down to choose, and Ctrl-U to clear the filter. `noah --continue` (`-c`)
  reopens the latest from the shell, skipping any that another terminal has
  open. noah saves after each turn, so closing the terminal midway loses
  only the turn that was running. The transcript isn't redrawn. Evidence goals
  come back paused; ordinary goals and task panels do not. Sessions live in
  `~/.local/state/noah/sessions` (under `$XDG_STATE_HOME` if set), including
  whatever the model read. Ones untouched for 30 days are deleted. Turning
  tracing off, with `NOAH_TRACE=0` or in settings, also stops saving. After an
  update that changes the format, older ones aren't offered.
- `/undo` puts files back as they were before the last turn that changed any,
  however it changed them: edits, `sed -i`, `rm`, or a subagent writing to
  this working tree. It lists
  what it will revert first; Enter goes ahead and Esc cancels. Typing it
  again goes back another turn. A file changed since that turn, by you or
  another program, is left alone and named, and each one is checked again
  as it's taken out. Also left alone is anything new in a folder noah
  couldn't read before the turn, and any file older than the turn's first
  tool call, unless it's one noah had a copy of that is going back under its
  old name. That can be one you saved meanwhile or an ignored one the turn
  moved, but also one it unpacked with its old date. `/undo` can't tell who
  changed a file after that first call or, with Muse Code, which runs its own
  tools, after your prompt went out, so look at the list. A renamed file goes
  only once its old name is back.

  Before a file is replaced or removed, it moves to a private backup in
  `~/.local/state/noah/undo-backup`, with the same path as in the
  repository; `/undo` says where. What couldn't be put back is there too.
  `.noah-undo.txt` in each backup lists the modes files had. Without a
  backup, a file isn't touched. Backups are deleted after 30 days. If noah
  is killed right in between, a file can be left named `.noah-undo-` and
  some digits beside the original.

  If some files can't be put back, you can try once more before `/undo` moves
  on to the turn before. The next prompt tells the model what was undone. A
  `!command` you ran between turns isn't part of one, so it stays.

  Work that doesn't land in this tree during a turn isn't covered. A subagent
  in a workspace of its own changes nothing here until its edits are merged,
  and undoing a merge leaves the workspace as it was. What an async subagent
  or a background job writes between turns belongs to no turn and stays; what
  it writes during a later one counts as that turn's. `/undo` also marks a
  goal's passed evidence as stale, since it was gathered on the files before.
- `/diff` shows everything that changed since the session started, whoever
  changed it, without asking the model.

  Both cover the whole git repository, tracked and untracked files alike, and
  work only inside one. Ignored files, submodules and nested repositories are
  left out, as are files over 10 MB that git doesn't have yet (100 MB for ones
  it does); `/undo` names a skipped file that changed. Contents, the
  executable bit and symlinks come back exactly, but other permissions, empty
  folders and git's own state, such as commits, don't. noah keeps its copies
  in `~/.local/state/noah/undo` (under `$XDG_STATE_HOME` if set), never in
  your `.git`, and deletes them when the session ends. If it was killed, the
  next session in a repository does. `/reload` starts over, so earlier turns
  can't be undone after it, and `/diff` begins from there.
- `/reload` restarts into the noah binary now on disk, in the same terminal
  and with the conversation, its model, and your prompt history intact. When
  working on noah itself, run `!zig build --release=small`, then `/reload`.
  The system prompt, tools and `AGENTS.md` are read fresh, so the next
  request misses the provider's prompt cache once. If the new build doesn't
  start, the running session stays as it was. The task panel isn't carried.
- `/exit` or `/quit` closes noah. Esc or Ctrl-C stops the current turn;
  double Ctrl-C also exits.

Two shortcuts work without a slash:

- `.` on its own continues the conversation. If the last prompt failed
  before any reply, it sends that prompt again.
- `!command` runs in Bash without a model turn. Its output appears in the
  transcript and joins the conversation, so your next prompt can refer to
  it. There's no timeout; Esc or Ctrl-C cancels it. Each command starts in noah's
  directory with no stdin, so `cd` doesn't persist and full-screen programs
  won't work.

Typed during a turn, both wait until it finishes.

All commands accept either `/` or `./` and run locally. A mistyped name
such as `/comamnd` gets a local error instead of costing a model turn.
Paths such as `/tmp/file` or `./README.md`, multiline prompts, and prompts
passed on the command line or piped in are still sent to the model as written.

## Providers

    noah login                # pick from the list
    noah login claude         # browser sign-in, --manual to paste a code
    noah login copilot        # GitHub device code
    noah providers            # what's signed in, what's selected
    noah models groq          # ask the endpoint what it offers
    noah --provider chatgpt -m gpt-6.2-sol

`noah providers` lists all 38 providers, their sign-in methods and key
environment variables. `noah login` accepts a provider number or ID and
makes that provider the default, settings included.

- **Account sign-in:** `claude`, `chatgpt`, `copilot`, `openrouter`.
  OpenRouter also accepts an API key.
- **API key:** `anthropic`, `openai`, `google`, `xai`, `deepseek`, `mistral`,
  `groq`, `cerebras`, `together`, `fireworks`, `nvidia`, `huggingface`,
  `moonshot`, `zai`, `baseten`, `deepinfra`, `inception`, `minimax`,
  `nebius`, `novita`, `ollama-cloud`, `ovhcloud`, `sambanova`, `scaleway`,
  `siliconflow`, `venice`, `vercel`, `muse`, `stepfun`, `stepfun-plan`. Enter a key at the hidden prompt or
  set the variable shown by `noah providers`.
- **Local:** `ollama`, `lmstudio`, `llamacpp`. `/model` lists the
  models the server actually has. For a server that requires a bearer
  token, use `noah login <provider> --api-key-env VAR` or `--api-key -`.

`muse-code` uses a Muse Code subscription through the installed `muse`
command, because Meta only honors the plan inside its own client. That
client does the work with its own tools, prompt, permissions and session, so
noah's tools, `m.agent` and `--no-tools` don't apply, and a message sent
mid-turn waits for the turn to end. `noah login muse-code` uses the sign-in
`muse` already has, or starts one.

`antigravity` works the same way for a Google Antigravity plan, through the
installed and unmodified `agy` command. A session keeps one `agy acp` process
open and talks to it over the Agent Client Protocol. When agy wants to run or
change something its own settings don't already allow, noah shows the request
with Deny selected, so Enter alone never approves. `-p`, `--json` and
subagents use agy's headless mode instead, where agy refuses whatever would
need approval; add rules under `permissions.allow` in agy's settings for
those. `noah login antigravity` uses the sign-in `agy` already has, or
starts one, and `noah models antigravity` lists each model once, since
`--thinking` picks the level. `/model` offers the same list with each
model's levels, and moving between them keeps the conversation. `/usage`
shows agy's own count of the context and what's left of the plan; Gemini
models and the others have separate limits, and a role set to `auto` treats
them that way.

[Google's terms](https://antigravity.google/terms), as read in December 2026,
permit wrapping the unmodified harness in another interface over ACP, headless
mode, and calling it as a subagent. They forbid using Antigravity credentials
outside agy, bypassing agy, using it as a raw model behind another agent loop,
and sharing an account. So agy runs its own loop, tools and prompt; noah
never reads its credentials, never passes `--dangerously-skip-permissions`,
and doesn't offer `--no-tools` or `--serve` with it. For Gemini models with
noah's own tools, use `google` with an API key.

`muse` reaches the same models with noah's own tools, through Meta's
pay-as-you-go Model API and a key from dev.meta.ai.

`stepfun` is StepFun's pay-as-you-go API and `stepfun-plan` its Step Plan
subscription. They use the international site; an account from the China
site needs its own endpoint, which the sign-in remembers:

    noah login stepfun --base-url https://api.stepfun.com/v1
    noah login stepfun-plan --base-url https://api.stepfun.com/step_plan/v1

Every hosted provider has a default model. For example, after
`noah login nvidia`, run `noah` to use `qwen/qwen4-35b-a3b`.
`--model` overrides `NOAH_MODEL`, then the model in settings, then the
model saved by `noah login <provider> --model NAME`, then the provider
default.

Underneath there are three wire protocols — Anthropic Messages, OpenAI
Responses and chat completions — so subscriptions run tools properly
rather than through a compatibility shim. Credentials live in
`~/.config/noah/auth.json` at 0600, written atomically, and keys never
travel in argv. A custom `--base-url` never receives a catalog
credential, though `login <provider> --base-url` can point a saved key at
your own gateway on purpose.

### Inference modes

    noah modes                       # what each provider offers
    noah --mode flex -p "..."        # one run; NOAH_MODE does the same
    noah settings set mode flex      # saved for the current provider
    /mode priority                    # this session, keeping the conversation

`flex` and `spot` trade speed or availability for price or higher limits.
`priority`, `fast` and `ultrafast` usually cost more. `standard` asks for
ordinary capacity where a provider has a name for it, `auto` lets the
provider choose, and `none`, the default, sends nothing. noah translates
these to each provider's request: a `service_tier` value, Anthropic's
`speed`, Vercel's gateway option, or a separate model ID on Fireworks,
Together, Moonshot, Baseten, MiniMax, Nebius, Novita and Hugging Face.

A mode the provider doesn't offer is an error before any request. Whether
your model and plan include it is the provider's call, and noah doesn't
keep a list of models; a refusal names the mode and any swapped model ID.
Flex requests can queue for minutes, so give scripts with subagents a longer
timeout. If the reply names a different tier, noah says so
once. Exhausted capacity is retried in the same mode and never moved to a
dearer one. Subagents and `/reload` keep the mode; switching provider clears
a saved one. A mode that changes the model ID starts a new prompt cache.
Batch APIs aren't modes here, since an agent needs each reply to continue.

### Thinking

Shift-Tab in the composer cycles how hard the model thinks, without
touching your draft, and the footer always shows where it landed:
`claude/claude-sonnet-4-6 · high`. Alt-T does the same and Alt-Shift-T goes
back, which matters while a completion menu is up, because then Shift-Tab
still moves the choice. `/thinking` says what this model offers, and
`/thinking xhigh` sets it by name.

    noah thinking                    # what each provider's default model takes
    noah --thinking xhigh -p "..."   # one run; NOAH_THINKING does the same
    noah settings set thinking high  # saved for the current model
    m.agent --thinking low '...'      # one subagent, whatever its role says

The levels follow the provider *and* the model, gaps and all. Claude 4.6
has `max` and no `xhigh`, GLM-5.3 and Kimi K3 can't turn thinking off,
Mercury starts at `instant`, Novita only switches it on or off, and
OVHcloud and LM Studio document no control at all. Where a catalog
publishes a model's levels — Anthropic, ChatGPT, Copilot, DeepSeek,
Mistral, OpenRouter, Hugging Face, Vercel and Venice do — the published
set wins over noah's table, in `/model` and in the session, so a model
that gains a level overnight offers it that morning. A level a model
doesn't have is an error before any request, and it lists the ones it does.

`auto`, the default, sends nothing, and that isn't always a middle
setting: Claude 4.6 and Mistral Small don't think at all without a field,
while GLM, Kimi and MiniMax default to their top level. Underneath, noah
sends each provider its own form — adaptive thinking plus effort on
Anthropic, `reasoning.effort` on Responses, a toggle on Novita, a token
budget on SiliconFlow, Muse Code's own `--reasoning-effort`, agy's `--effort` — and it
carries the reasoning back where the provider wants it. That last part is
what keeps a tool loop thinking instead of starting over at every call:
Claude's signed blocks, Responses' encrypted items, DeepSeek's
`reasoning_content` (which it demands), Mistral's thinking chunks and
Gemini's thought signatures all return in their own shape, and they leave
the conversation when you switch provider, since only whoever produced
them can read them.

In `/model`, the highlighted model's levels sit under the list, Shift-Tab
cycles them, and Enter saves the level beside the model. Each role has a
Thinking row too, so `review` can think at `max` while `scout` stays low.
A level chosen mid-turn waits for the next turn, because a tool loop's
history is signed against the thinking that produced it. Subagents keep
their parent's level unless a role or `--thinking` gives them their own,
auto roles get theirs per run, and `/reload` carries it. Usage rows split
by level, so `noah usage` shows what `xhigh` actually costs you. ChatGPT's
`ultra` isn't offered, since it's a delegation mode in OpenAI's own client
rather than a depth; Muse Code's is real, so it's there.

### Rate limits

A request refused with HTTP 408, 429, 498, 503 or 529 is sent again, up to five times.
noah waits as long as `Retry-After` asks, or backs off from one second,
doubling each time; a little jitter keeps parallel subagents from returning
together. The composer footer counts down, headless runs say so on stderr, and
Esc or Ctrl-C cancels the wait. It gives up at once when the total wait would pass two
minutes or OpenAI reports an exhausted quota. A reply that has started
streaming is never resent. A subagent's waits still count against its script's
timeout. `NOAH_RETRIES` changes the limit, and `0` turns retries off.

### Output limits

Providers differ in what they call the output cap and in what they do
without one: Groq's default is 1024 tokens and Fireworks' is 2048, too short
for a large script. `src/provider/limits.zig` has a row for each provider with the
field name it takes and whether noah sends a cap from the start:

- Claude models get their documented maximum. Other models on an Anthropic
  endpoint get 16384.
- Groq, Fireworks, NVIDIA, Baseten, Inception, Novita and SiliconFlow get
  32768, because their own default is short, varies or isn't dependable.
- The rest keep the provider's default, so a cap doesn't narrow routing or
  use up a rate limit without need.

If a reply is cut off below 65536 tokens, later requests ask for 65536. If
the endpoint refuses a cap noah chose, noah steps it down or drops it and
sends the request again. `--max-tokens N` turns all of this off and sends
`N`. ChatGPT sign-ins accept no cap, so the flag only prints a warning there.

## Folder trust

The first time you open an interactive session in a folder, noah shows
its path in a trust dialog. Use ↑/↓ to select **Trust and remember**
and press Enter to continue. **Exit** is selected by default, and Esc
always closes noah. Only approve folders you trust: project
instructions can influence the model, and commands run without a sandbox.

Approval is saved in your user `settings.json` for that exact resolved
path, not its subfolders. Run `noah settings trust list` to see trusted
folders. From a folder, run `noah settings trust remove` to ask again
next time, or `noah settings trust add` to approve it in advance.
Non-interactive runs (including `-p`, `--json` and pipes) do not check
folder trust. Only run them in folders you trust.

Approving a folder says nothing about the ones above it. An `AGENTS.md`
between the repository root and the folder you're in is used only if its own
folder is trusted too. Otherwise noah doesn't open it, and names it when it
starts. This holds for non-interactive runs and subagents as well. To use the
repository's instructions from its subfolders, run
`noah settings trust add` at its root.

## Settings

At the chat prompt, `/model` opens straight on the picker for `default`,
the model noah starts on, and `/settings` covers everything else. The
picker lists every signed-in provider and any custom endpoint together,
each under its own heading in All, so switching providers is picking a
model rather than going back through login. `←→` moves between All and one
provider whenever there's more than one, typing filters by words in any
order, and Tab switches to the model roles and back without losing the
catalog or the filter. The subtitle keeps the exact saved
`provider/model`, plus this session's exact model when a flag or an env
var put it somewhere else. You never have to know or enter a model ID.
The list opens at once and fills in as each provider answers; you can
filter and choose while the rest are loading.

`/settings` has nine rows: provider login, decision model, theme, isolation,
token stats, notifications, Christmas mode, compaction, and skills. Typing searches those settings by name, by the words kept for
them, and by what they currently say, so `decider`, `api key`, `token` and
a theme's own name all land on the right row. Arrows and Tab move through
the matches, Enter opens one, Esc clears a query before a second Esc
closes, and the panel keeps its height while the list shrinks. Enter on a
provider signs in when needed — account sign-in, a hidden API key, or a
local server — then fetches that provider's catalog as a shortcut to
default. `L` signs in to a provider again, and Esc steps back without
changing the model. Login and catalog requests don't block a running
turn, whose output keeps landing above the panel.

Open **Compaction** with `./settings compaction` or search for `context`
in `/settings`. Choose a method with ↑/↓ and press Enter to save. At 80%
of a known context window, `auto` (default) chooses a method, `shake` only
trims old tool output, `compact` summarizes with recent turns, and `handoff`
uses a brief without recent turns. `off` disables background cleanup. With
`shake` or `off`, the window can fill up. Manual commands still work.
The choice applies at the next context check and persists across sessions.
From a shell, use `noah settings set compaction auto`.

**Skills** (`/settings skills`) chooses which [skills](#skills) the model hears
about: `project` (default), `all` to add your personal ones, or `off`. A change
applies from the next conversation.

The Theme row (or `/settings theme`) lists Terminal, Catppuccin Mocha,
Dracula, Tokyo Night, Nord, Rosé Pine, Gruvbox Dark, One Dark, Solarized
Dark, Catppuccin Latte, and Solarized Light. Arrows preview a scheme on the
session itself, so the transcript above the panel changes as you cycle the
list, alongside the panel and a sample transcript beside it. Nothing is saved
while you look: Enter keeps the scheme, Esc brings the saved colours back right
away, and closing the panel lets the transcript take the freed rows again.
Older scrollback keeps the colours it was printed with, since that belongs to
the terminal. Terminal is the default and leaves the colours to your terminal,
as before.

A theme is a palette rather than a coat of paint, so the composer, syntax,
links, diffs, usage charts, and the rail beside your prompts all move
together, while the transcript keeps your terminal's own background.
That's why the two light schemes want a light terminal, and why provider
logos and diagrams keep their own colours. `noah settings set theme dracula`
does the same from the shell, `terminal` hands the colours back, and headless
text and JSON don't change by a byte.

File headers such as `Edit src/ui/output.zig  +1 -1` show the model
request's usage on the right when there is room: `↑` input tokens, `↓`
output tokens and tok/s. File headers from the same request share its
usage; they are not separate charges. The footer under the composer
shows the total across completed requests for the current turn. Its
rate is timed output divided by the combined model request time,
including the wait for the first token, not time spent running tools.
The composer's bottom edge fills up as the context does, heavy
dashes in the frame's colour with the thin ones showing what's left, and
no label on it. That size comes from the last reported input count,
scaled by how the conversation has grown since — the same total `/usage`
splits by source, without parsing the request back to get it. The model's
limit is looked up in the background after the first reply, once per
connection, so a session that never sends a prompt never asks for it and
the fill may appear a prompt after a very short first turn. If the
provider lists no limit, the edge stays bare rather than guessing. Task
progress shares that edge in cyan, and the end of the context fill stays
as a tick in the frame's colour, so a list two thirds done doesn't hide a
context a third full. Open **Token stats** in `/settings` to toggle
input, output, rate, file headers, the composer total, or the context
meter independently. The master switch hides all of them without losing
your choices. They're on by default and only appear in interactive chat.
From the shell, use `noah settings set stats off` for the master switch,
or `noah settings set stats-rate off` to hide just the rate.

If you've switched to another window, noah sends a desktop notification
when at least ten seconds of work ends, or as soon as a script asks you a
question: `noah: finished in 2m 10s`, with the project directory's name. A
`/goal`, an `/autoresearch` or a run of queued prompts sends one, at its end,
and work you stop yourself sends none. It goes through the terminal, so it
works over SSH, and it needs a terminal that reports focus; without that
noah stays quiet. kitty, Ghostty, WezTerm, iTerm2, Warp, foot and urxvt get a
notification, and other terminals also get a bell. In tmux, `set -g
focus-events on` is required, `set -g allow-passthrough on` lets the
notification through, and otherwise you get tmux's bell. Enter on the
Notifications row or `noah settings set notify off` turns them off. They're on
by default and exist only in the interactive session.

While subagents run, each row shows how full its context is, such as
`ctx 17%`, as of its latest reply. If the provider doesn't list the model's
limit, the row shows tokens instead (`ctx 34k`). Chat endpoints report this
only while tracing is on, and terminals under 54 columns leave it out.

In the shell, `noah settings` shows the effective defaults and where
each one came from:

    noah settings
    noah settings set provider groq
    noah settings set model openai/gpt-oss-120b
    noah settings get model
    noah settings unset model
    noah settings set trace off

The keys are `provider`, `model`, `base-url`, `protocol` (`chat`,
`anthropic`, or `responses`, for a custom endpoint), `mode`, `thinking`, `trace` (`on`
or `off`), `stats` (`on` or `off`), `notify` (`on` or `off`), `isolation`, `skills` (`project`, `all`, or `off`), `compaction`, `theme`, and `christmas` (`auto`, `on`, or `off`). A catalog provider and a custom endpoint are one choice, and
the model belongs to that choice: switching provider or endpoint
clears a model saved for the old one instead of sending a Claude model
to Groq. Signing in moves the saved selection the same way, and
signing out clears a selection that named that provider. A saved
endpoint still never receives a catalog credential; its key, when it
needs one, comes from `NOAH_API_KEY`.

Flags win over settings, and so do `NOAH_PROVIDER`, `NOAH_MODEL`,
`NOAH_BASE_URL`, `NOAH_MODE`, `NOAH_THINKING`, `NOAH_SKILLS` and `NOAH_TRACE`, each for a single run. Choosing a
provider or endpoint for one run inherits nothing saved, model
included, which is also why subagents keep their parent's exact
provider and model unless a role says otherwise.
`noah models` without a provider and the marker in `noah providers`
follow the same selection as a normal run.

### Model roles

`default` is what noah starts on. Each other role names a model for one
kind of delegated work, so a subagent can run on something cheaper or
stronger than its parent. Four come with noah, each
with instructions and an automatically picked model: `task` for small edits,
`designer` for user interfaces, `review` for finding bugs, and `scout` for
finding things in the code. Saving a role under the same name replaces one,
`role unset` turns it off, and `role reset` brings the original back.

    noah settings role set fast MODEL --description "simple lookups"
    noah settings role set review MODEL --provider claude --description "reviewing diffs" \
        --prompt "Report only real bugs, with file and line."
    noah settings role                  # list them, default first
    noah settings role unset fast

Default isn't stored beside those roles, and `role set default` says so.
The `provider` or `base-url`, `model`, `mode` and `thinking` keys above are default,
because startup has to move them as one choice; a second copy could send
a model to an endpoint it doesn't belong to. Naming it in
`m.agent --role default` works and changes nothing, since a subagent
without a role already keeps its parent's exact selection.

In a session, Tab in `/model` does the same, as do `/model roles` and the
old `/settings roles` address. Default comes first and edits only its
model, thinking and mode, since delegation text and removal don't apply to it. Add another role by giving it a name
and saying what it's for, then change its model, instructions, thinking or mode, or
remove it. Every role gets the same model picker, which lists every
signed-in provider's catalog together: `←→` switches provider, typing
filters by words in any order, and the names of roles already using a
model show beside it. Default has no `auto`, though. Auto picks delegated
work and falls back to the parent when nothing suits, so it can't be the
model noah itself starts on. Choosing `auto` for another role on a
provider's tab keeps the pick to that provider. A default change applies
to the next start, while other changes apply to the next subagent; the
model hears about new roles in the next conversation, or right away if
this one hasn't started.

Leave the model out and noah picks one from what the role says it is:

    noah settings role set task --prompt "Small, well-specified edits. Be quick."

noah first judges whether the work is light or needs careful reasoning. A
local Laya decides that from the role's description (or its prompt) when
`laya-serve` is up, and a word list does when it isn't or Laya is unsure. Then it ranks every
model your signed-in providers list by name: size words such as Haiku, Flash
or Opus, parameter counts and version numbers. Light work gets a small model
and the rest a large one, on your current provider when it has one that fits.
No language model is asked, so picking costs no tokens. A name noah doesn't
know counts as medium-sized.

A ranking is kept for a day when Laya judged it and an hour when the word
list did, or until the role or your providers change. Every launch then takes
the best one whose plan is under 80% used. Only Claude and ChatGPT
subscriptions report that; other providers always count as having room.
`noah watch` shows how it was picked. If no listed model suits, the subagent
runs on its parent's model, and its row says so.
`--provider` limits the choice to that provider.

`--prompt` adds your own instructions, up to 16 KB, to the system prompt of
subagents in that role; for a longer one, pass `--prompt "$(cat review.md)"`.
Setting a role again replaces all of it, prompt included. A subagent
shows as `Subagent (Review)`, the role in its own colour, then the provider's
logo where the terminal can draw one, and the model. The start of its task is
on the line below.

The system prompt lists your roles with their descriptions, and the model
picks one with `m.agent --role review`. Without `--role` a subagent keeps
its parent's provider, model, mode and thinking. A role without `--provider` runs on
its parent's endpoint, so its model has to exist there; one with a provider
uses that provider's own sign-in. A role uses its own `--mode` and `--thinking` or neither, never
its parent's. Subagents started by a role's subagent stay on that role's
model unless they name another. An unknown role fails before any request.
To try a model once without saving a role, ask for it: the model runs
`m.agent --provider chatgpt --model NAME`, and several in one `m.parallel`
compare providers on the same task. `--model` alone stays on the current
provider, or the role's when combined with `--role`, which keeps the role's
instructions. `m.agent --thinking LEVEL` sets one subagent's level over any of that, which is also how an auto role gets one, since a saved level needs a model of its own.
New roles reach the prompt the next time noah starts. With every other
role turned off, the prompt doesn't mention them.

### Watching it happen

    noah watch            # opens a page in your browser; --no-open prints the address

The page shows each subagent as it runs: how its role was judged, the ranked
models and which was picked, then its commands and result. It also lists every
`m.decide` answer with its probabilities. Leave it running and use noah in
another terminal; it sees every session that shares its state directory,
from the moment it starts. It listens on this machine only, at an address with a
random token, and keeps everything in memory.

### Decision models

Decision ("System One") models such as Laya and Jev answer a typed question
with a pick and its probability instead of prose. By default (`auto`) noah
uses a local Laya whenever `laya-serve` answers on localhost:8000, to judge
model roles and to give scripts `m.decide`, so the model can sort or branch
without spending a turn on it. Without one, roles fall back to the word list
and `m.decide` isn't offered. You can also name one, or use `off`:

    noah settings set decider laya                          # Laya, even if it isn't up yet
    noah settings set decider typesafe                      # TYPESAFE_API_KEY
    noah settings set decider openrouter/typesafe/jev-1.16  # your OpenRouter sign-in
    noah settings set decider http://host:9000/v1#MODEL     # any /v1/systemone server

    kind=$(m.decide --min 0.8 'What failed?' build='compile error' test='failing test' <<<"$out")

Without options it answers yes or no; `--score` rates against ordered levels.
It fails when the answer isn't one of the options or is less sure than
`--min`. `LAYA_API_BASE` and `LAYA_API_KEY` move or unlock the Laya server,
and `NOAH_DECIDER_API_KEY` is the key for a URL. The text you ask about goes
to that service. Laya reads about 512 tokens and noah says when it cut the
rest. For roles it only judges the kind of work: Laya judges text well but
doesn't know one model name from another.

Settings live in `settings.json` beside the credential file, at 0600.
Keys never go in that file or in argv: the panel sends a hidden key
straight to the existing login command over stdin. Writes are
locked and atomic, unknown keys survive them, and a malformed file
produces an error naming the problem rather than getting overwritten.

## Bar charts

A `chart` fence in a reply draws as horizontal bars. The model is told to use
one when you ask for metric results or it compares measurements, and
`/autoresearch` asks for one with the results so far after each kept change:

````
```chart
title: Parse time
unit: ms
better: lower
baseline: 142.0 ±3.1
simd scan: 98.2 ±1.5 kept
arena reuse: 141.0 dropped
```
````

Each bar is `label: value`, with an optional `±noise` and a short note.
`title:`, `unit:` and `better:` are optional. With `better:`, the first bar is
the baseline and the others show their change from it: green for better, red
for worse, dim when the change is within the larger of the two noises. Bars
start at zero, a chart holds up to 40, and all share one unit. Narrow
terminals drop the notes, then the changes. A chart that still
doesn't fit, or doesn't parse, stays as source. Headless output keeps the
source too.

## Two tools, and where the turns go

The model sees `execute` and `search`. `execute` runs one Bash script with
the native file tools inlined as `m.read`, `m.write` and `m.edit`, beside
ordinary commands, so a batch of work doesn't cost a round trip per call.
The prompt carries their signatures and nothing heavier, which is usually
enough to write the script straight away. When it isn't, `search` ranks the
same catalog by name and by meaning — "fix a typo" finds `edit` — and
returns the usage, an example and the argument schema that the prompt left
out. At four native tools that isn't a smaller prompt yet. It's a prompt
that grows by a signature instead of a schema when a capability arrives,
and a history that holds the output the script chose to print rather than
every intermediate result.

For line-based changes, run `m.read --hash PATH [OFFSET [LIMIT]]` and copy
its `LINE#hhhh` anchors into `m.patch`. For example, using illustrative hashes:

```bash
m.read --hash src/config.zig 42 2
m.patch src/config.zig <<'PATCH'
@ 42#a3f1,43#0e2b
const timeout = 60;
PATCH
```

A bare anchor replaces one line; list consecutive anchors separated by
commas to replace a block. Prefix with `-` to delete (`@ -42#a3f1`), or
use `@ +42#a3f1` to insert after a line (`@ +0` prepends). Copy every
changed line's anchor. The patch validates all hunks before writing;
stale anchors fail with fresh context. These short fingerprints are an
optimistic check, not a lock. Plain `m.read` and exact-text `m.edit` still work.

Familiar commands don't get new names. `execute` loads only the fast paths
mentioned by the script. Simple navigation like `cd src && ls` and literal
pipelines like `grep -n needle data | head -1` skip parsing the agent and
scheduling helpers. Bash still performs `cd` and `pwd` in process so
`CDPATH`, symlinks and `cd -` work normally.

For literal file inspections, one supervised Zig child can run up to eight
newline-separated pipelines of up to four commands each. Stages exchange
bytes in memory. In `grep -n needle file | head -20`, a simple literal scan
stops after twenty matching lines. A miss still sets the pipeline status,
even when a subsequent `wc -l` prints zero. The parent keeps its normal
output limit, cancellation and timeout handling.

The child checks the environment and command resolution. If a stage
declines or the 128 KiB staging limit is exceeded, it discards the pending
output and replaces itself with the original Bash invocation. Expansions,
redirections and stateful commands stay with Bash from the start.

- `basename` and `dirname` handle common single paths without a subprocess.
- `ls` handles one directory with `-1`, `-a` or `-A` and bytewise sorting
  (C, POSIX or C.UTF-8). Long listings and other locales use system `ls`.
- Zig workers handle literal `grep`, `cat`, `head`, `tail`, `wc`, numeric
  `sed -n` print ranges, bytewise `sort`, `uniq` and single-field `cut` on
  small regular files (128 KiB total). `grep` lives in `src/tools/fast/grep`.
- For larger files, `head`, `tail` and finite numeric `sed -n` ranges read
  just the requested edge. Line reads start at 4 KiB and grow up to 128 KiB.
  If the window cannot prove the answer, the original command takes over.
- `wc -l file`, `cat file | wc -l` and `tail -n +N file | wc -l` count
  newlines in 32 KiB chunks for regular files up to 64 MiB. These pipelines
  never need to store the entire intermediate stream.

Unsupported forms, including streams and complex regexes, go to the system
command. Workers can request fallback only before writing output. Existing
functions and custom executables on `PATH` take precedence. Use `command ls`
for an individual bypass or start noah with `NOAH_FAST_SHELL=0` to disable
command wrappers. Other commands still run normally in Bash.

To check parity and rerun the local A/B experiment without a model:

```sh
zig build -Doptimize=ReleaseFast
python3 bench/fast_shell.py --check
python3 bench/fast_shell.py --repeat 1 --rounds 31
python3 bench/fast_shell.py
python3 bench/native_pipeline.py --rounds 21
python3 bench/native_pipeline.py --compare-shells --rounds 39 --csv /tmp/shells.csv
```

The pipeline benchmark rotates three implementations: stock commands,
the previous Bash wrappers and the single native child. It checks complete
script output and exit status, including a mixed six-pipeline workload.
It times process startup and command execution, not a whole model turn.
For optional alternative shells, see [the comparison protocol](bench/README.md#shell-comparison).

The fast_shell benchmark compares the full helper setup with stock Bash/GNU commands
against the optimized setup in C.UTF-8. It checks stdout, stderr and status
before alternating timed batches. Pass `--baseline /path/to/previous/noah`
to compare two builds that support `shell-prelude`; both must still match
stock commands. Use one call per shell for startup costs
and the default batch for repeated commands. Times include Bash startup,
not model calls or prelude generation. Check both before widening a fast path.

Scheduling sits in the script, because only the model knows which work is
really independent. Jobs in an `m.parallel` block start together and their
output comes back in the order written, however they finish. Statements
fail fast, with pipefail, and a failed job ends the script after the block
joins, so dependent work can't run on half a result. `head` closing a pipe
isn't a failure, though: it asked for a prefix and got one. When
a command's output has to decide what happens next, `m.guide` stops there
and hands that evidence back for a turn:

    m.parallel <<'JOBS'
    m.edit src/a.zig 'old a' 'new a'
    ---
    m.edit src/b.zig 'old b' 'new b'
    JOBS
    out=$(zig build test 2>&1) || m.guide 'tests failed' <<<"$out"

`m.agent` is the same idea taken one level up: it runs this binary again on
a complete task, rather than maintaining a second agent loop in-process.
The child uses the same provider and model, or those of a
[role](#model-roles), and resolves its own credential,
so the script never carries a key. It starts with the system prompt and
`AGENTS.md` instead of the parent's conversation, can use every script
function itself, and returns its final answer plus any retained workspace path. Several children in an
`m.parallel` block work at the same time, while simple reads and commands
stay in the parent script. Delegation stops two levels deep, and a child
shares the script's timeout and process group, so cancelling the parent
doesn't leave its work running.

Choose **Isolation** in `/settings` (or open `/settings isolation`) to set the
workspace for new subagents, including async jobs. This does not move the
main session. From the terminal, use `noah settings set isolation worktree`.
The choices are `auto` (default), `worktree`, `vfs`, `snapshot`, and `shared`.
An explicit `m.agent` workspace flag overrides this choice for one launch.
`shared` writes directly into your files. In `auto`, non-Git directories are
shared; Git projects fall back to a detached worktree when overlay support
is not advertised.

In Git, `auto` prefers a **live copy-on-write workspace** when Bubblewrap
advertises `--overlay`. Each child sees the same absolute project path,
current directory, local edits, untracked files and ignored dependencies.
Linux OverlayFS redirects writes and deletions into a private layer without
copying the checkout. Parallel agents get independent layers. A nested agent
starts from its parent's view. Unchanged files still reflect live parent
edits; this default mode is not a frozen snapshot.

- `m.agent --vfs 'test local edits'` requires this mode. Outside Git it
  overlays the current directory. Requires Bubblewrap with `--overlay`,
  user namespaces and kernel OverlayFS support. A failed mount stops the
  launch; it never retries the task in a shared directory.
- `m.agent --source 'review local edits'` or `m.vfs create --source` takes
  a **Git source snapshot**. It copies tracked working files (including
  dirty versions) and nonignored untracked files. Git metadata, nested
  repositories and common untracked build/cache trees are omitted. Requires
  Git and Python 3.8+. The copy budget is 512 MiB with at least 4 KiB charged
  per entry. Pause concurrent writers; capture is not atomic. This is a
  per-launch flag, not a change to the isolation setting.
- `m.agent --snapshot 'review local edits'` captures a private starting tree
  before launching the agent. `m.vfs create --snapshot` does the same for a
  reusable workspace. This copies **everything**, including ignored files,
  caches and `.git`, with GNU `cp -a --reflink=auto`. A preflight check rejects
  trees over 512 MiB apparent size rather than silently switching to live mode.
  Pause other writers during capture: copying is not atomic. After capture,
  edits in the original tree no longer change the workspace. External symlink
  targets and linked-worktree Git metadata are still outside the copy.
- `m.agent --worktree 'review HEAD'` uses a detached Git worktree without
  local edits. This is the Git default without Bubblewrap overlay support.
  Changed worktrees are retained; review with `git -C PATH status` and
  `git -C PATH diff BASE`, then `git worktree remove PATH` after saving work.
  Started in a subfolder, its `AGENTS.md` files further up are left out, because
  the copy's folders aren't ones you've trusted.
- `m.agent --shared 'edit directly'` writes to the caller's files. This
  remains the default outside Git.

Empty agent layers are removed. After writes, even on failure, the result
includes a workspace ID and its `/tmp/noah-vfs.*` path. The registry reads
metadata from each layer, so IDs survive session restarts, not `/tmp` cleanup.

    m.vfs list                 # this OS user’s layers across projects
    m.vfs inspect ID           # root, creator agent, parent ID, creation time
    m.vfs diff ID              # added, deleted and modified files
    m.vfs diff ID -p           # patch for review, including ignored files
    m.vfs merge ID src/main.zig          # preview a snapshot merge
    m.vfs merge ID --apply src/main.zig  # explicitly update the parent
    m.vfs run ID git status    # run at the original project root
    m.vfs ID cat src/main.zig  # shorthand for run; full layer paths also work
    m.vfs destroy ID           # permanently discard all private changes

The separate `noah-vfs` binary installed by `zig build` manages these same
layers from a terminal. Replace `m.vfs` with `noah-vfs` in the commands above;
for example, `noah-vfs diff ID` works without starting a chat.

`merge` uses Python 3 and Git for a three-way merge from a snapshot into
its original parent. Review `diff` first. Select exact root-relative paths
of regular text files. Additions and deletions require the directory to
exist in all three views. Divergent add/add and edit/delete pairs conflict.
Child mode changes, symlinks and `.git` paths are rejected. Without `--apply` it only reports what
would merge. Conflicts during preflight leave the selection untouched.
Replacement is atomic per file, not a transaction: avoid concurrent writers.
Parent permission bits are preserved; ownership and extended metadata are
not copied. The Git index and the snapshot stay unchanged.

Check the mode with `m.vfs list`. `diff` compares the merged tree to the
captured copy in snapshot mode, or to the **current** parent in live mode.
It uses `git diff --no-index` with pathspec support (tested on Git 2.53),
even outside repositories. It scans the tree, including ignored files but
excluding `.git`. Check names before requesting patches: ignored files may
contain secrets. Git does not report empty directories or all file metadata.

To create a reusable layer without launching an agent, run `id=$(m.vfs create)`
from the project. It uses the Git root or, outside Git, the current directory.
`m.vfs run "$id" COMMAND` opens the layer for writing. `flock` prevents a
second run or destruction while busy. Reopen nested layers from their parent
view: the parent ID records provenance, not a saved copy of the lower files.
Save wanted changes explicitly before destruction. Nothing merges automatically;
never copy `upper/` wholesale because it contains OverlayFS deletion markers.

This is project isolation, not a security sandbox. Paths outside the project
(including symlink targets, external Git metadata and caches), host services
and credentials remain shared. Interrupted runs can leave temporary layers.

`m.todo` updates a read-only task panel shown between live tool rows and the
composer during multi-step work (up to 12 short items). Pass one task per
line on stdin to set or replace the list, a 1-based number to mark earlier
items done and make that item current, or `done` when finished. Completed
lists settle to a single summary line at turn end; unfinished lists print in
full and persist until finished or cleared with `/new`. The composer's
bottom edge doubles as the progress line, filling in heavy dashes from
`0/3 · 0%` to a green `3/3 · 100%`, so it costs no row and stays put when
`/todo` hides the panel or an unfinished list outlives its turn. A request
with no list gets no line, because its percentage would be invented. If the
list sits still for two rounds of tool calls, the model gets a one-line
reminder with its next result, and again less often after that. When a
`/goal` finishes, whatever is still open is ticked off. Subagents' `m.todo`
calls are ignored so they cannot overwrite the parent list.

    m.todo <<'LIST'
    Read the auth code
    Add token refresh
    Run the tests
    LIST
    m.todo 2
    zig build test
    m.todo done

Planning isn't a mode you enter, so there's no `/plan`. The model puts
`m.plan` at the top of a script when it judges the work complex, risky or
ambiguous enough to need an approach first, and noah suggests one in the
cases it can see locally: a prompt that looks multi-part or risky, or says
outright that you want a plan before execution, plus two failing scripts in
a turn that had no plan. The suggestion rides the prompt or a tool result
the model already has to read, and the call stays the model's, since a word
list can't know the change is really one file. Questions, reviews, routine
fixes and asking for a plan alone don't get one.

If the model needs facts, its first script is read-only exploration. The
plan then tops the first script that changes anything, and noah reads it
out of that script before the script runs: a sound plan appears in the
transcript and its steps become the task list, while one missing an
approach, real steps or a way to check the result runs nothing that
followed it. The work itself carries on in that same script, tracked with
`m.todo N` against the plan's steps. A separate planning turn would add a
round trip without adding any evidence for the model to choose from, since
exploration already happened; the trade is that you don't get an approval
stop, so a plan that turns up a choice only you can make uses `m.ask` after
it instead. When evidence changes the approach, a revised `m.plan` tops a
later script rather than the work drifting away from the old one, and two
failures since the plan earn a reminder to do exactly that.

    m.plan <<'PLAN'
    goal: refresh tokens without logging anyone out
    approach: rotate on the provider path that owns credentials
    1. Rotate in the provider — src/provider/auth.zig checks expiry
    2. Keep old sessions working — read the previous shape
    verify: zig build test and the e2e refresh case
    risks: a racing refresh could spend the token twice
    PLAN
    m.edit src/provider/auth.zig 'old' 'new'
    m.todo 2

A plan holds a goal, an approach, two to twelve steps as a short title and
what changes where, how the result gets checked, and risks when something
could go wrong. The plan outlives its turn, so a goal's next turn or your
"keep going" continues it, and `/new` drops it with the conversation.
Subagents can plan their own task without showing it to you or touching
your task list, headless runs print the plan on stderr so stdout stays the
answer, and `--json` carries a structured `plan` event before the tool call
it gates. None of this is a sandbox: nothing forces the model to plan, and
the gate covers the plan it's offered rather than what Bash can do.

`m.ask` pauses an interactive script for one decision only you can make, and
the same script carries on with your answer, so a question doesn't cost a
model turn. Give it a question and up to six short choices, or no choices for
a typed answer. Arrows or digits pick a choice, typing writes another answer
instead, and Esc fails the command rather than answering it emptily. Time
spent answering doesn't count against the script's timeout, and any chat
draft or queued guidance waits untouched underneath. Headless runs and
subagents have no user, so they don't see `m.ask` and can't call it; it also
stays outside `m.parallel`, where several questions would fight for the
keyboard.

    target=$(m.ask 'Which release should I prepare?' stable preview)
    printf 'Selected: %s\n' "$target"

For a questionnaire, use one call with `--` between questions:

    m.ask --batch "Which release?" stable preview -- "Branch name?" -- "Deploy?" yes no

The composer numbers up to 16 questions and shows one at a time. Esc skips
just that question. After the last prompt the script receives one ordered
JSON array of `{question, answer}` objects, with `null` for skipped answers.

`m.inbox` lets the noah agents you're running, in any directory, leave each
other messages. An agent is named after its first prompt, such as
`fix-auth-refresh`, and the model can pick a better name of two or three words
and a line about what it's doing. You can use it from a shell too:

    noah inbox                                  # who's running, and on what
    noah inbox send fix-auth-refresh "rebase before you build"

A busy agent reads its messages with its next request after a tool call, so
they cost no extra turn. An idle session starts a turn for them and keeps your
draft. After 10 such turns in a row, new messages wait, and then they ride
your next prompt's first request rather than starting a turn of their own, so
two agents can't keep each other going. The model is told that a message
isn't from you and can't approve anything, but nothing enforces that. The
transcript shows one row a message, `[mailbox] LEXER_SPLIT > Token.kind is
now Token.tag …`, so agents are asked to lead with the point; the model
still gets the whole text.

Each agent listens on a private Unix socket in `$XDG_RUNTIME_DIR/noah/agents`,
or in noah's state directory without one; there's no background service. Unread messages are
lost when an agent exits or reloads. Muse Code runs its own tools, so its
agents get the same inbox as a shell command, `"$NOAH_EXE" inbox …`, with
their identity in the environment. They can't be handed anything mid-turn,
which means their mail arrives once the turn ends, in a session or headless.
Agents using `--no-tools`, `--serve` or `--system-file` don't have an inbox.

`m.web_search` searches the web using the first available configured
provider (`PERPLEXITY_API_KEY`, `ANTHROPIC_SEARCH_API_KEY` or stored
`claude`/`anthropic`, stored `chatgpt` Codex, stored `xai` or `XAI_API_KEY`,
`EXA_API_KEY`, `TAVILY_API_KEY`, `BRAVE_API_KEY`, `SEARXNG_ENDPOINT`, or a
credential-free DuckDuckGo HTML fallback). Pass `--provider P` (including
keyless `exa` MCP when explicitly requested), `--limit N` (1–20), and
`--recency day|week|month|year` before the query; `NOAH_WEB_SEARCH_PROVIDER`
sets a default provider. Google-style directives (`site:`, `-site:`, `inurl:`,
`intitle:`, `filetype:`, `after:`, `before:`) are mapped natively where
supported and leniently post-filtered otherwise, relaxing any constraint that
would empty the results.

Every `AGENTS.md` from the repository root down to the working directory is
read at startup, if its folder is [trusted](#folder-trust) or is the working
directory, and placed in the same system context as noah's own prompt,
in every protocol. Several are labelled with their paths, outermost first,
and the model is told that the deeper file wins where they conflict. Outside
a repository only the working directory counts. noah doesn't look in
subfolders. Each file must be under 256 KB, and together they share 256 KB: the
nearest files go first, and noah names any it left out when it starts. One
it can't read is an error in the working directory and is left out and named
further up. Switching models, signing in and `/resume` read them again; if
the working directory's can't be read then, the session keeps the version it
had and says so. This repo's copy states the principle the tools are built
around: a model turn is the expensive unit, so independent work batches,
dependent work waits for its join, and the next turn is saved for evidence
that changes a decision.

Commands run with your full permissions, without confirmation and without
a sandbox.

## Usage

    /usage                 # inside noah
    noah usage            # in the shell
    noah usage --json

noah records the token counts a provider reports for each completed model
response, including plain answers, tool turns and subagents. The report
groups the last 24 hours, the last seven days and all recorded history, then
breaks all of it down by provider, model and inference mode, with a separate
row when the provider reported serving a different tier. Cache reads and writes sit inside
input, and reasoning sits inside output, so those subsets aren't counted
twice. When a response doesn't report a count, the report marks the affected
figure with `+` instead of treating the request as free; `--json` also gives
the number of requests behind every figure.

This is local history, not a provider's remaining quota or bill. It can't
backfill work from before recording existed, failed or interrupted responses
don't get invented counts, and a provider that reports nothing still shows
up as an unreported request. Records live in private JSONL files under the
state directory described below, in `noah/usage/` rather than with tool
traces, and carry only the time, provider, model, mode, any different tier served,
and token counts.
Inside a session, `/usage` starts with the context window as one block of
equal squares, coloured by the system prompt, `AGENTS.md`, tool definitions,
user messages, replies, tool calls and tool results, with free space grey
and a legend alongside or below. Providers count only whole requests, so the split is
an estimate by size, scaled from the last reported input count or from four
bytes per token before there is one. The limit comes from the provider's
model list; if it doesn't give one, the grid shows only what's used. The
shell form has no live conversation to show.

The shell form reads no credentials and makes no network request. `/usage`
never calls the model, but fetches that model list once for each connection,
waiting at most 1.5 seconds. `/usage`
graphs`/usage`
graphs fourteen rolling 24-hour periods and scales each model against
the largest, split into uncached input, cache reads and output; the shell form keeps the wider table.
`NOAH_TRACE=0`, or `trace` set to `off` in settings, turns usage
recording off along with tool traces, and headless chat requests then
don't ask the provider to include usage either. An interactive session
still asks while token stats are on. Some strict chat endpoints reject
that optional request field; when one returns 400 or 422, noah retries
the request once without it and remembers the rejection for that process
and its subagents if the retry works.

## Task runtime

For independent edits with disjoint file sets, run one scheduler call inside
`execute` at the Git root. Each line is data, not shell syntax:

```bash
m.batch --jobs 2 <<'TASKS'
src/lexer.zig,tests/lexer.zig | Add support for escaped quotes with tests
README.md | Document escaped quotes in lexer strings
TASKS
```

`m.batch` runs up to four workers concurrently (default two). On Bash 5.1+
it fills a free slot as soon as a worker finishes. Each task gets its own
`--source` snapshot. It accepts one to eight lines, up to 64 simple exact
paths in all (letters, digits, dots, underscores, slashes, internal `+`/`-`;
no spaces). It needs Git, Python, and Bubblewrap overlay support, and cannot
run inside VFS. It is not a sandbox. It checks declared paths for overlap
before launching, requires a real patch per child and compares the resulting
`m.vfs diff` file list with the allowed paths. Generated artifacts can fail
this check; keep build outputs outside the source tree. Tasks must be
independent: later workers do not see earlier patches.

By default the batch previews merges and reports retained workspace IDs.
Use `m.vfs diff ID -p` and selective `m.vfs merge ID --apply PATH...` after
review. Alternatively, starting the batch with `--apply` preflights all
results before applying in input order; a late write failure can leave
earlier merges in place. Check the combined result with `m.verify` and
remove retained layers with `m.vfs destroy ID` when no longer needed.

`m.inbox owners PATH` lists other live agents with recent edits to a path.
`m.inbox send-owner PATH TEXT` routes only to a unique matching editor, never
to self or across working directories or VFS IDs. This is best-effort history,
not a lock. Native edits and applied merges publish up to eight recent entries
when tracing is enabled. Both commands also work as `noah inbox ...`.

### Prompt cache routing

    NOAH_PROMPT_CACHE_KEY=1 noah --provider chatgpt
    noah trace analyze --last 5

Off by default. When enabled, noah adds a random `prompt_cache_key` to
requests to the official ChatGPT Codex OAuth endpoint and the official OpenAI
Chat Completions and Responses API endpoints only. Custom endpoints do not
receive it. It stays stable across turns and compatible model switches at the
same endpoint. New conversations, provider changes and restored sessions
get fresh keys. The key is not saved in conversation history or request logs.

If HTTP 400 or 422 names the field, noah retries without it. After a
successful fallback, it warns once and omits the key for that connection
configuration. This can cost one extra HTTP attempt on an unsupported endpoint.
Routing does not guarantee cache hits or change provider retention settings.

With tracing enabled, `prompt_cache_routed` records only whether the attempt
included the key. The analyzer separates routed and unrouted attempts for the
parent and its children. Route-level cache ratios and first-content times use
successful attempts only. Older records without the flag stay out of both
buckets. Compare similar workloads with routing off and on; a routed attempt
alone is not evidence that the provider served cached tokens.

Inside `execute`, `m.inspect SYMBOL PATH.zig...` looks up a Zig identifier
in explicit files using the Zig parser, without building the project:

    m.inspect switchModel src/agent/agent.zig src/ui/interactive.zig

It lists declarations, direct container members and candidate calls, references
and tests. Matching uses tokens, not resolved types: unrelated symbols of the
same name can appear. Comments and strings are not matches. Pass at most 32
files of up to 1 MiB each. Results are capped per category. No matches, a
parse error or a skipped file gives a nonzero exit status.

    noah trace analyze --last 5
    noah trace analyze --last 20 --json

This offline report groups requests and tools by task (legacy files by run).
It reads local history across projects, newest activity first; the default is
20 tasks, maximum 1000. Root wall time spans the first to last root event.
Child work is separate: do not add it to parent time. Request counts include
retries. Cache percentages use only paired provider counts; shared prefix
is an estimate from matching 512-byte blocks of consecutive request bodies
(up to 1 MiB), not proof of provider caching. No body or hashes are logged.
The report omits commands and output but may show sensitive file names.
It separates root and delegated edit paths, and times the end of the first
root script reporting a native write, not the precise instant of the edit.
The shared-prefix counter counts zero cache reads among requests reporting
both token counts and at least 8 KiB of identical serialized prefix. This is
a diagnostic threshold, not a provider caching rule.

A new user or idle inbox turn gets its own task ID. Goal continuations in
one process reuse the goal ID. Synchronous and background children inherit
`NOAH_TASK_ID` and keep their own span IDs. Task identity is trace-backed;
turn numbers are process-local. `NOAH_TRACE=0` disables this recording.
For tool-enabled noah prompts the startup hints include PATH availability
of git/rg and selected project names, not a recursive index or file bodies.

Inside execute, `m.verify unit zig build test` runs the given command and
returns its status. Use a short non-sensitive label. Reports show observed
exit codes, `m.write`/`m.edit` paths and `m.todo done` where available.
These are best-effort shell reports, not an audit log: arbitrary shell writes
are not tracked, child paths can be isolated, and a completed checklist does
not certify that every requirement was met. Closing a checklist in the same
turn as a plan echoes its short verification target to the model. With tracing
on, incoming mail also carries up to eight recent native edit paths from
this conversation, so a task switch need not erase attribution. This reminder follows the saved conversation on resume, reload and compatible
model switches, and resets for a new conversation.

`m.agent --async NAME --deliverable patch` launches a tmux job and reports
completion and the output tail via inbox. Wait before ending a one-shot run.
Async launch from inside VFS is unsupported. The default deliverable is
`answer`; `patch` requires an isolated workspace and fails on no changes.
Review retained files: a changed file is not evidence of correctness, and
nothing merges automatically.

## Tool traces

In v1, tool tracing is on by default while the format settles. That matters:
scripts and their output can contain secrets, and noah keeps them in a local
record for later inspection or export. Set `NOAH_TRACE=0` for one run,
or run `noah settings set trace off` for every run, to turn traces and
usage recording off:

    NOAH_TRACE=0 noah -p "fix the failing test"

Each agent process that completes a tool call gets its own private
(`0600`) JSONL file under `$XDG_STATE_HOME/noah/traces/`, or under
`~/.local/state/noah/traces/` when `XDG_STATE_HOME` isn't an absolute
path. One versioned object covers each model-visible `execute` or `search`
call, including failed, malformed and interrupted calls. It carries the
call's ID, run and parent IDs, depth, provider and model, start time and
elapsed milliseconds, tool name, arguments, `ok`, and the output returned
to the model — including the existing 50KB output bound and replacement of
invalid UTF-8. The native functions inside a script don't get separate
records; the script and what it returned are the record. noah doesn't add
prompts, reasoning or credentials, although a script or its output may
contain sensitive text of its own — a spawning script, for instance,
contains its subagent's task.

Request timing lives beside it under `requests/`, one record per HTTP
attempt rather than per logical model request. It records when connection
setup began and the monotonic offsets for response head, first SSE event,
first text, reasoning or tool content, protocol finish, and attempt end.
Refused, interrupted and transport-failed attempts stay in the log, with
status when one arrived, planned retry delay, connection reuse, request
size, token counts on success, and the same depth, run and parent IDs as
tool traces. It doesn't contain prompts, reasoning, response text or
credentials.

Subagents write separate files, so parallel work can't interleave lines.
Their records share the root `run_id` and name the spawning call in
`parent_id`. A future exporter can read the versioned JSONL directly;
nothing is uploaded, and files stay until you delete them. If noah can't
write a trace, it warns once on stderr and continues the run.

    jq -s 'sort_by(.started_ms)[] | {started_ms, depth, name, ok, elapsed_ms, output}' "${XDG_STATE_HOME:-$HOME/.local/state}/noah/traces/"*.jsonl
    rm -r "${XDG_STATE_HOME:-$HOME/.local/state}/noah/traces"

## How it stays small

The request body grows in a single buffer until `/new` rewinds it. The system
prompt, tool schemas and every message are serialized into it once, and
sending a turn appends the closing brackets and hands the buffer to the
TLS writer — nothing is copied or re-serialized per turn, and the
byte-stable prefix is what providers cache. noah itself stays one blocking
thread — parallel jobs are the script's child processes — tool output
keeps only its last 50KB however long the command
runs, and a scratch arena holding one reply and its tool results is reset
each round trip.

`/undo` needs to know the files before and after each turn. A child of noah
takes those snapshots with a private git index that starts as a copy of
yours, so on 10,000 files the first takes about 65 ms and later ones 12 to
20 ms. They run beside the prompt and the model's request. A turn's first
tool call waits for the one before it, which has to start after the prompt,
and a `!command` for the one after the last turn. Either waits at most 10
seconds, and then `/undo` doesn't cover that turn. By the time a model has
answered there's normally nothing left but a few milliseconds until the clock
that stamps files moves on, which tells what was saved before from what the
tool writes.

Esc or Ctrl-C during a turn shuts down the live socket and kills the running
command's process group from the signal handler, because the standard
library retries reads that a signal interrupted. The history is then
left in a state the next prompt can follow: partial replies are marked
interrupted, and calls that never ran still get results. If noah itself
crashes, it puts the terminal back before the usual panic message or core
dump.

## Measured

On this machine, `--release=small`, after a live Groq turn that used a
tool:

| | noah | pi | jcode (published) |
|:--|--:|--:|--:|
| Binary | 767,008 B static | 165 MB package | — |
| `--help` startup, median | 0.7 ms | 361 ms | — |
| 1 session, PSS | 1.04 MiB | 113 MiB idle | 56.09 MiB |
| Each additional session | 0.48 MiB | — | 0.67 MiB |

Five concurrent noah sessions totaled 2.94 MiB PSS. The comparison isn't
like-for-like: jcode's numbers come from its December 2026 five-turn
scripted benchmark, and both jcode and pi do far more than noah does
yet. noah needs no shared background server to get there, though — each
session is an independent process, and the executable's pages are shared
by the kernel.

## The TUI library

The terminal code is a standalone Zig library, exported as `tui` from
`build.zig`, and noah's prompt and live output use it throughout. To use it
from another project, add this repository as a dependency in
`build.zig.zon`, then wire the module up in `build.zig`:

```zig
const noah = b.dependency("noah", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("tui", noah.module("tui"));
```

`Session` owns raw modes and reads keyboard, mouse, paste, focus and resize
events; it restores the terminal on the way out, including alternate screen,
mouse reporting and bracketed paste. `Canvas` composes clipped cells with
styles and wide characters, and presentation resends only rows that changed.
Inline interfaces can take clicks on finished rows too: `Editor.mouse` reports
the pointer to the transcript's owner, and `Region.patch` and `Region.rewind`
redraw rows that are still on screen.
`setPalette` installs a colour scheme the canvas resolves named and indexed
colours through at write time, so rows composed before a scheme changed come
back in the new one; the default colour and exact RGB stay where they were.
Layout splits fixed, percentage and flexible areas, while the widgets cover
wrapped text, panels, scrolling lists, tables, tabs, progress, scrollbars,
status bars and checkboxes. `TextInput` edits a single UTF-8 line, and
`SearchPicker` filters records by label while leaving row drawing to the caller.
`List` and `Table` both accept keyboard navigation through `handleKey`;
custom views can use `navigate` with their own page size. `List`, `Table`
and `Tabs` take left clicks through `handleMouse(view, mouse)`; lists and
tables also respond to the wheel. Pass the same view used for drawing and
canvas-relative coordinates. `mouseIn` converts these to view-local cells.
`Toggle` and `RadioGroup` use Space or Enter to commit a choice. `Dialog.draw`
returns the body between the heading and footer for custom content;
`Dialog.handleKey` accepts plain Enter and cancels on Escape or Ctrl+C.
`TreeView` takes a flat list of nodes in preorder. Right expands or enters a
branch; Left collapses it or moves to its parent. `MultiSelect` toggles the
current item with Space and selects or clears all with Ctrl+A. Both update
caller-owned data and use `handleKey` and `draw`. For custom rows without a
selection, call `Viewport.resize(total, height)` and draw `top..end()`;
`handleKey` scrolls by row or page, or jumps to either end.

`Button`, `Dropdown.init(labels)` and `ContextMenu.init(labels)` return an
`ActionResult` from `handleKey` and `handleMouse`. Read the committed menu
index from `selected` on `.commit`; Escape cancels a preview. `SplitPane.draw`
returns two child views. Send it axis arrows or divider drags, including the
release even outside its bounds. `Breadcrumbs` navigates a clipped trail;
`Accordion` toggles caller-owned sections by keyboard or header click.
Draw `Tooltip` and `ToastStack` last, over the content. Tooltips take local
anchor cells. Toasts borrow their text until expiry or eviction; pass absolute
monotonic milliseconds to `push(text, deadline)` and `draw(view, now)`.

`Markdown` handles complete documents and
streamed lines, with headings, lists, quotes, tables, links, emphasis,
and literal code; a fenced SVG diagram becomes half-block cells when it
closes, while an acyclic Mermaid flowchart gets node cards joined by
rounded connectors, and a `chart` fence becomes bars. A narrow pane drops
the cards, turns the chart, and finally stacks it downwards with wrapped
labels, so width alone never leaves the source behind. Subgraphs, classes and styling flatten away rather
than costing the drawing. A table lines its columns up as its rows
stream in, wraps the widest ones, and becomes one card per row when the
pane can't hold them side by side. Bad, cyclic, or otherwise unsupported
source stays readable as code. `Svg` is
also usable directly for static diagrams with paths, shapes, transforms,
strokes, transparency, and labels, gradients, style sheets, clips, masks,
patterns, and markers, though it doesn't draw embedded images or animation. `Editor` is the
multiline inline prompt noah uses, with history and completion. There's a
worked session example at the top of `src/tui.zig`.

Everything runs on Linux with the Zig standard library alone: no libc, no
threads, no allocation per frame once the largest frame has been drawn.

## Plugins

A plugin is a directory in `~/.config/noah/plugins` (or `plugins` under
`$NOAH_CONFIG_DIR` or `$XDG_CONFIG_HOME/noah`) with a `plugin.json`:

    ~/.config/noah/plugins/deploy/
      plugin.json
      deploy.sh            # executable, in any language

    {
      "description": "Deploys and release notes",
      "instructions": "Deploy to staging before production.",
      "tools": [{
        "name": "deploy",
        "usage": "ENV",
        "description": "deploys the current branch and prints its URL",
        "run": "deploy.sh",
        "concepts": "ship release publish"
      }],
      "commands": [{
        "name": "notes",
        "description": "Draft release notes",
        "prompt": "Draft release notes for $ARGUMENTS from the git log."
      }]
    }

Every field at the top is optional.

- **Tools** become `m.NAME` inside `execute`, for subagents too. The program
  gets the arguments and stdin, runs in the script's current directory, and
  fails the script if it exits nonzero. `usage` lists its arguments, and
  `concepts` and `example` help `search` find it.
- **Commands** become `/NAME` in the interactive prompt and send their
  `prompt` as your message. `$ARGUMENTS` is what you typed after the name;
  without it, that text goes at the end. Commands take a single line.
- **Instructions** join the system prompt.

Tool signatures and instructions are sent with every request, so keep them
short; in return the model needs no extra turn to discover them. Run
`noah extensions` (alias: `noah plugins`) or `./extensions` from the checkout
to list plugins. In a `noah` chat, use `/extensions` or `./extensions` to see the
current session’s plugins, tools, commands and loading errors without a model
request. A plugin with a mistake, or with a name that's built in or
already taken, is skipped whole and noah says why. `/reload` picks up changes.

Plugins run as you, without a sandbox, so install only ones you trust. noah
never loads them from the project directory, so opening a repository can't
install one. `--no-tools`, `--serve` and `--system-file` leave them out.

## Skills

A skill is a folder with a `SKILL.md` that starts with a short description of
when to use it:

    .agents/skills/add-migration/SKILL.md

    ---
    name: add-migration
    description: Use when changing the database schema.
    ---
    1. Create `migrations/NNNN_name.sql` ...

noah lists each folder name and description in the system prompt, and the model
reads the file with `m.read` when the work fits. By default it lists the
project's skills, from the current directory up to the repository root. As with
`AGENTS.md`, folders above the current one count only if you've trusted them,
and the nearest skill wins when two share a name.

`noah settings set skills all` adds your personal skills from
`~/.agents/skills`, or from `NOAH_SKILLS_DIR`. They're off by default because
the list goes out with every request, whether or not a skill applies: 38 of
them added about 4,000 input tokens each time. Descriptions are cut at 300
bytes, and past 12 KiB the rest are listed by name only.
`noah settings set skills off` lists none.

Skills marked `disable-model-invocation: true` aren't listed. noah says which
ones it left out because their `SKILL.md` can't be read or has no description.
Muse Code and Antigravity use their own prompts, so this list doesn't reach them.

## Not here yet

Automatic compaction in subagents and `-p` runs (a full context window
there comes back as a provider error), Google and Bedrock sign-ins, MCP, permission
prompts, and anything but Linux.

## Language servers

    noah lsp                       # which servers are installed
    noah lsp install               # add the missing ones
    noah lsp install zig go        # or only these

To rename a symbol and its references, run the following from the project
root with the relevant language server installed:

```bash
noah lsp rename src/config.zig 42 7 newName
noah lsp rename --apply src/config.zig 42 7 newName
```

The first command previews the edits; the second requests them again and
applies them. Inside `execute`, use `m.rename` with the same arguments.
Line and UTF-8 byte column are both 1-based. Rename uses a separate server
from highlighting and works in headless scripts too. Only text edits to
existing workspace files are supported; file create, move and delete
operations are rejected. An apply is not a multi-file transaction.

In a session, the lines an `m.edit` or `m.write` adds take their colours from a
language server, which can tell a parameter from a local or a type from a value.
noah uses `zls`, `rust-analyzer`, `gopls`, `typescript-language-server`,
`basedpyright` and `clangd`, from your `PATH` first and then from its own state
directory. A server starts when a script first touches a file it understands and
stops with the session. Automatic highlighting only runs in interactive
sessions, not in `-p`, `--json`, `--serve` or subagents. Starting may hold
a card up for 0.4s and an answer for 0.25s; after a miss, cards stop
waiting for 3s. Without an answer, and for removed lines, the built-in
highlighter's colours stand. `NOAH_LSP=0` turns automatic highlighting off.

Nothing is installed until you run `noah lsp install`. It uses the toolchain
each server belongs to: `zig`, `rustup`, `go`, `npm` and `uv`, skipping any you
don't have. `rust-analyzer` goes into your Rust toolchain, the rest into noah's
state directory. The `zls` build is the one made for your Zig version.

## Inside Paseo and other clients

`noah acp` speaks the [Agent Client Protocol](https://agentclientprotocol.com)
on stdin and stdout, so another program can be the interface. For
[Paseo](https://paseo.sh), add this to `~/.paseo/config.json` and run
`paseo reload`:

    "agents": { "providers": { "noah": {
      "extends": "acp",
      "label": "noah",
      "command": ["/home/you/.local/bin/noah", "acp"]
    } } }

The client gets streamed answers and thinking, each script with its output,
the task list, edits as diffs, a row for each subagent, context use,
cancelling, image attachments, model and thinking pickers, and saved sessions
that resume in a new process. Sign in with `noah login` first. A key that's
only in your shell's environment has to reach the client's own process too.

Slash commands appear in the client's menu, with those from plugins:
`/goal`, `/autoresearch`, `/verify`, `/eval`, `/diff`, `/undo` (asks first),
`/compact`, `/shake`, `/handoff`, `/new`, `/usage`, `/model`, `/thinking`,
`/mode`, `/todo`, `/extensions` and `/help`. `!command` and `.` work too. A
goal's turns all belong to the prompt that started it, so cancelling pauses
it. `/handoff`, `/new` and compacting leave the full conversation saved for
`/resume` in the terminal. Commands about the terminal or sign-in say where
to go instead, and none of them cost a model turn by accident.

`m.ask` shows up as a choice to tap, and waiting for the answer doesn't
count toward the script's timeout. There's nowhere to type one, so open
questions belong in the final answer.

As everywhere in noah, commands run without asking. The client's MCP servers
aren't used. An
`AGENTS.md` still needs its folder trusted.

## Browser and terminal

    noah browser install      # once; asks for your password
    noah browser uninstall
    noah terminal [name]      # join a terminal noah is using

`m.browser` drives your own Chrome, Chromium or Brave. Installing needs no
developer mode or web store: the browser packs noah's extension with a key
made on your machine, and the password prompt covers one file in the
browser's system extension folder, which registers it for every user here.
Restart the browser afterwards. Run install again after updating noah; it
asks for the password only when the extension changed.

noah can drive only tabs it opens, in a window of its own, and tabs you share
by clicking its toolbar button. Click again, or press Cancel in the browser's
debugging bar, to take one back. Both kinds use your logins. The model is told
to ask before it buys, sends, publishes or deletes, but nothing enforces that.
Password values are left out of what it reads, though `eval` can still reach
them. The extension talks to noah through a private Unix socket, so no port is
open. Visible embedded frames are read and driven like the page around them, even
from other sites; their controls get numbers such as `1.2`. `eval` runs only in
the page itself. Firefox, Flatpak browsers and custom `--user-data-dir` profiles
aren't supported.

`m.term` keeps terminals running between scripts, for servers, REPLs and
full-screen programs. They live on noah's own tmux server, apart from your
tmux sessions, and stay up until stopped, even after noah exits. It needs
`tmux`. In `noah terminal`, you and the model share one screen and keyboard,
so don't type secrets there; Ctrl-B D leaves it running.

`m.term job build 'zig build test'` runs a Bash command in such a terminal and
returns at once. When it ends, the agent that started it gets a message with
the exit status, the time it took and the last lines of output. The message
arrives like any other: with the next request while the agent is busy, or as a
new turn in an idle session, and it counts toward the same limit of 10 turns in
a row. The job starts in the script's directory with its exported variables, and
its terminal stays open afterwards, so `noah terminal build` shows the rest.
Its name can be used again once it's done. Stopping a job sends no report, and
neither does one whose agent has exited. A headless run doesn't wait for its
jobs unless the model does, with `m.inbox wait`.

The model hears about each only on machines that have it.

## Checks

    zig build test        # unit tests
    python3 tests/e2e.py  # mock provider plus a PTY driving the real TUI
    python3 tests/acp.py  # `noah acp` driven as a client would
    python3 tests/skills.py  # which skills reach the prompt; needs pexpect
    python3 tests/lsp_rename.py  # mock language server; run after zig build
    tests/browser.sh      # real Chrome in a sandbox; needs bubblewrap

The end-to-end script covers parallel scripts and subagents, search and guide stops,
connection reuse, JSONL events, tool traces, usage across all three protocols,
provider errors, and cancelling mid-stream and mid-`sleep 30` in the terminal.

`bench/ab_test.py` is the separate, opt-in A/B test for whether operation
contracts and richer failure evidence reduce model requests without hurting
correctness. See `bench/README.md`; ordinary checks never call a model.
