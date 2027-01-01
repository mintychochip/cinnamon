//! Arena-owned topology edits. Only loose edges survive independently of faces.
const std = @import("std");
const mesh = @import("mesh.zig");
const triangulation = @import("triangulation.zig");
const Allocator = std.mem.Allocator;
const Edge = mesh.Edge;
const Face = mesh.Face;
const Mesh = mesh.Mesh;
const Vec = mesh.Vec;
const none = std.math.maxInt(u32);

pub const Options = struct {
    mode: enum { triangulate, flip_normals, recalc_normals, weld, dissolve, poke, split, duplicate, fill_holes, vert_connect, dissolve_verts, dissolve_faces, beautify, dissolve_limited, smooth, edge_rotate, edge_split, bridge_loops, edge_face_add },
    faces: []const u32 = &.{},
    edges: []const Edge = &.{},
    vertices: []const u32 = &.{},
    distance: ?f64 = null,
    factor: ?f64 = null,
    repeat: u32 = 1,
    axes: [3]bool = .{ true, true, true },
    use_ccw: bool = false,
    twist_offset: i32 = 0,
};

fn key(x: u32, y: u32) Edge {
    return .{ @min(x, y), @max(x, y) };
}
const Side = struct { face: u32, at: u32, forward: bool };
const Link = struct { first: Side, second: ?Side = null, extra: bool = false };
const Links = std.AutoHashMapUnmanaged(Edge, Link);

fn adjacency(a: Allocator, m: Mesh) !Links {
    var links: Links = .empty;
    for (m.faces, 0..) |f, i| for (f, 0..) |x, j| {
        const y = f[(j + 1) % f.len];
        const side: Side = .{ .face = @intCast(i), .at = @intCast(j), .forward = x < y };
        const entry = try links.getOrPut(a, key(x, y));
        const l = entry.value_ptr;
        if (!entry.found_existing) l.* = .{ .first = side } else if (l.second == null) l.second = side else l.extra = true;
    };
    return links;
}

fn sub(p: Vec, q: Vec) Vec {
    return .{ p[0] - q[0], p[1] - q[1], p[2] - q[2] };
}
fn cross(p: Vec, q: Vec) Vec {
    return .{ p[1] * q[2] - p[2] * q[1], p[2] * q[0] - p[0] * q[2], p[0] * q[1] - p[1] * q[0] };
}
fn dot(p: Vec, q: Vec) f64 {
    return p[0] * q[0] + p[1] * q[1] + p[2] * q[2];
}

// Propagate relative winding. Open components keep the seed orientation.
fn orient(a: Allocator, m: Mesh, links: Links) ![]bool {
    const seen = try a.alloc(bool, m.faces.len);
    @memset(seen, false);
    const flip = try a.alloc(bool, m.faces.len);
    @memset(flip, false);
    var queue: std.ArrayList(u32) = .empty;
    for (m.faces, 0..) |seed, start| {
        if (seen[start]) continue;
        seen[start] = true;
        queue.clearRetainingCapacity();
        try queue.append(a, @intCast(start));
        var closed = true;
        var volume: f64 = 0;
        const origin = m.vertices[seed[0]];
        var cursor: usize = 0;
        while (cursor < queue.items.len) : (cursor += 1) {
            const i = queue.items[cursor];
            const f = m.faces[i];
            const p = sub(m.vertices[f[0]], origin);
            for (f, 0..) |x, j| {
                const y = f[(j + 1) % f.len];
                const l = links.get(key(x, y)).?;
                if (l.extra) return error.NonManifold;
                const second = l.second orelse {
                    closed = false;
                    continue;
                };
                const next = if (l.first.face == i) second else l.first;
                const reverse = flip[i] != (next.forward == (x < y));
                if (!seen[next.face]) {
                    seen[next.face] = true;
                    flip[next.face] = reverse;
                    try queue.append(a, next.face);
                } else if (flip[next.face] != reverse) return error.InconsistentWinding;
                const v = dot(p, cross(sub(m.vertices[x], origin), sub(m.vertices[y], origin)));
                volume += if (flip[i]) -v else v;
            }
        }
        if (closed and volume < 0) for (queue.items) |i| {
            flip[i] = !flip[i];
        };
    }
    return flip;
}

// For point and corner maps, indices beyond the source domain denote a
// generated poke center, encoded as domain length + source face index.
const Builder = struct {
    a: Allocator,
    m: Mesh,
    offsets: []u32,
    points: std.ArrayList(Vec) = .empty,
    point_src: std.ArrayList(u32) = .empty,
    faces: std.ArrayList(Face) = .empty,
    face_src: std.ArrayList(u32) = .empty,
    corner_src: std.ArrayList(u32) = .empty,
    loose: std.ArrayList(Edge) = .empty,

    fn point(b: *Builder, p: Vec, src: u32) !u32 {
        if (b.points.items.len >= 4_000_000) return error.MeshTooLarge;
        try b.points.append(b.a, p);
        try b.point_src.append(b.a, src);
        return @intCast(b.points.items.len - 1);
    }
    fn face(b: *Builder, f: Face, i: u32) ![]u32 {
        if (b.faces.items.len >= 4_000_000 or b.corner_src.items.len + f.len > 16_000_000) return error.MeshTooLarge;
        try b.faces.append(b.a, f);
        try b.face_src.append(b.a, i);
        return b.corner_src.addManyAsSlice(b.a, f.len);
    }
    fn copy(b: *Builder, f: Face, i: u32, reverse: bool) !void {
        const out = if (reverse) blk: {
            const r = try b.a.dupe(u32, f);
            std.mem.reverse(u32, r);
            break :blk r;
        } else f;
        const sources = try b.face(out, i);
        for (sources, 0..) |*src, j| src.* = b.offsets[i] + @as(u32, @intCast(if (reverse) f.len - 1 - j else j));
    }
    fn map(b: Builder, comptime T: type, data: []const T, src: []const u32, is_point: bool) ![]T {
        const out = try b.a.alloc(T, src.len);
        var cached: u32 = none;
        var mean: T = undefined;
        for (src, out) |index, *v| {
            if (index < data.len) {
                v.* = data[index];
                continue;
            }
            if (index != cached) {
                cached = index;
                const i = index - data.len;
                const f = b.m.faces[i];
                mean = std.mem.zeroes(T);
                const n: f64 = @floatFromInt(f.len);
                for (f, 0..) |id, j| {
                    const x = data[if (is_point) id else b.offsets[i] + j];
                    if (T == f64) mean += x / n else {
                        for (0..2) |k| mean[k] += x[k] / n;
                    }
                }
            }
            v.* = mean;
        }
        return out;
    }
    fn finish(b: Builder) !Mesh {
        var result: Mesh = .{ .vertices = b.points.items, .faces = b.faces.items, .edges = b.loose.items };
        if (b.m.uvs) |uv| result.uvs = try b.map(mesh.UV, uv, b.corner_src.items, false);
        if (b.m.attributes) |attrs| {
            const out = try b.a.dupe(mesh.Attribute, attrs);
            for (out) |*attr| attr.values = try b.map(f64, attr.values, switch (attr.domain) {
                .point => b.point_src.items,
                .face => b.face_src.items,
                .corner => b.corner_src.items,
            }, attr.domain == .point);
            result.attributes = out;
        }
        return mesh.validate(b.a, result);
    }
};

fn checkPolygon(a: Allocator, vertices: []const Vec, f: Face) !void {
    _ = try triangulation.triangulate(a, .{ .vertices = vertices, .faces = &.{f} }, @intCast(f.len - 2));
}

fn poke(b: *Builder, i: u32) !void {
    const f = b.m.faces[i];
    try checkPolygon(b.a, b.m.vertices, f);
    const normal = mesh.normal(b.m.vertices, f);
    var center: Vec = @splat(0);
    for (f) |id| for (0..3) |k| {
        center[k] += b.m.vertices[id][k] / @as(f64, @floatFromInt(f.len));
    };
    const mid = try b.point(center, @as(u32, @intCast(b.m.vertices.len)) + i);
    for (f, 0..) |x, j| {
        const k = (j + 1) % f.len;
        const y = f[k];
        if (dot(normal, cross(sub(b.m.vertices[x], center), sub(b.m.vertices[y], center))) <= 0) return error.InvalidCenter;
        const src = try b.face(try b.a.dupe(u32, &.{ x, y, mid }), i);
        src[0] = b.offsets[i] + @as(u32, @intCast(j));
        src[1] = b.offsets[i] + @as(u32, @intCast(k));
        src[2] = b.offsets[b.m.faces.len] + i;
    }
}

fn dissolve(b: *Builder, links: Links, e: Edge) !void {
    const l = links.get(key(e[0], e[1])) orelse return error.InvalidSelection;
    const second = l.second orelse return error.InvalidSelection;
    if (l.extra or l.first.forward == second.forward) return error.InvalidSelection;
    if (b.m.uvs != null) return error.UnsupportedLayers;
    for (b.m.attributes orelse &.{}) |attr| switch (attr.domain) {
        .point => {},
        .corner => return error.UnsupportedLayers,
        .face => if (attr.values[l.first.face] != attr.values[second.face]) return error.UnsupportedLayers,
    };
    const f = try b.a.alloc(u32, b.m.faces[l.first.face].len + b.m.faces[second.face].len - 2);
    var n: usize = 0;
    for ([_]Side{ l.first, second }) |side| {
        const src = b.m.faces[side.face];
        for (1..src.len) |j| {
            f[n] = src[(side.at + j) % src.len];
            n += 1;
        }
    }
    try checkPolygon(b.a, b.m.vertices, f);
    for (b.m.faces, 0..) |old, i| {
        if (i == l.first.face) @memset(try b.face(f, @intCast(i)), 0) else if (i != second.face) try b.copy(old, @intCast(i), false);
    }
}

fn fill(b: *Builder, links: Links) !void {
    if (b.m.uvs != null) return error.UnsupportedLayers;
    for (b.m.attributes orelse &.{}) |attr| if (attr.domain != .point) return error.UnsupportedLayers;
    const next = try b.a.alloc(u32, b.m.vertices.len);
    @memset(next, none);
    var it = links.iterator();
    while (it.next()) |entry| {
        const l = entry.value_ptr;
        if (l.extra) return error.NonManifold;
        if (l.second) |other| {
            if (other.forward == l.first.forward) return error.InconsistentWinding;
            continue;
        }
        const e = entry.key_ptr.*;
        const from = e[@intFromBool(l.first.forward)];
        if (next[from] != none) return error.NonManifold;
        next[from] = e[@intFromBool(!l.first.forward)];
    }
    for (next, 0..) |id, start| {
        if (id == none) continue;
        var loop: std.ArrayList(u32) = .empty;
        var v: u32 = @intCast(start);
        while (true) {
            try loop.append(b.a, v);
            const y = next[v];
            next[v] = none;
            if (y == none) return error.NonManifold;
            if (y == start) break;
            v = y;
        }
        if (loop.items.len < 3) return error.InvalidFace;
        try checkPolygon(b.a, b.m.vertices, loop.items);
        @memset(try b.face(loop.items, 0), 0);
    }
}

fn lessX(vertices: []const Vec, x: u32, y: u32) bool {
    return vertices[x][0] < vertices[y][0] or (vertices[x][0] == vertices[y][0] and x < y);
}
fn weld(b: *Builder, remap: []u32, d: f64) !void {
    if (!std.math.isFinite(d) or d < 0 or d > 1e51) return error.InvalidDistance;
    const vertices = b.m.vertices;
    const order = try b.a.alloc(u32, vertices.len);
    for (order, 0..) |*id, i| id.* = @intCast(i);
    std.mem.sort(u32, order, vertices, lessX);
    // Greedy, non-transitive clusters around actual input points.
    var budget: usize = 32_000_000;
    for (order, 0..) |id, i| {
        if (remap[id] != none) continue;
        remap[id] = id;
        for (order[i + 1 ..]) |other| {
            if (budget == 0) return error.WeldTooDense;
            budget -= 1;
            const delta = sub(vertices[other], vertices[id]);
            if (delta[0] > d) break;
            if (remap[other] != none) continue;
            const scale = @max(@abs(delta[0]), @abs(delta[1]), @abs(delta[2]));
            if (scale > d) continue;
            if (scale != 0) {
                const unit = Vec{ delta[0] / scale, delta[1] / scale, delta[2] / scale };
                if (@sqrt(dot(unit, unit)) > d / scale) continue;
            }
            for (b.m.attributes orelse &.{}) |attr| if (attr.domain == .point and attr.values[id] != attr.values[other]) return error.UnsupportedLayers;
            remap[other] = id;
        }
    }
    const compact = try b.a.alloc(u32, vertices.len);
    for (vertices, 0..) |p, i| if (remap[i] == i) {
        compact[i] = try b.point(p, @intCast(i));
    };
    for (remap) |*id| id.* = compact[id.*];
    for (b.m.faces, 0..) |f, i| {
        const out = try b.a.alloc(u32, f.len);
        var n: usize = 0;
        for (f) |id| {
            if (n > 0 and out[n - 1] == remap[id]) continue;
            out[n] = remap[id];
            n += 1;
        }
        if (n > 1 and out[n - 1] == out[0]) n -= 1;
        if (n != f.len) {
            if (b.m.uvs != null) return error.UnsupportedLayers;
            for (b.m.attributes orelse &.{}) |attr| if (attr.domain == .corner) return error.UnsupportedLayers;
        }
        if (n >= 3) try b.copy(out[0..n], @intCast(i), false);
    }
}

fn vertConnect(b: *Builder, m: Mesh, pair: [2]u32) !void {
    var found: ?struct { face: u32, pa: usize, pb: usize } = null;
    for (m.faces, 0..) |f, fi| {
        const pa = std.mem.indexOfScalar(u32, f, pair[0]) orelse continue;
        const pb = std.mem.indexOfScalar(u32, f, pair[1]) orelse continue;
        const lo = @min(pa, pb);
        const hi = @max(pa, pb);
        if (hi - lo == 1 or (lo == 0 and hi == f.len - 1)) continue;
        if (found != null) return error.InvalidSelection;
        found = .{ .face = @intCast(fi), .pa = pa, .pb = pb };
    }
    const hit = found orelse return error.InvalidSelection;
    for (m.faces, 0..) |f, fi| {
        const i: u32 = @intCast(fi);
        if (i != hit.face) {
            try b.copy(f, i, false);
            continue;
        }
        // Two subloops between the pair, following the face order.
        for ([2][2]usize{ .{ hit.pa, hit.pb }, .{ hit.pb, hit.pa } }) |span| {
            var loop: std.ArrayList(u32) = .empty;
            var corners: std.ArrayList(u32) = .empty;
            var j = span[0];
            while (true) {
                try loop.append(b.a, f[j]);
                try corners.append(b.a, b.offsets[i] + @as(u32, @intCast(j)));
                if (j == span[1]) break;
                j = (j + 1) % f.len;
            }
            const src = try b.face(loop.items, i);
            @memcpy(src, corners.items);
        }
    }
}

/// Dissolve one vertex: incident faces merge into their union boundary.
/// The merged loop walks each incident face's remaining path, chained at
/// shared neighbors; corner data follows the path each vertex came from.
fn dissolveOne(a: Allocator, m: Mesh, v: u32) !Mesh {
    const offsets = try a.alloc(u32, m.faces.len + 1);
    offsets[0] = 0;
    for (m.faces, 0..) |f, i| offsets[i + 1] = offsets[i] + @as(u32, @intCast(f.len));
    var b = Builder{ .a = a, .m = m, .offsets = offsets };
    const remap = try a.alloc(u32, m.vertices.len);
    @memset(remap, none);
    for (m.vertices, 0..) |p, i| if (i != v) {
        remap[i] = try b.point(p, @intCast(i));
    };
    const input = try mesh.validate(a, m);
    const links = try adjacency(a, m);
    for (input.edges) |e| if (!links.contains(e) and e[0] != v and e[1] != v) {
        try b.loose.append(a, .{ remap[e[0]], remap[e[1]] });
    };
    const Path = struct { face: u32, verts: []u32, corners: []u32 };
    var paths: std.ArrayList(Path) = .empty;
    var incident = try a.alloc(bool, m.faces.len);
    @memset(incident, false);
    for (m.faces, 0..) |f, fi| {
        const at = std.mem.indexOfScalar(u32, f, v) orelse continue;
        if (std.mem.count(u32, f, &.{v}) != 1) return error.UnsupportedDissolveVertex;
        incident[fi] = true;
        const verts = try a.alloc(u32, f.len - 1);
        const corners = try a.alloc(u32, f.len - 1);
        for (verts, corners, 0..) |*out_v, *out_c, k| {
            const j = (at + 1 + k) % f.len;
            out_v.* = f[j];
            out_c.* = offsets[fi] + @as(u32, @intCast(j));
        }
        try paths.append(a, .{ .face = @intCast(fi), .verts = verts, .corners = corners });
    }
    var merged_verts: std.ArrayList(u32) = .empty;
    var merged_corners: std.ArrayList(u32) = .empty;
    var merged_src: u32 = 0;
    if (paths.items.len != 0) {
        // The merged face inherits face data from the last incident face;
        // each junction corner comes from the path starting there.
        merged_src = paths.items[paths.items.len - 1].face;
        const used = try a.alloc(bool, paths.items.len);
        @memset(used, false);
        used[0] = true;
        try merged_verts.appendSlice(a, paths.items[0].verts);
        try merged_corners.appendSlice(a, paths.items[0].corners);
        var chained: usize = 1;
        while (chained < paths.items.len) {
            const tail = merged_verts.items[merged_verts.items.len - 1];
            const head = merged_verts.items[0];
            var advanced = false;
            for (paths.items, 0..) |path, pi| {
                if (used[pi]) continue;
                if (path.verts[0] == tail) {
                    merged_corners.items[merged_corners.items.len - 1] = path.corners[0];
                    try merged_verts.appendSlice(a, path.verts[1..]);
                    try merged_corners.appendSlice(a, path.corners[1..]);
                } else if (path.verts[path.verts.len - 1] == head) {
                    try merged_verts.insertSlice(a, 0, path.verts[0 .. path.verts.len - 1]);
                    try merged_corners.insertSlice(a, 0, path.corners[0 .. path.corners.len - 1]);
                } else continue;
                used[pi] = true;
                chained += 1;
                advanced = true;
                break;
            }
            if (!advanced) return error.UnsupportedDissolveVertex;
        }
        // A closed fan's final path ends back at the loop start.
        if (merged_verts.items.len > 1 and merged_verts.items[merged_verts.items.len - 1] == merged_verts.items[0]) {
            _ = merged_verts.pop();
            _ = merged_corners.pop();
        }
        if (merged_verts.items.len < 3) return error.UnsupportedDissolveVertex;
        for (merged_verts.items, 0..) |x, xi| for (merged_verts.items[xi + 1 ..]) |y| {
            if (x == y) return error.UnsupportedDissolveVertex;
        };
        try checkPolygon(a, m.vertices, merged_verts.items);
    }
    var emitted = false;
    for (m.faces, 0..) |f, fi| {
        const i: u32 = @intCast(fi);
        if (incident[fi]) {
            if (emitted) continue;
            emitted = true;
            const out = try a.alloc(u32, merged_verts.items.len);
            for (merged_verts.items, out) |old, *new| new.* = remap[old];
            const src = try b.face(out, merged_src);
            @memcpy(src, merged_corners.items);
            continue;
        }
        const out = try a.alloc(u32, f.len);
        for (f, out) |old, *new| new.* = remap[old];
        const src = try b.face(out, i);
        for (src, 0..) |*s, j| s.* = offsets[i] + @as(u32, @intCast(j));
    }
    return b.finish();
}

fn cornerFromPair(faces: [2]Face, bases: [2]u32, v: u32, outgoing: u32, incoming: u32) u32 {
    for (faces, bases) |f, base| for (f, 0..) |tv, j| {
        if (tv == v and f[(j + 1) % f.len] == outgoing) return base + @as(u32, @intCast(j));
    };
    for (faces, bases) |f, base| for (f, 0..) |tv, j| {
        if (tv == v and f[(j + f.len - 1) % f.len] == incoming) return base + @as(u32, @intCast(j));
    };
    unreachable;
}

/// Rotate one edge between its two faces: both endpoints shift one
/// step along the loop-oriented union boundary (counterclockwise picks
/// successors, clockwise predecessors) and the boundary is re-split by
/// the shifted chord. Corners follow their outgoing edge's original
/// loop; both new faces take face data from the first incident face
/// counterclockwise and from the second clockwise. Edges that are not
/// two-face manifold edges, or whose shifted chord already exists,
/// leave the mesh unchanged; only the former fail to count as
/// candidates, so a selection with no candidate at all errors in
/// `apply`, matching the reference operator.
fn rotateOne(a: Allocator, m: Mesh, e: Edge, use_ccw: bool, candidates: *usize) !Mesh {
    if (e[0] == e[1] or e[0] >= m.vertices.len or e[1] >= m.vertices.len) return error.InvalidSelection;
    const input = try mesh.validate(a, m);
    const links = try adjacency(a, m);
    const k = key(e[0], e[1]);
    const l = links.get(k) orelse {
        for (input.edges) |ie| if (ie[0] == k[0] and ie[1] == k[1]) return m;
        return error.InvalidSelection;
    };
    const second = l.second orelse return m;
    if (l.extra) return m;
    if (l.first.forward == second.forward) return error.InvalidSelection;
    candidates.* += 1;
    const va = k[0];
    const vb = k[1];
    // Non-edge paths in loop direction: paths[0] runs va..vb, paths[1] vb..va.
    var paths: [2][]u32 = undefined;
    for ([2]u32{ l.first.face, second.face }) |fi| {
        const f = m.faces[fi];
        const at = std.mem.indexOfScalar(u32, f, va).?;
        const from_va = f[(at + 1) % f.len] != vb;
        const start_at = if (from_va) at else std.mem.indexOfScalar(u32, f, vb).?;
        const path = try a.alloc(u32, f.len);
        for (path, 0..) |*slot, t| slot.* = f[(start_at + t) % f.len];
        paths[if (from_va) 0 else 1] = path;
    }
    var cycle: std.ArrayList(u32) = .empty;
    try cycle.appendSlice(a, paths[0]);
    try cycle.appendSlice(a, paths[1][1 .. paths[1].len - 1]);
    const cyc = cycle.items;
    for (cyc, 0..) |x, xi| for (cyc[xi + 1 ..]) |y| {
        if (x == y) return m;
    };
    const ib = paths[0].len - 1;
    const ix: usize = if (use_ccw) 1 else cyc.len - 1;
    const iy: usize = if (use_ccw) ib + 1 else ib - 1;
    const chord = key(cyc[ix], cyc[iy]);
    if (links.contains(chord)) return m;
    for (input.edges) |ie| if (ie[0] == chord[0] and ie[1] == chord[1]) return m;
    const low = @min(ix, iy);
    const high = @max(ix, iy);
    var loop_b: std.ArrayList(u32) = .empty;
    try loop_b.appendSlice(a, cyc[high..]);
    try loop_b.appendSlice(a, cyc[0 .. low + 1]);
    const loops = [2][]u32{ cyc[low .. high + 1], loop_b.items };
    const offsets = try a.alloc(u32, m.faces.len + 1);
    offsets[0] = 0;
    for (m.faces, 0..) |f, i| offsets[i + 1] = offsets[i] + @as(u32, @intCast(f.len));
    var b = Builder{ .a = a, .m = m, .offsets = offsets };
    for (m.vertices, 0..) |p, i| _ = try b.point(p, @intCast(i));
    for (input.edges) |ie| if (!links.contains(ie)) try b.loose.append(a, ie);
    const donor = if (use_ccw) l.first.face else second.face;
    const pair_faces = [2]Face{ m.faces[l.first.face], m.faces[second.face] };
    const pair_bases = [2]u32{ offsets[l.first.face], offsets[second.face] };
    var emitted: usize = 0;
    for (m.faces, 0..) |f, fi| {
        const i: u32 = @intCast(fi);
        if (i != l.first.face and i != second.face) {
            try b.copy(f, i, false);
            continue;
        }
        const loop = loops[emitted];
        emitted += 1;
        const src = try b.face(loop, donor);
        for (src, loop, 0..) |*slot, v, j| {
            slot.* = cornerFromPair(pair_faces, pair_bases, v, loop[(j + 1) % loop.len], loop[(j + loop.len - 1) % loop.len]);
        }
    }
    return b.finish();
}

const CornerUnion = struct {
    parent: []u32,
    fn find(self: *CornerUnion, x: u32) u32 {
        var root = x;
        while (self.parent[root] != root) root = self.parent[root];
        var cur = x;
        while (self.parent[cur] != root) {
            const next = self.parent[cur];
            self.parent[cur] = root;
            cur = next;
        }
        return root;
    }
    fn join(self: *CornerUnion, x: u32, y: u32) void {
        const rx = self.find(x);
        const ry = self.find(y);
        if (rx != ry) self.parent[@max(rx, ry)] = @min(rx, ry);
    }
};

/// Split vertices along the selected edges: at every endpoint of a
/// selected edge, face corners stay joined only across unselected
/// edges, and each resulting sector (plus each loose-edge end, which
/// is always its own sector) receives its own copy of the vertex.
/// A vertex whose sectors total one keeps a single copy, so splitting
/// an edge inside a closed fan can be a no-op. Corner and face data
/// travel with their loops; point data copies to each new vertex.
fn edgeSplit(a: Allocator, m: Mesh, o: Options) !Mesh {
    const input = try mesh.validate(a, m);
    var edge_set: std.AutoHashMapUnmanaged(Edge, void) = .empty;
    for (input.edges) |e| try edge_set.put(a, e, {});
    var wanted: std.AutoHashMapUnmanaged(Edge, void) = .empty;
    const processed = try a.alloc(bool, m.vertices.len);
    @memset(processed, false);
    for (o.edges) |e| {
        if (e[0] == e[1] or e[0] >= m.vertices.len or e[1] >= m.vertices.len) return error.InvalidSelection;
        const k = key(e[0], e[1]);
        if (!edge_set.contains(k)) return error.InvalidSelection;
        if ((try wanted.getOrPut(a, k)).found_existing) return error.InvalidSelection;
        processed[e[0]] = true;
        processed[e[1]] = true;
    }
    const links = try adjacency(a, m);
    var loose: std.ArrayList(Edge) = .empty;
    for (input.edges) |e| if (!links.contains(e)) try loose.append(a, e);
    const offsets = try a.alloc(u32, m.faces.len + 1);
    offsets[0] = 0;
    for (m.faces, 0..) |f, i| offsets[i + 1] = offsets[i] + @as(u32, @intCast(f.len));
    const total_corners = offsets[m.faces.len];
    // Corners grouped per vertex (CSR), in face order.
    const counts = try a.alloc(u32, m.vertices.len);
    @memset(counts, 0);
    for (m.faces) |f| for (f) |v| {
        counts[v] += 1;
    };
    const starts = try a.alloc(u32, m.vertices.len + 1);
    starts[0] = 0;
    for (counts, 0..) |c, i| starts[i + 1] = starts[i] + c;
    const corners_of = try a.alloc(u32, total_corners);
    {
        const cursor = try a.dupe(u32, starts[0..m.vertices.len]);
        for (m.faces, 0..) |f, fi| for (f, 0..) |v, j| {
            corners_of[cursor[v]] = offsets[fi] + @as(u32, @intCast(j));
            cursor[v] += 1;
        };
    }
    // Union corners across every unselected face edge, per endpoint.
    var uf = CornerUnion{ .parent = try a.alloc(u32, total_corners) };
    for (uf.parent, 0..) |*slot, i| slot.* = @intCast(i);
    {
        const End = struct { v: u32, g: u32 };
        var by_edge: std.AutoHashMapUnmanaged(Edge, std.ArrayList(End)) = .empty;
        for (m.faces, 0..) |f, fi| for (f, 0..) |v, j| {
            const g = offsets[fi] + @as(u32, @intCast(j));
            for ([2]Edge{ key(f[(j + f.len - 1) % f.len], v), key(v, f[(j + 1) % f.len]) }) |ek| {
                const entry = try by_edge.getOrPut(a, ek);
                if (!entry.found_existing) entry.value_ptr.* = .empty;
                try entry.value_ptr.append(a, .{ .v = v, .g = g });
            }
        };
        var eit = by_edge.iterator();
        while (eit.next()) |entry| {
            if (wanted.contains(entry.key_ptr.*)) continue;
            const ends = entry.value_ptr.items;
            for (ends) |x| for (ends) |y| {
                if (x.v == y.v) uf.join(x.g, y.g);
            };
        }
    }
    var b = Builder{ .a = a, .m = m, .offsets = offsets };
    const corner_point = try a.alloc(u32, total_corners);
    const single = try a.alloc(u32, m.vertices.len);
    @memset(single, none);
    const loose_point = try a.alloc([2]u32, loose.items.len);
    for (loose_point) |*slot| slot.* = .{ none, none };
    for (m.vertices, 0..) |p, vi| {
        const v: u32 = @intCast(vi);
        const corners = corners_of[starts[vi]..starts[vi + 1]];
        if (!processed[vi]) {
            const out = try b.point(p, v);
            single[vi] = out;
            for (corners) |g| corner_point[g] = out;
            continue;
        }
        var roots: std.ArrayList(u32) = .empty;
        for (corners) |g| {
            const root = uf.find(g);
            if (std.mem.indexOfScalar(u32, roots.items, root) == null) try roots.append(a, root);
        }
        var loose_here: std.ArrayList(usize) = .empty;
        for (loose.items, 0..) |e, li| {
            if (e[0] == v or e[1] == v) try loose_here.append(a, li);
        }
        if (roots.items.len + loose_here.items.len <= 1) {
            const out = try b.point(p, v);
            single[vi] = out;
            for (corners) |g| corner_point[g] = out;
            continue;
        }
        for (roots.items) |root| {
            const out = try b.point(p, v);
            for (corners) |g| if (uf.find(g) == root) {
                corner_point[g] = out;
            };
        }
        for (loose_here.items) |li| {
            const out = try b.point(p, v);
            loose_point[li][if (loose.items[li][0] == v) 0 else 1] = out;
        }
    }
    for (loose.items, 0..) |e, li| {
        var ends: [2]u32 = undefined;
        for (0..2) |side| {
            ends[side] = if (loose_point[li][side] != none) loose_point[li][side] else single[e[side]];
        }
        if (ends[0] != ends[1]) try b.loose.append(a, ends);
    }
    for (m.faces, 0..) |f, fi| {
        const i: u32 = @intCast(fi);
        const out = try a.alloc(u32, f.len);
        for (f, out, 0..) |_, *slot, j| slot.* = corner_point[offsets[i] + @as(u32, @intCast(j))];
        const src = try b.face(out, i);
        for (src, 0..) |*s, j| s.* = offsets[i] + @as(u32, @intCast(j));
    }
    return b.finish();
}

const Region = struct { faces: []u32, verts: []u32, corners: []u32, src: u32 };

/// Merge each connected region of selected faces into its union boundary.
/// Boundary runs chain like dissolve_verts paths; the merged face takes
/// face data from the region's first face. Interior vertices disappear.
const BridgeLoop = struct {
    verts: []u32,
    closed: bool,
    // Per segment: incident face, and the corners at (verts[i], next) in it.
    // Wire segments have no face; their corner slots stay zero.
    seg_face: []?u32,
    seg_c: [][2]u32,
    pos: std.AutoHashMapUnmanaged(u32, u32),

    fn segs(self: BridgeLoop) usize {
        return if (self.closed) self.verts.len else self.verts.len - 1;
    }
    fn next(self: BridgeLoop, i: usize) usize {
        return if (self.closed) (i + 1) % self.verts.len else i + 1;
    }
    // Segment between adjacent loop vertices u-v: face and corners at (u, v).
    fn segment(self: BridgeLoop, u: u32, v: u32) ?struct { face: u32, c: [2]u32 } {
        const iu = self.pos.get(u).?;
        const iv = self.pos.get(v).?;
        if (self.next(iu) == iv) return if (self.seg_face[iu]) |f| .{ .face = f, .c = self.seg_c[iu] } else null;
        return if (self.seg_face[iv]) |f| .{ .face = f, .c = .{ self.seg_c[iv][1], self.seg_c[iv][0] } } else null;
    }
};

// Walk loop-class edges from a directed seed. Every visited vertex must
// have at most two loop-class edges, so components are paths or cycles.
fn walkLoopClass(a: Allocator, starts: []const u32, flat: []const Edge, cap: usize, start: u32, second: u32, seed: Edge) !struct { verts: []u32, closed: bool } {
    const step = struct {
        fn other(starts_: []const u32, flat_: []const Edge, cur: u32, prev: Edge) !?Edge {
            var found: ?Edge = null;
            for (flat_[starts_[cur]..starts_[cur + 1]]) |e| {
                if (e[0] == prev[0] and e[1] == prev[1]) continue;
                if (found != null) return error.InvalidSelection;
                found = e;
            }
            return found;
        }
    }.other;
    var verts: std.ArrayList(u32) = .empty;
    try verts.append(a, start);
    var cur = second;
    var prev = seed;
    var closed = false;
    while (true) {
        if (cur == start) {
            closed = true;
            break;
        }
        try verts.append(a, cur);
        if (verts.items.len > cap) return error.InvalidSelection;
        const e = (try step(starts, flat, cur, prev)) orelse break;
        prev = e;
        cur = if (e[0] == cur) e[1] else e[0];
    }
    if (!closed) {
        var back: std.ArrayList(u32) = .empty;
        var at = start;
        var prev_back = seed;
        while (try step(starts, flat, at, prev_back)) |e| {
            prev_back = e;
            at = if (e[0] == at) e[1] else e[0];
            try back.append(a, at);
            if (back.items.len > cap) return error.InvalidSelection;
        }
        var full: std.ArrayList(u32) = .empty;
        var i = back.items.len;
        while (i > 0) {
            i -= 1;
            try full.append(a, back.items[i]);
        }
        try full.appendSlice(a, verts.items);
        return .{ .verts = full.items, .closed = false };
    }
    return .{ .verts = verts.items, .closed = true };
}

fn deriveLoop(a: Allocator, m: Mesh, links: Links, offsets: []const u32, starts: []const u32, flat: []const Edge, cap: usize, seed: Edge) !BridgeLoop {
    const k = key(seed[0], seed[1]);
    var start: u32 = undefined;
    var second: u32 = undefined;
    if (links.get(k)) |l| {
        const f = m.faces[l.first.face];
        start = f[l.first.at];
        second = f[(l.first.at + 1) % f.len];
    } else {
        start = seed[0];
        second = seed[1];
    }
    const walked = try walkLoopClass(a, starts, flat, cap, start, second, k);
    var loop = BridgeLoop{
        .verts = walked.verts,
        .closed = walked.closed,
        .seg_face = try a.alloc(?u32, if (walked.closed) walked.verts.len else walked.verts.len - 1),
        .seg_c = try a.alloc([2]u32, if (walked.closed) walked.verts.len else walked.verts.len - 1),
        .pos = .empty,
    };
    for (loop.verts, 0..) |v, i| try loop.pos.put(a, v, @intCast(i));
    for (0..loop.segs()) |i| {
        loop.seg_face[i] = null;
        loop.seg_c[i] = .{ 0, 0 };
        const u = loop.verts[i];
        const v = loop.verts[loop.next(i)];
        const l = links.get(key(u, v)) orelse continue;
        const f = m.faces[l.first.face];
        const at_next = (l.first.at + 1) % f.len;
        loop.seg_face[i] = l.first.face;
        loop.seg_c[i] = if (f[l.first.at] == u)
            .{ offsets[l.first.face] + l.first.at, offsets[l.first.face] + @as(u32, @intCast(at_next)) }
        else
            .{ offsets[l.first.face] + @as(u32, @intCast(at_next)), offsets[l.first.face] + l.first.at };
    }
    return loop;
}

fn loopCentroid(vertices: []const Vec, ids: []const u32) Vec {
    var c: Vec = @splat(0);
    for (ids) |v| for (0..3) |k| {
        c[k] += vertices[v][k] / @as(f64, @floatFromInt(ids.len));
    };
    return c;
}

fn loopNormal(vertices: []const Vec, ids: []const u32) Vec {
    var result: Vec = @splat(0);
    for (ids, 0..) |v, i| {
        const cr = cross(vertices[v], vertices[ids[(i + 1) % ids.len]]);
        for (0..3) |k| result[k] += cr[k];
    }
    return result;
}

// A closed walk anchored at its first vertex, optionally traversed back.
fn canonicalWalk(a: Allocator, ids: []const u32, flip: bool) ![]u32 {
    const out = try a.alloc(u32, ids.len);
    for (out, 0..) |*slot, i| slot.* = ids[if (flip and i != 0) ids.len - i else i];
    return out;
}

/// Bridge two equal-length edge loops (boundary or wire, closed or open
/// paths) with quads, following the probed Blender rules. For closed
/// loops each walk is first flipped so its Newell normal faces the other
/// loop's centroid; partners then walk A forward and B backward at the
/// rotation minimizing total squared spoke length (ties go to the
/// rotation putting B's start vertex nearest its partner). Quad winding
/// flips only when neither walk needed
/// flipping. A nonzero twist_offset t rotates the pairing by t + 1
/// further steps (t = -1 is a no-op), as observed. Open paths instead
/// pair in whichever end-to-end orientation is nearer, with fixed quad
/// winding. Corner and face data come from the face incident to each
/// loop segment, loop A's side preferred; corners on a wire side copy
/// corner 0, as fill_holes does. Unequal loop lengths, interior or
/// branching loops and loop-count interpolation are out of scope
/// (error.InvalidSelection), as is twist on open paths.
fn bridgeLoops(a: Allocator, m: Mesh, o: Options) !Mesh {
    const input = try mesh.validate(a, m);
    if (m.faces.len == 0) {
        if (m.uvs != null) return error.UnsupportedLayers;
        if (m.attributes) |attrs| for (attrs) |attr| {
            if (attr.domain != .point) return error.UnsupportedLayers;
        };
    }
    var edge_set: std.AutoHashMapUnmanaged(Edge, void) = .empty;
    for (input.edges) |e| try edge_set.put(a, e, {});
    const links = try adjacency(a, m);
    for (o.edges) |e| {
        if (e[0] == e[1] or e[0] >= m.vertices.len or e[1] >= m.vertices.len) return error.InvalidSelection;
        const k = key(e[0], e[1]);
        if (links.get(k)) |l| {
            if (l.second != null or l.extra) return error.InvalidSelection;
        } else if (!edge_set.contains(k)) return error.InvalidSelection;
    }
    if (key(o.edges[0][0], o.edges[0][1])[0] == key(o.edges[1][0], o.edges[1][1])[0] and
        key(o.edges[0][0], o.edges[0][1])[1] == key(o.edges[1][0], o.edges[1][1])[1]) return error.InvalidSelection;
    // Loop-class edges: single-face boundary edges plus loose wire edges.
    var loop_edges: std.ArrayList(Edge) = .empty;
    var lit = links.iterator();
    while (lit.next()) |entry| {
        if (entry.value_ptr.second == null and !entry.value_ptr.extra) try loop_edges.append(a, entry.key_ptr.*);
    }
    var loose: std.ArrayList(Edge) = .empty;
    for (input.edges) |e| if (!links.contains(e)) {
        try loose.append(a, e);
        try loop_edges.append(a, e);
    };
    const counts = try a.alloc(u32, m.vertices.len);
    @memset(counts, 0);
    for (loop_edges.items) |e| for (e) |v| {
        counts[v] += 1;
    };
    const starts = try a.alloc(u32, m.vertices.len + 1);
    starts[0] = 0;
    for (counts, 0..) |c, i| starts[i + 1] = starts[i] + c;
    const flat = try a.alloc(Edge, starts[m.vertices.len]);
    {
        const cursor = try a.dupe(u32, starts[0..m.vertices.len]);
        for (loop_edges.items) |e| for (e) |v| {
            flat[cursor[v]] = e;
            cursor[v] += 1;
        };
    }
    const offsets = try a.alloc(u32, m.faces.len + 1);
    offsets[0] = 0;
    for (m.faces, 0..) |f, i| offsets[i + 1] = offsets[i] + @as(u32, @intCast(f.len));
    const cap = loop_edges.items.len + 1;
    const loop_a = try deriveLoop(a, m, links, offsets, starts, flat, cap, o.edges[0]);
    const loop_b = try deriveLoop(a, m, links, offsets, starts, flat, cap, o.edges[1]);
    if (loop_a.closed != loop_b.closed or loop_a.verts.len != loop_b.verts.len) return error.InvalidSelection;
    {
        const in_a = try a.alloc(bool, m.vertices.len);
        @memset(in_a, false);
        for (loop_a.verts) |v| in_a[v] = true;
        for (loop_b.verts) |v| if (in_a[v]) return error.InvalidSelection;
    }
    const n = loop_a.verts.len;
    const closed = loop_a.closed;
    if (!closed and o.twist_offset != 0) return error.InvalidSelection;
    // aw is loop A's walk in pairing order; paired[i] partners aw[i].
    const aw = try a.alloc(u32, n);
    const paired = try a.alloc(u32, n);
    var flip_pattern = false;
    if (closed) {
        const axis = sub(loopCentroid(m.vertices, loop_b.verts), loopCentroid(m.vertices, loop_a.verts));
        const flip_a = dot(loopNormal(m.vertices, loop_a.verts), axis) < 0;
        const flip_b = dot(loopNormal(m.vertices, loop_b.verts), axis) > 0;
        flip_pattern = !flip_a and !flip_b;
        @memcpy(aw, try canonicalWalk(a, loop_a.verts, flip_a));
        const bw = try canonicalWalk(a, loop_b.verts, flip_b);
        var best_r: usize = 0;
        var best_cost: f64 = std.math.inf(f64);
        var best_anchor: f64 = std.math.inf(f64);
        for (0..n) |r| {
            var cost: f64 = 0;
            for (0..n) |i| {
                const d = sub(m.vertices[aw[i]], m.vertices[bw[(r + n - i) % n]]);
                cost += dot(d, d);
            }
            // Ties go to the rotation putting bw[0] nearest its partner.
            const anchor_d = sub(m.vertices[aw[r]], m.vertices[bw[0]]);
            const anchor = dot(anchor_d, anchor_d);
            if (cost < best_cost or (cost == best_cost and anchor < best_anchor)) {
                best_cost = cost;
                best_anchor = anchor;
                best_r = r;
            }
        }
        var r: i64 = @intCast(best_r);
        if (o.twist_offset != 0) r -= @as(i64, o.twist_offset) + 1;
        const rr: usize = @intCast(@mod(r, @as(i64, @intCast(n))));
        for (0..n) |i| paired[i] = bw[(rr + n - i) % n];
    } else {
        @memcpy(aw, loop_a.verts);
        var best_cost: f64 = std.math.inf(f64);
        for ([2]bool{ false, true }) |is_rev| {
            var cost: f64 = 0;
            for (0..n) |i| {
                const d = sub(m.vertices[aw[i]], m.vertices[loop_b.verts[if (is_rev) n - 1 - i else i]]);
                cost += dot(d, d);
            }
            if (cost < best_cost) {
                best_cost = cost;
                for (0..n) |i| paired[i] = loop_b.verts[if (is_rev) n - 1 - i else i];
            }
        }
    }
    var b = Builder{ .a = a, .m = m, .offsets = offsets };
    for (m.vertices, 0..) |p, i| _ = try b.point(p, @intCast(i));
    var bridged: std.AutoHashMapUnmanaged(Edge, void) = .empty;
    for ([2]BridgeLoop{ loop_a, loop_b }) |loop| for (0..loop.segs()) |i| {
        try bridged.put(a, key(loop.verts[i], loop.verts[loop.next(i)]), {});
    };
    for (loose.items) |e| if (!bridged.contains(key(e[0], e[1]))) try b.loose.append(a, e);
    for (m.faces, 0..) |f, i| try b.copy(f, @intCast(i), false);
    for (0..(if (closed) n else n - 1)) |i| {
        const j = if (closed) (i + 1) % n else i + 1;
        const a0 = aw[i];
        const a1 = aw[j];
        const p0 = paired[i];
        const p1 = paired[j];
        const aseg = loop_a.segment(a0, a1);
        const bseg = loop_b.segment(p0, p1);
        const donor: u32 = if (aseg) |s| s.face else if (bseg) |s| s.face else 0;
        const quad: [4]u32 = if (flip_pattern) .{ p0, p1, a1, a0 } else .{ p1, p0, a0, a1 };
        const src = try b.face(try a.dupe(u32, &quad), donor);
        const ac: [2]u32 = if (aseg) |s| s.c else .{ 0, 0 };
        const bc: [2]u32 = if (bseg) |s| s.c else .{ 0, 0 };
        if (flip_pattern) {
            src[0] = bc[0];
            src[1] = bc[1];
            src[2] = ac[1];
            src[3] = ac[0];
        } else {
            src[0] = bc[1];
            src[1] = bc[0];
            src[2] = ac[0];
            src[3] = ac[1];
        }
    }
    return b.finish();
}

/// Create one face per selected edge component, as probed. Components
/// are simple cycles or open paths of at least two edges (branching is
/// rejected; single edges are ignored; a component whose cycle already
/// is a face is skipped, and creating nothing fails). Each component is
/// seeded by its first listed edge: the walk starts at that edge's first
/// vertex as created (face-traversal first for face edges, lower index
/// for wire edges) and leaves via the other selected edge there, or via
/// the seed edge itself at a path endpoint; the face follows walk order.
/// Face data comes from the seed edge's incident face; each corner copies
/// the loop at its vertex in the face of its outgoing segment, except
/// the last, which uses its incoming segment (falling back to the other
/// segment when one has no face). With UVs or face/corner layers present,
/// every donor must resolve, so a layer-carrying mesh cannot cap a pure
/// wire loop (Blender zero-fills those; unsupported here). Vertices-only
/// creation is not implemented.
fn faceAdd(a: Allocator, m: Mesh, o: Options) !Mesh {
    const input = try mesh.validate(a, m);
    const links = try adjacency(a, m);
    var edge_set: std.AutoHashMapUnmanaged(Edge, void) = .empty;
    for (input.edges) |e| try edge_set.put(a, e, {});
    var selected: std.AutoHashMapUnmanaged(Edge, void) = .empty;
    const degree = try a.alloc(u32, m.vertices.len);
    @memset(degree, 0);
    const neighbors = try a.alloc([2]u32, m.vertices.len);
    for (neighbors) |*slot| slot.* = .{ none, none };
    for (o.edges) |e| {
        if (e[0] == e[1] or e[0] >= m.vertices.len or e[1] >= m.vertices.len) return error.InvalidSelection;
        const k = key(e[0], e[1]);
        if (!edge_set.contains(k)) return error.InvalidSelection;
        if ((try selected.getOrPut(a, k)).found_existing) return error.InvalidSelection;
        if (degree[e[0]] == 2 or degree[e[1]] == 2) return error.InvalidSelection;
        neighbors[e[0]][degree[e[0]]] = e[1];
        neighbors[e[1]][degree[e[1]]] = e[0];
        degree[e[0]] += 1;
        degree[e[1]] += 1;
    }
    const offsets = try a.alloc(u32, m.faces.len + 1);
    offsets[0] = 0;
    for (m.faces, 0..) |f, i| offsets[i + 1] = offsets[i] + @as(u32, @intCast(f.len));
    const segFace = struct {
        fn get(links_: Links, x: u32, y: u32) ?u32 {
            const l = links_.get(key(x, y)) orelse return null;
            return l.first.face;
        }
        fn corner(m_: Mesh, offsets_: []const u32, face: u32, v: u32) u32 {
            for (m_.faces[face], 0..) |w, j| {
                if (w == v) return offsets_[face] + @as(u32, @intCast(j));
            }
            unreachable;
        }
    };
    const NewFace = struct { verts: []u32, donor: u32, corners: []u32 };
    var new_faces: std.ArrayList(NewFace) = .empty;
    var used: std.AutoHashMapUnmanaged(Edge, void) = .empty;
    var visited: std.AutoHashMapUnmanaged(Edge, void) = .empty;
    const has_layers = m.uvs != null or blk: {
        if (m.attributes) |attrs| for (attrs) |attr| {
            if (attr.domain != .point) break :blk true;
        };
        break :blk false;
    };
    var walk: std.ArrayList(u32) = .empty;
    for (o.edges) |seed_written| {
        const seed = key(seed_written[0], seed_written[1]);
        if (visited.contains(seed)) continue;
        // Collect the component as an ordered cycle or path.
        walk.clearRetainingCapacity();
        try walk.append(a, seed[0]);
        try walk.append(a, seed[1]);
        try visited.put(a, seed, {});
        var comp_edges: std.ArrayList(Edge) = .empty;
        try comp_edges.append(a, seed);
        var closed = false;
        {
            var prev = seed[0];
            var cur = seed[1];
            while (true) {
                var nxt: ?u32 = null;
                for (neighbors[cur]) |other| {
                    if (other != none and other != prev and !visited.contains(key(cur, other))) nxt = other;
                }
                const step = nxt orelse break;
                try visited.put(a, key(cur, step), {});
                try comp_edges.append(a, key(cur, step));
                if (step == seed[0]) {
                    closed = true;
                    break;
                }
                try walk.append(a, step);
                prev = cur;
                cur = step;
            }
        }
        if (!closed) {
            // Extend backward from seed[0]; collected verts prepend later.
            var head: std.ArrayList(u32) = .empty;
            var prev = seed[1];
            var cur = seed[0];
            while (true) {
                var nxt: ?u32 = null;
                for (neighbors[cur]) |other| {
                    if (other != none and other != prev and !visited.contains(key(cur, other))) nxt = other;
                }
                const step = nxt orelse break;
                try visited.put(a, key(cur, step), {});
                try comp_edges.append(a, key(cur, step));
                try head.append(a, step);
                prev = cur;
                cur = step;
            }
            std.mem.reverse(u32, head.items);
            var merged: std.ArrayList(u32) = .empty;
            try merged.appendSlice(a, head.items);
            try merged.appendSlice(a, walk.items);
            walk = merged;
        }
        if (comp_edges.items.len < 2) continue;
        // Skip a cycle that already is a face (either winding).
        if (closed) {
            var exists = false;
            for (m.faces) |f| {
                if (f.len != walk.items.len) continue;
                const pos = std.mem.indexOfScalar(u32, f, walk.items[0]) orelse continue;
                var same = true;
                var flip = true;
                for (walk.items, 0..) |v, i| {
                    if (f[(pos + i) % f.len] != v) same = false;
                    if (f[(pos + f.len - i) % f.len] != v) flip = false;
                }
                if (same or flip) {
                    exists = true;
                    break;
                }
            }
            if (exists) continue;
        }
        // Orient: start at the seed's first-created vertex, second step
        // via the non-seed edge when the start has one.
        const start: u32 = if (links.get(seed)) |l| m.faces[l.first.face][l.first.at] else seed[0];
        const seed_other: u32 = if (seed[0] == start) seed[1] else seed[0];
        const start_idx = std.mem.indexOfScalar(u32, walk.items, start).?;
        const n = walk.items.len;
        const cyc = struct {
            fn at(items: []const u32, i: usize) u32 {
                return items[i % items.len];
            }
        };
        const fwd_next = cyc.at(walk.items, start_idx + 1);
        const bwd_next = walk.items[(start_idx + n - 1) % n];
        const want_second: u32 = if (degree[start] == 2)
            (if (fwd_next == seed_other) bwd_next else fwd_next)
        else
            seed_other;
        const face_verts = try a.alloc(u32, n);
        if (fwd_next == want_second) {
            for (0..n) |i| face_verts[i] = cyc.at(walk.items, start_idx + i);
        } else {
            for (0..n) |i| face_verts[i] = walk.items[(start_idx + n - i) % n];
        }
        // Donors.
        var donor: ?u32 = segFace.get(links, seed[0], seed[1]);
        if (donor == null) {
            for (0..n) |i| {
                if (segFace.get(links, face_verts[i], face_verts[(i + 1) % n])) |f| {
                    donor = f;
                    break;
                }
            }
        }
        const corners = try a.alloc(u32, n);
        for (0..n) |i| {
            const v = face_verts[i];
            const out_f = segFace.get(links, v, face_verts[(i + 1) % n]);
            const in_f = segFace.get(links, face_verts[(i + n - 1) % n], v);
            const f = (if (i + 1 < n) out_f orelse in_f else in_f orelse out_f) orelse {
                if (has_layers) return error.UnsupportedLayers;
                corners[i] = 0;
                continue;
            };
            corners[i] = segFace.corner(m, offsets, f, v);
        }
        if (has_layers and donor == null) return error.UnsupportedLayers;
        try new_faces.append(a, .{ .verts = face_verts, .donor = donor orelse 0, .corners = corners });
        for (comp_edges.items) |k| try used.put(a, k, {});
    }
    if (new_faces.items.len == 0) return error.InvalidSelection;
    var b = Builder{ .a = a, .m = m, .offsets = offsets };
    for (m.vertices, 0..) |p, i| _ = try b.point(p, @intCast(i));
    for (input.edges) |e| {
        if (!links.contains(e) and !used.contains(key(e[0], e[1]))) try b.loose.append(a, e);
    }
    for (m.faces, 0..) |f, i| try b.copy(f, @intCast(i), false);
    for (new_faces.items) |nf| {
        const src = try b.face(nf.verts, nf.donor);
        @memcpy(src, nf.corners);
    }
    return b.finish();
}

fn dissolveFaces(a: Allocator, m: Mesh, selected: []const bool, angle_limit: ?f64) !Mesh {
    const links = try adjacency(a, m);
    const offsets = try a.alloc(u32, m.faces.len + 1);
    offsets[0] = 0;
    for (m.faces, 0..) |f, i| offsets[i + 1] = offsets[i] + @as(u32, @intCast(f.len));
    const region_of = try a.alloc(i64, m.faces.len);
    @memset(region_of, -1);
    var regions: std.ArrayList(Region) = .empty;
    for (m.faces, 0..) |_, start| {
        if (!selected[start] or region_of[start] >= 0) continue;
        const rid: i64 = @intCast(regions.items.len);
        var members: std.ArrayList(u32) = .empty;
        var queue: std.ArrayList(u32) = .empty;
        region_of[start] = rid;
        try queue.append(a, @intCast(start));
        var cursor: usize = 0;
        while (cursor < queue.items.len) : (cursor += 1) {
            const fi = queue.items[cursor];
            try members.append(a, fi);
            const f = m.faces[fi];
            var prev = f[f.len - 1];
            for (f) |x| {
                const l = links.get(key(prev, x)).?;
                if (l.second) |other| {
                    const nf = if (other.face == fi) l.first.face else other.face;
                    const flat = if (angle_limit) |limit| blk: {
                        const na = mesh.normal(m.vertices, m.faces[fi]);
                        const nb = mesh.normal(m.vertices, m.faces[nf]);
                        const d = na[0] * nb[0] + na[1] * nb[1] + na[2] * nb[2];
                        break :blk d > -1.000001 and std.math.acos(std.math.clamp(d, -1, 1)) <= limit + 1e-12;
                    } else true;
                    if (selected[nf] and flat and region_of[nf] < 0) {
                        region_of[nf] = rid;
                        try queue.append(a, nf);
                    }
                }
                prev = x;
            }
        }
        std.mem.sort(u32, members.items, {}, std.sort.asc(u32));
        const Path = struct { verts: []u32, corners: []u32 };
        var paths: std.ArrayList(Path) = .empty;
        for (members.items) |fi| {
            const f = m.faces[fi];
            var boundary: std.ArrayList(bool) = .empty;
            for (f, 0..) |x, j| {
                const y = f[(j + 1) % f.len];
                const l = links.get(key(x, y)).?;
                var internal = false;
                if (l.second) |other| {
                    const nf = if (other.face == fi) l.first.face else other.face;
                    internal = region_of[nf] == rid;
                }
                try boundary.append(a, !internal);
            }
            if (std.mem.allEqual(bool, boundary.items, true)) {
                const corners = try a.alloc(u32, f.len);
                for (corners, 0..) |*c, j| c.* = offsets[fi] + @as(u32, @intCast(j));
                try paths.append(a, .{ .verts = try a.dupe(u32, f), .corners = corners });
                continue;
            }
            // Rotate to a non-boundary edge so runs never wrap.
            var rot: usize = 0;
            while (boundary.items[rot]) rot += 1;
            var k: usize = 1;
            while (k < f.len) {
                const j = (rot + k) % f.len;
                if (!boundary.items[j]) {
                    k += 1;
                    continue;
                }
                var verts: std.ArrayList(u32) = .empty;
                var corners: std.ArrayList(u32) = .empty;
                while (k < f.len and boundary.items[(rot + k) % f.len]) {
                    const jj = (rot + k) % f.len;
                    try verts.append(a, f[jj]);
                    try corners.append(a, offsets[fi] + @as(u32, @intCast(jj)));
                    k += 1;
                }
                const last = (rot + k) % f.len;
                try verts.append(a, f[last]);
                try corners.append(a, offsets[fi] + @as(u32, @intCast(last)));
                try paths.append(a, .{ .verts = verts.items, .corners = corners.items });
            }
        }
        if (paths.items.len == 0) return error.UnsupportedDissolveFaces;
        var merged_verts: std.ArrayList(u32) = .empty;
        var merged_corners: std.ArrayList(u32) = .empty;
        if (paths.items.len == 1 and paths.items[0].verts.len == m.faces[members.items[0]].len and members.items.len == 1) {
            try merged_verts.appendSlice(a, paths.items[0].verts);
            try merged_corners.appendSlice(a, paths.items[0].corners);
        } else {
            const used = try a.alloc(bool, paths.items.len);
            @memset(used, false);
            used[0] = true;
            try merged_verts.appendSlice(a, paths.items[0].verts);
            try merged_corners.appendSlice(a, paths.items[0].corners);
            var chained: usize = 1;
            while (chained < paths.items.len) {
                const tail = merged_verts.items[merged_verts.items.len - 1];
                const head = merged_verts.items[0];
                var advanced = false;
                for (paths.items, 0..) |path, pi| {
                    if (used[pi]) continue;
                    if (path.verts[0] == tail) {
                        merged_corners.items[merged_corners.items.len - 1] = path.corners[0];
                        try merged_verts.appendSlice(a, path.verts[1..]);
                        try merged_corners.appendSlice(a, path.corners[1..]);
                    } else if (path.verts[path.verts.len - 1] == head) {
                        try merged_verts.insertSlice(a, 0, path.verts[0 .. path.verts.len - 1]);
                        try merged_corners.insertSlice(a, 0, path.corners[0 .. path.corners.len - 1]);
                    } else continue;
                    used[pi] = true;
                    chained += 1;
                    advanced = true;
                    break;
                }
                if (!advanced) return error.UnsupportedDissolveFaces;
            }
            if (merged_verts.items.len > 1 and merged_verts.items[merged_verts.items.len - 1] == merged_verts.items[0]) {
                _ = merged_verts.pop();
                _ = merged_corners.pop();
            }
        }
        if (merged_verts.items.len < 3) return error.UnsupportedDissolveFaces;
        for (merged_verts.items, 0..) |x, xi| for (merged_verts.items[xi + 1 ..]) |y| {
            if (x == y) return error.UnsupportedDissolveFaces;
        };
        try checkPolygon(a, m.vertices, merged_verts.items);
        try regions.append(a, .{ .faces = members.items, .verts = merged_verts.items, .corners = merged_corners.items, .src = members.items[0] });
    }
    var b = Builder{ .a = a, .m = m, .offsets = offsets };
    const input = try mesh.validate(a, m);
    const keep = try a.alloc(bool, m.vertices.len);
    @memset(keep, false);
    for (m.faces, selected) |f, is_sel| if (!is_sel) {
        for (f) |v| keep[v] = true;
    };
    for (regions.items) |region| for (region.verts) |v| {
        keep[v] = true;
    };
    for (input.edges) |e| if (!links.contains(e)) {
        keep[e[0]] = true;
        keep[e[1]] = true;
    };
    const remap = try a.alloc(u32, m.vertices.len);
    @memset(remap, none);
    for (m.vertices, keep, 0..) |p, kept, i| if (kept) {
        remap[i] = try b.point(p, @intCast(i));
    };
    for (input.edges) |e| if (!links.contains(e)) {
        try b.loose.append(a, .{ remap[e[0]], remap[e[1]] });
    };
    for (m.faces, 0..) |f, fi| {
        const i: u32 = @intCast(fi);
        if (!selected[fi]) {
            const out = try a.alloc(u32, f.len);
            for (f, out) |old, *new| new.* = remap[old];
            const src = try b.face(out, i);
            for (src, 0..) |*s, j| s.* = offsets[i] + @as(u32, @intCast(j));
            continue;
        }
        const region = regions.items[@intCast(region_of[fi])];
        if (region.faces[0] != i) continue;
        const out = try a.alloc(u32, region.verts.len);
        for (region.verts, out) |old, *new| new.* = remap[old];
        const src = try b.face(out, region.src);
        @memcpy(src, region.corners);
    }
    return b.finish();
}

/// Limited dissolve: merge near-coplanar selected regions, then remove
/// boundary vertices whose turn is within the limit of straight.
fn dissolveLimited(a: Allocator, m: Mesh, selected: []const bool, limit: f64) !Mesh {
    var current = try dissolveFaces(a, m, selected, limit);
    while (true) {
        const input = try mesh.validate(a, current);
        const links = try adjacency(a, current);
        var target: ?u32 = null;
        vertex: for (current.vertices, 0..) |p, vi| {
            const v: u32 = @intCast(vi);
            var neighbors: [2]u32 = undefined;
            var neighbor_count: usize = 0;
            var incident: usize = 0;
            for (input.edges) |e| {
                if (!links.contains(e)) {
                    if (e[0] == v or e[1] == v) continue :vertex;
                    continue;
                }
                const other = if (e[0] == v) e[1] else if (e[1] == v) e[0] else continue;
                neighbor_count += 1;
                if (neighbor_count <= 2) neighbors[neighbor_count - 1] = other;
            }
            if (neighbor_count != 2) continue;
            for (current.faces) |f| if (std.mem.indexOfScalar(u32, f, v) != null) {
                incident += 1;
            };
            if (incident == 0) continue;
            const before = current.vertices[neighbors[0]];
            const after = current.vertices[neighbors[1]];
            var d1: Vec = .{ p[0] - before[0], p[1] - before[1], p[2] - before[2] };
            var d2: Vec = .{ after[0] - p[0], after[1] - p[1], after[2] - p[2] };
            const l1 = @sqrt(d1[0] * d1[0] + d1[1] * d1[1] + d1[2] * d1[2]);
            const l2 = @sqrt(d2[0] * d2[0] + d2[1] * d2[1] + d2[2] * d2[2]);
            if (l1 == 0 or l2 == 0) continue;
            for (0..3) |j| {
                d1[j] /= l1;
                d2[j] /= l2;
            }
            const deviation = std.math.acos(std.math.clamp(d1[0] * d2[0] + d1[1] * d2[1] + d1[2] * d2[2], -1, 1));
            if (deviation <= limit + 1e-12) {
                target = v;
                break;
            }
        }
        const v = target orelse return current;
        current = try dissolveOne(a, current, v);
    }
}

/// Laplacian smoothing over all validated edges (face boundaries and loose
/// edges alike). Each pass is simultaneous: chosen vertices move toward the
/// mean of their edge neighbors by `factor`, per enabled axis. Neighbors
/// count whether chosen or not; unchosen and isolated vertices stay put.
/// Point and corner layers stay attached to their vertices.
fn smoothVerts(a: Allocator, m: Mesh, edges: []const Edge, o: Options) !Mesh {
    const chosen = try a.alloc(bool, m.vertices.len);
    @memset(chosen, o.vertices.len == 0);
    for (o.vertices) |v| chosen[v] = true;
    const sums = try a.alloc(Vec, m.vertices.len);
    const counts = try a.alloc(u32, m.vertices.len);
    var current = try a.dupe(Vec, m.vertices);
    var next = try a.alloc(Vec, m.vertices.len);
    var pass: u32 = 0;
    while (pass < o.repeat) : (pass += 1) {
        for (sums) |*s| s.* = .{ 0, 0, 0 };
        @memset(counts, 0);
        for (edges) |e| {
            for (0..3) |j| {
                sums[e[0]][j] += current[e[1]][j];
                sums[e[1]][j] += current[e[0]][j];
            }
            counts[e[0]] += 1;
            counts[e[1]] += 1;
        }
        @memcpy(next, current);
        for (next, sums, counts, chosen, 0..) |*p, s, n, on, i| {
            if (!on or n == 0) continue;
            const denom: f64 = @floatFromInt(n);
            for (0..3) |j| if (o.axes[j]) {
                p[j] = current[i][j] + o.factor.? * (s[j] / denom - current[i][j]);
            };
        }
        const swap = current;
        current = next;
        next = swap;
    }
    for (current) |p| for (p) |x| if (!std.math.isFinite(x)) return error.InvalidVertex;
    var out = m;
    out.vertices = current;
    return out;
}

fn incircle2(a: [2]f64, b: [2]f64, c: [2]f64, d: [2]f64) f64 {
    const ad = [2]f64{ a[0] - d[0], a[1] - d[1] };
    const bd = [2]f64{ b[0] - d[0], b[1] - d[1] };
    const cd = [2]f64{ c[0] - d[0], c[1] - d[1] };
    const det = struct {
        fn of(p: [2]f64, q: [2]f64) f64 {
            return p[0] * q[1] - q[0] * p[1];
        }
    }.of;
    return (ad[0] * ad[0] + ad[1] * ad[1]) * det(bd, cd) -
        (bd[0] * bd[0] + bd[1] * bd[1]) * det(ad, cd) +
        (cd[0] * cd[0] + cd[1] * cd[1]) * det(ad, bd);
}

const Tri = struct { verts: [3]u32, corners: [3]u32, src: u32 };

fn cornerFor(tris: [2]Tri, v: u32, outgoing: u32, incoming: u32) u32 {
    for (tris) |tri| for (tri.verts, tri.corners, 0..) |tv, tc, j| {
        if (tv == v and tri.verts[(j + 1) % 3] == outgoing) return tc;
    };
    for (tris) |tri| for (tri.verts, tri.corners, 0..) |tv, tc, j| {
        if (tv == v and tri.verts[(j + 2) % 3] == incoming) return tc;
    };
    unreachable;
}

/// Delaunay flips on the selected triangles. New corners follow the
/// outgoing edge's original loop; face data follows the later face.
fn beautify(b: *Builder, m: Mesh, selected: []const bool) !void {
    var tris: std.ArrayList(?Tri) = .empty;
    for (m.faces, selected, 0..) |f, is_sel, fi| {
        if (!is_sel) {
            try tris.append(b.a, null);
            continue;
        }
        if (f.len != 3) return error.InvalidSelection;
        var corners: [3]u32 = undefined;
        for (&corners, 0..) |*c, j| c.* = b.offsets[fi] + @as(u32, @intCast(j));
        try tris.append(b.a, .{ .verts = .{ f[0], f[1], f[2] }, .corners = corners, .src = @intCast(fi) });
    }
    var flips: usize = 0;
    while (flips <= 100_000) : (flips += 1) {
        var flipped = false;
        scan: for (tris.items, 0..) |maybe_a, ai| {
            const ta = maybe_a orelse continue;
            for (tris.items[ai + 1 ..], ai + 1..) |maybe_b, bi| {
                const tb = maybe_b orelse continue;
                var shared: [2]u32 = undefined;
                var nshared: usize = 0;
                var opp_a: u32 = 0;
                var opp_b: u32 = 0;
                for (ta.verts) |v| {
                    if (std.mem.indexOfScalar(u32, &tb.verts, v)) |_| {
                        if (nshared < 2) shared[nshared] = v;
                        nshared += 1;
                    } else opp_a = v;
                }
                if (nshared != 2) continue;
                for (tb.verts) |v| if (std.mem.indexOfScalar(u32, &ta.verts, v) == null) {
                    opp_b = v;
                };
                // Directed shared edges must oppose (consistent winding).
                // Take x->y as triangle A's direction along the shared edge.
                var x = shared[0];
                var y = shared[1];
                const a_dir = std.mem.indexOfScalar(u32, &ta.verts, x).?;
                if (ta.verts[(a_dir + 1) % 3] != y) {
                    std.mem.swap(u32, &x, &y);
                    const a_dir2 = std.mem.indexOfScalar(u32, &ta.verts, x).?;
                    if (ta.verts[(a_dir2 + 1) % 3] != y) continue;
                }
                const b_dir = std.mem.indexOfScalar(u32, &tb.verts, y).?;
                if (tb.verts[(b_dir + 1) % 3] != x) continue;
                const cycle = [4]u32{ x, opp_b, y, opp_a };
                var n: Vec = @splat(0);
                for (cycle, 0..) |v, ci| {
                    const cur = m.vertices[v];
                    const nxt = m.vertices[cycle[(ci + 1) % 4]];
                    n[0] += (cur[1] - nxt[1]) * (cur[2] + nxt[2]);
                    n[1] += (cur[2] - nxt[2]) * (cur[0] + nxt[0]);
                    n[2] += (cur[0] - nxt[0]) * (cur[1] + nxt[1]);
                }
                var axis: usize = 0;
                for (1..3) |i| if (@abs(n[i]) > @abs(n[axis])) {
                    axis = i;
                };
                if (n[axis] == 0) continue;
                var keep = [2]usize{ (axis + 1) % 3, (axis + 2) % 3 };
                if (n[axis] < 0) std.mem.swap(usize, &keep[0], &keep[1]);
                const proj = struct {
                    fn of(vertices: []const Vec, v: u32, keep_: [2]usize) [2]f64 {
                        return .{ vertices[v][keep_[0]], vertices[v][keep_[1]] };
                    }
                }.of;
                const turn2 = struct {
                    fn of(p: [2]f64, q: [2]f64, r: [2]f64) f64 {
                        return (q[0] - p[0]) * (r[1] - p[1]) - (q[1] - p[1]) * (r[0] - p[0]);
                    }
                }.of;
                const px = proj(m.vertices, x, keep);
                const py = proj(m.vertices, y, keep);
                const pa = proj(m.vertices, opp_a, keep);
                const pb = proj(m.vertices, opp_b, keep);
                if (turn2(px, pb, pa) <= 0 or turn2(pb, py, pa) <= 0) continue;
                if (incircle2(px, py, pa, pb) <= 0) continue;
                const pair = [2]Tri{ ta, tb };
                const src = @max(ta.src, tb.src);
                const t1_verts = [3]u32{ x, opp_b, opp_a };
                const t2_verts = [3]u32{ opp_b, y, opp_a };
                var t1: Tri = .{ .verts = t1_verts, .corners = undefined, .src = src };
                var t2: Tri = .{ .verts = t2_verts, .corners = undefined, .src = src };
                for (&t1.corners, t1_verts, 0..) |*c, v, j| c.* = cornerFor(pair, v, t1_verts[(j + 1) % 3], t1_verts[(j + 2) % 3]);
                for (&t2.corners, t2_verts, 0..) |*c, v, j| c.* = cornerFor(pair, v, t2_verts[(j + 1) % 3], t2_verts[(j + 2) % 3]);
                tris.items[ai] = t1;
                tris.items[bi] = t2;
                flipped = true;
                break :scan;
            }
        }
        if (!flipped) break;
    }
    for (m.faces, tris.items, 0..) |f, maybe, fi| {
        const i: u32 = @intCast(fi);
        if (maybe) |tri| {
            const src = try b.face(try b.a.dupe(u32, &tri.verts), tri.src);
            @memcpy(src, &tri.corners);
        } else try b.copy(f, i, false);
    }
}

pub fn apply(a: Allocator, m: Mesh, o: Options) !Mesh {
    const input = try mesh.validate(a, m);
    if (o.mode != .weld and o.mode != .dissolve_limited and o.distance != null) return error.InvalidSelection;
    if (o.mode == .dissolve_limited and (o.distance == null or !(o.distance.? >= 0 and o.distance.? <= std.math.pi))) return error.InvalidSelection;
    if (o.mode == .smooth) {
        if (o.factor == null or !std.math.isFinite(o.factor.?) or o.repeat == 0 or o.repeat > 10_000) return error.InvalidSelection;
    } else if (o.factor != null) return error.InvalidSelection;
    if (o.mode != .edge_rotate and o.use_ccw) return error.InvalidSelection;
    if (o.mode != .bridge_loops and o.twist_offset != 0) return error.InvalidSelection;
    if (o.mode == .dissolve) {
        if (o.edges.len != 1) return error.InvalidSelection;
    } else if (o.mode == .bridge_loops) {
        if (o.edges.len != 2) return error.InvalidSelection;
    } else if (o.mode == .edge_rotate or o.mode == .edge_split or o.mode == .edge_face_add) {
        if (o.edges.len == 0) return error.InvalidSelection;
    } else if (o.edges.len != 0) return error.InvalidSelection;
    switch (o.mode) {
        .recalc_normals, .weld, .fill_holes, .dissolve, .vert_connect, .dissolve_verts, .smooth, .edge_rotate, .edge_split, .bridge_loops, .edge_face_add => if (o.faces.len != 0) return error.InvalidSelection,
        .split, .duplicate, .dissolve_faces, .beautify => if (o.faces.len == 0) return error.InvalidSelection,
        else => {},
    }
    switch (o.mode) {
        .vert_connect => if (o.vertices.len != 2) return error.InvalidSelection,
        .dissolve_verts => if (o.vertices.len == 0) return error.InvalidSelection,
        .smooth => {},
        else => if (o.vertices.len != 0) return error.InvalidSelection,
    }
    {
        const seen_verts = try a.alloc(bool, m.vertices.len);
        @memset(seen_verts, false);
        for (o.vertices) |v| {
            if (v >= m.vertices.len or seen_verts[v]) return error.InvalidSelection;
            seen_verts[v] = true;
        }
    }
    if (o.mode == .smooth) return smoothVerts(a, m, input.edges, o);
    if (o.mode == .edge_rotate) {
        var seen: std.AutoHashMapUnmanaged(Edge, void) = .empty;
        for (o.edges) |e| {
            if ((try seen.getOrPut(a, key(e[0], e[1]))).found_existing) return error.InvalidSelection;
        }
        var current = input;
        var candidates: usize = 0;
        for (o.edges) |e| current = try rotateOne(a, current, e, o.use_ccw, &candidates);
        if (candidates == 0) return error.InvalidSelection;
        return current;
    }
    if (o.mode == .edge_split) return edgeSplit(a, input, o);
    if (o.mode == .bridge_loops) return bridgeLoops(a, input, o);
    if (o.mode == .edge_face_add) return faceAdd(a, input, o);
    if (o.mode == .dissolve_verts) {
        var current = input;
        const map = try a.alloc(u32, m.vertices.len);
        for (map, 0..) |*slot, i| slot.* = @intCast(i);
        for (o.vertices) |orig| {
            const cur = map[orig];
            if (cur == none) return error.InvalidSelection;
            current = try dissolveOne(a, current, cur);
            for (map) |*slot| {
                if (slot.* == cur) slot.* = none else if (slot.* != none and slot.* > cur) slot.* -= 1;
            }
        }
        return current;
    }
    const selected = try a.alloc(bool, m.faces.len);
    @memset(selected, o.faces.len == 0);
    for (o.faces) |i| {
        if (i >= selected.len or selected[i]) return error.InvalidSelection;
        selected[i] = true;
    }
    if (o.mode == .dissolve_faces) return dissolveFaces(a, input, selected, null);
    if (o.mode == .dissolve_limited) return dissolveLimited(a, input, selected, o.distance.?);
    const links = try adjacency(a, m);
    const offsets = try a.alloc(u32, m.faces.len + 1);
    offsets[0] = 0;
    for (m.faces, 0..) |f, i| offsets[i + 1] = offsets[i] + @as(u32, @intCast(f.len));
    var b = Builder{ .a = a, .m = m, .offsets = offsets };
    const remap = try a.alloc(u32, m.vertices.len);
    @memset(remap, none);
    if (o.mode == .weld) try weld(&b, remap, o.distance orelse 1e-6) else {
        for (m.vertices, 0..) |p, i| _ = try b.point(p, @intCast(i));
    }
    for (input.edges) |e| if (!links.contains(e)) {
        const out = if (o.mode == .weld) Edge{ remap[e[0]], remap[e[1]] } else e;
        if (out[0] != out[1]) try b.loose.append(a, out);
    };
    if (o.mode == .dissolve) try dissolve(&b, links, o.edges[0]);
    if (o.mode == .vert_connect) try vertConnect(&b, m, .{ o.vertices[0], o.vertices[1] });
    if (o.mode == .beautify) try beautify(&b, m, selected);
    if (o.mode == .weld or o.mode == .dissolve or o.mode == .vert_connect or o.mode == .beautify) return b.finish();
    if (o.mode == .split) {
        // Reuse points that belong exclusively to the selected region.
        for (remap, 0..) |*v, i| v.* = @intCast(i);
        for (m.faces, selected) |f, active| if (!active) {
            for (f) |v| remap[v] = none;
        };
        for (b.loose.items) |e| for (e) |v| {
            remap[v] = none;
        };
    }
    if (o.mode == .duplicate) {
        for (m.faces, 0..) |f, i| try b.copy(f, @intCast(i), false);
    }
    const reverse = if (o.mode == .recalc_normals) try orient(a, m, links) else null;
    const locals = if (o.mode == .triangulate) try a.alloc(u32, m.vertices.len) else null;
    for (m.faces, 0..) |f, index| {
        const i: u32 = @intCast(index);
        if (!selected[i]) {
            if (o.mode != .duplicate) try b.copy(f, i, false);
            continue;
        }
        switch (o.mode) {
            .triangulate => {
                for (f, 0..) |v, j| locals.?[v] = offsets[i] + @as(u32, @intCast(j));
                const tris = try triangulation.triangulate(a, .{ .vertices = m.vertices, .faces = &.{f} }, @intCast(f.len - 2));
                for (tris.faces) |tri| {
                    const src = try b.face(tri, i);
                    for (src, tri) |*s, v| s.* = locals.?[v];
                }
            },
            .poke => try poke(&b, i),
            .duplicate, .split => {
                const out = try a.alloc(u32, f.len);
                for (f, out) |v, *id| {
                    if (remap[v] == none) remap[v] = try b.point(m.vertices[v], v);
                    id.* = remap[v];
                }
                try b.copy(out, i, false);
            },
            .flip_normals => try b.copy(f, i, true),
            .recalc_normals => try b.copy(f, i, reverse.?[i]),
            .fill_holes => try b.copy(f, i, false),
            else => unreachable,
        }
    }
    if (o.mode == .fill_holes) try fill(&b, links);
    return b.finish();
}

const square = Mesh{
    .vertices = &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 1, 1, 0 }, .{ 0, 1, 0 } },
    .faces = &.{&.{ 0, 1, 2, 3 }},
    .uvs = &.{ .{ 0, 0 }, .{ 1, 0 }, .{ 1, 1 }, .{ 0, 1 } },
    .attributes = &.{
        .{ .name = "weights", .domain = .point, .values = &.{ 0, 2, 4, 6 } },
        .{ .name = "material", .domain = .face, .values = &.{7} },
        .{ .name = "seam", .domain = .corner, .values = &.{ 10, 11, 12, 13 } },
    },
};
const testing = std.testing;

test "triangulate, flip, reorient and poke carry all layers" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tri = try apply(a, square, .{ .mode = .triangulate });
    try testing.expectEqualSlices(f64, &.{ 10, 11, 12, 10, 12, 13 }, tri.attributes.?[2].values);
    const flip = try apply(a, tri, .{ .mode = .flip_normals, .faces = &.{1} });
    try testing.expectEqual(mesh.UV{ 0, 1 }, flip.uvs.?[3]);
    const fixed = try apply(a, flip, .{ .mode = .recalc_normals });
    try testing.expectEqualSlices(mesh.UV, tri.uvs.?, fixed.uvs.?);
    const fan = try apply(a, square, .{ .mode = .poke });
    try testing.expectEqual(4, fan.faces.len);
    try testing.expectEqual(mesh.UV{ 0.5, 0.5 }, fan.uvs.?[2]);
    try testing.expectEqual(3, fan.attributes.?[0].values[4]);
    try testing.expectEqual(7, fan.attributes.?[1].values[3]);
    try testing.expectEqual(11.5, fan.attributes.?[2].values[5]);
}

test "vert_connect splits a face and dissolve_verts merges a fan" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pent = Mesh{
        .vertices = &.{ .{ 0, 0, 0 }, .{ 2, 0, 0 }, .{ 3, 1, 0 }, .{ 1.5, 3, 0 }, .{ 0, 1.5, 0 } },
        .faces = &.{&.{ 0, 1, 2, 3, 4 }},
    };
    const joined = try apply(a, pent, .{ .mode = .vert_connect, .vertices = &.{ 0, 2 } });
    try testing.expectEqual(2, joined.faces.len);
    try testing.expectEqualSlices(u32, &.{ 0, 1, 2 }, joined.faces[0]);
    try testing.expectEqualSlices(u32, &.{ 2, 3, 4, 0 }, joined.faces[1]);
    try testing.expectError(error.InvalidSelection, apply(a, pent, .{ .mode = .vert_connect, .vertices = &.{ 0, 1 } }));
    try testing.expectError(error.InvalidSelection, apply(a, pent, .{ .mode = .vert_connect, .vertices = &.{0} }));

    const shrunk = try apply(a, pent, .{ .mode = .dissolve_verts, .vertices = &.{2} });
    try testing.expectEqual(4, shrunk.vertices.len);
    try testing.expectEqualSlices(u32, &.{ 2, 3, 0, 1 }, shrunk.faces[0]);
    const fan = Mesh{
        .vertices = &.{ .{ 0, 0, 0 }, .{ 2, 0, 0 }, .{ 2, 2, 0 }, .{ 0, 2, 0 }, .{ 1, 1, 0 } },
        .faces = &.{ &.{ 0, 1, 4 }, &.{ 1, 2, 4 }, &.{ 2, 3, 4 }, &.{ 3, 0, 4 } },
    };
    const merged = try apply(a, fan, .{ .mode = .dissolve_verts, .vertices = &.{4} });
    try testing.expectEqual(4, merged.vertices.len);
    try testing.expectEqual(1, merged.faces.len);
    try testing.expectEqual(4, merged.faces[0].len);
    const two = try apply(a, pent, .{ .mode = .dissolve_verts, .vertices = &.{ 1, 2 } });
    try testing.expectEqual(3, two.vertices.len);
    try testing.expectEqual(3, two.faces[0].len);
}

test "dissolve_faces merges a region and beautify flips a diagonal" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const grid = Mesh{
        .vertices = &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 2, 0, 0 }, .{ 0, 1, 0 }, .{ 1, 1, 0 }, .{ 2, 1, 0 }, .{ 0, 2, 0 }, .{ 1, 2, 0 }, .{ 2, 2, 0 } },
        .faces = &.{ &.{ 0, 1, 4, 3 }, &.{ 1, 2, 5, 4 }, &.{ 3, 4, 7, 6 }, &.{ 4, 5, 8, 7 } },
    };
    const column = try apply(a, grid, .{ .mode = .dissolve_faces, .faces = &.{ 0, 2 } });
    try testing.expectEqual(3, column.faces.len);
    try testing.expectEqual(9, column.vertices.len);
    const whole = try apply(a, grid, .{ .mode = .dissolve_faces, .faces = &.{ 0, 1, 2, 3 } });
    try testing.expectEqual(1, whole.faces.len);
    try testing.expectEqual(8, whole.faces[0].len);
    try testing.expectEqual(8, whole.vertices.len);
    try testing.expectError(error.InvalidSelection, apply(a, grid, .{ .mode = .dissolve_faces }));

    const quad = Mesh{
        .vertices = &.{ .{ 0, 0, 0 }, .{ 3, 0, 0 }, .{ 4, 2, 0 }, .{ 0, 1, 0 } },
        .faces = &.{ &.{ 0, 1, 2 }, &.{ 0, 2, 3 } },
    };
    const pretty = try apply(a, quad, .{ .mode = .beautify, .faces = &.{ 0, 1 } });
    try testing.expectEqual(2, pretty.faces.len);
    var diagonal = false;
    for (pretty.edges) |e| if (std.mem.eql(u32, &e, &.{ 1, 3 })) {
        diagonal = true;
    };
    try testing.expect(diagonal);
    const still = try apply(a, quad, .{ .mode = .beautify, .faces = &.{0} });
    try testing.expectEqualSlices(u32, &.{ 0, 1, 2 }, still.faces[0]);
}

test "edge_split duplicates only vertices whose corner fan partitions" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Four-triangle fan around center 4, as probed against Blender.
    const fan = Mesh{
        .vertices = &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 1, 1, 0 }, .{ 0, 1, 0 }, .{ 0.5, 0.5, 0 } },
        .faces = &.{ &.{ 0, 1, 4 }, &.{ 1, 2, 4 }, &.{ 2, 3, 4 }, &.{ 3, 0, 4 } },
        .attributes = &.{
            .{ .name = "pw", .domain = .point, .values = &.{ 0, 1, 2, 3, 4 } },
            .{ .name = "fm", .domain = .face, .values = &.{ 100, 101, 102, 103 } },
            .{ .name = "tag", .domain = .corner, .values = &.{ 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21 } },
        },
    };
    const split = try apply(a, fan, .{ .mode = .edge_split, .edges = &.{ .{ 1, 4 }, .{ 3, 4 } } });
    try testing.expectEqual(8, split.vertices.len);
    try testing.expectEqualSlices(u32, &.{ 0, 1, 6 }, split.faces[0]);
    try testing.expectEqualSlices(u32, &.{ 2, 3, 7 }, split.faces[1]);
    try testing.expectEqualSlices(u32, &.{ 3, 4, 7 }, split.faces[2]);
    try testing.expectEqualSlices(u32, &.{ 5, 0, 6 }, split.faces[3]);
    try testing.expectEqualSlices(f64, &.{ 0, 1, 1, 2, 3, 3, 4, 4 }, split.attributes.?[0].values);
    try testing.expectEqualSlices(f64, &.{ 100, 101, 102, 103 }, split.attributes.?[1].values);
    try testing.expectEqualSlices(f64, &.{ 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21 }, split.attributes.?[2].values);
    // One cube edge partitions nothing: the closed fan stays connected.
    const cube = Mesh{
        .vertices = &.{ .{ -0.5, -0.5, -0.5 }, .{ 0.5, -0.5, -0.5 }, .{ 0.5, 0.5, -0.5 }, .{ -0.5, 0.5, -0.5 }, .{ -0.5, -0.5, 0.5 }, .{ 0.5, -0.5, 0.5 }, .{ 0.5, 0.5, 0.5 }, .{ -0.5, 0.5, 0.5 } },
        .faces = &.{ &.{ 0, 3, 2, 1 }, &.{ 4, 5, 6, 7 }, &.{ 0, 1, 5, 4 }, &.{ 1, 2, 6, 5 }, &.{ 2, 3, 7, 6 }, &.{ 3, 0, 4, 7 } },
    };
    const still = try apply(a, cube, .{ .mode = .edge_split, .edges = &.{.{ 0, 1 }} });
    try testing.expectEqual(8, still.vertices.len);
    for (cube.faces, still.faces) |want, got| try testing.expectEqualSlices(u32, want, got);
    // A selected loose edge detaches onto fresh copies of its endpoints.
    var wired = fan;
    wired.attributes = null;
    wired.edges = &.{.{ 0, 2 }};
    const detached = try apply(a, wired, .{ .mode = .edge_split, .edges = &.{.{ 0, 2 }} });
    try testing.expectEqual(7, detached.vertices.len);
    try testing.expectEqualSlices(u32, &.{ 0, 2, 6 }, detached.faces[0]);
    var saw_loose = false;
    for (detached.edges) |e| if (e[0] == 1 and e[1] == 4) {
        saw_loose = true;
    };
    try testing.expect(saw_loose);
    try testing.expectError(error.InvalidSelection, apply(a, fan, .{ .mode = .edge_split, .edges = &.{.{ 0, 2 }} }));
    try testing.expectError(error.InvalidSelection, apply(a, fan, .{ .mode = .edge_split, .edges = &.{ .{ 1, 4 }, .{ 4, 1 } } }));
}

test "edge_rotate shifts endpoints along the union boundary and carries layers" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Two unit quads sharing edge 1-2, as probed against Blender.
    const pair = Mesh{
        .vertices = &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 1, 1, 0 }, .{ 0, 1, 0 }, .{ 2, 0, 0 }, .{ 2, 1, 0 } },
        .faces = &.{ &.{ 0, 1, 2, 3 }, &.{ 1, 4, 5, 2 } },
        .attributes = &.{
            .{ .name = "pw", .domain = .point, .values = &.{ 0, 1, 2, 3, 4, 5 } },
            .{ .name = "fm", .domain = .face, .values = &.{ 100, 101 } },
            .{ .name = "tag", .domain = .corner, .values = &.{ 10, 11, 12, 13, 14, 15, 16, 17 } },
        },
    };
    const cw = try apply(a, pair, .{ .mode = .edge_rotate, .edges = &.{.{ 1, 2 }} });
    try testing.expectEqualSlices(u32, &.{ 5, 2, 3, 0 }, cw.faces[0]);
    try testing.expectEqualSlices(u32, &.{ 0, 1, 4, 5 }, cw.faces[1]);
    try testing.expectEqualSlices(f64, &.{ 101, 101 }, cw.attributes.?[1].values);
    try testing.expectEqualSlices(f64, &.{ 16, 12, 13, 10, 10, 14, 15, 16 }, cw.attributes.?[2].values);
    try testing.expectEqualSlices(f64, &.{ 0, 1, 2, 3, 4, 5 }, cw.attributes.?[0].values);
    const ccw = try apply(a, pair, .{ .mode = .edge_rotate, .edges = &.{.{ 1, 2 }}, .use_ccw = true });
    try testing.expectEqualSlices(u32, &.{ 4, 5, 2, 3 }, ccw.faces[0]);
    try testing.expectEqualSlices(u32, &.{ 3, 0, 1, 4 }, ccw.faces[1]);
    try testing.expectEqualSlices(f64, &.{ 100, 100 }, ccw.attributes.?[1].values);
    try testing.expectEqualSlices(f64, &.{ 15, 16, 12, 13, 13, 10, 14, 15 }, ccw.attributes.?[2].values);
    // A tetrahedron edge's shifted chord already exists: unchanged.
    const tetra = Mesh{
        .vertices = &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 0.5, 1, 0 }, .{ 0.5, 0.3, 1 } },
        .faces = &.{ &.{ 0, 2, 1 }, &.{ 0, 1, 3 }, &.{ 1, 2, 3 }, &.{ 2, 0, 3 } },
    };
    const still = try apply(a, tetra, .{ .mode = .edge_rotate, .edges = &.{.{ 0, 1 }} });
    try testing.expectEqual(4, still.faces.len);
    for (tetra.faces, still.faces) |want, got| try testing.expectEqualSlices(u32, want, got);
    // A boundary-only selection has no rotatable candidate.
    try testing.expectError(error.InvalidSelection, apply(a, pair, .{ .mode = .edge_rotate, .edges = &.{.{ 0, 1 }} }));
    try testing.expectError(error.InvalidSelection, apply(a, pair, .{ .mode = .edge_rotate, .edges = &.{ .{ 1, 2 }, .{ 2, 1 } } }));
    try testing.expectError(error.InvalidSelection, apply(a, pair, .{ .mode = .triangulate, .use_ccw = true }));
}

test "bridge_loops pairs boundary loops, twists, and carries segment layers" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Two squares stacked in z, as probed against Blender.
    const squares = Mesh{
        .vertices = &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 1, 1, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 2 }, .{ 1, 0, 2 }, .{ 1, 1, 2 }, .{ 0, 1, 2 } },
        .faces = &.{ &.{ 0, 1, 2, 3 }, &.{ 4, 5, 6, 7 } },
        .attributes = &.{
            .{ .name = "pw", .domain = .point, .values = &.{ 0, 1, 2, 3, 4, 5, 6, 7 } },
            .{ .name = "fm", .domain = .face, .values = &.{ 100, 101 } },
            .{ .name = "tag", .domain = .corner, .values = &.{ 10, 11, 12, 13, 14, 15, 16, 17 } },
        },
    };
    const out = try apply(a, squares, .{ .mode = .bridge_loops, .edges = &.{ .{ 0, 1 }, .{ 4, 5 } } });
    try testing.expectEqual(6, out.faces.len);
    try testing.expectEqualSlices(u32, &.{ 5, 4, 0, 1 }, out.faces[2]);
    try testing.expectEqualSlices(u32, &.{ 6, 5, 1, 2 }, out.faces[3]);
    try testing.expectEqualSlices(u32, &.{ 7, 6, 2, 3 }, out.faces[4]);
    try testing.expectEqualSlices(u32, &.{ 4, 7, 3, 0 }, out.faces[5]);
    try testing.expectEqualSlices(f64, &.{ 100, 101, 100, 100, 100, 100 }, out.attributes.?[1].values);
    try testing.expectEqualSlices(f64, &.{ 10, 11, 12, 13, 14, 15, 16, 17, 15, 14, 10, 11, 16, 15, 11, 12, 17, 16, 12, 13, 14, 17, 13, 10 }, out.attributes.?[2].values);
    try testing.expectEqualSlices(f64, &.{ 0, 1, 2, 3, 4, 5, 6, 7 }, out.attributes.?[0].values);
    // Twist 1 rotates the pairing two steps, as probed; -1 is a no-op.
    const twisted = try apply(a, squares, .{ .mode = .bridge_loops, .edges = &.{ .{ 0, 1 }, .{ 4, 5 } }, .twist_offset = 1 });
    try testing.expectEqualSlices(u32, &.{ 7, 6, 0, 1 }, twisted.faces[2]);
    try testing.expectEqualSlices(u32, &.{ 6, 5, 3, 0 }, twisted.faces[5]);
    const untwisted = try apply(a, squares, .{ .mode = .bridge_loops, .edges = &.{ .{ 0, 1 }, .{ 4, 5 } }, .twist_offset = -1 });
    try testing.expectEqualSlices(u32, &.{ 5, 4, 0, 1 }, untwisted.faces[2]);
    // Both caps wound CW bridge to the same quads as CCW caps.
    const cw = Mesh{
        .vertices = squares.vertices,
        .faces = &.{ &.{ 0, 3, 2, 1 }, &.{ 4, 7, 6, 5 } },
    };
    const cw_out = try apply(a, cw, .{ .mode = .bridge_loops, .edges = &.{ .{ 0, 3 }, .{ 4, 7 } } });
    try testing.expectEqualSlices(u32, &.{ 5, 4, 0, 1 }, cw_out.faces[2]);
    try testing.expectEqualSlices(u32, &.{ 4, 7, 3, 0 }, cw_out.faces[5]);
    // Coplanar side-by-side loops pair facing edges with flipped winding.
    const side = Mesh{
        .vertices = &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 1, 1, 0 }, .{ 0, 1, 0 }, .{ 2, 0, 0 }, .{ 3, 0, 0 }, .{ 3, 1, 0 }, .{ 2, 1, 0 } },
        .faces = &.{ &.{ 0, 1, 2, 3 }, &.{ 4, 5, 6, 7 } },
    };
    const side_out = try apply(a, side, .{ .mode = .bridge_loops, .edges = &.{ .{ 0, 1 }, .{ 4, 5 } } });
    try testing.expectEqualSlices(u32, &.{ 5, 4, 1, 0 }, side_out.faces[2]);
    try testing.expectEqualSlices(u32, &.{ 4, 7, 2, 1 }, side_out.faces[3]);
    try testing.expectEqualSlices(u32, &.{ 7, 6, 3, 2 }, side_out.faces[4]);
    try testing.expectEqualSlices(u32, &.{ 6, 5, 0, 3 }, side_out.faces[5]);
    // A reversed-winding second square pairs with flipped quad winding.
    const revwind = Mesh{
        .vertices = squares.vertices,
        .faces = &.{ &.{ 0, 1, 2, 3 }, &.{ 4, 7, 6, 5 } },
    };
    const flipped = try apply(a, revwind, .{ .mode = .bridge_loops, .edges = &.{ .{ 0, 1 }, .{ 4, 7 } } });
    try testing.expectEqualSlices(u32, &.{ 4, 5, 1, 0 }, flipped.faces[2]);
    try testing.expectEqualSlices(u32, &.{ 7, 4, 0, 3 }, flipped.faces[5]);
    // Wire squares bridge without faces; the loop edges stop being loose.
    const wire = Mesh{
        .vertices = squares.vertices,
        .faces = &.{},
        .edges = &.{ .{ 0, 1 }, .{ 1, 2 }, .{ 2, 3 }, .{ 3, 0 }, .{ 4, 5 }, .{ 5, 6 }, .{ 6, 7 }, .{ 7, 4 } },
    };
    const wired = try apply(a, wire, .{ .mode = .bridge_loops, .edges = &.{ .{ 0, 1 }, .{ 4, 5 } } });
    try testing.expectEqual(4, wired.faces.len);
    // validate derives the full edge set: 8 loop edges + 4 verticals.
    try testing.expectEqual(12, wired.edges.len);
    try testing.expectEqualSlices(u32, &.{ 5, 4, 0, 1 }, wired.faces[0]);
    // Rejections: unequal loops, same loop twice, interior seed, one seed.
    const mixed = Mesh{
        .vertices = &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 1, 1, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 2 }, .{ 1, 0, 2 }, .{ 0, 1, 2 } },
        .faces = &.{ &.{ 0, 1, 2, 3 }, &.{ 4, 5, 6 } },
    };
    try testing.expectError(error.InvalidSelection, apply(a, mixed, .{ .mode = .bridge_loops, .edges = &.{ .{ 0, 1 }, .{ 4, 5 } } }));
    try testing.expectError(error.InvalidSelection, apply(a, squares, .{ .mode = .bridge_loops, .edges = &.{ .{ 0, 1 }, .{ 2, 3 } } }));
    const tetra = Mesh{
        .vertices = &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 0.5, 1, 0 }, .{ 0.5, 0.3, 1 } },
        .faces = &.{ &.{ 0, 2, 1 }, &.{ 0, 1, 3 }, &.{ 1, 2, 3 }, &.{ 2, 0, 3 } },
    };
    try testing.expectError(error.InvalidSelection, apply(a, tetra, .{ .mode = .bridge_loops, .edges = &.{ .{ 0, 1 }, .{ 2, 3 } } }));
    try testing.expectError(error.InvalidSelection, apply(a, squares, .{ .mode = .bridge_loops, .edges = &.{.{ 0, 1 }} }));
    try testing.expectError(error.InvalidSelection, apply(a, squares, .{ .mode = .triangulate, .twist_offset = 1 }));
}

test "edge_face_add caps loops and paths with segment donors" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Open box (bottom + sides) with face/corner data, as probed.
    const box = Mesh{
        .vertices = &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 1, 1, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 }, .{ 1, 0, 1 }, .{ 1, 1, 1 }, .{ 0, 1, 1 } },
        .faces = &.{ &.{ 0, 3, 2, 1 }, &.{ 0, 1, 5, 4 }, &.{ 1, 2, 6, 5 }, &.{ 2, 3, 7, 6 }, &.{ 3, 0, 4, 7 } },
        .attributes = &.{
            .{ .name = "pw", .domain = .point, .values = &.{ 0, 1, 2, 3, 4, 5, 6, 7 } },
            .{ .name = "fm", .domain = .face, .values = &.{ 100, 101, 102, 103, 104 } },
            .{ .name = "tag", .domain = .corner, .values = &.{ 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29 } },
        },
    };
    const capped = try apply(a, box, .{ .mode = .edge_face_add, .edges = &.{ .{ 5, 4 }, .{ 5, 6 }, .{ 6, 7 }, .{ 7, 4 } } });
    try testing.expectEqual(6, capped.faces.len);
    try testing.expectEqualSlices(u32, &.{ 5, 6, 7, 4 }, capped.faces[5]);
    try testing.expectEqualSlices(f64, &.{ 100, 101, 102, 103, 104, 101 }, capped.attributes.?[1].values);
    try testing.expectEqualSlices(f64, &.{ 21, 25, 29, 28 }, capped.attributes.?[2].values[20..24]);
    try testing.expectEqualSlices(f64, &.{ 0, 1, 2, 3, 4, 5, 6, 7 }, capped.attributes.?[0].values);
    // Wire square becomes one quad wound back from the seed vertex.
    const wire = Mesh{
        .vertices = &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 1, 1, 0 }, .{ 0, 1, 0 } },
        .faces = &.{},
        .edges = &.{ .{ 0, 1 }, .{ 1, 2 }, .{ 2, 3 }, .{ 3, 0 } },
    };
    const filled = try apply(a, wire, .{ .mode = .edge_face_add, .edges = &.{ .{ 0, 1 }, .{ 1, 2 }, .{ 2, 3 }, .{ 3, 0 } } });
    try testing.expectEqualSlices(u32, &.{ 0, 3, 2, 1 }, filled.faces[0]);
    // A two-edge path closes into a triangle.
    const path = try apply(a, wire, .{ .mode = .edge_face_add, .edges = &.{ .{ 0, 1 }, .{ 1, 2 } } });
    try testing.expectEqualSlices(u32, &.{ 0, 1, 2 }, path.faces[0]);
    // A lone extra edge is ignored; only it selected fails.
    const with_single = Mesh{
        .vertices = &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 1, 1, 0 }, .{ 0, 1, 0 }, .{ 3, 0, 0 }, .{ 4, 0, 0 } },
        .faces = &.{},
        .edges = &.{ .{ 0, 1 }, .{ 1, 2 }, .{ 2, 3 }, .{ 3, 0 }, .{ 4, 5 } },
    };
    const plus = try apply(a, with_single, .{ .mode = .edge_face_add, .edges = &.{ .{ 0, 1 }, .{ 1, 2 }, .{ 2, 3 }, .{ 3, 0 }, .{ 4, 5 } } });
    try testing.expectEqual(1, plus.faces.len);
    try testing.expectError(error.InvalidSelection, apply(a, with_single, .{ .mode = .edge_face_add, .edges = &.{.{ 4, 5 }} }));
    // An already-faced quad and a branching selection are rejected.
    const quad = Mesh{
        .vertices = wire.vertices,
        .faces = &.{&.{ 0, 1, 2, 3 }},
    };
    try testing.expectError(error.InvalidSelection, apply(a, quad, .{ .mode = .edge_face_add, .edges = &.{ .{ 0, 1 }, .{ 1, 2 }, .{ 2, 3 }, .{ 3, 0 } } }));
    try testing.expectError(error.InvalidSelection, apply(a, box, .{ .mode = .edge_face_add, .edges = &.{ .{ 5, 4 }, .{ 5, 6 }, .{ 1, 5 } } }));
    // A wire loop in a layer-carrying mesh has no donors.
    const layered = Mesh{
        .vertices = with_single.vertices,
        .faces = &.{&.{ 3, 4, 5 }},
        .edges = &.{ .{ 0, 1 }, .{ 1, 2 }, .{ 2, 3 }, .{ 3, 0 } },
        .attributes = &.{.{ .name = "fm", .domain = .face, .values = &.{9} }},
    };
    try testing.expectError(error.UnsupportedLayers, apply(a, layered, .{ .mode = .edge_face_add, .edges = &.{ .{ 0, 1 }, .{ 1, 2 }, .{ 2, 3 }, .{ 3, 0 } } }));
}

test "dissolve_limited merges coplanar triangles and straightens the boundary" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A triangulated 2x2 grid becomes one quad at a small angle limit.
    var verts: [9]Vec = undefined;
    for (0..3) |r| for (0..3) |c| {
        verts[r * 3 + c] = .{ @floatFromInt(c), @floatFromInt(r), 0 };
    };
    const grid = Mesh{
        .vertices = &verts,
        .faces = &.{ &.{ 0, 1, 4 }, &.{ 0, 4, 3 }, &.{ 1, 2, 5 }, &.{ 1, 5, 4 }, &.{ 3, 4, 7 }, &.{ 3, 7, 6 }, &.{ 4, 5, 8 }, &.{ 4, 8, 7 } },
    };
    const flat = try apply(a, grid, .{ .mode = .dissolve_limited, .distance = 0.08726646259971647 });
    try testing.expectEqual(1, flat.faces.len);
    try testing.expectEqual(4, flat.faces[0].len);
    try testing.expectEqual(4, flat.vertices.len);
    // Two coplanar triangles beside a slanted pair stay apart at 5 degrees.
    const folded = Mesh{
        .vertices = &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 1, 1, 0 }, .{ 0, 1, 0 }, .{ 2, 0, 1 }, .{ 2, 1, 1 } },
        .faces = &.{ &.{ 0, 1, 2 }, &.{ 0, 2, 3 }, &.{ 1, 4, 5 }, &.{ 1, 5, 2 } },
    };
    const kept = try apply(a, folded, .{ .mode = .dissolve_limited, .distance = 0.08726646259971647 });
    try testing.expectEqual(2, kept.faces.len);
    try testing.expectEqual(6, kept.vertices.len);
    try testing.expectError(error.InvalidSelection, apply(a, folded, .{ .mode = .dissolve_limited }));
}

test "smooth moves chosen vertices toward their neighbor mean" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A 3x3 grid with a raised center, as probed against Blender.
    var verts: [9]Vec = undefined;
    for (0..3) |r| for (0..3) |c| {
        verts[r * 3 + c] = .{ @floatFromInt(c), @floatFromInt(r), if (r == 1 and c == 1) 1 else 0 };
    };
    const grid = Mesh{
        .vertices = &verts,
        .faces = &.{ &.{ 0, 1, 4, 3 }, &.{ 1, 2, 5, 4 }, &.{ 3, 4, 7, 6 }, &.{ 4, 5, 8, 7 } },
        .attributes = &.{.{ .name = "w", .domain = .point, .values = &.{ 0, 1, 2, 3, 4, 5, 6, 7, 8 } }},
    };
    const once = try apply(a, grid, .{ .mode = .smooth, .factor = 0.5 });
    try testing.expectEqual(Vec{ 0.25, 0.25, 0 }, once.vertices[0]);
    try testing.expectApproxEqAbs(@as(f64, 1.0 / 6.0), once.vertices[1][1], 1e-12);
    try testing.expectApproxEqAbs(@as(f64, 1.0 / 6.0), once.vertices[1][2], 1e-12);
    try testing.expectEqual(Vec{ 1, 1, 0.5 }, once.vertices[4]);
    try testing.expectEqualSlices(f64, &.{ 0, 1, 2, 3, 4, 5, 6, 7, 8 }, once.attributes.?[0].values);
    // Repeat applies the same simultaneous pass again.
    const twice = try apply(a, grid, .{ .mode = .smooth, .factor = 0.5, .repeat = 2 });
    try testing.expectApproxEqAbs(@as(f64, 1.0 / 3.0), twice.vertices[4][2], 1e-12);
    // Factor 1 lands exactly on the neighbor mean.
    const full = try apply(a, grid, .{ .mode = .smooth, .factor = 1 });
    try testing.expectEqual(Vec{ 1, 1, 0 }, full.vertices[4]);
    // A single chosen vertex moves; its neighbors do not.
    const center = try apply(a, grid, .{ .mode = .smooth, .factor = 0.5, .vertices = &.{4} });
    try testing.expectEqual(Vec{ 1, 1, 0.5 }, center.vertices[4]);
    try testing.expectEqual(Vec{ 0, 0, 0 }, center.vertices[0]);
    // A disabled axis keeps its coordinate.
    const noz = try apply(a, grid, .{ .mode = .smooth, .factor = 0.5, .axes = .{ true, true, false } });
    try testing.expectEqual(Vec{ 1, 1, 1 }, noz.vertices[4]);
    try testing.expectError(error.InvalidSelection, apply(a, grid, .{ .mode = .smooth }));
    try testing.expectError(error.InvalidSelection, apply(a, grid, .{ .mode = .smooth, .factor = 0.5, .repeat = 0 }));
    try testing.expectError(error.InvalidSelection, apply(a, grid, .{ .mode = .smooth, .factor = 0.5, .faces = &.{0} }));
    try testing.expectError(error.InvalidSelection, apply(a, grid, .{ .mode = .triangulate, .factor = 0.5 }));
}

test "split and weld shared vertices, duplicate a connected selection" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tri = try apply(a, square, .{ .mode = .triangulate });
    const split = try apply(a, tri, .{ .mode = .split, .faces = &.{0} });
    try testing.expectEqual(6, split.vertices.len);
    const joined = try apply(a, split, .{ .mode = .weld, .distance = 0 });
    try testing.expectEqualSlices(Edge, tri.edges, joined.edges);
    try testing.expectEqualSlices(mesh.UV, tri.uvs.?, joined.uvs.?);
    const dup = try apply(a, joined, .{ .mode = .duplicate, .faces = &.{ 0, 1 } });
    try testing.expectEqual(8, dup.vertices.len);
    try testing.expectEqual(4, dup.faces.len);
    try testing.expectEqual(10, dup.edges.len);
}

test "dissolve removes inferred diagonal but preserves loose edges" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const raw = Mesh{ .vertices = square.vertices, .faces = square.faces, .edges = &.{.{ 1, 3 }} };
    const tri = try apply(a, raw, .{ .mode = .triangulate });
    const quad = try apply(a, tri, .{ .mode = .dissolve, .edges = &.{.{ 2, 0 }} });
    try testing.expectEqual(1, quad.faces.len);
    try testing.expectEqual(4, quad.faces[0].len);
    try testing.expectEqualSlices(Edge, (try mesh.validate(a, raw)).edges, quad.edges);
}

test "fill tetrahedron base and orient closed shell outward" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const raw = Mesh{ .vertices = &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } }, .faces = &.{ &.{ 0, 3, 1 }, &.{ 1, 3, 2 }, &.{ 2, 3, 0 } } };
    const closed = try apply(a, raw, .{ .mode = .fill_holes });
    try testing.expectEqual(4, closed.faces.len);
    const fixed = try apply(a, closed, .{ .mode = .recalc_normals });
    try testing.expectEqual(Vec{ 0, 0, -1 }, mesh.normal(fixed.vertices, fixed.faces[3]));
}

test "reject invalid input, selections, nonmanifold links and ambiguous layers" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var bad = square;
    bad.faces = &.{&.{ 0, 1, 9 }};
    try testing.expectError(error.InvalidFace, apply(a, bad, .{ .mode = .poke }));
    try testing.expectError(error.InvalidSelection, apply(a, square, .{ .mode = .split, .faces = &.{ 0, 0 } }));
    try testing.expectError(error.InvalidSelection, apply(a, square, .{ .mode = .dissolve, .edges = &.{.{ 0, 1 }} }));
    try testing.expectError(error.InvalidDistance, apply(a, square, .{ .mode = .weld, .distance = std.math.nan(f64) }));
    try testing.expectError(error.UnsupportedLayers, apply(a, square, .{ .mode = .fill_holes }));
    try testing.expectError(error.UnsupportedLayers, apply(a, square, .{ .mode = .weld, .distance = 1 }));
    const triple = Mesh{ .vertices = square.vertices, .faces = &.{ &.{ 0, 1, 2 }, &.{ 1, 0, 3 }, &.{ 0, 1, 3 } } };
    try testing.expectError(error.NonManifold, apply(a, triple, .{ .mode = .recalc_normals }));
}
