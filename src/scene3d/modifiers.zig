//! Local-space operations on arena-owned meshes. No implicit welding or clipping.
const std = @import("std");
const Allocator = std.mem.Allocator;

const mesh = @import("mesh.zig");
const triangulation = @import("triangulation.zig");
const Mesh = mesh.Mesh;
const Vec = mesh.Vec;
const Face = mesh.Face;
const Edge = mesh.Edge;

pub const Options = struct {
    op: []const u8,
    id: []const u8,
    axis: []const u8 = "X",
    offset: Vec = .{ 2, 0, 0 },
    count: u32 = 2,
    thickness: f64 = 0.1,
    distance: f64 = 0.001,
    levels: u32 = 1,
    quad_method: enum { fixed, fixed_alternate, shortest_diagonal, longest_diagonal } = .fixed,
    ngon_method: enum { beauty, clip } = .beauty,
    min_vertices: u32 = 4,
};

fn corners(m: Mesh) usize {
    var n: usize = 0;
    for (m.faces) |f| n += f.len;
    return n;
}

fn limits(m: Mesh, points: usize, faces: usize, loops: usize) !void {
    if (points > 4_000_000 or faces > 4_000_000 or loops > 16_000_000) return error.MeshTooLarge;
    var values: usize = 0;
    for (m.attributes orelse &.{}) |attr| {
        values += switch (attr.domain) {
            .point => points,
            .face => faces,
            .corner => loops,
        };
        if (values > 32_000_000) return error.MeshTooLarge;
    }
}

fn mapped(comptime T: type, a: Allocator, src: []const T, indices: []const u32) ![]T {
    const out = try a.alloc(T, indices.len);
    for (out, indices) |*v, i| v.* = src[i];
    return out;
}

/// Each output face/corner identifies its source, including reversed loops and rims.
const Copies = struct {
    vertices: []Vec,
    faces: []Face,
    face_src: []u32,
    corner_src: []u32,
    loop_count: usize,

    fn init(a: Allocator, m: Mesh, n: usize, rims: usize) !Copies {
        const nv = m.vertices.len * n;
        const nf = m.faces.len * n + rims;
        const nc = corners(m) * n + rims * 4;
        try limits(m, nv, nf, nc);
        return .{
            .vertices = try a.alloc(Vec, nv),
            .faces = try a.alloc(Face, nf),
            .face_src = try a.alloc(u32, nf),
            .corner_src = try a.alloc(u32, nc),
            .loop_count = corners(m),
        };
    }

    fn layer(self: Copies, a: Allocator, m: Mesh, k: usize, reverse: bool) !void {
        const base = k * m.vertices.len;
        @memcpy(self.vertices[base..][0..m.vertices.len], m.vertices);
        var start: usize = 0;
        for (m.faces, 0..) |face, i| {
            const fi = k * m.faces.len + i;
            self.face_src[fi] = @intCast(i);
            const f = try a.alloc(u32, face.len);
            self.faces[fi] = f;
            for (f, 0..) |*v, j| {
                const src = if (reverse) face.len - 1 - j else j;
                v.* = @intCast(face[src] + base);
                self.corner_src[k * self.loop_count + start + j] = @intCast(start + src);
            }
            start += face.len;
        }
    }

    fn finish(self: Copies, a: Allocator, m: Mesh, edges: []const Edge) !Mesh {
        var out: Mesh = .{ .vertices = self.vertices, .faces = self.faces, .edges = edges };
        if (m.uvs) |uvs| out.uvs = try mapped(mesh.UV, a, uvs, self.corner_src);
        if (m.attributes) |attrs| {
            const result = try a.dupe(mesh.Attribute, attrs);
            for (result) |*attr| switch (attr.domain) {
                .point => {
                    const values = try a.alloc(f64, self.vertices.len);
                    for (values, 0..) |*v, i| v.* = attr.values[i % attr.values.len];
                    attr.values = values;
                },
                .face => attr.values = try mapped(f64, a, attr.values, self.face_src),
                .corner => attr.values = try mapped(f64, a, attr.values, self.corner_src),
            };
            out.attributes = result;
        }
        return mesh.validate(a, out);
    }
};

fn squaredDistance(p: Vec, q: Vec) f64 {
    var total: f64 = 0;
    for (p, q) |x, y| total += (x - y) * (x - y);
    return total;
}

// Retain the original face slots, appending the extra triangles of each
// split face. Quads use the quad methods; larger planar faces use
// triangulation.polygon with the n-gon method.
fn triangulate(a: Allocator, m: Mesh, options: Options) !Mesh {
    if (options.min_vertices < 4) return error.InvalidMinimum;
    const ngons = try a.alloc(?[][3]u32, m.faces.len);
    @memset(ngons, null);
    var extra: usize = 0;
    var added_corners: usize = 0;
    for (m.faces, 0..) |f, i| {
        if (f.len < options.min_vertices or f.len < 4) continue;
        if (f.len > 4)
            ngons[i] = try triangulation.polygon(a, m.vertices, f, options.ngon_method == .beauty);
        extra += f.len - 3;
        added_corners += 2 * f.len - 6;
    }
    if (extra == 0) return m;
    const nf = m.faces.len + extra;
    const nc = corners(m) + added_corners;
    try limits(m, m.vertices.len, nf, nc);
    const out = Copies{
        .vertices = try a.dupe(Vec, m.vertices),
        .faces = try a.alloc(Face, nf),
        .face_src = try a.alloc(u32, nf),
        .corner_src = try a.alloc(u32, nc),
        .loop_count = 0,
    };
    var tail = m.faces.len;
    var tail_dst = nc - 3 * extra;
    var src: usize = 0;
    var dst: usize = 0;
    for (m.faces, 0..) |f, i| {
        defer src += f.len;
        out.face_src[i] = @intCast(i);
        if (f.len < options.min_vertices) {
            out.faces[i] = f;
            for (0..f.len) |j| out.corner_src[dst + j] = @intCast(src + j);
            dst += f.len;
            continue;
        }
        if (ngons[i]) |tris| {
            for (tris, 0..) |local, t| {
                const slot = if (t == 0) i else blk: {
                    const s = tail;
                    tail += 1;
                    break :blk s;
                };
                const start = if (t == 0) dst else blk: {
                    const s = tail_dst;
                    tail_dst += 3;
                    break :blk s;
                };
                const tri = try a.alloc(u32, 3);
                for (local, 0..) |k, j| {
                    tri[j] = f[k];
                    out.corner_src[start + j] = @intCast(src + k);
                }
                out.faces[slot] = tri;
                out.face_src[slot] = @intCast(i);
            }
            dst += 3;
            continue;
        }
        const ac = squaredDistance(m.vertices[f[0]], m.vertices[f[2]]);
        const bd = squaredDistance(m.vertices[f[1]], m.vertices[f[3]]);
        const alternate = switch (options.quad_method) {
            .fixed => false,
            .fixed_alternate => true,
            .shortest_diagonal => ac >= bd,
            .longest_diagonal => ac <= bd,
        };
        for ([2]usize{ i, tail }, [2]usize{ dst, tail_dst }, [2][3]usize{ .{ 0, 2, 3 }, .{ 0, 1, 2 } }) |slot, start, indices| {
            const tri = try a.alloc(u32, 3);
            for (indices, 0..) |idx, j| {
                const k = (idx + @as(usize, @intFromBool(alternate))) % 4;
                tri[j] = f[k];
                out.corner_src[start + j] = @intCast(src + k);
            }
            out.faces[slot] = tri;
        }
        out.face_src[tail] = @intCast(i);
        tail += 1;
        tail_dst += 3;
        dst += 3;
    }
    return out.finish(a, m, m.edges);
}

test "triangulate chooses alternate diagonal on ties and preserves face and corner data" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m: Mesh = .{
        .vertices = &.{ .{ 0, 0, 0 }, .{ 4, 0, 0 }, .{ 4, 1, 0 }, .{ 0, 1, 0 }, .{ 5, 2, 0 } },
        .faces = &.{ &.{ 0, 1, 2, 3 }, &.{ 2, 1, 4 } },
        .attributes = &.{
            .{ .name = "face", .domain = .face, .values = &.{ 5, 6 } },
            .{ .name = "loop", .domain = .corner, .values = &.{ 0, 1, 2, 3, 4, 5, 6 } },
        },
    };
    inline for (.{ .shortest_diagonal, .longest_diagonal }) |method| {
        const out = try apply(a, m, .{ .op = "triangulate", .id = "test", .quad_method = method });
        try std.testing.expectEqualSlices(u32, &.{ 1, 3, 0 }, out.faces[0]);
        try std.testing.expectEqualSlices(f64, &.{ 5, 6, 5 }, out.attributes.?[0].values);
        try std.testing.expectEqualSlices(f64, &.{ 1, 3, 0, 4, 5, 6, 1, 2, 3 }, out.attributes.?[1].values);
    }
}

test "triangulate splits planar n-gons and beauty flips the L diagonal" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // L-shaped hexagon, area in the XY plane.
    const m: Mesh = .{
        .vertices = &.{ .{ 0, 0, 0 }, .{ 3, 0, 0 }, .{ 3, 1, 0 }, .{ 1, 1, 0 }, .{ 1, 3, 0 }, .{ 0, 3, 0 } },
        .faces = &.{&.{ 0, 1, 2, 3, 4, 5 }},
        .attributes = &.{
            .{ .name = "face", .domain = .face, .values = &.{7} },
            .{ .name = "loop", .domain = .corner, .values = &.{ 0, 1, 2, 3, 4, 5 } },
        },
    };
    const clip = try apply(a, m, .{ .op = "triangulate", .id = "t", .ngon_method = .clip });
    try std.testing.expectEqual(@as(usize, 4), clip.faces.len);
    try std.testing.expectEqualSlices(f64, &.{ 7, 7, 7, 7 }, clip.attributes.?[0].values);
    var seen: [6]bool = @splat(false);
    for (clip.faces, 0..) |f, fi| {
        try std.testing.expectEqual(@as(usize, 3), f.len);
        for (f, 0..) |v, j| {
            seen[v] = true;
            const corner = clip.attributes.?[1].values[fi * 3 + j];
            try std.testing.expectEqual(@as(f64, @floatFromInt(v)), corner);
        }
    }
    try std.testing.expectEqual([6]bool{ true, true, true, true, true, true }, seen);
    const has = struct {
        fn tri(faces: []const Face, want: [3]u32) bool {
            for (faces) |f| for (0..3) |k| {
                if (f[k] == want[0] and f[(k + 1) % 3] == want[1] and f[(k + 2) % 3] == want[2]) return true;
            };
            return false;
        }
    }.tri;
    try std.testing.expect(has(clip.faces, .{ 0, 2, 3 }));
    const beauty = try apply(a, m, .{ .op = "triangulate", .id = "t", .ngon_method = .beauty });
    try std.testing.expect(has(beauty.faces, .{ 1, 2, 3 }));
    try std.testing.expect(!has(beauty.faces, .{ 0, 2, 3 }));
    const untouched = try apply(a, m, .{ .op = "triangulate", .id = "t", .min_vertices = 7 });
    try std.testing.expectEqual(@as(usize, 1), untouched.faces.len);
}

fn copies(a: Allocator, m: Mesh, n: usize, axis: ?usize, offset: Vec) !Mesh {
    if (m.edges.len * n > 16_000_000) return error.MeshTooLarge;
    const out = try Copies.init(a, m, n, 0);
    const edges = try a.alloc(Edge, m.edges.len * n);
    for (0..n) |k| {
        try out.layer(a, m, k, axis != null and k != 0);
        const base: u32 = @intCast(k * m.vertices.len);
        for (m.edges, edges[k * m.edges.len ..][0..m.edges.len]) |e, *dest| dest.* = .{ e[0] + base, e[1] + base };
        if (k == 0) continue;
        for (out.vertices[base..][0..m.vertices.len]) |*v| {
            if (axis) |i| {
                v[i] = -v[i];
            } else {
                for (v, offset) |*x, delta| x.* += delta * @as(f64, @floatFromInt(k));
            }
        }
    }
    return out.finish(a, m, edges);
}

test "mirror reverses loops and corner data; array retains loose edges" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m: Mesh = .{
        .vertices = &.{ .{ 1, 0, 0 }, .{ 2, 0, 0 }, .{ 1, 1, 0 }, .{ 3, 0, 0 } },
        .faces = &.{&.{ 0, 1, 2 }},
        .edges = &.{.{ 1, 3 }},
        .uvs = &.{ .{ 0, 0 }, .{ 1, 0 }, .{ 0, 1 } },
        .attributes = &.{.{ .name = "c", .domain = .corner, .values = &.{ 1, 2, 3 } }},
    };
    const mirror = try apply(a, m, .{ .op = "mirror", .id = "m", .axis = "x" });
    try std.testing.expectEqual(Vec{ -1, 0, 0 }, mirror.vertices[4]);
    try std.testing.expectEqual(Vec{ 0, 0, 1 }, mesh.normal(mirror.vertices, mirror.faces[1]));
    try std.testing.expectEqual(m.uvs.?[2], mirror.uvs.?[3]);
    try std.testing.expectEqualSlices(f64, &.{ 1, 2, 3, 3, 2, 1 }, mirror.attributes.?[0].values);
    const array = try apply(a, m, .{ .op = "array", .id = "m", .count = 3, .offset = .{ 1, -1, 2 } });
    try std.testing.expectEqual(Vec{ 3, -2, 4 }, array.vertices[8]);
    try std.testing.expectEqual(12, array.edges.len);
}

pub fn apply(a: Allocator, m: Mesh, options: Options) !Mesh {
    if (options.id.len == 0) return error.InvalidId;
    if (m.edges.len > 16_000_000) return error.MeshTooLarge;
    const op = options.op;
    if (std.mem.eql(u8, op, "weld")) {
        return @import("topology.zig").apply(a, m, .{ .mode = .weld, .distance = options.distance });
    }
    var current = try mesh.validate(a, m);
    if (std.mem.eql(u8, op, "mirror")) {
        if (options.axis.len != 1) return error.InvalidAxis;
        const axis = std.ascii.toUpper(options.axis[0]);
        if (axis < 'X' or axis > 'Z') return error.InvalidAxis;
        return copies(a, current, 2, axis - 'X', @splat(0));
    }
    if (std.mem.eql(u8, op, "array")) {
        if (options.count == 0 or options.count > 10_000) return error.InvalidCount;
        for (options.offset) |x| if (!std.math.isFinite(x)) return error.InvalidOffset;
        return copies(a, current, options.count, null, options.offset);
    }
    if (std.mem.eql(u8, op, "triangulate")) return triangulate(a, current, options);
    if (std.mem.eql(u8, op, "solidify")) {
        if (!std.math.isFinite(options.thickness) or options.thickness == 0) return error.InvalidThickness;
        return solidify(a, current, options.thickness);
    }
    if (std.mem.eql(u8, op, "subdivision")) {
        if (options.levels > 6) return error.InvalidLevels;
        // Refuse exponential corner growth before building intermediate meshes.
        var loops = corners(current);
        for (0..options.levels) |_| {
            loops *= 4;
            try limits(current, current.vertices.len, loops / 4, loops);
        }
        for (0..options.levels) |_| current = try subdivide(a, current);
        return current;
    }
    return error.UnsupportedModifier;
}

const none = std.math.maxInt(u32);
const Side = struct {
    face: u32 = none,
    from: u32 = undefined,
    to: u32 = undefined,
    first: u32 = undefined,
    second: u32 = undefined,
    paired: bool = false,
};
const Fan = struct { start: u32 = none, degree: u32 = 0, boundary: bool = false };

/// Corner indices follow flattened face order. Across each interior edge,
/// link the two incident corners at each endpoint to walk a vertex fan.
const Surface = struct {
    sides: []Side,
    fans: []Fan,
    edge_at: []u32,
    rims: usize = 0,

    fn init(a: Allocator, m: Mesh) !Surface {
        if (m.faces.len == 0) return error.EmptySurface;
        var lookup: std.AutoHashMapUnmanaged(Edge, u32) = .empty;
        for (m.edges, 0..) |e, i| try lookup.put(a, e, @intCast(i));
        const n = corners(m);
        var s: Surface = .{
            .sides = try a.alloc(Side, m.edges.len),
            .fans = try a.alloc(Fan, m.vertices.len),
            .edge_at = try a.alloc(u32, n),
        };
        @memset(s.sides, .{});
        @memset(s.fans, .{});
        const next = try a.alloc(u32, n);
        @memset(next, none);
        var start: usize = 0;
        for (m.faces, 0..) |f, fi| {
            for (f, 0..) |v, j| {
                const k = (j + 1) % f.len;
                const w = f[k];
                const i: u32 = @intCast(start + j);
                const end: u32 = @intCast(start + k);
                const ei = lookup.get(.{ @min(v, w), @max(v, w) }).?;
                s.edge_at[i] = ei;
                const fan = &s.fans[v];
                fan.degree += 1;
                fan.start = i;
                const side = &s.sides[ei];
                if (side.face == none) {
                    side.* = .{ .face = @intCast(fi), .from = v, .to = w, .first = i, .second = end };
                } else {
                    if (side.paired or side.from != w) return error.NonManifold;
                    side.paired = true;
                    next[side.first] = end;
                    next[i] = side.second;
                }
            }
            start += f.len;
        }
        for (s.sides) |side| {
            if (side.face == none) return error.LooseGeometry;
            if (!side.paired) {
                s.rims += 1;
                const fan = &s.fans[side.to];
                if (fan.boundary) return error.NonManifold;
                fan.boundary = true;
                fan.start = side.second;
            }
        }
        for (s.fans) |fan| {
            if (fan.degree == 0) return error.LooseGeometry;
            var i = fan.start;
            var count: u32 = 0;
            while (true) {
                count += 1;
                i = next[i];
                if (i == none or i == fan.start) break;
            }
            if (count != fan.degree or (i == none) != fan.boundary) return error.NonManifold;
        }
        return s;
    }
};

/// Positive thickness offsets the reversed shell inward; negative offsets
/// the forward shell outward. Rims inherit endpoint data from their parent.
fn solidify(a: Allocator, m: Mesh, thickness: f64) !Mesh {
    const s = try Surface.init(a, m);
    const out = try Copies.init(a, m, 2, s.rims);
    try out.layer(a, m, 0, false);
    try out.layer(a, m, 1, true);
    const normals = try a.alloc(Vec, m.vertices.len);
    @memset(normals, @splat(0));
    for (m.faces) |f| {
        const n = mesh.normal(m.vertices, f);
        if (std.meta.eql(n, Vec{ 0, 0, 0 })) return error.DegenerateFace;
        for (f) |v| {
            for (&normals[v], n) |*x, y| x.* += y;
        }
    }
    const base: u32 = @intCast(m.vertices.len);
    const first: usize = if (thickness > 0) base else 0;
    for (out.vertices[first..][0..base], normals) |*v, n| {
        const len = @sqrt(n[0] * n[0] + n[1] * n[1] + n[2] * n[2]);
        if (len < 1e-12) return error.DegenerateNormal;
        for (v, n) |*x, y| x.* -= thickness * (y / len);
    }
    var fi = 2 * m.faces.len;
    var ci = 2 * out.loop_count;
    for (s.sides) |side| {
        if (side.paired) continue;
        out.faces[fi] = try a.dupe(u32, &.{ side.to, side.from, side.from + base, side.to + base });
        out.face_src[fi] = side.face;
        out.corner_src[ci..][0..4].* = .{ side.second, side.first, side.first, side.second };
        fi += 1;
        ci += 4;
    }
    return out.finish(a, m, &.{});
}

fn add(comptime T: type, dest: *T, value: T, weight: f64) void {
    if (T == f64) {
        dest.* += value * weight;
    } else {
        for (dest, value) |*x, y| x.* += y * weight;
    }
}

fn fraction(n: usize) f64 {
    return 1 / @as(f64, @floatFromInt(n));
}

/// Point stencils: (F + 2R + (n-3)P)/n, or (6P + A + B)/8 on a boundary.
fn smooth(comptime T: type, a: Allocator, m: Mesh, s: Surface, src: []const T) ![]T {
    const nv = src.len;
    const nf = nv + m.edges.len;
    const out = try a.alloc(T, nf + m.faces.len);
    @memset(out, std.mem.zeroes(T));
    for (s.fans, 0..) |fan, i| {
        add(T, &out[i], src[i], if (fan.boundary) 0.75 else 1 - 3 * fraction(fan.degree));
    }
    for (m.edges, s.sides, 0..) |e, side, i| {
        for (e, 0..) |v, j| {
            add(T, &out[nv + i], src[v], if (side.paired) 0.25 else 0.5);
            const fan = s.fans[v];
            if (!side.paired) {
                add(T, &out[v], src[e[1 - j]], 0.125);
            } else if (!fan.boundary) {
                const r = fraction(fan.degree);
                for (e) |p| add(T, &out[v], src[p], r * r);
            }
        }
    }
    var ci: usize = 0;
    for (m.faces, out[nf..]) |f, *center| {
        for (f) |v| add(T, center, src[v], fraction(f.len));
        for (f) |v| {
            const ei = s.edge_at[ci];
            if (s.sides[ei].paired) add(T, &out[nv + ei], center.*, 0.25);
            const fan = s.fans[v];
            const r = fraction(fan.degree);
            if (!fan.boundary) add(T, &out[v], center.*, r * r);
            ci += 1;
        }
    }
    return out;
}

/// Face-local bilinear interpolation keeps UV seams split.
fn splitCorners(comptime T: type, a: Allocator, m: Mesh, src: []const T) ![]T {
    const out = try a.alloc(T, src.len * 4);
    @memset(out, std.mem.zeroes(T));
    var start: usize = 0;
    for (m.faces) |f| {
        const values = src[start..][0..f.len];
        var center = std.mem.zeroes(T);
        for (values) |x| add(T, &center, x, fraction(f.len));
        for (values, 0..) |x, j| {
            const quad = out[(start + j) * 4 ..][0..4];
            quad[0] = x;
            quad[2] = center;
            add(T, &quad[1], x, 0.5);
            add(T, &quad[1], values[(j + 1) % f.len], 0.5);
            add(T, &quad[3], x, 0.5);
            add(T, &quad[3], values[(j + f.len - 1) % f.len], 0.5);
        }
        start += f.len;
    }
    return out;
}

fn subdivide(a: Allocator, m: Mesh) !Mesh {
    const n = corners(m);
    const nv = m.vertices.len;
    const nf = nv + m.edges.len;
    try limits(m, nf + m.faces.len, n, 4 * n);
    const s = try Surface.init(a, m);
    const faces = try a.alloc(Face, n);
    const parents = try a.alloc(u32, n);
    const quads = try a.alloc([4]u32, n);
    var start: usize = 0;
    for (m.faces, 0..) |f, fi| {
        var prev = s.edge_at[start + f.len - 1];
        for (f, start..) |v, i| {
            const ei = s.edge_at[i];
            quads[i] = .{ v, @intCast(nv + ei), @intCast(nf + fi), @intCast(nv + prev) };
            faces[i] = &quads[i];
            parents[i] = @intCast(fi);
            prev = ei;
        }
        start += f.len;
    }
    var out: Mesh = .{ .vertices = try smooth(Vec, a, m, s, m.vertices), .faces = faces };
    if (m.uvs) |uvs| out.uvs = try splitCorners(mesh.UV, a, m, uvs);
    if (m.attributes) |attrs| {
        const result = try a.dupe(mesh.Attribute, attrs);
        for (result) |*attr| attr.values = switch (attr.domain) {
            .point => try smooth(f64, a, m, s, attr.values),
            .face => try mapped(f64, a, attr.values, parents),
            .corner => try splitCorners(f64, a, m, attr.values),
        };
        out.attributes = result;
    }
    return mesh.validate(a, out);
}

const plane: Mesh = .{
    .vertices = &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 1, 1, 0 }, .{ 0, 1, 0 } },
    .faces = &.{&.{ 0, 1, 2, 3 }},
    .uvs = &.{ .{ 0, 0 }, .{ 1, 0 }, .{ 1, 1 }, .{ 0, 1 } },
    .attributes = &.{
        .{ .name = "x", .domain = .point, .values = &.{ 0, 1, 1, 0 } },
        .{ .name = "material", .domain = .face, .values = &.{3} },
        .{ .name = "u", .domain = .corner, .values = &.{ 0, 1, 1, 0 } },
    },
};

test "solidify produces outward oriented cube with mapped rim data; closed subdivision" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const shell = try apply(a, plane, .{ .id = "p", .op = "solidify", .thickness = 1 });
    try std.testing.expectEqual(6, shell.faces.len);
    try std.testing.expectEqual(12, shell.edges.len);
    try std.testing.expectEqual(Vec{ 0, 0, -1 }, shell.vertices[4]);
    try std.testing.expectEqual(Vec{ 0, 0, -1 }, mesh.normal(shell.vertices, shell.faces[1]));
    try std.testing.expectEqual(Vec{ 0, -1, 0 }, mesh.normal(shell.vertices, shell.faces[2]));
    try std.testing.expectEqualSlices(f64, &.{ 1, 0, 0, 1 }, shell.attributes.?[2].values[8..12]);
    try std.testing.expectEqual(plane.uvs.?[1], shell.uvs.?[11]);
    const sub = try apply(a, shell, .{ .id = "p", .op = "subdivision" });
    try std.testing.expectEqual(26, sub.vertices.len);
    try std.testing.expectEqual(24, sub.faces.len);
    try std.testing.expectApproxEqAbs(2.0 / 9.0, sub.vertices[0][0], 1e-12);
    try std.testing.expectEqual(Vec{ 0.5, 0.125, -0.125 }, sub.vertices[8]);
    for (sub.vertices, sub.attributes.?[0].values) |v, x| try std.testing.expectEqual(v[0], x);
}

test "boundary smoothing and repeated subdivision preserve all domains" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sub = try apply(a, plane, .{ .id = "p", .op = "subdivision" });
    try std.testing.expectEqual(Vec{ 0.125, 0.125, 0 }, sub.vertices[0]);
    try std.testing.expectEqual(Vec{ 0.5, 0.5, 0 }, sub.vertices[8]);
    try std.testing.expectEqualSlices(mesh.UV, &.{ .{ 0, 0 }, .{ 0.5, 0 }, .{ 0.5, 0.5 }, .{ 0, 0.5 } }, sub.uvs.?[0..4]);
    const twice = try apply(a, plane, .{ .id = "p", .op = "subdivision", .levels = 2 });
    try std.testing.expectEqual(25, twice.vertices.len);
    try std.testing.expectEqual(16, twice.faces.len);
    for (twice.attributes.?[1].values) |v| try std.testing.expectEqual(3.0, v);
    for (twice.uvs.?, twice.attributes.?[2].values) |uv, u| try std.testing.expectEqual(uv[0], u);
    const shell = try apply(a, twice, .{ .id = "p", .op = "solidify", .thickness = -1 });
    try std.testing.expectEqual(48, shell.faces.len);
    try std.testing.expectEqual(1.0, shell.vertices[0][2]);
}

test "invalid settings, loose edges and inconsistent winding fail explicitly" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectError(error.InvalidCount, apply(a, plane, .{ .id = "p", .op = "array", .count = 0 }));
    try std.testing.expectError(error.InvalidAxis, apply(a, plane, .{ .id = "p", .op = "mirror", .axis = "xy" }));
    try std.testing.expectError(error.InvalidLevels, apply(a, plane, .{ .id = "p", .op = "subdivision", .levels = 7 }));
    try std.testing.expectError(error.InvalidThickness, apply(a, plane, .{ .id = "p", .op = "solidify", .thickness = std.math.nan(f64) }));
    var loose = plane;
    loose.edges = &.{.{ 0, 2 }};
    try std.testing.expectError(error.LooseGeometry, apply(a, loose, .{ .id = "p", .op = "subdivision" }));
    const bad: Mesh = .{ .vertices = plane.vertices, .faces = &.{ &.{ 0, 1, 2 }, &.{ 0, 3, 2 } } };
    try std.testing.expectError(error.NonManifold, apply(a, bad, .{ .id = "p", .op = "solidify" }));
}
