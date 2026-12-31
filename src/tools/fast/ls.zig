//! Non-terminal GNU ls: one directory, literal names, bytewise collation.
const std = @import("std");
const sys = @import("sys");
const Io = std.Io;
const mem = std.mem;
const Env = std.process.Environ.Map;
const fallback = 125;

const Options = struct {
    path: []const u8,
    show: enum { visible, almost_all, all } = .visible,

    fn parse(args: []const []const u8) ?Options {
        var opts: Options = .{ .path = "." };
        var options = true;
        var operand = false;
        for (args) |arg| {
            if (options and arg.len > 1 and arg[0] == '-') {
                if (mem.eql(u8, arg, "--")) {
                    options = false;
                    continue;
                }
                for (arg[1..]) |flag| switch (flag) {
                    '1' => {},
                    'a' => opts.show = .all,
                    'A' => opts.show = .almost_all,
                    else => return null,
                };
            } else {
                if (operand or arg.len == 0 or mem.findScalar(u8, arg, 0) != null) return null;
                opts.path = arg;
                operand = true;
            }
        }
        return opts;
    }
};

fn supported(env: *const Env) bool {
    return env.get("POSIXLY_CORRECT") == null and env.get("QUOTING_STYLE") == null and
        @import("locale.zig").bytewise(env);
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return mem.lessThan(u8, a, b);
}

fn collect(arena: mem.Allocator, io: Io, cwd: Io.Dir, opts: Options) ![]const []const u8 {
    const dir = try cwd.openDir(io, opts.path, .{ .iterate = true });
    defer dir.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    // Zig's iterator skips these. Sort them too: e.g. '.!' precedes '..'.
    if (opts.show == .all) try names.appendSlice(arena, &.{ ".", ".." });
    var it = dir.iterateAssumeFirstIteration();
    var count: usize = 0;
    while (try it.next(io)) |entry| {
        count += 1;
        if (count > 8192) return error.TooManyEntries;
        if (opts.show == .visible and entry.name[0] == '.') continue;
        try names.append(arena, try arena.dupe(u8, entry.name));
    }
    mem.sortUnstable([]const u8, names.items, {}, lessThan);
    return names.items;
}

fn emit(names: []const []const u8, out: *Io.Writer) !void {
    for (names) |name| {
        try out.writeAll(name);
        try out.writeByte('\n');
    }
    try out.flush();
}

pub fn accepts(args: []const []const u8) bool {
    return Options.parse(args) != null;
}

fn listing(arena: mem.Allocator, io: Io, env: *const Env, args: []const []const u8) ?[]const []const u8 {
    const opts = Options.parse(args) orelse return null;
    if (!supported(env)) return null;
    return collect(arena, io, .cwd(), opts) catch null;
}

pub fn stage(arena: mem.Allocator, io: Io, env: *const Env, args: []const []const u8, out: *Io.Writer) u8 {
    const names = listing(arena, io, env, args) orelse return fallback;
    emit(names, out) catch return fallback;
    return 0;
}

pub fn run(arena: mem.Allocator, io: Io, env: *const Env, args: []const []const u8) u8 {
    const stdout = Io.File.stdout();
    if (stdout.isTty(io) catch return fallback) return fallback;
    const names = listing(arena, io, env, args) orelse return fallback;
    // Never retry with external ls once stdout may contain part of the listing.
    var buf: [4096]u8 = undefined;
    var writer = stdout.writerStreaming(io, &buf);
    emit(names, &writer.interface) catch {
        const reason: []const u8 = switch (writer.err orelse error.InputOutput) {
            error.BrokenPipe => return 141,
            error.NoSpaceLeft => "No space left on device",
            else => "Input/output error",
        };
        std.debug.print("ls: write error: {s}\n", .{reason});
        return 2;
    };
    return 0;
}

const testing = std.testing;

fn expectListing(dir: Io.Dir, args: []const []const u8, expected: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const names = try collect(arena.allocator(), testing.io, dir, Options.parse(args).?);
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try emit(names, &out.writer);
    try testing.expectEqualStrings(expected, out.written());
}

test "literal sorted names, dot entries and GNU option order" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try expectListing(tmp.dir, &.{}, "");
    for ([_][]const u8{ "a b", "Z", ".!", ".hidden", "é", "\n" }) |name|
        try tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = "" });
    // A name that isn't UTF-8, where the file system allows one.
    if (sys.is_linux) try tmp.dir.writeFile(testing.io, .{ .sub_path = "\xff", .data = "" });
    const visible = if (sys.is_linux) "Z\na b\né\n\xff\n" else "Z\na b\né\n";
    try expectListing(tmp.dir, &.{"-1"}, "\n\n" ++ visible);
    try expectListing(tmp.dir, &.{ ".", "-1A" }, "\n\n.!\n.hidden\n" ++ visible);
    try expectListing(tmp.dir, &.{ "-Aa1", "--", "." }, "\n\n.\n.!\n..\n.hidden\n" ++ visible);
    try expectListing(tmp.dir, &.{ "-a", "-A" }, "\n\n.!\n.hidden\n" ++ visible);
    try testing.expectError(error.NotDir, collect(testing.allocator, testing.io, tmp.dir, .{ .path = "Z" }));
}

test "locale precedence skips empty values and rejects non-bytewise collation" {
    var env = Env.init(testing.allocator);
    defer env.deinit();
    try testing.expect(supported(&env));
    try env.put("LANG", "en_US.UTF-8");
    try env.put("LC_ALL", "");
    try env.put("LC_COLLATE", "");
    try testing.expect(!supported(&env));
    try env.put("LC_COLLATE", "C.UTF-8");
    try testing.expect(supported(&env));
    try env.put("LC_ALL", "de_DE.utf8");
    try testing.expect(!supported(&env));
    try env.put("LC_ALL", "POSIX");
    try testing.expect(supported(&env));
    try env.put("QUOTING_STYLE", "shell");
    try testing.expect(!supported(&env));
}

test "decline unsupported flags and multiple operands" {
    var env = Env.init(testing.allocator);
    defer env.deinit();
    try testing.expectEqual(125, run(testing.allocator, testing.io, &env, &.{"-la"}));
    try testing.expectEqual(125, run(testing.allocator, testing.io, &env, &.{ ".", "." }));
    try testing.expectEqualStrings("-l", Options.parse(&.{ "--", "-l" }).?.path);
}
