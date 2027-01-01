# Windows

**A port that builds and starts, with behaviour still missing.** The program
compiles for `x86_64-windows-gnu`, and on a real Windows machine it runs: the
CI job prints `cinnamon 0.1.0` from `--version` and 85 lines from `--help`. What
does not work yet is the behaviour underneath, so this page records what exists,
what refuses, and what is left.

## Where the Windows port stands

The program is written against POSIX descriptors: it polls them, reads and
writes them, and asks the terminal for its size. Windows has handles, not
descriptors, so a port replaces that layer rather than configuring it.

- `src/core/platform.zig` is the one seam for what differs between systems, and
  every file that needs `posix` takes it from there instead of `std.posix`. On
  Linux and macOS that resolves to exactly what it did before: `zig build test`
  passes there (1083 of 1084, one skipped).
- `src/core/platform_windows.zig` implements the seam for Windows: a descriptor
  table that maps integers to Win32 handles, `read`/`write`/`close`/`poll` over
  it, console mode for raw input and size, executable path, process id, a
  native temporary directory, and bash discovery that finds Git for Windows
  (`CINNAMON_BASH` first, then the usual install paths).
- `platform.fdOfHandle`, `platform.fdOfFile`, `platform.fileHandle` and
  `platform.withMode` are the four conversions the rest of the tree uses, so a
  call site never spells `HANDLE` itself.
- `.github/workflows/windows.yml` has two jobs. `build` is the gate: compile,
  then run `--version` and `--help` and check both. `tests` runs the unit suite
  and is allowed to fail, because its red is the list below.

Verified on `windows-latest` with Zig 0.17.1: the build is native, the binary
starts, and Git for Windows provides `C:\Program Files\Git\bin\bash.exe`, so the
Bash tool layer has a shell. macOS runners are not available to this repository,
which is why the Mac archives are cross-built on Linux.

## What the Windows port still needs

The compile step is done; the behaviour is not. These are the suites that fail
on Windows today, from the `tests` job:

- **Descriptor paths.** `platform-test` asserts that a descriptor's path and a
  second handle reach the same file, and that a handoff file can be read by its
  path and by its descriptor. Windows has no `/proc`, so `pathOf` answers null
  until it is rebuilt on `GetFinalPathNameByHandleW`.
- **Separators.** `tui-test` compares a pack asset path against a forward-slash
  string. The path is joined with the platform separator, so the expectation
  needs `std.fs.path.sep` or the join needs to stay POSIX inside a pack.
- **Resize.** A test asserts that a resize wakes whoever polls. The Windows
  `poll` counts console input events and answers ready, but nothing turns a
  console resize into that wake-up yet: it arrives from `ReadConsoleInput`, not
  from a signal or a `signalfd`.
- **Poll on pipes and typeahead.** The TUI tests around typeahead, focus and the
  idle prompt fail behind the same two: they wait for a wake-up that the
  Windows `poll` does not deliver for a console read. That is also why the
  `tests` job carries a step timeout: one of them waits rather than fails.

Refusing is a compile-time branch, not a stub: a stub that returns success would
let the sandbox and the layer tools claim they worked. The shape is

```zig
if (comptime platform.is_windows) return error.OperationNotSupported;
```

around the body, or `if (comptime platform.is_windows) A else B` where a type is
being chosen, so that Zig does not analyse the POSIX side on Windows.

## What Windows cannot do yet

`--sandbox`, `m.vfs`, `m.batch`, `--attempts` and the cgroup memory guard are
Bubblewrap, OverlayFS and cgroup v2, so they refuse on Windows the same way they
do on macOS; subagents use Git worktrees instead. The unix-socket inbox, the
`signalfd` restart path, `memfd` and the agent's separate ACP reader thread have
no Windows equivalent here and fail closed. The tool scripts need Bash, so Git
for Windows is a requirement unless you run with `--no-tools`. Windows keeps the
file's default ACL, so `0o600` and `0o644` ask for the same thing there.

## Testing the Windows build

```sh
zig build -Dtarget=x86_64-windows-gnu     # cross-compiles; runs nothing
```

That links the program and all four test binaries, but a foreign binary cannot
be executed, so it proves the port compiles and nothing more. Running it needs
Windows, and the CI job is the gate: it builds, runs `--version` and `--help`,
and tries the unit suite.
