//! Bounded regular-file shell commands. Only preflight may request a retry in Bash.
const std = @import("std");
const mem = std.mem;
const Io = std.Io;
const fallback = 125;
const max_bytes = 128 * 1024;
const max_counted_bytes = 64 * 1024 * 1024;
const Command = enum { cat, head, tail, wc, sed };

const Sed = struct {
    ranges: [32]Range = undefined,
    len: usize = 0,

    const Range = struct { first: u32, last: u32 };

    fn number(s: []const u8) ?u32 {
        const digits = mem.trim(u8, s, " \t");
        if (mem.findNone(u8, digits, "0123456789") != null) return null;
        const n = std.fmt.parseUnsigned(u32, digits, 10) catch return null;
        return if (n == 0) null else n;
    }

    fn parse(script: []const u8) ?Sed {
        var sed: Sed = .{};
        var commands = mem.splitScalar(u8, script, ';');
        while (commands.next()) |raw| {
            const cmd = mem.trim(u8, raw, " \t");
            if (cmd.len == 0) continue;
            if (sed.len == sed.ranges.len or cmd[cmd.len - 1] != 'p') return null;
            const addr = mem.trimEnd(u8, cmd[0 .. cmd.len - 1], " \t");
            // Zero is reserved for the last line ($p).
            sed.ranges[sed.len] = if (mem.eql(u8, addr, "$"))
                .{ .first = 0, .last = 0 }
            else if (mem.findScalar(u8, addr, ',')) |comma| blk: {
                const first = number(addr[0..comma]) orelse return null;
                const end = mem.trim(u8, addr[comma + 1 ..], " \t");
                const last = if (mem.eql(u8, end, "$")) std.math.maxInt(u32) else number(end) orelse return null;
                break :blk .{ .first = first, .last = @max(first, last) };
            } else blk: {
                const n = number(addr) orelse return null;
                break :blk .{ .first = n, .last = n };
            };
            sed.len += 1;
        }
        return if (sed.len == 0) null else sed;
    }

    // Only finite numeric addresses can be satisfied by a prefix. A `$`
    // address must see the real EOF, never the end of a partial window.
    fn lastLine(sed: *const Sed) ?usize {
        var last: usize = 0;
        for (sed.ranges[0..sed.len]) |r| {
            if (r.first == 0 or r.last == std.math.maxInt(u32)) return null;
            last = @max(last, r.last);
        }
        return last;
    }

    fn print(sed: *const Sed, data: []const u8, out: *Io.Writer) !void {
        var start: usize = 0;
        var line: usize = 1;
        const last = sed.lastLine() orelse std.math.maxInt(usize);
        while (start < data.len and line <= last) : (line += 1) {
            const nl = mem.findScalarPos(u8, data, start, '\n');
            const end = if (nl) |i| i + 1 else data.len;
            var printed = false;
            for (sed.ranges[0..sed.len]) |r| {
                const matches = if (r.first == 0) end == data.len else line >= r.first and line <= r.last;
                if (!matches) continue;
                // GNU sed separates repeated prints of an unterminated line.
                if (printed and nl == null) try out.writeByte('\n');
                try out.writeAll(data[start..end]);
                printed = true;
            }
            start = end;
        }
    }
};

const Options = struct {
    command: Command,
    paths: []const []const u8,
    count: usize = 10,
    bytes: bool = false,
    from_start: bool = false,
    lines: bool = false,
    words: bool = false,
    sed: Sed = .{},

    fn parse(name: []const u8, args: []const []const u8) ?Options {
        return parseArgs(name, args, false);
    }

    fn parseArgs(name: []const u8, args: []const []const u8, stdin: bool) ?Options {
        const command = std.meta.stringToEnum(Command, name) orelse return null;
        var opts: Options = .{ .command = command, .paths = args };
        const operands: usize = @intFromBool(!stdin);
        if (command == .sed) {
            if (args.len != 2 + operands or !mem.eql(u8, args[0], "-n")) return null;
            opts.sed = Sed.parse(args[1]) orelse return null;
            opts.count = opts.sed.lastLine() orelse 0;
            opts.paths = args[2..];
        }
        var saw_count = false;
        var end_options = false;
        while (opts.paths.len != 0) {
            const arg = opts.paths[0];
            if (!mem.startsWith(u8, arg, "-")) break;
            opts.paths = opts.paths[1..];
            if (mem.eql(u8, arg, "--")) {
                end_options = true;
                break;
            }
            if (arg.len < 2) return null;
            switch (command) {
                .cat, .sed => return null,
                .wc => for (arg[1..]) |flag| switch (flag) {
                    'c' => opts.bytes = true,
                    'l' => opts.lines = true,
                    'w' => opts.words = true,
                    else => return null,
                },
                .head, .tail => {
                    if (saw_count) return null;
                    saw_count = true;
                    var digits = arg[1..];
                    if (std.ascii.isDigit(arg[1])) {
                        // Obsolete -NUMBER syntax is position-sensitive.
                        if (args.len != 1 + operands) return null;
                    } else {
                        if (arg[1] != 'n' and arg[1] != 'c') return null;
                        opts.bytes = arg[1] == 'c';
                        digits = arg[2..];
                        if (digits.len == 0) {
                            if (opts.paths.len == 0) return null;
                            digits = opts.paths[0];
                            opts.paths = opts.paths[1..];
                        }
                        if (mem.startsWith(u8, digits, "+")) {
                            opts.from_start = command == .tail;
                            digits = digits[1..];
                        }
                    }
                    if (mem.findNone(u8, digits, "0123456789") != null) return null;
                    opts.count = std.fmt.parseUnsigned(usize, digits, 10) catch return null;
                    if (opts.count > max_bytes) return null;
                },
            }
        }
        if (stdin) {
            if (opts.paths.len != 0) return null;
            // Piped wc uses different padding for multiple counters.
            if (command == .wc and (!opts.lines or opts.words or opts.bytes)) return null;
            return opts;
        }
        if (opts.paths.len == 0 or opts.paths.len > 32) return null;
        if (command != .cat and opts.paths.len != 1) return null;
        for (opts.paths) |path| {
            if (path.len == 0 or mem.eql(u8, path, "-") or (!end_options and path[0] == '-')) return null;
            if (command == .wc and mem.findScalar(u8, path, '\n') != null) return null;
        }
        if (command == .wc and !opts.lines and !opts.words and !opts.bytes) {
            opts.lines = true;
            opts.words = true;
            opts.bytes = true;
        }
        return opts;
    }

    fn select(opts: Options, data: []const u8) []const u8 {
        const n = opts.count;
        if (opts.command == .head or opts.from_start) {
            const units = if (opts.from_start) n -| 1 else n;
            var end: usize = 0;
            if (opts.bytes) {
                end = @min(units, data.len);
            } else {
                for (0..units) |_| {
                    const nl = mem.findScalarPos(u8, data, end, '\n') orelse {
                        end = data.len;
                        break;
                    };
                    end = nl + 1;
                }
            }
            return if (opts.from_start) data[end..] else data[0..end];
        }
        if (opts.bytes) return data[data.len -| n..];
        if (n == 0) return "";
        // A final newline terminates a line; it doesn't start an empty one.
        var end = data.len - @as(usize, @intFromBool(mem.endsWith(u8, data, "\n")));
        for (0..n) |_| end = mem.findScalarLast(u8, data[0..end], '\n') orelse return data;
        return data[end + 1 ..];
    }

    fn emit(opts: Options, data: []const u8, out: *Io.Writer) !void {
        switch (opts.command) {
            .cat => try out.writeAll(data),
            .head, .tail => try out.writeAll(opts.select(data)),
            .wc => try opts.writeCounts(data, out),
            .sed => try opts.sed.print(data, out),
        }
        try out.flush();
    }

    fn writeCounts(opts: Options, data: []const u8, out: *Io.Writer) !void {
        var words: usize = 0;
        if (opts.words) {
            var inside = false;
            for (data) |byte| {
                const space = std.ascii.isWhitespace(byte);
                if (!space and !inside) words += 1;
                inside = !space;
            }
        }
        const lines = if (opts.lines) mem.countScalar(u8, data, '\n') else 0;
        // GNU wc pads multiple columns to the decimal width of the file size.
        const multiple = (opts.lines and opts.words) or (opts.bytes and (opts.words or opts.lines));
        const width = if (multiple) std.fmt.count("{d}", .{data.len}) else 0;
        var sep: []const u8 = "";
        for ([_]bool{ opts.lines, opts.words, opts.bytes }, [_]usize{ lines, words, data.len }) |enabled, value| {
            if (!enabled) continue;
            try out.print("{s}{d:>[2]}", .{ sep, value, width });
            sep = " ";
        }
        if (opts.paths.len != 0) try out.print(" {s}", .{opts.paths[0]});
        try out.writeByte('\n');
    }
};

/// Only a line-based head consuming stdin can bound the preceding grep.
pub fn headLines(argv: []const []const u8) ?usize {
    if (!mem.eql(u8, argv[0], "head")) return null;
    const opts = Options.parseArgs("head", argv[1..], true) orelse return null;
    return if (opts.bytes or opts.count == 0) null else opts.count;
}

// Grow the window in place from the requested edge. A partial suffix needs
// a delimiter *before* its first line, even if the last line is unterminated.
fn window(arena: mem.Allocator, io: Io, file: Io.File, size: u64, opts: Options) ?[]const u8 {
    const tail = opts.command == .tail;
    const limit: usize = @intCast(@min(size, if (opts.bytes or opts.count == 0) opts.count else max_bytes));
    const buf = arena.alloc(u8, limit + 1) catch return null;
    var len: usize = 0;
    var lines: usize = 0;
    while (true) {
        const next = if (opts.bytes) limit else @min(limit, @max(4096, len * 2));
        const start = if (tail) limit - next else len;
        const chunk = buf[start..][0 .. next - len];
        const offset = if (tail) size - next else len;
        // Probe one extra byte at expected EOF, including for empty files.
        const eof = offset + chunk.len == size;
        const probe = buf[start..][0 .. chunk.len + @as(usize, @intFromBool(eof))];
        if ((file.readPositionalAll(io, probe, offset) catch return null) != chunk.len) return null;
        len = next;
        const data = if (tail) buf[limit - len .. limit] else buf[0..len];
        if (len == size) break;
        if (opts.bytes or opts.count == 0) break;
        lines += mem.countScalar(u8, chunk, '\n');
        const trailing = tail and mem.endsWith(u8, data, "\n");
        if (lines >= opts.count + @as(usize, @intFromBool(trailing))) break;
        if (len == limit) return null;
    }
    if ((file.stat(io) catch return null).size != size) return null;
    return if (tail) buf[limit - len .. limit] else buf[0..len];
}

const Source = struct { file: Io.File, size: u64 };

fn openSource(io: Io, dir: Io.Dir, path: []const u8, dest: Io.File.Stat, limit: u64) ?Source {
    // Reject FIFOs before open, then check the actual descriptor (including
    // aliases of stdout). Both buffered and streaming operations use this.
    const before = dir.statFile(io, path, .{}) catch return null;
    if (before.kind != .file or before.size > limit) return null;
    const file = dir.openFile(io, path, .{}) catch return null;
    const stat = file.stat(io) catch {
        file.close(io);
        return null;
    };
    if (stat.kind != .file or stat.size != before.size or stat.inode != before.inode or
        (dest.kind == .file and dest.inode == stat.inode))
    {
        file.close(io);
        return null;
    }
    return .{ .file = file, .size = stat.size };
}

// wc -l counts newline bytes, not logical lines. Dropping N leading lines
// therefore only subtracts up to N newlines, even without a final LF.
fn newlines(io: Io, path: []const u8) ?usize {
    const dest = Io.File.stdout().stat(io) catch return null;
    const source = openSource(io, .cwd(), path, dest, max_counted_bytes) orelse return null;
    defer source.file.close(io);
    var buf: [32 * 1024]u8 = undefined;
    var count: usize = 0;
    var offset: usize = 0;
    while (true) {
        const n = source.file.readPositionalAll(io, &buf, offset) catch return null;
        offset += n;
        if (offset > source.size) return null;
        count += mem.countScalar(u8, buf[0..n], '\n');
        if (n < buf.len) return if (offset == source.size) count else null;
    }
}

pub fn countPipeline(io: Io, source: []const []const u8, sink: []const []const u8, out: *Io.Writer) ?u8 {
    if (sink.len != 2 or !mem.eql(u8, sink[0], "wc") or !mem.eql(u8, sink[1], "-l")) return null;
    if (!mem.eql(u8, source[0], "cat") and !mem.eql(u8, source[0], "tail")) return null;
    const opts = Options.parse(source[0], source[1..]) orelse return null;
    if (opts.paths.len != 1 or (opts.command == .tail and (!opts.from_start or opts.bytes))) return null;
    const skip = if (opts.from_start) opts.count -| 1 else 0;
    const total = newlines(io, opts.paths[0]) orelse return fallback;
    out.print("{d}\n", .{total -| skip}) catch return fallback;
    return 0;
}

fn load(arena: mem.Allocator, io: Io, dir: Io.Dir, opts: Options, dest: Io.File.Stat) ?[]const u8 {
    var data: std.ArrayList(u8) = .empty;
    for (opts.paths) |path| {
        const bounded = switch (opts.command) {
            .head => true,
            .tail => !opts.from_start,
            .sed => opts.count != 0,
            else => false,
        };
        const source = openSource(io, dir, path, dest, if (bounded) std.math.maxInt(u64) else max_bytes - data.items.len) orelse return null;
        const file = source.file;
        defer file.close(io);
        if (bounded) return window(arena, io, file, source.size, opts);
        const buf = data.addManyAsSlice(arena, @as(usize, @intCast(source.size)) + 1) catch return null;
        const n = file.readPositionalAll(io, buf, 0) catch return null;
        if (n != source.size) return null;
        data.items.len -= 1;
    }
    // Word boundaries for non-ASCII text depend on the active locale.
    if (opts.words) for (data.items) |byte| {
        if (byte >= 128) return null;
    };
    return data.items;
}

pub fn readOne(arena: mem.Allocator, io: Io, path: []const u8) ?[]const u8 {
    const dest = Io.File.stdout().stat(io) catch return null;
    return load(arena, io, .cwd(), .{ .command = .cat, .paths = &.{path} }, dest);
}

fn execute(arena: mem.Allocator, io: Io, env: *const std.process.Environ.Map, name: []const u8, args: []const []const u8, input: ?[]const u8, out: *Io.Writer) Io.Writer.Error!u8 {
    if (env.get("POSIXLY_CORRECT") != null or env.get("_POSIX2_VERSION") != null) return fallback;
    const opts = Options.parseArgs(name, args, input != null) orelse return fallback;
    if (input == null and opts.command == .wc and opts.lines and !opts.words and !opts.bytes) {
        const total = newlines(io, opts.paths[0]) orelse return fallback;
        try out.print("{d} {s}\n", .{ total, opts.paths[0] });
        try out.flush();
        return 0;
    }
    const data = input orelse blk: {
        const dest = Io.File.stdout().stat(io) catch return fallback;
        break :blk load(arena, io, .cwd(), opts, dest) orelse return fallback;
    };
    try opts.emit(data, out);
    return 0;
}

/// Only a fixed pipeline buffer may be rolled back for a Bash retry.
pub fn stage(arena: mem.Allocator, io: Io, env: *const std.process.Environ.Map, name: []const u8, args: []const []const u8, input: ?[]const u8, out: *Io.Writer) u8 {
    const start = out.end;
    return execute(arena, io, env, name, args, input, out) catch {
        out.end = start;
        return fallback;
    };
}

pub fn run(arena: mem.Allocator, io: Io, env: *const std.process.Environ.Map, name: []const u8, args: []const []const u8) u8 {
    var buf: [4096]u8 = undefined;
    var writer = Io.File.stdout().writerStreaming(io, &buf);
    return execute(arena, io, env, name, args, null, &writer.interface) catch {
        const reason: []const u8 = switch (writer.err orelse error.InputOutput) {
            error.BrokenPipe => return 141,
            error.NoSpaceLeft => "No space left on device",
            else => "Input/output error",
        };
        std.debug.print("{s}: write error: {s}\n", .{ name, reason });
        return 1;
    };
}

const testing = std.testing;

fn expectOutput(name: []const u8, args: []const []const u8, data: []const u8, expected: []const u8) !void {
    const opts = Options.parse(name, args) orelse return error.InvalidOptions;
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try opts.emit(data, &out.writer);
    try testing.expectEqualStrings(expected, out.written());
}

test "line boundaries, partial lines and binary bytes" {
    const data = "a\x00\xff\r\n\nb";
    try expectOutput("head", &.{"f"}, data, data);
    try expectOutput("head", &.{ "-1", "f" }, data, "a\x00\xff\r\n");
    try expectOutput("head", &.{ "-c", "3", "f" }, data, "a\x00\xff");
    try expectOutput("tail", &.{ "-n2", "f" }, data, "\nb");
    try expectOutput("tail", &.{ "-n", "+2", "f" }, data, "\nb");
    try expectOutput("tail", &.{ "-c+3", "f" }, data, data[2..]);
    try expectOutput("tail", &.{ "-c2", "f" }, data, "\nb");
    try expectOutput("tail", &.{ "-1", "f" }, "a\n\n", "\n");
    try expectOutput("tail", &.{ "-n0", "f" }, data, "");
    try expectOutput("tail", &.{"f"}, "", "");
}

test "sed prints in line order including overlaps and partial final lines" {
    try expectOutput("sed", &.{ "-n", "3p; 1,2p; 2,1p; $p", "f" }, "a\n\nb", "a\n\n\nb\nb");
    try expectOutput("sed", &.{ "-n", "2,$p", "f" }, "a\nb\nc\n", "b\nc\n");
    try expectOutput("sed", &.{ "-n", "$p", "f" }, "", "");
    try expectOutput("sed", &.{ "-n", "3p", "f" }, "a\nb\n", "");
}

test "sed rejects unsupported commands before printing" {
    const eight = "1p;1p;1p;1p;1p;1p;1p;1p;";
    for ([_][]const u8{ "", "p", "0p", "1,0p", "1p;2d", "1p;w f", "1,2,3p", "1p\n2p", "/x/p", "4294967296p", eight ++ eight ++ eight ++ eight ++ "1p" }) |script| {
        try testing.expect(Options.parse("sed", &.{ "-n", script, "f" }) == null);
    }
    try testing.expect(Options.parse("sed", &.{ "-ni", "1p", "f" }) == null);
    try testing.expect(Options.parse("sed", &.{ "-n", "1p", "-" }) == null);
    try testing.expect(Options.parse("sed", &.{ "-n", "1p", "f", "g" }) == null);
}

test "sed print scripts match GNU sed" {
    if (@import("platform").is_windows) return error.SkipZigTest; // Linux-only GNU sed parity test
    const io = testing.io;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const version = std.process.run(a, io, .{ .argv = &.{ "sed", "--version" } }) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    if (!mem.containsAtLeast(u8, version.stdout, 1, "GNU sed")) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dest = try tmp.dir.stat(io);
    for ([_][]const u8{ "", "a\n\nb\n", "\x00\xff\r\nb\nc" }) |data| {
        try tmp.dir.writeFile(io, .{ .sub_path = "f", .data = data });
        for ([_][]const u8{ "2p", "$p", "2,9p", "3,1p; 01 , 02 p; 2,$p; $p;" }) |script| {
            const argv = [_][]const u8{ "sed", "-n", script, "f" };
            const result = try std.process.run(a, io, .{ .argv = &argv, .cwd = .{ .dir = tmp.dir } });
            try testing.expect(result.term.success());
            const opts = Options.parse("sed", argv[1..]).?;
            try expectOutput("sed", argv[1..], load(a, io, tmp.dir, opts, dest).?, result.stdout);
        }
    }
}

test "wc GNU padding and option order" {
    try expectOutput("wc", &.{"f"}, "a b\n123456", " 1  3 10 f\n");
    try expectOutput("wc", &.{ "-cl", "f" }, "\xff\n\x00", "1 3 f\n");
    try expectOutput("wc", &.{ "-w", "--", "-f" }, "\x00\x0babc\r\n", "2 -f\n");
    try expectOutput("wc", &.{ "-l", "f" }, "a b\n123456", "1 f\n");
}

test "preflight all cat inputs, including stdout and missing files" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.writeFile(io, .{ .sub_path = "f", .data = "a\x00\xff" });
    try tmp.dir.writeFile(io, .{ .sub_path = "g", .data = "g" });
    const dest = try tmp.dir.statFile(io, "g", .{});
    const cat = Options.parse("cat", &.{ "f", "g" }).?;
    try testing.expect(load(a, io, tmp.dir, cat, dest) == null);
    const dir = try tmp.dir.stat(io);
    try testing.expectEqualStrings("a\x00\xffg", load(a, io, tmp.dir, cat, dir).?);
    try testing.expect(load(a, io, tmp.dir, Options.parse("cat", &.{ "f", "missing" }).?, dir) == null);
    try testing.expect(load(a, io, tmp.dir, Options.parse("wc", &.{"f"}).?, dir) == null);
}

test "unsupported arguments request fallback" {
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try testing.expectEqual(125, run(testing.allocator, testing.io, &env, "cat", &.{ "f", "-" }));
    try testing.expect(Options.parse("head", &.{ "-n", "-2", "f" }) == null);
    try testing.expect(Options.parse("tail", &.{ "-f", "f" }) == null);
    try testing.expect(Options.parse("wc", &.{ "-m", "f" }) == null);
}

test "head and tail read only proven windows of medium and large files" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dest = try tmp.dir.stat(io);
    const head = Options.parse("head", &.{ "-1", "f" }).?;
    const tail = Options.parse("tail", &.{ "-1", "f" }).?;
    const buf = try a.alloc(u8, 2 * max_bytes + 1);
    for ([_]usize{ 32000, buf.len }) |size| {
        const data = buf[0..size];
        @memset(data, 'x');
        @memcpy(data[0..3], "a\x00\n");
        @memcpy(data[size - 4 ..], "\nb\xff\n");
        try tmp.dir.writeFile(io, .{ .sub_path = "f", .data = data });
        for ([_]Options{ head, tail }) |opts| {
            const prefix = opts.command == .head;
            const part = load(a, io, tmp.dir, opts, dest).?;
            try testing.expect(part.len < size);
            try testing.expectEqualStrings(if (prefix) "a\x00\n" else "b\xff\n", opts.select(part));
            var bytes = opts;
            bytes.bytes = true;
            bytes.count = 2;
            try testing.expectEqualStrings(if (prefix) "a\x00" else "\xff\n", load(a, io, tmp.dir, bytes, dest).?);
            var zero = opts;
            zero.count = 0;
            try testing.expectEqual(0, load(a, io, tmp.dir, zero, dest).?.len);
        }
    }
    const alias = try tmp.dir.statFile(io, "f", .{});
    try testing.expect(load(a, io, tmp.dir, head, alias) == null);
    try testing.expect(load(a, io, tmp.dir, Options.parse("tail", &.{ "-n+2", "f" }).?, dest) == null);

    // No delimiter inside either window (final LF alone is insufficient).
    @memset(buf[0 .. buf.len - 1], 'x');
    try tmp.dir.writeFile(io, .{ .sub_path = "f", .data = buf });
    try testing.expect(load(a, io, tmp.dir, head, dest) == null);
    try testing.expect(load(a, io, tmp.dir, tail, dest) == null);

    // Grow to the cap from both ends, with an unterminated last line.
    buf[max_bytes - 1] = '\n';
    buf[buf.len - max_bytes] = '\n';
    buf[buf.len - 1] = 'z';
    try tmp.dir.writeFile(io, .{ .sub_path = "f", .data = buf });
    try testing.expectEqualStrings(buf[0..max_bytes], head.select(load(a, io, tmp.dir, head, dest).?));
    try testing.expectEqualStrings(buf[buf.len - max_bytes + 1 ..], tail.select(load(a, io, tmp.dir, tail, dest).?));
}

test "sed reads through the last numeric address but never treats a window as EOF" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dest = try tmp.dir.stat(io);
    const data = try a.alloc(u8, max_bytes + 1);
    @memset(data, '\n');
    data[4097] = 'x';
    try tmp.dir.writeFile(io, .{ .sub_path = "f", .data = data });
    const opts = Options.parse("sed", &.{ "-n", "4098p;1p", "f" }).?;
    const prefix = load(a, io, tmp.dir, opts, dest).?;
    try testing.expect(prefix.len < data.len);
    try expectOutput("sed", &.{ "-n", "4098p;1p", "f" }, prefix, "\nx\n");
    for ([_][]const u8{ "1p;$p", "3,$p", "200000p" }) |script| {
        const full = Options.parse("sed", &.{ "-n", script, "f" }).?;
        try testing.expect(load(a, io, tmp.dir, full, dest) == null);
    }
}

test "text stages filter stdin without consuming file operands" {
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    var buf: [16]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    const data = "a\nb\nc";
    const a = testing.allocator;
    const io = testing.io;
    try testing.expectEqual(0, stage(a, io, &env, "head", &.{"-1"}, data, &out));
    try testing.expectEqual(0, stage(a, io, &env, "tail", &.{ "-n", "+2" }, data, &out));
    try testing.expectEqual(0, stage(a, io, &env, "sed", &.{ "-n", "$p" }, data, &out));
    try testing.expectEqual(0, stage(a, io, &env, "wc", &.{"-l"}, data, &out));
    try testing.expectEqual(0, stage(a, io, &env, "wc", &.{"-l"}, "", &out));
    try testing.expectEqual(fallback, stage(a, io, &env, "wc", &.{"-lc"}, data, &out));
    try testing.expectEqual(fallback, stage(a, io, &env, "head", &.{ "--", "f" }, data, &out));
    try testing.expectEqual(fallback, stage(a, io, &env, "tail", &.{"-f"}, data, &out));
    try testing.expectEqual(fallback, stage(a, io, &env, "sed", &.{ "-n", "1,3p;1,3p" }, data, &out));
    try testing.expectEqualStrings("a\nb\ncc2\n0\n", out.buffered());
}

test "stream newline counts without staging large files or counting a partial line" {
    if (@import("platform").is_windows) return error.SkipZigTest; // the helpers are off there
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const data = try testing.allocator.alloc(u8, max_bytes + 1);
    defer testing.allocator.free(data);
    @memset(data, '\n');
    data[max_bytes] = 'x';
    try tmp.dir.writeFile(io, .{ .sub_path = "data", .data = data });
    const path = try tmp.dir.realPathFileAlloc(io, "data", testing.allocator);
    defer testing.allocator.free(path);
    var buf: [64]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    const wc = &.{ "wc", "-l" };
    try testing.expectEqual(0, countPipeline(io, &.{ "cat", path }, wc, &out).?);
    try testing.expectEqual(0, countPipeline(io, &.{ "tail", "-n", "+2", path }, wc, &out).?);
    try testing.expect(countPipeline(io, &.{ "tail", "-c+2", path }, wc, &out) == null);
    try testing.expect(countPipeline(io, &.{ "cat", path, path }, wc, &out) == null);
    try tmp.dir.writeFile(io, .{ .sub_path = "data", .data = "only a partial line" });
    try testing.expectEqual(0, countPipeline(io, &.{ "tail", "-n+3", path }, wc, &out).?);
    try testing.expectEqualStrings("131072\n131071\n0\n", out.buffered());
}
