//! Arena-owned corner UV editing in mesh-local coordinates.
const std = @import("std");
const mesh = @import("mesh.zig");
const UV = mesh.UV;
const Vec = mesh.Vec;
const Allocator = std.mem.Allocator;

pub const Options = struct {
    mode: enum { planar, cylindrical, spherical, cube, unwrap, pack, transform },
    axis: enum { x, y, z } = .z,
    seams: []const mesh.Edge = &.{},
    margin: f64 = 0.02,
    scale: UV = .{ 1, 1 },
    pivot: UV = .{ 0.5, 0.5 },
    rotation: f64 = 0,
    offset: UV = .{ 0, 0 },
};

pub fn apply(a: Allocator, m: mesh.Mesh, o: Options) !mesh.Mesh {
    if (m.faces.len == 0) return error.NoFaces;
    if (o.seams.len != 0 and o.mode != .unwrap and o.mode != .pack) return error.InvalidSeam;
    var count: usize = 0;
    for (m.faces) |f| count += f.len;
    const uv = try a.alloc(UV, count);
    switch (o.mode) {
        .pack, .transform => @memcpy(uv, m.uvs orelse return error.MissingUV),
        .unwrap => {},
        else => try project(m, o, uv),
    }
    if (o.mode == .unwrap or o.mode == .pack) try charts(a, m, o, uv);
    if (o.mode == .transform) {
        const c = @cos(o.rotation);
        const s = @sin(o.rotation);
        for (uv) |*p| {
            const x = (p[0] - o.pivot[0]) * o.scale[0];
            const y = (p[1] - o.pivot[1]) * o.scale[1];
            p.* = .{ c * x - s * y + o.pivot[0] + o.offset[0], s * x + c * y + o.pivot[1] + o.offset[1] };
        }
    }
    for (uv) |p| for (p) |x| if (!std.math.isFinite(x)) return error.InvalidUV;
    var result = m;
    result.uvs = uv;
    return result;
}

fn unit(x: f64, lo: f64, hi: f64) f64 {
    return if (hi == lo) 0.5 else (x - lo) / (hi - lo);
}

fn project(m: mesh.Mesh, o: Options, uv: []UV) !void {
    var lo = m.vertices[m.faces[0][0]];
    var hi = lo;
    for (m.faces) |f| for (f) |i| for (m.vertices[i], 0..) |x, k| {
        lo[k] = @min(x, lo[k]);
        hi[k] = @max(x, hi[k]);
    };
    var base: usize = 0;
    for (m.faces) |f| {
        const row = uv[base..][0..f.len];
        base += f.len;
        var z: usize = @backingInt(o.axis);
        const n = mesh.normal(m.vertices, f);
        if (o.mode == .cube) {
            z = 0;
            for (1..3) |k| if (@abs(n[k]) > @abs(n[z])) {
                z = k;
            };
            if (n[z] == 0) return error.DegenerateFace;
        }
        const x = (z + 1) % 3;
        const y = (z + 2) % 3;
        const cap = o.mode == .cylindrical and @abs(n[z]) > 1 - 1e-12;
        var min_u: f64 = 1;
        var max_u: f64 = 0;
        var poles: usize = 0;
        for (f, row) |i, *p| {
            const v = m.vertices[i];
            if (o.mode == .planar or o.mode == .cube or cap) {
                p.* = .{ unit(v[x], lo[x], hi[x]), unit(v[y], lo[y], hi[y]) };
                if (o.mode == .cube and n[z] < 0) p[0] = 1 - p[0];
                continue;
            }
            const radius = @sqrt(v[x] * v[x] + v[y] * v[y]);
            if (o.mode == .spherical and radius == 0 and v[z] == 0) return error.InvalidProjection;
            p[1] = if (o.mode == .spherical) 0.5 + std.math.atan2(v[z], radius) / std.math.pi else unit(v[z], lo[z], hi[z]);
            if (radius == 0) {
                p[0] = -1;
                poles += 1;
            } else {
                p[0] = 0.5 + std.math.atan2(v[y], v[x]) / std.math.tau;
                min_u = @min(min_u, p[0]);
                max_u = @max(max_u, p[0]);
            }
        }
        // Keep each face continuous across the longitude cut. Axis vertices
        // borrow this polygon's mean longitude, not a shared vertex UV.
        if (poles == f.len) return error.InvalidProjection;
        var sum: f64 = 0;
        for (row) |*p| {
            if (p[0] < 0) continue;
            if (max_u - min_u > 0.5 and p[0] < 0.5) p[0] += 1;
            sum += p[0];
        }
        if (poles > 0) for (row) |*p| {
            if (p[0] < 0) p[0] = sum / @as(f64, @floatFromInt(f.len - poles));
        };
    }
}

fn sub(x: Vec, y: Vec) Vec {
    return .{ x[0] - y[0], x[1] - y[1], x[2] - y[2] };
}
fn dot(x: Vec, y: Vec) f64 {
    return x[0] * y[0] + x[1] * y[1] + x[2] * y[2];
}

// Place one polygon with a directed boundary edge pinned in chart space.
fn flatten(m: mesh.Mesh, fi: usize, row: []UV, j: usize, origin: UV, end: ?UV) !void {
    const f = m.faces[fi];
    const p = m.vertices[f[j]];
    var x = sub(m.vertices[f[(j + 1) % f.len]], p);
    const len = @sqrt(dot(x, x));
    const n = mesh.normal(m.vertices, f);
    if (len == 0 or dot(n, n) < 0.99) return error.DegenerateFace;
    for (&x) |*k| k.* /= len;
    const y = Vec{ n[1] * x[2] - n[2] * x[1], n[2] * x[0] - n[0] * x[2], n[0] * x[1] - n[1] * x[0] };
    const c = if (end) |q| (q[0] - origin[0]) / len else 1;
    const s = if (end) |q| (q[1] - origin[1]) / len else 0;
    for (row, f) |*out, i| {
        const d = sub(m.vertices[i], p);
        if (@abs(dot(d, n)) > 1e-8 * @max(len, @sqrt(dot(d, d)))) return error.NonPlanarFace;
        const u = dot(d, x);
        const v = dot(d, y);
        out.* = .{ origin[0] + u * c - v * s, origin[1] + u * s + v * c };
    }
    if (end) |q| row[(j + 1) % f.len] = q;
}

const Side = struct { face: usize, at: usize };
const Link = struct { first: Side, second: ?Side = null, cut: bool = false };
fn key(x: u32, y: u32) mesh.Edge {
    return .{ @min(x, y), @max(x, y) };
}
const Bounds = struct {
    lo: UV = @splat(std.math.inf(f64)),
    hi: UV = @splat(-std.math.inf(f64)),
};

fn charts(a: Allocator, m: mesh.Mesh, o: Options, uv: []UV) !void {
    if (!(o.margin >= 0 and o.margin < 0.5)) return error.InvalidMargin;
    const rows = try a.alloc([]UV, m.faces.len);
    var links: std.AutoHashMapUnmanaged(mesh.Edge, Link) = .empty;
    var base: usize = 0;
    for (m.faces, 0..) |f, i| {
        rows[i] = uv[base..][0..f.len];
        base += f.len;
        for (f, 0..) |x, j| {
            const entry = try links.getOrPut(a, key(x, f[(j + 1) % f.len]));
            const side = Side{ .face = i, .at = j };
            if (!entry.found_existing) entry.value_ptr.* = .{ .first = side } else if (entry.value_ptr.second != null) return error.NonManifold else entry.value_ptr.second = side;
        }
    }
    for (o.seams) |e| {
        const link = links.getPtr(key(e[0], e[1])) orelse return error.InvalidSeam;
        link.cut = true;
    }
    const unseen = std.math.maxInt(usize);
    const island = try a.alloc(usize, m.faces.len);
    @memset(island, unseen);
    var boxes: std.ArrayList(Bounds) = .empty;
    var queue: std.ArrayList(usize) = .empty;
    for (island, 0..) |id, seed| {
        if (id != unseen) continue;
        const chart = boxes.items.len;
        const box = try boxes.addOne(a);
        box.* = .{};
        island[seed] = chart;
        if (o.mode == .unwrap) try flatten(m, seed, rows[seed], 0, .{ 0, 0 }, null);
        queue.clearRetainingCapacity();
        try queue.append(a, seed);
        var cursor: usize = 0;
        while (cursor < queue.items.len) : (cursor += 1) {
            const i = queue.items[cursor];
            const f = m.faces[i];
            for (f, 0..) |x, j| {
                const p = rows[i][j];
                for (0..2) |k| {
                    box.lo[k] = @min(box.lo[k], p[k]);
                    box.hi[k] = @max(box.hi[k], p[k]);
                }
                const b = (j + 1) % f.len;
                const link = links.get(key(x, f[b])).?;
                if (link.cut) continue;
                const adj = if (link.first.face == i) link.second orelse continue else link.first;
                const t = adj.face;
                if (m.faces[t][adj.at] == x) return error.InconsistentWinding;
                const q = rows[i][b];
                const r = rows[t];
                const next = (adj.at + 1) % r.len;
                if (o.mode == .pack) {
                    if (!std.meta.eql(r[adj.at], q) or !std.meta.eql(r[next], p)) continue;
                } else if (island[t] == unseen) {
                    try flatten(m, t, r, adj.at, q, p);
                } else {
                    // Non-developable cycles need more cuts, not a silent tear.
                    const tol = 1e-7 * @max(@abs(q[0] - p[0]), @abs(q[1] - p[1]));
                    for (0..2) |k| if (@abs(r[adj.at][k] - q[k]) > tol or @abs(r[next][k] - p[k]) > tol) return error.NeedsSeams;
                }
                if (island[t] != unseen) continue;
                island[t] = chart;
                try queue.append(a, t);
            }
        }
    }
    const cols: usize = @intFromFloat(@ceil(@sqrt(@as(f64, @floatFromInt(boxes.items.len)))));
    const cell = 1 / @as(f64, @floatFromInt(cols));
    for (rows, island) |row, id| {
        const box = boxes.items[id];
        const size = @max(box.hi[0] - box.lo[0], box.hi[1] - box.lo[1]);
        if (size == 0 or !std.math.isFinite(size)) return error.InvalidUV;
        const tile = UV{ @floatFromInt(id % cols), @floatFromInt(id / cols) };
        for (row) |*p| for (0..2) |k| {
            const centered = (p[k] - box.lo[k]) - 0.5 * (box.hi[k] - box.lo[k]);
            p[k] = cell * (tile[k] + 0.5 + (1 - 2 * o.margin) * (centered / size));
        };
    }
}

test "hinge unfolds isometrically, seam and existing discontinuity split charts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = try mesh.init(a, &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 1, 1, 0 }, .{ 0, 1, 0 }, .{ 1, 1, 1 }, .{ 0, 1, 1 } }, &.{ &.{ 0, 1, 2, 3 }, &.{ 3, 2, 4, 5 } });
    try std.testing.expectError(error.MissingUV, apply(a, m, .{ .mode = .pack }));
    try std.testing.expectError(error.InvalidSeam, apply(a, m, .{ .mode = .unwrap, .seams = &.{.{ 0, 2 }} }));
    const flat = try apply(a, m, .{ .mode = .unwrap, .margin = 0 });
    const u = flat.uvs.?;
    try std.testing.expectEqual(UV{ 0.25, 0 }, u[0]);
    try std.testing.expectEqual(UV{ 0.75, 1 }, u[6]);
    try std.testing.expectEqual(u[3], u[4]);
    try std.testing.expectEqual(u[2], u[5]);
    const split = try apply(a, m, .{ .mode = .unwrap, .seams = &.{.{ 3, 2 }} });
    const repacked = try apply(a, split, .{ .mode = .pack, .margin = 0.1 });
    try std.testing.expect(repacked.uvs.?[3][0] < 0.5 and repacked.uvs.?[4][0] > 0.5);
    try std.testing.expectEqual(m.faces.ptr, repacked.faces.ptr);
}

test "projection longitude follows face across the cut and poles use its midpoint" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = try mesh.init(a, &.{ .{ -1, 1, 0 }, .{ -1, -1, 0 }, .{ 0, 0, 1 }, .{ 1, -1, 0 } }, &.{ &.{ 0, 1, 2 }, &.{ 1, 3, 2 } });
    for ([_]Options{ .{ .mode = .spherical }, .{ .mode = .cylindrical } }) |o| {
        const u = (try apply(a, m, o)).uvs.?;
        try std.testing.expectApproxEqAbs(0.25, u[1][0] - u[0][0], 1e-10);
        try std.testing.expectApproxEqAbs(1, u[1][0] - u[3][0], 1e-10);
        try std.testing.expectApproxEqAbs(1, u[2][0], 1e-10);
        try std.testing.expectApproxEqAbs(1, u[2][1], 1e-10);
        try std.testing.expectApproxEqAbs(0.25, u[5][0], 1e-10);
        try std.testing.expectEqual(@as(f64, if (o.mode == .spherical) 0.5 else 0), u[0][1]);
    }
}

test "cube needs cuts to unfold; box projection, planar and transform preserve source" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = try @import("primitives.zig").create(a, .{ .op = "cube", .id = "box" });
    try std.testing.expectError(error.NeedsSeams, apply(a, m, .{ .mode = .unwrap }));
    const cube = try apply(a, m, .{ .mode = .cube });
    try std.testing.expectEqual(24, cube.uvs.?.len);
    try std.testing.expectEqual(UV{ 1, 0 }, cube.uvs.?[0]);
    const plane = try apply(a, m, .{ .mode = .planar, .axis = .x });
    const moved = try apply(a, plane, .{ .mode = .transform, .rotation = std.math.pi / 2.0, .scale = .{ 2, 1 }, .offset = .{ 1, 2 } });
    try std.testing.expectEqual(UV{ 0, 0 }, plane.uvs.?[0]);
    try std.testing.expectApproxEqAbs(2, moved.uvs.?[0][0], 1e-10);
    try std.testing.expectApproxEqAbs(1.5, moved.uvs.?[0][1], 1e-10);
}
