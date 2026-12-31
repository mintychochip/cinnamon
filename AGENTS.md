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
`bash tests/vfs_merge.bash`, `bash tests/vfs_source.bash`, `bash tests/vfs_fork.bash` and
`python3 tests/batch.py` and `python3 tests/attempts.py` on a host with Bubblewrap overlay support.

Target local [OVNFS](https://github.com/stencil-hq/ovnfs) parity first.
Keep OverlayFS as the first backend. Defer remote and cross-platform work
until the local workflow is reliable.
