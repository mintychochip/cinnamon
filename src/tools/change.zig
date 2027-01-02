//! What `m.read`, `m.write` and `m.edit` show the user while a script runs.
//!
//! The worker sends one line over the script's progress pipe (fd 3), apart
//! from the result the model reads. It's observational: a report that can't
//! be sent is dropped, and the file operation has already finished.

const std = @import("std");
const platform = @import("platform");
const posix = platform.posix;
const Allocator = std.mem.Allocator;

const linux = @import("platform").linux;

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
/// Context lines kept beside internal unchanged gaps in a multi-hunk edit.
const context_lines = 1;
/// Max edit distance for Myers diffing before falling back to a flat block.
const max_diff_d = 128;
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

const Op = enum { keep, del, ins };

/// Bounded Myers O(ND) diff on line slices. Returns null when the slices
/// exceed the distance or size budget so callers fall back to a flat block.
fn myersDiff(arena: Allocator, old: []const []const u8, new: []const []const u8) !?[]const Op {
    const n = old.len;
    const m = new.len;
    if (n + m > 4096) return null;
    const old_h = try arena.alloc(u64, n);
    for (old, 0..) |s, i| old_h[i] = std.hash.Wyhash.hash(0, s);
    const new_h = try arena.alloc(u64, m);
    for (new, 0..) |s, i| new_h[i] = std.hash.Wyhash.hash(0, s);

    const max_d: usize = @min(@as(usize, max_diff_d), n + m);
    const off: isize = @intCast(max_d);
    const v = try arena.alloc(isize, 2 * max_d + 1);
    @memset(v, 0);

    var trace: std.ArrayList([]const isize) = .empty;
    var found: ?usize = null;
    outer: for (0..max_d + 1) |d| {
        const di: isize = @intCast(d);
        const snap_start: usize = @intCast(off - di);
        const snap_len = 2 * d + 1;
        const snap = try arena.alloc(isize, snap_len);
        @memcpy(snap, v[snap_start .. snap_start + snap_len]);
        try trace.append(arena, snap);

        var k: isize = -di;
        while (k <= di) : (k += 2) {
            const idx: usize = @intCast(k + off);
            var x: isize = if (k == -di or (k != di and v[idx - 1] < v[idx + 1]))
                v[idx + 1]
            else
                v[idx - 1] + 1;
            var y: isize = x - k;
            while (x >= 0 and y >= 0 and @as(usize, @intCast(x)) < n and @as(usize, @intCast(y)) < m) {
                const ux: usize = @intCast(x);
                const uy: usize = @intCast(y);
                if (old_h[ux] != new_h[uy] or !std.mem.eql(u8, old[ux], new[uy])) break;
                x += 1;
                y += 1;
            }
            v[idx] = x;
            if (@as(usize, @intCast(x)) >= n and @as(usize, @intCast(y)) >= m) {
                found = d;
                break :outer;
            }
        }
    }
    const final_d = found orelse return null;

    var ops: std.ArrayList(Op) = .empty;
    var x: isize = @intCast(n);
    var y: isize = @intCast(m);
    var d = final_d;
    while (true) {
        const di: isize = @intCast(d);
        const prev = trace.items[d];
        const k: isize = x - y;
        if (d > 0) {
            const down = k == -di or (k != di and prev[@intCast(k - 1 + di)] < prev[@intCast(k + 1 + di)]);
            const prev_k: isize = if (down) k + 1 else k - 1;
            const prev_x: isize = prev[@intCast(prev_k + di)];
            const prev_y: isize = prev_x - prev_k;
            while (x > prev_x and y > prev_y) {
                try ops.append(arena, .keep);
                x -= 1;
                y -= 1;
            }
            if (x == prev_x) {
                try ops.append(arena, .ins);
                y -= 1;
            } else {
                try ops.append(arena, .del);
                x -= 1;
            }
            d -= 1;
        } else {
            while (x > 0 and y > 0) {
                try ops.append(arena, .keep);
                x -= 1;
                y -= 1;
            }
            break;
        }
    }
    std.mem.reverse(Op, ops.items);
    return ops.items;
}

const PendingRow = struct {
    sign: u8,
    text: []const u8,
    gap: usize = 0,
};

fn appendPending(out: *std.ArrayList(u8), arena: Allocator, row: PendingRow) !usize {
    const from = out.items.len;
    if (row.sign == '@') {
        try out.print(arena, "\t@{d}", .{row.gap});
    } else {
        try out.appendSlice(arena, &.{ '\t', row.sign });
        try appendField(out, arena, row.text, max_line);
    }
    return from;
}

/// kind, pid, depth, line, end, path, removed, added, then signed lines.
pub fn encode(arena: Allocator, change: Change, depth: u8) ![]const u8 {
    var old: []const []const u8 = &.{};
    var new: []const []const u8 = &.{};
    var line = change.line;
    var ops: ?[]const Op = null;
    var removed_count: usize = 0;
    var added_count: usize = 0;
    switch (change.kind) {
        .read => {},
        .write => if (change.new.len > 0) {
            new = try split(arena, if (std.mem.endsWith(u8, change.new, "\n")) change.new[0 .. change.new.len - 1] else change.new);
            added_count = new.len;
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
            if (old.len > 0 and new.len > 0) {
                ops = try myersDiff(arena, old, new);
            }
            if (ops) |script| {
                for (script) |op| switch (op) {
                    .keep => {},
                    .del => removed_count += 1,
                    .ins => added_count += 1,
                };
            } else {
                removed_count = old.len;
                added_count = new.len;
            }
        },
    }
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "{t}\t{d}\t{d}\t{d}\t{d}\t", .{ change.kind, linux.getpid(), depth, line, change.end });
    try appendField(&out, arena, change.path, 300);
    try out.print(arena, "\t{d}\t{d}", .{ removed_count, added_count });
    if (change.kind == .edit) if (ops) |script| {
        // Emit minimal hunks with context around internal unchanged gaps.
        // Buffer context/gap rows so truncation never leaves dangling markers.
        var pending: std.ArrayList(PendingRow) = .empty;
        var oi: usize = 0;
        var ni: usize = 0;
        var shown_del: usize = 0;
        var shown_add: usize = 0;
        var idx: usize = 0;
        while (idx < script.len) {
            if (script[idx] == .keep) {
                const start = idx;
                while (idx < script.len and script[idx] == .keep) : (idx += 1) {}
                const run = idx - start;
                if (run <= 2 * context_lines + 1) {
                    for (0..run) |k| {
                        try pending.append(arena, .{ .sign = ' ', .text = old[oi + k] });
                    }
                } else {
                    for (0..context_lines) |k| {
                        try pending.append(arena, .{ .sign = ' ', .text = old[oi + k] });
                    }
                    try pending.append(arena, .{ .sign = '@', .text = "", .gap = run - 2 * context_lines });
                    for (run - context_lines..run) |k| {
                        try pending.append(arena, .{ .sign = ' ', .text = old[oi + k] });
                    }
                }
                oi += run;
                ni += run;
                continue;
            }
            const op = script[idx];
            idx += 1;
            const text = if (op == .del) old[oi] else new[ni];
            if (op == .del) oi += 1 else ni += 1;
            if (op == .del and shown_del >= max_removed) continue;
            if (op == .ins and shown_add >= max_added) continue;
            if (shown_del >= max_removed and shown_add >= max_added) break;
            const checkpoint = out.items.len;
            var fits = true;
            for (pending.items) |row| {
                _ = try appendPending(&out, arena, row);
                if (out.items.len > max_report) {
                    fits = false;
                    break;
                }
            }
            if (fits) {
                _ = try appendPending(&out, arena, .{ .sign = if (op == .del) '-' else '+', .text = text });
                if (out.items.len > max_report) fits = false;
            }
            if (!fits) {
                out.shrinkRetainingCapacity(checkpoint);
                break;
            }
            pending.clearRetainingCapacity();
            if (op == .del) shown_del += 1 else shown_add += 1;
        }
        return out.items;
    };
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
    const depth = std.fmt.parseInt(u8, env.get("SAIREN_AGENT_DEPTH") orelse "0", 10) catch 0;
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
    // Unit tests run inside Sairen can inherit the parent script's pipe.
    // Their fixture edits aren't changes made by the running agent.
    if (@import("builtin").is_test) return;
    // The script may have pointed fd 3 at a file of its own.
    const get_pipe_size = 1032;
    if (!@import("platform").is_windows and posix.errno(linux.fcntl(3, get_pipe_size, 0)) != .SUCCESS) return;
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
                ' ' => if (kind != .edit) return null,
                '@' => {
                    if (kind != .edit) return null;
                    const skip = std.fmt.parseInt(u32, row[1..], 10) catch return null;
                    if (skip == 0) return null;
                },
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
        var shown: usize = 0;
        var it = r.iterator();
        while (it.next()) |row| {
            if (row.len > 0 and (row[0] == '-' or row[0] == '+')) shown += 1;
        }
        return (r.removed + r.added) -| shown;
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

    for ([_][]const u8{ "", "edit\t1", "edit\t1\t9\t1\t0\tp\t0\t0", "edit\t1\t0\t1\t0\tp\t0\t0\t+x", "edit\t1\t0\t1\t0\tp\t1\t1\t?x", "edit\t1\t0\t1\t0\tp\t0\t0\t@0", "write\t1\t0\t1\t0\tp\t0\t1\t ctx", "write\t1\t0\t1\t0\tp\t0\t1\t@2" }) |bad|
        try testing.expect(Report.parse(bad) == null);
}

test "a multi-hunk edit reports only real changes with context and gap markers" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    // Two small edits separated by 5 unchanged lines collapse the middle into @3.
    const before = "old1\nkeep1\nkeep2\nkeep3\nkeep4\nkeep5\nold2\n";
    const after = "new1\nkeep1\nkeep2\nkeep3\nkeep4\nkeep5\nnew2\n";
    const report = Report.parse(try encode(a, .{ .kind = .edit, .path = "a.zig", .line = 10, .old = before, .new = after }, 0)).?;
    try testing.expectEqual(@as(usize, 2), report.removed);
    try testing.expectEqual(@as(usize, 2), report.added);
    try testing.expectEqual(@as(usize, 0), report.hidden());
    try testing.expectEqualStrings("-old1\t+new1\t keep1\t@3\t keep5\t-old2\t+new2", report.lines);

    // Two small edits separated by 2 unchanged lines keep them inline (no gap line).
    const before_close = "a1\nc1\nc2\na2\n";
    const after_close = "b1\nc1\nc2\nb2\n";
    const close = Report.parse(try encode(a, .{ .kind = .edit, .path = "a.zig", .line = 1, .old = before_close, .new = after_close }, 0)).?;
    try testing.expectEqual(@as(usize, 2), close.removed);
    try testing.expectEqual(@as(usize, 2), close.added);
    try testing.expectEqualStrings("-a1\t+b1\t c1\t c2\t-a2\t+b2", close.lines);

    // Shifted wrapper edit (like the instance_container screenshot) finds exact minimal diff.
    const wrap_before =
        \\    self.chunks_lock.unlock(self.base.io);
        \\    _ = try put;
        \\    self.chunk_grid[idx] = chunk;
        \\    chunk.finishTickable();
        \\    /// gen
        \\    pub fn generator() void {}
        \\    return self.generator_;
        \\    /// end
    ;
    const wrap_after =
        \\    if (put) |_| {
        \\        self.chunk_grid[idx] = chunk;
        \\    } else |_| {}
        \\    self.chunks_lock.unlock(self.base.io);
        \\    _ = try put;
        \\    chunk.finishTickable();
        \\    /// gen
        \\    pub fn generator() void {}
        \\    return self.generator_;
        \\    /// end2
    ;
    const wrapped = Report.parse(try encode(a, .{ .kind = .edit, .path = "src/instance/instance_container.zig", .line = 402, .old = wrap_before, .new = wrap_after }, 0)).?;
    try testing.expectEqual(@as(usize, 2), wrapped.removed);
    try testing.expectEqual(@as(usize, 4), wrapped.added);
    try testing.expectEqual(@as(usize, 0), wrapped.hidden());
    try testing.expect(std.mem.find(u8, wrapped.lines, "@2") != null);
    try testing.expect(std.mem.find(u8, wrapped.lines, "pub fn generator") == null);

    // Large >128-line edits must not overflow `max_d`.
    var big_old: std.ArrayList(u8) = .empty;
    var big_new: std.ArrayList(u8) = .empty;
    try big_old.appendSlice(a, "old_head\n");
    try big_new.appendSlice(a, "new_head\n");
    for (0..180) |i| {
        try big_old.print(a, "keep {d}\n", .{i});
        try big_new.print(a, "keep {d}\n", .{i});
    }
    try big_old.appendSlice(a, "old_tail\n");
    try big_new.appendSlice(a, "new_tail\n");
    const big = Report.parse(try encode(a, .{ .kind = .edit, .path = "big.zig", .line = 402, .old = big_old.items, .new = big_new.items }, 0)).?;
    try testing.expectEqual(@as(usize, 2), big.removed);
    try testing.expectEqual(@as(usize, 2), big.added);
    try testing.expect(std.mem.find(u8, big.lines, "@178") != null);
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
