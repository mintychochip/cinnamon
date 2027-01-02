# Model radar charts (/model-picker-radar)

<a id="model-picker-radar" className="command-anchor" />

`/model` displays [Artificial Analysis](https://artificialanalysis.ai/) percentile radar charts for the highlighted release whenever terminal space and all four metrics are available.

The initial snapshot comes from the [public leaderboard](https://artificialanalysis.ai/leaderboards/models). Because the chart reads an embedded snapshot, it requires no API key or network access (though the picker may still contact providers to list available models). It renders with pixels when terminal graphics are enabled and half-blocks otherwise.

## Axes and scoring [#axes-and-scoring]

Clockwise from the top, the four axes are:

| Position | Metric | Direction |
| --- | --- | --- |
| Top (12 o'clock) | Intelligence Index | Higher is better |
| Right (3 o'clock) | Output tokens per second | Higher is better |
| Bottom (6 o'clock) | Low Intelligence Index cost per task | Lower cost ranks higher |
| Left (9 o'clock) | Low time to first token | Lower latency ranks higher |

Each value is a percentile rank among complete releases — `100` is best, `0` is last, and ties share the midpoint. These are **not** raw scores or provider-specific measurements.

When multiple configurations share a slug, all four values come from the single complete configuration with the highest intelligence (not the currently selected thinking setting). Ties break by higher throughput, then lower cost, then lower latency.

## Matching and display [#matching-and-display]

If the chart does not appear, try enlarging the terminal. To match a model ID to the snapshot, the picker uses only the segment after the last `/`, ignores case, and replaces dots with hyphens. All other suffixes must match the snapshot exactly, so provider-specific aliases may have no entry.

## Refresh [#refresh]

Check [API usage and redistribution terms](https://artificialanalysis.ai/data-api/docs#attribution) before publishing refreshed data.

In GitHub Actions, the **Refresh model radar** workflow runs Mondays at 05:17 UTC or manually under Actions, and commits `src/ui/model_radar.tsv` only when it changes (ensure the workflow has permission to push to the default branch).

- Without a secret, the workflow reads the public leaderboard.
- To use the free API instead, set the repository Actions secret `AA_API_KEY`.
- If a configured key fails, the job fails rather than silently switching sources.

To refresh the snapshot locally from the repository root:

```bash
zig test scripts/model_radar.zig   # offline checks with sample data
zig run scripts/model_radar.zig    # fetch and replace src/ui/model_radar.tsv
zig build                          # embed the new snapshot
```

The local script uses the same source selection: export `AA_API_KEY` to query the API, or leave it unset for the public leaderboard. It refuses to overwrite `src/ui/model_radar.tsv` if fewer than ten complete releases remain after filtering.