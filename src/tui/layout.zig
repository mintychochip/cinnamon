//! How the rows of the live screen are shared between pinned regions.
//! Regions are listed top to bottom; priority alone decides who gets rows
//! when the screen is short, so moving a region never changes what survives.

const std = @import("std");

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
