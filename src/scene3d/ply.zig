//! PLY 1.0. Decode into the scene arena; encoded bytes belong to the caller.
const std = @import("std");
const mesh = @import("mesh.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Words = std.mem.TokenIterator(u8, .any);
const Encoding = enum { ascii, binary_little_endian, binary_big_endian };
const Scalar = enum {
    char,
    uchar,
    short,
    ushort,
    int,
    uint,
    float,
    double,

    fn parse(s: []const u8) !Scalar {
        const aliases = [_][]const u8{ "int8", "uint8", "int16", "uint16", "int32", "uint32", "float32", "float64" };
        for (aliases, 0..) |name, i| if (eq(s, name)) return @fromBackingInt(@intCast(i));
        return std.meta.stringToEnum(Scalar, s) orelse error.InvalidPlyType;
    }
    fn integer(self: Scalar) bool {
        return self != .float and self != .double;
    }
    fn Type(comptime self: Scalar) type {
        return switch (self) {
            .char => i8,
            .uchar => u8,
            .short => i16,
            .ushort => u16,
            .int => i32,
            .uint => u32,
            .float => f32,
            .double => f64,
        };
    }
};
fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
fn next(w: *Words) ![]const u8 {
    return w.next() orelse error.InvalidPlyHeader;
}
fn line(data: *[]const u8) ![]const u8 {
    const n = std.mem.indexOfScalar(u8, data.*, '\n') orelse return error.InvalidPlyHeader;
    const s = std.mem.trimEnd(u8, data.*[0..n], "\r");
    data.* = data.*[n + 1 ..];
    return s;
}
const Body = struct {
    data: []const u8,
    format: Encoding,
    fn read(self: *Body, kind: Scalar) !f64 {
        const x = switch (kind) {
            inline else => |k| try self.number(k.Type()),
        };
        if (!std.math.isFinite(x)) return error.InvalidPlyNumber;
        return x;
    }
    fn number(self: *Body, comptime T: type) !f64 {
        const float = @typeInfo(T) == .float;
        var value: T = undefined;
        if (self.format == .ascii) {
            var tokens = std.mem.tokenizeAny(u8, self.data, " \r\n\t");
            const token = tokens.next() orelse return error.TruncatedPly;
            self.data = tokens.rest();
            if (std.mem.indexOfNone(u8, token, "0123456789+-.eE") != null) return error.InvalidPlyNumber;
            value = if (float) try std.fmt.parseFloat(T, token) else try std.fmt.parseInt(T, token, 10);
        } else {
            const n = @sizeOf(T);
            if (self.data.len < n) return error.TruncatedPly;
            const U = @Int(.unsigned, @bitSizeOf(T));
            value = @bitCast(std.mem.readInt(U, self.data[0..n], if (self.format == .binary_little_endian) .little else .big));
            self.data = self.data[n..];
        }
        return if (float) value else @floatFromInt(value);
    }
};
const Field = enum { x, y, z, s, t, red, green, blue, indices, skip };
const Property = struct { kind: Scalar, count: ?Scalar, field: Field };
const Element = struct {
    name: []const u8,
    count: usize,
    props: std.ArrayList(Property) = .empty,
    fn has(self: Element, field: Field) bool {
        for (self.props.items) |p| if (p.field == field) return true;
        return false;
    }
};
fn fieldFor(element: []const u8, name: []const u8) Field {
    if (eq(element, "vertex")) {
        if (eq(name, "u") or eq(name, "texture_u")) return .s;
        if (eq(name, "v") or eq(name, "texture_v")) return .t;
        const field = std.meta.stringToEnum(Field, name) orelse return .skip;
        return if (field == .indices) .skip else field;
    }
    if (eq(element, "face") and (eq(name, "vertex_indices") or eq(name, "vertex_index"))) return .indices;
    return .skip;
}
const channels = [_][]const u8{ "red", "green", "blue" };

pub fn decode(a: Allocator, bytes: []const u8) !mesh.Mesh {
    var data = bytes;
    if (!eq(try line(&data), "ply")) return error.InvalidPlyHeader;
    var fmt = std.mem.tokenizeAny(u8, try line(&data), " \t");
    if (!eq(try next(&fmt), "format")) return error.InvalidPlyHeader;
    const format = std.meta.stringToEnum(Encoding, try next(&fmt)) orelse return error.InvalidPlyHeader;
    if (!eq(try next(&fmt), "1.0") or fmt.next() != null) return error.InvalidPlyHeader;
    var elements: std.ArrayList(Element) = .empty;
    while (true) {
        var w = std.mem.tokenizeAny(u8, try line(&data), " \t");
        const key = try next(&w);
        if (eq(key, "comment") or eq(key, "obj_info")) continue;
        if (eq(key, "end_header")) {
            if (w.next() != null) return error.InvalidPlyHeader;
            break;
        } else if (eq(key, "element")) {
            const name = try next(&w);
            const token = try next(&w);
            if (std.mem.indexOfNone(u8, token, "0123456789") != null) return error.InvalidPlyHeader;
            const count = try std.fmt.parseInt(usize, token, 10);
            if (count > 4_000_000 or elements.items.len >= 64) return error.MeshTooLarge;
            for (elements.items) |el| if (eq(el.name, name)) return error.InvalidPlyHeader;
            try elements.append(a, .{ .name = name, .count = count });
        } else if (eq(key, "property")) {
            if (elements.items.len == 0) return error.InvalidPlyHeader;
            const el = &elements.items[elements.items.len - 1];
            if (el.props.items.len >= 256) return error.InvalidPlyHeader;
            const first = try next(&w);
            const count = if (eq(first, "list")) try Scalar.parse(try next(&w)) else null;
            if (count != null and !count.?.integer()) return error.InvalidPlyType;
            const kind = try Scalar.parse(if (count != null) try next(&w) else first);
            const field = fieldFor(el.name, try next(&w));
            if (field != .skip and (el.has(field) or (field == .indices) != (count != null))) return error.InvalidPlyHeader;
            if (field == .indices and !kind.integer()) return error.InvalidPlyType;
            try el.props.append(a, .{ .kind = kind, .count = count, .field = field });
        } else return error.InvalidPlyHeader;
        if (w.next() != null) return error.InvalidPlyHeader;
    }
    var body: Body = .{ .format = format, .data = data };
    var vertices: []mesh.Vec = &.{};
    var faces: []mesh.Face = &.{};
    var tex: ?[]mesh.UV = null;
    var colors: [3][]f64 = .{ &.{}, &.{}, &.{} };
    var corners: usize = 0;
    for (elements.items) |el| {
        if (el.count == 0) continue;
        if (el.props.items.len == 0) return error.InvalidPlyHeader;
        if (el.count > body.data.len / el.props.items.len) return error.TruncatedPly;
        if (eq(el.name, "vertex")) {
            if (!el.has(.x) or !el.has(.y) or !el.has(.z) or el.has(.s) != el.has(.t) or el.has(.red) != el.has(.green) or el.has(.red) != el.has(.blue)) return error.InvalidPlyHeader;
            vertices = try a.alloc(mesh.Vec, el.count);
            if (el.has(.s)) tex = try a.alloc(mesh.UV, el.count);
            if (el.has(.red)) for (&colors) |*c| {
                c.* = try a.alloc(f64, el.count);
            };
        } else if (eq(el.name, "face")) {
            if (!el.has(.indices)) return error.InvalidPlyHeader;
            faces = try a.alloc(mesh.Face, el.count);
        }
        for (0..el.count) |row| for (el.props.items) |p| {
            if (p.count) |count| {
                const size = try body.read(count);
                if (size < 0 or size > 16_000_000) return error.InvalidPlyList;
                const n: usize = @intFromFloat(size);
                if (n > body.data.len) return error.TruncatedPly;
                if (p.field == .indices) {
                    corners += n;
                    if (n < 3 or corners > 16_000_000) return error.InvalidFace;
                    const face = try a.alloc(u32, n);
                    for (face) |*idx| {
                        const value = try body.read(p.kind);
                        if (value < 0) return error.InvalidFace;
                        idx.* = @intFromFloat(value);
                    }
                    faces[row] = face;
                } else {
                    for (0..n) |_| _ = try body.read(p.kind);
                }
                continue;
            }
            const x = try body.read(p.kind);
            const i = @backingInt(p.field);
            switch (p.field) {
                .x, .y, .z => vertices[row][i] = x,
                .s, .t => tex.?[row][i - @backingInt(Field.s)] = x,
                .red, .green, .blue => {
                    const v = switch (p.kind) {
                        .uchar => x / 255,
                        .ushort => x / 65535,
                        .float, .double => x,
                        else => return error.InvalidPlyType,
                    };
                    if (v < 0 or v > 1) return error.InvalidColor;
                    colors[i - @backingInt(Field.red)][row] = v;
                },
                .indices => unreachable,
                .skip => {},
            }
        };
    }
    if (vertices.len == 0) return error.EmptyMesh;
    if ((if (format == .ascii) std.mem.trim(u8, body.data, " \t\r\n") else body.data).len != 0) return error.TrailingPlyData;
    var result: mesh.Mesh = .{ .vertices = vertices, .faces = faces };
    if (colors[0].len != 0) {
        const attrs = try a.alloc(mesh.Attribute, 3);
        for (attrs, channels, colors) |*attr, name, values| attr.* = .{ .name = name, .domain = .point, .values = values };
        result.attributes = attrs;
    }
    if (tex) |uv| {
        const loops = try a.alloc(mesh.UV, corners);
        var pos: usize = 0;
        for (faces) |face| for (face) |idx| {
            if (idx >= uv.len) return error.InvalidFace;
            loops[pos] = uv[idx];
            pos += 1;
        };
        result.uvs = loops;
    }
    return mesh.validate(a, result);
}

pub fn encode(a: Allocator, m: mesh.Mesh) ![]const u8 {
    return write(a, m, false);
}
pub fn encodeAscii(a: Allocator, m: mesh.Mesh) ![]const u8 {
    return write(a, m, true);
}
const Point = struct { source: u32, uv: ?mesh.UV = null };
fn putFloat(w: *Writer, x: f64, ascii: bool, space: bool) !void {
    const f: f32 = @floatCast(x);
    if (!std.math.isFinite(f)) return error.InvalidPlyNumber;
    if (ascii) {
        if (space) try w.writeByte(' ');
        try w.print("{d}", .{f});
    } else try w.writeInt(u32, @bitCast(f), .little);
}
fn write(a: Allocator, m: mesh.Mesh, ascii: bool) ![]const u8 {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const tmp = arena.allocator();
    _ = try mesh.validate(tmp, m);
    if (m.vertices.len == 0) return error.EmptyMesh;
    var colors: [3][]const f64 = .{ &.{}, &.{}, &.{} };
    var rgb: usize = 0;
    for (m.attributes orelse &.{}) |attr| for (channels, 0..) |name, i| {
        if (attr.domain == .point and eq(attr.name, name)) {
            colors[i] = attr.values;
            rgb += 1;
        }
    };
    if (rgb != 0 and rgb != 3) return error.InvalidColor;
    var points: std.ArrayList(Point) = .empty;
    try points.ensureTotalCapacity(tmp, m.vertices.len);
    for (0..m.vertices.len) |i| points.appendAssumeCapacity(.{ .source = @intCast(i) });
    var indices: std.ArrayList(u32) = .empty;
    var seams: std.AutoHashMapUnmanaged([3]u64, u32) = .empty;
    for (m.faces) |face| {
        if (face.len > 255) return error.FaceTooLarge;
        for (face) |idx| {
            var mapped = idx;
            if (m.uvs) |loops| {
                const uv = loops[indices.items.len];
                if (points.items[idx].uv == null) points.items[idx].uv = uv;
                if (!std.mem.eql(f64, &points.items[idx].uv.?, &uv)) {
                    const entry = try seams.getOrPut(tmp, .{ idx, @bitCast(uv[0]), @bitCast(uv[1]) });
                    if (!entry.found_existing) {
                        if (points.items.len >= 4_000_000) return error.MeshTooLarge;
                        entry.value_ptr.* = @intCast(points.items.len);
                        try points.append(tmp, .{ .source = idx, .uv = uv });
                    }
                    mapped = entry.value_ptr.*;
                }
            }
            try indices.append(tmp, mapped);
        }
    }
    var out = Writer.Allocating.init(a);
    defer out.deinit();
    const w = &out.writer;
    try w.print("ply\nformat {s} 1.0\nelement vertex {d}\nproperty float x\nproperty float y\nproperty float z\n", .{ if (ascii) "ascii" else "binary_little_endian", points.items.len });
    if (m.uvs != null) try w.writeAll("property float s\nproperty float t\n");
    if (rgb == 3) for (channels) |name| try w.print("property uchar {s}\n", .{name});
    if (m.faces.len > 0) try w.print("element face {d}\nproperty list uchar uint vertex_indices\n", .{m.faces.len});
    try w.writeAll("end_header\n");
    for (points.items) |point| {
        for (m.vertices[point.source], 0..) |x, i| try putFloat(w, x, ascii, i != 0);
        if (m.uvs != null) for (point.uv orelse mesh.UV{ 0, 0 }) |x| try putFloat(w, x, ascii, true);
        if (rgb == 3) for (colors) |channel| {
            const value = channel[point.source];
            if (value < 0 or value > 1) return error.InvalidColor;
            const byte: u8 = @intFromFloat(@round(value * 255));
            if (ascii) try w.print(" {d}", .{byte}) else try w.writeByte(byte);
        };
        if (ascii) try w.writeByte('\n');
    }
    var offset: usize = 0;
    for (m.faces) |face| {
        if (ascii) try w.print("{d}", .{face.len}) else try w.writeByte(@intCast(face.len));
        for (indices.items[offset..][0..face.len]) |i| {
            if (ascii) try w.print(" {d}", .{i}) else try w.writeInt(u32, i, .little);
        }
        if (ascii) try w.writeByte('\n');
        offset += face.len;
    }
    return out.toOwnedSlice();
}

test "colored quad and UV seam round trip in both encodings" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = try decode(a, "ply\nformat ascii 1.0\nelement vertex 4\nproperty uchar blue\nproperty float y\nproperty float x\nproperty float z\nproperty uchar red\nproperty uchar green\nelement face 2\nproperty list uchar int vertex_indices\nend_header\n0 0 0 0 255 1\n0 0 1 0 0 0\n0 1 1 0 0 0\n0 1 0 0 0 0\n4 0 1 2 3\n3 0 2 3\n");
    var input = m;
    input.uvs = &.{ .{ 0, 0 }, .{ 1, 0 }, .{ 1, 1 }, .{ 0, 1 }, .{ 0.5, 0 }, .{ 1, 1 }, .{ 0, 1 } };
    for ([_]bool{ false, true }) |ascii| {
        const bytes = if (ascii) try encodeAscii(std.testing.allocator, input) else try encode(std.testing.allocator, input);
        defer std.testing.allocator.free(bytes);
        const copy = try decode(a, bytes);
        try std.testing.expectEqual(5, copy.vertices.len);
        try std.testing.expectEqualSlices(u32, m.faces[0], copy.faces[0]);
        try std.testing.expectEqualSlices(u32, &.{ 4, 2, 3 }, copy.faces[1]);
        try std.testing.expectEqualSlices(mesh.UV, input.uvs.?, copy.uvs.?);
        try std.testing.expectEqual(1.0, copy.attributes.?[0].values[4]);
        try std.testing.expectEqual(1.0 / 255.0, copy.attributes.?[1].values[0]);
    }
}
const xyz = "element vertex 1\nproperty float x\nproperty float y\nproperty float z\n";
test "big endian point, unknown list, binary roundtrip" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = try decode(a, "ply\r\nformat binary_big_endian 1.0\n" ++ xyz ++ "property list uchar short extras\nend_header\n\x3f\x80\x00\x00" ++ "\x00\x00\x00\x00\x00\x00\x00\x00" ++ "\x01\x00\x01");
    const copy = try decode(a, try encode(a, m));
    try std.testing.expectEqual(mesh.Vec{ 1, 0, 0 }, copy.vertices[0]);
    try std.testing.expectEqual(0, copy.faces.len);
}
test "reject invalid headers, malformed lists, truncation and trailing data" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const header = "ply\nformat ascii 1.0\n" ++ xyz;
    const face = header ++ "element face 1\nproperty list int int vertex_indices\nend_header\n0 1 2\n";
    try std.testing.expectError(error.InvalidPlyHeader, decode(a, header ++ "property float x\nend_header\n0 0 0 1"));
    try std.testing.expectError(error.InvalidPlyList, decode(a, face ++ "-1"));
    try std.testing.expectError(error.InvalidFace, decode(a, face ++ "3 0 1 2"));
    try std.testing.expectError(error.TruncatedPly, decode(a, face ++ "3 0"));
    try std.testing.expectError(error.TrailingPlyData, decode(a, header ++ "end_header\n0 0 0 1"));
    try std.testing.expectError(error.TruncatedPly, decode(a, "ply\nformat binary_little_endian 1.0\n" ++ xyz ++ "end_header\n123456789"));
}
