//! Append-only provenance in autoresearch.metrics. Only measured rows enter
//! tradeoff analysis. Older readers ignore the two reserved comment records.
const std = @import("std");

const Str = []const u8;
const Status = enum { pending, measured, kept, frontier, dropped, failed };
const Trial = struct {
    name: Str,
    parents: []const Str = &.{},
    idea: Str = "",
    status: Status = .pending,
    detail: Str = "",
    row: ?Str = null,
};

pub const History = struct {
    trials: std.StringArrayHashMapUnmanaged(Trial) = .empty,

    pub fn start(h: *History, arena: std.mem.Allocator, args: Str) !void {
        var tokens = std.mem.tokenizeAny(u8, args, " \t");
        const name = tokens.next() orelse return error.InvalidTrial;
        const sources = tokens.next() orelse return error.InvalidTrial;
        const idea = tokens.rest();
        if (idea.len == 0 or name[0] == '#' or std.mem.eql(u8, name, "metric") or std.mem.indexOfScalar(u8, name, ',') != null) return error.InvalidTrial;
        if (h.trials.contains(name)) return error.DuplicateTrial;
        var parents: std.ArrayList(Str) = .empty;
        var names = std.mem.splitScalar(u8, sources, ',');
        while (names.next()) |parent| {
            // Earlier measured parents only: no cycles or invented ancestry.
            const source = h.trials.get(parent) orelse return error.InvalidParent;
            if (source.row == null) return error.InvalidParent;
            for (parents.items) |seen| if (std.mem.eql(u8, seen, parent)) return error.InvalidParent;
            try parents.append(arena, parent);
        }
        try h.trials.put(arena, name, .{ .name = name, .parents = parents.items, .idea = idea });
    }

    pub fn measure(h: *History, arena: std.mem.Allocator, name: Str, row: Str) !void {
        const entry = try h.trials.getOrPut(arena, name);
        // Old logs have no lineage. Never guess a parent from row order.
        if (!entry.found_existing) entry.value_ptr.* = .{ .name = name };
        const trial = entry.value_ptr;
        if (trial.status != .pending) return error.InvalidResult;
        trial.row = row;
        trial.status = .measured;
    }

    pub fn finish(h: *History, args: Str) !void {
        var tokens = std.mem.tokenizeAny(u8, args, " \t");
        const name = tokens.next() orelse return error.InvalidResult;
        const trial = h.trials.getPtr(name) orelse return error.InvalidResult;
        const status = std.meta.stringToEnum(Status, tokens.next() orelse return error.InvalidResult) orelse return error.InvalidResult;
        switch (status) {
            .failed => if (trial.status != .pending or tokens.rest().len == 0) return error.InvalidResult,
            .kept, .frontier, .dropped => if (trial.status != .measured) return error.InvalidResult,
            else => return error.InvalidResult,
        }
        trial.status = status;
        trial.detail = tokens.rest();
    }

    pub fn json(h: *const History, arena: std.mem.Allocator) !Str {
        return std.json.Stringify.valueAlloc(arena, h.trials.values(), .{});
    }
};
