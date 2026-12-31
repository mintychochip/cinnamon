# The other half of `m.vfs merge`, for `/review`: it lists what a layer
# changed and applies the hunks the user accepted, file by file, so one
# conflict doesn't hold back the rest. `m.vfs review ID summary|list|take`
# prints NUL-separated records, a letter and a value each; ui/review.zig reads
# them. It shares the merge helpers, which come right before this program, and
# `recover_lib` comes between. vfs_review.zig runs that half before a layer is
# destroyed, by whatever means.
__cinnamon_vfs_review_source() {
  local recover_lib
  IFS= read -r -d '' recover_lib <<'PY' || :
import ctypes, errno, fcntl, hashlib, re

JOURNAL, RESCUED, DAMAGED = 'staging', 'rescued', 'damaged'
STAGED, KEPT = '.cinnamon-merge-', '.cinnamon-kept-'
NOREPLACE, EXCHANGE = 1, 2
FIELDS = {'folder', 'tmp', 'name', 'old', 'new'}
unfinished = []    # what the journal has to keep


def rename(from_fd, old, to_fd, new, flags):
    try:
        call = ctypes.CDLL(None, use_errno=True).renameat2
    except AttributeError:
        raise ValueError("this system can't swap files safely") from None
    if call(from_fd, os.fsencode(old), to_fd, os.fsencode(new), flags):
        code = ctypes.get_errno()
        if code in (errno.EINVAL, errno.ENOSYS):
            raise ValueError("the project's filesystem can't swap files safely")
        raise OSError(code, os.strerror(code))


def digest(data):
    return hashlib.sha256(data).hexdigest()


def steady(f, st, accepted):
    """Holds a lease, which the kernel grants only while nobody has the file
    open for writing or mapped, and then compares what's in it."""
    fcntl.fcntl(f, fcntl.F_SETLEASE, fcntl.F_RDLCK)
    now = os.fstat(f.fileno())
    if not stat.S_ISREG(now.st_mode) or st is not None and (
            not os.path.samestat(now, st) or now.st_mode != st.st_mode or now.st_nlink != 1):
        return False
    return digest(f.read()) in accepted


def reading(fd, name):
    return os.fdopen(os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=fd), 'rb')


def drop(fd, name, st, accepted):
    """Deletes a file only if it's certain what it holds."""
    try:
        with reading(fd, name) as f:
            if not steady(f, st, accepted):
                return False
            os.unlink(name, dir_fd=fd)
            return True
    except OSError:
        return False


def own(name, flags=os.O_RDONLY):
    """A file of the layer itself, never what a link in its place leads to."""
    fd = os.open(name, flags | os.O_NOFOLLOW | os.O_NONBLOCK, 0o600)
    st = os.fstat(fd)
    if not stat.S_ISREG(st.st_mode) or st.st_nlink != 1:
        os.close(fd)
        raise ValueError("the layer's file %s was replaced" % name)
    return os.fdopen(fd, 'a' if flags & os.O_APPEND else 'w' if flags & os.O_WRONLY else 'r', errors='replace')


def rows(name):
    try:
        with own(name) as f:
            return [x for x in f.read().split('\n') if x]
    except FileNotFoundError:
        return []


def inside(path):
    """Whether it's a path in this project, and not in Git's own data."""
    if not isinstance(path, str) or '\0' in path:
        return False
    return path == root or path.startswith(root + '/') and not any(
        p in ('', '.', '..', '.git') for p in path[len(root) + 1:].split('/'))


def entry_in(row):
    """What a journal line says. None unless all of it could be ours, since
    files are renamed and deleted on its word."""
    try:
        e = json.loads(row)
        if not isinstance(e, dict) or e.keys() != FIELDS or not all(isinstance(x, str) for x in e.values()):
            return None
        for x in e.values():
            os.fsencode(x)
    except (ValueError, RecursionError):
        return None
    if (not inside(e['folder']) or e['name'] in ('', '.', '..', '.git') or set(e['name']) & {'/', '\0'} or
            not re.fullmatch(re.escape(STAGED) + '[0-9a-f]{24}', e['tmp']) or
            not all(re.fullmatch('[0-9a-f]{64}', e[k]) for k in ('old', 'new'))):
        return None
    return e


def jot(*entries):
    """Replaces the journal, so it never holds what's finished."""
    everything = unfinished + list(entries)
    if everything:
        with contextlib.suppress(FileNotFoundError):
            os.unlink(JOURNAL + '.new')
        with own(JOURNAL + '.new', os.O_WRONLY | os.O_CREAT | os.O_EXCL) as f:
            f.writelines(json.dumps(x) + '\n' for x in everything)
        os.replace(JOURNAL + '.new', JOURNAL)
    else:
        with contextlib.suppress(FileNotFoundError):
            os.unlink(JOURNAL)


def rescue(fd, folder, tmp, name):
    """A version nobody has seen gets a name the user can find, and is
    mentioned for as long as it has that."""
    kept = os.fsdecode(os.fsencode(name)[:200]) + KEPT + secrets.token_hex(4)
    with own(RESCUED, os.O_WRONLY | os.O_APPEND | os.O_CREAT) as f:
        f.write(json.dumps(folder + '/' + kept) + '\n')
    rename(fd, tmp, fd, kept, NOREPLACE)
    return kept


def set_aside():
    found = []
    for row in rows(RESCUED):
        with contextlib.suppress(ValueError, RecursionError):
            path = json.loads(row)
            if inside(path) and KEPT in os.path.basename(path) and os.path.lexists(path):
                found.append(path)
    return found


def sweep():
    """Finishes what a killed review left next to the project's files. What
    is there is its own copy, a version that was accepted, or a user's file
    that was just being swapped, and only its contents tell which."""
    unfinished.clear()
    found = rows(JOURNAL)
    entries = [entry_in(row) for row in found]
    if None in entries:
        with own(DAMAGED, os.O_WRONLY | os.O_APPEND | os.O_CREAT) as f:
            f.writelines(row + '\n' for row, e in zip(found, entries) if e is None)
    for e in entries:
        if e is None or e in unfinished:
            continue
        try:
            with directory(e['folder']) as fd:
                if lookup(fd, e['tmp']) is not None and not drop(fd, e['tmp'], None, (e['old'], e['new'])):
                    rescue(fd, e['folder'], e['tmp'], e['name'])
        except (OSError, ValueError):
            # Its folder may only have been moved, and the file with it.
            unfinished.append(e)
    if found:
        jot()


def warnings():
    for e in unfinished:
        yield "a review was cut short, and your version of %s may still be %s in %s, which can't be reached" % (
            ascii(e['name']), e['tmp'], ascii(e['folder']))
    if os.path.lexists(DAMAGED):
        yield 'the notes of a review that was cut short are damaged; look for %s* in %s' % (STAGED, ascii(root))


def recover(inside_layer):
    """Before the layer goes, and its notes with it. The caller has its lock."""
    if parent != inside_layer:
        # Its paths mean something else out here.
        if os.path.lexists(JOURNAL) and (not parent or os.path.isdir('/tmp/cinnamon-vfs.' + parent)):
            sys.exit('m.vfs: a review of this layer was cut short %s; destroy it there' % (
                'inside layer ' + parent if parent else 'outside this one'))
        return
    try:
        sweep()
        for path in set_aside():
            print('m.vfs: %s in %s is your version, set aside by a review' % (
                ascii(path.removeprefix(root + '/')), ascii(root)), file=sys.stderr)
        for text in warnings():
            print('m.vfs:', text, file=sys.stderr)
        blocked = [e for e in unfinished if os.path.isdir(e['folder'])]
    except (OSError, ValueError) as e:
        sys.exit("m.vfs: a review was cut short, and what it left can't be checked: %s" % e)
    if blocked:
        sys.exit('m.vfs: not destroyed, so that can be put right first')
PY
  IFS= read -r -d '' merge_main <<'PY' || :


import shutil, signal, struct, time

mode, policy_prog, *uppers = paths
MAX_FILE = 64 << 20    # held in memory; anything larger is copied by hand
MAX_TEXT = 3 << 20     # of diff in one reply
MAX_HUNKS, MAX_HUNK, MAX_LINE, MAX_FILES = 2000, 4000, 600, 5000
UNDO_NEW = 10 << 20    # `max_new` in core/snapshot.zig
TAKE_SECONDS = 90      # then the rest is left, before cinnamon gives up
CLOCK_SLACK = 1000000  # ns between two readings of one clock
CLEAN = dict(PATH=os.environ['PATH'], GIT_CONFIG_GLOBAL='/dev/null', GIT_CONFIG_NOSYSTEM='1', LC_ALL='C')
out = sys.stdout.buffer
os.umask(0o077)
with open('registry.json') as f:
    record = json.load(f)
live = not record.get('snapshot')
if live:
    baseline = root
if (record['parent'] != parent or record['root'] != root or
        any(p in ('', '.', '..') for p in root.split('/')[1:])):
    sys.exit('it was made inside another layer; review it there')


def put(kind, value=b''):
    if not isinstance(value, bytes):
        value = os.fsencode(str(value))
    out.write(kind.encode() + value + b'\0')


class Side:
    """One view's copy of a file: absent, readable, or only good to name."""
    def __init__(self, top, rel):
        self.st = self.data = None
        self.why = ''
        folder, name = os.path.split(top + '/' + rel)
        try:
            with directory(folder) as fd:
                self.st = lookup(fd, name)
                if self.st is None:
                    return
                if stat.S_ISLNK(self.st.st_mode):
                    self.why = 'symbolic link'
                    self.link = os.readlink(name, dir_fd=fd)
                elif not stat.S_ISREG(self.st.st_mode):
                    self.why = 'folder' if stat.S_ISDIR(self.st.st_mode) else 'special file'
                elif self.st.st_size > MAX_FILE:
                    self.why = 'over 64 MB'
                else:
                    self.st, self.data = read(fd, name, True)
        except FileNotFoundError:
            pass
        except (OSError, ValueError) as e:
            self.why = 'unreadable' if isinstance(e, PermissionError) else getattr(e, 'strerror', None) or str(e)

    @property
    def mode(self):
        return stat.S_IMODE(self.st.st_mode) if self.st else None

    def same(self, other):
        if self.why or other.why:
            return (self.why == other.why == 'symbolic link' and self.link == other.link)
        return self.data == other.data and self.mode == other.mode


def split(data):
    *rows, last = data.split(b'\n')
    return [x + b'\n' for x in rows] + ([last] if last else [])


def hunks(base, theirs):
    """Ranges as Git draws them, with their lines."""
    with tempfile.TemporaryDirectory(dir='.') as tmp:
        for name, data in (('a', base), ('b', theirs)):
            with open(os.path.join(tmp, name), 'wb') as f:
                f.write(data)
        done = subprocess.run(['git', 'diff', '--no-index', '--no-ext-diff', '--no-textconv', '--no-color',
            '--text', '-U3', '--inter-hunk-context=0', '--', 'a', 'b'], cwd=tmp, stdout=subprocess.PIPE, env=CLEAN)
    if done.returncode not in (0, 1):
        raise ValueError('git diff failed')
    found, lines, i = [], done.stdout.split(b'\n'), 0
    while i < len(lines):
        head = re.match(rb'@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@', lines[i])
        i += 1
        if not head:
            continue
        a, n, b, m = (int(x) if x is not None else 1 for x in head.groups())
        body, old, new = [], n, m
        while old or new or lines[i].startswith(b'\\'):
            line = lines[i]
            i += 1
            old -= line[:1] in (b' ', b'-')
            new -= line[:1] in (b' ', b'+')
            body.append(line)
        # An empty side names the line before it.
        found.append((a - 1 if n else a, n, b - 1 if m else b, m, body))
    return found


def build(base, theirs, found, chosen):
    old, new, result, at = split(base), split(theirs), [], 0
    for i, (a, n, b, m, _) in enumerate(found):
        if i in chosen:
            result += old[at:a] + new[b:b + m]
            at = a + n
    return b''.join(result + old[at:])


def covered(rels):
    kinds = {}
    if not policy_prog:
        return kinds
    for i in range(0, len(rels), 200):
        batch = rels[i:i + 200]
        done = subprocess.run([sys.executable, '-I', '-c', policy_prog, 'check', '.', *batch],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, errors='surrogateescape')
        if done.returncode not in (0, 1) or 'Traceback' in done.stderr:
            raise ValueError('file policy failed')
        said = {}
        for line in done.stderr.splitlines():
            kind, _, name = line.removeprefix('m.vfs: ').partition(' by policy: ')
            said[name] = kind
        kinds.update((rel, said[ascii(rel)] + ' by policy') for rel in batch if ascii(rel) in said)
    return kinds


class Baseline:
    """What the project was when a live layer was made, by inode and change
    time; see vfs_baseline.zig. No times are compared for order: a file
    either is the one that was noted, unchanged, or it can't be applied."""
    def __init__(self):
        self.why, self.folders = '', {}
        try:
            with open('baseline', 'rb') as f:
                data = f.read()
        except FileNotFoundError:
            self.why = "this live layer has no record of the files it started from; an older cinnamon made it"
            return
        try:
            text, digest = data[:-32], data[-32:]
            line, _, body = text.partition(b'\n')
            if hashlib.sha256(body + line + b'\n').digest() != digest:
                raise ValueError
            head = json.loads(line)
            if head['version'] == 1:
                self.why = "an older cinnamon made this live layer, without a sound record of the files it started from"
                return
            if head['version'] != 2 or head['root'] != root or not head['boot']:
                raise ValueError
            self.dev = os.makedev(head['dev_major'], head['dev_minor'])
            self.cut, self.why = head['cut'], head['why']
            offset = head['offset_ns']
            at = 0
            while at < len(body):
                path, size, ino = struct.unpack_from('<IIQ', body, at)
                at += 16
                if at + path + size > len(body):
                    raise ValueError
                self.folders[os.fsdecode(body[at:at + path])] = ino, body[at + path:at + path + size]
                at += path + size
        except (ValueError, KeyError, TypeError, struct.error):
            self.why = "the layer's record of the files it started from is damaged"
            return
        with open('/proc/sys/kernel/random/boot_id') as f:
            if f.read().strip() != head['boot']:
                self.why = self.why or 'the computer has restarted since the layer was made'
        if min(abs(self.offset() - offset) for _ in range(5)) > CLOCK_SLACK:
            self.why = self.why or "the computer's clock was changed since the layer was made"

    @staticmethod
    def offset():
        before = time.clock_gettime_ns(time.CLOCK_BOOTTIME)
        real = time.clock_gettime_ns(time.CLOCK_REALTIME)
        return real - (before + time.clock_gettime_ns(time.CLOCK_BOOTTIME)) // 2

    def entries(self, path):
        """None for a folder that wasn't read."""
        ino, body = self.folders.get(path, (0, None))
        if isinstance(body, bytes):
            found, at = {}, 0
            while at < len(body):
                kind, node, changed = struct.unpack_from('<cQq', body, at)
                end = body.index(b'\0', at + 17)
                found[os.fsdecode(body[at + 17:end])] = kind, node, changed
                at = end + 1
            self.folders[path] = ino, body = ino, found
        return body

    def doubt(self, rel, st):
        """Why `st`, the project's file or None, may not be what the layer
        started from. Empty when it's certain."""
        if self.why:
            return self.why
        parts, path = rel.split('/'), ''
        ino = self.folders.get('', (None,))[0]
        for i, part in enumerate(parts):
            try:
                here = os.lstat(root + '/' + path if path else root)
            except (FileNotFoundError, NotADirectoryError):
                here = None
            if here is None or not stat.S_ISDIR(here.st_mode) or (here.st_dev, here.st_ino) != (self.dev, ino):
                return 'its folder was moved or replaced in the project since the layer was made'
            entries = self.entries(path)
            if entries is None:
                return ('the project was too large to note every file when the layer was made' if self.cut else
                        "its folder couldn't be read when the layer was made")
            kind, ino, changed = entries.get(part, (None, 0, 0))
            if kind is None:
                return 'added to the project since the layer was made' if st else ''
            path = path + '/' + part if path else part
            if i + 1 < len(parts) and kind != b'd':
                return 'not a plain folder of the project when the layer was made'
        if st is None:
            return 'deleted or moved in the project since the layer was made'
        if kind == b'r':
            return 'written too shortly before the layer was made to tell later changes apart'
        if kind == b'u':
            return "couldn't be checked for a program that has it mapped into memory"
        if kind != b'f' or (st.st_dev, st.st_ino, st.st_ctime_ns) != (self.dev, ino, changed):
            return 'changed in the project since; a live layer has no baseline to merge with'
        return ''


def nearest(rel):
    """The closest folder of the project that exists, and what's missing below it."""
    parts = rel.split('/')[:-1]
    for n in range(len(parts), -1, -1):
        path = '/'.join([root, *parts[:n]])
        st = None
        with contextlib.suppress(FileNotFoundError):
            st = os.lstat(path)
        if st is not None:
            return path, parts[n:], st
    raise ValueError('the project folder is gone')


class Judged:
    """What changed in one file, and how much of that can be taken:
    'h' by hunk, 'w' only as a whole, 'n' not at all. The token stands for
    everything that decides it, the project's own file included."""
    def __init__(self, rel, barred=None, deep=True):
        self.rel, self.cap, self.note = rel, 'w', ''
        self.hunks, self.states, self.token = [], [], '0'
        b, t = Side(baseline, rel), Side(child, rel)
        o = b if live else Side(root, rel)
        self.base, self.theirs, self.ours = b, t, o
        self.status = 'A' if b.st is None and not b.why else 'D' if t.st is None and not t.why else 'M'
        # Metadata such as times, or a copy that ended up as it was.
        self.gone = b.same(t) or not live and o.same(t)
        self.done = not b.same(t) and self.gone
        if self.gone:
            return
        self.binary = any(b'\0' in (s.data or b'') for s in (b, t, o))
        self.moved = not live and (o.st is None) != (b.st is None) or bool(o.st and b.st and o.data != b.data)
        why = barred or self.refusal()
        if why:
            self.cap, self.note = 'n', why
        elif self.binary:
            self.note = 'binary, %s' % ' → '.join('%d bytes' % len(s.data) for s in (b, t) if s.st)
        if deep and not barred and not (b.why or t.why):
            self.draw()
        if self.cap == 'n':
            return
        seal = hashlib.sha256(repr((self.status, self.cap, self.states, [h[:4] for h in self.hunks])).encode())
        for side in (b, t, o):
            seal.update(b'%d %d\n' % ((-1, 0) if side.st is None else (side.mode, len(side.data))) + (side.data or b''))
        seal.update(repr(stamp(o.st)).encode())
        self.token = seal.hexdigest()

    def refusal(self):
        b, t, o = self.base, self.theirs, self.ours
        for side, where in ((t, ''), (b, ' before'), (o, ' in the project')):
            if side.why:
                return side.why + where
        if t.st and t.mode & 0o7000 or self.status == 'A' and t.st.st_nlink != 1:
            return 'hard link or special permissions in the layer'
        if o.st and (o.st.st_nlink != 1 or o.mode & 0o7000):
            return 'hard link or special permissions in the project'
        if live and (why := started.doubt(self.rel, o.st)):
            return why
        if self.status == 'A':
            if o.st:
                return 'the project has a different file here'
            if not stat.S_ISDIR(nearest(self.rel)[2].st_mode):
                return 'a file or link in the project is in the way'
        elif self.status == 'D':
            if self.moved or o.mode != b.mode:
                return 'changed in the project since, so deleting it would lose that'
        else:
            if o.st is None:
                return 'deleted in the project since'
            if t.mode != b.mode and o.mode not in (b.mode, t.mode):
                return 'both sides changed its permissions'
            if self.binary and self.moved:
                return 'binary, and changed in the project since'
            if not self.binary and t.data != b.data:
                self.cap = 'h'

    def draw(self):
        """The lines, also of a file that can only be viewed."""
        b, t, o = self.base, self.theirs, self.ours
        if self.binary:
            return
        if self.status == 'M':
            self.hunks = hunks(b.data, t.data) if b.data != t.data else []
            self.states = ['o' if self.cap == 'h' else 'v'] * len(self.hunks)
            if self.moved and self.cap == 'h':
                self.note = 'also changed in the project since'
                for i in range(min(len(self.hunks), 64)):
                    try:
                        if merge(o.data, b.data, build(b.data, t.data, self.hunks, {i})) == o.data:
                            self.states[i] = 'a'
                    except ValueError:
                        self.states[i] = 'c'
            return
        sign, data = (b'+', t.data) if self.status == 'A' else (b'-', b.data)
        rows = split(data)
        body = [sign + x.rstrip(b'\n') for x in rows]
        if rows and not data.endswith(b'\n'):
            body.append(b'\\ No newline at end of file')
        if rows:
            self.hunks = [(0, 0, 0, len(rows), body) if sign == b'+' else (0, len(rows), 0, 0, body)]
            self.states = ['o' if self.cap != 'n' else 'v']


def listing(top, rel):
    try:
        with directory(top + ('/' + rel if rel else '')) as fd:
            return set(os.listdir(fd))
    except (FileNotFoundError, NotADirectoryError, PermissionError):
        return set()


def kind(top, rel):
    try:
        return 'd' if stat.S_ISDIR(os.lstat(top + '/' + rel).st_mode) else 'f'
    except (FileNotFoundError, NotADirectoryError):
        return ''
    except PermissionError:
        return 'f'


UNSURE = "Git couldn't say whether it's ignored"


def git(home, *args, **kw):
    """Git's answer about the repository in a folder of the project, or None."""
    env = {k: v for k, v in os.environ.items() if not k.startswith('GIT_')}
    try:
        done = subprocess.run(['git', '-c', 'core.fsmonitor=false', '-C', root + '/' + home, *args],
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, env=env, **kw)
    except OSError:
        return None
    # `check-ignore` ends in 1 when there's nothing to name.
    return done.stdout if done.returncode == 0 or done.returncode == 1 and args[0] == 'check-ignore' else None


def repository(folder, known={'': ''}):
    """The innermost folder with a repository of its own, such as a submodule,
    that this one is in. None when a link is in the way."""
    if folder not in known:
        home = repository(os.path.dirname(folder))
        try:
            if home is not None and stat.S_ISLNK(os.lstat(root + '/' + folder).st_mode):
                home = None
            elif home is not None and os.path.lexists(root + '/' + folder + '/.git'):
                home = folder
        except (FileNotFoundError, NotADirectoryError):
            pass
        except OSError:
            home = None
        known[folder] = home
    return known[folder]


def unversioned():
    """No Git here at all, so nothing is ignored."""
    parts = root.split('/')
    return not ('GIT_DIR' in os.environ or os.path.lexists(root + '/.gitignore') or
                any(os.path.lexists('/'.join(parts[:n]) + '/.git') for n in range(1, len(parts) + 1)))


def ignored(entries):
    """Git's own answer, so caches and .env files stay out of the way: those
    it ignores, and those it can't tell about. One path that belongs to a
    submodule fails all that are asked with it, so each repository gets its
    own question. A folder ends in a slash."""
    skip, unsure, asked = set(), set(), {}
    if unversioned():
        return skip, unsure
    for e in entries:
        home = repository(os.path.dirname(e.rstrip('/')))
        if home is None:
            unsure.add(e)
        else:
            asked.setdefault(home, []).append(e)
    for home, batch in asked.items():
        cut = len(home) + 1 if home else 0
        # The dot keeps a colon at the start from meaning something.
        for again in (False, True):
            said = git(home, 'check-ignore', '-z', '--stdin', input=b''.join(b'./' + os.fsencode(e[cut:]) + b'\0' for e in batch)) if batch else b''
            if said is not None:
                names = set(said.split(b'\0'))
                skip.update(e for e in batch if b'./' + os.fsencode(e[cut:]) in names)
                break
            # A submodule that isn't checked out has no repository to ask.
            links = None if again else git(home, 'ls-files', '-s', '-z')
            if links is None:
                unsure.update(batch)
                break
            links = {os.fsdecode(x.partition(b'\t')[2]) for x in links.split(b'\0') if x.startswith(b'160000 ')}
            parts = {e: e[cut:].rstrip('/').split('/') for e in batch}
            away = {e for e in batch if any('/'.join(parts[e][:n]) in links for n in range(1, len(parts[e])))}
            unsure |= away
            batch = [e for e in batch if e not in away]
    return skip, unsure


def changed():
    """Walks only what the layer wrote, never the whole project. Comparing
    each such folder's merged view with its baseline also finds what
    deletion markers and replaced folders hide."""
    files, odd, barred, level, hidden = [], [], {}, [''], 0
    while level:
        entries = {}
        for rel in level:
            before, after, wrote = listing(baseline, rel), listing(child, rel), set()
            for upper in uppers:
                wrote |= listing(upper, rel)
            for name in wrote | before - after:
                path = rel + '/' + name if rel else name
                if path == '.git' or name not in before and name not in after:
                    continue
                a, b = kind(baseline, path), kind(child, path)
                if name == '.git':
                    odd.append((path, 'Git data'))
                elif 'd' in (a, b) and 'f' in (a, b):
                    odd.append((path, 'a folder and a file traded places'))
                elif 'd' in (a, b):
                    entries[path + '/'] = path
                else:
                    entries[path] = None
        skip, unsure = ignored(entries)
        hidden += len(skip)
        level = []
        for path, folder in entries.items():
            if path in skip:
                continue
            if folder is None:
                files.append(path)
                if path in unsure:
                    barred[path] = UNSURE
            elif path in unsure:
                odd.append((folder, 'a folder, and %s' % UNSURE))
            else:
                level.append(folder)
    return sorted(files), odd, barred, hidden


def lost(j):
    """Whether it's past what `/undo` keeps copies of."""
    if max(len(x.data or b'') for x in (j.ours, j.theirs)) <= UNDO_NEW:
        return False
    return git('', '--literal-pathspecs', 'ls-files', '--error-unmatch', '--', j.rel) is None


def show(deep):
    files, odd, barred, hidden = changed()
    kinds, room, done, more = {**barred, **covered(files)}, MAX_TEXT, 0, 0
    shown = 0
    for path, why in odd:
        put('F', 'Mn0')
        put('p', path)
        put('n', why)
        shown += 1
    for path in files:
        j = Judged(path, kinds.get(path), deep)
        done += j.done
        if j.gone:
            continue
        if shown == MAX_FILES:
            more += 1
            continue
        shown += 1
        if j.hunks and (room <= 0 or len(j.hunks) > MAX_HUNKS):
            j.cap = 'w' if j.cap != 'n' else 'n'
            j.note = 'too much to show here, %d separate changes%s' % (len(j.hunks), '; ' + j.note if j.note else '')
            j.hunks = []
        put('F', j.status + j.cap + j.token)
        put('p', path)
        if j.note:
            put('n', j.note)
        if j.cap != 'n' and lost(j):
            put('u', "over 10 MB and not tracked by Git, so /undo can't take it back")
        if j.status == 'M' and not j.base.why and not j.theirs.why and j.base.mode != j.theirs.mode:
            put('m', '%o %o' % (j.base.mode, j.theirs.mode))
        for state, (a, n, b, m, body) in zip(j.states, j.hunks):
            put('H', '%s%d %d %d %d' % (state, a + 1, n, b + 1, m))
            room -= 40
            kept = []
            for line in body[:MAX_HUNK]:
                if room <= 0:
                    break
                if len(line) > MAX_LINE:
                    line = line[:MAX_LINE] + b' \xe2\x80\xa6'
                room -= len(line) + 1
                kept.append(line)
            put('L', b'\n'.join(kept))
            if len(kept) < len(body):
                put('t', len(body) - len(kept))
        out.flush()
    for path in set_aside():
        put('K', path.removeprefix(root + '/'))
    for text in warnings():
        put('W', text)
    put('I', hidden)
    put('D', done)
    put('X', more)
    put('E')


CHANGED = 'changed in the project while it was applied'


def publish(f, fd, name):
    """Gives a file that has no name yet one that's free, all at once."""
    os.link('/proc/self/fd/%d' % f.fileno(), name, dst_dir_fd=fd, follow_symlinks=True)


def add(rel, fd, missing, f):
    above = rel.split('/')[:-1]
    made = []
    with contextlib.ExitStack() as folders:
        at = fd
        try:
            for n in range(len(above) - len(missing), len(above)):
                fresh = False
                with contextlib.suppress(FileExistsError):
                    os.mkdir(above[n], 0o700, dir_fd=at)
                    fresh = True
                    made.append((at, above[n]))
                at = os.open(above[n], os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=at)
                folders.callback(os.close, at)
                if fresh:
                    wanted = os.lstat('/'.join([child, *above[:n + 1]]))
                    os.fchmod(at, stat.S_IMODE(wanted.st_mode) & 0o777 | 0o700)
            # Refuses to replace a file that turned up meanwhile.
            publish(f, at, os.path.basename(rel))
        except (OSError, ValueError):
            for parent, name in reversed(made):
                with contextlib.suppress(OSError):
                    os.rmdir(name, dir_fd=parent)
            raise


def commit(rel, fd, folder, missing, o, data, perms):
    """Puts one file in place. Whatever was there is looked at once more
    after it's out of the way, since until then anyone could write to it."""
    name, tmp = os.path.basename(rel), STAGED + secrets.token_hex(12)
    with contextlib.ExitStack() as cleanup:
        if data is not None:
            # Without a name, so nothing is left of it if this is killed.
            try:
                f = os.open('.', os.O_WRONLY | os.O_TMPFILE, 0o600, dir_fd=fd)
            except OSError as e:
                if e.errno in (errno.EOPNOTSUPP, errno.EISDIR, errno.EINVAL):
                    raise ValueError("the project's filesystem can't stage files safely") from None
                raise
            f = cleanup.enter_context(os.fdopen(f, 'wb'))
            f.write(data)
            f.flush()
            if o.st:
                keep(root + '/' + rel, o.st, f.fileno())
            os.fchmod(f.fileno(), perms & 0o777)
            if o.st:
                # On the disk before the old version goes.
                os.fsync(f.fileno())
        if o.st is None:
            if missing and lookup(fd, missing[0]) is not None:
                raise ValueError(CHANGED)
            add(rel, fd, missing, f)
            return 'a'
        old = digest(o.data)
        new = old if data is None else digest(data)
        check(rel, fd, name, o.st)
        try:
            with reading(fd, name) as now:
                if not steady(now, o.st, (old,)):
                    raise ValueError(CHANGED)
        except BlockingIOError:
            raise ValueError('another program has it open for writing') from None
        except OSError as e:
            raise ValueError("can't be sure nobody is writing to it (%s)" % e.strerror) from None
        entry = dict(folder=folder, tmp=tmp, name=name, old=old, new=new)
        jot(entry)
        try:
            if data is None:
                rename(fd, name, fd, tmp, NOREPLACE)
                if drop(fd, tmp, o.st, (old,)):
                    return 'd'
                with contextlib.suppress(OSError):
                    rename(fd, tmp, fd, name, NOREPLACE)
                    raise ValueError(CHANGED)
            else:
                publish(f, fd, tmp)
                staged = os.fstat(f.fileno())
                f.close()
                try:
                    rename(fd, tmp, fd, name, EXCHANGE)
                except (OSError, ValueError):
                    drop(fd, tmp, staged, (new,))
                    raise
                if drop(fd, tmp, o.st, (old,)):
                    return 'm'
                with contextlib.suppress(OSError):
                    rename(fd, tmp, fd, name, EXCHANGE)
                    if drop(fd, tmp, staged, (new,)):
                        raise ValueError(CHANGED)
                    # Saved over in between, so that version is the latest.
                    rename(fd, tmp, fd, name, EXCHANGE)
            raise ValueError('%s; the version from just before is %s' % (CHANGED, ascii(rescue(fd, folder, tmp, name))))
        finally:
            if lookup(fd, tmp) is not None:
                unfinished.append(entry)


stopping = []


def take():
    # Sent when cinnamon runs out of patience; the file at hand is finished.
    signal.signal(signal.SIGTERM, lambda *_: stopping.append(1))
    # Someone opening a file during its last look only has to wait for it.
    signal.signal(signal.SIGIO, signal.SIG_IGN)
    end = time.monotonic() + TAKE_SECONDS
    request = sys.stdin.buffer.read().rstrip(b'\n').split(b'\0')
    wanted = [(os.fsdecode(request[i]), request[i + 1].decode(), request[i + 2].decode())
              for i in range(0, len(request) - 2, 3)]
    proper = [w[0] for w in wanted if not any(p in ('', '.', '..', '.git') for p in w[0].split('/'))]
    kinds, (skip, unsure) = covered(proper), ignored(proper)
    kinds = {**dict.fromkeys(skip, 'ignored by Git'), **dict.fromkeys(unsure, UNSURE), **kinds}

    def said(result, rel, note):
        put('R', result)
        put('p', rel)
        put('n', note)
        out.flush()

    for rel, token, choice in wanted:
        try:
            if stopping or time.monotonic() > end:
                raise ValueError('out of time, so it was left')
            if rel not in proper:
                raise ValueError('not a file of this project')
            j = Judged(rel, kinds.get(rel))
            if j.done:
                said('u', rel, 'already in the project')
                continue
            if j.cap == 'n':
                raise ValueError(j.note)
            if j.gone or j.token != token:
                raise ValueError('changed since you reviewed it')
            o, t = j.ours, j.theirs
            picked = set(range(len(j.hunks))) if choice == 'w' else set(map(int, choice.split(',')))
            whole = j.cap == 'w' or len(picked) == len(j.hunks)
            if choice != 'w' and (j.cap != 'h' or any(not 0 <= i < len(j.hunks) or j.states[i] != 'o' for i in picked)):
                raise ValueError('changed since you reviewed it')
            data = t.data
            if j.cap == 'h':
                data = t.data if whole else build(j.base.data, t.data, j.hunks, picked)
                try:
                    data = merge(o.data, j.base.data, data)
                except ValueError:
                    raise ValueError('conflicts with a change in the project') from None
            perms = None if t.st is None else t.mode if o.st is None or whole and t.mode != j.base.mode else o.mode
            if o.st and data == o.data and perms == o.mode:
                said('u', rel, 'already in the project')
                continue
            path, missing, _ = nearest(rel)
            with directory(path) as fd:
                result = commit(rel, fd, path, missing, o, data, perms)
            said(result, rel, '' if whole else '%d of %d hunks' % (len(picked), len(j.hunks)))
        except (OSError, ValueError) as e:
            said('c', rel, getattr(e, 'strerror', None) or str(e).replace('stale parent; retry merge', CHANGED))
    sweep()
    put('E')


def keep(path, st, fd):
    """The group and access list stay, as far as this user may set them."""
    with contextlib.suppress(OSError):
        if os.fstat(fd).st_gid != st.st_gid:
            os.fchown(fd, -1, st.st_gid)
    with contextlib.suppress(OSError):
        for name in os.listxattr(path, follow_symlinks=False):
            if name.startswith(('user.', 'system.posix_acl')):
                os.setxattr(fd, name, os.getxattr(path, name, follow_symlinks=False))


try:
    for name in os.listdir('.'):
        # From a reader that was closed early.
        if name.startswith('tmp') and stat.S_ISDIR(os.lstat(name).st_mode):
            shutil.rmtree(name, ignore_errors=True)
    sweep()
    started = Baseline() if live else None
    take() if mode == 'take' else show(mode == 'list')
    out.flush()
except (OSError, ValueError) as e:
    sys.exit('review failed: %s' % e)
PY
  merge_main=$recover_lib$merge_main
}

# Read-only metadata for `/review`'s checkpoints and layer-info panel. Prints
# NUL-separated records (a tag letter and a value), ending with 'E'.
__cinnamon_vfs_review_info() {
  local id=${1#/tmp/cinnamon-vfs.}
  local layer=/tmp/cinnamon-vfs.$id
  local ckpts stack name ts cur i
  local -a slines=()
  if [[ ! $id =~ ^[a-zA-Z0-9]{10}$ ]]; then
    printf 'm.vfs: invalid layer ID %q\n' "$id" >&2
    return 2
  fi
  [[ -d $layer && -O $layer && ! -L $layer ]] || {
    printf 'm.vfs: unknown workspace %s\n' "$id" >&2
    return 1
  }
  ckpts=$("$__cinnamon_exe" --cinnamon-tool vfs checkpoints "$id") || return 1
  stack=$("$__cinnamon_exe" --cinnamon-tool vfs stack "$id") || return 1
  mapfile -t slines <<<"$stack"
  printf 'M%s\0' "${slines[0]-}"
  if (( ${#slines[@]} > 2 )); then printf 'U%s\0' "${slines[2]}"; fi
  if (( ${#slines[@]} > 3 )); then printf 'B%s\0' "${slines[3]}"; fi
  for ((i = 4; i < ${#slines[@]}; i++)); do
    [[ ${slines[i]} ]] && printf 'S%s\0' "${slines[i]}"
  done
  while IFS=' ' read -r name ts cur; do
    [[ $name ]] || continue
    ts=${ts#created_ms=}
    if [[ $cur == current ]]; then
      printf 'A%s\0C%s %s 1\0' "$name" "$name" "$ts"
    else
      printf 'C%s %s 0\0' "$name" "$ts"
    fi
  done <<<"$ckpts"
  python3 -I -c '
import json, os, stat, sys
fd = os.open(sys.argv[1], os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
try:
    if not stat.S_ISREG(os.fstat(fd).st_mode):
        sys.exit("m.vfs: invalid registry metadata")
    with os.fdopen(fd, "r", errors="surrogateescape") as f:
        fd = -1
        rec = json.load(f)
finally:
    if fd >= 0:
        os.close(fd)
out = sys.stdout.buffer
def put(kind, val):
    out.write(kind.encode() + val.encode("utf-8", "surrogateescape") + b"\0")
parent = rec.get("parent") or ""
if parent:
    put("P", parent)
st = rec.get("state") or {}
fork_of = st.get("fork_of") or ""
if fork_of:
    put("F", fork_of)
pol = rec.get("policy") or {}
for g in pol.get("read_only") or ():
    put("R", g)
for g in pol.get("deny") or ():
    put("D", g)
out.write(b"E\0")
' "$layer/registry.json"
}
