#!/usr/bin/env bash
# Linux integration test; requires a built cinnamon and Bubblewrap with overlay support.
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd -P)
__cinnamon_exe=$(realpath -e -- "${1:-$repo/zig-out/bin/cinnamon}")
[[ -x $__cinnamon_exe ]]
source "$repo/src/tools/workspace.bash"
source "$repo/src/tools/vfs.bash"
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_PREFIX CINNAMON_VFS_ID
suite=$(mktemp -d /tmp/cinnamon-registry.XXXXXXXXXX)
owned= fake=
cleanup() {
  if [[ -n $owned ]]; then m.vfs destroy "$owned" || :; fi
  cd /
  if [[ -n $fake ]]; then rm -rf -- "$fake"; fi
  rm -rf -- "$suite"
}
trap cleanup EXIT
refuse() {
  if m.vfs "$@" >/dev/null 2>&1; then
    echo "unexpected success: m.vfs $*" >&2
    exit 1
  fi
}
export CINNAMON_AGENT_ID="registry-test-$$"
root="$suite/project with spaces"
mkdir -p "$root/sub dir"
cd "$root"
git init -q
echo original > tracked
echo keep > victim
cd 'sub dir'
id=$(m.vfs create)
[[ $id =~ ^[a-zA-Z0-9]{10}$ ]]
owned=$id
layer=/tmp/cinnamon-vfs.$id
[[ -d $layer && -O $layer && ! -L $layer ]]
creator=$CINNAMON_AGENT_ID
export CINNAMON_AGENT_ID="reviewer-$$"
info=$(m.vfs inspect "$id")
[[ $info == *"$id"* && $info == *"$root"* && $info == *"$creator"* ]]
row=$(m.vfs list | grep -F -- "$id")
[[ $row == *"$root"* && $row == *"$creator"* ]]

# Try destruction synchronously inside the live mount, without a sleep race.
m.vfs run "$id" bash -euc '
  [[ $PWD == "$1" && $CINNAMON_VFS_ID == "$2" && $(cat tracked) == original ]]
  echo edited > tracked
  rm victim
  echo new > created
  __cinnamon_exe=$3
  source "$4/src/tools/workspace.bash"
  source "$4/src/tools/vfs.bash"
  if m.vfs destroy "$2" >/dev/null 2>&1; then exit 1; fi
  if m.vfs run "$2" true >/dev/null 2>&1; then exit 1; fi
  child=$(m.vfs create)
  trap "m.vfs destroy $child" EXIT
  info=$(m.vfs inspect "$child")
  [[ $info == *"\"parent\": \"$2\""* ]]
  [[ $(m.vfs run "$child" cat tracked) == edited ]]
' edit "$root" "$id" "$__cinnamon_exe" "$repo"
m.vfs "$id" bash -euc '
  [[ $PWD == "$1" && $CINNAMON_VFS_ID == "$2" ]]
  [[ $(cat tracked) == edited && ! -e victim && $(cat created) == new ]]
' review "$root" "$id"
[[ $(cat ../tracked) == original && $(cat ../victim) == keep && ! -e ../created ]]

# A matching directory name alone must not authorize deletion.
fake=$(mktemp -d /tmp/cinnamon-vfs.XXXXXXXXXX)
touch "$fake/sentinel"
for bad in "../$id" "${fake##*.}"; do
  refuse inspect "$bad"
  refuse run "$bad" true
  refuse destroy "$bad"
done
[[ -f $fake/sentinel ]]
m.vfs destroy "$id"
owned=
[[ ! -e $layer ]]
refuse inspect "$id"
refuse destroy "$id"
listing=$(m.vfs list)
[[ $listing != *"$id"* ]]

# Outside Git, creation uses the current directory.
cd "$suite"
id=$(m.vfs create)
[[ $id =~ ^[a-zA-Z0-9]{10}$ ]]
owned=$id
[[ $(m.vfs run "$id" pwd) == "$suite" ]]
m.vfs destroy "$id"
owned=
