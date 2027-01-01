//! Mouse capture belongs to the displayed CAD viewport, not the transcript.
const std = @import("std");
const tui = @import("tui");
const Mouse = tui.Mouse;
const Self = @This();

bounds: tui.Rect = .{},
drag: ?struct { last: Mouse, moved: bool = false, axis: ?tui.cad.Handles.Handle = null } = null,

pub fn place(self: *Self, cols: usize, row: usize, size: tui.Size) void {
    const bounds: tui.Rect = .{ .x = (cols - size.cols) / 2, .y = row, .cols = size.cols, .rows = size.rows };
    if (!std.meta.eql(self.bounds, bounds)) self.* = .{ .bounds = bounds };
}

fn number(n: usize) f64 {
    return @floatFromInt(n);
}

pub fn handle(self: *Self, pin: anytype, event: ?Mouse) bool {
    const b = self.bounds;
    if (event == null or b.rows == 0 or b.cols == 0 or !pin.cad_active) {
        self.drag = null;
        return false;
    }
    const m = event.?;
    const inside = m.col >= b.x and m.col - b.x < b.cols and m.row >= b.y and m.row - b.y < b.rows;
    var next = pin.options;
    if (m.action == .press) {
        const wheel = m.button == .wheel_up or m.button == .wheel_down;
        if (wheel and self.drag != null) return true; // trackpad momentum
        self.drag = null;
        if (!inside) return false;
        switch (m.button) {
            .left, .middle, .right => {
                const x = (number(m.col - b.x) + 0.5) / number(b.cols);
                const y = (number(m.row - b.y) + 0.5) / number(b.rows);
                self.drag = .{ .last = m, .axis = if (m.button == .left) pin.model.handles.hit(x, y) else null };
            },
            .wheel_up, .wheel_down => {
                next.zoom = std.math.clamp(next.zoom * (if (m.button == .wheel_up) @as(f64, 1.25) else 0.8), 0.1, 32);
                pin.setOptions(next);
            },
            else => return false,
        }
        return true;
    }

    // Capture through release, even beyond the frame. Legacy releases
    // have no button; a buttonless motion means we missed the release.
    const drag = if (self.drag) |*d| d else return false;
    const last = drag.last;
    if (m.button != last.button and !(m.action == .release and m.button == .none)) {
        self.drag = null;
        return false;
    }
    if (m.col != last.col or m.row != last.row) {
        drag.moved = true;
        drag.last = m;
        const dx = (number(m.col) - number(last.col)) / number(b.cols);
        const dy = (number(m.row) - number(last.row)) / number(b.rows);
        if (drag.axis) |h| {
            pin.model.drag(h, dx, dy);
            pin.invalidate();
        } else if (last.button == .left) {
            next.yaw = @rem(next.yaw - 180 * dx, 360);
            next.pitch = @rem(next.pitch + 90 * dy, 360);
        } else {
            next.pan_x = std.math.clamp(next.pan_x + 100 * dx, -1600, 1600);
            next.pan_y = std.math.clamp(next.pan_y - 100 * dy, -1600, 1600);
        }
        pin.setOptions(next);
    }
    if (m.action == .release) {
        if (!drag.moved and drag.axis == null and last.button == .left and inside)
            pin.pick((number(m.col - b.x) + 0.5) / number(b.cols), (number(m.row - b.y) + 0.5) / number(b.rows));
        self.drag = null;
    }
    return true;
}

const TestPin = struct {
    cad_active: bool = true,
    model: @import("model_view.zig") = .{},
    options: tui.cad.Options = .{},
    hit: ?[2]f64 = null,

    fn invalidate(_: *TestPin) void {}
    fn setOptions(pin: *TestPin, options: tui.cad.Options) void {
        pin.options = options;
    }
    fn pick(pin: *TestPin, x: f64, y: f64) void {
        pin.hit = .{ x, y };
    }
};

fn mouse(action: Mouse.Action, button: Mouse.Button, col: usize, row: usize) Mouse {
    return .{ .action = action, .button = button, .col = col, .row = row };
}

test "CAD only captures displayed cells and picks cell centers on click" {
    var self: Self = .{};
    var pin: TestPin = .{};
    self.place(81, 6, .{ .cols = 32, .rows = 8 });
    try std.testing.expect(!self.handle(&pin, mouse(.press, .wheel_up, 23, 6)));
    try std.testing.expect(!self.handle(&pin, mouse(.press, .left, 56, 6)));
    try std.testing.expect(!self.handle(&pin, mouse(.press, .left, 24, 14)));
    try std.testing.expect(self.handle(&pin, mouse(.press, .left, 24, 6)));
    try std.testing.expect(self.handle(&pin, mouse(.release, .none, 24, 6)));
    try std.testing.expectEqual([2]f64{ 0.5 / 32.0, 0.5 / 8.0 }, pin.hit.?);
    pin.cad_active = false;
    try std.testing.expect(!self.handle(&pin, mouse(.press, .right, 24, 6)));
}

test "CAD drag keeps capture outside, returning is not a click, and focus loss cancels" {
    var self: Self = .{};
    var pin: TestPin = .{};
    self.place(80, 6, .{ .cols = 32, .rows = 8 });
    try std.testing.expect(self.handle(&pin, mouse(.press, .left, 24, 6)));
    try std.testing.expect(self.handle(&pin, mouse(.motion, .left, 8, 10)));
    try std.testing.expect(pin.options.yaw == 90 and pin.options.pitch == 45);
    try std.testing.expect(self.handle(&pin, mouse(.release, .left, 24, 6)));
    try std.testing.expect(pin.hit == null);
    for ([_]Mouse.Button{ .right, .middle }) |button| {
        try std.testing.expect(self.handle(&pin, mouse(.press, button, 24, 6)));
        try std.testing.expect(self.handle(&pin, mouse(.release, button, 40, 8)));
    }
    try std.testing.expect(pin.options.pan_x == 100 and pin.options.pan_y == -50);
    try std.testing.expect(self.handle(&pin, mouse(.press, .left, 24, 6)));
    try std.testing.expect(!self.handle(&pin, null));
    try std.testing.expect(!self.handle(&pin, mouse(.release, .left, 24, 6)));
    try std.testing.expect(pin.hit == null);
}

test "CAD wheel clamps zoom without changing other options" {
    var self: Self = .{};
    var pin: TestPin = .{ .options = .{ .yaw = 45 } };
    self.place(80, 6, .{ .cols = 32, .rows = 8 });
    for (0..40) |_| try std.testing.expect(self.handle(&pin, mouse(.press, .wheel_up, 40, 9)));
    try std.testing.expect(pin.options.zoom == 32);
    for (0..40) |_| try std.testing.expect(self.handle(&pin, mouse(.press, .wheel_down, 40, 9)));
    try std.testing.expect(pin.options.zoom == 0.1 and pin.options.yaw == 45);
}

test "dragging a projected axis transforms only that axis, not the camera" {
    const a = std.testing.allocator;
    var p = TestPin{};
    defer p.model.deinit(a);
    p.model.tool = .move;
    p.model.handles.len = 1;
    p.model.handles.items[0] = .{ .axis = 0, .x = 0.8, .y = 0.5, .dx = 0.25, .dy = 0, .span = 2 };
    var controller: Self = .{};
    controller.place(100, 0, .{ .cols = 100, .rows = 20 });
    try std.testing.expect(controller.handle(&p, .{ .button = .left, .action = .press, .col = 79, .row = 9 }));
    try std.testing.expect(controller.handle(&p, .{ .button = .left, .action = .release, .col = 89, .row = 9 }));
    try std.testing.expectApproxEqAbs(0.8, p.model.edit.transform.translate[0], 1e-9);
    try std.testing.expectEqual(0, p.options.yaw);
    try std.testing.expectEqual(0, p.model.edit.transform.translate[1]);
    try std.testing.expectEqual(0, p.model.edit.transform.translate[2]);
}
