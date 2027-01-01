//! Orthographic measurements in mesh units. Only referenced geometry
//! contributes to the model bounds; sections measure the cut itself.
const std = @import("std");
const mesh = @import("mesh.zig");
const font = @import("font.zig");
const Allocator = std.mem.Allocator;
const Vec = mesh.Vec;

pub const Axis = enum { x, y, z };

const Plane = struct {
    u: usize,
    v: usize,
    view: mesh.View,

    fn normal(axis: Axis) Plane {
        return switch (axis) {
            .x => .{ .u = 1, .v = 2, .view = .right },
            .y => .{ .u = 0, .v = 2, .view = .front },
            .z => .{ .u = 0, .v = 1, .view = .top },
        };
    }
};

const metrics = @import("measure.zig");
const Bounds = metrics.Bounds;

pub const Report = struct {
    axis: Axis,
    at: f64,
    bounds: [2]Vec,
    extent: Vec,
    transverse_axes: [2]Axis,
    spans: [2]f64,
    raw_segments: usize,
    skipped_faces: usize,
    contours: metrics.Contours,
};

/// Bounds/extent are XYZ; spans omit the cut axis. Closure describes only
/// the section (including coplanar lines), not watertightness of the model.
pub fn measure(gpa: Allocator, m: *const mesh.Mesh, axis: Axis, at: ?f64) mesh.Error!Report {
    const k = @backingInt(axis);
    const model = try Bounds.of(m);
    const offset = at orelse (model.lo[k] + model.hi[k]) / 2;
    var slice = mesh.Mesh.init(gpa);
    defer slice.deinit();
    try cut(&slice, m, axis, offset);
    const b = try Bounds.of(&slice);
    const d = mesh.sub(b.hi, b.lo);
    const p = Plane.normal(axis);
    return .{
        .axis = axis,
        .at = offset,
        .bounds = .{ b.lo, b.hi },
        .extent = d,
        .transverse_axes = .{ @fromBackingInt(@intCast(p.u)), @fromBackingInt(@intCast(p.v)) },
        .spans = .{ d[p.u], d[p.v] },
        .raw_segments = slice.lines.items.len,
        .skipped_faces = m.skipped_faces,
        .contours = if (m.skipped_faces != 0) .{ .status = .incomplete } else try metrics.contours(gpa, &slice, p.u, p.v),
    };
}

fn segment(out: *mesh.Mesh, a: Vec, b: Vec) mesh.Error!void {
    if (std.mem.eql(f64, &a, &b)) return;
    try out.line(.{ try out.point(a), try out.point(b) }, null);
}

fn cut(out: *mesh.Mesh, m: *const mesh.Mesh, axis: Axis, at: f64) mesh.Error!void {
    if (!std.math.isFinite(at)) return error.InvalidCad;
    const k = @backingInt(axis);
    const plane = Plane.normal(axis);
    const points = m.points.items;
    // Cancel shared edges of coplanar facets, including triangle soups
    // whose coincident corners have different indices.
    var boundary: std.AutoHashMapUnmanaged([4]u64, [2]u32) = .empty;
    defer boundary.deinit(out.gpa);
    for (m.triangles.items) |t| {
        const a = points[t.v[0]][k];
        const b = points[t.v[1]][k];
        const c = points[t.v[2]][k];
        if (at < @min(a, b, c) or at > @max(a, b, c)) continue;
        if (a == at and b == at and c == at) {
            for (t.v, 0..) |i, n| {
                const j = t.v[(n + 1) % 3];
                const p = points[i];
                const q = points[j];
                const reversed = p[plane.u] > q[plane.u] or (p[plane.u] == q[plane.u] and p[plane.v] > q[plane.v]);
                var key: [4]u64 = undefined;
                for ([_]Vec{ p, q }, 0..) |v, s| {
                    const pos = if (reversed) 2 - 2 * s else 2 * s;
                    for ([_]usize{ plane.u, plane.v }, 0..) |d, h| key[pos + h] = if (v[d] == 0) 0 else @bitCast(v[d]);
                }
                if (!boundary.remove(key)) {
                    if (boundary.count() >= mesh.max_lines) return error.CadTooLarge;
                    try boundary.put(out.gpa, key, .{ i, j });
                }
            }
            continue;
        }
        // Count a vertex on the plane once, and only interpolate strict
        // crossings. A tangent vertex alone does not make a contour.
        var first: ?Vec = null;
        for (t.v, 0..) |i, n| {
            const p = points[i];
            const q = points[t.v[(n + 1) % 3]];
            var hit = p;
            if (p[k] != at) {
                if (at <= @min(p[k], q[k]) or at >= @max(p[k], q[k])) continue;
                const low = if (p[k] < q[k]) p else q;
                const high = if (p[k] < q[k]) q else p;
                hit = mesh.add(low, mesh.mul(mesh.sub(high, low), (at - low[k]) / (high[k] - low[k])));
                hit[k] = at;
            }
            if (first) |prev| try segment(out, prev, hit) else first = hit;
        }
    }
    var it = boundary.valueIterator();
    while (it.next()) |edge| try segment(out, points[edge[0]], points[edge[1]]);
    for (m.lines.items) |l| {
        const p = points[l.v[0]];
        const q = points[l.v[1]];
        if (p[k] == at and q[k] == at) try segment(out, p, q);
    }
}

test "coplanar triangle soup loses the interior diagonal" {
    var m = mesh.Mesh.init(std.testing.allocator);
    defer m.deinit();
    for ([_]Vec{ .{ 0, 0, 3 }, .{ 2, 0, 3 }, .{ 0, 1, 3 }, .{ 2, 1, 3 }, .{ 0, 1, 3 }, .{ 2, -0.0, 3 } }) |p| _ = try m.point(p);
    try m.triangle(.{ 0, 1, 2 }, null);
    try m.triangle(.{ 3, 4, 5 }, null);
    var slice = mesh.Mesh.init(std.testing.allocator);
    defer slice.deinit();
    try cut(&slice, &m, .z, 3);
    try std.testing.expectEqual(4, slice.lines.items.len);
}

/// Caller owns the pixels. A null offset bisects the referenced bounds.
/// An empty or point-only intersection returns InvalidCad.
pub fn render(gpa: Allocator, m: *const mesh.Mesh, axis: Axis, at: ?f64, width: usize, height: usize) mesh.Error!mesh.Raster {
    const k = @backingInt(axis);
    const offset = at orelse blk: {
        const b = try Bounds.of(m);
        break :blk (b.lo[k] + b.hi[k]) / 2;
    };
    var slice = mesh.Mesh.init(gpa);
    defer slice.deinit();
    slice.skipped_faces = m.skipped_faces;
    try cut(&slice, m, axis, offset);
    const b = try Bounds.of(&slice);
    return sheet(gpa, &slice, mesh.sub(b.hi, b.lo), axis, false, width, height);
}

/// Front and right elevations for solids, a single face-on view for
/// planar drawings. Caller owns the pixels.
pub fn dimensions(gpa: Allocator, m: *const mesh.Mesh, width: usize, height: usize) mesh.Error!mesh.Raster {
    const b = try Bounds.of(m);
    const span = mesh.sub(b.hi, b.lo);
    const axis: Axis = if (span[2] == 0) .z else if (span[0] == 0) .x else .y;
    return sheet(gpa, m, span, axis, span[@backingInt(axis)] != 0, width, height);
}

fn float(n: usize) f64 {
    return @floatFromInt(n);
}

fn sheet(gpa: Allocator, m: *const mesh.Mesh, spans: Vec, axis: Axis, pair: bool, width: usize, height: usize) mesh.Error!mesh.Raster {
    const tile = if (pair) width / 2 else width;
    if (tile < 32 or height < 32) return error.InvalidCad;
    if (width > (1 << 27) / height) return error.CadTooLarge;
    const rgba = try gpa.alloc(u8, width * height * 4);
    errdefer gpa.free(rgba);
    @memset(rgba, 0);
    const page: mesh.Raster = .{ .width = width, .height = height, .rgba = rgba, .skipped_faces = m.skipped_faces };
    const margin = @min(46, @max(16, @min(tile, height) / 6));
    for (0..@as(usize, if (pair) 2 else 1)) |i| {
        const plane = Plane.normal(if (i == 0) axis else .x);
        const view = try m.renderView(gpa, tile - margin, height - margin, plane.view);
        defer gpa.free(view.rgba);
        const left = i * tile + (tile - margin - view.width) / 2;
        const top = (height - margin - view.height) / 2;
        const stride = view.width * 4;
        for (0..view.height) |row| {
            const dest = ((top + row) * width + left) * 4;
            @memcpy(rgba[dest..][0..stride], view.rgba[row * stride ..][0..stride]);
        }
        // Mesh.renderView crops with two pixels of padding on each side.
        const bottom = top + view.height;
        const right = left + view.width;
        const horizontal: Guide = .{ .page = page, .origin = .{ float(left + 2), float(bottom) } };
        const vertical: Guide = .{ .page = page, .origin = .{ float(right), float(bottom - 2) }, .vertical = true };
        horizontal.draw(plane.u, spans[plane.u], float(view.width -| 4), float(margin), float(i * tile), float(tile - margin));
        vertical.draw(plane.v, spans[plane.v], float(view.height -| 4), float(margin), 0, float(height - margin));
    }
    return page;
}

// Coordinates along the dimension line and outward from the drawing.
const Guide = struct {
    page: mesh.Raster,
    origin: [2]f64,
    vertical: bool = false,

    fn line(g: Guide, a: [2]f64, b: [2]f64) void {
        const dx = b[0] - a[0];
        const dy = b[1] - a[1];
        const n: usize = @intFromFloat(@max(1, @ceil(@max(@abs(dx), @abs(dy)))));
        for (0..n + 1) |j| {
            const t = float(j) / float(n);
            const u = a[0] + t * dx;
            const v = a[1] + t * dy;
            const x = @round(g.origin[0] + if (g.vertical) v else u);
            const y = @round(g.origin[1] + if (g.vertical) -u else v);
            if (x < 0 or y < 0 or x >= float(g.page.width) or y >= float(g.page.height)) continue;
            const px = (@as(usize, @intFromFloat(y)) * g.page.width + @as(usize, @intFromFloat(x))) * 4;
            g.page.rgba[px..][0..4].* = .{ 224, 145, 48, 255 };
        }
    }

    fn draw(g: Guide, axis: usize, value: f64, length: f64, margin: f64, start: f64, available: f64) void {
        if (value == 0) return;
        const offset = @round(margin * 0.3);
        g.line(.{ 0, offset }, .{ length, offset });
        for ([_]f64{ 0, length }) |end| {
            g.line(.{ end, 0 }, .{ end, offset + 2 });
            g.line(.{ end - 2, offset + 2 }, .{ end + 2, offset - 2 });
        }
        var buf: [40]u8 = undefined;
        const name = "XYZ"[axis];
        const text = if (value < 0.001 or value >= 1e6)
            std.fmt.bufPrint(&buf, "{c} {e:.3}", .{ name, value }) catch unreachable
        else blk: {
            const fixed = std.fmt.bufPrint(&buf, "{c} {d:.3}", .{ name, value }) catch unreachable;
            break :blk std.mem.trimEnd(u8, std.mem.trimEnd(u8, fixed, "0"), ".");
        };
        var units: f64 = 0;
        for (text) |ch| units += font.glyph(ch).width + font.gap;
        const scale = @min(margin / 14, (available - 2) / units);
        const center = if (g.vertical) g.origin[1] - available / 2 else start + available / 2 - g.origin[0];
        var pen = center - (units - font.gap) * scale / 2;
        for (text) |ch| {
            const glyph = font.glyph(ch);
            var strokes = std.mem.tokenizeScalar(u8, glyph.strokes, ' ');
            while (strokes.next()) |stroke| {
                var last: ?[2]f64 = null;
                var i: usize = 0;
                while (i < stroke.len) : (i += 2) {
                    const p: [2]f64 = .{ pen + float(stroke[i] - '0') * scale, margin * 0.68 + (5 - float(stroke[i + 1] - '0')) * scale };
                    if (last) |q| g.line(q, p);
                    last = p;
                }
            }
            pen += (glyph.width + font.gap) * scale;
        }
    }
};

test "model and cut dimension sheets" {
    const gpa = std.testing.allocator;
    var m = mesh.Mesh.init(gpa);
    defer m.deinit();
    for ([_]Vec{ .{ 0, 0, 0 }, .{ 6, 0, 0 }, .{ 0, 4, 8 } }) |p| _ = try m.point(p);
    try m.triangle(.{ 0, 1, 2 }, null);
    const full = try dimensions(gpa, &m, 320, 200);
    defer gpa.free(full.rgba);
    const slice = try render(gpa, &m, .x, null, 320, 200);
    defer gpa.free(slice.rgba);
    try std.testing.expect(!std.mem.eql(u8, full.rgba, slice.rgba));
    // This cut fills the height; only the numeric label reaches this band.
    try std.testing.expect(std.mem.indexOf(u8, slice.rgba[188 * 320 * 4 ..], &.{ 224, 145, 48, 255 }) != null);
    _ = try m.point(.{ 100, 100, 100 });
    const mid = try render(gpa, &m, .x, 3, 320, 200);
    defer gpa.free(mid.rgba);
    try std.testing.expectEqualSlices(u8, slice.rgba, mid.rgba);
    try std.testing.expectError(error.InvalidCad, render(gpa, &m, .x, 6, 320, 200));
    try std.testing.expectError(error.InvalidCad, render(gpa, &m, .x, 7, 320, 200));
    try std.testing.expectError(error.InvalidCad, render(gpa, &m, .x, std.math.nan(f64), 320, 200));
}

test "a tapered surface measures the interpolated span on all axes" {
    for ([_]Axis{ .x, .y, .z }) |axis| {
        var m = mesh.Mesh.init(std.testing.allocator);
        defer m.deinit();
        const plane = Plane.normal(axis);
        const k = @backingInt(axis);
        var p: Vec = @splat(0);
        _ = try m.point(p);
        p[plane.u] = 12;
        _ = try m.point(p);
        p[plane.u] = 0;
        p[plane.v] = 8;
        p[k] = 4;
        _ = try m.point(p);
        try m.triangle(.{ 0, 1, 2 }, null);
        var slice = mesh.Mesh.init(std.testing.allocator);
        defer slice.deinit();
        try cut(&slice, &m, axis, 1);
        const b = try Bounds.of(&slice);
        try std.testing.expectEqual(1, slice.lines.items.len);
        try std.testing.expectEqual(9, b.hi[plane.u] - b.lo[plane.u]);
        try std.testing.expectEqual(2, b.lo[plane.v]);
        try std.testing.expectEqual(1, b.hi[k]);
    }
}

test "square ring subtracts bore, counts both perimeters and measures least gap even at cap" {
    var m = mesh.Mesh.init(std.testing.allocator);
    defer m.deinit();
    for ([_][2]f64{ .{ -1, -1 }, .{ 1, -1 }, .{ 1, 1 }, .{ -1, 1 } }) |xy| {
        for ([_]f64{ 0, 6 }) |z| for ([_]f64{ 5, 3 }) |r| {
            _ = try m.point(.{ 1e10 + xy[0] * r, xy[1] * r, z });
        };
    }
    for (0..4) |i| {
        const a: u32 = @intCast(4 * i);
        const b = (a + 4) % 16;
        for ([_][2]u32{ .{ 0, 2 }, .{ 1, 3 }, .{ 0, 1 }, .{ 2, 3 } }) |edge| {
            const u, const v = edge;
            try m.triangle(.{ a + u, b + u, b + v }, null);
            try m.triangle(.{ a + u, a + v, b + v }, null);
        }
    }
    for ([_]?f64{ null, 6 }) |at| {
        const r = try measure(m.gpa, &m, .z, at);
        try std.testing.expectEqual(at orelse 3, r.at);
        try std.testing.expectEqual([2]f64{ 10, 10 }, r.spans);
        try std.testing.expectEqual(.closed, r.contours.status);
        try std.testing.expectEqual(64, r.contours.area.?);
        try std.testing.expectEqual(64, r.contours.perimeter.?);
        try std.testing.expectEqual(2, r.contours.min_wall_gap.?);
        try std.testing.expectEqual(1, r.contours.holes.?);
        const json = try std.json.Stringify.valueAlloc(m.gpa, r, .{});
        defer m.gpa.free(json);
        try std.testing.expect(std.mem.indexOf(u8, json, "\"closed\"") != null);
    }
    const across = try measure(m.gpa, &m, .x, null);
    try std.testing.expectEqual(24, across.contours.area.?);
    try std.testing.expectEqual(0, across.contours.holes.?);
    try std.testing.expectEqual(null, across.contours.min_wall_gap);
}

test "open face retains transverse measurements only" {
    var m = mesh.Mesh.init(std.testing.allocator);
    defer m.deinit();
    for ([_]Vec{ .{ 0, 0, 0 }, .{ 6, 0, 0 }, .{ 0, 4, 8 }, @splat(99) }) |p| _ = try m.point(p);
    try m.triangle(.{ 0, 1, 2 }, null);
    const r = try measure(m.gpa, &m, .y, null);
    try std.testing.expectEqual(2, r.at);
    try std.testing.expectEqual([2]Axis{ .x, .z }, r.transverse_axes);
    try std.testing.expectEqual([2]f64{ 3, 0 }, r.spans);
    try std.testing.expectEqual(.open, r.contours.status);
    try std.testing.expectEqual(null, r.contours.area);
    try std.testing.expectEqual(null, r.contours.perimeter);
    for ([_]f64{ 4, 7, std.math.inf(f64), std.math.nan(f64) }) |at| try std.testing.expectError(error.InvalidCad, measure(m.gpa, &m, .y, at));
}

test "self-intersection, skipped faces and contour work limit" {
    var m = mesh.Mesh.init(std.testing.allocator);
    defer m.deinit();
    for ([_]Vec{ .{ 0, 0, 0 }, .{ 4, 4, 0 }, .{ 0, 4, 0 }, .{ 3, 0, 0 } }) |p| _ = try m.point(p);
    for (0..4) |i| try m.line(.{ @intCast(i), @intCast((i + 1) % 4) }, null);
    try std.testing.expectEqual(.inconsistent, (try measure(m.gpa, &m, .z, null)).contours.status);
    m.skipped_faces = 1;
    try std.testing.expectEqual(.incomplete, (try measure(m.gpa, &m, .z, null)).contours.status);
    m.skipped_faces = 0;
    while (m.lines.items.len <= metrics.max_segments) try m.line(.{ 0, 1 }, null);
    const r = try measure(m.gpa, &m, .z, null);
    try std.testing.expectEqual(.limit, r.contours.status);
    try std.testing.expectEqual(null, r.contours.area);
    try std.testing.expectEqual([2]f64{ 4, 4 }, r.spans);
}
