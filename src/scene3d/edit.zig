//! Immutable polygon edits. Like mesh.zig, all storage belongs to the caller's arena.
const std = @import("std");
const mesh = @import("mesh.zig");
const Allocator = std.mem.Allocator;
const Mesh = mesh.Mesh;
const Face = mesh.Face;
const Edge = mesh.Edge;
const Vec = mesh.Vec;

pub const Options = struct {
    op: []const u8,
    id: []const u8,
    face: u32 = 0,
    distance: f64 = 0.1,
    even: bool = true,
    vertices: []const u32 = &.{},
    faces: []const u32 = &.{},
};

fn add(p: Vec, q: Vec) Vec {
    return .{ p[0] + q[0], p[1] + q[1], p[2] + q[2] };
}
fn sub(p: Vec, q: Vec) Vec {
    return .{ p[0] - q[0], p[1] - q[1], p[2] - q[2] };
}
fn scale(p: Vec, k: f64) Vec {
    return .{ p[0] * k, p[1] * k, p[2] * k };
}
fn dot(p: Vec, q: Vec) f64 {
    return p[0] * q[0] + p[1] * q[1] + p[2] * q[2];
}
fn cross(p: Vec, q: Vec) Vec {
    return .{ p[1] * q[2] - p[2] * q[1], p[2] * q[0] - p[0] * q[2], p[0] * q[1] - p[1] * q[0] };
}
fn unit(p: Vec) !Vec {
    const len = @sqrt(dot(p, p));
    if (!(len > 0)) return error.DegenerateFace;
    return scale(p, 1 / len);
}
fn center(m: Mesh, f: Face) Vec {
    var sum: Vec = @splat(0);
    for (f) |i| sum = add(sum, m.vertices[i]);
    return scale(sum, 1 / @as(f64, @floatFromInt(f.len)));
}

const Builder = struct {
    a: Allocator,
    points: std.ArrayList(Vec) = .empty,
    faces: std.ArrayList(Face) = .empty,

    fn point(b: *Builder, p: Vec) !u32 {
        if (b.points.items.len >= 4_000_000) return error.MeshTooLarge;
        try b.points.append(b.a, p);
        return @intCast(b.points.items.len - 1);
    }
    fn quad(b: *Builder, indices: [4]u32) !void {
        try b.faces.append(b.a, try b.a.dupe(u32, &indices));
    }
    fn finish(b: Builder) !Mesh {
        return mesh.init(b.a, b.points.items, b.faces.items);
    }
};

// Intersect adjacent inward-offset lines using their unit normal bisector.
fn ring(b: *Builder, m: Mesh, f: Face, distance: f64, inset: bool, even: bool) !Face {
    const n = try unit(mesh.normal(m.vertices, f));
    const out = try b.a.alloc(u32, f.len);
    var turn: f64 = 0;
    for (f, 0..) |v, i| {
        const p = m.vertices[v];
        const prev = m.vertices[f[(i + f.len - 1) % f.len]];
        const next = m.vertices[f[(i + 1) % f.len]];
        const incoming = try unit(sub(p, prev));
        if (@abs(dot(incoming, n)) > 1e-8) return error.NonPlanarFace;
        var offset = n;
        if (inset) {
            const outgoing = try unit(sub(next, p));
            const sine = dot(cross(incoming, outgoing), n);
            const cosine = dot(incoming, outgoing);
            if (sine <= 1e-9) return error.NonConvexFace;
            turn += std.math.atan2(sine, cosine);
            const bisector = sub(outgoing, incoming);
            offset = if (even) scale(bisector, 1 / sine) else try unit(bisector);
        }
        const q = add(p, scale(offset, distance));
        if (std.meta.eql(p, q)) return error.InvalidDistance;
        out[i] = try b.point(q);
    }
    if (inset) {
        if (@abs(turn - 2 * std.math.pi) > 1e-6) return error.NonConvexFace;
        for (f, 0..) |v, i| {
            const j = (i + 1) % f.len;
            const edge = sub(m.vertices[f[j]], m.vertices[v]);
            const inner = sub(b.points.items[out[j]], b.points.items[out[i]]);
            if (dot(edge, inner) <= 0) return error.InvalidDistance;
        }
    }
    return out;
}

fn sharesEdge(a: Allocator, m: Mesh, index: usize) !bool {
    var boundary: std.AutoHashMapUnmanaged(Edge, void) = .empty;
    const selected = m.faces[index];
    var prev = selected[selected.len - 1];
    for (selected) |v| {
        try boundary.put(a, .{ @min(prev, v), @max(prev, v) }, {});
        prev = v;
    }
    for (m.faces, 0..) |face, i| {
        if (i == index) continue;
        prev = face[face.len - 1];
        for (face) |v| {
            if (boundary.contains(.{ @min(prev, v), @max(prev, v) })) return true;
            prev = v;
        }
    }
    return false;
}

fn editFace(b: *Builder, m: Mesh, o: Options, inset: bool) !Mesh {
    if (o.face >= m.faces.len) return error.InvalidSelection;
    try b.points.appendSlice(b.a, m.vertices);
    try b.faces.appendSlice(b.a, m.faces);
    const f = m.faces[o.face];
    const cap = try ring(b, m, f, o.distance, inset, o.even);
    b.faces.items[o.face] = cap;
    // A standalone face extrudes into a closed solid. On an existing shell
    // the original face must instead disappear to avoid an internal wall.
    const standalone = !inset and !try sharesEdge(b.a, m, o.face);
    if (standalone) {
        const base = try b.a.dupe(u32, f);
        std.mem.reverse(u32, base);
        try b.faces.append(b.a, base);
    }
    for (f, 0..) |v, i| {
        const j = (i + 1) % f.len;
        try b.quad(.{ v, f[j], cap[j], cap[i] });
    }
    if (standalone and o.distance < 0) {
        // Reverse only newly generated faces, never shared source slices.
        for (b.faces.items, 0..) |*face, i| {
            if (i != o.face and i < m.faces.len) continue;
            const reversed = try b.a.dupe(u32, face.*);
            std.mem.reverse(u32, reversed);
            face.* = reversed;
        }
    }
    return b.finish();
}

fn subdivide(b: *Builder, m: Mesh) !Mesh {
    if (m.vertices.len + m.edges.len + m.faces.len > 4_000_000) return error.MeshTooLarge;
    try b.points.appendSlice(b.a, m.vertices);
    var mid: std.AutoHashMapUnmanaged(Edge, u32) = .empty;
    for (m.edges) |e| try mid.put(b.a, e, try b.point(scale(add(m.vertices[e[0]], m.vertices[e[1]]), 0.5)));
    for (m.faces) |f| {
        if (b.faces.items.len + f.len > 4_000_000) return error.MeshTooLarge;
        if (f.len == 3) {
            var middle: [3]u32 = undefined;
            for (f, 0..) |v, i| {
                const next = f[(i + 1) % 3];
                middle[i] = mid.get(.{ @min(v, next), @max(v, next) }).?;
            }
            for (f, 0..) |v, i| try b.faces.append(b.a, try b.a.dupe(u32, &.{ v, middle[i], middle[(i + 2) % 3] }));
            try b.faces.append(b.a, try b.a.dupe(u32, &middle));
            continue;
        }
        const c = try b.point(center(m, f));
        var prev = f[f.len - 1];
        for (f, 0..) |v, i| {
            const next = f[(i + 1) % f.len];
            try b.quad(.{ v, mid.get(.{ @min(v, next), @max(v, next) }).?, c, mid.get(.{ @min(v, prev), @max(v, prev) }).? });
            prev = v;
        }
    }
    return b.finish();
}

// Each directed edge owns the inset corner at its origin. Across a reversed
// edge the next corner belongs to the adjacent face, closing a vertex fan.
const Side = struct { start: u32, end: u32 };
fn bevel(b: *Builder, m: Mesh, d: f64) !Mesh {
    if (m.faces.len < 4 or m.faces.len + m.vertices.len != m.edges.len + 2) return error.ExpectedClosedConvexMesh;
    // Bound the supporting-plane test for this simple polyhedron profile.
    if (m.faces.len * m.vertices.len > 16_000_000) return error.MeshTooLarge;
    var sides: std.AutoHashMapUnmanaged(Edge, Side) = .empty;
    const fans = try b.a.alloc(std.ArrayList(u32), m.vertices.len);
    @memset(fans, .empty);
    var orientation: f64 = 0;
    for (m.faces) |f| {
        const cap = try ring(b, m, f, d, true, true);
        try b.faces.append(b.a, cap);
        const n = mesh.normal(m.vertices, f);
        const p = m.vertices[f[0]];
        for (m.vertices) |q| {
            const delta = sub(q, p);
            const h = dot(n, delta);
            if (@abs(h) <= 1e-8 * @sqrt(dot(delta, delta))) continue;
            if (orientation * h < 0) return error.ExpectedClosedConvexMesh;
            orientation = if (h > 0) 1 else -1;
        }
        for (f, 0..) |v, i| {
            const j = (i + 1) % f.len;
            const entry = try sides.getOrPut(b.a, .{ v, f[j] });
            if (entry.found_existing) return error.ExpectedClosedConvexMesh;
            entry.value_ptr.* = .{ .start = cap[i], .end = cap[j] };
            try fans[v].append(b.a, cap[i]);
        }
    }
    if (orientation == 0) return error.ExpectedClosedConvexMesh;
    const next = try b.a.alloc(u32, b.points.items.len);
    for (m.edges) |e| {
        const l = sides.get(e) orelse return error.ExpectedClosedConvexMesh;
        const r = sides.get(.{ e[1], e[0] }) orelse return error.ExpectedClosedConvexMesh;
        try b.quad(.{ l.end, l.start, r.end, r.start });
        next[r.end] = l.start;
        next[l.end] = r.start;
    }
    for (fans) |fan| {
        const cap = fan.items;
        if (cap.len < 3) return error.ExpectedClosedConvexMesh;
        for (1..cap.len) |i| {
            cap[i] = next[cap[i - 1]];
            if (cap[i] == cap[0]) return error.ExpectedClosedConvexMesh;
        }
        if (next[cap[cap.len - 1]] != cap[0]) return error.ExpectedClosedConvexMesh;
        try b.faces.append(b.a, cap);
    }
    return b.finish();
}

fn selection(a: Allocator, ids: Face, count: usize) ![]bool {
    const mask = try a.alloc(bool, count);
    @memset(mask, false);
    for (ids) |i| {
        if (i >= count or mask[i]) return error.InvalidSelection;
        mask[i] = true;
    }
    return mask;
}

fn remap(b: *Builder, m: Mesh, o: Options, merge: bool) !Mesh {
    if (!merge and o.faces.len != 0) {
        if (o.vertices.len != 0) return error.InvalidSelection;
        const removed = try selection(b.a, o.faces, m.faces.len);
        // Drop newly orphaned vertices, not unrelated loose points.
        const orphan = try b.a.alloc(bool, m.vertices.len);
        @memset(orphan, false);
        for (m.faces, removed) |f, drop| if (drop) {
            for (f) |v| orphan[v] = true;
        };
        for (m.faces, removed) |f, drop| if (!drop) {
            for (f) |v| orphan[v] = false;
        };
        const map = try b.a.alloc(u32, m.vertices.len);
        for (m.vertices, orphan, map) |v, drop, *idx| {
            if (!drop) idx.* = try b.point(v);
        }
        for (m.faces, removed) |f, drop| if (!drop) {
            const updated = try b.a.alloc(u32, f.len);
            for (f, updated) |v, *dst| dst.* = map[v];
            try b.faces.append(b.a, updated);
        };
        return b.finish();
    }
    if (o.faces.len != 0 or o.vertices.len == 0 or (merge and o.vertices.len < 2)) return error.InvalidSelection;
    const selected = try selection(b.a, o.vertices, m.vertices.len);
    const indices = try b.a.alloc(u32, m.vertices.len);
    var joint: ?u32 = null;
    for (m.vertices, selected, indices) |p, chosen, *index| {
        if (!chosen) {
            index.* = try b.point(p);
        } else if (merge) {
            if (joint == null) joint = try b.point(center(m, o.vertices));
            index.* = joint.?;
        }
    }
    faces: for (m.faces) |f| {
        var runs: usize = 0;
        var prev = f[f.len - 1];
        const out = try b.a.alloc(u32, f.len);
        var len: usize = 0;
        for (f) |v| {
            if (selected[v]) {
                if (!merge) continue :faces;
                if (selected[prev]) continue;
                runs += 1;
            }
            out[len] = indices[v];
            len += 1;
            prev = v;
        }
        if (runs > 1) return error.PinchedFace;
        if (len >= 3) try b.faces.append(b.a, out[0..len]);
    }
    return b.finish();
}

fn compareEdge(key: Edge, e: Edge) std.math.Order {
    return if (key[0] == e[0]) std.math.order(key[1], e[1]) else std.math.order(key[0], e[0]);
}

const Operation = enum { extrude, inset, bevel, subdivide, merge, delete };

pub fn apply(a: Allocator, m: Mesh, options: Options) !Mesh {
    const op = std.meta.stringToEnum(Operation, options.op) orelse return error.InvalidOperation;
    if (options.id.len == 0) return error.InvalidOperation;
    if (op != .extrude and op != .inset and options.face != 0) return error.InvalidSelection;
    if (op != .merge and op != .delete and (options.vertices.len != 0 or options.faces.len != 0)) return error.InvalidSelection;
    if (op == .extrude or op == .inset or op == .bevel) {
        if (!std.math.isFinite(options.distance) or options.distance == 0 or (op != .extrude and options.distance < 0)) return error.InvalidDistance;
    } else if (options.distance != 0.1) return error.InvalidDistance;
    if (m.uvs != null or m.attributes != null) return error.UnsupportedMeshData;
    const input = try mesh.init(a, m.vertices, m.faces);
    // Only polygon edges can be regenerated after editing.
    for (m.edges) |e| {
        const key = Edge{ @min(e[0], e[1]), @max(e[0], e[1]) };
        if (std.sort.binarySearch(Edge, input.edges, key, compareEdge) == null) return error.UnsupportedLooseEdge;
    }
    var b = Builder{ .a = a };
    return switch (op) {
        .extrude, .inset => editFace(&b, input, options, op == .inset),
        .bevel => bevel(&b, input, options.distance),
        .subdivide => subdivide(&b, input),
        .merge, .delete => remap(&b, input, options, op == .merge),
    };
}

test "unsupported mesh data is never silently discarded" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const o = Options{ .op = "subdivide", .id = "plane" };
    var m = Mesh{ .vertices = &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 } }, .faces = &.{}, .uvs = &.{} };
    try std.testing.expectError(error.UnsupportedMeshData, apply(a, m, o));
    m.uvs = null;
    m.attributes = &.{};
    try std.testing.expectError(error.UnsupportedMeshData, apply(a, m, o));
    m.attributes = null;
    m.edges = &.{.{ 0, 1 }};
    try std.testing.expectError(error.UnsupportedLooseEdge, apply(a, m, o));
}

const cube = Mesh{
    .vertices = &.{ .{ -1, -1, -1 }, .{ 1, -1, -1 }, .{ 1, 1, -1 }, .{ -1, 1, -1 }, .{ -1, -1, 1 }, .{ 1, -1, 1 }, .{ 1, 1, 1 }, .{ -1, 1, 1 } },
    .faces = &.{ &.{ 0, 3, 2, 1 }, &.{ 4, 5, 6, 7 }, &.{ 0, 1, 5, 4 }, &.{ 1, 2, 6, 5 }, &.{ 2, 3, 7, 6 }, &.{ 3, 0, 4, 7 } },
};

fn checkClosed(a: Allocator, m: Mesh, counts: [3]usize) !void {
    try std.testing.expectEqual(counts, [3]usize{ m.vertices.len, m.edges.len, m.faces.len });
    var directed: std.AutoHashMapUnmanaged(Edge, void) = .empty;
    for (m.faces) |f| {
        var prev = f[f.len - 1];
        for (f) |i| {
            try std.testing.expect(!(try directed.getOrPut(a, .{ prev, i })).found_existing);
            prev = i;
        }
    }
    try std.testing.expectEqual(m.edges.len * 2, directed.count());
}

test "extrude replaces the face in place and inset offsets each edge" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const options = try std.json.parseFromSliceLeaky(Options, a,
        \\{"id":"box","op":"extrude","face":1,"distance":0.5}
    , .{});
    const m = try apply(a, cube, options);
    try checkClosed(a, m, .{ 12, 20, 10 });
    try std.testing.expectEqual(Vec{ -1, -1, 1.5 }, m.vertices[m.faces[1][0]]);
    const inner = try apply(a, m, .{ .id = "box", .op = "inset", .face = 1, .distance = 0.25 });
    try checkClosed(a, inner, .{ 16, 28, 14 });
    try std.testing.expectEqual(Vec{ -0.75, -0.75, 1.5 }, inner.vertices[inner.faces[1][0]]);
    try std.testing.expectError(error.InvalidDistance, apply(a, cube, .{ .id = "box", .op = "inset", .distance = 1 }));
}

test "bevel closes each vertex fan and preserves outward winding" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const o = Options{ .op = "bevel", .id = "box", .distance = 0.25 };
    const m = try apply(a, cube, o);
    try checkClosed(a, m, .{ 24, 48, 26 });
    try std.testing.expectEqual(Vec{ -0.75, -0.75, -1 }, m.vertices[0]);
    for (m.faces) |f| try std.testing.expect(dot(mesh.normal(m.vertices, f), center(m, f)) > 0);
    const open = try apply(a, cube, .{ .op = "delete", .id = "box", .faces = &.{0} });
    try std.testing.expectEqual(8, open.vertices.len);
    try std.testing.expectEqual(5, open.faces.len);
    try std.testing.expectError(error.ExpectedClosedConvexMesh, apply(a, open, o));
}

test "subdivision uses one midpoint per shared edge and a center per face" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = try apply(a, cube, .{ .id = "box", .op = "subdivide" });
    try checkClosed(a, m, .{ 26, 48, 24 });
    try std.testing.expectEqual(Vec{ 0, 0, -1 }, m.vertices[m.faces[0][2]]);
    try std.testing.expectEqual(Vec{ -1, 0, -1 }, m.vertices[m.faces[0][1]]);
}

test "merge wraps a face boundary; vertex deletion removes incident faces" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = try apply(a, cube, .{ .id = "box", .op = "merge", .vertices = &.{ 0, 1 } });
    try checkClosed(a, m, .{ 7, 11, 6 });
    try std.testing.expectEqual(Vec{ 0, -1, -1 }, m.vertices[0]);
    const d = try apply(a, cube, .{ .id = "box", .op = "delete", .vertices = &.{0} });
    try std.testing.expectEqual(7, d.vertices.len);
    try std.testing.expectEqual(3, d.faces.len);
    try std.testing.expectError(error.PinchedFace, apply(a, cube, .{ .id = "box", .op = "merge", .vertices = &.{ 0, 2 } }));
    try std.testing.expectError(error.InvalidSelection, apply(a, cube, .{ .id = "box", .op = "merge", .vertices = &.{ 1, 1 } }));
    try std.testing.expectError(error.InvalidSelection, apply(a, cube, .{ .id = "box", .op = "delete", .faces = &.{6} }));
}
