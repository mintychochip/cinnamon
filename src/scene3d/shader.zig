//! Ordered linear-RGB/vector graph. Validate before evaluating; no allocations per hit.
const std = @import("std");
const bvh = @import("pt_bvh.zig");
const V = bvh.V;
const splat = bvh.scale;
const max_nodes = 64;
const Stop = struct { at: f64, color: [3]f64 };
pub const Node = struct {
    file: ?[]const u8 = null,
    resolved: ?@import("texture.zig").Image = null,
    op: enum { position, normal, uv, base, scalar, color, add, subtract, multiply, sin, x, y, z, noise, checker, image, mix, ramp },
    inputs: []const u16 = &.{},
    value: f64 = 0,
    color: [3]f64 = .{ 0, 0, 0 },
    scale: f64 = 1,
    stops: []const Stop = &.{},
};

fn bounded(v: V) V {
    return @min(splat(1e12), @max(splat(-1e12), v));
}
fn mix(a: V, b: V, t: f64) V {
    return a + (b - a) * splat(std.math.clamp(t, 0, 1));
}
fn ramp(stops: []const Stop, x: f64) V {
    var prev = stops[0];
    if (x <= prev.at) return prev.color;
    for (stops[1..]) |s| {
        if (x < s.at) return mix(prev.color, s.color, (x - prev.at) / (s.at - prev.at));
        prev = s;
    }
    return prev.color;
}
fn cell(x: f64) u64 {
    return @bitCast(@as(i64, @intFromFloat(@floor(x))));
}
// Smooth trilinear value noise, independent of the path sampling RNG.
fn noise(p: V) f64 {
    const f = p - @floor(p);
    const t = f * f * (splat(3) - splat(2) * f);
    var total: f64 = 0;
    for (0..8) |i| {
        var h: u64 = 0;
        var weight: f64 = 1;
        inline for (0..3) |axis| {
            const high = i & (1 << axis) != 0;
            weight *= if (high) t[axis] else 1 - t[axis];
            h = (h ^ (cell(p[axis]) +% @intFromBool(high))) *% 0x9e3779b97f4a7c15;
            h ^= h >> 32;
        }
        total += weight * @as(f64, @floatFromInt(h >> 11)) * 0x1p-53;
    }
    return total;
}

pub const Params = struct { color: V, metallic: f64, roughness: f64, emission: f64 };
pub const Graph = struct {
    nodes: []const Node,
    base_color: ?u16 = null,
    metallic: ?u16 = null,
    roughness: ?u16 = null,
    emission: ?u16 = null,

    pub fn validate(g: Graph) !void {
        if (g.nodes.len == 0 or g.nodes.len > max_nodes) return error.InvalidShader;
        var connected = false;
        for ([_]?u16{ g.base_color, g.metallic, g.roughness, g.emission }) |output| {
            if (output) |id| {
                if (id >= g.nodes.len) return error.InvalidShader;
                connected = true;
            }
        }
        if (!connected) return error.InvalidShader;
        for (g.nodes, 0..) |n, i| {
            const arity: usize = switch (n.op) {
                .position, .normal, .uv, .base, .scalar, .color => 0,
                .sin, .x, .y, .z, .noise, .checker, .ramp, .image => 1,
                .add, .subtract, .multiply => 2,
                .mix => 3,
            };
            if (n.inputs.len != arity) return error.InvalidShader;
            if (n.op == .image) {
                const img = n.resolved orelse return error.MissingTexture;
                if (img.width == 0 or img.height == 0 or img.width > 4096 or img.height > 4096 or img.rgb.len != img.width * img.height) return error.InvalidTexture;
            } else if (n.file != null or n.resolved != null) return error.InvalidShader;
            for (n.inputs) |id| if (id >= i) return error.InvalidShader;
            for (n.color ++ .{ n.value, n.scale }) |x| if (!(@abs(x) <= 1e12)) return error.InvalidShader;
            if (n.op == .ramp) {
                if (n.stops.len < 2 or n.stops.len > 16) return error.InvalidShader;
                var prev: f64 = -1;
                for (n.stops) |s| {
                    if (!(s.at >= 0 and s.at <= 1 and s.at > prev)) return error.InvalidShader;
                    for (s.color) |x| if (!(x >= 0 and x <= 1)) return error.InvalidShader;
                    prev = s.at;
                }
            } else if (n.stops.len != 0) return error.InvalidShader;
        }
    }

    pub fn evaluate(g: Graph, base: Params, position: V, normal: V, uv: V, budget: *usize) !Params {
        var values: [max_nodes]V = undefined;
        for (g.nodes, 0..) |n, i| {
            const cost: usize = switch (n.op) {
                .image => 16,
                .noise => 8,
                .ramp => n.stops.len,
                else => 1,
            };
            if (budget.* < cost) return error.RenderTooComplex;
            budget.* -= cost;
            const a = if (n.inputs.len > 0) values[n.inputs[0]] else splat(0);
            const b = if (n.inputs.len > 1) values[n.inputs[1]] else splat(0);
            values[i] = bounded(switch (n.op) {
                .position => position,
                .normal => normal,
                .uv => uv,
                .base => base.color,
                .scalar => splat(n.value),
                .color => n.color,
                .x => splat(a[0]),
                .y => splat(a[1]),
                .z => splat(a[2]),
                .sin => @sin(a),
                .add => a + b,
                .subtract => a - b,
                .multiply => a * b,
                .mix => mix(a, b, values[n.inputs[2]][0]),
                .ramp => ramp(n.stops, a[0]),
                .noise => splat(noise(bounded(a * splat(n.scale)))),
                .image => n.resolved.?.sample(bounded(a * splat(n.scale))),
                .checker => blk: {
                    const p = bounded(a * splat(n.scale));
                    break :blk splat(@floatFromInt((cell(p[0]) ^ cell(p[1]) ^ cell(p[2])) & 1));
                },
            });
        }
        var result = base;
        if (g.base_color) |i| result.color = @max(splat(0), @min(splat(1), values[i]));
        if (g.metallic) |i| result.metallic = std.math.clamp(values[i][0], 0, 1);
        if (g.roughness) |i| result.roughness = std.math.clamp(values[i][0], 0, 1);
        if (g.emission) |i| result.emission = std.math.clamp(values[i][0], 0, 1000);
        return result;
    }
};

test "shader links, stops, bounded work and channel outputs" {
    var g: Graph = .{ .nodes = &.{.{ .op = .sin, .inputs = &.{0} }}, .base_color = 0 };
    try std.testing.expectError(error.InvalidShader, g.validate());
    g.nodes = &.{ .{ .op = .position }, .{ .op = .ramp, .inputs = &.{0} } };
    try std.testing.expectError(error.InvalidShader, g.validate());
    g = .{ .nodes = &.{
        .{ .op = .position },                                                                                                       .{ .op = .noise, .inputs = &.{0} }, .{ .op = .checker, .inputs = &.{0} },
        .{ .op = .ramp, .inputs = &.{0}, .stops = &.{ .{ .at = 0, .color = .{ 1, 0, 0 } }, .{ .at = 1, .color = .{ 0, 1, 0 } } } },
    }, .base_color = 3, .metallic = 2, .roughness = 1 };
    try g.validate();
    const p: V = .{ 0.25, -0.1, 0 };
    const base: Params = .{ .color = splat(1), .roughness = 0, .metallic = 0, .emission = 2 };
    var budget: usize = 12;
    const s = try g.evaluate(base, p, splat(0), splat(0), &budget);
    try std.testing.expectEqual(V{ 0.75, 0.25, 0 }, s.color);
    try std.testing.expect(s.metallic == 1 and s.emission == 2 and s.roughness > 0 and s.roughness < 1);
    try std.testing.expectError(error.RenderTooComplex, g.evaluate(base, p, splat(0), splat(0), &budget));
}
