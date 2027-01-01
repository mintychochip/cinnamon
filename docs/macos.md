# macOS

**Experimental, and never run on a Mac.** Cinnamon cross-compiles for macOS on
Apple silicon and Intel, tests included, and that's all anyone has checked. What
follows is what the code is meant to do. If you're the first to try it, start
with the [checklist](#checklist-for-the-first-mac).

## Installing on a Mac

Prebuilt archives ship with each
[release](https://github.com/mintychochip/cinnamon/releases):
`cinnamon-macos-arm64.tar.gz` for Apple silicon and `cinnamon-macos-x64.tar.gz`
for Intel. `scripts/install.sh` picks one from `uname`.

To build it instead you need Zig 0.17, Git and a newer Bash. macOS comes with
Bash 3.2, and the scripts need 4.4.

```sh
brew install bash
zig build --release=small
export PATH="$PWD/zig-out/bin:$PATH"
cmn --version
```

Cinnamon uses the first Bash on `PATH` that isn't the system's, then looks in
Homebrew's and MacPorts' directories. `CINNAMON_BASH=/path/to/bash` overrides
that. Without one that's new enough it stops at startup and says so, unless you
pass `--no-tools`.

From Linux, `zig build -Dtarget=aarch64-macos --release=small -p DIR` makes the
same program, or `x86_64-macos` for Intel. It isn't signed with a developer
certificate or notarized, so macOS may quarantine a downloaded copy.

## What's different

These are refused, with a message saying so:

- `m.vfs`, `m.batch`, `--attempts`, and `--vfs`, `--snapshot` or `--source` for
  `m.agent`. They need Bubblewrap and OverlayFS. Subagents get a Git worktree
  at `HEAD` instead, so they don't see your uncommitted edits.
- `/review`, which applies what subagents left in such layers.
- Calling MCP servers, and `cmn browser`.

These work in another way, or less well:

- Rebuilding cinnamon while it runs changes the binary its scripts call. On
  Linux they keep the old one. Use `/reload` after a rebuild.
- Prompts for Muse Code and Antigravity go through a file in your private
  temporary directory, deleted after the turn. If cinnamon is killed, it stays.
- A timeout can miss a process that left the script's group and lost its parent.
- `m.secret save` has no keyring to use, so it writes a file only you can read.
- Notifications use the terminal where it's known to show them, and
  `osascript` elsewhere. Pasted images come from `osascript` as well.
- Agents can message each other only if the state directory's path is short,
  under about 90 bytes, because macOS limits socket paths.
- The built-in stand-ins for `ls`, `grep` and similar are off, since they copy
  GNU's output.

## Checklist for the first Mac

Automated, from the checkout:

1. `zig build && zig build test`. The `platform-test` binary covers the macOS
   replacements by themselves, so look at its failures first. A few tests skip.
2. `python3 tests/delegate.py`, `tests/skills.py` (needs pexpect),
   `tests/acp.py`, `tests/headless_compact.py`, then `tests/e2e.py`. They need
   no model or key. They were written for Linux: `acp.py` and
   `headless_compact.py` look for leftover processes in `/proc`, so check that
   part with `ps` instead.

By hand, roughly by how likely each is to break:

1. A script ends when it should: `cmn -p 'run true, then sleep 1'`.
2. Ctrl-C and Esc stop `sleep 60`, a timeout does too, and `ps` shows nothing
   left behind. Try it inside a subagent as well.
3. Resize the window while it waits and while it works.
4. `cmn login`, with the browser opening and the callback arriving.
5. `/undo` after an edit, a new file and a deletion. Repeat it in a repository
   on a case-insensitive disk and in one with accented file names.
6. `/reload`, then check that the conversation is still there.
7. `m.agent` in a Git repository, two at once, and a message between agents.
8. Quit an editor using `cmn acp`; no `cinnamon` process should remain.
9. Paste an image with Ctrl-V, and let a ten-second turn end while another
   window has the focus.
10. `m.web_search`, `m.ask`, `m.term job` and `cmn watch`.
11. Run it once with only `/bin/bash` available and read the message.

## Keeping it building

```sh
zig build check-macos
```

This compiles the program and every test binary for both architectures, from
Linux and without an SDK. It also runs `scripts/check_platform.py`, which finds
what the compiler accepts and a Mac wouldn't: raw Linux syscalls, `/proc` paths
and GNU-only flags in the shell prelude. Nothing it builds is run.

Code that differs belongs in `src/core/platform.zig`. Take `linux` and `posix`
from `@import("platform")`; on Linux they are the standard library's own. If
something is missing on macOS, add it to `src/core/platform_darwin.zig` with
what it means there, or refuse the feature.
