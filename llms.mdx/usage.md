# Usage and limits (/usage)

<a id="usage" className="command-anchor" />

```bash
/usage               # remaining plan limits
/context             # what fills the context window
cin usage            # remaining plan limits in the shell
cin usage --tokens   # recorded token history
cin usage --json     # recorded token history as JSON
```

| Command | Network / credentials | Local data |
| --- | --- | --- |
| `cin usage --tokens` / `--json` | None (unless `--plans` is passed) | Reads private JSONL logs in `sairen/usage/` |
| `/usage` / `cin usage` | Queries signed-in providers (11s timeout) | Shares 5-minute cache in `sairen/picks/` |
| `/context` | Never calls the model; may fetch model list (1.5s timeout) | Estimates breakdown from current session |

## Token history [#token-history]

Sairen records the token counts each provider reports for every completed model response, including plain answers, tool turns, and subagents. Reports group the last 24 hours, the last seven days, and all recorded history, broken down by provider, model, inference mode, and thinking level (with a separate row whenever the provider reported serving a different tier).

- Cache reads and writes sit inside input, and reasoning sits inside output, so subsets are not double-counted.
- When a response omits a count, the affected figure is marked with `+` instead of treating the request as free. `--json` also includes the request count behind every figure.
- If a [hedged request](./settings.mdx#hedging-a-slow-first-token) loses the race after reporting counts, those counts are still recorded.

<Callout type="info">
Recorded counts are local history, not a provider's remaining quota or bill. History cannot backfill work from before recording existed, failed or interrupted responses do not get invented counts, and providers that report nothing still appear as unreported requests.
</Callout>

Records live in private JSONL files under the state directory in `sairen/usage/` (separate from tool traces). Each entry stores the timestamp, provider, model, mode, explicit thinking level, any different tier served, and token counts.

## Plan limits [#plan-limits]

`/usage` and `cin usage` report what providers say remains on your plans: Claude, ChatGPT, Copilot, and Antigravity sign-ins, OpenCode Go's 5-hour, weekly, and monthly meters, and an OpenRouter key's limit and spending. Add `--plans` to `cin usage --tokens` or `cin usage --json` to include limits alongside history.

- Sairen queries providers side by side, waits at most 11 seconds, and caches results for five minutes in `sairen/picks/` under the state directory—shared by every session and by roles set to `auto`.
- When a provider fails, its last answer stays visible with its age and it is not queried again for a minute.
- Muse Code and other API keys are not queried.

## Context window [#context-window]

`/context` draws the context window as a grid of equal squares coloured by system prompt, `AGENTS.md`, tool definitions, user messages, replies, tool calls, and tool results, with free space in grey and a legend alongside or below.

- Because providers report totals only for whole requests, the split is estimated by size, scaled from the last reported input count (or four bytes per token before the first report).
- The limit comes from the provider's model list; if unavailable, the grid shows only what is used.
- Antigravity and Mistral Vibe clients report totals rather than a breakdown. There is no live conversation to show in the shell.

## Privacy and strict endpoints [#privacy-and-strict-endpoints]

`SAIREN_TRACE=0`, or setting `trace` to `off` in settings, disables usage recording along with tool traces.

Chat Completions can still request usage when a [spending limit](./settings.mdx#spending-limits) requires it, when showing token stats, for interactive replies with `auto` thinking, or in `--no-tools --json` mode. Some strict chat endpoints reject that optional request field; if one returns 400 or 422, Sairen retries once without it and, if the retry succeeds, remembers the rejection for that process and its subagents.