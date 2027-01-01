//! Origin-centered primitives in the XY plane or around the Z axis.
const std = @import("std");
const mesh = @import("mesh.zig");
const Allocator = std.mem.Allocator;

pub const Options = struct {
    op: []const u8,
    id: []const u8,
    size: f64 = 2,
    radius: f64 = 1,
    radius2: f64 = 0,
    depth: f64 = 2,
    segments: u32 = 32,
    subdivisions: u32 = 2,
    fill: enum { none, ngon, fan } = .none,
    rings: u32 = 16,
    minor_radius: f64 = 0.25,
    x_segments: u32 = 1,
    y_segments: u32 = 1,
};

const Kind = enum { cube, plane, grid, sphere, uv_sphere, cylinder, cone, torus, circle, icosphere };

/// All allocations live in the caller's arena. Only shape-specific options apply.
pub fn create(a: Allocator, options: Options) !mesh.Mesh {
    const o = options;
    if (o.id.len == 0) return error.InvalidOperation;
    const kind = std.meta.stringToEnum(Kind, o.op) orelse return error.InvalidOperation;
    switch (kind) {
        .cube, .plane, .grid => {
            try dimension(o.size);
            return switch (kind) {
                .cube => cube(a, o.size / 2),
                .plane => grid(a, o.size, 1, 1),
                else => grid(a, o.size, o.x_segments, o.y_segments),
            };
        },
        else => {
            try dimension(o.radius);
            if (o.segments < 3) return error.InvalidSegments;
            return switch (kind) {
                .sphere, .uv_sphere => sphere(a, o),
                .torus => torus(a, o),
                .circle => circle(a, o),
                .icosphere => icosphere(a, o),
                else => cylinder(a, o, if (kind == .cone) o.radius2 else o.radius),
            };
        },
    }
}

fn circle(a: Allocator, o: Options) !mesh.Mesh {
    const n = o.segments;
    if (n > 1_000_000) return error.MeshTooLarge;
    const first: u32 = @intFromBool(o.fill == .fan);
    const vertices = try a.alloc(mesh.Vec, n + first);
    if (first == 1) vertices[0] = @splat(0);
    const edges = try a.alloc(mesh.Edge, n);
    const faces = try a.alloc(mesh.Face, switch (o.fill) {
        .none => @as(u32, 0),
        .fan => n,
        .ngon => 1,
    });
    const loop = try a.alloc(u32, n);
    const triangles = if (first == 1) try a.alloc([3]u32, n) else null;
    for (0..n) |index| {
        const i: u32 = @intCast(index);
        const v = i + first;
        const next = (i + 1) % n + first;
        vertices[v] = radial(-std.math.tau * fraction(i, n), o.radius, 0);
        edges[i] = .{ v, next };
        loop[i] = v;
        if (triangles) |tri| {
            tri[i] = .{ 0, v, next };
            faces[i] = &tri[i];
        }
    }
    if (o.fill == .ngon) faces[0] = loop;
    return mesh.validate(a, .{ .vertices = vertices, .faces = faces, .edges = edges });
}

/// Base poles, staggered latitude rings and winding observed via the 5.0.1
/// primitive probe. Each pass splits an edge exactly once across both faces.
fn icosphere(a: Allocator, o: Options) !mesh.Mesh {
    if (o.subdivisions < 1 or o.subdivisions > 9) return error.InvalidSubdivisions;
    const initial = [_]mesh.Vec{ .{ 0, 0, -1 }, .{ 0.7236, -0.52572, -0.447215 }, .{ -0.276385, -0.85064, -0.447215 }, .{ -0.894425, 0, -0.447215 }, .{ -0.276385, 0.85064, -0.447215 }, .{ 0.7236, 0.52572, -0.447215 }, .{ 0.276385, -0.85064, 0.447215 }, .{ -0.7236, -0.52572, 0.447215 }, .{ -0.7236, 0.52572, 0.447215 }, .{ 0.276385, 0.85064, 0.447215 }, .{ 0.894425, 0, 0.447215 }, .{ 0, 0, 1 } };
    var count: usize = 20;
    for (1..o.subdivisions) |_| count *= 4;
    const vertices = try a.alloc(mesh.Vec, count / 2 + 2);
    @memcpy(vertices[0..initial.len], &initial);
    var used = initial.len;
    const Tri = [3]u32;
    var triangles = try a.alloc(Tri, 20);
    for (0..5) |k| {
        const i: u32 = @intCast(k);
        const p = i + 1;
        const next = (i + 1) % 5 + 1;
        const q = p + 5;
        const prev = (i + 4) % 5 + 6;
        triangles[i] = .{ 0, p, next };
        triangles[i + 5] = .{ next, p, q };
        triangles[i + 10] = .{ p, prev, q };
        triangles[i + 15] = .{ q, prev, 11 };
    }
    for (1..o.subdivisions) |_| {
        var mid: std.AutoHashMapUnmanaged(mesh.Edge, u32) = .empty;
        defer mid.deinit(a);
        const split = try a.alloc(Tri, triangles.len * 4);
        for (triangles, 0..) |tri, i| {
            var centers: Tri = undefined;
            for (tri, 0..) |v, j| {
                const w = tri[(j + 1) % 3];
                const entry = try mid.getOrPut(a, .{ @min(v, w), @max(v, w) });
                if (!entry.found_existing) {
                    var sum: mesh.Vec = undefined;
                    var len: f64 = 0;
                    for (0..3) |c| {
                        sum[c] = vertices[v][c] + vertices[w][c];
                        len += sum[c] * sum[c];
                    }
                    for (&sum) |*x| x.* /= @sqrt(len);
                    entry.value_ptr.* = @intCast(used);
                    vertices[used] = sum;
                    used += 1;
                }
                centers[j] = entry.value_ptr.*;
            }
            for (tri, 0..) |v, j| split[i * 4 + j] = .{ v, centers[j], centers[(j + 2) % 3] };
            split[i * 4 + 3] = centers;
        }
        triangles = split;
    }
    std.debug.assert(used == vertices.len);
    for (vertices) |*v| for (v) |*x| {
        x.* *= o.radius;
    };
    const faces = try a.alloc(mesh.Face, triangles.len);
    for (faces, triangles) |*f, *t| f.* = t;
    return mesh.init(a, vertices, faces);
}

test "icosphere shares edges and circle fans wind upwards" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = try create(a, .{ .op = "icosphere", .id = "i", .subdivisions = 3 });
    try std.testing.expectEqual(162, m.vertices.len);
    try std.testing.expectEqual(480, m.edges.len);
    for (m.faces) |f| {
        const n = mesh.normal(m.vertices, f);
        const v = m.vertices[f[0]];
        try std.testing.expect(n[0] * v[0] + n[1] * v[1] + n[2] * v[2] > 0);
    }
    const c = try create(a, .{ .op = "circle", .id = "c", .fill = .fan, .segments = 7 });
    try std.testing.expectEqual(14, c.edges.len);
    try std.testing.expectEqual(1.0, mesh.normal(c.vertices, c.faces[0])[2]);
}

fn dimension(v: f64) !void {
    if (!(v > 0 and v <= 1e50)) return error.InvalidSize;
}

fn fraction(i: u32, count: u32) f64 {
    return @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(count));
}

// Each face takes a slice of one shared corner buffer.
const Builder = struct {
    vertices: []mesh.Vec,
    faces: []mesh.Face,
    remaining: []u32,
    count: usize = 0,

    fn init(a: Allocator, vertices: u64, faces: u64) !Builder {
        if (vertices > 4_000_000 or faces > 4_000_000) return error.MeshTooLarge;
        // Closed meshes here have at most four corners per face on average,
        // except capped cylinders, which supply separate cap slices.
        return .{
            .vertices = try a.alloc(mesh.Vec, @intCast(vertices)),
            .faces = try a.alloc(mesh.Face, @intCast(faces)),
            .remaining = try a.alloc(u32, @intCast(faces * 4)),
        };
    }

    fn append(b: *Builder, face: mesh.Face) void {
        b.faces[b.count] = face;
        b.count += 1;
    }

    fn polygon(b: *Builder, indices: mesh.Face) void {
        const face = b.remaining[0..indices.len];
        @memcpy(face, indices);
        b.remaining = b.remaining[indices.len..];
        b.append(face);
    }

    fn finish(b: Builder, a: Allocator) !mesh.Mesh {
        std.debug.assert(b.count == b.faces.len);
        return mesh.init(a, b.vertices, b.faces);
    }
};

fn cube(a: Allocator, half: f64) !mesh.Mesh {
    const vertices = try a.alloc(mesh.Vec, 8);
    for (vertices, 0..) |*v, i| {
        for (v, [_]usize{ 4, 2, 1 }) |*component, bit| component.* = if (i & bit == 0) -half else half;
    }
    return mesh.init(a, vertices, &.{
        &.{ 0, 1, 3, 2 }, &.{ 2, 3, 7, 6 }, &.{ 6, 7, 5, 4 },
        &.{ 4, 5, 1, 0 }, &.{ 2, 6, 4, 0 }, &.{ 7, 3, 1, 5 },
    });
}

fn grid(a: Allocator, size: f64, x: u32, y: u32) !mesh.Mesh {
    if (x == 0 or y == 0) return error.InvalidSegments;
    const cells = @as(u64, x) * y;
    if (cells > 4_000_000) return error.MeshTooLarge;
    var b = try Builder.init(a, cells + x + y + 1, cells);
    const stride = x + 1;
    for (b.vertices, 0..) |*v, index| {
        const i: u32 = @intCast(index);
        const col = i % stride;
        const row = i / stride;
        v.* = .{ size * (fraction(col, x) - 0.5), size * (fraction(row, y) - 0.5), 0 };
        if (col < x and row < y) b.polygon(&.{ i, i + 1, i + stride + 1, i + stride });
    }
    return b.finish(a);
}

// Longitude starts at +Y and advances clockwise when viewed from +Z.
fn radial(angle: f64, radius: f64, z: f64) mesh.Vec {
    return .{ radius * @sin(angle), radius * @cos(angle), z };
}

fn sphere(a: Allocator, o: Options) !mesh.Mesh {
    const n = o.segments;
    if (o.rings < 2) return error.InvalidSegments;
    const faces = @as(u64, n) * o.rings;
    var b = try Builder.init(a, faces - n + 2, faces);
    const south: u32 = @intCast(b.vertices.len - 1);
    b.vertices[0] = .{ 0, 0, o.radius };
    b.vertices[south] = .{ 0, 0, -o.radius };
    var row: u32 = 1;
    while (row < o.rings) : (row += 1) {
        const theta = std.math.pi * fraction(row, o.rings);
        const first = 1 + (row - 1) * n;
        var col: u32 = 0;
        while (col < n) : (col += 1) {
            const i = first + col;
            const j = first + (col + 1) % n;
            b.vertices[i] = radial(std.math.tau * fraction(col, n), o.radius * @sin(theta), o.radius * @cos(theta));
            if (row == 1) b.polygon(&.{ 0, j, i });
            if (row == o.rings - 1) b.polygon(&.{ south, i, j }) else b.polygon(&.{ i, j, j + n, i + n });
        }
    }
    return b.finish(a);
}

fn cylinder(a: Allocator, o: Options, top: f64) !mesh.Mesh {
    try dimension(o.depth);
    if (top != 0) try dimension(top);
    const n = o.segments;
    const pointed = top == 0;
    const stride: u32 = if (pointed) 1 else 2;
    const caps: u32 = stride;
    var b = try Builder.init(a, @as(u64, n) * stride + @intFromBool(pointed), @as(u64, n) + caps);
    const half = o.depth / 2;
    if (pointed) b.vertices[n] = .{ 0, 0, half };
    const bottom = try a.alloc(u32, n);
    const upper = try a.alloc(u32, if (pointed) 0 else n);
    var col: u32 = 0;
    while (col < n) : (col += 1) {
        const angle = std.math.tau * fraction(col, n);
        const i = col * stride;
        const j = (col + 1) % n * stride;
        b.vertices[i] = radial(angle, o.radius, -half);
        bottom[col] = i;
        if (pointed) {
            b.polygon(&.{ i, n, j });
        } else {
            b.vertices[i + 1] = radial(angle, top, half);
            upper[n - 1 - col] = i + 1;
            b.polygon(&.{ i, i + 1, j + 1, j });
        }
    }
    b.append(bottom);
    if (!pointed) b.append(upper);
    return b.finish(a);
}

fn torus(a: Allocator, o: Options) !mesh.Mesh {
    const n = o.segments;
    const m = o.rings;
    if (m < 3) return error.InvalidSegments;
    try dimension(o.minor_radius);
    if (o.minor_radius >= o.radius or o.radius + o.minor_radius > 1e50) return error.InvalidSize;
    const count = @as(u64, n) * m;
    var b = try Builder.init(a, count, count);
    var major: u32 = 0;
    while (major < n) : (major += 1) {
        const angle = std.math.tau * fraction(major, n);
        const i = major * m;
        const j = (major + 1) % n * m;
        var minor: u32 = 0;
        while (minor < m) : (minor += 1) {
            const t = std.math.tau * fraction(minor, m);
            const r = o.radius + o.minor_radius * @cos(t);
            b.vertices[i + minor] = .{ r * @cos(angle), r * @sin(angle), o.minor_radius * @sin(t) };
            const next = (minor + 1) % m;
            b.polygon(&.{ i + minor, j + minor, j + next, i + next });
        }
    }
    return b.finish(a);
}

test "cube order, plane and grid cells" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const box = try create(a, .{ .op = "cube", .id = "box", .size = 4 });
    try std.testing.expectEqual(mesh.Vec{ -2, 2, -2 }, box.vertices[2]);
    try std.testing.expectEqualSlices(u32, &.{ 7, 3, 1, 5 }, box.faces[5]);
    const plane = try create(a, .{ .op = "plane", .id = "p" });
    try std.testing.expectEqualSlices(u32, &.{ 0, 1, 3, 2 }, plane.faces[0]);
    const g = try create(a, .{ .op = "grid", .id = "g", .x_segments = 2, .y_segments = 3 });
    try std.testing.expectEqual(12, g.vertices.len);
    try std.testing.expectEqual(17, g.edges.len);
    try std.testing.expectEqual(6, g.faces.len);
    try std.testing.expectEqual(mesh.Vec{ 0, 1, 0 }, g.vertices[10]);
    for (try g.normals(a)) |normal| try std.testing.expectEqual(mesh.Vec{ 0, 0, 1 }, normal);
}

test "closed solids have outward winding, shared poles and polygon caps" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "sphere", "sphere", "cylinder", "cone", "cone" }, [_]u32{ 2, 3, 3, 3, 3 }, [_]f64{ 0, 0, 0, 0, 0.5 }, [_]usize{ 6, 10, 8, 5, 8 }, [_]usize{ 8, 12, 6, 5, 6 }) |op, rings, top, nv, nf| {
        const s = try create(a, .{ .op = op, .id = "s", .segments = 4, .rings = rings, .radius2 = top });
        try std.testing.expectEqual(nv, s.vertices.len);
        try std.testing.expectEqual(nf, s.faces.len);
        try std.testing.expectEqual(nv + nf - 2, s.edges.len);
        for (s.faces, try s.normals(a)) |f, normal| {
            const p = s.vertices[f[0]];
            try std.testing.expect(p[0] * normal[0] + p[1] * normal[1] + p[2] * normal[2] > 0);
        }
    }
    const c = try create(a, .{ .op = "cylinder", .id = "c", .segments = 7 });
    try std.testing.expectEqual(mesh.Vec{ 0, 1, -1 }, c.vertices[0]);
    try std.testing.expectEqual(7, c.faces[7].len);
    try std.testing.expectEqual(7, c.faces[8].len);
}

test "torus wraps both seams and starts on positive X" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const t = try create(arena.allocator(), .{ .op = "torus", .id = "t", .segments = 4, .rings = 3 });
    try std.testing.expectEqual(12, t.vertices.len);
    try std.testing.expectEqual(24, t.edges.len);
    try std.testing.expectEqual(mesh.Vec{ 1.25, 0, 0 }, t.vertices[0]);
    try std.testing.expectEqualSlices(u32, &.{ 11, 2, 0, 9 }, t.faces[11]);
    try std.testing.expect(mesh.normal(t.vertices, t.faces[0])[0] > 0);
}

test "reject invalid dimensions and counts before allocation" {
    const a = std.testing.allocator;
    const max = std.math.maxInt(u32);
    try std.testing.expectError(error.MeshTooLarge, create(a, .{ .op = "grid", .id = "g", .x_segments = max, .y_segments = max }));
    try std.testing.expectError(error.MeshTooLarge, create(a, .{ .op = "sphere", .id = "s", .segments = max, .rings = max }));
    try std.testing.expectError(error.MeshTooLarge, create(a, .{ .op = "cone", .id = "c", .segments = max }));
    try std.testing.expectError(error.InvalidSegments, create(a, .{ .op = "sphere", .id = "s", .rings = 1 }));
    try std.testing.expectError(error.InvalidSegments, create(a, .{ .op = "torus", .id = "t", .segments = 2 }));
    try std.testing.expectError(error.InvalidSize, create(a, .{ .op = "cone", .id = "c", .radius2 = std.math.nan(f64) }));
    try std.testing.expectError(error.InvalidSize, create(a, .{ .op = "cube", .id = "c", .size = 0 }));
}
