# Noah

A small, fast coding agent for the terminal, written in Zig. Ask for a change
and noah reads the code, edits it and runs the checks while you watch.

![Noah finds an off-by-one bug, fixes it and reruns the tests](docs/recordings/fix.gif)

- **Fewer round trips.** The model gets two tools, `execute` and `search`. One
  script can read, edit and test, with independent jobs running in parallel.
- **Small.** One static 4 MB binary; `noah --help` returns in about 0.2 ms. No
  libc, no threads, nothing beyond the Zig standard library.
- **Your choice of model.** Sign in with Claude, ChatGPT, Copilot or OpenRouter,
  use an API key, or run a local model. 38 providers are built in.
- **Subagents.** Hand off independent tasks, each with its own view of the files
  so their edits don't collide.
- **Steerable.** Type while it works to change course, or start with `->` to
  queue the next task.

> [!WARNING]
> Commands the model runs are not sandboxed, and noah doesn't ask before
> running them. Use it in folders you trust.

## Get started

You need Linux and Zig 0.17.0 or newer.

    git clone https://github.com/mintychochip/noah
    cd noah
    zig build --release=small
    ./zig-out/bin/noah login
    ./zig-out/bin/noah

Put `zig-out/bin` on your `PATH` to run it as `noah` from any project.

    noah                                    # interactive session
    noah "start with this prompt"           # interactive, prompt runs first
    noah -c                                 # reopen the last conversation here
    noah -p "fix the failing test"          # answer on stdout, then exit
    git diff | noah -p "review this"        # piped stdin joins the prompt
    noah --json "summarize src/" | jq .     # one JSON event per line

## See it work

These are real sessions in a small Python project. Model turns play at double
speed, and long still moments are shortened.

### Measure something and chart it

![Noah times two functions and draws the results as a bar chart](docs/recordings/chart.gif)

### Draw how code flows

![Noah reads a function and draws its decisions as a flowchart](docs/recordings/diagram.gif)

### Preview an undo

Ctrl-G searches every command. `/undo` lists the files the last turn changed
before it puts anything back.

![The command palette finds undo, which previews the files it would restore](docs/recordings/undo.gif)

## Handy commands

| Command | What it does |
|:--|:--|
| `/model` | Switch provider or model |
| `/goal TEXT` | Keep working across turns until the goal is done |
| `/undo` | Put back the files the last turn changed |
| `/resume` | Reopen an earlier conversation |
| `/compact` | Summarize older turns to free context |
| `/new` | Start a fresh conversation |
| `/settings` | Change defaults, theme and model roles |
| `/help` | List everything |

## Documentation

- [Using the terminal](docs/terminal.md): editing, commands, images, pins and charts
- [Providers and models](docs/providers.md): sign-in, inference modes, thinking and limits
- [Settings and folder trust](docs/settings.md): saved defaults, model roles and upgrading
- [Extending noah](docs/extending.md): skills, plugins, language servers, editors and the browser
- [How it works](docs/how-it-works.md): the two tools, subagents, traces and measurements

`zig build docs` turns these pages into a searchable site in `zig-out/docs`, which
opens straight from disk. It needs Python 3. A new page or `##` section also
needs a line in `NAV` in `docs/build.py`, which sets the order.

## Not here yet

Automatic compaction in subagents and `-p` runs (a full context window
there comes back as a provider error), Google and Bedrock sign-ins, MCP, permission
prompts, and anything but Linux.

## Checks

    zig build test        # unit tests
    python3 tests/e2e.py  # mock provider plus a PTY driving the real TUI
    python3 tests/acp.py  # `noah acp` driven as a client would
    python3 tests/skills.py  # which skills reach the prompt; needs pexpect
    python3 tests/lsp_rename.py  # mock language server; run after zig build
    tests/browser.sh      # real Chrome in a sandbox; needs bubblewrap
    python3 docs/build.py --check  # broken links, undocumented slash commands

The end-to-end script covers parallel scripts and subagents, search and guide stops,
connection reuse, JSONL events, tool traces, usage across all three protocols,
provider errors, and cancelling mid-stream and mid-`sleep 30` in the terminal.

`bench/ab_test.py` is the separate, opt-in A/B test for whether operation
contracts and richer failure evidence reduce model requests without hurting
correctness. See `bench/README.md`; ordinary checks never call a model.
