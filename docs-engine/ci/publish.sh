#!/usr/bin/env bash
# Commit docs.patch on a branch and open the pull request.
# Usage: publish.sh PATCH BODY HEAD_SHA   (needs git push access and GH_TOKEN)
set -euo pipefail
patch=$1 body=$2 head=$3
branch=docs/auto-update marker=refs/docs-sync/main

if [[ -s $patch ]]; then
  git apply --index "$patch"
  # The patch comes from the job that ran the model, so check what it touches here.
  if git diff --cached --name-only | grep -vE '^(docs/(content|lib)/|docs-engine/docs\.json$)'; then
    echo "::error::The update touches files outside the docs"; exit 1
  fi
  git config user.name 'github-actions[bot]'
  git config user.email '41898282+github-actions[bot]@users.noreply.github.com'
  git commit -qm 'Update docs for recent source changes'
  git push --force origin "HEAD:refs/heads/$branch"
  if ! gh pr create --base main --head "$branch" --title 'Update docs for recent source changes' --body-file "$body"; then
    git push origin --delete "$branch"
    echo "::error::Could not open the pull request. Turn on Settings > Actions > General > Allow GitHub Actions to create and approve pull requests"
    exit 1
  fi
fi
# Only now are these commits handled; any failure above leaves them for the next run.
git push --force origin "$head:$marker"
