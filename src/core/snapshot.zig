//! What the working tree held at one moment, for `/undo` and `/diff`.
//!
//! Git does the listing and keeps the copies, but in a git directory of
//! sairen's own: its index, objects, configuration and attributes are all
//! private. Nothing here writes to the user's `.git`, and nothing the user
//! configured can run or change a byte on the way in or out.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Env = std.process.Environ.Map;
const platform = @import("platform");
const linux = platform.linux;
const posix = platform.posix;

/// An untracked file over this isn't copied. One the snapshot already
/// knows can grow further before it's given up on.
pub const max_new = 10 * 1024 * 1024;
const max_known = 100 * 1024 * 1024;
/// More than this in one go is a home directory or a data set, not source.
const max_copied = 1024 * 1024 * 1024;
const max_copied_files = 200_000;
const time_limit_ms = 120_000;
/// For tidying up after an undo, with the user waiting.
const sweep_limit_ms = 10_000;
const max_git_output = 512 * 1024 * 1024;
const max_git_errors = 16 * 1024 * 1024;
const max_exclude_bytes = 1024 * 1024;
// The small files a snapshot keeps about itself.
const max_repo_bytes = 64 * 1024;
const max_tree_bytes = 256;
const max_settled_bytes = 64;
const copy_buffer_bytes = 64 * 1024;

const private_dir: Io.File.Permissions = @fromBackingInt(@as(posix.mode_t, 0o700));
const private_file: Io.File.Permissions = @fromBackingInt(@as(posix.mode_t, 0o600));

/// Before a turn it also notes what is there but not copied, so undoing the
/// turn can tell a file it created from one that only came into view.
pub const Phase = enum { before, after };

pub const Skip = struct {
    path: []const u8,
    why: enum { large, unreadable },
    /// Changes when the file does.
    stamp: []const u8,

    pub fn reason(s: Skip) []const u8 {
        return switch (s.why) {
            .large => "too large to copy",
            .unreadable => "it couldn't be read",
        };
    }
};

/// A file under a new name, and where it was before the turn. It's the same
/// file on disk, so this holds even if it was edited since.
pub const Moved = struct { path: []const u8, from: []const u8 };

pub const Snapshot = struct {
    arena: std.heap.ArenaAllocator,
    tree: []const u8 = "",
    skipped: []const Skip = &.{},
    /// Ignored files, nested repositories and folders git couldn't look
    /// into. A directory ends with a slash and stands for all of it.
    hidden: []const []const u8 = &.{},
    /// Written after the turn had ended, and so not by it.
    late: []const []const u8 = &.{},
    /// Only files the snapshot before had copied count, so one that was
    /// ignored or too large isn't here.
    moved: []const Moved = &.{},
    /// What was written before this isn't the work of what came next. It's
    /// when this was started, until the wait for a turn's first tool moves
    /// it up to right before that. In nanoseconds of the clock files go by.
    began: i96 = 0,
    /// Directories holding nothing that was copied, empty ones included.
    dirs: []const []const u8 = &.{},

    pub fn deinit(s: *Snapshot) void {
        s.arena.deinit();
    }

    pub fn clone(s: *const Snapshot, gpa: Allocator) !Snapshot {
        var out: Snapshot = .{ .arena = .init(gpa) };
        errdefer out.deinit();
        const a = out.arena.allocator();
        out.tree = try a.dupe(u8, s.tree);
        out.began = s.began;
        const skipped = try a.dupe(Skip, s.skipped);
        for (skipped) |*k| {
            k.path = try a.dupe(u8, k.path);
            k.stamp = try a.dupe(u8, k.stamp);
        }
        out.skipped = skipped;
        out.hidden = try cloneList(a, s.hidden);
        out.late = try cloneList(a, s.late);
        out.dirs = try cloneList(a, s.dirs);
        const moved = try a.dupe(Moved, s.moved);
        for (moved) |*m| m.* = .{ .path = try a.dupe(u8, m.path), .from = try a.dupe(u8, m.from) };
        out.moved = moved;
        return out;
    }

    fn cloneList(a: Allocator, list: []const []const u8) ![]const []const u8 {
        const out = try a.dupe([]const u8, list);
        for (out) |*item| item.* = try a.dupe(u8, item.*);
        return out;
    }

    /// A letter and a value for each record. Paths can hold any byte but
    /// NUL, so that's what separates them.
    fn encode(s: *const Snapshot, arena: Allocator) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        try out.print(arena, "t{s}\x00b{d}\x00", .{ s.tree, s.began });
        for (s.skipped) |k| try out.print(arena, "{c}{s}\x00p{s}\x00", .{ @as(u8, if (k.why == .large) 'l' else 'u'), k.stamp, k.path });
        for (s.hidden) |p| try out.print(arena, "h{s}\x00", .{p});
        for (s.late) |p| try out.print(arena, "a{s}\x00", .{p});
        for (s.dirs) |p| try out.print(arena, "d{s}\x00", .{p});
        for (s.moved) |m| try out.print(arena, "m{s}\x00f{s}\x00", .{ m.path, m.from });
        return out.items;
    }

    pub fn parse(gpa: Allocator, text: []const u8) !Snapshot {
        var out: Snapshot = .{ .arena = .init(gpa) };
        errdefer out.deinit();
        const a = out.arena.allocator();
        var skipped: std.ArrayList(Skip) = .empty;
        var hidden: std.ArrayList([]const u8) = .empty;
        var late: std.ArrayList([]const u8) = .empty;
        var dirs: std.ArrayList([]const u8) = .empty;
        var moved: std.ArrayList(Moved) = .empty;
        var it = std.mem.splitScalar(u8, try a.dupe(u8, text), 0);
        while (it.next()) |record| {
            if (record.len == 0) continue;
            const value = record[1..];
            switch (record[0]) {
                't' => out.tree = value,
                'b' => out.began = std.fmt.parseInt(i96, value, 10) catch return error.Malformed,
                'l', 'u' => {
                    const path = it.next() orelse return error.Malformed;
                    if (path.len < 2 or path[0] != 'p') return error.Malformed;
                    try skipped.append(a, .{ .path = path[1..], .why = if (record[0] == 'l') .large else .unreadable, .stamp = value });
                },
                'h' => try hidden.append(a, value),
                'a' => try late.append(a, value),
                'd' => try dirs.append(a, value),
                'm' => {
                    const from = it.next() orelse return error.Malformed;
                    if (from.len < 2 or from[0] != 'f') return error.Malformed;
                    try moved.append(a, .{ .path = value, .from = from[1..] });
                },
                else => return error.Malformed,
            }
        }
        if (out.tree.len == 0) return error.Malformed;
        out.skipped = skipped.items;
        out.hidden = hidden.items;
        out.late = late.items;
        out.dirs = dirs.items;
        out.moved = moved.items;
        return out;
    }

    fn origin(s: *const Snapshot, path: []const u8) ?[]const u8 {
        for (s.moved) |m| if (std.mem.eql(u8, m.path, path)) return m.from;
        return null;
    }

    fn skip(s: *const Snapshot, path: []const u8) ?Skip {
        for (s.skipped) |k| if (std.mem.eql(u8, k.path, path)) return k;
        return null;
    }

    fn hides(s: *const Snapshot, path: []const u8) bool {
        return covers(s.hidden, path);
    }
};

/// Whether the list has `path` itself or a directory above it.
fn covers(list: []const []const u8, path: []const u8) bool {
    for (list) |entry| {
        if (std.mem.endsWith(u8, entry, "/")) {
            if (std.mem.startsWith(u8, path, entry) or std.mem.eql(u8, path, entry[0 .. entry.len - 1])) return true;
        } else if (std.mem.eql(u8, path, entry)) return true;
    }
    return false;
}

const Format = enum { sha1, sha256 };

/// `own` sees only sairen's objects, because a git command that writes also
/// touches the times of files it finds in another store. `reader` may look
/// in the user's objects too and is used for commands that only read.
const As = enum { user, own, reader };

pub const Repo = struct {
    arena: Allocator,
    io: Io,
    /// The session's private directory.
    dir: []const u8,
    root: []const u8 = "",
    objects: []const u8 = "",
    format: Format = .sha1,
    user_env: Env,
    own_env: Env,
    reader_env: Env,
    count: usize = 0,
    deadline: i64,
    /// What went wrong, in words for the user.
    why: []const u8 = "",
    backup: Backup = .{},
    /// Lets a test write to a file at the worst moments: between the last
    /// look at its contents and the change, and right before it's put back.
    meddle: if (builtin.is_test) ?struct { f: *Fixture, script: []const u8 = ":", back: []const u8 = ":" } else void = if (builtin.is_test) null else {},
    /// Appends to a file each time some of it has been read. It stops at a
    /// thousand, so that a test which would never end fails instead.
    grows: if (builtin.is_test) ?struct { file: Io.File, times: usize = 0 } else void = if (builtin.is_test) null else {},
    /// Has a test do without what some file systems can't do.
    lacks: if (builtin.is_test) struct { flags: bool = false, links: bool = false, shared: bool = false } else void = if (builtin.is_test) .{} else {},

    /// Opens what `take` left in `dir`, for reading.
    pub fn open(arena: Allocator, io: Io, env: *const Env, dir: []const u8) !Repo {
        var r = try init(arena, io, env, dir);
        const text = try Io.Dir.cwd().readFileAlloc(io, try r.at("repo"), arena, .limited(max_repo_bytes));
        var it = std.mem.splitScalar(u8, text, 0);
        r.root = it.next() orelse return error.Malformed;
        r.objects = it.next() orelse return error.Malformed;
        r.format = std.meta.stringToEnum(Format, it.next() orelse return error.Malformed) orelse return error.Malformed;
        try r.setEnv();
        return r;
    }

    fn init(arena: Allocator, io: Io, env: *const Env, dir: []const u8) !Repo {
        var user: Env = .init(arena);
        var own: Env = .init(arena);
        var it = env.iterator();
        while (it.next()) |entry| {
            const name = entry.key_ptr.*;
            if (!std.mem.startsWith(u8, name, "GIT_")) {
                try own.put(name, entry.value_ptr.*);
                try user.put(name, entry.value_ptr.*);
            } else for ([_][]const u8{ "GIT_CONFIG", "GIT_CEILING_DIRECTORIES", "GIT_DISCOVERY_ACROSS_FILESYSTEM" }) |kept| {
                // Where to look and which ignore file to use, nothing more.
                if (std.mem.startsWith(u8, name, kept)) try user.put(name, entry.value_ptr.*);
            }
        }
        for ([_]*Env{ &user, &own }) |e| {
            try e.put("LC_ALL", "C");
            try e.put("GIT_OPTIONAL_LOCKS", "0");
            try e.put("GIT_NO_LAZY_FETCH", "1");
            try e.put("GIT_NO_REPLACE_OBJECTS", "1");
            try e.put("GIT_TERMINAL_PROMPT", "0");
        }
        return .{ .arena = arena, .io = io, .dir = dir, .user_env = user, .own_env = own, .reader_env = own, .deadline = nowMs(io) + time_limit_ms };
    }

    fn setEnv(r: *Repo) !void {
        const own = &r.own_env;
        try own.put("GIT_DIR", try r.at("git"));
        try own.put("GIT_WORK_TREE", r.root);
        try own.put("GIT_CONFIG_GLOBAL", "/dev/null");
        try own.put("GIT_CONFIG_SYSTEM", "/dev/null");
        try own.put("GIT_CONFIG_NOSYSTEM", "1");
        try own.put("GIT_ATTR_NOSYSTEM", "1");
        r.reader_env = try own.clone(r.arena);
        // Quoted, since the list splits at colons.
        try r.reader_env.put("GIT_ALTERNATE_OBJECT_DIRECTORIES", try quoted(r.arena, r.objects));
    }

    fn at(r: *const Repo, name: []const u8) ![]const u8 {
        return std.fmt.allocPrint(r.arena, "{s}/{s}", .{ r.dir, name });
    }

    fn write(r: *Repo, name: []const u8, data: []const u8) !void {
        try Io.Dir.cwd().writeFile(r.io, .{ .sub_path = try r.at(name), .data = data, .flags = .{ .permissions = private_file } });
    }

    fn failed(r: *Repo, comptime fmt: []const u8, args: anytype) error{ Git, OutOfMemory } {
        r.why = try std.fmt.allocPrint(r.arena, fmt, args);
        return error.Git;
    }

    // -- Running git ------------------------------------------------------

    const Running = struct {
        r: *Repo,
        child: std.process.Child,
        out: []const u8,
        err: []const u8,

        /// Does nothing once `finish` has run.
        fn abandon(c: *Running) void {
            c.child.kill(c.r.io);
        }

        fn finish(c: *Running) !Done {
            const r = c.r;
            const rc = linux.pidfd_open(platform.fdOfHandle(c.child.id.?), 0);
            if (posix.errno(rc) == .SUCCESS) {
                const fd: posix.fd_t = @intCast(rc);
                defer _ = linux.close(fd);
                var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
                const left: i32 = @intCast(std.math.clamp(r.deadline - nowMs(r.io), 0, time_limit_ms));
                if (try posix.poll(&fds, left) == 0) {
                    c.abandon();
                    return r.failed("this repository takes too long to read", .{});
                }
            }
            const term = try c.child.wait(r.io);
            const cwd = Io.Dir.cwd();
            defer cwd.deleteFile(r.io, c.out) catch {};
            defer cwd.deleteFile(r.io, c.err) catch {};
            return .{
                .ok = term.success(),
                .out = try cwd.readFileAlloc(r.io, c.out, r.arena, .limited(max_git_output)),
                .err = try cwd.readFileAlloc(r.io, c.err, r.arena, .limited(max_git_errors)),
            };
        }
    };

    const Done = struct { ok: bool, out: []const u8, err: []const u8 };

    /// Files rather than pipes, so several can run at once and none waits
    /// for its output to be read.
    fn start(r: *Repo, as: As, cwd: []const u8, args: []const []const u8, input: []const u8) !Running {
        const n = r.count;
        r.count += 1;
        const base = try std.fmt.allocPrint(r.arena, "{s}/io-{d}-{d}", .{ r.dir, linux.getpid(), n });
        const dir = Io.Dir.cwd();
        const out_path = try std.mem.concat(r.arena, u8, &.{ base, ".out" });
        const err_path = try std.mem.concat(r.arena, u8, &.{ base, ".err" });
        const in_path = try std.mem.concat(r.arena, u8, &.{ base, ".in" });
        const out = try dir.createFile(r.io, out_path, .{ .permissions = private_file });
        defer out.close(r.io);
        const err = try dir.createFile(r.io, err_path, .{ .permissions = private_file });
        defer err.close(r.io);
        var in: ?Io.File = null;
        defer if (in) |file| file.close(r.io);
        if (input.len > 0) {
            try dir.writeFile(r.io, .{ .sub_path = in_path, .data = input, .flags = .{ .permissions = private_file } });
            in = try dir.openFile(r.io, in_path, .{});
            // Open already, so the name can go.
            try dir.deleteFile(r.io, in_path);
        }
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.append(r.arena, "git");
        // A monitor is a program of the user's choosing.
        if (as == .user) try argv.appendSlice(r.arena, &.{ "-c", "core.fsmonitor=false" });
        try argv.appendSlice(r.arena, args);
        const child = std.process.spawn(r.io, .{
            .argv = argv.items,
            .cwd = .{ .path = cwd },
            .environ_map = switch (as) {
                .user => &r.user_env,
                .own => &r.own_env,
                .reader => &r.reader_env,
            },
            .stdin = if (in) |file| .{ .file = file } else .ignore,
            .stdout = .{ .file = out },
            .stderr = .{ .file = err },
        }) catch |e| switch (e) {
            error.FileNotFound => return r.failed("git isn't installed", .{}),
            else => |other| return other,
        };
        return .{ .r = r, .child = child, .out = out_path, .err = err_path };
    }

    fn run(r: *Repo, as: As, args: []const []const u8, input: []const u8) !Done {
        var c = try r.start(as, r.root, args, input);
        defer c.abandon();
        return c.finish();
    }

    fn must(r: *Repo, done: Done) ![]const u8 {
        if (done.ok) return done.out;
        const line = std.mem.trim(u8, done.err[0 .. std.mem.findScalar(u8, done.err, '\n') orelse done.err.len], " \r");
        return r.failed("git says: {s}", .{if (line.len > 0) line else "nothing, but it failed"});
    }

    // -- Opening ----------------------------------------------------------

    /// Builds the private git directory. Returns the tracked files whose
    /// copies in the user's repository can't stand for what's on disk.
    fn create(r: *Repo, from: []const u8) ![]const []const u8 {
        const a = r.arena;
        var asked = try r.start(.user, from, &.{ "rev-parse", "--show-toplevel" }, "");
        defer asked.abandon();
        const top = try asked.finish();
        if (!top.ok) {
            if (std.mem.find(u8, top.err, "not a git repository") != null or std.mem.find(u8, top.err, "must be run in a work tree") != null) return error.Outside;
            if (std.mem.find(u8, top.err, "dubious ownership") != null) return r.failed("git doesn't trust this folder, because another user owns it", .{});
            _ = try r.must(top);
        }
        r.root = oneLine(top.out);
        if (r.root.len == 0) return error.Outside;
        var paths: [3][]const u8 = undefined;
        for ([_][]const u8{ "objects", "index", "info/exclude" }, &paths) |name, *path|
            path.* = oneLine(try r.must(try r.run(.user, &.{ "rev-parse", "--path-format=absolute", "--git-path", name }, "")));
        r.objects = paths[0];
        const format = oneLine(try r.must(try r.run(.user, &.{ "rev-parse", "--show-object-format" }, "")));
        r.format = std.meta.stringToEnum(Format, format) orelse return r.failed("this repository's object format isn't supported", .{});

        const cwd = Io.Dir.cwd();
        try cwd.deleteTree(r.io, try r.at("git"));
        cwd.deleteFile(r.io, try r.at("tree")) catch {};
        for ([_][]const u8{ "git/objects/info", "git/refs", "git/info" }) |sub|
            _ = try cwd.createDirPathStatus(r.io, try r.at(sub), private_dir);
        try r.write("git/HEAD", "ref: refs/heads/none\n");
        // This file outranks every .gitattributes in the tree, so git takes
        // each file as the bytes it has: no line endings, filters such as
        // LFS, encodings or keywords, and no diff drivers.
        try r.write("git/info/attributes", "* -text -crlf !eol -ident -filter !working-tree-encoding !diff !merge\n");

        const excludes = try r.run(.user, &.{ "config", "--type=path", "--get", "core.excludesfile" }, "");
        var config: std.ArrayList(u8) = .empty;
        try config.print(a, "[core]\n\trepositoryformatversion = {d}\n\tbare = false\n", .{@intFromBool(r.format == .sha256)});
        try config.appendSlice(a,
            \\filemode = true
            \\symlinks = true
            \\autocrlf = false
            \\safecrlf = false
            \\fsmonitor = false
            \\untrackedcache = false
            \\splitindex = false
            \\protectntfs = false
            \\protecthfs = false
            \\logallrefupdates = false
            \\fsync = none
            \\attributesfile = /dev/null
            \\
        );
        if (excludes.ok) try config.print(a, "\texcludesfile = {s}\n", .{try quoted(a, oneLine(excludes.out))});
        if (r.format == .sha256) try config.appendSlice(a, "[extensions]\n\tobjectformat = sha256\n");
        try config.appendSlice(a, "[gc]\n\tauto = 0\n[maintenance]\n\tauto = false\n");
        try r.write("git/config", config.items);

        var exclude: std.ArrayList(u8) = .empty;
        try exclude.appendSlice(a, cwd.readFileAlloc(r.io, paths[2], a, .limited(max_exclude_bytes)) catch "");
        // Someone's home directory can be a repository, and then sairen's own
        // files are inside it. They change all the time.
        if (try insideRoot(r, std.fs.path.dirname(std.fs.path.dirname(r.dir) orelse "/") orelse "/")) |rel| try exclude.print(a, "\n{s}\n", .{rel});
        try r.write("git/info/exclude", exclude.items);
        try r.setEnv();
        return r.seed(paths[1]);
    }

    /// `path` as an ignore pattern, when it's below the repository's root.
    fn insideRoot(r: *Repo, path: []const u8) !?[]const u8 {
        const fd = posix.openat(posix.AT.FDCWD, path, .{ .PATH = true, .CLOEXEC = true }, 0) catch return null;
        defer _ = linux.close(fd);
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const real = platform.pathOf(fd, &buf) orelse return null;
        if (!std.mem.startsWith(u8, real, r.root) or real.len <= r.root.len or real[r.root.len] != '/' or std.mem.findScalar(u8, real, '\n') != null) return null;
        var out: std.ArrayList(u8) = .empty;
        for (real[r.root.len..]) |c| {
            if (std.mem.findScalar(u8, "\\*?[ ", c) != null) try out.append(r.arena, '\\');
            try out.append(r.arena, c);
        }
        try out.append(r.arena, '/');
        return out.items;
    }

    const Tracked = struct { path: []const u8, oid: []const u8, mode: u32, plain: bool };

    fn parseTracked(a: Allocator, text: []const u8) !?[]const Tracked {
        var out: std.ArrayList(Tracked) = .empty;
        var it = std.mem.splitScalar(u8, text, 0);
        while (it.next()) |line| {
            if (line.len == 0) continue;
            // "H 100644 <oid> 0\tpath"
            const tab = std.mem.findScalar(u8, line, '\t') orelse return null;
            var words = std.mem.splitScalar(u8, line[0..tab], ' ');
            const tag = words.next() orelse return null;
            const mode = std.fmt.parseInt(u32, words.next() orelse return null, 8) catch return null;
            const oid = words.next() orelse return null;
            const stage = words.next() orelse return null;
            try out.append(a, .{ .path = line[tab + 1 ..], .oid = oid, .mode = mode, .plain = std.mem.eql(u8, tag, "H") and std.mem.eql(u8, stage, "0") });
        }
        return out.items;
    }

    /// Starts from a copy of the user's index, so that files git already
    /// has needn't be read or copied. An entry stays only if its object can
    /// be the file's exact bytes: nothing filters it, and the sizes match,
    /// which line-ending and keyword conversions never leave alone.
    /// Everything else, and any doubt, goes back to reading the file.
    fn seed(r: *Repo, index: []const u8) ![]const []const u8 {
        const a = r.arena;
        if (try r.trusted(index)) |redo| return redo;
        Io.Dir.cwd().deleteFile(r.io, try r.at("git/index")) catch {};
        const listed = try r.must(try r.run(.user, &.{ "ls-files", "-z" }, ""));
        var all: std.ArrayList([]const u8) = .empty;
        var it = std.mem.splitScalar(u8, listed, 0);
        while (it.next()) |path| if (path.len > 0) try all.append(a, path);
        return all.items;
    }

    fn trusted(r: *Repo, index: []const u8) !?[]const []const u8 {
        const a = r.arena;
        const sparse = try r.run(.user, &.{ "config", "--type=bool", "--get", "core.sparsecheckout" }, "");
        if (std.mem.startsWith(u8, sparse.out, "true")) return null;
        {
            const file = Io.Dir.cwd().openFile(r.io, index, .{}) catch return null;
            defer file.close(r.io);
            const stat = statOf(platform.fdOfFile(file), "", linux.AT.EMPTY_PATH) catch return null;
            const size = std.math.cast(usize, stat.size) orelse return null;
            const bytes = try a.alloc(u8, size);
            if ((file.readPositionalAll(r.io, bytes, 0) catch return null) != size) return null;
            try r.write("git/index", bytes);
            // Git compares files as young as their index by content. A copy
            // that looked newer would lose that.
            const time: linux.timespec = .{ .sec = @intCast(stat.mtime.sec), .nsec = @intCast(stat.mtime.nsec) };
            const copy = try a.dupeSentinel(u8, try r.at("git/index"), 0);
            if (posix.errno(linux.utimensat(posix.AT.FDCWD, copy, &.{ time, time }, 0)) != .SUCCESS) return null;
        }
        const listed = try r.run(.reader, &.{ "ls-files", "-z", "-s", "-v" }, "");
        if (!listed.ok) return null;
        const tracked = try parseTracked(a, listed.out) orelse return null;

        var names: std.ArrayList(u8) = .empty;
        var oids: std.ArrayList(u8) = .empty;
        for (tracked) |t| {
            try names.print(a, "{s}\x00", .{t.path});
            try oids.print(a, "{s}\n", .{t.oid});
        }
        var attrs = try r.start(.user, r.root, &.{ "check-attr", "-z", "--stdin", "filter", "working-tree-encoding" }, names.items);
        defer attrs.abandon();
        var sizes = try r.start(.reader, r.root, &.{ "cat-file", "--batch-check=%(objectsize)" }, oids.items);
        defer sizes.abandon();
        const attrs_done = try attrs.finish();
        const sizes_done = try sizes.finish();
        if (!attrs_done.ok or !sizes_done.ok) return null;
        var attr = std.mem.splitScalar(u8, attrs_done.out, 0);
        var size = std.mem.splitScalar(u8, sizes_done.out, '\n');

        const root = try posix.openat(posix.AT.FDCWD, r.root, .{ .PATH = true, .DIRECTORY = true, .CLOEXEC = true }, 0);
        defer _ = linux.close(root);
        var redo: std.ArrayList([]const u8) = .empty;
        var gone: std.ArrayList(u8) = .empty;
        for (tracked) |t| {
            var same = t.plain and (t.mode & linux.S.IFMT == linux.S.IFREG or t.mode & linux.S.IFMT == linux.S.IFLNK);
            for (0..2) |_| {
                if (!std.mem.eql(u8, attr.next() orelse return null, t.path)) return null;
                _ = attr.next() orelse return null;
                const value = attr.next() orelse return null;
                if (!std.mem.eql(u8, value, "unspecified") and !std.mem.eql(u8, value, "unset")) same = false;
            }
            const expected = std.fmt.parseInt(u64, size.next() orelse return null, 10) catch null;
            if (same) {
                const stat = statAt(root, t.path) catch null;
                same = stat != null and expected != null and stat.?.size == expected.? and stat.?.mode & linux.S.IFMT == t.mode & linux.S.IFMT;
            }
            if (same) continue;
            try redo.append(a, t.path);
            try gone.print(a, "{s}\x00", .{t.path});
        }
        if (gone.items.len > 0) {
            const removed = try r.run(.own, &.{ "update-index", "--force-remove", "-z", "--stdin" }, gone.items);
            if (!removed.ok) return null;
        }
        return redo.items;
    }

    // -- Taking one -------------------------------------------------------

    /// Brings the private index up to date and names what it holds. With
    /// nothing changed that's one listing by git, and nothing is written.
    /// `ended` is when the turn did, for a snapshot that comes after one.
    pub fn take(arena: Allocator, io: Io, env: *const Env, cwd: []const u8, dir: []const u8, phase: Phase, ended: ?i96, why: *[]const u8) !Snapshot {
        const began = fileClock(io);
        var redo: []const []const u8 = &.{};
        var known = true;
        var r = Repo.open(arena, io, env, dir) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => created: {
                var fresh = try init(arena, io, env, dir);
                errdefer why.* = fresh.why;
                redo = try fresh.create(cwd);
                known = false;
                break :created fresh;
            },
        };
        errdefer why.* = r.why;
        // Only a killed snapshot leaves one, and nobody else uses this index.
        Io.Dir.cwd().deleteFile(io, try r.at("git/index.lock")) catch {};
        // A file can go away between listing and reading it.
        var snap = r.attempt(phase, redo, ended) catch |err| switch (err) {
            error.Moved => r.attempt(phase, redo, ended) catch |again| switch (again) {
                error.Moved => return r.failed("files kept changing while they were read", .{}),
                else => return again,
            },
            else => return err,
        };
        snap.began = began;
        // Last, so one that was cut short starts over.
        if (!known) try r.write("repo", try std.mem.concat(arena, u8, &.{ r.root, "\x00", r.objects, "\x00", @tagName(r.format) }));
        return snap;
    }

    /// What a listing found. Git exits 0 even when it couldn't look
    /// everywhere, and only its warnings say so. A folder it couldn't open
    /// goes to `hidden`, or its files would seem to appear with whatever
    /// opens it. Any other warning is a listing that can't be relied on.
    fn listing(r: *Repo, done: Done, hidden: *std.ArrayList([]const u8)) ![]const u8 {
        const out = try r.must(done);
        var rest = done.err;
        while (rest.len > 0) {
            // Names aren't quoted, so one can hold what ends a message. The
            // first match is then a folder above it, which hides more, and
            // what's left over isn't a warning known here.
            if (Warning.cut(&rest, "warning: could not open directory '", "/': ")) |w| {
                if (try r.hide(hidden, w.path)) continue;
            } else if (Warning.cut(&rest, "warning: unable to access '/", "': ") != null) {
                // The user's own ignore file. Without it more is seen, not less.
                continue;
            } else if (Warning.cut(&rest, "warning: unable to access '", ".gitignore': ")) |w| {
                // Nor does this hide anything by itself, but it's how git
                // reports a folder whose files can't be reached.
                if (w.path.len == 0 or !std.mem.eql(u8, w.why, "Permission denied") or try r.hide(hidden, w.path)) continue;
            } else if (Warning.cut(&rest, "error: cannot lstat '", "': ") != null) {
                // Listed all the same, and found unreadable when it's its turn.
                continue;
            }
            _ = try r.must(.{ .ok = false, .out = "", .err = done.err });
        }
        return out;
    }

    const Warning = struct {
        path: []const u8,
        why: []const u8,

        fn cut(rest: *[]const u8, start_: []const u8, end: []const u8) ?Warning {
            if (!std.mem.startsWith(u8, rest.*, start_)) return null;
            const text = rest.*[start_.len..];
            const at_end = std.mem.find(u8, text, end) orelse return null;
            const why = text[at_end + end.len ..];
            const line = std.mem.findScalar(u8, why, '\n') orelse return null;
            rest.* = why[line + 1 ..];
            // Up to the quote's last slash, for a folder.
            return .{ .path = text[0 .. at_end + @intFromBool(end[0] == '/')], .why = why[0..line] };
        }
    };

    /// False when the folder can't be told from the root.
    fn hide(r: *Repo, hidden: *std.ArrayList([]const u8), path: []const u8) !bool {
        var dir = path;
        // Git prints a control character as a question mark, so such a name
        // isn't certain, and the folder it's in has to do.
        if (std.mem.findScalar(u8, dir, '?')) |n| dir = dir[0 .. (std.mem.findScalarLast(u8, dir[0..n], '/') orelse return false) + 1];
        if (!std.mem.endsWith(u8, dir, "/") or std.mem.eql(u8, dir, "./")) return false;
        try hidden.append(r.arena, dir);
        return true;
    }

    fn attempt(r: *Repo, phase: Phase, redo: []const []const u8, ended: ?i96) !Snapshot {
        const a = r.arena;
        const settled = try r.unsettle();
        var scan = try r.start(.own, r.root, &.{ "ls-files", "-z", "-t", "-o", "-m", "-d", "--exclude-standard" }, "");
        defer scan.abandon();
        var more: [3]Running = undefined;
        const lists: usize = if (phase == .before) 3 else 0;
        var started: usize = 0;
        defer for (more[0..started]) |*c| c.abandon();
        while (started < lists) : (started += 1) more[started] = try r.start(.own, r.root, switch (started) {
            0 => &.{ "ls-files", "-z", "-o", "-i", "--directory", "--exclude-standard" },
            1 => &.{ "ls-files", "-z", "-o", "--directory", "--exclude-standard" },
            // Also those that only have another date or inode.
            else => &.{ "diff-files", "-z", "--name-only" },
        }, "");

        var snap: Snapshot = .{ .arena = .init(a) };
        var found: std.array_hash_map.String(bool) = .empty;
        for (redo) |path| try found.put(a, path, false);
        var hidden: std.ArrayList([]const u8) = .empty;
        var it = std.mem.splitScalar(u8, try r.listing(try scan.finish(), &hidden), 0);
        while (it.next()) |line| {
            if (line.len < 3) continue;
            const path = line[2..];
            // A nested repository, which looks after itself.
            if (std.mem.endsWith(u8, path, "/")) {
                try hidden.append(a, path);
                continue;
            }
            const slot = try found.getOrPut(a, path);
            slot.value_ptr.* = line[0] != '?' or (slot.found_existing and slot.value_ptr.*);
        }

        const root = try posix.openat(posix.AT.FDCWD, r.root, .{ .PATH = true, .DIRECTORY = true, .CLOEXEC = true }, 0);
        defer _ = linux.close(root);
        var skipped: std.ArrayList(Skip) = .empty;
        var add: std.ArrayList(u8) = .empty;
        var drop: std.ArrayList(u8) = .empty;
        var copied: u64 = 0;
        var files: usize = 0;
        var strangers: std.ArrayList(Stranger) = .empty;
        for (found.keys(), found.values()) |path, known| {
            const wanted = wanted: {
                const stat = statAt(root, path) catch |err| switch (err) {
                    // In a folder that can't be entered. Not the same as gone.
                    error.AccessDenied, error.PermissionDenied => {
                        try skipped.append(a, .{ .path = path, .why = .unreadable, .stamp = "" });
                        break :wanted false;
                    },
                    else => return err,
                } orelse break :wanted false;
                switch (stat.mode & linux.S.IFMT) {
                    linux.S.IFLNK => break :wanted true,
                    linux.S.IFREG => {},
                    else => break :wanted false,
                }
                const large = stat.size > @as(u64, if (known) max_known else max_new);
                if (large or !readable(root, path)) {
                    try skipped.append(a, .{ .path = path, .why = if (large) .large else .unreadable, .stamp = try std.fmt.allocPrint(a, "{d}.{d}.{d}.{d}.{d}.{d}", .{
                        stat.ino, stat.size, stat.mtime.sec, stat.mtime.nsec, stat.ctime.sec, stat.ctime.nsec,
                    }) });
                    break :wanted false;
                }
                // Made before the turn, but not seen then under this name.
                // With another name it could be an ignored file's too.
                if (ended != null and !known and stat.mask.BTIME and stat.nlink == 1 and nanoseconds(stat.btime) < settled) try strangers.append(a, .{ .path = path, .stat = stat });
                copied += stat.size;
                files += 1;
                break :wanted true;
            };
            if (wanted) try add.print(a, "{s}\x00", .{path}) else if (known) try drop.print(a, "{s}\x00", .{path});
        }
        if (copied > max_copied or files > max_copied_files) return r.failed("there's too much here that git doesn't have yet ({d} files, {d} MB)", .{ files, copied / (1024 * 1024) });

        var tree: []const u8 = Io.Dir.cwd().readFileAlloc(r.io, try r.at("tree"), a, .limited(max_tree_bytes)) catch "";
        if (drop.items.len + add.items.len > 0) {
            // Gone before the index moves on, in case this is cut short.
            Io.Dir.cwd().deleteFile(r.io, try r.at("tree")) catch {};
            tree = "";
        }
        if (strangers.items.len > 0) snap.moved = try r.origins(strangers.items);
        // Removals first: a file may stand where a directory was.
        if (drop.items.len > 0) _ = try r.must(try r.run(.own, &.{ "update-index", "--force-remove", "-z", "--stdin" }, drop.items));
        if (add.items.len > 0) {
            const added = try r.run(.own, &.{ "update-index", "--add", "--remove", "--replace", "-z", "--stdin" }, add.items);
            if (!added.ok) {
                _ = r.must(added) catch {};
                return error.Moved;
            }
        }
        // Asked only now that the files have been read, so that a write
        // before that can't be missed.
        if (ended) |end| {
            var late: std.ArrayList([]const u8) = .empty;
            it = std.mem.splitScalar(u8, add.items, 0);
            while (it.next()) |path| {
                if (path.len == 0) continue;
                const stat = try statAt(root, path) orelse continue;
                if (nanoseconds(stat.ctime) > end) try late.append(a, path);
            }
            snap.late = late.items;
        }
        if (tree.len == 0) {
            // Some objects are only in the user's store, so they look missing.
            tree = oneLine(try r.must(try r.run(.own, &.{ "write-tree", "--missing-ok" }, "")));
            try r.write("tree", tree);
        }

        if (phase == .before) {
            var ignored: std.ArrayList([]const u8) = .empty;
            it = std.mem.splitScalar(u8, try r.listing(try more[0].finish(), &hidden), 0);
            while (it.next()) |path| if (path.len > 0) try ignored.append(a, path);
            // A directory listed with files of its own was only passed
            // through; one without is ignored as a whole.
            for (ignored.items, 1..) |path, next| {
                if (std.mem.endsWith(u8, path, "/") and next < ignored.items.len and std.mem.startsWith(u8, ignored.items[next], path)) continue;
                try hidden.append(a, path);
            }
            var dirs: std.ArrayList([]const u8) = .empty;
            it = std.mem.splitScalar(u8, try r.listing(try more[1].finish(), &hidden), 0);
            while (it.next()) |path| if (std.mem.endsWith(u8, path, "/")) try dirs.append(a, path);
            var stale = false;
            const dated = try more[2].finish();
            it = std.mem.splitScalar(u8, dated.out, 0);
            while (it.next()) |path| if (path.len > 0 and !found.contains(path)) {
                stale = true;
            };
            if (dated.ok and (!stale or (try r.run(.own, &.{ "update-index", "--refresh" }, "")).ok)) try r.settle();
            snap.dirs = dirs.items;
            snap.hidden = hidden.items;
        }
        snap.tree = tree;
        snap.skipped = skipped.items;
        return snap;
    }

    // -- Following renames ------------------------------------------------

    // The index notes the inode of each file it has a copy of. Right after a
    // snapshot that comes before a turn, that's which file had which name.
    // A mark says so. It goes as soon as another snapshot starts, since one
    // of those may stop halfway.

    fn settle(r: *Repo) !void {
        try r.write("settled", try std.fmt.allocPrint(r.arena, "{d}", .{fileClock(r.io)}));
    }

    /// When the index was last known to be right, or 0.
    fn unsettle(r: *Repo) !i96 {
        const path = try r.at("settled");
        const text = Io.Dir.cwd().readFileAlloc(r.io, path, r.arena, .limited(max_settled_bytes)) catch return 0;
        try Io.Dir.cwd().deleteFile(r.io, path);
        return std.fmt.parseInt(i96, text, 10) catch 0;
    }

    const Stranger = struct { path: []const u8, stat: linux.Statx };

    /// Which of these are files the index has under another name. Without
    /// an answer they're left alone, so a failure here is no more than that.
    fn origins(r: *Repo, strangers: []const Stranger) ![]const Moved {
        var out: std.ArrayList(Moved) = .empty;
        const listed = try r.run(.own, &.{ "ls-files", "-z", "--debug" }, "");
        if (!listed.ok) return out.items;
        var rest = listed.out;
        while (rest.len > 0) {
            const entry = Indexed.next(&rest) orelse return &.{};
            for (strangers) |s| if (entry.is(s.stat)) try out.append(r.arena, .{ .path = s.path, .from = entry.path });
        }
        return out.items;
    }

    const Indexed = struct {
        path: []const u8,
        ctime: i96,
        dev: u32,
        ino: u32,

        /// A path, and then lines such as "  dev: 1\tino: 2".
        fn next(rest: *[]const u8) ?Indexed {
            const end = std.mem.findScalar(u8, rest.*, 0) orelse return null;
            const path = rest.*[0..end];
            rest.* = rest.*[end + 1 ..];
            var lines: [5][]const u8 = undefined;
            for (&lines) |*line| {
                const n = std.mem.findScalar(u8, rest.*, '\n') orelse return null;
                line.* = rest.*[0..n];
                rest.* = rest.*[n + 1 ..];
            }
            const seconds, const nanos = pair(lines[0], "  ctime: ", ":") orelse return null;
            const dev, const ino = pair(lines[2], "  dev: ", "\tino: ") orelse return null;
            return .{ .path = path, .ctime = @as(i96, seconds) * std.time.ns_per_s + nanos, .dev = dev, .ino = ino };
        }

        fn pair(line: []const u8, start_: []const u8, between: []const u8) ?struct { u32, u32 } {
            if (!std.mem.startsWith(u8, line, start_)) return null;
            const text = line[start_.len..];
            const at_ = std.mem.find(u8, text, between) orelse return null;
            return .{
                std.fmt.parseInt(u32, text[0..at_], 10) catch return null,
                std.fmt.parseInt(u32, text[at_ + between.len ..], 10) catch return null,
            };
        }

        /// The index has room for half of an inode's number, and a number is
        /// used again once its file is gone. One made after git looked is
        /// another file.
        fn is(e: Indexed, stat: linux.Statx) bool {
            return e.ino == @as(u32, @truncate(stat.ino)) and e.dev == device(stat.dev_major, stat.dev_minor) and nanoseconds(stat.btime) <= e.ctime;
        }

        /// As the C library packs a device's two numbers, in the half the
        /// index keeps. `&` and `|` bind equally here, so each mask needs its
        /// own parentheses.
        fn device(major: u64, minor: u64) u32 {
            return @truncate(((major & 0xfff) << 8) | (minor & 0xff) | ((minor & ~@as(u64, 0xff)) << 12));
        }
    };

    // -- Comparing --------------------------------------------------------

    pub fn changes(r: *Repo, from: []const u8, to: []const u8) ![]const Item {
        const a = r.arena;
        var out: std.ArrayList(Item) = .empty;
        if (std.mem.eql(u8, from, to)) return out.items;
        const text = try r.must(try r.run(.reader, &.{ "diff-tree", "-r", "-z", "--raw", "--no-renames", "--no-abbrev", from, to }, ""));
        var it = std.mem.splitScalar(u8, text, 0);
        while (it.next()) |line| {
            if (line.len == 0) continue;
            // ":100644 100755 <oid> <oid> M", then the path.
            const path = it.next() orelse return error.Malformed;
            var words = std.mem.splitScalar(u8, line[1..], ' ');
            const old_mode = try std.fmt.parseInt(u32, words.next() orelse return error.Malformed, 8);
            const new_mode = try std.fmt.parseInt(u32, words.next() orelse return error.Malformed, 8);
            const old = words.next() orelse return error.Malformed;
            const new = words.next() orelse return error.Malformed;
            try out.append(a, .{
                .path = path,
                .before = if (old_mode == 0) null else .{ .mode = old_mode, .oid = old },
                .after = if (new_mode == 0) null else .{ .mode = new_mode, .oid = new },
            });
        }
        return out.items;
    }

    /// The same changes as text, in the order `changes` lists them. A type
    /// change takes two sections, as git writes a removal and an addition.
    pub fn patch(r: *Repo, from: []const u8, to: []const u8) ![]const u8 {
        return r.must(try r.run(.reader, &.{
            "diff-tree",    "-r",                     "-p", "-U0", "--no-renames", "--no-color", "--no-ext-diff", "--no-textconv",
            "--full-index", "--inter-hunk-context=0", from, to,
        }, ""));
    }

    // -- Undoing ----------------------------------------------------------

    /// What undoing a turn would do right now. Files that differ from how
    /// the turn left them belong to whoever changed them since.
    pub fn plan(r: *Repo, before: *const Snapshot, after: *const Snapshot) !Plan {
        const a = r.arena;
        var items: std.ArrayList(Item) = .empty;
        var ages: std.ArrayList(Age) = .empty;
        // What files held before the turn: how many did, and how many of
        // those have it still or get it back.
        var held: std.StringHashMapUnmanaged(struct { all: usize = 0, back: usize = 0 }) = .empty;
        var left: std.ArrayList(Left) = .empty;
        const root = try r.openRoot();
        defer _ = linux.close(root);
        for (try skippedChanges(a, before, after)) |s| try left.append(a, .{ .path = s.path, .why = s.reason() });
        const all = try r.changes(before.tree, after.tree);
        for (all) |item| if (item.before) |old| {
            const slot = try held.getOrPutValue(a, old.oid, .{});
            slot.value_ptr.all += 1;
        };
        for (all) |each| {
            var item = each;
            if (before.skip(item.path) != null or after.skip(item.path) != null) continue;
            if (item.before == null and before.hides(item.path)) {
                try left.append(a, .{ .path = item.path, .why = "it may have been there before the turn, ignored or unreadable" });
                continue;
            }
            const now = try r.look(root, item.path);
            // The file the turn added is gone, even if a folder took its place.
            if (now.is(item.before) or (item.before == null and now == .dir)) {
                if (item.before) |old| held.getPtr(old.oid).?.back += 1;
                continue;
            }
            if (covers(after.late, item.path)) {
                try left.append(a, .{ .path = item.path, .why = "changed after the turn ended" });
                continue;
            }
            // The turn put a folder where this file was. Its files go first,
            // and if the folder can't, the file is left alone then.
            const swapped = now == .dir and item.after == null and for (all) |other| {
                if (other.after != null and std.mem.startsWith(u8, other.path, item.path) and other.path[item.path.len] == '/') break true;
            } else false;
            if (!swapped and !now.is(item.after)) {
                try left.append(a, .{ .path = item.path, .why = "changed since" });
                continue;
            }
            const age: Age = if (now == .file) .of(now.file.stat, item, before.began) else .{};
            // Moved, and then written to by the turn. What it held before is
            // known, so it can go when that's back.
            if (item.before == null and !age.untouched and !age.unwritten) if (after.origin(item.path)) |from| {
                for (all) |other| if (other.before != null and std.mem.eql(u8, other.path, from)) {
                    item.from = other.before.?.oid;
                };
            };
            try items.append(a, item);
            try ages.append(a, age);
            if (item.before) |old| held.getPtr(old.oid).?.back += 1;
        }
        // A file older than the turn's first tool is something no snapshot
        // has: moved here by the turn, perhaps, or saved by someone else
        // before that. And the turn's own copy can be all that's left of a
        // file it removed. Neither goes unless the same contents are back
        // under another name, and leaving one can cost another its turn. One
        // the turn moved and then edited goes by what it held before that.
        while (true) {
            var kept: usize = 0;
            for (items.items, ages.items) |item, age| {
                const same = if (item.before != null and item.after != null) std.mem.eql(u8, item.before.?.oid, item.after.?.oid) else false;
                const found = if (item.source()) |oid| held.get(oid) else null;
                const safe = if (found) |h| h.back > @intFromBool(same) else false;
                const why: ?[]const u8 = if (item.after == null)
                    null
                else if (age.untouched and same)
                    "got its mode before the turn's first tool"
                else if (safe)
                    null
                else if (age.untouched or (age.old and !same))
                    "older than the turn's first tool, so it may be the only copy"
                else if (found != null and !same and !age.empty) only_copy.why else null;
                if (why) |text| {
                    try left.append(a, .{ .path = item.path, .why = text });
                    if (item.before) |old| held.getPtr(old.oid).?.back -= 1;
                    continue;
                }
                items.items[kept] = item;
                ages.items[kept] = age;
                kept += 1;
            }
            if (kept == items.items.len) break;
            items.items.len = kept;
            ages.items.len = kept;
        }
        return .{ .items = items.items, .left = left.items };
    }

    const Age = struct {
        /// Nothing the turn ran wrote it, changed its mode or renamed it.
        untouched: bool = false,
        old: bool = false,
        /// Its contents are from before the turn.
        unwritten: bool = false,
        empty: bool = false,

        /// Moving a file to another file system keeps only the time it was
        /// written, and moving it within one also the time it was made,
        /// where that's known. A file the turn edited in place was made
        /// earlier too, so for those only the first can tell.
        fn of(stat: linux.Statx, item: Item, began: i96) Age {
            const unwritten = nanoseconds(stat.mtime) < began;
            const made = item.before == null and stat.mask.BTIME and nanoseconds(stat.btime) < began;
            return .{
                .untouched = nanoseconds(stat.ctime) < began,
                .old = stat.size > 0 and (made or unwritten),
                .unwritten = unwritten,
                .empty = stat.size == 0,
            };
        }
    };

    fn openRoot(r: *Repo) !posix.fd_t {
        return posix.openat(posix.AT.FDCWD, r.root, .{ .PATH = true, .DIRECTORY = true, .CLOEXEC = true }, 0);
    }

    /// What's at `path` now, hashed the way git names contents.
    fn look(r: *Repo, root: posix.fd_t, path: []const u8) !Now {
        const place = parentOf(root, path, false) catch |err| switch (err) {
            // A symlink where a directory was counts as gone too: the path
            // no longer leads into the repository.
            error.FileNotFound, error.NotDir => return .absent,
            else => return .other,
        };
        defer place.close();
        return r.lookIn(place.dir, &place.name);
    }

    fn lookIn(r: *Repo, dir: posix.fd_t, name: [*:0]const u8) !Now {
        const stat = statOf(dir, name, linux.AT.SYMLINK_NOFOLLOW) catch |err| return if (err == error.FileNotFound) .absent else .other;
        switch (stat.mode & linux.S.IFMT) {
            linux.S.IFLNK => {
                var buf: [Io.Dir.max_path_bytes]u8 = undefined;
                const n = linux.readlinkat(dir, name, &buf, buf.len);
                if (posix.errno(n) != .SUCCESS) return .other;
                var hash: Hasher = .init(r.format, n);
                hash.update(buf[0..n]);
                return .{ .file = .{ .entry = .{ .mode = 0o120000, .oid = try hash.final(r.arena) }, .stat = stat } };
            },
            linux.S.IFREG => {},
            linux.S.IFDIR => return .dir,
            else => return .other,
        }
        const fd = posix.openatZ(dir, name, .{ .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true, .NOCTTY = true }, 0) catch return .other;
        defer _ = linux.close(fd);
        const opened = statOf(fd, "", linux.AT.EMPTY_PATH) catch return .other;
        // No turn left a file this large, as none is copied. The user is
        // waiting while this one would be read.
        if (opened.mode & linux.S.IFMT != linux.S.IFREG or opened.size > max_known) return .other;
        var hash: Hasher = .init(r.format, opened.size);
        var buf: [copy_buffer_bytes]u8 = undefined;
        var total: u64 = 0;
        // A byte further than it should go, to see that it ends there.
        while (total <= opened.size) {
            const n = posix.read(fd, buf[0..@intCast(@min(buf.len, opened.size + 1 - total))]) catch return .other;
            if (n == 0) break;
            total += n;
            hash.update(buf[0..n]);
            if (builtin.is_test) if (r.grows) |*g| if (g.times < 1000) {
                g.times += 1;
                try g.file.writeStreamingAll(r.io, &buf);
            };
        }
        // Being written to as we read.
        if (total != opened.size) return .other;
        return .{ .file = .{
            .entry = .{ .mode = if (opened.mode & 0o100 != 0) 0o100755 else 0o100644, .oid = try hash.final(r.arena) },
            .stat = opened,
        } };
    }

    /// Undoes `items`, one file at a time. Each is checked again as it's
    /// taken out, and a problem with one doesn't stop the rest, so the
    /// outcome accounts for every file. Whatever is replaced or removed goes
    /// to the backup first, and so does what couldn't be put back.
    ///
    /// Files come back before anything is removed. One with the contents of
    /// another that's coming back, as after a rename, waits for that and
    /// stays if it fails, since it's then the only copy in the tree.
    ///
    /// Fails only when nothing has been touched yet. Whatever goes wrong
    /// after that, the user has to hear what was undone and where the
    /// backup is.
    pub fn restore(r: *Repo, before: *const Snapshot, items: []const Item) !Outcome {
        const a = r.arena;
        var out: Outcome = .{};
        // Room to say it even without memory.
        for ([_]*std.ArrayList(Left){ &out.left, &out.failed }) |list| try list.ensureTotalCapacity(a, items.len);
        try out.restored.ensureTotalCapacity(a, items.len);
        const noted = try a.alloc(bool, items.len);
        @memset(noted, false);
        var moving = false;
        defer r.backup.close(r);
        r.restoreAll(before, items, &out, noted, &moving) catch |err| {
            if (!moving) return err;
            for (items, noted) |item, done| if (!done) out.failed.appendAssumeCapacity(.{ .path = item.path, .why = cut_short });
        };
        if (r.backup.count > 0 or (r.backup.used and std.mem.findScalar(bool, noted, false) != null)) out.backup = r.backup.path;
        out.rescued = r.backup.rescued;
        return out;
    }

    const cut_short = "undo had to stop; if it's gone, it's in the backup";

    /// Notes each item in `out` as it's done with it, and sets `moving`
    /// before the first change.
    fn restoreAll(r: *Repo, before: *const Snapshot, items: []const Item, out: *Outcome, noted: []bool, moving: *bool) !void {
        const a = r.arena;
        const root = try r.openRoot();
        defer _ = linux.close(root);
        var blobs: Blobs = .{ .r = r };
        defer blobs.deinit();

        const Source = struct {
            left: usize = 0,
            safe: bool = false,
            from: std.ArrayList(usize) = .empty,
            waiting: std.ArrayList(usize) = .empty,

            /// Where an item's contents were before the turn, if elsewhere.
            fn of(sources: *std.StringHashMapUnmanaged(@This()), item: Item) ?*@This() {
                const oid = item.source() orelse return null;
                if (item.before) |old| if (std.mem.eql(u8, old.oid, oid)) return null;
                return sources.getPtr(oid);
            }
        };
        var sources: std.StringHashMapUnmanaged(Source) = .empty;
        // Deleted files, and the folders above them.
        var coming: std.StringHashMapUnmanaged(void) = .empty;
        var above: std.StringHashMapUnmanaged(void) = .empty;
        for (items, 0..) |item, i| {
            const old = item.before orelse continue;
            const slot = try sources.getOrPutValue(a, old.oid, .{});
            slot.value_ptr.left += 1;
            try slot.value_ptr.from.append(a, i);
            if (item.after != null) continue;
            try coming.put(a, item.path, {});
            try addAbove(a, &above, item.path);
        }

        // A file the turn added where a folder must return, or in a folder
        // where a file must, can't wait. It moves to the backup now, and
        // comes back from there if nothing took its place.
        const Cleared = struct { index: usize, item: Item, kept: ?Kept, place: []const u8 };
        var cleared: std.ArrayList(Cleared) = .empty;
        const state = try a.alloc(enum { waiting, queued, done }, items.len);
        @memset(state, .waiting);
        var folders: std.array_hash_map.String(void) = .empty;
        moving.* = true;
        for (items, state, 0..) |item, *s, i| {
            if (item.before != null) continue;
            const place = place: {
                if (above.contains(item.path)) break :place item.path;
                var dir = std.fs.path.dirname(item.path);
                while (dir) |d| : (dir = std.fs.path.dirname(d)) if (coming.contains(d)) break :place d;
                continue;
            };
            s.* = .done;
            switch (r.remove(root, item) catch |err| Removal{ .no = try r.problem(err) }) {
                .no => |result| out.note(noted, i, item, result),
                .gone => try cleared.append(a, .{ .index = i, .item = item, .kept = null, .place = place }),
                .kept => |kept| {
                    try cleared.append(a, .{ .index = i, .item = item, .kept = kept, .place = place });
                    if (place.len < item.path.len) try addFolders(a, &folders, item.path);
                },
            }
        }
        if (folders.count() > 0) r.sweep(root, before, folders.keys());
        folders.clearRetainingCapacity();

        var queue: std.ArrayList(struct { usize, bool }) = .empty;
        for (items, state, 0..) |item, *s, i| {
            if (s.* != .waiting) continue;
            if (Source.of(&sources, item)) |source| {
                try source.waiting.append(a, i);
            } else {
                s.* = .queued;
                try queue.append(a, .{ i, true });
            }
        }
        // What came back, and the folders above it.
        var returned: std.StringHashMapUnmanaged(void) = .empty;
        const seen = try a.alloc(usize, items.len);
        @memset(seen, items.len);
        var next: usize = 0;
        var rest: usize = 0;
        while (true) {
            if (next == queue.items.len) {
                while (rest < items.len and state[rest] != .waiting) rest += 1;
                if (rest == items.len) break;
                // Files that swapped names wait for each other. One goes
                // first, and what it replaces is safe in the backup.
                var i = rest;
                walk: while (seen[i] != rest) {
                    seen[i] = rest;
                    for (Source.of(&sources, items[i]).?.from.items) |from| if (state[from] == .waiting) {
                        i = from;
                        continue :walk;
                    };
                    break;
                }
                state[i] = .queued;
                try queue.append(a, .{ i, true });
            }
            const i, const go = queue.items[next];
            next += 1;
            state[i] = .done;
            const item = items[i];
            var result: ?Result = null;
            if (!go) {
                result = only_copy;
            } else if (item.before != null) {
                result = r.put(root, &blobs, item) catch |err| try r.problem(err);
            } else switch (r.remove(root, item) catch |err| Removal{ .no = try r.problem(err) }) {
                .no => |no| result = no,
                .gone => {},
                .kept => {
                    r.backup.count += 1;
                    try addFolders(a, &folders, item.path);
                },
            }
            if (item.before) |old| {
                const source = sources.getPtr(old.oid).?;
                source.left -= 1;
                if (result) |*no| {
                    no.why = try r.rescue(&blobs, item, no.why);
                } else {
                    source.safe = true;
                    try returned.put(a, item.path, {});
                    try addAbove(a, &returned, item.path);
                }
                if (source.safe or source.left == 0) for (source.waiting.items) |w| if (state[w] == .waiting) {
                    state[w] = .queued;
                    try queue.append(a, .{ w, source.safe });
                };
                if (source.safe or source.left == 0) source.waiting.clearRetainingCapacity();
            }
            out.note(noted, i, item, result);
        }

        for (cleared.items) |c| {
            if (returned.contains(c.place) or c.kept == null) {
                if (c.kept != null) r.backup.count += 1;
                try addFolders(a, &folders, c.item.path);
                out.note(noted, c.index, c.item, null);
            } else if (r.bringBack(root, c.item, c.kept.?)) {
                out.note(noted, c.index, c.item, .{ .why = "what was there before couldn't come back", .failed = false });
            } else |err| {
                r.backup.count += 1;
                const why = (try r.problem(err)).why;
                out.note(noted, c.index, c.item, .{ .why = try std.fmt.allocPrint(a, "now only in the backup: {s}", .{why}), .failed = true });
            }
        }
        if (folders.count() > 0) r.sweep(root, before, folders.keys());
    }

    fn addAbove(a: Allocator, set: *std.StringHashMapUnmanaged(void), path: []const u8) !void {
        var dir = std.fs.path.dirname(path);
        while (dir) |d| : (dir = std.fs.path.dirname(d)) if ((try set.getOrPut(a, d)).found_existing) return;
    }

    fn addFolders(a: Allocator, set: *std.array_hash_map.String(void), path: []const u8) !void {
        var dir = std.fs.path.dirname(path);
        while (dir) |d| : (dir = std.fs.path.dirname(d)) if ((try set.getOrPut(a, d)).found_existing) return;
    }

    fn problem(r: *Repo, err: anyerror) !Result {
        const why: []const u8 = switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Changed => return changed_since,
            // Said in full already.
            error.Told => r.why,
            error.Missing => "its earlier contents are gone from git",
            error.NoSpaceLeft => "the disk is full",
            error.AccessDenied, error.PermissionDenied => "no permission",
            error.ReadOnlyFileSystem => "the disk is read-only",
            error.NotDir, error.FileNotFound => "its folder changed",
            else => try std.fmt.allocPrint(r.arena, "{t}", .{err}),
        };
        return .{ .why = why, .failed = true };
    }

    const changed_since: Result = .{ .why = "changed since", .failed = false };
    const only_copy: Result = .{ .why = "the only copy of a file that can't go back", .failed = false };

    const Removal = union(enum) { gone, kept: Kept, no: Result };

    fn remove(r: *Repo, root: posix.fd_t, item: Item) !Removal {
        const place = parentOf(root, item.path, false) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return .gone,
            else => return err,
        };
        defer place.close();
        const now = try r.lookIn(place.dir, &place.name);
        if (now == .absent) return .gone;
        if (!now.is(item.after)) return .{ .no = changed_since };
        try r.openBackup();
        if (builtin.is_test) if (r.meddle) |m| try m.f.sh(m.script);
        const temp = r.tempName();
        check(r.rename(place.dir, &temp, place.dir, &place.name, .out)) catch |err| return if (err == error.FileNotFound) .gone else err;
        return .{ .kept = r.keepTaken(place, &temp, item) catch |err| {
            try r.giveBack(place, &temp, item.path);
            return err;
        } };
    }

    /// Moves what was taken out to the backup, if it's what the turn left.
    fn keepTaken(r: *Repo, place: Place, temp: [*:0]const u8, item: Item) !Kept {
        if (!(try r.lookIn(place.dir, temp)).is(item.after)) return error.Changed;
        return r.keep(place.dir, temp, item.path) catch |err| switch (err) {
            error.OutOfMemory, error.Changed => err,
            else => r.told("it couldn't be backed up: {s}", .{(try r.problem(err)).why}),
        };
    }

    fn told(r: *Repo, comptime fmt: []const u8, args: anytype) error{ Told, OutOfMemory } {
        r.why = try std.fmt.allocPrint(r.arena, fmt, args);
        return error.Told;
    }

    /// Returns a file that was taken out to its name, or to the backup if
    /// somebody has saved another one there by now.
    fn giveBack(r: *Repo, place: Place, temp: [*:0]const u8, path: []const u8) !void {
        if (builtin.is_test) if (r.meddle) |m| try m.f.sh(m.back);
        r.install(place.dir, temp, &place.name) catch return r.strand(place, temp, path);
    }

    /// The last resort for a file that was taken out. Only if this fails is
    /// it left in the repository under the other name, which is then said.
    fn strand(r: *Repo, place: Place, temp: [*:0]const u8, path: []const u8) !void {
        if (r.keep(place.dir, temp, path)) |_| {
            r.backup.count += 1;
        } else |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return r.told("it couldn't be put back or backed up, and is now {s} in the same folder", .{temp});
        }
    }

    /// A name to use for a moment, telling where it's from in case sairen is
    /// killed right then.
    fn tempName(r: *Repo) [40:0]u8 {
        var raw: [8]u8 = undefined;
        r.io.random(&raw);
        var name: [40:0]u8 = @splat(0);
        _ = std.fmt.bufPrint(&name, ".sairen-undo-{s}", .{&std.fmt.bytesToHex(raw, .lower)}) catch unreachable;
        return name;
    }

    const Rename = enum { out, new, swap };

    /// Always between `temp` and `name`: `out` moves the file from its name
    /// to the other, `new` the reverse unless something is there.
    fn rename(r: *Repo, temp_dir: posix.fd_t, temp: [*:0]const u8, dir: posix.fd_t, name: [*:0]const u8, how: Rename) usize {
        if (builtin.is_test) if (r.lacks.flags and how != .out) return @bitCast(-@as(isize, @backingInt(linux.E.INVAL)));
        return switch (how) {
            .out => linux.renameat2(dir, name, temp_dir, temp, .{}),
            .new => linux.renameat2(temp_dir, temp, dir, name, .{ .NOREPLACE = true }),
            .swap => linux.renameat2(temp_dir, temp, dir, name, .{ .EXCHANGE = true }),
        };
    }

    fn unsupported(rc: usize) bool {
        return switch (posix.errno(rc)) {
            .INVAL, .NOSYS, .OPNOTSUPP => true,
            else => false,
        };
    }

    /// Gives a finished file its name. Never replaces anything.
    fn install(r: *Repo, dir: posix.fd_t, temp: [*:0]const u8, name: [*:0]const u8) !void {
        const rc = r.rename(dir, temp, dir, name, .new);
        if (!unsupported(rc)) return check(rc);
        // Not every file system can refuse to replace, but a second name
        // for a file is refused everywhere if it's taken.
        const linked = if (builtin.is_test and r.lacks.links) @as(usize, @bitCast(-@as(isize, @backingInt(linux.E.PERM)))) else linux.linkat(dir, temp, dir, name, 0);
        switch (posix.errno(linked)) {
            .SUCCESS => return check(linux.unlinkat(dir, temp, 0)),
            .EXIST => return error.Changed,
            else => {},
        }
        // Where there are no second names either, this is as close as it gets.
        if (statOf(dir, name, linux.AT.SYMLINK_NOFOLLOW)) |_| return error.Changed else |err| if (err != error.FileNotFound) return err;
        try check(linux.renameat2(dir, temp, dir, name, .{}));
    }

    /// Exchanges two files, so that `name` always has one of them.
    fn swap(r: *Repo, place: Place, temp: [*:0]const u8, path: []const u8) !void {
        const rc = r.rename(place.dir, temp, place.dir, &place.name, .swap);
        if (!unsupported(rc)) return check(rc);
        // Where that can't be done there's a moment without it.
        const aside = r.tempName();
        try check(r.rename(place.dir, &aside, place.dir, &place.name, .out));
        r.install(place.dir, temp, &place.name) catch |err| {
            try r.giveBack(place, &aside, path);
            return err;
        };
        check(linux.renameat2(place.dir, &aside, place.dir, temp, .{})) catch |err| {
            try r.strand(place, &aside, path);
            return err;
        };
    }

    /// Whether this is still the file `was` describes. A rename changes
    /// `ctime`, so that isn't compared.
    fn unchanged(stat: linux.Statx, was: linux.Statx) bool {
        return stat.ino == was.ino and stat.size == was.size and nanoseconds(stat.mtime) == nanoseconds(was.mtime);
    }

    fn isStill(dir: posix.fd_t, name: [*:0]const u8, was: linux.Statx) bool {
        return unchanged(statOf(dir, name, linux.AT.SYMLINK_NOFOLLOW) catch return false, was);
    }

    // -- The backup -------------------------------------------------------

    /// Where files go before `/undo` replaces or removes them. Outside the
    /// repository, and not deleted with the session as the snapshots are.
    const Backup = struct {
        path: []const u8 = "",
        dir: posix.fd_t = -1,
        list: ?Io.File = null,
        used: bool = false,
        /// Files in it that aren't in the repository now.
        count: usize = 0,
        rescued: bool = false,

        fn close(b: *Backup, r: *Repo) void {
            if (b.dir < 0) return;
            _ = linux.close(b.dir);
            if (b.list) |file| file.close(r.io);
            if (!b.used) Io.Dir.cwd().deleteTree(r.io, b.path) catch {};
            b.* = .{};
        }
    };

    /// Something in the backup, by its path there.
    const Kept = struct { path: []const u8, mode: u16 };

    /// Before a file is touched, so that without a backup none is.
    fn openBackup(r: *Repo) !void {
        if (r.backup.dir >= 0) return;
        r.makeBackup() catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => r.told("it couldn't be backed up: {s}", .{(try r.problem(err)).why}),
        };
    }

    fn makeBackup(r: *Repo) !void {
        const parent = try backupsDir(r.arena, std.fs.path.dirname(r.dir) orelse "/");
        (try Io.Dir.cwd().createDirPathOpen(r.io, parent, .{ .permissions = private_dir })).close(r.io);
        var raw: [4]u8 = undefined;
        r.io.random(&raw);
        const seconds: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@max(0, @divFloor(fileClock(r.io), std.time.ns_per_s))) };
        const day = seconds.getEpochDay().calculateYearDay();
        const month = day.calculateMonthDay();
        const time = seconds.getDaySeconds();
        const path = try std.fmt.allocPrint(r.arena, "{s}/{d:0>4}{d:0>2}{d:0>2}T{d:0>2}{d:0>2}{d:0>2}Z-{s}", .{
            parent,                           day.year, month.month.numeric(), month.day_index + 1, time.getHoursIntoDay(), time.getMinutesIntoHour(), time.getSecondsIntoMinute(),
            &std.fmt.bytesToHex(raw, .lower),
        });
        try Io.Dir.cwd().createDir(r.io, path, private_dir);
        r.backup.dir = try posix.openat(posix.AT.FDCWD, path, .{ .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true }, 0);
        r.backup.path = path;
    }

    /// The same path as in the repository. A folder and a file can both
    /// have had one, and then the later gets a number.
    fn spot(r: *Repo, path: []const u8) !struct { Place, []const u8 } {
        var place: Place = .{ .dir = try posix.openat(r.backup.dir, ".", .{ .DIRECTORY = true, .CLOEXEC = true }, 0), .name = undefined };
        errdefer place.close();
        var name: std.ArrayList(u8) = .empty;
        var it = std.mem.splitScalar(u8, path, '/');
        while (it.next()) |part| {
            if (name.items.len > 0) try name.append(r.arena, '/');
            const start_at = name.items.len;
            for (0..1000) |n| {
                name.items.len = start_at;
                if (n == 0) try name.appendSlice(r.arena, part) else try name.print(r.arena, "{s}~{d}", .{ part[0..@min(part.len, linux.NAME_MAX - 4)], n });
                const own = name.items[start_at..];
                @memcpy(place.name[0..own.len], own);
                place.name[own.len] = 0;
                if (it.peek() == null) {
                    _ = statOf(place.dir, &place.name, linux.AT.SYMLINK_NOFOLLOW) catch |err| if (err == error.FileNotFound) return .{ place, name.items } else return err;
                    continue;
                }
                const made = linux.mkdirat(place.dir, &place.name, 0o700);
                if (posix.errno(made) != .EXIST) {
                    try check(made);
                    try check(linux.fsync(place.dir));
                }
                const dir = posix.openatZ(place.dir, &place.name, .{ .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true }, 0) catch |err| switch (err) {
                    error.NotDir, error.SymLinkLoop => continue,
                    else => return err,
                };
                place.close();
                place.dir = dir;
                break;
            } else return error.PathAlreadyExists;
        }
        unreachable;
    }

    /// Everything in the backup is private, so the modes are in a list.
    fn record(r: *Repo, mode: u32, path: []const u8) !void {
        if (r.backup.list == null) {
            r.backup.list = try Io.Dir.cwd().createFile(r.io, try std.mem.concat(r.arena, u8, &.{ r.backup.path, "/.sairen-undo.txt" }), .{ .exclusive = true, .permissions = private_file });
            try r.backup.list.?.writeStreamingAll(r.io, try std.fmt.allocPrint(r.arena, "What /undo replaced, removed or couldn't put back in {s}, with the modes they had:\n", .{try shown(r.arena, r.root)}));
        }
        try r.backup.list.?.writeStreamingAll(r.io, try std.fmt.allocPrint(r.arena, "{o} {s}\n", .{ mode, try shown(r.arena, path) }));
    }

    /// Moves a file that was taken out to the backup. After an error it's
    /// still where it was.
    fn keep(r: *Repo, dir: posix.fd_t, temp: [*:0]const u8, path: []const u8) !Kept {
        try r.openBackup();
        const stat = try statOf(dir, temp, linux.AT.SYMLINK_NOFOLLOW);
        const place, const name = try r.spot(path);
        defer place.close();
        try r.record(stat.mode, name);
        const kept: Kept = .{ .path = name, .mode = stat.mode & 0o7777 };
        // The same file rather than a copy, so a program that still has it
        // open loses nothing either. Not with another name in the tree,
        // which would then share its new mode.
        const kind = stat.mode & linux.S.IFMT;
        const shared = kind != linux.S.IFREG or (stat.nlink == 1 and stat.uid == linux.geteuid());
        if (shared and !(builtin.is_test and r.lacks.shared) and posix.errno(linux.renameat2(dir, temp, place.dir, &place.name, .{})) == .SUCCESS) {
            r.backup.used = true;
            if (kind == linux.S.IFREG) _ = linux.fchmodat(place.dir, &place.name, 0o600);
            return kept;
        }
        try r.copyFile(dir, temp, place.dir, &place.name, 0o600);
        errdefer _ = linux.unlinkat(place.dir, &place.name, 0);
        try check(linux.fsync(place.dir));
        const now = try statOf(dir, temp, linux.AT.SYMLINK_NOFOLLOW);
        if (!unchanged(now, stat) or nanoseconds(now.ctime) != nanoseconds(stat.ctime)) return error.Changed;
        try check(linux.unlinkat(dir, temp, 0));
        r.backup.used = true;
        return kept;
    }

    /// On disk when it returns, with the time it was written, which is how
    /// a file older than a turn is known.
    fn copyFile(r: *Repo, from_dir: posix.fd_t, from: [*:0]const u8, dir: posix.fd_t, name: [*:0]const u8, mode: u16) !void {
        const stat = try statOf(from_dir, from, linux.AT.SYMLINK_NOFOLLOW);
        const times = [_]linux.timespec{
            .{ .sec = @intCast(stat.atime.sec), .nsec = @intCast(stat.atime.nsec) },
            .{ .sec = @intCast(stat.mtime.sec), .nsec = @intCast(stat.mtime.nsec) },
        };
        if (stat.mode & linux.S.IFMT == linux.S.IFLNK) {
            var target: [Io.Dir.max_path_bytes:0]u8 = undefined;
            const n = linux.readlinkat(from_dir, from, &target, target.len);
            try check(n);
            target[n] = 0;
            try check(linux.symlinkat(&target, dir, name));
            _ = linux.utimensat(dir, name, &times, linux.AT.SYMLINK_NOFOLLOW);
            return;
        }
        if (stat.mode & linux.S.IFMT != linux.S.IFREG) return error.NotAFile;
        const in = try posix.openatZ(from_dir, from, .{ .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true, .NOCTTY = true }, 0);
        defer _ = linux.close(in);
        const file = try newFile(dir, name, 0o600);
        defer file.close(r.io);
        errdefer _ = linux.unlinkat(dir, name, 0);
        var buf: [copy_buffer_bytes]u8 = undefined;
        while (true) {
            const n = try posix.read(in, &buf);
            if (n == 0) break;
            try file.writeStreamingAll(r.io, buf[0..n]);
        }
        try check(linux.fchmod(platform.fdOfHandle(file.handle), mode));
        try check(linux.futimens(platform.fdOfHandle(file.handle), &times));
        try check(linux.fsync(platform.fdOfHandle(file.handle)));
    }

    fn newFile(dir: posix.fd_t, name: [*:0]const u8, mode: posix.mode_t) !Io.File {
        return .{
            .handle = platform.fileHandle(try posix.openatZ(dir, name, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true }, mode)),
            .flags = .{ .nonblocking = false },
        };
    }

    /// Undoes a `remove`. The backup keeps its copy, which does no harm.
    fn bringBack(r: *Repo, root: posix.fd_t, item: Item, kept: Kept) !void {
        const from = try parentOf(r.backup.dir, kept.path, false);
        defer from.close();
        const place = try parentOf(root, item.path, true);
        defer place.close();
        const temp = r.tempName();
        try r.copyFile(from.dir, &from.name, place.dir, &temp, kept.mode);
        errdefer _ = linux.unlinkat(place.dir, &temp, 0);
        try r.install(place.dir, &temp, &place.name);
    }

    /// For a file that didn't come back. Its contents may be only in the
    /// snapshots, which the session takes along. Adds to `why` where they are.
    fn rescue(r: *Repo, blobs: *Blobs, item: Item, why: []const u8) ![]const u8 {
        const name = r.rescueBlob(blobs, item) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            // Said already, or there's nothing to say it about.
            error.Missing => why,
            else => std.fmt.allocPrint(r.arena, "{s}; its earlier contents couldn't be backed up either", .{why}),
        };
        r.backup.count += 1;
        r.backup.rescued = true;
        if (std.mem.eql(u8, name, item.path)) return std.fmt.allocPrint(r.arena, "{s}; its earlier contents are in the backup", .{why});
        return std.fmt.allocPrint(r.arena, "{s}; its earlier contents are in the backup as {s}", .{ why, try shown(r.arena, name) });
    }

    fn rescueBlob(r: *Repo, blobs: *Blobs, item: Item) ![]const u8 {
        const want = item.before.?;
        try r.openBackup();
        const place, const name = try r.spot(item.path);
        defer place.close();
        errdefer _ = linux.unlinkat(place.dir, &place.name, 0);
        try r.record(want.mode, name);
        if (want.mode == 0o120000) {
            try check(linux.symlinkat(try r.arena.dupeSentinel(u8, try blobs.small(want.oid), 0), place.dir, &place.name));
        } else {
            const file = try newFile(place.dir, &place.name, 0o600);
            defer file.close(r.io);
            try blobs.copy(want.oid, file);
            try check(linux.fsync(platform.fdOfHandle(file.handle)));
        }
        try check(linux.fsync(place.dir));
        r.backup.used = true;
        return name;
    }

    // -- Putting files back -----------------------------------------------

    /// Removes folders that weren't there before the turn, deepest first.
    /// One with anything left in it stays, since rmdir refuses. An empty
    /// folder does no harm, so a problem here is no reason to stop.
    fn sweep(r: *Repo, root: posix.fd_t, before: *const Snapshot, folders: [][]const u8) void {
        // The files may have taken all the time there was.
        r.deadline = nowMs(r.io) + sweep_limit_ms;
        r.trySweep(root, before, folders) catch {};
    }

    fn trySweep(r: *Repo, root: posix.fd_t, before: *const Snapshot, folders: [][]const u8) !void {
        const a = r.arena;
        var old: std.StringHashMapUnmanaged(void) = .empty;
        const listed = try r.run(.reader, &.{ "ls-tree", "-r", "-d", "-z", "--name-only", before.tree }, "");
        // Without the list nothing can be shown to be new.
        if (!listed.ok) return;
        var it = std.mem.splitScalar(u8, listed.out, 0);
        while (it.next()) |dir| try old.put(a, dir, {});
        std.mem.sort([]const u8, folders, {}, longer);
        for (folders) |dir| {
            if (old.contains(dir) or covers(before.dirs, dir) or before.hides(dir) or holds(before.dirs, dir) or holds(before.hidden, dir)) continue;
            removeFolder(root, dir);
        }
    }

    fn removeFolder(root: posix.fd_t, dir: []const u8) void {
        const place = parentOf(root, dir, false) catch return;
        defer place.close();
        _ = linux.unlinkat(place.dir, &place.name, linux.AT.REMOVEDIR);
    }

    fn longer(_: void, a: []const u8, b: []const u8) bool {
        return a.len > b.len;
    }

    /// Whether anything in the list is below `dir`.
    fn holds(list: []const []const u8, dir: []const u8) bool {
        for (list) |entry| if (entry.len > dir.len and entry[dir.len] == '/' and std.mem.startsWith(u8, entry, dir)) return true;
        return false;
    }

    fn put(r: *Repo, root: posix.fd_t, blobs: *Blobs, item: Item) !?Result {
        const want = item.before.?;
        // Before folders are made, bytes written or a file moved.
        const first = try r.look(root, item.path);
        if (first.is(want)) return null;
        if (!first.is(item.after)) return changed_since;
        if (item.after != null) try r.openBackup();
        // Folders made for a file that then can't come back go again.
        const made: usize = made: {
            var from: usize = 0;
            while (std.mem.findScalarPos(u8, item.path, from, '/')) |n| : (from = n + 1)
                if (try statAt(root, item.path[0..n]) == null) break :made n;
            break :made item.path.len;
        };
        var done = false;
        defer if (!done) {
            var dir = std.fs.path.dirname(item.path) orelse "";
            while (dir.len >= made) : (dir = std.fs.path.dirname(dir) orelse break) removeFolder(root, dir);
        };
        const place = try parentOf(root, item.path, true);
        defer place.close();

        const temp = r.tempName();
        if (want.mode == 0o120000) {
            const target = try blobs.small(want.oid);
            try check(linux.symlinkat(try r.arena.dupeSentinel(u8, target, 0), place.dir, &temp));
        } else {
            // A file that's still there keeps its permissions, apart from
            // the executable bit; a new one gets what the umask allows.
            const kept: ?u16 = switch (first) {
                .file => |f| if (f.entry.mode == 0o120000) null else f.stat.mode & 0o777,
                else => null,
            };
            const exec = want.mode == 0o100755;
            const file = try newFile(place.dir, &temp, if (kept != null) 0o600 else if (exec) 0o777 else 0o666);
            defer file.close(r.io);
            errdefer _ = linux.unlinkat(place.dir, &temp, 0);
            try blobs.copy(want.oid, file);
            if (kept) |perm| try check(linux.fchmod(platform.fdOfHandle(file.handle), if (exec) perm | (perm & 0o444) >> 2 | 0o100 else perm & ~@as(u16, 0o111)));
        }
        const ours = statOf(place.dir, &temp, linux.AT.SYMLINK_NOFOLLOW) catch |err| {
            _ = linux.unlinkat(place.dir, &temp, 0);
            return err;
        };
        if (builtin.is_test) if (r.meddle) |m| try m.f.sh(m.script);
        (if (item.after == null) r.install(place.dir, &temp, &place.name) else r.swap(place, &temp, item.path)) catch |err| {
            // Nothing else can have this name.
            _ = linux.unlinkat(place.dir, &temp, 0);
            return if (err == error.FileNotFound and item.after != null) changed_since else err;
        };
        if (item.after != null) {
            _ = r.keepTaken(place, &temp, item) catch |err| {
                try r.swapBack(place, &temp, ours, item.path);
                return err;
            };
            r.backup.count += 1;
        }
        done = true;
        return null;
    }

    /// Undoes a `swap`, unless somebody has saved a newer file over it.
    /// What's deleted here is only ever the file undo itself wrote.
    fn swapBack(r: *Repo, place: Place, temp: [*:0]const u8, ours: linux.Statx, path: []const u8) !void {
        if (builtin.is_test) if (r.meddle) |m| try m.f.sh(m.back);
        if (isStill(place.dir, &place.name, ours)) if (r.swap(place, temp, path)) {
            if (isStill(place.dir, temp, ours)) return check(linux.unlinkat(place.dir, temp, 0));
            // Saved between those two calls, and so the newer of the two.
            r.swap(place, temp, path) catch {};
            if (isStill(place.dir, temp, ours)) return check(linux.unlinkat(place.dir, temp, 0));
        } else |_| {};
        return r.strand(place, temp, path);
    }
};

pub const Entry = struct { mode: u32, oid: []const u8 };

/// Null on either side means there was no such file.
pub const Item = struct {
    path: []const u8,
    before: ?Entry,
    after: ?Entry,
    /// The contents an added file had before the turn, under another name,
    /// if `plan` could tell.
    from: ?[]const u8 = null,

    /// What has to be back before this can go.
    fn source(i: Item) ?[]const u8 {
        return i.from orelse if (i.after) |new| new.oid else null;
    }

    pub fn verb(i: Item) []const u8 {
        return if (i.before == null) "added" else if (i.after == null) "deleted" else "changed";
    }
};

pub const Left = struct { path: []const u8, why: []const u8 };
pub const Plan = struct { items: []const Item = &.{}, left: []const Left = &.{} };

const Result = struct { why: []const u8, failed: bool };

pub const Outcome = struct {
    restored: std.ArrayList(Item) = .empty,
    left: std.ArrayList(Left) = .empty,
    failed: std.ArrayList(Left) = .empty,
    /// The folder with what was replaced, removed or couldn't be put back.
    backup: ?[]const u8 = null,
    /// It has contents from before the turn too.
    rescued: bool = false,

    fn note(o: *Outcome, noted: []bool, i: usize, item: Item, result: ?Result) void {
        noted[i] = true;
        const r = result orelse return o.restored.appendAssumeCapacity(item);
        (if (r.failed) &o.failed else &o.left).appendAssumeCapacity(.{ .path = item.path, .why = r.why });
    }
};

const Now = union(enum) {
    absent,
    dir,
    /// A device, or something that can't be read.
    other,
    file: struct {
        entry: Entry,
        /// From before the contents were read.
        stat: linux.Statx,
    },

    fn is(n: Now, wanted: ?Entry) bool {
        return switch (n) {
            .absent => wanted == null,
            .dir, .other => false,
            .file => |f| wanted != null and f.entry.mode == wanted.?.mode and std.mem.eql(u8, f.entry.oid, wanted.?.oid),
        };
    }
};

/// Files too large or unreadable that differ between two snapshots. They
/// can't be shown or undone, only named.
pub fn skippedChanges(a: Allocator, before: *const Snapshot, after: *const Snapshot) ![]const Skip {
    var out: std.ArrayList(Skip) = .empty;
    for (after.skipped) |s| {
        if (before.skip(s.path)) |old| if (std.mem.eql(u8, old.stamp, s.stamp)) continue;
        try out.append(a, s);
    }
    for (before.skipped) |s| if (after.skip(s.path) == null) try out.append(a, s);
    return out.items;
}

/// One `cat-file` for all of an undo, asked for a blob at a time.
const Blobs = struct {
    r: *Repo,
    child: ?std.process.Child = null,

    fn deinit(b: *Blobs) void {
        if (b.child) |*child| child.kill(b.r.io);
    }

    fn ask(b: *Blobs, oid: []const u8) !u64 {
        if (b.child == null) b.child = try std.process.spawn(b.r.io, .{
            .argv = &.{ "git", "cat-file", "--batch" },
            .cwd = .{ .path = b.r.root },
            .environ_map = &b.r.reader_env,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
        });
        try b.child.?.stdin.?.writeStreamingAll(b.r.io, try std.mem.concat(b.r.arena, u8, &.{ oid, "\n" }));
        var line: [128]u8 = undefined;
        var n: usize = 0;
        while (true) : (n += 1) {
            if (n == line.len) return error.Malformed;
            try b.fill(line[n..][0..1]);
            if (line[n] == '\n') break;
        }
        // "<oid> blob <size>" or "<oid> missing"
        const at = std.mem.find(u8, line[0..n], " blob ") orelse return error.Missing;
        return std.fmt.parseInt(u64, line[at + " blob ".len .. n], 10);
    }

    fn fill(b: *Blobs, buf: []u8) !void {
        var at: usize = 0;
        while (at < buf.len) {
            const n = try posix.read(platform.fdOfHandle(b.child.?.stdout.?.handle), buf[at..]);
            if (n == 0) return error.Missing;
            at += n;
        }
    }

    /// Written and hashed together, so what lands is what was asked for.
    /// The reply is always read to its end, or the next would be garbled.
    fn copy(b: *Blobs, oid: []const u8, file: Io.File) !void {
        var left = try b.ask(oid);
        var hash: Hasher = .init(b.r.format, left);
        var buf: [copy_buffer_bytes]u8 = undefined;
        var result: anyerror!void = {};
        while (left > 0) {
            const part = buf[0..@intCast(@min(left, buf.len))];
            try b.fill(part);
            hash.update(part);
            if (result) |_| result = file.writeStreamingAll(b.r.io, part) else |_| {}
            left -= part.len;
        }
        try b.fill(buf[0..1]);
        try result;
        if (!std.mem.eql(u8, try hash.final(b.r.arena), oid)) return error.Missing;
    }

    fn small(b: *Blobs, oid: []const u8) ![]const u8 {
        const size = try b.ask(oid);
        if (size > Io.Dir.max_path_bytes) return error.Malformed;
        const buf = try b.r.arena.alloc(u8, @intCast(size + 1));
        try b.fill(buf);
        return buf[0..@intCast(size)];
    }
};

const Hasher = union(Format) {
    sha1: std.crypto.hash.Sha1,
    sha256: std.crypto.hash.sha2.Sha256,

    fn init(format: Format, size: u64) Hasher {
        var h: Hasher = switch (format) {
            .sha1 => .{ .sha1 = .init(.{}) },
            .sha256 => .{ .sha256 = .init(.{}) },
        };
        var buf: [32]u8 = undefined;
        h.update(std.fmt.bufPrint(&buf, "blob {d}\x00", .{size}) catch unreachable);
        return h;
    }

    fn update(h: *Hasher, bytes: []const u8) void {
        switch (h.*) {
            inline else => |*x| x.update(bytes),
        }
    }

    fn final(h: *Hasher, a: Allocator) ![]const u8 {
        switch (h.*) {
            inline else => |*x| {
                const hex = std.fmt.bytesToHex(x.finalResult(), .lower);
                return a.dupe(u8, &hex);
            },
        }
    }
};

// -- Paths ----------------------------------------------------------------

/// The directory a path's last part is in, and that part.
const Place = struct {
    dir: posix.fd_t,
    name: [linux.NAME_MAX:0]u8,

    fn close(p: Place) void {
        _ = linux.close(p.dir);
    }
};

/// Walks down from the root one directory at a time, refusing symlinks, so
/// a path can't lead out of the repository however the tree has changed.
fn parentOf(root: posix.fd_t, path: []const u8, make: bool) !Place {
    var place: Place = .{ .dir = root, .name = undefined };
    var opened = false;
    errdefer if (opened) place.close();
    var it = std.mem.splitScalar(u8, path, '/');
    var part = it.next().?;
    while (true) {
        if (part.len == 0 or part.len > linux.NAME_MAX or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..") or std.mem.eql(u8, part, ".git")) return error.BadPath;
        @memcpy(place.name[0..part.len], part);
        place.name[part.len] = 0;
        part = it.next() orelse break;
        if (make) switch (posix.errno(linux.mkdirat(place.dir, &place.name, 0o777))) {
            .SUCCESS, .EXIST => {},
            else => |e| return errorOf(e),
        };
        const next = try posix.openatZ(place.dir, &place.name, .{ .PATH = true, .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true }, 0);
        if (opened) place.close();
        place.dir = next;
        opened = true;
    }
    // Closing it is then always right.
    if (!opened) place.dir = try posix.openat(root, ".", .{ .PATH = true, .DIRECTORY = true, .CLOEXEC = true }, 0);
    return place;
}

const mask: linux.STATX = mask: {
    var m: linux.STATX = .BASIC_STATS;
    m.BTIME = true;
    break :mask m;
};

fn statOf(dir: posix.fd_t, name: [*:0]const u8, flags: u32) !linux.Statx {
    var stat: linux.Statx = undefined;
    try check(linux.statx(dir, name, flags, mask, &stat));
    return stat;
}

/// Null when nothing is there, or when a symlink is in the way.
fn statAt(root: posix.fd_t, path: []const u8) !?linux.Statx {
    const place = parentOf(root, path, false) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.BadPath => return null,
        else => return err,
    };
    defer place.close();
    return statOf(place.dir, &place.name, linux.AT.SYMLINK_NOFOLLOW) catch |err| switch (err) {
        error.FileNotFound => null,
        else => err,
    };
}

fn readable(root: posix.fd_t, path: []const u8) bool {
    const place = parentOf(root, path, false) catch return false;
    defer place.close();
    const fd = posix.openatZ(place.dir, &place.name, .{ .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true, .NOCTTY = true }, 0) catch return false;
    _ = linux.close(fd);
    return true;
}

fn check(rc: usize) !void {
    const e = posix.errno(rc);
    // Only something somebody else put there, as names here are new.
    if (e == .EXIST) return error.Changed;
    if (e != .SUCCESS) return errorOf(e);
}

fn errorOf(e: linux.E) error{ FileNotFound, NotDir, AccessDenied, NoSpaceLeft, ReadOnlyFileSystem, IsBusy, Unexpected } {
    return switch (e) {
        .NOENT => error.FileNotFound,
        .NOTDIR, .LOOP => error.NotDir,
        .ACCES, .PERM => error.AccessDenied,
        .NOSPC, .DQUOT => error.NoSpaceLeft,
        .ROFS => error.ReadOnlyFileSystem,
        .BUSY, .TXTBSY => error.IsBusy,
        else => error.Unexpected,
    };
}

/// Git ends a path with one newline; any before it belong to the path.
fn oneLine(text: []const u8) []const u8 {
    return if (std.mem.endsWith(u8, text, "\n")) text[0 .. text.len - 1] else text;
}

/// Git's quoting, which its configuration and path lists share.
fn quoted(a: Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(a, '"');
    for (text) |c| switch (c) {
        '"', '\\' => try out.appendSlice(a, &.{ '\\', c }),
        '\n' => try out.appendSlice(a, "\\n"),
        '\t' => try out.appendSlice(a, "\\t"),
        else => try out.append(a, c),
    };
    try out.append(a, '"');
    return out.items;
}

fn nanoseconds(time: linux.statx_timestamp) i96 {
    return @as(i96, time.sec) * std.time.ns_per_s + time.nsec;
}

/// The clock that stamps files.
pub fn fileClock(io: Io) i96 {
    return Io.Clock.real.now(io).nanoseconds;
}

/// That clock, once it has moved on. It goes in steps of a few milliseconds,
/// so without the wait a file written before this could have the same time as
/// one written after. Now the first is always earlier and the second never.
pub fn nextTick(io: Io) i96 {
    const now = fileClock(io);
    var time: linux.timespec = undefined;
    for (0..100) |_| {
        if (posix.errno(linux.clock_gettime(.REALTIME_COARSE, &time)) != .SUCCESS) return now;
        const tick = @as(i96, time.sec) * std.time.ns_per_s + time.nsec;
        if (tick > now) return tick;
        var none: [0]posix.pollfd = .{};
        _ = posix.poll(&none, 1) catch return now;
    }
    return now;
}

/// Beside the folder with the sessions' snapshots.
pub fn backupsDir(arena: Allocator, sessions: []const u8) ![]const u8 {
    return std.fs.path.join(arena, &.{ std.fs.path.dirname(sessions) orelse "/", "undo-backup" });
}

fn nowMs(io: Io) i64 {
    return Io.Clock.awake.now(io).toMilliseconds();
}

/// A path as one line of text, whatever bytes are in it.
pub fn shown(a: Allocator, path: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < path.len) {
        const len = std.unicode.utf8ByteSequenceLength(path[i]) catch 0;
        const whole = len > 0 and i + len <= path.len and std.unicode.utf8ValidateSlice(path[i..][0..len]);
        const cp: u21 = if (whole) std.unicode.utf8Decode(path[i..][0..len]) catch unreachable else 0;
        if (whole and cp >= 0x20 and !(cp >= 0x7f and cp <= 0x9f)) {
            try out.appendSlice(a, path[i..][0..len]);
            i += len;
            continue;
        }
        switch (path[i]) {
            '\n' => try out.appendSlice(a, "\\n"),
            '\t' => try out.appendSlice(a, "\\t"),
            else => |c| try out.print(a, "\\x{x:0>2}", .{c}),
        }
        i += 1;
    }
    return out.items;
}

// -- The child ------------------------------------------------------------

/// Snapshots run as `cin --sairen-snapshot PHASE DIR [ENDED]`, because sairen has
/// one thread and the first one can take a while. The answer goes to a
/// file; stdout says why there isn't one.
pub fn worker(arena: Allocator, io: Io, env: *const Env, out: *Io.Writer, args: []const []const u8) !u8 {
    if (args.len != 2 and args.len != 3) return 2;
    const phase = std.meta.stringToEnum(Phase, args[0]) orelse return 2;
    const dir = args[1];
    const ended: ?i96 = if (args.len == 3) std.fmt.parseInt(i96, args[2], 10) catch return 2 else null;
    var why: []const u8 = "";
    const snap = Repo.take(arena, io, env, ".", dir, phase, ended, &why) catch |err| {
        if (err == error.Outside) try out.writeAll(outside) else if (why.len > 0) try out.writeAll(why) else try out.print("{t}", .{err});
        try out.flush();
        return 1;
    };
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try replyPath(arena, dir), .data = try snap.encode(arena), .flags = .{ .permissions = private_file } });
    return 0;
}

pub const outside = "outside";

pub fn replyPath(arena: Allocator, dir: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{s}/reply", .{dir});
}

// -- Tests ----------------------------------------------------------------

const testing = std.testing;

/// A repository, a state directory beside it, and git away from whatever
/// the person running the tests has configured.
const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    tmp: testing.TmpDir,
    env: Env = undefined,
    root: []const u8 = "",
    dir: []const u8 = "",
    home: []const u8 = "",
    /// Where the session was started.
    from: []const u8 = "",
    lacks: @FieldType(Repo, "lacks") = .{},

    fn init(f: *Fixture) !void {
        if (comptime platform.is_windows) return error.SkipZigTest;
        f.* = .{ .arena = .init(testing.allocator), .tmp = testing.tmpDir(.{}) };
        const a = f.arena.allocator();
        const cwd = try std.process.currentPathAlloc(testing.io, a);
        f.home = try std.fmt.allocPrint(a, "{s}/.zig-cache/tmp/{s}", .{ cwd, f.tmp.sub_path });
        f.root = try std.mem.concat(a, u8, &.{ f.home, "/repo" });
        f.from = f.root;
        f.dir = try std.mem.concat(a, u8, &.{ f.home, "/state/sairen/undo/1" });
        try f.tmp.dir.createDirPath(testing.io, "repo");
        try f.tmp.dir.createDirPath(testing.io, "state/sairen/undo/1");
        f.env = .init(a);
        const path = if (comptime platform.is_windows) "C:\\Windows" else testing.environ.getPosix("PATH") orelse "/usr/bin:/bin";
        try f.env.put("PATH", path);
        try f.env.put("HOME", f.home);
        try f.env.put("GIT_CONFIG_NOSYSTEM", "1");
        try f.sh("git init -q -b main . && git config user.name t && git config user.email t@localhost");
    }

    fn deinit(f: *Fixture) void {
        f.tmp.cleanup();
        f.arena.deinit();
    }

    fn sh(f: *Fixture, script: []const u8) !void {
        _ = try f.ask(script);
    }

    fn ask(f: *Fixture, script: []const u8) ![]const u8 {
        const r = try std.process.run(f.arena.allocator(), testing.io, .{
            .argv = &.{ "bash", "-euc", script },
            .cwd = .{ .path = f.root },
            .environ_map = &f.env,
        });
        if (!r.term.success()) {
            std.debug.print("{s}\n{s}\n", .{ script, r.stderr });
            return error.ScriptFailed;
        }
        return r.stdout;
    }

    fn take(f: *Fixture, phase: Phase) !Snapshot {
        return f.takeSince(phase, null);
    }

    fn takeSince(f: *Fixture, phase: Phase, ended: ?i96) !Snapshot {
        var why: []const u8 = "";
        return Repo.take(f.arena.allocator(), testing.io, &f.env, f.from, f.dir, phase, ended, &why) catch |err| {
            std.debug.print("snapshot: {t}: {s}\n", .{ err, why });
            return err;
        };
    }

    fn repo(f: *Fixture) !Repo {
        return .open(f.arena.allocator(), testing.io, &f.env, f.dir);
    }

    fn undo(f: *Fixture, before: *const Snapshot, after: *const Snapshot) !struct { Plan, Outcome } {
        var r = try f.repo();
        r.lacks = f.lacks;
        const p = try r.plan(before, after);
        return .{ p, try r.restore(before, p.items) };
    }

    /// Every path with its kind, permissions, link target and contents.
    const listing = "find . -path ./.git -prune -o -printf '%P %y %m %l\\0' | LC_ALL=C sort -z | sha256sum; find . -path ./.git -prune -o -type f -print0 | LC_ALL=C sort -z | xargs -0r sha256sum";
    /// Times included, so even a rewrite with the same bytes would show.
    const git_listing = "find .git -printf '%p %y %m %T@ %s\\n' | LC_ALL=C sort; find .git -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum";
};

fn expectPaths(expected: []const []const u8, list: anytype) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var got: std.ArrayList([]const u8) = .empty;
    for (list) |item| try got.append(arena.allocator(), item.path);
    std.mem.sort([]const u8, got.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    if (expected.len != got.items.len) for (got.items) |path| std.debug.print("got {s}\n", .{path});
    try testing.expectEqual(expected.len, got.items.len);
    for (expected, got.items) |e, g| try testing.expectEqualStrings(e, g);
}

test "undo restores edits, additions, deletions, renames, modes, links and odd names" {
    try everything(.{});
    // The same where files can't be exchanged, have a second name, or be
    // moved to the backup.
    try everything(.{ .flags = true, .shared = true });
    try everything(.{ .flags = true, .links = true });
}

fn everything(lacks: @FieldType(Repo, "lacks")) !void {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.lacks = lacks;
    try f.sh(
        \\mkdir -p src lib/deep empty
        \\printf 'one\n' > src/a; printf 'run\n' > tool; chmod 755 tool; printf 'plain\n' > plain
        \\printf 'gone\n' > lib/deep/gone; printf 'moved\n' > lib/moved; ln -s src/a link; ln -s nowhere dangling
        \\printf 'was a file\n' > swap; mkdir dir; printf x > dir/x
        \\git add -A; git commit -qm one
        \\printf 'staged\n' > src/a; git add src/a; printf 'and more\n' >> src/a
        \\printf 'untracked\n' > new; printf 'private\n' > secret; chmod 600 secret
        \\printf s > 'a b'; printf n > $'new\nline'; printf d > -dash; printf q > $'\xff\xfe"\\'; printf 't' > $'tab\t*?['
    );
    // From a subfolder, for the whole repository.
    f.from = try std.mem.concat(f.arena.allocator(), u8, &.{ f.root, "/src" });
    const git_before = try f.ask(Fixture.git_listing);
    const tree_before = try f.ask(Fixture.listing);
    var before = try f.take(.before);
    try f.sh(
        \\sed -i s/one/two/ src/a; printf 'x\n' >> src/a; chmod 644 tool; chmod 755 plain; rm lib/deep/gone new; rmdir lib/deep
        \\mkdir -p other/place; mv lib/moved other/place/moved; ln -sfn src/b link; rm dangling
        \\rm swap; mkdir swap; printf y > swap/y; rm -r dir; printf 'now a file' > dir
        \\printf 'changed\n' > secret; printf 2 >> 'a b'; rm $'new\nline'; printf 2 >> -dash; mv $'\xff\xfe"\\' $'\xff'
        \\rm $'tab\t*?['; printf e > empty/e; printf '#!/bin/sh\n' > script; chmod 755 script
    );
    var after = try f.take(.after);
    const plan, const outcome = try f.undo(&before, &after);
    try expectPaths(&.{}, plan.left);
    try testing.expectEqual(plan.items.len, outcome.restored.items.len);
    try testing.expectEqual(@as(usize, 0), outcome.failed.items.len + outcome.left.items.len);
    // Even the folders: `other` was the turn's own, and `empty` wasn't.
    try testing.expectEqualStrings(tree_before, try f.ask(Fixture.listing));
    try testing.expectEqualStrings(git_before, try f.ask(Fixture.git_listing));
    // Nothing is left to do, and nothing pretends otherwise.
    const again, _ = try f.undo(&before, &after);
    try testing.expectEqual(@as(usize, 0), again.items.len + again.left.len);
    // Everything the turn wrote is still somewhere, privately.
    try testing.expectEqualStrings(
        \\staged
        \\and more
        \\x
        \\y|now a file|moved
        \\|#!/bin/sh
        \\|e|changed
        \\|src/b|s2|q
    , try f.ask(
        \\cd ../state/sairen/undo-backup/*Z-????????
        \\cat src/a swap/y; printf '|'; cat dir; printf '|'; cat other/place/moved; printf '|'; cat script; printf '|'
        \\cat empty/e; printf '|'; cat secret; printf '|'; readlink -n link; printf '|'; cat 'a b'; printf '|'; cat $'\xff'
        \\test -z "$(find . -type d ! -perm 700 -o -type f ! -perm 600)"; grep -q '^100755 script$' .sairen-undo.txt
    ));
    // The index stayed warm, so the same tree has the same name.
    const now = try f.take(.after);
    try testing.expectEqualStrings(before.tree, now.tree);
}

test "a file changed after the turn is left alone, right up to the write" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.sh("printf 1 > a; printf 1 > b; printf 1 > c; printf 1 > d; git add -A; git commit -qm one");
    var before = try f.take(.before);
    try f.sh("printf 2 > a; printf 2 > b; rm c; printf 2 > d; printf 2 > new; printf 2 > other");
    var after = try f.take(.after);
    try f.sh("printf 3 > a; printf 3 > c; printf 3 > new");
    var r = try f.repo();
    const plan = try r.plan(&before, &after);
    try expectPaths(&.{ "b", "d", "other" }, plan.items);
    try expectPaths(&.{ "a", "c", "new" }, plan.left);
    // While the question is up, someone saves two more.
    try f.sh("printf 4 > b; printf 4 > other");
    const outcome = try r.restore(&before, plan.items);
    try expectPaths(&.{"d"}, outcome.restored.items);
    try expectPaths(&.{ "b", "other" }, outcome.left.items);
    try testing.expectEqualStrings("343134", try f.ask("cat a b c d new other"));
}

test "line endings, filters and attributes never touch a byte or run" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.sh(
        \\printf 'crlf\r\nlf\n\r\r\n' > text; printf '\0\1\r\n' > blob; printf '$Id: kept$\n' > id; printf 'sixteen\n' > utf.u16
        \\printf 'smudged' > big.lfs; printf 'aaaa' > same.rot
        \\printf '* text=auto eol=crlf\n*.lfs filter=x diff=x\n*.rot filter=x\nid ident\n*.u16 working-tree-encoding=UTF-16LE\n' > .gitattributes
        \\git config core.autocrlf true; git config core.safecrlf false
        \\git config filter.x.clean 'touch ran; tr a b'; git config filter.x.smudge 'touch ran; tr b a'; git config filter.x.required true
        \\git config diff.x.textconv 'touch ran; cat'; git config diff.external 'touch ran'; git config core.fsmonitor 'touch ran; false'
        \\mkdir -p .git/hooks; printf '#!/bin/sh\ntouch %s/ran\n' "$PWD" > .git/hooks/post-index-change; chmod 755 .git/hooks/post-index-change
        \\printf 'sixteen\n' | iconv -t UTF-16LE > utf.u16
        \\git add -A 2>/dev/null; git -c core.hooksPath=/dev/null commit -qm one 2>/dev/null; rm -f ran
        \\git -c core.fsmonitor=false -c core.hooksPath=/dev/null status >/dev/null; rm -f ran
    );
    const git_before = try f.ask(Fixture.git_listing);
    const tree_before = try f.ask(Fixture.listing);
    var before = try f.take(.before);
    try f.sh("for x in text blob id utf.u16 big.lfs; do printf 'new\\r\\n' > $x; done; rm same.rot");
    var after = try f.take(.after);
    var r = try f.repo();
    // The diff shows the bytes too, and runs nothing for them.
    const patch = try r.patch(before.tree, after.tree);
    try testing.expect(std.mem.find(u8, patch, "-aaaa") != null and std.mem.find(u8, patch, "+new\r\n") != null);
    _, const outcome = try f.undo(&before, &after);
    try testing.expectEqual(@as(usize, 6), outcome.restored.items.len);
    try testing.expectEqualStrings(tree_before, try f.ask(Fixture.listing));
    try testing.expectEqualStrings(git_before, try f.ask(Fixture.git_listing));
}

test "ignored files, nested repositories and large files are never at risk" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.sh(
        \\printf '*.log\nbuild\n' > .gitignore; mkdir -p build/x logs sub; printf keep > build/x/f; printf keep > logs/a.log
        \\git init -q sub; printf keep > sub/f; truncate -s 11M big; truncate -s 11M grew; printf small > grows
        \\git add .gitignore; git commit -qm one
    );
    var before = try f.take(.before);
    // Ignored files come into view, and the nested repository stops being one.
    try f.sh("rm .gitignore; rm -rf sub/.git; printf new > logs/new; printf 1 >> grew; truncate -s 101M grows");
    var after = try f.take(.after);
    const plan, const outcome = try f.undo(&before, &after);
    try expectPaths(&.{ ".gitignore", "logs/new" }, outcome.restored.items);
    try expectPaths(&.{ "build/x/f", "grew", "grows", "logs/a.log", "sub/f" }, plan.left);
    try testing.expectEqualStrings("keepkeepkeep", try f.ask("cat build/x/f logs/a.log sub/f; test ! -e logs/new"));
}

test "files in a folder the snapshot couldn't open aren't taken for new ones" {
    if (linux.geteuid() == 0) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.sh(
        \\mkdir -p a/shut $'a/b\n\'x/shut' $'odd/\x01/shut' lost entered tracked
        \\for d in a/shut $'a/b\n\'x/shut' $'odd/\x01/shut' lost entered tracked; do printf keep > "$d/f"; done
        \\git add tracked; git commit -qm one; ln -s nowhere odd/.gitignore; printf x > lost/.gitignore
    );
    // Seen once, so the private index knows these two.
    _ = try f.take(.before);
    try f.sh("chmod 0 a/shut $'a/b\\n\\'x/shut' $'odd/\\x01/shut' lost tracked; chmod 644 entered");
    var before = try f.take(.before);
    try f.sh("chmod 755 a/shut $'a/b\\n\\'x/shut' $'odd/\\x01/shut' lost entered tracked; printf new > a/new; printf new > lost/new");
    var after = try f.take(.after);
    // Whatever else would save them.
    before.began = 0;
    const plan, const outcome = try f.undo(&before, &after);
    try expectPaths(&.{"a/new"}, outcome.restored.items);
    try testing.expectEqualStrings("keepkeepkeepkeepkeepkeepnew", try f.ask("cat a/shut/f a/b*/shut/f odd/*/shut/f lost/f entered/f tracked/f lost/new"));
    try testing.expect(plan.left.len >= 5);
    // The reverse is a file out of reach, not a deleted one.
    before = try f.take(.before);
    try f.sh("chmod 0 tracked");
    after = try f.take(.after);
    const shut, _ = try f.undo(&before, &after);
    try f.sh("chmod 755 tracked");
    try expectPaths(&.{}, shut.items);
    try expectPaths(&.{"tracked/f"}, shut.left);
}

test "a listing with a warning cinnamon doesn't know fails the snapshot" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env: Env = .init(a);
    var r = try Repo.init(a, testing.io, &env, "/nonexistent");
    const Case = struct { []const u8, ?[]const []const u8 };
    for ([_]Case{
        .{ "", &.{} },
        .{ "warning: could not open directory 'a/b/': Permission denied\nwarning: could not open directory 'c/': Too many open files\n", &.{ "a/b/", "c/" } },
        .{ "warning: could not open directory 'a/b?c/d/': Permission denied\n", &.{"a/"} },
        .{ "warning: could not open directory 'b?c/d/': Permission denied\n", null },
        .{ "warning: could not open directory './': Permission denied\n", null },
        .{ "warning: could not open directory 'a/': x\ny/': Permission denied\n", null },
        .{ "warning: unable to access 'd/.gitignore': Permission denied\nwarning: unable to access 'e/.gitignore': Too many levels of symbolic links\n", &.{"d/"} },
        .{ "warning: unable to access '.gitignore': Permission denied\nwarning: unable to access '/home/u/.ignore': Permission denied\n", &.{} },
        .{ "error: cannot lstat 'tr/a': Permission denied\n", &.{} },
        .{ "warning: the moon is full\n", null },
        .{ "warning: could not open directory 'cut of", null },
    }) |case| {
        const err, const expected = case;
        var hidden: std.ArrayList([]const u8) = .empty;
        const got = r.listing(.{ .ok = true, .out = "? x", .err = err }, &hidden);
        const paths = expected orelse {
            try testing.expectError(error.Git, got);
            continue;
        };
        try testing.expectEqualStrings("? x", try got);
        try testing.expectEqual(paths.len, hidden.items.len);
        for (paths, hidden.items) |want, have| try testing.expectEqualStrings(want, have);
    }
}

test "a write of the same size during the last check wins" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.sh("printf 1 > a; printf 1 > gone; git add -A; git commit -qm one");
    var before = try f.take(.before);
    try f.sh("printf 2 > a; printf 2 > new; rm gone");
    var after = try f.take(.after);
    var r = try f.repo();
    const plan = try r.plan(&before, &after);
    try testing.expectEqual(@as(usize, 3), plan.items.len);
    // Late enough for the clock files go by to have moved on.
    r.meddle = .{ .f = &f, .script = "sleep .02; printf 3 > a; printf 3 > new; printf 3 > gone" };
    const outcome = try r.restore(&before, plan.items);
    try testing.expectEqualStrings("333", try f.ask("cat a new gone; test -z \"$(find . -name '.sairen*')\""));
    try expectPaths(&.{ "a", "gone", "new" }, outcome.left.items);
}

test "what was saved after the turn ended isn't the turn's" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.sh("printf 1 > a; printf 1 > b; git add -A; git commit -qm one");
    var before = try f.take(.before);
    try f.sh("printf 2 > a; printf 2 > c");
    const ended = fileClock(testing.io);
    try f.sh("sleep .02; printf 3 > b; printf 3 > d; printf 3 > c");
    var after = try f.takeSince(.after, ended);
    const plan, const outcome = try f.undo(&before, &after);
    try expectPaths(&.{"a"}, outcome.restored.items);
    try expectPaths(&.{ "b", "c", "d" }, plan.left);
    try testing.expectEqualStrings("1333", try f.ask("cat a b c d"));
}

test "a file the turn only moved into view isn't removed" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.sh("printf 'build\n.env\n' > .gitignore; mkdir build; printf out > build/o; printf key > .env; printf 1 > a; git add -A; git commit -qm one; printf mine > ../notes");
    var before = try f.take(.before);
    try f.sh("mv .env env.bak; mv build out; mv ../notes notes; mv a b; printf new > new");
    var after = try f.take(.after);
    var r = try f.repo();
    // Only where the file system knows when a file was made.
    const root = try r.openRoot();
    defer _ = linux.close(root);
    const now = try r.look(root, "new");
    if (!now.file.stat.mask.BTIME) return error.SkipZigTest;
    const plan, const outcome = try f.undo(&before, &after);
    try expectPaths(&.{ "a", "b", "new" }, outcome.restored.items);
    try expectPaths(&.{ "env.bak", "notes", "out/o" }, plan.left);
    try testing.expectEqualStrings("keymineout1", try f.ask("cat env.bak notes out/o a"));
}

test "a renamed file's only copy stays when its old name can't come back" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.sh("mkdir src; printf one > src/a; printf two > src/b; printf 1 > z; git add -A; git commit -qm one");
    var before = try f.take(.before);
    try f.sh("mv src lib; printf 2 > z; printf new > new");
    var after = try f.take(.after);
    try f.sh("ln -s lib src");
    _, const outcome = try f.undo(&before, &after);
    // Whatever else the turn did is still undone.
    try testing.expectEqualStrings("onetwo1", try f.ask("cat lib/a lib/b z; test ! -e new; test -L src"));
    try expectPaths(&.{ "src/a", "src/b" }, outcome.failed.items);
    try expectPaths(&.{ "lib/a", "lib/b" }, outcome.left.items);
}

test "a rename out of a folder that turned read-only loses nothing" {
    if (linux.geteuid() == 0) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.sh("mkdir d; printf one > d/a; printf two > d/b; printf old > c; git add -A; git commit -qm one");
    var before = try f.take(.before);
    // Moved to a new name, and over another file.
    try f.sh("mv d/a b; mv d/b c; chmod 555 d");
    var after = try f.take(.after);
    _, const outcome = try f.undo(&before, &after);
    try testing.expectEqualStrings("onetwo", try f.ask("chmod 755 d; cat b c"));
    try expectPaths(&.{ "d/a", "d/b" }, outcome.failed.items);
    try expectPaths(&.{ "b", "c" }, outcome.left.items);
}

test "a copy stays when somebody took the place of what it was copied from" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.sh("printf one > a; printf two > c; git add -A; git commit -qm one");
    var before = try f.take(.before);
    try f.sh("cat a > b; cat c > d; rm a c");
    var after = try f.take(.after);
    try f.sh("printf mine > c");
    var r = try f.repo();
    const plan = try r.plan(&before, &after);
    try expectPaths(&.{ "a", "b" }, plan.items);
    try expectPaths(&.{ "c", "d" }, plan.left);
    // The other one while the question is up.
    try f.sh("printf mine > a");
    const outcome = try r.restore(&before, plan.items);
    try testing.expectEqualStrings("mineoneminetwo", try f.ask("cat a b c d"));
    try expectPaths(&.{ "a", "b" }, outcome.left.items);
}

test "files and folders that changed places go back, even with the same contents" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.sh("mkdir d e; printf 1 > d/x; printf 2 > d/y; printf 3 > file; printf 4 > e/a; printf 5 > e/b; printf 6 > e/c; git add -A; git commit -qm one");
    const tree_before = try f.ask(Fixture.listing);
    var before = try f.take(.before);
    try f.sh(
        \\mv d/x t; rm -r d; mv t d; mv file t; mkdir -p file/deep; mv t file/deep/file; printf new > file/new
        \\mv e/a t; mv e/b e/a; mv e/c e/b; mv t e/c
    );
    var after = try f.take(.after);
    const plan, const outcome = try f.undo(&before, &after);
    try testing.expectEqual(@as(usize, 0), plan.left.len + outcome.left.items.len + outcome.failed.items.len);
    try testing.expectEqualStrings(tree_before, try f.ask(Fixture.listing));
}

test "an older file moved over a tracked one isn't overwritten" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.sh("printf '.env\n' > .gitignore; printf key > .env; printf 1 > config; printf 1 > a; printf 1 > tool; printf 2 > b; git add -A; git commit -qm one; sleep .02");
    var before = try f.take(.before);
    // A tracked file moved over another, and a new mode, are still undone.
    try f.sh("mv .env config; mv a b; chmod 755 tool");
    var after = try f.take(.after);
    const plan, const outcome = try f.undo(&before, &after);
    try expectPaths(&.{"config"}, plan.left);
    try expectPaths(&.{ "a", "b", "tool" }, outcome.restored.items);
    try testing.expectEqualStrings("key12", try f.ask("cat config a b; test ! -x tool"));
}

test "older files from another file system, and hard links, aren't removed" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.sh("printf '.env\n' > .gitignore; printf key > .env; printf mine > ../notes; git add -A; git commit -qm one; sleep .02");
    var before = try f.take(.before);
    // What `mv` does across file systems: a new file with the old times.
    try f.sh("cp -p ../notes notes; rm ../notes; ln .env link; rm .env; ln link again; printf new > new");
    var after = try f.take(.after);
    const plan, const outcome = try f.undo(&before, &after);
    try expectPaths(&.{ "again", "link", "notes" }, plan.left);
    try expectPaths(&.{"new"}, outcome.restored.items);
    try testing.expectEqualStrings("minekeykey", try f.ask("cat notes link again"));
}

test "what a failed undo can't put back is in the backup, and nothing stray in the tree" {
    if (linux.geteuid() == 0) return error.SkipZigTest;
    for ([_]bool{ false, true }) |bare| {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        f.lacks = .{ .flags = bare, .shared = bare };
        try f.sh("mkdir ro; printf old > ro/a; printf old > ro/gone; ln -s old ro/link");
        var before = try f.take(.before);
        try f.sh("printf new > ro/a; rm ro/gone ro/link; chmod 555 ro");
        var after = try f.take(.after);
        const tree_after = try f.ask(Fixture.listing);
        _, const outcome = try f.undo(&before, &after);
        try testing.expectEqualStrings(tree_after, try f.ask(Fixture.listing));
        try expectPaths(&.{ "ro/a", "ro/gone", "ro/link" }, outcome.failed.items);
        for (outcome.failed.items) |l| try testing.expectEqualStrings("no permission; its earlier contents are in the backup", l.why);
        try testing.expect(outcome.rescued);
        try testing.expectEqualStrings("oldoldold", try f.ask(try std.fmt.allocPrint(f.arena.allocator(), "chmod 755 ro; cd {s}/ro; cat a gone; readlink -n link", .{outcome.backup.?})));
    }
}

test "without a backup nothing is replaced or removed" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.sh("printf old > a; printf old > gone; git add -A; git commit -qm one");
    var before = try f.take(.before);
    try f.sh("printf new > a; printf new > b; rm gone; printf x > ../state/sairen/undo-backup");
    var after = try f.take(.after);
    _, const outcome = try f.undo(&before, &after);
    // Bringing a file back takes nothing away.
    try testing.expectEqualStrings("newnewold.git a b gone ", try f.ask("cat a b gone; ls -A | tr '\\n' ' '"));
    try expectPaths(&.{ "a", "b" }, outcome.failed.items);
    try testing.expect(std.mem.startsWith(u8, outcome.failed.items[0].why, "it couldn't be backed up: ") and outcome.backup == null);
}

test "a file saved while another is taken out and put back survives, and so does that one" {
    for ([_]bool{ false, true }) |bare| {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        try f.sh("printf 1 > a; git add -A; git commit -qm one");
        var before = try f.take(.before);
        try f.sh("printf 2 > a; printf 2 > new");
        var after = try f.take(.after);
        var r = try f.repo();
        r.lacks.flags = bare;
        const plan = try r.plan(&before, &after);
        r.meddle = .{ .f = &f, .script = "if grep -q 2 a; then printf 3 > a; else printf 3 > new; fi", .back = "printf 4 > .save; if grep -q 1 a; then mv .save a; else mv .save new; fi" };
        const outcome = try r.restore(&before, plan.items);
        try expectPaths(&.{ "a", "new" }, outcome.left.items);
        try testing.expectEqualStrings("44.git a new ", try f.ask("cat a new; ls -A | tr '\\n' ' '"));
        // Where what was there in between ended up.
        try testing.expectEqualStrings("33", try f.ask(try std.fmt.allocPrint(f.arena.allocator(), "cd {s}; cat a new", .{outcome.backup.?})));
    }
}

test "a file in the way of a folder, and the reverse, stays when that can't return" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    // Not in the user's repository, so only the private one has these.
    try f.sh("mkdir d; printf one > d/x; printf two > swap; chmod 755 swap; printf 1 > z");
    var before = try f.take(.before);
    try f.sh("mv d/x t; rmdir d; mv t d; mv swap t; mkdir swap; mv t swap/y; printf 2 > swap/z; printf 2 > z");
    var after = try f.take(.after);
    const tree_after = try f.ask("rm z; " ++ Fixture.listing ++ "; printf 2 > z");
    try f.sh("for x in one two; do o=$(printf $x | git hash-object --stdin); rm -f ../state/sairen/undo/1/git/objects/${o:0:2}/${o:2}; done");
    _, const outcome = try f.undo(&before, &after);
    try expectPaths(&.{"z"}, outcome.restored.items);
    try expectPaths(&.{ "d/x", "swap" }, outcome.failed.items);
    try expectPaths(&.{ "d", "swap/y", "swap/z" }, outcome.left.items);
    try testing.expectEqualStrings(tree_after, try f.ask("rm z; " ++ Fixture.listing));
}

test "what was saved before the turn's first tool isn't the turn's" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.sh("mkdir src; printf 1 > src/a; : > src/empty; printf 1 > b; printf 1 > mode; git add -A; git commit -qm one");
    var before = try f.take(.before);
    try f.sh("printf mine > b; printf mine > c; chmod 755 mode");
    before.began = nextTick(testing.io);
    // Moving a folder leaves the times of the files in it alone.
    try f.sh("mv src lib; printf 2 > d");
    var after = try f.take(.after);
    const plan, const outcome = try f.undo(&before, &after);
    try expectPaths(&.{ "b", "c", "mode" }, plan.left);
    try testing.expectEqual(@as(usize, 5), outcome.restored.items.len);
    try testing.expectEqualStrings("mine1mine.git b c mode src ", try f.ask("cat b src/a c; test -x mode; ls -A | tr '\\n' ' '"));
}

test "a disk's number matches the one git keeps" {
    try testing.expectEqual(@as(u32, 45), Repo.Indexed.device(0, 45));
    try testing.expectEqual(@as(u32, 2049), Repo.Indexed.device(8, 1));
    try testing.expectEqual(@as(u32, 66305), Repo.Indexed.device(259, 1));
    try testing.expectEqual(@as(u32, 0x100801), Repo.Indexed.device(8, 257));
}

test "a file the turn renamed and then edited goes once its old name is back" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.sh(
        \\printf '.env\nkeys\n' > .gitignore; mkdir src keys; printf one > src/a; printf two > src/b; printf key > keys/k; printf key > .env
        \\truncate -s 11M big; printf 1 > top; printf 1 > same; printf own > mine; git add .gitignore src top same mine; git commit -qm one
        \\cp -p same t; mv t same; printf new > untracked
    );
    var before = try f.take(.before);
    before.began = nextTick(testing.io);
    try f.sh(
        \\git mv src lib; printf 2 >> lib/a; mv top moved; printf 2 >> moved; mv untracked seen; printf 2 >> seen; mv same other; printf 2 >> other
        \\mv mine yours; printf 2 >> yours
        \\mv .env env; printf 2 >> env; mv keys open; printf 2 >> open/k; mv big little; truncate -s 3 little; printf 2 >> little
    );
    var after = try f.takeSince(.after, fileClock(testing.io));
    var r = try f.repo();
    const root = try r.openRoot();
    defer _ = linux.close(root);
    if (!(try r.look(root, "moved")).file.stat.mask.BTIME) return error.SkipZigTest;
    // Someone has since taken this one's old name, so it can't go back.
    try f.sh("printf theirs > mine");
    const plan, const outcome = try f.undo(&before, &after);
    try expectPaths(&.{ "big", "env", "little", "mine", "open/k", "yours" }, plan.left);
    try expectPaths(&.{}, outcome.failed.items);
    try testing.expectEqualStrings("onetwo11new|key2key2theirsown2.git .gitignore env little mine open same src top untracked yours ", try f.ask(
        \\cat src/a src/b top same untracked; printf '|'; cat env open/k mine yours; ls -A | tr '\n' ' '
    ));
}

test "a renamed and edited file stays when its old name can't come back" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.sh("mkdir src; printf one > src/a; printf 1 > z; git add -A; git commit -qm one");
    var before = try f.take(.before);
    before.began = nextTick(testing.io);
    try f.sh("mv src lib; printf 2 >> lib/a; printf 2 > z");
    var after = try f.takeSince(.after, fileClock(testing.io));
    try f.sh("ln -s lib src");
    _, const outcome = try f.undo(&before, &after);
    try testing.expectEqualStrings("one21", try f.ask("cat lib/a z"));
    try expectPaths(&.{"src/a"}, outcome.failed.items);
}

test "a file whose place in the index an ignored one has taken isn't mistaken for it" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.sh("printf '.env\n' > .gitignore; printf 1 > a; printf 1 > b; git add -A; git commit -qm one");
    _ = try f.take(.before);
    // The same contents in a new file, while the old one is now private.
    try f.sh("mv a .env; printf 1 > a; printf key > .env; ln b link; printf 'link\n' >> .gitignore");
    var before = try f.take(.before);
    before.began = nextTick(testing.io);
    try f.sh("mv .env env; printf 2 >> env; rm a; mv link linked; printf 2 >> linked");
    var after = try f.takeSince(.after, fileClock(testing.io));
    var r = try f.repo();
    const root = try r.openRoot();
    defer _ = linux.close(root);
    if (!(try r.look(root, "env")).file.stat.mask.BTIME) return error.SkipZigTest;
    const plan, _ = try f.undo(&before, &after);
    try expectPaths(&.{ "env", "linked" }, plan.left);
    try testing.expectEqualStrings("key211", try f.ask("cat env a b"));
}

test "a file that grew huge, or never stops growing, counts as changed" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.sh("printf 1 > a; printf 1 > log; git add -A; git commit -qm one");
    var before = try f.take(.before);
    try f.sh("printf 2 > a; printf 2 > log");
    var after = try f.take(.after);
    var r = try f.repo();
    const root = try r.openRoot();
    defer _ = linux.close(root);
    try f.sh("truncate -s 101M a");
    try testing.expect(try r.look(root, "a") == .other);
    const plan = try r.plan(&before, &after);
    try expectPaths(&.{"log"}, plan.items);
    try expectPaths(&.{"a"}, plan.left);
    r.grows = .{ .file = try f.tmp.dir.openFile(testing.io, "repo/log", .{ .mode = .write_only }) };
    defer r.grows.?.file.close(testing.io);
    _ = linux.lseek(platform.fdOfFile(r.grows.?.file), 0, linux.SEEK.END);
    try testing.expect(try r.look(root, "log") == .other);
    try testing.expect(r.grows.?.times <= 2);
}

test "folders that can't be tidied up don't hide what was undone" {
    for ([_]bool{ false, true }) |broken| {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const a = f.arena.allocator();
        try f.sh("printf 1 > a; printf 1 > file; git add -A; git commit -qm one");
        var before = try f.take(.before);
        try f.sh("printf 2 > a; mkdir -p new/deep; printf 2 > new/deep/f; rm file; mkdir file; printf 2 > file/x");
        var after = try f.take(.after);
        var r = try f.repo();
        const plan = try r.plan(&before, &after);
        try testing.expectEqual(@as(usize, 4), plan.items.len);
        // As when the question was up for longer than git may take.
        r.deadline = 0;
        // Git's output has nowhere to go, as on a full disk.
        if (broken) for (0..9) |n| try Io.Dir.cwd().createDir(testing.io, try std.fmt.allocPrint(a, "{s}/io-{d}-{d}.out", .{ f.dir, linux.getpid(), r.count + n }), private_dir);
        const outcome = try r.restore(&before, plan.items);
        try testing.expectEqual(@as(usize, 4), outcome.restored.items.len + outcome.left.items.len + outcome.failed.items.len);
        try testing.expect(outcome.backup != null);
        if (broken) {
            // The folder is still in the way of the file, so that stays too.
            try expectPaths(&.{ "a", "new/deep/f" }, outcome.restored.items);
            try testing.expectEqualStrings("12", try f.ask("cat a file/x; test -d new/deep"));
        } else {
            try testing.expectEqualStrings("11", try f.ask("cat a file; test ! -e new"));
        }
    }
}

test "running out of memory partway loses neither a file nor the account of it" {
    var said: usize = 0;
    // Later and later, up to where there's enough.
    var step: usize = 0;
    while (true) : (step += 1) {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        try f.sh("printf 1 > a; printf 1 > file; mkdir d; printf move > d/m; git add -A; git commit -qm one");
        var before = try f.take(.before);
        try f.sh("printf 2 > a; mkdir new; printf 3 > new/f; rm file; mkdir file; printf 4 > file/x; mv d/m moved");
        var after = try f.take(.after);
        const tree_after = try f.ask(Fixture.listing);
        var r = try f.repo();
        const plan = try r.plan(&before, &after);
        var failing: testing.FailingAllocator = .init(r.arena, .{ .fail_index = step * 12 });
        r.arena = failing.allocator();
        const result = r.restore(&before, plan.items);
        const outcome = result catch |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            try testing.expectEqualStrings(tree_after, try f.ask(Fixture.listing));
            continue;
        };
        try testing.expectEqual(plan.items.len, outcome.restored.items.len + outcome.left.items.len + outcome.failed.items.len);
        // What the turn wrote is in the tree or the backup, which is named.
        const kept = try f.ask("cat $(find . ../state/sairen/undo-backup -name .git -prune -o -type f ! -name .sairen-undo.txt -print)");
        for ([_][]const u8{ "2", "3", "4", "move" }) |text| try testing.expect(std.mem.find(u8, kept, text) != null);
        if (outcome.backup == null) try f.sh("test -z \"$(find ../state/sairen/undo-backup -type f 2>/dev/null)\"");
        if (!failing.has_induced_failure) break;
        said += 1;
    }
    try testing.expect(said > 3);
}

test "undo never follows a symlink out of the repository" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.sh("mkdir d ../outside; printf 1 > d/a; printf 1 > d/b; git add -A; git commit -qm one");
    var before = try f.take(.before);
    try f.sh("printf 2 > d/a; rm d/b; printf 2 > d/c");
    var after = try f.take(.after);
    var r = try f.repo();
    const plan = try r.plan(&before, &after);
    try testing.expectEqual(@as(usize, 3), plan.items.len);
    // The same contents, somewhere undo has no business writing.
    try f.sh("cp d/a d/c ../outside; rm -r d; ln -s ../outside d");
    const outcome = try r.restore(&before, plan.items);
    try testing.expectEqualStrings("a c 22", std.mem.trim(u8, try f.ask("cd ../outside; echo $(ls) $(cat a c)"), "\n"));
    try expectPaths(&.{"d/b"}, outcome.failed.items);
}

test "a failure partway says which files came back and which didn't" {
    if (linux.geteuid() == 0) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.sh("mkdir ro; printf 1 > ro/a; printf 1 > b; printf 1 > z; git add -A; git commit -qm one");
    var before = try f.take(.before);
    try f.sh("printf 2 > ro/a; printf 2 > b; printf 2 > z; chmod 555 ro");
    var after = try f.take(.after);
    _, const outcome = try f.undo(&before, &after);
    try f.sh("chmod 755 ro; test -z \"$(find . -name '.sairen*')\"");
    try expectPaths(&.{ "b", "z" }, outcome.restored.items);
    try expectPaths(&.{"ro/a"}, outcome.failed.items);
    try testing.expect(std.mem.startsWith(u8, outcome.failed.items[0].why, "no permission"));
    // What came back isn't offered again, and what didn't still is.
    const again, const second = try f.undo(&before, &after);
    try expectPaths(&.{"ro/a"}, again.items);
    try testing.expectEqual(@as(usize, 1), second.restored.items.len);
}

test "snapshots work without commits, in linked worktrees, and with SHA-256" {
    for ([_][]const u8{
        "true",
        "printf 1 > c; git add c; git commit -q -m one; mkdir ../main; mv .git c ../main; cd ../main; git worktree add -q --detach -f ../w; cp ../w/.git ../repo/.git; cp ../w/c ../repo; cd ../repo; git status >/dev/null",
        "rm -rf .git; git init -q --object-format=sha256; printf 1 > c; git add c",
        "git config core.splitIndex true; printf 1 > c; git add c",
        "mkdir k; printf 1 > c; printf 1 > k/c; git add -A; git commit -qm one; git sparse-checkout set --sparse-index k",
        "printf 1 > c; git add c; git update-index --assume-unchanged c; printf 2 > c",
        "printf 1 > c; git add -N c",
    }) |setup| {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        try f.sh(setup);
        try f.sh("printf 1 > a");
        const tree_before = try f.ask(Fixture.listing);
        var before = try f.take(.before);
        try f.sh("printf 22 > a; test ! -e c || printf 33 > c; printf 1 > b");
        var after = try f.take(.after);
        _, const outcome = try f.undo(&before, &after);
        try testing.expect(outcome.restored.items.len >= 2);
        try testing.expectEqualStrings(tree_before, try f.ask(Fixture.listing));
    }
}

test "a snapshot survives the trip from the child, whatever the paths hold" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const snap: Snapshot = .{
        .arena = arena,
        .tree = "abc",
        .skipped = &.{.{ .path = "p\n\xff", .why = .large, .stamp = "1.2" }},
        .hidden = &.{ "build/", "x.log" },
        .late = &.{"y"},
        .began = 1_700_000_000_123_456_789,
        .dirs = &.{"empty/"},
        .moved = &.{.{ .path = "to\n", .from = "from" }},
    };
    var back = try Snapshot.parse(testing.allocator, try snap.encode(a));
    defer back.deinit();
    try testing.expectEqualStrings("p\n\xff", back.skipped[0].path);
    try testing.expect(back.hides("build/deep/f") and back.hides("x.log") and !back.hides("builder"));
    try testing.expectEqualStrings("y", back.late[0]);
    try testing.expectEqualStrings("from", back.origin("to\n").?);
    var copy = try back.clone(testing.allocator);
    defer copy.deinit();
    try testing.expectEqualStrings("from", copy.origin("to\n").?);
    try testing.expectEqual(snap.began, back.began);
    try testing.expectEqualStrings("a b\\n\\xff\\x1b[é", try shown(a, "a b\n\xff\x1b[é"));
    try testing.expectError(error.Malformed, Snapshot.parse(testing.allocator, ""));
}
