# Single paths, with an optional literal basename suffix. Leave option
# parsing and diagnostics to the original command, with argv intact.
if __noah_install basename; then
basename() {
  case $- in *x*) { local -; set +x; } 2>/dev/null ;; esac
  if ! __noah_system basename; then
    command basename "$@"; return
  elif [[ ${1-} == -- ]] && (( $# == 2 || $# == 3 )); then
    shift
  elif (( $# < 1 || $# > 2 )) || [[ $1 == -* || ${2-} == -* ]]; then
    command basename "$@"; return
  fi
  local __noah_base=$1
  # Remove the run of slashes after the last non-slash byte.
  if [[ $1 == */ ]]; then
    __noah_base=${1%"${1##*[!/]}"}
    if [[ ! $__noah_base ]]; then builtin printf '/\n'; return; fi
  fi
  __noah_base=${__noah_base##*/}
  if (( $# == 2 )) && [ "$__noah_base" != "$2" ]; then
    __noah_base=${__noah_base%"$2"}
  fi
  builtin printf '%s\n' "$__noah_base"
}
fi

if __noah_install dirname; then
dirname() {
  case $- in *x*) { local -; set +x; } 2>/dev/null ;; esac
  if ! __noah_system dirname; then
    command dirname "$@"; return
  elif [[ ${1-} == -- ]] && (( $# == 2 )); then
    shift
  elif (( $# != 1 )) || [[ $1 == -* ]]; then
    command dirname "$@"; return
  fi
  local __noah_dir=$1
  if [[ $1 == */ ]]; then
    __noah_dir=${1%"${1##*[!/]}"}
    if [[ ! $__noah_dir ]]; then builtin printf '/\n'; return; fi
  fi
  if [[ $__noah_dir != */* ]]; then builtin printf '.\n'; return; fi
  __noah_dir=${__noah_dir%/*}
  if [[ $__noah_dir == */ ]]; then
    __noah_dir=${__noah_dir%"${__noah_dir##*[!/]}"}
  fi
  builtin printf '%s\n' "${__noah_dir:-/}"
}
fi
