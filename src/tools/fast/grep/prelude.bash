if __cinnamon_install grep; then
# Keep the full option walk out of the function Bash copies on every call.
__cinnamon_grep_supported() {
  local __cinnamon_grep_pattern __cinnamon_grep_path __cinnamon_grep_flags=
  local __cinnamon_grep_arg __cinnamon_grep_words=0 __cinnamon_grep_options=1 __cinnamon_grep_count=0
  for __cinnamon_grep_arg in "$@"; do
    if (( __cinnamon_grep_count )); then
      case $__cinnamon_grep_arg in ''|*[!0-9]*) return 1 ;; esac
      __cinnamon_grep_count=0; continue
    fi
    if (( __cinnamon_grep_options )); then
      case $__cinnamon_grep_arg in
        --) __cinnamon_grep_options=0; continue ;;
        -?*)
          case $__cinnamon_grep_arg in
            -*[!nFqclLivErABC0-9]*|-[0-9]*|-*[nFqclLivEr][0-9]*) return 1 ;;
            -*[ABC]) __cinnamon_grep_count=1 ;;
          esac
          __cinnamon_grep_flags+=$__cinnamon_grep_arg
          continue ;;
      esac
    fi
    case $(( ++__cinnamon_grep_words )) in
      1) __cinnamon_grep_pattern=$__cinnamon_grep_arg ;;
      2) __cinnamon_grep_path=$__cinnamon_grep_arg ;;
      *) return 1 ;;
    esac
  done
  (( __cinnamon_grep_words == 2 && ! __cinnamon_grep_count )) || return 1
  if [[ $__cinnamon_grep_flags == *r* ]]; then
    [[ -d $__cinnamon_grep_path ]] || return 1
  else
    [[ -f $__cinnamon_grep_path ]] || return 1
  fi
    [[ $__cinnamon_grep_path != - && $__cinnamon_grep_pattern != *$'\n'* &&
       ( $__cinnamon_grep_flags == *[FE]* || $__cinnamon_grep_pattern != *[.\*\[\\]* ) ]]
}
grep() {
  case $- in *x*) { local -; set +x; } 2>/dev/null ;; esac
  if (( $# < 2 )) || ! __cinnamon_system grep; then command grep "$@"; return; fi
  # Skip the option walk for pattern/file and one simple flag group.
  if (( $# == 2 )); then
    case $1 in -?*|*[.\*\[\\$'\n']*) command grep "$@"; return ;; esac
    if [[ $2 == -* || ! -f $2 ]]; then command grep "$@"; return; fi
  elif (( $# == 3 )) && [[ $1 == -?* && $1 != -*[!nFqclLiv]* ]]; then
    if [[ $2 == -?* || $3 == -* || ! -f $3 || $2 == *$'\n'* ||
          ( $1 != *F* && $2 == *[.\*\[\\]* ) ]]; then
      command grep "$@"; return
    fi
  elif ! __cinnamon_grep_supported "$@"; then
    command grep "$@"; return
  fi

  "$__cinnamon_exe" --cinnamon-tool shell-grep "$@" || {
    case $? in
      125) command grep "$@" ;;
      *) return "$?" ;;
    esac
  }
}
fi
