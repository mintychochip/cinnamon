//! Tells the model when a function it just added looks like one the project
//! already has. It only appends a sentence to a tool result the model reads
//! anyway, so every doubt, error and limit ends in silence: a wrong note
//! teaches the model to skip the right ones.
//!
//! The comparison is lexical: the words in both names, the calls, members,
//! types and constants both bodies use, and the shape of the code with local
//! names blanked. `m.find` ranks 60-line windows and always has a best hit,
//! so it can't say that nothing matches; this compares whole functions and
//! usually says nothing. Standard library only, so `bench/similar.zig` can
//! run it over any tree.
const std = @import("std");
const platform = @import("platform");
const posix = platform.posix;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Str = []const u8;
const Similar = @This();

/// The promise is 150 ms. Work stops earlier, since a read or a scan that
/// has begun still has to finish.
const budget_ms = 120;
const git_ms = 80;
const max_files = 4000;
const max_entries = 20_000;
const max_file_bytes = 512 * 1024;
const max_total_bytes = 24 * 1024 * 1024;
const max_git_bytes = 2 * 1024 * 1024;
const max_functions = 40_000;
const max_function_lines = 400;
const max_path = 256;
const max_name = 64;
const notes_per_turn = 2;

// -- What one conversation remembers -----------------------------------------

const Added = struct {
    path: [max_path]u8,
    path_len: usize,
    name: [max_name]u8,
    name_len: usize,

    fn pathText(a: *const Added) Str {
        return a.path[0..a.path_len];
    }
    fn nameText(a: *const Added) Str {
        return a.name[0..a.name_len];
    }
};

/// Functions added since the last note was considered.
pending: [8]Added = undefined,
count: usize = 0,
notes: usize = 0,
/// Everything added this turn, which the model needs no reminder of.
written: [64]u64 = undefined,
written_count: usize = 0,
/// Suggestions already made in this conversation.
said: [16]u64 = undefined,
said_count: usize = 0,
/// Times this project couldn't be looked through within the limits. After two
/// it isn't tried again, or every edit would pay for the same non-answer.
misses: u8 = 0,

pub fn beginTurn(s: *Similar) void {
    s.count = 0;
    s.notes = 0;
    s.written_count = 0;
}

/// `defined`, pid, depth, path, name, as `report` sends it. Scripts can
/// write to that pipe as well, so it's only ever a place to look.
pub fn observe(s: *Similar, line: Str, depth: u8) void {
    var fields = std.mem.splitScalar(u8, line, '\t');
    if (!std.mem.eql(u8, fields.first(), "defined")) return;
    _ = fields.next() orelse return;
    if ((std.fmt.parseInt(u8, fields.next() orelse return, 10) catch return) != depth) return;
    const path = fields.next() orelse return;
    const name = fields.next() orelse return;
    if (fields.next() != null or path.len == 0 or path.len > max_path or name.len == 0 or name.len > max_name) return;
    if (Language.of(path) == null) return;
    const id = identity(path, name);
    if (std.mem.findScalar(u64, s.written[0..s.written_count], id) == null and s.written_count < s.written.len) {
        s.written[s.written_count] = id;
        s.written_count += 1;
    }
    if (s.misses > 1 or s.notes >= notes_per_turn or s.count == s.pending.len) return;
    const slot = &s.pending[s.count];
    slot.path_len = path.len;
    slot.name_len = name.len;
    @memcpy(slot.path[0..path.len], path);
    @memcpy(slot.name[0..name.len], name);
    s.count += 1;
}

fn identity(path: Str, name: Str) u64 {
    var h: std.hash.Wyhash = .init(0);
    h.update(std.fs.path.basename(path));
    h.update("\x00");
    h.update(name);
    return h.final();
}

/// At most one suggestion for what was added since the last call.
pub fn note(s: *Similar, arena: Allocator, io: Io) ?Str {
    if (s.count == 0) return null;
    defer s.count = 0;
    if (s.misses > 1 or s.notes >= notes_per_turn) return null;
    // The project's text goes with this call instead of staying for the turn.
    var scratch: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer scratch.deinit();
    const text = s.look(scratch.allocator(), io, Io.Dir.cwd()) catch |err| {
        if (err == error.TooSlow or err == error.TooBig) s.misses +|= 1;
        return null;
    } orelse return null;
    const kept = arena.dupe(u8, text) catch return null;
    s.notes += 1;
    return kept;
}

fn look(s: *Similar, a: Allocator, io: Io, root: Io.Dir) !?Str {
    const clock: Clock = .start(io, budget_ms);
    const language = Language.of(s.pending[0].pathText()).?;
    const cwd = try std.process.currentPathAlloc(io, a);
    var project: Project = .{ .a = a, .language = language };
    try project.load(io, root, cwd, clock);
    var best: ?Match = null;
    for (s.pending[0..s.count]) |*added| {
        const path = try relative(a, cwd, added.pathText()) orelse continue;
        const target = project.only(path, added.nameText()) orelse continue;
        const match = try project.best(target, s, clock) orelse continue;
        if (best == null or match.score > best.?.score) best = match;
    }
    const match = best orelse return null;
    const text = try project.describe(match, clock);
    const f = project.functions.items[match.at];
    s.said[s.said_count % s.said.len] = identity(project.files.items[f.file].path, f.name);
    s.said_count += 1;
    return text;
}

fn relative(a: Allocator, cwd: Str, path: Str) !?Str {
    const full = try std.fs.path.resolve(a, &.{ cwd, path });
    if (!std.mem.startsWith(u8, full, cwd)) return null;
    const rest = full[cwd.len..];
    if (std.mem.endsWith(u8, cwd, "/")) return rest;
    return if (rest.len > 1 and rest[0] == '/') rest[1..] else null;
}

fn known(s: *const Similar, path: Str, name: Str) bool {
    const id = identity(path, name);
    return std.mem.findScalar(u64, s.written[0..s.written_count], id) != null or
        std.mem.findScalar(u64, s.said[0..@min(s.said_count, s.said.len)], id) != null;
}

pub const Clock = struct {
    io: Io,
    began: Io.Timestamp,
    ms: i64,

    pub fn start(io: Io, ms: i64) Clock {
        return .{ .io = io, .began = .now(io, .awake), .ms = ms };
    }
    fn elapsed(c: Clock) i64 {
        return @intCast(@divTrunc(c.began.untilNow(c.io, .awake).nanoseconds, std.time.ns_per_ms));
    }
    fn check(c: Clock) error{TooSlow}!void {
        if (c.elapsed() >= c.ms) return error.TooSlow;
    }
};

// -- What an edit added, seen from the script's side ---------------------------

/// Progress lines for the functions `new` has and `old` doesn't, each ending
/// in a newline. As many gone as came means they were renamed or rewritten.
pub fn report(arena: Allocator, path: Str, old: Str, new: Str, depth: u8, pid: anytype) !Str {
    const language = Language.of(path) orelse return "";
    if (path.len > max_path or new.len > max_file_bytes or
        std.mem.findAny(u8, path, "\t\r\n") != null) return "";
    const before = try declared(arena, language, old);
    const after = try declared(arena, language, new);
    var gone: usize = 0;
    for (before) |name| if (!contains(after, name)) {
        gone += 1;
    };
    var out: std.ArrayList(u8) = .empty;
    var came: usize = 0;
    for (after) |name| if (!contains(before, name)) {
        came += 1;
        if (came <= 8) try out.print(arena, "defined\t{d}\t{d}\t{s}\t{s}\n", .{ pid, depth, path, name });
    };
    return if (came > gone) out.items else "";
}

fn declared(arena: Allocator, language: Language, text: Str) ![]const Str {
    var names: std.ArrayList(Str) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| if (declaration(language, line)) |d| try names.append(arena, d.name);
    return names.items;
}

fn contains(names: []const Str, name: Str) bool {
    for (names) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

// -- Finding functions ---------------------------------------------------------

const Language = enum {
    zig,
    python,
    script,
    go,
    rust,

    fn extensions(l: Language) []const Str {
        return switch (l) {
            .zig => &.{".zig"},
            .python => &.{".py"},
            .script => &.{ ".ts", ".tsx", ".js", ".jsx", ".mjs", ".cjs", ".mts", ".cts" },
            .go => &.{".go"},
            .rust => &.{".rs"},
        };
    }

    pub fn of(path: Str) ?Language {
        const ext = std.fs.path.extension(path);
        inline for (std.meta.tags(Language)) |l| {
            for (l.extensions()) |e| if (std.mem.eql(u8, ext, e)) return l;
        }
        return null;
    }
};

const Declaration = struct { name: Str, after: usize, public: bool, method: bool = false };

fn word(text: Str) Str {
    var n: usize = 0;
    while (n < text.len and (std.ascii.isAlphanumeric(text[n]) or text[n] == '_' or text[n] == '$')) n += 1;
    return text[0..n];
}

fn strip(text: *Str, prefix: Str) bool {
    if (!std.mem.startsWith(u8, text.*, prefix)) return false;
    text.* = std.mem.trimStart(u8, text.*[prefix.len..], " ");
    return true;
}

/// The function a line starts to declare, if it does.
fn declaration(language: Language, line: Str) ?Declaration {
    var rest = std.mem.trimStart(u8, line, " \t");
    var public = false;
    switch (language) {
        .zig => {
            public = strip(&rest, "pub ");
            _ = strip(&rest, "export ") or strip(&rest, "inline ") or strip(&rest, "noinline ");
            if (!strip(&rest, "fn ")) return null;
        },
        .python => {
            _ = strip(&rest, "async ");
            if (!strip(&rest, "def ")) return null;
            public = rest.len > 0 and rest[0] != '_';
        },
        .go => {
            if (!strip(&rest, "func ")) return null;
            if (rest.len > 0 and rest[0] == '(') {
                const end = std.mem.findScalar(u8, rest, ')') orelse return null;
                rest = std.mem.trimStart(u8, rest[end + 1 ..], " ");
                const name = word(rest);
                if (name.len == 0) return null;
                return .{ .name = name, .after = line.len - rest.len + name.len, .public = true, .method = true };
            }
            public = rest.len > 0 and std.ascii.isUpper(rest[0]);
        },
        .rust => {
            if (std.mem.startsWith(u8, rest, "pub")) {
                public = true;
                rest = rest[3..];
                if (rest.len > 0 and rest[0] == '(') rest = rest[(std.mem.findScalar(u8, rest, ')') orelse return null) + 1 ..];
                rest = std.mem.trimStart(u8, rest, " ");
            }
            while (strip(&rest, "async ") or strip(&rest, "const ") or strip(&rest, "unsafe ") or strip(&rest, "extern \"C\" ")) {}
            if (!strip(&rest, "fn ")) return null;
        },
        .script => {
            public = strip(&rest, "export ");
            _ = strip(&rest, "default ");
            const bound = strip(&rest, "const ") or strip(&rest, "let ");
            if (bound) {
                const name = word(rest);
                const after = std.mem.trimStart(u8, rest[name.len..], " ");
                if (name.len == 0 or after.len == 0 or (after[0] != '=' and after[0] != ':')) return null;
                const equals = std.mem.find(u8, after, "= ") orelse return null;
                var value = std.mem.trimStart(u8, after[equals + 1 ..], " ");
                _ = strip(&value, "async ");
                const arrow = std.mem.find(u8, value, "=>") != null or std.mem.endsWith(u8, std.mem.trimEnd(u8, value, " \r"), "(");
                if (value.len == 0 or !((value[0] == '(' or value[0] == '<') and arrow or std.mem.startsWith(u8, value, "function"))) return null;
                return .{ .name = name, .after = line.len - value.len, .public = public };
            }
            _ = strip(&rest, "async ");
            if (!strip(&rest, "function")) return null;
            _ = strip(&rest, "*");
        },
    }
    const name = word(rest);
    if (name.len == 0 or name.len > max_name or name.len == rest.len) return null;
    if (rest[name.len] != '(' and rest[name.len] != '<' and rest[name.len] != '[') return null;
    return .{ .name = name, .after = line.len - rest.len + name.len, .public = public };
}

const Features = struct {
    /// Calls, members, types and constants; sorted, without repeats.
    anchors: []const u32 = &.{},
    /// Three tokens in a row, with local names blanked; likewise. Left out
    /// until a comparison gets that far, since few do.
    shape: ?[]const u32 = null,
    tokens: usize = 0,
    exact: u64 = 0,
};

pub const Function = struct {
    file: usize,
    name: Str,
    line: usize,
    /// From just after the name to the end of the body.
    text: Str,
    public: bool,
    /// Too common, or bound to a type or a registry, to stand in for another.
    bound: bool,
    /// Indented, so probably inside a type.
    nested: bool,
    words: []const u32 = &.{},
    core: []const u32 = &.{},
    features: Features = .{},
};

const File = struct {
    path: Str,
    text: Str = "",
    /// Its functions are tests or fixtures; it can still show who uses what.
    aside: bool,
    tested: bool,
    /// Blocks of tests inside an ordinary file.
    tests: std.ArrayList([2]usize) = .empty,
};

/// How alike two functions are, apart from the decision, so it can be tuned.
pub const Likeness = struct { name: f64, shared: usize, same: bool, apart: bool, anchors: f64, common: usize, shape: f64 };
pub const Match = struct { at: usize, score: f64, like: Likeness };

pub const Project = struct {
    a: Allocator,
    language: Language,
    files: std.ArrayList(File) = .empty,
    functions: std.ArrayList(Function) = .empty,
    /// How many functions use each anchor and each name word, by hash.
    anchor_uses: []u16 = &.{},
    word_uses: []u16 = &.{},

    const slots = 1 << 16;

    pub fn load(p: *Project, io: Io, root: Io.Dir, cwd: Str, clock: Clock) !void {
        const paths = if (try inRepository(p.a, io, cwd))
            try p.gitPaths(io, cwd, clock)
        else
            try p.walkPaths(io, root, clock);
        try p.read(io, root, paths, clock);
        try p.weigh(clock);
    }

    /// Reads every function's words, then counts how common each one is.
    fn weigh(p: *Project, clock: Clock) !void {
        p.anchor_uses = try p.a.alloc(u16, slots);
        p.word_uses = try p.a.alloc(u16, slots);
        @memset(p.anchor_uses, 0);
        @memset(p.word_uses, 0);
        for (p.functions.items, 0..) |*f, i| {
            if (i % 32 == 0) try clock.check();
            try nameWords(p.a, f);
            f.features = try features(p.a, p.language, f.text, false);
            for (f.features.anchors) |h| p.anchor_uses[h % slots] +|= 1;
            for (f.words) |h| p.word_uses[h % slots] +|= 1;
        }
    }

    fn inRepository(a: Allocator, io: Io, cwd: Str) !bool {
        var dir: ?Str = cwd;
        while (dir) |d| : (dir = std.fs.path.dirname(d)) {
            _ = Io.Dir.cwd().statFile(io, try std.fs.path.join(a, &.{ d, ".git" }), .{ .follow_symlinks = false }) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return err,
            };
            return true;
        }
        return false;
    }

    /// Git knows what is ignored. The file system monitor is the one hook a
    /// repository's own settings could make this run, so it's off.
    fn gitPaths(p: *Project, io: Io, cwd: Str, clock: Clock) ![]const Str {
        var argv: std.ArrayList(Str) = .empty;
        try argv.appendSlice(p.a, &.{ "git", "--no-optional-locks", "-c", "core.fsmonitor=false", "-C", cwd, "ls-files", "-z", "--cached", "--others", "--exclude-standard", "--" });
        for (p.language.extensions()) |e| try argv.append(p.a, try std.fmt.allocPrint(p.a, "*{s}", .{e}));
        const listed = try capture(p.a, io, argv.items, clock);
        var paths: std.ArrayList(Str) = .empty;
        var names = std.mem.splitScalar(u8, listed, 0);
        while (names.next()) |path| if (path.len > 0) try p.addPath(&paths, path);
        return sorted(paths.items);
    }

    /// `std.process.run` asks a child to stop and then waits for it, however
    /// long that takes. This one is killed.
    fn capture(a: Allocator, io: Io, argv: []const Str, clock: Clock) !Str {
        var child = try std.process.spawn(io, .{ .argv = argv, .stdin = .ignore, .stdout = .pipe, .stderr = .ignore });
        defer child.kill(io);
        errdefer if (comptime !platform.is_windows) if (child.id) |pid| {
            _ = platform.linux.kill(pid, .KILL);
        };
        const fd = platform.fdOfHandle(child.stdout.?.handle);
        var out: std.ArrayList(u8) = .empty;
        while (true) {
            const left = git_ms - clock.elapsed();
            if (left <= 0) return error.TooSlow;
            var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
            if (try posix.poll(&fds, @intCast(left)) == 0) return error.TooSlow;
            try out.ensureUnusedCapacity(a, 64 * 1024);
            const n = try posix.read(fd, out.unusedCapacitySlice());
            if (n == 0) break;
            out.items.len += n;
            if (out.items.len > max_git_bytes) return error.TooBig;
        }
        const term = try child.wait(io);
        return if (term.success()) out.items else error.GitFailed;
    }

    fn walkPaths(p: *Project, io: Io, root: Io.Dir, clock: Clock) ![]const Str {
        var paths: std.ArrayList(Str) = .empty;
        var queue: std.ArrayList(Str) = .empty;
        try queue.append(p.a, "");
        var at: usize = 0;
        var entries: usize = 0;
        while (at < queue.items.len) : (at += 1) {
            const prefix = queue.items[at];
            var dir = p.openInside(io, root, prefix) catch continue;
            defer dir.close(io);
            var it = dir.iterate();
            while (it.next(io) catch null) |entry| {
                entries += 1;
                if (entries > max_entries) return error.TooBig;
                if (entries % 64 == 0) try clock.check();
                const path = if (prefix.len == 0) try p.a.dupe(u8, entry.name) else try std.fmt.allocPrint(p.a, "{s}/{s}", .{ prefix, entry.name });
                switch (entry.kind) {
                    .directory => if (!foreign(entry.name)) try queue.append(p.a, path),
                    .file => try p.addPath(&paths, path),
                    else => {},
                }
            }
            try clock.check();
        }
        return sorted(paths.items);
    }

    fn sorted(paths: []Str) []const Str {
        std.mem.sort(Str, paths, {}, struct {
            fn less(_: void, x: Str, y: Str) bool {
                return std.mem.lessThan(u8, x, y);
            }
        }.less);
        return paths;
    }

    fn addPath(p: *Project, paths: *std.ArrayList(Str), path: Str) !void {
        if (path.len > max_path or !std.unicode.utf8ValidateSlice(path)) return;
        if (Language.of(path) != p.language) return;
        var parts = std.mem.splitScalar(u8, path, '/');
        while (parts.next()) |part| if (foreign(part)) return;
        if (paths.items.len >= max_files) return error.TooBig;
        try paths.append(p.a, path);
    }

    /// Opens a directory one step at a time, so no step is a symlink.
    fn openInside(p: *Project, io: Io, root: Io.Dir, path: Str) !Io.Dir {
        _ = p;
        var dir = try root.openDir(io, ".", .{ .iterate = true });
        if (path.len == 0) return dir;
        var parts = std.mem.splitScalar(u8, path, '/');
        while (parts.next()) |part| {
            const next = dir.openDir(io, part, .{ .iterate = true, .follow_symlinks = false }) catch |err| {
                dir.close(io);
                return err;
            };
            dir.close(io);
            dir = next;
        }
        return dir;
    }

    fn read(p: *Project, io: Io, root: Io.Dir, paths: []const Str, clock: Clock) !void {
        var total: usize = 0;
        var open: ?Io.Dir = null;
        defer if (open) |*d| d.close(io);
        var opened: Str = "";
        for (paths, 0..) |path, i| {
            if (i > 0 and std.mem.eql(u8, path, paths[i - 1])) continue;
            try clock.check();
            const parent = std.fs.path.dirname(path) orelse "";
            if (open == null or !std.mem.eql(u8, parent, opened)) {
                if (open) |*d| d.close(io);
                open = null;
                open = p.openInside(io, root, parent) catch continue;
                opened = parent;
            }
            const text = readFile(p.a, io, open.?, std.fs.path.basename(path)) catch |err| {
                if (err == error.OutOfMemory) return err;
                continue;
            };
            total += text.len;
            if (total > max_total_bytes) return error.TooBig;
            if (generated(text)) continue;
            try p.files.append(p.a, .{ .path = path, .text = text, .aside = skipped(path), .tested = testPath(path) });
            try p.scan(p.files.items.len - 1);
        }
    }

    fn readFile(a: Allocator, io: Io, dir: Io.Dir, name: Str) !Str {
        // A pipe would block the open, and only a plain file has source in it.
        const stat = try dir.statFile(io, name, .{ .follow_symlinks = false });
        if (stat.kind != .file or stat.size == 0 or stat.size > max_file_bytes) return error.Unsuitable;
        const file = try dir.openFile(io, name, .{ .follow_symlinks = false });
        defer file.close(io);
        const buf = try a.alloc(u8, @intCast(stat.size));
        const text = buf[0..try file.readPositionalAll(io, buf, 0)];
        if (std.mem.findScalar(u8, text, 0) != null) return error.Unsuitable;
        return text;
    }

    fn scan(p: *Project, at: usize) !void {
        const file = &p.files.items[at];
        const text = file.text;
        var start: usize = 0;
        var line: usize = 0;
        var above: Str = "";
        // Inside a function, a test, or a block whose functions answer to a trait.
        var closed_until: usize = 0;
        const first = p.functions.items.len;
        var types: std.ArrayList(OwnType) = .empty;
        while (start < text.len) {
            line += 1;
            const end = std.mem.findScalarPos(u8, text, start, '\n') orelse text.len;
            const row = text[start..end];
            const next = end + 1;
            defer start = next;
            const plain = std.mem.trim(u8, row, " \t\r");
            defer if (plain.len > 0) {
                above = plain;
            };
            if (start < closed_until or plain.len == 0) continue;
            if (testBlock(p.language, plain, above)) {
                closed_until = @max(next, blockEnd(p.language, text, start));
                try file.tests.append(p.a, .{ start, closed_until });
                continue;
            }
            if (p.language == .rust and std.mem.startsWith(u8, plain, "impl") and std.mem.find(u8, plain, " for ") != null) {
                closed_until = @max(next, blockEnd(p.language, text, start));
                continue;
            }
            if (file.aside) continue;
            const d = declaration(p.language, row) orelse {
                if (p.language == .zig) if (ownType(plain)) |t| try types.append(p.a, t);
                continue;
            };
            const stop = blockEnd(p.language, text, start);
            closed_until = stop;
            const body = text[start + d.after .. @max(stop, start + d.after)];
            if (p.functions.items.len >= max_functions) return error.TooBig;
            try p.functions.append(p.a, .{
                .file = at,
                .name = d.name,
                .line = line,
                .text = body,
                .public = d.public,
                .bound = d.method or isBound(p.language, body, plain, above),
                .nested = plain.ptr != row.ptr,
            });
        }
        if (types.items.len > 0) for (p.functions.items[first..]) |*f| {
            const kind = firstType(f.text) orelse continue;
            for (types.items) |t| if ((t.this or kind.pointer or f.nested) and std.mem.eql(u8, t.name, kind.name)) {
                f.bound = true;
            };
        };
    }

    pub fn only(p: *const Project, path: Str, name: Str) ?usize {
        var found: ?usize = null;
        for (p.functions.items, 0..) |f, i| if (std.mem.eql(u8, f.name, name) and std.mem.eql(u8, p.files.items[f.file].path, path)) {
            if (found != null) return null;
            found = i;
        };
        return found;
    }

    fn rarity(p: *const Project, uses: []const u16, h: u32) f64 {
        // In a handful of functions, two uses don't make a word common.
        const n: f64 = @floatFromInt(@max(p.functions.items.len, 200));
        return @log((n + 1) / @as(f64, @floatFromInt(@max(uses[h % slots], 1)))) + 0.1;
    }

    /// Shared weight over all weight, from 0 to 1.
    fn overlap(p: *const Project, uses: ?[]const u16, x: []const u32, y: []const u32) struct { f64, usize } {
        var both: f64 = 0;
        var all: f64 = 0;
        var shared: usize = 0;
        var i: usize = 0;
        var j: usize = 0;
        while (i < x.len or j < y.len) {
            const h = if (j == y.len or (i < x.len and x[i] <= y[j])) x[i] else y[j];
            const w = if (uses) |u| p.rarity(u, h) else 1;
            const in_x = i < x.len and x[i] == h;
            const in_y = j < y.len and y[j] == h;
            if (in_x) i += 1;
            if (in_y) j += 1;
            all += @as(f64, @floatFromInt(@as(u8, @intFromBool(in_x)) + @intFromBool(in_y))) * w / 2;
            if (in_x and in_y) {
                both += w;
                shared += 1;
            }
        }
        return .{ if (all > 0) both / all else 0, shared };
    }

    fn shapeOf(p: *const Project, f: *Function) ![]const u32 {
        if (f.features.shape == null) f.features.shape = (try features(p.a, p.language, f.text, true)).shape;
        return f.features.shape.?;
    }

    /// Null when the bodies share too little for the rest to matter.
    fn compare(p: *const Project, x: *Function, y: *Function) !?Likeness {
        const anchors = p.overlap(p.anchor_uses, x.features.anchors, y.features.anchors);
        if (anchors[0] < 0.45 or anchors[1] < 2) return null;
        const name = p.overlap(p.word_uses, x.words, y.words);
        const core = p.overlap(null, x.core, y.core);
        const shape = p.overlap(null, try p.shapeOf(x), try p.shapeOf(y));
        return .{ .name = name[0], .shared = core[1], .same = x.core.len > 0 and core[0] == 1, .apart = x.core.len > core[1] and y.core.len > core[1], .anchors = anchors[0], .common = anchors[1], .shape = shape[0] };
    }

    pub fn usable(p: *const Project, at: usize) bool {
        const f = &p.functions.items[at];
        return !f.bound and f.features.tokens >= 24;
    }

    pub fn best(p: *const Project, target: usize, state: *const Similar, clock: Clock) !?Match {
        const f = &p.functions.items[target];
        if (!p.usable(target) or p.testOnly(f)) return null;
        // Three functions sharing a name are following a convention.
        var namesakes: usize = 0;
        for (p.functions.items) |*g| if (std.mem.eql(u8, g.name, f.name)) {
            namesakes += 1;
        };
        if (namesakes > 3) return null;
        var found: ?Match = null;
        for (p.functions.items, 0..) |*g, i| {
            if (i % 256 == 0) try clock.check();
            if (i == target or g.file == f.file or !p.usable(i)) continue;
            // Word for word the same is a copy or a move the model made itself.
            if (g.features.exact == f.features.exact and std.mem.eql(u8, g.name, f.name)) continue;
            if (state.known(p.files.items[g.file].path, g.name)) continue;
            const like = try p.compare(f, g) orelse continue;
            const score = verdict(like, @min(f.features.tokens, g.features.tokens)) orelse continue;
            if (otherPlatform(p.files.items[f.file].path, p.files.items[g.file].path)) continue;
            if (p.testOnly(g) or p.parallel(f.file, g.file)) continue;
            if (found == null or score > found.?.score) found = .{ .at = i, .score = score, .like = like };
        }
        return found;
    }

    /// Files that share a name or most of their functions' names are variants, such as one for each
    /// platform, or an old copy.
    fn parallel(p: *const Project, x: usize, y: usize) bool {
        const base = std.fs.path.basename(p.files.items[x].path);
        if (std.mem.eql(u8, base, std.fs.path.basename(p.files.items[y].path))) {
            // `mod.rs` and `index.ts` name a place rather than a subject.
            const stem = std.fs.path.stem(base);
            if (!generic.has(stem) and !contains(&.{ "mod", "lib", "root", "__init__", "common", "misc" }, stem)) return true;
        }
        var shared: usize = 0;
        var counts: [2]usize = .{ 0, 0 };
        for (p.functions.items) |f| {
            if (f.file == y) counts[1] += 1;
            if (f.file != x) continue;
            counts[0] += 1;
            for (p.functions.items) |g| if (g.file == y and std.mem.eql(u8, f.name, g.name)) {
                shared += 1;
                break;
            };
        }
        return shared >= 4 and shared * 3 >= @min(counts[0], counts[1]);
    }

    /// A helper for the tests that sit in an ordinary file.
    fn testOnly(p: *const Project, f: *const Function) bool {
        if (std.mem.startsWith(u8, f.name, "test") or std.mem.startsWith(u8, f.name, "expect")) return true;
        if (f.public) return false;
        const calls = callers(p.files.items[f.file], f.name);
        return calls.tests and !calls.code;
    }

    /// One line, with paths escaped because the project chose them.
    pub fn describe(p: *const Project, m: Match, clock: Clock) !Str {
        const f = p.functions.items[m.at];
        const home = p.files.items[f.file];
        var out: std.ArrayList(u8) = .empty;
        try out.print(p.a, "\n[cinnamon: Similar existing code: {f}:{d} {s}{s}", .{ std.json.fmt(home.path, .{}), f.line, f.name, if (f.public) "" else " (private there)" });
        var used: usize = 0;
        var tested: ?Str = null;
        // A file with its own function of that name is calling that one.
        const own = try p.a.alloc(bool, p.files.items.len);
        @memset(own, false);
        for (p.functions.items) |g| if (std.mem.eql(u8, g.name, f.name)) {
            own[g.file] = g.file != f.file;
        };
        for (p.files.items, 0..) |file, i| {
            try clock.check();
            if (own[i]) continue;
            const calls = callers(file, f.name);
            if (calls.tests and tested == null) tested = file.path;
            if (!calls.code or i == f.file or (!f.public and p.language != .go and p.language != .python)) continue;
            used += 1;
            if (used <= 2) try out.print(p.a, "{s}{f}", .{ if (used == 1) ", used in " else " and ", std.json.fmt(file.path, .{}) });
        }
        if (used > 2) try out.print(p.a, " and {d} more", .{used - 2});
        if (tested) |path| try out.print(p.a, ", tested in {f}", .{std.json.fmt(path, .{})});
        try out.appendSlice(p.a, ". Reuse it if it fits.]");
        return out.items;
    }
};

fn callers(file: File, name: Str) struct { code: bool, tests: bool } {
    var code = false;
    var tests = false;
    var at: usize = 0;
    while (std.mem.findPos(u8, file.text, at, name)) |i| {
        at = i + name.len;
        if (at >= file.text.len or file.text[at] != '(') continue;
        if (i > 0 and word(file.text[i - 1 .. i]).len > 0) continue;
        const before = file.text[i -| 9..i];
        for ([_]Str{ "fn ", "def ", "func ", "function " }) |k| {
            if (std.mem.endsWith(u8, before, k)) break;
        } else {
            const inside = for (file.tests.items) |range| {
                if (i >= range[0] and i < range[1]) break true;
            } else file.tested;
            if (inside) tests = true else code = true;
            if (code and tests) break;
        }
    }
    return .{ .code = code, .tests = tests };
}

/// Whether two functions likely do the same job, and how sure that is. The
/// less their names say, the more of the code has to match. Tuned by reading
/// what `bench/similar.zig` prints for this repository and others.
fn verdict(like: Likeness, tokens: usize) ?f64 {
    const body = 0.6 * like.anchors + 0.4 * like.shape;
    const needed: f64 = if (like.same and like.name >= 0.9)
        0.70
    else if (like.name >= 0.8 or (like.shared > 0 and like.name >= 0.4))
        0.80
    else if (like.common >= 4 and tokens >= 40)
        0.93
    else
        return null;
    if (body < needed or like.shape < 0.5) return null;
    // `sinh` and `cosh`, or `log_server` and `timer_server`: each name has a
    // word of its own, so alike as they are, they do different things.
    if (like.apart and (body < 0.99 or tokens < 40)) return null;
    return body + 0.5 * like.name;
}

/// Where the block starting at `start` ends. Formatted code closes a block at
/// the indentation it began with; anything else gives an odd body, which
/// matches nothing.
fn blockEnd(language: Language, text: Str, start: usize) usize {
    var at = start;
    var lines: usize = 0;
    var base: usize = 0;
    while (at < text.len) : (lines += 1) {
        const end = std.mem.findScalarPos(u8, text, at, '\n') orelse text.len;
        const next = @min(end + 1, text.len);
        const row = std.mem.trimEnd(u8, text[at..end], " \t\r");
        const plain = std.mem.trimStart(u8, row, " \t");
        const indent = row.len - plain.len;
        if (lines == 0) {
            base = indent;
            // The whole function on one line.
            if (language != .python and (std.mem.endsWith(u8, plain, "}") or std.mem.endsWith(u8, plain, ";"))) return next;
        } else if (lines > max_function_lines and language != .zig) {
            return at;
        } else if (plain.len > 0 and indent <= base) switch (plain[0]) {
            ')', ']' => {},
            '{' => if (language == .python) return at,
            '}' => if (!std.mem.endsWith(u8, plain, "{")) return next,
            else => if (!std.mem.startsWith(u8, plain, "where") and !std.mem.startsWith(u8, plain, "\\\\")) return at,
        };
        at = next;
    }
    return at;
}

fn testBlock(language: Language, plain: Str, above: Str) bool {
    return switch (language) {
        .zig => std.mem.startsWith(u8, plain, "test \"") or std.mem.startsWith(u8, plain, "test {"),
        .rust => std.mem.startsWith(u8, above, "#[cfg(test)]") or std.mem.startsWith(u8, above, "#[test]"),
        else => false,
    };
}

/// The type of a Zig function's first parameter.
fn firstType(text: Str) ?struct { name: Str, pointer: bool } {
    const open = std.mem.findScalar(u8, text, '(') orelse return null;
    const params = text[open + 1 ..];
    const colon = std.mem.findScalar(u8, params[0..@min(params.len, 80)], ':') orelse return null;
    var kind = std.mem.trimStart(u8, params[colon + 1 ..], " ?");
    const pointer = strip(&kind, "*");
    _ = strip(&kind, "const ");
    _ = strip(&kind, "@");
    return .{ .name = word(kind), .pointer = pointer };
}

const OwnType = struct { name: Str, this: bool };

/// `const X = struct {`, or the `@This()` that names the file's own type.
fn ownType(plain: Str) ?OwnType {
    var rest = plain;
    _ = strip(&rest, "pub ");
    if (!strip(&rest, "const ")) return null;
    const name = word(rest);
    rest = rest[name.len..];
    if (!strip(&rest, " = ")) return null;
    if (std.mem.startsWith(u8, rest, "@This()")) return .{ .name = name, .this = true };
    for ([_]Str{ "struct", "enum", "union", "packed", "extern" }) |t|
        if (std.mem.startsWith(u8, rest, t)) return .{ .name = name, .this = false };
    return null;
}

/// A method, or something a framework or an interface calls by name.
fn isBound(language: Language, body: Str, plain: Str, above: Str) bool {
    const open = std.mem.findScalar(u8, body, '(') orelse return true;
    const params = std.mem.trimStart(u8, body[open + 1 ..], " \t\r\n");
    switch (language) {
        .python => {
            const first = word(params);
            if (std.mem.eql(u8, first, "self") or std.mem.eql(u8, first, "cls")) return true;
            if (above.len > 0 and above[0] == '@') {
                for ([_]Str{ "@staticmethod", "@functools", "@lru_cache", "@cache", "@contextmanager", "@contextlib" }) |fine|
                    if (std.mem.startsWith(u8, above, fine)) return false;
                return true;
            }
        },
        .rust => {
            const first = params[0..@min(params.len, 24)];
            const end = std.mem.findAny(u8, first, ",):") orelse first.len;
            return std.mem.endsWith(u8, std.mem.trimEnd(u8, first[0..end], " "), "self");
        },
        .zig => {
            if (std.mem.startsWith(u8, plain, "export ")) return true;
            const kind = firstType(body) orelse return false;
            return std.mem.eql(u8, kind.name, "anyopaque") or std.mem.eql(u8, kind.name, "This");
        },
        .go, .script => {},
    }
    return false;
}

// -- Files to leave out --------------------------------------------------------

/// Someone else's code, build output, hidden files and likely secrets.
fn foreign(name: Str) bool {
    if (name.len == 0 or name[0] == '.') return true;
    if (std.ascii.findIgnoreCase(name, "secret") != null or std.ascii.findIgnoreCase(name, "credential") != null) return true;
    for ([_]Str{
        "vendor", "vendored",  "node_modules", "third_party", "third-party",   "thirdparty",       "external", "dist",
        "build",  "out",       "target",       "coverage",    "venv",          "site-packages",    "zig-out",  "zig-pkg",
        "deps",   "generated", "gen",          "__pycache__", "__generated__", "bower_components", "Pods",
    }) |skip| if (std.ascii.eqlIgnoreCase(name, skip)) return true;
    for ([_]Str{ ".pb.go", "_pb2.py", "_pb2_grpc.py", ".min.js", ".d.ts", ".gen.go", ".gen.ts", "_generated.go", ".generated.ts", "_gen.go", ".bundle.js" }) |end|
        if (std.mem.endsWith(u8, name, end)) return true;
    return false;
}

/// One is for a platform the other doesn't mention.
fn otherPlatform(x: Str, y: Str) bool {
    for ([_]Str{ "windows", "linux", "darwin", "macos", "unix", "posix", "freebsd", "openbsd", "netbsd", "android", "ios", "wasm", "wasi" }) |name|
        if (hasPart(x, name) != hasPart(y, name)) return true;
    return false;
}

fn hasPart(path: Str, name: Str) bool {
    var parts = std.mem.tokenizeAny(u8, path, "/._-");
    while (parts.next()) |part| if (std.ascii.eqlIgnoreCase(part, name)) return true;
    return false;
}

fn generated(text: Str) bool {
    const head = text[0..@min(text.len, 1024)];
    for ([_]Str{ "@generated", "Code generated by", "DO NOT EDIT", "do not edit", "utogenerated", "uto-generated" }) |mark|
        if (std.mem.find(u8, head, mark) != null) return true;
    return false;
}

fn testPath(path: Str) bool {
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        for ([_]Str{ "test", "tests", "__tests__", "testing", "testdata", "spec", "specs", "e2e", "conftest.py" }) |t|
            if (std.ascii.eqlIgnoreCase(part, t)) return true;
        const stem = std.fs.path.stem(part);
        if (Language.of(part) == null) continue;
        if (std.mem.startsWith(u8, stem, "test_") or std.mem.endsWith(u8, stem, "_test") or
            std.mem.eql(u8, stem, "tests") or std.mem.endsWith(u8, stem, "_tests") or std.mem.endsWith(u8, stem, ".test") or std.mem.endsWith(u8, stem, ".spec")) return true;
    }
    return false;
}

/// Code written to be on its own: tests, samples, one-off scripts and copies.
fn skipped(path: Str) bool {
    if (testPath(path)) return true;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| for ([_]Str{
        "fixtures",   "mocks", "__mocks__", "example", "examples", "sample",     "samples", "bench", "benches", "benchmark", "benchmarks",
        "migrations", "old",   "backup",    "archive", "legacy",   "deprecated",
    }) |t| if (std.ascii.eqlIgnoreCase(part, t)) return true;
    return false;
}

// -- Words and tokens ------------------------------------------------------------

fn hash32(text: Str) u32 {
    var h: u32 = 0x811C9DC5;
    for (text) |c| h = (h ^ c) *% 0x01000193;
    return h;
}

/// Words that say what kind of thing a function is, not what it does.
const generic = wordSet("a add all and any append apply args arg array as at base be begin body bool buffer build by bytes byte call check clean clear close code config content context copy count create current data default delete do done each emit end entry error event exec execute exit extract fetch field file files find finish first fmt for format from func function get go handle handler has help helper id impl in index info init input insert int internal into invoke is item items it join json key kind last len length level line lines list load log main make map match max maybe message min mode name new next no node not now num number object of off ok old on one only open option options or out output parse part path prepare print process push put raw read ready ref remove render replace request reset resolve response result ret return root row rows run save scan search send set setup show single size start state status step stop str string sub sync take temp test tests text the time to token tokens try two type types update url use user util utils val valid validate value values var view wait walk with without word words wrap write zero");

fn nameWords(a: Allocator, f: *Function) !void {
    var words: std.ArrayList(u32) = .empty;
    var core: std.ArrayList(u32) = .empty;
    const name = f.name;
    var i: usize = 0;
    while (i < name.len) {
        if (!std.ascii.isAlphanumeric(name[i])) {
            i += 1;
            continue;
        }
        var end = i + 1;
        while (end < name.len and std.ascii.isAlphanumeric(name[end])) : (end += 1) {
            // `fooBar`, and the `HTTPServer` whose last capital starts a word.
            if (!std.ascii.isUpper(name[end])) continue;
            if (!std.ascii.isUpper(name[end - 1])) break;
            if (end + 1 < name.len and std.ascii.isLower(name[end + 1])) break;
        }
        var buf: [max_name]u8 = undefined;
        var w: Str = std.ascii.lowerString(&buf, name[i..end]);
        if (w.len > 3 and w[w.len - 1] == 's' and w[w.len - 2] != 's') w = w[0 .. w.len - 1];
        try words.append(a, hash32(w));
        if (w.len > 1 and !generic.has(w)) try core.append(a, hash32(w));
        i = end;
    }
    f.words = unique(words.items);
    f.core = unique(core.items);
}

fn unique(items: []u32) []const u32 {
    std.mem.sortUnstable(u32, items, {}, std.sort.asc(u32));
    var n: usize = 0;
    for (items) |h| if (n == 0 or items[n - 1] != h) {
        items[n] = h;
        n += 1;
    };
    return items[0..n];
}

const Words = std.StaticStringMap(void);

fn wordSet(comptime text: Str) Words {
    @setEvalBranchQuota(20_000);
    comptime var list: []const struct { Str } = &.{};
    comptime var it = std.mem.tokenizeScalar(u8, text, ' ');
    inline while (comptime it.next()) |w| list = list ++ .{.{w}};
    return .initComptime(list);
}

const keywords: std.EnumArray(Language, Words) = .init(.{
    .zig = wordSet("and break catch comptime const continue defer else enum errdefer error false fn for if inline null or orelse pub return struct switch true try undefined union unreachable var while"),
    .python = wordSet("False None True and as assert async await break class continue def del elif else except finally for from global if import in is lambda nonlocal not or pass raise return try while with yield"),
    .script = wordSet("async await break case catch class const continue default delete do else export extends false finally for function if in instanceof let new null of return static switch this throw true try typeof undefined var void while yield"),
    .go = wordSet("break case chan const continue default defer else false for func go goto if interface map nil range return select struct switch true type var"),
    .rust = wordSet("as async await break const continue else enum false fn for if impl in let loop match move mut pub ref return self static struct true unsafe use where while"),
});

fn features(a: Allocator, language: Language, text: Str, shaped: bool) !Features {
    var anchors: std.ArrayList(u32) = .empty;
    var shape: std.ArrayList(u32) = .empty;
    var exact: u64 = 0;
    const words = keywords.getPtrConst(language);
    var last: [2]u32 = .{ 0, 0 };
    var locals: [16]u32 = undefined;
    var count: usize = 0;
    var tokens: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        if (std.ascii.isWhitespace(c)) {
            i += 1;
            continue;
        }
        const from = i;
        var token: u32 = c;
        if ((c == '#' and language == .python) or (c == '/' and language != .python and std.mem.startsWith(u8, text[i..], "//"))) {
            i = std.mem.findScalarPos(u8, text, i, '\n') orelse text.len;
            continue;
        } else if (c == '/' and language != .python and language != .zig and std.mem.startsWith(u8, text[i..], "/*")) {
            i = if (std.mem.findPos(u8, text, i + 2, "*/")) |at| at + 2 else text.len;
            continue;
        } else if (language == .python and (std.mem.startsWith(u8, text[i..], "\"\"\"") or std.mem.startsWith(u8, text[i..], "'''"))) {
            i = if (std.mem.findPos(u8, text, i + 3, text[i..][0..3])) |at| at + 3 else text.len;
            continue;
        } else if (language == .zig and std.mem.startsWith(u8, text[i..], "\\\\")) {
            i = std.mem.findScalarPos(u8, text, i, '\n') orelse text.len;
            token = 1;
        } else if (c == '"' or c == '`' or (c == '\'' and !(language == .rust and !(i + 2 < text.len and (text[i + 1] == '\\' or text[i + 2] == '\''))))) {
            i += 1;
            while (i < text.len and text[i] != c and (text[i] != '\n' or c == '`')) i += if (text[i] == '\\') 2 else 1;
            i = @min(i + 1, text.len);
            token = 1;
            if (i - from > 4) try anchors.append(a, hash32(text[from..i]));
        } else if (std.ascii.isDigit(c)) {
            while (i < text.len and (std.ascii.isAlphanumeric(text[i]) or text[i] == '_' or (text[i] == '.' and i + 1 < text.len and std.ascii.isDigit(text[i + 1])))) i += 1;
            token = 2;
            // 0x80 or 1024 says something; a delay of 0.5 is taste.
            if (i - from > 1 and std.mem.findScalar(u8, text[from..i], '.') == null) try anchors.append(a, hash32(text[from..i]));
        } else if (std.ascii.isAlphabetic(c) or c == '_' or c == '$' or c == '@') {
            i += 1;
            i += word(text[i..]).len;
            const w = text[from..i];
            if (words.has(w)) {
                token = hash32(w);
            } else {
                const h = hash32(w);
                const called = i < text.len and text[i] == '(';
                const member = from > 0 and (text[from - 1] == '.' or text[from - 1] == ':');
                // Calling a parameter says no more than its name does.
                const local = called and !member and std.mem.findScalar(u32, locals[0..count], h) != null;
                if ((called or member or std.ascii.isUpper(c)) and !local) {
                    token = h;
                    try anchors.append(a, token);
                } else {
                    token = 3;
                    if (count < locals.len and std.mem.findScalar(u32, locals[0..count], h) == null) {
                        locals[count] = h;
                        count += 1;
                    }
                }
            }
        } else i += 1;
        exact = (exact ^ hash32(text[from..i])) *% 0x100000001B3;
        tokens += 1;
        if (shaped) try shape.append(a, (last[0] *% 0x9E3779B1) ^ (last[1] *% 0x85EBCA6B) ^ token);
        last = .{ last[1], token };
    }
    return .{ .anchors = unique(anchors.items), .shape = if (shaped) unique(shape.items) else null, .tokens = tokens, .exact = exact };
}

// -- Tests -----------------------------------------------------------------------

const testing = std.testing;

const with_retry =
    \\import time
    \\
    \\def with_retry(call, attempts=3, delay=0.5):
    \\    """Call until it works."""
    \\    for attempt in range(attempts):
    \\        try:
    \\            return call()
    \\        except ConnectionError:
    \\            if attempt == attempts - 1:
    \\                raise
    \\            time.sleep(delay * 2 ** attempt)
    \\
;
const retry_call =
    \\import time
    \\
    \\def retry_call(fn, tries=5, wait=1.0):
    \\    for n in range(tries):
    \\        try:
    \\            return fn()
    \\        except ConnectionError:
    \\            if n == tries - 1:
    \\                raise
    \\            time.sleep(wait * 2 ** n)
    \\
;

const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    tmp: testing.TmpDir,

    fn init() Fixture {
        return .{ .arena = .init(testing.allocator), .tmp = testing.tmpDir(.{ .iterate = true }) };
    }
    fn deinit(f: *Fixture) void {
        f.tmp.cleanup();
        f.arena.deinit();
    }
    fn put(f: *Fixture, path: Str, text: Str) !void {
        if (std.fs.path.dirname(path)) |parent| try f.tmp.dir.createDirPath(testing.io, parent);
        try f.tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = text });
    }
    /// The note for one function, looked up the way a session would, or "".
    fn note(f: *Fixture, state: *const Similar, path: Str, name: Str) !Str {
        const a = f.arena.allocator();
        const clock: Clock = .start(testing.io, 60_000);
        var p: Project = .{ .a = a, .language = Language.of(path).? };
        try p.read(testing.io, f.tmp.dir, try p.walkPaths(testing.io, f.tmp.dir, clock), clock);
        try p.weigh(clock);
        const target = p.only(path, name) orelse return "";
        return try p.describe(try p.best(target, state, clock) orelse return "", clock);
    }
};

test "an existing helper is named with who uses and tests it" {
    var f: Fixture = .init();
    defer f.deinit();
    try f.put("net/retry.py", with_retry);
    try f.put("api/client.py", retry_call);
    try f.put("billing.py", "from net.retry import with_retry\nwith_retry(charge)\n");
    try f.put("tests/test_retry.py", "def test_it():\n    with_retry(flaky)\n");
    var s: Similar = .{};
    try testing.expectEqualStrings("\n[cinnamon: Similar existing code: \"net/retry.py\":3 with_retry, used in \"billing.py\", tested in \"tests/test_retry.py\". Reuse it if it fits.]", try f.note(&s, "api/client.py", "retry_call"));
    // Not when the model wrote that one too, in the same turn.
    s.observe("defined\t1\t0\tnet/retry.py\twith_retry", 0);
    try testing.expectEqualStrings("", try f.note(&s, "api/client.py", "retry_call"));
}

test "copies, tests, vendored, generated and symlinked code stay out" {
    var f: Fixture = .init();
    defer f.deinit();
    const s: Similar = .{};
    try f.put("client.py", retry_call);
    for ([_]Str{ "tests/retry.py", "test_retry.py", "vendor/retry.py", "node_modules/a/retry.py", ".hidden/retry.py", "my_secrets.py", "examples/retry.py", "retry_pb2.py" }) |path| {
        try f.put(path, with_retry);
        try testing.expectEqualStrings("", try f.note(&s, "client.py", "retry_call"));
    }
    try f.put("made.py", "# Code generated by a tool. DO NOT EDIT.\n" ++ with_retry);
    // The same function word for word is where it was moved from.
    try f.put("before.py", retry_call);
    var outside = testing.tmpDir(.{});
    defer outside.cleanup();
    try outside.dir.writeFile(testing.io, .{ .sub_path = "retry.py", .data = with_retry });
    const a = f.arena.allocator();
    const away = try outside.dir.realPathFileAlloc(testing.io, ".", a);
    try f.tmp.dir.symLink(testing.io, away, "linked", .{});
    try f.tmp.dir.symLink(testing.io, try std.fs.path.join(a, &.{ away, "retry.py" }), "linked.py", .{});
    try testing.expectEqualStrings("", try f.note(&s, "client.py", "retry_call"));
    // Git can still list a path whose directory has become a symlink.
    var p: Project = .{ .a = a, .language = .python };
    try p.read(testing.io, f.tmp.dir, &.{ "linked.py", "linked/retry.py" }, .start(testing.io, 60_000));
    try testing.expectEqual(0, p.files.items.len);
}

test "different jobs with alike names or shapes say nothing" {
    var f: Fixture = .init();
    defer f.deinit();
    const s: Similar = .{};
    try f.put("a.zig", "pub fn getUserName(db: *Db, id: u64) ![]const u8 {\n    const row = try db.queryRow(\"select name\", id);\n    if (row.isEmpty()) return error.NoUser;\n    return row.text(0);\n}\n");
    try f.put("b.zig", "pub fn getFileName(path: []const u8, max: usize) ![]const u8 {\n    const at = std.mem.lastIndexOf(path, '/') orelse 0;\n    if (path.len - at > max) return error.TooLong;\n    return path[at..];\n}\n");
    try f.put("c.zig", "pub fn sinh(x: f64) f64 {\n    const e = std.math.exp(x);\n    if (x > 700.5) return std.math.inf(f64);\n    return (e - 1.0 / e) * 0.5;\n}\n");
    try f.put("d.zig", "pub fn cosh(x: f64) f64 {\n    const e = std.math.exp(x);\n    if (x > 700.5) return std.math.inf(f64);\n    return (e + 1.0 / e) * 0.5;\n}\n");
    try testing.expectEqualStrings("", try f.note(&s, "b.zig", "getFileName"));
    try testing.expectEqualStrings("", try f.note(&s, "d.zig", "cosh"));
}

test "every supported language finds its functions and leaves methods alone" {
    const Case = struct { path: Str, existing: Str, added: Str, name: Str, method: Str };
    for ([_]Case{
        .{
            .path = "x.zig",
            .existing = "fn clipText(text: []const u8, max: usize) []const u8 {\n    var end = @min(text.len, max);\n    while (end > 0 and text[end] & 0xC0 == 0x80) end -= 1;\n    return std.mem.trimEnd(u8, text[0..end], \" \");\n}\n",
            .added = "fn clipLine(line: []const u8, limit: usize) []const u8 {\n    var n = @min(line.len, limit);\n    while (n > 0 and line[n] & 0xC0 == 0x80) n -= 1;\n    return std.mem.trimEnd(u8, line[0..n], \" \");\n}\n",
            .name = "clipLine",
            .method = "const T = struct {\n    fn clip(t: *T) void {\n        t.a();\n    }\n};\n",
        },
        .{
            .path = "x.ts",
            .existing = "export function debounce(fn: () => void, ms: number) {\n  let timer: Timer | undefined;\n  return () => {\n    if (timer) clearTimeout(timer);\n    timer = setTimeout(fn, ms);\n  };\n}\n",
            .added = "export const debounced = (cb: () => void, wait: number) => {\n  let id: Timer | undefined;\n  return () => {\n    if (id) clearTimeout(id);\n    id = setTimeout(cb, wait);\n  };\n};\nexport const debounce = (cb: () => void, wait: number) => {\n  let id: Timer | undefined;\n  return () => {\n    if (id) clearTimeout(id);\n    id = setTimeout(cb, wait);\n  };\n};\n",
            .name = "debounce",
            .method = "class A {\n  clip(x) {\n    return x;\n  }\n}\n",
        },
        .{
            .path = "x.go",
            .existing = "func FileExists(path string) (bool, error) {\n\t_, err := os.Stat(path)\n\tif errors.Is(err, os.ErrNotExist) {\n\t\treturn false, nil\n\t}\n\treturn err == nil, err\n}\n",
            .added = "func fileExists(name string) (bool, error) {\n\t_, e := os.Stat(name)\n\tif errors.Is(e, os.ErrNotExist) {\n\t\treturn false, nil\n\t}\n\treturn e == nil, e\n}\n",
            .name = "fileExists",
            .method = "func (a *A) Clip(x int) int {\n\treturn x\n}\n",
        },
        .{
            .path = "x.rs",
            .existing = "pub(crate) fn slugify(text: &str) -> String {\n    text.to_lowercase().split_whitespace().collect::<Vec<_>>().join(\"-\")\n}\n",
            .added = "fn slugify(title: &str) -> String {\n    title.to_lowercase().split_whitespace().collect::<Vec<_>>().join(\"-\")\n}\n",
            .name = "slugify",
            .method = "impl A {\n    fn clip(&self, x: u8) -> u8 {\n        x\n    }\n}\nimpl Default for A {\n    fn default() -> Self {\n        A\n    }\n}\n",
        },
    }) |c| {
        var f: Fixture = .init();
        defer f.deinit();
        const s: Similar = .{};
        const a = f.arena.allocator();
        try f.put(try std.mem.concat(a, u8, &.{ "lib/", std.fs.path.extension(c.path)[1..], "/have", std.fs.path.extension(c.path) }), c.existing);
        try f.put(c.path, try std.mem.concat(a, u8, &.{ c.added, c.method }));
        const text = try f.note(&s, c.path, c.name);
        try testing.expect(std.mem.find(u8, text, try std.fmt.allocPrint(a, "/have{s}\":1 ", .{std.fs.path.extension(c.path)})) != null);
        var p: Project = .{ .a = a, .language = Language.of(c.path).? };
        try p.read(testing.io, f.tmp.dir, &.{c.path}, .start(testing.io, 60_000));
        for (p.functions.items) |g| if (std.mem.eql(u8, g.name, "clip") or std.mem.eql(u8, g.name, "Clip")) try testing.expect(g.bound);
        try testing.expect(p.only(c.path, "default") == null);
    }
}

test "only functions an edit really adds are reported" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const one = "def one(x):\n    return x\n";
    const two = "def two(x):\n    return x\n";
    try testing.expectEqualStrings("defined\t7\t1\ta.py\ttwo\n", try report(a, "a.py", one, one ++ two, 1, 7));
    // Renamed, unchanged, or in a language nobody compares.
    try testing.expectEqualStrings("", try report(a, "a.py", one, two, 0, 7));
    try testing.expectEqualStrings("", try report(a, "a.py", one, one, 0, 7));
    try testing.expectEqualStrings("", try report(a, "a.md", "", one, 0, 7));
    try testing.expectEqualStrings("", try report(a, "a\tb.py", "", one, 0, 7));
}

test "a hostile report is dropped and a turn is bounded" {
    var s: Similar = .{};
    const long: [300]u8 = @splat('x');
    for ([_]Str{ "defined", "defined\t1\t0\t\tf", "defined\t1\t1\ta.py\tf", "defined\t1\t0\ta.md\tf", "defined\t1\t0\ta.py\tf\tx", "defined\t1\t0\ta.py\t" ++ long[0..65], "defined\t1\t0\t" ++ long ++ ".py\tf" }) |line| s.observe(line, 0);
    try testing.expectEqual(0, s.count);
    for (0..20) |_| s.observe("defined\t1\t0\ta.py\tf", 0);
    try testing.expectEqual(s.pending.len, s.count);
    s.beginTurn();
    s.notes = notes_per_turn;
    s.observe("defined\t1\t0\ta.py\tf", 0);
    try testing.expectEqual(0, s.count);
    s.beginTurn();
    s.misses = 2;
    s.observe("defined\t1\t0\ta.py\tf", 0);
    try testing.expectEqual(0, s.count);
}

test "running out of time is an error the caller turns into silence" {
    var f: Fixture = .init();
    defer f.deinit();
    try f.put("a.py", with_retry);
    var p: Project = .{ .a = f.arena.allocator(), .language = .python };
    try testing.expectError(error.TooSlow, p.load(testing.io, f.tmp.dir, "/", .start(testing.io, 0)));
}
