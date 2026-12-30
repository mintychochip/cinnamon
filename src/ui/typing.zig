//! Presentation-only pacing. Neither the provider nor tool calls wait for it.
const std = @import("std");
const tui = @import("tui");
const Typing = @This();

pub const default_wpm = 180;
pub const range = "30–600 WPM, or 0 for instant";

pub fn parse(s: []const u8) ?u16 {
    const n = std.fmt.parseInt(u16, s, 10) catch return null;
    return if (n == 0 or (n >= 30 and n <= 600)) n else null;
}

wpm: u16 = 0,
queue: std.ArrayList(u8) = .empty,
head: usize = 0,
due: i64 = 0,
step: usize = 0,
burst_bytes: i64 = 0,
fraction: i64 = 0,

pub fn pending(t: *const Typing) bool {
    return t.head < t.queue.items.len;
}

/// Look only as far as the edge of this row. Markdown delimiters
/// are not reliable cells, so stop before them.
pub fn wordTail(t: *const Typing, cols: usize) usize {
    const rest = t.queue.items[t.head..];
    var width: usize = 0;
    var i: usize = 0;
    while (i < rest.len and width < cols) {
        if (rest[i] <= 32 or std.mem.findScalar(u8, "*_`~[]()", rest[i]) != null) break;
        const g = tui.terminal.glyph(rest[i..]);
        width += g.width;
        i += g.len;
    }
    return width;
}

pub fn push(t: *Typing, gpa: std.mem.Allocator, text: []const u8) !void {
    if (!t.pending()) {
        t.queue.clearRetainingCapacity();
        t.head = 0;
    } else if (t.head >= 4096) {
        t.queue.replaceRangeAssumeCapacity(0, t.head, &.{});
        t.head = 0;
    }
    try t.queue.appendSlice(gpa, text);
    t.burst_bytes = @intCast(t.queue.items.len - t.head);
}

// Five characters per word. Small deterministic variations keep adjacent
// letters together, then leave extra space at word and sentence boundaries.
fn delay(t: *Typing, ch: u8) i64 {
    const rhythm = [_]i64{ 65, 83, 112, 70, 93, 77, 124 };
    const pause: i64 = switch (ch) {
        '\n' => 400,
        '.', '!', '?' => 260,
        ',', ';', ':' => 160,
        ' ' => 45,
        else => 0,
    };
    const weight = rhythm[t.step % rhythm.len] + pause;
    t.step +%= 1;
    // Compress large bursts without flattening the pause pattern. Keep
    // hundredths of a millisecond so fast runs advance several cells together.
    const interval = @min(@divTrunc(1_200_000, @as(i64, t.wpm)), @divTrunc(100000, t.burst_bytes));
    const time = t.fraction + @divTrunc(interval * weight, 100);
    t.fraction = @mod(time, 100);
    return @divTrunc(time, 100);
}

/// Advance only complete terminal glyphs. Return a borrowed slice to render
/// together, so a burst costs one redraw rather than one per character.
pub fn take(t: *Typing, now: i64, flush: bool) []const u8 {
    const start = t.head;
    const text = t.queue.items;
    if (flush or t.wpm == 0) {
        t.head = text.len;
        t.due = 0;
        t.step = 0;
    } else {
        if (t.due < now - 16) t.due = now;
        while (t.head < text.len and t.due <= now) {
            const ch = text[t.head];
            t.head += tui.terminal.glyph(text[t.head..]).len;
            t.due += t.delay(ch);
        }
    }
    return text[start..t.head];
}

test "natural pacing respects graphemes, punctuation and instant completion" {
    const t = std.testing;
    var pace: Typing = .{ .wpm = 180 };
    defer pace.queue.deinit(t.allocator);
    try pace.push(t.allocator, "蜂.a");
    try t.expectEqual(4, pace.wordTail(10));
    try t.expectEqualStrings("蜂", pace.take(100, false));
    const first = pace.due;
    try t.expectEqualStrings("", pace.take(first - 1, false));
    try t.expectEqualStrings(".", pace.take(first, false));
    try t.expect(pace.due - first > first - 100);
    try t.expectEqualStrings("a", pace.take(first, true));
    try t.expect(!pace.pending());
    try t.expect(parse("0").? == 0 and parse("600").? == 600 and parse("-1") == null and parse("601") == null);
}
