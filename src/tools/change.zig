//! What `m.read`, `m.write` and `m.edit` show the user while a script runs.
//!
//! The worker sends one line over the script's progress pipe (fd 3), apart
//! from the result the model reads. It's observational: a report that can't
//! be sent is dropped, and the file operation has already finished.

const std = @import("std");
const Allocator = std.mem.Allocator;
const linux = std.os.linux;
const posix = std.posix;

pub const Kind = enum { read, write, edit };

/// `old` and `new` are whole lines, starting at `line`. A read has neither,
/// and gives its last line in `end`.
pub const Change = struct {
    kind: Kind,
    path: []const u8,
    line: usize = 1,
    end: usize = 0,
    old: []const u8 = "",
    new: []const u8 = "",
};

/// Under PIPE_BUF, so parallel reports stay whole, and under the longest
/// progress line the parent accepts.
const max_report = 3500;
const max_line = 160;
const max_removed = 16;
const max_added = 24;

/// The replaced text widened to whole lines on both sides.
pub fn ofEdit(path: []const u8, before: []const u8, after: []const u8, at: usize, old_len: usize, new_len: usize) Change {
    const start = if (std.mem.findScalarLast(u8, before[0..at], '\n')) |i| i + 1 else 0;
    const rest = before[at + old_len ..];
    const tail = std.mem.findScalar(u8, rest, '\n') orelse rest.len;
    return .{
        .kind = .edit,
        .path = path,
        .line = 1 + std.mem.countScalar(u8, before[0..start], '\n'),
        .old = before[start .. at + old_len + tail],
        .new = after[start .. at + new_len + tail],
    };
}

fn split(arena: Allocator, text: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| try out.append(arena, line);
    return out.items;
}

/// Tabs separate fields, so content trades them for spaces.
fn appendField(out: *std.ArrayList(u8), arena: Allocator, text: []const u8, max: usize) !void {
    var end = @min(text.len, max);
    while (end > 0 and end < text.len and text[end] & 0xC0 == 0x80) end -= 1;
    for (text[0..end]) |c| switch (c) {
        '\t' => try out.appendSlice(arena, "    "),
        '\n', '\r' => {},
        else => try out.append(arena, c),
    };
    if (end < text.len) try out.appendSlice(arena, "…");
}

fn appendLines(out: *std.ArrayList(u8), arena: Allocator, sign: u8, lines: []const []const u8, limit: usize) !void {
    for (lines) |line| {
        const from = out.items.len;
        try out.appendSlice(arena, &.{ '\t', sign });
        try appendField(out, arena, line, max_line);
        if (out.items.len > limit) return out.shrinkRetainingCapacity(from);
    }
}

/// kind, pid, depth, line, end, path, removed, added, then signed lines.
pub fn encode(arena: Allocator, change: Change, depth: u8) ![]const u8 {
    var old: []const []const u8 = &.{};
    var new: []const []const u8 = &.{};
    var line = change.line;
    switch (change.kind) {
        .read => {},
        .write => if (change.new.len > 0) {
            new = try split(arena, if (std.mem.endsWith(u8, change.new, "\n")) change.new[0 .. change.new.len - 1] else change.new);
        },
        .edit => {
            old = try split(arena, change.old);
            new = try split(arena, change.new);
            // An anchor usually repeats lines it didn't change.
            while (old.len > 0 and new.len > 0 and std.mem.eql(u8, old[0], new[0])) {
                old = old[1..];
                new = new[1..];
                line += 1;
            }
            while (old.len > 0 and new.len > 0 and std.mem.eql(u8, old[old.len - 1], new[new.len - 1])) {
                old = old[0 .. old.len - 1];
                new = new[0 .. new.len - 1];
            }
        },
    }
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "{t}\t{d}\t{d}\t{d}\t{d}\t", .{ change.kind, linux.getpid(), depth, line, change.end });
    try appendField(&out, arena, change.path, 300);
    try out.print(arena, "\t{d}\t{d}", .{ old.len, new.len });
    try appendLines(&out, arena, '-', old[0..@min(old.len, max_removed)], max_report / 2);
    try appendLines(&out, arena, '+', new[0..@min(new.len, max_added)], max_report);
    return out.items;
}

/// Subagents report what they change, but not everything they read.
pub fn send(arena: Allocator, env: *const std.process.Environ.Map, change: Change) void {
    const depth = std.fmt.parseInt(u8, env.get("MCODE_AGENT_DEPTH") orelse "0", 10) catch 0;
    if (depth > 0 and change.kind == .read) return;
    // The script may have pointed fd 3 at a file of its own.
    const get_pipe_size = 1032;
    if (posix.errno(linux.fcntl(3, get_pipe_size, 0)) != .SUCCESS) return;
    const report = encode(arena, change, depth) catch return;
    const line = std.mem.concat(arena, u8, &.{ report, "\n" }) catch return;
    // Room for PIPE_BUF bytes means this write can't block the script.
    var fds = [_]posix.pollfd{.{ .fd = 3, .events = posix.POLL.OUT, .revents = 0 }};
    if ((posix.poll(&fds, 50) catch return) == 0 or fds[0].revents & posix.POLL.OUT == 0) return;
    _ = linux.write(3, line.ptr, line.len);
}

pub const Report = struct {
    kind: Kind,
    depth: u8,
    line: usize,
    end: usize,
    path: []const u8,
    removed: usize,
    added: usize,
    lines: []const u8,
    /// A language server's colours for the added lines, a byte for each of
    /// theirs. Not part of the report; whoever draws it asks.
    marks: []const u8 = "",

    /// Null for anything the worker wouldn't send; scripts can write here.
    pub fn parse(text: []const u8) ?Report {
        var fields = std.mem.splitScalar(u8, text, '\t');
        const kind = std.meta.stringToEnum(Kind, fields.first()) orelse return null;
        _ = std.fmt.parseInt(u32, fields.next() orelse return null, 10) catch return null;
        const depth = std.fmt.parseInt(u8, fields.next() orelse return null, 10) catch return null;
        const line = std.fmt.parseInt(u32, fields.next() orelse return null, 10) catch return null;
        const end = std.fmt.parseInt(u32, fields.next() orelse return null, 10) catch return null;
        const path = fields.next() orelse return null;
        const removed = std.fmt.parseInt(u32, fields.next() orelse return null, 10) catch return null;
        const added = std.fmt.parseInt(u32, fields.next() orelse return null, 10) catch return null;
        if (depth > 2 or path.len == 0) return null;
        const report: Report = .{ .kind = kind, .depth = depth, .line = line, .end = end, .path = path, .removed = removed, .added = added, .lines = fields.rest() };
        var minus: usize = 0;
        var plus: usize = 0;
        var it = report.iterator();
        while (it.next()) |row| {
            if (row.len == 0) return null;
            switch (row[0]) {
                '-' => minus += 1,
                '+' => plus += 1,
                else => return null,
            }
        }
        if (minus > @min(removed, max_removed) or plus > @min(added, max_added)) return null;
        return report;
    }

    pub fn iterator(r: *const Report) Iterator {
        return .{ .fields = std.mem.splitScalar(u8, r.lines, '\t'), .done = r.lines.len == 0 };
    }

    pub const Iterator = struct {
        fields: std.mem.SplitIterator(u8, .scalar),
        done: bool,

        pub fn next(it: *Iterator) ?[]const u8 {
            return if (it.done) null else it.fields.next();
        }
    };

    pub fn count(r: *const Report) usize {
        return if (r.lines.len == 0) 0 else 1 + std.mem.countScalar(u8, r.lines, '\t');
    }
};

test "an edit reports only the lines that changed, bounded and parseable" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const before = "one\ntwo\n\tthree\nfour\n";
    const after = "one\ntwo\n\t3\nextra\nfour\n";
    const report = Report.parse(try encode(a, ofEdit("a\tb", before, after, 4, 11, 13), 1)).?;
    try testing.expectEqualStrings("a    b", report.path);
    try testing.expectEqual(3, report.line);
    try testing.expectEqualStrings("-    three\t+    3\t+extra", report.lines);

    // Removing a whole line doesn't drag in the one after it.
    const gone = Report.parse(try encode(a, ofEdit("a", "x\ny\n", "y\n", 0, 2, 0), 0)).?;
    try testing.expectEqualStrings("-x", gone.lines);

    const big = try a.alloc(u8, 100_000);
    for (big, 0..) |*c, i| c.* = if (i % 500 == 499) '\n' else 'x';
    const text = try encode(a, .{ .kind = .write, .path = "big", .new = big }, 0);
    try testing.expect(text.len <= max_report);
    const wrote = Report.parse(text).?;
    try testing.expect(wrote.added == 200 and wrote.count() > 10 and wrote.count() < 200);

    for ([_][]const u8{ "", "edit\t1", "edit\t1\t9\t1\t0\tp\t0\t0", "edit\t1\t0\t1\t0\tp\t0\t0\t+x", "edit\t1\t0\t1\t0\tp\t1\t1\t?x" }) |bad|
        try testing.expect(Report.parse(bad) == null);
}
