# Use saved secrets (/keys-that-already-live-somewhere)

<a id="keys-that-already-live-somewhere" className="command-anchor" />

You do not need to paste keys that already live in `.env` or a password manager. Name the key or its location and Sairen fetches it only for the command that needs it:

```bash
m.secret run STRIPE_KEY -- bash -c 'curl -u "$STRIPE_KEY:" https://api.stripe.com/v1/balance'
```

## Commands [#commands]

The model works with names and locations instead of raw values using four commands:

- `m.secret search stripe` searches by words in the name or location across project env files, saved keys, and the environment. Only if nothing matches does it query `pass` and 1Password (which may prompt you to unlock).
- `m.secret save NAME=SOURCE` saves a key across all projects (for example, paste a key and say "save this as `GITHUB_TOKEN`"). It writes to your desktop keyring via `secret-tool`, or falls back to a user-readable-only plaintext file if no keyring is available; the output tells you which. Pass `--to .env` to write to a project env file instead (with a warning if Git does not ignore it). Existing keys stay untouched unless `--replace` is passed.
- `m.secret run NAME -- COMMAND` injects the key into a single command.
- `m.secret list` lists all names and locations nearby.

## Source formats [#source-formats]

A bare name is resolved in this order:

1. Current folder's `.env.local`, `.env`, `.dev.vars`, and `.envrc`
2. The folder Sairen started in
3. Your saved keys
4. The environment

You can also specify a source explicitly:

- `NAME=apps/api/.env`, or `NAME=apps/api/.env#OTHER_NAME`
- `NAME=op://Vault/item/field` for 1Password (via `op`)
- `NAME=pass:entry` for the first line of a `pass` entry
- `NAME=keyring:service=github,user=me` for the desktop keyring (via `secret-tool`)
- `NAME=file:PATH` and `NAME=env:OTHER_NAME`
- `NAME=-` (`save` only) to read the value from stdin, as in `openssl rand -hex 32 | m.secret save SESSION_SECRET=- --to .env`

Saved keys live in `~/.config/sairen/secrets.env` and accept the same source syntax (as do project `.env` files for `op://` references):

```dotenv
GITHUB_TOKEN=op://Private/GitHub/token
NPM_TOKEN=keyring:service=npm
```

## What Sairen hides [#what-sairen-hides]

Sairen scans project env files and exported variables with names like `API_KEY`, replacing recognized values in script output with markers. It also hides values fetched by `m.secret` (subject to the limits below), including Base64, hex, URL-encoded, and JSON-escaped variants, as well as long substrings left by truncated or wrapped output.

Each request is scanned once more before sending to catch non-script text such as `AGENTS.md` or background job messages. `write`, `edit`, and `patch` refuse edits that would replace a key with a marker. This works in the composer, with `-p`, for subagents, and over ACP. Disabling **Hide secrets** turns off the automatic scan; `m.secret` still masks values it fetches.

Known limits:

- Values shorter than 8 characters or simple words like `postgres` are not hidden, to avoid garbling normal output (`m.secret` warns when it fetches one).
- Keys in env files are detected by names like `..._KEY` or `..._TOKEN` or by known formats. A name like `STRIPE=` may remain visible until `m.secret` fetches it.
- Fragments shorter than 8 to 16 characters (depending on key length) remain visible.
- A script can intentionally defeat masking by reversing, encrypting, or transmitting a key directly.
- Env files outside the project are hidden only when referenced in the script or after `m.secret` uses them. Inside the project, dependency folders, hidden directories, files beyond six levels deep, and trees past 20,000 entries are skipped. Other credential files such as `~/.aws/credentials` are not scanned.
- Secrets fetched from a password manager are forgotten when Sairen exits. If a script writes one outside an env file, a later session may display it.
- Automatic scanning skips env files larger than 1 MiB. The store for location-based values holds up to 1,024 distinct lines.
- Muse Code, Antigravity, and Mistral Vibe run their own tools, so this does not cover them.