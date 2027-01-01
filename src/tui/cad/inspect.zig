//! Diagnostics on the tessellation, not a solid or self-intersection test.
const std = @import("std");
const mesh = @import("mesh.zig");
const Vec = mesh.Vec;

pub const Report = struct {
    /// Minimum and maximum over referenced geometry only, like Mesh.render.
    bounds: [2]Vec,
    extent: Vec,
    /// Source counts, before welding or dropping zero-area faces.
    points: usize,
    triangles: usize,
    lines: usize,
    surface_area: f64 = 0,
    /// Magnitude of algebraic volume, only for complete, consistently wound
    /// edge-closed surfaces. Overlaps and oppositely wound shells can cancel.
    volume: ?f64 = null,
    boundary_edges: usize = 0,
    nonmanifold_edges: usize = 0,
    winding_conflicts: usize = 0,
    degenerates: usize = 0,
    fingerprint: [16]u8,
};

fn before(points: []const Vec, i: u32, j: u32) bool {
    for (points[i], points[j]) |a, b| if (a != b) return a < b;
    return false;
}

/// Hash coordinates in lexical order, independent of indices, winding and
/// attributes. Add (don't XOR) primitive hashes so duplicate faces count.
fn primitive(points: []const Vec, indices: anytype) u64 {
    var v = indices;
    std.mem.sortUnstable(u32, &v, points, before);
    var bytes: [v.len * 24]u8 = undefined;
    for (v, 0..) |i, k| for (points[i], 0..) |c, axis| {
        const bits: u64 = if (c == 0) 0 else @bitCast(c);
        std.mem.writeInt(u64, bytes[k * 24 + axis * 8 ..][0..8], bits, .little);
    };
    return std.hash.Wyhash.hash(v.len, &bytes);
}

/// Assign identical coordinates a common index. Sorting keeps worst-case
/// storage linear even for triangle soups with no shared vertices.
fn weld(gpa: std.mem.Allocator, points: []const Vec) ![]u32 {
    const order = try gpa.alloc(u32, points.len);
    defer gpa.free(order);
    for (order, 0..) |*i, n| i.* = @intCast(n);
    std.mem.sortUnstable(u32, order, points, before);
    const ids = try gpa.alloc(u32, points.len);
    var first = order[0];
    for (order) |i| {
        if (!std.mem.eql(f64, &points[first], &points[i])) first = i;
        ids[i] = first;
    }
    return ids;
}

fn include(r: *Report, points: []const Vec, indices: []const u32) mesh.Error!void {
    for (indices) |i| {
        if (i >= points.len) return error.InvalidCad;
        for (points[i], 0..) |c, axis| {
            r.bounds[0][axis] = @min(r.bounds[0][axis], c);
            r.bounds[1][axis] = @max(r.bounds[1][axis], c);
        }
    }
}

pub fn inspect(gpa: std.mem.Allocator, m: *const mesh.Mesh) mesh.Error!Report {
    const p = m.points.items;
    const faces = m.triangles.items;
    const lines = m.lines.items;
    if (p.len > mesh.max_points or faces.len > mesh.max_triangles or lines.len > mesh.max_lines) return error.CadTooLarge;
    if (faces.len == 0 and lines.len == 0) return error.InvalidCad;
    var r: Report = .{
        .points = p.len,
        .triangles = faces.len,
        .lines = lines.len,
        .bounds = .{ @splat(std.math.inf(f64)), @splat(-std.math.inf(f64)) },
        .extent = undefined,
        .fingerprint = undefined,
    };
    for (faces) |f| try include(&r, p, &f.v);
    for (lines) |l| try include(&r, p, &l.v);
    r.extent = mesh.sub(r.bounds[1], r.bounds[0]);

    var hash: u64 = 0;
    for (lines) |l| hash +%= primitive(p, l.v);
    if (faces.len != 0) {
        const ids = try weld(gpa, p);
        defer gpa.free(ids);
        const edges = try gpa.alloc(u64, faces.len * 3);
        defer gpa.free(edges);
        var count: usize = 0;
        // Local reference to avoid cancellation far from the origin.
        const origin = p[faces[0].v[0]];
        var six_volume: f64 = 0;
        for (faces) |f| {
            hash +%= primitive(p, f.v);
            const a = p[f.v[0]];
            const normal = mesh.cross(mesh.sub(p[f.v[1]], a), mesh.sub(p[f.v[2]], a));
            const twice_area = @sqrt(mesh.dot(normal, normal));
            if (twice_area == 0) {
                r.degenerates += 1;
                continue;
            }
            r.surface_area += twice_area / 2;
            six_volume += mesh.dot(mesh.sub(a, origin), normal);
            for (f.v, 0..) |i, k| {
                const u = ids[i];
                const v = ids[f.v[(k + 1) % 3]];
                // Mesh indices fit in 22 bits. Reserve the low bit for direction.
                edges[count] = (@as(u64, @min(u, v)) << 32) | (@as(u64, @max(u, v)) << 1) | @intFromBool(u > v);
                count += 1;
            }
        }
        std.mem.sortUnstable(u64, edges[0..count], {}, std.sort.asc(u64));
        var i: usize = 0;
        while (i < count) {
            const start = i;
            while (i < count and edges[i] >> 1 == edges[start] >> 1) i += 1;
            switch (i - start) {
                1 => r.boundary_edges += 1,
                2 => if (edges[start] == edges[start + 1]) {
                    r.winding_conflicts += 1;
                },
                else => r.nonmanifold_edges += 1,
            }
        }
        if (m.skipped_faces == 0 and r.degenerates == 0 and r.boundary_edges == 0 and
            r.nonmanifold_edges == 0 and r.winding_conflicts == 0 and six_volume != 0)
            r.volume = @abs(six_volume) / 6;
    }
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &bytes, hash, .big);
    r.fingerprint = std.fmt.bytesToHex(bytes, .lower);
    return r;
}

test "weld triangle soup far from origin; reject incomplete or inconsistent volume" {
    const gpa = std.testing.allocator;
    var m = mesh.Mesh.init(gpa);
    defer m.deinit();
    const corners = [_]Vec{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 0, 2, 0 }, .{ 0, 0, 3 } };
    for ([_][3]u32{ .{ 0, 2, 1 }, .{ 0, 1, 3 }, .{ 0, 3, 2 }, .{ 1, 2, 3 } }) |face| {
        var v: [3]u32 = undefined;
        for (face, &v) |i, *j| j.* = try m.point(mesh.add(corners[i], @splat(1e12)));
        try m.triangle(v, null);
    }
    const r = try inspect(gpa, &m);
    try std.testing.expectEqual(12, r.points);
    try std.testing.expectEqual(1, r.volume.?);
    try std.testing.expectEqual(9, r.surface_area);
    try std.testing.expectEqual(0, r.boundary_edges);
    m.skipped_faces = 1;
    try std.testing.expect((try inspect(gpa, &m)).volume == null);
    m.skipped_faces = 0;
    std.mem.reverse(u32, &m.triangles.items[0].v);
    const flipped = try inspect(gpa, &m);
    try std.testing.expectEqual(r.fingerprint, flipped.fingerprint);
    try std.testing.expectEqual(3, flipped.winding_conflicts);
    try std.testing.expect(flipped.volume == null);
    try m.triangle(.{ 0, 1, 2 }, null);
    const duplicate = try inspect(gpa, &m);
    try std.testing.expectEqual(3, duplicate.nonmanifold_edges);
    try std.testing.expect(duplicate.volume == null);
}

test "lines and faces ignore unused points, signed zero, order and colors" {
    const gpa = std.testing.allocator;
    var m = mesh.Mesh.init(gpa);
    defer m.deinit();
    try std.testing.expectError(error.InvalidCad, inspect(gpa, &m));
    for ([_]Vec{ .{ -0.0, 0, 0 }, .{ 0, 1, 0 }, .{ 2, 0, 0 }, .{ 0, 0, -3 }, @splat(99) }) |p| _ = try m.point(p);
    try m.line(.{ 2, 3 }, null);
    const wire = try inspect(gpa, &m);
    try std.testing.expectEqual(Vec{ 2, 0, 3 }, wire.extent);
    try std.testing.expect(wire.volume == null);
    try m.triangle(.{ 0, 1, 2 }, null);
    try m.triangle(.{ 0, 0, 1 }, null);
    const r = try inspect(gpa, &m);
    try std.testing.expectEqual(Vec{ 2, 1, 3 }, r.extent);
    try std.testing.expectEqual(1, r.degenerates);
    try std.testing.expectEqual(3, r.boundary_edges);
    try std.testing.expect(r.volume == null);
    try std.testing.expectEqual(1, r.surface_area);
    const json = try std.json.Stringify.valueAlloc(gpa, r, .{});
    defer gpa.free(json);
    try std.testing.expect(std.mem.indexOf(u8, json, &r.fingerprint) != null);
    m.points.items[0][0] = 0;
    std.mem.reverse(mesh.Triangle, m.triangles.items);
    m.lines.items[0] = .{ .v = .{ 3, 2 }, .color = .{ 1, 2, 3 } };
    try std.testing.expectEqual(r.fingerprint, (try inspect(gpa, &m)).fingerprint);
    m.points.items[3][2] = -4;
    try std.testing.expect(!std.mem.eql(u8, &r.fingerprint, &(try inspect(gpa, &m)).fingerprint));
}
