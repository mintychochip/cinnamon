#!/usr/bin/env bash
# Push a revision to the open docs pull request and reply.
# Usage: revise.sh PATCH REPLY PR_NUMBER   (needs git push access and GH_TOKEN)
set -euo pipefail
patch=$1 reply=$2 pr=$3
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

if [[ -s $patch ]]; then
  apply_docs_patch "$patch"
  git commit -qm 'Revise docs from review feedback'
  if ! git push origin "HEAD:refs/heads/$branch"; then
    # An update landed on the branch meanwhile. Keep both, or fail on a conflict.
    git pull -q --rebase origin "$branch"
    git push origin "HEAD:refs/heads/$branch"
  fi
fi
[[ ! -s $reply ]] || gh pr comment "$pr" --body-file "$reply"
