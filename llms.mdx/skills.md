# Skills (/skills)

<a id="skills" className="command-anchor" />

A skill is a folder containing a `SKILL.md` file whose frontmatter describes when to use it. Sairen lists each skill's name and description in the system prompt, and the model reads the full file with `read` when a task matches.

For example, create `.agents/skills/add-migration/SKILL.md`:

```markdown
---
name: add-migration
description: Use when changing the database schema.
---
1. Create `migrations/NNNN_name.sql` ...
```

## Discovery and search order [#discovery-and-search-order]

By default, Sairen discovers project skills from the current directory up to the repository root. As with `AGENTS.md`, ancestor directories above the current folder are included only if you have trusted them, and the nearest skill wins when two share a name.

Skills written for other coding agents work out of the box. When a name repeats at the same level, the first folder in this order wins:

| Scope | Folders checked (in priority order) |
| --- | --- |
| Project | `.agents/skills`, `.claude/skills`, `.codex/skills`, `.cursor/skills`, `.gemini/skills`, `.github/skills`, `.opencode/skills` |
| Home (personal) | `.agents/skills`, `.claude/skills`, `.codex/skills`, `.cursor/skills`, `.gemini/skills`, `~/.copilot/skills`, `~/.config/opencode/skills` |

As in Claude Code, a skill in `.claude/skills` without a `description` uses its first paragraph. Older `.claude/commands/*.md` files are not read.

## Scope, settings, and limits [#scope-settings-and-limits]

Personal skills are off by default because the skill list is sent with every request whether or not a skill applies—for reference, 38 skills added roughly 4,000 input tokens per request.

| Setting | Command / override | Behavior |
| --- | --- | --- |
| `project` (default) | `cin settings set skills project` | List project skills only |
| `all` | `cin settings set skills all` | Add personal skills from home folders, or only from `SAIREN_SKILLS_DIR` if set |
| `off` | `cin settings set skills off` | List no skills |
| Single-run override | `SAIREN_SKILLS=project\|all\|off` | Override saved setting for one run |

Listing limits:

- **Description length:** truncated at 300 bytes.
- **Total listing size:** past 12 KiB, remaining skills are listed by name only.
- **Frontmatter scan:** reads the first 8 KiB of each `SKILL.md`.
- **Count:** lists at most 200 skills.

## Restrict skills to model roles [#restrict-skills-to-model-roles]

To show a skill only to specific [model roles](./settings.mdx#model-roles), list them in its frontmatter:

```markdown
---
name: review-checklist
description: Use when reviewing a diff.
roles: review, scout
---
```

- Only subagents started with one of the listed roles see the skill.
- Add `default` to include the main agent and subagents without a role.
- Without `roles`, every agent sees the skill.
- If the nearest of two skills sharing a name is restricted to other roles, the next matching skill is listed instead.
- `roles` controls only what gets listed—it does not prevent an agent from reading the file directly.

## Hiding skills and provider caveats [#hiding-skills-and-provider-caveats]

- Set `disable-model-invocation: true` in frontmatter to omit a skill from the listing.
- Sairen reports any skills it skipped because `SKILL.md` could not be read or had no description.
- Muse Code, Antigravity, and Mistral Vibe use their own tools, so Sairen omits the skill list, plugin instructions, and script helpers from their prompts.