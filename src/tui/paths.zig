const std = @import("std");
const Allocator = std.mem.Allocator;

pub fn tokenAt(text: []const u8, cursor: usize) []const u8 {
    if (cursor < text.len and !std.ascii.isWhitespace(text[cursor])) return "";
    var start = cursor;
    while (start > 0 and !std.ascii.isWhitespace(text[start - 1])) start -= 1;
    const word = text[start..cursor];
    return if (std.mem.startsWith(u8, word, "./") or std.mem.startsWith(u8, word, "../")) word else "";
}

pub const Menu = struct {
    token: []const u8 = "",
    prefix_len: usize = 0,
    names: std.ArrayList([]const u8) = .empty,

    pub fn clear(m: *Menu, gpa: Allocator) void {
        gpa.free(m.token);
        for (m.names.items) |name| gpa.free(name);
        m.names.deinit(gpa);
        m.* = .{};
    }

    // Repainting the live composer must never reread the directory.
    pub fn refresh(m: *Menu, gpa: Allocator, io: std.Io, token: []const u8) void {
        if (std.mem.eql(u8, token, m.token)) return;
        m.clear(gpa);
        if (token.len == 0) return;
        m.token = gpa.dupe(u8, token) catch return;
        const split = std.mem.findScalarLast(u8, token, '/').? + 1;
        const prefix = token[split..];
        m.prefix_len = prefix.len;
        var dir = std.Io.Dir.cwd().openDir(io, token[0..split], .{ .iterate = true }) catch return;
        defer dir.close(io);
        var it = dir.iterate();
        while (it.next(io) catch null) |entry| {
            const name = entry.name;
            if (prefix.len == 0 and name[0] == '.') continue;
            if (!std.mem.startsWith(u8, name, prefix) or !std.unicode.utf8ValidateSlice(name)) continue;
            if (std.mem.findAny(u8, name, "\r\n\t\x1b") != null) continue;
            const folder = entry.kind == .directory;
            if (!folder and name.len == prefix.len) continue;
            m.names.ensureUnusedCapacity(gpa, 1) catch break;
            m.names.appendAssumeCapacity(std.mem.concat(gpa, u8, &.{ name, if (folder) "/" else "" }) catch break);
            if (m.names.items.len == 256) break;
        }
        std.mem.sort([]const u8, m.names.items, {}, less);
    }

    fn less(_: void, a: []const u8, b: []const u8) bool {
        const folder = a[a.len - 1] == '/';
        if (folder != (b[b.len - 1] == '/')) return folder;
        return std.mem.lessThan(u8, a, b);
    }
};

test "parent path starts a menu, an embedded dot slash does not" {
    try std.testing.expectEqualStrings("../", tokenAt("see ../", 7));
    try std.testing.expectEqualStrings("", tokenAt("x./", 3));
}
