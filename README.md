# Cinnamon

Cinnamon is a coding agent that runs in your terminal. You describe a change; it
reads the project, edits files and runs your tests. It's written in Zig and
works with Claude, ChatGPT, Copilot, most hosted APIs and local models.

[Install Cinnamon](#install) · [Try a first session](docs/first-session.md) · [Choose a provider](docs/providers.md#providers)

![Cinnamon fixes an off-by-one bug in a small Python project and reruns its tests](docs/recordings/fix.gif)

## Why another one

Most of the time you spend waiting on a coding agent goes to round trips. It
asks to read a file, waits, asks to edit it, waits, asks to run the tests, and
each step is another request to the model.

Cinnamon gives the model a Bash script to write instead of a menu of tools. In the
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

On Linux x64 or arm64, the installer downloads the latest release into
`~/.local/bin`. It needs `curl`, `tar` and either `sha256sum` or `shasum`.
Cinnamon uses Bash 4.4 or newer to run commands.

```sh
curl -fsSL https://raw.githubusercontent.com/mintychochip/cinnamon/main/scripts/install.sh | sh
export PATH="$HOME/.local/bin:$PATH"
cmn --version
cmn login
```

The `export` lasts for this shell. If `cmn` isn't found in a new terminal,
add that line to your shell's startup file.

### Update an existing installation

To update a script installation, run:

```sh
curl -fsSL https://raw.githubusercontent.com/mintychochip/cinnamon/main/scripts/update.sh | sh
```

Both scripts verify the archive against `SHA256SUMS`. Export `CINNAMON_INSTALL_DIR`
to use a different absolute bin directory for both commands. From a checkout,
run `scripts/install.sh` or `scripts/update.sh`, optionally followed by a tag
such as `v0.0.1`. For a manual install, extract the matching archive from
[Releases](https://github.com/mintychochip/cinnamon/releases) and keep `cmn`,
`cinnamon` and `cinnamon-vfs` together on your `PATH`.

If the installer reports an unmanaged file, use `command -v cmn` to check
which installation you're running. Choose a separate `CINNAMON_INSTALL_DIR`
rather than overwriting another installation. For a source build, rebuild
from an updated checkout instead.

### Build from source

There is no native Windows build, and the [macOS port](docs/macos.md) compiles
but has never been run on a Mac.

To build it yourself you need Linux and Zig 0.17:

```sh
git clone https://github.com/mintychochip/cinnamon
cd cinnamon
zig build --release=small
export PATH="$PWD/zig-out/bin:$PATH"
cmn login
```

`cmn login` lists the providers. Some use your existing account, others take an
API key, and Ollama, LM Studio and llama.cpp need neither. See
[Providers](docs/providers.md).

## Use

Try [your first session](docs/first-session.md) in a temporary Git repository
or run `cmn` in a project you trust. You can keep typing while it
works: Enter sends a correction into the current run, and starting a message
with `->` saves it for afterwards. Esc stops the run. `/help` lists the commands.

It also works in scripts and pipes:

```sh
cmn -p "fix the failing test"
git diff | cmn -p "review this"
cmn --json "summarize src/" | jq .
```

Measurements come back as charts and control flow as diagrams, drawn in the
terminal:

![Cinnamon times two Python functions and charts the results](docs/recordings/chart.gif)

![Cinnamon draws the branches of a checkout function as a flowchart](docs/recordings/diagram.gif)

All the recordings are real sessions, with model turns played at double speed.

## Before you run it

**Commands run with your permissions, with no sandbox and no confirmation.** Only
use it on projects you trust, and commit your work first. The optional
[`--sandbox`](docs/settings.md#sandbox) limits writes to the project.

In a Git project, `/undo` puts back the files the last turn changed and shows you
the list before it does. It can't take back anything else a command did.

![/undo lists the file it would restore and waits for confirmation](docs/recordings/undo.gif)

Cinnamon is also young, and Linux is the only system it has been run on.

## Documentation

- [Using the terminal](docs/terminal.md)
- [Providers and models](docs/providers.md)
- [Settings and folder trust](docs/settings.md)
- [Skills, plugins, MCP servers, language servers, editors and the browser](docs/extending.md)
- [How it works](docs/how-it-works.md)
- [macOS, experimental](docs/macos.md)

## Development

```sh
zig build test                 # unit tests
zig build                      # install the binary used by the Python tests
zig build check-macos          # cross-compile for macOS, without running it
python3 tests/e2e.py           # the real terminal UI against a mock provider
python3 tests/acp.py           # editor protocol
python3 tests/headless_compact.py  # compaction in -p, --json and subagents
python3 tests/spending.py      # token and cost limits
python3 tests/skills.py        # skill loading; needs pexpect
python3 tests/secrets.py       # hidden keys; needs pexpect
python3 tests/secret_sources.py  # keys used by location
python3 tests/lsp_rename.py    # language server renames
python3 tests/lsp_errors.py    # errors after an edit; needs pexpect
python3 tests/mcp.py           # MCP servers, mocked
python3 tests/trace_replay.py  # run timelines from made-up logs
tests/browser.sh               # real Chrome; needs bubblewrap
zig run docs/build.zig -- --check  # broken links and undocumented commands
zig build docs && python3 tests/docs.py  # navigation and search (Playwright, Chrome)
```

None of these call a model. The experiments in [bench](bench/README.md) can, and
so does `python3 docs/recordings/record.py zig-out/bin/cinnamon`, which records
the GIFs above from a real session (needs tmux, ffmpeg, Pillow and fontTools).
To release, set the same version in `build.zig.zon` and `version_string` in
`src/main.zig`, commit, and push a matching `v*` tag. Running the Release
workflow by hand builds and packs without publishing.
`zig build docs` builds the docs as a website in `zig-out/docs`; new pages and
sections also need a line in `nav` in `docs/build.zig`.

## License

[MIT](LICENSE)
