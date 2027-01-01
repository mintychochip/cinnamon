//! Boundary representation: the curves and surfaces STEP and IGES
//! share, and the tessellation that turns a trimmed face into
//! triangles.
//!
//! An edge is sampled once and its points are shared by every face
//! that uses it, so neighbours meet without cracks. A face projects
//! its loops into the surface's parameters and triangulates there.
//! The seams a file puts on a closed surface are dropped first: the
//! two uses of a seam cancel, and the domain is cut again wherever no
//! sample lies. Which side of the loops is the face then comes from
//! parity, with the loops' direction settling it only on spheres and
//! tori, where neither side is the outside.
//!
//! Triangulation is constrained Delaunay on integer coordinates. Exact
//! predicates are what let hostile or merely sloppy trims degrade into
//! a skipped face instead of a loop or a crash.

const std = @import("std");
pub const mesh = @import("mesh.zig");
const Allocator = std.mem.Allocator;
const Vec = mesh.Vec;
const Color = mesh.Color;
const Error = mesh.Error;
const add = mesh.add;
const sub = mesh.sub;
const mul = mesh.mul;
const dot = mesh.dot;
const cross = mesh.cross;
const unit = mesh.unit;

const pi = std.math.pi;
const tau = std.math.tau;
const inf = std.math.inf(f64);
/// Open CASCADE's own ceiling; nothing real goes near it.
pub const max_degree = 25;

pub fn length(a: Vec) f64 {
    return @sqrt(dot(a, a));
}

pub fn distance(a: Vec, b: Vec) f64 {
    return length(sub(a, b));
}

fn lerp(a: Vec, b: Vec, t: f64) Vec {
    return add(mul(a, 1 - t), mul(b, t));
}

/// Float to count without trusting it: NaN is zero and the rest clamp.
pub fn count(x: f64, limit: usize) usize {
    if (!(x > 0)) return 0;
    const top: f64 = @floatFromInt(limit);
    return if (x >= top) limit else @intFromFloat(x);
}

fn float(n: usize) f64 {
    return @floatFromInt(n);
}

/// `a` shifted by whole periods to lie within half of one of `near`.
fn closestTurn(a: f64, near: f64, period: f64) f64 {
    return a + period * @round((near - a) / period);
}

pub const Frame = struct {
    o: Vec = .{ 0, 0, 0 },
    x: Vec = .{ 1, 0, 0 },
    y: Vec = .{ 0, 1, 0 },
    z: Vec = .{ 0, 0, 1 },

    /// The placement both formats describe: an axis and a rough x,
    /// either of which may be missing or useless.
    pub fn init(o: Vec, axis: ?Vec, ref: ?Vec) Frame {
        var z = unit(axis orelse .{ 0, 0, 1 });
        if (length(z) == 0) z = .{ 0, 0, 1 };
        var x = ref orelse .{ 1, 0, 0 };
        x = sub(x, mul(z, dot(x, z)));
        if (length(x) < 1e-9) {
            const k: Vec = if (@abs(z[0]) < 0.9) .{ 1, 0, 0 } else .{ 0, 1, 0 };
            x = sub(k, mul(z, dot(k, z)));
        }
        x = unit(x);
        return .{ .o = o, .x = x, .y = cross(z, x), .z = z };
    }

    fn at(f: Frame, a: f64, b: f64, c: f64) Vec {
        return add(f.o, add(mul(f.x, a), add(mul(f.y, b), mul(f.z, c))));
    }

    fn into(f: Frame, p: Vec) Vec {
        const d = sub(p, f.o);
        return .{ dot(d, f.x), dot(d, f.y), dot(d, f.z) };
    }
};

pub const Affine = struct {
    x: Vec = .{ 1, 0, 0 },
    y: Vec = .{ 0, 1, 0 },
    z: Vec = .{ 0, 0, 1 },
    o: Vec = .{ 0, 0, 0 },

    pub fn scaling(s: f64) Affine {
        return .{ .x = .{ s, 0, 0 }, .y = .{ 0, s, 0 }, .z = .{ 0, 0, s } };
    }

    pub fn outOf(f: Frame) Affine {
        return .{ .x = f.x, .y = f.y, .z = f.z, .o = f.o };
    }

    pub fn intoFrame(f: Frame) Affine {
        return .{
            .x = .{ f.x[0], f.y[0], f.z[0] },
            .y = .{ f.x[1], f.y[1], f.z[1] },
            .z = .{ f.x[2], f.y[2], f.z[2] },
            .o = .{ -dot(f.o, f.x), -dot(f.o, f.y), -dot(f.o, f.z) },
        };
    }

    pub fn vector(m: Affine, p: Vec) Vec {
        return add(mul(m.x, p[0]), add(mul(m.y, p[1]), mul(m.z, p[2])));
    }

    pub fn apply(m: Affine, p: Vec) Vec {
        return add(m.o, m.vector(p));
    }

    /// `m` after `n`.
    pub fn after(m: Affine, n: Affine) Affine {
        return .{ .x = m.vector(n.x), .y = m.vector(n.y), .z = m.vector(n.z), .o = m.apply(n.o) };
    }

    pub fn scale(m: Affine) f64 {
        return length(m.x);
    }

    pub fn frame(m: Affine, f: Frame) Frame {
        return .{ .o = m.apply(f.o), .x = unit(m.vector(f.x)), .y = unit(m.vector(f.y)), .z = unit(m.vector(f.z)) };
    }
};

pub const Box = struct {
    lo_hi: [2]Vec = .{ @splat(std.math.inf(f64)), @splat(-std.math.inf(f64)) },

    pub fn include(b: *Box, p: Vec) void {
        for (0..3) |k| {
            b.lo_hi[0][k] = @min(b.lo_hi[0][k], p[k]);
            b.lo_hi[1][k] = @max(b.lo_hi[1][k], p[k]);
        }
    }

    pub fn empty(b: Box) bool {
        return b.lo_hi[0][0] > b.lo_hi[1][0];
    }

    pub fn size(b: Box) f64 {
        if (b.empty()) return 0;
        const d = sub(b.lo_hi[1], b.lo_hi[0]);
        return @max(d[0], @max(d[1], d[2]));
    }
};

/// Chord error allowed in model units, and the error below which a
/// feature is too small for its facets to matter.
pub const Tolerance = struct {
    chord: f64,
    fine: f64,

    pub fn of(part: f64, whole: f64) Tolerance {
        const own = @max(part, 1e-12);
        return .{ .chord = own * 1e-3, .fine = @max(own, whole) * 5e-5 };
    }

    /// Angle between samples on an arc of radius `r`.
    fn step(t: Tolerance, r: f64) f64 {
        const radius = @max(@abs(r), 1e-300);
        const smooth = std.math.clamp(@sqrt(8 * t.fine / radius), 10.0 * pi / 180.0, 16.0 * pi / 180.0);
        return @max(@min(smooth, @sqrt(8 * t.chord / radius)), 1e-3);
    }

    /// Whether a chord strays too far from a curve seen at `p`. An arc
    /// of angle a strays a/8 of its length.
    fn bent(t: Tolerance, a: Vec, p: Vec, b: Vec) bool {
        const d = sub(b, a);
        const len = length(d);
        const q = sub(p, a);
        const stray = if (len > 0) length(sub(q, mul(d, std.math.clamp(dot(q, d) / (len * len), 0, 1)))) else length(q);
        if (stray > t.chord) return true;
        if (stray > t.fine and stray > len * 0.0225) return true;
        return stray > t.fine * 0.05 and stray > len * 0.036;
    }
};

/// Index of the knot span holding `t`.
fn spanOf(knots: []const f64, degree: usize, t: f64) usize {
    var lo = degree;
    var hi = knots.len - degree - 1;
    while (hi - lo > 1) {
        const mid = (lo + hi) / 2;
        if (t >= knots[mid]) lo = mid else hi = mid;
    }
    // Past the end or on a repeated knot, the last span with a width.
    while (lo > degree and knots[lo] == knots[lo + 1]) lo -= 1;
    return lo;
}

/// The nonzero basis functions at `t` and their derivatives.
fn basis(knots: []const f64, degree: usize, span: usize, t: f64, n: *[max_degree + 1]f64, d: *[max_degree + 1]f64) void {
    var left: [max_degree + 1]f64 = undefined;
    var right: [max_degree + 1]f64 = undefined;
    n[0] = 1;
    d[0] = 0;
    for (1..degree + 1) |j| {
        left[j] = t - knots[span + 1 - j];
        right[j] = knots[span + j] - t;
        var saved: f64 = 0;
        var slope: f64 = 0;
        for (0..j) |r| {
            const width = right[r + 1] + left[j - r];
            const part = if (width != 0) n[r] / width else 0;
            if (j == degree) {
                d[r] = slope - float(degree) * part;
                slope = float(degree) * part;
            }
            n[r] = saved + right[r + 1] * part;
            saved = left[j - r] * part;
        }
        n[j] = saved;
        if (j == degree) d[j] = slope;
    }
}

fn checkKnots(knots: []const f64, degree: usize, points: usize) Error!void {
    if (degree < 1 or points < 2 or points <= degree) return error.InvalidCad;
    if (degree > max_degree) return error.UnsupportedCad;
    if (knots.len != points + degree + 1) return error.InvalidCad;
    for (knots[1..], knots[0 .. knots.len - 1]) |b, a| if (!(b >= a)) return error.InvalidCad;
    if (!(knots[points] > knots[degree])) return error.InvalidCad;
}

/// Points weighted for rational evaluation: x*w, y*w, z*w, w.
fn weigh(a: Allocator, points: []const Vec, weights: ?[]const f64) Error![][4]f64 {
    if (weights) |w| if (w.len != points.len) return error.InvalidCad;
    const out = try a.alloc([4]f64, points.len);
    for (out, points, 0..) |*o, p, i| {
        const w = if (weights) |all| all[i] else 1;
        if (!(w > 0)) return error.InvalidCad;
        o.* = .{ p[0] * w, p[1] * w, p[2] * w, w };
    }
    return out;
}

pub const Spline = struct {
    degree: usize,
    knots: []const f64,
    points: []const [4]f64,

    pub fn init(a: Allocator, degree: usize, knots: []const f64, points: []const Vec, weights: ?[]const f64) Error!Spline {
        try checkKnots(knots, degree, points.len);
        return .{ .degree = degree, .knots = knots, .points = try weigh(a, points, weights) };
    }

    fn at(s: Spline, t0: f64) Vec {
        const t = std.math.clamp(t0, s.knots[s.degree], s.knots[s.points.len]);
        const span = spanOf(s.knots, s.degree, t);
        var n: [max_degree + 1]f64 = undefined;
        var d: [max_degree + 1]f64 = undefined;
        basis(s.knots, s.degree, span, t, &n, &d);
        var sum: [4]f64 = @splat(0);
        for (n[0 .. s.degree + 1], s.points[span - s.degree ..][0 .. s.degree + 1]) |w, p| {
            for (&sum, p) |*o, c| o.* += w * c;
        }
        return .{ sum[0] / sum[3], sum[1] / sum[3], sum[2] / sum[3] };
    }
};

pub const Conic = struct { f: Frame, a: f64, b: f64 };

pub const Curve = union(enum) {
    line: struct { o: Vec, d: Vec },
    ellipse: Conic,
    hyperbola: Conic,
    /// `a` is the focal length.
    parabola: Conic,
    spline: Spline,
    polyline: []const Vec,
    /// Runs 0 to 1 between two parameters of the basis, either way round.
    trimmed: *const struct { basis: Curve, from: f64, to: f64 },
    /// Each piece runs a unit of the parameter.
    composite: []const Piece,

    pub const Piece = struct { curve: Curve, back: bool = false };

    pub fn range(c: Curve) [2]f64 {
        return switch (c) {
            .line, .trimmed => .{ 0, 1 },
            .ellipse => .{ 0, tau },
            .hyperbola => .{ -5, 5 },
            .parabola => .{ -20, 20 },
            .spline => |s| .{ s.knots[s.degree], s.knots[s.points.len] },
            .polyline => |p| .{ 0, float(p.len - 1) },
            .composite => |p| .{ 0, float(p.len) },
        };
    }

    pub fn at(c: Curve, t: f64) Vec {
        switch (c) {
            .line => |l| return add(l.o, mul(l.d, t)),
            .ellipse => |e| return e.f.at(e.a * @cos(t), e.b * @sin(t), 0),
            .hyperbola => |e| return e.f.at(e.a * std.math.cosh(t), e.b * std.math.sinh(t), 0),
            .parabola => |e| return e.f.at(e.a * t * t, 2 * e.a * t, 0),
            .spline => |s| return s.at(t),
            .polyline => |p| {
                const i = @min(count(t, p.len - 1), p.len - 2);
                return lerp(p[i], p[i + 1], std.math.clamp(t - float(i), 0, 1));
            },
            .trimmed => |s| return s.basis.at(s.from + (s.to - s.from) * t),
            .composite => |p| {
                const i = @min(count(t, p.len), p.len - 1);
                const f = std.math.clamp(t - float(i), 0, 1);
                const r = p[i].curve.range();
                return p[i].curve.at(if (p[i].back) r[1] + (r[0] - r[1]) * f else r[0] + (r[1] - r[0]) * f);
            },
        }
    }

    pub fn trim(a: Allocator, c: Curve, from: f64, to: f64) Error!Curve {
        const T = @typeInfo(@FieldType(Curve, "trimmed")).pointer.child;
        const t = try a.create(T);
        t.* = .{ .basis = c, .from = from, .to = to };
        return .{ .trimmed = t };
    }

    pub fn poly(points: []const Vec) Error!Curve {
        if (points.len < 2) return error.InvalidCad;
        return .{ .polyline = points };
    }

    pub fn join(pieces: []const Piece) Error!Curve {
        if (pieces.len == 0) return error.InvalidCad;
        return .{ .composite = pieces };
    }

    /// Only similarities, which is all either format allows here.
    pub fn moved(c: Curve, a: Allocator, m: Affine) Error!Curve {
        const s = m.scale();
        switch (c) {
            .line => |l| return .{ .line = .{ .o = m.apply(l.o), .d = m.vector(l.d) } },
            .ellipse => |e| return .{ .ellipse = .{ .f = m.frame(e.f), .a = e.a * s, .b = e.b * s } },
            .hyperbola => |e| return .{ .hyperbola = .{ .f = m.frame(e.f), .a = e.a * s, .b = e.b * s } },
            .parabola => |e| return .{ .parabola = .{ .f = m.frame(e.f), .a = e.a * s, .b = e.b * s } },
            .spline => |p| return .{ .spline = .{ .degree = p.degree, .knots = p.knots, .points = try movedPoints(a, p.points, m) } },
            .polyline => |p| {
                const out = try a.alloc(Vec, p.len);
                for (out, p) |*o, q| o.* = m.apply(q);
                return .{ .polyline = out };
            },
            .trimmed => |t| return trim(a, try t.basis.moved(a, m), t.from, t.to),
            .composite => |p| {
                const out = try a.alloc(Piece, p.len);
                for (out, p) |*o, q| o.* = .{ .curve = try q.curve.moved(a, m), .back = q.back };
                return .{ .composite = out };
            },
        }
    }

    /// The parameter nearest `p`.
    pub fn locate(c: Curve, a: Allocator, p: Vec) Error!f64 {
        switch (c) {
            .line => |l| return dot(sub(p, l.o), l.d) / @max(dot(l.d, l.d), 1e-300),
            .ellipse => |e| {
                const q = e.f.into(p);
                const t = std.math.atan2(q[1] * e.a, q[0] * e.b);
                return if (t < 0) t + tau else t;
            },
            .hyperbola => |e| return std.math.asinh(e.f.into(p)[1] / @max(e.b, 1e-300)),
            .parabola => |e| return e.f.into(p)[1] / @max(2 * e.a, 1e-300),
            else => {
                const path = try Path.init(a, c, .space);
                return path.nearest(p);
            },
        }
    }

    /// Points from `t0` to `t1` with both ends, close enough together
    /// that chords stay within tolerance.
    pub fn sample(c: Curve, a: Allocator, out: *std.ArrayList(Vec), t0: f64, t1: f64, tol: Tolerance) Error!void {
        switch (c) {
            .line => try out.appendSlice(a, &.{ c.at(t0), c.at(t1) }),
            .ellipse => |e| {
                const sweep = @abs(t1 - t0);
                const samples = 1 + count(sweep / tol.step(@max(e.a, e.b)) - 1e-6, 10_000);
                // Preserve the quadrant extrema of full and half ellipses.
                // An odd number of chords on a half circle underreports its
                // diameter in section and bounding-box measurements.
                const n = if (@abs(sweep - 2 * pi) < 1e-9) std.mem.alignForward(usize, samples, 4) else if (@abs(sweep - pi) < 1e-9) std.mem.alignForward(usize, samples, 2) else samples;
                for (0..n + 1) |i| try out.append(a, c.at(t0 + (t1 - t0) * float(i) / float(n)));
            },
            .trimmed => |s| {
                const d = s.to - s.from;
                try s.basis.sample(a, out, s.from + d * t0, s.from + d * t1, tol);
            },
            .polyline => |p| {
                var all: std.ArrayList(Vec) = .empty;
                try all.append(a, c.at(t0));
                for (1..p.len - 1) |i| {
                    const k = if (t0 < t1) i else p.len - 1 - i;
                    if (float(k) > @min(t0, t1) and float(k) < @max(t0, t1)) try all.append(a, p[k]);
                }
                try all.append(a, c.at(t1));
                try thin(a, out, all.items, tol);
            },
            .composite => |p| {
                const lo = @min(t0, t1);
                const hi = @max(t0, t1);
                for (0..p.len) |i| {
                    const k = if (t0 < t1) i else p.len - 1 - i;
                    const from = std.math.clamp(lo - float(k), 0, 1);
                    const to = std.math.clamp(hi - float(k), 0, 1);
                    if (from >= to) continue;
                    const r = p[k].curve.range();
                    const s: f64 = if (p[k].back) r[1] else r[0];
                    const d: f64 = if (p[k].back) r[0] - r[1] else r[1] - r[0];
                    const ends: [2]f64 = if (t0 < t1) .{ from, to } else .{ to, from };
                    if (out.items.len > 0) out.items.len -= 1;
                    try p[k].curve.sample(a, out, s + d * ends[0], s + d * ends[1], tol);
                }
                if (out.items.len == 0) try out.appendSlice(a, &.{ c.at(t0), c.at(t1) });
            },
            .hyperbola, .parabola, .spline => {
                var ts: std.ArrayList(f64) = .empty;
                var pieces: usize = 6;
                try ts.append(a, t0);
                if (c == .spline) {
                    const s = c.spline;
                    pieces = s.degree;
                    const inner = s.knots[s.degree + 1 .. s.points.len];
                    for (0..inner.len) |i| {
                        const k = if (t0 < t1) inner[i] else inner[inner.len - 1 - i];
                        if (k > @min(t0, t1) and k < @max(t0, t1) and k != ts.items[ts.items.len - 1]) try ts.append(a, k);
                    }
                }
                try ts.append(a, t1);
                var fine: std.ArrayList(Vec) = .empty;
                try fine.append(a, c.at(t0));
                for (ts.items[0 .. ts.items.len - 1], ts.items[1..]) |x, y| {
                    for (0..pieces) |i| {
                        const from = x + (y - x) * float(i) / float(pieces);
                        const to = x + (y - x) * float(i + 1) / float(pieces);
                        try c.divide(a, &fine, from, to, c.at(from), c.at(to), tol, 0);
                    }
                }
                try thin(a, out, fine.items, tol);
            },
        }
    }

    fn divide(c: Curve, a: Allocator, out: *std.ArrayList(Vec), t0: f64, t1: f64, p0: Vec, p1: Vec, tol: Tolerance, depth: u32) Error!void {
        const mid = (t0 + t1) / 2;
        const p = c.at(mid);
        if (depth < 7 and tol.bent(p0, p, p1)) {
            try c.divide(a, out, t0, mid, p0, p, tol, depth + 1);
            try c.divide(a, out, mid, t1, p, p1, tol, depth + 1);
        } else try out.append(a, p1);
        if (out.items.len > mesh.max_points) return error.CadTooLarge;
    }
};

/// Splines carry far more knots than their shape needs, so keep only
/// the samples the tolerance asks for.
fn thin(a: Allocator, out: *std.ArrayList(Vec), all: []const Vec, tol: Tolerance) Error!void {
    var i: usize = 0;
    try out.append(a, all[0]);
    while (i + 1 < all.len) {
        var j = i + 1;
        grow: while (j + 1 < all.len and j < i + 48) {
            for (all[i + 1 .. j + 1]) |p| if (tol.bent(all[i], p, all[j + 1])) break :grow;
            j += 1;
        }
        try out.append(a, all[j]);
        i = j;
    }
}

fn movedPoints(a: Allocator, points: []const [4]f64, m: Affine) Error![][4]f64 {
    const out = try a.alloc([4]f64, points.len);
    for (out, points) |*o, q| {
        const p = add(m.vector(.{ q[0], q[1], q[2] }), mul(m.o, q[3]));
        o.* = .{ p[0], p[1], p[2], q[3] };
    }
    return out;
}

/// The stretch of `curve` an edge covers, ending exactly on its
/// vertices. `forward` says whether the edge runs with the curve.
pub fn sampleEdge(a: Allocator, curve: Curve, from: Vec, to: Vec, forward: bool, closed: bool, tol: Tolerance) Error![]Vec {
    var out: std.ArrayList(Vec) = .empty;
    const start = if (forward) from else to;
    const end = if (forward) to else from;
    const r = curve.range();
    switch (curve) {
        .line => try out.appendSlice(a, &.{ start, end }),
        .hyperbola, .parabola => try curve.sample(a, &out, try curve.locate(a, start), try curve.locate(a, end), tol),
        .ellipse => {
            const t0 = try curve.locate(a, start);
            var d = @mod(try curve.locate(a, end) - t0, tau);
            // Rounding can put a whole turn at either end of the range.
            if (closed or (d < 1e-9 and distance(start, end) < tol.fine)) d = tau;
            try curve.sample(a, &out, t0, t0 + d, tol);
        },
        else => {
            const lo = curve.at(r[0]);
            const hi = curve.at(r[1]);
            const slop = tol.fine;
            const round = distance(lo, hi) < slop;
            const eps = (r[1] - r[0]) * 1e-7;
            var t0 = r[0];
            var t1 = r[1];
            // Most edges cover their whole curve, which spares a search.
            const starts = distance(start, lo) < slop * 1e-2;
            const ends = distance(end, hi) < slop * 1e-2;
            if (!starts or !ends) {
                const path: Path = try .init(a, curve, .space);
                if (!starts) t0 = path.nearest(start);
                if (!ends) t1 = path.nearest(end);
                if (round and t0 > r[1] - eps) t0 = r[0];
                if (round and t1 < r[0] + eps) t1 = r[1];
            }
            if (closed and t0 <= r[0] + eps) {
                t0 = r[0];
                t1 = r[1];
            }
            if (round and t1 <= t0) {
                try curve.sample(a, &out, t0, r[1], tol);
                out.items.len -= 1;
                try curve.sample(a, &out, r[0], t1, tol);
            } else try curve.sample(a, &out, t0, t1, tol);
        },
    }
    if (closed and out.items.len < 4) {
        // A closed edge this short has no inside; keep it harmless.
        try out.resize(a, 2);
    }
    out.items[0] = start;
    out.items[out.items.len - 1] = end;
    if (!forward) std.mem.reverse(Vec, out.items);
    return out.items;
}

/// A sampled curve, optionally flattened the way a swept surface
/// sees it, that finds the parameter nearest a point.
pub const Path = struct {
    curve: Curve,
    view: View,
    lo: f64,
    hi: f64,
    seen: []const Vec,

    const View = union(enum) {
        space,
        /// Along a direction, for extrusions.
        along: Vec,
        /// Distance from and height along an axis, for revolutions.
        around: Frame,
    };

    pub fn init(a: Allocator, curve: Curve, view: View) Error!Path {
        const r = curve.range();
        const n: usize = switch (curve) {
            .spline => |s| s.points.len * 4,
            .polyline => |p| (p.len - 1) * 2,
            .composite => |p| p.len * 16,
            .trimmed => |t| if (t.basis == .spline) t.basis.spline.points.len * 4 else 64,
            else => 64,
        };
        const seen = try a.alloc(Vec, std.math.clamp(n, 16, 4096) + 1);
        var path: Path = .{ .curve = curve, .view = view, .lo = r[0], .hi = r[1], .seen = &.{} };
        for (seen, 0..) |*p, i| p.* = path.look(curve.at(path.param(i, seen.len)));
        path.seen = seen;
        return path;
    }

    fn param(p: Path, i: usize, n: usize) f64 {
        return p.lo + (p.hi - p.lo) * float(i) / float(n - 1);
    }

    fn look(p: Path, q: Vec) Vec {
        return switch (p.view) {
            .space => q,
            .along => |d| sub(q, mul(d, dot(q, d) / dot(d, d))),
            .around => |f| {
                const l = f.into(q);
                return .{ std.math.hypot(l[0], l[1]), l[2], 0 };
            },
        };
    }

    pub fn nearest(p: Path, q: Vec) f64 {
        const want = p.look(q);
        var best: usize = 0;
        var best_d = inf;
        for (p.seen, 0..) |s, i| {
            const e = sub(s, want);
            const d = dot(e, e);
            if (d < best_d) {
                best_d = d;
                best = i;
            }
        }
        var lo = p.param(best -| 1, p.seen.len);
        var hi = p.param(@min(best + 1, p.seen.len - 1), p.seen.len);
        const ends = [2]f64{ lo, hi };
        const golden = 0.6180339887498949;
        var x = hi - (hi - lo) * golden;
        var y = lo + (hi - lo) * golden;
        var fx = p.miss(x, want);
        var fy = p.miss(y, want);
        for (0..42) |_| {
            if (fx < fy) {
                hi = y;
                y = x;
                fy = fx;
                x = hi - (hi - lo) * golden;
                fx = p.miss(x, want);
            } else {
                lo = x;
                x = y;
                fx = fy;
                y = lo + (hi - lo) * golden;
                fy = p.miss(y, want);
            }
        }
        var t = (lo + hi) / 2;
        var d = p.miss(t, want);
        // The search never lands exactly on an end or a sample.
        for ([_]f64{ ends[0], ends[1], p.param(best, p.seen.len) }) |k| {
            const m = p.miss(k, want);
            if (m <= d) {
                d = m;
                t = k;
            }
        }
        return t;
    }

    fn miss(p: Path, t: f64, want: Vec) f64 {
        const e = sub(p.look(p.curve.at(t)), want);
        return dot(e, e);
    }
};

pub const Patch = struct {
    degree: [2]usize,
    knots: [2][]const f64,
    /// Points along v lie together.
    points: []const [4]f64,

    pub fn init(a: Allocator, degree: [2]usize, knots: [2][]const f64, dims: [2]usize, points: []const Vec, weights: ?[]const f64) Error!Patch {
        for (0..2) |k| try checkKnots(knots[k], degree[k], dims[k]);
        const n = std.math.mul(usize, dims[0], dims[1]) catch return error.InvalidCad;
        if (points.len != n) return error.InvalidCad;
        return .{ .degree = degree, .knots = knots, .points = try weigh(a, points, weights) };
    }

    fn size(p: Patch, k: usize) usize {
        return p.knots[k].len - p.degree[k] - 1;
    }

    fn turned(p: Patch, a: Allocator) Error!Patch {
        const out = try a.alloc([4]f64, p.points.len);
        const nu = p.size(0);
        const nv = p.size(1);
        for (0..nu) |i| for (0..nv) |j| {
            out[j * nu + i] = p.points[i * nv + j];
        };
        return .{ .degree = .{ p.degree[1], p.degree[0] }, .knots = .{ p.knots[1], p.knots[0] }, .points = out };
    }

    fn look(p: Patch, u: f64, v: f64) Look {
        var n: [2][max_degree + 1]f64 = undefined;
        var d: [2][max_degree + 1]f64 = undefined;
        var span: [2]usize = undefined;
        for ([2]f64{ u, v }, 0..) |t0, k| {
            const t = std.math.clamp(t0, p.knots[k][p.degree[k]], p.knots[k][p.size(k)]);
            span[k] = spanOf(p.knots[k], p.degree[k], t);
            basis(p.knots[k], p.degree[k], span[k], t, &n[k], &d[k]);
        }
        var s: [4]f64 = @splat(0);
        var su: [4]f64 = @splat(0);
        var sv: [4]f64 = @splat(0);
        const nv = p.size(1);
        for (0..p.degree[0] + 1) |i| {
            const row = p.points[(span[0] - p.degree[0] + i) * nv + span[1] - p.degree[1] ..][0 .. p.degree[1] + 1];
            var r: [4]f64 = @splat(0);
            var rv: [4]f64 = @splat(0);
            for (row, 0..) |q, j| for (0..4) |c| {
                r[c] += q[c] * n[1][j];
                rv[c] += q[c] * d[1][j];
            };
            for (0..4) |c| {
                s[c] += r[c] * n[0][i];
                su[c] += r[c] * d[0][i];
                sv[c] += rv[c] * n[0][i];
            }
        }
        const w = 1 / s[3];
        const at: Vec = .{ s[0] * w, s[1] * w, s[2] * w };
        return .{
            .p = at,
            .du = mul(sub(.{ su[0], su[1], su[2] }, mul(at, su[3])), w),
            .dv = mul(sub(.{ sv[0], sv[1], sv[2] }, mul(at, sv[3])), w),
        };
    }
};

/// A point on a surface and its derivatives.
const Look = struct { p: Vec, du: Vec, dv: Vec };

pub const Axis = struct {
    lo: f64 = -inf,
    hi: f64 = inf,
    periodic: bool = false,

    fn span(a: Axis) f64 {
        return a.hi - a.lo;
    }

    fn bounded(a: Axis) bool {
        return std.math.isFinite(a.lo) and std.math.isFinite(a.hi);
    }

    fn hold(a: Axis, t: f64) f64 {
        if (a.periodic) return a.lo + @mod(t - a.lo, a.span());
        return std.math.clamp(t, a.lo, a.hi);
    }
};

const turn: Axis = .{ .lo = 0, .hi = tau, .periodic = true };

pub const Surface = struct {
    kind: Kind,
    u: Axis = .{},
    v: Axis = .{},
    /// Whether the surface closes to a point at the low and high v.
    pole: [2]bool = .{ false, false },
    /// Our normal, du cross dv, is the reverse of the file's.
    flip: bool = false,
    /// Places a simplified sphere or torus covers and the surface it
    /// stands for didn't, so no face reaches them.
    away: []const Vec = &.{},
    /// A coarse grid to start numeric inversion from.
    seeds: []const Seed = &.{},

    const Seed = struct { uv: [2]f64, p: Vec };

    const Kind = union(enum) {
        plane: Frame,
        cylinder: struct { f: Frame, r: f64 },
        /// `slope` is the change in radius along the axis.
        cone: struct { f: Frame, r: f64, slope: f64 },
        sphere: struct { f: Frame, r: f64 },
        torus: struct { f: Frame, major: f64, minor: f64 },
        spline: Patch,
        extrusion: struct { path: Path, d: Vec },
        /// u turns the path about the frame's axis, v runs along it.
        revolution: struct { path: Path, f: Frame },
        ruled: *const [2]Curve,
        offset: struct { base: *const Surface, by: f64 },
    };

    pub fn plane(f: Frame) Surface {
        return .{ .kind = .{ .plane = f } };
    }

    pub fn cylinder(f: Frame, r: f64) Surface {
        return .{ .kind = .{ .cylinder = .{ .f = f, .r = @abs(r) } }, .u = turn };
    }

    pub fn cone(f: Frame, r: f64, slope: f64) Surface {
        if (@abs(slope) < 1e-9) return cylinder(f, r);
        return .{ .kind = .{ .cone = .{ .f = f, .r = r, .slope = slope } }, .u = turn };
    }

    pub fn sphere(f: Frame, r: f64) Surface {
        return .{
            .kind = .{ .sphere = .{ .f = f, .r = @abs(r) } },
            .u = turn,
            .v = .{ .lo = -pi / 2.0, .hi = pi / 2.0 },
            .pole = .{ true, true },
        };
    }

    pub fn torus(f: Frame, major: f64, minor: f64) Surface {
        return .{ .kind = .{ .torus = .{ .f = f, .major = major, .minor = @abs(minor) } }, .u = turn, .v = turn };
    }

    pub fn spline(a: Allocator, patch: Patch) Error!Surface {
        var s: Surface = .{ .kind = .{ .spline = patch } };
        try s.settle();
        // Poles only make sense at the ends of v from here on.
        if (!s.pole[0] and !s.pole[1]) {
            var t: Surface = .{ .kind = .{ .spline = try patch.turned(a) }, .flip = true };
            try t.settle();
            if (t.pole[0] or t.pole[1]) return t;
        }
        return s;
    }

    pub fn extrude(a: Allocator, curve: Curve, d: Vec) Error!Surface {
        if (!(dot(d, d) > 0)) return error.InvalidCad;
        const r = curve.range();
        const round = distance(curve.at(r[0]), curve.at(r[1])) < 1e-7 * spread(curve);
        return .{
            .kind = .{ .extrusion = .{ .path = try .init(a, curve, .{ .along = d }), .d = d } },
            .u = .{ .lo = r[0], .hi = r[1], .periodic = round },
        };
    }

    pub fn revolve(a: Allocator, curve: Curve, f: Frame) Error!Surface {
        const r = curve.range();
        const size = spread(curve);
        var s: Surface = .{
            .kind = .{ .revolution = .{ .path = try .init(a, curve, .{ .around = f }), .f = f } },
            .u = turn,
            .v = .{ .lo = r[0], .hi = r[1], .periodic = distance(curve.at(r[0]), curve.at(r[1])) < 1e-7 * size },
        };
        for (&s.pole, r) |*pole, t| {
            const q = f.into(curve.at(t));
            pole.* = !s.v.periodic and std.math.hypot(q[0], q[1]) < 1e-6 * size;
        }
        return s;
    }

    pub fn ruled(a: Allocator, one: Curve, two: Curve) Error!Surface {
        const pair = try a.create([2]Curve);
        pair.* = .{ one, two };
        var s: Surface = .{ .kind = .{ .ruled = pair } };
        try s.settle();
        return s;
    }

    pub fn offset(a: Allocator, base: Surface, by: f64) Error!Surface {
        const d = if (base.flip) -by else by;
        var out = base;
        switch (out.kind) {
            .plane => |*f| f.o = add(f.o, mul(cross(f.x, f.y), d)),
            .cylinder => |*c| c.r += d * handed(c.f),
            .sphere => |*c| c.r += d * handed(c.f),
            .torus => |*c| c.minor += d * handed(c.f),
            .cone => |*c| c.r += d * handed(c.f) * @sqrt(1 + c.slope * c.slope),
            else => {
                const held = try a.create(Surface);
                held.* = base;
                out = .{ .kind = .{ .offset = .{ .base = held, .by = d } }, .flip = base.flip };
                try out.settle();
                return out;
            },
        }
        const r = switch (out.kind) {
            .cylinder => |c| c.r,
            .sphere => |c| c.r,
            .torus => |c| c.minor,
            else => 1,
        };
        if (!(r > 0)) return error.UnsupportedCad;
        return out;
    }

    pub fn moved(s: Surface, a: Allocator, m: Affine) Error!Surface {
        const k = m.scale();
        var out = s;
        switch (out.kind) {
            .plane => |*f| f.* = m.frame(f.*),
            .cylinder => |*c| c.* = .{ .f = m.frame(c.f), .r = c.r * k },
            .cone => |*c| c.* = .{ .f = m.frame(c.f), .r = c.r * k, .slope = c.slope },
            .sphere => |*c| c.* = .{ .f = m.frame(c.f), .r = c.r * k },
            .torus => |*c| c.* = .{ .f = m.frame(c.f), .major = c.major * k, .minor = c.minor * k },
            .spline => |*p| p.points = try movedPoints(a, p.points, m),
            .extrusion => |e| {
                out = try extrude(a, try e.path.curve.moved(a, m), m.vector(e.d));
                out.u = s.u;
            },
            .revolution => |r| {
                out = try revolve(a, try r.path.curve.moved(a, m), m.frame(r.f));
                out.u = s.u;
            },
            .ruled => |r| out = try ruled(a, try r[0].moved(a, m), try r[1].moved(a, m)),
            .offset => |o| out = try offset(a, try o.base.moved(a, m), if (o.base.flip) -o.by * k else o.by * k),
        }
        out.flip = s.flip;
        return out;
    }

    /// Ranges, seams and poles of a surface known only by evaluation.
    fn settle(s: *Surface) Error!void {
        switch (s.kind) {
            .spline => |p| {
                s.u = .{ .lo = p.knots[0][p.degree[0]], .hi = p.knots[0][p.size(0)] };
                s.v = .{ .lo = p.knots[1][p.degree[1]], .hi = p.knots[1][p.size(1)] };
            },
            .ruled => {
                s.u = .{ .lo = 0, .hi = 1 };
                s.v = .{ .lo = 0, .hi = 1 };
            },
            .offset => |o| {
                s.u = o.base.u;
                s.v = o.base.v;
                if (!s.v.bounded() or !s.u.bounded()) return error.UnsupportedCad;
                s.pole = o.base.pole;
                return;
            },
            else => return,
        }
        const n = 9;
        var rim: [4][n]Vec = undefined;
        for (0..n) |i| {
            const f = float(i) / (n - 1);
            const u = s.u.lo + s.u.span() * f;
            const v = s.v.lo + s.v.span() * f;
            rim[0][i] = s.at(u, s.v.lo);
            rim[1][i] = s.at(u, s.v.hi);
            rim[2][i] = s.at(s.u.lo, v);
            rim[3][i] = s.at(s.u.hi, v);
        }
        var size: f64 = 0;
        for (rim) |r| for (r) |p| {
            size = @max(size, distance(p, rim[0][0]));
            size = @max(size, distance(p, rim[1][n / 2]));
        };
        const slop = size * 1e-6;
        var gap: [2]f64 = @splat(0);
        var reach: [2]f64 = @splat(0);
        for (0..n) |i| {
            gap[0] = @max(gap[0], distance(rim[2][i], rim[3][i]));
            gap[1] = @max(gap[1], distance(rim[0][i], rim[1][i]));
            for (&reach, rim[0..2]) |*r, side| r.* = @max(r.*, distance(side[i], side[0]));
        }
        for (&s.pole, reach) |*p, r| p.* = r <= slop;
        s.u.periodic = gap[0] <= slop;
        s.v.periodic = gap[1] <= slop and !s.pole[0] and !s.pole[1];
    }

    fn seed(s: *Surface, a: Allocator) Error!void {
        const n: [2]usize = switch (s.kind) {
            .plane, .cylinder, .cone, .sphere, .torus, .extrusion, .revolution => return,
            .spline => |p| .{ std.math.clamp(p.size(0) * 2, 8, 64), std.math.clamp(p.size(1) * 2, 8, 64) },
            else => .{ 32, 32 },
        };
        const out = try a.alloc(Seed, n[0] * n[1]);
        for (0..n[0]) |i| for (0..n[1]) |j| {
            // Cell centres, which stay off poles and seams.
            const uv = [2]f64{
                s.u.lo + s.u.span() * (float(i) + 0.5) / float(n[0]),
                s.v.lo + s.v.span() * (float(j) + 0.5) / float(n[1]),
            };
            out[i * n[1] + j] = .{ .uv = uv, .p = s.at(uv[0], uv[1]) };
        };
        s.seeds = out;
    }

    /// Parameters strictly inside `range` of axis `k` at which facets
    /// should break, for a face that spans `other` the other way.
    fn stops(s: Surface, a: Allocator, k: u1, range: [2]f64, other: [2]f64, tol: Tolerance) Error![]f64 {
        const radius: f64 = switch (s.kind) {
            .plane => 0,
            .cylinder => |c| if (k == 0) c.r else 0,
            .cone => |c| if (k == 0) @max(@abs(c.r + c.slope * other[0]), @abs(c.r + c.slope * other[1])) else 0,
            .sphere => |c| c.r,
            .torus => |c| if (k == 0) @abs(c.major) + c.minor else c.minor,
            else => return s.probe(a, k, range, other, tol),
        };
        if (radius == 0) return &.{};
        const n = 1 + count((range[1] - range[0]) / tol.step(radius) - 1e-6, 4096);
        const out = try a.alloc(f64, n - 1);
        for (out, 1..) |*t, i| t.* = range[0] + (range[1] - range[0]) * float(i) / float(n);
        return out;
    }

    /// Halves the range until five lines across it all look straight.
    fn probe(s: Surface, a: Allocator, k: u1, range: [2]f64, other: [2]f64, tol: Tolerance) Error![]f64 {
        var out: std.ArrayList(f64) = .empty;
        var stack: std.ArrayList(struct { [2]f64, u8 }) = .empty;
        const first = 4;
        for (0..first) |i| {
            const j = float(first - 1 - i);
            const d = (range[1] - range[0]) / first;
            try stack.append(a, .{ .{ range[0] + d * j, range[0] + d * (j + 1) }, 0 });
        }
        while (stack.pop()) |item| {
            const r, const depth = item;
            const mid = (r[0] + r[1]) / 2;
            var bent = false;
            if (depth < 7 and mid > r[0] and mid < r[1]) for (0..5) |i| {
                const c = other[0] + (other[1] - other[0]) * (float(i) + 0.5) / 5;
                var p: [5]Vec = undefined;
                for (&p, 0..) |*q, j| {
                    const t = r[0] + (r[1] - r[0]) * float(j) / 4;
                    q.* = if (k == 0) s.at(t, c) else s.at(c, t);
                }
                for (p[1..4]) |q| if (tol.bent(p[0], q, p[4])) {
                    bent = true;
                };
                if (bent) break;
            };
            if (bent) {
                try stack.append(a, .{ .{ mid, r[1] }, depth + 1 });
                try stack.append(a, .{ .{ r[0], mid }, depth + 1 });
            } else if (r[1] < range[1]) try out.append(a, r[1]);
        }
        return s.merge(a, k, range, other, tol, out.items);
    }

    /// Drops stops that only the first cut into quarters called for.
    fn merge(s: Surface, a: Allocator, k: u1, range: [2]f64, other: [2]f64, tol: Tolerance, all: []const f64) Error![]f64 {
        var out: std.ArrayList(f64) = .empty;
        var from = range[0];
        for (all, 0..) |t, n| {
            const next = if (n + 1 < all.len) all[n + 1] else range[1];
            var bent = false;
            for (0..5) |i| {
                const c = other[0] + (other[1] - other[0]) * (float(i) + 0.5) / 5;
                var p: [5]Vec = undefined;
                for (&p, 0..) |*q, j| {
                    const w = from + (next - from) * float(j) / 4;
                    q.* = if (k == 0) s.at(w, c) else s.at(c, w);
                }
                for (p[1..4]) |q| if (tol.bent(p[0], q, p[4])) {
                    bent = true;
                };
            }
            if (!bent and next - from < (range[1] - range[0]) * 0.55) continue;
            if (!bent and !(if (k == 0) s.u else s.v).periodic) continue;
            try out.append(a, t);
            from = t;
        }
        return out.items;
    }

    /// Swept lines and circles are quadrics, which invert exactly.
    pub fn simplify(s: Surface, arena: Allocator) Error!Surface {
        const plain: Surface = switch (s.kind) {
            .extrusion => |e| switch (bare(e.path.curve)) {
                .line => |l| plane(.init(l.o, cross(l.d, e.d), l.d)),
                .ellipse => |c| if (@abs(c.a - c.b) <= 1e-9 * c.a and length(cross(c.f.z, unit(e.d))) < 1e-7)
                    cylinder(.init(c.f.o, c.f.z, c.f.x), c.a)
                else
                    return s,
                else => return s,
            },
            .revolution => |r| switch (bare(r.path.curve)) {
                .line => |l| line: {
                    const a = r.f.into(l.o);
                    const b = r.f.into(add(l.o, l.d));
                    const size = length(l.d) + std.math.hypot(a[0], a[1]);
                    // A line that misses the axis sweeps a hyperboloid.
                    if (@abs(a[0] * b[1] - a[1] * b[0]) > 1e-9 * size * size) return s;
                    const ra = std.math.hypot(a[0], a[1]);
                    const rb = std.math.hypot(b[0], b[1]) * @as(f64, if (a[0] * b[0] + a[1] * b[1] < 0) -1 else 1);
                    const rise = b[2] - a[2];
                    if (@abs(rise) < 1e-9 * size) break :line plane(.init(add(r.f.o, mul(r.f.z, a[2])), r.f.z, r.f.x));
                    const slope = (rb - ra) / rise;
                    if (@abs(slope) < 1e-9) break :line cylinder(r.f, ra);
                    if (@abs(slope) > 1e6) return s;
                    break :line cone(r.f, ra - a[2] * slope, slope);
                },
                .ellipse => |c| arc: {
                    if (@abs(c.a - c.b) > 1e-9 * c.a) return s;
                    const o = r.f.into(c.f.o);
                    const off = std.math.hypot(o[0], o[1]);
                    if (@abs(dot(c.f.z, r.f.z)) > 1e-7) return s;
                    if (off < 1e-7 * c.a) break :arc sphere(.init(c.f.o, r.f.z, r.f.x), c.a);
                    if (@abs(dot(c.f.z, sub(c.f.o, r.f.o))) > 1e-7 * (off + c.a)) return s;
                    if (off <= c.a) return s;
                    break :arc torus(.init(add(r.f.o, mul(r.f.z, o[2])), r.f.z, r.f.x), off, c.a);
                },
                else => return s,
            },
            else => return s,
        };
        var out = plain;
        const u = if (s.u.bounded()) s.u.lo + s.u.span() * 0.37 else 0.37;
        const v = if (s.v.bounded()) s.v.lo + s.v.span() * 0.41 else 0.41;
        const theirs = s.look(u, v);
        const uv = out.invert(theirs.p, null, 0);
        const ours = out.look(uv[0], uv[1]);
        out.flip = s.flip != (dot(cross(ours.du, ours.dv), cross(theirs.du, theirs.dv)) < 0);
        if ((out.kind == .sphere or out.kind == .torus) and s.kind == .revolution) {
            const r = s.kind.revolution;
            const size = spread(r.path.curve);
            var away: std.ArrayList(Vec) = .empty;
            for (0..5) |i| for (0..4) |j| {
                const p = out.at(tau * float(j) / 4, out.v.lo + out.v.span() * float(i) / 4);
                const at_v = r.path.nearest(p);
                const q = r.f.into(p);
                const c = r.f.into(r.path.curve.at(at_v));
                const off = std.math.hypot(std.math.hypot(q[0], q[1]) - std.math.hypot(c[0], c[1]), q[2] - c[2]);
                const angle = @mod(std.math.atan2(q[1], q[0]) - std.math.atan2(c[1], c[0]) - s.u.lo, tau);
                const round = std.math.hypot(q[0], q[1]) > size * 1e-3;
                if (off > size * 1e-3 or (round and angle > s.u.span() + 1e-3 and angle < tau - 1e-3)) try away.append(arena, p);
            };
            out.away = away.items;
        }
        return out;
    }

    pub fn at(s: Surface, u: f64, v: f64) Vec {
        switch (s.kind) {
            .plane => |f| return f.at(u, v, 0),
            .cylinder => |c| return c.f.at(c.r * @cos(u), c.r * @sin(u), v),
            .cone => |c| {
                const r = c.r + v * c.slope;
                return c.f.at(r * @cos(u), r * @sin(u), v);
            },
            .sphere => |c| return c.f.at(c.r * @cos(v) * @cos(u), c.r * @cos(v) * @sin(u), c.r * @sin(v)),
            .torus => |c| {
                const r = c.major + c.minor * @cos(v);
                return c.f.at(r * @cos(u), r * @sin(u), c.minor * @sin(v));
            },
            .spline => |p| return p.look(s.u.hold(u), s.v.hold(v)).p,
            .extrusion => |e| return add(e.path.curve.at(s.u.hold(u)), mul(e.d, v)),
            .revolution => |r| {
                const p = r.f.into(r.path.curve.at(s.v.hold(v)));
                const c = @cos(u);
                const n = @sin(u);
                return r.f.at(p[0] * c - p[1] * n, p[0] * n + p[1] * c, p[2]);
            },
            .ruled => |pair| {
                const f = s.u.hold(u);
                const a = pair[0].range();
                const b = pair[1].range();
                return lerp(pair[0].at(a[0] + (a[1] - a[0]) * f), pair[1].at(b[0] + (b[1] - b[0]) * f), s.v.hold(v));
            },
            .offset => |o| {
                const l = o.base.look(u, v);
                var n = unit(cross(l.du, l.dv));
                if (dot(n, n) == 0) {
                    // At a pole the normal is whatever it nears.
                    const mid = o.base.v.lo + o.base.v.span() / 2;
                    const near = o.base.look(u, v + (mid - v) * 1e-3);
                    n = unit(cross(near.du, near.dv));
                }
                return add(l.p, mul(n, o.by));
            },
        }
    }

    /// The file's normal somewhere in the middle.
    pub fn normal(s: Surface) Vec {
        const u = if (s.u.bounded()) s.u.lo + s.u.span() * 0.47 else 0;
        const v = if (s.v.bounded()) s.v.lo + s.v.span() * 0.47 else 0;
        const l = s.look(u, v);
        return mul(unit(cross(l.du, l.dv)), if (s.flip) -1 else 1);
    }

    fn look(s: Surface, u: f64, v: f64) Look {
        if (s.kind == .spline) return s.kind.spline.look(s.u.hold(u), s.v.hold(v));
        const hu = if (s.u.bounded()) s.u.span() * 1e-6 else 1e-3;
        const hv = if (s.v.bounded()) s.v.span() * 1e-6 else 1e-3;
        // One-sided at the end of a range that doesn't wrap.
        const ua = if (s.u.periodic) u - hu else @max(u - hu, s.u.lo);
        const ub = if (s.u.periodic) u + hu else @min(u + hu, s.u.hi);
        const va = if (s.v.periodic) v - hv else @max(v - hv, s.v.lo);
        const vb = if (s.v.periodic) v + hv else @min(v + hv, s.v.hi);
        return .{
            .p = s.at(u, v),
            .du = mul(sub(s.at(ub, v), s.at(ua, v)), 1 / @max(ub - ua, 1e-300)),
            .dv = mul(sub(s.at(u, vb), s.at(u, va)), 1 / @max(vb - va, 1e-300)),
        };
    }

    /// Parameters of the point of the surface nearest `p`. `hint` is a
    /// neighbour's answer and `near` the miss that makes it good enough.
    fn invert(s: Surface, p: Vec, hint: ?[2]f64, near: f64) [2]f64 {
        switch (s.kind) {
            .plane => |f| {
                const q = f.into(p);
                return .{ q[0], q[1] };
            },
            .cylinder => |c| {
                const q = c.f.into(p);
                return .{ std.math.atan2(q[1], q[0]), q[2] };
            },
            .cone => |c| {
                const q = c.f.into(p);
                const side: f64 = if (c.r + q[2] * c.slope < 0) -1 else 1;
                return .{ std.math.atan2(q[1] * side, q[0] * side), q[2] };
            },
            .sphere => |c| {
                const q = c.f.into(p);
                return .{ std.math.atan2(q[1], q[0]), std.math.atan2(q[2], std.math.hypot(q[0], q[1])) };
            },
            .torus => |c| {
                const q = c.f.into(p);
                return .{ std.math.atan2(q[1], q[0]), std.math.atan2(q[2], std.math.hypot(q[0], q[1]) - c.major) };
            },
            .extrusion => |e| {
                const u = e.path.nearest(p);
                return .{ u, dot(sub(p, e.path.curve.at(u)), e.d) / dot(e.d, e.d) };
            },
            .revolution => |r| {
                const v = r.path.nearest(p);
                const q = r.f.into(p);
                const c = r.f.into(r.path.curve.at(v));
                return .{ std.math.atan2(q[1], q[0]) - std.math.atan2(c[1], c[0]), v };
            },
            .spline, .ruled, .offset => {},
        }
        var best: [2]f64 = hint orelse .{ s.u.lo, s.v.lo };
        var miss = inf;
        if (hint) |h| {
            best, miss = s.chase(p, h);
            if (miss <= near) return best;
        }
        var top: [3]Seed = undefined;
        var far: [3]f64 = @splat(inf);
        for (s.seeds) |g| {
            const e = sub(g.p, p);
            const d = dot(e, e);
            if (d >= far[2]) continue;
            var k: usize = 2;
            while (k > 0 and d < far[k - 1]) : (k -= 1) {
                far[k] = far[k - 1];
                top[k] = top[k - 1];
            }
            far[k] = d;
            top[k] = g;
        }
        for (top, far) |g, d| if (d < inf) {
            const uv, const m = s.chase(p, g.uv);
            if (m < miss) {
                best = uv;
                miss = m;
            }
            if (miss <= near * 0.1) break;
        };
        return best;
    }

    /// Gauss-Newton towards `p`, sliding along the edges of the domain.
    fn chase(s: Surface, p: Vec, from: [2]f64) struct { [2]f64, f64 } {
        var uv = from;
        var best = from;
        var miss = inf;
        for (0..16) |_| {
            const l = s.look(uv[0], uv[1]);
            const d = sub(p, l.p);
            const m = length(d);
            if (m < miss) {
                const slow = m > miss * 0.999;
                miss = m;
                best = uv;
                if (slow) break;
            } else if (m > miss * 4) break;
            const a = dot(l.du, l.du);
            const b = dot(l.du, l.dv);
            const c = dot(l.dv, l.dv);
            const e = dot(d, l.du);
            const f = dot(d, l.dv);
            const det = a * c - b * b;
            var step: [2]f64 = if (det > 1e-12 * a * c)
                .{ (e * c - f * b) / det, (f * a - e * b) / det }
            else
                .{ if (a > 0) e / a else 0, if (c > 0) f / c else 0 };
            if (!s.u.periodic and ((uv[0] <= s.u.lo and step[0] < 0) or (uv[0] >= s.u.hi and step[0] > 0)))
                step = .{ 0, if (c > 0) f / c else 0 };
            if (!s.v.periodic and ((uv[1] <= s.v.lo and step[1] < 0) or (uv[1] >= s.v.hi and step[1] > 0)))
                step = .{ if (a > 0) e / a else 0, 0 };
            var still = true;
            for (&uv, step, [2]Axis{ s.u, s.v }) |*t, d0, axis| {
                const limit = axis.span() * 0.25;
                const dt = if (std.math.isFinite(d0)) std.math.clamp(d0, -limit, limit) else 0;
                if (@abs(dt) > axis.span() * 1e-12) still = false;
                t.* = if (axis.periodic) t.* + dt else std.math.clamp(t.* + dt, axis.lo, axis.hi);
            }
            if (still) break;
        }
        return .{ best, miss };
    }

    /// How much an evaluation costs next to a quadric's.
    fn cost(s: Surface) u64 {
        return switch (s.kind) {
            .spline => |p| 1 + (p.degree[0] + 1) * (p.degree[1] + 1) / 8,
            .extrusion => |e| 6 + e.path.seen.len / 32,
            .revolution => |r| 6 + r.path.seen.len / 32,
            .ruled => 12,
            .offset => |o| 4 * @min(o.base.cost(), 1 << 20),
            else => 1,
        };
    }
};

fn handed(f: Frame) f64 {
    return if (dot(cross(f.x, f.y), f.z) < 0) -1 else 1;
}

/// The curve under any trimming, whose extent the face's loops give.
fn bare(c: Curve) Curve {
    var it = c;
    while (true) switch (it) {
        .trimmed => |t| it = t.basis,
        .composite => |p| if (p.len == 1) {
            it = p[0].curve;
        } else return it,
        .polyline => |p| return if (p.len == 2) .{ .line = .{ .o = p[0], .d = sub(p[1], p[0]) } } else it,
        .spline => |s| {
            // A straight spline with even weights is a line.
            if (s.degree != 1 or s.points.len != 2 or s.points[0][3] != s.points[1][3]) return it;
            const r = it.range();
            const a = it.at(r[0]);
            return .{ .line = .{ .o = a, .d = sub(it.at(r[1]), a) } };
        },
        else => return it,
    };
}

fn spread(c: Curve) f64 {
    const r = c.range();
    const first = c.at(r[0]);
    var size: f64 = 0;
    for (1..9) |i| size = @max(size, distance(first, c.at(r[0] + (r[1] - r[0]) * float(i) / 8)));
    return size;
}

/// One use of an edge by a loop.
pub const Use = struct { edge: u32, back: bool = false };

const Edge = struct { ids: []const u32, used: bool = false };

/// Collects one shape's points, triangles and edges in its own units.
pub const Builder = struct {
    arena: Allocator,
    scratch: std.heap.ArenaAllocator,
    tol: Tolerance,
    /// Shared across the shapes of a model, so many small expensive
    /// faces are bounded as firmly as one large one.
    work: *u64,
    points: std.ArrayList(Vec) = .empty,
    triangles: std.ArrayList(mesh.Triangle) = .empty,
    lines: std.ArrayList(mesh.Line) = .empty,
    edges: std.ArrayList(Edge) = .empty,
    faces: usize = 0,
    failed: usize = 0,

    pub const max_work: u64 = 40_000_000;

    pub fn init(arena: Allocator, tol: Tolerance, work: *u64) Builder {
        return .{ .arena = arena, .scratch = .init(arena), .tol = tol, .work = work };
    }

    pub fn point(b: *Builder, p: Vec) Error!u32 {
        for (p) |c| if (!(@abs(c) <= 1e15)) return error.InvalidCad;
        if (b.points.items.len >= mesh.max_points) return error.CadTooLarge;
        try b.points.append(b.arena, p);
        return @intCast(b.points.items.len - 1);
    }

    pub fn spend(b: *Builder, n: u64) Error!void {
        b.work.* +|= n;
        if (b.work.* > max_work) return error.CadTooLarge;
    }

    pub fn edge(b: *Builder, ids: []const u32) Error!u32 {
        try b.edges.append(b.arena, .{ .ids = ids });
        return @intCast(b.edges.items.len - 1);
    }

    /// An edge through `samples` whose ends are points already added.
    pub fn sampled(b: *Builder, samples: []const Vec, first: u32, last: u32) Error!u32 {
        try b.spend(samples.len);
        const ids = try b.arena.alloc(u32, @max(2, samples.len));
        ids[0] = first;
        ids[ids.len - 1] = last;
        if (samples.len > 2) for (ids[1 .. ids.len - 1], samples[1 .. samples.len - 1]) |*id, p| {
            id.* = try b.point(p);
        };
        return b.edge(ids);
    }

    pub fn triangle(b: *Builder, v: [3]u32, color: ?Color) Error!void {
        if (b.triangles.items.len >= mesh.max_triangles) return error.CadTooLarge;
        try b.triangles.append(b.arena, .{ .v = v, .color = color });
    }

    /// Tessellates one face and counts it, or counts the failure. With
    /// `sense` the face lies left of its loops seen against the
    /// surface's normal; `outward` winds the triangles that way too.
    pub fn face(b: *Builder, s: Surface, loops: []const []const Use, sense: bool, outward: bool, color: ?Color) Error!void {
        _ = b.scratch.reset(.{ .retain_with_limit = 8 << 20 });
        b.faces += 1;
        var inner: std.ArrayList(Vec) = .empty;
        const kept = try b.dropSeams(loops, &inner);
        var rings: std.ArrayList([]const u32) = .empty;
        const a = b.scratch.allocator();
        for (kept) |loop| {
            var ids: std.ArrayList(u32) = .empty;
            for (loop) |use| {
                const e = &b.edges.items[use.edge];
                e.used = true;
                for (0..e.ids.len) |i| {
                    const id = e.ids[if (use.back) e.ids.len - 1 - i else i];
                    if (ids.items.len == 0 or ids.items[ids.items.len - 1] != id) try ids.append(a, id);
                }
            }
            while (ids.items.len > 1 and ids.items[0] == ids.items[ids.items.len - 1]) ids.items.len -= 1;
            if (ids.items.len > 1) try rings.append(a, ids.items);
        }
        // Edges that all came down to one chord bound a sliver too thin
        // to see, which is nothing rather than a failure.
        for (rings.items) |r| {
            if (r.len > 2) break;
        } else if (rings.items.len > 0) return;
        const marks = .{ b.triangles.items.len, b.points.items.len };
        var trim: Trim = .{ .b = b, .a = a, .s = s, .sense = sense != s.flip, .outward = outward != s.flip, .color = color, .inner = inner.items };
        trim.run(rings.items) catch |err| switch (err) {
            error.InvalidCad, error.UnsupportedCad => {
                b.failed += 1;
                b.triangles.items.len = marks[0];
                b.points.items.len = marks[1];
            },
            else => |e| return e,
        };
    }

    pub fn skip(b: *Builder) void {
        b.faces += 1;
        b.failed += 1;
    }

    /// Two opposite uses of an edge in one face are a seam or a slit.
    /// Taking both out leaves a loop on each side, or joins two loops.
    /// It ran through the face, which `inner` remembers.
    fn dropSeams(b: *Builder, loops: []const []const Use, inner: *std.ArrayList(Vec)) Error![]const []const Use {
        const a = b.scratch.allocator();
        var total: usize = 0;
        for (loops) |l| total += l.len;
        try b.spend(total);
        const uses = try a.alloc(Use, total);
        const next = try a.alloc(usize, total);
        const prev = try a.alloc(usize, total);
        const gone = try a.alloc(bool, total);
        @memset(gone, false);
        var open: std.AutoHashMapUnmanaged(u32, usize) = .empty;
        var n: usize = 0;
        for (loops) |l| {
            const first = n;
            for (l) |use| {
                uses[n] = use;
                next[n] = if (n + 1 - first < l.len) n + 1 else first;
                prev[n] = if (n > first) n - 1 else first + l.len - 1;
                n += 1;
            }
        }
        for (uses, 0..) |use, j| {
            const got = try open.getOrPut(a, use.edge);
            if (!got.found_existing) {
                got.value_ptr.* = j;
                continue;
            }
            const i = got.value_ptr.*;
            if (uses[i].back == use.back) continue;
            _ = open.remove(use.edge);
            const ids = b.edges.items[use.edge].ids;
            const k = ids.len / 2;
            try inner.append(a, lerp(b.points.items[ids[k - 1]], b.points.items[ids[k]], if (ids.len == 2) 0.5 else 1));
            const ends = [4]usize{ prev[i], next[i], prev[j], next[j] };
            next[ends[0]] = ends[3];
            prev[ends[3]] = ends[0];
            next[ends[2]] = ends[1];
            prev[ends[1]] = ends[2];
            gone[i] = true;
            gone[j] = true;
        }
        var kept: std.ArrayList([]const Use) = .empty;
        for (0..total) |from| {
            var loop: std.ArrayList(Use) = .empty;
            var at = from;
            while (!gone[at]) : (at = next[at]) {
                gone[at] = true;
                try loop.append(a, uses[at]);
            }
            if (loop.items.len > 0) try kept.append(a, loop.items);
        }
        return kept.items;
    }

    /// Lines for every edge some face used, except seams.
    pub fn outline(b: *Builder) Error!void {
        for (b.edges.items) |e| if (e.used) try b.strip(e.ids, null);
    }

    pub fn strip(b: *Builder, ids: []const u32, color: ?Color) Error!void {
        for (ids[0 .. ids.len - 1], ids[1..]) |p, q| {
            if (p == q) continue;
            if (b.lines.items.len >= mesh.max_lines) return error.CadTooLarge;
            try b.lines.append(b.arena, .{ .v = .{ p, q }, .color = color });
        }
    }

    /// A curve on its own, for wireframes.
    pub fn wire(b: *Builder, c: Curve, color: ?Color) Error!void {
        _ = b.scratch.reset(.retain_capacity);
        const a = b.scratch.allocator();
        var out: std.ArrayList(Vec) = .empty;
        const r = c.range();
        try c.sample(a, &out, r[0], r[1], b.tol);
        try b.spend(out.items.len);
        const ids = try a.alloc(u32, out.items.len);
        for (ids, out.items) |*id, p| id.* = try b.point(p);
        try b.strip(ids, color);
    }

    /// Adds everything drawn to `out`, placed by `at`. The colours are
    /// for what has none of its own. False when there was nothing.
    pub fn emit(b: *Builder, out: *mesh.Mesh, at: Affine, color: ?Color, lines: ?Color) Error!bool {
        const to = try b.arena.alloc(u32, b.points.items.len);
        defer b.arena.free(to);
        @memset(to, none);
        for (b.triangles.items) |t| {
            var v: [3]u32 = undefined;
            for (&v, t.v) |*o, i| o.* = try b.carry(out, at, to, i);
            try out.triangle(v, t.color orelse color);
        }
        for (b.lines.items) |l| {
            const v = [2]u32{ try b.carry(out, at, to, l.v[0]), try b.carry(out, at, to, l.v[1]) };
            try out.line(v, l.color orelse lines);
        }
        return b.triangles.items.len + b.lines.items.len > 0;
    }

    fn carry(b: *Builder, out: *mesh.Mesh, at: Affine, to: []u32, i: u32) Error!u32 {
        if (to[i] == none) to[i] = try out.point(at.apply(b.points.items[i]));
        return to[i];
    }

    /// The edges of an untrimmed surface's own domain, as loops.
    pub fn border(b: *Builder, s: Surface) Error![]const []const Use {
        if (!s.u.bounded() or !s.v.bounded()) return error.InvalidCad;
        const a = b.arena;
        var loops: std.ArrayList([]const Use) = .empty;
        const c = [4][2]f64{ .{ s.u.lo, s.v.lo }, .{ s.u.hi, s.v.lo }, .{ s.u.hi, s.v.hi }, .{ s.u.lo, s.v.hi } };
        var corner: [4]u32 = undefined;
        for (&corner, c) |*id, uv| id.* = try b.point(s.at(uv[0], uv[1]));
        if (s.u.periodic) {
            corner[1] = corner[0];
            corner[2] = corner[3];
        }
        if (s.v.periodic) {
            corner[3] = corner[0];
            corner[2] = corner[1];
        }
        for (s.pole, [2][2]usize{ .{ 0, 1 }, .{ 3, 2 } }) |pole, k| if (pole) {
            corner[k[1]] = corner[k[0]];
        };
        var whole: std.ArrayList(Use) = .empty;
        for (0..4) |i| {
            const j = (i + 1) % 4;
            const across = i % 2 == 0;
            if (across and s.pole[i / 2]) continue;
            // The side opposite is this one again, so both would cancel.
            if (if (across) s.v.periodic else s.u.periodic) continue;
            var list: std.ArrayList(Vec) = .empty;
            try list.append(a, s.at(c[i][0], c[i][1]));
            for (try s.stops(a, @intFromBool(!across), if (across) .{ s.u.lo, s.u.hi } else .{ s.v.lo, s.v.hi }, if (across) .{ c[i][1], c[i][1] } else .{ c[i][0], c[i][0] }, b.tol)) |t|
                try list.append(a, if (across) s.at(t, c[i][1]) else s.at(c[i][0], t));
            try list.append(a, s.at(c[j][0], c[j][1]));
            // Stops are found low to high; the far sides run back.
            if (i >= 2) std.mem.reverse(Vec, list.items[1 .. list.items.len - 1]);
            const use: Use = .{ .edge = try b.sampled(list.items, corner[i], corner[j]) };
            if (s.u.periodic or s.v.periodic) try loops.append(a, try a.dupe(Use, &.{use})) else try whole.append(a, use);
        }
        if (whole.items.len > 0) try loops.append(a, whole.items);
        return loops.items;
    }
};

/// One face on its way from loops to triangles.
const Trim = struct {
    b: *Builder,
    a: Allocator,
    s: Surface,
    sense: bool,
    outward: bool,
    color: ?Color,
    /// Points known to lie inside the face.
    inner: []const Vec,
    chains: std.ArrayList(Chain) = .empty,
    tri: Cdt = undefined,
    /// The rectangle of parameters triangulated, and whether its
    /// opposite sides are the same line on the surface.
    lo: [2]f64 = undefined,
    hi: [2]f64 = undefined,
    wraps: [2]bool = .{ false, false },
    scale: [2]f64 = undefined,
    size: [2]i64 = undefined,
    /// Integer units to one facet.
    facet: f64 = 1,
    sides: std.ArrayList([2]u32) = .empty,

    const Stop = struct { uv: [2]f64, id: u32 };
    const Chain = []Stop;

    fn run(t: *Trim, rings: []const []const u32) Error!void {
        switch (t.s.kind) {
            .sphere => t.aim(rings),
            .cone => |c| {
                const apex = -c.r / c.slope;
                var above: usize = 0;
                var below: usize = 0;
                for (rings) |r| for (r) |id| {
                    const z = c.f.into(t.b.points.items[id])[2] - apex;
                    if (z > t.b.tol.fine) above += 1;
                    if (z < -t.b.tol.fine) below += 1;
                };
                if (above > 0 and below > 0) {} else if (above > 0) {
                    t.s.v.lo = apex;
                    t.s.pole[0] = true;
                } else {
                    t.s.v.hi = apex;
                    t.s.pole[1] = true;
                }
            },
            else => {},
        }
        if (rings.len == 0 and !(t.s.u.periodic and t.s.v.bounded() and (t.s.v.periodic or (t.s.pole[0] and t.s.pole[1]))))
            return error.InvalidCad;
        try t.project(rings);
        const vote = try t.frame();
        try t.begin();
        for (t.chains.items) |chain| for (chain[0 .. chain.len - 1], chain[1..]) |p, q| try t.segment(p, q, 0);
        try t.classify(vote);
        try t.fill();
        try t.refine();
        try t.emit();
    }

    /// A sphere has no axis of its own, so point ours away from the
    /// loops and none of them meets a pole.
    fn aim(t: *Trim, rings: []const []const u32) void {
        const c = &t.s.kind.sphere;
        const h = std.math.sqrt1_2;
        const tries = [_]Vec{
            .{ 0, 0, 1 }, .{ 1, 0, 0 },  .{ 0, 1, 0 }, .{ h, h, 0 },  .{ h, -h, 0 },
            .{ h, 0, h }, .{ h, 0, -h }, .{ 0, h, h }, .{ 0, h, -h }, .{ 0.577, 0.577, 0.577 },
        };
        var best: f64 = 2;
        var axis: usize = 0;
        for (tries, 0..) |k, i| {
            var worst: f64 = 0;
            for (rings) |r| for (r) |id| {
                worst = @max(worst, @abs(dot(unit(c.f.into(t.b.points.items[id])), k)));
            };
            if (worst < best - 0.01) {
                best = worst;
                axis = i;
            }
            if (i == 0 and worst < 0.9) return;
        }
        const k = tries[axis];
        var f: Frame = .init(c.f.o, add(mul(c.f.x, k[0]), add(mul(c.f.y, k[1]), mul(c.f.z, k[2]))), c.f.x);
        if (handed(c.f) < 0) f.y = mul(f.y, -1);
        c.f = f;
    }

    /// Loops as unwound chains of parameters, broken where they pass
    /// through a pole, since any u will do there.
    fn project(t: *Trim, rings: []const []const u32) Error!void {
        const near = t.b.tol.fine * 0.1;
        // Only worth keeping for as long as one face needs them.
        if (rings.len > 0) try t.s.seed(t.a);
        const s = t.s;
        try t.b.spend(s.seeds.len * s.cost() / 4);
        for (rings) |ring| {
            const all = try t.a.alloc(Stop, ring.len);
            const at_pole = try t.a.alloc(bool, ring.len);
            var hint: ?[2]f64 = null;
            var start: ?usize = null;
            for (ring, all, at_pole, 0..) |id, *stop, *polar, i| {
                try t.b.spend(s.cost() * 4);
                const p = t.b.points.items[id];
                polar.* = false;
                for (s.pole, [2]f64{ s.v.lo, s.v.hi }) |pole, v| if (pole and distance(p, s.at(if (s.u.bounded()) s.u.lo else 0, v)) < near) {
                    polar.* = true;
                    stop.* = .{ .uv = .{ 0, v }, .id = id };
                };
                if (polar.*) {
                    start = i;
                    continue;
                }
                const uv = s.invert(p, hint, near);
                if (!std.math.isFinite(uv[0]) or !std.math.isFinite(uv[1])) return error.InvalidCad;
                hint = uv;
                stop.* = .{ .uv = uv, .id = id };
            }
            var chain: std.ArrayList(Stop) = .empty;
            const from = start orelse 0;
            // Around once, and back to where it started.
            for (0..ring.len + 1) |n| {
                const i = (from + n) % ring.len;
                var stop = all[i];
                if (at_pole[i]) {
                    if (chain.items.len > 1) {
                        stop.uv[0] = chain.items[chain.items.len - 1].uv[0];
                        try chain.append(t.a, stop);
                        try t.chains.append(t.a, chain.items);
                    }
                    chain = .empty;
                    try chain.append(t.a, stop);
                    continue;
                }
                if (chain.items.len > 0) {
                    const last = &chain.items[chain.items.len - 1];
                    if (chain.items.len == 1 and start != null) {
                        last.uv[0] = stop.uv[0];
                    } else for ([2]Axis{ s.u, s.v }, 0..) |axis, k| if (axis.periodic) {
                        stop.uv[k] = closestTurn(stop.uv[k], last.uv[k], axis.span());
                    };
                }
                try chain.append(t.a, stop);
            }
            if (start == null and chain.items.len > 1) try t.chains.append(t.a, chain.items);
        }
        if (rings.len > 0 and t.chains.items.len == 0) return error.InvalidCad;
    }

    /// Picks the rectangle to triangulate. True when only the loops'
    /// direction can say which side of them is the face.
    fn frame(t: *Trim) Error!bool {
        const s = &t.s;
        const open = !s.u.periodic or !(s.v.periodic or (s.pole[0] and s.pole[1]));
        const axes = [2]Axis{ s.u, s.v };
        var odd = false;
        for (axes, 0..) |axis, k| {
            if (!axis.periodic) continue;
            const period = axis.span();
            var at: std.ArrayList(f64) = .empty;
            for (t.chains.items) |c| for (c) |p| try at.append(t.a, @mod(p.uv[k] - axis.lo, period));
            std.mem.sort(f64, at.items, {}, std.sort.asc(f64));
            // Cut in the middle of the widest gap between samples, where
            // no sample can be on both sides at once.
            var cut: f64 = 0;
            var gap: f64 = 0;
            for (at.items, 0..) |x, i| {
                const next = if (i + 1 < at.items.len) at.items[i + 1] else at.items[0] + period;
                if (next - x > gap) {
                    gap = next - x;
                    cut = x + gap / 2;
                }
            }
            cut += axis.lo;
            var crossed = !open;
            for (t.chains.items) |c| {
                const base = @floor((c[0].uv[k] - cut) / period);
                for (c) |*p| {
                    p.uv[k] -= base * period;
                    if (@floor((p.uv[k] - cut) / period) != 0) crossed = true;
                }
                if (k == 0 and @abs(c[c.len - 1].uv[0] - c[0].uv[0]) > period / 2 and c[0].id == c[c.len - 1].id) odd = !odd;
            }
            t.wraps[k] = crossed;
            t.lo[k] = cut;
            t.hi[k] = cut + period;
        }
        for (axes, 0..) |axis, k| {
            if (t.wraps[k]) continue;
            var lo = inf;
            var hi = -inf;
            for (t.chains.items) |c| for (c) |p| {
                lo = @min(lo, p.uv[k]);
                hi = @max(hi, p.uv[k]);
            };
            var touched: [2]bool = .{ false, false };
            if (k == 1) for (&touched, s.pole, [2]f64{ axis.lo, axis.hi }) |*touch, pole, v| {
                touch.* = pole and (!open or odd or lo == v or hi == v);
            };
            if (touched[0]) lo = axis.lo;
            if (touched[1]) hi = axis.hi;
            const margin = (hi - lo) * 0.02;
            if (!(margin > 0) or !std.math.isFinite(margin)) return error.InvalidCad;
            t.lo[k] = if (touched[0]) lo else lo - margin;
            t.hi[k] = if (touched[1]) hi else hi + margin;
            if (k == 1) s.pole = touched;
        }
        return !open;
    }

    fn begin(t: *Trim) Error!void {
        const s = t.s;
        const us = try s.stops(t.a, 0, .{ t.lo[0], t.hi[0] }, .{ t.lo[1], t.hi[1] }, t.b.tol);
        const vs = try s.stops(t.a, 1, .{ t.lo[1], t.hi[1] }, .{ t.lo[0], t.hi[0] }, t.b.tol);
        try t.b.spend((us.len + vs.len) * s.cost() * 4);
        var reach: [2]f64 = @splat(0);
        for ([_]f64{ 0.2, 0.5, 0.8 }) |f| {
            const l = s.look(t.lo[0] + (t.hi[0] - t.lo[0]) * f, t.lo[1] + (t.hi[1] - t.lo[1]) * f);
            reach[0] = @max(reach[0], length(l.du) * (t.hi[0] - t.lo[0]));
            reach[1] = @max(reach[1], length(l.dv) * (t.hi[1] - t.lo[1]));
        }
        for (&reach) |*r| if (!(r.* > 0) or !std.math.isFinite(r.*)) {
            r.* = 1;
        };
        // Measured in facets, so Delaunay prefers triangles that are
        // long where the surface is straight and short where it bends.
        var facets: [2]f64 = undefined;
        const cu = reach[0] / float(us.len + 1);
        const cv = reach[1] / float(vs.len + 1);
        if (us.len == 0 and vs.len == 0) {
            facets = reach;
        } else {
            facets[0] = reach[0] / @max(1e-300, if (us.len == 0) @min(cu, 8 * cv) else cu);
            facets[1] = reach[1] / @max(1e-300, if (vs.len == 0) @min(cv, 8 * cu) else cv);
        }
        const most = @max(facets[0], facets[1]);
        t.facet = Cdt.extent / most;
        for (0..2) |k| {
            t.size[k] = @intFromFloat(@round(Cdt.extent * std.math.clamp(facets[k] / most, 1.0 / 4096.0, 1)));
            t.scale[k] = @as(f64, @floatFromInt(t.size[k])) / (t.hi[k] - t.lo[k]);
            if (!(t.scale[k] > 0) or !std.math.isFinite(t.scale[k])) return error.InvalidCad;
        }

        var pole: [2]u32 = undefined;
        for (&pole, s.pole, [2]f64{ s.v.lo, s.v.hi }) |*id, there, v| if (there) {
            id.* = try t.b.point(s.at(t.lo[0], v));
        };
        t.tri = .{ .a = t.a };
        var ids: [4]u32 = undefined;
        for (&ids, [4][2]f64{ t.lo, .{ t.hi[0], t.lo[1] }, t.hi, .{ t.lo[0], t.hi[1] } }, 0..) |*id, uv, i| {
            const top = i >= 2;
            id.* = if (s.pole[@intFromBool(top)])
                pole[@intFromBool(top)]
            else if (t.wraps[0] and (i == 1 or i == 2))
                ids[if (i == 1) 0 else 1]
            else if (t.wraps[1] and top)
                ids[3 - i]
            else
                try t.b.point(s.at(uv[0], uv[1]));
        }
        // The far top corner follows its own row, not the bottom one.
        if (t.wraps[0]) {
            if (t.wraps[1]) ids[3] = ids[0];
            ids[2] = ids[3];
        }
        try t.tri.init(t.size, ids);
    }

    fn quantize(t: *Trim, uv: [2]f64) [2]i64 {
        var out: [2]i64 = undefined;
        for (&out, uv, 0..) |*o, x, k| o.* = @intFromFloat(@round(std.math.clamp((x - t.lo[k]) * t.scale[k], 0, @as(f64, @floatFromInt(t.size[k])))));
        return out;
    }

    fn where(t: *Trim, vertex: u32) [2]f64 {
        const p = t.tri.at.items[vertex];
        return .{
            t.lo[0] + @as(f64, @floatFromInt(p[0])) / t.scale[0],
            t.lo[1] + @as(f64, @floatFromInt(p[1])) / t.scale[1],
        };
    }

    /// Adds one stretch of a loop, split where it crosses a cut.
    fn segment(t: *Trim, p0: Stop, q0: Stop, axis: usize) Error!void {
        var p = p0;
        var q = q0;
        for (axis..2) |k| {
            if (!t.wraps[k]) continue;
            const period = t.hi[k] - t.lo[k];
            const from = @floor((p.uv[k] - t.lo[k]) / period);
            const to = @floor((q.uv[k] - t.lo[k]) / period);
            p.uv[k] -= from * period;
            q.uv[k] -= from * period;
            if (from == to) continue;
            const edge = if (to > from) t.hi[k] else t.lo[k];
            const f = std.math.clamp((edge - p.uv[k]) / (q.uv[k] - p.uv[k]), 0, 1);
            const pts = t.b.points.items;
            var mid: Stop = .{
                .uv = .{ p.uv[0] + (q.uv[0] - p.uv[0]) * f, p.uv[1] + (q.uv[1] - p.uv[1]) * f },
                .id = try t.b.point(lerp(pts[p.id], pts[q.id], f)),
            };
            mid.uv[k] = edge;
            try t.segment(p, mid, k + 1);
            // The rest carries on from the opposite side.
            const back = if (to > from) -period else period;
            mid.uv[k] += back;
            q.uv[k] += back;
            return t.segment(mid, q, k + 1);
        }
        const a = try t.tri.insert(t.quantize(p.uv), p.id);
        const b = try t.tri.insert(t.quantize(q.uv), q.id);
        try t.b.spend(2);
        if (a == b) return;
        try t.tri.constrain(t.b, a, b);
        try t.sides.append(t.a, .{ a, b });
    }

    fn classify(t: *Trim, vote: bool) Error!void {
        const all = &t.tri;
        try all.paint();
        const face: bool = if (t.sides.items.len == 0) all.tris.items[0].inside else if (vote) side: {
            var sum: f64 = 0;
            // Seams beat directions, which some writers get wrong, and
            // so do the limits of the surface itself.
            for ([2][]const Vec{ t.inner, t.s.away }, [2]f64{ 1, -1 }) |known, way| for (known) |p| {
                const uv = t.s.invert(p, null, t.b.tol.fine * 0.1);
                if (!std.math.isFinite(uv[0]) or !std.math.isFinite(uv[1])) continue;
                const q = t.quantize(.{
                    if (t.wraps[0]) t.lo[0] + @mod(uv[0] - t.lo[0], t.hi[0] - t.lo[0]) else uv[0],
                    if (t.wraps[1]) t.lo[1] + @mod(uv[1] - t.lo[1], t.hi[1] - t.lo[1]) else uv[1],
                });
                sum += if (all.tris.items[all.locate(q).tri].inside) way else -way;
            };
            if (sum != 0) break :side sum > 0;
            for (t.sides.items) |e| {
                const f, const i = all.edgeOf(e[0], e[1]) orelse continue;
                const pts = t.b.points.items;
                const len = distance(pts[all.id.items[e[0]]], pts[all.id.items[e[1]]]);
                const tri = all.tris.items[f];
                const left = if (tri.v[(i + 1) % 3] == e[0]) tri.inside else if (tri.e[i].n != none) all.tris.items[tri.e[i].n].inside else !tri.inside;
                sum += if (left) len else -len;
            }
            if (sum == 0) return error.InvalidCad;
            break :side (sum > 0) == t.sense;
        } else outside: {
            // An open side of the rectangle can't be in the face.
            const low = all.tris.items[all.home.items[0]].inside;
            const high = all.tris.items[all.home.items[3]].inside;
            if (t.wraps[0] and !t.s.pole[0] and !t.s.pole[1] and low != high) return error.InvalidCad;
            break :outside !(if (t.wraps[0] and t.s.pole[0]) high else low);
        };
        for (all.tris.items) |*tri| tri.inside = tri.inside == face;
    }

    /// Points inside the face on a grid the surface's bends ask for.
    fn fill(t: *Trim) Error!void {
        const all = &t.tri;
        var lo: [2]i64 = t.size;
        var hi: [2]i64 = @splat(0);
        for (all.tris.items) |tri| if (tri.inside) for (tri.v) |v| for (0..2) |k| {
            lo[k] = @min(lo[k], all.at.items[v][k]);
            hi[k] = @max(hi[k], all.at.items[v][k]);
        };
        if (lo[0] >= hi[0] or lo[1] >= hi[1]) return error.InvalidCad;
        var range: [2][2]f64 = undefined;
        for (0..2) |k| range[k] = .{
            t.lo[k] + @as(f64, @floatFromInt(lo[k])) / t.scale[k],
            t.lo[k] + @as(f64, @floatFromInt(hi[k])) / t.scale[k],
        };
        const us = try t.s.stops(t.a, 0, range[0], range[1], t.b.tol);
        const vs = try t.s.stops(t.a, 1, range[1], range[0], t.b.tol);
        try t.b.spend((us.len + vs.len + 4) * t.s.cost() * 4);
        // Points on the cuts go in as pairs, so both sides match.
        for ([2][]const f64{ vs, us }, 0..) |stops, k| {
            const other = 1 - k;
            if (t.wraps[k]) for (stops) |x| {
                var uv: [2]f64 = undefined;
                uv[k] = t.lo[k];
                uv[other] = x;
                var q = t.quantize(uv);
                if (!t.roomy(q)) continue;
                const id = try t.b.point(t.s.at(uv[0], uv[1]));
                _ = try all.insert(q, id);
                q[k] = t.size[k];
                _ = try all.insert(q, id);
            };
        }
        for (t.s.pole, [2]f64{ t.lo[1], t.hi[1] }, [2]usize{ 0, 3 }) |pole, v, corner| if (pole) for (us) |u| {
            const q = t.quantize(.{ u, v });
            if (t.roomy(q)) _ = try all.insert(q, all.id.items[corner]);
        };
        const total = us.len * vs.len;
        const stride = 1 + total / 200_000;
        try t.b.spend(total / stride);
        for (us, 0..) |u, i| for (0..vs.len / stride) |j| {
            const v = vs[if (i % 2 == 0) j * stride else vs.len - 1 - j * stride];
            const q = t.quantize(.{ u, v });
            if (!t.roomy(q)) continue;
            try t.b.spend(t.s.cost());
            _ = try all.insert(q, try t.b.point(t.s.at(u, v)));
        };
    }

    /// Whether a grid point lands in the face and clear of its edges,
    /// where it would only make slivers.
    fn roomy(t: *Trim, q: [2]i64) bool {
        const all = &t.tri;
        const spot = all.locate(q);
        const tri = all.tris.items[spot.tri];
        if (!tri.inside or spot.vertex != null) return false;
        const near = 0.4 * t.facet;
        for (tri.v, tri.e, 0..) |v, e, i| {
            const a = all.at.items[v];
            if (std.math.hypot(@as(f64, @floatFromInt(a[0] - q[0])), @as(f64, @floatFromInt(a[1] - q[1]))) < near) return false;
            if (!e.fixed) continue;
            const b = all.at.items[tri.v[(i + 1) % 3]];
            const c = all.at.items[tri.v[(i + 2) % 3]];
            const area: f64 = @floatFromInt(Cdt.turnOf(b, c, q));
            if (area < near * std.math.hypot(@as(f64, @floatFromInt(c[0] - b[0])), @as(f64, @floatFromInt(c[1] - b[1])))) return false;
        }
        return true;
    }

    /// Splits edges that cut through a bend the grid didn't foresee.
    fn refine(t: *Trim) Error!void {
        if (t.s.kind == .plane) return;
        const all = &t.tri;
        const limit = @min(300_000, all.at.items.len * 9 + 4000);
        for (0..14) |_| {
            var changed = false;
            var f: usize = 0;
            const end = all.tris.items.len;
            while (f < end) : (f += 1) {
                const tri = all.tris.items[f];
                if (!tri.inside or tri.done) continue;
                all.tris.items[f].done = true;
                try t.b.spend(t.s.cost());
                var worst: ?struct { [2]f64, Vec } = null;
                var longest: f64 = 0;
                for (tri.e, 0..) |e, i| {
                    // A finished neighbour has looked at this edge.
                    if (e.fixed or e.n == none or all.tris.items[e.n].done) continue;
                    const v = tri.v[(i + 1) % 3];
                    const w = tri.v[(i + 2) % 3];
                    const a = t.b.points.items[all.id.items[v]];
                    const b = t.b.points.items[all.id.items[w]];
                    const len = distance(a, b);
                    if (len <= longest) continue;
                    var x = t.where(v);
                    var y = t.where(w);
                    // Any u is right at a pole, so take the neighbour's.
                    if (t.atPole(v)) x[0] = y[0];
                    if (t.atPole(w)) y[0] = x[0];
                    const mid = [2]f64{ (x[0] + y[0]) / 2, (x[1] + y[1]) / 2 };
                    const l = t.s.look(mid[0], mid[1]);
                    // Only height above the chord counts: halfway in
                    // parameters is rarely halfway along it.
                    const d = sub(l.p, lerp(a, b, 0.5));
                    const n = unit(cross(l.du, l.dv));
                    const stray = if (dot(n, n) > 0) @abs(dot(d, n)) else length(d);
                    if (stray <= t.b.tol.fine * 0.05) continue;
                    // Length says little about how far a long edge of a
                    // cylinder leans round it, but the normals do.
                    const o = t.s.look(x[0], x[1]);
                    const lean = length(cross(n, unit(cross(o.du, o.dv))));
                    if (stray <= t.b.tol.chord * 2 and lean <= @as(f64, if (stray > t.b.tol.fine) 0.122 else 0.194)) continue;
                    const p = l.p;
                    longest = len;
                    worst = .{ mid, p };
                }
                const mid, const p = worst orelse continue;
                const q = t.quantize(mid);
                const spot = all.locate(q);
                if (spot.vertex != null or !all.tris.items[spot.tri].inside) continue;
                if (spot.edge) |i| if (all.tris.items[spot.tri].e[i].fixed or all.tris.items[spot.tri].e[i].n == none) continue;
                _ = try all.insert(q, try t.b.point(p));
                changed = true;
                if (all.at.items.len > limit) return;
            }
            if (!changed) break;
        }
    }

    fn atPole(t: *Trim, vertex: u32) bool {
        const v = t.tri.at.items[vertex][1];
        return (t.s.pole[0] and v == 0) or (t.s.pole[1] and v == t.size[1]);
    }

    fn emit(t: *Trim) Error!void {
        var any = false;
        for (t.tri.tris.items) |tri| {
            if (!tri.inside) continue;
            const v = [3]u32{ t.tri.id.items[tri.v[0]], t.tri.id.items[tri.v[1]], t.tri.id.items[tri.v[2]] };
            if (v[0] == v[1] or v[1] == v[2] or v[2] == v[0]) continue;
            try t.b.triangle(if (t.outward) v else .{ v[0], v[2], v[1] }, t.color);
            any = true;
        }
        if (!any) return error.InvalidCad;
    }
};

const none = std.math.maxInt(u32);

/// Constrained Delaunay triangulation of points in a rectangle.
const Cdt = struct {
    a: Allocator,
    at: std.ArrayList([2]i64) = .empty,
    /// The builder's point for each vertex. Cuts and poles give several
    /// vertices the same one.
    id: std.ArrayList(u32) = .empty,
    /// Some triangle at each vertex.
    home: std.ArrayList(u32) = .empty,
    tris: std.ArrayList(Tri) = .empty,
    last: u32 = 0,
    dirty: std.ArrayList(u32) = .empty,
    todo: std.ArrayList(struct { a: u32, b: u32, odd: bool }) = .empty,
    crossed: std.ArrayList([2]u32) = .empty,
    fresh: std.ArrayList([2]u32) = .empty,

    /// Products of four coordinate differences fit an i128 easily.
    const extent = 1 << 28;

    /// `odd` when the loops pass an odd number of times, so that the
    /// face is on one side only.
    const Side = struct { n: u32 = none, fixed: bool = false, odd: bool = false };
    /// Counterclockwise; side i is opposite corner i.
    const Tri = struct { v: [3]u32, e: [3]Side, inside: bool = false, done: bool = false };
    const Spot = struct { tri: u32, edge: ?usize = null, vertex: ?u32 = null };

    fn init(c: *Cdt, size: [2]i64, ids: [4]u32) Error!void {
        try c.at.appendSlice(c.a, &.{ .{ 0, 0 }, .{ size[0], 0 }, size, .{ 0, size[1] } });
        try c.id.appendSlice(c.a, &ids);
        try c.home.appendSlice(c.a, &.{ 0, 0, 0, 1 });
        try c.tris.append(c.a, .{ .v = .{ 0, 1, 2 }, .e = .{ .{}, .{ .n = 1 }, .{} } });
        try c.tris.append(c.a, .{ .v = .{ 0, 2, 3 }, .e = .{ .{}, .{}, .{ .n = 0 } } });
    }

    /// Twice the signed area: positive when `r` is left of `p` to `q`.
    fn turnOf(p: [2]i64, q: [2]i64, r: [2]i64) i64 {
        return (q[0] - p[0]) * (r[1] - p[1]) - (q[1] - p[1]) * (r[0] - p[0]);
    }

    fn side(c: *Cdt, p: u32, q: u32, r: u32) i64 {
        return turnOf(c.at.items[p], c.at.items[q], c.at.items[r]);
    }

    fn inCircle(c: *Cdt, p: u32, q: u32, r: u32, s: u32) bool {
        const d = c.at.items[s];
        var m: [3][2]i64 = undefined;
        for (&m, [3]u32{ p, q, r }) |*o, v| o.* = .{ c.at.items[v][0] - d[0], c.at.items[v][1] - d[1] };
        var sum: i128 = 0;
        for (0..3) |i| {
            const e = m[i];
            const f = m[(i + 1) % 3];
            const g = m[(i + 2) % 3];
            sum += @as(i128, e[0] * e[0] + e[1] * e[1]) * (f[0] * g[1] - f[1] * g[0]);
        }
        return sum > 0;
    }

    fn corner(t: Tri, v: u32) usize {
        return if (t.v[0] == v) 0 else if (t.v[1] == v) 1 else 2;
    }

    fn facing(t: Tri, n: u32) usize {
        return if (t.e[0].n == n) 0 else if (t.e[1].n == n) 1 else 2;
    }

    /// Walks towards `p` from the last place touched.
    fn locate(c: *Cdt, p: [2]i64) Spot {
        const tris = c.tris.items;
        var t = c.last;
        var steps: usize = 0;
        walk: while (steps < tris.len + 16) : (steps += 1) {
            const tri = tris[t];
            // Starting from a different side each time keeps the walk
            // from circling.
            for (0..3) |k| {
                const i = (k + steps) % 3;
                if (tri.e[i].n != none and turnOf(c.at.items[tri.v[(i + 1) % 3]], c.at.items[tri.v[(i + 2) % 3]], p) < 0) {
                    t = tri.e[i].n;
                    continue :walk;
                }
            }
            break;
        } else for (tris, 0..) |tri, i| {
            t = @intCast(i);
            for (0..3) |k| {
                if (turnOf(c.at.items[tri.v[(k + 1) % 3]], c.at.items[tri.v[(k + 2) % 3]], p) < 0) break;
            } else break;
        }
        c.last = t;
        const tri = tris[t];
        var spot: Spot = .{ .tri = t };
        for (tri.v) |v| if (std.meta.eql(c.at.items[v], p)) {
            spot.vertex = v;
        };
        for (0..3) |i| if (turnOf(c.at.items[tri.v[(i + 1) % 3]], c.at.items[tri.v[(i + 2) % 3]], p) == 0) {
            spot.edge = i;
        };
        return spot;
    }

    fn relink(c: *Cdt, t: u32, from: u32, to: u32) void {
        if (t == none) return;
        const tri = &c.tris.items[t];
        tri.e[facing(tri.*, from)].n = to;
    }

    fn insert(c: *Cdt, p: [2]i64, id: u32) Error!u32 {
        const spot = c.locate(p);
        if (spot.vertex) |v| return v;
        const n: u32 = @intCast(c.at.items.len);
        if (n >= mesh.max_points) return error.CadTooLarge;
        try c.at.append(c.a, p);
        try c.id.append(c.a, id);
        try c.home.append(c.a, spot.tri);
        const t = spot.tri;
        const next: u32 = @intCast(c.tris.items.len);
        const old = c.tris.items[t];
        c.dirty.clearRetainingCapacity();
        if (spot.edge) |i| {
            const a = old.v[i];
            const b = old.v[(i + 1) % 3];
            const d = old.v[(i + 2) % 3];
            const split = old.e[i];
            const u = split.n;
            const far = if (u == none) none else next + 1;
            c.tris.items[t] = .{ .v = .{ a, b, n }, .e = .{ .{ .n = far, .fixed = split.fixed, .odd = split.odd }, .{ .n = next }, old.e[(i + 2) % 3] }, .inside = old.inside };
            try c.tris.append(c.a, .{ .v = .{ a, n, d }, .e = .{ split, old.e[(i + 1) % 3], .{ .n = t } }, .inside = old.inside });
            c.relink(old.e[(i + 1) % 3].n, t, next);
            c.home.items[d] = next;
            c.home.items[b] = t;
            try c.dirty.appendSlice(c.a, &.{ t, next });
            if (u != none) {
                const o = c.tris.items[u];
                const j = facing(o, t);
                const s = o.v[j];
                c.tris.items[u] = .{ .v = .{ s, d, n }, .e = .{ .{ .n = next, .fixed = split.fixed, .odd = split.odd }, .{ .n = next + 1 }, o.e[(j + 2) % 3] }, .inside = o.inside };
                try c.tris.append(c.a, .{ .v = .{ s, n, b }, .e = .{ .{ .n = t, .fixed = split.fixed, .odd = split.odd }, o.e[(j + 1) % 3], .{ .n = u } }, .inside = o.inside });
                c.relink(o.e[(j + 1) % 3].n, u, next + 1);
                c.home.items[s] = u;
                c.home.items[b] = next + 1;
                try c.dirty.appendSlice(c.a, &.{ u, next + 1 });
            }
        } else {
            const v = old.v;
            const e = old.e;
            c.tris.items[t] = .{ .v = .{ n, v[1], v[2] }, .e = .{ e[0], .{ .n = next }, .{ .n = next + 1 } }, .inside = old.inside };
            try c.tris.append(c.a, .{ .v = .{ n, v[2], v[0] }, .e = .{ e[1], .{ .n = next + 1 }, .{ .n = t } }, .inside = old.inside });
            try c.tris.append(c.a, .{ .v = .{ n, v[0], v[1] }, .e = .{ e[2], .{ .n = t }, .{ .n = next } }, .inside = old.inside });
            c.relink(e[1].n, t, next);
            c.relink(e[2].n, t, next + 1);
            c.home.items[v[0]] = next;
            c.home.items[v[1]] = t;
            c.home.items[v[2]] = t;
            try c.dirty.appendSlice(c.a, &.{ t, next, next + 1 });
        }
        while (c.dirty.pop()) |f| {
            const tri = c.tris.items[f];
            const i = corner(tri, n);
            const e = tri.e[i];
            if (e.fixed or e.n == none) continue;
            const o = c.tris.items[e.n];
            if (!c.inCircle(tri.v[0], tri.v[1], tri.v[2], o.v[facing(o, f)])) continue;
            c.flip(f, i);
            try c.dirty.appendSlice(c.a, &.{ f, e.n });
        }
        return n;
    }

    fn flip(c: *Cdt, t: u32, i: usize) void {
        const one = c.tris.items[t];
        const u = one.e[i].n;
        const two = c.tris.items[u];
        const j = facing(two, t);
        const p = one.v[i];
        const q = one.v[(i + 1) % 3];
        const r = one.v[(i + 2) % 3];
        const s = two.v[j];
        const qs = two.e[(j + 1) % 3];
        const sr = two.e[(j + 2) % 3];
        const rp = one.e[(i + 1) % 3];
        const pq = one.e[(i + 2) % 3];
        c.tris.items[t] = .{ .v = .{ p, q, s }, .e = .{ qs, .{ .n = u }, pq }, .inside = one.inside };
        c.tris.items[u] = .{ .v = .{ p, s, r }, .e = .{ sr, rp, .{ .n = t } }, .inside = one.inside };
        c.relink(qs.n, u, t);
        c.relink(rp.n, t, u);
        c.home.items[p] = t;
        c.home.items[q] = t;
        c.home.items[s] = t;
        c.home.items[r] = u;
    }

    /// The triangles around a vertex, one way and then, from a border,
    /// the other.
    const Fan = struct {
        c: *Cdt,
        v: u32,
        t: u32,
        back: bool = false,

        fn next(f: *Fan) ?struct { u32, usize } {
            if (f.t == none) {
                if (f.back) return null;
                f.back = true;
                const home = f.c.home.items[f.v];
                const tri = f.c.tris.items[home];
                f.t = tri.e[(corner(tri, f.v) + 2) % 3].n;
                if (f.t == none) return null;
            }
            const t = f.t;
            const tri = f.c.tris.items[t];
            const i = corner(tri, f.v);
            f.t = tri.e[(i + @as(usize, if (f.back) 2 else 1)) % 3].n;
            if (!f.back and f.t == f.c.home.items[f.v]) {
                f.t = none;
                f.back = true;
            }
            return .{ t, i };
        }
    };

    fn around(c: *Cdt, v: u32) Fan {
        return .{ .c = c, .v = v, .t = c.home.items[v] };
    }

    /// A triangle with the edge `p` to `q` and the side it is.
    fn edgeOf(c: *Cdt, p: u32, q: u32) ?struct { u32, usize } {
        var fan = c.around(p);
        while (fan.next()) |hit| {
            const t, const i = hit;
            const tri = c.tris.items[t];
            if (tri.v[(i + 1) % 3] == q) return .{ t, (i + 2) % 3 };
            if (tri.v[(i + 2) % 3] == q) return .{ t, (i + 1) % 3 };
        }
        return null;
    }

    fn mark(c: *Cdt, t: u32, i: usize, fixed: bool, odd: bool) void {
        const e = &c.tris.items[t].e[i];
        e.fixed = fixed;
        e.odd = odd;
        if (e.n == none) return;
        const o = &c.tris.items[e.n];
        const f = &o.e[facing(o.*, t)];
        f.fixed = fixed;
        f.odd = odd;
    }

    /// Makes `a` to `b` an edge, through any points on it, splitting
    /// earlier constraints it crosses.
    fn constrain(c: *Cdt, b: *Builder, from: u32, to: u32) Error!void {
        c.todo.clearRetainingCapacity();
        try c.todo.append(c.a, .{ .a = from, .b = to, .odd = true });
        var spent: usize = 0;
        next: while (c.todo.pop()) |job| {
            if (job.a == job.b) continue;
            spent += 1;
            // Rounded crossings can breed more crossings, though only
            // a file made for it gets anywhere near this.
            if (spent > 4000) return error.InvalidCad;
            const p = job.a;
            const goal = c.at.items[job.b];
            const start = c.at.items[p];
            var hit: ?struct { u32, usize } = null;
            var fan = c.around(p);
            while (fan.next()) |f| {
                try b.spend(1);
                const t, const i = f;
                const tri = c.tris.items[t];
                const r = tri.v[(i + 1) % 3];
                const l = tri.v[(i + 2) % 3];
                for ([2]u32{ r, l }, [2]usize{ (i + 2) % 3, (i + 1) % 3 }) |v, e| {
                    if (v == job.b) {
                        const was = tri.e[e];
                        c.mark(t, e, true, was.odd != job.odd);
                        continue :next;
                    }
                    const at = c.at.items[v];
                    const ahead = (goal[0] - start[0]) * (at[0] - start[0]) + (goal[1] - start[1]) * (at[1] - start[1]);
                    if (ahead > 0 and turnOf(start, goal, at) == 0) {
                        try c.todo.append(c.a, .{ .a = v, .b = job.b, .odd = job.odd });
                        try c.todo.append(c.a, .{ .a = p, .b = v, .odd = job.odd });
                        continue :next;
                    }
                }
                if (turnOf(start, goal, c.at.items[r]) < 0 and turnOf(start, goal, c.at.items[l]) > 0) {
                    hit = .{ t, i };
                    break;
                }
            }
            var t, var i = hit orelse return error.InvalidCad;
            c.crossed.clearRetainingCapacity();
            while (true) {
                try b.spend(1);
                const tri = c.tris.items[t];
                const e = tri.e[i];
                const r = tri.v[(i + 1) % 3];
                const l = tri.v[(i + 2) % 3];
                if (e.n == none) return error.InvalidCad;
                if (e.fixed) {
                    c.mark(t, i, false, false);
                    const x = c.at.items[r];
                    const y = c.at.items[l];
                    const dr: f64 = @floatFromInt(turnOf(start, goal, x));
                    const dl: f64 = @floatFromInt(turnOf(start, goal, y));
                    const f = dr / (dr - dl);
                    var m: [2]i64 = undefined;
                    for (&m, x, y) |*o, g, h| o.* = g + @as(i64, @intFromFloat(@round(f * @as(f64, @floatFromInt(h - g)))));
                    const pts = b.points.items;
                    const v = try c.insert(m, try b.point(lerp(pts[c.id.items[r]], pts[c.id.items[l]], f)));
                    try c.todo.appendSlice(c.a, &.{
                        .{ .a = r, .b = v, .odd = e.odd },
                        .{ .a = v, .b = l, .odd = e.odd },
                        .{ .a = v, .b = job.b, .odd = job.odd },
                        .{ .a = p, .b = v, .odd = job.odd },
                    });
                    continue :next;
                }
                try c.crossed.append(c.a, .{ r, l });
                const o = c.tris.items[e.n];
                const j = facing(o, t);
                const v = o.v[j];
                if (v == job.b) break;
                const s = turnOf(start, goal, c.at.items[v]);
                if (s == 0) {
                    try c.todo.append(c.a, .{ .a = v, .b = job.b, .odd = job.odd });
                    try c.todo.append(c.a, .{ .a = p, .b = v, .odd = job.odd });
                    continue :next;
                }
                t = e.n;
                i = if (s > 0) (j + 1) % 3 else (j + 2) % 3;
            }
            try c.clear(b, p, job.b);
            const f, const k = c.edgeOf(p, job.b) orelse return error.InvalidCad;
            c.mark(f, k, true, job.odd);
            for (0..3) |_| for (c.fresh.items) |*pair| {
                const g, const s = c.edgeOf(pair[0], pair[1]) orelse continue;
                const tri = c.tris.items[g];
                if (tri.e[s].fixed or tri.e[s].n == none) continue;
                const o = c.tris.items[tri.e[s].n];
                const v = o.v[facing(o, g)];
                if (!c.inCircle(tri.v[0], tri.v[1], tri.v[2], v)) continue;
                c.flip(g, s);
                pair.* = .{ tri.v[s], v };
            };
        }
    }

    /// Flips every edge that crosses `a` to `b` until none does.
    fn clear(c: *Cdt, builder: *Builder, a: u32, b: u32) Error!void {
        c.fresh.clearRetainingCapacity();
        var head: usize = 0;
        const limit = c.crossed.items.len * (c.crossed.items.len + 8) * 4;
        while (head < c.crossed.items.len) : (head += 1) {
            if (head > limit) return error.InvalidCad;
            try builder.spend(1);
            const pair = c.crossed.items[head];
            const t, const i = c.edgeOf(pair[0], pair[1]) orelse return error.InvalidCad;
            const tri = c.tris.items[t];
            const r = tri.v[i];
            const o = c.tris.items[tri.e[i].n];
            const s = o.v[facing(o, t)];
            if (c.side(r, tri.v[(i + 1) % 3], s) <= 0 or c.side(r, s, tri.v[(i + 2) % 3]) <= 0) {
                try c.crossed.append(c.a, pair);
                continue;
            }
            c.flip(t, i);
            const x = c.side(a, b, r);
            const y = c.side(a, b, s);
            const list = if ((x > 0 and y < 0) or (x < 0 and y > 0)) &c.crossed else &c.fresh;
            try list.append(c.a, .{ r, s });
        }
    }

    /// Two colours, changing at every edge the loops pass an odd
    /// number of times. Which one is the face is for the caller.
    fn paint(c: *Cdt) Error!void {
        const tris = c.tris.items;
        for (tris) |*t| t.done = false;
        c.dirty.clearRetainingCapacity();
        try c.dirty.append(c.a, 0);
        tris[0].done = true;
        tris[0].inside = false;
        while (c.dirty.pop()) |t| for (tris[t].e) |e| {
            if (e.n == none or tris[e.n].done) continue;
            tris[e.n].done = true;
            tris[e.n].inside = tris[t].inside != e.odd;
            try c.dirty.append(c.a, e.n);
        };
        for (tris) |*t| t.done = false;
    }
};

fn testArea(b: *const Builder) f64 {
    var sum: f64 = 0;
    for (b.triangles.items) |t| {
        const p = b.points.items;
        sum += length(cross(sub(p[t.v[1]], p[t.v[0]]), sub(p[t.v[2]], p[t.v[0]]))) / 2;
    }
    return sum;
}

fn testRing(b: *Builder, f: Frame, r: f64) !u32 {
    const p = f.at(r, 0, 0);
    const id = try b.point(p);
    const samples = try sampleEdge(b.arena, .{ .ellipse = .{ .f = f, .a = r, .b = r } }, p, p, true, true, b.tol);
    return b.sampled(samples, id, id);
}

test "closed surfaces and seams give whole faces of the right area" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var work: u64 = 0;
    const tol: Tolerance = .of(10, 10);
    const near = std.testing.expectApproxEqRel;

    var ball: Builder = .init(a, tol, &work);
    try ball.face(.sphere(.{}, 5), &.{}, true, true, null);
    try near(@as(f64, 100 * pi), testArea(&ball), 0.01);

    // A tube whose loop runs round, up the seam, back and down it.
    var tube: Builder = .init(a, tol, &work);
    const low = try testRing(&tube, .{}, 2);
    const high = try testRing(&tube, .{ .o = .{ 0, 0, 10 } }, 2);
    const seam = try tube.sampled(&.{}, tube.edges.items[low].ids[0], tube.edges.items[high].ids[0]);
    try tube.face(.cylinder(.{}, 2), &.{&.{ .{ .edge = low }, .{ .edge = seam }, .{ .edge = high, .back = true }, .{ .edge = seam, .back = true } }}, true, true, null);
    try near(@as(f64, 40 * pi), testArea(&tube), 0.01);
    try tube.outline();
    // Both rims are drawn and the seam isn't.
    try std.testing.expectEqual(tube.edges.items[low].ids.len + tube.edges.items[high].ids.len - 2, tube.lines.items.len);

    // One loop on a cone leaves its tip.
    var tip: Builder = .init(a, tol, &work);
    try tip.face(.cone(.{}, 3, -0.75), &.{&.{.{ .edge = try testRing(&tip, .{}, 3) }}}, true, true, null);
    try near(@as(f64, 15 * pi), testArea(&tip), 0.01);
    try std.testing.expectEqual(@as(usize, 0), ball.failed + tube.failed + tip.failed);
}

test "a plane keeps its hole, and crossed loops don't hang" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var work: u64 = 0;
    var b: Builder = .init(a, .of(10, 10), &work);
    var uses: [4]Use = undefined;
    var ids: [4]u32 = undefined;
    for (&ids, [4]Vec{ .{ -5, -5, 0 }, .{ 5, -5, 0 }, .{ 5, 5, 0 }, .{ -5, 5, 0 } }) |*id, p| id.* = try b.point(p);
    for (&uses, 0..) |*u, i| u.* = .{ .edge = try b.sampled(&.{}, ids[i], ids[(i + 1) % 4]) };
    // The hole's direction is wrong, which mustn't matter on a plane.
    const hole = try testRing(&b, .{}, 3);
    try b.face(.plane(.{}), &.{ &uses, &.{.{ .edge = hole }} }, true, true, null);
    try std.testing.expectApproxEqRel(@as(f64, 100 - 9 * pi), testArea(&b), 0.01);

    var tangle: Builder = .init(a, .of(10, 10), &work);
    var random: std.Random.DefaultPrng = .init(7);
    const loop = try a.alloc(Use, 40);
    const points = try a.alloc(u32, loop.len);
    for (points) |*id| id.* = try tangle.point(.{ random.random().float(f64), random.random().float(f64), 0 });
    for (loop, 0..) |*u, i| u.* = .{ .edge = try tangle.sampled(&.{}, points[i], points[(i + 1) % points.len]) };
    try tangle.face(.plane(.{}), &.{loop}, true, true, null);
    try std.testing.expect(testArea(&tangle) < 1);
}

test "a rational spline follows its circle and its patch the cylinder" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = std.math.sqrt1_2;
    const knots = [_]f64{ 0, 0, 0, 1, 1, 1 };
    const quarter: Curve = .{ .spline = try .init(a, 2, &knots, &.{ .{ 1, 0, 0 }, .{ 1, 1, 0 }, .{ 0, 1, 0 } }, &.{ 1, h, 1 }) };
    for (0..11) |i| try std.testing.expectApproxEqAbs(@as(f64, 1), length(quarter.at(float(i) / 10)), 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 0.3), try quarter.locate(a, quarter.at(0.3)), 1e-6);

    var work: u64 = 0;
    var b: Builder = .init(a, .of(1, 1), &work);
    const patch: Surface = try .spline(a, try .init(a, .{ 2, 1 }, .{ &knots, &.{ 0, 0, 1, 1 } }, .{ 3, 2 }, &.{
        .{ 1, 0, 0 }, .{ 1, 0, 1 }, .{ 1, 1, 0 }, .{ 1, 1, 1 }, .{ 0, 1, 0 }, .{ 0, 1, 1 },
    }, &.{ 1, 1, h, h, 1, 1 }));
    try b.face(patch, try b.border(patch), true, true, null);
    try std.testing.expectApproxEqRel(@as(f64, pi / 2.0), testArea(&b), 0.01);
    try std.testing.expectError(error.InvalidCad, Spline.init(a, 2, &.{ 0, 0, 1, 0, 1, 1 }, &.{ .{ 0, 0, 0 }, .{ 0, 0, 0 }, .{ 0, 0, 0 } }, null));
}
