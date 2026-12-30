# Harness experiments

`ab_test.py` compares A, the default harness, with one candidate at a time.
It reports paired latency only for runs that produced correct work. A faster
partial solution doesn't win.

| Candidate | What changes from A |
|---|---|
| `b` | The earlier bundle: operation contracts, decision-oriented prompt, and richer edit failures |
| `explore` | A deterministic project snapshot of at most 6 KiB in the first request, with bounded listings, README checks, and source excerpts |
| `edit` | `m.replace`, which takes exact multiline old and new text in one heredoc |
| `verify` | `m.check`, which runs the conventional Zig, Rust, Go, or Python unittest suite from the original directory |

The named candidates don't combine. Exploration runs no project commands and
labels the snapshot as untrusted data; links, binaries, hidden paths, and
secret-looking files stay out. Multiline edits still require one exact match,
while `m.check` doesn't execute commands copied from a README.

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

`wall_seconds` is the comparative clock. It starts just before an mcode
process launches and stops when that process exits, so it includes startup,
exploration, provider waits, tools, and child agents. Artifact copying and
grading happen afterward.

`elapsed_seconds` is only descriptive runner time. When a provider returns
429 or DNS fails, mcode has exited (its own retries are off here); the runner invents the sleep, discarded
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
Every named check has to finish normally, mcode has to exit successfully, and
the project suite has to contain and pass tests. Grading uses isolated Python,
ignores inherited `PYTHON*` settings, times out hung processes, and rejects
checks that exit before their assertions finish.

The long task gets separate checks for baseline behavior, validation, reports,
idempotency, rollback, CLI persistence, and new regression tests. Those tests
must catch targeted mutations, so superficial tests won't satisfy the prompt.

Infrastructure failures don't erase correctness. The runner restarts HTTP
429s and mcode's `request failed:` transport exits — DNS included — from a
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

## Browser reads

`browser_ab.py` compares three ways of reading a page on the same tasks,
because the coding runner above has no browser to drive. The control,
`a`, is today's whole-page read with today's prompt, and the extension's
node operations stay unreachable from it. `web_vector` turns the page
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
decider only exists for its own arm; the others point `LAYA_API_BASE`
at a dead port, because a running decider would otherwise put
`m.decide` in their prompts too.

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
