//! Scalar F-curves and relative shape keys. No expression execution or callbacks.
const std = @import("std");
const mesh = @import("mesh.zig");
const Vec = mesh.Vec;
const Point = [2]f64;
const Allocator = std.mem.Allocator;

pub const Key = struct {
    frame: i32,
    value: f64,
    interpolation: enum { linear, constant, bezier } = .linear,
    left: ?Point = null,
    right: ?Point = null,
};
pub const Curve = struct {
    value: f64 = 0,
    keys: []const Key = &.{},
    extrapolation: enum { hold, linear, cycle } = .hold,

    pub fn validate(self: Curve) !void {
        if (!std.math.isFinite(self.value)) return error.InvalidKey;
        for (self.keys, 0..) |k, i| {
            if (!std.math.isFinite(k.value)) return error.InvalidKey;
            for ([2]?Point{ k.left, k.right }) |h| if (h) |p| {
                for (p) |x| if (!std.math.isFinite(x)) return error.InvalidHandle;
            };
            if (i == 0) continue;
            const prev = self.keys[i - 1];
            if (prev.frame >= k.frame) return error.UnorderedKeys;
            if (prev.interpolation == .bezier) {
                const x0: f64 = @floatFromInt(prev.frame);
                const x3: f64 = @floatFromInt(k.frame);
                const x1 = if (prev.right) |p| p[0] else x0 + (x3 - x0) / 3;
                const x2 = if (k.left) |p| p[0] else x3 - (x3 - x0) / 3;
                if (x1 < x0 or x2 > x3 or x1 > x2) return error.InvalidHandle;
            }
        }
    }

    pub fn sample(self: Curve, frame: i32) !f64 {
        try self.validate();
        if (self.keys.len == 0) return self.value;
        const first = self.keys[0];
        const last = self.keys[self.keys.len - 1];
        if (self.keys.len == 1) return first.value;
        var time: i64 = frame;
        if (time < first.frame or time > last.frame) switch (self.extrapolation) {
            .hold => return if (time < first.frame) first.value else last.value,
            .linear => {},
            .cycle => time = first.frame + @mod(time - first.frame, @as(i64, last.frame) - first.frame),
        };
        var i: usize = 1;
        while (i + 1 < self.keys.len and self.keys[i].frame < time) i += 1;
        const a = self.keys[i - 1];
        const b = self.keys[i];
        if (time == b.frame) return b.value;
        if (time == a.frame) return a.value;
        const x: f64 = @floatFromInt(time);
        const start: f64 = @floatFromInt(a.frame);
        const end: f64 = @floatFromInt(b.frame);
        const t = (x - start) / (end - start);
        if (t < 0 or t > 1 or a.interpolation == .linear) return (1 - t) * a.value + t * b.value;
        if (a.interpolation == .constant) return a.value;
        const p = a.right orelse Point{ start + (end - start) / 3, a.value };
        const q = b.left orelse Point{ end - (end - start) / 3, b.value };
        // Time is itself a cubic. Bisection is well-defined for the monotone
        // handles accepted above, even at zero derivative endpoints.
        var lo: f64 = 0;
        var hi: f64 = 1;
        for (0..48) |_| {
            const mid = (lo + hi) * 0.5;
            if (cubic(start, p[0], q[0], end, mid) < x) lo = mid else hi = mid;
        }
        return cubic(a.value, p[1], q[1], b.value, (lo + hi) * 0.5);
    }
};
fn cubic(a: f64, b: f64, c: f64, d: f64, t: f64) f64 {
    const s = 1 - t;
    return s * s * s * a + 3 * s * s * t * b + 3 * s * t * t * c + t * t * t * d;
}

pub const Shape = struct {
    name: []const u8,
    vertices: []const Vec,
    relative_to: ?[]const u8 = null,
    weights: ?[]const f64 = null,
    strength: Curve = .{},
};

pub fn morph(a: Allocator, m: mesh.Mesh, shapes: []const Shape, frame: i32) !mesh.Mesh {
    if (shapes.len == 0) return m;
    const out = try a.dupe(Vec, m.vertices);
    var refs: std.StringHashMapUnmanaged([]const Vec) = .empty;
    for (shapes) |shape| {
        if (shape.name.len == 0 or refs.contains(shape.name)) return error.InvalidShapeName;
        if (shape.vertices.len != out.len or (shape.weights != null and shape.weights.?.len != out.len)) return error.InvalidShapeCount;
        const base = if (shape.relative_to) |name| refs.get(name) orelse return error.MissingShape else m.vertices;
        const f = try shape.strength.sample(frame);
        for (out, base, shape.vertices, 0..) |*v, orig, dest, i| {
            const weight = if (shape.weights) |weights| weights[i] else 1;
            if (!(weight >= 0 and weight <= 1)) return error.InvalidWeight;
            for (0..3) |j| v[j] += (dest[j] - orig[j]) * f * weight;
        }
        try refs.put(a, shape.name, shape.vertices);
    }
    var result = m;
    result.vertices = out;
    return mesh.validate(a, result);
}

pub const Driver = struct {
    channel: enum { location, rotation, scale },
    axis: u2,
    curve: Curve,
    mode: enum { replace, add, multiply } = .replace,
    pub fn apply(self: Driver, t: *@import("transform.zig").Transform, frame: i32) !void {
        if (self.axis > 2 or t.matrix != null or (self.channel == .rotation and t.quaternion != null)) return error.InvalidChannel;
        const v = try self.curve.sample(frame);
        const vec = switch (self.channel) {
            .location => &t.location,
            .rotation => &t.rotation,
            .scale => &t.scale,
        };
        const component = &vec[self.axis];
        component.* = switch (self.mode) {
            .add => component.* + v,
            .multiply => component.* * v,
            .replace => v,
        };
    }
};

test "Bezier time mapping, hold, cycle and extrapolation" {
    var curve = Curve{ .keys = &.{ .{ .frame = 0, .value = 0, .interpolation = .bezier, .right = .{ 0, 0 } }, .{ .frame = 8, .value = 1, .left = .{ 0, 1 } } } };
    try std.testing.expectApproxEqAbs(0.5, try curve.sample(1), 1e-12);
    try std.testing.expectEqual(1.0, try curve.sample(20));
    curve.extrapolation = .cycle;
    try std.testing.expectApproxEqAbs(0.5, try curve.sample(-7), 1e-12);
    curve.extrapolation = .linear;
    try std.testing.expectEqual(1.5, try curve.sample(12));
}

test "relative weighted shape and topology invariant" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = try mesh.init(a, &.{.{ 0, 0, 0 }}, &.{});
    const result = try morph(a, m, &.{ .{ .name = "x", .vertices = &.{.{ 1, 0, 0 }}, .strength = .{ .value = 1 } }, .{ .name = "y", .relative_to = "x", .vertices = &.{.{ 1, 2, 0 }}, .weights = &.{0.25}, .strength = .{ .value = 1 } } }, 1);
    try std.testing.expectEqual(Vec{ 1, 0.5, 0 }, result.vertices[0]);
    try std.testing.expectError(error.InvalidShapeCount, morph(a, m, &.{.{ .name = "bad", .vertices = &.{} }}, 1));
}
