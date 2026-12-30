#!/usr/bin/env bash
# Linux integration test; requires git, Python 3 and Bubblewrap with overlay.
set -euo pipefail
cd "$(dirname "$0")/.."
__cinnamon_exe=$(realpath -e -- "${1:-zig-out/bin/cinnamon}")
source src/tools/vfs.bash
source src/tools/workspace.bash
source src/tools/delegate.bash
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_PREFIX CINNAMON_VFS_ID
suite=$(mktemp -d /tmp/cinnamon-source.XXXXXXXXXX)
id=
cleanup() {
  if [[ $id ]]; then m.vfs destroy "$id" || :; fi
  cd /
  chmod -R u+rwX "$suite"
  rm -rf -- "$suite"
}
trap cleanup EXIT
cd "$suite"
reject() {
  if "$@" >out 2>err; then echo "unexpected success: $*" >&2; exit 1; fi
}
reject m.vfs create --source
grep -q 'Git working tree' err
reject __cinnamon_workspace source true
mkdir 'my project' outside
echo private > outside/secret
cd 'my project'
git init -q
mkdir 'sub dir' old .zig-cache
echo staged > tracked
touch gone old/secret .zig-cache/keep
git add .
echo dirty > tracked
chmod 751 tracked
rm gone old/secret
rmdir old
ln -s ../outside old
ln -s nowhere dangling
printf 'ignored/\n' > .gitignore
mkdir ignored
truncate -s 600M ignored/blob .zig-cache/huge
odd=$'sub dir/--file\nname'
echo fresh > "$odd"
git init -q nested
mkdir locked
touch locked/file
chmod 555 locked
reject m.vfs create --snapshot
grep -q '512 MiB' err
id=$(cd 'sub dir'; m.vfs create --source)
[[ $(m.vfs inspect "$id") == *'"snapshot": true'* ]]
base=/tmp/cinnamon-vfs.$id/base
[[ ! -e $base/.git && ! -e $base/gone && ! -e $base/ignored ]]
[[ -f $base/.zig-cache/keep && ! -e $base/.zig-cache/huge ]]
[[ $(readlink "$base/old") == ../outside && $(readlink "$base/dangling") == nowhere ]]
[[ $(cat "$base/$odd") == fresh && $(stat -c %a "$base/tracked") == 751 ]]
[[ ! -e $base/nested && $(stat -c %a "$base/locked") == 555 ]]
chmod 755 locked
echo later > tracked
[[ $(cat "$base/tracked") == dirty ]]
truncate -s 513M large
reject m.vfs create --source
grep -q '512 MiB' err
rm large
[[ $(m.vfs run "$id" cat tracked) == dirty ]]
m.vfs run "$id" bash -c 'echo changed > tracked'
[[ $(m.vfs diff "$id") == $'M\ttracked' && $(cat tracked) == later ]]
m.vfs destroy "$id"
id=
# Exercise m.agent's option parsing and workspace launch without a provider.
__cinnamon_depth=0 __cinnamon_max_depth=1
__cinnamon_agent_args=()
__cinnamon_delegate() { __cinnamon_workspace "$1" bash -ec 'test ! -e ../.git; cat ../tracked'; }
cd 'sub dir'
[[ $(m.agent --source task) == later ]]
