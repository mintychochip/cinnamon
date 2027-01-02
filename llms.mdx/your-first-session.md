# Quickstart (/your-first-session)

<a id="your-first-session" className="command-anchor" />

Reproduce a failing test, ask Sairen to fix it, and review the change without leaving the terminal. You need Git, Python 3 and a shell on Linux or [macOS (experimental)](./macos.mdx). The example uses a temporary repository so none of your existing projects are touched.

## Check your setup [#check-your-setup]

Follow the [install instructions](./index.mdx#install), then verify that `cin` is available and check your providers:

```sh
cin --version
cin providers
```

If your shell cannot find `cin`, confirm that the install directory (`~/.local/bin` by default) is on your `PATH`. If you have not chosen a provider yet, run `cin login` to [sign in with an account, add an API key, or connect a local server](./providers.mdx#providers).

## Reproduce the bug [#reproduce-the-bug]

Create a temporary Git repository with a small shipping calculator and stage the file so `git diff` can show the fix without a commit:

```sh
cd "$(mktemp -d)" && git init
```

Check that Git reports a new repository, then add the file and run its tests:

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

Expect an `AssertionError` at `shipping(50)`: the rule makes shipping free at $50 or more, but the code only applies it above $50.

## Ask for a fix [#ask-for-a-fix]

Run `cin` in the same directory. Check the path shown in the [folder trust dialog](./folder-trust.mdx#folder-trust) before choosing **Trust and remember**.

<Callout type="warn">
By default, commands run with your permissions and without confirmation. A temporary directory is not a [sandbox](./sandbox.mdx#sandbox).

With `--sandbox`, `/diff` and `/undo` are unavailable — run `git diff` in another terminal to review changes instead.
</Callout>

Enter this prompt in Sairen:

> Shipping should be free for orders of $50 or more. Run python3 shipping.py, fix the bug without changing the assertions, then run the same test again.

Press `Esc` if you need to stop the run. Once it finishes, type `/diff` and verify that `> 50` became `>= 50` while the assertions stayed untouched.

## Verify or undo [#verify-or-undo]

Run `!python3 shipping.py` at the prompt to execute the test yourself. A passing run prints nothing.

To roll back the fix, type `/undo`, review the listed files, and press `Enter` to restore them (or `Esc` to keep the fix).

<Callout type="info">
Use `/undo` before exiting: its snapshots do not persist across sessions. It restores files, but cannot reverse every side effect of a command. See [slash commands](./slash-commands.mdx#slash-commands) for the limits of `/diff` and `/undo`.
</Callout>

Type `/exit` to return to your shell, then run `git diff` to see what you kept.