//! A small-file fast path for ordinary Bash grep, not the bounded m.grep tool.
//! Decline before writing anything so Bash can run the original command verbatim.
const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const Regex = @import("regex.zig").Regex;
const tree = @import("tree.zig");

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
    head_lines: ?usize = null,
    extended: bool = false,
    recursive: bool = false,
    /// Compiled by the caller when `extended`; `pattern` is then its source.
    re: ?*Regex = null,
    /// A basic pattern run on the regex engine because it uses `.`.
    basic: bool = false,
    /// The `path:` prefix of a recursive search.
    label: ?[]const u8 = null,

    fn parse(args: []const []const u8) ?Search {
        var numbered = false;
        var fixed = false;
        var quiet = false;
        var counting = false;
        var listing: ?bool = null;
        var ignore_case = false;
        var invert = false;
        var extended = false;
        var recursive = false;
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
                    'E' => extended = true,
                    'r' => recursive = true,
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
        const basic = !fixed and !extended and mem.findScalar(u8, needle, '.') != null;
        if (recursive and (quiet or counting or invert or listing == false or
            before != null or after != null or both != null)) return null;
        if (extended or basic) {
            var re: Regex = undefined;
            var buf: [max_basic * 2]u8 = undefined;
            const source = if (basic) asExtended(needle, &buf) orelse return null else needle;
            if (fixed or !re.compile(source, ignore_case)) return null;
        } else if (!fixed) {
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
            .extended = extended or basic,
            .basic = basic,
            .recursive = recursive,
        };
    }

    const max_basic = 64;

    /// The extended spelling of a basic pattern whose only operators are `.`
    /// and anchors at the two ends.
    fn asExtended(needle: []const u8, buf: *[max_basic * 2]u8) ?[]const u8 {
        if (needle.len > max_basic) return null;
        var n: usize = 0;
        for (needle, 0..) |c, i| {
            switch (c) {
                '*', '[', '\\' => return null,
                '^' => if (i != 0) return null,
                '$' => if (i + 1 != needle.len) return null,
                '(', ')', '+', '?', '|', '{', '}' => {
                    buf[n] = '\\';
                    n += 1;
                },
                else => {},
            }
            buf[n] = c;
            n += 1;
        }
        return buf[0..n];
    }

    fn emit(s: Search, out: *Io.Writer, number: usize, line: []const u8, match: bool) !void {
        if (s.label) |label| {
            try out.writeAll(label);
            try out.writeByte(':');
        }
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
        // A regex "hit" is the start of a matching line, consuming nothing.
        if (s.re) |re| {
            var start = from;
            while (start < bytes.len) {
                const end = mem.findScalarPos(u8, bytes, start, '\n') orelse bytes.len;
                if (re.matches(bytes[start..end])) return start;
                start = end + 1;
            }
            return null;
        }
        if (s.pattern.len > bytes.len or from > bytes.len - s.pattern.len) return null;
        var i = from;
        const limit = bytes.len - s.pattern.len;
        if (s.pattern.len == 1 and !s.ignore_case and !s.anchor_start and !s.anchor_end)
            return mem.findScalarPos(u8, bytes, from, s.pattern[0]);
        if (comptime std.simd.suggestVectorLength(u8)) |n| {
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
        }
        while (i <= limit) : (i += 1) if (s.matchesAt(bytes, i)) return i;
        return null;
    }

    /// Advance past the entire matching line. Only count skipped newlines
    /// when the caller needs line numbers or context boundaries.
    const Matches = struct {
        s: Search,
        bytes: []const u8,
        pos: usize = 0,
        line: usize = 0,
        found: usize = 0,
        end: usize = 0,

        fn next(m: *Matches, numbered: bool) ?usize {
            const at = m.s.find(m.bytes, m.pos) orelse return null;
            m.found = at;
            if (numbered) m.line += 1 + mem.countScalar(u8, m.bytes[m.pos..at], '\n');
            const length = if (m.s.re == null) m.s.pattern.len else 0;
            m.end = mem.findScalarPos(u8, m.bytes, at + length, '\n') orelse m.bytes.len;
            m.pos = @min(m.end + 1, m.bytes.len);
            return m.line;
        }
    };

    /// Whether these bytes mean the same to us as to GNU grep.
    pub fn reads(s: Search, bytes: []const u8, utf8: bool) bool {
        // GNU grep calls invalid UTF-8 binary only in a UTF-8 locale; in C it's bytes.
        if (plainAscii(bytes)) return true;
        if (mem.findScalar(u8, bytes, 0) != null or (utf8 and !std.unicode.utf8ValidateSlice(bytes))) return false;
        // `.`, negations, ranges, classes and folding see characters, not bytes.
        if (s.re) |re| return re.any_bytes and !s.ignore_case;
        // Scanning every codepoint against GNU grep found exactly three that
        // fold to ASCII: dotted and dotless i, and long s. An em dash or an
        // accent can't match an ASCII pattern, so it shouldn't cost a fallback.
        if (s.ignore_case and utf8) {
            if (mem.findAny(u8, s.pattern, "iI") != null and
                (mem.find(u8, bytes, "\xc4\xb0") != null or mem.find(u8, bytes, "\xc4\xb1") != null)) return false;
            if (mem.findAny(u8, s.pattern, "sS") != null and mem.find(u8, bytes, "\xc5\xbf") != null) return false;
        }
        return true;
    }

    fn lineCount(bytes: []const u8) usize {
        return mem.countScalar(u8, bytes, '\n') + @intFromBool(bytes[bytes.len - 1] != '\n');
    }

    fn everyLine(s: Search) bool {
        return s.re == null and s.pattern.len == 0;
    }

    /// Quiet and listing modes need only the first selected line.
    fn selectedCount(s: Search, bytes: []const u8) usize {
        if (bytes.len == 0) return 0;
        const any = s.quiet or s.listing != null;
        if (s.everyLine()) return if (s.invert) 0 else if (any) 1 else lineCount(bytes);
        if (any and !s.invert) return @intFromBool(s.find(bytes, 0) != null);
        var matches: Matches = .{ .s = s, .bytes = bytes };
        if (any) {
            // A newline before the next hit means we skipped a nonmatching line.
            while (matches.pos < bytes.len) {
                const start = matches.pos;
                _ = matches.next(false) orelse return 1;
                if (mem.findScalar(u8, bytes[start..matches.found], '\n') != null) return 1;
            }
            return 0;
        }
        var total: usize = 0;
        while (matches.next(false) != null) total += 1;
        return if (s.invert) lineCount(bytes) - total else total;
    }

    pub fn scan(s: Search, bytes: []const u8, out: *Io.Writer) !u8 {
        if (s.quiet or s.counting or s.listing != null) {
            const total = s.selectedCount(bytes);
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
        const need_numbers = s.numbered or s.context or s.invert;
        var wanted: ?usize = if (s.everyLine()) null else matches.next(need_numbers);
        if (!s.everyLine() and wanted == null and !s.invert) return 1;
        if (!s.everyLine() and !s.invert and s.before == 0 and s.after == 0) {
            // Without context there's no reason to split lines nobody asked for.
            var previous: usize = 0;
            var emitted: usize = 0;
            while (wanted) |number| {
                if (s.context and previous != 0 and number > previous + 1) try out.writeAll("--\n");
                const at = matches.found;
                const start = if (mem.findScalarLast(u8, bytes[0..at], '\n')) |nl| nl + 1 else 0;
                try s.emit(out, number, bytes[start..matches.end], true);
                emitted += 1;
                if (!s.context and s.head_lines == emitted) break;
                previous = number;
                wanted = matches.next(need_numbers);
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
            const found = s.everyLine() or wanted == number;
            if (found and !s.everyLine()) wanted = matches.next(true);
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

pub fn accepts(args: []const []const u8) bool {
    return Search.parse(args) != null;
}

pub fn run(io: Io, env: *const std.process.Environ.Map, args: []const []const u8) u8 {
    const stdout = Io.File.stdout();
    var output_buf: [16 * 1024]u8 = undefined;
    var writer = stdout.writerStreaming(io, &output_buf);
    return execute(io, env, args, &writer.interface, null, stdout) catch {
        return writeError(&writer);
    };
}

/// Discard staged output on fallback, including a partially filled buffer.
/// head_lines is a hint; the caller still applies head for complex modes.
pub fn stage(io: Io, env: *const std.process.Environ.Map, args: []const []const u8, out: *Io.Writer, head_lines: ?usize) u8 {
    return execute(io, env, args, out, head_lines, null) catch fallback;
}

fn execute(io: Io, env: *const std.process.Environ.Map, args: []const []const u8, out: *Io.Writer, head_lines: ?usize, stdout: ?Io.File) !u8 {
    var search = Search.parse(args) orelse return fallback;
    search.head_lines = head_lines;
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

    var re: Regex = undefined;
    if (search.extended) {
        // Classes and ranges were only checked against these locales.
        const collate = env.get("LC_ALL") orelse env.get("LC_COLLATE") orelse env.get("LANG") orelse "C";
        if (!knownLocale(locale) or !knownLocale(collate)) return fallback;
        var buf: [Search.max_basic * 2]u8 = undefined;
        const source = if (search.basic) Search.asExtended(search.pattern, &buf) orelse return fallback else search.pattern;
        if (!re.compile(source, search.ignore_case)) return fallback;
        search.re = &re;
    }

    const cwd = Io.Dir.cwd();
    // GNU rewrites repeated trailing slashes in the paths it prints.
    if (search.recursive and mem.endsWith(u8, search.path, "//")) return fallback;
    if (search.recursive) return recurse(io, search, utf8, out, stdout);
    // Don't open a FIFO, even briefly: the writer might have only one reader.
    const stat = cwd.statFile(io, search.path, .{}) catch return fallback;
    if (stat.kind != .file or stat.size > tree.limits.file) return fallback;
    if (stdout) |output| {
        const dest = output.stat(io) catch return fallback;
        if (dest.kind == .file and dest.inode == stat.inode) return fallback;
    }
    const file = cwd.openFile(io, search.path, .{}) catch return fallback;
    defer file.close(io);
    const buf = std.heap.page_allocator.alloc(u8, @intCast(stat.size + 1)) catch return fallback;
    defer std.heap.page_allocator.free(buf);
    const n = file.readPositionalAll(io, buf, 0) catch return fallback;
    const bytes = buf[0..n];
    if (n != stat.size) return fallback;
    if (!search.reads(bytes, utf8)) return fallback;

    return search.scan(bytes, out);
}

fn knownLocale(locale: []const u8) bool {
    if (mem.eql(u8, locale, "C")) return true;
    if (!mem.startsWith(u8, locale, "C.") and !mem.startsWith(u8, locale, "en_")) return false;
    return mem.endsWith(u8, locale, ".UTF-8") or mem.endsWith(u8, locale, ".utf8");
}

fn recurse(io: Io, search: Search, utf8: bool, out: *Io.Writer, stdout: ?Io.File) !u8 {
    if (search.path.len == 0 or search.path.len >= 2048) return fallback;
    // A file operand gets no prefix from GNU: openDir declines it.
    const dir = Io.Dir.cwd().openDir(io, search.path, .{ .iterate = true }) catch return fallback;
    defer dir.close(io);
    const memory = std.heap.page_allocator.alloc(u8, tree.limits.file + 1 + tree.limits.output) catch return fallback;
    defer std.heap.page_allocator.free(memory);
    var staged = Io.Writer.fixed(memory[tree.limits.file + 1 ..]);
    var walk: tree.Walk(Search) = .{
        .io = io,
        .search = search,
        .utf8 = utf8,
        .out = &staged,
        .output_inode = null,
        .buffer = memory[0 .. tree.limits.file + 1],
    };
    if (stdout) |output| {
        const dest = output.stat(io) catch return fallback;
        if (dest.kind == .file) walk.output_inode = dest.inode;
    }
    @memcpy(walk.path[0..search.path.len], search.path);
    walk.directory(dir, search.path.len, 0) catch return fallback;
    try out.writeAll(staged.buffered());
    try out.flush();
    return if (walk.matched) 0 else 1;
}

fn writeError(writer: *Io.File.Writer) u8 {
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
    try testing.expect(Search.parse(&.{ "a.c", "f" }).?.basic);
    try testing.expect(Search.parse(&.{ "a.c*", "f" }) == null);
    try testing.expect(Search.parse(&.{ "a.^c", "f" }) == null);
    try testing.expect(Search.parse(&.{"^-"}) == null);
    try testing.expect(Search.parse(&.{ "-rn", "hit", "." }) != null);
    try testing.expect(Search.parse(&.{ "-rc", "hit", "." }) == null);
    try testing.expect(Search.parse(&.{ "-rv", "hit", "." }) == null);
    try testing.expect(Search.parse(&.{ "-EF", "hit", "f" }) == null);
    try testing.expect(Search.parse(&.{ "-E", "a{2}", "f" }) == null);
    try testing.expect(Search.parse(&.{ "-E", "a|b$", "f" }) != null);
    try testing.expect(Search.parse(&.{ "hit", "a", "b" }) == null);
    try testing.expect(Search.parse(&.{ "hit", "-" }) == null);
    try testing.expect(Search.parse(&.{ "-A", "many", "hit", "f" }) == null);
    try testing.expect(Search.parse(&.{ "-Fn", "a.b", "f" }) != null);
    try testing.expect(Search.parse(&.{ "--", "-n", "f" }) != null);
}

test "summary modes count lines once and stop at the first inverted selection" {
    var buf: [32]u8 = undefined;
    const cases = [_]struct { flags: []const u8, bytes: []const u8, status: u8, output: []const u8 }{
        .{ .flags = "-c", .bytes = "hithit\n\nhit", .status = 0, .output = "2\n" },
        .{ .flags = "-vc", .bytes = "hithit\n\nhit", .status = 0, .output = "1\n" },
        .{ .flags = "-vq", .bytes = "hit\nhit\n", .status = 1, .output = "" },
        .{ .flags = "-vl", .bytes = "hit\n\nhit", .status = 0, .output = "f\n" },
        .{ .flags = "-vL", .bytes = "hit\nhit", .status = 1, .output = "f\n" },
        .{ .flags = "-vq", .bytes = "hit\nmiss", .status = 0, .output = "" },
    };
    for (cases) |case| {
        var out = Io.Writer.fixed(&buf);
        const search = Search.parse(&.{ case.flags, "hit", "f" }).?;
        try testing.expectEqual(case.status, try search.scan(case.bytes, &out));
        try testing.expectEqualStrings(case.output, out.buffered());
    }
}

test "single-byte folded matches verify anchors and punctuation across vector blocks" {
    var buf: [32]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    const search = Search.parse(&.{ "-iC0", "^@$", "f" }).?;
    try testing.expectEqual(@as(u8, 0), try search.scan("`\n@\n@@\n" ++ "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx" ++ "\n@", &out));
    try testing.expectEqualStrings("@\n--\n@\n", out.buffered());
}

test "staged grep stops before overflow and preserves grep status" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "f", .data = "skip\nhit\nskip\nhit2\nhit3" });
    const path = try tmp.dir.realPathFileAlloc(io, "f", testing.allocator);
    defer testing.allocator.free(path);
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    var buf: [13]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    try testing.expectEqual(1, stage(io, &env, &.{ "miss", path }, &out, 1));
    try testing.expectEqual(fallback, stage(io, &env, &.{ "-r", "hit", path }, &out, null));
    try testing.expectEqual(fallback, stage(io, &env, &.{ "-P", "hit", path }, &out, null));
    try testing.expectEqualStrings("", out.buffered());
    try testing.expectEqual(0, stage(io, &env, &.{ "-n", "hit", path }, &out, 2));
    try testing.expectEqualStrings("2:hit\n4:hit2\n", out.buffered());
    out = Io.Writer.fixed(buf[0..4]);
    try testing.expectEqual(0, stage(io, &env, &.{ "hit", path }, &out, 1));
    try testing.expectEqualStrings("hit\n", out.buffered());
    out = Io.Writer.fixed(&buf);
    try testing.expectEqual(fallback, stage(io, &env, &.{ "hit", path }, &out, null));
}

test "extended search keeps context, counts and declines character semantics" {
    var re: Regex = undefined;
    var buf: [64]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    var search = Search.parse(&.{ "-nE", "-A1", "^h(i|o)t$", "f" }).?;
    try testing.expect(re.compile(search.pattern, false));
    search.re = &re;
    try testing.expectEqual(0, try search.scan("hit\n\nx\nhot", &out));
    try testing.expectEqualStrings("1:hit\n2-\n--\n4:hot\n", out.buffered());
    try testing.expect(!search.reads("é.\n", true) or re.any_bytes);
    try testing.expect(re.compile("a.b", false));
    try testing.expect(!search.reads("é\n", true));
    try testing.expect(search.reads("ascii\n", true));
}

test "recursive search prefixes paths, skips symlinks and stages nothing on doubt" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "d/sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "d/sub/f", .data = "no\nhit" });
    try tmp.dir.symLink(io, "sub/f", "d/link", .{});
    const path = try tmp.dir.realPathFileAlloc(io, "d", testing.allocator);
    defer testing.allocator.free(path);
    const slashed = try mem.concat(testing.allocator, u8, &.{ path, "/" });
    defer testing.allocator.free(slashed);
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try testing.expectEqual(0, stage(io, &env, &.{ "-rn", "hit", slashed }, &out.writer, null));
    const expected = try std.fmt.allocPrint(testing.allocator, "{s}sub/f:2:hit\n", .{slashed});
    defer testing.allocator.free(expected);
    try testing.expectEqualStrings(expected, out.written());
    out.clearRetainingCapacity();
    try testing.expectEqual(1, stage(io, &env, &.{ "-rl", "miss", path }, &out.writer, null));
    try tmp.dir.writeFile(io, .{ .sub_path = "d/sub/binary", .data = "hit\x00" });
    try testing.expectEqual(fallback, stage(io, &env, &.{ "-r", "hit", path }, &out.writer, null));
    try testing.expectEqualStrings("", out.written());
}

test {
    _ = @import("regex.zig");
}
