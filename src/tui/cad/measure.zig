//! Measurements in mesh units. These describe the tessellation, not an
//! inferred solid. In particular, a bounding box is not a wall gauge.
const std = @import("std");
const mesh = @import("mesh.zig");
const Vec = mesh.Vec;
const Allocator = std.mem.Allocator;

pub fn distance(a: Vec, b: Vec) f64 {
    const d = mesh.sub(a, b);
    return @sqrt(mesh.dot(d, d));
}

pub const Bounds = struct {
    lo: Vec = @splat(std.math.inf(f64)),
    hi: Vec = @splat(-std.math.inf(f64)),

    fn include(b: *Bounds, points: []const Vec, i: u32) mesh.Error!void {
        if (i >= points.len) return error.InvalidCad;
        for (points[i], 0..) |x, k| {
            if (!std.math.isFinite(x) or @abs(x) > 1e15) return error.InvalidCad;
            b.lo[k] = @min(b.lo[k], x);
            b.hi[k] = @max(b.hi[k], x);
        }
    }

    pub fn of(m: *const mesh.Mesh) mesh.Error!Bounds {
        if (m.points.items.len > mesh.max_points or m.triangles.items.len > mesh.max_triangles or m.lines.items.len > mesh.max_lines) return error.CadTooLarge;
        var b: Bounds = .{};
        for (m.triangles.items) |t| for (t.v) |i| try b.include(m.points.items, i);
        for (m.lines.items) |l| for (l.v) |i| try b.include(m.points.items, i);
        if (b.lo[0] > b.hi[0]) return error.InvalidCad;
        return b;
    }
};

pub const Model = struct { bounds: [2]Vec, extent: Vec, diagonal: f64, min_axis_extent: f64 };

pub fn model(m: *const mesh.Mesh) mesh.Error!Model {
    const b = try Bounds.of(m);
    const d = mesh.sub(b.hi, b.lo);
    return .{ .bounds = .{ b.lo, b.hi }, .extent = d, .diagonal = distance(b.lo, b.hi), .min_axis_extent = @min(d[0], d[1], d[2]) };
}

// Limit quadratic intersection and containment checks independently of
// mesh size. Above this, the caller can still report the cut bounds.
pub const max_segments = 4096;
pub const Contours = struct {
    status: enum { closed, open, inconsistent, incomplete, limit },
    loops: ?usize = null,
    holes: ?usize = null,
    area: ?f64 = null,
    perimeter: ?f64 = null,
    /// Only for one outer loop and one hole: least boundary separation.
    min_wall_gap: ?f64 = null,
};

const Point = [2]f64;
fn same(a: Point, b: Point) bool {
    return a[0] == b[0] and a[1] == b[1];
}
fn side(a: Point, b: Point, p: Point) f64 {
    return (b[0] - a[0]) * (p[1] - a[1]) - (b[1] - a[1]) * (p[0] - a[0]);
}
fn squared(a: Point, b: Point) f64 {
    const x = a[0] - b[0];
    const y = a[1] - b[1];
    return x * x + y * y;
}
const Edge = struct {
    a: Point,
    b: Point,

    fn crosses(e: Edge, f: Edge) bool {
        // At a shared endpoint, only collinear backtracking overlaps.
        for ([_]Point{ e.a, e.b }, [_]Point{ e.b, e.a }) |a, b| {
            if (!same(a, f.a) and !same(a, f.b)) continue;
            const c = if (same(a, f.a)) f.b else f.a;
            return side(a, b, c) == 0 and (b[0] - a[0]) * (c[0] - a[0]) + (b[1] - a[1]) * (c[1] - a[1]) > 0;
        }
        for (0..2) |i| {
            if (@max(e.a[i], e.b[i]) < @min(f.a[i], f.b[i]) or @max(f.a[i], f.b[i]) < @min(e.a[i], e.b[i])) return false;
        }
        return straddles(e, f) and straddles(f, e);
    }
    fn straddles(e: Edge, f: Edge) bool {
        const x = side(e.a, e.b, f.a);
        const y = side(e.a, e.b, f.b);
        return x == 0 or y == 0 or (x < 0) != (y < 0);
    }
    fn gap2(e: Edge, p: Point) f64 {
        const x = e.b[0] - e.a[0];
        const y = e.b[1] - e.a[1];
        const t = std.math.clamp(((p[0] - e.a[0]) * x + (p[1] - e.a[1]) * y) / squared(e.a, e.b), 0, 1);
        return squared(p, .{ e.a[0] + t * x, e.a[1] + t * y });
    }
};

/// Assemble disjoint simple cycles. Exact duplicates occur at coplanar
/// caps, shared edges and wire overlays. Don't snap nearby open endpoints.
pub fn contours(gpa: Allocator, slice: *const mesh.Mesh, u: usize, v: usize) mesh.Error!Contours {
    const lines = slice.lines.items;
    if (lines.len > max_segments) return .{ .status = .limit };
    const storage = try gpa.alloc(Edge, lines.len);
    defer gpa.free(storage);
    var n: usize = 0;
    outer: for (lines) |line| {
        const p = slice.points.items[line.v[0]];
        const q = slice.points.items[line.v[1]];
        const e = Edge{ .a = .{ p[u], p[v] }, .b = .{ q[u], q[v] } };
        for (storage[0..n]) |f| {
            if ((same(e.a, f.a) and same(e.b, f.b)) or (same(e.a, f.b) and same(e.b, f.a))) continue :outer;
            if (e.crosses(f)) return .{ .status = .inconsistent };
        }
        storage[n] = e;
        n += 1;
    }
    const edges = storage[0..n];
    var start: usize = 0;
    var loops: usize = 0;
    var holes: usize = 0;
    var area: f64 = 0;
    var perimeter: f64 = 0;
    var gap2 = std.math.inf(f64);
    while (start < n) {
        const origin = edges[start].a;
        var end = start;
        var twice: f64 = 0;
        while (true) {
            const e = edges[end];
            twice += side(origin, e.a, e.b);
            perimeter += @sqrt(squared(e.a, e.b));
            end += 1;
            var next: ?usize = null;
            for (edges[end..], end..) |f, i| {
                if (!same(e.b, f.a) and !same(e.b, f.b)) continue;
                if (next != null or same(e.b, origin)) return .{ .status = .inconsistent };
                next = i;
            }
            if (same(e.b, origin)) break;
            const i = next orelse return .{ .status = .open };
            std.mem.swap(Edge, &edges[end], &edges[i]);
            if (same(edges[end].b, e.b)) std.mem.swap(Point, &edges[end].a, &edges[end].b);
        }
        if (twice == 0) return .{ .status = .inconsistent };
        // Half-open ray test against every other loop, independent of winding.
        var hole = false;
        for (edges, 0..) |e, i| {
            if (i >= start and i < end) continue;
            if ((e.a[1] > origin[1]) != (e.b[1] > origin[1]) and
                (side(e.a, e.b, origin) > 0) == (e.b[1] > e.a[1])) hole = !hole;
            if (loops == 1 and end == n) for (edges[start..end]) |f| {
                gap2 = @min(gap2, e.gap2(f.a), f.gap2(e.a));
            };
        }
        loops += 1;
        if (hole) holes += 1;
        area += (if (hole) -@abs(twice) else @abs(twice)) / 2;
        start = end;
    }
    if (area <= 0) return .{ .status = .inconsistent };
    return .{ .status = .closed, .loops = loops, .holes = holes, .area = area, .perimeter = perimeter, .min_wall_gap = if (loops == 2 and holes == 1) @sqrt(gap2) else null };
}

test "model distance and smallest axis ignore stray points" {
    var m = mesh.Mesh.init(std.testing.allocator);
    defer m.deinit();
    try m.line(.{ try m.point(.{ 0, 0, 0 }), try m.point(.{ 3, 4, 12 }) }, null);
    _ = try m.point(@splat(99));
    const r = try model(&m);
    try std.testing.expectEqual(13, r.diagonal);
    try std.testing.expectEqual(3, r.min_axis_extent);
}
