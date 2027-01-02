# MCP servers (/mcp-servers)

<a id="mcp-servers" className="command-anchor" />

Sairen connects to stdio and HTTP Model Context Protocol (MCP) servers and exposes their tools to scripts through `m.mcp`—without bloating every request with full JSON tool schemas.

<Callout type="warn">
Servers run as you, without a sandbox unless [yours is on](./sandbox.mdx#sandbox), and inherit the script's environment. Tool descriptions and outputs are marked as untrusted, but they still reach the model. Add only servers you trust.
</Callout>

## Manage servers from the CLI [#manage-servers-from-the-cli]

```bash
cin mcp add files -- npx -y @modelcontextprotocol/server-filesystem .
cin mcp add github \
  --header 'Authorization: Bearer ${GITHUB_TOKEN}' \
  https://api.githubcopilot.com/mcp/
cin mcp list                  # servers, and the tools last seen
cin mcp list files            # ask the server, and print each tool's arguments
cin mcp list files read_file  # one tool's full input schema
cin mcp remove files
```

- `add` saves the server before checking it, so a failed check leaves the entry in place. Run `cin mcp list NAME` to retry, or remove it before adding it again.
- For a command server, pass `--env NAME=VALUE` before `--`.
- For an HTTP server, pass `--header 'NAME: VALUE'` before the URL.
- Both forms accept `--timeout S`.

To run Sairen as an MCP server, use `cin mcp serve [--allow-agent] [--todo-file PATH] [--goal-file PATH]`.

## Configuration file [#configuration-file]

Definitions live in `~/.config/sairen/mcp.json` (or `mcp.json` under `$SAIREN_CONFIG_DIR` or `$XDG_CONFIG_HOME/sairen`), using the standard `mcpServers` format:

```json
{
  "mcpServers": {
    "files": {
      "command": "npx",
      "args": ["-y", "some-server"],
      "env": { "MODE": "ro" }
    },
    "github": {
      "type": "http",
      "url": "https://…",
      "headers": { "Authorization": "Bearer ${GITHUB_TOKEN}" }
    }
  }
}
```

| Field / syntax | Behavior |
| --- | --- |
| `${NAME}` and `${NAME:-default}` | Expanded from the environment at use time. Keep secrets in env vars; `add` refuses to save a secret it recognizes. |
| `timeout` | Seconds allowed per call, including server startup. Default `100`, maximum `3600`. |
| `"disabled": true` | Disables the server without removing its entry. |

`m.mcp list` hides sensitive details: it shows how many arguments a command has (not their values) and omits a URL's password and query string.

### Project `.mcp.json` [#project-mcpjson]

A project can include its own `.mcp.json` using the same format. Because it executes commands, it is loaded only when [its folder is trusted](./folder-trust.mdx#folder-trust)—including in `-p` runs and subagents. Ancestor folders need trust of their own.

- **Precedence:** Your user server wins over project servers, then the nearest trusted folder wins. A disabled or invalid entry still claims its name.
- **Safety:** If your user `mcp.json` cannot be read, no project servers are loaded.
- **Working directory:** Project servers run in the directory containing their `.mcp.json`; your user servers run in the directory the script started in.

## Call tools from scripts [#call-tools-from-scripts]

Inside a script, the model invokes MCP tools like any other command:

```bash
m.mcp files read_file '{"path": "notes.md"}'
m.mcp github search_issues <<'JSON' | head -20
{"query": "is:open label:bug"}
JSON
```

- **Prompt overhead:** Tools are not sent as schemas. The system prompt includes a single line listing server names (and only when at least one server is configured).
- **Discovery:** `search` finds tools and their arguments from the remembered list without starting any server. `m.mcp list SERVER` and the first call to a server refresh that cached list.
- **Lifecycle:** Calls within one script share a live server (including across `m.parallel`), preserving state between calls. When the script ends, is cancelled, or times out, Sairen closes the server's input, waits 1 second, stops it and its child processes, then kills them. If a server crashes, the next call restarts it and reports that its state is gone. Calls are never automatically retried.
- **Output and errors:** Control characters other than tabs and line breaks are stripped from text. Binary content (images, audio, and other files) is written to `mcp-files` in Sairen's state directory (kept for 7 days) and its path is printed. Results over 32 KB are truncated with the full output saved to a file; pass `--full` to print everything (for example, when piping). Tool errors go to stderr and fail the command.
- **Per-call timeout:** Pass `--timeout S` to limit a single call (including listing the server's tools first).

## Limitations [#limitations]

- OAuth sign-in is not supported; use a server that accepts a token in a header.
- Older HTTP+SSE transport, resuming a dropped stream, resources, prompts, sampling, and elicitation are not supported.
- Muse Code, Antigravity, and Mistral Vibe use their own tools, so `m.mcp` is not offered to them.