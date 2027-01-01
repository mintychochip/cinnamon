//! Graph task completion per turn from A/B results.json files.
//!
//! Each run needs `progress`: snapshots of percent of independent checks
//! passing after N root tool calls (see ab_test.py --progress). Any harness
//! that can emit the same runs[]/progress shape can join the chart later.
//! Finished runs hold their final value, so the x axis is turns spent.
//! Solid: mean check completion. Dashed: share of runs fully passing.
//!
//!     zig run bench/progress_graph.zig -- OUT.svg LABEL=results.json [LABEL=results.json ...]
//!
//! Labels name panels; arms inside a file become series.
const std = @import("std");
const Allocator = std.mem.Allocator;

const colors = [_][]const u8{ "#2563eb", "#dc2626", "#059669", "#d97706" };
const width = 880;
const panel_height = 300;
const pad = 56;

const Point = struct { turn: usize, percent: f64 };
const Run = struct { arm: []const u8, progress: ?[]const Point = null };
const Results = struct { runs: []const Run };
const Series = struct { arm: []const u8, checks: []const f64, solved: []const f64, n: usize };
const Panel = struct { label: []const u8, last: usize, arms: []const Series };

fn series(a: Allocator, runs: []const Run, arm: []const u8, last: usize) !Series {
    const checks = try a.alloc(f64, last + 1);
    const solved = try a.alloc(f64, last + 1);
    var n: usize = 0;
    for (checks, solved, 0..) |*mean, *full, turn| {
        var sum: f64 = 0;
        var done: f64 = 0;
        n = 0;
        for (runs) |run| {
            if (!std.mem.eql(u8, run.arm, arm)) continue;
            n += 1;
            var seen: f64 = 0;
            for (run.progress.?) |p| if (p.turn <= turn) {
                seen = p.percent;
            };
            sum += seen;
            if (seen == 100) done += 1;
        }
        const count: f64 = @floatFromInt(n);
        mean.* = sum / count;
        full.* = 100 * done / count;
    }
    return .{ .arm = arm, .checks = checks, .solved = solved, .n = n };
}

/// The control, `a`, first, then by name.
fn armBefore(_: void, x: []const u8, y: []const u8) bool {
    const control = std.mem.eql(u8, x, "a");
    if (control != std.mem.eql(u8, y, "a")) return control;
    return std.mem.lessThan(u8, x, y);
}

fn escape(a: Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (text) |c| switch (c) {
        '&' => try out.appendSlice(a, "&amp;"),
        '<' => try out.appendSlice(a, "&lt;"),
        '>' => try out.appendSlice(a, "&gt;"),
        '"' => try out.appendSlice(a, "&quot;"),
        '\'' => try out.appendSlice(a, "&#x27;"),
        else => try out.append(a, c),
    };
    return out.items;
}

fn list(a: Allocator, values: []const f64) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (values, 0..) |v, i| try out.print(a, "{s}{d:.1}", .{ if (i > 0) ", " else "", v });
    return out.items;
}

const Scale = struct {
    last: usize,
    top: usize,

    const height = panel_height - 84;

    fn x(s: Scale, turn: usize) f64 {
        return pad + (width - pad - 190) * @as(f64, @floatFromInt(turn)) / @as(f64, @floatFromInt(@max(s.last, 1)));
    }

    fn y(s: Scale, percent: f64) f64 {
        return @as(f64, @floatFromInt(s.top)) + height * (1 - percent / 100);
    }
};

fn draw(a: Allocator, panels: []const Panel) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 {d} {d}\" font-family=\"system-ui,sans-serif\" font-size=\"14\">\n", .{ width, panel_height * panels.len + 30 });
    for (panels, 0..) |panel, i| {
        const s: Scale = .{ .last = panel.last, .top = i * panel_height + 44 };
        try out.print(a, "<text x=\"{d}\" y=\"{d}\" font-weight=\"600\">{s} — % complete by tool turn</text>\n", .{ pad, s.top - 16, try escape(a, panel.label) });
        for ([_]f64{ 0, 25, 50, 75, 100 }) |v| {
            try out.print(a, "<line x1=\"{d}\" y1=\"{d:.1}\" x2=\"{d:.1}\" y2=\"{d:.1}\" stroke=\"#888\" stroke-opacity=\".3\"/>", .{ pad, s.y(v), s.x(s.last), s.y(v) });
            try out.print(a, "<text x=\"{d}\" y=\"{d:.1}\" text-anchor=\"end\" fill=\"#666\">{d}</text>\n", .{ pad - 8, s.y(v) + 5, v });
        }
        for (0..s.last + 1) |turn| try out.print(a, "<text x=\"{d:.1}\" y=\"{d}\" text-anchor=\"middle\" fill=\"#666\">{d}</text>\n", .{ s.x(turn), s.top + Scale.height + 22, turn });
        for (panel.arms, 0..) |arm, j| {
            const color = colors[j % colors.len];
            for ([_][]const f64{ arm.checks, arm.solved }, [_][]const u8{ "", " stroke-dasharray=\"5 4\"" }) |values, dash| {
                try out.appendSlice(a, "<polyline points=\"");
                for (values, 0..) |v, turn| try out.print(a, "{s}{d:.1},{d:.1}", .{ if (turn > 0) " " else "", s.x(turn), s.y(v) });
                try out.print(a, "\" fill=\"none\" stroke=\"{s}\" stroke-width=\"2.5\"{s}/>\n", .{ color, dash });
                for (values, 0..) |v, turn| try out.print(a, "<circle cx=\"{d:.1}\" cy=\"{d:.1}\" r=\"3\" fill=\"{s}\"/>\n", .{ s.x(turn), s.y(v), color });
            }
            const y = s.top + 14 + j * 44;
            const x = s.x(s.last);
            try out.print(a, "<line x1=\"{d:.0}\" y1=\"{d}\" x2=\"{d:.0}\" y2=\"{d}\" stroke=\"{s}\" stroke-width=\"2.5\"/>", .{ x + 16, y, x + 44, y, color });
            try out.print(a, "<text x=\"{d:.0}\" y=\"{d}\">{s} (n={d})</text>", .{ x + 50, y + 5, try escape(a, arm.arm), arm.n });
            try out.print(a, "<text x=\"{d:.0}\" y=\"{d}\" fill=\"#666\" font-size=\"12\">dashed: fully solved</text>\n", .{ x + 50, y + 23 });
        }
    }
    try out.appendSlice(a, "</svg>\n");
    return out.items;
}

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const cwd = std.Io.Dir.cwd();
    const stdout = std.Io.File.stdout();
    const args = try init.minimal.args.toSlice(a);
    if (args.len < 3) {
        std.debug.print("usage: progress_graph OUT.svg LABEL=results.json [LABEL=results.json ...]\n", .{});
        std.process.exit(2);
    }
    var panels: std.ArrayList(Panel) = .empty;
    for (args[2..]) |spec| {
        const label, const path = std.mem.cut(u8, spec, "=") orelse return error.ExpectedLabelAndPath;
        const results = try std.json.parseFromSliceLeaky(Results, a, try cwd.readFileAlloc(io, path, a, .unlimited), .{ .ignore_unknown_fields = true });
        var runs: std.ArrayList(Run) = .empty;
        var arms: std.array_hash_map.String(void) = .empty;
        var last: usize = 0;
        for (results.runs) |run| {
            const progress = run.progress orelse continue;
            if (progress.len == 0) continue;
            try runs.append(a, run);
            try arms.put(a, run.arm, {});
            for (progress) |p| last = @max(last, p.turn);
        }
        if (runs.items.len == 0) {
            std.debug.print("progress_graph: no runs with progress in {s}\n", .{path});
            std.process.exit(1);
        }
        const names = try a.dupe([]const u8, arms.keys());
        std.mem.sort([]const u8, names, {}, armBefore);
        const lines = try a.alloc(Series, names.len);
        for (lines, names) |*line, arm| {
            line.* = try series(a, runs.items, arm, last);
            try stdout.writeStreamingAll(io, try std.fmt.allocPrint(a, "{s} {s} n={d} checks% [{s}] solved% [{s}]\n", .{ label, arm, line.n, try list(a, line.checks), try list(a, line.solved) }));
        }
        try panels.append(a, .{ .label = label, .last = last, .arms = lines });
    }
    try cwd.writeFile(io, .{ .sub_path = args[1], .data = try draw(a, panels.items) });
    try stdout.writeStreamingAll(io, try std.fmt.allocPrint(a, "{s}\n", .{args[1]}));
}
