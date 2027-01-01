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
    mode: enum { triangulate, flip_normals, recalc_normals, weld, dissolve, poke, split, duplicate, fill_holes },
    faces: []const u32 = &.{},
    edges: []const Edge = &.{},
    distance: ?f64 = null,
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

pub fn apply(a: Allocator, m: Mesh, o: Options) !Mesh {
    const input = try mesh.validate(a, m);
    if (o.mode != .weld and o.distance != null) return error.InvalidSelection;
    if (o.mode == .dissolve) {
        if (o.edges.len != 1) return error.InvalidSelection;
    } else if (o.edges.len != 0) return error.InvalidSelection;
    switch (o.mode) {
        .recalc_normals, .weld, .fill_holes, .dissolve => if (o.faces.len != 0) return error.InvalidSelection,
        .split, .duplicate => if (o.faces.len == 0) return error.InvalidSelection,
        else => {},
    }
    const selected = try a.alloc(bool, m.faces.len);
    @memset(selected, o.faces.len == 0);
    for (o.faces) |i| {
        if (i >= selected.len or selected[i]) return error.InvalidSelection;
        selected[i] = true;
    }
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
    if (o.mode == .weld or o.mode == .dissolve) return b.finish();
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
