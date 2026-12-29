const std = @import("std");
const Writer = std.Io.Writer;

/// Writes `bytes` as a JSON string, replacing invalid UTF-8 with U+FFFD.
pub fn string(w: *Writer, bytes: []const u8) Writer.Error!void {
    try w.writeByte('"');
    var rest = bytes;
    while (rest.len > 0) {
        const n = validPrefix(rest);
        try std.json.Stringify.encodeJsonStringChars(rest[0..n], .{}, w);
        rest = rest[n..];
        if (rest.len > 0) {
            try w.writeAll("\u{FFFD}");
            rest = rest[1..];
        }
    }
    try w.writeByte('"');
}

/// A `,"name":"value"` object member, escaped like everything else.
pub fn field(w: *Writer, comptime name: []const u8, value: []const u8) Writer.Error!void {
    try w.writeAll(",\"" ++ name ++ "\":");
    try string(w, value);
}

fn validPrefix(s: []const u8) usize {
    if (std.unicode.utf8ValidateSlice(s)) return s.len;
    var i: usize = 0;
    while (i < s.len) {
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch return i;
        if (i + n > s.len or !std.unicode.utf8ValidateSlice(s[i..][0..n])) return i;
        i += n;
    }
    return i;
}

test "invalid utf-8 is replaced and the result parses" {
    var buf: [128]u8 = undefined;
    var w: Writer = .fixed(&buf);
    try string(&w, "a\xffb\"\n\xe2\x82");
    const parsed = try std.json.parseFromSlice([]const u8, std.testing.allocator, w.buffered(), .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("a\u{FFFD}b\"\n\u{FFFD}\u{FFFD}", parsed.value);
}
