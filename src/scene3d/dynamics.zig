//! Fixed-step rigid bodies. Each query replays from authored initial conditions.
const std = @import("std");
const mesh = @import("mesh.zig");

const Vec = mesh.Vec;
const V = @Vector(3, f64);
const zero: V = @splat(0);

pub const Body = struct {
    id: []const u8,
    shape: enum { sphere, box },
    radius: ?f64 = null,
    dimensions: ?Vec = null,
    active: bool = true,
    location: Vec = @splat(0),
    rotation: Vec = @splat(0),
    velocity: Vec = @splat(0),
    angular_velocity: Vec = @splat(0),
    gravity: ?Vec = null,
    mass: f64 = 1,
    friction: f64 = 0.5,
    restitution: f64 = 0,
};

pub const Options = struct {
    start_frame: i32 = 1,
    fps: f64 = 24,
    gravity: Vec = .{ 0, 0, -9.81 },
    substeps: u32 = 4,
    iterations: u32 = 6,
};

fn scale(v: V, k: f64) V {
    return v * @as(V, @splat(k));
}
fn dot(a: V, b: V) f64 {
    return @reduce(.Add, a * b);
}
fn cross(a: V, b: V) V {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}
fn unit(v: V) V {
    return scale(v, 1 / @sqrt(dot(v, v)));
}
fn bounded(v: V) bool {
    return dot(v, v) <= 1e18;
}
fn validSize(x: f64) bool {
    return x >= 1e-6 and x <= 1e6;
}

fn rotate(axes: *[3]V, n: V, angle: f64) void {
    const c = @cos(angle);
    const sn = @sin(angle);
    for (axes) |*axis| axis.* = scale(axis.*, c) + scale(cross(n, axis.*), sn) + scale(n, (1 - c) * dot(n, axis.*));
}

const State = struct {
    body: *const Body,
    p: V,
    v: V,
    w: V,
    axes: [3]V,
    half: V,
    inv_mass: f64,
    inv_inertia: V,

    fn init(b: *const Body) !State {
        if (b.id.len == 0 or !bounded(b.location) or !bounded(b.rotation) or !bounded(b.velocity) or !bounded(b.angular_velocity) or !bounded(b.gravity orelse @splat(0)) or !validSize(b.mass) or !(b.friction >= 0 and b.friction <= 1 and b.restitution >= 0 and b.restitution <= 1)) return error.InvalidBody;
        const inv = if (b.active) 1 / b.mass else 0;
        var half: V = undefined;
        var inertia: V = undefined;
        switch (b.shape) {
            .sphere => {
                const r = b.radius orelse return error.InvalidShape;
                if (!validSize(r) or b.dimensions != null) return error.InvalidShape;
                half = @splat(r);
                inertia = @splat(2.5 * inv / (r * r));
            },
            .box => {
                const d = b.dimensions orelse return error.InvalidShape;
                if (b.radius != null) return error.InvalidShape;
                for (d) |x| if (!validSize(x)) return error.InvalidShape;
                half = scale(d, 0.5);
                inline for (0..3) |i| {
                    const y = d[(i + 1) % 3];
                    const z = d[(i + 2) % 3];
                    inertia[i] = 12 * inv / (y * y + z * z);
                }
            },
        }
        const basis = [3]V{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } };
        var axes = basis;
        for (basis, b.rotation) |axis, angle| rotate(&axes, axis, angle);
        return .{ .body = b, .p = b.location, .v = if (b.active) b.velocity else zero, .w = if (b.active) b.angular_velocity else zero, .axes = axes, .half = half, .inv_mass = inv, .inv_inertia = inertia };
    }

    fn advance(s: *State, dt: f64, gravity: Vec) void {
        if (!s.body.active) return;
        s.v += scale(s.body.gravity orelse gravity, dt);
        s.p += scale(s.v, dt);
        const speed = @sqrt(dot(s.w, s.w));
        if (speed < 1e-14) return;
        // World-space axis-angle update, then remove roundoff drift.
        rotate(&s.axes, scale(s.w, 1 / speed), speed * dt);
        s.axes[0] = unit(s.axes[0]);
        s.axes[2] = unit(cross(s.axes[0], s.axes[1]));
        s.axes[1] = cross(s.axes[2], s.axes[0]);
    }

    fn angular(s: *const State, torque: V) V {
        var dw = zero;
        inline for (s.axes, 0..) |axis, i| dw += scale(axis, dot(axis, torque) * s.inv_inertia[i]);
        return dw;
    }
    fn response(s: *const State, r: V, n: V) f64 {
        const t = cross(r, n);
        return s.inv_mass + dot(t, s.angular(t));
    }
    fn apply(s: *State, r: V, j: V) void {
        s.v += scale(j, s.inv_mass);
        s.w += s.angular(cross(r, j));
    }
    fn span(s: *const State, n: V) f64 {
        var extent: f64 = 0;
        inline for (s.axes, 0..) |axis, i| extent += @abs(dot(axis, n)) * s.half[i];
        return extent;
    }
};

const Contact = struct { n: V, depth: f64, point: V };

// Sphere toward sphere or box. For an interior center, choose the nearest exit.
fn sphereContact(a: *const State, b: *const State) ?Contact {
    const r = a.half[0];
    var d = b.p - a.p;
    var reach = r;
    if (b.body.shape == .sphere) {
        reach += b.half[0];
    } else {
        var closest = b.p;
        var gap: f64 = std.math.inf(f64);
        var inward: V = undefined;
        inline for (b.axes, 0..) |axis, i| {
            const x = -dot(axis, d);
            const h = b.half[i];
            closest += scale(axis, std.math.clamp(x, -h, h));
            if (h - @abs(x) < gap) {
                gap = h - @abs(x);
                inward = if (x < 0) axis else -axis;
            }
        }
        if (gap >= 0) return .{ .n = inward, .depth = r + gap, .point = a.p - scale(inward, gap) };
        d = closest - a.p;
    }
    const dist = @sqrt(dot(d, d));
    if (dist > reach) return null;
    const n: V = if (dist > 1e-14) scale(d, 1 / dist) else .{ 1, 0, 0 };
    return .{ .n = n, .depth = reach - dist, .point = a.p + scale(n, r) };
}

// Test face normals and edge cross products (OBB separating axes).
fn boxes(a: *const State, b: *const State) ?Contact {
    const d = b.p - a.p;
    var depth: f64 = std.math.inf(f64);
    var n: V = undefined;
    for (0..15) |k| {
        var axis = if (k < 3) a.axes[k] else if (k < 6) b.axes[k - 3] else cross(a.axes[(k - 6) / 3], b.axes[k % 3]);
        if (k >= 6) {
            if (dot(axis, axis) < 1e-16) continue;
            axis = unit(axis);
        }
        const projection = dot(d, axis);
        const overlap = a.span(axis) + b.span(axis) - @abs(projection);
        if (overlap < 0) return null;
        if (overlap < depth) {
            depth = overlap;
            n = if (projection < 0) -axis else axis;
        }
    }
    // Approximate a manifold by the midpoint of the opposing support features.
    // On free axes, clamp to the other feature to avoid torque on a flat floor.
    var pa = a.p;
    var pb = if (dot(a.half, a.half) < dot(b.half, b.half)) a.p else b.p;
    for (0..2) |_| {
        pa = support(a, n, pb);
        pb = support(b, -n, pa);
    }
    return .{ .n = n, .depth = depth, .point = scale(pa + pb, 0.5) };
}
fn support(s: *const State, n: V, target: V) V {
    var p = s.p;
    inline for (s.axes, 0..) |axis, i| {
        const f = dot(axis, n);
        const h = s.half[i];
        const x = if (@abs(f) < 1e-8) std.math.clamp(dot(target - s.p, axis), -h, h) else if (f > 0) h else -h;
        p += scale(axis, x);
    }
    return p;
}

fn resolve(a: *State, b: *State) void {
    const inv = a.inv_mass + b.inv_mass;
    if (inv == 0) return;
    if (a.body.shape == .box and b.body.shape == .sphere) return resolve(b, a);
    const c = (if (a.body.shape == .sphere) sphereContact(a, b) else boxes(a, b)) orelse return;
    const ra = c.point - a.p;
    const rb = c.point - b.p;
    const correction = scale(c.n, 0.8 * c.depth / inv);
    a.p -= scale(correction, a.inv_mass);
    b.p += scale(correction, b.inv_mass);
    const relative = b.v + cross(b.w, rb) - a.v - cross(a.w, ra);
    const vn = dot(relative, c.n);
    if (vn >= 0) return;
    const e = @max(a.body.restitution, b.body.restitution);
    const j = -(1 + e) * vn / (a.response(ra, c.n) + b.response(rb, c.n));
    a.apply(ra, scale(c.n, -j));
    b.apply(rb, scale(c.n, j));
    const after = b.v + cross(b.w, rb) - a.v - cross(a.w, ra);
    const slip = after - scale(c.n, dot(after, c.n));
    const speed = @sqrt(dot(slip, slip));
    if (speed < 1e-12) return;
    const t = scale(slip, 1 / speed);
    const friction = @min(j * @sqrt(a.body.friction * b.body.friction), speed / (a.response(ra, t) + b.response(rb, t)));
    a.apply(ra, scale(t, friction));
    b.apply(rb, scale(t, -friction));
}

/// Returns caller-owned world matrices in body order. No scene or cache mutation.
pub fn simulate(a: std.mem.Allocator, bodies: []const Body, o: Options, frame: i32) ![]mesh.Matrix {
    if (!(o.fps >= 1 and o.fps <= 1000) or !bounded(o.gravity) or o.substeps == 0 or o.substeps > 64 or o.iterations == 0 or o.iterations > 32) return error.InvalidPhysics;
    const steps: u64 = @as(u64, @intCast(@max(0, @as(i64, frame) - o.start_frame))) * o.substeps;
    const count: u64 = bodies.len;
    if (count > 256 or steps > 1_000_000 or steps * o.iterations * count * count > 40_000_000) return error.SimulationLimit;
    const states = try a.alloc(State, bodies.len);
    defer a.free(states);
    for (states, bodies, 0..) |*s, *body, i| {
        for (bodies[0..i]) |prev| if (std.mem.eql(u8, body.id, prev.id)) return error.DuplicateBody;
        s.* = try State.init(body);
    }
    const dt = 1 / (o.fps * @as(f64, @floatFromInt(o.substeps)));
    for (0..@as(usize, @intCast(steps))) |_| {
        for (states) |*s| s.advance(dt, o.gravity);
        for (0..o.iterations) |_| {
            for (states, 0..) |*s, i| for (states[i + 1 ..]) |*b| resolve(s, b);
        }
        for (states) |s| if (!bounded(s.p) or !bounded(s.v) or !bounded(s.w)) return error.SimulationDiverged;
    }
    const result = try a.alloc(mesh.Matrix, bodies.len);
    for (result, states) |*m, s| {
        inline for (0..3) |i| m[i] = .{ s.axes[0][i], s.axes[1][i], s.axes[2][i], s.p[i] };
        m[3] = .{ 0, 0, 0, 1 };
    }
    return result;
}

const testing = std.testing;
const ball = Body{ .id = "ball", .shape = .sphere, .radius = 0.5 };
const floor = Body{ .id = "floor", .shape = .box, .dimensions = .{ 10, 10, 1 }, .location = .{ 0, 0, -0.5 }, .active = false };

test "sphere and box land on a passive base, independent replay" {
    var falling = ball;
    falling.location = .{ -2, 0, 2 };
    const cube = Body{ .id = "cube", .shape = .box, .dimensions = @splat(1), .location = .{ 2, 0, 1 }, .rotation = .{ 0, 0, 0.4 } };
    const bodies = [_]Body{ cube, floor, falling };
    const a = testing.allocator;
    const poses = try simulate(a, &bodies, .{}, 25);
    defer a.free(poses);
    const again = try simulate(a, &bodies, .{}, 25);
    defer a.free(again);
    try testing.expectEqualSlices(mesh.Matrix, poses, again);
    try testing.expectApproxEqAbs(0.5, poses[0][2][3], 1e-5);
    try testing.expectApproxEqAbs(@cos(@as(f64, 0.4)), poses[0][0][0], 1e-6);
    try testing.expectEqual(-0.5, poses[1][2][3]);
    try testing.expectApproxEqAbs(0.5, poses[2][2][3], 1e-5);
}

test "elastic impulse against heavier sphere reverses motion" {
    var moving = ball;
    moving.location = .{ -2, 0, 0 };
    moving.velocity = .{ 2, 0, 0 };
    moving.restitution = 1;
    var heavy = ball;
    heavy.id = "heavy";
    heavy.mass = 3;
    const poses = try simulate(testing.allocator, &.{ moving, heavy }, .{ .gravity = @splat(0), .fps = 32 }, 33);
    defer testing.allocator.free(poses);
    try testing.expectApproxEqAbs(-1.5, poses[0][0][3], 1e-9);
    try testing.expectApproxEqAbs(0.5, poses[1][0][3], 1e-9);
}

test "spin, gravity override and friction-induced rolling" {
    var spin = ball;
    spin.gravity = @splat(0);
    spin.angular_velocity = .{ 0, 0, std.math.pi / 2.0 };
    const pose = try simulate(testing.allocator, &.{spin}, .{}, 25);
    defer testing.allocator.free(pose);
    try testing.expectApproxEqAbs(1.0, pose[0][1][0], 1e-9);
    try testing.expectEqual(0.0, pose[0][2][3]);
    var rolling = ball;
    rolling.location = .{ 0, 0, 0.5 };
    rolling.velocity = .{ 1, 0, 0 };
    const poses = try simulate(testing.allocator, &.{ rolling, floor }, .{}, 25);
    defer testing.allocator.free(poses);
    try testing.expect(poses[0][0][3] < 0.9 and poses[0][0][2] > 0.9);
}

test "invalid shapes, duplicate ids and unbounded work are rejected" {
    const a = testing.allocator;
    var invalid = ball;
    invalid.radius = null;
    try testing.expectError(error.InvalidShape, simulate(a, &.{invalid}, .{}, 1));
    try testing.expectError(error.DuplicateBody, simulate(a, &.{ ball, ball }, .{}, 1));
    try testing.expectError(error.InvalidPhysics, simulate(a, &.{ball}, .{ .fps = 0 }, 1));
    try testing.expectError(error.SimulationLimit, simulate(a, &.{ball}, .{ .start_frame = std.math.minInt(i32) }, std.math.maxInt(i32)));
}
