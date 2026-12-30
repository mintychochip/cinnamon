# Single paths, with an optional literal basename suffix. Leave option
# parsing and diagnostics to the original command, with argv intact.
if __cinnamon_install basename; then
basename() {
  case $- in *x*) { local -; set +x; } 2>/dev/null ;; esac
  if ! __cinnamon_system basename; then
    command basename "$@"; return
  elif [[ ${1-} == -- ]] && (( $# == 2 || $# == 3 )); then
    shift
  elif (( $# < 1 || $# > 2 )) || [[ $1 == -* || ${2-} == -* ]]; then
    command basename "$@"; return
  fi
  local __cinnamon_base=$1
  # Remove the run of slashes after the last non-slash byte.
  if [[ $1 == */ ]]; then
    __cinnamon_base=${1%"${1##*[!/]}"}
    if [[ ! $__cinnamon_base ]]; then builtin printf '/\n'; return; fi
  fi
  __cinnamon_base=${__cinnamon_base##*/}
  if (( $# == 2 )) && [ "$__cinnamon_base" != "$2" ]; then
    __cinnamon_base=${__cinnamon_base%"$2"}
  fi
  builtin printf '%s\n' "$__cinnamon_base"
}
fi

if __cinnamon_install dirname; then
dirname() {
  case $- in *x*) { local -; set +x; } 2>/dev/null ;; esac
  if ! __cinnamon_system dirname; then
    command dirname "$@"; return
  elif [[ ${1-} == -- ]] && (( $# == 2 )); then
    shift
  elif (( $# != 1 )) || [[ $1 == -* ]]; then
    command dirname "$@"; return
  fi
  local __cinnamon_dir=$1
  if [[ $1 == */ ]]; then
    __cinnamon_dir=${1%"${1##*[!/]}"}
    if [[ ! $__cinnamon_dir ]]; then builtin printf '/\n'; return; fi
  fi
  if [[ $__cinnamon_dir != */* ]]; then builtin printf '.\n'; return; fi
  __cinnamon_dir=${__cinnamon_dir%/*}
  if [[ $__cinnamon_dir == */ ]]; then
    __cinnamon_dir=${__cinnamon_dir%"${__cinnamon_dir##*[!/]}"}
  fi
  builtin printf '%s\n' "${__cinnamon_dir:-/}"
}
fi
