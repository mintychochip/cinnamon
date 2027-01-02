# Activity logs and privacy (/tool-traces)

<a id="tool-traces" className="command-anchor" />

Sairen records local JSONL traces of tool calls and HTTP request attempts so you can inspect failures, timing, and wasted turns offline.

<Callout type="warn">
In v1, tool tracing is **on by default** while the format settles. Scripts, arguments, and tool output can contain secrets, and Sairen stores them locally on disk until you delete them.
</Callout>

Disable tracing and usage recording for one run with `SAIREN_TRACE=0`, or globally with `cin settings set trace off`:

```bash
SAIREN_TRACE=0 cin -p "fix the failing test"
```

## What gets recorded [#what-gets-recorded]

Each agent process that completes a tool call writes its own private (`0600`) JSONL file under `$XDG_STATE_HOME/sairen/traces/` (or `~/.local/state/sairen/traces/` when `XDG_STATE_HOME` is not an absolute path). Request timing lives beside it under `requests/`.

| Log | Path | Granularity | Recorded fields | Excluded |
| --- | --- | --- | --- | --- |
| **Tool calls** | `traces/*.jsonl` | One versioned object per call (`read`, `write`, `edit`, `patch`, `execute`, `search`, including failed, malformed, and interrupted calls) | Call ID, run and parent IDs, depth, working directory, provider and model, start time, `elapsed_ms`, tool name, arguments, `ok`, result text, edited paths, checks, checklist completion | Image attachments, prompts, reasoning, credentials (though arguments and results may themselves hold sensitive text) |
| **HTTP requests** | `requests/*.jsonl` | One record per HTTP attempt (including refused, interrupted, and transport-failed attempts) | Connection start, monotonic offsets (response head, first SSE event, first text/reasoning/tool content, protocol finish, attempt end), HTTP status, planned retry delay, connection reuse, [hedge](./settings.mdx#hedging-a-slow-first-token) start/win, request size, token counts on success, depth, directory, run and parent IDs | Prompts, reasoning, response text, credentials |

Helpers inside an `execute` script do not receive separate tool records.

Subagents write to separate files so parallel runs never interleave lines. Their records share the root `run_id` and point to the spawning call via `parent_id`. Logs stay local until you delete them; if Sairen cannot write a trace, it warns once on stderr and continues the run.

## Replaying a run [#replaying-a-run]

`cin trace replay` turns local logs into an offline timeline of model turns, tool calls, and subagents, splits wall time between model and tools, and highlights where time may have been lost. It never calls a model.

```bash
cin trace list                  # runs from this directory, newest first
cin trace list --all --last 50  # every directory
cin trace replay                # the latest run from this directory
cin trace replay 3f2a91 --json  # one from the list
```

`RUN` matches the start of a task ID (as printed by `cin trace list`) or a `run_id`, which covers everything that process did. Records written before Sairen stored directories appear only with `--all` and must be replayed by ID. Direct file calls and `search` are counted as scripts in the report.

### Findings explained [#findings-explained]

Each entry under the timeline is marked `recorded` or `estimate` to show what backs it. JSON output exposes the same list under `findings`:

| Finding | Kind | What it means |
| --- | --- | --- |
| `failed_script` | `recorded` | A script exited with failure. |
| `model_retry` | `recorded` | A request was retried. |
| `idle_gap` | `recorded` | A gap of 10 seconds or more. The log does not record why it happened. |
| `failed_edit` | `recorded` / `estimate` | Starts from the edit's own error; time to the later script that edited the path is an estimate and may include other work. |
| `batchable_scripts` | `estimate` | Scripts in consecutive turns that succeeded, are fully understood, and touch separate paths, with no later path or search word appearing in earlier output. Time covers the model turns between them; the model may still have had a reason not visible in the logs. |
| `repeated_read` | `estimate` | The same lines read again with no recorded edit in between. Writes by ordinary commands are not recorded, so the report notes when any ran and stops after commands that commonly modify files. It cannot see when compaction dropped the first copy. |
| `turn_wait` | `estimate` | Time between turns, probably spent waiting for you. |

Because entries can overlap, their durations do not sum to total savings. A script containing a loop, variable, or unfamiliar command supports no claim, making the list a floor rather than a complete accounting. Subagent time is reported separately from the parent's.

Default output names files, directories, and familiar programs without arguments, search patterns, tasks, or output. Pass `--full` to include tool arguments, output, and each subagent's steps — be careful, as those can contain secrets. Replay keeps at most 64 MiB of arguments and output; damaged records and lines over 4 MiB are skipped and counted.

### Exporting and inspecting raw logs [#exporting-and-inspecting-raw-logs]

To export a JSON fixture from a run ID or a JSONL file:

```bash
cin trace capture 3f2a91 --out run.json
```

Omit `--out` to write to stdout. Redaction is enabled by default; pass `--raw` to disable it. Always inspect a fixture before sharing it — pattern matching cannot catch every secret or know which source files are private.

To inspect or delete the raw tool logs directly (separate from request and usage logs):

```bash
jq -s 'sort_by(.started_ms)[] | {started_ms, depth, name, ok, elapsed_ms, output}' \
  "${XDG_STATE_HOME:-$HOME/.local/state}/sairen/traces/"*.jsonl
rm -r "${XDG_STATE_HOME:-$HOME/.local/state}/sairen/traces"
```