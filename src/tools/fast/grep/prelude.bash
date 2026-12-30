if __noah_install grep; then
# Keep the full option walk out of the function Bash copies on every call.
__noah_grep_supported() {
  local __noah_grep_pattern __noah_grep_path __noah_grep_flags=
  local __noah_grep_arg __noah_grep_words=0 __noah_grep_options=1 __noah_grep_count=0
  for __noah_grep_arg in "$@"; do
    if (( __noah_grep_count )); then
      case $__noah_grep_arg in ''|*[!0-9]*) return 1 ;; esac
      __noah_grep_count=0; continue
    fi
    if (( __noah_grep_options )); then
      case $__noah_grep_arg in
        --) __noah_grep_options=0; continue ;;
        -?*)
          case $__noah_grep_arg in
            -*[!nFqclLivABC0-9]*|-[0-9]*|-*[nFqclLiv][0-9]*) return 1 ;;
            -*[ABC]) __noah_grep_count=1 ;;
          esac
          __noah_grep_flags+=$__noah_grep_arg
          continue ;;
      esac
    fi
    case $(( ++__noah_grep_words )) in
      1) __noah_grep_pattern=$__noah_grep_arg ;;
      2) __noah_grep_path=$__noah_grep_arg ;;
      *) return 1 ;;
    esac
  done
  (( __noah_grep_words == 2 && ! __noah_grep_count )) &&
    [[ $__noah_grep_path != - && $__noah_grep_pattern != *$'\n'* &&
       ( $__noah_grep_flags == *F* || $__noah_grep_pattern != *[.\*\[\\]* ) &&
       -f $__noah_grep_path ]]
}
grep() {
  case $- in *x*) { local -; set +x; } 2>/dev/null ;; esac
  if (( $# < 2 )) || ! __noah_system grep; then command grep "$@"; return; fi
  # Skip the option walk for pattern/file and one simple flag group.
  if (( $# == 2 )); then
    case $1 in -?*|*[.\*\[\\$'\n']*) command grep "$@"; return ;; esac
    if [[ $2 == -* || ! -f $2 ]]; then command grep "$@"; return; fi
  elif (( $# == 3 )) && [[ $1 == -?* && $1 != -*[!nFqclLiv]* ]]; then
    if [[ $2 == -?* || $3 == -* || ! -f $3 || $2 == *$'\n'* ||
          ( $1 != *F* && $2 == *[.\*\[\\]* ) ]]; then
      command grep "$@"; return
    fi
  elif ! __noah_grep_supported "$@"; then
    command grep "$@"; return
  fi

  "$__noah_exe" --noah-tool shell-grep "$@" || {
    case $? in
      125) command grep "$@" ;;
      *) return "$?" ;;
    esac
  }
}
fi
