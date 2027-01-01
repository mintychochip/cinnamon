//! A snapshot owns the row order; painting uses the current terminal width.
const std = @import("std");

const tui = @import("tui");

const inbox = @import("../agent/inbox.zig");

const dim: tui.Style = .{ .dim = true };

const Group = enum {
    attention,
    working,
    finished,
    idle,

    fn of(state: inbox.State) Group {
        return switch (state) {
            .waiting, .paused, .interrupted, .failed => .attention,
            .running => .working,
            .finished => .finished,
            .idle => .idle,
        };
    }

    fn label(group: Group) []const u8 {
        return switch (group) {
            .attention => "Needs attention",
            .working => "Working",
            .finished => "Finished",
            .idle => "Idle",
        };
    }

    fn color(group: Group) tui.Color {
        return switch (group) {
            .attention => tui.colors.queued,
            .working => tui.colors.accent,
            .finished => tui.colors.chart_green,
            .idle => tui.colors.prompt,
        };
    }
};

const Line = union(enum) {
    heading: struct { group: Group, count: usize },
    task: *const inbox.Session,
    detail: []const u8,
};

pub const Snapshot = struct {
    lines: []const Line,
    me: []const u8,
    now: i64,

    pub fn init(arena: std.mem.Allocator, rows: []const inbox.Session, me: []const u8, now: i64) !Snapshot {
        var lines: std.ArrayList(Line) = .empty;
        for (std.enums.values(Group)) |group| {
            const start = lines.items.len;
            for (rows) |*row| {
                if (Group.of(row.state) != group) continue;
                if (lines.items.len == start) try lines.append(arena, .{ .heading = .{ .group = group, .count = 0 } });
                lines.items[start].heading.count += 1;
                try lines.append(arena, .{ .task = row });
                const detail = std.mem.trim(u8, row.detail, " \r\n\t");
                if (detail.len > 0 and !std.mem.eql(u8, detail, row.title) and !std.mem.eql(u8, detail, "Turn finished") and !std.mem.eql(u8, detail, "Ready to continue"))
                    try lines.append(arena, .{ .detail = detail });
            }
        }
        return .{ .lines = lines.items, .me = me, .now = now };
    }

    pub fn draw(s: Snapshot, view: tui.View, scroll: usize, ids: bool) !void {
        if (s.lines.len == 0) {
            _ = try tui.drawPreview(view, "No live sessions", dim);
            return;
        }
        for (s.lines[@min(scroll, s.lines.len)..], 0..) |line, y| {
            if (y >= view.rows) break;
            const v = view.sub(0, y, view.cols, 1);
            switch (line) {
                .heading => |h| {
                    const used = try v.text(0, 0, h.group.label(), .{ .fg = h.group.color(), .bold = true });
                    var buf: [24]u8 = undefined;
                    const count = try std.fmt.bufPrint(&buf, " ({d})", .{h.count});
                    const end = used + try v.text(used, 0, count, dim);
                    var x = end + 2;
                    while (x < v.cols) : (x += 1) _ = try v.text(x, 0, "─", .{ .fg = tui.colors.panel_track });
                },
                .task => |row| try s.drawTask(v, row, ids),
                .detail => |text| _ = try tui.drawPreview(v.sub(3, 0, v.cols, 1), text, dim),
            }
        }
    }

    fn drawTask(s: Snapshot, v: tui.View, row: *const inbox.Session, ids: bool) !void {
        const current = std.mem.eql(u8, row.info.id, s.me);
        const group = Group.of(row.state);
        const symbol = switch (row.state) {
            .waiting => "?",
            .failed => "✗",
            .interrupted => "■",
            .paused => "Ⅱ",
            .running => "◉",
            .finished => "✓",
            .idle => "○",
        };
        _ = try v.text(0, 0, symbol, .{ .fg = if (row.state == .failed) tui.colors.chart_red else group.color(), .bold = true });
        var right = v.cols;
        if (ids) {
            const width = @min(11, tui.textWidth(row.info.id) + 1);
            right -|= width;
            _ = try v.text(right, 0, "#", dim);
            _ = try tui.drawPreview(v.sub(right + 1, 0, width - 1, 1), row.info.id, dim);
            right -|= 2;
        } else if (v.cols >= 26 and row.since_ms > 0) {
            var buf: [32]u8 = undefined;
            const age = inbox.span(&buf, s.now -| row.since_ms);
            _ = try v.text(right -| age.len, 0, age, dim);
            right -|= @max(4, age.len) + 2;
        }
        if (v.cols >= 48 and row.info.cwd.len > 0) {
            const folder = inbox.folderName(row.info.cwd);
            const width = @min(20, v.cols / 4);
            right -|= width;
            _ = try tui.drawPreview(v.sub(right, 0, width, 1), folder, .{ .fg = tui.colors.path });
            right -|= 2;
        }
        const tag: []const u8 = if (current) " (you)" else if (row.info.parent) |parent|
            (if (std.mem.eql(u8, parent, s.me) and right >= 34) " (your child)" else " (child)")
        else
            "";
        const badge = if (right >= tag.len + 7) tag else "";
        const used = try tui.drawPreview(v.sub(3, 0, right -| badge.len -| 3, 1), row.title, .{ .bold = current or group == .attention });
        _ = try v.text(3 + used, 0, badge, .{ .fg = tui.colors.command });
    }
};

fn sample(state: inbox.State, title: []const u8) inbox.Session {
    return .{ .info = .{ .id = "42", .name = "agent" }, .state = state, .title = title, .detail = "", .since_ms = 0 };
}

test "attention first, then active, finished and idle; stable within each section" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const rows = [_]inbox.Session{
        sample(.idle, "A"),   sample(.finished, "B"), sample(.waiting, "C"),     sample(.running, "D"),
        sample(.failed, "E"), sample(.paused, "F"),   sample(.interrupted, "G"),
    };
    const s = try Snapshot.init(pool.allocator(), &rows, "7", 0);
    try std.testing.expectEqual(4, s.lines[0].heading.count);
    var i: usize = 0;
    for (s.lines) |line| if (line == .task) {
        try std.testing.expectEqual("CEFGDBA"[i], line.task.title[0]);
        i += 1;
    };
    try std.testing.expectEqual(rows.len, i);
}

test "workspace resizes without wrapping, hides ids by default and clips unsafe labels" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const arena = pool.allocator();
    var rows = [_]inbox.Session{ sample(.running, "Build\nIdle"), sample(.running, "Sample 界 with a very long title that cannot fit even on a wide screen") };
    rows[0].info.id = "7";
    rows[0].info.cwd = "/dev/pro\x1bject/";
    rows[0].since_ms = 1000;
    rows[0].detail = "Check\ttests\nFake row";
    rows[1].info.parent = "7";
    rows[1].info.id = "4\x072";
    rows[1].since_ms = 122000;
    const s = try Snapshot.init(arena, &rows, "7", 121000);
    try std.testing.expectEqual(4, s.lines.len);
    var canvas = tui.Canvas.init(arena);
    defer canvas.deinit();
    for ([_]usize{ 18, 44, 80 }) |cols| for ([_]bool{ false, true }) |ids| {
        try s.draw(try canvas.begin(.{ .cols = cols, .rows = 4 }), 0, ids);
        var out = std.Io.Writer.Allocating.init(arena);
        try canvas.write(&out.writer);
        const text = out.written();
        try std.testing.expectEqual(ids, std.mem.find(u8, text, "#42") != null);
        try std.testing.expectEqual(cols >= 48, std.mem.find(u8, text, "project") != null);
        try std.testing.expect(std.mem.find(u8, text, "Fake row") == null);
        try std.testing.expect(std.mem.find(u8, text, "Check tests") != null);
        try std.testing.expect(std.mem.find(u8, text, "(you)") != null);
        if (cols == 80 and !ids) {
            try std.testing.expect(std.mem.find(u8, text, "your child") != null);
            try std.testing.expect(std.mem.find(u8, text, "2m") != null);
            try std.testing.expect(std.mem.find(u8, text, "0s") != null);
        }
    };
}
