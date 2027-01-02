# Plugins (/plugins)

<a id="plugins" className="command-anchor" />

Plugins let you add custom `m.*` tools, interactive `/commands`, and system-prompt instructions without modifying Sairen itself.

<Callout type="warn">
Plugins run as you, without a sandbox unless [yours is on](./sandbox.mdx#sandbox), so install only plugins you trust. Sairen never loads plugins from project directories, so opening a repository cannot install one.
</Callout>

## Plugin layout [#plugin-layout]

Each plugin is a directory inside `~/.config/sairen/plugins` (or `plugins` under `$SAIREN_CONFIG_DIR` or `$XDG_CONFIG_HOME/sairen`) containing a `plugin.json`:

```text
~/.config/sairen/plugins/deploy/
  plugin.json
  deploy.sh            # executable, in any language
```

Here is an example `plugin.json` that adds a `m.deploy` tool and a `/notes` command:

```json
{
  "description": "Deploys and release notes",
  "instructions": "Deploy to staging before production.",
  "tools": [{
    "name": "deploy",
    "usage": "ENV",
    "description": "deploys the current branch and prints its URL",
    "run": "deploy.sh",
    "concepts": "ship release publish"
  }],
  "commands": [{
    "name": "notes",
    "description": "Draft release notes",
    "prompt": "Draft release notes for $ARGUMENTS from the git log."
  }]
}
```

## Schema and naming rules [#schema-and-naming-rules]

All top-level fields in `plugin.json` are optional.

- **Names:** Plugin folder, tool, and command names must start with a lowercase letter and contain 1 to 32 lowercase letters, digits, `-`, or `_`.
- **Descriptions:** Tools and commands require a one-line description.
- **Tool executables:** A tool's `run` value is a path relative to the plugin folder, not a shell command.

| Extension point | Where it appears | Behavior |
| --- | --- | --- |
| **Tools** (`tools`) | `m.NAME` inside `execute` (subagents too) | Receives arguments and stdin, runs in the script's current directory, and fails the script on nonzero exit. `usage` lists arguments; `concepts` and `example` help `search` find it. |
| **Commands** (`commands`) | `/NAME` in interactive prompt | Sends `prompt` as your message. `$ARGUMENTS` expands to the text typed after the name (or appends to the end if omitted). Single line only. |
| **Instructions** (`instructions`) | System prompt | Included on every request so the model knows your conventions without an extra discovery turn. |

Tool signatures and instructions go out with every request, so keep them concise.

## Inspect and reload plugins [#inspect-and-reload-plugins]

| Action | Command |
| --- | --- |
| List plugins from the shell | `cin extensions` (alias: `cin plugins`) or `./extensions` from the checkout |
| Inspect loaded plugins, tools, commands, and errors in chat | `/extensions` or `./extensions` (no model request) |
| Pick up plugin changes during a session | `/reload` |

A plugin with an error, or a name that is built in or already taken, is skipped as a whole and Sairen reports why.

<Callout type="info">
`--no-tools`, `--serve`, and `--system-file` omit plugins.
</Callout>