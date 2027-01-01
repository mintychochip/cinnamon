//! Static COLLADA meshes. Resolve local fragments only; neither XML entities
//! nor external documents are fetched. Output coordinates are Z-up metres.
const std = @import("std");
const mesh = @import("mesh.zig");
const meshes = @import("meshes.zig");
const Xml = meshes.Xml;
const Transform = meshes.Transform;
const Error = mesh.Error;
const Str = []const u8;
const space = " \t\r\n";

fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}

fn xml(bytes: Str) Xml {
    return .{ .bytes = if (std.mem.startsWith(u8, bytes, "\xef\xbb\xbf")) bytes[3..] else bytes };
}

pub fn sniff(bytes: []const u8) bool {
    var x = xml(bytes[0..@min(bytes.len, 64 << 10)]);
    const event = (x.next() catch return false) orelse return false;
    return event == .open and eq(event.open.name, "COLLADA");
}

pub fn parse(m: *mesh.Mesh, bytes: []const u8) mesh.Error!void {
    if (bytes.len > 256 << 20) return error.CadTooLarge;
    var arena = std.heap.ArenaAllocator.init(m.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var r: Reader = .{ .arena = a, .m = m, .cutter = .{ .arena = a } };
    var x = xml(bytes);
    const event = try x.next() orelse return error.InvalidCad;
    if (event != .open or !eq(event.open.name, "COLLADA")) return error.InvalidCad;
    const root = try r.element(&x, event.open, 0);
    if (try x.next() != null) return error.InvalidCad;
    const at = try basis(root.child("asset"));
    const scene = if (root.child("scene")) |s| s.child("instance_visual_scene") else null;
    const visual = if (scene) |s| try r.ref(s, "url", "visual_scene") else if (root.child("library_visual_scenes")) |lib| lib.child("visual_scene") else null;
    const before = m.triangles.items.len;
    if (visual) |v| {
        try r.visit(v, at, null, false, 0);
    } else {
        // Standalone geometry libraries have no scene graph.
        var lib = root.first;
        while (lib) |l| : (lib = l.next) {
            if (!l.is("library_geometries")) continue;
            var item = l.first;
            while (item) |g| : (item = g.next) {
                if (g.is("geometry")) try r.visit(g, at, null, false, 0);
            }
        }
    }
    for (r.draws.items, 0..) |draw, index| {
        r.stamp = index + 1;
        m.catalog.use(draw.owner);
        try r.drawGeometry(draw);
    }
    if (m.triangles.items.len == before) return error.UnsupportedCad;
}

const Range = struct { base: u32, len: usize };
const Element = struct {
    tag: Xml.Tag,
    parent: ?*Element = null,
    first: ?*Element = null,
    next: ?*Element = null,
    text: Str = "",
    stamp: usize = 0,
    positions: ?Range = null,
    uv: ?[]const [2]f64 = null,
    xyz: ?[]const mesh.Vec = null,
    world: ?Transform = null,
    next_joint: ?*Element = null,
    image_loaded: bool = false,
    image_id: ?u32 = null,

    fn path(e: *Element, names: []const Str) ?*Element {
        var current = e;
        for (names) |name| current = current.child(name) orelse return null;
        return current;
    }
    fn find(e: *Element, kind: Str, key: Str, value: Str) ?*Element {
        var it = e.first;
        while (it) |c| : (it = c.next) if (c.is(kind) and eq(c.tag.attr(key) orelse continue, value)) return c;
        return null;
    }

    fn is(e: *Element, name: Str) bool {
        return eq(e.tag.name, name);
    }
    fn child(e: *Element, name: Str) ?*Element {
        var it = e.first;
        while (it) |c| : (it = c.next) if (c.is(name)) return c;
        return null;
    }
    fn attr(e: *Element, key: Str) Error!Str {
        return e.tag.attr(key) orelse error.InvalidCad;
    }
    fn checkCount(e: *Element, actual: usize) Error!void {
        if (e.tag.attr("count")) |c| if (try natural(c) != actual) return error.InvalidCad;
    }
};

const Reader = struct {
    arena: std.mem.Allocator,
    m: *mesh.Mesh,
    joints: std.StringHashMapUnmanaged(*Element) = .empty,
    draws: std.ArrayList(Draw) = .empty,
    stamp: usize = 0,
    visits: usize = 0,
    work: usize = 0,
    cutter: meshes.Cutter,
    ids: std.StringHashMapUnmanaged(*Element) = .empty,
    corners: std.ArrayList(u32) = .empty,
    elements: usize = 0,
    coords: std.ArrayList([2]f64) = .empty,
    triangles: usize = 0,

    fn element(r: *Reader, x: *Xml, tag: Xml.Tag, depth: usize) Error!*Element {
        if (depth > 96 or r.elements >= 300_000) return error.CadTooLarge;
        r.elements += 1;
        const e = try r.arena.create(Element);
        e.* = .{ .tag = tag };
        if (tag.attr("id")) |id| {
            const entry = try r.ids.getOrPut(r.arena, id);
            if (entry.found_existing or id.len == 0) return error.InvalidCad;
            entry.value_ptr.* = e;
        }
        if (tag.empty) return e;
        var tail = &e.first;
        while (try x.next()) |event| switch (event) {
            .open => |t| {
                const c = try r.element(x, t, depth + 1);
                c.parent = e;
                tail.* = c;
                tail = &c.next;
            },
            .text => |text| {
                if (e.text.len != 0) return error.UnsupportedCad;
                e.text = text;
            },
            .close => |name| return if (e.is(name)) e else error.InvalidCad,
        };
        return error.InvalidCad;
    }

    fn ref(r: *Reader, e: *Element, key: Str, kind: Str) Error!*Element {
        const uri = try e.attr(key);
        if (uri.len < 2 or uri[0] != '#') return error.UnsupportedCad;
        const target = r.ids.get(uri[1..]) orelse return error.InvalidCad;
        if (!target.is(kind)) return error.InvalidCad;
        return target;
    }

    const Draw = struct { instance: *Element, geometry: *Element, skin: ?*Element = null, at: Transform, owner: ?Str };

    fn charge(r: *Reader, n: usize) Error!void {
        if (n > (512 << 20) - r.work) return error.CadTooLarge;
        r.work += n;
    }

    fn visit(r: *Reader, e: *Element, outer: Transform, parent: ?Str, inherited: bool, depth: usize) Error!void {
        if (depth > 32) return error.InvalidCad;
        r.visits += 1;
        if (r.visits > 100_000) return error.CadTooLarge;
        var owner = parent;
        var selected = inherited or r.m.pose.select == null;
        if (!e.is("visual_scene")) {
            const raw = e.tag.attr("id");
            const id = if (raw != null and !r.m.catalog.ids.contains(raw.?)) raw.? else try std.fmt.allocPrint(r.arena, "@dae:{d}", .{r.visits});
            const name = e.tag.attr("name") orelse e.tag.attr("sid") orelse raw orelse id;
            try r.m.catalog.node(r.m.gpa, id, name, parent);
            owner = id;
            if (r.m.pose.select) |key| selected = selected or eq(key, id) or eq(key, name);
        }
        if (e.is("geometry")) {
            if (selected) try r.draws.append(r.arena, .{ .instance = e, .geometry = e, .at = outer, .owner = owner });
            return;
        }
        var at = outer;
        var it = e.first;
        while (it) |c| : (it = c.next) {
            try r.charge(64 + c.text.len);
            if (r.draws.items.len >= 100_000) return error.CadTooLarge;
            if (c.is("node") or c.is("instance_node")) {
                try r.visit(if (c.is("node")) c else try r.ref(c, "url", "node"), at, owner, selected, depth + 1);
            } else if (c.is("instance_geometry")) {
                if (selected) try r.draws.append(r.arena, .{ .instance = c, .geometry = try r.ref(c, "url", "geometry"), .at = at, .owner = owner });
            } else if (c.is("instance_controller")) {
                if (!selected) continue;
                const controller = try r.ref(c, "url", "controller");
                const skin = controller.child("skin") orelse continue;
                try r.draws.append(r.arena, .{ .instance = c, .geometry = try r.ref(skin, "source", "geometry"), .skin = skin, .at = at, .owner = owner });
            } else if (try transform(c)) |t| at = meshes.compose(t, at);
        }
        // Register unselected joints too. A controller can precede its skeleton.
        if (e.is("node") and e.world == null) {
            e.world = at;
            const key = e.tag.attr("sid") orelse e.tag.attr("name") orelse return;
            const entry = try r.joints.getOrPut(r.arena, key);
            if (entry.found_existing) e.next_joint = entry.value_ptr.*;
            entry.value_ptr.* = e;
        }
    }

    fn drawGeometry(r: *Reader, draw: Draw) Error!void {
        const body = draw.geometry.child("mesh") orelse return;
        var it = body.first;
        while (it) |p| : (it = p.next) {
            try r.charge(64);
            if (p.is("triangles") or p.is("polylist")) try r.primitive(draw, body, p);
        }
    }

    const Material = struct { color: ?mesh.Color = null, texture: ?u32 = null, set: ?usize = null };

    fn material(r: *Reader, instance: *Element, p: *Element) Error!Material {
        const symbol = p.tag.attr("material") orelse return .{};
        const bindings = instance.path(&.{ "bind_material", "technique_common" });
        const binding = if (bindings) |b| b.find("instance_material", "symbol", symbol) else null;
        const mat = if (binding) |b| try r.ref(b, "target", "material") else r.ids.get(symbol) orelse return .{};
        const effect = try r.ref(mat.child("instance_effect") orelse return .{}, "url", "effect");
        const profile = effect.child("profile_COMMON") orelse return .{};
        const technique = profile.child("technique") orelse return .{};
        var it = technique.first;
        while (it) |shader| : (it = shader.next) {
            const diffuse = shader.child("diffuse") orelse continue;
            var result: Material = .{};
            if (diffuse.child("color")) |color| {
                var tokens = std.mem.tokenizeAny(u8, color.text, space);
                var rgb: mesh.Color = undefined;
                for (&rgb) |*v| v.* = @intFromFloat(@round(255 * std.math.clamp(try number(tokens.next() orelse return error.InvalidCad), 0, 1)));
                result.color = rgb;
            }
            const texture = diffuse.child("texture") orelse return result;
            if (binding) |b| if (texture.tag.attr("texcoord")) |semantic| {
                if (b.find("bind_vertex_input", "semantic", semantic)) |input| result.set = try natural(input.tag.attr("input_set") orelse "0");
            };
            var id = try texture.attr("texture");
            if (profile.find("newparam", "sid", id)) |sampler| {
                const src = sampler.path(&.{ "sampler2D", "source" }) orelse return result;
                const surface = profile.find("newparam", "sid", src.text) orelse return result;
                id = (surface.path(&.{ "surface", "init_from" }) orelse return result).text;
            }
            const image = r.ids.get(id) orelse return result;
            if (image.is("image")) result.texture = try r.loadImage(image);
            return result;
        }
        return .{};
    }

    fn loadImage(r: *Reader, image: *Element) Error!?u32 {
        if (image.image_loaded or r.m.decode_texture == null) return image.image_id;
        image.image_loaded = true;
        const init = image.child("init_from") orelse return null;
        const uri = (init.child("ref") orelse init).text;
        const bytes = if (std.ascii.startsWithIgnoreCase(uri, "data:image/")) blk: {
            const head, const body = std.mem.cutScalar(u8, uri, ',') orelse return null;
            if (!std.ascii.endsWithIgnoreCase(head, ";base64")) return null;
            const text = std.mem.trimEnd(u8, body, "=");
            const decoder = std.base64.standard_no_pad.Decoder;
            const size = decoder.calcSizeForSlice(text) catch return null;
            if (size > 128 << 20) return error.CadTooLarge;
            const data = try r.m.gpa.alloc(u8, size);
            decoder.decode(data, text) catch {
                r.m.gpa.free(data);
                return null;
            };
            break :blk data;
        } else blk: {
            if (uri.len > 4096) return null;
            const file = std.Uri.percentDecodeInPlace(try r.arena.dupe(u8, uri));
            break :blk try r.m.asset(file) orelse return null;
        };
        defer r.m.gpa.free(bytes);
        image.image_id = r.m.addTexture(bytes) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => null,
        };
        return image.image_id;
    }

    fn primitive(r: *Reader, draw: Draw, body: *Element, p: *Element) Error!void {
        const mat = try r.material(draw.instance, p);
        var uv_slot: ?usize = null;
        var uv: []const [2]f64 = &.{};
        var width: usize = 0;
        var offset: usize = 0;
        var vertices: ?*Element = null;
        var indices: ?Str = null;
        var it = p.first;
        while (it) |c| : (it = c.next) {
            if (c.is("p")) {
                if (indices != null) return error.InvalidCad;
                indices = c.text;
            }
            if (!c.is("input")) continue;
            const slot = try natural(c.tag.attr("offset") orelse "0");
            if (slot >= 256) return error.CadTooLarge;
            width = @max(width, slot + 1);
            if (mat.texture != null and eq(try c.attr("semantic"), "TEXCOORD")) {
                const set = try natural(c.tag.attr("set") orelse "0");
                if (if (mat.set) |wanted| set == wanted else uv_slot == null or set == 0) {
                    const source = try r.ref(c, "source", "source");
                    if (source.parent != body) return error.InvalidCad;
                    if (source.uv == null) source.uv = try r.rows(source, 2);
                    uv = source.uv.?;
                    uv_slot = slot;
                }
            }
            if (eq(try c.attr("semantic"), "VERTEX")) {
                vertices = try r.ref(c, "source", "vertices");
                offset = slot;
            }
        }
        const v = vertices orelse return error.InvalidCad;
        if (v.parent != body) return error.InvalidCad;
        // Some writers put a shared TEXCOORD directly on <vertices>.
        if (mat.texture != null and uv_slot == null and (mat.set orelse 0) == 0) {
            if (v.find("input", "semantic", "TEXCOORD")) |input| {
                const source = try r.ref(input, "source", "source");
                if (source.parent != body) return error.InvalidCad;
                if (source.uv == null) source.uv = try r.rows(source, 2);
                uv = source.uv.?;
                uv_slot = offset;
            }
        }
        if (v.stamp != r.stamp) {
            var input = v.first;
            while (input) |c| : (input = c.next) {
                if (c.is("input") and eq(try c.attr("semantic"), "POSITION")) {
                    const source = try r.ref(c, "source", "source");
                    if (source.parent != body) return error.InvalidCad;
                    if (source.stamp != r.stamp) {
                        source.positions = try r.positions(draw, source);
                        source.stamp = r.stamp;
                    }
                    v.stamp = r.stamp;
                    v.positions = source.positions;
                    break;
                }
            }
        }
        const range = v.positions orelse return error.InvalidCad;
        const poly = p.is("polylist");
        const counts = if (poly) (p.child("vcount") orelse return error.InvalidCad).text else "";
        try r.charge(counts.len + (indices orelse return error.InvalidCad).len);
        var sizes = std.mem.tokenizeAny(u8, counts, space);
        var data = std.mem.tokenizeAny(u8, indices orelse return error.InvalidCad, space);
        var faces: usize = 0;
        while (data.peek() != null) : (faces += 1) {
            const n = if (poly) try natural(sizes.next() orelse return error.InvalidCad) else 3;
            if (n < 3) return error.InvalidCad;
            if (n - 2 > mesh.max_triangles - r.triangles) return error.CadTooLarge;
            r.triangles += n - 2;
            r.corners.clearRetainingCapacity();
            r.coords.clearRetainingCapacity();
            for (0..n) |_| for (0..width) |slot| {
                const i = try natural(data.next() orelse return error.InvalidCad);
                if (slot == uv_slot) {
                    if (i >= uv.len) return error.InvalidCad;
                    try r.coords.append(r.arena, .{ uv[i][0], 1 - uv[i][1] });
                }
                if (slot == offset) {
                    if (i >= range.len) return error.InvalidCad;
                    try r.corners.append(r.arena, range.base + @as(u32, @intCast(i)));
                }
            };
            try r.cutter.cut(r.m, .{ .v = r.corners.items, .color = mat.color, .mapping = if (uv_slot != null) .{ .id = mat.texture.?, .uv = r.coords.items } else null });
        }
        if (sizes.next() != null) return error.InvalidCad;
        try p.checkCount(faces);
    }

    fn positions(r: *Reader, draw: Draw, source: *Element) Error!Range {
        const m = r.m;
        const base = m.points.items.len;
        if (source.xyz == null) source.xyz = try r.rows(source, 3);
        const xyz = source.xyz.?;
        if (draw.skin) |skin| {
            try r.skinPoints(draw, skin, xyz);
        } else for (xyz) |point| _ = try m.point(meshes.apply(draw.at, point));
        return .{ .base = @intCast(base), .len = xyz.len };
    }

    fn jointWorld(r: *Reader, name: Str, by_id: bool, root: ?*Element) Error!Transform {
        if (!by_id) {
            var it = r.joints.get(name);
            while (it) |node| : (it = node.next_joint) {
                try r.charge(64);
                if (root) |scope| {
                    var ancestor: ?*Element = node;
                    while (ancestor) |a| : (ancestor = a.parent) if (a == scope) break;
                    if (ancestor == null) continue;
                }
                return node.world.?;
            }
        }
        const target = r.ids.get(name) orelse return error.InvalidCad;
        return target.world orelse error.InvalidCad;
    }

    fn skinPoints(r: *Reader, draw: Draw, skin: *Element, xyz: []const mesh.Vec) Error!void {
        const bind = if (skin.child("bind_shape_matrix")) |b| (try transform(b)).? else meshes.identity;
        const fallback = meshes.compose(bind, draw.at);
        const joints = skin.child("joints") orelse return error.InvalidCad;
        const names = try r.ref(joints.find("input", "semantic", "JOINT") orelse return error.InvalidCad, "source", "source");
        const array = names.child("Name_array") orelse names.child("IDREF_array") orelse return error.InvalidCad;
        if (names.path(&.{ "technique_common", "accessor" })) |a| {
            if (try natural(a.tag.attr("stride") orelse "1") != 1 or try natural(a.tag.attr("offset") orelse "0") != 0) return error.UnsupportedCad;
        }
        try r.charge(array.text.len);
        const inverse = try r.rows(try r.ref(joints.find("input", "semantic", "INV_BIND_MATRIX") orelse return error.InvalidCad, "source", "source"), 16);
        if (inverse.len > 65536) return error.CadTooLarge;
        try array.checkCount(inverse.len);
        if (names.path(&.{ "technique_common", "accessor" })) |a| try a.checkCount(inverse.len);
        var root: ?*Element = null;
        if (draw.instance.child("skeleton")) |skeleton| {
            if (!std.mem.startsWith(u8, skeleton.text, "#")) return error.UnsupportedCad;
            root = r.ids.get(skeleton.text[1..]) orelse return error.InvalidCad;
        }
        var tokens = std.mem.tokenizeAny(u8, array.text, space);
        const palette = try r.arena.alloc(Transform, inverse.len);
        for (palette, inverse) |*t, inv| {
            const world = try r.jointWorld(tokens.next() orelse return error.InvalidCad, array.is("IDREF_array"), root);
            // World includes the asset basis and ancestors already. Applying
            // the controller placement again would double the root motion.
            t.* = meshes.compose(meshes.compose(bind, try matrix(inv)), world);
        }
        if (tokens.next() != null) return error.InvalidCad;
        const vw = skin.child("vertex_weights") orelse return error.InvalidCad;
        try vw.checkCount(xyz.len);
        var width: usize = 0;
        var joint: ?usize = null;
        var weight: ?usize = null;
        var weights: []const [1]f64 = &.{};
        var it = vw.first;
        while (it) |input| : (it = input.next) {
            if (!input.is("input")) continue;
            const slot = try natural(input.tag.attr("offset") orelse "0");
            if (slot >= 256) return error.CadTooLarge;
            width = @max(width, slot + 1);
            const kind = try input.attr("semantic");
            if (eq(kind, "JOINT")) {
                if (try r.ref(input, "source", "source") != names) return error.UnsupportedCad;
                joint = slot;
            } else if (eq(kind, "WEIGHT")) {
                weights = try r.rows(try r.ref(input, "source", "source"), 1);
                weight = slot;
            }
        }
        if (joint == null or weight == null) return error.InvalidCad;
        const counts = (vw.child("vcount") orelse return error.InvalidCad).text;
        const data = (vw.child("v") orelse return error.InvalidCad).text;
        try r.charge(data.len + counts.len);
        var sizes = std.mem.tokenizeAny(u8, counts, space);
        var entries = std.mem.tokenizeAny(u8, data, space);
        for (xyz) |point| {
            const count = try natural(sizes.next() orelse return error.InvalidCad);
            var sum: mesh.Vec = @splat(0);
            var total: f64 = 0;
            for (0..count) |_| {
                var t = fallback;
                var w: f64 = 0;
                for (0..width) |slot| {
                    const token = entries.next() orelse return error.InvalidCad;
                    if (slot == joint and eq(token, "-1")) continue;
                    const index = try natural(token);
                    if (slot == joint) {
                        if (index >= palette.len) return error.InvalidCad;
                        t = palette[index];
                    }
                    if (slot == weight) {
                        if (index >= weights.len) return error.InvalidCad;
                        w = weights[index][0];
                        if (w < 0) return error.InvalidCad;
                    }
                }
                sum = mesh.add(sum, mesh.mul(meshes.apply(t, point), w));
                total += w;
            }
            if (!std.math.isFinite(total)) return error.InvalidCad;
            _ = try r.m.point(if (total > 0) mesh.mul(sum, 1 / total) else meshes.apply(fallback, point));
        }
        if (sizes.next() != null or entries.next() != null) return error.InvalidCad;
    }

    fn rows(r: *Reader, source: *Element, comptime n: usize) Error![]const [n]f64 {
        const array = source.child("float_array") orelse return error.InvalidCad;
        const accessor = source.path(&.{ "technique_common", "accessor" });
        var stride: usize = n;
        var offset: usize = 0;
        var limit: usize = std.math.maxInt(usize);
        if (accessor) |a| {
            if (a.tag.attr("source") != null and try r.ref(a, "source", "float_array") != array) return error.InvalidCad;
            if (a.tag.attr("stride")) |value| stride = try natural(value);
            offset = try natural(a.tag.attr("offset") orelse "0");
            if (stride < n) return error.InvalidCad;
            if (a.tag.attr("count")) |c| limit = try natural(c);
        }
        try r.charge(array.text.len);
        var values = std.mem.tokenizeAny(u8, array.text, space);
        var total: usize = 0;
        while (values.next() != null) total += 1;
        try array.checkCount(total);
        if (offset > total or (accessor == null and total % n != 0)) return error.InvalidCad;
        const available = total - offset;
        if (available < n) return error.InvalidCad;
        const len = @min(limit, 1 + (available - n) / stride);
        if (accessor) |a| try a.checkCount(len);
        if (len == 0) return error.InvalidCad;
        if (len > mesh.max_points) return error.CadTooLarge;
        try r.charge(len * n * @sizeOf(f64));
        const out = try r.arena.alloc([n]f64, len);
        values.reset();
        for (0..total) |i| {
            const value = try number(values.next().?);
            if (i < offset) continue;
            const row = (i - offset) / stride;
            const col = (i - offset) % stride;
            if (row < len and col < n) out[row][col] = value;
        }
        return out;
    }
};

fn natural(s: Str) Error!usize {
    return std.fmt.parseInt(u32, s, 10) catch error.InvalidCad;
}
fn number(s: Str) Error!f64 {
    const n = try meshes.number(s);
    if (!std.math.isFinite(n)) return error.InvalidCad;
    return n;
}
fn basis(asset: ?*Element) Error!Transform {
    var scale: f64 = 1;
    var up: Str = "Y_UP";
    if (asset) |a| {
        if (a.child("unit")) |u| scale = try number(u.tag.attr("meter") orelse "1");
        if (a.child("up_axis")) |axis| up = axis.text;
    }
    if (scale <= 0) return error.InvalidCad;
    var t: Transform = if (eq(up, "Y_UP")) .{ 1, 0, 0, 0, 0, 1, 0, -1, 0, 0, 0, 0 } else if (eq(up, "X_UP")) .{ 0, 0, 1, 0, 1, 0, -1, 0, 0, 0, 0, 0 } else if (eq(up, "Z_UP")) meshes.identity else return error.InvalidCad;
    for (&t) |*v| v.* *= scale;
    return t;
}
fn matrix(v: [16]f64) Error!Transform {
    var t = meshes.identity;
    // COLLADA serializes the rows; Transform stores columns.
    if (v[12] != 0 or v[13] != 0 or v[14] != 0 or v[15] != 1) return error.UnsupportedCad;
    for (0..3) |i| for (0..4) |j| {
        t[3 * j + i] = v[4 * i + j];
    };
    return t;
}
fn transform(e: *Element) Error!?Transform {
    if (e.is("skew") or e.is("lookat")) return error.UnsupportedCad;
    const n: usize = if (e.is("matrix") or e.is("bind_shape_matrix")) 16 else if (e.is("rotate")) 4 else if (e.is("translate") or e.is("scale")) 3 else return null;
    var values = std.mem.tokenizeAny(u8, e.text, space);
    var v: [16]f64 = undefined;
    for (v[0..n]) |*x| x.* = try number(values.next() orelse return error.InvalidCad);
    if (values.next() != null) return error.InvalidCad;
    var t = meshes.identity;
    if (n == 16) {
        return try matrix(v);
    } else if (n == 4) {
        const axis = v[0..3].*;
        const length = @sqrt(mesh.dot(axis, axis));
        if (!(length > 0) or !std.math.isFinite(length)) return error.InvalidCad;
        const x, const y, const z = mesh.mul(axis, 1 / length);
        const angle = std.math.degreesToRadians(v[3]);
        const c = @cos(angle);
        const s = @sin(angle);
        const d = 1 - c;
        t = .{ c + x * x * d, y * x * d + z * s, z * x * d - y * s, x * y * d - z * s, c + y * y * d, z * y * d + x * s, x * z * d + y * s, y * z * d - x * s, c + z * z * d, 0, 0, 0 };
    } else if (e.is("scale")) {
        for (0..3) |i| t[4 * i] = v[i];
    } else t[9..12].* = v[0..3].*;
    return t;
}

const sample =
    \\<library_geometries><geometry id="g"><mesh>
    \\<source id="pos"><float_array id="f" count="17">99 0 0 0 1 2 0 0 1 2 3 0 1 0 3 0 1</float_array>
    \\<technique_common><accessor source="#f" count="4" stride="4" offset="1"/></technique_common></source>
    \\<vertices id="v"><input semantic="POSITION" source="#pos"/></vertices>
    \\<polylist count="1"><input semantic="NORMAL" offset="0"/><input semantic="VERTEX" source="#v" offset="1"/>
    \\<vcount>4</vcount><p>9 0 9 1 9 2 9 3</p></polylist>
    \\<triangles count="1"><input semantic="VERTEX" source="#v"/><p>0 1 2</p></triangles>
    \\</mesh></geometry></library_geometries>
;

test "sniff XML root, share accessor across interleaved polylist and triangles" {
    const doc = "\xef\xbb\xbf<?xml version='1.0'?><!--x--><c:COLLADA>" ++ sample ++ "</c:COLLADA>";
    try std.testing.expect(sniff(doc));
    try std.testing.expect(!sniff("<xml><COLLADA/>"));
    var m = mesh.Mesh.init(std.testing.allocator);
    defer m.deinit();
    try parse(&m, doc);
    try std.testing.expectEqual(4, m.points.items.len);
    try std.testing.expectEqual(3, m.triangles.items.len);
    try std.testing.expectEqual(mesh.Vec{ 2, 0, 3 }, m.points.items[2]);
    try std.testing.expectEqual([3]u32{ 0, 1, 2 }, m.triangles.items[2].v);
}

test "selected visual scene, nested ordered transforms, referenced nodes and units" {
    const doc =
        \\<COLLADA><asset><unit meter="0.5"/><up_axis>Z_UP</up_axis></asset>
        \\<scene><instance_visual_scene url="#active"/></scene>
        \\<library_visual_scenes><visual_scene id="unused"/><visual_scene id="active">
        \\<node><translate>2 4 6</translate><rotate>0 0 1 90</rotate>
        \\<node><scale>2 1 1</scale><instance_geometry url="#g"/></node></node>
        \\<node><instance_node url="#part"/></node></visual_scene></library_visual_scenes>
        \\<library_nodes><node id="part"><matrix>1 0 0 8 0 1 0 4 0 0 1 2 0 0 0 1</matrix>
        \\<instance_geometry url="#g"/></node></library_nodes>
    ++ sample ++ "</COLLADA>";
    var m = mesh.Mesh.init(std.testing.allocator);
    defer m.deinit();
    try parse(&m, doc);
    try std.testing.expectEqual(6, m.triangles.items.len);
    for (m.points.items[1], mesh.Vec{ 1, 4, 3 }) |got, want| try std.testing.expectApproxEqAbs(want, got, 1e-10);
    try std.testing.expectEqual(mesh.Vec{ 5, 2, 1 }, m.points.items[5]);
}

test "reject invalid indices, incomplete tuples and recursion" {
    var m = mesh.Mesh.init(std.testing.allocator);
    defer m.deinit();
    const start = "<COLLADA>" ++ sample;
    const end = "</COLLADA>";
    for ([_]Str{ "9 4", "9  " }) |bad| {
        var doc = (start ++ end).*;
        const pos = std.mem.find(u8, &doc, "9 3</p>").?;
        @memcpy(doc[pos..][0..3], bad);
        try std.testing.expectError(error.InvalidCad, parse(&m, &doc));
    }
    try std.testing.expectError(error.InvalidCad, parse(&m, start ++ "<library_visual_scenes><visual_scene><node id='n'><instance_node url='#n'/></node></visual_scene></library_visual_scenes>" ++ end));
    try std.testing.expectError(error.CadTooLarge, parse(&m, comptime deep: {
        var s: Str = "<COLLADA>";
        for (0..98) |_| s = s ++ "<node>";
        break :deep s;
    }));
}

test "selection keeps ancestor placement, full hierarchy and triangle owner" {
    const doc = "<COLLADA>" ++ sample ++
        "<library_visual_scenes><visual_scene><node id='root'><translate>4 0 0</translate><node id='a' name='Arm'><node id='hand'><instance_geometry url='#g'/></node></node><node id='b'><instance_geometry url='#g'/></node></node></visual_scene></library_visual_scenes></COLLADA>";
    for ([_]Str{ "Arm", "a" }) |key| {
        var m = mesh.Mesh.init(std.testing.allocator);
        defer m.deinit();
        m.pose.select = key;
        try parse(&m, doc);
        try std.testing.expectEqual(4, m.catalog.nodes.items.len);
        try std.testing.expectEqual(3, m.triangles.items.len);
        try std.testing.expectEqual(4, m.points.items[0][0]);
        const owner = m.catalog.nodes.items[m.triangles.items[0].owner.?];
        try std.testing.expectEqualStrings("hand", owner.id);
        try std.testing.expectEqualStrings("a", owner.parent.?);
    }
}

test "instance-specific diffuse and UV set binding, sampler surface and local image" {
    const doc =
        \\<COLLADA><library_images><image id="img"><init_from>map%20a.png</init_from></image></library_images>
        \\<library_effects><effect id="paint"><profile_COMMON><technique><lambert><diffuse><color>1 .5 0 1</color></diffuse></lambert></technique></profile_COMMON></effect>
        \\<effect id="map"><profile_COMMON><newparam sid="s"><surface><init_from>img</init_from></surface></newparam><newparam sid="t"><sampler2D><source>s</source></sampler2D></newparam>
        \\<technique><phong><diffuse><texture texture="t" texcoord="UV"/></diffuse></phong></technique></profile_COMMON></effect></library_effects>
        \\<library_materials><material id="a"><instance_effect url="#paint"/></material><material id="b"><instance_effect url="#map"/></material></library_materials>
        \\<library_geometries><geometry id="g"><mesh><source id="x"><float_array>0 0 0 1 0 0 0 1 0</float_array></source><source id="uv"><float_array>0 0 1 0 0 1</float_array></source>
        \\<vertices id="v"><input semantic="POSITION" source="#x"/></vertices><triangles material="M"><input semantic="VERTEX" source="#v"/><input semantic="TEXCOORD" set="1" source="#uv" offset="1"/><p>0 2 1 0 2 1</p></triangles></mesh></geometry></library_geometries>
        \\<library_visual_scenes><visual_scene><node><instance_geometry url="#g"><bind_material><technique_common><instance_material symbol="M" target="#a"/></technique_common></bind_material></instance_geometry>
        \\<instance_geometry url="#g"><bind_material><technique_common><instance_material symbol="M" target="#b"><bind_vertex_input semantic="UV" input_semantic="TEXCOORD" input_set="1"/></instance_material></technique_common></bind_material></instance_geometry></node></visual_scene></library_visual_scenes></COLLADA>
    ;
    const Fake = struct {
        fn load(_: *anyopaque, a: std.mem.Allocator, name: Str) ?[]u8 {
            return if (eq(name, "map a.png")) a.dupe(u8, "test") catch null else null;
        }
        fn decode(a: std.mem.Allocator, bytes: Str) Error!mesh.Texture {
            return .{ .width = 1, .height = 1, .rgba = try a.dupe(u8, bytes) };
        }
    };
    var m = mesh.Mesh.init(std.testing.allocator);
    defer m.deinit();
    m.assets = .{ .ctx = &m, .load = Fake.load };
    m.decode_texture = Fake.decode;
    try parse(&m, doc);
    try std.testing.expectEqual(mesh.Color{ 255, 128, 0 }, m.triangles.items[0].color.?);
    try std.testing.expectEqual([3][2]f64{ .{ 0, 0 }, .{ 0, 1 }, .{ 1, 1 } }, m.mappings.get(1).?.uv);
}

test "static skin: bind shape, inverse bind, offset weights and later unselected joints" {
    const doc = "<COLLADA><asset><up_axis>Z_UP</up_axis></asset>" ++ sample ++
        \\<library_controllers><controller id="c"><skin source="#g">
        \\<bind_shape_matrix>1 0 0 3 0 1 0 0 0 0 1 0 0 0 0 1</bind_shape_matrix>
        \\<source id="j"><Name_array count="2">base tip</Name_array></source>
        \\<source id="i"><float_array>1 0 0 -1 0 1 0 0 0 0 1 0 0 0 0 1 1 0 0 -1 0 1 0 0 0 0 1 0 0 0 0 1</float_array></source>
        \\<source id="w"><float_array>1 3</float_array></source>
        \\<joints><input semantic="JOINT" source="#j"/><input semantic="INV_BIND_MATRIX" source="#i"/></joints>
        \\<vertex_weights count="4"><input semantic="WEIGHT" source="#w" offset="0"/><input semantic="JOINT" source="#j" offset="1"/>
        \\<vcount>2 1 1 0</vcount><v>0 0 1 1 0 0 0 1</v></vertex_weights></skin></controller></library_controllers>
        \\<library_visual_scenes><visual_scene><node><translate>5 0 0</translate><node name="body"><instance_controller url="#c"><skeleton>#arm</skeleton></instance_controller></node>
        \\<node id="arm" sid="base"><translate>1 0 0</translate><node sid="tip"><translate>0 4 0</translate></node></node></node></visual_scene></library_visual_scenes></COLLADA>
    ;
    var m = mesh.Mesh.init(std.testing.allocator);
    defer m.deinit();
    m.pose.select = "body";
    try parse(&m, doc);
    try std.testing.expectEqual(mesh.Vec{ 8, 3, 0 }, m.points.items[0]);
    try std.testing.expectEqual(mesh.Vec{ 10, 0, 0 }, m.points.items[1]);
    try std.testing.expectEqual(mesh.Vec{ 10, 7, 0 }, m.points.items[2]);
    try std.testing.expectEqual(mesh.Vec{ 8, 3, 0 }, m.points.items[3]);
    var bad = doc.*;
    bad[std.mem.find(u8, &bad, "<v>0 0").? + 5] = '2';
    try std.testing.expectError(error.InvalidCad, parse(&m, &bad));
}
