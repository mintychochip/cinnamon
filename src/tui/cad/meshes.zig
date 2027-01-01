//! The formats that already are triangles or polygons: STL, OBJ, PLY,
//! OFF and AMF. Each reader only has to find the corners and colours;
//! what they share is here too, and 3MF and glTF borrow it: turning a
//! polygon into triangles, a small XML reader, and objects placed
//! inside other objects.
//!
//! These files come from anywhere, so a count in a header is a claim,
//! not a size to allocate. Lists grow as data is really read, and a row
//! always costs at least a byte, so work stays in proportion to the file.

const std = @import("std");
pub const mesh = @import("mesh.zig");

const Allocator = std.mem.Allocator;
const Mesh = mesh.Mesh;
const Error = mesh.Error;
const Vec = mesh.Vec;
const Color = mesh.Color;

pub const Kind = enum { stl, obj, ply, off, amf };

const blank = " \t\x0b\x0c";
const space = blank ++ "\r\n";

/// The format `bytes` hold, going by content alone.
pub fn sniff(bytes: []const u8) ?Kind {
    if (isPly(bytes)) return .ply;
    if (binaryFacets(bytes) != null or isAsciiStl(bytes)) return .stl;
    if (offHeader(bytes) != null) return .off;
    if (isAmf(bytes)) return .amf;
    if (isObj(bytes)) return .obj;
    return null;
}

/// Reads `bytes` as `kind` into `m`, which has to be empty.
pub fn parse(m: *Mesh, bytes: []const u8, kind: Kind) Error!void {
    var arena_state: std.heap.ArenaAllocator = .init(m.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    switch (kind) {
        .stl => try parseStl(m, arena, bytes),
        .obj => try parseObj(m, arena, bytes),
        .ply => try parsePly(m, arena, bytes),
        .off => try parseOff(m, arena, bytes),
        .amf => try parseAmf(m, arena, bytes),
    }
    if (m.triangles.items.len == 0 and m.lines.items.len == 0) return error.InvalidCad;
}

pub fn number(text: []const u8) Error!f64 {
    return std.fmt.parseFloat(f64, text) catch error.InvalidCad;
}

/// A number from a file as an index or count, when it is one.
pub fn index(value: f64) ?u32 {
    if (!(value >= 0 and value <= std.math.maxInt(u32)) or @trunc(value) != value) return null;
    return @intFromFloat(value);
}

/// Red, green and blue out of `full`, clamped.
fn rgb(c: Vec, full: f64) Color {
    var out: Color = undefined;
    for (&out, c) |*o, v| {
        const x = v / full * 255;
        o.* = if (x > 0) @intFromFloat(@round(@min(255, x))) else 0;
    }
    return out;
}

/// The middle of some corners' colours, or null unless all have one.
pub fn blend(colors: []const ?Color) ?Color {
    if (colors.len == 0) return null;
    var sums: [3]usize = @splat(0);
    for (colors) |color| for (&sums, color orelse return null) |*s, c| {
        s.* += c;
    };
    var out: Color = undefined;
    for (&out, sums) |*o, s| o.* = @intCast((s + colors.len / 2) / colors.len);
    return out;
}

/// Lines that say something, with # comments gone.
const Lines = struct {
    it: std.mem.TokenIterator(u8, .any),

    fn init(bytes: []const u8) Lines {
        return .{ .it = std.mem.tokenizeAny(u8, bytes, "\r\n") };
    }

    fn next(l: *Lines) ?Words {
        while (l.it.next()) |raw| {
            const end = std.mem.findScalar(u8, raw, '#') orelse raw.len;
            const line = std.mem.trim(u8, raw[0..end], blank);
            if (line.len > 0) return words(line);
        }
        return null;
    }
};

const Words = std.mem.TokenIterator(u8, .any);

fn words(line: []const u8) Words {
    return std.mem.tokenizeAny(u8, line, blank);
}

/// The numbers at the front of `it`, as many as fit in `out`.
fn numbers(it: *Words, out: []f64) Error![]f64 {
    var n: usize = 0;
    while (n < out.len) : (n += 1) out[n] = try number(it.next() orelse break);
    return out[0..n];
}

// Polygons

/// Cuts polygons into triangles, keeping its lists between them.
pub const Cutter = struct {
    arena: Allocator,
    flat: std.ArrayList([2]f64) = .empty,
    next: std.ArrayList(u32) = .empty,
    prev: std.ArrayList(u32) = .empty,
    reflex: std.ArrayList(bool) = .empty,
    /// Corners tested so far. Clipping costs the square of a concave
    /// polygon's size, so the whole file shares one allowance.
    work: usize = 0,

    const max_work = 1 << 28;

    pub const Mapping = struct { id: u32, uv: []const [2]f64 };

    // The same point can have different texture coordinates at each
    // occurrence. Keep polygon corner indices until the last step.
    pub const Face = struct {
        v: []const u32,
        color: ?Color,
        mapping: ?Mapping = null,

        fn emit(f: Face, m: *Mesh, a: usize, b: usize, d: usize) Error!void {
            const index_before = m.triangles.items.len;
            try m.triangle(.{ f.v[a], f.v[b], f.v[d] }, f.color);
            if (f.mapping) |map| m.mapTexture(index_before, map.id, .{ map.uv[a], map.uv[b], map.uv[d] }) catch |err| switch (err) {
                error.InvalidCad => {}, // Out-of-range UVs leave the diffuse colour.
                else => return err,
            };
        }
    };

    /// Adds the polygon with corners `v`, which may be concave.
    pub fn polygon(c: *Cutter, m: *Mesh, v: []const u32, color: ?Color) Error!void {
        return c.cut(m, .{ .v = v, .color = color });
    }

    /// As polygon, with optional texture coordinates in polygon corner order.
    pub fn cut(c: *Cutter, m: *Mesh, face: Face) Error!void {
        const v = face.v;
        if (face.mapping) |map| if (map.uv.len != v.len) return error.InvalidCad;
        for (v) |i| if (i >= m.points.items.len) return error.InvalidCad;
        if (v.len < 3) return;
        if (v.len == 3) return face.emit(m, 0, 1, 2);
        const eps = try c.flatten(m, v);
        if (c.convex(eps)) {
            for (1..v.len - 1) |i| try face.emit(m, 0, i, i + 1);
            return;
        }
        try c.clip(m, face, eps);
    }

    /// The corners seen along the polygon's normal and wound
    /// anticlockwise. Returns the area that counts as nothing.
    fn flatten(c: *Cutter, m: *const Mesh, v: []const u32) Error!f64 {
        const points = m.points.items;
        const origin = points[v[0]];
        var normal: Vec = @splat(0);
        var size: f64 = 0;
        for (v, 0..) |i, k| {
            const p = mesh.sub(points[i], origin);
            const q = mesh.sub(points[v[(k + 1) % v.len]], origin);
            normal = mesh.add(normal, mesh.cross(p, q));
            for (p) |x| size = @max(size, @abs(x));
        }
        var axis: usize = 0;
        for (1..3) |k| if (@abs(normal[k]) > @abs(normal[axis])) {
            axis = k;
        };
        const right = (axis + 1) % 3;
        const up = (axis + 2) % 3;
        const flip: f64 = if (normal[axis] < 0) -1 else 1;
        c.flat.clearRetainingCapacity();
        try c.flat.ensureTotalCapacity(c.arena, v.len);
        for (v) |i| {
            const p = mesh.sub(points[i], origin);
            c.flat.appendAssumeCapacity(.{ p[right] * flip, p[up] });
        }
        return size * size * 1e-12;
    }

    fn turn(c: *const Cutter, p: usize, q: usize, r: usize) f64 {
        const f = c.flat.items;
        return (f[q][0] - f[p][0]) * (f[r][1] - f[p][1]) - (f[r][0] - f[p][0]) * (f[q][1] - f[p][1]);
    }

    /// Every corner turns left, and only once around. A corner on a
    /// straight side fails too: a fan could flatten it out of the edge
    /// a neighbour shares, which would then look open.
    fn convex(c: *const Cutter, eps: f64) bool {
        const f = c.flat.items;
        var swings: usize = 0;
        for (0..f.len) |i| {
            const j = (i + 1) % f.len;
            const k = (i + 2) % f.len;
            if (c.turn(i, j, k) <= eps) return false;
            if ((f[j][0] >= f[i][0]) != (f[k][0] >= f[j][0])) swings += 1;
        }
        return swings <= 2;
    }

    fn clip(c: *Cutter, m: *Mesh, face: Face, eps: f64) Error!void {
        const n = face.v.len;
        try c.next.resize(c.arena, n);
        try c.prev.resize(c.arena, n);
        try c.reflex.resize(c.arena, n);
        const next = c.next.items;
        const prev = c.prev.items;
        for (0..n) |i| {
            next[i] = @intCast((i + 1) % n);
            prev[i] = @intCast((i + n - 1) % n);
        }
        for (0..n) |i| c.reflex.items[i] = c.turn(prev[i], i, next[i]) <= eps;
        var left = n;
        var at: u32 = 0;
        var misses: usize = 0;
        while (left > 3) {
            // A polygon that crosses itself can run out of ears. Cutting
            // any corner still ends, and nothing better is defined.
            if (misses < left and !try c.isEar(at)) {
                at = next[at];
                misses += 1;
                continue;
            }
            misses = 0;
            const p = prev[at];
            const q = next[at];
            try face.emit(m, p, at, q);
            next[p] = q;
            prev[q] = p;
            left -= 1;
            for ([_]u32{ p, q }) |i| c.reflex.items[i] = c.turn(prev[i], i, next[i]) <= eps;
            // Moving past the neighbour avoids a fan of slivers.
            at = next[q];
        }
        try face.emit(m, prev[at], at, next[at]);
    }

    fn isEar(c: *Cutter, at: u32) Error!bool {
        c.work += 1;
        if (c.work > max_work) return error.CadTooLarge;
        const next = c.next.items;
        const f = c.flat.items;
        const p = c.prev.items[at];
        const q = next[at];
        // A repeated corner or a spike covers nothing, and would never
        // turn left however much was cut around it.
        if (std.meta.eql(f[at], f[p]) or std.meta.eql(f[at], f[q]) or std.meta.eql(f[p], f[q])) return true;
        if (c.reflex.items[at]) return false;
        var i = next[q];
        while (i != p) : (i = next[i]) {
            c.work += 1;
            if (!c.reflex.items[i]) continue;
            // A hole joined on by a cut repeats the cut's ends.
            if (std.meta.eql(f[i], f[p]) or std.meta.eql(f[i], f[at]) or std.meta.eql(f[i], f[q])) continue;
            if (c.turn(p, at, i) >= 0 and c.turn(at, q, i) >= 0 and c.turn(q, p, i) >= 0) return false;
        }
        return true;
    }
};

// Placement

/// Where the x, y and z axes go, then the origin. 3MF writes its
/// matrices in this order, and glTF does with a fourth row left out.
pub const Transform = [12]f64;
pub const identity: Transform = .{ 1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0 };

pub fn apply(t: Transform, p: Vec) Vec {
    var out: Vec = undefined;
    for (&out, 0..) |*o, k| o.* = p[0] * t[k] + p[1] * t[3 + k] + p[2] * t[6 + k] + t[9 + k];
    return out;
}

/// `inner` first, then `outer`.
pub fn compose(inner: Transform, outer: Transform) Transform {
    var out: Transform = undefined;
    for (0..4) |row| for (0..3) |k| {
        const r = inner[row * 3 ..][0..3];
        out[row * 3 + k] = r[0] * outer[k] + r[1] * outer[3 + k] + r[2] * outer[6 + k] +
            if (row == 3) outer[9 + k] else 0;
    };
    return out;
}

/// Objects made of triangles and of other objects, as in AMF and 3MF.
pub const Scene = struct {
    arena: Allocator,
    objects: std.ArrayList(Object) = .empty,
    placed: usize = 0,

    pub const Object = struct {
        points: std.ArrayList(Vec) = .empty,
        faces: std.ArrayList(mesh.Triangle) = .empty,
        parts: std.ArrayList(Part) = .empty,
        /// Placed by another object, so not drawn for its own sake.
        used: bool = false,
    };
    pub const Part = struct { object: usize, at: Transform };

    const max_depth = 32;
    const max_placed = 1_000_000;

    pub fn place(s: *Scene, owner: usize, part: Part) Error!void {
        s.objects.items[part.object].used = true;
        try s.objects.items[owner].parts.append(s.arena, part);
    }

    pub fn drawUnused(s: *Scene, m: *Mesh) Error!void {
        for (s.objects.items, 0..) |o, i| if (!o.used) try s.draw(m, i, identity);
    }

    pub fn draw(s: *Scene, m: *Mesh, object: usize, at: Transform) Error!void {
        return s.descend(m, object, at, 0);
    }

    fn descend(s: *Scene, m: *Mesh, object: usize, at: Transform, depth: usize) Error!void {
        // An object inside itself ends here, and one that doubles at
        // every level ends at the count.
        if (depth > max_depth) return error.InvalidCad;
        s.placed += 1;
        if (s.placed > max_placed) return error.CadTooLarge;
        const o = &s.objects.items[object];
        if (o.faces.items.len > 0) {
            const base: u32 = @intCast(m.points.items.len);
            for (o.points.items) |p| _ = try m.point(apply(at, p));
            for (o.faces.items) |f| {
                var v = f.v;
                for (&v) |*i| {
                    if (i.* >= o.points.items.len) return error.InvalidCad;
                    i.* += base;
                }
                try m.triangle(v, f.color);
            }
        }
        for (o.parts.items) |part| try s.descend(m, part.object, compose(part.at, at), depth + 1);
    }
};

// XML

/// Just enough XML for model files: elements, attributes and text.
/// Namespace prefixes are dropped, and entities are left as written.
pub const Xml = struct {
    bytes: []const u8,
    at: usize = 0,

    pub const Tag = struct {
        name: []const u8,
        rest: []const u8,
        empty: bool,

        /// The value of the attribute called `name`, whatever its prefix.
        pub fn attr(t: Tag, name: []const u8) ?[]const u8 {
            var rest = t.rest;
            while (std.mem.findScalar(u8, rest, '=')) |eq| {
                const key = std.mem.trim(u8, rest[0..eq], space);
                const after = std.mem.trimStart(u8, rest[eq + 1 ..], space);
                if (after.len == 0 or (after[0] != '"' and after[0] != '\'')) return null;
                const end = std.mem.findScalarPos(u8, after, 1, after[0]) orelse return null;
                if (std.mem.eql(u8, local(key), name) and !std.mem.startsWith(u8, key, "xmlns")) return after[1..end];
                rest = after[end + 1 ..];
            }
            return null;
        }
    };
    pub const Event = union(enum) { open: Tag, close: []const u8, text: []const u8 };

    pub fn next(x: *Xml) Error!?Event {
        while (x.at < x.bytes.len) {
            const start = std.mem.findScalarPos(u8, x.bytes, x.at, '<') orelse x.bytes.len;
            const text = std.mem.trim(u8, x.bytes[x.at..start], space);
            x.at = start;
            if (text.len > 0) return .{ .text = text };
            if (start == x.bytes.len) return null;
            const rest = x.bytes[start..];
            if (std.mem.startsWith(u8, rest, "<!--")) {
                _ = try x.until(4, "-->");
            } else if (std.mem.startsWith(u8, rest, "<![CDATA[")) {
                return .{ .text = std.mem.trim(u8, try x.until(9, "]]>"), space) };
            } else if (std.mem.startsWith(u8, rest, "<?")) {
                _ = try x.until(2, "?>");
            } else if (std.mem.startsWith(u8, rest, "<!")) {
                _ = try x.until(2, ">");
            } else return try x.tag(rest);
        }
        return null;
    }

    /// Moves past `end`, returning what comes before it once `skip`
    /// bytes of opening are gone.
    fn until(x: *Xml, skip: usize, end: []const u8) Error![]const u8 {
        const from = x.at + skip;
        const at = std.mem.findPos(u8, x.bytes, from, end) orelse return error.InvalidCad;
        x.at = at + end.len;
        return x.bytes[from..at];
    }

    fn tag(x: *Xml, rest: []const u8) Error!Event {
        var quote: u8 = 0;
        const end = for (rest, 0..) |c, i| {
            if (quote != 0) {
                if (c == quote) quote = 0;
            } else if (c == '"' or c == '\'') {
                quote = c;
            } else if (c == '>') break i;
        } else return error.InvalidCad;
        x.at += end + 1;
        if (rest[1] == '/') return .{ .close = local(std.mem.trim(u8, rest[2..end], space)) };
        const empty = rest[end - 1] == '/';
        const body = rest[1 .. end - @intFromBool(empty)];
        const stop = std.mem.findAny(u8, body, space) orelse body.len;
        return .{ .open = .{ .name = local(body[0..stop]), .rest = body[stop..], .empty = empty } };
    }

    fn local(name: []const u8) []const u8 {
        return if (std.mem.findScalarLast(u8, name, ':')) |i| name[i + 1 ..] else name;
    }
};

// STL

/// How many facets a binary STL holds, or null if it isn't one. The
/// header is no guide, as plenty of binary files start with "solid".
fn binaryFacets(bytes: []const u8) ?usize {
    if (bytes.len < 84 + 50) return null;
    const n: u64 = std.mem.readInt(u32, bytes[80..84], .little);
    const size = 84 + 50 * n;
    if (n == 0 or size > bytes.len) return null;
    // An exact size is proof enough. With something after the facets,
    // the first few have to look like facets.
    for (0..@intCast(@min(n, 8))) |i| {
        const f = facet(bytes, i);
        for (f) |v| for (v) |c| if (!std.math.isFinite(c)) {
            if (size != bytes.len) return null;
        };
        const length = mesh.dot(f[0], f[0]);
        if (size != bytes.len and length != 0 and @abs(length - 1) > 0.01) return null;
    }
    return @intCast(n);
}

/// The normal and three corners of facet `i`.
fn facet(bytes: []const u8, i: usize) [4]Vec {
    const row = bytes[84 + 50 * i ..][0..48];
    var out: [4]Vec = undefined;
    for (0..12) |k| out[k / 3][k % 3] = @as(f32, @bitCast(std.mem.readInt(u32, row[4 * k ..][0..4], .little)));
    return out;
}

fn isAsciiStl(bytes: []const u8) bool {
    const text = std.mem.trimStart(u8, bytes[0..@min(bytes.len, 4096)], space ++ "\xef\xbb\xbf");
    if (!std.ascii.startsWithIgnoreCase(text, "solid")) return false;
    if (std.mem.findScalar(u8, text, 0) != null) return false;
    var it = std.mem.tokenizeAny(u8, text, space);
    while (it.next()) |word| if (std.ascii.eqlIgnoreCase(word, "facet"))
        return std.ascii.eqlIgnoreCase(it.next() orelse return false, "normal");
    return false;
}

fn parseStl(m: *Mesh, arena: Allocator, bytes: []const u8) Error!void {
    const n = binaryFacets(bytes) orelse return parseAsciiStl(m, arena, bytes);
    // Two programs keep a 15-bit colour in the attribute, in opposite
    // orders and with opposite meanings for the top bit. Materialise
    // is the one that says so in the header.
    var whole: ?Color = null;
    if (std.mem.find(u8, bytes[0..80], "COLOR=")) |i| {
        if (i + 9 <= 80) whole = bytes[i + 6 ..][0..3].*;
    }
    // Its header with every attribute zero means nobody set them, not
    // that every facet is black.
    const painted = for (0..n) |i| {
        if (attribute(bytes, i) != 0) break true;
    } else false;
    for (0..n) |i| {
        const f = facet(bytes, i);
        const a = attribute(bytes, i);
        var c = [3]u16{ a & 31, a >> 5 & 31, a >> 10 & 31 };
        var color = whole;
        if (painted and (a >> 15 == 1) == (whole == null)) {
            if (whole == null) std.mem.swap(u16, &c[0], &c[2]);
            color = .{ @intCast(c[0] * 255 / 31), @intCast(c[1] * 255 / 31), @intCast(c[2] * 255 / 31) };
        }
        const v = [3]u32{ try m.point(f[1]), try m.point(f[2]), try m.point(f[3]) };
        try m.triangle(v, color);
    }
}

fn attribute(bytes: []const u8, i: usize) u16 {
    return std.mem.readInt(u16, bytes[84 + 50 * i + 48 ..][0..2], .little);
}

fn parseAsciiStl(m: *Mesh, arena: Allocator, bytes: []const u8) Error!void {
    if (!isAsciiStl(bytes)) return error.InvalidCad;
    var cutter: Cutter = .{ .arena = arena };
    var loop: std.ArrayList(u32) = .empty;
    var lines = std.mem.tokenizeAny(u8, bytes, "\r\n");
    while (lines.next()) |line| {
        var it = words(line);
        while (it.next()) |word| {
            // What follows is the solid's name, which can be any words.
            if (std.ascii.endsWithIgnoreCase(word, "solid")) break;
            if (std.ascii.eqlIgnoreCase(word, "vertex")) {
                var p: Vec = undefined;
                if ((try numbers(&it, &p)).len < 3) return error.InvalidCad;
                try loop.append(arena, try m.point(p));
            } else if (std.ascii.eqlIgnoreCase(word, "endloop")) {
                if (loop.items.len < 3) return error.InvalidCad;
                try cutter.polygon(m, loop.items, null);
                loop.clearRetainingCapacity();
            }
        }
    }
    if (loop.items.len > 0) return error.InvalidCad;
}

// OBJ

const ObjWord = enum {
    // zig fmt: off
    v, vt, vn, vp, f, l, p, o, g, s, mg, usemtl, mtllib, usemap, maplib,
    bevel, c_interp, d_interp, lod, shadow_obj, trace_obj,
    cstype, deg, bmat, step, curv, curv2, surf, parm, trim, hole, scrv, sp,
    end, con, ctech, stech, fo,
    // zig fmt: on
};

/// OBJ has no magic, so every line near the top has to be one the
/// format defines, and there have to be corners and something using them.
fn isObj(bytes: []const u8) bool {
    const window = 1 << 16;
    const text = if (std.mem.startsWith(u8, bytes, "\xef\xbb\xbf")) bytes[3..] else bytes;
    const whole = text.len <= window;
    const last = std.mem.findScalarLast(u8, text[0..@min(text.len, window)], '\n') orelse 0;
    var lines: Lines = .init(if (whole) text else text[0..last]);
    var corners: usize = 0;
    var uses: usize = 0;
    var wrapped = false;
    while (lines.next()) |line| {
        var it = line;
        // The rest of a line ending in \ can't be checked on its own.
        const skip = wrapped;
        wrapped = std.mem.endsWith(u8, it.buffer, "\\");
        if (skip) continue;
        switch (std.meta.stringToEnum(ObjWord, it.next().?) orelse return false) {
            .v, .vn => |word| {
                var p: Vec = undefined;
                if ((numbers(&it, &p) catch return false).len < 3) return false;
                if (word == .v) corners += 1;
            },
            .f, .fo, .l => |word| {
                var n: usize = 0;
                while (it.next()) |ref| {
                    if (wrapped and it.peek() == null) break;
                    _ = objRef(ref, corners) orelse return false;
                    n += 1;
                }
                if (!wrapped and n < @as(usize, if (word == .l) 2 else 3)) return false;
                uses += 1;
            },
            .curv, .surf => uses += 1,
            else => {},
        }
    }
    return corners >= 2 and (uses > 0 or !whole);
}

/// The vertex a reference like 7, 7/1, 7//3 or -2/1/3 names, counting
/// from zero, with `seen` vertices before it.
fn objRef(ref: []const u8, seen: usize) ?u32 {
    const end = std.mem.findScalar(u8, ref, '/') orelse ref.len;
    const i = std.fmt.parseInt(i32, ref[0..end], 10) catch return null;
    if (i > 0) return @intCast(i - 1);
    const back: usize = @abs(i);
    return if (i == 0 or back > seen) null else @intCast(seen - back);
}

const ObjMaterial = struct {
    preview: mesh.Material = .{},
    color: ?Color = null,
    image: ?[]const u8 = null,
    directory: ?[]const u8 = null,
    texture: ?u32 = null,
};

fn unquote(name: []const u8) []const u8 {
    if (name.len >= 2 and name[0] == '"' and name[name.len - 1] == '"') return name[1 .. name.len - 1];
    return name;
}

/// Skip common map options without treating a filename with spaces as
/// several arguments. Unsupported maps still leave the diffuse colour.
fn diffuseMap(it: *Words) ?[]const u8 {
    while (it.peek()) |opt| {
        if (opt[0] != '-') return unquote(it.rest());
        _ = it.next();
        if (std.mem.eql(u8, opt, "-s") or std.mem.eql(u8, opt, "-o") or std.mem.eql(u8, opt, "-t")) {
            for (0..3) |_| {
                _ = number(it.peek() orelse return null) catch break;
                _ = it.next();
            }
        } else {
            _ = it.next() orelse return null;
            if (std.mem.eql(u8, opt, "-mm")) _ = it.next() orelse return null;
        }
    }
    return null;
}

const ObjMaterials = struct {
    arena: Allocator,
    entries: std.StringHashMapUnmanaged(ObjMaterial) = .empty,
    images: std.StringHashMapUnmanaged(?u32) = .empty,
    libraries: usize = 0,
    remaining: usize = 8 << 20,

    fn library(s: *ObjMaterials, m: *Mesh, path: []const u8) Error!bool {
        if (path.len == 0 or path.len > 4096 or s.libraries >= 32 or s.remaining == 0) return false;
        s.libraries += 1;
        const bytes = try m.asset(path) orelse return false;
        defer m.gpa.free(bytes);
        if (bytes.len > s.remaining) {
            s.remaining = 0;
            return true;
        }
        s.remaining -= bytes.len;
        try s.read(path, bytes);
        return true;
    }

    fn read(s: *ObjMaterials, path: []const u8, bytes: []const u8) Error!void {
        var lines: Lines = .init(std.mem.cutPrefix(u8, bytes, "\xef\xbb\xbf") orelse bytes);
        var current: ?*ObjMaterial = null;
        while (lines.next()) |line| {
            var it = line;
            const key = it.next().?;
            if (std.mem.eql(u8, key, "newmtl")) {
                current = null;
                if (s.entries.count() >= 65536) break;
                if (it.rest().len == 0) continue;
                const entry = try s.entries.getOrPut(s.arena, try s.arena.dupe(u8, it.rest()));
                entry.value_ptr.* = .{};
                current = entry.value_ptr;
                continue;
            }
            const material = current orelse continue;
            material.preview.mtl(key, it.rest());
            if (std.mem.eql(u8, key, "Kd")) {
                var c: Vec = undefined;
                const got = numbers(&it, &c) catch continue;
                if (got.len == 1) c = @splat(c[0]);
                if ((got.len == 1 or got.len == 3) and std.math.isFinite(c[0] + c[1] + c[2])) material.color = rgb(c, 1);
            } else if (std.mem.eql(u8, key, "map_Kd")) {
                const name = diffuseMap(&it) orelse continue;
                if (name.len == 0 or name.len > 4096 or std.fs.path.isAbsolute(name)) continue;
                // Keep the directory prefix borrowed from OBJ, not copied
                // once for every material in a potentially large library.
                material.image = try s.arena.dupe(u8, name);
                material.directory = std.fs.path.dirname(path);
            }
        }
    }

    fn texture(s: *ObjMaterials, m: *Mesh, material: ObjMaterial) Error!?u32 {
        const image = material.image orelse return null;
        var buf: [4096]u8 = undefined;
        const path = if (material.directory) |dir| std.fmt.bufPrint(&buf, "{s}/{s}", .{ dir, image }) catch return null else image;
        if (s.images.get(path)) |id| return id;
        if (s.images.count() >= 64) return null;
        const entry = try s.images.getOrPut(s.arena, try s.arena.dupe(u8, path));
        entry.value_ptr.* = null;
        const bytes = try m.asset(path) orelse return null;
        defer m.gpa.free(bytes);
        entry.value_ptr.* = m.addTexture(bytes) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => null, // Optional sidecar is malformed, too large or unsupported.
        };
        return entry.value_ptr.*;
    }
};

const ObjGroups = struct {
    arena: Allocator,
    object: ?[]const u8 = null,
    groups: std.StringHashMapUnmanaged([]const u8) = .empty,
    count: usize = 0,
    object_selected: bool = false,
    group_selected: bool = false,

    fn matches(m: *Mesh, id: []const u8, name: []const u8) bool {
        const wanted = m.pose.select orelse return true;
        return std.mem.eql(u8, wanted, id) or std.mem.eql(u8, wanted, name);
    }

    fn node(s: *ObjGroups, m: *Mesh, name: []const u8, group: bool) Error![]const u8 {
        if (s.count >= 65536) return error.CadTooLarge;
        s.count += 1;
        const id = try std.fmt.allocPrint(s.arena, "{c}:{d}", .{ @as(u8, if (group) 'g' else 'o'), s.count });
        try m.catalog.node(m.gpa, id, name, if (group) s.object else null);
        return id;
    }

    fn beginObject(s: *ObjGroups, m: *Mesh, name: []const u8) Error!void {
        s.groups = .empty;
        s.group_selected = false;
        s.object = if (name.len == 0) null else try s.node(m, name, false);
        s.object_selected = if (s.object) |id| matches(m, id, name) else false;
        m.catalog.use(s.object);
    }

    fn beginGroups(s: *ObjGroups, m: *Mesh, it: *Words) Error!void {
        s.group_selected = false;
        var first: ?[]const u8 = null;
        while (it.next()) |name| {
            const entry = try s.groups.getOrPut(s.arena, name);
            if (!entry.found_existing) entry.value_ptr.* = try s.node(m, name, true);
            const id = entry.value_ptr.*;
            if (first == null) first = id;
            if (matches(m, id, name)) s.group_selected = true;
        }
        // A face can belong to many groups, but a pick has one target.
        m.catalog.use(first orelse s.object);
    }
};

fn objUv(ref: []const u8, seen: usize, uv: []const ?[2]f64) ?[2]f64 {
    const slash = std.mem.findScalar(u8, ref, '/') orelse return null;
    const i = objRef(ref[slash + 1 ..], seen) orelse return null;
    return if (i < uv.len) uv[i] else null;
}

fn parseObj(m: *Mesh, arena: Allocator, raw: []const u8) Error!void {
    const bytes = try arena.dupe(u8, if (std.mem.startsWith(u8, raw, "\xef\xbb\xbf")) raw[3..] else raw);
    var from: usize = 0;
    while (std.mem.findScalarPos(u8, bytes, from, '\\')) |i| {
        from = i + 1;
        if (from < bytes.len and bytes[from] == '\r') from += 1;
        if (from < bytes.len and bytes[from] == '\n') from += 1;
        if (from > i + 1) @memset(bytes[i..from], ' ');
    }

    // Corners first, since some files use them before defining them.
    var paint: std.ArrayList(Vec) = .empty;
    var full: f64 = 1;
    var free_form = false;
    var materials: ObjMaterials = .{ .arena = arena };
    var coords: std.ArrayList(?[2]f64) = .empty;
    var lines: Lines = .init(bytes);
    while (lines.next()) |line| {
        var it = line;
        const word = it.next().?;
        if (std.mem.eql(u8, word, "surf") or std.mem.eql(u8, word, "curv")) free_form = true;
        if (std.mem.eql(u8, word, "mtllib")) {
            // Try a single path with spaces before the multi-library form.
            const path = unquote(it.rest());
            if (!try materials.library(m, path) and std.mem.findAny(u8, path, blank) != null) {
                while (it.next()) |part| _ = try materials.library(m, unquote(part));
            }
        } else if (std.mem.eql(u8, word, "vt")) {
            if (coords.items.len >= mesh.max_points) return error.CadTooLarge;
            // Bad coordinates leave an empty slot so later indices still work.
            try coords.append(arena, null);
            var uv: [2]f64 = @splat(0);
            const got = numbers(&it, &uv) catch continue;
            if (got.len > 0 and std.math.isFinite(uv[0]) and std.math.isFinite(uv[1]))
                coords.items[coords.items.len - 1] = .{ uv[0], 1 - uv[1] };
        }
        if (!std.mem.eql(u8, word, "v")) continue;
        var buf: [7]f64 = undefined;
        const got = try numbers(&it, &buf);
        if (got.len < 3) return error.InvalidCad;
        _ = try m.point(got[0..3].*);
        if (got.len >= 6) {
            const c = got[got.len - 3 ..][0..3].*;
            for (c) |x| full = @max(full, x);
            // Negative means these are normals, not colours.
            if (@min(c[0], @min(c[1], c[2])) >= 0) try paint.append(arena, c);
        }
    }
    const painted = paint.items.len > 0 and paint.items.len == m.points.items.len;
    if (full > 1) full = 255;

    var cutter: Cutter = .{ .arena = arena };
    var refs: std.ArrayList(u32) = .empty;
    var colors: std.ArrayList(?Color) = .empty;
    var seen: usize = 0;
    var seen_uv: usize = 0;
    var uv: std.ArrayList([2]f64) = .empty;
    var groups: ObjGroups = .{ .arena = arena };
    var fallback: ObjMaterial = .{};
    var material = &fallback;
    lines = .init(bytes);
    while (lines.next()) |line| {
        var it = line;
        const word = it.next().?;
        if (std.mem.eql(u8, word, "v")) seen += 1;
        if (std.mem.eql(u8, word, "vt")) seen_uv += 1;
        if (std.mem.eql(u8, word, "o")) try groups.beginObject(m, it.rest());
        if (std.mem.eql(u8, word, "g")) try groups.beginGroups(m, &it);
        if (std.mem.eql(u8, word, "usemtl")) material = materials.entries.getPtr(it.rest()) orelse &fallback;
        if (m.pose.select != null and !groups.object_selected and !groups.group_selected) continue;
        const face = std.mem.eql(u8, word, "f") or std.mem.eql(u8, word, "fo");
        if (!face and !std.mem.eql(u8, word, "l")) continue;
        if (face and material.image != null) {
            material.texture = try materials.texture(m, material.*);
            material.image = null; // Resolve each material at most once.
        }
        const texture = material.texture;
        refs.clearRetainingCapacity();
        colors.clearRetainingCapacity();
        uv.clearRetainingCapacity();
        while (it.next()) |ref| {
            if (refs.items.len >= mesh.max_points) return error.CadTooLarge;
            if (face and texture != null) {
                if (objUv(ref, seen_uv, coords.items)) |coord| try uv.append(arena, coord);
            }
            const i = objRef(ref, seen) orelse return error.InvalidCad;
            if (i >= m.points.items.len) return error.InvalidCad;
            try refs.append(arena, i);
            if (painted) try colors.append(arena, rgb(paint.items[i], full));
        }
        const color = material.color orelse blend(colors.items);
        if (face) {
            const start = m.triangles.items.len;
            try cutter.cut(m, .{
                .v = refs.items,
                .color = color,
                .mapping = if (texture != null and uv.items.len == refs.items.len) .{ .id = texture.?, .uv = uv.items } else null,
            });
            if (!std.meta.eql(material.preview, mesh.Material{})) {
                for (start..m.triangles.items.len) |i| try m.mapMaterial(i, material.preview, null);
            }
        } else for (1..@max(1, refs.items.len)) |i| {
            try m.line(refs.items[i - 1 ..][0..2].*, color);
        }
    }
    if (free_form and m.triangles.items.len == 0 and m.lines.items.len == 0) return error.UnsupportedCad;
}

// PLY

const Scalar = enum {
    i8,
    u8,
    i16,
    u16,
    i32,
    u32,
    f32,
    f64,

    fn named(name: []const u8) ?Scalar {
        const names: std.StaticStringMap(Scalar) = .initComptime(.{
            .{ "char", .i8 },   .{ "int8", .i8 },     .{ "uchar", .u8 },   .{ "uint8", .u8 },
            .{ "short", .i16 }, .{ "int16", .i16 },   .{ "ushort", .u16 }, .{ "uint16", .u16 },
            .{ "int", .i32 },   .{ "int32", .i32 },   .{ "uint", .u32 },   .{ "uint32", .u32 },
            .{ "float", .f32 }, .{ "float32", .f32 }, .{ "double", .f64 }, .{ "float64", .f64 },
        });
        return names.get(name);
    }

    fn Type(comptime s: Scalar) type {
        return switch (s) {
            .i8 => i8,
            .u8 => u8,
            .i16 => i16,
            .u16 => u16,
            .i32 => i32,
            .u32 => u32,
            .f32 => f32,
            .f64 => f64,
        };
    }

    /// What a colour channel of this type counts as full.
    fn full(s: Scalar) f64 {
        return switch (s) {
            .f32, .f64 => 1,
            .u16 => 65535,
            else => 255,
        };
    }
};

const Role = enum { skip, x, y, z, red, green, blue, from, to, corners };
const Property = struct { count: ?Scalar, kind: Scalar, role: Role };
const Element = struct {
    kind: enum { vertex, face, tristrips, edge, other },
    count: usize,
    properties: std.ArrayList(Property) = .empty,
};

const Body = struct {
    bytes: []const u8,
    at: usize = 0,
    format: enum { ascii, little, big },

    fn read(b: *Body, kind: Scalar) Error!f64 {
        if (b.format == .ascii) {
            const start = std.mem.findNonePos(u8, b.bytes, b.at, space) orelse return error.InvalidCad;
            const end = std.mem.findAnyPos(u8, b.bytes, start, space) orelse b.bytes.len;
            b.at = end;
            return number(b.bytes[start..end]);
        }
        const endian: std.builtin.Endian = if (b.format == .big) .big else .little;
        const rest = b.bytes[b.at..];
        switch (kind) {
            inline else => |k| {
                const T = k.Type();
                const Int = @Int(.unsigned, @bitSizeOf(T));
                if (rest.len < @sizeOf(T)) return error.InvalidCad;
                b.at += @sizeOf(T);
                const value: T = @bitCast(std.mem.readInt(Int, rest[0..@sizeOf(T)], endian));
                return if (@typeInfo(T) == .float) value else @floatFromInt(value);
            },
        }
    }
};

fn isPly(bytes: []const u8) bool {
    if (!std.mem.startsWith(u8, bytes, "ply\n") and !std.mem.startsWith(u8, bytes, "ply\r")) return false;
    return std.mem.find(u8, bytes[0..@min(bytes.len, 4096)], "format ") != null;
}

fn parsePly(m: *Mesh, arena: Allocator, bytes: []const u8) Error!void {
    if (!isPly(bytes)) return error.InvalidCad;
    var elements: std.ArrayList(Element) = .empty;
    var body: Body = .{ .bytes = bytes, .format = .ascii };
    var at: usize = 0;
    while (true) {
        const end = std.mem.findAnyPos(u8, bytes, at, "\r\n") orelse return error.InvalidCad;
        var it = words(bytes[at..end]);
        at = end + 1;
        if (bytes[end] == '\r' and at < bytes.len and bytes[at] == '\n') at += 1;
        const word = it.next() orelse continue;
        if (std.mem.eql(u8, word, "end_header")) break;
        if (std.mem.eql(u8, word, "format")) {
            const name = it.next() orelse return error.InvalidCad;
            body.format = if (std.mem.eql(u8, name, "ascii"))
                .ascii
            else if (std.mem.eql(u8, name, "binary_little_endian"))
                .little
            else if (std.mem.eql(u8, name, "binary_big_endian"))
                .big
            else
                return error.UnsupportedCad;
        } else if (std.mem.eql(u8, word, "element")) {
            const name = it.next() orelse return error.InvalidCad;
            const count = std.fmt.parseInt(u32, it.next() orelse return error.InvalidCad, 10) catch return error.InvalidCad;
            if (elements.items.len == 64) return error.CadTooLarge;
            try elements.append(arena, .{
                .kind = std.meta.stringToEnum(@FieldType(Element, "kind"), name) orelse .other,
                .count = count,
            });
        } else if (std.mem.eql(u8, word, "property")) {
            if (elements.items.len == 0) return error.InvalidCad;
            const e = &elements.items[elements.items.len - 1];
            if (e.properties.items.len == 512) return error.CadTooLarge;
            var kind = it.next() orelse return error.InvalidCad;
            var count: ?Scalar = null;
            if (std.mem.eql(u8, kind, "list")) {
                count = Scalar.named(it.next() orelse return error.InvalidCad) orelse return error.InvalidCad;
                kind = it.next() orelse return error.InvalidCad;
            }
            const role = plyRole(it.next() orelse return error.InvalidCad);
            try e.properties.append(arena, .{
                .count = count,
                .kind = Scalar.named(kind) orelse return error.InvalidCad,
                .role = if ((role == .corners) == (count != null)) role else .skip,
            });
        }
    }

    // Corners first, whatever order the elements come in.
    var reader: PlyReader = .{ .m = m, .arena = arena, .cutter = .{ .arena = arena }, .body = body };
    reader.body.at = at;
    for (elements.items) |e| {
        try reader.rows(e, e.kind == .vertex);
        if (e.kind == .vertex) break;
    } else return error.InvalidCad;
    reader.body.at = at;
    var uses = false;
    for (elements.items, 0..) |e, i| {
        // Nothing after the last element that draws needs reading.
        for (elements.items[i..]) |later| {
            if (later.kind != .vertex and later.kind != .other) break;
        } else break;
        const draws = e.kind != .vertex and e.kind != .other;
        uses = uses or (draws and e.count > 0);
        try reader.rows(e, draws);
    }
    // A point cloud, or splats: a good file, but no surface to show.
    if (!uses) return error.UnsupportedCad;
}

fn plyRole(name: []const u8) Role {
    const names: std.StaticStringMap(Role) = .initComptime(.{
        .{ "x", .x },                  .{ "y", .y },                 .{ "z", .z },
        .{ "red", .red },              .{ "green", .green },         .{ "blue", .blue },
        .{ "r", .red },                .{ "g", .green },             .{ "b", .blue },
        .{ "diffuse_red", .red },      .{ "diffuse_green", .green }, .{ "diffuse_blue", .blue },
        .{ "vertex1", .from },         .{ "vertex2", .to },          .{ "vertex_indices", .corners },
        .{ "vertex_index", .corners },
    });
    return names.get(name) orelse .skip;
}

const PlyReader = struct {
    m: *Mesh,
    arena: Allocator,
    cutter: Cutter,
    body: Body,
    colors: std.ArrayList(?Color) = .empty,
    corners: std.ArrayList(f64) = .empty,
    refs: std.ArrayList(u32) = .empty,
    shades: std.ArrayList(?Color) = .empty,

    /// Reads every row of `e`, and adds what they hold if `keep`.
    fn rows(r: *PlyReader, e: Element, keep: bool) Error!void {
        const properties = e.properties.items;
        // Rows without properties have no bytes to run out of.
        if (properties.len == 0) return;
        if (e.count > r.body.bytes.len - r.body.at) return error.InvalidCad;
        var has: std.EnumSet(Role) = .empty;
        var full: f64 = 255;
        for (properties) |p| {
            has.insert(p.role);
            if (p.role == .red) full = p.kind.full();
        }
        const colored = has.contains(.red) and has.contains(.green) and has.contains(.blue);
        if (keep and e.kind == .vertex and !(has.contains(.x) and has.contains(.y))) return error.InvalidCad;
        for (0..e.count) |_| {
            var values: std.EnumArray(Role, f64) = .initFill(0);
            r.corners.clearRetainingCapacity();
            for (properties) |p| {
                const kind = p.count orelse {
                    values.set(p.role, try r.body.read(p.kind));
                    continue;
                };
                const n = index(try r.body.read(kind)) orelse return error.InvalidCad;
                if (n > r.body.bytes.len - r.body.at) return error.InvalidCad;
                for (0..n) |_| {
                    const v = try r.body.read(p.kind);
                    if (keep and p.role == .corners) try r.corners.append(r.arena, v);
                }
            }
            if (!keep) continue;
            const color: ?Color = if (colored) rgb(.{ values.get(.red), values.get(.green), values.get(.blue) }, full) else null;
            switch (e.kind) {
                .vertex => {
                    _ = try r.m.point(.{ values.get(.x), values.get(.y), values.get(.z) });
                    if (colored) try r.colors.append(r.arena, color);
                },
                .face => {
                    r.refs.clearRetainingCapacity();
                    for (r.corners.items) |c| try r.refs.append(r.arena, index(c) orelse return error.InvalidCad);
                    try r.cutter.polygon(r.m, r.refs.items, color orelse try r.shade(r.refs.items));
                },
                .tristrips => try r.strips(),
                .edge => {
                    const v = [2]u32{
                        index(values.get(.from)) orelse return error.InvalidCad,
                        index(values.get(.to)) orelse return error.InvalidCad,
                    };
                    try r.m.line(v, color orelse try r.shade(&v));
                },
                .other => {},
            }
        }
    }

    fn shade(r: *PlyReader, v: []const u32) Error!?Color {
        if (r.colors.items.len == 0) return null;
        r.shades.clearRetainingCapacity();
        for (v) |i| {
            if (i >= r.colors.items.len) return error.InvalidCad;
            try r.shades.append(r.arena, r.colors.items[i]);
        }
        return blend(r.shades.items);
    }

    /// Strips end to end in one list, with -1 between them.
    fn strips(r: *PlyReader) Error!void {
        var start: usize = 0;
        for (r.corners.items, 0..) |c, i| {
            if (c == -1) {
                start = i + 1;
                continue;
            }
            if (i < start + 2) continue;
            var v: [3]u32 = undefined;
            for (&v, r.corners.items[i - 2 ..][0..3]) |*to, x| to.* = index(x) orelse return error.InvalidCad;
            if ((i - start) % 2 == 1) std.mem.swap(u32, &v[0], &v[1]);
            try r.m.triangle(v, try r.shade(&v));
        }
    }
};

// OFF

const OffHeader = struct { color: bool, normal: bool, flat: bool, lines: Lines, counts: [2]u32 };

/// The first word is OFF behind letters for what each vertex carries:
/// ST, C, N, 4 and n, in that order. Counts can share its line.
fn offHeader(bytes: []const u8) ?OffHeader {
    var lines: Lines = .init(if (std.mem.startsWith(u8, bytes, "\xef\xbb\xbf")) bytes[3..] else bytes);
    var it = lines.next() orelse return null;
    var word = std.mem.cutSuffix(u8, it.next().?, "OFF") orelse return null;
    if (std.mem.cutPrefix(u8, word, "ST")) |rest| word = rest;
    var out: OffHeader = .{ .color = false, .normal = false, .flat = true, .lines = lines, .counts = undefined };
    for (word) |c| switch (c) {
        'C' => out.color = true,
        'N' => out.normal = true,
        '4', 'n' => out.flat = false,
        else => return null,
    };
    if (it.peek() == null) it = out.lines.next() orelse return null;
    for (&out.counts) |*n| n.* = std.fmt.parseInt(u32, it.next() orelse return null, 10) catch return null;
    return out;
}

fn parseOff(m: *Mesh, arena: Allocator, bytes: []const u8) Error!void {
    var h = offHeader(bytes) orelse return error.InvalidCad;
    if (!h.flat) return error.UnsupportedCad;
    var colors: std.ArrayList(?Color) = .empty;
    for (0..h.counts[0]) |_| {
        var it = h.lines.next() orelse return error.InvalidCad;
        var p: Vec = undefined;
        if ((try numbers(&it, &p)).len < 3) return error.InvalidCad;
        _ = try m.point(p);
        if (!h.color) continue;
        var normal: Vec = undefined;
        if (h.normal) _ = try numbers(&it, &normal);
        try colors.append(arena, try offColor(&it));
    }
    var cutter: Cutter = .{ .arena = arena };
    var refs: std.ArrayList(u32) = .empty;
    var shades: std.ArrayList(?Color) = .empty;
    for (0..h.counts[1]) |_| {
        var it = h.lines.next() orelse return error.InvalidCad;
        const n = std.fmt.parseInt(u32, it.next().?, 10) catch return error.InvalidCad;
        refs.clearRetainingCapacity();
        shades.clearRetainingCapacity();
        for (0..n) |_| {
            const i = std.fmt.parseInt(u32, it.next() orelse return error.InvalidCad, 10) catch return error.InvalidCad;
            if (i >= m.points.items.len) return error.InvalidCad;
            try refs.append(arena, i);
            if (h.color) try shades.append(arena, colors.items[i]);
        }
        const color = try offColor(&it) orelse blend(shades.items);
        if (n == 2) try m.line(refs.items[0..2].*, color) else try cutter.polygon(m, refs.items, color);
    }
}

/// Whole numbers run to 255 and fractions to 1. A single number is a
/// place in a colour map nobody ships.
fn offColor(it: *Words) Error!?Color {
    const text = it.rest();
    var c: Vec = undefined;
    if ((try numbers(it, &c)).len < 3) return null;
    return rgb(c, if (std.mem.findAny(u8, text, ".eE") != null) 1 else 255);
}

// AMF

fn isAmf(bytes: []const u8) bool {
    const text = std.mem.trimStart(u8, bytes[0..@min(bytes.len, 4096)], space ++ "\xef\xbb\xbf");
    if (text.len == 0 or text[0] != '<') return false;
    var xml: Xml = .{ .bytes = text };
    const first = (xml.next() catch return false) orelse return false;
    return first == .open and std.ascii.eqlIgnoreCase(first.open.name, "amf");
}

/// Values AMF writes as elements of their own.
const AmfValue = enum { x, y, z, v1, v2, v3, r, g, b, deltax, deltay, deltaz, rx, ry, rz };
/// Elements that can own a colour, or hold values.
const AmfNode = enum { object, vertex, volume, triangle, material, constellation, instance, color };

fn parseAmf(m: *Mesh, arena: Allocator, bytes: []const u8) Error!void {
    if (!isAmf(bytes)) return error.InvalidCad;
    const Volume = struct { object: usize, first: usize, last: usize, material: []const u8 };
    const Instance = struct { owner: usize, id: []const u8, at: Transform };
    var scene: Scene = .{ .arena = arena };
    var ids: std.StringHashMapUnmanaged(usize) = .empty;
    var materials: std.StringHashMapUnmanaged(Color) = .empty;
    var volumes: std.ArrayList(Volume) = .empty;
    var instances: std.ArrayList(Instance) = .empty;
    var corners: std.ArrayList(?Color) = .empty;
    var values: std.EnumArray(AmfValue, f64) = .initFill(0);
    var colors: std.EnumArray(AmfNode, ?Color) = .initFill(null);
    var id: []const u8 = "";
    var wants: ?AmfValue = null;
    var whole = false;
    // Which of the elements above are open. An empty element is taken
    // as a close straight after its open.
    var open: std.EnumSet(AmfNode) = .empty;
    var xml: Xml = .{ .bytes = std.mem.trimStart(u8, bytes, space ++ "\xef\xbb\xbf") };
    while (try xml.next()) |event| {
        var closed: ?[]const u8 = null;
        switch (event) {
            .open => |tag| {
                wants = std.meta.stringToEnum(AmfValue, tag.name);
                if (wants) |w| values.set(w, std.math.nan(f64));
                if (std.meta.stringToEnum(AmfNode, tag.name)) |node| {
                    open.insert(node);
                    colors.set(node, null);
                    switch (node) {
                        .object, .constellation => {
                            try ids.put(arena, tag.attr("id") orelse "", scene.objects.items.len);
                            try scene.objects.append(arena, .{});
                            corners.clearRetainingCapacity();
                        },
                        .volume => {
                            if (!open.contains(.object)) return error.InvalidCad;
                            const at = scene.objects.items.len - 1;
                            const first = scene.objects.items[at].faces.items.len;
                            try volumes.append(arena, .{ .object = at, .first = first, .last = first, .material = tag.attr("materialid") orelse "" });
                        },
                        .material => id = tag.attr("id") orelse "",
                        .instance => {
                            id = tag.attr("objectid") orelse "";
                            for ([_]AmfValue{ .deltax, .deltay, .deltaz, .rx, .ry, .rz }) |v| values.set(v, 0);
                        },
                        .vertex => for ([_]AmfValue{ .x, .y, .z }) |v| values.set(v, std.math.nan(f64)),
                        .triangle => for ([_]AmfValue{ .v1, .v2, .v3 }) |v| values.set(v, std.math.nan(f64)),
                        .color => for ([_]AmfValue{ .r, .g, .b }) |v| values.set(v, std.math.nan(f64)),
                    }
                }
                if (tag.empty) closed = tag.name;
            },
            // A colour can be a formula, which leaves it unset.
            .text => |text| if (wants) |w| {
                values.set(w, std.fmt.parseFloat(f64, text) catch std.math.nan(f64));
                wants = null;
            },
            .close => |name| closed = name,
        }
        const name = closed orelse continue;
        wants = null;
        if (std.ascii.eqlIgnoreCase(name, "amf")) whole = true;
        const node = std.meta.stringToEnum(AmfNode, name) orelse continue;
        if (!open.contains(node)) return error.InvalidCad;
        open.remove(node);
        const inside = open.contains(.object) and scene.objects.items.len > 0;
        const object = if (scene.objects.items.len > 0) &scene.objects.items[scene.objects.items.len - 1] else undefined;
        switch (node) {
            .color => {
                const c: Vec = .{ values.get(.r), values.get(.g), values.get(.b) };
                if (std.math.isNan(c[0] + c[1] + c[2])) continue;
                for ([_]AmfNode{ .triangle, .vertex, .volume, .object, .material }) |owner| if (open.contains(owner)) {
                    colors.set(owner, rgb(c, 1));
                    break;
                };
            },
            .vertex => if (inside) {
                if (object.points.items.len >= mesh.max_points) return error.CadTooLarge;
                try object.points.append(arena, .{ values.get(.x), values.get(.y), values.get(.z) });
                try corners.append(arena, colors.get(.vertex));
            },
            .triangle => if (inside) {
                var v: [3]u32 = undefined;
                var shades: [3]?Color = undefined;
                for (&v, &shades, [_]AmfValue{ .v1, .v2, .v3 }) |*i, *shade, w| {
                    i.* = index(values.get(w)) orelse return error.InvalidCad;
                    shade.* = if (i.* < corners.items.len) corners.items[i.*] else null;
                }
                if (object.faces.items.len >= mesh.max_triangles) return error.CadTooLarge;
                try object.faces.append(arena, .{ .v = v, .color = colors.get(.triangle) orelse blend(&shades) });
            },
            .volume => if (inside) {
                const volume = &volumes.items[volumes.items.len - 1];
                // Badly nested tags can close a volume in another object.
                if (volume.object != scene.objects.items.len - 1) return error.InvalidCad;
                volume.last = object.faces.items.len;
                for (object.faces.items[volume.first..]) |*f| f.color = f.color orelse colors.get(.volume);
            },
            // Weaker than anything inside it, and stronger than a
            // material, which can come later in the file.
            .object => for (object.faces.items) |*f| {
                f.color = f.color orelse colors.get(.object);
            },
            .material => if (colors.get(.material)) |c| try materials.put(arena, id, c),
            .instance => if (open.contains(.constellation) and scene.objects.items.len > 0) {
                try instances.append(arena, .{ .owner = scene.objects.items.len - 1, .id = id, .at = turned(
                    .{ values.get(.rx), values.get(.ry), values.get(.rz) },
                    .{ values.get(.deltax), values.get(.deltay), values.get(.deltaz) },
                ) });
            },
            .constellation => {},
        }
    }
    if (!whole) return error.InvalidCad;
    for (volumes.items) |v| {
        const color = materials.get(v.material) orelse continue;
        for (scene.objects.items[v.object].faces.items[v.first..v.last]) |*f| f.color = f.color orelse color;
    }
    for (instances.items) |i| try scene.place(i.owner, .{ .object = ids.get(i.id) orelse return error.InvalidCad, .at = i.at });
    try scene.drawUnused(m);
}

/// A turn about x, then y, then z, in degrees, and then a move.
fn turned(degrees: Vec, move: Vec) Transform {
    var out = identity;
    for (degrees, 0..) |d, axis| {
        const c = @cos(std.math.degreesToRadians(d));
        const s = @sin(std.math.degreesToRadians(d));
        const j = (axis + 1) % 3;
        const k = (axis + 2) % 3;
        var step = identity;
        step[j * 3 + j] = c;
        step[j * 3 + k] = s;
        step[k * 3 + j] = -s;
        step[k * 3 + k] = c;
        out = compose(out, step);
    }
    out[9..12].* = move;
    return out;
}

const testing = std.testing;

fn testParse(bytes: []const u8, kind: Kind) !Mesh {
    try testing.expectEqual(kind, sniff(bytes).?);
    var m: Mesh = .init(testing.allocator);
    errdefer m.deinit();
    try parse(&m, bytes, kind);
    return m;
}

fn testFails(expected: Error, bytes: []const u8, kind: Kind) !void {
    var m: Mesh = .init(testing.allocator);
    defer m.deinit();
    try testing.expectError(expected, parse(&m, bytes, kind));
}

fn testArea(m: *const Mesh) f64 {
    var sum: f64 = 0;
    for (m.triangles.items) |t| {
        const p = m.points.items;
        const c = mesh.cross(mesh.sub(p[t.v[1]], p[t.v[0]]), mesh.sub(p[t.v[2]], p[t.v[0]]));
        sum += @sqrt(mesh.dot(c, c)) / 2;
    }
    return sum;
}

fn testStl(comptime header: []const u8, attributes: []const u16, tail: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(testing.allocator);
    try out.appendSlice(testing.allocator, header ++ @as([80 - header.len]u8, @splat(' ')));
    try out.appendSlice(testing.allocator, &std.mem.toBytes(std.mem.nativeToLittle(u32, @intCast(attributes.len))));
    for (attributes) |a| {
        for ([12]f32{ 0, 0, 1, 0, 0, 0, 2, 0, 0, 0, 2, 0 }) |f|
            try out.appendSlice(testing.allocator, &std.mem.toBytes(std.mem.nativeToLittle(u32, @bitCast(f))));
        try out.appendSlice(testing.allocator, &std.mem.toBytes(std.mem.nativeToLittle(u16, a)));
    }
    try out.appendSlice(testing.allocator, tail);
    return out.toOwnedSlice(testing.allocator);
}

test "a binary STL that starts with solid is still binary, with or without a tail" {
    for ([_][]const u8{ "", "trailing" }) |tail| {
        const bytes = try testStl("solid facet normal", &.{ 0, 0x8000 | 31 << 10, 31 }, tail);
        defer testing.allocator.free(bytes);
        var m = try testParse(bytes, .stl);
        defer m.deinit();
        try testing.expectEqual(@as(usize, 3), m.triangles.items.len);
        try testing.expectEqual(null, m.triangles.items[0].color);
        try testing.expectEqual(Color{ 255, 0, 0 }, m.triangles.items[1].color.?);
        // Without the valid bit, the attribute is somebody else's data.
        try testing.expectEqual(null, m.triangles.items[2].color);
        try testing.expectEqual(null, sniff(bytes[0..180]));
        try testFails(error.InvalidCad, bytes[0..180], .stl);
    }
}

test "Materialise STL colours come from the header or the facet" {
    const bytes = try testStl("COLOR=\x0a\x14\x1e\xff", &.{ 0x8000, 31 }, "");
    defer testing.allocator.free(bytes);
    var m = try testParse(bytes, .stl);
    defer m.deinit();
    try testing.expectEqual(Color{ 10, 20, 30 }, m.triangles.items[0].color.?);
    try testing.expectEqual(Color{ 255, 0, 0 }, m.triangles.items[1].color.?);

    const unset = try testStl("COLOR=\x0a\x14\x1e\xff", &.{ 0, 0 }, "");
    defer testing.allocator.free(unset);
    var n = try testParse(unset, .stl);
    defer n.deinit();
    try testing.expectEqual(Color{ 10, 20, 30 }, n.triangles.items[1].color.?);
}

test "an ASCII STL may be named after its own keywords" {
    var m = try testParse(
        \\solid a vertex 1 2
        \\ FACET NORMAL 0 0 1
        \\  outer loop
        \\   vertex 0 0 0
        \\   vertex 2.0e0 0 0
        \\   vertex 0 2 0
        \\  endloop
        \\ endfacet
        \\endsolid a vertex 1 2
    , .stl);
    defer m.deinit();
    try testing.expectEqual(@as(f64, 2), testArea(&m));
}

test "OBJ faces take every reference form, colours and line breaks" {
    var m = try testParse("# cube corner\r\nmtllib a.mtl\r\nv 0 0 0 1 0 0\r\nv 2 0 0 1 0 0\r\nv 2 2 0 1 0 0\r\nv 0 2 0 1 0 0 # last\r\n" ++
        "vt 0 0\r\nvn 0 0 1\r\ng top\r\nf 1/1 2/1/1 \\\r\n 3//1 -1\r\nl 1 2 -2\r\n", .obj);
    defer m.deinit();
    try testing.expectEqual(@as(usize, 2), m.triangles.items.len);
    try testing.expectEqual(@as(usize, 2), m.lines.items.len);
    try testing.expectEqual(@as(f64, 4), testArea(&m));
    try testing.expectEqual(Color{ 255, 0, 0 }, m.triangles.items[0].color.?);
    try testFails(error.InvalidCad, "v 0 0 0\nv 1 0 0\nf 1 2 -3\n", .obj);
    try testFails(error.InvalidCad, "v 0 0 0\nv 1 0 0\nf 1 2 0\n", .obj);
    try testFails(error.InvalidCad, "v 0 0 0\nv 1 0 0\nf 1 2 3\n", .obj);
}

test "OBJ groups have stable owners, reset on object changes and filter lines and faces" {
    const bytes =
        \\v 0 0 0
        \\v 0 1 0
        \\v 1 0 0
        \\o First part
        \\g outer cap
        \\f 1 2 3
        \\g inner
        \\l 1 2
        \\g outer
        \\f 3 2 1
        \\o Second
        \\f 1 2 3
        \\g outer
        \\l 1 2
    ;
    var m = try testParse(bytes, .obj);
    defer m.deinit();
    const nodes = m.catalog.nodes.items;
    try testing.expectEqual(6, nodes.len);
    try testing.expectEqualStrings(nodes[0].id, nodes[1].parent.?);
    try testing.expectEqualStrings(nodes[4].id, nodes[5].parent.?);
    try testing.expectEqual(1, m.triangles.items[0].owner.?);
    try testing.expectEqual(1, m.triangles.items[1].owner.?);
    try testing.expectEqual(4, m.triangles.items[2].owner.?);
    for ([_][]const u8{ "First part", nodes[1].id, "cap", "Second" }, [_]usize{ 2, 2, 1, 1 }, [_]usize{ 1, 0, 0, 1 }) |name, faces, lines| {
        var selected: Mesh = .init(testing.allocator);
        defer selected.deinit();
        selected.pose.select = name;
        try parse(&selected, bytes, .obj);
        try testing.expectEqual(faces, selected.triangles.items.len);
        try testing.expectEqual(lines, selected.lines.items.len);
        try testing.expectEqual(nodes.len, selected.catalog.nodes.items.len);
    }
}

test "OBJ maps concave corners from an MTL-relative texture and falls back to diffuse colours" {
    const Files = struct {
        fn load(_: *anyopaque, a: Allocator, path: []const u8) ?[]u8 {
            if (std.mem.eql(u8, path, "lib/colors.mtl")) return a.dupe(u8,
                \\newmtl painted panel
                \\Kd 1 0.5 0
                \\map_Kd -s 1 1 1 tile art.png
                \\newmtl broken
                \\Kd 0 1 0
                \\map_Kd broken.png
            ) catch null;
            if (std.mem.eql(u8, path, "lib/tile art.png")) return a.dupe(u8, "image") catch null;
            if (std.mem.eql(u8, path, "lib/broken.png")) return a.dupe(u8, "bad") catch null;
            return null;
        }
        fn decode(a: Allocator, bytes: []const u8) Error!mesh.Texture {
            if (!std.mem.eql(u8, bytes, "image")) return error.InvalidCad;
            return .{ .width = 1, .height = 1, .rgba = try a.dupe(u8, &.{ 0, 0, 255, 255 }) };
        }
    };
    var m: Mesh = .init(testing.allocator);
    defer m.deinit();
    m.assets = .{ .ctx = &m, .load = Files.load };
    m.decode_texture = Files.decode;
    try parse(&m,
        \\mtllib lib/colors.mtl
        \\v 0 0 0
        \\v 1 0 0
        \\v 1 1 0
        \\v 0.5 0.5 0
        \\v 0 1 0
        \\vt 1 0
        \\vt 0 0
        \\vt 1 1
        \\vt 0.5 0.5
        \\usemtl painted panel
        \\f 1/2 2/-4 3/3 4/-1 5/5
        \\vt 0 1
        \\f 1/1 2//2 3/3
        \\vt 1e30 0
        \\f 1/6 2/2 3/3
        \\usemtl broken
        \\f 1/1 2/2 3/3
    , .obj);
    try testing.expectEqual(6, m.triangles.items.len);
    try testing.expectEqual(1, m.textures.items.len);
    try testing.expectEqual(3, m.mappings.count());
    for (m.triangles.items[0..3], 0..) |tri, i| {
        const mapping = m.mappings.get(@intCast(i)).?;
        for (tri.v, mapping.uv) |idx, uv| {
            const p = m.points.items[idx];
            try testing.expectEqual([2]f64{ p[0], 1 - p[1] }, uv);
        }
    }
    try testing.expectEqual(Color{ 255, 128, 0 }, m.triangles.items[3].color.?);
    try testing.expectEqual(Color{ 0, 255, 0 }, m.triangles.items[5].color.?);
}

test "ordinary text isn't a mesh" {
    for ([_][]const u8{
        "",                               "v",                            "OFF",
        "OFF and on again\n1 2 3\n",      "solid advice about facets\n",  "ply\nwood\n",
        "v 1 2 3\nthen some prose\n",     "# notes\ng\no\ns\n",           "v 1 0 0\nv 0 1 0\nv 0 0 1\n",
        "f(x) = 1\n",                     "<html><amf/></html>",          "const std = @import(\"std\");\n",
        "v 1.0\nv 2.0\nv 3.0\nf 1 2 3\n", "solid\nfacet of the matter\n", "#include <v>\nint main() {}\n",
    }) |text| try testing.expectEqual(null, sniff(text));
}

test "a concave polygon keeps its notch, and a midpoint on an edge its place" {
    // An L, wound both ways, tilted out of any axis plane.
    for ([_][]const u8{ "f 1 2 3 4 5 6 7", "f 7 6 5 4 3 2 1" }) |face| {
        var buf: [256]u8 = undefined;
        const text = try std.fmt.bufPrint(&buf, "v 0 0 0\nv 2 0 0\nv 4 0 0\nv 4 1 1\nv 1 1 1\nv 1 3 3\nv 0 3 3\n{s}\n", .{face});
        var m = try testParse(text, .obj);
        defer m.deinit();
        try testing.expectApproxEqAbs(6 * @sqrt(2.0), testArea(&m), 1e-9);
        try testing.expectEqual(@as(usize, 5), m.triangles.items.len);
        // No triangle is flat, or the edge through the midpoint would
        // seem to have nothing on one side.
        for (m.triangles.items) |t| {
            const p = m.points.items;
            const c = mesh.cross(mesh.sub(p[t.v[1]], p[t.v[0]]), mesh.sub(p[t.v[2]], p[t.v[0]]));
            try testing.expect(mesh.dot(c, c) > 0.1);
        }
    }
}

test "repeated corners don't spoil a concave polygon" {
    var m = try testParse("v 0 0 0\nv 4 0 0\nv 4 0 0\nv 1 1 0\nv 1 1 0\nv 0 4 0\nv 0 4 0\nf 1 2 3 4 5 6 7\n", .obj);
    defer m.deinit();
    try testing.expectApproxEqAbs(4, testArea(&m), 1e-9);
}

test "a polygon that crosses itself still ends" {
    var m = try testParse("v 0 0 0\nv 2 2 0\nv 2 0 0\nv 0 2 0\nv 0 0 0\nf 1 2 3 4\nf 1 2 3 4 5\nf 1 1 1 1 1\n", .obj);
    defer m.deinit();
    try testing.expectEqual(@as(usize, 2 + 3 + 3), m.triangles.items.len);
}

test "PLY properties come in any order, type and endianness" {
    var m = try testParse("ply\r\nformat ascii 1.0\r\ncomment x\r\nelement face 1\r\nproperty uchar flags\r\n" ++
        "property list uchar int vertex_index\r\nelement vertex 4\r\nproperty uchar red\r\nproperty uchar green\r\nproperty uchar blue\r\n" ++
        "property double z\r\nproperty float y\r\nproperty float x\r\nelement edge 1\r\nproperty int vertex1\r\nproperty int vertex2\r\nend_header\r\n" ++
        "9 4 0 1 2 3\r\n0 0 255 5 0 0\r\n0 0 255 5 0 2\r\n0 0 255 5 2 2\r\n0 0 255 5 2 0\r\n0 2\r\n", .ply);
    defer m.deinit();
    try testing.expectEqual(@as(f64, 4), testArea(&m));
    try testing.expectEqual(Vec{ 2, 0, 5 }, m.points.items[1]);
    try testing.expectEqual(Color{ 0, 0, 255 }, m.triangles.items[1].color.?);
    try testing.expectEqual(@as(usize, 1), m.lines.items.len);

    // The first byte of data is a carriage return's value, which the
    // header's own line ending mustn't swallow.
    const header = "ply\nformat binary_big_endian 1.0\nelement vertex 3\nproperty short x\nproperty short y\nproperty short z\n" ++
        "element face 1\nproperty list uchar ushort vertex_indices\nproperty float red\nproperty float green\nproperty float blue\nend_header\n";
    const body = "\x0d\x00\x00\x00\x00\x00" ++ "\x0d\x02\x00\x00\x00\x00" ++ "\x0d\x00\x00\x02\xff\xff" ++
        "\x03\x00\x00\x00\x01\x00\x02" ++ "\x3f\x80\x00\x00\x00\x00\x00\x00\x3f\x80\x00\x00";
    var n = try testParse(header ++ body, .ply);
    defer n.deinit();
    try testing.expectEqual(Vec{ 0x0d00, 2, -1 }, n.points.items[2]);
    try testing.expectEqual(Color{ 255, 0, 255 }, n.triangles.items[0].color.?);
    for (0..body.len) |cut| try testFails(error.InvalidCad, (header ++ body)[0 .. header.len + cut], .ply);
}

test "PLY strips split at -1, and a point cloud says it's unsupported" {
    const head = "ply\nformat ascii 1.0\nelement vertex 4\nproperty float x\nproperty float y\nproperty float z\n";
    const points = "0 0 0\n1 0 0\n0 1 0\n1 1 0\n";
    var m = try testParse(head ++ "element tristrips 1\nproperty list int int vertex_indices\nend_header\n" ++ points ++ "8 0 1 2 3 -1 0 1 2\n", .ply);
    defer m.deinit();
    try testing.expectEqual(@as(usize, 3), m.triangles.items.len);
    try testing.expectEqual([3]u32{ 2, 1, 3 }, m.triangles.items[1].v);
    try testFails(error.UnsupportedCad, head ++ "end_header\n" ++ points, .ply);
}

test "OFF headers say what a vertex carries" {
    var m = try testParse("CNOFF # with normals\n\n4 2 0\n0 0 0 0 0 1 255 0 0 255\n1 0 0 0 0 1 255 0 0 255\n1 1 0 0 0 1 255 0 0 255\n0 1 0 0 0 1 255 0 0 255\n" ++
        "4 0 1 2 3\n3 0 1 2 0.0 1.0 0.0\n", .off);
    defer m.deinit();
    try testing.expectEqual(Color{ 255, 0, 0 }, m.triangles.items[0].color.?);
    try testing.expectEqual(Color{ 0, 255, 0 }, m.triangles.items[2].color.?);
    try testFails(error.UnsupportedCad, "4OFF 1 1 0\n0 0 0 1\n", .off);
    try testFails(error.InvalidCad, "OFF 4294967295 4294967295 0\n0 0 0\n", .off);
}

const test_amf =
    \\<?xml version="1.0"?><!-- a > b -->
    \\<amf unit="inch"><metadata type="name">x</metadata>
    \\<object id="1"><mesh><vertices>
    \\<vertex><coordinates><x>0</x><y>0</y><z>0</z></coordinates></vertex>
    \\<vertex><coordinates><x>2</x><y>0</y><z>0</z></coordinates></vertex>
    \\<vertex><coordinates><x>0</x><y>2</y><z>0</z></coordinates></vertex>
    \\<edge><v1>0</v1><v2>7</v2></edge></vertices>
    \\<volume materialid="m"><triangle><v1>0</v1><v2>1</v2><v3>2</v3></triangle>
    \\<triangle><color><r>0</r><g>1</g><b>0</b></color><v1>0</v1><v2>1</v2><v3>2</v3></triangle></volume>
    \\</mesh></object>
    \\<material id="m"><color><r>1</r><g>0</g><b>0</b></color></material>
    \\<constellation id="2"><instance objectid="1"><deltax>10</deltax><rz>90</rz></instance><instance objectid="1"/></constellation>
    \\</amf>
;

test "AMF places coloured objects through constellations" {
    var m = try testParse(test_amf, .amf);
    defer m.deinit();
    try testing.expectEqual(@as(usize, 4), m.triangles.items.len);
    try testing.expectEqual(Color{ 255, 0, 0 }, m.triangles.items[0].color.?);
    try testing.expectEqual(Color{ 0, 255, 0 }, m.triangles.items[1].color.?);
    // The far x corner, a quarter turn round and ten along.
    try testing.expectApproxEqAbs(10, m.points.items[1][0], 1e-9);
    try testing.expectApproxEqAbs(2, m.points.items[1][1], 1e-9);
    try testFails(error.InvalidCad, test_amf[0 .. test_amf.len - 8], .amf);
}

test "objects inside themselves or doubling for ever are refused" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var m: Mesh = .init(testing.allocator);
    defer m.deinit();
    var s: Scene = .{ .arena = arena_state.allocator() };
    for (0..30) |_| try s.objects.append(s.arena, .{});
    for (0..29) |i| for (0..2) |_| try s.place(i, .{ .object = i + 1, .at = identity });
    try testing.expectError(error.CadTooLarge, s.drawUnused(&m));
    s.objects.items[0].parts.items[0].object = 0;
    s.placed = 0;
    try testing.expectError(error.InvalidCad, s.draw(&m, 0, identity));
}
