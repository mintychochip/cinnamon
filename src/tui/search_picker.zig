const std = @import("std");
const events = @import("events.zig");
const widgets = @import("widgets.zig");
const TextInput = @import("text_input.zig").TextInput;

/// Filter small records by label, keeping source order. The caller draws rows
/// and handles confirmation/cancellation. Keep the source alive and unchanged.
pub fn SearchPicker(comptime Item: type, comptime label: fn (Item) []const u8) type {
    return struct {
        const Self = @This();
        items: []const Item = &.{},
        query: TextInput = .{},
        matches: std.ArrayList(Item) = .empty,
        selected: usize = 0,
        page: usize = 1,

        pub fn deinit(self: *Self, gpa: std.mem.Allocator) void {
            self.query.deinit(gpa);
            self.matches.deinit(gpa);
        }

        pub fn results(self: *const Self) []const Item {
            return if (self.query.text.items.len == 0) self.items else self.matches.items;
        }

        pub fn current(self: *const Self) ?Item {
            const rows = self.results();
            return if (self.selected < rows.len) rows[self.selected] else null;
        }

        pub fn handle(self: *Self, gpa: std.mem.Allocator, ev: events.Event) !void {
            if (ev == .key) {
                var key = ev.key;
                if (key.code == .character and key.ctrl) key.code = switch (key.char) {
                    'p' => .up,
                    'n' => .down,
                    else => key.code,
                };
                if (widgets.navigate(&self.selected, self.results().len, self.page, true, key)) return;
            }
            if (!try self.query.handle(gpa, ev)) return;
            self.selected = 0;
            self.matches.clearRetainingCapacity();
            const query = self.query.text.items;
            if (query.len == 0) return;
            for (self.items) |item| {
                if (std.ascii.findIgnoreCase(label(item), query) != null) try self.matches.append(gpa, item);
            }
        }
    };
}

test "search keeps matching records in order and pages through only those records" {
    const Item = struct {
        name: []const u8,
        fn label(item: @This()) []const u8 {
            return item.name;
        }
    };
    var p: SearchPicker(Item, Item.label) = .{ .items = &.{ .{ .name = "one" }, .{ .name = "two" }, .{ .name = "three" }, .{ .name = "four" }, .{ .name = "ten" } }, .page = 2 };
    const a = std.testing.allocator;
    defer p.deinit(a);
    try p.handle(a, .{ .key = .{ .code = .character, .char = 'T' } });
    try std.testing.expectEqualStrings("two", p.current().?.name);
    try p.handle(a, .{ .key = .{ .code = .page_down } });
    try std.testing.expectEqualStrings("ten", p.current().?.name);
    try p.handle(a, .{ .key = .{ .code = .character, .ctrl = true, .char = 'n' } });
    try std.testing.expectEqualStrings("two", p.current().?.name);
    try p.handle(a, .{ .key = .{ .code = .backspace } });
    try std.testing.expectEqualStrings("one", p.current().?.name);
}
