//! Negative inside. A uniform Freudenthal grid gives adjacent cells identical
//! face diagonals; every cut grid edge owns exactly one mesh vertex.
const std = @import("std");
const mesh = @import("mesh.zig");
const Vec = mesh.Vec;
const Allocator = std.mem.Allocator;
const Ball = struct { center: Vec = @splat(0), radius: f64 = 1 };
const Shape = union(enum) {
    sphere: Ball,
    box: struct { center: Vec = @splat(0), half_size: Vec },
    cylinder: struct { center: Vec = @splat(0), radius: f64, half_height: f64 },
    torus: struct { center: Vec = @splat(0), radius: f64, minor_radius: f64 },
    metaballs: struct { balls: []const Ball, threshold: f64 = 1 },
};
const Term = struct {
    shape: Shape,
    combine: enum { @"union", intersection, difference } = .@"union",
    smooth: f64 = 0,
};
pub const Options = struct {
    terms: []const Term,
    resolution: usize = 32,
    size: f64 = 4,
    iso: f64 = 0,
};

fn positive(x: f64) !void {
    if (!(x >= 1e-6 and x <= 1e6)) return error.InvalidField;
}
fn center(v: Vec) !void {
    for (v) |x| if (!(@abs(x) <= 1e6)) return error.InvalidField;
}
fn validate(o: Options) !void {
    if (o.resolution < 4 or o.terms.len == 0 or !(@abs(o.iso) <= 1e6)) return error.InvalidField;
    if (o.resolution > 128 or o.terms.len > 256) return error.FieldWorkLimit;
    try positive(o.size);
    if (o.terms[0].combine != .@"union" or o.terms[0].smooth != 0) return error.InvalidField;
    var cost = o.terms.len;
    for (o.terms) |t| {
        if (!(t.smooth >= 0 and t.smooth <= 1e6)) return error.InvalidField;
        switch (t.shape) {
            .metaballs => |m| {
                if (m.balls.len == 0) return error.InvalidField;
                if (m.balls.len > 256) return error.FieldWorkLimit;
                cost += m.balls.len;
                try positive(m.threshold);
                for (m.balls) |b| {
                    try center(b.center);
                    try positive(b.radius);
                }
            },
            .box => |b| {
                try center(b.center);
                for (b.half_size) |x| try positive(x);
            },
            inline else => |s, kind| {
                try center(s.center);
                try positive(s.radius);
                if (kind == .cylinder) try positive(s.half_height);
                if (kind == .torus) {
                    try positive(s.minor_radius);
                    if (s.minor_radius >= s.radius) return error.InvalidField;
                }
            },
        }
    }
    const n = o.resolution + 1;
    if (cost > 32_000_000 / (n * n * n)) return error.FieldWorkLimit;
}
fn sub(a: Vec, b: Vec) Vec {
    return .{ a[0] - b[0], a[1] - b[1], a[2] - b[2] };
}
fn dot(a: Vec, b: Vec) f64 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}
fn sq(x: f64) f64 {
    return x * x;
}
fn distance(shape: Shape, p: Vec) f64 {
    switch (shape) {
        .metaballs => |m| {
            var density: f64 = 0;
            for (m.balls) |b| {
                const d = sub(p, b.center);
                const w = @max(0, (4 - dot(d, d) / sq(b.radius)) / 3);
                density += w * w * w;
            }
            return m.threshold - density;
        },
        .sphere => |s| {
            const d = sub(p, s.center);
            return @sqrt(dot(d, d)) - s.radius;
        },
        .box => |b| {
            var q: Vec = undefined;
            for (&q, sub(p, b.center), b.half_size) |*v, x, h| v.* = @abs(x) - h;
            return @min(0, @max(q[0], q[1], q[2])) + @sqrt(sq(@max(0, q[0])) + sq(@max(0, q[1])) + sq(@max(0, q[2])));
        },
        inline .torus, .cylinder => |s, kind| {
            const d = sub(p, s.center);
            const r = @sqrt(sq(d[0]) + sq(d[1])) - s.radius;
            if (kind == .torus) return @sqrt(sq(r) + sq(d[2])) - s.minor_radius;
            const z = @abs(d[2]) - s.half_height;
            return @min(0, @max(r, z)) + @sqrt(sq(@max(0, r)) + sq(@max(0, z)));
        },
    }
}
fn smoothMin(a: f64, b: f64, k: f64) f64 {
    if (k == 0) return @min(a, b);
    const h = @max(0, 1 - @abs(a - b) / k);
    return @min(a, b) - 0.25 * k * h * h;
}
fn sample(o: Options, p: Vec) f64 {
    var v = distance(o.terms[0].shape, p);
    for (o.terms[1..]) |t| {
        const d = distance(t.shape, p);
        v = switch (t.combine) {
            .@"union" => smoothMin(v, d, t.smooth),
            .intersection => -smoothMin(-v, -d, t.smooth),
            .difference => -smoothMin(-v, d, t.smooth),
        };
    }
    return v - o.iso;
}

const Grid = struct {
    a: Allocator,
    n: usize,
    step: f64,
    values: []f64,
    cuts: std.AutoHashMapUnmanaged([2]u32, u32) = .empty,
    vertices: std.ArrayList(Vec) = .empty,
    faces: std.ArrayList(mesh.Face) = .empty,

    fn position(g: *const Grid, i: usize) Vec {
        var p: Vec = undefined;
        for (&p, [_]usize{ i % g.n, i / g.n % g.n, i / g.n / g.n }) |*v, j| {
            v.* = g.step * (@as(f64, @floatFromInt(j)) - 0.5 * @as(f64, @floatFromInt(g.n - 1)));
        }
        return p;
    }
    // Always key inside first. Treat exact zeros as exterior and keep cuts
    // just off both endpoints to avoid coincident triangles on lattice hits.
    fn cut(g: *Grid, i: usize, j: usize) !u32 {
        const entry = try g.cuts.getOrPut(g.a, .{ @intCast(i), @intCast(j) });
        if (!entry.found_existing) {
            const t = std.math.clamp(g.values[i] / (g.values[i] - g.values[j]), 1e-5, 1 - 1e-5);
            var v = g.position(i);
            for (&v, g.position(j)) |*x, y| x.* += t * (y - x.*);
            entry.value_ptr.* = @intCast(g.vertices.items.len);
            try g.vertices.append(g.a, v);
        }
        return entry.value_ptr.*;
    }
    fn triangle(g: *Grid, a: u32, b: u32, c: u32, outward: Vec) !void {
        if (g.faces.items.len >= 500_000) return error.FieldWorkLimit;
        const face = try g.a.create([3]u32);
        face.* = .{ a, b, c };
        if (dot(mesh.normal(g.vertices.items, face), outward) < 0) std.mem.swap(u32, &face[1], &face[2]);
        try g.faces.append(g.a, face);
    }
    fn tetra(g: *Grid, ids: [4]usize) !void {
        var inside: [4]usize = undefined;
        var outside: [4]usize = undefined;
        var ni: usize = 0;
        var no: usize = 0;
        for (ids) |i| {
            if (g.values[i] < 0) {
                inside[ni] = i;
                ni += 1;
            } else {
                outside[no] = i;
                no += 1;
            }
        }
        if (ni == 0 or no == 0) return;
        const dir = sub(g.position(outside[0]), g.position(inside[0]));
        const a = try g.cut(inside[0], outside[0]);
        if (ni == 1) return g.triangle(a, try g.cut(inside[0], outside[1]), try g.cut(inside[0], outside[2]), dir);
        if (no == 1) return g.triangle(a, try g.cut(inside[1], outside[0]), try g.cut(inside[2], outside[0]), dir);
        const b = try g.cut(inside[0], outside[1]);
        const c = try g.cut(inside[1], outside[1]);
        const d = try g.cut(inside[1], outside[0]);
        try g.triangle(a, b, c, dir);
        try g.triangle(a, c, d, dir);
    }
};

pub fn create(a: Allocator, o: Options) !mesh.Mesh {
    try validate(o);
    const r = o.resolution;
    const n = r + 1;
    var g: Grid = .{ .a = a, .n = n, .step = o.size / @as(f64, @floatFromInt(r)), .values = try a.alloc(f64, n * n * n) };
    defer a.free(g.values);
    defer g.cuts.deinit(a);
    for (g.values, 0..) |*v, i| {
        v.* = sample(o, g.position(i));
        if (v.* <= 0 and (i % n == 0 or i % n == r or i / n % n == 0 or i / n % n == r or i / n / n == 0 or i / n / n == r)) return error.FieldTouchesBoundary;
    }
    const ring = [6]usize{ 1, 1 + n, n, n + n * n, n * n, 1 + n * n };
    for (0..r) |z| for (0..r) |y| for (0..r) |x| {
        const i = (z * n + y) * n + x;
        const first = g.values[i] < 0;
        const last = i + 1 + n + n * n;
        if ((g.values[last] < 0) == first) {
            for (ring) |j| {
                if ((g.values[i + j] < 0) != first) break;
            } else continue;
        }
        for (ring, 0..) |j, k| try g.tetra(.{ i, i + j, i + ring[(k + 1) % 6], last });
    };
    if (g.faces.items.len == 0) return error.EmptyField;
    return mesh.init(a, g.vertices.items, g.faces.items);
}

test "lattice-aligned sphere has outward normals, welded opposite half edges and near analytic volume" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = try create(a, .{ .terms = &.{.{ .shape = .{ .sphere = .{} } }} });
    try std.testing.expectApproxEqAbs(4 * std.math.pi / 3.0, @import("geometry.zig").measure(m).volume, 0.05);
    try std.testing.expectEqual(m.edges.len + 2, m.vertices.len + m.faces.len);
    var edges: std.AutoHashMapUnmanaged(mesh.Edge, void) = .empty;
    for (m.faces) |f| {
        try std.testing.expectEqual(3, f.len);
        try std.testing.expect(dot(mesh.normal(m.vertices, f), m.vertices[f[0]]) > 0);
        for (f, 0..) |i, j| try std.testing.expect(!(try edges.getOrPut(a, .{ i, f[(j + 1) % 3] })).found_existing);
    }
    for (m.edges) |e| try std.testing.expect(edges.contains(e) and edges.contains(.{ e[1], e[0] }));
}

test "JSON field blends compact kernels and carves a through hole" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const o = try std.json.parseFromSliceLeaky(Options, a,
        \\{"terms":[{"shape":{"metaballs":{"balls":[{"center":[-0.6,0,0],"radius":0.55},{"center":[0.6,0,0],"radius":0.55}]}}},
        \\{"shape":{"cylinder":{"radius":0.18,"half_height":1}},"combine":"difference","smooth":0.07}]}
    , .{});
    try std.testing.expect(distance(o.terms[0].shape, @splat(0)) < 0);
    try std.testing.expect(sample(o, @splat(0)) > 0);
    const m = try create(a, o);
    try std.testing.expectEqual(m.edges.len, m.vertices.len + m.faces.len);
}

test "torus and box intersection, hard and smooth union" {
    const ring: Term = .{ .shape = .{ .torus = .{ .radius = 1, .minor_radius = 0.3 } } };
    var slab: Term = .{ .shape = .{ .box = .{ .half_size = .{ 1.5, 1.5, 0.1 } } }, .combine = .intersection };
    const p: Vec = .{ 1, 0, 0.2 };
    try std.testing.expect(sample(.{ .terms = &.{ ring, slab } }, p) > 0);
    slab.combine = .@"union";
    const hard = sample(.{ .terms = &.{ ring, slab } }, p);
    slab.smooth = 0.5;
    try std.testing.expect(hard < 0 and sample(.{ .terms = &.{ ring, slab } }, p) < hard);
}

test "reject invalid, clipped, empty and excessive fields" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sphere: Term = .{ .shape = .{ .sphere = .{} } };
    try std.testing.expectError(error.InvalidField, create(a, .{ .terms = &.{} }));
    try std.testing.expectError(error.InvalidField, create(a, .{ .terms = &.{sphere}, .size = std.math.nan(f64) }));
    try std.testing.expectError(error.InvalidField, create(a, .{ .terms = &.{.{ .shape = .{ .sphere = .{ .radius = 0 } } }} }));
    try std.testing.expectError(error.FieldTouchesBoundary, create(a, .{ .terms = &.{sphere}, .size = 2 }));
    try std.testing.expectError(error.EmptyField, create(a, .{ .terms = &.{sphere}, .iso = -2 }));
    try std.testing.expectError(error.FieldWorkLimit, create(a, .{ .terms = &@as([16]Term, @splat(sphere)), .resolution = 128 }));
}
