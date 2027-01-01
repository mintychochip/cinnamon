//! Single-frame timeline over in-memory RGB renders. No file or codec access.
const std = @import("std");
const RGB = [3]u8;
pub const Image = struct { name: []const u8, width: u32, height: u32, pixels: []const [3]u8 };
pub const Options = struct {
    file: []const u8,
    frame: i32,
    width: u32,
    height: u32,
    background: RGB = @splat(0),
    strips: []const Strip,
};
pub const Strip = struct {
    frames: []const []const u8,
    start: i32,
    duration: u32,
    channel: u16 = 1,
    speed: f64 = 1,
    reverse: bool = false,
    hold: bool = true,
    opacity: f64 = 1,
    offset: [2]i32 = .{ 0, 0 },
    scale: [2]f64 = .{ 1, 1 },
    rotation: f64 = 0,
    transition: ?struct { kind: enum { crossfade, wipe }, frames: u32 } = null,
};

fn number(x: anytype) f64 {
    return @floatFromInt(x);
}
fn dimensions(w: u32, h: u32) !usize {
    if (w == 0 or h == 0 or w > 4096 or h > 4096) return error.InvalidDimensions;
    return w * h;
}
const Layer = struct {
    strip: Strip,
    image: Image,
    elapsed: u32,

    fn below(_: void, lhs: Layer, rhs: Layer) bool {
        return lhs.strip.channel < rhs.strip.channel;
    }

    fn draw(layer: Layer, o: Options, pixels: []RGB) void {
        const s = layer.strip;
        const img = layer.image;
        var opacity = s.opacity;
        var right: usize = o.width;
        if (s.transition) |t| {
            const progress = @min(1, number(layer.elapsed) / number(t.frames - 1));
            switch (t.kind) {
                .crossfade => opacity *= progress,
                .wipe => right = @intFromFloat(@round(progress * number(o.width))),
            }
        }
        if (opacity == 0 or right == 0) return;
        const radians = s.rotation * (std.math.pi / 180.0);
        const cos = @cos(radians);
        const sin = @sin(radians);
        const cx = number(o.width) / 2 + number(s.offset[0]);
        const cy = number(o.height) / 2 + number(s.offset[1]);
        for (0..o.height) |y| {
            const dy = number(y) + 0.5 - cy;
            for (0..right) |x| {
                // Map destination pixel centers back into the source rectangle.
                const dx = number(x) + 0.5 - cx;
                const u = (dx * cos + dy * sin) / s.scale[0] + number(img.width) / 2;
                const v = (dy * cos - dx * sin) / s.scale[1] + number(img.height) / 2;
                if (u < 0 or v < 0 or u >= number(img.width) or v >= number(img.height)) continue;
                const ix: usize = @intFromFloat(u);
                const iy: usize = @intFromFloat(v);
                const src = img.pixels[iy * img.width + ix];
                const dst = &pixels[y * o.width + x];
                for (dst, src) |*d, b| d.* = @intFromFloat(@round(number(d.*) * (1 - opacity) + number(b) * opacity));
            }
        }
    }
};

/// The caller owns the returned row-major RGB buffer. Validate even inactive strips.
pub fn compose(a: std.mem.Allocator, images: []const Image, o: Options) ![][3]u8 {
    const count = try dimensions(o.width, o.height);
    if (o.strips.len > 256 or images.len > 65536) return error.SequenceTooLarge;
    var sources: std.StringHashMapUnmanaged(Image) = .empty;
    defer sources.deinit(a);
    for (images) |img| {
        if (img.name.len == 0 or img.pixels.len != try dimensions(img.width, img.height)) return error.InvalidImage;
        const entry = try sources.getOrPut(a, img.name);
        if (entry.found_existing) return error.DuplicateImage;
        entry.value_ptr.* = img;
    }
    const layers = try a.alloc(Layer, o.strips.len);
    defer a.free(layers);
    var active: usize = 0;
    var remaining: usize = 65536;
    for (o.strips) |s| {
        if (s.frames.len > remaining) return error.SequenceTooLarge;
        remaining -= s.frames.len;
        if (s.frames.len == 0 or s.duration == 0 or s.channel == 0 or
            !(s.opacity >= 0 and s.opacity <= 1 and s.speed >= 0 and s.speed <= 65536 and @abs(s.rotation) <= 360)) return error.InvalidStrip;
        for (s.scale) |k| if (!(@abs(k) >= 1e-6 and @abs(k) <= 1e6)) return error.InvalidStrip;
        if (s.transition) |t| if (t.frames < 2 or t.frames > s.duration) return error.InvalidTransition;
        for (s.frames) |name| if (!sources.contains(name)) return error.UnknownImage;
        const elapsed = @as(i64, o.frame) - s.start;
        if (elapsed < 0 or elapsed >= s.duration) continue;
        const raw = number(elapsed) * s.speed;
        // Products such as 100 * 0.29 lie one rounding unit below a frame.
        const position = if (@abs(raw - @round(raw)) <= raw * std.math.floatEps(f64)) @round(raw) else raw;
        if (!s.hold and position >= number(s.frames.len)) continue;
        const index: usize = @intFromFloat(@min(position, number(s.frames.len - 1)));
        const name = s.frames[if (s.reverse) s.frames.len - 1 - index else index];
        layers[active] = .{ .strip = s, .image = sources.get(name).?, .elapsed = @intCast(elapsed) };
        active += 1;
    }
    if (active * count > 256_000_000) return error.SequenceTooLarge;
    std.mem.sort(Layer, layers[0..active], {}, Layer.below);
    const pixels = try a.alloc(RGB, count);
    @memset(pixels, o.background);
    for (layers[0..active]) |layer| layer.draw(o, pixels);
    return pixels;
}

const red: RGB = .{ 255, 0, 0 };
const blue: RGB = .{ 0, 0, 255 };
const black: RGB = @splat(0);
const fixtures = [_]Image{
    .{ .name = "a", .width = 2, .height = 1, .pixels = &.{ red, red } },
    .{ .name = "b", .width = 2, .height = 1, .pixels = &.{ blue, blue } },
    .{ .name = "ab", .width = 2, .height = 1, .pixels = &.{ red, blue } },
};
fn expectFrame(strips: []const Strip, frame: i32, expected: []const RGB) !void {
    const a = std.testing.allocator;
    const pixels = try compose(a, &fixtures, .{ .file = "out", .width = @intCast(expected.len), .height = 1, .frame = frame, .strips = strips });
    defer a.free(pixels);
    try std.testing.expectEqualSlices(RGB, expected, pixels);
}

test "fractional speed reaches exact frame boundary" {
    const names: [29][]const u8 = @splat("a");
    const strips = [_]Strip{.{ .frames = &names, .start = 0, .duration = 101, .speed = 0.29, .hold = false }};
    try expectFrame(&strips, 99, &.{ red, red });
    try expectFrame(&strips, 100, &.{ black, black });
}

test "incoming transition over lower channel, endpoints and stable ties" {
    var strips = [_]Strip{
        .{ .frames = &.{"b"}, .start = 1, .duration = 4, .channel = 2, .transition = .{ .kind = .crossfade, .frames = 3 } },
        .{ .frames = &.{"a"}, .start = 0, .duration = 5 },
    };
    try expectFrame(&strips, 1, &.{ red, red });
    const purple: RGB = .{ 128, 0, 128 };
    try expectFrame(&strips, 2, &.{ purple, purple });
    try expectFrame(&strips, 3, &.{ blue, blue });
    strips[0].transition.?.kind = .wipe;
    try expectFrame(&strips, 2, &.{ blue, red });
    strips[1].channel = 2;
    strips[1].opacity = 0.5;
    try expectFrame(&strips, 4, &.{ purple, purple });
    try expectFrame(&strips, 5, &.{ black, black });
}

test "negative start, fractional speed, reverse and hold" {
    var s: Strip = .{ .frames = &.{ "a", "b" }, .start = -2, .duration = 8, .speed = 0.5, .reverse = true };
    try expectFrame(&.{s}, -3, &.{ black, black });
    try expectFrame(&.{s}, -1, &.{ blue, blue });
    try expectFrame(&.{s}, 0, &.{ red, red });
    try expectFrame(&.{s}, 5, &.{ red, red });
    s.hold = false;
    try expectFrame(&.{s}, 2, &.{ black, black });
}

test "centered nearest sampling, translation, rotation, clipping" {
    var s: Strip = .{ .frames = &.{"ab"}, .start = 0, .duration = 1, .scale = .{ 2, 1 }, .offset = .{ 1, 0 } };
    try expectFrame(&.{s}, 0, &.{ black, red, red, blue });
    s.rotation = 180;
    try expectFrame(&.{s}, 0, &.{ black, blue, blue, red });
}

test "reject malformed buffers, duplicate names and invalid inactive strips" {
    const a = std.testing.allocator;
    var s: Strip = .{ .frames = &.{"missing"}, .start = 5, .duration = 1 };
    const o: Options = .{ .file = "out", .frame = 0, .width = 1, .height = 1, .strips = (&s)[0..1] };
    try std.testing.expectError(error.UnknownImage, compose(a, &fixtures, o));
    try std.testing.expectError(error.DuplicateImage, compose(a, &.{ fixtures[0], fixtures[0] }, o));
    var bad = fixtures[0];
    bad.width = 1;
    try std.testing.expectError(error.InvalidImage, compose(a, &.{bad}, o));
    s.opacity = std.math.nan(f64);
    try std.testing.expectError(error.InvalidStrip, compose(a, &fixtures, o));
}
