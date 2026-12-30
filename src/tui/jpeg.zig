//! A bounded JPEG decoder: baseline, extended sequential and
//! progressive, with restart markers, chroma subsampling, greyscale,
//! CMYK and the EXIF orientation a phone photo carries.
//!
//! Coefficients land in a plane per component even for baseline files,
//! because progressive scans need that plane anyway and one path is
//! easier to trust than two. Arithmetic coding, lossless JPEG and
//! twelve-bit samples aren't here; they don't turn up in screenshots
//! or photos, and the caller keeps the link readable for them.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{ InvalidImage, UnsupportedImage, ImageTooLarge } || Allocator.Error;
pub const Raster = struct { width: usize, height: usize, rgba: []u8 };

const zigzag = [64]u8{
    0,  1,  8,  16, 9,  2,  3,  10,
    17, 24, 32, 25, 18, 11, 4,  5,
    12, 19, 26, 33, 40, 48, 41, 34,
    27, 20, 13, 6,  7,  14, 21, 28,
    35, 42, 49, 56, 57, 50, 43, 36,
    29, 22, 15, 23, 30, 37, 44, 51,
    58, 59, 52, 45, 38, 31, 39, 46,
    53, 60, 61, 54, 47, 55, 62, 63,
};

const Huffman = struct {
    min: [17]i32 = @splat(0),
    max: [17]i32 = @splat(-1),
    at: [17]usize = @splat(0),
    values: [256]u8 = @splat(0),
    present: bool = false,

    fn build(counts: []const u8, values: []const u8) Error!Huffman {
        var h: Huffman = .{ .present = true };
        if (values.len > 256) return error.InvalidImage;
        @memcpy(h.values[0..values.len], values);
        var code: i32 = 0;
        var index: usize = 0;
        for (1..17) |len| {
            if (counts[len - 1] > 0) {
                h.at[len] = index;
                h.min[len] = code;
                index += counts[len - 1];
                code += counts[len - 1];
                h.max[len] = code - 1;
                if (code > @as(i32, 1) << @intCast(len)) return error.InvalidImage;
            }
            code <<= 1;
        }
        if (index != values.len) return error.InvalidImage;
        return h;
    }

    fn decode(h: *const Huffman, bits: *Bits) Error!u8 {
        if (!h.present) return error.InvalidImage;
        var code: i32 = @intCast(bits.read(1));
        for (1..17) |len| {
            if (h.max[len] >= 0 and code <= h.max[len])
                return h.values[h.at[len] + @as(usize, @intCast(code - h.min[len]))];
            if (len == 16) break;
            code = (code << 1) | @as(i32, @intCast(bits.read(1)));
        }
        return error.InvalidImage;
    }
};

/// Entropy-coded bits, with byte stuffing removed and the next marker
/// held aside rather than consumed. Running out of data pads with
/// ones, as the format says, so a truncated last block fails on its
/// codes instead of on a bounds check somewhere unrelated.
const Bits = struct {
    data: []const u8,
    at: usize,
    acc: u64 = 0,
    n: usize = 0,
    marker: ?u8 = null,

    fn fill(b: *Bits) void {
        while (b.n <= 56 and b.marker == null) {
            if (b.at >= b.data.len) {
                b.marker = 0xd9;
                return;
            }
            const byte = b.data[b.at];
            if (byte != 0xff) {
                b.acc = (b.acc << 8) | byte;
                b.n += 8;
                b.at += 1;
                continue;
            }
            if (b.at + 1 >= b.data.len) {
                b.marker = 0xd9;
                return;
            }
            switch (b.data[b.at + 1]) {
                0 => {
                    b.acc = (b.acc << 8) | 0xff;
                    b.n += 8;
                    b.at += 2;
                },
                0xff => b.at += 1, // fill byte before a marker
                else => |m| b.marker = m,
            }
        }
    }

    fn read(b: *Bits, count: usize) u32 {
        if (count == 0) return 0;
        b.fill();
        while (b.n < count) {
            b.acc = (b.acc << 1) | 1;
            b.n += 1;
        }
        const shift: u6 = @intCast(b.n - count);
        const value: u32 = @intCast((b.acc >> shift) & ((@as(u64, 1) << @intCast(count)) - 1));
        b.n -= count;
        b.acc &= if (b.n == 0) 0 else (@as(u64, 1) << @intCast(b.n)) - 1;
        return value;
    }

    /// Drop padding up to a restart marker and step over it.
    fn restart(b: *Bits, expected: u8) Error!void {
        b.acc = 0;
        b.n = 0;
        if (b.marker == null) b.fill();
        if (b.marker != expected) return error.InvalidImage;
        b.acc = 0;
        b.n = 0;
        b.marker = null;
        b.at += 2;
    }
};

const Component = struct {
    id: u8 = 0,
    hs: usize = 1,
    vs: usize = 1,
    quant: usize = 0,
    dc: usize = 0,
    ac: usize = 0,
    width: usize = 0, // samples
    height: usize = 0,
    blocks_w: usize = 0,
    blocks_h: usize = 0,
    coeffs: []i16 = &.{},
    pred: i32 = 0,
};

const Jpeg = struct {
    gpa: Allocator,
    data: []const u8,
    width: usize = 0,
    height: usize = 0,
    progressive: bool = false,
    comps: [4]Component = @splat(.{}),
    count: usize = 0,
    quant: [4]?[64]u16 = @splat(null),
    dc_tables: [4]Huffman = @splat(.{}),
    ac_tables: [4]Huffman = @splat(.{}),
    restart: usize = 0,
    transform: ?u8 = null, // Adobe APP14
    orientation: u8 = 1,
    hmax: usize = 1,
    vmax: usize = 1,
    eobrun: usize = 0,
    scanned: bool = false,
};

pub fn decode(gpa: Allocator, data: []const u8, max_pixels: usize, max_side: usize) Error!Raster {
    var j: Jpeg = .{ .gpa = gpa, .data = data };
    defer for (j.comps[0..j.count]) |c| gpa.free(c.coeffs);
    var at: usize = 2; // past SOI, which the caller matched
    while (true) {
        const marker = try nextMarker(data, &at);
        switch (marker) {
            0xd9 => break, // EOI
            0x01, 0xd0...0xd8 => continue,
            else => {},
        }
        if (at + 2 > data.len) return error.InvalidImage;
        const len = std.mem.readInt(u16, data[at..][0..2], .big);
        if (len < 2 or at + len > data.len) return error.InvalidImage;
        const body = data[at + 2 ..][0 .. len - 2];
        at += len;
        switch (marker) {
            0xdb => try readQuant(&j, body),
            0xc4 => try readHuffman(&j, body),
            0xdd => {
                if (body.len != 2) return error.InvalidImage;
                j.restart = std.mem.readInt(u16, body[0..2], .big);
            },
            0xc0, 0xc1, 0xc2 => try readFrame(&j, body, marker == 0xc2, max_pixels, max_side),
            0xda => try scan(&j, body, &at),
            0xe1 => readExif(&j, body),
            0xee => if (body.len >= 12 and std.mem.eql(u8, body[0..5], "Adobe")) {
                j.transform = body[11];
            },
            0xc3, 0xc5...0xc7, 0xc9...0xcb, 0xcd...0xcf, 0xcc => return error.UnsupportedImage,
            else => {}, // JFIF, comments, colour profiles: not needed here
        }
    }
    if (j.count == 0 or !j.scanned) return error.InvalidImage;
    return toRaster(&j);
}

/// The next marker, stepping over fill bytes. `at` lands past it.
fn nextMarker(data: []const u8, at: *usize) Error!u8 {
    while (true) {
        if (at.* + 2 > data.len) return error.InvalidImage;
        if (data[at.*] != 0xff) return error.InvalidImage;
        const marker = data[at.* + 1];
        at.* += 2;
        if (marker != 0xff and marker != 0) return marker;
        at.* -= 1;
    }
}

fn readQuant(j: *Jpeg, body: []const u8) Error!void {
    var at: usize = 0;
    while (at < body.len) {
        const precision = body[at] >> 4;
        const id = body[at] & 15;
        at += 1;
        if (id >= 4 or precision > 1) return error.InvalidImage;
        const n: usize = if (precision == 1) 128 else 64;
        if (at + n > body.len) return error.InvalidImage;
        var table: [64]u16 = undefined;
        for (0..64) |k| {
            table[zigzag[k]] = if (precision == 1)
                std.mem.readInt(u16, body[at + k * 2 ..][0..2], .big)
            else
                body[at + k];
            if (table[zigzag[k]] == 0) return error.InvalidImage;
        }
        j.quant[id] = table;
        at += n;
    }
}

fn readHuffman(j: *Jpeg, body: []const u8) Error!void {
    var at: usize = 0;
    while (at < body.len) {
        if (at + 17 > body.len) return error.InvalidImage;
        const kind = body[at] >> 4;
        const id = body[at] & 15;
        if (kind > 1 or id >= 4) return error.InvalidImage;
        const counts = body[at + 1 ..][0..16];
        var total: usize = 0;
        for (counts) |c| total += c;
        at += 17;
        if (at + total > body.len) return error.InvalidImage;
        const table = try Huffman.build(counts, body[at..][0..total]);
        if (kind == 0) j.dc_tables[id] = table else j.ac_tables[id] = table;
        at += total;
    }
}

fn readFrame(j: *Jpeg, body: []const u8, progressive: bool, max_pixels: usize, max_side: usize) Error!void {
    if (j.count != 0 or body.len < 6) return error.InvalidImage;
    if (body[0] != 8) return error.UnsupportedImage;
    j.height = std.mem.readInt(u16, body[1..3], .big);
    j.width = std.mem.readInt(u16, body[3..5], .big);
    j.count = body[5];
    j.progressive = progressive;
    if (j.width == 0 or j.height == 0 or j.count == 0 or j.count > 4) return error.InvalidImage;
    if (j.width > max_side or j.height > max_side or j.width * j.height > max_pixels) return error.ImageTooLarge;
    if (body.len < 6 + j.count * 3) return error.InvalidImage;
    var hmax: usize = 1;
    var vmax: usize = 1;
    for (0..j.count) |i| {
        const c = body[6 + i * 3 ..][0..3];
        j.comps[i] = .{ .id = c[0], .hs = c[1] >> 4, .vs = c[1] & 15, .quant = c[2] };
        if (j.comps[i].hs == 0 or j.comps[i].hs > 4 or j.comps[i].vs == 0 or j.comps[i].vs > 4 or c[2] >= 4)
            return error.InvalidImage;
        hmax = @max(hmax, j.comps[i].hs);
        vmax = @max(vmax, j.comps[i].vs);
    }
    j.hmax = hmax;
    j.vmax = vmax;
    // The coefficient planes together get a ceiling of their own: four
    // full-resolution components at the pixel limit would otherwise
    // ask for far more memory than the picture is worth.
    var coefficients: usize = 0;
    for (j.comps[0..j.count]) |*c| {
        c.width = (j.width * c.hs + hmax - 1) / hmax;
        c.height = (j.height * c.vs + vmax - 1) / vmax;
        c.blocks_w = (c.width + 7) / 8;
        c.blocks_h = (c.height + 7) / 8;
        coefficients += c.blocks_w * c.blocks_h * 64;
        if (coefficients > max_pixels * 2) return error.ImageTooLarge;
    }
    for (j.comps[0..j.count]) |*c| {
        c.coeffs = try j.gpa.alloc(i16, c.blocks_w * c.blocks_h * 64);
        @memset(c.coeffs, 0);
    }
}

const Scan = struct {
    comps: [4]usize,
    count: usize,
    ss: usize,
    se: usize,
    ah: u4,
    al: u4,
};

fn scan(j: *Jpeg, body: []const u8, at: *usize) Error!void {
    if (j.count == 0 or body.len < 1) return error.InvalidImage;
    const n = body[0];
    if (n == 0 or n > 4 or body.len < 1 + n * 2 + 3) return error.InvalidImage;
    var s: Scan = .{
        .comps = undefined,
        .count = n,
        .ss = body[1 + n * 2],
        .se = body[2 + n * 2],
        .ah = @intCast(body[3 + n * 2] >> 4),
        .al = @intCast(body[3 + n * 2] & 15),
    };
    for (0..n) |i| {
        const id = body[1 + i * 2];
        const index = for (j.comps[0..j.count], 0..) |c, k| {
            if (c.id == id) break k;
        } else return error.InvalidImage;
        s.comps[i] = index;
        j.comps[index].dc = body[2 + i * 2] >> 4;
        j.comps[index].ac = body[2 + i * 2] & 15;
        if (j.comps[index].dc >= 4 or j.comps[index].ac >= 4) return error.InvalidImage;
    }
    if (!j.progressive) {
        s.ss = 0;
        s.se = 63;
        s.ah = 0;
        s.al = 0;
    } else if (s.ss > s.se or s.se > 63 or (s.ss == 0 and s.se != 0) or (s.ss > 0 and n != 1))
        return error.InvalidImage;
    j.scanned = true;
    j.eobrun = 0;
    for (j.comps[0..j.count]) |*c| c.pred = 0;

    var bits: Bits = .{ .data = j.data, .at = at.* };
    var expected: u8 = 0xd0;
    const total = scanUnits(j, s);
    for (0..total) |unit| {
        if (j.restart > 0 and unit > 0 and unit % j.restart == 0) {
            try bits.restart(expected);
            expected = 0xd0 + (expected - 0xd0 + 1) % 8;
            j.eobrun = 0;
            for (j.comps[0..j.count]) |*c| c.pred = 0;
        }
        try decodeUnit(j, s, unit, &bits);
    }
    // Leave `at` on the marker the entropy data ran into.
    bits.fill();
    at.* = bits.at;
}

/// MCUs across then down, or plain blocks when one component scans
/// alone — which is also how a greyscale file arrives.
fn scanUnits(j: *Jpeg, s: Scan) usize {
    if (s.count == 1) {
        const c = j.comps[s.comps[0]];
        return c.blocks_w * c.blocks_h;
    }
    var hmax: usize = 1;
    var vmax: usize = 1;
    for (s.comps[0..s.count]) |i| {
        hmax = @max(hmax, j.comps[i].hs);
        vmax = @max(vmax, j.comps[i].vs);
    }
    return ((j.width + hmax * 8 - 1) / (hmax * 8)) * ((j.height + vmax * 8 - 1) / (vmax * 8));
}

fn decodeUnit(j: *Jpeg, s: Scan, unit: usize, bits: *Bits) Error!void {
    if (s.count == 1) {
        const c = &j.comps[s.comps[0]];
        return decodeBlock(j, s, c, unit % c.blocks_w, unit / c.blocks_w, bits);
    }
    var hmax: usize = 1;
    var vmax: usize = 1;
    for (s.comps[0..s.count]) |i| {
        hmax = @max(hmax, j.comps[i].hs);
        vmax = @max(vmax, j.comps[i].vs);
    }
    const across = (j.width + hmax * 8 - 1) / (hmax * 8);
    const mx = unit % across;
    const my = unit / across;
    for (s.comps[0..s.count]) |index| {
        const c = &j.comps[index];
        for (0..c.vs) |by| for (0..c.hs) |bx| {
            const x = mx * c.hs + bx;
            const y = my * c.vs + by;
            // The frame's edges pad an MCU with blocks the component
            // has no samples for; their codes still have to be read.
            if (x < c.blocks_w and y < c.blocks_h) {
                try decodeBlock(j, s, c, x, y, bits);
            } else {
                var scratch: [64]i16 = @splat(0);
                try decodeInto(j, s, c, &scratch, bits);
            }
        };
    }
}

fn decodeBlock(j: *Jpeg, s: Scan, c: *Component, x: usize, y: usize, bits: *Bits) Error!void {
    return decodeInto(j, s, c, c.coeffs[(y * c.blocks_w + x) * 64 ..][0..64], bits);
}

fn extend(bits: *Bits, size: usize) i32 {
    if (size == 0) return 0;
    const value: i32 = @intCast(bits.read(size));
    return if (value < @as(i32, 1) << @intCast(size - 1))
        value - ((@as(i32, 1) << @intCast(size)) - 1)
    else
        value;
}

fn decodeInto(j: *Jpeg, s: Scan, c: *Component, block: *[64]i16, bits: *Bits) Error!void {
    if (!j.progressive) {
        try decodeDc(j, s, c, block, bits);
        return decodeAcFirst(j, .{ .comps = s.comps, .count = s.count, .ss = 1, .se = 63, .ah = 0, .al = 0 }, c, block, bits, false);
    }
    if (s.ss == 0) {
        if (s.ah == 0) {
            try decodeDc(j, s, c, block, bits);
        } else {
            block[0] |= @intCast(bits.read(1) << s.al);
        }
        return;
    }
    if (s.ah == 0) return decodeAcFirst(j, s, c, block, bits, true);
    return decodeAcRefine(j, s, c, block, bits);
}

fn decodeDc(j: *Jpeg, s: Scan, c: *Component, block: *[64]i16, bits: *Bits) Error!void {
    const size = try j.dc_tables[c.dc].decode(bits);
    if (size > 15) return error.InvalidImage;
    c.pred += extend(bits, size);
    block[0] = @intCast(std.math.clamp(c.pred << s.al, -32768, 32767));
}

fn decodeAcFirst(j: *Jpeg, s: Scan, c: *Component, block: *[64]i16, bits: *Bits, progressive: bool) Error!void {
    if (progressive and j.eobrun > 0) {
        j.eobrun -= 1;
        return;
    }
    var k = s.ss;
    while (k <= s.se) {
        const rs = try j.ac_tables[c.ac].decode(bits);
        const run: usize = rs >> 4;
        const size: usize = rs & 15;
        if (size == 0) {
            if (run == 15) {
                k += 16; // ZRL
                continue;
            }
            if (progressive) {
                j.eobrun = (@as(usize, 1) << @intCast(run)) + bits.read(run) - 1;
            }
            return; // end of block, or of this band
        }
        if (size > 10) return error.InvalidImage;
        k += run;
        if (k > s.se) return error.InvalidImage;
        block[zigzag[k]] = @intCast(extend(bits, size) << s.al);
        k += 1;
    }
}

/// One more bit of a band that already has shape. The symbols describe
/// only the still-zero coefficients, and every coefficient that was
/// already non-zero takes a correction bit in order, after the code
/// and sign bit that precede it — blocks inside an end-of-band run
/// still carry those bits, so a run isn't free here.
fn decodeAcRefine(j: *Jpeg, s: Scan, c: *Component, block: *[64]i16, bits: *Bits) Error!void {
    const refine = struct {
        fn one(b: *[64]i16, k: usize, al: u4, source: *Bits) void {
            const p = &b[zigzag[k]];
            if (p.* != 0 and source.read(1) == 1 and (@as(i32, p.*) >> al) & 1 == 0)
                p.* += if (p.* > 0) @as(i16, 1) << al else -(@as(i16, 1) << al);
        }
    }.one;
    if (j.eobrun > 0) {
        for (s.ss..s.se + 1) |k| refine(block, k, s.al, bits);
        j.eobrun -= 1;
        return;
    }
    var k = s.ss;
    while (k <= s.se) {
        const rs = try j.ac_tables[c.ac].decode(bits);
        var run: usize = rs >> 4;
        const size: usize = rs & 15;
        if (size == 0) {
            if (run < 15) {
                j.eobrun = (@as(usize, 1) << @intCast(run)) + bits.read(run) - 1;
                for (k..s.se + 1) |i| refine(block, i, s.al, bits);
                return;
            }
            run = 16; // ZRL: sixteen still-zero coefficients
            while (run > 0 and k <= s.se) {
                if (block[zigzag[k]] != 0) refine(block, k, s.al, bits) else run -= 1;
                k += 1;
            }
            continue;
        }
        if (size != 1) return error.InvalidImage;
        const fresh: i16 = if (bits.read(1) == 1) @as(i16, 1) << s.al else -(@as(i16, 1) << s.al);
        while (k <= s.se) {
            if (block[zigzag[k]] != 0) {
                refine(block, k, s.al, bits);
            } else if (run == 0) {
                block[zigzag[k]] = fresh;
                k += 1;
                break;
            } else run -= 1;
            k += 1;
        }
    }
}

// -- Samples -------------------------------------------------------------

fn toRaster(j: *Jpeg) Error!Raster {
    var planes: [4][]u8 = @splat(&.{});
    defer for (planes[0..j.count]) |p| j.gpa.free(p);
    for (j.comps[0..j.count], 0..) |*c, i| {
        const table = j.quant[c.quant] orelse return error.InvalidImage;
        planes[i] = try j.gpa.alloc(u8, c.blocks_w * 8 * c.blocks_h * 8);
        for (0..c.blocks_h) |by| for (0..c.blocks_w) |bx|
            idct(c.coeffs[(by * c.blocks_w + bx) * 64 ..][0..64], table, planes[i], c.blocks_w * 8, bx * 8, by * 8);
    }
    const rgba = try j.gpa.alloc(u8, j.width * j.height * 4);
    errdefer j.gpa.free(rgba);
    for (0..j.height) |y| for (0..j.width) |x| {
        var v: [4]f32 = @splat(0);
        for (0..j.count) |i| v[i] = sample(j, j.comps[i], planes[i], x, y);
        rgba[(y * j.width + x) * 4 ..][0..4].* = colour(j, v);
    };
    return orient(j.gpa, .{ .width = j.width, .height = j.height, .rgba = rgba }, j.orientation);
}

/// Bilinear, because nearest chroma shows as blocks along a sharp
/// edge even after the transcript has shrunk everything else.
fn sample(j: *Jpeg, c: Component, plane: []u8, x: usize, y: usize) f32 {
    // The sampling ratio itself, not the rounded plane sizes: on an
    // odd width those differ enough for the phase to drift a whole
    // sample by the right edge.
    const fx = (@as(f32, @floatFromInt(x)) + 0.5) * @as(f32, @floatFromInt(c.hs)) / @as(f32, @floatFromInt(j.hmax)) - 0.5;
    const fy = (@as(f32, @floatFromInt(y)) + 0.5) * @as(f32, @floatFromInt(c.vs)) / @as(f32, @floatFromInt(j.vmax)) - 0.5;
    const x0 = std.math.clamp(@floor(fx), 0, @as(f32, @floatFromInt(c.width - 1)));
    const y0 = std.math.clamp(@floor(fy), 0, @as(f32, @floatFromInt(c.height - 1)));
    const x1 = @min(x0 + 1, @as(f32, @floatFromInt(c.width - 1)));
    const y1 = @min(y0 + 1, @as(f32, @floatFromInt(c.height - 1)));
    const tx = std.math.clamp(fx - x0, 0, 1);
    const ty = std.math.clamp(fy - y0, 0, 1);
    const stride = c.blocks_w * 8;
    const at = struct {
        fn get(p: []u8, s: usize, px: f32, py: f32) f32 {
            return @floatFromInt(p[@as(usize, @intFromFloat(py)) * s + @as(usize, @intFromFloat(px))]);
        }
    }.get;
    const top = at(plane, stride, x0, y0) * (1 - tx) + at(plane, stride, x1, y0) * tx;
    const bottom = at(plane, stride, x0, y1) * (1 - tx) + at(plane, stride, x1, y1) * tx;
    return top * (1 - ty) + bottom * ty;
}

fn clamp8(v: f32) u8 {
    return @intFromFloat(@round(std.math.clamp(v, 0, 255)));
}

fn ycbcr(y: f32, cb: f32, cr: f32) [3]f32 {
    return .{
        y + 1.402 * (cr - 128),
        y - 0.344136286 * (cb - 128) - 0.714136286 * (cr - 128),
        y + 1.772 * (cb - 128),
    };
}

fn colour(j: *Jpeg, v: [4]f32) [4]u8 {
    if (j.count == 1) return .{ clamp8(v[0]), clamp8(v[0]), clamp8(v[0]), 255 };
    if (j.count == 3) {
        // Adobe says outright whether the components are RGB; without
        // it, component ids spelling R, G and B mean the same.
        const rgb = j.transform == 0 or
            (j.transform == null and j.comps[0].id == 'R' and j.comps[1].id == 'G' and j.comps[2].id == 'B');
        const c = if (rgb) v[0..3].* else ycbcr(v[0], v[1], v[2]);
        return .{ clamp8(c[0]), clamp8(c[1]), clamp8(c[2]), 255 };
    }
    // Four components are CMYK, inverted the way Adobe writes them, or
    // YCCK where the first three still need converting.
    const c = if (j.transform == 2) ycbcr(v[0], v[1], v[2]) else v[0..3].*;
    const k = v[3];
    return .{
        clamp8(c[0] * k / 255),
        clamp8(c[1] * k / 255),
        clamp8(c[2] * k / 255),
        255,
    };
}

/// Separable float IDCT with dequantisation folded in. A block with
/// only a DC term — flat sky, a solid panel — skips the arithmetic.
fn idct(block: *const [64]i16, quant: [64]u16, plane: []u8, stride: usize, ox: usize, oy: usize) void {
    var values: [64]f32 = undefined;
    var flat = true;
    for (0..64) |i| {
        values[i] = @as(f32, @floatFromInt(block[i])) * @as(f32, @floatFromInt(quant[i]));
        if (i > 0 and block[i] != 0) flat = false;
    }
    if (flat) {
        const value = clamp8(values[0] / 8 + 128);
        for (0..8) |y| @memset(plane[(oy + y) * stride + ox ..][0..8], value);
        return;
    }
    // Rows, then columns over the rows' results.
    var rows: [64]f32 = undefined;
    for (0..8) |y| idct8(values[y * 8 ..][0..8], rows[y * 8 ..][0..8]);
    for (0..8) |x| {
        var column: [8]f32 = undefined;
        var out: [8]f32 = undefined;
        for (0..8) |y| column[y] = rows[y * 8 + x];
        idct8(&column, &out);
        for (0..8) |y| plane[(oy + y) * stride + ox + x] = clamp8(out[y] + 128);
    }
}

const cosines: [8][8]f32 = blk: {
    var table: [8][8]f32 = undefined;
    for (0..8) |x| for (0..8) |u| {
        const scale: f64 = if (u == 0) 1.0 / @sqrt(2.0) else 1.0;
        table[x][u] = @floatCast(scale * 0.5 * @cos((2.0 * @as(f64, @floatFromInt(x)) + 1.0) * @as(f64, @floatFromInt(u)) * std.math.pi / 16.0));
    };
    break :blk table;
};

fn idct8(input: *const [8]f32, out: *[8]f32) void {
    for (0..8) |x| {
        var sum: f32 = 0;
        for (0..8) |u| sum += cosines[x][u] * input[u];
        out[x] = sum;
    }
}

// -- EXIF orientation ----------------------------------------------------
//
// A phone stores the sensor's landscape frame and a tag saying which
// way up it goes. Ignoring the tag shows every portrait photo on its
// side, so the one tag gets read and the rest of EXIF doesn't.

fn readExif(j: *Jpeg, body: []const u8) void {
    if (body.len < 14 or !std.mem.eql(u8, body[0..6], "Exif\x00\x00")) return;
    const tiff = body[6..];
    const order: std.builtin.Endian = if (std.mem.eql(u8, tiff[0..2], "II"))
        .little
    else if (std.mem.eql(u8, tiff[0..2], "MM"))
        .big
    else
        return;
    const read16 = struct {
        fn get(b: []const u8, at: usize, o: std.builtin.Endian) ?u16 {
            if (at + 2 > b.len) return null;
            return std.mem.readInt(u16, b[at..][0..2], o);
        }
    }.get;
    const read32 = struct {
        fn get(b: []const u8, at: usize, o: std.builtin.Endian) ?u32 {
            if (at + 4 > b.len) return null;
            return std.mem.readInt(u32, b[at..][0..4], o);
        }
    }.get;
    if (read16(tiff, 2, order) != 42) return;
    const ifd = read32(tiff, 4, order) orelse return;
    const entries = read16(tiff, ifd, order) orelse return;
    for (0..entries) |i| {
        const at = @as(usize, ifd) + 2 + i * 12;
        if (read16(tiff, at, order) == 274) {
            const value = read16(tiff, at + 8, order) orelse return;
            if (value >= 1 and value <= 8) j.orientation = @intCast(value);
            return;
        }
    }
}

/// `raster` turned the way its tag says. Takes ownership.
fn orient(gpa: Allocator, raster: Raster, orientation: u8) Error!Raster {
    if (orientation <= 1) return raster;
    const w = raster.width;
    const h = raster.height;
    const turned = orientation >= 5;
    const out_w = if (turned) h else w;
    const out_h = if (turned) w else h;
    const rgba = try gpa.alloc(u8, w * h * 4);
    defer gpa.free(raster.rgba);
    for (0..h) |y| for (0..w) |x| {
        const to: [2]usize = switch (orientation) {
            2 => .{ w - 1 - x, y },
            3 => .{ w - 1 - x, h - 1 - y },
            4 => .{ x, h - 1 - y },
            5 => .{ y, x },
            6 => .{ h - 1 - y, x },
            7 => .{ h - 1 - y, w - 1 - x },
            else => .{ y, w - 1 - x }, // 8
        };
        rgba[(to[1] * out_w + to[0]) * 4 ..][0..4].* = raster.rgba[(y * w + x) * 4 ..][0..4].*;
    };
    return .{ .width = out_w, .height = out_h, .rgba = rgba };
}
