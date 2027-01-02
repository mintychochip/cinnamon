# Script tool reference (/two-tools-and-where-the-turns-go)

<a id="two-tools-and-where-the-turns-go" className="command-anchor" />

Every model round trip is expensive. Sairen keeps its tool surface small — two script tools (`execute` and `search`) plus four structured file tools (`read`, `write`, `edit`, and `patch`) in the default harness — so related work runs together in one script instead of one turn per call.

The prompt lists only the script helpers' signatures, which is usually enough to write the script immediately. When it is not, `search` ranks the same catalog by name and by meaning (for example, `"fix a typo"` finds `edit`) and returns the usage, example, and argument schema omitted from the prompt. Adding a capability grows the prompt by one signature instead of a full schema, and history stores only the output the script prints rather than every intermediate result.

### At a glance [#at-a-glance]

| Surface | Kind | What it does |
| --- | --- | --- |
| `read`, `write`, `edit`, `patch` | Direct structured calls | In-process file reading and editing (not Bash functions) |
| `execute` | Script tool | Runs one fail-fast Bash script with `m.*` helpers beside ordinary commands |
| `search` | Read-only catalog tool | Finds helper documentation by name and meaning; never executes helpers |
| `m.parallel`, `m.guide` | Scheduling helpers | Run independent commands together, or stop early with evidence for a turn |
| `m.agent` | Delegation helper | Spawns a fresh Sairen child process with explicit workspace isolation |
| `m.vfs` / `sairen-vfs` | Workspace helper & CLI | Lists, diffs, merges, queues, forks, checkpoints, and destroys layers |
| `m.todo`, `m.plan` | Progress & planning | Live task panel and in-script plans validated before mutating commands run |
| `m.ask`, `m.inbox` | Interaction & mail | Pause an interactive script for user input, or message other live agents |
| `m.web_search` | Web search | Searches via the first configured provider with directive filtering |

## File tools and stale reads [#file-tools-and-stale-reads]

### Hash-anchored patches [#hash-anchored-patches]

For line-based edits, call `read` with `hash: true` (`path`, `offset`, `limit`) and copy its `LINE#hhhh` anchors into `patch`:

```json
{"path": "src/config.zig", "patch": "@ 42#a3f1,43#0e2b\nconst timeout = 60;\n"}
```

| Syntax | Action |
| --- | --- |
| `@ 42#a3f1` | Replace a single line. |
| `@ 42#a3f1,43#0e2b` | Replace a block (copy every changed line's anchor). |
| `@ -42#a3f1` | Delete line(s) (prefix with `-`; copy every deleted line's anchor). |
| `@ +42#a3f1` | Insert after line 42 (`@ +0` prepends to the file). |
| `@ move 42#a3f1-43#0e2b after 0` | Move a block with no body, checking both endpoints (`0` prepends; replace with an anchor to insert after it). |

`patch` validates every hunk before writing; stale anchors fail with fresh context. These short fingerprints are an optimistic check, not a lock. Plain `read` and exact-text `edit` continue to work normally.

### Stale-read tracking [#stale-read-tracking]

Sairen remembers line reads (both plain and `hash: true`) along with whole files the model wrote. Before making a request it was already going to send, it checks whether any tracked file changed — so an edit from your editor or another agent does not cost an extra turn of rereading.

- **Small change to read lines:** Arrives as a unified diff with a bit of context.
- **Change elsewhere in the file:** Named without its text, since line numbers may have shifted even though the lines the model read did not.
- **Deleted file:** Receives its own note.
- **Large, binary, unreadable, env, or secret-bearing file:** Gets a plain instruction to reread instead of raw bytes.
- **Model's own `edit`, `patch`, and rename edits:** Advance the baseline so they never bounce back as external edits.

Tracking covers only what Sairen can honestly observe: `cat`, `grep`, and `sed` inside a script do **not** count, nor do `m.inspect`, `m.context`, or the experimental symbol, outline, and match reads. Edits made outside native tools inside a script can therefore show up as external changes.

| Limit | Value |
| --- | --- |
| Tracked files | 48 max (LRU eviction) |
| Baseline size | 512 KiB per file, 8 MiB total |
| Diff caps | 4 KiB per file, 12 KiB per request |
| Cost when unchanged | One `stat` per tracked file |
| Persistence | In-memory for one conversation only (dropped on compaction, resume, and model switch) |

## Fast paths for Bash commands [#fast-paths-for-bash-commands]

Familiar commands keep their standard names. `execute` loads only the fast paths mentioned by the script, so simple navigation like `cd src && ls` and literal pipelines like `grep -n needle data | head -1` skip parsing the agent and scheduling helpers. Bash still runs `cd` and `pwd` in process so `CDPATH`, symlinks, and `cd -` behave normally.

For literal file inspections, one supervised Zig child can run up to eight newline-separated pipelines of up to four commands each, passing bytes in memory. In `grep -n needle file | head -20`, a simple literal scan stops after 20 matching lines. A miss still sets the pipeline status even when a downstream `wc -l` prints `0`. The parent keeps normal output limits, cancellation, and timeouts.

Before running, the child checks the environment and command resolution. If any stage declines or exceeds the 128 KiB staging limit, it discards pending output and replaces itself with the original Bash invocation. Expansions, redirections, and stateful commands stay with Bash from the start.

| Command(s) | Fast-path scope |
| --- | --- |
| `basename`, `dirname` | Common single paths without spawning a subprocess. |
| `ls` | Single directory with `-1`, `-a`, or `-A` and bytewise sorting (`C`, `POSIX`, or `C.UTF-8`). Long listings and other locales use system `ls`. |
| `grep`, `cat`, `head`, `tail`, `wc`, `sed -n`, `sort`, `uniq`, `cut` | Zig workers on small regular files (128 KiB total; `grep` reads up to 1 MiB) for literal `grep`, numeric `sed -n` print ranges, bytewise `sort`/`uniq`, and single-field or `-b`/`-c` `cut` (`cut -c` declines non-ASCII input). `grep` lives in `src/tools/fast/grep`. |
| `grep` (`.`, `-E`, `-r`) | Small linear-time subset of extended expressions; `grep -r` searches one directory in GNU order with bounded files and output. Anything uncertain falls back to system `grep`. |
| `find` | Single starting directory with `-name`, `-path`, `-type`, `-maxdepth`, `-mindepth`, and `-print`. Other predicates and actions use system `find`. |
| `head`, `tail`, `sed -n` (larger files) | Read only the requested edge for finite numeric ranges. Line reads start at 4 KiB and grow to 128 KiB; if the window cannot prove the answer, the original command takes over. |
| `wc -l file`, `cat file \| wc -l`, `tail -n +N file \| wc -l` | Count newlines in 32 KiB chunks for regular files up to 64 MiB without buffering the full intermediate stream. |

Unsupported forms (including streams and complex regexes) fall back to system commands, and workers can fall back only before writing output. Existing shell functions and custom executables on `PATH` always win. Use `command ls` to bypass once, or start Sairen with `SAIREN_FAST_SHELL=0` to disable command wrappers entirely.

### Checking parity and running the A/B benchmark [#checking-parity-and-running-the-ab-benchmark]

```sh
zig build -Doptimize=ReleaseFast
python3 bench/fast_shell.py --check
python3 bench/fast_shell.py --repeat 1 --rounds 31
python3 bench/fast_shell.py
python3 bench/native_pipeline.py --rounds 21
python3 bench/native_pipeline.py --compare-shells --rounds 39 --csv /tmp/shells.csv
```

The pipeline benchmark rotates three implementations — stock commands, the previous Bash wrappers, and the single native child — checking complete script output and exit status, including a mixed six-pipeline workload. It measures process startup and command execution, not a full model turn. For optional alternative shells, see [the comparison protocol](https://github.com/mintychochip/sairen/blob/main/bench/README.md#shell-comparison).

The `fast_shell` benchmark compares full helper setup with stock Bash/GNU commands against the optimized setup in `C.UTF-8`, validating stdout, stderr, and status before alternating timed batches. Pass `--baseline /path/to/previous/sairen` to compare two builds supporting `shell-prelude`; both must still match stock commands. Use one call per shell for startup cost and the default batch for repeated commands. Times include Bash startup, not model calls or prelude generation — check both before widening a fast path.

## m.parallel and m.guide [#mparallel-and-mguide]

Scheduling lives inside the script because only the model knows which work is truly independent. Jobs in an `m.parallel` block start concurrently and return output in the order written regardless of finish order.

Statements fail fast with `pipefail`, and any failed job ends the script after the block joins so dependent work never runs on a partial result. `head` closing a pipe early is not treated as a failure — it requested a prefix and got one. When command output must decide what happens next, `m.guide` stops the script and hands that evidence back for a turn:

```bash
m.parallel <<'JOBS'
grep -n foo src/a.zig || true
---
grep -n bar src/b.zig || true
JOBS
out=$(zig build test 2>&1) || m.guide 'tests failed' <<<"$out"
```

## m.agent and workspace isolation [#magent-and-workspace-isolation]

`m.agent` runs this same binary on a self-contained task rather than maintaining a second agent loop in-process.

- **Model and auth:** Inherits the parent's provider and model, uses a [role](./settings.mdx#model-roles), or accepts explicit `--provider` and `--model` flags. Each child resolves its own credential, so the script needs no key.
- **Context and limits:** Starts with the system prompt and `AGENTS.md` (not the parent's conversation), cannot ask user questions, and returns its final answer plus any retained workspace path. Delegation stops two levels deep.
- **Concurrency and cancellation:** Place multiple children inside `m.parallel` to run them together; simple reads and commands belong in the parent script. A synchronous child shares the script's timeout and process group, so canceling the parent stops its work too.

### Choosing an isolation mode [#choosing-an-isolation-mode]

Configure the default workspace for new subagents (including async jobs) under `/settings` -> **Isolation** (or `/settings isolation`), or from the terminal with `cin settings set isolation worktree`. This never moves the main session. Choices are `auto` (default), `worktree`, `vfs`, `snapshot`, and `shared`; explicit flags override the setting for one launch.

In `auto`, non-Git directories are shared. In Git, `auto` prefers a live copy-on-write workspace when Bubblewrap advertises `--overlay-src` and falls back to a detached Git worktree otherwise.

| Flag / Mode | What the child sees | Requirements & key behavior |
| --- | --- | --- |
| `--vfs` | Live copy-on-write OverlayFS view of the same absolute path, cwd, local edits, untracked files, and ignored dependencies (overlays cwd outside Git). | Requires Bubblewrap with `--overlay`, user namespaces, and kernel OverlayFS. Unchanged files reflect live parent edits (not a frozen snapshot). Parallel agents get independent layers; nested agents start from their parent's view. Failed mounts abort — never retry in shared. |
| `--source` | Frozen **Git source snapshot** copying tracked working files (including dirty versions) and nonignored untracked files. | Requires Git. Omits Git metadata, nested repos, and common untracked build/cache trees. Budget: 512 MiB (min 4 KiB per entry). Not atomic — pause concurrent writers. Per-launch flag only. |
| `--snapshot` | Full private copy (`cp -a --reflink=auto`) of everything, including ignored files, caches, and `.git`. | Rejects trees over 512 MiB apparent size rather than falling back to live mode. Not atomic — pause other writers. External symlink targets and linked-worktree Git metadata remain outside the copy. Also via `m.vfs create --snapshot`. |
| `--worktree` | Detached Git worktree without local edits (Git default without Bubblewrap overlay support). | Changed worktrees are retained: review with `git -C PATH status` and `git -C PATH diff BASE`, then run `git worktree remove PATH`. Started in a subfolder, ancestor `AGENTS.md` files above it are omitted because copied folders are not trusted. |
| `--shared` | Writes directly to the caller's files. | Default outside Git. |

## m.vfs layers, merges and checkpoints [#mvfs-layers-merges-and-checkpoints]

Empty agent layers are deleted automatically. When a child writes files (even if it fails), the result reports a workspace ID and its `/tmp/sairen-vfs.*` path. The registry reads metadata directly from each layer, so IDs survive session restarts (though not `/tmp` cleanup).

The separate `sairen-vfs` binary installed by `zig build` manages the same layers from any terminal — substitute `sairen-vfs` for `m.vfs` (for example, `sairen-vfs diff ID`).

### Command reference [#command-reference]

```bash
m.vfs list                                 # this OS user's layers across projects
m.vfs inspect ID                           # root, creator agent, parent ID, creation time
m.vfs diff ID                              # added, deleted and modified files
m.vfs diff ID -p                           # patch for review, including ignored files
m.vfs merge ID src/main.zig                # preview a snapshot merge
m.vfs merge ID --apply src/main.zig        # explicitly update the parent
m.vfs queue A B --verify 'zig build test'  # try layers in order, in a scratch
m.vfs run ID git status                    # run at the original project root
m.vfs ID cat src/main.zig                  # shorthand for run; full layer paths also work
m.vfs fork ID                              # new independent layer from ID's current state
m.vfs checkpoint ID [NAME]                 # save the current state, print its name
m.vfs checkpoints ID                       # saved states; "current" is where edits began
m.vfs rollback ID [NAME]                   # discard edits, return to a saved state
m.vfs destroy ID                           # permanently discard all private changes
```

### Merging and `/review` [#merging-and-review]

In chat, [`/review`](./slash-commands.mdx#slash-commands) shows these same layers as diffs and applies them hunk by hunk. It runs the merge helper in a child of Sairen (`src/tools/vfs_review.bash`), costs no model turn, and is not in the script catalog. For live layers it uses `baseline` — a list of inodes and change times captured when the layer is created (about 0.4 s at most) and shared by forks (`src/tools/vfs_baseline.zig`). Dirty pages are flushed first, write-protecting them so later edits through an old memory mapping still advance the change time.

`merge` runs a Python 3 and Git three-way merge from a snapshot into its original parent:

- Review `diff` first and select exact root-relative paths of regular text files.
- Additions and deletions require the parent directory to exist in all three views.
- Divergent add/add and edit/delete pairs conflict by default; pass `--conflict ours` to favor the parent or `--conflict theirs` to favor the layer (same options in `queue` and `m.batch`).
- Child mode changes, symlinks, and `.git` paths are rejected.
- Without `--apply`, `merge` only reports what would merge. Conflicts during preflight leave the selection untouched.
- Replacement is atomic per file, not transactional — avoid concurrent writers. Parent permission bits are preserved; ownership and extended metadata are not copied. The Git index and snapshot remain unchanged.

### Queuing multiple layers [#queuing-multiple-layers]

`queue` tests merging several layers together in one call instead of merging and checking each one separately. It copies the current parent into a `/tmp` scratch tree (full copy by default, or Git files only with `--source`), applies each layer's changed files outside `.git` with the same three-way merge, and runs the quoted `--verify` command at the project root after each layer (or once at the end with `--final-only`).

- Only `--snapshot` and `--source` layers can queue, all from one project and your current workspace.
- Busy layers refuse before anything is copied, and read-only/deny policies refuse covered paths before applying or showing them.
- On the first conflict, policy refusal, or unsupported change (binaries, symlinks, mode changes, missing directories), `queue` stops without running `--verify` for that step, leaving earlier layers in the scratch.
- On a check failure, it names the layer that broke it, shows the tail of the output, and leaves later layers untried. Verify runs on a throwaway overlay so build outputs never reach the next layer or diff, and stray processes do not outlive it.
- `queue` does not verify the untouched parent first — if the first layer fails, check whether the parent already fails.
- The parent is never written automatically. A failing queue keeps its scratch and prints the path for inspection (delete it when done). When all layers pass, it prints the combined diff against the starting parent and removes the scratch.

### Diffs and reusable layers [#diffs-and-reusable-layers]

Check layer modes with `m.vfs list`. `diff` compares the merged tree against the captured copy in snapshot mode, or against the **current** parent in live mode, using `git diff --no-index` with pathspec support (tested on Git 2.53), even outside repositories. It scans the whole tree including ignored files (excluding `.git`). Always inspect filenames before requesting `-p`, as ignored files may contain secrets. Git does not report empty directories or all file metadata.

To create a reusable layer without launching an agent, run `id=$(m.vfs create)` from the project (it uses the Git root or current directory outside Git). `m.vfs run "$id" COMMAND` opens it for writing, with `flock` preventing concurrent runs or destruction while busy. Reopen nested layers from their parent view: the parent ID records provenance, not a saved copy of lower files. Save wanted changes explicitly before destroying a layer, and never copy `upper/` wholesale because it contains OverlayFS deletion markers.

### Forks, checkpoints, and rollback [#forks-checkpoints-and-rollback]

- **`m.vfs fork ID`** creates an independent layer starting at `ID`'s current state with the same project, mode, baseline, merge parent, and file policies. Neither layer sees the other's later edits. Nothing is copied: current changes become a shared read-only directory and both layers get an empty upper directory. Destroying a layer preserves only directories still read by forks; the last fork cleans them up. `diff` and `merge` on a fork compare against the original baseline, including inherited edits.
- **`checkpoint`** saves the current state without copying (default names `c1`, `c2`, ...). In live mode only the layer's own changes are saved; untouched files still follow the parent.
- **`rollback`** discards unsaved edits permanently and returns to the last checkpoint/rollback or `start` (for a fork, `start` is the forked state), while keeping all checkpoints so you can jump to a later one again.
- All three refuse a busy layer. One state can stack at most **32** saved change sets; past that, fork and checkpoint fail until you roll back or start fresh.

### File policies [#file-policies]

Set policies at layer creation; they inherit to forks and layers nested inside for the same project:

```bash
m.vfs create --source --read-only docs --read-only '**/*.lock' --deny '**/.env'
```

Patterns are root-relative and case-sensitive: `*` stays inside one directory, `**` crosses directories, and a match covers everything underneath. Deny wins over read-only, and `.git` cannot be covered.

`run` mounts existing matches read-only or hides denied ones behind an unopenable entry, stopping if a tree walk finds more than 256 separate matches (name the directory instead). Files created during the command and symlinks are not mounted, so `diff` and `merge` recheck them: `diff` prints allowed changes, reports violations on stderr, and fails (never showing denied content); `merge` refuses selections containing covered paths; `queue` stops on layers that changed one. Policies require Python 3 and guard against mistakes, not hostile commands.

<Callout type="warn">
This is project isolation, not a security sandbox. Paths outside the project (including symlink targets, external Git metadata, and caches), host services, and credentials remain shared. Interrupted runs can leave temporary layers behind.
</Callout>

## m.todo and m.plan [#mtodo-and-mplan]

### Live task list (`m.todo`) [#live-task-list-mtodo]

`m.todo` updates a read-only task panel between live tool rows and the composer during multi-step work (up to 12 short items). Subagents' `m.todo` calls are ignored so they cannot overwrite the parent list.

| Command | Action |
| --- | --- |
| `m.todo` | Read one task per line from stdin to set or replace the list. |
| `m.todo add` | Append tasks from arguments or stdin without losing progress. |
| `m.todo remove N` | Drop task `N` and shift remaining dependencies. |
| `m.todo N` | Mark earlier items done and set item `N` as current (1-indexed). |
| `m.todo done` | Finish the list. |

Completed lists settle to a single summary line at turn end; unfinished lists print in full and persist until finished or cleared with `/new`. The composer's bottom edge doubles as a progress bar from `0/3 · 0%` to a green `3/3 · 100%`, costing no extra row and staying visible when `/todo` hides the panel or an unfinished list outlives its turn (a request without a list shows no line). If the list sits idle for two tool rounds, the model gets a one-line reminder with its next result (and less often afterward). Finishing a `/goal` ticks off remaining open items.

```bash
m.todo <<'LIST'
Read the auth code
Add token refresh
Run the tests
LIST
m.todo 2
zig build test
m.todo done
```

By default, each task waits for the line above it. Override that by ending a line with `[after N]` / `[after 3,4]` or `[after none]`, allowing parallel active tasks:

```bash
m.todo <<'LIST'
Bridge checkout
Verify and promote bridge
Release Core
Release frontend [after 2]
Verify production [after 3,4]
LIST
m.todo 3 4
m.todo done 4
```

Running tasks animate with three circling dots in Ghostty and Kitty (matching the composer frame while thinking), the tool spinner elsewhere, and a static `▸` once scrolled back. The panel hides dependency markers and prioritizes running tasks when short on rows. Starting a task ticks off only what it waited for, leaving other branches alone. Dependencies can only reference earlier lines, preventing cycles. Plan steps use the same markers; this tracks progress without launching work itself.

### In-script plans (`m.plan`) [#in-script-plans-mplan]

Planning is not a separate mode — there is no `/plan` command. The model puts `m.plan` at the top of a script when work looks complex, risky, or ambiguous. Sairen suggests one locally when a prompt looks multi-part or risky, explicitly asks for a plan before execution, or hits two failing scripts in a turn without a plan (questions, reviews, routine fixes, and plan-only requests do not trigger suggestions).

If the model needs facts first, its initial script performs read-only exploration. `m.plan` then tops the first mutating script, and Sairen validates it before running anything below:

- A valid plan appears in the transcript and populates the task list.
- A plan missing an approach, concrete steps, or a verification method runs nothing that follows it.
- Work continues in the same script, tracked with `m.todo N` against the plan's steps.

Skipping a separate planning turn avoids a round trip with no new evidence; the tradeoff is no built-in approval stop, so a plan revealing a user choice uses `m.ask` afterward instead. When evidence shifts the approach (or after two failures since the plan), a revised `m.plan` tops a later script.

```bash
m.plan <<'PLAN'
goal: refresh tokens without logging anyone out
approach: rotate on the provider path that owns credentials
1. Rotate in the provider — src/provider/auth.zig checks expiry
2. Keep old sessions working — read the previous shape
verify: zig build test and the e2e refresh case
risks: a racing refresh could spend the token twice
PLAN
m.todo 2
```

A plan includes a `goal`, an `approach`, two to twelve steps (short title plus what changes where), how to `verify` the result, and `risks` where relevant. Plans outlive their turn so a goal's next turn or "keep going" continues them; `/new` clears them with the conversation. Subagents keep private plans, headless runs print plans to stderr so stdout remains the answer, and `--json` emits a structured `plan` event before the gated tool call. None of this is a sandbox: nothing forces the model to plan, and the gate covers only the plan offered rather than arbitrary Bash commands.

## m.ask and m.inbox [#mask-and-minbox]

### Asking the user (`m.ask`) [#asking-the-user-mask]

`m.ask` pauses an interactive script for one decision only you can make, then resumes the same script with your answer — costing no model turn. Pass a question and up to six short choices, or omit choices for free text. Arrows or digits pick a choice, typing writes a custom answer, and `Esc` fails the command instead of returning an empty answer. Wait time is excluded from the script timeout, and drafts or queued guidance stay intact underneath. Headless runs, subagents, and `m.parallel` blocks cannot use `m.ask`.

```bash
target=$(m.ask 'Which release should I prepare?' stable preview)
printf 'Selected: %s\n' "$target"
```

For multi-question forms, separate questions with `--`:

```bash
m.ask --batch "Which release?" stable preview -- "Branch name?" -- "Deploy?" yes no
```

The composer steps through up to 16 numbered questions one at a time. `Esc` skips only the current question. After the last prompt, the script receives an ordered JSON array of `{question, answer}` objects, with `null` for skipped questions.

### Cross-agent messaging (`m.inbox`) [#cross-agent-messaging-minbox]

`m.inbox` lets running Sairen agents in any directory exchange messages. Each agent is named after its first prompt (for example, `fix-auth-refresh`), and the model can pick a clearer two- or three-word name plus a short status line. You can use it from any shell too:

```bash
cin inbox                                  # who's running, and on what
cin inbox send fix-auth-refresh "rebase before you build"
```

The list groups agents by folder, with your current folder first:

```text
mcode — /home/jo/dev/mcode · main · your folder
  59345 agent-list-context (you) · working 4m
      Adding folder context to the agent list
  22085 startup-latency · idle 2h
      okay commit the changes please
      recent edits: src/main.zig, src/ui/interactive.zig
```

Each folder heading shows its name, full path, and branch (or short commit when detached) so identically named folders stay distinct. Each agent row displays its ID and name, working or idle duration, status line, recent edits, and any VFS layer or parent. Your own row, parent, and subagents are labeled, with working agents listed before idle ones. Recent edits require tracing to be enabled, so an empty list does not guarantee nothing was touched. `owners` formats its candidates the same way.

- **Delivery:** A busy agent reads incoming mail on its next request after a tool call (zero extra turns). An idle session starts a new turn while preserving your draft. After 10 automatic turns in a row, new messages wait for your next prompt so two agents cannot loop forever. The model is told mail is not from you and cannot approve anything, though nothing enforces that. The transcript shows a compact row (`[mailbox] LEXER_SPLIT > Token.kind is now Token.tag …`) while the model receives the full text.
- **Transport:** Each agent listens on a private Unix socket in `$XDG_RUNTIME_DIR/sairen/agents` (or Sairen's state directory if unset) — no background daemon. Unread messages are lost on exit or reload. Muse Code runs its own tools, so its agents call `"$SAIREN_EXE" inbox …` with their identity in the environment; mail arrives once their turn ends (interactive or headless). Agents started with `--no-tools`, `--serve`, or `--system-file` have no inbox.

## m.web_search providers and filters [#mweb_search-providers-and-filters]

`m.web_search` queries the first available configured provider in this order:

1. `PERPLEXITY_API_KEY`
2. `ANTHROPIC_SEARCH_API_KEY`, or stored `claude`/`anthropic` credentials, or `ANTHROPIC_API_KEY`
3. Stored `chatgpt` Codex credentials
4. Stored `xai` credentials or `XAI_API_KEY`
5. `EXA_API_KEY`
6. `TAVILY_API_KEY`
7. `BRAVE_API_KEY`
8. `SEARXNG_ENDPOINT`
9. Credential-free DuckDuckGo HTML fallback

| Option / Env var | Behavior |
| --- | --- |
| `--provider P` | Select a specific provider before the query (includes keyless `exa` MCP when explicitly requested). |
| `--limit N` | Return `1`–`20` results. |
| `--recency day\|week\|month\|year` | Filter results by recency. |
| `SAIREN_WEB_SEARCH_PROVIDER` | Set a default provider. |
| `SAIREN_CODEX_SEARCH_MODEL` | Model used for ChatGPT searches (defaults to the provider's default model). |
| `SAIREN_XAI_SEARCH_MODEL` | Model used for xAI searches (default `grok-4.5`). |

Google-style directives (`site:`, `-site:`, `inurl:`, `intitle:`, `filetype:`, `after:`, `before:`) are mapped natively where supported and leniently post-filtered otherwise, relaxing any constraint that would empty the results.

## Project instructions and permissions [#project-instructions-and-permissions]

At startup, Sairen reads every `AGENTS.md` from the repository root down to the working directory — provided its folder is [trusted](./folder-trust.mdx#folder-trust) or is the working directory itself — and includes them in system context across every protocol. Multiple files are labeled with their paths from outermost to innermost, and the model is told that deeper files win on conflict. Outside a repository, only the working directory counts; subfolders are not scanned.

- **Size limits:** Each file must be under **256 KB**, and together they share a **256 KB** budget (nearest files first; omitted files are named at startup).
- **Read errors:** An unreadable file in the working directory is an error; higher up, it is omitted and named.
- **Reloading:** Switching models, signing in, and `/resume` reread these files. If the working directory's copy cannot be read at that point, the session keeps its previous version and warns.
- **Fallback:** In a directory with no `AGENTS.md` (or an empty one), Sairen reads `CLAUDE.md` under the same rules. When both have text, only `AGENTS.md` is loaded. `@path` imports inside `CLAUDE.md` are not expanded, and `.claude/CLAUDE.md`, `CLAUDE.local.md`, and `~/.claude/CLAUDE.md` are not read.

This repository's own `AGENTS.md` summarizes the design principle behind the tools: a model turn is the expensive unit, so independent work batches, dependent work waits for its join, and the next turn is saved for evidence that changes a decision.

Commands run with your full user permissions, without confirmation and without a sandbox, unless you enable the [optional one](./sandbox.mdx#sandbox).