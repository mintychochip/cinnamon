//! What `m.read`, `m.write` and `m.edit` show the user while a script runs.
//!
//! The worker sends one line over the script's progress pipe (fd 3), apart
//! from the result the model reads. It's observational: a report that can't
//! be sent is dropped, and the file operation has already finished.

const std = @import("std");
const Allocator = std.mem.Allocator;
const linux = @import("platform").linux;
const posix = @import("platform").posix;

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
    /// Whether `old` is all there was. The terminal never shows what a
    /// write replaced, but core/stakes.zig and core/similar.zig use it.
    before: enum { known, missing, unknown } = .known,

    /// What a write is about to replace. A file that's long, or isn't
    /// a plain one, stays unknown rather than holding the write up.
    pub fn recall(c: *Change, arena: Allocator, io: std.Io) void {
        c.before = .unknown;
        const stat = std.Io.Dir.cwd().statFile(io, c.path, .{}) catch |err| {
            if (err == error.FileNotFound) c.before = .missing;
            return;
        };
        if (stat.kind != .file) return;
        c.old = std.Io.Dir.cwd().readFileAlloc(io, c.path, arena, .limited(1024 * 1024)) catch return;
        c.before = .known;
    }
};

/// Under PIPE_BUF, so parallel reports stay whole, and under the longest
/// progress line the parent accepts.
const max_report = 3500;
const max_line = 160;
const max_removed = 16;
const max_added = 24;
/// A longer write shows this many lines from each end, around a gap.
const write_edge = 3;
/// Lines of a write worth keeping to unfold later.
const max_whole = 2000;
/// The largest written file read back to show a report in full.
pub const max_report_file_bytes = 256 * 1024;
const send_wait_ms = 50;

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

/// Tabs separate fields, so content trades them for spaces. `max` bounds
/// the bytes that come out, before the ellipsis.
pub fn appendField(out: *std.ArrayList(u8), arena: Allocator, text: []const u8, max: usize) !void {
    var end: usize = 0;
    var size: usize = 0;
    while (end < text.len) : (end += 1) {
        size += if (text[end] == '\t') 4 else 1;
        if (size > max) break;
    }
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
    // A gap that hid a single line would take the row it saved.
    if (change.kind == .write and new.len > 2 * write_edge + 1) {
        try appendLines(&out, arena, '+', new[0..write_edge], max_report);
        try appendLines(&out, arena, '+', new[new.len - write_edge ..], max_report);
    } else try appendLines(&out, arena, '+', new[0..@min(new.len, max_added)], max_report);
    return out.items;
}

/// One hunk of a diff, for `/diff`. What it shows is how `full` begins, so
/// a long one can unfold in place.
pub fn hunk(arena: Allocator, path: []const u8, line: usize, old: []const []const u8, new: []const []const u8) !struct { text: []const u8, full: []const u8 } {
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "edit\t0\t0\t{d}\t0\t", .{line});
    try appendField(&out, arena, path, 300);
    try out.print(arena, "\t{d}\t{d}", .{ old.len, new.len });
    const all = std.math.maxInt(usize);
    try appendLines(&out, arena, '-', old[0..@min(old.len, max_removed)], all);
    if (old.len <= max_removed) try appendLines(&out, arena, '+', new[0..@min(new.len, max_added)], all);
    var full: std.ArrayList(u8) = .empty;
    if ((old.len > max_removed or new.len > max_added) and old.len + new.len <= max_whole) {
        try appendLines(&full, arena, '-', old, all);
        try appendLines(&full, arena, '+', new, all);
    }
    return .{ .text = out.items, .full = if (full.items.len > 0) full.items[1..] else "" };
}

/// Subagents report what they change, but not everything they read. The
/// `seen` report still goes out at any depth, since each agent follows
/// its own reads and the parent ignores a depth that isn't its own.
pub fn send(arena: Allocator, io: std.Io, env: *const std.process.Environ.Map, change: Change) void {
    const depth = std.fmt.parseInt(u8, env.get("CINNAMON_AGENT_DEPTH") orelse "0", 10) catch 0;
    if (@import("../core/seen.zig").report(arena, io, change, depth) catch null) |line| sendLine(arena, line);
    if (depth > 0 and change.kind == .read) return;
    sendLine(arena, encode(arena, change, depth) catch return);
    if (change.kind == .read) return;
    sendLine(arena, @import("../core/stakes.zig").report(arena, change, depth) catch return);
    // Without the old text, everything in the file would pass for new.
    if (change.before == .unknown) return;
    const added = @import("../core/similar.zig").report(arena, change.path, change.old, change.new, depth, linux.getpid()) catch return;
    var lines = std.mem.tokenizeScalar(u8, added, '\n');
    while (lines.next()) |line| sendLine(arena, line);
}

/// One report on the script's progress pipe, or nothing if it isn't there.
pub fn sendLine(arena: Allocator, report: []const u8) void {
    // The script may have pointed fd 3 at a file of its own.
    const get_pipe_size = 1032;
    if (posix.errno(linux.fcntl(3, get_pipe_size, 0)) != .SUCCESS) return;
    const line = std.mem.concat(arena, u8, &.{ report, "\n" }) catch return;
    // Room for PIPE_BUF bytes means this write can't block the script.
    var fds = [_]posix.pollfd{.{ .fd = 3, .events = posix.POLL.OUT, .revents = 0 }};
    if ((posix.poll(&fds, send_wait_ms) catch return) == 0 or fds[0].revents & posix.POLL.OUT == 0) return;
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

    /// The same write with every line in it, from the file's text. Null
    /// when nothing is hidden, it's too long to keep, or the text isn't
    /// what the report describes any more.
    pub fn whole(r: *const Report, arena: Allocator, text: []const u8) !?Report {
        if (r.kind != .write or r.removed != 0 or r.hidden() == 0 or r.added > max_whole) return null;
        const lines = try split(arena, if (std.mem.endsWith(u8, text, "\n")) text[0 .. text.len - 1] else text);
        if (lines.len != r.added) return null;
        var out: std.ArrayList(u8) = .empty;
        try appendLines(&out, arena, '+', lines, std.math.maxInt(usize));
        var full = r.*;
        full.lines = out.items[1..];
        const head, const tail = r.ends();
        if (!std.mem.startsWith(u8, full.lines, head) or full.lines[head.len] != '\t' or !std.mem.endsWith(u8, full.lines, tail)) return null;
        return full;
    }

    /// The lines on either side of the gap; the second keeps its tab.
    fn ends(r: *const Report) struct { []const u8, []const u8 } {
        var at: usize = 0;
        for (0..r.gap()) |i| at = std.mem.findScalarPos(u8, r.lines, at + @intFromBool(i > 0), '\t') orelse r.lines.len;
        return .{ r.lines[0..at], r.lines[at..] };
    }

    /// This report's share of `whole`'s marks, one per byte of its lines.
    pub fn endMarks(r: *const Report, arena: Allocator, marks: []const u8) ![]const u8 {
        const head, const tail = r.ends();
        // Every line has a sign, and a tab beside all but the first.
        const before = head.len + 1 -| 2 * r.gap();
        const after = tail.len -| 2 * (r.count() - r.gap());
        if (marks.len < before + after) return "";
        return std.mem.concat(arena, u8, &.{ marks[0..before], marks[marks.len - after ..] });
    }

    /// Changed lines the report leaves out.
    pub fn hidden(r: *const Report) usize {
        return r.removed + r.added - r.count();
    }

    /// How many shown lines come before the hidden ones: a write's lines
    /// go on after them, and an edit's stop there.
    pub fn gap(r: *const Report) usize {
        return if (r.kind == .write) @min(write_edge, r.count()) else r.count();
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
    try testing.expect(wrote.added == 200 and wrote.count() == 6 and wrote.gap() == 3 and wrote.hidden() == 194);

    // Both ends of a write, and all of it when the gap would save nothing.
    const long = Report.parse(try encode(a, .{ .kind = .write, .path = "a", .new = "1\n2\n3\n4\n5\n6\n7\n8\n" }, 0)).?;
    try testing.expectEqualStrings("+1\t+2\t+3\t+6\t+7\t+8", long.lines);
    const whole = (try long.whole(a, "1\n2\n3\n4\n5\n6\n7\n8\n")).?;
    try testing.expectEqualStrings("+1\t+2\t+3\t+4\t+5\t+6\t+7\t+8", whole.lines);
    try testing.expectEqual(0, whole.hidden());
    try testing.expectEqualStrings("abcfgh", try long.endMarks(a, "abcdefgh"));
    for ([_][]const u8{ "", "1\n2\n3\n", "1\n2\n3\n4\n5\n6\n7\nnew\n", "1\n2\n30\n4\n5\n6\n7\n8\n" }) |moved|
        try testing.expectEqual(null, try long.whole(a, moved));
    const short = Report.parse(try encode(a, .{ .kind = .write, .path = "a", .new = "1\n2\n3\n4\n5\n6\n7\n" }, 0)).?;
    try testing.expect(short.count() == 7 and short.hidden() == 0);
    // Tabs widen, and the last lines still have to fit.
    const tabs = try a.alloc(u8, 10_000);
    for (tabs, 0..) |*c, i| c.* = if (i % 500 == 499) '\n' else '\t';
    try testing.expectEqual(6, Report.parse(try encode(a, .{ .kind = .write, .path = "a", .new = tabs }, 0)).?.count());

    for ([_][]const u8{ "", "edit\t1", "edit\t1\t9\t1\t0\tp\t0\t0", "edit\t1\t0\t1\t0\tp\t0\t0\t+x", "edit\t1\t0\t1\t0\tp\t1\t1\t?x" }) |bad|
        try testing.expect(Report.parse(bad) == null);
}

test "a diff's hunk shows how it begins and unfolds to all of it" {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const added = Report.parse((try hunk(a, "a", 3, &.{}, &.{ "x", "" })).text).?;
    try testing.expect(added.removed == 0 and added.line == 3);
    try testing.expectEqualStrings("+x\t+", added.lines);
    const olds: [64][]const u8 = @splat("old");
    const news: [64][]const u8 = @splat("new");
    for ([_][2]usize{ .{ 20, 5 }, .{ 2, 40 } }) |size| {
        const card = try hunk(a, "a", 1, olds[0..size[0]], news[0..size[1]]);
        const report = Report.parse(card.text).?;
        try testing.expect(report.hidden() > 0 and std.mem.startsWith(u8, card.full, report.lines));
        try testing.expectEqual(size[0] + size[1], 1 + std.mem.countScalar(u8, card.full, '\t'));
    }
}
