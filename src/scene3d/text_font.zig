//! Checked reads, relative to the table or glyph slice being decoded.
const std = @import("std");
const Bytes = []const u8;
const bad = error.InvalidFont;
fn sub(b: Bytes, i: usize, n: usize) !Bytes {
    if (i > b.len or n > b.len - i) return bad;
    return b[i..][0..n];
}
fn word(b: Bytes, i: usize) !usize {
    return std.mem.readInt(u16, (try sub(b, i, 2))[0..2], .big);
}
fn signed(b: Bytes, i: usize) !i32 {
    return std.mem.readInt(i16, (try sub(b, i, 2))[0..2], .big);
}
fn long(b: Bytes, i: usize) !usize {
    return std.mem.readInt(u32, (try sub(b, i, 4))[0..4], .big);
}
fn table(b: Bytes, tag: *const [4]u8) !Bytes {
    const count = try word(b, 4);
    if (count > 256) return bad;
    const records = try sub(b, 12, count * 16);
    for (0..count) |i| {
        const r = records[i * 16 ..];
        if (std.mem.eql(u8, r[0..4], tag)) return sub(b, try long(r, 8), try long(r, 12));
    }
    return error.UnsupportedFont;
}
fn unicodeMap(b: Bytes) !Bytes {
    const count = try word(b, 2);
    if (count > 256 or try word(b, 0) != 0) return bad;
    var bmp: ?Bytes = null;
    for (0..count) |i| {
        const r = try sub(b, 4 + i * 8, 8);
        const platform = try word(r, 0);
        const enc = try word(r, 2);
        if (platform != 0 and !(platform == 3 and (enc == 1 or enc == 10))) continue;
        const off = try long(r, 4);
        switch (try word(b, off)) {
            4 => bmp = try sub(b, off, try word(b, off + 2)),
            12 => return sub(b, off, try long(b, off + 4)),
            else => {},
        }
    }
    return bmp orelse error.UnsupportedFont;
}
fn lookup(b: Bytes, cp: usize) !usize {
    if (try word(b, 0) == 12) {
        const n = try long(b, 12);
        if (n > 65536 or n * 12 + 16 > b.len) return bad;
        for (0..n) |i| {
            const g = b[16 + 12 * i ..];
            const start = try long(g, 0);
            const end = try long(g, 4);
            const id = try long(g, 8);
            if (start > end or end > 0x10ffff or id > 65535) return bad;
            if (cp < start) break;
            if (cp <= end) return id + (cp - start);
        }
    } else {
        const stride = try word(b, 6);
        if (stride % 2 != 0 or 16 + 4 * stride > b.len) return bad;
        for (0..stride / 2) |i| {
            if (cp > try word(b, 14 + 2 * i)) continue;
            const start = try word(b, 16 + stride + 2 * i);
            if (cp < start) break;
            const delta = try word(b, 16 + 2 * stride + 2 * i);
            const at = 16 + 3 * stride + 2 * i;
            const offset = try word(b, at);
            const raw = if (offset == 0) cp else try word(b, at + offset + 2 * (cp - start));
            if (offset != 0 and raw == 0) break;
            return (raw + delta) & 65535;
        }
    }
    return 0;
}
pub const Point = struct { x: f64, y: f64, on: bool };
pub const Glyph = struct { advance: f64, contours: []const []const Point = &.{} };
pub const Font = struct {
    units: f64,
    map: Bytes,
    data: Bytes,
    offsets: Bytes,
    metrics: Bytes,
    wide: bool,
    count: usize,
    pub fn init(b: Bytes) !Font {
        if (b.len > 32 << 20 or try long(b, 0) != 0x10000) return error.UnsupportedFont;
        const head = try table(b, "head");
        const units = try word(head, 18);
        const format = try word(head, 50);
        const count = try word(try table(b, "maxp"), 4);
        const widths = try word(try table(b, "hhea"), 34);
        if (try long(head, 12) != 0x5f0f3cf5 or units < 16 or units > 16384 or format > 1 or widths == 0 or widths > count) return bad;
        const metrics = try sub(try table(b, "hmtx"), 0, widths * 4 + (count - widths) * 2);
        return .{
            .units = @floatFromInt(units),
            .map = try unicodeMap(try table(b, "cmap")),
            .data = try table(b, "glyf"),
            .offsets = try sub(try table(b, "loca"), 0, (count + 1) * (format + 1) * 2),
            .metrics = metrics[0 .. widths * 4],
            .wide = format == 1,
            .count = count,
        };
    }
    fn offset(self: Font, i: usize) !usize {
        return if (self.wide) long(self.offsets, 4 * i) else 2 * try word(self.offsets, 2 * i);
    }
    pub fn glyph(self: Font, a: std.mem.Allocator, cp: u21) !Glyph {
        const id = try lookup(self.map, cp);
        if (id == 0) return error.MissingGlyph;
        if (id >= self.count) return bad;
        const start = try self.offset(id);
        const end = try self.offset(id + 1);
        if (end < start) return bad;
        const b = try sub(self.data, start, end - start);
        const advance: f64 = @floatFromInt(try word(self.metrics, @min(4 * id, self.metrics.len - 4)));
        if (b.len == 0) return .{ .advance = advance };
        // Signed negative counts indicate compound outlines; never
        // interpret component references as simple-glyph coordinates.
        const n = try word(b, 0);
        if (n == 0) return .{ .advance = advance };
        if (n > 128) return error.UnsupportedGlyph;
        const len = 1 + try word(b, 8 + 2 * n);
        if (len > 4096) return error.UnsupportedGlyph;
        const contours = try a.alloc([]const Point, n);
        const points = try a.alloc(Point, len);
        var first: usize = 0;
        for (contours, 0..) |*c, i| {
            const last = 1 + try word(b, 10 + 2 * i);
            if (last <= first or last > len) return bad;
            c.* = points[first..last];
            first = last;
        }
        var pos = 12 + 2 * n + try word(b, 10 + 2 * n);
        const flags = try a.alloc(u8, len);
        var j: usize = 0;
        while (j < len) {
            const f = (try sub(b, pos, 1))[0];
            pos += 1;
            if (f & 0xc0 != 0) return error.UnsupportedGlyph;
            var repeat: usize = 1;
            if (f & 8 != 0) {
                repeat += (try sub(b, pos, 1))[0];
                pos += 1;
            }
            if (repeat > len - j) return bad;
            @memset(flags[j..][0..repeat], f);
            j += repeat;
        }
        inline for (.{ "x", "y" }, 0..) |name, k| {
            var value: i32 = 0;
            for (points, flags) |*p, f| {
                p.on = f & 1 != 0;
                const same = f & (16 << k) != 0;
                if (f & (2 << k) != 0) {
                    const d: i32 = (try sub(b, pos, 1))[0];
                    pos += 1;
                    value += if (same) d else -d;
                } else if (!same) {
                    value += try signed(b, pos);
                    pos += 2;
                }
                if (value < -32768 or value > 32767) return bad;
                @field(p, name) = @floatFromInt(value);
            }
        }
        return .{ .advance = advance, .contours = contours };
    }
};
test "truncated font and cmap offsets" {
    try std.testing.expectError(bad, Font.init("\x00\x01\x00\x00"));
    try std.testing.expectError(bad, unicodeMap("\x00\x00\x00\x01\x00\x00\x00\x00\xff\xff\xff\xff"));
}
