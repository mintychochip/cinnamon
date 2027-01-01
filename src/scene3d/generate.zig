//! Local-space surface modifiers on validated, arena-owned meshes.
const std = @import("std");
const Allocator = std.mem.Allocator;

const mesh = @import("mesh.zig");
const Mesh = mesh.Mesh;
const Vec = mesh.Vec;
const Edge = mesh.Edge;
const Face = mesh.Face;

const none = std.math.maxInt(u32);
const tau = 2 * std.math.pi;

pub const Options = struct {
    mode: enum { screw, build, mask, wireframe, edge_split },
    axis: enum { X, Y, Z } = .Z,
    angle: ?f64 = null,
    steps: u32 = 16,
    screw_offset: f64 = 0,
    edges: []const Edge = &.{},
    thickness: f64 = 0.02,
    frame_start: i32 = 1,
    frame_duration: u32 = 100,
    reverse: bool = false,
    vertex_group: ?[]const u8 = null,
    threshold: f64 = 0,
    invert: bool = false,
};

pub fn apply(a: std.mem.Allocator, m: mesh.Mesh, o: Options, frame: i32) !mesh.Mesh {
    return switch (o.mode) {
        .build, .mask => filter(a, m, o, frame),
        .edge_split => split(a, m, o),
        .screw, .wireframe => blk: {
            if (m.uvs != null) return error.UnsupportedLayers;
            for (m.attributes orelse &.{}) |attr| if (attr.domain != .point) return error.UnsupportedLayers;
            const edges = try selection(a, m, o.edges);
            break :blk if (o.mode == .screw) try screw(a, m, edges, o) else try wires(a, m, edges, o.thickness);
        },
    };
}

fn key(x: u32, y: u32) Edge {
    return .{ @min(x, y), @max(x, y) };
}

fn selection(a: Allocator, m: Mesh, edges: []const Edge) ![]const Edge {
    if (edges.len == 0) return m.edges;
    var available: std.AutoHashMapUnmanaged(Edge, void) = .empty;
    for (m.edges) |e| try available.put(a, e, {});
    for (edges) |e| if (!available.remove(key(e[0], e[1]))) return error.InvalidEdge;
    return edges;
}

fn gather(comptime T: type, a: Allocator, values: []const T, ids: []const u32) ![]const T {
    const result = try a.alloc(T, ids.len);
    for (result, ids) |*v, i| v.* = values[i];
    return result;
}

// Null maps denote unchanged face/corner order. New surfaces only accept point data.
fn finish(a: Allocator, m: Mesh, out: Mesh, points: []const u32, faces: ?[]const u32, corners: ?[]const u32) !Mesh {
    var result = out;
    if (m.uvs) |uvs| result.uvs = if (corners) |ids| try gather(mesh.UV, a, uvs, ids) else uvs;
    if (m.attributes) |attrs| {
        var mapped: usize = 0;
        const copy = try a.dupe(mesh.Attribute, attrs);
        for (copy) |*attr| {
            const map = switch (attr.domain) {
                .point => points,
                .face => faces,
                .corner => corners,
            };
            if (map) |ids| {
                if (ids.len > 32_000_000 - mapped) return error.MeshTooLarge;
                mapped += ids.len;
                attr.values = try gather(f64, a, attr.values, ids);
            }
        }
        result.attributes = copy;
    }
    return mesh.validate(a, result);
}

fn filter(a: Allocator, m: Mesh, o: Options, frame: i32) !Mesh {
    const map = try a.alloc(u32, m.vertices.len);
    @memset(map, none);
    var nf = m.faces.len;
    var ne = m.edges.len;
    if (o.mode == .mask) {
        const name = o.vertex_group orelse return error.MissingVertexGroup;
        if (!std.math.isFinite(o.threshold)) return error.InvalidThreshold;
        for (m.attributes orelse &.{}) |attr| {
            if (attr.domain != .point or !std.mem.eql(u8, name, attr.name)) continue;
            for (attr.values, map) |v, *i| {
                if ((v > o.threshold) != o.invert) i.* = 0;
            }
            break;
        } else return error.MissingVertexGroup;
    } else {
        if (o.frame_duration == 0) return error.InvalidDuration;
        var elapsed: u64 = @intCast(std.math.clamp(@as(i64, frame) - o.frame_start, 0, o.frame_duration));
        if (o.reverse) elapsed = o.frame_duration - elapsed;
        if (elapsed == o.frame_duration) return m;
        if (nf != 0) {
            nf = @intCast(nf * elapsed / o.frame_duration);
            ne = 0;
            for (m.faces[0..nf]) |f| for (f) |v| {
                map[v] = 0;
            };
        } else if (ne != 0) {
            ne = @intCast(ne * elapsed / o.frame_duration);
            for (m.edges[0..ne]) |e| for (e) |v| {
                map[v] = 0;
            };
        } else @memset(map[0..@intCast(map.len * elapsed / o.frame_duration)], 0);
    }
    var points: std.ArrayList(u32) = .empty;
    for (map, 0..) |*id, i| {
        if (id.* == none) continue;
        id.* = @intCast(points.items.len);
        try points.append(a, @intCast(i));
    }
    var edges: std.ArrayList(Edge) = .empty;
    for (m.edges[0..ne]) |e| {
        if (map[e[0]] != none and map[e[1]] != none) try edges.append(a, .{ map[e[0]], map[e[1]] });
    }
    var faces: std.ArrayList(Face) = .empty;
    var ids: std.ArrayList(u32) = .empty;
    var corners: std.ArrayList(u32) = .empty;
    var offset: usize = 0;
    outer: for (m.faces[0..nf], 0..) |f, i| {
        const start = offset;
        offset += f.len;
        for (f) |v| if (map[v] == none) continue :outer;
        const face = try a.alloc(u32, f.len);
        for (face, f, start..) |*v, src, j| {
            v.* = map[src];
            try corners.append(a, @intCast(j));
        }
        try faces.append(a, face);
        try ids.append(a, @intCast(i));
    }
    return finish(a, m, .{ .vertices = try gather(Vec, a, m.vertices, points.items), .faces = faces.items, .edges = edges.items }, points.items, ids.items, corners.items);
}

fn screw(a: Allocator, m: Mesh, edges: []const Edge, o: Options) !Mesh {
    const angle = o.angle orelse tau;
    if (o.steps == 0 or !std.math.isFinite(angle) or !std.math.isFinite(o.screw_offset) or (angle == 0 and o.screw_offset == 0)) return error.InvalidSweep;
    const closed = @abs(angle) == tau and o.screw_offset == 0;
    if (closed and o.steps < 3) return error.InvalidSweep;
    if (edges.len == 0) return error.EmptyProfile;
    if (edges.len > 4_000_000 / o.steps) return error.MeshTooLarge;
    const rings: usize = @as(usize, o.steps) + @as(usize, @intFromBool(!closed));
    const z: usize = @backingInt(o.axis);
    const x = (z + 1) % 3;
    const y = (z + 2) % 3;
    const base = try a.alloc(u32, m.vertices.len);
    @memset(base, none);
    var vertices: std.ArrayList(Vec) = .empty;
    var points: std.ArrayList(u32) = .empty;
    var faces: std.ArrayList(Face) = .empty;
    for (edges) |edge| {
        var stride: [2]usize = undefined;
        for (edge, 0..) |v, k| {
            const p = m.vertices[v];
            const pole = p[x] == 0 and p[y] == 0;
            stride[k] = @intFromBool(!(pole and o.screw_offset == 0));
            if (base[v] != none) continue;
            base[v] = @intCast(vertices.items.len);
            const count = if (stride[k] == 0) 1 else rings;
            if (vertices.items.len + count > 4_000_000) return error.MeshTooLarge;
            for (0..count) |j| {
                const t = @as(f64, @floatFromInt(j)) / @as(f64, @floatFromInt(o.steps));
                const c = @cos(angle * t);
                const s = @sin(angle * t);
                var q = p;
                q[x] = c * p[x] - s * p[y];
                q[y] = s * p[x] + c * p[y];
                q[z] += o.screw_offset * t;
                try vertices.append(a, q);
                try points.append(a, v);
            }
        }
        if (stride[0] + stride[1] == 0) continue;
        for (0..o.steps) |i| {
            const j = (i + 1) % rings;
            const f = try a.alloc(u32, 2 + stride[0] + stride[1]);
            f[0] = @intCast(base[edge[0]] + i * stride[0]);
            if (stride[0] != 0) f[1] = @intCast(base[edge[0]] + j);
            f[1 + stride[0]] = @intCast(base[edge[1]] + j * stride[1]);
            if (stride[1] != 0) f[f.len - 1] = @intCast(base[edge[1]] + i);
            // Traverse the source edge before advancing around the axis.
            std.mem.reverse(u32, f);
            try faces.append(a, f);
        }
    }
    return finish(a, m, .{ .vertices = vertices.items, .faces = faces.items }, points.items, null, null);
}

fn dot(p: Vec, q: Vec) f64 {
    return p[0] * q[0] + p[1] * q[1] + p[2] * q[2];
}
fn cross(p: Vec, q: Vec) Vec {
    return .{ p[1] * q[2] - p[2] * q[1], p[2] * q[0] - p[0] * q[2], p[0] * q[1] - p[1] * q[0] };
}
fn unit(v: Vec) !Vec {
    const len = @sqrt(dot(v, v));
    if (len == 0) return error.DegenerateEdge;
    return .{ v[0] / len, v[1] / len, v[2] / len };
}

fn wires(a: Allocator, m: Mesh, edges: []const Edge, width: f64) !Mesh {
    if (!(width > 0) or !std.math.isFinite(width)) return error.InvalidThickness;
    if (edges.len > 500_000) return error.MeshTooLarge;
    const vertices = try a.alloc(Vec, 8 * edges.len);
    const points = try a.alloc(u32, vertices.len);
    const faces = try a.alloc(Face, 6 * edges.len);
    const sides = [6][4]u32{ .{ 3, 2, 1, 0 }, .{ 4, 5, 6, 7 }, .{ 0, 1, 5, 4 }, .{ 1, 2, 6, 5 }, .{ 2, 3, 7, 6 }, .{ 3, 0, 4, 7 } };
    for (edges, 0..) |e, i| {
        const p = m.vertices[e[0]];
        const q = m.vertices[e[1]];
        const d = try unit(.{ q[0] - p[0], q[1] - p[1], q[2] - p[2] });
        const u = try unit(cross(d, if (@abs(d[2]) < 0.9) .{ 0, 0, 1 } else .{ 0, 1, 0 }));
        const v = cross(d, u);
        for (0..8) |j| {
            const src = e[j / 4];
            points[8 * i + j] = src;
            const x = if (j % 4 == 1 or j % 4 == 2) width / 2 else -width / 2;
            const y = if (j % 4 >= 2) width / 2 else -width / 2;
            for (0..3) |k| vertices[8 * i + j][k] = m.vertices[src][k] + u[k] * x + v[k] * y;
        }
        for (sides, 0..) |side, j| {
            const f = try a.dupe(u32, &side);
            for (f) |*vtx| vtx.* += @intCast(8 * i);
            faces[6 * i + j] = f;
        }
    }
    return finish(a, m, .{ .vertices = vertices, .faces = faces }, points, null, null);
}

fn root(parent: []u32, id: u32) u32 {
    var i = id;
    while (parent[i] != i) {
        parent[i] = parent[parent[i]];
        i = parent[i];
    }
    return i;
}

// Union matching endpoint corners across smooth boundaries. Each fan gets one point.
fn split(a: Allocator, m: Mesh, o: Options) !Mesh {
    const angle = o.angle orelse std.math.pi / 6.0;
    if (!(angle >= 0 and angle <= std.math.pi)) return error.InvalidAngle;
    const normals = try m.normals(a);
    var count: usize = 0;
    for (m.faces) |f| count += f.len;
    const parent = try a.alloc(u32, count);
    for (parent, 0..) |*p, i| p.* = @intCast(i);
    const Side = struct { face: usize, corners: Edge, paired: bool = false };
    var sides: std.AutoHashMapUnmanaged(Edge, Side) = .empty;
    var offset: usize = 0;
    for (m.faces, 0..) |f, i| {
        for (f, 0..) |x, j| {
            const next = (j + 1) % f.len;
            const y = f[next];
            const l: u32 = @intCast(offset + j);
            const r: u32 = @intCast(offset + next);
            const corners: Edge = if (x < y) .{ l, r } else .{ r, l };
            const entry = try sides.getOrPut(a, key(x, y));
            const side = entry.value_ptr;
            if (!entry.found_existing) {
                side.* = .{ .face = i, .corners = corners };
                continue;
            }
            if (side.paired) return error.NonManifold;
            side.paired = true;
            if (dot(normals[i], normals[side.face]) + 1e-12 < @cos(angle)) continue;
            for (corners, side.corners) |u, v| parent[root(parent, u)] = root(parent, v);
        }
        offset += f.len;
    }
    var points: std.ArrayList(u32) = .empty;
    for (0..m.vertices.len) |i| try points.append(a, @intCast(i));
    const used = try a.alloc(bool, m.vertices.len);
    @memset(used, false);
    const ids = try a.alloc(u32, count);
    @memset(ids, none);
    const faces = try a.alloc(Face, m.faces.len);
    offset = 0;
    for (m.faces, faces) |f, *face| {
        const copy = try a.dupe(u32, f);
        for (copy) |*v| {
            const fan = root(parent, @intCast(offset));
            offset += 1;
            if (ids[fan] == none) {
                if (!used[v.*]) {
                    ids[fan] = v.*;
                    used[v.*] = true;
                } else {
                    if (points.items.len >= 4_000_000) return error.MeshTooLarge;
                    ids[fan] = @intCast(points.items.len);
                    try points.append(a, v.*);
                }
            }
            v.* = ids[fan];
        }
        face.* = copy;
    }
    var loose: std.ArrayList(Edge) = .empty;
    for (m.edges) |e| if (!sides.contains(e)) try loose.append(a, e);
    return finish(a, m, .{ .vertices = try gather(Vec, a, m.vertices, points.items), .faces = faces, .edges = loose.items }, points.items, null, null);
}

test "screw closes one turn, shares poles and advances an open helix" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = try mesh.validate(a, .{ .vertices = &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 1, 0, 2 } }, .faces = &.{}, .edges = &.{ .{ 0, 1 }, .{ 1, 2 } } });
    const lathe = try apply(a, m, .{ .mode = .screw, .steps = 8 }, 1);
    try std.testing.expectEqual(17, lathe.vertices.len);
    try std.testing.expectEqual(16, lathe.faces.len);
    try std.testing.expectEqual(3, lathe.faces[0].len);
    try std.testing.expectEqual(4, lathe.faces[8].len);
    try std.testing.expect(mesh.normal(lathe.vertices, lathe.faces[8])[0] < 0);
    try std.testing.expectEqual(lathe.faces[8][0], lathe.faces[15][1]);
    const helix = try apply(a, m, .{ .mode = .screw, .screw_offset = 3, .steps = 8, .edges = &.{.{ 1, 2 }} }, 1);
    try std.testing.expectEqual(18, helix.vertices.len);
    try std.testing.expectEqual(5.0, helix.vertices[17][2]);
    try std.testing.expectError(error.MeshTooLarge, apply(a, m, .{ .mode = .screw, .steps = std.math.maxInt(u32) }, 1));
}

test "build and mask compact vertices, loops, faces and layers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = try mesh.validate(a, .{ .vertices = &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } }, .faces = &.{ &.{ 0, 1, 2 }, &.{ 1, 0, 3 } }, .attributes = &.{ .{ .name = "pin", .domain = .point, .values = &.{ 1, 1, 0, 1 } }, .{ .name = "tag", .domain = .face, .values = &.{ 4, 5 } }, .{ .name = "corner", .domain = .corner, .values = &.{ 1, 2, 3, 4, 5, 6 } } }, .uvs = &.{ .{ 0, 0 }, .{ 1, 0 }, .{ 1, 1 }, .{ 0, 1 }, .{ 0, 0 }, .{ 1, 1 } } });
    const masked = try apply(a, m, .{ .mode = .mask, .vertex_group = "pin" }, 1);
    try std.testing.expectEqual(3, masked.vertices.len);
    try std.testing.expectEqualSlices(u32, &.{ 1, 0, 2 }, masked.faces[0]);
    try std.testing.expectEqualSlices(f64, &.{5}, masked.attributes.?[1].values);
    try std.testing.expectEqualSlices(f64, &.{ 4, 5, 6 }, masked.attributes.?[2].values);
    try std.testing.expectEqualSlices(mesh.UV, m.uvs.?[3..], masked.uvs.?);
    const o = Options{ .mode = .build, .frame_duration = 8 };
    try std.testing.expectEqual(0, (try apply(a, m, o, 1)).vertices.len);
    try std.testing.expectEqual(3, (try apply(a, m, o, 5)).edges.len);
    try std.testing.expectEqual(2, (try apply(a, m, o, 9)).faces.len);
    try std.testing.expectError(error.UnsupportedLayers, apply(a, m, .{ .mode = .wireframe }, 1));
}

test "struts replace selected edges and folds split only above threshold" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = try mesh.init(a, &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } }, &.{ &.{ 0, 1, 2 }, &.{ 1, 0, 3 } });
    const rail = try apply(a, m, .{ .mode = .wireframe, .edges = &.{.{ 0, 1 }}, .thickness = 0.2 }, 1);
    try std.testing.expectEqual(8, rail.vertices.len);
    try std.testing.expectEqual(12, rail.edges.len);
    try std.testing.expectEqual(6, rail.faces.len);
    try std.testing.expectEqual(0.1, @abs(rail.vertices[0][2]));
    try std.testing.expectError(error.InvalidEdge, apply(a, m, .{ .mode = .wireframe, .edges = &.{.{ 2, 3 }} }, 1));
    const folded = try apply(a, m, .{ .mode = .edge_split }, 1);
    try std.testing.expectEqual(6, folded.vertices.len);
    try std.testing.expectEqual(6, folded.edges.len);
    try std.testing.expectEqual(4, (try apply(a, m, .{ .mode = .edge_split, .angle = std.math.pi / 2.0 }, 1)).vertices.len);
}
