//! Bounded floating-point checks on the tessellation, not proof of solid
//! validity. Wires are ignored. Tangencies, T-junctions and near-coplanar
//! features below the local tolerance can escape these checks.
const std = @import("std");
const mesh = @import("mesh.zig");
const Vec = mesh.Vec;
const Allocator = std.mem.Allocator;

pub const Report = struct {
    passed: bool = false,
    skipped_faces: usize = 0,
    degenerates: usize = 0,
    boundary_edges: usize = 0,
    nonmanifold_edges: usize = 0,
    winding_conflicts: usize = 0,
    disconnected_vertex_fans: usize = 0,
    /// Unordered pairs of coincident triangles, regardless of orientation.
    duplicate_pairs: usize = 0,
    /// Proper, non-coplanar interior crossings. Shared edges and mere
    /// vertex contacts don't count. Positive-area coplanar overlaps fail
    /// separately, excluding the exact duplicates counted above.
    self_intersections: usize = 0,
    coplanar_overlaps: usize = 0,
    /// Edge-connected components of nondegenerate triangles, even if open.
    shells: usize = 0,
    /// Orientation is assessed only after topology and pair checks pass.
    orientation_checked: bool = false,
    inverted_shells: usize = 0,
    zero_volume_shells: usize = 0,
};

const Bounds = struct {
    lo: Vec = @splat(std.math.inf(f64)),
    hi: Vec = @splat(-std.math.inf(f64)),

    fn include(b: *Bounds, p: Vec) void {
        for (0..3) |i| {
            b.lo[i] = @min(b.lo[i], p[i]);
            b.hi[i] = @max(b.hi[i], p[i]);
        }
    }

    fn contains(b: Bounds, other: Bounds) bool {
        for (0..3) |i| if (b.lo[i] > other.lo[i] or b.hi[i] < other.hi[i]) return false;
        return true;
    }
};

const Face = struct {
    v: [3]u32,
    bounds: Bounds = .{},
    shell: u32 = undefined,

    fn tri(f: Face, p: []const Vec) [3]Vec {
        return .{ p[f.v[0]], p[f.v[1]], p[f.v[2]] };
    }

    fn byStart(axis: usize, a: Face, b: Face) bool {
        return a.bounds.lo[axis] < b.bounds.lo[axis];
    }

    fn byShell(_: void, a: Face, b: Face) bool {
        return a.shell < b.shell;
    }
};

fn normal(t: [3]Vec) Vec {
    return mesh.cross(mesh.sub(t[1], t[0]), mesh.sub(t[2], t[0]));
}

fn before(p: []const Vec, a: u32, b: u32) bool {
    for (p[a], p[b]) |x, y| if (x != y) return x < y;
    return false;
}

fn prepare(gpa: Allocator, m: *const mesh.Mesh, storage: []Face, r: *Report) mesh.Error![]Face {
    const p = m.points.items;
    const order = try gpa.alloc(u32, p.len);
    defer gpa.free(order);
    const ids = try gpa.alloc(u32, p.len);
    defer gpa.free(ids);
    for (order, 0..) |*id, i| id.* = @intCast(i);
    std.mem.sortUnstable(u32, order, p, before);
    var first = order[0];
    for (order) |i| {
        if (!std.mem.eql(f64, &p[first], &p[i])) first = i;
        ids[i] = first;
    }
    var n: usize = 0;
    for (m.triangles.items) |t| {
        var f: Face = .{ .v = undefined };
        for (t.v, &f.v) |i, *v| {
            if (i >= p.len) return error.InvalidCad;
            v.* = ids[i];
            f.bounds.include(p[i]);
        }
        const cross = normal(f.tri(p));
        if (mesh.dot(cross, cross) == 0) {
            r.degenerates += 1;
            continue;
        }
        storage[n] = f;
        n += 1;
    }
    return storage[0..n];
}

const Edge = struct {
    lo: u32,
    hi: u32,
    corner: u32,
    reversed: bool,

    fn less(_: void, a: Edge, b: Edge) bool {
        return if (a.lo == b.lo) a.hi < b.hi else a.lo < b.lo;
    }

    fn end(e: Edge, high: bool) u32 {
        return if (e.reversed == high) e.corner else e.corner / 3 * 3 + (e.corner + 1) % 3;
    }
};

fn root(parent: []u32, id: u32) u32 {
    var i = id;
    while (parent[i] != i) {
        parent[i] = parent[parent[i]];
        i = parent[i];
    }
    return i;
}

fn join(parent: []u32, a: u32, b: u32) void {
    const x = root(parent, a);
    const y = root(parent, b);
    parent[@max(x, y)] = @min(x, y);
}

fn topology(gpa: Allocator, faces: []Face, points: usize, r: *Report) !void {
    const edges = try gpa.alloc(Edge, 3 * faces.len);
    defer gpa.free(edges);
    const shells = try gpa.alloc(u32, faces.len);
    defer gpa.free(shells);
    const fans = try gpa.alloc(u32, edges.len);
    defer gpa.free(fans);
    for (faces, 0..) |f, i| {
        shells[i] = @intCast(i);
        for (f.v, 0..) |a, k| {
            const b = f.v[(k + 1) % 3];
            const c = 3 * i + k;
            fans[c] = @intCast(c);
            edges[c] = .{ .lo = @min(a, b), .hi = @max(a, b), .corner = @intCast(c), .reversed = a > b };
        }
    }
    std.mem.sortUnstable(Edge, edges, {}, Edge.less);
    var i: usize = 0;
    while (i < edges.len) {
        const start = i;
        const a = edges[i];
        i += 1;
        while (i < edges.len and edges[i].lo == a.lo and edges[i].hi == a.hi) : (i += 1) {
            const b = edges[i];
            join(shells, a.corner / 3, b.corner / 3);
            join(fans, a.end(false), b.end(false));
            join(fans, a.end(true), b.end(true));
        }
        switch (i - start) {
            1 => r.boundary_edges += 1,
            2 => if (a.reversed == edges[start + 1].reversed) {
                r.winding_conflicts += 1;
            },
            else => r.nonmanifold_edges += 1,
        }
    }
    // Edge incidence alone misses two closed surfaces pinched at a vertex.
    const seen = try gpa.alloc(bool, points);
    defer gpa.free(seen);
    @memset(seen, false);
    for (faces, 0..) |*f, j| {
        f.shell = root(shells, @intCast(j));
        if (f.shell == j) r.shells += 1;
        for (f.v, 0..) |v, k| {
            const c = 3 * j + k;
            if (fans[c] != c) continue;
            if (seen[v]) r.disconnected_vertex_fans += 1;
            seen[v] = true;
        }
    }
}

fn dominant(v: Vec) usize {
    var i: usize = 0;
    for (1..3) |j| if (@abs(v[j]) > @abs(v[i])) {
        i = j;
    };
    return i;
}

fn distances(t: [3]Vec, origin: Vec, n: Vec, eps: f64) Vec {
    var d: Vec = undefined;
    for (t, &d) |p, *s| {
        const x = mesh.dot(mesh.sub(p, origin), n);
        s.* = if (@abs(x) <= eps) 0 else x;
    }
    return d;
}

// Cut the triangle with the other's plane. A proper cut must have vertices
// strictly on both sides. Project its two endpoints onto the common line.
fn interval(t: [3]Vec, d: Vec, origin: Vec, axis: usize) ?[2]f64 {
    if (@min(d[0], d[1], d[2]) >= 0 or @max(d[0], d[1], d[2]) <= 0) return null;
    var ends: [2]f64 = undefined;
    var count: usize = 0;
    for (d, 0..) |s, i| {
        const j = (i + 1) % 3;
        if (s != 0 and (d[j] == 0 or (s < 0) == (d[j] < 0))) continue;
        ends[count] = (t[i][axis] - origin[axis]) + (t[j][axis] - t[i][axis]) * (s / (s - d[j]));
        count += 1;
    }
    return .{ @min(ends[0], ends[1]), @max(ends[0], ends[1]) };
}

fn separated(a: [3]Vec, b: [3]Vec, n: Vec, eps: f64) bool {
    for (a, 0..) |p, i| {
        const inward = mesh.unit(mesh.cross(n, mesh.sub(a[(i + 1) % 3], p)));
        for (b) |q| {
            if (mesh.dot(mesh.sub(q, p), inward) > eps) break;
        } else return true;
    }
    return false;
}

fn pair(p: []const Vec, f: Face, g: Face, r: *Report) void {
    var shared: usize = 0;
    for (f.v) |v| if (std.mem.indexOfScalar(u32, &g.v, v) != null) {
        shared += 1;
    };
    if (shared == 3) {
        r.duplicate_pairs += 1;
        return;
    }
    const a = f.tri(p);
    const b = g.tri(p);
    const na = mesh.unit(normal(a));
    const nb = mesh.unit(normal(b));
    const size = mesh.add(mesh.sub(f.bounds.hi, f.bounds.lo), mesh.sub(g.bounds.hi, g.bounds.lo));
    const eps = size[dominant(size)] * 1e-12;
    const da = distances(a, b[0], nb, eps);
    const db = distances(b, a[0], na, eps);
    if (std.mem.allEqual(f64, &da, 0) and std.mem.allEqual(f64, &db, 0)) {
        if (!separated(a, b, na, eps) and !separated(b, a, nb, eps)) r.coplanar_overlaps += 1;
        return;
    }
    if (shared >= 2) return;
    const axis = dominant(mesh.cross(na, nb));
    const x = interval(a, da, a[0], axis) orelse return;
    const y = interval(b, db, a[0], axis) orelse return;
    if (@min(x[1], y[1]) - @max(x[0], y[0]) > eps) r.self_intersections += 1;
}

fn sweep(faces: []Face, p: []const Vec, r: *Report, budget: usize) mesh.Error!void {
    var bounds: Bounds = .{};
    for (faces) |f| {
        bounds.include(f.bounds.lo);
        bounds.include(f.bounds.hi);
    }
    const axis = dominant(mesh.sub(bounds.hi, bounds.lo));
    std.mem.sortUnstable(Face, faces, axis, Face.byStart);
    var remaining = budget;
    for (faces, 0..) |f, i| {
        candidates: for (faces[i + 1 ..]) |g| {
            if (g.bounds.lo[axis] > f.bounds.hi[axis]) break;
            if (remaining == 0) return error.CadTooLarge;
            remaining -= 1;
            for (0..3) |k| if (f.bounds.lo[k] > g.bounds.hi[k] or g.bounds.lo[k] > f.bounds.hi[k]) continue :candidates;
            if (remaining < 8) return error.CadTooLarge;
            remaining -= 8;
            pair(p, f, g, r);
        }
    }
}

// Solid angle avoids ray/edge tie breaking. A closed surface subtends
// +/-4pi inside and zero outside, independently of its genus or winding.
fn inside(p: []const Vec, faces: []const Face, q: Vec) bool {
    var angle: f64 = 0;
    for (faces) |f| {
        var t = f.tri(p);
        for (&t) |*v| v.* = mesh.unit(mesh.sub(v.*, q));
        const a, const b, const c = t;
        angle += 2 * std.math.atan2(mesh.dot(a, mesh.cross(b, c)), 1 + mesh.dot(a, b) + mesh.dot(b, c) + mesh.dot(c, a));
    }
    return @abs(angle) > 2 * std.math.pi;
}

fn orientation(gpa: Allocator, faces: []Face, p: []const Vec, r: *Report) mesh.Error!void {
    const Shell = struct { bounds: Bounds = .{}, faces: []const Face, volume6: f64 = 0 };
    const groups = try gpa.alloc(Shell, r.shells);
    defer gpa.free(groups);
    std.mem.sortUnstable(Face, faces, {}, Face.byShell);
    var i: usize = 0;
    for (groups) |*s| {
        const start = i;
        const origin = p[faces[i].v[0]];
        s.* = .{ .faces = undefined };
        while (i < faces.len and faces[i].shell == faces[start].shell) : (i += 1) {
            const f = faces[i];
            s.bounds.include(f.bounds.lo);
            s.bounds.include(f.bounds.hi);
            const t = f.tri(p);
            s.volume6 += mesh.dot(mesh.sub(t[0], origin), normal(t));
        }
        s.faces = faces[start..i];
    }
    var remaining: usize = 1 << 24;
    for (groups, 0..) |s, j| {
        if (s.volume6 == 0) {
            r.zero_volume_shells += 1;
            continue;
        }
        var cavity = false;
        for (groups, 0..) |other, k| {
            if (remaining == 0) return error.CadTooLarge;
            remaining -= 1;
            if (j == k or !other.bounds.contains(s.bounds)) continue;
            if (other.faces.len > remaining) return error.CadTooLarge;
            remaining -= other.faces.len;
            if (inside(p, other.faces, p[s.faces[0].v[0]])) cavity = !cavity;
        }
        if ((s.volume6 < 0) != cavity) r.inverted_shells += 1;
    }
    r.orientation_checked = true;
}

pub fn validate(gpa: Allocator, m: *const mesh.Mesh) mesh.Error!Report {
    const p = m.points.items;
    const n = m.triangles.items.len;
    if (p.len > mesh.max_points or n > mesh.max_triangles) return error.CadTooLarge;
    if (n == 0 or p.len == 0) return error.InvalidCad;
    var r: Report = .{ .skipped_faces = m.skipped_faces };
    const storage = try gpa.alloc(Face, n);
    defer gpa.free(storage);
    const faces = try prepare(gpa, m, storage, &r);
    if (faces.len == 0) return r;
    try topology(gpa, faces, p.len, &r);
    try sweep(faces, p, &r, 1 << 26);
    if (r.skipped_faces != 0 or r.degenerates != 0 or r.boundary_edges != 0 or r.nonmanifold_edges != 0 or
        r.winding_conflicts != 0 or r.disconnected_vertex_fans != 0 or r.duplicate_pairs != 0 or
        r.self_intersections != 0 or r.coplanar_overlaps != 0) return r;
    try orientation(gpa, faces, p, &r);
    r.passed = r.inverted_shells == 0 and r.zero_volume_shells == 0;
    return r;
}

// Emit soup rather than indexed faces to exercise exact welding.
fn tetra(m: *mesh.Mesh, origin: Vec, size: f64, reverse: bool) !void {
    const corners = [_]Vec{ .{ 0, 0, 0 }, .{ size, 0, 0 }, .{ 0, size, 0 }, .{ 0, 0, size } };
    for ([_][3]u32{ .{ 0, 2, 1 }, .{ 0, 1, 3 }, .{ 0, 3, 2 }, .{ 1, 2, 3 } }) |face| {
        var v: [3]u32 = undefined;
        for (face, &v) |i, *j| j.* = try m.point(mesh.add(corners[i], origin));
        if (reverse) std.mem.reverse(u32, &v);
        try m.triangle(v, null);
    }
}

test "proper crossings of closed soups, then separated solids" {
    const gpa = std.testing.allocator;
    var m = mesh.Mesh.init(gpa);
    defer m.deinit();
    try tetra(&m, @splat(0), 4, false);
    try tetra(&m, @splat(1), 4, false);
    const hit = try validate(gpa, &m);
    try std.testing.expectEqual(2, hit.shells);
    try std.testing.expectEqual(3, hit.self_intersections);
    try std.testing.expect(!hit.passed and !hit.orientation_checked);
    for (m.points.items[12..]) |*v| v.* = mesh.add(v.*, @splat(1));
    const separate = try validate(gpa, &m);
    try std.testing.expect(separate.passed);
    try std.testing.expectEqual(2, separate.shells);
    try std.testing.expectEqual(0, separate.self_intersections);
    const json = try std.json.Stringify.valueAlloc(gpa, separate, .{});
    defer gpa.free(json);
}

test "nested cavity winding alternates; bounds alone do not imply containment" {
    const gpa = std.testing.allocator;
    var m = mesh.Mesh.init(gpa);
    defer m.deinit();
    const base: Vec = @splat(1e12);
    try tetra(&m, base, 20, false);
    try tetra(&m, mesh.add(base, @splat(1)), 10, true);
    try tetra(&m, mesh.add(base, @splat(2)), 1, false);
    try tetra(&m, mesh.add(base, @splat(12)), 1, false);
    const valid = try validate(gpa, &m);
    try std.testing.expect(valid.passed);
    try std.testing.expectEqual(4, valid.shells);
    for (m.triangles.items[4..8]) |*t| std.mem.reverse(u32, &t.v);
    const wrong = try validate(gpa, &m);
    try std.testing.expect(!wrong.passed);
    try std.testing.expectEqual(1, wrong.inverted_shells);
    for (m.triangles.items[0..4]) |*t| std.mem.reverse(u32, &t.v);
    try std.testing.expectEqual(2, (try validate(gpa, &m)).inverted_shells);
}

test "pinched vertex, nonmanifold duplicate, degenerate and winding conflict" {
    const gpa = std.testing.allocator;
    var m = mesh.Mesh.init(gpa);
    defer m.deinit();
    try tetra(&m, @splat(0), 1, false);
    try tetra(&m, .{ 1, 0, 0 }, 1, false);
    const pinch = try validate(gpa, &m);
    try std.testing.expect(!pinch.passed);
    try std.testing.expectEqual(1, pinch.disconnected_vertex_fans);
    try std.testing.expectEqual(0, pinch.self_intersections);
    try m.triangle(.{ 2, 1, 0 }, null);
    try m.triangle(.{ 0, 0, 1 }, null);
    std.mem.reverse(u32, &m.triangles.items[4].v);
    const bad = try validate(gpa, &m);
    try std.testing.expectEqual(3, bad.nonmanifold_edges);
    try std.testing.expectEqual(1, bad.duplicate_pairs);
    try std.testing.expectEqual(1, bad.degenerates);
    try std.testing.expectEqual(3, bad.winding_conflicts);
    try std.testing.expect(!bad.passed);
}

test "coplanar area is separate from crossings; reject exhausted sweep" {
    const gpa = std.testing.allocator;
    var m = mesh.Mesh.init(gpa);
    defer m.deinit();
    for ([_]Vec{ .{ 0, 0, 0 }, .{ 2, 0, 0 }, .{ 0, 2, 0 }, .{ 1, 1, 0 } }) |p| _ = try m.point(p);
    try m.triangle(.{ 0, 1, 2 }, null);
    try m.triangle(.{ 1, 0, 3 }, null);
    const r = try validate(gpa, &m);
    try std.testing.expectEqual(1, r.coplanar_overlaps);
    try std.testing.expectEqual(0, r.self_intersections);
    try std.testing.expectEqual(4, r.boundary_edges);
    var storage: [2]Face = undefined;
    var result: Report = .{};
    const faces = try prepare(gpa, &m, &storage, &result);
    try std.testing.expectError(error.CadTooLarge, sweep(faces, m.points.items, &result, 1));
}

test "annular band has one shell and material in the bore is not a cavity" {
    const gpa = std.testing.allocator;
    var m = mesh.Mesh.init(gpa);
    defer m.deinit();
    const count = 48;
    for (0..count) |i| {
        const theta = @as(f64, @floatFromInt(i)) * (2 * std.math.pi / @as(f64, count));
        for ([_]f64{ 0, 4 }) |z| for ([_]f64{ 10, 8 }) |radius| {
            _ = try m.point(.{ radius * @cos(theta), radius * @sin(theta), z });
        };
    }
    for (0..count) |i| {
        const a: u32 = @intCast(4 * i);
        const b: u32 = @intCast(4 * ((i + 1) % count));
        for ([_][2]u32{ .{ 0, 2 }, .{ 2, 3 }, .{ 3, 1 }, .{ 1, 0 } }) |edge| {
            const u, const v = edge;
            try m.triangle(.{ a + u, b + u, b + v }, null);
            try m.triangle(.{ a + u, b + v, a + v }, null);
        }
    }
    const band = try validate(gpa, &m);
    try std.testing.expect(band.passed);
    try std.testing.expectEqual(1, band.shells);
    try tetra(&m, @splat(1), 1, false);
    try std.testing.expect((try validate(gpa, &m)).passed);
}
