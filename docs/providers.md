# Providers and models

[← Back to the README](../README.md)

## Providers

    cmn login                # pick from the list
    cmn login claude         # browser sign-in, --manual to paste a code
    cmn login copilot        # GitHub device code
    cmn providers            # what's signed in, what's selected
    cmn models groq          # ask the endpoint what it offers
    cmn --provider chatgpt -m gpt-6.2-sol

`cmn providers` lists all 38 providers, their sign-in methods and key
environment variables. `cmn login` accepts a provider number or ID and
makes that provider the default, settings included.

- **Account sign-in:** `claude`, `chatgpt`, `copilot`, `openrouter`.
  OpenRouter also accepts an API key.
- **API key:** `anthropic`, `openai`, `google`, `xai`, `deepseek`, `mistral`,
  `groq`, `cerebras`, `together`, `fireworks`, `nvidia`, `huggingface`,
  `moonshot`, `zai`, `baseten`, `deepinfra`, `inception`, `minimax`,
  `nebius`, `novita`, `ollama-cloud`, `ovhcloud`, `sambanova`, `scaleway`,
  `siliconflow`, `venice`, `vercel`, `muse`, `stepfun`, `stepfun-plan`. Enter a key at the hidden prompt or
  set the variable shown by `cmn providers`.
- **Local:** `ollama`, `lmstudio`, `llamacpp`. `/model` lists the
  models the server actually has. For a server that requires a bearer
  token, use `cmn login <provider> --api-key-env VAR` or `--api-key -`.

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

`muse` reaches the same models with cinnamon's own tools, through Meta's
pay-as-you-go Model API and a key from dev.meta.ai.

`stepfun` is StepFun's pay-as-you-go API and `stepfun-plan` its Step Plan
subscription. They use the international site; an account from the China
site needs its own endpoint, which the sign-in remembers:

    cmn login stepfun --base-url https://api.stepfun.com/v1
    cmn login stepfun-plan --base-url https://api.stepfun.com/step_plan/v1

Every hosted provider has a default model. For example, after
`cmn login nvidia`, run `cmn` to use `qwen/qwen4-35b-a3b`.
`--model` overrides `CINNAMON_MODEL`, then the model in settings, then the
model saved by `cmn login <provider> --model NAME`, then the provider
default.

Underneath there are three wire protocols — Anthropic Messages, OpenAI
Responses and chat completions — so subscriptions run tools properly
rather than through a compatibility shim. Credentials live in
`~/.config/cinnamon/auth.json` at 0600, written atomically, and keys never
travel in argv. A custom `--base-url` never receives a catalog
credential, though `login <provider> --base-url` can point a saved key at
your own gateway on purpose.

### Inference modes

    cmn modes                       # what each provider offers
    cmn --mode flex -p "..."        # one run; CINNAMON_MODE does the same
    cmn settings set mode flex      # saved for the current provider
    /mode priority                    # this session, keeping the conversation

`flex` and `spot` trade speed or availability for price or higher limits.
`priority`, `fast` and `ultrafast` usually cost more. `standard` asks for
ordinary capacity where a provider has a name for it, `auto` lets the
provider choose, and `none`, the default, sends nothing. cinnamon translates
these to each provider's request: a `service_tier` value, Anthropic's
`speed`, Vercel's gateway option, or a separate model ID on Fireworks,
Together, Moonshot, Baseten, MiniMax, Nebius, Novita and Hugging Face.

A mode the provider doesn't offer is an error before any request. Whether
your model and plan include it is the provider's call, and cinnamon doesn't
keep a list of models; a refusal names the mode and any swapped model ID.
Flex requests can queue for minutes, so give scripts with subagents a longer
timeout. If the reply names a different tier, cinnamon says so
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

    cmn thinking                    # what each provider's default model takes
    cmn --thinking xhigh -p "..."   # one run; CINNAMON_THINKING does the same
    cmn settings set thinking high  # saved for the current model
    m.agent --thinking low '...'      # one subagent, whatever its role says

The levels follow the provider *and* the model, gaps and all. Claude 4.6
has `max` and no `xhigh`, GLM-5.3 and Kimi K3 can't turn thinking off,
Mercury starts at `instant`, Novita only switches it on or off, and
OVHcloud and LM Studio document no control at all. Where a catalog
publishes a model's levels — Anthropic, ChatGPT, Copilot, DeepSeek,
Mistral, OpenRouter, Hugging Face, Vercel and Venice do — the published
set wins over cinnamon's table, in `/model` and in the session, so a model
that gains a level overnight offers it that morning. A level a model
doesn't have is an error before any request, and it lists the ones it does.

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
history is signed against the thinking that produced it. Subagents keep
their parent's level unless a role or `--thinking` gives them their own,
auto roles get theirs per run, and `/reload` carries it. Usage rows split
by level, so `cmn usage` shows what `xhigh` actually costs you. ChatGPT's
`ultra` isn't offered, since it's a delegation mode in OpenAI's own client
rather than a depth; Muse Code's is real, so it's there.

### Rate limits

A request refused with HTTP 408, 429, 498, 503 or 529 is sent again, up to five times.
cinnamon waits as long as `Retry-After` asks, or backs off from one second,
doubling each time; a little jitter keeps parallel subagents from returning
together. The composer footer counts down, headless runs say so on stderr, and
Esc or Ctrl-C cancels the wait. It gives up at once when the total wait would pass two
minutes or OpenAI reports an exhausted quota. A reply that has started
streaming is never resent. A subagent's waits still count against its script's
timeout. `CINNAMON_RETRIES` changes the limit, and `0` turns retries off.

### Output limits

Providers differ in what they call the output cap and in what they do
without one: Groq's default is 1024 tokens and Fireworks' is 2048, too short
for a large script. `src/provider/limits.zig` has a row for each provider with the
field name it takes and whether cinnamon sends a cap from the start:

- Claude models get their documented maximum. Other models on an Anthropic
  endpoint get 16384.
- Groq, Fireworks, NVIDIA, Baseten, Inception, Novita and SiliconFlow get
  32768, because their own default is short, varies or isn't dependable.
- The rest keep the provider's default, so a cap doesn't narrow routing or
  use up a rate limit without need.

If a reply is cut off below 65536 tokens, later requests ask for 65536. If
the endpoint refuses a cap cinnamon chose, cinnamon steps it down or drops it and
sends the request again. `--max-tokens N` turns all of this off and sends
`N`. ChatGPT sign-ins accept no cap, so the flag only prints a warning there.
