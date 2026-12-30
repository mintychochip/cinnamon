//! Local goal evidence, not a semantic verdict. Keep labels, exit statuses
//! and explicit deliverable digests, never shell arguments or output.
const std = @import("std");
const Evaluation = @This();
const Str = []const u8;
const artifact = @import("artifact.zig");
const Status = enum { passed, failed, stale, trivial, unrelated, artifact_unverified };
const Check = struct {
    name: [64]u8 = undefined,
    len: usize,
    status: Status,
    exit: u8,
    stamp: ?artifact.Digest = null,

    fn label(c: *const Check) Str {
        return c.name[0..c.len];
    }
};

required: bool = false,
// The path borrows the objective. Drop it before the goal is cleared.
target: ?artifact.Target = null,
initial: ?artifact.Digest = null,
edited: bool = false,
items: [32]Check = undefined,
count: usize = 0,
overflow: bool = false,

pub fn capture(e: *Evaluation, io: std.Io, objective: Str) void {
    if (!e.required or e.initial != null) return;
    const target = artifact.target(objective) orelse return;
    e.target = target;
    e.initial = artifact.digest(io, target.path);
}

pub fn validate(e: *Evaluation, io: std.Io) void {
    const target = e.target orelse return;
    const now = artifact.digest(io, target.path);
    for (e.items[0..e.count]) |*item| {
        if (item.status == .passed and !std.mem.eql(u8, &now, &item.stamp.?)) item.status = .stale;
    }
}

pub fn observe(e: *Evaluation, label: Str, rc: u8, kind: Str) void {
    if (label.len == 0 or label.len > 64) return;
    for (label) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != '.') return;
    const check = for (e.items[0..e.count]) |*item| {
        if (std.mem.eql(u8, item.label(), label)) break item;
    } else blk: {
        if (e.count == e.items.len) {
            e.overflow = true;
            return;
        }
        const item = &e.items[e.count];
        e.count += 1;
        @memcpy(item.name[0..label.len], label);
        item.len = label.len;
        item.exit = 0;
        break :blk item;
    };
    var status: Status = .passed;
    var stamp: ?artifact.Digest = null;
    if (rc != 0) {
        status = .failed;
    } else if (std.mem.eql(u8, kind, "trivial")) {
        status = .trivial;
    } else if (e.target) |target| {
        if (kind.len != @sizeOf(artifact.Digest)) {
            status = .unrelated;
        } else {
            stamp = kind[0..@sizeOf(artifact.Digest)].*;
            if (!artifact.satisfied(target, artifact.decode(e.initial.?), artifact.decode(stamp.?))) status = .artifact_unverified;
        }
    }
    // A no-op or unrelated success cannot erase an observed failure.
    if (check.exit != 0 and rc == 0 and status != .passed) return;
    check.exit = rc;
    check.status = status;
    check.stamp = stamp;
}

pub fn invalidate(e: *Evaluation) void {
    for (e.items[0..e.count]) |*item| if (item.status == .passed) {
        item.status = .stale;
    };
}

pub const Gap = union(enum) { failure: Str, missing, stale, overflow };

pub fn gap(e: *const Evaluation) ?Gap {
    if (e.overflow) return .overflow;
    var passed = false;
    var stale = false;
    for (e.items[0..e.count]) |*item| switch (item.status) {
        .failed => return .{ .failure = item.label() },
        .passed => passed = true,
        .stale => stale = true,
        .trivial, .unrelated, .artifact_unverified => {},
    };
    if (e.required and !passed) return if (stale) .stale else .missing;
    return null;
}

pub fn summary(e: *const Evaluation, arena: std.mem.Allocator) !Str {
    var out: std.Io.Writer.Allocating = .init(arena);
    errdefer out.deinit();
    if (e.required) try out.writer.writeAll("\nA fresh passing m.verify check is required.");
    if (e.target) |target| try out.writer.print("\nCheck the requested file after the change. Pass {s} as a separate argument to the check from the project root.", .{target.path});
    if (e.count == 0) try out.writer.writeAll("\nNo checks recorded.");
    for (e.items[0..e.count]) |*item| {
        try out.writer.print("\n{s} [{t}]", .{ item.label(), item.status });
        if (item.status == .failed) try out.writer.print(" exit {d}", .{item.exit});
    }
    if (e.overflow) try out.writer.writeAll("\nToo many labels. Start a new goal with at most 32 distinct checks.");
    return out.toOwnedSlice();
}

test "optional checks, mandatory checks, stale evidence and label-specific repairs" {
    const t = std.testing;
    var e: Evaluation = .{};
    try t.expect(e.gap() == null);
    e.required = true;
    e.observe("empty", 0, "trivial");
    try t.expect(e.gap().? == .missing);
    e.observe("unit", 0, "check");
    try t.expect(e.gap() == null);
    e.invalidate();
    try t.expect(e.gap().? == .stale);
    e.required = false;
    try t.expect(e.gap() == null);
    e.observe("unit", 2, "check");
    e.observe("unit", 0, "trivial");
    e.observe("build", 0, "check");
    try t.expectEqualStrings("unit", e.gap().?.failure);
    e.observe("unit", 0, "check");
    try t.expect(e.gap() == null);
}
