//! Topologically ordered, full-frame RGB graph. Byte I/O is always sRGB.
const std = @import("std");
const Name = []const u8;
const RGB = [3]f32;
const Space = enum { linear, srgb };
const Mode = enum { normal, multiply, screen, add, subtract, overlay, difference, darken, lighten };
const Effect = union(enum) {
    blur: struct { radius: u8 = 3 },
    sharpen: struct { radius: u8 = 1, amount: f32 = 1 },
    glare: struct { radius: u8 = 6, threshold: f32 = 0.7, amount: f32 = 1 },
    color_balance: struct { lift: RGB = @splat(0), gamma: RGB = @splat(1), gain: RGB = @splat(1) },
    levels: struct { black: f32 = 0, white: f32 = 1, gamma: f32 = 1 },
    hsv: struct { hue: f32 = 0, saturation: f32 = 1, value: f32 = 1 },
    exposure: struct { stops: f32 },
    gamma: struct { gamma: f32 },
    invert: struct {},
    mix: struct { other: Name, mode: Mode = .normal, factor: f32 = 0.5 },
    vignette: struct { strength: f32 = 0.7, start: f32 = 0.35 },
};
const Node = struct { id: Name, input: Name = "source", effect: Effect };
pub const Options = struct { nodes: []const Node, output: ?Name = null, color_space: Space = .linear };
const max_nodes = 64;

fn range(x: f32, lo: f32, hi: f32) !void {
    if (!(x >= lo and x <= hi)) return error.InvalidCompositorParameter;
}

fn validate(e: Effect) !void {
    switch (e) {
        .color_balance => |b| for (0..3) |i| {
            try range(b.lift[i], -1, 1);
            try range(b.gamma[i], 0.1, 10);
            try range(b.gain[i], 0, 8);
        },
        .levels => |l| {
            try range(l.black, 0, 1);
            try range(l.white, 0, 1);
            if (l.black >= l.white) return error.InvalidCompositorParameter;
            try range(l.gamma, 0.1, 10);
        },
        .hsv => |h| {
            try range(h.hue, -360, 360);
            try range(h.saturation, 0, 8);
            try range(h.value, 0, 8);
        },
        .gamma => |g| try range(g.gamma, 0.1, 10),
        .exposure => |x| try range(x.stops, -16, 16),
        .mix => |m| try range(m.factor, 0, 1),
        .vignette => |v| {
            try range(v.strength, 0, 1);
            try range(v.start, 0, 0.99);
        },
        .glare => |g| {
            try range(g.threshold, 0, 1);
            try range(g.amount, 0, 8);
        },
        .sharpen => |s| try range(s.amount, 0, 8),
        else => {},
    }
}

fn lookup(nodes: []const Node, name: Name) ?usize {
    if (std.mem.eql(u8, name, "source")) return 0;
    for (nodes, 1..) |n, i| if (std.mem.eql(u8, name, n.id)) return i;
    return null;
}

fn clip(v: f32) f32 {
    return @min(1, @max(0, v));
}
fn number(x: usize) f32 {
    return @floatFromInt(x);
}
fn pow(x: f32, y: f32) f32 {
    return std.math.pow(f32, x, y);
}
fn decode(b: u8, space: Space) f32 {
    const x = number(b) / 255;
    if (space == .srgb) return x;
    return if (x <= 0.04045) x / 12.92 else pow((x + 0.055) / 1.055, 2.4);
}
fn encode(x: f32, space: Space) u8 {
    const s = if (space == .srgb) x else if (x <= 0.0031308) 12.92 * x else 1.055 * pow(x, 1.0 / 2.4) - 0.055;
    return @intFromFloat(@round(255 * clip(s)));
}
fn blend(a: f32, b: f32, mode: Mode) f32 {
    return switch (mode) {
        .normal => b,
        .multiply => a * b,
        .screen => 1 - (1 - a) * (1 - b),
        .add => a + b,
        .subtract => a - b,
        .overlay => if (a < 0.5) 2 * a * b else 1 - 2 * (1 - a) * (1 - b),
        .difference => @abs(a - b),
        .darken => @min(a, b),
        .lighten => @max(a, b),
    };
}
fn hsv(p: RGB, hue: f32, saturation: f32, value: f32) RGB {
    const hi = @max(p[0], p[1], p[2]);
    const delta = hi - @min(p[0], p[1], p[2]);
    const v = clip(hi * value);
    if (delta == 0) return @splat(v);
    const h = if (hi == p[0]) (p[1] - p[2]) / delta else if (hi == p[1]) 2 + (p[2] - p[0]) / delta else 4 + (p[0] - p[1]) / delta;
    const s = clip(saturation * delta / hi);
    var result: RGB = undefined;
    for (&result, [_]f32{ 0, 4, 2 }) |*x, offset| {
        const k = @mod(h + hue / 60 + offset, 6);
        x.* = v * (1 - s * clip(@min(k - 1, 5 - k)));
    }
    return result;
}

// Two normalized Gaussian passes, extending the edge texel beyond each border.
fn gaussian(src: []const RGB, tmp: []RGB, dst: []RGB, w: usize, radius: usize, effect: Effect) void {
    var kernel: [65]f32 = undefined;
    const weights = kernel[0 .. 2 * radius + 1];
    var sum: f32 = 0;
    for (weights, 0..) |*weight, j| {
        const x = (number(j) - number(radius)) / number(radius);
        weight.* = @exp(-2 * x * x);
        sum += weight.*;
    }
    for (weights) |*weight| weight.* /= sum;
    for (src, 0..) |p, i| {
        dst[i] = p;
        if (effect == .glare) {
            const lum = 0.2126 * p[0] + 0.7152 * p[1] + 0.0722 * p[2];
            const gain = if (lum > effect.glare.threshold) 1 - effect.glare.threshold / lum else 0;
            for (&dst[i]) |*c| c.* *= gain;
        }
    }
    for ([_]usize{ 1, w }, [_]usize{ w, src.len / w }, [_][]RGB{ dst, tmp }, [_][]RGB{ tmp, dst }) |stride, size, from, to| {
        for (to, 0..) |*out, i| {
            const pos = (i / stride) % size;
            out.* = @splat(0);
            for (weights, 0..) |weight, j| {
                const tap = @min(size - 1, (pos + j) -| radius);
                const sample = from[i - pos * stride + tap * stride];
                for (out, sample) |*c, x| c.* += x * weight;
            }
        }
    }
}

fn process(src: []const RGB, other: []const RGB, dst: []RGB, tmp: []RGB, w: usize, radius: usize, e: Effect) void {
    if (radius != 0) gaussian(src, tmp, dst, w, radius, e);
    for (src, dst, 0..) |p, *out, i| {
        if (e == .hsv) {
            out.* = hsv(p, e.hsv.hue, e.hsv.saturation, e.hsv.value);
            continue;
        }
        var shade: f32 = 1;
        if (e == .vignette) {
            const x = (2 * number(i % w) + 1) / number(w) - 1;
            const y = (2 * number(i / w) + 1) / number(src.len / w) - 1;
            const t = clip((@sqrt((x * x + y * y) / 2) - e.vignette.start) / (1 - e.vignette.start));
            shade -= e.vignette.strength * t * t * (3 - 2 * t);
        }
        for (p, out, 0..) |x, *c, k| c.* = clip(switch (e) {
            .blur => c.*,
            .sharpen => |s| x + s.amount * (x - c.*),
            .glare => |g| x + g.amount * c.*,
            .gamma => |g| pow(x, 1 / g.gamma),
            .exposure => |exp| x * @exp2(exp.stops),
            .color_balance => |b| pow(clip(x + b.lift[k]), 1 / b.gamma[k]) * b.gain[k],
            .levels => |l| pow(clip((x - l.black) / (l.white - l.black)), 1 / l.gamma),
            .mix => |m| x + m.factor * (blend(x, other[i][k], m.mode) - x),
            .vignette => x * shade,
            .invert => 1 - x,
            .hsv => unreachable,
        });
    }
}

/// Caller owns the returned raster. Validate the entire graph before allocating.
pub fn apply(a: std.mem.Allocator, pixels: []const [3]u8, width: u32, height: u32, o: Options) ![][3]u8 {
    if (width == 0 or height == 0 or width > 4096 or height > 4096 or pixels.len != width * height) return error.InvalidResolution;
    if (o.nodes.len > max_nodes) return error.CompositorTooComplex;
    const Step = struct { input: usize, other: usize, radius: usize };
    var steps: [max_nodes]Step = undefined;
    var cost: usize = 0;
    var scratch = false;
    for (o.nodes, 0..) |n, i| {
        const prior = o.nodes[0..i];
        if (n.id.len == 0 or n.id.len > 64 or lookup(prior, n.id) != null) return error.InvalidCompositorId;
        const input = lookup(prior, n.input) orelse return error.InvalidCompositorReference;
        const other = if (n.effect == .mix) lookup(prior, n.effect.mix.other) orelse return error.InvalidCompositorReference else input;
        try validate(n.effect);
        const radius: usize = switch (n.effect) {
            inline .blur, .sharpen, .glare => |f| f.radius,
            else => 0,
        };
        if (radius > 32 or (radius == 0 and (n.effect == .blur or n.effect == .sharpen or n.effect == .glare))) return error.InvalidCompositorParameter;
        scratch = scratch or radius != 0;
        cost += if (radius == 0) 1 else 4 * radius + 4;
        steps[i] = .{ .input = input, .other = other, .radius = radius };
    }
    const output = if (o.output) |id| lookup(o.nodes, id) orelse return error.InvalidCompositorReference else o.nodes.len;
    if (output == 0) return a.dupe([3]u8, pixels);
    const count = pixels.len;
    const frames = o.nodes.len + 1 + @as(usize, @intFromBool(scratch));
    if (cost > 256_000_000 / count or frames > 32_000_000 / count) return error.CompositorTooComplex;
    const result = try a.alloc([3]u8, count);
    errdefer a.free(result);
    const storage = try a.alloc(RGB, frames * count);
    defer a.free(storage);
    var images: [max_nodes + 1][]RGB = undefined;
    for (images[0 .. o.nodes.len + 1], 0..) |*image, i| image.* = storage[i * count ..][0..count];
    for (pixels, images[0]) |p, *q| for (p, q) |b, *x| {
        x.* = decode(b, o.color_space);
    };
    for (o.nodes, steps[0..o.nodes.len], 1..) |node, step, i| {
        process(images[step.input], images[step.other], images[i], storage[(o.nodes.len + 1) * count ..], width, step.radius, node.effect);
    }
    for (images[output], result) |p, *q| for (p, q) |x, *b| {
        b.* = encode(x, o.color_space);
    };
    return result;
}

test "named branches and transfer functions" {
    const a = std.testing.allocator;
    const nodes = [_]Node{
        .{ .id = "green", .effect = .{ .hsv = .{ .hue = 120 } } },
        .{ .id = "yellow", .effect = .{ .mix = .{ .other = "green" } } },
        .{ .id = "negative", .input = "yellow", .effect = .{ .invert = .{} } },
    };
    const red = [_][3]u8{.{ 255, 0, 0 }};
    const linear = try apply(a, &red, 1, 1, .{ .nodes = &nodes, .output = "yellow" });
    defer a.free(linear);
    try std.testing.expectEqual([3]u8{ 188, 188, 0 }, linear[0]);
    const srgb = try apply(a, &red, 1, 1, .{ .nodes = &nodes, .color_space = .srgb });
    defer a.free(srgb);
    try std.testing.expectEqual([3]u8{ 128, 128, 255 }, srgb[0]);
}

test "Gaussian, unsharp mask, glare and vignette" {
    const a = std.testing.allocator;
    const line = [_][3]u8{ @splat(40), @splat(200), @splat(40) };
    for ([_]Effect{ .{ .blur = .{ .radius = 1 } }, .{ .sharpen = .{} }, .{ .glare = .{ .radius = 1, .threshold = 0.5 } }, .{ .vignette = .{} } }) |e| {
        const out = try apply(a, &line, 3, 1, .{ .nodes = &.{.{ .id = "n", .effect = e }}, .color_space = .srgb });
        defer a.free(out);
        try std.testing.expectEqual(out[0], out[2]);
        try std.testing.expect(switch (e) {
            .blur => out[0][0] > 40 and out[1][0] < 200,
            .sharpen => out[0][0] < 40 and out[1][0] > 200,
            .glare => out[0][0] > 40 and out[1][0] > 200,
            .vignette => out[0][0] < 40 and out[1][0] == 200,
            else => unreachable,
        });
    }
}

test "invalid graph, dimensions and limits" {
    const a = std.testing.allocator;
    const p = [_][3]u8{@splat(0)};
    const n: Node = .{ .id = "a", .effect = .{ .invert = .{} } };
    try std.testing.expectError(error.InvalidResolution, apply(a, &p, 2, 1, .{ .nodes = &.{n} }));
    try std.testing.expectError(error.InvalidCompositorId, apply(a, &p, 1, 1, .{ .nodes = &.{ n, n } }));
    try std.testing.expectError(error.InvalidCompositorReference, apply(a, &p, 1, 1, .{ .nodes = &.{n}, .output = "missing" }));
    try std.testing.expectError(error.InvalidCompositorReference, apply(a, &p, 1, 1, .{ .nodes = &.{ .{ .id = "b", .effect = .{ .mix = .{ .other = "a" } } }, n } }));
    const many: [65]Node = @splat(n);
    try std.testing.expectError(error.CompositorTooComplex, apply(a, &p, 1, 1, .{ .nodes = &many }));
    for ([_]Effect{ .{ .levels = .{ .black = 1 } }, .{ .gamma = .{ .gamma = 0 } }, .{ .blur = .{ .radius = 33 } }, .{ .exposure = .{ .stops = std.math.nan(f32) } } }) |e| {
        try std.testing.expectError(error.InvalidCompositorParameter, apply(a, &p, 1, 1, .{ .nodes = &.{.{ .id = "a", .effect = e }} }));
    }
}

test "reject excessive Gaussian work before allocation" {
    const a = std.testing.allocator;
    const p = try a.alloc([3]u8, 2048 * 1024);
    defer a.free(p);
    try std.testing.expectError(error.CompositorTooComplex, apply(a, p, 2048, 1024, .{ .nodes = &.{.{ .id = "wide", .effect = .{ .blur = .{ .radius = 32 } } }} }));
}

test "levels, gamma and exposure preserve float intermediates" {
    const a = std.testing.allocator;
    const out = try apply(a, &.{.{ 0, 64, 255 }}, 1, 1, .{ .color_space = .srgb, .nodes = &.{
        .{ .id = "level", .effect = .{ .levels = .{ .white = 0.5 } } },
        .{ .id = "power", .input = "level", .effect = .{ .gamma = .{ .gamma = 2 } } },
        .{ .id = "dark", .input = "power", .effect = .{ .exposure = .{ .stops = -1 } } },
    } });
    defer a.free(out);
    try std.testing.expectEqual([3]u8{ 0, 90, 128 }, out[0]);
}
