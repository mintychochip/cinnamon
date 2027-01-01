//! Owned by the active goal, not a turn arena or a replaceable task list.
const std = @import("std");

const artifact = @import("artifact.zig");
const criteria = @import("criteria.zig");

const Checks = @This();
const Str = []const u8;
pub const limit = 8;
pub const Status = enum { missing, failed, stale, passed, oversized, artifact_unverified, trivial };
const Check = struct {
    criterion: Str = "", // borrows the goal's owned objective
    status: Status = .missing,
    target: ?artifact.Target = null,
    initial: ?artifact.Digest = null,
    verified: ?artifact.Digest = null,
    command: [384]u8 = undefined,
    len: usize = 0,
};
items: [limit]Check = @splat(.{}),
count: usize = 0,
overflow: bool = false,
semantic: bool = false,
feedback: ?Feedback = null,

pub const Feedback = struct {
    index: usize, // one-based, like goalN
    reason: Reason,

    pub const Reason = enum { weak, gap };

    pub fn text(f: Feedback) Str {
        return if (f.reason == .weak) "weak check" else "report gap";
    }
};

pub fn init(objective: Str) Checks {
    return parse(objective, false);
}

pub fn parse(objective: Str, natural: bool) Checks {
    var checks: Checks = .{};
    var parts: [limit]Str = undefined;
    if (natural) {
        checks.count = criteria.split(objective, &parts) orelse return .{ .overflow = true };
    } else {
        var lines = std.mem.tokenizeAny(u8, objective, ";\n");
        while (lines.next()) |line| {
            const text = std.mem.trim(u8, line, " \t\r");
            if (text.len == 0) continue;
            if (checks.count == limit) return .{ .overflow = true };
            parts[checks.count] = text;
            checks.count += 1;
        }
    }
    for (parts[0..checks.count], 0..) |part, i| {
        checks.items[i].criterion = part;
        checks.items[i].target = artifact.target(part);
    }
    return checks;
}

/// Sample once, before any agent command. The baseline belongs to the
/// objective, not a turn or an individual check.
pub fn capture(c: *Checks, io: std.Io) void {
    for (c.items[0..c.count]) |*item| if (item.target) |target| {
        if (item.initial == null) item.initial = artifact.digest(io, target.path);
    };
}

pub fn validate(c: *Checks, io: std.Io) void {
    for (c.items[0..c.count]) |*item| {
        if (item.status != .passed) continue;
        const target = item.target orelse continue;
        const now = artifact.sample(io, target.path);
        if (item.initial == null or item.verified == null or !artifact.satisfied(target, artifact.decode(item.initial.?), now)) {
            item.status = .artifact_unverified;
        } else if (!std.mem.eql(u8, &item.verified.?, &artifact.encode(now))) {
            item.status = .stale;
        }
    }
}

pub fn invalidate(c: *Checks) void {
    for (c.items[0..c.count]) |*item| if (item.status == .passed) {
        item.status = .stale;
    };
}

pub fn record(c: *Checks, label: Str, rc: u8, command: Str) void {
    if (label.len != 5 or !std.mem.startsWith(u8, label, "goal") or label[4] < '1' or label[4] > '0' + c.count) return;
    const item = &c.items[label[4] - '1'];
    item.verified = null;
    item.status = .failed;
    if (rc != 0) return;
    // A file check worker sampled the output synchronously at command exit,
    // before the script could overwrite the tested file.
    var cmd = command;
    if (item.target != null) {
        const n = @sizeOf(artifact.Digest);
        if (command.len <= n or command[n] != '\t') {
            item.status = .artifact_unverified;
            return;
        }
        item.verified = command[0..n].*;
        cmd = command[n + 1 ..];
    }
    if (cmd.len == 0 or cmd.len > item.command.len or !std.unicode.utf8ValidateSlice(cmd)) {
        item.status = .oversized;
        return;
    }
    if (c.semantic) {
        var words = std.mem.tokenizeScalar(u8, cmd, ' ');
        const name = std.fs.path.basename(words.next() orelse "");
        for ([_]Str{ "true", ":", "echo", "printf", "" }) |noop| if (std.mem.eql(u8, name, noop)) {
            item.status = .trivial;
            return;
        };
    }
    @memcpy(item.command[0..cmd.len], cmd);
    item.len = cmd.len;
    item.status = .passed;
}

pub fn missing(c: *const Checks) ?usize {
    for (c.items[0..c.count], 1..) |item, n| if (item.status != .passed) return n;
    return null;
}

pub fn summary(c: *const Checks, arena: std.mem.Allocator) !Str {
    if (c.overflow or c.count == 0) return arena.dupe(u8, "\nEvidence mode needs 1-8 criteria; reset /goal with fewer or nonempty clauses.");
    var out: std.Io.Writer.Allocating = .init(arena);
    errdefer out.deinit();
    for (c.items[0..c.count], 1..) |item, n| try out.writer.print("\ngoal{d} [{t}]: {s}", .{ n, item.status, item.criterion });
    if (c.feedback) |f| try out.writer.print("\nLast review — goal{d}: {s}. {s}", .{ f.index, f.text(), if (f.reason == .weak) "Exercise the requested behavior, not just a prerequisite." else "Explain the observed outcome and any remaining limitation." });
    return out.toOwnedSlice();
}

pub const Entry = struct {
    criterion: Str,
    command: Str,

    /// Only applicable after validate: a literal test for the same path,
    /// never a proxy for a broader behavioral requirement.
    pub fn direct(e: Entry) bool {
        const target = artifact.target(e.criterion) orelse return false;
        var words = std.mem.tokenizeScalar(u8, e.command, ' ');
        if (!std.mem.eql(u8, words.next() orelse return false, "test")) return false;
        if (target.action == .remove and !std.mem.eql(u8, words.next() orelse return false, "!")) return false;
        const flag = words.next() orelse return false;
        if (!std.mem.eql(u8, flag, "-e") and !std.mem.eql(u8, flag, "-f") and !std.mem.eql(u8, flag, "-s")) return false;
        return std.mem.eql(u8, words.next() orelse return false, target.path) and words.next() == null;
    }
};

pub fn allDirect(c: *const Checks) bool {
    if (c.count == 0 or c.overflow) return false;
    for (c.items[0..c.count]) |*item| {
        if (item.status != .passed or item.verified == null) return false;
        const entry: Entry = .{ .criterion = item.criterion, .command = item.command[0..item.len] };
        if (!entry.direct()) return false;
    }
    return true;
}

pub const ReviewInput = struct { entries: []const Entry, report: ?Str, updates: Str = "", clarified: Str = "" };

pub fn payload(c: *const Checks, arena: std.mem.Allocator, report: Str, updates: Str) !Str {
    return c.payloadWith(arena, report, updates, "");
}

pub fn payloadWith(c: *const Checks, arena: std.mem.Allocator, report: Str, updates: Str, clarified: Str) !Str {
    if (c.overflow or c.count == 0 or c.missing() != null) return error.Incomplete;
    var entries: [limit]Entry = undefined;
    for (c.items[0..c.count], 0..) |*item, i| entries[i] = .{ .criterion = item.criterion, .command = item.command[0..item.len] };
    if (c.semantic or updates.len != 0 or clarified.len != 0)
        return std.json.Stringify.valueAlloc(arena, ReviewInput{ .entries = entries[0..c.count], .report = if (c.semantic) report else null, .updates = updates, .clarified = clarified }, .{});
    return std.json.Stringify.valueAlloc(arena, entries[0..c.count], .{});
}

test "every clause needs a fresh success, not an unrelated label or earlier pass" {
    var c = init("diff; merge\n test conflicts");
    c.record("goal1", 0, "diff-test");
    c.record("other", 0, "x");
    try std.testing.expectEqual(@as(?usize, 2), c.missing());
    c.record("goal2", 0, "merge-test");
    c.record("goal3", 0, "conflict-test");
    try std.testing.expect(c.missing() == null);
    c.record("goal2", 1, "merge-test");
    try std.testing.expectEqual(@as(?usize, 2), c.missing());
    c.invalidate();
    try std.testing.expectEqual(@as(?usize, 1), c.missing());
    const too_many = init("1;2;3;4;5;6;7;8;9");
    try std.testing.expectError(error.Incomplete, too_many.payload(std.testing.allocator, "", ""));
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var sem = init("Fix parser");
    sem.semantic = true;
    sem.record("goal1", 0, "zig test");
    const encoded = try sem.payloadWith(arena.allocator(), "Fixed.", "", "Handle empty input in parse().");
    const decoded = try std.json.parseFromSliceLeaky(ReviewInput, arena.allocator(), encoded, .{});
    try std.testing.expectEqualStrings("Handle empty input in parse().", decoded.clarified);
    try std.testing.expectEqualStrings("Fix parser", decoded.entries[0].criterion);
}

test "raw shell rewrites, unchanged deliverables and missing outputs cannot earn a pass" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const path = ".zig-cache/tmp/" ++ tmp.sub_path ++ "/data.txt";
    var c = init("Update " ++ path);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "data.txt", .data = "before" });
    c.capture(t.io);
    for ([_][]const u8{ "before", "good", "good" }, 0..) |data, i| {
        try tmp.dir.writeFile(t.io, .{ .sub_path = "data.txt", .data = data });
        const stamp = artifact.digest(t.io, path);
        c.record("goal1", 0, stamp ++ "\ttest -s data.txt");
        if (i == 2) try tmp.dir.writeFile(t.io, .{ .sub_path = "data.txt", .data = "after check" });
        c.validate(t.io);
        try t.expectEqual(([_]Status{ .artifact_unverified, .passed, .stale })[i], c.items[0].status);
    }
    try tmp.dir.deleteFile(t.io, "data.txt");
    const missing_stamp = artifact.digest(t.io, path);
    c.record("goal1", 0, missing_stamp ++ "\ttest -s other.txt");
    c.validate(t.io);
    try t.expect(c.missing() != null);
}

test "only literal file checks for the same direct deliverable need no semantic match" {
    const t = std.testing;
    const create: Entry = .{ .criterion = "Create abc.txt", .command = "test -s abc.txt " };
    try t.expect(create.direct());
    for ([_]Str{ "true", "test -d abc.txt", "test -s def.txt", "test -s abc.txt -o x" }) |cmd| {
        const wrong: Entry = .{ .criterion = create.criterion, .command = cmd };
        try t.expect(!wrong.direct());
    }
    const behavior: Entry = .{ .criterion = "Verify abc.txt contains a heading", .command = create.command };
    try t.expect(!behavior.direct());
}
