#!/usr/bin/env bash
# Linux integration test; requires a built cinnamon and Bubblewrap with overlay support.
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd -P)
__cinnamon_exe=$(realpath -e -- "${1:-$repo/zig-out/bin/cinnamon}")
[[ -x $__cinnamon_exe ]]
source "$repo/src/tools/workspace.bash"
source "$repo/src/tools/vfs.bash"
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_PREFIX CINNAMON_VFS_ID
export CINNAMON_AGENT_ID="diff-test-$$"
suite=$(mktemp -d /tmp/cinnamon-diff.XXXXXXXXXX)
owned=
cleanup() {
  if [[ -n $owned ]]; then m.vfs destroy "$owned" || :; fi
  cd /
  rm -rf -- "$suite"
}
trap cleanup EXIT
create() {
  id=$(m.vfs create "$@")
  [[ $id =~ ^[a-zA-Z0-9]{10}$ ]]
  owned=$id
}
discard() { m.vfs destroy "$owned"; owned=; }
unchanged() {
  local out
  out=$(m.vfs diff "$id")
  [[ -z $out ]]
  out=$(m.vfs diff "$id" -p)
  [[ -z $out ]]
}

root="$suite/project with spaces"
mkdir -p "$root/sub dir" "$root/deps" "$suite/plain"
cd "$root"
git init -q
echo deps/ > .gitignore
echo dependency > deps/lib
echo staged > tracked
git add tracked .gitignore
echo dirty > tracked
echo untracked > victim
cd 'sub dir'
create --snapshot
echo parent > ../tracked
rm ../victim
echo later > ../new
unchanged

# Probe the lock synchronously, then leave edits behind despite a failed command.
status=0
m.vfs run "$id" bash -euc '
  [[ $PWD == "$1" && $(cat tracked) == dirty && $(cat deps/lib) == dependency ]]
  [[ $(cat victim) == untracked && ! -e new ]]
  __cinnamon_exe=$2
  source "$3/src/tools/workspace.bash"
  source "$3/src/tools/vfs.bash"
  if m.vfs diff "$4" >/dev/null 2>&1; then exit 1; fi
  echo edited > tracked
  git add tracked
  rm victim
  echo added > "sub dir/file"
  exit 7
' edit "$root" "$__cinnamon_exe" "$repo" "$id" || status=$?
[[ $status == 7 ]]
out=$(m.vfs diff "$id")
[[ $(LC_ALL=C sort <<<"$out") == $'A\tsub dir/file\nD\tvictim\nM\ttracked' ]]
patch=$(m.vfs diff "$id" -p)
[[ $patch == *-dirty* && $patch == *+edited* && $patch == *-untracked* ]]
[[ $patch == *'sub dir/file'* && $patch == *+added* && $patch != *'.git/'* ]]
[[ $(cat ../tracked) == parent && $(git show :tracked) == staged && ! -e file ]]
discard

# A live layer compares its override against the latest host contents.
create
m.vfs run "$id" bash -ec 'echo override > tracked'
echo latest > ../tracked
patch=$(m.vfs diff "$id" -p)
[[ $patch == *-latest* && $patch == *+override* ]]
discard

cd "$suite/plain"
echo before > local
create --snapshot
echo after > local
m.vfs run "$id" bash -euc '[[ $PWD == "$1" && $(cat local) == before ]]; rm local' plain "$PWD"
out=$(m.vfs diff "$id")
[[ $out == $'D\tlocal' && $(cat local) == after ]]
discard

# The agent launcher must use the same frozen lower directory on review.
out=$(__cinnamon_workspace snapshot bash -ec 'echo child > local')
layer=${out#*VFS: }; layer=${layer%%;*}
[[ $layer =~ ^/tmp/cinnamon-vfs\.[a-zA-Z0-9]{10}$ ]]
owned=${layer##*.}
echo later > local
patch=$(m.vfs diff "$owned" -p)
[[ $patch == *-after* && $patch == *+child* && $patch != *-later* ]]
discard

# Sparse files still count toward the preflight limit, without using that space.
truncate -s 513M big
if id=$(m.vfs create --snapshot 2>"$suite/error"); then owned=$id; exit 1; fi
grep -q '512 MiB' "$suite/error"
[[ $(cat local) == later ]]
