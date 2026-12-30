const std = @import("std");
const canvas = @import("canvas.zig");
const events = @import("events.zig");
const widgets = @import("widgets.zig");

pub const Dialog = struct {
    title: []const u8,
    subtitle: ?[]const u8 = null,
    footer: ?[]const u8 = null,
    border_style: canvas.Style = .{},
    title_style: canvas.Style = .{ .bold = true },
    subtitle_style: canvas.Style = .{ .dim = true },
    footer_style: canvas.Style = .{ .dim = true },

    pub const Decision = enum { pending, accept, cancel };

    pub fn handleKey(key: events.Key) Decision {
        return switch (key.code) {
            .enter => if (key.ctrl or key.alt or key.shift) .pending else .accept,
            .escape => .cancel,
            .character => if (key.ctrl and key.char == 'c') .cancel else .pending,
            else => .pending,
        };
    }

    /// Returns the clipped body. Two cells of padding on either side leave
    /// the last interior column free for a caller-drawn scrollbar.
    pub fn draw(d: Dialog, view: canvas.View) !canvas.View {
        const inner = try (widgets.Panel{ .border = .rounded, .style = d.border_style }).draw(view);
        const content = inner.sub(2, 0, inner.cols -| 4, inner.rows);
        _ = try widgets.drawPreview(content, d.title, d.title_style);
        var top: usize = 1;
        if (d.subtitle) |text| {
            _ = try widgets.drawPreview(content.sub(0, top, content.cols, 1), text, d.subtitle_style);
            top += 1;
        }
        var body = content.sub(0, top, content.cols, content.rows);
        if (d.footer) |text| {
            body.rows -|= 1;
            _ = try widgets.drawPreview(content.sub(0, top + body.rows, content.cols, 1), text, d.footer_style);
        }
        return body;
    }
};

const testing = std.testing;

test "only plain Enter confirms" {
    try testing.expectEqual(.accept, Dialog.handleKey(.{ .code = .enter }));
    try testing.expectEqual(.cancel, Dialog.handleKey(.{ .code = .escape }));
    try testing.expectEqual(.cancel, Dialog.handleKey(.{ .code = .character, .ctrl = true, .char = 'c' }));
    for ([_]events.Key{
        .{ .code = .character, .char = 'y' },
        .{ .code = .down },
        .{ .code = .enter, .alt = true },
        .{ .code = .enter, .ctrl = true },
        .{ .code = .enter, .shift = true },
    }) |key| try testing.expectEqual(.pending, Dialog.handleKey(key));
}

test "body fits between previews and beside scrollbar" {
    var c = canvas.Canvas.init(testing.allocator);
    defer c.deinit();
    const frame = try c.begin(.{ .cols = 24, .rows = 6 });
    const d: Dialog = .{ .title = "Undo?", .subtitle = "Details", .footer = "Cancel" };
    const body = try d.draw(frame);
    try testing.expect(body.x == 3 and body.y == 3 and body.cols == 18 and body.rows == 1);
    _ = try body.text(0, 0, "file", .{});
    try widgets.drawScrollbar(frame.sub(22, 3, 1, body.rows), 2, 0, .{});
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try c.write(&out.writer);
    for ([_][]const u8{ "Undo?", "Details", "file", "█", "Cancel" }) |text|
        try testing.expect(std.mem.find(u8, out.written(), text) != null);
}

test "tiny views clip, absent lines leave space for the body" {
    var c = canvas.Canvas.init(testing.allocator);
    defer c.deinit();
    const frame = try c.begin(.{ .cols = 8, .rows = 5 });
    const body = try (Dialog{ .title = "Title" }).draw(frame);
    try testing.expect(body.rows == 2 and body.cols == 2);
    const d: Dialog = .{ .title = "Title", .subtitle = "Subtitle", .footer = "Footer" };
    for (0..6) |rows| {
        for (0..9) |cols| {
            const tiny = try d.draw(frame.sub(0, 0, cols, rows));
            try testing.expect((tiny.rows == 0 or tiny.cols == 0) and tiny.x + tiny.cols <= cols and tiny.y + tiny.rows <= rows);
        }
    }
}
