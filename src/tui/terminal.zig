//! Inline terminal primitives. The application owns scrollback; a Region owns
//! only the live rows below it. No alternate screen, timers or worker thread.
const std = @import("std");
const linux = std.os.linux;
const posix = std.posix;
const Writer = std.Io.Writer;

pub const Size = struct {
    cols: usize,
    rows: usize,

    pub fn usable(s: Size) usize {
        // Avoid terminals' differing delayed-wrap behavior at the last cell.
        return @max(1, s.cols -| 1);
    }
};

pub fn size() Size {
    var ws: posix.winsize = undefined;
    const rc = linux.ioctl(1, linux.T.IOCGWINSZ, @intFromPtr(&ws));
    if (posix.errno(rc) != .SUCCESS) return .{ .cols = 80, .rows = 24 };
    return .{
        .cols = if (ws.col > 0) ws.col else 80,
        .rows = if (ws.row > 0) ws.row else 24,
    };
}

/// Scope the signal mask to the input loop so subprocesses inherit it unchanged.
pub const Input = struct {
    fd: posix.fd_t,
    previous: posix.sigset_t,

    pub fn init() !Input {
        var mask = posix.sigemptyset();
        posix.sigaddset(&mask, .WINCH);
        const fd = try posix.signalfd(-1, &mask, linux.SFD.CLOEXEC);
        var previous: posix.sigset_t = undefined;
        posix.sigprocmask(posix.SIG.BLOCK, &mask, &previous);
        return .{ .fd = fd, .previous = previous };
    }

    pub fn deinit(input: Input) void {
        posix.sigprocmask(posix.SIG.SETMASK, &input.previous, null);
        _ = linux.close(input.fd);
    }

    /// `wake` is another descriptor to stop for; -1 is none.
    pub fn wait(input: Input, timeout_ms: i32, wake: posix.fd_t) !enum { key, resize, timeout, wake } {
        var fds = [_]posix.pollfd{
            .{ .fd = 0, .events = posix.POLL.IN, .revents = 0 },
            .{ .fd = input.fd, .events = posix.POLL.IN, .revents = 0 },
            .{ .fd = wake, .events = posix.POLL.IN, .revents = 0 },
        };
        if (try posix.poll(&fds, timeout_ms) == 0) return .timeout;
        if (fds[1].revents != 0) {
            var info: linux.signalfd_siginfo = undefined;
            _ = try posix.read(input.fd, std.mem.asBytes(&info));
            return .resize;
        }
        return if (fds[0].revents != 0) .key else .wake;
    }
};

pub const Position = struct { row: usize, col: usize };

/// Compose complete, newline-separated rows without a trailing newline. Each
/// row must fit the viewport and reset its own styles. Unchanged rows are not
/// retransmitted; new rows use LF so a prompt at the bottom can scroll.
pub const Region = struct {
    previous: Writer.Allocating,
    next: Writer.Allocating,
    cursor: Position = .{ .row = 0, .col = 0 },
    height: usize = 0,
    /// Where the region sits, when the caller keeps count: `span` rows
    /// run from its top — or from the insertion point, while nothing is
    /// up — through the bottom of a `screen`-row terminal, inclusive.
    /// Null keeps the old behavior, and every presenter pads to the span
    /// only when it's set. The price is a discipline: anything written
    /// outside the region must end a row and go through `advance`, or
    /// the span stops meaning anything.
    anchor: ?struct { screen: usize, span: usize } = null,
    /// Permanent rows tall content scrolled off the screen, less what has
    /// been written since. A shrink leaves about this many rows blank.
    displaced: usize = 0,

    pub fn anchorAt(r: *Region, screen: usize, span: usize) void {
        const rows = @max(1, screen);
        r.anchor = .{ .screen = rows, .span = @min(rows, @max(1, span)) };
        r.displaced = 0;
    }

    /// Blank rows `content` needs to reach the bottom of the screen.
    pub fn padding(r: *const Region, content: usize) usize {
        return if (r.anchor) |a| a.span -| content else 0;
    }

    /// Permanent rows written below the erased region. Line feeds past
    /// the bottom scroll instead of moving the cursor, so a commit taller
    /// than the span still floors it at one row.
    pub fn advance(r: *Region, rows: usize) void {
        if (r.anchor) |*a| a.span = @max(1, a.span -| rows);
        r.displaced -|= rows;
    }

    pub fn init(gpa: std.mem.Allocator) Region {
        return .{ .previous = .init(gpa), .next = .init(gpa) };
    }

    pub fn deinit(r: *Region) void {
        r.previous.deinit();
        r.next.deinit();
    }

    pub fn begin(r: *Region) *Writer {
        r.next.writer.end = 0;
        return &r.next.writer;
    }

    fn move(w: *Writer, from: usize, to: usize) !void {
        if (from > to) try w.print("\x1b[{d}A", .{from - to});
        if (from < to) try w.print("\x1b[{d}B", .{to - from});
        try w.writeByte('\r');
    }

    pub fn present(r: *Region, w: *Writer, cursor: Position) !void {
        var before = std.mem.splitScalar(u8, r.previous.written(), '\n');
        var after = std.mem.splitScalar(u8, r.next.written(), '\n');
        var row = r.cursor.row;
        var count: usize = 0;
        var changed = false;
        while (after.next()) |line| : (count += 1) {
            if (count < r.height and std.mem.eql(u8, before.next().?, line)) continue;
            if (count >= r.height and count != 0) {
                if (row != count - 1) try move(w, row, count - 1);
                try w.writeAll("\r\n");
            } else try move(w, row, count);
            // `move` left the cursor at CR. Erasing after the row would eat
            // its last cell when a full-width row leaves the cursor
            // pending-wrap on xterm-style terminals.
            try w.writeAll("\x1b[K");
            try w.writeAll(line);
            row = count;
            changed = true;
        }
        if (count < r.height) {
            try move(w, row, count);
            try w.writeAll("\x1b[J");
            row = count;
            changed = true;
        }
        if (changed or !std.meta.eql(r.cursor, cursor)) {
            try move(w, row, cursor.row);
            if (cursor.col != 0) try w.print("\x1b[{d}C", .{cursor.col});
        }
        try w.flush();
        r.cursor = cursor;
        r.height = count;
        // Content taller than the span grew through line feeds at the
        // bottom, which scrolled the transcript up with the region's
        // top. Remembering the total is what lets a later shrink put
        // the padding back instead of leaving a gap under the region.
        if (r.anchor) |*a| {
            const span = @min(a.screen, @max(a.span, count));
            r.displaced += span - a.span;
            a.span = span;
        }
        std.mem.swap(Writer.Allocating, &r.previous, &r.next);
    }

    /// The anchor survives: erasing turns a padded region into an
    /// insertion point with the same span, and releasing input between
    /// prompts shouldn't lose where the cursor is.
    pub fn reset(r: *Region) void {
        r.height = 0;
        r.cursor = .{ .row = 0, .col = 0 };
    }

    /// Take back the last `rows` permanent rows, so the caller can write
    /// them again and `advance`. They must still be on screen.
    pub fn rewind(r: *Region, w: *Writer, rows: usize) !void {
        try r.erase(w);
        if (rows > 0) try w.print("\x1b[{d}A", .{rows});
        try w.writeAll("\r\x1b[J");
        if (r.anchor) |*a| a.span = @min(a.screen, a.span + rows);
    }

    /// Redraw one permanent row in place, `above` rows over the region's
    /// first; 1 is the row touching it. It must still be on screen.
    pub fn patch(r: *const Region, w: *Writer, above: usize, line: []const u8) !void {
        const up = r.cursor.row + above;
        try w.print("\x1b[{d}A\r\x1b[K{s}\x1b[{d}B\r", .{ up, line, up });
        if (r.cursor.col != 0) try w.print("\x1b[{d}C", .{r.cursor.col});
        try w.flush();
    }

    pub fn erase(r: *Region, w: *Writer) !void {
        if (r.height == 0) return;
        try move(w, r.cursor.row, 0);
        try w.writeAll("\x1b[J");
        r.reset();
    }
};

fn scalar(s: []const u8) struct { cp: u21, len: usize } {
    if (s[0] < 0x80) return .{ .cp = s[0], .len = 1 };
    // utf8Decode accepts a lone 0xff, so invalid leads stop here instead.
    const len = std.unicode.utf8ByteSequenceLength(s[0]) catch return .{ .cp = 0xfffd, .len = 1 };
    if (len <= s.len) {
        if (std.unicode.utf8Decode(s[0..len])) |cp| return .{ .cp = cp, .len = len } else |_| {}
    }
    return .{ .cp = 0xfffd, .len = 1 };
}

fn extension(cp: u21) bool {
    // Combining marks, including every row and column diacritic a
    // graphics placeholder can carry: one of those measured as its own
    // cell would shift the rest of the row.
    return switch (cp) {
        0x300...0x36f, 0x483...0x489, 0x591...0x5bd, 0x5c4...0x5c5, 0x5c7, 0x610...0x61a, 0x64b...0x65f, 0x670, 0x6d6...0x6dc, 0x6df...0x6e4, 0x6e7...0x6e8, 0x6ea...0x6ed, 0x730...0x74a, 0x7eb...0x7f3, 0x816...0x819, 0x81b...0x823, 0x825...0x827, 0x829...0x82d, 0x951...0x954, 0xf82...0xf84, 0xf86...0xf87, 0x135d...0x135f, 0x17dd, 0x1930...0x193b, 0x1a17...0x1a1b, 0x1a75...0x1a7c, 0x1a7f, 0x1ab0...0x1aff, 0x1b6b...0x1b73, 0x1cd0...0x1cd2, 0x1cd4...0x1ce0, 0x1dc0...0x1dff, 0x20d0...0x20ff, 0xfe00...0xfe0f, 0xfe20...0xfe2f, 0x1f3fb...0x1f3ff, 0xe0020...0xe007f, 0xe0100...0xe01ef => true,
        else => false,
    };
}

fn regional(cp: u21) bool {
    return cp >= 0x1f1e6 and cp <= 0x1f1ff;
}

pub const Glyph = struct { len: usize, width: usize };

/// Common terminal clusters: combining marks, emoji modifiers, regional
/// pairs and joiner sequences. A tab in the editor is drawn as one space.
pub fn glyph(s: []const u8) Glyph {
    const first = scalar(s);
    if (first.cp < 0x20) return .{ .len = 1, .width = @intFromBool(first.cp == '\t') };
    var width: usize = switch (first.cp) {
        0x200b...0x200f => 0,
        0x1100...0x115f, 0x2329, 0x232a, 0x2e80...0xa4cf, 0xac00...0xd7a3, 0xf900...0xfaff, 0xfe30...0xfe6f, 0xff01...0xff60, 0xffe0...0xffe6, 0x1f300...0x1faff, 0x20000...0x3fffd => 2,
        else => 1,
    };
    var n = first.len;
    if (n == s.len or s[n] < 0x80) return .{ .len = n, .width = if (extension(first.cp)) 0 else width };
    if (extension(first.cp)) width = 0;
    if (regional(first.cp)) {
        const second = scalar(s[n..]);
        if (regional(second.cp)) return .{ .len = n + second.len, .width = 2 };
    }
    while (n < s.len and s[n] >= 0x80) {
        const next = scalar(s[n..]);
        if (extension(next.cp)) {
            if (next.cp == 0xfe0f or next.cp == 0x20e3) width = 2;
        } else if (next.cp == 0x200d and width == 2) {
            n += next.len;
            if (n == s.len or s[n] < 0x80) break;
            n += scalar(s[n..]).len;
            continue;
        } else break;
        n += next.len;
    }
    return .{ .len = n, .width = width };
}

/// Cells the canvas will actually show: controls and invalid UTF-8 take
/// none, a tab takes one, and newlines take none.
pub fn textWidth(text: []const u8) usize {
    var i: usize = 0;
    var cols: usize = 0;
    while (i < text.len) {
        if (text[i] == '\n') {
            i += 1;
            continue;
        }
        if (nextVisible(text, &i)) |g| cols += g.width;
    }
    return cols;
}

pub const Visible = struct { start: usize, len: usize, width: usize };

/// The one filter behind measuring and drawing alike. It skips controls
/// (DEL and C1 included) and invalid UTF-8, keeps a real U+FFFD, and stops
/// at a newline or the end, leaving `i` there.
pub fn nextVisible(text: []const u8, i: *usize) ?Visible {
    while (i.* < text.len and text[i.*] != '\n') {
        const c = scalar(text[i.*..]);
        if ((c.cp < 0x20 and c.cp != '\t') or (c.cp >= 0x7f and c.cp <= 0x9f) or (c.len == 1 and c.cp == 0xfffd)) {
            i.* += c.len;
            continue;
        }
        const g = glyph(text[i.*..]);
        defer i.* += g.len;
        return .{ .start = i.*, .len = g.len, .width = g.width };
    }
    return null;
}

/// Write one untrusted line in at most `limit` cells, reserving an ellipsis
/// only when clipped. Control characters never become terminal instructions.
pub fn preview(w: *Writer, text: []const u8, limit: usize) !void {
    if (limit == 0) return;
    var i: usize = 0;
    var cols: usize = 0;
    var clipped = false;
    while (nextVisible(text, &i)) |g| {
        if (cols + g.width > limit) {
            clipped = true;
            break;
        }
        cols += g.width;
    }
    const budget = if (clipped) limit - 1 else limit;
    i = 0;
    cols = 0;
    while (nextVisible(text, &i)) |g| {
        if (cols + g.width > budget) break;
        // One cell, matching the editor; a literal tab would jump stops.
        if (text[g.start] == '\t') try w.writeByte(' ') else try w.writeAll(text[g.start..][0..g.len]);
        cols += g.width;
    }
    if (clipped) try w.writeAll("…");
}

test "the anchor pads to the span and survives commits and erases" {
    const testing = std.testing;
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var region: Region = .init(testing.allocator);
    defer region.deinit();

    // Unanchored regions don't pad, whatever a presenter asks.
    try testing.expectEqual(@as(usize, 0), region.padding(3));
    region.anchorAt(12, 10);
    try testing.expectEqual(@as(usize, 7), region.padding(3));
    try testing.expectEqual(@as(usize, 0), region.padding(15));

    // Tall content scrolled the transcript up; the span remembers the
    // total, capped at the screen, so a shrink restores padding.
    try region.begin().writeAll("a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk");
    try region.present(&out.writer, .{ .row = 10, .col = 0 });
    try testing.expectEqual(@as(usize, 11), region.anchor.?.span);
    try testing.expectEqual(@as(usize, 1), region.displaced);
    try region.erase(&out.writer);
    try testing.expectEqual(@as(usize, 11), region.anchor.?.span);
    region.reset();
    try testing.expectEqual(@as(usize, 11), region.anchor.?.span);

    // A commit several spans tall floors at one row, never zero.
    region.advance(500);
    try testing.expectEqual(@as(usize, 0), region.displaced);
    try testing.expectEqual(@as(usize, 1), region.anchor.?.span);
    region.anchorAt(0, 0);
    try testing.expectEqual(@as(usize, 1), region.anchor.?.screen);
    try testing.expectEqual(@as(usize, 1), region.anchor.?.span);
}
