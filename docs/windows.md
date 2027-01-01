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


### The remaining compile errors

As of the last run, `zig build -Dtarget=x86_64-windows-gnu` stops on these. Most
are one pattern: this Zig's `Io.File.handle` is a `HANDLE` on Windows and an
`i32` on POSIX, while the code passes descriptors around as integers. Each site
needs one of two treatments: convert through the descriptor table
(`platform.fdOf(handle)` / `platform.handleOfFd(fd)`), or, where the code builds
an `Io.File` out of a raw descriptor or forks, wrap the function in the
comptime guard described above.

- `src/agent/inbox.zig:226:73` — expected type 'i32', found '*anyopaque'
- `src/browser/browser.zig:149:20` — expected type '?i32', found '*anyopaque'
- `src/browser/browser.zig:89:49` — expected type 'i32', found '*anyopaque'
- `src/config/settings_job.zig:33:14` — expected type '?*anyopaque', found 'comptime_int'
- `src/core/artifact.zig:45:35` — expected type 'i32', found '*anyopaque'
- `src/core/platform_windows.zig:200:62` — enum 'Io.Clock' has no member named 'monotonic'
- `src/core/snapshot.zig:299:51` — expected type 'i32', found '*anyopaque'
- `src/core/spending.zig:263:34` — struct 'platform_windows.linux.F' has no member named 'RDLCK'
- `src/tools/check_cache.zig:112:48` — expected type 'i32', found '*anyopaque'
- `src/tools/context_tools.zig:739:98` — enum 'Io.File.Permissions__enum_8' has no member named 'fromMode'
- `src/tools/fast/find.zig:275:31` — no field or member function named 'fcntl' in 'fn ([:0]const u8) i32'
- `src/tools/mcp/broker.zig:584:39` — expected type 'u32', found 'i32'
- `src/tools/mcp/deadline.zig:48:10` — no field named 'it_interval' in struct 'platform_windows.linux.itimerspec'
- `src/tools/mcp/wire.zig:275:30` — type 'i32' has no members
- `src/tools/sandbox.zig:899:60` — type 'u32' does not support struct initialization syntax
- `src/tools/secret.zig:124:44` — expected type '*anyopaque', found 'comptime_int'
- `src/tools/web_search.zig:980:30` — type 'i32' has no members
- `src/ui/ask.zig:118:26` — struct 'platform_windows.linux' has no member named 'mknod'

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
