//! How the rows of the live screen are shared between pinned regions.
//! Regions are listed top to bottom; priority alone decides who gets rows
//! when the screen is short, so moving a region never changes what survives.

const std = @import("std");
const canvas = @import("canvas.zig");
const events = @import("events.zig");
const widgets = @import("widgets.zig");

pub const Region = struct {
    /// Rows it would like.
    want: usize,
    /// Fewer than this is useless, so it gets this many or none.
    min: usize = 1,
    /// Higher is served first; ties go to the region listed first.
    priority: u8,
};

pub const max_regions = 16;

/// Fills `rows[i]` for `regions[i]`, never more than `height` in total.
/// Every region gets its minimum, in priority order, before any grows.
pub fn allocate(height: usize, regions: []const Region, rows: []usize) void {
    std.debug.assert(regions.len <= max_regions and rows.len == regions.len);
    var order_buf: [max_regions]usize = undefined;
    const order = order_buf[0..regions.len];
    for (order, 0..) |*slot, i| slot.* = i;
    std.sort.insertion(usize, order, regions, struct {
        fn before(all: []const Region, a: usize, b: usize) bool {
            return all[a].priority > all[b].priority;
        }
    }.before);

    @memset(rows, 0);
    var left = height;
    for (order) |i| {
        const need = @min(regions[i].min, regions[i].want);
        if (need > left) continue;
        rows[i] = need;
        left -= need;
    }
    for (order) |i| {
        // A region that missed its minimum stays out.
        if (rows[i] == 0 and regions[i].min > 0) continue;
        const more = @min(regions[i].want - rows[i], left);
        rows[i] += more;
        left -= more;
    }
}

test "minimums go by priority before anything grows" {
    // A pinned chart, tasks, live output, composer.
    const regions = [_]Region{
        .{ .want = 8, .min = 3, .priority = 1 },
        .{ .want = 5, .priority = 2 },
        .{ .want = 20, .priority = 0 },
        .{ .want = 4, .min = 4, .priority = 3 },
    };
    const cases = [_]struct { usize, [4]usize }{
        .{ 40, .{ 8, 5, 20, 4 } },
        .{ 16, .{ 6, 5, 1, 4 } },
        .{ 9, .{ 3, 1, 1, 4 } },
        // Too short for the chart, so the rows go to what can use them.
        .{ 7, .{ 0, 2, 1, 4 } },
        // The composer is all or nothing.
        .{ 3, .{ 0, 2, 1, 0 } },
        .{ 0, .{ 0, 0, 0, 0 } },
    };
    for (cases) |case| {
        var rows: [4]usize = undefined;
        allocate(case[0], &regions, &rows);
        try std.testing.expectEqualSlices(usize, &case[1], &rows);
    }
}

pub const max_layers = 16;

/// A named z-ordered rectangle recorded while drawing a frame.
pub const Layer = struct {
    id: u16,
    rect: widgets.Rect,
};

/// Fixed-capacity hit-test stack for layered views. Push base regions first
/// and overlays last; `hit` and `hitMouse` search front-to-back so the
/// topmost control claims pointer events before whatever sits behind it.
pub const Layers = struct {
    items: [max_layers]Layer = undefined,
    len: usize = 0,

    pub fn clear(l: *Layers) void {
        l.len = 0;
    }

    pub fn push(l: *Layers, id: u16, rect: widgets.Rect) bool {
        if (l.len == max_layers) return false;
        l.items[l.len] = .{ .id = id, .rect = rect };
        l.len += 1;
        return true;
    }

    /// Record `view` in canvas-absolute coordinates so hits match `events.Mouse`.
    pub fn pushView(l: *Layers, id: u16, view: canvas.View) bool {
        return l.push(id, widgets.Rect.fromView(view));
    }

    pub fn hit(l: *const Layers, col: usize, row: usize) ?u16 {
        var i = l.len;
        while (i > 0) {
            i -= 1;
            if (l.items[i].rect.contains(col, row)) return l.items[i].id;
        }
        return null;
    }

    pub fn hitMouse(l: *const Layers, mouse: events.Mouse) ?u16 {
        return l.hit(mouse.col, mouse.row);
    }
};

test "layers hit-test topmost overlay before underlying content" {
    const t = std.testing;
    var c = canvas.Canvas.init(t.allocator);
    defer c.deinit();
    const root = try c.begin(.{ .cols = 40, .rows = 12 });
    const chart = root.sub(2, 1, 30, 8);
    const pill_rect = (widgets.Rect{ .cols = chart.cols, .rows = chart.rows }).anchor(.top_center, 10, 1, 1, 0);
    const pill = try widgets.overlay(chart, pill_rect, .{});
    const badge_rect = (widgets.Rect{ .cols = chart.cols, .rows = chart.rows }).anchor(.top_right, 4, 1, 1, 0);
    const badge = try widgets.overlay(chart, badge_rect, .{});

    var layers: Layers = .{};
    try t.expect(layers.pushView(1, chart));
    try t.expect(layers.pushView(2, pill));
    try t.expect(layers.pushView(3, badge));

    try t.expectEqual(@as(?u16, 2), layers.hit(15, 1));
    try t.expectEqual(@as(?u16, 3), layers.hit(28, 1));
    try t.expectEqual(@as(?u16, 1), layers.hit(15, 2));
    try t.expectEqual(@as(?u16, 1), layers.hit(5, 1));
    try t.expectEqual(@as(?u16, null), layers.hit(0, 0));
    try t.expectEqual(@as(?u16, 2), layers.hitMouse(.{ .action = .press, .button = .left, .col = 15, .row = 1 }));

    layers.clear();
    try t.expectEqual(@as(?u16, null), layers.hit(15, 1));
    for (0..max_layers) |i| try t.expect(layers.push(@intCast(i), .{ .cols = 1, .rows = 1 }));
    try t.expect(!layers.push(99, .{ .cols = 1, .rows = 1 }));
}
