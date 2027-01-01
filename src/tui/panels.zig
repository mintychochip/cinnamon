//! A bounded, non-recursive collection of text and chart panels. Layout
//! borrows the fence source. Only Selection survives a transcript reflow.
const std = @import("std");

const canvas = @import("canvas.zig");
const colors = @import("colors.zig");
const plot = @import("plot.zig");
const Segmented = @import("forms.zig").Segmented;
const terminal = @import("terminal.zig");
const w = @import("widgets.zig");

pub const Selection = struct { page: u8 = 0, panel: u8 = 0 };
const limit = 16;
const Card = struct {
    title: []const u8,
    body: []const u8 = "",
    chart: bool,
    area: w.Rect = .{},
    visible: bool = false,
    heading: bool = true,
};
const Page = struct { title: []const u8, start: usize, end: usize, header: ?usize = null };
const Control = struct {
    labels: [limit][]const u8 = undefined,
    count: usize = 0,
    row: usize = 0,
    selected: usize = 0,

    fn picker(c: *const Control) Segmented {
        return .{
            .items = c.labels[0..c.count],
            .selected = c.selected,
            .separator = " ",
            .style = .{},
            .selected_style = .{ .fg = colors.accent, .bold = true, .reverse = true },
        };
    }
    fn pickerStyled(c: *const Control, themed: bool) Segmented {
        if (themed) {
            return .{
                .items = c.labels[0..c.count],
                .selected = c.selected,
                .separator = " ",
                .style = .{ .fg = colors.free_context, .bg = colors.panel_surface },
                .selected_style = .{ .fg = .white, .bg = colors.panel_track, .bold = true },
            };
        }
        return .{
            .items = c.labels[0..c.count],
            .selected = c.selected,
            .separator = " ",
            .style = .{ .dim = true },
            .selected_style = .{ .fg = .cyan, .bold = true },
        };
    }
    fn show(c: *Control, count: usize, selected: usize, cols: usize, rows: *usize) bool {
        if (count < 2) return false;
        c.count = count;
        if (c.picker().width() > cols) {
            c.count = 0;
            return false;
        }
        c.selected = selected;
        c.row = rows.*;
        rows.* += 1;
        return true;
    }
    fn hit(c: *const Control, x: usize, y: usize) ?Segmented.Hit {
        if (c.count == 0 or y != c.row) return null;
        return c.picker().hitAt(x);
    }
};

pub const Layout = struct {
    cards: [limit]Card = undefined,
    pages: [limit]Page = undefined,
    count: usize = 0,
    groups: usize = 0,
    views: Control = .{},
    tabs: Control = .{},
    rows: usize = 0,

    fn parse(l: *Layout, source: []const u8) bool {
        if (source.len > plot.max_bytes) return false;
        var lines = std.mem.splitScalar(u8, source, '\n');
        var start: usize = 0;
        while (lines.index) |offset| {
            const raw = lines.next().?;
            const line = std.mem.trimEnd(u8, raw, " \t\r");
            const page = std.mem.startsWith(u8, line, "# ");
            if (!page and !std.mem.startsWith(u8, line, "## ")) {
                if ((l.groups == 0 or l.pages[l.groups - 1].start == l.count) and line.len != 0) return false;
                continue;
            }
            if (l.count == limit) return false;
            if (l.groups > 0) {
                if (l.pages[l.groups - 1].start == l.count) {
                    if (page) return false;
                } else l.cards[l.count - 1].body = std.mem.trim(u8, source[start..offset], " \t\r\n");
            }
            start = lines.index orelse source.len;
            if (page and l.groups != 0 and l.pages[0].title.len == 0) return false;
            if (page or l.groups == 0) {
                l.pages[l.groups] = .{ .title = if (page) std.mem.trim(u8, line[2..], " \t") else "", .start = l.count, .end = l.count };
                l.groups += 1;
                if (page) continue;
            }
            const chart = std.mem.startsWith(u8, line, "## chart: ");
            const title = std.mem.trim(u8, line[if (chart) "## chart: ".len else 3..], " \t");
            if (terminal.textWidth(title) == 0) return false;
            l.cards[l.count] = .{ .title = title, .chart = chart };
            l.count += 1;
            l.pages[l.groups - 1].end = l.count;
        }
        if (l.count == 0 or l.pages[l.groups - 1].start == l.count) return false;
        l.cards[l.count - 1].body = std.mem.trim(u8, source[start..], " \t\r\n");
        for (l.cards[0..l.count]) |card| if (card.body.len == 0) return false;
        return true;
    }

    pub fn render(source: []const u8, cols: usize, selection: ?Selection) ?Layout {
        var l: Layout = .{};
        if (cols == 0 or !l.parse(source)) return null;
        const active = selection orelse Selection{};
        for (l.pages[0..l.groups], 0..) |p, i| l.views.labels[i] = p.title;
        const page = @min(active.page, l.groups - 1);
        const switching = selection != null and l.views.show(l.groups, page, cols, &l.rows);
        var chart: plot.BarChart = .{};
        for (l.pages[0..l.groups], 0..) |*p, i| {
            const shown = !switching or page == i;
            if (shown and !switching and p.title.len > 0) {
                p.header = l.rows;
                l.rows += 1;
            }
            const cards = l.cards[p.start..p.end];
            const n = w.fitColumns(cols, 32, 2, @min(cards.len, 2));
            const selected = @min(active.panel, cards.len - 1);
            var tabbed = false;
            if (shown and selection != null and (switching or l.groups == 1) and n == 1) {
                for (cards, 0..) |c, j| l.tabs.labels[j] = c.title;
                tabbed = l.tabs.show(cards.len, selected, cols, &l.rows);
            }
            var cells: [2]w.Rect = undefined;
            _ = w.grid(.{ .cols = cols, .rows = 1 }, n, 1, 2, 0, &cells);
            var height: usize = 0;
            var row_start: usize = 0;
            for (cards, 0..) |*c, j| {
                c.area = cells[j % n];
                c.area.y = l.rows;
                c.heading = !tabbed;
                const body_cols = bodyCols(c.area.cols, c.heading);
                if (c.chart) {
                    const chart_rows = chart.render(c.body, body_cols) orelse return null;
                    c.area.rows = if (c.heading) chart.bodyRows() + 2 else chart_rows;
                } else {
                    const text_rows = w.measureSpans(body_cols, &.{.{ .text = c.body }}, .{ .wrap = .words });
                    c.area.rows = text_rows + if (c.heading) @as(usize, 2) else 0;
                }
                c.visible = shown and (!tabbed or selected == j);
                if (c.visible) height = @max(height, c.area.rows);
                if (j % n == n - 1 or j + 1 == cards.len) {
                    if (height != 0) {
                        for (cards[row_start .. j + 1]) |*rc| {
                            if (rc.visible) rc.area.rows = height;
                        }
                        l.rows += height + 1;
                    }
                    height = 0;
                    row_start = j + 1;
                }
            }
        }
        l.rows -= 1;
        if (l.rows > 256) return null;
        return l;
    }

    pub const Target = struct { selection: Selection, start: usize, end: usize };

    pub fn hit(l: *const Layout, x: usize, y: usize, old: Selection) ?Target {
        const h = l.views.hit(x, y) orelse l.tabs.hit(x, y) orelse return null;
        var next = old;
        if (l.views.count > 0 and y == l.views.row) next.page = @intCast(h.index) else next.panel = @intCast(h.index);
        return .{ .selection = next, .start = h.start, .end = h.end };
    }

    pub fn draw(l: *const Layout, view: canvas.View) !void {
        const themed = canvas.hasPalette();
        for ([_]*const Control{ &l.views, &l.tabs }) |c| {
            if (c.count == 0) continue;
            const seg = c.pickerStyled(themed);
            const row = view.sub(0, c.row, view.cols, 1);
            if (themed) {
                const track_w = @min(seg.width(), row.cols);
                try row.sub(0, 0, track_w, 1).fill(.{ .bg = colors.panel_surface });
            }
            try seg.draw(row);
        }
        if (themed and l.views.count > 0) {
            const page_idx = @min(l.views.selected, l.groups - 1);
            const vis = l.pages[page_idx].end - l.pages[page_idx].start;
            var mbuf: [24]u8 = undefined;
            const meta = std.fmt.bufPrint(&mbuf, "{d} {s}", .{ vis, if (vis == 1) "tile" else "tiles" }) catch "";
            const mw = terminal.textWidth(meta);
            if (mw != 0 and l.views.picker().width() + 3 + mw <= view.cols) {
                _ = try view.text(view.cols - mw, l.views.row, meta, .{ .fg = colors.free_context });
            }
        }
        for (l.pages[0..l.groups]) |p| if (p.header) |y| {
            _ = try w.drawPreview(view.sub(0, y, view.cols, 1), p.title, .{ .bold = true, .underline = true });
        };

        var chart: plot.BarChart = .{};
        for (l.cards[0..l.count]) |c| {
            if (!c.visible) continue;
            const card_rect = c.area;
            const card_view = card_rect.view(view);
            const pad: usize = @intFromBool(c.heading and card_rect.cols >= 24);
            const bg: ?canvas.Color = if (themed) colors.panel_surface else null;

            // Option B fallback: draw a quiet vertical hairline inset below the top rule.
            if (!themed and card_rect.x >= 2 and card_rect.y + 1 < view.rows and card_rect.rows > 1) {
                const div_x = card_rect.x - 1;
                const div_h = @min(card_rect.rows - 1, view.rows - (card_rect.y + 1));
                for (0..div_h) |dy| {
                    _ = try view.text(div_x, card_rect.y + 1 + dy, "│", .{ .dim = true });
                }
            }

            if (themed) try card_view.fill(.{ .bg = colors.panel_surface });

            var chart_ready = false;
            var badge: plot.HeaderBadge = .{};
            var badge_buf: [64]u8 = undefined;
            var accent: canvas.Color = colors.accent;
            if (c.chart) {
                const body_cols = bodyCols(card_rect.cols, c.heading);
                if (chart.render(c.body, body_cols) != null) {
                    chart_ready = true;
                    accent = chart.accentColor();
                    badge = chart.headerBadge(&badge_buf);
                }
            }

            const body_rect = if (c.heading) blk: {
                // Row 0: crisp full-width top accent strip (Option C) or hairline rule (Option B).
                const accent_style: canvas.Style = if (themed)
                    .{ .fg = accent, .bg = colors.panel_surface }
                else
                    .{ .dim = true };
                const strip = if (themed) "▔" else "─";
                for (0..card_view.cols) |x| _ = try card_view.text(x, 0, strip, accent_style);

                // Row 1: card title left-aligned + optional semantic badge right-aligned.
                const header = card_view.sub(pad, 1, card_view.cols -| (pad * 2), 1);
                const title_style: canvas.Style = if (themed)
                    .{ .fg = colors.free_context, .bg = colors.panel_surface, .bold = !c.chart }
                else
                    .{ .bold = true };
                const bw = terminal.textWidth(badge.text);
                const show_badge = bw != 0 and bw + 2 < header.cols;
                const title_cols = if (show_badge) header.cols -| (bw + 2) else header.cols;
                _ = try w.drawPreview(header.sub(0, 0, title_cols, 1), c.title, title_style);
                if (show_badge) {
                    const is_muted = std.meta.eql(badge.fg, colors.free_context);
                    const bstyle: canvas.Style = if (themed)
                        .{ .fg = badge.fg, .bg = colors.panel_surface, .bold = badge.bold }
                    else
                        .{ .fg = if (is_muted) .default else badge.fg, .bold = badge.bold, .dim = is_muted };
                    _ = try header.text(header.cols - bw, 0, badge.text, bstyle);
                }
                break :blk card_rect.dock(.top, 2, 0).body;
            } else card_rect;

            const inner = body_rect.view(view).sub(pad, 0, body_rect.cols -| (pad * 2), body_rect.rows);
            if (c.chart) {
                if (!chart_ready) continue;
                try chart.drawWith(inner, .{
                    .show_header = !c.heading,
                    .bg = bg,
                    .track = true,
                    .area_fill = true,
                    .grid = themed,
                    .headline = themed and c.heading,
                });
            } else {
                const text_style: canvas.Style = if (themed)
                    .{ .fg = .white, .bg = colors.panel_surface }
                else
                    .{};
                _ = try w.drawText(inner, c.body, .{ .wrap = .words, .style = text_style });
            }
        }
    }
};

fn bodyCols(area_cols: usize, heading: bool) usize {
    return if (heading and area_cols >= 24) area_cols - 2 else area_cols;
}

test "responsive panels never hide inaccessible content" {
    const t = std.testing;
    const source = "## chart: CPU\na: 3\n## RAM\ntext\n## IO\nmore\n## Net\nlast";
    const narrow = Layout.render(source, 40, .{}).?;
    try t.expectEqual(2, narrow.rows);
    try t.expectEqual(1, narrow.hit(7, 0, .{}).?.selection.panel);
    try t.expect(narrow.hit(5, 0, .{}) == null);
    try t.expectEqual(7, Layout.render(source, 66, .{}).?.rows);
    try t.expectEqual(15, Layout.render(source, 40, null).?.rows);
    try t.expectEqual(15, Layout.render(source, 18, .{}).?.rows);
    try t.expect(Layout.render("## A\ntext\n## chart: B\nbad", 40, .{}) == null);
    try t.expect(Layout.render("# A\n# B\n## C\ntext", 40, .{}) == null);

    const lines =
        \\# 7d
        \\## chart: CPU
        \\type: line
        \\unit: %
        \\Mon: 40
        \\Tue: 70
        \\## chart: RAM
        \\type: line
        \\unit: GiB
        \\Mon: 16
        \\Tue: 24
        \\# 30d
        \\## chart: CPU
        \\type: line
        \\unit: %
        \\W1: 45
        \\W2: 65
        \\## chart: RAM
        \\type: line
        \\unit: GiB
        \\W1: 18
        \\W2: 22
    ;
    // Toggle + tabs + 9-row line chart in narrow mode; toggle + 10-row side-by-side grid at 66 cols.
    try t.expectEqual(11, Layout.render(lines, 40, .{}).?.rows);
    try t.expectEqual(11, Layout.render(lines, 66, .{}).?.rows);
}

test "themed tiles draw surface fill and fallback draws hairlines without reflow" {
    const t = std.testing;
    const source =
        \\# 7d
        \\## chart: Latency
        \\type: line
        \\unit: ms
        \\better: lower
        \\Mon: 72
        \\Thu: 52
        \\Sun: 38
        \\## chart: Memory
        \\unit: MiB
        \\better: lower
        \\base: 100
        \\simd: 58
        \\cache: 44
        \\# 30d
        \\## chart: Latency
        \\type: line
        \\unit: ms
        \\better: lower
        \\W1: 80
        \\W4: 41
        \\## chart: Memory
        \\unit: MiB
        \\better: lower
        \\base: 104
        \\simd: 61
        \\cache: 46
    ;

    // Option B (no palette active): hairline rule, column divider, no background tint.
    canvas.setPalette(null);
    const unthemed_layout = Layout.render(source, 72, .{}).?;
    var c_plain = canvas.Canvas.init(t.allocator);
    defer c_plain.deinit();
    try unthemed_layout.draw(try c_plain.begin(.{ .cols = 72, .rows = unthemed_layout.rows }));
    var plain_out: std.Io.Writer.Allocating = .init(t.allocator);
    defer plain_out.deinit();
    try c_plain.write(&plain_out.writer);
    try t.expect(std.mem.find(u8, plain_out.written(), "─") != null);
    try t.expect(std.mem.find(u8, plain_out.written(), "│") != null);
    try t.expect(std.mem.find(u8, plain_out.written(), "▔") == null);
    try t.expect(std.mem.find(u8, plain_out.written(), "-47.2%") != null);
    // Equalized card heights: both cards in the row share the same height.
    try t.expectEqual(unthemed_layout.cards[0].area.rows, unthemed_layout.cards[1].area.rows);

    // Option C (palette active): same row count, raised surface tint, accent bar, headline KPI.
    var p: canvas.Palette = .{
        .black = .{ .rgb = .{ 0x31, 0x32, 0x44 } },
        .red = .{ .rgb = .{ 0xf3, 0x8b, 0xa8 } },
        .green = .{ .rgb = .{ 0xa6, 0xe3, 0xa1 } },
        .yellow = .{ .rgb = .{ 0xf9, 0xe2, 0xaf } },
        .blue = .{ .rgb = .{ 0x89, 0xb4, 0xfa } },
        .magenta = .{ .rgb = .{ 0xcb, 0xa6, 0xf7 } },
        .cyan = .{ .rgb = .{ 0x89, 0xdc, 0xeb } },
        .white = .{ .rgb = .{ 0xcd, 0xd6, 0xf4 } },
    };
    p.indexed[colors.panel_surface.indexed] = .{ .rgb = .{ 0x31, 0x32, 0x44 } };
    p.indexed[colors.panel_track.indexed] = .{ .rgb = .{ 0x45, 0x47, 0x5a } };
    p.indexed[colors.free_context.indexed] = .{ .rgb = .{ 0x93, 0x99, 0xb2 } };
    p.indexed[colors.accent.indexed] = .{ .rgb = .{ 0xb4, 0xbe, 0xfe } };
    canvas.setPalette(p);
    defer canvas.setPalette(null);

    const themed_layout = Layout.render(source, 72, .{}).?;
    try t.expectEqual(unthemed_layout.rows, themed_layout.rows);
    var c_themed = canvas.Canvas.init(t.allocator);
    defer c_themed.deinit();
    try themed_layout.draw(try c_themed.begin(.{ .cols = 72, .rows = themed_layout.rows }));
    var themed_out: std.Io.Writer.Allocating = .init(t.allocator);
    defer themed_out.deinit();
    try c_themed.write(&themed_out.writer);
    try t.expect(std.mem.find(u8, themed_out.written(), "▔") != null);
    try t.expect(std.mem.find(u8, themed_out.written(), "48;2;49;50;68m") != null);
    try t.expect(std.mem.find(u8, themed_out.written(), "38 ms") != null);
    try t.expect(std.mem.find(u8, themed_out.written(), "44 MiB") != null);
    try t.expect(std.mem.find(u8, themed_out.written(), "2 tiles") != null);
}
