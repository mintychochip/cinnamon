//! Frame-seekable stroke ribbons in local space. All storage uses the scene arena.
const std = @import("std");
const mesh = @import("mesh.zig");
const tr = @import("transform.zig");
const Vec = mesh.Vec;
const Allocator = std.mem.Allocator;

pub const Options = struct { layers: []const Layer };
pub const Layer = struct {
    drawings: []const Drawing,
    offset: Vec = @splat(0),
    normal: Vec = .{ 0, 0, 1 },
    visible: bool = true,
};
pub const Drawing = struct {
    frame: i32,
    interpolation: tr.Interpolation = .constant,
    strokes: []const Stroke,
};
pub const Stroke = struct {
    points: []const []const f64,
    thickness: f64 = 0.05,
    pressure: ?[]const f64 = null,
    cyclic: bool = false,
    fill: bool = false,
    join: enum { miter, bevel } = .miter,
    smoothing: u8 = 0,

    fn sample(s: Stroke, i: usize) Sample {
        const p = s.points[i];
        return .{ .p = .{ p[0], p[1], if (p.len == 3) p[2] else 0 }, .radius = s.thickness * 0.5 * (if (s.pressure) |v| v[i] else 1) };
    }
};

fn add(a: Vec, b: Vec) Vec {
    return .{ a[0] + b[0], a[1] + b[1], a[2] + b[2] };
}
fn scale(a: Vec, f: f64) Vec {
    return .{ a[0] * f, a[1] * f, a[2] * f };
}
fn dot(a: Vec, b: Vec) f64 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}
fn cross(a: Vec, b: Vec) Vec {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}
fn unit(v: Vec) !Vec {
    const len = @sqrt(dot(v, v));
    if (!(len > 1e-12)) return error.DegenerateStroke;
    return scale(v, 1 / len);
}
const Sample = struct {
    p: Vec,
    radius: f64,
    fn mix(x: Sample, y: Sample, t: f64) Sample {
        return .{ .p = add(scale(x.p, 1 - t), scale(y.p, t)), .radius = x.radius * (1 - t) + y.radius * t };
    }
};

fn validate(layer: Layer, budget: *usize) !void {
    if (layer.drawings.len == 0) return error.MissingDrawing;
    for (layer.offset ++ layer.normal) |x| if (!(@abs(x) <= 1e12)) return error.InvalidLayer;
    _ = try unit(layer.normal);
    var last: ?Drawing = null;
    for (layer.drawings) |d| {
        if (last) |prev| {
            if (prev.frame >= d.frame) return error.InvalidDrawingOrder;
            if (prev.interpolation != .constant) {
                if (prev.strokes.len != d.strokes.len) return error.IncompatibleDrawings;
                for (prev.strokes, d.strokes) |s, t| {
                    if (s.points.len != t.points.len or s.cyclic != t.cyclic or s.fill != t.fill) return error.IncompatibleDrawings;
                }
            }
        }
        for (d.strokes) |s| {
            const n = s.points.len;
            if (n > budget.*) return error.MeshTooLarge;
            budget.* -= n;
            if (n < 2 or (s.cyclic and n < 3) or (s.fill and !s.cyclic)) return error.InvalidStroke;
            if (!(s.thickness > 0 and s.thickness <= 1e6) or s.smoothing > 16) return error.InvalidStroke;
            if (s.pressure) |values| {
                if (values.len != n) return error.InvalidPressure;
                for (values) |v| if (!(v > 0 and v <= 1e6)) return error.InvalidPressure;
            }
            for (s.points) |p| {
                if (p.len != 2 and p.len != 3) return error.InvalidPoint;
                for (p) |x| if (!(@abs(x) <= 1e12)) return error.InvalidPoint;
            }
        }
        last = d;
    }
}

const Pair = [2]u32; // left, right in stroke travel direction
const Builder = struct {
    a: Allocator,
    vertices: std.ArrayList(Vec) = .empty,
    faces: std.ArrayList(mesh.Face) = .empty,

    fn vertex(b: *Builder, p: Vec) !u32 {
        const index = b.vertices.items.len;
        try b.vertices.append(b.a, p);
        return @intCast(index);
    }
    fn connect(b: *Builder, from: Pair, to: Pair) !void {
        try b.faces.append(b.a, try b.a.dupe(u32, &.{ from[0], from[1], to[1], to[0] }));
    }
    fn stroke(b: *Builder, layer: Layer, s: Stroke, target: Stroke, t: f64) !void {
        const n = s.points.len;
        var samples = try b.a.alloc(Sample, n);
        for (samples, 0..) |*v, i| {
            v.* = Sample.mix(s.sample(i), target.sample(i), t);
            v.p = add(v.p, layer.offset);
        }
        if (s.smoothing > 0) {
            var tmp = try b.a.alloc(Sample, n);
            for (0..s.smoothing) |_| {
                for (samples, 0..) |v, i| {
                    tmp[i] = if (!s.cyclic and (i == 0 or i + 1 == n)) v else Sample.mix(v, Sample.mix(samples[(i + n - 1) % n], samples[(i + 1) % n], 0.5), 0.5);
                }
                std.mem.swap([]Sample, &samples, &tmp);
            }
        }
        if (s.fill) {
            const face = try b.a.alloc(u32, n);
            for (samples, face) |v, *id| id.* = try b.vertex(v.p);
            // Validate the polygon with the same clipping rules as mesh export.
            _ = try @import("triangulation.zig").triangulate(b.a, .{ .vertices = b.vertices.items, .faces = &.{face} }, @intCast(n - 2));
            try b.faces.append(b.a, face);
        }
        const normal = try unit(layer.normal);
        const sides = try b.a.alloc(Vec, if (s.cyclic) n else n - 1);
        for (sides, 0..) |*side, i| {
            const dir = try unit(add(samples[(i + 1) % n].p, scale(samples[i].p, -1)));
            side.* = try unit(cross(normal, dir));
        }
        var first: Pair = undefined;
        var last: Pair = undefined;
        for (samples, 0..) |v, i| {
            const prev = sides[if (s.cyclic) (i + n - 1) % n else i -| 1];
            const next = sides[@min(i, sides.len - 1)];
            const bisector = try unit(add(prev, next));
            const reach = dot(bisector, prev);
            const delta = scale(bisector, v.radius / @max(0.25, reach));
            var incoming: Pair = undefined;
            var outgoing: Pair = undefined;
            if ((s.join == .bevel or reach < 0.25) and reach < 1 - 1e-10) {
                // Split only the outside corner; the inner edges share a vertex.
                const left = dot(cross(prev, next), normal) > 0;
                const sign: f64 = if (left) 1 else -1;
                const inner = try b.vertex(add(v.p, scale(delta, sign)));
                const p = try b.vertex(add(v.p, scale(prev, -sign * v.radius)));
                const q = try b.vertex(add(v.p, scale(next, -sign * v.radius)));
                incoming = if (left) .{ inner, p } else .{ p, inner };
                outgoing = if (left) .{ inner, q } else .{ q, inner };
                try b.faces.append(b.a, try b.a.dupe(u32, &.{ incoming[0], incoming[1], q }));
            } else {
                incoming = .{ try b.vertex(add(v.p, delta)), try b.vertex(add(v.p, scale(delta, -1))) };
                outgoing = incoming;
            }
            if (i == 0) first = incoming else try b.connect(last, incoming);
            last = outgoing;
        }
        if (s.cyclic) try b.connect(last, first);
    }
};

pub fn apply(a: Allocator, m: mesh.Mesh, o: Options, frame: i32) !mesh.Mesh {
    if (m.vertices.len != 0 or m.edges.len != 0 or m.faces.len != 0) return error.ExpectedEmptyMesh;
    if (o.layers.len == 0) return error.MissingLayer;
    var b = Builder{ .a = a };
    var budget: usize = 500_000;
    for (o.layers) |layer| {
        try validate(layer, &budget);
        if (!layer.visible) continue;
        var i: usize = 0;
        while (i + 1 < layer.drawings.len and layer.drawings[i + 1].frame <= frame) i += 1;
        const d = layer.drawings[i];
        var target = d;
        var t: f64 = 0;
        if (frame > d.frame and d.interpolation != .constant and i + 1 < layer.drawings.len) {
            target = layer.drawings[i + 1];
            const elapsed: f64 = @floatFromInt(@as(i64, frame) - d.frame);
            const span: f64 = @floatFromInt(@as(i64, target.frame) - d.frame);
            t = tr.interpolationFactor(d.interpolation, elapsed / span);
        }
        for (d.strokes, target.strokes) |s, to| try b.stroke(layer, s, to, t);
    }
    return mesh.init(a, b.vertices.items, b.faces.items);
}

const empty: mesh.Mesh = .{ .vertices = &.{}, .faces = &.{} };

test "independent layers, width interpolation, holds and backward seeks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const o = try std.json.parseFromSliceLeaky(Options, a,
        \\{"layers":[{"drawings":[
        \\ {"frame":-1,"interpolation":"linear","strokes":[{"points":[[0,0],[2,0]],"thickness":2,"pressure":[1,2]}]},
        \\ {"frame":3,"strokes":[{"points":[[0,2,4],[2,2,4]],"thickness":4}]}
        \\]}, {"offset":[0,0,1],"drawings":[{"frame":0,"strokes":[{"points":[[0,0],[1,0],[1,1]],"smoothing":1}]},{"frame":3,"strokes":[]}]}]}
    , .{});
    const end = try apply(a, empty, o, 6);
    try std.testing.expectEqual(4, end.vertices.len);
    try std.testing.expectEqual(Vec{ 0, 4, 4 }, end.vertices[0]);
    const mid = try apply(a, empty, o, 1);
    try std.testing.expectEqual(10, mid.vertices.len);
    try std.testing.expectEqual(Vec{ 0, 2.5, 2 }, mid.vertices[0]);
    try std.testing.expectEqual(Vec{ 2, -1, 2 }, mid.vertices[3]);
    try std.testing.expectEqual(Vec{ 0.75, 0.25, 1 }, scale(add(mid.vertices[6], mid.vertices[7]), 0.5));
    try std.testing.expectEqual(Vec{ 0, 1, 0 }, (try apply(a, empty, o, -3)).vertices[0]);
}

test "cyclic bevels and concave polygon fill" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const s = Stroke{ .points = &.{ &.{ 0, 0 }, &.{ 2, 0 }, &.{ 2, 2 }, &.{ 1, 1 }, &.{ 0, 2 } }, .cyclic = true, .fill = true, .join = .bevel };
    const out = try apply(arena.allocator(), empty, .{ .layers = &.{.{ .drawings = &.{.{ .frame = 1, .strokes = &.{s} }} }} }, 1);
    try std.testing.expectEqual(20, out.vertices.len);
    try std.testing.expectEqual(11, out.faces.len);
    try std.testing.expectEqual(5, out.faces[0].len);
    for (out.faces) |face| try std.testing.expect(mesh.normal(out.vertices, face)[2] > 0.99);
}

test "reject malformed drawings and incompatible tweens" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var strokes = [_]Stroke{.{ .points = &.{ &.{ 0, 0 }, &.{ 1, 0 } } }};
    var drawings = [_]Drawing{ .{ .frame = 1, .strokes = &strokes, .interpolation = .smooth }, .{ .frame = 2, .strokes = &.{} } };
    const o = Options{ .layers = &.{.{ .drawings = &drawings }} };
    try std.testing.expectError(error.IncompatibleDrawings, apply(a, empty, o, 1));
    drawings[1].frame = 1;
    try std.testing.expectError(error.InvalidDrawingOrder, apply(a, empty, o, 1));
    drawings[1].frame = 2;
    drawings[0].interpolation = .constant;
    strokes[0].pressure = &.{1};
    try std.testing.expectError(error.InvalidPressure, apply(a, empty, o, 1));
    strokes[0].pressure = null;
    strokes[0].points = &.{ &.{ 0, 0 }, &.{ 0, 0 } };
    try std.testing.expectError(error.DegenerateStroke, apply(a, empty, o, 1));
}
