//! Layout and widgets over Canvas views. Drawing clips to the view; state
//! (selection, scrolling, focus) stays in the widget, never in globals.
const std = @import("std");
const terminal = @import("terminal.zig");
const canvas = @import("canvas.zig");
const events = @import("events.zig");
const View = canvas.View;
const Style = canvas.Style;

pub const Rect = struct {
    x: usize = 0,
    y: usize = 0,
    cols: usize = 0,
    rows: usize = 0,

    pub fn inset(r: Rect, x: usize, y: usize) Rect {
        const ix = @min(x, r.cols / 2);
        const iy = @min(y, r.rows / 2);
        return .{ .x = r.x + ix, .y = r.y + iy, .cols = r.cols - ix * 2, .rows = r.rows - iy * 2 };
    }
    pub fn centered(r: Rect, cols: usize, rows: usize) Rect {
        const c = @min(cols, r.cols);
        const n = @min(rows, r.rows);
        return .{ .x = r.x + (r.cols - c) / 2, .y = r.y + (r.rows - n) / 2, .cols = c, .rows = n };
    }
    pub fn view(r: Rect, parent: View) View {
        return parent.sub(r.x, r.y, r.cols, r.rows);
    }
};

pub const Direction = enum { horizontal, vertical };
pub const Constraint = union(enum) { fixed: usize, percent: usize, flex: usize };

/// Fixed and percentage areas reserve first, in order, then flexible areas
/// share what's left by weight. `out` can be shorter than the constraints.
pub fn split(area: Rect, direction: Direction, constraints: []const Constraint, gap: usize, out: []Rect) []Rect {
    const n = @min(constraints.len, out.len);
    if (n == 0) return out[0..0];
    const extent = if (direction == .horizontal) area.cols else area.rows;
    const gaps = @min(extent, gap *| (n - 1));
    const avail = extent - gaps;
    // Sizes live in out itself, so there is no arity limit or allocation.
    for (out[0..n]) |*r| r.* = .{};
    var used: usize = 0;
    var weights: usize = 0;
    for (constraints[0..n], out[0..n]) |c, *r| switch (c) {
        .flex => |w| weights += w,
        .fixed => |v| {
            r.cols = @min(v, avail - used);
            used += r.cols;
        },
        .percent => |v| {
            r.cols = @min(avail *| @min(v, 100) / 100, avail - used);
            used += r.cols;
        },
    };
    if (weights > 0) {
        const rest = avail - used;
        var given: usize = 0;
        for (constraints[0..n], out[0..n]) |c, *r| if (c == .flex) {
            r.cols = rest * c.flex / weights;
            given += r.cols;
        };
        var left = rest - given;
        for (constraints[0..n], out[0..n]) |c, *r| {
            if (left == 0) break;
            if (c == .flex and c.flex > 0) {
                r.cols += 1;
                left -= 1;
            }
        }
    }
    var at: usize = 0;
    for (out[0..n], 0..) |*r, i| {
        const size = r.cols;
        r.* = if (direction == .horizontal)
            .{ .x = area.x + at, .y = area.y, .cols = size, .rows = area.rows }
        else
            .{ .x = area.x, .y = area.y + at, .cols = area.cols, .rows = size };
        at += size;
        if (i + 1 < n) at += @min(gap, extent -| at);
    }
    return out[0..n];
}

pub const Alignment = enum { start, center, end };
pub const Wrap = enum { none, cells, words };

/// A run of text under one complete style. Adjacent spans form one flow:
/// a word, a separator, or a newline may sit in any span, and no style
/// carries across a span boundary.
pub const Span = struct {
    text: []const u8,
    style: Style = .{},
};

pub const TextOptions = struct {
    /// The style for `drawText`; `drawSpans` takes the style of each span.
    style: Style = .{},
    wrap: Wrap = .words,
    alignment: Alignment = .start,
    /// Cells indented before each wrapped continuation row, as under a
    /// list marker. The first row of a source line keeps the full width,
    /// and an oversized indent leaves one cell of text. Alignment applies
    /// within what remains, so `.end` still reaches the right edge.
    hanging: usize = 0,
};

/// Draw text, honoring newlines. Word wrap breaks long words by cells.
/// Returns the rows drawn; zero-width and control input can't escape.
pub fn drawText(view: View, bytes: []const u8, options: TextOptions) !usize {
    return drawSpans(view, &.{.{ .text = bytes, .style = options.style }}, options);
}

/// Draw styled spans as one flow, honoring newlines in any span and
/// returning the rows drawn, clipped to the view's rows. Word wrap
/// consumes the separator at a break (even one past the edge, in its own
/// span, or made of several spaces and tabs), breaks long words by cells,
/// and leaves leading indentation alone; `.cells` keeps every space,
/// and `.none` clips each source line to one row. A trailing newline
/// ends the last line rather than adding a blank row.
///
/// `terminal.nextVisible` decides what exists: controls and invalid
/// UTF-8 take no cells in either mode. A glyph wider than the row is
/// dropped with its row, as in a one-column view, so layout always
/// makes progress.
pub fn drawSpans(view: View, spans: []const Span, options: TextOptions) !usize {
    var layout = TextLayout{ .spans = spans, .cols = view.cols, .options = options };
    var drawn: usize = 0;
    while (drawn < view.rows) {
        const row = layout.next() orelse break;
        var x = row.indent + alignAt(view.cols - row.indent, row.width, options.alignment);
        var at = row.start;
        while (at.span < spans.len and (at.span < row.end.span or (at.span == row.end.span and at.offset < row.end.offset))) {
            const span = spans[at.span];
            const end = if (at.span == row.end.span) row.end.offset else span.text.len;
            if (at.offset < end) x += try view.text(x, drawn, span.text[at.offset..end], span.style);
            at = .{ .span = at.span + 1, .offset = 0 };
        }
        drawn += 1;
    }
    return drawn;
}

/// The rows `drawSpans` needs at `cols`, without a row cap; the two
/// share one layout, so they agree wherever the view is tall enough.
/// Zero columns, no spans, and empty spans all measure zero.
pub fn measureSpans(cols: usize, spans: []const Span, options: TextOptions) usize {
    var layout = TextLayout{ .spans = spans, .cols = cols, .options = options };
    var rows: usize = 0;
    while (layout.next()) |_| rows += 1;
    return rows;
}

/// The single layout behind drawing and measuring alike. It hands out
/// one row at a time as a cursor range across spans, which is what lets
/// wrapping ignore span boundaries while drawing still honors them.
const TextLayout = struct {
    spans: []const Span,
    cols: usize,
    options: TextOptions,
    pos: Cursor = .{ .span = 0, .offset = 0 },
    /// Whether the next row continues a source line, and so hangs.
    continuation: bool = false,

    const Cursor = struct { span: usize, offset: usize };
    const Row = struct { start: Cursor, end: Cursor, width: usize, indent: usize };
    const Glyph = struct { start: Cursor, after: Cursor, width: usize, separator: bool };
    const Scan = union(enum) { end: Cursor, newline: Cursor, glyph: Glyph };

    fn normalize(l: *const TextLayout, start: Cursor) Cursor {
        var c = start;
        while (c.span < l.spans.len and c.offset >= l.spans[c.span].text.len) {
            c = .{ .span = c.span + 1, .offset = 0 };
        }
        return c;
    }

    /// The next visible glyph anywhere ahead, a newline, or the end.
    /// Hostile bytes belong to no glyph, so whole spans of them vanish.
    fn scan(l: *const TextLayout, from: Cursor) Scan {
        var c = l.normalize(from);
        while (c.span < l.spans.len) {
            const text = l.spans[c.span].text;
            var i = c.offset;
            if (terminal.nextVisible(text, &i)) |g| return .{ .glyph = .{
                .start = .{ .span = c.span, .offset = g.start },
                .after = l.normalize(.{ .span = c.span, .offset = i }),
                .width = g.width,
                .separator = text[g.start] == ' ' or text[g.start] == '\t',
            } };
            if (i < text.len) return .{ .newline = .{ .span = c.span, .offset = i } };
            c = .{ .span = c.span + 1, .offset = 0 };
        }
        return .{ .end = c };
    }

    fn afterNewline(l: *const TextLayout, at: Cursor) Cursor {
        return l.normalize(.{ .span = at.span, .offset = at.offset + 1 });
    }

    fn finish(l: *TextLayout, start: Cursor, end: Cursor, width: usize, indent: usize, pos: Cursor, continuation: bool) Row {
        l.pos = pos;
        l.continuation = continuation;
        return .{ .start = start, .end = end, .width = width, .indent = indent };
    }

    /// Finish a row whose remainder starts at `from`. A newline or the
    /// end there closes the source line instead of opening a blank
    /// continuation, which covers trailing separators and dropped
    /// wide glyphs alike.
    fn wrapped(l: *TextLayout, start: Cursor, end: Cursor, width: usize, indent: usize, from: Cursor) Row {
        return switch (l.scan(from)) {
            .end => |at| l.finish(start, end, width, indent, at, false),
            .newline => |at| l.finish(start, end, width, indent, l.afterNewline(at), false),
            .glyph => l.finish(start, end, width, indent, from, true),
        };
    }

    fn skipSeparators(l: *const TextLayout, from: Cursor) Cursor {
        var c = from;
        while (true) switch (l.scan(c)) {
            .glyph => |g| {
                if (!g.separator) return c;
                c = g.after;
            },
            .end, .newline => return c,
        };
    }

    fn afterLine(l: *const TextLayout, from: Cursor) Cursor {
        var c = from;
        while (true) switch (l.scan(c)) {
            .glyph => |g| c = g.after,
            .newline => |at| return l.afterNewline(at),
            .end => |at| return at,
        };
    }

    fn next(l: *TextLayout) ?Row {
        l.pos = l.normalize(l.pos);
        if (l.cols == 0 or l.pos.span >= l.spans.len) return null;
        const start = l.pos;
        const indent = if (l.continuation) @min(l.options.hanging, l.cols - 1) else 0;
        const available = l.cols - indent;
        var cursor = start;
        var width: usize = 0;
        var content = false; // visible non-separator cells on this row
        var separator = false; // the previous glyph was one
        // The last separator run after content: the word-break point,
        // recorded even when the run itself runs past the edge.
        var break_at: ?struct { at: Cursor, width: usize } = null;
        while (true) switch (l.scan(cursor)) {
            .end => |at| return l.finish(start, at, width, indent, at, false),
            .newline => |at| return l.finish(start, at, width, indent, l.afterNewline(at), false),
            .glyph => |g| {
                if (g.separator and !separator and content) break_at = .{ .at = g.start, .width = width };
                if (g.width > 0 and width + g.width > available) {
                    if (l.options.wrap == .none) {
                        return l.finish(start, g.start, width, indent, l.afterLine(g.after), false);
                    }
                    if (l.options.wrap == .words) if (break_at) |b| {
                        return l.wrapped(start, b.at, b.width, indent, l.skipSeparators(b.at));
                    };
                    // Wider than the row: the glyph and this row both go.
                    if (width == 0) return l.wrapped(start, g.start, 0, indent, g.after);
                    return l.finish(start, g.start, width, indent, g.start, true);
                }
                width += g.width;
                cursor = g.after;
                separator = g.separator;
                if (!g.separator and g.width > 0) content = true;
            },
        };
    }
};

/// One line with an ellipsis when clipped, like `terminal.preview` but
/// drawn into cells. Returns the cells used.
pub fn drawPreview(view: View, bytes: []const u8, style: Style) !usize {
    if (view.cols == 0 or view.rows == 0) return 0;
    const line = bytes[0 .. std.mem.findScalar(u8, bytes, '\n') orelse bytes.len];
    const total = terminal.textWidth(line);
    if (total <= view.cols) {
        _ = try drawText(view.sub(0, 0, view.cols, 1), line, .{ .style = style, .wrap = .none });
        return total;
    }
    var end: usize = 0;
    var width: usize = 0;
    var i: usize = 0;
    while (terminal.nextVisible(line, &i)) |g| {
        if (g.width > 0 and width + g.width > view.cols - 1) break;
        width += g.width;
        end = i;
    }
    _ = try view.text(0, 0, line[0..end], style);
    _ = try view.text(width, 0, "…", style);
    return width + 1;
}

fn alignAt(cols: usize, width: usize, alignment: Alignment) usize {
    return switch (alignment) {
        .start => 0,
        .center => (cols -| width) / 2,
        .end => cols -| width,
    };
}

pub const Border = enum { none, plain, rounded, double, heavy };
pub const Panel = struct {
    title: []const u8 = "",
    border: Border = .plain,
    style: Style = .{},

    /// Draw the frame and return the clipped interior (possibly empty).
    pub fn draw(p: Panel, view: View) !View {
        if (p.border == .none or view.cols == 0 or view.rows == 0) return view;
        const g: [6][]const u8 = switch (p.border) {
            .none => unreachable,
            .plain => .{ "┌", "┐", "└", "┘", "─", "│" },
            .rounded => .{ "╭", "╮", "╰", "╯", "─", "│" },
            .double => .{ "╔", "╗", "╚", "╝", "═", "║" },
            .heavy => .{ "┏", "┓", "┗", "┛", "━", "┃" },
        };
        if (view.cols < 2 or view.rows < 2) {
            for (0..view.rows) |y| for (0..view.cols) |x| {
                _ = try view.text(x, y, if (view.rows == 1) g[4] else g[5], p.style);
            };
            return view.sub(0, 0, 0, 0);
        }
        _ = try view.text(0, 0, g[0], p.style);
        _ = try view.text(view.cols - 1, 0, g[1], p.style);
        _ = try view.text(0, view.rows - 1, g[2], p.style);
        _ = try view.text(view.cols - 1, view.rows - 1, g[3], p.style);
        for (1..view.cols - 1) |x| {
            _ = try view.text(x, 0, g[4], p.style);
            _ = try view.text(x, view.rows - 1, g[4], p.style);
        }
        for (1..view.rows - 1) |y| {
            _ = try view.text(0, y, g[5], p.style);
            _ = try view.text(view.cols - 1, y, g[5], p.style);
        }
        if (p.title.len > 0 and view.cols > 4) {
            _ = try view.text(2, 0, " ", p.style);
            const room = view.sub(3, 0, view.cols - 4, 1);
            const drawn = try room.text(0, 0, p.title, p.style);
            if (3 + drawn < view.cols - 1) _ = try view.text(3 + drawn, 0, " ", p.style);
        }
        return view.sub(1, 1, view.cols - 2, view.rows - 2);
    }
};

pub fn drawScrollbar(view: View, total: usize, offset: usize, style: Style) !void {
    if (view.cols == 0 or view.rows == 0 or total == 0) return;
    const x = view.cols - 1;
    if (total <= view.rows) {
        for (0..view.rows) |y| _ = try view.text(x, y, "│", style);
        return;
    }
    const thumb = @max(1, (view.rows * view.rows + total - 1) / total);
    const start = @min(offset, total - view.rows) * (view.rows - thumb) / (total - view.rows);
    for (0..view.rows) |y| _ = try view.text(x, y, if (y >= start and y < start + thumb) "█" else "│", style);
}

/// A scroll window that only moves when its target leaves the view.
pub const Scroll = struct {
    offset: usize = 0,
    pub fn ensure(s: *Scroll, index: usize, total: usize, visible: usize) void {
        if (visible == 0 or total <= visible) {
            s.offset = 0;
            return;
        }
        if (index < s.offset) s.offset = index;
        if (index >= s.offset + visible) s.offset = index - visible + 1;
        s.offset = @min(s.offset, total - visible);
    }
};

pub const List = struct {
    items: []const []const u8,
    selected: usize = 0,
    scroll: Scroll = .{},
    style: Style = .{},
    /// The marker and the weight say which row is chosen. Reverse video
    /// is there if a caller asks for it, but painting a whole row by
    /// default makes one item the loudest thing in the panel.
    selected_style: Style = .{ .fg = .cyan, .bold = true },
    scrollbar: bool = false,
    page: usize = 1,

    pub fn move(l: *List, delta: isize) void {
        if (l.items.len == 0) return;
        const at = @as(i128, @min(l.selected, l.items.len - 1)) + delta;
        l.selected = @intCast(@max(0, @min(at, @as(i128, l.items.len - 1))));
    }
    pub fn handleKey(l: *List, key: events.Key) bool {
        switch (key.code) {
            .up => l.move(-1),
            .down => l.move(1),
            .page_up => l.move(-@as(isize, @intCast(@max(1, l.page)))),
            .page_down => l.move(@intCast(@max(1, l.page))),
            .home => l.selected = 0,
            .end => l.selected = l.items.len -| 1,
            .character => if (!key.ctrl and !key.alt and key.char == 'k') l.move(-1) else if (!key.ctrl and !key.alt and key.char == 'j') l.move(1) else return false,
            else => return false,
        }
        return true;
    }
    pub fn draw(l: *List, view: View) !void {
        if (view.cols == 0 or view.rows == 0 or l.items.len == 0) return;
        l.page = view.rows;
        l.selected = @min(l.selected, l.items.len - 1);
        l.scroll.ensure(l.selected, l.items.len, view.rows);
        const bar = l.scrollbar and l.items.len > view.rows and view.cols > 2;
        const body = view.sub(0, 0, view.cols -| @intFromBool(bar), view.rows);
        for (0..@min(view.rows, l.items.len - l.scroll.offset)) |y| {
            const i = l.scroll.offset + y;
            const on = i == l.selected;
            const style = if (on) l.selected_style else l.style;
            const row = body.sub(0, y, body.cols, 1);
            if (on and (style.reverse or style.bg != .default)) try row.fill(style);
            _ = try row.text(0, 0, if (on) "› " else "  ", style);
            if (body.cols > 2) _ = try drawPreview(body.sub(2, y, body.cols - 2, 1), l.items[i], style);
        }
        if (bar) try drawScrollbar(view, l.items.len, l.scroll.offset, l.style);
    }
};

pub const Table = struct {
    headers: []const []const u8 = &.{},
    rows: []const []const []const u8,
    /// Cell widths; empty splits the view evenly. Short lists hide the rest.
    widths: []const usize = &.{},
    gap: usize = 2,
    selected: ?usize = null,
    scroll: Scroll = .{},
    style: Style = .{},
    header_style: Style = .{ .bold = true },
    selected_style: Style = .{ .fg = .cyan, .bold = true },

    pub fn draw(t: *Table, view: View) !void {
        const cols = if (t.headers.len > 0) t.headers.len else if (t.rows.len > 0) t.rows[0].len else 0;
        if (view.cols == 0 or view.rows == 0 or cols == 0) return;
        var y: usize = 0;
        if (t.headers.len > 0) {
            try t.drawRow(view, 0, t.headers, t.header_style, cols);
            y = 1;
            if (view.rows > 2) {
                for (0..view.cols) |x| _ = try view.text(x, 1, "─", t.style);
                y = 2;
            }
        }
        if (y >= view.rows) return;
        const visible = view.rows - y;
        if (t.selected) |*s| {
            s.* = @min(s.*, t.rows.len -| 1);
            t.scroll.ensure(s.*, t.rows.len, visible);
        } else t.scroll.offset = @min(t.scroll.offset, t.rows.len -| visible);
        for (0..@min(visible, t.rows.len -| t.scroll.offset)) |i| {
            const at = t.scroll.offset + i;
            const on = t.selected != null and t.selected.? == at;
            const style = if (on) t.selected_style else t.style;
            if (on and (style.reverse or style.bg != .default)) try view.sub(0, y + i, view.cols, 1).fill(style);
            try t.drawRow(view, y + i, t.rows[at], style, cols);
        }
    }
    fn drawRow(t: *const Table, view: View, y: usize, cells: []const []const u8, style: Style, cols: usize) !void {
        const gaps = @min(view.cols, t.gap *| (cols - 1));
        const base = (view.cols - gaps) / cols;
        const extra = (view.cols - gaps) % cols;
        var x: usize = 0;
        for (0..cols) |i| {
            const w = if (t.widths.len > 0) (if (i < t.widths.len) t.widths[i] else 0) else base + @intFromBool(i < extra);
            if (x >= view.cols) break;
            if (i < cells.len and w > 0) _ = try drawPreview(view.sub(x, y, @min(w, view.cols - x), 1), cells[i], style);
            x += w + t.gap;
        }
    }
};

pub const Tabs = struct {
    items: []const []const u8,
    selected: usize = 0,
    offset: usize = 0,
    style: Style = .{ .dim = true },
    selected_style: Style = .{ .bold = true, .underline = true },

    pub fn handleKey(t: *Tabs, key: events.Key) bool {
        if (t.items.len == 0) return false;
        switch (key.code) {
            .left => t.selected = @min(t.selected, t.items.len - 1) -| 1,
            .right => t.selected = @min(@min(t.selected, t.items.len - 1) + 1, t.items.len - 1),
            .home => t.selected = 0,
            .end => t.selected = t.items.len - 1,
            else => return false,
        }
        return true;
    }
    pub fn draw(t: *Tabs, view: View) !void {
        if (view.cols == 0 or view.rows == 0 or t.items.len == 0) return;
        t.selected = @min(t.selected, t.items.len - 1);
        if (t.selected < t.offset) t.offset = t.selected;
        while (true) {
            var used: usize = 0;
            for (t.items[t.offset .. t.selected + 1]) |item| used += terminal.textWidth(item) + 3;
            if (used - 1 <= view.cols or t.offset == t.selected) break;
            t.offset += 1;
        }
        var x: usize = 0;
        for (t.items[t.offset..], t.offset..) |item, i| {
            if (x >= view.cols) break;
            const style = if (i == t.selected) t.selected_style else t.style;
            const room = view.sub(x, 0, view.cols - x, 1);
            _ = try room.text(0, 0, " ", style);
            const drawn = if (room.cols > 1) try drawText(room.sub(1, 0, room.cols - 1, 1), item, .{ .style = style, .wrap = .none }) else 0;
            _ = drawn;
            const w = @min(terminal.textWidth(item) + 2, view.cols - x);
            if (w > 1) _ = try room.text(w - 1, 0, " ", style);
            x += w + 1;
        }
    }
};

/// Focus over a caller-defined number of stops. Tab cycles; Shift-Tab backs up.
pub const Focus = struct {
    count: usize,
    index: usize = 0,
    pub fn next(f: *Focus) void {
        if (f.count > 0) f.index = (f.index + 1) % f.count;
    }
    pub fn previous(f: *Focus) void {
        if (f.count > 0) f.index = (f.index + f.count - 1) % f.count;
    }
    pub fn handleKey(f: *Focus, key: events.Key) bool {
        if (key.code != .tab) return false;
        if (key.shift) f.previous() else f.next();
        return true;
    }
    pub fn focused(f: Focus, index: usize) bool {
        return f.count > 0 and f.index % f.count == index;
    }
};

pub fn progress(view: View, fraction: f32, style: Style, empty: Style) !void {
    if (view.cols == 0 or view.rows == 0) return;
    const f: f32 = if (!(fraction > 0)) 0 else @min(fraction, 1);
    const eighths: usize = @intFromFloat(@round(f * @as(f32, @floatFromInt(view.cols * 8))));
    const partial = [_][]const u8{ "", "▏", "▎", "▍", "▌", "▋", "▊", "▉" };
    for (0..view.cols) |x| {
        if (x < eighths / 8) {
            _ = try view.text(x, 0, "█", style);
        } else if (x == eighths / 8 and eighths % 8 > 0) {
            _ = try view.text(x, 0, partial[eighths % 8], style);
        } else _ = try view.text(x, 0, "░", empty);
    }
}

/// Left text gives way to the right, so a narrow status bar keeps its summary.
pub fn statusBar(view: View, left: []const u8, right: []const u8, style: Style) !void {
    if (view.cols == 0 or view.rows == 0) return;
    try view.sub(0, 0, view.cols, 1).fill(style);
    const rw = @min(terminal.textWidth(right), view.cols);
    if (view.cols > rw + 1) _ = try drawPreview(view.sub(0, 0, view.cols - rw - 1, 1), left, style);
    if (rw > 0) _ = try drawPreview(view.sub(view.cols - rw, 0, rw, 1), right, style);
}

pub fn checkbox(view: View, label: []const u8, checked: bool, style: Style) !void {
    if (view.cols == 0 or view.rows == 0) return;
    _ = try view.text(0, 0, if (checked) "[✓] " else "[ ] ", style);
    if (view.cols > 4) _ = try drawText(view.sub(4, 0, view.cols - 4, 1), label, .{ .style = style, .wrap = .none });
}

test "layout reserves fixed areas, then shares the remainder" {
    var out: [4]Rect = undefined;
    const got = split(.{ .cols = 20, .rows = 3 }, .horizontal, &.{ .{ .fixed = 5 }, .{ .flex = 2 }, .{ .flex = 1 } }, 1, &out);
    try std.testing.expectEqual(@as(usize, 3), got.len);
    try std.testing.expectEqual(Rect{ .x = 0, .y = 0, .cols = 5, .rows = 3 }, got[0]);
    try std.testing.expectEqual(Rect{ .x = 6, .y = 0, .cols = 9, .rows = 3 }, got[1]);
    try std.testing.expectEqual(Rect{ .x = 16, .y = 0, .cols = 4, .rows = 3 }, got[2]);
    try std.testing.expectEqual(Rect{ .x = 3, .y = 2, .cols = 4, .rows = 2 }, (Rect{ .cols = 10, .rows = 6 }).centered(4, 2));
    // Oversized constraints clamp in order instead of overflowing.
    const tiny = split(.{ .cols = 4, .rows = 1 }, .horizontal, &.{ .{ .fixed = 99 }, .{ .flex = 1 } }, 1, &out);
    try std.testing.expectEqual(@as(usize, 3), tiny[0].cols);
    try std.testing.expectEqual(@as(usize, 0), tiny[1].cols);
}

fn render(c: *canvas.Canvas) !std.Io.Writer.Allocating {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    errdefer out.deinit();
    try c.write(&out.writer);
    return out;
}

test "text wraps by word, breaks long words, and clips tiny wide glyphs" {
    var c = canvas.Canvas.init(std.testing.allocator);
    defer c.deinit();
    const v = try c.begin(.{ .cols = 7, .rows = 4 });
    try std.testing.expectEqual(@as(usize, 4), try drawText(v, "hello brave world! abcdefgh", .{}));
    var out = try render(&c);
    defer out.deinit();
    try std.testing.expectEqualStrings("hello\nbrave\nworld!\nabcdefg", out.written());
    const one = try c.begin(.{ .cols = 1, .rows = 2 });
    _ = try drawText(one, "界x", .{ .wrap = .cells });
    out.writer.end = 0;
    try c.write(&out.writer);
    try std.testing.expectEqualStrings("\nx", out.written());
}

test "hostile bytes take no cells when measuring, clipping, or aligning" {
    var c = canvas.Canvas.init(std.testing.allocator);
    defer c.deinit();
    const junk = "\x7f\xc2\x85\xff"; // DEL, a C1 control, invalid UTF-8
    try std.testing.expectEqual(@as(usize, 4), terminal.textWidth("ab" ++ junk ++ "cd"));
    // Exactly at the boundary, the junk earns neither an ellipsis...
    try std.testing.expectEqual(@as(usize, 4), try drawPreview(try c.begin(.{ .cols = 4, .rows = 1 }), "ab" ++ junk ++ "cd", .{}));
    var out = try render(&c);
    defer out.deinit();
    try std.testing.expectEqualStrings("abcd", out.written());
    // ...nor a gap before a real one.
    try std.testing.expectEqual(@as(usize, 4), try drawPreview(try c.begin(.{ .cols = 4, .rows = 1 }), "a" ++ junk ++ "bcde", .{}));
    out.writer.end = 0;
    try c.write(&out.writer);
    try std.testing.expectEqualStrings("abc…", out.written());
    // Alignment and wrapping count the same cells the canvas shows.
    _ = try drawText(try c.begin(.{ .cols = 4, .rows = 1 }), "a" ++ junk ++ "b", .{ .alignment = .end });
    out.writer.end = 0;
    try c.write(&out.writer);
    try std.testing.expectEqualStrings("  ab", out.written());
    _ = try drawText(try c.begin(.{ .cols = 2, .rows = 2 }), "a" ++ junk ++ "bc", .{ .wrap = .cells });
    out.writer.end = 0;
    try c.write(&out.writer);
    try std.testing.expectEqualStrings("ab\nc", out.written());
}

test "widgets clip, scroll to selection, and keep narrow summaries" {
    var c = canvas.Canvas.init(std.testing.allocator);
    defer c.deinit();
    var list = List{ .items = &.{ "one", "two", "three", "four" }, .selected = 0 };
    try std.testing.expect(list.handleKey(.{ .code = .end }));
    const v = try c.begin(.{ .cols = 12, .rows = 4 });
    const inner = try (Panel{ .title = "Files", .border = .rounded }).draw(v);
    try list.draw(inner);
    try std.testing.expectEqual(@as(usize, 2), list.scroll.offset);
    var out = try render(&c);
    defer out.deinit();
    try std.testing.expect(std.mem.find(u8, out.written(), "four") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "one") == null);
    // Selection is a marker and an accent by default, not reverse video.
    try std.testing.expect(std.mem.find(u8, out.written(), "\x1b[7m") == null);
    try std.testing.expect(std.mem.find(u8, out.written(), "\x1b[1;36m› four") != null);

    const bar = try c.begin(.{ .cols = 8, .rows = 1 });
    try statusBar(bar, "a long filename", "3/9", .{});
    out.writer.end = 0;
    try c.write(&out.writer);
    try std.testing.expectEqualStrings("a l… 3/9", out.written());
}

test "table, tabs, focus and progress handle their edges" {
    var c = canvas.Canvas.init(std.testing.allocator);
    defer c.deinit();
    var table = Table{ .headers = &.{ "name", "n" }, .rows = &.{ &.{ "a", "1" }, &.{"b"} }, .widths = &.{ 4, 2 } };
    try table.draw(try c.begin(.{ .cols = 8, .rows = 4 }));
    var out = try render(&c);
    defer out.deinit();
    try std.testing.expect(std.mem.find(u8, out.written(), "name") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "b") != null);
    var tabs = Tabs{ .items = &.{ "first", "second", "third" }, .selected = 2 };
    try tabs.draw(try c.begin(.{ .cols = 9, .rows = 1 }));
    out.writer.end = 0;
    try c.write(&out.writer);
    try std.testing.expect(std.mem.find(u8, out.written(), "third") != null);
    var focus = Focus{ .count = 2 };
    try std.testing.expect(focus.handleKey(.{ .code = .tab, .shift = true }));
    try std.testing.expect(focus.focused(1));
    try progress(try c.begin(.{ .cols = 4, .rows = 1 }), 0.5, .{}, .{});
    out.writer.end = 0;
    try c.write(&out.writer);
    try std.testing.expectEqualStrings("██░░", out.written());
}

/// Draw at exactly the measured height, so both numbers and the cells
/// are checked together.
fn expectSpans(c: *canvas.Canvas, cols: usize, rows: usize, spans: []const Span, options: TextOptions, expected: []const u8) !void {
    try std.testing.expectEqual(rows, measureSpans(cols, spans, options));
    try std.testing.expectEqual(rows, try drawSpans(try c.begin(.{ .cols = cols, .rows = rows }), spans, options));
    var out = try render(c);
    defer out.deinit();
    try std.testing.expectEqualStrings(expected, out.written());
}

test "spans wrap as one flow and styles do not leak" {
    var c = canvas.Canvas.init(std.testing.allocator);
    defer c.deinit();
    // A word split across spans doesn't break, and a separator in its
    // own span past the edge doesn't indent the continuation.
    try expectSpans(&c, 5, 2, &.{ .{ .text = "hel" }, .{ .text = "lo" }, .{ .text = " " }, .{ .text = "wor" }, .{ .text = "ld" } }, .{}, "hello\nworld");
    // Runs of tabs and spaces go whole, trailing ones without a blank row.
    try expectSpans(&c, 4, 3, &.{ .{ .text = "ab\t  " }, .{ .text = "cd ef" } }, .{}, "ab\ncd\nef");
    try expectSpans(&c, 4, 2, &.{ .{ .text = "abc   " }, .{ .text = "\nxy" } }, .{}, "abc\nxy");
    // Bold red stops at the plain span; green survives the wrap its own
    // separator caused, then stops at the newline.
    try expectSpans(&c, 4, 3, &.{
        .{ .text = "ab", .style = .{ .fg = .red, .bold = true } },
        .{ .text = "cd" },
        .{ .text = " ef", .style = .{ .fg = .green } },
        .{ .text = "\ngh" },
    }, .{}, "\x1b[1;31mab\x1b[0mcd\n\x1b[32mef\x1b[0m\ngh");
    const junk = "\x7f\xc2\x85\xff";
    try expectSpans(&c, 2, 2, &.{ .{ .text = "a" ++ junk }, .{ .text = junk }, .{ .text = "" }, .{ .text = "b" }, .{ .text = junk ++ "c" } }, .{ .wrap = .cells }, "ab\nc");
    try expectSpans(&c, 8, 0, &.{}, .{}, "");
    try expectSpans(&c, 8, 0, &.{ .{ .text = "" }, .{ .text = "" } }, .{}, "");
    try expectSpans(&c, 8, 1, &.{ .{ .text = "a" }, .{ .text = "\n" } }, .{}, "a");
    try expectSpans(&c, 8, 1, &.{.{ .text = "\n" }}, .{}, "");
}

test "hanging indent, cell wrap, and clipping keep their shapes" {
    var c = canvas.Canvas.init(std.testing.allocator);
    defer c.deinit();
    // A list: continuations hang under the text, the next marker doesn't.
    try expectSpans(&c, 12, 3, &.{
        .{ .text = "• ", .style = .{ .dim = true } },
        .{ .text = "first item wr" },
        .{ .text = "aps here" },
        .{ .text = "\n• next one" },
    }, .{ .hanging = 2 }, "\x1b[2m• \x1b[0mfirst item\n  wraps here\n• next one");
    // Code keeps its spaces and splits identifiers by cells.
    try expectSpans(&c, 10, 3, &.{ .{ .text = "  x = alpha" }, .{ .text = "  +  beta;" } }, .{ .wrap = .cells, .hanging = 4 }, "  x = alph\n    a  +\n    beta;");
    // No wrap clips each source line once, empty lines included, and a
    // glyph too wide for the view can't spill the rest of its line.
    try expectSpans(&c, 4, 4, &.{ .{ .text = "abcdef" }, .{ .text = "gh\nxy" }, .{ .text = "\n\nz" } }, .{ .wrap = .none, .hanging = 2 }, "abcd\nxy\n\nz");
    try expectSpans(&c, 1, 2, &.{ .{ .text = "界x" }, .{ .text = "\ny" } }, .{ .wrap = .none }, "\ny");
    try expectSpans(&c, 1, 2, &.{ .{ .text = "界" }, .{ .text = "x" } }, .{ .wrap = .cells }, "\nx");
    // Alignment works in what the indent leaves: centered shifts right,
    // end still reaches the edge. An oversized indent leaves one cell.
    try std.testing.expectEqual(@as(usize, 2), try drawText(try c.begin(.{ .cols = 9, .rows = 2 }), "aaaa bbbb cccc", .{ .hanging = 2, .alignment = .center }));
    var out = try render(&c);
    defer out.deinit();
    try std.testing.expectEqualStrings("aaaa bbbb\n   cccc", out.written());
    try expectSpans(&c, 9, 2, &.{.{ .text = "aaaa bbbb cccc" }}, .{ .hanging = 2, .alignment = .end }, "aaaa bbbb\n     cccc");
    try expectSpans(&c, 4, 3, &.{.{ .text = "abcdef" }}, .{ .hanging = 99, .wrap = .cells }, "abcd\n   e\n   f");
    // The view's rows cap drawing, not measuring.
    const tall = &[_]Span{.{ .text = "one two three four" }};
    try std.testing.expectEqual(@as(usize, 4), measureSpans(5, tall, .{}));
    try std.testing.expectEqual(@as(usize, 2), try drawSpans(try c.begin(.{ .cols = 5, .rows = 2 }), tall, .{}));
}

test "measuring spans agrees with drawing them" {
    var c = canvas.Canvas.init(std.testing.allocator);
    defer c.deinit();
    const junk = "\x7f\xc2\x85\xff\x1b[31m";
    const cases = [_][]const Span{
        &.{},
        &.{ .{ .text = "" }, .{ .text = "" } },
        &.{ .{ .text = "\n" }, .{ .text = "\n\n" } },
        &.{ .{ .text = "• " }, .{ .text = "a list item that wr" }, .{ .text = "aps nicely" }, .{ .text = "\n• " }, .{ .text = "anotheronewithoutspaces and more" } },
        &.{ .{ .text = "    if (x)  return " }, .{ .text = "alpha + beta;\n" }, .{ .text = "    else  return  0;" } },
        &.{ .{ .text = "界界" ++ junk }, .{ .text = junk }, .{ .text = "\tx 界 y\n" }, .{ .text = "e\u{301} combined" } },
        &.{ .{ .text = "   leading and    " }, .{ .text = "internal   spaces   " }, .{ .text = "\nnext line\n" } },
        &.{.{ .text = "plain prose with several ordinary words in it" }},
    };
    const options = [_]TextOptions{
        .{},
        .{ .hanging = 2 },
        .{ .hanging = 6, .alignment = .center },
        .{ .hanging = 99, .alignment = .end },
        .{ .wrap = .cells, .hanging = 4 },
        .{ .wrap = .cells, .alignment = .center },
        .{ .wrap = .none },
        .{ .wrap = .none, .hanging = 3, .alignment = .end },
    };
    for (cases) |spans| for ([_]usize{ 0, 1, 2, 3, 4, 5, 7, 9, 12, 20, 40 }) |cols| for (options) |opts| {
        const view = try c.begin(.{ .cols = cols, .rows = 256 });
        try std.testing.expectEqual(measureSpans(cols, spans, opts), try drawSpans(view, spans, opts));
    };
}
