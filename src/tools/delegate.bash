# The synchronous and job paths share the same launch, error and retention rules.
__pengu_delegate() {
  local workspace=$1 __pengu_deliverable=$2 err status=0
  shift 2
  err=$(mktemp) || return 1
  __pengu_workspace "$workspace" "$__pengu_exe" --pengu-agent "$@" 2>"$err" || status=$?
  if (( status != 0 )); then tail -c 8192 "$err" >&2; fi
  rm -f "$err"
  return "$status"
}

__pengu_delegate_job() {
  # An existing tmux server may live outside this mount namespace. Never
  # dispatch from a parent overlay into the host checkout by accident.
  if [[ ${PENGU_VFS_ID-} ]]; then
    printf "m.agent: --async inside VFS is unsupported; use a synchronous child\n" >&2
    return 2
  fi
  local name=$1 task=$2 defs launch
  shift 2
  # A job starts a clean Bash, without script functions or agent ancestry.
  # Its parent is the pengu job runner, still alive even after a rebuild.
  defs=$(declare -f __pengu_delegate __pengu_workspace __pengu_patch \
    __pengu_mount_view __pengu_vfs_lock __pengu_vfs_capture __pengu_vfs_remove __pengu_vfs_create m.vfs __pengu_vfs) || return 1
  printf -v launch 'export PENGU_AGENT_DEPTH=%q PENGU_AGENT_ID=%q PENGU_TRACE_RUN=%q PENGU_TRACE_PARENT=%q PENGU_TASK_ID=%q PENGU_STREAM_OPTIONS_REJECTED=%q\n' \
    "$PENGU_AGENT_DEPTH" "${PENGU_AGENT_ID-}" "${PENGU_TRACE_RUN-}" "${PENGU_TRACE_PARENT-}" "${PENGU_TASK_ID-}" "${PENGU_STREAM_OPTIONS_REJECTED-0}"
  local args
  printf -v args ' %q' "$@" -p -- "$task"
  m.term job "$name" "$defs
__pengu_exe=/proc/\$PPID/exe
${launch}__pengu_delegate$args </dev/null"
}

m.agent() {
  if (( __pengu_depth >= __pengu_max_depth )); then
    printf 'error: subagents stop at depth %d; do this work here or return it to your parent\n' "$__pengu_max_depth" >&2
    return 1
  fi
  local workspace=${__pengu_isolation:-auto} async= deliverable=answer task flag
  local -a role=()
  while (( $# )); do
    case $1 in
      --shared|--worktree|--vfs|--snapshot|--source) workspace=${1#--}; shift ;;
      --async|--deliverable)
        if [[ ! ${2-} || $2 == --* ]]; then printf 'm.agent: missing value for %s\n' "$1" >&2; return 2; fi
        if [[ $1 == --async ]]; then async=$2; else deliverable=$2; fi
        shift 2 ;;
      --async=*) async=${1#*=}; [[ $async ]] || { printf 'm.agent: missing job name\n' >&2; return 2; }; shift ;;
      --deliverable=*) deliverable=${1#*=}; shift ;;
      --role|--model|--provider|--thinking) role+=("--pengu-${1#--}" "${2-}"); shift; if (( $# )); then shift; fi ;;
      --role=*|--model=*|--provider=*|--thinking=*) flag=${1%%=*}; role+=("--pengu-${flag#--}" "${1#*=}"); shift ;;
      *) break ;;
    esac
  done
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
  local -x PENGU_AGENT_DEPTH=$((__pengu_depth + 1))
  if [[ $async || $deliverable == patch || ${__pengu_scope-} ]]; then
    if (( $# )); then task=$*; else task=$(cat) || return 1; fi
    if [[ ! ${task//[[:space:]]/} ]]; then printf 'm.agent: missing task\n' >&2; return 2; fi
    if [[ ${__pengu_scope-} ]]; then
      task+=$'\n\nParent acceptance criteria (context only, not additional assignments). Report only your part; the parent must recheck results:'"$__pengu_scope"
    fi
    if [[ $deliverable == patch ]]; then
      task+=$'\n\nDeliverable: make file changes in your isolated workspace and report them. An answer alone fails.'
    fi
    if [[ $async ]]; then
      __pengu_delegate_job "$async" "$task" "$workspace" "$deliverable" "${__pengu_agent_args[@]}" "${role[@]}"
      return
    fi
    set -- "$task"
  fi
  if (( $# )); then set -- -- "$*"; fi
  __pengu_delegate "$workspace" "$deliverable" "${__pengu_agent_args[@]}" "${role[@]}" -p "$@"
}

# Compare actual files, not a child claim, index updates or overlay copy-ups.
# Report the retained workspace, not a potentially sensitive patch in chat.
__pengu_patch() {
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
