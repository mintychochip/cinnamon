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

const plot_cols = 14;
const plot_rows = 7;
/// Raster width of the picture: enough for sharp edges on dense displays.
const pixels = 336;

/// Draws one model's radar at a time, rasterizing only when it changes.
/// Real pixels where the terminal has them, half-blocks elsewhere.
pub const Chart = struct {
    gpa: std.mem.Allocator,
    graphics: bool,
    image: tui.Svg,
    picture: ?tui.Picture = null,
    shown: ?Scores = null,

    pub fn init(gpa: std.mem.Allocator, graphics: bool) Chart {
        return .{ .gpa = gpa, .graphics = graphics, .image = tui.Svg.init(gpa) };
    }

    pub fn deinit(c: *Chart) void {
        if (c.picture) |*p| p.deinit();
        c.image.deinit();
    }

    pub fn draw(c: *Chart, view: tui.View, scores: Scores) !void {
        const v = view.sub(0, (view.rows - rows) / 2, cols, rows);
        try drawLabels(v, scores);
        if (c.shown == null or !std.meta.eql(c.shown.?, scores)) try c.build(scores);
        const plot = v.sub(7, 3, plot_cols, plot_rows);
        if (c.picture) |*p| try p.draw(plot) else try c.image.draw(plot);
    }

    fn build(c: *Chart, scores: Scores) !void {
        c.shown = null;
        var buf: [2048]u8 = undefined;
        const source = try svg(&buf, scores, c.graphics);
        const size: tui.Size = if (c.graphics) .{ .cols = pixels, .rows = pixels / 2 } else .{ .cols = plot_cols, .rows = plot_rows };
        _ = try c.image.render(source, size);
        if (c.graphics) {
            const raster = (try c.image.toRaster(c.gpa)).?;
            // The same ID replaces the last model's pixels in the terminal.
            const id = if (c.picture) |*p| p.id else tui.picture.imageId();
            if (c.picture) |*p| p.deinit();
            c.picture = .{
                .gpa = c.gpa,
                .raster = .{ .width = raster.width, .height = raster.height, .rgba = raster.rgba },
                .id = id,
                .graphics = true,
            };
        }
        c.shown = scores;
    }
};

/// The colours are mid-tones because neither path can ask the terminal
/// for its background. `fine` adds detail that half-blocks can't hold.
fn svg(buf: []u8, scores: Scores, fine: bool) ![]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    try w.writeAll("<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 160 160\">");
    try w.writeAll(if (fine)
        \\<polygon points="80,8 152,80 80,152 8,80" fill="#6f8585" fill-opacity="0.12" stroke="#6f8585" stroke-width="2"/>
        \\<path d="M80 44L116 80L80 116L44 80ZM80 8V152M8 80H152" fill="none" stroke="#6f8585" stroke-opacity="0.5"/>
    else
        \\<polygon points="80,8 152,80 80,152 8,80" fill="none" stroke="#6f8585" stroke-width="8"/>
    );
    const directions = [4][2]f32{ .{ 0, -1 }, .{ 1, 0 }, .{ 0, 1 }, .{ -1, 0 } };
    var points: [4][2]f32 = undefined;
    for (&points, scores, directions) |*p, score, d| {
        const radius = @as(f32, @floatFromInt(score)) * 0.72;
        p.* = .{ 80 + d[0] * radius, 80 + d[1] * radius };
    }
    try w.writeAll("<polygon points=\"");
    for (points) |p| try w.print("{d:.2},{d:.2} ", .{ p[0], p[1] });
    try w.print("\" fill=\"#35b3cb\" fill-opacity=\"{s}\" stroke=\"#35b3cb\" stroke-width=\"{d}\" stroke-linejoin=\"round\"/>", .{
        if (fine) "0.4" else "1", @as(u8, if (fine) 4 else 8),
    });
    if (fine) for (points) |p| try w.print("<circle cx=\"{d:.2}\" cy=\"{d:.2}\" r=\"5\" fill=\"#35b3cb\"/>", .{ p[0], p[1] });
    try w.writeAll("</svg>");
    return w.buffered();
}

fn centered(view: tui.View, y: usize, text: []const u8, style: tui.Style) !void {
    _ = try view.text((view.cols - text.len) / 2, y, text, style);
}

fn drawLabels(v: tui.View, scores: Scores) !void {
    try centered(v, 0, "Artificial Analysis", .{ .bold = true });
    try centered(v, 1, "Percentiles / 100", dim);
    var buf: [32]u8 = undefined;
    try centered(v, 2, try std.fmt.bufPrint(&buf, "Intelligence {d}", .{scores[0]}), accent);
    try centered(v, 10, try std.fmt.bufPrint(&buf, "Low cost {d}", .{scores[2]}), accent);
    try centered(v, 11, "Higher is better", dim);
    for ([_][]const u8{ "Low lag", "Speed" }, [_]u8{ scores[3], scores[1] }, [_]usize{ 0, 21 }) |label, value, x| {
        const side = v.sub(x, 5, if (x == 0) 7 else 6, 2);
        try centered(side, 0, label, accent);
        try centered(side, 1, try std.fmt.bufPrint(&buf, "{d}", .{value}), accent);
    }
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
    for ([_]bool{ false, true }) |graphics| {
        var chart = Chart.init(t.allocator, graphics);
        defer chart.deinit();
        // A repeat reuses the raster; another model replaces it in place.
        for ([_]Scores{ .{ 98, 32, 0, 0 }, .{ 0, 0, 0, 0 }, .{ 100, 0, 100, 25 }, .{ 100, 0, 100, 25 } }) |scores| {
            const id = if (chart.picture) |p| p.id else null;
            const view = try canvas.begin(.{ .cols = cols, .rows = rows });
            try chart.draw(view, scores);
            if (id) |old| try t.expectEqual(old, chart.picture.?.id);
        }
        var out: std.Io.Writer.Allocating = .init(t.allocator);
        defer out.deinit();
        try canvas.write(&out.writer);
        for ([_][]const u8{ "Intelligence 100", "Artificial Analysis", "Low lag", "Speed" }) |text|
            try t.expect(std.mem.find(u8, out.written(), text) != null);
        try t.expectEqual(graphics, std.mem.find(u8, out.written(), "\x1b_Ga=t") != null);
        try t.expectEqual(graphics, std.mem.find(u8, out.written(), "\u{10eeee}") != null);
    }
}
