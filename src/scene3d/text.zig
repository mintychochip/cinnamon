//! Simple TrueType outlines, even-odd strip tessellation and straight extrusion.
const std = @import("std");
const mesh = @import("mesh.zig");
const tt = @import("text_font.zig");
const Allocator = std.mem.Allocator;
const Point = tt.Point;
const invalid = error.InvalidOutline;

pub const Options = struct {
    file: []const u8,
    text: []const u8,
    size: f64 = 1,
    extrude: f64 = 0.1,
    resolution: usize = 6,
    spacing: f64 = 0,
    line_height: f64 = 1.2,
    @"align": enum { left, center, right } = .left,
};

fn mid(a: Point, b: Point) Point {
    return .{ .x = (a.x + b.x) / 2, .y = (a.y + b.y) / 2, .on = true };
}
const Segment = struct {
    lo: Point,
    hi: Point,
    fn at(s: Segment, y: f64) f64 {
        if (y == s.lo.y) return s.lo.x;
        if (y == s.hi.y) return s.hi.x;
        return s.lo.x + (s.hi.x - s.lo.x) * (y - s.lo.y) / (s.hi.y - s.lo.y);
    }
};
const Outline = struct {
    segments: std.ArrayList(Segment) = .empty,
    ys: std.ArrayList(f64) = .empty,
    a: Allocator,
    fn line(self: *Outline, p: Point, q: Point) !void {
        if (self.ys.items.len >= 2048) return error.GlyphTooComplex;
        try self.ys.append(self.a, p.y);
        if (p.y == q.y) return;
        try self.segments.append(self.a, if (p.y < q.y) .{ .lo = p, .hi = q } else .{ .lo = q, .hi = p });
    }
    fn contour(self: *Outline, c: []const Point, n: usize) !void {
        // Every off-curve point defines one arc. Consecutive controls
        // imply an on-curve midpoint, including across the closing seam.
        const before = self.segments.items.len;
        for (c, 0..) |p, i| {
            const next = c[(i + 1) % c.len];
            if (p.on) {
                if (next.on) try self.line(p, next);
                continue;
            }
            const prev = c[(i + c.len - 1) % c.len];
            const start = if (prev.on) prev else mid(prev, p);
            const end = if (next.on) next else mid(next, p);
            var last = start;
            const d: f64 = @floatFromInt(n);
            for (1..n + 1) |j| {
                // Integer Bernstein weights keep equal heights identical.
                const t: f64 = @floatFromInt(j);
                const s = d - t;
                const q = Point{
                    .x = (s * s * start.x + 2 * s * t * p.x + t * t * end.x) / (d * d),
                    .y = (s * s * start.y + 2 * s * t * p.y + t * t * end.y) / (d * d),
                    .on = true,
                };
                try self.line(last, q);
                last = q;
            }
        }
        if (self.segments.items.len == before) return invalid;
    }
};
const Crossing = struct {
    low: f64,
    high: f64,
    fn less(_: void, a: Crossing, b: Crossing) bool {
        return a.low < b.low or (a.low == b.low and a.high < b.high);
    }
};
const Row = struct {
    xs: []f64,
    base: u32 = 0,
    count: usize = 0,
    cursor: usize = 0,
    fn vertex(row: *Row, x: f64) !u32 {
        while (row.cursor < row.count and row.xs[row.cursor] < x) row.cursor += 1;
        if (row.cursor == row.count or row.xs[row.cursor] != x) return invalid;
        return row.base + 2 * @as(u32, @intCast(row.cursor));
    }
};
const Builder = struct {
    a: Allocator,
    vertices: std.ArrayList(mesh.Vec) = .empty,
    faces: std.ArrayList(mesh.Face) = .empty,
    work: usize = 16_000_000,
    fn face(self: *Builder, f: mesh.Face) !void {
        if (self.faces.items.len >= 400000) return error.TextTooLarge;
        try self.faces.append(self.a, try self.a.dupe(u32, f));
    }
    fn triangle(self: *Builder, a: u32, b: u32, c: u32) !void {
        try self.face(&.{ a + 1, b + 1, c + 1 });
        try self.face(&.{ c, b, a });
    }
    fn wall(self: *Builder, a: u32, b: u32) !void {
        try self.face(&.{ a, b, b + 1, a + 1 });
    }
    fn fill(self: *Builder, o: Outline, x: f64, y: f64, scale: f64, depth: f64) !void {
        const ys = o.ys.items;
        const edges = o.segments.items;
        if (ys.len * ys.len > self.work) return error.TextTooLarge;
        self.work -= ys.len * ys.len;
        std.mem.sort(f64, ys, {}, std.sort.asc(f64));
        const crosses = try o.a.alloc(Crossing, edges.len);
        var lower = Row{ .xs = try o.a.alloc(f64, edges.len) };
        var upper = Row{ .xs = try o.a.alloc(f64, edges.len) };
        // Horizontal cap edges internal to two strips cancel. The rest
        // need walls, as do both sloping sides of each filled interval.
        var horizontal: std.AutoHashMapUnmanaged(u32, bool) = .empty;
        for (ys, 0..) |height, i| {
            if (i > 0 and ys[i - 1] == height) continue;
            var count: usize = 0;
            for (edges) |e| if (e.lo.y <= height and e.hi.y >= height) {
                upper.xs[count] = e.at(height);
                count += 1;
            };
            std.mem.sort(f64, upper.xs[0..count], {}, std.sort.asc(f64));
            upper.count = 0;
            upper.cursor = 0;
            upper.base = @intCast(self.vertices.items.len);
            for (upper.xs[0..count]) |u| {
                if (upper.count != 0 and upper.xs[upper.count - 1] == u) continue;
                upper.xs[upper.count] = u;
                upper.count += 1;
                if (self.vertices.items.len >= 200000) return error.TextTooLarge;
                try self.vertices.appendSlice(self.a, &.{ .{ x + scale * u, y + scale * height, 0 }, .{ x + scale * u, y + scale * height, depth } });
            }
            if (i != 0) {
                count = 0;
                for (edges) |e| if (e.lo.y < height and e.hi.y >= height) {
                    crosses[count] = .{ .low = e.at(ys[i - 1]), .high = e.at(height) };
                    count += 1;
                };
                if (count % 2 != 0) return invalid;
                std.mem.sort(Crossing, crosses[0..count], {}, Crossing.less);
                // Even-odd pairs leave counters empty. Fan each trapezoid
                // across every intervening vertex to avoid T-junctions.
                lower.cursor = 0;
                for (0..count / 2) |j| {
                    const l = crosses[2 * j];
                    const r = crosses[2 * j + 1];
                    const bl = try lower.vertex(l.low);
                    const br = try lower.vertex(r.low);
                    const tl = try upper.vertex(l.high);
                    const tr = try upper.vertex(r.high);
                    if (bl == br and tl == tr) return invalid;
                    try self.wall(tl, bl);
                    try self.wall(br, tr);
                    var k = bl;
                    while (k < br) : (k += 2) {
                        try self.triangle(k, k + 2, tl);
                        if (!horizontal.remove(k)) try horizontal.put(o.a, k, true);
                    }
                    k = tl;
                    while (k < tr) : (k += 2) {
                        try self.triangle(br, k + 2, k);
                        try horizontal.put(o.a, k, false);
                    }
                }
            }
            std.mem.swap(Row, &lower, &upper);
        }
        var it = horizontal.iterator();
        while (it.next()) |entry| {
            const k = entry.key_ptr.*;
            if (entry.value_ptr.*) try self.wall(k, k + 2) else try self.wall(k + 2, k);
        }
    }
};

pub fn create(a: Allocator, font_bytes: []const u8, o: Options) !mesh.Mesh {
    if (o.text.len > 1024 or o.text.len == 0 or o.resolution == 0 or o.resolution > 32) return error.InvalidText;
    if (!(o.size > 0 and o.size <= 1e6 and o.extrude > 0 and o.extrude <= 1e6)) return error.InvalidText;
    if (!(o.line_height > 0 and o.line_height <= 100 and @abs(o.spacing) <= 100)) return error.InvalidText;
    const font = try tt.Font.init(font_bytes);
    const scale = o.size / font.units;
    var builder = Builder{ .a = a };
    var lines = std.mem.splitScalar(u8, o.text, '\n');
    var y: f64 = 0;
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    while (lines.next()) |line| {
        const first = builder.vertices.items.len;
        var x: f64 = 0;
        var it = (try std.unicode.Utf8View.init(line)).iterator();
        while (it.nextCodepoint()) |cp| {
            _ = scratch.reset(.retain_capacity);
            var outline = Outline{ .a = scratch.allocator() };
            const g = try font.glyph(outline.a, cp);
            for (g.contours) |c| try outline.contour(c, o.resolution);
            try builder.fill(outline, x, y, scale, o.extrude);
            x += g.advance * scale + o.size * o.spacing;
        }
        const width = x - o.size * o.spacing;
        const shift = switch (o.@"align") {
            .left => 0,
            .center => width / 2,
            .right => width,
        };
        for (builder.vertices.items[first..]) |*v| v[0] -= shift;
        y -= o.size * o.line_height;
    }
    if (builder.faces.items.len == 0) return error.EmptyText;
    return mesh.init(a, builder.vertices.items, builder.faces.items);
}

test "bad header" {
    try std.testing.expectError(error.InvalidFont, create(std.testing.allocator, "", .{ .file = "a.ttf", .text = "O" }));
}

test "even-odd nesting keeps island in counter, independent of winding" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var outline = Outline{ .a = a };
    for ([_]f64{ 5, 3, 1 }) |r| {
        try outline.contour(&.{
            .{ .x = -r, .y = -r, .on = true },
            .{ .x = r, .y = -r, .on = true },
            .{ .x = r, .y = r, .on = true },
            .{ .x = -r, .y = r, .on = true },
        }, 1);
    }
    var b = Builder{ .a = a };
    try b.fill(outline, 0, 0, 1, 1);
    const m = try mesh.init(a, b.vertices.items, b.faces.items);
    var area: f64 = 0;
    var corners: usize = 0;
    for (m.faces) |f| {
        corners += f.len;
        const p = m.vertices[f[0]];
        if (f.len != 3 or p[2] == 0) continue;
        const q = m.vertices[f[1]];
        const r = m.vertices[f[2]];
        const twice = (q[0] - p[0]) * (r[1] - p[1]) - (r[0] - p[0]) * (q[1] - p[1]);
        try std.testing.expect(twice > 0);
        area += twice / 2;
    }
    try std.testing.expectEqual(@as(f64, 100 - 36 + 4), area);
    try std.testing.expectEqual(m.edges.len * 2, corners);
}

test "all off-curve controls imply midpoints across the seam" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var outline = Outline{ .a = arena.allocator() };
    try outline.contour(&.{
        .{ .x = 0, .y = 0, .on = false },
        .{ .x = 4, .y = 0, .on = false },
        .{ .x = 4, .y = 4, .on = false },
        .{ .x = 0, .y = 4, .on = false },
    }, 2);
    try std.testing.expectEqual(8, outline.segments.items.len);
    try std.testing.expectEqual(Point{ .x = 0.5, .y = 0.5, .on = true }, outline.segments.items[0].lo);
}
