# How it works

[← Back to the README](../README.md)

## Two tools, and where the turns go

The two script tools are `execute` and `search`. In the default harness,
the model also calls four file tools directly: `read`, `write`, `edit` and
`patch`. These are structured calls, not Bash functions.
`execute` runs one Bash script with the scheduling and workflow helpers
(`m.parallel`, `m.verify`, `m.agent`, etc.) beside ordinary commands, so a
batch of work doesn't cost a round trip per call.
The prompt lists the script helpers' signatures, which are usually enough
to write the script straight away. When it isn't, `search` ranks the
same catalog by name and by meaning — "fix a typo" finds `edit` — and
returns the usage, an example and the argument schema that the prompt left
out. It's a prompt that grows by a signature instead of a schema when a
capability arrives, and a history that holds the output the script chose to
print rather than every intermediate result.

### File tools and stale reads

For line-based changes, call `read` with `hash: true` (`path`, `offset`, `limit`)
and copy its `LINE#hhhh` anchors into `patch`:

```json
{"path": "src/config.zig", "patch": "@ 42#a3f1,43#0e2b\nconst timeout = 60;\n"}
```

A bare anchor replaces one line; list consecutive anchors separated by
commas to replace a block. Prefix with `-` to delete (`@ -42#a3f1`), or
use `@ +42#a3f1` to insert after a line (`@ +0` prepends). Copy every
changed line's anchor for replacements and deletions. To move a block
without retyping it, use `@ move 42#a3f1-43#0e2b after 0` with no body.
That checks the two endpoints and prepends the block; replace `0` with a
line anchor to insert after it. The patch validates all hunks before writing;
stale anchors fail with fresh context. These short fingerprints are an
optimistic check, not a lock. Plain `read` and exact-text `edit` still work.

Cinnamon also remembers those line reads, plain and `hash: true` alike, along
with whole files the model wrote. Before a request it was going to make
anyway, it checks whether any of them moved, so an editor or another agent
changing a file doesn't cost a turn of rereading. A small change arrives as
a unified diff of the lines the model read, with a little context; a change
elsewhere in the file is named without its text, since line numbers may
have moved even though nothing the model saw did. A deletion gets its own
note. A large change, a binary or unreadable file, and an env file or one
holding a hidden value get a plain instruction to reread instead of bytes.
The model's own `edit`, `patch` and rename edits move the baseline, so
they don't come back as somebody else's work.

The tracking only covers what cinnamon can honestly claim to know. A `cat`,
`grep` or `sed` inside a script doesn't count, and neither do `m.inspect`,
`m.context` or the experimental symbol, outline and match reads; an edit a script makes
outside the native tools can therefore show up as a change, because nothing
told cinnamon who made it. At most 48 files are followed, evicting the
least recently used, with a 512 KiB baseline each, 8 MiB in all, and diffs capped at 4 KiB per file
and 12 KiB per request; an unchanged session pays one stat per file.
Baselines live in memory for one conversation and never reach disk, so
compaction, resuming and switching models all drop them, which is also when
the model stops holding the reads themselves.

### Fast paths for Bash commands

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
  `sed -n` print ranges, bytewise `sort`, `uniq` and `cut` (one field, or
  `-b` and `-c` lists) on small regular files (128 KiB total; `grep` reads up to 1 MiB). `cut -c`
  declines non-ASCII input. `grep` lives in `src/tools/fast/grep`.
- `grep` patterns with `.`, and `grep -E`, cover a small linear-time subset of extended expressions, and
  `grep -r` searches one directory in GNU's order with bounded files and
  output. Anything uncertain goes to system `grep`.
- `find` handles one starting directory with `-name`, `-path`, `-type`,
  `-maxdepth`, `-mindepth` and `-print`. Other predicates and actions use
  system `find`.
- For larger files, `head`, `tail` and finite numeric `sed -n` ranges read
  just the requested edge. Line reads start at 4 KiB and grow up to 128 KiB.
  If the window cannot prove the answer, the original command takes over.
- `wc -l file`, `cat file | wc -l` and `tail -n +N file | wc -l` count
  newlines in 32 KiB chunks for regular files up to 64 MiB. These pipelines
  never need to store the entire intermediate stream.

Unsupported forms, including streams and complex regexes, go to the system
command. Workers can request fallback only before writing output. Existing
functions and custom executables on `PATH` take precedence. Use `command ls`
for an individual bypass or start cinnamon with `CINNAMON_FAST_SHELL=0` to disable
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
For optional alternative shells, see [the comparison protocol](../bench/README.md#shell-comparison).

The fast_shell benchmark compares the full helper setup with stock Bash/GNU commands
against the optimized setup in C.UTF-8. It checks stdout, stderr and status
before alternating timed batches. Pass `--baseline /path/to/previous/cinnamon`
to compare two builds that support `shell-prelude`; both must still match
stock commands. Use one call per shell for startup costs
and the default batch for repeated commands. Times include Bash startup,
not model calls or prelude generation. Check both before widening a fast path.

### m.parallel and m.guide

Scheduling sits in the script, because only the model knows which work is
really independent. Jobs in an `m.parallel` block start together and their
output comes back in the order written, however they finish. Statements
fail fast, with pipefail, and a failed job ends the script after the block
joins, so dependent work can't run on half a result. `head` closing a pipe
isn't a failure, though: it asked for a prefix and got one. When
a command's output has to decide what happens next, `m.guide` stops there
and hands that evidence back for a turn:

    m.parallel <<'JOBS'
    grep -n foo src/a.zig || true
    ---
    grep -n bar src/b.zig || true
    JOBS
    out=$(zig build test 2>&1) || m.guide 'tests failed' <<<"$out"

### m.agent and workspace isolation

`m.agent` is the same idea taken one level up: it runs this binary again on
a complete task, rather than maintaining a second agent loop in-process.
The child can inherit the parent's provider and model, use a
[role](settings.md#model-roles) or take explicit `--provider` and `--model`
options. It resolves its own credential, so the script needs no key. It starts with the system prompt and
`AGENTS.md` instead of the parent's conversation, can't ask the user
questions, and returns its final answer plus any retained workspace path. Several children in an
`m.parallel` block work at the same time, while simple reads and commands
stay in the parent script. Delegation stops two levels deep. A synchronous child
shares the script's timeout and process group, so cancelling the parent
doesn't leave its work running.

Choose **Isolation** in `/settings` (or open `/settings isolation`) to set the
workspace for new subagents, including async jobs. This does not move the
main session. From the terminal, use `cmn settings set isolation worktree`.
The choices are `auto` (default), `worktree`, `vfs`, `snapshot`, and `shared`.
An explicit `m.agent` workspace flag overrides this choice for one launch.
`shared` writes directly into your files. In `auto`, non-Git directories are
shared; Git projects fall back to a detached worktree when overlay support
is not advertised.

In Git, `auto` prefers a **live copy-on-write workspace** when Bubblewrap
advertises `--overlay-src`. Each child sees the same absolute project path,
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
  Git. The copy budget is 512 MiB with at least 4 KiB charged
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

### m.vfs layers, merges and checkpoints

Empty agent layers are removed. After writes, even on failure, the result
includes a workspace ID and its `/tmp/cinnamon-vfs.*` path. The registry reads
metadata from each layer, so IDs survive session restarts, not `/tmp` cleanup.

    m.vfs list                 # this OS user’s layers across projects
    m.vfs inspect ID           # root, creator agent, parent ID, creation time
    m.vfs diff ID              # added, deleted and modified files
    m.vfs diff ID -p           # patch for review, including ignored files
    m.vfs merge ID src/main.zig          # preview a snapshot merge
    m.vfs merge ID --apply src/main.zig  # explicitly update the parent
    m.vfs queue A B --verify 'zig build test'  # try layers in order, in a scratch
    m.vfs run ID git status    # run at the original project root
    m.vfs ID cat src/main.zig  # shorthand for run; full layer paths also work
    m.vfs fork ID              # new independent layer from ID's current state
    m.vfs checkpoint ID [NAME] # save the current state, print its name
    m.vfs checkpoints ID       # saved states; "current" is where edits began
    m.vfs rollback ID [NAME]   # discard edits, return to a saved state
    m.vfs destroy ID           # permanently discard all private changes

The separate `cinnamon-vfs` binary installed by `zig build` manages these same
layers from a terminal. Replace `m.vfs` with `cinnamon-vfs` in the commands above;
for example, `cinnamon-vfs diff ID` works without starting a chat.

In a chat, [`/review`](terminal.md#slash-commands) shows the same layers as diffs
and applies them hunk by hunk. It runs the merge below in a child of cinnamon
(`src/tools/vfs_review.bash`), costs no model turn, and isn't in the script catalog.
For live layers it relies on `baseline`, a list of inodes and change times written
when the layer is made, in about 0.4 s at most, and shared by its forks
(`src/tools/vfs_baseline.zig`). Each file's dirty pages are written out first.
That write-protects them, so a later change through an old memory mapping gets a
new change time.

`merge` uses Python 3 and Git for a three-way merge from a snapshot into
its original parent. Review `diff` first. Select exact root-relative paths
of regular text files. Additions and deletions require the directory to
exist in all three views. By default, divergent add/add and edit/delete
pairs conflict. `--conflict ours` favours the parent and `--conflict theirs`
favours the layer. The same choices apply to `queue` and `m.batch`.
Child mode changes, symlinks and `.git` paths are rejected. Without `--apply` it only reports what
would merge. Conflicts during preflight leave the selection untouched.
Replacement is atomic per file, not a transaction: avoid concurrent writers.
Parent permission bits are preserved; ownership and extended metadata are
not copied. The Git index and the snapshot stay unchanged.

`queue` is that merge tried for several layers at once, so finding out
whether subagents' work fits together costs one call instead of a merge and
a check per layer. It copies the current parent into a scratch tree under
`/tmp` — a full copy by default, or Git's files alone with `--source`, for
trees too large to copy whole — then applies each layer to the scratch with
the same three-way merge, over every file the layer changed outside `.git`,
and runs the quoted `--verify` command at the project root after each one.
Use `--final-only` to run the check once on the combined result instead.
Only `--snapshot` and `--source` layers can queue, as with `merge`, and they
have to come from one project and from the workspace you're in. Busy layers
refuse before anything is copied, and a layer's read-only and deny policies
refuse its covered paths before they're applied or shown.

The queue stops at the first problem and says which kind it was. A conflict
with the current parent or an earlier layer isn't a broken check, so verify
doesn't run for that step and the scratch keeps exactly the layers before it;
policy refusals and changes `merge` can't apply — binaries, symlinks, mode
changes, files in directories that don't exist everywhere — stop it the same
way. When the check itself fails, the report names the layer that broke it,
shows the end of its output, and leaves later layers untried. Verify runs on
a throwaway overlay, so what it builds never reaches the next layer or the
diff, and nothing it leaves running outlives it. The queue doesn't check
the parent on its own first, because that would spend a whole build saying
what you presumably know; if the first layer fails, it's worth checking
whether the parent already did.

Either way, the parent isn't written and nothing merges automatically. A
failing queue keeps its scratch and prints the path, because the tree that
failed is the evidence; delete it when you're done. When every layer passes,
the report prints the combined diff against the parent you started from,
removes the scratch, and leaves applying the layers to you.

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

**Forks and rollback.** `m.vfs fork ID` prints a new layer that starts where
ID is now, with the same project, mode, baseline, merge parent and file
policies. The two never see each other's later edits. Nothing is copied: the
current changes become a shared read-only directory and both layers get an empty
one on top, so many forks of one starting point cost little time or space.
Destroying a layer keeps only the directories its forks still read; the last
fork removes them. `diff` and `merge` on a fork use the original baseline, so
they include inherited edits as well as its own.

`checkpoint` works the same way. Without a name it picks `c1`, `c2` and so on.
`rollback` without a name returns to where the current edits began: the last
checkpoint or rollback, or `start`, which every layer has. For a fork, `start`
is the state it was forked from. Rollback discards unsaved edits for good but
keeps every checkpoint, so you can move to a later one again. In live mode only
the layer's own changes are saved; untouched files still follow the parent.
All three refuse a busy layer. One state can stack at most 32 saved sets of
changes; past that, fork and checkpoint fail until you roll back or start again.

**File policies** are set when the layer is created and apply to its forks and
to layers nested in it for the same project:

    m.vfs create --source --read-only docs --read-only '**/*.lock' --deny '**/.env'

Patterns start at the project root. `*` stays within one directory, `**` crosses
directories, and a match covers everything below it. Case matters. Deny wins over
read-only, and `.git` can't be covered. `run` mounts existing matches read-only,
or hides them behind an entry that can't be opened. It finds them when a command
starts, by walking the tree, and stops if there are more than 256 separate
matches: name the directory instead. Files created during the command and
symlinks aren't mounted, so `diff` and `merge` check again. `diff` prints the
other changes, names each violation on stderr and fails; denied content never
appears in it. `merge` refuses a selection containing a covered path, and `queue` stops on a layer that changed one. Policies
need Python 3 and guard against mistakes, not against a hostile command.

This is project isolation, not a security sandbox. Paths outside the project
(including symlink targets, external Git metadata and caches), host services
and credentials remain shared. Interrupted runs can leave temporary layers.

### m.todo and m.plan

`m.todo` updates a read-only task panel shown between live tool rows and the
composer during multi-step work (up to 12 short items). Pass one task per
line on stdin to set or replace the list, `add` with tasks as arguments or
on stdin to append new ones without losing progress, `remove` with 1-based
numbers to drop tasks (shifting remaining dependencies), a 1-based number
to mark earlier items done and make that item current, or `done` when
finished. Completed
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

Each task waits for the line above it. When that isn't true, end the line
with the earlier tasks it does need, or `[after none]`, and several can be
in progress at once:

    m.todo <<'LIST'
    Bridge checkout
    Verify and promote bridge
    Release Core
    Release frontend [after 2]
    Verify production [after 3,4]
    LIST
    m.todo 3 4
    m.todo done 4

Running tasks move: three circling dots in Ghostty and Kitty (the composer's
frame shows the same ones while the model thinks), the tool rows'
spinner elsewhere, and a still `▸` once the list is in scrollback. The panel
leaves the dependencies out. When
it's short on rows, running tasks are shown first. Starting a task ticks off what it
waited for and leaves other branches alone. Tasks can only wait for earlier
lines, so a list can't wait on itself in a circle. Plan steps take the same
marker. This tracks the work; it doesn't start anything by itself.

Planning isn't a mode you enter, so there's no `/plan`. The model puts
`m.plan` at the top of a script when it judges the work complex, risky or
ambiguous enough to need an approach first, and cinnamon suggests one in the
cases it can see locally: a prompt that looks multi-part or risky, or says
outright that you want a plan before execution, plus two failing scripts in
a turn that had no plan. The suggestion rides the prompt or a tool result
the model already has to read, and the call stays the model's, since a word
list can't know the change is really one file. Questions, reviews, routine
fixes and asking for a plan alone don't get one.

If the model needs facts, its first script is read-only exploration. The
plan then tops the first script that changes anything, and cinnamon reads it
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

### m.ask and m.inbox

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

`m.inbox` lets the cinnamon agents you're running, in any directory, leave each
other messages. An agent is named after its first prompt, such as
`fix-auth-refresh`, and the model can pick a better name of two or three words
and a line about what it's doing. You can use it from a shell too:

    cmn inbox                                  # who's running, and on what
    cmn inbox send fix-auth-refresh "rebase before you build"

The list groups agents by folder, yours first, because a name alone doesn't
say who's worth messaging:

    mcode — /home/jo/dev/mcode · main · your folder
      59345 agent-list-context (you) · working 4m
          Adding folder context to the agent list
      22085 startup-latency · idle 2h
          okay commit the changes please
          recent edits: src/main.zig, src/ui/interactive.zig

A heading gives the folder's name, its full path and the branch checked out
there, or a short commit when that checkout is detached, so two folders that
share a name still come apart. Under it, each agent has its ID and name, how
long it's been working or idle, its line about the work, the files it edited
last, and its VFS layer or parent where it has one. Your own row and your
parent and subagents are marked as such, and working agents come before idle
ones. Recent edits need tracing on, so an agent without any hasn't
necessarily touched nothing. `owners` prints its candidates the same way.

A busy agent reads its messages with its next request after a tool call, so
they cost no extra turn. An idle session starts a turn for them and keeps your
draft. After 10 such turns in a row, new messages wait, and then they ride
your next prompt's first request rather than starting a turn of their own, so
two agents can't keep each other going. The model is told that a message
isn't from you and can't approve anything, but nothing enforces that. The
transcript shows one row a message, `[mailbox] LEXER_SPLIT > Token.kind is
now Token.tag …`, so agents are asked to lead with the point; the model
still gets the whole text.

Each agent listens on a private Unix socket in `$XDG_RUNTIME_DIR/cinnamon/agents`,
or in cinnamon's state directory without one; there's no background service. Unread messages are
lost when an agent exits or reloads. Muse Code runs its own tools, so its
agents get the same inbox as a shell command, `"$CINNAMON_EXE" inbox …`, with
their identity in the environment. They can't be handed anything mid-turn,
which means their mail arrives once the turn ends, in a session or headless.
Agents using `--no-tools`, `--serve` or `--system-file` don't have an inbox.

### m.web_search providers and filters

`m.web_search` searches the web using the first available configured
provider (`PERPLEXITY_API_KEY`, `ANTHROPIC_SEARCH_API_KEY` or stored
`claude`/`anthropic` or `ANTHROPIC_API_KEY`, stored `chatgpt` Codex,
stored `xai` or `XAI_API_KEY`,
`EXA_API_KEY`, `TAVILY_API_KEY`, `BRAVE_API_KEY`, `SEARXNG_ENDPOINT`, or a
credential-free DuckDuckGo HTML fallback). Pass `--provider P` (including
keyless `exa` MCP when explicitly requested), `--limit N` (1–20), and
`--recency day|week|month|year` before the query; `CINNAMON_WEB_SEARCH_PROVIDER`
sets a default provider. Google-style directives (`site:`, `-site:`, `inurl:`,
`intitle:`, `filetype:`, `after:`, `before:`) are mapped natively where
supported and leniently post-filtered otherwise, relaxing any constraint that
would empty the results.

### Project instructions and permissions

Every `AGENTS.md` from the repository root down to the working directory is
read at startup, if its folder is [trusted](settings.md#folder-trust) or is the working
directory, and placed in the same system context as cinnamon's own prompt,
in every protocol. Several are labelled with their paths, outermost first,
and the model is told that the deeper file wins where they conflict. Outside
a repository only the working directory counts. cinnamon doesn't look in
subfolders. Each file must be under 256 KB, and together they share 256 KB: the
nearest files go first, and cinnamon names any it left out when it starts. One
it can't read is an error in the working directory and is left out and named
further up. Switching models, signing in and `/resume` read them again; if
the working directory's can't be read then, the session keeps the version it
had and says so. This repo's copy states the principle the tools are built
around: a model turn is the expensive unit, so independent work batches,
dependent work waits for its join, and the next turn is saved for evidence
that changes a decision.

In a directory without an `AGENTS.md`, or with an empty one, cinnamon reads its
`CLAUDE.md` under the same rules. Where both have text, only `AGENTS.md` is
used. `@path` imports in a `CLAUDE.md` aren't expanded, and
`.claude/CLAUDE.md`, `CLAUDE.local.md` and `~/.claude/CLAUDE.md` aren't read.

Commands run with your full permissions, without confirmation and without
a sandbox, unless you turn on the [optional one](settings.md#sandbox).

## Usage

    /usage               # remaining plan limits
    /context             # what fills the context window
    cmn usage            # remaining plan limits in the shell
    cmn usage --tokens   # recorded token history
    cmn usage --json     # recorded token history as JSON

cinnamon records the token counts a provider reports for each completed model
response, including plain answers, tool turns and subagents. The report
groups the last 24 hours, the last seven days and all recorded history, then
breaks all of it down by provider, model, inference mode and thinking level,
with a separate row when the provider reported serving a different tier. Cache reads and writes sit inside
input, and reasoning sits inside output, so those subsets aren't counted
twice. When a response doesn't report a count, the report marks the affected
figure with `+` instead of treating the request as free; `--json` also gives
the number of requests behind every figure.

The recorded counts are local history, not a provider's remaining quota or bill. It can't
backfill work from before recording existed, failed or interrupted responses
don't get invented counts, and a provider that reports nothing still shows
up as an unreported request. If a [hedged request](settings.md#hedging-a-slow-first-token)
loses the race but has already reported counts, those count too. Records
live in private JSONL files under the state directory described below, in
`cinnamon/usage/` rather than with tool traces. They include the time,
provider, model, mode, explicit thinking level, any different tier served
and token counts.

Both `/usage` and `cmn usage` show what providers say is left of your
plans: Claude, ChatGPT, Copilot and Antigravity sign-ins, OpenCode Go's
5-hour, weekly and monthly meters, and an OpenRouter key's limit and
spending. Add `--plans` to `cmn usage --tokens` or `cmn usage --json` to
include limits alongside history. Cinnamon asks providers side by side, waits at most eleven
seconds, and keeps the answers for five minutes in `cinnamon/picks/` under the
state directory, shared by every session and by roles set to `auto`. When one
fails, its last answer stays with its age, and it isn't asked again for a
minute. Muse Code and other API keys aren't asked.

`/context` shows the context window as one block of
equal squares, coloured by the system prompt, `AGENTS.md`, tool definitions,
user messages, replies, tool calls and tool results, with free space grey
and a legend alongside or below. Providers count only whole requests, so the split is
an estimate by size, scaled from the last reported input count or from four
bytes per token before there is one. The limit comes from the provider's
model list; if it doesn't give one, the grid shows only what's used.
Antigravity and Mistral Vibe clients report totals rather than a breakdown.
There's no live conversation to show in the shell.

Without `--plans`, `cmn usage --tokens` and `cmn usage --json` read no credentials
and make no network request. `/context` never calls the model. For the grid,
it can fetch the model list, waiting at most 1.5 seconds.
`CINNAMON_TRACE=0`, or `trace` set to `off` in settings, turns usage
recording off along with tool traces. Chat Completions can still ask for
usage when a [spending limit](settings.md#spending-limits) needs it, when
showing token stats, for interactive replies with `auto` thinking, or in
`--no-tools --json` mode. Some strict chat endpoints reject
that optional request field; when one returns 400 or 422, cinnamon retries
the request once without it and remembers the rejection for that process
and its subagents if the retry works.

## Task runtime

### m.batch for independent patches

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
no spaces). It needs Git, Bubblewrap overlay support and Python 3, even for
a preview. It cannot run inside VFS. It is not a sandbox. It rejects overlapping
claims before launching unless you pass `--allow-overlap`, requires a real
patch per child and compares the resulting
`m.vfs diff` file list with the allowed paths. Generated artifacts can fail
this check; keep build outputs outside the source tree. Tasks must be
independent: later workers do not see earlier patches.

By default the batch previews merges and reports retained workspace IDs.
Use `m.vfs diff ID -p` and selective `m.vfs merge ID --apply PATH...` after
review. Alternatively, starting the batch with `--apply` preflights all
results before applying in input order; a late write failure can leave
earlier merges in place. With or without `--apply`, `--verify 'zig build test'`
checks the combined patches once in a scratch source tree before any parent
writes. A failed check stops the batch. Check the integrated result with `m.verify` and
remove retained layers with `m.vfs destroy ID` when no longer needed.

### Best of several attempts

When a command can tell whether a change is right, one call can try it
several times and hand back a single patch to review:

    m.agent --attempts 3 --verify 'zig build test' <<'TASK'
    Fix the race in src/pool.zig.
    TASK

cinnamon takes one copy of the project, forks it 2 to 5 times and gives each
child the same task. The copy is a `--source` snapshot in Git and a
`--snapshot` elsewhere; pass `--snapshot` when the check needs `.git` or
ignored dependencies. `--vfs`, `--worktree` and `--shared` are refused because
they don't give every attempt one fixed starting point. Up to four attempts run
at a time, as in `m.batch`, and a fifth takes the first free slot.

The check runs in a fork of each finished layer, from the same directory
as the script. That fork is then discarded, so build output and anything else
the check writes never reaches the patch. Each attempt passes, fails or runs
out of time on its own.

The smallest passing patch wins, counted in added and removed lines. Files
Git ignores and the build and cache folders `--source` omits don't count; the
result names them. Two things come before size. An attempt that leaves existing
tests alone beats one that doesn't, and fewer binary files beat more.
An existing test means a file in a folder such as `tests` or with a name such as
`test_x.py`, `x_test.go` or `x.spec.ts`, a script the check itself runs, or a
changed test block inside a source file. New test files are fine. This is a
guess from names and lines: it can't see a check weakened through a build file
or an ordinary helper, so still read the patch.

The result is the winner's answer, its layer ID and size, any warning about
changed tests, one line per losing attempt and the `m.vfs` commands to review
and merge. Losing layers are destroyed unless you pass `--keep`. Nothing merges
by itself. If no attempt passes, the call fails with the end of each output
and keeps every layer that has changes.

Attempts stop a few seconds before `execute`'s timeout, so those that finished
still count; raise that timeout for real work. `--attempt-timeout SECONDS`
stops each one sooner, child and check together, and is the only limit with
`--async`. Processes an attempt leaves behind are stopped with it. Cancelling
the script stops everything at once and leaves the layers, whose IDs are
printed first; see `m.vfs list`. An attempt can't start attempts of its own.
Every attempt is a full subagent, so three cost about three times as much.

`m.inbox owners PATH` lists other live agents with recent edits to a path.
`m.inbox send-owner PATH TEXT` routes only to a unique matching editor, never
to self or across working directories or VFS IDs. Nobody has to remember to
ask, though: a native edit, write or patch checks the same registry itself and
adds a one-line warning naming the other agent to the result the model already
reads, so spotting a collision costs no extra turn. The warning never blocks
the change, since a recent editor may be idle, and a missing or corrupt
registry never fails one either. It doesn't cover unmerged VFS layers, whose
changed paths the registry doesn't name. This is best-effort history, not a
lock. Native edits and applied merges publish up to eight recent entries when
tracing is enabled. Both commands also work as `cmn inbox ...`.

### Prompt cache routing

Cinnamon requests native prompt caching by default. What it sends depends on
which provider handles the request, including when a fallback model races it:

- ChatGPT Codex, OpenAI Chat Completions and Responses, Mistral, Fireworks,
  Together and OpenRouter get a random `prompt_cache_key`. For OpenRouter
  models named `anthropic/claude-*`, cinnamon also requests automatic
  ephemeral caching with top-level `cache_control`.
- xAI Chat Completions gets `x-grok-conv-id`. OpenCode Go keeps its required
  `x-opencode-session` header.
- Claude subscriptions and the Anthropic API mark the system prompt, last
  tool (if present) and latest eligible message block for ephemeral caching.
  Anthropic-compatible custom endpoints keep their existing message and
  tool markers and plain system string for API keys.
- Other providers use their own automatic caching where available. Cinnamon
  doesn't create separately stored caches or request extended retention.

Changing the [thinking level](providers.md#thinking) can change the request
fields even when the conversation ID stays the same. Whether the provider
reuses a cached prefix is up to the provider.

The optional routing hints above are restricted to official endpoints.
The identifier stays stable across turns and compatible model switches at
one endpoint. New conversations, provider changes and restored sessions get
fresh identifiers. They aren't saved in conversation history or request logs.
If a primary request gets HTTP 400 or 422 naming a cache hint in the request
body, cinnamon retries without the optional hints. After a successful retry,
it warns once and omits them for that connection configuration.

To disable optional routing keys, the xAI header and OpenRouter hints for a
comparison, run:

    CINNAMON_PROMPT_CACHE_KEY=0 cmn --provider chatgpt
    cmn trace analyze --last 5

This doesn't turn off Anthropic breakpoints, OpenCode Go's required header
or automatic caching. Cache writes may cost more than ordinary input, and
providers decide whether a prefix qualifies for reuse.

With tracing enabled, `prompt_cache_routed` records only whether the attempt
included the key. The analyzer separates routed and unrouted attempts for the
parent and its children. Route-level cache ratios and first-content times use
successful attempts only. Older records without the flag stay out of both
buckets. Compare similar workloads with routing off and on; a routed attempt
alone is not evidence that the provider served cached tokens.

### m.inspect and m.context

Inside `execute`, `m.inspect SYMBOL PATH.zig...` looks up a Zig identifier
in explicit files using the Zig parser, without building the project:

    m.inspect switchModel src/agent/agent.zig src/ui/interactive.zig

It lists declarations, direct container members and candidate calls, references
and tests. Matching uses tokens, not resolved types: unrelated symbols of the
same name can appear. Comments and strings are not matches. Pass at most 32
files of up to 1 MiB each. Results are capped per category. No matches, a
parse error or a skipped file gives a nonzero exit status.

Inside `execute`, `m.context [--blame] PATH [SYMBOL]` gathers a bounded
pre-edit bundle in one step: risk/test flags and line count, recent `git log`
(plus a short `git blame` window around the symbol with `--blame`), symbol
declarations and repo callers (or a file outline when `SYMBOL` is omitted), and
related test files.

### Analyzing task traces

    cmn trace analyze --last 5
    cmn trace analyze --last 20 --json

This offline report groups requests and tools by task (legacy files by run).
It reads local history across projects, newest activity first; the default is
20 tasks, maximum 1000. Root wall time spans the first to last root event.
Child work is separate: do not add it to parent time. Request counts include
retries. Cache percentages use only paired provider counts; shared prefix
is an estimate from matching 512-byte blocks of consecutive request bodies
(up to 1 MiB), not proof of provider caching. No body or hashes are logged.
The report omits commands and output but may show sensitive file names.
It separates root and delegated edit paths, and times the end of the first
root tool call reporting a native write, not the precise instant of the edit.
The shared-prefix counter counts zero cache reads among requests reporting
both token counts and at least 8 KiB of identical serialized prefix. This is
a diagnostic threshold, not a provider caching rule.

A new user or idle inbox turn gets its own task ID. Goal continuations in
one process reuse the goal ID. Synchronous and background children inherit
`CINNAMON_TASK_ID` and keep their own span IDs. Task identity is trace-backed;
turn numbers are process-local. `CINNAMON_TRACE=0` disables this recording.
For tool-enabled cinnamon prompts the startup hints include PATH availability
of git/rg and selected project names, not a recursive index or file bodies.

### m.verify and cached checks

Inside `execute`, `m.verify unit zig build test` runs the given command and
returns its status. Use a short non-sensitive label. Reports show observed
exit codes, `write`/`edit`/`patch` paths and `m.todo done` where available.
When a tool changes code and no `m.verify` has passed since, the model can
get a note saying so. Run `m.verify` in `execute` after direct file edits. A
failed or trivial check, or one an edit overlapped, does not count. Files such
as Markdown and images are skipped, and an active `/goal` keeps its own gate.
The note rides on a result the model reads anyway, and never blocks an answer.

A passing check in a Git tree is kept by its inputs, so the next script
doesn't pay for the same build or suite again. The fingerprint covers the
command and the program it resolves to, the directory and environment, HEAD,
the index, refs and configuration, and the contents of every changed,
untracked and individually ignored file. Unchanged tracked files aren't read,
because HEAD and the index already name them, which keeps even a large tree
at a fraction of a second. A hit prints one cached-pass line and still records
the check under the label the script used. Only passes are kept, the tree has
to fingerprint the same after the run as before it, and any doubt — no
repository, a conflict, submodules, an unreadable file, stdin, a shell
function, output redirected to a file — means the real command runs.
Entries live a day in a private directory under the user's cache, hold no
output or arguments, and are bounded in number.

The boundary is worth knowing. Ignored directories such as build caches and
installed dependencies count by name rather than by contents, since hashing
one would cost more than the check and the check rewrites it anyway. Files
outside the tree, the clock and the network aren't inputs either, and a hit
doesn't recreate anything a build would have written. `m.check` goes through
`m.verify` in the experimental `CINNAMON_HARNESS=verify` harness only; the
default harness provides `m.verify`, not `m.check`. Put
`CINNAMON_NO_CHECK_CACHE=1` before the command when a check depends on
anything outside that list. The forced run
refreshes the entry, and a failure it finds drops the stale pass.

`m.check --fast` is the lane for the middle of a fix loop, where the whole
suite is right before you finish and wasteful every time you touch a file. It
compares the working tree with HEAD and picks the tests a change probably
touches: for Python, the test files whose imports reach a changed module,
transitively, and for Go, the packages with tests that reach a changed
package, keeping test imports apart from ordinary ones. The picked tests run
through `m.verify` under their own command, so the cache above holds a subset
exactly as it holds a suite. Selection is bounded in files, bytes and time,
and it gives up rather than maps a tree it can't map cheaply.

Honesty matters more than coverage there, because static imports miss dynamic
loading and data a test reads by name. A subset says so before it runs and
again afterwards, cached or not, and in the evidence it is its own outcome:
passing one doesn't settle the unchecked note, satisfy a goal check, or read
as a pass in a summary or a trace, though failing one is a real failure. Where
the mapping isn't sound, the lane runs the full suite and says why. That covers
Zig and Rust, whose compile is the expensive part anyway, as well as build
files like `pyproject.toml` and `go.mod`, a changed file no test reaches, a
clean tree, and anything it can't establish. A plain `m.check` hasn't changed
at all.

### Edit warnings and diagnostics

Two edit warnings appear at most once each per turn and never both on
one result. When a turn changes or removes lines in an existing test file and
also changes other code, the agent is asked to confirm that the request calls
for the test change, and to mention it. New test files and added tests don't
count. When a check has passed on an edit of about 150 or more code lines, or
on one whose path names a sensitive area such as auth, payments or migrations,
the agent is told that `m.agent --role review` is an option. cinnamon never
starts that review itself, and says nothing if one already ran, in a subagent,
or during a `/goal`. Merged layers don't report line counts, so there only the
path can prompt a review.

When `write` or `edit` adds a named function in Zig, Python, TypeScript,
JavaScript, Go or Rust, cinnamon looks for one elsewhere in the project that
likely does the same job. A match adds one line to that result with its place,
callers and test. It compares names, the calls and constants in both bodies,
and the shape of the code, so a match is a hint rather than proof, and most
rewritten duplicates are missed. Methods, tests, samples, vendored, generated,
hidden and Git-ignored files stay out, as do exact copies under the same name,
which are usually moves. There are at most two such notes a turn. The search
runs nothing from the project, and gives up without a word at its time limit
(120 ms), 4,000 files or 24 MiB.

These are best-effort shell reports, not an audit log: arbitrary shell writes
are not tracked, child paths can be isolated, and a completed checklist does
not certify that every requirement was met. Closing a checklist in the same
turn as a plan echoes its short verification target to the model. With tracing
on, incoming mail also carries up to eight recent native edit paths from
this conversation, so a task switch need not erase attribution. This reminder follows the saved conversation on resume, reload and compatible
model switches, and resets for a new conversation.

In an interactive session, a result can also end with up to five compiler or
type errors its edits caused, from the [language servers](extending.md#language-servers)
already running for colours. Only errors the file didn't have before are called
new. A file with nothing to compare against gets its errors as they are now.
The wait is under 250 ms for all files together, and there is none without an
edited file that a running server handles, or while that server is resting. An
answer that is late or about older text is left out, so no note doesn't mean no
errors. `typescript-language-server` waits about 350 ms before it checks, so
its errors show when the script runs that long after its edit, as with a
check. A server that keeps missing the wait is waited for less and less often.

### m.agent background jobs

`m.agent --async NAME --deliverable patch` launches a tmux job and reports
completion and the output tail via inbox. Wait before ending a one-shot run.
Async launch from inside VFS is unsupported. The default deliverable is
`answer`; `patch` requires an isolated workspace and fails on no changes.
Review retained files: a changed file is not evidence of correctness, and
nothing merges automatically.

## Tool traces

In v1, tool tracing is on by default while the format settles. That matters:
scripts and their output can contain secrets, and cinnamon keeps them in a local
record for later inspection or export. Set `CINNAMON_TRACE=0` for one run,
or run `cmn settings set trace off` for every run, to turn traces and
usage recording off:

    CINNAMON_TRACE=0 cmn -p "fix the failing test"

Each agent process that completes a tool call gets its own private
(`0600`) JSONL file under `$XDG_STATE_HOME/cinnamon/traces/`, or under
`~/.local/state/cinnamon/traces/` when `XDG_STATE_HOME` isn't an absolute
path. One versioned object covers each tool call the agent handles,
including direct `read`, `write`, `edit` and `patch` calls as well as
`execute` and `search`. Failed, malformed and interrupted calls count too.
Each record carries the call's ID, run and parent IDs, depth, working
directory, provider and model, start time and
elapsed milliseconds, tool name, arguments, `ok` and the result text, not
image attachments. It can also include edited paths, checks and checklist
completion. Helpers inside `execute` don't get separate records. Cinnamon
doesn't add prompts, reasoning or credentials, but arguments and results
can themselves contain sensitive text: a file's contents, for instance,
or a subagent's task.

Request timing lives beside it under `requests/`, one record per HTTP
attempt rather than per logical model request. It records when connection
setup began and the monotonic offsets for response head, first SSE event,
first text, reasoning or tool content, protocol finish, and attempt end.
Refused, interrupted and transport-failed attempts stay in the log, with
status when one arrived, planned retry delay, connection reuse, whether a
[hedge](settings.md#hedging-a-slow-first-token) started and whether the fallback answered, request
size, token counts on success, and the same depth, directory, run and parent IDs as
tool traces. It doesn't contain prompts, reasoning, response text or
credentials.

Subagents write separate files, so parallel work can't interleave lines.
Their records share the root `run_id` and name the spawning call in
`parent_id`. The logs stay local until you delete them. If cinnamon can't
write a trace, it warns once on stderr and continues the run.

### Replaying a run

    cmn trace list                 # runs from this directory, newest first
    cmn trace list --all --last 50 # every directory
    cmn trace replay               # the latest run from this directory
    cmn trace replay 3f2a91 --json # one from the list

`cmn trace replay` shows one run as a timeline of model turns, tool calls and
subagents, splits its wall time between model and tools, and lists where
time may have been lost. The report counts direct file calls and `search`
as scripts too. It reads the local logs and calls no model. RUN is the
start of a task ID, as `cmn trace list` prints, or of a `run_id`, which covers
everything that process did. Records from before cinnamon stored a directory
appear only with `--all`; replay them by ID.

Each entry under the timeline is marked `recorded` or `estimate` and says
what it rests on. JSON output has the same entries under `findings`:

- `failed_script`, `model_retry` and `idle_gap` (10 seconds or more) come
  straight from the logs. Why a gap happened isn't recorded.
- `failed_edit` starts from the edit's own error. Time to the later script that
  edited the path is an estimate, since it can include other work.
- `batchable_scripts` is an estimate: scripts in consecutive turns that
  succeeded, are fully understood, and touch separate paths, where no later
  path or search word appears in earlier output. Its time is the model turns
  between them. The model may still have had a reason the logs don't hold.
- `repeated_read` is an estimate: the same lines read again with no recorded
  edit between. Writes by ordinary commands aren't recorded, so it says when
  some ran, and it gives up after one that commonly changes files. It can't
  see that compaction dropped the first copy.
- `turn_wait` is time between turns, probably spent waiting for you.

Entries can overlap, so their times don't add up to a saving. A script with
a loop, variable or unfamiliar command supports no claim, so the list is a floor
rather than a full account. Subagent time is reported apart from the parent's.

Default output names files, directories and familiar programs, but no arguments, search
patterns, tasks or output. `--full` adds tool arguments, output and each
subagent's steps, which can hold secrets. Replay keeps at most 64 MiB of
arguments and output. Damaged records are skipped and counted, as are lines
over 4 MiB.

To export a JSON fixture from a run ID or a JSONL file, use:

    cmn trace capture 3f2a91 --out run.json

Omit `--out` for stdout. Redaction is on by default; `--raw` disables it.
Inspect the fixture before sharing it: pattern matching can't catch every
secret or tell which source files are private. To inspect the original tool
logs or remove them (not the separate request and usage logs):

    jq -s 'sort_by(.started_ms)[] | {started_ms, depth, name, ok, elapsed_ms, output}' "${XDG_STATE_HOME:-$HOME/.local/state}/cinnamon/traces/"*.jsonl
    rm -r "${XDG_STATE_HOME:-$HOME/.local/state}/cinnamon/traces"

## How it stays small

For direct HTTP providers, cinnamon keeps the serialized conversation in
a growing buffer. On an ordinary turn it appends the new messages and
finishes the request without serializing the whole history again. The stable
prefix gives providers a chance to reuse cached input. Compaction and model
switches can rebuild the history; `/new` starts over.

Cinnamon itself is single-threaded. Parallel jobs run in child processes.
By default `execute` keeps the last 50 KiB of command output. A scratch
arena holding one reply and its tool results is reset each round trip.

`/undo` needs to know the files before and after each turn. A child of cinnamon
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
interrupted, and calls that never ran still get results. If cinnamon itself
crashes, it puts the terminal back before the usual panic message or core
dump.

## Measured

On this machine, `--release=small`, after a live Groq turn that used a
tool:

| | cinnamon | pi | jcode (published) |
|:--|--:|--:|--:|
| Binary | 4,015,392 B static | 165 MB package | — |
| `--help` startup, median | 0.2 ms | 361 ms | — |
| 1 session, PSS | 1.04 MiB | 113 MiB idle | 56.09 MiB |
| Each additional session | 0.48 MiB | — | 0.67 MiB |

Five concurrent cinnamon sessions totaled 2.94 MiB PSS. The comparison isn't
like-for-like: jcode's numbers come from its December 2026 five-turn
scripted benchmark, and both jcode and pi do far more than cinnamon does
yet. cinnamon needs no shared background server to get there, though — each
session is an independent process, and the executable's pages are shared
by the kernel.

cinnamon's binary size and startup were remeasured on December 30, 2026. The memory
figures come from an earlier, smaller build.

`bench/ab_test.py` compares harness changes on fixed tasks. Correctness is a
gate; how large, focused and reviewable each change was is reported beside it
and can't move it. The runner can also compare two builds and export correct
pairs for blind review. See [code quality](../bench/README.md#code-quality).

## The TUI library

The terminal code is a standalone Zig library, exported as `tui` from
`build.zig`, and cinnamon's prompt and live output use it throughout. To use it
from another project, add this repository as a dependency in
`build.zig.zon`, then wire the module up in `build.zig`:

```zig
const cinnamon = b.dependency("cinnamon", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("tui", cinnamon.module("tui"));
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
multiline inline prompt cinnamon uses, with history and completion. There's a
worked session example at the top of `src/tui.zig`.

Everything runs on Linux with the Zig standard library alone: no libc, no
threads, no allocation per frame once the largest frame has been drawn.
