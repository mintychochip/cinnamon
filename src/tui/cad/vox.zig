//! MagicaVoxel Z-up grids and scene graphs. Transform nodes are selectable
//! objects; groups and shapes describe their children and shared geometry.
const std = @import("std");
pub const mesh = @import("mesh.zig");

pub fn sniff(bytes: []const u8) bool {
    return bytes.len >= 12 and std.mem.startsWith(u8, bytes, "VOX ") and std.mem.eql(u8, bytes[8..12], "MAIN");
}

fn word(bytes: []const u8) u32 {
    return std.mem.readInt(u32, bytes[0..4], .little);
}

pub fn parse(m: *mesh.Mesh, bytes: []const u8) mesh.Error!void {
    if (!sniff(bytes) or bytes.len < 20) return error.InvalidCad;
    switch (word(bytes[4..])) {
        150, 200 => {},
        else => return error.UnsupportedCad,
    }
    if (!std.mem.eql(u8, bytes[8..12], "MAIN") or word(bytes[12..]) != 0 or
        word(bytes[16..]) != bytes.len - 20) return error.InvalidCad;

    var size: [3]usize = @splat(0);
    var arena = std.heap.ArenaAllocator.init(m.gpa);
    defer arena.deinit();
    var scene: Scene = .{ .a = arena.allocator(), .m = m };
    var rgba: ?[]const u8 = null;
    var pack: ?u32 = null;
    var rest = bytes[20..];
    var chunks: usize = 0;
    while (rest.len != 0) : (chunks += 1) {
        if (chunks >= 65536) return error.CadTooLarge;
        if (rest.len < 12) return error.InvalidCad;
        const id = rest[0..4];
        const len = word(rest[4..]);
        const children = word(rest[8..]);
        rest = rest[12..];
        if (len > rest.len or children > rest.len - len) return error.InvalidCad;
        if (children != 0) return error.UnsupportedCad;
        const data = rest[0..len];
        rest = rest[len..];
        if (std.mem.eql(u8, id, "PACK")) {
            if (pack != null or len != 4 or word(data) == 0) return error.InvalidCad;
            pack = word(data);
        } else if (std.mem.eql(u8, id, "SIZE")) {
            if (len != 12) return error.InvalidCad;
            if (size[0] != 0) return error.InvalidCad;
            for (&size, 0..) |*dim, axis| {
                dim.* = word(data[axis * 4 ..]);
                if (dim.* == 0) return error.InvalidCad;
                if (dim.* > 256) return error.CadTooLarge;
            }
        } else if (std.mem.eql(u8, id, "XYZI")) {
            if (size[0] == 0 or len < 4 or (len - 4) % 4 != 0 or
                word(data) != (len - 4) / 4 or len == 4) return error.InvalidCad;

            if (word(data) > size[0] * size[1] * size[2]) return error.InvalidCad;
            try scene.models.append(scene.a, .{ .size = size, .voxels = data[4..] });
            size = @splat(0);
        } else if (std.mem.eql(u8, id, "RGBA")) {
            if (rgba != null or len != 1024) return error.InvalidCad;
            rgba = data;
        } else if (std.mem.eql(u8, id, "nTRN") or std.mem.eql(u8, id, "nGRP") or
            std.mem.eql(u8, id, "nSHP") or std.mem.eql(u8, id, "LAYR"))
        {
            try scene.read(id, data);
        } else if (std.mem.eql(u8, id, "IMAP")) {
            return error.UnsupportedCad;
        }
    }
    const models = scene.models.items;
    if (size[0] != 0 or models.len == 0 or (pack != null and pack.? != models.len)) return error.InvalidCad;
    if (scene.nodes.count() == 0) {
        if (models.len != 1) return error.UnsupportedCad;
        return surface(m, models[0].size, models[0].voxels, rgba);
    }
    scene.rgba = rgba;
    if (scene.max_model >= models.len) return error.InvalidCad;
    if (scene.last > 0) try m.catalog.clip(m.gpa, "timeline", @as(f64, @floatFromInt(scene.last + 1)) / fps);
    defer m.catalog.use(null);
    try scene.walk(0, placement.identity, null, false, false, 0);
    if (scene.visited != scene.nodes.count()) return error.InvalidCad;
}

const placement = @import("meshes.zig");
const Str = []const u8;
const Error = mesh.Error;
const eq = std.mem.eql;
// VOX stores integer frame indices, not a playback rate.
const fps = 10.0;

const Dict = struct {
    name: Str = "",
    hidden: bool = false,
    frame: ?u32 = null,
    translation: ?Str = null,
    rotation: ?Str = null,

    fn transform(d: Dict) Error!placement.Transform {
        var t = placement.identity;
        if (d.rotation) |text| {
            const r = std.fmt.parseInt(u7, text, 10) catch return error.InvalidCad;
            const x: usize = r & 3;
            const y: usize = (r >> 2) & 3;
            if (x >= 3 or y >= 3 or x == y) return error.InvalidCad;
            @memset(t[0..9], 0);
            // VOX encodes each row's nonzero column and sign.
            for ([_]usize{ x, y, 3 - x - y }, 0..) |column, row| {
                t[column * 3 + row] = if (r & (@as(u7, 16) << @intCast(row)) != 0) -1 else 1;
            }
        }
        if (d.translation) |text| {
            var parts = std.mem.tokenizeAny(u8, text, " \t");
            for (t[9..]) |*c| c.* = @floatFromInt(std.fmt.parseInt(i32, parts.next() orelse return error.InvalidCad, 10) catch return error.InvalidCad);
            if (parts.next() != null) return error.InvalidCad;
        }
        return t;
    }
};

const Cursor = struct {
    rest: Str,

    fn take(c: *Cursor, n: usize) Error!Str {
        if (n > c.rest.len) return error.InvalidCad;
        const bytes = c.rest[0..n];
        c.rest = c.rest[n..];
        return bytes;
    }

    fn number(c: *Cursor) Error!u32 {
        const n = word(try c.take(4));
        if (n > std.math.maxInt(i32)) return error.InvalidCad;
        return n;
    }

    fn dict(c: *Cursor) Error!Dict {
        var d: Dict = .{};
        for (0..try c.number()) |_| {
            const key = try c.take(try c.number());
            const v = try c.take(try c.number());
            if (eq(u8, key, "_name")) d.name = v;
            if (eq(u8, key, "_hidden")) d.hidden = eq(u8, v, "1");
            if (eq(u8, key, "_f")) d.frame = std.fmt.parseInt(u31, v, 10) catch return error.InvalidCad;
            if (eq(u8, key, "_t")) d.translation = v;
            if (eq(u8, key, "_r")) d.rotation = v;
        }
        return d;
    }
};

const Node = struct {
    attrs: Dict,
    seen: bool = false,
    kind: union(enum) {
        object: struct { child: u32, layer: i32, at: placement.Transform },
        group: Str,
        shape: u32,
    },
};

const Scene = struct {
    a: std.mem.Allocator,
    m: *mesh.Mesh,
    models: std.ArrayList(struct { size: [3]usize, voxels: Str }) = .empty,
    nodes: std.AutoHashMapUnmanaged(u32, Node) = .empty,
    layers: std.AutoHashMapUnmanaged(i32, bool) = .empty,
    max_model: u32 = 0,
    last: u32 = 0,
    visited: usize = 0,
    rgba: ?Str = null,
    budget: usize = 256 << 20,

    fn read(s: *Scene, tag: Str, bytes: Str) Error!void {
        var c: Cursor = .{ .rest = bytes };
        const id = try c.number();
        const attrs = try c.dict();
        if (eq(u8, tag, "LAYR")) {
            if (word(try c.take(4)) != 0xffffffff or c.rest.len != 0 or
                try s.layers.fetchPut(s.a, @intCast(id), attrs.hidden) != null) return error.InvalidCad;
            return;
        }
        var node: Node = .{ .attrs = attrs, .kind = undefined };
        if (eq(u8, tag, "nGRP")) {
            const count = try c.number();
            if (count > 65536) return error.CadTooLarge;
            node.kind = .{ .group = try c.take(count * 4) };
        } else {
            const object = eq(u8, tag, "nTRN");
            if (object) {
                const child = try c.number();
                if (word(try c.take(4)) != 0xffffffff) return error.InvalidCad;
                const layer: i32 = @bitCast(word(try c.take(4)));
                if (layer < -1) return error.InvalidCad;
                node.kind = .{ .object = .{ .child = child, .layer = layer, .at = placement.identity } };
            }
            const count = try c.number();
            if (count == 0) return error.InvalidCad;
            const time = if (s.m.pose.animation != null) s.m.pose.seconds * fps else 0;
            var prev: u32 = 0;
            for (0..count) |i| {
                const model = if (object) 0 else try c.number();
                s.max_model = @max(s.max_model, model);
                const d = try c.dict();
                const frame = d.frame orelse @as(u32, @intCast(i));
                if (i != 0 and frame <= prev) return error.InvalidCad;
                prev = frame;
                s.last = @max(s.last, frame);
                const active = i == 0 or @as(f64, @floatFromInt(frame)) <= time;
                if (object) {
                    const at = try d.transform();
                    if (active) node.kind.object.at = at;
                } else if (active) node.kind = .{ .shape = model };
            }
        }
        if (c.rest.len != 0 or try s.nodes.fetchPut(s.a, id, node) != null) return error.InvalidCad;
    }

    fn visit(s: *Scene, id: u32) Error!*Node {
        const n = s.nodes.getPtr(id) orelse return error.InvalidCad;
        if (!n.seen) s.visited += 1 else if (n.kind != .shape) return error.InvalidCad;
        n.seen = true;
        return n;
    }

    fn walk(s: *Scene, index: u32, parent_at: placement.Transform, parent: ?Str, selected: bool, hidden: bool, depth: usize) Error!void {
        if (depth > 128) return error.CadTooLarge;
        const n = try s.visit(index);
        if (n.kind != .object) return error.InvalidCad;
        const obj = n.kind.object;
        const child = try s.visit(obj.child);
        const at = placement.compose(obj.at, parent_at);
        const id = try std.fmt.allocPrint(s.a, "node:{d}", .{index});
        const label = if (n.attrs.name.len != 0) n.attrs.name else if (child.attrs.name.len != 0) child.attrs.name else id;
        const m = s.m;
        try m.catalog.node(m.gpa, id, label, parent);
        const show = if (m.pose.select) |wanted| selected or eq(u8, wanted, id) or eq(u8, wanted, label) else true;
        const hide = hidden or n.attrs.hidden or child.attrs.hidden or (s.layers.get(obj.layer) orelse false);
        switch (child.kind) {
            .object => return error.InvalidCad,
            .group => |children| {
                var c: Cursor = .{ .rest = children };
                while (c.rest.len != 0) try s.walk(try c.number(), at, id, show, hide, depth + 1);
            },
            .shape => |model| {
                if (hide or !show) return;
                const grid = s.models.items[model];
                // Repeated sparse instances can cost far more than their output size.
                const size = grid.size;
                const work = (size[0] + 2) * (size[1] + 2) * (size[2] + 2);
                if (work > s.budget) return error.CadTooLarge;
                s.budget -= work;
                m.catalog.use(id);
                const first = m.points.items.len;
                try surface(m, size, grid.voxels, s.rgba);
                // VOX uses an integer pivot, including for odd-sized grids.
                var pivot: mesh.Vec = undefined;
                for (&pivot, size) |*v, dim| v.* = @floatFromInt(dim / 2);
                for (m.points.items[first..]) |*p| p.* = placement.apply(at, mesh.sub(p.*, pivot));
            },
        }
    }
};

// XYZI indices start at one, which names the first RGBA entry. Without
// RGBA the 6x6x6 cube omits black and ends with four ten-step ramps.
fn color(index: u8, rgba: ?[]const u8) mesh.Color {
    const i: usize = index - 1;
    if (rgba) |p| return p[i * 4 ..][0..3].*;
    if (i < 215) return .{
        @intCast(255 - i / 36 * 51),
        @intCast(255 - i / 6 % 6 * 51),
        @intCast(255 - i % 6 * 51),
    };
    const ramp = [_]u8{ 238, 221, 187, 170, 136, 119, 85, 68, 34, 17 };
    const v = ramp[(i - 215) % 10];
    return switch ((i - 215) / 10) {
        0 => .{ v, 0, 0 },
        1 => .{ 0, v, 0 },
        2 => .{ 0, 0, v },
        else => @splat(v),
    };
}

fn offset(p: []const u8, stride: [3]usize) usize {
    var at: usize = 0;
    for (stride, p[0..3]) |step, c| at += step * (1 + @as(usize, c));
    return at;
}

fn surface(m: *mesh.Mesh, size: [3]usize, voxels: []const u8, rgba: ?[]const u8) mesh.Error!void {
    // One empty cell on each side makes all six neighbor reads safe.
    const stride = [3]usize{ 1, size[0] + 2, (size[0] + 2) * (size[1] + 2) };
    const grid = try m.gpa.alloc(u8, stride[2] * (size[2] + 2));
    defer m.gpa.free(grid);
    @memset(grid, 0);
    var faces: usize = 0;
    var cells = std.mem.window(u8, voxels, 4, 4);
    while (cells.next()) |p| {
        for (p[0..3], size) |c, dim| if (c >= dim) return error.InvalidCad;
        const at = offset(p, stride);
        if (p[3] == 0 or grid[at] != 0) return error.InvalidCad;
        grid[at] = p[3];
        // Each pair removes two faces when its second voxel arrives.
        faces += 6;
        for (stride) |step| {
            if (grid[at - step] != 0) faces -= 2;
            if (grid[at + step] != 0) faces -= 2;
        }
    }
    if (faces * 4 > mesh.max_points - m.points.items.len or
        faces * 2 > mesh.max_triangles - m.triangles.items.len) return error.CadTooLarge;
    try m.points.ensureUnusedCapacity(m.gpa, faces * 4);
    try m.triangles.ensureUnusedCapacity(m.gpa, faces * 2);
    cells.reset();
    while (cells.next()) |p| {
        const at = offset(p, stride);
        for (stride, 0..) |step, axis| {
            if (grid[at - step] != 0 and grid[at + step] != 0) continue;
            const c = color(p[3], rgba);
            var a: mesh.Vec = .{ @floatFromInt(p[0]), @floatFromInt(p[1]), @floatFromInt(p[2]) };
            for (0..2) |side| {
                if (side == 1) a[axis] += 1;
                if (grid[if (side == 0) at - step else at + step] != 0) continue;
                var b = a;
                var d = a;
                b[(axis + 2 - side) % 3] += 1;
                d[(axis + 1 + side) % 3] += 1;
                var opposite = b;
                opposite[(axis + 1 + side) % 3] += 1;
                const first = try m.point(a);
                _ = try m.point(b);
                _ = try m.point(opposite);
                _ = try m.point(d);
                try m.triangle(.{ first, first + 1, first + 2 }, c);
                try m.triangle(.{ first, first + 2, first + 3 }, c);
            }
        }
    }
}

fn zeros(comptime n: usize) [n]u8 {
    return @splat(0);
}

const pair = "SIZE\x0c\x00\x00\x00" ++ zeros(4) ++
    "\x02\x00\x00\x00\x01\x00\x00\x00\x01\x00\x00\x00" ++
    "XYZI\x0c\x00\x00\x00" ++ zeros(4) ++
    "\x02\x00\x00\x00\x00\x00\x00\x01\x01\x00\x00\xff";

fn fixture(comptime chunks: []const u8) [20 + chunks.len]u8 {
    var bytes = ("VOX \x96\x00\x00\x00MAIN" ++ zeros(8) ++ chunks).*;
    std.mem.writeInt(u32, bytes[16..20], chunks.len, .little);
    return bytes;
}

test "adjacent voxels omit their shared face and use the trailing palette" {
    const file = fixture(pair ++ "RGBA\x00\x04\x00\x00" ++ zeros(4) ++
        "\x11\x22\x33\xff" ++ zeros(253 * 4) ++ "\x44\x55\x66\xff" ++ zeros(4));
    var m = mesh.Mesh.init(std.testing.allocator);
    defer m.deinit();
    try parse(&m, &file);
    try std.testing.expectEqual(20, m.triangles.items.len);
    for (m.triangles.items, 0..) |t, i| {
        try std.testing.expectEqual(if (i < 10) mesh.Color{ 17, 34, 51 } else mesh.Color{ 68, 85, 102 }, t.color.?);
        const a = m.points.items[t.v[0]];
        const b = m.points.items[t.v[1]];
        const c = m.points.items[t.v[2]];
        const normal = mesh.cross(mesh.sub(b, a), mesh.sub(c, a));
        try std.testing.expect(mesh.dot(normal, mesh.sub(a, .{ 1, 0.5, 0.5 })) > 0);
    }
}

test "default palette and malformed records" {
    var file = fixture(pair);
    var m = mesh.Mesh.init(std.testing.allocator);
    defer m.deinit();
    try std.testing.expect(sniff(&file) and !sniff("VOX"));
    for (0..file.len) |n| try std.testing.expectError(error.InvalidCad, parse(&m, file[0..n]));
    for ([_]usize{ 24, 32, 48, 56, 63, 64, 67 }) |i| {
        const old = file[i];
        file[i] = 0;
        try std.testing.expectError(error.InvalidCad, parse(&m, &file));
        file[i] = old;
    }
    file[64] = 2;
    try std.testing.expectError(error.InvalidCad, parse(&m, &file));
    file[64] = 1;
    try parse(&m, &file);
    try std.testing.expectEqual(mesh.Color{ 255, 255, 255 }, m.triangles.items[0].color.?);
    try std.testing.expectEqual(mesh.Color{ 17, 17, 17 }, m.triangles.items[19].color.?);
}

test "unsupported placement and size limits are checked before emitting faces" {
    var m = mesh.Mesh.init(std.testing.allocator);
    defer m.deinit();
    try std.testing.expectError(error.UnsupportedCad, parse(&m, &fixture(pair ++ pair)));
    try std.testing.expectError(error.InvalidCad, parse(&m, &fixture(pair ++ "nTRN" ++ zeros(8))));
    var file = fixture(pair);
    file[33] = 1;
    try std.testing.expectError(error.CadTooLarge, parse(&m, &file));
    try std.testing.expectEqual(0, m.points.items.len);
}

fn int(comptime n: i32) *const [4]u8 {
    var b: [4]u8 = undefined;
    std.mem.writeInt(i32, &b, n, .little);
    return &@as([4]u8, b);
}

fn chunk(comptime id: []const u8, comptime data: []const u8) []const u8 {
    return id ++ int(data.len) ++ int(0) ++ data;
}

fn attr(comptime key: []const u8, comptime value: []const u8) []const u8 {
    return int(key.len) ++ key ++ int(value.len) ++ value;
}

fn trn(comptime id: i32, comptime name: []const u8, comptime child: i32, comptime layer: i32, comptime frames: []const u8) []const u8 {
    return chunk("nTRN", int(id) ++ int(1) ++ attr("_name", name) ++ int(child) ++ int(-1) ++ int(layer) ++ frames);
}

const still = int(1) ++ int(0);
const shape = chunk("nSHP", int(4) ++ int(0) ++ int(1) ++ int(0) ++ int(0));
const assembly = pair ++ trn(0, "base", 1, -1, int(1) ++ int(2) ++ attr("_t", "10 -2 0") ++ attr("_r", "17")) ++
    chunk("nGRP", int(1) ++ int(0) ++ int(3) ++ int(2) ++ int(3) ++ int(5)) ++
    trn(2, "left", 4, 0, int(1) ++ int(1) ++ attr("_t", "3 0 0")) ++
    trn(3, "right", 4, 0, still) ++ trn(5, "hidden", 4, 1, still) ++ shape ++
    chunk("LAYR", int(1) ++ int(1) ++ attr("_hidden", "1") ++ int(-1));

test "nested transforms place separate instances, retain hidden catalog entries and select branches" {
    for ([_]?[]const u8{ null, "base", "left", "node:3" }, 0..) |sel, i| {
        var m = mesh.Mesh.init(std.testing.allocator);
        defer m.deinit();
        m.pose.select = sel;
        try parse(&m, &fixture(assembly));
        try std.testing.expectEqual(4, m.catalog.nodes.items.len);
        try std.testing.expectEqualStrings("node:0", m.catalog.nodes.items[1].parent.?);
        try std.testing.expectEqual(if (i < 2) @as(usize, 40) else 20, m.triangles.items.len);
        try std.testing.expectEqual(mesh.Vec{ 10, if (i == 3) -3 else 0, 0 }, m.points.items[0]);
        for (m.triangles.items, 0..) |t, j| try std.testing.expectEqual(if (i == 3 or j >= 20) @as(u32, 2) else 1, t.owner.?);
    }
}

test "timeline samples transform and model keys" {
    const file = fixture(chunk("PACK", int(2)) ++ pair ++ pair ++
        trn(0, "moving", 4, -1, int(2) ++ int(0) ++ int(2) ++ attr("_f", "2") ++ attr("_t", "5 0 0")) ++
        chunk("nSHP", int(4) ++ int(0) ++ int(2) ++ int(0) ++ int(0) ++ int(1) ++ int(1) ++ attr("_f", "1")));
    var data = file;
    data[20 + 16 + 2 * pair.len - 5] = 2; // second grid's first voxel palette index
    for ([_]f64{ 0, 0.1, 0.2 }, 0..) |seconds, i| {
        var m = mesh.Mesh.init(std.testing.allocator);
        defer m.deinit();
        m.pose = .{ .animation = "timeline", .seconds = seconds };
        try parse(&m, &data);
        try std.testing.expectEqual(1, m.catalog.clips.items.len);
        try std.testing.expectEqualStrings("timeline", m.catalog.clips.items[0].name);
        try std.testing.expectEqual(mesh.Vec{ if (i == 2) 4 else -1, 0, 0 }, m.points.items[0]);
        try std.testing.expectEqual(color(if (i == 0) 1 else 2, null), m.triangles.items[0].color.?);
    }
}

test "malformed scene chunks and references" {
    inline for (comptime .{
        trn(0, "bad", 4, -1, still),
        shape ++ shape,
        trn(0, "cycle", 1, -1, still) ++ chunk("nGRP", int(1) ++ int(0) ++ int(1) ++ int(0)),
        trn(0, "bad", 4, -1, int(1) ++ int(1) ++ attr("_r", "0")) ++ shape,
        trn(0, "bad", 4, -1, int(1) ++ int(1) ++ attr("_t", "1 2")) ++ shape,
        trn(0, "bad", 4, -1, still) ++ chunk("nSHP", int(4) ++ int(0) ++ int(1) ++ int(1) ++ int(0)),
        chunk("LAYR", int(1) ++ int(1) ++ int(999)),
        chunk("PACK", int(2)),
    }) |extra| {
        var m = mesh.Mesh.init(std.testing.allocator);
        defer m.deinit();
        try std.testing.expectError(error.InvalidCad, parse(&m, &fixture(pair ++ extra)));
    }
}
