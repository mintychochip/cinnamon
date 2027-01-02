# Start and switch sessions (/using-the-terminal)

<a id="using-the-terminal" className="command-anchor" />

Use slash commands at the interactive prompt to manage your session, reload updates, and switch models without leaving the terminal. The completion menu also suggests subcommands such as `/model roles` and `/settings themes`. Type `/help` at any time to list available commands.

## Starting fresh and reloading [#starting-fresh-and-reloading]

- `/new` and `./new` start a fresh conversation with the same model and project instructions, clearing the screen and any active task list. Previous prompts stay available via `Up`, but the model no longer sees earlier turns.
- `/todo` toggles the live task panel on or off, even while a turn is running.
- If the `sairen` binary was rebuilt or reinstalled since startup, `/new` restarts into the new binary. After `/new` or `/reload`, a status line reports whether the build changed and how long ago it was installed.

## Transcript panels [#transcript-panels]

When mouse support is enabled, click a tab in a transcript panel to switch views. Your selection stays in place when you resize the terminal.

## Switching models [#switching-models]

Selecting another model in `/model` keeps your conversation:

- **Compatible API:** Sairen trims older tool output and drops the previous model's reasoning when managing the history itself.
- **Different API, or moving to/from Muse Code, Antigravity, or Mistral Vibe:** the conversation transfers as a plain-text transcript with long tool calls and results shortened. Sairen attempts to save the original conversation for `/resume` before switching.