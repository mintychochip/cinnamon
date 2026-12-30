//! Paint that isn't one colour: gradients resolved to something a pixel
//! can be looked up in, blend modes, and a verdict on what leaving a filter
//! out would cost. Patterns need the renderer to draw them, so they live
//! there.

const std = @import("std");
const xml = @import("svg_xml.zig");
const svg_path = @import("svg_path.zig");

const Error = xml.Error;
const Document = xml.Document;
const Matrix = svg_path.Matrix;
const Rect = svg_path.Rect;

const max_hrefs = 16;
const max_stops = 1024;
const steps = 1024;

/// The element a gradient or pattern takes its missing parts from.
pub fn follow(doc: *const Document, node: u32) Error!?u32 {
    const href = doc.tag(node).href() orelse return null;
    if (href.len == 0) return null;
    if (href[0] != '#') return error.UnsupportedSvg;
    return doc.definition(href[1..]);
}

/// An attribute, from this element or whichever it inherits from. The
/// bound also ends a loop of references.
pub fn attr(doc: *const Document, node: u32, key: []const u8) Error!?[]const u8 {
    var at = node;
    for (0..max_hrefs) |_| {
        if (doc.tag(at).get(key)) |v| return v;
        at = try follow(doc, at) orelse return null;
    }
    return null;
}

/// The first element in the chain with contents of the kind wanted.
pub fn holder(doc: *const Document, node: u32, stops: bool) Error!?u32 {
    var at = node;
    for (0..max_hrefs) |_| {
        var it = doc.children(at);
        while (it.next()) |child| {
            const e = doc.element(child);
            if (if (stops) e == .stop else !e.silent() and e != .chars) return at;
        }
        at = try follow(doc, at) orelse return null;
    }
    return null;
}

/// Whether `key` picks bounding-box units, given what its absence means.
pub fn boxUnits(raw: ?[]const u8, default: bool) Error!bool {
    const v = xml.trim(raw orelse return default);
    if (std.mem.eql(u8, v, "objectBoundingBox")) return true;
    if (std.mem.eql(u8, v, "userSpaceOnUse")) return false;
    return error.InvalidSvg;
}

pub const Gradient = struct {
    kind: enum { flat, linear, radial } = .flat,
    spread: enum { pad, reflect, repeat } = .pad,
    /// From canvas pixels to the gradient's own space.
    inverse: Matrix = .{},
    // Linear: start and direction over length squared. Radial: the focal
    // point, then the way from it to the centre, then both radii.
    x: f64 = 0,
    y: f64 = 0,
    dx: f64 = 0,
    dy: f64 = 0,
    r0: f64 = 0,
    dr: f64 = 0,
    /// Straight-alpha colours along the gradient.
    ramp: [steps][4]f32 = undefined,

    /// Set up `node`'s gradient for a shape with `box` drawn through
    /// `matrix`. False means it paints nothing and any fallback applies.
    pub fn resolve(self: *Gradient, doc: *const Document, node: u32, matrix: Matrix, box: Rect, viewport: [2]f64, font: f64) Error!bool {
        if (!try self.stops(doc, node)) return false;
        const boxed = try boxUnits(try attr(doc, node, "gradientUnits"), true);
        const vp: [2]f64 = if (boxed) .{ 1, 1 } else viewport;
        var to = matrix;
        if (boxed) {
            if (box.empty()) return false;
            to = to.mul(box.unit());
        }
        if (try attr(doc, node, "gradientTransform")) |raw| to = to.mul(try xml.parseTransform(raw, vp, font));
        self.inverse = to.inverse() orelse return false;
        self.spread = .pad;
        if (try attr(doc, node, "spreadMethod")) |raw| {
            const v = xml.trim(raw);
            if (std.mem.eql(u8, v, "reflect")) self.spread = .reflect else if (std.mem.eql(u8, v, "repeat")) self.spread = .repeat;
        }
        const lengths = Lengths{ .doc = doc, .node = node, .font = font };
        if (doc.element(node) == .linearGradient) {
            self.x = try lengths.get("x1", vp[0], 0);
            self.y = try lengths.get("y1", vp[1], 0);
            const dx = try lengths.get("x2", vp[0], 1) - self.x;
            const dy = try lengths.get("y2", vp[1], 0) - self.y;
            const len2 = dx * dx + dy * dy;
            self.kind = if (len2 > 0) .linear else .flat;
            self.dx = dx / len2;
            self.dy = dy / len2;
        } else {
            const diag = std.math.hypot(vp[0], vp[1]) / std.math.sqrt2;
            const cx = try lengths.get("cx", vp[0], 0.5);
            const cy = try lengths.get("cy", vp[1], 0.5);
            const r = try lengths.get("r", diag, 0.5);
            self.r0 = try lengths.get("fr", diag, 0);
            if (r < 0 or self.r0 < 0) return error.InvalidSvg;
            self.kind = if (r > 0) .radial else .flat;
            var dx = cx - (if (try attr(doc, node, "fx") != null) try lengths.get("fx", vp[0], 0) else cx);
            var dy = cy - (if (try attr(doc, node, "fy") != null) try lengths.get("fy", vp[1], 0) else cy);
            // A focal point outside the circle moves to its edge, just
            // short of it so the cone still covers the plane.
            const reach = std.math.hypot(dx, dy);
            if (reach > r * 0.999) {
                dx *= r * 0.999 / reach;
                dy *= r * 0.999 / reach;
            }
            self.x = cx - dx;
            self.y = cy - dy;
            self.dx = dx;
            self.dy = dy;
            self.dr = r - self.r0;
        }
        return true;
    }

    const Lengths = struct {
        doc: *const Document,
        node: u32,
        font: f64,

        /// `default` is a fraction of `ref`, as every default here is.
        fn get(self: Lengths, key: []const u8, ref: f64, default: f64) Error!f64 {
            return xml.parseLength(try attr(self.doc, self.node, key) orelse return default * ref, ref, self.font, false);
        }
    };

    fn stops(self: *Gradient, doc: *const Document, node: u32) Error!bool {
        const from = try holder(doc, node, true) orelse return false;
        var it = doc.children(from);
        var next: usize = 0; // first unfilled step
        var before: [4]f32 = undefined;
        var offset: f64 = 0;
        var count: usize = 0;
        while (it.next()) |child| {
            if (doc.element(child) != .stop) continue;
            const tag = doc.tag(child);
            const here = @max(offset, if (tag.get("offset")) |raw| try xml.parseAlpha(xml.trim(raw)) else 0);
            const color = try stopColor(doc, child);
            if (count == 0) before = color;
            count += 1;
            if (count > max_stops) return error.SvgTooLarge;
            while (next < steps) : (next += 1) {
                const t = (@as(f64, @floatFromInt(next)) + 0.5) / steps;
                if (t >= here) break;
                const k: f32 = if (here > offset) @floatCast((t - offset) / (here - offset)) else 0;
                for (&self.ramp[next], before, color) |*out, a, b| out.* = a + (b - a) * k;
            }
            before = color;
            offset = here;
        }
        for (self.ramp[next..]) |*step| step.* = before;
        return count > 0;
    }

    fn stopColor(doc: *const Document, node: u32) Error![4]f32 {
        const tag = doc.tag(node);
        var color: xml.Color = .{ .rgb = .{ 0, 0, 0 } };
        if (tag.property("stop-color")) |raw| {
            const v = xml.trim(raw);
            color = if (std.ascii.eqlIgnoreCase(v, "currentColor")) try currentColor(doc, node) else try xml.parseColor(v);
        }
        if (tag.property("stop-opacity")) |raw| color.alpha *= try xml.parseAlpha(xml.trim(raw));
        var out: [4]f32 = undefined;
        for (0..3) |k| out[k] = @as(f32, @floatFromInt(color.rgb[k])) / 255;
        out[3] = @floatCast(color.alpha);
        return out;
    }

    /// The straight-alpha colour at a canvas position.
    pub fn at(self: *const Gradient, x: f64, y: f64) [4]f32 {
        if (self.kind == .flat) return self.ramp[steps - 1];
        const p = self.inverse.apply(.{ .x = x, .y = y });
        const px = p.x - self.x;
        const py = p.y - self.y;
        var t = px * self.dx + py * self.dy;
        if (self.kind == .radial) {
            // The largest circle between the focal one and the outer one
            // that passes through the point.
            const a = self.dx * self.dx + self.dy * self.dy - self.dr * self.dr;
            const b = t + self.r0 * self.dr;
            const c = px * px + py * py - self.r0 * self.r0;
            if (@abs(a) < 1e-12) {
                t = c / (2 * b);
            } else {
                const root = @sqrt(@max(b * b - a * c, 0));
                t = @max((b + root) / a, (b - root) / a);
            }
        }
        if (!std.math.isFinite(t)) t = 0;
        switch (self.spread) {
            .pad => {},
            .repeat => t -= @floor(t),
            .reflect => t = 1 - @abs(@mod(t, 2) - 1),
        }
        return self.ramp[@intFromFloat(std.math.clamp(t * steps, 0, steps - 1))];
    }

    /// One straight-alpha colour for the whole ramp, for text drawn in
    /// terminal glyphs.
    pub fn average(self: *const Gradient) [4]f32 {
        if (self.kind == .flat) return self.ramp[steps - 1];
        var sum: [4]f32 = @splat(0);
        for (self.ramp) |c| {
            for (0..3) |k| sum[k] += c[k] * c[3];
            sum[3] += c[3];
        }
        if (sum[3] == 0) return sum;
        return .{ sum[0] / sum[3], sum[1] / sum[3], sum[2] / sum[3], sum[3] / steps };
    }
};

fn currentColor(doc: *const Document, node: u32) Error!xml.Color {
    var at = node;
    while (true) {
        if (doc.tag(at).property("color")) |raw| {
            const v = xml.trim(raw);
            const passes = for ([_][]const u8{ "inherit", "currentColor", "unset" }) |word| {
                if (std.ascii.eqlIgnoreCase(v, word)) break true;
            } else false;
            if (!passes) return if (std.ascii.eqlIgnoreCase(v, "initial")) .{ .rgb = .{ 0, 0, 0 } } else xml.parseColor(v);
        }
        if (at == 0) return .{ .rgb = .{ 0, 0, 0 } };
        at = doc.nodes.items[at].parent;
    }
}

// --- Blending ----------------------------------------------------------------

/// `mix-blend-mode`, less the ones that mix hue and saturation.
pub const Blend = enum {
    normal,
    multiply,
    screen,
    overlay,
    darken,
    lighten,
    @"color-dodge",
    @"color-burn",
    @"hard-light",
    @"soft-light",
    difference,
    exclusion,

    pub fn of(raw: []const u8) Blend {
        return std.meta.stringToEnum(Blend, xml.trim(raw)) orelse .normal;
    }

    /// Premultiplied `s` over premultiplied `b`.
    pub fn over(mode: Blend, s: [4]f32, b: [4]f32) [4]f32 {
        var out: [4]f32 = undefined;
        for (0..3) |k| {
            const both = s[3] * b[3];
            const mixed = if (both > 0) mode.mix(@min(b[k] / b[3], 1), @min(s[k] / s[3], 1)) else 0;
            out[k] = s[k] * (1 - b[3]) + b[k] * (1 - s[3]) + both * mixed;
        }
        out[3] = s[3] + b[3] * (1 - s[3]);
        return out;
    }

    fn mix(mode: Blend, b: f32, s: f32) f32 {
        return switch (mode) {
            .normal => s,
            .multiply => b * s,
            .screen => b + s - b * s,
            .overlay => Blend.mix(.@"hard-light", s, b),
            .darken => @min(b, s),
            .lighten => @max(b, s),
            .@"color-dodge" => if (b == 0) 0 else if (s >= 1) 1 else @min(1, b / (1 - s)),
            .@"color-burn" => if (b >= 1) 1 else if (s <= 0) 0 else 1 - @min(1, (1 - b) / s),
            .@"hard-light" => if (s <= 0.5) b * 2 * s else b + (2 * s - 1) - b * (2 * s - 1),
            .@"soft-light" => if (s <= 0.5)
                b - (1 - 2 * s) * b * (1 - b)
            else
                b + (2 * s - 1) * ((if (b <= 0.25) ((16 * b - 12) * b + 4) * b else @sqrt(b)) - b),
            .difference => @abs(b - s),
            .exclusion => b + s - 2 * b * s,
        };
    }
};

// --- Filters -----------------------------------------------------------------

/// What to do about a filter nobody here can run. Shadows, glows and blurs
/// sit around the picture, so drawing without them is honest; an element
/// that exists only to cast a shadow has nothing left to draw. A lone
/// colour matrix, which is how Cairo writes an alpha mask, is simple enough
/// to do. Whatever else really changes the picture is unsupported.
pub const Verdict = union(enum) { draw, hide, recolor: Recolor };

/// `feColorMatrix`, by rows of red, green, blue, alpha and a constant.
pub const Recolor = struct {
    m: [20]f32,
    /// Whether the arithmetic is on linear light, as filters default to.
    light: bool,

    /// A premultiplied pixel, recoloured.
    pub fn apply(self: *const Recolor, p: [4]f32) [4]f32 {
        var in: [5]f32 = .{ 0, 0, 0, p[3], 1 };
        if (p[3] > 0) for (in[0..3], p[0..3]) |*to, from| {
            const c = @min(from / p[3], 1);
            to.* = if (self.light) linear(c) else c;
        };
        var out: [4]f32 = undefined;
        for (&out, 0..) |*to, row| {
            var sum: f32 = 0;
            for (in, self.m[row * 5 ..][0..5]) |c, k| sum += c * k;
            to.* = std.math.clamp(sum, 0, 1);
        }
        for (out[0..3]) |*c| c.* = out[3] * if (self.light) encoded(c.*) else c.*;
        return out;
    }

    fn linear(c: f32) f32 {
        return if (c <= 0.04045) c / 12.92 else std.math.pow(f32, (c + 0.055) / 1.055, 2.4);
    }

    fn encoded(c: f32) f32 {
        return if (c <= 0.0031308) c * 12.92 else 1.055 * std.math.pow(f32, c, 1.0 / 2.4) - 0.055;
    }

    fn of(tag: xml.Tag, space: []const u8) Error!Recolor {
        var out: Recolor = .{ .m = @splat(0), .light = !std.ascii.eqlIgnoreCase(xml.trim(space), "sRGB") };
        for (0..4) |i| out.m[i * 6] = 1;
        var values: [20]f32 = undefined;
        var count: usize = 0;
        var rest = xml.trim(tag.get("values") orelse "");
        while (rest.len > 0) : (rest = xml.trim(rest)) {
            if (count == values.len) return error.InvalidSvg;
            values[count] = @floatCast(try svg_path.number(&rest));
            count += 1;
        }
        const kind = xml.trim(tag.get("type") orelse "matrix");
        const v: f32 = if (count > 0) values[0] else if (std.mem.eql(u8, kind, "saturate")) 1 else 0;
        const luma = [3]f32{ 0.213, 0.715, 0.072 };
        if (std.mem.eql(u8, kind, "matrix")) {
            if (count == 20) out.m = values else if (count != 0) return error.InvalidSvg;
        } else if (std.mem.eql(u8, kind, "saturate")) {
            for (0..3) |row| for (0..3) |col| {
                out.m[row * 5 + col] = luma[col] * (1 - v) + if (row == col) v else 0;
            };
        } else if (std.mem.eql(u8, kind, "luminanceToAlpha")) {
            out.m = @splat(0);
            out.m[15..18].* = luma;
        } else return error.UnsupportedSvg;
        return out;
    }
};

pub fn filter(doc: *const Document, raw: []const u8) Error!Verdict {
    var rest = xml.trim(raw);
    for ([_][]const u8{ "none", "inherit", "initial", "unset" }) |word| if (std.ascii.eqlIgnoreCase(rest, word)) return .draw;
    var verdict: Verdict = .draw;
    while (rest.len > 0) {
        if (try xml.parseUrl(rest)) |url| {
            rest = url.rest;
            const node = doc.definition(url.id) orelse continue;
            if (doc.element(node) == .filter) switch (try judge(doc, node)) {
                .draw => {},
                .hide => verdict = .hide,
                .recolor => |r| {
                    if (verdict == .recolor) return error.UnsupportedSvg;
                    if (verdict == .draw) verdict = .{ .recolor = r };
                },
            };
            continue;
        }
        const open = std.mem.indexOfScalar(u8, rest, '(') orelse return error.InvalidSvg;
        const name = rest[0..open];
        if (!std.ascii.eqlIgnoreCase(name, "blur") and !std.ascii.eqlIgnoreCase(name, "drop-shadow")) return error.UnsupportedSvg;
        var depth: usize = 0;
        const end = for (rest[open..], open..) |c, i| {
            if (c == '(') depth += 1;
            if (c == ')') depth -= 1;
            if (depth == 0) break i;
        } else return error.InvalidSvg;
        rest = xml.trim(rest[end + 1 ..]);
    }
    return verdict;
}

/// What an intermediate image holds, ordered by what wins when merged.
const Holds = enum(u2) {
    shadow,
    changed,
    graphic,

    fn with(a: Holds, b: Holds) Holds {
        return @fromBackingInt(@intCast(@max(@backingInt(a), @backingInt(b))));
    }
};

const Results = struct {
    names: [64][]const u8 = undefined,
    holds: [64]Holds = undefined,
    count: usize = 0,
    last: Holds = .graphic,

    fn input(self: *const Results, tag: xml.Tag, key: []const u8) Holds {
        const name = xml.trim(tag.get(key) orelse return self.last);
        if (std.mem.eql(u8, name, "SourceGraphic")) return .graphic;
        if (std.mem.eql(u8, name, "SourceAlpha")) return .shadow;
        var i = self.count;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, self.names[i], name)) return self.holds[i];
        }
        return self.last;
    }
};

fn judge(doc: *const Document, node: u32) Error!Verdict {
    const from = try holder(doc, node, false) orelse return .hide; // an empty filter shows nothing
    var results: Results = .{};
    var count: usize = 0;
    var it = doc.children(from);
    while (it.next()) |child| {
        if (doc.element(child).silent()) continue;
        const tag = doc.tag(child);
        const in = results.input(tag, "in");
        const is = struct {
            name: []const u8,
            fn any(self: @This(), names: []const []const u8) bool {
                for (names) |n| if (std.mem.eql(u8, self.name, n)) return true;
                return false;
            }
        }{ .name = tag.name };
        const held: Holds = if (is.any(&.{ "feGaussianBlur", "feDropShadow" }))
            in
        else if (is.any(&.{"feFlood"}))
            .shadow
        else if (is.any(&.{ "feOffset", "feColorMatrix", "feComponentTransfer", "feMorphology" }))
            (if (in == .shadow) .shadow else .changed)
        else if (is.any(&.{"feBlend"}))
            in.with(results.input(tag, "in2"))
        else if (is.any(&.{"feMerge"})) merged: {
            var all: Holds = .shadow;
            var layers = doc.children(child);
            while (layers.next()) |layer| {
                if (std.mem.eql(u8, doc.tag(layer).name, "feMergeNode")) all = all.with(results.input(doc.tag(layer), "in"));
            }
            break :merged all;
        } else if (is.any(&.{"feComposite"})) composed: {
            const in2 = results.input(tag, "in2");
            const op = xml.trim(tag.get("operator") orelse "over");
            if (std.mem.eql(u8, op, "over")) break :composed in.with(in2);
            if (std.mem.eql(u8, op, "in")) break :composed in;
            if (std.mem.eql(u8, op, "atop")) break :composed in2;
            break :composed if (in == .shadow and (in2 == .shadow or std.mem.eql(u8, op, "out"))) .shadow else .changed;
        } else return error.UnsupportedSvg;

        count += 1;
        if (count == 1 and held == .changed and is.any(&.{"feColorMatrix"})) {
            var rest = it;
            while (rest.next()) |more| {
                if (!doc.element(more).silent()) break;
            } else return .{ .recolor = try .of(tag, tag.property("color-interpolation-filters") orelse doc.tag(node).property("color-interpolation-filters") orelse "") };
        }
        results.last = held;
        if (tag.get("result")) |name| {
            if (results.count == results.names.len) return error.SvgTooLarge;
            results.names[results.count] = xml.trim(name);
            results.holds[results.count] = held;
            results.count += 1;
        }
    }
    return switch (results.last) {
        .graphic => .draw,
        .shadow => .hide,
        .changed => error.UnsupportedSvg,
    };
}

// --- Tests -----------------------------------------------------------------

const testing = std.testing;

fn withDocument(body: []const u8) !Document {
    const source = try std.fmt.allocPrint(testing.allocator, "<svg color='#0f0'>{s}</svg>", .{body});
    defer testing.allocator.free(source);
    var doc: Document = .{};
    errdefer doc.deinit(testing.allocator);
    // Borrowed slices have to outlive this helper.
    try doc.expanded.appendSlice(testing.allocator, source);
    const kept = doc.expanded;
    doc.expanded = .empty;
    errdefer {
        var k = kept;
        k.deinit(testing.allocator);
    }
    try doc.parse(testing.allocator, kept.items);
    doc.expanded = kept;
    return doc;
}

fn expectRamp(doc: *const Document, id: []const u8, points: []const struct { f64, f64, [4]f32 }) !void {
    var g: Gradient = .{};
    try testing.expect(try g.resolve(doc, doc.find(id).?, .{}, .{ .x0 = 0, .y0 = 0, .x1 = 100, .y1 = 50 }, .{ 200, 200 }, 16));
    for (points) |p| {
        const got = g.at(p[0], p[1]);
        for (got, p[2]) |a, b| testing.expectApproxEqAbs(b, a, 0.01) catch |err| {
            std.debug.print("{s} at {d},{d}: {any}\n", .{ id, p[0], p[1], got });
            return err;
        };
    }
}

test "gradients place stops, inherit and spread" {
    var doc = try withDocument(
        "<linearGradient id='base'><stop offset='0' stop-color='red'/><stop offset='50%' style='stop-color:blue;stop-opacity:.5'/>" ++
            "<stop offset='.5' stop-color='currentColor'/></linearGradient>" ++
            "<linearGradient id='down' xmlns:x='http://www.w3.org/1999/xlink' x:href='#base' gradientTransform='rotate(90)'/>" ++
            "<linearGradient id='user' href='#base' gradientUnits='userSpaceOnUse' x1='10' x2='30' spreadMethod='repeat'/>" ++
            "<linearGradient id='mirror' href='#user' spreadMethod='reflect'/>" ++
            "<radialGradient id='round' href='#base' gradientUnits='userSpaceOnUse' cx='50' cy='50' r='40'/>" ++
            "<radialGradient id='focal' href='#round' fx='30'/>" ++
            "<linearGradient id='loop' href='#loop'/><linearGradient id='dot' href='#base' x2='0'/>",
    );
    defer doc.deinit(testing.allocator);
    const red: [4]f32 = .{ 1, 0, 0, 1 };
    const green: [4]f32 = .{ 0, 1, 0, 1 };
    const between: [4]f32 = .{ 0.5, 0, 0.5, 0.75 };
    try expectRamp(&doc, "base", &.{ .{ -5, 0, red }, .{ 25, 40, between }, .{ 60, 0, green }, .{ 500, 0, green } });
    try expectRamp(&doc, "down", &.{ .{ 90, 0, red }, .{ 0, 12.5, between }, .{ 0, 40, green } });
    try expectRamp(&doc, "user", &.{ .{ 15, 0, between }, .{ 25, 0, green }, .{ 35, 0, between }, .{ -5, 0, between } });
    try expectRamp(&doc, "mirror", &.{ .{ 15, 0, between }, .{ 35, 0, green }, .{ 45, 0, between } });
    try expectRamp(&doc, "round", &.{ .{ 50, 50, red }, .{ 60, 50, between }, .{ 50, 90, green } });
    try expectRamp(&doc, "focal", &.{ .{ 30, 50, red }, .{ 45, 50, between }, .{ 25, 50, between }, .{ 70, 50, green } });
    try expectRamp(&doc, "dot", &.{.{ 0, 0, green }});
    var g: Gradient = .{};
    try testing.expect(!try g.resolve(&doc, doc.find("loop").?, .{}, .{ .x0 = 0, .y0 = 0, .x1 = 1, .y1 = 1 }, .{ 1, 1 }, 16));
    try testing.expect(!try g.resolve(&doc, doc.find("base").?, .{}, .{ .x0 = 0, .y0 = 3, .x1 = 9, .y1 = 3 }, .{ 1, 1 }, 16));
}

test "blending needs something underneath" {
    const s: [4]f32 = .{ 0.5, 0, 0, 0.5 };
    try testing.expectEqual(s, Blend.of(" multiply").over(s, @splat(0)));
    const out = Blend.of("multiply").over(s, .{ 0.5, 1, 0, 1 });
    try testing.expectApproxEqAbs(@as(f32, 0.5), out[0], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.5), out[1], 1e-6);
    try testing.expectEqual(Blend.normal, Blend.of("hue"));
}

test "filters are judged by what they leave of the picture" {
    var doc = try withDocument(
        "<filter id='figma'><feFlood flood-opacity='0' result='bg'/><feColorMatrix in='SourceAlpha' result='hard'/><feOffset dy='4'/>" ++
            "<feGaussianBlur stdDeviation='2'/><feComposite in2='hard' operator='out'/><feBlend in2='bg' result='shadow'/>" ++
            "<feBlend in='SourceGraphic' in2='shadow'/></filter>" ++
            "<filter id='cast'><feOffset in='SourceAlpha' dy='2' result='o'/><feGaussianBlur in='o'/><feColorMatrix/></filter>" ++
            "<filter id='gray'><feColorMatrix type='saturate' values='0'/></filter><filter id='two'><feColorMatrix/><feMorphology/></filter><filter id='noise'><feTurbulence/></filter>" ++
            "<filter id='merge'><feOffset dx='2'/><feGaussianBlur result='b'/><feMerge><feMergeNode in='b'/><feMergeNode in='SourceGraphic'/></feMerge></filter>",
    );
    defer doc.deinit(testing.allocator);
    for ([_][]const u8{ "none", "url(#figma)", "url(#merge)", "blur(2px) drop-shadow(0 0 1px rgb(1,2,3))", "url(#missing)" }) |v|
        try testing.expectEqual(.draw, try filter(&doc, v));
    try testing.expectEqual(.hide, try filter(&doc, "url(#cast)"));
    const gray = (try filter(&doc, "url(#gray)")).recolor.apply(.{ 0.5, 0, 0, 0.5 });
    try testing.expectApproxEqAbs(@as(f32, 0.25), gray[0], 0.005); // half-opaque, and 0.213 in linear light
    try testing.expectApproxEqAbs(gray[0], gray[2], 1e-6);
    for ([_][]const u8{ "url(#two)", "url(#noise)", "grayscale(1)", "url(x.svg#f)" }) |v|
        try testing.expectError(error.UnsupportedSvg, filter(&doc, v));
}
