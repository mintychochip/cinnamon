# Harness experiments

## Shell comparison

    zig build -Doptimize=ReleaseFast
    python3 bench/native_pipeline.py --compare-shells --rounds 39 --csv /tmp/shells.csv

Use `--shell-dir DIR` (repeatable) for additional shell executables outside
`/usr/bin:/bin`. Use `--baseline PATH` for an earlier ReleaseFast sairen with
`shell-native` support. The benchmark discovers Dash, mksh, ksh93, Yash,
Zsh, Brush, gosh and BusyBox ash/hush. It never installs a shell. Except for
`ash+apps`, shell arms use the same system PATH. `ash+apps` uses a temporary
PATH containing only BusyBox utility symlinks. Shell builtins remain enabled.

The comparison rotates fresh processes on warm fixtures in C.UTF-8. Times
include launch, utility execution and output capture, not prelude generation,
model calls, or agent UI. The CSV reports median and median absolute deviation
in microseconds. Every run must match Bash stdout, stderr and status. Only
successful portable workloads are compared; use the default pipeline suite
for failure, override and fallback semantics. `mixed` runs six inspections;
`skip` counts after dropping a header, `lines` counts the whole 224,000-byte
file, `builtin` runs `cd src && pwd` via Bash for sairen, and `fallback` forces
an oversized `cat` intermediate before `tail`. Do not extrapolate these
results to arbitrary shell syntax or general interpreter performance.

## Linux memory soaks

Build with `zig build -Doptimize=ReleaseFast`. These run against a loopback
mock provider in temporary workspaces with no provider credentials:

    python3 bench/session_memory.py zig-out/bin/sairen --cycles 10 --turns 25
    python3 bench/agent_memory.py zig-out/bin/sairen --waves 12 --children 4

The session soak needs Python `pexpect` and `zls` on PATH. It samples the
interactive process after each group of edits, then starts a new conversation.
The agent soak samples children at a barrier and checks each wave is reaped.
Compare equal workloads on the same host. RSS includes shared pages, so a sum
of child readings is not the unique physical memory cost.

## Goal completion replay

With Python `pexpect` installed and the user's OpenCode Go sign-in (or `SAIREN_DECIDER` set):

    zig build
    python3 bench/goal_ab.py
    python3 bench/goal_ab.py zig-out/bin/sairen goal_holdout.json

`SAIREN_DECIDER` overrides the default `opencode/jev-1.16`; the harness copies
the user's credential file into its temporary config without their settings or
state. Each pair runs
fresh interactive sessions in alternating order, with identical scripted chat
replies ending in `GOAL: DONE`. A trusts that marker; B uses the real decision
model too. A false done accepts an insufficient report. A false pause rejects
a supported one. Latency runs from submitting `/goal` to the decision notice,
not including application startup. An unavailable review is checked separately
and aborts the comparison rather than counting as a correct rejection.
`goal_cases.json` is the development set; `goal_holdout.json` tests transfer
outside VFS. These are synthetic report judgments, not measured coding success.

Run `python3 -B tests/goal_eval.py` for the local completion policy. It uses
scripted chat, real shell commands and `/eval` in a temporary directory, with
no decision model. The same success claim should pass or pause depending on
verification mode, observed edits and check outcomes. Each case asserts the
chat request count to catch extra model turns. File cases check an unrelated
pass, a missing output, the requested file and a rewrite after verification.
Run `python3 -B tests/verify.py` for one-shot reviews: a deliberately misleading
report must not replace a paused goal’s evidence or trigger another goal turn.

Run `python3 -B tests/goal_review.py` to check semantic review routing,
rejection reasons and request counts with a scripted local reviewer. This tests
how Sairen handles judgments, not model accuracy. To compare with the real
decision model, add `--review` to `bench/goal_evidence.py` (also works with
`--coding` or `--holdout`). This compares B (command relevance) with C
(`/goal --review`, test relevance and report coverage in one request).

For the separate **evidence** comparison, run `python3 bench/goal_evidence.py`
with the same prerequisites. A uses report review; B requires a successful
`m.verify goalN` for each clause before reviewing command relevance. The
chat fixture issues an actual shell call and the same confident report in
both arms. Five of eight scenarios intentionally lack fresh passing checks,
so median latency includes short-circuited rejections. This small arithmetic
fixture exercises the gate, not general code correctness.

Run `python3 bench/goal_evidence.py --coding` for 24 development cases
covering Python, JSON, shell and SQL. `--holdout` replays 12 independently
written file tasks from `goal_artifacts.json`. These use explicit `/goal`
clauses, real commands in temporary directories and a real local decision
model. The scripts are trusted test code. Compare false approvals and false
pauses separately: an always-pausing check can look good on imbalanced data.

Run `python3 -B tests/goal_chat.py` for ordinary prompt extraction,
follow-ups, missing files and delegated scope. The test uses a permissive
mock decision service so it can detect cases the runtime should stop first.
Run `python3 -B tests/goal_resume.py` for the restart regression test.
It uses a temporary trusted directory, a scripted chat provider and actual
verification commands. No local decision server is required: stale evidence
must block completion before any review request.

## Harness candidates

`ab_test.py` compares A, the default harness, with one candidate at a time.
It reports paired latency only for runs that produced correct work. A faster
partial solution doesn't win.

| Candidate | What changes from A |
|---|---|
| `b` | The earlier bundle: operation contracts, decision-oriented prompt, and richer edit failures |
| `explore` | A deterministic project snapshot of at most 6 KiB in the first request, with bounded listings, README checks, and source excerpts |
| `edit` | `m.replace`, which takes exact multiline old and new text in one heredoc |
| `verify` | `m.check`, which runs the conventional Zig, Rust, Go, or Python unittest suite from the original directory, plus `m.check --fast` for the likely Python and Go tests as a labelled subset |
| `skills` | A catalog of `.agents/skills` in the system prompt: names and descriptions up to 300 bytes, 12 KiB of descriptions in all. Bodies are read with `m.read` |
| `binary` | A second build given with `--candidate-sairen`, with both arms on the default harness |

The named candidates don't combine. Exploration runs no project commands and
labels the snapshot as untrusted data; links, binaries, hidden paths, and
secret-looking files stay out. Multiline edits still require one exact match,
while `m.check` doesn't execute commands copied from a README.

`skills` lists project skills from the current directory up to the repository
root (folders above only when trusted), then personal ones from
`~/.agents/skills` or `SAIREN_SKILLS_DIR`. It is now the `skills` setting rather
than a harness: this arm runs with `SAIREN_SKILLS=all` and every other arm with
`off`. The benchmark leaves personal skills out unless `--skills-dir` names a
folder. Use `--tasks skill-implied,skill-named`
for work that needs a skill, and ordinary tasks with `--skills-dir` for the
cost of a catalog that doesn't apply. Five pairs per task on
claude-sonnet-5-6 (`results/20261230-144503-skills-*`): every run in both arms passed.
Project skills saved a median of one request; 38 irrelevant personal
skills added about 4,000 input tokens to each request. The fixtures are tiny,
so A usually found the skill by listing files. They don't show whether it
would in a large repository.

`quant` is experimental, alongside the `sread` family. It adds `m.find`,
which ranks source chunks in the current directory for plain-word queries
using the in-memory vector index from
[quant](https://github.com/mintychochip/quant), ported to Zig in
`src/tools/quant.zig` with a test that pins the Go original's scores. Every
query in one call shares one index build of the current tree, so an edit
between searches can't leave a stale hit behind, and the build is the cost
being traded against a discovery turn. The vectors are hashed TF-IDF rather
than learned embeddings, which means identifiers match, synonyms don't, and
collisions give even a nonsense query low-scoring hits. `shipment-rules` is
the honest place to size it, since discovery across packages is the whole
claim; the four short tasks mostly measure the prompt paragraph.

## Native file tools vs. Bash

A is Bash-first. `sread_native` adds `read_code`; `sread_tool` adds both
`read_code` and `patch_file`. The two candidates share the same read guidance.
Run matched comparisons against A with the same binary, model, tasks, and seed:

```sh
for candidate in sread_native sread_tool; do
  python3 -B bench/ab_test.py --candidate "$candidate" \
    --tasks big-ledger,out-of-stock --provider PROVIDER --model MODEL --repeats 3 \
    --output "bench/results/native-tools-$candidate"
done
```

Each comparison has its own paired Bash baseline. Compare changes relative
to that baseline rather than treating the two candidate timings as paired.
The updated patch description (numeric anchor examples) is not the same as
in archived `sread_tool` results. The candidate can now run the same
single-file native patch directly or inside a Bash batch. Given anchors from
`read_code`, use one `execute` when the follow-up check is already known:

```bash
m.patch_file src/config.zig <<'PATCH'
@ 42#a3f1
const timeout = 60;
PATCH
m.verify unit zig build test
```

The hash is illustrative. A stale anchor stops the script before verification.
A failed check does not undo an already applied patch. The experimental
`m.patch_file` uses the same endpoint-checked ranges as `patch_file`;
the default `m.patch` still requires an anchor for every changed line.

Compare correctness and paired wall time, model requests, and tokens. Root
trace counts show how often the model actually calls each tool and how often
those calls fail. Counts include runs with failing acceptance checks if their
traces are complete; child tools are excluded. `execute` counts are outer
calls, not the number of operations within each script. Missing traces are
not evidence of non-use. This compares the existing single-file native tools
and their prompt guidance, not a multi-file patch or a new batch scheduler.

## Run it

Build first and inspect the schedule without calling a model:

```sh
zig build --release=small
python3 bench/ab_test.py --candidate explore --dry-run
python3 bench/ab_test.py --candidate explore --provider PROVIDER --model MODEL --repeats 3
```

The default remains four short tasks, which are the right place to size a
small latency effect with more repeats. `shipment-rules` is a medium,
many-file task where discovery across three packages should matter more.
`order-batch` is better used as a correctness and regression check than a
latency estimator, because its validation, rollback, retries, reporting,
persistence, and CLI work can drown out one saved discovery turn:

```sh
python3 bench/ab_test.py --candidate explore --tasks order-batch \
  --provider PROVIDER --model MODEL --repeats 3 --timeout 900
```

Runs are unsandboxed. `--base-url` and `--protocol` cover custom endpoints;
don't put credentials in the URL, because the runner records its arguments.

## Latency

`wall_seconds` is the comparative clock. It starts just before a sairen
process launches and stops when that process exits, so it includes startup,
exploration, provider waits, tools, and child agents. Artifact copying and
grading happen afterward.

`elapsed_seconds` is only descriptive runner time. When a provider returns
429 or DNS fails, sairen has exited (its own retries are off here); the runner invents the sleep, discarded
attempt, and retry fixture setup that elapsed time contains. A 75-second
quota wait can easily swamp a harness effect in three repeats. The report
therefore uses unretried attempts for paired medians and faster/slower
counts, while `attempt_seconds` preserves each attempt for diagnosis.
Model-request stats come from the last attempt, since a discarded attempt
doesn't describe the workspace that was graded.

The report gives median paired differences per task rather than pooling
seconds across tasks of very different sizes. Adjacent pairs and randomized
arm order reduce provider drift, but they can't remove it.

The timing breakdown uses request and tool traces from the graded attempt,
read after the clock stops. For each run it partitions wall time into
startup, root provider phases, planned retry wait, remaining harness gaps,
root tools, and final output and exit. Provider phases separate connection
setup, sending and response head; head to first SSE event; protocol
bookkeeping before first text, reasoning or tool content; generation
through the protocol finish event; and other attempt time such as error
bodies and draining the stream. Time to first content is also reported
across root requests and as a per-request median, because provider header
timing alone doesn't reliably identify prefill.

Child work stays nested inside root tools, so it isn't added to the
partition. The report separately gives total child provider work, time to
first content and generation, plus milliseconds when at least two direct
children were in provider requests and when at least two were active in a
request or tool. Three-way overlap counts once, and grandchildren don't
extend direct-sibling overlap. Failed provider and tool time are subsets,
not automatically wasted work. Parallel commands inside one script still
don't get separate intervals.

New runs need complete, consistent traces for a breakdown. Archived runs
without request traces keep the older root-tool and outside-tool split.
Medians are computed independently and need not add up, even though each
run's critical-path partition does.

## Token use

Each run sums provider-reported input and output over the graded attempt,
including child agents. Input already includes cache reads and writes;
output includes reported reasoning. These counts measure context and
generation, not a bill. Missing usage records, disabled tracing or a
request-count mismatch leave totals unknown, not zero. A missing field
excludes only that metric. The paired report gives coverage for each
metric among correct, unretried pairs. Token availability doesn't change
the correctness or timing gates.

Reprint a completed schedule without running a model or changing the
saved results. For older runs, keep the adjacent run directories so the
report can recover counts from their usage logs:

```sh
python3 bench/ab_test.py --report bench/results/RUN/results.json
```

## Correctness gate

Each run starts in an opaque temporary directory, so the prompt doesn't reveal
the task or arm and the other solution isn't nearby. After the clock stops,
the runner grades a copied workspace with checks held outside the fixture.
Every named check has to finish normally, sairen has to exit successfully, and
the project suite has to contain and pass tests. Grading uses isolated Python,
ignores inherited `PYTHON*` settings, times out hung processes, and rejects
checks that exit before their assertions finish.

The long task gets separate checks for baseline behavior, validation, reports,
idempotency, rollback, CLI persistence, and new regression tests. Those tests
must catch targeted mutations, so superficial tests won't satisfy the prompt.

Infrastructure failures don't erase correctness. The runner restarts HTTP
429s and sairen's `request failed:` transport exits — DNS included — from a
fresh fixture, with separate bounds; transport gets three restarts by
default, while auth, protocol, timeout, and model failures don't get
restarted. If transport failure persists past the bound, the run stays
failed because there's no model result to grade.

A pair counts toward the correctness gate when A and the candidate both pass
with complete request stats, even if the runner restarted one of them. The
pair is eligible for latency only when neither arm was retried, because a
restart breaks the adjacent timing conditions.

A speedup claim requires correct work for every scheduled pair and at least
one unretried latency pair for every task. Otherwise the runner exits
nonzero and labels timing as diagnostic. Excluding retried pairs is decided
before looking at their times, not chosen from pairs that happened to look
good. Small samples still describe only these runs.

```sh
python3 bench/ab_test.py --self-test  # stub agent; no model call
```

The self-test also grades a reference and a flawed solution for each quality
task and exercises the diff metrics, blind review and two-build comparison.

## Code quality

Passing checks doesn't show whether a change was a good one. Three additions
measure that without touching the correctness or timing gates.

**Diff metrics.** Every run records `diff` in `results.json` and saves its
unified diff as `changes.patch`. The report gives paired candidate-minus-A
medians, with lower and higher counts, for files changed, lines added and
removed, lines added to tests, files outside the task's `expected` globs, and
existing tests altered. They are under `summary.quality` and cover correct
pairs only, including retried ones, since a restart doesn't change the graded
diff. An altered test is an existing test, helper, class header or assignment
in a test file whose code changed or disappeared; new tests, comments and
formatting don't count. A changed test file that isn't Python counts once.
Smaller isn't always better: extra lines may be good tests, and a rename has to
alter tests. Tasks without `expected` leave unexpected files unknown. Archived
runs have no metrics, and their reports say so.

**Quality tasks.** `--tasks quality` runs four opt-in tasks, also available by
name:

- `quality-rename`: one caller builds the function's name, so searching for
  the old name misses it
- `quality-edge`: the obvious fix passes the visible tests and breaks bookings
  nested inside others
- `quality-reuse`: the project already has a helper for the hard part, and its
  README requires the shared format
- `quality-scope`: a small hotfix next to messy code; needless tidying passes
  every check and shows up only in the diff metrics

**Blind review.** Export the correct pairs of a completed schedule, have people
or a model you run yourself fill in `scores.json`, then read it back:

```sh
python3 bench/ab_test.py --review-export bench/results/RUN/results.json /tmp/review
python3 bench/ab_test.py --review-report /tmp/review-key.json /tmp/review/scores.json
```

Each numbered folder has the prompt, the original project, and the two diffs
as X and Y in random order. The mapping goes in `DIR-key.json` beside the
folder, so hand over only the folder. Pairs with identical diffs aren't
exported and count as ties. Pass several score files to average reviewers
within each pair before comparing. The report gives the median difference,
better, worse and tied counts, and how often X beat Y as a check for position
bias. It exits nonzero while pairs are unscored. Neither command calls a model.

## Comparing two builds

An edit to a shared prompt or tool description changes arm A too, so one
binary can't measure it. Keep a copy of each build and compare them:

```sh
cp zig-out/bin/sairen /tmp/sairen-before   # before the change
zig build --release=small
cp zig-out/bin/sairen /tmp/sairen-after
python3 bench/ab_test.py --sairen /tmp/sairen-before \
  --candidate-sairen /tmp/sairen-after --tasks quality --dry-run
```

Drop `--dry-run` to run the models. Copies matter because a rebuild during the
schedule would replace the binary being measured. Build both the same way. The
results record both paths and hashes. This can't be combined with another
`--candidate`, which would mix two changes. Both builds must write the stats
and usage files the runner reads; if an older one doesn't, its pairs are
blocked or its timings stay unknown.

## Browser actions

`zig build test-browser` runs three local workflows in parallel with direct
Chromium input. `zig build test-browser-ab` runs the same cases against
Playwright and checks a 1.3× median suite speedup, excluding navigation.
Both drivers use accelerated Chromium frames; pass `--paced` to the Python
benchmark for the normal display-paced control.
Run the timing gate on an idle host. See the [internal E2E package](../tests/sairen_e2e/README.md)
for dependencies, the trained selector policy and synthetic controls.

## Browser reads

`browser_ab.py` compares three ways of reading a page on the same tasks,
because the coding runner above has no browser to drive. The control,
`web_full`, is the earlier whole-page read with its prompt (`a` in results
from before goal reads became the default), and the extension's node
operations stay unreachable from it. `web_vector`, now the default, turns the page
into nodes inside the extension and ranks them against the goal the
model passes to `read`, while `web_decide` hands that shortlist to a
local decision model and keeps the part it picks. Both candidates also
get `changes`, and both get identical prompt wording, so a difference
between them is the selector.

The runner generates its own site — 150 invoices with identical Delete
buttons, a 240-product shop, and a long settings page — and drives a
headless Chrome with the real extension, installed under bubblewrap the
way `tests/browser.sh` does it. Pages render from what the site
recorded, so a model that reloads to check its work sees the work. A
task passes when the site recorded the right actions and no wrong ones,
and `eval` or `curl` in a trace fails it however the events look. The
decider only exists for its own arm; the others set `SAIREN_DECIDER=off`,
because an available decider would otherwise put `m.decide` in their prompts too.

```sh
python3 bench/browser_ab.py --probe      # drive the arms; call no model
python3 bench/browser_ab.py --repeats 3  # 27 runs by default
node tests/browser_tree.js               # labeled goals, no browser
```

The first clean run, three repeats on HEAD plus the web arms, passed
everything. Nodes didn't save a single model request — 34 in every arm,
partly because the control already greps its reads inside a script —
so what they bought was input and prefill: the vector arm was 1.5s
faster in median paired wall time and used about 24,000 fewer input
tokens a run. The decider narrowed the page a little further and still
lost all nine paired runs to plain search, by about half a second,
because its own latency and prompt cost more than the extra narrowing
saves when the shortlist is already short. That says nothing about
pages where lexical search can't separate the candidates, which is the
case worth building a task for next.

## Inbox recipients

`inbox_eval.py` measures whether an agent can pick the right agent to message,
and whether it bothers at all during a coding task. The runner plants fake
agents as real Unix datagram sockets with published JSON beside them, then
gives a real headless sairen one task and grades the datagrams that land. A
confident final answer doesn't count, and a fake peer answers coding-task
messages once, since a peer that never replies turns good coordination into a
long wait and an unfinished edit.

```sh
python3 bench/inbox_eval.py --old /tmp/sairen-before --dry-run
python3 bench/inbox_eval.py --old /tmp/sairen-before \
  --new zig-out/bin/sairen --thinking medium \
  --output bench/results/inbox-1
```

The 30 cases aren't a sample of real messaging. Controls cover what a flat
listing already showed, context cases need a branch, recent edits, timing or
a VFS layer, traps point that extra context at the wrong agent while the
detail is right, and proactive cases never mention the inbox. Read the groups
separately rather than quoting the pooled rate.

On 2026-12-31, three models at medium thinking ran every case on a clean HEAD
build and one with only the folder-grouped listing added, 180 runs in all. The
grouped list went 88/90 against 61/90, with 28 paired wins, one loss and 61
ties. Controls, traps and send-nothing cases didn't move at all, which is the
useful part of that number: the extra fields didn't mislead anyone there.
Context cases went from 9/33 to 33/33, mostly because the old arm usually
declined to guess rather than messaging the wrong agent (17 misses against 7
wrong recipients). Coding tasks moved less, 13/18 to 16/18, and both arms
already listed agents on their own when the user asked them to coordinate.
Median requests on correct sends stayed at three, while the listing grew by
about a quarter. That growth happens once per lookup, so it doesn't buy a turn
back by itself; what it buys is a decision the agent couldn't make before.

## Autoresearch: offline feature comparisons

After `zig build`, run from the root:

```sh
python3 bench/research_history.py /path/to/pre-history/sairen zig-out/bin/sairen
python3 bench/research_search.py zig-out/bin/sairen
python3 bench/research_confidence.py zig-out/bin/sairen
python3 bench/research_gates.py zig-out/bin/sairen
```

Only history requires an old binary. The others ablate policies on identical synthetic inputs, not live model sessions. The search oracle enumerates 36 points per landscape. Greedy is a simulated single-axis incumbent, not an old agent trace. Each policy gets at most 14 observations including baseline; stopping is replayed against its own fixed trace. Hit means the minimum sum was observed, coverage counts distinct true Pareto vectors, regret is excess sum over the optimum. The ten cases include two orderings of each of five landscapes, not independent random trials. The archive replay measures both mistaken deletions and extra survivors. Proxy cost counts examples, not wall time; the shifted case deliberately breaks proxy representativeness. Challenge selection uses separate held-out sorter inputs.
