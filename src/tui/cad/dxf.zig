//! DXF drawings, ASCII and binary, from R9 to R2018.
//!
//! A DXF is a flat run of code and value pairs, so nothing is parsed
//! into a tree. One pass notes the layers, where each block starts and
//! where the entities are; drawing then reads entities straight from
//! the file, and a block is read again wherever it's inserted. That
//! keeps memory flat, and one budget over everything read bounds how
//! far nested arrays of blocks can multiply.
//!
//! Drawings mix coordinate systems: most flat entities live in one
//! derived from their extrusion direction, the 3D ones in the world.
//! Every drawing function takes the transform out of its own system.

const std = @import("std");
const font = @import("font.zig");
pub const mesh = @import("mesh.zig");

const Allocator = std.mem.Allocator;
const Error = mesh.Error;
const Vec = mesh.Vec;
const Color = mesh.Color;
const Mesh = mesh.Mesh;
const P2 = [2]f64;

const binary_sentinel = "AutoCAD Binary DXF\r\n\x1a\x00";
const max_depth = 32;
const max_degree = 15;
/// Pairs read and shapes compared before a drawing is too large.
const max_work: usize = 40_000_000;
/// Two faces closer than this in direction are one smooth surface.
const crease = 0.82;
/// Beyond this a pattern is a solid tone anyway.
const max_pattern = 20_000;

/// Whether this is a DXF: a sentinel, or a section opening where the
/// file's first pairs, comments aside, should be.
pub fn sniff(bytes: []const u8) bool {
    if (std.mem.startsWith(u8, bytes, binary_sentinel)) return true;
    var c: Cursor = .init(bytes);
    for (0..1000) |_| {
        const t = (c.next() catch return false) orelse return false;
        if (t.code == 999) continue;
        if (t.code != 0 or !std.mem.eql(u8, t.name(), "SECTION")) return false;
        const s = (c.next() catch return false) orelse return false;
        if (s.code != 2) return false;
        for ([_][]const u8{ "HEADER", "CLASSES", "TABLES", "BLOCKS", "ENTITIES", "OBJECTS", "THUMBNAILIMAGE", "ACDSDATA" }) |known| {
            if (std.ascii.eqlIgnoreCase(s.name(), known)) return true;
        }
        return false;
    }
    return false;
}

/// Adds the drawing in `bytes` to `m`, which must be empty.
pub fn parse(m: *Mesh, bytes: []const u8) Error!void {
    var arena_state: std.heap.ArenaAllocator = .init(m.gpa);
    defer arena_state.deinit();
    var scratch_state: std.heap.ArenaAllocator = .init(m.gpa);
    defer scratch_state.deinit();
    var d: Drawing = .{ .mesh = m, .arena = arena_state.allocator(), .scratch = &scratch_state };
    try d.index(bytes);
    d.drawAll() catch |err| {
        if (err != error.CadTooLarge or d.work > max_work) return err;
        // A plate with fifty thousand holes fits with rougher ones.
        d.step = std.math.degreesToRadians(24);
        try d.drawAll();
    };
}

const Tag = struct {
    code: i32,
    value: union(enum) { text: []const u8, number: f64 },

    fn text(t: Tag) []const u8 {
        return switch (t.value) {
            .text => |s| s,
            .number => "",
        };
    }

    fn name(t: Tag) []const u8 {
        return std.mem.trim(u8, t.text(), " \t");
    }

    fn real(t: Tag) Error!f64 {
        const n = switch (t.value) {
            .number => |n| n,
            .text => |s| std.fmt.parseFloat(f64, std.mem.trim(u8, s, " \t")) catch return error.InvalidCad,
        };
        // Far past any drawing, and still safe to square a few times.
        if (!(@abs(n) <= 1e60)) return error.InvalidCad;
        return if (@abs(n) < 1e-60) 0 else n;
    }

    fn int(t: Tag) Error!i64 {
        return @intFromFloat(std.math.clamp(try t.real(), -1e15, 1e15));
    }
};

const Cursor = struct {
    bytes: []const u8,
    pos: usize = 0,
    form: enum { text, short, wide } = .text,
    newline: u8 = '\n',

    fn init(bytes: []const u8) Cursor {
        if (std.mem.startsWith(u8, bytes, binary_sentinel)) {
            const at = binary_sentinel.len;
            // Before R13 a code was one byte. The first is 0, or 999
            // for a comment, and either tells the two widths apart.
            const first: u16 = if (bytes.len >= at + 2) std.mem.readInt(u16, bytes[at..][0..2], .little) else 0;
            return .{ .bytes = bytes, .pos = at, .form = if (first == 0 or first == 999) .wide else .short };
        }
        var pos: usize = if (std.mem.startsWith(u8, bytes, "\xef\xbb\xbf")) 3 else 0;
        while (pos < bytes.len and std.ascii.isWhitespace(bytes[pos])) pos += 1;
        const start = bytes[pos..@min(bytes.len, pos + 4096)];
        const old_mac = std.mem.findScalar(u8, start, '\n') == null and std.mem.findScalar(u8, start, '\r') != null;
        return .{ .bytes = bytes, .pos = pos, .newline = if (old_mac) '\r' else '\n' };
    }

    /// The next pair, or null at the end, where a cut-off pair counts
    /// as none.
    fn next(c: *Cursor) Error!?Tag {
        if (c.form != .text) return c.nextBinary();
        const digits = std.mem.trim(u8, c.line() orelse return null, " \t");
        if (digits.len == 0 and c.pos >= c.bytes.len) return null;
        const code = std.fmt.parseInt(i32, digits, 10) catch return error.InvalidCad;
        return .{ .code = code, .value = .{ .text = c.line() orelse return null } };
    }

    fn line(c: *Cursor) ?[]const u8 {
        if (c.pos >= c.bytes.len) return null;
        const end = std.mem.findScalarPos(u8, c.bytes, c.pos, c.newline) orelse c.bytes.len;
        defer c.pos = end + 1;
        return std.mem.trimEnd(u8, c.bytes[c.pos..end], "\r");
    }

    fn nextBinary(c: *Cursor) Error!?Tag {
        var code: i32 = undefined;
        if (c.form == .wide) {
            code = std.mem.readInt(i16, (c.take(2) orelse return null)[0..2], .little);
        } else {
            code = (c.take(1) orelse return null)[0];
            if (code == 255) code = std.mem.readInt(i16, (c.take(2) orelse return null)[0..2], .little);
        }
        const number: f64 = switch (code) {
            10...59, 110...149, 210...239, 460...469, 1010...1059 => @bitCast(c.little(u64) orelse return null),
            60...79, 170...179, 270...289, 370...389, 400...409, 1060...1070 => @floatFromInt(c.little(i16) orelse return null),
            90...99, 420...429, 440...459, 1071 => @floatFromInt(c.little(i32) orelse return null),
            160...169 => @floatFromInt(c.little(i64) orelse return null),
            290...299 => @floatFromInt(c.little(u8) orelse return null),
            310...319, 1004 => {
                const len = c.little(u8) orelse return null;
                _ = c.take(len) orelse return null;
                return .{ .code = code, .value = .{ .text = "" } };
            },
            else => {
                const end = std.mem.findScalarPos(u8, c.bytes, c.pos, 0) orelse return null;
                defer c.pos = end + 1;
                return .{ .code = code, .value = .{ .text = c.bytes[c.pos..end] } };
            },
        };
        return .{ .code = code, .value = .{ .number = number } };
    }

    fn little(c: *Cursor, T: type) ?T {
        return std.mem.readInt(T, (c.take(@sizeOf(T)) orelse return null)[0..@sizeOf(T)], .little);
    }

    fn take(c: *Cursor, n: usize) ?[]const u8 {
        if (c.bytes.len - c.pos < n) return null;
        defer c.pos += n;
        return c.bytes[c.pos..][0..n];
    }
};

/// Three axes and an origin.
const Frame = struct {
    x: Vec = .{ 1, 0, 0 },
    y: Vec = .{ 0, 1, 0 },
    z: Vec = .{ 0, 0, 1 },
    o: Vec = .{ 0, 0, 0 },

    fn at(f: Frame, p: Vec) Vec {
        return mesh.add(f.o, f.along(p));
    }

    fn along(f: Frame, p: Vec) Vec {
        return mesh.add(mesh.add(mesh.mul(f.x, p[0]), mesh.mul(f.y, p[1])), mesh.mul(f.z, p[2]));
    }

    /// `inner` first, then this.
    fn of(f: Frame, inner: Frame) Frame {
        return .{ .x = f.along(inner.x), .y = f.along(inner.y), .z = f.along(inner.z), .o = f.at(inner.o) };
    }

    fn moved(f: Frame, by: Vec) Frame {
        return f.of(.{ .o = by });
    }

    fn turned(f: Frame, degrees: f64) Frame {
        const a = std.math.degreesToRadians(@rem(degrees, 360));
        return f.of(.{ .x = .{ @cos(a), @sin(a), 0 }, .y = .{ -@sin(a), @cos(a), 0 } });
    }

    fn scaled(f: Frame, by: Vec) Frame {
        return .{ .x = mesh.mul(f.x, by[0]), .y = mesh.mul(f.y, by[1]), .z = mesh.mul(f.z, by[2]), .o = f.o };
    }

    /// The coordinate system an extrusion direction implies, by what
    /// the DXF reference calls the arbitrary axis algorithm.
    fn extruded(normal: Vec) Frame {
        const n = mesh.unit(normal);
        if (mesh.dot(n, n) == 0) return .{};
        const near_z = @abs(n[0]) < 1.0 / 64.0 and @abs(n[1]) < 1.0 / 64.0;
        const x = mesh.unit(mesh.cross(if (near_z) .{ 0, 1, 0 } else .{ 0, 0, 1 }, n));
        return .{ .x = x, .y = mesh.unit(mesh.cross(n, x)), .z = n };
    }
};

const Layer = struct { color: ?Color = null, off: bool = false, frozen: bool = false };
const Block = struct { start: Cursor, base: Vec = @splat(0), open: bool = false };
const Bulged = struct { p: P2, bulge: f64 = 0 };
const Char = struct { cp: u21, scale: f64 = 1 };
/// A surface triangle whose edges are drawn where `shown` has a bit
/// and the surface actually bends or ends.
const Face = struct { v: [3]u32, shown: u3 };

/// How an insert colours and places what's in its block.
const Context = struct {
    frame: Frame = .{},
    color: ?Color = null,
    layer: Layer = .{},
    depth: usize = 0,
};

/// Names in a DXF don't care about case.
const NameContext = struct {
    pub fn hash(_: NameContext, s: []const u8) u64 {
        var h: std.hash.Fnv1a_64 = .init();
        for (s) |c| h.update(&.{std.ascii.toLower(c)});
        return h.final();
    }
    pub fn eql(_: NameContext, a: []const u8, b: []const u8) bool {
        return std.ascii.eqlIgnoreCase(a, b);
    }
};

fn Names(T: type) type {
    return std.HashMapUnmanaged([]const u8, T, NameContext, std.hash_map.default_max_load_percentage);
}

const Kind = enum {
    LINE,
    @"3DLINE",
    CIRCLE,
    ARC,
    ELLIPSE,
    LWPOLYLINE,
    POLYLINE,
    SPLINE,
    HELIX,
    POINT,
    SOLID,
    TRACE,
    @"3DFACE",
    MESH,
    HATCH,
    MPOLYGON,
    LEADER,
    MLINE,
    INSERT,
    DIMENSION,
    ARC_DIMENSION,
    LARGE_RADIAL_DIMENSION,
    ACAD_TABLE,
    TEXT,
    ATTRIB,
    ATTDEF,
    MTEXT,
    // Nothing to see, and no sign that something is missing.
    VIEWPORT,
    VERTEX,
    SEQEND,
};

const Drawing = struct {
    mesh: *Mesh,
    arena: Allocator,
    /// Lists that live as long as one entity.
    scratch: *std.heap.ArenaAllocator,
    layers: Names(Layer) = .empty,
    blocks: Names(Block) = .empty,
    entities: ?Cursor = null,
    /// The entity being read. An insert's is overwritten by the
    /// block's own, so its values are copied out first.
    tags: std.ArrayList(Tag) = .empty,
    points: std.ArrayList(Vec) = .empty,
    chars: std.ArrayList(Char) = .empty,
    faces: std.ArrayList(Face) = .empty,
    step: f64 = std.math.degreesToRadians(5),
    work: usize = 0,
    paper: bool = false,
    /// Draw points, once it's clear there's nothing else.
    dots: bool = false,
    /// Draw the outline of filled areas too.
    outline: bool = false,
    filled: bool = false,
    skipped: bool = false,

    fn index(d: *Drawing, bytes: []const u8) Error!void {
        var c: Cursor = .init(bytes);
        var section: enum { none, tables, blocks, other } = .none;
        var inside: enum { none, layer, block } = .none;
        var name: []const u8 = "";
        var layer: Layer = .{};
        var true_color = false;
        var block: Block = undefined;
        var sections: usize = 0;
        while (true) {
            const before = c;
            const t = try c.next() orelse break;
            if (t.code != 0) {
                switch (inside) {
                    .none => {},
                    .layer => switch (t.code) {
                        2 => name = t.name(),
                        70 => layer.frozen = try t.int() & 1 != 0,
                        62 => {
                            const aci = try t.int();
                            layer.off = aci < 0;
                            if (!true_color) layer.color = indexed(@intCast(@abs(aci)));
                        },
                        420 => {
                            layer.color = trueColor(try t.int());
                            true_color = true;
                        },
                        else => {},
                    },
                    .block => switch (t.code) {
                        2 => name = t.name(),
                        10, 20, 30 => block.base[@intCast(@divTrunc(t.code, 10) - 1)] = try t.real(),
                        else => {},
                    },
                }
                continue;
            }
            switch (inside) {
                .none => {},
                .layer => try d.layers.put(d.arena, name, layer),
                .block => {
                    block.start = before;
                    try d.blocks.put(d.arena, name, block);
                },
            }
            inside = .none;
            const kind = t.name();
            if (std.mem.eql(u8, kind, "SECTION")) {
                sections += 1;
                const s = (try c.next() orelse break).name();
                section = if (std.mem.eql(u8, s, "TABLES")) .tables else if (std.mem.eql(u8, s, "BLOCKS")) .blocks else .other;
                if (std.mem.eql(u8, s, "ENTITIES") and d.entities == null) d.entities = c;
            } else if (section == .tables and std.mem.eql(u8, kind, "LAYER")) {
                inside = .layer;
                name = "";
                layer = .{};
                true_color = false;
            } else if (section == .blocks and std.mem.eql(u8, kind, "BLOCK")) {
                inside = .block;
                name = "";
                block = .{ .start = c };
            } else if (std.mem.eql(u8, kind, "EOF")) break;
        }
        if (sections == 0) return error.InvalidCad;
    }

    fn drawAll(d: *Drawing) Error!void {
        const start = d.entities orelse return error.InvalidCad;
        d.outline = false;
        const found = for ([_][2]bool{ .{ false, false }, .{ false, true }, .{ true, false }, .{ true, true } }) |pass| {
            d.paper, d.dots = pass;
            if (try d.draw(start)) break true;
            // The title block isn't a picture of a solid that can't be
            // drawn.
            if (d.skipped and d.dots) return error.UnsupportedCad;
        } else false;
        if (!found) return error.InvalidCad;
        // Without a single line the renderer outlines what it finds,
        // and that would show how a fill was cut into triangles.
        if (d.filled and d.mesh.lines.items.len == 0) {
            d.outline = true;
            _ = try d.draw(start);
        }
        // Of coplanar fills the renderer keeps the first it meets,
        // and in a drawing the last one is on top.
        std.mem.reverse(mesh.Triangle, d.mesh.triangles.items);
    }

    fn draw(d: *Drawing, start: Cursor) Error!bool {
        d.mesh.points.clearRetainingCapacity();
        d.mesh.triangles.clearRetainingCapacity();
        d.mesh.lines.clearRetainingCapacity();
        d.faces.clearRetainingCapacity();
        d.work = 0;
        d.filled = false;
        d.skipped = false;
        try d.walk(start, .{});
        try d.faceEdges();
        return d.mesh.lines.items.len + d.mesh.triangles.items.len > 0;
    }

    fn spend(d: *Drawing, n: usize) Error!void {
        d.work += n;
        if (d.work > max_work) return error.CadTooLarge;
    }

    /// Reads the entity at `c` into `tags` and returns its type.
    fn entity(d: *Drawing, c: *Cursor) Error!?[]const u8 {
        var kind: ?[]const u8 = null;
        d.tags.clearRetainingCapacity();
        var ignoring = false;
        while (true) {
            const before = c.*;
            const t = try c.next() orelse break;
            // A long string costs its length to step over.
            try d.spend(1 + t.text().len / 16);
            if (t.code == 0) {
                if (kind != null) {
                    c.* = before;
                    break;
                }
                kind = t.name();
            } else if (kind != null and !ignoring) {
                // An embedded object or another program's data follows,
                // reusing the entity's own codes for other things.
                ignoring = t.code == 101 or t.code >= 1000;
                if (!ignoring) try d.tags.append(d.arena, t);
            }
        }
        return kind;
    }

    fn find(d: *const Drawing, code: i32) ?Tag {
        for (d.tags.items) |t| if (t.code == code) return t;
        return null;
    }

    fn real(d: *const Drawing, code: i32, default: f64) Error!f64 {
        return if (d.find(code)) |t| t.real() else default;
    }

    fn int(d: *const Drawing, code: i32, default: i64) Error!i64 {
        return if (d.find(code)) |t| t.int() else default;
    }

    fn vec(d: *const Drawing, code: i32, default: Vec) Error!Vec {
        if (d.find(code) == null) return default;
        return .{ try d.real(code, 0), try d.real(code + 10, 0), try d.real(code + 20, 0) };
    }

    fn string(d: *const Drawing, code: i32) []const u8 {
        return if (d.find(code)) |t| t.name() else "";
    }

    /// Every point under `code`, in `points`.
    fn collect(d: *Drawing, code: i32) Error!void {
        const out = &d.points;
        out.clearRetainingCapacity();
        for (d.tags.items) |t| {
            if (t.code == code) {
                try out.append(d.arena, .{ try t.real(), 0, 0 });
            } else if (out.items.len > 0 and (t.code == code + 10 or t.code == code + 20)) {
                out.items[out.items.len - 1][if (t.code == code + 10) 1 else 2] = try t.real();
            }
        }
    }

    fn walk(d: *Drawing, start: Cursor, ctx: Context) Error!void {
        var c = start;
        while (try d.entity(&c)) |name| {
            if (std.mem.eql(u8, name, "ENDSEC") or std.mem.eql(u8, name, "ENDBLK") or std.mem.eql(u8, name, "EOF")) return;
            const kind = std.meta.stringToEnum(Kind, name) orelse {
                if (ctx.depth > 0 or (try d.int(67, 0) != 0) == d.paper) d.skipped = true;
                continue;
            };
            if (ctx.depth == 0 and (try d.int(67, 0) != 0) != d.paper) continue;
            if (try d.int(60, 0) != 0) continue;
            const layer_name = d.string(8);
            const layer = if (ctx.depth > 0 and (layer_name.len == 0 or std.mem.eql(u8, layer_name, "0")))
                ctx.layer
            else
                d.layers.get(layer_name) orelse Layer{};
            if (layer.frozen) continue;
            // An insert on a layer that's off still shows the parts of
            // its block that are on other layers.
            const holds_block = switch (kind) {
                .INSERT, .DIMENSION, .ARC_DIMENSION, .LARGE_RADIAL_DIMENSION, .ACAD_TABLE => true,
                else => false,
            };
            if (layer.off and !holds_block) continue;
            const color = try d.colorOf(ctx, layer);
            _ = d.scratch.reset(.retain_capacity);
            const world = ctx.frame;
            const flat = world.of(.extruded(try d.vec(210, .{ 0, 0, 1 })));
            switch (kind) {
                .LINE, .@"3DLINE" => {
                    const a = try d.vec(10, @splat(0));
                    try d.stroke(world, &.{ a, try d.vec(11, a) }, false, color);
                },
                .CIRCLE, .ARC => {
                    const from = if (kind == .ARC) try d.real(50, 0) else 0;
                    const sweep = if (kind == .ARC) sweepOf(from, try d.real(51, 360)) else 360;
                    d.points.clearRetainingCapacity();
                    const r = try d.real(40, 0);
                    try d.arc(try d.vec(10, @splat(0)), .{ r, 0, 0 }, .{ 0, r, 0 }, from, sweep);
                    try d.stroke(flat, d.points.items, false, color);
                },
                .ELLIPSE => {
                    const major = try d.vec(11, .{ 1, 0, 0 });
                    const normal = mesh.unit(try d.vec(210, .{ 0, 0, 1 }));
                    const from = std.math.radiansToDegrees(try d.real(41, 0));
                    const sweep = sweepOf(from, std.math.radiansToDegrees(try d.real(42, std.math.tau)));
                    d.points.clearRetainingCapacity();
                    const minor = mesh.mul(mesh.cross(normal, major), try d.real(40, 1));
                    try d.arc(try d.vec(10, @splat(0)), major, minor, from, sweep);
                    try d.stroke(world, d.points.items, false, color);
                },
                .LWPOLYLINE => {
                    var corners: std.ArrayList(Bulged) = .empty;
                    for (d.tags.items) |t| if (t.code == 10) {
                        try corners.append(d.scratch.allocator(), .{ .p = .{ try t.real(), 0 } });
                    } else if (corners.items.len > 0) {
                        const last = &corners.items[corners.items.len - 1];
                        if (t.code == 20) last.p[1] = try t.real();
                        if (t.code == 42) last.bulge = try t.real();
                    };
                    try d.bulged(flat.moved(.{ 0, 0, try d.real(38, 0) }), corners.items, try d.int(70, 0) & 1 != 0, color);
                },
                .POLYLINE => try d.polyline(&c, world, flat, color),
                .SPLINE, .HELIX => try d.spline(world, color),
                .LEADER => {
                    try d.collect(10);
                    if (try d.int(72, 0) == 1) try d.interpolate(null, null);
                    try d.stroke(world, d.points.items, false, color);
                },
                .MLINE => try d.multiline(world, color),
                .POINT => if (d.dots) {
                    const p = try d.vec(10, @splat(0));
                    try d.stroke(world, &.{ p, p }, false, color);
                },
                .SOLID, .TRACE => {
                    const third = try d.vec(12, @splat(0));
                    // The last two are swapped: the corners run in a Z.
                    const q = [4]Vec{ try d.vec(10, @splat(0)), try d.vec(11, @splat(0)), try d.vec(13, third), third };
                    var v: [4]u32 = undefined;
                    for (&v, q) |*i, p| i.* = try d.mesh.point(flat.at(p));
                    try d.mesh.triangle(.{ v[0], v[1], v[2] }, color);
                    if (!std.meta.eql(q[2], q[3])) try d.mesh.triangle(.{ v[0], v[2], v[3] }, color);
                    d.filled = true;
                    if (d.outline) try d.stroke(flat, &q, true, color);
                },
                .@"3DFACE" => {
                    const third = try d.vec(12, @splat(0));
                    var v: [4]u32 = undefined;
                    for (&v, [4]Vec{ try d.vec(10, @splat(0)), try d.vec(11, @splat(0)), third, try d.vec(13, third) }) |*i, p| {
                        i.* = try d.mesh.point(world.at(p));
                    }
                    try d.quad(v, ~try d.int(70, 0), color);
                },
                .MESH => try d.subdivision(world, color),
                .HATCH, .MPOLYGON => try d.hatch(flat, color),
                .TEXT, .ATTRIB, .ATTDEF => {
                    const flags = if (kind == .TEXT) 0 else try d.int(70, 0);
                    if (flags & 1 != 0) continue;
                    // In a block a definition stands for each insert's
                    // own text, unless it's constant.
                    if (kind == .ATTDEF and flags & 2 == 0 and ctx.depth > 0) continue;
                    const what = if (kind == .ATTDEF and flags & 2 == 0) d.find(2) else d.find(1);
                    const vertical = try d.int(if (kind == .TEXT) 73 else 74, 0);
                    if (what) |t| try d.text(flat, t.text(), vertical, color);
                },
                .MTEXT => try d.paragraph(world, flat, color),
                .INSERT => try d.insert(ctx, flat, color, layer),
                .DIMENSION, .ARC_DIMENSION, .LARGE_RADIAL_DIMENSION => {
                    // Its picture is a block already in place, moved
                    // only when the dimension was copied.
                    const by = Frame.extruded(try d.vec(210, .{ 0, 0, 1 })).at(try d.vec(12, @splat(0)));
                    try d.expand(d.string(2), .{
                        .frame = world.moved(by),
                        .color = color,
                        .layer = layer,
                        .depth = ctx.depth + 1,
                    });
                },
                .ACAD_TABLE => {
                    const across = try d.vec(11, .{ 1, 0, 0 });
                    try d.expand(d.string(2), .{
                        .frame = flat.moved(try d.vec(10, @splat(0)))
                            .turned(std.math.radiansToDegrees(std.math.atan2(across[1], across[0]))),
                        .color = color,
                        .layer = layer,
                        .depth = ctx.depth + 1,
                    });
                },
                .VIEWPORT, .VERTEX, .SEQEND => {},
            }
        }
    }

    fn colorOf(d: *const Drawing, ctx: Context, layer: Layer) Error!?Color {
        if (d.find(420)) |t| return trueColor(try t.int());
        const aci = @abs(try d.int(62, 256));
        return switch (aci) {
            0 => ctx.color,
            1...255 => indexed(aci),
            else => layer.color,
        };
    }

    fn insert(d: *Drawing, ctx: Context, flat: Frame, color: ?Color, layer: Layer) Error!void {
        const name = d.string(2);
        const scale: Vec = .{ try d.real(41, 1), try d.real(42, 1), try d.real(43, 1) };
        const cols = @max(1, try d.int(70, 1));
        const rows = @max(1, try d.int(71, 1));
        const pitch: P2 = .{ try d.real(44, 0), try d.real(45, 0) };
        const placed = flat.moved(try d.vec(10, @splat(0))).turned(try d.real(50, 0));
        var row: i64 = 0;
        while (row < rows) : (row += 1) {
            var col: i64 = 0;
            while (col < cols) : (col += 1) {
                const at: Vec = .{ @as(f64, @floatFromInt(col)) * pitch[0], @as(f64, @floatFromInt(row)) * pitch[1], 0 };
                try d.expand(name, .{
                    .frame = placed.moved(at).scaled(scale),
                    .color = color,
                    .layer = layer,
                    .depth = ctx.depth + 1,
                });
            }
        }
    }

    /// Draws a block with its base point at the context's origin.
    fn expand(d: *Drawing, name: []const u8, ctx: Context) Error!void {
        try d.spend(32);
        const block = d.blocks.getPtr(name) orelse {
            d.skipped = true;
            return;
        };
        // A block can't contain itself, whatever the file says.
        if (block.open) return;
        if (ctx.depth > max_depth) return error.CadTooLarge;
        block.open = true;
        defer block.open = false;
        var inner = ctx;
        inner.frame = ctx.frame.moved(mesh.mul(block.base, -1));
        try d.walk(block.start, inner);
    }

    fn stroke(d: *Drawing, frame: Frame, points: []const Vec, closed: bool, color: ?Color) Error!void {
        if (points.len < 2) return;
        const first = try d.mesh.point(frame.at(points[0]));
        var last = first;
        for (points[1..]) |p| {
            const to = try d.mesh.point(frame.at(p));
            try d.mesh.line(.{ last, to }, color);
            last = to;
        }
        if (closed and points.len > 2) try d.mesh.line(.{ last, first }, color);
    }

    /// Appends the points of an elliptical arc to `points`, ends
    /// included.
    fn arc(d: *Drawing, center: Vec, x: Vec, y: Vec, from: f64, sweep: f64) Error!void {
        const start = std.math.degreesToRadians(@rem(from, 360));
        const turn = std.math.degreesToRadians(sweep);
        const n = d.pieces(turn);
        for (0..n + 1) |i| {
            const a = start + turn * ratio(i, n);
            try d.place(mesh.add(center, mesh.add(mesh.mul(x, @cos(a)), mesh.mul(y, @sin(a)))));
        }
    }

    /// Adds to `points`, which can outgrow the file it came from.
    fn place(d: *Drawing, p: Vec) Error!void {
        if (d.points.items.len >= mesh.max_points) return error.CadTooLarge;
        try d.points.append(d.arena, p);
    }

    fn pieces(d: *const Drawing, turn: f64) usize {
        const n = @ceil(@abs(turn) / d.step - 1e-6);
        return if (n >= 1) @intFromFloat(@min(n, 1000)) else 1;
    }

    /// Polyline corners to `points`, each bulge an arc whose quarter
    /// angle has it for a tangent.
    fn round(d: *Drawing, corners: []const Bulged, closed: bool) Error!void {
        d.points.clearRetainingCapacity();
        for (corners, 0..) |from, i| {
            try d.place(.{ from.p[0], from.p[1], 0 });
            if (i + 1 == corners.len and !closed) break;
            const to = corners[(i + 1) % corners.len].p;
            const turn = 4 * std.math.atan(from.bulge);
            const n = d.pieces(turn);
            if (n < 2) continue;
            const chord: P2 = .{ to[0] - from.p[0], to[1] - from.p[1] };
            const k = (1 - from.bulge * from.bulge) / (4 * from.bulge);
            const center: P2 = .{ (from.p[0] + to[0]) / 2 - chord[1] * k, (from.p[1] + to[1]) / 2 + chord[0] * k };
            const r: P2 = .{ from.p[0] - center[0], from.p[1] - center[1] };
            for (1..n) |j| {
                const a = turn * ratio(j, n);
                try d.place(.{
                    center[0] + r[0] * @cos(a) - r[1] * @sin(a),
                    center[1] + r[0] * @sin(a) + r[1] * @cos(a),
                    0,
                });
            }
        }
    }

    fn bulged(d: *Drawing, frame: Frame, corners: []const Bulged, closed: bool, color: ?Color) Error!void {
        try d.round(corners, closed);
        try d.stroke(frame, d.points.items, closed, color);
    }

    /// The old polyline, whose vertices are entities of their own and
    /// which is also how a mesh was stored.
    fn polyline(d: *Drawing, c: *Cursor, world: Frame, flat: Frame, color: ?Color) Error!void {
        const flags = try d.int(70, 0);
        const height = try d.real(30, 0);
        var m = try d.int(71, 0);
        var n = try d.int(72, 0);
        const smooth = flags & 4 != 0;
        if (flags & 16 != 0 and smooth) {
            m = try d.int(73, m);
            n = try d.int(74, n);
        }
        const scratch = d.scratch.allocator();
        var corners: std.ArrayList(Bulged) = .empty;
        var spots: std.ArrayList(Vec) = .empty;
        var records: std.ArrayList([4]i64) = .empty;
        while (true) {
            const before = c.*;
            const name = try d.entity(c) orelse break;
            if (std.mem.eql(u8, name, "SEQEND")) break;
            if (!std.mem.eql(u8, name, "VERTEX")) {
                c.* = before;
                break;
            }
            const kind = try d.int(70, 0);
            if (flags & 64 != 0 and kind & 192 == 128) {
                try records.append(scratch, .{ try d.int(71, 0), try d.int(72, 0), try d.int(73, 0), try d.int(74, 0) });
                continue;
            }
            // The frame a smoothed curve was fitted to isn't drawn.
            if (smooth and kind & 16 != 0) continue;
            const p = try d.vec(10, @splat(0));
            try spots.append(scratch, p);
            try corners.append(scratch, .{ .p = .{ p[0], p[1] }, .bulge = try d.real(42, 0) });
        }
        const closed = flags & 1 != 0;
        if (flags & (16 | 64) == 0) {
            if (flags & 8 != 0) return d.stroke(world, spots.items, closed, color);
            return d.bulged(flat.moved(.{ 0, 0, height }), corners.items, closed, color);
        }

        const base: u32 = @intCast(d.mesh.points.items.len);
        for (spots.items) |p| _ = try d.mesh.point(world.at(p));
        const count: i64 = @intCast(spots.items.len);
        if (flags & 64 != 0) {
            for (records.items) |r| {
                var v: [4]u32 = undefined;
                var shown: i64 = 0;
                var len: usize = 0;
                for (r) |i| {
                    if (i == 0) break;
                    if (@abs(i) > count) return error.InvalidCad;
                    v[len] = base + @as(u32, @intCast(@abs(i) - 1));
                    if (i > 0) shown |= @as(i64, 1) << @intCast(len);
                    len += 1;
                }
                switch (len) {
                    0, 1 => {},
                    2 => try d.mesh.line(.{ v[0], v[1] }, color),
                    3 => try d.quad(.{ v[0], v[1], v[2], v[2] }, (shown & 3) | (shown & 4) << 1, color),
                    else => try d.quad(v, shown, color),
                }
            }
            return;
        }
        if (m < 2 or n < 2 or m > count or n > count or m * n > count) return error.InvalidCad;
        const across = if (closed) m else m - 1;
        const down = if (flags & 32 != 0) n else n - 1;
        for (0..@intCast(across)) |i| for (0..@intCast(down)) |j| {
            var v: [4]u32 = undefined;
            for (&v, [_][2]usize{ .{ i, j }, .{ i + 1, j }, .{ i + 1, j + 1 }, .{ i, j + 1 } }) |*at, ij| {
                at.* = base + @as(u32, @intCast(ij[0] % @as(usize, @intCast(m)) * @as(usize, @intCast(n)) + ij[1] % @as(usize, @intCast(n))));
            }
            try d.quad(v, 15, color);
        };
    }

    /// Two triangles, with bit i of `shown` for the side after corner
    /// i. A repeated last corner makes it one.
    fn quad(d: *Drawing, v: [4]u32, shown: i64, color: ?Color) Error!void {
        const bits: u4 = @truncate(@as(u64, @bitCast(shown)));
        const p = d.mesh.points.items;
        if (v[2] == v[3] or std.meta.eql(p[v[2]], p[v[3]])) {
            return d.face(.{ v[0], v[1], v[2] }, @truncate((bits & 3) | (bits >> 3) << 2), color);
        }
        try d.face(.{ v[0], v[1], v[2] }, @truncate(bits & 3), color);
        try d.face(.{ v[0], v[2], v[3] }, @truncate(bits >> 2 << 1), color);
    }

    fn face(d: *Drawing, v: [3]u32, shown: u3, color: ?Color) Error!void {
        try d.mesh.triangle(v, color);
        try d.faces.append(d.arena, .{ .v = v, .shown = shown });
    }

    /// Edges of surfaces, only where one bends or ends: a line around
    /// every facet of a fine mesh would leave nothing else to see.
    fn faceEdges(d: *Drawing) Error!void {
        if (d.faces.items.len == 0) return;
        const p = d.mesh.points.items;
        var lo: Vec = @splat(std.math.inf(f64));
        var hi: Vec = @splat(-std.math.inf(f64));
        for (d.faces.items) |f| for (f.v) |i| for (0..3) |k| {
            lo[k] = @min(lo[k], p[i][k]);
            hi[k] = @max(hi[k], p[i][k]);
        };
        const extent = mesh.sub(hi, lo);
        const grain = @max(extent[0], @max(extent[1], extent[2])) * 1e-7;
        if (!(grain > 0)) return;
        _ = d.scratch.reset(.retain_capacity);
        const scratch = d.scratch.allocator();
        const Edge = struct { normal: Vec, faces: u32 = 1, sharp: bool = false, shown: bool };
        var welded: std.AutoHashMapUnmanaged([3]i64, u32) = .empty;
        var edges: std.AutoArrayHashMapUnmanaged([2]u32, Edge) = .empty;
        for (d.faces.items) |f| {
            var v: [3]u32 = undefined;
            for (&v, f.v) |*to, i| {
                const at = mesh.sub(p[i], lo);
                var key: [3]i64 = undefined;
                for (&key, at) |*k, x| k.* = @intFromFloat(std.math.clamp(@round(x / grain), 0, 1e8));
                to.* = (try welded.getOrPutValue(scratch, key, i)).value_ptr.*;
            }
            const normal = mesh.unit(mesh.cross(mesh.sub(p[v[1]], p[v[0]]), mesh.sub(p[v[2]], p[v[0]])));
            if (mesh.dot(normal, normal) == 0) continue;
            for (0..3) |k| {
                const a = v[k];
                const b = v[(k + 1) % 3];
                if (a == b) continue;
                const shown = f.shown >> @intCast(k) & 1 != 0;
                const got = try edges.getOrPut(scratch, .{ @min(a, b), @max(a, b) });
                const e = got.value_ptr;
                if (!got.found_existing) {
                    e.* = .{ .normal = normal, .shown = shown };
                    continue;
                }
                e.faces += 1;
                e.shown = e.shown or shown;
                if (@abs(mesh.dot(e.normal, normal)) < crease) e.sharp = true;
            }
        }
        for (edges.keys(), edges.values()) |v, e| {
            if (e.shown and (e.faces == 1 or e.sharp)) try d.mesh.line(v, null);
        }
    }

    /// A MESH before any smoothing.
    fn subdivision(d: *Drawing, world: Frame, color: ?Color) Error!void {
        const base: u32 = @intCast(d.mesh.points.items.len);
        var part: i32 = 0;
        var left: i64 = 0;
        var corners: std.ArrayList(u32) = .empty;
        try d.collect(10);
        // Only the points of the vertex list have codes 10 to 30.
        for (d.points.items) |p| _ = try d.mesh.point(world.at(p));
        for (d.tags.items) |t| {
            if (t.code >= 92 and t.code <= 95) part = t.code;
            if (part != 93 or t.code != 90) continue;
            const i = try t.int();
            if (left == 0) {
                if (i < 3 or i > d.tags.items.len) return error.InvalidCad;
                left = i;
                corners.clearRetainingCapacity();
                continue;
            }
            if (i < 0 or i >= d.points.items.len) return error.InvalidCad;
            try corners.append(d.scratch.allocator(), base + @as(u32, @intCast(i)));
            left -= 1;
            if (left == 0) try d.polygon(corners.items, color);
        }
    }

    /// A face with any number of corners, cut into triangles. Clips
    /// ears where a fan would cross a notch.
    fn polygon(d: *Drawing, corners: []const u32, color: ?Color) Error!void {
        const p = d.mesh.points.items;
        const n = corners.len;
        var normal: Vec = @splat(0);
        for (1..n - 1) |i| normal = mesh.add(normal, mesh.cross(
            mesh.sub(p[corners[i]], p[corners[0]]),
            mesh.sub(p[corners[i + 1]], p[corners[0]]),
        ));
        const turns = struct {
            fn left(q: []const Vec, up: Vec, a: u32, b: u32, c: u32) f64 {
                return mesh.dot(up, mesh.cross(mesh.sub(q[b], q[a]), mesh.sub(q[c], q[b])));
            }
        }.left;
        var ring: std.ArrayList(u32) = .empty;
        try ring.ensureTotalCapacity(d.scratch.allocator(), n);
        for (0..n) |i| ring.appendAssumeCapacity(@intCast(i));
        const convex = for (0..n) |i| {
            if (turns(p, normal, corners[i], corners[(i + 1) % n], corners[(i + 2) % n]) < 0) break false;
        } else true;
        while (ring.items.len > 2) {
            const r = ring.items;
            const ear: usize = if (convex or r.len == 3) 1 else for (0..r.len) |i| {
                const a = corners[r[(i + r.len - 1) % r.len]];
                const b = corners[r[i]];
                const c = corners[r[(i + 1) % r.len]];
                try d.spend(r.len);
                if (turns(p, normal, a, b, c) <= 0) continue;
                const clear = for (r) |j| {
                    const q = corners[j];
                    if (q == a or q == b or q == c) continue;
                    if (turns(p, normal, a, b, q) >= 0 and turns(p, normal, b, c, q) >= 0 and turns(p, normal, c, a, q) >= 0) break false;
                } else true;
                if (clear) break i;
            } else 1;
            const v = [3]u32{ r[(ear + r.len - 1) % r.len], r[ear], r[(ear + 1) % r.len] };
            var shown: u3 = 0;
            for (0..3) |k| {
                if ((v[k] + 1) % n == v[(k + 1) % 3]) shown |= @as(u3, 1) << @intCast(k);
            }
            try d.face(.{ corners[v[0]], corners[v[1]], corners[v[2]] }, shown, color);
            _ = ring.orderedRemove(ear);
        }
    }

    fn spline(d: *Drawing, world: Frame, color: ?Color) Error!void {
        // A helix goes on to describe its axis with the same codes.
        for (d.tags.items, 0..) |t, i| if (t.code == 100 and std.mem.eql(u8, t.name(), "AcDbHelix")) {
            d.tags.shrinkRetainingCapacity(i);
            break;
        };
        const scratch = d.scratch.allocator();
        const flags = try d.int(70, 0);
        try d.collect(10);
        if (d.points.items.len >= 2) {
            var knots: std.ArrayList(f64) = .empty;
            var weights: std.ArrayList(f64) = .empty;
            for (d.tags.items) |t| {
                if (t.code == 40) try knots.append(scratch, try t.real());
                if (t.code == 41) try weights.append(scratch, try t.real());
            }
            try d.curve(try scratch.dupe(Vec, d.points.items), weights.items, knots.items, try d.int(71, 3));
        } else {
            try d.collect(11);
            const p = d.points.items;
            if (flags & 1 != 0 and p.len > 2 and !std.meta.eql(p[0], p[p.len - 1])) try d.points.append(d.arena, p[0]);
            const start = if (d.find(12) != null) try d.vec(12, @splat(0)) else null;
            const end = if (d.find(13) != null) try d.vec(13, @splat(0)) else null;
            try d.interpolate(start, end);
        }
        try d.stroke(world, d.points.items, false, color);
    }

    /// Replaces `points` with the curve AutoCAD draws through them: a
    /// cubic spline over chord length, straightening out at an end
    /// that has no tangent.
    fn interpolate(d: *Drawing, start: ?Vec, end: ?Vec) Error!void {
        const scratch = d.scratch.allocator();
        var fit: std.ArrayList(Vec) = .empty;
        for (d.points.items) |p| {
            if (fit.items.len > 0 and length(mesh.sub(p, fit.items[fit.items.len - 1])) <= 0) continue;
            try fit.append(scratch, p);
        }
        const p = fit.items;
        const n = p.len;
        if (n < 2 or (n == 2 and start == null and end == null)) return;
        const h = try scratch.alloc(f64, n - 1);
        for (h, 0..) |*x, i| x.* = length(mesh.sub(p[i + 1], p[i]));
        const slope = struct {
            fn of(q: []const Vec, w: []const f64, i: usize) Vec {
                return mesh.mul(mesh.sub(q[i + 1], q[i]), 1 / w[i]);
            }
        }.of;
        // Tangents, from the usual tridiagonal system.
        const above = try scratch.alloc(f64, n);
        const t = try scratch.alloc(Vec, n);
        for (0..n) |i| {
            var low: f64 = 0;
            var mid: f64 = 1;
            above[i] = 0;
            if (i == 0) {
                if (start) |s| t[0] = mesh.unit(s) else {
                    mid = 2;
                    above[0] = 1;
                    t[0] = mesh.mul(slope(p, h, 0), 3);
                }
            } else if (i == n - 1) {
                if (end) |e| t[i] = mesh.unit(e) else {
                    low = 1;
                    mid = 2;
                    t[i] = mesh.mul(slope(p, h, n - 2), 3);
                }
            } else {
                low = h[i];
                mid = 2 * (h[i - 1] + h[i]);
                above[i] = h[i - 1];
                t[i] = mesh.add(mesh.mul(slope(p, h, i - 1), 3 * h[i]), mesh.mul(slope(p, h, i), 3 * h[i - 1]));
            }
            if (i > 0) {
                mid -= low * above[i - 1];
                t[i] = mesh.sub(t[i], mesh.mul(t[i - 1], low));
            }
            above[i] /= mid;
            t[i] = mesh.mul(t[i], 1 / mid);
        }
        var i = n - 1;
        while (i > 0) {
            i -= 1;
            t[i] = mesh.sub(t[i], mesh.mul(t[i + 1], above[i]));
        }
        // The same curve as Bezier pieces, in one knot vector.
        const control = try scratch.alloc(Vec, 3 * (n - 1) + 1);
        const knots = try scratch.alloc(f64, control.len + 4);
        control[0] = p[0];
        for (h, 0..) |w, k| {
            control[3 * k + 1] = mesh.add(p[k], mesh.mul(t[k], w / 3));
            control[3 * k + 2] = mesh.sub(p[k + 1], mesh.mul(t[k + 1], w / 3));
            control[3 * k + 3] = p[k + 1];
        }
        for (knots, 0..) |*k, j| k.* = @floatFromInt(std.math.clamp((j + 2) / 3, 1, n) - 1);
        try d.curve(control, &.{}, knots, 3);
    }

    /// A B-spline as points in `points`, which it replaces.
    fn curve(d: *Drawing, control: []const Vec, weights: []const f64, given: []const f64, wanted: i64) Error!void {
        d.points.clearRetainingCapacity();
        const n = control.len;
        if (n < 2) return;
        if (wanted < 1 or wanted > max_degree) return error.InvalidCad;
        const degree: usize = @min(@as(usize, @intCast(wanted)), n - 1);
        var knots = given;
        const usable = knots.len == n + degree + 1 and std.sort.isSorted(f64, knots, {}, std.sort.asc(f64)) and
            knots[degree] < knots[n];
        if (!usable) {
            const even = try d.scratch.allocator().alloc(f64, n + degree + 1);
            for (even, 0..) |*k, i| k.* = @floatFromInt(std.math.clamp(i, degree, n) - degree);
            knots = even;
        }
        var s: Spline = .{ .control = control, .weights = if (weights.len == n) weights else &.{}, .knots = knots, .degree = degree };
        for (degree..n) |span| {
            const from = knots[span];
            const to = knots[span + 1];
            if (!(from < to)) continue;
            s.span = span;
            try d.spend(degree * degree);
            var at = from;
            var p = s.eval(from);
            if (d.points.items.len == 0) try d.points.append(d.arena, p);
            for (1..degree + 1) |i| {
                const next = if (i == degree) to else from + (to - from) * ratio(i, degree);
                const q = s.eval(next);
                try d.bisect(&s, at, p, next, q, if (degree == 1) 0 else 6);
                at = next;
                p = q;
            }
        }
    }

    /// Appends the curve from `a`, which is there already, through
    /// `b`, halving it until it hardly turns.
    fn bisect(d: *Drawing, s: *const Spline, ta: f64, a: Vec, tb: f64, b: Vec, depth: usize) Error!void {
        if (depth > 0) {
            const middle = (ta + tb) / 2;
            const m = s.eval(middle);
            const before = mesh.unit(mesh.sub(m, a));
            const after = mesh.unit(mesh.sub(b, m));
            // Half the turn shows between the two chords.
            if (mesh.dot(before, after) < @cos(d.step / 2)) {
                try d.bisect(s, ta, a, middle, m, depth - 1);
                return d.bisect(s, middle, m, tb, b, depth - 1);
            }
        }
        try d.place(b);
    }

    fn multiline(d: *Drawing, world: Frame, color: ?Color) Error!void {
        const scratch = d.scratch.allocator();
        const closed = try d.int(71, 0) & 2 != 0;
        var spots: std.ArrayList(Vec) = .empty;
        var vertex: Vec = @splat(0);
        var miter: Vec = @splat(0);
        var vertices: usize = 0;
        var offset = false;
        for (d.tags.items) |t| switch (t.code) {
            11 => {
                vertex = .{ try t.real(), 0, 0 };
                vertices += 1;
            },
            21, 31 => vertex[@intCast(@divTrunc(t.code, 10) - 1)] = try t.real(),
            13 => miter = .{ try t.real(), 0, 0 },
            23, 33 => miter[@intCast(@divTrunc(t.code, 10) - 1)] = try t.real(),
            74 => offset = true,
            41 => if (offset and vertices > 0) {
                // Only the first of an element's numbers moves it; the
                // rest are where it's broken.
                try spots.append(scratch, mesh.add(vertex, mesh.mul(miter, try t.real())));
                offset = false;
            },
            else => {},
        };
        if (vertices == 0) return;
        const elements = spots.items.len / vertices;
        if (elements * vertices != spots.items.len) return error.InvalidCad;
        for (0..elements) |e| {
            d.points.clearRetainingCapacity();
            for (0..vertices) |v| try d.points.append(d.arena, spots.items[v * elements + e]);
            try d.stroke(world, d.points.items, closed, color);
        }
    }

    fn hatch(d: *Drawing, flat: Frame, color: ?Color) Error!void {
        const scratch = d.scratch.allocator();
        const tags = d.tags.items;
        const solid = try d.int(70, 0) != 0;
        const style = try d.int(75, 0);
        var i: usize = 0;
        while (i < tags.len and tags[i].code != 91) i += 1;
        var height: f64 = 0;
        for (tags[0..i]) |t| if (t.code == 30) {
            height = try t.real();
        };
        const frame = flat.moved(.{ 0, 0, height });

        const Loop = struct { flags: i64, points: []const Vec };
        var loops: std.ArrayList(Loop) = .empty;
        while (i < tags.len and !endsLoops(tags[i].code)) {
            if (tags[i].code != 92) {
                i += 1;
                continue;
            }
            const flags = try tags[i].int();
            i += 1;
            var path: std.ArrayList(Vec) = .empty;
            if (flags & 2 != 0) {
                while (i < tags.len and tags[i].code != 93 and !endsEdge(tags[i].code, false)) i += 1;
                var corners: std.ArrayList(Bulged) = .empty;
                while (i < tags.len and !endsEdge(tags[i].code, true)) : (i += 1) {
                    if (tags[i].code == 10) {
                        try corners.append(scratch, .{ .p = .{ try tags[i].real(), 0 } });
                    } else if (corners.items.len > 0) {
                        const last = &corners.items[corners.items.len - 1];
                        if (tags[i].code == 20) last.p[1] = try tags[i].real();
                        if (tags[i].code == 42) last.bulge = try tags[i].real();
                    }
                }
                try d.round(corners.items, true);
                try path.appendSlice(scratch, d.points.items);
            } else while (i < tags.len and tags[i].code != 92 and !endsLoops(tags[i].code)) {
                if (tags[i].code != 72) {
                    i += 1;
                    continue;
                }
                const start = i + 1;
                i = start;
                while (i < tags.len and !endsEdge(tags[i].code, true)) i += 1;
                try d.hatchEdge(try tags[start - 1].int(), tags[start..i]);
                try join(scratch, &path, d.points.items);
            }
            try d.spend(8 * path.items.len);
            if (path.items.len > 1) try loops.append(scratch, .{ .flags = flags, .points = path.items });
        }

        // Styles that ignore what's inside keep only loops marked as
        // external or outermost.
        const keep: i64 = if (style == 2) 1 else if (style == 1) 17 else 0;
        const marked = for (loops.items) |l| {
            if (l.flags & keep != 0) break true;
        } else false;
        var sides: std.ArrayList([2]P2) = .empty;
        for (loops.items) |l| {
            if (marked and l.flags & keep == 0) continue;
            for (l.points, 0..) |a, k| {
                const b = l.points[(k + 1) % l.points.len];
                try sides.append(scratch, .{ .{ a[0], a[1] }, .{ b[0], b[1] } });
            }
            if (!solid or d.outline) try d.stroke(frame, l.points, true, color);
        }
        for (sides.items) |s| for (s) |p| for (p) |x| if (!(@abs(x) <= 1e15)) return error.InvalidCad;
        if (solid) return d.fill(frame, sides.items, color);
        try d.pattern(frame, sides.items, tags[@min(i, tags.len)..], color);
    }

    /// One edge of a hatch boundary, to `points`.
    fn hatchEdge(d: *Drawing, kind: i64, tags: []const Tag) Error!void {
        var a: Vec = @splat(0);
        var b: Vec = @splat(0);
        var size: f64 = 1;
        var angles: P2 = .{ 0, 360 };
        var reverse = false;
        const scratch = d.scratch.allocator();
        var control: std.ArrayList(Vec) = .empty;
        var knots: std.ArrayList(f64) = .empty;
        var weights: std.ArrayList(f64) = .empty;
        var fit: std.ArrayList(Vec) = .empty;
        var degree: i64 = 3;
        for (tags) |t| switch (t.code) {
            10 => {
                a[0] = try t.real();
                if (kind == 4) try control.append(scratch, .{ a[0], 0, 0 });
            },
            20 => {
                a[1] = try t.real();
                if (control.items.len > 0) control.items[control.items.len - 1][1] = a[1];
            },
            11 => {
                b[0] = try t.real();
                if (kind == 4) try fit.append(scratch, .{ b[0], 0, 0 });
            },
            21 => {
                b[1] = try t.real();
                if (fit.items.len > 0) fit.items[fit.items.len - 1][1] = b[1];
            },
            40 => {
                size = try t.real();
                if (kind == 4) try knots.append(scratch, size);
            },
            42 => try weights.append(scratch, try t.real()),
            50 => angles[0] = try t.real(),
            51 => angles[1] = try t.real(),
            73 => reverse = try t.int() == 0,
            94 => degree = try t.int(),
            else => {},
        };
        d.points.clearRetainingCapacity();
        switch (kind) {
            1 => try d.points.appendSlice(d.arena, &.{ a, b }),
            2, 3 => {
                const x: Vec = if (kind == 2) .{ size, 0, 0 } else b;
                var y: Vec = if (kind == 2) .{ 0, size, 0 } else .{ -b[1] * size, b[0] * size, 0 };
                // Clockwise edges measure their angles that way round.
                if (reverse) y = mesh.mul(y, -1);
                const sweep = sweepOf(angles[0], angles[1]);
                if (kind == 2 or sweep >= 360) return d.arc(a, x, y, angles[0], sweep);
                // These are angles as seen, not the ellipse's own.
                const from = param(angles[0], size);
                return d.arc(a, x, y, from, sweepOf(from, param(angles[1], size)));
            },
            4 => if (control.items.len >= 2) {
                try d.curve(control.items, weights.items, knots.items, degree);
            } else {
                try d.points.appendSlice(d.arena, fit.items);
                try d.interpolate(null, null);
            },
            else => {},
        }
    }

    /// Fills what an odd number of loops surround. A line sweeps
    /// upwards over the sides and each gap it finds between a pair
    /// becomes one trapezoid for as long as the pair stays adjacent.
    /// Loops may cross each other or themselves.
    fn fill(d: *Drawing, frame: Frame, given: []const [2]P2, color: ?Color) Error!void {
        const scratch = d.scratch.allocator();
        d.filled = true;
        var sides: std.ArrayList([2]P2) = .empty;
        var levels: std.ArrayList(f64) = .empty;
        for (given) |s| {
            if (s[0][1] == s[1][1]) continue;
            try sides.append(scratch, if (s[0][1] < s[1][1]) s else .{ s[1], s[0] });
            try levels.appendSlice(scratch, &.{ s[0][1], s[1][1] });
        }
        if (sides.items.len < 2) return;
        std.mem.sort(f64, levels.items, {}, std.sort.asc(f64));
        std.mem.sort([2]P2, sides.items, {}, struct {
            fn lower(_: void, a: [2]P2, b: [2]P2) bool {
                return a[0][1] < b[0][1];
            }
        }.lower);

        var sweep: Sweep = .{ .drawing = d, .frame = frame, .color = color, .sides = sides.items };
        sweep.open = try scratch.alloc(Sweep.Open, sides.items.len);
        @memset(sweep.open, .{});
        const active = &sweep.active;
        try active.ensureTotalCapacity(scratch, sides.items.len);
        var waiting: usize = 0;
        for (levels.items[0 .. levels.items.len - 1], levels.items[1..]) |from, to| {
            if (!(from < to)) continue;
            var kept: usize = 0;
            for (active.items) |s| if (sides.items[s][1][1] > from) {
                active.items[kept] = s;
                kept += 1;
            };
            active.shrinkRetainingCapacity(kept);
            while (waiting < sides.items.len and sides.items[waiting][0][1] <= from) : (waiting += 1) {
                active.appendAssumeCapacity(@intCast(waiting));
            }
            try d.spend(4 * active.items.len + 1);
            std.mem.sort(u32, active.items, Sweep.Order{ .sides = sides.items, .from = from, .to = to }, Sweep.Order.before);
            // Neighbours that swap places before the next level cross,
            // and the first crossing is always between neighbours.
            // Each swap leaves one fewer out of order, so this ends.
            var y = from;
            while (true) {
                var cross = to;
                var at: ?usize = null;
                for (0..active.items.len -| 1) |i| {
                    const l = sides.items[active.items[i]];
                    const r = sides.items[active.items[i + 1]];
                    const past = xAt(l, to) - xAt(r, to);
                    if (!(past > 0)) continue;
                    const room = @max(0, xAt(r, y) - xAt(l, y));
                    const when = @min(to, y + (to - y) * (room / (room + past)));
                    if (at == null or when < cross) {
                        cross = when;
                        at = i;
                    }
                }
                if (cross > y) try sweep.advance(y);
                y = cross;
                const i = at orelse break;
                std.mem.swap(u32, &active.items[i], &active.items[i + 1]);
                try d.spend(active.items.len);
            }
        }
        active.clearRetainingCapacity();
        try sweep.advance(levels.items[levels.items.len - 1]);
    }

    /// The lines of a hatch pattern, clipped to its boundary.
    fn pattern(d: *Drawing, frame: Frame, sides: []const [2]P2, tags: []const Tag, color: ?Color) Error!void {
        const scratch = d.scratch.allocator();
        var i: usize = 0;
        while (i < tags.len and tags[i].code != 53) i += 1;
        while (i < tags.len and tags[i].code == 53) {
            const angle = std.math.degreesToRadians(@rem(try tags[i].real(), 360));
            var base: P2 = .{ 0, 0 };
            var offset: P2 = .{ 0, 0 };
            var dashes: std.ArrayList(f64) = .empty;
            i += 1;
            while (i < tags.len) : (i += 1) switch (tags[i].code) {
                43 => base[0] = try tags[i].real(),
                44 => base[1] = try tags[i].real(),
                45 => offset[0] = try tags[i].real(),
                46 => offset[1] = try tags[i].real(),
                49 => try dashes.append(scratch, try tags[i].real()),
                79 => {},
                else => break,
            };
            const along: P2 = .{ @cos(angle), @sin(angle) };
            const across: P2 = .{ -along[1], along[0] };
            const pitch = dot2(offset, across);
            const Hit = struct {
                line: f64,
                t: f64,
                fn before(_: void, a: @This(), b: @This()) bool {
                    return if (a.line != b.line) a.line < b.line else a.t < b.t;
                }
            };
            var hits: std.ArrayList(Hit) = .empty;
            try d.spend(sides.len);
            for (sides) |s| {
                const a = (dot2(s[0], across) - dot2(base, across)) / pitch;
                const b = (dot2(s[1], across) - dot2(base, across)) / pitch;
                const first = @ceil(@min(a, b));
                const end = @ceil(@max(a, b));
                // Too dense to tell apart, or a pitch of nothing.
                if (!(end - first <= max_pattern) or @abs(first) > 1e12) return;
                var line = first;
                while (line < end) : (line += 1) {
                    const t = (line - a) / (b - a);
                    try hits.append(scratch, .{ .line = line, .t = dot2(s[0], along) * (1 - t) + dot2(s[1], along) * t });
                }
                if (hits.items.len > 2 * max_pattern) return;
            }
            try d.spend(hits.items.len);
            std.mem.sort(Hit, hits.items, {}, Hit.before);
            var period: f64 = 0;
            for (dashes.items) |x| period += @abs(x);
            var total: f64 = 0;
            for (0..hits.items.len / 2) |k| total += hits.items[2 * k + 1].t - hits.items[2 * k].t;
            const broken = period > 0 and dashes.items.len <= 64 and total / period * @as(f64, @floatFromInt(dashes.items.len)) < max_pattern;
            for (0..hits.items.len / 2) |k| {
                const h = hits.items[2 * k ..][0..2];
                if (h[0].line != h[1].line) continue;
                const o: P2 = .{ base[0] + offset[0] * h[0].line, base[1] + offset[1] * h[0].line };
                const zero = dot2(o, along);
                const foot = mesh.sub(.{ o[0], o[1], 0 }, .{ along[0] * zero, along[1] * zero, 0 });
                const row: Frame = .{ .x = .{ along[0], along[1], 0 }, .o = foot };
                const line_frame = frame.of(row);
                if (!broken) {
                    try d.stroke(line_frame, &.{ .{ h[0].t, 0, 0 }, .{ h[1].t, 0, 0 } }, false, color);
                    continue;
                }
                const skipped = @floor((h[0].t - zero) / period);
                const periods: usize = @intFromFloat(std.math.clamp(@ceil((h[1].t - h[0].t) / period), 0, max_pattern));
                for (0..periods + 1) |j| {
                    var t = zero + (skipped + @as(f64, @floatFromInt(j))) * period;
                    for (dashes.items) |x| {
                        const a = @max(t, h[0].t);
                        const b = @min(t + @abs(x), h[1].t);
                        t += @abs(x);
                        if (x >= 0 and a <= b) try d.stroke(line_frame, &.{ .{ a, 0, 0 }, .{ b, 0, 0 } }, false, color);
                    }
                }
            }
        }
    }

    /// One line of text. `flat` is its coordinate system.
    fn text(d: *Drawing, flat: Frame, raw: []const u8, vertical: i64, color: ?Color) Error!void {
        d.chars.clearRetainingCapacity();
        try d.decode(raw, null);
        const height = try d.real(40, 0);
        var size: P2 = .{ height / font.cap * try d.real(41, 1), height / font.cap };
        const width = lineWidth(d.chars.items);
        if (width <= 0 or height <= 0) return;
        var at = try d.vec(10, @splat(0));
        var angle = try d.real(50, 0);
        const horizontal = try d.int(72, 0);
        const other = try d.vec(11, at);
        var shift: P2 = .{ 0, 0 };
        if ((horizontal == 3 or horizontal == 5) and vertical == 0) {
            const span = mesh.sub(other, at);
            const wanted = std.math.hypot(span[0], span[1]);
            if (wanted > 0) {
                angle = std.math.radiansToDegrees(std.math.atan2(span[1], span[0]));
                if (horizontal == 3) size[1] *= wanted / (width * size[0]);
                size[0] = wanted / width;
            }
        } else {
            if (horizontal != 0 or vertical != 0) at = other;
            shift[0] = switch (horizontal) {
                1, 4 => -width / 2,
                2 => -width,
                else => 0,
            };
            shift[1] = switch (vertical) {
                1 => font.descent,
                2 => -font.cap / 2.0,
                3 => -font.cap,
                else => if (horizontal == 4) -font.cap / 2.0 else 0,
            };
        }
        const flags = try d.int(71, 0);
        if (flags & 2 != 0) size[0] = -size[0];
        if (flags & 4 != 0) size[1] = -size[1];
        var frame = flat.moved(at).turned(angle).scaled(.{ size[0], size[1], 1 });
        const lean = @tan(std.math.degreesToRadians(std.math.clamp(@rem(try d.real(51, 0), 360), -85, 85)));
        frame.y = mesh.add(frame.y, mesh.mul(frame.x, lean * size[1] / size[0]));
        try d.glyphs(frame.moved(.{ shift[0], shift[1], 0 }), d.chars.items, color);
    }

    fn paragraph(d: *Drawing, world: Frame, flat: Frame, color: ?Color) Error!void {
        const height = try d.real(40, 0);
        if (height <= 0) return;
        const scratch = d.scratch.allocator();
        // Long text comes in pieces, all but the last under code 3.
        var whole: std.ArrayList(u8) = .empty;
        for (d.tags.items) |t| if (t.code == 3 or t.code == 1) try whole.appendSlice(scratch, t.text());
        d.chars.clearRetainingCapacity();
        try d.decode(whole.items, height);
        const chars = d.chars.items;
        const limit = try d.real(41, 0) / height * font.cap;

        const Line = struct { chars: []const Char, width: f64, tall: f64 };
        var lines: std.ArrayList(Line) = .empty;
        var start: usize = 0;
        while (start < chars.len) {
            var end = start;
            var after = start;
            var width: f64 = 0;
            var i = start;
            while (true) : (i += 1) {
                if (i == chars.len or chars[i].cp == '\n') {
                    end = i;
                    after = i + 1;
                    break;
                }
                if (chars[i].cp == ' ') {
                    end = i;
                    after = i + 1;
                }
                width += (font.glyph(chars[i].cp).width + font.gap) * chars[i].scale;
                if (limit > 0 and width - font.gap > limit and end > start and chars[i].cp != ' ') break;
            }
            var tall: f64 = 0;
            for (chars[start..end]) |c| tall = @max(tall, c.scale);
            try lines.append(scratch, .{ .chars = chars[start..end], .width = lineWidth(chars[start..end]), .tall = if (tall > 0) tall else 1 });
            start = after;
        }
        if (lines.items.len == 0) return;

        const spacing = 5.0 / 3.0 * font.cap * try d.real(44, 1);
        var total: f64 = lines.items[0].tall * font.cap;
        for (lines.items[1..]) |l| total += l.tall * spacing;
        const attach = std.math.clamp(try d.int(71, 1), 1, 9) - 1;
        const column = @mod(attach, 3);
        var frame = flat;
        // The point and direction are in the world, a rotation isn't.
        const across = mesh.unit(try d.vec(11, @splat(0)));
        const normal = mesh.unit(try d.vec(210, .{ 0, 0, 1 }));
        if (mesh.dot(across, across) > 0) {
            frame = world.of(.{ .x = across, .y = mesh.unit(mesh.cross(normal, across)), .z = normal });
        } else frame = flat.turned(try d.real(50, 0));
        frame.o = world.at(try d.vec(10, @splat(0)));
        frame = frame.scaled(.{ height / font.cap, height / font.cap, 1 });
        var y = switch (@divTrunc(attach, 3)) {
            0 => 0,
            1 => total / 2,
            else => total,
        } - lines.items[0].tall * font.cap;
        for (lines.items, 0..) |l, i| {
            if (i > 0) y -= l.tall * spacing;
            const x = -l.width * @as(f64, @floatFromInt(column)) / 2;
            try d.glyphs(frame.moved(.{ x, y, 0 }), l.chars, color);
        }
    }

    fn glyphs(d: *Drawing, frame: Frame, chars: []const Char, color: ?Color) Error!void {
        var pen: f64 = 0;
        for (chars) |c| {
            const g = font.glyph(c.cp);
            var strokes = std.mem.tokenizeScalar(u8, g.strokes, ' ');
            while (strokes.next()) |s| {
                var points: [32]Vec = undefined;
                const n = s.len / 2;
                for (points[0..n], 0..) |*p, i| p.* = .{
                    pen + @as(f64, @floatFromInt(s[2 * i] - '0')) * c.scale,
                    (@as(f64, @floatFromInt(s[2 * i + 1] - '0')) - font.baseline) * c.scale,
                    0,
                };
                try d.stroke(frame, points[0..n], false, color);
            }
            pen += (g.width + font.gap) * c.scale;
        }
    }

    /// Appends text to `chars` with its control codes worked out. A
    /// `height` means MTEXT, whose own codes are dropped except for
    /// line breaks and sizes relative to it.
    fn decode(d: *Drawing, s: []const u8, height: ?f64) Error!void {
        try d.spend(s.len);
        const utf8 = std.unicode.utf8ValidateSlice(s);
        var scale: f64 = 1;
        var outer: [16]f64 = undefined;
        var depth: usize = 0;
        var i: usize = 0;
        while (i < s.len) {
            const rest = s[i..];
            var cp: u21 = 0;
            var used: usize = 1;
            if (std.mem.startsWith(u8, rest, "%%") and rest.len > 2) {
                used = 3;
                switch (rest[2]) {
                    'c', 'C' => cp = 0x2300,
                    'd', 'D' => cp = 0xb0,
                    'p', 'P' => cp = 0xb1,
                    '%' => cp = '%',
                    // Underline, overline and strike-through.
                    'u', 'U', 'o', 'O', 'k', 'K' => {},
                    else => if (rest.len > 4 and std.fmt.parseInt(u8, rest[2..5], 10) catch null != null) {
                        cp = std.fmt.parseInt(u8, rest[2..5], 10) catch unreachable;
                        used = 5;
                    } else {
                        cp = '%';
                        used = 1;
                    },
                }
            } else if (rest[0] == '\\' and rest.len > 6 and rest[1] == 'U' and rest[2] == '+' and hex(rest[3..7]) != null) {
                cp = hex(rest[3..7]).?;
                used = 7;
            } else if (rest[0] == '\\' and rest.len > 7 and rest[1] == 'M' and rest[2] == '+') {
                cp = 0xfffd;
                used = 8;
            } else if (rest[0] == '^' and rest.len > 1) {
                used = 2;
                cp = switch (rest[1]) {
                    ' ' => '^',
                    'I' => ' ',
                    'J' => if (height != null) '\n' else ' ',
                    'M' => 0,
                    else => other: {
                        used = 1;
                        break :other '^';
                    },
                };
            } else if (height != null and rest[0] == '{') {
                if (depth < outer.len) outer[depth] = scale;
                depth += 1;
            } else if (height != null and rest[0] == '}') {
                if (depth > 0) {
                    depth -= 1;
                    if (depth < outer.len) scale = outer[depth];
                }
            } else if (height != null and rest[0] == '\\' and rest.len > 1) {
                used = 2;
                switch (rest[1]) {
                    'P', 'N', 'X' => cp = '\n',
                    '~' => cp = 0xa0,
                    '\\', '{', '}' => cp = rest[1],
                    'S' => {
                        const end = std.mem.findScalar(u8, rest, ';') orelse rest.len;
                        const stack = rest[2..end];
                        for (stack, 0..) |c, k| switch (c) {
                            // A stack with one side empty is an index.
                            '^', '/', '#' => if (k > 0 and std.mem.trim(u8, stack[k + 1 ..], " ").len > 0) {
                                try d.chars.append(d.arena, .{ .cp = '/', .scale = scale });
                            },
                            '\\' => {},
                            else => try d.chars.append(d.arena, .{ .cp = c, .scale = scale }),
                        };
                        used = @min(rest.len, end + 1);
                    },
                    'H' => {
                        const end = std.mem.findScalar(u8, rest, ';') orelse rest.len;
                        const relative = std.mem.endsWith(u8, rest[2..end], "x");
                        const number = std.mem.trimEnd(u8, rest[2..end], "x");
                        const n = std.fmt.parseFloat(f64, number) catch 0;
                        if (n > 0) scale = std.math.clamp(if (relative) scale * n else n / height.?, 0.01, 100);
                        used = @min(rest.len, end + 1);
                    },
                    'f', 'F', 'C', 'c', 'T', 'Q', 'W', 'A', 'p' => {
                        used = @min(rest.len, (std.mem.findScalar(u8, rest, ';') orelse rest.len) + 1);
                    },
                    else => {},
                }
            } else if (rest[0] < ' ') {
                cp = if (rest[0] == '\t') ' ' else 0;
            } else if (utf8) {
                used = std.unicode.utf8ByteSequenceLength(rest[0]) catch unreachable;
                cp = std.unicode.utf8Decode(rest[0..used]) catch unreachable;
            } else cp = rest[0];
            if (cp != 0) try d.chars.append(d.arena, .{ .cp = cp, .scale = scale });
            i += used;
        }
    }
};

/// The state of a fill: which sides the sweep line crosses, left to
/// right, and the trapezoid each left side has open.
const Sweep = struct {
    drawing: *Drawing,
    frame: Frame,
    color: ?Color,
    sides: []const [2]P2,
    active: std.ArrayList(u32) = .empty,
    open: []Open = &.{},
    lefts: std.ArrayList(u32) = .empty,
    old: std.ArrayList(u32) = .empty,
    round: u32 = 0,

    const none = std.math.maxInt(u32);
    const Open = struct { right: u32 = none, from: f64 = 0, seen: u32 = 0 };

    const Order = struct {
        sides: []const [2]P2,
        from: f64,
        to: f64,

        fn before(o: Order, a: u32, b: u32) bool {
            const l = xAt(o.sides[a], o.from);
            const r = xAt(o.sides[b], o.from);
            if (l != r) return l < r;
            return xAt(o.sides[a], o.to) < xAt(o.sides[b], o.to);
        }
    };

    /// Pairs up the active sides from `y` on, and finishes the
    /// trapezoids whose pair is no more.
    fn advance(s: *Sweep, y: f64) Error!void {
        const scratch = s.drawing.scratch.allocator();
        s.round += 1;
        std.mem.swap(std.ArrayList(u32), &s.lefts, &s.old);
        s.lefts.clearRetainingCapacity();
        for (0..s.active.items.len / 2) |i| {
            const l = s.active.items[2 * i];
            const r = s.active.items[2 * i + 1];
            const o = &s.open[l];
            if (o.right != r) {
                if (o.right != none) try s.trapezoid(l, y);
                o.right = r;
                o.from = y;
            }
            o.seen = s.round;
            try s.lefts.append(scratch, l);
        }
        for (s.old.items) |l| if (s.open[l].seen != s.round) {
            try s.trapezoid(l, y);
            s.open[l].right = none;
        };
    }

    fn trapezoid(s: *Sweep, left: u32, to: f64) Error!void {
        const o = s.open[left];
        const l = s.sides[left];
        const r = s.sides[o.right];
        if (!(to > o.from)) return;
        const low: P2 = .{ xAt(l, o.from), xAt(r, o.from) };
        const high: P2 = .{ xAt(l, to), xAt(r, to) };
        const m = s.drawing.mesh;
        const a = try m.point(s.frame.at(.{ low[0], o.from, 0 }));
        const c = try m.point(s.frame.at(.{ high[1], to, 0 }));
        if (low[1] > low[0]) try m.triangle(.{ a, try m.point(s.frame.at(.{ low[1], o.from, 0 })), c }, s.color);
        if (high[1] > high[0]) try m.triangle(.{ a, c, try m.point(s.frame.at(.{ high[0], to, 0 })) }, s.color);
    }
};

/// Where a side, lower end first, is at height `y`.
fn xAt(side: [2]P2, y: f64) f64 {
    const a, const b = side;
    if (y <= a[1]) return a[0];
    if (y >= b[1]) return b[0];
    return a[0] + (b[0] - a[0]) * ((y - a[1]) / (b[1] - a[1]));
}

const Spline = struct {
    control: []const Vec,
    weights: []const f64,
    knots: []const f64,
    degree: usize,
    /// The knot interval `eval` works in.
    span: usize = 0,

    fn eval(s: *const Spline, t: f64) Vec {
        var p: [max_degree + 1][4]f64 = undefined;
        for (p[0 .. s.degree + 1], s.span - s.degree..) |*q, i| {
            const w = if (s.weights.len > 0) s.weights[i] else 1;
            q.* = .{ s.control[i][0] * w, s.control[i][1] * w, s.control[i][2] * w, w };
        }
        for (1..s.degree + 1) |r| {
            var j = s.degree;
            while (j >= r) : (j -= 1) {
                const from = s.knots[s.span - s.degree + j];
                const to = s.knots[s.span + 1 + j - r];
                const a = (t - from) / (to - from);
                for (&p[j], p[j - 1]) |*x, y| x.* = y * (1 - a) + x.* * a;
            }
        }
        const last = p[s.degree];
        return .{ last[0] / last[3], last[1] / last[3], last[2] / last[3] };
    }
};

/// Codes that follow the boundary of a hatch.
fn endsLoops(code: i32) bool {
    return switch (code) {
        75, 76, 98 => true,
        else => false,
    };
}

fn endsEdge(code: i32, typed: bool) bool {
    return code == 92 or (typed and code == 72) or endsLoops(code);
}

/// Adds an edge to a boundary, whichever way round it was written.
fn join(gpa: Allocator, path: *std.ArrayList(Vec), edge: []Vec) Error!void {
    if (edge.len == 0) return;
    if (path.items.len > 0) {
        const p = path.items;
        const first = p[0];
        const last = p[p.len - 1];
        const near = @min(length(mesh.sub(edge[0], last)), length(mesh.sub(edge[edge.len - 1], last)));
        const other = @min(length(mesh.sub(edge[0], first)), length(mesh.sub(edge[edge.len - 1], first)));
        if (other < near) std.mem.reverse(Vec, p);
        const end = p[p.len - 1];
        if (length(mesh.sub(edge[edge.len - 1], end)) < length(mesh.sub(edge[0], end))) std.mem.reverse(Vec, edge);
    }
    try path.appendSlice(gpa, edge);
}

fn lineWidth(chars: []const Char) f64 {
    var width: f64 = 0;
    for (chars) |c| width += (font.glyph(c.cp).width + font.gap) * c.scale;
    return if (chars.len == 0) 0 else width - font.gap * chars[chars.len - 1].scale;
}

/// Degrees anticlockwise from one angle to another, a full turn when
/// they're the same.
fn sweepOf(from: f64, to: f64) f64 {
    const sweep = @mod(to - from, 360);
    return if (sweep > 1e-9) sweep else 360;
}

/// The parameter at which an ellipse is seen at an angle.
fn param(degrees: f64, squash: f64) f64 {
    const a = std.math.degreesToRadians(@rem(degrees, 360));
    return std.math.radiansToDegrees(std.math.atan2(@sin(a) / (if (squash > 0) squash else 1), @cos(a)));
}

fn hex(s: []const u8) ?u21 {
    return std.fmt.parseInt(u16, s, 16) catch null;
}

fn ratio(i: usize, n: usize) f64 {
    return @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n));
}

fn dot2(a: P2, b: P2) f64 {
    return a[0] * b[0] + a[1] * b[1];
}

fn length(a: Vec) f64 {
    return @sqrt(mesh.dot(a, a));
}

fn trueColor(rgb: i64) ?Color {
    const bits: u24 = @truncate(@as(u64, @bitCast(rgb)));
    return visible(.{ @truncate(bits >> 16), @truncate(bits >> 8), @truncate(bits) });
}

/// Null for what would vanish into a dark or a light terminal.
fn visible(c: Color) ?Color {
    const most = @max(c[0], @max(c[1], c[2]));
    const least = @min(c[0], @min(c[1], c[2]));
    return if (most < 90 or least > 200) null else c;
}

/// AutoCAD's colour index. From 10 on it's 24 hues, five shades of
/// each, and every shade both pure and half faded.
fn indexed(aci: u64) ?Color {
    return switch (aci) {
        1 => .{ 255, 0, 0 },
        2 => .{ 255, 255, 0 },
        3 => .{ 0, 255, 0 },
        4 => .{ 0, 255, 255 },
        5 => .{ 0, 0, 255 },
        6 => .{ 255, 0, 255 },
        8 => .{ 128, 128, 128 },
        9 => .{ 192, 192, 192 },
        10...249 => {
            const hue: f64 = @as(f64, @floatFromInt(aci / 10 - 1)) / 4;
            const top = ([_]f64{ 255, 165, 127, 76, 38 })[@intCast(aci % 10 / 2)];
            var c: Color = undefined;
            for (&c, [_]f64{ 0, 4, 2 }) |*to, turn| {
                const k = @mod(hue + turn, 6);
                // Each channel is full for two of the six sectors
                // around its own hue, and ramps over the next.
                const x = std.math.clamp(@abs(k - 3) - 1, 0, 1);
                to.* = @intFromFloat(top * (if (aci % 2 == 1) 0.5 + x / 2 else x));
            }
            return visible(c);
        },
        251 => .{ 101, 101, 101 },
        252 => .{ 102, 102, 102 },
        253 => .{ 153, 153, 153 },
        // 7 is whatever contrasts with the background.
        else => null,
    };
}

const testing = std.testing;

/// A drawing from entities, and optionally what goes before them, with
/// spaces standing for the line breaks and `_` for a space.
fn testDrawing(m: *Mesh, comptime before: []const u8, comptime entities: []const u8) Error!void {
    const source = before ++ " 0 SECTION 2 ENTITIES " ++ entities ++ " 0 ENDSEC 0 EOF";
    var bytes: [source.len]u8 = undefined;
    for (&bytes, source) |*to, c| to.* = switch (c) {
        ' ', '\n' => '\n',
        '_' => ' ',
        else => c,
    };
    const all = std.mem.trimStart(u8, &bytes, "\n");
    std.debug.assert(sniff(all));
    return parse(m, all);
}

fn testBounds(m: *const Mesh) [2]Vec {
    var lo: Vec = @splat(std.math.inf(f64));
    var hi: Vec = @splat(-std.math.inf(f64));
    for (m.points.items) |p| for (0..3) |k| {
        lo[k] = @min(lo[k], p[k]);
        hi[k] = @max(hi[k], p[k]);
    };
    return .{ lo, hi };
}

fn testBox(m: *const Mesh, lo: Vec, hi: Vec) !void {
    const got = testBounds(m);
    for (0..3) |k| {
        try testing.expectApproxEqAbs(lo[k], got[0][k], 1e-9);
        try testing.expectApproxEqAbs(hi[k], got[1][k], 1e-9);
    }
}

fn testArea(m: *const Mesh) f64 {
    var area: f64 = 0;
    const p = m.points.items;
    for (m.triangles.items) |t| area += length(mesh.cross(mesh.sub(p[t.v[1]], p[t.v[0]]), mesh.sub(p[t.v[2]], p[t.v[0]]))) / 2;
    return area;
}

test "sniffing wants a section, not just numbers" {
    try testing.expect(sniff("  0\r\nSECTION\r\n  2\r\nHEADER\r\n"));
    try testing.expect(sniff("999\nmade by hand\n999\n\n0\nSECTION\n2\nENTITIES\n"));
    try testing.expect(sniff("\xef\xbb\xbf0\rSECTION\r2\rTABLES\r"));
    try testing.expect(sniff(binary_sentinel ++ "\x00\x00SECTION\x00"));
    try testing.expect(!sniff(""));
    try testing.expect(!sniff("0\n1\n2\n3\n"));
    try testing.expect(!sniff("0\nSECTION\n2\nof the report\n"));
    try testing.expect(!sniff("SECTION 2 ENTITIES"));
}

test "layers colour and hide, and black or white is left to the renderer" {
    var m: Mesh = .init(testing.allocator);
    defer m.deinit();
    try testDrawing(&m,
        \\0 SECTION 2 TABLES
        \\0 LAYER 2 Red 70 0 62 1 0 LAYER 2 off 70 0 62 -3 0 LAYER 2 ice 70 1 62 3
        \\0 LAYER 2 true 420 1056964 62 1 0 ENDSEC
    ,
        \\0 LINE 8 RED 10 0 20 0 11 1 21 0
        \\0 LINE 8 OFF 10 0 20 0 11 99 21 0
        \\0 LINE 8 ice 10 0 20 0 11 99 21 0
        \\0 LINE 8 true 10 0 20 0 11 1 21 0
        \\0 LINE 8 red 62 7 10 0 20 0 11 1 21 0
        \\0 LINE 8 red 62 5 420 16711935 10 0 20 0 11 1 21 0
        \\0 LINE 8 red 62 5 420 328965 10 0 20 0 11 1 21 0
        \\0 LINE 8 red 62 30 10 0 20 0 11 1 21 0
        \\0 LINE 8 red 60 1 10 0 20 0 11 99 21 0
    );
    const want = [_]?Color{ .{ 255, 0, 0 }, .{ 16, 32, 196 }, null, .{ 255, 0, 255 }, null, .{ 255, 127, 0 } };
    try testing.expectEqual(want.len, m.lines.items.len);
    for (want, m.lines.items) |color, line| try testing.expectEqualDeep(color, line.color);
}

test "blocks nest, repeat, mirror and pass on their colour" {
    const blocks =
        \\0 SECTION 2 TABLES 0 LAYER 2 green 62 3 0 ENDSEC
        \\0 SECTION 2 BLOCKS
        \\0 BLOCK 2 Tick 10 1 20 1 0 LINE 8 0 62 0 10 1 20 1 11 2 21 1 0 LINE 8 0 10 1 20 1 11 2 21 1 0 ENDBLK
        \\0 BLOCK 2 Pair 0 INSERT 8 0 62 0 2 TICK 10 0 20 5 50 90 0 INSERT 2 Pair 0 ENDBLK
        \\0 ENDSEC
    ;
    var m: Mesh = .init(testing.allocator);
    defer m.deinit();
    try testDrawing(&m, blocks, "0 INSERT 8 green 62 1 2 pair 10 100 20 0 41 2 42 3");
    // One unit up from 5, three times as tall.
    try testBox(&m, .{ 100, 15, 0 }, .{ 100, 18, 0 });
    try testing.expectEqual(@as(usize, 2), m.lines.items.len);
    try testing.expectEqualDeep(@as(?Color, .{ 255, 0, 0 }), m.lines.items[0].color);
    try testing.expectEqualDeep(@as(?Color, .{ 0, 255, 0 }), m.lines.items[1].color);

    try testDrawing(&m, blocks, "0 INSERT 2 tick 70 3 71 2 44 10 45 20 10 0 20 0");
    try testBox(&m, .{ 0, 0, 0 }, .{ 21, 20, 0 });
    try testing.expectEqual(@as(usize, 12), m.lines.items.len);

    // Seen from below, x runs the other way.
    try testDrawing(&m, blocks, "0 INSERT 2 tick 10 5 20 0 30 2 210 0 220 0 230 -1");
    try testBox(&m, .{ -6, 0, -2 }, .{ -5, 0, -2 });
}

test "nested arrays run out of budget rather than time" {
    var m: Mesh = .init(testing.allocator);
    defer m.deinit();
    const big = " 70 1000 71 1000 44 1 45 1";
    try testing.expectError(error.CadTooLarge, testDrawing(&m, "0 SECTION 2 BLOCKS 0 BLOCK 2 a 0 POINT 10 1 0 ENDBLK 0 BLOCK 2 b 0 INSERT 2 a" ++ big ++
        " 0 ENDBLK 0 ENDSEC", "0 INSERT 2 b" ++ big));
}

test "curves come out round" {
    var m: Mesh = .init(testing.allocator);
    defer m.deinit();
    try testDrawing(&m, "", "0 CIRCLE 10 5 20 5 40 5");
    try testBox(&m, .{ 0, 0, 0 }, .{ 10, 10, 0 });
    try testDrawing(&m, "", "0 ARC 10 0 20 0 40 2 50 270 51 90");
    try testBox(&m, .{ 0, -2, 0 }, .{ 2, 2, 0 });
    try testDrawing(&m, "", "0 ELLIPSE 10 0 20 0 11 0 21 4 40 0.5 41 0 42 6.283185307179586");
    try testBox(&m, .{ -2, -4, 0 }, .{ 2, 4, 0 });
    // A slot: two sides and a half circle at each end.
    try testDrawing(&m, "", "0 LWPOLYLINE 90 4 70 1 38 3 10 0 20 0 10 10 20 0 42 1 10 10 20 4 10 0 20 4 42 1");
    try testBox(&m, .{ -2, 0, 3 }, .{ 12, 4, 3 });
    // A quarter circle is exactly a rational quadratic.
    try testDrawing(&m, "", "0 SPLINE 70 4 71 2 40 0 40 0 40 0 40 1 40 1 40 1 41 1 41 0.7071067811865476 41 1 " ++
        "10 3 20 0 10 3 20 3 10 0 20 3");
    for (m.points.items) |p| try testing.expectApproxEqAbs(@as(f64, 3), std.math.hypot(p[0], p[1]), 1e-9);
    try testing.expect(m.lines.items.len >= 16);
    try testDrawing(&m, "", "0 SPLINE 70 0 71 3 74 3 11 0 21 0 11 5 21 5 11 10 21 0");
    try testBox(&m, .{ 0, 0, 0 }, .{ 10, 5, 0 });
}

test "a solid hatch leaves its holes open, whatever crosses" {
    var m: Mesh = .init(testing.allocator);
    defer m.deinit();
    const square = "92 1 93 4 72 1 10 0 20 0 11 10 21 0 72 1 10 10 20 10 11 10 21 0 72 1 10 10 20 10 11 0 21 10 72 1 10 0 20 10 11 0 21 0 97 0 ";
    const hole = "92 2 72 0 73 1 93 4 10 2 20 2 10 4 20 2 10 4 20 5 10 2 20 5 97 0 ";
    try testDrawing(&m, "", "0 HATCH 10 0 20 0 30 0 2 SOLID 70 1 71 0 91 2 " ++ square ++ hole ++ "75 0 76 1 98 0 0 LINE 10 0 20 0 11 1 21 0");
    try testing.expectApproxEqAbs(@as(f64, 94), testArea(&m), 1e-9);
    try testing.expectEqual(@as(usize, 1), m.lines.items.len);
    // Alone it's outlined, so nobody sees how it was cut up.
    try testDrawing(&m, "", "0 HATCH 10 0 20 0 30 0 2 SOLID 70 1 71 0 91 1 92 2 72 0 73 1 93 4 10 0 20 0 10 10 20 10 10 10 20 0 10 0 20 10 75 0");
    try testing.expectApproxEqAbs(@as(f64, 50), testArea(&m), 1e-9);
    try testing.expectEqual(@as(usize, 4), m.lines.items.len);
    // Lines two apart, dashed one on and one off.
    try testDrawing(&m, "", "0 HATCH 10 0 20 0 30 0 2 DASH 70 0 71 0 91 1 " ++ square ++ "75 0 76 1 52 0 41 1 77 0 78 1 53 0 43 0 44 1 45 0 46 2 79 2 49 1 49 -1 98 0");
    try testing.expectEqual(@as(usize, 0), m.triangles.items.len);
    try testing.expect(m.lines.items.len >= 4 + 5 * 5);
    try testBox(&m, .{ 0, 0, 0 }, .{ 10, 10, 0 });
}

test "faces keep hidden edges hidden and solids unswap their corners" {
    var m: Mesh = .init(testing.allocator);
    defer m.deinit();
    try testDrawing(&m, "", "0 3DFACE 10 0 20 0 30 0 11 4 21 0 31 0 12 4 22 4 32 1 13 0 23 4 33 1 70 5");
    try testing.expectEqual(@as(usize, 2), m.lines.items.len);
    try testDrawing(&m, "", "0 SOLID 10 0 20 0 11 4 21 0 12 0 22 4 13 4 23 4");
    try testing.expectApproxEqAbs(@as(f64, 16), testArea(&m), 1e-9);
    // A notched face, whose fan would spill over the notch.
    try testDrawing(&m, "", "0 MESH 71 2 91 0 92 5 10 0 20 0 30 0 10 10 20 0 30 0 10 10 20 10 30 0 10 5 20 3 30 0 10 0 20 10 30 0 " ++
        "93 6 90 5 90 0 90 1 90 2 90 3 90 4 94 0 95 0");
    try testing.expectApproxEqAbs(@as(f64, 65), testArea(&m), 1e-9);
    try testing.expectEqual(@as(usize, 5), m.lines.items.len);
    // Two faces of a polyface that share an edge and bend along it.
    try testDrawing(&m, "", "0 POLYLINE 70 64 0 VERTEX 70 192 10 0 20 0 30 0 0 VERTEX 70 192 10 4 20 0 30 0 0 VERTEX 70 192 10 0 20 4 30 0 " ++
        "0 VERTEX 70 192 10 0 20 0 30 4 0 VERTEX 70 128 71 1 72 2 73 3 0 VERTEX 70 128 71 1 72 2 73 4 0 SEQEND");
    try testing.expectEqual(@as(usize, 2), m.triangles.items.len);
    try testing.expectEqual(@as(usize, 5), m.lines.items.len);
}

test "text sits where its alignment says and drops its codes" {
    var m: Mesh = .init(testing.allocator);
    defer m.deinit();
    try testDrawing(&m, "", "0 TEXT 10 0 20 0 40 6 1 HH");
    try testBox(&m, .{ 0, 0, 0 }, .{ 9.6, 6, 0 });
    try testDrawing(&m, "", "0 TEXT 10 0 20 0 11 50 21 50 40 6 72 2 73 3 1 %%uHH");
    try testBox(&m, .{ 40.4, 44, 0 }, .{ 50, 50, 0 });
    try testDrawing(&m, "", "0 TEXT 10 0 20 0 11 0 21 19.2 40 6 72 5 1 HH");
    try testBox(&m, .{ -6, 0, 0 }, .{ 0, 19.2, 0 });
    const height = "0 MTEXT 10 0 20 0 40 6 71 1 1 ";
    try testDrawing(&m, "", height ++ "{\\fArial|b1;H}\\PH\\LH\\l");
    try testBox(&m, .{ 0, -16, 0 }, .{ 9.6, 0, 0 });
    try testDrawing(&m, "", height ++ "HH_HH 41 12");
    try testBox(&m, .{ 0, -16, 0 }, .{ 9.6, 0, 0 });
    const degree = blk: {
        try testDrawing(&m, "", height ++ "\\U+00B0");
        break :blk m.lines.items.len;
    };
    try testDrawing(&m, "", "0 TEXT 10 0 20 0 40 6 1 %%d");
    try testing.expectEqual(degree, m.lines.items.len);
    // An embedded object repeats the codes with other meanings.
    try testDrawing(&m, "", height ++ "HH 101 Embedded_Object 10 500 1 no");
    try testBox(&m, .{ 0, -6, 0 }, .{ 9.6, 0, 0 });
}

test "paper space and points are for when there's nothing else" {
    var m: Mesh = .init(testing.allocator);
    defer m.deinit();
    const sheet = "0 LINE 67 1 10 0 20 0 11 420 21 297";
    try testDrawing(&m, "", sheet ++ " 0 POINT 10 900 20 900 0 LINE 10 0 20 0 11 1 21 1");
    try testBox(&m, .{ 0, 0, 0 }, .{ 1, 1, 0 });
    try testDrawing(&m, "", sheet);
    try testBox(&m, .{ 0, 0, 0 }, .{ 420, 297, 0 });
    try testDrawing(&m, "", sheet ++ " 0 POINT 10 9 20 9 0 POINT 10 8 20 8");
    try testBox(&m, .{ 8, 8, 0 }, .{ 9, 9, 0 });
    try testing.expectError(error.UnsupportedCad, testDrawing(&m, "", sheet ++ " 0 3DSOLID 70 1 1 stuff"));
    try testing.expectError(error.InvalidCad, testDrawing(&m, "", ""));
}

test "binary files, with codes of either width" {
    const gpa = testing.allocator;
    for ([_]bool{ false, true }) |wide| {
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(gpa);
        try bytes.appendSlice(gpa, binary_sentinel);
        for ([_]struct { u8, []const u8 }{ .{ 0, "SECTION" }, .{ 2, "ENTITIES" }, .{ 0, "LINE" } }) |pair| {
            try bytes.append(gpa, pair[0]);
            if (wide) try bytes.append(gpa, 0);
            try bytes.appendSlice(gpa, pair[1]);
            try bytes.append(gpa, 0);
        }
        for ([_]u8{ 10, 20, 11, 21 }, [_]f64{ 1, 2, 3, 4 }) |code, value| {
            try bytes.append(gpa, code);
            if (wide) try bytes.append(gpa, 0);
            try bytes.appendSlice(gpa, std.mem.asBytes(&std.mem.nativeToLittle(u64, @bitCast(value))));
        }
        try testing.expect(sniff(bytes.items));
        var m: Mesh = .init(gpa);
        defer m.deinit();
        try parse(&m, bytes.items);
        try testBox(&m, .{ 1, 2, 0 }, .{ 3, 4, 0 });
        // Cut off inside a number, the line has lost its end but not
        // the program its mind.
        for (0..bytes.items.len) |n| parse(&m, bytes.items[0..n]) catch {};
    }
}
