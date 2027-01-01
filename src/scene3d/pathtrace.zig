//! CPU path tracer: explicit sun visibility and Monte Carlo indirect light.
const std = @import("std");
const mesh = @import("mesh.zig");
const render = @import("render.zig");
const bvh = @import("pt_bvh.zig");
const shading = @import("shader.zig");
const V = bvh.V;
const scale = bvh.scale;
const dot = bvh.dot;
const Color = [3]u8;
const Allocator = std.mem.Allocator;

pub const Material = struct {
    roughness: f64 = 0.5,
    metallic: f64 = 0,
    specular: f64 = 0.04,
    emission: f64 = 0,
    shader: ?shading.Graph = null,

    pub fn validate(self: Material) !void {
        if (self.shader) |g| try g.validate();
        for ([_]f64{ self.roughness, self.metallic, self.specular }) |x| if (!(x >= 0 and x <= 1)) return error.InvalidMaterial;
        if (!(self.emission >= 0 and self.emission <= 1000)) return error.InvalidMaterial;
    }
};
pub const Instance = struct { mesh: mesh.Mesh, matrix: mesh.Matrix, color: Color, material: Material = .{} };
pub const Options = struct {
    samples: u32 = 8,
    bounces: u32 = 3,
    seed: u64 = 0,
    sun: f64 = 1,
    exposure: f64 = 1,
};
fn num(x: usize) f64 {
    return @floatFromInt(x);
}
fn linear(rgb: Color) V {
    var result: mesh.Vec = undefined;
    for (rgb, &result) |c, *out| {
        const x = num(c) / 255;
        out.* = if (x <= 0.04045) x / 12.92 else std.math.pow(f64, (x + 0.055) / 1.055, 2.4);
    }
    return result;
}
fn srgb(v: V) Color {
    var result: Color = undefined;
    inline for (&result, 0..) |*out, i| {
        const x = std.math.clamp(v[i], 0, 1);
        const y = if (x <= 0.0031308) x * 12.92 else 1.055 * std.math.pow(f64, x, 1.0 / 2.4) - 0.055;
        out.* = @intFromFloat(@round(255 * y));
    }
    return result;
}
const Surface = struct {
    diffuse: V,
    glossy: V,
    emit: V,
    power: f64,
    probability: f64,
    fn init(m: shading.Params, specular: f64) Surface {
        const c = m.color;
        const diffuse = c * scale((1 - m.metallic) * (1 - specular));
        const glossy = c * scale(m.metallic) + scale((1 - m.metallic) * specular);
        const d = @reduce(.Max, diffuse);
        const g = @reduce(.Max, glossy);
        return .{ .diffuse = diffuse, .glossy = glossy, .emit = c * scale(m.emission), .power = 2 / @max(0.0001, m.roughness * m.roughness), .probability = if (g > 0) g / (g + d) else 0 };
    }
};
// Draw a direction from (k+1)/(2*pi) cos^k about the requested axis.
fn sample(axis: V, k: f64, rng: std.Random) V {
    const other: V = if (@abs(axis[2]) < 0.9) .{ 0, 0, 1 } else .{ 1, 0, 0 };
    const u = bvh.unit(bvh.cross(axis, other));
    const v = bvh.cross(axis, u);
    const phi = rng.float(f64) * 2 * std.math.pi;
    const z = if (k == 1) @sqrt(rng.float(f64)) else std.math.pow(f64, rng.float(f64), 1 / (k + 1));
    const radius = @sqrt(1 - z * z);
    return axis * scale(z) + u * scale(radius * @cos(phi)) + v * scale(radius * @sin(phi));
}
const Integrator = struct {
    tree: bvh.Tree,
    surfaces: []const Prepared,
    shader_budget: usize = 256_000_000,
    light: V,
    sky: V,
    ambient: f64,
    options: Options,
    const Prepared = union(enum) {
        fixed: Surface,
        procedural: struct { graph: shading.Graph, base: shading.Params, specular: f64 },
    };

    fn trace(it: *Integrator, ray: bvh.Ray, rng: std.Random) !V {
        var r = ray;
        var radiance = scale(0);
        var weight = scale(1);
        for (0..it.options.bounces + 1) |depth| {
            const hit = try it.tree.trace(r, false) orelse {
                return radiance + weight * it.sky * scale(if (depth == 0) 1 else it.ambient);
            };
            const n = hit.normal;
            const p = r.origin + r.dir * scale(hit.t);
            const s = switch (it.surfaces[hit.index]) {
                .fixed => |s| s,
                .procedural => |proc| Surface.init(try proc.graph.evaluate(proc.base, p, n, hit.uv, &it.shader_budget), proc.specular),
            };
            radiance += weight * s.emit;
            const bias = @max(1e-10, @max(hit.t, @reduce(.Max, @abs(p))) * 1e-13);
            r.origin = p + n * scale(bias);
            const reflection = r.dir - n * scale(2 * dot(n, r.dir));
            const cosine = dot(n, it.light);
            if (it.options.sun > 0 and cosine > 0 and try it.tree.trace(.{ .origin = r.origin, .dir = it.light }, true) == null) {
                // Normalized Phong plus Lambert; sun irradiance is pi * sun.
                const alignment = std.math.clamp(dot(reflection, it.light), 0, 1);
                const lobe = (s.power + 2) * 0.5 * std.math.pow(f64, alignment, s.power);
                radiance += weight * (s.diffuse + s.glossy * scale(lobe)) * scale(cosine * it.options.sun);
            }
            if (depth == it.options.bounces) break;
            // Sample one BRDF component. Divide by its selection probability
            // and its own directional PDF (the cosine cancels for Lambert).
            if (rng.float(f64) < s.probability) {
                r.dir = sample(reflection, s.power, rng);
                const outgoing = dot(n, r.dir);
                if (outgoing <= 0) break;
                weight *= s.glossy * scale(outgoing * (s.power + 2) / ((s.power + 1) * s.probability));
            } else {
                r.dir = sample(n, 1, rng);
                weight *= s.diffuse / scale(1 - s.probability);
            }
            if (@reduce(.Max, weight) == 0) break;
        }
        return radiance;
    }
};

/// Caller owns the row-major RGB buffer.
pub fn pixels(a: Allocator, instances: []const Instance, camera: render.Options, o: Options) ![]Color {
    if (camera.pass != .beauty) return error.UnsupportedPathtracePass;
    const c = try render.Camera.init(camera);
    if (o.samples == 0 or o.samples > 1024 or o.bounces > 16 or !(o.sun >= 0 and o.sun <= 100 and o.exposure > 0 and o.exposure <= 100)) return error.InvalidOptions;
    const count = camera.width * camera.height;
    if (instances.len > 65536 or @as(u64, count) * o.samples * (o.bounces + 1) > 128_000_000) return error.RenderTooComplex;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const temp = arena.allocator();
    const tree = try bvh.Tree.init(temp, instances);
    const surfaces = try temp.alloc(Integrator.Prepared, instances.len);
    for (instances, surfaces) |inst, *s| {
        const m = inst.material;
        const base: shading.Params = .{ .color = linear(inst.color), .roughness = m.roughness, .metallic = m.metallic, .emission = m.emission };
        s.* = if (m.shader) |graph| .{ .procedural = .{ .graph = graph, .base = base, .specular = m.specular } } else .{ .fixed = Surface.init(base, m.specular) };
    }
    var it: Integrator = .{ .tree = tree, .surfaces = surfaces, .light = c.light, .sky = linear(camera.background), .ambient = camera.ambient, .options = o };
    const result = try a.alloc(Color, count);
    errdefer a.free(result);
    var prng = std.Random.DefaultPrng.init(o.seed);
    const rng = prng.random();
    const perspective = camera.projection == .perspective;
    for (result, 0..) |*pixel, i| {
        var sum = scale(0);
        for (0..o.samples) |_| {
            const x = (num(i % camera.width) + rng.float(f64) - num(camera.width) * 0.5) / c.scale;
            const y = (num(camera.height) * 0.5 - num(i / camera.width) - rng.float(f64)) / c.scale;
            const offset = @as(V, c.right) * scale(x) + @as(V, c.up) * scale(y);
            const ray: bvh.Ray = if (perspective) .{ .origin = camera.eye, .dir = bvh.unit(@as(V, c.forward) + offset) } else .{ .origin = @as(V, camera.eye) + offset, .dir = c.forward };
            sum += try it.trace(ray, rng);
        }
        pixel.* = srgb(sum * scale(o.exposure / num(o.samples)));
    }
    return result;
}
pub fn png(a: Allocator, instances: []const Instance, camera: render.Options, o: Options) ![]const u8 {
    const image = try pixels(a, instances, camera, o);
    defer a.free(image);
    return render.encodeRgb(a, camera.width, camera.height, image);
}

const quad: Instance = .{
    .mesh = .{ .vertices = &.{ .{ -1, -1, 0 }, .{ 1, -1, 0 }, .{ 1, 1, 0 }, .{ -1, 1, 0 } }, .faces = &.{&.{ 0, 1, 2, 3 }} },
    .matrix = .{ .{ 1, 0, 0, 0 }, .{ 0, 1, 0, 0 }, .{ 0, 0, 1, 0 }, .{ 0, 0, 0, 1 } },
    .color = .{ 255, 255, 255 },
    .material = .{ .specular = 0 },
};
const camera_test: render.Options = .{ .width = 1, .height = 1, .ortho_scale = 0.1, .eye = .{ 0, 0, 1 }, .up = .{ 0, 1, 0 }, .light = .{ 1, 0, 1 } };
fn center(scene: []const Instance, o: Options) !Color {
    const image = try pixels(std.testing.allocator, scene, camera_test, o);
    defer std.testing.allocator.free(image);
    return image[0];
}
test "sun visibility through BVH: off-axis transformed blocker shadows diffuse floor" {
    var blocker = quad;
    blocker.matrix[0] = .{ 0.2, 0, 0, 0.5 };
    blocker.matrix[2][3] = 0.5;
    const direct: Options = .{ .bounces = 0 };
    try std.testing.expect((try center(&.{quad}, direct))[0] > 200);
    try std.testing.expectEqual(Color{ 0, 0, 0 }, try center(&.{ blocker, quad, quad, quad }, direct));
}
test "indirect red emitter behind eye needs a bounce; glossy roughness changes reflection" {
    var lamp = quad;
    lamp.matrix[2][3] = 2;
    lamp.color = .{ 255, 0, 0 };
    lamp.material.emission = 1;
    var mirror = quad;
    mirror.material = .{ .metallic = 1, .roughness = 0 };
    var o: Options = .{ .sun = 0, .samples = 128, .bounces = 0 };
    try std.testing.expectEqual(Color{ 0, 0, 0 }, try center(&.{ mirror, lamp }, o));
    o.bounces = 1;
    const bright = try center(&.{ mirror, lamp }, o);
    try std.testing.expect(bright[0] > 250 and bright[1] == 0);
    mirror.material.roughness = 1;
    const rough = try center(&.{ mirror, lamp }, o);
    try std.testing.expect(rough[0] < bright[0] and rough[0] > 0);
    const diffuse = try center(&.{ quad, lamp }, o);
    try std.testing.expect(diffuse[0] > diffuse[1]);
}
test "second reflection returns light to emitting floor" {
    var floor = quad;
    floor.material = .{ .metallic = 1, .roughness = 0, .emission = 0.2 };
    var ceiling = floor;
    ceiling.material.emission = 0;
    ceiling.matrix[2][3] = 2;
    const once = try center(&.{ floor, ceiling }, .{ .sun = 0, .bounces = 1 });
    const twice = try center(&.{ floor, ceiling }, .{ .sun = 0, .bounces = 2 });
    try std.testing.expectEqual(srgb(scale(0.2)), once);
    try std.testing.expectEqual(srgb(scale(0.4)), twice);
}
test "perspective jitter is repeatable by seed" {
    const a = std.testing.allocator;
    var c = camera_test;
    c.width = 19;
    c.height = 19;
    c.projection = .perspective;
    c.fov = 120;
    const first = try png(a, &.{quad}, c, .{ .samples = 2 });
    defer a.free(first);
    const again = try png(a, &.{quad}, c, .{ .samples = 2 });
    defer a.free(again);
    const changed = try png(a, &.{quad}, c, .{ .samples = 2, .seed = 9 });
    defer a.free(changed);
    try std.testing.expectEqualStrings("\x89PNG\r\n\x1a\n", first[0..8]);
    try std.testing.expectEqualSlices(u8, first, again);
    try std.testing.expect(!std.mem.eql(u8, first, changed));
}
test "reject malformed inputs before tracing" {
    try std.testing.expectError(error.InvalidOptions, center(&.{}, .{ .samples = 0 }));
    try std.testing.expectError(error.InvalidOptions, center(&.{}, .{ .bounces = 17 }));
    try std.testing.expectError(error.RenderTooComplex, pixels(std.testing.allocator, &.{}, .{}, .{ .samples = 1024 }));
    var bad = quad;
    bad.material.roughness = std.math.nan(f64);
    try std.testing.expectError(error.InvalidMaterial, center(&.{bad}, .{}));
    bad = quad;
    bad.mesh.faces = &.{&.{ 0, 1, 4 }};
    try std.testing.expectError(error.InvalidFace, center(&.{bad}, .{}));
}

test "per-hit UVs across a triangulated quad drive emission on primary and reflected rays" {
    var panel = quad;
    panel.mesh.uvs = &.{ .{ 0, 0 }, .{ 1, 0 }, .{ 1, 1 }, .{ 0, 1 } };
    panel.material.shader = .{ .nodes = &.{ .{ .op = .uv }, .{ .op = .scalar, .value = 1 } }, .base_color = 0, .emission = 1 };
    const direct: Options = .{ .sun = 0, .bounces = 0 };
    const rgb = try center(&.{panel}, direct);
    try std.testing.expect(rgb[0] > 180 and rgb[0] < 195 and rgb[1] > 180 and rgb[1] < 195 and rgb[2] == 0);
    panel.matrix[2][3] = 2;
    var mirror = quad;
    mirror.material = .{ .metallic = 1, .roughness = 0 };
    const reflected = try center(&.{ mirror, panel }, .{ .sun = 0, .bounces = 1 });
    try std.testing.expect(reflected[0] > 170 and reflected[1] > 170 and reflected[2] == 0);
    panel.mesh.uvs = &.{};
    try std.testing.expectError(error.InvalidUV, center(&.{panel}, direct));
}
