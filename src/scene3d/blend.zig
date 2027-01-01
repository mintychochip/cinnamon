//! Independent, template-based Blender 5.0.1 mesh profile. The file's SDNA supplies
//! field offsets; serialized pointer tokens are keys, never host addresses.
const std = @import("std");
const mesh = @import("mesh.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const header = "BLENDER17-01v0500";

fn eq(a: Bytes, b: Bytes) bool {
    return std.mem.eql(u8, a, b);
}

const Cursor = struct {
    rest: Bytes,

    fn take(c: *Cursor, n: usize) !Bytes {
        if (n > c.rest.len) return error.TruncatedBlend;
        defer c.rest = c.rest[n..];
        return c.rest[0..n];
    }

    fn int(c: *Cursor, comptime T: type) !T {
        return std.mem.readInt(T, (try c.take(@sizeOf(T)))[0..@sizeOf(T)], .little);
    }

    fn tag(c: *Cursor, s: Bytes) !void {
        if (!eq(try c.take(s.len), s)) return error.InvalidSDNA;
    }

    fn strings(c: *Cursor, a: Allocator, label: Bytes) ![]Bytes {
        try c.tag(label);
        const n = try c.int(u32);
        if (n > 65536 or n > c.rest.len) return error.InvalidSDNA;
        const items = try a.alloc(Bytes, n);
        for (items) |*item| {
            const end = std.mem.indexOfScalar(u8, c.rest, 0) orelse return error.InvalidSDNA;
            if (end == 0 or end > 256) return error.InvalidSDNA;
            item.* = (try c.take(end + 1))[0..end];
        }
        _ = try c.take(c.rest.len % 4);
        return items;
    }

    fn block(c: *Cursor) !Block {
        const code = try c.take(4);
        const index = try c.int(u32);
        const address = try c.int(u64);
        const len = try c.int(u64);
        const count = try c.int(u64);
        if (len > c.rest.len or count > std.math.maxInt(u32)) return error.InvalidBlock;
        return .{ .code = code, .index = index, .address = address, .count = @intCast(count), .data = try c.take(@intCast(len)) };
    }
};

const Block = struct { code: Bytes, index: u32, address: u64, count: usize, data: Bytes, offset: usize = 0 };
const Field = struct { offset: usize, len: usize, kind: Bytes };
const Layout = struct {
    index: usize,
    size: usize,
    fields: std.StringHashMapUnmanaged(Field) = .empty,

    fn get(l: Layout, data: Bytes, key: Bytes, kind: Bytes) !Bytes {
        const f = l.fields.get(key) orelse return error.UnsupportedSDNA;
        if (!eq(f.kind, kind) or data.len != l.size) return error.InvalidSDNA;
        return data[f.offset..][0..f.len];
    }

    fn num(l: Layout, data: Bytes, key: Bytes, comptime T: type) !T {
        const kind = if (key[0] == '*') "" else switch (T) {
            u8 => "int8_t",
            u16 => "short",
            u32 => "int",
            u64 => "int64_t",
            else => unreachable,
        };
        const field = try l.get(data, key, kind);
        if (field.len != @sizeOf(T)) return error.InvalidSDNA;
        return std.mem.readInt(T, field[0..@sizeOf(T)], .little);
    }

    fn check(l: Layout, b: Block, count: usize) !Bytes {
        if (b.index != l.index or b.count != count or b.data.len != count * l.size) return error.InvalidBlock;
        return b.data;
    }
};

const Schema = struct {
    layouts: std.StringHashMapUnmanaged(Layout) = .empty,

    fn layout(s: Schema, key: Bytes) !Layout {
        return s.layouts.get(key) orelse error.UnsupportedSDNA;
    }

    fn parse(a: Allocator, data: Bytes) !Schema {
        if (data.len % 4 != 0 or data.len > 4 << 20) return error.InvalidSDNA;
        var c = Cursor{ .rest = data };
        try c.tag("SDNA");
        const names = try c.strings(a, "NAME");
        const types = try c.strings(a, "TYPE");
        try c.tag("TLEN");
        const sizes = try a.alloc(u16, types.len);
        for (sizes) |*size| size.* = try c.int(u16);
        _ = try c.take(c.rest.len % 4);
        try c.tag("STRC");
        const n = try c.int(u32);
        if (n > types.len) return error.InvalidSDNA;
        var schema = Schema{};
        for (0..n) |i| {
            const t = try c.int(u16);
            const fields = try c.int(u16);
            if (t >= types.len) return error.InvalidSDNA;
            const wanted = for ([_]Bytes{ "Mesh", "ID", "AttributeStorage", "Attribute", "AttributeArray" }) |key| {
                if (eq(types[t], key)) break true;
            } else false;
            var l = Layout{ .size = sizes[t], .index = i };
            var offset: usize = 0;
            for (0..fields) |_| {
                const typ = try c.int(u16);
                const name = try c.int(u16);
                if (typ >= types.len or name >= names.len) return error.InvalidSDNA;
                if (!wanted) continue;
                const decl = names[name];
                const ptr = decl[0] == '*' or std.mem.startsWith(u8, decl, "(*");
                var len: usize = if (ptr) 8 else sizes[typ];
                var dims = std.mem.splitScalar(u8, decl, '[');
                const key = dims.first();
                while (dims.next()) |dim| {
                    if (dim.len < 2 or dim[dim.len - 1] != ']') return error.InvalidSDNA;
                    const count = std.fmt.parseInt(u16, dim[0 .. dim.len - 1], 10) catch return error.InvalidSDNA;
                    len *= count;
                    if (len > l.size) return error.InvalidSDNA;
                }
                if (len == 0 or offset + len > l.size or l.fields.contains(key)) return error.InvalidSDNA;
                try l.fields.put(a, key, .{ .offset = offset, .len = len, .kind = if (ptr) "" else types[typ] });
                offset += len;
            }
            if (wanted) {
                if (offset != l.size or i == 0 or schema.layouts.contains(types[t])) return error.InvalidSDNA;
                try schema.layouts.put(a, types[t], l);
            }
        }
        if (c.rest.len != 0) return error.InvalidSDNA;
        return schema;
    }
};

fn text(bytes: Bytes) !Bytes {
    const end = std.mem.indexOfScalar(u8, bytes, 0) orelse return error.InvalidBlendName;
    if (end == 0 or end > 257 or !std.unicode.utf8ValidateSlice(bytes[0..end])) return error.InvalidBlendName;
    return bytes[0..end];
}

// DATA addresses can repeat across different IDs. Only index the contiguous
// DATA records following the selected ME block.
const Records = struct {
    map: std.AutoHashMapUnmanaged(u64, Block) = .empty,

    fn lookup(r: Records, ptr: u64) !Block {
        return r.map.get(ptr) orelse error.InvalidBlendPointer;
    }

    fn raw(r: Records, ptr: u64, len: ?usize) !Bytes {
        const b = try r.lookup(ptr);
        if (b.index != 0 or b.count != 1 or (len != null and b.data.len != len.?)) return error.InvalidBlock;
        return b.data;
    }

    fn string(r: Records, ptr: u64) !Bytes {
        const b = try r.raw(ptr, null);
        if (b.len > 258) return error.InvalidBlendName;
        return text(b);
    }
};

const Channel = struct {
    name: Bytes,
    kind: u16,
    domain: u8,
    count: usize,
    stride: usize,
    bytes: ?Bytes = null,
    offset: usize = 0,

    fn values(ch: Channel) !Cursor {
        return .{ .rest = ch.bytes orelse if (ch.count == 0) "" else return error.MissingBlendAttribute };
    }
};

const Parsed = struct { value: mesh.Mesh, positions: usize, uvs: usize };

fn geometry(a: Allocator, dna: Schema, data: Bytes, r: Records) !Parsed {
    const m = try dna.layout("Mesh");
    const nv = try m.num(data, "totvert", u32);
    const ne = try m.num(data, "totedge", u32);
    const nf = try m.num(data, "totpoly", u32);
    const nc = try m.num(data, "totloop", u32);
    if (nv > 4_000_000 or ne > 16_000_000 or nf > 4_000_000 or nc > 16_000_000) return error.MeshTooLarge;
    if (nc < nf * 3 or (nf == 0 and nc != 0)) return error.InvalidFace;
    const active = try m.num(data, "*active_uv_map_attribute", u64);
    const uv_name = if (active != 0) try r.string(active) else "";
    var channels = [_]Channel{
        .{ .name = "position", .kind = 7, .domain = 0, .count = nv, .stride = 12 },
        .{ .name = ".edge_verts", .kind = 4, .domain = 1, .count = ne, .stride = 8 },
        .{ .name = ".corner_vert", .kind = 3, .domain = 3, .count = nc, .stride = 4 },
        .{ .name = ".corner_edge", .kind = 3, .domain = 3, .count = nc, .stride = 4 },
        .{ .name = uv_name, .kind = 6, .domain = 3, .count = nc, .stride = 8 },
    };
    const storage = try dna.layout("AttributeStorage");
    const attrs = try m.get(data, "attribute_storage", "AttributeStorage");
    const n = try storage.num(attrs, "dna_attributes_num", u32);
    if (n > 65536) return error.TooManyAttributes;
    const attr = try dna.layout("Attribute");
    const array = try dna.layout("AttributeArray");
    if (n != 0) {
        const entries = try attr.check(try r.lookup(try storage.num(attrs, "*dna_attributes", u64)), n);
        for (0..n) |i| {
            const entry = entries[i * attr.size ..][0..attr.size];
            const key = try r.string(try attr.num(entry, "*name", u64));
            for (&channels) |*ch| {
                if (!eq(key, ch.name) or ch.count == 0) continue;
                if (ch.bytes != null or try attr.num(entry, "storage_type", u8) != 0 or
                    try attr.num(entry, "domain", u8) != ch.domain or try attr.num(entry, "data_type", u16) != ch.kind)
                    return error.UnsupportedBlendAttribute;
                const values = try array.check(try r.lookup(try attr.num(entry, "*data", u64)), 1);
                if (try array.num(values, "size", u64) != ch.count) return error.InvalidBlock;
                const ptr = try array.num(values, "*data", u64);
                ch.bytes = try r.raw(ptr, ch.count * ch.stride);
                ch.offset = (try r.lookup(ptr)).offset;
                for (channels) |other| {
                    if (other.offset == ch.offset and !eq(ch.name, other.name)) return error.InvalidBlendPointer;
                }
            }
        }
    }
    var positions = try channels[0].values();
    var pairs = try channels[1].values();
    var corners = try channels[2].values();
    var boundaries = try channels[3].values();
    const vertices = try a.alloc(mesh.Vec, nv);
    for (vertices) |*v| for (v) |*x| {
        x.* = @as(f32, @bitCast(try positions.int(u32)));
    };
    const edges = try a.alloc(mesh.Edge, ne);
    for (edges) |*e| e.* = .{ try pairs.int(u32), try pairs.int(u32) };
    const loops = try a.alloc(u32, nc);
    for (loops) |*v| v.* = try corners.int(u32);
    const faces = try a.alloc(mesh.Face, nf);
    if (nf != 0) {
        const ptr = try m.num(data, "*poly_offset_indices", u64);
        const offset = (try r.lookup(ptr)).offset;
        for (channels) |ch| if (ch.offset == offset) return error.InvalidBlendPointer;
        var offsets = Cursor{ .rest = try r.raw(ptr, (nf + 1) * 4) };
        var start = try offsets.int(u32);
        if (start != 0) return error.InvalidFace;
        for (faces) |*face| {
            const end = try offsets.int(u32);
            if (end < start + 3 or end > nc) return error.InvalidFace;
            face.* = loops[start..end];
            for (start..end) |i| {
                const j = try boundaries.int(u32);
                if (j >= ne) return error.InvalidEdge;
                const x = loops[i];
                const y = loops[if (i + 1 < end) i + 1 else start];
                const e = edges[j];
                if (!(e[0] == x and e[1] == y) and !(e[0] == y and e[1] == x)) return error.InvalidEdge;
            }
            start = end;
        }
        if (start != nc) return error.InvalidFace;
    }
    var result = mesh.Mesh{ .vertices = vertices, .edges = edges, .faces = faces };
    if (active != 0 and nc != 0) {
        var coords = try channels[4].values();
        const uvs = try a.alloc(mesh.UV, nc);
        for (uvs) |*uv| for (uv) |*x| {
            x.* = @as(f32, @bitCast(try coords.int(u32)));
        };
        result.uvs = uvs;
    }
    result = try mesh.validate(a, result);
    if (result.edges.len != ne) return error.InvalidEdge;
    return .{ .value = result, .positions = channels[0].offset, .uvs = channels[4].offset };
}

const zstd_magic = "\x28\xb5\x2f\xfd";

// Blender writes concatenated frames followed by a skippable seek table.
fn unpack(a: Allocator, input: Bytes, limit: usize) !Bytes {
    if (!std.mem.startsWith(u8, input, zstd_magic)) return input;
    const zstd = std.compress.zstd;
    const window = try a.alloc(u8, zstd.default_window_len + zstd.block_size_max);
    defer a.free(window);
    var source = std.Io.Reader.fixed(input);
    var decoder = zstd.Decompress.init(&source, window, .{});
    return decoder.reader.allocRemaining(a, .limited(limit)) catch |err| switch (err) {
        error.StreamTooLong => error.BlendTooLarge,
        error.ReadFailed => error.InvalidBlendCompression,
        else => err,
    };
}

/// Returns arena-owned local mesh geometry. Null selects the first mesh ID.
pub fn decode(a: Allocator, input: Bytes, name: ?Bytes) !mesh.Mesh {
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const tmp = scratch.allocator();
    return (try parse(a, tmp, try unpack(tmp, input, 128 << 20), name)).value;
}

fn patch(out: []u8, values: anytype) !void {
    var pos: usize = 0;
    for (values) |v| for (v) |x| {
        if (!std.math.isFinite(x) or @abs(x) > std.math.floatMax(f32)) return error.InvalidBlendFloat;
        const f: f32 = @floatCast(x);
        std.mem.writeInt(u32, out[pos..][0..4], @bitCast(f), .little);
        pos += 4;
    };
}

/// Preserve every byte of the unpacked template except the selected mesh arrays.
pub fn encode(a: Allocator, template: Bytes, name: ?Bytes, m: mesh.Mesh) !Bytes {
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const tmp = scratch.allocator();
    const bytes = try unpack(tmp, template, 128 << 20);
    const parsed = try parse(tmp, tmp, bytes, name);
    const old = parsed.value;
    if (m.vertices.len != old.vertices.len or m.faces.len != old.faces.len) return error.BlendTopologyMismatch;
    for (m.faces, old.faces) |face, prev| {
        if (!std.mem.eql(u32, face, prev)) return error.BlendTopologyMismatch;
    }
    const validated = try mesh.validate(tmp, m);
    if (!std.mem.eql(mesh.Edge, old.edges, validated.edges)) return error.BlendTopologyMismatch;
    if ((m.uvs == null) != (old.uvs == null)) return error.BlendUVMismatch;
    const out = try a.dupe(u8, bytes);
    errdefer a.free(out);
    try patch(out[parsed.positions..], m.vertices);
    if (m.uvs) |uvs| try patch(out[parsed.uvs..], uvs);
    return out;
}

fn parse(a: Allocator, tmp: Allocator, bytes: Bytes, name: ?Bytes) !Parsed {
    if (!std.mem.startsWith(u8, bytes, header)) return error.UnsupportedBlendHeader;
    if (name) |key| if (key.len == 0 or key.len > 255 or std.mem.indexOfScalar(u8, key, 0) != null or !std.unicode.utf8ValidateSlice(key)) return error.InvalidBlendName;
    var c = Cursor{ .rest = bytes[header.len..] };
    var schema: ?Schema = null;
    while (true) {
        const b = try c.block();
        if (eq(b.code, "ENDB")) {
            if (c.rest.len != 0 or b.index != 0 or b.count != 0 or b.address != 0 or b.data.len != 0) return error.InvalidBlock;
            break;
        }
        if (eq(b.code, "DNA1")) {
            if (schema != null or b.index != 0 or b.count != 1) return error.InvalidSDNA;
            schema = try Schema.parse(tmp, b.data);
        }
    }
    const dna = schema orelse return error.InvalidSDNA;
    const m = try dna.layout("Mesh");
    const id = try dna.layout("ID");
    c.rest = bytes[header.len..];
    while (c.rest.len != 0) {
        const b = try c.block();
        if (!eq(b.code, "ME\x00\x00")) continue;
        const data = try m.check(b, 1);
        const base = try m.get(data, "id", "ID");
        const full = try text(try id.get(base, "name", "char"));
        if (full.len <= 2 or !eq(full[0..2], "ME")) return error.InvalidBlendName;
        if (name != null and !eq(full[2..], name.?)) continue;
        if (try id.num(base, "*lib", u64) != 0) return error.LinkedBlendMesh;
        var records = Records{};
        while (std.mem.startsWith(u8, c.rest, "DATA")) {
            var d = try c.block();
            d.offset = bytes.len - c.rest.len - d.data.len;
            if (d.address == 0 or records.map.contains(d.address)) return error.InvalidBlendPointer;
            if (records.map.count() >= 262144) return error.TooManyBlocks;
            try records.map.put(tmp, d.address, d);
        }
        return geometry(a, dna, data, records);
    }
    return error.BlendMeshNotFound;
}

test "bounded Zstandard decoding across frames and a skippable trailer" {
    const a = std.testing.allocator;
    const frame = zstd_magic ++ "\x20\x03\x19\x00\x00abc";
    const stream = frame ++ frame ++ "\x5e\x2a\x4d\x18\x01\x00\x00\x00!";
    const bytes = try unpack(a, stream, 7);
    defer a.free(bytes);
    try std.testing.expectEqualStrings("abcabc", bytes);
    try std.testing.expectError(error.BlendTooLarge, unpack(a, stream, 5));
    try std.testing.expectError(error.InvalidBlendCompression, unpack(a, stream[0 .. stream.len - 1], 7));
    try std.testing.expectError(error.InvalidBlendCompression, decode(a, frame[0 .. frame.len - 1], null));
}

test "reject unsupported header, malformed names and truncated records" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.UnsupportedBlendHeader, decode(a, "BLENDER17-01V0500", null));
    try std.testing.expectError(error.InvalidBlendName, decode(a, header, "Cube\x00"));
    try std.testing.expectError(error.TruncatedBlend, decode(a, header ++ "DNA1", null));
    try std.testing.expectError(error.InvalidBlock, decode(a, header ++ "DNA1" ++ "\x00\x00\x00\x00" ++ "12345678" ++ "99999999" ++ "00000000", null));
}

test "Blender 5.0.1 transformed cube (generate with oracle/blend.py)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = std.Io.Dir.cwd().readFileAlloc(std.testing.io, "blend-fixture.blend", a, .limited(16 << 20)) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    const cube = try decode(a, bytes, "Cube");
    try std.testing.expectEqual(8, cube.vertices.len);
    try std.testing.expectEqual(12, cube.edges.len);
    try std.testing.expectEqual(6, cube.faces.len);
    try std.testing.expectEqual(24, cube.uvs.?.len);
    try std.testing.expectEqual(mesh.UV{ 0.375, 0 }, cube.uvs.?[0]);
    try std.testing.expectEqualSlices(u32, &.{ 0, 1, 3, 2 }, cube.faces[0]);
    var lo = cube.vertices[0];
    var hi = lo;
    for (cube.vertices) |v| for (0..3) |j| {
        lo[j] = @min(lo[j], v[j]);
        hi[j] = @max(hi[j], v[j]);
    };
    try std.testing.expectEqual(mesh.Vec{ 4, -4, 0 }, lo);
    try std.testing.expectEqual(mesh.Vec{ 6, 0, 6 }, hi);
    try std.testing.expectError(error.BlendMeshNotFound, decode(a, bytes, "FixtureObject"));
    try std.testing.expectEqualSlices(u8, bytes, try encode(a, bytes, null, cube));
    var changed = cube;
    const verts = try a.dupe(mesh.Vec, cube.vertices);
    const uvs = try a.dupe(mesh.UV, cube.uvs.?);
    changed.vertices = verts;
    changed.uvs = uvs;
    verts[0][0] += 2;
    uvs[0][1] = 0.5;
    const edited = try encode(a, bytes, "Cube", changed);
    const check = try decode(a, edited, "Cube");
    try std.testing.expectEqualSlices(mesh.Vec, verts, check.vertices);
    try std.testing.expectEqualSlices(mesh.UV, uvs, check.uvs.?);
    try std.testing.expectEqualSlices(u8, bytes, try encode(a, edited, "Cube", cube));
    verts[0][0] = 1e40;
    try std.testing.expectError(error.InvalidBlendFloat, encode(a, bytes, null, changed));
    changed = cube;
    changed.uvs = null;
    try std.testing.expectError(error.BlendUVMismatch, encode(a, bytes, null, changed));
    const faces = try a.dupe(mesh.Face, cube.faces);
    std.mem.swap(mesh.Face, &faces[0], &faces[1]);
    changed = cube;
    changed.faces = faces;
    try std.testing.expectError(error.BlendTopologyMismatch, encode(a, bytes, null, changed));
    var blocks = Cursor{ .rest = bytes[header.len..] };
    while (blocks.rest.len != 0) {
        if (eq((try blocks.block()).code, "ME\x00\x00")) break;
    }
    while (blocks.rest.len != 0) {
        const start = bytes.len - blocks.rest.len;
        const b = try blocks.block();
        if (eq(b.code, "DATA") and eq(b.data, "position\x00")) {
            bytes[start + 8] ^= 1; // corrupt the address referenced by Attribute.name
            break;
        }
    } else return error.MissingBlendAttribute;
    try std.testing.expectError(error.InvalidBlendPointer, decode(a, bytes, null));
}
