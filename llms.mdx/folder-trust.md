# Trusted folders (/folder-trust)

<a id="folder-trust" className="command-anchor" />

Folder trust controls whether Sairen reads project-level instructions (`AGENTS.md`, `CLAUDE.md`) and `.mcp.json` servers from a directory. Approve only repositories and folders you know and trust.

<Callout type="warn">
Project instructions can steer the model, and commands run without a sandbox unless you [turn one on](./sandbox.mdx#sandbox). Non-interactive runs skip the trust prompt, so run them only inside trusted folders.
</Callout>

## Interactive trust dialog [#interactive-trust-dialog]

The first time you open an interactive session in a folder, Sairen displays the folder's path in a trust dialog:

- Press **↑/↓** to select **Trust and remember**, then press **Enter** to continue.
- **Exit** is selected by default.
- Press **Esc** at any time to close Sairen.

Approvals are saved in your user `settings.json` for that exact resolved path—not for its subfolders.

## Manage trusted folders [#manage-trusted-folders]

Use the `cin settings trust` subcommands to inspect or update saved approvals:

| Command | Action |
| --- | --- |
| `cin settings trust list` | List all trusted folders |
| `cin settings trust add` | Approve the current folder in advance |
| `cin settings trust remove` | Remove approval so Sairen prompts again next time |

## Non-interactive runs and parent folders [#non-interactive-runs-and-parent-folders]

- **Non-interactive runs** (`-p`, `--json`, and piped input) skip the trust dialog and can use the current folder's instructions even without saved approval.
- **Parent folders** between the repository root and your current directory are checked independently. Approving a subfolder does not trust folders above it. An `AGENTS.md` or `CLAUDE.md` in an ancestor directory is loaded only if that directory is trusted too; otherwise Sairen skips it and names it at startup. This applies to interactive runs, non-interactive runs, and subagents alike.

<Callout type="info">
To load repository-root instructions when starting Sairen from a subfolder, run `cin settings trust add` at the repository root.
</Callout>