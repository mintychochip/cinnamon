# Command line (/command-line)

<a id="command-line" className="command-anchor" />

```sh
cin [options] [prompt...]
```

Opens an interactive session, or answers one prompt and exits when -p or --json is given or when stdin or stdout is not a terminal.

### Commands [#commands]

| Command | What it does |
| --- | --- |
| `cin login [provider] [--manual] [--model NAME]` | Sign in to a provider account; --manual prints URL without opening browser |
| `cin login <provider> --api-key - \| --api-key-env VAR` | Save an API key from stdin or an env var |
| `cin logout <provider> \| providers \| models [provider]` | Remove saved credentials, list providers or list models |
| `cin usage [--tokens] [--plans] [--json]` | Show remaining plan limits or local token history |
| `cin trace analyze [--last N] [--json]` | Summarize tool calls across recent tasks |
| `cin trace list [--all] [--last N] [--json]` | List recorded task runs |
| `cin trace replay [RUN] [--full] [--json]` | Show a timeline of a run and where it lost time |
| `cin trace capture [--redact] [--raw] [--out PATH] <RUN\|PATH>` | Export a run or JSONL trace as a JSON fixture |
| `cin modes [provider] \| thinking [provider]` | List inference modes or thinking levels |
| `cin extensions \| plugins` | List loaded extensions and plugins |
| `cin acp [--provider ID] [--model NAME] [--thinking LEVEL]` | Run the Agent Client Protocol server on stdio |
| `cin watch [--no-open]` | Open the live run watcher |
| `cin browser install \| uninstall` | Install or uninstall the browser extension |
| `cin lsp [install [language...]]` | Show or install language servers |
| `cin lsp rename [--apply] PATH LINE COLUMN NEW_NAME` | Rename a symbol using a language server |
| `cin mcp [list [SERVER]] \| remove NAME` | List or remove configured MCP servers |
| `cin mcp add NAME [options] URL \| -- COMMAND [ARG...]` | Register an HTTP or stdio MCP server |
| `cin mcp serve [--allow-agent] [--todo-file PATH] [--goal-file PATH]` | Run Sairen as an MCP server on stdio |
| `cin modeling tree\|check\|validate\|ring PATH \| build JOB NEW_DIR` | Inspect, validate, ring-check or build a model |
| `cin modeling band INNER_DIAMETER WALL WIDTH NEW.step \| verify PATH SPEC.json` | Generate a band STEP file or verify against a spec |
| `cin modeling diff BEFORE AFTER [NEW.ppm] \| dimensions PATH NEW.ppm` | Compare two models or render annotated dimensions |
| `cin modeling section PATH x\|y\|z [AT] NEW.ppm \| slice PATH x\|y\|z [AT]` | Render a cross-section image or slice mesh |
| `cin modeling export PATH NEW.obj\|NEW.stl\|NEW.gltf\|NEW.glb\|NEW.usda [pose]` | Export a model to OBJ, STL, glTF, GLB or USDA |
| `cin modeling inspect PATH [pose] \| render PATH NEW.ppm [pose]` | Inspect model details or render a preview image |
| `cin terminal [name]` | Attach to or open a named terminal |
| `cin inbox [list] \| owners PATH \| send NAME\|ID [TEXT] \| send-owner PATH [TEXT]` | List agents, check file owners or send agent mail |
| `cin settings [list] \| get <key> \| set <key> <value> \| unset <key>` | List, read, write or unset saved defaults |
| `cin settings trust [list\|add\|remove]` | Manage trusted project folders |
| `cin settings role [list] \| set <name> [<model>] [options] \| unset <name> \| reset <name>` | Manage model role assignments |
| `cin theme [check] [--bg #RRGGBB]` |  |

#### Modeling pose and render flags [#modeling-pose-and-render-flags]

| Scope | Flags |
| --- | --- |
| pose | `[--select NAME] [--clip NAME --time SECONDS] [--texture RELATIVE_FILE]` |
| pose edits | `[--move X,Y,Z] [--rotate X,Y,Z] [--scale X,Y,Z] [--explode FACTOR]` |
| render only | `[--mode solid\|wireframe\|xray\|uv\|material] [--view iso\|auto\|front\|right\|top\|quad]` |

### Options [#options]

| Flag | Description |
| --- | --- |
| `-c, --continue` | reopen the last conversation from this directory |
| `-p, --print` | answer on stdout, tool activity on stderr |
| `--json` | one JSON event per line on stdout |
| `--no-tools` | disable all tools and AGENTS.md context (single turn) |
| `--system-file PATH` | replace the system prompt from PATH (implies --no-tools) |
| `--sandbox` | commands can write only in the project and a private /tmp, and Git repositories are read-only: commit outside it; new files and repositories they leave in the project can still run something outside it later |
| `--no-sandbox` | ignore a saved sandbox setting for this run |
| `--sandbox-network on\|off` | network for sandboxed commands (on by default) |
| `--json-object` | request JSON object output where supported |
| `--max-tokens N` | cap output tokens (e.g. 4096) |
| `--limit-tokens N` | stop a -p, --json or goal run after N tokens (500k, 2m) |
| `--limit-cost USD` | the same in dollars, where the model's price is known |
| `--no-thinking` | the same as --thinking off |
| `--serve` | persistent headless JSONL mode on stdin/stdout (implies --no-tools --json) |
| `--provider ID` | claude, chatgpt, copilot, groq, … (cin providers) |
| `-m, --model NAME` | model to use (SAIREN_MODEL) |
| `--mode MODE` | none, standard, or a provider mode (cin modes [provider], SAIREN_MODE) |
| `--thinking LEVEL` | auto, off, low, medium, high, xhigh, max and the rest, as the model offers them (cin thinking) |
| `--base-url URL` | custom endpoint (SAIREN_BASE_URL, key in SAIREN_API_KEY) |
| `--protocol P` | chat, anthropic or responses, for a custom endpoint |
| `-V, --version` | show version and exit |
| `-h, --help` | show this help |

### Providers and tracing [#providers-and-tracing]

Run cin providers for sign-in methods and key variables. Claude, ChatGPT, Copilot and OpenRouter support account sign-in. Hosted providers have default models. For local servers, choose a model; keys are optional. Signing in makes a provider the default. cin settings saves provider, model, endpoint, protocol, isolation and tracing defaults; flags and environment variables win for one run, and credentials aren't settings.

cin usage shows remaining plan limits, like /usage in a session. --tokens or --json shows local token history; add --plans to include limits.

SAIREN_TRACE=0 or trace off in settings turns recording off. Trace analysis shows the 20 most recently active tasks by default; use --last N to select up to 1000. Trace replay shows a timeline of the latest run in this directory, or of RUN from cin trace list, and where it lost time. --full adds scripts and their output, which can hold secrets. Trace capture exports a run or JSONL trace file as a redacted JSON fixture (pass --raw to skip redaction, --out PATH to write atomically).

<Callout type="warn">
Commands the model runs are not confirmed, and not sandboxed without --sandbox or cin settings set sandbox on.
</Callout>

### Exit status [#exit-status]

| Code | Meaning |
| --- | --- |
| `0` | done |
| `1` | failed |
| `2` | usage |
| `3` | spending limit |
| `130` | interrupted |