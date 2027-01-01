//! Sample Blockbench's sparse, not necessarily time-ordered bone tracks.
const std = @import("std");
const mesh = @import("mesh.zig");
const molang = @import("bbmolang.zig");
const Value = std.json.Value;
const Vec = mesh.Vec;
const Text = []const u8;

pub const Pose = struct {
    position: Vec = @splat(0),
    rotation: Vec = @splat(0),
    scale: Vec = @splat(1),
};

pub fn get(v: Value, name: Text) Value {
    return if (v == .object) v.object.get(name) orelse .null else .null;
}

pub fn text(v: Value) Text {
    return if (v == .string) v.string else "";
}

fn scalar(v: Value) ?f64 {
    const n: f64 = switch (v) {
        .integer => @floatFromInt(v.integer),
        .float => v.float,
        .string => if (v.string.len <= 64) std.fmt.parseFloat(f64, std.mem.trim(u8, v.string, " \t")) catch return null else return null,
        else => return null,
    };
    return if (@abs(n) <= 1e15) n else null;
}

fn frames(animator: Value) []const Value {
    const keys = get(animator, "keyframes");
    return if (keys == .array) keys.array.items else &.{};
}

pub fn duration(clip: Value) f64 {
    var end = scalar(get(clip, "length")) orelse 0;
    const animators = get(clip, "animators");
    if (animators == .object) for (animators.object.values()) |animator| {
        for (frames(animator)) |frame| end = @max(end, scalar(get(frame, "time")) orelse 0);
    };
    return @max(0, end);
}

pub fn loops(clip: Value) bool {
    const loop = get(clip, "loop");
    return (loop == .bool and loop.bool) or std.mem.eql(u8, text(loop), "loop");
}

pub fn time(clip: Value, end: f64, seconds: f64) f64 {
    if (end <= 0 or !std.math.isFinite(seconds)) return 0;
    if (loops(clip)) return @mod(seconds, end);
    return std.math.clamp(seconds, 0, end);
}

const Key = struct {
    t: f64,
    frame: Value,

    // A split key uses its first point on approach and its last on departure.
    fn value(k: Key, outgoing: bool, fallback: Vec, t: f64) Vec {
        const points = get(k.frame, "data_points");
        if (points != .array or points.array.items.len == 0) return fallback;
        const items = points.array.items;
        const p = items[if (outgoing) items.len - 1 else 0];
        var v = fallback;
        for (&v, [_]Text{ "x", "y", "z" }) |*x, axis| {
            const v_axis = get(p, axis);
            x.* = scalar(v_axis) orelse molang.eval(text(v_axis), t) orelse x.*;
        }
        return v;
    }
};

fn handle(frame: Value, name: Text, axis: usize, fallback: f64) f64 {
    const values = get(frame, name);
    if (values != .array or axis >= values.array.items.len) return fallback;
    return scalar(values.array.items[axis]) orelse fallback;
}

fn cubic(a: f64, b: f64, c: f64, d: f64, u: f64) f64 {
    const v = 1 - u;
    return v * v * v * a + 3 * v * u * (v * b + u * c) + u * u * u * d;
}

fn bezier(left: Key, right: Key, a: Vec, b: Vec, fraction: f64) Vec {
    const span = right.t - left.t;
    var result: Vec = undefined;
    for (&result, 0..) |*x, axis| {
        // Blockbench stores handle offsets in seconds and channel units.
        // Invert each axis time curve independently, even for flat tangents.
        const start = std.math.clamp(handle(left.frame, "bezier_right_time", axis, span / 3) / span, 0, 1);
        const end = std.math.clamp(1 + handle(right.frame, "bezier_left_time", axis, -span / 3) / span, 0, 1);
        var lo: f64 = 0;
        var hi: f64 = 1;
        for (0..36) |_| {
            const mid = (lo + hi) / 2;
            if (cubic(0, start, end, 1, mid) < fraction) lo = mid else hi = mid;
        }
        const p = a[axis] + handle(left.frame, "bezier_right_value", axis, 0);
        const q = b[axis] + handle(right.frame, "bezier_left_value", axis, 0);
        x.* = cubic(a[axis], p, q, b[axis], (lo + hi) / 2);
    }
    return result;
}

fn sample(keys: []const Value, channel: Text, t: f64, fallback: Vec) Vec {
    var previous: ?Key = null;
    var next: ?Key = null;
    var before: ?Key = null;
    var after: ?Key = null;
    for (keys) |frame| {
        if (!std.mem.eql(u8, text(get(frame, "channel")), channel)) continue;
        const k: Key = .{ .frame = frame, .t = scalar(get(frame, "time")) orelse 0 };
        if (k.t <= t) {
            if (before == null or k.t >= before.?.t) {
                if (before != null and k.t > before.?.t) previous = before;
                before = k;
            } else if (previous == null or k.t >= previous.?.t) previous = k;
        } else if (after == null or k.t < after.?.t) {
            next = after;
            after = k;
        } else if (k.t > after.?.t and (next == null or k.t < next.?.t)) next = k;
    }
    const left = before orelse return if (after) |right| right.value(false, fallback, t) else fallback;
    const a = left.value(true, fallback, t);
    const right = after orelse return a;
    const mode = text(get(left.frame, "interpolation"));
    if (t == left.t or std.mem.eql(u8, mode, "step")) return a;
    const b = right.value(false, fallback, t);
    const u = (t - left.t) / (right.t - left.t);
    if (std.mem.eql(u8, mode, "bezier")) return bezier(left, right, a, b, u);
    if (std.mem.eql(u8, mode, "catmullrom")) {
        // Uniform Catmull-Rom as a cubic with half-secant tangents.
        const p = if (previous) |k| k.value(true, fallback, t) else a;
        const q = if (next) |k| k.value(false, fallback, t) else b;
        var result: Vec = undefined;
        for (&result, 0..) |*x, i| x.* = cubic(a[i], a[i] + (b[i] - p[i]) / 6, b[i] - (q[i] - a[i]) / 6, b[i], u);
        return result;
    }
    return mesh.add(a, mesh.mul(mesh.sub(b, a), u));
}

pub fn bone(animator: Value, t: f64) Pose {
    const keys = frames(animator);
    var p: Pose = .{};
    p.rotation = sample(keys, "rotation", t, p.rotation);
    p.position = sample(keys, "position", t, p.position);
    p.scale = sample(keys, "scale", t, p.scale);
    return p;
}

test "loop, unsorted keys, split points, string values and step" {
    const json =
        \\{"loop":"loop","animators":{"arm":{"keyframes":[
        \\ {"channel":"position","time":2,"data_points":[{"x":"6"},{"x":8}]},
        \\ {"channel":"position","time":0,"data_points":[{"x":"2"}]},
        \\ {"channel":"scale","time":0,"interpolation":"step","data_points":[{"z":2}]},
        \\ {"channel":"scale","time":2,"data_points":[{"z":4}]}]}}}
    ;
    const parsed = try std.json.parseFromSlice(Value, std.testing.allocator, json, .{});
    defer parsed.deinit();
    const clip = parsed.value;
    const arm = get(get(clip, "animators"), "arm");
    const end = duration(clip);
    try std.testing.expectEqual(2, end);
    const p = bone(arm, time(clip, end, 3));
    try std.testing.expectEqual(Vec{ 4, 0, 0 }, p.position);
    try std.testing.expectEqual(Vec{ 1, 1, 2 }, p.scale);
    try std.testing.expectEqual(8, bone(arm, time(.null, end, 3)).position[0]);
    try std.testing.expectEqual(2, bone(arm, time(clip, end, 2)).position[0]);
}
