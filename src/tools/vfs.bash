# Policy mounts inside the project stop the kernel from using it as a lower
# directory in a nested layer, so the parent also offers a view without them.
# The nested layer inherits the policy and applies it to itself. The sandbox
# protects paths in the project the same way and offers a read-only view.
__cinnamon_vfs_lower() {
  local parent=/tmp/cinnamon-vfs.${CINNAMON_VFS_ID-} parent_root=
  lower=$root
  if [[ ${CINNAMON_VFS_ID-} && -d $parent/plain ]] &&
     IFS= read -r -d '' parent_root <"$parent/root" && [[ $parent_root == "$root" ]]; then
    lower=$parent/plain
  elif [[ ${CINNAMON_SANDBOX_ROOT-} && $root/ == "$CINNAMON_SANDBOX_ROOT"/* ]]; then
    lower=/run/cinnamon-project${root#"$CINNAMON_SANDBOX_ROOT"}
  fi
}

# Only the project gets a new mount. Preserve the host paths, devices,
# process group, stdin and progress fd used by the rest of the harness.
__cinnamon_mount_view() {
  local layer=$1 root=$2 cwd=$3 status=0
  shift 3
  local lower policy_prog i
  local -a binds=() sources=() cover=()
  if [[ $view == snapshot ]]; then
    lower=${vfs_base:-$layer/base}
    binds+=(--ro-bind "$lower" "$lower")
  else
    __cinnamon_vfs_lower
    # The sandbox covers sockets there, and the kernel then refuses it as a
    # lower directory.
    if [[ $lower == /run/cinnamon-project* ]] && command grep -qF " $lower/" /proc/self/mountinfo; then
      printf 'm.vfs: a program outside the sandbox has a socket in the project, so live layers are off; use --source or --snapshot\n' >&2
      return 1
    fi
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
  if [[ ${vfs_policy-} && ${action-} != diff && ${action-} != merge ]]; then
    __cinnamon_vfs_policy_source
    set -- python3 -I -c "$policy_prog" run "$layer" "$root" "$cwd" "$@"
  fi
  # In the layer that view would show the parent's files and skip a policy.
  # Clearing its name makes nested layers start from this one instead.
  if [[ ${CINNAMON_SANDBOX_ROOT-} ]]; then cover=(--tmpfs /run/cinnamon-project); fi
  # Bubblewrap stacks from the bottom up; the registry lists the newest first.
  for ((i=${#vfs_lowers[@]}-1; i>=0; i--)); do sources+=(--overlay-src "${vfs_lowers[i]}"); done
  CINNAMON_SANDBOX_ROOT= CINNAMON_VFS_ID=${layer##*.} command bwrap --die-with-parent --dev-bind / / "${binds[@]}" \
    --overlay-src "$lower" "${sources[@]}" --overlay "${vfs_upper:-$layer/upper}" "$layer/work" "$root" "${cover[@]}" \
    --chdir "$cwd" -- "$@" || status=$?
  # OverlayFS creates a mode-000 internal work directory. Make it removable
  # after unmount, including when the caller later discards a retained layer.
  if [[ -d $layer/work/work && ! -L $layer/work/work ]]; then
    chmod u+rwx "$layer/work/work" || return 1
  fi
  return "$status"
}

# One matcher serves every check, so a path cannot pass one and fail another.
# Python replaces itself with Bubblewrap; the caller's stdin stays untouched.
__cinnamon_vfs_policy_source() {
  IFS= read -r -d '' policy_prog <<'PY' || :
import fnmatch, json, os, subprocess, sys

mode, layer, *args = sys.argv[1:]
with open(layer + '/registry.json') as f:
    policy = json.load(f).get('policy') or {}
rules = []
for kind in ('read_only', 'deny'):
    for glob in policy.get(kind, ()):
        parts = glob.split('/')
        while len(parts) > 1 and parts[-1] == '**':
            parts.pop()
        rules.append((kind, parts))


# '**' may match no directories, except at the end of a pattern.
def states(rule, i):
    parts = rules[rule][1]
    yield rule, i
    while parts[i] == '**' and i + 1 < len(parts):
        i += 1
        yield rule, i


def step(live, name):
    after, hits = set(), set()
    for rule, i in live:
        kind, parts = rules[rule]
        if parts[i] == '**':
            after.update(states(rule, i))
        if parts[i] == '**' or fnmatch.fnmatchcase(name, parts[i]):
            if i + 1 == len(parts):
                hits.add(kind)
            elif parts[i] != '**':
                after.update(states(rule, i + 1))
    return after, hits


start = {s for rule in range(len(rules)) for s in states(rule, 0)}


# A match covers everything below it. Denied wins over read-only.
def covered(path):
    live, found, parts = start, None, path.split('/')
    if parts[0] == '.git':
        return None
    for n, name in enumerate(parts, 1):
        live, hits = step(live, name)
        if 'deny' in hits:
            return 'denied', '/'.join(parts[:n])
        if hits and not found:
            found = 'read-only', '/'.join(parts[:n])
    return found


def matches(folder, live):
    try:
        entries = sorted(os.scandir(folder), key=lambda e: e.name)
    except PermissionError:
        return
    for e in entries:
        if e.name == '.git' or e.is_symlink():
            continue
        after, hits = step(live, e.name)
        isdir = e.is_dir(follow_symlinks=False)
        if hits:
            yield 'deny' if 'deny' in hits else 'read_only', e.path, isdir
            after = {s for s in after if rules[s[0]][0] == 'deny'}
        if isdir and after and 'deny' not in hits:
            yield from matches(e.path, after)


def fail(message):
    sys.exit('m.vfs: ' + message)


def refuse(found):
    for kind, path in sorted(found):
        print('m.vfs: %s by policy: %s' % (kind, ascii(path)), file=sys.stderr)
    sys.exit(1 if found else 0)


if mode == 'check':
    refuse({(hit[0], path) for path in args if (hit := covered(path))})
elif mode == 'diff':
    env = {k: v for k, v in os.environ.items() if k not in
           ('GIT_DIR', 'GIT_WORK_TREE', 'GIT_INDEX_FILE', 'GIT_COMMON_DIR', 'GIT_PREFIX')}
    env.update(GIT_CONFIG_NOSYSTEM='1', GIT_CONFIG_GLOBAL='/dev/null')

    def diff(flags, exclude=(), **kw):
        done = subprocess.run(['git', 'diff', '--no-index', '--no-ext-diff', '--no-textconv',
            '--no-renames', '--no-color', '--no-prefix', *flags, '--', 'a', 'b', ':(exclude).git',
            *(':(exclude,literal)' + p for p in exclude)], env=env, **kw)
        if done.returncode not in (0, 1):
            fail('git diff failed')
        return done.stdout

    names = diff(['--name-status', '-z'], stdout=subprocess.PIPE).split(b'\0')[1::2]
    found = {hit for name in names if (hit := covered(os.fsdecode(name)[2:]))}
    diff(['--patch' if args == ['-p'] else '--name-status'], {p for kind, p in found if kind == 'denied'})
    refuse(found)
else:
    root, cwd, *command = args
    # Mode-000 stand-ins hide denied content and refuse to open.
    blank = layer + '/denied'
    os.makedirs(layer + '/plain', exist_ok=True)
    binds = ['--ro-bind', root, layer + '/plain']
    for kind, path, isdir in matches(root, start):
        source = path
        if kind == 'deny':
            source = blank + ('.dir' if isdir else '.file')
            if not os.path.exists(source):
                os.mkdir(source, 0) if isdir else os.close(os.open(source, os.O_CREAT, 0))
        binds += ['--ro-bind', source, path]
        if len(binds) > 3 * 257:
            fail('policy matches more than 256 files or directories; name their directory instead')
    try:
        os.execvp('bwrap', ['bwrap', '--die-with-parent', '--dev-bind', '/', '/', *binds,
                            '--chdir', cwd, '--', *command])
    except OSError as e:
        fail(str(e))
PY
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
  local lower
  __cinnamon_vfs_lower
  if [[ $view == source ]]; then
    # Stream names, never Git blobs. Extra excludes apply only to untracked
    # paths. A tracked directory may now be a link outside the work tree.
    (
      set -o pipefail
      cd -P -- "$lower" && [[ $PWD == "$lower" ]] || exit 1
      git ls-files -z --cached --others --deduplicate --exclude-standard \
        -x '.zig-cache/' -x 'zig-out/' -x 'zig-pkg/' -x 'node_modules/' \
        -x '__pycache__/' -x '.cache/' -x 'target/' -x 'build/' -x 'dist/' |
        "$__cinnamon_exe" --cinnamon-tool vfs source "$layer/base"
    ) || return 1
    view=snapshot
    return 0
  fi
  [[ $view == snapshot ]] || return 0
  local size
  size=$(command du -sb -- "$lower") || return 1
  if (( ${size%%[[:space:]]*} > 536870912 )); then
    printf 'm.vfs: snapshot exceeds 512 MiB including ignored files; use a live workspace\n' >&2
    return 1
  fi
  command cp -a --reflink=auto -- "$lower" "$layer/base"
}

__cinnamon_vfs_remove() {
  local path=${1:-$layer}
  # Restoring restrictive source directory modes can prevent recursive removal.
  if [[ -f $path/base.readonly ]]; then
    find -P "$path/base" -type d ! -perm -700 -exec chmod u+rwx -- {} \; || return 1
  fi
  rm -rf --one-file-system -- "$path" 2>/dev/null && return
  # A command in the layer can leave directories its owner cannot empty.
  find -P "$path" -xdev -type d ! -perm -700 -exec chmod u+rwx -- {} \; 2>/dev/null || :
  rm -rf --one-file-system -- "$path"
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
     ! vfs_policy=$("$__cinnamon_exe" --cinnamon-tool vfs "$registration" "${layer##*.}" "$root" "${policies[@]+"${policies[@]}"}"); then
    __cinnamon_vfs_remove
    return 1
  fi
}

# Only the merged mount interprets deletion markers and opaque directories.
m.vfs() (
  set -o pipefail
  local root layer lock id action=run view=live out path review= vfs_upper= vfs_base= vfs_policy=
  local -a vfs_lowers=() policies=()
  case ${1-} in
    list|inspect|checkpoints) "$__cinnamon_exe" --cinnamon-tool vfs "$@"; return ;;
    create)
      while (( $# > 1 )); do
        if [[ $2 == --snapshot || $2 == --source ]] && [[ $view == live ]]; then
          view=${2#--}; shift
        elif [[ $2 == --read-only || $2 == --deny ]] && (( $# > 2 )); then
          policies+=("$2" "$3"); shift 2
        else
          printf 'usage: m.vfs create [--snapshot|--source] [--read-only GLOB]... [--deny GLOB]...\n' >&2
          return 2
        fi
      done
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
    diff|merge|destroy|run|fork|checkpoint|rollback) action=$1; shift ;;
    # Only `/review` loads its half; see vfs_review.bash.
    review) if declare -F __cinnamon_vfs_review_source >/dev/null; then action=merge review=1; shift; fi ;;
  esac
  id=${1-}; id=${id#/tmp/cinnamon-vfs.}
  if [[ $action == diff && $# != 1 && ! ( $# == 2 && $2 == -p ) ]] ||
     [[ $action == merge && ( $# -lt 2 || ( $# == 2 && $2 == --apply ) ) ]] ||
     [[ ! $id =~ ^[a-zA-Z0-9]{10}$ ]] ||
     [[ ( $action == destroy || $action == fork ) && $# != 1 ]] ||
     [[ ( $action == checkpoint || $action == rollback ) && $# -gt 2 || $action == run && $# -lt 2 ]]; then
    printf 'usage: m.vfs create [--snapshot|--source] [--read-only GLOB] [--deny GLOB] | list | inspect ID | [run] ID COMMAND... | diff ID [-p] | merge ID [--apply] PATH... | fork ID | checkpoint ID [NAME] | checkpoints ID | rollback ID [NAME] | destroy ID\n' >&2
    return 2
  fi
  layer=/tmp/cinnamon-vfs.$id
  [[ -d $layer && -O $layer && ! -L $layer ]] || { printf 'm.vfs: unknown workspace %s\n' "$id" >&2; return 1; }
  __cinnamon_vfs_lock || return 1
  if [[ $action == fork || $action == checkpoint || $action == rollback ]]; then
    # A daemon can close the lock's descriptor and outlive run. It would keep
    # writing to a directory that is about to be frozen or discarded.
    out=$(command grep -lsE "upperdir=[^ ,]*cinnamon-vfs\\.$id/" /proc/[0-9]*/mountinfo) || :
    if [[ $out ]]; then
      out=${out//\/proc\//}; out=${out//\/mountinfo/}
      printf 'm.vfs: workspace %s is still used by process %s\n' "$id" "${out//$'\n'/, }" >&2
      return 1
    fi
  fi
  if [[ $action == fork || $action == checkpoint ]]; then
    shift
    "$__cinnamon_exe" --cinnamon-tool vfs "$action" "$id" "$@"
    return
  fi
  if [[ $action == rollback ]]; then
    shift
    out=$("$__cinnamon_exe" --cinnamon-tool vfs rollback "$id" "$@") || return 1
    # The registry already points at a fresh directory.
    __cinnamon_vfs_remove "${out%%$'\n'*}" || return 1
    printf '%s\n' "${out#*$'\n'}"
    return
  fi
  # Older, unregistered layers can still be reviewed by full path only.
  if [[ $action != run || $1 != "$layer" || -e $layer/registry.json || -e $layer/base ]]; then
    out=$("$__cinnamon_exe" --cinnamon-tool vfs stack "$id") || return 1
    mapfile -t vfs_lowers <<<"$out"
    view=${vfs_lowers[0]} vfs_policy=${vfs_lowers[1]#-} vfs_upper=${vfs_lowers[2]} vfs_base=${vfs_lowers[3]}
    vfs_lowers=("${vfs_lowers[@]:4}")
  fi
  if [[ $action == destroy ]]; then
    # Forks may still read this layer; the registry says what can go.
    out=$("$__cinnamon_exe" --cinnamon-tool vfs release "$id") || return 1
    while IFS= read -r path; do
      __cinnamon_vfs_remove "$path" || return 1
    done <<<"$out"
    return
  fi
  shift
  IFS= read -r -d '' root < "$layer/root" || return 1
  [[ -d $root && $root == /* && $root != / && $root != /tmp ]] || return 1
  if [[ $action == merge ]]; then
    if [[ $view != snapshot && ! $review ]]; then
      printf 'm.vfs: merge requires a --snapshot workspace\n' >&2
      return 1
    fi
    local merged status=0 policy_prog= merge_lib merge_main
    if [[ $vfs_policy ]]; then
      __cinnamon_vfs_policy_source
      # Only the first can be the option. After it, that is a name.
      path=1; if [[ $1 == --apply ]]; then path=2; fi
      [[ $review ]] || python3 -I -c "$policy_prog" check "$layer" "${@:path}" || return 1
    fi
    IFS= read -r -d '' merge_lib <<'PY' || :
import contextlib, json, os, secrets, stat, subprocess, sys, tempfile

root, baseline, child, parent, *paths = sys.argv[1:]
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


def read(fd, name, binary=False):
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
    if b'\0' in data and not binary:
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
PY
    if [[ $review ]]; then
      __cinnamon_vfs_review_source
      # Left by a reader that was closed early; the lock says it's over.
      rmdir -- "$layer"/merged.* 2>/dev/null || :
      set -- "$@" "$policy_prog" "$vfs_upper" "${vfs_lowers[@]}"
    else
      IFS= read -r -d '' merge_main <<'PY' || :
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
            with directory(baseline + suffix) as base_fd, directory(child + suffix) as child_fd:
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
    fi
    merged=$(mktemp -d "$layer/merged.XXXXXXXX") || return 1
    __cinnamon_mount_view "$layer" "$root" "$root" python3 -I -c "$merge_lib$merge_main" "$root" "$vfs_base" "$merged" "${CINNAMON_VFS_ID-}" "$@" || status=$?
    rmdir -- "$merged" || return 1
    return "$status"
  fi
  if [[ $action == diff && $vfs_policy ]]; then
    local policy_prog
    __cinnamon_vfs_policy_source
    __cinnamon_mount_view "$layer" "$root" "$root" python3 -I -c "$policy_prog" diff "$layer" "$@" |
      command sed -E $'s/^([ADMT]\t"?)[ab]\\//\\1/'
    return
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
  local root=$1 layer lock cwd changed status=0 action=run view=live vfs_upper= vfs_base= vfs_policy=
  local -a vfs_lowers=() policies=()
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
