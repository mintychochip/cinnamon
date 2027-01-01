//! Blockbench projects, optionally posed at a keyframe time. Cubes and group
//! pivots use model coordinates; mesh vertices are relative to their pivot.
const std = @import("std");
const mesh = @import("mesh.zig");
const meshes = @import("meshes.zig");
const timeline = @import("bbtimeline.zig");
const Value = std.json.Value;
const Error = mesh.Error;
const Vec = mesh.Vec;
const Transform = meshes.Transform;
const Text = []const u8;

pub fn sniff(bytes: []const u8) bool {
    const text = std.mem.trimStart(u8, bytes, " \r\n\t\xef\xbb\xbf");
    if (text.len == 0 or text[0] != '{') return false;
    for ([_]Text{ "\"meta\"", "\"format_version\"", "\"elements\"" }) |name|
        if (std.mem.find(u8, text, name) == null) return false;
    return true;
}

// Embedded images cost bytes, but lots of tiny objects can cost much
// more than their text. Bound both before building the JSON tree.
fn checkSize(bytes: Text) Error!void {
    if (bytes.len > 64 << 20) return error.CadTooLarge;
    var quoted = false;
    var count: usize = 0;
    var depth: usize = 0;
    var i: usize = 0;
    while (i < bytes.len) : (i += 1) {
        const c = bytes[i];
        if (c == '"') {
            quoted = !quoted;
        } else if (quoted) {
            if (c == '\\') i += 1;
        } else switch (c) {
            '[', '{' => {
                depth += 1;
                if (depth > 128) return error.CadTooLarge;
                count += 1;
            },
            ']', '}' => depth -|= 1,
            ',', ':' => count += 1,
            else => {},
        }
    }
    if (count > 1_000_000) return error.CadTooLarge;
}

pub fn parse(m: *mesh.Mesh, bytes: []const u8) Error!void {
    try checkSize(bytes);
    var arena: std.heap.ArenaAllocator = .init(m.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const json = std.mem.cutPrefix(u8, bytes, "\xef\xbb\xbf") orelse bytes;
    const root = std.json.parseFromSliceLeaky(Value, a, json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidCad,
    };
    const meta = try required(root, "meta");
    const version = try required(meta, "format_version");
    if (version != .string or version.string.len == 0) return error.InvalidCad;
    const elements = try list(try required(root, "elements"));
    var reader: Reader = .{ .m = m, .cutter = .{ .arena = a } };
    reader.box_uv = flag(meta, "box_uv");
    for (elements, 0..) |el, i| {
        if (el != .object) return error.InvalidCad;
        if (field(el, "uuid")) |id| {
            const entry = try reader.ids.getOrPut(a, try key(id));
            if (entry.found_existing) return error.InvalidCad;
            entry.value_ptr.* = i;
        }
    }
    if (field(root, "groups")) |groups| for (try list(groups)) |group| {
        const entry = try reader.groups.getOrPut(a, try key(try required(group, "uuid")));
        if (entry.found_existing) return error.InvalidCad;
        entry.value_ptr.* = group;
    };
    reader.elements = elements;
    reader.used = try a.alloc(bool, elements.len);
    @memset(reader.used, false);
    // Blockbench is Y-up, with +Z towards the front.
    const at: Transform = .{ 1, 0, 0, 0, 0, 1, 0, -1, 0, 0, 0, 0 };
    const before = m.triangles.items.len + m.lines.items.len;
    if (field(root, "animations")) |clips| try reader.animations(try list(clips), version.string);
    if (field(root, "textures")) |textures| try reader.loadTextures(try list(textures), timeline.get(root, "resolution"));
    const scene: Reader.Branch = .{ .at = at, .selected = m.pose.select == null };
    if (field(root, "outliner")) |tree| try reader.walk(try list(tree), scene);
    for (elements, reader.used) |el, used| if (!used) try reader.element(el, scene);
    if (m.triangles.items.len + m.lines.items.len == before) return error.UnsupportedCad;
}

fn field(v: Value, name: Text) ?Value {
    return if (v == .object) v.object.get(name) else null;
}

fn required(v: Value, name: Text) Error!Value {
    return field(v, name) orelse error.InvalidCad;
}

fn list(v: Value) Error![]const Value {
    return if (v == .array) v.array.items else error.InvalidCad;
}

fn key(v: Value) Error!Text {
    if (v != .string or v.string.len == 0 or v.string.len > 256) return error.InvalidCad;
    return v.string;
}

fn number(v: Value) Error!f64 {
    const n: f64 = switch (v) {
        .integer => @floatFromInt(v.integer),
        .float => v.float,
        else => return error.InvalidCad,
    };
    return if (@abs(n) <= 1e15) n else error.InvalidCad;
}

fn vector(v: Value) Error!Vec {
    const values = try list(v);
    if (values.len != 3) return error.InvalidCad;
    var out: Vec = undefined;
    for (&out, values) |*x, value| x.* = try number(value);
    return out;
}

fn visible(v: Value) Error!bool {
    if (v != .object) return error.InvalidCad;
    const show = field(v, "visibility") orelse return true;
    return if (show == .bool) show.bool else error.InvalidCad;
}

fn transform(v: Value, parent: Transform, relative: bool, pose: timeline.Pose) Error!Transform {
    const pivot: Vec = if (field(v, "origin")) |p| try vector(p) else @splat(0);
    var t = meshes.identity;
    for (pose.scale, 0..) |s, axis| t[axis * 4] = s;
    const rest: Vec = if (field(v, "rotation")) |rot| try vector(rot) else @splat(0);
    // Blockbench's ZYX Euler order: apply X first to a point.
    for (mesh.add(rest, pose.rotation), 0..) |angle, axis| {
        if (angle == 0) continue;
        const rad = std.math.degreesToRadians(angle);
        const j = (axis + 1) % 3;
        const k = (axis + 2) % 3;
        var r = meshes.identity;
        r[j * 3 + j] = @cos(rad);
        r[k * 3 + k] = @cos(rad);
        r[j * 3 + k] = @sin(rad);
        r[k * 3 + j] = -@sin(rad);
        t = meshes.compose(t, r);
    }
    const moved = mesh.add(pivot, pose.position);
    t[9..12].* = if (relative) moved else mesh.sub(moved, meshes.apply(t, pivot));
    return meshes.compose(t, parent);
}

const UV = [2]f64;
const Texture = struct {
    id: u32,
    width: f64,
    height: f64,

    fn normalize(tex: Texture, u: Value, v: Value) Error!UV {
        return .{ try number(u) / tex.width, try number(v) / tex.height };
    }
};

fn dimension(v: Value) ?f64 {
    const n = number(v) catch return null;
    return if (n >= 1) n else null;
}

fn addImage(m: *mesh.Mesh, bytes: Text) Error!?u32 {
    return m.addTexture(bytes) catch |err| switch (err) {
        error.UnsupportedCad, error.InvalidCad => null,
        else => return err,
    };
}

fn image(m: *mesh.Mesh, item: Value) Error!?u32 {
    const source = timeline.text(timeline.get(item, "source"));
    if (std.mem.cutPrefix(u8, source, "data:image/png;base64,")) |data| {
        const decoder = std.base64.standard.Decoder;
        const n = decoder.calcSizeForSlice(data) catch return null;
        const bytes = try m.gpa.alloc(u8, n);
        defer m.gpa.free(bytes);
        decoder.decode(bytes, data) catch return null;
        return addImage(m, bytes);
    }
    for ([_]Text{ "relative_path", "path", "source" }) |name| {
        const path = timeline.text(timeline.get(item, name));
        if (path.len == 0) continue;
        const bytes = try m.asset(path) orelse continue;
        defer m.gpa.free(bytes);
        if (try addImage(m, bytes)) |id| return id;
    }
    return null;
}

// Editor marker colours, not texture indices.
fn marker(v: Value) ?mesh.Color {
    const palette = [_]mesh.Color{
        .{ 137, 175, 202 }, .{ 220, 101, 101 }, .{ 234, 157, 83 }, .{ 231, 203, 85 },
        .{ 142, 195, 94 },  .{ 78, 184, 167 },  .{ 83, 152, 224 }, .{ 125, 111, 205 },
        .{ 191, 109, 206 }, .{ 220, 117, 160 },
    };
    const c = field(v, "color") orelse return null;
    if (c != .integer or c.integer < 0 or c.integer >= palette.len) return null;
    return palette[@intCast(c.integer)];
}

fn crossing(a: Vec, b: Vec, c: Vec, d: Vec) bool {
    const ab = mesh.sub(b, a);
    const cd = mesh.sub(d, c);
    return mesh.dot(mesh.cross(ab, mesh.sub(c, a)), mesh.cross(ab, mesh.sub(d, a))) < 0 and
        mesh.dot(mesh.cross(cd, mesh.sub(a, c)), mesh.cross(cd, mesh.sub(b, c))) < 0;
}

fn flag(v: Value, name: Text) ?bool {
    const value = timeline.get(v, name);
    return if (value == .bool) value.bool else null;
}

// Rectangles in the same outside-view corner order as cube(). The net
// wraps east, north, west, south; the caps fold over the side strip.
const Box = struct {
    offset: UV = .{ 0, 0 },
    size: Vec,
    mirror: bool,

    fn rect(box: Box, side: usize) [4]f64 {
        const w, const h, const d = box.size;
        const net = [_][4]f64{
            .{ d, d, d + w, d + h },
            .{ 2 * d + w, d, 2 * d + 2 * w, d + h },
            .{ d + 2 * w, 0, d + w, d },
            .{ d + w, d, d, 0 },
            .{ d + w, d, 2 * d + w, d + h },
            .{ 0, d, d, d + h },
        };
        var pixels = net[if (box.mirror and side >= 4) side ^ 1 else side];
        if (box.mirror) std.mem.swap(f64, &pixels[0], &pixels[2]);
        for (&pixels, 0..) |*p, i| p.* += box.offset[i % 2];
        return pixels;
    }
};

const Reader = struct {
    box_uv: ?bool = null,
    default_texture: ?Texture = null,
    m: *mesh.Mesh,
    cutter: meshes.Cutter,
    ids: std.StringHashMapUnmanaged(usize) = .empty,
    groups: std.StringHashMapUnmanaged(Value) = .empty,
    elements: []const Value = &.{},
    used: []bool = &.{},

    poses: std.StringHashMapUnmanaged(timeline.Pose) = .empty,
    textures: []?Texture = &.{},
    texture_names: std.StringHashMapUnmanaged(Texture) = .empty,

    fn loadTextures(r: *Reader, items: []const Value, resolution: Value) Error!void {
        if (r.m.decode_texture == null) return;
        r.textures = try r.cutter.arena.alloc(?Texture, items.len);
        @memset(r.textures, null);
        for (items, 0..) |item, index| {
            const id = try image(r.m, item) orelse continue;
            const pixels = r.m.textures.items[id];
            const tex: Texture = .{
                .id = id,
                .width = dimension(timeline.get(item, "uv_width")) orelse dimension(timeline.get(resolution, "width")) orelse @floatFromInt(pixels.width),
                .height = dimension(timeline.get(item, "uv_height")) orelse dimension(timeline.get(resolution, "height")) orelse @floatFromInt(pixels.height),
            };
            r.textures[index] = tex;
            if (r.default_texture == null or (flag(item, "use_as_default") orelse false)) r.default_texture = tex;
            for ([_]Text{ "uuid", "id" }) |name| {
                const ref = timeline.text(timeline.get(item, name));
                if (ref.len != 0) try r.texture_names.put(r.cutter.arena, ref, tex);
            }
        }
    }

    fn texture(r: *Reader, face: Value) ?Texture {
        const ref = field(face, "texture") orelse return null;
        const index: usize = switch (ref) {
            .integer => std.math.cast(usize, ref.integer) orelse return null,
            .string => blk: {
                const name = std.mem.cutPrefix(u8, ref.string, "#") orelse ref.string;
                if (r.texture_names.get(name)) |tex| return tex;
                break :blk std.fmt.parseInt(usize, name, 10) catch return null;
            },
            else => return null,
        };
        return if (index < r.textures.len) r.textures[index] else null;
    }

    fn animations(r: *Reader, clips: []const Value, version: Text) Error!void {
        var found = false;
        for (clips) |clip| {
            const name = timeline.text(timeline.get(clip, "name"));
            if (name.len == 0) continue;
            const end = timeline.duration(clip);
            try r.m.catalog.clip(r.m.gpa, name, end);
            const clips_out = r.m.catalog.clips.items;
            clips_out[clips_out.len - 1].looping = timeline.loops(clip);
            const wanted = r.m.pose.animation orelse continue;
            if (found or !std.mem.eql(u8, name, wanted)) continue;
            found = true;
            const t = timeline.time(clip, end, r.m.pose.seconds);
            const tracks = timeline.get(clip, "animators");
            if (tracks != .object) continue;
            for (tracks.object.keys(), tracks.object.values()) |id, track| {
                const kind = timeline.text(timeline.get(track, "type"));
                if (kind.len != 0 and !std.mem.eql(u8, kind, "bone")) continue;
                var p = timeline.bone(track, t);
                // Pre-5 animation channels used Bedrock signs, unlike rest transforms.
                if (version[0] < '5') {
                    p.position[0] *= -1;
                    p.rotation[0] *= -1;
                    p.rotation[1] *= -1;
                }
                try r.poses.put(r.cutter.arena, id, p);
            }
        }
        if (r.m.pose.animation != null and !found) return error.InvalidCad;
    }

    const Branch = struct {
        at: Transform,
        selected: bool,
        show: bool = true,
        id: ?Text = null,
    };

    fn branch(r: *Reader, node: Value, parent: Branch) Error!Branch {
        var child = parent;
        child.show = parent.show and try visible(node);
        const name = timeline.text(timeline.get(node, "name"));
        const id = if (field(node, "uuid")) |uuid| try key(uuid) else name;
        if (id.len != 0) {
            try r.m.catalog.node(r.m.gpa, id, if (name.len != 0) name else id, parent.id);
            child.id = id;
            if (r.m.pose.select) |s| child.selected = parent.selected or std.mem.eql(u8, s, id) or std.mem.eql(u8, s, name);
        } else r.m.catalog.use(parent.id);
        return child;
    }

    fn walk(r: *Reader, nodes: []const Value, parent: Branch) Error!void {
        for (nodes) |node| {
            if (node == .string) {
                const i = r.ids.get(try key(node)) orelse return error.InvalidCad;
                if (r.used[i]) return error.InvalidCad;
                // Claim hidden children too, so they don't reappear as roots.
                r.used[i] = true;
                try r.element(r.elements[i], parent);
                continue;
            }
            // v4 stores properties inline; v5 keeps them in root.groups.
            var group = node;
            if (field(node, "uuid")) |id| {
                if (r.groups.count() != 0) group = r.groups.get(try key(id)) orelse return error.InvalidCad;
            }
            const children = try list(try required(node, "children"));
            var child = try r.branch(group, parent);
            child.show = child.show and try visible(node);
            const id = timeline.text(timeline.get(group, "uuid"));
            const name = timeline.text(timeline.get(group, "name"));
            const pose = r.poses.get(id) orelse r.poses.get(name) orelse timeline.Pose{};
            child.at = try transform(group, parent.at, false, pose);
            try r.walk(children, child);
        }
    }

    fn element(r: *Reader, el: Value, parent: Branch) Error!void {
        const child = try r.branch(el, parent);
        if (!child.show or !child.selected) return;
        const kind = if (field(el, "type")) |v| try key(v) else "cube";
        if (std.mem.eql(u8, kind, "cube")) {
            try r.cube(el, try transform(el, parent.at, false, .{}));
        } else if (std.mem.eql(u8, kind, "mesh")) {
            try r.surface(el, try transform(el, parent.at, true, .{}));
        }
    }

    fn cube(r: *Reader, el: Value, at: Transform) Error!void {
        const from = try vector(try required(el, "from"));
        const to = try vector(try required(el, "to"));
        const inflate = if (field(el, "inflate")) |v| try number(v) else 0;
        var corners: [8]u32 = undefined;
        for (&corners, 0..) |*id, i| {
            var p: Vec = undefined;
            for (&p, 0..) |*x, axis| x.* = if (i >> @intCast(axis) & 1 == 0) from[axis] - inflate else to[axis] + inflate;
            id.* = try r.m.point(meshes.apply(at, p));
        }
        const names = [_]Text{ "north", "south", "down", "up", "west", "east" };
        // Outside view: top left, bottom left, bottom right, top right.
        const sides = [_][4]usize{ .{ 3, 1, 0, 2 }, .{ 6, 4, 5, 7 }, .{ 4, 0, 1, 5 }, .{ 2, 6, 7, 3 }, .{ 2, 0, 4, 6 }, .{ 7, 5, 1, 3 } };
        const faces = field(el, "faces");
        if (faces != null and faces.? != .object) return error.InvalidCad;
        const use_box = flag(el, "box_uv") orelse r.box_uv orelse (field(el, "uv_offset") != null);
        var box: Box = .{ .size = mesh.sub(to, from), .mirror = flag(el, "mirror_uv") orelse flag(el, "mirror") orelse false };
        if (use_box) {
            for (&box.size) |*size| size.* = @abs(size.*);
            if (field(el, "uv_offset")) |offset| {
                const xy = try list(offset);
                if (xy.len != 2) return error.InvalidCad;
                box.offset = .{ try number(xy[0]), try number(xy[1]) };
            }
        }
        for (names, sides, 0..) |name, side, index| {
            var q: [4]u32 = undefined;
            for (&q, side) |*id, i| id.* = corners[i];
            var polygon: meshes.Cutter.Face = .{ .v = &q, .color = marker(el) };
            var uv: [4]UV = undefined;
            const face = timeline.get(faces orelse .null, name);
            if (face != .null and !try visible(face)) continue;
            const ref = field(face, "texture");
            if (ref != null and ref.? == .null) continue;
            const texture_ref = if (ref == null and use_box) r.default_texture else r.texture(face);
            if (texture_ref) |tex| {
                const pixels = if (use_box) box.rect(index) else if (field(face, "uv")) |rect| blk: {
                    const values = try list(rect);
                    if (values.len != 4) return error.InvalidCad;
                    var result: [4]f64 = undefined;
                    for (&result, values) |*p, value| p.* = try number(value);
                    break :blk result;
                } else null;
                if (pixels) |px| {
                    const a: UV = .{ px[0] / tex.width, px[1] / tex.height };
                    const b: UV = .{ px[2] / tex.width, px[3] / tex.height };
                    const corners_uv = [4]UV{ a, .{ a[0], b[1] }, b, .{ b[0], a[1] } };
                    const angle = if (field(face, "rotation")) |rot| try number(rot) else 0;
                    const turns: usize = @intFromFloat(@mod(angle, 360) / 90);
                    for (&uv, 0..) |*pair, i| pair.* = corners_uv[(i + turns) % 4];
                    polygon.mapping = .{ .id = tex.id, .uv = &uv };
                }
            }
            try r.cutter.cut(r.m, polygon);
        }
    }

    fn surface(r: *Reader, el: Value, at: Transform) Error!void {
        const vertices = try required(el, "vertices");
        const faces = try required(el, "faces");
        if (vertices != .object or faces != .object) return error.InvalidCad;
        const base: u32 = @intCast(r.m.points.items.len);
        for (vertices.object.values()) |p| _ = try r.m.point(meshes.apply(at, try vector(p)));
        var ids: std.ArrayList(u32) = .empty;
        var uv: std.ArrayList(UV) = .empty;
        for (faces.object.values()) |face| {
            if (!try visible(face)) continue;
            const refs = try list(try required(face, "vertices"));
            if (refs.len < 2) return error.InvalidCad;
            ids.clearRetainingCapacity();
            for (refs) |ref| {
                const i = vertices.object.getIndex(try key(ref)) orelse return error.InvalidCad;
                try ids.append(r.cutter.arena, base + @as(u32, @intCast(i)));
            }
            // Blockbench can store quad corners in selection order.
            // Uncross opposite sides without reordering concave faces.
            if (refs.len == 4) {
                const q = ids.items;
                const p = r.m.points.items;
                if (crossing(p[q[0]], p[q[1]], p[q[2]], p[q[3]])) {
                    std.mem.swap(u32, &q[1], &q[2]);
                } else if (crossing(p[q[1]], p[q[2]], p[q[3]], p[q[0]])) {
                    std.mem.swap(u32, &q[2], &q[3]);
                }
            }
            if (refs.len == 2) {
                try r.m.line(ids.items[0..2].*, marker(el));
                continue;
            }
            var polygon: meshes.Cutter.Face = .{ .v = ids.items, .color = marker(el) };
            if (r.texture(face)) |tex| {
                const coords = timeline.get(face, "uv");
                try uv.resize(r.cutter.arena, ids.items.len);
                // Resolve by vertex key after uncrossing; seams are face-local.
                for (ids.items, uv.items) |id, *pair| {
                    const key_name = vertices.object.keys()[id - base];
                    const pixel = field(coords, key_name) orelse break;
                    const xy = try list(pixel);
                    if (xy.len != 2) return error.InvalidCad;
                    pair.* = try tex.normalize(xy[0], xy[1]);
                } else polygon.mapping = .{ .id = tex.id, .uv = uv.items };
            }
            try r.cutter.cut(r.m, polygon);
        }
    }
};

test "v4 nested pivots, inflation, disabled faces and hidden subtrees" {
    const json =
        \\{"meta":{"format_version":"4.10"},"elements":[
        \\ {"uuid":"c","from":[2,1,1],"to":[3,2,2],"inflate":1,"color":2,
        \\  "faces":{"north":{"texture":null},"west":{"texture":false}}},
        \\ {"uuid":"a","from":[0,0,0],"to":[1,1,1]},
        \\ {"uuid":"b","visibility":false,"from":[0,0,0],"to":[1,1,1]}],
        \\ "outliner":[{"origin":[0,0,0],"rotation":[90,0,0],"children":[
        \\  {"origin":[1,0,0],"rotation":[0,0,90],"children":["c"]},
        \\  {"visibility":false,"children":["a"]}]},"b"]}
    ;
    try std.testing.expect(sniff(json));
    try std.testing.expect(!sniff("{\"elements\":[]}"));
    var m: mesh.Mesh = .init(std.testing.allocator);
    defer m.deinit();
    try parse(&m, json);
    try std.testing.expectEqual(8, m.points.items.len);
    try std.testing.expectEqual(10, m.triangles.items.len);
    try std.testing.expect(m.triangles.items[0].color != null);
    for (m.points.items[1], Vec{ 1, -3, 0 }) |x, expected| try std.testing.expectApproxEqAbs(expected, x, 1e-9);
}

test "v5 group properties and mesh-local vertices" {
    const json =
        \\{"meta":{"format_version":"5.0"},"elements":[
        \\ {"type":"mesh","uuid":"m","origin":[2,0,0],"rotation":[0,90,0],
        \\  "vertices":{"a":[1,0,0],"b":[1,1,0],"c":[0,1,0],"d":[0,0,0]},
        \\  "faces":{"f":{"vertices":["a","b","d","c"]},"e":{"vertices":["c","d"]}}}],
        \\ "groups":[{"uuid":"g","origin":[1,0,0],"rotation":[0,0,90]}],
        \\ "outliner":[{"uuid":"g","children":["m"]}]}
    ;
    var m: mesh.Mesh = .init(std.testing.allocator);
    defer m.deinit();
    try parse(&m, json);
    try std.testing.expectEqual(2, m.triangles.items.len);
    try std.testing.expectEqual(1, m.lines.items.len);
    // The two triangles should share the diagonal, not an outside edge.
    try std.testing.expectEqual([3]u32{ 0, 1, 2 }, m.triangles.items[0].v);
    for (m.points.items[0], Vec{ 1, 1, 1 }) |x, expected| try std.testing.expectApproxEqAbs(expected, x, 1e-9);
}

test "bad geometry, ambiguous references, nesting and non-project JSON" {
    const prefix = "{\"meta\":{\"format_version\":\"5.0\"},\"elements\":[";
    for ([_]Text{
        "{}",                                                                                                   prefix,                                          prefix ++ "{\"from\":[0,1],\"to\":[1,1,1]}]}",
        prefix ++ "{\"from\":[0,1,1e999],\"to\":[1,1,1]}]}",                                                    prefix ++ "{\"uuid\":\"x\"},{\"uuid\":\"x\"}]}", prefix ++ "] ,\"outliner\":[\"missing\"]}",
        prefix ++ "{\"type\":\"mesh\",\"vertices\":{},\"faces\":{\"f\":{\"vertices\":[\"a\",\"b\",\"c\"]}}}]}",
    }) |json| {
        var m: mesh.Mesh = .init(std.testing.allocator);
        defer m.deinit();
        try std.testing.expectError(error.InvalidCad, parse(&m, json));
    }
    var m: mesh.Mesh = .init(std.testing.allocator);
    defer m.deinit();
    const deep: [129]u8 = @splat('[');
    try std.testing.expectError(error.CadTooLarge, parse(&m, &deep));
}

test "named group and UUID selection preserve ancestor transforms and catalog" {
    const json =
        \\{"meta":{"format_version":"5.0"},"elements":[
        \\ {"uuid":"c","name":"tip","from":[3,0,0],"to":[4,1,1]},
        \\ {"uuid":"d","from":[0,0,0],"to":[1,1,1]}],
        \\ "groups":[{"uuid":"g","name":"arm","origin":[2,0,0]}],
        \\ "outliner":[{"uuid":"g","children":["c"]},"d"],
        \\ "animations":[{"name":"wave","loop":"loop","length":2,"animators":{"g":{"keyframes":[
        \\ {"channel":"rotation","time":0,"data_points":[{"z":"0"}]},
        \\ {"channel":"rotation","time":2,"data_points":[{"z":"180"}]},
        \\ {"channel":"scale","time":0,"data_points":[{"x":2}]},
        \\ {"channel":"position","time":0,"data_points":[{"x":1}]}]}}}]}
    ;
    for ([_]Text{ "arm", "c" }) |selected| {
        var m: mesh.Mesh = .init(std.testing.allocator);
        defer m.deinit();
        m.pose = .{ .animation = "wave", .seconds = 3, .select = selected };
        try parse(&m, json);
        try std.testing.expectEqual(8, m.points.items.len);
        for (m.points.items[0], Vec{ 3, 0, 2 }) |x, expected| try std.testing.expectApproxEqAbs(expected, x, 1e-9);
        try std.testing.expectEqual(3, m.catalog.nodes.items.len);
        try std.testing.expectEqualStrings("g", m.catalog.nodes.items[1].parent.?);
        try std.testing.expectEqual(2, m.catalog.clips.items[0].seconds);
    }
}

test "embedded and relative textures, rotated pixel rectangle and mesh UVs after uncrossing" {
    const Fixture = struct {
        fn decode(gpa: std.mem.Allocator, bytes: Text) Error!mesh.Texture {
            if (!std.mem.eql(u8, bytes, "\x89PNG\r\n\x1a\n")) return error.InvalidCad;
            return .{ .width = 2, .height = 2, .rgba = try gpa.alloc(u8, 16) };
        }
        fn load(_: *anyopaque, gpa: std.mem.Allocator, name: Text) ?[]u8 {
            if (!std.mem.eql(u8, name, "skin.png")) unreachable;
            return gpa.dupe(u8, "\x89PNG\r\n\x1a\n") catch null;
        }
    };
    const json =
        \\{"meta":{"format_version":"4.9"},"resolution":{"width":16,"height":8},"textures":[
        \\ {"source":"data:image/png;base64,iVBORw0KGgo="},
        \\ {"relative_path":"skin.png","uuid":"skin","uv_width":4,"uv_height":4},
        \\ {"path":"../disallowed.png"}],"elements":[
        \\ {"from":[0,0,0],"to":[1,1,1],"faces":{"north":{"texture":0,"rotation":90,"uv":[4,0,16,4]}}},
        \\ {"type":"mesh","vertices":{"a":[1,0,0],"b":[1,1,0],"c":[0,1,0],"d":[0,0,0]},
        \\  "faces":{"f":{"texture":"skin","vertices":["a","b","d","c"],
        \\  "uv":{"a":[1,2],"b":[3,4],"c":[2,0],"d":[4,4]}}}}]}
    ;
    var m: mesh.Mesh = .init(std.testing.allocator);
    defer m.deinit();
    m.decode_texture = Fixture.decode;
    m.assets = .{ .ctx = &m, .load = Fixture.load };
    try parse(&m, json);
    try std.testing.expectEqual(2, m.textures.items.len);
    try std.testing.expectEqual(4, m.mappings.count());
    try std.testing.expectEqual([3]UV{ .{ 0.25, 0.5 }, .{ 1, 0.5 }, .{ 1, 0 } }, m.mappings.get(0).?.uv);
    const mapping = m.mappings.get(12).?;
    try std.testing.expectEqual(1, mapping.texture_id);
    try std.testing.expectEqual([3]UV{ .{ 0.25, 0.5 }, .{ 0.75, 1 }, .{ 0.5, 0 } }, mapping.uv);
}

test "box UV net uses uninflated dimensions, default texture and mirrored side swap" {
    const Fixture = struct {
        fn decode(gpa: std.mem.Allocator, _: Text) Error!mesh.Texture {
            return .{ .width = 2, .height = 2, .rgba = try gpa.alloc(u8, 16) };
        }
    };
    const json =
        \\{"meta":{"format_version":"5.0","box_uv":true},"resolution":{"width":16,"height":8},
        \\ "textures":[{"source":"data:image/png;base64,iVBORw0KGgo="}],"elements":[
        \\ {"from":[0,0,0],"to":[3,4,2],"inflate":1,"uv_offset":[1,1]},
        \\ {"from":[0,0,0],"to":[3,4,2],"mirror_uv":true,"faces":{"south":{"texture":null}}}]}
    ;
    var m: mesh.Mesh = .init(std.testing.allocator);
    defer m.deinit();
    m.decode_texture = Fixture.decode;
    try parse(&m, json);
    try std.testing.expectEqual(22, m.mappings.count());
    const expected = [_][4]f64{
        .{ 3, 3, 6, 7 }, .{ 8, 3, 11, 7 }, .{ 9, 1, 6, 3 }, .{ 6, 3, 3, 1 }, .{ 6, 3, 8, 7 }, .{ 1, 3, 3, 7 },
        .{ 5, 2, 2, 6 }, .{ 5, 0, 8, 2 },  .{ 2, 2, 5, 0 }, .{ 2, 2, 0, 6 }, .{ 7, 2, 5, 6 },
    };
    for (expected, 0..) |rect, i| {
        const u, const v, const x, const y = rect;
        try std.testing.expectEqual([3]UV{ .{ u / 16, v / 8 }, .{ u / 16, y / 8 }, .{ x / 16, y / 8 } }, m.mappings.get(@intCast(i * 2)).?.uv);
    }
}

test "v4 expressions sample loop time before Bedrock sign conversion" {
    const json =
        \\{"meta":{"format_version":"4.9"},"elements":[{"uuid":"c","from":[1,0,0],"to":[2,1,1]}],
        \\ "outliner":[{"uuid":"g","children":["c"]}],
        \\ "animations":[{"name":"wave","length":2,"loop":"loop","animators":{"g":{"keyframes":[
        \\ {"time":0,"channel":"position","data_points":[{"x":"query.anim_time * 4"}]},
        \\ {"time":0,"channel":"rotation","data_points":[{"z":"math.sin(q.anim_time * 180) * 90"}]},
        \\ {"time":0,"channel":"scale","data_points":[{"x":"unknown()"}]}]}}}]}
    ;
    var m: mesh.Mesh = .init(std.testing.allocator);
    defer m.deinit();
    m.pose = .{ .animation = "wave", .seconds = 2.5 };
    try parse(&m, json);
    for (m.points.items[0], Vec{ -2, 0, 1 }) |x, expected| try std.testing.expectApproxEqAbs(expected, x, 1e-9);
}

test "v5 unsorted Catmull-Rom neighbors and per-axis Bezier timing move geometry" {
    const json =
        \\{"meta":{"format_version":"5.0"},"elements":[{"uuid":"c","from":[1,0,0],"to":[2,1,1]}],
        \\ "outliner":[{"uuid":"g","children":["c"]}],
        \\ "animations":[{"name":"curve","animators":{"g":{"keyframes":[
        \\ {"time":3,"channel":"position","data_points":[{"x":16}]},
        \\ {"time":0,"channel":"position","data_points":[{"x":0}]},
        \\ {"time":2,"channel":"position","data_points":[{"x":6}]},
        \\ {"time":1,"channel":"position","interpolation":"catmullrom","data_points":[{"x":2}]},
        \\ {"time":0,"channel":"scale","interpolation":"bezier","bezier_right_time":[0,0,0],"bezier_right_value":[2,0,0],"data_points":[{"x":1}]},
        \\ {"time":12,"channel":"scale","bezier_left_time":[-12,0,0],"data_points":[{"x":9}]}]}}}]}
    ;
    var m: mesh.Mesh = .init(std.testing.allocator);
    defer m.deinit();
    m.pose = .{ .animation = "curve", .seconds = 1.5 };
    try parse(&m, json);
    // Scale time u^3 = 1/8; cubic(1,3,9,9) at u=1/2 is 5.75.
    try std.testing.expectApproxEqAbs(3.5 + 5.75, m.points.items[0][0], 1e-8);
}
