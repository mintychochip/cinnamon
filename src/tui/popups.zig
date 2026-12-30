const std = @import("std");
const canvas = @import("canvas.zig");
const terminal = @import("terminal.zig");
const widgets = @import("widgets.zig");

pub const ToastStack = struct {
    pub const capacity = 4;
    const Toast = struct { text: []const u8, expires_ms: u64 };

    items: [capacity]Toast = undefined,
    len: usize = 0,
    style: canvas.Style = .{ .reverse = true },

    /// Borrows text until removed by expire, draw, or oldest-first eviction.
    /// Deadlines are absolute milliseconds on the caller's monotonic clock.
    pub fn push(self: *ToastStack, text: []const u8, expires_ms: u64) void {
        if (self.len == capacity) {
            std.mem.copyForwards(Toast, self.items[0 .. capacity - 1], self.items[1..]);
            self.len -= 1;
        }
        self.items[self.len] = .{ .text = text, .expires_ms = expires_ms };
        self.len += 1;
    }

    pub fn expire(self: *ToastStack, now_ms: u64) void {
        var kept: usize = 0;
        for (self.items[0..self.len]) |item| {
            if (item.expires_ms <= now_ms) continue;
            self.items[kept] = item;
            kept += 1;
        }
        self.len = kept;
    }

    /// Newest at the bottom right; older messages yield in short views.
    pub fn draw(self: *ToastStack, view: canvas.View, now_ms: u64) !void {
        self.expire(now_ms);
        for (0..@min(view.rows, self.len)) |i| {
            const item = self.items[self.len - 1 - i];
            try drawLine(view, view.cols, view.rows - 1 - i, item.text, self.style);
        }
    }
};

pub const Tooltip = struct {
    /// Borrowed through the last draw.
    text: []const u8,
    style: canvas.Style = .{ .reverse = true },

    /// Anchor coordinates are local to the view. Prefer below the anchor,
    /// flip above at the bottom, and share the row in a one-line view.
    pub fn draw(self: Tooltip, view: canvas.View, x: usize, y: usize) !void {
        if (view.rows == 0) return;
        const last = view.rows - 1;
        try drawLine(view, x, if (y < last) y + 1 else last -| 1, self.text, self.style);
    }
};

fn drawLine(view: canvas.View, x: usize, y: usize, text: []const u8, style: canvas.Style) !void {
    const line = text[0 .. std.mem.findScalar(u8, text, '\n') orelse text.len];
    const width = @min(view.cols, terminal.textWidth(line));
    if (width == 0) return;
    const area = view.sub(@min(x, view.cols - width), y, width, 1);
    try area.fill(style);
    _ = try widgets.drawPreview(area, line, style);
}

const testing = std.testing;

test "toasts evict oldest, expire out of order and show newest in a short view" {
    var stack: ToastStack = .{ .style = .{} };
    stack.push("old", 100);
    stack.push("a", 30);
    stack.push("b", 10);
    stack.push("c", 20);
    stack.push("d", 40);
    try testing.expectEqualStrings("a", stack.items[0].text);
    var c = canvas.Canvas.init(testing.allocator);
    defer c.deinit();
    try stack.draw(try c.begin(.{ .cols = 3, .rows = 2 }), 10);
    try testing.expectEqual(3, stack.len);
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try c.write(&out.writer);
    try testing.expectEqualStrings("  c\n  d", out.written());
    stack.expire(40);
    try testing.expectEqual(0, stack.len);
}

test "tooltip shifts left, flips above and clips within a subview" {
    var c = canvas.Canvas.init(testing.allocator);
    defer c.deinit();
    const frame = try c.begin(.{ .cols = 7, .rows = 3 });
    const view = frame.sub(1, 1, 4, 2);
    const tip: Tooltip = .{ .text = "界!", .style = .{} };
    try tip.draw(view, 3, 1);
    try tip.draw(view, 0, 0);
    try tip.draw(frame.sub(4, 0, 1, 1), 0, 0);
    try tip.draw(view.sub(0, 0, 0, 0), 0, 0);
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try c.write(&out.writer);
    try testing.expectEqualStrings("    …\n  界!\n 界!", out.written());
}
