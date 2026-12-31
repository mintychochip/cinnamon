---
name: cinnamon-latency
description: Use when optimizing cinnamon wall time, tuning its prompts or tool catalog to save model turns, or evaluating a harness change from traces or paired benchmarks.
---

# Optimize cinnamon latency

Minimize time to **correct, verified work**. A turn earns its cost when new evidence changes a decision. Apply that rule to your investigation too: batch independent reads and return only evidence that changes the next step.

## Find one avoidable cost

From the repo root, replay a matching completed schedule first:

```sh
python3 bench/ab_test.py --report "$run/results.json"
```

Pick a task and repeat. In each arm's `run_dir` relative to `results.json`, order `state/cinnamon/{requests,traces}/*.jsonl` by `started_ms`. Start at depth 0. Group HTTP attempts by agent (ID prefix) and `request`; follow `run_id` and `parent_id` into slow tools. Keep script arguments and output private. For an ordinary session, use the same directories under `${XDG_STATE_HOME:-$HOME/.local/state}/cinnamon` and isolate one run ID.

For each expensive transition ask: **what did the next request learn that the previous script couldn't decide locally?** Name the evidence, the proposed change and the metric that should move before editing.

- **Many turns, cheap tools:** inspect adjacent scripts. If a search only locates a known block, fetch the block in that script. Put independent jobs in `m.parallel`, dependent work after the join, and verification after successful edits. Branch locally on status; use `m.guide` for failures needing judgment. Fold `m.todo` into real work. Preserve failure signals.
- **High total TTFT:** compare root request count and per-request TTFT. For slow individual requests, separate head, first SSE event and first content. Check connection reuse, request bytes and cache usage before shrinking context. First content includes reasoning and tool calls; TTFT isn't a direct prefill measurement.
- **Generation dominates:** compare output tokens and repeated tool arguments. Try a shorter operation or example. For repeated discovery, put the smallest useful signature in the prompt and details in `search`; measure extra lookups as well as tokens.
- **Root tools dominate:** inspect the longest script and its children. Reserve `m.agent` for substantial independent tasks. Child time is nested; sibling overlap measures concurrency, not savings. Individual commands inside one script have no separate spans.
- **Other time dominates:** separate failed attempts and planned retry waits from startup, harness gaps and exit. Profile the implicated local path before changing prompts. Failed time is a subset, not automatically recoverable.

Archived outside-tool time cannot distinguish provider phases. Treat missing traces or tokens as unknown. If evidence is insufficient, collect a fresh authorized pair or name the missing measurement. Instrumentation alone is not a speedup.

## Test one change against A

`bench/ab_test.py` runs **one binary** with `CINNAMON_HARNESS` set per arm. The `b` arm bundles changes; it cannot isolate wording. To measure an edit that A shares, compare two saved builds with `--candidate-cinnamon` instead of adding a variant. For a new experiment, start from A, add a distinct `Harness` variant in `src/tools/script.zig`, update `src/main.zig` diagnostics and the runner's candidate choices. Check both sides of the experiment before spending model calls:

- **What the model sees:** follow `prompt`, `decision_prompt` and the catalog through `Agent.writeSystem` in `src/agent/agent.zig`. Editing shared entries changes A too. Fresh task directories don't inherit this repo's AGENTS.md.
- **What actually runs:** audit every `harness` site, since exhaustive switches don't cover an `else` or equality check elsewhere. Gate candidate-only `m.*` helpers in `script.executeWith` (its default injects nothing, even if the prompt advertises one) and their `--cinnamon-tool` backend in `script.worker`. First-class tools need `schemasFor`, `parseFor` and `Invocation` execution to agree. Request and shell behavior belongs where it happens: `explore` inserts its snapshot in `src/agent/agent.zig`, while `compact` changes shell output in `executeWith`. Exercise the changed operation locally under both arms; a prompt advertising a missing tool, or A quietly gaining the change, invalidates the comparison.

Choose the workload before seeing results: short defaults for turn costs, `shipment-rules` for discovery, `big-ledger` for large reads, `order-batch` for regressions. Run relevant correctness checks; use `python3 bench/ab_test.py --self-test` for runner changes. Build the binary and preview the schedule, e.g. for selective reads:

```sh
zig build --release=small
python3 bench/ab_test.py --candidate sread_slim --tasks big-ledger --repeats 3 --dry-run
```

Substitute the actual candidate and tasks. Live runs execute unsandboxed and may cost money. Only when authorized, repeat without `--dry-run`, pinning `--provider` and `--model`. Hold binary, endpoint, seed, timeout and task set fixed across arms. Keep credentials out of recorded arguments.

## Decide

Use `summary.by_task` paired **candidate minus A** medians for `wall_seconds` and `model_requests`, not differences of arm medians or runner `elapsed_seconds`. Negative wall delta is faster. Report correct/scheduled and eligible pairs, faster/slower counts, the predicted phase or token delta with coverage, and any regressions. Independent medians need not sum.

Require a complete schedule, both arms passing with complete stats in every pair, and at least one pair per task with neither arm restarted for rate limits or transport. Otherwise timing is diagnostic only. A passing gate permits comparison, not promotion. If turns fall but wall time rises, explain the tradeoff. Keep, revise or reject the change based on the target workload; label small samples and unmeasured effects explicitly.
