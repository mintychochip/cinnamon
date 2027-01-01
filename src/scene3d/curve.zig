//! Sampled splines and parallel-transport sweeps. Allocations use the scene arena.
const std = @import("std");
const mesh = @import("mesh.zig");
const Vec = mesh.Vec;
const Allocator = std.mem.Allocator;

pub const Options = struct {
    kind: enum { poly, bezier, nurbs } = .poly,
    points: []const Vec,
    handles_left: ?[]const Vec = null,
    handles_right: ?[]const Vec = null,
    degree: ?usize = null,
    weights: ?[]const f64 = null,
    knots: ?[]const f64 = null,
    cyclic: bool = false,
    resolution: ?usize = null,
    taper: ?[]const f64 = null,
    tilt: ?[]const f64 = null,
    bevel: ?f64 = null,
    segments: ?usize = null,
    profile: ?[]const mesh.UV = null,
    caps: bool = true,
};

fn float(i: usize) f64 {
    return @floatFromInt(i);
}
fn add(a: Vec, b: Vec) Vec {
    return .{ a[0] + b[0], a[1] + b[1], a[2] + b[2] };
}
fn scale(v: Vec, s: f64) Vec {
    return .{ v[0] * s, v[1] * s, v[2] * s };
}
fn sub(a: Vec, b: Vec) Vec {
    return add(a, scale(b, -1));
}
fn dot(a: Vec, b: Vec) f64 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}
fn cross(a: Vec, b: Vec) Vec {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}
fn unit(v: Vec) !Vec {
    const len = @sqrt(dot(v, v));
    if (!(len > 0)) return error.DegenerateCurve;
    return scale(v, 1 / len);
}
fn valid(x: f64) bool {
    return @abs(x) <= 1e50;
}

const Sample = struct {
    p: Vec,
    radius: f64,
    tilt: f64,
    weight: f64,

    fn control(o: Options, i: usize) Sample {
        return .{ .p = o.points[i], .radius = if (o.taper) |t| t[i] else 1, .tilt = if (o.tilt) |t| t[i] else 0, .weight = if (o.weights) |w| w[i] else 1 };
    }

    // Rational interpolation in Euclidean coordinates, carrying the new weight.
    fn mix(a: Sample, b: Sample, t: f64) Sample {
        const wa = (1 - t) * a.weight;
        const wb = t * b.weight;
        const w = wa + wb;
        const u = wa / w;
        const v = wb / w;
        return .{ .p = add(scale(a.p, u), scale(b.p, v)), .radius = u * a.radius + v * b.radius, .tilt = u * a.tilt + v * b.tilt, .weight = w };
    }
};

const max_degree = 12;
fn knot(o: Options, d: usize, i: usize) f64 {
    if (o.knots) |ks| return ks[i];
    return float(if (o.cyclic) i else @min(i, o.points.len) -| d);
}

fn evaluate(o: Options, d: usize, span: usize, t: f64) Sample {
    const n = o.points.len;
    if (o.kind != .nurbs) {
        const next = (span + 1) % n;
        const b = Sample.control(o, next);
        var s = Sample.mix(Sample.control(o, span), b, t);
        if (o.kind == .bezier) {
            const u = 1 - t;
            s.p = add(add(scale(o.points[span], u * u * u), scale(o.handles_right.?[span], 3 * t * u * u)), add(scale(o.handles_left.?[next], 3 * t * t * u), scale(b.p, t * t * t)));
        }
        return s;
    }
    // de Boor on a non-empty span [K[span+d], K[span+d+1]].
    const lo = knot(o, d, span + d);
    const hi = knot(o, d, span + d + 1);
    const x = if (t == 1) hi else std.math.clamp(lo + (hi - lo) * t, lo, hi);
    var work: [max_degree + 1]Sample = undefined;
    for (0..d + 1) |j| work[j] = Sample.control(o, (span + j) % n);
    for (1..d + 1) |r| {
        var j = d;
        while (j >= r) : (j -= 1) {
            const l = knot(o, d, span + j);
            const h = knot(o, d, span + j + d + 1 - r);
            work[j] = Sample.mix(work[j - 1], work[j], (x - l) / (h - l));
        }
    }
    return work[d];
}

fn validate(o: Options, d: usize) !void {
    const n = o.points.len;
    if (n < 2 or (o.cyclic and n < 3)) return error.InvalidPoints;
    if (n > 4_000_000) return error.MeshTooLarge;
    for (o.points) |p| for (p) |x| if (!valid(x)) return error.InvalidPoints;
    for ([_]?[]const Vec{ o.handles_left, o.handles_right }) |handles| {
        if (handles) |h| {
            if (o.kind != .bezier or h.len != n) return error.InvalidHandles;
            for (h) |p| for (p) |x| if (!valid(x)) return error.InvalidHandles;
        } else if (o.kind == .bezier) return error.InvalidHandles;
    }
    for ([_]?[]const f64{ o.weights, o.taper, o.tilt }, 0..) |values, i| if (values) |v| {
        if (v.len != n) return error.InvalidControlData;
        for (v) |x| if (!valid(x) or (i != 2 and x <= 0) or (i == 0 and x < 1e-50)) return error.InvalidControlData;
    };
    if (o.kind != .nurbs) {
        if (o.degree != null or o.weights != null or o.knots != null) return error.InvalidSpline;
    } else {
        if (d < 1 or d >= n or d > max_degree) return error.InvalidDegree;
        if (o.knots) |ks| {
            if (o.cyclic or ks.len != n + d + 1) return error.InvalidKnots;
            if (ks[d] == ks[d + 1] or ks[n] == ks[n - 1]) return error.InvalidKnots;
            for (ks, 0..) |k, i| {
                if (!valid(k) or (i > 0 and k < ks[i - 1])) return error.InvalidKnots;
                if (i <= d and k != ks[0] or i >= n and k != ks[n]) return error.InvalidKnots;
                if (i > d and i <= n and k == ks[i - d]) return error.InvalidKnots;
            }
        }
    }
    if (o.bevel) |b| if (!valid(b) or b <= 0) return error.InvalidBevel;
    if (o.segments) |s| if (s < 3 or o.profile != null or o.bevel == null) return error.InvalidProfile;
}

pub fn create(a: Allocator, o: Options) !mesh.Mesh {
    const n = o.points.len;
    const d = o.degree orelse @min(3, n -| 1);
    try validate(o, d);
    const res = o.resolution orelse @as(usize, if (o.kind == .poly) 1 else 12);
    if (res == 0) return error.InvalidResolution;
    const sides = if (o.profile) |p| p.len else if (o.bevel != null) o.segments orelse 8 else 0;
    if (o.profile != null and sides < 3) return error.InvalidProfile;
    const spans = if (o.cyclic) n else n - if (o.kind == .nurbs) d else @as(usize, 1);
    const extra: usize = @intFromBool(!o.cyclic);
    const budget = 4_000_000 / @max(1, sides);
    var active: usize = 0;
    for (0..spans) |i| {
        if (o.knots) |k| if (k[i + d] == k[i + d + 1]) continue;
        active += 1;
    }
    if (active == 0 or res > (budget -| extra) / active) return error.MeshTooLarge;
    const count = active * res + extra;
    const samples = try a.alloc(Sample, count);
    var index: usize = 0;
    for (0..spans) |i| {
        if (o.knots) |k| if (k[i + d] == k[i + d + 1]) continue;
        for (0..res) |j| {
            samples[index] = evaluate(o, d, i, float(j) / float(res));
            index += 1;
        }
    }
    if (!o.cyclic) samples[index] = evaluate(o, d, spans - 1, 1);
    const links = count - extra;
    for (0..links) |i| _ = try unit(sub(samples[(i + 1) % count].p, samples[i].p));
    if (sides != 0) return sweep(a, o, samples, links, sides);
    const vertices = try a.alloc(Vec, count);
    const edges = try a.alloc(mesh.Edge, links);
    for (samples, vertices) |s, *v| v.* = s.p;
    for (edges, 0..) |*e, i| e.* = .{ @intCast(i), @intCast((i + 1) % count) };
    return mesh.validate(a, .{ .vertices = vertices, .edges = edges, .faces = &.{} });
}

fn profile(a: Allocator, o: Options, m: usize) ![]const mesh.UV {
    const section = try a.alloc(mesh.UV, m);
    if (o.profile) |p| {
        var area: f64 = 0;
        var prev = p[m - 1];
        for (p) |q| {
            if (!valid(q[0]) or !valid(q[1]) or std.mem.eql(f64, &q, &prev)) return error.InvalidProfile;
            area += prev[0] * q[1] - prev[1] * q[0];
            prev = q;
        }
        if (area == 0) return error.InvalidProfile;
        for (section, 0..) |*q, i| q.* = p[if (area > 0) i else (m - i) % m];
    } else {
        for (section, 0..) |*q, i| {
            const angle = 2 * std.math.pi * float(i) / float(m);
            q.* = .{ @cos(angle), @sin(angle) };
        }
    }
    return section;
}

// Shortest rotation from one unit tangent to the next (Rodrigues formula).
fn transport(x: Vec, from: Vec, to: Vec) !Vec {
    const v = cross(from, to);
    const k = 1 + dot(from, to);
    if (k < 1e-12) return error.DegenerateCurve;
    const vx = cross(v, x);
    const y = add(add(x, vx), scale(cross(v, vx), 1 / k));
    return unit(sub(y, scale(to, dot(y, to))));
}

fn sweep(a: Allocator, o: Options, samples: []const Sample, links: usize, m: usize) !mesh.Mesh {
    const section = try profile(a, o, m);
    const n = samples.len;
    const tangents = try a.alloc(Vec, n);
    const axes = try a.alloc(Vec, n);
    for (samples, tangents, 0..) |s, *t, i| {
        const prev = samples[(i + n - 1) % n].p;
        const next = samples[(i + 1) % n].p;
        t.* = if (!o.cyclic and i == 0) try unit(sub(next, s.p)) else if (!o.cyclic and i == n - 1) try unit(sub(s.p, prev)) else try unit(add(try unit(sub(s.p, prev)), try unit(sub(next, s.p))));
    }
    const up: Vec = if (@abs(tangents[0][2]) < 0.9) .{ 0, 0, 1 } else .{ 0, 1, 0 };
    axes[0] = try unit(cross(up, tangents[0]));
    for (1..n) |i| axes[i] = try transport(axes[i - 1], tangents[i - 1], tangents[i]);
    // Spread residual rotation across every link, including the seam.
    var twist: f64 = 0;
    if (o.cyclic) {
        const end = try transport(axes[n - 1], tangents[n - 1], tangents[0]);
        twist = std.math.atan2(dot(tangents[0], cross(end, axes[0])), dot(end, axes[0])) / float(n);
    }
    const vertices = try a.alloc(Vec, n * m);
    for (samples, 0..) |s, i| {
        const angle = s.tilt + twist * float(i);
        const x = add(scale(axes[i], @cos(angle)), scale(cross(tangents[i], axes[i]), @sin(angle)));
        const y = cross(tangents[i], x);
        for (section, 0..) |q, j| vertices[i * m + j] = add(s.p, scale(add(scale(x, q[0]), scale(y, q[1])), s.radius * (o.bevel orelse 1)));
    }
    const caps = o.caps and !o.cyclic;
    const faces = try a.alloc(mesh.Face, links * m + @as(usize, if (caps) 2 else 0));
    const quads = try a.alloc([4]u32, links * m);
    for (0..links) |i| {
        const next = (i + 1) % n;
        for (0..m) |j| {
            const k = (j + 1) % m;
            const q = &quads[i * m + j];
            q.* = .{ @intCast(i * m + j), @intCast(i * m + k), @intCast(next * m + k), @intCast(next * m + j) };
            faces[i * m + j] = q;
        }
    }
    if (caps) {
        const first = try a.alloc(u32, m);
        const last = try a.alloc(u32, m);
        for (0..m) |j| {
            first[j] = @intCast(m - 1 - j);
            last[j] = @intCast((n - 1) * m + j);
        }
        faces[links * m] = first;
        faces[links * m + 1] = last;
    }
    return mesh.init(a, vertices, faces);
}

const testing = std.testing;
fn near(expected: Vec, actual: Vec) !void {
    for (expected, actual) |x, y| try testing.expectApproxEqAbs(x, y, 1e-12);
}

test "poly wire and cubic Bezier midpoint" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const points = &[_]Vec{ .{ 0, 0, 0 }, .{ 2, 0, 0 } };
    const line = try create(a, .{ .points = points, .resolution = 2 });
    try testing.expectEqual(Vec{ 1, 0, 0 }, line.vertices[1]);
    try testing.expectEqual(2, line.edges.len);
    try testing.expectEqual(0, line.faces.len);
    const cubic = try create(a, .{ .points = points, .kind = .bezier, .handles_left = &.{ .{ 0, 0, 0 }, .{ 2, 2, 0 } }, .handles_right = &.{ .{ 0, 2, 0 }, .{ 2, 0, 0 } }, .resolution = 2 });
    try testing.expectEqual(Vec{ 1, 1.5, 0 }, cubic.vertices[1]);
    try testing.expectEqual(points[1], cubic.vertices[2]);
}

test "rational quadratic quarter circle, repeated interior knot and periodic span" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = @sqrt(0.5);
    const arc = try create(a, .{ .kind = .nurbs, .points = &.{ .{ 1, 0, 0 }, .{ 1, 1, 0 }, .{ 0, 1, 0 } }, .weights = &.{ 1, r, 1 }, .resolution = 4 });
    try near(.{ r, r, 0 }, arc.vertices[2]);
    for (arc.vertices) |p| try testing.expectApproxEqAbs(@as(f64, 1), dot(p, p), 1e-12);
    const path = try create(a, .{ .kind = .nurbs, .points = &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 2, 0, 0 }, .{ 2, 1, 0 }, .{ 2, 2, 0 } }, .degree = 2, .knots = &.{ 0, 0, 0, 1, 1, 3, 3, 3 }, .resolution = 2 });
    try testing.expectEqual(5, path.vertices.len);
    try near(.{ 2, 0, 0 }, path.vertices[2]);
    try near(.{ 2, 2, 0 }, path.vertices[4]);
    const loop = try create(a, .{ .kind = .nurbs, .points = &.{ .{ 0, 0, 0 }, .{ 2, 0, 0 }, .{ 2, 2, 0 }, .{ 0, 2, 0 } }, .degree = 2, .cyclic = true, .resolution = 2 });
    try near(.{ 1, 0, 0 }, loop.vertices[0]);
    try near(.{ 0.25, 0.25, 0 }, loop.vertices[7]);
    try testing.expectEqual(8, loop.edges.len);
    try testing.expectEqual(mesh.Edge{ 0, 7 }, loop.edges[1]);
}

test "sweep scales and rotates a custom section, caps point outward, cyclic seam shares vertices" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tube = try create(a, .{ .points = &.{ .{ 0, 0, 0 }, .{ 0, 0, 3 } }, .profile = &.{ .{ 1, 0 }, .{ 0, -1 }, .{ -1, 0 }, .{ 0, 1 } }, .taper = &.{ 1, 2 }, .tilt = &.{ 0, std.math.pi / 2.0 } });
    try near(.{ 1, 0, 0 }, tube.vertices[0]);
    try near(.{ 0, 2, 3 }, tube.vertices[4]);
    try near(.{ 0, 0, -1 }, mesh.normal(tube.vertices, tube.faces[4]));
    try near(.{ 0, 0, 1 }, mesh.normal(tube.vertices, tube.faces[5]));
    const loop = try create(a, .{ .points = &.{ .{ 0, 0, 0 }, .{ 2, 0, 0 }, .{ 2, 2, 1 }, .{ 0, 2, 0 } }, .cyclic = true, .bevel = 0.1, .segments = 6 });
    try testing.expectEqual(24, loop.vertices.len);
    try testing.expectEqual(48, loop.edges.len);
    try testing.expectEqual(24, loop.faces.len);
}

test "reject malformed controls, degenerate spans and oversized requests" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = &[_]Vec{ .{ 0, 0, 0 }, .{ 1, 1, 1 }, .{ 2, 1, 0 } };
    try testing.expectError(error.InvalidPoints, create(a, .{ .points = &.{} }));
    try testing.expectError(error.InvalidHandles, create(a, .{ .points = p, .kind = .bezier }));
    try testing.expectError(error.InvalidDegree, create(a, .{ .points = p, .kind = .nurbs, .degree = 3 }));
    try testing.expectError(error.InvalidKnots, create(a, .{ .points = p, .kind = .nurbs, .degree = 1, .knots = &.{ 0, 0, 1, 1, 1 } }));
    try testing.expectError(error.InvalidControlData, create(a, .{ .points = p, .kind = .nurbs, .weights = &.{ 1, 0, 1 } }));
    try testing.expectError(error.InvalidControlData, create(a, .{ .points = p, .tilt = &.{ 1, 2 } }));
    try testing.expectError(error.InvalidProfile, create(a, .{ .points = p, .profile = &.{ .{ 0, 0 }, .{ 1, 0 }, .{ 2, 0 } } }));
    try testing.expectError(error.DegenerateCurve, create(a, .{ .points = &.{ p[0], p[0] } }));
    try testing.expectError(error.InvalidResolution, create(a, .{ .points = p, .resolution = 0 }));
    try testing.expectError(error.MeshTooLarge, create(a, .{ .points = p, .resolution = std.math.maxInt(usize) }));
}
