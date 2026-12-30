//! 3MF: a ZIP holding XML, with one model part saying what to build
//! and maybe others holding the objects. Every part a build reaches is
//! read once, and only then are references joined up, so neither files
//! nor objects that name each other in a circle can go round for ever.
//!
//! The ZIP reader takes sizes from the central directory, which has to
//! agree with what comes out: a part gets a buffer of the size it
//! claims, and the claims of a whole file share one ceiling.

const std = @import("std");
pub const mesh = @import("mesh.zig");
const meshes = @import("meshes.zig");

const Allocator = std.mem.Allocator;
const Mesh = mesh.Mesh;
const Error = mesh.Error;
const Color = mesh.Color;

/// Bytes of XML read from one file, once inflated. Two million triangles
/// come to about 150 MB of XML.
const max_inflated = 256 << 20;

pub fn sniff(bytes: []const u8) bool {
    if (!std.mem.startsWith(u8, bytes, "PK\x03\x04")) return false;
    var zip = Zip.open(bytes) catch return false;
    while (zip.next() catch return false) |entry| if (isModel(entry.name)) return true;
    return false;
}

/// Reads a 3MF package into `m`, which has to be empty.
pub fn parse(m: *Mesh, bytes: []const u8) Error!void {
    var arena_state: std.heap.ArenaAllocator = .init(m.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var r: Reader = .{ .arena = arena, .zip = try .open(bytes), .scene = .{ .arena = arena } };
    try r.run(m);
}

fn isModel(name: []const u8) bool {
    return std.ascii.endsWithIgnoreCase(name, ".model");
}

const Zip = struct {
    bytes: []const u8,
    first: usize,
    end: usize,
    at: usize,
    inflated: usize = 0,

    const Entry = struct {
        name: []const u8,
        method: u16,
        encrypted: bool,
        packed_size: u64,
        size: u64,
        offset: u64,
    };

    fn int(z: *const Zip, comptime T: type, at: u64) Error!T {
        if (at > z.bytes.len or z.bytes.len - at < @sizeOf(T)) return error.InvalidCad;
        return std.mem.readInt(T, z.bytes[@intCast(at)..][0..@sizeOf(T)], .little);
    }

    fn slice(z: *const Zip, at: u64, len: u64) Error![]const u8 {
        if (at > z.bytes.len or len > z.bytes.len - at) return error.InvalidCad;
        return z.bytes[@intCast(at)..][0..@intCast(len)];
    }

    fn open(bytes: []const u8) Error!Zip {
        var z: Zip = .{ .bytes = bytes, .first = 0, .end = 0, .at = 0 };
        // The end record is last but for a comment of up to 64 KB.
        const from = bytes.len -| (22 + 65535);
        const at = from + (std.mem.findLast(u8, bytes[from..], "PK\x05\x06") orelse return error.InvalidCad);
        var size: u64 = try z.int(u32, at + 12);
        var start: u64 = try z.int(u32, at + 16);
        if (size == 0xffffffff or start == 0xffffffff or try z.int(u16, at + 10) == 0xffff) {
            if (at < 20 or !std.mem.eql(u8, bytes[at - 20 ..][0..4], "PK\x06\x07")) return error.InvalidCad;
            const wide = try z.int(u64, at - 12);
            if (!std.mem.eql(u8, try z.slice(wide, 4), "PK\x06\x06")) return error.InvalidCad;
            size = try z.int(u64, wide +| 40);
            start = try z.int(u64, wide +| 48);
        }
        const directory = try z.slice(start, size);
        // Names are looked up by going through it.
        if (directory.len > 4 << 20) return error.CadTooLarge;
        z.first = @intCast(start);
        z.end = z.first + directory.len;
        z.at = z.first;
        return z;
    }

    fn next(z: *Zip) Error!?Entry {
        if (z.at == z.end) return null;
        const head = try z.slice(z.at, 46);
        if (!std.mem.eql(u8, head[0..4], "PK\x01\x02")) return error.InvalidCad;
        const name_len = try z.int(u16, z.at + 28);
        const extra_len = try z.int(u16, z.at + 30);
        const total = 46 + @as(usize, name_len) + extra_len + try z.int(u16, z.at + 32);
        if (total > z.end - z.at) return error.InvalidCad;
        var e: Entry = .{
            .name = try z.slice(z.at + 46, name_len),
            .method = try z.int(u16, z.at + 10),
            .encrypted = try z.int(u16, z.at + 8) & 1 != 0,
            .packed_size = try z.int(u32, z.at + 20),
            .size = try z.int(u32, z.at + 24),
            .offset = try z.int(u32, z.at + 42),
        };
        // ZIP64 puts whichever of these don't fit in an extra field,
        // in this order.
        var extra = try z.slice(z.at + 46 + @as(usize, name_len), extra_len);
        while (extra.len >= 4) {
            const id = std.mem.readInt(u16, extra[0..2], .little);
            const len = std.mem.readInt(u16, extra[2..4], .little);
            if (len > extra.len - 4) break;
            var field = extra[4..][0..len];
            extra = extra[4 + @as(usize, len) ..];
            if (id != 1) continue;
            for ([_]*u64{ &e.size, &e.packed_size, &e.offset }) |value| if (value.* == 0xffffffff) {
                if (field.len < 8) return error.InvalidCad;
                value.* = std.mem.readInt(u64, field[0..8], .little);
                field = field[8..];
            };
        }
        z.at += total;
        return e;
    }

    /// The entry called `name`, compared the way part names are.
    fn find(z: *Zip, name: []const u8) Error!?Entry {
        z.at = z.first;
        while (try z.next()) |e| if (std.ascii.eqlIgnoreCase(bare(e.name), bare(name))) return e;
        return null;
    }

    fn read(z: *Zip, arena: Allocator, e: Entry) Error![]const u8 {
        if (e.encrypted) return error.UnsupportedCad;
        const head = try z.slice(e.offset, 30);
        if (!std.mem.eql(u8, head[0..4], "PK\x03\x04")) return error.InvalidCad;
        const skip = 30 + @as(u64, try z.int(u16, e.offset + 26)) + try z.int(u16, e.offset + 28);
        const data = try z.slice(e.offset + skip, e.packed_size);
        if (e.method != 0 and e.method != 8) return error.UnsupportedCad;
        // Stored parts count too, as entries can share the same bytes.
        const size = if (e.method == 0) data.len else e.size;
        if (size > max_inflated - z.inflated) return error.CadTooLarge;
        z.inflated += @intCast(size);
        if (e.method == 0) return data;
        // Deflate can't do better than this, so a small file can't
        // claim a large buffer.
        if (e.size / 1040 > data.len) return error.InvalidCad;
        const out = try arena.alloc(u8, @intCast(e.size));
        const window = try arena.alloc(u8, std.compress.flate.max_window_len);
        var input: std.Io.Reader = .fixed(data);
        var inflate = std.compress.flate.Decompress.init(&input, .raw, window);
        inflate.reader.readSliceAll(out) catch return error.InvalidCad;
        return out;
    }
};

fn bare(name: []const u8) []const u8 {
    return std.mem.trimStart(u8, name, "/");
}

const Reader = struct {
    arena: Allocator,
    zip: Zip,
    scene: meshes.Scene,
    documents: std.ArrayList(Document) = .empty,
    names: std.StringHashMapUnmanaged(usize) = .empty,
    references: std.ArrayList(Reference) = .empty,

    /// Object ids count from one in each part.
    const Document = struct { name: []const u8, objects: std.AutoHashMapUnmanaged(u32, usize) = .empty };
    /// Object `id` of a document, inside `owner` or in the build itself.
    const Reference = struct { owner: ?usize, document: usize, id: u32, at: meshes.Transform };

    fn run(r: *Reader, m: *Mesh) Error!void {
        _ = try r.document(try r.start());
        var i: usize = 0;
        while (i < r.documents.items.len) : (i += 1) try r.model(i);

        var built = false;
        for (r.references.items) |ref| {
            const object = r.documents.items[ref.document].objects.get(ref.id) orelse return error.InvalidCad;
            if (ref.owner) |owner| try r.scene.place(owner, .{ .object = object, .at = ref.at }) else built = true;
        }
        if (built) {
            for (r.references.items) |ref| if (ref.owner == null)
                try r.scene.draw(m, r.documents.items[ref.document].objects.get(ref.id).?, ref.at);
        } else try r.scene.drawUnused(m);
        if (m.triangles.items.len == 0) return error.InvalidCad;
    }

    /// The part the package says to open, or failing that any model.
    fn start(r: *Reader) Error![]const u8 {
        if (try r.zip.find("_rels/.rels")) |entry| {
            var xml: meshes.Xml = .{ .bytes = try r.zip.read(r.arena, entry) };
            while (try xml.next()) |event| {
                if (event != .open) continue;
                const kind = event.open.attr("Type") orelse continue;
                if (!std.mem.endsWith(u8, kind, "/3dmodel")) continue;
                const target = event.open.attr("Target") orelse continue;
                if (try r.zip.find(target) != null) return target;
                break;
            }
        }
        r.zip.at = r.zip.first;
        while (try r.zip.next()) |entry| if (isModel(entry.name)) return entry.name;
        return error.InvalidCad;
    }

    /// The document for a part, which joins the queue when it's new.
    fn document(r: *Reader, name: []const u8) Error!usize {
        var buf: [1024]u8 = undefined;
        if (name.len > buf.len) return error.InvalidCad;
        const key = std.ascii.lowerString(&buf, bare(name));
        if (r.names.get(key)) |i| return i;
        const i = r.documents.items.len;
        if (i == 1024) return error.CadTooLarge;
        try r.names.put(r.arena, try r.arena.dupe(u8, key), i);
        try r.documents.append(r.arena, .{ .name = name });
        return i;
    }

    fn model(r: *Reader, self: usize) Error!void {
        const entry = try r.zip.find(r.documents.items[self].name) orelse return error.InvalidCad;
        var xml: meshes.Xml = .{ .bytes = try r.zip.read(r.arena, entry) };
        var groups: std.AutoHashMapUnmanaged(u32, std.ArrayList(?Color)) = .empty;
        var group: ?u32 = null;
        var object: ?usize = null;
        var base: struct { group: ?u32 = null, index: ?u32 = null } = .{};
        var whole = false;
        // Other extensions reuse names like vertex, so where an element
        // sits matters as much as what it's called.
        const Name = enum { model, object, vertex, triangle, component, item, basematerials, colorgroup, base, color };
        while (try xml.next()) |event| switch (event) {
            .text => {},
            .close => |text| switch (std.meta.stringToEnum(Name, text) orelse continue) {
                .model => whole = true,
                .object => object = null,
                .basematerials, .colorgroup => group = null,
                else => {},
            },
            .open => |tag| switch (std.meta.stringToEnum(Name, tag.name) orelse continue) {
                .model => {},
                .object => {
                    const id = try whole32(tag, "id") orelse return error.InvalidCad;
                    base = .{ .group = try whole32(tag, "pid"), .index = try whole32(tag, "pindex") };
                    const at = r.scene.objects.items.len;
                    try r.scene.objects.append(r.arena, .{});
                    try r.documents.items[self].objects.put(r.arena, id, at);
                    if (!tag.empty) object = at;
                },
                .basematerials, .colorgroup => {
                    const id = try whole32(tag, "id") orelse return error.InvalidCad;
                    try groups.put(r.arena, id, .empty);
                    if (!tag.empty) group = id;
                },
                .base, .color => |name| if (group) |id| {
                    const text = tag.attr(if (name == .base) "displaycolor" else "color") orelse "";
                    try groups.getPtr(id).?.append(r.arena, hex(text));
                },
                .vertex => if (object) |o| {
                    const points = &r.scene.objects.items[o].points;
                    if (points.items.len >= mesh.max_points) return error.CadTooLarge;
                    var p: mesh.Vec = undefined;
                    for (&p, [_][]const u8{ "x", "y", "z" }) |*c, name|
                        c.* = try meshes.number(tag.attr(name) orelse return error.InvalidCad);
                    try points.append(r.arena, p);
                },
                .triangle => if (object) |o| {
                    const faces = &r.scene.objects.items[o].faces;
                    if (faces.items.len >= mesh.max_triangles) return error.CadTooLarge;
                    var face: mesh.Triangle = undefined;
                    for (&face.v, [_][]const u8{ "v1", "v2", "v3" }) |*i, name|
                        i.* = try whole32(tag, name) orelse return error.InvalidCad;
                    face.color = null;
                    const colors = if (try whole32(tag, "pid") orelse base.group) |id| groups.get(id) else null;
                    if (colors) |list| {
                        const first = try whole32(tag, "p1") orelse base.index;
                        var shades: [3]?Color = undefined;
                        for (&shades, [_][]const u8{ "p1", "p2", "p3" }) |*s, name| {
                            const i = try whole32(tag, name) orelse first orelse std.math.maxInt(u32);
                            s.* = if (i < list.items.len) list.items[i] else null;
                        }
                        face.color = meshes.blend(&shades);
                    }
                    try faces.append(r.arena, face);
                },
                .component => if (object) |o| try r.refer(self, o, tag),
                // Only the part a package opens on says what to build.
                .item => if (self == 0) try r.refer(self, null, tag),
            },
        };
        if (!whole) return error.InvalidCad;
    }

    fn refer(r: *Reader, self: usize, owner: ?usize, tag: meshes.Xml.Tag) Error!void {
        var at = meshes.identity;
        if (tag.attr("transform")) |text| {
            var it = std.mem.tokenizeAny(u8, text, " \t\r\n");
            for (&at) |*v| v.* = try meshes.number(it.next() orelse return error.InvalidCad);
        }
        try r.references.append(r.arena, .{
            .owner = owner,
            .document = if (tag.attr("path")) |path| try r.document(path) else self,
            .id = try whole32(tag, "objectid") orelse return error.InvalidCad,
            .at = at,
        });
    }
};

fn whole32(tag: meshes.Xml.Tag, name: []const u8) Error!?u32 {
    const text = tag.attr(name) orelse return null;
    return std.fmt.parseInt(u32, std.mem.trim(u8, text, " "), 10) catch error.InvalidCad;
}

/// #RRGGBB, with or without an alpha after it.
fn hex(text: []const u8) ?Color {
    if ((text.len != 7 and text.len != 9) or text[0] != '#') return null;
    var out: Color = undefined;
    _ = std.fmt.hexToBytes(&out, text[1..7]) catch return null;
    return out;
}

const testing = std.testing;
const TestPart = struct { []const u8, []const u8 };

/// A ZIP of `parts`, deflated when `pack` is set.
fn testZip(parts: []const TestPart, pack: bool) ![]u8 {
    const gpa = testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var directory: std.ArrayList(u8) = .empty;
    defer directory.deinit(gpa);
    const le = std.mem.nativeToLittle;
    for (parts) |part| {
        const name, const text = part;
        var packed_text: std.Io.Writer.Allocating = .init(gpa);
        defer packed_text.deinit();
        if (pack) {
            try packed_text.ensureTotalCapacity(64);
            const window = try gpa.alloc(u8, std.compress.flate.max_window_len);
            defer gpa.free(window);
            var flate = try std.compress.flate.Compress.init(&packed_text.writer, window, .raw, .fastest);
            try flate.writer.writeAll(text);
            try flate.finish();
        }
        const data = if (pack) packed_text.written() else text;
        // Everything the two kinds of header have in common.
        var shared: [26]u8 = @splat(0);
        shared[4] = if (pack) 8 else 0;
        shared[14..18].* = std.mem.toBytes(le(u32, @intCast(data.len)));
        shared[18..22].* = std.mem.toBytes(le(u32, @intCast(text.len)));
        shared[22..24].* = std.mem.toBytes(le(u16, @intCast(name.len)));
        try directory.appendSlice(gpa, "PK\x01\x02\x14\x00");
        try directory.appendSlice(gpa, &shared);
        try directory.appendSlice(gpa, &@as([10]u8, @splat(0)));
        try directory.appendSlice(gpa, &std.mem.toBytes(le(u32, @intCast(out.items.len))));
        try directory.appendSlice(gpa, name);
        try out.appendSlice(gpa, "PK\x03\x04");
        try out.appendSlice(gpa, &shared);
        try out.appendSlice(gpa, name);
        try out.appendSlice(gpa, data);
    }
    const start = out.items.len;
    try out.appendSlice(gpa, directory.items);
    try out.appendSlice(gpa, "PK\x05\x06\x00\x00\x00\x00");
    for (0..2) |_| try out.appendSlice(gpa, &std.mem.toBytes(le(u16, @intCast(parts.len))));
    for ([_]usize{ directory.items.len, start }) |n| try out.appendSlice(gpa, &std.mem.toBytes(le(u32, @intCast(n))));
    try out.appendSlice(gpa, "\x00\x00");
    return out.toOwnedSlice(gpa);
}

fn testFails(expected: Error, bytes: []const u8) !void {
    var m: Mesh = .init(testing.allocator);
    defer m.deinit();
    try testing.expectError(expected, parse(&m, bytes));
}

fn testParts(m: *Mesh, parts: []const TestPart, pack: bool) !void {
    const bytes = try testZip(parts, pack);
    defer testing.allocator.free(bytes);
    try testing.expect(sniff(bytes));
    try parse(m, bytes);
}

const test_mesh = "<mesh><vertices><vertex x='0' y='0' z='0'/><vertex x='2' y='0' z='0'/><vertex x='0' y='2' z='0'/></vertices>" ++
    "<triangles><triangle v1='0' v2='1' v3='2'/><triangle v1='0' v2='1' v3='2' pid='2' p1='0' p2='1' p3='1'/></triangles></mesh>";
const test_rels = "<Relationships><Relationship Id='a' Type='http://x/thumbnail' Target='/t.png'/>" ++
    "<Relationship Id='b' Target='/3D/main.model' Type='http://schemas.microsoft.com/3dmanufacturing/2013/01/3dmodel'/></Relationships>";
const test_main = "<?xml version='1.0'?><model xmlns:p='x'><resources><object id='9'><components>" ++
    "<component p:path='/3D/Objects/part.model' objectid='1' transform='0 1 0 -1 0 0 0 0 1 10 0 0'/>" ++
    "<component p:path='/3D/Objects/part.model' objectid='1'/></components></object></resources>" ++
    "<build><item objectid='9' transform='1 0 0 0 1 0 0 0 1 0 0 5'/></build></model>";
const test_part = "<m:model><m:resources><basematerials id='1'><base name='r' displaycolor='#FF0000FF'/></basematerials>" ++
    "<m:colorgroup id='2'><m:color color='#000000'/><m:color color='#00FF00'/></m:colorgroup>" ++
    "<object id='1' pid='1' pindex='0'>" ++ test_mesh ++ "</object></m:resources><build><item objectid='1'/></build></m:model>";

test "a build reaches objects in other parts, placed and coloured" {
    for ([_]bool{ false, true }) |pack| {
        var m: Mesh = .init(testing.allocator);
        defer m.deinit();
        try testParts(&m, &.{
            .{ "3D/Objects/part.model", test_part }, .{ "_rels/.rels", test_rels }, .{ "3D/main.model", test_main },
        }, pack);
        try testing.expectEqual(@as(usize, 4), m.triangles.items.len);
        try testing.expectEqual(mesh.Vec{ 10, 2, 5 }, m.points.items[1]);
        try testing.expectEqual(mesh.Vec{ 2, 0, 5 }, m.points.items[4]);
        try testing.expectEqual(Color{ 255, 0, 0 }, m.triangles.items[0].color.?);
        try testing.expectEqual(Color{ 0, 170, 0 }, m.triangles.items[1].color.?);
    }
}

test "without relationships any model will do, and circles are refused" {
    var m: Mesh = .init(testing.allocator);
    defer m.deinit();
    try testParts(&m, &.{ .{ "a.txt", "" }, .{ "part.model", test_part } }, false);
    try testing.expectEqual(@as(usize, 2), m.triangles.items.len);
    const circle = "<model><resources><object id='1'><components><component objectid='2'/></components></object>" ++
        "<object id='2'><components><component path='/b.model' objectid='1'/></components></object></resources><build><item objectid='1'/></build></model>";
    const back = "<model><resources><object id='1'><components><component path='/a.model' objectid='2'/></components></object></resources><build/></model>";
    {
        var n: Mesh = .init(testing.allocator);
        defer n.deinit();
        try testing.expectError(error.InvalidCad, testParts(&n, &.{ .{ "a.model", circle }, .{ "b.model", back } }, false));
    }
    {
        var n: Mesh = .init(testing.allocator);
        defer n.deinit();
        try testing.expectError(error.InvalidCad, testParts(&n, &.{.{ "a.model", circle }}, false));
    }
}

test "a ZIP that lies about its sizes is refused" {
    const gpa = testing.allocator;
    const bytes = try testZip(&.{.{ "a.model", test_part }}, true);
    defer gpa.free(bytes);
    const entry = std.mem.findLast(u8, bytes, "PK\x01\x02").?;
    const size = bytes[entry + 24 ..][0..4];
    const honest = std.mem.readInt(u32, size, .little);
    for ([_]struct { u32, Error }{
        .{ honest + 1, error.InvalidCad },
        .{ 200 << 20, error.InvalidCad },
        .{ 1 << 30, error.CadTooLarge },
    }) |case| {
        std.mem.writeInt(u32, size, case[0], .little);
        try testFails(case[1], bytes);
    }
    std.mem.writeInt(u32, size, honest, .little);
    var m: Mesh = .init(gpa);
    defer m.deinit();
    try parse(&m, bytes);
    try testing.expect(!sniff(bytes[0 .. bytes.len - 30]));
    try testing.expect(!sniff("PK\x03\x04"));
}
