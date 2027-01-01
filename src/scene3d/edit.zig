//! Immutable polygon edits. Like mesh.zig, all storage belongs to the caller's arena.
const std = @import("std");
const mesh = @import("mesh.zig");
const Allocator = std.mem.Allocator;
const Mesh = mesh.Mesh;
const Face = mesh.Face;
const Edge = mesh.Edge;
const Vec = mesh.Vec;

pub const Options = struct {
    op: []const u8,
    id: []const u8,
    face: u32 = 0,
    distance: f64 = 0.1,
    even: bool = true,
    region: bool = false,
    vertices: []const u32 = &.{} ,
    faces: []const u32 = &.{},
};

fn add(p: Vec, q: Vec) Vec {
    return .{ p[0] + q[0], p[1] + q[1], p[2] + q[2] };
}
fn sub(p: Vec, q: Vec) Vec {
    return .{ p[0] - q[0], p[1] - q[1], p[2] - q[2] };
}
fn scale(p: Vec, k: f64) Vec {
    return .{ p[0] * k, p[1] * k, p[2] * k };
}
fn dot(p: Vec, q: Vec) f64 {
    return p[0] * q[0] + p[1] * q[1] + p[2] * q[2];
}
fn cross(p: Vec, q: Vec) Vec {
    return .{ p[1] * q[2] - p[2] * q[1], p[2] * q[0] - p[0] * q[2], p[0] * q[1] - p[1] * q[0] };
}
fn unit(p: Vec) !Vec {
    const len = @sqrt(dot(p, p));
    if (!(len > 0)) return error.DegenerateFace;
    return scale(p, 1 / len);
}
fn center(m: Mesh, f: Face) Vec {
    var sum: Vec = @splat(0);
    for (f) |i| sum = add(sum, m.vertices[i]);
    return scale(sum, 1 / @as(f64, @floatFromInt(f.len)));
}

/// Where a new point or corner takes its layer values: a copy of one
/// source item, the mean of two, the mean of a whole source face, or a
/// weighted sum (mean-value interpolation inside a source face).
const Src = struct {
    a: u32 = 0,
    b: u32 = 0,
    kind: enum { copy, mean2, face_mean, weighted } = .copy,
    weights: []const Weight = &.{},
    const Weight = struct { index: u32, weight: f64 };
};

const Builder = struct {
    a: Allocator,
    m: Mesh,
    offsets: []const u32,
    points: std.ArrayList(Vec) = .empty,
    point_src: std.ArrayList(Src) = .empty,
    faces: std.ArrayList(Face) = .empty,
    face_src: std.ArrayList(u32) = .empty,
    corner_src: std.ArrayList(Src) = .empty,
    corner_starts: std.ArrayList(usize) = .empty,

    fn init(a: Allocator, m: Mesh) !Builder {
        const offsets = try a.alloc(u32, m.faces.len);
        var total: u32 = 0;
        for (m.faces, offsets) |f, *off| {
            off.* = total;
            total += @intCast(f.len);
        }
        return .{ .a = a, .m = m, .offsets = offsets };
    }
    fn point(b: *Builder, p: Vec, src: Src) !u32 {
        if (b.points.items.len >= 4_000_000) return error.MeshTooLarge;
        try b.points.append(b.a, p);
        try b.point_src.append(b.a, src);
        return @intCast(b.points.items.len - 1);
    }
    fn face(b: *Builder, indices: Face, src_face: u32, corners: []const Src) !void {
        try b.corner_starts.append(b.a, b.corner_src.items.len);
        try b.corner_src.appendSlice(b.a, corners);
        try b.faces.append(b.a, indices);
        try b.face_src.append(b.a, src_face);
    }
    fn quad(b: *Builder, indices: [4]u32, src_face: u32, corners: [4]Src) !void {
        try b.face(try b.a.dupe(u32, &indices), src_face, &corners);
    }
    fn copyCorners(b: *Builder, src_face: u32) ![]Src {
        const f = b.m.faces[src_face];
        const corners = try b.a.alloc(Src, f.len);
        for (corners, 0..) |*c, j| c.* = .{ .a = b.offsets[src_face] + @as(u32, @intCast(j)) };
        return corners;
    }
    fn value(b: Builder, comptime T: type, data: []const T, src: Src, point_domain: bool) T {
        const avg = struct {
            fn of(x: T, y: T, n: f64) T {
                if (T == f64) return (x + y) / n;
                var out: T = undefined;
                for (0..2) |k| out[k] = (x[k] + y[k]) / n;
                return out;
            }
            fn add(x: T, y: T) T {
                if (T == f64) return x + y;
                var out: T = undefined;
                for (0..2) |k| out[k] = x[k] + y[k];
                return out;
            }
        };
        return switch (src.kind) {
            .copy => data[src.a],
            .mean2 => avg.of(data[src.a], data[src.b], 2),
            .face_mean => blk: {
                const f = b.m.faces[src.a];
                var sum = std.mem.zeroes(T);
                for (f, 0..) |v, j| sum = avg.add(sum, data[if (point_domain) v else b.offsets[src.a] + @as(u32, @intCast(j))]);
                break :blk avg.of(sum, std.mem.zeroes(T), @floatFromInt(f.len));
            },
            .weighted => blk: {
                var sum = std.mem.zeroes(T);
                for (src.weights) |w| {
                    if (T == f64) {
                        sum += data[w.index] * w.weight;
                    } else {
                        for (0..2) |k| sum[k] += data[w.index][k] * w.weight;
                    }
                }
                break :blk sum;
            },
        };
    }
    fn mapAll(b: Builder, comptime T: type, data: []const T, srcs: []const Src, point_domain: bool) ![]T {
        const out = try b.a.alloc(T, srcs.len);
        for (srcs, out) |src, *v| v.* = b.value(T, data, src, point_domain);
        return out;
    }
    fn finish(b: Builder) !Mesh {
        var result: Mesh = .{ .vertices = b.points.items, .faces = b.faces.items };
        if (b.m.uvs) |uvs| result.uvs = try b.mapAll(mesh.UV, uvs, b.corner_src.items, false);
        if (b.m.attributes) |attrs| {
            const out = try b.a.dupe(mesh.Attribute, attrs);
            for (out) |*attr| attr.values = switch (attr.domain) {
                .point => try b.mapAll(f64, attr.values, b.point_src.items, true),
                .corner => try b.mapAll(f64, attr.values, b.corner_src.items, false),
                .face => blk: {
                    const values = try b.a.alloc(f64, b.face_src.items.len);
                    for (b.face_src.items, values) |src, *v| v.* = attr.values[src];
                    break :blk values;
                },
            };
            result.attributes = out;
        }
        return mesh.validate(b.a, result);
    }
};

/// Mean-value coordinates of a point projected onto a planar source
/// face, one weight per face corner (BMesh face interpolation).
fn faceWeights(b: *Builder, src_face: u32, point: Vec) ![]f64 {
    const f = b.m.faces[src_face];
    const n = try unit(mesh.normal(b.m.vertices, f));
    const q = sub(point, scale(n, dot(sub(point, b.m.vertices[f[0]]), n)));
    var axis: usize = 0;
    for (1..3) |i| if (@abs(n[i]) > @abs(n[axis])) {
        axis = i;
    };
    var keep = [2]usize{ (axis + 1) % 3, (axis + 2) % 3 };
    if (n[axis] < 0) std.mem.swap(usize, &keep[0], &keep[1]);
    const P2 = [2]f64;
    const poly = try b.a.alloc(P2, f.len);
    var scale_max: f64 = 1;
    for (f, poly) |v, *p| {
        p.* = .{ b.m.vertices[v][keep[0]], b.m.vertices[v][keep[1]] };
        scale_max = @max(scale_max, @max(@abs(p[0]), @abs(p[1])));
    }
    const qq = P2{ q[keep[0]], q[keep[1]] };
    const eps = 1e-10 * scale_max;
    const weights = try b.a.alloc(f64, f.len);
    @memset(weights, 0);
    const diff = struct {
        fn of(a: P2, c: P2) P2 {
            return .{ a[0] - c[0], a[1] - c[1] };
        }
    }.of;
    for (poly, 0..) |p, i| {
        const d = diff(p, qq);
        if (@abs(d[0]) < eps and @abs(d[1]) < eps) {
            weights[i] = 1;
            return weights;
        }
    }
    for (poly, 0..) |p, i| {
        const next = poly[(i + 1) % poly.len];
        const ab = diff(next, p);
        const aq = diff(qq, p);
        if (@abs(ab[0] * aq[1] - ab[1] * aq[0]) < eps * @sqrt(dot2(ab))) {
            const len2 = dot2(ab);
            if (len2 == 0) continue;
            const t = (aq[0] * ab[0] + aq[1] * ab[1]) / len2;
            if (t >= -1e-9 and t <= 1 + 1e-9) {
                const clamped = std.math.clamp(t, 0, 1);
                weights[i] = 1 - clamped;
                weights[(i + 1) % poly.len] = clamped;
                return weights;
            }
        }
    }
    const angle = struct {
        fn of(a: P2, c: P2) f64 {
            return std.math.atan2(a[0] * c[1] - a[1] * c[0], a[0] * c[0] + a[1] * c[1]);
        }
    }.of;
    var total: f64 = 0;
    for (poly, 0..) |p, i| {
        const prev = poly[(i + poly.len - 1) % poly.len];
        const next = poly[(i + 1) % poly.len];
        const r = @sqrt(dot2(diff(p, qq)));
        if (r == 0) return error.DegenerateFace;
        weights[i] = (@tan(angle(diff(prev, qq), diff(p, qq)) / 2) +
            @tan(angle(diff(p, qq), diff(next, qq)) / 2)) / r;
        total += weights[i];
    }
    if (total == 0 or !std.math.isFinite(total)) return error.DegenerateFace;
    for (weights) |*w| w.* /= total;
    return weights;
}

fn dot2(p: [2]f64) f64 {
    return p[0] * p[0] + p[1] * p[1];
}

/// Weighted provenance inside one source face at a (projected) position.
fn weightedSrc(b: *Builder, src_face: u32, point: Vec, point_domain: bool) !Src {
    const f = b.m.faces[src_face];
    const weights = try faceWeights(b, src_face, point);
    const items = try b.a.alloc(Src.Weight, f.len);
    for (f, weights, items, 0..) |v, w, *item, j| {
        item.* = .{
            .index = if (point_domain) v else b.offsets[src_face] + @as(u32, @intCast(j)),
            .weight = w,
        };
    }
    return .{ .kind = .weighted, .weights = items };
}

// Intersect adjacent inward-offset lines using their unit normal bisector.
fn ring(b: *Builder, m: Mesh, f: Face, distance: f64, inset: bool, even: bool) !Face {
    const n = try unit(mesh.normal(m.vertices, f));
    const out = try b.a.alloc(u32, f.len);
    var turn: f64 = 0;
    for (f, 0..) |v, i| {
        const p = m.vertices[v];
        const prev = m.vertices[f[(i + f.len - 1) % f.len]];
        const next = m.vertices[f[(i + 1) % f.len]];
        const incoming = try unit(sub(p, prev));
        if (@abs(dot(incoming, n)) > 1e-8) return error.NonPlanarFace;
        var offset = n;
        if (inset) {
            const outgoing = try unit(sub(next, p));
            const sine = dot(cross(incoming, outgoing), n);
            const cosine = dot(incoming, outgoing);
            if (sine <= 1e-9) return error.NonConvexFace;
            turn += std.math.atan2(sine, cosine);
            const bisector = sub(outgoing, incoming);
            offset = if (even) scale(bisector, 1 / sine) else try unit(bisector);
        }
        const q = add(p, scale(offset, distance));
        if (std.meta.eql(p, q)) return error.InvalidDistance;
        out[i] = try b.point(q, .{ .a = v });
    }
    if (inset) {
        if (@abs(turn - 2 * std.math.pi) > 1e-6) return error.NonConvexFace;
        for (f, 0..) |v, i| {
            const j = (i + 1) % f.len;
            const edge = sub(m.vertices[f[j]], m.vertices[v]);
            const inner = sub(b.points.items[out[j]], b.points.items[out[i]]);
            if (dot(edge, inner) <= 0) return error.InvalidDistance;
        }
    }
    return out;
}

fn sharesEdge(a: Allocator, m: Mesh, index: usize) !bool {
    var boundary: std.AutoHashMapUnmanaged(Edge, void) = .empty;
    const selected = m.faces[index];
    var prev = selected[selected.len - 1];
    for (selected) |v| {
        try boundary.put(a, .{ @min(prev, v), @max(prev, v) }, {});
        prev = v;
    }
    for (m.faces, 0..) |face, i| {
        if (i == index) continue;
        prev = face[face.len - 1];
        for (face) |v| {
            if (boundary.contains(.{ @min(prev, v), @max(prev, v) })) return true;
            prev = v;
        }
    }
    return false;
}

// BMesh copies an extrude wall's face and corner data from the earliest
// face around its source edge, which may be the neighbor across it.
fn wallSource(m: Mesh, selected: u32, v: u32, w: u32) u32 {
    var src = selected;
    for (m.faces, 0..) |other, oi| {
        if (oi >= src) break;
        var prev = other[other.len - 1];
        for (other) |x| {
            if ((prev == v and x == w) or (prev == w and x == v)) src = @intCast(oi);
            prev = x;
        }
    }
    return src;
}

fn hasEdge(f: Face, v: u32, w: u32) bool {
    var prev = f[f.len - 1];
    for (f) |x| {
        if ((prev == v and x == w) or (prev == w and x == v)) return true;
        prev = x;
    }
    return false;
}

// Solve Gram * alpha = (d, ..., d) for up to three unit normals, so the
// displacement has projection d on every selected face at the vertex.
fn offsetDelta(normals: []const Vec, d: f64) !Vec {
    var gram: [3][3]f64 = @splat(@splat(0));
    for (normals, 0..) |n, i| for (normals, 0..) |q, j| {
        gram[i][j] = dot(n, q);
    };
    var alpha: [3]f64 = @splat(0);
    switch (normals.len) {
        1 => alpha[0] = d,
        2 => {
            const c = gram[0][1];
            if (@abs(1 - c) < 1e-12 or @abs(1 + c) < 1e-12) return error.UnsupportedRegionVertex;
            alpha[0] = d / (1 + c);
            alpha[1] = alpha[0];
        },
        3 => {
            const g = gram;
            const det = g[0][0] * (g[1][1] * g[2][2] - g[1][2] * g[2][1]) -
                g[0][1] * (g[1][0] * g[2][2] - g[1][2] * g[2][0]) +
                g[0][2] * (g[1][0] * g[2][1] - g[1][1] * g[2][0]);
            if (@abs(det) < 1e-12) return error.UnsupportedRegionVertex;
            for (0..3) |col| {
                var replaced = g;
                for (0..3) |row| replaced[row][col] = d;
                const r = replaced;
                alpha[col] = (r[0][0] * (r[1][1] * r[2][2] - r[1][2] * r[2][1]) -
                    r[0][1] * (r[1][0] * r[2][2] - r[1][2] * r[2][0]) +
                    r[0][2] * (r[1][0] * r[2][1] - r[1][1] * r[2][0])) / det;
            }
        },
        else => return error.UnsupportedRegionVertex,
    }
    var delta: Vec = @splat(0);
    for (normals, 0..) |n, i| delta = add(delta, scale(n, alpha[i]));
    return delta;
}

fn editRegion(b: *Builder, m: Mesh, o: Options, list: []const u32) !Mesh {
    const chosen = try selection(b.a, list, m.faces.len);
    for (m.vertices, 0..) |v, i| _ = try b.point(v, .{ .a = @intCast(i) });
    for (m.faces, 0..) |f, i| try b.face(f, @intCast(i), try b.copyCorners(@intCast(i)));
    var cap_of: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    const capVert = struct {
        fn get(builder: *Builder, mesh_: Mesh, chosen_: []const bool, normals: []const Vec, map: *std.AutoHashMapUnmanaged(u32, u32), v: u32, d: f64) !u32 {
            if (map.get(v)) |c| return c;
            var incident: [3]Vec = undefined;
            var count: usize = 0;
            for (mesh_.faces, chosen_, normals) |f, is_chosen, n| {
                if (!is_chosen or std.mem.indexOfScalar(u32, f, v) == null) continue;
                var seen = false;
                for (incident[0..count]) |old| if (@abs(dot(old, n)) > 1 - 1e-12) {
                    seen = dot(old, n) > 0;
                    if (!seen) return error.UnsupportedRegionVertex;
                };
                if (seen) continue;
                if (count == 3) return error.UnsupportedRegionVertex;
                incident[count] = n;
                count += 1;
            }
            const c = try builder.point(add(mesh_.vertices[v], try offsetDelta(incident[0..count], d)), .{ .a = v });
            try map.put(builder.a, v, c);
            return c;
        }
    }.get;
    const normals = try b.a.alloc(Vec, m.faces.len);
    for (m.faces, normals) |f, *n| n.* = try unit(mesh.normal(m.vertices, f));
    var standalone = true;
    for (list) |fi| {
        const f = m.faces[fi];
        const cap = try b.a.alloc(u32, f.len);
        for (f, cap) |v, *c| c.* = try capVert(b, m, chosen, normals, &cap_of, v, o.distance);
        b.faces.items[fi] = cap;
        var prev = f[f.len - 1];
        for (f) |v| {
            for (m.faces, chosen, 0..) |other, is_chosen, oi| {
                if (oi != fi and !is_chosen and hasEdge(other, prev, v)) standalone = false;
            }
            prev = v;
        }
    }
    if (standalone) for (list) |fi| {
        const base = try b.a.dupe(u32, m.faces[fi]);
        std.mem.reverse(u32, base);
        const corners = try b.copyCorners(fi);
        std.mem.reverse(Src, corners);
        try b.face(base, fi, corners);
    };
    for (list) |fi| {
        const f = m.faces[fi];
        const cap = b.faces.items[fi];
        for (f, 0..) |v, i| {
            const j = (i + 1) % f.len;
            var boundary = true;
            for (m.faces, chosen, 0..) |other, is_chosen, oi| {
                if (oi != fi and is_chosen and hasEdge(other, v, f[j])) boundary = false;
            }
            if (!boundary) continue;
            const wall_src = wallSource(m, fi, v, f[j]);
            const sface = m.faces[wall_src];
            const soff = b.offsets[wall_src];
            const ci = Src{ .a = soff + @as(u32, @intCast(std.mem.indexOfScalar(u32, sface, v).?)) };
            const cj = Src{ .a = soff + @as(u32, @intCast(std.mem.indexOfScalar(u32, sface, f[j]).?)) };
            try b.quad(.{ v, f[j], cap[j], cap[i] }, wall_src, .{ ci, cj, cj, ci });
        }
    }
    if (standalone and o.distance < 0) {
        for (b.faces.items, 0..) |*face, i| {
            if (i < m.faces.len and !chosen[i]) continue;
            const reversed = try b.a.dupe(u32, face.*);
            std.mem.reverse(u32, reversed);
            face.* = reversed;
            std.mem.reverse(Src, b.corner_src.items[b.corner_starts.items[i]..][0..face.len]);
        }
    }
    return b.finish();
}

// Region inset: boundary edges offset by the distance, internal edges
// stay put, so inner corners solve two in-plane offset constraints.
// Corners at one original vertex share a builder point when every
// selected face there computes the same position.
fn editInsetRegion(b: *Builder, m: Mesh, o: Options, list: []const u32) !Mesh {
    if (!o.even) return error.UnsupportedRegionInset;
    const chosen = try selection(b.a, list, m.faces.len);
    for (m.vertices, 0..) |v, i| _ = try b.point(v, .{ .a = @intCast(i) });
    for (m.faces, 0..) |f, i| try b.face(f, @intCast(i), try b.copyCorners(@intCast(i)));
    const Inner = struct { v: u32, point: Vec, index: u32 };
    var inners: std.ArrayList(Inner) = .empty;
    // Inner loops per selected face, retained for wall construction.
    const loops = try b.a.alloc(?Face, m.faces.len);
    @memset(loops, null);
    for (list) |fi| {
        const f = m.faces[fi];
        const n = try unit(mesh.normal(m.vertices, f));
        const inner = try b.a.alloc(u32, f.len);
        var turn: f64 = 0;
        for (f, 0..) |v, i| {
            const prev = f[(i + f.len - 1) % f.len];
            const next = f[(i + 1) % f.len];
            const incoming = try unit(sub(m.vertices[v], m.vertices[prev]));
            const outgoing = try unit(sub(m.vertices[next], m.vertices[v]));
            if (@abs(dot(incoming, n)) > 1e-8) return error.NonPlanarFace;
            const sine = dot(cross(incoming, outgoing), n);
            if (sine <= 1e-9) return error.NonConvexFace;
            turn += std.math.atan2(sine, dot(incoming, outgoing));
            const boundary = struct {
                fn of(mesh_: Mesh, chosen_: []const bool, self: u32, a: u32, c: u32) bool {
                    for (mesh_.faces, chosen_, 0..) |other, is_chosen, oi| {
                        if (oi != self and is_chosen and hasEdge(other, a, c)) return false;
                    }
                    return true;
                }
            }.of;
            const d1: f64 = if (boundary(m, chosen, fi, prev, v)) o.distance else 0;
            const d2: f64 = if (boundary(m, chosen, fi, v, next)) o.distance else 0;
            const m1 = cross(n, incoming);
            const m2 = cross(n, outgoing);
            const c = dot(m1, m2);
            if (@abs(1 - c * c) < 1e-12) return error.NonConvexFace;
            const alpha = (d1 - c * d2) / (1 - c * c);
            const beta = (d2 - c * d1) / (1 - c * c);
            const p = add(m.vertices[v], add(scale(m1, alpha), scale(m2, beta)));
            var found: ?u32 = null;
            for (inners.items) |item| {
                if (item.v != v) continue;
                const delta = sub(item.point, p);
                if (@sqrt(dot(delta, delta)) < 1e-9) found = item.index;
            }
            inner[i] = found orelse blk: {
                const idx = try b.point(p, .{ .a = v });
                try inners.append(b.a, .{ .v = v, .point = p, .index = idx });
                break :blk idx;
            };
        }
        if (@abs(turn - 2 * std.math.pi) > 1e-6) return error.NonConvexFace;
        for (f, 0..) |v, i| {
            const j = (i + 1) % f.len;
            const edge = sub(m.vertices[f[j]], m.vertices[v]);
            const inner_edge = sub(b.points.items[inner[j]], b.points.items[inner[i]]);
            if (dot(edge, inner_edge) <= 0) return error.InvalidDistance;
        }
        loops[fi] = inner;
        b.faces.items[fi] = inner;
    }
    // Faces sharing an internal edge must agree on its inner endpoints.
    for (list) |fi| {
        const f = m.faces[fi];
        for (f, 0..) |v, i| {
            const next = f[(i + 1) % f.len];
            for (m.faces, chosen, 0..) |other, is_chosen, oi| {
                if (oi <= fi or !is_chosen or !hasEdge(other, v, next)) continue;
                const a_loop = loops[fi].?;
                const b_loop = loops[oi].?;
                for ([2]u32{ v, next }) |endpoint| {
                    const ai = a_loop[std.mem.indexOfScalar(u32, f, endpoint).?];
                    const bi = b_loop[std.mem.indexOfScalar(u32, other, endpoint).?];
                    if (ai != bi) return error.UnsupportedRegionVertex;
                }
            }
        }
    }
    for (list) |fi| {
        const f = m.faces[fi];
        const inner = loops[fi].?;
        const off = b.offsets[fi];
        for (f, 0..) |v, i| {
            const j = (i + 1) % f.len;
            var boundary = true;
            for (m.faces, chosen, 0..) |other, is_chosen, oi| {
                if (oi != fi and is_chosen and hasEdge(other, v, f[j])) boundary = false;
            }
            if (!boundary) continue;
            const ci = Src{ .a = off + @as(u32, @intCast(i)) };
            const cj = Src{ .a = off + @as(u32, @intCast(j)) };
            try b.quad(.{ v, f[j], inner[j], inner[i] }, fi, .{ ci, cj, cj, ci });
        }
    }
    return b.finish();
}

fn editFace(b: *Builder, m: Mesh, o: Options, inset: bool) !Mesh {
    if (o.face >= m.faces.len) return error.InvalidSelection;
    for (m.vertices, 0..) |v, i| _ = try b.point(v, .{ .a = @intCast(i) });
    for (m.faces, 0..) |f, i| try b.face(f, @intCast(i), try b.copyCorners(@intCast(i)));
    const f = m.faces[o.face];
    const cap = try ring(b, m, f, o.distance, inset, o.even);
    // The cap loop copies the selected face's corners, already recorded.
    b.faces.items[o.face] = cap;
    // A standalone face extrudes into a closed solid. On an existing shell
    // the original face must instead disappear to avoid an internal wall.
    const standalone = !inset and !try sharesEdge(b.a, m, o.face);
    if (standalone) {
        const base = try b.a.dupe(u32, f);
        std.mem.reverse(u32, base);
        const corners = try b.copyCorners(o.face);
        std.mem.reverse(Src, corners);
        try b.face(base, o.face, corners);
    }
    for (f, 0..) |v, i| {
        const j = (i + 1) % f.len;
        const wall_src = if (inset) o.face else wallSource(m, o.face, v, f[j]);
        const sface = m.faces[wall_src];
        const soff = b.offsets[wall_src];
        const ci = Src{ .a = soff + @as(u32, @intCast(std.mem.indexOfScalar(u32, sface, v).?)) };
        const cj = Src{ .a = soff + @as(u32, @intCast(std.mem.indexOfScalar(u32, sface, f[j]).?)) };
        try b.quad(.{ v, f[j], cap[j], cap[i] }, wall_src, .{ ci, cj, cj, ci });
    }
    if (standalone and o.distance < 0) {
        // Reverse only newly generated faces, never shared source slices.
        for (b.faces.items, 0..) |*face, i| {
            if (i != o.face and i < m.faces.len) continue;
            const reversed = try b.a.dupe(u32, face.*);
            std.mem.reverse(u32, reversed);
            face.* = reversed;
            std.mem.reverse(Src, b.corner_src.items[b.corner_starts.items[i]..][0..face.len]);
        }
    }
    return b.finish();
}

fn subdivide(b: *Builder, m: Mesh) !Mesh {
    if (m.vertices.len + m.edges.len + m.faces.len > 4_000_000) return error.MeshTooLarge;
    for (m.vertices, 0..) |v, i| _ = try b.point(v, .{ .a = @intCast(i) });
    var mid: std.AutoHashMapUnmanaged(Edge, u32) = .empty;
    for (m.edges) |e| try mid.put(b.a, e, try b.point(
        scale(add(m.vertices[e[0]], m.vertices[e[1]]), 0.5),
        .{ .a = e[0], .b = e[1], .kind = .mean2 },
    ));
    for (m.faces, 0..) |f, fi| {
        const src_face: u32 = @intCast(fi);
        const off = b.offsets[fi];
        const corner = struct {
            fn at(o: u32, j: usize) Src {
                return .{ .a = o + @as(u32, @intCast(j)) };
            }
            fn between(o: u32, j: usize, k: usize) Src {
                return .{ .a = o + @as(u32, @intCast(j)), .b = o + @as(u32, @intCast(k)), .kind = .mean2 };
            }
        };
        if (b.faces.items.len + f.len > 4_000_000) return error.MeshTooLarge;
        if (f.len == 3) {
            var middle: [3]u32 = undefined;
            for (f, 0..) |v, i| {
                const next = f[(i + 1) % 3];
                middle[i] = mid.get(.{ @min(v, next), @max(v, next) }).?;
            }
            for (f, 0..) |v, i| try b.face(
                try b.a.dupe(u32, &.{ v, middle[i], middle[(i + 2) % 3] }),
                src_face,
                &.{ corner.at(off, i), corner.between(off, i, (i + 1) % 3), corner.between(off, (i + 2) % 3, i) },
            );
            try b.face(
                try b.a.dupe(u32, &middle),
                src_face,
                &.{ corner.between(off, 0, 1), corner.between(off, 1, 2), corner.between(off, 2, 0) },
            );
            continue;
        }
        const c = try b.point(center(m, f), .{ .a = src_face, .kind = .face_mean });
        var prev = f[f.len - 1];
        for (f, 0..) |v, i| {
            const j = (i + 1) % f.len;
            const p = (i + f.len - 1) % f.len;
            const next = f[j];
            try b.quad(
                .{ v, mid.get(.{ @min(v, next), @max(v, next) }).?, c, mid.get(.{ @min(v, prev), @max(v, prev) }).? },
                src_face,
                .{
                    corner.at(off, i),
                    corner.between(off, i, j),
                    Src{ .a = src_face, .kind = .face_mean },
                    corner.between(off, p, i),
                },
            );
            prev = v;
        }
    }
    return b.finish();
}

// Each directed edge owns the inset corner at its origin. Across a reversed
// edge the next corner belongs to the adjacent face, closing a vertex fan.
const Side = struct { start: u32, end: u32, face: u32 };
fn bevel(b: *Builder, m: Mesh, d: f64) !Mesh {
    if (m.faces.len < 4 or m.faces.len + m.vertices.len != m.edges.len + 2) return error.ExpectedClosedConvexMesh;
    // Bound the supporting-plane test for this simple polyhedron profile.
    if (m.faces.len * m.vertices.len > 16_000_000) return error.MeshTooLarge;
    var sides: std.AutoHashMapUnmanaged(Edge, Side) = .empty;
    const fans = try b.a.alloc(std.ArrayList(u32), m.vertices.len);
    @memset(fans, .empty);
    var owners: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    var orientation: f64 = 0;
    for (m.faces, 0..) |f, fi| {
        const src_face: u32 = @intCast(fi);
        const cap = try ring(b, m, f, d, true, true);
        const corners = try b.a.alloc(Src, cap.len);
        for (cap, corners) |point_idx, *corner| {
            const point = b.points.items[point_idx];
            b.point_src.items[point_idx] = try weightedSrc(b, src_face, point, true);
            corner.* = try weightedSrc(b, src_face, point, false);
            try owners.put(b.a, point_idx, src_face);
        }
        try b.face(cap, src_face, corners);
        const n = mesh.normal(m.vertices, f);
        const p = m.vertices[f[0]];
        for (m.vertices) |q| {
            const delta = sub(q, p);
            const h = dot(n, delta);
            if (@abs(h) <= 1e-8 * @sqrt(dot(delta, delta))) continue;
            if (orientation * h < 0) return error.ExpectedClosedConvexMesh;
            orientation = if (h > 0) 1 else -1;
        }
        for (f, 0..) |v, i| {
            const j = (i + 1) % f.len;
            const entry = try sides.getOrPut(b.a, .{ v, f[j] });
            if (entry.found_existing) return error.ExpectedClosedConvexMesh;
            entry.value_ptr.* = .{ .start = cap[i], .end = cap[j], .face = src_face };
            try fans[v].append(b.a, cap[i]);
        }
    }
    if (orientation == 0) return error.ExpectedClosedConvexMesh;
    const next = try b.a.alloc(u32, b.points.items.len);
    for (m.edges) |e| {
        const l = sides.get(e) orelse return error.ExpectedClosedConvexMesh;
        const r = sides.get(.{ e[1], e[0] }) orelse return error.ExpectedClosedConvexMesh;
        const wall_src = @min(l.face, r.face);
        const quad = [4]u32{ l.end, l.start, r.end, r.start };
        var corners: [4]Src = undefined;
        for (quad, &corners) |point_idx, *corner| corner.* = try weightedSrc(b, wall_src, b.points.items[point_idx], false);
        try b.face(try b.a.dupe(u32, &quad), wall_src, &corners);
        next[r.end] = l.start;
        next[l.end] = r.start;
    }
    for (fans) |fan| {
        const cap = fan.items;
        if (cap.len < 3) return error.ExpectedClosedConvexMesh;
        for (1..cap.len) |i| {
            cap[i] = next[cap[i - 1]];
            if (cap[i] == cap[0]) return error.ExpectedClosedConvexMesh;
        }
        if (next[cap[cap.len - 1]] != cap[0]) return error.ExpectedClosedConvexMesh;
        var fan_src: u32 = std.math.maxInt(u32);
        for (cap) |point_idx| fan_src = @min(fan_src, owners.get(point_idx).?);
        const corners = try b.a.alloc(Src, cap.len);
        for (cap, corners) |point_idx, *corner| corner.* = try weightedSrc(b, fan_src, b.points.items[point_idx], false);
        try b.face(cap, fan_src, corners);
    }
    return b.finish();
}

fn selection(a: Allocator, ids: Face, count: usize) ![]bool {
    const mask = try a.alloc(bool, count);
    @memset(mask, false);
    for (ids) |i| {
        if (i >= count or mask[i]) return error.InvalidSelection;
        mask[i] = true;
    }
    return mask;
}

fn remap(b: *Builder, m: Mesh, o: Options, merge: bool) !Mesh {
    if (!merge and o.faces.len != 0) {
        if (o.vertices.len != 0) return error.InvalidSelection;
        const removed = try selection(b.a, o.faces, m.faces.len);
        // Drop newly orphaned vertices, not unrelated loose points.
        const orphan = try b.a.alloc(bool, m.vertices.len);
        @memset(orphan, false);
        for (m.faces, removed) |f, drop| if (drop) {
            for (f) |v| orphan[v] = true;
        };
        for (m.faces, removed) |f, drop| if (!drop) {
            for (f) |v| orphan[v] = false;
        };
        const map = try b.a.alloc(u32, m.vertices.len);
        for (m.vertices, orphan, map, 0..) |v, drop, *idx, vi| {
            if (!drop) idx.* = try b.point(v, .{ .a = @intCast(vi) });
        }
        for (m.faces, removed, 0..) |f, drop, fi| if (!drop) {
            const updated = try b.a.alloc(u32, f.len);
            for (f, updated) |v, *dst| dst.* = map[v];
            try b.face(updated, @intCast(fi), try b.copyCorners(@intCast(fi)));
        };
        return b.finish();
    }
    if (o.faces.len != 0 or o.vertices.len == 0 or (merge and o.vertices.len < 2)) return error.InvalidSelection;
    const selected = try selection(b.a, o.vertices, m.vertices.len);
    const indices = try b.a.alloc(u32, m.vertices.len);
    var joint: ?u32 = null;
    for (m.vertices, selected, indices, 0..) |p, chosen, *index, vi| {
        if (!chosen) {
            index.* = try b.point(p, .{ .a = @intCast(vi) });
        } else if (merge) {
            // pointmerge keeps the first listed vertex's point data.
            if (joint == null) joint = try b.point(center(m, o.vertices), .{ .a = o.vertices[0] });
            index.* = joint.?;
        }
    }
    faces: for (m.faces, 0..) |f, fi| {
        var runs: usize = 0;
        var prev = f[f.len - 1];
        const out = try b.a.alloc(u32, f.len);
        const corners = try b.a.alloc(Src, f.len);
        var len: usize = 0;
        for (f, 0..) |v, j| {
            if (selected[v]) {
                if (!merge) continue :faces;
                if (selected[prev]) continue;
                runs += 1;
            }
            out[len] = indices[v];
            corners[len] = .{ .a = b.offsets[fi] + @as(u32, @intCast(j)) };
            len += 1;
            prev = v;
        }
        if (runs > 1) return error.PinchedFace;
        if (len >= 3) try b.face(out[0..len], @intCast(fi), corners[0..len]);
    }
    return b.finish();
}

fn compareEdge(key: Edge, e: Edge) std.math.Order {
    return if (key[0] == e[0]) std.math.order(key[1], e[1]) else std.math.order(key[0], e[0]);
}

const Operation = enum { extrude, inset, bevel, subdivide, merge, delete };

pub fn apply(a: Allocator, m: Mesh, options: Options) !Mesh {
    const op = std.meta.stringToEnum(Operation, options.op) orelse return error.InvalidOperation;
    if (options.id.len == 0) return error.InvalidOperation;
    if (op != .extrude and op != .inset and options.face != 0) return error.InvalidSelection;
    if (options.vertices.len != 0 and op != .merge and op != .delete) return error.InvalidSelection;
    if (options.faces.len != 0 and op != .extrude and op != .inset and op != .merge and op != .delete)
        return error.InvalidSelection;
    if (options.region and op != .extrude and op != .inset) return error.InvalidSelection;
    if (op == .extrude or op == .inset or op == .bevel) {
        if (!std.math.isFinite(options.distance) or options.distance == 0 or (op != .extrude and options.distance < 0)) return error.InvalidDistance;
    } else if (options.distance != 0.1) return error.InvalidDistance;
    const boundary = try mesh.init(a, m.vertices, m.faces);
    // Only polygon edges can be regenerated after editing.
    for (m.edges) |e| {
        const key = Edge{ @min(e[0], e[1]), @max(e[0], e[1]) };
        if (std.sort.binarySearch(Edge, boundary.edges, key, compareEdge) == null) return error.UnsupportedLooseEdge;
    }
    var input = m;
    input.edges = boundary.edges;
    if (op == .extrude or op == .inset) {
        const list: []const u32 = if (options.faces.len != 0) options.faces else &.{options.face};
        _ = try selection(a, list, input.faces.len);
        if (options.region) {
            var b = try Builder.init(a, input);
            return if (op == .inset) editInsetRegion(&b, input, options, list) else editRegion(&b, input, options, list);
        }
        // Individual semantics: each selected face in turn, in listed
        // order. editFace keeps original face slots and vertex indices,
        // so later selections still name original faces.
        var current = input;
        for (list) |fi| {
            var b = try Builder.init(a, current);
            var single = options;
            single.face = fi;
            single.faces = &.{};
            current = try editFace(&b, current, single, op == .inset);
        }
        return current;
    }
    var b = try Builder.init(a, input);
    return switch (op) {
        .extrude, .inset => unreachable,
        .bevel => bevel(&b, input, options.distance),
        .subdivide => subdivide(&b, input),
        .merge, .delete => remap(&b, input, options, op == .merge),
    };
}

test "unsupported loose edges are never silently discarded" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const o = Options{ .op = "bevel", .id = "plane" };
    const m = Mesh{ .vertices = &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 } }, .faces = &.{}, .edges = &.{.{ 0, 1 }} };
    try std.testing.expectError(error.UnsupportedLooseEdge, apply(a, m, o));
}

test "bevel interpolates layers with mean-value coordinates" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var layered = cube;
    layered.uvs = &.{ .{ 0, 1 }, .{ 0.04, 0.97 }, .{ 0.08, 0.94 }, .{ 0.12, 0.91 }, .{ 0.16, 0.88 }, .{ 0.2, 0.85 }, .{ 0.24, 0.82 }, .{ 0.28, 0.79 }, .{ 0.32, 0.76 }, .{ 0.36, 0.73 }, .{ 0.4, 0.7 }, .{ 0.44, 0.67 }, .{ 0.48, 0.64 }, .{ 0.52, 0.61 }, .{ 0.56, 0.58 }, .{ 0.6, 0.55 }, .{ 0.64, 0.52 }, .{ 0.68, 0.49 }, .{ 0.72, 0.46 }, .{ 0.76, 0.43 }, .{ 0.8, 0.4 }, .{ 0.84, 0.37 }, .{ 0.88, 0.34 }, .{ 0.92, 0.31 } };
    layered.attributes = &.{
        .{ .name = "weight", .domain = .point, .values = &.{ 0, 0.25, 0.5, 0.75, 1, 1.25, 1.5, 1.75 } },
        .{ .name = "heat", .domain = .face, .values = &.{ 2, 4, 6, 8, 10, 12 } },
    };
    const m = try apply(a, layered, .{ .id = "box", .op = "bevel", .distance = 0.25 });
    try checkClosed(a, m, .{ 24, 48, 26 });
    // The bottom face's corner at (-1,-1,-1) insets to (-.75,-.75,-1);
    // mean-value weights over that face give weight 0.111111...
    var found = false;
    for (m.vertices, m.attributes.?[0].values) |v, w| if (std.meta.eql(v, Vec{ -0.75, -0.75, -1 })) {
        try std.testing.expectApproxEqAbs(@as(f64, 0.111111), w, 1e-5);
        found = true;
    };
    try std.testing.expect(found);
    try std.testing.expect(m.uvs != null and m.uvs.?.len == 96);
}

const cube = Mesh{
    .vertices = &.{ .{ -1, -1, -1 }, .{ 1, -1, -1 }, .{ 1, 1, -1 }, .{ -1, 1, -1 }, .{ -1, -1, 1 }, .{ 1, -1, 1 }, .{ 1, 1, 1 }, .{ -1, 1, 1 } },
    .faces = &.{ &.{ 0, 3, 2, 1 }, &.{ 4, 5, 6, 7 }, &.{ 0, 1, 5, 4 }, &.{ 1, 2, 6, 5 }, &.{ 2, 3, 7, 6 }, &.{ 3, 0, 4, 7 } },
};

fn checkClosed(a: Allocator, m: Mesh, counts: [3]usize) !void {
    try std.testing.expectEqual(counts, [3]usize{ m.vertices.len, m.edges.len, m.faces.len });
    var directed: std.AutoHashMapUnmanaged(Edge, void) = .empty;
    for (m.faces) |f| {
        var prev = f[f.len - 1];
        for (f) |i| {
            try std.testing.expect(!(try directed.getOrPut(a, .{ prev, i })).found_existing);
            prev = i;
        }
    }
    try std.testing.expectEqual(m.edges.len * 2, directed.count());
}

test "subdivide interpolates layers; extrude duplicates them; merge keeps first" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const quad = Mesh{
        .vertices = &.{ .{ 0, 0, 0 }, .{ 2, 0, 0 }, .{ 2, 2, 0 }, .{ 0, 2, 0 } },
        .faces = &.{&.{ 0, 1, 2, 3 }},
        .uvs = &.{ .{ 0, 0 }, .{ 1, 0 }, .{ 1, 1 }, .{ 0, 1 } },
        .attributes = &.{
            .{ .name = "weight", .domain = .point, .values = &.{ 10, 20, 30, 40 } },
            .{ .name = "heat", .domain = .face, .values = &.{7} },
            .{ .name = "seam", .domain = .corner, .values = &.{ 0, 1, 2, 3 } },
        },
    };
    const split = try apply(a, quad, .{ .id = "q", .op = "subdivide" });
    try std.testing.expectEqual(@as(usize, 9), split.vertices.len);
    // Center point is last; its layer values average the whole face.
    try std.testing.expectEqual(@as(f64, 25), split.attributes.?[0].values[8]);
    try std.testing.expectEqualSlices(f64, &.{ 7, 7, 7, 7 }, split.attributes.?[1].values);
    // First sub-face is (0, mid, center, mid): corners copy, mean, mean, mean.
    try std.testing.expectEqualSlices(f64, &.{ 0, 0.5, 1.5, 1.5 }, split.attributes.?[2].values[0..4]);
    try std.testing.expectEqual(mesh.UV{ 0.5, 0.5 }, split.uvs.?[2]);

    const ext = try apply(a, quad, .{ .id = "q", .op = "extrude", .distance = 1 });
    try std.testing.expectEqual(@as(usize, 8), ext.vertices.len);
    try std.testing.expectEqualSlices(f64, &.{ 10, 20, 30, 40, 10, 20, 30, 40 }, ext.attributes.?[0].values);
    try std.testing.expectEqualSlices(f64, &.{ 7, 7, 7, 7, 7, 7 }, ext.attributes.?[1].values);
    // Cap face keeps the original corner loop.
    try std.testing.expectEqualSlices(f64, &.{ 0, 1, 2, 3 }, ext.attributes.?[2].values[0..4]);
    try std.testing.expectEqualSlices(mesh.UV, quad.uvs.?, ext.uvs.?[0..4]);

    const joined = try apply(a, quad, .{ .id = "q", .op = "merge", .vertices = &.{ 1, 0 } });
    try std.testing.expectEqual(@as(usize, 3), joined.vertices.len);
    // pointmerge keeps the first listed vertex's data.
    try std.testing.expectEqual(@as(f64, 20), joined.attributes.?[0].values[0]);
}

test "extrude replaces the face in place and inset offsets each edge" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const options = try std.json.parseFromSliceLeaky(Options, a,
        \\{"id":"box","op":"extrude","face":1,"distance":0.5}
    , .{});
    const m = try apply(a, cube, options);
    try checkClosed(a, m, .{ 12, 20, 10 });
    try std.testing.expectEqual(Vec{ -1, -1, 1.5 }, m.vertices[m.faces[1][0]]);
    const inner = try apply(a, m, .{ .id = "box", .op = "inset", .face = 1, .distance = 0.25 });
    try checkClosed(a, inner, .{ 16, 28, 14 });
    try std.testing.expectEqual(Vec{ -0.75, -0.75, 1.5 }, inner.vertices[inner.faces[1][0]]);
    try std.testing.expectError(error.InvalidDistance, apply(a, cube, .{ .id = "box", .op = "inset", .distance = 1 }));
}

test "extrude and inset apply per selected face; bad selections fail" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Top (1) and side (3) faces extruded individually: each adds a cap.
    const grown = try apply(a, cube, .{ .id = "box", .op = "extrude", .faces = &.{ 1, 3 }, .distance = 0.5 });
    try std.testing.expectEqual(@as(usize, 16), grown.vertices.len);
    try std.testing.expectEqual(@as(usize, 14), grown.faces.len);
    try std.testing.expectEqual(Vec{ -1, -1, 1.5 }, grown.vertices[grown.faces[1][0]]);
    const rimmed = try apply(a, cube, .{ .id = "box", .op = "inset", .faces = &.{ 1, 3 }, .distance = 0.25 });
    try std.testing.expectEqual(@as(usize, 16), rimmed.vertices.len);
    try std.testing.expectEqual(@as(usize, 14), rimmed.faces.len);
    try std.testing.expectEqual(Vec{ -0.75, -0.75, 1 }, rimmed.vertices[rimmed.faces[1][0]]);
    // A one-item list matches the single-face form.
    const listed = try apply(a, cube, .{ .id = "box", .op = "extrude", .faces = &.{1}, .distance = 0.5 });
    const single = try apply(a, cube, .{ .id = "box", .op = "extrude", .face = 1, .distance = 0.5 });
    try std.testing.expectEqualSlices(Vec, single.vertices, listed.vertices);
    try std.testing.expectEqual(single.faces.len, listed.faces.len);
    try std.testing.expectError(error.InvalidSelection, apply(a, cube, .{ .id = "box", .op = "extrude", .faces = &.{ 1, 1 }, .distance = 0.5 }));
    try std.testing.expectError(error.InvalidSelection, apply(a, cube, .{ .id = "box", .op = "inset", .faces = &.{6}, .distance = 0.25 }));
    try std.testing.expectError(error.InvalidSelection, apply(a, cube, .{ .id = "box", .op = "extrude", .faces = &.{1}, .vertices = &.{0}, .distance = 0.5 }));
}

test "region extrude shares cap vertices at offset-plane intersections" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const grown = try apply(a, cube, .{ .id = "box", .op = "extrude", .faces = &.{ 1, 3 }, .region = true, .distance = 0.5 });
    try std.testing.expectEqual(@as(usize, 14), grown.vertices.len);
    try std.testing.expectEqual(@as(usize, 12), grown.faces.len);
    var found = false;
    for (grown.vertices) |v| if (std.meta.eql(v, Vec{ 1.5, -1, 1.5 })) {
        found = true;
    };
    try std.testing.expect(found);
    const one = try apply(a, cube, .{ .id = "box", .op = "extrude", .faces = &.{1}, .region = true, .distance = 0.5 });
    const single = try apply(a, cube, .{ .id = "box", .op = "extrude", .face = 1, .distance = 0.5 });
    try std.testing.expectEqualSlices(Vec, single.vertices, one.vertices);
    try std.testing.expectEqual(single.faces.len, one.faces.len);
    const rim = try apply(a, cube, .{ .id = "box", .op = "inset", .faces = &.{ 1, 3 }, .region = true, .distance = 0.25 });
    try std.testing.expectEqual(@as(usize, 14), rim.vertices.len);
    try std.testing.expectEqual(@as(usize, 12), rim.faces.len);
    var shared = false;
    for (rim.vertices) |v| if (std.meta.eql(v, Vec{ 1, -0.75, 1 })) {
        shared = true;
    };
    try std.testing.expect(shared);
    try std.testing.expectError(error.UnsupportedRegionInset, apply(a, cube, .{ .id = "box", .op = "inset", .faces = &.{1}, .region = true, .even = false, .distance = 0.25 }));
}

test "bevel closes each vertex fan and preserves outward winding" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const o = Options{ .op = "bevel", .id = "box", .distance = 0.25 };
    const m = try apply(a, cube, o);
    try checkClosed(a, m, .{ 24, 48, 26 });
    try std.testing.expectEqual(Vec{ -0.75, -0.75, -1 }, m.vertices[0]);
    for (m.faces) |f| try std.testing.expect(dot(mesh.normal(m.vertices, f), center(m, f)) > 0);
    const open = try apply(a, cube, .{ .op = "delete", .id = "box", .faces = &.{0} });
    try std.testing.expectEqual(8, open.vertices.len);
    try std.testing.expectEqual(5, open.faces.len);
    try std.testing.expectError(error.ExpectedClosedConvexMesh, apply(a, open, o));
}

test "subdivision uses one midpoint per shared edge and a center per face" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = try apply(a, cube, .{ .id = "box", .op = "subdivide" });
    try checkClosed(a, m, .{ 26, 48, 24 });
    try std.testing.expectEqual(Vec{ 0, 0, -1 }, m.vertices[m.faces[0][2]]);
    try std.testing.expectEqual(Vec{ -1, 0, -1 }, m.vertices[m.faces[0][1]]);
}

test "merge wraps a face boundary; vertex deletion removes incident faces" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = try apply(a, cube, .{ .id = "box", .op = "merge", .vertices = &.{ 0, 1 } });
    try checkClosed(a, m, .{ 7, 11, 6 });
    try std.testing.expectEqual(Vec{ 0, -1, -1 }, m.vertices[0]);
    const d = try apply(a, cube, .{ .id = "box", .op = "delete", .vertices = &.{0} });
    try std.testing.expectEqual(7, d.vertices.len);
    try std.testing.expectEqual(3, d.faces.len);
    try std.testing.expectError(error.PinchedFace, apply(a, cube, .{ .id = "box", .op = "merge", .vertices = &.{ 0, 2 } }));
    try std.testing.expectError(error.InvalidSelection, apply(a, cube, .{ .id = "box", .op = "merge", .vertices = &.{ 1, 1 } }));
    try std.testing.expectError(error.InvalidSelection, apply(a, cube, .{ .id = "box", .op = "delete", .faces = &.{6} }));
}
