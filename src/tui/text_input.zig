const std = @import("std");
const canvas = @import("canvas.zig");
const events = @import("events.zig");
const terminal = @import("terminal.zig");

pub const TextInput = struct {
    text: std.ArrayList(u8) = .empty,
    /// Byte offset at a UTF-8 boundary.
    cursor: usize = 0,
    limit: usize = 4096,

    pub fn deinit(self: *TextInput, gpa: std.mem.Allocator) void {
        self.text.deinit(gpa);
    }

    fn insert(self: *TextInput, gpa: std.mem.Allocator, bytes: []const u8) !bool {
        if (bytes.len == 0 or bytes.len > self.limit -| self.text.items.len) return false;
        try self.text.insertSlice(gpa, self.cursor, bytes);
        self.cursor += bytes.len;
        return true;
    }

    /// Only edits return true; navigation needn't refresh filtered results.
    pub fn handle(self: *TextInput, gpa: std.mem.Allocator, ev: events.Event) !bool {
        const text = self.text.items;
        const key = switch (ev) {
            .paste => |bytes| {
                const n = @min(bytes.len, self.limit -| text.len);
                const buf = try gpa.dupe(u8, bytes[0..n]);
                defer gpa.free(buf);
                const clean = events.sanitizePaste(buf);
                for (clean) |*c| {
                    if (c.* == '\n' or c.* == '\t') c.* = ' ';
                }
                return self.insert(gpa, clean);
            },
            .key => |k| k,
            else => return false,
        };
        if (key.alt) return false;
        var before = self.cursor -| 1;
        while (before > 0 and text[before] & 0xc0 == 0x80) before -= 1;
        var after = @min(self.cursor + 1, text.len);
        while (after < text.len and text[after] & 0xc0 == 0x80) after += 1;
        switch (key.code) {
            .left => self.cursor = before,
            .right => self.cursor = after,
            .home => self.cursor = 0,
            .end => self.cursor = text.len,
            .backspace => {
                self.text.replaceRangeAssumeCapacity(before, self.cursor - before, "");
                self.cursor = before;
            },
            .delete => self.text.replaceRangeAssumeCapacity(self.cursor, after - self.cursor, ""),
            .character => if (key.ctrl) switch (key.char) {
                'a' => self.cursor = 0,
                'e' => self.cursor = text.len,
                'u' => {
                    self.text.clearRetainingCapacity();
                    self.cursor = 0;
                },
                else => {},
            } else {
                if (key.char < 0x20 or (key.char >= 0x7f and key.char <= 0x9f)) return false;
                var buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(key.char, &buf) catch return false;
                return self.insert(gpa, buf[0..n]);
            },
            else => {},
        }
        return self.text.items.len != text.len;
    }

    pub fn draw(self: *const TextInput, view: canvas.View, style: canvas.Style) !usize {
        if (view.cols == 0 or view.rows == 0) return 0;
        const prefix = self.text.items[0..self.cursor];
        var col = terminal.textWidth(prefix);
        var start: usize = 0;
        while (col >= view.cols) {
            const g = terminal.nextVisible(prefix, &start) orelse break;
            col -= g.width;
        }
        _ = try view.text(0, 0, self.text.items[start..], style);
        return col;
    }
};

const testing = std.testing;
const gpa_test = testing.allocator;

test "UTF-8 editing and navigation report only changes" {
    var input: TextInput = .{};
    defer input.deinit(gpa_test);
    try testing.expect(try input.handle(gpa_test, .{ .paste = "é界" }));
    try testing.expect(!try input.handle(gpa_test, .{ .key = .{ .code = .left } }));
    try testing.expectEqual(2, input.cursor);
    try testing.expect(try input.handle(gpa_test, .{ .key = .{ .code = .character, .char = '猫' } }));
    try testing.expectEqualStrings("é猫界", input.text.items);
    try testing.expect(try input.handle(gpa_test, .{ .key = .{ .code = .delete } }));
    try testing.expect(try input.handle(gpa_test, .{ .key = .{ .code = .backspace } }));
    try testing.expectEqualStrings("é", input.text.items);
    for ("pna") |c| try testing.expect(!try input.handle(gpa_test, .{ .key = .{ .code = .character, .ctrl = true, .char = c } }));
    try testing.expectEqual(0, input.cursor);
    try testing.expect(!try input.handle(gpa_test, .{ .key = .{ .code = .right } }));
    try testing.expectEqual(2, input.cursor);
    const clear: events.Event = .{ .key = .{ .code = .character, .char = 'u', .ctrl = true } };
    try testing.expect(try input.handle(gpa_test, clear));
    try testing.expect(!try input.handle(gpa_test, clear));
}

test "single-line paste, byte limit and horizontal scrolling" {
    var input: TextInput = .{ .limit = 8 };
    defer input.deinit(gpa_test);
    try testing.expect(try input.handle(gpa_test, .{ .paste = "a\r\n\x1b\xff\tb" }));
    try testing.expect(try input.handle(gpa_test, .{ .paste = "界é" }));
    try testing.expectEqualStrings("a  b界", input.text.items);
    var screen = canvas.Canvas.init(gpa_test);
    defer screen.deinit();
    const view = try screen.begin(.{ .cols = 5, .rows = 1 });
    try testing.expectEqual(2, try input.draw(view.sub(2, 0, 3, 1), .{}));
    try testing.expectEqual(0, try input.draw(view.sub(0, 0, 1, 1), .{}));
}
