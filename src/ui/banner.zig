//! The centred wordmark a fresh session opens with.
//!
//! The lettering is half-blocks rather than ASCII, so one cell carries
//! two pixels and the word keeps the proportions of type instead of
//! stretching to cell height. It comes in the sizes the transcript's
//! measure can actually hold: the full wordmark where there's room, a
//! smaller cut of the same letters on a narrow terminal, and one line
//! where even that wouldn't fit. Nothing here knows about the screen
//! beyond width, which is what lets a resize or a theme preview lay it
//! out again in the middle of whatever width it finds.

const std = @import("std");
const tui = @import("tui");
const theme = @import("theme.zig");

const large = [_][]const u8{
    "                                          ██",
    "▄▄ ▄▄  ▄▄      ▄▄▄▄       ▄▄▄▄       ▄▄▄  ██     ▄▄▄▄▄",
    "██▀▀██▀███   ███▀▀██▄   ▄███▀███    ███▀▀███   ▄██▀▀▀██▄",
    "██  ██  ██  ███    ▀▀   ██    ███  ███    ██   ███   ▄██",
    "██  ██  ██  ███         ██    ███  ███    ██   ███▀▀▀▀▀▀",
    "██  ██  ██  ███▄  ▄██   ██▄  ▄███  ▀██▄  ▄██   ███   ▄▄▄",
    "██  ██  ██   ▀█████▀▀    ▀█████▀    ▀████▀██    ▀█████▀",
};
const small = [_][]const u8{
    "                              ██",
    "████▄█▄  ▄████▄  ▄▄███▄   ▄██▄██  ▄███▄▄",
    "██ █ ██  ██  ▀▀  ██  ▀█  ██   ██ ▄█▄▄▄██",
    "██ █ ██  ██  ▄▄  ██  ▄█  ██   ██  █▀▀▀▀▀",
    "██ █ ██  ▀████▀  ▀████▀  ▀██████  ▀████▀",
};
const tagline = "l a t e n c y   f i r s t";
const compact = "◆ mcode";

fn art(cols: usize) ?[]const []const u8 {
    if (cols >= 60) return &large;
    if (cols >= 44) return &small;
    return null;
}

/// Blank rows included: one above the wordmark, and below it enough
/// that the first prompt doesn't crowd the tagline.
pub fn rows(cols: usize) usize {
    return if (art(cols)) |a| a.len + 4 else 3;
}

pub fn draw(view: tui.View, elapsed_ms: i64) !void {
    const a = art(view.cols) orelse {
        const left = (view.cols -| tui.textWidth(compact)) / 2;
        var glyphs = std.unicode.Utf8View.initUnchecked(compact).iterator();
        var x: usize = 0;
        while (glyphs.nextCodepointSlice()) |glyph| : (x += 1) {
            if (std.mem.eql(u8, glyph, " ")) continue;
            _ = try view.text(left + x, 1, glyph, .{ .fg = theme.bannerInk(hue(x * 24, 0, elapsed_ms)), .bold = true });
        }
        return;
    };
    const width = blk: {
        var w: usize = 0;
        for (a) |row| w = @max(w, tui.textWidth(row));
        break :blk w;
    };
    const left = (view.cols -| width) / 2;
    for (a, 0..) |row, y| {
        var glyphs = std.unicode.Utf8View.initUnchecked(row).iterator();
        var x: usize = 0;
        while (glyphs.nextCodepointSlice()) |glyph| : (x += 1) {
            if (std.mem.eql(u8, glyph, " ")) continue;
            _ = try view.text(left + x, 1 + y, glyph, .{ .fg = theme.bannerInk(hue(x * 5, y * 12, elapsed_ms)) });
        }
    }
    _ = try view.text((view.cols -| tui.textWidth(tagline)) / 2, a.len + 2, tagline, .{ .dim = true });
}

/// The wave at one cell, in ten-degree steps so neighbouring cells
/// share an escape sequence instead of each carrying its own. A full
/// turn takes about two and a half seconds at thirty frames a second,
/// and the diagonal means the letters never change colour all at once.
fn hue(across: usize, down: usize, elapsed_ms: i64) i64 {
    const raw = @as(i64, @intCast(across + down)) - @divTrunc(@max(0, elapsed_ms), 7);
    return @divFloor(raw, 10) * 10;
}

test "the banner centres itself and shrinks with the measure" {
    const testing = std.testing;
    try testing.expectEqual(@as(usize, 11), rows(104));
    try testing.expectEqual(@as(usize, 9), rows(50));
    try testing.expectEqual(@as(usize, 3), rows(30));
    try testing.expectEqual(@as(usize, 3), rows(0));

    var canvas = tui.Canvas.init(testing.allocator);
    defer canvas.deinit();
    // The tagline's leading blanks say where centring put it, and a
    // second width has to move it: baked-in padding wouldn't.
    for ([_]struct { usize, usize }{ .{ 104, 39 }, .{ 60, 17 } }) |case| {
        const view = try canvas.begin(.{ .cols = case[0], .rows = rows(case[0]) });
        try draw(view, 0);
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try canvas.write(&out.writer);
        var lines = std.mem.splitScalar(u8, out.written(), '\n');
        var tag: []const u8 = "";
        while (lines.next()) |line| if (std.mem.find(u8, line, "l a t e n c y") != null) {
            tag = line;
        };
        try testing.expect(tag.len > 0);
        var blanks: usize = 0;
        while (blanks < tag.len and tag[blanks] == ' ') blanks += 1;
        try testing.expectEqual(case[1], blanks);
        try testing.expect(std.mem.find(u8, out.written(), "█") != null);
    }
    const view = try canvas.begin(.{ .cols = 30, .rows = rows(30) });
    try draw(view, 0);
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try canvas.write(&out.writer);
    try testing.expect(std.mem.find(u8, out.written(), "◆") != null);
}

test "the rainbow moves with time and settles on its first frame" {
    const testing = std.testing;
    defer theme.setShading(.indexed);
    theme.setShading(.rgb);
    var canvas = tui.Canvas.init(testing.allocator);
    defer canvas.deinit();
    var frames: [3][]const u8 = undefined;
    for ([_]i64{ 0, 600, 0 }, 0..) |elapsed, i| {
        const view = try canvas.begin(.{ .cols = 80, .rows = rows(80) });
        try draw(view, elapsed);
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try canvas.write(&out.writer);
        frames[i] = try testing.allocator.dupe(u8, out.written());
    }
    defer for (frames) |f| testing.allocator.free(f);
    try testing.expect(!std.mem.eql(u8, frames[0], frames[1]));
    try testing.expectEqualStrings(frames[0], frames[2]);
    // A rainbow, not a two-colour blend: the first frame alone carries
    // colours from well around the wheel.
    var colours = std.StringHashMap(void).init(testing.allocator);
    defer colours.deinit();
    var rest = frames[0];
    while (std.mem.find(u8, rest, "38;")) |at| {
        rest = rest[at + 3 ..];
        const end = std.mem.findScalar(u8, rest, 'm') orelse break;
        try colours.put(rest[0..end], {});
        rest = rest[end..];
    }
    try testing.expect(colours.count() > 20);
}
