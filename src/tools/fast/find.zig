//! A read-only subset of GNU find: one start point, ANDed tests and -print.
//! The whole listing is built before the first byte is written, so anything
//! unexpected can still decline with 125.
const std = @import("std");
const platform = @import("platform");
const posix = platform.posix;
const Io = std.Io;
const mem = std.mem;
const Env = std.process.Environ.Map;
const fallback = 125;

const max_output = 1024 * 1024;
const max_entries = 32 * 1024;
/// gnulib fts reorders larger directories by inode on some filesystems.
const max_dir_entries = 10_000;
const max_depth = 64;
const max_pattern = 256;

const Test = union(enum) { name: []const u8, path: []const u8, kind: Io.File.Kind };

const Options = struct {
    start: []const u8 = ".",
    tests: [8]Test = undefined,
    len: usize = 0,
    min: usize = 0,
    max: ?usize = null,

    fn parse(args: []const []const u8) ?Options {
        var opts: Options = .{};
        var rest = args;
        if (rest.len != 0 and !mem.startsWith(u8, rest[0], "-")) {
            const start = rest[0];
            // "!", "(", ")" and "," begin an expression, not a path.
            if (start.len == 0 or start.len >= 4096 or mem.findScalar(u8, start, 0) != null or
                (start.len == 1 and mem.findScalar(u8, "!(),", start[0]) != null)) return null;
            opts.start = start;
            rest = rest[1..];
        }
        var seen_min = false;
        while (rest.len != 0) {
            const word = rest[0];
            rest = rest[1..];
            // Only a trailing -print: it is then the same as the implicit one.
            if (mem.eql(u8, word, "-print")) return if (rest.len == 0) opts else null;
            if (rest.len == 0) return null;
            const value = rest[0];
            rest = rest[1..];
            const min = mem.eql(u8, word, "-mindepth");
            if (min or mem.eql(u8, word, "-maxdepth")) {
                // GNU warns about a global option after a test, on a terminal.
                if (opts.len != 0 or (if (min) seen_min else opts.max != null)) return null;
                if (value.len == 0 or mem.findNone(u8, value, "0123456789") != null) return null;
                const n = std.fmt.parseUnsigned(u31, value, 10) catch return null;
                if (min) {
                    opts.min = n;
                    seen_min = true;
                } else opts.max = n;
                continue;
            }
            if (opts.len == opts.tests.len) return null;
            opts.tests[opts.len] = if (mem.eql(u8, word, "-name")) blk: {
                // A slash draws a warning from GNU find.
                if (!supportedPattern(value) or mem.findScalar(u8, value, '/') != null) return null;
                break :blk .{ .name = value };
            } else if (mem.eql(u8, word, "-path")) blk: {
                if (!supportedPattern(value) or mem.endsWith(u8, value, "/")) return null;
                break :blk .{ .path = value };
            } else if (mem.eql(u8, word, "-type")) blk: {
                if (value.len != 1) return null;
                break :blk .{ .kind = switch (value[0]) {
                    'f' => .file,
                    'd' => .directory,
                    'l' => .sym_link,
                    else => return null,
                } };
            } else return null;
            opts.len += 1;
        }
        return opts;
    }
};

/// Literals, `*`, `?` and plain bracket expressions. No escapes, classes,
/// equivalences, collating symbols, unterminated sets or reversed ranges.
fn supportedPattern(p: []const u8) bool {
    if (p.len > max_pattern or mem.findAny(u8, p, "\\\x00") != null) return false;
    if (!std.unicode.utf8ValidateSlice(p)) return false;
    var i: usize = 0;
    var sets = false;
    while (i < p.len) : (i += 1) {
        if (p[i] != '[') continue;
        sets = true;
        i += 1;
        if (i < p.len and (p[i] == '!' or p[i] == '^')) i += 1;
        const first = i;
        var after_range = false;
        while (i < p.len and (p[i] != ']' or i == first)) {
            if (p[i] == '[' and i + 1 < p.len and mem.findScalar(u8, ":=.", p[i + 1]) != null) return false;
            if (i + 2 < p.len and p[i + 1] == '-' and p[i + 2] != ']') {
                if (p[i] > p[i + 2] or p[i + 2] == '[') return false;
                i += 3;
                after_range = true;
            } else {
                // `[a-c-e]` is too obscure to guess at.
                if (after_range and p[i] == '-' and i + 1 < p.len and p[i + 1] != ']') return false;
                i += 1;
                after_range = false;
            }
        }
        if (i == p.len) return false;
    }
    // Set members are compared as bytes.
    if (sets) for (p) |c| if (c >= 128) return false;
    return true;
}

/// Match one non-`*` atom at `p[i]` against `c`; return the next pattern index.
fn atom(p: []const u8, start: usize, c: u8) ?usize {
    var i = start;
    if (p[i] == '?') return i + 1;
    if (p[i] != '[') return if (p[i] == c) i + 1 else null;
    i += 1;
    const negate = p[i] == '!' or p[i] == '^';
    if (negate) i += 1;
    const first = i;
    var found = false;
    while (p[i] != ']' or i == first) {
        if (i + 2 < p.len and p[i + 1] == '-' and p[i + 2] != ']') {
            found = found or (c >= p[i] and c <= p[i + 2]);
            i += 3;
        } else {
            found = found or c == p[i];
            i += 1;
        }
    }
    return if (found != negate) i + 1 else null;
}

/// fnmatch without flags, for a pattern `supportedPattern` accepted. Null when
/// a character-wise wildcard meets non-ASCII text, which depends on locale.
fn matches(p: []const u8, s: []const u8) ?bool {
    if (mem.findAny(u8, p, "?[") != null) for (s) |c| if (c >= 128) return null;
    var i: usize = 0;
    var j: usize = 0;
    var star: ?usize = null;
    var mark: usize = 0;
    while (j < s.len) {
        if (i < p.len and p[i] == '*') {
            i += 1;
            star = i;
            mark = j;
        } else if (if (i < p.len) atom(p, i, s[j]) else null) |next| {
            i = next;
            j += 1;
        } else {
            i = star orelse return false;
            mark += 1;
            j = mark;
        }
    }
    while (i < p.len and p[i] == '*') i += 1;
    return i == p.len;
}

fn baseName(path: []const u8) []const u8 {
    const trimmed = mem.trimEnd(u8, path, "/");
    if (trimmed.len == 0) return "/";
    const slash = mem.findScalarLast(u8, trimmed, '/') orelse return trimmed;
    return trimmed[slash + 1 ..];
}

const Walk = struct {
    io: Io,
    opts: *const Options,
    out: *Io.Writer,
    path: [4096]u8 = undefined,
    len: usize = 0,
    entries: usize = 0,

    fn visit(w: *Walk, name: []const u8, kind: Io.File.Kind, depth: usize) !void {
        if (depth < w.opts.min) return;
        const path = w.path[0..w.len];
        for (w.opts.tests[0..w.opts.len]) |t| switch (t) {
            .name => |p| if (!(matches(p, name) orelse return error.Decline)) return,
            .path => |p| if (!(matches(p, path) orelse return error.Decline)) return,
            .kind => |k| if (k != kind) return,
        };
        try w.out.writeAll(path);
        try w.out.writeByte('\n');
    }

    fn descend(w: *Walk, parent: Io.Dir, sub: []const u8, depth: usize) !void {
        if (depth >= max_depth) return error.Decline;
        const dir = try parent.openDir(w.io, sub, .{ .iterate = true, .follow_symlinks = false });
        defer dir.close(w.io);
        // GNU needs search permission as well as read permission.
        _ = try dir.statFile(w.io, ".", .{});
        const base = w.len;
        var it = dir.iterateAssumeFirstIteration();
        var count: usize = 0;
        while (try it.next(w.io)) |entry| {
            count += 1;
            w.entries += 1;
            if (count > max_dir_entries or w.entries > max_entries) return error.Decline;
            const slash = @intFromBool(w.path[base - 1] != '/');
            if (base + slash + entry.name.len >= w.path.len) return error.Decline;
            if (slash == 1) w.path[base] = '/';
            @memcpy(w.path[base + slash ..][0..entry.name.len], entry.name);
            w.len = base + slash + entry.name.len;
            const name = w.path[base + slash .. w.len];
            const kind = if (entry.kind != .unknown) entry.kind else (try dir.statFile(w.io, name, .{ .follow_symlinks = false })).kind;
            try w.visit(name, kind, depth + 1);
            if (kind == .directory and (w.opts.max == null or depth + 1 < w.opts.max.?))
                try w.descend(dir, name, depth + 1);
        }
        w.len = base;
    }

    fn start(w: *Walk, cwd: Io.Dir) !void {
        const root = w.opts.start;
        // Not following the link; a trailing slash still resolves it.
        const kind = (try cwd.statFile(w.io, root, .{ .follow_symlinks = false })).kind;
        const recurse = kind == .directory and (w.opts.max == null or w.opts.max.? > 0);
        if (recurse) {
            // Volatile trees differ between this process and GNU find.
            var buf: [std.fs.max_path_bytes]u8 = undefined;
            const real = buf[0..try cwd.realPathFile(w.io, root, &buf)];
            if (real.len <= 1) return error.Decline;
            for ([_][]const u8{ "/proc", "/sys", "/dev" }) |prefix| {
                if (mem.startsWith(u8, real, prefix) and (real.len == prefix.len or real[prefix.len] == '/'))
                    return error.Decline;
            }
        }
        @memcpy(w.path[0..root.len], root);
        w.len = root.len;
        try w.visit(baseName(root), kind, 0);
        if (recurse) try w.descend(cwd, root, 0);
    }
};

fn supported(env: *const Env) bool {
    if (env.get("POSIXLY_CORRECT") != null or env.get("FIND_BLOCK_SIZE") != null) return false;
    if (!@import("locale.zig").bytewise(env)) return false;
    // A different multibyte charset would change how fnmatch reads names.
    const all = env.get("LC_ALL") orelse "";
    const ctype = env.get("LC_CTYPE") orelse "";
    if (all.len != 0 or ctype.len == 0) return true;
    for ([_][]const u8{ "C", "POSIX", "C.UTF-8", "C.utf8" }) |known| if (mem.eql(u8, ctype, known)) return true;
    return false;
}

pub fn accepts(args: []const []const u8) bool {
    return Options.parse(args) != null;
}

fn list(io: Io, cwd: Io.Dir, args: []const []const u8, out: *Io.Writer) !void {
    const opts = Options.parse(args) orelse return error.Decline;
    var walk: Walk = .{ .io = io, .opts = &opts, .out = out };
    try walk.start(cwd);
}

/// Only a fixed pipeline buffer may be rolled back for a Bash retry.
pub fn stage(io: Io, env: *const Env, args: []const []const u8, out: *Io.Writer) u8 {
    const begin = out.end;
    if (!supported(env)) return fallback;
    list(io, .cwd(), args, out) catch {
        out.end = begin;
        return fallback;
    };
    return 0;
}

pub fn run(arena: mem.Allocator, io: Io, env: *const Env, args: []const []const u8) u8 {
    // A closed stdout would be reused by the first directory we open.
    const linux = @import("platform").linux;
    const flags = linux.fcntl(1, linux.F.GETFD, @as(usize, 0));
    if (posix.errno(flags) != .SUCCESS) return fallback;
    const stdout = Io.File.stdout();
    // GNU quotes names on a terminal, and reports device errors its own way.
    if (stdout.isTty(io) catch return fallback) return fallback;
    const dest = stdout.stat(io) catch return fallback;
    if (dest.kind == .character_device) return fallback;
    var pending = Io.Writer.fixed(arena.alloc(u8, max_output) catch return fallback);
    if (stage(io, env, args, &pending) != 0) return fallback;
    var writer = stdout.writerStreaming(io, &.{});
    writer.interface.writeAll(pending.buffered()) catch {
        const reason: []const u8 = switch (writer.err orelse error.InputOutput) {
            error.BrokenPipe => return 141,
            error.NoSpaceLeft => "No space left on device",
            else => "Input/output error",
        };
        const locale = env.get("LC_ALL") orelse env.get("LC_CTYPE") orelse env.get("LANG") orelse "C";
        const utf8 = mem.startsWith(u8, locale, "C.");
        std.debug.print("find: {s}standard output{s}: {s}\nfind: write error\n", .{
            if (utf8) "‘" else "'",
            if (utf8) "’" else "'",
            reason,
        });
        return 1;
    };
    return 0;
}

const testing = std.testing;

test "find declines everything outside the subset" {
    for ([_][]const []const u8{
        &.{ "a", "b" },                       &.{""},
        &.{"!"},                              &.{"-delete"},
        &.{"-empty"},                         &.{ "-name", "x", "-o" },
        &.{ "-exec", "rm" },                  &.{ "-L", "." },
        &.{ "--", "." },                      &.{"-name"},
        &.{ "-type", "s" },                   &.{ "-type", "f,d" },
        &.{ "-maxdepth", "-1" },              &.{ "-maxdepth", "+1" },
        &.{ "-name", "x", "-maxdepth", "1" }, &.{ "-print", "-name", "x" },
        &.{ "-name", "a/b" },                 &.{ "-path", "a/" },
        &.{ "-name", "\\*" },                 &.{ "-name", "[[:alpha:]]" },
        &.{ "-name", "[a" },                  &.{ "-name", "[z-a]" },
        &.{ "-name", "[é]" },
        &.{ "-name", "\xff" },                &.{ "-maxdepth", "1", "-maxdepth", "2" },
    }) |args| try testing.expect(!accepts(args));
    try testing.expect(accepts(&.{ "src", "-maxdepth", "2", "-type", "f", "-name", "*.zig", "-print" }));
}

test "find bracket and wildcard matching" {
    try testing.expect(matches("*", ".hidden").?);
    try testing.expect(matches("*a*b", "xaybab").?);
    try testing.expect(matches("[]a]?[!0-9]", "]xy").?);
    try testing.expect(matches("[a-]", "-").?);
    try testing.expect(!matches("[^ab]", "a").?);
    try testing.expect(matches("*é", "café").?);
    try testing.expect(matches("?", "é") == null);
}

test "find matches GNU find byte for byte" {
    if (@import("platform").is_windows) return error.SkipZigTest; // Linux-only GNU find parity test
    const io = testing.io;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const version = std.process.run(a, io, .{ .argv = &.{ "find", "--version" } }) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    if (mem.find(u8, version.stdout, "GNU findutils") == null) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "s/d/e");
    for ([_][]const u8{ "s/b", "s/a.zig", "s/.h", "s/d/c.zig", "s/d/e/f", "s/é", "s/sp ace", "s/n\nl", "s/\xff", "s/]" }) |path|
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "" });
    try tmp.dir.symLink(io, "d", "s/l", .{});
    try tmp.dir.symLink(io, "s", "top", .{});
    for ([_][]const []const u8{
        &.{"s"},                                       &.{"s//"},
        &.{"top"},                                     &.{"top/"},
        &.{"s/b"},                                     &.{ "s/", "-name", "s" },
        &.{ "s", "-name", "*.zig" },
        &.{ "s", "-name", "*é" },
        &.{ "s", "-path", "*d/*" },                    &.{ "s", "-type", "d", "-print" },
        &.{ "s", "-type", "l" },                       &.{ "s", "-type", "f", "-name", "*" },
        &.{ "s", "-maxdepth", "0" },                   &.{ "s", "-maxdepth", "1" },
        &.{ "s", "-mindepth", "2", "-maxdepth", "2" },
    }) |args| {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.append(a, "find");
        try argv.appendSlice(a, args);
        const expected = try std.process.run(a, io, .{ .argv = argv.items, .cwd = .{ .dir = tmp.dir } });
        try testing.expect(expected.term.success());
        var out: Io.Writer.Allocating = .init(a);
        try list(io, tmp.dir, args, &out.writer);
        try testing.expectEqualStrings(expected.stdout, out.written());
    }
    var out: Io.Writer.Allocating = .init(a);
    try testing.expectError(error.FileNotFound, list(io, tmp.dir, &.{"missing"}, &out.writer));
    try testing.expectError(error.NotDir, list(io, tmp.dir, &.{"s/b/"}, &out.writer));
    try testing.expectError(error.Decline, list(io, tmp.dir, &.{ "s", "-name", "?" }, &out.writer));
    try testing.expectError(error.Decline, list(io, tmp.dir, &.{"/"}, &out.writer));
}
