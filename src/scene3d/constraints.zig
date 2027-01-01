//! Ordered world-space constraint stack. The scene evaluator resolves targets.
const std = @import("std");
const tr = @import("transform.zig");
const geo = @import("mesh.zig");
const Vec = geo.Vec;
const Matrix = geo.Matrix;

pub const Options = struct {
    kind: enum { copy_location, copy_scale, copy_rotation, copy_transforms, limit_location, limit_scale, limit_distance, track_to, child_of },
    target: ?[]const u8 = null,
    axes: [3]bool = @splat(true),
    invert: [3]bool = @splat(false),
    offset: bool = false,
    influence: f64 = 1,
    min: ?Vec = null,
    max: ?Vec = null,
    distance: f64 = 1,
    mode: enum { inside, outside, surface } = .inside,
    inverse: ?Matrix = null,

    pub fn validate(o: Options) !void {
        const limit = o.kind == .limit_location or o.kind == .limit_scale;
        if (limit == (o.target != null)) return error.InvalidConstraintTarget;
        if (!(o.influence >= 0 and o.influence <= 1) or !(o.distance >= 0 and std.math.isFinite(o.distance))) return error.InvalidConstraint;
        if (limit and o.min == null and o.max == null) return error.MissingLimit;
        if (!limit and (o.min != null or o.max != null)) return error.InvalidConstraint;
        if (o.inverse) |inv| {
            if (o.kind != .child_of) return error.InvalidConstraint;
            _ = try tr.local(.{ .matrix = inv });
        }
        if (o.influence != 1 and (o.kind == .track_to or o.kind == .copy_rotation or o.kind == .copy_transforms or o.kind == .child_of)) return error.UnsupportedInfluence;
        for (0..3) |i| {
            if (o.min) |v| if (!std.math.isFinite(v[i])) return error.InvalidConstraint;
            if (o.max) |v| if (!std.math.isFinite(v[i])) return error.InvalidConstraint;
            if (o.max != null and o.min != null and o.max.?[i] < o.min.?[i]) return error.InvalidConstraint;
        }
    }
};

fn length(v: Vec) f64 {
    return @sqrt(v[0] * v[0] + v[1] * v[1] + v[2] * v[2]);
}
fn axis(m: Matrix, i: usize) Vec {
    return .{ m[0][i], m[1][i], m[2][i] };
}
fn unit(v: Vec) !Vec {
    const d = length(v);
    if (!(d > 1e-14 and std.math.isFinite(d))) return error.SingularConstraint;
    return .{ v[0] / d, v[1] / d, v[2] / d };
}
fn cross(a: Vec, b: Vec) Vec {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}

pub fn apply(m: Matrix, target: ?Matrix, o: Options) !Matrix {
    try o.validate();
    if ((target == null) != (o.target == null)) return error.InvalidConstraintTarget;
    var result = m;
    switch (o.kind) {
        .child_of => result = tr.mul(target.?, if (o.inverse) |inv| tr.mul(inv, m) else m),
        .copy_transforms => result = target.?,
        .copy_rotation => {
            // A parent with nonuniform scale can shear its child. Extract an
            // orthonormal right-handed basis rather than copying that shear.
            const x = try unit(axis(target.?, 0));
            const z = try unit(cross(x, axis(target.?, 1)));
            for ([_]Vec{ x, cross(z, x), z }, 0..) |v, i| {
                const s = length(axis(m, i));
                for (0..3) |j| result[j][i] = v[j] * s;
            }
        },
        .track_to => {
            // Blender camera convention: local -Z tracks the target; Y is up.
            var back: Vec = undefined;
            for (0..3) |i| back[i] = m[i][3] - target.?[i][3];
            const z = try unit(back);
            const x = try unit(cross(if (@abs(z[2]) > 0.999999999) .{ 0, 1, 0 } else .{ 0, 0, 1 }, z));
            for ([_]Vec{ x, cross(z, x), z }, 0..) |v, i| {
                const s = length(axis(m, i));
                for (0..3) |j| result[j][i] = v[j] * s;
            }
        },
        .limit_distance => {
            var delta: Vec = undefined;
            for (0..3) |i| delta[i] = m[i][3] - target.?[i][3];
            const d = length(delta);
            if (d > 0 and (o.mode == .surface or (o.mode == .inside and d > o.distance) or (o.mode == .outside and d < o.distance))) {
                for (0..3) |i| result[i][3] += o.influence * delta[i] * (o.distance / d - 1);
            }
        },
        else => {
            const scale = o.kind == .limit_scale or o.kind == .copy_scale;
            for (0..3) |i| {
                if (!o.axes[i]) continue;
                const old = if (scale) length(axis(m, i)) else m[i][3];
                var goal = old;
                if (target) |t| {
                    goal = if (scale) length(axis(t, i)) else t[i][3];
                    if (o.invert[i]) goal = -goal;
                    if (o.offset) goal = if (scale) goal * old else goal + old;
                }
                if (o.min) |v| goal = @max(goal, v[i]);
                if (o.max) |v| goal = @min(goal, v[i]);
                const value = old + o.influence * (goal - old);
                if (scale) {
                    if (old == 0) return error.SingularConstraint;
                    for (0..3) |j| result[j][i] *= value / old;
                } else result[i][3] = value;
            }
        },
    }
    return tr.local(.{ .matrix = result });
}

test "copy rotation cannot introduce shear" {
    const m = try tr.local(.{});
    var target = m;
    target[0][1] = 1;
    const q = try apply(m, target, .{ .kind = .copy_rotation, .target = "t" });
    const x = axis(q, 0);
    const y = axis(q, 1);
    try std.testing.expectApproxEqAbs(0.0, x[0] * y[0] + x[1] * y[1] + x[2] * y[2], 1e-12);
}

test "limits, partial influence and camera orientation" {
    const m = try tr.local(.{ .location = .{ 3, 4, 0 } });
    const t = try tr.local(.{});
    const p = try apply(m, t, .{ .kind = .limit_distance, .target = "t", .distance = 2.5 });
    try std.testing.expectEqual(Vec{ 1.5, 2, 0 }, axis(p, 3));
    const q = try apply(m, t, .{ .kind = .copy_location, .target = "t", .influence = 0.5, .axes = .{ false, true, false } });
    try std.testing.expectEqual(Vec{ 3, 2, 0 }, axis(q, 3));
    const camera = try apply(m, t, .{ .kind = .track_to, .target = "t" });
    try std.testing.expectEqual(Vec{ 0.6, 0.8, 0 }, axis(camera, 2));
    try std.testing.expectError(error.InvalidConstraintTarget, apply(m, null, .{ .kind = .track_to }));
}
