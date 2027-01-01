//! Rhino 3DM: native point and curve records, plus a separate saved bitmap.
//! It may be stale; it isn't geometry and can't be used to change views.
const std = @import("std");
const mesh = @import("mesh.zig");
const Error = mesh.Error;
const crc32 = std.hash.Crc32.hash;

const magic = "3D Geometry File Format ";
const comment = 0x00000001;
const properties = 0x10000014;
const image = 0x20008023;
const compressed_image = 0x20008025;
const anonymous = 0x40008000;
const end_table = 0xffffffff;

fn version(bytes: []const u8) ?u32 {
    if (bytes.len < 32 or !std.mem.startsWith(u8, bytes, magic)) return null;
    const digits = std.mem.trimStart(u8, bytes[magic.len..32], " ");
    var n: u32 = 0;
    for (digits) |c| {
        if (!std.ascii.isDigit(c)) return null;
        n = n * 10 + (c - '0');
    }
    return if (n > 0) n else null;
}

pub fn sniff(bytes: []const u8) bool {
    return version(bytes) != null;
}

const object_table = 0x10000013;
const object_record = 0x20008070;
const object_type = 0x82000071;
const attributes = 0x02008072;
const object_end = 0x8200007f;
const class = 0x00027ffa;
const class_uuid = 0x0002fffb;
const class_data = 0x0002fffc;
const class_end = 0x80027fff;
const eof = 0x00007fff;

pub fn parse(m: *mesh.Mesh, bytes: []const u8) Error!void {
    const v = version(bytes) orelse return error.InvalidCad;
    const wide = switch (v) {
        2, 3, 4 => false,
        50, 60, 70, 80 => true,
        else => return error.UnsupportedCad,
    };
    var file = bytes[32..];
    _ = try expectChunk(&file, wide, comment);
    _ = try expectChunk(&file, wide, properties);
    var objects: ?[]const u8 = null;
    while (true) {
        const table = try next(&file, wide);
        if (table.code == eof) {
            if (file.len != 0 or table.data.len != @as(usize, if (wide) 8 else 4)) return error.InvalidCad;
            const size = if (wide) int(u64, table.data) else int(u32, table.data);
            if (size != bytes.len) return error.InvalidCad;
            break;
        }
        if (table.code & 0xffff0000 != 0x10000000) return error.InvalidCad;
        if (table.code == object_table) {
            if (objects != null) return error.InvalidCad;
            objects = table.data;
        }
    }
    var records = objects orelse return error.UnsupportedCad;
    const np = m.points.items.len;
    const nl = m.lines.items.len;
    errdefer {
        m.points.shrinkRetainingCapacity(np);
        m.lines.shrinkRetainingCapacity(nl);
    }
    while (true) {
        const record = try next(&records, wide);
        if (record.code == end_table) break;
        if (record.code != object_record) return error.InvalidCad;
        try readObject(m, record.data, wide);
    }
    if (records.len != 0) return error.InvalidCad;
    if (m.points.items.len == np) return error.UnsupportedCad;
}

fn expectChunk(rest: *[]const u8, wide: bool, code: u32) Error!Chunk {
    const c = try next(rest, wide);
    if (c.code != code) return error.InvalidCad;
    return c;
}

fn readObject(m: *mesh.Mesh, data: []const u8, wide: bool) Error!void {
    // Object records contain only child chunks, so the outer CRC covers no bytes.
    var record = data[0 .. data.len - 4];
    if (int(u32, data[record.len..]) != 0) return error.InvalidCad;
    const kind = (try expectChunk(&record, wide, object_type)).value;
    var object = (try expectChunk(&record, wide, class)).data;
    const uuid = try (try expectChunk(&object, wide, class_uuid)).leaf();
    if (uuid.len != 16) return error.InvalidCad;
    const payload = try expectChunk(&object, wide, class_data);
    const stop = try next(&object, wide);
    if (stop.code == 0x00027ffd) return error.UnsupportedCad; // class user data
    if (stop.code != class_end or stop.value != 0 or object.len != 0) return error.InvalidCad;
    var tail = try next(&record, wide);
    if (tail.code == attributes) {
        _ = try tail.leaf(); // opaque, not used for layer visibility or styling
        tail = try next(&record, wide);
    }
    if (tail.code == 0x02000073) return error.UnsupportedCad; // attribute user data
    if (tail.code != object_end or tail.value != 0 or record.len != 0) return error.InvalidCad;

    // ON_UUID stores Data1, Data2 and Data3 little endian, Data4 verbatim.
    const curve_suffix = "\x47\xe9\xd3\x11\xbf\xe5\x00\x10\x83\x01\x22\xf0";
    const point = std.mem.eql(u8, uuid, "\x1d\x1a\x10\xc3\x57\xf1\xd3\x11\xbf\xe7\x00\x10\x83\x01\x22\xf0");
    const line = std.mem.eql(u8, uuid, "\xdb\xd4\xd7\x4e" ++ curve_suffix);
    const polyline = std.mem.eql(u8, uuid, "\xe6\xd4\xd7\x4e" ++ curve_suffix);
    // In particular, don't interpret ON_Mesh compressed arrays as plain vertices.
    if (!point and !line and !polyline) return error.UnsupportedCad;
    if (kind != @as(u64, if (point) 1 else 4)) return error.InvalidCad;
    var body = try payload.leaf();
    if (body.len == 0) return error.InvalidCad;
    if (body[0] != 0x10) return error.UnsupportedCad;
    body = body[1..];
    if (point) {
        if (body.len != 24) return error.InvalidCad;
        const i = try m.point(vector(body));
        // Stroke a dot at the actual position, without inventing an extent.
        return m.line(.{ i, i }, null);
    }
    // ON_LineCurve: two ON_3dPoints followed by an ON_Interval and dimension.
    // ON_PolylineCurve: counted ON_3dPoint and double arrays, then dimension.
    var count: usize = 2;
    if (polyline) {
        if (body.len < 4) return error.InvalidCad;
        count = int(u32, body);
        body = body[4..];
        if (count < 2 or count > body.len / 32) return error.InvalidCad;
    }
    if (body.len != count * 32 + @as(usize, if (polyline) 8 else 4)) return error.InvalidCad;
    var parameters = body[count * 24 ..];
    if (polyline) {
        if (int(u32, parameters) != count) return error.InvalidCad;
        parameters = parameters[4..];
    }
    const dim = int(u32, parameters[8 * count ..]);
    if (dim != 2 and dim != 3) return error.InvalidCad;
    var last: u32 = undefined;
    var previous = -std.math.inf(f64);
    for (0..count) |i| {
        const t = double(parameters[i * 8 ..]);
        if (!std.math.isFinite(t) or t <= previous) return error.InvalidCad;
        previous = t;
        const p = vector(body[i * 24 ..]);
        if (dim == 2 and p[2] != 0) return error.InvalidCad;
        const index = try m.point(p);
        if (i != 0) {
            if (std.meta.eql(m.points.items[last], p)) return error.InvalidCad;
            try m.line(.{ last, index }, null);
        }
        last = index;
    }
}

fn double(bytes: []const u8) f64 {
    return @bitCast(int(u64, bytes));
}

fn vector(bytes: []const u8) mesh.Vec {
    return .{ double(bytes), double(bytes[8..]), double(bytes[16..]) };
}

fn int(comptime T: type, data: []const u8) T {
    return std.mem.readInt(T, data[0..@sizeOf(T)], .little);
}

const Chunk = struct {
    code: u32,
    data: []const u8,
    value: u64 = 0,

    // Only for CRC-bearing leaf chunks, never for parents with nested chunks.
    fn leaf(c: Chunk) Error![]const u8 {
        const body = c.data[0 .. c.data.len - 4];
        if (crc32(body) != int(u32, c.data[body.len..])) return error.InvalidCad;
        return body;
    }
};

// Short chunks carry a value instead of a length. Long lengths include
// any CRC trailer but not the header. Never read past the enclosing chunk.
fn next(rest: *[]const u8, wide: bool) Error!Chunk {
    const header: usize = if (wide) 12 else 8;
    if (rest.len < header) return error.InvalidCad;
    const code = int(u32, rest.*);
    const value: u64 = if (wide) int(u64, rest.*[4..]) else int(u32, rest.*[4..]);
    rest.* = rest.*[header..];
    if (code & 0x80000000 != 0) {
        if (code == end_table and value != 0) return error.InvalidCad;
        return .{ .code = code, .data = "", .value = value };
    }
    if (value > rest.len or (code & 0x8000 != 0 and value < 4)) return error.InvalidCad;
    const data = rest.*[0..@intCast(value)];
    rest.* = rest.*[data.len..];
    return .{ .code = code, .data = data };
}

/// Caller owns the returned top-down RGBA pixels. Only the start section
/// and properties are needed; do not scan arbitrary object data for images.
pub fn preview(gpa: std.mem.Allocator, bytes: []const u8) Error!mesh.Raster {
    const v = version(bytes) orelse return error.InvalidCad;
    if (v == 1 or (v > 5 and (v < 50 or v % 10 != 0))) return error.UnsupportedCad;
    const wide = v >= 50;
    var file = bytes[32..];
    if ((try next(&file, wide)).code != comment) return error.InvalidCad;
    const table = try next(&file, wide);
    if (table.code != properties) return error.UnsupportedCad;
    var records = table.data;
    var found: ?Chunk = null;
    while (true) {
        const record = try next(&records, wide);
        switch (record.code) {
            end_table => break,
            image, compressed_image => {
                if (found != null) return error.InvalidCad;
                found = record;
            },
            else => {},
        }
    }
    if (records.len != 0) return error.InvalidCad;
    return bitmap(gpa, found orelse return error.UnsupportedCad, wide);
}

fn bitmap(gpa: std.mem.Allocator, record: Chunk, wide: bool) Error!mesh.Raster {
    // ON_WindowsBitmap starts with BITMAPINFOHEADER, not a BMP file header.
    if (record.data.len < 40 + 4) return error.InvalidCad;
    const body = record.data[0 .. record.data.len - 4];
    const checksum = int(u32, record.data[body.len..]);
    if (int(u32, body) != 40) return error.UnsupportedCad;
    const w = int(i32, body[4..]);
    const h = int(i32, body[8..]);
    if (w <= 0 or h == 0 or int(u16, body[12..]) != 1) return error.InvalidCad;
    const width: usize = @intCast(w);
    const height: usize = @abs(h);
    if (width > (16 << 20) / height) return error.CadTooLarge;
    const bpp = int(u16, body[14..]);
    if ((bpp != 24 and bpp != 32) or int(u32, body[16..]) != 0 or int(u32, body[32..]) != 0) return error.UnsupportedCad;
    const step: usize = bpp / 8;
    const stride = std.mem.alignForward(usize, width * step, 4);
    const size = stride * height;
    const declared = int(u32, body[20..]);
    if (declared != 0 and declared != size) return error.InvalidCad;

    var data = body[40..];
    var owned: ?[]u8 = null;
    defer if (owned) |buf| gpa.free(buf);
    if (record.code == compressed_image) {
        // WriteCompressedBuffer: size, uncompressed CRC, storage method.
        if (data.len < 9 or int(u32, data) != size) return error.InvalidCad;
        const raw_crc = int(u32, data[4..]);
        const method = data[8];
        data = data[9..];
        switch (method) {
            0 => if (data.len != size or crc32(body) != checksum) return error.InvalidCad,
            1 => {
                // Nested chunks have their own CRC and are excluded from the parent's.
                if (crc32(body[0..49]) != checksum) return error.InvalidCad;
                const block = try next(&data, wide);
                if (block.code != anonymous or data.len != 0) return error.InvalidCad;
                const z = block.data[0 .. block.data.len - 4];
                if (z.len > size + (1 << 20) or crc32(z) != int(u32, block.data[z.len..])) return error.InvalidCad;
                const out = try gpa.alloc(u8, size);
                owned = out;
                const window = try gpa.alloc(u8, std.compress.flate.max_window_len);
                defer gpa.free(window);
                var input: std.Io.Reader = .fixed(z);
                var inflate = std.compress.flate.Decompress.init(&input, .zlib, window);
                inflate.reader.readSliceAll(out) catch return error.InvalidCad;
                var extra: [1]u8 = undefined;
                if ((inflate.reader.readSliceShort(&extra) catch return error.InvalidCad) != 0 or input.bufferedLen() != 0) return error.InvalidCad;
                data = out;
            },
            else => return error.UnsupportedCad,
        }
        if (crc32(data) != raw_crc) return error.InvalidCad;
    } else if (data.len != size or crc32(body) != checksum) return error.InvalidCad;

    const rgba = try gpa.alloc(u8, width * height * 4);
    for (0..height) |y| {
        const row = data[(if (h > 0) height - y - 1 else y) * stride ..];
        for (0..width) |x| {
            const p = row[x * step ..];
            // BI_RGB reserves the fourth byte; it isn't alpha.
            rgba[(y * width + x) * 4 ..][0..4].* = .{ p[2], p[1], p[0], 255 };
        }
    }
    return .{ .width = width, .height = height, .rgba = rgba };
}

const zeros: [19]u8 = @splat(0);
const start = magic ++ "       4" ++ "\x01\x00\x00\x00\x02\x00\x00\x00\x1a\x00";
const table_code = "\x14\x00\x00\x10";
const end = "\xff\xff\xff\xff" ++ zeros[0..4];
const dib = "\x28\x00\x00\x00\x01\x00\x00\x00\x02\x00\x00\x00\x01\x00\x18\x00" ++
    zeros[0..4] ++ "\x08" ++ zeros[0..19];
const pixels = "\xff\x00\x00\x00\x00\x00\xff\x00";
const raw = start ++ table_code ++ "\x44\x00\x00\x00" ++ "\x23\x80\x00\x20\x34\x00\x00\x00" ++ dib ++ pixels ++ "\xa6\x1a\x3a\x47" ++ end;

test "legacy DIB and stored compressed buffer respect row padding and bottom-up order" {
    const stored = start ++ table_code ++ "\x4d\x00\x00\x00" ++ "\x25\x80\x00\x20\x3d\x00\x00\x00" ++ dib ++
        "\x08\x00\x00\x00\xfd\x24\x4d\xd0\x00" ++ pixels ++ "\xc6\x11\x34\xd7" ++ end;
    for ([_][]const u8{ raw, stored }) |file| {
        try std.testing.expect(sniff(file));
        const r = try preview(std.testing.allocator, file);
        defer std.testing.allocator.free(r.rgba);
        try std.testing.expectEqualSlices(u8, "\xff\x00\x00\xff\x00\x00\xff\xff", r.rgba);
    }
}

test "wide archive with a short property and nested zlib bitmap" {
    const file = magic ++ "      80" ++ "\x01\x00\x00\x00" ++ zeros[0..8] ++ table_code ++ "\x78" ++ zeros[0..7] ++
        "\x26\x00\x00\xa0" ++ "\xff\xff\xff\xff\xff\xff\xff\xff" ++ "\x25\x80\x00\x20\x54" ++ zeros[0..7] ++
        dib[0..8] ++ "\x28" ++ dib[9..20] ++ "\xa0" ++ dib[21..] ++ "\xa0\x00\x00\x00\xcb\xa2\xbe\x57\x01" ++
        "\x00\x80\x00\x40\x13" ++ zeros[0..7] ++ "\x78\x9c\xfb\xcf\xc0\xc0\xf0\x7f\x10\x63\x00\xc4\x84\x27\xd9" ++
        "\x6b\x67\xa2\xe7\x23\x26\x83\xcc" ++ end ++ zeros[0..4];
    const r = try preview(std.testing.allocator, file);
    defer std.testing.allocator.free(r.rgba);
    try std.testing.expectEqual(160, r.rgba.len);
    for (0..40) |i| try std.testing.expectEqualSlices(u8, "\x00\x00\xff\xff", r.rgba[i * 4 ..][0..4]);
}

test "no geometry fallback, no scanning outside the table, no truncated or corrupt records" {
    const a = std.testing.allocator;
    var m = mesh.Mesh.init(a);
    defer m.deinit();
    try std.testing.expectError(error.InvalidCad, parse(&m, raw)); // properties alone: preview only, missing EOF
    try std.testing.expectError(error.UnsupportedCad, preview(a, start ++ table_code ++ "\x08\x00\x00\x00" ++ end ++ raw));
    for (0..raw.len) |i| try std.testing.expectError(error.InvalidCad, preview(a, raw[0..i]));
    var bad = raw.*;
    bad[bad.len - 13] ^= 1;
    try std.testing.expectError(error.InvalidCad, preview(a, &bad));
    bad = raw.*;
    bad[start.len + 8 + 4] = 0xff;
    try std.testing.expectError(error.InvalidCad, preview(a, &bad));
}

// Synthetic record fixtures, not files exported by Rhino. Cover the v4 and
// v80 chunk widths and class version 1.0 only. Other tables, plug-in data,
// mesh compression and attribute semantics are not exercised here.
const Fixture = struct {
    bytes: [2048]u8 = undefined,
    n: usize = 0,
    wide: bool,

    fn put(f: *Fixture, bytes: []const u8) void {
        @memcpy(f.bytes[f.n..][0..bytes.len], bytes);
        f.n += bytes.len;
    }

    fn word(f: *Fixture, value: u32) void {
        std.mem.writeInt(u32, f.bytes[f.n..][0..4], value, .little);
        f.n += 4;
    }

    fn header(f: *Fixture, code: u32, value: u32) void {
        f.word(code);
        f.word(value);
        if (f.wide) f.word(0);
    }

    fn begin(f: *Fixture, code: u32) usize {
        f.header(code, 0);
        return f.n;
    }

    fn finish(f: *Fixture, at: usize) void {
        const pos = at - @as(usize, if (f.wide) 8 else 4);
        std.mem.writeInt(u32, f.bytes[pos..][0..4], @intCast(f.n - at), .little);
    }

    fn checked(f: *Fixture, code: u32, data: []const u8) void {
        f.header(code, @intCast(data.len + 4));
        f.put(data);
        f.word(crc32(data));
    }

    fn entry(f: *Fixture, kind: u32, id: []const u8, data: []const u8) void {
        const r = f.begin(0x20008070);
        f.header(0x82000071, kind);
        const c = f.begin(0x00027ffa);
        f.checked(0x0002fffb, id);
        f.checked(0x0002fffc, data);
        f.header(0x80027fff, 0);
        f.finish(c);
        f.header(0x8200007f, 0);
        f.word(0);
        f.finish(r);
    }

    const zero = "\x00\x00\x00\x00\x00\x00\x00\x00";
    const one = "\x00\x00\x00\x00\x00\x00\xf0\x3f";
    const two = "\x00\x00\x00\x00\x00\x00\x00\x40";
    const three = "\x03\x00\x00\x00";
    const origin = zero ++ zero ++ zero;
    const x = one ++ zero ++ zero;
    const point_id = "\x1d\x1a\x10\xc3\x57\xf1\xd3\x11\xbf\xe7\x00\x10\x83\x01\x22\xf0";
    const line_id = "\xdb\xd4\xd7\x4e\x47\xe9\xd3\x11\xbf\xe5\x00\x10\x83\x01\x22\xf0";
    const poly_id = "\xe6\xd4\xd7\x4e\x47\xe9\xd3\x11\xbf\xe5\x00\x10\x83\x01\x22\xf0";
    const poly = "\x10" ++ three ++ origin ++ x ++ one ++ one ++ zero ++ three ++ zero ++ one ++ two ++ "\x02\x00\x00\x00";

    fn archive(f: *Fixture, id: []const u8, data: []const u8) []const u8 {
        f.put(if (f.wide) magic ++ "      80" else magic ++ "       4");
        f.header(1, 2);
        f.put("\x1a\x00");
        const props = f.begin(0x10000014);
        f.header(0xffffffff, 0);
        f.finish(props);
        const table = f.begin(0x10000013);
        f.entry(1, point_id, "\x10" ++ one ++ two ++ one);
        f.entry(4, line_id, "\x10" ++ origin ++ x ++ zero ++ two ++ three);
        f.entry(4, id, data);
        f.header(0xffffffff, 0);
        f.finish(table);
        f.header(0x7fff, if (f.wide) 8 else 4);
        f.word(@intCast(f.n + @as(usize, if (f.wide) 8 else 4)));
        if (f.wide) f.word(0);
        return f.bytes[0..f.n];
    }
};

test "synthetic 3DM v4/v80: point, 3D line and 2D polyline" {
    for ([_]bool{ false, true }) |wide| {
        var f = Fixture{ .wide = wide };
        const bytes = f.archive(Fixture.poly_id, Fixture.poly);
        var m = mesh.Mesh.init(std.testing.allocator);
        defer m.deinit();
        for (0..bytes.len) |i| try std.testing.expectError(error.InvalidCad, parse(&m, bytes[0..i]));
        try parse(&m, bytes);
        try std.testing.expectEqualSlices(mesh.Vec, &.{ .{ 1, 2, 1 }, .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 1, 1, 0 } }, m.points.items);
        try std.testing.expectEqual(4, m.lines.items.len);
        for (m.lines.items, [_][2]u32{ .{ 0, 0 }, .{ 1, 2 }, .{ 3, 4 }, .{ 4, 5 } }) |line, indices| try std.testing.expectEqual(indices, line.v);
        const raster = try m.render(std.testing.allocator, 64, 64);
        defer std.testing.allocator.free(raster.rgba);
    }
}

test "unknown or malformed later object rolls back the entire import" {
    var m = mesh.Mesh.init(std.testing.allocator);
    defer m.deinit();
    _ = try m.point(.{ 7, 8, 9 });
    var f = Fixture{ .wide = true };
    try std.testing.expectError(error.UnsupportedCad, parse(&m, f.archive(zeros[0..16], Fixture.poly)));
    f.n = 0;
    try std.testing.expectError(error.UnsupportedCad, parse(&m, f.archive(Fixture.poly_id, "\x20" ++ Fixture.poly[1..])));
    f.n = 0;
    try std.testing.expectError(error.InvalidCad, parse(&m, f.archive(Fixture.poly_id, Fixture.poly[0..100])));
    f.n = 0;
    var data = Fixture.poly.*;
    @memset(data[93..101], 0); // final parameter before its predecessor
    try std.testing.expectError(error.InvalidCad, parse(&m, f.archive(Fixture.poly_id, &data)));
    f.n = 0;
    const bytes = f.archive(Fixture.poly_id, Fixture.poly);
    f.bytes[std.mem.find(u8, bytes, Fixture.poly).? + 9] ^= 1;
    try std.testing.expectError(error.InvalidCad, parse(&m, bytes));
    try std.testing.expectEqual(1, m.points.items.len);
    try std.testing.expectEqual(0, m.lines.items.len);
}
