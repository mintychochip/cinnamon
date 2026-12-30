//! IGES files: the fixed 80-column form, holding wireframes, trimmed
//! surfaces or solids with boundaries. Geometry goes to `brep.zig`;
//! this file reads the records and works out what stands on its own.
//!
//! IGES has no notion of a model. Every entity is listed side by side,
//! curves next to the surfaces they trim, and a status digit is meant
//! to say which are only parts of others. Some writers leave it blank,
//! so an entity another one points to doesn't draw by itself either.
//!
//! Trimmed surfaces also repeat their shared edges. Curves that
//! coincide become one edge, so neighbours meet without cracks and a
//! seam is recognised as one edge used twice.

const std = @import("std");
const brep = @import("brep.zig");
pub const mesh = @import("mesh.zig");
const Allocator = std.mem.Allocator;
const Vec = mesh.Vec;
const Color = mesh.Color;
const Error = mesh.Error;
const Affine = brep.Affine;
const Frame = brep.Frame;
const Curve = brep.Curve;
const Surface = brep.Surface;

const max_nesting = 16;
const max_placements = 100_000;

/// The first line is numbered 1 in the start section, and what follows
/// is numbered too. Nothing else looks like that in column 73.
pub fn sniff(bytes: []const u8) bool {
    var lines: Lines = .{ .bytes = bytes };
    const first = lines.next() orelse return false;
    if (section(first) != 'S' or sequence(first) != 1) return false;
    for (0..200) |i| {
        const line = lines.next() orelse return false;
        switch (section(line)) {
            'S' => if (sequence(line) != i + 2) return false,
            'G' => return sequence(line) == 1,
            else => return false,
        }
    }
    return true;
}

pub fn parse(m: *mesh.Mesh, bytes: []const u8) Error!void {
    if (!sniff(bytes)) return error.InvalidCad;
    var arena_state: std.heap.ArenaAllocator = .init(m.gpa);
    defer arena_state.deinit();
    var model: Model = .{ .arena = arena_state.allocator(), .size = bytes.len };
    try model.records(bytes);
    try model.collect();
    try model.draw(m);
}

/// Records end at a newline, or every 80 columns when there are none.
const Lines = struct {
    bytes: []const u8,
    i: usize = 0,

    fn next(l: *Lines) ?[]const u8 {
        if (l.i >= l.bytes.len) return null;
        const rest = l.bytes[l.i..];
        const end = std.mem.indexOfScalar(u8, rest[0..@min(rest.len, 256)], '\n') orelse {
            const n = @min(rest.len, 80);
            l.i += n;
            return rest[0..n];
        };
        l.i += end + 1;
        return std.mem.trimEnd(u8, rest[0..end], "\r");
    }
};

fn section(line: []const u8) u8 {
    return if (line.len > 72) line[72] else 0;
}

fn sequence(line: []const u8) usize {
    if (line.len <= 73) return 0;
    return std.fmt.parseInt(usize, std.mem.trim(u8, line[73..@min(line.len, 80)], " "), 10) catch 0;
}

/// One entity's directory entry.
const Entry = struct {
    type: i64,
    form: i64,
    line: usize,
    lines: usize,
    matrix: usize,
    color: i64,
    hidden: bool,
    /// Physically dependent on another entity.
    part: bool,
};

const Token = struct {
    text: []const u8,

    fn number(t: Token) f64 {
        var buffer: [40]u8 = undefined;
        const s = std.mem.trim(u8, t.text, " ");
        if (s.len == 0 or s.len > buffer.len) return 0;
        // Fortran writes double exponents with a D.
        for (buffer[0..s.len], s) |*o, c| o.* = if (c == 'D' or c == 'd') 'E' else c;
        const x = std.fmt.parseFloat(f64, buffer[0..s.len]) catch return 0;
        return if (std.math.isNan(x)) 0 else std.math.clamp(x, -1e15, 1e15);
    }
};

const Data = struct {
    tokens: []const Token,

    fn num(d: Data, i: usize) f64 {
        return if (i < d.tokens.len) d.tokens[i].number() else 0;
    }

    fn vec(d: Data, i: usize) Vec {
        return .{ d.num(i), d.num(i + 1), d.num(i + 2) };
    }

    fn int(d: Data, i: usize) i64 {
        return @intFromFloat(@round(std.math.clamp(d.num(i), -1e12, 1e12)));
    }

    /// A count of things still to come, each `each` values long.
    fn count(d: Data, i: usize, each: usize) Error!usize {
        const n = std.math.cast(usize, d.int(i)) orelse return error.InvalidCad;
        if (n > d.tokens.len or n * each > d.tokens.len) return error.InvalidCad;
        return n;
    }

    /// Entities are named by the odd line numbers of the directory.
    /// Zero stands for none, as nothing follows it.
    fn ref(d: Data, i: usize) usize {
        const n = d.int(i);
        return if (n > 0) @intCast(@divTrunc(n + 1, 2)) else 0;
    }
};

const Placement = struct { shape: usize, at: Affine, color: ?Color };

const Model = struct {
    arena: Allocator,
    params: std.ArrayList([]const u8) = .empty,
    entries: std.ArrayList(Entry) = .empty,
    data: []?Data = &.{},
    comma: u8 = ',',
    semicolon: u8 = ';',
    /// Millimetres to a unit.
    unit: f64 = 1,
    /// Entities to a subfigure, with 0 for the file's own.
    shapes: std.AutoArrayHashMapUnmanaged(usize, Shape) = .empty,
    placements: std.ArrayList(Placement) = .empty,
    size: usize,
    steps: usize = 0,
    work: u64 = 0,

    fn records(m: *Model, bytes: []const u8) Error!void {
        var lines: Lines = .{ .bytes = bytes };
        var global: std.ArrayList(u8) = .empty;
        var half: ?[]const u8 = null;
        while (lines.next()) |line| switch (section(line)) {
            'G' => try global.appendSlice(m.arena, line[0..72]),
            'D' => {
                const first = half orelse {
                    half = line;
                    continue;
                };
                half = null;
                const status = first[64..72];
                try m.entries.append(m.arena, .{
                    .type = field(first, 0),
                    .line = std.math.cast(usize, field(first, 1)) orelse 0,
                    .matrix = @intCast(@divTrunc(@max(0, field(first, 6)) + 1, 2)),
                    .hidden = status[1] == '1',
                    .part = status[3] == '1' or status[3] == '3',
                    .color = field(line, 2),
                    .lines = std.math.cast(usize, field(line, 3)) orelse 1,
                    .form = field(line, 4),
                });
            },
            'P' => try m.params.append(m.arena, line[0..64]),
            'T' => break,
            else => {},
        };
        if (m.entries.items.len == 0) return error.InvalidCad;
        m.data = try m.arena.alloc(?Data, m.entries.items.len);
        @memset(m.data, null);
        try m.header(global.items);
    }

    fn field(line: []const u8, i: usize) i64 {
        const x = std.fmt.parseInt(i64, std.mem.trim(u8, line[i * 8 ..][0..8], " "), 10) catch 0;
        return x;
    }

    /// The first two values name the delimiters, in terms of which the
    /// rest is written.
    fn header(m: *Model, text: []const u8) Error!void {
        var i: usize = 0;
        if (std.mem.startsWith(u8, text, "1H") and text.len > 3) {
            m.comma = text[2];
            i = 3;
        }
        if (i < text.len and text[i] == m.comma) i += 1;
        if (std.mem.startsWith(u8, text[@min(i, text.len)..], "1H") and text.len > i + 3) {
            m.semicolon = text[i + 2];
            i += 3;
        }
        if (i < text.len and text[i] == m.comma) i += 1;
        const rest = try m.split(text[@min(i, text.len)..]);
        // Two came off the front, so everything is two early.
        const names = std.StaticStringMap(f64).initComptime(.{
            .{ "IN", 25.4 },     .{ "INCH", 25.4 }, .{ "MM", 1 },       .{ "FT", 304.8 }, .{ "MI", 1609344 },
            .{ "M", 1000 },      .{ "KM", 1e6 },    .{ "MIL", 0.0254 }, .{ "UM", 1e-3 },  .{ "CM", 10 },
            .{ "UIN", 2.54e-5 },
        });
        m.unit = switch (rest.int(11)) {
            1 => 25.4,
            4 => 304.8,
            5 => 1609344,
            6 => 1000,
            7 => 1e6,
            8 => 0.0254,
            9 => 1e-3,
            10 => 10,
            11 => 2.54e-5,
            3 => if (rest.tokens.len > 12) names.get(rest.tokens[12].text) orelse 1 else 1,
            else => 1,
        };
    }

    fn split(m: *Model, text: []const u8) Error!Data {
        var tokens: std.ArrayList(Token) = .empty;
        var i: usize = 0;
        while (i < text.len) {
            while (i < text.len and text[i] == ' ') i += 1;
            const from = i;
            var digits = i;
            while (digits < text.len and std.ascii.isDigit(text[digits])) digits += 1;
            var token = text[from..from];
            if (digits > from and digits < text.len and text[digits] == 'H') {
                const n = std.fmt.parseInt(usize, text[from..digits], 10) catch return error.InvalidCad;
                const end = @min(text.len, digits + 1 +| n);
                token = text[digits + 1 .. end];
                i = end;
                while (i < text.len and text[i] != m.comma and text[i] != m.semicolon) i += 1;
            } else {
                while (i < text.len and text[i] != m.comma and text[i] != m.semicolon) i += 1;
                token = text[from..i];
            }
            try tokens.append(m.arena, .{ .text = token });
            if (i >= text.len or text[i] == m.semicolon) break;
            i += 1;
        }
        return .{ .tokens = tokens.items };
    }

    fn entry(m: *Model, id: usize) Error!Entry {
        if (id == 0 or id > m.entries.items.len) return error.InvalidCad;
        return m.entries.items[id - 1];
    }

    /// An entity's parameters after its type.
    fn read(m: *Model, id: usize) Error!Data {
        const e = try m.entry(id);
        if (m.data[id - 1]) |d| return d;
        if (e.line == 0 or e.line > m.params.items.len) return error.InvalidCad;
        const lines = m.params.items[e.line - 1 ..];
        const joined = try std.mem.concat(m.arena, u8, lines[0..@min(lines.len, @max(1, e.lines))]);
        const all = try m.split(joined);
        if (all.int(0) != e.type) return error.InvalidCad;
        const d: Data = .{ .tokens = all.tokens[1..] };
        m.data[id - 1] = d;
        return d;
    }

    fn step(m: *Model) Error!void {
        return m.charge(1);
    }

    /// Honest files take work in proportion to their size, even though
    /// a small one can ask for any amount by reusing what it has.
    fn charge(m: *Model, n: usize) Error!void {
        m.steps += n;
        if (m.steps > 2_000_000 + m.size) return error.CadTooLarge;
    }

    fn colorOf(m: *Model, id: usize) Error!?Color {
        const c = (try m.entry(id)).color;
        const standard = [_]Color{ .{ 0, 0, 0 }, .{ 255, 0, 0 }, .{ 0, 255, 0 }, .{ 0, 0, 255 }, .{ 255, 255, 0 }, .{ 255, 0, 255 }, .{ 0, 255, 255 }, .{ 255, 255, 255 } };
        if (c > 0 and c <= standard.len) return standard[@intCast(c - 1)];
        if (c >= 0) return null;
        const at: usize = @intCast(@divTrunc(1 - c, 2));
        if ((m.entry(at) catch return null).type != 314) return null;
        const d = m.read(at) catch |err| return if (soft(err)) null else err;
        var out: Color = undefined;
        for (&out, 0..) |*o, i| o.* = @intFromFloat(@round(255 * std.math.clamp(d.num(i) / 100, 0, 1)));
        return out;
    }

    /// An entity's own placement, which matrices can chain.
    fn placeOf(m: *Model, id: usize) Error!Affine {
        var out: Affine = .{};
        var next = (try m.entry(id)).matrix;
        for (0..max_nesting) |_| {
            if (next == 0) break;
            const e = try m.entry(next);
            if (e.type != 124) return error.InvalidCad;
            const d = try m.read(next);
            const t: Affine = .{
                .x = .{ d.num(0), d.num(4), d.num(8) },
                .y = .{ d.num(1), d.num(5), d.num(9) },
                .z = .{ d.num(2), d.num(6), d.num(10) },
                .o = .{ d.num(3), d.num(7), d.num(11) },
            };
            out = t.after(out);
            next = e.matrix;
        }
        return out;
    }

    // What there is to draw

    fn collect(m: *Model) Error!void {
        const used = try m.arena.alloc(bool, m.entries.items.len + 1);
        @memset(used, false);
        for (1..m.entries.items.len + 1) |id| m.mark(id, used) catch |err| if (!soft(err)) return err;
        var own: Shape = .{ .m = m };
        for (m.entries.items, 1..) |e, id| {
            // A face nothing owns is there to be seen, whatever it says.
            const face = e.type == 143 or e.type == 144 or e.type == 186 or e.type == 510 or e.type == 514;
            if (e.hidden or used[id] or (e.part and !face)) continue;
            try own.add(id, .{}, null);
        }
        try m.shapes.put(m.arena, 0, own);
        try m.placements.append(m.arena, .{ .shape = 0, .at = .{}, .color = null });
        // Instances found while reading one shape can hold more.
        var i: usize = 0;
        while (i < m.placements.items.len) : (i += 1) {
            const p = m.placements.items[i];
            const inner = m.shapes.get(p.shape).?.instances.items;
            for (inner) |n| {
                try m.step();
                if (m.placements.items.len >= max_placements) return error.CadTooLarge;
                const levels = m.depth(n.shape, 0) catch |err| if (soft(err)) continue else return err;
                if (levels > max_nesting) continue;
                if (!m.shapes.contains(n.shape)) {
                    var s: Shape = .{ .m = m };
                    const d = try m.read(n.shape);
                    const count = d.count(2, 1) catch 0;
                    // Hold the place first: a figure can name itself.
                    try m.shapes.put(m.arena, n.shape, s);
                    for (0..count) |k| {
                        const id = d.ref(3 + k);
                        if (id == 0) continue;
                        if ((m.entry(id) catch continue).hidden) continue;
                        try s.add(id, .{}, null);
                    }
                    try m.shapes.put(m.arena, n.shape, s);
                }
                try m.placements.append(m.arena, .{ .shape = n.shape, .at = p.at.after(n.at), .color = n.color orelse p.color });
            }
        }
    }

    /// How deep a subfigure nests, or an error when it holds itself.
    fn depth(m: *Model, id: usize, level: usize) Error!usize {
        if (level > max_nesting or (try m.entry(id)).type != 308) return error.InvalidCad;
        const d = try m.read(id);
        var most: usize = 1;
        for (0..d.count(2, 1) catch 0) |k| {
            try m.step();
            const inner = d.ref(3 + k);
            if ((m.entry(inner) catch continue).type != 408) continue;
            most = @max(most, 1 + try m.depth((try m.read(inner)).ref(0), level + 1));
        }
        return most;
    }

    /// Marks what `id` is made of.
    fn mark(m: *Model, id: usize, used: []bool) Error!void {
        const e = try m.entry(id);
        const all = struct {
            fn from(d: Data, list: []bool, first: usize, n: usize, stride: usize) void {
                for (0..n) |i| {
                    const at = d.ref(first + i * stride);
                    if (at < list.len) list[at] = true;
                }
            }
        }.from;
        switch (e.type) {
            102, 108, 118, 120, 122, 130, 140, 141, 142, 143, 144, 186, 190, 192, 194, 196, 198, 308, 502, 504, 508, 510, 514 => {},
            else => return,
        }
        const d = try m.read(id);
        switch (e.type) {
            102 => all(d, used, 1, try d.count(0, 1), 1),
            108 => all(d, used, 4, 1, 1),
            118, 120 => all(d, used, 0, 2, 1),
            122, 130 => all(d, used, 0, 1, 1),
            140 => all(d, used, 4, 1, 1),
            141 => {
                all(d, used, 2, 1, 1);
                var at: usize = 4;
                for (0..try d.count(3, 3)) |_| {
                    const n = try d.count(at + 2, 1);
                    all(d, used, at, 1, 1);
                    all(d, used, at + 3, n, 1);
                    at += 3 + n;
                }
            },
            142 => all(d, used, 1, 3, 1),
            143 => {
                all(d, used, 1, 1, 1);
                all(d, used, 3, try d.count(2, 1), 1);
            },
            144 => {
                all(d, used, 0, 1, 1);
                all(d, used, 3, 1 + try d.count(2, 1), 1);
            },
            186 => {
                all(d, used, 0, 1, 1);
                all(d, used, 3, try d.count(2, 2), 2);
            },
            190, 192, 194, 198 => all(d, used, 0, 2, 1),
            196 => {
                all(d, used, 0, 1, 1);
                all(d, used, 2, 2, 1);
            },
            308 => all(d, used, 3, try d.count(2, 1), 1),
            504 => all(d, used, 1, try d.count(0, 5), 5),
            510 => {
                all(d, used, 0, 1, 1);
                all(d, used, 3, try d.count(1, 1), 1);
            },
            514 => all(d, used, 1, try d.count(0, 2), 2),
            else => {},
        }
    }

    fn draw(m: *Model, out: *mesh.Mesh) Error!void {
        var solid = false;
        var whole: brep.Box = .{};
        for (m.placements.items) |p| {
            const s = m.shapes.getPtr(p.shape).?;
            if (s.faces.items.len > 0 or s.bare.items.len > 0) solid = true;
            if (s.box.empty()) continue;
            for (0..8) |i| whole.include(p.at.apply(.{ s.box.lo_hi[i & 1][0], s.box.lo_hi[i >> 1 & 1][1], s.box.lo_hi[i >> 2][2] }));
        }
        const fit = for ([_]f64{ 1, 8 }) |coarse| {
            for (m.shapes.values()) |*s| {
                var tol: brep.Tolerance = .of(s.box.size(), whole.size());
                tol.chord *= coarse;
                tol.fine *= coarse;
                try s.build(tol, solid);
            }
            var total: usize = 0;
            for (m.placements.items) |p| {
                const b = &m.shapes.getPtr(p.shape).?.b;
                total += @max(b.triangles.items.len, b.lines.items.len);
            }
            if (total <= mesh.max_triangles) break true;
        } else false;
        if (!fit) return error.CadTooLarge;
        var faces: usize = 0;
        var failed: usize = 0;
        for (m.shapes.values()) |s| {
            faces += s.b.faces;
            failed += s.b.failed;
        }
        if (faces > 0 and failed * 2 > faces) return error.InvalidCad;
        var drawn = false;
        for (m.placements.items) |p| {
            const at = Affine.scaling(m.unit).after(p.at);
            if (try m.shapes.getPtr(p.shape).?.b.emit(out, at, p.color, if (solid) null else p.color)) drawn = true;
        }
        if (!drawn) return error.InvalidCad;
    }

    // Curves

    fn curve(m: *Model, id: usize, at: Affine, depth_: usize) Error!Curve {
        if (depth_ > max_nesting) return error.InvalidCad;
        try m.step();
        const e = try m.entry(id);
        const d = try m.read(id);
        try m.charge(d.tokens.len / 4);
        const a = m.arena;
        const place = at.after(try m.placeOf(id));
        if (e.type == 102) {
            const n = try d.count(0, 1);
            const pieces = try a.alloc(Curve.Piece, n);
            for (pieces, 1..) |*p, i| p.* = .{ .curve = try m.curve(d.ref(i), place, depth_ + 1) };
            return .join(pieces);
        }
        const local: Curve = switch (e.type) {
            100 => arc: {
                const o: Vec = .{ d.num(1), d.num(2), d.num(0) };
                const from: Vec = .{ d.num(3) - o[0], d.num(4) - o[1], 0 };
                const to: Vec = .{ d.num(5) - o[0], d.num(6) - o[1], 0 };
                const r = brep.length(from);
                if (!(r > 0)) return error.InvalidCad;
                const f: Frame = .{ .o = o };
                const t0 = std.math.atan2(from[1], from[0]);
                const t1 = std.math.atan2(to[1], to[0]);
                break :arc try .trim(a, .{ .ellipse = .{ .f = f, .a = r, .b = r } }, t0, t0 + sweep(t0, t1));
            },
            104 => try m.conic(d),
            106 => path: {
                const form = e.form;
                if (form != 63 and (form < 11 or form > 13)) return error.UnsupportedCad;
                const kind = d.int(0);
                const each: usize = switch (kind) {
                    1 => 2,
                    2 => 3,
                    3 => 6,
                    else => return error.InvalidCad,
                };
                const n = try d.count(1, each);
                const from: usize = if (kind == 1) 3 else 2;
                if (n < 2 or from + n * each > d.tokens.len) return error.InvalidCad;
                const close = form == 63;
                const points = try a.alloc(Vec, n + @intFromBool(close));
                for (points[0..n], 0..) |*p, i| p.* = if (kind == 1) .{ d.num(from + i * 2), d.num(from + i * 2 + 1), d.num(2) } else d.vec(from + i * each);
                if (close) points[n] = points[0];
                break :path try .poly(points);
            },
            110 => line: {
                const p = d.vec(0);
                const v = mesh.sub(d.vec(3), p);
                if (!(mesh.dot(v, v) > 0)) return error.InvalidCad;
                break :line .{ .line = .{ .o = p, .d = v } };
            },
            112 => .{ .spline = try m.cubic(d) },
            126 => spline: {
                const degree = brep.count(d.num(1), 1000);
                const n = try d.count(0, 1) + 1;
                const w = 6 + n + degree + 1;
                if (degree == 0 or w + n * 4 > d.tokens.len) return error.InvalidCad;
                const knots = try m.floats(d, 6, n + degree + 1);
                const points = try a.alloc(Vec, n);
                for (points, 0..) |*p, i| p.* = d.vec(w + n + i * 3);
                const c: Curve = .{ .spline = try .init(a, degree, knots, points, try m.floats(d, w, n)) };
                const r = c.range();
                const t0 = d.num(w + n * 4);
                const t1 = d.num(w + n * 4 + 1);
                const slop = (r[1] - r[0]) * 1e-9;
                if (!(t1 > t0) or t0 < r[0] - slop or t1 > r[1] + slop or (t0 <= r[0] + slop and t1 >= r[1] - slop)) break :spline c;
                break :spline try .trim(a, c, t0, t1);
            },
            else => return error.UnsupportedCad,
        };
        return if (std.meta.eql(place, Affine{})) local else local.moved(a, place);
    }

    fn floats(m: *Model, d: Data, from: usize, n: usize) Error![]f64 {
        const out = try m.arena.alloc(f64, n);
        for (out, from..) |*o, i| o.* = d.num(i);
        return out;
    }

    /// Any arc of A x² + B xy + C y² + D x + E y + F = 0.
    fn conic(m: *Model, d: Data) Error!Curve {
        const z = d.num(6);
        const from: Vec = .{ d.num(7), d.num(8), z };
        const to: Vec = .{ d.num(9), d.num(10), z };
        const half = d.num(1) / 2;
        // Axes along the eigenvectors get rid of the xy term.
        const turn = std.math.atan2(2 * half, d.num(0) - d.num(2)) / 2;
        const x: Vec = .{ @cos(turn), @sin(turn), 0 };
        const y: Vec = .{ -x[1], x[0], 0 };
        const form = struct {
            fn at(data: Data, v: Vec, w: Vec) f64 {
                return data.num(0) * v[0] * w[0] + data.num(1) / 2 * (v[0] * w[1] + v[1] * w[0]) + data.num(2) * v[1] * w[1];
            }
        }.at;
        const l = [2]f64{ form(d, x, x), form(d, y, y) };
        const k = [2]f64{ d.num(3) * x[0] + d.num(4) * x[1], d.num(3) * y[0] + d.num(4) * y[1] };
        const top = @max(@abs(l[0]), @abs(l[1]));
        if (!(top > 0)) return error.InvalidCad;
        var c: Curve = undefined;
        if (@min(@abs(l[0]), @abs(l[1])) < top * 1e-10) {
            // One square is missing: a parabola along the other axis.
            const i: usize = if (@abs(l[0]) < @abs(l[1])) 1 else 0;
            const across = if (i == 0) x else y;
            const along = if (i == 0) y else x;
            if (k[1 - i] == 0) return error.InvalidCad;
            const s = -k[i] / (2 * l[i]);
            const t = -(d.num(5) - l[i] * s * s) / k[1 - i];
            const way: f64 = if (l[i] * k[1 - i] < 0) 1 else -1;
            var f: Frame = .init(mesh.add(mesh.add(mesh.mul(across, s), mesh.mul(along, t)), .{ 0, 0, z }), .{ 0, 0, 1 }, mesh.mul(along, way));
            f.y = across;
            c = .{ .parabola = .{ .f = f, .a = @abs(k[1 - i] / l[i]) / 4, .b = 1 } };
            if (!(c.parabola.a > 0)) return error.InvalidCad;
        } else {
            const s = -k[0] / (2 * l[0]);
            const t = -k[1] / (2 * l[1]);
            const rest = -(d.num(5) - l[0] * s * s - l[1] * t * t);
            var f: Frame = .{ .o = mesh.add(mesh.add(mesh.mul(x, s), mesh.mul(y, t)), .{ 0, 0, z }), .x = x, .y = y };
            const q = [2]f64{ rest / l[0], rest / l[1] };
            if (!(q[0] > 0) and !(q[1] > 0)) return error.InvalidCad;
            if (q[0] > 0 and q[1] > 0) {
                c = .{ .ellipse = .{ .f = f, .a = @sqrt(q[0]), .b = @sqrt(q[1]) } };
            } else {
                if (q[1] > 0) f = .{ .o = f.o, .x = f.y, .y = mesh.mul(f.x, -1) };
                // The branch the arc is on.
                if (mesh.dot(mesh.sub(from, f.o), f.x) < 0) {
                    f.x = mesh.mul(f.x, -1);
                    f.y = mesh.mul(f.y, -1);
                }
                const i: usize = if (q[0] > 0) 0 else 1;
                c = .{ .hyperbola = .{ .f = f, .a = @sqrt(q[i]), .b = @sqrt(@abs(q[1 - i])) } };
            }
        }
        const t0 = try c.locate(m.arena, from);
        const t1 = try c.locate(m.arena, to);
        if (c == .ellipse) return .trim(m.arena, c, t0, t0 + sweep(t0, t1));
        if (t0 == t1) return error.InvalidCad;
        return .trim(m.arena, c, t0, t1);
    }

    /// Polynomial pieces as one spline, each piece a Bézier curve.
    fn cubic(m: *Model, d: Data) Error!brep.Spline {
        const n = try d.count(3, 13);
        if (n == 0 or 5 + n + n * 12 > d.tokens.len) return error.InvalidCad;
        const points = try m.arena.alloc(Vec, n * 3 + 1);
        for (0..n) |i| {
            const h = d.num(5 + i) - d.num(4 + i);
            for (0..3) |k| {
                const at = 5 + n + i * 12 + k * 4;
                const c = bezier(.{ d.num(at), d.num(at + 1), d.num(at + 2), d.num(at + 3) }, h);
                for (0..4) |j| points[i * 3 + j][k] = c[j];
            }
        }
        return .init(m.arena, 3, try m.breaks(d, 4, n), points, null);
    }

    /// Knots at `n` + 1 breakpoints for pieces joined end to end.
    fn breaks(m: *Model, d: Data, from: usize, n: usize) Error![]f64 {
        const out = try m.arena.alloc(f64, n * 3 + 5);
        for (out, 0..) |*k, i| k.* = d.num(from + (std.math.clamp(i, 1, n * 3 + 3) - 1) / 3);
        return out;
    }

    // Surfaces

    const Base = struct { s: Surface, type: i64 };

    /// The surface in its file's own parameters, which curves on it use.
    fn surface(m: *Model, id: usize, at: Affine, depth_: usize) Error!Base {
        if (depth_ > max_nesting) return error.InvalidCad;
        try m.step();
        const e = try m.entry(id);
        const d = try m.read(id);
        try m.charge(d.tokens.len / 4);
        const a = m.arena;
        const place = at.after(try m.placeOf(id));
        const local: Surface = switch (e.type) {
            108 => plane: {
                const n = d.vec(0);
                const size = mesh.dot(n, n);
                if (!(size > 0)) return error.InvalidCad;
                break :plane .plane(.init(mesh.mul(n, d.num(3) / size), n, null));
            },
            114 => try m.patches(d),
            118 => ruled: {
                const one = try m.curve(d.ref(0), .{}, depth_ + 1);
                const two = try m.curve(d.ref(1), .{}, depth_ + 1);
                const far: Curve = if (d.int(2) == 1) try .join(try a.dupe(Curve.Piece, &.{.{ .curve = two, .back = true }})) else two;
                break :ruled try .ruled(a, one, far);
            },
            120 => turned: {
                const axis = switch (try m.curve(d.ref(0), .{}, depth_ + 1)) {
                    .line => |l| l,
                    else => return error.InvalidCad,
                };
                var s: Surface = try .revolve(a, try m.curve(d.ref(1), .{}, depth_ + 1), .init(axis.o, axis.d, null));
                // Theirs runs along the curve first and turns second.
                s.flip = true;
                const t = [2]f64{ d.num(2), d.num(3) };
                if (!(t[1] > t[0])) return error.InvalidCad;
                s.u = .{ .lo = t[0], .hi = t[1], .periodic = t[1] - t[0] > std.math.tau * (1 - 1e-8) };
                if (s.u.periodic) s.u.hi = s.u.lo + std.math.tau;
                break :turned s;
            },
            122 => swept: {
                const c = try m.curve(d.ref(0), .{}, depth_ + 1);
                var s: Surface = try .extrude(a, c, mesh.sub(d.vec(1), c.at(c.range()[0])));
                s.v = .{ .lo = 0, .hi = 1 };
                break :swept s;
            },
            128 => patch: {
                const n = [2]usize{ try d.count(0, 1) + 1, try d.count(1, 1) + 1 };
                const degree = [2]usize{ brep.count(d.num(2), 1000), brep.count(d.num(3), 1000) };
                const total = std.math.mul(usize, n[0], n[1]) catch return error.InvalidCad;
                const w = 9 + n[0] + degree[0] + 1 + n[1] + degree[1] + 1;
                if (total > d.tokens.len or w + total * 4 > d.tokens.len) return error.InvalidCad;
                const knots = [2][]const f64{ try m.floats(d, 9, n[0] + degree[0] + 1), try m.floats(d, 10 + n[0] + degree[0], n[1] + degree[1] + 1) };
                const points = try a.alloc(Vec, total);
                const weights = try a.alloc(f64, total);
                // The file runs along u first and we along v.
                for (0..n[0]) |i| for (0..n[1]) |j| {
                    points[i * n[1] + j] = d.vec(w + total + (j * n[0] + i) * 3);
                    weights[i * n[1] + j] = d.num(w + j * n[0] + i);
                };
                break :patch try .spline(a, try .init(a, degree, knots, n, points, weights));
            },
            140 => offset: {
                const base = try m.surface(d.ref(4), .{}, depth_ + 1);
                const s = base.s;
                // The indicator says which side of the surface to go.
                const n = s.normal();
                const by = d.num(3) * @as(f64, if (mesh.dot(n, d.vec(0)) < 0) -1 else 1);
                break :offset try .offset(a, s, by);
            },
            190, 192, 194, 196, 198 => quadric: {
                const o = try m.triple(d.ref(0), 116);
                const ball = e.type == 196;
                const z = if (ball and d.ref(2) == 0) null else try m.triple(d.ref(if (ball) 2 else 1), 123);
                const ref = d.ref(switch (e.type) {
                    190 => 2,
                    192, 196 => 3,
                    else => 4,
                });
                const f: Frame = .init(o, z, if (ref > 0) try m.triple(ref, 123) else null);
                const r = d.num(if (ball) 1 else 2);
                if (e.type == 190) break :quadric .plane(f);
                if (!(r > 0) and !(e.type == 194 and r == 0)) return error.InvalidCad;
                switch (e.type) {
                    192 => break :quadric .cylinder(f, r),
                    196 => break :quadric .sphere(f, r),
                    198 => if (d.num(3) > 0) break :quadric .torus(f, r, d.num(3)) else return error.InvalidCad,
                    else => {
                        const angle = std.math.degreesToRadians(d.num(3));
                        if (!(@abs(angle) < 1.5707)) return error.InvalidCad;
                        break :quadric .cone(f, r, @tan(angle));
                    },
                }
            },
            else => return error.UnsupportedCad,
        };
        return .{ .s = if (std.meta.eql(place, Affine{})) local else try local.moved(a, place), .type = e.type };
    }

    /// A point or a direction.
    fn triple(m: *Model, id: usize, kind: i64) Error!Vec {
        if ((try m.entry(id)).type != kind) return error.InvalidCad;
        const p = (try m.read(id)).vec(0);
        const place = try m.placeOf(id);
        return if (kind == 116) place.apply(p) else place.vector(p);
    }

    /// A grid of polynomial patches, each a Bézier patch of one spline.
    fn patches(m: *Model, d: Data) Error!Surface {
        const n = [2]usize{ try d.count(2, 1), try d.count(3, 1) };
        const total = std.math.mul(usize, n[0], n[1] + 1) catch return error.InvalidCad;
        const from = 6 + n[0] + n[1];
        // Each row ends with a patch of padding.
        if (total == 0 or total > d.tokens.len or from + (total - 1) * 48 > d.tokens.len or n[1] == 0) return error.InvalidCad;
        const a = m.arena;
        const size = [2]usize{ n[0] * 3 + 1, n[1] * 3 + 1 };
        const points = try a.alloc(Vec, size[0] * size[1]);
        for (0..n[0]) |i| for (0..n[1]) |j| {
            const h = d.num(5 + i) - d.num(4 + i);
            const g = d.num(6 + n[0] + j) - d.num(5 + n[0] + j);
            for (0..3) |k| {
                const at = from + (i * (n[1] + 1) + j) * 48 + k * 16;
                var rows: [4][4]f64 = undefined;
                for (&rows, 0..) |*row, r| {
                    const c = at + r * 4;
                    row.* = bezier(.{ d.num(c), d.num(c + 1), d.num(c + 2), d.num(c + 3) }, h);
                }
                for (0..4) |x| {
                    const column = bezier(.{ rows[0][x], rows[1][x], rows[2][x], rows[3][x] }, g);
                    for (0..4) |y| points[(i * 3 + x) * size[1] + j * 3 + y][k] = column[y];
                }
            }
        };
        const knots = [2][]const f64{ try m.breaks(d, 4, n[0]), try m.breaks(d, 5 + n[0], n[1]) };
        return .spline(a, try .init(a, .{ 3, 3 }, knots, size, points, null));
    }
};

/// Control values of c0 + c1 s + c2 s² + c3 s³ over 0 to `h`.
fn bezier(c: [4]f64, h: f64) [4]f64 {
    const b = c[1] * h / 3;
    const q = c[2] * h * h / 3;
    return .{ c[0], c[0] + b, c[0] + 2 * b + q, c[0] + 3 * b + 3 * q + c[3] * h * h * h };
}

/// The counterclockwise angle between two, a whole turn when they agree.
fn sweep(t0: f64, t1: f64) f64 {
    const d = @mod(t1 - t0, std.math.tau);
    return if (d < 1e-9) std.math.tau else d;
}

/// The file's own entities or one subfigure's, read first so that its
/// size can set the tolerance.
const Shape = struct {
    m: *Model,
    box: brep.Box = .{},
    faces: std.ArrayList(Face) = .empty,
    /// Surfaces with no trims.
    bare: std.ArrayList(struct { s: Surface, color: ?Color }) = .empty,
    wires: std.ArrayList(struct { curve: Curve, color: ?Color }) = .empty,
    instances: std.ArrayList(Placement) = .empty,
    /// Edges of solids by list and position.
    edges: std.AutoArrayHashMapUnmanaged([2]usize, Edge) = .empty,
    b: brep.Builder = undefined,
    welds: std.AutoHashMapUnmanaged([3]i64, u32) = .empty,
    /// Edges made from curves, found by the cell their middle is in.
    middles: std.AutoHashMapUnmanaged([3]i64, u32) = .empty,
    known: std.ArrayList(struct { at: [5]Vec, edge: u32, next: ?u32 }) = .empty,

    const Edge = struct { curve: Curve, ends: [2]Vec, closed: bool, built: u32 = undefined };
    const Loop = union(enum) {
        curves: []const Curve.Piece,
        edges: []const brep.Use,
    };
    const Face = struct {
        surface: ?Surface,
        loops: []const Loop,
        /// Whether the surface's own border is the outer loop.
        whole: bool = false,
        outward: bool = true,
        color: ?Color,
    };

    /// Reads one entity, or skips it when it makes no sense.
    fn add(s: *Shape, id: usize, at: Affine, inherited: ?Color) Error!void {
        s.entity(id, at, inherited) catch |err| switch (err) {
            error.InvalidCad, error.UnsupportedCad => switch ((s.m.entry(id) catch return).type) {
                // These would be missed; a stray curve wouldn't.
                143, 144, 510 => try s.faces.append(s.m.arena, .{ .surface = null, .loops = &.{}, .color = null }),
                else => {},
            },
            else => return err,
        };
    }

    fn entity(s: *Shape, id: usize, at: Affine, inherited: ?Color) Error!void {
        const m = s.m;
        const a = m.arena;
        try m.step();
        const e = try m.entry(id);
        const color = (try m.colorOf(id)) orelse inherited;
        switch (e.type) {
            100, 102, 104, 106, 110, 112, 126 => {
                const c = try m.curve(id, at, 0);
                s.cover(c);
                try s.wires.append(a, .{ .curve = c, .color = color });
            },
            114, 118, 120, 122, 128, 140 => {
                const f = (try m.surface(id, at, 0)).s;
                s.spread(f);
                try s.bare.append(a, .{ .s = f, .color = color });
            },
            108 => {
                // Only a bounded plane is something to see.
                const d = try m.read(id);
                if (e.form != 1 or d.ref(4) == 0) return;
                const place = at.after(try m.placeOf(id));
                const loop = try s.pieces(try m.curve(d.ref(4), place, 0));
                try s.faces.append(a, .{ .surface = (try m.surface(id, at, 0)).s, .loops = try a.dupe(Loop, &.{.{ .curves = loop }}), .color = color });
            },
            143, 144 => {
                const d = try m.read(id);
                const place = at.after(try m.placeOf(id));
                const trimmed = e.type == 144;
                const under = d.ref(if (trimmed) 0 else 1);
                const base = try m.surface(under, place, 0);
                var loops: std.ArrayList(Loop) = .empty;
                const whole = trimmed and d.int(1) == 0;
                const n = (try d.count(2, 1)) + @intFromBool(trimmed);
                for (0..n) |i| {
                    if (trimmed and i == 0 and whole) continue;
                    const loop = try s.boundary(d.ref(3 + i), base, place);
                    try loops.append(a, .{ .curves = loop });
                }
                if (whole or loops.items.len == 0) s.spread(base.s);
                try s.faces.append(a, .{ .surface = base.s, .loops = loops.items, .whole = whole, .color = color orelse try m.colorOf(under) });
            },
            186 => {
                const d = try m.read(id);
                const place = at.after(try m.placeOf(id));
                try s.shell(d.ref(0), place, d.int(1) != 0, color);
                for (0..try d.count(2, 2)) |i| try s.shell(d.ref(3 + i * 2), place, d.int(4 + i * 2) != 0, color);
            },
            514 => try s.shell(id, at, true, inherited),
            510 => try s.face(id, at, true, inherited),
            408 => {
                const d = try m.read(id);
                const k = if (d.tokens.len > 4 and d.num(4) > 0) d.num(4) else 1;
                var local: Affine = .scaling(k);
                local.o = d.vec(1);
                if (s.instances.items.len >= max_placements) return error.CadTooLarge;
                try s.instances.append(a, .{ .shape = d.ref(0), .at = at.after(try m.placeOf(id)).after(local), .color = color });
            },
            else => {},
        }
    }

    fn cover(s: *Shape, c: Curve) void {
        const r = c.range();
        for (0..17) |i| s.box.include(c.at(r[0] + (r[1] - r[0]) * @as(f64, @floatFromInt(i)) / 16));
    }

    fn spread(s: *Shape, f: Surface) void {
        if (!std.math.isFinite(f.u.hi - f.u.lo + f.v.hi - f.v.lo)) {
            switch (f.kind) {
                .sphere => |q| for ([2]f64{ -q.r, q.r }) |r| s.box.include(mesh.add(q.f.o, @splat(r))),
                else => {},
            }
            return;
        }
        for (0..9) |i| for (0..9) |j| s.box.include(f.at(
            f.u.lo + (f.u.hi - f.u.lo) * @as(f64, @floatFromInt(i)) / 8,
            f.v.lo + (f.v.hi - f.v.lo) * @as(f64, @floatFromInt(j)) / 8,
        ));
    }

    /// A curve's pieces end to end, turning round any that run against
    /// the ones before.
    fn pieces(s: *Shape, c: Curve) Error![]const Curve.Piece {
        var out: std.ArrayList(Curve.Piece) = .empty;
        try s.flatten(&out, c, false, 0);
        s.chain(out.items);
        return out.items;
    }

    fn flatten(s: *Shape, out: *std.ArrayList(Curve.Piece), c: Curve, back: bool, depth: usize) Error!void {
        try s.m.step();
        if (c != .composite or depth > max_nesting) {
            s.cover(c);
            return out.append(s.m.arena, .{ .curve = c, .back = back });
        }
        for (0..c.composite.len) |i| {
            const p = c.composite[if (back) c.composite.len - 1 - i else i];
            try s.flatten(out, p.curve, p.back != back, depth + 1);
        }
    }

    fn chain(_: *Shape, list: []Curve.Piece) void {
        if (list.len < 2) return;
        const first = ends(list[0]);
        const second = ends(list[1]);
        const after = @min(brep.distance(first[1], second[0]), brep.distance(first[1], second[1]));
        const before = @min(brep.distance(first[0], second[0]), brep.distance(first[0], second[1]));
        // Two pieces that meet at both ends say nothing either way.
        if (before < after * 0.5) list[0].back = !list[0].back;
        var at = ends(list[0])[1];
        for (list[1..]) |*p| {
            const e = ends(p.*);
            const there = brep.distance(at, e[0]);
            if (brep.distance(at, e[1]) < there * 0.5) p.back = !p.back;
            at = ends(p.*)[1];
        }
    }

    fn ends(p: Curve.Piece) [2]Vec {
        const r = p.curve.range();
        const e = [2]Vec{ p.curve.at(r[0]), p.curve.at(r[1]) };
        return if (p.back) .{ e[1], e[0] } else e;
    }

    /// A trimming loop, from its curves in space or, when there are
    /// none, by carrying its curves in parameters onto the surface.
    fn boundary(s: *Shape, id: usize, base: Model.Base, at: Affine) Error![]const Curve.Piece {
        const m = s.m;
        const e = try m.entry(id);
        const d = try m.read(id);
        const place = at.after(try m.placeOf(id));
        switch (e.type) {
            142 => {
                if (d.ref(3) != 0) if (m.curve(d.ref(3), place, 0)) |c| {
                    return s.pieces(c);
                } else |err| if (!soft(err)) return err;
                return s.lift(try m.curve(d.ref(2), .{}, 0), base);
            },
            141 => {
                var out: std.ArrayList(Curve.Piece) = .empty;
                var next: usize = 4;
                for (0..try d.count(3, 3)) |_| {
                    const n = try d.count(next + 2, 1);
                    if (m.curve(d.ref(next), place, 0)) |c| {
                        try s.flatten(&out, c, d.int(next + 1) == 2, 0);
                    } else |err| {
                        if (!soft(err)) return err;
                        for (0..n) |i| try out.appendSlice(m.arena, try s.lift(try m.curve(d.ref(next + 3 + i), .{}, 0), base));
                    }
                    next += 3 + n;
                }
                s.chain(out.items);
                return out.items;
            },
            // Some writers trim with a curve directly.
            else => return s.pieces(try m.curve(id, place, 0)),
        }
    }

    fn lift(s: *Shape, c: Curve, base: Model.Base) Error![]const Curve.Piece {
        const m = s.m;
        var flat: std.ArrayList(Curve.Piece) = .empty;
        try s.flat2(&flat, c, false, 0);
        for (flat.items) |*p| {
            const r = p.curve.range();
            const points = try m.arena.alloc(Vec, 65);
            for (points, 0..) |*q, i| {
                try m.step();
                const uv = p.curve.at(r[0] + (r[1] - r[0]) * @as(f64, @floatFromInt(i)) / 64);
                q.* = base.s.at(uv[0], uv[1]);
                switch (base.type) {
                    120 => q.* = base.s.at(uv[1], uv[0]),
                    122 => q.* = base.s.at(base.s.u.lo + (base.s.u.hi - base.s.u.lo) * uv[0], uv[1]),
                    // A turned spline swapped its parameters.
                    114, 128 => if (base.s.flip) {
                        q.* = base.s.at(uv[1], uv[0]);
                    },
                    192, 194 => q.* = base.s.at(std.math.degreesToRadians(uv[0]), uv[1]),
                    196, 198 => q.* = base.s.at(std.math.degreesToRadians(uv[0]), std.math.degreesToRadians(uv[1])),
                    else => {},
                }
                s.box.include(q.*);
            }
            p.curve = .{ .polyline = points };
        }
        return flat.items;
    }

    /// As `flatten`, for curves whose points aren't places.
    fn flat2(s: *Shape, out: *std.ArrayList(Curve.Piece), c: Curve, back: bool, depth: usize) Error!void {
        if (c != .composite or depth > max_nesting) return out.append(s.m.arena, .{ .curve = c, .back = back });
        for (0..c.composite.len) |i| {
            const p = c.composite[if (back) c.composite.len - 1 - i else i];
            try s.flat2(out, p.curve, p.back != back, depth + 1);
        }
    }

    fn shell(s: *Shape, id: usize, at: Affine, outward: bool, inherited: ?Color) Error!void {
        const m = s.m;
        if ((try m.entry(id)).type != 514) return error.InvalidCad;
        const d = try m.read(id);
        const color = (try m.colorOf(id)) orelse inherited;
        const place = at.after(try m.placeOf(id));
        for (0..try d.count(0, 2)) |i| {
            try m.step();
            const before = s.faces.items.len;
            s.face(d.ref(1 + i * 2), place, (d.int(2 + i * 2) != 0) == outward, color) catch |err| if (!soft(err)) return err;
            if (s.faces.items.len == before) try s.faces.append(m.arena, .{ .surface = null, .loops = &.{}, .color = null });
        }
    }

    fn face(s: *Shape, id: usize, at: Affine, outward: bool, inherited: ?Color) Error!void {
        const m = s.m;
        if ((try m.entry(id)).type != 510) return error.InvalidCad;
        const d = try m.read(id);
        const place = at.after(try m.placeOf(id));
        const base = try m.surface(d.ref(0), place, 0);
        var loops: std.ArrayList(Loop) = .empty;
        for (0..try d.count(1, 1)) |i| {
            if ((try m.entry(d.ref(3 + i))).type != 508) return error.InvalidCad;
            const l = try m.read(d.ref(3 + i));
            var uses: std.ArrayList(brep.Use) = .empty;
            var next: usize = 1;
            for (0..try l.count(0, 5)) |_| {
                try m.step();
                const n = try l.count(next + 4, 2);
                // A vertex on its own is a pole, which has no length.
                if (l.int(next) == 0) try uses.append(m.arena, .{ .edge = try s.edge(l.ref(next + 1), l.int(next + 2), place), .back = l.int(next + 3) == 0 });
                next += 5 + n * 2;
            }
            if (uses.items.len > 0) try loops.append(m.arena, .{ .edges = uses.items });
        }
        if (loops.items.len == 0) s.spread(base.s);
        try s.faces.append(m.arena, .{ .surface = base.s, .loops = loops.items, .outward = outward, .color = (try m.colorOf(id)) orelse inherited });
    }

    fn edge(s: *Shape, list: usize, index: i64, at: Affine) Error!u32 {
        const m = s.m;
        const i = std.math.cast(usize, index) orelse return error.InvalidCad;
        const got = s.edges.getIndex(.{ list, i });
        if (got) |known| return @intCast(known);
        if ((try m.entry(list)).type != 504) return error.InvalidCad;
        const d = try m.read(list);
        if (i == 0 or i > try d.count(0, 5)) return error.InvalidCad;
        const from = 1 + (i - 1) * 5;
        var e: Edge = .{
            .curve = undefined,
            .ends = .{ try s.vertex(d.ref(from + 1), d.int(from + 2), at), try s.vertex(d.ref(from + 3), d.int(from + 4), at) },
            .closed = d.ref(from + 1) == d.ref(from + 3) and d.int(from + 2) == d.int(from + 4),
        };
        e.curve = m.curve(d.ref(from), at, 0) catch |err| if (soft(err)) .{ .line = .{ .o = e.ends[0], .d = mesh.sub(e.ends[1], e.ends[0]) } } else return err;
        for (e.ends) |p| s.box.include(p);
        if (e.curve != .line) s.cover(e.curve);
        try s.edges.put(m.arena, .{ list, i }, e);
        return @intCast(s.edges.count() - 1);
    }

    fn vertex(s: *Shape, list: usize, index: i64, at: Affine) Error!Vec {
        const m = s.m;
        if ((try m.entry(list)).type != 502) return error.InvalidCad;
        const d = try m.read(list);
        const i = std.math.cast(usize, index) orelse return error.InvalidCad;
        if (i == 0 or i > try d.count(0, 3)) return error.InvalidCad;
        return at.apply(d.vec(1 + (i - 1) * 3));
    }

    fn build(s: *Shape, tol: brep.Tolerance, solid: bool) Error!void {
        const a = s.m.arena;
        s.b = .init(a, tol, &s.m.work);
        const b = &s.b;
        defer b.scratch.deinit();
        s.welds = .empty;
        s.middles = .empty;
        s.known = .empty;
        if (!solid) {
            for (s.wires.items) |w| b.wire(w.curve, w.color) catch |err| if (!soft(err)) return err;
            return;
        }
        for (s.edges.values()) |*e| {
            const ids = [2]u32{ try s.weld(e.ends[0]), try s.weld(e.ends[1]) };
            _ = b.scratch.reset(.retain_capacity);
            const samples = try brep.sampleEdge(b.scratch.allocator(), e.curve, e.ends[0], e.ends[1], true, e.closed, tol);
            e.built = try b.sampled(samples, ids[0], ids[1]);
        }
        for (s.faces.items) |f| {
            const surface = f.surface orelse {
                b.skip();
                continue;
            };
            var loops: std.ArrayList([]const brep.Use) = .empty;
            if (f.whole) try loops.appendSlice(a, b.border(surface) catch |err| if (soft(err)) {
                b.skip();
                continue;
            } else return err);
            for (f.loops) |loop| switch (loop) {
                .edges => |list| {
                    const uses = try a.dupe(brep.Use, list);
                    for (uses) |*use| use.edge = s.edges.values()[use.edge].built;
                    try loops.append(a, uses);
                },
                .curves => |list| {
                    const uses = try a.alloc(brep.Use, list.len);
                    for (uses, list) |*use, p| {
                        use.* = try s.registered(p.curve);
                        use.back = use.back != p.back;
                    }
                    try loops.append(a, uses);
                },
            };
            try b.face(try surface.simplify(a), loops.items, true, f.outward, f.color);
        }
        for (s.bare.items) |f| {
            const loops = b.border(f.s) catch |err| if (soft(err)) {
                b.skip();
                continue;
            } else return err;
            try b.face(try f.s.simplify(a), loops, true, true, f.color);
        }
        try b.outline();
    }

    /// Cells of a grid coarse enough that rounding puts equal points in
    /// the same one or its neighbour.
    fn cells(s: *Shape, p: Vec) [8][3]i64 {
        const size = s.b.tol.fine * 0.2;
        var out: [8][3]i64 = undefined;
        for (&out, 0..) |*o, i| for (o, p, 0..) |*c, x, k| {
            const shift: f64 = if (i >> @intCast(k) & 1 == 0) -0.25 else 0.25;
            c.* = @intFromFloat(std.math.clamp(@floor(x / size + shift), -9e17, 9e17));
        };
        return out;
    }

    fn weld(s: *Shape, p: Vec) Error!u32 {
        const near = s.cells(p);
        for (near) |c| if (s.welds.get(c)) |id| return id;
        const id = try s.b.point(p);
        try s.welds.put(s.m.arena, near[0], id);
        return id;
    }

    /// The edge that follows `c`, made now unless another face has
    /// already brought it, perhaps the other way round.
    fn registered(s: *Shape, c: Curve) Error!brep.Use {
        const b = &s.b;
        const r = c.range();
        var at: [5]Vec = undefined;
        for (&at, 0..) |*p, i| p.* = c.at(r[0] + (r[1] - r[0]) * @as(f64, @floatFromInt(i)) / 4);
        const near = s.cells(at[2]);
        for (near) |cell| {
            var next = s.middles.get(cell) orelse continue;
            // Edges that share a middle chain through the same cell.
            for (0..8) |_| {
                const known = s.known.items[next];
                const slop = b.tol.fine * 0.2;
                var same = true;
                var turned = true;
                for (0..5) |i| {
                    if (brep.distance(at[i], known.at[i]) > slop) same = false;
                    if (brep.distance(at[i], known.at[4 - i]) > slop) turned = false;
                }
                if (same or turned) return .{ .edge = known.edge, .back = !same };
                next = known.next orelse break;
            }
        }
        _ = b.scratch.reset(.retain_capacity);
        const scratch = b.scratch.allocator();
        var samples: std.ArrayList(Vec) = .empty;
        try c.sample(scratch, &samples, r[0], r[1], b.tol);
        const made = try b.sampled(samples.items, try s.weld(at[0]), try s.weld(at[4]));
        try s.known.append(s.m.arena, .{ .at = at, .edge = made, .next = s.middles.get(near[0]) });
        try s.middles.put(s.m.arena, near[0], @intCast(s.known.items.len - 1));
        return .{ .edge = made };
    }
};

/// Errors that cost an entity rather than the file.
fn soft(err: Error) bool {
    return err == error.InvalidCad or err == error.UnsupportedCad;
}

const TestEntity = struct { type: u32, data: []const u8, form: u32 = 0, matrix: usize = 0, status: []const u8 = "00000000", color: i32 = 0 };

/// Lays entities out in the fixed form. Entity i is named 2i + 1.
fn testFile(a: Allocator, global: []const u8, entities: []const TestEntity) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var params: std.ArrayList(u8) = .empty;
    try out.print(a, "{s: <72}S{d: >7}\n{s: <72}G{d: >7}\n", .{ "", 1, global, 1 });
    var line: usize = 1;
    for (entities, 0..) |e, i| {
        const first = line;
        const text = try std.fmt.allocPrint(a, "{d},{s};", .{ e.type, e.data });
        var at: usize = 0;
        while (at < text.len) : (line += 1) {
            const end = if (text.len - at <= 64) text.len else at + 1 + std.mem.lastIndexOfScalar(u8, text[at..][0..64], ',').?;
            try params.print(a, "{s: <64}{d: >8}P{d: >7}\n", .{ text[at..end], 2 * i + 1, line });
            at = end;
        }
        try out.print(a, "{d: >8}{d: >8}{d: >8}{d: >8}{d: >8}{d: >8}{d: >8}{d: >8}{s}D{d: >7}\n", .{ e.type, first, 0, 0, 0, 0, e.matrix, 0, e.status, 2 * i + 1 });
        try out.print(a, "{d: >8}{d: >8}{d: >8}{d: >8}{d: >8}{s: >24}{d: >8}D{d: >7}\n", .{ e.type, 0, e.color, line - first, e.form, "", 0, 2 * i + 2 });
    }
    try out.appendSlice(a, params.items);
    try out.print(a, "{s: <72}T{d: >7}\n", .{ "", 1 });
    return out.items;
}

const test_global = ",,1Ha,1Hb,1Hc,1Hd,32,38,6,308,15,1Ha,1.,2,2HMM;";

fn testArea(m: *const mesh.Mesh) f64 {
    var sum: f64 = 0;
    const p = m.points.items;
    for (m.triangles.items) |t| sum += brep.length(mesh.cross(mesh.sub(p[t.v[1]], p[t.v[0]]), mesh.sub(p[t.v[2]], p[t.v[0]]))) / 2;
    return sum;
}

fn testHigh(m: *const mesh.Mesh) Vec {
    var hi: Vec = @splat(-1e30);
    for (m.points.items) |p| for (0..3) |k| {
        hi[k] = @max(hi[k], p[k]);
    };
    return hi;
}

test "a trimmed plane keeps its hole and its curves don't draw again" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const file = try testFile(arena.allocator(), test_global, &.{
        .{ .type = 108, .data = "0.,0.,1.,0.,0,0.,0.,0.,1." },
        .{ .type = 110, .data = "0.,0.,0.,4.,0.,0." },
        // Written backwards, so the loop has to turn it round.
        .{ .type = 110, .data = "4.,3.,0.,4.,0.,0." },
        .{ .type = 106, .form = 12, .data = "2,3,4.,3.,0.,0.,3.,0.,0.,0.,0." },
        .{ .type = 102, .data = "3,3,5,7" },
        .{ .type = 142, .data = "0,1,0,9,2" },
        .{ .type = 100, .data = "0.,2.,1.5,3.,1.5,3.,1.5" },
        .{ .type = 142, .data = "0,1,0,13,2" },
        .{ .type = 144, .data = "1,1,1,11,15", .matrix = 19, .color = -21 },
        .{ .type = 124, .data = "1.,0.,0.,10.,0.,1.,0.,0.,0.,0.,1.,0." },
        .{ .type = 314, .data = "100.,50.,0.,4Hrust" },
    });
    try std.testing.expect(sniff(file));
    var m: mesh.Mesh = .init(std.testing.allocator);
    defer m.deinit();
    try parse(&m, file);
    try std.testing.expectApproxEqRel(@as(f64, 12 - std.math.pi), testArea(&m), 0.01);
    try std.testing.expectApproxEqAbs(@as(f64, 14), testHigh(&m)[0], 1e-9);
    try std.testing.expectEqual(Color{ 255, 128, 0 }, m.triangles.items[0].color.?);
    // Four sides and the hole.
    const hole = m.lines.items.len - 4;
    try std.testing.expect(hole > 20 and hole < 80);
}

test "swept and turned surfaces, one trimmed only in its parameters" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var m: mesh.Mesh = .init(std.testing.allocator);
    defer m.deinit();
    // A tube of radius 1, then half a ball turned from an arc.
    try parse(&m, try testFile(a, test_global, &.{
        .{ .type = 100, .data = "0.,0.,0.,1.,0.,1.,0." },
        .{ .type = 122, .data = "1,1.,0.,5." },
    }));
    try std.testing.expectApproxEqRel(@as(f64, 10 * std.math.pi), testArea(&m), 0.01);

    var ball: mesh.Mesh = .init(std.testing.allocator);
    defer ball.deinit();
    try parse(&ball, try testFile(a, test_global, &.{
        .{ .type = 110, .data = "0.,0.,0.,0.,1.,0." },
        .{ .type = 100, .data = "0.,0.,0.,0.,-2.,0.,2." },
        .{ .type = 120, .data = "1,3,0.D0,3.141592653589793D0" },
    }));
    try std.testing.expectApproxEqRel(@as(f64, 8 * std.math.pi), testArea(&ball), 0.01);

    var part: mesh.Mesh = .init(std.testing.allocator);
    defer part.deinit();
    try parse(&part, try testFile(a, test_global, &.{
        .{ .type = 128, .data = "1,1,1,1,0,0,1,0,0,0.,0.,1.,1.,0.,0.,1.,1.,1.,1.,1.,1.,0.,0.,0.,4.,0.,0.,0.,4.,0.,4.,4.,0.,0.,1.,0.,1." },
        .{ .type = 106, .form = 63, .data = "1,3,0.,0.25,0.25,0.75,0.25,0.25,0.75" },
        .{ .type = 142, .data = "0,1,3,0,1" },
        .{ .type = 144, .data = "1,1,0,5" },
    }));
    try std.testing.expectApproxEqRel(@as(f64, 2), testArea(&part), 1e-3);
}

test "wires, subfigures, units and unusual delimiters" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const file = try testFile(arena.allocator(), "1H/1H/1H#/1Ha/1Hb/1Hc/1Hd/32/38/6/308/15/1Ha/1./1/4HINCH#", &.{});
    // Swapping delimiters needs entities too, so splice them in.
    var m: mesh.Mesh = .init(std.testing.allocator);
    defer m.deinit();
    try std.testing.expectError(error.InvalidCad, parse(&m, file));

    try parse(&m, try testFile(arena.allocator(), ",,1Ha,1Hb,1Hc,1Hd,32,38,6,308,15,1Ha,1.,1,4HINCH;", &.{
        .{ .type = 110, .data = "0.,0.,0.,1.,0.,0." },
        .{ .type = 308, .data = "0,3Ha,b,1,1" },
        .{ .type = 408, .data = "3,0.,0.,0.,1." },
        .{ .type = 408, .data = "3,2.,0.,0.,3." },
        .{ .type = 116, .data = "9.,9.,9." },
        .{ .type = 110, .data = "9.,9.,9.,8.,8.,8.", .status = "01000000" },
    }));
    // Two copies, neither the original nor what's hidden.
    try std.testing.expectEqual(@as(usize, 2), m.lines.items.len);
    try std.testing.expectApproxEqAbs(@as(f64, 5 * 25.4), testHigh(&m)[0], 1e-9);
}

test "a figure inside itself and mangled files end in errors" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var m: mesh.Mesh = .init(std.testing.allocator);
    defer m.deinit();
    try std.testing.expectError(error.InvalidCad, parse(&m, try testFile(a, test_global, &.{
        .{ .type = 308, .data = "0,1Ha,1,3" },
        .{ .type = 408, .data = "1,0.,0.,0.,1." },
        .{ .type = 408, .data = "1,0.,0.,0.,1." },
    })));
    const whole = try testFile(a, test_global, &.{
        .{ .type = 100, .data = "0.,0.,0.,1.,0.,1.,0." },
        .{ .type = 122, .data = "1,1.,0.,5." },
    });
    var random: std.Random.DefaultPrng = .init(5);
    const r = random.random();
    for (0..600) |i| {
        const bytes = try a.dupe(u8, whole);
        const n = if (i % 3 == 0) r.uintLessThan(usize, whole.len) else whole.len;
        for (0..r.uintLessThan(usize, 6)) |_| bytes[r.uintLessThan(usize, whole.len)] = "0123456789,;.-H SGDPT"[r.uintLessThan(usize, 21)];
        var got: mesh.Mesh = .init(std.testing.allocator);
        defer got.deinit();
        parse(&got, bytes[0..n]) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => {},
        };
    }
}
