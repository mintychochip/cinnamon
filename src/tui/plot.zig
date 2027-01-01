//! Horizontal bar charts and Braille line charts for metric results.
//!
//! The source is one `label: value` line per point, with an optional `±noise`
//! and trailing note, after optional `type: bar|line`, `title:`, `unit:` and
//! `better:` lines. With `better: lower` or `better: higher` the first row is
//! the baseline and the others show their change from it. Bars and non-negative
//! lines start at zero, so their scales compare honestly. Anything else rejects
//! the whole chart and Markdown shows the source.

const std = @import("std");
const canvas = @import("canvas.zig");
const colors = @import("colors.zig");
const terminal = @import("terminal.zig");
const widgets = @import("widgets.zig");

pub const max_bytes = 16 * 1024;
const max_rows = 40;
const max_bar = 48;
const min_bar = 6;
const max_line_cols = 96;
const min_line_cols = 10;
const gap = 2;

pub const Kind = enum { bar, line };
const Number = struct { value: f64, text: []const u8 };
const Row = struct { label: []const u8, number: Number, noise: ?Number = null, note: []const u8 = "" };
const Tone = enum { neutral, better, worse, noise };

const braille_bits = [4][2]u8{
    .{ 0x01, 0x08 },
    .{ 0x02, 0x10 },
    .{ 0x04, 0x20 },
    .{ 0x40, 0x80 },
};

pub const Options = struct {
    show_header: bool = true,
    bg: ?canvas.Color = null,
    track: bool = false,
    area_fill: bool = false,
    grid: bool = false,
    headline: bool = false,
};

pub const HeaderBadge = struct {
    text: []const u8 = "",
    fg: canvas.Color = .default,
    bold: bool = false,
};

/// A rendered chart borrows its source until the next render.
pub const BarChart = struct {
    kind: Kind = .bar,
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
    y_min: f64 = 0,
    y_max: f64 = 1,
    y_label_cols: usize = 0,
    plot_cols: usize = 0,
    plot_rows: usize = 0,

    /// Rows needed, or null when the source isn't a chart or can't fit.
    pub fn render(c: *BarChart, source: []const u8, cols: usize) ?usize {
        c.* = .{};
        if (source.len > max_bytes or !c.parse(source)) return null;
        if (c.kind == .line) return c.layoutLine(cols);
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
        return c.drawWith(view, .{});
    }

    pub fn bodyRows(c: *const BarChart) usize {
        if (c.kind == .line) return c.plot_rows + 2;
        return c.count;
    }

    pub fn accentColor(c: *const BarChart) canvas.Color {
        if (c.better != null and c.count >= 2) {
            return switch (c.toneOf(c.rows[c.count - 1])) {
                .neutral => .cyan,
                .better => .green,
                .worse => .red,
                .noise => colors.free_context,
            };
        }
        return .cyan;
    }

    pub fn headlineValue(c: *const BarChart, buf: []u8) []const u8 {
        if (c.count == 0) return "";
        const row = if (c.kind == .line) c.rows[c.count - 1] else if (c.better != null) c.bestBarRow() else c.rows[c.count - 1];
        const attached = c.attachedUnit().len != 0;
        const space = if (c.unit.len == 0 or attached) "" else " ";
        return std.fmt.bufPrint(buf, "{s}{s}{s}", .{ row.number.text, space, c.unit }) catch "";
    }

    pub fn rangeSummary(c: *const BarChart, buf: []u8) []const u8 {
        if (c.count == 0) return "";
        if (c.kind == .line) {
            var min_i: usize = 0;
            var max_i: usize = 0;
            for (c.rows[1..c.count], 1..) |row, i| {
                if (row.number.value < c.rows[min_i].number.value) min_i = i;
                if (row.number.value > c.rows[max_i].number.value) max_i = i;
            }
            const attached = c.attachedUnit().len != 0;
            const space = if (c.unit.len == 0 or attached) "" else " ";
            return std.fmt.bufPrint(buf, "{s}–{s}{s}{s}", .{
                c.rows[min_i].number.text,
                c.rows[max_i].number.text,
                space,
                c.unit,
            }) catch "";
        }
        if (c.better != null and c.count >= 2) {
            const attached = c.attachedUnit().len != 0;
            const space = if (c.unit.len == 0 or attached) "" else " ";
            return std.fmt.bufPrint(buf, "vs {s}{s}{s} base", .{ c.rows[0].number.text, space, c.unit }) catch "";
        }
        return "";
    }

    pub fn headerBadge(c: *const BarChart, buf: []u8) HeaderBadge {
        if (c.kind == .line and c.better != null and c.count >= 2) {
            const last = c.rows[c.count - 1];
            const delta = c.deltaText(buf, last);
            if (delta.len != 0) {
                return .{ .text = delta, .fg = c.accentColor(), .bold = true };
            }
        }
        if (c.better) |better| {
            return .{
                .text = if (better == .lower) "lower better" else "higher better",
                .fg = colors.free_context,
            };
        }
        if (c.unit.len != 0) return .{ .text = c.unit, .fg = colors.free_context };
        return .{};
    }

    fn bestBarRow(c: *const BarChart) Row {
        const better = c.better orelse return c.rows[c.count - 1];
        var best = c.rows[0];
        for (c.rows[1..c.count]) |row| {
            if ((row.number.value < best.number.value) == (better == .lower)) best = row;
        }
        return best;
    }

    pub fn drawWith(c: *const BarChart, view: canvas.View, opts: Options) !void {
        if (c.kind == .line) return c.drawLineWith(view, opts);
        const bg = opts.bg;
        const text_fg: canvas.Color = if (bg != null) .white else .default;
        const muted_style = withBg(if (bg != null) canvas.Style{ .fg = colors.free_context } else canvas.Style{ .dim = true }, bg);
        var y: usize = 0;
        if (opts.show_header and c.hasHeader()) {
            var x = try widgets.drawPreview(view.sub(0, 0, view.cols, 1), c.title, withBg(.{ .fg = text_fg, .bold = true }, bg));
            if (c.better) |better| {
                if (c.title.len != 0) x = terminal.textWidth(c.title) + gap;
                _ = try view.text(x, 0, if (better == .lower) "lower is better" else "higher is better", muted_style);
            }
            y = 1;
        } else if (opts.headline and view.rows >= c.count + 2 and c.count > 0) {
            var vbuf: [96]u8 = undefined;
            var rbuf: [96]u8 = undefined;
            const head = c.headlineValue(&vbuf);
            const sub = c.rangeSummary(&rbuf);
            var hx = try widgets.drawPreview(view.sub(0, y, view.cols, 1), head, withBg(.{ .fg = text_fg, .bold = true }, bg));
            if (sub.len != 0 and hx + gap < view.cols) {
                hx += gap;
                _ = try widgets.drawPreview(view.sub(hx, y, view.cols - hx, 1), sub, muted_style);
            }
            y += 2;
        }
        // Give bar rows relaxed 2-row breathing room when an equalized tile has spare height.
        const avail_rows = view.rows -| y;
        const pitch: usize = if (opts.track and c.count >= 2 and avail_rows >= c.count * 2 - 1) 2 else 1;
        var lo: f64 = 0;
        var hi: f64 = 0;
        for (c.rows[0..c.count]) |row| {
            lo = @min(lo, row.number.value);
            hi = @max(hi, row.number.value);
        }
        const track_color: ?canvas.Color = if (opts.track and bg != null) colors.panel_track else null;
        const ascii_track = opts.track and bg == null;
        for (c.rows[0..c.count]) |row| {
            if (y >= view.rows) break;
            const tone = c.toneOf(row);
            const style: canvas.Style = withBg(switch (tone) {
                .neutral => .{ .fg = .cyan },
                .better => .{ .fg = .green },
                .worse => .{ .fg = .red },
                .noise => if (bg != null) .{ .fg = colors.free_context } else .{ .dim = true },
            }, bg);
            _ = try widgets.drawPreview(view.sub(0, y, c.label_cols, 1), row.label, withBg(.{ .fg = text_fg }, bg));
            var x = c.label_cols + gap;
            try drawBarWith(view.sub(x, y, c.bar_cols, 1), row.number.value, lo, hi, style, track_color, ascii_track);
            x += c.bar_cols + gap;
            var buf: [192]u8 = undefined;
            const value = c.valueText(&buf, row) orelse "";
            _ = try view.text(x + c.value_cols - terminal.textWidth(value), y, value, withBg(.{ .fg = text_fg }, bg));
            x += c.value_cols + gap;
            if (c.delta_cols != 0) {
                const delta = c.deltaText(&buf, row);
                _ = try view.text(x + c.delta_cols - terminal.textWidth(delta), y, delta, style);
                x += c.delta_cols + gap;
            }
            if (c.note_cols != 0) _ = try widgets.drawPreview(view.sub(x, y, c.note_cols, 1), row.note, muted_style);
            y += pitch;
        }
    }

    fn layoutLine(c: *BarChart, cols: usize) ?usize {
        var lo: f64 = 0;
        var hi: f64 = 0;
        for (c.rows[0..c.count]) |row| {
            lo = @min(lo, row.number.value);
            hi = @max(hi, row.number.value);
        }
        if (lo == 0 and hi == 0) {
            c.y_min = 0;
            c.y_max = 1;
        } else {
            c.y_max = if (hi > 0) niceCeil(hi) else 0;
            c.y_min = if (lo < 0) -niceCeil(-lo) else 0;
        }
        const suffix = c.attachedUnit();
        var buf: [64]u8 = undefined;
        const mid = (c.y_max + c.y_min) / 2.0;
        c.y_label_cols = @max(
            terminal.textWidth(formatTick(&buf, c.y_max, suffix)),
            @max(
                terminal.textWidth(formatTick(&buf, mid, suffix)),
                terminal.textWidth(formatTick(&buf, c.y_min, suffix)),
            ),
        );
        const y_axis_cols = c.y_label_cols + 2;
        if (y_axis_cols + min_line_cols > cols) return null;
        c.plot_cols = @min(cols - y_axis_cols, max_line_cols);
        c.plot_rows = if (cols >= 56) 8 else 6;
        return 1 + c.plot_rows + 1 + 1;
    }

    fn drawLineWith(c: *const BarChart, view: canvas.View, opts: Options) !void {
        if (c.count < 2 or c.plot_cols == 0 or c.plot_rows == 0) return;
        const bg = opts.bg;
        const text_fg: canvas.Color = if (bg != null) .white else .default;
        const dim = withBg(if (bg != null) canvas.Style{ .fg = colors.free_context } else canvas.Style{ .dim = true }, bg);
        const guide_style = withBg(if (bg != null) canvas.Style{ .fg = colors.panel_track } else canvas.Style{ .dim = true }, bg);
        const tone = if (c.better != null) c.toneOf(c.rows[c.count - 1]) else .neutral;
        const line_style = withBg(switch (tone) {
            .neutral => canvas.Style{ .fg = .cyan },
            .better => canvas.Style{ .fg = .green },
            .worse => canvas.Style{ .fg = .red },
            .noise => if (bg != null) canvas.Style{ .fg = colors.free_context } else canvas.Style{ .dim = true },
        }, bg);

        var plot_top: usize = 0;
        var plot_rows = c.plot_rows;
        if (opts.show_header) {
            try c.drawLineHeader(view.sub(0, 0, view.cols, 1), line_style);
            plot_top = 1;
        } else if (opts.headline and view.rows >= 8 and plot_rows >= 5) {
            var vbuf: [96]u8 = undefined;
            var rbuf: [96]u8 = undefined;
            const head = c.headlineValue(&vbuf);
            const sub = c.rangeSummary(&rbuf);
            var hx = try widgets.drawPreview(view.sub(0, 0, view.cols, 1), head, withBg(.{ .fg = text_fg, .bold = true }, bg));
            if (sub.len != 0 and hx + gap < view.cols) {
                hx += gap;
                _ = try widgets.drawPreview(view.sub(hx, 0, view.cols - hx, 1), sub, dim);
            }
            plot_top = 1;
            plot_rows = @min(plot_rows, view.rows -| 3);
        } else {
            plot_rows = @min(plot_rows, view.rows -| 2);
        }
        if (plot_rows == 0) return;

        const plot_x = c.y_label_cols + 2;
        const pw: usize = c.plot_cols * 2;
        const ph: usize = plot_rows * 4;
        var grid: [8][max_line_cols]u8 = std.mem.zeroes([8][max_line_cols]u8);
        var fill: [8][max_line_cols]u8 = std.mem.zeroes([8][max_line_cols]u8);
        var curve_y: [max_line_cols * 2]usize = undefined;
        @memset(curve_y[0..pw], ph);
        for (0..c.count - 1) |i| {
            const x0 = pointX(i, c.count, pw);
            const y0 = pointY(c.rows[i].number.value, c.y_min, c.y_max, ph);
            const x1 = pointX(i + 1, c.count, pw);
            const y1 = pointY(c.rows[i + 1].number.value, c.y_min, c.y_max, ph);
            plotSegment(&grid, &curve_y, x0, y0, x1, y1);
        }
        const base_y = if (c.y_min < 0 and c.y_max > 0) pointY(0, c.y_min, c.y_max, ph) else ph;
        if (opts.area_fill) {
            for (0..pw) |px| {
                const top = curve_y[px];
                if (top >= ph) continue;
                const lo_y = @min(top, base_y);
                const hi_y = @min(@max(top, base_y), ph);
                var py: usize = lo_y;
                while (py < hi_y) : (py += 1) {
                    fill[py / 4][px / 2] |= braille_bits[py % 4][px % 2];
                }
            }
        }

        const suffix = c.attachedUnit();
        const mid = (c.y_max + c.y_min) / 2.0;
        const mid_row = plot_rows / 2;
        const zero_row: ?usize = if (c.y_min < 0 and c.y_max > 0)
            pointY(0, c.y_min, c.y_max, ph) / 4
        else
            null;

        const base_row = @min(base_y / 4, plot_rows);
        var tick_buf: [64]u8 = undefined;
        for (0..plot_rows) |r| {
            const y = plot_top + r;
            if (r == 0 or r == mid_row) {
                const tick = formatTick(&tick_buf, if (r == 0) c.y_max else mid, suffix);
                const tw = terminal.textWidth(tick);
                _ = try view.text(c.y_label_cols -| tw, y, tick, dim);
                _ = try view.text(c.y_label_cols + 1, y, if (bg != null) " " else "┤", guide_style);
            } else if (bg == null) {
                _ = try view.text(c.y_label_cols + 1, y, "│", guide_style);
            }
            const row_fill_style = if (opts.area_fill)
                gradientFillStyle(line_style, bg, r, base_row, plot_rows)
            else
                line_style;
            for (0..c.plot_cols) |cx| {
                const mask = grid[r][cx];
                const fmask = fill[r][cx];
                if (opts.area_fill and fmask != 0) {
                    // btop-style solid filled Braille: top row carrying the curve stays crisp & bright, deeper rows fade smoothly.
                    const use_style = if (mask != 0) line_style else row_fill_style;
                    var utf8: [4]u8 = undefined;
                    const n = std.unicode.utf8Encode(0x2800 + @as(u21, fmask), &utf8) catch unreachable;
                    _ = try view.text(plot_x + cx, y, utf8[0..n], use_style);
                } else if (mask != 0) {
                    var utf8: [4]u8 = undefined;
                    const n = std.unicode.utf8Encode(0x2800 + @as(u21, mask), &utf8) catch unreachable;
                    _ = try view.text(plot_x + cx, y, utf8[0..n], line_style);
                } else if (zero_row != null and zero_row.? == r) {
                    _ = try view.text(plot_x + cx, y, "┄", guide_style);
                } else if (opts.grid and bg != null and r == mid_row and cx % 2 == 0) {
                    _ = try view.text(plot_x + cx, y, "·", guide_style);
                }
            }
        }

        // X-axis baseline with ticks aligned to the chosen X labels.
        const axis_y = plot_top + plot_rows;
        const min_tick = formatTick(&tick_buf, c.y_min, suffix);
        _ = try view.text(c.y_label_cols -| terminal.textWidth(min_tick), axis_y, min_tick, dim);
        _ = try view.text(c.y_label_cols + 1, axis_y, if (bg != null) "─" else "└", guide_style);

        var placed_idx: [8]usize = undefined;
        var placed_x: [8]usize = undefined;
        var placed_tick: [8]usize = undefined;
        const placed = c.placeXLabels(pw, &placed_idx, &placed_x, &placed_tick);

        for (0..c.plot_cols) |cx| {
            var is_tick = false;
            if (bg == null) {
                for (placed_tick[0..placed]) |tx| {
                    if (tx == cx) {
                        is_tick = true;
                        break;
                    }
                }
            }
            _ = try view.text(plot_x + cx, axis_y, if (is_tick) "┬" else "─", guide_style);
        }

        const label_y = axis_y + 1;
        if (placed > 0) {
            for (0..placed) |j| {
                const label = c.rows[placed_idx[j]].label;
                _ = try view.text(plot_x + placed_x[j], label_y, label, dim);
            }
        } else {
            _ = try widgets.drawPreview(view.sub(plot_x, label_y, c.plot_cols, 1), c.rows[0].label, dim);
        }
    }

    fn drawLineHeader(c: *const BarChart, view: canvas.View, line_style: canvas.Style) !void {
        const dim: canvas.Style = .{ .dim = true };
        var min_i: usize = 0;
        var max_i: usize = 0;
        for (c.rows[1..c.count], 1..) |row, i| {
            if (row.number.value < c.rows[min_i].number.value) min_i = i;
            if (row.number.value > c.rows[max_i].number.value) max_i = i;
        }
        const attached = c.attachedUnit().len != 0;
        const space = if (c.unit.len == 0 or attached) "" else " ";
        var summary_buf: [192]u8 = undefined;
        const last = c.rows[c.count - 1];
        const full_summary = std.fmt.bufPrint(&summary_buf, "{s}–{s}{s}{s} · last {s}{s}", .{
            c.rows[min_i].number.text,
            c.rows[max_i].number.text,
            space,
            c.unit,
            last.number.text,
            c.attachedUnit(),
        }) catch "";
        var short_buf: [128]u8 = undefined;
        const short_summary = std.fmt.bufPrint(&short_buf, "{s}–{s}{s}{s}", .{
            c.rows[min_i].number.text,
            c.rows[max_i].number.text,
            space,
            c.unit,
        }) catch "";

        var delta_buf: [32]u8 = undefined;
        const delta = c.deltaText(&delta_buf, last);

        var x: usize = 0;
        if (c.title.len != 0) {
            x = try widgets.drawPreview(view, c.title, .{ .bold = true });
            if (x + gap >= view.cols) return;
            x += gap;
        }
        const summary = if (x + terminal.textWidth(full_summary) + (if (delta.len != 0) gap + terminal.textWidth(delta) else 0) <= view.cols)
            full_summary
        else
            short_summary;
        if (summary.len != 0 and x < view.cols) {
            x += try widgets.drawPreview(view.sub(x, 0, view.cols - x, 1), summary, dim);
        }
        if (delta.len != 0 and x + gap + terminal.textWidth(delta) <= view.cols) {
            _ = try view.text(x + gap, 0, delta, line_style);
        }
    }

    fn placeXLabels(c: *const BarChart, pw: usize, idxs: *[8]usize, xs: *[8]usize, ticks: *[8]usize) usize {
        const max_k = @min(c.count, 7);
        var k: usize = max_k;
        while (k >= 2) : (k -= 1) {
            // For small series, keep evenly stepped ticks (e.g. Mon/Wed/Fri/Sun).
            if (c.count <= 13 and k > 2 and k < c.count and (c.count - 1) % (k - 1) != 0) continue;
            if (c.tryPlaceXLabels(k, pw, 2, idxs, xs, ticks)) return k;
        }
        if (c.tryPlaceXLabels(2, pw, 1, idxs, xs, ticks)) return 2;
        return 0;
    }

    fn tryPlaceXLabels(c: *const BarChart, k: usize, pw: usize, min_gap: usize, idxs: *[8]usize, xs: *[8]usize, ticks: *[8]usize) bool {
        var prev_end: usize = 0;
        for (0..k) |j| {
            const idx = if (j == 0)
                0
            else if (j + 1 == k)
                c.count - 1
            else
                (j * (c.count - 1) + (k - 1) / 2) / (k - 1);
            if (j > 0 and idx == idxs[j - 1]) return false;
            const lw = terminal.textWidth(c.rows[idx].label);
            if (lw == 0 or lw > c.plot_cols) return false;
            const tick_cx = if (j == 0)
                0
            else if (j + 1 == k)
                c.plot_cols - 1
            else
                pointX(idx, c.count, pw) / 2;
            const start = if (j == 0)
                0
            else if (j + 1 == k)
                c.plot_cols - lw
            else
                @min(tick_cx -| (lw / 2), c.plot_cols - lw);
            if (j > 0 and prev_end + min_gap > start) return false;
            idxs[j] = idx;
            xs[j] = start;
            ticks[j] = tick_cx;
            prev_end = start + lw;
        }
        return true;
    }

    fn attachedUnit(c: *const BarChart) []const u8 {
        return if (std.mem.eql(u8, c.unit, "%") or std.mem.eql(u8, c.unit, "x")) c.unit else "";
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
        const attached = c.attachedUnit().len != 0;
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
                if (directive(line, "type:")) |text| {
                    c.kind = if (std.ascii.eqlIgnoreCase(text, "bar"))
                        .bar
                    else if (std.ascii.eqlIgnoreCase(text, "line"))
                        .line
                    else
                        return false;
                    continue;
                }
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
        return if (c.kind == .line) c.count >= 2 else c.count != 0;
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

fn niceCeil(v: f64) f64 {
    if (!(v > 0)) return 1;
    const exp = @floor(std.math.log10(v));
    const mag = std.math.pow(f64, 10.0, exp);
    if (!std.math.isFinite(mag) or mag == 0) return v;
    const norm = v / mag;
    for ([_]f64{ 1.0, 1.2, 1.6, 2.0, 2.5, 3.0, 4.0, 5.0, 6.0, 8.0, 10.0 }) |step| {
        if (norm <= step + 1e-9) {
            const res = step * mag;
            return if (std.math.isFinite(res)) res else v;
        }
    }
    const res = 10.0 * mag;
    return if (std.math.isFinite(res)) res else v;
}

fn formatTick(buf: []u8, v: f64, suffix: []const u8) []const u8 {
    if (@abs(v) < 1e-12) return std.fmt.bufPrint(buf, "0{s}", .{suffix}) catch "0";
    const abs_v = @abs(v);
    if (abs_v >= 1e6 or abs_v < 1e-3) {
        return std.fmt.bufPrint(buf, "{e:.1}{s}", .{ v, suffix }) catch "";
    }
    if (@abs(v - @round(v)) < 1e-6) {
        const rounded = @round(v);
        const clean = if (rounded == 0) 0 else rounded;
        return std.fmt.bufPrint(buf, "{d:.0}{s}", .{ clean, suffix }) catch "";
    }
    var num_buf: [48]u8 = undefined;
    const raw = std.fmt.bufPrint(&num_buf, "{d:.3}", .{v}) catch return "";
    var end = raw.len;
    if (std.mem.findScalar(u8, raw, '.') != null) {
        while (end > 0 and raw[end - 1] == '0') end -= 1;
        if (end > 0 and raw[end - 1] == '.') end -= 1;
    }
    return std.fmt.bufPrint(buf, "{s}{s}", .{ raw[0..end], suffix }) catch "";
}

fn pointX(i: usize, count: usize, pw: usize) usize {
    if (count <= 1 or pw <= 1) return 0;
    const frac = @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(count - 1));
    return @intFromFloat(@round(frac * @as(f64, @floatFromInt(pw - 1))));
}

fn pointY(value: f64, y_min: f64, y_max: f64, ph: usize) usize {
    if (ph <= 1 or !(y_max > y_min)) return 0;
    const norm = std.math.clamp((value - y_min) / (y_max - y_min), 0.0, 1.0);
    return @intFromFloat(@round((1.0 - norm) * @as(f64, @floatFromInt(ph - 1))));
}

fn withBg(style: canvas.Style, bg: ?canvas.Color) canvas.Style {
    var s = style;
    if (bg) |color| s.bg = color;
    return s;
}

fn gradientFillStyle(line_style: canvas.Style, bg: ?canvas.Color, row: usize, base_row: usize, plot_rows: usize) canvas.Style {
    const span = @max(plot_rows, 1);
    const dist = if (row <= base_row) base_row - row else row - base_row;
    const t = @as(f32, @floatFromInt(dist)) / @as(f32, @floatFromInt(span));
    if (bg) |bg_color| {
        const fg_res = canvas.resolveColor(line_style.fg);
        const bg_res = canvas.resolveColor(bg_color);
        if (fg_res == .rgb and bg_res == .rgb) {
            const alpha = 0.22 + 0.50 * std.math.clamp(t, 0.0, 1.0);
            var blended: [3]u8 = undefined;
            for (&blended, fg_res.rgb, bg_res.rgb) |*out, f, b| {
                out.* = @intFromFloat(@round(@as(f32, @floatFromInt(f)) * alpha + @as(f32, @floatFromInt(b)) * (1.0 - alpha)));
            }
            return .{ .fg = .{ .rgb = blended }, .bg = bg_color };
        }
        return .{ .fg = line_style.fg, .bg = bg_color, .dim = t < 0.65 };
    }
    // Un-themed terminal: keep upper rows bright and fade deeper fill rows dim.
    return .{ .fg = line_style.fg, .dim = t < 0.65 };
}

fn plotSegment(grid: *[8][max_line_cols]u8, curve_y: *[max_line_cols * 2]usize, x0: usize, y0: usize, x1: usize, y1: usize) void {
    var x: isize = @intCast(x0);
    var y: isize = @intCast(y0);
    const tx: isize = @intCast(x1);
    const ty: isize = @intCast(y1);
    const dx: isize = @intCast(@abs(tx - x));
    const dy: isize = -@as(isize, @intCast(@abs(ty - y)));
    const sx: isize = if (x < tx) 1 else -1;
    const sy: isize = if (y < ty) 1 else -1;
    var err = dx + dy;
    while (true) {
        const ux: usize = @intCast(x);
        const uy: usize = @intCast(y);
        grid[uy / 4][ux / 2] |= braille_bits[uy % 4][ux % 2];
        if (uy < curve_y[ux]) curve_y[ux] = uy;
        if (x == tx and y == ty) break;
        const e2 = 2 * err;
        if (e2 >= dy) {
            err += dy;
            x += sx;
        }
        if (e2 <= dx) {
            err += dx;
            y += sy;
        }
    }
}

/// Eighth blocks give positive bars their fine end. Negative ones grow
/// left from a shared zero in whole cells.
fn drawBarWith(view: canvas.View, value: f64, lo: f64, hi: f64, style: canvas.Style, track_color: ?canvas.Color, ascii_track: bool) !void {
    if (view.cols == 0) return;
    const bar_style = if (track_color) |tc| canvas.Style{ .fg = style.fg, .bg = tc } else style;
    if (track_color) |tc| {
        try view.fill(.{ .bg = tc });
    } else if (ascii_track) {
        for (0..view.cols) |x| _ = try view.text(x, 0, "░", .{ .dim = true });
    }
    if (value == 0) return;
    const range = hi - lo;
    const cols: f64 = @floatFromInt(view.cols);
    var zero: usize = @round(-lo / range * cols);
    if (lo < 0) zero = @max(zero, 1);
    if (hi > 0) zero = @min(zero, view.cols - 1);
    if (value < 0) {
        const cells: usize = @round(value / lo * @as(f64, @floatFromInt(zero)));
        for (zero - @max(cells, 1)..zero) |x| _ = try view.text(x, 0, "█", bar_style);
        return;
    }
    const room: f64 = @floatFromInt((view.cols - zero) * 8);
    const wanted: usize = @round(value / hi * room);
    const eighths = @max(wanted, 1);
    for (0..eighths / 8) |x| _ = try view.text(zero + x, 0, "█", bar_style);
    const parts = [_][]const u8{ "", "▏", "▎", "▍", "▌", "▋", "▊", "▉" };
    if (eighths % 8 != 0) _ = try view.text(zero + eighths / 8, 0, parts[eighths % 8], bar_style);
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

test "line charts draw braille curves with axes, labels and direction" {
    const t = std.testing;
    const source =
        \\type: line
        \\unit: %
        \\Mon: 46
        \\Tue: 58
        \\Wed: 64
        \\Thu: 79
        \\Fri: 52
        \\Sat: 28
        \\Sun: 24
    ;
    // Fits comfortably in a 32-column 2x2 panel cell.
    const narrow = (try rendered(source, 32)).?;
    defer t.allocator.free(narrow);
    for ([_][]const u8{ "24–79%", "80%", "40%", "0%", "┤", "└", "Mon", "Sun" }) |wanted| {
        try t.expect(std.mem.find(u8, narrow, wanted) != null);
    }
    try t.expect(std.mem.find(u8, narrow, "\xe2\xa0") != null or std.mem.find(u8, narrow, "\xe2\xa1") != null or std.mem.find(u8, narrow, "\xe2\xa2") != null or std.mem.find(u8, narrow, "\xe2\xa3") != null);

    // Wide line chart uses 8 plot rows and shows all 7 day labels.
    const wide = (try rendered(source, 64)).?;
    defer t.allocator.free(wide);
    for ([_][]const u8{ "Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun" }) |day| {
        try t.expect(std.mem.find(u8, wide, day) != null);
    }

    // `better:` colours the curve and shows the overall change.
    const trend = (try rendered("type: line\ntitle: Latency\nunit: ms\nbetter: lower\nD1: 100\nD2: 75\nD3: 50", 60)).?;
    defer t.allocator.free(trend);
    for ([_][]const u8{ "Latency", "\x1b[32m", "-50.0%" }) |wanted| {
        try t.expect(std.mem.find(u8, trend, wanted) != null);
    }

    // Negative values draw a zero guide.
    const signed = (try rendered("type: line\nA: -20\nB: 40\nC: -10", 40)).?;
    defer t.allocator.free(signed);
    try t.expect(std.mem.find(u8, signed, "-20") != null);
    try t.expect(std.mem.find(u8, signed, "┄") != null);

    // Too narrow or too few points falls back cleanly.
    try t.expect(try rendered(source, 10) == null);
    try t.expect(try rendered("type: line\nMon: 46", 40) == null);
    try t.expect(try rendered("type: pie\nMon: 46\nTue: 50", 40) == null);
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
        "type: scatter\na: 1\nb: 2",
        "a: 1 ±-2",
    }) |source| try std.testing.expect(try rendered(source, 80) == null);

    var many: std.ArrayList(u8) = .empty;
    defer many.deinit(std.testing.allocator);
    for (0..max_rows + 1) |_| try many.appendSlice(std.testing.allocator, "a: 1\n");
    try std.testing.expect(try rendered(many.items, 80) == null);
}
