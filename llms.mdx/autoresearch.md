# Run performance experiments (/autoresearch)

Use `/autoresearch` to improve something you can measure, such as speed, memory use, or accuracy. Sairen measures the starting point, tries one idea at a time, and keeps a record of every result.

## Start a run [#start-a-run]

Say what to improve and what must not break:

```text
/autoresearch make the parser benchmark faster without breaking the tests
```

Include a target or a limit if you have one. Without either, Sairen keeps experimenting until you pause it, and every turn uses tokens.

- `/autoresearch pause` stops for now, and `/autoresearch resume` continues.
- `/autoresearch clear` ends the run.

In a Git project, the work happens on an `autoresearch/` branch in its own worktree, so your checkout stays as it is. See [`/autoresearch`](./slash-commands.mdx#autoresearch) for how it keeps and compares versions.

## Read the results [#read-the-results]

Two files in that worktree hold the record:

- `autoresearch.md` describes each idea and what happened, including failures.
- `autoresearch.metrics` holds the measurements.

Sairen compares the measurements with `m.tradeoff`, a helper it runs in its own scripts. You can ask it to run any of these:

| Command | Shows |
| --- | --- |
| `m.tradeoff --charts autoresearch.metrics` | Which versions to keep, with charts |
| `m.tradeoff --history autoresearch.metrics` | Every trial in order, with its idea and outcome |
| `m.tradeoff --search autoresearch.metrics` | What to try next, as JSON |

## Search a fixed set of options [#search-a-fixed-set-of-options]

When there is a known list of settings to try, Sairen can work through the combinations instead of inventing ideas. Here is a log with two settings and six combinations:

```text
metric latency lower ms
metric memory lower MB max=128
baseline 100±2 40
#axis worker cold warm
#axis batch one four eight
#point baseline 0
#policy surrogate
#budget 5
```

Each `#axis` line names a setting and its values. `#point` records which combination a trial used, numbered from 0 with the last setting changing fastest. A search can have up to 12 settings and 4,096 combinations.

`#policy` decides the order:

- `grid` tries combinations in order. This is the default.
- `population` mixes and varies the best versions so far.
- `surrogate` favors combinations similar to ones that did well, and some that are unexplored.

None of them guarantees the best possible result unless every combination is measured.

### When the search stops [#when-the-search-stops]

The `status` in the `--search` output says where things stand:

| Status | Meaning |
| --- | --- |
| `SEARCH` | There is another combination to try, given in `next_id` and `config` |
| `PENDING` | A trial still needs its measurement or its outcome |
| `EXHAUSTED` | Every combination was tried |
| `BUDGET` | The `#budget` was reached. The baseline and failed trials count, and the most allowed is 128 |
| `PLATEAU` | The last `#patience` trials brought no improvement |
| `SCREENED` | Quick scoring is finished, and the chosen trials are done |
| `ARCHIVE` | No settings were listed, so there is nothing to search |

## Guard against false wins [#guard-against-false-wins]

A version can score well and still be worse in ways the numbers miss. These lines in `autoresearch.metrics` help:

- **Limits:** `max=128` on a metric rules out any version above it. `min=` works the same way.
- **Required checks:** `#require unicode Test non-ASCII inputs` names a check every version must pass, and `#challenge trial-a unicode pass` records the result. A version with a missing or failed check is left out of `validated`, the list to choose from.
- **Repeated measurements:** `#sample trial-a 98 41` records one repeat, with a value for each metric. Give every version at least three, measured under the same conditions in the same order.

The `gates.blind_spots` field warns about gaps, such as having only one metric or no required checks. Sairen can't tell whether a recorded result is true, so look at the checks yourself before you rely on a winner.

## Lines that record a trial [#lines-that-record-a-trial]

Sairen writes these for you. They are useful when you read a log or continue someone else's:

| Line | Meaning |
| --- | --- |
| `#trial exp3 exp1,exp2 combine both changes` | `exp3` is starting, based on `exp1` and `exp2` |
| `exp3 92±2 41` | Its measurements |
| `#result exp3 kept` | The decision after measuring: `kept`, `frontier`, or `dropped` |
| `#result exp4 failed tests broke` | The trial failed before it was measured, and why |

`frontier` means better on one metric and worse on another, so it's saved as an alternative.