//! One terminal update per flush. A repaint erases rows before it writes
//! them again, so a terminal that draws halfway through shows the gap as a
//! flicker. This holds everything until `flush`, however large, and marks it
//! as a synchronized update (mode 2026). Terminals without that mode ignore
//! the marks and still get the frame in as few writes as the tty allows.
const std = @import("std");
const Writer = std.Io.Writer;

const begin_mark = "\x1b[?2026h";
pub const end_mark = "\x1b[?2026l";

/// Set while a frame is on its way out. A signal handler that exits then
/// has to end the update, or the terminal holds its last picture.
var sending: std.atomic.Value(bool) = .init(false);

pub fn interrupted() bool {
    return sending.load(.seq_cst);
}

pub const Frames = struct {
    gpa: std.mem.Allocator,
    out: *Writer,
    /// Must stay at a stable address while in use.
    writer: Writer = .{ .buffer = &.{}, .vtable = &.{ .drain = drain, .flush = flush, .rebase = rebase } },

    pub fn init(gpa: std.mem.Allocator, out: *Writer) Frames {
        return .{ .gpa = gpa, .out = out };
    }

    /// Whatever wasn't flushed is dropped.
    pub fn deinit(f: *Frames) void {
        f.gpa.free(f.writer.buffer);
        f.* = undefined;
    }

    fn reserve(f: *Frames, extra: usize) Writer.Error!void {
        const w = &f.writer;
        const need = w.end + extra;
        if (need <= w.buffer.len) return;
        w.buffer = f.gpa.realloc(w.buffer, @max(need, w.buffer.len * 2, 16 * 1024)) catch return error.WriteFailed;
    }

    fn rebase(w: *Writer, _: usize, capacity: usize) Writer.Error!void {
        const f: *Frames = @alignCast(@fieldParentPtr("writer", w));
        try f.reserve(capacity);
    }

    fn drain(w: *Writer, data: []const []const u8, splat: usize) Writer.Error!usize {
        const f: *Frames = @alignCast(@fieldParentPtr("writer", w));
        const last = data[data.len - 1];
        var total = last.len * splat;
        for (data[0 .. data.len - 1]) |bytes| total += bytes.len;
        try f.reserve(total);
        for (data[0 .. data.len - 1]) |bytes| append(w, bytes);
        for (0..splat) |_| append(w, last);
        return total;
    }

    fn append(w: *Writer, bytes: []const u8) void {
        @memcpy(w.buffer[w.end..][0..bytes.len], bytes);
        w.end += bytes.len;
    }

    fn flush(w: *Writer) Writer.Error!void {
        const f: *Frames = @alignCast(@fieldParentPtr("writer", w));
        if (w.end > 0) {
            // The end mark joins the frame's own bytes, so the frame can
            // leave in one vectored write.
            try f.reserve(end_mark.len);
            append(w, end_mark);
            defer w.end = 0;
            sending.store(true, .seq_cst);
            defer sending.store(false, .seq_cst);
            try f.out.writeAll(begin_mark);
            try f.out.writeAll(w.buffered());
            try f.out.flush();
        } else try f.out.flush();
    }
};

test "a frame larger than any buffer leaves whole, once, on flush" {
    const testing = std.testing;
    var sink: Writer.Allocating = .init(testing.allocator);
    defer sink.deinit();
    var frames: Frames = .init(testing.allocator, &sink.writer);
    defer frames.deinit();
    const w = &frames.writer;

    try w.flush();
    try testing.expectEqualStrings("", sink.written());

    try w.writeAll("\x1b[J");
    try w.splatByteAll('x', 50_000);
    try w.print("{d}", .{42});
    try testing.expectEqualStrings("", sink.written());
    try w.flush();
    const sent = sink.written();
    try testing.expect(std.mem.startsWith(u8, sent, begin_mark ++ "\x1b[Jxxx"));
    try testing.expect(std.mem.endsWith(u8, sent, "xxx42" ++ end_mark));
    try testing.expectEqual(begin_mark.len + 3 + 50_000 + 2 + end_mark.len, sent.len);

    // Nothing new to say sends nothing, not an empty update.
    try w.flush();
    try testing.expectEqual(sent.len, sink.written().len);
    try testing.expect(!interrupted());
}
