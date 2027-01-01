# Single paths, with an optional literal basename suffix. Leave option
# parsing and diagnostics to the original command, with argv intact.
if __sairen_install basename; then
basename() {
  case $- in *x*) { local -; set +x; } 2>/dev/null ;; esac
  if ! __sairen_system basename; then
    command basename "$@"; return
  elif [[ ${1-} == -- ]] && (( $# == 2 || $# == 3 )); then
    shift
  elif (( $# < 1 || $# > 2 )) || [[ $1 == -* || ${2-} == -* ]]; then
    command basename "$@"; return
  fi
  local __sairen_base=$1
  # Remove the run of slashes after the last non-slash byte.
  if [[ $1 == */ ]]; then
    __sairen_base=${1%"${1##*[!/]}"}
    if [[ ! $__sairen_base ]]; then builtin printf '/\n'; return; fi
  fi
  __sairen_base=${__sairen_base##*/}
  if (( $# == 2 )) && [ "$__sairen_base" != "$2" ]; then
    __sairen_base=${__sairen_base%"$2"}
  fi
  builtin printf '%s\n' "$__sairen_base"
}
fi

if __sairen_install dirname; then
dirname() {
  case $- in *x*) { local -; set +x; } 2>/dev/null ;; esac
  if ! __sairen_system dirname; then
    command dirname "$@"; return
  elif [[ ${1-} == -- ]] && (( $# == 2 )); then
    shift
  elif (( $# != 1 )) || [[ $1 == -* ]]; then
    command dirname "$@"; return
  fi
  local __sairen_dir=$1
  if [[ $1 == */ ]]; then
    __sairen_dir=${1%"${1##*[!/]}"}
    if [[ ! $__sairen_dir ]]; then builtin printf '/\n'; return; fi
  fi
  if [[ $__sairen_dir != */* ]]; then builtin printf '.\n'; return; fi
  __sairen_dir=${__sairen_dir%/*}
  if [[ $__sairen_dir == */ ]]; then
    __sairen_dir=${__sairen_dir%"${__sairen_dir##*[!/]}"}
  fi
  builtin printf '%s\n' "${__sairen_dir:-/}"
}
fi
