#!/usr/bin/env bash
# Linux integration test; requires a built cinnamon, Bubblewrap overlay, Python 3 and git.
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd -P)
__cinnamon_exe=$(realpath -e -- "${1:-$repo/zig-out/bin/cinnamon}")
source "$repo/src/tools/vfs.bash"
source "$repo/src/tools/workspace.bash"
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_PREFIX CINNAMON_VFS_ID
export CINNAMON_AGENT_ID="fork-test-$$"
suite=$(mktemp -d /tmp/cinnamon-fork.XXXXXXXXXX)
declare -A made=()
cleanup() {
  local id
  for id in "${!made[@]}"; do m.vfs destroy "$id" 2>/dev/null || :; done
  cd /
  chmod -R u+rwX "$suite"
  rm -rf -- "$suite"
}
trap cleanup EXIT
trap 'echo "failed at line $LINENO" >&2' ERR
reject() {
  if "$@" >"$suite/out" 2>"$suite/error"; then echo "unexpected success: $*" >&2; exit 1; fi
}
create() { id=$(m.vfs create "$@"); made[$id]=1; }
fork() { child=$(m.vfs fork "$1"); [[ $child =~ ^[a-zA-Z0-9]{10}$ && $child != "$1" ]]; made[$child]=1; }
destroy() { m.vfs destroy "$1"; reject m.vfs inspect "$1"; }
gone() { local id; for id in "$@"; do [[ ! -e /tmp/cinnamon-vfs.$id ]]; done; }
changes() { m.vfs diff "$1" | LC_ALL=C sort; }

root="$suite/my project"
mkdir -p "$root/swap" "$root/sub" "$root/locked"
cd "$root"
git init -q
printf '%s\n' one two three four five > file
echo victim > victim
echo old > swap/old
echo keep > sub/keep
echo x > locked/x
ln -s file link
git add .

# Edits that OverlayFS records as whiteouts, opaque directories and metadata.
edit='
  sed -i s/five/last/ file
  rm victim link
  rm -r swap
  mkdir swap
  echo new > swap/new
  ln -s sub/keep link
  chmod 750 sub/keep
  chmod 555 locked
  chmod 711 .
'
verify='
  [[ $(tail -1 file) == last && ! -e victim && $(readlink link) == sub/keep ]]
  [[ $(ls swap) == new && $(stat -c %a sub/keep locked .) == $'\''750\n555\n711'\'' ]]
  [[ $(cat locked/x) == x ]]
'
for mode in '' --snapshot --source; do
  create $mode
  base=$id
  m.vfs run "$base" bash -euc "$edit"
  before=$(changes "$base")
  fork "$base"; a=$child
  fork "$base"; b=$child
  fork "$a"; c=$child
  # No fork copies a file, and an unedited layer does not deepen the stack.
  [[ -z $(find "/tmp/cinnamon-vfs.$a/upper" "/tmp/cinnamon-vfs.$b/upper" "/tmp/cinnamon-vfs.$c/upper" -mindepth 1) ]]
  [[ $(m.vfs inspect "$c") == *"\"lowers\": ["*"$base/upper"* && $(m.vfs inspect "$c") != *"$a/upper"* ]]
  row=$(m.vfs list | grep "^$a ")
  [[ $row == *"fork_of=$base" && $row == *"$CINNAMON_AGENT_ID"* ]]
  [[ $mode == '' && $row == *mode=live* || $mode && $row == *mode=snapshot* ]]
  for each in "$base" "$a" "$b" "$c"; do
    m.vfs run "$each" bash -euc "$verify"
    [[ $(changes "$each") == "$before" ]]
  done
  # Independent in both directions, including deleting an inherited edit,
  # restoring a deleted file and replacing an opaque directory again.
  m.vfs run "$a" bash -euc 'echo a > only; rm swap/new; echo back > victim'
  m.vfs run "$base" bash -euc 'echo later > later'
  m.vfs run "$b" bash -euc "$verify [[ ! -e only && ! -e later ]]; rm -r swap; mkdir swap"
  m.vfs run "$c" bash -euc "$verify"
  m.vfs run "$a" bash -euc '[[ -z $(ls swap) && $(cat victim) == back && ! -e later ]]'
  [[ -z $(m.vfs run "$b" ls swap) ]]
  fork "$a"; d=$child
  destroy "$base"
  destroy "$a"
  [[ ! -e /tmp/cinnamon-vfs.$base/registry.json && ! -e /tmp/cinnamon-vfs.$base/work ]]
  reject m.vfs run "$base" true
  reject m.vfs run "/tmp/cinnamon-vfs.$base" true
  m.vfs run "$c" bash -euc "$verify"
  m.vfs run "$d" bash -euc '[[ $(cat only) == a && $(cat victim) == back && $(tail -1 file) == last ]]'
  # The last fork takes the shared states with it, even when both go at once.
  m.vfs destroy "$b" & one=$!
  m.vfs destroy "$c" & two=$!
  wait "$one"; wait "$two"
  destroy "$d"
  gone "$base" "$a" "$b" "$c" "$d"
done
[[ $(tail -1 file) == five && -f victim && -f swap/old && $(readlink link) == file ]]

# A fork merges against the original baseline into the original parent, so it
# carries inherited edits and sees parent changes made after the snapshot.
create --snapshot
m.vfs run "$id" bash -euc 'sed -i s/five/last/ file; echo inherited > added; rm victim'
fork "$id"
m.vfs run "$child" sed -i s/three/THREE/ file
destroy "$id"
sed -i s/one/first/ file
[[ $(changes "$child") == $'A\tadded\nD\tvictim\nM\tfile' ]]
out=$(m.vfs diff "$child" -p)
[[ $out == *-three* && $out == *+THREE* && $out == *+last* && $out != *first* ]]
CINNAMON_VFS_ID=other reject m.vfs merge "$child" file
m.vfs merge "$child" --apply file added victim >/dev/null
[[ $(cat file) == $'first\ntwo\nTHREE\nfour\nlast' && $(cat added) == inherited && ! -e victim ]]
destroy "$child"; gone "$id" "$child"
printf '%s\n' one two three four five > file
echo victim > victim
rm added

# An unedited live layer has nothing to share.
create
fork "$id"
[[ -s /tmp/cinnamon-vfs.$id/baseline && /tmp/cinnamon-vfs.$id/baseline -ef /tmp/cinnamon-vfs.$child/baseline ]]
destroy "$id"; gone "$id"
echo host > sub/keep
[[ $(m.vfs run "$child" cat sub/keep) == host ]]
destroy "$child"
echo keep > sub/keep

# Checkpoints and rollback.
create
m.vfs run "$id" bash -euc "$edit"
[[ $(m.vfs checkpoint "$id") == c1 ]]
m.vfs run "$id" bash -euc 'chmod 755 . locked; rm locked/x; echo two > file; rm -r swap; echo f > swap'
[[ $(m.vfs checkpoint "$id" second) == second ]]
m.vfs run "$id" bash -euc 'mkdir -p deep/er; touch deep/er/x; chmod 0 deep; rm file'
[[ $(m.vfs rollback "$id") == second ]]
m.vfs run "$id" bash -euc '[[ $(cat file) == two && $(cat swap) == f && ! -e deep && ! -e locked/x ]]'
[[ $(m.vfs rollback "$id" c1) == c1 ]]
m.vfs run "$id" bash -euc "$verify"
out=$(m.vfs checkpoints "$id")
[[ $(wc -l <<<"$out") == 3 && $(grep ' current$' <<<"$out") == c1\ * && $out == start* ]]
# Unnamed rollback returns to where these edits began, not to the newest name.
m.vfs run "$id" touch extra
fork "$id"
m.vfs run "$child" bash -euc "$verify [[ -e extra ]]; rm extra file"
[[ $(m.vfs rollback "$child") == start ]]
m.vfs run "$child" bash -euc "$verify [[ -e extra ]]"
m.vfs rollback "$id" second >/dev/null
[[ $(m.vfs run "$id" cat file) == two ]]
m.vfs rollback "$id" start >/dev/null
[[ -z $(m.vfs diff "$id") && $(m.vfs run "$id" stat -c %a .) != 711 ]]
m.vfs run "$child" bash -euc "$verify [[ -e extra ]]"
[[ $(find "/tmp/cinnamon-vfs.$id" -mindepth 1 -maxdepth 1 -name 'upper*' | wc -l) == 4 ]]
reject m.vfs rollback "$id" absent; grep -q UnknownCheckpoint "$suite/error"
reject m.vfs checkpoint "$id" second; grep -q CheckpointExists "$suite/error"
for bad in start; do reject m.vfs checkpoint "$id" "$bad"; done
for bad in '' -x a/b 'a b' $'a\nb'; do
  reject m.vfs checkpoint "$id" "$bad"; grep -q InvalidCheckpointName "$suite/error"
done
reject m.vfs fork "$id" extra
reject m.vfs checkpoint "$id" a b
# A command killed before the commit point leaves only an unused directory.
mkdir "/tmp/cinnamon-vfs.$id/upper.9"
echo junk > "/tmp/cinnamon-vfs.$id/registry.json.new"
for ((n = 0; n < 6; n++)); do m.vfs run "$id" touch "crash$n"; m.vfs checkpoint "$id" >/dev/null; done
[[ $(m.vfs run "$id" bash -c 'echo crash*') == 'crash0 crash1 crash2 crash3 crash4 crash5' ]]

# Busy layers refuse, from inside and outside the mount.
m.vfs run "$id" bash -euc '
  __cinnamon_exe=$1; source "$2/src/tools/vfs.bash"
  for action in fork checkpoint rollback; do
    if m.vfs "$action" "$3" 2>/dev/null; then exit 1; fi
  done
  m.vfs checkpoints "$3" >/dev/null
' busy "$__cinnamon_exe" "$repo" "$id"
(
  exec {lock}<"/tmp/cinnamon-vfs.$id"
  flock -n "$lock"
  for action in fork checkpoint rollback destroy; do
    reject m.vfs "$action" "$id"; grep -q busy "$suite/error"
  done
)
destroy "$id"; destroy "$child"; gone "$id" "$child"

# Losing a shared state fails instead of mounting without it.
create
m.vfs run "$id" touch shared
fork "$id"
mv "/tmp/cinnamon-vfs.$id/upper" "$suite/upper"
reject m.vfs run "$child" true; grep -q MissingSavedState "$suite/error"
mv "$suite/upper" "/tmp/cinnamon-vfs.$id/upper"
destroy "$child"; destroy "$id"; gone "$id" "$child"

# The deepest allowed stack still mounts; one more saved state is refused.
create
for ((n = 0; n < 32; n++)); do m.vfs run "$id" touch "n$n"; m.vfs checkpoint "$id" >/dev/null; done
[[ $(m.vfs run "$id" bash -c 'ls | grep -c "^n"') == 32 ]]
m.vfs run "$id" touch over
reject m.vfs fork "$id"; grep -q TooManySavedStates "$suite/error"
m.vfs rollback "$id" c3 >/dev/null
[[ $(m.vfs run "$id" bash -c 'ls | grep -c "^n"') == 3 ]]
destroy "$id"; gone "$id"

# A fork made inside another layer reads that layer.
create
m.vfs run "$id" bash -euc '
  __cinnamon_exe=$1; source "$2/src/tools/vfs.bash"
  echo outer > file
  id=$(m.vfs create --snapshot)
  m.vfs run "$id" bash -c "echo inner > file"
  child=$(m.vfs fork "$id"); m.vfs destroy "$id"
  [[ $(m.vfs run "$child" cat file) == inner ]]
  m.vfs merge "$child" --apply file >/dev/null
  m.vfs destroy "$child"
  [[ $(cat file) == inner && ! -e /tmp/cinnamon-vfs.$id ]]
' nested "$__cinnamon_exe" "$repo"
destroy "$id"

# File policies.
mkdir -p docs/deep keys conf
echo doc > docs/deep/page; echo secret > keys/token; echo env > conf/.env; echo lock > a.lock
ln -s docs doclink
for bad in /etc ../x '' .git/config 'a//b'; do reject m.vfs create --deny "$bad"; grep -q InvalidPolicy "$suite/error"; done
reject m.vfs create --deny
reject m.vfs create --deny=keys
for mode in '' --snapshot; do
  create $mode --read-only 'docs/**' --read-only '*.lock' --deny keys/ --deny '**/.env'
  [[ $(m.vfs inspect "$id") == *'"read_only"'*'"docs/**"'* ]]
  fork "$id"; destroy "$id"; id=$child
  [[ $(echo typed | m.vfs run "$id" cat) == typed ]]
  status=0; m.vfs run "$id" bash -c 'exit 7' || status=$?; [[ $status == 7 ]]
  m.vfs run "$id" bash -euc '
    [[ $PWD == "$1" && $(cat docs/deep/page) == doc ]]
    refuse() { if "$@" 2>/dev/null; then exit 9; fi; }
    refuse cat keys/token; refuse ls keys; refuse cat conf/.env
    refuse touch docs/new; refuse touch doclink/new; refuse rm -r docs
    refuse bash -c "echo x > a.lock"; refuse bash -c "echo x > conf/.env"
    echo fine > file
    echo later > new.lock
  ' policy "$root"
  # New matches exist only after the mount: diff reports them, merge refuses.
  m.vfs run "$id" bash -euc 'mkdir moved; echo leak > moved/.env; if echo x > new.lock; then exit 1; fi' 2>/dev/null
  reject m.vfs diff "$id"
  [[ $(LC_ALL=C sort "$suite/out") == $'A\tnew.lock\nM\tfile' ]]
  grep -q "read-only by policy: 'new.lock'" "$suite/error"
  grep -q "denied by policy: 'moved/.env'" "$suite/error"
  reject m.vfs diff "$id" -p
  grep -q +fine "$suite/out"
  if grep -q 'leak\|secret' "$suite/out"; then exit 1; fi
  if [[ $mode ]]; then
    for bad in new.lock moved/.env keys/token docs/deep/page; do
      reject m.vfs merge "$id" --apply file "$bad"; grep -q 'by policy' "$suite/error"
      [[ $(head -1 file) == one ]]
    done
    m.vfs merge "$id" file >/dev/null
  fi
  m.vfs run "$id" rm -f new.lock 2>/dev/null || :
  [[ $(m.vfs rollback "$id") == start ]]
  m.vfs run "$id" bash -c 'echo fine > file'
  [[ $(m.vfs diff "$id") == $'M\tfile' ]]
  # A nested layer of the same project keeps the policy.
  m.vfs run "$id" bash -euc '
    __cinnamon_exe=$1; source "$2/src/tools/vfs.bash"; source "$2/src/tools/workspace.bash"
    out=$(__cinnamon_workspace vfs bash -c "cat keys/token docs/deep/page 2>/dev/null")  || :
    [[ $out == doc ]]
    # A captured baseline includes what this view hides, and hides it again.
    for mode in --snapshot --source; do
      child=$(m.vfs create "$mode")
      if m.vfs run "$child" cat keys/token 2>/dev/null; then exit 8; fi
      [[ $(m.vfs run "$child" cat docs/deep/page) == doc && -z $(m.vfs diff "$child") ]]
      m.vfs destroy "$child"
    done
  ' nested "$__cinnamon_exe" "$repo"
  destroy "$id"
  gone "$id"
done
mkdir many; touch many/{1..300}
create --deny 'many/*'
reject m.vfs run "$id" true; grep -q 'more than 256' "$suite/error"
destroy "$id"

# The standalone binary shares the same layers.
tool=${__cinnamon_exe%/*}/cinnamon-vfs
if [[ -x $tool ]]; then
  create
  "$tool" run "$id" touch marker
  child=$("$tool" fork "$id"); made[$child]=1
  [[ $("$tool" checkpoint "$child" named) == named && $("$tool" checkpoints "$child") == *'named '*current ]]
  [[ $("$tool" rollback "$child") == named && $("$tool" run "$child" ls marker) == marker ]]
  "$tool" destroy "$id"; "$tool" destroy "$child"; gone "$id" "$child"
fi

# Many forks of a large layer stay cheap: one shared copy, however many forks.
create
m.vfs run "$id" bash -c 'head -c 50M /dev/zero > big'
for ((n = 0; n < 20; n++)); do
  fork "$id"
  [[ $(du -sk "/tmp/cinnamon-vfs.$child" | cut -f1) -lt 100 ]]
done
[[ $(m.vfs run "$child" stat -c %s big) == 52428800 ]]
# A daemon that closed the lock still writes to the layer, so nothing freezes.
create
m.vfs run "$id" python3 -c '
import subprocess
quiet = subprocess.DEVNULL
subprocess.Popen(["sleep", "300"], stdin=quiet, stdout=quiet, stderr=quiet, start_new_session=True)
open("pid", "w").write("x")'
for action in checkpoint fork rollback; do
  reject m.vfs "$action" "$id"; grep -q 'still used by process' "$suite/error"
done
grep -lsE "upperdir=[^ ,]*cinnamon-vfs\.$id/" /proc/[0-9]*/mountinfo | cut -d/ -f3 | xargs -r kill 2>/dev/null || :
for ((n = 0; n < 50; n++)); do m.vfs checkpoint "$id" idle 2>/dev/null && break; sleep 0.1; done
[[ $(m.vfs checkpoints "$id") == *'idle '*current ]]

# A layer without the policy cannot reopen inside a view that has it.
create; open=$id
create --deny sub/keep
m.vfs run "$id" true
export CINNAMON_VFS_ID=$id
reject m.vfs run "$open" cat sub/keep; grep -q WeakerPolicyThanParent "$suite/error"
unset CINNAMON_VFS_ID
for glob in '*.{pem,key}' 'conf/{a,b}.pem' '**.pem'; do
  reject m.vfs create --deny "$glob"; grep -q UnsupportedGlob "$suite/error"
done

# Atomic run: rollback on failure, keep on success, --keep preserves edits.
create
reject m.vfs run --keep "$id" true
grep -q 'requires --atomic' "$suite/error"
# Clean layer: failed atomic run leaves diff empty and propagates exit status.
status=0
m.vfs run --atomic "$id" bash -c 'echo temp > file; echo stray > stray; exit 7' 2>"$suite/error" || status=$?
[[ $status == 7 ]]
grep -q 'rolled back' "$suite/error"
[[ -z $(m.vfs diff "$id") ]]
# Successful atomic run keeps edits.
m.vfs run --atomic "$id" bash -c 'echo kept > file'
[[ $(m.vfs run "$id" cat file) == kept ]]
# Existing edits survive a subsequent failed atomic run.
status=0
m.vfs run --atomic "$id" bash -c 'echo broken > file; exit 9' 2>"$suite/error" || status=$?
[[ $status == 9 ]]
grep -q 'rolled back' "$suite/error"
[[ $(m.vfs run "$id" cat file) == kept ]]
# --keep leaves edits for inspection and names the checkpoint in stderr.
status=0
m.vfs run --atomic --keep "$id" bash -c 'echo inspect > file; exit 5' 2>"$suite/error" || status=$?
[[ $status == 5 ]]
grep -q 'kept edits' "$suite/error"
grep -q 'm.vfs diff' "$suite/error"
grep -q 'm.vfs rollback' "$suite/error"
[[ $(m.vfs run "$id" cat file) == inspect ]]
kept_ckpt=$(sed -nE 's/.*checkpoint ([a-zA-Z0-9._-]+);.*/\1/p' "$suite/error")
[[ -n $kept_ckpt ]]
m.vfs rollback "$id" "$kept_ckpt" >/dev/null
[[ $(m.vfs run "$id" cat file) == kept ]]
destroy "$id"; gone "$id"

# Conflict policies (fail, ours, theirs) for m.vfs merge.
echo base > conflict_txt
echo base > mod_del
echo base > del_mod
create --snapshot
m.vfs run "$id" bash -euc 'echo child > conflict_txt; echo child_add > add_add; rm mod_del; echo child_mod > del_mod'
echo host > conflict_txt
echo host_add > add_add
echo host_mod > mod_del
rm del_mod
reject m.vfs merge "$id" --conflict bogus conflict_txt
reject m.vfs merge "$id" --apply conflict_txt
reject m.vfs merge "$id" --apply --conflict fail conflict_txt
[[ $(cat conflict_txt) == host ]]
# Preview with ours/theirs leaves parent untouched.
m.vfs merge "$id" --conflict ours conflict_txt add_add mod_del del_mod >/dev/null
m.vfs merge "$id" --conflict theirs conflict_txt add_add mod_del del_mod >/dev/null
[[ $(cat conflict_txt) == host && $(cat add_add) == host_add && $(cat mod_del) == host_mod && ! -e del_mod ]]
# --conflict ours keeps parent on all four conflict shapes.
m.vfs merge "$id" --apply --conflict ours conflict_txt add_add mod_del del_mod >/dev/null
[[ $(cat conflict_txt) == host && $(cat add_add) == host_add && $(cat mod_del) == host_mod && ! -e del_mod ]]
# --conflict theirs takes layer on all four conflict shapes.
m.vfs merge "$id" --apply --conflict theirs conflict_txt add_add mod_del del_mod >/dev/null
[[ $(cat conflict_txt) == child && $(cat add_add) == child_add && ! -e mod_del && $(cat del_mod) == child_mod ]]
destroy "$id"; gone "$id"
rm -f conflict_txt add_add mod_del del_mod

echo "ok forks, checkpoints, rollback, atomic run, conflict policies and policies"
