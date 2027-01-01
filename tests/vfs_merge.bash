#!/usr/bin/env bash
# Linux integration test; requires Bubblewrap overlay, Python 3 and git.
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd -P)
__cinnamon_exe=$(realpath -e -- "${1:-$repo/zig-out/bin/cinnamon}")
source "$repo/src/tools/vfs.bash"
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_PREFIX CINNAMON_VFS_ID
suite=$(mktemp -d /tmp/cinnamon-merge.XXXXXXXXXX)
id=
cleanup() {
  if [[ -n $id ]]; then m.vfs destroy "$id" || :; fi
  cd /
  rm -rf -- "$suite"
}
trap cleanup EXIT
reject() {
  if m.vfs merge "$id" "$@" >"$suite/out" 2>"$suite/error"; then
    printf 'unexpected successful merge: %q\n' "$@" >&2
    exit 1
  fi
}
root="$suite/my project"
mkdir -p "$root/sub dir" "$root/real" "$root/child" "$root/parent" "$suite/bin"
cd "$root"
git init -q
printf '%s\n' one two three four five > 'sub dir/file'
echo staged > selected
git add selected
echo original > selected
chmod +x selected
for f in other conflict real/file child/file parent/file removed link mode stale delete-conflict delete-mode edit-conflict stale-delete; do echo base > "$f"; done
ln -s real alias
printf 'binary\0data' > binary
mkfifo fifo
id=$(m.vfs create)
reject selected
grep -q snapshot "$suite/error"
m.vfs destroy "$id"
id=$(m.vfs create --snapshot)
m.vfs run "$id" bash -euc '
  sed -i s/five/last/ "sub dir/file"
  for f in selected other conflict real/file stale added; do echo edited > "$f"; done
  echo edited > edit-conflict
  echo child > add-conflict
  echo child > stale-add
  chmod +x added
  touch empty
  ln -s real/file added-link
  rm removed link delete-conflict delete-mode stale-delete
  ln -s real/file link
  rm -r child
  ln -s real child
  chmod +x mode
  echo unsafe > .git/description
'
sed -i s/one/first/ 'sub dir/file'
echo host > conflict
# A parent-only path also models an ignored file omitted from a source snapshot.
echo preserve > omitted
echo host > add-conflict
echo host > delete-conflict
chmod +x delete-mode
rm edit-conflict
mv parent saved
ln -s saved parent
reject
reject --apply
reject selected selected
reject conflict
grep -q conflict "$suite/error"
for p in '' /etc/passwd ../selected ./selected 'sub dir//file' 'sub dir' '.git/description' \
  'sub dir/../selected' '--all' omitted added-link absent binary fifo mode link alias/file child/file parent/file conflict; do
  reject --apply selected "$p"
  [[ $(cat selected) == original ]]
done
[[ $(cat conflict) == host && -z $(find . -name '.cinnamon-merge-*' -print -quit) ]]
for p in add-conflict delete-conflict delete-mode edit-conflict; do
  reject --apply added removed "$p"
  grep -q conflict "$suite/error"
  [[ ! -e added && $(cat removed) == base ]]
done
[[ $(cat omitted) == preserve && $(cat add-conflict) == host && $(cat delete-conflict) == host ]]
[[ -x delete-mode && ! -e edit-conflict ]]
CINNAMON_VFS_ID=other reject --apply selected
(
  exec {lock}<"/tmp/cinnamon-vfs.$id"
  flock -n "$lock"
  reject --apply selected
  grep -q busy "$suite/error"
)

# Change the first parent path after staging, while Git merges another path.
victim="$root/stale"
real_git=$(command -v git)
# The merge runs with a clean Git environment, so bake in the fixture paths.
printf '#!/bin/bash\necho concurrent > %q\nexec %q "$@"\n' "$victim" "$real_git" > "$suite/bin/git"
chmod +x "$suite/bin/git"
PATH="$suite/bin:$PATH" reject --apply selected stale 'sub dir/file'
grep -q "stale parent" "$suite/error"
[[ $(cat stale) == concurrent && $(cat selected) == original ]]
[[ -z $(find . -name '.cinnamon-merge-*' -print -quit) ]]

for p in stale-add stale-delete; do
  printf '#!/bin/bash\necho concurrent > %q\nexec %q "$@"\n' "$root/$p" "$real_git" > "$suite/bin/git"
  PATH="$suite/bin:$PATH" reject --apply added removed "$p" "sub dir/file"
  grep -q "stale parent" "$suite/error"
  [[ $(cat "$p") == concurrent && ! -e added && $(cat removed) == base ]]
done
[[ -z $(find . -name '.cinnamon-merge-*' -print -quit) ]]

out=$(m.vfs merge "$id" added removed empty)
[[ $out == *"would add"* && $out == *"would delete"* ]]
[[ ! -e added && ! -e empty && $(cat removed) == base ]]
m.vfs merge "$id" --apply added removed empty
[[ $(cat added) == edited && -x added && ! -e removed && -f empty && ! -s empty ]]
out=$(m.vfs merge "$id" --apply added removed empty)
[[ $(grep -c ^unchanged <<<"$out") == 3 ]]
[[ -z $(find . -name '.cinnamon-merge-*' -print -quit) ]]

# Paths refer to the creation root, not the invocation directory. Keep the
# parent index, unrelated files and the snapshot itself intact.
cd 'sub dir'
out=$(m.vfs merge "$id" selected 'sub dir/file')
[[ $out == *'would merge'* && $(cat ../selected) == original && $(tail -1 file) == five ]]
m.vfs merge "$id" --apply selected 'sub dir/file'
[[ $(cat file) == $'first\ntwo\nthree\nfour\nlast' && $(cat ../selected) == edited && -x ../selected ]]
[[ $(git show :selected) == staged && $(cat ../other) == base ]]
[[ $(m.vfs run "$id" head -1 'sub dir/file') == one ]]
out=$(m.vfs merge "$id" --apply selected 'sub dir/file')
[[ $out == *unchanged* ]]

# Only the first argument can be the option. After it, that's a file's name,
# and the policy covers it like any other.
cd ..
m.vfs destroy "$id"
id=$(m.vfs create --snapshot --read-only '--*')
m.vfs run "$id" bash -c 'echo edited > ./--apply'
reject --apply --apply
grep -q "read-only by policy: '--apply'" "$suite/error"
[[ ! -e ./--apply ]]
