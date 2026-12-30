//! glTF 2.0, as one .glb or as JSON with its buffers in data: URIs or
//! files beside it. The scene's nodes are walked and every primitive's
//! triangles or lines are added where its node puts them, turned from
//! glTF's Y-up to the Z-up everything else here uses.
//!
//! Accessors are decoded once each and kept, under one ceiling, since
//! a few bytes of JSON can ask for the same megabytes any number of
//! times. A node is drawn once however many parents claim it.

const std = @import("std");
pub const mesh = @import("mesh.zig");
const meshes = @import("meshes.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Mesh = mesh.Mesh;
const Error = mesh.Error;
const Vec = mesh.Vec;
const Color = mesh.Color;

/// Gives the bytes of a file named relative to the model, allocated
/// with the allocator it's handed, or null when there's no such file.
/// It's only asked for names that stay inside the model's directory.
pub const Files = struct {
    ctx: *anyopaque,
    load: *const fn (*anyopaque, Allocator, []const u8) ?[]u8,
};

/// Values one file's JSON may hold, which cost far more than its text.
const max_values = 3_000_000;
/// Numbers decoded from accessors, over the whole file.
const max_decoded = 48_000_000;
/// Bytes of buffers, which can all name one large file.
const max_loaded = 512 << 20;
/// Primitives visited, which can be many without drawing anything.
const max_visits = 4_000_000;

pub fn sniff(bytes: []const u8) bool {
    if (std.mem.startsWith(u8, bytes, "glTF")) return true;
    const text = std.mem.trimStart(u8, bytes[0..@min(bytes.len, 1024)], " \t\r\n\xef\xbb\xbf");
    if (text.len == 0 or text[0] != '{') return false;
    for ([_][]const u8{ "\"asset\"", "\"accessors\"", "\"meshes\"" }) |key|
        if (std.mem.find(u8, bytes, key) == null) return false;
    return true;
}

/// Reads a .glb or .gltf into `m`, which has to be empty.
pub fn parse(m: *Mesh, bytes: []const u8, files: ?Files) Error!void {
    var arena_state: std.heap.ArenaAllocator = .init(m.gpa);
    defer arena_state.deinit();
    var r: Reader = .{ .m = m, .arena = arena_state.allocator(), .files = files };
    var json = std.mem.cutPrefix(u8, bytes, "\xef\xbb\xbf") orelse bytes;
    if (std.mem.startsWith(u8, bytes, "glTF")) json = try r.unpack(bytes);
    try countValues(json);
    r.root = std.json.parseFromSliceLeaky(Value, r.arena, json, .{ .duplicate_field_behavior = .use_last }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidCad,
    };
    try r.run();
}

fn countValues(json: []const u8) Error!void {
    var n: usize = 0;
    var quoted = false;
    var i: usize = 0;
    while (i < json.len) : (i += 1) switch (json[i]) {
        '"' => quoted = !quoted,
        '\\' => i += 1,
        ',', '[', '{', ':' => n += @intFromBool(!quoted),
        else => {},
    };
    if (n > max_values) return error.CadTooLarge;
}

/// An accessor's numbers, `width` to an element.
const Numbers = struct {
    items: []const f32,
    width: usize,

    fn count(n: Numbers) usize {
        return n.items.len / n.width;
    }
};

/// Where one accessor, or one half of a sparse one, keeps its numbers.
const Source = struct { bytes: []const u8, stride: usize, component: Component };

const Component = enum(u32) {
    i8 = 5120,
    u8 = 5121,
    i16 = 5122,
    u16 = 5123,
    u32 = 5125,
    f32 = 5126,

    fn size(c: Component) usize {
        return switch (c) {
            .i8, .u8 => 1,
            .i16, .u16 => 2,
            .u32, .f32 => 4,
        };
    }

    fn read(c: Component, bytes: []const u8, normalized: bool) f32 {
        const value: f32, const full: f32 = switch (c) {
            .i8 => .{ @floatFromInt(@as(i8, @bitCast(bytes[0]))), 127 },
            .u8 => .{ @floatFromInt(bytes[0]), 255 },
            .i16 => .{ @floatFromInt(std.mem.readInt(i16, bytes[0..2], .little)), 32767 },
            .u16 => .{ @floatFromInt(std.mem.readInt(u16, bytes[0..2], .little)), 65535 },
            .u32 => .{ @floatFromInt(std.mem.readInt(u32, bytes[0..4], .little)), 4294967296 },
            .f32 => return @bitCast(std.mem.readInt(u32, bytes[0..4], .little)),
        };
        return if (normalized) @max(-1, value / full) else value;
    }
};

const Reader = struct {
    m: *Mesh,
    arena: Allocator,
    files: ?Files,
    root: Value = .null,
    binary: ?[]const u8 = null,
    buffers: std.AutoHashMapUnmanaged(usize, []const u8) = .empty,
    accessors: std.AutoHashMapUnmanaged(usize, Numbers) = .empty,
    /// The first point of each POSITION accessor, for each mesh drawn,
    /// as exporters often cut one vertex list into many primitives.
    placed: std.AutoHashMapUnmanaged([2]usize, u32) = .empty,
    drawn: usize = 0,
    loaded: usize = 0,
    decoded: usize = 0,
    visits: usize = 0,
    clouds: bool = false,

    /// Finds the JSON chunk, and keeps the binary one.
    fn unpack(r: *Reader, bytes: []const u8) Error![]const u8 {
        if (bytes.len < 20) return error.InvalidCad;
        if (std.mem.readInt(u32, bytes[4..8], .little) != 2) return error.UnsupportedCad;
        const total = std.mem.readInt(u32, bytes[8..12], .little);
        if (total > bytes.len or total < 20) return error.InvalidCad;
        var json: ?[]const u8 = null;
        var rest = bytes[12..total];
        while (rest.len >= 8) {
            const len = std.mem.readInt(u32, rest[0..4], .little);
            const kind = rest[4..8];
            if (len > rest.len - 8) return error.InvalidCad;
            const body = rest[8..][0..len];
            rest = rest[8 + @as(usize, len) ..];
            if (json == null and std.mem.eql(u8, kind, "JSON")) json = body;
            if (r.binary == null and std.mem.eql(u8, kind, "BIN\x00")) r.binary = body;
        }
        return json orelse error.InvalidCad;
    }

    fn run(r: *Reader) Error!void {
        const asset = field(r.root, "asset") orelse return error.InvalidCad;
        if (field(asset, "version")) |v| {
            if (v != .string) return error.InvalidCad;
            if (!std.mem.startsWith(u8, v.string, "2")) return error.UnsupportedCad;
        }
        // Y-up to Z-up, by where each axis goes.
        const up: meshes.Transform = .{ 1, 0, 0, 0, 0, 1, 0, -1, 0, 0, 0, 0 };
        const nodes = list(r.root, "nodes");
        const Step = struct { node: usize, at: meshes.Transform };
        var steps: std.ArrayList(Step) = .empty;
        const seen = try r.arena.alloc(bool, nodes.len);
        @memset(seen, false);

        const scenes = list(r.root, "scenes");
        const chosen = try whole(r.root, "scene") orelse 0;
        if (scenes.len > 0) {
            if (chosen >= scenes.len) return error.InvalidCad;
            for (list(scenes[chosen], "nodes")) |n| try steps.append(r.arena, .{ .node = try toIndex(n), .at = up });
        } else {
            for (nodes) |n| for (list(n, "children")) |c| {
                const i = try toIndex(c);
                if (i >= nodes.len) return error.InvalidCad;
                seen[i] = true;
            };
            for (seen, 0..) |child, i| if (!child) try steps.append(r.arena, .{ .node = i, .at = up });
            @memset(seen, false);
        }
        while (steps.pop()) |step| {
            if (step.node >= nodes.len) return error.InvalidCad;
            if (seen[step.node]) continue;
            seen[step.node] = true;
            const node = nodes[step.node];
            const at = meshes.compose(try local(node), step.at);
            if (try whole(node, "mesh")) |i| try r.drawMesh(i, at);
            for (list(node, "children")) |c| try steps.append(r.arena, .{ .node = try toIndex(c), .at = at });
        }
        // A library of meshes nobody placed is still worth a look.
        if (nodes.len == 0) for (0..list(r.root, "meshes").len) |i| try r.drawMesh(i, up);
        if (r.m.triangles.items.len == 0 and r.m.lines.items.len == 0)
            return if (r.clouds) error.UnsupportedCad else error.InvalidCad;
    }

    fn drawMesh(r: *Reader, i: usize, at: meshes.Transform) Error!void {
        const primitives = list(try r.item("meshes", i), "primitives");
        r.drawn += 1;
        for (primitives) |p| try r.primitive(p, at);
    }

    fn primitive(r: *Reader, p: Value, at: meshes.Transform) Error!void {
        r.visits += 1;
        if (r.visits > max_visits) return error.CadTooLarge;
        const mode = try whole(p, "mode") orelse 4;
        if (mode > 6) return error.InvalidCad;
        if (mode == 0) {
            r.clouds = true;
            return;
        }
        const attributes = field(p, "attributes") orelse return error.InvalidCad;
        const place = try whole(attributes, "POSITION") orelse return;
        const order = try whole(p, "indices");
        // A compressed primitive may carry plain data as well, for
        // readers like this one.
        if (field(p, "extensions")) |e| if (field(e, "KHR_draco_mesh_compression") != null) {
            for ([_]?usize{ place, order }) |a| if (a) |i| {
                if (field(try r.item("accessors", i), "bufferView") == null) return error.UnsupportedCad;
            };
        };
        const positions = try r.accessor(place);
        if (positions.width != 3) return error.InvalidCad;
        const count = positions.count();
        const got = try r.placed.getOrPut(r.arena, .{ r.drawn, place });
        if (!got.found_existing) {
            got.value_ptr.* = @intCast(r.m.points.items.len);
            for (0..count) |i| {
                const c = positions.items[i * 3 ..][0..3];
                _ = try r.m.point(meshes.apply(at, .{ c[0], c[1], c[2] }));
            }
        }
        var paint: Paint = .{ .base = got.value_ptr.*, .count = count, .factor = try r.material(p) };
        if (try whole(attributes, "COLOR_0")) |i| {
            const colors = try r.accessor(i);
            if (colors.width < 3 or colors.count() < count) return error.InvalidCad;
            paint.colors = colors;
        }
        if (order) |i| {
            paint.order = try r.accessor(i);
            if (paint.order.?.width != 1) return error.InvalidCad;
        }
        const n = if (paint.order) |o| o.count() else count;
        switch (mode) {
            1 => for (0..n / 2) |i| try paint.line(r.m, .{ i * 2, i * 2 + 1 }),
            2, 3 => {
                for (1..n) |i| try paint.line(r.m, .{ i - 1, i });
                if (mode == 2 and n > 2) try paint.line(r.m, .{ n - 1, 0 });
            },
            4 => for (0..n / 3) |i| try paint.triangle(r.m, .{ i * 3, i * 3 + 1, i * 3 + 2 }),
            5 => for (2..@max(2, n)) |i| try paint.triangle(r.m, .{ i - 2, i - 1 + i % 2, i - i % 2 }),
            else => for (2..@max(2, n)) |i| try paint.triangle(r.m, .{ 0, i - 1, i }),
        }
    }

    /// Turns places in a primitive's order into coloured geometry.
    const Paint = struct {
        base: u32,
        count: usize,
        factor: ?Vec,
        colors: ?Numbers = null,
        order: ?Numbers = null,

        fn vertex(p: Paint, i: usize) Error!u32 {
            // Indices past 2^24 lose bits as floats, but no mesh this
            // reads has that many points.
            const at = if (p.order) |o| meshes.index(o.items[i]) orelse return error.InvalidCad else @as(u32, @intCast(i));
            return if (at < p.count) at else error.InvalidCad;
        }

        fn color(p: Paint, v: []const u32) ?Color {
            const colors = p.colors orelse return if (p.factor) |f| srgb(f) else null;
            var sum: Vec = @splat(0);
            for (v) |i| for (&sum, colors.items[i * colors.width ..][0..3]) |*s, c| {
                s.* += c;
            };
            for (&sum, p.factor orelse .{ 1, 1, 1 }) |*s, f| s.* *= f / @as(f64, @floatFromInt(v.len));
            return srgb(sum);
        }

        fn line(p: Paint, m: *Mesh, at: [2]usize) Error!void {
            const v = [2]u32{ try p.vertex(at[0]), try p.vertex(at[1]) };
            try m.line(.{ p.base + v[0], p.base + v[1] }, p.color(&v));
        }

        fn triangle(p: Paint, m: *Mesh, at: [3]usize) Error!void {
            const v = [3]u32{ try p.vertex(at[0]), try p.vertex(at[1]), try p.vertex(at[2]) };
            try m.triangle(.{ p.base + v[0], p.base + v[1], p.base + v[2] }, p.color(&v));
        }
    };

    /// The linear base colour, or null when the file doesn't give one,
    /// which leaves an uncoloured part looking like any other format's.
    fn material(r: *Reader, p: Value) Error!?Vec {
        const m = try r.item("materials", try whole(p, "material") orelse return null);
        const pbr = field(m, "pbrMetallicRoughness") orelse return null;
        var out: [4]f64 = undefined;
        return if (try floats(pbr, "baseColorFactor", &out)) out[0..3].* else null;
    }

    fn item(r: *Reader, name: []const u8, i: usize) Error!Value {
        const all = list(r.root, name);
        return if (i < all.len) all[i] else error.InvalidCad;
    }

    fn accessor(r: *Reader, i: usize) Error!Numbers {
        if (r.accessors.get(i)) |n| return n;
        const a = try r.item("accessors", i);
        const kind = field(a, "type") orelse return error.InvalidCad;
        if (kind != .string) return error.InvalidCad;
        const width: usize = if (std.mem.eql(u8, kind.string, "SCALAR"))
            1
        else if (std.mem.eql(u8, kind.string, "VEC3"))
            3
        else if (std.mem.eql(u8, kind.string, "VEC4"))
            4
        else
            return error.InvalidCad;
        const count = try whole(a, "count") orelse return error.InvalidCad;
        if (count == 0) return error.InvalidCad;
        if (count > (max_decoded - r.decoded) / width) return error.CadTooLarge;
        const normalized = if (field(a, "normalized")) |v| v == .bool and v.bool else false;
        const component = try componentOf(a);

        // Checked against the bytes before anything is allocated. Only
        // a sparse accessor can leave its data out, meaning zeros.
        const source: ?Source = if (field(a, "bufferView") != null) try r.stored(a, component, width, count) else null;
        const sparse = field(a, "sparse");
        if (source == null and sparse == null) return error.InvalidCad;
        r.decoded += count * width;
        const items = try r.arena.alloc(f32, count * width);
        @memset(items, 0);
        if (source) |s| for (0..count) |row| decode(s, row, items[row * width ..][0..width], normalized);
        if (sparse) |s| {
            const n = try whole(s, "count") orelse return error.InvalidCad;
            if (n > count) return error.InvalidCad;
            const where = field(s, "indices") orelse return error.InvalidCad;
            const from = try r.stored(where, try componentOf(where), 1, n);
            const to = try r.stored(field(s, "values") orelse return error.InvalidCad, component, width, n);
            for (0..n) |row| {
                var at: [1]f32 = undefined;
                decode(from, row, &at, false);
                const target = meshes.index(at[0]) orelse return error.InvalidCad;
                if (target >= count) return error.InvalidCad;
                decode(to, row, items[target * width ..][0..width], normalized);
            }
        }
        const out: Numbers = .{ .items = items, .width = width };
        try r.accessors.put(r.arena, i, out);
        return out;
    }

    fn decode(s: Source, row: usize, out: []f32, normalized: bool) void {
        const size = s.component.size();
        for (out, 0..) |*o, k| o.* = s.component.read(s.bytes[row * s.stride + k * size ..][0..size], normalized);
    }

    fn componentOf(v: Value) Error!Component {
        const n = try whole(v, "componentType") orelse return error.InvalidCad;
        return std.enums.fromInt(Component, n) orelse error.InvalidCad;
    }

    /// The bytes behind an accessor or part of a sparse one, known to
    /// be enough for `count` elements.
    fn stored(r: *Reader, v: Value, component: Component, width: usize, count: usize) Error!Source {
        const view = try r.item("bufferViews", try whole(v, "bufferView") orelse return error.InvalidCad);
        if (field(view, "extensions")) |e| for ([_][]const u8{ "EXT_meshopt_compression", "KHR_meshopt_compression" }) |name| {
            if (field(e, name) != null) return error.UnsupportedCad;
        };
        var bytes = try r.buffer(try whole(view, "buffer") orelse return error.InvalidCad);
        bytes = try cut(bytes, try whole(view, "byteOffset") orelse 0);
        const len = try whole(view, "byteLength") orelse return error.InvalidCad;
        if (len > bytes.len) return error.InvalidCad;
        bytes = try cut(bytes[0..len], try whole(v, "byteOffset") orelse 0);
        const size = component.size() * width;
        const stride = try whole(view, "byteStride") orelse size;
        if (stride < size or stride > 4096) return error.InvalidCad;
        if (count > 0 and (bytes.len < size or (bytes.len - size) / stride < count - 1)) return error.InvalidCad;
        return .{ .bytes = bytes, .stride = stride, .component = component };
    }

    fn cut(bytes: []const u8, at: usize) Error![]const u8 {
        return if (at <= bytes.len) bytes[at..] else error.InvalidCad;
    }

    fn buffer(r: *Reader, i: usize) Error![]const u8 {
        if (r.buffers.get(i)) |b| return b;
        const b = try r.item("buffers", i);
        const len = try whole(b, "byteLength") orelse return error.InvalidCad;
        const all = if (field(b, "uri")) |uri| blk: {
            if (uri != .string) return error.InvalidCad;
            break :blk try r.resolve(uri.string);
        } else if (i == 0 and r.binary != null) r.binary.? else return error.InvalidCad;
        if (len > all.len) return error.InvalidCad;
        r.loaded += all.len;
        if (r.loaded > max_loaded) return error.CadTooLarge;
        try r.buffers.put(r.arena, i, all[0..len]);
        return all[0..len];
    }

    fn resolve(r: *Reader, uri: []const u8) Error![]const u8 {
        if (std.ascii.startsWithIgnoreCase(uri, "data:")) {
            const head, const body = std.mem.cutScalar(u8, uri, ',') orelse return error.InvalidCad;
            if (!std.ascii.endsWithIgnoreCase(head, ";base64")) return error.UnsupportedCad;
            const text = std.mem.trimEnd(u8, body, "=");
            const decoder = std.base64.standard_no_pad.Decoder;
            const out = try r.arena.alloc(u8, decoder.calcSizeForSlice(text) catch return error.InvalidCad);
            decoder.decode(out, text) catch return error.InvalidCad;
            return out;
        }
        const path = std.Uri.percentDecodeInPlace(try r.arena.dupe(u8, uri));
        if (!isSibling(path)) return error.UnsupportedCad;
        const files = r.files orelse return error.UnsupportedCad;
        return files.load(files.ctx, r.arena, path) orelse error.InvalidCad;
    }
};

/// Whether a decoded path stays in the model's own directory: no
/// scheme or drive, no root, nothing that climbs.
fn isSibling(path: []const u8) bool {
    if (path.len == 0 or path[0] == '/') return false;
    for (path) |c| if (c < ' ' or c == ':' or c == '\\' or c == 0x7f) return false;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |part| if (std.mem.eql(u8, part, "..")) return false;
    return true;
}

/// A node's own transform, from its matrix or its parts.
fn local(node: Value) Error!meshes.Transform {
    var matrix: [16]f64 = undefined;
    if (try floats(node, "matrix", &matrix)) {
        var out: meshes.Transform = undefined;
        for (0..4) |c| out[c * 3 ..][0..3].* = matrix[c * 4 ..][0..3].*;
        return out;
    }
    var move: Vec = @splat(0);
    var q: [4]f64 = .{ 0, 0, 0, 1 };
    var scale: Vec = @splat(1);
    _ = try floats(node, "translation", &move);
    _ = try floats(node, "rotation", &q);
    _ = try floats(node, "scale", &scale);
    const x, const y, const z, const w = q;
    const turn = [3]Vec{
        .{ 1 - 2 * (y * y + z * z), 2 * (x * y + z * w), 2 * (x * z - y * w) },
        .{ 2 * (x * y - z * w), 1 - 2 * (x * x + z * z), 2 * (y * z + x * w) },
        .{ 2 * (x * z + y * w), 2 * (y * z - x * w), 1 - 2 * (x * x + y * y) },
    };
    var out: meshes.Transform = undefined;
    for (turn, scale, 0..) |axis, s, k| out[k * 3 ..][0..3].* = mesh.mul(axis, s);
    out[9..12].* = move;
    return out;
}

fn srgb(linear: Vec) Color {
    var out: Color = undefined;
    for (&out, linear) |*o, v| {
        const x = if (v > 0) @min(1, v) else 0;
        const c = if (x <= 0.0031308) x * 12.92 else 1.055 * std.math.pow(f64, x, 1.0 / 2.4) - 0.055;
        o.* = @intFromFloat(@round(c * 255));
    }
    return out;
}

// JSON, where anything can be missing or the wrong kind of value.

fn field(v: Value, name: []const u8) ?Value {
    return if (v == .object) v.object.get(name) else null;
}

fn list(v: Value, name: []const u8) []const Value {
    const got = field(v, name) orelse return &.{};
    return if (got == .array) got.array.items else &.{};
}

fn real(v: Value) Error!f64 {
    return switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => error.InvalidCad,
    };
}

fn toIndex(v: Value) Error!usize {
    return meshes.index(try real(v)) orelse error.InvalidCad;
}

fn whole(v: Value, name: []const u8) Error!?usize {
    return try toIndex(field(v, name) orelse return null);
}

/// Fills `out` from an array of exactly its length. False, with `out`
/// as it was, when there's no such field.
fn floats(v: Value, name: []const u8, out: []f64) Error!bool {
    if (field(v, name) == null) return false;
    const items = list(v, name);
    if (items.len != out.len) return error.InvalidCad;
    for (out, items) |*o, i| o.* = try real(i);
    return true;
}

const testing = std.testing;

fn testParse(json: []const u8, files: ?Files) !Mesh {
    try testing.expect(sniff(json));
    var m: Mesh = .init(testing.allocator);
    errdefer m.deinit();
    try parse(&m, json, files);
    return m;
}

fn testFails(expected: Error, bytes: []const u8, files: ?Files) !void {
    var m: Mesh = .init(testing.allocator);
    defer m.deinit();
    try testing.expectError(expected, parse(&m, bytes, files));
}

fn testLoad(_: *anyopaque, gpa: Allocator, name: []const u8) ?[]u8 {
    if (!std.mem.eql(u8, name, "sub/a b.bin")) return null;
    return gpa.dupe(u8, &test_bytes) catch null;
}

/// Four corners of a unit square as floats padded to 16 bytes, then
/// 0 1 2 3 as shorts, then four normalized colours, then one float
/// corner to replace another with.
const test_bytes = blk: {
    @setEvalBranchQuota(10000);
    var out: [64 + 8 + 16 + 12]u8 = @splat(0);
    const one = [4]u8{ 0, 0, 0x80, 0x3f };
    for (0..4) |i| {
        if (i & 1 != 0) out[i * 16 ..][0..4].* = one;
        if (i & 2 != 0) out[i * 16 + 4 ..][0..4].* = one;
        out[64 + i * 2] = i;
        out[72 + i * 4 ..][0..4].* = .{ 255, 0, 0, 255 };
    }
    out[88..92].* = .{ 0, 0, 0, 0x40 };
    break :blk out;
};

const test_tail =
    \\ "asset":{"version":"2.0"},"scene":0,"scenes":[{"nodes":[0]}],
    \\ "materials":[{"pbrMetallicRoughness":{"baseColorFactor":[0.5,1,1,1]}}],
    \\ "bufferViews":[{"buffer":0,"byteLength":64,"byteStride":16},{"buffer":0,"byteOffset":64,"byteLength":8},
    \\  {"buffer":0,"byteOffset":72,"byteLength":16},{"buffer":0,"byteOffset":88,"byteLength":12}],
    \\ "accessors":[{"bufferView":0,"componentType":5126,"count":4,"type":"VEC3"},
    \\  {"bufferView":1,"componentType":5123,"count":4,"type":"SCALAR"},
    \\  {"bufferView":2,"componentType":5121,"normalized":true,"count":4,"type":"VEC4"},
    \\  {"bufferView":0,"componentType":5126,"count":4,"type":"VEC3","sparse":{"count":1,
    \\   "indices":{"bufferView":1,"byteOffset":2,"componentType":5123},"values":{"bufferView":3}}}],
;

/// One node over a mesh of `primitives`, reading `test_bytes`.
fn testModel(comptime node: []const u8, comptime primitives: []const u8) []const u8 {
    return "{\"buffers\":[{\"byteLength\":100,\"uri\":\"sub/a%20b.bin\"}]," ++ test_tail ++
        "\"nodes\":[" ++ node ++ "],\"meshes\":[{\"primitives\":[" ++ primitives ++ "]}]}";
}

const test_files: Files = .{ .ctx = undefined, .load = testLoad };

test "strides, strips and colours, turned Z-up through the node tree" {
    var m = try testParse(testModel(
        \\{"children":[1],"translation":[0,10,0]},{"mesh":0,"scale":[2,2,2],"rotation":[0,0.7071067811865476,0,0.7071067811865476]}
    ,
        \\{"attributes":{"POSITION":0,"COLOR_0":2},"indices":1,"material":0,"mode":5}
    ), test_files);
    defer m.deinit();
    try testing.expectEqual(@as(usize, 2), m.triangles.items.len);
    try testing.expectEqual([3]u32{ 1, 3, 2 }, m.triangles.items[1].v);
    try testing.expectEqual(Color{ 188, 0, 0 }, m.triangles.items[0].color.?);
    // (1,0,0) doubled, a quarter turn about Y to (0,0,-2), up ten,
    // and then Y becomes Z and Z becomes -Y.
    for (m.points.items[1], [_]f64{ 0, 2, 10 }) |got, want| try testing.expectApproxEqAbs(want, got, 1e-9);
}

test "every primitive mode counts right, and shared corners are added once" {
    var m = try testParse(testModel(
        \\{"mesh":0,"matrix":[1,0,0,0,0,1,0,0,0,0,1,0,0,0,7,1]}
    ,
        \\{"attributes":{"POSITION":0},"mode":0},{"attributes":{"POSITION":0},"mode":1},{"attributes":{"POSITION":0},"mode":2},
        \\{"attributes":{"POSITION":0},"mode":3},{"attributes":{"POSITION":0},"mode":4},{"attributes":{"POSITION":0},"mode":6}
    ), test_files);
    defer m.deinit();
    try testing.expectEqual(@as(usize, 2 + 4 + 3), m.lines.items.len);
    try testing.expectEqual(@as(usize, 1 + 2), m.triangles.items.len);
    try testing.expectEqual(@as(usize, 4), m.points.items.len);
    try testing.expectEqual(Vec{ 1, -7, 0 }, m.points.items[1]);
    try testing.expectEqual(null, m.triangles.items[0].color);
}

test "a sparse accessor replaces corners" {
    var m = try testParse(testModel("{\"mesh\":0}", "{\"attributes\":{\"POSITION\":3}}"), test_files);
    defer m.deinit();
    try testing.expectEqual(Vec{ 2, 0, 0 }, m.points.items[1]);
    try testing.expectEqual(Vec{ 0, 0, 1 }, m.points.items[2]);
}

test "GLB and data URIs carry their own bytes" {
    const gpa = testing.allocator;
    const rest = test_tail ++ "\"nodes\":[{\"mesh\":0}],\"meshes\":[{\"primitives\":[{\"attributes\":{\"POSITION\":0}}]}]}";
    var text: [std.base64.standard.Encoder.calcSize(test_bytes.len)]u8 = undefined;
    const uri = std.base64.standard.Encoder.encode(&text, &test_bytes);
    const json = try std.mem.concat(gpa, u8, &.{ "{\"buffers\":[{\"byteLength\":100,\"uri\":\"data:application/octet-stream;base64,", uri, "\"}],", rest });
    defer gpa.free(json);
    var m = try testParse(json, null);
    defer m.deinit();
    try testing.expectEqual(@as(usize, 1), m.triangles.items.len);

    const inner = "{\"buffers\":[{\"byteLength\":100}]," ++ rest;
    var glb: std.ArrayList(u8) = .empty;
    defer glb.deinit(gpa);
    for ([_][]const u8{ "glTF", &word(2), &word(28 + inner.len + test_bytes.len), &word(inner.len), "JSON", inner, &word(test_bytes.len), "BIN\x00", &test_bytes }) |part|
        try glb.appendSlice(gpa, part);
    var n = try testParse(glb.items, null);
    defer n.deinit();
    try testing.expectEqualSlices(Vec, m.points.items, n.points.items);
    for (0..glb.items.len) |end| try testFails(error.InvalidCad, glb.items[0..end], null);
}

fn word(n: usize) [4]u8 {
    return std.mem.toBytes(std.mem.nativeToLittle(u32, @intCast(n)));
}

test "buffers stay beside the model" {
    for ([_][]const u8{ "", "/etc/passwd", "../a.bin", "a/../../b", "file:///a", "http://x/a", "C:\\a", "a\\b", "..", "a\x00" }) |path|
        try testing.expect(!isSibling(path));
    for ([_][]const u8{ "a.bin", "sub/a..b.bin", "./a" }) |path| try testing.expect(isSibling(path));
    // Percent escapes are undone before the check, not after it.
    const good = comptime testModel("{\"mesh\":0}", "{\"attributes\":{\"POSITION\":0}}");
    var bad: [good.len]u8 = undefined;
    _ = std.mem.replace(u8, good, "sub/a%20b", "%2e%2e%2f", &bad);
    try testFails(error.UnsupportedCad, &bad, test_files);
    try testFails(error.UnsupportedCad, good, null);
}

test "nodes in a circle end, and compressed or missing data is refused" {
    var m = try testParse(testModel("{\"mesh\":0,\"children\":[0,0]}", "{\"attributes\":{\"POSITION\":0}}"), test_files);
    defer m.deinit();
    try testing.expectEqual(@as(usize, 1), m.triangles.items.len);
    inline for (.{
        .{ "{\"attributes\":{\"POSITION\":0},\"mode\":0}", error.UnsupportedCad },
        .{ "{\"attributes\":{\"POSITION\":9}}", error.InvalidCad },
        .{ "{\"attributes\":{\"POSITION\":0},\"indices\":0}", error.InvalidCad },
        .{ "{\"attributes\":{\"POSITION\":-1}}", error.InvalidCad },
        .{ "{}", error.InvalidCad },
    }) |case| try testFails(case[1], testModel("{\"mesh\":0}", case[0]), test_files);
    const draco = "{\"asset\":{\"version\":\"2.0\"},\"accessors\":[{\"componentType\":5126,\"count\":3,\"type\":\"VEC3\"}],\"meshes\":[{\"primitives\":[" ++
        "{\"attributes\":{\"POSITION\":0},\"extensions\":{\"KHR_draco_mesh_compression\":{}}}]}]}";
    try testFails(error.UnsupportedCad, draco, null);
}
