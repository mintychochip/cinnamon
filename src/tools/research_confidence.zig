//! Confidence filter for tradeoff's eligible rows. The nth #sample for each
//! candidate must describe the same block (seed, case, machine, ...). Assume
//! independent identically distributed blocks and a fixed comparison set and
//! sample size, not repeated looks or adaptive reuse of the evaluation data.
//! Within a block, candidates and metrics may be arbitrarily correlated.
//!
//! A deletion requires ordinary point Pareto dominance AND, for each metric,
//! evidence that the paired probability of a strict win exceeds 1/2. This
//! tests typical wins, not expected magnitude. Ties count against the winner.
//! Testing every metric as a conjunction needs no metric correction: under
//! the null at least one must pass spuriously. Bonferroni across all ordered
//! eligible pairs bounds false deletions in this archive call at 5%.
//! Summary rows alone determine hard-limit eligibility; samples cannot
//! reinstate a rejected row. Without samples, ±noise is treated as a hard
//! uncertainty band, not as a standard error or a statistical guarantee.
const std = @import("std");

const Samples = std.ArrayList(f64); // row-major, one list per candidate

pub fn archive(arena: std.mem.Allocator, input: []const u8, ds: anytype) ![]const []const u8 {
    const samples = try arena.alloc(Samples, ds.candidates.len);
    @memset(samples, .empty);
    var paired = false;
    var lines = std.mem.splitScalar(u8, input, '\n');
    while (lines.next()) |line| {
        var tokens = std.mem.tokenizeAny(u8, line, " \t\r");
        if (!std.mem.eql(u8, tokens.next() orelse continue, "#sample")) continue;
        paired = true;
        const name = tokens.next() orelse return error.InvalidSample;
        const row = for (ds.candidates, samples) |c, *s| {
            if (std.mem.eql(u8, c.name, name)) break s;
        } else return error.InvalidSample;
        for (ds.metrics) |_| {
            const token = tokens.next() orelse return error.InvalidSample;
            const value = std.fmt.parseFloat(f64, token) catch return error.InvalidSample;
            if (!std.math.isFinite(value)) return error.InvalidSample;
            try row.append(arena, value);
        }
        if (tokens.next() != null) return error.InvalidSample;
    }

    var eligible: usize = 0;
    var repeats: usize = 0;
    for (ds.candidates, samples) |c, s| {
        if (!c.eligible) continue;
        const n = s.items.len / ds.metrics.len;
        if (paired and (n < 3 or (eligible != 0 and repeats != n))) return error.UnalignedSamples;
        repeats = n;
        eligible += 1;
    }
    const threshold = if (paired and eligible > 1) requiredWins(repeats, eligible) else 0;
    var names: std.ArrayList([]const u8) = .empty;
    outer: for (ds.candidates, 0..) |b, j| {
        if (!b.eligible) continue;
        for (ds.candidates, 0..) |a, i| {
            if (i == j or !a.eligible) continue;
            if (dominates(ds.metrics, a, b, samples[i].items, samples[j].items, threshold)) continue :outer;
        }
        try names.append(arena, b.name);
    }
    return names.items;
}

fn dominates(metrics: anytype, a: anytype, b: @TypeOf(a), x: []const f64, y: []const f64, threshold: usize) bool {
    var strict = false;
    for (metrics, a.values, b.values, 0..) |m, av, bv, k| {
        const higher = m.dir == .higher;
        const high = if (higher) av else bv;
        const low = if (higher) bv else av;
        if (high.value < low.value) return false;
        if (high.value > low.value) strict = true;
        if (threshold == 0) {
            if (high.value == low.value and high.noise == 0 and low.noise == 0) continue;
            if (high.value - high.noise <= low.value + low.noise) return false;
        } else {
            var wins: usize = 0;
            var offset = k;
            while (offset < x.len) : (offset += metrics.len) {
                if (if (higher) x[offset] > y[offset] else x[offset] < y[offset]) wins += 1;
            }
            if (wins < threshold) return false;
        }
    }
    return strict;
}

// Exact Binomial(n, 1/2) upper tail. Normalize masses around the mode to
// avoid overflowing factorials or underflowing the initial 2^-n for long logs.
fn requiredWins(n: usize, eligible: usize) usize {
    const mode = n / 2;
    var total: f64 = if (n % 2 == 0) 1 else 2;
    var mass: f64 = 1;
    var k = mode;
    while (k > 0) : (k -= 1) {
        mass *= @as(f64, @floatFromInt(k)) / @as(f64, @floatFromInt(n - k + 1));
        total += 2 * mass;
    }
    const cutoff = 0.05 * total / @as(f64, @floatFromInt(eligible * (eligible - 1)));
    // By symmetry P(X >= n-k) = P(X <= k). Accumulate from the mode
    // downwards by subtracting each mass from the lower half.
    var tail = if (n % 2 == 0) (total + 1) / 2 else total / 2;
    mass = 1;
    k = mode;
    while (k > 0 and tail > cutoff) : (k -= 1) {
        tail -= mass;
        mass *= @as(f64, @floatFromInt(k)) / @as(f64, @floatFromInt(n - k + 1));
    }
    return if (tail > cutoff) n + 1 else n - k;
}

const Fixture = struct {
    const Metric = struct { dir: enum { lower, higher } };
    const Value = struct { value: f64, noise: f64 = 0 };
    const Row = struct { name: []const u8, eligible: bool = true, values: []const Value };
    metrics: []const Metric = &.{ .{ .dir = .lower }, .{ .dir = .higher } },
    candidates: []const Row = &.{
        .{ .name = "a", .values = &.{ .{ .value = 1, .noise = 1 }, .{ .value = 4 } } },
        .{ .name = "b", .values = &.{ .{ .value = 3, .noise = 1 }, .{ .value = 3 } } },
        .{ .name = "bad", .eligible = false, .values = &.{ .{ .value = 0 }, .{ .value = 9 } } },
    },
};

const pair = "#sample a 1 4\n#sample b 3 3\n";

test "touching bands preserve both; paired wins can resolve them, never restore excluded rows" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const arena = pool.allocator();
    const triple = pair ++ pair ++ pair;
    for ([_][]const u8{ "", triple, triple ++ pair ++ pair ++ "#sample a 1 2\n#sample b 3 3\n" }) |log| {
        try std.testing.expectEqual(@as(usize, 2), (try archive(arena, log, Fixture{})).len);
    }
    const kept = try archive(arena, triple ++ triple ++ "#sample bad 0 9\n", Fixture{});
    try std.testing.expectEqual(@as(usize, 1), kept.len);
    try std.testing.expectEqualStrings("a", kept[0]);
}

test "no samples: separated bands and exact ties allow dominance" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const ds = Fixture{ .candidates = &.{
        (Fixture{}).candidates[0],
        .{ .name = "b", .values = &.{ .{ .value = 4, .noise = 1 }, .{ .value = 4 } } },
    } };
    const kept = try archive(pool.allocator(), "#samples ignored", ds);
    try std.testing.expectEqual(@as(usize, 1), kept.len);
    try std.testing.expectEqualStrings("a", kept[0]);
}

test "malformed or incomplete repeats never silently fall back" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    for ([_][]const u8{ "#sample", "#sample x 1 2", "#sample a 1", "#sample b 1 2 3", "#sample a nan 2", "#sample bad 1 inf" }) |log| {
        try std.testing.expectError(error.InvalidSample, archive(pool.allocator(), log, Fixture{}));
    }
    for ([_][]const u8{ pair ++ pair, pair ++ pair ++ pair ++ "#sample b 1 2", "#sample a 1 2\n#sample a 1 2\n#sample a 1 2" }) |log| {
        try std.testing.expectError(error.UnalignedSamples, archive(pool.allocator(), log, Fixture{}));
    }
}

test "exact one-sided sign thresholds account for ordered pairs" {
    try std.testing.expectEqual(@as(usize, 6), requiredWins(5, 2));
    try std.testing.expectEqual(@as(usize, 6), requiredWins(6, 2));
    try std.testing.expectEqual(@as(usize, 7), requiredWins(6, 3));
    try std.testing.expectEqual(@as(usize, 9), requiredWins(10, 2));
    try std.testing.expectEqual(@as(usize, 9), requiredWins(9, 3));
}
