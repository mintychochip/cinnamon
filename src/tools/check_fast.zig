//! Which tests a change probably touches, for `m.check --fast`.
//!
//! The worker here compares the working tree with HEAD and picks a subset
//! with a static mapping per ecosystem, or it says why the whole suite has
//! to run. It never runs a test itself: the shell hands the command to
//! `m.verify`, so the check cache and the evidence layers see a subset
//! exactly as they see any other check, only labelled as a subset.
//!
//! Honesty matters more than coverage here. Static imports miss dynamic
//! loading, data a test reads by name, and anything outside the tree, so
//! a subset is a way to fail fast in the middle of a fix loop rather than
//! a smaller proof. Where the mapping isn't sound -- a build file, a
//! changed file no test reaches, a Zig or Rust suite whose compile is the
//! expensive part anyway -- this answers with the full suite and a reason
//! instead of guessing. Selection is bounded in files, bytes and time,
//! because a picker that costs as much as the suite trims nothing.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Str = []const u8;

const budget_ms = 3_000;
const max_paths = 20_000;
const max_changed = 256;
const max_files = 4_000;
const max_file_bytes = 512 * 1024;
const max_total_bytes = 24 * 1024 * 1024;

const Plan = struct { summary: Str, command: []const Str };

/// `check-fast zig|cargo|go|python-tests|python-root [--paths PATH...]`, for
/// the shell alone. One line says `full` and why, or `subset` and what was
/// picked, with the command's words one to a line after it.
const ParsedArgs = struct { kind: Str, explicit_paths: ?[]const Str };

fn parseArgs(args: []const Str) error{InvalidArgs}!ParsedArgs {
    if (args.len == 0) return error.InvalidArgs;
    if (args.len == 1) return .{ .kind = args[0], .explicit_paths = null };
    if (std.mem.eql(u8, args[1], "--paths")) {
        if (args.len == 2) return error.InvalidArgs;
        return .{ .kind = args[0], .explicit_paths = args[2..] };
    }
    return error.InvalidArgs;
}

pub fn run(arena: Allocator, io: Io, env: *const std.process.Environ.Map, out: *Io.Writer, args: []const Str) !u8 {
    const parsed = parseArgs(args) catch return 1;
    var git_env: ?std.process.Environ.Map = null;
    if (parsed.explicit_paths == null) {
        var cloned = env.clone(arena) catch return 1;
        for ([_][2]Str{ .{ "LC_ALL", "C" }, .{ "GIT_OPTIONAL_LOCKS", "0" }, .{ "GIT_TERMINAL_PROMPT", "0" }, .{ "GIT_NO_LAZY_FETCH", "1" } }) |pair|
            cloned.put(pair[0], pair[1]) catch return 1;
        git_env = cloned;
    }
    var s: Select = .{
        .a = arena,
        .io = io,
        .root = Io.Dir.cwd(),
        .git_env = git_env,
        .explicit_paths = parsed.explicit_paths,
        .deadline = Io.Clock.awake.now(io).toMilliseconds() + budget_ms,
    };
    if (s.plan(parsed.kind)) |plan| {
        try out.print("subset\t{s}\n", .{plan.summary});
        for (plan.command) |word| try out.print("{s}\n", .{word});
    } else |err| {
        if (err == error.Unknown) return 1;
        try out.print("full\t{s}\n", .{s.reason});
    }
    try out.flush();
    return 0;
}

const Select = struct {
    a: Allocator,
    io: Io,
    root: Io.Dir,
    git_env: ?std.process.Environ.Map = null,
    explicit_paths: ?[]const Str = null,
    deadline: i64,
    reason: Str = "selection couldn't establish what changed",
    changed: []const Str = &.{},
    paths: []const Str = &.{},
    scanned: usize = 0,
    bytes: usize = 0,

    fn bail(s: *Select, reason: Str) error{Full} {
        s.reason = reason;
        return error.Full;
    }

    fn inTime(s: *Select) !void {
        if (Io.Clock.awake.now(s.io).toMilliseconds() > s.deadline)
            return s.bail("selection took longer than it could save");
    }

    fn git(s: *Select, args: []const Str) !Str {
        try s.inTime();
        const argv = try std.mem.concat(s.a, Str, &.{ &.{ "git", "--no-optional-locks", "-c", "core.fsmonitor=false" }, args });
        const result = @import("../core/optional_tool.zig").run(s.a, s.io, .{
            .argv = argv,
            .environ_map = &s.git_env.?,
            .stdout_limit = .limited(8 * 1024 * 1024),
            .stderr_limit = .limited(64 * 1024),
            .timeout = .{ .duration = .{ .raw = .fromSeconds(3), .clock = .awake } },
        }) catch return s.bail("git didn't answer, so what changed isn't known");
        if (!result.term.success()) return s.bail("there's no Git HEAD to compare the working tree against");
        return result.stdout;
    }

    /// The changes since HEAD and the tree's files, both relative to the
    /// project. Committed work isn't in either answer on purpose: the
    /// lane serves a fix loop, and a clean tree has nothing to pick for.
    fn load(s: *Select) !void {
        const asked = try s.git(&.{ "rev-parse", "--show-prefix", "--verify", "HEAD^{commit}" });
        const split = std.mem.findScalar(u8, asked, '\n') orelse return s.bail("git didn't answer, so what changed isn't known");
        const prefix = asked[0..split];
        const status = try s.git(&.{ "status", "--porcelain=v1", "-z", "--untracked-files=all", "--no-renames" });
        var changed: std.ArrayList(Str) = .empty;
        var records = std.mem.splitScalar(u8, status, 0);
        while (records.next()) |record| {
            if (record.len == 0) continue;
            if (record.len < 4 or record[2] != ' ') return s.bail("git didn't answer, so what changed isn't known");
            if (record[0] == 'U' or record[1] == 'U' or std.mem.eql(u8, record[0..2], "AA") or std.mem.eql(u8, record[0..2], "DD"))
                return s.bail("the working tree has a conflict");
            const path = record[3..];
            if (!std.mem.startsWith(u8, path, prefix)) {
                if (!inert(path)) return s.bail("something outside this project changed too");
                continue;
            }
            if (changed.items.len >= max_changed) return s.bail("too much changed since HEAD for a subset to mean anything");
            try changed.append(s.a, path[prefix.len..]);
        }
        s.changed = changed.items;
        const listed = try s.git(&.{ "ls-files", "-z", "--cached", "--others", "--exclude-standard" });
        var paths: std.ArrayList(Str) = .empty;
        var names = std.mem.splitScalar(u8, listed, 0);
        while (names.next()) |path| {
            if (path.len == 0) continue;
            if (paths.items.len >= max_paths) return s.bail("the tree is too large to map cheaply");
            try paths.append(s.a, path);
        }
        std.mem.sort(Str, paths.items, {}, struct {
            fn less(_: void, x: Str, y: Str) bool {
                return std.mem.lessThan(u8, x, y);
            }
        }.less);
        s.paths = paths.items;
    }

    /// Explicit changed root-relative paths for `.git`-less trees such as
    /// `--source` scratch overlays. Walks `s.root` directly without Git.
    fn loadExplicit(s: *Select, explicit: []const Str) !void {
        if (explicit.len > max_changed) return s.bail("too many explicit changed paths for a subset to mean anything");
        var changed: std.ArrayList(Str) = .empty;
        for (explicit) |path| {
            if (!plain(path) or std.mem.eql(u8, path, ".git") or std.mem.startsWith(u8, path, ".git/"))
                return s.bail("an explicit changed path isn't plain enough to map safely");
            if (for (changed.items) |prev| {
                if (std.mem.eql(u8, prev, path)) break false;
            } else true) try changed.append(s.a, path);
        }
        s.changed = changed.items;
        try s.walkTree();
    }

    fn walkTree(s: *Select) !void {
        const top = s.root.openDir(s.io, ".", .{ .iterate = true, .follow_symlinks = false }) catch
            return s.bail("the tree couldn't be listed");
        defer top.close(s.io);
        var queue: std.ArrayList(Str) = .empty;
        var paths: std.ArrayList(Str) = .empty;
        try queue.append(s.a, "");
        var head: usize = 0;
        while (head < queue.items.len) : (head += 1) {
            try s.inTime();
            const prefix = queue.items[head];
            const dir = if (prefix.len == 0) top else top.openDir(s.io, prefix, .{ .iterate = true, .follow_symlinks = false }) catch
                return s.bail(try std.fmt.allocPrint(s.a, "{s} couldn't be listed", .{prefix}));
            defer if (prefix.len > 0) dir.close(s.io);
            var it = dir.iterate();
            while (it.next(s.io) catch return s.bail("the tree couldn't be listed")) |entry| {
                const kind = if (entry.kind == .unknown)
                    (dir.statFile(s.io, entry.name, .{ .follow_symlinks = false }) catch continue).kind
                else
                    entry.kind;
                if (kind == .directory) {
                    if (skipDir(entry.name)) continue;
                    const sub = if (prefix.len == 0)
                        try s.a.dupe(u8, entry.name)
                    else
                        try std.fmt.allocPrint(s.a, "{s}/{s}", .{ prefix, entry.name });
                    if (queue.items.len >= max_paths) return s.bail("the tree is too large to map cheaply");
                    try queue.append(s.a, sub);
                } else if (kind == .file) {
                    const rel = if (prefix.len == 0)
                        try s.a.dupe(u8, entry.name)
                    else
                        try std.fmt.allocPrint(s.a, "{s}/{s}", .{ prefix, entry.name });
                    if (paths.items.len >= max_paths) return s.bail("the tree is too large to map cheaply");
                    try paths.append(s.a, rel);
                }
            }
        }
        std.mem.sort(Str, paths.items, {}, struct {
            fn less(_: void, x: Str, y: Str) bool {
                return std.mem.lessThan(u8, x, y);
            }
        }.less);
        s.paths = paths.items;
    }

    /// The changed files a mapping has to explain. Prose and CI config
    /// don't pick tests, and a path the shell protocol can't carry
    /// plainly sends the whole lane back to the full suite.
    fn relevant(s: *Select) ![]const Str {
        var out: std.ArrayList(Str) = .empty;
        for (s.changed) |path| {
            if (inert(path)) continue;
            if (!plain(path)) return s.bail("a changed path isn't plain enough to map safely");
            try out.append(s.a, path);
        }
        if (out.items.len == 0)
            return s.bail(if (s.explicit_paths != null)
                "nothing in the given paths can pick a test"
            else
                "nothing has changed since HEAD that a test could be picked for");
        return out.items;
    }

    /// One source file, or null when it was deleted. A symlink, a huge
    /// file or too many of them is doubt, and doubt runs everything.
    fn read(s: *Select, path: Str) !?Str {
        try s.inTime();
        const stat = s.root.statFile(s.io, path, .{ .follow_symlinks = false }) catch |err| {
            if (err == error.FileNotFound) return null;
            return s.bail(try std.fmt.allocPrint(s.a, "{s} couldn't be read", .{path}));
        };
        if (stat.kind != .file) return s.bail(try std.fmt.allocPrint(s.a, "{s} isn't a plain file", .{path}));
        s.scanned += 1;
        s.bytes += @intCast(stat.size);
        if (s.scanned > max_files or stat.size > max_file_bytes or s.bytes > max_total_bytes)
            return s.bail("the tree is too large to map cheaply");
        return s.root.readFileAlloc(s.io, path, s.a, .limited(max_file_bytes)) catch
            return s.bail(try std.fmt.allocPrint(s.a, "{s} couldn't be read", .{path}));
    }

    fn plan(s: *Select, kind: Str) !Plan {
        // Compiling is the expensive part of both, and neither maps a
        // changed file to test names the runner will reliably honour:
        // build.zig decides whether a filter reaches a test at all, and
        // a Cargo test name says nothing about which file it came from.
        if (std.mem.eql(u8, kind, "zig"))
            return s.bail("zig build test compiles every test and build.zig decides whether a filter would even reach them, so a subset would save little and could run nothing");
        if (std.mem.eql(u8, kind, "cargo"))
            return s.bail("cargo test compiles the whole crate and its test names don't map back to changed files reliably");
        const python = std.mem.eql(u8, kind, "python-tests") or std.mem.eql(u8, kind, "python-root");
        if (!python and !std.mem.eql(u8, kind, "go")) return error.Unknown;
        if (s.explicit_paths) |explicit| {
            try s.loadExplicit(explicit);
        } else {
            try s.load();
        }
        const changed = try s.relevant();
        if (python) return pythonPlan(s, if (std.mem.eql(u8, kind, "python-tests")) "tests" else "", changed);
        return goPlan(s, changed);
    }
};

fn skipDir(name: Str) bool {
    for ([_]Str{ ".git", ".zig-cache", "zig-out", "zig-pkg", "node_modules", "__pycache__", ".cache", "target", "build", "dist" }) |skip|
        if (std.mem.eql(u8, name, skip)) return true;
    return false;
}

fn inert(path: Str) bool {
    if (std.mem.startsWith(u8, path, ".github/")) return true;
    const name = basename(path);
    for ([_]Str{ "LICENSE", "LICENCE", "COPYING" }) |prefix|
        if (std.mem.startsWith(u8, name, prefix)) return true;
    if (std.mem.eql(u8, name, ".gitignore") or std.mem.eql(u8, name, ".gitattributes")) return true;
    const ext = std.fs.path.extension(path);
    for ([_]Str{ ".md", ".markdown", ".rst", ".adoc" }) |skip|
        if (std.ascii.eqlIgnoreCase(ext, skip)) return true;
    return false;
}

/// The words this sends the shell are one to a line and get printed back
/// to the model, so a path has to be ordinary before it travels.
fn plain(path: Str) bool {
    if (path.len == 0 or path.len > 256 or path[0] == '/') return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
        for (part) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, "._+-", c) == null) return false;
    }
    return true;
}

fn basename(path: Str) Str {
    const at = std.mem.findScalarLast(u8, path, '/') orelse return path;
    return path[at + 1 ..];
}

fn dirname(path: Str) Str {
    const at = std.mem.findScalarLast(u8, path, '/') orelse return "";
    return path[0..at];
}

fn hasComponent(path: Str, want: Str) bool {
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| if (std.mem.eql(u8, part, want)) return true;
    return false;
}

/// `2 of 3 test files for the changes since HEAD (a, b)`, with the list
/// cut short before it costs more to read than it tells anyone.
fn describe(a: Allocator, picked: []const Str, total: usize, what: Str, basis: Str) !Str {
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "{d} of {d} {s} for {s} (", .{ picked.len, total, what, basis });
    for (picked[0..@min(picked.len, 8)], 0..) |name, i| {
        if (i > 0) try out.appendSlice(a, ", ");
        try out.appendSlice(a, name);
    }
    if (picked.len > 8) try out.print(a, ", and {d} more", .{picked.len - 8});
    try out.append(a, ')');
    return out.items;
}

// -- Python: the tests whose imports reach a changed module ----------------

const PyFile = struct {
    path: Str,
    text: Str = "",
    is_test: bool = false,
    deps: std.ArrayList(usize) = .empty,
};

fn pythonWide(path: Str) bool {
    const name = basename(path);
    for ([_]Str{ "pyproject.toml", "setup.py", "setup.cfg", "Pipfile", "Pipfile.lock", "poetry.lock", "uv.lock", "tox.ini", "pytest.ini", ".python-version", "conftest.py", "MANIFEST.in", "Makefile", "makefile", "GNUmakefile" }) |wide|
        if (std.mem.eql(u8, name, wide)) return true;
    return std.mem.startsWith(u8, name, "requirements") and std.mem.endsWith(u8, name, ".txt");
}

/// What `unittest discover` would load from `start`: test*.py there, and
/// the same inside packages below it. A test outside that reach isn't in
/// the full suite either, so a subset of it can't include one.
fn discoverable(path: Str, start: Str, inits: *const std.array_hash_map.String(void)) bool {
    if (!std.mem.startsWith(u8, basename(path), "test")) return false;
    var rest = path;
    if (start.len > 0) {
        if (!std.mem.startsWith(u8, path, start) or path.len <= start.len or path[start.len] != '/') return false;
        rest = path[start.len + 1 ..];
    }
    var dir = dirname(rest);
    while (dir.len > 0) {
        var buf: [300]u8 = undefined;
        const init = if (start.len > 0)
            std.fmt.bufPrint(&buf, "{s}/{s}/__init__.py", .{ start, dir }) catch return false
        else
            std.fmt.bufPrint(&buf, "{s}/__init__.py", .{dir}) catch return false;
        if (!inits.contains(init)) return false;
        dir = dirname(dir);
    }
    return true;
}

fn pythonPlan(s: *Select, start: Str, changed: []const Str) !Plan {
    const a = s.a;
    for (changed) |path| {
        if (pythonWide(path))
            return s.bail(try std.fmt.allocPrint(a, "{s} can change how every Python test runs", .{path}));
        if (!std.mem.endsWith(u8, path, ".py"))
            return s.bail(try std.fmt.allocPrint(a, "{s} isn't Python, so imports can't say which tests read it", .{path}));
    }

    var files: std.ArrayList(PyFile) = .empty;
    var inits: std.array_hash_map.String(void) = .empty;
    var at_path: std.array_hash_map.String(usize) = .empty;
    for (s.paths) |path| {
        if (!std.mem.endsWith(u8, path, ".py")) continue;
        if (!plain(path)) return s.bail("a Python path isn't plain enough to map safely");
        const text = try s.read(path) orelse continue;
        // A module loaded by a computed name is invisible to imports,
        // and it could be exactly the one that changed.
        if (std.mem.find(u8, text, "import_module") != null or std.mem.find(u8, text, "__import__") != null)
            return s.bail(try std.fmt.allocPrint(a, "{s} imports dynamically, so imports can't say what it loads", .{path}));
        if (std.mem.eql(u8, basename(path), "__init__.py")) try inits.put(a, path, {});
        try at_path.put(a, path, files.items.len);
        try files.append(a, .{ .path = path, .text = text });
    }
    var total: usize = 0;
    for (files.items) |*file| {
        file.is_test = discoverable(file.path, start, &inits);
        if (file.is_test) total += 1;
    }
    if (total == 0) return s.bail("unittest discover wouldn't find any test files here");
    // A package __init__ runs before every test under it, changed or not.
    for (changed) |path| if (std.mem.eql(u8, basename(path), "__init__.py")) {
        const dir = dirname(path);
        for (files.items) |file| if (file.is_test and (dir.len == 0 or
            (std.mem.startsWith(u8, file.path, dir) and file.path.len > dir.len and file.path[dir.len] == '/')))
            return s.bail(try std.fmt.allocPrint(a, "{s} runs before every test under it", .{path}));
    };
    // Deleted modules keep their names, so a test that still imports one
    // gets picked and fails there rather than passing by omission.
    var changed_at: std.ArrayList(usize) = .empty;
    for (changed) |path| {
        if (at_path.get(path)) |i| {
            try changed_at.append(a, i);
        } else {
            try changed_at.append(a, files.items.len);
            try files.append(a, .{ .path = path });
        }
    }

    // Every dotted name a file could be imported by. Suffixes cover a
    // src layout and tests on the path, and a collision only picks an
    // extra test, which is the safe direction for a subset to be wrong.
    var by_name: std.array_hash_map.String(std.ArrayList(usize)) = .empty;
    for (files.items, 0..) |file, i| {
        const dotted = try a.dupe(u8, file.path[0 .. file.path.len - 3]);
        for (dotted) |*c| if (c.* == '/') {
            c.* = '.';
        };
        var name: Str = dotted;
        if (std.mem.endsWith(u8, name, ".__init__")) name = name[0 .. name.len - 9];
        if (std.mem.eql(u8, name, "__init__")) continue;
        while (true) {
            const slot = try by_name.getOrPut(a, name);
            if (!slot.found_existing) slot.value_ptr.* = .empty;
            try slot.value_ptr.append(a, i);
            const dot = std.mem.findScalar(u8, name, '.') orelse break;
            name = name[dot + 1 ..];
        }
    }
    var importers = try a.alloc(std.ArrayList(usize), files.items.len);
    for (importers) |*list| list.* = .empty;
    for (files.items, 0..) |*file, i| {
        for (try pythonImports(a, file.path, file.text)) |target| {
            // The target and each package above it, since importing
            // pkg.mod runs pkg/__init__.py on the way.
            var name: ?Str = target;
            while (name) |n| {
                if (by_name.get(n)) |found| for (found.items) |j| {
                    if (j != i and std.mem.findScalar(usize, file.deps.items, j) == null)
                        try file.deps.append(a, j);
                };
                name = if (std.mem.findScalarLast(u8, n, '.')) |dot| n[0..dot] else null;
            }
        }
        for (file.deps.items) |j| try importers[j].append(a, i);
    }

    const picked = try a.alloc(bool, files.items.len);
    @memset(picked, false);
    for (changed_at.items, changed) |from, path| {
        var reached: usize = 0;
        var seen = try a.alloc(bool, files.items.len);
        @memset(seen, false);
        var queue: std.ArrayList(usize) = .empty;
        try queue.append(a, from);
        seen[from] = true;
        var head: usize = 0;
        while (head < queue.items.len) : (head += 1) {
            const i = queue.items[head];
            if (files.items[i].is_test) {
                picked[i] = true;
                reached += 1;
            }
            for (importers[i].items) |j| if (!seen[j]) {
                seen[j] = true;
                try queue.append(a, j);
            };
        }
        if (reached == 0)
            return s.bail(try std.fmt.allocPrint(a, "no test imports {s}, so a subset couldn't say anything about it", .{path}));
    }
    // Discover picks by file name, so a test sharing one with a picked
    // test runs too. Count it rather than run it unmentioned.
    for (files.items, 0..) |file, i| if (file.is_test and !picked[i]) {
        for (files.items, 0..) |other, j| if (picked[j] and std.mem.eql(u8, basename(file.path), basename(other.path))) {
            picked[i] = true;
            break;
        };
    };

    var names: std.ArrayList(Str) = .empty;
    var patterns: std.ArrayList(Str) = .empty;
    for (files.items, 0..) |file, i| if (picked[i]) {
        try names.append(a, file.path);
        const pattern = basename(file.path);
        if (for (patterns.items) |p| {
            if (std.mem.eql(u8, p, pattern)) break false;
        } else true) try patterns.append(a, pattern);
    };
    if (names.items.len >= total)
        return s.bail("every test reaches something that changed, so the likely tests are the whole suite");
    // Discover itself, once per file name, in one process. Loading test
    // files by path instead would change what their imports of helpers
    // beside them mean, and a subset that can't import isn't faster.
    const runner = "import sys,unittest;l=unittest.TestLoader();" ++
        "s=unittest.TestSuite(l.discover(sys.argv[1],pattern=p) for p in sys.argv[2:]);" ++
        "n=s.countTestCases();sys.stderr.write('' if n else 'cinnamon subset: the picked files hold no test cases\\n');" ++
        "sys.exit(1 if n==0 or not unittest.TextTestRunner(verbosity=2).run(s).wasSuccessful() else 0)";
    var command: std.ArrayList(Str) = .empty;
    try command.appendSlice(a, &.{ "python3", "-c", runner, if (start.len > 0) start else "." });
    try command.appendSlice(a, patterns.items);
    const basis: Str = if (s.explicit_paths != null) "the given paths" else "the changes since HEAD";
    return .{ .summary = try describe(a, names.items, total, "test files", basis), .command = command.items };
}

/// The dotted names one Python file imports, read lexically. Docstrings
/// and comments of imports can only add a name, which picks an extra
/// test at worst, so this doesn't try to tell them from real code.
fn pythonImports(a: Allocator, path: Str, text: Str) ![]const Str {
    var targets: std.ArrayList(Str) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var logical: std.ArrayList(u8) = .empty;
    var depth: i32 = 0;
    while (true) {
        const line = lines.next();
        if (line == null and logical.items.len == 0) break;
        if (line) |raw| {
            const trimmed = std.mem.trim(u8, raw, " \t\r");
            if (logical.items.len == 0 and !startsWord(trimmed, "import") and !startsWord(trimmed, "from")) continue;
            try logical.appendSlice(a, raw);
            try logical.append(a, ' ');
            depth += @intCast(std.mem.count(u8, raw, "("));
            depth -= @intCast(std.mem.count(u8, raw, ")"));
            if (depth > 0 or std.mem.endsWith(u8, trimmed, "\\")) continue;
        }
        var statements = std.mem.splitScalar(u8, logical.items, ';');
        while (statements.next()) |statement| try pythonStatement(a, path, statement, &targets);
        logical = .empty;
        depth = 0;
        if (line == null) break;
    }
    return targets.items;
}

fn startsWord(text: Str, word: Str) bool {
    return std.mem.startsWith(u8, text, word) and text.len > word.len and
        (text[word.len] == ' ' or text[word.len] == '\t');
}

fn dottedToken(text: Str) Str {
    var n: usize = 0;
    while (n < text.len and (std.ascii.isAlphanumeric(text[n]) or text[n] == '_' or text[n] == '.')) n += 1;
    return std.mem.trimEnd(u8, text[0..n], ".");
}

fn pythonStatement(a: Allocator, path: Str, raw: Str, targets: *std.ArrayList(Str)) !void {
    const no_comment = raw[0 .. std.mem.findScalar(u8, raw, '#') orelse raw.len];
    const text = std.mem.trim(u8, no_comment, " \t\r\\");
    if (startsWord(text, "import")) {
        var parts = std.mem.splitScalar(u8, text[6..], ',');
        while (parts.next()) |part| {
            const name = dottedToken(std.mem.trim(u8, part, " \t\r\\()"));
            if (name.len > 0) try targets.append(a, name);
        }
        return;
    }
    if (!startsWord(text, "from")) return;
    const rest = std.mem.trim(u8, text[4..], " \t");
    var dots: usize = 0;
    while (dots < rest.len and rest[dots] == '.') dots += 1;
    const module = dottedToken(rest[dots..]);
    const after = std.mem.trim(u8, rest[dots + module.len ..], " \t");
    if (!startsWord(after, "import") and !std.mem.eql(u8, after, "import")) return;
    var base: Str = module;
    if (dots > 0) {
        // Relative to the file's package, one dot being that package.
        var parts: std.ArrayList(Str) = .empty;
        if (dirname(path).len > 0) {
            var split = std.mem.splitScalar(u8, dirname(path), '/');
            while (split.next()) |part| try parts.append(a, part);
        }
        if (dots - 1 > parts.items.len) return;
        const kept = parts.items[0 .. parts.items.len - (dots - 1)];
        base = try std.mem.join(a, ".", kept);
        if (module.len > 0) base = if (base.len > 0) try std.fmt.allocPrint(a, "{s}.{s}", .{ base, module }) else module;
    }
    if (base.len > 0) try targets.append(a, base);
    var names = std.mem.splitScalar(u8, after[6..], ',');
    while (names.next()) |part| {
        const name = dottedToken(std.mem.trim(u8, part, " \t\r\\()"));
        // `from pkg import mod` may name a submodule or a symbol. Both
        // spellings go in; a symbol simply matches no file.
        if (name.len > 0 and std.mem.findScalar(u8, name, '.') == null)
            try targets.append(a, if (base.len > 0) try std.fmt.allocPrint(a, "{s}.{s}", .{ base, name }) else name);
    }
}

// -- Go: the packages with tests that reach a changed package --------------

const GoPackage = struct {
    dir: Str,
    tests: bool = false,
    /// Packages its ordinary files import, and the extra ones only its
    /// tests import. They're kept apart because a test import doesn't
    /// make an importer of this package depend on anything.
    deps: std.ArrayList(usize) = .empty,
    test_deps: std.ArrayList(usize) = .empty,
};

fn goPlan(s: *Select, changed: []const Str) !Plan {
    const a = s.a;
    const mod = try s.read("go.mod") orelse return s.bail("go.mod isn't there to name the module");
    var module: Str = "";
    var mod_lines = std.mem.splitScalar(u8, mod, '\n');
    while (mod_lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (startsWord(line, "module")) module = std.mem.trim(u8, line[6..], " \t\r\"");
        if (startsWord(line, "replace") or std.mem.startsWith(u8, line, "replace("))
            return s.bail("go.mod replaces a dependency, so import paths may not name the tree they look like");
    }
    if (module.len == 0) return s.bail("go.mod doesn't name a module");
    var nested: std.ArrayList(Str) = .empty;
    for (s.paths) |path| if (std.mem.eql(u8, basename(path), "go.mod") and !std.mem.eql(u8, path, "go.mod"))
        try nested.append(a, dirname(path));

    const GoFile = struct { dir: Str, is_test: bool, imports: []const Str };
    var files: std.ArrayList(GoFile) = .empty;
    var packages: std.ArrayList(GoPackage) = .empty;
    var at_dir: std.array_hash_map.String(usize) = .empty;
    for (s.paths) |path| {
        if (!std.mem.endsWith(u8, path, ".go")) continue;
        if (std.mem.startsWith(u8, path, "vendor/") or hasComponent(path, "testdata")) continue;
        if (underAny(path, nested.items)) continue;
        // The go tool ignores directories whose names start with a dot
        // or an underscore, so ./... never tests them either.
        var ignored = false;
        var parts = std.mem.splitScalar(u8, dirname(path), '/');
        while (parts.next()) |part| if (part.len > 0 and (part[0] == '.' or part[0] == '_')) {
            ignored = true;
        };
        if (ignored) continue;
        if (!plain(path)) return s.bail("a Go path isn't plain enough to map safely");
        const text = try s.read(path) orelse continue;
        const dir = dirname(path);
        const is_test = std.mem.endsWith(u8, path, "_test.go");
        const at = at_dir.get(dir) orelse blk: {
            try at_dir.put(a, dir, packages.items.len);
            try packages.append(a, .{ .dir = dir });
            break :blk packages.items.len - 1;
        };
        if (is_test) packages.items[at].tests = true;
        try files.append(a, .{ .dir = dir, .is_test = is_test, .imports = try goImports(a, text, module) });
    }
    var total: usize = 0;
    for (packages.items) |package| if (package.tests) {
        total += 1;
    };
    if (total == 0) return s.bail("no Go package here has tests");
    for (files.items) |file| {
        const from = at_dir.get(file.dir).?;
        for (file.imports) |dir| {
            const to = at_dir.get(dir) orelse continue;
            if (to == from) continue;
            const list = if (file.is_test) &packages.items[from].test_deps else &packages.items[from].deps;
            if (std.mem.findScalar(usize, list.items, to) == null) try list.append(a, to);
        }
    }
    var importers = try a.alloc(std.ArrayList(usize), packages.items.len);
    for (importers) |*list| list.* = .empty;
    for (packages.items, 0..) |package, i| for (package.deps.items) |j| try importers[j].append(a, i);

    const prod = try a.alloc(bool, packages.items.len);
    const tested = try a.alloc(bool, packages.items.len);
    @memset(prod, false);
    @memset(tested, false);
    for (changed) |path| {
        const name = basename(path);
        if (std.mem.startsWith(u8, path, "vendor/") or
            for ([_]Str{ "go.mod", "go.sum", "go.work", "go.work.sum", ".go-version", "Makefile", "makefile", "GNUmakefile" }) |wide| {
                if (std.mem.eql(u8, name, wide)) break true;
            } else false)
            return s.bail(try std.fmt.allocPrint(a, "{s} can change how every Go package builds", .{path}));
        if (underAny(path, nested.items))
            return s.bail(try std.fmt.allocPrint(a, "{s} is in a nested Go module", .{path}));
        // testdata belongs to the package beside it, however deep. Any
        // other file in a package may be embedded or read by it, so it
        // counts as that package changing.
        var dir: Str = dirname(path);
        var is_test = std.mem.endsWith(u8, path, "_test.go");
        if (std.mem.startsWith(u8, path, "testdata/")) {
            dir = "";
            is_test = true;
        } else if (std.mem.find(u8, path, "/testdata/")) |at| {
            dir = path[0..at];
            is_test = true;
        }
        const at = at_dir.get(dir) orelse
            return s.bail(try std.fmt.allocPrint(a, "{s} isn't in a Go package, so packages can't say which tests read it", .{path}));
        if (is_test) tested[at] = true else prod[at] = true;
    }

    const picked = try a.alloc(bool, packages.items.len);
    @memset(picked, false);
    for (packages.items, 0..) |package, from| {
        if (!prod[from] and !tested[from]) continue;
        var reached: usize = 0;
        if (prod[from]) {
            // Everything that imports the changed package, transitively,
            // then the tests of those packages and any test that imports
            // one of them only for testing.
            var seen = try a.alloc(bool, packages.items.len);
            @memset(seen, false);
            var queue: std.ArrayList(usize) = .empty;
            try queue.append(a, from);
            seen[from] = true;
            var head: usize = 0;
            while (head < queue.items.len) : (head += 1) {
                for (importers[queue.items[head]].items) |j| if (!seen[j]) {
                    seen[j] = true;
                    try queue.append(a, j);
                };
            }
            for (packages.items, 0..) |other, i| if (other.tests and (seen[i] or
                for (other.test_deps.items) |j| {
                    if (seen[j]) break true;
                } else false))
            {
                picked[i] = true;
                reached += 1;
            };
        }
        if (tested[from] and package.tests) {
            picked[from] = true;
            reached += 1;
        }
        if (reached == 0)
            return s.bail(try std.fmt.allocPrint(a, "no package with tests reaches {s}, so a subset couldn't say anything about it", .{if (package.dir.len > 0) package.dir else "the root package"}));
    }

    var names: std.ArrayList(Str) = .empty;
    var command: std.ArrayList(Str) = .empty;
    try command.appendSlice(a, &.{ "go", "test" });
    for (packages.items, 0..) |package, i| if (picked[i]) {
        const name = if (package.dir.len > 0) try std.fmt.allocPrint(a, "./{s}", .{package.dir}) else ".";
        try names.append(a, name);
        try command.append(a, name);
    };
    if (names.items.len >= total)
        return s.bail("every package with tests reaches something that changed, so the likely tests are the whole suite");
    const basis: Str = if (s.explicit_paths != null) "the given paths" else "the changes since HEAD";
    return .{ .summary = try describe(a, names.items, total, "packages with tests", basis), .command = command.items };
}

fn underAny(path: Str, dirs: []const Str) bool {
    for (dirs) |dir| if (dir.len > 0 and std.mem.startsWith(u8, path, dir) and
        path.len > dir.len and path[dir.len] == '/') return true;
    return false;
}

/// The directories inside this module that one Go file imports. Imports
/// elsewhere can't be changed by this tree, so they aren't kept.
fn goImports(a: Allocator, text: Str, module: Str) ![]const Str {
    var dirs: std.ArrayList(Str) = .empty;
    var block = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (std.mem.startsWith(u8, line, "//")) continue;
        var rest: ?Str = null;
        if (block) {
            block = std.mem.findScalar(u8, line, ')') == null;
            rest = line;
        } else if (startsWord(line, "import")) {
            rest = std.mem.trim(u8, line[6..], " \t");
            if (std.mem.startsWith(u8, rest.?, "(")) {
                // gofmt puts the parenthesis alone, but an import may
                // still share its line, and missing one is the bad way
                // for a subset to be wrong.
                block = std.mem.findScalar(u8, rest.?, ')') == null;
                rest = std.mem.trim(u8, rest.?[1..], " \t");
            }
        }
        const value = rest orelse continue;
        const open = std.mem.findAny(u8, value, "\"`") orelse continue;
        const quote = value[open];
        const close = std.mem.findScalarPos(u8, value, open + 1, quote) orelse continue;
        const path = value[open + 1 .. close];
        if (std.mem.eql(u8, path, module)) {
            try dirs.append(a, "");
        } else if (std.mem.startsWith(u8, path, module) and path.len > module.len and path[module.len] == '/') {
            try dirs.append(a, path[module.len + 1 ..]);
        }
    }
    return dirs.items;
}

test "python imports cover aliases, packages, relatives and wrapped lists" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const found = try pythonImports(a, "src/pkg/mod.py", "import os, calc as c\nfrom report import show\nfrom . import sibling\n" ++
        "from ..other import thing\nfrom pkg import (\n    alpha,\n    beta as b,\n)\n" ++
        "value = 1  # import comment\nimport late; import later\n");
    for ([_]Str{ "os", "calc", "report", "report.show", "src.pkg", "src.pkg.sibling", "src.other", "src.other.thing", "pkg", "pkg.alpha", "pkg.beta", "late", "later" }) |want| {
        var seen = false;
        for (found) |got| if (std.mem.eql(u8, got, want)) {
            seen = true;
        };
        try std.testing.expect(seen);
    }
}

test "go imports keep only this module, in either spelling" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const found = try goImports(a, "package x\nimport \"fmt\"\nimport (\n\t\"example.com/x/calc\"\n" ++
        "\t_ \"example.com/x\"\n\t// \"example.com/x/ghost\"\n\t\"other.example/y\"\n)\n" ++
        "const s = \"example.com/x/notanimport\"\n" ++
        "import (_ \"example.com/x/web\"\n\"testing\")\n" ++
        "const t = \"example.com/x/also not\"\n", "example.com/x");
    try std.testing.expectEqual(3, found.len);
    try std.testing.expectEqualStrings("calc", found[0]);
    try std.testing.expectEqualStrings("", found[1]);
    try std.testing.expectEqualStrings("web", found[2]);
    try std.testing.expect(plain("tests/test_calc.py") and !plain("a b.py") and !plain("../x.py") and !plain("a//b"));
    try std.testing.expect(inert("docs/a.md") and inert(".github/workflows/ci.yml") and !inert("tests/data.json"));
}

test "parseArgs supports optional --paths and rejects malformed forms" {
    const plain_call = try parseArgs(&.{"python-tests"});
    try std.testing.expectEqualStrings("python-tests", plain_call.kind);
    try std.testing.expect(plain_call.explicit_paths == null);

    const with_paths = try parseArgs(&.{ "go", "--paths", "pkg/a/a.go", "pkg/b/b.go" });
    try std.testing.expectEqualStrings("go", with_paths.kind);
    try std.testing.expectEqual(2, with_paths.explicit_paths.?.len);
    try std.testing.expectEqualStrings("pkg/a/a.go", with_paths.explicit_paths.?[0]);
    try std.testing.expectEqualStrings("pkg/b/b.go", with_paths.explicit_paths.?[1]);

    try std.testing.expectError(error.InvalidArgs, parseArgs(&.{}));
    try std.testing.expectError(error.InvalidArgs, parseArgs(&.{ "python-tests", "--paths" }));
    try std.testing.expectError(error.InvalidArgs, parseArgs(&.{ "python-tests", "--bogus", "a.py" }));
}

test "explicit --paths selects python and go subsets without git and falls back safely" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // .git-less Python tree with an unrelated cache dir that skipDir ignores.
    try tmp.dir.createDirPath(io, "pkg");
    try tmp.dir.createDirPath(io, "tests");
    try tmp.dir.createDirPath(io, "node_modules/bad");
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg/__init__.py", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg/a.py", .data = "x = 1\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg/b.py", .data = "y = 2\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg/orphan.py", .data = "z = 3\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "tests/test_a.py", .data = "from pkg import a\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "tests/test_b.py", .data = "from pkg import b\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "node_modules/bad/dyn.py", .data = "__import__('os')\n" });

    var py_ok: Select = .{
        .a = a,
        .io = io,
        .root = tmp.dir,
        .explicit_paths = &.{"pkg/a.py"},
        .deadline = Io.Clock.awake.now(io).toMilliseconds() + budget_ms,
    };
    const py_plan = try py_ok.plan("python-tests");
    try std.testing.expect(std.mem.indexOf(u8, py_plan.summary, "1 of 2 test files for the given paths (tests/test_a.py)") != null);
    try std.testing.expectEqualStrings("test_a.py", py_plan.command[py_plan.command.len - 1]);

    // Invalid explicit path falls back to full.
    var py_bad: Select = .{
        .a = a,
        .io = io,
        .root = tmp.dir,
        .explicit_paths = &.{"../escape.py"},
        .deadline = Io.Clock.awake.now(io).toMilliseconds() + budget_ms,
    };
    try std.testing.expectError(error.Full, py_bad.plan("python-tests"));
    try std.testing.expect(std.mem.indexOf(u8, py_bad.reason, "plain enough") != null);

    // .git path falls back to full.
    var py_git: Select = .{
        .a = a,
        .io = io,
        .root = tmp.dir,
        .explicit_paths = &.{".git/config"},
        .deadline = Io.Clock.awake.now(io).toMilliseconds() + budget_ms,
    };
    try std.testing.expectError(error.Full, py_git.plan("python-tests"));
    try std.testing.expect(std.mem.indexOf(u8, py_git.reason, "plain enough") != null);

    // Inert-only explicit path falls back to full with honest reason.
    var py_inert: Select = .{
        .a = a,
        .io = io,
        .root = tmp.dir,
        .explicit_paths = &.{"docs/notes.md"},
        .deadline = Io.Clock.awake.now(io).toMilliseconds() + budget_ms,
    };
    try std.testing.expectError(error.Full, py_inert.plan("python-tests"));
    try std.testing.expect(std.mem.indexOf(u8, py_inert.reason, "given paths") != null);

    // Unreached Python module falls back to full.
    var py_orphan: Select = .{
        .a = a,
        .io = io,
        .root = tmp.dir,
        .explicit_paths = &.{"pkg/orphan.py"},
        .deadline = Io.Clock.awake.now(io).toMilliseconds() + budget_ms,
    };
    try std.testing.expectError(error.Full, py_orphan.plan("python-tests"));
    try std.testing.expect(std.mem.indexOf(u8, py_orphan.reason, "no test imports") != null);

    // .git-less Go module selects only the affected package.
    try tmp.dir.createDirPath(io, "one");
    try tmp.dir.createDirPath(io, "two");
    try tmp.dir.writeFile(io, .{ .sub_path = "go.mod", .data = "module example.com/m\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "one/one.go", .data = "package one\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "one/one_test.go", .data = "package one\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "two/two.go", .data = "package two\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "two/two_test.go", .data = "package two\n" });

    var go_ok: Select = .{
        .a = a,
        .io = io,
        .root = tmp.dir,
        .explicit_paths = &.{"one/one.go"},
        .deadline = Io.Clock.awake.now(io).toMilliseconds() + budget_ms,
    };
    const go_plan = try go_ok.plan("go");
    try std.testing.expect(std.mem.indexOf(u8, go_plan.summary, "1 of 2 packages with tests for the given paths (./one)") != null);
    try std.testing.expectEqualStrings("./one", go_plan.command[go_plan.command.len - 1]);
}
