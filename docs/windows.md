# Windows

**A port in progress, and not usable yet.** This page records what exists, what
refuses, and what is left, so the work can be picked up without rediscovering it.

## Where the Windows port stands

The program is written against POSIX descriptors: it polls them, reads and
writes them, and asks the terminal for its size. Windows has handles, not
descriptors, so a port replaces that layer rather than configuring it.

What is in the tree:

- `src/core/platform.zig` is the one seam for what differs between systems, and
  every file that needs `posix` now takes it from there instead of `std.posix`.
  On Linux and macOS that resolves to exactly what it did before; the unit tests
  pass on Linux after the change.
- `src/core/platform_windows.zig` implements the seam for Windows: an integer
  descriptor table over Win32 handles, `read`/`write`/`close`/`poll`, console
  mode for raw input and size, executable path, process id, and bash discovery
  that finds Git for Windows. It refuses, with a message, what Windows cannot
  have: the Bubblewrap sandbox, the OverlayFS layers, the cgroup memory guard,
  and `signalfd` resize.
- `.github/workflows/windows.yml` builds, runs and tests on `windows-latest`.
  It is red, and that red run is the port's to-do list.

Verified on 2026-01-01: `windows-latest` runners are available to this
repository, Zig 0.17.1 installs there, and Git for Windows provides
`C:\Program Files\Git\bin\bash.exe`, so the Bash tool layer has a shell to run
under. macOS runners are not available, which is why the Mac archives are
cross-built on Linux.

## What the Windows port still needs

The build currently stops in the Linux-only modules, which reach for syscalls
that have no Windows equivalent:

| Symbol group | Where | Treatment |
| --- | --- | --- |
| `prctl`, `pidfd_open`, `waitpid`, `fork`, `pipe2` | `src/agent`, `src/core/interrupt.zig` | refuse on Windows |
| `Statx`, `statx`, `unlinkat`, `renameat2`, `openat` | `src/core/snapshot.zig`, `src/tools/vfs*.zig` | refuse on Windows |
| `sockaddr`, `SOCK`, `MSG`, `shutdown` | `src/browser`, `src/tools/mcp` | keep, over `std.net` |
| `mmap`, `memfd_create` | `src/tools/memguard.zig`, `src/core/platform.zig` | refuse on Windows |
| `termios`, `winsize`, `poll` on stdin | `src/tui`, `src/ui` | console modes, done in the shim |

Refusing is a compile-time branch, not a stub: a stub that returns success would
let the sandbox and the layer tools claim they worked. The shape is

```zig
if (comptime platform.is_windows) return error.OperationNotSupported;
```

around the body, or `if (comptime platform.is_windows) A else B` where a type is
being chosen, so that Zig does not analyse the POSIX side on Windows.

After that the remaining work is real behaviour, not compilation: spawning the
Bash tool scripts on Windows, the console input loop that replaces poll on
stdin, and resize, which arrives from `ReadConsoleInput` rather than a signal.

## What Windows cannot do yet

The same things macOS does not: `--sandbox`, `m.vfs`, `m.batch`, `--attempts`
and the cgroup memory guard, because they are Bubblewrap, OverlayFS and cgroup
v2. Subagents use Git worktrees. The tool scripts need Bash, so Git for Windows
is a requirement unless you run with `--no-tools`.

## Testing the Windows build

```sh
zig build -Dtarget=x86_64-windows-gnu     # cross-compiles; runs nothing
```

Running it needs Windows. The CI job is the gate: it builds, runs
`cinnamon --version`, and runs the unit tests on a real Windows machine.
