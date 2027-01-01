# docs-engine

Self-maintaining documentation engine (Mintlify-style control plane & separate worker daemon) wired to this repository's `docs/` Fumadocs backend.

## Mintlify flow mapping

- **Run Dispatcher & Triggers** (`docs_engine/daemon.py`) — separate OS daemon (`docsync serve` / `docsync daemon start`) combining a source-hash file watcher, scheduled health audit, and `POST /api/webhook` HTTP trigger endpoint (optional Bearer auth via `--token` / `DOCSYNC_TOKEN`).
- **Isolated Runner Worker** (`docs_engine/worker.py`) — spawned as a **separate subprocess** (`docsync worker-run`) for every trigger so a crash or bad edit never takes down the daemon.
- **Self-updating doc stages**:
  1. Extract normalized `facts.json` IR.
  2. Auto-regenerate `generated` pages via the configured `generator_script` (`docs/scripts/generate-references.py`).
  3. Refresh explicit `{/* docs-engine:auto:<kind> */}` reference blocks (`settings`, `cli_flags`, `slash_commands`, `env_vars`) deterministically with zero LLM.
  4. Dispatch impacted `assisted` maintenance packets to the pluggable updater (`mock`, `srn`, `command`, `openai`) with `UP_TO_DATE` fast path and unknown-token grounding checks.
  5. Run the verification gate (`verify.py`); it checks the edited copy, and a failure discards the edits before they reach the working tree.
- **Isolation modes**:
  - `stage` (default): writes proposed edits + `patch.diff` to `docs-engine/.state/proposals/<run-id>/` without touching the working tree.
  - `worktree`: creates a git branch `docsync/<run-id>` in an isolated worktree and commits verified updates (PR-style isolation).
  - `inplace`: writes verified edits directly to the docs; unverified edits never land.
- **Shared Memory & Review** — appends every run to `docs-engine/.state/runs.jsonl` and summarizes accept rate / rollbacks in `docs-engine/.state/memory.json`. Approve or reject staged runs via `POST /api/runs/<id>/approve` (or `/reject`) or the **Runs** tab in the live viewer.
  - Approving a `stage` run writes its files into `docs/`. It is refused if a file changed since the proposal, and undone if verification fails.
  - Approving a `worktree` run only records the decision; merge its branch yourself.
  - A newer proposal for the same files supersedes the older one. A rejected edit isn't proposed again.
- **Scheduled audits** never call the configured runner; file changes, webhooks and manual triggers do.
- **Access**: without a token, POST requests from other websites are refused. The viewer asks for the token when one is set.

## Automatic updates on this computer

These follow the working tree, so they can describe code that isn't committed yet. Prefer the GitHub loop below. With `--runner srn --isolation inplace`, source changes update the affected `assisted` pages in the working tree. Nothing is committed.

- `srn` runs without tools and returns small exact edits. Each edited page must use known flags, commands and variables, compile as MDX (`mdx_check.mjs`, needs `npm --prefix docs ci`) and pass verification, or it is dropped.
- A page edited by someone else during a run is left alone.
- `updates` in `docs.json` sets the provider and limits: `settle_s` waits for edits to stop, `cooldown_s` spaces runs, and `max_pages_per_run` / `max_pages_per_day` cap model calls. Pages over the limit wait for a later run.
- After two refused edits for the same source, a page waits for that source to change.
- `editorial` pages are only flagged for a person.
- The Antigravity provider can't be used, because it always has its own tools.

## New features

After each update run, the daemon looks for files under `extractors.gaps.roots` that no page lists as a source, including files not yet in git.

- New files are sorted from their opening comment and usage text, in one call for up to 120 files. Most are internal and go no further.
- User-facing files are grouped by page, and `srn` drafts a section, a new page, or just a link when the page already covers them.
- Drafts always wait for review in the **Runs** tab, in every isolation mode. Approving one writes the page, its navigation entry and its source links in `docs.json`.
- A rejected draft isn't made again until its files are described differently or new files join the topic.
- `max_drafts_per_run` and `max_waiting_drafts` limit how many arrive. Calls count toward `max_pages_per_day`.

`docsync gaps` lists uncovered files and how each was sorted; `docsync gaps --draft` runs the search now, and `--topic PAGE` redoes one draft.

## Updates on GitHub

`docs-update.yml` and `docs-revise.yml` run an agent loop modeled on the behavior Mintlify describes for Autopilot:

1. **Start:** commits land on `main`, or it's 09:00 UTC. With no new commits, the daily run fact-checks a few pages in rotation instead.
2. **Research:** `srn` works with its normal tools in a sandboxed checkout. It gets the commits, merged pull request discussions, saved preferences, and how you treated earlier docs pull requests.
3. **Decide:** it edits docs, or reports what it checked and why nothing changed. A run without that report fails, and its commits are tried again.
4. **Check:** each edited page needs quotes from the source, which are looked up. Pages must also compile and pass `docsync verify`. Refused edits get one repair round.
5. **Pull request:** it opens one on `docs/auto-update`, or adds to the one that is open. If that one conflicts with `main`, runs wait until you resolve it.
6. **Your comments:** comments from owners, members and collaborators start a revision and a reply, up to `max_revisions` times. Standing rules are saved in `preferences.md`, which you can edit.

The checks can't tell whether a quote really proves a claim, so read the pull request before merging.

### The Autopilot page

`docsync daemon start` serves it at http://localhost:4321. It shows the words each waiting update changes, the code behind them, a run in progress, earlier checks and your writing rules. You can publish an update, ask for a change, turn it down or start a check. It uses your `gh` sign-in, and merging is refused if the pull request changed after you read it.

### Setup

1. Add a repository secret `DOCS_API_KEY` with a model provider's API key. Account sign-ins such as ChatGPT or Claude plans don't work here.
2. Add repository variables `DOCS_PROVIDER` (`opencode-go`, `openai` or `openrouter`) and `DOCS_MODEL`. Without all three, the workflows skip themselves. `ENDPOINTS` in `keyproxy.py` lists the supported providers.
3. In Settings > Actions > General, turn on "Allow GitHub Actions to create and approve pull requests".

### Safety

The repository is public, so everything the agent reads or leaves behind is treated as untrusted:

- Commands it runs have no network and can write only in their own checkout.
- The key stays in `keyproxy.py`, outside the sandbox. `srn` gets a throwaway token that only works for that run.
- Only page files, `meta.json`, and `navigation` and `pages` in `docs.json` are taken from its checkout. `docs.json` also names a script that runs outside the sandbox, so its other settings can't change.
- One job has the key and can't write to the repository. Another writes and never sees the key, and checks the file list again.

`refs/docs-sync/main` marks the last handled commit. Settings are under `autopilot` in `docs.json`; `limit_tokens` counts context that is read again at each step, so a run uses far more than the size of the change.

To try it locally without publishing: `docsync autopilot run --base HEAD~1 --out-dir /tmp/docs-out`. This uses your own `srn` sign-in and default model.

Mark generated blocks in MDX with `{/* docs-engine:auto:settings */}` … `{/* /docs-engine:auto:settings */}`.

## Commands

```bash
python3 docs-engine/docsync build                                # facts + plan + verify + HTML viewer
python3 docs-engine/docsync worker-run --isolation stage         # one isolated self-update cycle
python3 docs-engine/docsync daemon start --port 4321             # start detached background daemon
python3 docs-engine/docsync daemon status                        # inspect PID/port/last run
python3 docs-engine/docsync trigger --port 4321                  # hit POST /api/webhook
python3 docs-engine/docsync daemon stop                          # stop background daemon cleanly
python3 docs-engine/docsync runs                                 # inspect shared memory audit log
```

`daemon start` uses a systemd user service when available, so the daemon outlives the shell or agent that started it and restarts after a crash. It doesn't start again after a reboot.

## Tests

```bash
python3 -m unittest discover -s docs-engine/tests -v
```

All tests run offline against temporary git fixtures with local mock/command runners (never calling live models or external network services).
