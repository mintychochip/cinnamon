const std = @import("std");
const canvas = @import("canvas.zig");
const events = @import("events.zig");
const terminal = @import("terminal.zig");
const widgets = @import("widgets.zig");

fn click(view: canvas.View, mouse: events.Mouse) ?events.Mouse {
    if (mouse.action != .press or mouse.button != .left) return null;
    return widgets.mouseIn(view, mouse);
}

/// Single-line trail. Selection is the caller's activation target (e.g. Enter).
pub const Breadcrumbs = struct {
    items: []const []const u8 = &.{},
    selected: usize = 0,
    offset: usize = 0,
    style: canvas.Style = .{ .dim = true },
    selected_style: canvas.Style = .{ .bold = true, .underline = true },

    pub fn handleKey(b: *Breadcrumbs, key: events.Key) bool {
        var nav = key;
        nav.code = switch (key.code) {
            .left => .up,
            .right => .down,
            .home, .end => key.code,
            else => return false,
        };
        return widgets.navigate(&b.selected, b.items.len, 1, false, nav);
    }

    const separator = " › ";
    const gap = 3;

    fn width(item: []const u8) usize {
        return terminal.textWidth(item[0 .. std.mem.findScalar(u8, item, '\n') orelse item.len]);
    }

    pub fn handleMouse(b: *Breadcrumbs, view: canvas.View, mouse: events.Mouse) bool {
        const hit = click(view, mouse) orelse return false;
        if (hit.row != 0) return false;
        var x: usize = 0;
        for (@min(b.offset, b.items.len)..b.items.len) |i| {
            if (x > hit.col) break;
            x += width(b.items[i]);
            if (hit.col < x) {
                b.selected = i;
                return true;
            }
            x += gap;
        }
        return false;
    }

    pub fn draw(b: *Breadcrumbs, view: canvas.View) !void {
        b.selected = @min(b.selected, b.items.len -| 1);
        b.offset = b.selected;
        if (view.cols == 0 or view.rows == 0 or b.items.len == 0) return;
        // Fit predecessors backwards, without measuring the whole path.
        var left = view.cols -| width(b.items[b.selected]);
        while (b.offset > 0 and left >= gap) {
            const need = gap + width(b.items[b.offset - 1]);
            if (need > left) break;
            left -= need;
            b.offset -= 1;
        }
        var x: usize = 0;
        for (b.offset..b.items.len) |i| {
            const style = if (i == b.selected) b.selected_style else b.style;
            const w = @min(width(b.items[i]), view.cols - x);
            _ = try widgets.drawPreview(view.sub(x, 0, w, 1), b.items[i], style);
            x += w;
            if (i + 1 == b.items.len or view.cols - x <= gap) break;
            _ = try view.text(x, 0, separator, b.style);
            x += gap;
        }
    }
};

/// Caller-owned sections. Each body line occupies one clipped row; only
/// headers are selectable. Opening a section leaves its siblings intact.
pub const Accordion = struct {
    pub const Section = struct {
        title: []const u8,
        lines: []const []const u8 = &.{},
        expanded: bool = false,

        fn height(s: Section) usize {
            return if (s.expanded) 1 + s.lines.len else 1;
        }
    };

    sections: []Section = &.{},
    selected: usize = 0,
    scroll: widgets.Scroll = .{},
    style: canvas.Style = .{},
    selected_style: canvas.Style = .{ .fg = .cyan, .bold = true },
    body_style: canvas.Style = .{},

    pub fn handleKey(a: *Accordion, key: events.Key) bool {
        if (a.sections.len == 0) return false;
        a.selected = @min(a.selected, a.sections.len - 1);
        const s = &a.sections[a.selected];
        switch (key.code) {
            .left => s.expanded = false,
            .right => s.expanded = true,
            .enter => s.expanded = !s.expanded,
            .character => if (key.char == ' ' and !key.ctrl and !key.alt) {
                s.expanded = !s.expanded;
            } else return false,
            else => return widgets.navigate(&a.selected, a.sections.len, 1, false, key),
        }
        return true;
    }

    pub fn handleMouse(a: *Accordion, view: canvas.View, mouse: events.Mouse) bool {
        const hit = click(view, mouse) orelse return false;
        var row = a.scroll.offset + hit.row;
        for (a.sections, 0..) |*s, i| {
            if (row == 0) {
                a.selected = i;
                s.expanded = !s.expanded;
                return true;
            }
            if (row < s.height()) break;
            row -= s.height();
        }
        return false;
    }

    pub fn draw(a: *Accordion, view: canvas.View) !void {
        a.selected = @min(a.selected, a.sections.len -| 1);
        if (view.cols == 0 or view.rows == 0 or a.sections.len == 0) return;
        var total: usize = 0;
        var header: usize = 0;
        for (a.sections, 0..) |s, i| {
            if (i == a.selected) header = total;
            total += s.height();
        }
        // Reveal as much of the selected body as fits below its header.
        const visible = @min(view.rows, a.sections[a.selected].height());
        a.scroll.ensure(header + visible - 1, total, view.rows);
        a.scroll.offset = @min(header, a.scroll.offset);
        var skip = a.scroll.offset;
        var y: usize = 0;
        for (a.sections, 0..) |s, i| {
            if (skip >= s.height()) {
                skip -= s.height();
                continue;
            }
            if (skip == 0) {
                const style = if (i == a.selected) a.selected_style else a.style;
                _ = try view.text(0, y, if (s.expanded) "▾ " else "▸ ", style);
                _ = try widgets.drawPreview(view.sub(2, y, view.cols, 1), s.title, style);
                y += 1;
                if (y == view.rows) break;
            }
            if (s.expanded) for (s.lines[skip -| 1..]) |line| {
                _ = try widgets.drawPreview(view.sub(2, y, view.cols, 1), line, a.body_style);
                y += 1;
                if (y == view.rows) return;
            };
            skip = 0;
        }
    }
};

fn press(col: usize, row: usize) events.Mouse {
    return .{ .button = .left, .action = .press, .col = col, .row = row };
}

test "breadcrumbs fit ancestors by cell width and ignore separator clicks" {
    const t = std.testing;
    var c = canvas.Canvas.init(t.allocator);
    defer c.deinit();
    const v = (try c.begin(.{ .cols = 12, .rows = 3 })).sub(2, 1, 8, 2);
    var b = Breadcrumbs{ .items = &.{ "root", "海", "src" } };
    try t.expect(b.handleKey(.{ .code = .end }));
    try b.draw(v);
    try t.expectEqual(1, b.offset);
    try t.expect(!b.handleMouse(v, press(4, 1)));
    try t.expect(!b.handleMouse(v, press(3, 2)));
    try t.expect(b.handleMouse(v, press(3, 1)));
    try t.expectEqual(1, b.selected);
    try t.expect(b.handleKey(.{ .code = .left }));
    try t.expectEqual(0, b.selected);
}

test "accordion scrolls past long bodies and toggles only clicked headers" {
    const t = std.testing;
    var c = canvas.Canvas.init(t.allocator);
    defer c.deinit();
    const v = (try c.begin(.{ .cols = 10, .rows = 4 })).sub(1, 1, 8, 3);
    const lines: [4096][]const u8 = @splat("text");
    var sections = [_]Accordion.Section{ .{ .title = "first", .lines = &lines }, .{ .title = "second" } };
    var a = Accordion{ .sections = &sections };
    try t.expect(a.handleKey(.{ .code = .enter }));
    try a.draw(v);
    try t.expectEqual(0, a.scroll.offset);
    try t.expect(a.handleKey(.{ .code = .down }));
    try a.draw(v);
    try t.expectEqual(lines.len - 1, a.scroll.offset);
    try t.expect(!a.handleMouse(v, press(1, 2)));
    try t.expect(a.handleMouse(v, press(1, 3)));
    try t.expect(sections[0].expanded and sections[1].expanded);
    try t.expect(a.handleKey(.{ .code = .up }));
    try t.expect(a.handleKey(.{ .code = .left }));
    try a.draw(v);
    try t.expectEqual(0, a.scroll.offset);
    try t.expect(!sections[0].expanded);
}

test "empty data, zero area and one-cell views clip long navigation labels" {
    const t = std.testing;
    var c = canvas.Canvas.init(t.allocator);
    defer c.deinit();
    const v = try c.begin(.{ .cols = 3, .rows = 1 });
    var b = Breadcrumbs{ .selected_style = .{} };
    var a = Accordion{ .selected_style = .{} };
    try b.draw(v);
    try a.draw(v);
    try t.expect(!a.handleKey(.{ .code = .enter }));
    try t.expect(!b.handleKey(.{ .code = .right }));
    const label: [16384]u8 = @splat('x');
    const long = &label;
    const trail: [512][]const u8 = @splat(long);
    var sections = [_]Accordion.Section{.{ .title = long }};
    b.items = &trail;
    a.sections = &sections;
    try t.expect(b.handleKey(.{ .code = .end }));
    try b.draw(v.sub(0, 0, 0, 0));
    try a.draw(v.sub(0, 0, 0, 0));
    _ = try v.text(2, 0, "!", .{});
    try b.draw(v.sub(0, 0, 1, 1));
    try t.expectEqual(trail.len - 1, b.offset);
    try a.draw(v.sub(1, 0, 1, 1));
    var out: std.Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    try c.write(&out.writer);
    try t.expectEqualStrings("…▸!", out.written());
}
