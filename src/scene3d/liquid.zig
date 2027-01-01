//! Equal-mass position-based fluid, replayed in local space.
const std = @import("std");
const mesh = @import("mesh.zig");
const V = @Vector(3, f64);
const Cell = [3]i64;
const Allocator = std.mem.Allocator;

pub const Options = struct {
    start_frame: i32 = 1,
    fps: f64 = 24,
    substeps: u32 = 4,
    iterations: u32 = 4,
    spacing: f64 = 0.1,
    gravity: mesh.Vec = .{ 0, 0, -9.81 },
    velocity: mesh.Vec = .{ 0, 0, 0 },
    viscosity: f64 = 0.05,
    bounds_min: mesh.Vec = .{ -2, -2, -2 },
    bounds_max: mesh.Vec = .{ 2, 2, 2 },
    velocity_attributes: bool = false,
};

fn mul(v: V, s: f64) V {
    return v * @as(V, @splat(s));
}

fn norm2(v: V) f64 {
    return @reduce(.Add, v * v);
}

fn limit(v: V, cap: f64) V {
    const d = @sqrt(norm2(v));
    return if (d > cap) mul(v, cap / d) else v;
}

fn clamp(v: V, o: Options) V {
    return @max(@as(V, o.bounds_min), @min(v, @as(V, o.bounds_max)));
}

const Particle = struct {
    p: V,
    v: V,
    next: usize = 0,
    density: f64 = 1,
    grad: V = @splat(0),
    denom: f64 = 0,
    lambda: f64 = 0,
    delta: V = @splat(0),
};

// Poly6 in units of support radius h=2*spacing. Its normalization
// cancels against the target sum for a filled cubic lattice (incl. self).
const rest = 1 + 6 * 0.75 * 0.75 * 0.75 + 12 * 0.125 + 8 * 0.015625;
const Pair = struct { i: usize, j: usize, weight: f64, gradient: V, separation: V };
const Grid = struct {
    heads: std.AutoHashMapUnmanaged(Cell, usize) = .empty,
    pairs: std.ArrayList(Pair) = .empty,
    budget: usize = 60_000_000,

    // Insert after querying so every pair is visited once, in stable order.
    fn build(g: *Grid, a: Allocator, ps: []Particle, h: f64) !void {
        g.heads.clearRetainingCapacity();
        g.pairs.clearRetainingCapacity();
        for (ps, 0..) |*p, i| {
            p.density = 1;
            p.grad = @splat(0);
            p.denom = 0;
            p.delta = @splat(0);
            var c: Cell = undefined;
            inline for (&c, 0..) |*x, k| x.* = @intFromFloat(@floor(p.p[k] / h));
            const offsets = [_]i64{ -1, 0, 1 };
            for (offsets) |x| for (offsets) |y| for (offsets) |z| {
                var j = g.heads.get(.{ c[0] + x, c[1] + y, c[2] + z }) orelse continue;
                while (j != ps.len) : (j = ps[j].next) {
                    if (g.budget == 0) return error.LiquidTooLarge;
                    g.budget -= 1;
                    const q = &ps[j];
                    const r = mul(p.p - q.p, 1 / h);
                    const r2 = norm2(r);
                    if (r2 >= 1) continue;
                    if (g.pairs.items.len >= 400_000) return error.LiquidTooLarge;
                    const t = 1 - r2;
                    const w = t * t * t;
                    const grad = mul(r, -6 * t * t);
                    p.density += w;
                    q.density += w;
                    p.grad += grad;
                    q.grad -= grad;
                    p.denom += norm2(grad);
                    q.denom += norm2(grad);
                    // Short-range guard where Poly6's derivative vanishes.
                    const d = @sqrt(r2);
                    var dir: V = @splat(0);
                    if (d > 1e-12) dir = mul(r, 1 / d) else dir = switch ((i + j) % 3) {
                        0 => .{ 1, 0, 0 },
                        1 => .{ 0, 1, 0 },
                        else => .{ 0, 0, 1 },
                    };
                    try g.pairs.append(a, .{ .i = i, .j = j, .weight = w, .gradient = grad, .separation = mul(dir, 0.5 * @max(0, 0.3 - d)) });
                }
            };
            const entry = try g.heads.getOrPut(a, c);
            p.next = if (entry.found_existing) entry.value_ptr.* else ps.len;
            entry.value_ptr.* = i;
        }
    }

    fn project(g: Grid, ps: []Particle, o: Options, h: f64) void {
        // Unilateral constraint: underdense surface particles exert no tension.
        for (ps) |*p| p.lambda = -@max(0, p.density - rest) / (p.denom + norm2(p.grad) + 0.01);
        for (g.pairs.items) |pair| {
            const p = &ps[pair.i];
            const q = &ps[pair.j];
            const correction = mul(pair.gradient, p.lambda + q.lambda) + pair.separation;
            p.delta += correction;
            q.delta -= correction;
        }
        for (ps) |*p| p.p = clamp(p.p + mul(limit(p.delta, 0.1), h), o);
    }
};

pub fn apply(a: Allocator, m: mesh.Mesh, o: Options, frame: i32) !mesh.Mesh {
    if (!(o.fps >= 1 and o.fps <= 1000 and o.spacing >= 1e-5 and o.spacing <= 1e4 and o.viscosity >= 0 and o.viscosity <= 1) or
        o.iterations == 0 or o.iterations > 32 or o.substeps == 0 or o.substeps > 64) return error.InvalidLiquid;
    for (o.bounds_min, o.bounds_max, o.gravity, o.velocity) |lo, hi, g, v| {
        if (!(lo >= -1e6 and hi <= 1e6 and lo < hi and @abs(g) <= 1e6 and @abs(v) <= 1e6)) return error.InvalidLiquid;
    }
    const n = m.vertices.len;
    if (n == 0) return error.InvalidLiquid;
    const elapsed: u64 = @intCast(@max(0, @as(i64, frame) - o.start_frame));
    const steps = elapsed * o.substeps;
    if (n > 20_000 or elapsed > 10_000 or steps * n * (o.iterations + 1) > 3_000_000) return error.LiquidTooLarge;
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const tmp = scratch.allocator();
    const ps = try tmp.alloc(Particle, n);
    const vertices = try a.alloc(mesh.Vec, n);
    for (ps, m.vertices) |*p, v| {
        for (v, o.bounds_min, o.bounds_max) |x, lo, hi| if (!(x >= lo and x <= hi)) return error.InvalidLiquid;
        p.* = .{ .p = v, .v = o.velocity };
    }
    const dt = 1 / (o.fps * @as(f64, @floatFromInt(o.substeps)));
    const h = 2 * o.spacing;
    const max_speed = 0.5 * o.spacing / dt;
    var grid: Grid = .{};
    for (0..steps) |_| {
        for (ps, vertices) |*p, *prev| {
            prev.* = p.p;
            p.v = limit(p.v + mul(o.gravity, dt), max_speed);
            p.p = clamp(p.p + mul(p.v, dt), o);
        }
        for (0..o.iterations) |_| {
            try grid.build(tmp, ps, h);
            grid.project(ps, o, h);
        }
        for (ps, vertices) |*p, prev| p.v = limit(mul(p.p - @as(V, prev), 1 / dt), max_speed);
        // Symmetric XSPH weights sum to at most one per particle.
        try grid.build(tmp, ps, h);
        for (grid.pairs.items) |pair| {
            const p = &ps[pair.i];
            const q = &ps[pair.j];
            const dv = mul(q.v - p.v, o.viscosity * pair.weight / @max(p.density, q.density));
            p.delta += dv;
            q.delta -= dv;
        }
        for (ps) |*p| {
            p.v += p.delta;
            inline for (0..3) |k| {
                if ((p.p[k] == o.bounds_min[k] and p.v[k] < 0) or (p.p[k] == o.bounds_max[k] and p.v[k] > 0)) p.v[k] = 0;
            }
        }
    }
    for (ps, vertices) |p, *v| v.* = p.p;
    var out: mesh.Mesh = .{ .vertices = vertices, .faces = &.{} };
    if (o.velocity_attributes) {
        const attrs = try a.alloc(mesh.Attribute, 3);
        for (attrs, [_][]const u8{ "velocity_x", "velocity_y", "velocity_z" }, 0..) |*attr, name, k| {
            const values = try a.alloc(f64, n);
            for (ps, values) |p, *x| x.* = @as(mesh.Vec, p.v)[k];
            attr.* = .{ .name = name, .domain = .point, .values = values };
        }
        out.attributes = attrs;
    }
    return out;
}

test "free fall, floor and deterministic replay" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m: mesh.Mesh = .{ .vertices = &.{.{ 0, 0, 0 }}, .faces = &.{} };
    const o: Options = .{ .velocity_attributes = true, .bounds_min = .{ -1, -1, -0.1 } };
    const early = try apply(a, m, o, 2);
    try std.testing.expectApproxEqAbs(-9.81 / 24.0, early.attributes.?[2].values[0], 1e-10);
    const late = try apply(a, m, o, 24);
    try std.testing.expectEqual(-0.1, late.vertices[0][2]);
    try std.testing.expectEqual(0, late.attributes.?[2].values[0]);
    try std.testing.expectEqual(early.vertices[0], (try apply(a, m, o, 2)).vertices[0]);
}

test "pressure decompresses a dense volume across grid cells without attracting free surfaces" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var points: [27]mesh.Vec = undefined;
    for (&points, 0..) |*p, i| for (0..3) |k| {
        p[k] = (@as(f64, @floatFromInt((i / ([_]usize{ 1, 3, 9 })[k]) % 3)) - 1) * 0.075;
    };
    const o: Options = .{ .gravity = @splat(0), .substeps = 1 };
    const out = try apply(arena.allocator(), .{ .vertices = &points, .faces = &.{} }, o, 2);
    try std.testing.expect(out.vertices[14][0] > 0.075);
    try std.testing.expectApproxEqAbs(0, out.vertices[13][0], 1e-12);
    const sparse = try apply(arena.allocator(), .{ .vertices = points[0..2], .faces = &.{} }, o, 2);
    try std.testing.expectEqual(points[0], sparse.vertices[0]);
}

test "reject malformed options, positions and excess work" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m: mesh.Mesh = .{ .vertices = &.{.{ 0, 0, 0 }}, .faces = &.{} };
    try std.testing.expectError(error.InvalidLiquid, apply(a, m, .{ .spacing = std.math.nan(f64) }, 1));
    try std.testing.expectError(error.InvalidLiquid, apply(a, m, .{ .bounds_min = .{ 1, 1, 1 } }, 1));
    try std.testing.expectError(error.InvalidLiquid, apply(a, m, .{ .iterations = 0 }, 2));
    try std.testing.expectError(error.LiquidTooLarge, apply(a, m, .{ .start_frame = std.math.minInt(i32) }, std.math.maxInt(i32)));
}
