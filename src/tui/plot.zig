//! Horizontal bar charts for metric results.
//!
//! The source is one `label: value` line per bar, with an optional `±noise`
//! and trailing note, after optional `title:`, `unit:` and `better:` lines.
//! With `better: lower` or `better: higher` the first row is the baseline
//! and the others show their change from it. Bars always start at zero, so
//! their lengths compare honestly. Anything else rejects the whole chart
//! and Markdown shows the source.

const std = @import("std");
const canvas = @import("canvas.zig");
const terminal = @import("terminal.zig");
const widgets = @import("widgets.zig");

pub const max_bytes = 16 * 1024;
const max_rows = 40;
const max_bar = 48;
const min_bar = 6;
const gap = 2;

const Number = struct { value: f64, text: []const u8 };
const Row = struct { label: []const u8, number: Number, noise: ?Number = null, note: []const u8 = "" };
const Tone = enum { neutral, better, worse, noise };

/// A rendered chart borrows its source until the next render.
pub const BarChart = struct {
    title: []const u8 = "",
    unit: []const u8 = "",
    better: ?enum { lower, higher } = null,
    rows: [max_rows]Row = undefined,
    count: usize = 0,
    label_cols: usize = 0,
    bar_cols: usize = 0,
    value_cols: usize = 0,
    delta_cols: usize = 0,
    note_cols: usize = 0,

    /// Rows needed, or null when the source isn't a chart or can't fit.
    pub fn render(c: *BarChart, source: []const u8, cols: usize) ?usize {
        c.* = .{};
        if (source.len > max_bytes or !c.parse(source)) return null;
        var labels: usize = 0;
        for (c.rows[0..c.count]) |row| {
            var value_buf: [192]u8 = undefined;
            var delta_buf: [32]u8 = undefined;
            labels = @max(labels, terminal.textWidth(row.label));
            c.value_cols = @max(c.value_cols, terminal.textWidth(c.valueText(&value_buf, row) orelse return null));
            c.delta_cols = @max(c.delta_cols, terminal.textWidth(c.deltaText(&delta_buf, row)));
            c.note_cols = @max(c.note_cols, terminal.textWidth(row.note));
        }
        c.label_cols = @min(labels, @max(cols / 3, 1));
        c.note_cols = @min(c.note_cols, cols / 4);
        // Values stay; notes and then changes give their cells to the bars.
        if (c.fixedCols() + min_bar > cols) c.note_cols = 0;
        if (c.fixedCols() + min_bar > cols) c.delta_cols = 0;
        if (c.fixedCols() + min_bar > cols) return null;
        c.bar_cols = @min(cols - c.fixedCols(), max_bar);
        return c.count + @intFromBool(c.hasHeader());
    }

    pub fn draw(c: *const BarChart, view: canvas.View) !void {
        var y: usize = 0;
        if (c.hasHeader()) {
            var x = try widgets.drawPreview(view.sub(0, 0, view.cols, 1), c.title, .{ .bold = true });
            if (c.better) |better| {
                if (c.title.len != 0) x = terminal.textWidth(c.title) + gap;
                _ = try view.text(x, 0, if (better == .lower) "lower is better" else "higher is better", .{ .dim = true });
            }
            y = 1;
        }
        var lo: f64 = 0;
        var hi: f64 = 0;
        for (c.rows[0..c.count]) |row| {
            lo = @min(lo, row.number.value);
            hi = @max(hi, row.number.value);
        }
        for (c.rows[0..c.count]) |row| {
            const tone = c.toneOf(row);
            const style: canvas.Style = switch (tone) {
                .neutral => .{ .fg = .cyan },
                .better => .{ .fg = .green },
                .worse => .{ .fg = .red },
                .noise => .{ .dim = true },
            };
            _ = try widgets.drawPreview(view.sub(0, y, c.label_cols, 1), row.label, .{});
            var x = c.label_cols + gap;
            try drawBar(view.sub(x, y, c.bar_cols, 1), row.number.value, lo, hi, style);
            x += c.bar_cols + gap;
            var buf: [192]u8 = undefined;
            const value = c.valueText(&buf, row) orelse "";
            _ = try view.text(x + c.value_cols - terminal.textWidth(value), y, value, .{});
            x += c.value_cols + gap;
            if (c.delta_cols != 0) {
                const delta = c.deltaText(&buf, row);
                _ = try view.text(x + c.delta_cols - terminal.textWidth(delta), y, delta, style);
                x += c.delta_cols + gap;
            }
            if (c.note_cols != 0) _ = try widgets.drawPreview(view.sub(x, y, c.note_cols, 1), row.note, .{ .dim = true });
            y += 1;
        }
    }

    fn hasHeader(c: *const BarChart) bool {
        return c.title.len != 0 or c.better != null;
    }

    fn fixedCols(c: *const BarChart) usize {
        var total = c.label_cols + gap + gap + c.value_cols;
        if (c.delta_cols != 0) total += gap + c.delta_cols;
        if (c.note_cols != 0) total += gap + c.note_cols;
        return total;
    }

    fn valueText(c: *const BarChart, buf: []u8, row: Row) ?[]const u8 {
        const attached = std.mem.eql(u8, c.unit, "%") or std.mem.eql(u8, c.unit, "x");
        const space = if (c.unit.len == 0 or attached) "" else " ";
        if (row.noise) |noise| {
            return std.fmt.bufPrint(buf, "{s} ±{s}{s}{s}", .{ row.number.text, noise.text, space, c.unit }) catch null;
        }
        return std.fmt.bufPrint(buf, "{s}{s}{s}", .{ row.number.text, space, c.unit }) catch null;
    }

    /// Change from the first row, or nothing when a percentage would mislead.
    fn deltaText(c: *const BarChart, buf: []u8, row: Row) []const u8 {
        const base = c.rows[0].number.value;
        if (c.better == null or base == 0 or row.label.ptr == c.rows[0].label.ptr) return "";
        const percent = (row.number.value - base) / @abs(base) * 100;
        if (!(@abs(percent) < 100_000)) return "";
        const sign = if (percent > 0) "+" else if (percent < 0) "-" else "";
        return std.fmt.bufPrint(buf, "{s}{d:.1}%", .{ sign, @abs(percent) }) catch "";
    }

    fn toneOf(c: *const BarChart, row: Row) Tone {
        const better = c.better orelse return .neutral;
        const base = c.rows[0];
        if (row.label.ptr == base.label.ptr) return .neutral;
        const change = row.number.value - base.number.value;
        const noise = @max(if (row.noise) |n| n.value else 0, if (base.noise) |n| n.value else 0);
        if (@abs(change) <= noise) return .noise;
        return if ((change < 0) == (better == .lower)) .better else .worse;
    }

    fn parse(c: *BarChart, source: []const u8) bool {
        var lines = std.mem.splitScalar(u8, source, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0) continue;
            if (c.count == 0) {
                if (directive(line, "title:")) |text| {
                    c.title = text;
                    continue;
                }
                if (directive(line, "unit:")) |text| {
                    c.unit = text;
                    continue;
                }
                if (directive(line, "better:")) |text| {
                    c.better = if (std.ascii.eqlIgnoreCase(text, "lower"))
                        .lower
                    else if (std.ascii.eqlIgnoreCase(text, "higher"))
                        .higher
                    else
                        return false;
                    continue;
                }
            }
            if (c.count == max_rows) return false;
            c.rows[c.count] = c.parseRow(line) orelse return false;
            c.count += 1;
        }
        return c.count != 0;
    }

    /// Labels may hold colons of their own, so the value starts at the
    /// first one that a complete number follows.
    fn parseRow(c: *BarChart, line: []const u8) ?Row {
        var at: usize = 0;
        while (std.mem.findScalarPos(u8, line, at, ':')) |colon| {
            at = colon + 1;
            const label = std.mem.trim(u8, line[0..colon], " \t");
            if (terminal.textWidth(label) == 0) continue;
            var rest = std.mem.trimStart(u8, line[at..], " \t");
            const number = c.takeNumber(&rest) orelse continue;
            var row: Row = .{ .label = label, .number = number };
            for ([_][]const u8{ "±", "+/-", "+-" }) |mark| {
                if (!std.mem.startsWith(u8, rest, mark)) continue;
                rest = std.mem.trimStart(u8, rest[mark.len..], " \t");
                row.noise = c.takeNumber(&rest) orelse return null;
                if (row.noise.?.value < 0) return null;
                break;
            }
            row.note = rest;
            return row;
        }
        return null;
    }

    /// A number with its unit, if written. The first row can name the unit
    /// that way; a different one later rejects the chart, since bars in
    /// mixed units would lie.
    fn takeNumber(c: *BarChart, rest: *[]const u8) ?Number {
        const s = rest.*;
        var digits: [64]u8 = undefined;
        var n: usize = 0;
        var end: usize = 0;
        while (end < s.len) : (end += 1) {
            const ch = s[end];
            const sign = (ch == '-' or ch == '+') and (end == 0 or s[end - 1] == 'e' or s[end - 1] == 'E');
            const exponent = (ch == 'e' or ch == 'E') and end != 0 and end + 1 < s.len and
                (std.ascii.isDigit(s[end + 1]) or s[end + 1] == '-' or s[end + 1] == '+');
            if (ch == ',' and end != 0 and end + 1 < s.len and std.ascii.isDigit(s[end + 1])) continue;
            if (!std.ascii.isDigit(ch) and ch != '.' and !sign and !exponent) break;
            if (n == digits.len) return null;
            digits[n] = ch;
            n += 1;
        }
        if (n == 0) return null;
        const value = std.fmt.parseFloat(f64, digits[0..n]) catch return null;
        if (!(@abs(value) < 1e300)) return null;
        var tail = s[end..];
        const suffix = tail[0 .. std.mem.findAny(u8, tail, " \t±+") orelse tail.len];
        if (suffix.len != 0) {
            if (c.count == 0 and c.unit.len == 0) {
                if (!std.ascii.isAlphabetic(suffix[0]) and suffix[0] != '%' and suffix[0] < 0x80) return null;
                c.unit = suffix;
            } else if (!std.mem.eql(u8, suffix, c.unit)) return null;
            tail = tail[suffix.len..];
        } else {
            const spaced = std.mem.trimStart(u8, tail, " \t");
            if (c.unit.len != 0 and std.mem.startsWith(u8, spaced, c.unit)) {
                const after = spaced[c.unit.len..];
                if (after.len == 0 or after[0] == ' ' or after[0] == '\t') tail = after;
            }
        }
        rest.* = std.mem.trimStart(u8, tail, " \t");
        return .{ .value = value, .text = s[0..end] };
    }
};

fn directive(line: []const u8, name: []const u8) ?[]const u8 {
    if (!std.ascii.startsWithIgnoreCase(line, name)) return null;
    return std.mem.trim(u8, line[name.len..], " \t");
}

/// Eighth blocks give positive bars their fine end. Negative ones grow
/// left from a shared zero in whole cells.
fn drawBar(view: canvas.View, value: f64, lo: f64, hi: f64, style: canvas.Style) !void {
    if (value == 0 or view.cols == 0) return;
    const range = hi - lo;
    const cols: f64 = @floatFromInt(view.cols);
    var zero: usize = @round(-lo / range * cols);
    if (lo < 0) zero = @max(zero, 1);
    if (hi > 0) zero = @min(zero, view.cols - 1);
    if (value < 0) {
        const cells: usize = @round(value / lo * @as(f64, @floatFromInt(zero)));
        for (zero - @max(cells, 1)..zero) |x| _ = try view.text(x, 0, "█", style);
        return;
    }
    const room: f64 = @floatFromInt((view.cols - zero) * 8);
    const wanted: usize = @round(value / hi * room);
    const eighths = @max(wanted, 1);
    for (0..eighths / 8) |x| _ = try view.text(zero + x, 0, "█", style);
    const parts = [_][]const u8{ "", "▏", "▎", "▍", "▌", "▋", "▊", "▉" };
    if (eighths % 8 != 0) _ = try view.text(zero + eighths / 8, 0, parts[eighths % 8], style);
}

fn rendered(source: []const u8, cols: usize) !?[]u8 {
    var chart: BarChart = .{};
    const rows = chart.render(source, cols) orelse return null;
    var surface = canvas.Canvas.init(std.testing.allocator);
    defer surface.deinit();
    try chart.draw(try surface.begin(.{ .cols = cols, .rows = rows }));
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    errdefer out.deinit();
    try surface.write(&out.writer);
    return try out.toOwnedSlice();
}

test "bar charts scale from zero and compare with the baseline" {
    const t = std.testing;
    const source = "title: Parse time\nunit: ms\nbetter: lower\nbaseline: 100 ±3\nsimd: 50 ±2 kept\nutf8: 101 dropped\nslow: 150 dropped";
    const chart = (try rendered(source, 80)).?;
    defer t.allocator.free(chart);
    for ([_][]const u8{ "Parse time", "lower is better", "100 ±3 ms", "\x1b[32m-50.0%", "\x1b[2m+1.0%", "\x1b[31m+50.0%", "kept" }) |wanted| {
        try t.expect(std.mem.find(u8, chart, wanted) != null);
    }
    var bars: [4]usize = undefined;
    var lines = std.mem.splitScalar(u8, chart, '\n');
    _ = lines.next();
    for (&bars) |*bar| bar.* = std.mem.count(u8, lines.next().?, "█");
    try t.expect(bars[1] * 3 <= bars[3] and bars[3] <= bars[1] * 3 + 3);

    // Narrow terminals drop notes and changes before the chart itself.
    const narrow = (try rendered(source, 30)).?;
    defer t.allocator.free(narrow);
    try t.expect(std.mem.find(u8, narrow, "kept") == null);
    try t.expect(std.mem.find(u8, narrow, "50 ±2 ms") != null);
    try t.expect(try rendered(source, 12) == null);
}

test "bar chart rows take units, colons, separators and negatives" {
    const t = std.testing;
    const chart = (try rendered("a.zig:parse: 1,200ms\nb: -300ms\nc: 0ms", 60)).?;
    defer t.allocator.free(chart);
    try t.expect(std.mem.find(u8, chart, "a.zig:parse") != null);
    try t.expect(std.mem.find(u8, chart, "1,200 ms") != null);
    try t.expect(std.mem.find(u8, chart, "-300 ms") != null);
    // Without `better`, no row is a baseline.
    try t.expect(std.mem.find(u8, chart, "%") == null);
}

test "bar charts keep doubtful sources as text" {
    for ([_][]const u8{
        "",
        "title: only a title",
        "a: fast",
        "a: 3ms\nb: 2s",
        "a: 1.2.3",
        "a: 10/12",
        "a: nan",
        "a: 1e999",
        "better: maybe\na: 1",
        "a: 1 ±-2",
    }) |source| try std.testing.expect(try rendered(source, 80) == null);

    var many: std.ArrayList(u8) = .empty;
    defer many.deinit(std.testing.allocator);
    for (0..max_rows + 1) |_| try many.appendSlice(std.testing.allocator, "a: 1\n");
    try std.testing.expect(try rendered(many.items, 80) == null);
}
