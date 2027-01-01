//! Static glTF 2.0 scenes flattened into one mesh. One GLB BIN chunk,
//! embedded buffer or sibling .bin; dense float32 POSITION and TEXCOORD_0,
//! optional unsigned 8/16/32-bit indices. Ignore shading and metadata.
//! Convert Y-up to Z-up on import, flip texture V and split UV seams on export.
const std = @import("std");
const mesh = @import("mesh.zig");
const Allocator = std.mem.Allocator;
const Mesh = mesh.Mesh;
const prefix = "data:application/octet-stream;base64,";
const base64 = std.base64.standard;
const eq = std.mem.eql;

const View = struct {
    buffer: u32 = 0,
    byteOffset: u32 = 0,
    byteLength: u32,
    byteStride: ?u32 = null,
};
const Accessor = struct {
    bufferView: u32,
    byteOffset: u32 = 0,
    componentType: u32,
    count: u32,
    type: []const u8,
    normalized: bool = false,
    sparse: ?std.json.Value = null,
    min: ?[]const f32 = null,
    max: ?[]const f32 = null,
};
const Primitive = struct {
    attributes: struct { POSITION: u32, TEXCOORD_0: ?u32 = null, TEXCOORD_1: ?u32 = null },
    indices: ?u32 = null,
    mode: u32 = 4,
    targets: ?std.json.Value = null,
};
const tr = @import("transform.zig");
const Node = struct {
    mesh: ?u32 = null,
    children: []const u32 = &.{},
    skin: ?u32 = null,
    weights: ?[]const f64 = null,
    extensions: ?struct { EXT_mesh_gpu_instancing: ?std.json.Value = null } = null,
    translation: ?mesh.Vec = null,
    scale: ?mesh.Vec = null,
    rotation: ?[4]f64 = null,
    matrix: ?[16]f64 = null,

    fn local(self: Node) !mesh.Matrix {
        if (self.skin != null or self.weights != null or (self.extensions != null and self.extensions.?.EXT_mesh_gpu_instancing != null)) return error.UnsupportedGltf;
        if (self.matrix) |values| {
            if (self.translation != null or self.rotation != null or self.scale != null) return error.InvalidNode;
            var m: mesh.Matrix = undefined;
            for (0..4) |r| for (0..4) |c| {
                m[r][c] = values[4 * c + r];
            };
            return tr.local(.{ .matrix = m });
        }
        return tr.local(.{ .location = self.translation orelse @splat(0), .scale = self.scale orelse @splat(1), .quaternion = if (self.rotation) |q| .{ q[3], q[0], q[1], q[2] } else null });
    }
};
const Document = struct {
    nodes: ?[]const Node = null,
    scene: ?u32 = null,
    scenes: ?[]const struct { nodes: []const u32 = &.{} } = null,
    animations: ?std.json.Value = null,
    skins: ?std.json.Value = null,
    asset: struct { version: []const u8 },
    meshes: []const struct { primitives: []const Primitive },
    buffers: []const struct { byteLength: u32, uri: ?[]const u8 = null },
    bufferViews: []const View,
    accessors: []const Accessor,
    extensionsRequired: ?[]const []const u8 = null,

    fn stream(self: Document, data: []const u8, index: u32, dims: u32) !Stream {
        if (index >= self.accessors.len) return error.InvalidAccessor;
        const ac = self.accessors[index];
        if (ac.bufferView >= self.bufferViews.len or ac.count == 0 or ac.sparse != null or ac.normalized) return error.InvalidAccessor;
        const view = self.bufferViews[ac.bufferView];
        const name: []const u8 = switch (dims) {
            1 => "SCALAR",
            2 => "VEC2",
            3 => "VEC3",
            else => unreachable,
        };
        if (!eq(u8, ac.type, name)) return error.InvalidAccessor;
        const size: u32 = if (dims == 1) switch (ac.componentType) {
            5121 => 1,
            5123 => 2,
            5125 => 4,
            else => return error.InvalidAccessor,
        } else if (ac.componentType == 5126) 4 else return error.InvalidAccessor;
        const width = dims * size;
        const stride = view.byteStride orelse width;
        if (view.byteStride != null and (dims == 1 or stride < width or stride > 252 or stride % 4 != 0)) return error.InvalidStride;
        if (view.buffer != 0 or view.byteOffset % size != 0 or ac.byteOffset % size != 0 or
            @as(u64, view.byteOffset) + view.byteLength > data.len or
            @as(u64, ac.byteOffset) + @as(u64, ac.count - 1) * stride + width > view.byteLength) return error.InvalidBufferView;
        return .{ .bytes = data[view.byteOffset + ac.byteOffset ..], .stride = stride, .count = ac.count };
    }
};
const Stream = struct {
    bytes: []const u8,
    stride: usize,
    count: usize,
    fn float(self: Stream, i: usize, j: usize) !f64 {
        const x: f32 = @bitCast(std.mem.readInt(u32, self.bytes[i * self.stride + j * 4 ..][0..4], .little));
        if (!std.math.isFinite(x)) return error.InvalidNumber;
        return x;
    }
    fn id(self: Stream, i: usize) !u32 {
        const p = self.bytes[i * self.stride ..];
        return switch (self.stride) {
            1 => if (p[0] == 255) error.InvalidIndex else p[0],
            2 => blk: {
                const value = std.mem.readInt(u16, p[0..2], .little);
                if (value == 65535) return error.InvalidIndex;
                break :blk value;
            },
            4 => std.mem.readInt(u32, p[0..4], .little),
            else => unreachable,
        };
    }
};
pub fn decode(a: Allocator, bytes: []const u8) !Mesh {
    return decodeScene(a, bytes, null);
}

pub const Source = struct { io: std.Io, dir: std.Io.Dir };
fn buffer(a: Allocator, uri: []const u8, size: u32, source: ?Source) ![]const u8 {
    for ([_][]const u8{ prefix, "data:application/gltf-buffer;base64," }) |p| {
        if (!std.mem.startsWith(u8, uri, p)) continue;
        const encoded = uri[p.len..];
        if (try base64.Decoder.calcSizeForSlice(encoded) != size) return error.InvalidBuffer;
        const data = try a.alloc(u8, size);
        try base64.Decoder.decode(data, encoded);
        return data;
    }
    const src = source orelse return error.UnsupportedUri;
    if (!std.mem.endsWith(u8, uri, ".bin") or uri[0] == '.' or std.mem.findAny(u8, uri, "/\\:\x00") != null) return error.UnsupportedUri;
    const file = try src.dir.openFile(src.io, uri, .{ .follow_symlinks = false });
    defer file.close(src.io);
    const stat = try file.stat(src.io);
    if (stat.kind != .file or stat.size != size or size > 128 << 20) return error.InvalidBuffer;
    var reader = file.reader(src.io, &.{});
    const data = try reader.interface.allocRemaining(a, .limited(size));
    if (data.len != size) return error.InvalidBuffer;
    return data;
}

pub fn decodeScene(a: Allocator, bytes: []const u8, source: ?Source) !Mesh {
    return decodeDocument(a, bytes, source, null);
}

fn word(bytes: []const u8) u32 {
    return std.mem.readInt(u32, bytes[0..4], .little);
}

fn chunk(rest: *[]const u8, tag: *const [4]u8) ![]const u8 {
    const b = rest.*;
    if (b.len < 8 or !eq(u8, b[4..8], tag)) return error.InvalidGlb;
    const len: usize = word(b);
    if (len % 4 != 0 or len > b.len - 8) return error.InvalidGlb;
    rest.* = b[8 + len ..];
    return b[8..][0..len];
}

pub fn decodeGlb(a: Allocator, bytes: []const u8) !Mesh {
    if (bytes.len < 12 or !eq(u8, bytes[0..4], "glTF") or word(bytes[4..]) != 2 or word(bytes[8..]) != bytes.len) return error.InvalidGlb;
    var rest = bytes[12..];
    const json = try chunk(&rest, "JSON");
    const bin = try chunk(&rest, "BIN\x00");
    if (rest.len != 0) return error.InvalidGlb;
    return decodeDocument(a, json, null, bin);
}

fn decodeDocument(a: Allocator, bytes: []const u8, source: ?Source, bin: ?[]const u8) !Mesh {
    const doc = try std.json.parseFromSliceLeaky(Document, a, bytes, .{ .ignore_unknown_fields = true });
    if (!eq(u8, doc.asset.version, "2.0") or doc.extensionsRequired != null or doc.buffers.len != 1 or doc.animations != null or doc.skins != null) return error.UnsupportedGltf;
    if (doc.meshes.len == 0) return error.EmptyMesh;
    const buf = doc.buffers[0];
    const data = if (bin) |b| blk: {
        if (buf.uri != null or b.len < buf.byteLength or b.len - buf.byteLength > 3 or !std.mem.allEqual(u8, b[buf.byteLength..], 0)) return error.InvalidBuffer;
        break :blk b[0..buf.byteLength];
    } else try buffer(a, buf.uri orelse return error.InvalidBuffer, buf.byteLength, source);
    var builder = Builder{ .a = a, .doc = doc, .data = data };
    const basis = mesh.Matrix{ .{ 1, 0, 0, 0 }, .{ 0, 0, -1, 0 }, .{ 0, 1, 0, 0 }, .{ 0, 0, 0, 1 } };
    if (doc.nodes) |nodes| {
        try builder.walk(nodes, basis);
    } else {
        // Preserve support for bare mesh documents without a scene graph.
        if (doc.scenes != null or doc.scene != null) return error.InvalidScene;
        for (0..doc.meshes.len) |id| try builder.addMesh(id, basis);
    }
    if (builder.faces.items.len == 0) return error.EmptyMesh;
    return mesh.validate(a, .{ .vertices = builder.vertices.items, .faces = builder.faces.items, .uvs = if (builder.uvs.items.len == 0) null else builder.uvs.items });
}

const Builder = struct {
    a: Allocator,
    doc: Document,
    data: []const u8,
    vertices: std.ArrayList(mesh.Vec) = .empty,
    faces: std.ArrayList(mesh.Face) = .empty,
    uvs: std.ArrayList(mesh.UV) = .empty,

    fn walk(self: *Builder, nodes: []const Node, basis: mesh.Matrix) !void {
        const child = try self.a.alloc(bool, nodes.len);
        @memset(child, false);
        for (nodes) |node| {
            if (node.mesh) |id| if (id >= self.doc.meshes.len) return error.InvalidNode;
            for (node.children) |id| {
                if (id >= nodes.len or child[id]) return error.InvalidNode;
                child[id] = true;
            }
        }
        var order: std.ArrayList(usize) = .empty;
        const selected = self.doc.scene orelse 0;
        if (self.doc.scenes) |scenes| {
            if (selected >= scenes.len) return error.InvalidScene;
            for (scenes) |scene| {
                for (scene.nodes) |id| {
                    if (id >= nodes.len or child[id]) return error.InvalidScene;
                    child[id] = true;
                }
                for (scene.nodes) |id| child[id] = false;
            }
            for (scenes[selected].nodes) |id| {
                try order.append(self.a, id);
                child[id] = true;
            }
        } else if (self.doc.scene != null) return error.InvalidScene;

        // Unique parents make root subtrees disjoint. Visit even unselected
        // trees to catch cycles without recursion or a nesting limit.
        const Entry = struct { id: usize, parent: mesh.Matrix };
        var stack: std.ArrayList(Entry) = .empty;
        var visited: usize = 0;
        const active_count = if (self.doc.scenes != null) order.items.len else nodes.len;
        for (child, 0..) |skip, root| if (!skip) {
            try order.append(self.a, root);
        };
        for (order.items, 0..) |root, index| {
            const active = index < active_count;
            try stack.append(self.a, .{ .id = root, .parent = basis });
            while (stack.pop()) |entry| {
                visited += 1;
                const node = nodes[entry.id];
                const world = tr.mul(entry.parent, try node.local());
                if (active) if (node.mesh) |id| try self.addMesh(id, world);
                var i = node.children.len;
                while (i != 0) {
                    i -= 1;
                    try stack.append(self.a, .{ .id = node.children[i], .parent = world });
                }
            }
        }
        if (visited != nodes.len) return error.InvalidNode;
    }

    fn addMesh(self: *Builder, id: usize, world: mesh.Matrix) !void {
        const primitives = self.doc.meshes[id].primitives;
        if (primitives.len == 0) return error.EmptyMesh;
        // Negative determinants reverse winding; reverse corner UVs with it.
        var det: f64 = 0;
        for (0..3) |i| {
            const j = (i + 1) % 3;
            const k = (i + 2) % 3;
            det += world[0][i] * (world[1][j] * world[2][k] - world[1][k] * world[2][j]);
        }
        if (!std.math.isFinite(det)) return error.InvalidNode;
        for (primitives) |p| try self.addPrimitive(p, world, det < 0);
    }

    fn addPrimitive(self: *Builder, p: Primitive, world: mesh.Matrix, reverse: bool) !void {
        if (p.mode != 4 or p.targets != null or p.attributes.TEXCOORD_1 != null) return error.UnsupportedGltf;
        const pos = try self.doc.stream(self.data, p.attributes.POSITION, 3);
        const tex = if (p.attributes.TEXCOORD_0) |id| try self.doc.stream(self.data, id, 2) else null;
        const indices = if (p.indices) |id| try self.doc.stream(self.data, id, 1) else null;
        const count = if (indices) |s| s.count else pos.count;
        if (count % 3 != 0 or (tex != null and tex.?.count != pos.count)) return error.InvalidCount;
        if (self.faces.items.len != 0 and (self.uvs.items.len == 0) != (tex == null)) return error.IncompatibleDomains;
        const base = self.vertices.items.len;
        if (count / 3 > 4_000_000 - self.faces.items.len or pos.count > 4_000_000 - base) return error.MeshTooLarge;
        const vertices = try self.vertices.addManyAsSlice(self.a, pos.count);
        for (vertices, 0..) |*v, i| v.* = tr.point(world, .{ try pos.float(i, 0), try pos.float(i, 1), try pos.float(i, 2) });
        const faces = try self.faces.addManyAsSlice(self.a, count / 3);
        const ids = try self.a.alloc(u32, count);
        const uv = if (tex != null) try self.uvs.addManyAsSlice(self.a, count) else null;
        for (faces, 0..) |*face, i| {
            face.* = ids[3 * i ..][0..3];
            for (0..3) |j| {
                const src = 3 * i + (if (reverse) 2 - j else j);
                const v = if (indices) |s| try s.id(src) else src;
                if (v >= pos.count) return error.InvalidIndex;
                ids[3 * i + j] = @intCast(base + v);
                if (tex) |t| uv.?[3 * i + j] = .{ try t.float(v, 0), 1 - try t.float(v, 1) };
            }
        }
    }
};

fn narrow(x: f64) !f32 {
    const y: f32 = @floatCast(x);
    if (!std.math.isFinite(y)) return error.FloatOverflow;
    return y;
}
fn put(bytes: []u8, offset: usize, value: u32) void {
    std.mem.writeInt(u32, bytes[offset..][0..4], value, .little);
}
pub fn encode(a: Allocator, w: *std.Io.Writer, m: Mesh, triangles: u32) !void {
    return writeDocument(a, w, m, triangles, false);
}

pub fn encodeGlb(a: Allocator, w: *std.Io.Writer, m: Mesh, triangles: u32) !void {
    return writeDocument(a, w, m, triangles, true);
}

fn writeDocument(a: Allocator, w: *std.Io.Writer, m: Mesh, triangles: u32, binary: bool) !void {
    if (triangles > 4_000_000) return error.MeshTooLarge;
    const ids = try a.alloc(u32, triangles * 3);
    var positions: std.ArrayList(mesh.Vec) = .empty;
    var tex: std.ArrayList([2]f32) = .empty;
    var splits: std.AutoHashMapUnmanaged([3]u32, u32) = .empty;
    var corner: usize = 0;
    var offset: usize = 0;
    for (m.faces) |face| {
        var first: u32 = undefined;
        var prev: u32 = undefined;
        for (face, 0..) |v, j| {
            var id = v;
            if (m.uvs) |uvs| {
                const uv = uvs[corner];
                const st = [2]f32{ try narrow(uv[0]), try narrow(1 - uv[1]) };
                const entry = try splits.getOrPut(a, .{ v, @bitCast(st[0]), @bitCast(st[1]) });
                if (!entry.found_existing) {
                    if (positions.items.len >= 4_000_000) return error.MeshTooLarge;
                    entry.value_ptr.* = @intCast(positions.items.len);
                    try positions.append(a, m.vertices[v]);
                    try tex.append(a, st);
                }
                id = entry.value_ptr.*;
            }
            if (j == 0) first = id;
            if (j >= 2) {
                ids[offset..][0..3].* = .{ first, prev, id };
                offset += 3;
            }
            prev = id;
            corner += 1;
        }
    }
    const points = if (m.uvs == null) m.vertices else positions.items;
    const n: u32 = @intCast(points.len);
    const index_size = triangles * 12;
    const tex_offset = 12 * n + index_size;
    const size = tex_offset + if (m.uvs != null) 8 * n else 0;
    const data = try a.alloc(u8, size);
    var min: [3]f32 = @splat(std.math.inf(f32));
    var max: [3]f32 = @splat(-std.math.inf(f32));
    for (points, 0..) |p, i| {
        for (mesh.Vec{ p[0], p[2], -p[1] }, 0..) |x, j| {
            const y = try narrow(x);
            min[j] = @min(min[j], y);
            max[j] = @max(max[j], y);
            put(data, 12 * i + 4 * j, @bitCast(y));
        }
    }
    for (ids, 0..) |id, i| put(data, 12 * n + 4 * i, id);
    for (tex.items, 0..) |st, i| for (st, 0..) |x, j| {
        put(data, tex_offset + 8 * i + 4 * j, @bitCast(x));
    };
    const uri: ?[]const u8 = if (binary) null else blk: {
        const s = try a.alloc(u8, prefix.len + base64.Encoder.calcSize(size));
        @memcpy(s[0..prefix.len], prefix);
        _ = base64.Encoder.encode(s[prefix.len..], data);
        break :blk s;
    };
    const views = [_]View{
        .{ .byteLength = 12 * n },
        .{ .byteOffset = 12 * n, .byteLength = index_size },
        .{ .byteOffset = tex_offset, .byteLength = 8 * n },
    };
    const accessors = [_]Accessor{
        .{ .bufferView = 0, .componentType = 5126, .count = n, .type = "VEC3", .min = &min, .max = &max },
        .{ .bufferView = 1, .componentType = 5125, .count = triangles * 3, .type = "SCALAR" },
        .{ .bufferView = 2, .componentType = 5126, .count = n, .type = "VEC2" },
    };
    const len: usize = if (m.uvs != null) 3 else 2;
    const primitive = Primitive{ .attributes = .{ .POSITION = 0, .TEXCOORD_0 = if (m.uvs != null) 2 else null }, .indices = 1 };
    var json = std.Io.Writer.Allocating.init(a);
    try std.json.Stringify.value(.{
        .asset = .{ .version = "2.0" },
        .scene = 0,
        .scenes = .{.{ .nodes = .{0} }},
        .nodes = .{.{ .mesh = 0 }},
        .meshes = .{.{ .primitives = .{primitive} }},
        .buffers = .{.{ .byteLength = size, .uri = uri }},
        .bufferViews = views[0..len],
        .accessors = accessors[0..len],
    }, .{ .emit_null_optional_fields = false }, if (binary) &json.writer else w);
    if (!binary) return;
    const padded: u32 = @intCast(std.mem.alignForward(usize, json.written().len, 4));
    try w.writeAll("glTF");
    try w.writeInt(u32, 2, .little);
    try w.writeInt(u32, 28 + padded + size, .little);
    try w.writeInt(u32, padded, .little);
    try w.writeAll("JSON");
    try w.writeAll(json.written());
    try w.writeAll("   "[0 .. padded - json.written().len]);
    try w.writeInt(u32, size, .little);
    try w.writeAll("BIN\x00");
    try w.writeAll(data);
}

test "embedded data and axes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out = std.Io.Writer.Allocating.init(a);
    const m: Mesh = .{ .vertices = &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 0, 1, 2 } }, .faces = &.{&.{ 0, 1, 2 }} };
    try encode(a, &out.writer, m, 1);
    const r = try decode(a, out.written());
    try std.testing.expectEqualSlices(mesh.Vec, m.vertices, r.vertices);
    try std.testing.expectEqualSlices(u32, m.faces[0], r.faces[0]);
}

test "sibling buffer requires explicit source and rejects paths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const src = Source{ .io = std.testing.io, .dir = tmp.dir };
    try tmp.dir.writeFile(src.io, .{ .sub_path = "buf.bin", .data = "test" });
    try std.testing.expectEqualStrings("test", try buffer(a, "buf.bin", 4, src));
    try std.testing.expectError(error.UnsupportedUri, buffer(a, "buf.bin", 4, null));
    for ([_][]const u8{ "../buf.bin", "dir/other.bin", "https://example.org/a.bin", ".hidden.bin", "a.txt", "C:\\a.bin" }) |uri| {
        try std.testing.expectError(error.UnsupportedUri, buffer(a, uri, 4, src));
    }
}
