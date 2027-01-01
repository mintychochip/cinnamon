//! Preview only. Start with a fresh temporary mesh on each frame; append
//! the gizmo last so handles never affect part membership or pivot bounds.
const std = @import("std");
const mesh = @import("mesh.zig");
const Vec = mesh.Vec;
const Mesh = mesh.Mesh;
const Error = mesh.Error;

const Box = struct {
    lo: Vec = @splat(std.math.inf(f64)),
    hi: Vec = @splat(-std.math.inf(f64)),

    fn include(b: *Box, p: Vec) void {
        for (p, 0..) |c, k| {
            b.lo[k] = @min(b.lo[k], c);
            b.hi[k] = @max(b.hi[k], c);
        }
    }

    fn center(b: Box) Vec {
        return mesh.mul(mesh.add(b.lo, b.hi), 0.5);
    }
};

fn check(p: Vec) Error!void {
    for (p) |c| if (!std.math.isFinite(c) or @abs(c) > 1e15) return error.InvalidCad;
}

fn bounds(m: *const Mesh) Error!Box {
    const points = m.points.items;
    if (points.len > mesh.max_points or m.triangles.items.len > mesh.max_triangles or m.lines.items.len > mesh.max_lines) return error.CadTooLarge;
    var box: Box = .{};
    inline for (.{ m.triangles.items, m.lines.items }) |items| {
        for (items) |item| for (item.v) |i| {
            if (i >= points.len) return error.InvalidCad;
            box.include(points[i]);
        };
    }
    if (box.lo[0] > box.hi[0]) return error.InvalidCad;
    return box;
}

pub const Transform = struct {
    translate: Vec = @splat(0),
    rotate: Vec = @splat(0),
    scale: Vec = @splat(1),
};

/// Scale, then right-handed X, Y and Z rotations (degrees), all around
/// the referenced geometry's box center. Translate last, in world units.
pub fn apply(m: *Mesh, t: Transform) Error!void {
    const center = (try bounds(m)).center();
    var sin: Vec = undefined;
    var cos: Vec = undefined;
    for (0..3) |k| {
        if (!std.math.isFinite(t.rotate[k]) or !std.math.isFinite(t.translate[k]) or !std.math.isFinite(t.scale[k])) return error.InvalidCad;
        const a = std.math.degreesToRadians(@rem(t.rotate[k], 360));
        sin[k] = @sin(a);
        cos[k] = @cos(a);
    }
    if (std.meta.eql(t, Transform{})) return;
    const out = try m.gpa.alloc(Vec, m.points.items.len);
    defer m.gpa.free(out);
    for (m.points.items, out) |p, *dest| {
        var v = mesh.sub(p, center);
        for (&v, t.scale) |*c, s| c.* *= s;
        inline for (0..3) |k| {
            const i = (k + 1) % 3;
            const j = (k + 2) % 3;
            const x = v[i];
            v[i] = x * cos[k] - v[j] * sin[k];
            v[j] = x * sin[k] + v[j] * cos[k];
        }
        dest.* = mesh.add(mesh.add(v, center), t.translate);
        try check(dest.*);
    }
    @memcpy(m.points.items, out);
}

pub const lines_per_axis = 5;

/// Positive world axes. Two crossed arrowheads per tip keep a head
/// visible even when looking edge-on at one of the arrow's planes.
pub fn gizmo(m: *Mesh) Error!void {
    const box = try bounds(m);
    const center = box.center();
    const span = mesh.sub(box.hi, box.lo);
    const length = 0.85 * @max(span[0], span[1], span[2]);
    if (length <= 0) return error.InvalidCad;
    const colors = [_]mesh.Color{ .{ 247, 68, 61 }, .{ 44, 209, 89 }, .{ 55, 137, 255 } };
    const np = m.points.items.len;
    const nl = m.lines.items.len;
    errdefer {
        m.points.shrinkRetainingCapacity(np);
        m.lines.shrinkRetainingCapacity(nl);
    }
    m.gizmo_start = nl;
    const origin = try m.point(center);
    for (colors, 0..) |color, k| {
        var p = center;
        p[k] += length;
        const tip = try m.point(p);
        try m.line(.{ origin, tip }, color);
        p[k] -= length * 0.15;
        for (0..3) |i| {
            if (i == k) continue;
            for ([_]f64{ -1, 1 }) |sign| {
                var wing = p;
                wing[i] += sign * length * 0.065;
                try m.line(.{ tip, try m.point(wing) }, color);
            }
        }
    }
}

test "scale around the visible center, rotate XYZ, translate, then append handles" {
    var m = Mesh.init(std.testing.allocator);
    defer m.deinit();
    _ = try m.point(.{ 100, 100, 100 });
    try m.line(.{ try m.point(.{ 1, 0, 0 }), try m.point(.{ 3, 0, 0 }) }, null);
    try apply(&m, .{ .scale = .{ 2, 1, 1 }, .rotate = .{ 90, 90, 90 }, .translate = .{ 1, 2, 3 } });
    for (m.points.items[2], Vec{ 3, 2, 1 }) |c, expected| try std.testing.expectApproxEqAbs(expected, c, 1e-10);
    try gizmo(&m);
    try std.testing.expectEqual(16, m.lines.items.len);
    for (0..3) |i| {
        const shaft = m.lines.items[1 + 5 * i];
        try std.testing.expect(shaft.color.?[i] > 200);
        try std.testing.expect(m.points.items[shaft.v[1]][i] > m.points.items[shaft.v[0]][i]);
    }
}

const Ref = struct {
    part: u64,
    index: u32,

    fn corners(r: Ref, m: *Mesh) []u32 {
        if (r.index < m.triangles.items.len) return &m.triangles.items[r.index].v;
        return &m.lines.items[r.index - m.triangles.items.len].v;
    }

    fn before(_: void, a: Ref, b: Ref) bool {
        return a.part < b.part;
    }
};

const Vertex = struct {
    parent: u32,
    rank: u8 = 0,
    owner: ?u32 = null,
    shared: bool = false,

    fn root(nodes: []Vertex, i: u32) u32 {
        var n = i;
        while (nodes[n].parent != n) {
            nodes[n].parent = nodes[nodes[n].parent].parent;
            n = nodes[n].parent;
        }
        return n;
    }

    fn join(nodes: []Vertex, i: u32, j: u32) void {
        const a = root(nodes, i);
        const b = root(nodes, j);
        if (a == b) return;
        if (nodes[a].rank < nodes[b].rank) {
            nodes[a].parent = b;
        } else {
            nodes[b].parent = a;
            if (nodes[a].rank == nodes[b].rank) nodes[a].rank += 1;
        }
    }
};

fn earlier(points: []const Vec, i: u32, j: u32) bool {
    for (points[i], points[j]) |a, b| if (a != b) return a < b;
    return false;
}

// Weld only for connectivity, never for output. A line has no owner:
// prefer the endpoint belonging to a single object over a shared seam.
fn parts(m: *Mesh, refs: []Ref) Error!void {
    const points = m.points.items;
    const nodes = try m.gpa.alloc(Vertex, points.len);
    defer m.gpa.free(nodes);
    const weld = try m.gpa.alloc(u32, points.len);
    defer m.gpa.free(weld);
    {
        const order = try m.gpa.alloc(u32, points.len);
        defer m.gpa.free(order);
        for (order, 0..) |*i, n| i.* = @intCast(n);
        std.mem.sortUnstable(u32, order, points, earlier);
        var first = order[0];
        for (order) |i| {
            if (!std.mem.eql(f64, &points[first], &points[i])) first = i;
            weld[i] = first;
            nodes[i] = .{ .parent = first };
        }
    }
    const anonymous = 1 << 32;
    for (m.triangles.items, 0..) |face, i| {
        refs[i] = .{ .index = @intCast(i), .part = anonymous };
        if (face.owner) |owner| {
            refs[i].part = owner;
            for (face.v) |v| {
                const n = &nodes[weld[v]];
                if (n.owner == null) n.owner = owner else if (n.owner != owner) n.shared = true;
            }
        } else {
            Vertex.join(nodes, face.v[0], face.v[1]);
            Vertex.join(nodes, face.v[0], face.v[2]);
        }
    }
    for (m.lines.items, m.triangles.items.len..) |line, i| {
        const a = nodes[weld[line.v[0]]];
        const b = nodes[weld[line.v[1]]];
        const owner = if (a.shared and b.owner != null) b.owner else a.owner orelse b.owner;
        refs[i] = .{ .index = @intCast(i), .part = if (owner) |o| o else anonymous };
        if (owner == null) Vertex.join(nodes, line.v[0], line.v[1]);
    }
    for (refs) |*r| if (r.part == anonymous) {
        r.part += Vertex.root(nodes, r.corners(m)[0]);
    };
    std.mem.sortUnstable(Ref, refs, {}, Ref.before);
}

const Group = struct { end: usize, box: Box, delta: Vec };

fn groupAt(m: *Mesh, refs: []const Ref, start: usize, center: Vec, factor: f64) Group {
    var end = start;
    var box: Box = .{};
    while (end < refs.len and refs[end].part == refs[start].part) : (end += 1) {
        for (refs[end].corners(m)) |v| box.include(m.points.items[v]);
    }
    return .{ .end = end, .box = box, .delta = mesh.mul(mesh.sub(box.center(), center), factor) };
}

/// Move each owner (or connected anonymous component) rigidly away from
/// the assembly box center. At one, distances between box centers double.
/// Coincident centers stay together. Triangle order and corner order are
/// unchanged, so UVs and all face attributes survive point splitting.
pub fn explode(m: *Mesh, factor: f64) Error!void {
    if (factor == 0) return;
    if (!std.math.isFinite(factor)) return error.InvalidCad;
    const center = (try bounds(m)).center();
    const refs = try m.gpa.alloc(Ref, m.triangles.items.len + m.lines.items.len);
    defer m.gpa.free(refs);
    try parts(m, refs);
    if (refs[0].part == refs[refs.len - 1].part) return;

    // Count one extra point per additional part using a source index.
    // Allocate the complete output before rewriting any references.
    const none = std.math.maxInt(u32);
    const last = try m.gpa.alloc(u32, m.points.items.len);
    defer m.gpa.free(last);
    @memset(last, none);
    var count = m.points.items.len;
    var start: usize = 0;
    while (start < refs.len) {
        const group = groupAt(m, refs, start, center, factor);
        try check(mesh.add(group.box.lo, group.delta));
        try check(mesh.add(group.box.hi, group.delta));
        for (refs[start..group.end]) |r| for (r.corners(m)) |v| {
            if (last[v] != none and last[v] != start) count += 1;
            last[v] = @intCast(start);
        };
        start = group.end;
    }
    if (count > mesh.max_points) return error.CadTooLarge;
    const dest = try m.gpa.alloc(u32, last.len);
    defer m.gpa.free(dest);
    const out = try m.gpa.alloc(Vec, count);
    @memcpy(out[0..m.points.items.len], m.points.items);
    @memset(last, none);
    var next: u32 = @intCast(m.points.items.len);
    start = 0;
    while (start < refs.len) {
        const group = groupAt(m, refs, start, center, factor);
        for (refs[start..group.end]) |r| {
            for (r.corners(m)) |*corner| {
                const v = corner.*;
                if (last[v] != start) {
                    dest[v] = v;
                    if (last[v] != none) {
                        dest[v] = next;
                        next += 1;
                    }
                    last[v] = @intCast(start);
                    out[dest[v]] = mesh.add(m.points.items[v], group.delta);
                }
                corner.* = dest[v];
            }
        }
        start = group.end;
    }
    m.points.deinit(m.gpa);
    m.points = .fromOwnedSlice(out);
}

test "owner seam splits without moving UV corners, seam line follows its part" {
    var m = Mesh.init(std.testing.allocator);
    defer m.deinit();
    for ([_]Vec{ .{ 0, 0, 0 }, .{ 0, 1, 0 }, .{ -2, 0, 0 }, .{ 2, 0, 0 } }) |p| _ = try m.point(p);
    try m.catalog.node(m.gpa, "a", "left", null);
    try m.triangle(.{ 0, 1, 2 }, null);
    try m.catalog.node(m.gpa, "b", "right", null);
    try m.triangle(.{ 0, 3, 1 }, null);
    try m.line(.{ 0, 3 }, null);
    const uv = [3][2]f64{ .{ 0, 0 }, .{ 1, 0 }, .{ 0, 1 } };
    try m.mappings.put(m.gpa, 1, .{ .texture_id = 7, .uv = uv });
    try explode(&m, 0);
    try std.testing.expectEqual(4, m.points.items.len);
    try explode(&m, 1);
    try std.testing.expectEqual(6, m.points.items.len);
    try std.testing.expectEqual(-1, m.points.items[m.triangles.items[0].v[0]][0]);
    try std.testing.expectEqual(1, m.points.items[m.triangles.items[1].v[0]][0]);
    try std.testing.expectEqual(m.triangles.items[1].v[0], m.lines.items[0].v[0]);
    try std.testing.expectEqual(3, m.points.items[m.lines.items[0].v[1]][0]);
    try std.testing.expectEqualDeep(uv, m.mappings.get(1).?.uv);
}

test "anonymous triangle soup joins coincident corners and separates loose wires" {
    var m = Mesh.init(std.testing.allocator);
    defer m.deinit();
    for ([_]Vec{ .{ 0, 0, 0 }, .{ 0, 1, 0 }, .{ 2, 0, 0 }, .{ 2, 0, -0.0 }, .{ 4, 1, 0 }, .{ 4, 0, 0 }, .{ 8, 0, 0 }, .{ 10, 1, 0 } }) |p| _ = try m.point(p);
    try m.triangle(.{ 0, 1, 2 }, null);
    try m.triangle(.{ 3, 4, 5 }, null);
    try m.line(.{ 6, 7 }, null);
    try std.testing.expectError(error.InvalidCad, explode(&m, 1e20));
    try explode(&m, 1);
    try std.testing.expectEqual(-3, m.points.items[0][0]);
    try std.testing.expectEqual(1, m.points.items[5][0]);
    try std.testing.expectEqual(12, m.points.items[6][0]);
}
