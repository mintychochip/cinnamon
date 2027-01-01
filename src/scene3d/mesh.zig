//! Arena-owned immutable indexed mesh. Corner data follows polygon loop order.
const std = @import("std");
const Allocator = std.mem.Allocator;
pub const Vec = [3]f64;
pub const Matrix = [4][4]f64;
pub const Face = []const u32;
pub const Edge = [2]u32;
pub const UV = [2]f64;
pub const Attribute = struct { name: []const u8, domain: enum { point, face, corner }, values: []const f64 };
pub const Mesh = struct {
    vertices: []const Vec,
    faces: []const Face,
    edges: []const Edge = &.{},
    uvs: ?[]const UV = null,
    attributes: ?[]const Attribute = null,

    pub fn normals(self: Mesh, a: Allocator) ![]Vec {
        const result = try a.alloc(Vec, self.faces.len);
        for (self.faces, result) |f, *n| n.* = normal(self.vertices, f);
        return result;
    }
};

pub fn normal(vertices: []const Vec, f: Face) Vec {
    var n: Vec = @splat(0);
    var prev = vertices[f[f.len - 1]];
    for (f) |i| {
        const p = vertices[i];
        for (0..3) |j| {
            const x = (j + 1) % 3;
            const y = (j + 2) % 3;
            n[j] += (prev[x] - p[x]) * (prev[y] + p[y]);
        }
        prev = p;
    }
    const length = @sqrt(n[0] * n[0] + n[1] * n[1] + n[2] * n[2]);
    if (length > 0) for (&n) |*v| {
        v.* /= length;
    };
    return n;
}

fn less(_: void, x: Edge, y: Edge) bool {
    return x[0] < y[0] or (x[0] == y[0] and x[1] < y[1]);
}

pub fn init(a: Allocator, vertices: []const Vec, faces: []const Face) !Mesh {
    return validate(a, .{ .vertices = vertices, .faces = faces });
}

/// Preserve loose edges; infer all polygon boundaries and remove duplicates.
pub fn validate(a: Allocator, mesh: Mesh) !Mesh {
    if (mesh.vertices.len > 4_000_000 or mesh.faces.len > 4_000_000) return error.MeshTooLarge;
    for (mesh.vertices) |v| for (v) |x| if (!std.math.isFinite(x) or @abs(x) > 1e50) return error.InvalidVertex;
    var edges: std.AutoHashMapUnmanaged(Edge, void) = .empty;
    for (mesh.edges) |e| {
        if (e[0] == e[1] or @max(e[0], e[1]) >= mesh.vertices.len) return error.InvalidEdge;
        try edges.put(a, .{ @min(e[0], e[1]), @max(e[0], e[1]) }, {});
    }
    var count: usize = 0;
    const seen = try a.alloc(usize, mesh.vertices.len);
    @memset(seen, 0);
    for (mesh.faces, 1..) |face, k| {
        if (face.len < 3) return error.InvalidFace;
        count += face.len;
        if (count > 16_000_000) return error.MeshTooLarge;
        var prev = face[face.len - 1];
        for (face) |i| {
            if (i >= seen.len or seen[i] == k) return error.InvalidFace;
            seen[i] = k;
            try edges.put(a, .{ @min(i, prev), @max(i, prev) }, {});
            prev = i;
        }
    }
    if (mesh.uvs) |uvs| {
        if (uvs.len != count) return error.InvalidUV;
        for (uvs) |uv| for (uv) |v| if (!std.math.isFinite(v)) return error.InvalidUV;
    }
    if (mesh.attributes) |attrs| {
        var names: std.StringHashMapUnmanaged(void) = .empty;
        for (attrs) |attr| {
            if (attr.name.len == 0 or (try names.getOrPut(a, attr.name)).found_existing) return error.InvalidAttribute;
            const n = switch (attr.domain) {
                .point => mesh.vertices.len,
                .face => mesh.faces.len,
                .corner => count,
            };
            if (attr.values.len != n) return error.InvalidAttribute;
            for (attr.values) |v| if (!std.math.isFinite(v)) return error.InvalidAttribute;
        }
    }
    const sorted = try a.alloc(Edge, edges.count());
    var it = edges.keyIterator();
    for (sorted) |*e| e.* = it.next().?.*;
    std.mem.sort(Edge, sorted, {}, less);
    var result = mesh;
    result.edges = sorted;
    return result;
}

test "arbitrary polygon boundaries, normals and attribute validation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var m = try init(a, &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 1, 1, 0 }, .{ 0, 1, 0 } }, &.{ &.{ 0, 1, 2 }, &.{ 0, 2, 3 } });
    try std.testing.expectEqual(5, m.edges.len);
    try std.testing.expectEqual(Vec{ 0, 0, 1 }, (try m.normals(a))[0]);
    m.attributes = &.{.{ .name = "weight", .domain = .point, .values = &.{1} }};
    try std.testing.expectError(error.InvalidAttribute, validate(a, m));
    try std.testing.expectError(error.InvalidFace, init(a, m.vertices, &.{&.{ 0, 1, 8 }}));
}
