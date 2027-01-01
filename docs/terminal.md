# Using the terminal

[← Back to the README](../README.md)

At the interactive prompt, type `/help` to list commands. Both `/new` and
`./new` start a fresh conversation with the same model and project
instructions, clearing the screen and any active task list. `/todo` hides or
shows the live task panel, even while a turn is running. Prompts are still
available with Up, but the model no longer sees the previous turns. If the
binary cinnamon started from has been rebuilt or reinstalled since, `/new`
also restarts into it. After that, or `/reload`, a line says whether the build
changed and how long ago it was installed.

Picking another model in `/model` keeps the conversation. With a compatible
API, cinnamon trims older tool output and drops the previous model’s reasoning
when it manages the history itself. Switch APIs or move to or from Muse Code,
Antigravity or Mistral Vibe and the conversation goes over as a plain-text
record with long tool calls and results cut short. Cinnamon tries to save the
original for `/resume` before switching.

## Christmas mode and the pet

Christmas mode starts automatically in December. Snow falls across the welcome
screen around a centered Cinnamon banner. Send a prompt and the banner shrinks
to a single greeting in the transcript. To disable Christmas mode, choose **Off**
in `/settings christmas` or run `cmn settings set christmas off`. **Auto**
restores the December default; **On** enables it year-round. `/christmas`
still toggles it just for the current session. When the saved setting is Auto,
`CINNAMON_CHRISTMAS=1` or `0` can override the calendar for one launch.

Snow piles up above the idle composer. Hover over the bank to pack nearby
snow into a ball. Drag it along the bank to grow it, or flick it and let go
to send it rolling. With
`CINNAMON_MOUSE=0`, snow still falls but the bank is not interactive.

`/pet` shows or hides a small pixel person who stands on the idle composer.
He blinks, wanders about and waves when clicked. The choice is saved; `cinnamon
settings set pet on` does the same. He steps out while a turn runs, while a
preview is pinned, and in panes too short to spare his seven rows.

## The transcript

**Reading changes.** Replies sit one small step off your terminal's own background, with a clear
gap above each heading. cinnamon asks the terminal for that colour once at
startup, so the shade keeps its tint; without an answer, or without
`COLORTERM=truecolor`, replies stay plain. An edit or write tints the lines it adds (green) and removes
(red), stronger behind the words that changed within a replaced line;
everything else sits on your terminal's. When a narrow row
would clip the change, both lines skip ahead to it. Your prompts keep a rail in the composer's frame colour
down their left edge, which is what makes a turn findable once it has
scrolled away, and everything else leans on its marker: a spinner while
work runs, a check or a cross when it ends, an `[mailbox]` tag for mail,
and syntax colours in code and commands. Every tool row settles the same way,
whether it's `Read`, `Search`, `Execute`, `Edit` or `Write`: a quiet `✓` or a
red `✗`, then the verb, then what it acted on in a shared column. Line counts,
`+1 -1` and the time a command took, once it passes a second, line up on the
right, no farther out than column 100. A failure also turns its verb red and
puts a heavy red bar beside the output. In a tool row the verb says what
kind of work it was: cyan looked, orange changed something, green ran it,
and file names are blue. Failure output colours locations blue, errors red,
warnings yellow and passes green, and dims the exit line; a `log` or
`traceback` fence in a reply gets the same. The theme picker's preview is
the other exception, since a scheme should be judged on the terminal it
asks for. Without `COLORTERM=truecolor` colours take the nearest
256-colour entry, and `NO_COLOR` drops the reply and diff backgrounds.

Your own messages are one soft grey, with file names in blue, so they sit back
from the replies. The model is asked to bold the
one phrase worth seeing if you read nothing else. The composer stays plain
while you type.

**Replies and diagrams.** Replies render as Markdown
in a gutter across the terminal's width, wrapped by words as they stream, while
reasoning appears only as `thinking…` in the composer footer. A `mermaid` or
`mmd` fence becomes a terminal flowchart when it closes, and `execute` can
carry the same source in its optional `mmd` detail when the branches belong
with that call. A `chart` fence becomes a [bar chart](#bar-charts).
An `md` or `markdown` fence renders its contents, with
nested code fences highlighted. Code fences colour keywords, types, strings
and comments for the common languages, from Go, Odin, Zig, Rust and C to
Python, TypeScript, SQL and HTML; `src/tui/languages.zig` has the whole list, and
a new language is one entry there. In Ghostty and Kitty the fence's label is
the language's colour icon, from `src/tui/language_icons.zig`; other terminals
and languages without an icon show the name.

**Tool results.** A tool call runs
as one live line and settles in place with its outcome; successful output
doesn't enter scrollback, except under a Muse Code Bash row, and failures keep their diagnostic tail. A shell
row says what the work was rather than repeating the shell that did it.
When enabled, the tool classifier gives otherwise unlabeled `Execute` calls a
short title; it can be turned on or off in `/settings`. Muse Code already sends
the model's short label with each Bash result, so that row settles with
`Inspect footer metrics` as its title, the actions it ran under that, and the
first two lines it printed. Click the title or
`+12 lines` to open the rest, up to 200 lines. Meanwhile cinnamon's own scripts
and any call without a usable label become actions such as `read
src/tui.zig:2002–2145 · search "metrics" in src · zig build test`.
Reads, searches and listings settle under their own `Read`, `Search` and
`List` labels, one to a line, and only what's left says `Execute`. Several
slices of one file become one line, as in `src/tui.zig  5 parts, 702 lines`,
counting the lines asked for, and a single slice keeps its range. A web
search settles as `Web` with the titles it found under it, each a link, and
its site beside it: five to a search, or three once a script runs more than
two. They come from the search itself, so they show even when the script
pipes or captures its text. A subagent's searches stay with the subagent. Section
markers, output caps and chatter redirections don't reach the row, an
inline program gives the file it names and its size instead of its body,
and a long batch counts what it left out while keeping the check it ended
with. Changes aren't paraphrased, because the flags are the news: `sed
-i`, `rm -rf` and `git reset --hard` stay exact, a redirection names its
file, and a failed labelled call names its actions too, since a label
alone can't be debugged. Muse only reports the label with the result, so
a Bash row stays generic while it's still running. While a
script runs, each `read` shows its file and line range, and each `edit`
and `write` shows the lines it changed, up to 24 added and 16 removed.
A write longer than 7 lines folds to its first and last three. Hover its
header or fold row and click to open it in place, and click again to close it.

**Links and selection.** Click a link in a reply to open it: web links go to your default browser,
while files and folders go to whatever your system opens them with, in
tables as well as in prose. A link whose target isn't there, or which
names a program, doesn't keep its underline. Ctrl-click also works when
the terminal forwards it. Dragging does not open links.
The wheel scrolls recent transcript rows while links and cards stay clickable.
While you’re scrolled up, new output waits without moving the rows you’re
reading. Scroll back to the bottom or type to catch up. Drag to highlight
text. Keep the left button down and scroll the wheel to extend the selection
beyond the visible rows. Release to copy it in terminals that allow OSC 52
clipboard writes. The highlight stays put and new output waits until you
click, scroll, press Esc, or type. In Ghostty, use Shift-drag for native selection and Shift-wheel
for older terminal scrollback.
`CINNAMON_MOUSE=0` leaves the mouse alone, and cards stay folded.
Subagents show their edits and writes but not their reads. This is only for
you: the model gets the same results as before, headless tool lines use the
same readable display, and `--json` still carries every full event, exact
command included in the arguments.

## While it drives a browser

When an agent uses [`m.browser`](extending.md#browser-and-terminal), two rows
above the composer say what it's doing and where:

```text
  ◉ Browser  clicking "Sign in"                       4s
    localhost:3000/login · My Shop
```

A blinking `◉` means a call is running: cyan while it looks (reading, waiting,
taking a screenshot), orange while it acts (opening, clicking, typing, pressing
keys, running JavaScript). The rows stay between calls, dimmed, because the
agent still has the tab while it thinks. A red `✗` says what it couldn't do and
why, and `(subagent)` marks a call one of its agents made. Parallel calls take
turns in the browser, so the first shows and the rest are counted as queued.
A short terminal folds this to one row.

When the turn ends, one line stays in the transcript, such as `✓ Browser
localhost:3000/cart · 5 steps · tab still connected`. Still connected means the
tab can be driven again next turn; click cinnamon's toolbar button on it to take
it back.

These rows name a field but never what's typed into it. They also leave out the
JavaScript being run and a URL's login, query and fragment. The names of
buttons and pages do show.

## The prompt

Press Ctrl-G at an empty prompt to search commands by name or description,
including plugin commands. Arrows, clicks and the wheel select; Enter inserts
the command without running it. Edit it or press Enter again to submit.
Escape closes the palette. In `/resume` and the main `/settings` lists,
clicking a row selects it without activating it, and the wheel moves the
selection. The wheel scrolls the `/undo` file preview; only plain Enter confirms.

**Editing a draft.** Pasted text keeps its line breaks. A tall draft scrolls
inside the composer, and browsing history preserves your unfinished text.

- Alt-Enter, Shift-Enter or Ctrl-J inserts a line. If your terminal sends
  Shift-Enter as plain Enter, use Ctrl-J.
- Up and Down move through wrapped lines before reaching history. Shift-Up
  and Shift-Down jump straight to history. Page Up recalls the oldest entry;
  Page Down returns to your draft.
- Ctrl-Left and Ctrl-Right (or Alt-B and Alt-F) move by word. Ctrl-W deletes
  the previous word; Alt-D deletes the next one.
- Ctrl-A and Ctrl-E go to the start and end of the line. Ctrl-U and Ctrl-K
  delete from the cursor to the start and end respectively.
- Type `./` or `../` for path suggestions. Use the arrows to choose, Tab to
  complete and Esc to dismiss the menu.

**Steer or queue.** During a run, press Enter to steer it: your messages go
in order with the next model request, after any tool results. Start with `->` to
queue it instead: the arrow leaves the text, the frame changes color and says
so, and Backspace at the start of the draft turns it off again, leaving the `-` for
the next Backspace. Waiting tasks
are listed above the frame, and each queued task starts its own turn, in order, once the
current run finishes. Esc, Ctrl-C or a failed run drops the queue, and Up recalls
what it held.

**During a turn.** The composer stays fixed at the bottom
of the terminal, idle and during turns alike, and its footer carries the
spinner: the current phase or command, elapsed time, and the live token
rate, estimated from the streamed text until the provider reports its count.
In Ghostty and kitty outside tmux, the live mark changes with the activity:
for example, a page for reading, a flask for testing and an hourglass while
waiting. Parallel tasks can show different marks. Cinnamon picks from 30
animations using the current phase, tool name and visible labels, not a
separate model call. Other terminals keep the text spinner.
Tools and subagents keep their own live rows above
it, and the gap that holds the composer down never reaches scrollback. The top
edge of the frame names the project directory and its git branch. An unsent draft
stays in place when the run ends.

Commands that change the conversation, like `/new`, wait for the turn to end.
You can open `/model`, `/login` and `/settings` right away, toggle `/todo`
or `/pet`, or use `/pin`, `/modeling` and `/unpin`. The bare commands `/help`,
`/usage`, `/context`, `/eval` and `/extensions` also open panels without
interrupting the run.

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

## Images, CAD models and video

**Send an image to the model.** Ctrl-V uses `wl-paste` on Wayland, `xclip`
on X11 or `osascript` on macOS. Each image appears as a picture icon in your
draft. The icon needs a Nerd Font, which Ghostty has built in. You can paste
several, and Backspace removes one whole. The model must accept images.
PNG, JPEG, WebP and GIF work up to 3.75 MB each. macOS converts the clipboard
to PNG first. PNGs must also fit within 8,000 pixels per side.
Copies stay in `~/.local/state/cinnamon/images`
(under `$XDG_STATE_HOME` if set) until you delete them. Your terminal's own
paste shortcut still pastes text.

**Show a file in a reply.** `![caption](path)` on its own line draws a local
file in the transcript. Ghostty and kitty outside tmux can show real pixels;
other terminals use half-block cells. PNG, JPEG, GIF, BMP and SVG work
natively, with a 16 MiB file limit. For other image formats such as WebP,
cinnamon tries `ffmpeg` if installed. For playback rather than a still
frame, use `/pin demo.gif`. Remove a pin with `/unpin`.

**CAD formats.** STEP, IGES, STL, OBJ,
PLY, OFF, AMF, 3MF and glTF models are drawn from the front right and above,
in their own colours where the file has them; DXF and other flat drawings are
seen straight on. Everything is read natively, so no CAD program is needed.
Blockbench `.bbmodel` cubes and meshes, Minecraft Java elements and Bedrock
cubes convert Y-up to Z-up. OBJ, glTF, Blockbench and Minecraft support local
textures. Blockbench supports box UVs and mirrored layouts. Java resolves
parent models and texture aliases under `assets/<namespace>/models` and
`assets/<namespace>/textures`. Use `/modeling texture skin.png` for a Bedrock
skin beside the geometry, and `/modeling texture off` to clear it. MagicaVoxel
supports single grids and scene graphs with instanced grids and frame tracks.

FBX 7.x ASCII and binary previews include pivots, materials, textures and
linear transform tracks, not skeletons. COLLADA supports textured triangles
and polylist with static skinning, not animation. USD reads ASCII mesh layers,
a subset of static binary USDC polygon meshes (no transforms or time samples)
and stored USDZ packages, not general external composition. Rhino `.3dm`
geometry is limited to points, lines and polylines. A labeled thumbnail is
a saved bitmap, possibly stale, not geometry you can rotate or measure.
Models can be up to 64 MiB (8 MiB for Minecraft JSON). A file that can't be drawn, DWG and SolidWorks
or other native CAD files included, stays a link.

**Explore a model.** Type `/modeling quad parts/bracket.step`. The four
views are angled and front above right and top. Use `/modeling front`,
`/modeling right`, `/modeling top`, `/modeling iso` or `/modeling auto` to
switch the current pin without a model call. `auto` is the default and faces
flat drawings head-on. A path can include spaces; prefix it with `./` if its
first word is a view name. These are previews, not solid validation or
dimensional checks. A warning indicates STEP faces skipped by the renderer.

With a CAD model pinned, use `/modeling orbit 30 -15` for relative yaw and
pitch in degrees, `/modeling zoom 2` for absolute magnification (0.1–32),
and `/modeling pan 10 -5` to move right and down by percentages of the view.
`/modeling fit` clears pan and zoom. Choose `/modeling wireframe`,
`/modeling xray`, `/modeling solid` or `/modeling uv` (checker on mapped
triangles) or `/modeling material` for lighting, metallic and roughness
response, normal maps and opacity where available. Controls affect all four quad tiles and persist across saves.
Selecting another preset resets the camera. With mouse reporting enabled,
drag left to orbit, drag middle or right to pan, and scroll over the model to
zoom. A click on a named part isolates it; click again to show everything.

- `/modeling tree` lists named objects and parents including STEP assemblies,
  OBJ, glTF, Blockbench, Bedrock, FBX, COLLADA, USD and VOX scenes. Use `/modeling tree 4` to start at row four, or repeat the
  bare command to hide the list. `/modeling select NAME` accepts a name or
  ID. `/modeling all` clears the selection.
- `/modeling clips [START]` lists animations. `/modeling play NAME` plays
  Blockbench bone tracks, glTF node transforms, skins and morphs, FBX
  transforms or VOX frames. `/modeling pause`,
  `/modeling time 1.25`, `/modeling play` (resume), and `/modeling stop`
  (rest pose) control the timeline. Blockbench evaluates a bounded numeric subset
  of Molang. Large models may play slowly.
- `/modeling gizmo move` shows draggable XYZ axes. Substitute `rotate`,
  `scale` or `off`. For numeric edits use `/modeling scale 2 1 1`,
  `/modeling rotate 0 0 90` (degrees) and `/modeling move 5 0 0`. These
  change the preview, not the source assembly. `/modeling explode 1` doubles
  part spacing. `/modeling reset` clears edits. `/modeling export pose.glb`
  writes the posed triangles to a new file.
- `/modeling history` lists retained main-file revisions for this pin (up to
  16 and 128 MiB total, in memory, excluding sidecars). `/modeling compare 1`
  shows changes from revision 1. `/modeling restore 1 copy.step` writes a new
  file without replacing the original.
- `/modeling section z 3` cuts at Z = 3. Omit the coordinate for the midpoint.
  `/modeling dimensions` draws dimensioned elevations in preview units.
  `/modeling diff earlier.step` compares the current pin against a baseline:
  green additions, red removals, muted unchanged primitives. Coordinates must
  already use the same scale and origin. `/modeling normal` leaves these views.

**Offline checks.** `cmn modeling` and the agent’s `m.3d` use the same
preview geometry. They do not edit the original. For example:

```sh
cmn modeling band 18.2 1.8 6 ring.step
cmn modeling inspect ring.step
cmn modeling validate ring.step
cmn modeling slice ring.step z
cmn modeling verify ring.step fit.json
cmn modeling export ring.step posed.glb --rotate 0,90,0
cmn modeling check ring.step
cmn modeling ring ring.step
cmn modeling diff before.step after.step changes.ppm
cmn modeling dimensions ring.step sizes.ppm
cmn modeling section ring.step z 3 cut.ppm
cmn modeling render ring.step new-preview.ppm
cmn modeling tree arm.bbmodel
cmn modeling inspect arm.bbmodel --select arm --clip wave --time 1
cmn modeling render cube.geo.json skin.ppm --texture skin.png --mode uv --view front
cmn modeling build examples/scene3d/orrery.json new-output
```

`band` creates a straight circular STEP band from inner diameter, wall and
width in mm. `slice` reports transverse spans and contour measurements at
an optional coordinate (default midpoint). Area, perimeter and the minimum
boundary gap for two loops are tessellation estimates. `validate` checks
mesh topology, orientation and intersections, not manufacturing safety.
`verify` checks a JSON specification and exits 1 on mismatch. For example,
`fit.json` can require a closed band with an absolute tolerance in mm:

```json
{"units":"mm","tolerance":0.001,"closed":true,"ring":{"inner_diameter":18.2,"axial_width":6}}
```

`inspect`, `render` and `export` accept `--select NAME`, `--clip NAME --time 1`,
`--texture skin.png`, `--scale X,Y,Z`, `--rotate X,Y,Z`, `--move X,Y,Z` and
`--explode FACTOR`. Export writes triangles only to OBJ, STL, glTF, GLB or
USDA. It drops materials, UVs, rigging, lines and hierarchy.

`inspect` reports bounds, surface area, edge counts and a geometry fingerprint
in JSON. Unknown units are `null`; STL and OBJ do not imply millimetres.
`check` prints the same report but exits nonzero without a nonzero volume
estimate. It checks edge counts and winding using exactly coincident vertices,
not intersections or manufacturability. `ring` estimates diameters, axial
width and radial thickness for a straight circular band around Z, not a general
jewelry design. `diff` compares preview coordinates without relying on vertex
order. Materials, winding and animation are not part of the fingerprint;
retessellation can change it. `render` writes a new quad PPM and refuses to
overwrite an existing file. Its `--view` and `--mode` accept the same presets
and display modes as the pin. `tree` returns all nodes and clip durations.
`build` evaluates a native scene3d job and writes its requested exports,
frames and `result.json` to a new directory. For example, from the repo root
run the last command above, then `/modeling quad new-output/orrery.gltf`.
A preview is not a lossless editor for any of the imported formats.

**Follow saves.** For an export that changes while the agent works, use `/pin path/to/part.step`
(or have the agent call `m.pin path/to/part.step` in an interactive script).
One fixed image area above the composer follows saves at that path, even
between turns. Only the image changes: updates add no captions, revision
labels or transcript entries. Ghostty and kitty draw real pixels; other
terminals use half-block cells. Pin before exporting if you like. Missing or
incomplete STEP saves leave the last good image in place. After two seconds
without a usable replacement the panel marks that preview stale. For other
CAD formats, save by atomic replacement so partial files never appear. For
models with external textures, materials or buffers, save the main file last.
`/unpin` or `m.pin --clear` removes it. A pin follows files visible to this
terminal, not unmerged edits in an isolated subagent workspace. Use ordinary
image Markdown for a snapshot you want in the transcript.

**Video and live feeds.** You can also pin a changing PNG, JPEG or BMP, or play a local video with
`/pin demo.mp4` (also WebM, MOV, MKV, AVI, TS, M4V and animated GIF).
For a live feed, type `/pin http://localhost:8080/live.m3u8` with a direct
HTTP(S) media URL, not a web page. Only the slash command accepts URLs;
`m.pin` stays local. Video needs `ffmpeg` on PATH and plays silently at
8 frames per second. Outside tmux, Kitty and Ghostty get 384×192 pixel frames; other
terminals use up to 80×40 half-block pixels, depending on window size.
The final frame stays visible.
Pin again to replay or reconnect, or `/unpin` to stop.

To try it, pin `/pin /tmp/bracket.step` and run
`zig run examples/live-step/revisions.zig -- bracket /tmp/bracket.step` from another
shell. The same demo also accepts `enclosure` and `knob`.

## Slash commands

**Conversation and context**

- `/help` lists built-in and plugin commands. Press Ctrl-G at an empty
  [prompt](#the-prompt) to search by name or description.
- `/new` clears the screen, chat context, goal and task panel, but keeps your
  model and prompt history. If the binary changed, it also restarts cinnamon.
- `/clear` clears the screen without resetting the conversation (Ctrl-L).
- `/todo` hides or shows the task panel without stopping the work.
- `/handoff [next task]` starts a fresh conversation and immediately
  continues the work. For example, `/handoff test the parser on empty files`
  asks for a summary focused on that task, then sends the task as your next
  prompt. Without a task, cinnamon sends `continue`. The new conversation gets
  the summary and the last request (up to 8 KiB), not raw tool results or
  old turns. The files and working directory stay the same. This costs one
  summary request plus the normal work turn. The original stays in `/resume`;
  if it cannot be saved or the summary fails, cinnamon does not switch.
- `/shake` trims older tool output locally, without a model request. It keeps
  the two newest batches intact. For older results of at least 4 KiB, it
  keeps the beginning and end, marking the gap. Prompts, replies and tool
  calls stay intact. This can invalidate the prompt cache. As with `/compact`,
  cinnamon tries to save the full conversation for `/resume` first.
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
  lose details, so cinnamon saves the full conversation first and lists it
  in `/resume`. If that save fails,
  cinnamon says so, and an earlier one stays as it was. If the summary fails,
  the conversation stays as it was.

**Goals and verification**

To check existing results without spending a model turn, use `/eval`. To ask
for new checks just once, use `/verify`. To require checks before a goal can
finish, use `/goal --verify` or `/goal --review`.

- `/goal TEXT` starts a loop. When
  the model stops without saying the goal is done or blocked, cinnamon starts
  the next turn. Steer it as usual by typing. Esc or Ctrl-C pauses it right away;
  `/goal pause` waits for the current turn. `/goal resume` or `.` continues,
  `/goal` shows the goal, and `/goal clear` drops it. If the model is blocked
  on you, your next prompt continues the goal. It also pauses after a
  provider error, two consecutive turns without a tool call, 50 turns since
  starting or resuming, or a
  [spending limit](settings.md#spending-limits). The model
  normally judges completion itself, but an unresolved failed `m.verify`
  pauses a completion claim. Rerun the same label to resolve it.

  **Changing a goal.** While a goal is running or blocked on your reply, type
  a lasting change like “also test empty input”. Except for the exact local
  rules below, cinnamon asks the configured [decision model](settings.md#decision-models)
  (possibly remote) to classify the goal, existing updates and new message.
  Keep secrets out of them. Confident changes appear verbatim in `/goal` and
  carry into later turns and reviews. Later corrections take precedence.
  If the classification request exceeds 4,095 bytes including JSON formatting,
  takes over two seconds or yields no confident decision, the message still
  goes through as ordinary guidance. Paused asides
  don't change the goal. For a different set of numbered checks, set a new goal.

  `/goal` shows which rules are active. A single message can change several:

  - **Local blockers.** “No more questions”, “no subagents” and “no web search”
    disable `m.ask`, `m.agent`/`m.batch` and `m.web_search` respectively in
    subsequent parent scripts. These exact phrases work offline, alone or
    separated by semicolons or newlines. “Do not talk to me again” also blocks
    questions. Undo them independently with “you can ask me again”, “allow
    subagents” or “allow web search”. These are helper restrictions, not a
    sandbox. They don't stop running tools, grant approvals or mute the report.
  - **Semantic review.** Other lasting requirements, like “also test empty
    input”, invalidate old passes. Even a plain goal now sends the updated
    objective and final report to the decision model at completion. A gap or
    unavailable review pauses the goal. With numbered checks, the existing
    reviewer checks updates in the same request using its usual evidence.
    A report review assesses claims, not the underlying files.

  For example, “test empty input and do the work yourself” can add a review
  requirement and block delegation in one classification request. Tool-only
  updates don't add a completion request.
- `/eval` shows the current goal checks without a model request. After a goal
  finishes, its local labels and outcomes remain available until the next goal
  or reset. This is not an archive of numbered reviews.
- `/goal --verify TEXT` requires at least one fresh passing `m.verify` from
  the parent after the last observed edit. Up to 32 distinct labels
  are tracked per goal; exceeding that pauses completion. Direct `true`, `:`,
  `echo` and `printf` are not evidence. This checks execution, not whether
  the command tests the right behavior. For a single explicit file objective
  such as `/goal --verify Create result.txt`, Cinnamon also checks the requested
  transition and compares file contents at verification and completion. Run
  `m.verify file test -s result.txt` from the project root, passing the path
  as a separate argument. This uses the same simple relative regular file
  limits as evidence mode below. Other raw shell edits can go undetected.
  For a check per requirement, use `--review` or evidence mode instead.
- `/goal --review TEXT` checks each requirement and can request a second
  opinion from the configured decision model.
  For example, `/goal --review Search returns relevant matches; empty queries show no results`.
  Separate up to eight requirements with semicolons or newlines. Cinnamon requires
  a fresh `m.verify goalN` per requirement and settles direct file checks
  locally as in evidence mode below. Missing, failed, stale and trivial checks
  pause before model review. For other checks, one request to the configured
  decision model asks
  whether each command exercises the requested behavior and whether the report
  accounts for it. Both scores must reach 0.7; this threshold is experimental.
  The configured model may be remote; keep secrets out of commands and reports.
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

**Optional goal review settings**

- `CINNAMON_GOAL_REVIEW=1` selects report-only review instead of the default local
  policy (an explicit `--verify` still requires a check). A proposed
  `GOAL: DONE` in `/goal` sends the objective, updates and final report to
  the configured decision model (which may be remote). It asks about missing
  work and coverage in one request. A disputed claim, unavailable model,
  timeout (2 seconds), or oversized/truncated input pauses the goal instead
  of clearing it. Use `/goal resume` to continue or `/goal clear` to drop it.
  This experimental check can miss omissions: it reads claims, not files or
  tool results. It does not review ordinary chat or `/autoresearch`.
  `/new` starts without a goal. `/reload` drops ordinary goals; Up recalls them.
- `CINNAMON_GOAL_REVIEW=evidence` tracks an objective in interactive chat.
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
  later observed edits (`edit`, `write`, `patch`) or failed tool calls invalidate
  prior passes. Missing checks pause completion without a model call.
  For a direct file instruction such as `Update README.md` or `Delete old.txt`,
  cinnamon compares the original file, its state at check exit, and its current
  contents. Only simple relative regular files up to 16 MiB are supported;
  symlinks are not followed. A matching `test -s`, `test -f`, `test -e` or
  negated deletion check can be settled locally. Other checks use one batched
  request to the configured decision model to judge relevance, not to
  establish that the command ran. This sends criteria and shell-expanded
  check arguments, not stdout or the final report. Keep secrets out of
  arguments. The configured model may be remote; unavailable or truncated
  reviews pause.

  **Restoring numbered checks.** Both evidence mode and `/goal --review`
  keep checks across pauses and context compaction. An unfinished goal with
  numbered checks follows its saved conversation through `/reload`, `/resume`
  and `cmn --continue`, even without the original flag. It reopens paused,
  with old passes marked stale. Run `/goal`
  to inspect it, `/goal resume` to recheck, or `/goal clear` to discard it.
  Goal metadata stores the objective, statuses and file baseline hashes, not expanded arguments;
  the normal chat history can still contain commands and their output.
  Shell reports are not tamper-proof:
  raw shell writes may go unnoticed and a passing command may test too little.

**Experiments**

- `/autoresearch TEXT` improves something you can measure, such as
  `/autoresearch make the parser benchmark faster without breaking the tests`.
  The model tracks one metric or several when there's a tradeoff (such as speed
  vs memory), measures baselines with noise, then tries one idea at a time. It
  logs structured results in `autoresearch.metrics` and runs `m.tradeoff` to
  compute the Pareto frontier, keep/frontier/drop verdicts, and tradeoff
  recommendations deterministically (deduplicating correlated metrics with at
  least 4 eligible candidates, and capping `--charts` blocks at 40 rows while
  retaining baseline, recommended, and frontier entries). It keeps clear wins
  on an `autoresearch/`
  branch in its own git worktree, saves non-dominated tradeoff versions on side
  branches (`autoresearch/NAME-expN`), and logs every result, failures included,
  in `autoresearch.md` there. When it finishes, it recommends one version and
  lays out worthwhile alternatives as concrete parameter-to-outcome choices. It
  shares the `/goal` loop. Use `/autoresearch pause`, `/autoresearch resume`
  or `/autoresearch clear`. Esc and the 50-turn pause work the same. Only
  one loop can be active. Steering guides the work but doesn't update the
  objective through the goal classifier.
  Without a target or limit in TEXT it keeps experimenting until it pauses.
  These rules are instructions to the model, not a sandbox, and every turn uses
  tokens.

**Models, settings and display**

- `/wpm` shows the reply speed. Set it for this session with `/wpm 180`
  (30–600 words per minute), or use `/wpm 0` for instant output. Set
  `CINNAMON_WPM` to change the startup default of 180. Interactive replies
  pause at punctuation and catch up on long bursts. Tools and piped output
  do not wait for playback.
- `/model` opens the model picker itself, with **LLM**, **Decision**, and
  **Roles** categories (`Tab` cycles between them). Under **LLM**, every
  signed-in provider sits under its own heading, typing filters, and the
  highlighted model's thinking levels sit under the list (Shift-Tab cycles
  them). `/model decision` opens the Decision (System One) category for
  `m.decide` and role judging, `/model roles` starts at the roles list
  (including `default` and `decision`), and `/model review` starts at that
  role's picker. Choosing a default switches this session after any running
  turn. Even across APIs the conversation carries over, as text if necessary.
- `/mode` shows the current inference mode and available choices. Use
  `/mode NAME` for this session or `/mode none` to turn it off.
- `/thinking` lists the model's thinking levels. `/thinking LEVEL` changes
  this session; `/model` saves a level. In the composer, Shift-Tab cycles
  levels unless a completion menu is open. Alt-T cycles even with the menu
  open, and Alt-Shift-T goes back. A running turn keeps its original level.
- `/context` shows what fills the current context window.
- `/usage` opens a panel showing what's left of the plans you're signed in to
  and when each limit resets. Press Esc to close it. `cmn usage` prints the
  same limits in the shell. Sessions warm the shared plan cache
  in the background and label entries as `cached`, `checked ... ago`,
  `checking…`, or `refreshing…`. Run `cmn usage --tokens` for recorded
  token history.
- `/login` picks a provider to sign in to, and `/login claude` goes straight
  to that provider's sign-in. Type to search the list; Ctrl-L there signs in
  again. Both use the same panel as `/settings`. If a saved
  sign-in has expired or been revoked, cinnamon still opens and says so; sign
  in with `/login` and the session connects right away. The highlighted
  provider's logo shows beside the list and its sign-in when the panel is
  wide enough.
- `/settings` opens a panel over the composer, even while cinnamon is
  working. It contains provider logins, themes, and switches for token stats,
  notifications and other options, and typing searches those settings. Models,
  decision models and roles live in `/model` instead.
- `/extensions` lists loaded [plugins](extending.md#plugins), their tools
  and commands, and any loading errors. Use `/reload` to pick up changes.
- `/christmas` toggles [Christmas mode](#christmas-mode-and-the-pet) for this session.
- `/pet` shows or hides the pixel pet and saves the choice.
- `/pin PATH` follows a changing image or model, or plays video. See
  [images, CAD models and video](#images-cad-models-and-video) for supported formats.
- `/modeling [VIEW] PATH` opens a live CAD preview. Try `/modeling quad part.step`.
- `/unpin` removes the preview and stops playback.

**Saved conversations and file changes**

- `/resume` lists the other conversations saved from this directory, and
  Enter reopens one with its model and your prompts. Type to filter by title,
  use ↑/↓ or Page Up/Down to choose, and Ctrl-U to clear the filter. `cmn --continue` (`-c`)
  reopens the latest from the shell, skipping any that another terminal has
  open. cinnamon saves after each turn, so closing the terminal midway loses
  only the turn that was running. The transcript isn't redrawn. Goals with
  numbered checks come back paused; ordinary goals and task panels do not. Sessions live in
  `~/.local/state/cinnamon/sessions` (under `$XDG_STATE_HOME` if set), including
  whatever the model read. Ones untouched for 30 days are deleted. Turning
  tracing off, with `CINNAMON_TRACE=0` or in settings, also stops saving. After an
  update that changes the format, older ones aren't offered.
- `/undo` puts files back as they were before the last turn that changed any,
  however it changed them: edits, `sed -i`, `rm`, or a subagent writing to
  this working tree. Check the proposed list first. Plain Enter confirms;
  Esc cancels. Repeat `/undo` to step back through up to 100 recorded turns
  that changed files. A file changed since that turn, by you or
  another program, is left alone and named, and each one is checked again
  as it's taken out. Also left alone is anything new in a folder cinnamon
  couldn't read before the turn, and any file older than the turn's first
  tool call, unless it's one cinnamon had a copy of that is going back under its
  old name. That can be one you saved meanwhile or an ignored one the turn
  moved, but also one it unpacked with its old date. `/undo` can't tell who
  changed a file after that first call or, with Muse Code, which runs its own
  tools, after your prompt went out, so look at the list. A renamed file goes
  only once its old name is back.

  Before a file is replaced or removed, it moves to a private backup in
  `~/.local/state/cinnamon/undo-backup`, with the same path as in the
  repository; `/undo` says where. What couldn't be put back is there too.
  `.cinnamon-undo.txt` in each backup lists the modes files had. Without a
  backup, a file isn't touched. Backups are deleted after 30 days. If cinnamon
  is killed right in between, a file can be left named `.cinnamon-undo-` and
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
- `/diff` compares the current files to the session's starting snapshot,
  not to Git HEAD. It includes edits by anyone, even between turns, and
  doesn't ask the model. If the initial snapshot failed, the heading says
  when tracking began. It shows up to 200 hunks, then only file names.

  **Snapshot limits.** `/diff` and `/undo` require Git and cover the whole
  repository, including untracked files. They exclude ignored files,
  submodules and nested repositories. A newly seen untracked file over
  10 MiB or a known file over 100 MiB is skipped. A snapshot can fail if
  it needs to copy more than 1 GiB or 200,000 files at once. Contents, the
  executable bit and symlinks come back exactly, but other permissions, empty
  folders and git's own state, such as commits, don't. cinnamon keeps its copies
  in `~/.local/state/cinnamon/undo` (under `$XDG_STATE_HOME` if set), never in
  your `.git`, and deletes them when the session ends. If it was killed, the
  next session in a repository does. `/new` and `/resume` don't reset file
  history unless cinnamon restarts. `/reload` starts over, so earlier turns
  can't be undone after it, and `/diff` begins from there.

**Reviewing subagent work**

- `/review` lists the layers subagents left for this project, with their age,
  owner and changed files. Enter opens one as a diff. `y` accepts the hunk under
  the cursor and `n` rejects it, each moving on to the next; `Y` and `N` decide
  a whole file, Space or a click on `[ ]` toggles, Tab jumps to the next change
  and ←/→ scroll long lines. Enter then lists what will be applied and asks
  once more. No model request is made; the next prompt tells the model what you
  applied and rejected. Paired `-`/`+` diff lines highlight changed words.
  Press `c` from either the layer list or a diff to inspect lineage, frozen
  layers, file policies and checkpoints, where `s` saves a checkpoint and `r`
  rolls back to the selected checkpoint after confirmation.

  Accepted hunks go through the same three-way merge as `m.vfs merge`. A hunk
  that conflicts with a later edit in the project says so and can't be taken. If
  a file changes after it was shown, or another program has it open for writing,
  applying leaves that one alone and asks you to look again. An edit that lands
  in the middle of applying is put back, or kept beside the file as
  `NAME.cinnamon-kept-…`. Your filesystem has to support atomic swaps and leases.
  Permissions are kept, and new files get theirs from the layer. Additions,
  deletions, binary files and permission changes are taken whole. Symlinks, hard
  links, files over 64 MB and anything covered by a layer's file policy have to
  be copied by hand. Ignored files are only counted, since they're often caches
  or keys; `cinnamon-vfs diff ID` lists them. Each submodule is asked about its
  own. Where Git can't say, as in a submodule that isn't checked out, changes are
  named but can't be opened or taken.

  If a review is killed halfway through a file, the next look at that layer
  finishes the job, and so does destroying it by any means. An edit of yours that
  was being swapped just then gets a `.cinnamon-kept-…` name, which is shown until
  you remove it. After a restart the layer is gone from `/tmp`, so look for a
  `.cinnamon-merge-…` file yourself.

  **Live layers** (from `--vfs`, the usual kind in Git) kept no copy of the files
  they started from, only each one's inode and change time. A file that still
  has both, in the same folder, is its own baseline and can be reviewed by hunk.
  Any other is view only and says why, including the rest of a file you applied
  part of, even after `/undo`. So is the whole layer if an older cinnamon made
  it, the clock was changed or the computer restarted since, or the project
  isn't on ext4, XFS or Btrfs. On tmpfs, a program that has a file mapped into
  memory can change it without changing its times. In a very large project that
  also goes for files there was no time to note. Snapshot layers (`--source`,
  `--snapshot`) don't have these limits.

  Applying is undone with `/undo` like a turn, in a Git repository, except for
  what `/undo` keeps no copy of, such as new untracked files over 10 MiB. The question
  and the result say when that's so. Rejecting
  changes nothing: the layer stays as it is, and `/review` offers the same hunks
  again. `d` in the list destroys a layer for good, after asking. One a subagent
  is still using is listed but stays shut, and one made inside another layer
  has to be reviewed there. Needs Linux, Bubblewrap,
  Python 3 and Git.

**Restarting and exiting**

- `/reload` restarts into the cinnamon binary now on disk, in the same terminal
  and with the conversation, its model, and your prompt history intact. When
  working on cinnamon itself, run `!zig build --release=small`, then `/reload`.
  The system prompt, tools and `AGENTS.md` are read fresh, so the next
  request misses the provider's prompt cache once. If the new build doesn't
  start, the running session stays as it was. The task panel isn't carried.
- `/exit` or `/quit` closes cinnamon. Esc or Ctrl-C stops the current turn;
  two Ctrl-C presses less than two seconds apart also exit.

### Shortcuts

Two shortcuts work without a slash:

- `.` retries a prompt that never reached the conversation. Otherwise it
  resumes a paused or blocked goal, or sends `continue` in a nonempty chat.
- `!command` runs in Bash without a model turn. Its output appears in the
  transcript and joins the conversation, so your next prompt can refer to
  it. There's no timeout; Esc or Ctrl-C cancels it. Each command starts in cinnamon's
  directory with no stdin, so `cd` doesn't persist and full-screen programs
  won't work.

Typed during a turn, both wait until it finishes.

Interactive commands accept `/` or `./`. Cinnamon recognizes the command
locally, but some commands start model requests. A typo such as `/comamnd`
gets a local error. So does a bare path like `./Makefile` that looks like a
command. Write `Read ./Makefile` instead. Paths such as `/tmp/file` or
`./README.md` are prompts. Only `/goal` and `/autoresearch` take multiline
slash commands; other multiline drafts beginning with `/` or `./` are
prompts. Slash commands in command-line or piped prompts aren't interpreted.

## Bar charts

A `chart` fence in a reply draws as horizontal bars. The model is told to use
one when you ask for metric results or it compares measurements, and
`/autoresearch` asks for one per metric with the results so far after each kept
change or saved frontier version:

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

## Comparison tables

A Markdown table with a field column and two or more columns of marks draws as
a comparison. The model is told to use one when it compares options:

```md
| Field | A | B |
|---|---|---|
| Works today | ✓ | ✗ needs work |
| Readable elsewhere | ✓ | ◐ source only |
```

`✓` is green, `◐` yellow for partial and `✗` red, centred unless the table sets
an alignment. Notes after the marks fold into a `▸ 2 notes` row under the
table. Click it to show them in their cells, and again to hide them. With
`CINNAMON_MOUSE=0` the notes always show. Tables with a single status column,
or with other values among the marks, keep their text in view. As with write
cards, a table that has moved into the terminal's own scrollback can't be
opened there. Headless output keeps the Markdown.

## Keys and passwords in the composer

Paste a recognized key into the composer and it shows as a lock with the kind of key,
such as `🔒 GitHub token`. The model gets a marker instead of the value:

    [Secret GitHub token, hidden; scripts can use $SECRET_7F3A2C]

Scripts find the real value in that variable, so "put this key in `.env`" still
works. If a value turns up in a script's output, it's swapped for the marker
before the model sees it. Backspace removes a lock in one step. Typed keys
are checked only on submission. A `!` command runs with the real value.

cinnamon recognizes the key formats of common services, private key blocks, JSON
web tokens, passwords in URLs, and values assigned to names like `API_KEY` or
`password`. It can miss a secret that looks like an ordinary word and keeps
up to 64 distinct composer secrets. **Check for the lock before submitting a
paste.** If you don't see one, remove the value and use a
[key by location](#keys-that-already-live-somewhere) instead.

Recognized values stay in memory. They aren't in prompt history, saved conversations or
traces. `/reload` keeps them, but once cinnamon exits you need to paste the key
again, even after `/resume`.

This guards against accidents. It isn't a sandbox: scripts and subagents have the
real value, and one that encodes it or sends it somewhere isn't stopped. It covers
what you enter in the composer, not `-p`, piped input or prompts from other
clients. Muse Code gets the variables; don't rely on Antigravity or Mistral
Vibe receiving them. All three run their own tools, whose output isn't checked.

Turn it off with **Hide secrets** in `/settings`, or
`cmn settings set secrets off`.

## Keys that already live somewhere

You don't have to paste a key that's in `.env` or a password manager. Say where
it is, or just name it, and cinnamon fetches it for the one command that needs it:

    m.secret run STRIPE_KEY -- bash -c 'curl -u "$STRIPE_KEY:" https://api.stripe.com/v1/balance'

The model can work with names and locations instead of values. It has four commands:

- `m.secret search stripe` finds keys by any words in their name or place. It looks
  through the project's env files, your saved keys and the environment. Only when
  nothing there matches does it look in `pass` and 1Password, which may ask you to
  unlock it.
- `m.secret save NAME=SOURCE` keeps a key for every project. Paste a key and say "save
  this as `GITHUB_TOKEN`". It goes into your desktop keyring, through `secret-tool`,
  or as plain text into a file only you can read when there's no keyring. The
  answer says which. `--to .env` puts it in a project's env file instead, with a
  warning if Git doesn't ignore that file. An existing key stays unless `--replace`
  is given.
- `m.secret run NAME -- COMMAND` gives one command the key.
- `m.secret list` shows every name and place nearby.

A bare name is looked up in the current folder's `.env.local`, `.env`, `.dev.vars` and
`.envrc`, then in the folder cinnamon started in, then among your saved keys, then in
the environment. A key can also name its source:

- `NAME=apps/api/.env`, or `NAME=apps/api/.env#OTHER_NAME`
- `NAME=op://Vault/item/field` for 1Password, through `op`
- `NAME=pass:entry` for the first line of a `pass` entry
- `NAME=keyring:service=github,user=me` for the desktop keyring, through `secret-tool`
- `NAME=file:PATH` and `NAME=env:OTHER_NAME`
- `NAME=-`, for `save` only, reads the value from a pipe, as in
  `openssl rand -hex 32 | m.secret save SESSION_SECRET=- --to .env`

Saved keys are listed in `~/.config/cinnamon/secrets.env`, which you can edit. It takes
the same sources:

    GITHUB_TOKEN=op://Private/GitHub/token
    NPM_TOKEN=keyring:service=npm

A project's `.env` can hold `op://` references too.

Cinnamon looks for likely keys in project env files and exported variables
with names like `API_KEY`. It replaces recognized values in script output
with markers. It also hides values `m.secret` fetches, subject to the limits
below. Base64, hex, URL-encoded and JSON-escaped copies
are caught too, and so are long pieces of a key left by truncated or wrapped output.
Each request is checked once more just before it's sent, which covers text that
didn't come from a script, such as `AGENTS.md` or a background job's message.
`write`, `edit` and `patch` refuse text that would put a marker in place of a
key. This works in the composer, with `-p`, for subagents and over ACP. Turning
**Hide secrets** off stops the automatic part; `m.secret` still hides what it fetches.

Some things still get through:

- Values under 8 characters or as simple as `postgres` aren't hidden, because that
  would garble ordinary output. `m.secret` says so when it fetches one.
- A key in an env file is recognized by a name like `..._KEY` or `..._TOKEN`, or by a
  known format. One under a name like `STRIPE=` can show until `m.secret` fetches it.
- Pieces shorter than 8 to 16 characters, depending on the key's length, stay visible.
- A script can defeat this on purpose, by reversing or encrypting a key, or by sending
  it somewhere itself.
- Env files outside the project are hidden only when their path is in the script, or
  after `m.secret` has used them. Within it, dependency and hidden folders aren't
  searched, nor anything past 20,000 entries or six levels down. Other files that hold
  keys, such as `~/.aws/credentials`, aren't searched at all.
- A key `m.secret` fetched from a password manager is forgotten when cinnamon exits. If
  a script saved it outside an env file, a later session can show it.
- The automatic scan skips env files larger than 1 MiB. The store for
  values found by location holds up to 1,024 distinct lines.
- Muse Code, Antigravity and Mistral Vibe run their own tools, so this
  doesn't cover them.
