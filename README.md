# mcode

A minimal coding agent harness in Zig: one agent loop, two tools, and an
interactive terminal mode plus headless text and JSON modes. No
dependencies beyond the Zig standard library, no libc, no threads.

    zig build --release=small
    ./zig-out/bin/mcode

Without arguments on a terminal it opens an interactive session. With
`-p`, `--json`, or piped input or output, it answers one prompt and exits.

    mcode -p "fix the failing test"          # answer on stdout
    mcode --json "summarize src/" | jq .     # one JSON event per line
    git diff | mcode -p "review this"        # piped stdin joins the prompt
    mcode "start with this prompt"           # interactive, prompt runs first

A fresh session opens with the wordmark centred above the composer, and a
pastel rainbow drifts diagonally through the letters while the session is
still empty. Submitting anything settles the banner into scrollback on its
first frame, so the animation costs nothing once work starts; `NO_COLOR`
keeps it still from the beginning. Narrow terminals get a smaller cut of the
same lettering, then one line, and a resize or a theme preview centres it
again rather than keeping the old width's padding. At the
interactive prompt, type `/help` to list commands. Both `/new` and
`./new` start a fresh conversation with the same model and project
instructions, clearing the screen and any active task list. `/todo` hides or
shows the live task panel, even while a turn is running. Prompts are still
available with Up, but the model no longer sees the previous turns.

The transcript paints no backgrounds of its own, so everything sits on
your terminal's. Your prompts keep a rail in the composer's frame colour
down their left edge, which is what makes a turn findable once it has
scrolled away, and everything else leans on its marker: a spinner while
work runs, a check or a red rail when it ends, an `[mailbox]` tag for mail,
and syntax colours in code and commands. The theme picker's preview is
the one exception, since a scheme should be judged on the terminal it
asks for. Without `COLORTERM=truecolor` colours take the nearest
256-colour entry.

The transcript keeps the conversation in front. Replies render as Markdown
in a gutter across the terminal's width, wrapped by words as they stream, while
reasoning appears only as `thinking…` in the composer footer. A `mermaid` or
`mmd` fence becomes a terminal flowchart when it closes, and `execute` can
carry the same source in its optional `mmd` detail when the branches belong
with that call. Every agent gets told, Muse included, since its
own prompt would otherwise have it hand-draw boxes in a text fence. A `chart` fence becomes a bar chart, described
[below](#bar-charts). An `md` or `markdown` fence renders its contents, with
nested code fences highlighted. Code fences colour keywords, types, strings
and comments for the common languages, from Go, Odin, Zig, Rust and C to
Python, TypeScript, SQL and HTML; `src/tui/languages.zig` has the whole list, and
a new language is one entry there. A tool call runs
as one live line and settles in place with its outcome; successful output
doesn't enter scrollback, and failures keep their diagnostic tail. A shell
row says what the work was rather than repeating the shell that did it.
Muse Code already sends the model's short label with each Bash result, so
that row settles as `Inspect footer metrics`, while mcode's own scripts
and any call without a usable label become actions such as `read
src/tui.zig:2002–2145 · search "metrics" in src · zig build test`. Section
markers, output caps and chatter redirections don't reach the row, an
inline program gives the file it names and its size instead of its body,
and a long batch counts what it left out while keeping the check it ended
with. Changes aren't paraphrased, because the flags are the news: `sed
-i`, `rm -rf` and `git reset --hard` stay exact, a redirection names its
file, and a failed labelled call names its actions too, since a label
alone can't be debugged. Muse only reports the label with the result, so
a Bash row stays generic while it's still running. While a
script runs, each `m.read` shows its file and line range, and each `m.edit`
and `m.write` shows the lines it changed, up to 24 added and 16 removed.
Subagents show their edits and writes but not their reads. This is only for
you: the model gets the same results as before, headless tool lines use the
same readable display, and `--json` still carries every full event, exact
command included in the arguments.

The prompt is a small inline editor. Alt- or Shift-Enter adds a line, the
arrows move within a multiline draft before they reach history, and going
back through history keeps the draft you were typing. Ctrl- and Alt-arrows
move by word, pasted text keeps its line breaks, and a draft taller than the
screen scrolls within the prompt instead of losing its top. The composer
stays editable even while the model or a tool is silent. Press Enter to
steer the current run: your messages go to the model in order with the
next request, after any tool results. Start a prompt with `->` to
queue it instead: the arrow leaves the text, the frame changes color and says
so, and Backspace at the start of the draft turns it off again, leaving the `-` for
the next Backspace. Waiting tasks
are listed above the frame, and each queued task starts its own turn, in order, once the
current run finishes. Esc, Ctrl-C or a failed run drops the queue, and Up recalls
what it held. The composer stays fixed at the bottom
of the terminal, idle and during turns alike, and its footer carries the
spinner: the current phase or command, elapsed time, and the provider's
token rate when reported. Tools and subagents keep their own live rows above
it, and the gap that holds the composer down never reaches scrollback. The top
edge of the frame names the project directory and its git branch. An unsent draft
stays in place when the run ends. Local commands wait until the run finishes,
except `/model`, `/login` and `/settings`, which open over the composer right
away.

While the session is idle, that footer names the connection on the left and
its bottom edge shows how full the context is. Ghostty and
kitty can draw real images, so there the provider's logo, in its own
colours, stands in for its name and the model reads as a name rather than an ID: `claude-opus-5-6`
becomes `Claude Opus 5.6`, and `accounts/fireworks/models/glm-5p3-flash`
becomes `GLM-5.3 Flash`. An ID that doesn't have a plain shape — a snapshot
date, a routing variant, an internal codename — stays exactly as the
provider spelled it. Other terminals, tmux included, and custom endpoints
keep the exact `provider/model`, which `/model` also always shows in its
picker.

Ctrl-V pastes an image from the clipboard, using `wl-paste` on Wayland or
`xclip` on X11. It shows as a small picture icon in your text, and
the model gets the picture along with it. The icon needs a Nerd Font, which
Ghostty has built in. You can paste several, and Backspace
removes one whole. PNG, JPEG, WebP and GIF up to 3.75 MB work, and the
model has to accept images. Copies stay in `~/.local/state/mcode/images`
(under `$XDG_STATE_HOME` if set) until you delete them. Your terminal's own
paste shortcut still pastes text.

- `/clear` clears the screen without resetting the conversation (Ctrl-L).
- `/goal TEXT` works toward a goal across as many turns as it takes. When
  the model stops without saying the goal is done or blocked, mcode starts
  the next turn. Steer it as usual by typing. Esc or Ctrl-C pauses it right away;
  `/goal pause` waits for the current turn. `/goal resume` or `.` continues,
  `/goal` shows the goal, and `/goal clear` drops it. If the model is blocked
  on you, your next prompt continues the goal. It also pauses after a
  provider error, two turns without a tool call, or 50 turns. The model
  judges completion itself, so check work that matters. `/new` and `/reload`
  drop the goal; after a reload, Up recalls it.
- `/autoresearch TEXT` improves something you can measure, such as
  `/autoresearch make the parser benchmark faster without breaking the tests`.
  The model picks a metric and measures a baseline, then tries one idea at a
  time, keeping only changes that beat the noise and pass the checks. It's told
  to work on an `autoresearch/` branch in its own git worktree, and to log
  every result, failures included, in `autoresearch.md` there. It runs on the
  `/goal` loop, so steering, `pause`, `resume`, `clear`, Esc and the
  50-turn pause work the same, and only one of the two can be active. Without a target
  or limit in TEXT it keeps experimenting until it pauses. These rules are
  instructions to the model, not a sandbox, and every turn uses tokens.
- `/model` opens the model picker itself, for the model mcode starts on.
  Every signed-in provider sits under its own heading, typing filters, and
  Tab reaches the model roles. The highlighted model's thinking levels sit
  under the list, and Shift-Tab cycles them. `/model roles` starts at that list, and
  `/model review` starts at that role's picker.
- `/usage` shows what fills the current context, then recorded token use,
  including responses from the current session.
- `/login` picks a provider to sign in to, and `/login claude` goes straight
  to that provider's sign-in. Both use the same panel as `/settings`. If a saved
  sign-in has expired or been revoked, mcode still opens and says so; sign
  in with `/login` and the session connects right away. The highlighted
  provider's logo shows beside the list and its sign-in when the panel is
  wide enough.
- `/settings` opens a panel over the composer, even while mcode is
  working. It contains provider logins, the decision model, themes, and
  the token stats switch, and typing searches those settings. Models and
  roles live in `/model` instead. Choosing the default model there moves
  this session to it, mid-turn from the next prompt, and keeps the
  conversation. A model on a different API (say Anthropic to OpenAI), or a
  move to or from Muse Code, can't read it, so that one starts with `/new`.
- `/reload` restarts into the mcode binary now on disk, in the same terminal
  and with the conversation, its model, and your prompt history intact. When
  working on mcode itself, run `!zig build --release=small`, then `/reload`.
  The system prompt, tools and `AGENTS.md` are read fresh, so the next
  request misses the provider's prompt cache once. If the new build doesn't
  start, the running session stays as it was. The task panel isn't carried.
- `/exit` or `/quit` closes mcode. Esc or Ctrl-C stops the current turn;
  double Ctrl-C also exits.

Two shortcuts work without a slash:

- `.` on its own continues the conversation. If the last prompt failed
  before any reply, it sends that prompt again.
- `!command` runs in Bash without a model turn. Its output appears in the
  transcript and joins the conversation, so your next prompt can refer to
  it. There's no timeout; Esc or Ctrl-C cancels it. Each command starts in mcode's
  directory with no stdin, so `cd` doesn't persist and full-screen programs
  won't work.

Typed during a turn, both wait until it finishes.

All commands accept either `/` or `./` and run locally. A mistyped name
such as `/comamnd` gets a local error instead of costing a model turn.
Paths such as `/tmp/file` or `./README.md`, multiline prompts, and prompts
passed on the command line or piped in are still sent to the model as written.

## Providers

    mcode login                # pick from the list
    mcode login claude         # browser sign-in, --manual to paste a code
    mcode login copilot        # GitHub device code
    mcode providers            # what's signed in, what's selected
    mcode models groq          # ask the endpoint what it offers
    mcode --provider chatgpt -m gpt-5.6-sol

`mcode providers` lists all 38 providers, their sign-in methods and key
environment variables. `mcode login` accepts a provider number or ID and
makes that provider the default, settings included.

- **Account sign-in:** `claude`, `chatgpt`, `copilot`, `openrouter`.
  OpenRouter also accepts an API key.
- **API key:** `anthropic`, `openai`, `google`, `xai`, `deepseek`, `mistral`,
  `groq`, `cerebras`, `together`, `fireworks`, `nvidia`, `huggingface`,
  `moonshot`, `zai`, `baseten`, `deepinfra`, `inception`, `minimax`,
  `nebius`, `novita`, `ollama-cloud`, `ovhcloud`, `sambanova`, `scaleway`,
  `siliconflow`, `venice`, `vercel`, `muse`, `stepfun`, `stepfun-plan`. Enter a key at the hidden prompt or
  set the variable shown by `mcode providers`.
- **Local:** `ollama`, `lmstudio`, `llamacpp`. `/model` lists the
  models the server actually has. For a server that requires a bearer
  token, use `mcode login <provider> --api-key-env VAR` or `--api-key -`.

`muse-code` uses a Muse Code subscription through the installed `muse`
command, because Meta only honors the plan inside its own client. That
client does the work with its own tools, prompt, permissions and session, so
mcode's tools, `m.agent` and `--no-tools` don't apply, and a message sent
mid-turn waits for the turn to end. `mcode login muse-code` uses the sign-in
`muse` already has, or starts one.

`muse` reaches the same models with mcode's own tools, through Meta's
pay-as-you-go Model API and a key from dev.meta.ai.

`stepfun` is StepFun's pay-as-you-go API and `stepfun-plan` its Step Plan
subscription. They use the international site; an account from the China
site needs its own endpoint, which the sign-in remembers:

    mcode login stepfun --base-url https://api.stepfun.com/v1
    mcode login stepfun-plan --base-url https://api.stepfun.com/step_plan/v1

Every hosted provider has a default model. For example, after
`mcode login nvidia`, run `mcode` to use `qwen/qwen4-35b-a3b`.
`--model` overrides `MCODE_MODEL`, then the model in settings, then the
model saved by `mcode login <provider> --model NAME`, then the provider
default.

Underneath there are three wire protocols — Anthropic Messages, OpenAI
Responses and chat completions — so subscriptions run tools properly
rather than through a compatibility shim. Credentials live in
`~/.config/mcode/auth.json` at 0600, written atomically, and keys never
travel in argv. A custom `--base-url` never receives a catalog
credential, though `login <provider> --base-url` can point a saved key at
your own gateway on purpose.

### Inference modes

    mcode modes                       # what each provider offers
    mcode --mode flex -p "..."        # one run; MCODE_MODE does the same
    mcode settings set mode flex      # saved for the current provider
    /mode priority                    # this session, keeping the conversation

`flex` and `spot` trade speed or availability for price or higher limits.
`priority`, `fast` and `ultrafast` usually cost more. `standard` asks for
ordinary capacity where a provider has a name for it, `auto` lets the
provider choose, and `none`, the default, sends nothing. mcode translates
these to each provider's request: a `service_tier` value, Anthropic's
`speed`, Vercel's gateway option, or a separate model ID on Fireworks,
Together, Moonshot, Baseten, MiniMax, Nebius, Novita and Hugging Face.

A mode the provider doesn't offer is an error before any request. Whether
your model and plan include it is the provider's call, and mcode doesn't
keep a list of models; a refusal names the mode and any swapped model ID.
Flex requests can queue for minutes, so give scripts with subagents a longer
timeout. If the reply names a different tier, mcode says so
once. Exhausted capacity is retried in the same mode and never moved to a
dearer one. Subagents and `/reload` keep the mode; switching provider clears
a saved one. A mode that changes the model ID starts a new prompt cache.
Batch APIs aren't modes here, since an agent needs each reply to continue.

### Thinking

Shift-Tab in the composer cycles how hard the model thinks, without
touching your draft, and the footer always shows where it landed:
`claude/claude-sonnet-4-6 · high`. Alt-T does the same and Alt-Shift-T goes
back, which matters while a completion menu is up, because then Shift-Tab
still moves the choice. `/thinking` says what this model offers, and
`/thinking xhigh` sets it by name.

    mcode thinking                    # what each provider's default model takes
    mcode --thinking xhigh -p "..."   # one run; MCODE_THINKING does the same
    mcode settings set thinking high  # saved for the current model
    m.agent --thinking low '...'      # one subagent, whatever its role says

The levels follow the provider *and* the model, gaps and all. Claude 4.6
has `max` and no `xhigh`, GLM-5.3 and Kimi K3 can't turn thinking off,
Mercury starts at `instant`, Novita only switches it on or off, and
OVHcloud and LM Studio document no control at all. Where a catalog
publishes a model's levels — Anthropic, ChatGPT, Copilot, DeepSeek,
Mistral, OpenRouter, Hugging Face, Vercel and Venice do — the published
set wins over mcode's table, in `/model` and in the session, so a model
that gains a level overnight offers it that morning. A level a model
doesn't have is an error before any request, and it lists the ones it does.

`auto`, the default, sends nothing, and that isn't always a middle
setting: Claude 4.6 and Mistral Small don't think at all without a field,
while GLM, Kimi and MiniMax default to their top level. Underneath, mcode
sends each provider its own form — adaptive thinking plus effort on
Anthropic, `reasoning.effort` on Responses, a toggle on Novita, a token
budget on SiliconFlow, Muse Code's own `--reasoning-effort` — and it
carries the reasoning back where the provider wants it. That last part is
what keeps a tool loop thinking instead of starting over at every call:
Claude's signed blocks, Responses' encrypted items, DeepSeek's
`reasoning_content` (which it demands), Mistral's thinking chunks and
Gemini's thought signatures all return in their own shape, and they leave
the conversation when you switch provider, since only whoever produced
them can read them.

In `/model`, the highlighted model's levels sit under the list, Shift-Tab
cycles them, and Enter saves the level beside the model. Each role has a
Thinking row too, so `review` can think at `max` while `scout` stays low.
A level chosen mid-turn waits for the next turn, because a tool loop's
history is signed against the thinking that produced it. Subagents keep
their parent's level unless a role or `--thinking` gives them their own,
auto roles get theirs per run, and `/reload` carries it. Usage rows split
by level, so `mcode usage` shows what `xhigh` actually costs you. ChatGPT's
`ultra` isn't offered, since it's a delegation mode in OpenAI's own client
rather than a depth; Muse Code's is real, so it's there.

### Rate limits

A request refused with HTTP 408, 429, 498, 503 or 529 is sent again, up to five times.
mcode waits as long as `Retry-After` asks, or backs off from one second,
doubling each time; a little jitter keeps parallel subagents from returning
together. The composer footer counts down, headless runs say so on stderr, and
Esc or Ctrl-C cancels the wait. It gives up at once when the total wait would pass two
minutes or OpenAI reports an exhausted quota. A reply that has started
streaming is never resent. A subagent's waits still count against its script's
timeout. `MCODE_RETRIES` changes the limit, and `0` turns retries off.

### Output limits

Providers differ in what they call the output cap and in what they do
without one: Groq's default is 1024 tokens and Fireworks' is 2048, too short
for a large script. `src/provider/limits.zig` has a row for each provider with the
field name it takes and whether mcode sends a cap from the start:

- Claude models get their documented maximum. Other models on an Anthropic
  endpoint get 16384.
- Groq, Fireworks, NVIDIA, Baseten, Inception, Novita and SiliconFlow get
  32768, because their own default is short, varies or isn't dependable.
- The rest keep the provider's default, so a cap doesn't narrow routing or
  use up a rate limit without need.

If a reply is cut off below 65536 tokens, later requests ask for 65536. If
the endpoint refuses a cap mcode chose, mcode steps it down or drops it and
sends the request again. `--max-tokens N` turns all of this off and sends
`N`. ChatGPT sign-ins accept no cap, so the flag only prints a warning there.

## Folder trust

The first time you open an interactive session in a folder, mcode shows
its path in a trust dialog. Use ↑/↓ to select **Trust and remember**
and press Enter to continue. **Exit** is selected by default, and Esc
always closes mcode. Only approve folders you trust: project
instructions can influence the model, and commands run without a sandbox.

Approval is saved in your user `settings.json` for that exact resolved
path, not its subfolders. Run `mcode settings trust list` to see trusted
folders. From a folder, run `mcode settings trust remove` to ask again
next time, or `mcode settings trust add` to approve it in advance.
Non-interactive runs (including `-p`, `--json` and pipes) do not check
folder trust. Only run them in folders you trust.

## Settings

At the chat prompt, `/model` opens straight on the picker for `default`,
the model mcode starts on, and `/settings` covers everything else. The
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

`/settings` has four rows: provider login, decision model, theme, and
token stats. Typing searches those settings by name, by the words kept for
them, and by what they currently say, so `decider`, `api key`, `token` and
a theme's own name all land on the right row. Arrows and Tab move through
the matches, Enter opens one, Esc clears a query before a second Esc
closes, and the panel keeps its height while the list shrinks. Enter on a
provider signs in when needed — account sign-in, a hidden API key, or a
local server — then fetches that provider's catalog as a shortcut to
default. `L` signs in to a provider again, and Esc steps back without
changing the model. Login and catalog requests don't block a running
turn, whose output keeps landing above the panel.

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
logos and diagrams keep their own colours. `mcode settings set theme dracula`
does the same from the shell, `terminal` hands the colours back, and headless
text and JSON don't change by a byte.

Token stats sit in the footer under the composer: `↑` input tokens, `↓`
output tokens and tok/s for the latest response, as the provider reports
them. The rate covers the whole request, including the wait for the first
token. The composer's bottom edge fills up as the context does, heavy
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
context a third full. Enter on the row turns the stats on or off right
away, fill included, and
`mcode settings set stats off` does the same from the shell. They're on
by default and exist only in the interactive session.

While subagents run, each row shows how full its context is, such as
`ctx 17%`, as of its latest reply. If the provider doesn't list the model's
limit, the row shows tokens instead (`ctx 34k`). Chat endpoints report this
only while tracing is on, and terminals under 54 columns leave it out.

In the shell, `mcode settings` shows the effective defaults and where
each one came from:

    mcode settings
    mcode settings set provider groq
    mcode settings set model openai/gpt-oss-120b
    mcode settings get model
    mcode settings unset model
    mcode settings set trace off

The keys are `provider`, `model`, `base-url`, `protocol` (`chat`,
`anthropic`, or `responses`, for a custom endpoint), `mode`, `thinking`, `trace` (`on`
or `off`), `stats` (`on` or `off`), and `theme`. A catalog provider and a custom endpoint are one choice, and
the model belongs to that choice: switching provider or endpoint
clears a model saved for the old one instead of sending a Claude model
to Groq. Signing in moves the saved selection the same way, and
signing out clears a selection that named that provider. A saved
endpoint still never receives a catalog credential; its key, when it
needs one, comes from `MCODE_API_KEY`.

Flags win over settings, and so do `MCODE_PROVIDER`, `MCODE_MODEL`,
`MCODE_BASE_URL`, `MCODE_MODE`, `MCODE_THINKING` and `MCODE_TRACE`, each for a single run. Choosing a
provider or endpoint for one run inherits nothing saved, model
included, which is also why subagents keep their parent's exact
provider and model unless a role says otherwise.
`mcode models` without a provider and the marker in `mcode providers`
follow the same selection as a normal run.

### Model roles

`default` is what mcode starts on. Each other role names a model for one
kind of delegated work, so a subagent can run on something cheaper or
stronger than its parent. Four come with mcode, each
with instructions and an automatically picked model: `task` for small edits,
`designer` for user interfaces, `review` for finding bugs, and `scout` for
finding things in the code. Saving a role under the same name replaces one,
`role unset` turns it off, and `role reset` brings the original back.

    mcode settings role set fast MODEL --description "simple lookups"
    mcode settings role set review MODEL --provider claude --description "reviewing diffs" \
        --prompt "Report only real bugs, with file and line."
    mcode settings role                  # list them, default first
    mcode settings role unset fast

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
model mcode itself starts on. Choosing `auto` for another role on a
provider's tab keeps the pick to that provider. A default change applies
to the next start, while other changes apply to the next subagent; the
model hears about new roles in the next conversation, or right away if
this one hasn't started.

Leave the model out and mcode picks one from what the role says it is:

    mcode settings role set task --prompt "Small, well-specified edits. Be quick."

mcode first judges whether the work is light or needs careful reasoning. A
local Laya decides that from the role's description (or its prompt) when
`laya-serve` is up, and a word list does when it isn't or Laya is unsure. Then it ranks every
model your signed-in providers list by name: size words such as Haiku, Flash
or Opus, parameter counts and version numbers. Light work gets a small model
and the rest a large one, on your current provider when it has one that fits.
No language model is asked, so picking costs no tokens. A name mcode doesn't
know counts as medium-sized.

A ranking is kept for a day when Laya judged it and an hour when the word
list did, or until the role or your providers change. Every launch then takes
the best one whose plan is under 80% used. Only Claude and ChatGPT
subscriptions report that; other providers always count as having room.
`mcode watch` shows how it was picked. If no listed model suits, the subagent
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
New roles reach the prompt the next time mcode starts. With every other
role turned off, the prompt doesn't mention them.

### Watching it happen

    mcode watch            # opens a page in your browser; --no-open prints the address

The page shows each subagent as it runs: how its role was judged, the ranked
models and which was picked, then its commands and result. It also lists every
`m.decide` answer with its probabilities. Leave it running and use mcode in
another terminal; it sees every session that shares its state directory,
from the moment it starts. It listens on this machine only, at an address with a
random token, and keeps everything in memory.

### Decision models

Decision ("System One") models such as Laya and Jev answer a typed question
with a pick and its probability instead of prose. By default (`auto`) mcode
uses a local Laya whenever `laya-serve` answers on localhost:8000, to judge
model roles and to give scripts `m.decide`, so the model can sort or branch
without spending a turn on it. Without one, roles fall back to the word list
and `m.decide` isn't offered. You can also name one, or use `off`:

    mcode settings set decider laya                          # Laya, even if it isn't up yet
    mcode settings set decider typesafe                      # TYPESAFE_API_KEY
    mcode settings set decider openrouter/typesafe/jev-1.16  # your OpenRouter sign-in
    mcode settings set decider http://host:9000/v1#MODEL     # any /v1/systemone server

    kind=$(m.decide --min 0.8 'What failed?' build='compile error' test='failing test' <<<"$out")

Without options it answers yes or no; `--score` rates against ordered levels.
It fails when the answer isn't one of the options or is less sure than
`--min`. `LAYA_API_BASE` and `LAYA_API_KEY` move or unlock the Laya server,
and `MCODE_DECIDER_API_KEY` is the key for a URL. The text you ask about goes
to that service. Laya reads about 512 tokens and mcode says when it cut the
rest. For roles it only judges the kind of work: Laya judges text well but
doesn't know one model name from another.

Settings live in `settings.json` beside the credential file, at 0600.
Keys never go in that file or in argv: the panel sends a hidden key
straight to the existing login command over stdin. Writes are
locked and atomic, unknown keys survive them, and a malformed file
produces an error naming the problem rather than getting overwritten.

## Bar charts

A `chart` fence in a reply draws as horizontal bars. The model is told to use
one when you ask for metric results or it compares measurements, and
`/autoresearch` asks for one with the results so far after each kept change:

````
```chart
title: Parse time
unit: ms
better: lower
baseline: 142.0 ±3.1
simd scan: 98.2 ±1.5 kept
arena reuse: 141.0 dropped
```
````

Each bar is `label: value`, with an optional `±noise` and a short note.
`title:`, `unit:` and `better:` are optional. With `better:`, the first bar is
the baseline and the others show their change from it: green for better, red
for worse, dim when the change is within the larger of the two noises. Bars
start at zero, a chart holds up to 40, and all share one unit. Narrow
terminals drop the notes, then the changes. A chart that still
doesn't fit, or doesn't parse, stays as source. Headless output keeps the
source too.

## Two tools, and where the turns go

The model sees `execute` and `search`. `execute` runs one Bash script with
the native file tools inlined as `m.read`, `m.write` and `m.edit`, beside
ordinary commands, so a batch of work doesn't cost a round trip per call.
The prompt carries their signatures and nothing heavier, which is usually
enough to write the script straight away. When it isn't, `search` ranks the
same catalog by name and by meaning — "fix a typo" finds `edit` — and
returns the usage, an example and the argument schema that the prompt left
out. At four native tools that isn't a smaller prompt yet. It's a prompt
that grows by a signature instead of a schema when a capability arrives,
and a history that holds the output the script chose to print rather than
every intermediate result.

Familiar commands don't get new names. When a script runs an ordinary
`grep` for literal text in one small file, mcode handles it itself, with
the same output and exit status. Regexes, stdin, recursion, several files
and anything else it can't reproduce exactly go unchanged to the system
`grep`, as does a script that changed `PATH` or already had its own `grep`
function. The model doesn't need to know any of this; it just writes
`grep`.

Scheduling sits in the script, because only the model knows which work is
really independent. Jobs in an `m.parallel` block start together and their
output comes back in the order written, however they finish. Statements
fail fast, with pipefail, and a failed job ends the script after the block
joins, so dependent work can't run on half a result. `head` closing a pipe
isn't a failure, though: it asked for a prefix and got one. When
a command's output has to decide what happens next, `m.guide` stops there
and hands that evidence back for a turn:

    m.parallel <<'JOBS'
    m.edit src/a.zig 'old a' 'new a'
    ---
    m.edit src/b.zig 'old b' 'new b'
    JOBS
    out=$(zig build test 2>&1) || m.guide 'tests failed' <<<"$out"

`m.agent` is the same idea taken one level up: it runs this binary again on
a complete task, rather than maintaining a second agent loop in-process.
The child uses the same provider and model, or those of a
[role](#model-roles), and resolves its own credential,
so the script never carries a key. It starts with the system prompt and
`AGENTS.md` instead of the parent's conversation, can use every script
function itself, and returns only its final answer. Several children in an
`m.parallel` block work at the same time, while simple reads and commands
stay in the parent script. Delegation stops two levels deep, and a child
shares the script's timeout and process group, so cancelling the parent
doesn't leave its work running.

Choose **Isolation** in `/settings` (or open `/settings isolation`) to set the
workspace for new subagents. This does not move the
main session. From the terminal, use `mcode settings set isolation worktree`.
The choices are `auto` (default), `worktree`, `vfs`, `snapshot`, and `shared`.
An explicit `m.agent` workspace flag overrides this choice for one launch.
`shared` writes directly into your files. In `auto`, non-Git directories are
shared; Git projects fall back to a detached worktree when overlay support
is not advertised.

In Git, `auto` prefers a **live copy-on-write workspace** when Bubblewrap
advertises `--overlay`. Each child sees the same absolute project path,
current directory, local edits, untracked files and ignored dependencies.
Linux OverlayFS redirects writes and deletions into a private layer without
copying the checkout. Parallel agents get independent layers. A nested agent
starts from its parent's view. Unchanged files still reflect live parent
edits; this default mode is not a frozen snapshot.

- `m.agent --vfs 'test local edits'` requires this mode. Outside Git it
  overlays the current directory. Requires Bubblewrap with `--overlay`,
  user namespaces and kernel OverlayFS support. A failed mount stops the
  launch; it never retries the task in a shared directory.
- `m.agent --snapshot 'review local edits'` captures a private starting tree
  before launching the agent. `m.vfs create --snapshot` does the same for a
  reusable workspace. This copies **everything**, including ignored files,
  caches and `.git`, with GNU `cp -a --reflink=auto`. A preflight check rejects
  trees over 512 MiB apparent size rather than silently switching to live mode.
  Pause other writers during capture: copying is not atomic. After capture,
  edits in the original tree no longer change the workspace. External symlink
  targets and linked-worktree Git metadata are still outside the copy.
- `m.agent --worktree 'review HEAD'` uses a detached Git worktree without
  local edits. This is the Git default without Bubblewrap overlay support.
  Changed worktrees are retained; review with `git -C PATH status` and
  `git -C PATH diff BASE`, then `git worktree remove PATH` after saving work.
- `m.agent --shared 'edit directly'` writes to the caller's files. This
  remains the default outside Git.

Empty agent layers are removed. After writes, even on failure, the result
includes a workspace ID and its `/tmp/mcode-vfs.*` path. The registry reads
metadata from each layer, so IDs survive session restarts, not `/tmp` cleanup.

    m.vfs list                 # this OS user’s layers across projects
    m.vfs inspect ID           # root, creator agent, parent ID, creation time
    m.vfs diff ID              # added, deleted and modified files
    m.vfs diff ID -p           # patch for review, including ignored files
    m.vfs run ID git status    # run at the original project root
    m.vfs ID cat src/main.zig  # shorthand for run; full layer paths also work
    m.vfs destroy ID           # permanently discard all private changes

The separate `mcode-vfs` binary installed by `zig build` manages these same
layers from a terminal. Replace `m.vfs` with `mcode-vfs` in the commands above;
for example, `mcode-vfs diff ID` works without starting a chat.

Check the mode with `m.vfs list`. `diff` compares the merged tree to the
captured copy in snapshot mode, or to the **current** parent in live mode.
It uses `git diff --no-index` with pathspec support (tested on Git 2.53),
even outside repositories. It scans the tree, including ignored files but
excluding `.git`. Check names before requesting patches: ignored files may
contain secrets. Git does not report empty directories or all file metadata.

To create a reusable layer without launching an agent, run `id=$(m.vfs create)`
from the project. It uses the Git root or, outside Git, the current directory.
`m.vfs run "$id" COMMAND` opens the layer for writing. `flock` prevents a
second run or destruction while busy. Reopen nested layers from their parent
view: the parent ID records provenance, not a saved copy of the lower files.
Save wanted changes explicitly before destruction. Nothing merges automatically;
never copy `upper/` wholesale because it contains OverlayFS deletion markers.

This is project isolation, not a security sandbox.

`m.todo` updates a read-only task panel shown between live tool rows and the
composer during multi-step work (up to 12 short items). Pass one task per
line on stdin to set or replace the list, a 1-based number to mark earlier
items done and make that item current, or `done` when finished. Completed
lists settle to a single summary line at turn end; unfinished lists print in
full and persist until finished or cleared with `/new`. The composer's
bottom edge doubles as the progress line, filling in heavy dashes from
`0/3 · 0%` to a green `3/3 · 100%`, so it costs no row and stays put when
`/todo` hides the panel or an unfinished list outlives its turn. A request
with no list gets no line, because its percentage would be invented. If the
list sits still for two rounds of tool calls, the model gets a one-line
reminder with its next result, and again less often after that. When a
`/goal` finishes, whatever is still open is ticked off. Subagents' `m.todo`
calls are ignored so they cannot overwrite the parent list.

    m.todo <<'LIST'
    Read the auth code
    Add token refresh
    Run the tests
    LIST
    m.todo 2
    zig build test
    m.todo done

Planning isn't a mode you enter, so there's no `/plan`. The model puts
`m.plan` at the top of a script when it judges the work complex, risky or
ambiguous enough to need an approach first, and mcode suggests one in the
cases it can see locally: a prompt that looks multi-part or risky, or says
outright that you want a plan before execution, plus two failing scripts in
a turn that had no plan. The suggestion rides the prompt or a tool result
the model already has to read, and the call stays the model's, since a word
list can't know the change is really one file. Questions, reviews, routine
fixes and asking for a plan alone don't get one.

If the model needs facts, its first script is read-only exploration. The
plan then tops the first script that changes anything, and mcode reads it
out of that script before the script runs: a sound plan appears in the
transcript and its steps become the task list, while one missing an
approach, real steps or a way to check the result runs nothing that
followed it. The work itself carries on in that same script, tracked with
`m.todo N` against the plan's steps. A separate planning turn would add a
round trip without adding any evidence for the model to choose from, since
exploration already happened; the trade is that you don't get an approval
stop, so a plan that turns up a choice only you can make uses `m.ask` after
it instead. When evidence changes the approach, a revised `m.plan` tops a
later script rather than the work drifting away from the old one, and two
failures since the plan earn a reminder to do exactly that.

    m.plan <<'PLAN'
    goal: refresh tokens without logging anyone out
    approach: rotate on the provider path that owns credentials
    1. Rotate in the provider — src/provider/auth.zig checks expiry
    2. Keep old sessions working — read the previous shape
    verify: zig build test and the e2e refresh case
    risks: a racing refresh could spend the token twice
    PLAN
    m.edit src/provider/auth.zig 'old' 'new'
    m.todo 2

A plan holds a goal, an approach, two to twelve steps as a short title and
what changes where, how the result gets checked, and risks when something
could go wrong. The plan outlives its turn, so a goal's next turn or your
"keep going" continues it, and `/new` drops it with the conversation.
Subagents can plan their own task without showing it to you or touching
your task list, headless runs print the plan on stderr so stdout stays the
answer, and `--json` carries a structured `plan` event before the tool call
it gates. None of this is a sandbox: nothing forces the model to plan, and
the gate covers the plan it's offered rather than what Bash can do.

`m.ask` pauses an interactive script for one decision only you can make, and
the same script carries on with your answer, so a question doesn't cost a
model turn. Give it a question and up to six short choices, or no choices for
a typed answer. Arrows or digits pick a choice, typing writes another answer
instead, and Esc fails the command rather than answering it emptily. Time
spent answering doesn't count against the script's timeout, and any chat
draft or queued guidance waits untouched underneath. Headless runs and
subagents have no user, so they don't see `m.ask` and can't call it; it also
stays outside `m.parallel`, where several questions would fight for the
keyboard.

    target=$(m.ask 'Which release should I prepare?' stable preview)
    printf 'Selected: %s\n' "$target"

`m.inbox` lets the mcode agents you're running, in any directory, leave each
other messages. An agent is named after its first prompt, such as
`fix-auth-refresh`, and the model can pick a better name of two or three words
and a line about what it's doing. You can use it from a shell too:

    mcode inbox                                  # who's running, and on what
    mcode inbox send fix-auth-refresh "rebase before you build"

A busy agent reads its messages with its next request after a tool call, so
they cost no extra turn. An idle session starts a turn for them and keeps your
draft. After 10 such turns in a row, new messages wait, and then they ride
your next prompt's first request rather than starting a turn of their own, so
two agents can't keep each other going. The model is told that a message
isn't from you and can't approve anything, but nothing enforces that. The
transcript shows one row a message, `[mailbox] LEXER_SPLIT > Token.kind is
now Token.tag …`, so agents are asked to lead with the point; the model
still gets the whole text.

Each agent listens on a private Unix socket in `$XDG_RUNTIME_DIR/mcode/agents`,
or in mcode's state directory without one; there's no background service. Unread messages are
lost when an agent exits or reloads. Muse Code runs its own tools, so its
agents get the same inbox as a shell command, `"$MCODE_EXE" inbox …`, with
their identity in the environment. They can't be handed anything mid-turn,
which means their mail arrives once the turn ends, in a session or headless.
Agents using `--no-tools`, `--serve` or `--system-file` don't have an inbox.

`m.web_search` searches the web using the first available configured
provider (`PERPLEXITY_API_KEY`, `ANTHROPIC_SEARCH_API_KEY` or stored
`claude`/`anthropic`, stored `chatgpt` Codex, stored `xai` or `XAI_API_KEY`,
`EXA_API_KEY`, `TAVILY_API_KEY`, `BRAVE_API_KEY`, `SEARXNG_ENDPOINT`, or a
credential-free DuckDuckGo HTML fallback). Pass `--provider P` (including
keyless `exa` MCP when explicitly requested), `--limit N` (1–20), and
`--recency day|week|month|year` before the query; `MCODE_WEB_SEARCH_PROVIDER`
sets a default provider. Google-style directives (`site:`, `-site:`, `inurl:`,
`intitle:`, `filetype:`, `after:`, `before:`) are mapped natively where
supported and leniently post-filtered otherwise, relaxing any constraint that
would empty the results.

An `AGENTS.md` in the working directory is read at startup and placed in
the same system context as mcode's own prompt, in every protocol. This
repo's copy states the principle the tools are built around: a model turn
is the expensive unit, so independent work batches, dependent work waits
for its join, and the next turn is saved for evidence that changes a
decision.

Commands run with your full permissions, without confirmation and without
a sandbox.

## Usage

    /usage                 # inside mcode
    mcode usage            # in the shell
    mcode usage --json

mcode records the token counts a provider reports for each completed model
response, including plain answers, tool turns and subagents. The report
groups the last 24 hours, the last seven days and all recorded history, then
breaks all of it down by provider, model and inference mode, with a separate
row when the provider reported serving a different tier. Cache reads and writes sit inside
input, and reasoning sits inside output, so those subsets aren't counted
twice. When a response doesn't report a count, the report marks the affected
figure with `+` instead of treating the request as free; `--json` also gives
the number of requests behind every figure.

This is local history, not a provider's remaining quota or bill. It can't
backfill work from before recording existed, failed or interrupted responses
don't get invented counts, and a provider that reports nothing still shows
up as an unreported request. Records live in private JSONL files under the
state directory described below, in `mcode/usage/` rather than with tool
traces, and carry only the time, provider, model, mode, any different tier served,
and token counts.
Inside a session, `/usage` starts with the context window as one block of
equal squares, coloured by the system prompt, `AGENTS.md`, tool definitions,
user messages, replies, tool calls and tool results, with free space grey
and a legend alongside or below. Providers count only whole requests, so the split is
an estimate by size, scaled from the last reported input count or from four
bytes per token before there is one. The limit comes from the provider's
model list; if it doesn't give one, the grid shows only what's used. The
shell form has no live conversation to show.

The shell form reads no credentials and makes no network request. `/usage`
never calls the model, but fetches that model list once for each connection,
waiting at most 1.5 seconds. `/usage`
graphs`/usage`
graphs fourteen rolling 24-hour periods and scales each model against
the largest, split into uncached input, cache reads and output; the shell form keeps the wider table.
`MCODE_TRACE=0`, or `trace` set to `off` in settings, turns usage
recording off along with tool traces, and headless chat requests then
don't ask the provider to include usage either. An interactive session
still asks while token stats are on. Some strict chat endpoints reject
that optional request field; when one returns 400 or 422, mcode retries
the request once without it and remembers the rejection for that process
and its subagents if the retry works.

## Tool traces

In v1, tool tracing is on by default while the format settles. That matters:
scripts and their output can contain secrets, and mcode keeps them in a local
record for later inspection or export. Set `MCODE_TRACE=0` for one run,
or run `mcode settings set trace off` for every run, to turn traces and
usage recording off:

    MCODE_TRACE=0 mcode -p "fix the failing test"

Each agent process that completes a tool call gets its own private
(`0600`) JSONL file under `$XDG_STATE_HOME/mcode/traces/`, or under
`~/.local/state/mcode/traces/` when `XDG_STATE_HOME` isn't an absolute
path. One versioned object covers each model-visible `execute` or `search`
call, including failed, malformed and interrupted calls. It carries the
call's ID, run and parent IDs, depth, provider and model, start time and
elapsed milliseconds, tool name, arguments, `ok`, and the output returned
to the model — including the existing 50KB output bound and replacement of
invalid UTF-8. The native functions inside a script don't get separate
records; the script and what it returned are the record. mcode doesn't add
prompts, reasoning or credentials, although a script or its output may
contain sensitive text of its own — a spawning script, for instance,
contains its subagent's task.

Request timing lives beside it under `requests/`, one record per HTTP
attempt rather than per logical model request. It records when connection
setup began and the monotonic offsets for response head, first SSE event,
first text, reasoning or tool content, protocol finish, and attempt end.
Refused, interrupted and transport-failed attempts stay in the log, with
status when one arrived, planned retry delay, connection reuse, request
size, token counts on success, and the same depth, run and parent IDs as
tool traces. It doesn't contain prompts, reasoning, response text or
credentials.

Subagents write separate files, so parallel work can't interleave lines.
Their records share the root `run_id` and name the spawning call in
`parent_id`. A future exporter can read the versioned JSONL directly;
nothing is uploaded, and files stay until you delete them. If mcode can't
write a trace, it warns once on stderr and continues the run.

    jq -s 'sort_by(.started_ms)[] | {started_ms, depth, name, ok, elapsed_ms, output}' "${XDG_STATE_HOME:-$HOME/.local/state}/mcode/traces/"*.jsonl
    rm -r "${XDG_STATE_HOME:-$HOME/.local/state}/mcode/traces"

## How it stays small

The request body grows in a single buffer until `/new` rewinds it. The system
prompt, tool schemas and every message are serialized into it once, and
sending a turn appends the closing brackets and hands the buffer to the
TLS writer — nothing is copied or re-serialized per turn, and the
byte-stable prefix is what providers cache. mcode itself stays one blocking
thread — parallel jobs are the script's child processes — tool output
keeps only its last 50KB however long the command
runs, and a scratch arena holding one reply and its tool results is reset
each round trip.

Esc or Ctrl-C during a turn shuts down the live socket and kills the running
command's process group from the signal handler, because the standard
library retries reads that a signal interrupted. The history is then
left in a state the next prompt can follow: partial replies are marked
interrupted, and calls that never ran still get results.

## Measured

On this machine, `--release=small`, after a live Groq turn that used a
tool:

| | mcode | pi | jcode (published) |
|:--|--:|--:|--:|
| Binary | 767,008 B static | 165 MB package | — |
| `--help` startup, median | 0.7 ms | 361 ms | — |
| 1 session, PSS | 1.04 MiB | 113 MiB idle | 56.09 MiB |
| Each additional session | 0.48 MiB | — | 0.67 MiB |

Five concurrent mcode sessions totaled 2.94 MiB PSS. The comparison isn't
like-for-like: jcode's numbers come from its December 2026 five-turn
scripted benchmark, and both jcode and pi do far more than mcode does
yet. mcode needs no shared background server to get there, though — each
session is an independent process, and the executable's pages are shared
by the kernel.

## The TUI library

The terminal code is a standalone Zig library, exported as `tui` from
`build.zig`, and mcode's prompt and live output use it throughout. To use it
from another project, add this repository as a dependency in
`build.zig.zon`, then wire the module up in `build.zig`:

```zig
const mcode = b.dependency("mcode", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("tui", mcode.module("tui"));
```

`Session` owns raw modes and reads keyboard, mouse, paste, focus and resize
events; it restores the terminal on the way out, including alternate screen,
mouse reporting and bracketed paste. `Canvas` composes clipped cells with
styles and wide characters, and presentation resends only rows that changed.
`setPalette` installs a colour scheme the canvas resolves named and indexed
colours through at write time, so rows composed before a scheme changed come
back in the new one; the default colour and exact RGB stay where they were.
Layout splits fixed, percentage and flexible areas, while the widgets cover
wrapped text, panels, scrolling lists, tables, tabs, progress, scrollbars,
status bars and checkboxes. `Markdown` handles complete documents and
streamed lines, with headings, lists, quotes, tables, links, emphasis,
and literal code; a fenced SVG diagram becomes half-block cells when it
closes, while an acyclic Mermaid flowchart gets node cards joined by
rounded connectors, and a `chart` fence becomes bars. A narrow pane drops
the cards, turns the chart, and finally stacks it downwards with wrapped
labels, so width alone never leaves the source behind. Subgraphs, classes and styling flatten away rather
than costing the drawing. A table lines its columns up as its rows
stream in, wraps the widest ones, and becomes one card per row when the
pane can't hold them side by side. Bad, cyclic, or otherwise unsupported
source stays readable as code. `Svg` is
also usable directly for static diagrams with paths, shapes, transforms,
strokes, transparency, and labels, though it doesn't fetch images or
apply style sheets, gradients, clips, masks, or animation. `Editor` is the
multiline inline prompt mcode uses, with history and completion. There's a
worked session example at the top of `src/tui.zig`.

Everything runs on Linux with the Zig standard library alone: no libc, no
threads, no allocation per frame once the largest frame has been drawn.

## Plugins

A plugin is a directory in `~/.config/mcode/plugins` (or `plugins` under
`$MCODE_CONFIG_DIR` or `$XDG_CONFIG_HOME/mcode`) with a `plugin.json`:

    ~/.config/mcode/plugins/deploy/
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

Every field at the top is optional.

- **Tools** become `m.NAME` inside `execute`, for subagents too. The program
  gets the arguments and stdin, runs in the script's current directory, and
  fails the script if it exits nonzero. `usage` lists its arguments, and
  `concepts` and `example` help `search` find it.
- **Commands** become `/NAME` in the interactive prompt and send their
  `prompt` as your message. `$ARGUMENTS` is what you typed after the name;
  without it, that text goes at the end. Commands take a single line.
- **Instructions** join the system prompt.

Tool signatures and instructions are sent with every request, so keep them
short; in return the model needs no extra turn to discover them. `mcode plugins`
lists what loaded. A plugin with a mistake, or with a name that's built in or
already taken, is skipped whole and mcode says why. `/reload` picks up changes.

Plugins run as you, without a sandbox, so install only ones you trust. mcode
never loads them from the project directory, so opening a repository can't
install one. `--no-tools`, `--serve` and `--system-file` leave them out.

## Not here yet

Session resume, compaction (a full context window comes back as a
provider error), Google and Bedrock sign-ins, MCP, permission
prompts, and anything but Linux.

## Language servers

    mcode lsp                       # which servers are installed
    mcode lsp install               # add the missing ones
    mcode lsp install zig go        # or only these

In a session, the lines an `m.edit` or `m.write` adds take their colours from a
language server, which can tell a parameter from a local or a type from a value.
mcode uses `zls`, `rust-analyzer`, `gopls`, `typescript-language-server`,
`basedpyright` and `clangd`, from your `PATH` first and then from its own state
directory. A server starts when a script first touches a file it understands and
stops with the session. Only interactive sessions use them: `-p`, `--json`,
`--serve` and subagents never start one. Starting may hold a card up for 0.4s and an answer for
0.25s; after a miss, cards stop waiting for 3s. Without an answer, and for
removed lines, the built-in highlighter's colours stand. `MCODE_LSP=0` turns the
servers off.

Nothing is installed until you run `mcode lsp install`. It uses the toolchain
each server belongs to: `zig`, `rustup`, `go`, `npm` and `uv`, skipping any you
don't have. `rust-analyzer` goes into your Rust toolchain, the rest into mcode's
state directory. The `zls` build is the one made for your Zig version.

## Browser and terminal

    mcode browser install      # once; asks for your password
    mcode browser uninstall
    mcode terminal [name]      # join a terminal mcode is using

`m.browser` drives your own Chrome, Chromium or Brave. Installing needs no
developer mode or web store: the browser packs mcode's extension with a key
made on your machine, and the password prompt covers one file in the
browser's system extension folder, which registers it for every user here.
Restart the browser afterwards. Run install again after updating mcode; it
asks for the password only when the extension changed.

mcode can drive only tabs it opens, in a window of its own, and tabs you share
by clicking its toolbar button. Click again, or press Cancel in the browser's
debugging bar, to take one back. Both kinds use your logins. The model is told
to ask before it buys, sends, publishes or deletes, but nothing enforces that.
Password values are left out of what it reads, though `eval` can still reach
them. The extension talks to mcode through a private Unix socket, so no port is
open. Visible embedded frames are read and driven like the page around them, even
from other sites; their controls get numbers such as `1.2`. `eval` runs only in
the page itself. Firefox, Flatpak browsers and custom `--user-data-dir` profiles
aren't supported.

`m.term` keeps terminals running between scripts, for servers, REPLs and
full-screen programs. They live on mcode's own tmux server, apart from your
tmux sessions, and stay up until stopped, even after mcode exits. It needs
`tmux`. In `mcode terminal`, you and the model share one screen and keyboard,
so don't type secrets there; Ctrl-B D leaves it running.

The model hears about each only on machines that have it.

## Checks

    zig build test        # unit tests
    python3 tests/e2e.py  # mock provider plus a PTY driving the real TUI
    tests/browser.sh      # real Chrome in a sandbox; needs bubblewrap

The end-to-end script covers parallel scripts and subagents, search and guide stops,
connection reuse, JSONL events, tool traces, usage across all three protocols,
provider errors, and cancelling mid-stream and mid-`sleep 30` in the terminal.

`bench/ab_test.py` is the separate, opt-in A/B test for whether operation
contracts and richer failure evidence reduce model requests without hurting
correctness. See `bench/README.md`; ordinary checks never call a model.
