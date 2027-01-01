#!/usr/bin/env bash
# Manages the orphan branch that stores the live docs site at / and active PR
# previews at /pr/<number>/ so GitHub Pages can serve both from one artifact.
set -euo pipefail

BRANCH=${SITE_STORE_BRANCH:-docs-previews}
REMOTE=${SITE_STORE_REMOTE:-origin}
MAX_MB=${SITE_STORE_MAX_MB:-100}

die() {
  echo "site-store: $*" >&2
  exit 1
}

check_pr() {
  local pr=$1
  [[ $pr =~ ^[1-9][0-9]*$ ]] || die "invalid PR number: $pr"
}

check_build() {
  local dir=$1
  local kind=$2
  [[ -d $dir ]] || die "build directory not found: $dir"
  [[ -f $dir/index.html ]] || die "missing index.html in $dir"
  if [[ -n $(find "$dir" -type l -print -quit) ]]; then
    die "refusing symlinks in $dir"
  fi
  if [[ -n $(find "$dir" ! -type f ! -type d -print -quit) ]]; then
    die "refusing special files in $dir"
  fi
  if [[ $kind == prod && -e $dir/pr ]]; then
    die "production build must not contain a top-level pr/ directory"
  fi
  if [[ $kind == preview ]]; then
    local size_mb
    size_mb=$(du -sm "$dir" | cut -f1)
    (( size_mb <= MAX_MB )) || die "preview build is ${size_mb} MiB (limit ${MAX_MB} MiB)"
  fi
}

fetch_branch() {
  if git fetch -q "$REMOTE" "refs/heads/$BRANCH" 2>/dev/null; then
    git rev-parse FETCH_HEAD
  fi
}

extract_branch() {
  local sha=$1
  local dest=$2
  mkdir -p "$dest"
  if [[ -n $sha ]]; then
    git archive "$sha" | tar -x -C "$dest"
  fi
}

commit_and_push() {
  local out=$1
  local old_sha=$2
  local msg=$3
  local no_push=$4
  local tmp=$5
  local git_dir idx tree commit old_tree

  git_dir=$(git rev-parse --absolute-git-dir)
  idx="$tmp/index"
  (
    cd "$out"
    GIT_DIR="$git_dir" GIT_WORK_TREE="$out" GIT_INDEX_FILE="$idx" git read-tree --empty
    GIT_DIR="$git_dir" GIT_WORK_TREE="$out" GIT_INDEX_FILE="$idx" git add -Af -- .
  )
  tree=$(GIT_INDEX_FILE="$idx" git write-tree)

  if [[ -n $old_sha ]]; then
    old_tree=$(git rev-parse "$old_sha^{tree}")
    if [[ $tree == "$old_tree" ]]; then
      echo "site-store: no changes to push"
      return 0
    fi
  fi

  if [[ $no_push == true ]]; then
    echo "site-store: skipped push (--no-push)"
    return 0
  fi

  commit=$(
    git -c user.name='github-actions[bot]' \
        -c user.email='41898282+github-actions[bot]@users.noreply.github.com' \
        commit-tree "$tree" -m "$msg"
  )
  if [[ -n $old_sha ]]; then
    git push --force-with-lease="refs/heads/$BRANCH:$old_sha" "$REMOTE" "$commit:refs/heads/$BRANCH"
  else
    git push "$REMOTE" "$commit:refs/heads/$BRANCH"
  fi
}

set_output() {
  if [[ -n ${GITHUB_OUTPUT:-} ]]; then
    echo "$1=$2" >> "$GITHUB_OUTPUT"
  fi
}

prepare_out() {
  local out=$1
  rm -rf "$out"
  mkdir -p "$out"
}

cmd=${1:-}
shift || true

case $cmd in
  has-prod)
    old_sha=$(fetch_branch)
    [[ -n $old_sha ]] && git cat-file -e "$old_sha:index.html"
    ;;
  has-preview)
    pr=${1:-}
    check_pr "$pr"
    old_sha=$(fetch_branch)
    [[ -n $old_sha ]] && git cat-file -e "$old_sha:pr/$pr/index.html"
    ;;
  publish-prod)
    [[ $# -ge 2 ]] || die "usage: publish-prod <build-dir> <out-dir> [--no-push]"
    build=$1
    out=$2
    no_push=false
    [[ ${3:-} == --no-push ]] && no_push=true
    check_build "$build" prod
    tmp=$(mktemp -d)
    trap 'rm -rf "$tmp"' EXIT
    old_sha=$(fetch_branch)
    extract_branch "$old_sha" "$tmp/existing"
    prepare_out "$out"
    cp -R "$build/." "$out/"
    if [[ -d $tmp/existing/pr ]]; then
      cp -R "$tmp/existing/pr" "$out/pr"
    fi
    touch "$out/.nojekyll"
    commit_and_push "$out" "$old_sha" "Publish production docs" "$no_push" "$tmp"
    ;;
  publish-preview)
    [[ $# -ge 3 ]] || die "usage: publish-preview <pr-number> <build-dir> <out-dir> [--no-push]"
    pr=$1
    build=$2
    out=$3
    no_push=false
    [[ ${4:-} == --no-push ]] && no_push=true
    check_pr "$pr"
    check_build "$build" preview
    tmp=$(mktemp -d)
    trap 'rm -rf "$tmp"' EXIT
    old_sha=$(fetch_branch)
    extract_branch "$old_sha" "$tmp/existing"
    [[ -f $tmp/existing/index.html ]] || die "no production site on $BRANCH yet; run publish-prod first"
    prepare_out "$out"
    cp -R "$tmp/existing/." "$out/"
    rm -rf "$out/pr/$pr"
    mkdir -p "$out/pr/$pr"
    cp -R "$build/." "$out/pr/$pr/"
    touch "$out/.nojekyll"
    commit_and_push "$out" "$old_sha" "Publish docs preview for PR #$pr" "$no_push" "$tmp"
    ;;
  remove-preview)
    [[ $# -ge 2 ]] || die "usage: remove-preview <pr-number> <out-dir> [--no-push]"
    pr=$1
    out=$2
    no_push=false
    [[ ${3:-} == --no-push ]] && no_push=true
    check_pr "$pr"
    tmp=$(mktemp -d)
    trap 'rm -rf "$tmp"' EXIT
    old_sha=$(fetch_branch)
    extract_branch "$old_sha" "$tmp/existing"
    if [[ ! -d $tmp/existing/pr/$pr ]]; then
      set_output changed false
      echo "site-store: no preview for PR #$pr"
      exit 0
    fi
    prepare_out "$out"
    cp -R "$tmp/existing/." "$out/"
    rm -rf "$out/pr/$pr"
    rmdir "$out/pr" 2>/dev/null || true
    touch "$out/.nojekyll"
    commit_and_push "$out" "$old_sha" "Remove docs preview for PR #$pr" "$no_push" "$tmp"
    set_output changed true
    ;;
  *)
    die "usage: $0 {has-prod|has-preview|publish-prod|publish-preview|remove-preview} ..."
    ;;
esac
