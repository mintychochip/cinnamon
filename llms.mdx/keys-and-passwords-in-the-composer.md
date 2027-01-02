# Hide pasted secrets (/keys-and-passwords-in-the-composer)

<a id="keys-and-passwords-in-the-composer" className="command-anchor" />

When you paste a recognized key or password into the composer, Sairen displays a lock badge showing its type (such as `🔒 GitHub token`) and sends the model a placeholder marker instead of the real value:

```text
[Secret GitHub token, hidden; scripts can use $SECRET_7F3A2C]
```

## How pasting works [#how-pasting-works]

- Scripts receive the real value in the referenced environment variable, so prompts like "put this key in `.env`" still work.
- If the real value appears in a script's output, it is replaced with the marker before the model sees it.
- Pressing `Backspace` removes a lock badge in one step.
- Typed (rather than pasted) keys are checked only when you submit.
- `!` shell commands run with the real value.

## What Sairen recognizes [#what-sairen-recognizes]

Sairen recognizes common service key formats, private key blocks, JSON Web Tokens, passwords in URLs, and values assigned to names like `API_KEY` or `password`. It tracks up to 64 distinct composer secrets and keeps them in memory only — never in prompt history, saved conversations, or traces. `/reload` preserves them, but after exiting Sairen you must paste them again (even after `/resume`).

<Callout type="warn">
**Check for the lock badge before submitting.** Secrets that look like ordinary words can be missed. If no lock appears, remove the value and use a [key by location](./keys-that-already-live-somewhere.mdx#keys-that-already-live-somewhere) instead.
</Callout>

## Limits and disabling [#limits-and-disabling]

This feature prevents accidental leaks — it is not a sandbox:

- Scripts and subagents still receive the real value, so code that encodes or exfiltrates it is not stopped.
- Protection covers composer input only, not `-p`, piped input, or prompts from other clients.
- Muse Code receives the variables; do not rely on Antigravity or Mistral Vibe receiving them. All three run their own tools, whose output is not scrubbed.

To disable this feature, toggle **Hide secrets** in `/settings` or run `cin settings set secrets off`.