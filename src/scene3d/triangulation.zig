//! Simple planar polygons and projected quads (e.g. subdivision patches). Keep the input loop (including straight-through
//! vertices) intact: dropping corners would create cracks on adjacent faces.
const std = @import("std");
const mesh = @import("mesh.zig");
const Point = [2]f64;
const Triangle = [3]u32;

fn turn(a: Point, b: Point, c: Point) f64 {
    return (b[0] - a[0]) * (c[1] - a[1]) - (b[1] - a[1]) * (c[0] - a[0]);
}

// Project along the dominant normal axis, swapping axes for negative
// normals so all clipping predicates can assume counterclockwise winding.
fn project(vertices: []const mesh.Vec, face: mesh.Face, points: []Point) ![2]usize {
    const origin = vertices[face[0]];
    var area: mesh.Vec = @splat(0);
    var prev: mesh.Vec = @splat(0);
    var scale: f64 = 0;
    for (face) |v| {
        var p: mesh.Vec = undefined;
        for (0..3) |i| {
            p[i] = vertices[v][i] - origin[i];
            scale = @max(scale, @abs(p[i]));
        }
        for (0..3) |i| {
            const x = (i + 1) % 3;
            const y = (i + 2) % 3;
            area[i] += prev[x] * p[y] - prev[y] * p[x];
        }
        prev = p;
    }
    var axis: usize = 0;
    for (1..3) |i| if (@abs(area[i]) > @abs(area[axis])) {
        axis = i;
    };
    const magnitude = @abs(area[axis]);
    if (magnitude == 0) return error.DegenerateFace;
    var axes = [2]usize{ (axis + 1) % 3, (axis + 2) % 3 };
    if (area[axis] < 0) std.mem.swap(usize, &axes[0], &axes[1]);
    for (face, points) |v, *p| {
        const pos = vertices[v];
        var distance: f64 = 0;
        for (0..3) |i| distance += area[i] * (pos[i] - origin[i]);
        // Subdivision produces twisted quads. Their two triangles are
        // defined by clipping the projected loop; larger n-gons must be flat.
        if (face.len > 4 and @abs(distance) > 1e-8 * magnitude * scale) return error.NonPlanarFace;
        p.* = .{ pos[axes[0]], pos[axes[1]] };
    }
    return axes;
}

fn intersects(a: Point, b: Point, c: Point, d: Point) bool {
    for (0..2) |i| {
        if (@max(a[i], b[i]) < @min(c[i], d[i]) or @max(c[i], d[i]) < @min(a[i], b[i])) return false;
    }
    return turn(a, b, c) * turn(a, b, d) <= 0 and turn(c, d, a) * turn(c, d, b) <= 0;
}

fn clip(points: []const Point, loop: []u32, out: []Triangle) !void {
    const n = points.len;
    var strict = true;
    var rises: usize = 0;
    for (points, 0..) |b, i| {
        const a = points[(i + n - 1) % n];
        const c = points[(i + 1) % n];
        const t = turn(a, b, c);
        if (t <= 0) strict = false;
        if (t == 0 and (b[0] - a[0]) * (c[0] - b[0]) + (b[1] - a[1]) * (c[1] - b[1]) <= 0) return error.InvalidFace;
        if (a[1] >= b[1] and b[1] < c[1]) rises += 1;
    }
    // Strict left turns alone admit stars. One transition into rising
    // edges means the edge directions make exactly one revolution.
    if (strict and rises == 1) {
        for (out, 1..) |*tri, i| tri.* = .{ 0, @intCast(i), @intCast(i + 1) };
        return;
    }

    // Bound non-linear work on complex or malformed inputs.
    if (n > 4096) return error.UnsupportedFace;
    for (points, 0..) |a, i| {
        loop[i] = @intCast(i);
        if (i + 2 >= n) continue;
        for (i + 2..n) |j| {
            if (i == 0 and j == n - 1) continue;
            if (intersects(a, points[i + 1], points[j], points[(j + 1) % n])) return error.InvalidFace;
        }
    }
    var active = loop;
    for (out) |*tri| {
        ears: for (active, 0..) |b, i| {
            const a = active[(i + active.len - 1) % active.len];
            const c = active[(i + 1) % active.len];
            if (turn(points[a], points[b], points[c]) <= 0) continue;
            // A vertex on the diagonal also blocks the ear.
            for (active) |v| {
                if (v == a or v == b or v == c) continue;
                const p = points[v];
                if (turn(points[a], points[b], p) >= 0 and turn(points[b], points[c], p) >= 0 and turn(points[c], points[a], p) >= 0) continue :ears;
            }
            tri.* = .{ a, b, c };
            std.mem.copyForwards(u32, active[i..][0 .. active.len - i - 1], active[i + 1 ..]);
            active = active[0 .. active.len - 1];
            break;
        } else return error.InvalidFace;
    }
}

fn incircle(a: Point, b: Point, c: Point, d: Point) f64 {
    const ad = Point{ a[0] - d[0], a[1] - d[1] };
    const bd = Point{ b[0] - d[0], b[1] - d[1] };
    const cd = Point{ c[0] - d[0], c[1] - d[1] };
    const det = struct {
        fn of(p: Point, q: Point) f64 {
            return p[0] * q[1] - q[0] * p[1];
        }
    }.of;
    return (ad[0] * ad[0] + ad[1] * ad[1]) * det(bd, cd) -
        (bd[0] * bd[0] + bd[1] * bd[1]) * det(ad, cd) +
        (cd[0] * cd[0] + cd[1] * cd[1]) * det(ad, bd);
}

// Flip interior diagonals until every pair is Delaunay in projection.
fn beautify(points: []const Point, tris: []Triangle) void {
    var guard: usize = 0;
    while (guard <= tris.len * tris.len) : (guard += 1) {
        var flipped = false;
        pairs: for (tris, 0..) |t1, i| {
            for (tris[i + 1 ..], i + 1..) |t2, j| {
                var shared: [2]u32 = undefined;
                var nshared: usize = 0;
                var o1: u32 = 0;
                var o2: u32 = 0;
                for (t1) |v| {
                    if (std.mem.indexOfScalar(u32, &t2, v)) |_| {
                        if (nshared < 2) shared[nshared] = v;
                        nshared += 1;
                    } else o1 = v;
                }
                if (nshared != 2) continue;
                for (t2) |v| if (std.mem.indexOfScalar(u32, &t1, v) == null) {
                    o2 = v;
                };
                if (incircle(points[t1[0]], points[t1[1]], points[t1[2]], points[o2]) <= 0) continue;
                for ([2][2]Triangle{
                    .{ .{ o1, o2, shared[0] }, .{ o2, o1, shared[1] } },
                    .{ .{ o1, o2, shared[1] }, .{ o2, o1, shared[0] } },
                }) |pair| {
                    if (turn(points[pair[0][0]], points[pair[0][1]], points[pair[0][2]]) > 0 and
                        turn(points[pair[1][0]], points[pair[1][1]], points[pair[1][2]]) > 0)
                    {
                        tris[i] = pair[0];
                        tris[j] = pair[1];
                        flipped = true;
                        break :pairs;
                    }
                }
            }
        }
        if (!flipped) return;
    }
}

/// Triangulate one planar simple polygon as local corner indices. Ear
/// clipping advances one vertex per step, clipped or not; `beauty` then
/// flips diagonals to the Delaunay configuration in projection.
pub fn polygon(a: std.mem.Allocator, vertices: []const mesh.Vec, face: mesh.Face, beauty: bool) ![][3]u32 {
    const n = face.len;
    if (n < 3) return error.InvalidFace;
    if (n > 4096) return error.UnsupportedFace;
    const points = try a.alloc(Point, n);
    _ = try project(vertices, face, points);
    for (points, 0..) |b, i| {
        const prev = points[(i + n - 1) % n];
        const next = points[(i + 1) % n];
        if (turn(prev, b, next) == 0 and
            (b[0] - prev[0]) * (next[0] - b[0]) + (b[1] - prev[1]) * (next[1] - b[1]) <= 0)
            return error.InvalidFace;
        if (i + 2 >= n) continue;
        for (i + 2..n) |j| {
            if (i == 0 and j == n - 1) continue;
            if (intersects(points[i], points[i + 1], points[j], points[(j + 1) % n])) return error.InvalidFace;
        }
    }
    const active = try a.alloc(u32, n);
    for (active, 0..) |*v, i| v.* = @intCast(i);
    var live = active;
    const out = try a.alloc(Triangle, n - 2);
    var placed: usize = 0;
    var i: usize = 0;
    var misses: usize = 0;
    while (live.len > 3) {
        if (misses > live.len) return error.InvalidFace;
        const prev = live[(i + live.len - 1) % live.len];
        const b = live[i];
        const next = live[(i + 1) % live.len];
        var ear = turn(points[prev], points[b], points[next]) > 0;
        if (ear) for (live) |v| {
            if (v == prev or v == b or v == next) continue;
            const p = points[v];
            if (turn(points[prev], points[b], p) >= 0 and turn(points[b], points[next], p) >= 0 and
                turn(points[next], points[prev], p) >= 0)
            {
                ear = false;
                break;
            }
        };
        if (ear) {
            out[placed] = .{ prev, b, next };
            placed += 1;
            std.mem.copyForwards(u32, live[i..][0 .. live.len - i - 1], live[i + 1 ..]);
            live = live[0 .. live.len - 1];
            misses = 0;
        } else misses += 1;
        i = (i + 1) % live.len;
    }
    if (turn(points[live[0]], points[live[1]], points[live[2]]) <= 0) return error.InvalidFace;
    out[placed] = .{ live[0], live[1], live[2] };
    if (beauty) beautify(points, out);
    return out;
}

/// Arena-owned export mesh. Triangles initially index local corners, not
/// vertices, so UV seams survive both clipping and the convex fan path.
pub fn triangulate(a: std.mem.Allocator, m: mesh.Mesh, count: u32) !mesh.Mesh {
    var longest: usize = 0;
    for (m.faces) |face| longest = @max(longest, face.len);
    const points = try a.alloc(Point, longest);
    const loop = try a.alloc(u32, longest);
    const indices = try a.alloc(Triangle, count);
    const faces = try a.alloc(mesh.Face, count);
    const uvs = if (m.uvs != null) try a.alloc(mesh.UV, count * 3) else null;
    var corner: usize = 0;
    var offset: usize = 0;
    for (m.faces) |face| {
        const p = points[0..face.len];
        const axes = try project(m.vertices, face, p);
        const tris = indices[offset..][0 .. face.len - 2];
        try clip(p, loop[0..face.len], tris);
        for (tris) |*tri| {
            var rounded: [3]Point = undefined;
            for (tri, 0..) |*id, j| {
                if (uvs) |uv| uv[offset * 3 + j] = m.uvs.?[corner + id.*];
                id.* = face[id.*];
                for (axes, 0..) |axis, k| {
                    const x: f32 = @floatCast(m.vertices[id.*][axis]);
                    if (!std.math.isFinite(x)) return error.FloatOverflow;
                    rounded[j][k] = x;
                }
            }
            if (turn(rounded[0], rounded[1], rounded[2]) <= 0) return error.DegenerateFace;
            faces[offset] = tri;
            offset += 1;
        }
        corner += face.len;
    }
    return .{ .vertices = m.vertices, .faces = faces, .uvs = uvs };
}
