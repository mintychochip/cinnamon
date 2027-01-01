//! Object-local deformations. Only vertex positions change; indices stay stable.
const std = @import("std");
const mesh = @import("mesh.zig");
const Vec = mesh.Vec;
const Allocator = std.mem.Allocator;

pub const Options = struct {
    mode: enum { twist, bend, taper, stretch, smooth, cast, displace, wave },
    axis: enum { X, Y, Z } = .Z,
    weights: ?[]const f64 = null,
    vertex_group: ?[]const u8 = null,
    invert: bool = false,
    factor: f64 = 0.5,
    angle: ?f64 = null,
    limits: [2]f64 = .{ 0, 1 },
    iterations: u32 = 1,
    axes: [3]bool = .{ true, true, true },
    size: f64 = 0,
    radius: f64 = 0,
    strength: f64 = 1,
    mid_level: f64 = 0.5,
    height: f64 = 0.5,
    width: f64 = 1.5,
    narrowness: f64 = 1.5,
    speed: f64 = 0.25,
    time_offset: f64 = 0,
    start: [2]f64 = .{ 0, 0 },
};

fn weights(m: mesh.Mesh, o: Options) !?[]const f64 {
    var values = o.weights;
    if (o.vertex_group) |name| {
        if (values != null) return error.InvalidWeights;
        for (m.attributes orelse &.{}) |attr| {
            if (attr.domain == .point and std.mem.eql(u8, attr.name, name)) {
                values = attr.values;
                break;
            }
        } else return error.MissingVertexGroup;
    }
    if (values) |v| {
        if (v.len != m.vertices.len) return error.InvalidWeights;
        for (v) |w| if (!(w >= 0 and w <= 1)) return error.InvalidWeights;
    }
    return values;
}

fn weight(values: ?[]const f64, invert: bool, i: usize) f64 {
    const v = values orelse return 1;
    return if (invert) 1 - v[i] else v[i];
}

fn sq(x: f64) f64 {
    return x * x;
}

fn length(p: Vec) f64 {
    return @sqrt(sq(p[0]) + sq(p[1]) + sq(p[2]));
}

// Smoothing averages incident edge midpoints simultaneously, not in index order.
fn smooth(a: Allocator, vertices: []Vec, edges: []const mesh.Edge, o: Options, group: ?[]const f64) !void {
    if (o.iterations > 1000 or (edges.len + vertices.len) * o.iterations > 100_000_000) return error.TooManyIterations;
    const sums = try a.alloc(Vec, vertices.len);
    const counts = try a.alloc(u32, vertices.len);
    @memset(counts, 0);
    for (edges) |e| {
        counts[e[0]] += 1;
        counts[e[1]] += 1;
    }
    for (0..o.iterations) |_| {
        @memset(sums, @splat(0));
        for (edges) |e| {
            for (0..3) |j| {
                const mid = (vertices[e[0]][j] + vertices[e[1]][j]) * 0.5;
                sums[e[0]][j] += mid;
                sums[e[1]][j] += mid;
            }
        }
        for (vertices, sums, counts, 0..) |*p, sum, count, i| {
            const w = o.factor * weight(group, o.invert, i);
            const divisor: f64 = @floatFromInt(@max(count, 1));
            for (0..3) |j| {
                if (o.axes[j]) p[j] += w * (sum[j] / divisor - p[j]);
            }
        }
    }
}

const Span = struct { lo: f64, hi: f64, rate: f64 };

fn span(vertices: []const Vec, along: usize, o: Options) Span {
    var lo = vertices[0][along];
    var hi = lo;
    for (vertices) |p| {
        lo = @min(lo, p[along]);
        hi = @max(hi, p[along]);
    }
    const begin = lo + (hi - lo) * o.limits[0];
    const end = lo + (hi - lo) * o.limits[1];
    const amount = if (o.mode == .bend or o.mode == .twist) o.angle orelse o.factor else o.factor;
    return .{ .lo = begin, .hi = end, .rate = if (end > begin) amount / (end - begin) else 0 };
}

fn simple(p: Vec, o: Options, along: usize, s: Span) Vec {
    const t = std.math.clamp(p[along], s.lo, s.hi);
    const u = (along + 1) % 3;
    const v = (along + 2) % 3;
    const theta = t * s.rate;
    var q = p;
    switch (o.mode) {
        .twist => {
            q[u] = p[u] * @cos(theta) - p[v] * @sin(theta);
            q[v] = p[u] * @sin(theta) + p[v] * @cos(theta);
        },
        .bend => {
            if (s.rate == 0) return p;
            // Continue tangentially beyond the arc, rather than pinning the ends.
            const radial: usize = if (o.axis == .Y) 0 else 1;
            const extra = p[along] - t;
            const sn = @sin(theta);
            const cs = @cos(theta);
            q[along] = (1 / s.rate - p[radial]) * sn + extra * cs;
            q[radial] = 2 * sq(@sin(theta * 0.5)) / s.rate + p[radial] * cs + extra * sn;
        },
        .taper => {
            q[u] *= 1 + theta;
            q[v] *= 1 + theta;
        },
        .stretch => {
            const scale = 1 + s.rate * (sq(t) - 1);
            q[u] *= scale;
            q[v] *= scale;
            q[along] += theta;
        },
        else => unreachable,
    }
    return q;
}

pub fn apply(a: Allocator, m: mesh.Mesh, o: Options, frame: i32) !mesh.Mesh {
    const group = try weights(m, o);
    if (!(0 <= o.limits[0] and o.limits[0] <= o.limits[1] and o.limits[1] <= 1)) return error.InvalidLimits;
    if (!(o.width > 0 and o.narrowness >= 0 and o.size >= 0 and o.radius >= 0)) return error.InvalidDeformation;
    if (m.vertices.len == 0) return m;
    const vertices = try a.dupe(Vec, m.vertices);
    const axis: usize = @backingInt(o.axis);
    const along: usize = if (o.mode == .bend) (if (axis == 2) 0 else 2) else axis;
    const s = span(vertices, along, o);
    var size = o.size;
    if (o.mode == .cast and size == 0) {
        for (vertices) |p| size += length(p);
        size /= @floatFromInt(vertices.len);
    }
    if (o.mode == .smooth) {
        try smooth(a, vertices, m.edges, o, group);
    } else for (vertices, 0..) |*point, i| {
        const p = point.*;
        const w = weight(group, o.invert, i);
        if (w == 0) continue;
        switch (o.mode) {
            .smooth => unreachable,
            .cast => {
                const r = length(p);
                if (r == 0 or (o.radius > 0 and r > o.radius)) continue;
                for (0..3) |j| {
                    if (o.axes[j]) point[j] += w * o.factor * (size * (p[j] / r) - p[j]);
                }
            },
            .displace => point[axis] += w * o.strength * (1 - o.mid_level),
            .wave => {
                const r = @sqrt(sq(p[0] - o.start[0]) + sq(p[1] - o.start[1]));
                const phase = r - (@as(f64, @floatFromInt(frame)) - o.time_offset) * o.speed;
                if (@abs(phase) < o.width) point[2] += w * o.height * (@exp(-sq(phase * o.narrowness)) - @exp(-sq(o.width * o.narrowness)));
            },
            else => {
                const q = simple(p, o, along, s);
                for (0..3) |j| point[j] += w * (q[j] - p[j]);
            },
        }
    }
    for (vertices) |p| for (p) |x| if (!std.math.isFinite(x) or @abs(x) > 1e50) return error.InvalidVertex;
    var out = m;
    out.vertices = vertices;
    return out;
}

test "Blender 5.0.1 synthetic limited simple deform end positions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const m: mesh.Mesh = .{ .vertices = &.{ .{ -2, -3, -4 }, .{ 2, 3, 4 }, .{ 1, 1, 1 } }, .faces = &.{} };
    const expected = [_]Vec{ .{ 0.316888, 3.591599, 4 }, .{ 0.398157, 3.357008, 4 }, .{ 3, 4.5, 4 }, .{ 3.5, 5.25, 4.5 } };
    inline for (.{ .twist, .bend, .taper, .stretch }, expected) |mode, reference| {
        const out = try apply(arena.allocator(), m, .{ .mode = mode, .factor = 1, .limits = .{ 0.25, 0.75 } }, 1);
        for (reference, out.vertices[1]) |x, y| try std.testing.expectApproxEqAbs(x, y, 1e-6);
    }
}

test "weighted edge smoothing, unchanged source and invalid inputs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m: mesh.Mesh = .{ .vertices = &.{ .{ 0, 0, 1 }, .{ 4, 0, 2 } }, .edges = &.{.{ 0, 1 }}, .faces = &.{}, .attributes = &.{.{ .name = "w", .domain = .point, .values = &.{ 0, 0.5 } }} };
    const out = try apply(a, m, .{ .mode = .smooth, .vertex_group = "w", .iterations = 2, .factor = 1 }, 1);
    try std.testing.expectEqual(m.vertices[0], out.vertices[0]);
    try std.testing.expectEqual(2.25, out.vertices[1][0]);
    try std.testing.expectEqual(4, m.vertices[1][0]);
    try std.testing.expectError(error.InvalidWeights, apply(a, m, .{ .mode = .cast, .weights = &.{1} }, 1));
    try std.testing.expectError(error.InvalidLimits, apply(a, m, .{ .mode = .bend, .limits = .{ 1, 0 } }, 1));
}
