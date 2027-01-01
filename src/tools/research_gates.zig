//! Optional, append-only controls for --search. Proxy ranks schedule full runs;
//! only tradeoff's measured candidates can supply independent challenge evidence.
//!   #fidelity lower 0.25
//!   #proxy trial-a 3.2
//!   #require unicode ASCII training corpus misses multibyte input
//!   #challenge trial-a unicode pass
const std = @import("std");

const Str = []const u8;
const Direction = enum { lower, higher };
const Fidelity = struct { direction: Direction, fraction: f64 };
const Proxy = struct {
    name: Str,
    score: f64,

    fn before(direction: Direction, a: Proxy, b: Proxy) bool {
        if (a.score == b.score) return std.mem.lessThan(u8, a.name, b.name);
        return if (direction == .lower) a.score < b.score else a.score > b.score;
    }
};
const Requirement = struct { name: Str, reason: Str };
const Pair = struct { candidate: Str, check: Str };

pub const Report = struct {
    fidelity: ?Fidelity = null,
    ranked: []const Proxy = &.{},
    promote: []const Str = &.{},
    explore: ?Str = null,
    blind_spots: []const Str = &.{},
    required: []const Requirement = &.{},
    missing: []const Pair = &.{},
    failed: []const Pair = &.{},
    passed: []const Str = &.{},

    /// Mark unavailable implementations on a copy when retaining a separate
    /// measurement archive. Unsettled trials can still be evaluated for keep.
    pub fn filter(self: Report, ds: anytype) bool {
        var changed = false;
        for (ds.candidates) |*candidate| {
            if (!candidate.eligible) continue;
            const trial = ds.history.trials.get(candidate.name).?;
            candidate.exclusion = if (trial.status == .dropped) "discarded implementation" else if (!self.approved(candidate.name)) "required challenge missing or failed" else continue;
            candidate.eligible = false;
            changed = true;
        }
        return changed;
    }

    pub fn approved(self: Report, name: Str) bool {
        if (self.required.len == 0) return true;
        for (self.passed) |candidate| if (std.mem.eql(u8, name, candidate)) return true;
        return false;
    }
};

fn number(raw: ?Str) !f64 {
    const n = std.fmt.parseFloat(f64, raw orelse return error.InvalidFidelity) catch return error.InvalidFidelity;
    if (!std.math.isFinite(n)) return error.InvalidFidelity;
    return n;
}

pub fn assess(arena: std.mem.Allocator, input: Str, ds: anytype) !Report {
    var report: Report = .{};
    var proxies: std.StringArrayHashMapUnmanaged(Proxy) = .empty;
    var checks: std.StringArrayHashMapUnmanaged(Requirement) = .empty;
    // Bound the size of the missing evidence matrix as well as the input.
    const Outcome = enum { missing, pass, fail };
    const outcomes = try arena.alloc([32]Outcome, ds.candidates.len);
    @memset(outcomes, @splat(.missing));
    var lines = std.mem.splitScalar(u8, input, '\n');
    while (lines.next()) |line| {
        var it = std.mem.tokenizeAny(u8, std.mem.trim(u8, line, " \t\r"), " \t");
        const tag = it.next() orelse continue;
        if (std.mem.eql(u8, tag, "#fidelity")) {
            const dir = std.meta.stringToEnum(Direction, it.next() orelse return error.InvalidFidelity) orelse return error.InvalidFidelity;
            const fraction = try number(it.next());
            if (report.fidelity != null or fraction <= 0 or fraction > 1 or it.next() != null) return error.InvalidFidelity;
            report.fidelity = .{ .direction = dir, .fraction = fraction };
        } else if (std.mem.eql(u8, tag, "#proxy")) {
            const name = it.next() orelse return error.InvalidFidelity;
            const score = try number(it.next());
            if (report.fidelity == null or proxies.contains(name) or name[0] == '#' or std.mem.eql(u8, name, "metric") or it.next() != null) return error.InvalidFidelity;
            try proxies.put(arena, name, .{ .name = name, .score = score });
        } else if (std.mem.eql(u8, tag, "#require")) {
            const name = it.next() orelse return error.InvalidChallenge;
            if (checks.count() == 32 or checks.contains(name)) return error.InvalidChallenge;
            for (ds.metrics) |metric| if (std.mem.eql(u8, metric.name, name)) return error.InvalidChallenge;
            try checks.put(arena, name, .{ .name = name, .reason = it.rest() });
        } else if (std.mem.eql(u8, tag, "#challenge")) {
            const name = it.next() orelse return error.InvalidChallenge;
            const column = checks.getIndex(it.next() orelse return error.InvalidChallenge) orelse return error.InvalidChallenge;
            const result = std.meta.stringToEnum(Outcome, it.next() orelse return error.InvalidChallenge) orelse return error.InvalidChallenge;
            if (result == .missing or it.next() != null) return error.InvalidChallenge;
            const row = for (ds.candidates, 0..) |candidate, i| {
                if (std.mem.eql(u8, candidate.name, name)) break i;
            } else return error.InvalidChallenge;
            if (outcomes[row][column] != .missing) return error.InvalidChallenge;
            outcomes[row][column] = result;
        }
    }

    if (report.fidelity) |policy| {
        const ranked = proxies.values();
        std.mem.sort(Proxy, ranked, policy.direction, Proxy.before);
        report.ranked = ranked;
        // Select from the original cohort, not just pending trials. Otherwise
        // replaying after every measurement eventually promotes everyone.
        const top: usize = @intFromFloat(@ceil(policy.fraction * @as(f64, @floatFromInt(ranked.len))));
        var promote: std.ArrayList(Str) = .empty;
        var best_hash: u64 = std.math.maxInt(u64);
        for (ranked, 0..) |trial, i| {
            const pending = if (ds.history.trials.get(trial.name)) |record| record.status == .pending else true;
            if (i < top) {
                if (pending) try promote.append(arena, trial.name);
            } else {
                const hash = std.hash.Wyhash.hash(0, trial.name);
                if (hash <= best_hash) {
                    best_hash = hash;
                    report.explore = if (pending) trial.name else null;
                }
            }
        }
        if (report.explore) |name| try promote.append(arena, name);
        report.promote = promote.items;
    }

    var spots: std.ArrayList(Str) = .empty;
    if (ds.metrics.len == 1) try spots.append(arena, "Single metric: secondary costs are not measured");
    for (ds.metrics) |metric| {
        if (metric.min != null or metric.max != null) break;
    } else try spots.append(arena, "No hard metric bounds guard against regressions");
    if (checks.count() == 0) try spots.append(arena, "No independent challenge or holdout required");
    for (checks.values()) |check| if (check.reason.len != 0) try spots.append(arena, check.reason);
    report.blind_spots = spots.items;
    report.required = checks.values();
    if (checks.count() == 0) return report;

    var passed: std.ArrayList(Str) = .empty;
    var missing: std.ArrayList(Pair) = .empty;
    var failed: std.ArrayList(Pair) = .empty;
    for (ds.candidates, outcomes) |candidate, row| {
        var ok = true;
        for (checks.keys(), 0..) |check, j| {
            if (row[j] == .pass) continue;
            ok = false;
            const list = if (row[j] == .missing) &missing else &failed;
            try list.append(arena, .{ .candidate = candidate.name, .check = check });
        }
        if (ok) try passed.append(arena, candidate.name);
    }
    report.passed = passed.items;
    report.missing = missing.items;
    report.failed = failed.items;
    return report;
}

const Fixture = struct {
    metrics: []const struct { name: Str, min: ?f64 = null, max: ?f64 = null } = &.{.{ .name = "time" }},
    candidates: []const struct { name: Str } = &.{ .{ .name = "a" }, .{ .name = "b" } },
    history: @import("research_history.zig").History = .{},
};

test "stable promotion, tie break, exploration and no backfill on replay" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ds = Fixture{};
    const input = "#fidelity higher 0.3\n#proxy z 1\n#proxy b 4\n#proxy a 4\n#proxy y 0";
    const first = try assess(a, input, ds);
    try std.testing.expectEqual(3, first.promote.len);
    try std.testing.expectEqualStrings("a", first.promote[0]);
    try std.testing.expectEqualStrings("b", first.promote[1]);
    try std.testing.expectEqualStrings(first.explore.?, first.promote[2]);
    try ds.history.measure(a, "a", "full");
    try ds.history.start(a, "b a retry");
    try ds.history.finish("b failed invalid output");
    try ds.history.measure(a, first.explore.?, "full");
    try std.testing.expectEqual(0, (try assess(a, input, ds)).promote.len);
    const low = try assess(a, "#fidelity lower 1\n#proxy d -1\n#proxy c -2", ds);
    try std.testing.expectEqualStrings("c", low.promote[0]);
    try std.testing.expect(low.explore == null);
}

test "independent gates fail closed while legacy inputs remain approved" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const legacy = try assess(a, "# unrelated", Fixture{});
    try std.testing.expect(legacy.approved("a") and legacy.blind_spots.len == 3);
    const input = "#require cold cold start\n#require unicode\n#challenge a cold pass\n#challenge b cold fail";
    const partial = try assess(a, input, Fixture{});
    try std.testing.expect(!partial.approved("a") and !partial.approved("b"));
    try std.testing.expectEqual(2, partial.missing.len);
    try std.testing.expectEqual(1, partial.failed.len);
    const complete = try assess(a, input ++ "\n#challenge a unicode pass", Fixture{});
    try std.testing.expect(complete.approved("a") and !complete.approved("b") and !complete.approved("unknown"));
    _ = try std.json.Stringify.valueAlloc(a, complete, .{});
}

test "reject malformed, duplicate and orphaned evidence" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]Str{ "#fidelity higher 0", "#fidelity lower 2", "#proxy a 1", "#fidelity lower .5\n#proxy a nan", "#fidelity higher 1\n#proxy b 0\n#proxy b 2" }) |bad|
        try std.testing.expectError(error.InvalidFidelity, assess(a, bad, Fixture{}));
    for ([_]Str{ "#require time", "#challenge a x pass", "#require x\n#challenge z x pass", "#require x\n#challenge a x fail\n#challenge a x pass" }) |bad|
        try std.testing.expectError(error.InvalidChallenge, assess(a, bad, Fixture{}));
}
