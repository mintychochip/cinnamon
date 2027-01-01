//! Compare the tessellated geometry, not materials or file-level entities.
const std = @import("std");
const mesh = @import("mesh.zig");

pub const Change = struct {
    geometry: mesh.Mesh,
    added: usize = 0,
    removed: usize = 0,
    unchanged: usize = 0,
};

const green: mesh.Color = .{ 55, 211, 116 };
const red: mesh.Color = .{ 244, 82, 83 };
const muted: mesh.Color = .{ 125, 136, 150 };

/// Coordinates match exactly, including across independently indexed meshes.
/// The caller owns the result and must deinit its geometry.
pub fn compare(gpa: std.mem.Allocator, before: *const mesh.Mesh, after: *const mesh.Mesh) mesh.Error!Change {
    var change: Change = .{ .geometry = .init(gpa) };
    errdefer change.geometry.deinit();
    change.geometry.skipped_faces = before.skipped_faces +| after.skipped_faces;
    var points: Points = .empty;
    defer points.deinit(gpa);
    try primitives(3, &change, &points, before, after);
    try primitives(2, &change, &points, before, after);
    return change;
}

// Intern only referenced coordinates, so sharing and unused points don't
// inflate the union past the mesh limits. Normalize signed zero for hashing.
const Points = std.AutoHashMapUnmanaged([3]u64, u32);

fn vertex(out: *mesh.Mesh, points: *Points, p: mesh.Vec) mesh.Error!u32 {
    var key: [3]u64 = undefined;
    for (&key, p) |*k, c| k.* = if (c == 0) 0 else @bitCast(c);
    const entry = try points.getOrPut(out.gpa, key);
    if (!entry.found_existing) entry.value_ptr.* = try out.point(p);
    return entry.value_ptr.*;
}

fn primitives(comptime n: usize, change: *Change, points: *Points, before: *const mesh.Mesh, after: *const mesh.Mesh) mesh.Error!void {
    const out = &change.geometry;
    const limit = if (n == 3) mesh.max_triangles else mesh.max_lines;
    var counts: std.AutoArrayHashMapUnmanaged([n]u32, [2]u32) = .empty;
    defer counts.deinit(out.gpa);
    for ([_]*const mesh.Mesh{ before, after }, 0..) |source, side| {
        const items = if (n == 3) source.triangles.items else source.lines.items;
        if (items.len > limit or source.points.items.len > mesh.max_points) return error.CadTooLarge;
        for (items) |item| {
            var v: [n]u32 = undefined;
            for (&v, item.v) |*id, index| {
                if (index >= source.points.items.len) return error.InvalidCad;
                id.* = try vertex(out, points, source.points.items[index]);
            }
            std.mem.sortUnstable(u32, &v, {}, std.sort.asc(u32));
            const entry = try counts.getOrPut(out.gpa, v);
            if (!entry.found_existing) {
                if (counts.count() > limit) return error.CadTooLarge;
                entry.value_ptr.* = .{ 0, 0 };
            }
            entry.value_ptr.*[side] += 1;
        }
    }

    // On a depth tie the first triangle wins, but the last stroke wins.
    // Give changes priority even when a duplicate covers an unchanged copy.
    for ([_]bool{ n == 2, n != 2 }) |shared| {
        for (counts.keys(), counts.values()) |v, pair| {
            const common = @min(pair[0], pair[1]);
            const copies = if (shared) common else @max(pair[0], pair[1]) - common;
            const color = if (shared) muted else if (pair[1] > pair[0]) green else red;
            if (shared) {
                change.unchanged += common;
                change.added += pair[1] - common;
                change.removed += pair[0] - common;
            }
            for (0..copies) |_| {
                if (n == 3) try out.triangle(v, color) else try out.line(v, color);
            }
        }
    }
}

test "geometry ignores indexing, winding, primitive order, color and signed zero" {
    const gpa = std.testing.allocator;
    var a = mesh.Mesh.init(gpa);
    defer a.deinit();
    var b = mesh.Mesh.init(gpa);
    defer b.deinit();
    _ = try a.point(.{ 0, 0, 0 });
    _ = try a.point(.{ 1, 0, 0 });
    _ = try a.point(.{ 0, 1, 0 });
    _ = try b.point(.{ 0, 1, 0 });
    _ = try b.point(.{ -0.0, 0, 0 });
    _ = try b.point(.{ 1, 0, 0 });
    _ = try b.point(.{ 1, 0, 0 });
    try a.triangle(.{ 0, 1, 2 }, red);
    try b.triangle(.{ 0, 2, 1 }, green);
    try a.line(.{ 0, 1 }, null);
    try a.line(.{ 1, 2 }, null);
    try b.line(.{ 0, 3 }, null);
    try b.line(.{ 2, 1 }, null);
    var result = try compare(gpa, &a, &b);
    defer result.geometry.deinit();
    try std.testing.expectEqual(3, result.unchanged);
    try std.testing.expectEqual(0, result.added + result.removed);
    try std.testing.expectEqual(3, result.geometry.points.items.len);
    try std.testing.expectEqual(muted, result.geometry.triangles.items[0].color.?);
}

test "duplicate changes take precedence over coincident unchanged geometry" {
    const gpa = std.testing.allocator;
    var a = mesh.Mesh.init(gpa);
    defer a.deinit();
    _ = try a.point(.{ 0, 0, 0 });
    _ = try a.point(.{ 1, 0, 0 });
    _ = try a.point(.{ 0, 1, 0 });
    var b = mesh.Mesh.init(gpa);
    defer b.deinit();
    for (a.points.items) |p| _ = try b.point(p);
    for ([_]*mesh.Mesh{ &a, &b }) |m| {
        try m.triangle(.{ 0, 1, 2 }, null);
        try m.line(.{ 0, 1 }, null);
    }
    try a.triangle(.{ 2, 1, 0 }, null);
    try b.line(.{ 1, 0 }, null);
    var result = try compare(gpa, &a, &b);
    defer result.geometry.deinit();
    try std.testing.expectEqual(2, result.unchanged);
    try std.testing.expectEqual(1, result.added);
    try std.testing.expectEqual(1, result.removed);
    try std.testing.expectEqual(red, result.geometry.triangles.items[0].color.?);
    try std.testing.expectEqual(muted, result.geometry.triangles.items[1].color.?);
    try std.testing.expectEqual(muted, result.geometry.lines.items[0].color.?);
    try std.testing.expectEqual(green, result.geometry.lines.items[1].color.?);
}
