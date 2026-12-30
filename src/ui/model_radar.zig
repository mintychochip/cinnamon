//! Clockwise from top: intelligence, throughput, low cost, low latency.
const std = @import("std");
const tui = @import("tui");
const data = @embedFile("model_radar.tsv");
const Scores = [4]u8;
pub const cols = 27;
pub const rows = 12;
const dim: tui.Style = .{ .dim = true };
const accent: tui.Style = .{ .fg = .cyan, .bold = true };

pub fn lookup(entry: []const u8) ?Scores {
    // Picker entries may include both a provider and a publisher namespace.
    const model = entry[if (std.mem.findScalarLast(u8, entry, '/')) |i| i + 1 else 0..];
    var buf: [128]u8 = undefined;
    if (model.len == 0 or model.len > buf.len) return null;
    for (model, 0..) |c, i| buf[i] = if (c == '.') '-' else std.ascii.toLower(c);
    var lines = std.mem.tokenizeScalar(u8, data, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.splitScalar(u8, line, '\t');
        if (!std.mem.eql(u8, fields.first(), buf[0..model.len])) continue;
        var scores: Scores = undefined;
        for (&scores) |*score| {
            score.* = std.fmt.parseInt(u8, fields.next() orelse return null, 10) catch return null;
            if (score.* > 100) return null;
        }
        return scores;
    }
    return null;
}

// A 25-dot diamond on a 13 x 7 cell Braille canvas.
const Point = struct { x: i32, y: i32 };
const Plot = struct {
    cells: [7][13]u8 = @splat(@splat(0)),

    fn line(p: *Plot, a: Point, b: Point) void {
        const dx = b.x - a.x;
        const dy = b.y - a.y;
        const steps: i32 = @intCast(@max(1, @abs(dx), @abs(dy)));
        var i: i32 = 0;
        while (i <= steps) : (i += 1) {
            const x: usize = @intCast(a.x + @divTrunc(dx * i, steps));
            const y: usize = @intCast(a.y + @divTrunc(dy * i, steps));
            const dots = [4][2]u8{ .{ 1, 8 }, .{ 2, 16 }, .{ 4, 32 }, .{ 64, 128 } };
            p.cells[y / 4][x / 2] |= dots[y % 4][x % 2];
        }
    }

    fn polygon(p: *Plot, scores: Scores) void {
        const directions = [_]Point{ .{ .x = 0, .y = -1 }, .{ .x = 1, .y = 0 }, .{ .x = 0, .y = 1 }, .{ .x = -1, .y = 0 } };
        var points: [4]Point = undefined;
        for (&points, scores, directions) |*pt, score, d| {
            const radius = @divTrunc(@as(i32, score) * 12 + 50, 100);
            pt.* = .{ .x = 12 + d.x * radius, .y = 13 + d.y * radius };
    }
        for (points, 0..) |pt, i| p.line(pt, points[(i + 1) % 4]);
    }
};

fn centered(view: tui.View, y: usize, text: []const u8, style: tui.Style) !void {
    _ = try view.text((view.cols - text.len) / 2, y, text, style);
}

pub fn draw(view: tui.View, scores: Scores) !void {
    const v = view.sub(0, (view.rows - rows) / 2, cols, rows);
    try centered(v, 0, "Artificial Analysis", .{ .bold = true });
    try centered(v, 1, "Percentiles / 100", dim);
    var buf: [32]u8 = undefined;
    try centered(v, 2, try std.fmt.bufPrint(&buf, "Intelligence {d}", .{scores[0]}), accent);
    try centered(v, 10, try std.fmt.bufPrint(&buf, "Low cost {d}", .{scores[2]}), accent);
    try centered(v, 11, "Higher is better", dim);
    for ([_][]const u8{ "Low lag", "Speed" }, [_]u8{ scores[3], scores[1] }, [_]usize{ 0, 20 }) |label, value, x| {
        const side = v.sub(x, 5, 7, 2);
        try centered(side, 0, label, accent);
        try centered(side, 1, try std.fmt.bufPrint(&buf, "{d}", .{value}), accent);
    }
    var grid: Plot = .{};
    grid.polygon(@splat(100));
    grid.line(.{ .x = 0, .y = 13 }, .{ .x = 24, .y = 13 });
    grid.line(.{ .x = 12, .y = 1 }, .{ .x = 12, .y = 25 });
    var shape: Plot = .{};
    shape.polygon(scores);
    for (shape.cells, 0..) |row, y| for (row, 0..) |mask, x| {
        const bits = if (mask != 0) mask else grid.cells[y][x];
        if (bits == 0) continue;
        const len = try std.unicode.utf8Encode(0x2800 + @as(u21, bits), &buf);
        _ = try v.text(7 + x, 3 + y, buf[0..len], if (mask != 0) accent else dim);
    };
}

test "embedded ranks resolve through provider namespaces and draw at full scale" {
    const t = std.testing;
    var lines = std.mem.tokenizeScalar(u8, data, '\n');
    while (lines.next()) |line| {
        const key = line[0..std.mem.findScalar(u8, line, '\t').?];
        var buf: [192]u8 = undefined;
        const entry = try std.fmt.bufPrint(&buf, "provider/publisher/{s}", .{key});
        try t.expectEqual(lookup(key).?, lookup(entry).?);
    }
    try t.expect(lookup("auto") == null);
    var canvas = tui.Canvas.init(t.allocator);
    defer canvas.deinit();
            const view = try canvas.begin(.{ .cols = cols, .rows = rows });
    try draw(view, .{ 100, 0, 100, 25 });
        var out: std.Io.Writer.Allocating = .init(t.allocator);
        defer out.deinit();
        try canvas.write(&out.writer);
    try t.expect(std.mem.find(u8, out.written(), "Intelligence 100") != null);
    try t.expect(std.mem.find(u8, out.written(), "Artificial Analysis") != null);
    }
