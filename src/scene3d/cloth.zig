//! Local-space position-based dynamics. Each evaluation starts from rest.
const std = @import("std");
const mesh = @import("mesh.zig");
const V = @Vector(3, f64);
const Allocator = std.mem.Allocator;

pub const Options = struct {
    start_frame: i32 = 1,
    fps: f64 = 24,
    substeps: u32 = 4,
    iterations: u32 = 6,
    gravity: mesh.Vec = .{ 0, 0, -9.81 },
    damping: f64 = 0.01,
    structural: f64 = 1,
    shear: f64 = 0.8,
    bend: f64 = 0.15,
    pins: []const u32 = &.{},
    floor_z: ?f64 = null,
    sphere: ?struct { center: mesh.Vec, radius: f64 } = null,
};

fn scale(v: V, s: f64) V {
    return v * @as(V, @splat(s));
}

fn length(v: V) f64 {
    return @sqrt(@reduce(.Add, v * v));
}

fn validate(o: Options) !void {
    if (!(o.fps >= 1 and o.fps <= 1000) or o.substeps == 0 or o.substeps > 64 or o.iterations == 0 or o.iterations > 64) return error.InvalidCloth;
    for ([_]f64{ o.structural, o.shear, o.bend, o.damping }) |x| if (!(x >= 0 and x <= 1)) return error.InvalidCloth;
    for (o.gravity) |x| if (!(@abs(x) <= 1e12)) return error.InvalidCloth;
    if (o.floor_z) |z| if (!(@abs(z) <= 1e12)) return error.InvalidCloth;
    if (o.sphere) |s| {
        for (s.center) |x| if (!(@abs(x) <= 1e12)) return error.InvalidCloth;
        if (!(s.radius > 0 and s.radius <= 1e12)) return error.InvalidCloth;
        if (o.floor_z) |z| if (s.center[2] - s.radius < z) return error.InvalidCloth;
    }
}

const Link = struct {
    i: u32,
    j: u32,
    rest: f64,
    stiffness: f64,

    fn project(l: Link, p: []V, pinned: []const bool) void {
        if (pinned[l.i] and pinned[l.j]) return;
        const delta = p[l.j] - p[l.i];
        const d = length(delta);
        if (d == 0) return;
        const share: f64 = if (pinned[l.i] or pinned[l.j]) 1 else 0.5;
        const correction = scale(scale(delta, 1 / d), (d - l.rest) * l.stiffness * share);
        if (!pinned[l.i]) p[l.i] += correction;
        if (!pinned[l.j]) p[l.j] -= correction;
    }
};

const Network = struct {
    a: Allocator,
    vertices: []const mesh.Vec,
    links: std.ArrayList(Link) = .empty,

    fn add(net: *Network, i: u32, j: u32, k: f64) !void {
        if (k == 0 or i == j) return;
        const distance = length(@as(V, net.vertices[i]) - @as(V, net.vertices[j]));
        if (distance == 0) return error.DegenerateCloth;
        try net.links.append(net.a, .{ .i = i, .j = j, .rest = distance, .stiffness = k });
    }
};

fn constraints(a: Allocator, m: mesh.Mesh, o: Options) ![]const Link {
    var net: Network = .{ .a = a, .vertices = m.vertices };
    for (m.edges) |e| try net.add(e[0], e[1], o.structural);
    // At each endpoint of a shared edge, join the two off-edge neighbors.
    // Triangles share the same opposite vertex at both ends, so link once.
    var sides: std.AutoHashMapUnmanaged(mesh.Edge, ?mesh.Edge) = .empty;
    for (m.faces) |f| {
        if (f.len == 4) {
            try net.add(f[0], f[2], o.shear);
            try net.add(f[1], f[3], o.shear);
        }
        for (f, 0..) |i, k| {
            const j = f[(k + 1) % f.len];
            const left = f[(k + f.len - 1) % f.len];
            const right = f[(k + 2) % f.len];
            const pair: mesh.Edge = if (i < j) .{ left, right } else .{ right, left };
            const entry = try sides.getOrPut(a, .{ @min(i, j), @max(i, j) });
            if (!entry.found_existing) {
                entry.value_ptr.* = pair;
                continue;
            }
            const prev = entry.value_ptr.* orelse return error.NonManifoldCloth;
            entry.value_ptr.* = null;
            try net.add(prev[0], pair[0], o.bend);
            if (prev[0] != prev[1] or pair[0] != pair[1]) try net.add(prev[1], pair[1], o.bend);
        }
    }
    return net.links.items;
}

fn collide(p: *V, o: Options) void {
    if (o.floor_z) |z| p[2] = @max(z, p[2]);
    if (o.sphere) |s| {
        const center: V = s.center;
        const offset = p.* - center;
        const d = length(offset);
        if (d < s.radius) p.* = center + (if (d == 0) V{ 0, 0, s.radius } else scale(offset, s.radius / d));
    }
}

pub fn apply(a: Allocator, m: mesh.Mesh, o: Options, frame: i32) !mesh.Mesh {
    try validate(o);
    const n = m.vertices.len;
    const frames: u64 = @intCast(@max(0, @as(i64, frame) - o.start_frame));
    if (frames > 10000 or n > 100000 or m.edges.len > 300000 or m.faces.len > 150000) return error.ClothWorkLimit;
    if (n == 0 or o.pins.len > n) return error.InvalidCloth;
    for (m.faces) |f| if (f.len != 3 and f.len != 4) return error.InvalidClothFace;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const tmp = arena.allocator();
    const checked = try mesh.validate(tmp, m);
    const pinned = try tmp.alloc(bool, n);
    @memset(pinned, false);
    for (o.pins) |i| {
        if (i >= n or pinned[i]) return error.InvalidClothPin;
        pinned[i] = true;
    }
    const links = try constraints(tmp, checked, o);
    const steps = frames * o.substeps;
    if (steps * o.iterations * (n + links.len) > 50000000) return error.ClothWorkLimit;
    if (steps == 0) return m;
    const p = try tmp.alloc(V, n);
    const old = try tmp.alloc(V, n);
    for (m.vertices, p) |v, *pos| pos.* = v;
    @memcpy(old, p);
    const dt = 1 / (o.fps * @as(f64, @floatFromInt(o.substeps)));
    const accel = scale(o.gravity, dt * dt);
    for (0..steps) |_| {
        for (p, old, pinned) |*pos, *last, fixed| {
            if (fixed) continue;
            const displacement = scale(pos.* - last.*, 1 - o.damping) + accel;
            last.* = pos.*;
            pos.* += displacement;
        }
        for (0..o.iterations) |_| {
            for (links) |link| link.project(p, pinned);
            for (p, pinned) |*pos, fixed| if (!fixed) {
                collide(pos, o);
            };
        }
    }
    const out = try a.alloc(mesh.Vec, n);
    errdefer a.free(out);
    for (out, p) |*v, pos| {
        v.* = pos;
        for (v.*) |x| if (!(@abs(x) <= 1e50)) return error.InvalidVertex;
    }
    var result = m;
    result.vertices = out;
    return result;
}

test "pinned sheet sags, preserves attributes, and seeks from rest" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var m = try mesh.init(a, &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 1, 1, 0 }, .{ 0, 1, 0 } }, &.{&.{ 0, 1, 2, 3 }});
    m.attributes = &.{.{ .name = "weight", .domain = .point, .values = &.{ 0, 0, 1, 1 } }};
    m.uvs = &.{ .{ 0, 0 }, .{ 1, 0 }, .{ 1, 1 }, .{ 0, 1 } };
    const o: Options = .{ .pins = &.{ 0, 1 } };
    const later = try apply(a, m, o, 10);
    try std.testing.expectEqualSlices(mesh.Vec, m.vertices[0..2], later.vertices[0..2]);
    try std.testing.expect(later.vertices[2][2] < -0.2);
    try std.testing.expect(later.attributes.?.ptr == m.attributes.?.ptr and later.uvs.?.ptr == m.uvs.?.ptr);
    try std.testing.expectEqualSlices(mesh.Vec, m.vertices, (try apply(a, m, o, 0)).vertices);
    try std.testing.expectEqualSlices(mesh.Vec, later.vertices, (try apply(a, m, o, 10)).vertices);
}

test "edge, quad diagonals and cross-face bend links constrain falling points" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = try mesh.init(a, &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 1, 1, 0 }, .{ 0, 1, 0 }, .{ 2, 0, 0 }, .{ 2, 1, 0 } }, &.{ &.{ 0, 1, 2, 3 }, &.{ 1, 4, 5, 2 } });
    for ([_]u32{ 1, 2, 4 }, 0..) |i, k| {
        const out = try apply(a, m, .{ .pins = &.{0}, .structural = if (k == 0) 1 else 0, .shear = if (k == 1) 1 else 0, .bend = if (k == 2) 1 else 0 }, 12);
        try std.testing.expectApproxEqAbs(length(m.vertices[i]), length(out.vertices[i]), 0.01);
    }
}

test "gravity, damping and floor and sphere contacts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m: mesh.Mesh = .{ .vertices = &.{.{ 0, 0, 0 }}, .faces = &.{} };
    var o: Options = .{ .fps = 1, .substeps = 1, .gravity = .{ 0, 0, -1 }, .damping = 0 };
    try std.testing.expectEqual(-3.0, (try apply(a, m, o, 3)).vertices[0][2]);
    o.damping = 1;
    try std.testing.expectEqual(-2.0, (try apply(a, m, o, 3)).vertices[0][2]);
    o.floor_z = -1.5;
    try std.testing.expectEqual(-1.5, (try apply(a, m, o, 3)).vertices[0][2]);
    o.sphere = .{ .center = .{ 0, 0, -1 }, .radius = 0.5 };
    try std.testing.expectEqual(-0.5, (try apply(a, m, o, 2)).vertices[0][2]);
}

test "validation and bounded replay even across extreme signed frames" {
    const a = std.testing.allocator;
    const m: mesh.Mesh = .{ .vertices = &.{.{ 0, 0, 0 }}, .faces = &.{} };
    try std.testing.expectError(error.InvalidClothPin, apply(a, m, .{ .pins = &.{1} }, 1));
    try std.testing.expectError(error.InvalidCloth, apply(a, m, .{ .damping = std.math.nan(f64) }, 1));
    try std.testing.expectError(error.ClothWorkLimit, apply(a, m, .{ .start_frame = std.math.minInt(i32) }, std.math.maxInt(i32)));
    try std.testing.expectError(error.ClothWorkLimit, apply(a, .{ .vertices = &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 } }, .faces = &.{} }, .{ .iterations = 64, .substeps = 64 }, 10001));
}
