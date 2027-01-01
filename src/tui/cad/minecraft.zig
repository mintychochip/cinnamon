//! Static Minecraft geometry, local Java resource packs and Bedrock PNG atlases.
const std = @import("std");
const mesh = @import("mesh.zig");
const Vec = mesh.Vec;
const Error = mesh.Error;
const Value = std.json.Value;
const zero: Vec = @splat(0);
const max_bytes = 8 << 20;
const directions = [_][]const u8{ "west", "east", "down", "up", "north", "south" };

fn get(v: Value, key: []const u8) ?Value {
    return if (v == .object) v.object.get(key) else null;
}

fn array(v: Value) Error![]const Value {
    return if (v == .array) v.array.items else error.InvalidCad;
}

fn number(v: Value) Error!f64 {
    const n: f64 = switch (v) {
        .integer => @floatFromInt(v.integer),
        .float => v.float,
        else => return error.InvalidCad,
    };
    return if (@abs(n) <= 1e9) n else error.InvalidCad;
}

fn vec(v: Value) Error!Vec {
    const a = try array(v);
    if (a.len != 3) return error.InvalidCad;
    return .{ try number(a[0]), try number(a[1]), try number(a[2]) };
}

const UV = [2]f64;
const Rect = [4]f64;

fn coords(comptime n: usize, v: Value) Error![n]f64 {
    const a = try array(v);
    if (a.len != n) return error.InvalidCad;
    var result: [n]f64 = undefined;
    for (&result, a) |*dst, c| dst.* = try number(c);
    return result;
}

fn javaRect(side: usize, a: Vec, b: Vec, face: Value) Error!Rect {
    if (get(face, "uv")) |v| return coords(4, v);
    // Project unrotated block coordinates onto each face in 16-unit space.
    return switch (side) {
        0 => .{ a[2], 16 - b[1], b[2], 16 - a[1] },
        1 => .{ 16 - b[2], 16 - b[1], 16 - a[2], 16 - a[1] },
        2 => .{ a[0], 16 - b[2], b[0], 16 - a[2] },
        3 => .{ a[0], a[2], b[0], b[2] },
        4 => .{ 16 - b[0], 16 - b[1], 16 - a[0], 16 - a[1] },
        else => .{ a[0], 16 - b[1], b[0], 16 - a[1] },
    };
}

fn bedrockRect(side: usize, size: Vec, uv: Value, face: Value, mirror: bool) Error!Rect {
    const x, const y, const z = size;
    if (uv == .object) {
        const u, const v = try coords(2, get(face, "uv") orelse return error.InvalidCad);
        const w, const h = if (get(face, "uv_size")) |s| try coords(2, s) else switch (side) {
            0, 1 => UV{ z, y },
            2, 3 => UV{ x, z },
            else => UV{ x, y },
        };
        // Bedrock's explicit top and bottom start at the opposite corner.
        return if (side == 2 or side == 3) .{ u + w, v + h, u, v } else .{ u, v, u + w, v + h };
    }
    const u, const v = try coords(2, uv);
    const left = u + z;
    const right = left + x;
    const top = v + z;
    const bottom = top + y;
    // Uninflated cube net: up/down above east/north/west/south.
    var r: Rect = switch (if (mirror and side < 2) 1 - side else side) {
        0 => .{ right, top, right + z, bottom },
        1 => .{ u, top, left, bottom },
        2 => .{ right, top, right + x, v },
        3 => .{ left, v, right, top },
        4 => .{ left, top, right, bottom },
        else => .{ right + z, top, right + z + x, bottom },
    };
    if (mirror) std.mem.swap(f64, &r[0], &r[2]);
    return r;
}

fn corners(side: usize, r: Rect, dimensions: UV, rotation: ?Value) Error![4]UV {
    const angle = if (rotation) |v| try number(v) else 0;
    if (@mod(angle, 90) != 0) return error.InvalidCad;
    const turns: usize = @intFromFloat(@mod(angle, 360) / 90);
    // Index of q[0] in clockwise TL, TR, BR, BL order. The emitted
    // vertices run counterclockwise; clockwise texture turns subtract.
    const start = [_]usize{ 3, 2, 3, 0, 2, 3 };
    var result: [4]UV = undefined;
    for (&result, 0..) |*p, i| {
        const c = (start[side] + 8 - i - turns) % 4;
        const u: usize = if (c == 1 or c == 2) 2 else 0;
        const v: usize = if (c >= 2) 3 else 1;
        p.* = .{ r[u] / dimensions[0], r[v] / dimensions[1] };
    }
    return result;
}

const Resource = struct {
    namespace: []const u8,
    path: []const u8,

    fn parse(s: []const u8) ?Resource {
        if (s.len > 512) return null;
        var ns: []const u8 = "minecraft";
        var path = s;
        if (std.mem.findScalar(u8, s, ':')) |split| {
            ns = s[0..split];
            if (!safePath(ns)) return null;
            for (ns) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-' and c != '.') return null;
            path = s[split + 1 ..];
        }
        path = std.mem.cutPrefix(u8, path, "./") orelse path;
        if (!safePath(path)) return null;
        return .{ .namespace = ns, .path = path };
    }

    fn name(r: Resource, buf: *[560]u8, comptime folder: []const u8, comptime extension: []const u8) []const u8 {
        const suffix = if (std.ascii.endsWithIgnoreCase(r.path, extension)) "" else extension;
        return std.fmt.bufPrint(buf, "assets/{s}/" ++ folder ++ "/{s}{s}", .{ r.namespace, r.path, suffix }) catch unreachable;
    }

    // Canonical pack path first, then loose files adjacent to the input.
    fn load(r: Resource, m: *mesh.Mesh, full: []const u8) Error!?[]u8 {
        if (try m.asset(full)) |bytes| return bytes;
        const local = full["assets//".len + r.namespace.len ..];
        if (try m.asset(local)) |bytes| return bytes;
        const relative = local[std.mem.findScalar(u8, local, '/').? + 1 ..];
        if (try m.asset(relative)) |bytes| return bytes;
        const base = std.fs.path.basename(relative);
        return if (base.len == relative.len) null else m.asset(base);
    }
};

fn texturePath(textures: Value, ref: Value) ?Resource {
    var value = ref;
    for (0..32) |_| {
        if (value != .string or value.string.len > 512) return null;
        const key = std.mem.cutPrefix(u8, value.string, "#") orelse return Resource.parse(value.string);
        value = get(textures, key) orelse return null;
    }
    return null;
}

fn safePath(path: []const u8) bool {
    if (path.len > 512 or std.mem.findAny(u8, path, "\\:\x00") != null) return false;
    for (path) |c| if (c < 32 or c == 127) return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
    return true;
}

const Model = union(enum) {
    java: Value,
    bedrock: struct { bones: []const Value, description: Value },
};

// Cache misses too: thousands of faces can share a missing resource.
const Images = struct {
    arena: std.mem.Allocator,
    textures: Value,
    cache: std.StringHashMapUnmanaged(?u32) = .empty,

    fn lookup(images: *Images, m: *mesh.Mesh, ref: Value) Error!?u32 {
        const resource = texturePath(images.textures, ref) orelse return null;
        var buf: [560]u8 = undefined;
        const name = resource.name(&buf, "textures", ".png");
        if (images.cache.get(name)) |id| return id;
        if (images.cache.count() >= 128) return null;
        const id = if (try resource.load(m, name)) |bytes| try decodePng(m, bytes) else null;
        try images.cache.put(images.arena, try images.arena.dupe(u8, name), id);
        return id;
    }
};

fn decodePng(m: *mesh.Mesh, bytes: []u8) Error!?u32 {
    defer m.gpa.free(bytes);
    return m.addTexture(bytes) catch |err| switch (err) {
        error.InvalidCad, error.UnsupportedCad => null,
        else => return err,
    };
}

const Atlas = struct { id: u32, dimensions: UV };

fn bedrockAtlas(m: *mesh.Mesh, desc: Value) Error!?Atlas {
    const path = m.pose.texture orelse return null;
    if (!safePath(path)) return null;
    var buf: [528]u8 = undefined;
    const name = if (std.ascii.endsWithIgnoreCase(path, ".png")) path else std.fmt.bufPrint(&buf, "{s}.png", .{path}) catch return null;
    const id = try decodePng(m, try m.asset(name) orelse return null) orelse return null;
    const tex = m.textures.items[id];
    const width = get(desc, "texture_width") orelse get(desc, "texturewidth");
    const height = get(desc, "texture_height") orelse get(desc, "textureheight");
    const w: f64 = if (width) |v| try number(v) else @floatFromInt(tex.width);
    const h: f64 = if (height) |v| try number(v) else @floatFromInt(tex.height);
    if (w < 1 or h < 1) return error.InvalidCad;
    return .{ .id = id, .dimensions = .{ w, h } };
}

const Surface = union(enum) {
    java: *Images,
    bedrock: struct { atlas: ?Atlas, size: Vec, uv: Value, mirror: bool },

    fn map(surface: Surface, m: *mesh.Mesh, first: usize, side: usize, from: Vec, to: Vec, face: Value) Error!void {
        var id: u32 = undefined;
        const uv = switch (surface) {
            .java => |images| blk: {
                id = try images.lookup(m, get(face, "texture") orelse return) orelse return;
                break :blk try corners(side, try javaRect(side, from, to, face), .{ 16, 16 }, get(face, "rotation"));
            },
            .bedrock => |skin| blk: {
                const atlas = skin.atlas orelse return;
                if (skin.uv == .null or (skin.uv == .object and get(face, "uv") == null)) return;
                id = atlas.id;
                const rect = try bedrockRect(side, skin.size, skin.uv, face, skin.mirror);
                break :blk try corners(side, rect, atlas.dimensions, get(face, "uv_rotation") orelse get(face, "rotation"));
            },
        };
        try m.mapTexture(first, id, .{ uv[0], uv[1], uv[2] });
        try m.mapTexture(first + 1, id, .{ uv[0], uv[2], uv[3] });
    }
};

fn hasCubes(bones: []const Value) bool {
    for (bones) |bone| {
        const cubes = array(get(bone, "cubes") orelse continue) catch continue;
        for (cubes) |cube| {
            _ = vec(get(cube, "origin") orelse continue) catch continue;
            _ = vec(get(cube, "size") orelse continue) catch continue;
            return true;
        }
    }
    return false;
}

const Budget = struct {
    bytes_left: usize = max_bytes,
    tokens_left: usize = 400_000,
};

fn document(arena: std.mem.Allocator, bytes: []const u8, budget: *Budget) Error!Value {
    if (bytes.len > budget.bytes_left) return error.CadTooLarge;
    budget.bytes_left -= bytes.len;
    const text = std.mem.cutPrefix(u8, bytes, "\xef\xbb\xbf") orelse bytes;
    // Limit DOM expansion even for dense arrays of tiny values.
    var count: usize = 0;
    var depth: usize = 0;
    var quoted = false;
    var i: usize = 0;
    while (i < text.len) : (i += 1) switch (text[i]) {
        '"' => quoted = !quoted,
        '\\' => if (quoted) {
            i += 1;
        },
        '{', '[' => if (!quoted) {
            depth += 1;
            if (depth > 64) return error.CadTooLarge;
            count += 1;
        },
        '}', ']' => if (!quoted) {
            depth -|= 1;
        },
        ',', ':' => if (!quoted) {
            count += 1;
        },
        else => {},
    };
    if (count > budget.tokens_left) return error.CadTooLarge;
    budget.tokens_left -= count;
    // Parent files are released as soon as their DOM is built.
    const root = std.json.parseFromSliceLeaky(Value, arena, text, .{ .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidCad,
    };
    if (root != .object) return error.UnsupportedCad;
    for ([_][]const u8{ "meta", "outliner", "asset", "meshes" }) |key|
        if (get(root, key) != null) return error.UnsupportedCad;
    return root;
}

fn identify(arena: std.mem.Allocator, bytes: []const u8, budget: *Budget) Error!Model {
    const root = try document(arena, bytes, budget);
    if (get(root, "minecraft:geometry")) |list| {
        for (try array(list)) |geo| {
            const bones = try array(get(geo, "bones") orelse continue);
            if (hasCubes(bones)) return .{ .bedrock = .{ .bones = bones, .description = get(geo, "description") orelse geo } };
        }
    }
    // Pre-1.12 geometry is keyed by identifier rather than wrapped in an array.
    for (root.object.keys(), root.object.values()) |key, geo| {
        if (!std.mem.startsWith(u8, key, "geometry.")) continue;
        const bones = try array(get(geo, "bones") orelse continue);
        if (hasCubes(bones)) return .{ .bedrock = .{ .bones = bones, .description = get(geo, "description") orelse geo } };
    }
    const elements = if (get(root, "elements")) |v| try array(v) else &.{};
    if (elements.len == 0) {
        const parent = get(root, "parent") orelse return error.UnsupportedCad;
        if (parent != .string or Resource.parse(parent.string) == null) return error.UnsupportedCad;
        // A generic parent property alone is not evidence of a Java model.
        if (get(root, "textures")) |textures| {
            if (textures != .object) return error.UnsupportedCad;
        } else if (std.mem.findScalar(u8, parent.string, ':') == null and
            !std.mem.startsWith(u8, parent.string, "block/") and !std.mem.startsWith(u8, parent.string, "item/")) return error.UnsupportedCad;
        return .{ .java = root };
    }
    for (elements) |element| {
        _ = try vec(get(element, "from") orelse return error.InvalidCad);
        _ = try vec(get(element, "to") orelse return error.InvalidCad);
        const faces = get(element, "faces") orelse continue;
        for (directions) |key| {
            const face = get(faces, key) orelse continue;
            if (face == .object) return .{ .java = root };
        }
    }
    return error.UnsupportedCad;
}

pub fn sniff(bytes: []const u8) bool {
    const text = std.mem.trimStart(u8, bytes, " \r\n\t\xef\xbb\xbf");
    if (text.len == 0 or text[0] != '{') return false;
    if (bytes.len > max_bytes or (std.mem.find(u8, bytes, "\"elements\"") == null and std.mem.find(u8, bytes, "\"parent\"") == null and
        std.mem.find(u8, bytes, "\"minecraft:geometry\"") == null and std.mem.find(u8, bytes, "\"geometry.") == null)) return false;
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    var budget: Budget = .{};
    _ = identify(arena.allocator(), bytes, &budget) catch return false;
    return true;
}

pub fn parse(m: *mesh.Mesh, bytes: []const u8) Error!void {
    var arena = std.heap.ArenaAllocator.init(m.gpa);
    defer arena.deinit();
    const before = m.triangles.items.len;
    var budget: Budget = .{};
    switch (try identify(arena.allocator(), bytes, &budget)) {
        .java => |model| {
            if (m.pose.texture != null) return error.UnsupportedCad;
            try javaModel(m, arena.allocator(), model, &budget);
        },
        .bedrock => |model| try bedrock(m, arena.allocator(), model.bones, model.description),
    }
    if (m.triangles.items.len == before) return error.UnsupportedCad;
}

// Walk towards the root. The first nonempty geometry and first definition
// of each variable win. Resolve aliases only after seeing every override.
fn javaModel(m: *mesh.Mesh, arena: std.mem.Allocator, child: Value, budget: *Budget) Error!void {
    var images: Images = .{ .arena = arena, .textures = .{ .object = .empty } };
    var elements: []const Value = &.{};
    var visited: std.StringHashMapUnmanaged(void) = .empty;
    var current = child;
    while (true) {
        if (elements.len == 0) {
            if (get(current, "elements")) |v| elements = try array(v);
        }
        if (get(current, "textures")) |textures| {
            if (textures != .object) return error.InvalidCad;
            for (textures.object.keys(), textures.object.values()) |key, value| {
                if (images.textures.object.contains(key)) continue;
                try images.textures.object.put(arena, key, value);
            }
        }
        const ref = get(current, "parent") orelse break;
        if (ref != .string) return error.InvalidCad;
        const parent = Resource.parse(ref.string) orelse return error.InvalidCad;
        var buf: [560]u8 = undefined;
        const name = parent.name(&buf, "models", ".json");
        if (visited.contains(name)) return error.InvalidCad;
        if (visited.count() >= 32) return error.CadTooLarge;
        try visited.put(arena, try arena.dupe(u8, name), {});
        const bytes = try parent.load(m, name) orelse {
            // Packs often omit vanilla models. Never replace a supplied file.
            if (std.mem.eql(u8, parent.namespace, "minecraft"))
                try vanillaCube(m, &images, std.mem.cutSuffix(u8, parent.path, ".json") orelse parent.path, elements.len == 0);
            break;
        };
        defer m.gpa.free(bytes);
        current = try document(arena, bytes, budget);
    }
    for (elements) |element| try java(m, element, &images);
}

fn vanillaCube(m: *mesh.Mesh, images: *Images, path: []const u8, emit: bool) Error!void {
    const cube = std.mem.cutPrefix(u8, path, "block/") orelse return;
    // Face order matches directions. Child direction-specific slots still win.
    const slots: [6][]const u8 = if (std.mem.eql(u8, cube, "cube_all"))
        @splat("#all")
    else if (std.mem.eql(u8, cube, "cube_bottom_top"))
        .{ "#side", "#side", "#bottom", "#top", "#side", "#side" }
    else if (std.mem.eql(u8, cube, "cube_column"))
        .{ "#side", "#side", "#end", "#end", "#side", "#side" }
    else if (std.mem.eql(u8, cube, "cube_top"))
        .{ "#side", "#side", "#side", "#top", "#side", "#side" }
    else if (std.mem.eql(u8, cube, "orientable"))
        .{ "#side", "#side", "#top", "#top", "#front", "#side" }
    else if (std.mem.eql(u8, cube, "orientable_with_bottom"))
        .{ "#side", "#side", "#bottom", "#top", "#front", "#side" }
    else if (std.mem.eql(u8, cube, "cube"))
        .{ "#west", "#east", "#down", "#up", "#north", "#south" }
    else
        return;
    for (directions, slots) |key, slot| {
        if (std.mem.eql(u8, key, slot[1..]) or images.textures.object.contains(key)) continue;
        try images.textures.object.put(images.arena, key, .{ .string = slot });
    }
    if (!emit) return;
    var faces: Value = .{ .object = .empty };
    inline for (directions) |key| {
        var face: Value = .{ .object = .empty };
        try face.object.put(images.arena, "texture", .{ .string = "#" ++ key });
        try faces.object.put(images.arena, key, face);
    }
    try box(m, zero, @splat(16), .{}, faces, .{ .java = images });
}

const Transform = struct {
    basis: [3]Vec = .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } },
    offset: Vec = zero,

    fn apply(t: Transform, p: Vec) Vec {
        var result = t.offset;
        for (t.basis, p) |axis, c| result = mesh.add(result, mesh.mul(axis, c));
        return result;
    }

    // Append a local rotation to a parent transform. Both pivots and cube
    // positions are absolute in the unposed model, not parent-relative.
    fn rotate(t: *Transform, pivot: Vec, axis: usize, degrees: f64, rescale: bool) Error!void {
        const angle = std.math.degreesToRadians(degrees);
        const c = @cos(angle);
        const s = @sin(angle);
        if (rescale and @abs(c) < 1e-6) return error.InvalidCad;
        const scale = if (rescale) 1 / @abs(c) else 1;
        const fixed = t.apply(pivot);
        const j = (axis + 1) % 3;
        const k = (axis + 2) % 3;
        const a = t.basis[j];
        const b = t.basis[k];
        t.basis[j] = mesh.add(mesh.mul(a, c * scale), mesh.mul(b, s * scale));
        t.basis[k] = mesh.sub(mesh.mul(b, c * scale), mesh.mul(a, s * scale));
        t.offset = mesh.add(t.offset, mesh.sub(fixed, t.apply(pivot)));
    }

    fn pose(t: *Transform, item: Value) Error!void {
        const rotation = try vec(get(item, "rotation") orelse return);
        const pivot = if (get(item, "pivot")) |v| mirrored(try vec(v)) else zero;
        // Bedrock's X runs left; convert its Euler angles to ZYX in our basis.
        try t.rotate(pivot, 2, rotation[2], false);
        try t.rotate(pivot, 1, -rotation[1], false);
        try t.rotate(pivot, 0, -rotation[0], false);
    }
};

fn mirrored(p: Vec) Vec {
    return .{ -p[0], p[1], p[2] };
}

fn java(m: *mesh.Mesh, element: Value, images: *Images) Error!void {
    const from = try vec(get(element, "from") orelse return error.InvalidCad);
    const to = try vec(get(element, "to") orelse return error.InvalidCad);
    var t: Transform = .{};
    if (get(element, "rotation")) |r| {
        const pivot = try vec(get(r, "origin") orelse return error.InvalidCad);
        const axis = get(r, "axis") orelse return error.InvalidCad;
        if (axis != .string or axis.string.len != 1) return error.InvalidCad;
        const index = std.mem.findScalar(u8, "xyz", axis.string[0]) orelse return error.InvalidCad;
        const degrees = try number(get(r, "angle") orelse return error.InvalidCad);
        const rescale = get(r, "rescale") orelse Value{ .bool = false };
        if (rescale != .bool) return error.InvalidCad;
        try t.rotate(pivot, index, degrees, rescale.bool);
    }
    const faces = get(element, "faces") orelse return error.InvalidCad;
    if (faces != .object) return error.InvalidCad;
    try box(m, from, to, t, faces, .{ .java = images });
}

const Bone = struct {
    parent: ?usize = null,
    world: ?Transform = null,
    visiting: bool = false,
    name: ?[]const u8 = null,
    selected: bool = false,

    fn resolve(all: []Bone, items: []const Value, index: usize, depth: usize) Error!Transform {
        const bone = &all[index];
        if (bone.world) |t| return t;
        if (bone.visiting) return error.InvalidCad;
        if (depth >= 128) return error.CadTooLarge;
        bone.visiting = true;
        var t: Transform = if (bone.parent) |p| try resolve(all, items, p, depth + 1) else .{};
        if (bone.parent) |p| bone.selected = bone.selected or all[p].selected;
        try t.pose(items[index]);
        bone.world = t;
        return t;
    }
};

fn bedrock(m: *mesh.Mesh, arena: std.mem.Allocator, items: []const Value, desc: Value) Error!void {
    if (items.len > 8192) return error.CadTooLarge;
    var names: std.StringHashMapUnmanaged(usize) = .empty;
    const bones = try arena.alloc(Bone, items.len);
    for (items, bones, 0..) |item, *bone, i| {
        bone.* = .{ .selected = m.pose.select == null };
        const name = get(item, "name") orelse continue;
        if (name != .string or names.contains(name.string)) return error.InvalidCad;
        try names.put(arena, name.string, i);
        bone.name = name.string;
        if (m.pose.select) |sel| bone.selected = std.mem.eql(u8, sel, name.string);
    }
    for (items, bones) |item, *bone| {
        const parent = get(item, "parent") orelse continue;
        if (parent != .string) return error.InvalidCad;
        bone.parent = names.get(parent.string) orelse return error.InvalidCad;
    }
    const atlas = try bedrockAtlas(m, desc);
    defer m.catalog.use(null);
    for (items, bones, 0..) |item, bone, i| {
        const world = try Bone.resolve(bones, items, i, 0);
        if (bone.name) |name| {
            try m.catalog.node(m.gpa, name, name, if (bone.parent) |p| bones[p].name else null);
        } else m.catalog.use(null);
        if (!bones[i].selected) continue;
        const cubes = try array(get(item, "cubes") orelse continue);
        const inflate = if (get(item, "inflate")) |v| try number(v) else 0;
        for (cubes) |cube| {
            const origin = try vec(get(cube, "origin") orelse return error.InvalidCad);
            const size = try vec(get(cube, "size") orelse return error.InvalidCad);
            const pad: Vec = @splat(if (get(cube, "inflate")) |v| try number(v) else inflate);
            var t = world;
            try t.pose(cube);
            const uv = get(cube, "uv") orelse Value.null;
            // Restore low-to-high X so west/east and winding agree with
            // the other axes after the change of handedness.
            var from = mirrored(mesh.sub(origin, pad));
            var to = mirrored(mesh.add(mesh.add(origin, size), pad));
            std.mem.swap(f64, &from[0], &to[0]);
            const mirror = get(cube, "mirror") orelse get(item, "mirror") orelse Value{ .bool = false };
            if (mirror != .bool) return error.InvalidCad;
            try box(m, from, to, t, if (uv == .object) uv else null, .{ .bedrock = .{ .atlas = atlas, .size = size, .uv = uv, .mirror = mirror.bool } });
        }
    }
}

fn box(m: *mesh.Mesh, from: Vec, to: Vec, t: Transform, faces: ?Value, surface: Surface) Error!void {
    // Corner bits select the X, Y and Z endpoints. Skip zero-area sides
    // but retain planar elements (common for leaves and crossed sprites).
    const quads = [6][4]usize{ .{ 0, 4, 6, 2 }, .{ 1, 3, 7, 5 }, .{ 0, 1, 5, 4 }, .{ 2, 6, 7, 3 }, .{ 0, 2, 3, 1 }, .{ 4, 5, 7, 6 } };
    var ids: [8]?u32 = @splat(null);
    for (quads, directions, 0..) |q, key, side| {
        const face = if (faces) |mask| get(mask, key) orelse continue else Value.null;
        if (faces != null and face != .object) return error.InvalidCad;
        const j = (side / 2 + 1) % 3;
        const k = (side / 2 + 2) % 3;
        if (from[j] == to[j] or from[k] == to[k]) continue;
        for (q) |i| {
            if (ids[i] != null) continue;
            const p = t.apply(.{ if (i & 1 == 0) from[0] else to[0], if (i & 2 == 0) from[1] else to[1], if (i & 4 == 0) from[2] else to[2] });
            ids[i] = try m.point(.{ p[0], -p[2], p[1] });
        }
        try m.triangle(.{ ids[q[0]].?, ids[q[1]].?, ids[q[2]].? }, null);
        try m.triangle(.{ ids[q[0]].?, ids[q[2]].?, ids[q[3]].? }, null);
        try surface.map(m, m.triangles.items.len - 2, side, from, to, face);
    }
}

test "Java selected face, pivot and perpendicular rescaling" {
    const json =
        \\{"elements":[{"from":[1,0,0],"to":[3,2,1],"faces":{"north":{"texture":"#a"}},
        \\"rotation":{"origin":[1,0,0],"axis":"z","angle":45,"rescale":true}}]}
    ;
    try std.testing.expect(sniff(json));
    var m = mesh.Mesh.init(std.testing.allocator);
    defer m.deinit();
    try parse(&m, json);
    try std.testing.expectEqual(2, m.triangles.items.len);
    try std.testing.expectEqual(4, m.points.items.len);
    for (m.points.items[2], Vec{ 1, 0, 4 }) |got, want| try std.testing.expectApproxEqAbs(want, got, 1e-8);
}

test "Bedrock composes cube and forward parent rotations around absolute pivots" {
    const json =
        \\{"minecraft:geometry":[{"bones":[
        \\{"name":"child","parent":"root","inflate":1,"cubes":[
        \\{"origin":[1,1,1],"size":[2,2,2],"rotation":[0,0,90],"pivot":[1,0,0]}]},
        \\{"name":"root","pivot":[0,1,0],"rotation":[0,0,90]}]}]}
    ;
    try std.testing.expect(sniff(json));
    var m = mesh.Mesh.init(std.testing.allocator);
    defer m.deinit();
    try parse(&m, json);
    try std.testing.expectEqual(12, m.triangles.items.len);
    try std.testing.expectEqual(8, m.points.items.len);
    // Two quarter turns put the low-X corner on the right. Test both
    // corners, independent of which face the tessellator emits first.
    for ([_]Vec{ .{ 0, 0, 0 }, .{ 4, -4, -4 } }) |want| {
        for (m.points.items) |p| {
            const d = mesh.sub(p, want);
            if (mesh.dot(d, d) < 1e-16) break;
        } else return error.MissingCorner;
    }
    const raster = try m.render(std.testing.allocator, 80, 80);
    defer std.testing.allocator.free(raster.rgba);
}

test "reject other JSON model families, cycles and excessive nesting" {
    const element =
        \\"elements":[{"from":[0,0,0],"to":[1,1,1],"faces":{"up":{}}}]}
    ;
    try std.testing.expect(!sniff("{\"meta\":{},\"outliner\":[]," ++ element));
    try std.testing.expect(!sniff("{\"asset\":{}," ++ element));
    try std.testing.expect(!sniff("{\"geometry.data\":{\"bones\":[{}]}}"));
    try std.testing.expect(!sniff("{\"nested\":{" ++ element ++ "}"));
    try std.testing.expect(!sniff("{\"elements\":[{\"from\":1,\"to\":2}]}"));
    var m = mesh.Mesh.init(std.testing.allocator);
    defer m.deinit();
    try std.testing.expectError(error.InvalidCad, parse(&m,
        \\{"geometry.a":{"bones":[{"name":"a","parent":"a","cubes":[{"origin":[0,0,0],"size":[1,1,1]}]}]}}
    ));
    try std.testing.expectError(error.CadTooLarge, parse(&m, &@as([65]u8, @splat(91))));
}

test "Bedrock west is the low X face after mirroring the cube" {
    var m = mesh.Mesh.init(std.testing.allocator);
    defer m.deinit();
    try parse(&m,
        \\{"minecraft:geometry":[{"bones":[{"name":"body","cubes":[
        \\{"origin":[0,0,0],"size":[5,2,3],"uv":{"west":{"uv":[0,0]}}}]}]}]}
    );
    try std.testing.expectEqual(4, m.points.items.len);
    for (m.points.items) |p| try std.testing.expectEqual(-5, p[0]);
}

test "Minecraft rotated projection and mirrored box atlas" {
    const north = try javaRect(4, .{ 1, 2, 3 }, .{ 5, 6, 7 }, .null);
    try std.testing.expectEqual(Rect{ 11, 10, 15, 14 }, north);
    const turned = try corners(4, north, .{ 16, 16 }, .{ .integer = 90 });
    try std.testing.expectEqual(UV{ 15.0 / 16.0, 10.0 / 16.0 }, turned[0]);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const uv = try std.json.parseFromSliceLeaky(Value, arena.allocator(), "[2,3]", .{});
    try std.testing.expectEqual(Rect{ 5, 6, 2, 12 }, try bedrockRect(0, .{ 4, 6, 3 }, uv, .null, true));
    try std.testing.expectEqual(Rect{ 9, 6, 13, 3 }, try bedrockRect(2, .{ 4, 6, 3 }, uv, .null, false));
}

test "Minecraft local texture aliases terminate safely" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const textures = try std.json.parseFromSliceLeaky(Value, arena.allocator(),
        \\{"wall":"#tile","tile":"minecraft:block/stone","loop":"#loop"}
    , .{});
    try std.testing.expectEqualStrings("block/stone", texturePath(textures, .{ .string = "#wall" }).?.path);
    for ([_][]const u8{ "#loop", "#missing", "/x", "a/../b", "../x", "C:/x", "a\\b", "a/.." }) |bad|
        try std.testing.expect(texturePath(textures, .{ .string = bad }) == null);
}

const TestImage = struct {
    fn load(_: *anyopaque, gpa: std.mem.Allocator, name: []const u8) ?[]u8 {
        if (!std.mem.eql(u8, name, "stone.png")) return null;
        return gpa.dupe(u8, "mock") catch null;
    }

    fn decode(gpa: std.mem.Allocator, bytes: []const u8) Error!mesh.Texture {
        if (!std.mem.eql(u8, bytes, "mock")) return error.InvalidCad;
        return .{ .width = 2, .height = 2, .rgba = try gpa.alloc(u8, 16) };
    }

    fn attach(m: *mesh.Mesh) void {
        m.assets = .{ .ctx = m, .load = load };
        m.decode_texture = decode;
    }
};

test "Java inherits geometry and late-bound texture aliases across namespaces" {
    const Pack = struct {
        fn load(_: *anyopaque, gpa: std.mem.Allocator, name: []const u8) ?[]u8 {
            const bytes: []const u8 = if (std.mem.eql(u8, name, "assets/demo/models/block/middle.json"))
                \\{"parent":"block/base","textures":{"tile":"#color","color":"wrong"}}
            else if (std.mem.eql(u8, name, "assets/minecraft/models/block/base.json"))
                \\{"textures":{"face":"#tile"},"elements":[{"from":[0,0,0],"to":[3,3,3],"faces":{"up":{"texture":"#face"},"west":{"texture":"other:block/stone"}}}]}
            else if (std.mem.eql(u8, name, "assets/demo/textures/block/stone.png") or
                std.mem.eql(u8, name, "assets/other/textures/block/stone.png")) "mock" else return null;
            return gpa.dupe(u8, bytes) catch null;
        }
    };
    const child =
        \\{"parent":"demo:block/middle","textures":{"color":"demo:block/stone"}
    ;
    for ([_][]const u8{
        child ++ "}",
        child ++
            \\,"elements":[{"from":[0,0,0],"to":[1,1,1],"faces":{"south":{"texture":"#face"}}}]}
    }, 1..) |json, i| {
        var m = mesh.Mesh.init(std.testing.allocator);
        defer m.deinit();
        m.assets = .{ .ctx = &m, .load = Pack.load };
        m.decode_texture = TestImage.decode;
        try std.testing.expect(sniff(json));
        try parse(&m, json);
        const faces = 3 - i;
        try std.testing.expectEqual(faces, m.textures.items.len);
        try std.testing.expectEqual(2 + faces, m.asset_requests);
        try std.testing.expectEqual(2 * faces, m.triangles.items.len);
        try std.testing.expectEqual(2 * faces, m.mappings.count());
    }
}

test "Java parent-only sniffing and absent vanilla cube models" {
    try std.testing.expect(sniff("{\"parent\":\"block/cube_all\"}"));
    for ([_][]const u8{
        \\{"parent":"root"}
        ,
        \\{"parent":"block/cube_all","asset":{"version":"2.0"}}
        ,
        \\{"parent":"block/cube_all","meta":{},"outliner":[]}
        ,
        \\{"parent":"demo:../outside","textures":{}}
        ,
        \\{"parent":"https://example.com/a"}
    }) |bad| try std.testing.expect(!sniff(bad));
    var m = mesh.Mesh.init(std.testing.allocator);
    defer m.deinit();
    TestImage.attach(&m);
    try parse(&m,
        \\{"parent":"minecraft:block/cube_all","textures":{"all":"stone","up":"#missing"}}
    );
    try std.testing.expectEqual(12, m.triangles.items.len);
    try std.testing.expectEqual(10, m.mappings.count());
    try std.testing.expectEqual(1, m.textures.items.len);
}

test "Java bounds parent traversal and rejects unsafe references before asset lookup" {
    const Pack = struct {
        fn load(ctx: *anyopaque, gpa: std.mem.Allocator, name: []const u8) ?[]u8 {
            const m: *mesh.Mesh = @ptrCast(@alignCast(ctx));
            if (std.mem.endsWith(u8, name, "/loop.json"))
                return gpa.dupe(u8, "{\"parent\":\"minecraft:block/loop.json\"}") catch null;
            return std.fmt.allocPrint(gpa, "{{\"parent\":\"block/{d}\"}}", .{m.asset_requests}) catch null;
        }
    };
    var m = mesh.Mesh.init(std.testing.allocator);
    defer m.deinit();
    m.assets = .{ .ctx = &m, .load = Pack.load };
    try std.testing.expectError(error.InvalidCad, parse(&m,
        \\{"parent":"../bad","elements":[{"from":[0,0,0],"to":[1,1,1],"faces":{"up":{}}}]}
    ));
    try std.testing.expectEqual(0, m.asset_requests);
    try std.testing.expectError(error.InvalidCad, parse(&m, "{\"parent\":\"block/loop\"}"));
    try std.testing.expectEqual(1, m.asset_requests);
    try std.testing.expectError(error.CadTooLarge, parse(&m, "{\"parent\":\"block/0\"}"));
    try std.testing.expectEqual(33, m.asset_requests);
}

test "Java caches local PNGs across aliases and maps only textured faces" {
    var m = mesh.Mesh.init(std.testing.allocator);
    defer m.deinit();
    TestImage.attach(&m);
    try parse(&m,
        \\{"textures":{"main":"minecraft:block/stone","tile":"#main"},
        \\"elements":[{"from":[0,0,0],"to":[16,16,16],"faces":{
        \\"north":{"texture":"#tile","uv":[2,4,8,12],"rotation":90},
        \\"south":{"texture":"#main"},"east":{"texture":"../stone"}}}]}
    );
    try std.testing.expectEqual(1, m.textures.items.len);
    try std.testing.expectEqual(4, m.asset_requests);
    try std.testing.expectEqual(4, m.mappings.count());
    try std.testing.expectEqual(UV{ 0.5, 0.25 }, m.mappings.get(2).?.uv[0]);
    try std.testing.expectEqual(UV{ 0, 1 }, m.mappings.get(4).?.uv[0]);
}

test "Bedrock selection retains forward parents, box and per-face UVs" {
    var m = mesh.Mesh.init(std.testing.allocator);
    defer m.deinit();
    TestImage.attach(&m);
    m.pose = .{ .select = "arm", .texture = "stone.png" };
    try parse(&m,
        \\{"minecraft:geometry":[{"description":{"texture_width":16,"texture_height":8},"bones":[
        \\{"name":"hand","parent":"arm","cubes":[
        \\{"origin":[0,0,0],"size":[2,2,2],"uv":{"south":{"uv":[4,4],"uv_size":[-2,2],"uv_rotation":90}}},
        \\{"origin":[2,0,0],"size":[2,2,2],"uv":[0,0]}]},
        \\{"name":"arm","parent":"base"},
        \\{"name":"base","cubes":[{"origin":[0,0,0],"size":[1,1,1]}]}]}]}
    );
    try std.testing.expectEqual(3, m.catalog.nodes.items.len);
    try std.testing.expectEqualStrings("arm", m.catalog.nodes.items[0].parent.?);
    try std.testing.expectEqual(14, m.triangles.items.len);
    for (m.triangles.items) |tri| try std.testing.expectEqual(0, tri.owner.?);
    try std.testing.expectEqual(14, m.mappings.count());
    try std.testing.expectEqual(UV{ 0.125, 0.75 }, m.mappings.get(0).?.uv[0]);
    try std.testing.expectEqual(UV{ 0.25, 0.5 }, m.mappings.get(2).?.uv[0]);
}
