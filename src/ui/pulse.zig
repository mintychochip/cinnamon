//! The three dots circling beside a running task. The orbit is tilted, so
//! they grow as they come round the front and shrink behind. Each step is
//! a small SVG drawn as a two-cell terminal image. The terminal keeps them
//! all, so a tick only names a different one.

const std = @import("std");
const tui = @import("tui");

pub const step_ms = 40;
/// A third of a turn, where each dot reaches the next one's place and the
/// loop closes. A whole turn takes 1.8 seconds.
const count = 15;

pub const frames: [count][]const u8 = blk: {
    @setEvalBranchQuota(200_000);
    var all: [count][]const u8 = undefined;
    for (&all, 0..) |*source, i| {
        var dots: []const u8 = "";
        for (0..3) |dot| {
            const turn = (@as(f64, @floatFromInt(dot)) + @as(f64, @floatFromInt(i)) / count) / 3 * 2 * std.math.pi;
            const front = (1 + @sin(turn)) / 2;
            // Tenths of a pixel. The space on the right is the gap before
            // the task's name.
            dots = dots ++ std.fmt.comptimePrint("<circle cx=\"{d}\" cy=\"{d}\" r=\"{d}\" fill-opacity=\"0.{d}\"/>", .{
                whole(270 + 190 * @cos(turn)), whole(320 + 110 * @sin(turn)), whole(42 + 42 * front), whole(50 + 49 * front),
            });
        }
        source.* = "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 640 640\"><g fill=\"#e8825f\">" ++ dots ++ "</g></svg>";
    }
    break :blk all;
};

fn whole(comptime value: f64) u32 {
    return @intFromFloat(@round(value));
}

pub fn at(elapsed: i64) usize {
    return @intCast(@mod(@divFloor(elapsed, step_ms), count));
}

test "every step draws and differs from the next, around the loop" {
    const t = std.testing;
    var pictures = tui.Pictures.init(t.allocator, true);
    defer pictures.deinit();
    for (frames, 0..) |source, i| {
        const now = (try pictures.icon(source)).?;
        const next = (try pictures.icon(frames[(i + 1) % count])).?;
        try t.expect(!std.mem.eql(u8, now.raster.rgba, next.raster.rgba));
        // The gap before the name stays clear.
        const r = now.raster;
        for (0..r.height) |y| for (r.width * 9 / 10..r.width) |x| try t.expectEqual(0, r.rgba[(y * r.width + x) * 4 + 3]);
    }
    try t.expectEqual(0, at(0));
    try t.expectEqual(1, at(step_ms));
    try t.expectEqual(0, at(step_ms * count));
}
