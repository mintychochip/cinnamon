# Settings and folder trust

[← Back to the README](../README.md)

## Folder trust

The first time you open an interactive session in a folder, cinnamon shows
its path in a trust dialog. Use ↑/↓ to select **Trust and remember**
and press Enter to continue. **Exit** is selected by default, and Esc
always closes cinnamon. Only approve folders you trust: project
instructions can influence the model, and commands run without a sandbox
unless you [turn one on](#sandbox).

Approval is saved in your user `settings.json` for that exact resolved
path, not its subfolders. Run `cmn settings trust list` to see trusted
folders. From a folder, run `cmn settings trust remove` to ask again
next time, or `cmn settings trust add` to approve it in advance.
Non-interactive runs (including `-p`, `--json` and pipes) skip the
trust dialog and can use the current folder's instructions even without
saved approval. Only run them in folders you trust.

Approving a folder says nothing about the ones above it. An `AGENTS.md`
or `CLAUDE.md` between the repository root and the folder you're in is used only if its own
folder is trusted too. Otherwise cinnamon doesn't open it, and names it when it
starts. This holds for non-interactive runs and subagents as well. To use the
repository's instructions from its subfolders, run
`cmn settings trust add` at its root.

## Sandbox

Off by default. Turn it on for one run, or for every run from the next start:

    cmn --sandbox
    cmn --sandbox --sandbox-network off
    cmn settings set sandbox on
    cmn settings set sandbox-network off
    cmn --no-sandbox                      # ignore the saved setting once

Scripts the model runs and your `!` commands can then write only in the project
and in temporary files. The project is the Git repository you're in, or
the current folder without one. `/tmp` and `/var/tmp` are private: they last between
scripts in one project, under `/tmp/cinnamon-sandbox-UID`, but hold none of
your other programs' files. Runs with the network on and off have separate ones.
The network is on unless you turn it off.

With [`cmn acp`](extending.md#inside-paseo-and-other-clients) the sandbox moves to each
session's folder, and a session is refused where it can't start. The client has to start
cinnamon in a project folder too.

It needs [Bubblewrap](https://github.com/containers/bubblewrap) and unprivileged user namespaces,
and Linux 6.12 with Landlock while the network is on. If it can't start, or you start
in your home folder, `/tmp` or another shared place, cinnamon says why and
exits. It never runs the commands without it instead.

Subagents run inside the sandbox of the script that started them. They can't leave it
or change it, whatever flags they're given. `m.agent --vfs`,
`--source`, `--snapshot` and `--attempts` work. While a program of yours has a socket in the project, live layers don't,
and say to use a copy.

[MCP servers](extending.md#mcp-servers) that a script calls run inside it too, with the same limits. They're
killed when the script ends, without the moment to shut down they get otherwise.

These can't be contained, so they're off and say so:

- `m.term` and `m.agent --async`. Everything a script starts ends with it,
  including background processes and development servers.
- Commits and anything else that changes a Git repository, `m.agent --worktree`
  included.
- `m.browser`, and `m.inbox` to other agents.
- `/undo`, `/diff` and `/review`, and language servers in the session.
- Muse Code, Antigravity and Mistral Vibe, which run their own commands.
- `/reload`, when the cinnamon binary is in the project. Otherwise it keeps
  the sandbox and network choices the session has.
- With the network off: `m.agent`, `m.batch` and `m.web_search`.

The composer's footer says when the sandbox is on and whether the network is.

cinnamon's settings, credentials, plugins and saved sessions stay read-only, and so
do Git repositories, because their configuration and hooks name programs that
git runs outside later:

- The whole `.git` of the project. For a linked worktree or a submodule that's the
  `.git` file and the repository it names.
- Every `.git` and bare repository already nested in the project, and the empty
  folders of submodules that aren't checked out.
- Hook folders, scripts that hooks link to, and included configuration files in
  the project, when the Git configuration of the project, a nested repository or one of their worktrees names them.

`git status`, `diff`, `log` and other commands that only read work. A commit fails and says
that it has to be made outside the sandbox; one started by another program, as with
`bash -c`, only gets Git's own "Read-only file system". cinnamon adds nothing to your repositories.

To find them, cinnamon searches the project when it starts, for up to 10 seconds. It
won't start the sandbox if it can't finish, if there are more than 256 repositories, in a bare
repository, or when something can't be protected. That includes a hooks folder, included
file or submodule folder that the project should have but doesn't, and one
behind a symbolic link in the project. The message names it.

Traces from subagents are kept; scripts can add trace files but not change old ones. Tools that write in
your home folder fail. `XDG_CACHE_HOME` points into the private `/tmp`
unless you've set it.

What it doesn't protect:

- **Reading.** Commands can read whatever you can, including keys in your home
  folder and cinnamon's own credentials. **While the network is on, they can send any
  of it anywhere.** With it off, output still goes to the model's provider.
- **Local services.** With the network on, commands reach servers on this
  machine and your network, such as a database, a debugging port or SSH.
- **The project.** Nothing in it is safe from deletion or change, apart from
  what's listed above. A build file, `.envrc` or `.mcp.json` written there runs outside
  the sandbox if you use it later, and so do programs in the project that
  are on your `PATH`.
- **Hard links.** A file in the project that has a second name outside it is one file, so
  writing to it changes both. Some package managers link `node_modules` to a shared store this way.
- **New repositories.** A command can create a Git repository in a folder that has none,
  including the project itself. **Git, a shell prompt or an editor you use in
  that folder then runs what its configuration names.** Git in the project
  around it doesn't. cinnamon can't prevent this, so it reports new repositories after the script
  that made them, and again when it exits. In a project so large that the search
  takes more than 50 ms, it checks subfolders only when it exits. Nothing is reported while a script still runs, or if
  cinnamon is killed.
- **Programs in the project that your Git configuration starts.** A hook, filter
  or alias can run a script there, and only hooks that are links to one are followed.
- **What you change meanwhile.** Repositories you add, and hook folders you
  configure, are protected from the next start. If you replace a single
  protected file, such as an included configuration file, a script that's already
  running can write to it until it ends.
- **Some Unix sockets.** cinnamon hides `/run`, `/tmp`, sockets the kernel
  lists by path, including ones in the project, and those directly in your home, `.ssh`, `.gnupg`, `.docker/run`
  and `.1password` folders. One elsewhere, such as in a subfolder of the project, that was bound by a relative path, or that
  appears while a script runs, can still be reached.
- **[Spending limits](#spending-limits).** A script sees the totals of its own run, because its
  subagents add to them, and no others. It can't delete or replace one, but it can overwrite the numbers in it,
  as it could without the sandbox. A limit stops an agent that spends too much, not a
  script that sets out to defeat it.
- **Resources and the kernel.** There are no CPU, memory or disk limits, and
  a kernel bug can defeat it. It isn't a virtual machine.
- **What cinnamon opens itself.** The session still renders images, CAD files and
  videos from the project outside the sandbox.

## Settings

At the chat prompt, `/model` opens straight on the picker for `default`,
the model cinnamon starts on, with categories for **LLM**, **Decision**, and
**Roles** across the top (`Tab` cycles between them). The LLM picker lists
every signed-in provider and any custom endpoint together,
each under its own heading in All, so switching providers is picking a
model rather than going back through login. `←→` moves between All and one
provider whenever there's more than one, and typing filters by words in any
order. Use `Tab` to reach **Decision** (or run `/model decision`); choose
`auto`, a listed OpenCode Go model, one of the presets (`laya`, `typesafe`,
or `openrouter/typesafe/jev-1.16`), `Custom…` to enter a System One URL or
model ID, or `off`, then press Enter. `auto` uses OpenCode Go's `jev-1.16`
when signed in; without an available decision model, role judging falls back
to the word list and `m.decide` has no model to call. **Roles** (`/model roles`)
shows `default`, `decision`, and your subagent roles. Switching categories
keeps the LLM catalog and filter intact.
The subtitle keeps the exact saved
`provider/model`, plus this session's exact model when a flag or an env
var put it somewhere else. You never have to know or enter a model ID.
The list opens at once and fills in as each provider answers; you can
filter and choose while the rest are loading. The last catalog is kept,
and sessions refresh it in the background as they open: within ten
minutes (and with no sign-in since) the kept list is the
whole answer, an older one shows at once and refreshes behind itself,
and a provider that doesn't answer keeps its kept models instead of
dropping out of the list.

`/settings` (also `./settings`) labels speed mode with the default model’s
provider, such as **ChatGPT speed mode** or **Anthropic speed mode**.
**Thinking** is a separate setting. Search for `speed` or `thinking` and press Enter to cycle
through supported values. Each change saves for the next start. `none`
leaves speed to the provider and `auto` leaves thinking to the model.
For this session only, use `/mode` or Shift-Tab in the composer.

The other settings are provider login, theme, isolation,
token stats, notifications, Christmas mode, compaction, skills, hidden secrets,
the sandbox and its network, [Antigravity approvals](providers.md), and the
tool classifier. Typing searches those settings by name, by the words kept for
them, and by what they currently say, so `api key`, `token`, `classify` and
a theme's own name all land on the right row. Arrows and Tab move through
the matches, Enter opens one, Esc clears a query before a second Esc
closes, and the panel keeps its height while the list shrinks. Enter on a
provider signs in when needed — account sign-in, a hidden API key, or a
local server — then fetches that provider's catalog as a shortcut to
default. `L` signs in to a provider again, and Esc steps back without
changing the model. Login and catalog requests don't block a running
turn, whose output keeps landing above the panel.

Open **Compaction** with `./settings compaction` or search for `context`
in `/settings`. Choose a method with ↑/↓ and press Enter to save. At 80%
of a known context window, `auto` (default) chooses a method, `shake` only
trims old tool output, `compact` summarizes with recent turns, and `handoff`
uses a brief without recent turns. `off` disables background cleanup. With
`shake` or `off`, the window can fill up. Manual commands still work.
The choice applies at the next context check and persists across sessions.
From a shell, use `cmn settings set compaction auto`.

The setting also covers `-p`, `--json` and subagents. They look up the
window in the background once a conversation passes about 16k tokens, so
short runs send nothing extra. If the provider refuses a request as too
long, cinnamon trims all tool output, summarizes if that isn't enough
(`shake` never does), and tries once more. The task stays word for word up
to 8 KiB, or a quarter of the conversation up to 64 KiB; a longer one keeps
its start and end. Notices go to stderr, or to a `notice` event with
`--json`. These runs save no full conversation for `/resume`.

**Skills** (`/settings skills`) chooses which [skills](extending.md#skills) the model hears
about: `project` (default), `all` to add your personal ones, or `off`. A change
applies from the next conversation.

The Theme row (or `/settings theme`) lists Terminal, Catppuccin Mocha,
Dracula, Tokyo Night, Nord, Rosé Pine, Gruvbox Dark, One Dark, Solarized
Dark, Catppuccin Latte, and Solarized Light. Arrows preview a scheme on the
session itself, so the transcript above the panel changes as you cycle the
list, alongside the panel and a sample transcript beside it. Nothing is saved
while you look: Enter keeps the scheme, Esc brings the saved colours back right
away, and closing the panel lets the transcript take the freed rows again.
Older scrollback keeps the colours it was printed with, since that belongs to
the terminal. Terminal is the default and leaves the colours to your terminal,
as before.

A theme is a palette rather than a coat of paint, so the composer, syntax,
links, diffs, usage charts, and the rail beside your prompts all move
together. Replies and diffs get shading to match, and the rest of the
transcript keeps your terminal's own background.
That's why the two light schemes want a light terminal, and why provider
logos and diagrams keep their own colours. `cmn settings set theme dracula`
does the same from the shell, `terminal` hands the colours back, and headless
text and JSON don't change by a byte.

File headers such as `Edit src/ui/output.zig  +1 -1` show the model
request's usage on the right when there is room: `↑` input tokens, `↓`
output tokens and tok/s. File headers from the same request share its
usage; they are not separate charges. The footer under the composer
shows the total across completed requests for the current turn. The
rate is output tokens divided by the generation time, from the first
token to the last, so the wait before a reply and time spent running
tools don't count against it. While a reply streams the rate follows
the output as it arrives, estimated from the text until the provider
reports its count.
The composer's bottom edge fills up as the context does, heavy
dashes in the frame's colour with the thin ones showing what's left, and
no label on it. That size comes from the last reported input count,
scaled by how the conversation has grown since — the same total `/context`
splits by source, without parsing the request back to get it. The model's
limit is looked up in the background after the first reply, once per
connection, so a session that never sends a prompt never asks for it and
the fill may appear a prompt after a very short first turn. If the
provider lists no limit, the edge stays bare rather than guessing. Task
progress shares that edge in cyan, and the end of the context fill stays
as a tick in the frame's colour, so a list two thirds done doesn't hide a
context a third full. Open **Token stats** in `/settings` to toggle
input, output, rate, file headers, the composer total, or the context
meter independently. The master switch hides all of them without losing
your choices. They're on by default and only appear in interactive chat.
From the shell, use `cmn settings set stats off` for the master switch,
or `cmn settings set stats-rate off` to hide just the rate.

If you've switched to another window, cinnamon sends a desktop notification
when at least ten seconds of work ends, or as soon as a script asks you a
question: `cinnamon: finished in 2m 10s`, with the project directory's name. A
`/goal`, an `/autoresearch` or a run of queued prompts sends one, at its end,
and work you stop yourself sends none. It goes through the terminal, so it
works over SSH, and it needs a terminal that reports focus; without that
cinnamon stays quiet. kitty, Ghostty, WezTerm, iTerm2, Warp, foot and urxvt get a
notification, and other terminals also get a bell. In tmux, `set -g
focus-events on` is required, `set -g allow-passthrough on` lets the
notification through, and otherwise you get tmux's bell. Enter on the
Notifications row or `cmn settings set notify off` turns them off. They're on
by default and exist only in the interactive session.

While subagents run, each row shows how full its context is, such as
`ctx 17%`, as of its latest reply. If the provider doesn't list the model's
limit, the row shows tokens instead (`ctx 34k`). Chat endpoints report this
only while tracing is on, and terminals under 54 columns leave it out.

In the shell, `cmn settings` shows the effective defaults and where
each one came from:

    cmn settings
    cmn settings set provider groq
    cmn settings set model openai/gpt-oss-120b
    cmn settings get model
    cmn settings unset model
    cmn settings set trace off

The keys are:

- `provider`, `model`, `base-url`, `protocol` (`chat`, `anthropic`, or
  `responses`, for a custom endpoint), `mode`, `thinking`, and
  `decider` ([decision models](#decision-models)).
- `trace`, `notify`, `secrets`, `sandbox`, `sandbox-network`, and `pet`
  (`on` or `off`), `theme`, and `christmas` (`auto`, `on`, or `off`).
- `stats`, `stats-input`, `stats-output`, `stats-rate`, `stats-headers`,
  `stats-footer`, and `stats-context` (`on` or `off`).
- `isolation` (`auto`, `worktree`, `vfs`, `snapshot`, or `shared`),
  `agy-approval` (`ask`, `auto`, or `full`), `skills` (`project`, `all`, or
  `off`), and `compaction` (`auto`, `shake`, `compact`, `handoff`, or `off`).
- `limit-tokens` and `limit-cost` ([spending limits](#spending-limits)).
- `hedge`, `hedge-role`, and `hedge-after` ([hedging a slow first token](#hedging-a-slow-first-token)).
- `classify`, `classify-provider`, and `classify-model` ([tool classification](#tool-classification)).

A catalog provider and a custom endpoint are one choice, and
the model belongs to that choice: switching provider or endpoint
clears a model saved for the old one instead of sending a Claude model
to Groq. Signing in moves the saved selection the same way, and
signing out clears a selection that named that provider. A saved
endpoint still never receives a catalog credential; its key, when it
needs one, comes from `CINNAMON_API_KEY`.

Flags win over settings, and so do `CINNAMON_PROVIDER`, `CINNAMON_MODEL`,
`CINNAMON_BASE_URL`, `CINNAMON_MODE`, `CINNAMON_THINKING`, `CINNAMON_SKILLS`, `CINNAMON_TRACE`, `CINNAMON_CLASSIFY`, `CINNAMON_CLASSIFY_PROVIDER`, `CINNAMON_CLASSIFY_MODEL` and `CINNAMON_DECIDER`, each for a single run. Choosing a
provider or endpoint for one run inherits nothing saved, model
included, which is also why subagents keep their parent's exact
provider and model unless a role says otherwise.
`cmn models` without a provider and the marker in `cmn providers`
follow the same selection as a normal run.

### Spending limits

`-p`, `--json` and [`/goal`](terminal.md#slash-commands) can run for a long time with nobody
watching. A limit stops one after a number of tokens or dollars:

    cmn --limit-tokens 500k -p "fix the failing tests"
    cmn --limit-cost 2.50 --json "update the docs"
    cmn settings set limit-tokens 2m       # for every such run
    cmn --limit-tokens none -p "..."       # but not for this one

There is no limit by default. One total covers the whole run: every reply,
compaction summary and subagent, in any workspace, attempt, fork, background job or
`m.term` terminal. It works with tracing off. A subagent can't raise the limit, though a `cmn` started by a
script can be given a smaller one with the same flags. As with everything a
script does, this is bookkeeping rather than a sandbox.

cinnamon checks the total before each request. **A request already in flight
can go past the limit**, and so can one from each subagent running at the
time, because its size is only known when it ends. Nothing is killed: a script
runs to its end, and an `m.agent` or `m.web_search` it starts after that point
fails. If the limit blocks the next request, the headless run stops with
exit status 3 and a message saying what it used. If the final answer itself
went over the limit, you still get the answer and exit status 0.
Changed files stay, but a headless conversation isn't saved, so going on means
running it again with a higher limit.

A goal pauses instead, and `/goal resume` allows as much again once it's used up. `/goal` shows
what it has used. In a session the limit covers only turns taken while a goal
or `/autoresearch` is active, not ordinary ones, and `cmn acp` takes the same flags.
After `/reload` a goal's count starts over.

Tokens are input plus output as the provider reports them, cache reads included.
When it reports nothing or zero, or a request fails or is interrupted after it was sent,
four bytes count as a token, an image as at most 1,600, and the message says "about".
A request the provider refuses, such as with a rate limit, doesn't count.

Some use still goes uncounted: a request whose process is killed outright, as
`--attempt-timeout` does, a web search that reports no usage, and a `cmn` typed
into a program, such as a nested shell or SSH, that was already running in a
terminal older than the limit. Once a run ends, a `cmn` in a terminal it left open
refuses to start until you unset `CINNAMON_SPENDING` there.

The total is a small file in `/tmp`. The last process using it removes it, and if
all of them were killed, the next start with a limit does.

A cost limit needs a price, and cinnamon doesn't guess one. Only OpenRouter
and OpenCode Go list prices and report what each reply cost — Go by its
list cost, since a reply inside the allowance charges nothing — so
anywhere else a run with `--limit-cost` is refused before its first
request; use `--limit-tokens` there. A
subagent on a model without a known price is refused too. Model-backed web
searches count toward tokens but not dollars, and `m.decide` toward
neither. Muse Code and Antigravity send their own requests, so they can't be
used under a limit. Mistral Vibe also sends its own requests, but a token
limit doesn't block it or count those tokens.

### Model roles

`default` is what cinnamon starts on. Each other role names a model for one
kind of delegated work, so a subagent can run on something cheaper or
stronger than its parent. Four come with cinnamon, each
with instructions and an automatically picked model: `task` for small edits,
`designer` for user interfaces, `review` for finding bugs, and `scout` for
finding things in the code. Saving a role under the same name replaces one,
`role unset` turns it off, and `role reset` brings the original back.

    cmn settings role set fast MODEL --description "simple lookups"
    cmn settings role set review MODEL --provider claude --description "reviewing diffs" \
        --prompt "Report only real bugs, with file and line."
    cmn settings role                  # list them, default first
    cmn settings role unset fast

Default isn't stored beside those roles, and `role set default` says so.
The `provider` or `base-url`, `model`, `mode` and `thinking` keys above are default,
because startup has to move them as one choice; a second copy could send
a model to an endpoint it doesn't belong to. Naming it in
`m.agent --role default` works and changes nothing, since a subagent
without a role already keeps its parent's exact selection.

In a session, Tab in `/model` does the same, as do `/model roles` and the
old `/settings roles` address. Default comes first and edits only its
model, thinking and mode, since delegation text and removal don't apply to it. Add another role by giving it a name
and saying what it's for, then change its model, instructions, thinking or mode, or
remove it. Every role gets the same model picker, which lists every
signed-in provider's catalog together: `←→` switches provider, typing
filters by words in any order, and the names of roles already using a
model show beside it. Default has no `auto`, though. Auto picks delegated
work and falls back to the parent when nothing suits, so it can't be the
model cinnamon itself starts on. Choosing `auto` for another role on a
provider's tab keeps the pick to that provider. A default change applies
to the next start, while other changes apply to the next subagent; the
model hears about new roles in the next conversation, or right away if
this one hasn't started.

Leave the model out and cinnamon picks one from what the role says it is:

    cmn settings role set task --prompt "Small, well-specified edits. Be quick."

cinnamon first judges whether the work is light or needs careful reasoning. The
configured decision model decides that from the role's description (or its
prompt) — OpenCode Go's `jev-1.16` when you're signed in to it — and a word
list does when there isn't one or it is unsure. Then it ranks every
model your signed-in providers list by name: size words such as Haiku, Flash
or Opus, parameter counts and version numbers. Light work gets a small model
and the rest a large one, on your current provider when it has one that fits.
Ranking the names is local; judging the role can use decision model tokens.
A name cinnamon doesn't know counts as medium-sized.

A ranking is kept for a day when a decision model judged it and an hour when
the word list did, or until the role or your providers change. An incomplete
catalog cuts that to five minutes. With multiple candidates, cinnamon takes
the first whose plan is under 80% used, or the least used if all are at or
above 80%. It checks fresh plan data for Claude, ChatGPT, Antigravity and
OpenCode Go. A provider without fresh data counts as having room.
`cmn watch` shows how it was picked. If no listed model suits, the subagent
runs on its parent's model, and its row says so.
`--provider` limits the choice to that provider.

`--prompt` adds your own instructions to the system prompt of subagents in
that role. The same 16 KiB limit applies when you read them from a file
with `--prompt "$(cat review.md)"`.
Setting a role again replaces all of it, prompt included. A subagent
shows as `Subagent (Review)`, the role in its own colour, then the provider's
logo where the terminal can draw one, and the model. The start of its task is
on the line below.

The system prompt lists your roles with their descriptions, and the model
picks one with `m.agent --role review`. Without `--role` a subagent keeps
its parent's provider, model, mode and thinking. A role with a fixed model but no `--provider` runs on
its parent's endpoint, so its model has to exist there; one with a provider
uses that provider's own sign-in. A role uses its own `--mode` and `--thinking` or neither, never
its parent's. Subagents started by a role's subagent stay on that role's
model unless they name another. An unknown role fails before any request.
To try a model once without saving a role, ask for it: the model runs
`m.agent --provider chatgpt --model NAME`, and several in one `m.parallel`
compare providers on the same task. `--model` alone stays on the current
provider, or the role's when combined with `--role`, which keeps the role's
instructions. `m.agent --thinking LEVEL` sets one subagent's level over any of that, which is also how an auto role gets one, since a saved level needs a model of its own.
New roles reach the prompt the next time cinnamon starts. With every other
role turned off, the prompt doesn't mention them.

### Hedging a slow first token

Off by default, because it spends your money to save your time. When a
request hasn't produced its first token within a threshold, cinnamon can
ask a fallback model too, keep whichever answers first, and cancel the
other. The two requests really do run at once, so a model that wakes up
a moment later still keeps the turn.

    cmn settings role set fast MODEL --provider groq
    cmn settings set hedge-role fast
    cmn settings set hedge on
    cmn settings set hedge-after 8s     # the default

The fallback is a [model role](#model-roles), so it carries its own
provider, mode and thinking, and a role without `--provider` runs on the
endpoint already in use. It needs a model of its own rather than `auto`,
and both settings have to be there: the switch alone does nothing, and so
does a role nobody turned on. These are shell settings, like the spending
limits, and they're read when cinnamon starts.

Text, reasoning and a tool call all count as a first token, while
bookkeeping such as Anthropic's `message_start` doesn't, since a queued
request sends that at once and then sits there. The race ends at the
first token, because after that the model is working and a second stream
couldn't be merged. A request that answers promptly pays nothing for the
feature, since the fallback isn't even resolved until the threshold
passes, and the primary keeps its pooled connection either way.

Eight seconds is well past an ordinary first token, thinking blocks
included, and far short of a queued request. `hedge-after` takes `500ms`,
`8s`, `1.5s` or `1m` if your provider is steadier or slower than that.
There's no learned threshold, because a number that moves under you
explains nothing when a second request shows up on a bill.

**You pay for both requests.** A notice after each hedged request names
the model that answered and what the cancelled request used, as a notice
event with `--json`, on stderr with `-p`, and in the transcript
otherwise. [Spending limits](#spending-limits) bound it: the total is
checked again at the threshold, since other agents may have spent it
meanwhile, an unpriced fallback isn't asked under a cost limit, and both
requests count, estimated where a provider reported nothing. Cancelling
really does close the loser's connection, although a provider may still
charge for input it had already taken.

The winner streams live in the terminal, over `cmn acp`, in `-p` and
`--json`, and in subagents, and nothing from the loser reaches the
transcript, the history or a tool call. The next request goes back to
your model. Reasoning stays with the model that thought it in both
directions, since it's signed to that model, so the fallback gets the
conversation without it and the history keeps only the winner's text and
calls. A secrets-scrubbed request is scrubbed for the fallback too.

What it doesn't cover:

- Another protocol. The conversation is written for one of chat,
  Anthropic or Responses, and moving it between them is what `/model`
  does between turns, as text. With Anthropic, both requests must also
  use the same sign-in method (OAuth or API key). Cinnamon warns once
  about an incompatible fallback. It skips a race against the same model
  at the same endpoint.
- Muse Code, Antigravity and Mistral Vibe on either side, since they run
  their own clients.
- Connection setup. The socket wait is where every later stall shows up,
  including a wait for headers, but a connect or TLS handshake that never
  completes still waits for the operating system.
- A refusal on its own. [Rate limits](providers.md#rate-limits) still
  back off and resend, although a fallback already running when the
  primary fails before a first token gets to finish the job.
- An expired fallback sign-in, for that request. Renewing a token can
  wait on a lock and then a token server, so cinnamon never does it
  inside a request that has already stalled. It renews the fallback in
  a child process instead, and races it once that renewal has finished.

### Watching it happen

    cmn watch            # opens a page in your browser; --no-open prints the address

The page shows each subagent as it runs: how its role was judged, the ranked
models and which was picked, then its commands and result. It also lists every
`m.decide` answer with its probabilities. Leave it running and use cinnamon in
another terminal; it sees every session that shares its state directory,
from the moment it starts. It listens on this machine only, at an address with a
random token, and keeps everything in memory.

### Tool classification

In interactive chat, hovering or clicking any `Execute` row opens its full
script, summary, and output tail with no extra setup or model calls. A
separate headless `cinnamon --serve` process also labels each `Execute` call
when it starts and summarizes its outcome when it finishes. That is on by
default, using the session's active model (it follows `/model` switches and
custom endpoints). `/settings` lists it as **Tool classifier**, searchable as
`classify`, and that row's toggle turns it off or on for the running session
at once. To label with a cheaper model or change the saved default:

    cmn settings set classify-provider groq
    cmn settings set classify-model MODEL
    cmn settings set classify off

Muse Code, Antigravity and Mistral Vibe can't run the classifier. On those
sessions, unless you've set `classify-provider`, cinnamon tries a signed-in
chat provider instead, starting with OpenCode Go, then Groq. This can send
script excerpts and the tail of command output to a different provider.
Set `classify-provider` to choose one yourself, or turn classification off.
If no compatible provider is available or the classifier fails repeatedly,
it stops with a notice.

`CINNAMON_CLASSIFY`, `CINNAMON_CLASSIFY_PROVIDER` and
`CINNAMON_CLASSIFY_MODEL` override the saved values for a single run.
Setting either provider or model in the environment also enables classification
unless `CINNAMON_CLASSIFY` explicitly turns it off.

### Decision models

Decision ("System One") models such as Jev and Laya answer a typed question
with a pick and its probability instead of prose. Choose one in `/model` under
the **Decision** category (`/model decision`, or `/settings decider`). By
default (`auto`) cinnamon
uses OpenCode Go's `jev-1.16` when you're signed in to OpenCode Go, to judge
model roles and to give scripts `m.decide`, so the model can sort or branch
without spending a turn on it. Without one, roles fall back to the word list
and `m.decide` isn't offered. A local `laya-serve` is no longer probed
automatically; name one, or use `off`:

    cmn settings set decider auto                           # default: OpenCode Go when signed in
    cmn settings set decider opencode                       # explicitly choose OpenCode Go jev-1.16
    cmn settings set decider opencode/jev-1.14              # another OpenCode Go decision model
    cmn settings set decider laya                           # a local Laya, when you name it
    cmn settings set decider typesafe                       # TYPESAFE_API_KEY
    cmn settings set decider openrouter/typesafe/jev-1.16   # your OpenRouter sign-in
    cmn settings set decider http://host:9000/v1#MODEL      # any /v1/systemone server

    kind=$(m.decide --min 0.8 'What failed?' build='compile error' test='failing test' <<<"$out")

Without options it answers yes or no; `--score` rates against ordered levels.
It fails when the answer isn't one of the options or is less sure than
`--min`. `CINNAMON_DECIDER` overrides the saved value for one run.
`LAYA_API_BASE` and `LAYA_API_KEY` point at and unlock an explicitly named
Laya server, and `CINNAMON_DECIDER_API_KEY` is the key for a URL. The text
you ask about goes to that service; goal evidence reviews send criteria and
shell-expanded check arguments, and the browser shortlist sends the redacted
candidate text. Jev reads up to its 64k context; a smaller model such as Laya
reads about 512 tokens, and cinnamon says when it cut the rest. For roles it
only judges the kind of work: it judges text well but doesn't know one model
name from another.

Settings live in `settings.json` beside the credential file, at 0600.
Keys never go in that file or in argv: the panel sends a hidden key
straight to the existing login command over stdin. Writes are
locked and atomic, unknown keys survive them, and a malformed file
produces an error naming the problem rather than getting overwritten.
