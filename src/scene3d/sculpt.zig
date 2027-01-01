//! Object-local, fixed-topology strokes on validated, arena-owned meshes.
const std = @import("std");
const mesh = @import("mesh.zig");
const Vec = mesh.Vec;
const Sample = struct { position: Vec, pressure: f64 = 1 };
pub const Options = struct {
    brush: enum { draw, inflate, grab, smooth, pinch, mask },
    points: []const Sample,
    radius: f64,
    strength: f64 = 0.5,
    spacing: f64 = 0.25,
    falloff: enum { smooth, linear, sharp, constant } = .smooth,
    symmetry: [3]bool = @splat(false),
    direction: ?Vec = null,
    delta: ?Vec = null,
    mask: []const u8 = "sculpt_mask",
};

fn add(v: Vec, d: Vec, s: f64) Vec {
    return .{ v[0] + s * d[0], v[1] + s * d[1], v[2] + s * d[2] };
}
fn length(v: Vec) f64 {
    return @sqrt(v[0] * v[0] + v[1] * v[1] + v[2] * v[2]);
}
fn unit(v: Vec) Vec {
    const n = length(v);
    return if (n > 0) .{ v[0] / n, v[1] / n, v[2] / n } else @splat(0);
}
fn check(v: Vec) !void {
    for (v) |x| if (!(@abs(x) <= 1e50)) return error.InvalidVertex;
}

// Carry the residual across segments so adding collinear input samples doesn't
// change deposition. A hard count also terminates sub-ULP step sizes.
fn resample(a: std.mem.Allocator, o: Options, max: usize) ![]const Sample {
    var dabs: std.ArrayList(Sample) = .empty;
    const step = o.radius * o.spacing;
    var next = step;
    try dabs.append(a, o.points[0]);
    for (o.points[1..], 1..) |p, i| {
        const start = o.points[i - 1];
        const d = add(p.position, start.position, -1);
        const n = length(d);
        if (n == 0) continue;
        while (next <= n) : (next += step) {
            if (dabs.items.len >= max) return error.SculptWorkLimit;
            const t = next / n;
            try dabs.append(a, .{ .position = add(start.position, d, t), .pressure = start.pressure + t * (p.pressure - start.pressure) });
        }
        next -= n;
    }
    return dabs.items;
}

// Freeze the one-ring sums before updating any vertex in a dab.
fn field(m: mesh.Mesh, sums: []Vec, degrees: ?[]u32) void {
    @memset(sums, @splat(0));
    if (degrees) |counts| {
        @memset(counts, 0);
        for (m.edges) |e| {
            for (0..2) |j| {
                const i = e[j];
                sums[i] = add(sums[i], m.vertices[e[1 - j]], 1);
                counts[i] += 1;
            }
        }
    } else {
        for (m.faces) |f| {
            const n = mesh.normal(m.vertices, f);
            for (f) |i| sums[i] = add(sums[i], n, 1);
        }
    }
}

pub fn apply(a: std.mem.Allocator, m: mesh.Mesh, o: Options, frame: i32) !mesh.Mesh {
    _ = frame;
    if (!(o.radius >= 1e-12 and o.radius <= 1e50 and o.spacing >= 0.01 and o.spacing <= 10 and @abs(o.strength) <= 1) or
        o.points.len == 0 or o.points.len > 65536 or o.mask.len == 0) return error.InvalidStroke;
    for (o.points) |p| {
        try check(p.position);
        if (!(p.pressure >= 0 and p.pressure <= 1)) return error.InvalidPressure;
    }
    if (o.brush == .smooth and o.strength < 0) return error.InvalidStroke;
    if ((o.delta != null) != (o.brush == .grab)) return error.InvalidStroke;
    if (o.delta) |d| {
        try check(d);
        if (o.points.len != 1) return error.InvalidStroke;
    }
    if (o.direction) |d| {
        try check(d);
        if (o.brush != .draw or length(d) == 0) return error.InvalidStroke;
    }
    const axis = unit(o.direction orelse .{ 0, 0, 1 });
    const nv = m.vertices.len;
    var cost = nv + 1;
    if (o.brush == .inflate) {
        for (m.faces) |f| cost += f.len;
    } else if (o.brush == .smooth) cost += m.edges.len;
    const limit = @min(65536, 64_000_000 / cost);
    if (limit == 0) return error.SculptWorkLimit;
    const dabs = try resample(a, o, limit);
    var out = m;
    const attrs = m.attributes orelse &.{};
    var index = attrs.len;
    var mask: ?[]const f64 = null;
    for (attrs, 0..) |attr, i| {
        if (!std.mem.eql(u8, attr.name, o.mask)) continue;
        if (attr.domain != .point or attr.values.len != nv) return error.InvalidMask;
        for (attr.values) |w| if (!(w >= 0 and w <= 1)) return error.InvalidMask;
        mask = attr.values;
        index = i;
        break;
    }
    var paint: ?[]f64 = null;
    if (o.brush == .mask) {
        const values = try a.alloc(f64, nv);
        if (mask) |src| @memcpy(values, src) else @memset(values, 0);
        const updated = try a.alloc(mesh.Attribute, @max(attrs.len, index + 1));
        @memcpy(updated[0..attrs.len], attrs);
        updated[index] = .{ .name = o.mask, .domain = .point, .values = values };
        out.attributes = updated;
        paint = values;
    }
    const vertices = if (paint == null) try a.dupe(Vec, m.vertices) else null;
    if (vertices) |v| out.vertices = v;
    const sums = if (o.brush == .smooth or o.brush == .inflate) try a.alloc(Vec, nv) else null;
    const degrees = if (o.brush == .smooth) try a.alloc(u32, nv) else null;
    for (dabs) |dab| {
        if (sums) |s| field(out, s, degrees);
        for (out.vertices, 0..) |v, i| {
            // Nearest reflected dab wins, never double-stamp overlap. Average
            // opposite displacements on a symmetry plane to keep seams fixed.
            var center = dab.position;
            var sign: Vec = @splat(1);
            for (o.symmetry, 0..) |enabled, k| {
                if (!enabled) continue;
                if ((v[k] < 0) != (center[k] < 0)) {
                    center[k] *= -1;
                    sign[k] = -1;
                }
                if (v[k] == 0) sign[k] = 0;
            }
            const toward = add(center, v, -1);
            const t = 1 - length(toward) / o.radius;
            if (t <= 0) continue;
            const weight = o.strength * dab.pressure * switch (o.falloff) {
                .constant => @as(f64, 1),
                .linear => t,
                .smooth => t * t * (3 - 2 * t),
                .sharp => t * t,
            };
            if (paint) |values| {
                values[i] = std.math.clamp(values[i] + weight, 0, 1);
                continue;
            }
            const factor = weight * (if (mask) |values| 1 - values[i] else 1);
            var d = switch (o.brush) {
                .draw => add(@splat(0), axis, o.radius),
                .inflate => add(@splat(0), unit(sums.?[i]), o.radius),
                .grab => o.delta.?,
                .pinch => toward,
                .smooth => if (degrees.?[i] == 0) continue else add(add(@splat(0), sums.?[i], 1 / @as(f64, @floatFromInt(degrees.?[i]))), v, -1),
                .mask => unreachable,
            };
            for (&d, sign) |*x, s| {
                if (s == 0 or o.brush == .draw or o.brush == .grab) x.* *= s;
            }
            vertices.?[i] = add(v, d, factor);
            try check(vertices.?[i]);
        }
    }
    return out;
}

const origin = Sample{ .position = @splat(0) };
test "pressure interpolation and spacing across segments; no endpoint overspray" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = try mesh.init(a, &.{ .{ 1, 0, 0 }, .{ 1, 0.5, 0 }, .{ 0, 0, 0 } }, &.{});
    const out = try apply(a, m, .{ .brush = .draw, .points = &.{ .{ .position = @splat(0), .pressure = 0 }, .{ .position = .{ 0.5, 0, 0 }, .pressure = 0.25 }, .{ .position = .{ 2, 0, 0 } } }, .radius = 1, .strength = 1, .spacing = 1, .falloff = .sharp }, 1);
    try std.testing.expectEqual(0.5, out.vertices[0][2]);
    try std.testing.expectEqual(0.125, out.vertices[1][2]);
    try std.testing.expectEqual(0, out.vertices[2][2]);
    try std.testing.expectEqual(0, m.vertices[0][2]);
}

test "mask painting protects reflected grab; overlap and seam" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = try mesh.init(a, &.{ .{ 1, 0, 0 }, .{ -1, 0, 0 }, .{ 0, 0, 0 } }, &.{});
    const masked = try apply(a, m, .{ .brush = .mask, .points = &.{.{ .position = .{ 1, 0, 0 } }}, .radius = 0.5, .strength = 1 }, 1);
    const out = try apply(a, masked, .{ .brush = .grab, .delta = .{ 1, 0, 1 }, .points = &.{origin}, .radius = 2, .symmetry = .{ true, false, false }, .falloff = .constant, .strength = 1 }, 1);
    try std.testing.expectEqual(m.vertices[0], out.vertices[0]);
    try std.testing.expectEqual(Vec{ -2, 0, 1 }, out.vertices[1]);
    try std.testing.expectEqual(Vec{ 0, 0, 1 }, out.vertices[2]);
}

test "inflate follows winding and smooth uses simultaneous edge averages" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = try mesh.init(a, &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 0, 1, 0 } }, &.{&.{ 0, 2, 1 }});
    var o: Options = .{ .brush = .inflate, .radius = 2, .strength = 1, .falloff = .constant, .points = &.{origin} };
    const inflated = try apply(a, m, o, 1);
    try std.testing.expectEqual(-2, inflated.vertices[0][2]);
    o.brush = .smooth;
    const smooth = try apply(a, m, o, 1);
    try std.testing.expectEqual(Vec{ 0.5, 0.5, 0 }, smooth.vertices[0]);
    try std.testing.expectEqual(Vec{ 0.5, 0, 0 }, smooth.vertices[2]);
    o.brush = .pinch;
    const pinch = try apply(a, m, o, 1);
    try std.testing.expectEqual(Vec{ 0, 0, 0 }, pinch.vertices[2]);
}

test "invalid pressure, radius, mask and extreme sampling" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var m = try mesh.init(a, &.{.{ 0, 0, 0 }}, &.{});
    var o: Options = .{ .brush = .draw, .radius = std.math.nan(f64), .points = &.{origin} };
    try std.testing.expectError(error.InvalidStroke, apply(a, m, o, 1));
    o.radius = 1;
    o.points = &.{.{ .position = @splat(0), .pressure = -1 }};
    try std.testing.expectError(error.InvalidPressure, apply(a, m, o, 1));
    o.points = &.{ origin, .{ .position = .{ 1e40, 0, 0 } } };
    try std.testing.expectError(error.SculptWorkLimit, apply(a, m, o, 1));
    o.points = &.{origin};
    m.attributes = &.{.{ .name = "sculpt_mask", .domain = .point, .values = &.{2} }};
    try std.testing.expectError(error.InvalidMask, apply(a, m, o, 1));
}
