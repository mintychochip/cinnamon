//! The parts a Markdown table is drawn from. `Cells` splits a source row,
//! `badge` and `isNumber` read what a cell means, and `Grid` lays styled
//! cells out in columns, or as cards where the columns can't fit.

const std = @import("std");
const canvas = @import("canvas.zig");
const terminal = @import("terminal.zig");
const widgets = @import("widgets.zig");
const Span = widgets.Span;

pub const max_bytes = 64 * 1024;
pub const max_columns = 24;
const gap = 2;
/// Words up to this long stay whole; a column can't be squeezed below them.
const max_word = 16;
const min_card = 16;
const rule_style: canvas.Style = .{ .dim = true };

/// The cells of one source row, trimmed. A pipe that's escaped or inside a
/// code span belongs to its cell, and the last column keeps any excess, so
/// a miscounted row loses no text.
pub const Cells = struct {
    rest: ?[]const u8,
    left: usize,

    pub fn init(line: []const u8, limit: usize) Cells {
        var s = std.mem.trim(u8, line, " \t\r");
        if (s.len > 0 and s[0] == '|') s = s[1..];
        if (s.len > 0 and s[s.len - 1] == '|' and !escaped(s, s.len - 1)) s = s[0 .. s.len - 1];
        return .{ .rest = s, .left = limit };
    }

    pub fn next(c: *Cells) ?[]const u8 {
        const s = c.rest orelse return null;
        if (c.left == 0) return null;
        c.left -= 1;
        const end = pipe(s) orelse {
            c.rest = null;
            return std.mem.trim(u8, s, " \t");
        };
        if (c.left == 0) return std.mem.trim(u8, std.mem.trimEnd(u8, s, " \t|"), " \t");
        c.rest = s[end + 1 ..];
        return std.mem.trim(u8, s[0..end], " \t");
    }

    fn escaped(s: []const u8, at: usize) bool {
        var n: usize = 0;
        while (n < at and s[at - n - 1] == '\\') n += 1;
        return n % 2 == 1;
    }

    fn pipe(s: []const u8) ?usize {
        var i: usize = 0;
        while (i < s.len) switch (s[i]) {
            '|' => return i,
            '\\' => i += 2,
            '`' => {
                const n = ticks(s, i);
                i += n;
                var at = i;
                while (std.mem.findScalarPos(u8, s, at, '`')) |close| {
                    const run = ticks(s, close);
                    at = close + run;
                    if (run == n) {
                        i = at;
                        break;
                    }
                }
            },
            else => i += 1,
        };
        return null;
    }

    fn ticks(s: []const u8, at: usize) usize {
        var i = at;
        while (i < s.len and s[i] == '`') i += 1;
        return i - at;
    }
};

/// What a separator cell such as `:---:` asks for; null leaves it open.
pub fn alignmentOf(cell: []const u8) ?widgets.Alignment {
    if (cell.len == 0) return null;
    const left = cell[0] == ':';
    const right = cell[cell.len - 1] == ':';
    if (left and right) return .center;
    return if (right) .end else if (left) .start else null;
}

pub const Badge = struct { text: []const u8, style: canvas.Style, rest: []const u8 = "" };

/// A status cell. Emoji marks become one-cell glyphs in a colour, since
/// terminals disagree about how wide the emoji are.
pub fn badge(cell: []const u8) ?Badge {
    const Mark = struct { []const u8, []const u8, canvas.Style };
    const green: canvas.Style = .{ .fg = .green, .bold = true };
    const red: canvas.Style = .{ .fg = .red, .bold = true };
    const yellow: canvas.Style = .{ .fg = .yellow, .bold = true };
    for ([_]Mark{
        .{ "✅", "✓", green },
        .{ "✔", "✓", green },
        .{ "✓", "✓", green },
        .{ "❌", "✗", red },
        .{ "✖", "✗", red },
        .{ "✗", "✗", red },
        .{ "✘", "✗", red },
        .{ "⚠", "!", yellow },
        .{ "◐", "◐", yellow },
        .{ "🟡", "◐", yellow },
    }) |mark| if (std.mem.startsWith(u8, cell, mark[0])) {
        var rest = cell[mark[0].len..];
        if (std.mem.startsWith(u8, rest, "\u{fe0f}")) rest = rest[3..];
        return .{ .text = mark[1], .style = mark[2], .rest = rest };
    };
    for ([_][]const u8{ "partial", "partially" }) |word| {
        if (std.ascii.eqlIgnoreCase(cell, word)) return .{ .text = cell, .style = .{ .fg = .yellow } };
    }
    if (isBlank(cell) and cell.len > 0) return .{ .text = cell, .style = .{ .dim = true } };
    return null;
}

/// A cell that says there's nothing to say.
pub fn isBlank(cell: []const u8) bool {
    for ([_][]const u8{ "", "-", "–", "—", "n/a" }) |word| if (std.ascii.eqlIgnoreCase(cell, word)) return true;
    return false;
}

/// One quantity, with an optional sign, currency and short unit. Columns
/// of these line up on the right.
pub fn isNumber(cell: []const u8) bool {
    var s = std.mem.trim(u8, cell, "*`_ ");
    for ([_][]const u8{ "~", "≈", "<", ">", "+", "-", "−", "$", "€", "£" }) |sign| {
        if (std.mem.startsWith(u8, s, sign)) s = s[sign.len..];
    }
    if (s.len == 0 or !std.ascii.isDigit(s[0])) return false;
    var dots: usize = 0;
    var i: usize = 0;
    while (i < s.len and (std.ascii.isDigit(s[i]) or s[i] == '.' or s[i] == ',')) : (i += 1) dots += @intFromBool(s[i] == '.');
    if (dots > 1) return false;
    const unit = std.mem.trimStart(u8, s[i..], " ");
    if (std.mem.eql(u8, unit, "%") or std.mem.eql(u8, unit, "×") or std.mem.eql(u8, unit, "µs")) return true;
    if (unit.len > 3) return false;
    for (unit) |c| if (!std.ascii.isAlphabetic(c)) return false;
    return true;
}

/// Styled cells in rows of `count`, the first row being the header. Fill it
/// with `reset` and `add`, then `layout` picks a shape for the width. It
/// borrows the spans until the next reset.
pub const Grid = struct {
    cells: std.ArrayList(Cell) = .empty,
    columns: [max_columns]Column = @splat(.{}),
    count: usize = 0,
    spans: []const Span = &.{},
    cards: bool = false,
    /// Rules between rows, once some row takes several lines.
    ruled: bool = false,

    const Cell = struct { start: usize, end: usize };
    const Column = struct { alignment: widgets.Alignment = .start, width: usize = 0, min: usize = 0 };
    const Extent = struct { line: usize = 0, word: usize = 0 };

    pub fn deinit(g: *Grid, gpa: std.mem.Allocator) void {
        g.cells.deinit(gpa);
    }

    pub fn reset(g: *Grid, count: usize) void {
        std.debug.assert(count > 0 and count <= max_columns);
        g.cells.clearRetainingCapacity();
        g.columns = @splat(.{});
        g.count = count;
        g.spans = &.{};
    }

    /// The next cell, as a range of the spans `layout` will be given.
    pub fn add(g: *Grid, gpa: std.mem.Allocator, start: usize, end: usize) !void {
        try g.cells.append(gpa, .{ .start = start, .end = end });
    }

    /// Rows needed at `cols`, or null when neither shape fits.
    pub fn layout(g: *Grid, spans: []const Span, cols: usize) ?usize {
        g.spans = spans;
        g.cards = false;
        g.ruled = false;
        const columns = g.columns[0..g.count];
        for (g.cells.items, 0..) |_, i| {
            const column = &columns[i % g.count];
            const size = extent(g.at(i));
            column.width = @max(column.width, @min(size.line, cols), 1);
            column.min = @max(column.min, @min(size.word, max_word), 1);
        }
        const gaps = gap * (g.count - 1);
        var least = gaps;
        var total = gaps;
        for (columns) |column| {
            least += column.min;
            total += column.width;
        }
        if (least > cols) return g.layoutCards(cols);
        // The widest column gives way first, so short ones stay whole.
        while (total > cols) : (total -= 1) {
            var widest: ?*Column = null;
            for (columns) |*column| if (column.width > column.min) {
                if (widest == null or column.width > widest.?.width) widest = column;
            };
            widest.?.width -= 1;
        }
        var rows: usize = 1; // under the header
        for (0..g.rowCount()) |r| {
            const height = g.rowHeight(r);
            if (r > 0 and height > 1) g.ruled = true;
            rows += height;
        }
        if (g.ruled) rows += g.rowCount() -| 2;
        return rows;
    }

    pub fn draw(g: *const Grid, view: canvas.View) !void {
        if (g.cards) return g.drawCards(view);
        var y: usize = 0;
        for (0..g.rowCount()) |r| {
            if (y >= view.rows) return;
            const height = g.rowHeight(r);
            var x: usize = 0;
            for (g.columns[0..g.count], 0..) |column, c| {
                const options: widgets.TextOptions = .{ .alignment = column.alignment };
                _ = try widgets.drawSpans(view.sub(x, y, column.width, height), g.at(r * g.count + c), options);
                x += column.width + gap;
            }
            y += height;
            if (r == 0 or (g.ruled and r + 1 < g.rowCount())) {
                x = 0;
                for (g.columns[0..g.count]) |column| {
                    try rule(view.sub(x, y, column.width, 1), if (r == 0) "━" else "─");
                    x += column.width + gap;
                }
                y += 1;
            }
        }
    }

    // One card per row: its first cell as the title, then a line for each
    // other cell beside its header.

    fn layoutCards(g: *Grid, cols: usize) ?usize {
        if (cols < min_card or g.rowCount() < 2) return null;
        g.cards = true;
        var label: usize = 1;
        for (1..g.count) |c| label = @max(label, extent(g.at(c)).line);
        g.columns[0].width = @min(label, cols * 2 / 5);
        var rows = g.rowCount() - 2;
        for (1..g.rowCount()) |r| for (0..g.count) |c| {
            rows += g.fieldHeight(r, c, cols);
        };
        return rows;
    }

    fn drawCards(g: *const Grid, view: canvas.View) !void {
        const label = g.columns[0].width;
        const indent = label + gap;
        var y: usize = 0;
        for (1..g.rowCount()) |r| {
            if (r > 1) {
                try rule(view.sub(0, y, view.cols, 1), "─");
                y += 1;
            }
            for (0..g.count) |c| {
                if (y >= view.rows) return;
                const height = g.fieldHeight(r, c, view.cols);
                const cell = g.at(r * g.count + c);
                if (c == 0) {
                    _ = try widgets.drawSpans(view.sub(0, y, view.cols, height), cell, .{});
                } else if (height > 0) {
                    _ = try widgets.drawSpans(view.sub(0, y, label, height), g.at(c), .{});
                    for (0..height) |line| view.paint(0, y + line, label, rule_style);
                    _ = try widgets.drawSpans(view.sub(indent, y, view.cols, height), cell, .{});
                }
                y += height;
            }
        }
    }

    /// An empty cell needs no line of its own in a card.
    fn fieldHeight(g: *const Grid, r: usize, c: usize, cols: usize) usize {
        const cell = g.at(r * g.count + c);
        if (c == 0) return @max(1, widgets.measureSpans(cols, cell, .{}));
        const label = g.columns[0].width;
        const value = widgets.measureSpans(cols - label - gap, cell, .{});
        return if (value == 0) 0 else @max(value, widgets.measureSpans(label, g.at(c), .{}));
    }

    fn rowCount(g: *const Grid) usize {
        return g.cells.items.len / g.count;
    }

    fn rowHeight(g: *const Grid, r: usize) usize {
        var height: usize = 1;
        for (g.columns[0..g.count], 0..) |column, c| {
            height = @max(height, widgets.measureSpans(column.width, g.at(r * g.count + c), .{}));
        }
        return height;
    }

    fn at(g: *const Grid, i: usize) []const Span {
        const cell = g.cells.items[i];
        return g.spans[cell.start..cell.end];
    }

    fn rule(view: canvas.View, glyph: []const u8) !void {
        for (0..view.cols) |x| _ = try view.text(x, 0, glyph, rule_style);
    }

    /// The longest line and the longest word, across span boundaries.
    fn extent(spans: []const Span) Extent {
        var most: Extent = .{};
        var now: Extent = .{};
        for (spans) |span| {
            var i: usize = 0;
            while (i < span.text.len) {
                const g = terminal.nextVisible(span.text, &i) orelse {
                    if (i < span.text.len) now = .{};
                    i += 1;
                    continue;
                };
                now.line += g.width;
                const c = span.text[g.start];
                now.word = if (c == ' ' or c == '\t') 0 else now.word + g.width;
                most = .{ .line = @max(most.line, now.line), .word = @max(most.word, now.word) };
            }
        }
        return most;
    }
};

test "cells keep escaped and quoted pipes, and the last one keeps the excess" {
    const t = std.testing;
    var cells = Cells.init("| a \\| b | `x|y` |  | c | d |", 4);
    for ([_][]const u8{ "a \\| b", "`x|y`", "", "c | d" }) |wanted| try t.expectEqualStrings(wanted, cells.next().?);
    try t.expect(cells.next() == null);
    var open = Cells.init("a | `b", 3);
    try t.expectEqualStrings("a", open.next().?);
    try t.expectEqualStrings("`b", open.next().?);
    try t.expect(open.next() == null);
}

test "cells read as badges and numbers" {
    const t = std.testing;
    try t.expectEqualStrings("✓", badge("✅").?.text);
    try t.expectEqualStrings(" slow", badge("⚠️ slow").?.rest);
    const half = badge("◐ source only").?;
    try t.expectEqualStrings("◐", half.text);
    try t.expectEqualStrings(" source only", half.rest);
    try t.expect(half.style.fg == .yellow);
    try t.expect(badge("Partial") != null and badge("n/a") != null);
    try t.expect(badge("plain") == null and badge("") == null);
    for ([_][]const u8{ "12", "-3.5%", "**1,200 ms**", "$4.20", "2x", "~10k" }) |s| try t.expect(isNumber(s));
    for ([_][]const u8{ "", "1.2.3", "2026-01-02", "3 of 5", "v2" }) |s| try t.expect(!isNumber(s));
}
