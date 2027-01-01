//! Opt-in estimate for straight, Z-aligned circular annular bands only.
//! Not a jewelry sizer, solid validator, or fit for fillets and settings.
//! Dimensions are in the preview mesh's units. Ignore wire overlays.
const std = @import("std");
const mesh = @import("mesh.zig");
const Vec = mesh.Vec;
const turn = 2 * std.math.pi;

pub const Report = struct {
    outer_diameter: f64,
    inner_diameter: f64,
    axial_width: f64,
    radial_thickness: f64,
};

fn radius(p: Vec) f64 {
    return @sqrt(p[0] * p[0] + p[1] * p[1]);
}

fn cross(a: Vec, b: Vec) f64 {
    return a[0] * b[1] - a[1] * b[0];
}

// Three well separated rim vertices give the circumcenter even when the
// tessellation misses the quadrants (a bounds midpoint would drift).
fn center(a: Vec, b: Vec, c: Vec) mesh.Error!Vec {
    const u = mesh.sub(b, a);
    const v = mesh.sub(c, a);
    const d = 2 * cross(u, v);
    const uu = u[0] * u[0] + u[1] * u[1];
    const vv = v[0] * v[0] + v[1] * v[1];
    if (uu < 1e-100 or @abs(d) < uu * 0.1) return error.UnsupportedCad;
    return .{ a[0] + (uu * v[1] - vv * u[1]) / d, a[1] + (vv * u[0] - uu * v[0]) / d, 0 };
}

const Span = struct {
    start: f64,
    end: f64,

    fn less(_: void, a: Span, b: Span) bool {
        return a.start < b.start;
    }
};

const Wall = struct {
    r: f64,
    area: f64 = 0,
    section_area: f64 = 0,
    spans: std.ArrayList(Span) = .empty,

    fn add(w: *Wall, gpa: std.mem.Allocator, tri: [3]Vec, mid: f64, area: f64) mesh.Error!void {
        w.area += area;
        var first: ?Vec = null;
        for (tri, 0..) |p, i| {
            const q = tri[(i + 1) % 3];
            // Demand cylindrical vertices and reject coarse polygons (more
            // than 1% chord sag). Section points themselves lie on chords.
            if (@abs(radius(p) - w.r) > w.r * 0.001 or radius(mesh.sub(q, p)) > w.r * 0.28) return error.UnsupportedCad;
            // Half-open so a shared edge exactly on the plane counts once.
            if ((p[2] < mid) == (q[2] < mid)) continue;
            const hit = mesh.add(p, mesh.mul(mesh.sub(q, p), (mid - p[2]) / (q[2] - p[2])));
            if (first) |prev| {
                const a = std.math.atan2(prev[1], prev[0]);
                const b = std.math.atan2(hit[1], hit[0]);
                const det = cross(prev, hit);
                w.section_area += @abs(det) / 2;
                if (a != b) try w.spans.append(gpa, if (det >= 0) .{ .start = a, .end = b } else .{ .start = b, .end = a });
            } else first = hit;
        }
    }

    fn check(w: *Wall, height: f64) mesh.Error!void {
        const expected = turn * w.r * height;
        if (@abs(w.area - expected) > expected * 0.01) return error.UnsupportedCad;
        // Every angle must occur exactly once, including across atan2's cut.
        const spans = w.spans.items;
        if (spans.len < 23) return error.UnsupportedCad;
        std.sort.heap(Span, spans, {}, Span.less);
        var gap: f64 = 0;
        var sweep: f64 = 0;
        for (spans, 0..) |s, i| {
            const next = spans[(i + 1) % spans.len];
            const delta = @abs(next.start - s.end);
            gap += @min(delta, turn - delta);
            sweep += @mod(s.end - s.start, turn);
        }
        if (gap > 0.0001 or @abs(sweep - turn) > 0.0001) return error.UnsupportedCad;
    }
};

/// UnsupportedCad: not enough evidence for this specific profile. Work is
/// linear in mesh size plus O(k log k) for k midplane cuts, bounded by the
/// preview triangle limit. No assumption of shared indices or winding.
pub fn measure(gpa: std.mem.Allocator, m: *const mesh.Mesh) mesh.Error!Report {
    const tris = m.triangles.items;
    const points = m.points.items;
    if (tris.len > mesh.max_triangles) return error.CadTooLarge;
    if (m.skipped_faces != 0 or tris.len == 0) return error.UnsupportedCad;
    var left: Vec = .{ std.math.inf(f64), 0, 0 };
    var right: Vec = .{ -std.math.inf(f64), 0, 0 };
    var top: Vec = .{ 0, -std.math.inf(f64), 0 };
    var lo = std.math.inf(f64);
    var hi = -std.math.inf(f64);
    for (tris) |t| for (t.v) |i| {
        if (i >= points.len) return error.InvalidCad;
        const p = points[i];
        if (p[0] < left[0]) left = p;
        if (p[0] > right[0]) right = p;
        if (p[1] > top[1]) top = p;
        lo = @min(lo, p[2]);
        hi = @max(hi, p[2]);
    };
    const origin = try center(left, right, top);
    const height = hi - lo;
    const outer = radius(mesh.sub(right, origin));
    if (height <= outer * 1e-8) return error.UnsupportedCad;
    var inner = outer;
    for (tris) |t| for (t.v) |i| {
        inner = @min(inner, radius(mesh.sub(points[i], origin)));
    };
    if (inner < outer * 0.001 or inner > outer * 0.99) return error.UnsupportedCad;

    var walls = [2]Wall{ .{ .r = inner }, .{ .r = outer } };
    defer for (&walls) |*w| w.spans.deinit(gpa);
    var caps = [2]f64{ 0, 0 };
    for (tris) |t| {
        var tri: [3]Vec = undefined;
        for (t.v, 0..) |i, j| tri[j] = mesh.sub(points[i], origin);
        const a, const b, const c = tri;
        const n = mesh.cross(mesh.sub(b, a), mesh.sub(c, a));
        const area = @sqrt(mesh.dot(n, n)) / 2;
        if (area == 0) continue;
        const bottom = @max(a[2], b[2], c[2]) <= lo + height * 1e-7;
        const upper = @min(a[2], b[2], c[2]) >= hi - height * 1e-7;
        if (bottom or upper) {
            // Area alone can miss a cap over a small bore. Test the
            // projected triangle against the clear disk inside the chords.
            var outside = false;
            for (tri, 0..) |p, i| {
                if (radius(p) > outer * 1.001) return error.UnsupportedCad;
                const q = tri[(i + 1) % 3];
                if (cross(p, q) * n[2] < 0) outside = true;
                const d = mesh.sub(q, p);
                const len2 = d[0] * d[0] + d[1] * d[1];
                if (len2 == 0) continue;
                const t_edge = std.math.clamp(-(p[0] * d[0] + p[1] * d[1]) / len2, 0, 1);
                if (radius(mesh.add(p, mesh.mul(d, t_edge))) < inner * 0.99) return error.UnsupportedCad;
            }
            if (!outside) return error.UnsupportedCad;
            caps[@intFromBool(upper)] += area;
        } else {
            const wall = &walls[@intFromBool(radius(a) > (inner + outer) / 2)];
            try wall.add(gpa, tri, lo + height / 2, area);
        }
    }
    for (&walls) |*w| try w.check(height);
    // Compare with polygonal section, not ideal circles: both caps should
    // cover the same annulus even on a relatively coarse STL.
    const annulus = walls[1].section_area - walls[0].section_area;
    if (annulus <= 0) return error.UnsupportedCad;
    for (caps) |area| if (@abs(area - annulus) > annulus * 0.01) return error.UnsupportedCad;
    return .{ .outer_diameter = 2 * outer, .inner_diameter = 2 * inner, .axial_width = height, .radial_thickness = outer - inner };
}

fn band(count: usize, offset: Vec, bore: f64) !mesh.Mesh {
    var m = mesh.Mesh.init(std.testing.allocator);
    errdefer m.deinit();
    for (0..count) |i| {
        const theta = turn * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(count)) + 0.17;
        for ([_]f64{ 0, 6 }) |z| for ([_]f64{ 20, bore }) |r| {
            _ = try m.point(mesh.add(offset, .{ r * @cos(theta), r * @sin(theta), z }));
        };
    }
    for (0..count) |i| {
        const a: u32 = @intCast(4 * i);
        const b: u32 = @intCast(4 * ((i + 1) % count));
        for ([_][2]u32{ .{ 0, 2 }, .{ 1, 3 }, .{ 0, 1 }, .{ 2, 3 } }) |edge| {
            const u, const v = edge;
            try m.triangle(.{ a + u, b + u, b + v }, null);
            try m.triangle(.{ a + u, a + v, b + v }, null);
        }
    }
    return m;
}

test "translated odd tessellation and centered ring" {
    for ([_]usize{ 25, 48 }, [_]Vec{ .{ -100, 231, -4 }, .{ 0, 0, 0 } }) |n, offset| {
        var m = try band(n, offset, 12);
        defer m.deinit();
        _ = try m.point(.{ 500, 500, 500 }); // unused
        const r = try measure(std.testing.allocator, &m);
        try std.testing.expectApproxEqAbs(40.0, r.outer_diameter, 1e-8);
        try std.testing.expectApproxEqAbs(24.0, r.inner_diameter, 1e-8);
        try std.testing.expectApproxEqAbs(6.0, r.axial_width, 1e-8);
        try std.testing.expectApproxEqAbs(8.0, r.radial_thickness, 1e-8);
    }
}

test "a narrow bore plugged at one end is not a through hole" {
    var m = try band(48, @splat(0), 1);
    defer m.deinit();
    for (1..47) |i| {
        const b: u32 = @intCast(4 * i + 1);
        try m.triangle(.{ 1, b, b + 4 }, null);
    }
    try std.testing.expectError(error.UnsupportedCad, measure(std.testing.allocator, &m));
}

test "solid disc, coarse polygon, open arc, oval, eccentric bore and missing caps" {
    const Shape = enum { disc, polygon, arc, oval, eccentric, uncapped };
    inline for (std.meta.tags(Shape)) |shape| {
        var m = try band(if (shape == .polygon) 12 else 48, @splat(0), if (shape == .disc) 0 else 12);
        defer m.deinit();
        switch (shape) {
            .arc => m.triangles.items.len -= 8,
            .oval => for (m.points.items) |*p| {
                p[0] *= 1.1;
            },
            .eccentric => for (m.points.items, 0..) |*p, i| {
                if (i % 2 == 1) p[0] += 0.5;
            },
            .uncapped => for (m.triangles.items, 0..) |*t, i| {
                if (i % 8 >= 4) t.v = @splat(0);
            },
            else => {},
        }
        try std.testing.expectError(error.UnsupportedCad, measure(std.testing.allocator, &m));
    }
}
