# Settings and folder trust

[← Back to the README](../README.md)

## Folder trust

The first time you open an interactive session in a folder, cinnamon shows
its path in a trust dialog. Use ↑/↓ to select **Trust and remember**
and press Enter to continue. **Exit** is selected by default, and Esc
always closes cinnamon. Only approve folders you trust: project
instructions can influence the model, and commands run without a sandbox.

Approval is saved in your user `settings.json` for that exact resolved
path, not its subfolders. Run `cmn settings trust list` to see trusted
folders. From a folder, run `cmn settings trust remove` to ask again
next time, or `cmn settings trust add` to approve it in advance.
Non-interactive runs (including `-p`, `--json` and pipes) do not check
folder trust. Only run them in folders you trust.

Approving a folder says nothing about the ones above it. An `AGENTS.md`
or `CLAUDE.md` between the repository root and the folder you're in is used only if its own
folder is trusted too. Otherwise cinnamon doesn't open it, and names it when it
starts. This holds for non-interactive runs and subagents as well. To use the
repository's instructions from its subfolders, run
`cmn settings trust add` at its root.

## Settings

At the chat prompt, `/model` opens straight on the picker for `default`,
the model cinnamon starts on, and `/settings` covers everything else. The
picker lists every signed-in provider and any custom endpoint together,
each under its own heading in All, so switching providers is picking a
model rather than going back through login. `←→` moves between All and one
provider whenever there's more than one, typing filters by words in any
order, and Tab switches to the model roles and back without losing the
catalog or the filter. The subtitle keeps the exact saved
`provider/model`, plus this session's exact model when a flag or an env
var put it somewhere else. You never have to know or enter a model ID.
The list opens at once and fills in as each provider answers; you can
filter and choose while the rest are loading.

`/settings` has nine rows: provider login, decision model, theme, isolation,
token stats, notifications, Christmas mode, compaction, and skills. Typing searches those settings by name, by the words kept for
them, and by what they currently say, so `decider`, `api key`, `token` and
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
together, while the transcript keeps your terminal's own background.
That's why the two light schemes want a light terminal, and why provider
logos and diagrams keep their own colours. `cmn settings set theme dracula`
does the same from the shell, `terminal` hands the colours back, and headless
text and JSON don't change by a byte.

File headers such as `Edit src/ui/output.zig  +1 -1` show the model
request's usage on the right when there is room: `↑` input tokens, `↓`
output tokens and tok/s. File headers from the same request share its
usage; they are not separate charges. The footer under the composer
shows the total across completed requests for the current turn. Its
rate is timed output divided by the combined model request time,
including the wait for the first token, not time spent running tools.
The composer's bottom edge fills up as the context does, heavy
dashes in the frame's colour with the thin ones showing what's left, and
no label on it. That size comes from the last reported input count,
scaled by how the conversation has grown since — the same total `/usage`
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

The keys are `provider`, `model`, `base-url`, `protocol` (`chat`,
`anthropic`, or `responses`, for a custom endpoint), `mode`, `thinking`, `trace` (`on`
or `off`), `stats` (`on` or `off`), `notify` (`on` or `off`), `isolation`, `skills` (`project`, `all`, or `off`), `compaction`, `theme`, and `christmas` (`auto`, `on`, or `off`). A catalog provider and a custom endpoint are one choice, and
the model belongs to that choice: switching provider or endpoint
clears a model saved for the old one instead of sending a Claude model
to Groq. Signing in moves the saved selection the same way, and
signing out clears a selection that named that provider. A saved
endpoint still never receives a catalog credential; its key, when it
needs one, comes from `CINNAMON_API_KEY`.

Flags win over settings, and so do `CINNAMON_PROVIDER`, `CINNAMON_MODEL`,
`CINNAMON_BASE_URL`, `CINNAMON_MODE`, `CINNAMON_THINKING`, `CINNAMON_SKILLS` and `CINNAMON_TRACE`, each for a single run. Choosing a
provider or endpoint for one run inherits nothing saved, model
included, which is also why subagents keep their parent's exact
provider and model unless a role says otherwise.
`cmn models` without a provider and the marker in `cmn providers`
follow the same selection as a normal run.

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

cinnamon first judges whether the work is light or needs careful reasoning. A
local Laya decides that from the role's description (or its prompt) when
`laya-serve` is up, and a word list does when it isn't or Laya is unsure. Then it ranks every
model your signed-in providers list by name: size words such as Haiku, Flash
or Opus, parameter counts and version numbers. Light work gets a small model
and the rest a large one, on your current provider when it has one that fits.
No language model is asked, so picking costs no tokens. A name cinnamon doesn't
know counts as medium-sized.

A ranking is kept for a day when Laya judged it and an hour when the word
list did, or until the role or your providers change. Every launch then takes
the best one whose plan is under 80% used. Only Claude and ChatGPT
subscriptions report that; other providers always count as having room.
`cmn watch` shows how it was picked. If no listed model suits, the subagent
runs on its parent's model, and its row says so.
`--provider` limits the choice to that provider.

`--prompt` adds your own instructions, up to 16 KB, to the system prompt of
subagents in that role; for a longer one, pass `--prompt "$(cat review.md)"`.
Setting a role again replaces all of it, prompt included. A subagent
shows as `Subagent (Review)`, the role in its own colour, then the provider's
logo where the terminal can draw one, and the model. The start of its task is
on the line below.

The system prompt lists your roles with their descriptions, and the model
picks one with `m.agent --role review`. Without `--role` a subagent keeps
its parent's provider, model, mode and thinking. A role without `--provider` runs on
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

### Watching it happen

    cmn watch            # opens a page in your browser; --no-open prints the address

The page shows each subagent as it runs: how its role was judged, the ranked
models and which was picked, then its commands and result. It also lists every
`m.decide` answer with its probabilities. Leave it running and use cinnamon in
another terminal; it sees every session that shares its state directory,
from the moment it starts. It listens on this machine only, at an address with a
random token, and keeps everything in memory.

### Decision models

Decision ("System One") models such as Laya and Jev answer a typed question
with a pick and its probability instead of prose. By default (`auto`) cinnamon
uses a local Laya whenever `laya-serve` answers on localhost:8000, to judge
model roles and to give scripts `m.decide`, so the model can sort or branch
without spending a turn on it. Without one, roles fall back to the word list
and `m.decide` isn't offered. You can also name one, or use `off`:

    cmn settings set decider laya                          # Laya, even if it isn't up yet
    cmn settings set decider typesafe                      # TYPESAFE_API_KEY
    cmn settings set decider openrouter/typesafe/jev-1.16  # your OpenRouter sign-in
    cmn settings set decider http://host:9000/v1#MODEL     # any /v1/systemone server

    kind=$(m.decide --min 0.8 'What failed?' build='compile error' test='failing test' <<<"$out")

Without options it answers yes or no; `--score` rates against ordered levels.
It fails when the answer isn't one of the options or is less sure than
`--min`. `LAYA_API_BASE` and `LAYA_API_KEY` move or unlock the Laya server,
and `CINNAMON_DECIDER_API_KEY` is the key for a URL. The text you ask about goes
to that service. Laya reads about 512 tokens and cinnamon says when it cut the
rest. For roles it only judges the kind of work: Laya judges text well but
doesn't know one model name from another.

Settings live in `settings.json` beside the credential file, at 0600.
Keys never go in that file or in argv: the panel sends a hidden key
straight to the existing login command over stdin. Writes are
locked and atomic, unknown keys survive them, and a malformed file
produces an error naming the problem rather than getting overwritten.

## Upgrading from x2, mcode, pengu or noah

The command is now `cmn`, short for `cinnamon`, with a `cinnamon-vfs` helper. Update shell aliases and
scripts, and rename any `X2_*`, `MCODE_*`, `PENGU_*` or `NOAH_*` environment variables to
`CINNAMON_*`.

To keep your logins, settings, and sessions, exit the old harness. Back up its
`x2`, `mcode`, `pengu` or `noah` directories under `${XDG_CONFIG_HOME:-$HOME/.config}` and
`${XDG_STATE_HOME:-$HOME/.local/state}`, then move them to `cinnamon` in those same
locations. Do not replace an existing `cinnamon` directory. If you use a custom
config directory, point `CINNAMON_CONFIG_DIR` at it instead. If you installed the
browser extension, run `x2 browser uninstall` (or the `mcode`, `pengu` or `noah` equivalent)
before moving the data, then run `cmn browser install` after upgrading.
