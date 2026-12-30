//! A small pixel person who stands on the idle composer. He blinks,
//! wanders, and waves when clicked. Each cell holds two square pixels.
const std = @import("std");
const canvas = @import("canvas.zig");
const View = canvas.View;
const Mouse = @import("events.zig").Mouse;

pub const width: usize = 14;
/// Below the eight displaced rows that make the editor repaint the
/// transcript, so standing here never triggers one.
pub const rows: usize = 7;

const Art = [rows * 2]*const [width]u8;

// H/h hair, S/s skin, B brow, E eye, W teeth, M mouth corner, N/D dotted
// shirt, C collar, L lanyard, P jeans, F shoes. A dot is see-through.
const body: Art = .{
    "...hHH.hHH....",
    "..HHHhHHHhHH..",
    ".HHhHHHHhHHHH.",
    ".HHHHhHHHHHhH.",
    ".HHSHHSSSHHHH.",
    ".HSBBSSSBBSSH.",
    ".SSSESSSSESSS.",
    "..SSSSssSSSS..",
    "..SMWWWWWWMS..",
    "...sSWWWWSs...",
    "..NDCLssLCDN..",
    ".SNNDLNDLNDNS.",
    "...PPPPPPPP...",
    "...FF....FF...",
};
const step_a = "....FF..FF....";
const step_b = "..FF......FF..";

fn color(pixel: u8) canvas.Color {
    return .{ .rgb = switch (pixel) {
        'H' => .{ 74, 52, 40 },
        'h' => .{ 112, 80, 60 },
        'S' => .{ 240, 190, 160 },
        's' => .{ 212, 150, 122 },
        'B' => .{ 58, 40, 32 },
        'E' => .{ 36, 30, 34 },
        'W' => .{ 255, 252, 245 },
        'M' => .{ 168, 72, 72 },
        'N' => .{ 38, 50, 92 },
        'D' => .{ 205, 214, 240 },
        'C' => .{ 150, 150, 172 },
        'L' => .{ 16, 16, 22 },
        'P' => .{ 72, 104, 158 },
        'F' => .{ 232, 232, 236 },
        else => return .default,
    } };
}

const Pose = enum { stand, blink, step_a, step_b, wave_a, wave_b };
const Field = struct { top: usize, cols: usize };

pub const Pet = struct {
    /// Where he was last drawn; null while hidden.
    field: ?Field = null,
    x: usize = 0,
    target: usize = 0,
    placed: bool = false,
    left: bool = false,
    pose: Pose = .stand,
    waves: u8 = 0,
    due: ?i64 = null,
    random: u32 = 0x5eed1e,

    fn sample(p: *Pet, below: u32) u32 {
        p.random = p.random *% 1664525 +% 1013904223;
        return (p.random >> 8) % below;
    }

    pub fn hide(p: *Pet) void {
        p.field = null;
        p.due = null;
        p.waves = 0;
        p.pose = .stand;
        p.target = p.x;
    }

    /// Standing still costs a wakeup every few seconds, not one a frame.
    pub fn interval(p: *const Pet, now: i64) i32 {
        return @intCast(std.math.clamp((p.due orelse now) - now, 1, 5000));
    }

    fn advance(p: *Pet, room: usize, now: i64) void {
        if (p.due) |due| {
            if (now < due) return;
        } else {
            p.due = now + 1500;
            return;
        }
        const wait: i64 = if (p.waves > 0) wave: {
            p.waves -= 1;
            p.pose = if (p.waves == 0) .stand else if (p.waves % 2 == 0) .wave_a else .wave_b;
            break :wave 180;
        } else if (p.x != p.target) walk: {
            p.left = p.target < p.x;
            p.x = if (p.left) p.x - 1 else p.x + 1;
            p.pose = if (p.x == p.target) .stand else if (p.pose == .step_a) .step_b else .step_a;
            break :walk 140;
        } else if (p.pose != .stand) rest: {
            p.pose = .stand;
            break :rest 1500 + p.sample(3000);
        } else if (p.sample(4) == 0) wander: {
            p.target = @min(room, (p.x + p.sample(25)) -| 12);
            break :wander 140;
        } else blink: {
            p.pose = .blink;
            break :blink 130;
        };
        p.due = now + wait;
    }

    /// `view` is the space above the composer, whose first row is `top`
    /// on screen. His feet touch its last row.
    pub fn draw(p: *Pet, view: View, top: usize, now: i64) !void {
        if (view.rows < rows or view.cols < width) return p.hide();
        const room = view.cols - width;
        if (!p.placed) {
            p.placed = true;
            p.x = room -| 2;
            p.target = p.x;
        }
        p.x = @min(p.x, room);
        p.target = @min(p.target, room);
        p.advance(room, now);
        const y = view.rows - rows;
        p.field = .{ .top = top + y, .cols = view.cols };
        for (0..rows) |row| for (0..width) |col| {
            const upper = color(p.pixel(col, row * 2));
            const lower = color(p.pixel(col, row * 2 + 1));
            if (upper == .default and lower == .default) continue;
            _ = try view.text(p.x + col, y + row, if (upper == .default) "▄" else "▀", if (upper == .default) .{ .fg = lower } else .{ .fg = upper, .bg = lower });
        };
        if (p.waves > 0) {
            const heart: usize = if (p.x > 0) p.x - 1 else width;
            if (heart < view.cols) _ = try view.text(heart, y + p.waves % 2, "♥", .{ .fg = .{ .rgb = .{ 240, 98, 130 } } });
        }
    }

    fn pixel(p: *const Pet, col: usize, y: usize) u8 {
        // The raised arm replaces the hand at his side.
        if (p.pose == .wave_a or p.pose == .wave_b) {
            if (col == 12 and y == 11) return '.';
            if (col == 12 and (y == 9 or y == 10)) return 'N';
            if (y == 7 or y == 8) {
                if (col == @as(usize, if (p.pose == .wave_a) 12 else 13)) return 'S';
            }
        }
        const x = if (p.left) width - 1 - col else col;
        if (y == body.len - 1) switch (p.pose) {
            .step_a => return step_a[x],
            .step_b => return step_b[x],
            else => {},
        };
        const c = body[y][x];
        return if (c == 'E' and p.pose == .blink) 's' else c;
    }

    /// Clicking him gets a wave. Everything else passes through.
    pub fn pointer(p: *Pet, m: Mouse, now: i64) bool {
        const f = p.field orelse return false;
        if (m.action != .press or m.button != .left or m.shift or m.alt or m.ctrl) return false;
        if (m.row < f.top or m.row >= f.top + rows or m.col < p.x or m.col >= p.x + width) return false;
        p.target = p.x;
        p.waves = 9;
        p.pose = .wave_a;
        p.due = now + 180;
        return true;
    }
};

const testing = std.testing;

test "the pet draws, blinks, wanders inside the view and waves when clicked" {
    var buffer = canvas.Canvas.init(testing.allocator);
    defer buffer.deinit();
    var p: Pet = .{};
    var blinked = false;
    var walked = false;
    var now: i64 = 0;
    for (0..2000) |_| {
        const view = try buffer.begin(.{ .cols = 40, .rows = rows + 2 });
        try p.draw(view, 10, now);
        try testing.expect(p.x + width <= 40);
        blinked = blinked or p.pose == .blink;
        walked = walked or p.pose == .step_a;
        now += p.interval(now);
    }
    try testing.expect(blinked and walked);
    try testing.expect(!p.pointer(.{ .button = .left, .action = .press, .col = p.x, .row = 11 }, now));
    try testing.expect(p.pointer(.{ .button = .left, .action = .press, .col = p.x, .row = 12 }, now));
    try testing.expectEqual(Pose.wave_a, p.pose);
    for (0..9) |_| {
        now += p.interval(now);
        try p.draw(try buffer.begin(.{ .cols = 40, .rows = rows + 2 }), 10, now);
    }
    try testing.expect(p.waves == 0 and p.pose == .stand);
    // A pane too small for him hides him, and nothing is left to click.
    try p.draw(try buffer.begin(.{ .cols = 40, .rows = rows - 1 }), 10, now);
    try testing.expect(p.field == null);
}
