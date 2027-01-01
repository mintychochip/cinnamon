# Cinnamon

Cinnamon is a coding agent that runs in your terminal. You describe a change; it
reads the project, edits files and runs your tests. It's written in Zig, builds
to one static 4 MB binary, and works with Claude, ChatGPT, Copilot, most hosted
APIs and local models.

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
Bigger ones can go to subagents, which in a Git project work in their own copy
of the files, so nothing they change reaches yours until it's merged.
[How it works](docs/how-it-works.md) covers the details.

## Install

On Linux x64 or arm64, or macOS on Apple silicon or Intel, install the latest
release into `~/.local/bin`:

```sh
curl -fsSL https://raw.githubusercontent.com/mintychochip/cinnamon/main/scripts/install.sh | sh
cmn login
```

Make sure `~/.local/bin` is on your `PATH`. To update, run:

```sh
curl -fsSL https://raw.githubusercontent.com/mintychochip/cinnamon/main/scripts/update.sh | sh
```

Both scripts verify the archive against `SHA256SUMS`. Export `CINNAMON_INSTALL_DIR`
to use a different absolute bin directory for both commands. From a checkout,
run `scripts/install.sh` or `scripts/update.sh`, optionally followed by a tag
such as `v0.1.0`. For a manual install, extract the matching archive from
[Releases](https://github.com/mintychochip/cinnamon/releases) and keep `cmn` and
`cinnamon` together on your `PATH`; the Linux archives also carry
`cinnamon-vfs`.

The macOS binaries compile and start, but nothing has been run on a Mac yet, so
treat them as experimental; see [macOS](docs/macos.md). There is no Windows
build.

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

Run `cmn` in a project and type what you want. You can keep typing while it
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
