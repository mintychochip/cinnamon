//! One loop per activity. Draw in a 24-unit square, leaving room on the
//! right of the terminal icon for the gap before the task name.
const std = @import("std");
const Writer = std.Io.Writer;
const Error = Writer.Error;
const tau = std.math.tau;

pub const Motion = enum {
    thinking,
    pondering,
    idea,
    planning,
    comparing,
    deciding,
    investigating,
    reading,
    scanning,
    browsing,
    inspecting,
    tracing,
    coding,
    editing,
    typing,
    running,
    building,
    refactoring,
    testing,
    debugging,
    reviewing,
    verifying,
    retrying,
    waiting,
    delegating,
    collaborating,
    merging,
    saving,
    polishing,
    done,
};

pub fn count(m: Motion) usize {
    return switch (m) {
        .running => 35,
        .coding, .saving => 45,
        .debugging => 48,
        .thinking, .scanning, .editing, .typing, .testing, .verifying => 50,
        .idea, .building, .refactoring, .retrying, .collaborating, .done => 55,
        .planning, .comparing, .investigating, .reviewing, .delegating, .merging, .polishing => 60,
        .reading, .tracing => 65,
        .deciding, .browsing => 70,
        .pondering => 75,
        .inspecting => 80,
        .waiting => 85,
    };
}

fn wave(t: f64) f64 {
    return (1 - @cos(t)) / 2;
}

fn cube(x: f64) f64 {
    return x * x * x;
}

fn dot(w: *Writer, x: f64, y: f64, r: f64, opacity: f64) Error!void {
    if (r <= 0 or opacity <= 0) return;
    try w.print("<circle cx='{d:.3}' cy='{d:.3}' r='{d:.3}' fill='#e8825f' opacity='{d:.3}'/>", .{ x, y, r, opacity });
}

const outline = " fill='none' stroke='#e8825f' stroke-width='{d}'";

fn ring(w: *Writer, x: f64, y: f64, r: f64, width: f64) Error!void {
    try w.print("<circle cx='{d}' cy='{d}' r='{d:.3}'" ++ outline ++ "/>", .{ x, y, r, width });
}

fn path(w: *Writer, comptime d: []const u8, args: anytype, width: f64, opacity: f64) Error!void {
    try w.print("<path d='" ++ d ++ "'" ++ outline ++ " opacity='{d:.3}'/>", args ++ .{ width, opacity });
}

fn move(w: *Writer, x: f64, y: f64) Error!void {
    try w.print("<g transform='translate({d:.3} {d:.3})'>", .{ x, y });
}

fn turn(w: *Writer, degrees: f64) Error!void {
    try w.print("<g transform='rotate({d:.3} 12 12)'>", .{degrees});
}

fn spark(w: *Writer, x: f64, y: f64, r: f64) Error!void {
    try move(w, x, y);
    try w.print("<path fill='#e8825f' d='M0 {d:.3}Q0 0 {d:.3} 0Q0 0 0 {d:.3}Q0 0 {d:.3} 0Q0 0 0 {d:.3}'/></g>", .{ -r, r, r, -r, -r });
}

const page = "M5 3H15L19 7V21H5Z M15 3V8H19";
const three = [_]f64{ 0, 1, 2 };

pub fn draw(w: *Writer, m: Motion, frame: usize) Error!void {
    const n = count(m);
    const t = tau * @as(f64, @floatFromInt(frame % n)) / @as(f64, @floatFromInt(n));
    const a = wave(t);
    const s = @sin(t);
    try w.writeAll("<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 640 640'>" ++
        "<g transform='translate(6 56) scale(22)' stroke-linecap='round' stroke-linejoin='round'>");
    switch (m) {
        .thinking => for (three) |i| {
            const bounce = wave(t - i * 0.85);
            try dot(w, 5 + i * 7, 13 - 5 * cube(bounce), 2.2 + 0.6 * bounce, 1);
        },
        .pondering => {
            try ring(w, 12, 11, 8.5, 2);
            try dot(w, 9 + 1.5 * s, 10 - a, 1.25, 1);
            try dot(w, 15 + 1.5 * s, 10 - a, 1.25, 1);
            try path(w, "M7 7L10 6 M11 15L15 14", .{}, 1.5, 1);
            try move(w, 0, -a);
            try path(w, "M14 21Q20 22 20 16M17 19L13 19", .{}, 3, 1);
            try w.writeAll("</g>");
        },
        .idea => {
            try move(w, 0, -a);
            try path(w, "M9 16C9 13 6 13 6 9A6 6 0 0 1 18 9C18 13 15 13 15 16Z M10 20H14", .{}, 2, 1);
            try dot(w, 12, 10, 1 + 1.5 * a, 1);
            try w.writeAll("</g>");
            try dot(w, 2, 8, 1.3, cube(a));
            try dot(w, 22, 8, 1.3, cube(a));
        },
        .planning => for (three) |i| {
            const progress = wave(t - i);
            try dot(w, 5, 6 + i * 6, 1.7, 1);
            try path(w, "M10 {d}h{d:.3}", .{ 6 + i * 6, 6 + 4 * progress }, 2, 0.35 + 0.65 * progress);
        },
        .comparing => {
            try path(w, "M12 4V20M8 20H16", .{}, 2, 1);
            try turn(w, 14 * s);
            try path(w, "M4 12H20", .{}, 2, 1);
            try dot(w, 5, 9, 2.2, 1);
            try dot(w, 19, 9, 2.2, 1);
            try w.writeAll("</g>");
        },
        .deciding => {
            try path(w, "M12 21V14L5 7M12 14L19 7M3 11V5H9M15 5H21V11", .{}, 2, 0.55);
            try dot(w, 12 + 7 * s, 14 - 7 * @abs(s), 2.4, 1);
        },
        .investigating => {
            try move(w, 2 * s, 1.4 * @sin(2 * t));
            try ring(w, 10, 10, 5.8, 2.4);
            try path(w, "M14.5 14.5L20 20", .{}, 3, 1);
            try dot(w, 9, 9, 1.3, 1);
            try w.writeAll("</g>");
        },
        .reading => {
            try path(w, page, .{}, 2, 1);
            for (three) |i| {
                const focus = wave(t - i * 1.4);
                try path(w, "M8 {d}h{d}", .{ 11 + i * 3.5, 8 - i }, 1.7, 0.2 + 0.8 * focus * focus);
            }
        },
        .scanning => {
            try path(w, "M3 8V4H8M16 4H21V8M3 16V20H8M16 20H21V16", .{}, 2, 1);
            try path(w, "M4 {d:.3}h16", .{12 + 6 * s}, 2.6, 1);
        },
        .browsing => {
            try ring(w, 12, 12, 9, 2);
            try path(w, "M3 12H21", .{}, 2, 1);
            try w.print("<ellipse cx='12' cy='12' rx='{d:.3}' ry='9'" ++ outline ++ "/>", .{ 1 + 4 * a, 1.7 });
            try dot(w, 12 + 8 * s, 12, 2, 1);
        },
        .inspecting => {
            const blink = std.math.pow(f64, a, 16);
            try path(w, "M2 12Q12 {d:.3} 22 12Q12 {d:.3} 2 12Z", .{ -2 + 13 * blink, 26 - 13 * blink }, 2, 1);
            try dot(w, 12 + 3 * s, 12, 3.4 * (1 - blink), 1);
        },
        .tracing => {
            try path(w, "M5 5Q31 12 9 19", .{}, 2, 0.5);
            try dot(w, 5, 5, 2.5, 1);
            try dot(w, 9, 19, 2.5, 1);
            try dot(w, 5 + 52 * a - 48 * a * a, 5 + 14 * a, 2, 1);
        },
        .coding => try path(w, "M{d:.3} 7L{d:.3} 12l5 5M{d:.3} 7l5 5-5 5M14 5L10 19", .{ 8 - a, 3 - a, 16 + a }, 2.2, 1),
        .editing => {
            try path(w, "M3 21H20", .{}, 2, 0.45);
            try move(w, 3 * s, -1.4 * wave(3 * t));
            try path(w, "M7 18L8 14L17 5L20 8L11 17Z M14 8L17 11", .{}, 2, 1);
            try w.writeAll("</g>");
        },
        .typing => {
            try path(w, "M4 6h15M4 12h12M4 18h{d:.3}M{d:.3} 16v4", .{ 3 + 10 * a, 10 + 10 * a }, 2, 1);
        },
        .running => {
            try path(w, "M3 5H21V19H3Z M6 9L9 12L6 15", .{}, 2, 1);
            try path(w, "M12 15H17", .{}, 2, 0.15 + 0.85 * a);
        },
        .building => for (three) |i| {
            try move(w, 0, -i * 5 - 3 * cube(wave(t - i)));
            try path(w, "M4 17L12 14L20 17L12 20Z", .{}, 2, 1);
            try w.writeAll("</g>");
        },
        .refactoring => {
            try turn(w, 180 * a);
            try path(w, "M5 11Q6 5 13 6H18L15 3M19 13Q18 19 11 18H6L9 21", .{}, 2, 1);
            try dot(w, 12, 12, 2, 1);
            try w.writeAll("</g>");
        },
        .testing => {
            try path(w, "M9 3H15M10 3V10L4 20H20L14 10V3", .{}, 2, 1);
            try path(w, "M8 15Q12 {d:.3} 16 15", .{12 + 4 * s}, 2, 1);
            try dot(w, 12, 14 - 8 * a, 1.3, 1 - cube(a) * a);
        },
        .debugging => {
            try move(w, 1.3 * s, 0.8 * @sin(2 * t));
            try ring(w, 12, 13, 6, 2);
            try path(w, "M9 7L7 4M15 7L17 4M12 11V18", .{}, 2, 1);
            for (three) |i| {
                const y = 9 + i * 4;
                const leg = 2 * @sin(t + i);
                try path(w, "M6 {d}l-3 {d:.3} M18 {d}l3 {d:.3}", .{ y, leg, y, -leg }, 2, 1);
            }
            try w.writeAll("</g>");
        },
        .reviewing => {
            try path(w, page, .{}, 2, 1);
            try move(w, 0, 1.5 * s);
            try path(w, "M8 13L11 16L16 11", .{}, 2.1, 1);
            try w.writeAll("</g>");
        },
        .verifying => {
            try ring(w, 12, 12, 8 + a, 2);
            try move(w, 0, -a);
            try path(w, "M8 12L11 15L16 10", .{}, 2.2, 1);
            try w.writeAll("</g>");
        },
        .retrying => {
            try turn(w, 360 * (t - s) / tau);
            try path(w, "M19 10A7.5 7.5 0 1 0 19 15M19 4V10H13", .{}, 2.4, 1);
            try w.writeAll("</g>");
        },
        .waiting => {
            try turn(w, 180 * cube(a) * a);
            try path(w, "M6 4H18Q18 9 12 12Q6 15 6 20H18Q18 15 12 12Q6 9 6 4Z", .{}, 2, 1);
            try dot(w, 12, 14 + 3 * wave(2 * t), 1.5, 1);
            try w.writeAll("</g>");
        },
        .delegating => {
            try dot(w, 12, 5, 3, 1);
            for (three) |i| {
                try path(w, "M12 8L{d} 17", .{5 + 7 * i}, 1.5, 0.45);
                try dot(w, 5 + 7 * i, 18, 1.8 + wave(t - i), 1);
            }
        },
        .collaborating => for (three) |i| {
            try turn(w, 120 * i);
            try dot(w, 12, 6 + 2 * @sin(t - i), 3, 1);
            try w.writeAll("</g>");
        },
        .merging => {
            try path(w, "M6 4Q6 13 12 13T18 4M12 13V21", .{}, 2, 0.5);
            const dx = 6 * (1 - a * a);
            try dot(w, 12 - dx, 4 + 9 * a, 2.3, 1);
            try dot(w, 12 + dx, 4 + 9 * a, 2.3, 1);
            try dot(w, 12, 20, 1.7 + a, 1);
        },
        .saving => {
            try path(w, "M4 16V20H20V16", .{}, 2, 1);
            try move(w, 0, 3 * a);
            try path(w, "M12 3V14M7 9L12 14L17 9", .{}, 2.4, 1);
            try w.writeAll("</g>");
        },
        .polishing => {
            try spark(w, 10, 13, 6 + 3 * a);
            try spark(w, 18, 6, 1 + 4 * (1 - a));
            try spark(w, 19, 18, 1 + 2 * wave(t + 1));
        },
        .done => {
            try move(w, 0, -2 * cube(a) * a * a);
            try path(w, "M5 12L10 17L19 7", .{}, 2.6, 1);
            try w.writeAll("</g>");
            for (three) |i| {
                try turn(w, i * 45 - 45);
                try dot(w, 12, 5 - 3 * a, 1.2, cube(a));
                try w.writeAll("</g>");
            }
        },
    }
    try w.writeAll("</g></svg>");
}

test "every motion fits its frame buffer and animates as a terminal icon" {
    const tui = @import("tui");
    for (std.enums.values(Motion)) |m| {
        // Pictures.icon caches by address: keep the sampled frames distinct.
        var buffers: [2][2048]u8 = undefined;
        var pictures = tui.Pictures.init(std.testing.allocator, true);
        defer pictures.deinit();
        var first: []const u8 = undefined;
        for (0..count(m)) |frame| {
            var w = Writer.fixed(&buffers[@intFromBool(frame != 0)]);
            try draw(&w, m, frame);
            if (frame != 0 and frame != count(m) / 4) continue;
            const icon = (try pictures.icon(w.buffered())) orelse return error.InvalidIcon;
            if (frame == 0) {
                first = icon.raster.rgba;
            } else {
                try std.testing.expect(!std.mem.eql(u8, first, icon.raster.rgba));
            }
        }
    }
}
