//! Point-domain paint on validated, arena-owned meshes. Colors use three
//! ordinary attributes so each channel also works as a deformation mask.
const std = @import("std");
const mesh = @import("mesh.zig");
const Vec = mesh.Vec;
const Name = []const u8;
const Allocator = std.mem.Allocator;

pub const Options = struct {
    mode: enum { fill, gradient, brush, blur, normalize },
    layer: ?Name = null,
    channels: ?[3]Name = null,
    groups: []const Name = &.{},
    value: ?f64 = null,
    color: ?Vec = null,
    end_value: ?f64 = null,
    end_color: ?Vec = null,
    start: ?Vec = null,
    end: ?Vec = null,
    points: []const Vec = &.{},
    radius: ?f64 = null,
    falloff: enum { smooth, linear, constant } = .smooth,
    strength: f64 = 1,
    iterations: u32 = 1,
};

fn unit(x: f64) bool {
    return x >= 0 and x <= 1;
}
fn clamp(x: f64) f64 {
    return std.math.clamp(x, 0, 1);
}
fn checkPoint(p: Vec) !void {
    for (p) |x| if (!(@abs(x) <= 1e50)) return error.InvalidPaintPoint;
}
fn sub(p: Vec, q: Vec) Vec {
    return .{ p[0] - q[0], p[1] - q[1], p[2] - q[2] };
}
fn dot(p: Vec, q: Vec) f64 {
    return p[0] * q[0] + p[1] * q[1] + p[2] * q[2];
}
fn project(offset: Vec, axis: Vec) f64 {
    const d = dot(axis, axis);
    return if (d == 0) 0 else clamp(dot(offset, axis) / d);
}

// Use distance to the whole polyline, not one deposit per sample: long
// segments have no gaps and doubling back doesn't darken a stroke.
fn coverage(p: Vec, o: Options) f64 {
    var prev = o.points[0];
    var best = std.math.inf(f64);
    for (o.points) |q| {
        const axis = sub(q, prev);
        var offset = sub(p, prev);
        const t = project(offset, axis);
        for (&offset, axis) |*x, d| x.* -= t * d;
        best = @min(best, dot(offset, offset));
        prev = q;
    }
    const r = o.radius.?;
    if (best > r * r) return 0;
    const w = clamp(1 - @sqrt(best) / r);
    return switch (o.falloff) {
        .smooth => w * w * (3 - 2 * w),
        .linear => w,
        .constant => 1,
    };
}

fn validate(m: mesh.Mesh, o: Options, count: usize) !void {
    if (!unit(o.strength) or count == 0 or count > 64) return error.InvalidPaint;
    if (m.vertices.len * count > 32_000_000) return error.PaintWorkLimit;
    const rgb = o.channels != null;
    if ((rgb and (o.value != null or o.end_value != null)) or
        (!rgb and (o.color != null or o.end_color != null))) return error.InvalidPaint;
    for ([_]?Vec{ o.color, o.end_color }) |color| if (color) |c| {
        for (c) |v| if (!unit(v)) return error.InvalidPaintValue;
    };
    if (!unit(o.value orelse 0) or !unit(o.end_value orelse 1)) return error.InvalidPaintValue;
    if (o.mode != .gradient and (o.start != null or o.end != null or o.end_value != null or o.end_color != null)) return error.InvalidPaint;
    if (o.mode != .brush and (o.points.len != 0 or o.radius != null or o.falloff != .smooth)) return error.InvalidPaint;
    if (o.mode != .blur and o.iterations != 1) return error.InvalidPaint;
    if ((o.mode == .blur or o.mode == .normalize) and (o.color != null or o.value != null)) return error.InvalidPaint;
    switch (o.mode) {
        .fill => {},
        .gradient => {
            const start = o.start orelse return error.InvalidGradient;
            const end = o.end orelse return error.InvalidGradient;
            try checkPoint(start);
            try checkPoint(end);
            const axis = sub(end, start);
            if (dot(axis, axis) < 1e-24) return error.InvalidGradient;
        },
        .brush => {
            const radius = o.radius orelse return error.InvalidBrush;
            if (o.points.len == 0 or !(radius >= 1e-12 and radius <= 1e50)) return error.InvalidBrush;
            if (o.points.len > 65536 or o.points.len * m.vertices.len > 100_000_000) return error.PaintWorkLimit;
            for (o.points) |p| try checkPoint(p);
        },
        .normalize => if (count < 2 or o.strength != 1) return error.InvalidWeights,
        .blur => {
            if (o.iterations == 0 or o.iterations > 1000 or
                (m.vertices.len + m.edges.len) * count * o.iterations > 100_000_000) return error.PaintWorkLimit;
        },
    }
}

// Jacobi diffusion: one simultaneous step toward the mean of the vertex
// and its neighbors. Including self avoids swapping values on a loose edge.
fn blur(a: Allocator, m: mesh.Mesh, layers: [][]f64, o: Options) !void {
    const sums = try a.alloc(f64, m.vertices.len);
    const counts = try a.alloc(u32, m.vertices.len);
    @memset(counts, 1);
    for (m.edges) |e| {
        counts[e[0]] += 1;
        counts[e[1]] += 1;
    }
    for (layers) |values| {
        for (0..o.iterations) |_| {
            @memcpy(sums, values);
            for (m.edges) |e| {
                sums[e[0]] += values[e[1]];
                sums[e[1]] += values[e[0]];
            }
            for (values, sums, counts) |*v, sum, n| {
                const mean = sum / @as(f64, @floatFromInt(n));
                v.* = clamp(v.* + o.strength * (mean - v.*));
            }
        }
    }
}

pub fn apply(a: Allocator, m: mesh.Mesh, o: Options) !mesh.Mesh {
    if ((o.mode == .normalize) != (o.groups.len != 0) or
        (o.layer != null and o.channels != null)) return error.InvalidPaint;
    const names: []const Name = if (o.layer) |name| &.{name} else if (o.channels) |*channels| channels else o.groups;
    if (o.mode == .normalize and (o.layer != null or o.channels != null)) return error.InvalidPaint;
    try validate(m, o, names.len);

    const old = m.attributes orelse &.{};
    const attrs = try a.alloc(mesh.Attribute, old.len + names.len);
    @memcpy(attrs[0..old.len], old);
    var len = old.len;
    const layers = try a.alloc([]f64, names.len);
    for (names, layers, 0..) |name, *layer, i| {
        if (name.len == 0) return error.InvalidAttribute;
        for (names[0..i]) |other| if (std.mem.eql(u8, name, other)) return error.DuplicateLayer;
        const values = try a.alloc(f64, m.vertices.len);
        layer.* = values;
        for (attrs[0..old.len]) |*attr| {
            if (!std.mem.eql(u8, attr.name, name)) continue;
            if (attr.domain != .point or attr.values.len != values.len) return error.InvalidAttribute;
            for (attr.values) |v| if (!unit(v)) return error.InvalidPaintValue;
            @memcpy(values, attr.values);
            attr.values = values;
            break;
        } else {
            if (o.mode == .normalize or o.mode == .blur) return error.MissingPaintLayer;
            @memset(values, 0);
            attrs[len] = .{ .name = name, .domain = .point, .values = values };
            len += 1;
        }
    }
    switch (o.mode) {
        .normalize => for (0..m.vertices.len) |i| {
            var total: f64 = 0;
            for (layers) |layer| total += layer[i];
            if (total > 0) for (layers) |layer| {
                layer[i] /= total;
            };
        },
        .blur => try blur(a, m, layers, o),
        else => {
            const from: Vec = o.color orelse @splat(o.value orelse if (o.mode == .gradient) @as(f64, 0) else 1);
            const to: Vec = o.end_color orelse @splat(o.end_value orelse 1);
            for (m.vertices, 0..) |p, i| {
                const t = if (o.mode == .gradient) project(sub(p, o.start.?), sub(o.end.?, o.start.?)) else 0;
                const alpha = if (o.mode == .brush) o.strength * coverage(p, o) else o.strength;
                for (layers, 0..) |layer, j| {
                    const target = from[j] + t * (to[j] - from[j]);
                    layer[i] = clamp(layer[i] + alpha * (target - layer[i]));
                }
            }
        },
    }
    var result = m;
    result.attributes = attrs[0..len];
    return result;
}

const line: mesh.Mesh = .{ .vertices = &.{ .{ -1, 0, 0 }, .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 2, 0, 0 } }, .faces = &.{}, .edges = &.{ .{ 0, 1 }, .{ 1, 2 } } };

test "gradient clips and drives deform without moving the input" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = try apply(a, line, .{ .mode = .gradient, .layer = "lift", .start = .{ -1, 0, 0 }, .end = .{ 1, 0, 0 } });
    const out = try @import("deform.zig").apply(a, m, .{ .mode = .displace, .vertex_group = "lift", .mid_level = 0 }, 1);
    for (out.vertices, m.vertices, [_]f64{ 0, 0.5, 1, 1 }) |p, original, z| {
        try std.testing.expectEqual(z, p[2]);
        try std.testing.expectEqual(0, original[2]);
    }
}

test "continuous RGB stroke mixes once and preserves untouched data" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rgb = [3]Name{ "r", "g", "b" };
    const base = try apply(a, line, .{ .mode = .fill, .channels = rgb, .color = .{ 1, 0, 0 } });
    const m = try apply(a, base, .{ .mode = .brush, .channels = rgb, .color = .{ 0, 1, 0.5 }, .radius = 2, .strength = 0.5, .points = &.{ .{ 0, -3, 0 }, .{ 0, 3, 0 }, .{ 0, -3, 0 } } });
    const attrs = m.attributes.?;
    try std.testing.expectEqualSlices(f64, &.{ 0.75, 0.5, 0.75, 1 }, attrs[0].values);
    try std.testing.expectEqualSlices(f64, &.{ 0.25, 0.5, 0.25, 0 }, attrs[1].values);
    try std.testing.expectEqualSlices(f64, &.{ 0.125, 0.25, 0.125, 0 }, attrs[2].values);
    try std.testing.expectEqual(1, base.attributes.?[0].values[1]);
    try std.testing.expectEqual(line.edges.ptr, m.edges.ptr);
}

test "normalize keeps zero rows; blur uses frozen one-ring and preserves isolated points" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var m = line;
    m.attributes = &.{ .{ .name = "a", .domain = .point, .values = &.{ 1, 0, 0, 1 } }, .{ .name = "b", .domain = .point, .values = &.{ 1, 0, 1, 0 } } };
    const weights = try apply(a, m, .{ .mode = .normalize, .groups = &.{ "a", "b" } });
    try std.testing.expectEqualSlices(f64, &.{ 0.5, 0, 1, 0 }, weights.attributes.?[1].values);
    const blurred = try apply(a, weights, .{ .mode = .blur, .layer = "a" });
    try std.testing.expectEqualSlices(f64, &.{ 0.25, 1.0 / 6.0, 0, 1 }, blurred.attributes.?[0].values);
    try std.testing.expectEqual(weights.attributes.?[1].values.ptr, blurred.attributes.?[1].values.ptr);
}

test "invalid paint cannot overwrite another domain or alias channels" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var m = line;
    m.attributes = &.{.{ .name = "face", .domain = .face, .values = &.{} }};
    try std.testing.expectError(error.InvalidAttribute, apply(a, m, .{ .mode = .fill, .layer = "face" }));
    try std.testing.expectError(error.DuplicateLayer, apply(a, m, .{ .mode = .fill, .channels = .{ "r", "r", "b" } }));
    try std.testing.expectError(error.InvalidGradient, apply(a, m, .{ .mode = .gradient, .layer = "x", .start = @splat(0), .end = @splat(0) }));
    try std.testing.expectError(error.InvalidBrush, apply(a, m, .{ .mode = .brush, .layer = "x", .radius = 0, .points = &.{@splat(0)} }));
    try std.testing.expectError(error.InvalidPaintValue, apply(a, m, .{ .mode = .fill, .layer = "x", .value = std.math.nan(f64) }));
}
