# Model picker radar

`/model` shows [Artificial Analysis](https://artificialanalysis.ai/) percentiles
for the highlighted release when space and all four results are available.
The initial snapshot comes from the [public leaderboard](https://artificialanalysis.ai/leaderboards/models).
The picker reads embedded data, never calls an API, and needs no credentials.
The chart is an SVG: real pixels in Kitty and Ghostty, half-blocks elsewhere.

Clockwise from the top: Intelligence Index, output tokens per second, low
Intelligence Index cost per task, and low time to first token. Higher ranks
are better; 100 is best among complete releases, 0 is last, and ties share
the midpoint. These are not raw scores or provider-specific measurements.
If multiple configurations share a slug, all values come from the complete
configuration with the highest intelligence, not the selected thinking setting.

## Refresh

Check [API usage and redistribution terms](https://artificialanalysis.ai/data-api/docs#attribution)
before publishing. Without a key, the workflow reads the public leaderboard.
To prefer the documented free API, set the repository Actions secret `AA_API_KEY`.
If a configured key fails, the job fails rather than silently switching sources.
Allow the workflow to push to the default branch. **Refresh model radar** runs Mondays at 05:17 UTC
or manually under Actions. It commits `src/ui/model_radar.tsv` only on changes.
Rebuild to pick up a new snapshot.

Locally, run `zig run scripts/model_radar.zig` (optionally with `AA_API_KEY` set).
`zig test scripts/model_radar.zig` tests the refresh without credentials.
