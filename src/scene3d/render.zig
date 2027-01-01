//! Two-sided flat shading, scanline polygon fill and a shared depth buffer.
const std = @import("std");
const mesh = @import("mesh.zig");
const Vec = mesh.Vec;
const Color = [3]u8;
const Allocator = std.mem.Allocator;

pub const Instance = struct { mesh: mesh.Mesh, matrix: mesh.Matrix, color: Color };
pub const Options = struct {
    width: u32 = 512,
    height: u32 = 512,
    pass: enum { beauty, albedo, normal, depth, object_index, mask } = .beauty,
    depth_range: [2]f64 = .{ 0, 100 },
    projection: enum { orthographic, perspective } = .orthographic,
    eye: Vec = .{ 4, -6, 4 },
    target: Vec = .{ 0, 0, 0 },
    up: Vec = .{ 0, 0, 1 },
    /// Vertical extent in world units, or vertical field of view in degrees.
    ortho_scale: f64 = 4,
    fov: f64 = 35,
    /// World direction toward the light.
    light: Vec = .{ -3, -4, 6 },
    ambient: f64 = 0.25,
    background: Color = .{ 245, 246, 250 },
};

fn sub(a: Vec, b: Vec) Vec {
    return .{ a[0] - b[0], a[1] - b[1], a[2] - b[2] };
}
fn dot(a: Vec, b: Vec) f64 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}
fn cross(a: Vec, b: Vec) Vec {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}
fn check(v: Vec) !void {
    for (v) |x| if (!(@abs(x) <= 1e12)) return error.InvalidCoordinate;
}
fn unit(v: Vec) !Vec {
    const len = @sqrt(dot(v, v));
    if (!(len >= 1e-12)) return error.InvalidDirection;
    return .{ v[0] / len, v[1] / len, v[2] / len };
}
fn number(n: usize) f64 {
    return @floatFromInt(n);
}

pub const Camera = struct {
    o: Options,
    forward: Vec,
    right: Vec,
    up: Vec,
    light: Vec,
    scale: f64,

    pub fn init(o: Options) !Camera {
        if (o.width == 0 or o.height == 0 or o.width > 4096 or o.height > 4096) return error.InvalidDimensions;
        if (!(o.fov >= 1 and o.fov <= 179 and o.ortho_scale >= 1e-6 and o.ortho_scale <= 1e12 and o.ambient >= 0 and o.ambient <= 1)) return error.InvalidOptions;
        for ([_]Vec{ o.eye, o.target, o.up, o.light }) |v| try check(v);
        const f = try unit(sub(o.target, o.eye));
        const r = try unit(cross(f, try unit(o.up)));
        const span = if (o.projection == .perspective) 2 * @tan(o.fov * std.math.pi / 360) else o.ortho_scale;
        return .{ .o = o, .forward = f, .right = r, .up = cross(r, f), .light = try unit(o.light), .scale = number(o.height) / span };
    }

    fn view(c: Camera, p: Vec) Vec {
        const d = sub(p, c.o.eye);
        return .{ dot(d, c.right), dot(d, c.up), dot(d, c.forward) };
    }

    // Larger values win in both projections. Reciprocal depth is affine
    // in screen space for a perspective projection of a planar face.
    fn project(c: Camera, v: Vec) Vec {
        const persp = c.o.projection == .perspective;
        const k = if (persp) c.scale / v[2] else c.scale;
        return .{ number(c.o.width) * 0.5 + k * v[0], number(c.o.height) * 0.5 - k * v[1], if (persp) 1 / v[2] else -v[2] };
    }

    fn polygon(c: Camera, world: []const Vec, face: mesh.Face, buffer: []Vec) []Vec {
        const near = 1e-5;
        var prev = c.view(world[face[face.len - 1]]);
        var n: usize = 0;
        for (face) |i| {
            const cur = c.view(world[i]);
            if ((cur[2] >= near) != (prev[2] >= near)) {
                const t = (near - prev[2]) / (cur[2] - prev[2]);
                buffer[n] = c.project(.{ lerp(prev[0], cur[0], t), lerp(prev[1], cur[1], t), near });
                n += 1;
            }
            if (cur[2] >= near) {
                buffer[n] = c.project(cur);
                n += 1;
            }
            prev = cur;
        }
        return buffer[0..n];
    }
};

fn lerp(a: f64, b: f64, t: f64) f64 {
    return a + (b - a) * t;
}
// Half-open intervals at pixel centers. Clamp before converting to integer.
fn boundary(x: f64, limit: usize) usize {
    return @intFromFloat(@ceil(std.math.clamp(x - 0.5, 0, number(limit))));
}
const Hit = struct {
    x: f64,
    z: f64,
    fn less(_: void, a: Hit, b: Hit) bool {
        return a.x < b.x;
    }
};
const Raster = struct {
    width: usize,
    height: usize,
    pixels: []Color,
    depth: []f64,
    hits: []Hit,
    budget: u64 = 256_000_000,

    fn spend(r: *Raster, amount: u64) !void {
        if (amount > r.budget) return error.RenderTooComplex;
        r.budget -= amount;
    }

    fn fill(r: *Raster, points: []const Vec, color: Color) !void {
        if (points.len < 3) return;
        var first = r.height;
        var end: usize = 0;
        for (points) |p| {
            const row = boundary(p[1], r.height);
            first = @min(first, row);
            end = @max(end, row);
        }
        try r.spend((end - first) * points.len);
        for (first..end) |row| {
            const y = number(row) + 0.5;
            var n: usize = 0;
            var prev = points[points.len - 1];
            for (points) |p| {
                if ((prev[1] <= y) != (p[1] <= y)) {
                    const lo, const hi = if (prev[1] < p[1]) .{ prev, p } else .{ p, prev };
                    const t = (y - lo[1]) / (hi[1] - lo[1]);
                    r.hits[n] = .{ .x = lerp(lo[0], hi[0], t), .z = lerp(lo[2], hi[2], t) };
                    n += 1;
                }
                prev = p;
            }
            // Even-odd fill handles concave faces without a triangle fan.
            std.mem.sortUnstable(Hit, r.hits[0..n], {}, Hit.less);
            var i: usize = 0;
            while (i < n) : (i += 2) {
                const l = r.hits[i];
                const h = r.hits[i + 1];
                const start = boundary(l.x, r.width);
                const stop = boundary(h.x, r.width);
                try r.spend(stop - start);
                for (start..stop) |x| {
                    const z = lerp(l.z, h.z, (number(x) + 0.5 - l.x) / (h.x - l.x));
                    const index = row * r.width + x;
                    if (z > r.depth[index]) {
                        r.depth[index] = z;
                        r.pixels[index] = color;
                    }
                }
            }
        }
    }
};

pub fn png(a: Allocator, instances: []const Instance, options: Options) ![]const u8 {
    const image = try pixels(a, instances, options);
    defer a.free(image);
    return encodeRgb(a, options.width, options.height, image);
}

pub fn pixels(a: Allocator, instances: []const Instance, options: Options) ![]Color {
    const camera = try Camera.init(options);
    const near, const far = options.depth_range;
    if (!std.math.isFinite(far) or !(near >= 0 and far > near)) return error.InvalidDepthRange;
    if (instances.len > 65536) return error.RenderTooComplex;
    var verts: usize = 0;
    var corners: usize = 0;
    var max_vertices: usize = 0;
    var max_face: usize = 0;
    for (instances) |inst| {
        const m = inst.mesh;
        if (m.vertices.len > 4_000_000 - verts) return error.RenderTooComplex;
        verts += m.vertices.len;
        max_vertices = @max(max_vertices, m.vertices.len);
        if (!std.mem.eql(f64, &inst.matrix[3], &.{ 0, 0, 0, 1 })) return error.InvalidMatrix;
        for (inst.matrix) |row| for (row) |x| if (!(@abs(x) <= 1e12)) return error.InvalidMatrix;
        for (m.faces) |face| {
            if (face.len < 3) return error.InvalidFace;
            if (face.len > 65536 or face.len > 16_000_000 - corners) return error.RenderTooComplex;
            corners += face.len;
            max_face = @max(max_face, face.len);
        }
    }
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const tmp = arena.allocator();
    const world = try tmp.alloc(Vec, max_vertices);
    const seen = try tmp.alloc(bool, max_vertices);
    @memset(seen, false);
    const clipped = try tmp.alloc(Vec, max_face * 2);
    const count = options.width * options.height;
    const image = try a.alloc(Color, count);
    errdefer a.free(image);
    var raster: Raster = .{ .width = options.width, .height = options.height, .pixels = image, .depth = try tmp.alloc(f64, count), .hits = try tmp.alloc(Hit, clipped.len) };
    @memset(raster.depth, -std.math.inf(f64));
    @memset(raster.pixels, if (options.pass == .beauty) options.background else .{ 0, 0, 0 });
    for (instances, 1..) |inst, object_index| {
        const m = inst.mesh;
        const reflected = @import("transform.zig").reflected(inst.matrix);
        for (m.vertices, 0..) |v, i| {
            try check(v);
            for (inst.matrix[0..3], 0..) |row, j| world[i][j] = dot(row[0..3].*, v) + row[3];
            try check(world[i]);
        }
        for (m.faces) |face| {
            for (face) |i| {
                if (i >= m.vertices.len or seen[i]) return error.InvalidFace;
                seen[i] = true;
            }
            for (face) |i| seen[i] = false;
            var normal = mesh.normal(world, face);
            if (reflected) for (&normal) |*component| {
                component.* = -component.*;
            };
            const diffuse = @min(1, @abs(dot(normal, camera.light)));
            const intensity = lerp(options.ambient, 1, diffuse);
            var color: Color = undefined;
            switch (options.pass) {
                .beauty => for (&color, inst.color) |*out, channel| {
                    out.* = @intFromFloat(@round(number(channel) * intensity));
                },
                .albedo => color = inst.color,
                .depth, .mask => color = @splat(255),
                .normal => for (&color, normal) |*out, x| {
                    out.* = @intFromFloat(@round(127.5 * (std.math.clamp(x, -1, 1) + 1)));
                },
                .object_index => color = .{ @truncate(object_index >> 16), @truncate(object_index >> 8), @truncate(object_index) },
            }
            try raster.fill(camera.polygon(world, face, clipped), color);
        }
    }
    if (options.pass == .depth) {
        for (raster.depth, image) |z, *out| {
            if (!std.math.isFinite(z)) continue;
            const distance = if (options.projection == .orthographic) -z else 1 / z;
            const gray = 255 * std.math.clamp((distance - near) / (far - near), 0, 1);
            out.* = @splat(@intFromFloat(@round(gray)));
        }
    }
    return image;
}

fn chunk(out: *std.Io.Writer, kind: *const [4]u8, data: []const u8) !void {
    var crc = std.hash.Crc32.init();
    crc.update(kind);
    crc.update(data);
    try out.writeInt(u32, @intCast(data.len), .big);
    try out.writeAll(kind);
    try out.writeAll(data);
    try out.writeInt(u32, crc.final(), .big);
}

pub fn encodeRgb(a: Allocator, width: u32, height: u32, rgb: []const [3]u8) ![]const u8 {
    if (width == 0 or height == 0 or width > 4096 or height > 4096 or rgb.len != width * height) return error.InvalidResolution;
    var compressed: std.Io.Writer.Allocating = .init(a);
    defer compressed.deinit();
    try compressed.ensureTotalCapacity(4096);
    const window = try a.alloc(u8, std.compress.flate.max_window_len);
    defer a.free(window);
    var flate = try std.compress.flate.Compress.init(&compressed.writer, window, .zlib, .fastest);
    for (0..height) |row| {
        try flate.writer.writeByte(0); // no PNG row filter
        try flate.writer.writeAll(std.mem.sliceAsBytes(rgb[row * width ..][0..width]));
    }
    try flate.finish();
    var header: [13]u8 = @splat(0);
    std.mem.writeInt(u32, header[0..4], width, .big);
    std.mem.writeInt(u32, header[4..8], height, .big);
    header[8] = 8;
    header[9] = 2; // RGB
    var result: std.Io.Writer.Allocating = .init(a);
    defer result.deinit();
    try result.writer.writeAll("\x89PNG\r\n\x1a\n");
    try chunk(&result.writer, "IHDR", &header);
    try chunk(&result.writer, "IDAT", compressed.written());
    try chunk(&result.writer, "IEND", &.{});
    return result.toOwnedSlice();
}

const quad: Instance = .{
    .mesh = .{ .vertices = &.{ .{ -1, -1, 0 }, .{ 1, -1, 0 }, .{ 1, 1, 0 }, .{ -1, 1, 0 } }, .faces = &.{&.{ 0, 1, 2, 3 }} },
    .matrix = .{ .{ 1, 0, 0, 0 }, .{ 0, 1, 0, 0 }, .{ 0, 0, 1, 0 }, .{ 0, 0, 0, 1 } },
    .color = .{ 255, 0, 0 },
};
const test_options: Options = .{ .width = 16, .height = 16, .eye = .{ 0, 0, 4 }, .up = .{ 0, 1, 0 }, .light = .{ 0, 0, 1 } };
fn renderTest(instances: []const Instance, o: Options) ![16 * 49]u8 {
    const a = std.testing.allocator;
    const data = try png(a, instances, o);
    defer a.free(data);
    try std.testing.expectEqualStrings("\x89PNG\r\n\x1a\n", data[0..8]);
    try std.testing.expectEqualStrings("IDAT", data[37..41]);
    const size = std.mem.readInt(u32, data[33..37], .big);
    var input: std.Io.Reader = .fixed(data[41..][0..size]);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var inflate = std.compress.flate.Decompress.init(&input, .zlib, &window);
    var raw: [16 * 49]u8 = undefined;
    try inflate.reader.readSliceAll(&raw);
    return raw;
}
fn pixel(raw: *const [16 * 49]u8, x: usize, y: usize) Color {
    return raw[y * 49 + 1 + x * 3 ..][0..3].*;
}
test "reflection preserves outward world normal" {
    var o = test_options;
    o.pass = .normal;
    var mirrored = quad;
    mirrored.matrix[0][0] = -1;
    try std.testing.expectEqual(try renderTest(&.{quad}, o), try renderTest(&.{mirrored}, o));
}

test "visibility passes select nearest surface and decode reciprocal depth" {
    var o = test_options;
    var front = quad;
    front.matrix[2][3] = 1;
    for ([_]@TypeOf(o.projection){ .orthographic, .perspective }) |projection| {
        o.projection = projection;
        o.pass = .depth;
        o.depth_range = .{ 0, 6 };
        try std.testing.expectEqual(Color{ 128, 128, 128 }, pixel(&(try renderTest(&.{ quad, front }, o)), 8, 8));
        o.pass = .normal;
        try std.testing.expectEqual(Color{ 128, 128, 255 }, pixel(&(try renderTest(&.{ quad, front }, o)), 8, 8));
        o.pass = .object_index;
        try std.testing.expectEqual(Color{ 0, 0, 2 }, pixel(&(try renderTest(&.{ quad, front }, o)), 8, 8));
    }
}

test "PNG scanlines: transformed foreground occludes only overlap, regardless of order" {
    var front = quad;
    front.matrix[0][3] = 1;
    front.matrix[2][3] = 1;
    front.color = .{ 0, 255, 0 };
    const raw = try renderTest(&.{ front, quad }, test_options);
    try std.testing.expectEqual(raw, try renderTest(&.{ quad, front }, test_options));
    try std.testing.expectEqual(front.color, pixel(&raw, 9, 8));
    try std.testing.expectEqual(quad.color, pixel(&raw, 6, 8));
    try std.testing.expectEqual(test_options.background, pixel(&raw, 3, 8));
}
test "perspective foreshortening, ambient lighting and behind-camera rejection" {
    var o = test_options;
    o.projection = .perspective;
    o.fov = 90;
    o.light = .{ 1, 0, 0 };
    var behind = quad;
    behind.matrix[2][3] = 5;
    behind.color = .{ 0, 0, 255 };
    const raw = try renderTest(&.{ behind, quad }, o);
    try std.testing.expectEqual(Color{ 64, 0, 0 }, pixel(&raw, 8, 8));
    try std.testing.expectEqual(o.background, pixel(&raw, 5, 8));
    var close = quad;
    close.matrix[2][3] = 2;
    const larger = try renderTest(&.{close}, o);
    try std.testing.expectEqual(Color{ 64, 0, 0 }, pixel(&larger, 5, 8));
}
test "reject invalid face, camera and oversized raster" {
    const a = std.testing.allocator;
    var bad = quad;
    bad.mesh.faces = &.{&.{ 0, 1, 4 }};
    try std.testing.expectError(error.InvalidFace, png(a, &.{bad}, test_options));
    try std.testing.expectError(error.InvalidDirection, png(a, &.{}, .{ .eye = .{ 0, 0, 0 } }));
    try std.testing.expectError(error.InvalidDimensions, png(a, &.{}, .{ .width = 4097 }));
}

test "perspective reciprocal depth resolves intersecting faces on both sides" {
    var o = test_options;
    o.projection = .perspective;
    o.fov = 53;
    o.ambient = 1;
    var tilted = quad;
    tilted.matrix[2][0] = 2;
    tilted.color = .{ 0, 0, 255 };
    const raw = try renderTest(&.{ tilted, quad }, o);
    try std.testing.expectEqual(quad.color, pixel(&raw, 7, 8));
    try std.testing.expectEqual(tilted.color, pixel(&raw, 8, 8));
    // Move the right edge behind the eye. The visible region still paints.
    tilted.matrix[2][0] = 5;
    const clipped = try renderTest(&.{ tilted, quad }, o);
    try std.testing.expectEqual(quad.color, pixel(&clipped, 7, 8));
    try std.testing.expectEqual(tilted.color, pixel(&clipped, 14, 8));
}
