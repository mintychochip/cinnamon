# Connect other apps (/inside-paseo-and-other-clients)

<a id="inside-paseo-and-other-clients" className="command-anchor" />

`cin acp` speaks the [Agent Client Protocol](https://agentclientprotocol.com) over stdin and stdout so another application can act as Sairen's interface. Pass `--provider ID`, `--model NAME`, and `--thinking LEVEL` after `acp` to choose the starting selection.

## Configure Paseo [#configure-paseo]

Add Sairen to `~/.paseo/config.json`, then run `paseo reload`:

```json
{
  "agents": {
    "providers": {
      "sairen": {
        "extends": "acp",
        "label": "sairen",
        "command": ["/home/you/.local/bin/sairen", "acp"]
      }
    }
  }
}
```

Sign in with `cin login` first. Any API key that lives only in your shell environment must also be exported to the client's process.

To add Sairen's own terminal interface to Paseo's new-tab menu, include it in `daemon.terminalProfiles`. Because that list replaces Paseo's defaults, keep the other profiles you use:

```json
{
  "id": "sairen",
  "name": "sairen",
  "command": "/home/you/.local/bin/sairen",
  "args": ["--", "{{{prompt}}}"]
}
```

## What clients receive [#what-clients-receive]

ACP clients receive streamed responses and thinking, each script with its output, the task list, edits as diffs, a row per subagent, context usage, cancellation, image attachments, model and thinking pickers, and saved sessions that resume in a new process.

When you use Antigravity or Vibe, the task list also shows todos updated through Sairen's MCP tools.

If Antigravity or Vibe stops responding during a turn, Sairen can time out the turn. Time spent running a tool or waiting for a permission decision or an answer does not count toward this timeout.

## Slash commands [#slash-commands]

Built-in and plugin slash commands appear in the client's menu:

`/goal`, `/autoresearch`, `/verify`, `/eval`, `/diff`, `/undo` (prompts first), `/compact`, `/shake`, `/handoff`, `/new`, `/context`, `/usage`, `/model`, `/thinking`, `/mode`, `/todo`, `/extensions`, and `/help`.

`!command` and `.` work as well. Every turn of a goal belongs to the prompt that started it, so cancelling pauses the goal. `/handoff`, `/new`, and compaction leave the full conversation saved for `/resume` in the terminal. Terminal-only and sign-in commands report where to run them instead and never spend a model turn by accident.

## Permissions and questions [#permissions-and-questions]

- `m.ask` appears as a clickable choice. Waiting for the answer does not count toward the script timeout. There is no free-text input, so open-ended questions belong in the final answer.
- As everywhere in Sairen, commands run without asking.
- The client's MCP servers are not used; Sairen's [own MCP servers](./mcp-servers.mdx#mcp-servers) are.
- An `AGENTS.md` still requires its folder to be trusted.