# Your first session

[← Back to the README](../README.md)

Reproduce a failing test, ask Cinnamon to fix it and review the change before
leaving the terminal. You'll need Linux, Git, Python 3 and a shell. The example
uses a temporary repository so you don't need to change an existing project.

## Check your setup

Follow the [install instructions](../README.md#install), then run:

```sh
cmn --version
cmn providers
```

If your shell can't find `cmn`, check that the install directory (by default
`~/.local/bin`) is on your `PATH`. If you haven't picked a provider yet, run
`cmn login`. You can [sign in with an account, use an API key or connect to a
local server](providers.md#providers).

## Reproduce the bug

Create a small shipping calculator and stage it so `git diff` can show the
fix without a commit:

```sh
cd "$(mktemp -d)" && git init
```

Check that Git reports a new repository before continuing:

```sh
cat > shipping.py <<'PY'
def shipping(total):
    return 0 if total > 50 else 5

assert shipping(49) == 5
assert shipping(50) == 0
assert shipping(51) == 0
PY
git add shipping.py
python3 shipping.py
```

Expect an `AssertionError` at `shipping(50)`. The rule says shipping is free
at $50, but the code only gives free shipping above $50.

## Ask for a fix

Run `cmn` in the same directory. Check the path in the [folder trust
dialog](settings.md#folder-trust) before choosing **Trust and remember**.
By default commands run with your permissions, without confirmation. A
temporary directory is not a [sandbox](settings.md#sandbox).

This walkthrough uses `/diff` and `/undo`, which aren't available with
`--sandbox`. If you've enabled the sandbox, use `git diff` in another
terminal to review the change instead.

Type this at the Cinnamon prompt:

> Shipping should be free for orders of $50 or more. Run python3 shipping.py,
> fix the bug without changing the assertions, then run the same test again.

Press Esc if you need to stop the run. When it finishes, type `/diff`. Look
for `>= 50` in place of `> 50` and check that the assertions didn't change.

## Verify or undo

Type `!python3 shipping.py` at the prompt to run the test yourself. A passing
run prints nothing. To try rolling back the fix, type `/undo`. Check the list
of files and press Enter to restore them or Esc to keep the fix.

Use `/undo` before leaving: its snapshots don't survive the session. It can
restore files, not reverse every effect of a command. See [slash commands](terminal.md#slash-commands)
for the limits of `/diff` and `/undo`.

Type `/exit` to return to your shell. Run `git diff` to see what you kept.
