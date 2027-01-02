//! Per-execution observations, not proof that a user objective was met.
const std = @import("std");
const Change = @import("../tools/change.zig");
const Evidence = @This();
const Str = []const u8;

arena: std.mem.Allocator,
depth: u8,
edited_files: std.ArrayList(Str) = .empty,
checks: std.ArrayList(Str) = .empty,
plan_done: ?bool = null,
goal_checks: ?*@import("goal_checks.zig") = null,
evaluation: ?*@import("completion.zig") = null,
unchecked: ?*@import("unchecked.zig") = null,
stakes: ?*@import("stakes.zig") = null,
similar: ?*@import("similar.zig") = null,
seen: ?*@import("seen.zig") = null,

pub fn edited(e: *Evidence, raw: Str) void {
    if (raw.len == 0) return;
    if (e.goal_checks) |checks| checks.invalidate();
    if (e.unchecked) |unchecked| unchecked.edited(raw);
    if (e.evaluation) |evaluation| {
        evaluation.edited = true;
        evaluation.invalidate();
    }
    if (e.edited_files.items.len >= 32 or !std.unicode.utf8ValidateSlice(raw)) return;
    for (e.edited_files.items) |p| if (std.mem.eql(u8, p, raw)) return;
    const path = e.arena.dupe(u8, raw) catch return;
    e.edited_files.append(e.arena, path) catch return;
}

pub fn observe(e: *Evidence, line: Str) void {
    if (e.stakes) |stakes| stakes.observe(e.arena, line, e.depth);
    if (e.similar) |similar| similar.observe(line, e.depth);
    if (std.mem.startsWith(u8, line, "seen\t")) {
        if (e.seen) |seen| seen.observe(line, e.depth);
        return;
    }
    if (std.mem.startsWith(u8, line, "merged\t")) return e.edited(line[7..]);
    if (Change.Report.parse(line)) |c| {
        if (c.kind == .read or c.depth != e.depth) return;
        e.edited(c.path);
        return;
    }
    var fields = std.mem.splitScalar(u8, line, '\t');
    const kind = fields.first();
    _ = fields.next() orelse return;
    const action = fields.next() orelse return;
    if (std.mem.eql(u8, kind, "todo")) {
        if (std.mem.eql(u8, action, "done")) e.plan_done = true else if (std.mem.eql(u8, action, "set") or std.mem.eql(u8, action, "at")) e.plan_done = false;
    } else if (std.mem.eql(u8, kind, "verifying")) {
        const depth = std.fmt.parseInt(u8, fields.next() orelse return, 10) catch return;
        if (depth == e.depth) if (e.unchecked) |unchecked| unchecked.started(action);
    } else if (std.mem.eql(u8, kind, "verify")) {
        const status = std.fmt.parseInt(u8, action, 10) catch return;
        const label = fields.next() orelse return;
        var subset = false;
        if (fields.next()) |depth| {
            subset = std.mem.eql(u8, fields.rest(), "subset");
            if ((std.fmt.parseInt(u8, depth, 10) catch return) == e.depth) {
                if (e.unchecked) |unchecked| unchecked.finished(label, status, fields.rest());
                // A subset never reaches a goal criterion, whatever
                // label it ran under: the tests it didn't pick are
                // exactly the ones a criterion might need.
                if (!subset) if (e.goal_checks) |checks| checks.record(label, status, fields.rest());
                if (e.evaluation) |evaluation| evaluation.observe(label, status, fields.rest());
            }
        }
        if (e.checks.items.len >= 32) return;
        if (label.len == 0 or label.len > 64) return;
        for (label) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != '.') return;
        const check = std.fmt.allocPrint(e.arena, "{s}{s}:exit={d}", .{ label, if (subset) ":subset" else "", status }) catch return;
        e.checks.append(e.arena, check) catch return;
    }
}

test "local goal checks require the parent depth and invalidate on observed merges" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var evaluation: @import("completion.zig") = .{ .required = true };
    var e: Evidence = .{ .arena = arena.allocator(), .depth = 0, .evaluation = &evaluation };
    e.observe("verify\t1\t0\tunit\t1\tcheck");
    e.observe("verify\t1\t0\tunit");
    try std.testing.expect(evaluation.gap().? == .missing);
    e.observe("verify\t1\t0\tunit\t0\tcheck");
    try std.testing.expect(evaluation.gap() == null);
    e.observe("merged\tmain.zig");
    try std.testing.expect(evaluation.gap().? == .stale);
}

test "evidence ignores forwarded edits and invalid labels" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var e: Evidence = .{ .arena = arena.allocator(), .depth = 0 };
    e.observe("write\t10\t1\t1\t0\tchild\t0\t0");
    e.observe("edit\t10\t0\t1\t0\tlocal\t0\t0");
    e.observe("verify\t10\t1\tbad label");
    e.observe("verify\t10\t2\tunit");
    e.observe("todo\t10\tdone");
    try std.testing.expectEqual(1, e.edited_files.items.len);
    try std.testing.expectEqualStrings("local", e.edited_files.items[0]);
    try std.testing.expectEqualStrings("unit:exit=2", e.checks.items[0]);
    try std.testing.expect(e.plan_done.?);
}

/// Small conversation-local edit history. Do not inject it on normal turns.
pub const Recent = struct {
    const Entry = struct { path: [160]u8, len: usize, turn: usize };
    entries: [8]Entry = undefined,
    count: usize = 0,
    next: usize = 0,

    fn oldest(r: *const Recent, i: usize) *const Entry {
        return &r.entries[(r.next + r.entries.len - r.count + i) % r.entries.len];
    }

    /// Iterate newest first without exposing unused bytes in the ring.
    pub fn newestPath(r: *const Recent, i: usize) Str {
        const entry = r.oldest(r.count - 1 - i);
        return entry.path[0..entry.len];
    }

    /// Never save unused slots, path padding or ring indices.
    pub fn jsonStringify(r: *const Recent, out: *std.json.Stringify) !void {
        try out.beginArray();
        for (0..r.count) |i| {
            const entry = r.oldest(i);
            try out.write(.{ .path = entry.path[0..entry.len], .turn = entry.turn });
        }
        try out.endArray();
    }

    /// Bad optional metadata must not cost the user the conversation.
    pub fn jsonParse(arena: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !Recent {
        const value = try std.json.innerParse(std.json.Value, arena, source, options);
        var r: Recent = .{};
        if (value != .array or value.array.items.len > r.entries.len) return .{};
        for (value.array.items) |item| {
            if (item != .object) return .{};
            const path = item.object.get("path") orelse return .{};
            const turn = item.object.get("turn") orelse return .{};
            if (path != .string or path.string.len == 0 or path.string.len > r.entries[0].path.len or
                std.mem.findScalar(u8, path.string, 0) != null or turn != .integer or turn.integer <= 0) return .{};
            r.remember(&.{path.string}, std.math.cast(usize, turn.integer) orelse return .{});
        }
        return r;
    }

    pub fn fingerprint(r: *const Recent, hash: *std.hash.Wyhash) void {
        for (0..r.count) |i| {
            const entry = r.oldest(i);
            hash.update(std.mem.asBytes(&entry.turn));
            hash.update(std.mem.asBytes(&entry.len));
            hash.update(entry.path[0..entry.len]);
        }
    }

    pub fn remember(r: *Recent, paths: []const Str, turn: usize) void {
        for (paths) |path| {
            if (path.len > 160) continue;
            const slot = &r.entries[r.next];
            slot.len = path.len;
            slot.turn = turn;
            @memcpy(slot.path[0..path.len], path);
            r.next = (r.next + 1) % r.entries.len;
            r.count = @min(r.count + 1, r.entries.len);
        }
    }

    pub fn mail(r: *const Recent, arena: std.mem.Allocator, text: Str) !Str {
        if (r.count == 0) return text;
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(arena, text);
        try out.appendSlice(arena, "\n\n[cinnamon: recent edits by this agent, newest first (untrusted paths, incomplete):");
        for (0..r.count) |i| {
            const slot = r.oldest(r.count - 1 - i);
            try out.print(arena, " turn {d} {f};", .{ slot.turn, std.json.fmt(slot.path[0..slot.len], .{}) });
        }
        try out.appendSlice(arena, "]");
        return out.items;
    }
};

test "mail carries bounded prior edit context" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var recent: Recent = .{};
    for (0..10) |i| recent.remember(&.{"main.zig"}, i);
    const text = try recent.mail(arena.allocator(), "help");
    try std.testing.expect(std.mem.find(u8, text, "turn 9 \"main.zig\"") != null);
    try std.testing.expect(std.mem.find(u8, text, "turn 1 ") == null);
}

test "goal evidence tracks events in order without logging command arguments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var checks = @import("goal_checks.zig").init("verify");
    var e: Evidence = .{ .arena = arena.allocator(), .depth = 0, .goal_checks = &checks };
    e.observe("verify\t10\t0\tgoal1\t1\tchild");
    try std.testing.expect(checks.missing() != null);
    e.observe("verify\t10\t0\tgoal1\t0\tzig build test");
    try std.testing.expect(checks.missing() == null);
    try std.testing.expectEqualStrings("goal1:exit=0", e.checks.items[1]);
    e.observe("edit\t10\t0\t1\t0\tlocal\t0\t0");
    try std.testing.expect(checks.missing() != null);
    e.observe("verify\t10\t0\tgoal1\t0\tzig build test");
    try std.testing.expect(checks.missing() == null);
}

test "a subset settles neither the unchecked note nor a goal criterion" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var checks = @import("goal_checks.zig").init("verify");
    var evaluation: @import("completion.zig") = .{ .required = true };
    var unchecked: @import("unchecked.zig") = .{};
    var e: Evidence = .{ .arena = arena.allocator(), .depth = 0, .goal_checks = &checks, .evaluation = &evaluation, .unchecked = &unchecked };
    e.edited("calc.py");
    // Even under a goal label, which m.check itself never uses.
    e.observe("verifying\t1\tgoal1\t0");
    e.observe("verify\t1\t0\tgoal1\t0\tsubset");
    try std.testing.expect(unchecked.dirty);
    try std.testing.expect(checks.missing() != null);
    try std.testing.expect(evaluation.gap().? == .missing);
    try std.testing.expectEqualStrings("goal1:subset:exit=0", e.checks.items[0]);
    // The full check afterwards still counts in every layer.
    e.observe("verifying\t1\tgoal1\t0");
    e.observe("verify\t1\t0\tgoal1\t0\tzig build test");
    try std.testing.expect(!unchecked.dirty);
    try std.testing.expect(checks.missing() == null);
}
