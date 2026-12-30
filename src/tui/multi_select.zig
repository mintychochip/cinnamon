const std = @import("std");
const canvas = @import("canvas.zig");
const events = @import("events.zig");
const widgets = @import("widgets.zig");

/// Items and their labels belong to the caller. Checks are updated in place.
pub const MultiSelect = struct {
    pub const Item = struct {
        label: []const u8,
        checked: bool = false,
    };

    items: []Item,
    cursor: usize = 0,
    scroll: widgets.Scroll = .{},
    page: usize = 1,
    style: canvas.Style = .{},
    cursor_style: canvas.Style = .{ .fg = .cyan, .bold = true },

    /// Returns whether the key was consumed. Ctrl+A clears only a full selection.
    pub fn handleKey(self: *MultiSelect, key: events.Key) bool {
        if (self.items.len == 0) return false;
        if (key.code != .character) return widgets.navigate(&self.cursor, self.items.len, self.page, false, key);
        if (key.alt) return false;
        if (!key.ctrl and key.char == ' ') {
            self.cursor = @min(self.cursor, self.items.len - 1);
            const item = &self.items[self.cursor];
            item.checked = !item.checked;
            return true;
        }
        if (key.ctrl and (key.char == 'a' or key.char == 'A')) {
            const check = for (self.items) |item| {
                if (!item.checked) break true;
            } else false;
            for (self.items) |*item| item.checked = check;
            return true;
        }
        return false;
    }

    pub fn draw(self: *MultiSelect, view: canvas.View) !void {
        self.page = view.rows;
        self.cursor = @min(self.cursor, self.items.len -| 1);
        self.scroll.ensure(self.cursor, self.items.len, view.rows);
        const start = self.scroll.offset;
        const visible = self.items[start..][0..@min(view.rows, self.items.len - start)];
        for (visible, 0..) |item, y| {
            const style = if (start + y == self.cursor) self.cursor_style else self.style;
            try widgets.checkbox(view.sub(0, y, view.cols, 1), item.label, item.checked, style);
        }
    }
};

const space: events.Key = .{ .code = .character, .char = ' ' };
const ctrl_a: events.Key = .{ .code = .character, .char = 'a', .ctrl = true };

test "space toggles one caller-owned item and Ctrl+A completes then clears" {
    var items = [_]MultiSelect.Item{ .{ .label = "one" }, .{ .label = "two" } };
    var list: MultiSelect = .{ .items = &items };
    try std.testing.expect(list.handleKey(.{ .code = .down }));
    try std.testing.expect(list.handleKey(space));
    try std.testing.expect(!items[0].checked and items[1].checked);
    try std.testing.expect(list.handleKey(ctrl_a));
    try std.testing.expect(items[0].checked and items[1].checked);
    try std.testing.expect(list.handleKey(ctrl_a));
    try std.testing.expect(!items[0].checked and !items[1].checked);
    try std.testing.expect(!list.handleKey(.{ .code = .enter }));
}

test "empty list and tiny views clip the checkbox" {
    var c = canvas.Canvas.init(std.testing.allocator);
    defer c.deinit();
    const view = try c.begin(.{ .cols = 5, .rows = 1 });
    var list: MultiSelect = .{ .items = &.{}, .cursor_style = .{} };
    try std.testing.expect(!list.handleKey(space));
    try std.testing.expect(!list.handleKey(ctrl_a));
    try list.draw(view);
    var items = [_]MultiSelect.Item{.{ .label = "long", .checked = true }};
    list.items = &items;
    try list.draw(view.sub(0, 0, 0, 1));
    try list.draw(view.sub(0, 0, 5, 0));
    try list.draw(view.sub(0, 0, 2, 1));
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try c.write(&out.writer);
    try std.testing.expectEqualStrings("[✓", out.written());
}

test "paging follows the viewport and scrolls to the cursor" {
    var items: [4]MultiSelect.Item = @splat(.{ .label = "item" });
    var list: MultiSelect = .{ .items = &items };
    var c = canvas.Canvas.init(std.testing.allocator);
    defer c.deinit();
    const view = try c.begin(.{ .cols = 8, .rows = 2 });
    try list.draw(view);
    try std.testing.expect(list.handleKey(.{ .code = .page_down }));
    try list.draw(view);
    try std.testing.expectEqual(2, list.cursor);
    try std.testing.expectEqual(1, list.scroll.offset);
    try std.testing.expect(list.handleKey(.{ .code = .page_up }));
    try list.draw(view);
    try std.testing.expectEqual(0, list.scroll.offset);
}
