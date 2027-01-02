# Sairen

Sairen is a coding agent that runs in your terminal. You describe a change; it
reads the project, edits files and runs your tests. It's written in Zig and
works with Claude, ChatGPT, Copilot, most hosted APIs and local models.

[Install Sairen](#install) · [Try a first session](docs/first-session.md) · [Choose a provider](docs/providers.md#providers)

![Sairen fixes an off-by-one bug in a small Python project and reruns its tests](docs/recordings/fix.gif)

## Why another one

Most of the time you spend waiting on a coding agent goes to round trips. It
asks to read a file, waits, asks to edit it, waits, asks to run the tests, and
each step is another request to the model.

Sairen gives the model a Bash script to write instead of a menu of tools. In the
recording above, the fix, the test run and the diff were a single step, along
these lines:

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
[How it works](docs/how-it-works.md) covers the details.

## Install

On Linux x64 or arm64, or macOS on Apple silicon or Intel, the installer downloads the latest release into `~/.local/bin`. It needs `curl`, `tar` and either `sha256sum` or `shasum`. Sairen uses Bash 4.4 or newer to run commands.

```sh
curl -fsSL https://raw.githubusercontent.com/mintychochip/sairen/main/scripts/install.sh | sh
export PATH="$HOME/.local/bin:$PATH"
cin --version
cin login
```

The `export` lasts for this shell. If `cin` isn't found in a new terminal,
add that line to your shell's startup file.

### Update an existing installation

To update a script installation, run:

```sh
curl -fsSL https://raw.githubusercontent.com/mintychochip/sairen/main/scripts/update.sh | sh
```

Both scripts verify the archive against `SHA256SUMS`. Export `SAIREN_INSTALL_DIR`
to use a different absolute bin directory for both commands. From a checkout,
run `scripts/install.sh` or `scripts/update.sh`, optionally followed by a tag
such as `v0.1.0`. For a manual install, extract the matching archive from
[Releases](https://github.com/mintychochip/sairen/releases) and keep `cin` and
`sairen` together on your `PATH`; the Linux archives also carry `sairen-vfs`.

If the installer reports an unmanaged file, use `command -v cin` to check
which installation you're running. Choose a separate `SAIREN_INSTALL_DIR`
rather than overwriting another installation. For a source build, rebuild
from an updated checkout instead.

### Build from source

The macOS binaries compile and start, but nothing has been run on a Mac yet, so
treat them as experimental; see [macOS](docs/macos.md). On Windows x64 you need
Git for Windows, and some features are missing; see [Windows](docs/windows.md).

To build it yourself you need Linux and Zig 0.17:

```sh
git clone https://github.com/mintychochip/sairen
cd sairen
zig build --release=small
export PATH="$PWD/zig-out/bin:$PATH"
cin login
```

`cin login` lists the providers. Some use your existing account, others take an
API key, and Ollama, LM Studio and llama.cpp need neither. See
[Providers](docs/providers.md).

## Use

Try [your first session](docs/first-session.md) in a temporary Git repository
or run `cin` in a project you trust. You can keep typing while it
works: Enter sends a correction into the current run, and starting a message
with `->` saves it for afterwards. Esc stops the run. `/help` lists the commands.

It also works in scripts and pipes:

```sh
cin -p "fix the failing test"
git diff | cin -p "review this"
cin --json "summarize src/" | jq .
```

Measurements come back as charts and control flow as diagrams, drawn in the
terminal:

![Sairen times two Python functions and charts the results](docs/recordings/chart.gif)

![Sairen draws the branches of a checkout function as a flowchart](docs/recordings/diagram.gif)

All the recordings are real sessions, with model turns played at double speed.

## Before you run it

> [!WARNING]
> By default, commands run with your permissions, without a sandbox or
> confirmation. Only use Sairen on projects you trust. Commit your work
> first. Use [`--sandbox`](docs/settings.md#sandbox) to restrict writes
> to the project and private temporary files.

In a Git project, `/undo` puts back the files the last turn changed and shows you
the list before it does. It can't take back anything else a command did.

![/undo lists the file it would restore and waits for confirmation](docs/recordings/undo.gif)

Sairen is also young, and Linux is the only system it gets real use on. Windows
passes its unit and end-to-end tests on Windows Server 2025; macOS has not been run.

## Documentation

- [Using the terminal](docs/terminal.md)
- [Providers and models](docs/providers.md)
- [Settings and folder trust](docs/settings.md)
- [Skills, plugins, MCP servers, language servers, editors and the browser](docs/extending.md)
- [How it works](docs/how-it-works.md)
- [macOS, experimental](docs/macos.md)
- [Windows](docs/windows.md)

## Development

Run the unit tests, then build the binary the integration tests use:

```sh
zig build test
zig build
```

### Integration checks

Pick the checks for the part you changed. For a macOS cross-compile without
running the binaries, use `zig build check-macos`.

| Area | Command |
| --- | --- |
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

### Documentation checks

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

None of these call a model. The experiments in [bench](bench/README.md) can, and
so does `python3 docs/recordings/record.py zig-out/bin/cin`, which records
the GIFs above from a real session (needs tmux, ffmpeg, Pillow and fontTools).

### Release

Set the same version in `build.zig.zon` and `version_string` in `src/main.zig`,
commit, and push a matching `v*` tag. Running the Release workflow by hand
builds and packs without publishing.

## License

[MIT](LICENSE)
