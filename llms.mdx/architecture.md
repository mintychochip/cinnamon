# Architecture (/architecture)

<a id="architecture" className="command-anchor" />

Sairen ships as one Zig binary with several front ends. `src/main.zig` wires the process together, the agent owns the conversation and tool loop, providers handle the wire protocols, and tools run local work. That same agent core powers the interactive terminal, one-shot and persistent headless runs, editor clients, and delegated subagents.

![Interactive, headless and editor front ends share main.zig and the agent loop, which connect to providers and local tools](/diagrams/architecture-overview.svg)

## Process and module boundaries [#process-and-module-boundaries]

Interactive sessions, headless output, and the ACP server differ in how they display events, not in how a model turn executes. `Output` carries text, reasoning, tool lifecycle, usage, plan, and error events to whichever front end is active. A subagent is simply another invocation of the same binary with a fresh conversation — not a second agent implementation inside the parent.

| Area | Responsibility | Main source |
| --- | --- | --- |
| Startup | Arguments, settings, credentials, sandbox setup and front-end selection | `src/main.zig` |
| Agent | Request history, streaming replies, tool results, compaction, plans and recovery | `src/agent/` |
| Providers | Authentication plus Chat Completions, Anthropic Messages and Responses streaming | `src/provider/` |
| Tools | Native file operations, Bash scripts, helper catalog, sandbox, VFS and integrations | `src/tools/` |
| Interface | Interactive session, output events, rendering and terminal widgets | `src/ui/`, `src/tui/` |
| Core services | Traces, usage, replay, spending limits and cross-cutting evidence | `src/core/` |
| Browser | Extension host, browser control and installation | `src/browser/` |
| 3D | Native scene, geometry, rendering and format support used by modeling tools | `src/scene3d/` |

The dependency direction stays deliberately flat: startup builds the agent, the agent calls providers and tools, and interface code observes their events. Providers never execute tools, and the terminal UI never owns the model loop.

## A model turn [#a-model-turn]

`Agent.runTyped` appends the user prompt and any pending context, then loops until a streamed reply makes no tool calls. Assistant content is recorded before any calls run, and every recorded call receives a result — even when interrupted or truncated — so the next request always has a valid history.

![A prompt enters history, the provider streams a reply, and tool results loop back into history until a reply has no calls](/diagrams/agent-turn.svg)

1. **Build context.** Append the user message, queued inbox mail, project rules, planning context, and notes about files changed outside the agent.
2. **Stream a reply.** `Provider.stream` normalizes the three supported wire protocols into text, reasoning, ordered segments, and tool calls while emitting output events to the active front end.
3. **Run calls.** Parse each call for the active harness, emit its display form, execute it, and collect a `tools.Result`. Calls within one reply run in order; independent commands and subagents run concurrently only when an `execute` script schedules them with `m.parallel`.
4. **Continue or finish.** Append all results and request another reply if calls ran. A reply without calls finishes the turn.

With an active goal, a clarification check can start before the tool calls run and finish after their results are appended. A reply without tool calls can also be checked for clarification before the agent checks whether the goal is complete.

Overflow recovery, truncation handling, and compaction wrap this loop rather than living inside individual providers. Scratch storage resets between rounds while the serialized conversation prefix stays intact for the next request.

## Tool execution [#tool-execution]

The default harness exposes native `read`, `write`, `edit`, and `patch` calls alongside `execute` and `search`. Native file operations stay in-process, `execute` runs one fail-fast Bash script with `m.*` helpers so related work finishes without a round trip per command, and `search` only queries helper documentation — it never runs what it finds.

![Model calls dispatch to native file tools, an execute script, or the read-only helper catalog](/diagrams/tool-runtime.svg)

Simple literal shell commands can take native fast paths, falling back to the system command for unsupported forms. Scripts cannot recursively call the model-visible `execute` or `search` tools. Delegation goes through `m.agent`, which spawns a fresh Sairen process; MCP servers, language servers, the browser host, and terminals remain external integrations behind explicit process boundaries.

Tool results also feed traces, edited-file evidence, stale-read tracking, planning, and verification notes. Those observations ride alongside the result without replacing its exit status or output.

## Isolation is two separate decisions [#isolation-is-two-separate-decisions]

Command sandboxing and subagent workspaces solve different problems — neither implies the other:

| Decision | Question it answers | Mechanism |
| --- | --- | --- |
| **Sandbox** (`--sandbox`) | What is a model-run command allowed to touch? | Bubblewrap mount, process, and IPC namespace |
| **Workspace** (`m.agent` / `m.vfs`) | Where do a subagent's file writes land? | OverlayFS layer, detached Git worktree, snapshot, or shared directory |

![Bubblewrap confines commands, while overlays, worktrees, snapshots and shared directories isolate or share subagent writes](/diagrams/isolation.svg)

With `--sandbox`, each command runs inside a Bubblewrap mount, process, and IPC namespace. The project and a private `/tmp` are writable, discovered Git repositories are read-only, and network access follows the session policy. The agent process itself stays outside that namespace. See [Sandbox](./sandbox.mdx#sandbox) for setup and limitations.

For subagents, `auto` prefers a live OverlayFS layer on supported Linux hosts, falls back to a detached Git worktree, and shares the directory outside Git. Explicit `vfs`, `worktree`, `snapshot`, and `shared` flags override that choice for one launch. Layers and snapshots are inspected and merged explicitly — nothing auto-merges. See [m.agent and workspace isolation](./two-tools-and-where-the-turns-go.mdx#magent-and-workspace-isolation) and [m.vfs layers, merges and checkpoints](./two-tools-and-where-the-turns-go.mdx#mvfs-layers-merges-and-checkpoints).

<Callout type="info">
A copy-on-write workspace is project isolation, not a security boundary — and enabling `--sandbox` does not give each subagent a private checkout.
</Callout>

## State and observability [#state-and-observability]

The agent keeps serialized request history and reuses its stable system and tool prefix across requests. Interactive sessions persist saved conversation state; headless runs can stay alive across turns via persistent JSONL mode. Traces log model and tool activity for analysis and replay, while usage accounting and spending limits observe requests independently of the UI.

One performance rule follows directly from this shape: a model turn is expensive, so independent local work belongs in a single script or parallel batch. Fast shell paths, prompt-prefix reuse, and cached checks trim overhead around each turn without changing the agent's correctness boundary.

## Next steps [#next-steps]

<Cards>
<Card title="Tools and turns" href="./two-tools-and-where-the-turns-go.mdx#two-tools-and-where-the-turns-go">
File tools, stale-read tracking, native Bash fast paths, and the `m.*` helper surface.
</Card>

<Card title="Task runtime" href="./task-runtime.mdx#task-runtime">
Parallel patch batches, best-of-N attempts, cached checks, cache routing, and trace analysis.
</Card>

<Card title="Tool traces" href="./tool-traces.mdx#tool-traces">
Local JSONL logs for tool calls and HTTP attempts, plus offline replay and export.
</Card>

<Card title="How it stays small" href="./how-it-stays-small.mdx#how-it-stays-small">
Incremental request buffers, single-threaded execution, `/undo` snapshots, and signal handling.
</Card>
</Cards>