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

# The registry's view of one locked layer: mode, policy marker and the
# overlay stack, in the caller's variables.
__cinnamon_vfs_stack() {
  local out
  out=$("$__cinnamon_exe" --cinnamon-tool vfs stack "$id") || return 1
  mapfile -t vfs_lowers <<<"$out"
  view=${vfs_lowers[0]} vfs_policy=${vfs_lowers[1]#-} vfs_upper=${vfs_lowers[2]} vfs_base=${vfs_lowers[3]}
  vfs_lowers=("${vfs_lowers[@]:4}")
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

# The three-way merge helpers: merge, queue and /review all run these, so
# a file can't pass one and fail another. vfs_review.zig also lifts this
# heredoc out by name, which is why its spelling stays exact.
__cinnamon_vfs_merge_source() {
  IFS= read -r -d '' merge_lib <<'PY' || :
import contextlib, json, os, secrets, stat, subprocess, sys, tempfile

root, baseline, child, parent, *paths = sys.argv[1:]
apply = bool(paths) and paths[0] == '--apply'
if apply:
    paths.pop(0)


# A conflict is a verdict about two changes, not a broken or unsupported
# one, so queue can report it without reading the message back.
class Conflict(ValueError):
    pass


class SelectionFailed(Exception):
    def __init__(self, path, error):
        self.path, self.error = path, error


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


def merge(ours, base, theirs, conflict='fail'):
    if ours == theirs or base == theirs:
        return ours
    if base == ours:
        return theirs
    with tempfile.TemporaryDirectory(dir='.') as tmp:
        for name, data in zip(('ours', 'base', 'theirs'), (ours, base, theirs)):
            with open(os.path.join(tmp, name), 'wb') as f:
                f.write(data)
        cmd = ['git', 'merge-file', '-p']
        if conflict == 'ours':
            cmd.append('--ours')
        elif conflict == 'theirs':
            cmd.append('--theirs')
        cmd.extend(('ours', 'base', 'theirs'))
        result = subprocess.run(cmd,
            cwd=tmp, stdout=subprocess.PIPE, env=dict(PATH=os.environ['PATH'],
                GIT_CONFIG_GLOBAL='/dev/null', GIT_CONFIG_NOSYSTEM='1'))
        if result.returncode:
            raise Conflict('conflict or git merge-file failed')
        return result.stdout


def discard(fd, tmp):
    with contextlib.suppress(FileNotFoundError):
        os.unlink(tmp, dir_fd=fd)


def check(path, fd, name, original):
    with directory(os.path.dirname(root + '/' + path)) as current:
        if (not os.path.samestat(os.fstat(fd), os.fstat(current)) or
                stamp(lookup(current, name)) != stamp(original)):
            raise ValueError('stale parent; retry merge')


# One three-way selection from the child into root, which is the parent for
# merge and a scratch copy for queue. say hears each verdict as it happens;
# note, when given, sees a file's original before a write can replace it.
# Progress events claim a parent merge, so only merge asks for them.
def apply_selection(chosen, write, say, note=None, progress=False, conflict='fail'):
    if conflict not in ('fail', 'ours', 'theirs'):
        raise ValueError('invalid conflict policy: %r' % (conflict,))
    path = None
    try:
        staged, folders = [], {}
        with contextlib.ExitStack() as cleanup:
            for path in chosen:
                if path.startswith('-') or any(p in ('', '.', '..', '.git') for p in path.split('/')):
                    raise ValueError('expected an exact project-relative path outside .git')
                folder, name = os.path.split('/' + path)
                suffix = folder.rstrip('/')
                try:
                    # A queue step names every changed file, so directories
                    # are pinned once each instead of once per file.
                    if suffix not in folders:
                        folders[suffix] = cleanup.enter_context(directory(root + suffix))
                    fd = folders[suffix]
                    original, ours = read(fd, name)
                    with directory(baseline + suffix) as base_fd, directory(child + suffix) as child_fd:
                        initial, base = read(base_fd, name)
                        edited, theirs = read(child_fd, name)
                except FileNotFoundError:
                    raise ValueError('its directory must exist in the parent, snapshot and child') from None
                # Missing from both snapshot views is not a deletion: a source
                # snapshot can omit ignored files that exist in the parent.
                if initial is None:
                    if edited is None:
                        raise ValueError('absent from snapshot and child')
                    if edited.st_mode & 0o7000 or edited.st_nlink != 1:
                        raise ValueError('hard-linked or special-mode addition')
                    if original and (ours != theirs or original.st_mode != edited.st_mode):
                        if conflict == 'ours':
                            data = ours
                        elif conflict == 'theirs':
                            data = theirs
                        else:
                            raise Conflict('add/add conflict')
                    else:
                        data = theirs
                elif edited is None:
                    if original and (ours != base or original.st_mode != initial.st_mode):
                        if conflict == 'ours':
                            data = ours
                        elif conflict == 'theirs':
                            data = None
                        else:
                            raise Conflict('modify/delete conflict')
                    else:
                        data = None
                elif edited.st_mode != initial.st_mode:
                    raise ValueError('child mode changes unsupported')
                elif original is None:
                    if theirs != base:
                        if conflict == 'ours':
                            data = None
                        elif conflict == 'theirs':
                            if edited.st_mode & 0o7000 or edited.st_nlink != 1:
                                raise ValueError('hard-linked or special-mode addition')
                            data = theirs
                        else:
                            raise Conflict('delete/modify conflict')
                    else:
                        data = None
                else:
                    data = merge(ours, base, theirs, conflict=conflict)
                if data == ours:
                    say('unchanged', path)
                    continue
                if original and (original.st_nlink != 1 or original.st_mode & 0o7000):
                    raise ValueError('hard-linked or special-mode parent')
                if not write:
                    say('would ' + ('delete' if data is None else 'add' if original is None else 'merge'), path)
                    continue
                if note:
                    note(path, original, ours)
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

            # No destination changes until the entire selection passes. Atomic
            # per file, not a transaction against unrelated writers.
            for entry in staged:
                path = entry[0]
                check(*entry[:-1])
            for path, fd, name, original, tmp in staged:
                check(path, fd, name, original)
                if tmp is None:
                    os.unlink(name, dir_fd=fd)
                    say('deleted', path)
                elif original is None:
                    # Link without replacing a racing addition.
                    os.link(tmp, name, src_dir_fd=fd, dst_dir_fd=fd, follow_symlinks=False)
                    say('added', path)
                else:
                    os.replace(tmp, name, src_dir_fd=fd, dst_dir_fd=fd)
                    say('merged', path)
                # Native progress channel only. A standalone cinnamon-vfs
                # invocation may also have fd 3 open; never write to an
                # unrelated descriptor.
                if (progress and os.environ.get('CINNAMON_AGENT_CWD') and
                        not any(c in path for c in '\r\n\t')):
                    rel = path if os.environ['CINNAMON_AGENT_CWD'] == root else root + '/' + path
                    event = b'merged\t' + os.fsencode(rel) + b'\n'
                    with contextlib.suppress(OSError):
                        if len(event) < 3500 and stat.S_ISFIFO(os.fstat(3).st_mode):
                            os.write(3, event)
    except (OSError, ValueError) as e:
        raise SelectionFailed(path, e) from e
PY
}

# One queue step, inside the child's merged mount: name what the layer
# changed, let its policy refuse any of it, then run the shared selection
# into the scratch tree. Exit 3 is a conflict and 4 a policy refusal, which
# is how the caller tells both from a broken check. The files a step first
# touches are copied aside, so the combined diff needs no second full copy.
__cinnamon_vfs_queue_source() {
  IFS= read -r -d '' queue_main <<'PY' || :
actual, scratch, policy_prog, conflict = paths
try:
    with open('registry.json') as f:
        record = json.load(f)
    if (record['parent'] != parent or record['root'] != actual or
            any(p in ('', '.', '..') for p in actual.split('/')[1:])):
        raise ValueError('run queue in the original parent workspace')
    env = {k: v for k, v in os.environ.items() if not k.startswith('GIT_')}
    env.update(GIT_CONFIG_NOSYSTEM='1', GIT_CONFIG_GLOBAL='/dev/null', LC_ALL='C')
    done = subprocess.run(['git', 'diff', '--no-index', '--no-ext-diff', '--no-textconv',
        '--no-renames', '--no-color', '--no-prefix', '--name-status', '-z', '--',
        baseline, child, ':(exclude).git'], stdout=subprocess.PIPE, env=env)
    if done.returncode not in (0, 1):
        raise ValueError('git diff failed')
    fields = done.stdout.split(b'\0')
    changed = []
    for name in map(os.fsdecode, fields[1::2]):
        for top in (baseline, child):
            if name.startswith(top + '/'):
                changed.append(name[len(top) + 1:])
                break
        else:
            raise ValueError('git diff named a file outside the layer: %s' % ascii(name))
    changed = [p for p in changed if p != '.git' and not p.startswith('.git/')]
    # Names only so far: a denied file never reaches the selection.
    if policy_prog and changed:
        said = ''
        for i in range(0, len(changed), 200):
            done = subprocess.run([sys.executable, '-I', '-c', policy_prog, 'check', '.',
                *changed[i:i + 200]], stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                text=True, errors='surrogateescape')
            if done.returncode not in (0, 1) or 'Traceback' in done.stderr:
                raise ValueError('file policy failed')
            said += done.stderr
        if said:
            print(said, end='', file=sys.stderr)
            sys.exit(4)
    try:
        with open(scratch + '/touched', 'rb') as f:
            touched = [os.fsdecode(p) for p in f.read().split(b'\0') if p]
    except FileNotFoundError:
        touched = []
    seen, applied = set(touched), []

    def note(path, original, ours):
        if path in seen:
            return
        seen.add(path)
        touched.append(path)
        if original is None:
            return
        dest = scratch + '/a/' + path
        os.makedirs(os.path.dirname(dest), exist_ok=True)
        with open(dest, 'wb') as f:
            f.write(ours)
        os.chmod(dest, original.st_mode & 0o777)

    def say(action, path):
        if action in ('added', 'deleted', 'merged'):
            applied.append(path)

    apply_selection(changed, True, say, note, conflict=conflict)
    with open(scratch + '/touched', 'wb') as f:
        for path in touched:
            f.write(os.fsencode(path) + b'\0')
    print(len(applied))
except SelectionFailed as e:
    print('%s: %s' % (ascii(e.path) if e.path else 'selection', e.error), file=sys.stderr)
    sys.exit(3 if isinstance(e.error, Conflict) else 1)
except (OSError, ValueError) as e:
    print(e, file=sys.stderr)
    sys.exit(1)
PY
}

# A failed queue keeps its scratch, because the tree that failed is the
# evidence; a passing one removes it and prints the diff instead.
__cinnamon_vfs_queue_kept() {
  printf 'm.vfs queue: parent untouched; scratch kept at %s/tree (%s); delete it with rm -rf %s\n' \
    "$scratch" "$1" "$scratch"
}

# Try snapshot layers in order against a scratch copy of the current parent,
# checking after each one. This is a preview in the spirit of merge without
# --apply: it answers "does this order work, and if not, whose fault is it"
# in one call, where merging by hand spends a turn per layer to learn less.
# Nothing here writes the parent, and nothing merges automatically.
__cinnamon_vfs_queue() {
  local root= layer lock id view=live action=merge merged scratch verify= mode=snapshot conflict=fail final_only=0
  local chosen= step status applied bin policy_prog= queue_policy= parent_id layer_root folder path
  local merge_lib queue_main vfs_upper= vfs_base= vfs_policy=
  local -a ids=() vfs_lowers=() cover=() inner=()
  local -A seen=()
  local usage="usage: m.vfs queue [--snapshot|--source] [--conflict fail|ours|theirs] [--final-only] ID... --verify COMMAND"
  while (( $# )); do
    case $1 in
      --verify)
        if (( $# < 2 )) || [[ $verify ]]; then printf '%s\n' "$usage" >&2; return 2; fi
        verify=$2; shift 2 ;;
      --verify=*)
        if [[ $verify ]]; then printf '%s\n' "$usage" >&2; return 2; fi
        verify=${1#*=}; shift ;;
      --conflict)
        if (( $# < 2 )) || [[ $2 != fail && $2 != ours && $2 != theirs ]]; then
          printf 'm.vfs queue: --conflict requires fail, ours or theirs\n' >&2; return 2
        fi
        conflict=$2; shift 2 ;;
      --conflict=*)
        conflict=${1#*=}
        if [[ $conflict != fail && $conflict != ours && $conflict != theirs ]]; then
          printf 'm.vfs queue: --conflict requires fail, ours or theirs\n' >&2; return 2
        fi
        shift ;;
      --final-only)
        final_only=1; shift ;;
      --snapshot|--source)
        if [[ $chosen ]]; then printf '%s\n' "$usage" >&2; return 2; fi
        chosen=1; mode=${1#--}; shift ;;
      -*)
        printf '%s\n' "$usage" >&2; return 2 ;;
      *)
        id=${1#/tmp/cinnamon-vfs.}
        if [[ ! $id =~ ^[a-zA-Z0-9]{10}$ ]]; then
          printf 'm.vfs queue: %q is not a layer ID; quote --verify COMMAND as one argument\n' "$1" >&2
          return 2
        fi
        if [[ ${seen[$id]-} ]]; then
          printf 'm.vfs queue: layer %s appears twice\n' "$id" >&2; return 2
        fi
        seen[$id]=1; ids+=("$id"); shift ;;
    esac
  done
  if (( ! ${#ids[@]} )) || [[ ! ${verify//[[:space:]]/} ]]; then
    printf '%s\n' "$usage" >&2; return 2
  fi
  # Every refusal that needs no copy comes before the copy, so a live or
  # busy third layer doesn't cost two verifies first. Locks are held only
  # while a layer is read, here and in its step, never across a verify.
  for id in "${ids[@]}"; do
    layer=/tmp/cinnamon-vfs.$id
    [[ -d $layer && -O $layer && ! -L $layer ]] || { printf 'm.vfs: unknown workspace %s\n' "$id" >&2; return 1; }
    __cinnamon_vfs_lock || return 1
    if ! __cinnamon_vfs_stack ||
       ! IFS= read -r -d '' layer_root <"$layer/root" ||
       ! parent_id=$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1])).get("parent",""))' "$layer/registry.json"); then
      exec {lock}<&-; return 1
    fi
    exec {lock}<&-
    if [[ $view != snapshot ]]; then
      printf 'm.vfs queue: layer %s is live; queue supports only --snapshot or --source layers, like merge\n' "$id" >&2
      return 1
    fi
    if [[ $parent_id != "${CINNAMON_VFS_ID-}" ]]; then
      printf 'm.vfs queue: layer %s was made in another workspace; run queue in its original parent\n' "$id" >&2
      return 1
    fi
    if [[ ! $root ]]; then root=$layer_root
    elif [[ $layer_root != "$root" ]]; then
      printf 'm.vfs queue: layer %s belongs to %q, not %q; queue layers from one project\n' "$id" "$layer_root" "$root" >&2
      return 1
    fi
  done
  [[ -d $root && $root == /* && $root != / && $root != /tmp ]] || return 1
  if [[ $mode == source && $(git -C "$root" rev-parse --show-toplevel 2>/dev/null) != "$root" ]]; then
    printf 'm.vfs queue: --source needs the layers to come from a Git working tree; use --snapshot\n' >&2
    return 1
  fi
  scratch=$(mktemp -d /tmp/cinnamon-queue.XXXXXXXXXX) || return 1
  layer=$scratch view=$mode
  if ! __cinnamon_vfs_capture; then
    __cinnamon_vfs_remove "$scratch"
    printf 'm.vfs queue: could not copy the current parent, so the scratch was removed; --source copies a Git tree without its caches\n' >&2
    return 1
  fi
  if ! mv -- "$scratch/base" "$scratch/tree" || ! mkdir "$scratch/a" "$scratch/b"; then
    __cinnamon_vfs_remove "$scratch"; return 1
  fi
  rm -f -- "$scratch/base.readonly"
  # The scratch came from the parent's plain view, so a verify run inside a
  # policy workspace gets that workspace's policy back. A child's own
  # policy only refuses its changes, as it does for merge.
  if [[ ${CINNAMON_VFS_ID-} =~ ^[a-zA-Z0-9]{10}$ && -f /tmp/cinnamon-vfs.$CINNAMON_VFS_ID/registry.json ]]; then
    queue_policy=$(python3 -I -c '
import json, sys
record = json.load(open(sys.argv[1]))
if record.get("root") == sys.argv[2] and record.get("policy"):
    json.dump({"policy": record["policy"]}, open(sys.argv[3], "w"))
    print("policy")' "/tmp/cinnamon-vfs.$CINNAMON_VFS_ID/registry.json" "$root" "$scratch/registry.json") || queue_policy=
  fi
  # Pin the executable: a new user namespace may not follow /proc/PID/exe.
  exec {bin}<"$__cinnamon_exe" || { __cinnamon_vfs_remove "$scratch"; return 1; }
  __cinnamon_vfs_merge_source
  __cinnamon_vfs_queue_source
  for ((step = 0; step < ${#ids[@]}; step++)); do
    id=${ids[step]} layer=/tmp/cinnamon-vfs.$id policy_prog=
    if ! __cinnamon_vfs_lock; then __cinnamon_vfs_queue_kept "without $id"; return 1; fi
    if ! __cinnamon_vfs_stack || ! merged=$(mktemp -d "$layer/merged.XXXXXXXX"); then
      exec {lock}<&-; __cinnamon_vfs_queue_kept "without $id"; return 1
    fi
    if [[ $vfs_policy ]]; then __cinnamon_vfs_policy_source; fi
    status=0
    __cinnamon_mount_view "$layer" "$root" "$root" python3 -I -c "$merge_lib$queue_main" \
      "$scratch/tree" "$vfs_base" "$merged" "${CINNAMON_VFS_ID-}" "$root" "$scratch" "$policy_prog" "$conflict" \
      </dev/null >"$scratch/step.log" 2>"$scratch/step.err" || status=$?
    rmdir -- "$merged"
    exec {lock}<&-
    if (( status )); then
      # A conflict or a refusal isn't a broken check. Both stop the step
      # before any destination changes, so the scratch keeps the layers
      # before it and no more.
      case $status in
        3) printf 'm.vfs queue: layer %s (step %d/%d) conflicts with the current parent plus the layers before it, so verify did not run for it\n' "$id" "$((step + 1))" "${#ids[@]}" ;;
        4) printf 'm.vfs queue: layer %s (step %d/%d) was refused by its file policy, so verify did not run for it\n' "$id" "$((step + 1))" "${#ids[@]}" ;;
        *) printf 'm.vfs queue: layer %s (step %d/%d) could not be applied, so verify did not run for it; merge supports regular text edits, adds and deletes within existing directories\n' "$id" "$((step + 1))" "${#ids[@]}" ;;
      esac
      cat "$scratch/step.err"
      __cinnamon_vfs_queue_kept "without $id"
      return 1
    fi
    applied=$(<"$scratch/step.log")
    if [[ ! $applied =~ ^[0-9]+$ ]]; then __cinnamon_vfs_queue_kept "including $id"; return 1; fi
    printf 'step %d/%d %s: applied %s file%s\n' "$((step + 1))" "${#ids[@]}" "$id" "$applied" \
      "$([[ $applied == 1 ]] || echo s)"
    if (( final_only && step + 1 < ${#ids[@]} )); then continue; fi
    # Verify sees the scratch at the project's own path, on a throwaway
    # overlay, so what it builds or rewrites never reaches the next layer
    # or the diff. supervise means no daemon outlives it either.
    if ! mkdir "$scratch/upper" "$scratch/work"; then __cinnamon_vfs_queue_kept "including $id"; return 1; fi
    inner=("/proc/self/fd/$bin" --cinnamon-tool vfs supervise "$scratch/late" 0 "$root" bash -c "$verify")
    if [[ $queue_policy ]]; then
      __cinnamon_vfs_policy_source
      inner=(python3 -I -c "$policy_prog" run "$scratch" "$root" "$root" "${inner[@]}")
    fi
    cover=()
    if [[ ${CINNAMON_SANDBOX_ROOT-} ]]; then cover=(--tmpfs /run/cinnamon-project); fi
    CINNAMON_SANDBOX_ROOT= CINNAMON_VFS_ID= command bwrap --die-with-parent --dev-bind / / \
      --overlay-src "$scratch/tree" --overlay "$scratch/upper" "$scratch/work" "$root" "${cover[@]}" \
      --chdir "$root" -- "${inner[@]}" </dev/null 2>&1 3>&- | tail -c 16384 >"$scratch/verify.log"
    status=${PIPESTATUS[0]}
    if [[ -d $scratch/work/work && ! -L $scratch/work/work ]]; then chmod u+rwx "$scratch/work/work" || :; fi
    __cinnamon_vfs_remove "$scratch/upper" || :; __cinnamon_vfs_remove "$scratch/work" || :
    if (( status )); then
      printf 'm.vfs queue: layer %s (step %d/%d) broke verify (exit %d)' "$id" "$((step + 1))" "${#ids[@]}" "$status"
      if (( step + 1 < ${#ids[@]} )); then printf '; later layers were not tried'; fi
      printf '\n'
      if [[ -s $scratch/verify.log ]]; then cat "$scratch/verify.log"; printf '\n'; fi
      __cinnamon_vfs_queue_kept "including $id"
      return 1
    fi
    printf 'step %d/%d %s: verify passed\n' "$((step + 1))" "${#ids[@]}" "$id"
  done
  # Only touched files can differ, so two sparse trees give the exact
  # combined diff against the parent copy this queue started from.
  if [[ -s $scratch/touched ]]; then
    while IFS= read -r -d '' path; do
      [[ -f $scratch/tree/$path && ! -L $scratch/tree/$path ]] || continue
      folder=${path%/*}
      if [[ $folder != "$path" ]]; then mkdir -p -- "$scratch/b/$folder"; fi
      command cp -p -- "$scratch/tree/$path" "$scratch/b/$path" || { __cinnamon_vfs_queue_kept "with every layer"; return 1; }
    done <"$scratch/touched"
  fi
  status=0
  (
    cd -- "$scratch" || exit 1
    unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_PREFIX
    GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null LC_ALL=C \
      git diff --no-index --no-ext-diff --no-textconv --no-renames --no-color --no-prefix --patch -- a b
  ) >"$scratch/combined.diff" || status=$?
  if (( status > 1 )); then
    printf 'm.vfs queue: every layer passed, but git diff failed\n' >&2
    __cinnamon_vfs_queue_kept "with every layer"
    return 1
  fi
  printf 'm.vfs queue: all %d layer%s passed in this order; parent untouched, nothing merged\n' \
    "${#ids[@]}" "$([[ ${#ids[@]} == 1 ]] || echo s)"
  if [[ -s $scratch/combined.diff ]]; then
    printf 'combined diff:\n'
    cat "$scratch/combined.diff"
  else
    printf 'combined diff: no changes\n'
  fi
  __cinnamon_vfs_remove "$scratch" || {
    printf 'm.vfs queue: scratch could not be removed from %s\n' "$scratch" >&2
    return 1
  }
  printf 'm.vfs queue: scratch removed; apply the layers yourself with m.vfs merge ID --apply PATH...\n'
}

# Only the merged mount interprets deletion markers and opaque directories.
m.vfs() (
  set -o pipefail
  local root layer lock id action=run view=live out path review= atomic=0 keep=0 vfs_upper= vfs_base= vfs_policy=
  local -a vfs_lowers=() policies=() apply_flag=()
  local conflict=fail
  local usage='usage: m.vfs create [--snapshot|--source] [--read-only GLOB] [--deny GLOB] | list | inspect ID | [run] [--atomic [--keep]] ID COMMAND... | diff ID [-p] | merge ID [--apply] [--conflict fail|ours|theirs] PATH... | queue [--snapshot|--source] [--conflict fail|ours|theirs] [--final-only] ID... --verify COMMAND | fork ID | checkpoint ID [NAME] | checkpoints ID | rollback ID [NAME] | destroy ID'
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
    queue) shift; __cinnamon_vfs_queue "$@"; return ;;
    # Only `/review` loads its half; see vfs_review.bash.
    review) if declare -F __cinnamon_vfs_review_source >/dev/null; then action=merge review=1; shift; fi ;;
  esac
  if [[ $action == run ]]; then
    while (( $# )); do
      case $1 in
        --atomic) atomic=1; shift ;;
        --keep)
          if (( ! atomic )); then
            printf 'm.vfs: --keep requires --atomic\n' >&2
            return 2
          fi
          keep=1; shift ;;
        --) shift; break ;;
        *) break ;;
      esac
    done
  fi
  id=${1-}; id=${id#/tmp/cinnamon-vfs.}
  if [[ $action == diff && $# != 1 && ! ( $# == 2 && $2 == -p ) ]] ||
     [[ $action == merge && ( $# -lt 2 || ( $# == 2 && $2 == --apply ) ) ]] ||
     [[ ! $id =~ ^[a-zA-Z0-9]{10}$ ]] ||
     [[ ( $action == destroy || $action == fork ) && $# != 1 ]] ||
     [[ ( $action == checkpoint || $action == rollback ) && $# -gt 2 || $action == run && $# -lt 2 ]]; then
    printf '%s\n' "$usage" >&2
    return 2
  fi
  if [[ $action == merge && ! $review ]]; then
    shift
    while (( $# )); do
      case $1 in
        --apply)
          if (( ${#apply_flag[@]} )); then break; fi
          apply_flag=(--apply); shift ;;
        --conflict)
          if (( $# < 2 )) || [[ $2 != fail && $2 != ours && $2 != theirs ]]; then
            printf 'm.vfs: --conflict requires fail, ours or theirs\n' >&2
            return 2
          fi
          conflict=$2; shift 2 ;;
        --conflict=*)
          conflict=${1#*=}
          if [[ $conflict != fail && $conflict != ours && $conflict != theirs ]]; then
            printf 'm.vfs: --conflict requires fail, ours or theirs\n' >&2
            return 2
          fi
          shift ;;
        *) break ;;
      esac
    done
    if (( ! $# )); then
      printf '%s\n' "$usage" >&2
      return 2
    fi
    set -- "$id" "$@"
  fi
  layer=/tmp/cinnamon-vfs.$id
  [[ -d $layer && -O $layer && ! -L $layer ]] || { printf 'm.vfs: unknown workspace %s\n' "$id" >&2; return 1; }
  __cinnamon_vfs_lock || return 1
  if [[ $action == fork || $action == checkpoint || $action == rollback ]] || (( atomic )); then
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
  if [[ $action != run || $1 != "$layer" || -e $layer/registry.json || -e $layer/base ]] || (( atomic )); then
    __cinnamon_vfs_stack || return 1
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
      [[ $review ]] || python3 -I -c "$policy_prog" check "$layer" "$@" || return 1
    fi
    __cinnamon_vfs_merge_source
    if [[ $review ]]; then
      __cinnamon_vfs_review_source
      # Left by a reader that was closed early; the lock says it's over.
      rmdir -- "$layer"/merged.* 2>/dev/null || :
      set -- "$@" "$policy_prog" "$vfs_upper" "${vfs_lowers[@]}"
    else
      set -- "${apply_flag[@]}" "$conflict" "$@"
      IFS= read -r -d '' merge_main <<'PY' || :
try:
    with open('registry.json') as f:
        record = json.load(f)
    if (record['parent'] != parent or record['root'] != root or
            any(p in ('', '.', '..') for p in root.split('/')[1:])):
        raise ValueError('run merge in the original parent workspace')
    conflict, selected = paths[0], paths[1:]
    if not selected:
        raise ValueError('missing paths')
    if len(set(selected)) != len(selected):
        raise ValueError('duplicate path')
    apply_selection(selected, apply, lambda action, path: print(action, ascii(path)), progress=True, conflict=conflict)
except SelectionFailed as e:
    sys.exit('m.vfs merge: %s: %s' % (ascii(e.path) if e.path else 'selection', e.error))
except (OSError, ValueError) as e:
    sys.exit('m.vfs merge: %s: %s' % ('selection', e))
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
  if (( atomic )); then
    local ckpt status=0 busy
    ckpt=$("$__cinnamon_exe" --cinnamon-tool vfs checkpoint "$id") || return 1
    __cinnamon_vfs_stack || return 1
    __cinnamon_mount_view "$layer" "$root" "$root" "$@" || status=$?
    if (( status )); then
      if (( keep )); then
        printf 'm.vfs run --atomic: command failed (exit %d); kept edits on %s (checkpoint %s; inspect with m.vfs diff %s or restore with m.vfs rollback %s %s)\n' \
          "$status" "$id" "$ckpt" "$id" "$id" "$ckpt" >&2
      else
        busy=$(command grep -lsE "upperdir=[^ ,]*cinnamon-vfs\\.$id/" /proc/[0-9]*/mountinfo) || :
        if [[ $busy ]]; then
          busy=${busy//\/proc\//}; busy=${busy//\/mountinfo/}
          printf 'm.vfs run --atomic: command failed (exit %d); workspace %s is still used by process %s; kept edits (checkpoint %s)\n' \
            "$status" "$id" "${busy//$'\n'/, }" "$ckpt" >&2
        elif out=$("$__cinnamon_exe" --cinnamon-tool vfs rollback "$id" "$ckpt"); then
          __cinnamon_vfs_remove "${out%%$'\n'*}" || :
          printf 'm.vfs run --atomic: command failed (exit %d); rolled back %s to checkpoint %s\n' \
            "$status" "$id" "$ckpt" >&2
        else
          printf 'm.vfs run --atomic: command failed (exit %d); rollback to checkpoint %s failed\n' \
            "$status" "$ckpt" >&2
        fi
      fi
    fi
    return "$status"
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
