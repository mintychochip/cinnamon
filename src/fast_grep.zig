//! A small-file fast path for ordinary Bash grep, not the bounded m.grep tool.
//! Decline before writing anything so Bash can run the original command verbatim.
const std = @import("std");
const Io = std.Io;
const mem = std.mem;

const fallback = 125;
const max_size = 128 * 1024;

const Search = struct {
    pattern: []const u8,
    path: []const u8,
    numbered: bool,
    before: usize,
    after: usize,
    context: bool,
    quiet: bool,
    counting: bool,
    /// `-l` when true, `-L` when false; the last of the two wins.
    listing: ?bool,
    ignore_case: bool,
    invert: bool,
    anchor_start: bool,
    anchor_end: bool,

    fn parse(args: []const []const u8) ?Search {
        var numbered = false;
        var fixed = false;
        var quiet = false;
        var counting = false;
        var listing: ?bool = null;
        var ignore_case = false;
        var invert = false;
        var before: ?usize = null;
        var after: ?usize = null;
        var both: ?usize = null;
        var pattern: ?[]const u8 = null;
        var path: ?[]const u8 = null;
        var options = true;
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (options and arg.len > 1 and arg[0] == '-') {
                if (mem.eql(u8, arg, "--")) {
                    options = false;
                    continue;
                }
                for (arg[1..], 2..) |flag, next| switch (flag) {
                    'n' => numbered = true,
                    'F' => fixed = true,
                    'q' => quiet = true,
                    'c' => counting = true,
                    'l' => listing = true,
                    'L' => listing = false,
                    'i' => ignore_case = true,
                    'v' => invert = true,
                    'A', 'B', 'C' => {
                        const digits = if (next < arg.len) arg[next..] else blk: {
                            i += 1;
                            if (i == args.len) return null;
                            break :blk args[i];
                        };
                        if (mem.findNone(u8, digits, "0123456789") != null) return null;
                        const count = std.fmt.parseUnsigned(usize, digits, 10) catch return null;
                        if (count > max_size) return null;
                        switch (flag) {
                            'A' => after = count,
                            'B' => before = count,
                            else => both = count,
                        }
                        break;
                    },
                    else => return null,
                };
            } else if (pattern == null) {
                pattern = arg;
            } else if (path == null) {
                path = arg;
            } else return null;
        }
        var needle = pattern orelse return null;
        const file = path orelse return null;
        if (mem.eql(u8, file, "-") or mem.findScalar(u8, needle, '\n') != null) return null;
        var anchor_start = false;
        var anchor_end = false;
        if (!fixed) {
            if (mem.startsWith(u8, needle, "^")) {
                anchor_start = true;
                needle = needle[1..];
            }
            if (needle.len > 0 and needle[needle.len - 1] == '$') {
                anchor_end = true;
                needle = needle[0 .. needle.len - 1];
            }
            if ((anchor_start or anchor_end) and needle.len == 0) return null;
            if (mem.findAny(u8, needle, "^$.*[\\") != null) return null;
        }
        if (!std.unicode.utf8ValidateSlice(needle)) return null;
        return .{
            .pattern = needle,
            .path = file,
            .numbered = numbered,
            .before = before orelse both orelse 0,
            .after = after orelse both orelse 0,
            .context = before != null or after != null or both != null,
            .quiet = quiet,
            .counting = counting,
            .listing = listing,
            .ignore_case = ignore_case,
            .invert = invert,
            .anchor_start = anchor_start,
            .anchor_end = anchor_end,
        };
    }

    fn emit(s: Search, out: *Io.Writer, number: usize, line: []const u8, match: bool) !void {
        if (s.numbered) {
            var prefix: [24]u8 = undefined;
            const n = std.fmt.printInt(&prefix, number, 10, .lower, .{});
            prefix[n] = if (match) ':' else '-';
            try out.writeAll(prefix[0 .. n + 1]);
        }
        try out.writeAll(line);
        try out.writeByte('\n');
    }

    fn matchesAt(s: Search, bytes: []const u8, i: usize) bool {
        if (s.anchor_start and i > 0 and bytes[i - 1] != '\n') return false;
        if (s.anchor_end and i + s.pattern.len < bytes.len and bytes[i + s.pattern.len] != '\n') return false;
        const slice = bytes[i..][0..s.pattern.len];
        if (!s.ignore_case) return mem.eql(u8, slice, s.pattern);
        for (slice, s.pattern) |a, b| if (std.ascii.toLower(a) != std.ascii.toLower(b)) return false;
        return true;
    }

    /// Vectorized first/last-byte search, the shape glibc's memmem uses. A
    /// skip table looks cleverer and measured 10-25x slower on source text.
    fn find(s: Search, bytes: []const u8, from: usize) ?usize {
        if (s.pattern.len > bytes.len or from > bytes.len - s.pattern.len) return null;
        var i = from;
        const limit = bytes.len - s.pattern.len;
        if (s.pattern.len == 1 and !s.ignore_case and !s.anchor_start and !s.anchor_end)
            return mem.findScalarPos(u8, bytes, from, s.pattern[0]);
        if (s.pattern.len >= 2) if (comptime std.simd.suggestVectorLength(u8)) |n| {
            const Block = @Vector(n, u8);
            // Setting bit 5 folds case and a few punctuation pairs besides.
            // Extra candidates are fine; matchesAt verifies each one exactly.
            const first_c = if (s.ignore_case) s.pattern[0] | 32 else s.pattern[0];
            const last_c = if (s.ignore_case) s.pattern[s.pattern.len - 1] | 32 else s.pattern[s.pattern.len - 1];
            const first: Block = @splat(first_c);
            const last: Block = @splat(last_c);
            while (i + n <= limit + 1) {
                var a: Block = bytes[i..][0..n].*;
                var b: Block = bytes[i + s.pattern.len - 1 ..][0..n].*;
                if (s.ignore_case) {
                    a |= @splat(32);
                    b |= @splat(32);
                }
                var mask: @Int(.unsigned, n) = @bitCast((a == first) & (b == last));
                while (mask != 0) {
                    const bit = @ctz(mask);
                    if (s.matchesAt(bytes, i + bit)) return i + bit;
                    mask &= mask - 1;
                }
                i += n;
            }
        };
        while (i <= limit) : (i += 1) if (s.matchesAt(bytes, i)) return i;
        return null;
    }

    /// Matched line numbers, found by searching the whole input once. The
    /// line walk below then only splits lines; it never searches one.
    const Matches = struct {
        s: Search,
        bytes: []const u8,
        pos: usize = 0,
        line: usize = 1,
        line_pos: usize = 0,
        found: usize = 0,

        fn next(m: *Matches) ?usize {
            const at = m.s.find(m.bytes, m.pos) orelse return null;
            m.found = at;
            m.line += mem.countScalar(u8, m.bytes[m.line_pos..at], '\n');
            const result = m.line;
            if (mem.findScalarPos(u8, m.bytes, at, '\n')) |nl| {
                m.pos = nl + 1;
                m.line += 1;
                m.line_pos = m.pos;
            } else m.pos = m.bytes.len;
            return result;
        }
    };

    fn scan(s: Search, bytes: []const u8, out: *Io.Writer) !u8 {
        if (s.quiet or s.counting or s.listing != null) {
            var total: usize = 0;
            if (bytes.len > 0) {
                if (s.pattern.len == 0) {
                    total = mem.countScalar(u8, bytes, '\n') + @intFromBool(bytes[bytes.len - 1] != '\n');
                } else {
                    var found: Matches = .{ .s = s, .bytes = bytes };
                    while (found.next()) |_| {
                        total += 1;
                        if (!s.invert and (s.quiet or s.listing != null)) break;
                    }
                }
                if (s.invert) total = mem.countScalar(u8, bytes, '\n') + @intFromBool(bytes[bytes.len - 1] != '\n') - total;
            }
            if (s.quiet) return if (total > 0) 0 else 1;
            if (s.listing) |want_match| {
                if ((total > 0) == want_match) {
                    try out.writeAll(s.path);
                    try out.writeByte('\n');
                    try out.flush();
                }
                return if (total > 0) 0 else 1;
            }
            var prefix: [24]u8 = undefined;
            const n = std.fmt.printInt(&prefix, total, 10, .lower, .{});
            prefix[n] = '\n';
            try out.writeAll(prefix[0 .. n + 1]);
            try out.flush();
            return if (total > 0) 0 else 1;
        }
        if (bytes.len == 0) return 1;
        var matches: Matches = .{ .s = s, .bytes = bytes };
        // A miss shouldn't pay to split every line.
        var wanted: ?usize = if (s.pattern.len == 0) null else matches.next();
        if (s.pattern.len > 0 and wanted == null and !s.invert) return 1;
        if (s.pattern.len > 0 and !s.invert and s.before == 0 and s.after == 0) {
            // Without context there's no reason to split lines nobody asked for.
            var previous: usize = 0;
            while (wanted) |number| {
                if (s.context and previous != 0 and number > previous + 1) try out.writeAll("--\n");
                const at = matches.found;
                const start = if (mem.findScalarLast(u8, bytes[0..at], '\n')) |nl| nl + 1 else 0;
                const end = mem.findScalarPos(u8, bytes, at, '\n') orelse bytes.len;
                try s.emit(out, number, bytes[start..end], true);
                previous = number;
                wanted = matches.next();
            }
            try out.flush();
            return 0;
        }
        const text = if (bytes[bytes.len - 1] == '\n') bytes[0 .. bytes.len - 1] else bytes;
        var lines = mem.splitScalar(u8, text, '\n');
        var number: usize = 0;
        var last: usize = 0;
        var remaining: usize = 0;
        // Keep a cursor into the input, not a copy of the preceding lines.
        var pending = lines;
        var first: usize = 1;
        while (lines.next()) |line| {
            number += 1;
            const found = s.pattern.len == 0 or wanted == number;
            if (found and s.pattern.len > 0) wanted = matches.next();
            const match = found != s.invert;
            if (!match and remaining == 0) {
                if (number - first >= s.before) {
                    _ = pending.next();
                    first += 1;
                }
                continue;
            }
            if (s.context and last != 0 and first > last + 1) try out.writeAll("--\n");
            while (first < number) : (first += 1) try s.emit(out, first, pending.next().?, false);
            try s.emit(out, number, line, match);
            remaining = if (match) s.after else remaining - 1;
            last = number;
            first = number + 1;
            pending = lines;
        }
        try out.flush();
        return if (last == 0) 1 else 0;
    }
};

/// Source text is almost always plain ASCII, and one vector pass proves it
/// far cheaper than UTF-8 validation plus a separate NUL scan.
fn plainAscii(bytes: []const u8) bool {
    var i: usize = 0;
    if (comptime std.simd.suggestVectorLength(u8)) |n| {
        const Block = @Vector(n, u8);
        while (i + n <= bytes.len) : (i += n) {
            const block: Block = bytes[i..][0..n].*;
            if (@reduce(.Or, (block == @as(Block, @splat(0))) | (block >= @as(Block, @splat(128))))) return false;
        }
    }
    for (bytes[i..]) |c| if (c == 0 or c >= 128) return false;
    return true;
}

pub fn run(io: Io, env: *const std.process.Environ.Map, args: []const []const u8) u8 {
    const search = Search.parse(args) orelse return fallback;
    if (env.get("POSIXLY_CORRECT") != null) return fallback;
    const locale = env.get("LC_ALL") orelse env.get("LC_CTYPE") orelse env.get("LANG") orelse "C";
    const utf8 = mem.endsWith(u8, locale, ".UTF-8") or mem.endsWith(u8, locale, ".utf8");
    if (!mem.eql(u8, locale, "C") and !utf8) return fallback;
    // Decline before touching the file when the pattern alone settles it.
    // Turkish and Azerbaijani locales don't even fold ASCII i to I.
    if (search.ignore_case and utf8) {
        for (search.pattern) |c| if (c >= 128) return fallback;
        if (mem.startsWith(u8, locale, "tr_") or mem.startsWith(u8, locale, "az_"))
            if (mem.findAny(u8, search.pattern, "iI") != null) return fallback;
    }

    const cwd = Io.Dir.cwd();
    // Don't open a FIFO, even briefly: the writer might have only one reader.
    const stat = cwd.statFile(io, search.path, .{}) catch return fallback;
    if (stat.kind != .file or stat.size > max_size) return fallback;
    const stdout = Io.File.stdout();
    const dest = stdout.stat(io) catch return fallback;
    if (dest.kind == .file and dest.inode == stat.inode) return fallback;
    const file = cwd.openFile(io, search.path, .{}) catch return fallback;
    defer file.close(io);
    var buf: [max_size + 1]u8 = undefined;
    const n = file.readPositionalAll(io, buf[0 .. stat.size + 1], 0) catch return fallback;
    const bytes = buf[0..n];
    if (n != stat.size) return fallback;
    // GNU grep calls invalid UTF-8 binary only in a UTF-8 locale; in C it's bytes.
    if (!plainAscii(bytes)) {
        if (mem.findScalar(u8, bytes, 0) != null or (utf8 and !std.unicode.utf8ValidateSlice(bytes))) return fallback;
        // Scanning every codepoint against GNU grep found exactly three that
        // fold to ASCII: dotted and dotless i, and long s. An em dash or an
        // accent can't match an ASCII pattern, so it shouldn't cost a fallback.
        if (search.ignore_case and utf8) {
            if (mem.findAny(u8, search.pattern, "iI") != null and
                (mem.find(u8, bytes, "\xc4\xb0") != null or mem.find(u8, bytes, "\xc4\xb1") != null)) return fallback;
            if (mem.findAny(u8, search.pattern, "sS") != null and mem.find(u8, bytes, "\xc5\xbf") != null) return fallback;
        }
    }

    var output_buf: [16 * 1024]u8 = undefined;
    var writer = stdout.writerStreaming(io, &output_buf);
    return search.scan(bytes, &writer.interface) catch {
        const reason: []const u8 = if (writer.err) |e| blk: {
            if (e == error.BrokenPipe) return 141;
            break :blk switch (e) {
                error.NoSpaceLeft => "No space left on device",
                error.FileTooBig => "File too large",
                error.DiskQuota => "Disk quota exceeded",
                error.AccessDenied, error.PermissionDenied => "Permission denied",
                error.NotOpenForWriting => "Bad file descriptor",
                else => "Input/output error",
            };
        } else "Input/output error";
        std.debug.print("grep: write error: {s}\n", .{reason});
        return 2;
    };
}

const testing = std.testing;

test "literal grep keeps context, separators and the last unterminated line" {
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const search = Search.parse(&.{ "-n", "scrollIntoView", "-B", "1", "-A1", "CommunityGlobe.tsx" }).?;
    try testing.expectEqual(@as(u8, 0), try search.scan(
        "one\nscrollIntoView()\ntwo\nthree\nfour\nscrollIntoView()",
        &out.writer,
    ));
    try testing.expectEqualStrings(
        "1-one\n2:scrollIntoView()\n3-two\n--\n5-four\n6:scrollIntoView()\n",
        out.written(),
    );
}

test "overlapping context isn't printed twice and a miss returns one" {
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const search = Search.parse(&.{ "-C2", "hit", "f" }).?;
    try testing.expectEqual(@as(u8, 0), try search.scan("a\nhit\nb\nc\nhit\nd\n", &out.writer));
    try testing.expectEqualStrings("a\nhit\nb\nc\nhit\nd\n", out.written());

    out.clearRetainingCapacity();
    try testing.expectEqual(@as(u8, 1), try search.scan("a\nb\n", &out.writer));
    try testing.expectEqualStrings("", out.written());
}

test "grep declines syntax and inputs it couldn't reproduce before output" {
    try testing.expect(Search.parse(&.{ "^-", "f" }) != null);
    try testing.expect(Search.parse(&.{ "^$", "f" }) == null);
    try testing.expect(Search.parse(&.{ "a.c", "f" }) == null);
    try testing.expect(Search.parse(&.{"^-"}) == null);
    try testing.expect(Search.parse(&.{ "-r", "hit", "." }) == null);
    try testing.expect(Search.parse(&.{ "hit", "a", "b" }) == null);
    try testing.expect(Search.parse(&.{ "hit", "-" }) == null);
    try testing.expect(Search.parse(&.{ "-A", "many", "hit", "f" }) == null);
    try testing.expect(Search.parse(&.{ "-Fn", "a.b", "f" }) != null);
    try testing.expect(Search.parse(&.{ "--", "-n", "f" }) != null);
}
