//! SVG path (`d`) and polyline/polygon (`points`) parsing, flattened to
//! straight edges in raw SVG coordinates for scanline rasterization, and
//! the boxes and matrices that place them.

const std = @import("std");

pub const Point = struct { x: f64, y: f64 };

pub const Edge = struct {
    a: Point,
    b: Point,
    /// True only for the implicit close of an unclosed subpath: it bounds
    /// the fill but is not stroked. An explicit `Z` (or polygon close) is
    /// a normal edge.
    fill_only: bool = false,
};

/// A vertex where a marker can go, with the path's direction arriving and
/// leaving. Directions aren't normalized, and are zero where there's none.
pub const Mark = struct {
    p: Point,
    in: Point = .{ .x = 0, .y = 0 },
    out: Point = .{ .x = 0, .y = 0 },
};

pub const Rect = struct {
    x0: f64,
    y0: f64,
    x1: f64,
    y1: f64,

    pub fn intersect(a: Rect, b: Rect) Rect {
        return .{
            .x0 = @max(a.x0, b.x0),
            .y0 = @max(a.y0, b.y0),
            .x1 = @min(a.x1, b.x1),
            .y1 = @min(a.y1, b.y1),
        };
    }

    /// Larger than any canvas and inside out, ready to be grown.
    pub const nothing: Rect = .{ .x0 = 1e30, .y0 = 1e30, .x1 = -1e30, .y1 = -1e30 };

    pub fn include(r: *Rect, p: Point) void {
        r.x0 = @min(r.x0, p.x);
        r.y0 = @min(r.y0, p.y);
        r.x1 = @max(r.x1, p.x);
        r.y1 = @max(r.y1, p.y);
    }

    pub fn empty(r: Rect) bool {
        return r.x1 <= r.x0 or r.y1 <= r.y0;
    }

    pub fn corners(r: Rect) [4]Point {
        return .{ .{ .x = r.x0, .y = r.y0 }, .{ .x = r.x1, .y = r.y0 }, .{ .x = r.x1, .y = r.y1 }, .{ .x = r.x0, .y = r.y1 } };
    }

    /// Map the unit square onto this box, as objectBoundingBox units do.
    pub fn unit(r: Rect) Matrix {
        return .{ .a = r.x1 - r.x0, .d = r.y1 - r.y0, .e = r.x0, .f = r.y0 };
    }
};

/// Affine transform; `a b` / `c d` follow SVG's matrix(a,b,c,d,e,f).
pub const Matrix = struct {
    a: f64 = 1,
    b: f64 = 0,
    c: f64 = 0,
    d: f64 = 1,
    e: f64 = 0,
    f: f64 = 0,

    pub fn mul(m: Matrix, n: Matrix) Matrix {
        return .{
            .a = m.a * n.a + m.c * n.b,
            .b = m.b * n.a + m.d * n.b,
            .c = m.a * n.c + m.c * n.d,
            .d = m.b * n.c + m.d * n.d,
            .e = m.a * n.e + m.c * n.f + m.e,
            .f = m.b * n.e + m.d * n.f + m.f,
        };
    }

    pub fn apply(m: Matrix, p: Point) Point {
        return .{ .x = m.a * p.x + m.c * p.y + m.e, .y = m.b * p.x + m.d * p.y + m.f };
    }

    pub fn delta(m: Matrix, p: Point) Point {
        return .{ .x = m.a * p.x + m.c * p.y, .y = m.b * p.x + m.d * p.y };
    }

    pub fn scale(m: Matrix) f64 {
        return @max(std.math.hypot(m.a, m.b), std.math.hypot(m.c, m.d));
    }

    /// Null when it flattens the plane, so nothing drawn through it shows.
    pub fn inverse(m: Matrix) ?Matrix {
        const det = m.a * m.d - m.b * m.c;
        if (!std.math.isFinite(det) or det == 0) return null;
        const out: Matrix = .{
            .a = m.d / det,
            .b = -m.b / det,
            .c = -m.c / det,
            .d = m.a / det,
            .e = (m.c * m.f - m.d * m.e) / det,
            .f = (m.b * m.e - m.a * m.f) / det,
        };
        return if (out.finite()) out else null;
    }

    /// Whether an upright box stays one.
    pub fn upright(m: Matrix) bool {
        return (m.b == 0 and m.c == 0) or (m.a == 0 and m.d == 0);
    }

    /// The upright box around a transformed one.
    pub fn bounds(m: Matrix, r: Rect) Rect {
        var out: Rect = .nothing;
        for (r.corners()) |p| out.include(m.apply(p));
        return out;
    }

    pub fn finite(m: Matrix) bool {
        inline for (.{ m.a, m.b, m.c, m.d, m.e, m.f }) |v|
            if (!std.math.isFinite(v)) return false;
        return true;
    }
};

const Error = error{ InvalidSvg, SvgTooLarge, OutOfMemory };

const max_edges = 1 << 17;
const max_magnitude: f64 = 1e9;

fn isWs(c: u8) bool {
    return switch (c) {
        ' ', '\t', '\r', '\n', 0x0c => true,
        else => false,
    };
}

fn skipWs(s: []const u8) []const u8 {
    var r = s;
    while (r.len > 0 and isWs(r[0])) r = r[1..];
    return r;
}

/// Skip whitespace and at most one comma, then whitespace again.
fn skipSep(s: []const u8) []const u8 {
    var r = skipWs(s);
    if (r.len > 0 and r[0] == ',') r = skipWs(r[1..]);
    return r;
}

/// Consume leading whitespace, an optional comma, and one SVG number,
/// leaving the suffix in `rest` — a unit (`10px`), a packed next number
/// (`10-20`, `10.5.5`), a command, and so on. An `e` not followed by an
/// exponent stays in the suffix, so `1em` reads as 1 with suffix `em`.
/// On error `rest` is unchanged.
pub fn number(rest: *[]const u8) error{InvalidSvg}!f64 {
    const s = skipSep(rest.*);
    var i: usize = 0;
    if (i < s.len and (s[i] == '+' or s[i] == '-')) i += 1;
    var digits: usize = 0;
    while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) digits += 1;
    if (i < s.len and s[i] == '.') {
        i += 1;
        while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) digits += 1;
    }
    if (digits == 0) return error.InvalidSvg;
    if (i < s.len and (s[i] == 'e' or s[i] == 'E')) {
        var j = i + 1;
        if (j < s.len and (s[j] == '+' or s[j] == '-')) j += 1;
        const exp_start = j;
        while (j < s.len and std.ascii.isDigit(s[j])) j += 1;
        if (j > exp_start) i = j;
    }
    // No real coordinate needs this many digits; parseFloat stays cheap.
    if (i > 1024) return error.InvalidSvg;
    const v = std.fmt.parseFloat(f64, s[0..i]) catch return error.InvalidSvg;
    if (!std.math.isFinite(v) or @abs(v) > max_magnitude) return error.InvalidSvg;
    rest.* = s[i..];
    return v;
}

fn eql(a: Point, b: Point) bool {
    return a.x == b.x and a.y == b.y;
}

/// Coordinates built by relative offsets can leave the safe range even
/// when each number was inside it.
fn checked(p: Point) Error!Point {
    if (!std.math.isFinite(p.x) or !std.math.isFinite(p.y) or
        @abs(p.x) > max_magnitude or @abs(p.y) > max_magnitude)
        return error.InvalidSvg;
    return p;
}

fn mid(a: Point, b: Point) Point {
    return .{ .x = (a.x + b.x) / 2, .y = (a.y + b.y) / 2 };
}

fn reflect(p: Point, about: Point) Point {
    return .{ .x = 2 * about.x - p.x, .y = 2 * about.y - p.y };
}

fn dist2ToSegment(p: Point, a: Point, b: Point) f64 {
    const dx = b.x - a.x;
    const dy = b.y - a.y;
    const len2 = dx * dx + dy * dy;
    const t = if (len2 == 0) 0 else std.math.clamp(((p.x - a.x) * dx + (p.y - a.y) * dy) / len2, 0, 1);
    const ex = p.x - (a.x + t * dx);
    const ey = p.y - (a.y + t * dy);
    return ex * ex + ey * ey;
}

/// The direction from `p` to the first of `others` that isn't on it: how a
/// curve sets off even when its nearest control point adds nothing.
fn away(p: Point, others: []const Point) ?Point {
    for (others) |q| if (!eql(p, q)) return .{ .x = q.x - p.x, .y = q.y - p.y };
    return null;
}

fn flip(p: Point) Point {
    return .{ .x = -p.x, .y = -p.y };
}

const Parser = struct {
    gpa: std.mem.Allocator,
    edges: *std.ArrayList(Edge),
    base: usize,
    rest: []const u8,
    tol: f64 = 0.25,
    cur: Point = .{ .x = 0, .y = 0 },
    start: Point = .{ .x = 0, .y = 0 },
    have: bool = false, // a moveto has happened
    open: bool = false, // a subpath is in progress (not yet closed)
    drew: bool = false, // the open subpath has at least one segment
    prev: enum { none, cubic, quad } = .none,
    prev_control: Point = .{ .x = 0, .y = 0 },
    marks: ?*std.ArrayList(Mark) = null,
    first_mark: usize = 0, // of the current subpath

    fn moveMark(self: *Parser, p: Point) Error!void {
        const marks = self.marks orelse return;
        self.first_mark = marks.items.len;
        try marks.append(self.gpa, .{ .p = p });
    }

    /// End a segment at `p`, having left the last vertex towards `out` and
    /// arrived here along `in`.
    fn mark(self: *Parser, p: Point, out: Point, in: Point) Error!void {
        const marks = self.marks orelse return;
        if (marks.items.len > 0) marks.items[marks.items.len - 1].out = out;
        try marks.append(self.gpa, .{ .p = p, .in = in });
    }

    /// Closing joins the ends, so both now see the corner there.
    fn closeMark(self: *Parser) Error!void {
        const marks = self.marks orelse return;
        const last = marks.items[marks.items.len - 1];
        const back = away(self.cur, &.{self.start}) orelse last.in;
        try self.mark(self.start, back, back);
        const first = &marks.items[self.first_mark];
        first.in = back;
        marks.items[marks.items.len - 1].out = first.out;
        self.first_mark = marks.items.len - 1;
    }

    fn add(self: *Parser, a: Point, b: Point, fill_only: bool) Error!void {
        if (self.edges.items.len - self.base >= max_edges) return error.SvgTooLarge;
        try self.edges.append(self.gpa, .{ .a = a, .b = b, .fill_only = fill_only });
    }

    /// Another argument tuple follows: a number, or a comma that must be
    /// followed by one (so a trailing comma fails in `number`).
    fn hasArgs(self: *Parser) bool {
        self.rest = skipWs(self.rest);
        if (self.rest.len == 0) return false;
        const c = self.rest[0];
        return std.ascii.isDigit(c) or c == '+' or c == '-' or c == '.' or c == ',';
    }

    fn coord(self: *Parser, relative: bool, origin: Point) Error!Point {
        const x = try number(&self.rest);
        const y = try number(&self.rest);
        return checked(if (relative)
            .{ .x = origin.x + x, .y = origin.y + y }
        else
            .{ .x = x, .y = y });
    }

    /// Arc flags are a single `0` or `1`, possibly packed against the
    /// neighbouring numbers (`A5 5 0 0110 10`).
    fn flag(self: *Parser) Error!bool {
        const s = skipSep(self.rest);
        if (s.len == 0 or (s[0] != '0' and s[0] != '1')) return error.InvalidSvg;
        self.rest = s[1..];
        return s[0] == '1';
    }

    fn closeImplicit(self: *Parser) Error!void {
        if (self.open and self.drew and !eql(self.cur, self.start))
            try self.add(self.cur, self.start, true);
        self.open = false;
        self.drew = false;
    }

    fn lineTo(self: *Parser, p: Point) Error!void {
        try self.add(self.cur, p, false);
        const d: Point = .{ .x = p.x - self.cur.x, .y = p.y - self.cur.y };
        try self.mark(p, d, d);
        self.cur = p;
        self.drew = true;
    }

    fn cubic(self: *Parser, p0: Point, p1: Point, p2: Point, p3: Point, depth: u8) Error!void {
        // Distance to the chord *segment*, not its line: a collinear
        // curve whose controls shoot past the endpoints still excursions
        // that a stroke must show. The true curve stays within 3/4 of
        // the larger control distance, so this is conservative.
        const tol2 = self.tol * self.tol;
        if (depth >= 20 or (dist2ToSegment(p1, p0, p3) <= tol2 and dist2ToSegment(p2, p0, p3) <= tol2)) {
            try self.add(p0, p3, false);
            return;
        }
        const a = mid(p0, p1);
        const b = mid(p1, p2);
        const c = mid(p2, p3);
        const d = mid(a, b);
        const e = mid(b, c);
        const f = mid(d, e);
        try self.cubic(p0, a, d, f, depth + 1);
        try self.cubic(f, e, c, p3, depth + 1);
    }

    fn cubicTo(self: *Parser, c1: Point, c2: Point, end: Point) Error!void {
        try self.cubic(self.cur, c1, c2, end, 0);
        const none: Point = .{ .x = 0, .y = 0 };
        try self.mark(end, away(self.cur, &.{ c1, c2, end }) orelse none, flip(away(end, &.{ c2, c1, self.cur }) orelse none));
        self.cur = end;
        self.drew = true;
    }

    fn quadTo(self: *Parser, q: Point, end: Point) Error!void {
        const p0 = self.cur;
        const c1: Point = .{ .x = p0.x + 2.0 / 3.0 * (q.x - p0.x), .y = p0.y + 2.0 / 3.0 * (q.y - p0.y) };
        const c2: Point = .{ .x = end.x + 2.0 / 3.0 * (q.x - end.x), .y = end.y + 2.0 / 3.0 * (q.y - end.y) };
        try self.cubicTo(c1, c2, end);
    }

    /// Elliptical arc, endpoint-to-center conversion per SVG 1.1 F.6.5.
    fn arcTo(self: *Parser, rx_in: f64, ry_in: f64, rot_deg: f64, large: bool, sweep: bool, end: Point) Error!void {
        const p0 = self.cur;
        if (eql(p0, end)) return; // F.6.2: omitted entirely
        var rx = @abs(rx_in);
        var ry = @abs(ry_in);
        if (rx == 0 or ry == 0) return self.lineTo(end);

        const phi = @mod(rot_deg, 360) * std.math.pi / 180;
        const cos = @cos(phi);
        const sin = @sin(phi);
        const dx = (p0.x - end.x) / 2;
        const dy = (p0.y - end.y) / 2;
        const x1 = cos * dx + sin * dy; // start, in ellipse space
        const y1 = -sin * dx + cos * dy;
        const root = std.math.hypot(x1 / rx, y1 / ry);
        if (root > 1) {
            rx *= root; // radii too small to reach: scale up uniformly
            ry *= root;
        }
        if (!std.math.isFinite(rx) or !std.math.isFinite(ry)) return error.InvalidSvg;

        const num = rx * rx * ry * ry - rx * rx * y1 * y1 - ry * ry * x1 * x1;
        const den = rx * rx * y1 * y1 + ry * ry * x1 * x1;
        if (!std.math.isFinite(num) or den == 0) return error.InvalidSvg;
        var co = @sqrt(@max(num / den, 0));
        if (large == sweep) co = -co;
        const cxp = co * rx * y1 / ry;
        const cyp = -co * ry * x1 / rx;
        const cx = cos * cxp - sin * cyp + (p0.x + end.x) / 2;
        const cy = sin * cxp + cos * cyp + (p0.y + end.y) / 2;
        if (!std.math.isFinite(cx) or !std.math.isFinite(cy)) return error.InvalidSvg;

        const a0 = std.math.atan2((y1 - cyp) / ry, (x1 - cxp) / rx);
        const a1 = std.math.atan2((-y1 - cyp) / ry, (-x1 - cxp) / rx);
        var delta = a1 - a0;
        if (delta == 0 and large) {
            // Endpoints so close against huge radii that the angles
            // rounded together; the large arc is essentially the ellipse.
            delta = if (sweep) 2 * std.math.pi else -2 * std.math.pi;
        } else if (sweep and delta < 0) {
            delta += 2 * std.math.pi;
        } else if (!sweep and delta > 0) {
            delta -= 2 * std.math.pi;
        }

        // Chord error r(1-cos(step/2)) <= tol, written with asin so a
        // tiny tol/r keeps its precision; never coarser than a quadrant.
        const r = @max(rx, ry);
        const step = @min(4 * std.math.asin(@min(1, @sqrt(self.tol / (2 * r)))), std.math.pi / 2.0);
        if (step == 0) return error.SvgTooLarge;
        const nf = @ceil(@abs(delta) / step);
        if (!std.math.isFinite(nf) or nf > max_edges) return error.SvgTooLarge;
        const n: usize = @max(1, @as(usize, @intFromFloat(nf)));

        var prev_pt = p0;
        for (1..n + 1) |i| {
            const p = if (i == n) end else blk: {
                const t = a0 + delta * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n));
                const ex = rx * @cos(t);
                const ey = ry * @sin(t);
                const q: Point = .{ .x = cx + cos * ex - sin * ey, .y = cy + sin * ex + cos * ey };
                if (!std.math.isFinite(q.x) or !std.math.isFinite(q.y)) return error.InvalidSvg;
                break :blk q;
            };
            try self.add(prev_pt, p, false);
            prev_pt = p;
        }
        if (self.marks != null) {
            const turn: f64 = if (sweep) 1 else -1;
            var ends: [2]Point = undefined;
            for ([_]f64{ a0, a0 + delta }, &ends) |t, *d| {
                const ex = -rx * @sin(t) * turn;
                const ey = ry * @cos(t) * turn;
                d.* = .{ .x = cos * ex - sin * ey, .y = sin * ex + cos * ey };
            }
            try self.mark(end, ends[0], ends[1]);
        }
        self.cur = end;
        self.drew = true;
    }
};

/// Parse a path `d` attribute, appending edges to `edges`. Curves are
/// flattened so they stay within about `tolerance` raw units of the true
/// curve. An empty path appends nothing. On error `edges` is restored to
/// its original length. `marks`, when there, gets every vertex too.
pub fn path(gpa: std.mem.Allocator, edges: *std.ArrayList(Edge), marks: ?*std.ArrayList(Mark), d: []const u8, tolerance: f64) !void {
    var p: Parser = .{
        .gpa = gpa,
        .edges = edges,
        .base = edges.items.len,
        .rest = d,
        .marks = marks,
        .tol = if (std.math.isFinite(tolerance) and tolerance > 0) @min(tolerance, 1e12) else 0.25,
    };
    errdefer edges.shrinkRetainingCapacity(p.base);

    while (true) {
        p.rest = skipWs(p.rest);
        if (p.rest.len == 0) break;
        const c = p.rest[0];
        const rel = std.ascii.isLower(c);
        const cmd = std.ascii.toUpper(c);
        switch (cmd) {
            'M', 'L', 'H', 'V', 'Z', 'C', 'S', 'Q', 'T', 'A' => {},
            else => return error.InvalidSvg,
        }
        if (!p.have and cmd != 'M') return error.InvalidSvg;
        p.rest = p.rest[1..];
        if (cmd == 'Z') {
            if (p.open) {
                try p.closeMark();
                if (p.drew and !eql(p.cur, p.start)) try p.add(p.cur, p.start, false);
                p.cur = p.start;
                p.open = false;
                p.drew = false;
            }
            p.prev = .none;
            continue;
        }
        // A command's first argument takes no leading comma.
        p.rest = skipWs(p.rest);
        if (p.rest.len > 0 and p.rest[0] == ',') return error.InvalidSvg;

        var first = true;
        while (true) : (first = false) {
            if (cmd == 'M' and first) {
                // Relative to the old current point (the origin at first).
                const pt = try p.coord(rel, p.cur);
                try p.closeImplicit();
                p.cur = pt;
                p.start = pt;
                try p.moveMark(pt);
                p.have = true;
                p.open = true;
                p.prev = .none;
            } else {
                // Drawing after Z begins a new subpath where it closed.
                if (!p.open) {
                    p.start = p.cur;
                    p.open = true;
                    p.drew = false;
                }
                const o = p.cur; // all of a tuple is relative to this
                switch (cmd) {
                    'M', 'L' => { // repeated moveto tuples are linetos
                        try p.lineTo(try p.coord(rel, o));
                        p.prev = .none;
                    },
                    'H' => {
                        const v = try number(&p.rest);
                        try p.lineTo(try checked(.{ .x = if (rel) o.x + v else v, .y = o.y }));
                        p.prev = .none;
                    },
                    'V' => {
                        const v = try number(&p.rest);
                        try p.lineTo(try checked(.{ .x = o.x, .y = if (rel) o.y + v else v }));
                        p.prev = .none;
                    },
                    'C' => {
                        const c1 = try p.coord(rel, o);
                        const c2 = try p.coord(rel, o);
                        const end = try p.coord(rel, o);
                        try p.cubicTo(c1, c2, end);
                        p.prev = .cubic;
                        p.prev_control = c2;
                    },
                    'S' => {
                        const c1 = if (p.prev == .cubic) reflect(p.prev_control, o) else o;
                        const c2 = try p.coord(rel, o);
                        const end = try p.coord(rel, o);
                        try p.cubicTo(c1, c2, end);
                        p.prev = .cubic;
                        p.prev_control = c2;
                    },
                    'Q' => {
                        const q = try p.coord(rel, o);
                        const end = try p.coord(rel, o);
                        try p.quadTo(q, end);
                        p.prev = .quad;
                        p.prev_control = q;
                    },
                    'T' => {
                        const q = if (p.prev == .quad) reflect(p.prev_control, o) else o;
                        const end = try p.coord(rel, o);
                        try p.quadTo(q, end);
                        p.prev = .quad;
                        p.prev_control = q;
                    },
                    'A' => {
                        const rx = try number(&p.rest);
                        const ry = try number(&p.rest);
                        const rot = try number(&p.rest);
                        const large = try p.flag();
                        const sweep = try p.flag();
                        const end = try p.coord(rel, o);
                        try p.arcTo(rx, ry, rot, large, sweep, end);
                        p.prev = .none;
                    },
                    else => unreachable,
                }
            }
            if (!p.hasArgs()) break;
        }
    }
    try p.closeImplicit();
}

/// Parse polyline/polygon `points`, appending edges to `edges`. A polygon
/// (`closed`) strokes its closing edge; a polyline's fill-only close
/// still bounds its fill, as SVG requires. Empty or single-point lists
/// append nothing. On error `edges` is restored to its original length.
pub fn poly(gpa: std.mem.Allocator, edges: *std.ArrayList(Edge), marks: ?*std.ArrayList(Mark), points: []const u8, closed: bool) !void {
    var p: Parser = .{ .marks = marks, .gpa = gpa, .edges = edges, .base = edges.items.len, .rest = points };
    errdefer edges.shrinkRetainingCapacity(p.base);

    p.rest = skipWs(p.rest);
    if (p.rest.len == 0) return;
    if (p.rest[0] == ',') return error.InvalidSvg;
    const origin: Point = .{ .x = 0, .y = 0 };
    const first = try p.coord(false, origin);
    try p.moveMark(first);
    var prev_pt = first;
    var count: usize = 1;
    while (p.hasArgs()) {
        const pt = try p.coord(false, origin);
        try p.add(prev_pt, pt, false);
        const d: Point = .{ .x = pt.x - prev_pt.x, .y = pt.y - prev_pt.y };
        try p.mark(pt, d, d);
        prev_pt = pt;
        count += 1;
    }
    if (skipWs(p.rest).len > 0) return error.InvalidSvg;
    if (closed) {
        p.cur = prev_pt;
        p.start = first;
        try p.closeMark();
    }
    if (count >= 2 and !eql(prev_pt, first)) try p.add(prev_pt, first, !closed);
}

const testing = std.testing;

fn parsed(d: []const u8) !std.ArrayList(Edge) {
    var edges: std.ArrayList(Edge) = .empty;
    errdefer edges.deinit(testing.allocator);
    try path(testing.allocator, &edges, null, d, 0.25);
    return edges;
}

fn expectEdge(e: Edge, ax: f64, ay: f64, bx: f64, by: f64, fill_only: bool) !void {
    try testing.expectEqual(Edge{ .a = .{ .x = ax, .y = ay }, .b = .{ .x = bx, .y = by }, .fill_only = fill_only }, e);
}

test "number leaves units and packed numbers in the suffix" {
    var s: []const u8 = " , -1.5e2px";
    try testing.expectEqual(@as(f64, -150), try number(&s));
    try testing.expectEqualStrings("px", s);

    s = "10.5.5-3+4 1em 10.";
    try testing.expectEqual(@as(f64, 10.5), try number(&s));
    try testing.expectEqual(@as(f64, 0.5), try number(&s));
    try testing.expectEqual(@as(f64, -3), try number(&s));
    try testing.expectEqual(@as(f64, 4), try number(&s));
    try testing.expectEqual(@as(f64, 1), try number(&s));
    try testing.expectEqualStrings("em 10.", s);

    for ([_][]const u8{ "", "inf", "nan", ".", "+", "1e10", "1e999", ",,1" }) |bad| {
        var r = bad;
        try testing.expectError(error.InvalidSvg, number(&r));
        try testing.expectEqualStrings(bad, r);
    }
}

test "compact path, implicit lineto, and implicit close" {
    var edges = try parsed("M10-20L30.5.5h5v-5z");
    defer edges.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 4), edges.items.len);
    try expectEdge(edges.items[0], 10, -20, 30.5, 0.5, false);
    try expectEdge(edges.items[1], 30.5, 0.5, 35.5, 0.5, false);
    try expectEdge(edges.items[2], 35.5, 0.5, 35.5, -4.5, false);
    try expectEdge(edges.items[3], 35.5, -4.5, 10, -20, false); // Z is stroked

    var rel = try parsed("m10 10 5 0 0 5");
    defer rel.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 3), rel.items.len);
    try expectEdge(rel.items[0], 10, 10, 15, 10, false);
    try expectEdge(rel.items[1], 15, 10, 15, 15, false);
    try expectEdge(rel.items[2], 15, 15, 10, 10, true); // fill only
}

test "subpaths after Z and moveto" {
    var edges = try parsed("M0 0 H10 Z L0 10 M20 20 H30 M40 40");
    defer edges.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 6), edges.items.len);
    try expectEdge(edges.items[0], 0, 0, 10, 0, false);
    try expectEdge(edges.items[1], 10, 0, 0, 0, false);
    try expectEdge(edges.items[2], 0, 0, 0, 10, false); // new subpath at the close
    try expectEdge(edges.items[3], 0, 10, 0, 0, true);
    try expectEdge(edges.items[4], 20, 20, 30, 20, false);
    try expectEdge(edges.items[5], 30, 20, 20, 20, true);

    var empty = try parsed("  \n ");
    defer empty.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), empty.items.len);
}

test "cubic flattening follows excursions and stays contiguous" {
    var edges = try parsed("M0 0 C100 0 -100 0 10 0");
    defer edges.deinit(testing.allocator);
    var lo: f64 = 0;
    var hi: f64 = 0;
    for (edges.items[0 .. edges.items.len - 1], 0..) |e, i| {
        lo = @min(lo, e.b.x);
        hi = @max(hi, e.b.x);
        if (i > 0) try testing.expect(eql(edges.items[i - 1].b, e.a));
    }
    // Collinear, but the stroke runs well past both endpoints.
    try testing.expect(hi > 20 and lo < -15);
    try testing.expect(edges.items[edges.items.len - 1].fill_only);

    var arch = try parsed("M0 0 C0 100 100 100 100 0");
    defer arch.deinit(testing.allocator);
    var top: f64 = 0;
    for (arch.items) |e| top = @max(top, e.b.y);
    try testing.expectApproxEqAbs(@as(f64, 75), top, 0.25); // true maximum
}

test "smooth curves reflect, and other commands reset the reflection" {
    var edges = try parsed("M0 0 Q5 10 10 0 T20 0");
    defer edges.deinit(testing.allocator);
    var lo: f64 = 0;
    var hi: f64 = 0;
    for (edges.items) |e| {
        lo = @min(lo, e.b.y);
        hi = @max(hi, e.b.y);
    }
    try testing.expectApproxEqAbs(@as(f64, 5), hi, 0.25);
    try testing.expectApproxEqAbs(@as(f64, -5), lo, 0.25);

    var s = try parsed("M0 0 C0 10 10 10 10 0 S20 -10 20 0");
    defer s.deinit(testing.allocator);
    lo = 0;
    for (s.items) |e| lo = @min(lo, e.b.y);
    try testing.expect(lo < -5);

    // The zero-length L breaks the chain, so T is a straight line.
    var reset = try parsed("M0 0 Q5 10 10 0 L10 0 T20 0");
    defer reset.deinit(testing.allocator);
    try expectEdge(reset.items[reset.items.len - 2], 10, 0, 20, 0, false);
}

test "arcs: sweep, large, scaled radii, packed flags, degenerates" {
    var edges = try parsed("M0 0 A50 50 0 0 1 100 0");
    defer edges.deinit(testing.allocator);
    var lo: f64 = 0;
    var hi: f64 = 0;
    for (edges.items) |e| {
        lo = @min(lo, e.b.y);
        hi = @max(hi, e.b.y);
    }
    try testing.expect(lo < -49.7); // sweep 1 goes up in y-down space
    try testing.expectEqual(@as(f64, 0), hi);
    try expectEdge(edges.items[edges.items.len - 1], 100, 0, 0, 0, true);

    var large = try parsed("M0 0 A60 60 0 1 1 100 0");
    defer large.deinit(testing.allocator);
    lo = 0;
    for (large.items) |e| lo = @min(lo, e.b.y);
    try testing.expect(lo < -90); // major arc, not the shallow cap

    // Flags packed against the endpoint, radii far too small, negative rx.
    var tight = try parsed("M0 0 A-5 5 0 11100 0");
    defer tight.deinit(testing.allocator);
    lo = 0;
    for (tight.items) |e| lo = @min(lo, e.b.y);
    try testing.expect(lo < -49.7); // scaled up to the semicircle

    // Zero radius is a line; an arc to the current point is omitted.
    var degenerate = try parsed("M0 0 A0 50 0 0 1 10 0 A5 5 0 0 1 10 0");
    defer degenerate.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), degenerate.items.len);
    try expectEdge(degenerate.items[0], 0, 0, 10, 0, false);

    // Rotated ellipse still lands exactly on its endpoint.
    var rotated = try parsed("M0 0 A80 20 45 0 1 100 0 Z");
    defer rotated.deinit(testing.allocator);
    try expectEdge(rotated.items[rotated.items.len - 1], 100, 0, 0, 0, false);
}

test "polyline fill close versus polygon close" {
    var line: std.ArrayList(Edge) = .empty;
    defer line.deinit(testing.allocator);
    try poly(testing.allocator, &line, null, "0,0 10-5 10,10", false);
    try testing.expectEqual(@as(usize, 3), line.items.len);
    try expectEdge(line.items[0], 0, 0, 10, -5, false);
    try expectEdge(line.items[2], 10, 10, 0, 0, true);

    var gon: std.ArrayList(Edge) = .empty;
    defer gon.deinit(testing.allocator);
    try poly(testing.allocator, &gon, null, "0 0 10 0 10 10", true);
    try expectEdge(gon.items[2], 10, 10, 0, 0, false);

    var none: std.ArrayList(Edge) = .empty;
    defer none.deinit(testing.allocator);
    try poly(testing.allocator, &none, null, " 5 5 ", true);
    try poly(testing.allocator, &none, null, "", false);
    try testing.expectEqual(@as(usize, 0), none.items.len);
}

test "malformed input is rejected and the list is restored" {
    for ([_][]const u8{
        "L1 1",                        "M0",           "M,0 0",         "M0 0,",
        "M0 0 L1",                     "M0 0 Z 1 1",   "M0 0 X1 1",     "M0 0 L1 1;",
        "M0 0 L--1 0",                 "M0 0 L1e10 0", "M0 0 C1 1 2 2", "M0 0 A1 1 0 2 0 1 1",
        "M1000000000 0 l1000000000 0", "M0 0 Lnan 0",
    }) |bad| {
        var edges: std.ArrayList(Edge) = .empty;
        defer edges.deinit(testing.allocator);
        try edges.append(testing.allocator, .{ .a = .{ .x = 1, .y = 1 }, .b = .{ .x = 2, .y = 2 } });
        try testing.expectError(error.InvalidSvg, path(testing.allocator, &edges, null, bad, 0.25));
        try testing.expectEqual(@as(usize, 1), edges.items.len);
    }
    for ([_][]const u8{ "0 0 10", "0 0,", ",0 0", "0 0 x" }) |bad| {
        var edges: std.ArrayList(Edge) = .empty;
        defer edges.deinit(testing.allocator);
        try testing.expectError(error.InvalidSvg, poly(testing.allocator, &edges, null, bad, false));
        try testing.expectEqual(@as(usize, 0), edges.items.len);
    }
}

test "edge bound" {
    var edges: std.ArrayList(Edge) = .empty;
    defer edges.deinit(testing.allocator);
    try testing.expectError(
        error.SvgTooLarge,
        path(testing.allocator, &edges, null, "M0 0 C0 1000 1000 1000 1000 0", 1e-12),
    );
    try testing.expectEqual(@as(usize, 0), edges.items.len);
}

test "marks carry the direction at each vertex" {
    var edges: std.ArrayList(Edge) = .empty;
    defer edges.deinit(testing.allocator);
    var marks: std.ArrayList(Mark) = .empty;
    defer marks.deinit(testing.allocator);
    try path(testing.allocator, &edges, &marks, "M0 0 H10 C10 0 20 0 20 10 A10 10 0 0 1 10 20", 0.25);
    try testing.expectEqual(@as(usize, 4), marks.items.len);
    try testing.expectEqual(Point{ .x = 0, .y = 0 }, marks.items[0].in);
    try testing.expectEqual(Point{ .x = 10, .y = 0 }, marks.items[1].in);
    try testing.expectEqual(Point{ .x = 10, .y = 0 }, marks.items[1].out); // past the idle control point
    try testing.expectEqual(Point{ .x = 0, .y = 10 }, marks.items[2].in);
    try testing.expectApproxEqAbs(@as(f64, 0), marks.items[2].out.x, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 10), marks.items[2].out.y, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, -10), marks.items[3].in.x, 1e-9);

    marks.clearRetainingCapacity();
    try poly(testing.allocator, &edges, &marks, "0 0 10 0 10 10", true);
    try testing.expectEqual(@as(usize, 4), marks.items.len);
    try testing.expectEqual(Point{ .x = -10, .y = -10 }, marks.items[0].in);
    try testing.expectEqual(Point{ .x = 10, .y = 0 }, marks.items[3].out);
}

test "an inverse undoes its matrix" {
    const m: Matrix = .{ .a = 2, .b = 1, .c = -1, .d = 3, .e = 5, .f = 7 };
    const p = m.inverse().?.apply(m.apply(.{ .x = 3, .y = 4 }));
    try testing.expectApproxEqAbs(@as(f64, 3), p.x, 1e-12);
    try testing.expectApproxEqAbs(@as(f64, 4), p.y, 1e-12);
    try testing.expect((Matrix{ .a = 1, .b = 1, .c = 1, .d = 1 }).inverse() == null);
}
