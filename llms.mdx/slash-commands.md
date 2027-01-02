# Slash commands (/slash-commands)

<a id="slash-commands" className="command-anchor" />

Use slash commands interactively to manage context, run verified goals, switch models, inspect usage, undo turns, and review subagent work.

<g />

Interactive commands accept `/` or `./`. Sairen handles command parsing locally, though several commands start model requests. A typo such as `/comamnd` produces a local error, and a bare path like `./Makefile` that looks like a command does too—write `Read ./Makefile` instead. Paths such as `/tmp/file` or `./README.md` are treated as prompts. Only `/goal` and `/autoresearch` accept multiline slash commands; other multiline drafts beginning with `/` or `./` are sent as prompts. Slash commands in command-line or piped prompts are not interpreted.

## Conversation and context [#conversation-and-context]

<a id="help" className="command-anchor" />

- **`/help`** lists built-in and plugin commands. Press Ctrl-G at an empty [prompt](./the-prompt.mdx#the-prompt) to search commands and subcommands by name or description.

<a id="new" className="command-anchor" />

- **`/new`** clears the screen, chat context, goal, and task panel while keeping your model and prompt history. If the binary changed on disk, it also restarts Sairen.

<a id="clear" className="command-anchor" />

- **`/clear`** clears the screen without resetting the conversation (Ctrl-L).

<a id="btw" className="command-anchor" />

- **`/btw QUESTION`** opens a panel where a separate headless agent answers a quick side question about the session ("by the way"). It sees the conversation so far as text, has no tools, and runs on the session's current model, so it cannot modify files or the conversation. The panel opens with or without a turn running and never interrupts active work. You can also type `./btw`. Press Esc to close the panel and cancel an answer that hasn't arrived.

<a id="todo" className="command-anchor" />

- **`/todo`** hides or shows the task panel without stopping the work.

<a id="handoff" className="command-anchor" />

- **`/handoff [next task]`** starts a fresh conversation and immediately continues the work. For example, `/handoff test the parser on empty files` requests a summary focused on that task, then sends the task as your next prompt. Without a task, Sairen sends `continue`.

  The new conversation receives the summary and the last request (up to 8 KiB), not raw tool results or old turns. Files and the working directory stay the same. This costs one summary request plus the normal work turn. The original stays in `/resume`; if it cannot be saved or the summary fails, Sairen does not switch.

<a id="shake" className="command-anchor" />

- **`/shake`** trims older tool output locally without a model request. It keeps the two newest batches intact. For older results of at least 4 KiB, it keeps the beginning and end and marks the gap. Prompts, replies, and tool calls stay intact. Trimming can invalidate the prompt cache, so Sairen tries to save the full conversation for `/resume` first, just like `/compact`.

<a id="compact" className="command-anchor" />

- **`/compact`** asks the model to summarize the older part of the conversation to free context. Add focus notes after it, as in `/compact keep the API decisions`. The latest request stays word for word unless it exceeds 8 KiB, and small recent turns stay intact.

<a id="compact-auto" className="command-anchor" />

- **`/compact auto`** chooses a compaction method immediately. When the context window is known, the same selector runs automatically by default at 80% usage, either between turns or mid-turn:

  | Condition | Behavior |
  | --- | --- |
  | `/shake` brings usage to 70% or less | Trims locally without a model request. |
  | Below 90% usage (after shake check) | Summarizes the original context while keeping small recent turns. |
  | 90% usage or above | Uses a handoff brief without replaying old turns. Unlike `/handoff`, this does not launch a new task. |
  | Unknown context window | Trims locally if possible; otherwise uses a normal summary. |

  Each summary costs one request and a prompt cache miss. Because a summary can lose details, Sairen saves the full conversation first and lists it in `/resume`. If that save fails, Sairen warns you and leaves any earlier save intact. If the summary fails, the conversation stays unchanged.

## Goals and verification [#goals-and-verification]

Pick the level of checking you want:

| Command | Purpose |
| --- | --- |
| `/eval` | Check existing results locally without a model turn. |
| `/verify [TEXT]` | Run one verification turn in the current conversation. |
| `/goal --verify TEXT` | Require a fresh passing `m.verify` before a goal can finish. |
| `/goal --review TEXT` | Require per-requirement checks plus a decision-model review before finishing. |

<a id="goal" className="command-anchor" />

- **`/goal TEXT`** starts an automatic loop. When the model stops without declaring the goal done or blocked, Sairen starts the next turn. Steer it as usual by typing.

  Esc or Ctrl-C pauses right away; `/goal pause` waits for the current turn to finish. `/goal resume` or `.` continues, `/goal` displays the active goal, and `/goal clear` drops it. If the model is blocked on you, your next prompt continues the goal.

  A goal also pauses after a provider error, two consecutive turns without a tool call, 50 turns since starting or resuming, or a [spending limit](./settings.mdx#spending-limits). The model normally judges completion itself, but an unresolved failed `m.verify` pauses a completion claim—rerun the same label to resolve it.

  On the first turn, the model may propose one inline `GOAL: DEFINE` / `END GOAL` clarification block (including alongside tool calls). Sairen asks the configured [decision model](./settings.mdx#decision-models) whether it is both aligned with the original objective and concrete enough to verify (both scores ≥ 0.7, experimental). An accepted clarification never replaces your original objective, is shown in `/goal`, blocks further `GOAL: DEFINE` proposals until cleared by a semantic update, and is preserved across `/reload` and session restore for goals with numbered checks. Misaligned or unavailable reviews keep the original goal and report that status in `/goal`.

### Changing a goal [#changing-a-goal]

While a goal is running or blocked on your reply, type a lasting change such as "also test empty input". Except for the exact local rules below, Sairen asks the configured [decision model](./settings.mdx#decision-models) (which may be remote) to classify the goal, existing updates, and new message.

<Callout type="warn">
Keep secrets out of goal objectives, updates, commands, and reports whenever a remote decision model may review them.
</Callout>

Confident changes appear verbatim in `/goal` and carry into later turns and reviews, with later corrections taking precedence. If the classification request exceeds 4,095 bytes (including JSON formatting), takes over two seconds, or returns no confident decision, the message still goes through as ordinary guidance. Paused asides do not change the goal. To replace numbered checks, set a new goal.

`/goal` shows which rules are active. A single message can combine both kinds:

- **Local blockers (offline, exact phrases).** Use these alone or separated by semicolons or newlines. They apply to subsequent parent scripts and act as helper restrictions, not a sandbox—they do not stop running tools, grant approvals, or mute the final report.

  | Block phrase | Disables | Undo phrase |
  | --- | --- | --- |
  | "No more questions" / "Do not talk to me again" | `m.ask` | "you can ask me again" |
  | "No subagents" | `m.agent` / `m.batch` | "allow subagents" |
  | "No web search" | `m.web_search` | "allow web search" |

- **Semantic review.** Other lasting requirements (such as "also test empty input") invalidate old passes. Even a plain goal then sends the updated objective and final report to the decision model at completion; a gap or unavailable review pauses the goal. With numbered checks, the existing reviewer checks updates in the same request using its usual evidence. A report review assesses claims, not the underlying files.

For example, "test empty input and do the work yourself" can add a review requirement and block delegation in one classification request. Tool-only updates do not add a completion request.

### Checking a goal [#checking-a-goal]

<a id="eval" className="command-anchor" />

- **`/eval`** displays current goal checks without a model request. After a goal finishes, its local labels and outcomes stay available until the next goal or reset. This is not an archive of numbered reviews.

<a id="goal-verify" className="command-anchor" />

- **`/goal --verify TEXT`** requires at least one fresh passing `m.verify` from the parent after the last observed edit. Up to 32 distinct labels are tracked per goal; exceeding that pauses completion. Direct `true`, `:`, `echo`, and `printf` do not count as evidence. This verifies execution, not whether the command tests the right behavior.

  For a single explicit file objective such as `/goal --verify Create result.txt`, Sairen also checks the requested transition and compares file contents at verification and completion. Run `m.verify file test -s result.txt` from the project root, passing the path as a separate argument. This uses the same simple relative regular file limits as evidence mode below. Other raw shell edits can go undetected. For one check per requirement, use `--review` or evidence mode instead.

<a id="goal-review" className="command-anchor" />

- **`/goal --review TEXT`** checks each requirement individually and can request a second opinion from the configured decision model. For example:

  ```text
  /goal --review Search returns relevant matches; empty queries show no results
  ```

  Separate up to eight requirements with semicolons or newlines. Sairen requires a fresh `m.verify goalN` per requirement and settles direct file checks locally as in evidence mode below. Missing, failed, stale, and trivial checks pause before model review.

  For other checks, one request to the configured decision model asks whether each command exercises the requested behavior and whether the report accounts for it. Both scores must reach 0.7 (an experimental threshold). The reviewer receives the criteria, shell-expanded commands, final report, and any accepted clarification that fits within the input limit—not stdout, source code, or chat history. The clarification is advisory and does not replace the original objective. Keep secrets out of those fields. `/eval` shows the first weak check or report gap; `/goal resume` continues. A missing reviewer, timeout, oversized input, or incomplete response pauses the goal. A passing review is not independent execution of the tests.

<a id="verify" className="command-anchor" />

- **`/verify [TEXT]`** requests a single verification turn in this conversation. Without text, it checks the current goal or most recent task. It asks for non-destructive checks rather than fixes and displays observed `m.verify` results separately from the model's report. It does not resume or complete a paused goal. This is an instruction to the model, not a read-only sandbox.

### Optional goal review settings [#optional-goal-review-settings]

- **`SAIREN_GOAL_REVIEW=1`** selects report-only review instead of the default local policy (an explicit `--verify` still requires a check). A proposed `GOAL: DONE` in `/goal` sends the objective, updates, final report, and any accepted clarification that fits within the input limit to the configured decision model (which may be remote), asking about missing work and coverage in one request. The clarification is advisory and does not replace the original objective.

  A disputed claim, unavailable model, timeout (2 seconds), or oversized/truncated input pauses the goal instead of clearing it. Use `/goal resume` to continue or `/goal clear` to drop it. This experimental check can miss omissions because it reads claims, not files or tool results. It does not review ordinary chat or `/autoresearch`. `/new` starts without a goal. `/reload` drops ordinary goals; Up recalls them.

- **`SAIREN_GOAL_REVIEW=evidence`** tracks an objective in interactive chat. For direct English requests like `Please create alpha.txt and write beta.txt`, local rules extract up to eight criteria from a prompt of at most 4096 bytes, with no classification request or automatic next turn. Follow-ups carry the original criteria until completion or `/goal clear`; `/goal pause` stops attaching them. `/goal resume` or `.` explicitly starts the goal loop.

  The heuristic can miss requests or split phrases incorrectly. Set an explicit `/goal` to replace the scope or when the prompt exceeds the limits. Direct `m.agent` children receive the criteria as context (up to 2 KiB, including when using another provider), never the authority to complete them—the parent must run its own checks.

  Separate up to eight requirements with semicolons or newlines, e.g. `/goal Verify registry creation; verify merge conflict detection`. The agent gets stable labels `goal1`, `goal2`, and so on, and `/goal` shows the latest status for each. `m.verify goal1 COMMAND ...` must exit zero; later observed edits (`edit`, `write`, `patch`) or failed tool calls invalidate prior passes. Missing checks pause completion without a model call.

  For a direct file instruction such as `Update README.md` or `Delete old.txt`, Sairen compares the original file, its state at check exit, and its current contents. Only simple relative regular files up to 16 MiB are supported; symlinks are not followed. A matching `test -s`, `test -f`, `test -e`, or negated deletion check can be settled locally.

  Other checks use one batched request to the configured decision model to judge relevance—not to establish that the command ran. This sends criteria and shell-expanded check arguments, not stdout or the final report. Keep secrets out of arguments. The configured model may be remote; unavailable or truncated reviews pause.

### Restoring numbered checks [#restoring-numbered-checks]

Both evidence mode and `/goal --review` preserve checks across pauses and context compaction. An unfinished goal with numbered checks follows its saved conversation through `/reload`, `/resume`, and `cin --continue`, even without the original flag. It reopens paused with old passes marked stale. Run `/goal` to inspect it, `/goal resume` to recheck, or `/goal clear` to discard it.

Goal metadata stores the objective, statuses, and file baseline hashes—not expanded arguments—though ordinary chat history can still contain commands and their output. Shell reports are not tamper-proof: raw shell writes may go unnoticed and a passing command may test too little.

## Experiments [#experiments]

<a id="autoresearch" className="command-anchor" />

- **`/autoresearch TEXT`** improves something measurable, such as `/autoresearch make the parser benchmark faster without breaking the tests`. The model tracks one metric or several when there is a tradeoff (such as speed vs memory), measures baselines with noise, and tries one idea at a time.

  - `autoresearch.metrics` stores structured results. `m.tradeoff` computes the Pareto frontier, keep/frontier/drop verdicts, and tradeoff recommendations deterministically. With at least 4 eligible candidates, it deduplicates correlated metrics. It caps `--charts` blocks at 40 rows, retaining the baseline, recommended, and frontier entries.
  - `m.tradeoff --history autoresearch.metrics` returns JSON in trial order. A `#trial exp3 exp1,exp2 combine both changes` comment records the parents and idea before work starts. After the measurement row, `#result exp3 kept` records the outcome (`kept`, `frontier`, or `dropped`). For a failed check, write `#result exp3 failed REASON` instead of a measurement. An interrupted trial is `pending` before measurement or `measured` before its outcome. Older rows appear as measured without inferred parents. When resuming an existing run, the model checks pending trials and measurements without outcomes against the worktree and log before starting another trial. This recovers the log, not uncommitted code.
  - The model keeps clear wins on an `autoresearch/` branch in its own git worktree and saves non-dominated tradeoff versions on side branches (`autoresearch/NAME-expN`). It logs every result, including failures, in `autoresearch.md` there.

  For a finite search, `m.tradeoff --search autoresearch.metrics` returns a JSON plan from the log. For example:

  ```text
  metric latency lower ms
  metric memory lower MB max=128
  baseline 100±2 40
  #axis worker cold warm
  #axis batch one four eight
  #point baseline 0
  #policy surrogate
  #budget 5
  #require unicode Test non-ASCII inputs separately
  #challenge baseline unicode pass
  ```

  - The planner suggests `next_id` and `config`. IDs start at zero with the last axis changing fastest. Freeze axis order and values (up to 12 axes and 4,096 combinations). Record exactly one `#point NAME ID` per trial including failures. `grid` (default) visits IDs in order. `population` combines diverse Pareto parents with mutations. `surrogate` adds a prediction from similar measured configurations and a bonus for unexplored regions. None guarantees a global optimum.
  - `PENDING` means finish the logged trial or record its outcome. `SEARCH` offers another attempt. `EXHAUSTED` means every ID was attempted, possibly unsuccessfully. `BUDGET` counts the baseline and failed full attempts too (default and maximum 128; log limit 64 KiB). Optional `#patience N` reports `PLATEAU` after N consecutive full observations without a new nondominated metric vector. It can stop too early. `ARCHIVE` is analysis without a mesh.
  - `archive` conservatively keeps eligible measurements. For a fixed comparison, append `#sample NAME VAL...` for each replicate, in metric order. Use at least three independent blocks and the same block order and count for all eligible candidates. Removing a candidate requires point dominance and significant paired wins on every metric (one-sided sign tests, ties against, Bonferroni 5% across ordered pairs). This is not a guarantee across repeated adaptive looks. Without samples, ± values are treated as bounds, not confidence intervals.
  - `gates.blind_spots` flags missing checks. Freeze independent `#require CHECK DESCRIPTION` cases and record `#challenge NAME CHECK pass` or `fail` before selecting a winner. `validated` recomputes the archive without discarded implementations or missing/failed challenges. It does not verify the truth of logged evidence.
  - Optional screening: declare `#fidelity lower 0.25` (or `higher`) before a fixed batch of `#proxy NAME SCORE` records. Add a point per proxy if using axes. Before starting trials, inspect `gates.promote`: the best quarter rounded up plus one deterministic exploration pick if available. Reuse the promoted name and point in the full trial. Only full rows enter the archive. `SCREENED` means the batch is finished without measuring every proxy. A biased proxy can hide the optimum.

  When it finishes, it lays out worthwhile alternatives as concrete parameter-to-outcome choices. It recommends only a version retained in the `validated` results from `m.tradeoff --search` and says so if none qualifies. A missing or failed required check blocks the recommendation.

  It shares the `/goal` loop: use `/autoresearch pause`, `/autoresearch resume`, or `/autoresearch clear`. Esc and the 50-turn pause work the same, and only one loop can be active at a time. Steering guides the work without updating the objective through the goal classifier.

  If `TEXT` sets a target or limit, the model must reach and check it before declaring the goal done. Otherwise, a declared finite search can finish once the model checks and reports why it stopped, how much of the search space it covered, and which results passed validation. Coverage is not proof of a global optimum. Without a target, limit, or finite search, it keeps experimenting until paused. These rules are instructions to the model, not a sandbox, and every turn consumes tokens.

## Models, settings, and display [#models-settings-and-display]

<a id="wpm" className="command-anchor" />

- **`/wpm`** shows the reply speed. Set it for this session with `/wpm 180` (30–600 words per minute), or use `/wpm 0` for instant output. Set `SAIREN_WPM` to change the startup default of 180. Interactive replies pause at punctuation and catch up on long bursts; tools and piped output do not wait for playback.

<a id="model" className="command-anchor" />

- **`/model`** opens the model picker with **LLM**, **Decision**, and **Roles** categories (`Tab` cycles between them). Under **LLM**, every signed-in provider sits under its own heading, typing filters the list, and the highlighted model's thinking levels sit below (Shift-Tab cycles them).

  Use `/model decision` to jump straight to the Decision (System One) category for `m.decide` and role judging, `/model roles` for the roles list (including `default` and `decision`), and `/model review` for that role's picker. Choosing a default switches this session after any running turn. Even across APIs, the conversation carries over (as text if necessary).

<a id="mode" className="command-anchor" />

- **`/mode`** shows the current inference mode and available choices. Use `/mode NAME` for this session or `/mode none` to turn it off.

<a id="thinking" className="command-anchor" />

- **`/thinking`** lists the model's thinking levels. `/thinking LEVEL` changes this session; `/model` saves a level. In the composer, Shift-Tab cycles levels unless a completion menu is open. Alt-T cycles even with the menu open, and Alt-Shift-T goes back. A running turn keeps its original level.

<a id="context" className="command-anchor" />

- **`/context`** shows what fills the current context window.

<a id="workspace" className="command-anchor" />

- **`/workspace`** opens a read-only panel of live sessions sharing your local inbox, including other folders and subagents. It refreshes every second while open, even during a turn. Sessions needing attention come first, followed by working, finished and idle sessions. **Finished** means the turn ended, not that tests passed. Older clients report only working or idle. Press `i` to swap elapsed times for session IDs. Use ↑/↓ or Page Up/Down to scroll and Esc to close. The panel requires the session inbox, which is disabled with `--no-tools`.

<a id="usage" className="command-anchor" />

- **`/usage`** opens a panel showing remaining limits for signed-in plans and when each resets. Press Esc to close it, or run `cin usage` in the shell for the same output. Sessions warm the shared plan cache in the background and label entries `cached`, `checked ... ago`, `checking…`, or `refreshing…`. Run `cin usage --tokens` for recorded token history.

<a id="login" className="command-anchor" />

- **`/login`** picks a provider to sign in to; `/login claude` goes straight to that provider. Type to search the list, and press Ctrl-L there to sign in again. Both use the same panel as `/settings`.

  If a saved sign-in expires or is revoked, Sairen still opens and says so—sign in with `/login` to reconnect immediately. When the panel is wide enough, the highlighted provider's logo appears beside the list and its sign-in screen.

<a id="settings" className="command-anchor" />

- **`/settings`** opens a panel over the composer, even while Sairen is working. It covers provider logins, themes, and switches for token stats, notifications, and other options, with typing to search. Models, decision models, and roles live in `/model` instead.

<a id="theme" className="command-anchor" />

- **`/theme`** opens the theme picker (including **Create your own…** for the guided Name → Base → Accent builder). Pass an ID such as `/theme dracula`, `/theme custom`, or `/theme terminal` to switch immediately, or pass a description such as `/theme warm amber CRT` to have the model write `theme.json` with the `write` tool and apply it automatically when the turn finishes. See [themes](./settings.mdx#themes).

<a id="extensions" className="command-anchor" />

- **`/extensions`** lists loaded [plugins](./plugins.mdx#plugins), their tools and commands, and any loading errors. Use `/reload` to pick up changes.

<a id="christmas" className="command-anchor" />

- **`/christmas`** toggles [Christmas mode](./christmas-mode-and-the-pet.mdx#christmas-mode-and-the-pet) for this session.

<a id="pet" className="command-anchor" />

- **`/pet`** shows or hides the pixel pet and saves the choice.

<a id="pin" className="command-anchor" />

- **`/pin PATH`** follows a changing image or model, or plays video. See [images, CAD models and video](./images-cad-models-and-video.mdx#images-cad-models-and-video) for supported formats.

<a id="modeling" className="command-anchor" />

- **`/modeling [VIEW] PATH`** opens a live CAD preview. Try `/modeling quad part.step`.

<a id="unpin" className="command-anchor" />

- **`/unpin`** removes the preview and stops playback.

## Saved conversations and file changes [#saved-conversations-and-file-changes]

<a id="resume" className="command-anchor" />

- **`/resume`** lists other conversations saved from this directory. Enter reopens one with its model and prompts. Type to filter by title, use ↑/↓ or Page Up/Down to choose, and press Ctrl-U to clear the filter. `cin --continue` (`-c`) reopens the latest from the shell, skipping any open in another terminal.

  Sairen saves after each turn, so closing the terminal mid-turn loses only the turn in progress. The transcript is not redrawn. Goals with numbered checks reopen paused; ordinary goals and task panels do not.

  Sessions live in `~/.local/state/sairen/sessions` (under `$XDG_STATE_HOME` if set), including whatever the model read. Sessions untouched for 30 days are deleted. Turning tracing off (`SAIREN_TRACE=0` or in settings) also stops saving. After a format-changing update, older sessions are no longer offered.

<a id="undo" className="command-anchor" />

- **`/undo`** puts files back as they were before the last turn that changed any—regardless of how they changed (edits, `sed -i`, `rm`, or a subagent writing to this working tree). Review the proposed list first: plain Enter confirms, Esc cancels. Repeat `/undo` to step back through up to 100 recorded turns that changed files.

  Check the list carefully. `/undo` cannot tell who changed a file after the first tool call or, with Muse Code (which runs its own tools), after your prompt went out.

  - Sairen names and skips files changed since the turn by you or another program, checking each file again as it is taken out.
  - It leaves new files alone in folders it could not read before the turn.
  - It also leaves files older than the turn's first tool call alone, unless it had a copy to restore under the old name. This can include a file you saved meanwhile, an ignored file the turn moved, or a file it unpacked with its old timestamp. A renamed file is removed only once its old name is back.

  Before a file is replaced or removed, it moves to a private backup in `~/.local/state/sairen/undo-backup` at the same relative repository path; `/undo` prints where. Anything that could not be put back is kept there too.

  `.sairen-undo.txt` in each backup lists original file modes. Without a backup, a file is never touched. Backups are deleted after 30 days. If Sairen is killed mid-swap, a file named `.sairen-undo-` followed by digits may be left beside the original.

  If some files cannot be restored, you can retry once before `/undo` advances to the turn before. Your next prompt tells the model what was undone. A `!command` run between turns is not part of a turn, so its changes stay.

  Work that does not land in this tree during a turn is not covered. A subagent in its own workspace changes nothing here until merged, and undoing a merge leaves the workspace untouched. Files written by an async subagent or background job between turns belong to no turn and stay; writes during a later turn count as that turn's. `/undo` also marks a goal's passed evidence as stale because it was gathered on the earlier files.

<a id="diff" className="command-anchor" />

- **`/diff`** compares current files against the session's starting snapshot rather than Git HEAD. It includes edits by anyone, even between turns, and makes no model call. If the initial snapshot failed, the heading says when tracking began. It shows up to 200 hunks, then only file names.

### Snapshot limits [#snapshot-limits]

`/diff` and `/undo` require Git and cover the entire repository, including untracked files, while excluding ignored files, submodules, and nested repositories:

- A newly seen untracked file over 10 MiB or a known file over 100 MiB is skipped.
- A snapshot can fail if it needs to copy more than 1 GiB or 200,000 files at once.
- Contents, the executable bit, and symlinks are restored exactly; other permissions, empty folders, and Git state (such as commits) are not.

Sairen stores copies in `~/.local/state/sairen/undo` (under `$XDG_STATE_HOME` if set)—never inside `.git`—and deletes them when the session ends. If Sairen was killed, the next session in that repository cleans them up.

`/new` and `/resume` do not reset file history unless Sairen restarts. `/reload` starts over, so earlier turns cannot be undone after it and `/diff` begins from that point.

## Reviewing subagent work [#reviewing-subagent-work]

<a id="review" className="command-anchor" />

- **`/review`** lists the layers subagents left for this project, showing their age, owner, and changed files. Enter opens one as a diff, with word-level highlights on paired `-`/`+` lines.

  | Key | Where | Action |
  | --- | --- | --- |
  | `y` / `n` | Diff | Accept (`y`) or reject (`n`) the hunk under the cursor and advance to the next hunk. |
  | `Y` / `N` | Diff | Accept (`Y`) or reject (`N`) a whole file. |
  | Space or click `[ ]` | Diff | Toggle the current selection. |
  | Tab | Diff | Jump to the next change. |
  | ← / → | Diff | Scroll long lines. |
  | Enter | Diff | Preview what will be applied and ask once more. Makes no model request; the next prompt tells the model what you applied and rejected. |
  | `c` | Layer list or diff | Inspect lineage, frozen layers, file policies, and checkpoints (`s` saves a checkpoint; `r` rolls back to the selected checkpoint after confirmation). |
  | `d` | Layer list | Destroy a layer permanently after confirmation. |

  Accepted hunks go through the same three-way merge as `m.vfs merge`. A hunk that conflicts with a later edit in the project reports the conflict and cannot be taken. If a file changes after it was shown, or another program holds it open for writing, applying leaves that file alone and asks you to look again. An edit that lands mid-apply is put back or kept beside the file as `NAME.sairen-kept-…`. Your filesystem must support atomic swaps and leases.

  Permissions are preserved, and new files inherit theirs from the layer. Additions, deletions, binary files, and permission changes are taken whole. Symlinks, hard links, files over 64 MB, and anything covered by a layer's file policy must be copied by hand. Ignored files are only counted because they are often caches or keys; run `sairen-vfs diff ID` to list them. Each submodule is asked about its own state; where Git cannot tell (such as an unchecked-out submodule), changes are named but cannot be opened or taken.

  If a review is killed halfway through a file, the next look at that layer finishes the job, and so does destroying it by any means. An edit of yours that was being swapped just then gets a `.sairen-kept-…` name, shown until you remove it. After a restart, the layer is gone from `/tmp`, so check for a `.sairen-merge-…` file yourself.

  
<Callout type="info">
**Live layers** (from `--vfs`, the usual kind in Git) keep no copy of the files they started from—only each file's inode and change time. A file that still has both in the same folder acts as its own baseline and can be reviewed by hunk.

  Any other file is view-only and explains why—including the rest of a file you applied part of, even after `/undo`. The same applies to the whole layer if an older Sairen made it, the clock changed or the computer restarted since, or the project is not on ext4, XFS, or Btrfs. On tmpfs, a memory-mapped file can change without updating its timestamps. In very large projects, this also applies to files there was no time to note. Snapshot layers (`--source`, `--snapshot`) do not have these limits.
</Callout>

  Applying is undone with `/undo` like a turn in a Git repository, except for items `/undo` does not copy (such as new untracked files over 10 MiB); the confirmation and result tell you when that applies.

  Rejecting changes nothing: the layer stays as it is and `/review` offers the same hunks again. Layers still in use by a subagent are listed but stay shut, and a layer created inside another layer must be reviewed there. Requires Linux, Bubblewrap, Python 3, and Git.

## Restarting and exiting [#restarting-and-exiting]

<a id="reload" className="command-anchor" />

- **`/reload`** restarts into the Sairen binary currently on disk, in the same terminal, keeping your conversation, model, and prompt history. When working on Sairen itself, run `!zig build --release=small`, then `/reload`. The system prompt, tools, and `AGENTS.md` are read fresh, so the next request misses the provider's prompt cache once. If the new build fails to start, the running session stays intact. The task panel is not carried over.

<a id="exit" className="command-anchor" />

- **`/exit`** or **`/quit`** closes Sairen. Esc or Ctrl-C stops the current turn; two Ctrl-C presses less than two seconds apart also exit.

## Shortcuts [#shortcuts]

Two shortcuts work without a leading slash. If typed during a turn, both wait until it finishes.

| Shortcut | Action |
| --- | --- |
| `.` | Retries a prompt that never reached the conversation. Otherwise resumes a paused or blocked goal, or sends `continue` in a nonempty chat. |
| `!command` | Runs in Bash without a model turn. Output appears in the transcript and joins the conversation so your next prompt can refer to it. No timeout; Esc or Ctrl-C cancels. Each command starts in Sairen's directory with no stdin, so `cd` does not persist and full-screen programs do not work. |