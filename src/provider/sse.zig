const std = @import("std");
const Reader = std.Io.Reader;

/// Pulls `data:` payloads out of an event stream. Chat-completions servers put
/// one whole JSON document on each data line, so lines are not joined.
pub const Parser = struct {
    gpa: std.mem.Allocator,
    /// Holds a line only when it straddles reads.
    partial: std.ArrayList(u8) = .empty,
    partial_done: bool = false,

    pub fn deinit(p: *Parser) void {
        p.partial.deinit(p.gpa);
    }

    /// The returned slice is valid until the next call. Null at end of stream.
    pub fn next(p: *Parser, r: *Reader) !?[]const u8 {
        while (try p.line(r)) |l| {
            const trimmed = std.mem.trimEnd(u8, l, "\r");
            if (!std.mem.startsWith(u8, trimmed, "data:")) continue;
            const data = trimmed["data:".len..];
            return if (std.mem.startsWith(u8, data, " ")) data[1..] else data;
        }
        return null;
    }

    /// One line as it came, for a caller that joins an event's data itself.
    pub fn line(p: *Parser, r: *Reader) !?[]const u8 {
        if (p.partial_done) {
            p.partial.clearRetainingCapacity();
            p.partial_done = false;
        }
        while (true) {
            const chunk = r.peekGreedy(1) catch |err| switch (err) {
                error.EndOfStream => {
                    if (p.partial.items.len == 0) return null;
                    p.partial_done = true;
                    return p.partial.items;
                },
                else => |e| return e,
            };
            if (std.mem.findScalar(u8, chunk, '\n')) |i| {
                r.toss(i + 1);
                if (p.partial.items.len == 0) return chunk[0..i];
                try p.partial.appendSlice(p.gpa, chunk[0..i]);
                p.partial_done = true;
                return p.partial.items;
            }
            try p.partial.appendSlice(p.gpa, chunk);
            r.toss(chunk.len);
        }
    }
};

test "lines survive every split point, CRLF, comments and a missing final newline" {
    const input = ": ping\r\ndata: {\"a\":1}\r\n\r\nevent: x\ndata:two\n\ndata: [DONE]";
    for (1..input.len + 1) |step| {
        var buf: [256]u8 = undefined;
        var src: Chunked = .init(input, step, &buf);
        var p: Parser = .{ .gpa = std.testing.allocator };
        defer p.deinit();
        try std.testing.expectEqualStrings("{\"a\":1}", (try p.next(&src.interface)).?);
        try std.testing.expectEqualStrings("two", (try p.next(&src.interface)).?);
        try std.testing.expectEqualStrings("[DONE]", (try p.next(&src.interface)).?);
        try std.testing.expectEqual(null, try p.next(&src.interface));
    }
}

test "a line longer than the read buffer" {
    const xs: [1000]u8 = @splat('x');
    const input = "data: " ++ xs ++ "\ndata: y\n";
    var buf: [16]u8 = undefined;
    var src: Chunked = .init(input, 16, &buf);
    var p: Parser = .{ .gpa = std.testing.allocator };
    defer p.deinit();
    try std.testing.expectEqual(1000, (try p.next(&src.interface)).?.len);
    try std.testing.expectEqualStrings("y", (try p.next(&src.interface)).?);
}

/// Test source that hands out at most `step` bytes per read.
const Chunked = struct {
    data: []const u8,
    step: usize,
    interface: Reader,

    fn init(data: []const u8, step: usize, buffer: []u8) Chunked {
        return .{
            .data = data,
            .step = step,
            .interface = .{ .vtable = &.{ .stream = stream }, .buffer = buffer, .seek = 0, .end = 0 },
        };
    }

    fn stream(r: *Reader, w: *std.Io.Writer, limit: std.Io.Limit) Reader.StreamError!usize {
        const c: *Chunked = @alignCast(@fieldParentPtr("interface", r));
        if (c.data.len == 0) return error.EndOfStream;
        const n = try w.write(limit.sliceConst(c.data[0..@min(c.step, c.data.len)]));
        c.data = c.data[n..];
        return n;
    }
};
