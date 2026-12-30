# Only the project gets a new mount. Preserve the host paths, devices,
# process group, stdin and progress fd used by the rest of the harness.
__mcode_mount_view() {
  local layer=$1 root=$2 cwd=$3 status=0
  shift 3
  local lower=$root
  local -a binds=()
  if [[ $view == snapshot ]]; then
    lower=$layer/base
    binds+=(--ro-bind "$lower" "$lower")
  fi
  if [[ ${action-} == diff ]]; then
    # Two sibling mounts give Git stable relative names and keep both views
    # under the same lock. Never inspect the raw OverlayFS whiteouts.
    mkdir -p "$layer/a" "$layer/b" || return 1
    binds+=(--ro-bind "$lower" "$layer/a")
    root=$layer/b
    cwd=$layer
  fi
  MCODE_VFS_ID=${layer##*.} command bwrap --die-with-parent --dev-bind / / "${binds[@]}" \
    --overlay-src "$lower" --overlay "$layer/upper" "$layer/work" "$root" \
    --chdir "$cwd" -- "$@" || status=$?
  # OverlayFS creates a mode-000 internal work directory. Make it removable
  # after unmount, including when the caller later discards a retained layer.
  if [[ -d $layer/work/work && ! -L $layer/work/work ]]; then
    chmod u+rwx "$layer/work/work" || return 1
  fi
  return "$status"
}

# Keep the directory descriptor locked in the caller's subshell through
# unmount or removal. A crash releases the lock without leaving a busy flag.
__mcode_vfs_lock() {
  exec {lock}<"$layer" || return 1
  command flock -n "$lock" || {
    printf 'm.vfs: workspace %s is busy or cannot be locked\n' "${layer##*.}" >&2
    return 1
  }
}

# Full copies are opt-in. Refuse large trees before consuming /tmp, including
# ignored caches and local Git objects. Keep symlinks as links, not targets.
__mcode_vfs_capture() {
  [[ $view == snapshot ]] || return 0
  local size
  size=$(command du -sb -- "$root") || return 1
  if (( ${size%%[[:space:]]*} > 536870912 )); then
    printf 'm.vfs: snapshot exceeds 512 MiB including ignored files; use a live workspace\n' >&2
    return 1
  fi
  command cp -a --reflink=auto -- "$root" "$layer/base"
}

__mcode_vfs_create() {
  local registration=register
  if [[ $view == snapshot ]]; then registration=snapshot; fi
  if [[ $root != /* || $root == / || $root == /tmp ]]; then
    printf 'm.vfs: cannot overlay %q\n' "$root" >&2
    return 1
  fi
  layer=$(mktemp -d /tmp/mcode-vfs.XXXXXXXXXX) || return 1
  if ! __mcode_vfs_lock || ! mkdir "$layer/upper" "$layer/work" ||
     ! printf '%s\0' "$root" > "$layer/root" ||
     ! __mcode_vfs_capture ||
     ! "$__mcode_exe" --mcode-tool vfs "$registration" "${layer##*.}" "$root"; then
    rm -rf -- "$layer"
    return 1
  fi
}

# Only the merged mount interprets deletion markers and opaque directories.
m.vfs() (
  set -o pipefail
  local root layer lock id action=run view=live
  case ${1-} in
    list|inspect) "$__mcode_exe" --mcode-tool vfs "$@"; return ;;
    create)
      if [[ $# == 2 && $2 == --snapshot ]]; then view=snapshot; elif (( $# != 1 )); then return 2; fi
      root=$(git rev-parse --show-toplevel 2>/dev/null || pwd -P) || return 1
      __mcode_vfs_create || return 1
      printf '%s\n' "${layer##*.}"
      return ;;
    diff|destroy|run) action=$1; shift ;;
  esac
  id=${1-}; id=${id#/tmp/mcode-vfs.}
  if [[ $action == diff && $# != 1 && ! ( $# == 2 && $2 == -p ) ]] ||
     [[ ! $id =~ ^[a-zA-Z0-9]{10}$ ]] ||
     [[ $action == destroy && $# != 1 || $action == run && $# -lt 2 ]]; then
    printf 'usage: m.vfs create [--snapshot] | list | inspect ID | [run] ID COMMAND... | diff ID [-p] | destroy ID\n' >&2
    return 2
  fi
  layer=/tmp/mcode-vfs.$id
  [[ -d $layer && -O $layer && ! -L $layer ]] || { printf 'm.vfs: unknown workspace %s\n' "$id" >&2; return 1; }
  __mcode_vfs_lock || return 1
  # Older, unregistered layers can still be reviewed by full path only.
  if [[ $action != run || $1 != "$layer" || -e $layer/registry.json || -e $layer/base ]]; then
    view=$("$__mcode_exe" --mcode-tool vfs mode "$id") || return 1
  fi
  if [[ $action == destroy ]]; then
    rm -rf --one-file-system -- "$layer"
    return
  fi
  shift
  IFS= read -r -d '' root < "$layer/root" || return 1
  [[ -d $root && $root == /* && $root != / && $root != /tmp ]] || return 1
  if [[ $action == diff ]]; then
    # Normalize Git's differences-found exit code *inside* the namespace,
    # never converting a failed Bubblewrap launch into an empty diff.
    __mcode_mount_view "$layer" "$root" "$root" bash -c '
      unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_PREFIX
      export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
      format=--name-status
      if [[ $1 == -p ]]; then format=--patch; fi
      git diff --no-index --no-ext-diff --no-textconv --no-renames --no-color --no-prefix "$format" -- a b ":(exclude).git" || [[ $? == 1 ]]
    ' diff "${1-}" | command sed -E $'s/^([ADMT]\t"?)[ab]\\//\\1/'
    return
  fi
  __mcode_mount_view "$layer" "$root" "$root" "$@"
)

__mcode_vfs() {
  local root=$1 layer lock cwd changed status=0 action=run view=live
  if [[ ${mode-} == snapshot ]]; then view=snapshot; fi
  shift
  # A new user namespace cannot necessarily follow the parent agent’s
  # /proc/PID/exe. Pin that exact executable before crossing the boundary.
  local bin
  if [[ $1 == /proc/+([0-9])/exe ]]; then
    exec {bin}<"$1" || return 1
    shift
    set -- "/proc/self/fd/$bin" "$@"
  fi
  cwd=$(pwd -P) || return 1
  if [[ $root == / || $root == /tmp || $cwd/ != "$root/"* ]]; then
    printf 'm.agent: cannot overlay this workspace: %q\n' "$root" >&2
    return 1
  fi
  __mcode_vfs_create || return 1
  __mcode_mount_view "$layer" "$root" "$cwd" "$@" || status=$?
  if changed=$(command find "$layer/upper" -mindepth 1 -print -quit) && [[ -z $changed ]]; then
    rm -rf -- "$layer" || return 1
    if [[ ${__mcode_deliverable-} == patch && $status == 0 ]]; then
      __mcode_patch empty || status=$?
    fi
  else
    printf '\n[m.agent kept VFS: %s; review with m.vfs %s COMMAND; not merged]\n' "$layer" "${layer##*.}"
    if [[ ${__mcode_deliverable-} == patch && $status == 0 ]]; then
      # m.vfs diff reacquires the same workspace lock.
      exec {lock}<&- || return 1
      __mcode_patch vfs "${layer##*.}" || status=$?
    fi
  fi
  return "$status"
}
