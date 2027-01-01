# docs-engine

Keeps `docs/` in step with the code. An agent on GitHub researches each change and opens a pull request. A page on your computer shows what it is doing and lets you answer.

| File | Job |
| --- | --- |
| `autopilot.py` | One run or revision, from commits or comments to a patch |
| `context.py` | What a run knows first: commits, discussions, comments, saved rules |
| `prompts.py` | What the agent is told, including the writing rules |
| `decisions.py` | Quick judgments from a decision model |
| `checks.py`, `readable.py`, `verify.py` | Checks on everything the agent leaves behind |
| `keyproxy.py` | Keeps the model key away from the agent |
| `service.py`, `panel.py`, `viewer.py`, `theme.py` | The local Autopilot page |

## On GitHub

`docs-update.yml` and `docs-revise.yml` run an agent loop modeled on the behavior Mintlify describes for Autopilot:

1. **Start:** commits land on `main`, or it's 09:00 UTC. With no new commits, the daily run fact-checks a few pages in rotation instead.
2. **Research:** `srn` works with its normal tools in a sandboxed checkout. It gets the commits, merged pull request discussions, saved preferences, and how you treated earlier docs pull requests.
3. **Decide:** it edits docs, or reports what it checked and why nothing changed. A run without that report fails, and its commits are tried again.
4. **Check:** each edited page needs quotes from the source, which are looked up. Pages must also compile and pass `docsync verify`. Refused edits get one repair round.
5. **Pull request:** it opens one on `docs/auto-update`, or adds to the one that is open. If that one conflicts with `main`, runs wait until you resolve it.
6. **Your comments:** comments from owners, members and collaborators start a revision and a reply, up to `max_revisions` times. Standing rules are saved in `preferences.md`, which you can edit.

Edits are also measured for reading effort (`readable.py`): over 50 words in a block or 28 in a sentence sends the edit back once. After that it goes ahead with a note, because style never holds back a correct update. The daily run also lightens up to five heavy blocks on the heaviest page, and flags commands and numbers that disappear. To do that for a page of your choice: `docsync autopilot run --daily --base HEAD --pages PAGE --out-dir DIR`.

### Decision models

A decision model answers one small question with a probability, in under a second. It is used where a fixed rule is too blunt and an agent run is wasteful:

| Question | If the answer is clear |
| --- | --- |
| Could readers notice this commit? | If none could, the agent doesn't run, and the reason is recorded |
| Does this quote show that the claim is true? | A doubtful one goes back to the agent, then is marked "Check this one" |
| Which navigation group answers this page's reader? Is its title clear? | The agent gets the advice, then you do |
| Did the reviewer mean this for every future page? | A one-off fix isn't saved as a rule |

It never publishes or blocks by itself. With no answer, the agent runs and the edit goes ahead as usual. The limits in `autopilot.py` and `checks.py` come from tests on this repository's own history. Only `opencode-go` has a decision service here; `SERVICES` in `decisions.py` lists them.

### Navigation

Each group in `docs.json` has a `question` that its pages answer, and `holds`, which the decision model matches pages against. Titles are four words or fewer.

The checks can't prove that a page is right, so read the pull request before merging.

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

## Commands

```bash
python3 docs-engine/docsync daemon start      # the local page, at http://localhost:4321
python3 docs-engine/docsync verify            # links, navigation, coverage, generated pages
python3 docs-engine/docsync autopilot run --base HEAD~1 --out-dir /tmp/docs-out   # try a run; publishes nothing
python3 -m unittest discover -s docs-engine/tests
```
