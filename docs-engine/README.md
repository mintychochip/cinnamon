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

## Automatic updates

With `--runner srn --isolation inplace`, source changes update the affected `assisted` pages in the working tree. Nothing is committed.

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

`.github/workflows/docs-update.yml` opens one pull request with doc edits when source lands on `main`. It updates affected pages and drafts docs for files added since the last processed commit; older uncovered files stay with the local daemon.

Setup, once:

1. Add a repository secret `DOCS_API_KEY` with a model provider's API key. Account sign-ins such as ChatGPT or Claude plans don't work here.
2. Add a repository variable `DOCS_PROVIDER` with that provider's ID from `srn providers`, and optionally `DOCS_MODEL`.
3. In Settings > Actions > General, turn on "Allow GitHub Actions to create and approve pull requests".

Without the secret and variable, the workflow does nothing.

- While its pull request is open, nothing runs. Merging it starts a run for everything that landed meanwhile. After closing one unmerged, the next push carries on, and the closed edits aren't made again.
- `refs/docs-sync/main` marks the last processed commit. It moves only after the pull request opens, so a failed run loses nothing.
- The job with the API key can't write to the repository, and the job that can write never sees the key. Pull requests, including those from forks, never start it.
- `ci_max_pages` in `docs.json` caps the pages per run. Pages over the cap are listed in the pull request.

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
