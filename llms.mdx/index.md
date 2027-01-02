# Cinnamon (/)

Cinnamon (`cin`) is a coding agent for your terminal. Describe a change and it
reads the project, edits files and runs your tests. It works with Claude,
ChatGPT, Copilot, hosted APIs and local models. The repository, release files
and some settings still use the name Sairen.

[macOS](#macos) · [Linux](#linux) · [Windows](#windows) · [First session](./your-first-session.mdx) · [Providers](./providers.mdx)

## Install [#install]

The installer picks the right [release](https://github.com/mintychochip/sairen/releases)
for your processor, checks its SHA-256 digest and installs `cin` in
`~/.local/bin`. No `sudo` or Zig required.

### macOS [#macos]

Apple silicon and Intel builds are **experimental**. They are cross-compiled
on Linux, not tested on a Mac. See [Mac limitations and troubleshooting](./macos.mdx).

Open Terminal. **Keep zsh**: Cinnamon uses Bash internally, and Apple's Bash
3.2 is too old. If you don't have [Homebrew](https://brew.sh/), install it
first and follow its “Next steps” so `brew` works. Then run:

```sh
brew install bash
curl -fsSL https://raw.githubusercontent.com/mintychochip/sairen/main/scripts/install.sh | sh
export PATH="$HOME/.local/bin:$PATH"
cin --version
```

To keep `cin` available in new zsh windows, run this once:

```sh
echo 'export PATH="$HOME/.local/bin:$PATH"' >> ~/.zshrc
```

Continue to [sign in](#sign-in-and-start).

### Linux [#linux]

On x64 or arm64, you need Bash 4.4+, `curl`, `tar` and either `sha256sum` or `shasum`.

```sh
curl -fsSL https://raw.githubusercontent.com/mintychochip/sairen/main/scripts/install.sh | sh
export PATH="$HOME/.local/bin:$PATH"
cin --version
```

Add the `export` line to `~/.bashrc` (or your shell's startup file) for future terminals.

### Windows [#windows]

On 64-bit Windows, install [Git for Windows](https://gitforwindows.org), which provides
the Bash that runs commands. Then, in PowerShell:

```powershell
irm https://raw.githubusercontent.com/mintychochip/sairen/main/scripts/install.ps1 | iex
```

Open a new terminal afterwards. Run the same command again to update. Some features,
such as the sandbox, `/undo` and MCP servers, don't work on Windows yet; see
[what's different](./windows.mdx).

### Sign in and start [#sign-in-and-start]

`cin --version` may print `sairen` or `cinnamon`. Even if older help says
`cmn`, use `cin` after a script install. Run `cin login` to choose a
[provider](./providers.mdx). Use an account, an API key or a
local server such as Ollama.

<Callout type="warn">
Commands run with your permissions without confirmation by default. Start
in a trusted project and commit your work first. On Linux you can restrict
writes with [`--sandbox`](./sandbox.mdx).
</Callout>

Open a project directory, run `cin` and try: “How do I run the tests here?
Show me where you found the instructions.” Or follow the
[first session](./your-first-session.mdx) in a temporary Git repository.

### Update an existing installation [#update-an-existing-installation]

For a script install on macOS or Linux, run this in Terminal:

```sh
curl -fsSL https://raw.githubusercontent.com/mintychochip/sairen/main/scripts/update.sh | sh
command -v cin
cin --version
```

The updater verifies the latest release before replacing `cin` and, on Linux,
`sairen-vfs`. If it reports `Updated`, restart `cin`. `Already up to date`
means the installed files match the release.

- **Wrong version?** `command -v cin` should point to `~/.local/bin/cin`.
  For a custom install, export `SAIREN_INSTALL_DIR` with the same absolute
  directory you used for installation before running the update.
- **Still using `cmn`?** The updater recognizes the original `cmn` → `cinnamon`
  link and installs `cin` alongside it. Use `cin` from now on; `cmn` stays on
  the old version.
- **Built from source?** Rebuild from an updated checkout instead.

From a checkout, run `sh scripts/install.sh` or `sh scripts/update.sh`,
optionally followed by a release tag such as `v1.0.0`.

### Build from source [#build-from-source]

For the current code rather than a release, install Git, Zig 0.17 and
Bash 4.4+ on Linux or macOS. For Windows, see
[Build from source](./windows.mdx#build-from-source).

```sh
git clone https://github.com/mintychochip/sairen
cd sairen
zig build --release=small
export PATH="$PWD/zig-out/bin:$PATH"
cin --version
cin login
```

To update a source build, rebuild from an updated checkout.

## Use [#use]

![Cinnamon fixes an off-by-one bug and reruns the tests](/recordings/fix.gif)

You can keep typing while Cinnamon works. Enter sends a correction into the
current run, and starting a message with `->` saves it for afterwards.
Esc stops the run. `/help` lists the commands.

It also works in scripts and pipes:

```sh
cin -p "fix the failing test"
git diff | cin -p "review this"
cin --json "summarize src/" | jq .
```

Measurements come back as charts and control flow as diagrams, drawn in the terminal:

![Cinnamon times two Python functions and charts the results](/recordings/chart.gif)

![Cinnamon draws the branches of a checkout function as a flowchart](/recordings/diagram.gif)

In a Git project, `/undo` puts back the files the last turn changed and shows you
the list before it does. It can't take back anything else a command did.

![/undo lists the file it would restore and waits for confirmation](/recordings/undo.gif)

All the recordings are real sessions, with model turns played at double speed.

## How it works [#how-it-works]

Cinnamon can edit a file, run the tests and show the diff in one model turn
instead of waiting for a separate request for each step. Here's an example
of a script the agent runs:

```bash
m.edit pricing.py 'if qty > BULK_QTY:' 'if qty >= BULK_QTY:'
m.verify unit python3 -m pytest -q
git diff
```

The script stops at the first failure, so the diff only appears if the tests
pass. Independent jobs go in an `m.parallel` block and run at the same time.
Bigger jobs can go to subagents. In Git, the default is an isolated workspace:
a live view of your project when supported, otherwise a worktree at `HEAD`.
Outside Git, subagents edit your files directly by default.
[How it works](./two-tools-and-where-the-turns-go.mdx) covers the details.

## Documentation [#documentation]

- [Using the terminal](./using-the-terminal.mdx)
- [Providers and models](./providers.mdx)
- [Settings](./settings.mdx) and [folder trust](./folder-trust.mdx)
- [Skills](./skills.mdx)
- [macOS, experimental](./macos.mdx)
- [Windows](./windows.mdx)

## Development [#development]

Run the unit tests, then build the binary the integration tests use:

```sh
zig build test
zig build
```

### Integration checks [#integration-checks]

Pick the checks for the part you changed. For a macOS cross-compile without
running the binaries, use `zig build check-macos`.

| Area | Command |
| --- | --- |
| Offline install and update | `sh tests/install.sh` |
| Windows, on Windows | `python tests/windows.py zig-out/bin/cin.exe` |
| Terminal UI with a mock provider | `python3 tests/e2e.py` |
| Editor protocol | `python3 tests/acp.py` |
| Compaction in `-p`, `--json` and subagents | `python3 tests/headless_compact.py` |
| Token and cost limits | `python3 tests/spending.py` |
| Skill loading (pexpect) | `python3 tests/skills.py` |
| Hidden keys (pexpect) | `python3 tests/secrets.py` |
| Keys used by location | `python3 tests/secret_sources.py` |
| Language server renames | `python3 tests/lsp_rename.py` |
| Errors after an edit (pexpect) | `python3 tests/lsp_errors.py` |
| Mock MCP servers | `python3 tests/mcp.py` |
| Run timelines from mock logs | `python3 tests/trace_replay.py` |
| Chrome with Bubblewrap | `tests/browser.sh` |

### Documentation checks [#documentation-checks]

The site uses Fumadocs and Next.js. Install the locked Node dependencies,
check generated references and links, then build the static site in
`zig-out/docs`. The last command checks navigation and search with Playwright
and Chrome.

```sh
npm --prefix docs ci
npm --prefix docs run check
npm --prefix docs run types:check
zig build docs
python3 tests/docs.py
```

Add pages to `docs/content/docs/` and list them in `meta.json` there.
Subheadings appear in the Fumadocs outline automatically. The home page and
command-line reference are generated from `README.md` and the Zig source;
`docs/scripts/generate-references.py --check` keeps them current.

None of these call a model. The experiments in [bench](https://github.com/mintychochip/sairen/blob/main/bench/README.md) can, and
so does `python3 docs/recordings/record.py zig-out/bin/cin`, which records
the GIFs above from a real session (needs tmux, ffmpeg, Pillow and fontTools).

### Release [#release]

Set the same version in `build.zig.zon` and `version_string` in `src/main.zig`,
commit, and push a matching `v*` tag. Running the Release workflow by hand
builds and packs without publishing.

## License [#license]

[MIT](https://github.com/mintychochip/sairen/blob/main/LICENSE)