const std = @import("std");
const canvas = @import("canvas.zig");
const View = canvas.View;
const events = @import("events.zig");
const widgets = @import("widgets.zig");

pub const Result = enum { ignored, handled, commit, cancel };

fn activates(key: events.Key) bool {
    return !key.ctrl and !key.alt and !key.shift and
        (key.code == .enter or (key.code == .character and key.char == ' '));
}

fn firstRow(view: View) View {
    return view.sub(0, 0, view.cols, 1);
}

/// The entire first row is the button. Route keys only when focused.
pub const Button = struct {
    label: []const u8,
    style: canvas.Style = .{ .reverse = true },
    disabled: bool = false,

    pub fn handleKey(self: Button, key: events.Key) Result {
        if (self.disabled) return .ignored;
        if (key.code == .escape) return .cancel;
        return if (activates(key)) .commit else .ignored;
    }

    pub fn handleMouse(self: Button, view: View, mouse: events.Mouse) Result {
        if (self.disabled or mouse.action != .press or mouse.button != .left) return .ignored;
        return if (widgets.mouseIn(firstRow(view), mouse) != null) .commit else .ignored;
    }

    pub fn draw(self: Button, view: View) !void {
        const row = firstRow(view);
        const style = if (self.disabled) canvas.Style{ .dim = true } else self.style;
        try row.fill(style);
        _ = try widgets.drawPreview(row, self.label, style);
    }
};

/// First row shows the committed value; reserve rows below for the popup.
pub const Dropdown = Menu(true);
/// Starts open. Supply a view positioned at the desired menu origin.
pub const ContextMenu = Menu(false);

fn Menu(comptime dropdown: bool) type {
    return struct {
        const Self = @This();
        /// List.selected is only the preview. Read selected on .commit.
        list: widgets.List,
        selected: usize = 0,
        open: bool = !dropdown,

        pub fn init(items: []const []const u8) Self {
            return .{ .list = .{ .items = items } };
        }

        pub fn show(self: *Self) void {
            self.open = true;
            self.list.selected = @min(self.selected, self.list.items.len -| 1);
        }

        fn finish(self: *Self, result: Result) Result {
            if (result == .commit) {
                if (self.list.selected >= self.list.items.len) return .ignored;
                self.selected = self.list.selected;
            }
            self.open = false;
            return result;
        }

        pub fn handleKey(self: *Self, key: events.Key) Result {
            if (!self.open) {
                if (!dropdown or !(activates(key) or key.code == .down or key.code == .up)) return .ignored;
                self.show();
                return .handled;
            }
            if (key.code == .escape) return self.finish(.cancel);
            if (activates(key)) return self.finish(.commit);
            return if (self.list.handleKey(key)) .handled else .ignored;
        }

        fn body(view: View) View {
            return if (dropdown) view.sub(0, 1, view.cols, view.rows) else view;
        }

        pub fn handleMouse(self: *Self, view: View, mouse: events.Mouse) Result {
            if (mouse.action != .press) return .ignored;
            if (!self.open) {
                if (!dropdown or mouse.button != .left or widgets.mouseIn(firstRow(view), mouse) == null) return .ignored;
                self.show();
                return .handled;
            }
            const rows = body(view);
            if (mouse.button == .left and widgets.mouseIn(rows, mouse) == null) return self.finish(.cancel);
            if (!self.list.handleMouse(rows, mouse)) return .ignored;
            return if (mouse.button == .left) self.finish(.commit) else .handled;
        }

        pub fn draw(self: *Self, view: View) !void {
            if (dropdown) {
                const row = firstRow(view);
                const items = self.list.items;
                _ = try row.text(0, 0, if (self.open) "▴" else "▾", self.list.style);
                if (self.selected < items.len)
                    _ = try widgets.drawPreview(row.sub(2, 0, row.cols, 1), items[self.selected], self.list.style);
            }
            if (self.open) try self.list.draw(body(view));
        }
    };
}

const expect = std.testing.expect;
const enter: events.Key = .{ .code = .enter };
const click: events.Mouse = .{ .button = .left, .action = .press, .col = 2, .row = 1 };

test "button commits on focused activation or first-row press only" {
    var c = canvas.Canvas.init(std.testing.allocator);
    defer c.deinit();
    const view = try c.begin(.{ .cols = 6, .rows = 3 });
    var b: Button = .{ .label = "Save" };
    try b.draw(view);
    try expect(b.handleMouse(view, click) == .ignored);
    try expect(b.handleMouse(view.sub(2, 1, 4, 2), click) == .commit);
    try expect(b.handleKey(.{ .code = .character, .char = ' ' }) == .commit);
    try expect(b.handleKey(.{ .code = .escape }) == .cancel);
    b.disabled = true;
    try expect(b.handleKey(enter) == .ignored);
}

test "dropdown restores committed value on reopen and clicks scrolled rows" {
    var c = canvas.Canvas.init(std.testing.allocator);
    defer c.deinit();
    const view = try c.begin(.{ .cols = 6, .rows = 3 });
    var d = Dropdown.init(&.{ "a", "b", "c" });
    try expect(d.handleKey(enter) == .handled);
    try expect(d.handleKey(.{ .code = .end }) == .handled and d.selected == 0);
    try expect(d.handleKey(.{ .code = .escape }) == .cancel and !d.open);
    var header = click;
    header.row = 0;
    try expect(d.handleMouse(view, header) == .handled and d.list.selected == 0);
    try expect(d.handleKey(.{ .code = .end }) == .handled);
    try d.draw(view);
    try expect(d.handleMouse(view, click) == .commit and d.selected == 1 and !d.open);
}

test "context menu wheels preview, enter commits and outside press cancels" {
    var c = canvas.Canvas.init(std.testing.allocator);
    defer c.deinit();
    const root = try c.begin(.{ .cols = 8, .rows = 3 });
    const view = root.sub(2, 1, 6, 2);
    var menu = ContextMenu.init(&.{ "a", "b" });
    try menu.draw(view);
    var wheel = click;
    wheel.button = .wheel_down;
    try expect(menu.handleMouse(view, wheel) == .handled and menu.selected == 0);
    try expect(menu.handleKey(enter) == .commit and menu.selected == 1);
    menu.show();
    try expect(menu.handleMouse(root.sub(3, 1, 5, 2), click) == .cancel and !menu.open);
}

test "tiny views clip and empty menu cannot commit" {
    var c = canvas.Canvas.init(std.testing.allocator);
    defer c.deinit();
    const root = try c.begin(.{ .cols = 4, .rows = 2 });
    var menu = ContextMenu.init(&.{});
    try expect(menu.handleKey(enter) == .ignored);
    var d = Dropdown.init(&.{"世界"});
    d.show();
    for (0..3) |rows| {
        for (0..4) |cols| {
            const v = root.sub(0, 0, cols, rows);
            try (Button{ .label = "世界" }).draw(v);
            try d.draw(v);
            try menu.draw(v);
        }
    }
}
