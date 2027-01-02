# Windows (/windows)

<a id="windows" className="command-anchor" />

Sairen runs natively on 64-bit Windows, in Windows Terminal or any console with
ANSI support. Its scripts are Bash scripts, so install
[Git for Windows](https://gitforwindows.org) too, unless you run with `--no-tools`.

## Install [#install]

In PowerShell:

```powershell
irm https://raw.githubusercontent.com/mintychochip/sairen/main/scripts/install.ps1 | iex
```

The installer checks the download's SHA-256, puts `cin.exe` in
`%LOCALAPPDATA%\Programs\sairen` and adds that folder to your `PATH`. Open a new
terminal, then run `cin`. Run the installer again to update, even while Sairen is open.

Set `$env:SAIREN_VERSION` to pick a release or `$env:SAIREN_INSTALL_DIR` to pick
another folder. You can also unpack `sairen-windows-x64.zip` from the
[releases page](https://github.com/mintychochip/sairen/releases) yourself.
To uninstall, delete the folder and remove it from your `PATH`.

`cin.exe` isn't signed, so SmartScreen can warn about a copy you downloaded in a browser.

### Which Bash it uses [#which-bash-it-uses]

Sairen checks `SAIREN_BASH` first, then the standard Git for Windows locations
(`C:\Program Files\Git\bin\bash.exe`, `C:\Program Files (x86)\Git\bin\bash.exe`
and `C:\Program Files\Git\usr\bin\bash.exe`). Set `SAIREN_BASH` if Git is somewhere else.

## What's different [#whats-different]

- Press **Alt-V** to paste an image. Windows Terminal keeps Ctrl-V for text.
- Clicking a link to a local file shows it in Explorer instead of opening it.
- `m.verify` always runs the check, where Linux can reuse an identical pass.
- Files keep their folder's default permissions, so Unix modes such as `0600`
  have no effect.

## What doesn't work yet [#what-doesnt-work-yet]

- **Isolation:** `--sandbox`, `m.vfs`, `m.batch`, `--attempts`, `/review` and the
  memory guard need Linux. Subagents use Git worktrees instead.
- **`/undo` and `/diff`:** use `git diff` and `git restore`.
- **MCP servers:** configured servers are not started.
- **Editor (ACP) support, `cin watch` and messages between agents.**
- **`m.term`, `cin terminal` and `m.agent --async`:** these need tmux.
- **Providers that run another program:** Muse Code, Mistral Vibe and
  Antigravity. Providers reached over HTTPS work.

Browser control and language servers haven't been tested on Windows.

## Build from source [#build-from-source]

With Zig 0.17 and Git for Windows:

```powershell
git clone https://github.com/mintychochip/sairen
cd sairen
zig build --release=small
.\zig-out\bin\cin.exe --version
python tests\windows.py zig-out\bin\cin.exe
```

The last line runs the end-to-end tests against a mock provider. From Linux,
cross-compile with:

```sh
zig build -Dtarget=x86_64-windows-gnu --release=small
```

The program is written against POSIX descriptors, and
`src/core/platform_windows.zig` translates them to Windows handles, consoles and
job objects behind `src/core/platform.zig`.