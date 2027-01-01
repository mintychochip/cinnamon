# The synchronous and job paths share the same launch, error and retention rules.
__sairen_delegate() {
  local workspace=$1 __sairen_deliverable=$2 err status=0
  shift 2
  err=$(mktemp) || return 1
  __sairen_workspace "$workspace" "$__sairen_exe" --sairen-agent "$@" 2>"$err" || status=$?
  if (( status != 0 )); then tail -c 8192 "$err" >&2; fi
  rm -f "$err"
  return "$status"
}

__sairen_delegate_job() {
  # An existing tmux server may live outside this mount namespace. Never
  # dispatch from a parent overlay into the host checkout by accident.
  if [[ ${SAIREN_VFS_ID-} ]]; then
    printf "m.agent: --async inside VFS is unsupported; use a synchronous child\n" >&2
    return 2
  fi
  local name=$1 task=$2 defs launch
  shift 2
  # A job starts a clean Bash, without script functions or agent ancestry.
  # Its parent is the sairen job runner, still alive even after a rebuild.
  defs=$(declare -f __sairen_delegate __sairen_workspace __sairen_patch \
    __sairen_mount_view __sairen_vfs_lower __sairen_vfs_policy_source __sairen_vfs_lock __sairen_vfs_stack __sairen_vfs_capture __sairen_vfs_remove __sairen_vfs_create \
    __sairen_vfs_merge_source __sairen_vfs_queue_source __sairen_vfs_queue_kept __sairen_vfs_queue m.vfs __sairen_vfs \
    $(compgen -A function __sairen_attempt)) || return 1
  printf -v launch 'export SAIREN_AGENT_DEPTH=%q SAIREN_AGENT_ID=%q SAIREN_TRACE_RUN=%q SAIREN_TRACE_PARENT=%q SAIREN_TASK_ID=%q SAIREN_STREAM_OPTIONS_REJECTED=%q SAIREN_SPENDING=%q\n' \
    "$SAIREN_AGENT_DEPTH" "${SAIREN_AGENT_ID-}" "${SAIREN_TRACE_RUN-}" "${SAIREN_TRACE_PARENT-}" "${SAIREN_TASK_ID-}" "${SAIREN_STREAM_OPTIONS_REJECTED-0}" "${SAIREN_SPENDING-}"
  local args exe='/proc/$PPID/exe'
  [[ -e /proc/self/exe ]] || printf -v exe '%q' "$__sairen_exe"
  printf -v args ' %q' "$@" -p -- "$task"
  m.term job "$name" "$defs
__sairen_exe=$exe
${launch}${args# } </dev/null"
}

m.agent() {
  if (( __sairen_depth >= __sairen_max_depth )); then
    printf 'error: subagents stop at depth %d; do this work here or return it to your parent\n' "$__sairen_max_depth" >&2
    return 1
  fi
  local workspace=${__sairen_isolation:-auto} async= deliverable task flag given= note=
  local -a role=() tries=() launch=()
  while (( $# )); do
    case $1 in
      --shared|--worktree|--vfs|--snapshot|--source) workspace=${1#--} given=$1; shift ;;
      --async|--deliverable)
        if [[ ! ${2-} || $2 == --* ]]; then printf 'm.agent: missing value for %s\n' "$1" >&2; return 2; fi
        if [[ $1 == --async ]]; then async=$2; else deliverable=$2; fi
        shift 2 ;;
      --async=*) async=${1#*=}; [[ $async ]] || { printf 'm.agent: missing job name\n' >&2; return 2; }; shift ;;
      --deliverable=*) deliverable=${1#*=}; shift ;;
      --attempts|--verify|--attempt-timeout)
        if [[ ! ${2-} ]]; then printf 'm.agent: missing value for %s\n' "$1" >&2; return 2; fi
        tries+=("$1=$2"); shift 2 ;;
      --attempts=*|--verify=*|--attempt-timeout=*|--keep) tries+=("$1"); shift ;;
      --role|--model|--provider|--thinking) role+=("--sairen-${1#--}" "${2-}"); shift; if (( $# )); then shift; fi ;;
      --role=*|--model=*|--provider=*|--thinking=*) flag=${1%%=*}; role+=("--sairen-${flag#--}" "${1#*=}"); shift ;;
      *) break ;;
    esac
  done
  if (( ${#tries[@]} )); then
    if ! declare -F __sairen_attempts_options >/dev/null; then
      printf 'm.agent: %s needs --attempts N\n' "${tries[0]%%=*}" >&2; return 2
    fi
    __sairen_attempts_options || return
  fi
  deliverable=${deliverable-answer}
  case $deliverable in
    answer) ;;
    patch)
      # Never allow auto's non-Git fallback to mutate the caller's files.
      if [[ $workspace == auto ]]; then
        if ! git rev-parse --show-toplevel >/dev/null 2>&1; then
          printf 'm.agent: patch outside Git requires --vfs or --snapshot\n' >&2; return 2
        fi
        if [[ $(bwrap --help 2>/dev/null) == *--overlay-src* ]]; then workspace=vfs; else workspace=worktree; fi
      elif [[ $workspace == shared ]]; then
        printf 'm.agent: patch requires isolation, not --shared\n' >&2; return 2
      fi ;;
    *) printf 'm.agent: --deliverable expects answer or patch\n' >&2; return 2 ;;
  esac
  if (( ! ${#launch[@]} )); then launch=(__sairen_delegate "$workspace" "$deliverable"); fi
  local -x SAIREN_AGENT_DEPTH=$((__sairen_depth + 1))
  if [[ $async || $deliverable == patch || ${__sairen_scope-} ]]; then
    if (( $# )); then task=$*; else task=$(cat) || return 1; fi
    if [[ ! ${task//[[:space:]]/} ]]; then printf 'm.agent: missing task\n' >&2; return 2; fi
    if [[ ${__sairen_scope-} ]]; then
      task+=$'\n\nParent acceptance criteria (context only, not additional assignments). Report only your part; the parent must recheck results:'"$__sairen_scope"
    fi
    if [[ $deliverable == patch ]]; then
      task+=$'\n\nDeliverable: make file changes in your isolated workspace and report them. An answer alone fails.'$note
    fi
    if [[ $async ]]; then
      __sairen_delegate_job "$async" "$task" "${launch[@]}" "${__sairen_agent_args[@]}" "${role[@]}"
      return
    fi
    set -- "$task"
  fi
  if (( $# )); then set -- -- "$*"; fi
  "${launch[@]}" "${__sairen_agent_args[@]}" "${role[@]}" -p "$@"
}

# Compare actual files, not a child claim, index updates or overlay copy-ups.
# Report the retained workspace, not a potentially sensitive patch in chat.
__sairen_patch() {
  local files= rc=0
  case $1 in
    worktree)
      git -C "$2" diff --quiet --no-ext-diff "$3" -- || rc=$?
      if (( rc == 1 )); then return 0; fi
      if (( rc == 0 )); then files=$(git -C "$2" ls-files --others --exclude-standard) || rc=$?; fi ;;
    vfs) files=$(m.vfs diff "$2") || rc=$? ;;
    empty) ;;
  esac
  if (( rc != 0 )); then printf 'm.agent: cannot verify patch deliverable\n' >&2; return 1; fi
  if [[ ! $files ]]; then printf 'm.agent: patch deliverable missing: no file changes\n' >&2; return 1; fi
}
