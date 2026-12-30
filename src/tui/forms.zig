const std = @import("std");
const canvas = @import("canvas.zig");
const Key = @import("events.zig").Key;
const widgets = @import("widgets.zig");

fn activates(key: Key) bool {
    return !key.ctrl and !key.alt and (key.code == .enter or (key.code == .character and key.char == ' '));
}

/// The optional caller-owned label follows the five-cell state.
pub const Toggle = struct {
    on: bool = false,
    label: []const u8 = "",
    style: canvas.Style = .{},

    pub fn handleKey(self: *Toggle, key: Key) bool {
        if (!activates(key)) return false;
        self.on = !self.on;
        return true;
    }

    pub fn draw(self: Toggle, view: canvas.View) !void {
        const x: usize = if (view.cols >= 5) 2 else 0;
        if (x != 0) _ = try view.text(0, 0, if (self.on) "● " else "○ ", self.style);
        _ = try view.text(x, 0, if (self.on) "On " else "Off", self.style);
        if (view.cols > 6) _ = try widgets.drawPreview(view.sub(6, 0, view.cols - 6, 1), self.label, self.style);
    }
};

/// Labels belong to the caller. Navigation previews a row; only Space or
/// Enter commits it to `selected`.
pub const RadioGroup = struct {
    items: []const []const u8,
    selected: usize = 0,
    cursor: usize = 0,
    scroll: widgets.Scroll = .{},
    page: usize = 1,
    style: canvas.Style = .{},
    cursor_style: canvas.Style = .{ .fg = .cyan, .bold = true },

    pub fn handleKey(self: *RadioGroup, key: Key) bool {
        if (self.items.len == 0) return false;
        if (!activates(key)) return widgets.navigate(&self.cursor, self.items.len, self.page, false, key);
        self.cursor = @min(self.cursor, self.items.len - 1);
        self.selected = self.cursor;
        return true;
    }

    pub fn draw(self: *RadioGroup, view: canvas.View) !void {
        self.page = view.rows;
        self.cursor = @min(self.cursor, self.items.len -| 1);
        self.scroll.ensure(self.cursor, self.items.len, view.rows);
        const start = self.scroll.offset;
        for (0..@min(view.rows, self.items.len - start)) |y| {
            const i = start + y;
            const style = if (i == self.cursor) self.cursor_style else self.style;
            _ = try view.text(0, y, if (i == self.selected) "● " else "○ ", style);
            if (view.cols > 2) _ = try widgets.drawPreview(view.sub(2, y, view.cols - 2, 1), self.items[i], style);
        }
    }
};

const space: Key = .{ .code = .character, .char = ' ' };

test "toggle fits five cells and drops the marker before clipping the state" {
    var toggle: Toggle = .{ .label = "long" };
    var c = canvas.Canvas.init(std.testing.allocator);
    defer c.deinit();
    const view = try c.begin(.{ .cols = 7, .rows = 1 });
    try toggle.draw(view.sub(0, 0, 5, 1));
    try std.testing.expect(toggle.handleKey(space));
    try toggle.draw(view.sub(5, 0, 2, 1));
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try c.write(&out.writer);
    try std.testing.expectEqualStrings("○ OffOn", out.written());
    try std.testing.expect(!toggle.handleKey(.{ .code = .enter, .alt = true }));
    try std.testing.expect(toggle.handleKey(.{ .code = .enter }) and !toggle.on);
}

test "radio pages independently of selection and commits only on activation" {
    var group: RadioGroup = .{ .items = &.{ "a", "b", "c" } };
    var c = canvas.Canvas.init(std.testing.allocator);
    defer c.deinit();
    const view = try c.begin(.{ .cols = 3, .rows = 2 });
    try group.draw(view);
    try std.testing.expect(group.handleKey(.{ .code = .page_down }));
    try group.draw(view);
    try std.testing.expectEqual(1, group.scroll.offset);
    try std.testing.expectEqual(0, group.selected);
    try std.testing.expect(group.handleKey(space));
    try std.testing.expectEqual(2, group.selected);
    try std.testing.expect(group.handleKey(.{ .code = .up }));
    try std.testing.expect(group.handleKey(.{ .code = .enter }));
    try std.testing.expectEqual(1, group.selected);
    group.items = &.{};
    try group.draw(view);
    try std.testing.expect(!group.handleKey(space));
}
