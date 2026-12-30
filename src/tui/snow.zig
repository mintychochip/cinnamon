//! Cell-based snow in the empty space above the idle composer. Heights
//! are measured up from the frame, so a growing draft moves the bank too.
const std = @import("std");
const canvas = @import("canvas.zig");
const View = canvas.View;
const Mouse = @import("events.zig").Mouse;

const max_cols = 1024;
const tick_ms = 25;
// Velocities are in cells per 50 ms. Keep fall speed and flick distance
// independent of the faster paint cadence.
const dt: f32 = @as(f32, tick_ms) / 50.0;
const levels = [_][]const u8{ "", "▁", "▂", "▃", "▄", "▅", "▆", "▇", "█" };
const Flake = struct {
    x: f32,
    y: f32,
    phase: f32,
    layer: enum { far, middle, near },

    // One Braille dot every four, three or two ticks. Arbitrary speeds
    // made the same flake alternate between short and long holds.
    fn fall(f: Flake) f32 {
        return switch (f.layer) {
            .far => 0.0625,
            .middle => 1.0 / 12.0,
            .near => 0.125,
        };
    }
};
const Field = struct { top: usize, cols: usize, rows: usize };

fn float(n: usize) f32 {
    return @floatFromInt(n);
}

const Ball = struct {
    x: f32,
    lift: f32 = 0,
    vx: f32 = 0,
    vy: f32 = 0,
    turn: f32 = 0,
    mass: usize = 0,
    grip: ?struct { dx: f32, dy: f32, time: i64 } = null,

    // Each terminal cell holds two square pixels. Even a two-row gap
    // has room for a small ball, and the one-row fallback is a dot.
    fn radius(b: Ball, f: Field) usize {
        return @min(f.rows - 1, if (b.mass >= 70) @as(usize, 3) else if (b.mass >= 10) @as(usize, 2) else 1);
    }

    fn clamp(b: *Ball, f: Field) void {
        const r = b.radius(f);
        const x = std.math.clamp(b.x, float(r), float(f.cols - 1 - r));
        if (x != b.x) b.vx *= -0.48;
        b.x = x;
        b.lift = std.math.clamp(b.lift, 0, float(f.rows - r - 1));
    }

    fn advance(b: *Ball, f: Field) void {
        if (b.grip != null) return;
        b.vy -= 0.18 * dt;
        b.lift += b.vy * dt;
        if (b.lift <= 0) {
            b.vy = if (b.vy < -0.7) -b.vy * 0.34 else 0;
            b.vx *= @sqrt(0.87); // two half-steps per 50 ms
        }
        if (@abs(b.vx) < 0.08) b.vx = 0;
        b.x += b.vx * dt;
        b.clamp(f);
    }

    // A fixed light from the upper left and a rotating ice fleck
    // give the sphere a visible direction of rotation, even on slow drags.
    fn pixel(x: f32, y: f32, turn: f32) canvas.Color {
        const d = x * x + y * y;
        if (d > 1) return .default;
        const light = 0.72 * @sqrt(1 - d) - 0.45 * x - 0.5 * y;
        const dx = x - 0.62 * @cos(turn);
        const dy = y - 0.62 * @sin(turn);
        const speck = dx * dx + dy * dy;
        return .{ .indexed = if (speck < 0.05) 110 else if (light > 0.65) 231 else if (light > 0.3) 195 else if (light > 0) 159 else 117 };
    }

    fn draw(b: Ball, view: View, f: Field) !void {
        const r = b.radius(f);
        const x: usize = @intFromFloat(@round(b.x));
        const pixels: usize = @intFromFloat(@round(b.lift * 2));
        const y = f.rows - 1 - pixels / 2;
        if (r == 0) {
            _ = try view.text(x, y, "●", .{ .fg = .{ .indexed = 231 } });
            return;
        }
        const size = float(r) + 0.42;
        for (0..r + 1) |row| {
            for (0..2 * r + 1) |col| {
                const dx = (float(col) - float(r)) / size;
                const dy = float(2 * row + pixels % 2) - float(r) - 1;
                const upper = pixel(dx, dy / size, b.turn);
                const lower = pixel(dx, (dy + 1) / size, b.turn);
                if (upper == .default and lower == .default) continue;
                _ = try view.text(x - r + col, y - r + row, if (upper == .default) "▄" else "▀", if (upper == .default) .{ .fg = lower } else .{ .fg = upper, .bg = lower });
            }
        }
    }
};

pub const Scene = struct {
    field: ?Field = null,
    flakes: [144]Flake = undefined,
    count: usize = 0,
    drift: [max_cols]u8 = @splat(0), // eighths of a row per column
    random: u32 = 0xb87949cd,
    last: ?i64 = null,
    wind: f32 = 0,
    ball: ?Ball = null,

    // Schedule against the simulation clock, not the end of a redraw:
    // rendering time and intervening keystrokes do not push the tick back.
    pub fn interval(s: *const Scene, now: i64) i32 {
        const elapsed = now - (s.last orelse now);
        return @intCast(std.math.clamp(tick_ms - elapsed, 1, tick_ms));
    }

    fn sample(s: *Scene) f32 {
        s.random = s.random *% 1664525 +% 1013904223;
        return @as(f32, @floatFromInt(s.random >> 8)) / 16777216;
    }

    pub fn hide(s: *Scene) void {
        s.field = null;
        s.count = 0;
        s.last = null;
        s.leave();
    }

    pub fn leave(s: *Scene) void {
        if (s.ball) |*b| b.grip = null;
    }

    fn spawn(s: *Scene, f: Field, scatter: bool) Flake {
        const depth = s.sample();
        return .{
            .x = s.sample() * float(f.cols),
            // Stagger arrivals too, or after one screenful every flake
            // in a layer would switch dots on the very same frame.
            .y = if (scatter) s.sample() * float(f.rows) else float(f.rows) + s.sample() * 0.25,
            .layer = if (depth < 0.45) .far else if (depth < 0.82) .middle else .near,
            .phase = s.sample() * std.math.tau,
        };
    }

    fn settle(s: *Scene, col: usize, cols: usize) void {
        // A soft footprint instead of independent towers. Wind-sculpted
        // crests remain uneven even after the bank has filled in.
        for (col -| 2..@min(cols, col + 3)) |x| {
            const distance = @max(x, col) - @min(x, col);
            const crest: u8 = @intFromFloat(7 + 2 * @sin(float(x) * 0.24) + 1.7 * @sin(float(x) * 0.53));
            s.drift[x] = @min(crest, s.drift[x] + @as(u8, @intCast(3 - distance)));
        }
    }

    fn step(s: *Scene, f: Field) void {
        s.wind += 0.027 * dt;
        const breeze = 0.38 * @sin(s.wind);
        for (s.flakes[0..s.count]) |*flake| {
            const drop = flake.fall();
            flake.phase += drop * 0.32;
            flake.x = @mod(flake.x + (breeze + 0.26 * @sin(flake.phase)) * drop, float(f.cols));
            flake.y -= drop;
            const x = @min(f.cols - 1, @as(usize, @intFromFloat(flake.x)));
            if (flake.y * 8 <= float(s.drift[x])) {
                s.settle(x, f.cols);
                flake.* = s.spawn(f, false);
            }
        }
        if (s.ball) |*b| {
            if (b.grip != null or (b.vx == 0 and b.lift == 0 and b.vy == 0)) return;
            const old = b.x;
            b.advance(f);
            s.roll(old, f);
        }
    }

    fn roll(s: *Scene, old: f32, f: Field) void {
        const b = &s.ball.?;
        const r = b.radius(f);
        b.turn += (b.x - old) / float(r + 1);
        if (b.lift > 0.5) return;
        // Sweep every crossed column, even when mouse events are coalesced.
        const left: usize = @intFromFloat(@round(@min(old, b.x)));
        const right: usize = @intFromFloat(@round(@max(old, b.x)));
        for (s.drift[left -| r..@min(f.cols, right + r + 1)]) |*level| {
            b.mass += level.*;
            level.* = 0;
        }
        b.clamp(f);
    }

    // Composite on a 2 × 4 dot grid before writing cells. A close flake
    // can straddle a row or column without snapping to the next glyph,
    // and crossing paths never erase another flake for a frame.
    const Powder = struct {
        const Cell = struct { mask: u8 = 0, brightness: u8 = 0 };
        const bits = [4][2]u8{ .{ 64, 128 }, .{ 4, 32 }, .{ 2, 16 }, .{ 1, 8 } };
        field: Field,
        cells: []Cell,
        first_row: usize = 0, // counted up from the snowbank

        fn dot(p: Powder, x: usize, y: usize, color: u8) void {
            if (x >= p.field.cols * 2 or y >= p.field.rows * 4) return;
            const row = y / 4;
            if (row < p.first_row or row >= p.first_row + p.cells.len / p.field.cols) return;
            const cell = &p.cells[(row - p.first_row) * p.field.cols + x / 2];
            cell.mask |= bits[y % 4][x % 2];
            cell.brightness = @max(cell.brightness, color);
        }

        fn add(p: Powder, flake: Flake) void {
            const x: usize = @intFromFloat(flake.x * 2);
            const y: usize = @intFromFloat(flake.y * 4);
            const color: u8 = switch (flake.layer) {
                .far => 110,
                .middle => 153,
                .near => 195,
            };
            p.dot(x, y, color);
            if (flake.layer != .far) p.dot(x + 1, y, color);
            if (flake.layer == .near) {
                p.dot(x, y + 1, color);
                p.dot(x + 1, y + 1, color);
            }
        }

        fn draw(p: Powder, view: View) !void {
            for (p.cells, 0..) |cell, index| {
                if (cell.mask == 0) continue;
                var bytes: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(0x2800 + @as(u21, cell.mask), &bytes) catch unreachable;
                _ = try view.text(index % p.field.cols, p.field.rows - 1 - p.first_row - index / p.field.cols, bytes[0..n], .{ .fg = .{ .indexed = cell.brightness } });
            }
        }
    };

    pub fn draw(s: *Scene, view: View, top: usize, now: i64) !void {
        const f: Field = .{ .top = top, .cols = @min(view.cols, s.drift.len), .rows = view.rows };
        if (f.rows == 0 or f.cols < 8) return s.hide();
        if (s.field == null or !std.meta.eql(s.field.?, f)) {
            if (s.field) |prev| if (prev.cols != f.cols or prev.rows != f.rows) {
                for (s.flakes[0..s.count]) |*flake| {
                    flake.x *= float(f.cols) / float(prev.cols);
                    flake.y *= float(f.rows) / float(prev.rows);
                }
            };
            s.leave();
            if (s.ball) |*b| b.clamp(f);
            s.field = f;
        }
        const wanted = @min(s.flakes.len, @max(3, f.cols * f.rows / 32));
        while (s.count < wanted) : (s.count += 1) s.flakes[s.count] = s.spawn(f, true);
        s.count = wanted;
        // Input can request many paints in one tick. Never accelerate the
        // scene on mouse motion or catch up a long pause in a modal.
        const elapsed = std.math.clamp(now - (s.last orelse now), 0, 4 * tick_ms);
        for (0..@intCast(@divTrunc(elapsed, tick_ms))) |_| s.step(f);
        s.last = now - @rem(elapsed, tick_ms);
        // Reuse a fixed scratch block even when the welcome fills a tall
        // terminal. Neighbouring strips share flakes at their boundaries.
        var cells: [8 * max_cols]Powder.Cell = undefined;
        const strip_rows = cells.len / f.cols;
        var first: usize = 0;
        while (first < f.rows) : (first += strip_rows) {
            const count = @min(strip_rows, f.rows - first) * f.cols;
            const powder: Powder = .{ .field = f, .cells = cells[0..count], .first_row = first };
            @memset(powder.cells, .{});
            for (s.flakes[0..s.count]) |flake| powder.add(flake);
            try powder.draw(view);
        }
        for (s.drift[0..f.cols], 0..) |height, x| {
            if (height == 0) continue;
            _ = try view.text(x, f.rows - 1, levels[@min(height, 8)], .{ .fg = .{ .indexed = if (height >= 8) 153 else 195 } });
            if (height > 8 and f.rows > 1) _ = try view.text(x, f.rows - 2, levels[height - 8], .{ .fg = .{ .indexed = 195 } });
        }
    }

    pub fn drawBall(s: *const Scene, view: View) !void {
        if (s.ball) |b| try b.draw(view, s.field orelse return);
    }

    pub fn pointer(s: *Scene, m: Mouse, now: i64) bool {
        const f = s.field orelse return false;
        if (m.shift or m.alt or m.ctrl) {
            s.leave();
            return false;
        }
        const bottom = f.top + f.rows - 1;
        const x = float(@min(m.col, f.cols - 1));
        const y = float(bottom) - float(m.row);
        const press = m.action == .press and m.button == .left;
        const hover = m.action == .motion and m.button == .none;
        const ledge = m.col < f.cols and y >= -1 and y <= 1;
        if (s.ball == null and ledge and (hover or press)) {
            const start = m.col -| 3;
            const end = @min(m.col + 4, f.cols);
            if (!std.mem.allEqual(u8, s.drift[start..end], 0)) {
                s.ball = .{ .x = x };
                // The first clump sweeps loose powder in from both sides.
                for (s.drift[start..end]) |*level| {
                    s.ball.?.mass += level.*;
                    level.* = 0;
                }
                s.ball.?.clamp(f);
            }
        }
        const b = if (s.ball) |*ball| ball else return false;
        if (b.grip) |grip| {
            if ((m.action == .motion and m.button == .left) or (m.action == .release and (m.button == .left or m.button == .none))) {
                const old = b.x;
                const lift = b.lift;
                b.x = x + grip.dx;
                b.lift = y + grip.dy;
                b.clamp(f);
                const elapsed = @max(16, now - grip.time);
                if (b.x != old or b.lift != lift or elapsed > 100) {
                    const scale = 25 / @as(f32, @floatFromInt(elapsed));
                    b.vx = std.math.clamp((b.x - old) * scale, -3, 3);
                    b.vy = std.math.clamp((b.lift - lift) * scale, -1.5, 1.5);
                    b.grip.?.time = now;
                }
                s.roll(old, f);
                if (m.action == .release) s.leave();
                return true;
            }
            s.leave();
        }
        // Grab anywhere on the ball, including its edge on the frame.
        const r = float(b.radius(f));
        if (press and m.col < f.cols and @abs(x - b.x) <= r + 1 and y >= b.lift - 1 and y <= b.lift + r + 0.5) {
            b.grip = .{ .dx = b.x - x, .dy = b.lift - y, .time = now };
            b.vx = 0;
            b.vy = 0;
            return true;
        }
        return false;
    }
};

test "close flakes cross cell boundaries one dot at a time and merge with distant snow" {
    var cells: [4]Scene.Powder.Cell = @splat(.{});
    const p: Scene.Powder = .{ .field = .{ .cols = 2, .rows = 2, .top = 0 }, .cells = &cells };
    var flake: Flake = .{ .x = 0.5, .y = 1, .phase = 0, .layer = .near };
    p.add(flake);
    try std.testing.expect(cells[0].mask == 0 and cells[2].mask == 160);
    @memset(&cells, .{});
    flake.y -= 2 * flake.fall();
    p.add(flake);
    try std.testing.expect(cells[0].mask == 8 and cells[1].mask == 1);
    try std.testing.expect(cells[2].mask == 128 and cells[3].mask == 64);
    p.add(.{ .x = 0.1, .y = 0.1, .phase = 0, .layer = .far });
    try std.testing.expect(cells[0].mask == 72 and cells[0].brightness == 195);
}

test "landing flakes build a soft bank without tying speed to input" {
    var scene: Scene = .{};
    var buffer = canvas.Canvas.init(std.testing.allocator);
    defer buffer.deinit();
    const view = try buffer.begin(.{ .cols = 80, .rows = 16 });
    try scene.draw(view, 3, 1000);
    const start = scene.flakes[0];
    try std.testing.expectEqual(25, scene.interval(1000));
    try scene.draw(view, 3, 1020);
    try std.testing.expectEqual(start, scene.flakes[0]);
    try std.testing.expectEqual(5, scene.interval(1020));
    try scene.draw(view, 3, 1025);
    try std.testing.expectEqual(25, scene.interval(1025));
    try std.testing.expectEqual(1, scene.interval(1090));
    try std.testing.expect(scene.flakes[0].y != start.y);
    for (0..500) |_| scene.step(scene.field.?);
    try std.testing.expect(!std.mem.allEqual(u8, scene.drift[0..80], 0));
    try std.testing.expect(!std.mem.allEqual(u8, scene.drift[0..80], scene.drift[0]));
    try std.testing.expect(std.mem.max(u8, &scene.drift) <= 11);
}

test "hover gathers locally; a drag rolls through the bank and a flick coasts to rest" {
    const expect = std.testing.expect;
    var s: Scene = .{};
    const f: Field = .{ .top = 3, .cols = 80, .rows = 14 };
    s.field = f;
    @memset(&s.drift, 4);
    try expect(!s.pointer(.{ .action = .motion, .button = .none, .col = 22, .row = 17 }, 0));
    try expect(s.ball.?.radius(f) == 2 and s.drift[22] == 0 and s.drift[10] == 4);
    try expect(!s.pointer(.{ .action = .motion, .button = .none, .col = 45, .row = 16 }, 1));
    try expect(s.ball.?.x == 22);
    try expect(s.pointer(.{ .action = .press, .button = .left, .col = 23, .row = 15 }, 10));
    try expect(s.pointer(.{ .action = .motion, .button = .left, .col = 42, .row = 15 }, 70));
    try expect(s.ball.?.x == 41 and s.ball.?.turn > 0 and s.ball.?.radius(f) == 3);
    try expect(std.mem.allEqual(u8, s.drift[22..42], 0));
    try expect(s.pointer(.{ .action = .release, .button = .left, .col = 42, .row = 15 }, 80));
    s.step(f);
    try expect(s.ball.?.x > 41);
    for (0..80) |_| s.step(f);
    try expect(s.ball.?.vx == 0 and s.ball.?.grip == null);
    try expect(!s.pointer(.{ .action = .press, .button = .wheel_up, .col = 40, .row = 16 }, 500));
}

test "a snowball can be lifted, falls on release, and fits a resized gap" {
    const expect = std.testing.expect;
    var s: Scene = .{};
    const f: Field = .{ .top = 2, .cols = 80, .rows = 14 };
    s.field = f;
    s.ball = .{ .x = 60, .mass = 100 };
    try expect(s.pointer(.{ .action = .press, .button = .left, .col = 60, .row = 15 }, 0));
    try expect(s.pointer(.{ .action = .motion, .button = .left, .col = 60, .row = 1 }, 150));
    try expect(s.ball.?.lift == 10);
    try expect(s.pointer(.{ .action = .release, .button = .left, .col = 60, .row = 1 }, 350));
    for (0..60) |_| s.step(f);
    try expect(s.ball.?.lift == 0 and s.ball.?.vy == 0);
    var buffer = canvas.Canvas.init(std.testing.allocator);
    defer buffer.deinit();
    for ([_]usize{ 14, 4, 3, 2, 1 }) |rows| {
        const view = try buffer.begin(.{ .cols = 18, .rows = rows });
        try s.draw(view, 2, 500);
        try s.drawBall(view);
        try expect(s.ball.?.x <= 17 - float(s.ball.?.radius(s.field.?)));
    }
    s.hide();
    try expect(!s.pointer(.{ .action = .press, .button = .left, .col = 14, .row = 2 }, 600));
}

test "a tall field paints its top and bottom through separate scratch strips" {
    var s: Scene = .{};
    var buffer = canvas.Canvas.init(std.testing.allocator);
    defer buffer.deinit();
    const view = try buffer.begin(.{ .cols = 160, .rows = 80 });
    try s.draw(view, 0, 100);
    for (s.flakes[0..s.count]) |*flake| flake.* = .{ .x = 3, .y = 79.1, .layer = .far, .phase = 0 };
    s.flakes[0].y = 0.1;
    s.flakes[1].y = 50.9;
    s.flakes[1].layer = .near;
    try s.draw(try buffer.begin(.{ .cols = 160, .rows = 80 }), 0, 100);
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try buffer.write(&out.writer);
    var lines = std.mem.splitScalar(u8, out.written(), '\n');
    for (0..80) |i| try std.testing.expectEqual(i == 0 or i == 28 or i == 29 or i == 79, lines.next().?.len > 0);
}
