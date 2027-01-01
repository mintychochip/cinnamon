//! Geometry processing shared by the scene evaluator and the file adapters.
const std = @import("std");
const geo = @import("mesh.zig");
const Allocator = std.mem.Allocator;
const Mesh = geo.Mesh;
const Vec = geo.Vec;

pub const Measures = struct { area: f64, volume: f64 };

pub fn measure(m: Mesh) Measures {
    var area: f64 = 0;
    var volume: f64 = 0;
    for (m.faces) |face| {
        const a = m.vertices[face[0]];
        var sum: Vec = @splat(0);
        for (1..face.len - 1) |i| {
            const b = m.vertices[face[i]];
            const c = m.vertices[face[i + 1]];
            for (0..3) |j| {
                const x = (j + 1) % 3;
                const y = (j + 2) % 3;
                sum[j] += (b[x] - a[x]) * (c[y] - a[y]) - (b[y] - a[y]) * (c[x] - a[x]);
            }
        }
        area += @sqrt(sum[0] * sum[0] + sum[1] * sum[1] + sum[2] * sum[2]) / 2;
        for (0..3) |j| volume += a[j] * sum[j];
    }
    return .{ .area = area, .volume = @abs(volume) / 6 };
}

/// Realize an instance at every point, retaining source winding and corner domains.
pub fn instances(a: Allocator, source: Mesh, points: []const Vec) !Mesh {
    const n = points.len;
    if (source.vertices.len == 0 or n == 0) return .{ .vertices = &.{}, .faces = &.{} };
    if (n > 4_000_000 / source.vertices.len or n * source.faces.len > 4_000_000 or n * source.edges.len > 8_000_000) return error.MeshTooLarge;
    const vertices = try a.alloc(Vec, n * source.vertices.len);
    const faces = try a.alloc(geo.Face, n * source.faces.len);
    const edges = try a.alloc(geo.Edge, n * source.edges.len);
    var corners: usize = 0;
    for (source.faces) |face| corners += face.len;
    if (n * corners > 16_000_000) return error.MeshTooLarge;
    const indices = try a.alloc(u32, n * corners);
    var start: usize = 0;
    for (points, 0..) |p, i| {
        const offset = i * source.vertices.len;
        for (source.vertices, vertices[offset..][0..source.vertices.len]) |v, *dst| {
            for (0..3) |j| dst[j] = v[j] + p[j];
        }
        for (source.faces, faces[i * source.faces.len ..][0..source.faces.len]) |face, *dst| {
            const slice = indices[start..][0..face.len];
            for (face, slice) |id, *d| d.* = @intCast(id + offset);
            dst.* = slice;
            start += face.len;
        }
        for (source.edges, edges[i * source.edges.len ..][0..source.edges.len]) |edge, *dst| dst.* = .{ @intCast(edge[0] + offset), @intCast(edge[1] + offset) };
    }
    var result = Mesh{ .vertices = vertices, .edges = edges, .faces = faces };
    if (source.uvs) |uv| result.uvs = try repeat(geo.UV, a, uv, n);
    if (source.attributes) |attrs| {
        const out = try a.dupe(geo.Attribute, attrs);
        for (out) |*attr| attr.values = try repeat(f64, a, attr.values, n);
        result.attributes = out;
    }
    return geo.validate(a, result);
}

fn repeat(comptime T: type, a: Allocator, items: []const T, n: usize) ![]T {
    const out = try a.alloc(T, items.len * n);
    for (0..n) |i| @memcpy(out[i * items.len ..][0..items.len], items);
    return out;
}

/// Concatenate evaluated objects for static interchange. Reject mixed domains
/// rather than producing incomplete per-corner records.
pub fn join(a: Allocator, parts: []const Mesh) !Mesh {
    if (parts.len == 0) return error.EmptyGeometry;
    if (parts.len == 1) return parts[0];
    var vertices: std.ArrayList(Vec) = .empty;
    var faces: std.ArrayList(geo.Face) = .empty;
    var edges: std.ArrayList(geo.Edge) = .empty;
    var uvs: std.ArrayList(geo.UV) = .empty;
    for (parts) |part| {
        if (part.attributes != null or (part.uvs == null) != (parts[0].uvs == null)) return error.IncompatibleDomains;
        const offset = vertices.items.len;
        if (offset + part.vertices.len > 4_000_000) return error.MeshTooLarge;
        try vertices.appendSlice(a, part.vertices);
        for (part.faces) |face| {
            const shifted = try a.alloc(u32, face.len);
            for (shifted, face) |*d, i| d.* = @intCast(i + offset);
            try faces.append(a, shifted);
        }
        for (part.edges) |edge| try edges.append(a, .{ @intCast(edge[0] + offset), @intCast(edge[1] + offset) });
        if (part.uvs) |uv| try uvs.appendSlice(a, uv);
    }
    return .{ .vertices = vertices.items, .faces = faces.items, .edges = edges.items, .uvs = if (parts[0].uvs != null) uvs.items else null };
}

test "joined meshes offset indices" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = try geo.init(a, &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 0, 1, 0 } }, &.{&.{ 0, 1, 2 }});
    const result = try join(a, &.{ m, m });
    try std.testing.expectEqual(3, result.faces[1][0]);
    try std.testing.expectEqual(6, result.edges.len);
}

test "realizing a triangle on two points replicates topology and corner data" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var m = try geo.init(a, &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 0, 1, 0 } }, &.{&.{ 0, 1, 2 }});
    m.uvs = &.{ .{ 0, 0 }, .{ 1, 0 }, .{ 0, 1 } };
    m.attributes = &.{.{ .name = "density", .domain = .face, .values = &.{2} }};
    const result = try instances(a, m, &.{ .{ 0, 0, 0 }, .{ 0, 0, 5 } });
    try std.testing.expectEqual(1.0, measure(result).area);
    try std.testing.expectEqual(6, result.uvs.?.len);
    try std.testing.expectEqual(2, result.attributes.?[0].values.len);
    try std.testing.expectEqual(3, result.faces[1][0]);
}
