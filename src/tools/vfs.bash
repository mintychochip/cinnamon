# Only the project gets a new mount. Preserve the host paths, devices,
# process group, stdin and progress fd used by the rest of the harness.
__cinnamon_mount_view() {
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
  if [[ ${action-} == merge ]]; then
    # Keep the original parent visible at its real path, not under the overlay.
    root=$merged
    cwd=$layer
  fi
  CINNAMON_VFS_ID=${layer##*.} command bwrap --die-with-parent --dev-bind / / "${binds[@]}" \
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
__cinnamon_vfs_lock() {
  exec {lock}<"$layer" || return 1
  command flock -n "$lock" || {
    printf 'm.vfs: workspace %s is busy or cannot be locked\n' "${layer##*.}" >&2
    return 1
  }
}

# Full copies are opt-in. Refuse large trees before consuming /tmp, including
# ignored caches and local Git objects. Keep symlinks as links, not targets.
__cinnamon_vfs_capture() {
  if [[ $view == source ]]; then
    # Stream names, never Git blobs. Extra excludes apply only to untracked
    # paths. A tracked directory may now be a link outside the work tree.
    (
      set -o pipefail
      cd -P -- "$root" && [[ $PWD == "$root" ]] || exit 1
      git ls-files -z --cached --others --deduplicate --exclude-standard \
        -x '.zig-cache/' -x 'zig-out/' -x 'zig-pkg/' -x 'node_modules/' \
        -x '__pycache__/' -x '.cache/' -x 'target/' -x 'build/' -x 'dist/' |
        python3 -I - "$layer/base" 3<&0 <<'PY'
import os, stat, sys

base = os.fsencode(sys.argv[1])
remaining = 512 * 1024 * 1024
folders = {}

# Charge at least one block per entry, including empty files and directories.
def charge(size=0):
    global remaining
    remaining -= max(4096, (size + 4095) // 4096 * 4096)
    if remaining < 0:
        raise ValueError('source snapshot exceeds 512 MiB')


def names():
    tail = b''
    while chunk := os.read(3, 65536):
        *paths, tail = (tail + chunk).split(b'\0')
        yield from paths
        if len(tail) >= 4096:
            raise ValueError('overlong Git path')
    if tail:
        raise ValueError('truncated Git path')


def copy(path):
    if path.endswith(b"/"):
        return  # Git reports an untracked nested repository as dir/
    parts = path.split(b"/")
    *parents, name = parts
    if len(path) >= 4096 or any(p in (b'', b'.', b'..', b'.git') for p in parts):
        raise ValueError('invalid Git path: %r' % path)
    folder = base
    fd = os.open('.', os.O_DIRECTORY)
    try:
        try:
            for part in parents:
                nxt = os.open(part, os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=fd)
                os.close(fd)
                fd = nxt
                folder += b'/' + part
                if folder not in folders:
                    charge()
                    os.mkdir(folder)
                    folders[folder] = os.fstat(fd).st_mode
            info = os.stat(name, dir_fd=fd, follow_symlinks=False)
        except (FileNotFoundError, NotADirectoryError):
            return  # tracked deletion or replacement of an ancestor
        dest = folder + b'/' + name
        if stat.S_ISDIR(info.st_mode):
            return  # gitlink or a file replaced by a directory
        charge(info.st_size)
        if stat.S_ISLNK(info.st_mode):
            os.symlink(os.readlink(name, dir_fd=fd), dest)
        elif stat.S_ISREG(info.st_mode):
            src = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=fd)
            with os.fdopen(src, 'rb') as f, open(dest, 'xb') as out:
                if not os.path.samestat(info, os.fstat(src)):
                    raise ValueError('file replaced: %r' % path)
                left = info.st_size
                while left:
                    data = f.read(min(left, 1024 * 1024))
                    if not data:
                        raise ValueError('file shortened: %r' % path)
                    out.write(data)
                    left -= len(data)
                os.fchmod(out.fileno(), info.st_mode & 0o777)
        else:
            raise ValueError('unsupported file: %r' % path)
    finally:
        os.close(fd)


try:
    os.umask(0o077)
    os.mkdir(base)
    folders[base] = os.stat('.').st_mode
    for path in names():
        copy(path)
    if any(mode & 0o700 != 0o700 for mode in folders.values()):
        open(base + b".readonly", "xb").close()
    for folder in reversed(folders):
        os.chmod(folder, folders[folder] & 0o777)
except (OSError, ValueError) as e:
    sys.exit('m.vfs --source: %s' % e)
PY
    ) || return 1
    view=snapshot
    return 0
  fi
  [[ $view == snapshot ]] || return 0
  local size
  size=$(command du -sb -- "$root") || return 1
  if (( ${size%%[[:space:]]*} > 536870912 )); then
    printf 'm.vfs: snapshot exceeds 512 MiB including ignored files; use a live workspace\n' >&2
    return 1
  fi
  command cp -a --reflink=auto -- "$root" "$layer/base"
}

__cinnamon_vfs_remove() {
  # Restoring restrictive source directory modes can prevent recursive removal.
  if [[ -f $layer/base.readonly ]]; then
    find -P "$layer/base" -type d ! -perm -700 -exec chmod u+rwx -- {} \; || return 1
  fi
  rm -rf --one-file-system -- "$layer"
}

__cinnamon_vfs_create() {
  local registration=register
  if [[ $view == snapshot || $view == source ]]; then registration=snapshot; fi
  if [[ $root != /* || $root == / || $root == /tmp ]]; then
    printf 'm.vfs: cannot overlay %q\n' "$root" >&2
    return 1
  fi
  layer=$(mktemp -d /tmp/cinnamon-vfs.XXXXXXXXXX) || return 1
  if ! __cinnamon_vfs_lock || ! mkdir "$layer/upper" "$layer/work" ||
     ! printf '%s\0' "$root" > "$layer/root" ||
     ! __cinnamon_vfs_capture ||
     ! "$__cinnamon_exe" --cinnamon-tool vfs "$registration" "${layer##*.}" "$root"; then
    __cinnamon_vfs_remove
    return 1
  fi
}

# Only the merged mount interprets deletion markers and opaque directories.
m.vfs() (
  set -o pipefail
  local root layer lock id action=run view=live
  case ${1-} in
    list|inspect) "$__cinnamon_exe" --cinnamon-tool vfs "$@"; return ;;
    create)
      if [[ $# == 2 && ( $2 == --snapshot || $2 == --source ) ]]; then
        view=${2#--}
      elif (( $# != 1 )); then return 2; fi
      if ! root=$(git rev-parse --show-toplevel 2>/dev/null); then
        if [[ $view == source ]]; then
          printf "m.vfs: --source requires a Git working tree\n" >&2
          return 1
        fi
        root=$(pwd -P) || return 1
      fi
      __cinnamon_vfs_create || return 1
      printf '%s\n' "${layer##*.}"
      return ;;
    diff|merge|destroy|run) action=$1; shift ;;
  esac
  id=${1-}; id=${id#/tmp/cinnamon-vfs.}
  if [[ $action == diff && $# != 1 && ! ( $# == 2 && $2 == -p ) ]] ||
     [[ $action == merge && ( $# -lt 2 || ( $# == 2 && $2 == --apply ) ) ]] ||
     [[ ! $id =~ ^[a-zA-Z0-9]{10}$ ]] ||
     [[ $action == destroy && $# != 1 || $action == run && $# -lt 2 ]]; then
    printf 'usage: m.vfs create [--snapshot|--source] | list | inspect ID | [run] ID COMMAND... | diff ID [-p] | merge ID [--apply] PATH... | destroy ID\n' >&2
    return 2
  fi
  layer=/tmp/cinnamon-vfs.$id
  [[ -d $layer && -O $layer && ! -L $layer ]] || { printf 'm.vfs: unknown workspace %s\n' "$id" >&2; return 1; }
  __cinnamon_vfs_lock || return 1
  # Older, unregistered layers can still be reviewed by full path only.
  if [[ $action != run || $1 != "$layer" || -e $layer/registry.json || -e $layer/base ]]; then
    view=$("$__cinnamon_exe" --cinnamon-tool vfs mode "$id") || return 1
  fi
  if [[ $action == destroy ]]; then
    __cinnamon_vfs_remove
    return
  fi
  shift
  IFS= read -r -d '' root < "$layer/root" || return 1
  [[ -d $root && $root == /* && $root != / && $root != /tmp ]] || return 1
  if [[ $action == merge ]]; then
    if [[ $view != snapshot ]]; then
      printf 'm.vfs: merge requires a --snapshot workspace\n' >&2
      return 1
    fi
    local merged status=0
    merged=$(mktemp -d "$layer/merged.XXXXXXXX") || return 1
    __cinnamon_mount_view "$layer" "$root" "$root" python3 -I - "$root" "$merged" "${CINNAMON_VFS_ID-}" "$@" <<'PY' || status=$?
import contextlib, json, os, secrets, stat, subprocess, sys, tempfile

root, child, parent, *paths = sys.argv[1:]
apply = paths[0] == '--apply'
if apply:
    paths.pop(0)

# Walk every component, including the recorded absolute root. Pin each output
# directory through staging and rename; never follow a replacement symlink.
@contextlib.contextmanager
def directory(path):
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    fd = os.open('/', flags)
    try:
        for part in path.split('/')[1:]:
            nxt = os.open(part, flags, dir_fd=fd)
            os.close(fd)
            fd = nxt
        yield fd
    finally:
        os.close(fd)


def lookup(fd, name):
    try:
        return os.stat(name, dir_fd=fd, follow_symlinks=False)
    except FileNotFoundError:
        return None


def read(fd, name):
    before = lookup(fd, name)
    if before is None:
        return None, None
    if not stat.S_ISREG(before.st_mode):
        raise ValueError('regular files only')
    with os.fdopen(os.open(name, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW, dir_fd=fd), 'rb') as f:
        if not os.path.samestat(before, os.fstat(f.fileno())):
            raise ValueError('file replaced while opening')
        data = f.read()
        if stamp(before) != stamp(os.fstat(f.fileno())):
            raise ValueError('file changed while reading')
    if b'\0' in data:
        raise ValueError('binary file')
    return before, data


def stamp(s):
    if s is None:
        return None
    return s.st_dev, s.st_ino, s.st_ctime_ns, s.st_mtime_ns, s.st_size


def merge(ours, base, theirs):
    if ours == theirs or base == theirs:
        return ours
    if base == ours:
        return theirs
    with tempfile.TemporaryDirectory(dir='.') as tmp:
        for name, data in zip(('ours', 'base', 'theirs'), (ours, base, theirs)):
            with open(os.path.join(tmp, name), 'wb') as f:
                f.write(data)
        result = subprocess.run(['git', 'merge-file', '-p', 'ours', 'base', 'theirs'],
            cwd=tmp, stdout=subprocess.PIPE, env=dict(PATH=os.environ['PATH'],
                GIT_CONFIG_GLOBAL='/dev/null', GIT_CONFIG_NOSYSTEM='1'))
        if result.returncode:
            raise ValueError('conflict or git merge-file failed')
        return result.stdout


def discard(fd, tmp):
    with contextlib.suppress(FileNotFoundError):
        os.unlink(tmp, dir_fd=fd)


def check(path, fd, name, original):
    with directory(os.path.dirname(root + '/' + path)) as current:
        if (not os.path.samestat(os.fstat(fd), os.fstat(current)) or
                stamp(lookup(current, name)) != stamp(original)):
            raise ValueError('stale parent; retry merge')


path = None
try:
    with open('registry.json') as f:
        record = json.load(f)
    if (record['parent'] != parent or record['root'] != root or
            any(p in ('', '.', '..') for p in root.split('/')[1:])):
        raise ValueError('run merge in the original parent workspace')
    if len(set(paths)) != len(paths):
        raise ValueError('duplicate path')
    staged = []
    with contextlib.ExitStack() as cleanup:
        for path in paths:
            if path.startswith('-') or any(p in ('', '.', '..', '.git') for p in path.split('/')):
                raise ValueError('expected an exact project-relative path outside .git')
            folder, name = os.path.split('/' + path)
            suffix = folder.rstrip('/')
            fd = cleanup.enter_context(directory(root + suffix))
            original, ours = read(fd, name)
            with directory(os.getcwd() + '/base' + suffix) as base_fd, directory(child + suffix) as child_fd:
                initial, base = read(base_fd, name)
                edited, theirs = read(child_fd, name)
            # Missing from both snapshot views is not a deletion: a source
            # snapshot can omit ignored files that exist in the parent.
            if initial is None:
                if edited is None:
                    raise ValueError('absent from snapshot and child')
                if edited.st_mode & 0o7000 or edited.st_nlink != 1:
                    raise ValueError('hard-linked or special-mode addition')
                if original and (ours != theirs or original.st_mode != edited.st_mode):
                    raise ValueError('add/add conflict')
                data = theirs
            elif edited is None:
                if original and (ours != base or original.st_mode != initial.st_mode):
                    raise ValueError('modify/delete conflict')
                data = None
            elif edited.st_mode != initial.st_mode:
                raise ValueError('child mode changes unsupported')
            elif original is None:
                if theirs != base:
                    raise ValueError('delete/modify conflict')
                data = None
            else:
                data = merge(ours, base, theirs)
            if data == ours:
                print('unchanged', ascii(path))
                continue
            if original and (original.st_nlink != 1 or original.st_mode & 0o7000):
                raise ValueError('hard-linked or special-mode parent')
            if not apply:
                action = 'delete' if data is None else 'add' if original is None else 'merge'
                print('would', action, ascii(path))
                continue
            if data is None:
                staged.append((path, fd, name, original, None))
                continue
            tmp = '.cinnamon-merge-' + secrets.token_hex(12)
            out = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600, dir_fd=fd)
            cleanup.callback(discard, fd, tmp)
            with os.fdopen(out, 'wb') as f:
                f.write(data)
                f.flush()
                os.fchmod(f.fileno(), (original or edited).st_mode & 0o777)
            staged.append((path, fd, name, original, tmp))

        # No destination changes until the entire selection passes. Atomic per
        # file, not a transaction against concurrent edits by unrelated writers.
        for entry in staged:
            path = entry[0]
            check(*entry[:-1])
        for path, fd, name, original, tmp in staged:
            check(path, fd, name, original)
            if tmp is None:
                os.unlink(name, dir_fd=fd)
                print('deleted', ascii(path))
            elif original is None:
                # Link the staged file without replacing a racing addition.
                os.link(tmp, name, src_dir_fd=fd, dst_dir_fd=fd, follow_symlinks=False)
                print('added', ascii(path))
            else:
                os.replace(tmp, name, src_dir_fd=fd, dst_dir_fd=fd)
                print('merged', ascii(path))
            # Native progress channel only. A standalone cinnamon-vfs invocation
            # may also have fd 3 open; never write to an unrelated descriptor.
            if os.environ.get('CINNAMON_AGENT_CWD') and not any(c in path for c in '\r\n\t'):
                rel = path if os.environ['CINNAMON_AGENT_CWD'] == root else root + '/' + path
                event = b'merged\t' + os.fsencode(rel) + b'\n'
                with contextlib.suppress(OSError):
                    if len(event) < 3500 and stat.S_ISFIFO(os.fstat(3).st_mode):
                        os.write(3, event)
except (OSError, ValueError) as e:
    sys.exit('m.vfs merge: %s: %s' % (ascii(path) if path else 'selection', e))
PY
    rmdir -- "$merged" || return 1
    return "$status"
  fi
  if [[ $action == diff ]]; then
    # Normalize Git's differences-found exit code *inside* the namespace,
    # never converting a failed Bubblewrap launch into an empty diff.
    __cinnamon_mount_view "$layer" "$root" "$root" bash -c '
      unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_PREFIX
      export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
      format=--name-status
      if [[ $1 == -p ]]; then format=--patch; fi
      git diff --no-index --no-ext-diff --no-textconv --no-renames --no-color --no-prefix "$format" -- a b ":(exclude).git" || [[ $? == 1 ]]
    ' diff "${1-}" | command sed -E $'s/^([ADMT]\t"?)[ab]\\//\\1/'
    return
  fi
  __cinnamon_mount_view "$layer" "$root" "$root" "$@"
)

__cinnamon_vfs() {
  local root=$1 layer lock cwd changed status=0 action=run view=live
  if [[ ${mode-} == snapshot || ${mode-} == source ]]; then view=$mode; fi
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
  __cinnamon_vfs_create || return 1
  __cinnamon_mount_view "$layer" "$root" "$cwd" "$@" || status=$?
  if changed=$(command find "$layer/upper" -mindepth 1 -print -quit) && [[ -z $changed ]]; then
    __cinnamon_vfs_remove || return 1
    if [[ ${__cinnamon_deliverable-} == patch && $status == 0 ]]; then
      __cinnamon_patch empty || status=$?
    fi
  else
    if [[ ${__cinnamon_batch_id_file-} ]]; then printf "%s\n" "${layer##*.}" >"$__cinnamon_batch_id_file" || return 1; fi
    printf '\n[m.agent kept VFS: %s; review with m.vfs %s COMMAND; not merged]\n' "$layer" "${layer##*.}"
    if [[ ${__cinnamon_deliverable-} == patch && $status == 0 ]]; then
      # m.vfs diff reacquires the same workspace lock.
      exec {lock}<&- || return 1
      __cinnamon_patch vfs "${layer##*.}" || status=$?
    fi
  fi
  return "$status"
}
