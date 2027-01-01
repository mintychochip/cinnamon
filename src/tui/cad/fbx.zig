//! FBX 7.x meshes. Resolve links after reading all objects in either encoding.
const std = @import("std");
const meshes = @import("meshes.zig");
const mesh = meshes.mesh;
const Error = mesh.Error;
const Bytes = []const u8;
const magic = "Kaydara FBX Binary  \x00\x1a\x00";
const space = " \r\n\t";
const max_values = 3 * mesh.max_points;

fn eq(a: Bytes, b: Bytes) bool {
    return std.mem.eql(u8, a, b);
}

pub fn sniff(bytes: Bytes) bool {
    if (std.mem.startsWith(u8, bytes, magic)) return true;
    const head = std.mem.trimStart(u8, bytes[0..@min(bytes.len, 8192)], space ++ "\xef\xbb\xbf");
    return std.mem.startsWith(u8, head, "; FBX ") or std.mem.find(u8, head, "FBXHeaderExtension:") != null or
        (std.mem.find(u8, head, "Geometry:") != null and std.mem.find(u8, head, "Vertices:") != null);
}

const Cursor = struct {
    data: Bytes,
    at: usize = 0,

    fn take(c: *Cursor, n: usize) Error!Bytes {
        if (n > c.data.len - c.at) return error.InvalidCad;
        c.at += n;
        return c.data[c.at - n .. c.at];
    }

    fn int(c: *Cursor, comptime T: type) Error!T {
        return std.mem.readInt(T, (try c.take(@sizeOf(T)))[0..@sizeOf(T)], .little);
    }

    fn size(c: *Cursor, wide: bool) Error!usize {
        if (!wide) return try c.int(u32);
        return std.math.cast(usize, try c.int(u64)) orelse error.CadTooLarge;
    }

    fn peek(c: Cursor) u8 {
        return if (c.at == c.data.len) 0 else c.data[c.at];
    }

    fn skip(c: *Cursor) void {
        while (true) switch (c.peek()) {
            ' ', '\r', '\n', '\t' => c.at += 1,
            ';' => c.at = std.mem.findScalarPos(u8, c.data, c.at, '\n') orelse c.data.len,
            else => return,
        };
    }

    fn word(c: *Cursor) Error!Bytes {
        const start = c.at;
        if (c.peek() == '"') {
            const end = std.mem.findScalarPos(u8, c.data, start + 1, '"') orelse return error.InvalidCad;
            c.at = end + 1;
            return c.data[start + 1 .. end];
        }
        while (c.peek() != 0 and std.mem.findScalar(u8, space ++ ":,;{}", c.peek()) == null) c.at += 1;
        if (start == c.at) return error.InvalidCad;
        return c.data[start..c.at];
    }
};

fn number(s: Bytes) Error!f64 {
    if (s.len > 96) return error.InvalidCad;
    const f = std.fmt.parseFloat(f64, s) catch return error.InvalidCad;
    if (!std.math.isFinite(f)) return error.InvalidCad;
    return f;
}

const Value = union(enum) {
    text: Bytes,
    integer: i64,
    real: f64,

    fn id(v: Value) Error!i64 {
        return switch (v) {
            .integer => v.integer,
            .text => std.fmt.parseInt(i64, v.text, 10) catch return error.InvalidCad,
            else => error.InvalidCad,
        };
    }

    fn float(v: Value) Error!f64 {
        return switch (v) {
            .integer => @floatFromInt(v.integer),
            .text => number(v.text),
            .real => v.real,
        };
    }

    fn is(v: Value, s: Bytes) bool {
        return v == .text and eq(v.text, s);
    }
};

const Node = struct {
    name: Bytes,
    props: [7]Value = undefined,
    count: usize = 0,

    fn add(n: *Node, v: Value) void {
        if (n.count < n.props.len) n.props[n.count] = v;
        n.count += 1;
    }

    fn values(n: *const Node, len: usize) Error![]const Value {
        if (n.count != len) return error.InvalidCad;
        return n.props[0..len];
    }
};

const Array = struct {
    cursor: Cursor,
    count: usize,
    kind: u8,

    fn next(a: *Array) Error!Value {
        const c = &a.cursor;
        switch (a.kind) {
            'd' => return .{ .real = @bitCast(try c.int(u64)) },
            'f' => return .{ .real = @as(f32, @bitCast(try c.int(u32))) },
            'l' => return .{ .integer = try c.int(i64) },
            'i' => return .{ .integer = try c.int(i32) },
            else => {
                c.skip();
                const s = try c.word();
                c.skip();
                if (c.peek() == ',') c.at += 1;
                return .{ .text = s };
            },
        }
    }
};

fn binaryArray(gpa: std.mem.Allocator, payload: Bytes, vertices: bool, window: []u8) Error!Array {
    var c: Cursor = .{ .data = payload };
    const kind = try c.int(u8);
    if (if (vertices) kind != 'd' and kind != 'f' else kind != 'i' and kind != 'l') return error.UnsupportedCad;
    const count = try c.int(u32);
    if (count > max_values) return error.CadTooLarge;
    const encoding = try c.int(u32);
    const data = try c.take(try c.int(u32));
    if (c.at != payload.len) return error.InvalidCad;
    const size: usize = count * @as(usize, if (kind == 'd' or kind == 'l') 8 else 4);
    const raw = switch (encoding) {
        0 => if (data.len == size) data else return error.InvalidCad,
        1 => blk: {
            if (size / 1040 > data.len) return error.InvalidCad;
            const out = try gpa.alloc(u8, size);
            var input: std.Io.Reader = .fixed(data);
            var z = std.compress.flate.Decompress.init(&input, .zlib, window);
            z.reader.readSliceAll(out) catch return error.InvalidCad;
            if (z.reader.takeByte()) |_| return error.InvalidCad else |err| if (err != error.EndOfStream) return error.InvalidCad;
            if (input.bufferedLen() != 0 or z.state != .end or z.container_metadata.zlib.adler != std.hash.Adler32.hash(out)) return error.InvalidCad;
            break :blk out;
        },
        else => return error.UnsupportedCad,
    };
    return .{ .cursor = .{ .data = raw }, .count = count, .kind = kind };
}

const UV = [2]f64;
const Geometry = struct {
    id: i64,
    name: Bytes,
    vertices: ?Array = null,
    indices: ?Array = null,
    uv: ?Array = null,
    uv_indices: ?Array = null,
    uv_mode: Bytes = "ByPolygonVertex",
    slots: ?Array = null,
    slot_mode: Bytes = "ByPolygon",
    has_uv: bool = false,
    has_slots: bool = false,
    instances: std.ArrayList(i64) = .empty,
};

const orders = [_][3]usize{ .{ 0, 1, 2 }, .{ 0, 2, 1 }, .{ 1, 2, 0 }, .{ 1, 0, 2 }, .{ 2, 0, 1 }, .{ 2, 1, 0 } };
fn rotate(t: *meshes.Transform, angles: mesh.Vec, order: usize, inverse: bool) void {
    for (0..3) |i| {
        const k = orders[order][if (inverse) 2 - i else i];
        const angle = std.math.degreesToRadians(if (inverse) -angles[k] else angles[k]);
        const a = (k + 1) % 3;
        const b = (k + 2) % 3;
        var r = meshes.identity;
        r[4 * a] = @cos(angle);
        r[4 * b] = @cos(angle);
        r[a * 3 + b] = @sin(angle);
        r[b * 3 + a] = -@sin(angle);
        t.* = meshes.compose(t.*, r);
    }
}
fn move(t: *meshes.Transform, by: mesh.Vec, sign: f64) void {
    for (by, 9..) |x, i| t[i] += sign * x;
}
const Model = struct {
    name: Bytes,
    id: Bytes,
    parent: i64 = 0,
    materials: std.ArrayList(i64) = .empty,
    translation: mesh.Vec = @splat(0),
    rotation: mesh.Vec = @splat(0),
    scaling: mesh.Vec = @splat(1),
    order: usize = 0,
    pre: mesh.Vec = @splat(0),
    post: mesh.Vec = @splat(0),
    rp: mesh.Vec = @splat(0),
    ro: mesh.Vec = @splat(0),
    sp: mesh.Vec = @splat(0),
    so: mesh.Vec = @splat(0),
    gt: mesh.Vec = @splat(0),
    gr: mesh.Vec = @splat(0),
    gs: mesh.Vec = @splat(1),
    world: ?meshes.Transform = null,
    selected: bool = false,

    fn vector(self: *Model, key: Value) ?*mesh.Vec {
        inline for (.{ "Lcl Translation", "Lcl Rotation", "Lcl Scaling", "PreRotation", "PostRotation", "RotationPivot", "RotationOffset", "ScalingPivot", "ScalingOffset", "GeometricTranslation", "GeometricRotation", "GeometricScaling" }, .{ "translation", "rotation", "scaling", "pre", "post", "rp", "ro", "sp", "so", "gt", "gr", "gs" }) |name, field| {
            if (key.is(name)) return &@field(self, field);
        }
        return null;
    }
    fn transform(model: *const Model) meshes.Transform {
        var t = meshes.identity;
        for (model.scaling, 0..) |s, k| {
            t[4 * k] = s;
            t[9 + k] = model.sp[k] * (1 - s);
        }
        move(&t, model.so, 1);
        move(&t, model.rp, -1);
        rotate(&t, model.post, 0, true);
        rotate(&t, model.rotation, model.order, false);
        rotate(&t, model.pre, 0, false);
        move(&t, model.rp, 1);
        move(&t, model.ro, 1);
        move(&t, model.translation, 1);
        return t;
    }
    // Geometric transforms affect only this model's attached geometry, not children.
    fn placement(model: *const Model) meshes.Transform {
        var t = meshes.identity;
        for (model.gs, 0..) |s, k| t[4 * k] = s;
        rotate(&t, model.gr, model.order, false);
        move(&t, model.gt, 1);
        return meshes.compose(t, model.world.?);
    }
};
const Material = struct {
    surface: mesh.Material = .{},
    diffuse: ?mesh.Vec = null,
    factor: f64 = 1,
    texture: ?i64 = null,
    fn color(mat: Material) ?mesh.Color {
        var rgb: mesh.Color = undefined;
        for (&rgb, mat.diffuse orelse return null) |*out, x| out.* = @intFromFloat(@round(255 * std.math.clamp(x * mat.factor, 0, 1)));
        return rgb;
    }
};
const Image = struct { content: Bytes = "", relative: Bytes = "", file: Bytes = "", video: ?i64 = null, loaded: bool = false, texture: ?u32 = null };
const Clip = struct { name: Bytes, start: f64 = 0, end: f64 = 0, explicit_end: bool = false };
const Channel = struct { layer: ?i64 = null, model: ?i64 = null, property: Bytes = "" };
const Curve = struct { times: ?Array = null, values: ?Array = null, channel: ?i64 = null, axis: usize = 0 };
const Link = struct { from: i64, to: i64, property: ?Bytes };
const ticks = 46186158000.0;
fn label(v: Value) Error!Bytes {
    if (v != .text) return error.InvalidCad;
    const s = std.mem.sliceTo(v.text, 0);
    return if (std.mem.find(u8, s, "::")) |i| s[i + 2 ..] else s;
}
fn finite(v: Value) Error!f64 {
    const f = try v.float();
    return if (std.math.isFinite(f)) f else error.InvalidCad;
}
fn triple(n: *const Node) Error!mesh.Vec {
    const v = try n.values(7);
    return .{ try finite(v[4]), try finite(v[5]), try finite(v[6]) };
}
const Scope = enum { root, objects, mesh_data, model, properties, connections, ignore, uv, slots, material, material_props, image, stack, stack_props, curve };
const Parser = struct {
    arena: std.mem.Allocator,
    wide: bool = false,
    nodes: usize = 0,
    geometries: std.AutoArrayHashMapUnmanaged(i64, Geometry) = .empty,
    models: std.AutoArrayHashMapUnmanaged(i64, Model) = .empty,
    materials: std.AutoArrayHashMapUnmanaged(i64, Material) = .empty,
    images: std.AutoArrayHashMapUnmanaged(i64, Image) = .empty,
    clips: std.AutoArrayHashMapUnmanaged(i64, Clip) = .empty,
    layers: std.AutoHashMapUnmanaged(i64, i64) = .empty,
    channels: std.AutoHashMapUnmanaged(i64, Channel) = .empty,
    curves: std.AutoArrayHashMapUnmanaged(i64, Curve) = .empty,
    links: std.ArrayList(Link) = .empty,
    total: usize = 0,
    window: []u8,

    fn last(map: anytype) *@TypeOf(map.values()[0]) {
        return &map.values()[map.count() - 1];
    }
    fn object(name: Bytes) bool {
        inline for (.{ "Geometry", "Model", "Material", "Texture", "Video", "AnimationStack", "AnimationCurveNode", "AnimationLayer", "AnimationCurve" }) |key| if (eq(name, key)) return true;
        return false;
    }
    fn enter(p: *Parser, scope: Scope, n: *const Node) Error!Scope {
        const name = n.name;
        if (scope == .root and eq(name, "Objects")) return .objects;
        if (scope == .root and eq(name, "Connections")) return .connections;
        if ((scope == .objects or scope == .root) and object(name)) {
            if (n.count < 2) return error.InvalidCad;
            const id = try n.props[0].id();
            const text = try label(n.props[1]);
            if (p.models.count() + p.geometries.count() + p.images.count() + p.materials.count() + p.channels.count() + p.layers.count() + p.curves.count() + p.clips.count() >= 131072) return error.CadTooLarge;
            if (eq(name, "Geometry")) {
                if (!(try n.values(3))[2].is("Mesh")) return .ignore;
                if (p.geometries.count() >= 32768) return error.CadTooLarge;
                if (p.geometries.contains(id)) return error.InvalidCad;
                try p.geometries.put(p.arena, id, .{ .id = id, .name = text });
                return .mesh_data;
            }
            if (eq(name, "Model")) {
                if (p.models.count() >= 65536) return error.CadTooLarge;
                if (p.models.contains(id)) return error.InvalidCad;
                try p.models.put(p.arena, id, .{ .name = text, .id = try std.fmt.allocPrint(p.arena, "model:{d}", .{id}) });
                return .model;
            }
            if (eq(name, "Material")) {
                if (p.materials.contains(id)) return error.InvalidCad;
                try p.materials.put(p.arena, id, .{});
                return .material;
            }
            if (eq(name, "Texture") or eq(name, "Video")) {
                if (p.images.contains(id)) return error.InvalidCad;
                try p.images.put(p.arena, id, .{});
                return .image;
            }
            if (eq(name, "AnimationStack")) {
                if (p.clips.contains(id)) return error.InvalidCad;
                try p.clips.put(p.arena, id, .{ .name = if (text.len > 0) text else try std.fmt.allocPrint(p.arena, "animation:{d}", .{id}) });
                return .stack;
            }
            if (eq(name, "AnimationCurve")) {
                if (p.curves.contains(id)) return error.InvalidCad;
                try p.curves.put(p.arena, id, .{});
                return .curve;
            }
            if (eq(name, "AnimationLayer")) try p.layers.put(p.arena, id, 0);
            if (eq(name, "AnimationCurveNode")) try p.channels.put(p.arena, id, .{});
        }
        if (scope == .mesh_data) {
            const g = last(p.geometries);
            if (eq(name, "LayerElementUV") and !g.has_uv) {
                g.has_uv = true;
                return .uv;
            }
            if (eq(name, "LayerElementMaterial") and !g.has_slots) {
                g.has_slots = true;
                return .slots;
            }
        }
        if (n.count == 1 and n.props[0] == .text) {
            const s = n.props[0].text;
            if (scope == .image) {
                if (p.window.len != 0 and eq(name, "Content")) last(p.images).content = s;
                if (std.ascii.eqlIgnoreCase(name, "RelativeFilename")) last(p.images).relative = s;
                if (std.ascii.eqlIgnoreCase(name, "Filename")) last(p.images).file = s;
            }
            if (eq(name, "MappingInformationType")) {
                if (scope == .uv) last(p.geometries).uv_mode = s;
                if (scope == .slots) last(p.geometries).slot_mode = s;
            }
        }
        if (eq(name, "Properties70")) return switch (scope) {
            .model => .properties,
            .material => .material_props,
            .stack => .stack_props,
            else => .ignore,
        };
        if (eq(name, "P") and n.count > 0) {
            const key = n.props[0];
            if (scope == .properties) {
                const model = last(p.models);
                if (model.vector(key)) |dest| dest.* = try triple(n);
                if (key.is("RotationOrder")) {
                    const order = try (try n.values(5))[4].id();
                    if (order >= 0 and order < orders.len) model.order = @intCast(order);
                }
            }
            if (scope == .material_props) {
                const mat = last(p.materials);
                if (key.is("DiffuseColor") or key.is("Diffuse")) mat.diffuse = try triple(n);
                if (key.is("DiffuseFactor")) mat.factor = try finite((try n.values(5))[4]);
                if (n.count == 5) {
                    if (key.is("Opacity") or key.is("TransparencyFactor")) {
                        const opacity = std.math.clamp(try finite(n.props[4]), 0, 1);
                        mat.surface.alpha = if (key.is("Opacity")) opacity else 1 - opacity;
                        mat.surface.alpha_mode = .blend;
                    }
                    if (key.is("Shininess") or key.is("ShininessExponent")) mat.surface.roughness = @sqrt(2 / (@max(0, try finite(n.props[4])) + 2));
                    if (key.is("Roughness")) mat.surface.roughness = std.math.clamp(try finite(n.props[4]), 0, 1);
                    if (key.is("Metalness") or key.is("Metallic")) mat.surface.metallic = std.math.clamp(try finite(n.props[4]), 0, 1);
                }
            }
            if (scope == .stack_props) {
                const clip = last(p.clips);
                if (key.is("LocalStart")) clip.start = try finite((try n.values(5))[4]) / ticks;
                if (key.is("LocalStop")) {
                    clip.end = try finite((try n.values(5))[4]) / ticks;
                    clip.explicit_end = true;
                }
            }
        }
        if (scope == .connections and eq(name, "C") and n.count >= 3 and (n.props[0].is("OO") or n.props[0].is("OP"))) {
            if (p.links.items.len >= 262144) return error.CadTooLarge;
            const prop = if (n.props[0].is("OO")) null else if (n.count >= 4 and n.props[3] == .text) n.props[3].text else return .ignore;
            try p.links.append(p.arena, .{ .from = try n.props[1].id(), .to = try n.props[2].id(), .property = prop });
        }
        return .ignore;
    }
    const Target = struct { dest: *?Array, real: bool = false };
    fn target(p: *Parser, scope: Scope, name: Bytes) ?Target {
        switch (scope) {
            .mesh_data => {
                if (eq(name, "Vertices")) return .{ .dest = &last(p.geometries).vertices, .real = true };
                if (eq(name, "PolygonVertexIndex")) return .{ .dest = &last(p.geometries).indices };
            },
            .uv => {
                if (eq(name, "UV")) return .{ .dest = &last(p.geometries).uv, .real = true };
                if (eq(name, "UVIndex")) return .{ .dest = &last(p.geometries).uv_indices };
            },
            .slots => if (eq(name, "Materials")) return .{ .dest = &last(p.geometries).slots },
            .curve => {
                if (eq(name, "KeyTime")) return .{ .dest = &last(p.curves).times };
                if (eq(name, "KeyValueFloat") or eq(name, "KeyValueDouble")) return .{ .dest = &last(p.curves).values, .real = true };
            },
            else => {},
        }
        return null;
    }
    fn array(p: *Parser, field: Target, a: Array) Error!void {
        if (a.count > max_values * 3 - p.total) return error.CadTooLarge;
        p.total += a.count;
        if (field.dest.* != null) return error.InvalidCad;
        field.dest.* = a;
    }

    fn asciiArray(p: *Parser, c: *Cursor, field: Target) Error!void {
        if (c.peek() != '*') return error.UnsupportedCad;
        c.at += 1;
        const count = std.fmt.parseInt(usize, try c.word(), 10) catch return error.InvalidCad;
        if (count > max_values) return error.CadTooLarge;
        c.skip();
        if (try c.int(u8) != '{') return error.InvalidCad;
        c.skip();
        if (!eq(try c.word(), "a")) return error.InvalidCad;
        c.skip();
        if (try c.int(u8) != ':') return error.InvalidCad;
        const start = c.at;
        for (0..count) |i| {
            c.skip();
            if (i != 0) {
                if (try c.int(u8) != ',') return error.InvalidCad;
                c.skip();
            }
            if (c.peek() == '"') return error.InvalidCad;
            _ = try c.word();
        }
        const end = c.at;
        c.skip();
        if (c.peek() == ',') {
            c.at += 1;
            c.skip();
        }
        if (try c.int(u8) != '}') return error.InvalidCad;
        try p.array(field, .{ .cursor = .{ .data = c.data[start..end] }, .count = count, .kind = 0 });
    }

    fn asciiNodes(p: *Parser, c: *Cursor, scope: Scope, depth: usize) Error!void {
        if (depth > 48) return error.CadTooLarge;
        while (true) {
            c.skip();
            if (depth == 0 and c.at == c.data.len) return;
            if (depth != 0 and c.peek() == '}') {
                c.at += 1;
                return;
            }
            p.nodes += 1;
            if (p.nodes > 1_000_000) return error.CadTooLarge;
            var n: Node = .{ .name = try c.word() };
            c.skip();
            if (try c.int(u8) != ':') return error.InvalidCad;
            c.skip();
            if (p.target(scope, n.name)) |field| {
                try p.asciiArray(c, field);
                continue;
            }
            // ASCII embedded video data may start with an empty field.
            if (scope == .image and eq(n.name, "Content") and c.peek() == ',') {
                c.at += 1;
                c.skip();
            }
            while (c.peek() != '{' and c.peek() != '}' and c.peek() != 0) {
                n.add(.{ .text = try c.word() });
                c.skip();
                if (c.peek() != ',') break;
                c.at += 1;
                c.skip();
            }
            const child = try p.enter(scope, &n);
            if (c.peek() == '{') {
                c.at += 1;
                try p.asciiNodes(c, child, depth + 1);
            }
        }
    }

    fn binaryNodes(p: *Parser, c: *Cursor, scope: Scope, depth: usize) Error!void {
        if (depth > 48) return error.CadTooLarge;
        while (true) {
            const end = try c.size(p.wide);
            const count = try c.size(p.wide);
            const len = try c.size(p.wide);
            const name = try c.take(try c.int(u8));
            if (end == 0) {
                if (count != 0 or len != 0 or name.len != 0) return error.InvalidCad;
                return;
            }
            p.nodes += 1;
            if (p.nodes > 1_000_000) return error.CadTooLarge;
            if (end > c.data.len or end < c.at or len > end - c.at or count > len) return error.InvalidCad;
            const data = try c.take(len);
            if (p.target(scope, name)) |field| {
                if (count != 1 or c.at != end) return error.InvalidCad;
                try p.array(field, try binaryArray(p.arena, data, field.real, p.window));
                continue;
            }
            var n: Node = .{ .name = name };
            if (((scope == .root or scope == .objects) and object(name)) or
                ((scope == .properties or scope == .material_props or scope == .stack_props) and eq(name, "P")) or
                ((scope == .uv or scope == .slots) and eq(name, "MappingInformationType")) or
                (scope == .image and (eq(name, "Content") or std.ascii.eqlIgnoreCase(name, "Filename") or std.ascii.eqlIgnoreCase(name, "RelativeFilename"))) or (scope == .connections and eq(name, "C")))
            {
                var props: Cursor = .{ .data = data };
                for (0..count) |_| n.add(switch (try props.int(u8)) {
                    'S', 'R' => .{ .text = try props.take(try props.int(u32)) },
                    'L' => .{ .integer = try props.int(i64) },
                    'I' => .{ .integer = try props.int(i32) },
                    'Y' => .{ .integer = try props.int(i16) },
                    'C', 'B' => .{ .integer = try props.int(u8) },
                    'D' => .{ .real = @bitCast(try props.int(u64)) },
                    'F' => .{ .real = @as(f32, @bitCast(try props.int(u32))) },
                    else => return error.UnsupportedCad,
                });
                if (props.at != data.len) return error.InvalidCad;
            }
            const child = try p.enter(scope, &n);
            if (child != .ignore and c.at < end) {
                var sub: Cursor = .{ .data = c.data[0..end], .at = c.at };
                try p.binaryNodes(&sub, child, depth + 1);
                if (sub.at != end) return error.InvalidCad;
            }
            c.at = end;
        }
    }

    fn connect(p: *Parser) Error!void {
        for (p.links.items) |link| {
            const a = link.from;
            const b = link.to;
            if (link.property) |prop| {
                if (p.materials.getPtr(b)) |mat| {
                    if ((eq(prop, "DiffuseColor") or eq(prop, "Diffuse") or eq(prop, "BaseColor")) and p.images.contains(a)) mat.texture = a;
                }
                if (p.channels.getPtr(a)) |ch| if (p.models.contains(b)) {
                    ch.model = b;
                    ch.property = prop;
                };
                if (p.curves.getPtr(a)) |curve| if (p.channels.contains(b)) {
                    const axis = if (std.mem.startsWith(u8, prop, "d|")) prop[2..] else prop;
                    if (axis.len != 1) continue;
                    curve.axis = std.mem.findScalar(u8, "XYZ", axis[0]) orelse continue;
                    curve.channel = b;
                };
                continue;
            }
            if (p.models.getPtr(a)) |model| {
                if (model.parent != 0) return error.UnsupportedCad;
                model.parent = b;
            }
            if (p.geometries.getPtr(a)) |g| if (b != 0) try g.instances.append(p.arena, b);
            if (p.models.getPtr(b)) |model| if (p.materials.contains(a)) try model.materials.append(p.arena, a);
            if (p.images.getPtr(b)) |image| if (p.images.contains(a)) {
                image.video = a;
            };
            if (p.layers.getPtr(a)) |layer| layer.* = b;
            if (p.channels.getPtr(a)) |ch| ch.layer = b;
        }
    }

    fn animate(p: *Parser, m: *mesh.Mesh) Error!void {
        if (p.clips.count() == 0 and p.curves.count() != 0) try p.clips.put(p.arena, 0, .{ .name = "Default" });
        var active: ?*Clip = null;
        if (m.pose.animation) |requested| {
            if (!std.math.isFinite(m.pose.seconds)) return error.InvalidCad;
            for (p.clips.values()) |*clip| if (eq(clip.name, requested)) {
                active = clip;
                break;
            };
            if (active == null) return error.InvalidCad;
        }
        for (p.curves.values()) |curve| {
            const ch = p.channels.get(curve.channel orelse continue) orelse continue;
            const model = p.models.getPtr(ch.model orelse continue) orelse continue;
            const dest = model.vector(.{ .text = ch.property }) orelse continue;
            const clip = if (p.clips.count() == 1) &p.clips.values()[0] else p.clips.getPtr(p.layers.get(ch.layer orelse continue) orelse continue) orelse continue;
            var times = curve.times orelse continue;
            var values = curve.values orelse continue;
            if (times.count == 0 or times.count != values.count) continue;
            const time = clip.start + m.pose.seconds;
            var prev_t: f64 = 0;
            var prev_v: f64 = 0;
            var sample: ?f64 = null;
            for (0..times.count) |i| {
                const t = try finite(try times.next()) / ticks;
                const v = try finite(try values.next());
                if (i != 0 and t < prev_t) return error.InvalidCad;
                if (sample == null and t >= time) sample = if (i == 0 or t == prev_t) v else prev_v + (v - prev_v) * (time - prev_t) / (t - prev_t);
                prev_t = t;
                prev_v = v;
            }
            if (clip.end <= clip.start) clip.explicit_end = false;
            if (!clip.explicit_end) clip.end = @max(clip.end, prev_t);
            if (active == clip) dest[curve.axis] = sample orelse prev_v;
        }
        for (p.clips.values()) |clip| try m.catalog.clip(m.gpa, clip.name, @max(0, clip.end - clip.start));
    }

    fn place(p: *Parser, m: *mesh.Mesh, model: *Model, depth: usize) Error!void {
        if (model.world != null) return;
        if (depth >= 48) return error.InvalidCad;
        var t = model.transform();
        var parent: ?Bytes = null;
        const name = if (model.name.len == 0) model.id else model.name;
        model.selected = if (m.pose.select) |s| eq(s, name) or eq(s, model.id) else true;
        if (model.parent != 0) {
            const outer = p.models.getPtr(model.parent) orelse return error.InvalidCad;
            try p.place(m, outer, depth + 1);
            parent = outer.id;
            model.selected = model.selected or outer.selected;
            t = meshes.compose(t, outer.world.?);
        }
        model.world = t;
        try m.catalog.node(m.gpa, model.id, name, parent);
    }

    fn texture(p: *Parser, m: *mesh.Mesh, id: i64) Error!?u32 {
        const image = p.images.getPtr(id) orelse return null;
        if (image.loaded or m.decode_texture == null) return image.texture;
        image.loaded = true;
        image.texture = try p.loadImage(m, image);
        return image.texture;
    }

    fn loadImage(p: *Parser, m: *mesh.Mesh, image: *Image) Error!?u32 {
        if (image.content.len != 0 and image.content.len <= 64 << 20) {
            return m.addTexture(image.content) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => null,
            };
        }
        var path = if (image.relative.len != 0) image.relative else image.file;
        if (path.len == 0) return p.textureVideo(m, image.video);
        if (path.len > 4096) return null;
        var buf: [4096]u8 = undefined;
        if (std.mem.findScalar(u8, path, '\\') != null) {
            @memcpy(buf[0..path.len], path);
            std.mem.replaceScalar(u8, buf[0..path.len], '\\', '/');
            path = buf[0..path.len];
        }
        const bytes = try m.asset(path) orelse return p.textureVideo(m, image.video);
        defer m.gpa.free(bytes);
        return m.addTexture(bytes) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => null,
        };
    }
    // Only follow a single Texture -> Video reference, never a chain.
    fn textureVideo(p: *Parser, m: *mesh.Mesh, video: ?i64) Error!?u32 {
        const id = video orelse return null;
        const image = p.images.getPtr(id) orelse return null;
        if (image.video != null) return null;
        return p.texture(m, id);
    }

    fn draw(p: *Parser, m: *mesh.Mesh) Error!void {
        try p.connect();
        try p.animate(m);
        const prev = m.catalog.current;
        defer m.catalog.current = prev;
        for (p.models.values()) |*model| try p.place(m, model, 0);
        var cutter: meshes.Cutter = .{ .arena = p.arena };
        var face: std.ArrayList(u32) = .empty;
        var coords: std.ArrayList(UV) = .empty;
        const before = m.triangles.items.len;
        var work: usize = 0;
        for (p.geometries.values()) |g| {
            const vertices = g.vertices orelse return error.InvalidCad;
            const indices = g.indices orelse return error.InvalidCad;
            if (vertices.count % 3 != 0) return error.InvalidCad;
            var uv: []UV = &.{};
            if (g.uv) |array_data| {
                var a = array_data;
                if (a.count % 2 != 0) return error.InvalidCad;
                uv = try p.arena.alloc(UV, a.count / 2);
                for (uv) |*pair| pair.* = .{ try finite(try a.next()), 1 - try finite(try a.next()) };
            }
            var uv_indices: []u32 = &.{};
            if (g.uv_indices) |array_data| {
                var a = array_data;
                uv_indices = try p.arena.alloc(u32, a.count);
                for (uv_indices) |*index| index.* = std.math.cast(u32, try (try a.next()).id()) orelse std.math.maxInt(u32);
            }
            for (0..@max(1, g.instances.items.len)) |instance| {
                var t = meshes.identity;
                var materials: []const i64 = &.{};
                if (g.instances.items.len == 0) {
                    const id = try std.fmt.allocPrint(p.arena, "geometry:{d}", .{g.id});
                    try m.catalog.node(m.gpa, id, if (g.name.len > 0) g.name else id, null);
                    if (m.pose.select) |s| if (!eq(s, id) and !eq(s, g.name)) continue;
                } else {
                    const model = p.models.getPtr(g.instances.items[instance]) orelse return error.InvalidCad;
                    if (!model.selected) continue;
                    m.catalog.use(model.id);
                    t = model.placement();
                    materials = model.materials.items;
                }
                work += vertices.count + indices.count;
                if (work > 2 * max_values) return error.CadTooLarge;
                var v = vertices;
                var idx = indices;
                var slots = g.slots;
                var slot: usize = 0;
                const base: u32 = @intCast(m.points.items.len);
                for (0..v.count / 3) |_| {
                    var point: mesh.Vec = undefined;
                    for (&point) |*x| x.* = try (try v.next()).float();
                    _ = try m.point(meshes.apply(t, point));
                }
                var polygon: usize = 0;
                for (0..idx.count) |k| {
                    const i = try (try idx.next()).id();
                    const corner: u64 = @intCast(if (i < 0) ~i else i);
                    if (corner >= v.count / 3) return error.InvalidCad;
                    if (face.items.len >= 65536) return error.CadTooLarge;
                    try face.append(p.arena, base + @as(u32, @intCast(corner)));
                    if (uv.len != 0) {
                        const index: usize = if (eq(g.uv_mode, "ByVertice") or eq(g.uv_mode, "ByVertex") or eq(g.uv_mode, "ByControlPoint")) @intCast(corner) else if (eq(g.uv_mode, "ByPolygon")) polygon else if (eq(g.uv_mode, "AllSame")) 0 else k;
                        const direct = if (uv_indices.len == 0) index else if (index < uv_indices.len) uv_indices[index] else uv.len;
                        if (direct < uv.len) try coords.append(p.arena, uv[direct]);
                    }
                    if (i < 0) {
                        if (face.items.len < 3) return error.InvalidCad;
                        if (slots) |*a| if (polygon < a.count and (polygon == 0 or !eq(g.slot_mode, "AllSame"))) {
                            slot = std.math.cast(usize, try (try a.next()).id()) orelse materials.len;
                        };
                        const mat = if (slot < materials.len) p.materials.get(materials[slot]).? else Material{};
                        const texture_id = if (mat.texture != null and coords.items.len == face.items.len) try p.texture(m, mat.texture.?) else null;
                        const start = m.triangles.items.len;
                        try cutter.cut(m, .{ .v = face.items, .color = mat.color(), .mapping = if (texture_id) |id| .{ .id = id, .uv = coords.items } else null });
                        if (!std.meta.eql(mat.surface, mesh.Material{})) for (start..m.triangles.items.len) |tri| try m.mapMaterial(tri, mat.surface, null);
                        face.clearRetainingCapacity();
                        coords.clearRetainingCapacity();
                        polygon += 1;
                    }
                }
                if (face.items.len != 0) return error.InvalidCad;
            }
        }
        if (before == m.triangles.items.len) return if (m.pose.select != null) error.InvalidCad else error.UnsupportedCad;
    }
};

pub fn parse(m: *mesh.Mesh, bytes: []const u8) mesh.Error!void {
    if (bytes.len > 256 * 1024 * 1024) return error.CadTooLarge;
    var storage: std.heap.ArenaAllocator = .init(m.gpa);
    defer storage.deinit();
    const arena = storage.allocator();
    const binary = std.mem.startsWith(u8, bytes, magic);
    var p: Parser = .{ .arena = arena, .window = try arena.alloc(u8, if (binary) std.compress.flate.max_window_len else 0) };
    var c: Cursor = .{ .data = bytes };
    if (binary) {
        c.at = magic.len;
        const version = try c.int(u32);
        if (version < 7000 or version >= 8000) return error.UnsupportedCad;
        p.wide = version >= 7500;
        try p.binaryNodes(&c, .root, 0);
    } else {
        if (std.mem.startsWith(u8, bytes, "\xef\xbb\xbf")) c.at = 3;
        try p.asciiNodes(&c, .root, 0);
    }
    try p.draw(m);
}

const ascii =
    \\; FBX 7.4.0 project file
    \\Objects: {
    \\  Geometry: 11, "Geometry::Mesh", "Mesh" {
    \\    Vertices: *15 { a: 0,0,0, 2,0,0, 2,2,0,
    \\      1,1,0, 0,2,0 }
    \\    PolygonVertexIndex: *5 { a: 0,1,2,3,-5 }
    \\  }
    \\  Model: 12, "Model::Object", "Mesh" {
    \\    Properties70: {
    \\      P: "Lcl Rotation", "Lcl Rotation", "", "A",0,0,90
    \\      P: "Lcl Scaling", "Lcl Scaling", "", "A",2,2,2
    \\    }
    \\  }
    \\  Model: 13, "Model::Parent", "Null" { Properties70: {
    \\    P: "Lcl Translation", "Lcl Translation", "", "A",3,4,5
    \\  } }
    \\}
    \\Connections: { C: "OO",11,12 C: "OO",12,13 C: "OO",13,0 }
;

test "ASCII concave mesh and nested model transforms" {
    var m = mesh.Mesh.init(std.testing.allocator);
    defer m.deinit();
    try std.testing.expect(sniff(ascii));
    try std.testing.expect(!sniff("other"));
    try parse(&m, ascii);
    try std.testing.expectEqual(3, m.triangles.items.len);
    for (m.points.items[1], mesh.Vec{ 3, 8, 5 }) |x, y| try std.testing.expectApproxEqAbs(y, x, 1e-8);
}

test "ASCII rejects inconsistent counts, bad indices and open polygons" {
    const prefix = "Geometry: 1,\"g\",\"Mesh\" { Vertices: *9 { a: 0,0,0,1,0,0,0,1,0 } PolygonVertexIndex: ";
    for ([_]Bytes{ "*3 { a: 0,1,-4 }}", "*3 { a: 0,1,2 }}", "*3 { a: 0,-2 }}", "*3 { a: 0,1,-3 }" }) |suffix| {
        var m = mesh.Mesh.init(std.testing.allocator);
        defer m.deinit();
        var buf: [256]u8 = undefined;
        try std.testing.expectError(error.InvalidCad, parse(&m, try std.fmt.bufPrint(&buf, "{s}{s}", .{ prefix, suffix })));
    }
}

// Generate both widths of absolute offsets for otherwise identical nodes.
fn fixture(comptime T: type, buf: []u8) !Bytes {
    var w: std.Io.Writer = .fixed(buf);
    try w.writeAll(magic);
    try w.writeInt(u32, if (T == u64) 7500 else 7400, .little);
    const start = w.end;
    const header = @sizeOf(T) * 3 + 1;
    const props = "L\x01\x00\x00\x00\x00\x00\x00\x00S\x01\x00\x00\x00gS\x04\x00\x00\x00Mesh";
    try w.writeInt(T, 0, .little);
    try w.writeInt(T, 3, .little);
    try w.writeInt(T, props.len, .little);
    try w.writeAll("\x08Geometry" ++ props);
    // zlib-compressed f64 triangle coordinates and signed i32 indices.
    const coords = "\x78\x9c\x63\x60\xc0\x07\x3e\xd8\xe3\x95\x46\x92\x07\x00\x3d\x56\x02\x5f";
    const indices = "\x78\x9c\x63\x60\x60\x60\x60\x64\x60\x60\xf8\xfb\xff\xff\x7f\x00\x0a\x02\x03\xfc";
    inline for (.{ "Vertices", "PolygonVertexIndex" }, .{ coords, indices }, .{ 'd', 'i' }, .{ 9, 3 }) |name, data, kind, count| {
        try w.writeInt(T, @intCast(w.end + header + name.len + 13 + data.len), .little);
        try w.writeInt(T, 1, .little);
        try w.writeInt(T, 13 + data.len, .little);
        try w.writeByte(name.len);
        try w.writeAll(name);
        try w.writeByte(kind);
        try w.writeInt(u32, count, .little);
        try w.writeInt(u32, 1, .little);
        try w.writeInt(u32, data.len, .little);
        try w.writeAll(data);
    }
    try w.writeAll(@as([header]u8, @splat(0))[0..]);
    std.mem.writeInt(T, buf[start..][0..@sizeOf(T)], @intCast(w.end), .little);
    try w.writeAll(@as([header]u8, @splat(0))[0..]);
    return w.buffered();
}

test "binary 7400 and 7500 compressed meshes and malformed offsets" {
    inline for (.{ u32, u64 }) |T| {
        var buf: [512]u8 = undefined;
        const bytes = try fixture(T, &buf);
        var m = mesh.Mesh.init(std.testing.allocator);
        defer m.deinit();
        try std.testing.expect(sniff(bytes));
        try parse(&m, bytes);
        try std.testing.expectEqual(1, m.triangles.items.len);
        try std.testing.expectEqual(mesh.Vec{ 0, 1, 0 }, m.points.items[2]);
        try std.testing.expectError(error.InvalidCad, parse(&m, bytes[0 .. bytes.len - 1]));
        const checksum = bytes.len - 2 * (@sizeOf(T) * 3 + 1) - 1;
        buf[checksum] ^= 1;
        try std.testing.expectError(error.InvalidCad, parse(&m, bytes));
        buf[checksum] ^= 1;
        buf[27] = 2;
        try std.testing.expectError(error.InvalidCad, parse(&m, bytes));
    }
}

test "binary raw float and signed index arrays" {
    const payload = "\x01\x00\x00\x00\x00\x00\x00\x00\x04\x00\x00\x00";
    var v = try binaryArray(std.testing.allocator, "f" ++ payload ++ "\x00\x00\x80\x3f", true, &.{});
    var i = try binaryArray(std.testing.allocator, "i" ++ payload ++ "\xfd\xff\xff\xff", false, &.{});
    try std.testing.expectEqual(1.0, try (try v.next()).float());
    try std.testing.expectEqual(-3, try (try i.next()).id());
}

const scene =
    \\Objects: {
    \\ Geometry: 1,"Geometry::Quad","Mesh" {
    \\   Vertices: *12 { a: 0,0,0,1,0,0,1,1,0,0,1,0 }
    \\   PolygonVertexIndex: *6 { a: 0,1,-3,0,2,-4 }
    \\   LayerElementUV: 0 {
    \\     MappingInformationType: "ByPolygonVertex"
    \\     UV: *8 { a: 0,0,1,0,1,1,0,1 }
    \\     UVIndex: *6 { a: 3,2,1,0,2,3 }
    \\   }
    \\   LayerElementMaterial: 0 { Materials: *2 { a: 1,0 } }
    \\ }
    \\ Model: 2,"Model::Panel","Mesh" { Properties70: {
    \\   P: "RotationPivot","Vector3D","","",1,0,0
    \\   P: "Lcl Rotation","Lcl Rotation","","A",0,0,90
    \\ } }
    \\ Model: 3,"Model::Group","Null" { Properties70: {
    \\   P: "GeometricTranslation","Vector3D","","",99,0,0
    \\ } }
    \\ Model: 4,"Model::Other","Mesh" {}
    \\ Material: 5,"Material::Red","" { Properties70: {
    \\   P: "DiffuseColor","Color","","",1,0,0
    \\   P: "DiffuseFactor","Number","","",0.5
    \\   P: "Opacity","Number","","",0.75
    \\ } }
    \\ Material: 6,"Material::Green","" { Properties70: {
    \\   P: "DiffuseColor","Color","","",0,1,0
    \\ } }
    \\ Texture: 7,"Texture::Image","" {}
    \\ Video: 8,"Video::Image","" { RelativeFilename: "dir\map.png" }
    \\ AnimationStack: 9,"AnimStack::Slide","" {}
    \\ AnimationLayer: 10,"AnimLayer::Base","" {}
    \\ AnimationCurveNode: 11,"AnimCurveNode::T","" {}
    \\ AnimationCurve: 12,"AnimCurve::X","" {
    \\   KeyTime: *2 { a: 0,46186158000 }
    \\   KeyValueFloat: *2 { a: 0,10 }
    \\ }
    \\}
    \\Connections: {
    \\ C: "OO",1,2 C: "OO",2,3 C: "OO",1,4
    \\ C: "OO",5,2 C: "OO",6,2 C: "OP",7,6,"DiffuseColor" C: "OP",7,5,"DiffuseColor" C: "OO",8,7
    \\ C: "OP",12,11,"d|X" C: "OP",11,3,"Lcl Translation" C: "OO",11,10 C: "OO",10,9
    \\}
;

test "selected animated subtree, parent IDs, pivot and non-inherited geometry transform" {
    var m = mesh.Mesh.init(std.testing.allocator);
    defer m.deinit();
    m.pose = .{ .select = "Group", .animation = "Slide", .seconds = 0.5 };
    try parse(&m, scene);
    try std.testing.expectEqual(3, m.catalog.nodes.items.len);
    try std.testing.expectEqual(2, m.triangles.items.len);
    const node = m.catalog.nodes.items[m.triangles.items[0].owner.?];
    try std.testing.expectEqualStrings("Panel", node.name);
    try std.testing.expectEqualStrings("model:3", node.parent.?);
    try std.testing.expectEqual(1, m.catalog.clips.items[0].seconds);
    for (m.points.items[0], mesh.Vec{ 6, -1, 0 }) |got, want| try std.testing.expectApproxEqAbs(want, got, 1e-8);
    try std.testing.expectEqual(mesh.Color{ 0, 255, 0 }, m.triangles.items[0].color.?);
    try std.testing.expectEqual(mesh.Color{ 128, 0, 0 }, m.triangles.items[1].color.?);
}

test "video sidecar is cached across material slots, corner indices retain V flip" {
    const Mock = struct {
        fn load(_: *anyopaque, a: std.mem.Allocator, path: Bytes) ?[]u8 {
            if (!eq(path, "dir/map.png")) return null;
            return a.dupe(u8, "img") catch null;
        }
        fn decode(a: std.mem.Allocator, data: Bytes) Error!mesh.Texture {
            if (!eq(data, "img")) return error.InvalidCad;
            return .{ .width = 1, .height = 1, .rgba = try a.dupe(u8, "abcd") };
        }
    };
    var m = mesh.Mesh.init(std.testing.allocator);
    defer m.deinit();
    m.assets = .{ .ctx = &m, .load = Mock.load };
    m.decode_texture = Mock.decode;
    try parse(&m, scene);
    try std.testing.expectEqual(4, m.triangles.items.len);
    try std.testing.expectEqual(1, m.asset_requests);
    try std.testing.expectEqual(2, m.mappings.count());
    try std.testing.expectEqual([3]UV{ .{ 0, 0 }, .{ 1, 0 }, .{ 1, 1 } }, m.mappings.get(0).?.uv);
    try std.testing.expectEqual(0.75, m.materials.items[m.triangles.items[1].material_id.?].alpha);
}

test "reject cyclic hierarchy and unknown animation" {
    var m = mesh.Mesh.init(std.testing.allocator);
    defer m.deinit();
    try std.testing.expectError(error.InvalidCad, parse(&m, scene ++ "Connections: { C: \"OO\",3,2 }"));
    m.pose.animation = "missing";
    try std.testing.expectError(error.InvalidCad, parse(&m, scene));
}

test "binary model labels and object links select attached mesh" {
    var buf: [512]u8 = undefined;
    const base = try fixture(u32, &buf);
    var w: std.Io.Writer = .fixed(&buf);
    w.end = base.len - 13;
    const model = "I\x02\x00\x00\x00S\x0c\x00\x00\x00Panel\x00\x01ModelS\x04\x00\x00\x00Mesh";
    const link = "S\x02\x00\x00\x00OOI\x01\x00\x00\x00I\x02\x00\x00\x00";
    inline for (.{ "Model", "Connections", "C" }, .{ model, "", link }) |name, props| {
        const children = if (comptime eq(name, "Connections")) 14 + link.len + 13 else 0;
        try w.writeInt(u32, @intCast(w.end + 13 + name.len + props.len + children), .little);
        try w.writeInt(u32, if (props.len == 0) 0 else 3, .little);
        try w.writeInt(u32, props.len, .little);
        try w.writeByte(name.len);
        try w.writeAll(name);
        try w.writeAll(props);
    }
    try w.writeAll(&@as([26]u8, @splat(0)));
    var m = mesh.Mesh.init(std.testing.allocator);
    defer m.deinit();
    m.pose.select = "Panel";
    try parse(&m, w.buffered());
    try std.testing.expectEqualStrings("model:2", m.catalog.nodes.items[m.triangles.items[0].owner.?].id);
}
