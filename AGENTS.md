# Cinnamon

## Latency first

A model turn is the expensive unit. Before acting, sort the work by its
dependencies, then use the smallest number of turns that still lets a real
result decide what happens next.

- Run independent reads, edits and commands together in one script. Put
  dependent work after the join, where a failed prerequisite keeps it from
  running on a partial result.
- Give subagents sizable independent tasks, together when they don't need
  each other's results. Work that fits in this script stays in this script,
  and the parent keeps only the children's final answers.
- Save the next turn for evidence that changes a decision. Return the lines
  that decide it, and capture or filter the rest inside the script.
- Use the signatures already in context, and reach for search only when
  they don't settle the choice.

The same rule shapes the product. A feature earns a round trip only when
the model has to choose something in between; everything else belongs in
the script, the catalog, or a layer that arrives before the turn starts.
Judge changes here by turns and wall time as well as correctness, and say
so when a design trades one for the other.

## Agent filesystem isolation

Preserve the parent’s absolute project path, local edits and dependencies
while isolating each child’s writes. `m.agent --vfs` requires a live Linux
OverlayFS view via Bubblewrap. In Git this is preferred, with a detached
worktree at HEAD as the fallback when overlay support is absent. Outside
Git the default is shared. `--shared` writes directly to the caller’s files.

Use `m.vfs list` and `m.vfs inspect ID` to find registered layers. Review
with `m.vfs run ID COMMAND` from the original parent view. `m.vfs create`
prints a reusable ID; `m.vfs destroy ID` discards edits. Layers live in
`/tmp`, are locked during use and never merge automatically. Untouched files
reflect live parent edits by default. For small trees, `m.agent --snapshot`
or `m.vfs create --snapshot` copies a fixed baseline (512 MiB preflight,
including ignored files; not atomic). `m.vfs diff ID` compares against that
copy or the current live parent. For snapshots, preview a selective three-way
merge with `m.vfs merge ID PATH...`; only `merge ID --apply PATH...` writes.
It supports regular text edits, adds and deletes within existing directories.
For large Git working trees use `--source` instead of `--snapshot` to omit
Git metadata and ignored caches. `m.batch` runs disjoint source-snapshot
patch tasks and previews integration unless started with `--apply`.
`m.vfs fork ID`, `checkpoint`, `checkpoints` and `rollback` share frozen upper
directories instead of copying them; `create --read-only GLOB --deny GLOB`
sets file policies, enforced by `run`, `diff` and `merge`.
Check names first: `-p` can show ignored file contents. No mode is a security sandbox;
`src/tools/sandbox.zig` is, and `python3 tests/sandbox.py` tries to escape it.
See `src/tools/vfs.zig`, `src/tools/vfs_fork.zig`, `src/tools/{workspace,vfs}.bash` and
`src/tools/script.zig`. After `zig build`, run `bash tests/vfs.bash`,
`bash tests/vfs_registry.bash`, `bash tests/vfs_diff.bash` and
`bash tests/vfs_merge.bash`, `bash tests/vfs_source.bash`, `bash tests/vfs_fork.bash`,
`bash tests/vfs_queue.bash` and
`python3 tests/batch.py` and `python3 tests/attempts.py` on a host with Bubblewrap overlay support.

Target local [OVNFS](https://github.com/stencil-hq/ovnfs) parity first.
Keep OverlayFS as the first backend. Defer remote and cross-platform work
until the local workflow is reliable.

## Building and testing

Local runs are the only gate for code, because CI runs `zig build test` only
when a release is tagged, and nothing in `tests/`. Its docs workflow checks
and publishes the site when a push to `main` touches the README, `docs/`, or a
source file the docs read (or on demand), and the weekly model-radar workflow
tests only
`scripts/model_radar.zig` before refreshing its percentiles.

Start a Zig change with `zig build test`, which runs the unit tests for the
program, the TUI library, the platform module and the model radar. That
step doesn't install the binary, so run `zig build` before the integration
tests, most of which default to `zig-out/bin/cin`. Below, a bare `mcp.py`
means `python3 tests/mcp.py`; pick the rows the change touches, since a
docs-only change needs just the last one.

- Platform code or an OS conditional: `zig build check-macos`. It audits
  for Linux-only code outside the platform layer, then cross-compiles
  the program and its tests for both kinds of Mac. It runs nothing.
- Windows: `tests/windows.py` runs only on Windows, with Python and Git for
  Windows, and CI runs it there. From Linux, cross-compile with
  `zig build -Dtarget=x86_64-windows-gnu`; Wine can't run its networking.
- The terminal UI: `e2e.py`, the broad suite that drives the real terminal
  and CLI against a mock provider. Focused checks need pexpect, so run the
  matching one among `skills.py`, `secrets.py`, `goal_chat.py`,
  `goal_eval.py`, `goal_resume.py`, `goal_review.py`, `verify.py`,
  `live_step.py` and `live_video.py`, where the last also needs FFmpeg.
- Providers, sign-in or spending: `e2e.py` again, since there's no separate
  provider suite and it mocks the chat, Anthropic and Responses protocols
  plus provider modes, thinking levels and keyed providers' output caps. Add
  `signin.py` for credential renewal, `spending.py` for limits,
  `hedge.py` for first-token hedging, and `secret_sources.py` for keys
  used by location.
- Headless runs and the agent: `acp.py` for the editor protocol,
  `headless_compact.py` for compaction, `trace_replay.py` for traces, and
  `similar.py`, `stakes.py`, `unchecked.py` or `stale_files.py` for the
  notes edits and external changes earn. `check_cache.py` covers the
  caching in `m.verify` and `m.check`, while `check_fast.py` covers
  `m.check --fast` selection, subset evidence and fallbacks, and needs
  Go and pexpect for two of its halves.
- MCP or language servers: `mcp.py` covers mock stdio and HTTP servers, and
  it skips one broker check where user namespaces aren't available. The
  language servers split into `lsp_rename.py` and `lsp_errors.py`, of which
  the second needs pexpect.
- Sandbox or isolation: `sandbox.py` needs pexpect and Linux Bubblewrap, and
  it can print `SKIPPED` and exit 0, so read its output instead of trusting
  the exit code. For VFS, run the seven `vfs*.bash` scripts plus `batch.py`
  and `attempts.py` listed above on a host with Bubblewrap overlay support,
  then add `delegate.py` and `review.py`; review also needs git and a
  project on ext4, XFS or Btrfs, while delegate's overlay check runs only
  when Bubblewrap offers `--overlay-src`.
- The browser: `tests/browser.sh` installs the extension into a real Chrome,
  Chromium or Brave under Bubblewrap, while `zig build test-browser` runs
  the trusted-input suite against local Chrome or Chromium and needs
  `websocket-client`. Selector work can often stop at
  `node tests/browser_tree.js`. `handoff.py` covers lending a tab to the
  user, with a stand-in for the browser, and needs pexpect. The comparison in `zig build test-browser-ab`
  stays opt-in, because it needs Playwright and an idle host to mean
  anything about latency.
- Docs, a slash command or the CLI help: `npm --prefix docs run check`
  from the repo root, which writes nothing and fails on stale generated
  references, legacy links and undocumented slash commands. Run
  `npm --prefix docs run types:check`, then `zig build docs` to build the
  Fumadocs site into `zig-out/docs`, and `python3 tests/docs.py` for the
  browser smoke test. The first local setup needs `npm --prefix docs ci`.

Two rules sit underneath all of it. Tests never call a model or a real
network service, so mock the provider, the server or the log, and leave live
models to the experiments in `bench/`. New documentation isn't finished
when the MDX lands either: each page in `docs/content/docs/` needs an entry
in that directory's `meta.json`, and a renamed page needs its links updated.
