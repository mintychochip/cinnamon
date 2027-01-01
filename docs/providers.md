# Providers and models

[← Back to the README](../README.md)

## Providers

    cmn login                # pick from the list
    cmn login claude         # browser sign-in, --manual to paste a code
    cmn login copilot        # GitHub device code
    cmn providers            # what's signed in, what's selected
    cmn models groq          # ask the endpoint what it offers
    cmn --provider chatgpt -m gpt-6.2-sol

`cmn providers` lists all 41 providers, their sign-in methods and key
environment variables. `cmn login` accepts a provider number or ID and
makes that provider the default, settings included.

- **Account sign-in:** `claude`, `chatgpt`, `copilot`, `openrouter`.
  OpenRouter also accepts a key: `cmn login openrouter --api-key-env OPENROUTER_API_KEY`.
- **Installed clients:** `muse-code`, `antigravity`, `mistral-vibe`.
  These run their own tools and manage their own sign-ins.
- **API key:** `opencode-go`, `anthropic`, `openai`, `google`, `xai`,
  `deepseek`, `mistral`, `groq`, `cerebras`, `together`, `fireworks`,
  `nvidia`, `huggingface`,
  `moonshot`, `zai`, `baseten`, `deepinfra`, `inception`, `minimax`,
  `nebius`, `novita`, `ollama-cloud`, `ovhcloud`, `sambanova`, `scaleway`,
  `siliconflow`, `venice`, `vercel`, `muse`, `stepfun`, `stepfun-plan`.
  Choosing one interactively prints its official API-key page and opens it
  in your browser (`--manual` prints it without opening). In `/login` or
  `/settings`, `Ctrl-O` reopens the page and `Ctrl-A` asks cinnamon to
  create and capture a key through the browser extension over its private
  socket (`m.browser capture-key`) without showing the key to the model,
  when another provider is signed in and the extension is connected.
  Enter a key at the hidden prompt or
  set the variable shown by `cmn providers` and run `cmn --provider ID`.
  A saved credential takes precedence over the environment variable.
- **Local:** `ollama`, `lmstudio`, `llamacpp`. These have no default model.
  Start the server, run `cmn models ollama` to find a model ID, then
  `cmn login ollama --model NAME` (replace `ollama` with your provider).
  If the server requires a bearer token, log in first with
  `cmn login <provider> --api-key-env VAR` or `--api-key -` (stdin),
  then list models and pass `--model NAME` when starting cinnamon.

`muse-code` uses a Muse Code subscription through the installed `muse`
command, because Meta only honors the plan inside its own client. That
client does the work with its own tools, prompt, permissions and session, so
cinnamon's tools, `m.agent` and `--no-tools` don't apply, and a message sent
mid-turn waits for the turn to end. `cmn login muse-code` uses the sign-in
`muse` already has, or starts one.

`antigravity` works the same way for a Google Antigravity plan, through the
installed and unmodified `agy` command. A session keeps one `agy acp` process
open and talks to it over the Agent Client Protocol; `-p`, `--json` and
subagents use agy's headless mode instead.

What agy does without asking is the `agy-approval` setting, or the Antigravity
row in `/settings`:

- `full` (default) runs every command and edit, through agy's own
  `--dangerously-skip-permissions`. agy may skip its `PreToolUse` hooks here.
- `auto` is agy's Auto mode, which runs edits and commands it judges safe
  and asks about the rest.
- `ask` leaves it to the permission rules in agy's own settings.

In a session, cinnamon shows each request with Deny selected, so Enter alone
never approves. A change applies from agy's next turn and keeps the
conversation.

When agy has a question for you, it comes up in the composer like one of
cinnamon's own: pick a choice, toggle multiple choices with Space when
allowed, or type another answer, and Esc skips it. Unsupported form
schemas stay in agy's reply, for you to answer in your next message.

Don't count on `ask` or `auto` outside a session. With `-p`, `--json` and
subagents there is nobody to ask, and agy 1.6.7 ran ordinary shell commands
under both.

    cmn settings set agy-approval auto

`cmn login antigravity` uses the sign-in `agy` already has, or starts one, and `cmn models antigravity` lists each model once, since
`--thinking` picks the level. `/model` offers the same list with each
model's levels, and moving between them keeps the conversation. `/context`
shows agy's own count of the context and `/usage` what's left of the plan; Gemini
models and the others have separate limits, and a role set to `auto` treats
them that way.

[Google's terms](https://antigravity.google/terms), as read in December 2026,
permit wrapping the unmodified harness in another interface over ACP, headless
mode, and calling it as a subagent. They forbid using Antigravity credentials
outside agy, bypassing agy, using it as a raw model behind another agent loop,
and sharing an account. So agy runs its own loop, tools and prompt; cinnamon
never reads its credentials and doesn't offer `--no-tools` or `--serve` with
it. For Gemini models with cinnamon's own tools, use `google` with an API key.

`muse` reaches Meta's Muse models with cinnamon's own tools, through Meta's
pay-as-you-go Model API and a key from dev.meta.ai.

`mistral-vibe` runs the installed `vibe-acp` command over the Agent Client
Protocol (`MISTRAL_VIBE_ACP` overrides the executable), keeping its session warm
across turns and reusing Vibe's own Mistral AI Studio login. `cmn login
mistral-vibe` checks `vibe-acp` (or runs `vibe --setup`), and `cmn models
mistral-vibe` lists model IDs. Use `/model` to see thinking levels.
`MISTRAL_VIBE_APPROVAL` defaults to `allow`, which automatically approves
permission requests and prefers persistent approval over one-time approval.
Set it to `ask` to choose interactively or `deny` to refuse requests. Like
`antigravity` and `muse-code`, Vibe runs its own tools and doesn't offer
`--no-tools` or `--serve`; for Mistral models with cinnamon's own tools, use
`mistral` with `MISTRAL_API_KEY`.

`stepfun` is StepFun's pay-as-you-go API and `stepfun-plan` its Step Plan
subscription. They use separate keys (`STEP_API_KEY` and `STEP_PLAN_API_KEY`,
respectively) and default to the international site. An account from the China
site needs its own endpoint, which the sign-in remembers:

    cmn login stepfun --base-url https://api.stepfun.com/v1
    cmn login stepfun-plan --base-url https://api.stepfun.com/step_plan/v1

`opencode-go` spends an OpenCode Go subscription. Go has no sign-in of its
own here, so create a personal API key in a Console workspace that's
subscribed to Go, then run `cmn login opencode-go` or set
`OPENCODE_API_KEY`. OpenCode's gateway serves every Go text model over chat
completions and translates the rest, so its GLM, Kimi and DeepSeek models
sit in `/model` beside the Claude, GPT and Gemini ones; the decision and
embedding models stay out, since neither can hold a conversation. The
catalog also names each model's context window and thinking levels, and
those published levels win over cinnamon's table.

Go requires every request to name its conversation in `x-opencode-session`,
and it routes and reuses its prompt cache by that name. A tool loop,
compaction and a hedge fallback therefore keep the conversation they serve,
while a subagent and a new conversation in the same session get their own.
`/usage` shows the 5-hour, weekly and monthly meters, and a role set to
`auto` treats a nearly spent allowance as it would Claude's. Some models
still need a workspace privacy setting before they'll answer — DeepSeek and
LongCat want **Global** regions, and Beam Contributor trains on requests —
so a refusal there is OpenCode's to explain.

Every hosted provider has a default model. For example, after
`cmn login nvidia`, run `cmn` to use `qwen/qwen4-35b-a3b`.
`--model` overrides `CINNAMON_MODEL`, then the model in settings, then the
model saved by `cmn login <provider> --model NAME`, then the provider
default. Specifying `--provider` or `--base-url` (or `CINNAMON_PROVIDER`
or `CINNAMON_BASE_URL`) skips the model, mode and thinking level in settings,
even if you name the same provider. The model saved at login still applies
when you select that provider.

Direct API connections use three wire protocols — Anthropic Messages, OpenAI
Responses and chat completions — so Claude and ChatGPT run tools in
their own protocol rather than through a compatibility shim. Gateways
like OpenRouter and OpenCode document chat completions for everything
they carry and translate behind it, so cinnamon takes them at their word.

cinnamon writes saved credentials atomically to `auth.json` (0600) in
`CINNAMON_CONFIG_DIR`, otherwise `$XDG_CONFIG_HOME/cinnamon` or, by default,
`~/.config/cinnamon`. Pass keys via stdin or an environment variable, not argv.

For a custom endpoint, use `cmn --base-url URL --model NAME` **without**
`--provider`. This uses only `CINNAMON_API_KEY` for authentication.
Combining `--provider ID` with `--base-url URL` can send that provider's
credential to the URL. Only use trusted endpoints, including when saving
one with `cmn login ID --base-url URL` or listing models with
`cmn models ID --base-url URL`.

### Inference modes

    cmn modes                       # what each provider offers
    cmn --mode flex -p "..."        # one run; CINNAMON_MODE does the same
    cmn settings set mode flex      # saved for the current provider
    /mode priority                    # this session, keeping the conversation

`flex` and `spot` trade speed or availability for price or higher limits.
`priority`, `fast` and `ultrafast` usually cost more. `standard` asks for
ordinary capacity where a provider has a name for it, `auto` lets the
provider choose, and `none` sends nothing. Astra on ChatGPT and OpenAI
defaults to `standard` (`service_tier: "default"`) so an account's speed
setting doesn't silently select a premium tier. Use `--mode none` to leave
it to the account. Other models default to `none`. cinnamon translates
these to each provider's request: a `service_tier` value, Anthropic's
`speed`, Vercel's gateway option, or a separate model ID on Fireworks,
Together, Moonshot, Baseten, MiniMax, Nebius, Novita and Hugging Face.

`standard` is always accepted: it sends nothing if the provider has no
explicit standard tier. cinnamon rejects unsupported named modes before
inference. Whether your model and plan include a supported mode is the
provider's call; a refusal names the mode and any swapped model ID.
Flex requests can queue for minutes, so give scripts with subagents a longer
timeout. If the reply names a different tier, cinnamon says so
once. Exhausted capacity is retried in the same mode and never moved to a
dearer one. `/reload` and subagents using the parent's selection keep the
mode. A role or explicit subagent model uses its own mode or the model's
default. Switching provider clears a saved mode. A mode that changes the
model ID starts a new prompt cache.
Batch APIs aren't modes here, since an agent needs each reply to continue.

### Thinking

Shift-Tab in the composer cycles how hard the model thinks, without
touching your draft, and the footer always shows where it landed:
`claude/claude-sonnet-4-6 · high`. Alt-T does the same and Alt-Shift-T goes
back, which matters while a completion menu is up, because then Shift-Tab
still moves the choice. `/thinking` says what this model offers, and
`/thinking high` sets it by name.

    cmn thinking                    # what each provider's default model takes
    cmn --thinking high -p "..."    # one run; CINNAMON_THINKING does the same
    cmn settings set thinking high  # saved for the current model
    m.agent --thinking low '...'      # one subagent, whatever its role says

The levels follow the provider *and* the model, gaps and all. Claude 4.6
has `max` and no `xhigh`, GLM-5.3 and Kimi K3 can't turn thinking off,
Mercury starts at `instant`, Novita only switches it on or off, and
OVHcloud and LM Studio document no control at all. Where a catalog
publishes a model's levels — Anthropic, ChatGPT, Copilot, DeepSeek,
Mistral, OpenRouter, OpenCode, Hugging Face, Vercel and Venice do —
the published set wins over cinnamon's table, in `/model` and in the
session. Selecting a model saves the published levels with it. cinnamon
rejects unsupported levels before inference and lists the available choices.

`auto`, the default, sends nothing, and that isn't always a middle
setting: Claude 4.6 and Mistral Small don't think at all without a field,
while GLM, Kimi and MiniMax default to their top level. Underneath, cinnamon
sends each provider its own form — adaptive thinking plus effort on
Anthropic, `reasoning.effort` on Responses, a toggle on Novita, a token
budget on SiliconFlow, Muse Code's own `--reasoning-effort`, agy's `--effort` — and it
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
history is signed against the thinking that produced it. `/reload` and
subagents using the parent's selection keep its level. A role or explicit
subagent model starts with its own level or `auto`; `m.agent --thinking`
overrides it for one run. Usage rows split
by level, so `cmn usage --tokens` lets you compare token counts. ChatGPT's
`ultra` isn't offered, since it's a delegation mode in OpenAI's own client
rather than a depth; Muse Code's is real, so it's there.

Every provider here can change level between turns, so a session keeps its
conversation while the level moves. What a switch costs depends on where
the level travels. On Claude and on OpenRouter's Claude models it costs the
next turn its prompt cache: Anthropic keys the cache on the request as a
whole, so a different `thinking` field or effort misses it, and `auto`
misses it too, because it's the absence of the field rather than a value
every provider accepts. Elsewhere the level rides beside the cached prefix —
`reasoning.effort` in a body whose input tokens didn't move, `--effort` or
`--reasoning-effort` in the client that owns the conversation and its own
cache — so switching is free to make and free to undo. `auto` is where a
session starts because it sends nothing at all, which is the cheapest thing
to leave alone; what the provider does with that silence is its own default.
Shift-Tab says so when a switch in hand costs a miss. See
[prompt cache routing](how-it-works.md#prompt-cache-routing) for what each
endpoint sends.

### Rate limits

A request refused with HTTP 408, 429, 498, 503 or 529 is sent again, up to five times.
cinnamon honors numeric `Retry-After` (seconds) or `retry-after-ms`
(milliseconds). Otherwise the wait starts at one second,
doubling up to 64 seconds; a little jitter keeps parallel subagents from returning
together. The composer footer counts down, headless runs say so on stderr, and
Esc or Ctrl-C cancels the wait. It gives up at once when the total wait would pass two
minutes or the error contains `insufficient_quota`. A reply that has started
streaming is never resent. A subagent's waits still count against its script's
timeout. `CINNAMON_RETRIES` sets the retry count (0–255); `0` disables
these HTTP retries. A streaming reply that goes silent for five minutes is
abandoned, because a provider that stops sending would otherwise be waited on
forever. `CINNAMON_STALL_MS` sets the deadline in milliseconds; `0` waits
forever. If nothing had streamed yet, the request is resent like any other
retry; once the reply started, the turn ends with the reason instead.

### Output limits

Providers differ in what they call the output cap and in what they do
without one: Groq's default is 1024 tokens and Fireworks' is 2048, too short
for a large script. `src/provider/limits.zig` has a row for each provider with the
field name it takes and whether cinnamon sends a cap from the start:

- On Anthropic Messages endpoints, recognized Claude models get their
  documented maximum. Other model IDs get 16384.
- Groq, Fireworks, NVIDIA, Baseten, Inception, Novita and SiliconFlow get
  32768, because their own default is short, varies or isn't dependable.
- The rest keep the provider's default, so a cap doesn't narrow routing or
  use up a rate limit without need.

If a truncated reply reports fewer than 65536 output tokens, cinnamon can
request 65536 on later calls. It skips this for recognized Claude models
on Anthropic Messages and for endpoints that accept no cap. If an endpoint
rejects an automatic cap, cinnamon can retry with a smaller cap or, where
optional, without one.

`--max-tokens N` fixes the cap at `N` instead of adjusting it.
For `chatgpt`, `muse-code`, `antigravity` and `mistral-vibe`, cinnamon
warns and ignores the flag.
