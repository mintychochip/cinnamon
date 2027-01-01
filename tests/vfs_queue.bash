#!/usr/bin/env bash
# Linux integration test; requires Bubblewrap overlay, Python 3 and git.
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd -P)
__cinnamon_exe=$(realpath -e -- "${1:-$repo/zig-out/bin/cinnamon}")
source "$repo/src/tools/vfs.bash"
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_PREFIX CINNAMON_VFS_ID
suite=$(mktemp -d /tmp/cinnamon-queue-test.XXXXXXXXXX)
ids=() scratches=()
cleanup() {
  local id scratch
  for id in ${ids[@]+"${ids[@]}"}; do m.vfs destroy "$id" 2>/dev/null || :; done
  for scratch in ${scratches[@]+"${scratches[@]}"}; do rm -rf -- "$scratch"; done
  cd /
  rm -rf -- "$suite"
}
trap cleanup EXIT
fail() { printf '%s\n' "$1" >&2; exit 1; }
# Records the kept tree in $tree and its parent for cleanup.
kept() {
  [[ $1 =~ scratch\ kept\ at\ (/tmp/[^[:space:]\;]+/tree) ]] || fail "no kept scratch in: $1"
  tree=${BASH_REMATCH[1]}
  scratches+=("${tree%/tree}")
}
root="$suite/my project"
mkdir -p "$root/sub dir"
cd "$root"
git init -q
printf '%s\n' one two three four five > shared
echo base-a > a.txt
echo base-b > b.txt
echo removed-content > removed.txt
echo base-sub > 'sub dir/file'
echo base-d > d.txt
echo denied-content > denied.txt
make() {
  made=$(m.vfs create --snapshot "${@:2}")
  ids+=("$made")
  m.vfs run "$made" bash -euc "$1"
}
make 'echo good-a > a.txt; sed -i s/one/first/ shared'; good1=$made
make 'echo good-b > b.txt; sed -i s/five/last/ shared; echo added-content > added.txt; rm removed.txt; echo good-sub > "sub dir/file"; echo sub-added > "sub dir/new"; chmod +x "sub dir/new"'; good2=$made
make 'echo broken > b.txt'; bad=$made
make 'echo rival-a > a.txt'; rival=$made
make 'echo secret-sentinel > secret-new' --deny 'secret*'; sneaky=$made
make 'printf "binary\0data" > bin.txt'; binary=$made
make 'mkdir newdir; echo nested > newdir/file'; newdir=$made
# A fork carries its parent's edits over the shared baseline.
forked=$(m.vfs fork "$good1"); ids+=("$forked")
m.vfs run "$forked" bash -euc 'echo fork-d > d.txt'
# The parent moves after every layer was made, in a place no layer touched:
# the scratch starts from the parent as it is now, not from a baseline.
sed -i s/three/middle/ shared
# Each verify run logs outside the tree, refuses yesterday's artifact, and
# leaves one of its own, so a pass proves its writes are discarded.
log=$(printf '%q' "$suite/verify.log")
verify="echo run >> $log; test ! -e artifact.txt || exit 9; echo x > artifact.txt; grep -q middle shared || exit 8; if grep -q broken a.txt b.txt; then echo build-exploded; exit 3; fi"
runs() { if [[ -f $suite/verify.log ]]; then wc -l <"$suite/verify.log"; else echo 0; fi; }
parent_intact() {
  [[ $(cat a.txt) == base-a && $(cat b.txt) == base-b && $(head -1 shared) == one &&
     $(tail -1 shared) == five && $(sed -n 3p shared) == middle && $(cat 'sub dir/file') == base-sub && $(cat d.txt) == base-d && -f removed.txt && ! -e added.txt && ! -e artifact.txt &&
     $(cat denied.txt) == denied-content && ! -e secret-new && ! -e bin.txt && ! -e newdir ]]
}

# Two compatible layers: one three-way merge each, one verify each, and the
# combined diff at the end. The parent never moves.
out=$(m.vfs queue "$good1" "$good2" --verify "$verify")
[[ $(runs) == 2 ]] || fail "verify did not run once per step: $out"
[[ $out == *"step 1/2 $good1"* && $out == *"step 2/2 $good2"* && $out == *'verify passed'* ]]
[[ $out == *'parent untouched'* && $out == *'scratch removed'* ]]
for want in '+good-a' '+good-b' '+first' '+last' '+added-content' '-removed-content' 'b/added.txt' '+good-sub' '+sub-added' 'new file mode 100755'; do
  [[ $out == *"$want"* ]] || fail "combined diff lacks $want: $out"
done
[[ $out != *artifact* && $out != *'+middle'* ]]
parent_intact

# A layer that breaks the check is named, its output is shown, and the
# scratch that includes it survives for inspection.
rm -f "$suite/verify.log"
if out=$(m.vfs queue "$good1" "$bad" "$good2" --verify "$verify" 2>&1); then
  fail "queue accepted a broken layer: $out"
fi
[[ $(runs) == 2 ]] || fail "queue tried a layer after the failure: $out"
[[ $out == *"layer $bad"* && $out == *'broke verify'* && $out == *build-exploded* ]]
kept "$out"
[[ $(cat "$tree/b.txt") == broken && $(cat "$tree/a.txt") == good-a && ! -e $tree/artifact.txt ]]
parent_intact

# A textual conflict isn't a verify failure: verify doesn't run for that
# step, and the kept scratch holds only the layers before it.
rm -f "$suite/verify.log"
if out=$(m.vfs queue "$good1" "$rival" --verify "$verify" 2>&1); then
  fail "queue accepted conflicting layers: $out"
fi
[[ $(runs) == 1 ]] || fail "verify ran for a conflicting layer: $out"
[[ $out == *"layer $rival"* && $out == *conflict* && $out != *'broke verify'* ]]
kept "$out"
[[ $(cat "$tree/a.txt") == good-a ]]
parent_intact

# Policies, live layers and locks refuse plainly, before any verify runs.
rm -f "$suite/verify.log"
if out=$(m.vfs queue "$sneaky" --verify "$verify" 2>&1); then
  fail "queue accepted a denied path: $out"
fi
[[ $out == *'denied by policy'* && $out != *secret-sentinel* && $(runs) == 0 ]]
kept "$out"
live=$(m.vfs create); ids+=("$live")
if out=$(m.vfs queue "$good1" "$live" --verify "$verify" 2>&1); then
  fail "queue accepted a live layer: $out"
fi
[[ $out == *"$live"* && $out == *'--snapshot or --source'* && $(runs) == 0 ]]
(
  exec {lock}<"/tmp/cinnamon-vfs.$good2"
  flock -n "$lock"
  if out=$(m.vfs queue "$good1" "$good2" --verify "$verify" 2>&1); then
    fail "queue accepted a busy layer: $out"
  fi
  [[ $out == *busy* ]]
)
[[ $(runs) == 0 ]]
parent_intact

# What merge can't apply, queue can't either, and it says so instead of
# calling the layer broken.
for id in "$binary" "$newdir"; do
  if out=$(m.vfs queue "$id" --verify "$verify" 2>&1); then
    fail "queue accepted an unsupported change: $out"
  fi
  [[ $out == *'could not be applied'* && $out != *'broke verify'* && $(runs) == 0 ]]
  kept "$out"
done
[[ $out == *'directory must exist'* ]]
parent_intact

# Forks queue over their shared baseline, inherited edits included.
out=$(m.vfs queue "$forked" --verify 'grep -q good-a a.txt && grep -q fork-d d.txt')
[[ $out == *'+good-a'* && $out == *'+fork-d'* ]]
parent_intact

# --source scratches carry no .git, for trees too large to copy whole.
out=$(m.vfs queue --source "$good1" --verify 'test ! -e .git && grep -q good-a a.txt')
[[ $out == *'+good-a'* ]]
parent_intact
# Inside a policy workspace, the queue's children are that workspace's, and
# verify doesn't get the denied file back through the scratch copy.
outer=$(m.vfs create --snapshot --deny denied.txt); ids+=("$outer")
out=$(m.vfs run "$outer" bash -uo pipefail -c '
  __cinnamon_exe=$2
  source "$1/src/tools/vfs.bash"
  n=$(m.vfs create --snapshot) || exit 1
  m.vfs run "$n" bash -c "echo nested > a.txt" || exit 1
  m.vfs queue "$n" --verify "grep -q nested a.txt && ! cat denied.txt"
  status=$?
  m.vfs destroy "$n"
  exit $status
' queue "$repo" "$__cinnamon_exe")
[[ $out == *'+nested'* && $out != *denied-content* ]]
parent_intact

# The standalone binary carries the same verb.
out=$("$(dirname "$__cinnamon_exe")/cinnamon-vfs" queue "$good1" --verify true)
[[ $out == *'+good-a'* && $out == *'scratch removed'* ]]
parent_intact
echo 'ok vfs queue order, verify failure, conflict, policy, live, lock, unsupported, fork, source, nested policy and standalone'
