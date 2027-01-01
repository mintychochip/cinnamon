//! Object-space skinning. Bones are listed parent first; rest and pose are local.
const std = @import("std");
const mesh = @import("mesh.zig");
const tr = @import("transform.zig");
const Matrix = mesh.Matrix;
const Vec = mesh.Vec;

pub const Weight = struct { vertex: u32, weight: f64 = 1 };
pub const Bone = struct {
    name: []const u8,
    parent: ?[]const u8 = null,
    rest: tr.Transform = .{},
    pose: tr.Transform = .{},
    keys: []const tr.Key = &.{},
    weights: []const Weight = &.{},
};
pub const Options = struct {
    bones: []const Bone,
    mode: enum { linear, dual_quaternion } = .linear,
};

const Joint = struct { bind: Matrix, posed: Matrix };

pub fn apply(a: std.mem.Allocator, m: mesh.Mesh, o: Options, frame: i32) !mesh.Mesh {
    if (o.bones.len == 0) return error.EmptyArmature;
    var joints: std.StringHashMapUnmanaged(Joint) = .empty;
    defer joints.deinit(a);
    const vertices = try a.dupe(Vec, m.vertices);
    errdefer a.free(vertices);
    const totals = try a.alloc(f64, vertices.len);
    defer a.free(totals);
    @memset(totals, 0);
    const blends = if (o.mode == .dual_quaternion) try a.alloc(Blend, vertices.len) else null;
    defer if (blends) |b| a.free(b);
    if (blends) |b| @memset(b, .{});

    for (o.bones) |bone| {
        if (bone.name.len == 0 or joints.contains(bone.name)) return error.InvalidBoneName;
        var bind = try tr.local(bone.rest);
        var posed = tr.mul(bind, try tr.local(try tr.sample(bone.pose, bone.keys, frame)));
        if (bone.parent) |name| {
            const parent = joints.get(name) orelse return error.InvalidBoneParent;
            bind = tr.mul(parent.bind, bind);
            posed = tr.mul(parent.posed, posed);
        }
        try joints.put(a, bone.name, .{ .bind = bind, .posed = posed });
        const skin = tr.mul(posed, try tr.inverse(bind));
        for (skin) |row| for (row) |x| if (!std.math.isFinite(x)) return error.NonFinite;
        const dq = if (blends != null) try Dual.fromMatrix(skin) else null;
        for (bone.weights) |w| {
            const i = w.vertex;
            if (i >= vertices.len or !std.math.isFinite(w.weight) or w.weight < 0) return error.InvalidWeight;
            if (w.weight == 0) continue;
            totals[i] += w.weight;
            if (!std.math.isFinite(totals[i])) return error.InvalidWeight;
            if (blends) |b| {
                b[i].add(dq.?, w.weight);
            } else {
                // Running weighted mean, always acting on the original vertex.
                const p = tr.point(skin, m.vertices[i]);
                const t = w.weight / totals[i];
                for (&vertices[i], p) |*v, x| v.* = (1 - t) * v.* + t * x;
            }
        }
    }
    if (blends) |b| for (b, vertices, totals) |blend, *v, total| {
        if (total > 0) v.* = try blend.point(v.*);
    };
    var out = m;
    out.vertices = vertices;
    return mesh.validate(a, out);
}

const Q = @Vector(4, f64); // w, x, y, z
fn dot(a: Q, b: Q) f64 {
    return @reduce(.Add, a * b);
}
fn product(a: Q, b: Q) Q {
    return .{
        a[0] * b[0] - a[1] * b[1] - a[2] * b[2] - a[3] * b[3],
        a[0] * b[1] + a[1] * b[0] + a[2] * b[3] - a[3] * b[2],
        a[0] * b[2] - a[1] * b[3] + a[2] * b[0] + a[3] * b[1],
        a[0] * b[3] + a[1] * b[2] - a[2] * b[1] + a[3] * b[0],
    };
}

const Dual = struct {
    real: Q = @splat(0),
    dual: Q = @splat(0),

    fn fromMatrix(m: Matrix) !Dual {
        // Pick the largest quaternion component to avoid cancellation near pi.
        const x = m[0][0];
        const y = m[1][1];
        const z = m[2][2];
        const candidates = [_]f64{ 1 + x + y + z, 1 + x - y - z, 1 - x + y - z, 1 - x - y + z };
        var best: usize = 0;
        for (1..4) |i| if (candidates[i] > candidates[best]) {
            best = i;
        };
        const d = candidates[best];
        var q: [4]f64 = undefined;
        if (best == 0) {
            q = .{ d, m[2][1] - m[1][2], m[0][2] - m[2][0], m[1][0] - m[0][1] };
        } else {
            const i = best - 1;
            const j = (i + 1) % 3;
            const k = (i + 2) % 3;
            q[0] = m[k][j] - m[j][k];
            q[best] = d;
            q[j + 1] = m[i][j] + m[j][i];
            q[k + 1] = m[i][k] + m[k][i];
        }
        const length = @sqrt(dot(q, q));
        for (&q) |*component| component.* /= length;
        // Round-trip the rotation to reject shear, scale and reflection.
        const rotation = try tr.local(.{ .quaternion = q });
        for (0..3) |i| for (0..3) |j| {
            if (@abs(rotation[i][j] - m[i][j]) > 1e-9) return error.NonRigidSkin;
        };
        return .{ .real = q, .dual = product(.{ 0, m[0][3] / 2, m[1][3] / 2, m[2][3] / 2 }, q) };
    }
};

const Blend = struct {
    reference: ?Q = null,
    sum: Dual = .{},

    fn add(self: *Blend, dq: Dual, weight: f64) void {
        if (self.reference == null) self.reference = dq.real;
        const factor: Q = @splat(if (dot(self.reference.?, dq.real) < 0) -weight else weight);
        self.sum.real += dq.real * factor;
        self.sum.dual += dq.dual * factor;
    }

    fn point(self: Blend, p: Vec) !Vec {
        const r = self.sum.real;
        const norm = dot(r, r);
        if (norm == 0 or !std.math.isFinite(norm)) return error.InvalidWeight;
        // Vector part of (r p + 2d) conjugate(r) / |r|²; the component
        // of d parallel to r contributes only to the discarded scalar.
        const v = product(product(r, .{ 0, p[0], p[1], p[2] }) + self.sum.dual + self.sum.dual, .{ r[0], -r[1], -r[2], -r[3] });
        return .{ v[1] / norm, v[2] / norm, v[3] / norm };
    }
};

fn expectVec(expected: Vec, actual: Vec) !void {
    for (expected, actual) |x, y| try std.testing.expectApproxEqAbs(x, y, 1e-12);
}

test "keyed child turns about bind pivot and inherits parent motion" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = try mesh.init(a, &.{ .{ 4, 0, 0 }, .{ 0, 0, 0 } }, &.{});
    const bones = [_]Bone{
        .{ .name = "root", .rest = .{ .location = .{ 1, 0, 0 } }, .keys = &.{ .{ .frame = 0, .location = @splat(0) }, .{ .frame = 10, .location = .{ 0, 4, 0 } } } },
        .{ .name = "tip", .parent = "root", .rest = .{ .location = .{ 2, 0, 0 } }, .keys = &.{ .{ .frame = 0, .rotation = @splat(0) }, .{ .frame = 10, .rotation = .{ 0, 0, std.math.pi } } }, .weights = &.{.{ .vertex = 0 }} },
    };
    inline for (.{ .linear, .dual_quaternion }) |mode| {
        const o = Options{ .bones = &bones, .mode = mode };
        try expectVec(.{ 4, 0, 0 }, (try apply(a, m, o, 0)).vertices[0]);
        const mid = try apply(a, m, o, 5);
        try expectVec(.{ 3, 3, 0 }, mid.vertices[0]);
        try expectVec(.{ 0, 0, 0 }, mid.vertices[1]);
        try expectVec(.{ 2, 4, 0 }, (try apply(a, m, o, 10)).vertices[0]);
    }
}

test "dual quaternion shortest arc preserves radius where linear blend shrinks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = try mesh.init(a, &.{.{ 1, 0, 0 }}, &.{});
    const weights = &[_]Weight{.{ .vertex = 0, .weight = 0.25 }};
    const angle = std.math.pi * 2.0 / 3.0;
    const bones = [_]Bone{
        .{ .name = "a", .pose = .{ .rotation = .{ 0, 0, angle } }, .weights = weights },
        .{ .name = "b", .pose = .{ .rotation = .{ 0, 0, -angle } }, .weights = weights },
    };
    try expectVec(.{ -0.5, 0, 0 }, (try apply(a, m, .{ .bones = &bones }, 1)).vertices[0]);
    try expectVec(.{ -1, 0, 0 }, (try apply(a, m, .{ .bones = &bones, .mode = .dual_quaternion }, 1)).vertices[0]);
}

test "reject invalid parent, bad weights and nonrigid dual skin" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = try mesh.init(a, &.{.{ 1, 0, 0 }}, &.{});
    try std.testing.expectError(error.InvalidBoneParent, apply(a, m, .{ .bones = &.{.{ .name = "a", .parent = "a" }} }, 1));
    try std.testing.expectError(error.InvalidWeight, apply(a, m, .{ .bones = &.{.{ .name = "a", .weights = &.{.{ .vertex = 1 }} }} }, 1));
    try std.testing.expectError(error.NonRigidSkin, apply(a, m, .{ .bones = &.{.{ .name = "a", .pose = .{ .scale = @splat(2) } }}, .mode = .dual_quaternion }, 1));
}
