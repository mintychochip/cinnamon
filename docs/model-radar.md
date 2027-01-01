# Model picker radar

`/model` shows [Artificial Analysis](https://artificialanalysis.ai/) percentiles
for the highlighted release when space and all four results are available.
The initial snapshot comes from the [public leaderboard](https://artificialanalysis.ai/leaderboards/models).
The radar reads an embedded snapshot and needs no API key or network
access. The picker can still contact providers to list models. The chart
uses pixels when terminal graphics are enabled and half-blocks otherwise.

If the chart is missing, try enlarging the terminal. The picker matches
only the part of the model ID after the last `/`, ignoring case and treating
dots as hyphens. Other suffixes must match the snapshot exactly; a provider
alias may have no entry.

Clockwise from the top: Intelligence Index, output tokens per second, low
Intelligence Index cost per task, and low time to first token. Higher ranks
are better; 100 is best among complete releases, 0 is last, and ties share
the midpoint. These are not raw scores or provider-specific measurements.
If multiple configurations share a slug, all values come from the complete
configuration with the highest intelligence, not the selected thinking setting.
Ties here favor higher throughput, then lower cost, then lower latency.

## Refresh

Check [API usage and redistribution terms](https://artificialanalysis.ai/data-api/docs#attribution)
before publishing. Without a key, the workflow reads the public leaderboard.
To use the free API instead, set the repository Actions secret `AA_API_KEY`.
If a configured key fails, the job fails rather than silently switching sources.
Allow the workflow to push to the default branch. **Refresh model radar** runs Mondays at 05:17 UTC
or manually under Actions. It commits `src/ui/model_radar.tsv` only on changes.

From the repository root:

    zig test scripts/model_radar.zig   # offline checks with sample data
    zig run scripts/model_radar.zig    # fetch and replace src/ui/model_radar.tsv
    zig build                          # embed the new snapshot

The local refresh uses the same source selection: set `AA_API_KEY` in the
shell for the API, or leave it unset for the leaderboard. It refuses to
replace the file if fewer than ten complete releases remain after filtering.
