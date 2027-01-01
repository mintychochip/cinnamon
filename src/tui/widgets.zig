//! Layout and widgets over Canvas views. Drawing clips to the view; state
//! (selection, scrolling, focus) stays in the widget, never in globals.
const std = @import("std");
const terminal = @import("terminal.zig");
const canvas = @import("canvas.zig");
const events = @import("events.zig");
const View = canvas.View;
const Style = canvas.Style;

pub const Edge = enum { top, bottom, left, right };
pub const Dock = struct { bar: Rect, body: Rect };
pub const Anchor = enum {
    top_left,
    top_center,
    top_right,
    center_left,
    center,
    center_right,
    bottom_left,
    bottom_center,
    bottom_right,
};

pub const Rect = struct {
    x: usize = 0,
    y: usize = 0,
    cols: usize = 0,
    rows: usize = 0,

    pub fn fromView(v: View) Rect {
        return .{ .x = v.x, .y = v.y, .cols = v.cols, .rows = v.rows };
    }
    pub fn contains(r: Rect, col: usize, row: usize) bool {
        return col >= r.x and row >= r.y and col - r.x < r.cols and row - r.y < r.rows;
    }
    pub fn inset(r: Rect, x: usize, y: usize) Rect {
        const ix = @min(x, r.cols / 2);
        const iy = @min(y, r.rows / 2);
        return .{ .x = r.x + ix, .y = r.y + iy, .cols = r.cols - ix * 2, .rows = r.rows - iy * 2 };
    }
    /// Attach a fixed-size bar to one edge and return it alongside the remaining body.
    pub fn dock(r: Rect, edge: Edge, size: usize, gap: usize) Dock {
        const horizontal = edge == .top or edge == .bottom;
        const extent = if (horizontal) r.rows else r.cols;
        const bar_size = @min(size, extent);
        const rem = extent - bar_size;
        const used_gap = @min(gap, rem);
        const body_size = rem - used_gap;
        return switch (edge) {
            .top => .{
                .bar = .{ .x = r.x, .y = r.y, .cols = r.cols, .rows = bar_size },
                .body = .{ .x = r.x, .y = r.y + bar_size + used_gap, .cols = r.cols, .rows = body_size },
            },
            .bottom => .{
                .body = .{ .x = r.x, .y = r.y, .cols = r.cols, .rows = body_size },
                .bar = .{ .x = r.x, .y = r.y + body_size + used_gap, .cols = r.cols, .rows = bar_size },
            },
            .left => .{
                .bar = .{ .x = r.x, .y = r.y, .cols = bar_size, .rows = r.rows },
                .body = .{ .x = r.x + bar_size + used_gap, .y = r.y, .cols = body_size, .rows = r.rows },
            },
            .right => .{
                .body = .{ .x = r.x, .y = r.y, .cols = body_size, .rows = r.rows },
                .bar = .{ .x = r.x + body_size + used_gap, .y = r.y, .cols = bar_size, .rows = r.rows },
            },
        };
    }
    /// Place a `cols × rows` box inside `r` at `pos`, inset by `pad_x` / `pad_y`.
    pub fn anchor(r: Rect, pos: Anchor, cols: usize, rows: usize, pad_x: usize, pad_y: usize) Rect {
        const inner = r.inset(pad_x, pad_y);
        const c = @min(cols, inner.cols);
        const n = @min(rows, inner.rows);
        const x = switch (pos) {
            .top_left, .center_left, .bottom_left => inner.x,
            .top_center, .center, .bottom_center => inner.x + (inner.cols - c) / 2,
            .top_right, .center_right, .bottom_right => inner.x + inner.cols - c,
        };
        const y = switch (pos) {
            .top_left, .top_center, .top_right => inner.y,
            .center_left, .center, .center_right => inner.y + (inner.rows - n) / 2,
            .bottom_left, .bottom_center, .bottom_right => inner.y + inner.rows - n,
        };
        return .{ .x = x, .y = y, .cols = c, .rows = n };
    }
    pub fn centered(r: Rect, cols: usize, rows: usize) Rect {
        return r.anchor(.center, cols, rows, 0, 0);
    }
    pub fn view(r: Rect, parent: View) View {
        return parent.sub(r.x, r.y, r.cols, r.rows);
    }
};

/// Return a clipped subview for drawing over `parent`, optionally filling
/// the backdrop so underlying content doesn't bleed through.
pub fn overlay(parent: View, rect: Rect, bg: ?Style) !View {
    const sub = rect.view(parent);
    if (bg) |style| try sub.fill(style);
    return sub;
}

/// How many columns of at least `min_cell` cells fit in `avail`, up to `max_cols`.
pub fn fitColumns(avail: usize, min_cell: usize, gap: usize, max_cols: usize) usize {
    if (max_cols == 0) return 0;
    if (min_cell == 0) return max_cols;
    if (avail < min_cell) return 1;
    const stride = min_cell +| gap;
    const fit = 1 + (avail - min_cell) / stride;
    return @min(fit, max_cols);
}

fn distributeCell(start: usize, extent: usize, count: usize, gap: usize, i: usize) struct { pos: usize, size: usize } {
    const total_gaps = @min(extent, gap *| (count - 1));
    const avail = extent - total_gaps;
    const base = avail / count;
    const extra = avail % count;
    const size = base + @intFromBool(i < extra);
    const gap_offset = if (total_gaps == gap *| (count - 1)) i *| gap else @min(extent, i *| gap);
    const pos = start + i * base + @min(i, extra) + gap_offset;
    return .{ .pos = pos, .size = size };
}

/// Divide `area` into `col_count × row_count` cells in row-major order.
/// Remainder cells go to leading columns and rows, matching `split(.flex)`.
pub fn grid(area: Rect, col_count: usize, row_count: usize, col_gap: usize, row_gap: usize, out: []Rect) []Rect {
    if (col_count == 0 or row_count == 0 or out.len == 0) return out[0..0];
    var filled: usize = 0;
    for (0..row_count) |row| {
        const y = distributeCell(area.y, area.rows, row_count, row_gap, row);
        for (0..col_count) |col| {
            if (filled == out.len) return out[0..filled];
            const x = distributeCell(area.x, area.cols, col_count, col_gap, col);
            out[filled] = .{ .x = x.pos, .y = y.pos, .cols = x.size, .rows = y.size };
            filled += 1;
        }
    }
    return out[0..filled];
}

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
    /// Unrevealed cells of the final word. Predict its break without
    /// drawing those cells or changing the visible row width.
    word_tail: usize = 0,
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
    return drawSpansAt(view, spans, options, 0);
}

/// Like `drawSpans`, skipping `skip_rows` wrapped rows first for scrolling.
pub fn drawSpansAt(view: View, spans: []const Span, options: TextOptions, skip_rows: usize) !usize {
    var layout = TextLayout{ .spans = spans, .cols = view.cols, .options = options };
    var skipped: usize = 0;
    while (skipped < skip_rows) : (skipped += 1) {
        if (layout.next() == null) return 0;
    }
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
            .end => |at| {
                if (l.options.wrap == .words and !separator and l.options.word_tail > available - width) {
                    if (break_at) |b| return l.wrapped(start, b.at, b.width, indent, l.skipSeparators(b.at));
                }
                return l.finish(start, at, width, indent, at, false);
            },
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

/// Vertical navigation. Only up/down wrap; paging always stops at an edge.
pub fn navigate(index: *usize, count: usize, page: usize, wrap: bool, key: events.Key) bool {
    if (count == 0) return false;
    const last = count - 1;
    const at = @min(index.*, last);
    const step = @max(page, 1);
    index.* = switch (key.code) {
        .up => if (wrap and at == 0) last else at -| 1,
        .down => if (wrap and at == last) 0 else @min(last, at + 1),
        .home => 0,
        .end => last,
        .page_up => at -| step,
        .page_down => @min(last, at +| step),
        else => return false,
    };
    return true;
}

/// A window over custom rows without a selected item. Call resize before
/// drawing rows [top, end()); navigation moves the window itself.
pub const Viewport = struct {
    top: usize = 0,
    page: usize = 0,
    total: usize = 0,

    pub fn resize(v: *Viewport, total: usize, height: usize) void {
        v.total = total;
        v.page = @min(total, height);
        v.top = @min(v.top, total -| @max(v.page, 1));
    }

    pub fn end(v: Viewport) usize {
        return v.top + v.page;
    }

    pub fn handleKey(v: *Viewport, key: events.Key) bool {
        if (v.page == 0) return false;
        return navigate(&v.top, v.total - v.page + 1, v.page, false, key);
    }
};

test "viewport clamps after shrinking, growing and hiding the body" {
    const t = std.testing;
    var v: Viewport = .{};
    v.resize(11, 4);
    try t.expect(v.handleKey(.{ .code = .page_down }));
    try t.expectEqual(4, v.top);
    try t.expect(v.handleKey(.{ .code = .page_down }));
    try t.expectEqual(7, v.top);
    try t.expectEqual(11, v.end());
    v.resize(11, 0);
    try t.expectEqual(v.top, v.end());
    try t.expect(!v.handleKey(.{ .code = .end }));
    v.resize(11, 8);
    try t.expectEqual(3, v.top);
    v.resize(2, 8);
    try t.expectEqual(0, v.top);
    try t.expectEqual(2, v.end());
    v.resize(0, 8);
    try t.expectEqual(0, v.end());
}

/// Convert a canvas-relative mouse event to local coordinates inside a clipped view.
pub fn mouseIn(view: View, mouse: events.Mouse) ?events.Mouse {
    if (mouse.col < view.x or mouse.row < view.y) return null;
    var local = mouse;
    local.col -= view.x;
    local.row -= view.y;
    if (local.col >= view.cols or local.row >= view.rows) return null;
    return local;
}

fn rowMouse(widget: anytype, view: View, mouse: events.Mouse, count: usize) bool {
    const hit = mouseIn(view, mouse) orelse return false;
    if (hit.action != .press) return false;
    switch (hit.button) {
        .wheel_up => return widget.handleKey(.{ .code = .up }),
        .wheel_down => return widget.handleKey(.{ .code = .down }),
        .left => {
            if (hit.row >= count -| widget.scroll.offset) return false;
            widget.selected = widget.scroll.offset + hit.row;
            return true;
        },
        else => return false,
    }
}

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
        var nav = key;
        if (key.code == .character and !key.ctrl and !key.alt) {
            nav.code = switch (key.char) {
                'k' => .up,
                'j' => .down,
                else => return false,
            };
        }
        return navigate(&l.selected, l.items.len, l.page, false, nav);
    }
    fn bodyView(l: *const List, view: View) View {
        const bar = l.scrollbar and l.items.len > view.rows and view.cols > 2;
        return view.sub(0, 0, view.cols -| @intFromBool(bar), view.rows);
    }
    pub fn handleMouse(l: *List, view: View, mouse: events.Mouse) bool {
        return rowMouse(l, l.bodyView(view), mouse, l.items.len);
    }
    pub fn draw(l: *List, view: View) !void {
        if (view.cols == 0 or view.rows == 0 or l.items.len == 0) return;
        l.page = view.rows;
        l.selected = @min(l.selected, l.items.len - 1);
        l.scroll.ensure(l.selected, l.items.len, view.rows);
        const body = l.bodyView(view);
        for (0..@min(view.rows, l.items.len - l.scroll.offset)) |y| {
            const i = l.scroll.offset + y;
            const on = i == l.selected;
            const style = if (on) l.selected_style else l.style;
            const row = body.sub(0, y, body.cols, 1);
            if (on and (style.reverse or style.bg != .default)) try row.fill(style);
            _ = try row.text(0, 0, if (on) "› " else "  ", style);
            if (body.cols > 2) _ = try drawPreview(body.sub(2, y, body.cols - 2, 1), l.items[i], style);
        }
        if (body.cols < view.cols) try drawScrollbar(view, l.items.len, l.scroll.offset, l.style);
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
    page: usize = 1,

    pub fn handleKey(t: *Table, key: events.Key) bool {
        var index = t.selected orelse 0;
        var nav = key;
        if (t.selected == null) {
            nav.code = switch (key.code) {
                .up, .page_up => .end,
                .down, .page_down => .home,
                else => key.code,
            };
        }
        if (!navigate(&index, t.rows.len, t.page, false, nav)) return false;
        t.selected = index;
        return true;
    }

    fn bodyStart(t: *const Table, view: View) usize {
        if (t.headers.len == 0) return 0;
        return if (view.rows > 2) 2 else 1;
    }
    pub fn handleMouse(t: *Table, view: View, mouse: events.Mouse) bool {
        if (t.headers.len == 0 and (t.rows.len == 0 or t.rows[0].len == 0)) return false;
        return rowMouse(t, view.sub(0, t.bodyStart(view), view.cols, view.rows), mouse, t.rows.len);
    }
    pub fn draw(t: *Table, view: View) !void {
        t.page = 0;
        const cols = if (t.headers.len > 0) t.headers.len else if (t.rows.len > 0) t.rows[0].len else 0;
        if (view.cols == 0 or view.rows == 0 or cols == 0) return;
        const y = t.bodyStart(view);
        if (y > 0) {
            try t.drawRow(view, 0, t.headers, t.header_style, cols);
            if (y == 2) {
                for (0..view.cols) |x| _ = try view.text(x, 1, "─", t.style);
            }
        }
        if (y >= view.rows) return;
        const visible = view.rows - y;
        t.page = visible;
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
    fn tabWidth(item: []const u8) usize {
        return terminal.textWidth(item) + 2;
    }
    /// Natural single-row width including one-cell gaps between tabs.
    pub fn width(t: Tabs) usize {
        if (t.items.len == 0) return 0;
        var total: usize = t.items.len - 1;
        for (t.items) |item| total += tabWidth(item);
        return total;
    }
    pub fn handleMouse(t: *Tabs, view: View, mouse: events.Mouse) bool {
        const hit = mouseIn(view, mouse) orelse return false;
        if (hit.action != .press or hit.button != .left or hit.row != 0) return false;
        var x: usize = 0;
        for (@min(t.offset, t.items.len)..t.items.len) |i| {
            if (x > hit.col) break;
            x += tabWidth(t.items[i]);
            if (hit.col < x) {
                t.selected = i;
                return true;
            }
            x += 1;
        }
        return false;
    }
    pub fn draw(t: *Tabs, view: View) !void {
        if (view.cols == 0 or view.rows == 0 or t.items.len == 0) return;
        t.selected = @min(t.selected, t.items.len - 1);
        if (t.selected < t.offset) t.offset = t.selected;
        while (true) {
            var used: usize = 0;
            for (t.items[t.offset .. t.selected + 1]) |item| used += tabWidth(item) + 1;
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
            const w = @min(tabWidth(item), view.cols - x);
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

test "dock, anchor, fitColumns, grid and overlay compose cleanly" {
    const t = std.testing;
    const area: Rect = .{ .x = 2, .y = 1, .cols = 20, .rows = 10 };

    const top = area.dock(.top, 2, 1);
    try t.expectEqual(Rect{ .x = 2, .y = 1, .cols = 20, .rows = 2 }, top.bar);
    try t.expectEqual(Rect{ .x = 2, .y = 4, .cols = 20, .rows = 7 }, top.body);
    const bot = top.body.dock(.bottom, 1, 0);
    try t.expectEqual(Rect{ .x = 2, .y = 4, .cols = 20, .rows = 6 }, bot.body);
    try t.expectEqual(Rect{ .x = 2, .y = 10, .cols = 20, .rows = 1 }, bot.bar);
    const left = area.dock(.left, 5, 1);
    try t.expectEqual(Rect{ .x = 2, .y = 1, .cols = 5, .rows = 10 }, left.bar);
    try t.expectEqual(Rect{ .x = 8, .y = 1, .cols = 14, .rows = 10 }, left.body);
    const right = area.dock(.right, 99, 5);
    try t.expectEqual(Rect{ .x = 2, .y = 1, .cols = 20, .rows = 10 }, right.bar);
    try t.expectEqual(Rect{ .x = 2, .y = 1, .cols = 0, .rows = 10 }, right.body);

    try t.expectEqual(Rect{ .x = 3, .y = 2, .cols = 6, .rows = 1 }, area.anchor(.top_left, 6, 1, 1, 1));
    try t.expectEqual(Rect{ .x = 9, .y = 2, .cols = 6, .rows = 1 }, area.anchor(.top_center, 6, 1, 1, 1));
    try t.expectEqual(Rect{ .x = 15, .y = 2, .cols = 6, .rows = 1 }, area.anchor(.top_right, 6, 1, 1, 1));
    try t.expectEqual(Rect{ .x = 3, .y = 5, .cols = 6, .rows = 2 }, area.anchor(.center_left, 6, 2, 1, 1));
    try t.expectEqual(Rect{ .x = 9, .y = 5, .cols = 6, .rows = 2 }, area.anchor(.center, 6, 2, 1, 1));
    try t.expectEqual(Rect{ .x = 15, .y = 5, .cols = 6, .rows = 2 }, area.anchor(.center_right, 6, 2, 1, 1));
    try t.expectEqual(Rect{ .x = 3, .y = 9, .cols = 6, .rows = 1 }, area.anchor(.bottom_left, 6, 1, 1, 1));
    try t.expectEqual(Rect{ .x = 9, .y = 9, .cols = 6, .rows = 1 }, area.anchor(.bottom_center, 6, 1, 1, 1));
    try t.expectEqual(Rect{ .x = 15, .y = 9, .cols = 6, .rows = 1 }, area.anchor(.bottom_right, 6, 1, 1, 1));
    // Oversized overlays clamp to the inset bounds.
    try t.expectEqual(Rect{ .x = 3, .y = 2, .cols = 18, .rows = 8 }, area.anchor(.top_right, 99, 99, 1, 1));

    try t.expect(area.contains(2, 1) and area.contains(21, 10));
    try t.expect(!area.contains(1, 1) and !area.contains(22, 10) and !area.contains(2, 11));

    try t.expectEqual(@as(usize, 0), fitColumns(20, 10, 1, 0));
    try t.expectEqual(@as(usize, 1), fitColumns(9, 10, 1, 4));
    try t.expectEqual(@as(usize, 1), fitColumns(20, 10, 1, 4));
    try t.expectEqual(@as(usize, 2), fitColumns(21, 10, 1, 4));
    try t.expectEqual(@as(usize, 2), fitColumns(50, 10, 1, 2));

    var cells: [4]Rect = undefined;
    const got = grid(.{ .x = 0, .y = 0, .cols = 10, .rows = 5 }, 2, 2, 1, 1, &cells);
    try t.expectEqual(@as(usize, 4), got.len);
    // 10 - 1 gap = 9 -> cols 5, 4; 5 - 1 gap = 4 -> rows 2, 2
    try t.expectEqual(Rect{ .x = 0, .y = 0, .cols = 5, .rows = 2 }, got[0]);
    try t.expectEqual(Rect{ .x = 6, .y = 0, .cols = 4, .rows = 2 }, got[1]);
    try t.expectEqual(Rect{ .x = 0, .y = 3, .cols = 5, .rows = 2 }, got[2]);
    try t.expectEqual(Rect{ .x = 6, .y = 3, .cols = 4, .rows = 2 }, got[3]);
    try t.expectEqual(@as(usize, 0), grid(area, 0, 2, 0, 0, &cells).len);
    try t.expectEqual(@as(usize, 2), grid(area, 2, 2, 0, 0, cells[0..2]).len);

    var c = canvas.Canvas.init(t.allocator);
    defer c.deinit();
    const base = try c.begin(.{ .cols = 6, .rows = 3 });
    try base.fill(.{});
    _ = try base.text(0, 1, "######", .{});
    const pill = try overlay(base, (Rect{ .cols = 6, .rows = 3 }).anchor(.center, 2, 1, 0, 0), .{});
    try t.expectEqual(Rect{ .x = 2, .y = 1, .cols = 2, .rows = 1 }, Rect.fromView(pill));
    _ = try pill.text(0, 0, "ok", .{});
    var out = try render(&c);
    defer out.deinit();
    try t.expectEqualStrings("\n##ok##\n", out.written());

    const tabs = Tabs{ .items = &.{ "Rev", "MRR" } };
    try t.expectEqual(@as(usize, 11), tabs.width());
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

test "navigation wraps arrows only and ignores text" {
    var i: usize = 0;
    try std.testing.expect(!navigate(&i, 0, 1, true, .{ .code = .end }));
    try std.testing.expect(!navigate(&i, 3, 1, true, .{ .code = .character, .char = 'j' }));
    try std.testing.expect(navigate(&i, 3, 1, true, .{ .code = .up }));
    try std.testing.expectEqual(2, i);
    try std.testing.expect(navigate(&i, 3, std.math.maxInt(usize), true, .{ .code = .page_down }));
    try std.testing.expectEqual(2, i);
    try std.testing.expect(navigate(&i, 3, 1, true, .{ .code = .down }));
    try std.testing.expectEqual(0, i);
    try std.testing.expect(navigate(&i, 3, 0, false, .{ .code = .page_down }));
    try std.testing.expectEqual(1, i);

    var list = List{ .items = &.{ "one", "two" } };
    try std.testing.expect(list.handleKey(.{ .code = .character, .char = 'j' }));
    try std.testing.expectEqual(1, list.selected);
    try std.testing.expect(!list.handleKey(.{ .code = .character, .char = 'k', .ctrl = true }));
    try std.testing.expect(list.handleKey(.{ .code = .character, .char = 'k' }));
    try std.testing.expectEqual(0, list.selected);
}

test "mouse selection uses clipped nested views and visible offsets" {
    const expect = std.testing.expect;
    var c = canvas.Canvas.init(std.testing.allocator);
    defer c.deinit();
    const root = try c.begin(.{ .cols = 20, .rows = 10 });
    const view = root.sub(2, 1, 10, 6).sub(2, 2, 20, 10); // (4,3), 8x4
    var mouse = events.Mouse{ .action = .press, .button = .left, .col = 4, .row = 3 };
    var list = List{ .items = &.{ "a", "b", "c", "d", "e" }, .selected = 4, .scrollbar = true };
    try list.draw(view);
    try expect(list.handleMouse(view, mouse) and list.selected == 1);
    mouse.col = 11;
    try expect(!list.handleMouse(view, mouse)); // scrollbar
    mouse.col = 12;
    try expect(mouseIn(view, mouse) == null);
    mouse.col = 3;
    try expect(mouseIn(view, mouse) == null);
    mouse.col = 5;
    mouse.row = 4;
    mouse.action = .release;
    try expect(!list.handleMouse(view, mouse));
    mouse.action = .motion;
    try expect(!list.handleMouse(view, mouse));
    mouse.action = .press;
    mouse.button = .wheel_down;
    try expect(list.handleMouse(view, mouse) and list.selected == 2);

    var table = Table{ .headers = &.{"name"}, .rows = &.{ &.{"a"}, &.{"b"}, &.{"c"} } };
    try table.draw(view);
    mouse.button = .left;
    try expect(!table.handleMouse(view, mouse)); // separator
    mouse.row = 3;
    try expect(!table.handleMouse(view, mouse)); // header
    mouse.row = 5;
    mouse.button = .wheel_up;
    try expect(table.handleMouse(view, mouse) and table.selected == 2);
    try table.draw(view);
    mouse.button = .left;
    try expect(table.handleMouse(view, mouse) and table.selected == 1);
    table.rows = table.rows[0..1];
    try table.draw(view);
    mouse.row = 6;
    try expect(!table.handleMouse(view, mouse));

    var tabs = Tabs{ .items = &.{ "long", "界", "b" }, .selected = 2 };
    try tabs.draw(view);
    mouse.row = 3;
    mouse.col = 8;
    try expect(!tabs.handleMouse(view, mouse)); // gap
    mouse.col = 6;
    try expect(tabs.handleMouse(view, mouse) and tabs.selected == 1);
    mouse.row = 4;
    try expect(!tabs.handleMouse(view, mouse));
}

test "table navigation selects on demand and pages by the visible body" {
    var c = canvas.Canvas.init(std.testing.allocator);
    defer c.deinit();
    var table = Table{ .headers = &.{"name"}, .rows = &.{} };
    try std.testing.expect(!table.handleKey(.{ .code = .down }));
    table.rows = &.{ &.{"a"}, &.{"b"}, &.{"c"}, &.{"d"} };
    const view = try c.begin(.{ .cols = 8, .rows = 4 });
    try table.draw(view);
    try std.testing.expect(!table.handleKey(.{ .code = .character, .char = 'j' }));
    try std.testing.expect(table.selected == null);
    try std.testing.expect(table.handleKey(.{ .code = .down }));
    try std.testing.expectEqual(0, table.selected.?);
    try std.testing.expect(table.handleKey(.{ .code = .page_down }));
    try std.testing.expectEqual(2, table.selected.?);
    try table.draw(view);
    try std.testing.expectEqual(1, table.scroll.offset);
    try table.draw(view.sub(0, 0, 8, 2));
    try std.testing.expect(table.handleKey(.{ .code = .page_up }));
    try std.testing.expectEqual(1, table.selected.?);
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
    try expectSpans(&c, 6, 2, &.{.{ .text = "abc d" }}, .{ .word_tail = 2, .hanging = 1 }, "abc\n d");
    try expectSpans(&c, 6, 1, &.{.{ .text = "abc d" }}, .{ .word_tail = 1 }, "abc d");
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
