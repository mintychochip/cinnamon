//! The live Christmas splash expands into the blank space above the
//! composer. Only the compact greeting is ever committed to the journal.

const std = @import("std");
const tui = @import("tui");

const spans = [_]tui.Span{
    .{ .text = "◆ Pengu", .style = .{ .fg = .{ .indexed = 141 }, .bold = true } },
    .{ .text = "  latency first", .style = .{ .dim = true } },
};

const christmas = [_]tui.Span{
    .{ .text = "✦ Pengu", .style = .{ .fg = .{ .indexed = 114 }, .bold = true } },
    .{ .text = "  Merry Christmas", .style = .{ .fg = .{ .indexed = 203 }, .bold = true } },
};

/// A blank row either side of the line.
pub const rows = 3;

pub fn draw(view: tui.View) !void {
    return drawSpans(view, &spans);
}

pub fn drawChristmas(view: tui.View) !void {
    return drawSpans(view, &christmas);
}

const wordmark = [_][]const u8{
    "██████▄ ███████ ██▄  ██ ▄██████ ██   ██",
    "██   ██ ██      ███▄ ██ ██      ██   ██",
    "██████▀ ██████  ██ █▄██ ██  ███ ██   ██",
    "██      ██      ██  ███ ██   ██ ██   ██",
    "██      ███████ ██   ██ ▀█████▀ ▀█████▀",
};
const gold: tui.Style = .{ .fg = .{ .indexed = 221 }, .bold = true };
const red: tui.Style = .{ .fg = .{ .indexed = 210 }, .bold = true };

fn fir(view: tui.View) !void {
    const branches = [_][]const u8{ "▄█▄", "▄███▄", "▄█████▄" };
    _ = try view.text(3, 0, "✦", gold);
    for (branches, 0..) |line, i| {
        _ = try view.text(2 - i, i + 1, line, .{ .fg = .{ .indexed = if (i == 0) 121 else if (i == 1) 79 else 36 } });
    }
    _ = try view.text(3, 4, "▀", .{ .fg = .{ .indexed = 180 } });
}

/// Keep two rows below the greeting free for the snowbank. Smaller
/// panes get a centered text mark rather than clipped block letters.
pub fn welcome(view: tui.View) !void {
    if (view.rows < 3 or view.cols == 0) return;
    const width = tui.textWidth(wordmark[0]);
    const large = view.cols >= width + 4 and view.rows >= 12;
    const height: usize = if (large) 7 else if (view.rows >= 7) 3 else 1;
    const y = (view.rows - height) / 2;
    if (large) {
        const x = (view.cols - width) / 2;
        const ice = [_]u8{ 231, 195, 159, 117, 111 };
        try view.sub(x - 1, y, width + 2, wordmark.len).fill(.{});
        for (wordmark, ice, 0..) |line, color, i| {
            _ = try view.text(x, y + i, line, .{ .fg = .{ .indexed = color } });
        }
        if (x >= 12) {
            try fir(view.sub(x - 10, y, 7, 5));
            try fir(view.sub(x + width + 3, y, 7, 5));
        }
    } else {
        const name = "✦ Pengu";
        _ = try view.text((view.cols -| tui.textWidth(name)) / 2, y, name, .{ .fg = .{ .indexed = 114 }, .bold = true });
    }
    const greeting = "Merry Christmas";
    if (height == 1 or view.cols < greeting.len) return;
    const x = (view.cols - greeting.len) / 2;
    const row = y + height - 1;
    _ = try view.text(x, row, greeting, red);
    if (x >= 8) {
        _ = try view.text(x - 7, row, "✦ ───  ", gold);
        _ = try view.text(x + greeting.len, row, "  ─── ✦", gold);
    }
}

fn drawSpans(view: tui.View, line: []const tui.Span) !void {
    var x: usize = 0;
    for (line) |span| {
        if (x >= view.cols) return;
        x += try view.text(x, 1, span.text, span.style);
    }
}

test "the banner is one line that fits any width" {
    const testing = std.testing;
    var canvas = tui.Canvas.init(testing.allocator);
    defer canvas.deinit();
    for ([_]struct { usize, bool }{ .{ 104, true }, .{ 30, true }, .{ 8, false }, .{ 1, false } }) |case| {
        const view = try canvas.begin(.{ .cols = case[0], .rows = rows });
        try draw(view);
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try canvas.write(&out.writer);
        try testing.expect(std.mem.find(u8, out.written(), "◆") != null);
        try testing.expectEqual(case[1], std.mem.find(u8, out.written(), "latency first") != null);
    }
}

test "Christmas welcome centers the wordmark and falls back to text in small panes" {
    const testing = std.testing;
    var canvas = tui.Canvas.init(testing.allocator);
    defer canvas.deinit();
    for (wordmark) |line| try testing.expectEqual(tui.textWidth(wordmark[0]), tui.textWidth(line));
    for ([_]struct { cols: usize, height: usize, large: bool }{
        .{ .cols = 79, .height = 40, .large = true },
        .{ .cols = 44, .height = 12, .large = true },
        .{ .cols = 33, .height = 15, .large = false },
        .{ .cols = 79, .height = 8, .large = false },
    }) |case| {
        const view = try canvas.begin(.{ .cols = case.cols, .rows = case.height });
        try welcome(view);
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try canvas.write(&out.writer);
        var lines = std.mem.splitScalar(u8, out.written(), '\n');
        const height: usize = if (case.large) 7 else 3;
        for (0..(case.height - height) / 2) |_| try testing.expectEqualStrings("", lines.next().?);
        try testing.expect(std.mem.find(u8, lines.next().?, if (case.large) wordmark[0] else "✦ Pengu") != null);
        for (1..height - 1) |_| _ = lines.next();
        try testing.expect(std.mem.find(u8, lines.next().?, "Merry Christmas") != null);
    }
}
