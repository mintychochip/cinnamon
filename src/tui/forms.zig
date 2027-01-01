const std = @import("std");

const canvas = @import("canvas.zig");
const events = @import("events.zig");
const Key = events.Key;
const terminal = @import("terminal.zig");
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

/// Compact single-row mutually exclusive picker (e.g. `7d │ 30d`, `Tab │ 2x2`).
/// Left/Right move between options; Space/Enter cycle when focused.
pub const Segmented = struct {
    items: []const []const u8 = &.{},
    selected: usize = 0,
    separator: []const u8 = " │ ",
    pad: usize = 1,
    style: canvas.Style = .{ .dim = true },
    selected_style: canvas.Style = .{ .fg = .cyan, .bold = true },
    /// Optional backdrop filled across the row before drawing (useful for overlays).
    bg_style: ?canvas.Style = null,

    fn itemWidth(self: Segmented, item: []const u8) usize {
        return terminal.textWidth(item) + self.pad *| 2;
    }

    pub fn width(self: Segmented) usize {
        if (self.items.len == 0) return 0;
        var total = terminal.textWidth(self.separator) *| (self.items.len - 1);
        for (self.items) |item| total += self.itemWidth(item);
        return total;
    }

    pub fn handleKey(self: *Segmented, key: Key) bool {
        if (self.items.len == 0) return false;
        const at = @min(self.selected, self.items.len - 1);
        if (activates(key)) {
            self.selected = (at + 1) % self.items.len;
            return true;
        }
        if (key.ctrl or key.alt) return false;
        switch (key.code) {
            .left => self.selected = at -| 1,
            .right => self.selected = @min(at + 1, self.items.len - 1),
            .home => self.selected = 0,
            .end => self.selected = self.items.len - 1,
            else => return false,
        }
        return true;
    }

    pub fn handleMouse(self: *Segmented, view: canvas.View, mouse: events.Mouse) bool {
        if (self.items.len == 0) return false;
        const hit = widgets.mouseIn(view, mouse) orelse return false;
        if (hit.action != .press or hit.button != .left or hit.row != 0) return false;
        self.selected = self.indexAt(hit.col) orelse return false;
        return true;
    }

    pub const Hit = struct { index: usize, start: usize, end: usize };

    pub fn indexAt(self: Segmented, col: usize) ?usize {
        return (self.hitAt(col) orelse return null).index;
    }

    /// Half-open cell range including padding but not separators.
    pub fn hitAt(self: Segmented, col: usize) ?Hit {
        const sep_w = terminal.textWidth(self.separator);
        var x: usize = 0;
        for (self.items, 0..) |item, i| {
            if (x > col) break;
            const w = self.itemWidth(item);
            if (col < x + w) return .{ .index = i, .start = x, .end = x + w };
            x += w + sep_w;
        }
        return null;
    }

    pub fn draw(self: Segmented, view: canvas.View) !void {
        if (view.cols == 0 or view.rows == 0) return;
        const row = view.sub(0, 0, view.cols, 1);
        if (self.bg_style) |bg| try row.fill(bg);
        if (self.items.len == 0) return;
        const active = @min(self.selected, self.items.len - 1);
        const sep_w = terminal.textWidth(self.separator);
        var x: usize = 0;
        for (self.items, 0..) |item, i| {
            if (x >= row.cols) break;
            if (i > 0 and sep_w > 0) {
                const sep = row.sub(x, 0, row.cols - x, 1);
                x += try sep.text(0, 0, self.separator, self.style);
                if (x >= row.cols) break;
            }
            const style = if (i == active) self.selected_style else self.style;
            const w = @min(self.itemWidth(item), row.cols - x);
            const seg = row.sub(x, 0, w, 1);
            if (i == active and (style.reverse or style.bg != .default)) try seg.fill(style);
            if (self.pad < w) {
                _ = try widgets.drawPreview(seg.sub(self.pad, 0, w - self.pad, 1), item, style);
            }
            x += w;
        }
    }
};

test "segmented picker measures, cycles by key, and ignores separator clicks" {
    var seg: Segmented = .{ .items = &.{ "7d", "30d", "1y" }, .separator = "|", .pad = 1, .style = .{}, .selected_style = .{ .bold = true } };
    // (1+2+1) + 1 + (1+3+1) + 1 + (1+2+1) = 15
    try std.testing.expectEqual(@as(usize, 15), seg.width());
    try std.testing.expect(seg.handleKey(.{ .code = .right }) and seg.selected == 1);
    try std.testing.expect(seg.handleKey(.{ .code = .end }) and seg.selected == 2);
    try std.testing.expect(seg.handleKey(space) and seg.selected == 0);
    try std.testing.expect(!seg.handleKey(.{ .code = .left, .alt = true }));

    var c = canvas.Canvas.init(std.testing.allocator);
    defer c.deinit();
    const view = (try c.begin(.{ .cols = 20, .rows = 2 })).sub(2, 1, 15, 1);
    try seg.draw(view);
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try c.write(&out.writer);
    try std.testing.expect(std.mem.find(u8, out.written(), "\x1b[1m7d\x1b[0m") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "| 30d |") != null);
    seg.bg_style = .{ .reverse = true };
    try seg.draw(view);
    out.clearRetainingCapacity();
    try c.write(&out.writer);
    try std.testing.expect(std.mem.find(u8, out.written(), "\x1b[7m") != null);

    var m: events.Mouse = .{ .action = .press, .button = .left, .col = 6, .row = 1 }; // separator '|'
    try std.testing.expect(!seg.handleMouse(view, m));
    m.col = 7; // " 30d "
    try std.testing.expect(seg.handleMouse(view, m) and seg.selected == 1);
    m.row = 0;
    try std.testing.expect(!seg.handleMouse(view, m));
    seg.items = &.{};
    try std.testing.expectEqual(@as(usize, 0), seg.width());
    try std.testing.expect(!seg.handleKey(space));
}
