# mcode

A minimal coding agent harness in Zig: one agent loop, two tools, and an
interactive terminal mode plus headless text and JSON modes. No
dependencies beyond the Zig standard library, no libc, no threads.

    zig build --release=small
    ./zig-out/bin/mcode

Without arguments on a terminal it opens an interactive session. With
`-p`, `--json`, or piped input or output, it answers one prompt and exits.

    mcode -p "fix the failing test"          # answer on stdout
    mcode --json "summarize src/" | jq .     # one JSON event per line
    git diff | mcode -p "review this"        # piped stdin joins the prompt
    mcode "start with this prompt"           # interactive, prompt runs first

At the interactive prompt, type `/help` to list commands. Both `/new` and
`./new` start a fresh conversation with the same model and project
instructions, clearing the screen back to the banner. Prompts are still
available with Up, but the model no longer sees the previous turns.

The transcript keeps the conversation in front. Replies render as Markdown
in a gutter at a readable measure, wrapped by words as they stream, while
reasoning appears only as `thinking…` in the composer footer. A `mermaid` or
`mmd` fence becomes a terminal flowchart when it closes, and `execute` can
carry the same source in its optional `mmd` detail when the branches belong
with that call. A tool call runs
as one live line and settles in place with its outcome; successful output
doesn't enter scrollback, and failures keep their diagnostic tail.
`--json` still carries every full event.

The prompt is a small inline editor. Alt- or Shift-Enter adds a line, the
arrows move within a multiline draft before they reach history, and going
back through history keeps the draft you were typing. Ctrl- and Alt-arrows
move by word, pasted text keeps its line breaks, and a draft taller than the
screen scrolls within the prompt instead of losing its top. The composer
stays editable even while the model or a tool is silent. Press Enter to
steer the current run: your messages go to the model in order with the
next request, after any tool results. The composer stays fixed at the bottom
of the terminal, idle and during turns alike, and its footer carries the
spinner: the current phase or command, elapsed time, and the provider's
token rate when reported. Tools and subagents keep their own live rows above
it, and the gap that holds the composer down never reaches scrollback. An unsent draft
stays in place when the run ends. Local commands wait until the run finishes,
except `/settings`, which opens over the composer right away.

- `/clear` clears the screen without resetting the conversation (Ctrl-L).
- `/model` shows the active provider and model.
- `/usage` shows recorded token use, including responses from the current
  session.
- `/settings` opens a panel over the composer, even while mcode is
  working. It contains provider logins and model selection from the
  provider's live catalog. The conversation you're in keeps its current
  model; changes apply the next time mcode starts.
- `/exit` or `/quit` closes mcode. Double Ctrl-C also exits.

All commands accept either `/` or `./` and run locally. A mistyped name
such as `/comamnd` gets a local error instead of costing a model turn.
Paths such as `/tmp/file` or `./README.md`, multiline prompts, and prompts
passed on the command line or piped in are still sent to the model as written.

## Providers

    mcode login                # pick from the list
    mcode login claude         # browser sign-in, --manual to paste a code
    mcode login copilot        # GitHub device code
    mcode providers            # what's signed in, what's selected
    mcode models groq          # ask the endpoint what it offers
    mcode --provider chatgpt -m gpt-5.6-sol

`mcode providers` lists all 34 providers, their sign-in methods and key
environment variables. `mcode login` accepts a provider number or ID and
makes that provider the default, settings included.

- **Account sign-in:** `claude`, `chatgpt`, `copilot`, `openrouter`.
  OpenRouter also accepts an API key.
- **API key:** `anthropic`, `openai`, `google`, `xai`, `deepseek`, `mistral`,
  `groq`, `cerebras`, `together`, `fireworks`, `nvidia`, `huggingface`,
  `moonshot`, `zai`, `baseten`, `deepinfra`, `inception`, `minimax`,
  `nebius`, `novita`, `ollama-cloud`, `ovhcloud`, `sambanova`, `scaleway`,
  `siliconflow`, `venice`, `vercel`. Enter a key at the hidden prompt or
  set the variable shown by `mcode providers`.
- **Local:** `ollama`, `lmstudio`, `llamacpp`. `/settings` lists the
  models the server actually has. For a server that requires a bearer
  token, use `mcode login <provider> --api-key-env VAR` or `--api-key -`.

Every hosted provider has a default model. For example, after
`mcode login nvidia`, run `mcode` to use `qwen/qwen4-35b-a3b`.
`--model` overrides `MCODE_MODEL`, then the model in settings, then the
model saved by `mcode login <provider> --model NAME`, then the provider
default.

Underneath there are three wire protocols — Anthropic Messages, OpenAI
Responses and chat completions — so subscriptions run tools properly
rather than through a compatibility shim. Credentials live in
`~/.config/mcode/auth.json` at 0600, written atomically, and keys never
travel in argv. A custom `--base-url` never receives a catalog
credential, though `login <provider> --base-url` can point a saved key at
your own gateway on purpose.

## Settings

At the chat prompt, `/settings` has two rows: provider login and model.
Enter on a provider signs in when needed — account sign-in, a hidden API
key, or a local server — then fetches that provider's model catalog.
Arrows choose from the catalog and typing filters it; you never have to
know or enter a model ID. `L` signs in to a provider again, and Esc steps
back without changing the model. Login and catalog requests don't block
a running turn, whose output keeps landing above the panel.

In the shell, `mcode settings` shows the effective defaults and where
each one came from:

    mcode settings
    mcode settings set provider groq
    mcode settings set model openai/gpt-oss-120b
    mcode settings get model
    mcode settings unset model
    mcode settings set trace off

The keys are `provider`, `model`, `base-url`, `protocol` (`chat`,
`anthropic`, or `responses`, for a custom endpoint), and `trace` (`on`
or `off`). A catalog provider and a custom endpoint are one choice, and
the model belongs to that choice: switching provider or endpoint
clears a model saved for the old one instead of sending a Claude model
to Groq. Signing in moves the saved selection the same way, and
signing out clears a selection that named that provider. A saved
endpoint still never receives a catalog credential; its key, when it
needs one, comes from `MCODE_API_KEY`.

Flags win over settings, and so do `MCODE_PROVIDER`, `MCODE_MODEL`,
`MCODE_BASE_URL`, and `MCODE_TRACE`, each for a single run. Choosing a
provider or endpoint for one run inherits nothing saved, model
included, which is also why subagents always keep their parent's exact
provider and model.
`mcode models` without a provider and the marker in `mcode providers`
follow the same selection as a normal run.

Settings live in `settings.json` beside the credential file, at 0600.
Keys never go in that file or in argv: the panel sends a hidden key
straight to the existing login command over stdin. Writes are
locked and atomic, unknown keys survive them, and a malformed file
produces an error naming the problem rather than getting overwritten.

## Two tools, and where the turns go

The model sees `execute` and `search`. `execute` runs one Bash script with
the native file tools inlined as `m.read`, `m.write` and `m.edit`, beside
ordinary commands, so a batch of work doesn't cost a round trip per call.
The prompt carries their signatures and nothing heavier, which is usually
enough to write the script straight away. When it isn't, `search` ranks the
same catalog by name and by meaning — "fix a typo" finds `edit` — and
returns the usage, an example and the argument schema that the prompt left
out. At four native tools that isn't a smaller prompt yet. It's a prompt
that grows by a signature instead of a schema when a capability arrives,
and a history that holds the output the script chose to print rather than
every intermediate result.

Scheduling sits in the script, because only the model knows which work is
really independent. Jobs in an `m.parallel` block start together and their
output comes back in the order written, however they finish. Statements
fail fast, with pipefail, and a failed job ends the script after the block
joins, so dependent work can't run on half a result. `head` closing a pipe
isn't a failure, though: it asked for a prefix and got one. When
a command's output has to decide what happens next, `m.guide` stops there
and hands that evidence back for a turn:

    m.parallel <<'JOBS'
    m.edit src/a.zig 'old a' 'new a'
    ---
    m.edit src/b.zig 'old b' 'new b'
    JOBS
    out=$(zig build test 2>&1) || m.guide 'tests failed' <<<"$out"

`m.agent` is the same idea taken one level up: it runs this binary again on
a complete task, rather than maintaining a second agent loop in-process.
The child uses the same provider and model and resolves its own credential,
so the script never carries a key. It starts with the system prompt and
`AGENTS.md` instead of the parent's conversation, can use every script
function itself, and returns only its final answer. Several children in an
`m.parallel` block work at the same time, while simple reads and commands
stay in the parent script. Delegation stops two levels deep, and a child
shares the script's timeout and process group, so cancelling the parent
doesn't leave its work running.

An `AGENTS.md` in the working directory is read at startup and placed in
the same system context as mcode's own prompt, in every protocol. This
repo's copy states the principle the tools are built around: a model turn
is the expensive unit, so independent work batches, dependent work waits
for its join, and the next turn is saved for evidence that changes a
decision.

Commands run with your full permissions, without confirmation and without
a sandbox.

## Usage

    /usage                 # inside mcode
    mcode usage            # in the shell
    mcode usage --json

mcode records the token counts a provider reports for each completed model
response, including plain answers, tool turns and subagents. The report
groups the last 24 hours, the last seven days and all recorded history, then
breaks all of it down by provider and model. Cache reads and writes sit inside
input, and reasoning sits inside output, so those subsets aren't counted
twice. When a response doesn't report a count, the report marks the affected
figure with `+` instead of treating the request as free; `--json` also gives
the number of requests behind every figure.

This is local history, not a provider's remaining quota or bill. It can't
backfill work from before recording existed, failed or interrupted responses
don't get invented counts, and a provider that reports nothing still shows
up as an unreported request. Records live in private JSONL files under the
state directory described below, in `mcode/usage/` rather than with tool
traces, and carry only the time, provider, model and token counts.
Neither form reads credentials or makes a network request. `/usage`
graphs fourteen rolling 24-hour periods and scales each model against
the largest; the shell form keeps the wider table.
`MCODE_TRACE=0`, or `trace` set to `off` in settings, turns usage
recording off along with tool traces, and chat requests then don't ask
the provider to include usage either. Some strict chat endpoints reject
that optional request field; when one returns 400 or 422, mcode retries
the request once without it and remembers the rejection for that process
and its subagents if the retry works.

## Tool traces

In v1, tool tracing is on by default while the format settles. That matters:
scripts and their output can contain secrets, and mcode keeps them in a local
record for later inspection or export. Set `MCODE_TRACE=0` for one run,
or run `mcode settings set trace off` for every run, to turn traces and
usage recording off:

    MCODE_TRACE=0 mcode -p "fix the failing test"

Each agent process that completes a tool call gets its own private
(`0600`) JSONL file under `$XDG_STATE_HOME/mcode/traces/`, or under
`~/.local/state/mcode/traces/` when `XDG_STATE_HOME` isn't an absolute
path. One versioned object covers each model-visible `execute` or `search`
call, including failed, malformed and interrupted calls. It carries the
call's ID, run and parent IDs, depth, provider and model, start time and
elapsed milliseconds, tool name, arguments, `ok`, and the output returned
to the model — including the existing 50KB output bound and replacement of
invalid UTF-8. The native functions inside a script don't get separate
records; the script and what it returned are the record. mcode doesn't add
prompts, reasoning or credentials, although a script or its output may
contain sensitive text of its own — a spawning script, for instance,
contains its subagent's task.

Subagents write separate files, so parallel work can't interleave lines.
Their records share the root `run_id` and name the spawning call in
`parent_id`. A future exporter can read the versioned JSONL directly;
nothing is uploaded, and files stay until you delete them. If mcode can't
write a trace, it warns once on stderr and continues the run.

    jq -s 'sort_by(.started_ms)[] | {started_ms, depth, name, ok, elapsed_ms, output}' "${XDG_STATE_HOME:-$HOME/.local/state}/mcode/traces/"*.jsonl
    rm -r "${XDG_STATE_HOME:-$HOME/.local/state}/mcode/traces"

## How it stays small

The request body grows in a single buffer until `/new` rewinds it. The system
prompt, tool schemas and every message are serialized into it once, and
sending a turn appends the closing brackets and hands the buffer to the
TLS writer — nothing is copied or re-serialized per turn, and the
byte-stable prefix is what providers cache. mcode itself stays one blocking
thread — parallel jobs are the script's child processes — tool output
keeps only its last 50KB however long the command
runs, and a scratch arena holding one reply and its tool results is reset
each round trip.

Ctrl-C during a turn shuts down the live socket and kills the running
command's process group from the signal handler, because the standard
library retries reads that a signal interrupted. The history is then
left in a state the next prompt can follow: partial replies are marked
interrupted, and calls that never ran still get results.

## Measured

On this machine, `--release=small`, after a live Groq turn that used a
tool:

| | mcode | pi | jcode (published) |
|:--|--:|--:|--:|
| Binary | 767,008 B static | 165 MB package | — |
| `--help` startup, median | 0.7 ms | 361 ms | — |
| 1 session, PSS | 1.04 MiB | 113 MiB idle | 56.09 MiB |
| Each additional session | 0.48 MiB | — | 0.67 MiB |

Five concurrent mcode sessions totaled 2.94 MiB PSS. The comparison isn't
like-for-like: jcode's numbers come from its December 2026 five-turn
scripted benchmark, and both jcode and pi do far more than mcode does
yet. mcode needs no shared background server to get there, though — each
session is an independent process, and the executable's pages are shared
by the kernel.

## The TUI library

The terminal code is a standalone Zig library, exported as `tui` from
`build.zig`, and mcode's prompt and live output use it throughout. To use it
from another project, add this repository as a dependency in
`build.zig.zon`, then wire the module up in `build.zig`:

```zig
const mcode = b.dependency("mcode", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("tui", mcode.module("tui"));
```

`Session` owns raw modes and reads keyboard, mouse, paste, focus and resize
events; it restores the terminal on the way out, including alternate screen,
mouse reporting and bracketed paste. `Canvas` composes clipped cells with
styles and wide characters, and presentation resends only rows that changed.
Layout splits fixed, percentage and flexible areas, while the widgets cover
wrapped text, panels, scrolling lists, tables, tabs, progress, scrollbars,
status bars and checkboxes. `Markdown` handles complete documents and
streamed lines, with headings, lists, quotes, tables, links, emphasis,
and literal code; a fenced SVG diagram becomes half-block cells when it
closes, while an acyclic Mermaid flowchart gets node cards joined by
rounded connectors. Narrow terminals drop the cards first, then turn the
chart before giving up on it. Bad,
cyclic, or otherwise unsupported source stays readable as code. `Svg` is
also usable directly for static diagrams with paths, shapes, transforms,
strokes, transparency, and labels, though it doesn't fetch images or
apply style sheets, gradients, clips, masks, or animation. `Editor` is the
multiline inline prompt mcode uses, with history and completion. There's a
worked session example at the top of `src/tui.zig`.

Everything runs on Linux with the Zig standard library alone: no libc, no
threads, no allocation per frame once the largest frame has been drawn.

## Not here yet

Session resume, compaction (a full context window comes back as a
provider error), Google and Bedrock sign-ins, MCP, extensions, permission
prompts, retries on rate limits, and anything but Linux.

## Checks

    zig build test        # unit tests
    python3 tests/e2e.py  # mock provider plus a PTY driving the real TUI

The end-to-end script covers parallel scripts and subagents, search and guide stops,
connection reuse, JSONL events, tool traces, usage across all three protocols,
provider errors, and cancelling mid-stream and mid-`sleep 30` in the terminal.

`bench/ab_test.py` is the separate, opt-in A/B test for whether operation
contracts and richer failure evidence reduce model requests without hurting
correctness. See `bench/README.md`; ordinary checks never call a model.
