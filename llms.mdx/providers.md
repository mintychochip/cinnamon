# Connect a model (/providers)

<a id="providers" className="command-anchor" />

Run `cin providers` to inspect all 42 supported providers, their sign-in methods, key environment variables, sign-in status, and the current selection. Run `cin login` to pick interactively, or pass a provider number or ID directly.

**Signing in updates the default provider**, including in settings.

| Task | Example |
| --- | --- |
| Sign in through a browser | `cin login claude` (add `--manual` to paste a code) |
| Sign in with a GitHub device code | `cin login copilot` |
| List models from an endpoint | `cin models groq` |
| Choose a model for one run | `cin --provider chatgpt -m gpt-6.2-sol` |

## Sign-in methods [#sign-in-methods]

- **Account sign-in:** `claude`, `chatgpt`, `copilot`, `openrouter`. OpenRouter also accepts a key via `cin login openrouter --api-key-env OPENROUTER_API_KEY`.
- **Installed clients:** `muse-code`, `antigravity`, `mistral-vibe`. These run their own tools and manage their own sign-ins.
- **API key:** `opencode-go`, `anthropic`, `openai`, `google`, `xai`, `deepseek`, `mistral`, `groq`, `cerebras`, `together`, `fireworks`, `fireworks-nexus`, `nvidia`, `huggingface`, `moonshot`, `zai`, `baseten`, `deepinfra`, `inception`, `minimax`, `nebius`, `novita`, `ollama-cloud`, `ovhcloud`, `sambanova`, `scaleway`, `siliconflow`, `venice`, `vercel`, `muse`, `stepfun`, `stepfun-plan`.
- **Local:** `ollama`, `lmstudio`, `llamacpp`.

## Fireworks and Fireworks Nexus [#fireworks-and-fireworks-nexus]

- `cin login fireworks` uses a platform key (`FIREWORKS_API_KEY`) and defaults to `accounts/fireworks/models/glm-5p3-flash`.
- `cin login fireworks-nexus` uses a separate key from [Nexus Settings](https://nexus.fireworks.ai/settings) (`FIREWORKS_NEXUS_API_KEY`). Its default `auto` lets Nexus pick a model each turn. To pin an alias, run `cin --provider fireworks-nexus -m glm-latest`.

Both use the [Fireworks Chat Completions endpoint](https://docs.fireworks.ai/nexus/apis-and-sdks). Switch between `--provider fireworks` and `--provider fireworks-nexus` without replacing either key; a platform key does not include a Nexus subscription.

## API keys [#api-keys]

Selecting a key-based provider interactively prints its official API-key page and opens it in your browser (pass `--manual` to print the URL without opening it).

- Enter a key at the hidden prompt, or export the variable shown by `cin providers` and run `cin --provider ID`. Saved credentials take precedence over environment variables.
- In `/login` or `/settings`, press `Ctrl-O` to reopen the API-key page. If another provider is signed in and the browser extension is connected, press `Ctrl-A` to ask Sairen to create and capture a key over the extension's private socket (`m.browser capture-key`) without exposing the key to the model.

## Local servers [#local-servers]

Local providers have no default model. Replace `ollama` below with your provider ID:

<Steps>
<Step>
Start the local server.
</Step>

<Step>
If it requires a bearer token, run `cin login <provider> --api-key-env VAR` (or `--api-key -` to read from stdin).
</Step>

<Step>
Run `cin models ollama` to find an available model ID.
</Step>

<Step>
Run `cin login ollama --model NAME`. If you already signed in with a bearer token, pass `--model NAME` when starting Sairen instead.
</Step>
</Steps>

## Muse Code and Muse API [#muse-code-and-muse-api]

`muse-code` uses a Muse Code subscription through the installed `muse` CLI, because Meta only honors the plan inside its own client. That client runs with its own tools, prompt, permissions, and session — Sairen's tools, `m.agent`, and `--no-tools` do not apply, and messages sent mid-turn wait for the turn to end. Run `cin login muse-code` to reuse `muse`'s existing sign-in or start a new one.

To use Meta's Muse models with Sairen's own tools, pick `muse` with Meta's pay-as-you-go Model API and a key from `dev.meta.ai`.

## Antigravity [#antigravity]

`cin login antigravity` reuses the installed `agy` command's sign-in or starts one. The `antigravity` provider uses your Google Antigravity plan through the unmodified client: interactive sessions keep one `agy acp` process open over the Agent Client Protocol, while `-p`, `--json`, and subagents use `agy`'s headless mode.

Configure what `agy` may run without asking via the **Antigravity** row in `/settings`, or from the shell (for example, `cin settings set agy-approval auto`):

- `full` (default) runs every command and edit using `agy`'s `--dangerously-skip-permissions`. `agy` may skip its `PreToolUse` hooks in this mode.
- `auto` uses `agy`'s Auto mode, running edits and commands it considers safe and asking about the rest.
- `ask` defers to the permission rules in `agy`'s own settings.

In an interactive session, each permission request defaults to **Deny** so pressing `Enter` alone never approves it. Mode changes apply on `agy`'s next turn and preserve the conversation.

When `agy` asks a question, it opens in the composer like a Sairen prompt: pick an option, toggle multiple choices with `Space` when allowed, type another answer, or press `Esc` to skip. Unsupported form schemas stay in `agy`'s reply for you to answer in your next message.

<Callout type="warn">
Do not rely on `ask` or `auto` outside an interactive session. With `-p`, `--json`, and subagents there is no user present to approve requests, and `agy` 1.6.7 ran ordinary shell commands under both modes.
</Callout>

- `cin models antigravity` lists each model once. Use `--thinking` to pick the level.
<a id="model" className="command-anchor" />
- `/model` shows the same list with thinking levels. Switching keeps the conversation.
<a id="context" className="command-anchor" />
- `/context` shows `agy`'s context count, and `/usage` shows the plan balance. Gemini and other models have separate limits, which `auto` roles respect.

[Google's terms](https://antigravity.google/terms) (as read in December 2026) permit wrapping the unmodified harness over ACP, using headless mode, and calling it as a subagent. They forbid using Antigravity credentials outside `agy`, bypassing `agy`, using it as a raw model behind another agent loop, or sharing an account. Accordingly, `agy` runs its own loop, tools, and prompt; Sairen never reads its credentials and does not offer `--no-tools` or `--serve` with it. For Gemini models with Sairen's own tools, use `google` with an API key.

## Mistral Vibe [#mistral-vibe]

`mistral-vibe` runs the installed `vibe-acp` command over the Agent Client Protocol (`MISTRAL_VIBE_ACP` overrides the executable), keeping its session warm across turns and reusing Vibe's Mistral AI Studio login.

- `cin login mistral-vibe` checks for `vibe-acp` or runs `vibe --setup`.
- `cin models mistral-vibe` lists model IDs. Use `/model` to change thinking levels.

`MISTRAL_VIBE_APPROVAL` defaults to `allow`, which automatically approves permission requests and prefers persistent approval over one-time approval. Set it to `ask` to decide interactively, or `deny` to refuse requests.

Like `antigravity` and `muse-code`, Vibe runs its own tools and does not support `--no-tools` or `--serve`. For Mistral models with Sairen's own tools, use `mistral` with `MISTRAL_API_KEY`.

## StepFun [#stepfun]

Both StepFun plans default to the international site. For a China account, run **only the command for your plan**; sign-in remembers the endpoint.

<Tabs items={["Pay-as-you-go API","Step Plan"]}>
<Tab value="Pay-as-you-go API">
Requires `STEP_API_KEY`:

```bash
cin login stepfun --base-url https://api.stepfun.com/v1
```
</Tab>

<Tab value="Step Plan">
Requires `STEP_PLAN_API_KEY`:

```bash
cin login stepfun-plan --base-url https://api.stepfun.com/step_plan/v1
```
</Tab>
</Tabs>

## OpenCode Go [#opencode-go]

`opencode-go` spends an OpenCode Go subscription. Because Go has no separate sign-in flow here, create a personal API key in a Console workspace subscribed to Go, then run `cin login opencode-go` or set `OPENCODE_API_KEY`.

OpenCode's gateway serves every Go text model over chat completions and translates the rest, so GLM, Kimi, and DeepSeek models appear in `/model` alongside Claude, GPT, and Gemini. Decision and embedding models are excluded because they cannot hold a conversation. The catalog also publishes each model's context window and thinking levels, which take precedence over Sairen's built-in table.

Go requires every request to identify its conversation in `x-opencode-session`, routing and reusing its prompt cache by that ID. Tool loops, compaction, and hedge fallbacks therefore keep their conversation ID, while subagents and new conversations in the same session get distinct IDs.

`/usage` displays the 5-hour, weekly, and monthly meters, and roles set to `auto` treat a nearly exhausted allowance the same way they treat Claude's. Some models require workspace privacy settings before they answer — DeepSeek and LongCat require **Global** regions, and Beam Contributor trains on requests — so refusals there come from OpenCode.

## Model selection [#model-selection]

Every hosted provider has a default model (for example, `qwen/qwen4-35b-a3b` after `cin login nvidia`). Sairen picks the first available value in this order:

1. `--model`
2. `SAIREN_MODEL`
3. The model saved in settings
4. The model saved by `cin login <provider> --model NAME`
5. The provider default

Passing `--provider` or `--base-url` (or setting `SAIREN_PROVIDER` or `SAIREN_BASE_URL`) skips the model, mode, and thinking level in settings, even when naming the same provider. The model saved at login still applies.

Direct API connections use three wire protocols — Anthropic Messages, OpenAI Responses, and chat completions — so Claude and ChatGPT run tools in their native protocol rather than through a compatibility shim. Gateways such as OpenRouter and OpenCode expose chat completions for everything they carry and translate behind it, so Sairen uses chat completions directly.

## Credentials and custom endpoints [#credentials-and-custom-endpoints]

Sairen writes saved credentials atomically to `auth.json` (`0600`) in `SAIREN_CONFIG_DIR`, or otherwise `$XDG_CONFIG_HOME/sairen` (default `~/.config/sairen`). Pass keys via stdin or an environment variable, never as command-line arguments.

For a custom endpoint, run `cin --base-url URL --model NAME` **without** `--provider`. Authentication uses only `SAIREN_API_KEY`.

<Callout type="warn">
Combining `--provider ID` with `--base-url URL` can send that provider's credential to the custom URL. Only point at trusted endpoints, including when saving one with `cin login ID --base-url URL` or listing models with `cin models ID --base-url URL`.
</Callout>

## Inference modes [#inference-modes]

Run `cin modes` to inspect which modes each provider offers. You can set a mode at three scopes:

- **One run:** `cin --mode flex -p "..."` or set `SAIREN_MODE`.
- **Current provider (saved):** `cin settings set mode flex`.
- **Current chat:** `/mode priority` (keeps the conversation).

| Mode | Effect |
| --- | --- |
| `flex`, `spot` | Trade speed or availability for lower price or higher limits. |
| `priority`, `fast`, `ultrafast` | Usually cost more. |
| `standard` | Request ordinary capacity when the provider names it. |
| `auto` | Let the provider choose. |
| `none` | Send no mode field. |

Astra on ChatGPT and OpenAI defaults to `standard` (`service_tier: "default"`) so an account-level speed setting does not silently pick a premium tier; pass `--mode none` to defer to the account. Other models default to `none`.

Sairen translates modes to a `service_tier` value, Anthropic's `speed`, Vercel's gateway option, or a separate model ID on Fireworks, Together, Moonshot, Baseten, MiniMax, Nebius, Novita, and Hugging Face.

`standard` is always accepted (sending nothing if the provider has no explicit standard tier). Unsupported named modes are rejected before inference. Whether your plan and model include a supported mode is up to the provider; refusals name the mode and any swapped model ID.

Flex requests can queue for minutes, so give scripts with subagents a longer timeout. If a reply reports a different tier, Sairen notifies you once. Exhausted capacity is retried in the same mode and never silently upgraded to a more expensive one.

`/reload` and subagents using the parent's selection preserve the mode. Roles or explicit subagent models use their own mode or the model's default. Switching providers clears a saved mode, and a mode that swaps model IDs starts a new prompt cache. Batch APIs are not modes here, since agents need each reply to continue.

## Thinking [#thinking]

Press `Shift-Tab` in the composer to cycle how hard the model thinks without touching your draft. The footer shows the active level (for example, `claude/claude-sonnet-4-6 · high`). `Alt-T` cycles forward and `Alt-Shift-T` cycles back, which is useful while a completion menu is open and owns `Shift-Tab`. Run `/thinking` to inspect available levels, or `/thinking high` to set one by name.

Run `cin thinking` to see what each provider's default model accepts. You can override the level at three scopes:

- **One run:** `cin --thinking high -p "..."` or set `SAIREN_THINKING`.
- **Current model (saved):** `cin settings set thinking high`.
- **One subagent:** `m.agent --thinking low '...'` overrides its role.

Supported levels vary by provider *and* model:

- Claude 4.6 has `max` and no `xhigh`.
- GLM-5.3 and Kimi K3 cannot turn thinking off.
- Mercury starts at `instant`.
- Novita only toggles thinking on or off.
- OVHcloud and LM Studio document no thinking control.

When a provider catalog publishes a model's levels — Anthropic, ChatGPT, Copilot, DeepSeek, Mistral, OpenRouter, OpenCode, Hugging Face, Vercel, and Venice do — the published set overrides Sairen's table in `/model` and in the session, and selecting a model saves those published levels with it. Unsupported levels are rejected before inference with a list of valid choices.

The default `auto` sends no field, which does not always mean a middle setting: Claude 4.6 and Mistral Small do not think at all without a field, whereas GLM, Kimi, and MiniMax default to their top level.

Sairen sends each provider's native form: adaptive thinking plus effort on Anthropic, `reasoning.effort` on Responses, a toggle on Novita, a token budget on SiliconFlow, Muse Code's `--reasoning-effort`, or `agy`'s `--effort`.

To preserve reasoning between tool calls, Sairen echoes it back in each provider's native shape — Claude's signed blocks, Responses' encrypted items, DeepSeek's `reasoning_content` (required by DeepSeek), Mistral's thinking chunks, and Gemini's thought signatures. Reasoning items are dropped when you switch providers because only the originating provider can read them.

In `/model`, the highlighted model's levels appear under the list; `Shift-Tab` cycles them and `Enter` saves the level alongside the model. Each role also has a **Thinking** row so `review` can think at `max` while `scout` stays `low`.

A level chosen mid-turn waits until the next turn because a tool loop's history is signed against the thinking that produced it. `/reload` and subagents inheriting the parent's selection keep the level; roles and explicit subagent models use their own level or `auto` unless overridden by `m.agent --thinking`.

Usage rows split by level, so `cin usage --tokens` lets you compare token counts. ChatGPT's `ultra` is excluded because it is a delegation mode in OpenAI's own client rather than a thinking depth; Muse Code's `ultra` is supported.

<Callout type="info">
**Prompt cache impact:** Every provider keeps the conversation when you change levels between turns, but cache behavior differs by model.

- **Claude (including on OpenRouter):** changing `thinking` or effort (even switching to `auto`) misses the prompt cache on the next turn because Anthropic keys the cache on the entire request.
- **Other models:** you can switch back and forth without a cache miss. `reasoning.effort` leaves input tokens unchanged, and clients with their own session and cache handle `--effort` or `--reasoning-effort` separately from the cached prefix.

`Shift-Tab` warns when a switch will cause a cache miss. See [prompt cache routing](./task-runtime.mdx#prompt-cache-routing) for endpoint details.
</Callout>

## Rate limits [#rate-limits]

Sairen retries HTTP `408`, `429`, `498`, `503`, and `529` up to five times. Set `SAIREN_RETRIES` (`0`–`255`) to change the limit, or `0` to disable HTTP retries.

- **Wait:** honors numeric `Retry-After` (seconds) or `retry-after-ms` (milliseconds). Otherwise it backs off from 1 second, doubling up to 64 seconds with jitter to stagger parallel subagents.
- **Stop:** gives up if total wait time would exceed 2 minutes or if the error contains `insufficient_quota`. Requests are never resent once streaming starts.
- **Cancel:** press `Esc` or `Ctrl-C` during a retry wait. The composer footer counts down, and headless runs log waits to stderr. For subagents, wait time counts against the script timeout.
- **Stall:** if a streaming HTTP reply goes silent for 5 minutes — or an ACP/client turn (`antigravity`, `mistral-vibe`, `muse-code`) goes silent for 90 seconds while waiting on the model (30 seconds for ACP setup RPCs; paused while a tool or user prompt is active) — Sairen aborts it and restarts a wedged ACP subprocess. Override with `SAIREN_STALL_MS` in milliseconds (`0` waits forever). If nothing streamed and no tools ran yet, Sairen retries automatically using `SAIREN_RETRIES` backoff (including transient ACP rate-limit/overload/connection errors); once streaming or tool execution began, the turn ends with the stall reason.

## Output limits [#output-limits]

Providers differ in both the parameter name for output caps and their defaults without one (Groq defaults to 1024 tokens and Fireworks to 2048, which is too short for a large script). `src/provider/limits.zig` lists each provider's field name and whether Sairen sends a cap upfront:

- On Anthropic Messages endpoints, recognized Claude models use their documented maximum; other model IDs get `16384`.
- Groq, Fireworks, NVIDIA, Baseten, Inception, Novita, and SiliconFlow get `32768`, because their own defaults are short, variable, or unreliable.
- All other providers keep their default so a cap does not restrict routing or waste rate-limit headroom.

If a truncated reply reports fewer than `65536` output tokens, Sairen can request `65536` on subsequent calls (except for recognized Claude models on Anthropic Messages and endpoints that accept no cap). If an endpoint rejects an automatic cap, Sairen retries with a smaller cap or, where optional, omits it.

Pass `--max-tokens N` to pin the cap at `N` instead of adjusting it. For `chatgpt`, `muse-code`, `antigravity`, and `mistral-vibe`, Sairen warns and ignores the flag.