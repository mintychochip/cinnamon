//! Regular local-space cage. Interpolate displacements, not absolute positions:
//! an unedited cage is the identity even beyond its boundary.
const std = @import("std");
const mesh = @import("mesh.zig");
const animation = @import("animation.zig");
const Vec = mesh.Vec;

pub const Options = struct {
    resolution: [3]usize = .{ 2, 2, 2 },
    min: Vec = @splat(-1),
    max: Vec = @splat(1),
    interpolation: enum { linear, bspline } = .bspline,
    controls: []const struct { index: usize, offset: Vec },
    strength: f64 = 1,
    keys: []const animation.Key = &.{},
    vertex_group: ?[]const u8 = null,
    invert: bool = false,
};

const Axis = struct {
    indices: [4]usize = undefined,
    weights: [4]f64 = undefined,

    fn sample(x: f64, lo: f64, hi: f64, count: usize, smooth: bool) Axis {
        const last: f64 = @floatFromInt(count - 1);
        // Clamp the support indices individually. The spline keeps blending
        // for one cell outside the cage, then extends the endpoint offset.
        const u = std.math.clamp((x - lo) / (hi - lo) * last, -1, last + 1);
        const base = @floor(u);
        const t = u - base;
        const s = 1 - t;
        var axis: Axis = .{};
        if (smooth) {
            axis.weights = .{ s * s * s / 6, (4 - 6 * t * t + 3 * t * t * t) / 6, (4 - 6 * s * s + 3 * s * s * s) / 6, t * t * t / 6 };
        } else {
            axis.weights = .{ s, t, 0, 0 };
        }
        const start = if (smooth) base - 1 else base;
        for (&axis.indices, 0..) |*index, i| {
            const k: f64 = @floatFromInt(i);
            index.* = @intFromFloat(std.math.clamp(start + k, 0, last));
        }
        return axis;
    }
};

fn group(m: mesh.Mesh, name: []const u8) ![]const f64 {
    for (m.attributes orelse &.{}) |attr| {
        if (attr.domain != .point or !std.mem.eql(u8, attr.name, name)) continue;
        if (attr.values.len != m.vertices.len) return error.InvalidWeights;
        for (attr.values) |w| if (!(w >= 0 and w <= 1)) return error.InvalidWeights;
        return attr.values;
    }
    return error.MissingVertexGroup;
}

fn valid(v: Vec) bool {
    for (v) |x| if (!(@abs(x) <= 1e50)) return false;
    return true;
}

pub fn apply(a: std.mem.Allocator, m: mesh.Mesh, o: Options, frame: i32) !mesh.Mesh {
    if (!valid(o.min) or !valid(o.max)) return error.InvalidLatticeBounds;
    var count: usize = 1;
    for (o.resolution, o.min, o.max) |n, lo, hi| {
        if (n < 2 or n > 64) return error.InvalidLatticeResolution;
        if (lo >= hi) return error.InvalidLatticeBounds;
        count *= n;
    }
    if (o.controls.len > count) return error.InvalidLatticeControl;
    const offsets = try a.alloc(?Vec, count);
    defer a.free(offsets);
    @memset(offsets, null);
    for (o.controls) |c| {
        if (c.index >= count or offsets[c.index] != null or !valid(c.offset)) return error.InvalidLatticeControl;
        offsets[c.index] = c.offset;
    }
    const curve = animation.Curve{ .value = o.strength, .keys = o.keys };
    const strength = try curve.sample(frame);
    if (!std.math.isFinite(strength)) return error.InvalidStrength;
    const weights = if (o.vertex_group) |name| try group(m, name) else null;
    const smooth = o.interpolation == .bspline;
    const taps: usize = if (smooth) 4 else 2;
    const vertices = try a.dupe(Vec, m.vertices);
    errdefer a.free(vertices);
    for (vertices, 0..) |*v, i| {
        const influence = if (weights) |w| (if (o.invert) 1 - w[i] else w[i]) else 1;
        if (influence == 0 or strength == 0) continue;
        var axes: [3]Axis = undefined;
        for (&axes, v.*, o.min, o.max, o.resolution) |*axis, x, lo, hi, n| {
            axis.* = Axis.sample(x, lo, hi, n, smooth);
        }
        const x, const y, const z = axes;
        var delta: Vec = @splat(0);
        for (0..taps) |k| {
            for (0..taps) |j| {
                const row = (z.indices[k] * o.resolution[1] + y.indices[j]) * o.resolution[0];
                for (0..taps) |h| {
                    const offset = offsets[row + x.indices[h]] orelse continue;
                    const w = x.weights[h] * y.weights[j] * z.weights[k];
                    for (&delta, offset) |*d, value| d.* += value * w;
                }
            }
        }
        for (v, delta) |*p, d| p.* += d * strength * influence;
        if (!valid(v.*)) return error.InvalidVertex;
    }
    var result = m;
    result.vertices = vertices;
    return result;
}

test "trilinear corner, group and animated strength on an asymmetric cage" {
    const m = mesh.Mesh{ .vertices = &.{ .{ 1, 2, 1 }, .{ 5, 4, 2 }, .{ 4, 4, 2 } }, .faces = &.{&.{ 0, 1, 2 }}, .attributes = &.{.{ .name = "mask", .domain = .point, .values = &.{ 0.5, 1, 0 } }} };
    const out = try apply(std.testing.allocator, m, .{
        .min = @splat(0),
        .max = .{ 4, 4, 2 },
        .interpolation = .linear,
        .controls = &.{.{ .index = 7, .offset = .{ 0, 0, 16 } }},
        .vertex_group = "mask",
        .keys = &.{ .{ .frame = 1, .value = 0 }, .{ .frame = 11, .value = 1 } },
    }, 6);
    defer std.testing.allocator.free(out.vertices);
    try std.testing.expectEqual(Vec{ 1, 2, 1.25 }, out.vertices[0]);
    try std.testing.expectEqual(Vec{ 5, 4, 10 }, out.vertices[1]);
    try std.testing.expectEqual(m.vertices[2], out.vertices[2]);
    try std.testing.expect(out.faces.ptr == m.faces.ptr and out.attributes.?.ptr == m.attributes.?.ptr);
    try std.testing.expectEqual(@as(f64, 1), m.vertices[0][2]);
}

test "tensor cubic spline has four taps and extends past bounds" {
    const m = mesh.Mesh{ .vertices = &.{ .{ 0, 0, 0 }, .{ -1, 0, 0 }, .{ -1.5, 0, 0 }, .{ -2, 0, 0 } }, .faces = &.{} };
    const out = try apply(std.testing.allocator, m, .{ .resolution = @splat(3), .controls = &.{.{ .index = 13, .offset = .{ 0, 0, 108 } }} }, 1);
    defer std.testing.allocator.free(out.vertices);
    for (out.vertices, [_]f64{ 32, 8, 1, 0 }) |v, z| try std.testing.expectApproxEqAbs(z, v[2], 1e-12);
}

test "reject invalid cage, bad group and duplicate control" {
    const a = std.testing.allocator;
    const m = mesh.Mesh{ .vertices = &.{}, .faces = &.{} };
    try std.testing.expectError(error.InvalidLatticeResolution, apply(a, m, .{ .resolution = .{ 2, 2, std.math.maxInt(usize) }, .controls = &.{} }, 0));
    try std.testing.expectError(error.InvalidLatticeBounds, apply(a, m, .{ .max = @splat(-1), .controls = &.{} }, 0));
    try std.testing.expectError(error.MissingVertexGroup, apply(a, m, .{ .vertex_group = "absent", .controls = &.{} }, 0));
    try std.testing.expectError(error.InvalidLatticeControl, apply(a, m, .{ .controls = &.{ .{ .index = 0, .offset = @splat(0) }, .{ .index = 0, .offset = @splat(1) } } }, 0));
}
