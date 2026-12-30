__mcode_delegate() {
  local workspace=$1 __mcode_deliverable=$2 err status=0
  shift 2
  err=$(mktemp) || return 1
  __mcode_workspace "$workspace" "$__mcode_exe" --mcode-agent "$@" 2>"$err" || status=$?
  if (( status != 0 )); then tail -c 8192 "$err" >&2; fi
  rm -f "$err"
  return "$status"
}

m.agent() {
  if (( __mcode_depth >= __mcode_max_depth )); then
    printf 'error: subagents stop at depth %d; do this work here or return it to your parent\n' "$__mcode_max_depth" >&2
    return 1
  fi
  local workspace=${__mcode_isolation:-auto} deliverable=answer task flag
  local -a role=()
  while (( $# )); do
    case $1 in
      --shared|--worktree|--vfs|--snapshot) workspace=${1#--}; shift ;;
      --deliverable=*) deliverable=${1#*=}; shift ;;
      --role|--model|--provider|--thinking) role+=("--mcode-${1#--}" "${2-}"); shift; if (( $# )); then shift; fi ;;
      --role=*|--model=*|--provider=*|--thinking=*) flag=${1%%=*}; role+=("--mcode-${flag#--}" "${1#*=}"); shift ;;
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
  local -x MCODE_AGENT_DEPTH=$((__mcode_depth + 1))
  if [[ $deliverable == patch ]]; then
    if (( $# )); then task=$*; else task=$(cat) || return 1; fi
    if [[ ! ${task//[[:space:]]/} ]]; then printf 'm.agent: missing task\n' >&2; return 2; fi
    if [[ $deliverable == patch ]]; then
      task+=$'\n\nDeliverable: make file changes in your isolated workspace and report them. An answer alone fails.'
    fi
    set -- "$task"
  fi
  if (( $# )); then set -- -- "$*"; fi
  __mcode_delegate "$workspace" "$deliverable" "${__mcode_agent_args[@]}" "${role[@]}" -p "$@"
}

# Compare actual files, not a child claim, index updates or overlay copy-ups.
# Report the retained workspace, not a potentially sensitive patch in chat.
__mcode_patch() {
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
