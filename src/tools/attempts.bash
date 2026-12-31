# Best of N: isolated tries from one starting point, one reviewable winner.
# Only scripts that mention --attempts load this file.

# Reads and changes m.agent's locals, so every refusal precedes any launch.
__cinnamon_attempts_options() {
  local option count= verify= keep=0 limit=0
  for option in "${tries[@]}"; do
    case $option in
      --attempts=*) count=${option#*=} ;;
      --verify=*) verify=${option#*=} ;;
      --attempt-timeout=*) limit=${option#*=} ;;
      --keep) keep=1 ;;
    esac
  done
  if [[ ! $count =~ ^[2-5]$ ]]; then printf 'm.agent: --attempts expects a number from 2 to 5\n' >&2; return 2; fi
  if [[ ! ${verify//[[:space:]]/} ]]; then printf 'm.agent: --attempts needs --verify COMMAND to pick a winner\n' >&2; return 2; fi
  if [[ ! $limit =~ ^(0|[1-9][0-9]{0,5})$ ]]; then printf 'm.agent: --attempt-timeout expects seconds\n' >&2; return 2; fi
  if [[ ${deliverable-patch} != patch ]]; then
    printf 'm.agent: --attempts compares patches; it cannot use --deliverable %s\n' "$deliverable" >&2; return 2
  fi
  case $given in
    --shared|--worktree|--vfs)
      printf 'm.agent: --attempts needs one fixed starting point; use --source or --snapshot, not %s\n' "$given" >&2; return 2 ;;
  esac
  if [[ ${CINNAMON_ATTEMPT-} ]]; then printf 'm.agent: an attempt cannot start attempts of its own\n' >&2; return 2; fi
  if [[ $(bwrap --help 2>/dev/null) != *--overlay-src* ]] || ! type -P git >/dev/null; then
    printf 'm.agent: --attempts requires Git and Bubblewrap overlay support\n' >&2; return 2
  fi
  if [[ $workspace != snapshot && $workspace != source ]]; then
    if git rev-parse --show-toplevel >/dev/null 2>&1; then workspace=source; else workspace=snapshot; fi
  fi
  deliverable=patch
  note=$'\n\nYour changes will be checked with this command: '$verify$'\nKeep them small, leave no scratch files, and never weaken, skip or delete existing tests to pass.'
  launch=(__cinnamon_attempts "$count" "$verify" "$keep" "$limit" "$workspace")
}

# Seconds this attempt may still use; 0 means no limit, failure means none.
__cinnamon_attempt_left() {
  local rest
  left=0
  if [[ $ends ]]; then
    left=$((ends - SECONDS)); (( left > 0 )) || return 1
  fi
  if (( limit )); then
    rest=$((limit - (SECONDS - begun))); (( rest > 0 )) || return 1
    if (( ! left || rest < left )); then left=$rest; fi
  fi
}

# One attempt, up to its verdict. Runs in the background; the caller reads
# its files. `supervise` ends whatever a command leaves running, daemons
# included, so nothing keeps writing to a layer. The verify command gets a
# fork of the finished layer, so what it builds or rewrites never reaches the
# patch, even if it is cancelled.
__cinnamon_attempt() {
  local at=$1 id=$2 begun=$SECONDS left status=0 check files
  shift 2
  if ! __cinnamon_attempt_left; then echo 'not started, out of time' >"$at.state"; return; fi
  CINNAMON_ATTEMPT=1 m.vfs run "$id" "/proc/self/fd/$bin" --cinnamon-tool vfs supervise "$at.late" "$left" "$cwd" "$@" \
    </dev/null >"$at.answer" 2>"$at.why" || status=$?
  if ! m.vfs diff "$id" -p 2>"$at.diff" | "$__cinnamon_exe" --cinnamon-tool vfs measure "$root" "$prefix" "$gitdir" "$dir/common" "$verify" "$at" 2>>"$at.diff"; then
    cat "$at.diff" >>"$at.why"; echo 'changes could not be compared' >"$at.state"; return
  fi
  read -r _ _ _ _ files _ <"$at.stat"
  if [[ -e $at.late ]]; then echo 'child timed out' >"$at.state"; return; fi
  if (( status )); then echo "child failed with exit $status" >"$at.state"; return; fi
  if (( ! files )); then echo 'no file changes' >"$at.state"; return; fi
  if ! __cinnamon_attempt_left; then echo 'no time left to verify' >"$at.state"; return; fi
  if ! check=$(m.vfs fork "$id" 2>"$at.why"); then echo 'could not fork for verify' >"$at.state"; return; fi
  m.vfs run "$check" "/proc/self/fd/$bin" --cinnamon-tool vfs supervise "$at.late" "$left" "$cwd" bash -c "$verify" \
    </dev/null 2>&1 3>&- | tail -c 16384 >"$at.why"
  status=${PIPESTATUS[0]}
  m.vfs destroy "$check" 2>/dev/null || echo "$check" >"$at.left"
  if [[ -e $at.late ]]; then echo 'verify timed out' >"$at.state"
  elif (( status )); then echo "verify failed with exit $status" >"$at.state"
  else echo passed >"$at.state"; fi
}

# Prints quoted names from one of the attempt's lists, at most $2 of them.
__cinnamon_attempt_names() {
  local -a names=()
  mapfile -d '' -t names <"$1"
  if (( ${#names[@]} )); then printf ' %q' "${names[@]:0:$2}"; fi
  if (( ${#names[@]} > $2 )); then printf ' and %d more' "$((${#names[@]} - $2))"; fi
}

__cinnamon_attempts() (
  local count=$1 verify=$2 keep=$3 limit=$4 view=$5
  shift 5
  # Every status below is handled by hand; one bad attempt must not end the rest.
  set +Eu -o pipefail
  trap - ERR
  local root cwd prefix gitdir= dir base bin ends= reserve i id
  local -a ids=()
  cwd=$(pwd -P) || return 1
  dir=$(mktemp -d /tmp/cinnamon-attempts.XXXXXXXXXX) || return 1
  trap 'rm -rf -- "$dir"' EXIT
  trap 'exit 130' INT TERM HUP
  if ! root=$(git rev-parse --show-toplevel 2>/dev/null); then
    root=$cwd gitdir=$dir/git
    git init -q --bare "$gitdir" || return 1
  fi
  prefix=${cwd#"$root"}; prefix=${prefix#/}
  printf '%s\n' .zig-cache/ zig-out/ zig-pkg/ node_modules/ __pycache__/ .cache/ target/ build/ dist/ >"$dir/common"
  # Stop early enough to report: the script's own timeout kills everything.
  if [[ ${__cinnamon_timeout-} ]]; then
    reserve=$((__cinnamon_timeout / 10))
    ends=$((__cinnamon_timeout - (reserve < 3 ? 3 : reserve > 15 ? 15 : reserve)))
  fi

  base=$(m.vfs create "--$view") || return 1
  if [[ ! -d /tmp/cinnamon-vfs.$base/base/$prefix ]]; then
    m.vfs destroy "$base"
    printf 'm.agent: the current directory has no files in a --%s copy; run from its project root\n' "$view" >&2
    return 1
  fi
  for ((i=0; i<count; i++)); do
    if ! ids[i]=$(m.vfs fork "$base"); then
      for id in "$base" ${ids[@]+"${ids[@]}"}; do [[ ! $id ]] || m.vfs destroy "$id"; done
      return 1
    fi
  done
  # The forks keep the shared copy. Name them now, in case we are killed.
  m.vfs destroy "$base" || return 1
  printf '[attempts started in layers %s]\n' "${ids[*]}"

  # Pin the executable: a new user namespace may not follow /proc/PID/exe.
  exec {bin}<"$__cinnamon_exe" || return 1
  for ((i=0; i<count; i++)); do
    # The same ceiling as m.batch.
    if (( i >= 4 )); then wait -n || :; fi
    __cinnamon_attempt "$dir/$i" "${ids[i]}" "/proc/self/fd/$bin" --cinnamon-agent "$@" &
  done
  wait

  local best= win= key state tests binary added removed files sha line path
  local -a states=() sizes=() shas=()
  for ((i=0; i<count; i++)); do
    states[i]='stopped unexpectedly' sizes[i]= shas[i]=
    [[ ! -s $dir/$i.state ]] || states[i]=$(<"$dir/$i.state")
    [[ -s $dir/$i.stat ]] || continue
    read -r tests binary added removed files sha <"$dir/$i.stat"
    shas[i]=$sha
    (( files )) || continue
    sizes[i]="+$added -$removed in $files file$( ((files == 1)) || echo s)"
    if (( binary )); then sizes[i]+=" ($binary binary)"; fi
    [[ ${states[i]} == passed ]] || continue
    # Smallest wins, after leaving existing tests alone and adding no binaries.
    printf -v key '%d %06d %012d %06d %d' "$tests" "$binary" "$((added + removed))" "$files" "$i"
    if [[ ! $best || $key < $best ]]; then best=$key win=$i; fi
  done

  if [[ ! $win ]]; then
    for ((i=0; i<count; i++)); do
      id=${ids[i]}
      # Nothing to keep when the layer was never written to.
      if [[ -s $dir/$i.skipped || -s $dir/$i.files || ! -e $dir/$i.stat ]]; then line="kept layer $id"
      else line='nothing to keep'; m.vfs destroy "$id" || line="kept layer $id"; fi
      printf '\nattempt %d: %s%s; %s\n' "$((i+1))" "${states[i]}" "${sizes[i]:+, ${sizes[i]}}" "$line"
      if [[ -s $dir/$i.tests ]]; then printf 'changed existing tests:%s\n' "$(__cinnamon_attempt_names "$dir/$i.tests" 8)"; fi
      if [[ -s $dir/$i.why ]]; then printf '%s\n' "$(tail -c 900 "$dir/$i.why" | tail -n 12)"; fi
    done
    printf '\nm.agent: none of %d attempts passed\n' "$count"
    printf 'Review with m.vfs diff ID -p, continue in one with m.vfs run ID COMMAND, discard with m.vfs destroy ID.\n'
    return 1
  fi

  # The verdict goes last: an async report keeps only the final lines.
  id=${ids[win]}
  cat "$dir/$win.answer"
  printf '\n[attempt %d of %d won: layer %s, %s, verify passed; not merged]\n' "$((win+1))" "$count" "$id" "${sizes[win]}"
  if [[ -s $dir/$win.tests ]]; then
    printf 'WARNING: every passing attempt changed existing tests; check these first:%s\n' "$(__cinnamon_attempt_names "$dir/$win.tests" 20)"
  fi
  if [[ -s $dir/$win.skipped ]]; then printf 'not counted, ignored or build output:%s\n' "$(__cinnamon_attempt_names "$dir/$win.skipped" 3)"; fi
  for ((i=0; i<count; i++)); do
    (( i != win )) || continue
    line="${states[i]}${sizes[i]:+, ${sizes[i]}}"
    if [[ ${shas[i]} && ${shas[i]} == "${shas[win]}" ]]; then
      line+=', same changes as the winner'
      if [[ ${states[i]} == verify\ failed* ]]; then line+=' (verify is flaky)'; fi
    fi
    if [[ -s $dir/$i.tests ]]; then line+=", changed existing tests:$(__cinnamon_attempt_names "$dir/$i.tests" 3)"; fi
    if (( keep )); then line+="; kept ${ids[i]}"
    elif m.vfs destroy "${ids[i]}"; then line+='; destroyed'
    else line+="; could not destroy ${ids[i]}"; fi
    printf 'attempt %d: %s\n' "$((i+1))" "$line"
  done
  for path in "$dir"/*.left; do
    if [[ -e $path ]]; then printf 'could not destroy verify layer %s\n' "$(<"$path")"; fi
  done
  mapfile -d '' -t ids <"$dir/$win.files"
  if (( ${#ids[@]} <= 40 )); then
    printf 'review: m.vfs diff %s -p; apply: m.vfs merge %s --apply%s\n' "$id" "$id" "$(__cinnamon_attempt_names "$dir/$win.files" 40)"
  else printf 'review: m.vfs diff %s, then m.vfs merge %s --apply PATH...\n' "$id" "$id"; fi
)
