//! ON_SURFACE wrapping. Nearest searches use target-local space; projection
//! distances are measured along the selected axis of the deformed object.
const std = @import("std");
const mesh = @import("mesh.zig");
const tr = @import("transform.zig");
const Allocator = std.mem.Allocator;
const V = @Vector(3, f64);

pub const Options = struct {
    target: []const u8,
    method: enum { nearest_surfacepoint, nearest_vertex, project } = .nearest_surfacepoint,
    offset: f64 = 0,
    axis: enum { x, y, z } = .z,
    positive: bool = true,
    negative: bool = false,
    limit: f64 = 0,
    weights: ?[]const f64 = null,
};
fn scale(x: f64) V {
    return @splat(x);
}
fn dot(x: V, y: V) f64 {
    return @reduce(.Add, x * y);
}
fn cross(a: V, b: V) V {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}

const Best = struct {
    squared: f64 = std.math.inf(f64),
    position: V = undefined,

    fn consider(self: *Best, p: V, q: V) void {
        const distance = dot(q - p, q - p);
        if (distance < self.squared) self.* = .{ .squared = distance, .position = q };
    }
    fn edge(self: *Best, p: V, a: V, b: V) void {
        const d = b - a;
        const length2 = dot(d, d);
        if (length2 == 0) return;
        const t = std.math.clamp(dot(p - a, d) / length2, 0, 1);
        self.consider(p, a + scale(t) * d);
    }
    fn triangle(self: *Best, p: V, a: V, b: V, c: V) void {
        const n = cross(b - a, c - a);
        const d = dot(n, n);
        // If the normal projection misses, the closest point is on an edge.
        if (d > 0 and dot(cross(b - a, p - a), n) >= 0 and dot(cross(c - b, p - b), n) >= 0 and dot(cross(a - c, p - c), n) >= 0) {
            self.consider(p, p - n * scale(dot(n, p - a) / d));
        } else {
            self.edge(p, a, b);
            self.edge(p, b, c);
            self.edge(p, c, a);
        }
    }
    fn project(self: *Best, p: V, ray: V, a: V, b: V, c: V, o: Options) void {
        const u = b - a;
        const v = c - a;
        const h = cross(ray, v);
        const det = dot(u, h);
        if (det == 0) return;
        const s = p - a;
        const x = dot(s, h) / det;
        if (!(x >= 0 and x <= 1)) return;
        const q = cross(s, u);
        const y = dot(ray, q) / det;
        if (!(y >= 0 and x + y <= 1)) return;
        const t = dot(v, q) / det;
        if ((t > 0 and !o.positive) or (t < 0 and !o.negative) or (o.limit > 0 and @abs(t) > o.limit)) return;
        self.consider(p, p + scale(t) * ray);
    }
};

pub fn apply(a: Allocator, m: mesh.Mesh, target: mesh.Mesh, to_target: mesh.Matrix, o: Options) !mesh.Mesh {
    if (!std.math.isFinite(o.offset) or !std.math.isFinite(o.limit) or o.limit < 0) return error.InvalidShrinkwrap;
    if (o.method == .project and !o.positive and !o.negative) return error.InvalidDirection;
    if (o.weights) |weights| {
        if (weights.len != m.vertices.len) return error.InvalidWeight;
        for (weights) |w| if (!(w >= 0 and w <= 1)) return error.InvalidWeight;
    }
    const inv = try tr.inverse(to_target);
    const i: usize = @backingInt(o.axis);
    const ray: V = .{ to_target[0][i], to_target[1][i], to_target[2][i] };
    var count: usize = 0;
    for (target.faces) |face| count += face.len - 2;
    const size = if (o.method == .nearest_vertex) target.vertices.len else count;
    if (size == 0 or m.vertices.len == 0) return m;
    if (m.vertices.len > 64_000_000 / size) return error.ShrinkwrapTooComplex;
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const faces: []const mesh.Face = if (o.method == .nearest_vertex) &.{} else (try @import("triangulation.zig").triangulate(scratch.allocator(), target, @intCast(count))).faces;
    const positions = try a.dupe(mesh.Vec, m.vertices);
    for (positions, 0..) |*v, index| {
        const weight = if (o.weights) |values| values[index] else 1;
        if (weight == 0) continue;
        const p: V = tr.point(to_target, v.*);
        for (@as(mesh.Vec, p)) |component| if (!(@abs(component) <= 1e50)) return error.InvalidCoordinate;
        var best = Best{};
        if (o.method == .nearest_vertex) {
            for (target.vertices) |point| best.consider(p, point);
        } else for (faces) |f| {
            const x = target.vertices[f[0]];
            const y = target.vertices[f[1]];
            const z = target.vertices[f[2]];
            if (o.method == .project) best.project(p, ray, x, y, z, o) else best.triangle(p, x, y, z);
        }
        if (!std.math.isFinite(best.squared) or best.squared == 0) continue;
        const hit: V = tr.point(inv, best.position);
        const start: V = v.*;
        const delta = hit - start;
        const distance = if (o.method == .project) @sqrt(dot(delta, delta)) else @sqrt(best.squared);
        if (distance > 0) v.* = start + delta * scale(weight * (1 - o.offset / distance));
    }
    var result = m;
    result.vertices = positions;
    return mesh.validate(a, result);
}

test "nearest triangle boundary, interior, weights and project misses" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const floor = try mesh.init(a, &.{ .{ 0, 0, 0 }, .{ 2, 0, 0 }, .{ 0, 2, 0 } }, &.{&.{ 0, 1, 2 }});
    const m = try mesh.init(a, &.{ .{ 2, 2, 1 }, .{ 0.5, 0.5, 2 }, .{ 0.5, 0.5, -1 } }, &.{});
    const identity = try tr.local(.{});
    const closest = try apply(a, m, floor, identity, .{ .target = "t", .weights = &.{ 1, 0.5, 0 } });
    try std.testing.expectEqual(mesh.Vec{ 1, 1, 0 }, closest.vertices[0]);
    try std.testing.expectEqual(mesh.Vec{ 0.5, 0.5, 1 }, closest.vertices[1]);
    try std.testing.expectEqual(m.vertices[2], closest.vertices[2]);
    const projected = try apply(a, m, floor, identity, .{ .target = "t", .method = .project, .negative = true, .limit = 1 });
    try std.testing.expectEqualSlices(mesh.Vec, m.vertices[0..2], projected.vertices[0..2]);
    try std.testing.expectEqual(mesh.Vec{ 0.5, 0.5, 0 }, projected.vertices[2]);
    try std.testing.expectError(error.InvalidWeight, apply(a, m, floor, identity, .{ .target = "t", .weights = &.{1} }));
}
