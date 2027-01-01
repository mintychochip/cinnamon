//! Which words of a replaced line changed. A diff's rows are often clipped,
//! and a removed line can look just like the one that replaced it, so each
//! pair also says how much of its shared start to skip to show the change.
const std = @import("std");
const tui = @import("tui");

/// Pairing compares lines with each other, so it stops somewhere.
const max_lines = 64;

/// The changed bytes, empty when this side only lost or gained nothing.
pub const Span = struct {
    from: usize = 0,
    to: usize = 0,
    /// Bytes to leave off the left. Both lines of a pair skip the same.
    skip: usize = 0,
};

pub const Pairs = struct {
    old: [max_lines]Span = @splat(.{}),
    new: [max_lines]Span = @splat(.{}),

    /// `lines` yields signed rows. Lines without a likeness stay unmarked:
    /// all of them changed, which their row already says.
    pub fn of(lines: anytype, room: usize) Pairs {
        var olds: [max_lines][]const u8 = undefined;
        var news: [max_lines][]const u8 = undefined;
        var removed: usize = 0;
        var added: usize = 0;
        var it = lines;
        while (it.next()) |line| {
            if (line.len == 0 or (line[0] != '-' and line[0] != '+')) continue;
            const side, const count = if (line[0] == '-') .{ &olds, &removed } else .{ &news, &added };
            if (count.* < max_lines) side[count.*] = line[1..];
            count.* += 1;
        }
        var pairs: Pairs = .{};
        const aligned = removed == added;
        removed = @min(removed, max_lines);
        added = @min(added, max_lines);
        var next: usize = 0;
        for (olds[0..removed], 0..) |old, i| {
            var best: usize = 0;
            var match: ?usize = null;
            const start = if (aligned) i else next;
            const stop = if (aligned) i + 1 else added;
            for (news[@min(start, stop)..stop], start..) |new, j| {
                const score = likeness(old, new);
                if (score > best) {
                    best = score;
                    match = j;
                }
            }
            const j = match orelse continue;
            next = j + 1;
            var a, var b = changed(old, news[j]);
            a.skip = @max(skipFor(old, a, room), skipFor(news[j], b, room));
            b.skip = a.skip;
            pairs.old[i] = a;
            pairs.new[j] = b;
        }
        return pairs;
    }

    pub fn get(p: *const Pairs, sign: u8, index: usize) Span {
        if (index >= max_lines) return .{};
        return if (sign == '-') p.old[index] else p.new[index];
    }
};

/// The bytes two lines share at their ends, or zero when that's under half
/// of the shorter one.
fn likeness(old: []const u8, new: []const u8) usize {
    const a = std.mem.trim(u8, old, " ");
    const b = std.mem.trim(u8, new, " ");
    const short = @min(a.len, b.len);
    const head = std.mem.findDiff(u8, a, b) orelse short;
    const same = head + sharedEnd(a[head..], b[head..]);
    return if (same >= 3 and same * 2 >= short) same else 0;
}

fn sharedEnd(a: []const u8, b: []const u8) usize {
    var n: usize = 0;
    while (n < a.len and n < b.len and a[a.len - 1 - n] == b[b.len - 1 - n]) n += 1;
    return n;
}

/// What's between the shared ends, widened to whole words.
fn changed(a: []const u8, b: []const u8) struct { Span, Span } {
    var head = std.mem.findDiff(u8, a, b) orelse return .{ .{}, .{} };
    while (head > 0 and isWord(a[head - 1]) and (wordAt(a, head) or wordAt(b, head))) head -= 1;
    var tail = sharedEnd(a[head..], b[head..]);
    while (tail > 0 and isWord(a[a.len - tail]) and
        (wordBefore(a, a.len - tail) or wordBefore(b, b.len - tail))) tail -= 1;
    return .{ .{ .from = head, .to = a.len - tail }, .{ .from = head, .to = b.len - tail } };
}

/// Other scripts count as words, which also keeps a character whole.
fn isWord(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c >= 0x80;
}

fn wordAt(s: []const u8, i: usize) bool {
    return i < s.len and isWord(s[i]);
}

fn wordBefore(s: []const u8, i: usize) bool {
    return i > 0 and isWord(s[i - 1]);
}

/// Zero while the change, or a readable start of it, fits as it is.
/// Otherwise a third of the row stays for what comes before it.
fn skipFor(text: []const u8, span: Span, room: usize) usize {
    if (span.to == span.from or room < 12 or tui.textWidth(text) <= room) return 0;
    const before = tui.textWidth(text[0..span.from]);
    if (before + @min(tui.textWidth(text[span.from..span.to]), 8) < room) return 0;
    var at: usize = 0;
    // An ASCII byte always starts a character.
    while (at < span.from and (text[at] >= 0x80 or tui.textWidth(text[at..span.from]) > room / 3)) at += 1;
    return at;
}

const TestLines = struct {
    lines: []const []const u8,
    fn next(t: *TestLines) ?[]const u8 {
        if (t.lines.len == 0) return null;
        defer t.lines = t.lines[1..];
        return t.lines[0];
    }
};

fn expectSpan(line: []const u8, span: Span, wanted: []const u8) !void {
    try std.testing.expectEqualStrings(wanted, line[1..][span.from..span.to]);
}

test "a replaced line marks its changed words" {
    const cases = [_][4][]const u8{
        .{ "-return f(budget, 0);", "+return f(budget, 0, .all);", "", ", .all" },
        .{ "-    old_state = 1;", "+    new_state = 1;", "old_state", "new_state" },
        .{ "-for (items) |entry| {", "+for (items) |*entry| {", "", "*" },
        .{ "-say \"caf\u{e9}\" now", "+say \"caf\u{e8}\" now", "caf\u{e9}", "caf\u{e8}" },
        .{ "-same line", "+same line", "", "" },
        // Nothing alike, so nothing to single out.
        .{ "-return null;", "+const x = 1;", "", "" },
        .{ "-", "+text", "", "" },
    };
    for (cases) |case| {
        const pairs: Pairs = .of(TestLines{ .lines = case[0..2] }, 80);
        try expectSpan(case[0], pairs.get('-', 0), case[2]);
        try expectSpan(case[1], pairs.get('+', 0), case[3]);
        try std.testing.expectEqual(0, pairs.get('+', 0).skip);
    }
}

test "a replaced line finds its match among added ones" {
    const lines = [_][]const u8{ "-for (items[a..b]) |entry| {", "+// Why.", "+if (scroll) {", "+}", "+for (items[a..b]) |*entry| {" };
    const pairs: Pairs = .of(TestLines{ .lines = &lines }, 80);
    try expectSpan(lines[4], pairs.get('+', 3), "*");
    for (0..3) |i| try std.testing.expectEqual(Span{}, pairs.get('+', i));
    // Past the limit, rows only lose their marks.
    const many: [200][]const u8 = @splat("+x");
    const none: Pairs = .of(TestLines{ .lines = &many }, 80);
    try std.testing.expectEqual(Span{}, none.get('+', 199));
}

test "a change past the edge moves both lines alike" {
    const lines = [_][]const u8{ "-const page = try o.windowPage(visible, top);", "+const page = try o.windowPage(visible, top, .scroll);" };
    const pairs: Pairs = .of(TestLines{ .lines = &lines }, 30);
    const old = pairs.get('-', 0);
    const new = pairs.get('+', 0);
    try std.testing.expect(new.skip > 0 and old.skip == new.skip);
    try std.testing.expect(tui.textWidth(lines[1][1..][new.skip..new.to]) < 30);
}
