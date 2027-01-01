//! Nonlinear animation: ordered, sparse transform layers in object space.
const std = @import("std");
const tr = @import("transform.zig");
const Vec = @import("mesh.zig").Vec;
const Quat = [4]f64;
const Blend = enum { replace, add, combine };

pub const Options = struct { tracks: []const Track };
pub const Track = struct {
    clips: []const Clip,
    influence: f64 = 1,
    mute: bool = false,
};
pub const Clip = struct {
    start: i32,
    keys: []const tr.Key,
    scale: f64 = 1,
    repeat: f64 = 1,
    blend_in: f64 = 0,
    blend_out: f64 = 0,
    influence: f64 = 1,
    blend: Blend = .replace,
    hold: bool = false,
    mute: bool = false,
};

fn checkInfluence(x: f64) !void {
    if (!(x >= 0 and x <= 1)) return error.InvalidInfluence;
}

fn product(a: Quat, b: Quat) Quat {
    const w, const x, const y, const z = a;
    const p, const q, const r, const s = b;
    return .{ w * p - x * q - y * r - z * s, w * q + x * p + y * s - z * r, w * r - x * s + y * p + z * q, w * s + x * r - y * q + z * p };
}

fn orientation(t: tr.Transform) !Quat {
    if (t.quaternion) |q| return tr.unit(q);
    const x, const y, const z = t.rotation;
    return product(.{ @cos(z / 2), 0, 0, @sin(z / 2) }, product(.{ @cos(y / 2), 0, @sin(y / 2), 0 }, .{ @cos(x / 2), @sin(x / 2), 0, 0 }));
}

fn mix(dst: *Vec, src: Vec, weight: f64, mode: Blend, comptime scale: bool) void {
    for (dst, src) |*v, x| {
        if (mode == .replace) {
            v.* = (1 - weight) * v.* + weight * x;
        } else if (scale and mode == .combine) {
            v.* *= (1 - weight) + weight * x;
        } else v.* += weight * x;
    }
}

fn apply(t: *tr.Transform, clip: Clip, elapsed: f64, influence: f64, may_hold: bool) !void {
    try checkInfluence(clip.influence);
    if (clip.keys.len == 0) return error.EmptyClip;
    var first = clip.keys[0].frame;
    var last = first;
    var location = false;
    var scale = false;
    var rotation = false;
    for (clip.keys) |key| {
        first = @min(first, key.frame);
        last = @max(last, key.frame);
        location = location or key.location != null;
        scale = scale or key.scale != null;
        rotation = rotation or key.rotation != null or key.quaternion != null;
    }
    if (!location and !scale and !rotation) return error.EmptyClip;
    const span: f64 = @floatFromInt(@as(i64, last) - first);
    const cycle = span * clip.scale;
    const duration = cycle * clip.repeat;
    if (!(clip.scale > 0 and clip.repeat > 0 and std.math.isFinite(duration)) or
        (span > 0 and duration == 0) or !(clip.blend_in >= 0 and clip.blend_out >= 0 and clip.blend_in + clip.blend_out <= duration)) return error.InvalidClipTiming;

    // An interior seam starts the next cycle. At the inclusive final frame
    // keep the last pose instead, including the partial pose of a fractional run.
    const time = std.math.clamp(elapsed, 0, duration);
    const fraction = clip.repeat - @floor(clip.repeat);
    const phase = if (time == duration) (if (fraction == 0) @as(f64, 1) else fraction) else @mod(time, cycle) / cycle;
    const pose = try tr.sampleAt(.{}, clip.keys, @as(f64, @floatFromInt(first)) + span * phase);
    // Sample even inactive clips above so malformed keys fail at any frame.
    if (elapsed < 0 or clip.mute or (elapsed > duration and !(clip.hold and may_hold))) return;
    var w = influence * clip.influence;
    if (time < clip.blend_in) w *= time / clip.blend_in;
    if (duration - time < clip.blend_out) w *= (duration - time) / clip.blend_out;
    if (w == 0) return;
    if (location) mix(&t.location, pose.location, w, clip.blend, false);
    if (scale) mix(&t.scale, pose.scale, w, clip.blend, true);
    if (rotation) {
        if (pose.quaternion == null and t.quaternion == null) {
            mix(&t.rotation, pose.rotation, w, clip.blend, false);
        } else {
            const a = try orientation(t.*);
            const b = try orientation(pose);
            t.quaternion = if (clip.blend == .replace) try tr.slerp(a, b, w) else try tr.unit(product(a, try tr.slerp(.{ 1, 0, 0, 0 }, b, w)));
        }
    }
    _ = try tr.local(t.*);
}

pub fn sample(t: tr.Transform, o: Options, frame: i32) !tr.Transform {
    if (t.matrix != null) return error.MatrixOverridesAnimation;
    _ = try tr.local(t);
    if (o.tracks.len == 0) return error.EmptyTracks;
    var result = t;
    for (o.tracks) |track| {
        try checkInfluence(track.influence);
        if (track.clips.len == 0) return error.EmptyTrack;
        // Only the most recently started unmuted clip may extend its tail.
        var latest: ?usize = null;
        for (track.clips, 0..) |clip, i| {
            if (i > 0 and clip.start < track.clips[i - 1].start) return error.UnorderedClips;
            if (!clip.mute and clip.start <= frame) latest = i;
        }
        for (track.clips, 0..) |clip, i| {
            const elapsed: f64 = @floatFromInt(@as(i64, frame) - clip.start);
            try apply(&result, clip, elapsed, if (track.mute) 0 else track.influence, latest == i);
        }
    }
    return result;
}

const ramp = [_]tr.Key{ .{ .frame = 2, .location = @splat(0) }, .{ .frame = 6, .location = @splat(8) } };

test "scaled repeat, inclusive end, held tail and muted successor" {
    const o = Options{ .tracks = &.{.{ .clips = &.{
        .{ .start = 1, .keys = &ramp, .scale = 2, .repeat = 2, .hold = true },
        .{ .start = 18, .keys = &ramp, .mute = true },
        .{ .start = 20, .keys = &ramp, .blend = .add },
    } }} };
    for ([_]i32{ 0, 2, 9, 17, 19, 21 }, [_]f64{ 3, 1, 0, 8, 8, 5 }) |frame, x| {
        try std.testing.expectEqual(x, (try sample(.{ .location = @splat(3) }, o, frame)).location[0]);
    }
}

test "ordered overlapping layers, sparse channels, fades and fractional repeat" {
    const o = Options{ .tracks = &.{
        .{ .clips = &.{ .{ .start = 0, .keys = &ramp, .repeat = 1.5, .hold = true }, .{ .start = 0, .keys = &ramp, .blend = .add, .blend_in = 2, .blend_out = 2, .influence = 0.5 } } },
        .{ .influence = 0.5, .clips = &.{.{ .start = 0, .hold = true, .blend = .combine, .keys = &.{.{ .frame = 0, .scale = @splat(3) }} }} },
        .{ .mute = true, .clips = &.{.{ .start = 0, .keys = &ramp }} },
    } };
    for ([_]i32{ 1, 3, 6 }, [_]f64{ 2.5, 7.5, 4 }) |frame, x| {
        const pose = try sample(.{ .scale = @splat(2) }, o, frame);
        try std.testing.expectEqual(x, pose.location[0]);
        try std.testing.expectEqual(@as(f64, 4), pose.scale[0]);
    }
}

test "combine quaternion with Euler base" {
    const o = Options{ .tracks = &.{.{ .clips = &.{.{ .start = 0, .keys = &.{.{ .frame = 0, .quaternion = .{ 0, 0, 0, 2 } }}, .blend = .combine, .influence = 0.5 }} }} };
    const pose = try sample(.{ .rotation = .{ 0, 0, std.math.pi / 2.0 } }, o, 0);
    const v = tr.point(try tr.local(pose), .{ 1, 0, 0 });
    try std.testing.expectApproxEqAbs(-1.0, v[0], 1e-12);
}

test "validate inactive clips too" {
    try std.testing.expectError(error.InvalidClipTiming, sample(.{}, .{ .tracks = &.{.{ .mute = true, .clips = &.{.{ .start = 1, .keys = &ramp, .scale = 0 }} }} }, 0));
    try std.testing.expectError(error.InvalidInfluence, sample(.{}, .{ .tracks = &.{.{ .influence = 2, .clips = &.{} }} }, 0));
    try std.testing.expectError(error.UnorderedClips, sample(.{}, .{ .tracks = &.{.{ .clips = &.{ .{ .start = 1, .keys = &ramp }, .{ .start = 0, .keys = &ramp } } }} }, 0));
    try std.testing.expectError(error.InvalidQuaternion, sample(.{}, .{ .tracks = &.{.{ .clips = &.{.{ .start = 1, .keys = &.{.{ .frame = 0, .quaternion = @splat(0) }} }} }} }, 0));
}
