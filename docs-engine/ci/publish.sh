#!/usr/bin/env bash
# Open the docs pull request, or add to the one that is open, then record the
# commits as handled in refs/docs-sync/main.
# Usage: publish.sh PATCH BODY HEAD_SHA [META_JSON]   (needs git push access and GH_TOKEN)
set -euo pipefail
patch=$1 body=$2 head=$3 meta=${4:-}
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
marker=refs/docs-sync/main

if [[ -s $patch ]]; then
  title="Update docs for recent source changes" reviewers=()
  if [[ -n $meta && -f $meta ]]; then
    title=$(jq -r --arg t "$title" '(.title // "") | if . == "" then $t else gsub("[\n\r]"; " ") end' "$meta")
    mapfile -t reviewers < <(jq -r '.reviewers[]? | strings | select(test("^[A-Za-z0-9](-?[A-Za-z0-9]){0,38}$"))' "$meta")
  fi
  open=$(gh pr list --base main --head "$branch" --state open --json number --jq '.[0].number // empty')
  if [[ -n $open ]]; then
    # The agent worked on this branch merged with main, so rebuild the same tree.
    git fetch -q origin "$branch"
    git checkout -q --detach FETCH_HEAD
    git merge -q --no-edit "$head"
  fi
  apply_docs_patch "$patch"
  git commit -qm "$title"
  if [[ -n $open ]]; then
    git push origin "HEAD:refs/heads/$branch"
    gh pr comment "$open" --body-file "$body"
  else
    git push --force origin "HEAD:refs/heads/$branch"
    if ! url=$(gh pr create --base main --head "$branch" --title "$title" --body-file "$body"); then
      git push origin --delete "$branch"
      echo "::error::Could not open the pull request. Turn on Settings > Actions > General > Allow GitHub Actions to create and approve pull requests"
      exit 1
    fi
    for login in "${reviewers[@]}"; do
      gh pr edit "$url" --add-reviewer "$login" >/dev/null 2>&1 || echo "::notice::Could not request a review from $login"
    done
  fi
fi
# Only now are these commits handled; any failure above leaves them for the next run.
git push --force origin "$head:$marker"
