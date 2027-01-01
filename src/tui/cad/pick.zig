//! Pick in the same orthographic sample space as the CAD renderer, without
//! allocating a depth buffer or rendering the other three quad views.
const std = @import("std");
const mesh = @import("mesh.zig");

fn float(n: usize) f64 {
    return @floatFromInt(n);
}

// Undo picture.letterbox, including its integer rounding of the margins.
fn unbox(width: usize, height: usize, rw: usize, rh: usize, x: f64, y: f64) ?[2]f64 {
    const w = @max(1, @min(width, rw * height / rh));
    const h = @max(1, @min(height, rh * width / rw));
    const px = x * float(width) - float((width - w) / 2);
    const py = y * float(height) - float((height - h) / 2);
    if (px < 0 or py < 0 or px >= float(w) or py >= float(h)) return null;
    return .{ px * float(rw) / float(w), py * float(rh) / float(h) };
}

/// x and y are fractions of the full canvas, measured from the top left.
pub fn hit(gpa: std.mem.Allocator, m: *const mesh.Mesh, options: mesh.Options, width: usize, height: usize, x: f64, y: f64) mesh.Error!?u32 {
    if (!options.valid() or width == 0 or height == 0) return error.InvalidCad;
    if (!(x >= 0 and x <= 1 and y >= 0 and y <= 1) or m.triangles.items.len == 0) return null;
    var camera = options;
    const minimum: usize = if (options.view == .auto) 16 else 1;
    const quad = options.view == .quad;
    const w = if (quad) width / 2 else @max(width, minimum);
    const h = if (quad) height / 2 else @max(height, minimum);
    if (w == 0 or h == 0) return error.InvalidCad;
    // Renderer.run limits each view to 2^29 samples (2x on each axis).
    if (w > (1 << 27) / h) return error.CadTooLarge;
    var p: [2]f64 = undefined;
    if (quad) {
        p = unbox(width, height, 2 * w, 2 * h, x, y) orelse return null;
        const col: usize = @intFromBool(p[0] >= float(w));
        const row: usize = @intFromBool(p[1] >= float(h));
        camera.view = ([_]mesh.View{ .iso, .front, .right, .top })[2 * row + col];
        p[0] -= float(col * w);
        p[1] -= float(row * h);
    }

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var r: mesh.Renderer = .{ .mesh = m, .arena = arena.allocator() };
    try r.project(2 * w, 2 * h, camera);
    const rw = r.width / 2;
    const rh = r.height / 2;
    if (quad) {
        // Mesh.quad centers the cropped tiles without rescaling them.
        p[0] -= float((w - rw) / 2);
        p[1] -= float((h - rh) / 2);
    } else {
        p = unbox(width, height, rw, rh, x, y) orelse return null;
    }

    var depth = -std.math.inf(f32);
    var owner: ?u32 = null;
    for (m.triangles.items, 0..) |t, face| {
        const a = r.view[t.v[0]];
        const b = mesh.sub(r.view[t.v[1]], a);
        const c = mesh.sub(r.view[t.v[2]], a);
        const area = b[0] * c[1] - c[0] * b[1];
        if (@abs(area) < 1e-9) continue;
        const dx = 2 * p[0] - a[0];
        const dy = 2 * p[1] - a[1];
        const wb = (dx * c[1] - c[0] * dy) / area;
        const wc = (b[0] * dy - dx * b[1]) / area;
        const wa = 1 - wb - wc;
        if (@min(wa, wb, wc) < -1e-12) continue;
        const z: f32 = @floatCast(wa * a[2] + wb * r.view[t.v[1]][2] + wc * r.view[t.v[2]][2]);
        if (z <= depth or !m.visibleAt(@intCast(face), wb, wc, options)) continue;
        depth = z;
        owner = t.owner;
    }
    return owner;
}

test "crossing surfaces pick by local depth, even when the nearer owner is null" {
    const gpa = std.testing.allocator;
    var m = mesh.Mesh.init(gpa);
    defer m.deinit();
    for ([_]mesh.Vec{ .{ 0, 0, 0 }, .{ 2, 0, 2 }, .{ 1, 1, 1 }, .{ 0, 0, 1 }, .{ 2, 0, 1 } }) |v| _ = try m.point(v);
    try m.triangle(.{ 0, 1, 2 }, null);
    try m.triangle(.{ 2, 4, 3 }, null);
    m.triangles.items[0].owner = 7;
    m.triangles.items[1].owner = 9;
    const top: mesh.Options = .{ .view = .top };
    try std.testing.expectEqual(@as(?u32, 9), try hit(gpa, &m, top, 200, 200, 0.3, 0.6));
    try std.testing.expectEqual(@as(?u32, 7), try hit(gpa, &m, top, 200, 200, 0.7, 0.6));
    try std.testing.expectEqual(null, try hit(gpa, &m, top, 200, 200, 0.5, 0.15));
    m.triangles.items[0].owner = null;
    try std.testing.expectEqual(null, try hit(gpa, &m, top, 200, 200, 0.7, 0.6));
}

test "quad centers top tile; zoom and pan preserve the viewport" {
    const gpa = std.testing.allocator;
    var m = mesh.Mesh.init(gpa);
    defer m.deinit();
    for ([_]mesh.Vec{ .{ 0, 0, 0 }, .{ 2, 0, 0 }, .{ 1, 1, 0 } }) |v| _ = try m.point(v);
    try m.triangle(.{ 0, 1, 2 }, null);
    m.triangles.items[0].owner = 0;
    const quad: mesh.Options = .{ .view = .quad };
    try std.testing.expectEqual(@as(?u32, 0), try hit(gpa, &m, quad, 201, 201, 0.75, 0.8));
    try std.testing.expectEqual(null, try hit(gpa, &m, quad, 201, 201, 0.75, 0.6));
    try std.testing.expectEqual(null, try hit(gpa, &m, quad, 201, 201, 0.75, 0.25));
    const moved: mesh.Options = .{ .zoom = 0.5, .pan_x = 30, .pan_y = 25 };
    try std.testing.expectEqual(@as(?u32, 0), try hit(gpa, &m, moved, 200, 200, 0.8, 0.25));
    try std.testing.expectEqual(null, try hit(gpa, &m, moved, 200, 200, 0.5, 0.5));
}

test "texture holes expose the owner underneath except in UV inspection" {
    const gpa = std.testing.allocator;
    var m = mesh.Mesh.init(gpa);
    defer m.deinit();
    for ([_]f64{ 1, 0 }, 0..) |z, i| {
        try m.triangle(.{ try m.point(.{ 0, 1, z }), try m.point(.{ 1, 1, z }), try m.point(.{ 0, 0, z }) }, null);
        m.triangles.items[i].owner = @intCast(i);
    }
    try m.textures.append(gpa, .{ .width = 2, .height = 1, .rgba = try gpa.dupe(u8, &.{ 255, 255, 255, 127, 0, 0, 0, 128 }) });
    try m.mapTexture(0, 0, .{ .{ 0, 0 }, .{ 1, 0 }, .{ 0, 1 } });
    try std.testing.expectEqual(@as(?u32, 1), try hit(gpa, &m, .{ .view = .top }, 100, 100, 0.2, 0.2));
    try std.testing.expectEqual(@as(?u32, 0), try hit(gpa, &m, .{ .view = .top }, 100, 100, 0.7, 0.2));
    try std.testing.expectEqual(@as(?u32, 0), try hit(gpa, &m, .{ .view = .top, .mode = .uv }, 100, 100, 0.2, 0.2));
    try m.mapMaterial(0, .{ .alpha = 0.1 }, null);
    try std.testing.expectEqual(@as(?u32, 1), try hit(gpa, &m, .{ .view = .top, .mode = .material }, 100, 100, 0.7, 0.2));
}
