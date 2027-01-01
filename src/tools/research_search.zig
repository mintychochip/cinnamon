//! Deterministic replay of a bounded categorical search. No hidden state or
//! model calls: only a full measurement can train a policy or enter the archive.
const std = @import("std");
const Allocator = std.mem.Allocator;

const confidence = @import("research_confidence.zig");
const gates = @import("research_gates.zig");
const policy = @import("research_policy.zig");
const tradeoff = @import("tradeoff.zig");

const Str = []const u8;
const Axis = struct { name: Str, values: []const Str };
const Choice = struct { axis: Str, value: Str };
const Status = enum { ARCHIVE, SEARCH, PENDING, EXHAUSTED, BUDGET, PLATEAU, SCREENED };
const Mesh = struct {
    axes: std.ArrayList(Axis) = .empty,
    points: std.StringArrayHashMapUnmanaged(usize) = .empty,
    proxies: std.StringHashMapUnmanaged(void) = .empty,
    strategy: ?policy.Policy = null,
    budget: ?usize = null,
    patience: ?usize = null,
    size: usize = 1,

    fn parse(arena: Allocator, input: Str) !Mesh {
        var mesh = Mesh{};
        var lines = std.mem.tokenizeScalar(u8, input, '\n');
        while (lines.next()) |line| {
            var tokens = std.mem.tokenizeAny(u8, line, " \t\r");
            const key = tokens.next() orelse continue;
            if (std.mem.eql(u8, key, "#axis")) {
                const name = tokens.next() orelse return error.InvalidAxis;
                if (mesh.axes.items.len >= 12) return error.MeshTooLarge;
                for (mesh.axes.items) |axis| if (std.mem.eql(u8, axis.name, name)) return error.InvalidAxis;
                var values: std.StringArrayHashMapUnmanaged(void) = .empty;
                while (tokens.next()) |value| {
                    if ((try values.getOrPut(arena, value)).found_existing) return error.InvalidAxis;
                    if (values.count() > 4096 / mesh.size) return error.MeshTooLarge;
                }
                if (values.count() < 2) return error.InvalidAxis;
                mesh.size *= values.count();
                try mesh.axes.append(arena, .{ .name = name, .values = values.keys() });
            } else if (std.mem.eql(u8, key, "#point")) {
                const name = tokens.next() orelse return error.InvalidPoint;
                const id = std.fmt.parseUnsigned(usize, tokens.next() orelse return error.InvalidPoint, 10) catch return error.InvalidPoint;
                if (tokens.next() != null or mesh.points.contains(name)) return error.InvalidPoint;
                try mesh.points.put(arena, name, id);
            } else if (std.mem.eql(u8, key, "#proxy")) {
                try mesh.proxies.put(arena, tokens.next() orelse return error.InvalidFidelity, {});
            } else if (std.mem.eql(u8, key, "#policy")) {
                if (mesh.strategy != null) return error.InvalidPolicy;
                mesh.strategy = std.meta.stringToEnum(policy.Policy, tokens.next() orelse return error.InvalidPolicy) orelse return error.InvalidPolicy;
                if (tokens.next() != null) return error.InvalidPolicy;
            } else if (std.mem.eql(u8, key, "#budget") or std.mem.eql(u8, key, "#patience")) {
                const field = if (std.mem.eql(u8, key, "#budget")) &mesh.budget else &mesh.patience;
                const n = std.fmt.parseUnsigned(usize, tokens.next() orelse return error.InvalidBudget, 10) catch return error.InvalidBudget;
                if (n == 0 or n > 128 or field.* != null or tokens.next() != null) return error.InvalidBudget;
                field.* = n;
            }
        }
        if (mesh.axes.items.len == 0) {
            if (mesh.points.count() > 0 or mesh.strategy != null) return error.MissingAxes;
            mesh.size = 0;
        }
        return mesh;
    }
};

// A plateau is an optional spending rule, not evidence of global convergence.
// Count consecutive full observations adding no new nondominated vector.
fn stalled(ds: tradeoff.Dataset) usize {
    var count: usize = 0;
    for (ds.candidates, 0..) |candidate, i| {
        count += 1;
        if (!candidate.eligible) continue;
        const progress = for (ds.candidates[0..i]) |prev| {
            if (!prev.eligible) continue;
            const improves = for (ds.metrics, candidate.values, prev.values) |metric, a, b| {
                if (if (metric.dir == .lower) a.value < b.value else a.value > b.value) break true;
            } else false;
            if (!improves) break false;
        } else true;
        if (progress) count = 0;
    }
    return count;
}

fn samples(arena: Allocator, mesh: Mesh, ds: tradeoff.Dataset) ![]const policy.Sample {
    var result: std.ArrayList(policy.Sample) = .empty;
    var lo: [16]f64 = @splat(std.math.inf(f64));
    var hi: [16]f64 = @splat(-std.math.inf(f64));
    for (ds.candidates) |candidate| {
        if (!candidate.eligible) continue;
        for (candidate.values, 0..) |v, i| {
            lo[i] = @min(lo[i], v.value);
            hi[i] = @max(hi[i], v.value);
        }
    }
    for (ds.candidates) |candidate| {
        if (!candidate.eligible) continue;
        const losses = try arena.alloc(f64, ds.metrics.len);
        for (candidate.values, ds.metrics, 0..) |v, m, i| {
            const scale = @max(@abs(lo[i]), @abs(hi[i]));
            const normalized = if (lo[i] == hi[i]) 0 else (v.value / scale - lo[i] / scale) / (hi[i] / scale - lo[i] / scale);
            losses[i] = if (m.dir == .lower) normalized else 1 - normalized;
        }
        try result.append(arena, .{ .id = mesh.points.get(candidate.name).?, .losses = losses });
    }
    return result.items;
}

pub fn plan(arena: Allocator, input: Str, ds: tradeoff.Dataset) !Str {
    const mesh = try Mesh.parse(arena, input);
    const checks = try gates.assess(arena, input, ds);
    const archive = try confidence.archive(arena, input, ds);
    var approved = ds;
    approved.candidates = try arena.dupe(tradeoff.Candidate, ds.candidates);
    const filtered = checks.filter(approved);
    // Recompute rather than filter: a failed fast variant must not hide a safe fallback.
    const validated = if (filtered) try confidence.archive(arena, input, approved) else archive;
    const strategy = mesh.strategy orelse .grid;
    const budget = mesh.budget orelse 128;
    const stale = stalled(ds);
    var pending: std.ArrayList(Str) = .empty;
    var attempted: usize = 0;
    for (ds.history.trials.values()) |trial| {
        if (mesh.size != 0 and !mesh.points.contains(trial.name)) return error.InvalidPoint;
        if (trial.status != .pending) attempted += 1;
        // Legacy rows and the baseline never had a #trial and need no #result.
        if (trial.status == .pending or (trial.status == .measured and trial.parents.len != 0))
            try pending.append(arena, trial.name);
    }
    const used = try arena.alloc(bool, mesh.size);
    @memset(used, false);
    for (mesh.points.keys(), mesh.points.values()) |name, id| {
        if (id >= mesh.size or used[id] or (!ds.history.trials.contains(name) and !mesh.proxies.contains(name))) return error.InvalidPoint;
        used[id] = true;
    }
    if (mesh.size != 0) {
        var proxies = mesh.proxies.keyIterator();
        while (proxies.next()) |name| if (!mesh.points.contains(name.*)) return error.InvalidPoint;
    }
    const status: Status = if (pending.items.len > 0)
        .PENDING
    else if (mesh.size > 0 and attempted == mesh.size)
        .EXHAUSTED
    else if (attempted >= budget)
        .BUDGET
    else if (mesh.patience != null and stale >= mesh.patience.?)
        .PLATEAU
    else if (checks.promote.len != 0)
        .SEARCH
    else if (mesh.size == 0)
        (if (checks.ranked.len > 0) .SCREENED else .ARCHIVE)
    else if (mesh.points.count() == mesh.size)
        .SCREENED
    else
        .SEARCH;
    const promote: ?Str = if (status == .SEARCH and checks.promote.len > 0) checks.promote[0] else null;
    var next: ?usize = null;
    const config = try arena.alloc(Choice, if (status == .SEARCH) mesh.axes.items.len else 0);
    if (status == .SEARCH and mesh.size > 0) {
        const sizes = try arena.alloc(usize, mesh.axes.items.len);
        for (mesh.axes.items, sizes) |axis, *size| size.* = axis.values.len;
        if (promote) |name| {
            next = mesh.points.get(name) orelse return error.InvalidPoint;
        } else {
            var available: std.ArrayList(usize) = .empty;
            for (used, 0..) |taken, id| if (!taken) try available.append(arena, id);
            next = policy.choose(strategy, sizes, available.items, try samples(arena, mesh, ds));
        }
        var index = next.?;
        var i = config.len;
        while (i > 0) {
            i -= 1;
            const axis = mesh.axes.items[i];
            config[i] = .{ .axis = axis.name, .value = axis.values[index % sizes[i]] };
            index /= sizes[i];
        }
    }
    return std.json.Stringify.valueAlloc(arena, .{
        .status = status,
        .policy = strategy,
        .size = mesh.size,
        .attempted = attempted,
        .measured = ds.candidates.len,
        .budget = budget,
        .stalled = stale,
        .pending = pending.items,
        .next_id = next,
        .config = config,
        .promote = promote,
        .archive = archive,
        .validated = validated,
        .gates = checks,
    }, .{});
}
