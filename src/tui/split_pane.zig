const std = @import("std");
const canvas = @import("canvas.zig");
const events = @import("events.zig");
const widgets = @import("widgets.zig");
const View = canvas.View;

/// Horizontal places panes side by side; vertical stacks them.
pub const SplitPane = struct {
    direction: widgets.Direction = .horizontal,
    /// Preferred first pane size in cells, or null to track the midpoint.
    /// A temporary lack of space does not overwrite this preference.
    size: ?usize = null,
    min_first: usize = 1,
    min_second: usize = 1,
    style: canvas.Style = .{},
    dragging: bool = false,

    pub const Panes = struct { first: View, second: View };

    fn position(s: SplitPane, view: View, wanted: ?usize) usize {
        const room = (if (s.direction == .horizontal) view.cols else view.rows) -| 1;
        // Fall back to an even split when the minima cannot both fit.
        const mid = room / 2;
        if (s.min_first > room or s.min_second > room - s.min_first) return mid;
        return std.math.clamp(wanted orelse mid, s.min_first, room - s.min_second);
    }

    /// Route arrows along the split axis to the focused divider.
    pub fn handleKey(s: *SplitPane, view: View, key: events.Key) bool {
        const horizontal = s.direction == .horizontal;
        const at = s.position(view, s.size);
        const target = switch (key.code) {
            .left, .up => if ((key.code == .left) == horizontal) at -| 1 else return false,
            .right, .down => if ((key.code == .right) == horizontal) at + 1 else return false,
            .home => 0,
            .end => std.math.maxInt(usize),
            else => return false,
        };
        const next = s.position(view, target);
        if (next != at) s.size = next;
        return true;
    }

    /// Keep routing captured drags and releases here even outside the view.
    pub fn handleMouse(s: *SplitPane, view: View, mouse: events.Mouse) bool {
        const horizontal = s.direction == .horizontal;
        switch (mouse.action) {
            .press => {
                if (mouse.button != .left) return false;
                const hit = widgets.mouseIn(view, mouse) orelse return false;
                if ((if (horizontal) hit.col else hit.row) != s.position(view, s.size)) return false;
                s.dragging = true;
            },
            .motion => {
                if (!s.dragging or mouse.button != .left) return false;
                const target = if (horizontal) mouse.col -| view.x else mouse.row -| view.y;
                s.size = s.position(view, target);
            },
            .release => {
                if (!s.dragging or (mouse.button != .left and mouse.button != .none)) return false;
                s.dragging = false;
            },
        }
        return true;
    }

    /// Only draws the divider. Paint the children into the returned views.
    pub fn draw(s: SplitPane, view: View) !Panes {
        var parts: [3]widgets.Rect = undefined;
        _ = widgets.split(.{ .cols = view.cols, .rows = view.rows }, s.direction, &.{
            .{ .fixed = s.position(view, s.size) }, .{ .fixed = 1 }, .{ .flex = 1 },
        }, 0, &parts);
        const bar = parts[1].view(view);
        const glyph = if (s.direction == .horizontal) "│" else "─";
        for (0..bar.rows) |y| for (0..bar.cols) |x| {
            _ = try bar.text(x, y, glyph, s.style);
        };
        return .{ .first = parts[0].view(view), .second = parts[2].view(view) };
    }
};

test "nested divider captures only bar presses and clamps outside drags" {
    const expect = std.testing.expect;
    var c = canvas.Canvas.init(std.testing.allocator);
    defer c.deinit();
    const root = try c.begin(.{ .cols = 20, .rows = 10 });
    const v = root.sub(2, 1, 11, 6).sub(2, 2, 20, 10);
    var s = SplitPane{ .min_first = 2, .min_second = 3 };
    const panes = try s.draw(v);
    try expect(panes.first.cols == 4 and panes.second.x == 9 and panes.second.rows == 4);
    var m = events.Mouse{ .button = .left, .action = .press, .col = 7, .row = 3 };
    try expect(!s.handleMouse(v, m));
    m.col = 8;
    try expect(s.handleMouse(v, m));
    m.action = .motion;
    m.col = 19;
    try expect(s.handleMouse(v, m) and s.size == 5);
    m.col = 0;
    try expect(s.handleMouse(v, m) and s.size == 2);
    m.action = .release;
    m.button = .none;
    try expect(s.handleMouse(v, m) and !s.dragging);
    m.action = .motion;
    m.button = .left;
    try expect(!s.handleMouse(v, m));
}

test "vertical arrows, tiny bounds and restoring preferred size" {
    const expect = std.testing.expect;
    var c = canvas.Canvas.init(std.testing.allocator);
    defer c.deinit();
    const v = try c.begin(.{ .cols = 6, .rows = 9 });
    var s = SplitPane{ .direction = .vertical };
    try expect(!s.handleKey(v, .{ .code = .left }));
    try expect(s.handleKey(v, .{ .code = .down }) and s.size == 5);
    for (0..4) |rows| {
        const p = try s.draw(v.sub(0, 0, 6, rows));
        try expect(p.first.rows + p.second.rows == rows -| 1);
        try expect(p.second.y + p.second.rows == rows);
    }
    const p = try s.draw(v);
    try expect(p.first.rows == 5 and p.second.y == 6 and p.second.rows == 3);
}
