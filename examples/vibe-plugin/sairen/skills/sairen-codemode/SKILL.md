---
name: sairen-codemode
description: Batch local inspection, verification, VFS, CAD, browser, secret, todo, goal mode, autoresearch, and tradeoff work through Sairen's codemode MCP tools (execute, search, todo, and goal).
---

# Sairen Codemode

Use the `sairen` MCP server when a task benefits from Sairen's `m.*` helpers
or batching multiple dependent shell steps into a single turn:

1. Call `sairen_search` first only when you do not already know a helper's flags
   or arguments (for example: `vfs`, `inspect`, `context`, `rename`, `secret`,
   `3d`, `tradeoff`, `browser`, `term`, `decide`, `inbox`, `web_search`).
2. Call `sairen_execute` with one Bash script that combines independent checks
   inside `m.parallel <<'JOBS' ... --- ... JOBS` and puts dependent work after
   the join.
3. Update the session task list either inside `sairen_execute` with `m.todo`
   (zero extra turn; raw fd 3 lines are intercepted and summarized in the result)
   or directly with `sairen_todo` (`list`, `set`, `add`, `start`, `finish`,
   `remove`, `done`, `clear`). Both share the same state.
4. For **goal mode** or **autoresearch**, call `sairen_goal` with
   `action: "set"`, `kind: "goal" | "autoresearch"`, and `objective`.
   - Pass `require_verify: true` when you want `sairen_goal` (`action: "done"`)
     to require a fresh passing non-trivial `m.verify LABEL COMMAND` check run
     inside `sairen_execute`.
   - For `autoresearch`, follow the returned experiment loop rules using
     `autoresearch.md`, `autoresearch.metrics`, git worktrees, and
     `m.tradeoff --charts autoresearch.metrics` inside `sairen_execute`.
5. Keep `m.agent` and `m.batch` disabled (the default in `srn mcp serve`) unless
   you explicitly configured a Sairen provider and passed `--allow-agent`.
6. Note: Mistral Vibe's default MCP `tool_timeout_sec` is `60.0` seconds. For
   longer scripts, pass `--tool-timeout-sec 600` when running `vibe mcp add`
   or set `tool_timeout_sec = 600.0` in `~/.vibe/config.toml`.
