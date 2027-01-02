# Settings (/settings)

<a id="settings" className="command-anchor" />

Configure Sairen interactively with `/model` and `/settings`, or from the shell with `cin settings`. Most settings persist in `settings.json`, and selected options can be overridden for a single run with flags or environment variables.

## Where settings live [#where-settings-live]

| Task | Interactive | Shell / key | Single-run override |
| --- | --- | --- | --- |
| Default model & provider | `/model` | `provider`, `model`, `base-url`, `protocol` | `SAIREN_PROVIDER`, `SAIREN_MODEL`, `SAIREN_BASE_URL` |
| Speed mode & thinking | `/settings`, `/mode`, Shift-Tab | `mode`, `thinking` | `SAIREN_MODE`, `SAIREN_THINKING` |
| Decision model | `/model decision`, `/settings decider` | `decider` | `SAIREN_DECIDER` |
| Subagent roles | `/model roles`, `/settings roles` | `cin settings role ...` | `m.agent --role`, `--provider`, `--model`, `--thinking` |
| Compaction | `./settings compaction` | `compaction` | — |
| Skills visibility | `/settings skills` | `skills` | `SAIREN_SKILLS` |
| Theme | `/theme`, `/settings theme` | `theme`, `cin theme [check]` | — |
| Token stats & context meter | `/settings` → **Token stats** | `stats`, `stats-*` | — |
| Desktop notifications | `/settings` → **Notifications** | `notify` | — |
| Sandbox & isolation | `/settings` | `sandbox`, `sandbox-network`, `isolation` | `--sandbox`, `--sandbox-network`, `--no-sandbox` |
| Spending limits | — | `limit-tokens`, `limit-cost` | `--limit-tokens`, `--limit-cost` |
| First-token hedging | — | `hedge`, `hedge-role`, `hedge-after` | — |
| Tool classification | `/settings` → **Tool classifier** | `classify`, `classify-provider`, `classify-model` | `SAIREN_CLASSIFY`, `SAIREN_CLASSIFY_PROVIDER`, `SAIREN_CLASSIFY_MODEL` |
| Tracing & misc | `/settings` | `trace`, `secrets`, `pet`, `christmas`, `agy-approval` | `SAIREN_TRACE` |

## Choose a model [#choose-a-model]

`/model` opens the picker for `default`, the model Sairen starts on. Press **Tab** to cycle through three categories without losing the LLM catalog or your filter:

- **LLM:** Groups all models by signed-in provider and custom endpoint. Pick a model to switch providers without signing in again. With multiple providers, use **←/→** to switch between **All** and individual providers. Type words in any order to filter.
- **Decision** (`/model decision`): Choose `auto`, a listed OpenCode Go model, `laya`, `typesafe`, `openrouter/typesafe/jev-1.16`, `Custom…` (System One URL or model ID), or `off`, then press **Enter**. `auto` uses OpenCode Go's `jev-1.16` when signed in. Without a [decision model](./settings.mdx#decision-models), role judging falls back to a word list and `m.decide` has no model to call.
- **Roles** (`/model roles`): Inspect `default`, `decision`, and your [subagent roles](./settings.mdx#model-roles).

The subtitle displays the exact saved `provider/model` and, when a flag or environment variable overrides it, this session's exact model too. You don't need to type a model ID manually.

**Catalog refresh:** Filter and pick as soon as the list opens, even while providers are still responding. Sessions reuse the last catalog without a request if it is under ten minutes old and you haven't signed in since. Older catalogs display immediately and refresh in the background. If a provider doesn't answer, its previous models stay listed.

## Search settings and sign in [#search-settings-and-sign-in]

`/settings` (also `./settings`) labels speed mode with the default model's provider, such as **ChatGPT speed mode** or **Anthropic speed mode**. **Thinking** is a separate setting. Search for `speed` or `thinking` and press **Enter** to cycle through supported values. Each change saves for the next start (`none` leaves speed to the provider; `auto` leaves thinking to the model). For this session only, use `/mode` or **Shift-Tab** in the composer.

The panel also covers provider login, theme, isolation, token stats, notifications, Christmas mode, compaction, skills, hidden secrets, the sandbox and its network, [Antigravity approvals](./providers.mdx#antigravity), and the tool classifier.

- **Search:** Type a name, keyword, or current value (such as `api key`, `token`, `classify`, or a theme name). The panel keeps a steady height as you filter.
- **Navigate:** Use arrow keys or **Tab**, then **Enter** to open a match. **Esc** clears the query; a second **Esc** closes the panel.
- **Sign in:** Press **Enter** on a provider to prompt for account sign-in, a hidden API key, or a local server, then fetch its catalog to choose a default. Press **L** to sign in again. **Esc** steps back without changing the model.

Sign-in and catalog requests do not block a running turn—its output keeps streaming above the panel.

## Compaction [#compaction]

Open **Compaction** with `./settings compaction` or by searching for `context` in `/settings`. Use **↑/↓** and press **Enter** to save, or run `cin settings set compaction auto` from the shell.

| Method | Behavior at 80% of a known context window |
| --- | --- |
| `auto` (default) | Choose a method automatically. |
| `shake` | Trim only old tool output. |
| `compact` | Summarize and keep recent turns. |
| `handoff` | Use a brief without recent turns. |
| `off` | Disable background cleanup. |

With `shake` or `off`, the window can fill up; manual commands still work. Changes apply at the next context check and persist across sessions.

This setting also covers `-p`, `--json`, and subagents. They look up the model's window in the background once a conversation passes about 16k tokens, so short runs send no extra request.

If a provider rejects a request as too long, Sairen trims all tool output, summarizes if that isn't enough (`shake` never summarizes), and retries once. The task stays verbatim up to 8 KiB, or a quarter of the conversation up to 64 KiB; a longer task keeps its start and end. Notices go to stderr, or to a `notice` event with `--json`. Headless runs save no full conversation for `/resume`.

## Skills [#skills]

**Skills** (`/settings skills`) chooses which [skills](./skills.mdx#skills) the model hears about: `project` (default), `all` to include your personal ones, or `off`. Changes apply starting with the next conversation.

## Themes [#themes]

Run `/theme` (or `/settings theme`) to open the theme picker, `/theme dracula` to switch directly, or `/theme cozy rainy Tokyo midnight` to ask the model to craft a custom palette and apply it as soon as the turn finishes. The picker offers:

- **Dark:** Catppuccin Mocha, Dracula, Tokyo Night, Nord, Rosé Pine, Gruvbox Dark, One Dark, Solarized Dark
- **Light:** Catppuccin Latte, Solarized Light
- **Custom:** Your own palette from `theme.json`, plus **Create your own…** to build one step by step (**Name** → **Base** → **Accent**) with a live preview
- **Default:** Terminal (leaves colours to your terminal)

Use arrow keys to preview a theme live on the session itself—including the transcript above the panel, the panel itself, and a sample transcript beside it. Nothing is saved while browsing: **Enter** saves the choice, **Esc** immediately restores the saved colours, and closing the panel returns the freed rows to the transcript. Older scrollback keeps the colours it was printed with.

A theme is a full palette: the composer, syntax highlighting, links, diffs, usage charts, and the rail beside your prompts all shift together. Replies and diffs get matching shading while the rest of the transcript keeps your terminal's own background (which is why the two light schemes expect a light terminal, and why provider logos and diagrams keep their own colours).

### Custom theme file [#custom-theme-file]

Custom themes live in `theme.json` in the same configuration directory as `settings.json` (respecting `SAIREN_CONFIG_DIR` and `XDG_CONFIG_HOME`). Only `base` and `accent` are required; missing colours are derived to meet **WCAG AA** contrast (`>= 4.5:1` for `muted` and every foreground hue, targeting `>= 7:1` AAA for `text`) against both `base` and your terminal's detected background (OSC 11, or `COLORFGBG` polarity when unavailable):

```json
{
  "name": "Midnight Plum",
  "base": "#1a1026",
  "accent": "#d9a7ff"
}
```

You can also set `"about"` and override any of `surface`, `text`, `muted`, `red`, `orange`, `yellow`, `green`, `teal`, `cyan`, `blue`, `lavender`, `purple`, or `pink` with `#rrggbb` (or `#rgb`) hex values. Edits to `theme.json` are detected and applied automatically while `"theme"` is set to `custom`, and derived hues re-tune automatically when your terminal reports its background.

From the shell, run `cin settings set theme dracula` (or `custom`, or `terminal` to hand colours back). Use `cin theme [--bg #RRGGBB]` to print the resolved palette with WCAG contrast ratios, and `cin theme check [--bg #RRGGBB]` to validate `theme.json`, WCAG AA contrast, and dark/light polarity against `--bg` (exit status 2 on failure). Headless text and JSON output never change.

## Token stats and context [#token-stats-and-context]

File headers such as `Edit src/ui/output.zig  +1 -1` show the model request's usage on the right when space permits: `↑` input tokens, `↓` output tokens, and `tok/s`. File headers from the same request share its usage—they are not separate charges. The footer below the composer shows the total across completed requests for the current turn.

- **Generation rate:** Output tokens divided by generation time from first token to last, excluding first-token wait and tool execution time. While streaming, the rate is estimated from text until the provider reports its count.
- **Context meter:** The composer's bottom edge fills with heavy dashes in the frame's colour (thin dashes show remaining space, with no label). Size comes from the last reported input count, scaled by conversation growth since—the same total `/context` splits by source.
- **Limit lookup:** Looked up in the background after the first reply, once per connection, so a session without prompts never requests it and the fill may appear a prompt after a very short first turn. If the provider lists no limit, the edge stays bare. Task progress shares the edge in cyan, keeping a tick in the frame's colour at the end of the context fill so a two-thirds-done task list doesn't hide a one-third-full context.
- **Subagents:** Each running row shows its context fill as of its latest reply (such as `ctx 17%`, or `ctx 34k` if no limit is listed). Chat endpoints report this only while tracing is on, and terminals narrower than 54 columns omit it.

Open **Token stats** in `/settings` to toggle input, output, rate, file headers, composer total, or the context meter independently. The master switch hides all of them without losing your individual choices. They are on by default and appear only in interactive chat. From the shell, use `cin settings set stats off` for the master switch or `cin settings set stats-rate off` to hide just the rate.

## Desktop notifications [#desktop-notifications]

If you switch to another window, Sairen sends a desktop notification when at least ten seconds of work finishes, or as soon as a script asks you a question: `sairen: finished in 2m 10s`, with the project directory's name. A `/goal`, an `/autoresearch`, or a run of queued prompts sends one notification at its end; work you stop yourself sends none.

Notifications travel through the terminal, so they work over SSH, provided your terminal reports focus (otherwise Sairen stays quiet):

- **kitty, Ghostty, WezTerm, iTerm2, Warp, foot, and urxvt:** desktop notification.
- **Other terminals:** notification plus a terminal bell.
- **tmux:** requires `set -g focus-events on`; `set -g allow-passthrough on` passes the notification through (otherwise you get tmux's bell).

Press **Enter** on the **Notifications** row or run `cin settings set notify off` to disable them. Notifications are on by default and apply only to interactive sessions.

## Shell settings [#shell-settings]

Run `cin settings` to print effective defaults and where each value came from. For example, to switch to Groq, set a model, and verify it:

```bash
cin settings set provider groq
cin settings set model openai/gpt-oss-120b
cin settings get model
```

You can also remove a saved model (`cin settings unset model`) or disable tracing (`cin settings set trace off`).

### Settings key reference [#settings-key-reference]

| Keys | Allowed values / notes |
| --- | --- |
| `provider`, `model`, `base-url`, `protocol` | `protocol`: `chat`, `anthropic`, or `responses` (for a custom endpoint) |
| `mode`, `thinking` | Speed mode and thinking level |
| `decider` | See [decision models](./settings.mdx#decision-models) |
| `trace`, `notify`, `secrets`, `sandbox`, `sandbox-network`, `pet` | `on` or `off` |
| `theme` | Theme name, `custom`, or `terminal` |
| `christmas` | `auto`, `on`, or `off` |
| `stats`, `stats-input`, `stats-output`, `stats-rate`, `stats-headers`, `stats-footer`, `stats-context` | `on` or `off` |
| `isolation` | `auto`, `worktree`, `vfs`, `snapshot`, or `shared` |
| `agy-approval` | `ask`, `auto`, or `full` |
| `skills` | `project`, `all`, or `off` |
| `compaction` | `auto`, `shake`, `compact`, `handoff`, or `off` |
| `limit-tokens`, `limit-cost` | See [spending limits](./settings.mdx#spending-limits) |
| `hedge`, `hedge-role`, `hedge-after` | See [hedging a slow first token](./settings.mdx#hedging-a-slow-first-token) |
| `classify`, `classify-provider`, `classify-model` | See [tool classification](./settings.mdx#tool-classification) |

A catalog provider and a custom endpoint are one choice, and the model belongs to that choice: switching provider or endpoint clears any model saved for the old one instead of sending a Claude model to Groq. Signing in moves the saved selection the same way, and signing out clears a selection that named that provider. A saved endpoint still never receives a catalog credential—when it needs a key, it comes from `SAIREN_API_KEY`.

## Single-run overrides [#single-run-overrides]

Flags and these environment variables override saved settings for one run:

- `SAIREN_PROVIDER`, `SAIREN_MODEL`, `SAIREN_BASE_URL`
- `SAIREN_MODE`, `SAIREN_THINKING`, `SAIREN_DECIDER`
- `SAIREN_SKILLS`, `SAIREN_TRACE`
- `SAIREN_CLASSIFY`, `SAIREN_CLASSIFY_PROVIDER`, `SAIREN_CLASSIFY_MODEL`

Choosing a provider or endpoint for one run inherits nothing saved, including the model—which is also why subagents keep their parent's exact provider and model unless a role says otherwise. `cin models` without a provider and the active marker in `cin providers` follow the same selection as a normal run.

## Spending limits [#spending-limits]

`-p`, `--json`, and [`/goal`](./slash-commands.mdx#slash-commands) can run unattended for a long time. Bound them with a token or dollar limit:

| Scope | Example |
| --- | --- |
| One run, in tokens | `cin --limit-tokens 500k -p "fix the failing tests"` |
| One run, in dollars (OpenRouter or OpenCode Go) | `cin --limit-cost 2.50 --json "update the docs"` |
| Every such run | `cin settings set limit-tokens 2m` |
| Ignore a saved token limit once | `cin --limit-tokens none -p "..."` |

There is no limit by default. One total covers the entire run: every reply, compaction summary, and subagent across any workspace, attempt, fork, background job, or `m.term` terminal. It works with tracing off. A subagent cannot raise the limit, though a `cin` started by a script can set a smaller one with the same flags. As with everything a script does, this is bookkeeping rather than a sandbox.

Sairen checks the total before each request. **A request already in flight can go past the limit**, and so can one from each subagent running at the time, because its size is known only when it ends. Nothing is killed: a script runs to completion, and any `m.agent` or `m.web_search` it starts afterward fails.

- **Exit status 3:** the limit blocked the next headless request. A message shows what the run used.
- **Exit status 0:** the final answer itself went over the limit, and you still receive the answer.

Changed files stay on disk, but a headless conversation isn't saved—run again with a higher limit to continue.

A `/goal` pauses instead, and `/goal resume` grants the same allowance again once it's used up. `/goal` shows what it has spent. In an interactive session, the limit applies only to turns taken while a goal or `/autoresearch` is active, not ordinary turns. `cin acp` accepts the same flags. After `/reload`, a goal's counter starts over.

## How spending is counted [#how-spending-is-counted]

Tokens are input plus output as the provider reports them, cache reads included. When a provider reports nothing or zero, or when a request fails or is interrupted after being sent, four bytes count as a token, an image counts as at most 1,600, and the message says "about". Refused requests (such as rate limits) do not count.

Some usage still goes uncounted: a request whose process is killed outright (as `--attempt-timeout` does), a web search that reports no usage, and a `cin` typed into a program (such as a nested shell or SSH) that was already running in a terminal older than the limit. Once a run ends, a `cin` in a terminal it left open refuses to start until you unset `SAIREN_SPENDING` there.

The running total is a small file in `/tmp`. The last process using it removes it, and if all of them were killed, the next start with a limit cleans it up.

A cost limit needs a known price, and Sairen never guesses one. Only OpenRouter and OpenCode Go list prices and report what each reply cost (Go uses its list cost, since a reply inside the allowance charges nothing). Anywhere else, `--limit-cost` is refused before the first request—use `--limit-tokens` there. Under a cost limit, a subagent on a model without a known price is also refused.

- Model-backed web searches count toward tokens, not dollars.
- `m.decide` counts toward neither.
- Muse Code and Antigravity send their own requests and cannot be used under a limit.
- Mistral Vibe also sends its own requests, but a token limit does not block it or count those tokens.

## Model roles [#model-roles]

`default` is what Sairen starts on. Every other role names a model for one kind of delegated work so a subagent can run on something cheaper or stronger than its parent. Four built-in roles come with instructions and automatically picked models:

- `task` for small edits
- `designer` for user interfaces
- `review` for finding bugs
- `scout` for finding things in the code

List roles with `cin settings role` (`default` appears first). Add a custom role or override a built-in one:

```bash
# Add a custom role
cin settings role set fast MODEL --description "simple lookups"

# Replace the built-in review role
cin settings role set review MODEL --provider claude --description "reviewing diffs" \
  --prompt "Report only real bugs, with file and line."
```

`cin settings role unset fast` turns off `fast`. For built-in roles, `role unset` turns the role off and `role reset` restores its original definition.

`default` is not stored alongside other roles, and `role set default` says so. The `provider` or `base-url`, `model`, `mode`, and `thinking` keys above *are* `default`, because startup has to move them as one choice (a second copy could send a model to an endpoint it doesn't belong to). Naming it via `m.agent --role default` works and changes nothing, since a subagent without a role already keeps its parent's exact selection.

In a session, press **Tab** in `/model`, or open `/model roles` (or the legacy `/settings roles` address). `default` comes first and edits only its model, thinking, and mode—delegation text and removal don't apply to it.

To add another role, give it a name and description, then change its model, instructions, thinking, or mode, or remove it. Every role shares the same model picker across all signed-in providers: **←/→** switches provider, typing filters by words in any order, and role names already using a model appear beside it.

`default` has no `auto` option, because `auto` picks delegated work and falls back to the parent when nothing suits—it cannot be the model Sairen starts on. Selecting `auto` for another role on a provider's tab restricts the pick to that provider.

Changes to `default` apply on the next start; other role changes apply to the next subagent. The model hears about new roles in the next conversation, or immediately if this one hasn't started yet.

## Automatic role selection [#automatic-role-selection]

Omit the model and Sairen picks one from what the role says it does:

```bash
cin settings role set task --prompt "Small, well-specified edits. Be quick."
```

Sairen first judges whether the work is light or requires careful reasoning. The configured decision model makes that call from the role's description (or its prompt)—OpenCode Go's `jev-1.16` when signed in—and a word list takes over when there is no decision model or it is unsure.

Then Sairen ranks every model listed by your signed-in providers by name: size words such as `Haiku`, `Flash`, or `Opus`, parameter counts, and version numbers. Light work picks a small model and the rest pick a large one, preferring your current provider when it has one that fits. Ranking names is local; judging the role can use decision-model tokens. Names Sairen doesn't recognize count as medium-sized.

A ranking is cached for a day when judged by a decision model and an hour when judged by the word list, or until the role or your providers change. An incomplete catalog reduces that to five minutes.

With multiple candidates, Sairen chooses the first whose plan is under 80% used, or the least used if all are at or above 80%. It checks fresh plan data for Claude, ChatGPT, Antigravity, and OpenCode Go; providers without fresh data count as having room. `cin watch` shows how the pick was made. If no listed model suits, the subagent runs on its parent's model and its row says so. Pass `--provider` to restrict the choice to one provider.

## Role instructions and overrides [#role-instructions-and-overrides]

`--prompt` appends your own instructions to the system prompt of subagents in that role, with a 16 KiB limit when loaded from a file (such as `--prompt "$(cat review.md)"`). Setting a role again replaces all of it, prompt included.

A subagent appears as `Subagent (Review)`, with the role in its own colour, the provider's logo where the terminal can draw one, and the model, followed by the start of its task on the line below.

The system prompt lists your roles with their descriptions, and the model picks one with `m.agent --role review`. An unknown role fails before any request.

- Without `--role`, a subagent keeps its parent's provider, model, mode, and thinking.
- A role with a fixed model and no `--provider` uses its parent's endpoint (the model must exist there). A role with `--provider` uses that provider's sign-in.
- A role uses its own `--mode` and `--thinking` or neither—never its parent's.
- Subagents started by a role's subagent stay on that role's model unless they name another.

To try a model once without saving a role, the model runs `m.agent --provider chatgpt --model NAME`, and several in one `m.parallel` compare providers on the same task. `--model` alone stays on the current provider (or the role's when combined with `--role`, keeping the role's instructions).

`m.agent --thinking LEVEL` overrides the thinking level for one subagent—also how an `auto` role gets a level, since saving one requires a fixed model.

New roles reach the system prompt the next time Sairen starts. When every other role is turned off, the prompt doesn't mention roles.

## Hedging a slow first token [#hedging-a-slow-first-token]

Hedging is **off by default**, because it spends money to save time. When a request hasn't produced its first token within a threshold, Sairen sends the same request to a fallback model too, keeps whichever answers first, and cancels the other. Both requests genuinely run at once, so a primary that wakes up a moment later still keeps the turn.

To use a fixed Groq model as the fallback:

```bash
cin settings role set fast MODEL --provider groq
cin settings set hedge-role fast
cin settings set hedge on
```

Optional: `cin settings set hedge-after 8s` restores the default threshold.

The fallback is a [model role](./settings.mdx#model-roles), so it carries its own provider, mode, and thinking (a role without `--provider` runs on the endpoint already in use). It needs a fixed model rather than `auto`, and both settings must be present: the switch alone does nothing, and neither does a role nobody enabled. These are shell settings, like spending limits, read when Sairen starts.

Text, reasoning, and tool calls all count as a first token; bookkeeping such as Anthropic's `message_start` does not, since a queued request sends that immediately and then stalls. The race ends at the first token—after that, the model is working and a second stream cannot be merged. A request that answers promptly pays nothing extra, because the fallback isn't resolved until the threshold passes, and the primary keeps its pooled connection either way.

Eight seconds is well past a normal first token (including thinking blocks) and far short of a queued request. `hedge-after` accepts values such as `500ms`, `8s`, `1.5s`, or `1m`. There is no learned threshold, because a number that shifts underneath you explains nothing when a second request appears on your bill.

<Callout type="warn">
**You pay for both requests.** After each hedged request, a notice names the model that answered and what the cancelled request used—as a `notice` event with `--json`, on stderr with `-p`, and in the transcript otherwise.
</Callout>

[Spending limits](./settings.mdx#spending-limits) bound hedging: the total is rechecked at the threshold (in case other agents spent it meanwhile), an unpriced fallback is skipped under a cost limit, and both requests count (estimated where a provider reported nothing). Cancelling closes the loser's connection, though a provider may still charge for input it already accepted.

The winner streams live in the terminal, over `cin acp`, in `-p` and `--json`, and in subagents. Nothing from the loser reaches the transcript, history, or a tool call, and the next request returns to your primary model. Reasoning stays signed to the model that produced it in both directions, so the fallback receives the conversation without it and history keeps only the winner's text and calls. A secrets-scrubbed request is scrubbed for the fallback too.

## When hedging doesn't apply [#when-hedging-doesnt-apply]

- **Another protocol:** The conversation is formatted for `chat`, `anthropic`, or `responses`; moving between them is what `/model` does between turns, as text. With Anthropic, both requests must also use the same sign-in method (OAuth or API key). Sairen warns once about an incompatible fallback and skips racing the same model at the same endpoint.
- **Native clients:** Muse Code, Antigravity, and Mistral Vibe on either side, because they run their own clients.
- **Connection setup:** The socket wait catches every later stall (including waiting for headers), but a connect or TLS handshake that never finishes still waits for the operating system.
- **A refusal on its own:** [Rate limits](./providers.mdx#rate-limits) still back off and resend, though a fallback already running when the primary fails before a first token gets to finish the job.
- **An expired fallback sign-in (for that request):** Renewing a token can wait on a lock and then a token server, so Sairen never does it inside a stalled request. It renews the fallback in a child process instead and races it once renewal finishes.

## Watching it happen [#watching-it-happen]

Run `cin watch` to open the live dashboard in your browser, or `cin watch --no-open` to print its address instead.

It shows each subagent as it runs—how its role was judged, the ranked models and winning pick, then its commands and result—plus every `m.decide` answer with its probabilities. Leave it running while using Sairen in another terminal; it observes every session sharing its state directory from the moment it starts. It listens on localhost only at an address with a random token, and keeps everything in memory.

## Tool classification [#tool-classification]

In interactive chat, hovering or clicking any `Execute` row opens its full script, summary, and output tail with no extra setup or model calls. A separate headless `sairen --serve` process also labels each `Execute` call when it starts and summarizes its outcome when it finishes. That is on by default using the session's active model (following `/model` switches and custom endpoints). `/settings` lists it as **Tool classifier** (searchable as `classify`), and that row's toggle turns it off or on for the running session immediately.

To label with a cheaper model, set its provider and model:

```bash
cin settings set classify-provider groq
cin settings set classify-model MODEL
```

To disable classification by default, run `cin settings set classify off`.

Muse Code, Antigravity, and Mistral Vibe cannot run the classifier. On those sessions, unless you've set `classify-provider`, Sairen tries a signed-in chat provider instead—starting with OpenCode Go, then Groq. This can send script excerpts and output tails to a different provider; set `classify-provider` to pick one explicitly, or turn classification off. If no compatible provider is available or the classifier fails repeatedly, it stops with a notice.

`SAIREN_CLASSIFY`, `SAIREN_CLASSIFY_PROVIDER`, and `SAIREN_CLASSIFY_MODEL` override the saved values for a single run. Setting either provider or model in the environment also enables classification unless `SAIREN_CLASSIFY` explicitly turns it off.

## Decision models [#decision-models]

Decision ("System One") models such as Jev and Laya answer a typed question with a pick and its probability instead of prose. Choose one in `/model` under **Decision** (`/model decision`, or `/settings decider`).

By default (`auto`), Sairen uses OpenCode Go's `jev-1.16` when you're signed in to OpenCode Go—to judge model roles and to give scripts `m.decide`, so the model can sort or branch without spending a turn. Without one, roles fall back to the word list and `m.decide` is not offered. A local `laya-serve` is no longer probed automatically.

From the shell, run `cin settings set decider VALUE` with one of these values:

| Value | Decision model or service |
| --- | --- |
| `auto` | OpenCode Go when signed in (default) |
| `opencode` | OpenCode Go's `jev-1.16` explicitly |
| `opencode/jev-1.14` | Another OpenCode Go decision model |
| `laya` | Local Laya |
| `typesafe` | Typesafe with `TYPESAFE_API_KEY` |
| `openrouter/typesafe/jev-1.16` | Your OpenRouter sign-in |
| `http://host:9000/v1#MODEL` | Any `/v1/systemone` server |
| `off` | No decision model |

In a model script, use `m.decide` to choose between options:

```bash
kind=$(m.decide --min 0.8 'What failed?' build='compile error' test='failing test' <<<"$out")
```

Without options it answers yes or no; `--score` rates against ordered levels. It fails when the answer isn't one of the options or is less sure than `--min`.

- `SAIREN_DECIDER` overrides the saved value for one run.
- `LAYA_API_BASE` and `LAYA_API_KEY` point at and unlock an explicitly named Laya server.
- `SAIREN_DECIDER_API_KEY` is the key for a custom URL.

**What the service receives:** the text you ask about. Goal evidence reviews send criteria and shell-expanded check arguments, and the browser shortlist sends redacted candidate text. Jev reads up to its 64k context; a smaller model such as Laya reads about 512 tokens (and Sairen says when it truncates the rest). For roles it judges only the kind of work—it judges text well, not model names.

## Settings file [#settings-file]

Settings live in `settings.json` beside the credential file, with mode `0600`. API keys never go into that file or into `argv`—the panel sends hidden keys straight to the existing login command over stdin. Writes are locked and atomic, unknown keys survive updates, and a malformed file produces an error naming the problem rather than being overwritten.