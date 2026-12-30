//! The one shape every CAD format becomes, and the renderer that turns
//! it into pixels. A parser adds points, triangles and lines; nothing
//! here knows which file they came from.
//!
//! The view is orthographic, from the front right and above with Z up,
//! which is how CAD programs open a part. Geometry with no depth is a
//! drawing, so it's seen straight on instead. Triangles go through a
//! z-buffer at twice the final size and average down. Corners share a
//! normal only across shallow angles, so a tessellated cylinder looks
//! round while a box keeps its edges. A parser that knows the model's
//! real edges adds them as lines; otherwise sharp and open edges are
//! found from the triangles.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{ InvalidCad, UnsupportedCad, CadTooLarge, OutOfMemory };

pub const Vec = [3]f64;
pub const Color = [3]u8;

pub const max_points = 4_000_000;
pub const max_triangles = 2_000_000;
pub const max_lines = 2_000_000;
/// Pixels touched before a render gives up, counted at sample size.
const max_work: u64 = 1 << 29;

const steel: Color = .{ 150, 172, 200 };
const edge_dark: Color = .{ 34, 42, 54 };
/// Lines with no surface behind them, legible on dark and light alike.
const wire: Color = .{ 96, 150, 214 };
const crease = 0.82; // cosine of about 35 degrees
const samples = 2; // per pixel, each way

pub const Triangle = struct { v: [3]u32, color: ?Color = null };
pub const Line = struct { v: [2]u32, color: ?Color = null };

/// Straight-alpha RGBA, rows top to bottom.
pub const Raster = struct { width: usize, height: usize, rgba: []u8 };

pub const Mesh = struct {
    gpa: Allocator,
    points: std.ArrayList(Vec) = .empty,
    triangles: std.ArrayList(Triangle) = .empty,
    lines: std.ArrayList(Line) = .empty,

    pub fn init(gpa: Allocator) Mesh {
        return .{ .gpa = gpa };
    }

    pub fn deinit(m: *Mesh) void {
        m.points.deinit(m.gpa);
        m.triangles.deinit(m.gpa);
        m.lines.deinit(m.gpa);
    }

    /// Adds a point and returns its index. Points needn't be shared:
    /// rendering joins the ones that coincide.
    pub fn point(m: *Mesh, p: Vec) Error!u32 {
        for (p) |c| if (!std.math.isFinite(c) or @abs(c) > 1e15) return error.InvalidCad;
        if (m.points.items.len >= max_points) return error.CadTooLarge;
        try m.points.append(m.gpa, p);
        return @intCast(m.points.items.len - 1);
    }

    /// Winding doesn't matter; surfaces are lit from both sides.
    pub fn triangle(m: *Mesh, v: [3]u32, color: ?Color) Error!void {
        for (v) |i| if (i >= m.points.items.len) return error.InvalidCad;
        if (m.triangles.items.len >= max_triangles) return error.CadTooLarge;
        try m.triangles.append(m.gpa, .{ .v = v, .color = color });
    }

    pub fn line(m: *Mesh, v: [2]u32, color: ?Color) Error!void {
        for (v) |i| if (i >= m.points.items.len) return error.InvalidCad;
        if (m.lines.items.len >= max_lines) return error.CadTooLarge;
        try m.lines.append(m.gpa, .{ .v = v, .color = color });
    }

    /// The model drawn as large as fits, cropped to its outline, on a
    /// transparent background. The caller owns the pixels.
    pub fn render(m: *const Mesh, gpa: Allocator, max_width: usize, max_height: usize) Error!Raster {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        var r: Renderer = .{ .mesh = m, .arena = arena_state.allocator() };
        return r.run(gpa, max_width, max_height);
    }
};

const Renderer = struct {
    mesh: *const Mesh,
    arena: Allocator,
    view: []Vec = &.{},
    weld: []u32 = &.{},
    normals: []Vec = &.{},
    width: usize = 0,
    height: usize = 0,
    depth: []f32 = &.{},
    pixels: [][4]u8 = &.{},
    bias: f64 = 0,
    /// Flat, so its lines stand on the terminal background even where
    /// arrowheads and hatches add triangles.
    drawing: bool = false,
    work: u64 = 0,

    fn run(r: *Renderer, gpa: Allocator, max_width: usize, max_height: usize) Error!Raster {
        const m = r.mesh;
        if (m.triangles.items.len == 0 and m.lines.items.len == 0) return error.InvalidCad;
        try r.project(@max(max_width, 16) * samples, @max(max_height, 16) * samples);

        r.depth = try r.arena.alloc(f32, r.width * r.height);
        @memset(r.depth, -std.math.inf(f32));
        r.pixels = try r.arena.alloc([4]u8, r.width * r.height);
        @memset(r.pixels, @splat(0));

        if (m.triangles.items.len > 0) {
            try r.weldPoints();
            try r.faceNormals();
            try r.fillAll();
        }
        for (m.lines.items) |l| try r.stroke(l.v, l.color orelse if (m.triangles.items.len > 0 and !r.drawing) edge_dark else wire);
        if (m.triangles.items.len > 0 and m.lines.items.len == 0) try r.featureEdges();
        return r.resolve(gpa);
    }

    /// Points in sample space: x right, y down, z towards the viewer.
    fn project(r: *Renderer, w: usize, h: usize) Error!void {
        const m = r.mesh;
        const used = try r.arena.alloc(bool, m.points.items.len);
        @memset(used, false);
        for (m.triangles.items) |t| for (t.v) |i| {
            used[i] = true;
        };
        for (m.lines.items) |l| for (l.v) |i| {
            used[i] = true;
        };
        const box = bounds(m.points.items, used);
        const extent = sub(box[1], box[0]);
        const longest = @max(extent[0], @max(extent[1], extent[2]));
        // The floor keeps a denormal-sized model from scaling to infinity.
        if (longest <= 1e-60) return error.InvalidCad;
        r.drawing = extent[2] <= longest * 1e-6;
        const toward: Vec = if (r.drawing)
            .{ 0, 0, 1 }
        else if (extent[1] <= longest * 1e-6)
            .{ 0, -1, 0 }
        else if (extent[0] <= longest * 1e-6)
            .{ 1, 0, 0 }
        else
            unit(.{ 1, -1.4, 1.05 });
        const right: Vec = if (toward[2] == 1) .{ 1, 0, 0 } else unit(cross(.{ 0, 0, 1 }, toward));
        const up = cross(toward, right);

        r.view = try r.arena.alloc(Vec, m.points.items.len);
        for (r.view, m.points.items) |*v, p| {
            // Subtracting the corner first keeps survey coordinates,
            // which sit millions of units out, from losing precision.
            const q = sub(p, box[0]);
            v.* = .{ dot(q, right), -dot(q, up), dot(q, toward) };
        }
        const seen = bounds(r.view, used);
        const pad: f64 = 2 * samples;
        const span = sub(seen[1], seen[0]);
        const scale = @min(
            (float(w) - 2 * pad) / @max(span[0], longest * 1e-9),
            (float(h) - 2 * pad) / @max(span[1], longest * 1e-9),
        );
        for (r.view) |*v| v.* = .{
            (v[0] - seen[0][0]) * scale + pad,
            (v[1] - seen[0][1]) * scale + pad,
            (v[2] - seen[0][2]) * scale,
        };
        r.width = sampleSize(span[0] * scale + 2 * pad, w);
        r.height = sampleSize(span[1] * scale + 2 * pad, h);
        // Enough to lift an edge off the faces it borders, and too
        // little to pull one through a thin wall.
        r.bias = 1.5 * samples;
    }

    fn sampleSize(wanted: f64, limit: usize) usize {
        const n: usize = @intFromFloat(@ceil(wanted / samples));
        return @min(limit, @max(1, n) * samples);
    }

    /// Coincident points under one index, so formats that repeat each
    /// corner still shade smoothly and still have shared edges.
    fn weldPoints(r: *Renderer) Error!void {
        r.weld = try r.arena.alloc(u32, r.view.len);
        var seen: std.AutoHashMapUnmanaged([3]i64, u32) = .empty;
        for (r.view, r.weld, 0..) |v, *to, i| {
            var key: [3]i64 = undefined;
            // An unused point can sit anywhere, so clamp it.
            for (&key, v) |*k, c| k.* = @intFromFloat(std.math.clamp(@round(c * 128), -1e15, 1e15));
            const got = try seen.getOrPut(r.arena, key);
            if (!got.found_existing) got.value_ptr.* = @intCast(i);
            to.* = got.value_ptr.*;
        }
    }

    fn faceNormals(r: *Renderer) Error!void {
        const all = r.mesh.triangles.items;
        r.normals = try r.arena.alloc(Vec, all.len);
        for (r.normals, all) |*n, t| {
            const c = cross(sub(r.view[t.v[1]], r.view[t.v[0]]), sub(r.view[t.v[2]], r.view[t.v[0]]));
            // Kept at twice the triangle's area, which is the weight
            // it should have in its corners' normals.
            n.* = c;
        }
    }

    fn fillAll(r: *Renderer) Error!void {
        const all = r.mesh.triangles.items;
        const start = try r.arena.alloc(u32, r.view.len + 1);
        @memset(start, 0);
        for (all) |t| for (t.v) |i| {
            start[r.weld[i] + 1] += 1;
        };
        for (start[1..], 0..) |*s, i| s.* += start[i];
        const faces = try r.arena.alloc(u32, all.len * 3);
        const next = try r.arena.dupe(u32, start[0..r.view.len]);
        for (all, 0..) |t, f| for (t.v) |i| {
            const w = r.weld[i];
            faces[next[w]] = @intCast(f);
            next[w] += 1;
        };
        for (all, 0..) |t, f| {
            const own = unit(r.normals[f]);
            var corners: [3]Vec = @splat(own);
            for (&corners, t.v) |*corner, i| {
                const around = faces[start[r.weld[i]]..start[r.weld[i] + 1]];
                // The hub of a huge fan would cost its square, and is
                // flat or a cone's tip anyway.
                if (around.len > 64) continue;
                var sum: Vec = @splat(0);
                for (around) |g| {
                    const n = r.normals[g];
                    const d = dot(own, unit(n));
                    if (@abs(d) < crease) continue;
                    sum = add(sum, mul(n, std.math.sign(d)));
                }
                if (dot(sum, sum) > 0) corner.* = unit(sum);
            }
            try r.fill(t.v, corners, t.color orelse steel);
        }
    }

    fn fill(r: *Renderer, v: [3]u32, normals: [3]Vec, color: Color) Error!void {
        const a = r.view[v[0]];
        const b = r.view[v[1]];
        const c = r.view[v[2]];
        const area = (b[0] - a[0]) * (c[1] - a[1]) - (c[0] - a[0]) * (b[1] - a[1]);
        if (@abs(area) < 1e-9) return;
        const top = @max(0, @min(a[1], @min(b[1], c[1])));
        const bottom = @min(float(r.height) - 1, @max(a[1], @max(b[1], c[1])));
        if (bottom < top) return;
        var y: usize = @intFromFloat(@floor(top));
        const last: usize = @intFromFloat(@floor(bottom));
        while (y <= last) : (y += 1) {
            const cy = float(y) + 0.5;
            var x0 = std.math.inf(f64);
            var x1 = -std.math.inf(f64);
            for ([_][2]Vec{ .{ a, b }, .{ b, c }, .{ c, a } }) |e| {
                const lo = @min(e[0][1], e[1][1]);
                const hi = @max(e[0][1], e[1][1]);
                if (cy < lo or cy > hi or hi == lo) continue;
                const x = e[0][0] + (cy - e[0][1]) / (e[1][1] - e[0][1]) * (e[1][0] - e[0][0]);
                x0 = @min(x0, x);
                x1 = @max(x1, x);
            }
            r.work += 1;
            if (x1 < x0) continue;
            const from = @max(0, @ceil(x0 - 0.5));
            const to = @min(float(r.width) - 1, @floor(x1 - 0.5));
            if (to < from) continue;
            var x: usize = @intFromFloat(from);
            const end: usize = @intFromFloat(to);
            r.work += end - x + 1;
            if (r.work > max_work) return error.CadTooLarge;
            while (x <= end) : (x += 1) {
                const cx = float(x) + 0.5;
                const wb = ((cx - a[0]) * (c[1] - a[1]) - (c[0] - a[0]) * (cy - a[1])) / area;
                const wc = ((b[0] - a[0]) * (cy - a[1]) - (cx - a[0]) * (b[1] - a[1])) / area;
                const wa = 1 - wb - wc;
                const z: f32 = @floatCast(wa * a[2] + wb * b[2] + wc * c[2]);
                const at = y * r.width + x;
                if (z <= r.depth[at]) continue;
                r.depth[at] = z;
                r.pixels[at] = shade(add(add(mul(normals[0], wa), mul(normals[1], wb)), mul(normals[2], wc)), color);
            }
        }
    }

    /// Sharp and open edges, for formats that carry only triangles.
    fn featureEdges(r: *Renderer) Error!void {
        const Edge = struct { face: u32, seen: u32 };
        var edges: std.AutoArrayHashMapUnmanaged([2]u32, Edge) = .empty;
        for (r.mesh.triangles.items, 0..) |t, f| {
            if (dot(r.normals[f], r.normals[f]) < 1e-18) continue;
            for (0..3) |k| {
                const p = r.weld[t.v[k]];
                const q = r.weld[t.v[(k + 1) % 3]];
                if (p == q) continue;
                const got = try edges.getOrPut(r.arena, .{ @min(p, q), @max(p, q) });
                if (!got.found_existing) {
                    got.value_ptr.* = .{ .face = @intCast(f), .seen = 1 };
                    continue;
                }
                const e = got.value_ptr;
                // 2 marks a smooth pair and 3 a sharp one.
                if (e.seen == 3) continue;
                const d = dot(unit(r.normals[e.face]), unit(r.normals[f]));
                e.seen = if (@abs(d) < crease) 3 else 2;
            }
        }
        for (edges.keys(), edges.values()) |key, e| if (e.seen != 2) try r.stroke(key, edge_dark);
    }

    fn stroke(r: *Renderer, v: [2]u32, color: Color) Error!void {
        const a = r.view[v[0]];
        const b = r.view[v[1]];
        const steps: usize = @intFromFloat(@ceil(@max(1, @max(@abs(b[0] - a[0]), @abs(b[1] - a[1])))));
        r.work += steps * 9;
        if (r.work > max_work) return error.CadTooLarge;
        for (0..steps + 1) |i| {
            const t = float(i) / float(steps);
            const p = add(mul(a, 1 - t), mul(b, t));
            const z: f32 = @floatCast(p[2] + r.bias);
            const cx: usize = @intFromFloat(@max(0, p[0]));
            const cy: usize = @intFromFloat(@max(0, p[1]));
            for (cy -| 1..@min(r.height, cy + 2)) |y| for (cx -| 1..@min(r.width, cx + 2)) |x| {
                const at = y * r.width + x;
                if (z < r.depth[at]) continue;
                r.depth[at] = z;
                r.pixels[at] = .{ color[0], color[1], color[2], 255 };
            };
        }
    }

    fn resolve(r: *Renderer, gpa: Allocator) Error!Raster {
        const w = r.width / samples;
        const h = r.height / samples;
        const rgba = try gpa.alloc(u8, w * h * 4);
        for (0..h) |y| for (0..w) |x| {
            var sums: [3]u32 = @splat(0);
            var covered: u32 = 0;
            for (0..samples) |dy| for (0..samples) |dx| {
                const px = r.pixels[(y * samples + dy) * r.width + x * samples + dx];
                if (px[3] == 0) continue;
                covered += 1;
                for (&sums, px[0..3]) |*s, c| s.* += c;
            };
            const out = rgba[(y * w + x) * 4 ..][0..4];
            out.* = @splat(0);
            if (covered == 0) continue;
            for (out[0..3], sums) |*o, s| o.* = @intCast(s / covered);
            out[3] = @intCast(covered * 255 / (samples * samples));
        };
        return .{ .width = w, .height = h, .rgba = rgba };
    }
};

/// Lit from above the viewer's right shoulder, with the surface turned
/// to face them, since many files don't wind their triangles the same way.
fn shade(normal: Vec, color: Color) [4]u8 {
    var n = unit(normal);
    if (n[2] < 0) n = mul(n, -1);
    // Sample space has y down, so light from above is negative y.
    const key = comptime unit(.{ 0.35, -0.8, 0.5 });
    const light = 0.36 + 0.56 * @max(0, dot(n, key)) + 0.16 * n[2];
    var out: [4]u8 = .{ 0, 0, 0, 255 };
    for (out[0..3], color) |*o, c| o.* = @intFromFloat(@min(255, @as(f64, @floatFromInt(c)) * light * 1.12));
    return out;
}

fn bounds(points: []const Vec, used: []const bool) [2]Vec {
    var lo: Vec = @splat(std.math.inf(f64));
    var hi: Vec = @splat(-std.math.inf(f64));
    for (points, used) |p, u| if (u) for (0..3) |k| {
        lo[k] = @min(lo[k], p[k]);
        hi[k] = @max(hi[k], p[k]);
    };
    return .{ lo, hi };
}

fn float(n: usize) f64 {
    return @floatFromInt(n);
}

pub fn add(a: Vec, b: Vec) Vec {
    return .{ a[0] + b[0], a[1] + b[1], a[2] + b[2] };
}

pub fn sub(a: Vec, b: Vec) Vec {
    return .{ a[0] - b[0], a[1] - b[1], a[2] - b[2] };
}

pub fn mul(a: Vec, s: f64) Vec {
    return .{ a[0] * s, a[1] * s, a[2] * s };
}

pub fn dot(a: Vec, b: Vec) f64 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

pub fn cross(a: Vec, b: Vec) Vec {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}

/// `a` at length one, or zero when it has no direction.
pub fn unit(a: Vec) Vec {
    const len = @sqrt(dot(a, a));
    return if (len > 0) mul(a, 1 / len) else @splat(0);
}

fn testBox(m: *Mesh) !void {
    for (0..8) |i| _ = try m.point(.{ @floatFromInt(i & 1), @floatFromInt(i >> 1 & 1), @floatFromInt(i >> 2) });
    for ([_][4]u32{ .{ 0, 1, 3, 2 }, .{ 4, 5, 7, 6 }, .{ 0, 1, 5, 4 }, .{ 2, 3, 7, 6 }, .{ 0, 2, 6, 4 }, .{ 1, 3, 7, 5 } }) |q| {
        try m.triangle(.{ q[0], q[1], q[2] }, null);
        try m.triangle(.{ q[0], q[2], q[3] }, null);
    }
}

test "a box shows three faces, dark edges and a clear background" {
    const gpa = std.testing.allocator;
    var m: Mesh = .init(gpa);
    defer m.deinit();
    try testBox(&m);
    const r = try m.render(gpa, 200, 160);
    defer gpa.free(r.rgba);
    try std.testing.expect(r.width <= 200 and r.height == 160);
    try std.testing.expectEqual(@as(u8, 0), r.rgba[3]);
    var counts: std.AutoHashMapUnmanaged([4]u8, usize) = .empty;
    defer counts.deinit(gpa);
    for (0..r.width * r.height) |i| {
        const got = try counts.getOrPutValue(gpa, r.rgba[i * 4 ..][0..4].*, 0);
        got.value_ptr.* += 1;
    }
    var faces: usize = 0;
    var it = counts.iterator();
    while (it.next()) |e| if (e.key_ptr[3] == 255 and e.value_ptr.* > 2000) {
        faces += 1;
    };
    try std.testing.expectEqual(@as(usize, 3), faces);
    try std.testing.expect(counts.get(.{ edge_dark[0], edge_dark[1], edge_dark[2], 255 }).? > 100);
}

test "a flat drawing is seen straight on, even far from the origin" {
    const gpa = std.testing.allocator;
    var m: Mesh = .init(gpa);
    defer m.deinit();
    const at = 5_000_000.0;
    const c = [_]u32{
        try m.point(.{ at, at, 0 }),           try m.point(.{ at + 40, at, 0 }),
        try m.point(.{ at + 40, at + 20, 0 }), try m.point(.{ at, at + 20, 0 }),
    };
    for (0..4) |i| try m.line(.{ c[i], c[(i + 1) % 4] }, .{ 255, 0, 0 });
    const r = try m.render(gpa, 200, 200);
    defer gpa.free(r.rgba);
    try std.testing.expect(r.width == 200 and r.height > 95 and r.height < 105);
    try std.testing.expectEqual(@as(u8, 0), r.rgba[(r.height / 2 * r.width + r.width / 2) * 4 + 3]);
    try std.testing.expectEqual(@as(u8, 255), r.rgba[(r.height / 2 * r.width + 2) * 4]);
}

test "bad geometry is an error rather than a crash" {
    const gpa = std.testing.allocator;
    var m: Mesh = .init(gpa);
    defer m.deinit();
    try std.testing.expectError(error.InvalidCad, m.render(gpa, 100, 100));
    try std.testing.expectError(error.InvalidCad, m.point(.{ std.math.nan(f64), 0, 0 }));
    const p = try m.point(.{ 1, 1, 1 });
    try std.testing.expectError(error.InvalidCad, m.triangle(.{ p, p, 9 }, null));
    try m.triangle(.{ p, p, p }, null);
    try std.testing.expectError(error.InvalidCad, m.render(gpa, 100, 100));
}
