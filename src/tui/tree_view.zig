const std = @import("std");
const canvas = @import("canvas.zig");
const events = @import("events.zig");
const widgets = @import("widgets.zig");

/// Caller-owned preorder forest. A deeper successor makes a node a branch.
/// Collapsing it leaves all descendants' expansion flags intact.
pub const TreeView = struct {
    pub const Node = struct {
        label: []const u8,
        depth: usize = 0,
        expanded: bool = false,
    };

    nodes: []Node = &.{},
    /// Source index, unlike the scroll offset which counts visible rows.
    selected: usize = 0,
    scroll: widgets.Scroll = .{},
    page: usize = 1,
    style: canvas.Style = .{},
    selected_style: canvas.Style = .{ .fg = .cyan, .bold = true },

    fn branch(t: *const TreeView, i: usize) bool {
        return i + 1 < t.nodes.len and t.nodes[i + 1].depth > t.nodes[i].depth;
    }

    // Each forward pass visits each source node at most once, even for
    // deeply nested trees. No ancestor stack or visible-index buffer.
    fn next(t: *const TreeView, i: usize) usize {
        var j = i + 1;
        if (!t.nodes[i].expanded) {
            while (j < t.nodes.len and t.nodes[j].depth > t.nodes[i].depth) j += 1;
        }
        return j;
    }

    fn sourceAt(t: *const TreeView, row: usize) usize {
        var i: usize = 0;
        for (0..row) |_| i = t.next(i);
        return i;
    }

    const Rows = struct { selected: usize = 0, count: usize = 0 };

    // A selection hidden by an external collapse falls back to that branch.
    fn measure(t: *TreeView) Rows {
        const target = t.selected;
        t.selected = 0;
        var rows: Rows = .{};
        var i: usize = 0;
        while (i < t.nodes.len) : (i = t.next(i)) {
            if (i <= target) {
                t.selected = i;
                rows.selected = rows.count;
            }
            rows.count += 1;
        }
        return rows;
    }

    pub fn handleKey(t: *TreeView, key: events.Key) bool {
        var rows = t.measure();
        if (rows.count == 0) return false;
        const node = &t.nodes[t.selected];
        switch (key.code) {
            .right => if (t.branch(t.selected)) {
                if (node.expanded) t.selected += 1 else node.expanded = true;
            },
            .left => {
                if (node.expanded and t.branch(t.selected)) {
                    node.expanded = false;
                } else {
                    var i = t.selected;
                    while (i > 0) {
                        i -= 1;
                        if (t.nodes[i].depth < node.depth) {
                            t.selected = i;
                            break;
                        }
                    }
                }
            },
            else => {
                if (!widgets.navigate(&rows.selected, rows.count, t.page, false, key)) return false;
                t.selected = t.sourceAt(rows.selected);
            },
        }
        return true;
    }

    pub fn draw(t: *TreeView, view: canvas.View) !void {
        const rows = t.measure();
        t.page = view.rows;
        t.scroll.ensure(rows.selected, rows.count, view.rows);
        if (view.cols == 0 or view.rows == 0 or rows.count == 0) return;
        var i = t.sourceAt(t.scroll.offset);
        for (0..@min(view.rows, rows.count - t.scroll.offset)) |y| {
            const node = t.nodes[i];
            const on = i == t.selected;
            const style = if (on) t.selected_style else t.style;
            const row = view.sub(0, y, view.cols, 1);
            if (on and (style.reverse or style.bg != .default)) try row.fill(style);
            _ = try row.text(0, 0, if (on) "› " else "  ", style);
            // Clamp indentation so deep rows still have room for a label.
            const x = 2 + @min(node.depth *| 2, view.cols -| 5);
            if (t.branch(i)) _ = try row.text(x, 0, if (node.expanded) "▾" else "▸", style);
            if (view.cols > x + 2) _ = try widgets.drawPreview(row.sub(x + 2, 0, view.cols - x - 2, 1), node.label, style);
            i = t.next(i);
        }
    }
};

fn expectMove(t: *TreeView, code: events.Code, index: usize) !void {
    try std.testing.expect(t.handleKey(.{ .code = code }));
    try std.testing.expectEqual(index, t.selected);
}

test "left and right preserve descendant state and find the parent across siblings" {
    var nodes = [_]TreeView.Node{
        .{ .label = "root" },
        .{ .label = "branch", .depth = 1, .expanded = true },
        .{ .label = "leaf", .depth = 2 },
        .{ .label = "sibling", .depth = 1 },
    };
    var tree = TreeView{ .nodes = &nodes };
    try expectMove(&tree, .right, 0);
    try std.testing.expect(nodes[0].expanded);
    try expectMove(&tree, .right, 1);
    try expectMove(&tree, .right, 2);
    try expectMove(&tree, .right, 2);
    try expectMove(&tree, .down, 3);
    try expectMove(&tree, .left, 0);
    try expectMove(&tree, .left, 0);
    try std.testing.expect(!nodes[0].expanded and nodes[1].expanded);
    try expectMove(&tree, .end, 0);
}

test "navigation and scrolling count visible rows but report source indices" {
    var nodes = [_]TreeView.Node{
        .{ .label = "root", .expanded = true },
        .{ .label = "branch", .depth = 1 },
        .{ .label = "hidden", .depth = 2 },
        .{ .label = "next", .depth = 1 },
        .{ .label = "last" },
    };
    var tree = TreeView{ .nodes = &nodes, .selected = 2 };
    var c = canvas.Canvas.init(std.testing.allocator);
    defer c.deinit();
    try tree.draw(try c.begin(.{ .cols = 14, .rows = 2 }));
    try std.testing.expectEqual(1, tree.selected);
    try expectMove(&tree, .page_down, 4);
    try tree.draw(try c.begin(.{ .cols = 14, .rows = 2 }));
    try std.testing.expectEqual(2, tree.scroll.offset);
    try expectMove(&tree, .page_up, 1);
    try expectMove(&tree, .down, 3);
    try expectMove(&tree, .up, 1);
    try expectMove(&tree, .home, 0);
    try expectMove(&tree, .end, 4);
}

test "empty and narrow views clip inside their bounds" {
    var tree = TreeView{ .selected = 7, .selected_style = .{} };
    var c = canvas.Canvas.init(std.testing.allocator);
    defer c.deinit();
    const view = try c.begin(.{ .cols = 10, .rows = 1 });
    try tree.draw(view);
    try std.testing.expect(!tree.handleKey(.{ .code = .down }));
    var nodes = [_]TreeView.Node{.{ .label = "foobar" }};
    tree.nodes = &nodes;
    try tree.draw(view.sub(0, 0, 0, 0));
    try tree.draw(view.sub(0, 0, 1, 1));
    _ = try view.text(9, 0, "!", .{});
    try tree.draw(view.sub(2, 0, 7, 1));
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try c.write(&out.writer);
    try std.testing.expectEqualStrings("› ›   fo…!", out.written());
}
