//! Flatten the posed preview into one triangle mesh. Object hierarchy, animation,
//! lines, materials, colors and UVs are not exported. No welding or mesh repair.
const std = @import("std");
const cad = @import("tui").cad;
const formats = @import("../scene3d/formats.zig");
const mesh = @import("../scene3d/mesh.zig");

fn destination(path: []const u8) !formats.Format {
    const ext = std.fs.path.extension(path);
    inline for ([_]formats.Format{ .obj, .stl, .glb, .gltf, .usda }) |fmt| {
        if (std.ascii.eqlIgnoreCase(ext, "." ++ @tagName(fmt))) return fmt;
    }
    return error.UnsupportedFormat;
}

/// Preview points already include the selected pose and model transforms.
/// Keep them Z-up: the native glTF encoder itself converts to Y-up.
fn compact(a: std.mem.Allocator, scene: *const cad.Scene, fmt: formats.Format) !mesh.Mesh {
    const m = &scene.geometry;
    if (m.skipped_faces != 0) return error.PartialPreview;
    const triangles = m.triangles.items;
    const points = m.points.items;
    if (triangles.len == 0) return error.EmptyMesh;
    // Native encoders also build and sort a full edge set in memory.
    if (triangles.len > 500_000 or points.len > 4_000_000) return error.MeshTooLarge;
    const ids = try a.alloc(u32, points.len);
    const unused = std.math.maxInt(u32);
    @memset(ids, unused);
    const vertices = try a.alloc(mesh.Vec, @min(points.len, triangles.len * 3));
    const indices = try a.alloc([3]u32, triangles.len);
    const faces = try a.alloc(mesh.Face, triangles.len);
    // OBJ/STL are unitless. For metre-based targets convert known millimetres
    // only; do not guess a physical scale for unitless or voxel coordinates.
    const mm = fmt != .obj and fmt != .stl and std.mem.eql(u8, scene.format.units() orelse "", "mm");
    var count: usize = 0;
    for (triangles, indices, faces) |tri, *corners, *face| {
        for (tri.v, corners) |i, *id| {
            if (i >= ids.len) return error.InvalidFace;
            if (ids[i] == unused) {
                ids[i] = @intCast(count);
                vertices[count] = points[i];
                if (mm) for (&vertices[count]) |*x| {
                    x.* /= 1000;
                };
                count += 1;
            }
            id.* = ids[i];
        }
        face.* = corners;
    }
    return .{ .vertices = vertices[0..count], .faces = faces };
}

/// Encode before opening the destination. Neither replace nor append to a file.
pub fn exportMesh(gpa: std.mem.Allocator, io: std.Io, scene: *const cad.Scene, path: []const u8) !void {
    const fmt = try destination(path);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const geometry = try compact(arena.allocator(), scene, fmt);
    const bytes = try formats.encode(gpa, fmt, geometry);
    defer gpa.free(bytes);
    if (bytes.len > cad.max_bytes) return error.MeshTooLarge;
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = bytes, .flags = .{ .exclusive = true } });
}

test "preview export compacts transformed triangles and round trips Z-up" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var scene: cad.Scene = .{ .source = "", .format = .gltf, .geometry = .{ .gpa = t.allocator } };
    defer scene.deinit();
    const m = &scene.geometry;
    _ = try m.point(@splat(99));
    _ = try m.point(.{ 1, 2, 3 });
    _ = try m.point(.{ 4, 2, 3 });
    _ = try m.point(.{ 1, 5, 6 });
    try m.line(.{ 0, 1 }, null);
    try m.triangle(.{ 1, 2, 3 }, null);
    m.points.items[1][0] += 1;
    inline for (.{ "obj", "stl", "glTF", "glb", "usda" }) |ext| {
        const path = ".zig-cache/tmp/" ++ tmp.sub_path ++ "/out." ++ ext;
        try exportMesh(t.allocator, t.io, &scene, path);
        try t.expectError(error.PathAlreadyExists, exportMesh(t.allocator, t.io, &scene, path));
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        const bytes = try tmp.dir.readFileAlloc(t.io, "out." ++ ext, arena.allocator(), .limited(8192));
        const result = try formats.decode(arena.allocator(), try destination(path), bytes);
        try t.expectEqualSlices(mesh.Vec, m.points.items[1..], result.vertices);
        try t.expectEqual(1, result.faces.len);
        try t.expectEqualSlices(u32, &.{ 0, 1, 2 }, result.faces[0]);
    }
}

test "preview export rejects incomplete scenes before file creation and scales mm only for metre targets" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const path = ".zig-cache/tmp/" ++ tmp.sub_path ++ "/out.glb";
    var scene: cad.Scene = .{ .source = "", .format = .step, .geometry = .{ .gpa = t.allocator } };
    defer scene.deinit();
    try t.expectError(error.UnsupportedFormat, destination("out.ply"));
    try t.expectError(error.EmptyMesh, exportMesh(t.allocator, t.io, &scene, path));
    const m = &scene.geometry;
    _ = try m.point(.{ 1000, 0, 0 });
    _ = try m.point(.{ 0, 1000, 0 });
    _ = try m.point(.{ 0, 0, 1000 });
    try m.triangle(.{ 0, 1, 2 }, null);
    m.skipped_faces = 1;
    try t.expectError(error.PartialPreview, exportMesh(t.allocator, t.io, &scene, path));
    m.skipped_faces = 0;
    try exportMesh(t.allocator, t.io, &scene, path);
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    try t.expectEqual(1.0, (try compact(arena.allocator(), &scene, .glb)).vertices[0][0]);
    try t.expectEqual(1000.0, (try compact(arena.allocator(), &scene, .obj)).vertices[0][0]);
}
