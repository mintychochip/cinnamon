//! Diffs for Muse's own file tools. `muse exec --json` says which file a
//! tool touched but not what it wrote; the session log Muse keeps has the
//! call's arguments, and the result names the changed lines. Together they
//! make the same report `m.edit` and `m.write` send.
//!
//! Everything here is observational: anything missing or unfamiliar draws
//! no diff.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const change = @import("../tools/change.zig");

/// The log only grows, and the call being looked up was just written.
const tail_bytes = 4 * 1024 * 1024;

pub fn sessionsDir(arena: Allocator, env: *const std.process.Environ.Map) !?[]const u8 {
    if (env.get("XDG_DATA_HOME")) |data| if (data.len > 0)
        return try std.fs.path.join(arena, &.{ data, "muse", "sessions" });
    const home = env.get("HOME") orelse return null;
    return try std.fs.path.join(arena, &.{ home, ".local", "share", "muse", "sessions" });
}

/// Logs are filed by the day the session began: `YYYY/MM/DD/<id>/`.
pub fn findLog(arena: Allocator, io: Io, sessions: []const u8, session: []const u8) ?[]const u8 {
    return search(arena, io, sessions, session, 3) catch null;
}

fn search(arena: Allocator, io: Io, path: []const u8, session: []const u8, levels: u8) !?[]const u8 {
    if (levels == 0) {
        const log = try std.fs.path.join(arena, &.{ path, session, "session.jsonl" });
        Io.Dir.cwd().access(io, log, .{}) catch return null;
        return log;
    }
    var dir = try Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        const child = try std.fs.path.join(arena, &.{ path, entry.name });
        if (try search(arena, io, child, session, levels - 1)) |log| return log;
    }
    return null;
}

/// The reports for one finished `edit_file` or `write_file` call, ready for
/// `Output.childProgress`.
pub fn reports(arena: Allocator, io: Io, log: []const u8, call: []const u8, result: []const u8, depth: u8) []const []const u8 {
    return collect(arena, io, log, call, result, depth) catch &.{};
}

const Args = struct {
    path: []const u8,
    content: ?[]const u8 = null,
    find: ?[]const u8 = null,
    replace: ?[]const u8 = null,
    edits: []const Edit = &.{},

    const Edit = struct { find: []const u8, replace: []const u8 };
};

fn collect(arena: Allocator, io: Io, log: []const u8, call: []const u8, result: []const u8, depth: u8) ![]const []const u8 {
    const args = try arguments(arena, try readTail(arena, io, log), call) orelse return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    if (args.content) |content| {
        try out.append(arena, try change.encode(arena, .{ .kind = .write, .path = args.path, .new = content }, depth));
        return out.items;
    }
    // As the file is now, to widen a fragment to the whole lines around it.
    const file = Io.Dir.cwd().readFileAlloc(io, args.path, arena, .limited(tail_bytes)) catch "";
    const single = [_]Args.Edit{.{ .find = args.find orelse "", .replace = args.replace orelse "" }};
    const edits: []const Args.Edit = if (args.edits.len > 0) args.edits else if (args.find != null) &single else &.{};
    for (edits, 0..) |edit, i| {
        const line = changedLine(result, i) orelse continue;
        try out.append(arena, try change.encode(arena, widen(arena, args.path, file, line, edit), depth));
    }
    return out.items;
}

fn readTail(arena: Allocator, io: Io, path: []const u8) ![]const u8 {
    const file = try Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const size = (try file.stat(io)).size;
    const buffer = try arena.alloc(u8, @intCast(@min(size, tail_bytes)));
    const got = try file.readPositionalAll(io, buffer, size - buffer.len);
    return buffer[0..got];
}

/// Newest first, since that's where the call is.
fn arguments(arena: Allocator, log: []const u8, call: []const u8) !?Args {
    const Call = struct { call_id: []const u8 = "", args: []const u8 = "" };
    const Record = struct { payload: struct { event: struct { tool_calls: []const Call } } };
    var lines = std.mem.splitBackwardsScalar(u8, log, '\n');
    while (lines.next()) |line| {
        if (std.mem.find(u8, line, call) == null or std.mem.find(u8, line, "\"tool_calls\"") == null) continue;
        const record = std.json.parseFromSliceLeaky(Record, arena, line, .{ .ignore_unknown_fields = true }) catch continue;
        for (record.payload.event.tool_calls) |c| {
            if (!std.mem.eql(u8, c.call_id, call)) continue;
            return try std.json.parseFromSliceLeaky(Args, arena, c.args, .{ .ignore_unknown_fields = true });
        }
    }
    return null;
}

/// Where edit `index` landed. One edit reads `changed lines: lines 9-12`,
/// several read `changed lines:` and then `1: lines 2-4` on their own rows.
fn changedLine(result: []const u8, index: usize) ?usize {
    const marker = "changed lines:";
    var rows = std.mem.splitScalar(u8, result[(std.mem.find(u8, result, marker) orelse return null) + marker.len ..], '\n');
    var row = std.mem.trim(u8, rows.first(), " ");
    if (row.len == 0) {
        for (0..index) |_| _ = rows.next() orelse return null;
        row = rows.next() orelse return null;
        row = row[(std.mem.find(u8, row, ": ") orelse return null) + 2 ..];
    } else if (index > 0) return null;
    const number = std.mem.cutPrefix(u8, row, "lines ") orelse std.mem.cutPrefix(u8, row, "line ") orelse return null;
    var end: usize = 0;
    while (end < number.len and std.ascii.isDigit(number[end])) end += 1;
    return std.fmt.parseInt(u32, number[0..end], 10) catch null;
}

/// Whole lines when the replacement is still where the result put it, and
/// otherwise just the two fragments.
fn widen(arena: Allocator, path: []const u8, file: []const u8, line: usize, edit: Args.Edit) change.Change {
    const fragments: change.Change = .{ .kind = .edit, .path = path, .line = line, .old = edit.find, .new = edit.replace };
    if (edit.replace.len == 0) return fragments;
    var start: usize = 0;
    for (1..line) |_| start = 1 + (std.mem.findScalarPos(u8, file, start, '\n') orelse return fragments);
    const at = std.mem.findPos(u8, file, start, edit.replace) orelse return fragments;
    if (std.mem.findScalar(u8, file[start..at], '\n') != null) return fragments;
    const before = std.mem.concat(arena, u8, &.{ file[0..at], edit.find, file[at + edit.replace.len ..] }) catch return fragments;
    // A trailing newline would widen both sides by a line they share.
    const drop = @intFromBool(std.mem.endsWith(u8, edit.find, "\n") and std.mem.endsWith(u8, edit.replace, "\n"));
    return change.ofEdit(path, before, file, at, edit.find.len - drop, edit.replace.len - drop);
}

test "a logged Muse edit becomes numbered diff reports" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    // As Muse logs a call, and as its results word the changed lines.
    const log =
        \\{"payload":{"event":{"kind":"assistant_tool_calls_committed","tool_calls":[{"call_id":"c1","name":"edit_file","args":"{\"path\":\"n.txt\",\"edits\":[{\"find\":\"2\\n3\\n\",\"replace\":\"2\\nTHREE\\n\"}]}"}]}}}
        \\{"payload":{"text":"c1 tool_calls, but not a call"}}
    ;
    const args = (try arguments(a, log, "c1")).?;
    try testing.expectEqualStrings("n.txt", args.path);
    try testing.expectEqual(null, try arguments(a, log, "c2"));

    try testing.expectEqual(9, changedLine("edited\nchanged lines: lines 9-12\n--- original", 0).?);
    try testing.expectEqual(1, changedLine("edited\nchanged lines: line 1\n", 0).?);
    const many = "edited 2 blocks; changed lines:\n1: lines 2-4\n2: lines 24-26";
    try testing.expectEqual(2, changedLine(many, 0).?);
    try testing.expectEqual(24, changedLine(many, 1).?);
    try testing.expectEqual(null, changedLine(many, 2));

    const report = change.Report.parse(try change.encode(a, widen(a, "n.txt", "1\n2\nTHREE\n4\n", 2, args.edits[0]), 0)).?;
    try testing.expectEqual(3, report.line);
    try testing.expectEqualStrings("-3\t+THREE", report.lines);

    // A fragment inside a line shows the line it was part of.
    const inside = change.Report.parse(try change.encode(a, widen(a, "a", "x\nconst n = 2;\n", 2, .{ .find = "1", .replace = "2" }), 0)).?;
    try testing.expectEqualStrings("-const n = 1;\t+const n = 2;", inside.lines);
}
