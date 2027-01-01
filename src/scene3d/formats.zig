//! Geometry only. Decode into an arena as for mesh.validate; free encoded bytes
//! with the supplied allocator. No materials, custom attributes or loose edges.
//! OBJ: xyz, uv (all corners or none), optional ignored xyz normals, polygon
//! faces with absolute or relative references to earlier records. No lines,
//! continuations or homogeneous coordinates. Groups and materials are ignored.
//! STL: exact-size little-endian binary or one ASCII solid (one record per
//! line); weld exact positions, discard normals and attributes, write binary.
//! STL and glTF triangulate simple planar faces and twisted quads, rounding to float32.
//! See triangulation.zig for polygon limits and fmt_gltf.zig for glTF limits.
const std = @import("std");
const mesh = @import("mesh.zig");
const Allocator = std.mem.Allocator;
const Vec = mesh.Vec;
const UV = mesh.UV;
const Face = mesh.Face;
const Mesh = mesh.Mesh;
const Writer = std.Io.Writer;
const gltf = @import("fmt_gltf.zig");

pub const Format = enum { obj, stl, gltf, glb, usda, ply };

/// All but PLY require at least one face. Mesh limits: 4M vertices and faces, 16M
/// corners. The same face limit applies after triangulation for STL/glTF.
pub fn decode(a: Allocator, format: Format, bytes: []const u8) !Mesh {
    const m = switch (format) {
        .ply => return @import("ply.zig").decode(a, bytes),
        .usda => return @import("usda.zig").decode(a, bytes),
        .obj => try readObj(a, bytes),
        .stl => try readStl(a, bytes),
        .gltf => return gltf.decode(a, bytes),
        .glb => return gltf.decodeGlb(a, bytes),
    };
    if (m.faces.len == 0) return error.EmptyMesh;
    return mesh.validate(a, m);
}

pub fn encode(a: Allocator, format: Format, m: Mesh) ![]const u8 {
    if (format == .ply) return @import("ply.zig").encode(a, m);
    if (format == .usda) return @import("usda.zig").encode(a, m);
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    _ = try mesh.validate(scratch.allocator(), m);
    if (m.faces.len == 0) return error.EmptyMesh;
    var triangles: u32 = 0;
    for (m.faces) |f| triangles += @intCast(f.len - 2);
    if (format != .obj and triangles > 4_000_000) return error.MeshTooLarge;
    const tri = if (format == .obj) m else try @import("triangulation.zig").triangulate(scratch.allocator(), m, triangles);
    var out = Writer.Allocating.init(a);
    defer out.deinit();
    switch (format) {
        .usda, .ply => unreachable,
        .obj => try writeObj(&out.writer, m),
        .stl => try writeStl(&out.writer, tri, triangles),
        .gltf => try gltf.encode(scratch.allocator(), &out.writer, tri, triangles),
        .glb => try gltf.encodeGlb(scratch.allocator(), &out.writer, tri, triangles),
    }
    return out.toOwnedSlice();
}

const Words = std.mem.TokenIterator(u8, .any);
fn words(s: []const u8) Words {
    return std.mem.tokenizeAny(u8, s, " \t\r");
}
fn eq(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}
fn next(w: *Words) ![]const u8 {
    return w.next() orelse error.MissingField;
}
fn end(w: *Words) !void {
    if (w.next() != null) return error.ExtraField;
}
fn vector(comptime n: usize, w: *Words) ![n]f64 {
    var v: [n]f64 = undefined;
    for (&v) |*x| {
        const s = try next(w);
        if (std.mem.indexOfNone(u8, s, "0123456789+-.eE") != null) return error.InvalidNumber;
        x.* = try std.fmt.parseFloat(f64, s);
        if (!std.math.isFinite(x.*)) return error.InvalidNumber;
    }
    try end(w);
    return v;
}
fn objIndex(s: []const u8, len: usize) !u32 {
    if (std.mem.indexOfScalar(u8, s, '_') != null) return error.InvalidIndex;
    const i = try std.fmt.parseInt(i32, s, 10);
    const n: i64 = @intCast(len);
    const index = if (i < 0) n + i else @as(i64, i) - 1;
    if (index < 0 or index >= n) return error.InvalidIndex;
    return @intCast(index);
}
fn readObj(a: Allocator, bytes: []const u8) !Mesh {
    var vs: std.ArrayList(Vec) = .empty;
    var tex: std.ArrayList(UV) = .empty;
    var normals: usize = 0;
    var uv: std.ArrayList(UV) = .empty;
    var fs: std.ArrayList(Face) = .empty;
    var corners: usize = 0;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        var w = words(line[0 .. std.mem.indexOfScalar(u8, line, '#') orelse line.len]);
        const key = w.next() orelse continue;
        if (eq(key, "v")) {
            if (vs.items.len >= 4_000_000) return error.MeshTooLarge;
            try vs.append(a, try vector(3, &w));
        } else if (eq(key, "vt")) {
            try tex.append(a, try vector(2, &w));
        } else if (eq(key, "vn")) {
            _ = try vector(3, &w);
            normals += 1;
        } else if (eq(key, "f")) {
            var face: std.ArrayList(u32) = .empty;
            while (w.next()) |token| {
                corners += 1;
                if (corners > 16_000_000) return error.MeshTooLarge;
                var refs = std.mem.splitScalar(u8, token, '/');
                try face.append(a, try objIndex(refs.first(), vs.items.len));
                if (refs.next()) |t| {
                    if (t.len != 0) try uv.append(a, tex.items[try objIndex(t, tex.items.len)]);
                    if (refs.next()) |n| {
                        _ = try objIndex(n, normals);
                        if (refs.next() != null) return error.InvalidFace;
                    } else if (t.len == 0) return error.InvalidFace;
                }
            }
            if (face.items.len < 3) return error.InvalidFace;
            try fs.append(a, face.items);
        } else if (!eq(key, "o") and !eq(key, "g") and !eq(key, "s") and !eq(key, "mtllib") and !eq(key, "usemtl")) return error.UnsupportedObj;
    }
    return .{ .vertices = vs.items, .faces = fs.items, .uvs = if (uv.items.len == 0) null else uv.items };
}
fn writeObj(w: *Writer, m: Mesh) !void {
    for (m.vertices) |v| try w.print("v {d} {d} {d}\n", .{ v[0], v[1], v[2] });
    if (m.uvs) |uvs| for (uvs) |uv| try w.print("vt {d} {d}\n", .{ uv[0], uv[1] });
    var corner: usize = 0;
    for (m.faces) |face| {
        try w.writeByte('f');
        for (face) |i| {
            corner += 1;
            try w.print(" {d}", .{i + 1});
            if (m.uvs != null) try w.print("/{d}", .{corner});
        }
        try w.writeByte('\n');
    }
}

const Solid = struct {
    vs: std.ArrayList(Vec) = .empty,
    fs: std.ArrayList(Face) = .empty,
    ids: std.AutoHashMapUnmanaged([3]u64, u32) = .empty,

    fn add(self: *Solid, a: Allocator, tri: [3]Vec) !void {
        if (self.fs.items.len >= 4_000_000) return error.MeshTooLarge;
        const face = try a.alloc(u32, 3);
        for (tri, face) |p, *i| {
            var key: [3]u64 = undefined;
            for (p, &key) |x, *k| k.* = if (x == 0) 0 else @bitCast(x);
            const entry = try self.ids.getOrPut(a, key);
            if (!entry.found_existing) {
                if (self.vs.items.len >= 4_000_000) return error.MeshTooLarge;
                entry.value_ptr.* = @intCast(self.vs.items.len);
                try self.vs.append(a, p);
            }
            i.* = entry.value_ptr.*;
        }
        try self.fs.append(a, face);
    }
};
fn record(lines: *std.mem.SplitIterator(u8, .scalar), expected: []const u8) !Words {
    while (lines.next()) |line| {
        var w = words(line);
        const key = w.next() orelse continue;
        if (!eq(key, expected)) return error.InvalidStl;
        return w;
    }
    return error.InvalidStl;
}
fn readStl(a: Allocator, bytes: []const u8) !Mesh {
    var solid: Solid = .{};
    if (bytes.len >= 84 and (bytes.len - 84) % 50 == 0 and (bytes.len - 84) / 50 == std.mem.readInt(u32, bytes[80..84], .little)) {
        var offset: usize = 84;
        while (offset < bytes.len) : (offset += 50) {
            var vectors: [4]Vec = undefined;
            var pos = offset;
            for (&vectors) |*v| for (v) |*x| {
                x.* = @as(f32, @bitCast(std.mem.readInt(u32, bytes[pos..][0..4], .little)));
                if (!std.math.isFinite(x.*)) return error.InvalidNumber;
                pos += 4;
            };
            try solid.add(a, vectors[1..4].*);
        }
    } else {
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        _ = try record(&lines, "solid");
        while (true) {
            var probe = lines;
            if (record(&probe, "endsolid")) |_| {
                if (std.mem.trim(u8, probe.rest(), " \t\r\n").len != 0) return error.InvalidStl;
                break;
            } else |_| {}
            var normal = try record(&lines, "facet");
            if (!eq(try next(&normal), "normal")) return error.InvalidStl;
            _ = try vector(3, &normal);
            var outer = try record(&lines, "outer");
            if (!eq(try next(&outer), "loop")) return error.InvalidStl;
            try end(&outer);
            var tri: [3]Vec = undefined;
            for (&tri) |*p| {
                var vertex = try record(&lines, "vertex");
                p.* = try vector(3, &vertex);
            }
            var loop = try record(&lines, "endloop");
            try end(&loop);
            var facet = try record(&lines, "endfacet");
            try end(&facet);
            try solid.add(a, tri);
        }
    }
    return .{ .vertices = solid.vs.items, .faces = solid.fs.items };
}
fn writeStl(w: *Writer, m: Mesh, count: u32) !void {
    try w.writeAll(&@as([80]u8, @splat(0)));
    try w.writeInt(u32, count, .little);
    for (m.faces) |tri| {
        const normal = mesh.normal(m.vertices, tri);
        const vs = m.vertices;
        for ([_]Vec{ normal, vs[tri[0]], vs[tri[1]], vs[tri[2]] }) |p| for (p) |x| {
            const y: f32 = @floatCast(x);
            if (!std.math.isFinite(y)) return error.FloatOverflow;
            try w.writeInt(u32, @bitCast(y), .little);
        };
        try w.writeInt(u16, 0, .little);
    }
}

const quad =
    \\v 0 0 0
    \\v 1 0 0
    \\v 1 1 0
    \\v 0 1 0
    \\vt 0 0
    \\vt 1 0
    \\vt 1 1
    \\vt 0 1
    \\vn 0 0 1
    \\f -4/1/1 -3/2/1 -2/3/1 -1/4/1 # quad
;

test "round trip polygon, triangle fan and corner UVs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = try decode(a, .obj, quad);
    inline for (.{ Format.obj, Format.stl, Format.gltf, Format.glb }) |format| {
        const bytes = try encode(std.testing.allocator, format, m);
        defer std.testing.allocator.free(bytes);
        const r = try decode(a, format, bytes);
        try std.testing.expectEqualSlices(Vec, m.vertices, r.vertices);
        if (format == .obj) {
            try std.testing.expectEqualSlices(u32, m.faces[0], r.faces[0]);
            try std.testing.expectEqualSlices(UV, m.uvs.?, r.uvs.?);
        } else {
            try std.testing.expectEqual(2, r.faces.len);
            try std.testing.expectEqualSlices(u32, &.{ 0, 1, 2 }, r.faces[0]);
            try std.testing.expectEqualSlices(u32, &.{ 0, 2, 3 }, r.faces[1]);
            if (format == .gltf or format == .glb) {
                for ([_]usize{ 0, 1, 2, 0, 2, 3 }, r.uvs.?) |i, uv| try std.testing.expectEqual(m.uvs.?[i], uv);
            } else try std.testing.expect(r.uvs == null);
        }
    }
}

test "ASCII STL and binary exact size" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const stl =
        \\solid triangle
        \\  facet normal 0 0 1
        \\    outer loop
        \\      vertex 0 0 0
        \\      vertex 1 0 0
        \\      vertex 0 1 0
        \\    endloop
        \\  endfacet
        \\endsolid triangle
    ;
    const m = try decode(a, .stl, stl);
    const bytes = try a.dupe(u8, try encode(a, .stl, m));
    try std.testing.expectEqual(134, bytes.len);
    try std.testing.expectError(error.InvalidStl, decode(a, .stl, bytes[0..133]));
    try std.testing.expectError(error.InvalidStl, decode(a, .stl, stl ++ "\njunk"));
    std.mem.writeInt(u32, bytes[96..100], 0x7fc00000, .little);
    try std.testing.expectError(error.InvalidNumber, decode(a, .stl, bytes));
}

test "invalid OBJ references, incomplete UVs and invalid mesh export" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectError(error.InvalidIndex, decode(a, .obj, quad ++ "\nf 0 1 2"));
    try std.testing.expectError(error.InvalidUV, decode(a, .obj, quad ++ "\nf 1 2 3"));
    try std.testing.expectError(error.InvalidFace, encode(a, .stl, .{ .vertices = &.{}, .faces = &.{&.{ 0, 1, 2 }} }));
}

test "glTF UV seam and out of bounds buffer view" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = try decode(a, .obj, quad ++ "\nf 1/2 3/3 4/4");
    const bytes = try encode(a, .gltf, m);
    const r = try decode(a, .gltf, bytes);
    try std.testing.expectEqual(5, r.vertices.len);
    try std.testing.expectEqual(m.uvs.?[4], r.uvs.?[6]);
    const invalid = try std.mem.replaceOwned(u8, a, bytes, "\"byteOffset\":0", "\"byteOffset\":4294967292");
    try std.testing.expectError(error.InvalidBufferView, decode(a, .gltf, invalid));
}

test "STL round trip of a hollow boolean cube can be solidified" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const primitives = @import("primitives.zig");
    const outer = try primitives.create(a, .{ .id = "outer", .op = "cube", .size = 2 });
    const inner = try primitives.create(a, .{ .id = "inner", .op = "cube", .size = 1 });
    const hollow = try @import("boolean.zig").apply(a, outer, inner, .difference);
    const result = try decode(a, .stl, try encode(a, .stl, hollow));
    _ = try @import("modifiers.zig").apply(a, result, .{ .id = "shell", .op = "solidify", .thickness = 0.01 });
}

test "concave vertical polygon preserves split boundary, winding and UVs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const vertices = [_]Vec{ .{ 2, 0, 0 }, .{ 2, 1, 0 }, .{ 2, 3, 0 }, .{ 2, 3, 1 }, .{ 2, 1, 1 }, .{ 2, 1, 3 }, .{ 2, 0, 3 } };
    const uv = [_]UV{ .{ 0, 0 }, .{ 1, 0 }, .{ 2, 0 }, .{ 3, 0 }, .{ 4, 0 }, .{ 5, 0 }, .{ 6, 0 } };
    for ([_]Face{ &.{ 2, 3, 4, 5, 6, 0, 1 }, &.{ 2, 1, 0, 6, 5, 4, 3 } }) |face| {
        const m = Mesh{ .vertices = &vertices, .faces = &.{face}, .uvs = &uv };
        inline for (.{ Format.stl, Format.gltf, Format.glb }) |format| {
            const r = try decode(a, format, try encode(a, format, m));
            try std.testing.expectEqual(5, r.faces.len);
            try std.testing.expectEqual(5.0, @import("geometry.zig").measure(r).area);
            var boundary: [7]bool = @splat(false);
            for (r.faces, 0..) |tri, i| {
                try std.testing.expectEqual(mesh.normal(m.vertices, face), mesh.normal(r.vertices, tri));
                for (tri, 0..) |v, j| {
                    const k = for (face, 0..) |id, k| {
                        if (std.meta.eql(vertices[id], r.vertices[v])) break k;
                    } else return error.UnexpectedVertex;
                    if (format == .gltf or format == .glb) try std.testing.expectEqual(uv[k], r.uvs.?[3 * i + j]);
                    if (std.meta.eql(vertices[face[(k + 1) % face.len]], r.vertices[tri[(j + 1) % 3]])) boundary[k] = true;
                }
            }
            for (boundary) |seen| try std.testing.expect(seen);
        }
    }
}

test "subdivision patches export through projected quad diagonals" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cube = try @import("primitives.zig").create(a, .{ .id = "a", .op = "cube" });
    const rounded = try @import("modifiers.zig").apply(a, cube, .{ .id = "a", .op = "subdivision" });
    inline for (.{ Format.stl, Format.gltf, Format.glb }) |format| {
        const decoded = try decode(a, format, try encode(a, format, rounded));
        try std.testing.expectEqual(48, decoded.faces.len);
    }
}

test "triangle exports reject crossed, nonplanar n-gons or collapsed polygons" {
    const a = std.testing.allocator;
    const vertices = [_]Vec{ .{ 0, 0, 0 }, .{ 3, 0, 0 }, .{ 2, 2, 0 }, .{ 0, 2, 0 }, .{ 0, 2, 1 }, .{ 1, 0, 0 } };
    inline for (.{ Format.stl, Format.gltf, Format.glb }) |format| {
        try std.testing.expectError(error.InvalidFace, encode(a, format, .{ .vertices = &vertices, .faces = &.{&.{ 0, 1, 3, 2 }} }));
        try std.testing.expectError(error.NonPlanarFace, encode(a, format, .{ .vertices = &vertices, .faces = &.{&.{ 0, 5, 1, 2, 4 }} }));
        try std.testing.expectError(error.DegenerateFace, encode(a, format, .{ .vertices = &vertices, .faces = &.{&.{ 0, 5, 1 }} }));
    }
}

const triangleScene =
    \\{"asset":{"version":"2.0"},
    \\"buffers":[{"byteLength":60,"uri":"data:application/octet-stream;base64,AAAAAAAAAAAAAAAAAACAPwAAAAAAAAAAAAAAAAAAgD8AAAAAAAAAAAAAgD8AAIA/AACAPwAAAAAAAAAA"}],
    \\"bufferViews":[{"buffer":0,"byteLength":36},{"buffer":0,"byteOffset":36,"byteLength":24}],
    \\"accessors":[{"bufferView":0,"componentType":5126,"type":"VEC3","count":3},{"bufferView":1,"componentType":5126,"type":"VEC2","count":3}],
    \\"meshes":[{"primitives":[{"attributes":{"POSITION":0,"TEXCOORD_0":1}},{"attributes":{"POSITION":0,"TEXCOORD_0":1}}]},
    \\{"primitives":[{"attributes":{"POSITION":0,"TEXCOORD_0":1}}]}],
;

test "glTF default scene, nested TRS and column-major matrix, reflected instances and primitives" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const graph =
        \\"scene":1,"scenes":[{"nodes":[0]},{"nodes":[1,3]}],
        \\"nodes":[{"mesh":1},{"translation":[1,2,3],"scale":[-2,3,4],"children":[2]},
        \\{"mesh":0,"matrix":[1,0,0,0,0,1,0,0,0,0,1,0,1,2,3,1],"children":[4]},
        \\{"mesh":1,"rotation":[0,0,1,0]},{"mesh":1,"translation":[0,0,1]}]}
    ;
    const m = try decode(a, .gltf, triangleScene ++ graph);
    try std.testing.expectEqual(4, m.faces.len);
    try std.testing.expectEqual(Vec{ -1, -15, 8 }, m.vertices[0]);
    try std.testing.expectEqual(Vec{ -1, -19, 8 }, m.vertices[6]);
    try std.testing.expectEqual(Vec{ -1, 0, 0 }, m.vertices[10]);
    try std.testing.expectEqualSlices(u32, &.{ 5, 4, 3 }, m.faces[1]);
    try std.testing.expectEqualSlices(UV, &.{ .{ 0, 1 }, .{ 1, 0 }, .{ 0, 0 } }, m.uvs.?[0..3]);
    const glb = try encode(a, .glb, m);
    try std.testing.expectEqualStrings("glTF", glb[0..4]);
    const r = try decode(a, .glb, glb);
    try std.testing.expectEqualSlices(UV, m.uvs.?, r.uvs.?);
    for (m.faces, r.faces) |before, after| for (before, after) |i, j| try std.testing.expectEqual(m.vertices[i], r.vertices[j]);
}

test "glTF rejects malformed scene graphs and unsupported geometry" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const head = triangleScene ++ "\"nodes\":[";
    try std.testing.expectError(error.InvalidNode, decode(a, .gltf, head ++ "{\"children\":[1]},{\"children\":[0]}]}"));
    try std.testing.expectError(error.InvalidNode, decode(a, .gltf, head ++ "{\"children\":[2]},{\"children\":[2]},{}]}"));
    try std.testing.expectError(error.InvalidNode, decode(a, .gltf, head ++ "{\"mesh\":2}]}"));
    try std.testing.expectError(error.InvalidScene, decode(a, .gltf, head ++ "{\"children\":[1]},{}],\"scenes\":[{\"nodes\":[1]}]}"));
    try std.testing.expectError(error.UnsupportedGltf, decode(a, .gltf, head ++ "{\"mesh\":0,\"skin\":0}]}"));
}

test "GLB rejects truncation, invalid chunk order and inconsistent lengths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const encoded = try encode(a, .glb, try decode(a, .obj, quad));
    const bytes = try a.dupe(u8, encoded);
    for (0..bytes.len) |n| try std.testing.expectError(error.InvalidGlb, decode(a, .glb, bytes[0..n]));
    const bin = 20 + std.mem.readInt(u32, bytes[12..16], .little);
    for ([_]usize{ 0, 4, 8, 12, 16, bin, bin + 4 }) |offset| {
        bytes[offset] ^= 1;
        try std.testing.expectError(error.InvalidGlb, decode(a, .glb, bytes));
        bytes[offset] ^= 1;
    }
    std.mem.writeInt(u32, bytes[12..16], 0xfffffffc, .little);
    try std.testing.expectError(error.InvalidGlb, decode(a, .glb, bytes));
}
