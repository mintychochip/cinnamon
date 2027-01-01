# Shared by publish.sh and revise.sh.
branch=docs/auto-update

git config user.name 'github-actions[bot]'
git config user.email '41898282+github-actions[bot]@users.noreply.github.com'

# Apply a patch made by the job that ran the agent. That job is not trusted, so
# check every path here. Keep this in step with ALLOWED_PATH_RE in autopilot.py.
apply_docs_patch() {
  git apply --index "$1"
  if git diff --cached --name-only | grep -vE '^(docs/content/docs/([a-z0-9][a-z0-9-]*\.mdx|meta\.json)|docs/lib/generated-commands\.ts|docs-engine/(docs\.json|preferences\.md))$'; then
    echo "::error::The change touches files outside the docs allowlist"; return 1
  fi
  if git diff --cached --summary | grep -E 'mode (change|120000)|create mode 100755'; then
    echo "::error::The change alters file modes or adds a link"; return 1
  fi
}
