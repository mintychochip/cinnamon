# The synchronous and job paths share the same launch, error and retention rules.
__cinnamon_delegate() {
  local workspace=$1 __cinnamon_deliverable=$2 err status=0
  shift 2
  err=$(mktemp) || return 1
  __cinnamon_workspace "$workspace" "$__cinnamon_exe" --cinnamon-agent "$@" 2>"$err" || status=$?
  if (( status != 0 )); then tail -c 8192 "$err" >&2; fi
  rm -f "$err"
  return "$status"
}

__cinnamon_delegate_job() {
  # An existing tmux server may live outside this mount namespace. Never
  # dispatch from a parent overlay into the host checkout by accident.
  if [[ ${CINNAMON_VFS_ID-} ]]; then
    printf "m.agent: --async inside VFS is unsupported; use a synchronous child\n" >&2
    return 2
  fi
  local name=$1 task=$2 defs launch
  shift 2
  # A job starts a clean Bash, without script functions or agent ancestry.
  # Its parent is the cinnamon job runner, still alive even after a rebuild.
  defs=$(declare -f __cinnamon_delegate __cinnamon_workspace __cinnamon_patch \
    __cinnamon_mount_view __cinnamon_vfs_lock __cinnamon_vfs_capture __cinnamon_vfs_remove __cinnamon_vfs_create m.vfs __cinnamon_vfs) || return 1
  printf -v launch 'export CINNAMON_AGENT_DEPTH=%q CINNAMON_AGENT_ID=%q CINNAMON_TRACE_RUN=%q CINNAMON_TRACE_PARENT=%q CINNAMON_TASK_ID=%q CINNAMON_STREAM_OPTIONS_REJECTED=%q\n' \
    "$CINNAMON_AGENT_DEPTH" "${CINNAMON_AGENT_ID-}" "${CINNAMON_TRACE_RUN-}" "${CINNAMON_TRACE_PARENT-}" "${CINNAMON_TASK_ID-}" "${CINNAMON_STREAM_OPTIONS_REJECTED-0}"
  local args
  printf -v args ' %q' "$@" -p -- "$task"
  # The runner outlives the session that started the job, so Linux names
  # the binary through it. Elsewhere the real path has to do.
  local exe_line
  printf -v exe_line '__cinnamon_exe=/proc/$PPID/exe; [ -e "$__cinnamon_exe" ] || __cinnamon_exe=%q\n' "$__cinnamon_exe"
  m.term job "$name" "$defs
$exe_line${launch}__cinnamon_delegate$args </dev/null"
}

m.agent() {
  if (( __cinnamon_depth >= __cinnamon_max_depth )); then
    printf 'error: subagents stop at depth %d; do this work here or return it to your parent\n' "$__cinnamon_max_depth" >&2
    return 1
  fi
  local workspace=${__cinnamon_isolation:-auto} async= deliverable=answer task flag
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
      --role|--model|--provider|--thinking) role+=("--cinnamon-${1#--}" "${2-}"); shift; if (( $# )); then shift; fi ;;
      --role=*|--model=*|--provider=*|--thinking=*) flag=${1%%=*}; role+=("--cinnamon-${flag#--}" "${1#*=}"); shift ;;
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
  local -x CINNAMON_AGENT_DEPTH=$((__cinnamon_depth + 1))
  if [[ $async || $deliverable == patch || ${__cinnamon_scope-} ]]; then
    if (( $# )); then task=$*; else task=$(cat) || return 1; fi
    if [[ ! ${task//[[:space:]]/} ]]; then printf 'm.agent: missing task\n' >&2; return 2; fi
    if [[ ${__cinnamon_scope-} ]]; then
      task+=$'\n\nParent acceptance criteria (context only, not additional assignments). Report only your part; the parent must recheck results:'"$__cinnamon_scope"
    fi
    if [[ $deliverable == patch ]]; then
      task+=$'\n\nDeliverable: make file changes in your isolated workspace and report them. An answer alone fails.'
    fi
    if [[ $async ]]; then
      __cinnamon_delegate_job "$async" "$task" "$workspace" "$deliverable" ${__cinnamon_agent_args[@]+"${__cinnamon_agent_args[@]}"} ${role[@]+"${role[@]}"}
      return
    fi
    set -- "$task"
  fi
  if (( $# )); then set -- -- "$*"; fi
  __cinnamon_delegate "$workspace" "$deliverable" ${__cinnamon_agent_args[@]+"${__cinnamon_agent_args[@]}"} ${role[@]+"${role[@]}"} -p "$@"
}

# Compare actual files, not a child claim, index updates or overlay copy-ups.
# Report the retained workspace, not a potentially sensitive patch in chat.
__cinnamon_patch() {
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
