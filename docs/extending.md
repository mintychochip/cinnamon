# Extending cinnamon

[← Back to the README](../README.md)

## Skills

A skill is a folder with a `SKILL.md` that starts with a short description of
when to use it:

    .agents/skills/add-migration/SKILL.md

    ---
    name: add-migration
    description: Use when changing the database schema.
    ---
    1. Create `migrations/NNNN_name.sql` ...

cinnamon lists each folder name and description in the system prompt, and the model
reads the file with `read` when the work fits. By default it lists the
project's skills, from the current directory up to the repository root. As with
`AGENTS.md`, folders above the current one count only if you've trusted them,
and the nearest skill wins when two share a name.

Skills written for other coding agents work too. cinnamon reads these folders, and
the first one wins when a name repeats at the same level:

- in a project: `.agents/skills`, `.claude/skills`, `.codex/skills`,
  `.cursor/skills`, `.gemini/skills`, `.github/skills`, `.opencode/skills`
- in your home folder: the same, but `~/.copilot/skills` and
  `~/.config/opencode/skills` in place of the last two

As in Claude Code, a skill in `.claude/skills` without a description uses its
first paragraph. Older `.claude/commands/*.md` files aren't read.

`cmn settings set skills all` adds your personal skills from those home
folders, or from only `CINNAMON_SKILLS_DIR` if it's set. They're off by default because
the list goes out with every request, whether or not a skill applies: 38 of
them added about 4,000 input tokens each time. Descriptions are cut at 300
bytes, and past 12 KiB the rest are listed by name only. cinnamon reads the
first 8 KiB of each `SKILL.md` for the listing and lists at most 200 skills.
`cmn settings set skills off` lists none. For one run, set `CINNAMON_SKILLS`
to `project`, `all` or `off`.

To keep a skill for certain [model roles](settings.md#model-roles), name them in its
frontmatter:

    ---
    name: review-checklist
    description: Use when reviewing a diff.
    roles: review, scout
    ---

Only subagents started with one of those roles see it. `default` means the main
agent and subagents without a role, so add it to include them. Without `roles`,
every agent sees the skill. If the nearest of two skills with the same name is
for other roles, the next one is listed instead. `roles` only decides what gets
listed; it doesn't stop an agent from reading the file.

Skills marked `disable-model-invocation: true` aren't listed. cinnamon says which
ones it left out because their `SKILL.md` can't be read or has no description.
Muse Code, Antigravity and Mistral Vibe use their own tools, so cinnamon leaves
this list, plugin instructions and script helpers out of their prompts.

## Plugins

A plugin is a directory in `~/.config/cinnamon/plugins` (or `plugins` under
`$CINNAMON_CONFIG_DIR` or `$XDG_CONFIG_HOME/cinnamon`) with a `plugin.json`:

    ~/.config/cinnamon/plugins/deploy/
      plugin.json
      deploy.sh            # executable, in any language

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

Every field at the top is optional. Plugin folder, tool and command names must
start with a lowercase letter and contain 1 to 32 lowercase letters, digits,
`-` or `_`. Tools and commands need a one-line description. A tool's `run`
is a path relative to the plugin folder, not a shell command.

- **Tools** become `m.NAME` inside `execute`, for subagents too. The program
  gets the arguments and stdin, runs in the script's current directory, and
  fails the script if it exits nonzero. `usage` lists its arguments, and
  `concepts` and `example` help `search` find it.
- **Commands** become `/NAME` in the interactive prompt and send their
  `prompt` as your message. `$ARGUMENTS` is what you typed after the name;
  without it, that text goes at the end. Commands take a single line.
- **Instructions** join the system prompt.

Tool signatures and instructions are sent with every request, so keep them
short; in return the model needs no extra turn to discover them. Run
`cmn extensions` (alias: `cmn plugins`) or `./extensions` from the checkout
to list plugins. In a cinnamon chat, use `/extensions` or `./extensions` to see the
current session’s plugins, tools, commands and loading errors without a model
request. A plugin with a mistake, or with a name that's built in or
already taken, is skipped whole and cinnamon says why. `/reload` picks up changes.

Plugins run as you, without a sandbox unless [yours is on](settings.md#sandbox), so install only ones you trust. cinnamon
never loads them from the project directory, so opening a repository can't
install one. `--no-tools`, `--serve` and `--system-file` leave them out.

## MCP servers

    cmn mcp add files -- npx -y @modelcontextprotocol/server-filesystem .
    cmn mcp add github --header 'Authorization: Bearer ${GITHUB_TOKEN}' https://api.githubcopilot.com/mcp/
    cmn mcp list            # servers, and the tools last seen
    cmn mcp list files      # ask the server, and print each tool's arguments
    cmn mcp list files read_file  # one tool's full input schema
    cmn mcp remove files

`add` saves the server before checking it, so a failed check leaves the
entry in place. Use `cmn mcp list NAME` to retry or remove it before adding
it again. For a command, pass `--env NAME=VALUE` before `--`; for a URL,
pass `--header 'NAME: VALUE'` before the URL. Both accept `--timeout S`.
The definitions are in `~/.config/cinnamon/mcp.json` (or `mcp.json`
under `$CINNAMON_CONFIG_DIR` or `$XDG_CONFIG_HOME/cinnamon`), in the
`mcpServers` shape other clients use:

    { "mcpServers": {
      "files": { "command": "npx", "args": ["-y", "some-server"], "env": { "MODE": "ro" } },
      "github": { "type": "http", "url": "https://…", "headers": { "Authorization": "Bearer ${GITHUB_TOKEN}" } }
    } }

`${NAME}` and `${NAME:-default}` are filled in from the environment when the
server is used, so keep secrets there; `add` refuses to save one it recognises.
`timeout` is how many seconds a call may take, starting the server included:
100 unless you change it, and up to 3600. `"disabled": true` leaves a server
out. `m.mcp list` shows how many arguments a command has but not what they are,
and a URL without its password and query.

A project can have an `.mcp.json` of the same shape. It runs commands, so it
counts only if [its folder is trusted](settings.md#folder-trust), also with
`-p` and in subagents, and folders above need trust of their own. If names
clash, your own server wins, then the nearest folder's; a disabled or invalid
one still keeps its name. If your `mcp.json` can't be read, no project's
servers are used. A project's servers run in the folder of their file, yours in
the one the script started in.

In a script, the model calls tools like any other command:

    m.mcp files read_file '{"path": "notes.md"}'
    m.mcp github search_issues <<'JSON' | head -20
    {"query": "is:open label:bug"}
    JSON

Tools aren't sent as schemas. The system prompt gets one line with the servers'
names, and only if there are any. `search` finds tools and their arguments from
the remembered list, without starting anything; `m.mcp list SERVER` and the
first call to a server bring that list up to date.

Calls in one script share a live server, in `m.parallel` too, so a server can
keep state between them. It stops when the script ends, is cancelled or times
out: its input closes, and a second later it and everything it started are
told to stop, then killed. If a server crashes, the next call starts it again
and says that its state is gone. Calls are never repeated on their own.

Text is printed without control characters other than tabs and line breaks.
Images, audio and other binary content go to `mcp-files` in cinnamon's state
directory, which keeps them for 7 days, and the path is printed. A result over
32 KB is cut, with the whole of it in such a file; `--full` prints everything,
for piping into another program. A tool's error goes to stderr and fails the
command. `--timeout S` sets one call's limit, listing the server's tools first
included.

Servers run as you, without a sandbox unless [yours is on](settings.md#sandbox), with the script's environment. What they
return and how they describe their tools is marked as untrusted, but it still
reaches the model, so add only servers you trust.

OAuth sign-in isn't supported: use a server that takes a token in a header.
Neither are the older HTTP+SSE transport, resuming a dropped stream, resources,
prompts, sampling or elicitation. Muse Code, Antigravity and Mistral Vibe use
their own tools, so `m.mcp` isn't offered to them.

## Language servers

    cmn lsp                       # which servers are installed
    cmn lsp install               # add the missing ones
    cmn lsp install zig go        # or only these

To rename a symbol and its references, run the following from the project
root with the relevant language server installed:

```bash
cmn lsp rename src/config.zig 42 7 newName
cmn lsp rename --apply src/config.zig 42 7 newName
```

The first command previews the edits; the second requests them again and
applies them. Inside `execute`, use `m.rename` with the same arguments.
Line and UTF-8 byte column are both 1-based. Rename uses a separate server
from highlighting and works in headless scripts too. Only text edits to
existing workspace files are supported; file create, move and delete
operations are rejected. An apply is not a multi-file transaction.

In a session, the lines an `edit` or `write` adds take their colours from a
language server, which can tell a parameter from a local or a type from a value.
cinnamon uses `zls`, `rust-analyzer`, `gopls`, `typescript-language-server`,
`basedpyright` and `clangd`, from your `PATH` first and then from its own state
directory. A server starts when a script first touches a file it understands and
stops with the session. Automatic language servers only run in unsandboxed
interactive terminal sessions, not in ACP, `-p`, `--json`, `--serve` or
subagents. A card can wait up to 0.4s for startup and 0.25s for an answer;
after a miss, cards stop waiting for 3s. Without an answer, and for removed lines, the built-in
highlighter's colours stand. The same servers tell the model about
[errors its edits cause](how-it-works.md). After an edit, cinnamon can also
automatically apply a server's preferred quick fix or organise imports in
files the tool edited. It accepts inline edits only, not server commands.
`CINNAMON_LSP=0` turns off automatic highlighting, fixes and error reporting,
not explicit renames.

Nothing is installed until you run `cmn lsp install`. It uses the toolchain
each server belongs to: `zig`, `rustup`, `go`, `npm` and `uv`, skipping any you
don't have. `rust-analyzer` goes into your Rust toolchain, the rest into cinnamon's
state directory. The `zls` build is the one made for your Zig version.

## Inside Paseo and other clients

`cmn acp` speaks the [Agent Client Protocol](https://agentclientprotocol.com)
on stdin and stdout, so another program can be the interface. To choose the
starting model and thinking level, pass `--provider ID`, `--model NAME` and
`--thinking LEVEL` after `acp`. For [Paseo](https://paseo.sh), add this to
`~/.paseo/config.json` and run `paseo reload`:

    "agents": { "providers": { "cinnamon": {
      "extends": "acp",
      "label": "cinnamon",
      "command": ["/home/you/.local/bin/cinnamon", "acp"]
    } } }

The client gets streamed answers and thinking, each script with its output,
the task list, edits as diffs, a row for each subagent, context use,
cancelling, image attachments, model and thinking pickers, and saved sessions
that resume in a new process. Sign in with `cmn login` first. A key that's
only in your shell's environment has to reach the client's own process too.

For cinnamon's own terminal interface in Paseo's new-tab menu, add a profile to
`daemon.terminalProfiles`. That list replaces Paseo's defaults, so keep the
ones you use in it:

    { "id": "cinnamon", "name": "cinnamon", "command": "/home/you/.local/bin/cinnamon",
      "args": ["--", "{{{prompt}}}"] }

Slash commands appear in the client's menu, with those from plugins:
`/goal`, `/autoresearch`, `/verify`, `/eval`, `/diff`, `/undo` (asks first),
`/compact`, `/shake`, `/handoff`, `/new`, `/context`, `/usage`, `/model`, `/thinking`,
`/mode`, `/todo`, `/extensions` and `/help`. `!command` and `.` work too. A
goal's turns all belong to the prompt that started it, so cancelling pauses
it. `/handoff`, `/new` and compacting leave the full conversation saved for
`/resume` in the terminal. Commands about the terminal or sign-in say where
to go instead, and none of them cost a model turn by accident.

`m.ask` shows up as a choice to tap, and waiting for the answer doesn't
count toward the script's timeout. There's nowhere to type one, so open
questions belong in the final answer.

As everywhere in cinnamon, commands run without asking. The client's MCP servers
aren't used; cinnamon's [own](#mcp-servers) are. An
`AGENTS.md` still needs its folder trusted.

## Browser and terminal

    cmn browser install      # once; asks for your password
    cmn browser uninstall
    cmn terminal [name]      # join a terminal cinnamon is using

On Linux, `m.browser` drives your own Chrome, Chromium or Brave. Installing
needs no developer mode or web store: the browser packs cinnamon's extension
with a key made on your machine. The password prompt covers system-wide
registration for the supported browsers it finds. Restart the browser, then
start a new cinnamon session. Run install again after updating cinnamon; it
asks for the password only when registration needs updating.

cinnamon can drive only tabs it opens, in a window of its own, and tabs you share
by clicking its toolbar button. Click again, or press Cancel in the browser's
debugging bar, to take one back. A tab cinnamon has wears a coloured frame and
a label saying what it's doing: the frame glows while it acts, a ring marks each
click, and both stay, calmer, while it waits. They go when you take the tab back,
within a few seconds after Cancel, and are left out of screenshots and of what
the model reads.

`open` goes on in the tab the agent last used of those it opened. A page that's
already showing is left as it is, with whatever is filled in; `--reload` loads
it again, and `--new` opens a second tab. Each agent has its own tab, and one you
shared is navigated only when the agent names it with `-t`. Commands without `-t`
stay in the agent's own last tab, or use a shared one if it has none, so agents
working at once don't land on each other's pages. This needs the current extension:
with an older one, `open` still makes a tab each time and says so. Run `cmn browser
install` and restart the browser to update it.

The browser lets nothing drive a page that holds another extension's frame, which
some password managers add. The agent keeps the tab and is told why the page is out
of reach; it can open another address there or go back, and carries on by itself if
the frame goes away. To let it use such a page, turn that extension off for the site.

On a large page, `read` takes a goal, such as `m.browser read 'invoice 42'`, and
matches words, not meanings. Without a goal it returns an outline; `read rN`
opens a numbered region and `read full` returns everything. `changes` lists
what's different since the last `read` or `changes`. The matching runs inside
the extension.

An element can be named several ways, and one that matches more than once is an
error that lists the candidates:

    m.browser click 12                          # its number from read
    m.browser click 'Add to cart'               # its name
    m.browser click Delete --in 'Invoice 42'    # by its row, card or section
    m.browser type Qty 2 --in 'Trail Tent'
    m.browser click text='Show more'            # anything showing those words
    m.browser click css='[data-testid=save]'    # a CSS selector
    m.browser read css=.price                   # just those elements
    m.browser wait css=.toast

`--in` matches whole words, so `Invoice 4` isn't Invoice 42. After updating
cinnamon, run `cmn browser install` again to get new abilities in the browser. The terminal
[shows the page and each action](terminal.md#while-it-drives-a-browser) as it
happens. Both agent-opened and shared tabs use your logins. The model is told
to ask before it buys, sends, publishes or deletes, but nothing enforces that.
Password values are left out of what it reads, though `eval` can still reach
them. The extension talks to cinnamon through a private Unix socket, so no port is
open. Visible embedded frames are read and driven like the page around them, even
from other sites; their controls get numbers such as `1.2`. `eval` runs only in
the page itself. Firefox, Flatpak browsers and custom `--user-data-dir` profiles
aren't supported.

For API-key providers and OpenRouter, `m.browser capture-key PROVIDER ELEMENT`
reads a key from the page without printing it for the model. cinnamon checks
it against the provider's `/models` endpoint before saving it and selecting
that provider as the default. A public endpoint can't confirm the key.

`m.term` keeps terminals running between scripts, for servers, REPLs and
full-screen programs. They live on cinnamon's own tmux server, apart from your
tmux sessions, and stay up until stopped, even after cinnamon exits. It needs
`tmux`. In `cmn terminal`, you and the model share one screen and keyboard,
so don't type secrets there; Ctrl-B D leaves it running. Without a name,
`cmn terminal` uses `shared`. It creates the named terminal if it doesn't
exist. `m.term list` shows the terminal names.

`m.term job build 'zig build test'` runs a Bash command in such a terminal and
returns at once. When it ends, the agent that started it gets a message with
the exit status, the time it took and the last lines of output. The message
arrives like any other: with the next request while the agent is busy, or as a
new turn in an idle session, and it counts toward the same limit of 10 turns in
a row. The job starts in the script's directory with its exported variables, and
its terminal stays open afterwards, so `cmn terminal build` shows the rest.
Its name can be used again once it's done. Stopping a job sends no report, and
neither does one whose agent has exited. A headless run doesn't wait for its
jobs unless the model does, with `m.inbox wait`.

For a sign-in command that waits for browser approval, use `m.term job` and
let the process report its exit. If the process returns before verification,
`m.term watch login 300 'test -f verified'` checks a readiness signal instead.
Use a read-only Bash check for the intended session, not the sign-in action
itself. Exit 0 means ready, 1 retries after two seconds, and any other status
ends the watch as an error. The deadline in seconds covers even a stuck check
and requires `timeout` or `gtimeout` from coreutils. Check output is discarded.

Like a job, the watch sends one result and wakes an idle session. You don't
need to type “done”. A timeout or error isn't verification, and a successful
check doesn't approve a later action. `m.term stop login` cancels silently.

cinnamon advertises `m.browser` only when the extension is installed and
`m.term` only when `tmux` is available. The [sandbox](settings.md#sandbox)
disables both.
