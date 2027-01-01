//! Deterministic search on a finite categorical product. No allocation or RNG:
//! O(samples² * metrics + available * samples * axes) per decision.
const std = @import("std");

pub const Policy = enum { grid, population, surrogate };
pub const Sample = struct { id: usize, losses: []const f64 };
const Point = [12]u16;

fn decode(id: usize, sizes: []const usize) Point {
    var point: Point = @splat(0);
    var rest = id;
    var i = sizes.len;
    while (i > 0) {
        i -= 1;
        point[i] = @intCast(rest % sizes[i]);
        rest /= sizes[i];
    }
    return point;
}

fn distance(a: Point, b: Point, axes: usize) usize {
    var d: usize = 0;
    for (a[0..axes], b[0..axes]) |x, y| d += @intFromBool(x != y);
    return d;
}

fn dominates(a: Sample, b: Sample) bool {
    var strict = false;
    for (a.losses, b.losses) |x, y| {
        if (x > y) return false;
        strict = strict or x < y;
    }
    return strict;
}

fn real(n: usize) f64 {
    return @floatFromInt(n);
}

/// `available` is sorted and nonempty. Samples have equal-length vectors of
/// normalized losses (smaller is better). Ties between candidates keep lowest ID.
pub fn choose(policy: Policy, sizes: []const usize, available: []const usize, samples: []const Sample) usize {
    if (policy == .grid or samples.len == 0 or available.len == 1) return available[0];

    var points: [128]Point = undefined;
    var means: [128]f64 = undefined;
    var front: [128]usize = undefined;
    var count: usize = 0;
    for (samples, 0..) |s, i| {
        points[i] = decode(s.id, sizes);
        var sum: f64 = 0;
        for (s.losses) |loss| sum += loss;
        means[i] = sum / real(@max(1, s.losses.len));
        for (samples) |other| {
            if (dominates(other, s)) break;
        } else {
            front[count] = i;
            count += 1;
        }
    }

    // Cycle the first parent's focus through the compromise and objective
    // extremes. Mate it with the most distant Pareto elite, breaking distance
    // ties by mean loss. A singleton front gives mutation-only search.
    const focus = samples.len % (samples[0].losses.len + 1);
    var a = front[0];
    var best = std.math.inf(f64);
    for (front[0..count]) |i| {
        const loss = if (focus == 0) means[i] else samples[i].losses[focus - 1];
        if (loss < best) {
            best = loss;
            a = i;
        }
    }
    var b = a;
    var farthest: usize = 0;
    for (front[0..count]) |i| {
        const d = distance(points[a], points[i], sizes.len);
        if (d > farthest or (d == farthest and means[i] < means[b])) {
            b = i;
            farthest = d;
        }
    }

    var winner = available[0];
    best = std.math.inf(f64);
    for (available) |id| {
        const child = decode(id, sizes);
        // Score every feasible crossover directly. A gene from neither
        // parent costs one mutation; reward distance from the nearest trial.
        var mutations: usize = 0;
        for (0..sizes.len) |j| {
            if (child[j] != points[a][j] and child[j] != points[b][j]) mutations += 1;
        }
        var nearest = sizes.len;
        var mass: f64 = 0;
        var weighted: f64 = 0;
        for (points[0..samples.len], means[0..samples.len]) |point, mean| {
            const d = distance(child, point, sizes.len);
            nearest = @min(nearest, d);
            if (policy == .surrogate) {
                // Hamming kernel K=4^-d. Include dominated observations too.
                const weight = 1.0 / real(@as(usize, 1) << @intCast(2 * d));
                mass += weight;
                weighted += weight * mean;
            }
        }
        var score = 0.15 * real(mutations) - 0.05 * real(nearest);
        if (policy == .surrogate) {
            // Kernel regression with an exploration discount for low local
            // support. 1/sqrt(1+mass) is a heuristic, not a calibrated error.
            score += weighted / mass - 0.2 / @sqrt(1.0 + mass);
        }
        if (score < best) {
            best = score;
            winner = id;
        }
    }
    return winner;
}

test "grid and cold start follow mixed-radix order through gaps" {
    const sizes = &[_]usize{ 2, 3, 4 };
    const point = decode(17, sizes);
    try std.testing.expectEqualSlices(u16, &.{ 1, 1, 1 }, point[0..3]);
    inline for (std.meta.tags(Policy)) |policy| {
        try std.testing.expectEqual(5, choose(policy, sizes, &.{ 5, 17 }, &.{}));
    }
}

test "diverse Pareto parents favor balanced crossover over mutation" {
    const samples = [_]Sample{
        .{ .id = 0, .losses = &.{ 0, 1 } },
        .{ .id = 15, .losses = &.{ 1, 0 } },
    };
    const sizes = &[_]usize{ 2, 2, 2, 2 };
    try std.testing.expectEqual(1, choose(.grid, sizes, &.{ 1, 3, 7 }, &samples));
    try std.testing.expectEqual(3, choose(.population, sizes, &.{ 1, 3, 7 }, &samples));
}

test "singleton elite mutates one gene, excluding dominated parent" {
    const samples = [_]Sample{
        .{ .id = 3, .losses = &.{ 0, 1 } },
        .{ .id = 8, .losses = &.{ 0, 0 } },
    };
    try std.testing.expectEqual(5, choose(.population, &.{ 3, 3 }, &.{ 0, 5, 6 }, &samples));
}

test "surrogate learns from a poor neighbor to break a crossover tie" {
    const samples = [_]Sample{
        .{ .id = 0, .losses = &.{ 0, 0.4 } },
        .{ .id = 4, .losses = &.{ 0.4, 0 } },
        .{ .id = 2, .losses = &.{ 1, 1 } },
    };
    try std.testing.expectEqual(1, choose(.population, &.{ 2, 3 }, &.{ 1, 3 }, &samples));
    try std.testing.expectEqual(3, choose(.surrogate, &.{ 2, 3 }, &.{ 1, 3 }, &samples));
}
