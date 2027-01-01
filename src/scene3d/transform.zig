//! Row-major affine matrices acting on column vectors.
const std = @import("std");
const mesh = @import("mesh.zig");
const Vec = mesh.Vec;
const Matrix = mesh.Matrix;
const Quat = [4]f64; // w, x, y, z
const identity: Matrix = .{ .{ 1, 0, 0, 0 }, .{ 0, 1, 0, 0 }, .{ 0, 0, 1, 0 }, .{ 0, 0, 0, 1 } };

pub const Transform = struct {
    location: Vec = @splat(0),
    scale: Vec = @splat(1),
    rotation: Vec = @splat(0), // XYZ radians
    quaternion: ?Quat = null,
    matrix: ?Matrix = null,
};

pub const Interpolation = enum { linear, constant, smooth };

pub fn interpolationFactor(mode: Interpolation, t: f64) f64 {
    return switch (mode) {
        .linear => t,
        .constant => 0,
        .smooth => t * t * (3 - 2 * t),
    };
}

pub const Key = struct {
    frame: i32,
    interpolation: Interpolation = .linear,
    location: ?Vec = null,
    scale: ?Vec = null,
    rotation: ?Vec = null,
    quaternion: ?Quat = null,
};

fn finite(v: anytype) !void {
    for (v) |x| if (!std.math.isFinite(x)) return error.NonFinite;
}

fn affine(m: Matrix) !void {
    for (m) |row| try finite(row);
    if (!std.mem.eql(f64, &m[3], &identity[3])) return error.NotAffine;
}

pub fn unit(q: Quat) !Quat {
    try finite(q);
    // Scale first to avoid overflowing or underflowing the squared norm.
    var largest: f64 = 0;
    for (q) |x| largest = @max(largest, @abs(x));
    if (largest == 0) return error.InvalidQuaternion;
    var result = q;
    var sum: f64 = 0;
    for (&result) |*x| {
        x.* /= largest;
        sum += x.* * x.*;
    }
    const length = @sqrt(sum);
    for (&result) |*x| x.* /= length;
    return result;
}

/// T * Rz * Ry * Rx * S. Quaternion replaces Euler; matrix replaces all TRS.
pub fn local(t: Transform) !Matrix {
    try finite(t.location);
    try finite(t.scale);
    try finite(t.rotation);
    var m = identity;
    if (t.quaternion) |q| {
        const w, const x, const y, const z = try unit(q);
        m[0] = .{ 1 - 2 * (y * y + z * z), 2 * (x * y - w * z), 2 * (x * z + w * y), 0 };
        m[1] = .{ 2 * (x * y + w * z), 1 - 2 * (x * x + z * z), 2 * (y * z - w * x), 0 };
        m[2] = .{ 2 * (x * z - w * y), 2 * (y * z + w * x), 1 - 2 * (x * x + y * y), 0 };
    } else {
        const x, const y, const z = t.rotation;
        const cx = @cos(x);
        const sx = @sin(x);
        const cy = @cos(y);
        const sy = @sin(y);
        const cz = @cos(z);
        const sz = @sin(z);
        m[0] = .{ cy * cz, sx * sy * cz - cx * sz, cx * sy * cz + sx * sz, 0 };
        m[1] = .{ cy * sz, sx * sy * sz + cx * cz, cx * sy * sz - sx * cz, 0 };
        m[2] = .{ -sy, sx * cy, cx * cy, 0 };
    }
    if (t.matrix) |override| {
        try affine(override);
        return override;
    }
    for (0..3) |i| {
        for (0..3) |j| m[i][j] *= t.scale[j];
        m[i][3] = t.location[i];
        try finite(m[i]);
    }
    return m;
}

pub fn mul(a: Matrix, b: Matrix) Matrix {
    var out = std.mem.zeroes(Matrix);
    for (0..4) |i| for (0..4) |j| {
        for (0..4) |k| out[i][j] += a[i][k] * b[k][j];
    };
    return out;
}

pub fn point(m: Matrix, v: Vec) Vec {
    var out: Vec = undefined;
    for (&out, m[0..3]) |*x, row| x.* = row[0] * v[0] + row[1] * v[1] + row[2] * v[2] + row[3];
    return out;
}

pub fn inverse(m: Matrix) !Matrix {
    try affine(m);
    // Reduce [A | I | -translation] with partial pivoting.
    var a = m;
    var out = identity;
    for (0..3) |i| out[i][3] = -m[i][3];
    for (0..3) |i| {
        var pivot = i;
        for (i + 1..3) |r| {
            if (@abs(a[r][i]) > @abs(a[pivot][i])) pivot = r;
        }
        const divisor = a[pivot][i];
        if (divisor == 0) return error.SingularMatrix;
        std.mem.swap([4]f64, &a[i], &a[pivot]);
        std.mem.swap([4]f64, &out[i], &out[pivot]);
        for (i..3) |j| a[i][j] /= divisor;
        for (&out[i]) |*x| x.* /= divisor;
        for (0..3) |r| {
            if (r == i) continue;
            const factor = a[r][i];
            for (i..3) |j| a[r][j] -= factor * a[i][j];
            for (0..4) |j| out[r][j] -= factor * out[i][j];
        }
    }
    try affine(out);
    return out;
}

fn extend(box: *[2]Vec, v: Vec) !void {
    try finite(v);
    for (v, 0..) |x, i| {
        box[0][i] = @min(box[0][i], x);
        box[1][i] = @max(box[1][i], x);
    }
}

pub fn bounds(m: Matrix, vertices: []const Vec) ![2]Vec {
    try affine(m);
    if (vertices.len == 0) return error.EmptyMesh;
    var box = [2]Vec{ vertices[0], vertices[0] };
    for (vertices) |v| try extend(&box, v);
    const first = point(m, box[0]);
    try finite(first);
    var world = [2]Vec{ first, first };
    for (1..8) |mask| {
        const corner = Vec{ box[mask & 1][0], box[(mask >> 1) & 1][1], box[mask >> 2][2] };
        try extend(&world, point(m, corner));
    }
    return world;
}

/// Shortest arc between unit quaternions.
pub fn slerp(a: Quat, b: Quat, t: f64) !Quat {
    var dot: f64 = 0;
    for (a, b) |x, y| dot += x * y;
    var left = 1 - t;
    var right = t;
    // Near coincident orientations normalized lerp avoids division by sin(0).
    if (@abs(dot) < 0.999999) {
        const angle = std.math.acos(@abs(dot));
        const denominator = @sin(angle);
        left = @sin(left * angle) / denominator;
        right = @sin(right * angle) / denominator;
    }
    if (dot < 0) right = -right;
    var result: Quat = undefined;
    for (&result, a, b) |*x, p, q| x.* = left * p + right * q;
    return unit(result);
}

fn channel(comptime T: type, comptime name: []const u8, keys: []const Key, frame: f64) !?T {
    const Entry = struct { frame: i32, value: T, interpolation: Interpolation };
    var before: ?Entry = null;
    var after: ?Entry = null;
    for (keys) |key| {
        const v = @field(key, name) orelse continue;
        try finite(v);
        const entry = Entry{ .frame = key.frame, .interpolation = key.interpolation, .value = if (T == Quat) try unit(v) else v };
        const time: f64 = @floatFromInt(key.frame);
        if (time <= frame and (before == null or key.frame >= before.?.frame)) before = entry;
        if (time >= frame and (after == null or key.frame <= after.?.frame)) after = entry;
    }
    const a = before orelse return if (after) |b| b.value else null;
    const b = after orelse return a.value;
    if (a.frame == b.frame) return a.value;
    const elapsed = frame - @as(f64, @floatFromInt(a.frame));
    const duration: f64 = @floatFromInt(@as(i64, b.frame) - a.frame);
    const t = interpolationFactor(a.interpolation, elapsed / duration);
    if (T == Quat) return try slerp(a.value, b.value, t);
    var result: Vec = undefined;
    for (&result, a.value, b.value) |*x, p, q| x.* = (1 - t) * p + t * q;
    try finite(result);
    return result;
}

/// Unsorted, sparse channels; last key at a duplicate frame wins per channel.
/// Euler keys replace a static quaternion; keyed quaternion takes precedence.
pub fn sample(base: Transform, keys: []const Key, frame: i32) !Transform {
    return sampleAt(base, keys, @floatFromInt(frame));
}

/// Scaled animation clips may evaluate between integer key frames.
pub fn sampleAt(base: Transform, keys: []const Key, frame: f64) !Transform {
    if (!std.math.isFinite(frame)) return error.NonFinite;
    _ = try local(base);
    var t = base;
    t.location = try channel(Vec, "location", keys, frame) orelse base.location;
    t.scale = try channel(Vec, "scale", keys, frame) orelse base.scale;
    if (try channel(Vec, "rotation", keys, frame)) |r| {
        t.rotation = r;
        t.quaternion = null;
    }
    if (try channel(Quat, "quaternion", keys, frame)) |q| t.quaternion = q;
    return t;
}

pub fn reflected(m: Matrix) bool {
    var det: f64 = 0;
    for (0..3) |i| {
        const j = (i + 1) % 3;
        const k = (i + 2) % 3;
        det += m[0][i] * (m[1][j] * m[2][k] - m[1][k] * m[2][j]);
    }
    return det < 0;
}

/// A reflection changes handedness. Reverse winding and corner data together.
pub fn transformed(a: std.mem.Allocator, source: mesh.Mesh, m: Matrix) !mesh.Mesh {
    var result = source;
    const vertices = try a.alloc(Vec, source.vertices.len);
    for (vertices, source.vertices) |*dst, v| dst.* = point(m, v);
    result.vertices = vertices;
    if (reflected(m)) {
        const faces = try a.alloc(mesh.Face, source.faces.len);
        const uv = if (source.uvs) |values| try a.dupe(mesh.UV, values) else null;
        if (source.attributes != null) return error.ReflectedAttributesUnsupported;
        var pos: usize = 0;
        for (faces, source.faces) |*dst, face| {
            const indices = try a.dupe(u32, face);
            std.mem.reverse(u32, indices);
            dst.* = indices;
            if (uv) |values| std.mem.reverse(mesh.UV, values[pos..][0..face.len]);
            pos += face.len;
        }
        result.faces = faces;
        result.uvs = uv;
    }
    return mesh.validate(a, result);
}

fn expectVec(expected: Vec, actual: Vec) !void {
    for (expected, actual) |x, y| try std.testing.expectApproxEqAbs(x, y, 1e-12);
}

test "XYZ rotation follows scale and precedes translation; affine composition and inverse" {
    const h = std.math.pi / 2.0;
    const a = try local(.{ .rotation = .{ h, h, 0 }, .location = .{ 1, 2, 3 }, .scale = .{ 1, -2, 3 } });
    try expectVec(.{ -1, 2, 3 }, point(a, .{ 0, 1, 0 }));
    var shear = identity;
    shear[0] = .{ 0, 1, 2, 3 };
    shear[1] = .{ 1, 0, 0, 4 };
    const b = try local(.{ .matrix = shear, .scale = @splat(0) });
    const v = Vec{ 1, 2, 3 };
    try expectVec(.{ 11, 5, 3 }, point(b, v));
    const c = mul(a, b);
    try expectVec(point(a, point(b, v)), point(c, v));
    try expectVec(v, point(try inverse(c), point(c, v)));
    try expectVec(v, point(try inverse(b), point(b, v)));
}

test "bounds transform absent corners too" {
    const m = try local(.{ .rotation = .{ 0, 0, std.math.pi / 4.0 } });
    const box = try bounds(m, &.{ .{ -1, -1, 0 }, .{ 1, 1, 0 } });
    const d = @sqrt(2.0);
    try expectVec(.{ -d, -d, 0 }, box[0]);
    try expectVec(.{ d, d, 0 }, box[1]);
}

test "unsorted independent channels, endpoint hold, duplicate and extreme frames" {
    const keys = [_]Key{
        .{ .frame = 10, .location = @splat(8) },                   .{ .frame = 3, .scale = @splat(2) },
        .{ .frame = 0, .location = @splat(2) },                    .{ .frame = 10, .location = @splat(12) },
        .{ .frame = std.math.minInt(i32), .rotation = @splat(0) }, .{ .frame = std.math.maxInt(i32), .rotation = @splat(4294967295) },
    };
    const t = try sample(.{}, &keys, 5);
    try expectVec(@splat(7), t.location);
    try expectVec(@splat(2), t.scale);
    try expectVec(@splat(2147483653), t.rotation);
    try expectVec(@splat(2), (try sample(.{}, &keys, -5)).location);
    try expectVec(@splat(12), (try sample(.{}, &keys, 11)).location);
}

test "normalized shortest arc quaternion interpolation at quarter time" {
    const keys = [_]Key{ .{ .frame = 4, .quaternion = .{ -2, 0, 0, -2 } }, .{ .frame = 0, .quaternion = .{ 3, 0, 0, 0 } } };
    const m = try local(try sample(.{}, &keys, 1));
    const angle = std.math.pi / 8.0;
    try expectVec(.{ @cos(angle), @sin(angle), 0 }, point(m, .{ 1, 0, 0 }));
}

test "reject invalid inputs but allow collapsed axes outside inverse" {
    var bad = identity;
    bad[3][1] = 1;
    try std.testing.expectError(error.NotAffine, local(.{ .matrix = bad }));
    try std.testing.expectError(error.SingularMatrix, inverse(try local(.{ .scale = .{ 1, 0, 1 } })));
    try std.testing.expectError(error.EmptyMesh, bounds(identity, &.{}));
    try std.testing.expectError(error.NonFinite, bounds(identity, &.{@splat(std.math.nan(f64))}));
    try std.testing.expectError(error.InvalidQuaternion, sample(.{}, &.{.{ .frame = 2, .quaternion = @splat(0) }}, 0));
}
