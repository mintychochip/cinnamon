# Control a browser (/browser-and-terminal)

<a id="browser-and-terminal" className="command-anchor" />

Sairen provides two interactive bridges for scripts: `m.browser` for driving a real browser on Linux, and `m.term` for persistent `tmux` terminals and background jobs.

```bash
cin browser install      # once; asks for your password
cin browser uninstall
cin terminal [name]      # join a terminal Sairen is using
```

<Callout type="info">
Sairen advertises `m.browser` only when the extension is installed, and `m.term` only when `tmux` is available. The [sandbox](./sandbox.mdx#sandbox) disables both.
</Callout>

## Browser (`m.browser`) [#browser-mbrowser]

On Linux, `m.browser` drives your own Chrome, Chromium, or Brave without developer mode or the Chrome Web Store: the browser packs Sairen's extension with a key generated on your machine.

- The password prompt covers system-wide registration for the supported browsers Sairen finds.
- Restart your browser, then start a new Sairen session.
- Re-run `cin browser install` after updating Sairen to pick up new browser abilities (it asks for your password only when registration needs updating).

The extension talks to Sairen over a private Unix socket, with no open network port. The terminal [shows the page and each action](./while-it-drives-a-browser.mdx#while-it-drives-a-browser) as it happens.

### Tabs and visual indicators [#tabs-and-visual-indicators]

Sairen can control only tabs it opens (in its own window) and tabs you explicitly share by clicking its toolbar button. Click the toolbar button again—or press **Cancel** in the browser's debugging bar—to take a tab back.

While Sairen holds a tab, a coloured frame and status label show what it is doing: the frame glows during actions, a ring marks each click, and both settle down while waiting. They disappear when you take the tab back (within a few seconds after Cancel) and are excluded from screenshots and page reads.

- `open` reuses the tab the agent last used of those it opened. If a page is already showing, it is left intact with its form state; pass `--reload` to reload or `--new` to open another tab.
- Each agent gets its own tab. A tab you shared is navigated only when the agent names it with `-t`.
- Commands without `-t` stay on the agent's own last tab (or a shared tab if it has none), so concurrent agents do not overwrite each other's pages.
- This behavior requires the current extension; with an older one, `open` opens a new tab every time and says so.

<Callout type="warn">
Both agent-opened and shared tabs use your existing logins. The model is instructed to ask before buying, sending, publishing, or deleting, **but nothing enforces that**. Password values are omitted from page reads, though `eval` can still access them.
</Callout>

### Reading and targeting elements [#reading-and-targeting-elements]

On large pages, `read` accepts a goal—such as `m.browser read 'invoice 42'`—and matches words (not meanings) inside the extension. Without a goal, `read` returns an outline; `read rN` opens a numbered region, `read full` returns everything, and `changes` lists what changed since the last `read` or `changes`.

Elements can be targeted in several ways (an ambiguous match errors and lists the candidates):

```bash
m.browser click 12                          # its number from read
m.browser click 'Add to cart'               # its name
m.browser click Delete --in 'Invoice 42'    # by its row, card, or section
m.browser type Qty 2 --in 'Trail Tent'
m.browser click text='Show more'            # anything showing those words
m.browser click css='[data-testid=save]'    # a CSS selector
m.browser read css=.price                   # just those elements
m.browser wait css=.toast
```

- `--in` matches whole words, so `Invoice 4` does not match `Invoice 42`.
- Visible embedded frames (even cross-site) are read and driven like the surrounding page; their controls use dotted numbers such as `1.2`. `eval` runs only in the top-level page.

### Capturing API keys [#capturing-api-keys]

For API-key providers and OpenRouter, `m.browser capture-key PROVIDER ELEMENT` reads a key from the page without printing it for the model. Sairen validates it against the provider's `/models` endpoint before saving it and selecting that provider as the default. Public endpoints cannot confirm a key.

### Taking over to sign in [#taking-over-to-sign-in]

When a page needs your password, a one-time code, or a CAPTCHA, the agent runs `m.browser handoff`. Your terminal (or editor) then shows a link, and the model never receives it. Open it and press **Take over the browser** to see the tab, tap in it, and type. At the computer itself, you can take over there and then use the browser window as usual.

- While you have the tab, **no agent can use the browser at all**, including its other tabs. Press **Done** to hand it back; the agent is told and continues by itself.
- Before any agent gets back in, Sairen empties the page's password fields. If it can't, it closes the tab. Fields inside frames from other sites aren't emptied, though page reads still leave out their password values.
- A link opens once, within 10 minutes. After 5 minutes without activity, or 20 in total, Sairen takes the tab back.
- What you type goes to the page and is not logged or saved. The site stays signed in afterwards, so the agent can act in your account.
- Subagents and headless runs can't ask for a handoff.

The link works only on this computer unless you provide an HTTPS address that leads to `127.0.0.1:18791`, such as a Tailscale or Cloudflare tunnel. Start Sairen with that address to use your phone:

```bash
export SAIREN_HANDOFF_URL=https://my-computer.example.ts.net
```

<Callout type="warn">
Anyone who opens the link first controls that tab, so don't forward it. Handoffs keep agents out through `m.browser`; they are not a sandbox against other programs running as you.
</Callout>

After updating Sairen, restart your browser once so it picks up this ability.

### Browser limitations [#browser-limitations]

- **Other extension frames:** The browser blocks control of any page containing another extension's frame (some password managers inject one). The agent keeps the tab and reports why; it can open another address or go back, and resumes automatically once the frame disappears. Turn that extension off for the site to allow access.
- **Unsupported browsers and profiles:** Firefox, Flatpak browsers, and custom `--user-data-dir` profiles are not supported.

## Persistent terminals (`m.term`) [#persistent-terminals-mterm]

`m.term` keeps terminals alive between scripts for servers, REPLs, and full-screen programs. They run on Sairen's own `tmux` server—separate from your own `tmux` sessions—and stay up until stopped, even after Sairen exits.

| Command | Purpose |
| --- | --- |
| `cin terminal [name]` | Attach to a shared screen and keyboard (`shared` if omitted; created if missing). Press **Ctrl-B D** to detach. |
| `m.term list` | List running terminal names |
| `m.term job build 'zig build test'` | Run a Bash command in the background and report when it finishes |
| `m.term watch login 300 'test -f verified'` | Poll a read-only Bash readiness check until ready or timeout |
| `m.term stop login` | Cancel a watch silently |

<Callout type="warn">
In `cin terminal`, you and the model share one screen and keyboard—do not type secrets there.
</Callout>

### Background jobs (`m.term job`) [#background-jobs-mterm-job]

`m.term job build 'zig build test'` runs a Bash command inside a named terminal and returns immediately. It starts in the script's directory with its exported variables, and its terminal stays open afterward so `cin terminal build` shows the full output.

- When the job ends, the agent receives a message with its exit status, elapsed time, and the tail of its output—with the next request if busy, or as a new turn if idle (counting toward the 10-turn-in-a-row limit).
- The job name can be reused once it finishes.
- Stopping a job sends no report, nor does one whose agent has exited.
- Headless runs do not wait for jobs unless the model explicitly calls `m.inbox wait`.

### Sign-in checks and readiness watches (`m.term watch`) [#sign-in-checks-and-readiness-watches-mterm-watch]

For a sign-in command that waits for browser approval, use `m.term job` and let the process report its exit. If the process returns before verification completes, use `m.term watch` to poll a readiness signal instead:

```bash
m.term watch login 300 'test -f verified'
```

- Use a **read-only** Bash check for the intended session, not the sign-in action itself.
- Exit code `0` means ready, `1` retries after 2 seconds, and any other status ends the watch as an error.
- The deadline (in seconds) bounds even a stuck check and requires `timeout` or `gtimeout` from coreutils. Check output is discarded.
- Like a job, a watch sends one result and wakes an idle session—you don't need to type "done". A timeout or error is not verification, and a successful check does not approve later actions.
- `m.term stop login` cancels a watch silently.