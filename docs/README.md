# Docs site

## Change the look

Edit [`theme.json`](theme.json). There's no CSS to write, and editors that read
JSON schemas complete the settings. Run `npm --prefix docs run dev` to see
changes as you save.

| Setting | What it does |
| --- | --- |
| `name` | Site name beside the logo and in page titles |
| `preset` | Starting palette: `tide`, `ember`, `moss`, `iris`, `rose` or `mono` |
| `colors` | Your own `primary`, `dark`, `backgroundLight` and `backgroundDark`, as hex |
| `fonts` | `heading`, `body` and `code`: `system`, `serif`, `rounded`, `mono`, a font name, or `{ "family", "source" }` for a font file |
| `corners` | `none`, `small`, `medium` or `large` |
| `width` | Reading column: `narrow`, `normal` or `wide` |
| `appearance` | `default` is `system`, `light` or `dark`; `toggle: false` hides the switch |
| `logo` | One image, or `{ "light", "dark" }` |
| `favicon` | Image for the browser tab; otherwise the built-in mark in your color |
| `links` | Extra sidebar links, each with `text` and `url` |

Put images and fonts in `public/` and refer to them from `/`, as in `/logo.svg`.

One brand color is enough:

```json
{
  "$schema": "./theme.schema.json",
  "name": "Acme",
  "colors": { "primary": "#e4572e" },
  "fonts": { "heading": "serif" },
  "corners": "large"
}
```

An accent that would be hard to read is darkened or lightened just enough to
reach 4.5:1 contrast. A misspelled setting or bad value stops the build with a
message naming it.

`npm --prefix docs run test:theme` checks the presets and validation.

## Pull request previews

Pull requests that change docs paths are built by
[`.github/workflows/docs-preview.yml`](../.github/workflows/docs-preview.yml)
with `NEXT_PUBLIC_BASE_PATH=/sairen/pr/<number>` and no write permissions.
[`.github/workflows/docs-preview-deploy.yml`](../.github/workflows/docs-preview-deploy.yml)
runs on `main`, checks the pull request via the GitHub API, adds the static
output to the single-commit `docs-previews` branch, redeploys GitHub Pages,
and posts one comment that updates on push and marks itself removed when the
PR closes.

[`.github/workflows/docs.yml`](../.github/workflows/docs.yml) uses the same
[`scripts/site-store.sh`](scripts/site-store.sh) helper so production deploys
keep active previews under `/pr/<number>/`.

External fork pull requests still run the build and checks, but skip
deploying because GitHub Pages serves previews on the same origin as
production.
