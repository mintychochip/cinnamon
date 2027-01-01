//! Boundary CSG for outward-oriented solids with planar convex faces.
//! Like mesh.init, apply returns arena-owned data. This is floating-point
//! geometry, not an exact predicate kernel: keep features above tolerance.
const std = @import("std");
const mesh = @import("mesh.zig");
const Vec = mesh.Vec;
const Allocator = std.mem.Allocator;

pub const Mode = enum { union_, intersection, difference };

fn sub(a: Vec, b: Vec) Vec {
    return .{ a[0] - b[0], a[1] - b[1], a[2] - b[2] };
}
fn dot(a: Vec, b: Vec) f64 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}
fn cross(a: Vec, b: Vec) Vec {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}
fn length(v: Vec) f64 {
    return @sqrt(dot(v, v));
}
fn interpolate(a: Vec, b: Vec, t: f64) Vec {
    var result: Vec = undefined;
    for (&result, a, b) |*p, x, y| p.* = x + t * (y - x);
    return result;
}

fn volume(m: mesh.Mesh) f64 {
    var sum: f64 = 0;
    for (m.faces) |f| {
        const origin = m.vertices[0];
        const p = sub(m.vertices[f[0]], origin);
        for (2..f.len) |i| sum += dot(p, cross(sub(m.vertices[f[i - 1]], origin), sub(m.vertices[f[i]], origin)));
    }
    return sum / 6;
}

// Each oriented edge has a twin and every vertex has one connected fan.
fn checkSolid(a: Allocator, m: mesh.Mesh) !void {
    var successor: std.AutoHashMapUnmanaged(mesh.Edge, u32) = .empty;
    const degrees = try a.alloc(usize, m.vertices.len);
    @memset(degrees, 0);
    const start = try a.alloc(u32, m.vertices.len);
    for (m.faces) |f| {
        var prev = f[f.len - 1];
        for (f, 0..) |v, i| {
            const next = f[(i + 1) % f.len];
            const entry = try successor.getOrPut(a, .{ v, next });
            if (entry.found_existing) return error.NonManifold;
            entry.value_ptr.* = prev;
            degrees[v] += 1;
            start[v] = next;
            prev = v;
        }
    }
    for (degrees, 0..) |degree, i| {
        // Two incident polygons are valid at a subdivided straight edge.
        if (degree < 2) return error.NonManifold;
        var next = start[i];
        for (1..degree + 1) |count| {
            next = successor.get(.{ @intCast(i), next }) orelse return error.NonManifold;
            if ((next == start[i]) != (count == degree)) return error.NonManifold;
        }
    }
    for (m.edges) |edge| if (!successor.contains(edge)) return error.UnsupportedLooseEdge;
    if (m.faces.len != 0 and volume(m) <= 0) return error.InvalidOrientation;
}

const Plane = struct {
    origin: Vec,
    n: Vec,
    fn distance(self: Plane, p: Vec) f64 {
        return dot(self.n, sub(p, self.origin));
    }
};
const Polygon = struct { points: []const Vec, plane: Plane };
const Polygons = std.ArrayList(Polygon);
const Context = struct { a: Allocator, eps: f64 };

fn polygons(ctx: Context, m: mesh.Mesh) ![]Polygon {
    try checkSolid(ctx.a, m);
    const result = try ctx.a.alloc(Polygon, m.faces.len);
    for (m.faces, result) |face, *poly| {
        const points = try ctx.a.alloc(Vec, face.len);
        for (face, points) |i, *p| p.* = m.vertices[i];
        const origin = points[0];
        var n: Vec = @splat(0);
        for (2..points.len) |i| {
            const area = cross(sub(points[i - 1], origin), sub(points[i], origin));
            for (&n, area) |*v, x| v.* += x;
        }
        const norm = length(n);
        if (norm <= ctx.eps * ctx.eps) return error.DegenerateFace;
        for (&n) |*v| v.* /= norm;
        const plane = Plane{ .origin = origin, .n = n };
        var prev = points[points.len - 1];
        for (points) |p| {
            if (@abs(plane.distance(p)) > ctx.eps) return error.NonPlanarFace;
            const edge = sub(p, prev);
            const len = length(edge);
            if (len <= ctx.eps) return error.DegenerateFace;
            const inward = cross(n, edge);
            for (points) |q| if (dot(inward, sub(q, prev)) < -ctx.eps * len) return error.NonConvexFace;
            prev = p;
        }
        poly.* = .{ .points = points, .plane = plane };
    }
    return result;
}

const Parts = struct { front: ?Polygon = null, back: ?Polygon = null };
// Empty parts mean coplanar. Share the exact intersection between both loops.
fn split(ctx: Context, plane: Plane, poly: Polygon) !Parts {
    var front = false;
    var back = false;
    for (poly.points) |p| {
        const d = plane.distance(p);
        front = front or d > ctx.eps;
        back = back or d < -ctx.eps;
    }
    if (!front or !back) return .{ .front = if (front) poly else null, .back = if (back) poly else null };
    var f: std.ArrayList(Vec) = .empty;
    var b: std.ArrayList(Vec) = .empty;
    var prev = poly.points[poly.points.len - 1];
    var d = plane.distance(prev);
    for (poly.points) |p| {
        const e = plane.distance(p);
        if ((d > ctx.eps and e < -ctx.eps) or (d < -ctx.eps and e > ctx.eps)) {
            const q = interpolate(prev, p, d / (d - e));
            try f.append(ctx.a, q);
            try b.append(ctx.a, q);
        }
        if (e >= -ctx.eps) try f.append(ctx.a, p);
        if (e <= ctx.eps) try b.append(ctx.a, p);
        prev = p;
        d = e;
    }
    return .{ .front = .{ .points = f.items, .plane = poly.plane }, .back = .{ .points = b.items, .plane = poly.plane } };
}

const Node = struct {
    plane: Plane,
    front: ?*Node,
    back: ?*Node,

    fn build(ctx: Context, list: []const Polygon, depth: usize) !?*Node {
        if (list.len == 0) return null;
        if (depth >= 256) return error.BooleanTooComplex;
        const node = try ctx.a.create(Node);
        node.plane = list[0].plane;
        var front: Polygons = .empty;
        var back: Polygons = .empty;
        for (list[1..]) |p| {
            const parts = try split(ctx, node.plane, p);
            if (parts.front) |q| try front.append(ctx.a, q);
            if (parts.back) |q| try back.append(ctx.a, q);
        }
        node.front = try build(ctx, front.items, depth + 1);
        node.back = try build(ctx, back.items, depth + 1);
        return node;
    }
};

const Clip = struct {
    ctx: Context,
    out: *Polygons,
    keep_inside: bool,
    left: bool,
    mode: Mode,

    fn visit(self: Clip, node: ?*Node, p: Polygon, inside: bool) !void {
        const n = node orelse {
            if (inside == self.keep_inside) try self.out.append(self.ctx.a, p);
            return;
        };
        const parts = try split(self.ctx, n.plane, p);
        if (parts.front) |q| try self.visit(n.front, q, false);
        if (parts.back) |q| try self.visit(n.back, q, true);
        if (parts.front == null and parts.back == null) {
            // On coincident boundaries only the left operand may contribute.
            // Equal normals survive union/intersection; opposite ones survive subtraction.
            const same = dot(n.plane.n, p.plane.n) > 0;
            const keep = self.left and (same != (self.mode == .difference));
            const route_back = keep == self.keep_inside;
            try self.visit(if (route_back) n.back else n.front, p, route_back);
        }
    }
};

const Along = struct {
    index: u32,
    t: f64,
    fn less(_: void, x: Along, y: Along) bool {
        return x.t < y.t;
    }
};

fn assemble(ctx: Context, list: []const Polygon, flip_from: usize) !mesh.Mesh {
    var vertices: std.ArrayList(Vec) = .empty;
    const faces = try ctx.a.alloc(mesh.Face, list.len);
    for (list, faces, 0..) |p, *face, k| {
        const loop = try ctx.a.alloc(u32, p.points.len);
        for (p.points, loop) |point, *idx| {
            for (vertices.items, 0..) |v, i| {
                if (length(sub(point, v)) <= ctx.eps) {
                    idx.* = @intCast(i);
                    break;
                }
            } else {
                idx.* = @intCast(vertices.items.len);
                try vertices.append(ctx.a, point);
            }
        }
        if (k >= flip_from) std.mem.reverse(u32, loop);
        face.* = loop;
    }
    // BSP cuts may terminate on the middle of a neighboring polygon's edge.
    // Insert all such vertices in edge order, preserving the convex loops.
    var along: std.ArrayList(Along) = .empty;
    for (faces) |*face| {
        var loop: std.ArrayList(u32) = .empty;
        var prev = face.*[face.len - 1];
        for (face.*) |next| {
            if (prev == next) return error.DegenerateFace;
            const p = vertices.items[prev];
            const q = vertices.items[next];
            const edge = sub(q, p);
            along.clearRetainingCapacity();
            for (vertices.items, 0..) |v, i| {
                if (i == prev or i == next) continue;
                const t = dot(sub(v, p), edge) / dot(edge, edge);
                if (t > 0 and t < 1 and length(sub(v, interpolate(p, q, t))) <= ctx.eps)
                    try along.append(ctx.a, .{ .index = @intCast(i), .t = t });
            }
            std.mem.sort(Along, along.items, {}, Along.less);
            for (along.items) |item| try loop.append(ctx.a, item.index);
            try loop.append(ctx.a, next);
            prev = next;
        }
        face.* = loop.items;
    }
    const result = try mesh.init(ctx.a, vertices.items, faces);
    try checkSolid(ctx.a, result);
    return result;
}

pub fn apply(a: std.mem.Allocator, left: mesh.Mesh, right: mesh.Mesh, mode: Mode) !mesh.Mesh {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const tmp = arena.allocator();
    var eps: f64 = 0;
    for ([_]mesh.Mesh{ left, right }) |m| {
        if (m.uvs != null or m.attributes != null) return error.UnsupportedMeshData;
        _ = try mesh.validate(tmp, m);
        for (m.vertices) |v| {
            eps = @max(eps, length(sub(v, m.vertices[0])) * 1e-10);
            for (v) |x| eps = @max(eps, @abs(x) * 8 * std.math.floatEps(f64));
        }
    }
    const ctx = Context{ .a = tmp, .eps = eps };
    const lhs = try polygons(ctx, left);
    const rhs = try polygons(ctx, right);
    var out: Polygons = .empty;
    var flip_from: usize = std.math.maxInt(usize);
    for ([_]bool{ true, false }) |is_left| {
        const tree = try Node.build(ctx, if (is_left) rhs else lhs, 0);
        const clip = Clip{ .ctx = ctx, .out = &out, .left = is_left, .mode = mode, .keep_inside = mode == .intersection or (!is_left and mode == .difference) };
        if (!is_left and mode == .difference) flip_from = out.items.len;
        for (if (is_left) lhs else rhs) |p| try clip.visit(tree, p, false);
    }
    const result = try assemble(ctx, out.items, flip_from);
    const faces = try a.alloc(mesh.Face, result.faces.len);
    errdefer a.free(faces);
    var copied: usize = 0;
    errdefer for (faces[0..copied]) |face| a.free(face);
    for (faces, result.faces) |*dst, src| {
        dst.* = try a.dupe(u32, src);
        copied += 1;
    }
    const vertices = try a.dupe(Vec, result.vertices);
    errdefer a.free(vertices);
    return .{ .vertices = vertices, .faces = faces, .edges = try a.dupe(mesh.Edge, result.edges) };
}

fn cube(a: Allocator, corner: Vec, size: f64) !mesh.Mesh {
    const vertices = try a.alloc(Vec, 8);
    for (vertices, 0..) |*v, i| {
        for (v, corner, [_]usize{ 4, 2, 1 }) |*x, c, bit| x.* = if (i & bit == 0) c else c + size;
    }
    return mesh.init(a, vertices, &.{ &.{ 0, 1, 3, 2 }, &.{ 2, 3, 7, 6 }, &.{ 6, 7, 5, 4 }, &.{ 4, 5, 1, 0 }, &.{ 2, 6, 4, 0 }, &.{ 7, 3, 1, 5 } });
}

fn expectResult(m: mesh.Mesh, expected: f64, shells: usize) !void {
    try std.testing.expectApproxEqAbs(expected, volume(m), 1e-8);
    try std.testing.expectEqual(2 * shells + m.edges.len, m.vertices.len + m.faces.len);
    if (expected == 0) try std.testing.expectEqual(0, m.faces.len);
    for (m.vertices, 0..) |p, i| for (m.vertices[0..i]) |q| try std.testing.expect(length(sub(p, q)) > 1e-10);
    for (m.edges) |edge| {
        var uses = [_]usize{ 0, 0 };
        for (m.faces) |face| {
            var prev = face[face.len - 1];
            for (face) |v| {
                if (prev == edge[0] and v == edge[1]) uses[0] += 1;
                if (prev == edge[1] and v == edge[0]) uses[1] += 1;
                prev = v;
            }
        }
        try std.testing.expectEqual([2]usize{ 1, 1 }, uses);
    }
}

fn checkCubes(corner: Vec, size: f64, overlap: f64, shells: [3]usize) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const lhs = try cube(a, .{ 0, 0, 0 }, 2);
    const rhs = try cube(a, corner, size);
    try expectResult(try apply(a, lhs, rhs, .union_), 8 + size * size * size - overlap, shells[0]);
    try expectResult(try apply(a, lhs, rhs, .intersection), overlap, shells[1]);
    try expectResult(try apply(a, lhs, rhs, .difference), 8 - overlap, shells[2]);
}

test "disjoint and overlapping cubes" {
    try checkCubes(.{ 3, 0, 0 }, 2, 0, .{ 2, 0, 1 });
    try checkCubes(.{ 1, 1, 1 }, 2, 1, .{ 1, 1, 1 });
}

test "coplanar overlap, face contact, partial contact, and coincidence" {
    try checkCubes(.{ 1, 0, 0 }, 2, 4, .{ 1, 1, 1 });
    try checkCubes(.{ 2, 0, 0 }, 2, 0, .{ 1, 0, 1 });
    try checkCubes(.{ 2, 0.5, 0.5 }, 1, 0, .{ 1, 0, 1 });
    try checkCubes(.{ 0, 0, 0 }, 2, 8, .{ 1, 1, 0 });
}

test "containment: subtraction reverses the inner shell" {
    try checkCubes(.{ 0.5, 0.5, 0.5 }, 1, 1, .{ 1, 1, 2 });
    try checkCubes(.{ -1, -1, -1 }, 4, 8, .{ 1, 1, 0 });
}

test "oblique cut and reuse of the resulting solid" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const box = try cube(a, .{ 0, 0, 0 }, 2);
    // The tetrahedron clips off x+y+z <= 1 inside the positive octant.
    const cutter = try mesh.init(a, &.{ .{ -1, -1, -1 }, .{ 3, -1, -1 }, .{ -1, 3, -1 }, .{ -1, -1, 3 } }, &.{ &.{ 0, 2, 1 }, &.{ 0, 1, 3 }, &.{ 0, 3, 2 }, &.{ 1, 2, 3 } });
    const cut = try apply(a, box, cutter, .difference);
    try expectResult(cut, 8.0 - 1.0 / 6.0, 1);
    try expectResult(try apply(a, box, cut, .difference), 1.0 / 6.0, 1);
}

test "reject open boundaries and unsupported data" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const box = try cube(a, .{ 0, 0, 0 }, 2);
    var bad = box;
    bad.faces = box.faces[1..];
    bad.edges = &.{};
    try std.testing.expectError(error.NonManifold, apply(a, bad, box, .union_));
    bad = box;
    bad.edges = &.{.{ 0, 7 }};
    try std.testing.expectError(error.UnsupportedLooseEdge, apply(a, bad, box, .difference));
    bad = box;
    bad.uvs = &.{};
    try std.testing.expectError(error.UnsupportedMeshData, apply(a, box, bad, .intersection));
}
