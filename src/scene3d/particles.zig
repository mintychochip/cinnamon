//! Seeded surface roots. All motion is evaluated in local space without frame history.
const std = @import("std");
const mesh = @import("mesh.zig");
const curve = @import("curve.zig");
const triangulation = @import("triangulation.zig");
const V = @Vector(3, f64);

pub const Options = struct {
    mode: enum { emitter, hair } = .emitter,
    count: ?u32 = null,
    density: ?f64 = null,
    seed: u64 = 0,
    density_attribute: ?[]const u8 = null,
    start_frame: i32 = 1,
    end_frame: ?i32 = null,
    fps: f64 = 24,
    lifetime: f64 = 2,
    speed: f64 = 1,
    gravity: mesh.Vec = .{ 0, 0, -9.81 },
    length: f64 = 1,
    length_attribute: ?[]const u8 = null,
    segments: usize = 6,
    curvature: f64 = 0,
    clump: f64 = 0,
    clumps: usize = 4,
    radius: f64 = 0,
    sides: usize = 5,
};

fn scale(v: V, s: f64) V {
    return v * @as(V, @splat(s));
}
fn cross(a: V, b: V) V {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}
fn squared(v: V) f64 {
    return @reduce(.Add, v * v);
}
fn mask(m: mesh.Mesh, name: ?[]const u8) !?[]const f64 {
    const key = name orelse return null;
    for (m.attributes orelse &.{}) |attr| {
        if (!std.mem.eql(u8, attr.name, key)) continue;
        if (attr.domain != .point or attr.values.len != m.vertices.len) return error.InvalidAttribute;
        for (attr.values) |x| if (!(x >= 0 and x <= 1)) return error.InvalidAttribute;
        return attr.values;
    }
    return error.InvalidAttribute;
}
fn weight(values: ?[]const f64, face: mesh.Face, bary: V) f64 {
    const w = values orelse return 1;
    return @reduce(.Add, bary * V{ w[face[0]], w[face[1]], w[face[2]] });
}

const Root = struct {
    pos: V,
    normal: V,
    length: f64,

    fn point(r: Root, t: f64, curvature: f64) V {
        const axis: V = if (@abs(r.normal[2]) < 0.9) .{ 0, 0, 1 } else .{ 0, 1, 0 };
        const tangent = cross(axis, r.normal);
        return r.pos + scale(r.normal, r.length * t) + scale(tangent, curvature * r.length * t * t / @sqrt(squared(tangent)));
    }
};

fn hair(a: std.mem.Allocator, roots: []const Root, o: Options) !mesh.Mesh {
    const rings = o.segments + 1;
    const tube = o.radius > 0;
    const stride = rings * (if (tube) o.sides else 1);
    const vertices = try a.alloc(mesh.Vec, roots.len * stride);
    const edges = try a.alloc(mesh.Edge, if (tube) 0 else roots.len * o.segments);
    const faces = try a.alloc(mesh.Face, if (tube) roots.len * o.segments * o.sides else 0);
    const quads = try a.alloc([4]u32, faces.len);
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    for (roots, 0..) |root, i| {
        var guide = root;
        var best = std.math.inf(f64);
        if (o.clump > 0) {
            for (roots[0..@min(o.clumps, roots.len)]) |candidate| {
                const distance = squared(candidate.pos - root.pos);
                if (distance < best) {
                    guide = candidate;
                    best = distance;
                }
            }
        }
        var path: [65]mesh.Vec = undefined;
        for (path[0..rings], 0..) |*p, j| {
            const t = @as(f64, @floatFromInt(j)) / @as(f64, @floatFromInt(o.segments));
            const v = root.point(t, o.curvature);
            p.* = v + scale(guide.point(t, o.curvature) - v, o.clump * t * t);
        }
        const base = i * stride;
        if (tube) {
            defer _ = scratch.reset(.retain_capacity);
            const swept = try curve.create(scratch.allocator(), .{ .points = path[0..rings], .bevel = o.radius, .segments = o.sides, .caps = false });
            @memcpy(vertices[base..][0..stride], swept.vertices);
            for (swept.faces, i * swept.faces.len..) |f, k| {
                for (&quads[k], f) |*index, v| index.* = @intCast(base + v);
                faces[k] = &quads[k];
            }
        } else {
            @memcpy(vertices[base..][0..stride], path[0..rings]);
            for (0..o.segments) |j| edges[i * o.segments + j] = .{ @intCast(base + j), @intCast(base + j + 1) };
        }
    }
    return mesh.validate(a, .{ .vertices = vertices, .edges = edges, .faces = faces });
}

pub fn apply(a: std.mem.Allocator, m: mesh.Mesh, o: Options, frame: i32) !mesh.Mesh {
    const end = o.end_frame orelse o.start_frame;
    if (end < o.start_frame or !(o.fps >= 1 and o.fps <= 1000) or !(o.lifetime > 0 and o.lifetime <= 1e12)) return error.InvalidParticles;
    for (o.gravity ++ [_]f64{o.speed}) |x| if (!(@abs(x) <= 1e12)) return error.InvalidParticles;
    if (!(o.length > 0 and o.length <= 1e12) or !(o.radius >= 0 and o.radius <= 1e12) or !(@abs(o.curvature) <= 100) or !(o.clump >= 0 and o.clump <= 1)) return error.InvalidParticles;
    if (o.segments < 1 or o.segments > 64 or o.sides < 3 or o.sides > 32 or o.clumps < 1 or o.clumps > 64) return error.InvalidParticles;
    if (o.density) |d| if (o.count != null or !(d >= 0 and std.math.isFinite(d))) return error.InvalidParticles;
    const density = try mask(m, o.density_attribute);
    const lengths = try mask(m, o.length_attribute);
    var n: usize = 0;
    for (m.faces) |face| {
        n += face.len - 2;
        if (n > 500_000) return error.MeshTooLarge;
    }
    if (n == 0) return error.EmptySurface;
    const tris = try triangulation.triangulate(a, .{ .vertices = m.vertices, .faces = m.faces }, @intCast(n));
    const cdf = try a.alloc(f64, n);
    var area: f64 = 0;
    for (tris.faces, cdf) |f, *sum| {
        const p: V = m.vertices[f[0]];
        area += 0.5 * @sqrt(squared(cross(@as(V, m.vertices[f[1]]) - p, @as(V, m.vertices[f[2]]) - p)));
        sum.* = area;
    }
    const requested = if (o.density) |d| @round(d * area) else @as(f64, @floatFromInt(o.count orelse 100));
    if (!(requested <= 100_000)) return error.MeshTooLarge;
    const count: usize = @intFromFloat(requested);
    const is_hair = o.mode == .hair;
    if (is_hair and count * (o.segments + 1) * (if (o.radius > 0) o.sides else 1) > 500_000) return error.MeshTooLarge;
    const roots = try a.alloc(Root, if (is_hair) count else 0);
    const points = try a.alloc(mesh.Vec, if (is_hair) 0 else count);
    var used: usize = 0;
    var prng = std.Random.DefaultPrng.init(o.seed);
    const rng = prng.random();
    for (0..count) |i| {
        // Draw before culling so a root keeps its identity as other particles die.
        const target = rng.float(f64) * area;
        var lo: usize = 0;
        var hi = n - 1;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            if (target < cdf[mid]) hi = mid else lo = mid + 1;
        }
        const f = tris.faces[lo];
        const u = @sqrt(rng.float(f64));
        const v = rng.float(f64) * u;
        const bary: V = .{ 1 - u, u - v, v };
        if (rng.float(f64) >= weight(density, f, bary)) continue;
        var p: V = @splat(0);
        inline for (0..3) |j| p += scale(m.vertices[f[j]], bary[j]);
        const normal: V = mesh.normal(m.vertices, f);
        if (is_hair) {
            const len = o.length * weight(lengths, f, bary);
            if (len == 0) continue;
            roots[used] = .{ .pos = p, .normal = normal, .length = len };
        } else {
            const span: i64 = @as(i64, end) - o.start_frame + 1;
            const birth = o.start_frame + @divFloor(span * @as(i64, @intCast(i)), @as(i64, @intCast(count)));
            const t = @as(f64, @floatFromInt(frame - birth)) / o.fps;
            if (t < 0 or t >= o.lifetime) continue;
            points[used] = p + scale(normal, o.speed * t) + scale(o.gravity, 0.5 * t * t);
        }
        used += 1;
    }
    if (is_hair) return hair(a, roots[0..used], o);
    return mesh.init(a, points[0..used], &.{});
}

const plane = mesh.Mesh{ .vertices = &.{ .{ 0, 0, 0 }, .{ 2, 0, 0 }, .{ 2, 2, 0 }, .{ 0, 2, 0 } }, .faces = &.{&.{ 0, 1, 2, 3 }} };

test "area density, seed, ballistic lifetime and backward seek" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var o = Options{ .density = 5, .seed = 17, .lifetime = 2, .gravity = .{ 0, 0, -4 } };
    const moving = try apply(a, plane, o, 25);
    try std.testing.expectEqual(20, moving.vertices.len);
    try std.testing.expectEqual(0, moving.edges.len);
    try std.testing.expectEqual(0, (try apply(a, plane, o, 49)).vertices.len);
    try std.testing.expectEqual(0, (try apply(a, plane, o, 0)).vertices.len);
    const birth = try apply(a, plane, o, 1);
    for (birth.vertices, moving.vertices) |b, p| {
        try std.testing.expect(b[0] >= 0 and b[0] <= 2 and b[1] >= 0 and b[1] <= 2);
        try std.testing.expectEqual(mesh.Vec{ b[0], b[1], -1 }, p);
    }
    try std.testing.expectEqualSlices(mesh.Vec, moving.vertices, (try apply(a, plane, o, 25)).vertices);
    o.seed += 1;
    try std.testing.expect(birth.vertices[0][0] != (try apply(a, plane, o, 1)).vertices[0][0]);
    o.end_frame = 4;
    try std.testing.expectEqual(10, (try apply(a, plane, o, 2)).vertices.len);
}

test "hair mask, length, bend, clump, tube topology and limits" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var m = plane;
    m.attributes = &.{ .{ .name = "half", .domain = .point, .values = &.{ 0.5, 0.5, 0.5, 0.5 } }, .{ .name = "none", .domain = .point, .values = &.{ 0, 0, 0, 0 } } };
    var o = Options{ .mode = .hair, .count = 3, .length = 4, .length_attribute = "half", .segments = 2, .curvature = 0.5, .clump = 1, .clumps = 1 };
    const hair_mesh = try apply(a, m, o, 1);
    const v = hair_mesh.vertices;
    try std.testing.expectEqual(9, v.len);
    try std.testing.expectEqual(6, hair_mesh.edges.len);
    try std.testing.expectApproxEqAbs(2.0, v[2][2], 1e-12);
    try std.testing.expectApproxEqAbs(1.0, v[2][0] - v[0][0], 1e-12);
    for (0..3) |k| try std.testing.expectApproxEqAbs(v[2][k], v[8][k], 1e-12);
    o.radius = 0.01;
    const tubes = try apply(a, m, o, 7);
    try std.testing.expectEqual(45, tubes.vertices.len);
    try std.testing.expectEqual(30, tubes.faces.len);
    try std.testing.expectEqual(75, tubes.edges.len);
    o.density_attribute = "none";
    try std.testing.expectEqual(0, (try apply(a, m, o, 1)).vertices.len);
    o.density_attribute = "unknown";
    try std.testing.expectError(error.InvalidAttribute, apply(a, m, o, 1));
    o.density_attribute = null;
    o.count = 100_000;
    try std.testing.expectError(error.MeshTooLarge, apply(a, m, o, 1));
    try std.testing.expectError(error.MeshTooLarge, apply(a, m, .{ .density = 1e300 }, 1));
    try std.testing.expectError(error.InvalidParticles, apply(a, m, .{ .fps = 0 }, 1));
}
