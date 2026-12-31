//! The live Christmas splash expands into the blank space above the
//! composer. Only the compact greeting is ever committed to the journal.

const std = @import("std");
const tui = @import("tui");

const christmas = [_]tui.Span{
    .{ .text = "✦ Cinnamon", .style = .{ .fg = tui.colors.festive_green, .bold = true } },
    .{ .text = "  Merry Christmas", .style = .{ .fg = tui.colors.chart_red, .bold = true } },
};

/// A blank row either side of the line.
pub const rows = 3;

pub fn drawChristmas(view: tui.View) !void {
    var x: usize = 0;
    for (christmas) |span| {
        if (x >= view.cols) return;
        x += try view.text(x, 1, span.text, span.style);
    }
}

const wordmark = [_][]const u8{
    "▄█████▄ ██ ██▄  ██ ██▄  ██ ▄█████▄ ██▄  ▄██ ▄█████▄ ██▄  ██",
    "██   ▀▀ ██ ███▄ ██ ███▄ ██ ██   ██ ███▄▄███ ██   ██ ███▄ ██",
    "██      ██ ██ █▄██ ██ █▄██ ███████ ██ ██ ██ ██   ██ ██ █▄██",
    "██   ▄▄ ██ ██  ███ ██  ███ ██   ██ ██    ██ ██   ██ ██  ███",
    "▀█████▀ ██ ██   ██ ██   ██ ██   ██ ██    ██ ▀█████▀ ██   ██",
};
const gold: tui.Style = .{ .fg = tui.colors.queued, .bold = true };
const red: tui.Style = .{ .fg = tui.colors.festive_red, .bold = true };

fn fir(view: tui.View) !void {
    const branches = [_][]const u8{ "▄█▄", "▄███▄", "▄█████▄" };
    _ = try view.text(3, 0, "✦", gold);
    for (branches, 0..) |line, i| {
        _ = try view.text(2 - i, i + 1, line, .{ .fg = if (i == 0) tui.colors.fir_light else if (i == 1) tui.colors.command else tui.colors.fir_dark });
    }
    _ = try view.text(3, 4, "▀", .{ .fg = tui.colors.parameter });
}

/// The same name at half the height, for panes too narrow for the big one.
const small_wordmark = [_][]const u8{
    "▄▀▀▀ █ █▄  █ █▄  █ ▄▀▀▄ █▄ ▄█ ▄▀▀▄ █▄  █",
    "█    █ █ ▀▄█ █ ▀▄█ █▀▀█ █ ▀ █ █  █ █ ▀▄█",
    " ▀▀▀ ▀ ▀   ▀ ▀   ▀ ▀  ▀ ▀   ▀  ▀▀  ▀   ▀",
};

/// Two square pixels to a cell, as palette entries with 0 for see-through.
/// Heights count up from the bottom.
fn Pixels(comptime width: usize, comptime height: usize) type {
    return struct {
        const Self = @This();
        at: [height][width]u8 = @splat(@splat(0)),

        fn put(p: *Self, x: isize, up: usize, color: u8) void {
            if (x < 0 or x >= width or up >= height) return;
            p.at[up][@intCast(x)] = color;
        }

        fn rect(p: *Self, x: isize, up: usize, across: usize, tall: usize, color: u8) void {
            for (0..tall) |j| for (0..across) |i| p.put(x + @as(isize, @intCast(i)), up + j, color);
        }

        fn draw(p: *const Self, view: tui.View) !void {
            for (0..@min(view.rows, height / 2)) |row| {
                const y = view.rows - 1 - row;
                for (0..@min(view.cols, width)) |x| {
                    const lower = p.at[row * 2][x];
                    const upper = p.at[row * 2 + 1][x];
                    if (lower == 0 and upper == 0) continue;
                    // The snowbank is already there and lies in front.
                    if (row < 2 and banked(view, x, y)) {
                        view.sub(x, y, 1, 1).tint(.{ .fg = .default, .bg = .{ .indexed = if (upper != 0) upper else lower } });
                        continue;
                    }
                    const top: tui.Color = .{ .indexed = upper };
                    const bottom: tui.Color = .{ .indexed = lower };
                    if (upper == 0) {
                        _ = try view.text(x, y, "▄", .{ .fg = bottom });
                    } else if (lower == 0) {
                        _ = try view.text(x, y, "▀", .{ .fg = top });
                    } else {
                        _ = try view.text(x, y, "▀", .{ .fg = top, .bg = bottom });
                    }
                }
            }
        }
    };
}

/// Whether a cell holds one of the snowbank's blocks, ▁ to █.
fn banked(view: tui.View, x: usize, y: usize) bool {
    const canvas = view.canvas;
    const cell = canvas.cells.items[(view.y + y) * canvas.cols + view.x + x];
    const bytes = canvas.bytes.items[cell.start..][0..cell.len];
    return bytes.len == 3 and bytes[0] == 0xe2 and bytes[1] == 0x96 and bytes[2] >= 0x81 and bytes[2] <= 0x88;
}

const snow_white = 231;
const House = struct { width: usize, height: usize, wall: u8 };
const houses = [_]House{
    .{ .width = 11, .height = 11, .wall = 131 },
    .{ .width = 13, .height = 14, .wall = 95 },
    .{ .width = 11, .height = 10, .wall = 138 },
};
/// Rows up to the tallest chimney. Smoke may rise past them.
const village_rows = 13;
const Village = Pixels(1024, 44);

fn house(p: *Village, x: isize, h: House) void {
    const w: isize = @intCast(h.width);
    const middle = x + @divTrunc(w, 2);
    const roof = h.width / 2 + 1;
    p.rect(x, 0, h.width, h.height + 2, h.wall);
    for (0..roof + 1) |j| {
        const reach: isize = @intCast(j);
        var i = -reach;
        while (i <= reach) : (i += 1) {
            const snowy = j < 2 or @abs(i) + 1 >= j;
            p.put(middle + i, h.height + 1 + roof - j, if (snowy) snow_white else h.wall);
        }
    }
    const chimney = x + w - 3;
    p.rect(chimney, h.height + 4, 2, roof - 1, 95);
    p.rect(chimney, h.height + roof + 3, 2, 1, snow_white);
    for ([_]isize{ 0, 1, 1, 0, -1 }, 0..) |sway, k| {
        p.put(chimney + sway, h.height + roof + 6 + k * 2, @intCast(244 - k));
    }
    p.rect(middle - 1, 0, 3, 6, 52);
    p.rect(x + 1, h.height - 3, 2, 3, 221);
    p.rect(x + w - 3, h.height - 3, 2, 3, 221);
}

/// A fir in tiers of four rows, with snow on the top of each.
fn pine(p: *Village, center: isize, height: usize) void {
    p.rect(center, 1, 1, 2, 94);
    for (0..height) |j| {
        const reach: isize = @intCast(@min(j % 4 + j / 4, 1 + j / 2));
        var i = -reach;
        while (i <= reach) : (i += 1) {
            p.put(center + i, height + 2 - j, if (j % 4 == 0) snow_white else if (i > 0) 29 else 36);
        }
    }
}

/// Hills across the pane, and as many houses as fit with a fir between.
fn village(view: tui.View) !void {
    var p: Village = .{};
    for (0..@min(view.cols, 1024)) |x| {
        const at: f32 = @floatFromInt(x);
        const top: usize = @intFromFloat(13 + 4 * @sin(at * 0.09 + 0.5) + 2 * @sin(at * 0.21));
        for (0..top + 1) |up| p.put(@intCast(x), up, if (up + 2 > top) 60 else 17);
    }
    // From one fir to the next: four columns, the house, then three.
    var span: usize = 1;
    var count: usize = 0;
    while (span + houses[count % houses.len].width + 7 <= @min(view.cols, 1024)) : (count += 1) {
        span += houses[count % houses.len].width + 7;
    }
    const start: isize = @intCast((view.cols - span) / 2);
    var x = start;
    for (0..count) |i| {
        const h = houses[i % houses.len];
        house(&p, x + 4, h);
        x += @intCast(h.width + 7);
    }
    pine(&p, start - 8, 10);
    pine(&p, x + 8, 10);
    x = start;
    for (0..count + 1) |i| {
        pine(&p, x, ([_]usize{ 12, 14, 16 })[i % 3]);
        x += @intCast(houses[i % houses.len].width + 7);
    }
    try p.draw(view);
}

fn moon(view: tui.View) !void {
    var p: Pixels(11, 12) = .{};
    for (0..11) |up| for (0..11) |col| {
        const x = @as(isize, @intCast(col)) - 5;
        const y = @as(isize, @intCast(up)) - 5;
        const shade = (x - 3) * (x - 3) + (y - 2) * (y - 2);
        if (x * x + y * y <= 27 and shade > 20) p.put(@intCast(col), up, 230);
    };
    try p.draw(view);
}

/// Keep the snow off a run of text and the cell on either side of it.
fn clear(view: tui.View, x: usize, y: usize, width: usize) !void {
    const left = x -| 1;
    try view.sub(left, y, x + width + 1 - left, 1).fill(.{});
}

/// Tall panes get a village on the snowbank with the name in the sky over
/// it. Shorter ones keep the name alone, two rows clear of the bank, and
/// small ones a centered text mark rather than clipped block letters.
pub fn welcome(view: tui.View) !void {
    if (view.rows < 3 or view.cols == 0) return;
    const width = tui.textWidth(wordmark[0]);
    const small_width = tui.textWidth(small_wordmark[0]);
    const large = view.cols >= width + 4 and view.rows >= 12;
    const small = !large and view.cols >= small_width + 4 and view.rows >= 10;
    const mark: usize = if (large) 7 else if (small) 5 else if (view.rows >= 7) 3 else 1;
    const settled = view.cols >= 24 and view.rows >= village_rows + mark + 2;
    const firs = large and !settled and (view.cols - width) / 2 >= 12;
    const y = (view.rows - mark - if (settled) @as(usize, village_rows) else 0) / 2;
    if (settled) {
        try village(view);
        if (y >= 8) try moon(view.sub(@min(view.cols / 2 + 13, view.cols - 12), y - 8, 11, 6));
    }
    if (large or small) {
        const lines: []const []const u8 = if (large) &wordmark else &small_wordmark;
        const ice: []const u8 = if (large) &.{ 231, 195, 159, 117, 111 } else &.{ 231, 159, 117 };
        const columns = if (large) width else small_width;
        const x = (view.cols - columns) / 2;
        for (lines, ice, y..) |line, color, row| {
            try clear(view, x, row, columns);
            _ = try view.text(x, row, line, .{ .fg = .{ .indexed = color } });
        }
        if (firs) {
            try fir(view.sub(x - 10, y, 7, 5));
            try fir(view.sub(x + width + 3, y, 7, 5));
        }
    } else {
        const name = "✦ Cinnamon";
        const x = (view.cols -| tui.textWidth(name)) / 2;
        try clear(view, x, y, tui.textWidth(name));
        _ = try view.text(x, y, name, .{ .fg = tui.colors.festive_green, .bold = true });
    }
    const greeting = "Merry Christmas";
    if (mark == 1 or view.cols < greeting.len) return;
    const x = (view.cols - greeting.len) / 2;
    const row = y + mark - 1;
    const left, const right = if ((large or small) and x >= 13)
        .{ "✦ ────────  ", "  ──────── ✦" }
    else if (x >= 8)
        .{ "✦ ───  ", "  ─── ✦" }
    else
        .{ "", "" };
    const side = tui.textWidth(left);
    // Smoke can rise this far in a short pane.
    for (row - 1..row + 1) |line| try clear(view, x - side, line, greeting.len + 2 * side);
    _ = try view.text(x - side, row, left, gold);
    _ = try view.text(x, row, greeting, red);
    _ = try view.text(x + greeting.len, row, right, gold);
}

test "the Christmas greeting is one line that fits any width" {
    const testing = std.testing;
    var canvas = tui.Canvas.init(testing.allocator);
    defer canvas.deinit();
    for ([_]struct { usize, bool }{ .{ 104, true }, .{ 30, true }, .{ 8, false }, .{ 1, false } }) |case| {
        const view = try canvas.begin(.{ .cols = case[0], .rows = rows });
        try drawChristmas(view);
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try canvas.write(&out.writer);
        try testing.expect(std.mem.find(u8, out.written(), "✦") != null);
        try testing.expectEqual(case[1], std.mem.find(u8, out.written(), "Merry Christmas") != null);
    }
}

test "Christmas welcome fits its art to the pane" {
    const testing = std.testing;
    var canvas = tui.Canvas.init(testing.allocator);
    defer canvas.deinit();
    for (wordmark) |line| try testing.expectEqual(tui.textWidth(wordmark[0]), tui.textWidth(line));
    for (small_wordmark) |line| try testing.expectEqual(tui.textWidth(small_wordmark[0]), tui.textWidth(line));
    const text = "✦ Cinnamon";
    for ([_]struct { cols: usize, rows: usize, y: usize, mark: usize, name: []const u8, village: bool }{
        .{ .cols = 1100, .rows = 40, .y = 10, .mark = 7, .name = wordmark[0], .village = true },
        .{ .cols = 104, .rows = 40, .y = 10, .mark = 7, .name = wordmark[0], .village = true },
        .{ .cols = 63, .rows = 22, .y = 1, .mark = 7, .name = wordmark[0], .village = true },
        .{ .cols = 104, .rows = 21, .y = 7, .mark = 7, .name = wordmark[0], .village = false },
        .{ .cols = 58, .rows = 52, .y = 17, .mark = 5, .name = small_wordmark[0], .village = true },
        .{ .cols = 44, .rows = 20, .y = 1, .mark = 5, .name = small_wordmark[0], .village = true },
        .{ .cols = 58, .rows = 19, .y = 7, .mark = 5, .name = small_wordmark[0], .village = false },
        .{ .cols = 24, .rows = 40, .y = 12, .mark = 3, .name = text, .village = true },
        .{ .cols = 23, .rows = 40, .y = 18, .mark = 3, .name = text, .village = false },
        .{ .cols = 79, .rows = 8, .y = 2, .mark = 3, .name = text, .village = false },
        .{ .cols = 15, .rows = 8, .y = 2, .mark = 3, .name = text, .village = false },
    }) |case| {
        const view = try canvas.begin(.{ .cols = case.cols, .rows = case.rows });
        try welcome(view);
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try canvas.write(&out.writer);
        var lines = std.mem.splitScalar(u8, out.written(), '\n');
        var row: usize = 0;
        while (lines.next()) |line| : (row += 1) {
            try testing.expectEqual(row == case.y, std.mem.find(u8, line, case.name) != null);
            try testing.expectEqual(row == case.y + case.mark - 1, std.mem.find(u8, line, "Merry Christmas") != null);
            if (row == case.rows - 1) try testing.expectEqual(case.village, line.len > 0);
        }
    }
}

test "the snowbank lies in front of the village" {
    const testing = std.testing;
    var canvas = tui.Canvas.init(testing.allocator);
    defer canvas.deinit();
    const view = try canvas.begin(.{ .cols = 58, .rows = 40 });
    const ice: tui.Color = .{ .indexed = 195 };
    _ = try view.text(0, 39, "▅", .{ .fg = ice });
    _ = try view.text(1, 39, "⠁", .{ .fg = ice });
    try welcome(view);
    const bottom = canvas.cells.items[39 * 58 ..];
    try testing.expectEqualStrings("▅", canvas.bytes.items[bottom[0].start..][0..bottom[0].len]);
    try testing.expectEqual(ice, bottom[0].style.fg);
    try testing.expect(bottom[0].style.bg != .default);
    try testing.expectEqualStrings("▀", canvas.bytes.items[bottom[1].start..][0..bottom[1].len]);
}
