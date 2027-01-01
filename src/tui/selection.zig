//! A drag owns a snapshot, not references into the rolling journal.
const std = @import("std");
const terminal = @import("terminal.zig");
const Position = terminal.Position;
const Writer = std.Io.Writer;
const Selection = @This();

arena: std.heap.ArenaAllocator,
rows: []Row,
origin: Position,
end: ?Position = null,
cols: usize,
start_offset: usize = 0,
first_visible: usize = 0,
history_end: usize = 0,
visible_history: usize = 0,

const Row = struct { styled: []const u8, plain: []const u8 };
const Range = struct { start: usize, stop: usize };

pub fn init(gpa: std.mem.Allocator, screen: terminal.Size, origin: Position, top: usize, padding: usize, history: []const u8, live: []const u8) !Selection {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const rows = try a.alloc(Row, screen.rows);
    var lines = std.mem.splitScalar(u8, history, '\n');
    var panel = std.mem.splitScalar(u8, live, '\n');
    for (rows, 0..) |*row, y| {
        const line = if (y < padding) "" else (if (y < top) lines.next() else panel.next()) orelse "";
        // Canvas emits self-contained rows. Never retransmit image setups
        // or include their payloads, link targets or styles in the clipboard.
        var styled: std.ArrayList(u8) = .empty;
        var plain: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < line.len) {
            const start = i;
            if (line[i] == 0x1b) {
                i += 1;
                if (i == line.len) break;
                const kind = line[i];
                i += 1;
                if (kind == '[') {
                    while (i < line.len and (line[i] < 0x40 or line[i] > 0x7e)) i += 1;
                    if (i == line.len) break;
                    i += 1;
                    if (line[i - 1] != 'm') continue;
                } else {
                    const stop = std.mem.findPos(u8, line, i, "\x1b\\") orelse break;
                    i = stop + 2;
                    if (kind != ']' or !std.mem.startsWith(u8, line[start..i], "\x1b]8;")) continue;
                }
            } else {
                if (line[i] < 32) {
                    i += 1;
                    continue;
                }
                while (i < line.len and line[i] >= 32) i += 1;
                try plain.appendSlice(a, line[start..i]);
            }
            try styled.appendSlice(a, line[start..i]);
        }
        row.* = .{ .styled = styled.items, .plain = plain.items };
    }
    return .{ .arena = arena, .rows = rows, .cols = screen.usable(), .origin = origin };
}

pub fn deinit(s: *Selection) void {
    s.arena.deinit();
}

fn range(s: *const Selection, y: usize, endpoint: ?Position) ?Range {
    const p = endpoint orelse return null;
    const reverse = p.row < s.origin.row or (p.row == s.origin.row and p.col < s.origin.col);
    const first = if (reverse) p else s.origin;
    const last = if (reverse) s.origin else p;
    if (y < first.row or y > last.row) return null;
    return .{ .start = if (y == first.row) @min(first.col, s.cols) else 0, .stop = if (y == last.row) @min(last.col +| 1, s.cols) else s.cols };
}

fn slice(line: []const u8, span: Range) struct { text: []const u8, col: usize } {
    var i: usize = 0;
    var x: usize = 0;
    while (i < line.len) {
        const g = terminal.glyph(line[i..]);
        if (x + g.width > span.start) break;
        x += g.width;
        i += g.len;
    }
    const start = i;
    const col = x;
    while (i < line.len and x < span.stop) {
        const g = terminal.glyph(line[i..]);
        x += g.width;
        i += g.len;
    }
    return .{ .text = line[start..i], .col = col };
}

// Permanent rows scroll; the live panel stays pinned below the viewport.
fn index(s: *const Selection, y: usize) usize {
    return if (y < s.visible_history) y + s.first_visible else s.history_end + (y - s.visible_history);
}

pub fn paint(s: *Selection, w: *Writer, pointer: ?Position) !void {
    const endpoint: ?Position = if (pointer) |p| .{ .row = s.index(p.row), .col = p.col } else null;
    var changed = false;
    for (0..s.rows.len - s.history_end + s.visible_history) |y| {
        const i = s.index(y);
        const row = s.rows[i];
        const old = s.range(i, s.end);
        const next = s.range(i, endpoint);
        if (row.plain.len == 0 or std.meta.eql(old, next)) continue;
        if (!changed) try w.writeAll("\x1b7");
        changed = true;
        if (old != null) try w.print("\x1b[{d};1H\x1b[K{s}", .{ y + 1, row.styled });
        if (next) |span| {
            const part = slice(row.plain, span);
            if (part.text.len != 0) try w.print("\x1b[{d};{d}H\x1b[0;7m{s}\x1b[0m", .{ y + 1, part.col + 1, part.text });
        }
    }
    s.end = endpoint;
    if (changed) {
        try w.writeAll("\x1b8");
        try w.flush();
    }
}

pub fn copy(s: *Selection, w: *Writer) !bool {
    var text = Writer.Allocating.init(s.arena.allocator());
    var first = true;
    for (s.rows, 0..) |row, y| {
        const span = s.range(y, s.end) orelse continue;
        if (!first) try text.writer.writeByte('\n');
        first = false;
        try text.writer.writeAll(std.mem.trimEnd(u8, slice(row.plain, span).text, " "));
    }
    if (std.mem.trim(u8, text.written(), " \n").len == 0) return false;
    try w.writeAll("\x1b]52;c;");
    try std.base64.standard.Encoder.encodeWriter(w, text.written());
    try w.writeAll("\x1b\\");
    try w.flush();
    return true;
}

test "backward drag crosses history and live rows without copying escapes or half a glyph" {
    const t = std.testing;
    var s = try init(t.allocator, .{ .cols = 20, .rows = 3 }, .{ .row = 2, .col = 1 }, 2, 1, "\x1b_Gpayload\x1b\\\x1b[31mx界\x1b[0m\n", "\x1b]8;;https://example.org\x1b\\abc\x1b]8;;\x1b\\");
    defer s.deinit();
    var buf: [1024]u8 = undefined;
    var out = Writer.fixed(&buf);
    try s.paint(&out, .{ .row = 1, .col = 2 });
    try t.expect(std.mem.find(u8, out.buffered(), "\x1b[2;2H\x1b[0;7m界") != null);
    const before = out.end;
    try t.expect(try s.copy(&out));
    try t.expectEqualStrings("\x1b]52;c;55WMCmFi\x1b\\", out.buffered()[before..]);
    try s.paint(&out, null);
    try t.expect(std.mem.find(u8, out.buffered(), "payload") == null);
    try t.expect(std.mem.find(u8, out.buffered(), "\x1b[31mx界") != null);
}
