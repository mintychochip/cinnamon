//! Bounded non-interlaced PNG input, sRGB to linear RGB, repeating UV sampling.
const std = @import("std");
const Allocator = std.mem.Allocator;
const V = @Vector(3, f64);
const RGB = [3]u8;
pub const Image = struct {
    width: u32,
    height: u32,
    rgb: []const RGB,

    fn texel(self: Image, x: i64, y: i64) V {
        const col: usize = @intCast(@mod(x, @as(i64, self.width)));
        const row: usize = @intCast(@mod(y, @as(i64, self.height)));
        var color: [3]f64 = undefined;
        for (&color, self.rgb[row * self.width + col]) |*c, v| {
            const t = @as(f64, @floatFromInt(v)) / 255;
            c.* = if (t <= 0.04045) t / 12.92 else std.math.pow(f64, (t + 0.055) / 1.055, 2.4);
        }
        return color;
    }

    pub fn sample(self: Image, uv: V) V {
        const x = (uv[0] - @floor(uv[0])) * @as(f64, @floatFromInt(self.width)) - 0.5;
        const y = (1 - (uv[1] - @floor(uv[1]))) * @as(f64, @floatFromInt(self.height)) - 0.5;
        const col: i64 = @intFromFloat(@floor(x));
        const row: i64 = @intFromFloat(@floor(y));
        const u: V = @splat(x - @floor(x));
        const v: V = @splat(y - @floor(y));
        const one: V = @splat(1);
        return (self.texel(col, row) * (one - u) + self.texel(col + 1, row) * u) * (one - v) + (self.texel(col, row + 1) * (one - u) + self.texel(col + 1, row + 1) * u) * v;
    }
};

fn word(p: []const u8) u32 {
    return std.mem.readInt(u32, p[0..4], .big);
}
fn paeth(left: u8, up: u8, corner: u8) u8 {
    const dx = @as(i32, up) - corner;
    const dy = @as(i32, left) - corner;
    const d = @abs(dx + dy);
    return if (@abs(dx) <= @abs(dy) and @abs(dx) <= d) left else if (@abs(dy) <= d) up else corner;
}

pub fn decode(a: Allocator, data: []const u8) !Image {
    if (!std.mem.startsWith(u8, data, "\x89PNG\r\n\x1a\n")) return error.InvalidPng;
    var rest = data[8..];
    var width: u32 = 0;
    var height: u32 = 0;
    var channels: usize = 0;
    var compressed: std.ArrayList(u8) = .empty;
    defer compressed.deinit(a);
    while (true) {
        if (rest.len < 12) return error.InvalidPng;
        const size: usize = word(rest);
        if (size > rest.len - 12) return error.InvalidPng;
        const name = rest[4..8];
        const body = rest[8..][0..size];
        if (std.hash.Crc32.hash(rest[4 .. 8 + size]) != word(rest[8 + size ..])) return error.InvalidPngCrc;
        rest = rest[size + 12 ..];
        if (std.mem.eql(u8, name, "IHDR")) {
            if (channels != 0 or size != 13) return error.InvalidPng;
            width = word(body);
            height = word(body[4..]);
            if (width == 0 or height == 0 or width > 4096 or height > 4096) return error.TextureTooLarge;
            if (body[8] != 8 or !std.mem.eql(u8, body[10..], &.{ 0, 0, 0 })) return error.UnsupportedPng;
            channels = switch (body[9]) {
                0 => 1,
                2 => 3,
                4 => 2,
                6 => 4,
                else => return error.UnsupportedPng,
            };
        } else if (channels == 0) return error.InvalidPng else if (std.mem.eql(u8, name, "IDAT")) {
            try compressed.appendSlice(a, body);
        } else if (std.mem.eql(u8, name, "IEND")) {
            if (size != 0 or rest.len != 0) return error.InvalidPng;
            break;
        } else if (name[0] & 0x20 == 0 and !std.mem.eql(u8, name, "PLTE")) return error.UnsupportedPng;
    }
    const stride = width * channels;
    const backing = try a.alloc(u8, 2 * stride);
    defer a.free(backing);
    @memset(backing, 0);
    var prev = backing[0..stride];
    var cur = backing[stride..];
    const window = try a.alloc(u8, std.compress.flate.max_window_len);
    defer a.free(window);
    var reader: std.Io.Reader = .fixed(compressed.items);
    var inflate = std.compress.flate.Decompress.init(&reader, .zlib, window);
    const pixels = try a.alloc(RGB, width * height);
    errdefer a.free(pixels);
    for (0..height) |row| {
        const filter = try inflate.reader.takeByte();
        try inflate.reader.readSliceAll(cur);
        for (cur, 0..) |*value, i| {
            const left = if (i >= channels) cur[i - channels] else 0;
            const up = prev[i];
            const corner = if (i >= channels) prev[i - channels] else 0;
            value.* +%= switch (filter) {
                0 => @as(u8, 0),
                1 => left,
                2 => up,
                3 => @as(u8, @intCast((@as(u16, left) + up) / 2)),
                4 => paeth(left, up, corner),
                else => return error.InvalidPng,
            };
        }
        for (0..width) |column| {
            const i = column * channels;
            pixels[row * width + column] = if (channels < 3) @splat(cur[i]) else cur[i..][0..3].*;
        }
        std.mem.swap([]u8, &prev, &cur);
    }
    if (inflate.reader.takeByte()) |_| return error.InvalidPng else |err| switch (err) {
        error.EndOfStream => {},
        else => return err,
    }
    return .{ .width = width, .height = height, .rgb = pixels };
}

test "PNG round trip and repeating bilinear lookup" {
    const a = std.testing.allocator;
    const encoded = try @import("render.zig").encodeRgb(a, 2, 2, &.{ .{ 255, 0, 0 }, .{ 0, 255, 0 }, .{ 0, 0, 255 }, .{ 0, 0, 0 } });
    defer a.free(encoded);
    const image = try decode(a, encoded);
    defer a.free(image.rgb);
    try std.testing.expectEqual(V{ 1, 0, 0 }, image.sample(.{ 0.25, 0.75, 0 }));
    try std.testing.expectEqual(V{ 0, 0, 1 }, image.sample(.{ -0.75, 1.25, 0 }));
    try std.testing.expectEqual(V{ 0.25, 0.25, 0.25 }, image.sample(.{ 0.5, 0.5, 0 }));
    const broken = try a.dupe(u8, encoded);
    defer a.free(broken);
    broken[42] ^= 1;
    try std.testing.expectError(error.InvalidPngCrc, decode(a, broken));
}
