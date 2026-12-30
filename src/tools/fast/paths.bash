# Single paths, with an optional literal basename suffix. Leave option
# parsing and diagnostics to the original command, with argv intact.
if __pengu_install basename; then
basename() {
  case $- in *x*) { local -; set +x; } 2>/dev/null ;; esac
  if ! __pengu_system basename; then
    command basename "$@"; return
  elif [[ ${1-} == -- ]] && (( $# == 2 || $# == 3 )); then
    shift
  elif (( $# < 1 || $# > 2 )) || [[ $1 == -* || ${2-} == -* ]]; then
    command basename "$@"; return
  fi
  local __pengu_base=$1
  # Remove the run of slashes after the last non-slash byte.
  if [[ $1 == */ ]]; then
    __pengu_base=${1%"${1##*[!/]}"}
    if [[ ! $__pengu_base ]]; then builtin printf '/\n'; return; fi
  fi
  __pengu_base=${__pengu_base##*/}
  if (( $# == 2 )) && [ "$__pengu_base" != "$2" ]; then
    __pengu_base=${__pengu_base%"$2"}
  fi
  builtin printf '%s\n' "$__pengu_base"
}
fi

if __pengu_install dirname; then
dirname() {
  case $- in *x*) { local -; set +x; } 2>/dev/null ;; esac
  if ! __pengu_system dirname; then
    command dirname "$@"; return
  elif [[ ${1-} == -- ]] && (( $# == 2 )); then
    shift
  elif (( $# != 1 )) || [[ $1 == -* ]]; then
    command dirname "$@"; return
  fi
  local __pengu_dir=$1
  if [[ $1 == */ ]]; then
    __pengu_dir=${1%"${1##*[!/]}"}
    if [[ ! $__pengu_dir ]]; then builtin printf '/\n'; return; fi
  fi
  if [[ $__pengu_dir != */* ]]; then builtin printf '.\n'; return; fi
  __pengu_dir=${__pengu_dir%/*}
  if [[ $__pengu_dir == */ ]]; then
    __pengu_dir=${__pengu_dir%"${__pengu_dir##*[!/]}"}
  fi
  builtin printf '%s\n' "${__pengu_dir:-/}"
}
fi
