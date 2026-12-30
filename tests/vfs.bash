#!/usr/bin/env bash
# Linux integration test; requires Bubblewrap with overlay support.
set -euo pipefail
cd "$(dirname "$0")/.."
export __cinnamon_exe=$(realpath -e -- "${1:-zig-out/bin/cinnamon}")
[[ -x $__cinnamon_exe ]]
source src/tools/workspace.bash
source src/tools/vfs.bash
suite=$(mktemp -d)
trap 'cd /; rm -rf -- "$suite"' EXIT
cp src/tools/workspace.bash "$suite/workspace"
cp src/tools/vfs.bash "$suite/vfs"
mkdir -p "$suite/project/sub dir"
cd "$suite/project"
git init -q
echo committed > tracked
git add tracked
git -c user.name=test -c user.email=test@example.org commit -qm base
echo dirty > tracked
echo ignored > .gitignore
echo deps > ignored
echo untracked > file
cd 'sub dir'
export original=$PWD
[[ $(__cinnamon_workspace auto "/proc/$$/exe" -c "cat ../tracked") == dirty ]]
run_child() {
  local name=$1 out layer status=0
  out=$(__cinnamon_workspace auto bash -ec '
    test "$PWD" = "$original"
    test "$(cat ../tracked)" = dirty
    test "$(cat ../ignored)" = deps
    test "$(cat ../file)" = untracked
    echo "$1" > "$original/../tracked"
    rm ../file
    echo new > created
    git add ../tracked
    exit "$2"
  ' child "$name" "$2") || status=$?
  [[ $status == "$2" && $out == *'kept VFS:'* ]]
  layer=${out#*VFS: }; layer=${layer%%;*}
  [[ $layer =~ ^/tmp/cinnamon-vfs\.[[:alnum:]]{10}$ ]]
  trap 'rm -rf -- "$layer"' EXIT
  m.vfs "$layer" bash -ec '
    test "$(cat tracked)" = "$1"
    test "$(git show :tracked)" = "$1"
    test ! -e file
    test "$(cat "sub dir/created")" = new
  ' review "$name"
  # A nested view reads the calling layer, not the host checkout.
  [[ $(m.vfs "$layer" bash -ec 'source "$1"; source "$2"; __cinnamon_workspace vfs cat tracked' nested "$suite/workspace" "$suite/vfs") == "$name" ]]
  rm -rf -- "$layer"
  trap - EXIT
}
run_child left 0 & left=$!
run_child right 7 & right=$!
wait "$left"
wait "$right"
[[ $(cat ../tracked) == dirty && $(git show :tracked) == committed && -f ../file && ! -e created ]]
cd "$suite"
[[ $(__cinnamon_workspace vfs pwd) == "$suite" ]]
