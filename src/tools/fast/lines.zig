//! One small file, with all fallback decisions made before writing stdout.
const std = @import("std");
const mem = std.mem;
const Io = std.Io;
const Env = std.process.Environ.Map;
const fallback = 125;
const Command = enum { sort, uniq, cut };

const bytewise = @import("locale.zig").bytewise;

const Options = struct {
    command: Command,
    reverse: bool = false,
    unique: bool = false,
    repeated: bool = false,
    count: bool = false,
    delimiter: ?u8 = null,
    field: usize = 0,

    fn parse(name: []const u8, args: []const []const u8) ?Options {
        return parseArgs(name, args, false);
    }

    fn parseArgs(name: []const u8, args: []const []const u8, stdin: bool) ?Options {
        var opts: Options = .{ .command = std.meta.stringToEnum(Command, name) orelse return null };
        if (!stdin and args.len == 0) return null;
        const last = if (stdin) args.len else args.len - 1;
        var i: usize = 0;
        var end_options = false;
        while (i < last) {
            const arg = args[i];
            i += 1;
            if (mem.eql(u8, arg, "--")) {
                if (i != last) return null;
                end_options = true;
                break;
            }
            if (arg.len < 2 or arg[0] != '-') return null;
            switch (opts.command) {
                .sort => for (arg[1..]) |flag| switch (flag) {
                    'r' => opts.reverse = true,
                    'u' => opts.unique = true,
                    else => return null,
                },
                .uniq => for (arg[1..]) |flag| switch (flag) {
                    'c' => opts.count = true,
                    'd' => opts.repeated = true,
                    'u' => opts.unique = true,
                    else => return null,
                },
                .cut => {
                    var value = arg[2..];
                    if (value.len == 0) {
                        if (i == last) return null;
                        value = args[i];
                        i += 1;
                    }
                    switch (arg[1]) {
                        'd' => {
                            if (opts.delimiter != null or value.len != 1 or value[0] == '\n' or value[0] >= 128) return null;
                            opts.delimiter = value[0];
                        },
                        'f' => {
                            if (opts.field != 0 or mem.findNone(u8, value, "0123456789") != null) return null;
                            opts.field = std.fmt.parseUnsigned(u32, value, 10) catch return null;
                            if (opts.field == 0) return null;
                        },
                        else => return null,
                    }
                },
            }
        }
        if (!stdin) {
            const path = args[last];
            if (path.len == 0 or mem.eql(u8, path, "-") or path[0] == '+') return null;
            if (!end_options and path[0] == '-') return null;
        }
        if (opts.command == .cut and opts.field == 0) return null;
        if (opts.repeated and opts.unique) return null;
        return opts;
    }

    fn less(reverse: bool, a: []const u8, b: []const u8) bool {
        return if (reverse) mem.lessThan(u8, b, a) else mem.lessThan(u8, a, b);
    }

    fn select(opts: Options, line: []const u8) []const u8 {
        const delimiter = opts.delimiter orelse '\t';
        // Without -s, even a request for field 2 passes undelimited lines through.
        if (mem.findScalar(u8, line, delimiter) == null) return line;
        var fields = mem.splitScalar(u8, line, delimiter);
        for (1..opts.field) |_| _ = fields.next() orelse return "";
        return fields.next() orelse "";
    }

    fn emit(opts: Options, lines: []const []const u8, out: *Io.Writer) !void {
        var i: usize = 0;
        while (i < lines.len) {
            const start = i;
            const line = lines[i];
            i += 1;
            if (opts.command == .uniq or opts.unique) {
                while (i < lines.len and mem.eql(u8, lines[i], line)) i += 1;
                const n = i - start;
                if (opts.command == .uniq and opts.unique and n != 1) continue;
                if (opts.repeated and n == 1) continue;
                if (opts.count) try out.print("{d:>7} ", .{n});
            }
            try out.writeAll(if (opts.command == .cut) opts.select(line) else line);
            try out.writeByte('\n');
        }
        try out.flush();
    }
};

fn prepare(arena: mem.Allocator, opts: Options, data: []const u8) ![]const []const u8 {
    if (data.len == 0) return &.{};
    const body = data[0 .. data.len - @as(usize, @intFromBool(data[data.len - 1] == '\n'))];
    const lines = try arena.alloc([]const u8, mem.countScalar(u8, body, '\n') + 1);
    var it = mem.splitScalar(u8, body, '\n');
    for (lines) |*line| line.* = it.next().?;
    if (opts.command == .sort) mem.sortUnstable([]const u8, lines, opts.reverse, Options.less);
    return lines;
}

fn execute(arena: mem.Allocator, io: Io, env: *const Env, name: []const u8, args: []const []const u8, input: ?[]const u8, out: *Io.Writer) Io.Writer.Error!u8 {
    if (env.get("POSIXLY_CORRECT") != null or env.get("_POSIX2_VERSION") != null) return fallback;
    const opts = Options.parseArgs(name, args, input != null) orelse return fallback;
    if (opts.command == .sort and !bytewise(env)) return fallback;
    const data = input orelse @import("text.zig").readOne(arena, io, args[args.len - 1]) orelse return fallback;
    const lines = prepare(arena, opts, data) catch return fallback;
    try opts.emit(lines, out);
    return 0;
}

/// Only a fixed pipeline buffer may be rolled back for a Bash retry.
pub fn stage(arena: mem.Allocator, io: Io, env: *const Env, name: []const u8, args: []const []const u8, input: ?[]const u8, out: *Io.Writer) u8 {
    const start = out.end;
    return execute(arena, io, env, name, args, input, out) catch {
        out.end = start;
        return fallback;
    };
}

pub fn run(arena: mem.Allocator, io: Io, env: *const Env, name: []const u8, args: []const []const u8) u8 {
    var buf: [4096]u8 = undefined;
    var writer = Io.File.stdout().writerStreaming(io, &buf);
    return execute(arena, io, env, name, args, null, &writer.interface) catch {
        const reason: []const u8 = switch (writer.err orelse error.InputOutput) {
            error.BrokenPipe => return 141,
            error.NoSpaceLeft => "No space left on device",
            else => "Input/output error",
        };
        std.debug.print("{s}: write error: {s}\n", .{ name, reason });
        return if (mem.eql(u8, name, "sort")) 2 else 1;
    };
}

const testing = std.testing;

fn expectOutput(name: []const u8, args: []const []const u8, data: []const u8, expected: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const opts = Options.parse(name, args) orelse return error.InvalidOptions;
    const lines = try prepare(arena.allocator(), opts, data);
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try opts.emit(lines, &out.writer);
    try testing.expectEqualStrings(expected, out.written());
}

test "sort byte order, reverse and duplicate removal" {
    try expectOutput("sort", &.{"f"}, "", "");
    try expectOutput("sort", &.{"f"}, "b\n\n\xff\na\x00\na\na", "\na\na\na\x00\nb\n\xff\n");
    try expectOutput("sort", &.{ "-ru", "--", "-f" }, "b\na\nb\n\n", "b\na\n\n");
}

test "uniq operates only on consecutive lines" {
    const data = "a\na\n\na\nx\nx";
    try expectOutput("uniq", &.{"f"}, data, "a\n\na\nx\n");
    try expectOutput("uniq", &.{ "-cd", "f" }, data, "      2 a\n      2 x\n");
    try expectOutput("uniq", &.{ "-u", "f" }, data, "\na\n");
}

test "cut preserves undelimited lines and emits empty or missing fields" {
    try expectOutput("cut", &.{ "-d", ":", "-f2", "f" }, "a:b:c\na::b\nplain\na:", "b\n\nplain\n\n");
    try expectOutput("cut", &.{ "-f", "3", "-d,", "f" }, ",x\n,,z\n", "\nz\n");
    try expectOutput("cut", &.{ "-f1", "f" }, "x\ty\n\n", "x\n\n");
}

test "decline uncertain options, operands and collation before reading" {
    var env = Env.init(testing.allocator);
    defer env.deinit();
    try testing.expect(bytewise(&env));
    try env.put("LANG", "fr_FR.UTF-8");
    try env.put("LC_ALL", "");
    try testing.expect(!bytewise(&env));
    try testing.expectEqual(fallback, run(testing.allocator, testing.io, &env, "sort", &.{"f"}));
    try env.put("LC_COLLATE", "POSIX");
    try testing.expect(bytewise(&env));
    try testing.expect(Options.parse("sort", &.{ "-n", "f" }) == null);
    try testing.expect(Options.parse("uniq", &.{ "in", "out" }) == null);
    try testing.expect(Options.parse("uniq", &.{"-"}) == null);
    try testing.expect(Options.parse("cut", &.{ "-d::", "-f1", "f" }) == null);
    try testing.expect(Options.parse("cut", &.{ "-f0", "f" }) == null);
    try testing.expect(Options.parse("cut", &.{ "-f1,2", "f" }) == null);
}

test "line stages accept files or stdin but never both" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var env = Env.init(a);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "f", .data = "b:2\na:1\nb:2" });
    const path = try tmp.dir.realPathFileAlloc(io, "f", a);
    var buf: [32]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    try testing.expectEqual(0, stage(a, io, &env, "sort", &.{path}, null, &out));
    try testing.expectEqualStrings("a:1\nb:2\nb:2\n", out.buffered());
    var dest: [16]u8 = undefined;
    var next = Io.Writer.fixed(&dest);
    try testing.expectEqual(0, stage(a, io, &env, "uniq", &.{"-d"}, out.buffered(), &next));
    try testing.expectEqualStrings("b:2\n", next.buffered());
    out.end = 0;
    try testing.expectEqual(0, stage(a, io, &env, "cut", &.{ "-d", ":", "-f2" }, next.buffered(), &out));
    try testing.expectEqualStrings("2\n", out.buffered());
    next.end = 0;
    try testing.expectEqual(0, @import("text.zig").stage(a, io, &env, "head", &.{ "-1", path }, null, &next));
    try testing.expectEqual(0, stage(a, io, &env, "sort", &.{"-u"}, "b\na\nb", &next));
    try testing.expectEqual(fallback, stage(a, io, &env, "uniq", &.{path}, "", &next));
    try testing.expectEqual(fallback, stage(a, io, &env, "sort", &.{ "--", path }, "", &next));
    try testing.expectEqual(fallback, stage(a, io, &env, "cut", &.{"-f"}, "", &next));
    try testing.expectEqual(fallback, stage(a, io, &env, "uniq", &.{"-c"}, "a", &next));
    try env.put("LC_ALL", "fr_FR.UTF-8");
    try testing.expectEqual(fallback, stage(a, io, &env, "sort", &.{}, "a", &next));
    try testing.expectEqualStrings("b:2\na\nb\n", next.buffered());
}
