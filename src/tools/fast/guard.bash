readonly __pengu_fast_path=${PATH-}
# Resolve once with Bash's own cache. Respect wrappers on the original PATH,
# per-command PATH assignments, and later `hash -p` overrides.
__pengu_system() {
  [ "${PATH-}" = "$__pengu_fast_path" ] || return 1
  [ "${BASH_CMDS[$1]-}" = "/usr/bin/$1" ] || [ "${BASH_CMDS[$1]-}" = "/bin/$1" ]
}
# hash ignores names already bound to functions, so resolve before installing.
__pengu_install() {
  if declare -F "$1" >/dev/null; then return 1; fi
  if [[ ! ${BASH_CMDS[$1]-} ]]; then builtin hash "$1" 2>/dev/null || return 1; fi
  __pengu_system "$1"
}
