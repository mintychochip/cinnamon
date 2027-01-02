# Run work in parallel (/task-runtime)

<a id="task-runtime" className="command-anchor" />

Beyond single-script execution, Sairen provides runtime features for coordinating parallel edits, comparing competing patches, avoiding redundant checks, steering provider prompt caches, and analyzing finished tasks offline.

| Capability | Purpose | Key command |
| --- | --- | --- |
| **Parallel patch batches** | Run disjoint edits concurrently in isolated `--source` snapshots | `m.batch` |
| **Best-of-N attempts** | Fork 2–5 competing attempts and rank passing patches | `m.agent --attempts` |
| **Recent-editor lookup** | Spot or message live agents touching the same file | `m.inbox owners` / `send-owner` |
| **Prompt cache routing** | Send stable provider routing hints for prefix reuse | Automatic (`SAIREN_PROMPT_CACHE_KEY=0` to disable) |
| **Code inspection** | Fast Zig parser lookup and bounded pre-edit context bundles | `m.inspect`, `m.context` |
| **Trace analysis** | Offline wall-time, edit, and cache report by task | `cin trace analyze` |
| **Cached verification** | Content-fingerprinted pass caching and fast subset selection | `m.verify`, `m.check --fast` |
| **Edit diagnostics** | Test-change, review, duplicate-function, and LSP notes | Automatic on native edits |
| **Background jobs** | Launch detached tmux subagents reporting via inbox | `m.agent --async` |

## m.batch for independent patches [#mbatch-for-independent-patches]

For independent edits with disjoint file sets, run a single scheduler call inside `execute` from the Git root. Each line is data, not shell syntax:

```bash
m.batch --jobs 2 <<'TASKS'
src/lexer.zig,tests/lexer.zig | Add support for escaped quotes with tests
README.md | Document escaped quotes in lexer strings
TASKS
```

Each task receives its own `--source` snapshot, so later workers cannot see earlier patches — tasks must be genuinely independent. Up to four workers run at once (default two); on Bash 5.1+, a free slot refills as soon as any worker finishes.

| Rule | Detail |
| --- | --- |
| **Requirements** | Git, Bubblewrap overlay support, and Python 3 (even for previews). Cannot run inside VFS and is not a sandbox. |
| **Input limits** | 1–8 task lines and up to 64 exact paths total. Paths allow letters, digits, dots, underscores, slashes, and internal `+`/`-`, with no spaces. Overlapping claims abort the launch unless `--allow-overlap` is passed. |
| **Output check** | Every child must produce a real patch. `m.batch` compares `m.vfs diff` against the allowed paths; keep build outputs outside the source tree so generated artifacts do not fail this check. |

By default, `m.batch` previews merges and reports retained workspace IDs. Review with `m.vfs diff ID -p`, then merge selectively with `m.vfs merge ID --apply PATH...`.

- **`--apply`** preflights all results before applying them in input order (a late write failure can still leave earlier merges in place).
- **`--verify 'zig build test'`** works with or without `--apply`: it checks the combined patches once in a scratch source tree before any parent writes, stopping the batch on failure.

Check the integrated result with `m.verify` and clean up retained layers with `m.vfs destroy ID`.

## Best of several attempts [#best-of-several-attempts]

When a command can verify whether a fix works, `m.agent --attempts` runs several attempts from a single frozen baseline and hands back one winning patch to review:

```bash
m.agent --attempts 3 --verify 'zig build test' <<'TASK'
Fix the race in src/pool.zig.
TASK
```

Sairen takes one copy of the project — a `--source` snapshot in Git or a `--snapshot` elsewhere (pass `--snapshot` explicitly when the check needs `.git` or ignored dependencies) — and forks it 2 to 5 times. `--vfs`, `--worktree`, and `--shared` are refused because they do not give every attempt the same fixed starting point. Up to four attempts run concurrently (as in `m.batch`); a fifth takes the first free slot.

Each attempt's check runs in a separate fork of its finished layer from the same directory as the script. That fork is discarded afterward, so build outputs and other side effects never enter the patch. Each attempt passes, fails, or times out independently.

### How winners are ranked [#how-winners-are-ranked]

Among passing patches, Sairen prioritizes in this order:

1. Leaving existing tests untouched.
2. Changing fewer binary files.
3. Smallest diff, counted in added and removed lines (Git-ignored files and build/cache folders omitted by `--source` do not count, and the result names them).

An "existing test" means a file under a folder such as `tests`, a file matching patterns like `test_x.py`, `x_test.go`, or `x.spec.ts`, a script invoked by the check itself, or a changed test block inside a source file. New test files are fine. Because this is heuristic matching on names and lines, it cannot catch a check weakened inside a build file or helper — always read the patch.

### Output, timeouts, and cost [#output-timeouts-and-cost]

The result reports the winner's answer, layer ID and size, any test-change warning, one summary line per losing attempt, and the `m.vfs` commands to review and merge. Losing layers are destroyed unless you pass `--keep`. Nothing merges automatically. If no attempt passes, the call fails with the tail of each output and keeps every layer that has changes.

- **Timeouts:** Attempts stop a few seconds before `execute`'s timeout so finished ones still count; raise that timeout for substantial work. `--attempt-timeout SECONDS` caps each attempt (child plus check) sooner and is the only limit when used with `--async`. Child processes left behind are terminated with the attempt.
- **Cancellation:** Canceling the script stops everything immediately and keeps layers whose IDs were printed first (see `m.vfs list`).
- **Limits and cost:** Attempts cannot spawn nested attempts. Each attempt is a full subagent, so three attempts cost roughly three times as much.

## Finding recent editors [#finding-recent-editors]

| Command | Behavior |
| --- | --- |
| `m.inbox owners PATH` | Lists other live agents with recent edits to `PATH`. |
| `m.inbox send-owner PATH TEXT` | Routes a message only to a unique matching editor — never to self or across working directories or VFS IDs. |

Both commands also work from a terminal as `cin inbox ...`.

When the model makes a native `edit`, `write`, or `patch`, Sairen checks the same registry and appends a one-line warning naming the other agent to the tool result — costing no extra turn. A recent editor may already be idle, so neither a warning nor a missing/corrupt registry blocks the edit.

This is best-effort history, not a lock. With tracing enabled, native edits and applied merges publish up to eight recent entries. Changes inside unmerged VFS layers are not reported by the registry.

## Prompt cache routing [#prompt-cache-routing]

Sairen requests native prompt caching by default. The exact mechanism depends on which provider handles the request (including fallback models during hedging):

| Provider | Routing hint |
| --- | --- |
| ChatGPT Codex, OpenAI Chat Completions & Responses, Mistral, Fireworks, Together, OpenRouter | Random `prompt_cache_key` (for OpenRouter `anthropic/claude-*` models, also adds top-level `cache_control` for automatic ephemeral caching) |
| xAI Chat Completions | `x-grok-conv-id` header |
| OpenCode Go | Required `x-opencode-session` header |
| Claude subscriptions & Anthropic API | Marks system prompt, last tool (if present), and latest eligible message block for ephemeral caching |
| Anthropic-compatible custom endpoints | Keeps existing message and tool markers and plain system string for API keys |
| Other providers | Rely on their own automatic caching where available; Sairen does not create stored caches or request extended retention |

Changing the [thinking level](./providers.mdx#thinking) can alter request fields even when the conversation ID stays the same. Whether a prefix is actually reused is always up to the provider.

Optional routing hints are restricted to official endpoints. The identifier stays stable across turns and compatible model switches at one endpoint; new conversations, provider changes, and restored sessions generate fresh IDs. They are never saved in conversation history or request logs. If a primary request receives HTTP `400` or `422` naming a cache hint in the request body, Sairen retries without optional hints, warns once after a successful retry, and omits them for that connection configuration.

To disable optional routing keys, the xAI header, and OpenRouter hints for an A/B comparison:

```bash
SAIREN_PROMPT_CACHE_KEY=0 cin --provider chatgpt
cin trace analyze --last 5
```

This does not disable Anthropic breakpoints, OpenCode Go's required header, or automatic provider caching. Cache writes may cost more than standard input tokens, and providers decide whether a prefix qualifies for reuse.

With tracing enabled, `prompt_cache_routed` records only whether the attempt included the key. `cin trace analyze` separates routed and unrouted attempts for parent and children using successful attempts only (older records without the flag stay out of both buckets). Compare similar workloads with routing off and on — a routed attempt alone does not prove the provider served cached tokens.

## m.inspect and m.context [#minspect-and-mcontext]

Both helpers run inside `execute` to gather code context without building the project:

| Helper | Usage | What it returns | Limits |
| --- | --- | --- | --- |
| `m.inspect` | `m.inspect SYMBOL PATH.zig...` | Zig parser lookup of declarations, direct container members, candidate calls, references, and tests (comments and strings excluded) | Token-based (not resolved types, so same-name symbols can appear); max 32 files, 1 MiB each; capped per category; nonzero exit on no matches, parse error, or skipped file |
| `m.context` | `m.context [--blame] PATH [SYMBOL]` | Bounded pre-edit bundle: risk/test flags, line count, recent `git log`, optional `git blame` window around `SYMBOL`, declarations and repo callers (or file outline if `SYMBOL` is omitted), and related test files | Bounded summary in a single call |

```bash
m.inspect switchModel src/agent/agent.zig src/ui/interactive.zig
```

## Analyzing task traces [#analyzing-task-traces]

```bash
cin trace analyze --last 5
cin trace analyze --last 20 --json
```

This offline report groups requests and tool calls by task (legacy files by run), reading local history across projects newest first (default `20`, maximum `1000`). It omits commands and output, though it may show sensitive file names.

- **Timing:** Root wall time spans the first to last root event. Child work is tracked separately — do not add it to parent time. Request counts include retries.
- **Edits:** Separates root and delegated edit paths. Times the end of the first root tool call that reported a native write, rather than the exact instant of the edit.
- **Caching:** Cache percentages use paired provider counts only. Shared prefix is estimated from matching 512-byte blocks across consecutive request bodies (up to 1 MiB) — not proof of provider caching. No body or hashes are logged.

The shared-prefix counter flags requests reporting both token counts, zero cache reads, and at least 8 KiB of identical serialized prefix. That threshold is a diagnostic heuristic, not a provider rule.

Each new user or idle inbox turn gets its own task ID; goal continuations within one process reuse the goal ID. Synchronous and background children inherit `SAIREN_TASK_ID` and keep their own span IDs. Task identity is trace-backed, while turn numbers are process-local. `SAIREN_TRACE=0` disables recording. For tool-enabled prompts, startup hints include `PATH` availability of `git`/`rg` and selected project names — never a recursive index or file bodies.

## m.verify and cached checks [#mverify-and-cached-checks]

Inside `execute`, `m.verify unit zig build test` runs the command and returns its exit status (use a short, non-sensitive label). Reports include observed exit codes, `write`/`edit`/`patch` paths, and `m.todo done` where available.

When a tool modifies code without a subsequent passing `m.verify`, the model may receive a note saying so. Run `m.verify` inside `execute` after direct file edits. Failed, trivial, or edit-overlapped checks do not clear the note. Files such as Markdown and images are skipped, and an active `/goal` keeps its own gate. The note rides on an existing tool result and never blocks an answer.

### How pass caching works [#how-pass-caching-works]

A passing check inside a Git tree is cached by its inputs so the next script does not re-run the same build or suite:

- **Fingerprinted inputs:** Command and resolved program, directory, environment, `HEAD`, index, refs, config, and the contents of every changed, untracked, and individually ignored file. Unchanged tracked files are skipped because `HEAD` and the index already identify them, keeping even large trees to a fraction of a second.
- **Cache hit:** Prints one cached-pass line and still records the check under the requested label. Only passes are cached, and the tree must fingerprint identically before and after the run.
- **Fallbacks:** Any uncertainty runs the real command — no repository, merge conflict, submodules, unreadable file, stdin, shell function, or output redirected to a file.
- **Storage:** Entries live for one day in a private directory under the user's cache, store no output or arguments, and are bounded in count.

<Callout type="info">
Ignored directories (such as build caches and installed dependencies) are fingerprinted by name rather than contents. Files outside the tree, the clock, and the network are not included, and a cache hit does not recreate build artifacts.
</Callout>

If a check depends on inputs outside the fingerprint, force a fresh run:

```bash
SAIREN_NO_CHECK_CACHE=1 m.verify unit zig build test
```

A forced run refreshes the entry; a failure drops the stale pass.

### Experimental test selection [#experimental-test-selection]

The default harness exposes `m.verify`, not `m.check`. Only the experimental `SAIREN_HARNESS=verify` harness routes `m.check` through `m.verify`.

Use `m.check --fast` between edits and run the full suite before finishing. It compares the working tree with `HEAD` and selects likely affected tests:

- **Python:** test files whose imports reach a changed module, even indirectly.
- **Go:** packages with tests that reach a changed package, separating test imports from ordinary imports.

Selected tests run through `m.verify` under their own command so the pass cache tracks subsets just like full suites. Selection is bounded in files, bytes, and time and gives up rather than mapping a tree it cannot map cheaply.

Because static imports miss dynamic loading and data files read by name, a subset announces itself before and after running (cached or not) and records its own outcome: passing a subset does **not** clear the unchecked note, satisfy a goal check, or count as a pass in a summary or trace — though failing one is a real failure.

When selection is not sound, `m.check --fast` runs the full suite and explains why. That includes Zig and Rust (where compilation dominates), build files like `pyproject.toml` and `go.mod`, changed files no test reaches, a clean tree, and anything it cannot establish. Plain `m.check` is unchanged.

## Script memory limit [#script-memory-limit]

On Linux, Sairen stops a script that uses too much memory and says so in its output. The default limit is half of the machine's memory or three quarters of what is free, whichever is lower, and never below 256 MiB.

- `SAIREN_MEMORY_LIMIT=8G` sets the limit, with a `K`, `M`, `G`, or `T` suffix. `off` or `0` removes it.
- `SAIREN_MEMORY_GUARD=off` turns the guard off entirely.

## Edit warnings and diagnostics [#edit-warnings-and-diagnostics]

Two edit warnings fire at most once each per turn and never both on the same tool result:

| Diagnostic | When it triggers | Key caveats |
| --- | --- | --- |
| **Existing test change** | Modifying or removing lines in an existing test file alongside other code edits (new test files and added tests do not count). | Asks the model to confirm the request calls for the test change and mention it. |
| **Review suggestion** | After a check passes on roughly 150+ edited code lines, or on a sensitive path (such as auth, payments, or migrations). | Mentions `m.agent --role review` as an option; never auto-starts it, and stays quiet if a review already ran, in a subagent, or during `/goal`. Merged layers lack line counts, so only the path triggers it. |
| **Duplicate-function hint** | Adding a named function via `write` or `edit` in Zig, Python, TypeScript, JavaScript, Go, or Rust. | Compares names, calls, constants, and body shape. Excludes methods, tests, samples, vendored, generated, hidden, and Git-ignored files, plus exact same-name copies (usually moves). Max two notes per turn; silently stops at 120 ms, 4,000 files, or 24 MiB. Hint only — not proof. |
| **LSP errors** | Interactive sessions when editing a file covered by a running [language server](./language-servers.mdx#language-servers). | Shows up to five new compiler/type errors (all current errors if no baseline exists). Total wait budget is under 250 ms (`typescript-language-server` waits ~350 ms, so its errors show when a script runs that long after the edit). Late or stale responses are dropped — no note does not mean no errors. Slow servers are waited for less often over time. |

These notes are best-effort shell reports, not an audit log: arbitrary shell writes are untracked, child paths may be isolated, and a completed checklist does not certify every requirement was met. Closing a checklist in the same turn as a plan echoes its short verification target to the model. With tracing enabled, incoming mail also carries up to eight recent native edit paths from this conversation, persisting across resume, reload, and compatible model switches (resetting on a new conversation).

## m.agent background jobs [#magent-background-jobs]

`m.agent --async NAME --deliverable patch` launches a detached `tmux` job and reports completion plus the output tail via inbox. Wait before ending a one-shot run.

- Async launch from inside VFS is unsupported.
- Default deliverable is `answer`; `patch` requires an isolated workspace and fails if no changes were made.
- Always review retained files: a changed file is not proof of correctness, and nothing merges automatically.