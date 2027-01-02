# Install on macOS (/macos)

<a id="macos" className="command-anchor" />

<Callout type="warn">
**Experimental.** Apple silicon and Intel builds are cross-compiled on Linux, not tested on a Mac. The [verification checklist](#checklist-for-the-first-mac) is for contributors, not a prerequisite for installation.
</Callout>

## Install in Terminal [#install-in-terminal]

You can keep zsh as your shell. Cinnamon needs Bash 4.4 or later to run tools, and macOS includes Bash 3.2. Install [Homebrew](https://brew.sh/) if needed and follow its “Next steps” before running `brew`.

```sh
brew install bash
curl -fsSL https://raw.githubusercontent.com/mintychochip/sairen/main/scripts/install.sh | sh
export PATH="$HOME/.local/bin:$PATH"
cin --version
```

The installer selects `macos-arm64` for Apple silicon or `macos-x64` for Intel, verifies the archive and installs `cin`. A version starting with `cinnamon` or `sairen` is expected. The installer doesn't edit your shell settings. For new Terminal windows, run this once if you use zsh:

```sh
echo 'export PATH="$HOME/.local/bin:$PATH"' >> ~/.zshrc
```

Run `cin login` to [choose a provider](./providers.mdx), then run `cin` in a trusted project. Commands run with your permissions. The Linux Bubblewrap sandbox isn't available on macOS.

## Troubleshooting [#troubleshooting]

- **`brew: command not found`**: follow Homebrew's printed `brew shellenv` instructions for your Mac, then check `brew --version`.
- **`cin: command not found`**: try `~/.local/bin/cin --version`. If that works, repeat the `export` above in this window and check your `~/.zshrc` for future windows. If the file is missing, check the installer output for errors.
- **Bash is too old**: check `"$(brew --prefix)/bin/bash" --version`, not `/bin/bash`. Cinnamon skips Apple's Bash and checks your `PATH`, then Homebrew and MacPorts. To select Homebrew's Bash explicitly, run `export SAIREN_BASH="$(brew --prefix)/bin/bash"` before `cin`. For the older `cinnamon 0.1.0` release, use `CINNAMON_BASH` instead.

## Build from source instead [#build-from-source-instead]

Install Zig 0.17 and Git first:

```sh
brew install bash
git clone https://github.com/mintychochip/sairen
cd sairen
zig build --release=small
export PATH="$PWD/zig-out/bin:$PATH"
cin --version
```

If no recent Bash is available, `cin --no-tools` starts without command execution.

From Linux, cross-compile with `zig build -Dtarget=aarch64-macos --release=small -p DIR` (or `x86_64-macos` for Intel). Builds are not signed or notarized, so macOS may quarantine a downloaded binary.

## What's different [#whats-different]

These features are refused with an explicit message:

- `m.vfs`, `m.batch`, `--attempts`, and `--vfs`, `--snapshot`, or `--source` on `m.agent` — they require Bubblewrap and OverlayFS. Subagents fall back to a Git worktree at `HEAD`, so they do not see uncommitted edits.
<a id="review" className="command-anchor" />
- `/review`, which applies changes left in those layers.
- Calling MCP servers and running `cin browser`.

These behaviors differ from Linux or are limited:

- Rebuilding Sairen while it runs replaces the binary its scripts call (on Linux they keep the old binary). Run `/reload` after a rebuild.
- Prompts for Muse Code and Antigravity are passed through a file in your private temporary directory and deleted after the turn. If Sairen is killed, the file remains.
- A timeout can miss a child process that leaves the script's process group and loses its parent.
- `m.secret save` has no keyring backend, so it writes a user-readable-only file.
- Notifications use the terminal when supported and `osascript` elsewhere. Pasted images also use `osascript`.
- Cross-agent messaging only works when the state directory path is under roughly 90 bytes, due to macOS socket path limits.
- Built-in stand-ins for `ls`, `grep`, and similar utilities are disabled because they mimic GNU output.

## Checklist for the first Mac [#checklist-for-the-first-mac]

Automated checks (run from the repo checkout; no model or key required):

1. `zig build && zig build test`. The `platform-test` binary exercises the macOS replacements directly — check its failures first. A few tests skip.
2. `python3 tests/delegate.py`, `tests/skills.py` (needs `pexpect`), `tests/acp.py`, `tests/headless_compact.py`, and `tests/e2e.py`. These were written for Linux: `acp.py` and `headless_compact.py` check `/proc` for leftover processes, so inspect with `ps` instead.

Manual checks (ordered roughly from most to least likely to break):

1. A script finishes when expected: `cin -p 'run true, then sleep 1'`.
2. `Ctrl-C`, `Esc`, and a timeout all stop `sleep 60`, leaving nothing in `ps` (also test inside a subagent).
3. Resize the terminal while idle and while running.
4. `cin login`, confirming the browser opens and the callback arrives.
5. `/undo` after an edit, a new file, and a deletion — including on a case-insensitive filesystem and with accented filenames.
6. `/reload`, confirming the conversation stays intact.
7. `m.agent` in a Git repository: two subagents at once, plus messaging between agents.
8. Quit an editor connected via `cin acp` and confirm no `sairen` process remains.
9. Paste an image with `Ctrl-V`, and let a 10-second turn finish while another window is focused.
10. `m.web_search`, `m.ask`, `m.term job`, and `cin watch`.
11. Run once with only `/bin/bash` available and read the error message.

## Keeping it building [#keeping-it-building]

```sh
zig build check-macos
```

This cross-compiles Sairen along with the application, TUI, and platform tests for both Mac architectures from Linux without an SDK. It also runs `scripts/check_platform.py` to catch code that compiles on Linux but fails on macOS (raw Linux syscalls, `/proc` paths, and GNU-only flags in the shell prelude). Nothing it builds is executed.

Platform-specific code belongs in `src/core/platform.zig`. Import `linux` and `posix` from `@import("platform")` (which re-exports the standard library on Linux). When a feature is missing on macOS, implement its macOS equivalent in `src/core/platform_darwin.zig` or refuse it cleanly.