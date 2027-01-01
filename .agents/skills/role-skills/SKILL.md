---
name: role-skills
description: Use when creating, scoping or fixing a skill for a particular subagent role (task, designer, review, scout or a custom one), or when a role keeps missing something it should know how to do.
roles: default, task
---

# Write a skill for one role

A role skill teaches a subagent something it can't work out quickly itself: this project's commands, traps and standard of done. It only helps if the role sees it, opens it and acts differently.

## Pick the right place

- **Always true for the role, a few lines:** the role's own prompt (`cin settings role set NAME ... --prompt`). Setting a role replaces all of it, so carry over its model and other options. This is the user's setting; ask before changing it.
- **Needed for some of its work, or has steps:** a role skill, as below.
- **True for every agent here:** `AGENTS.md`, or a skill without `roles`.

Built-in role prompts are `builtin_roles` in `src/config/settings.zig`. Read the one you're extending: don't repeat it or contradict it. `review` and `scout` don't change files, so their skills mustn't ask them to.

## Gather the facts

Start from a real task the role did badly or will be given. Read the code, tests and docs it would need, and run the commands you plan to include. Check `.agents/skills/` for a skill to extend first. If the role or the job is unclear and the request doesn't settle it, ask one question.

## Write it

Create `.agents/skills/NAME/SKILL.md`:

```markdown
---
name: review-vfs
description: Use when reviewing changes to VFS layers, snapshots or merges.
roles: review
---

1. What to read first, with paths.
2. What to do or check, with exact commands.
3. What goes wrong here, and how to tell.
4. What to return to the parent.
```

- `description` is all the role sees before opening the file. Say when to use it, in the words a task would use, within 300 bytes. It goes out with every request, so keep it short.
- `roles` takes `a, b`, `[a, b]` or a block list. Names must match exactly; a typo hides the skill without a warning. `default` is the main agent and subagents without a role. Leaving `roles` out, or empty, shows it to everyone.
- Write only what the role wouldn't know. Prefer a path, command or concrete trap to advice like "be thorough". Put long reference material in another file in the folder and say when to read it.
- State the finish line: the check to run and the shape of the answer. The parent gets only the final answer.
- Use separate skills when two roles need different steps.

## Check it

From the repo root, with a built binary, see who gets it. This uses a local fake provider, so it costs nothing:

```sh
python3 .agents/skills/role-skills/scripts/listed.py NAME [CUSTOM_ROLE ...]
```

Every intended role should say `listed`, and the others `hidden`. Listing doesn't prove the skill works. When model calls are fine with the user, give the role a realistic task without naming the skill:

```sh
m.agent --role review --vfs <<'TASK'
...a task the description should match...
TASK
```

Confirm it opened the skill and followed it. If it didn't open it, fix the description; if it opened it and still went wrong, fix the steps. An uncommitted skill is missing from a `--worktree` child, which starts at HEAD. `roles` controls listing only; it isn't access control. Muse Code and Antigravity don't receive the skill list.

Report the skill's path, its roles, and which of these checks you ran.
