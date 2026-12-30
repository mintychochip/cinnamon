//! A small terminal Mermaid flowchart renderer.
//!
//! The supported language is the useful acyclic core as models write it:
//! `flowchart` in any direction (or `graph`), nodes with common shapes,
//! chains and `&` groups, plain, dotted and thick edges with either label
//! spelling, and comments. Dressing that doesn't change the graph —
//! subgraphs, classes, styling, `<br/>` labels, frontmatter — flattens
//! away, since losing a fill colour beats losing the drawing. A cycle or
//! another diagram type still rejects the whole chart, so Markdown shows
//! the source rather than a graph that means something different.
//!
//! Nodes draw as cards joined by rounded wires when they fit, and as
//! compact delimiters when they do not. Long edges get dummy lanes in
//! the ranks they cross, and a chart that does not fit in its own
//! direction tries the other one. A pane too narrow for either gets the
//! chart stacked downwards, with wrapped labels, rather than its source.

const std = @import("std");
const canvas = @import("canvas.zig");
const terminal = @import("terminal.zig");

pub const max_bytes = 16 * 1024;
const max_nodes = 32;
const max_edges = 64;
const max_entities = 192;
const max_segments = 256;
const max_height = 256;

const Orientation = enum { horizontal, vertical };

const Label = struct {
    text: []const u8 = "",
    width: usize = 0,

    fn init(raw: []const u8) ?Label {
        var text = std.mem.trim(u8, raw, " \t");
        if (text.len >= 2 and text[0] == '"' and text[text.len - 1] == '"') {
            text = text[1 .. text.len - 1];
        }
        // HTML line breaks and stray quotes would need a second label
        // language. Keep those charts as source.
        if (std.mem.findScalar(u8, text, '"') != null or std.mem.find(u8, text, "<br") != null) return null;
        const width = terminal.textWidth(text);
        return if (width == 0) null else .{ .text = text, .width = width };
    }
};

const Node = struct {
    id: []const u8,
    label: Label,
    open: []const u8 = "[",
    close: []const u8 = "]",
    rank: usize = 0,
};

const Edge = struct { from: usize, to: usize, label: Label = .{} };

const Entity = struct {
    rank: usize,
    slot: usize = 0,
    node: ?usize = null,
    edge: ?usize = null,
    x: usize = 0,
    y: usize = 0,
    width: usize = 1,
    arrow: bool = false,
};

const Segment = struct {
    edge: usize,
    from: usize,
    to: usize,
    first: bool,
    route: enum { straight, source, target } = .straight,
    trunk: usize = 0,
    label_main: usize = 0,
    label_cross: usize = 0,
};

const Text = struct { x: usize, y: usize, bytes: []const u8, style: canvas.Style };

/// Reusable chart and grid buffers. A rendered chart borrows its source
/// labels until the next render, so callers draw it before reusing either.
pub const Chart = struct {
    allocator: std.mem.Allocator,
    nodes: [max_nodes]Node = undefined,
    edges: [max_edges]Edge = undefined,
    entities: [max_entities]Entity = undefined,
    segments: [max_segments]Segment = undefined,
    count: usize = 0,
    links: usize = 0,
    entity_count: usize = 0,
    segment_count: usize = 0,
    ranks: usize = 0,
    requested: Orientation = .vertical,
    orientation: Orientation = .vertical,
    cards: bool = true,
    width: usize = 0,
    height: usize = 0,
    grid: std.ArrayList(u8) = .empty,
    texts: std.ArrayList(Text) = .empty,
    /// The source with `<br/>` flattened, when it had any.
    plain: std.ArrayList(u8) = .empty,

    pub fn init(allocator: std.mem.Allocator) Chart {
        return .{ .allocator = allocator };
    }

    pub fn deinit(c: *Chart) void {
        c.grid.deinit(c.allocator);
        c.texts.deinit(c.allocator);
        c.plain.deinit(c.allocator);
    }

    /// Rows needed, or null when the source is outside the subset, cyclic,
    /// or too tall to be worth drawing. Width alone doesn't reject one.
    pub fn render(c: *Chart, source: []const u8, cols: usize) std.mem.Allocator.Error!?usize {
        if (cols == 0 or source.len > max_bytes) return null;
        if (!c.parse(try c.plainSource(source)) or !c.prepare()) return null;
        // Direction is the author's choice, so drop the cards before
        // turning the chart; source stays the last resort.
        const other: Orientation = if (c.requested == .horizontal) .vertical else .horizontal;
        for ([_]Orientation{ c.requested, other }) |orientation| {
            for ([_]bool{ true, false }) |cards| {
                if (try c.layout(orientation, cards, cols)) return c.height;
            }
        }
        return if (try c.layoutStacked(cols)) c.height else null;
    }

    /// Labels sit on one row, so a `<br/>` a model wrote to wrap one
    /// becomes the space it stood for. The copy lives in the chart, since
    /// labels borrow the text they were parsed from.
    fn plainSource(c: *Chart, source: []const u8) std.mem.Allocator.Error![]const u8 {
        if (std.mem.findScalar(u8, source, '<') == null and std.mem.find(u8, source, "&nbsp;") == null) return source;
        c.plain.clearRetainingCapacity();
        try c.plain.ensureTotalCapacity(c.allocator, source.len);
        var i: usize = 0;
        while (i < source.len) {
            if (std.mem.startsWith(u8, source[i..], "&nbsp;")) {
                c.plain.appendAssumeCapacity(' ');
                i += "&nbsp;".len;
            } else if (source[i] == '<' and i + 3 < source.len and
                std.ascii.eqlIgnoreCase(source[i + 1 .. i + 3], "br") and std.mem.findScalar(u8, ">/ \t", source[i + 3]) != null and
                std.mem.findScalar(u8, source[i..@min(source.len, i + 10)], '>') != null)
            {
                const end = std.mem.findScalar(u8, source[i..], '>').?;
                c.plain.appendAssumeCapacity(' ');
                i += end + 1;
            } else {
                c.plain.appendAssumeCapacity(source[i]);
                i += 1;
            }
        }
        return c.plain.items;
    }

    pub fn draw(c: *const Chart, view: canvas.View) !void {
        try c.drawStyled(view, false);
    }

    /// The same drawing without terminal styles, for headless stderr.
    pub fn writeText(c: *const Chart, writer: *std.Io.Writer) !void {
        var surface = canvas.Canvas.init(c.allocator);
        defer surface.deinit();
        try c.drawStyled(try surface.begin(.{ .cols = c.width, .rows = c.height }), true);
        try surface.write(writer);
    }

    fn drawStyled(c: *const Chart, view: canvas.View, plain: bool) !void {
        // Corners curve; junctions stay square, since Unicode has no
        // rounded tee and a curve there would hide an arm.
        const glyphs = [_][]const u8{ " ", "╵", "╶", "╰", "╷", "│", "╭", "├", "╴", "╯", "─", "┴", "╮", "┤", "┬", "┼" };
        const wire: canvas.Style = if (plain) .{} else .{ .fg = .cyan };
        for (0..@min(c.height, view.rows)) |y| {
            for (0..@min(c.width, view.cols)) |x| {
                const cell = c.grid.items[y * c.width + x];
                if (cell & 0x80 == 0 and cell & 0x0f != 0) {
                    _ = try view.text(x, y, glyphs[cell & 0x0f], wire);
                }
            }
        }
        for (c.texts.items) |text| {
            _ = try view.text(text.x, text.y, text.bytes, if (plain) .{} else text.style);
        }
    }

    fn parse(c: *Chart, source: []const u8) bool {
        if (source.len > max_bytes) return false;
        c.count = 0;
        c.links = 0;
        c.entity_count = 0;
        c.segment_count = 0;
        c.ranks = 0;
        c.width = 0;
        c.height = 0;
        c.requested = .vertical;
        var header = false;
        var frontmatter = false;
        var lines = std.mem.splitScalar(u8, source, '\n');
        while (lines.next()) |line| {
            // A title in frontmatter names the chart, and the reply around
            // it already does that, so the block simply goes.
            if (!header and std.mem.eql(u8, std.mem.trim(u8, line, " \t\r"), "---")) {
                frontmatter = !frontmatter;
                continue;
            }
            if (frontmatter) continue;
            var p: Parser = .{ .rest = std.mem.trim(u8, line, " \t\r") };
            while (true) {
                p.rest = std.mem.trimStart(u8, p.rest, " \t");
                if (p.rest.len == 0 or p.take("%%")) break;
                if (p.take(";")) continue;
                if (!header) {
                    if (!p.header(c)) return false;
                    header = true;
                } else if (!p.statement(c)) return false;
                p.rest = std.mem.trimStart(u8, p.rest, " \t");
                if (p.rest.len != 0 and p.rest[0] != ';' and !std.mem.startsWith(u8, p.rest, "%%")) return false;
            }
        }
        return header and c.count != 0;
    }

    fn prepare(c: *Chart) bool {
        var state: [max_nodes]u8 = @splat(0);
        for (0..c.count) |i| if (!c.visit(i, &state)) return false;
        for (c.nodes[0..c.count]) |*node| node.rank = 0;
        for (0..c.count) |_| {
            for (c.edges[0..c.links]) |edge| {
                c.nodes[edge.to].rank = @max(c.nodes[edge.to].rank, c.nodes[edge.from].rank + 1);
            }
        }
        c.ranks = 0;
        for (c.nodes[0..c.count]) |node| c.ranks = @max(c.ranks, node.rank + 1);

        for (0..c.count) |i| {
            if (!c.addEntity(.{ .rank = c.nodes[i].rank, .node = i })) return false;
        }
        for (c.edges[0..c.links], 0..) |edge, e| {
            var rank = c.nodes[edge.from].rank + 1;
            while (rank < c.nodes[edge.to].rank) : (rank += 1) {
                if (!c.addEntity(.{ .rank = rank, .edge = e })) return false;
            }
        }
        for (0..c.ranks) |rank| {
            var slot: usize = 0;
            for (c.entities[0..c.entity_count]) |*entity| if (entity.rank == rank) {
                entity.slot = slot;
                slot += 1;
            };
        }
        for (c.edges[0..c.links], 0..) |edge, e| {
            var rank = c.nodes[edge.from].rank;
            while (rank < c.nodes[edge.to].rank) : (rank += 1) {
                if (c.segment_count == max_segments) return false;
                c.segments[c.segment_count] = .{
                    .edge = e,
                    .from = c.entityAt(edge, e, rank),
                    .to = c.entityAt(edge, e, rank + 1),
                    .first = rank == c.nodes[edge.from].rank,
                };
                c.segment_count += 1;
            }
        }
        // A few barycentre sweeps are enough at transcript scale, and stable
        // sorting keeps the author's order whenever the graph has no opinion.
        for (0..4) |_| {
            for (1..c.ranks) |rank| c.sortRank(rank, true);
            var rank = c.ranks;
            while (rank > 1) {
                rank -= 1;
                c.sortRank(rank - 1, false);
            }
        }
        return true;
    }

    fn visit(c: *const Chart, node: usize, state: *[max_nodes]u8) bool {
        if (state[node] == 1) return false;
        if (state[node] == 2) return true;
        state[node] = 1;
        for (c.edges[0..c.links]) |edge| {
            if (edge.from == node and !c.visit(edge.to, state)) return false;
        }
        state[node] = 2;
        return true;
    }

    fn addEntity(c: *Chart, entity: Entity) bool {
        if (c.entity_count == max_entities) return false;
        c.entities[c.entity_count] = entity;
        c.entity_count += 1;
        return true;
    }

    fn entityAt(c: *const Chart, edge: Edge, edge_index: usize, rank: usize) usize {
        for (c.entities[0..c.entity_count], 0..) |entity, i| {
            if (entity.rank != rank) continue;
            if (entity.node) |node| {
                if ((rank == c.nodes[edge.from].rank and node == edge.from) or
                    (rank == c.nodes[edge.to].rank and node == edge.to)) return i;
            } else if (entity.edge.? == edge_index) return i;
        }
        unreachable;
    }

    fn sortRank(c: *Chart, rank: usize, forward: bool) void {
        var indices: [max_entities]usize = undefined;
        var keys: [max_entities]f32 = undefined;
        var n: usize = 0;
        while (true) {
            const found = for (c.entities[0..c.entity_count], 0..) |entity, i| {
                if (entity.rank == rank and entity.slot == n) break i;
            } else break;
            indices[n] = found;
            var sum: f32 = 0;
            var neighbours: f32 = 0;
            for (c.segments[0..c.segment_count]) |segment| {
                const neighbour: ?usize = if (forward and segment.to == found)
                    segment.from
                else if (!forward and segment.from == found)
                    segment.to
                else
                    null;
                if (neighbour) |i| {
                    sum += @floatFromInt(c.entities[i].slot);
                    neighbours += 1;
                }
            }
            keys[n] = if (neighbours == 0) @floatFromInt(n) else sum / neighbours;
            n += 1;
        }
        var i: usize = 1;
        while (i < n) : (i += 1) {
            const index = indices[i];
            const key = keys[i];
            var j = i;
            while (j > 0 and keys[j - 1] > key) : (j -= 1) {
                indices[j] = indices[j - 1];
                keys[j] = keys[j - 1];
            }
            indices[j] = index;
            keys[j] = key;
        }
        for (indices[0..n], 0..) |index, slot| c.entities[index].slot = slot;
    }

    fn layout(c: *Chart, orientation: Orientation, cards: bool, cols: usize) std.mem.Allocator.Error!bool {
        c.orientation = orientation;
        c.cards = cards;
        c.grid.clearRetainingCapacity();
        c.texts.clearRetainingCapacity();
        for (c.entities[0..c.entity_count]) |*entity| {
            entity.arrow = false;
            entity.width = if (entity.node) |i|
                if (cards) c.nodes[i].label.width + 4 else c.nodes[i].open.len + c.nodes[i].label.width + c.nodes[i].close.len
            else
                1;
        }

        var extents: [max_nodes]usize = @splat(0);
        if (orientation == .horizontal) {
            var most: usize = 0;
            for (0..c.ranks) |rank| most = @max(most, c.rankCount(rank));
            const pitch: usize = if (cards) 4 else 2;
            c.height = most * pitch - 1;
            for (c.entities[0..c.entity_count]) |*entity| {
                // A bypass lane is one wire, not a card: y is its wire row,
                // while a card's y is its top border.
                entity.y = (most - c.rankCount(entity.rank)) * pitch / 2 + entity.slot * pitch +
                    @intFromBool(cards and entity.node == null);
                extents[entity.rank] = @max(extents[entity.rank], entity.width);
            }
            if (cards) {
                // Don't keep the blank rows a lane's slot reserved at
                // either edge.
                var top: usize = c.height;
                var bottom: usize = 0;
                for (c.entities[0..c.entity_count]) |entity| {
                    top = @min(top, entity.y);
                    bottom = @max(bottom, entity.y + if (entity.node == null) @as(usize, 1) else 3);
                }
                for (c.entities[0..c.entity_count]) |*entity| entity.y -= top;
                c.height = bottom - top;
            }
        } else {
            if (!c.layoutColumns(cols)) return false;
            @memset(extents[0..c.ranks], if (cards) 3 else 1);
        }

        var cursor: usize = 0;
        for (0..c.ranks) |rank| {
            for (c.entities[0..c.entity_count]) |*entity| if (entity.rank == rank) {
                if (orientation == .horizontal) entity.x = cursor else entity.y = cursor;
                if (entity.node == null and orientation == .horizontal) entity.width = extents[rank];
            };
            cursor += extents[rank];
            if (rank + 1 < c.ranks) cursor = c.layoutGap(rank, cursor);
        }
        if (orientation == .horizontal) c.width = cursor else c.height = cursor;
        if (c.width > cols or c.height > max_height or c.width == 0 or c.height == 0) return false;

        try c.grid.resize(c.allocator, c.width * c.height);
        @memset(c.grid.items, 0);
        for (c.segments[0..c.segment_count]) |segment| c.drawSegment(segment);
        for (c.entities[0..c.entity_count], 0..) |entity, index| if (entity.node) |i| {
            if (cards) {
                if (!try c.addCard(entity, index, c.nodes[i])) return false;
                continue;
            }
            const node = c.nodes[i];
            const wire: canvas.Style = .{ .fg = .cyan };
            if (!try c.addText(entity.x, entity.y, node.open, node.open.len, wire)) return false;
            if (!try c.addText(entity.x + node.open.len, entity.y, node.label.text, node.label.width, .{ .bold = true })) return false;
            if (!try c.addText(entity.x + node.open.len + node.label.width, entity.y, node.close, node.close.len, wire)) return false;
        };
        for (c.segments[0..c.segment_count]) |segment| {
            const label = c.edges[segment.edge].label;
            if (!segment.first or label.width == 0) continue;
            const x = if (orientation == .horizontal) segment.label_main else segment.label_cross;
            const y = if (orientation == .horizontal) segment.label_cross else segment.label_main;
            if (!try c.addText(x, y, label.text, label.width, .{ .italic = true })) return false;
        }
        for (c.segments[0..c.segment_count]) |segment| {
            const target = &c.entities[segment.to];
            if (target.node == null or target.arrow) continue;
            target.arrow = true;
            const main = c.mainStart(target.*) - 1;
            const across = c.cross(target.*);
            const x = if (orientation == .horizontal) main else across;
            const y = if (orientation == .horizontal) across else main;
            if (!try c.addText(x, y, if (orientation == .horizontal) "▶" else "▼", 1, .{ .fg = .cyan })) return false;
        }
        return true;
    }

    const Branch = struct { x: usize, last: bool };

    const Stack = struct {
        cols: usize,
        y: usize = 0,
        shown: [max_nodes]bool = @splat(false),
        spines: [max_nodes]usize = undefined,
        spine_count: usize = 0,
    };

    /// A chart the pane is too narrow for, stacked downwards instead of
    /// given up on. Cards side by side need the widest rank in full, which
    /// a fifty-column agent pane rarely has once a model writes real
    /// labels, and the source it fell back to was the worst reading of
    /// all. A chain runs straight down, branches indent, and labels wrap,
    /// so this fits any width worth reading in.
    fn layoutStacked(c: *Chart, cols: usize) std.mem.Allocator.Error!bool {
        if (cols < 20) return false;
        c.grid.clearRetainingCapacity();
        c.texts.clearRetainingCapacity();
        c.width = 0;
        c.height = 0;
        var s: Stack = .{ .cols = cols };
        var first = true;
        for (0..c.count) |i| {
            const fed = for (c.edges[0..c.links]) |edge| {
                if (edge.to == i) break true;
            } else false;
            if (fed or s.shown[i]) continue;
            if (!first) s.y += 1;
            first = false;
            if (!try c.stackNode(&s, i, 0, null)) return false;
        }
        if (s.y == 0 or c.width == 0) return false;
        c.height = s.y;
        try c.grid.resize(c.allocator, c.width * c.height);
        @memset(c.grid.items, 0);
        return true;
    }

    fn stackText(c: *Chart, s: *const Stack, x: usize, bytes: []const u8, style: canvas.Style) std.mem.Allocator.Error!void {
        c.width = @max(c.width, x + terminal.textWidth(bytes));
        try c.texts.append(c.allocator, .{ .x = x, .y = s.y, .bytes = bytes, .style = style });
    }

    /// Start a row with the branches still open above it. Whatever the row
    /// itself draws at one of those columns lands afterwards and wins.
    fn stackRow(c: *Chart, s: *const Stack) std.mem.Allocator.Error!bool {
        if (s.y >= max_height) return false;
        for (s.spines[0..s.spine_count]) |x| {
            try c.stackText(s, x, "│", .{ .fg = .cyan });
        }
        return true;
    }

    fn stackNode(c: *Chart, s: *Stack, node: usize, indent: usize, branch: ?Branch) std.mem.Allocator.Error!bool {
        const wire: canvas.Style = .{ .fg = .cyan };
        var kids: [max_edges]usize = undefined;
        var kid_count: usize = 0;
        for (c.edges[0..c.links], 0..) |edge, e| if (edge.from == node) {
            kids[kid_count] = e;
            kid_count += 1;
        };
        const again = s.shown[node];
        s.shown[node] = true;

        var lines: [64][]const u8 = undefined;
        const count = wrapLabel(c.nodes[node].label.text, s.cols - indent - 2, &lines) orelse return false;
        for (lines[0..count], 0..) |line, i| {
            if (!try c.stackRow(s)) return false;
            if (i == 0) {
                if (branch) |b| {
                    try c.stackText(s, b.x, if (b.last) "╰" else "├", wire);
                    try c.stackText(s, b.x + 1, "─", wire);
                }
                try c.stackText(s, indent, if (again) "○" else "●", wire);
            } else if (kid_count != 0 and !again) {
                // The spine to the children keeps running through a label
                // that had to wrap.
                try c.stackText(s, indent, "│", wire);
            }
            try c.stackText(s, indent + 2, line, .{ .bold = true, .dim = again });
            if (again and i + 1 == count) {
                const at = indent + 3 + terminal.textWidth(line);
                if (at < s.cols) try c.stackText(s, at, "↑", wire);
            }
            s.y += 1;
        }
        // A join is one node, not two that share a label, so the second
        // path to it points at the copy above and stops there.
        if (again or kid_count == 0) return true;

        if (kid_count == 1) {
            const edge = c.edges[kids[0]];
            if (!try c.stackEdge(s, edge.label, indent, null)) return false;
            if (!try c.stackRow(s)) return false;
            try c.stackText(s, indent, "▼", wire);
            s.y += 1;
            return c.stackNode(s, edge.to, indent, null);
        }
        // Deep branching stops indenting rather than squeezing the labels
        // out of the pane.
        const child = @min(indent + 3, s.cols - 18);
        for (kids[0..kid_count], 0..) |e, i| {
            const edge = c.edges[e];
            const last = i + 1 == kid_count;
            if (!last) {
                s.spines[s.spine_count] = indent;
                s.spine_count += 1;
            }
            const lead: Branch = .{ .x = indent, .last = last };
            const drawn = if (edge.label.width != 0) blk: {
                if (!try c.stackEdge(s, edge.label, child, lead)) break :blk false;
                break :blk try c.stackNode(s, edge.to, child, null);
            } else try c.stackNode(s, edge.to, child, lead);
            if (!last) s.spine_count -= 1;
            if (!drawn) return false;
        }
        return true;
    }

    /// An edge label on its own rows, beside the wire it names.
    fn stackEdge(c: *Chart, s: *Stack, label: Label, x: usize, branch: ?Branch) std.mem.Allocator.Error!bool {
        if (label.width == 0) return true;
        const wire: canvas.Style = .{ .fg = .cyan };
        // A straight edge labels beside its spine; a branch labels where
        // its child will sit.
        const at = if (branch == null) x + 2 else x;
        var lines: [64][]const u8 = undefined;
        const count = wrapLabel(label.text, s.cols - at, &lines) orelse return false;
        for (lines[0..count], 0..) |line, i| {
            if (!try c.stackRow(s)) return false;
            if (branch) |b| {
                if (i == 0) {
                    try c.stackText(s, b.x, if (b.last) "╰" else "├", wire);
                    try c.stackText(s, b.x + 1, "─", wire);
                }
            } else try c.stackText(s, x, "│", wire);
            try c.stackText(s, at, line, .{ .italic = true });
            s.y += 1;
        }
        return true;
    }

    /// A three-row card, with the Mermaid shape kept in its border and
    /// ports where wires meet it. Borders sit back in dim cyan so bold
    /// labels and the brighter wires carry the chart.
    fn addCard(c: *Chart, entity: Entity, index: usize, node: Node) std.mem.Allocator.Error!bool {
        const g: [7][]const u8 = if (std.mem.eql(u8, node.open, "{"))
            .{ "╱", "╲", "╲", "╱", "<", ">", "─" }
        else if (std.mem.eql(u8, node.open, "{{"))
            .{ "╭", "╮", "╰", "╯", "<", ">", "─" }
        else if (std.mem.eql(u8, node.open, "[["))
            .{ "╒", "╕", "╘", "╙", "║", "║", "═" }
        else if (std.mem.eql(u8, node.open, "((") or std.mem.eql(u8, node.open, "([") or std.mem.eql(u8, node.open, "("))
            .{ "╭", "╮", "╰", "╯", "(", ")", "─" }
        else if (std.mem.eql(u8, node.open, ">"))
            .{ "╭", "╮", "╰", "╯", ">", "│", "─" }
        else
            .{ "╭", "╮", "╰", "╯", "│", "│", "─" };
        var incoming = false;
        var outgoing = false;
        for (c.segments[0..c.segment_count]) |segment| {
            incoming = incoming or segment.to == index;
            outgoing = outgoing or segment.from == index;
        }
        const border: canvas.Style = .{ .fg = .cyan, .dim = true };
        const right = entity.x + entity.width - 1;
        const centre = c.cross(entity);
        for (entity.x..right + 1) |x| {
            var top = if (x == entity.x) g[0] else if (x == right) g[1] else g[6];
            var bottom = if (x == entity.x) g[2] else if (x == right) g[3] else g[6];
            if (c.orientation == .vertical and x == centre) {
                if (incoming) top = "┴";
                if (outgoing) bottom = "┬";
            }
            if (!try c.addText(x, entity.y, top, 1, border)) return false;
            if (!try c.addText(x, entity.y + 2, bottom, 1, border)) return false;
        }
        const left_side = if (c.orientation == .horizontal and incoming) "┤" else g[4];
        const right_side = if (c.orientation == .horizontal and outgoing) "├" else g[5];
        if (!try c.addText(entity.x, entity.y + 1, left_side, 1, border)) return false;
        if (!try c.addText(right, entity.y + 1, right_side, 1, border)) return false;
        return c.addText(entity.x + 2, entity.y + 1, node.label.text, node.label.width, .{ .bold = true });
    }

    /// Pack the widest rank first, then work outwards so a shorter label
    /// doesn't pull an otherwise straight branch out of its column.
    fn layoutColumns(c: *Chart, cols: usize) bool {
        const gutter = 2;
        var totals: [max_nodes]usize = @splat(0);
        for (c.entities[0..c.entity_count]) |entity| {
            if (entity.slot != 0) totals[entity.rank] += gutter;
            totals[entity.rank] += entity.width;
        }
        const anchor = std.mem.indexOfMax(usize, totals[0..c.ranks]);
        if (totals[anchor] > cols) return false;

        var left = cols;
        var right: usize = 0;
        for (0..c.ranks) |step| {
            const rank = if (step <= anchor) anchor - step else step;
            var remaining = totals[rank];
            var centred = (cols - remaining) / 2;
            var next: usize = 0;
            for (0..c.rankCount(rank)) |slot| {
                const index = c.slotted(rank, slot);
                const entity = &c.entities[index];
                const centre = if (rank == anchor) null else c.neighbourCentre(index, rank > anchor);
                const preferred = if (centre) |x| x -| entity.width / 2 else centred;
                // Leave enough room for every sibling still to come.
                entity.x = std.math.clamp(preferred, next, cols - remaining);
                left = @min(left, entity.x);
                right = @max(right, entity.x + entity.width);
                if (remaining == entity.width) break;
                remaining -= entity.width + gutter;
                centred += entity.width + gutter;
                next = entity.x + entity.width + gutter;
            }
        }

        // Trim the working margins, keeping room for a wide edge label.
        c.width = right - left;
        for (c.edges[0..c.links]) |edge| c.width = @max(c.width, edge.label.width);
        if (c.width > cols) return false;
        const pad = (c.width - (right - left)) / 2;
        for (c.entities[0..c.entity_count]) |*entity| entity.x = entity.x - left + pad;
        return true;
    }

    /// Aim forks and joins at the median attached node. A bypass lane
    /// should not shift the main path sideways to make room for itself.
    fn neighbourCentre(c: *const Chart, index: usize, above: bool) ?usize {
        var centres: [max_edges]usize = undefined;
        var n: usize = 0;
        for ([_]bool{ true, false }) |nodes_only| {
            for (c.segments[0..c.segment_count]) |segment| {
                if ((if (above) segment.to else segment.from) != index) continue;
                const other = c.entities[if (above) segment.from else segment.to];
                if (nodes_only and other.node == null and c.entities[index].node != null) continue;
                centres[n] = c.cross(other);
                n += 1;
            }
            if (n != 0) break;
        }
        if (n == 0) return null;
        std.mem.sort(usize, centres[0..n], {}, std.sort.asc(usize));
        const a = centres[(n - 1) / 2];
        const b = centres[n / 2];
        return a + (b - a) / 2;
    }

    fn rankCount(c: *const Chart, rank: usize) usize {
        var n: usize = 0;
        for (c.entities[0..c.entity_count]) |entity| n += @intFromBool(entity.rank == rank);
        return n;
    }

    fn slotted(c: *const Chart, rank: usize, slot: usize) usize {
        for (c.entities[0..c.entity_count], 0..) |entity, i| {
            if (entity.rank == rank and entity.slot == slot) return i;
        }
        unreachable;
    }

    fn cross(c: *const Chart, entity: Entity) usize {
        return if (c.orientation == .horizontal) entity.y + @intFromBool(c.cards and entity.node != null) else entity.x + entity.width / 2;
    }

    fn mainStart(c: *const Chart, entity: Entity) usize {
        return if (c.orientation == .horizontal) entity.x else entity.y;
    }

    fn mainEnd(c: *const Chart, entity: Entity) usize {
        return if (c.orientation == .horizontal) entity.x + entity.width else entity.y + if (c.cards) @as(usize, 3) else 1;
    }

    /// Size one rank gap and assign its trunks and labels. Forks share an
    /// early trunk, joins a late one; distinct forks and joins get distinct
    /// columns or rows, so crossing wires never look like a shared bus.
    fn layoutGap(c: *Chart, rank: usize, start: usize) usize {
        for (c.segments[0..c.segment_count]) |*segment| {
            if (c.entities[segment.from].rank != rank) continue;
            var outgoing: usize = 0;
            for (c.segments[0..c.segment_count]) |other| {
                outgoing += @intFromBool(other.from == segment.from);
            }
            segment.route = if (c.cross(c.entities[segment.from]) == c.cross(c.entities[segment.to]))
                .straight
            else if (outgoing > 1)
                .source
            else
                .target;
        }

        // A vertical bend can sit directly under a node: its top stroke
        // already connects to the source. Only horizontal wires need a stub.
        const stub: usize = @intFromBool(c.orientation == .horizontal);
        var cursor = c.assignTrunks(rank, .source, start + stub);
        if (c.orientation == .horizontal) {
            var extent: usize = 2;
            for (c.segments[0..c.segment_count]) |segment| {
                if (c.entities[segment.from].rank == rank and segment.first) {
                    extent = @max(extent, c.edges[segment.edge].label.width);
                }
            }
            for (c.segments[0..c.segment_count]) |*segment| {
                if (c.entities[segment.from].rank != rank) continue;
                const width = c.edges[segment.edge].label.width;
                segment.label_main = cursor + (extent -| width) / 2;
                segment.label_cross = c.cross(c.entities[if (segment.route == .source) segment.to else segment.from]);
            }
            cursor += extent + 1;
        } else {
            // Parallel labels can share a row only when their cells do not.
            const Placed = struct { row: usize, from: usize, to: usize };
            var placed: [max_segments]Placed = undefined;
            var placed_count: usize = 0;
            var rows: usize = 0;
            // A card's port is the stem, so labels need no blank wire row
            // above them; a compact node still gets one.
            const label_start = if (c.cards) cursor else @max(start + 1, cursor);
            for (c.segments[0..c.segment_count]) |*segment| {
                const label = c.edges[segment.edge].label;
                if (c.entities[segment.from].rank != rank or !segment.first or label.width == 0) continue;
                const centre = c.cross(c.entities[if (segment.route == .source) segment.to else segment.from]);
                var x = centre -| label.width / 2;
                x = @min(x, c.width - label.width);
                var row: usize = 0;
                outer: while (true) : (row += 1) {
                    for (placed[0..placed_count]) |item| {
                        if (item.row == row and x < item.to + 1 and item.from < x + label.width + 1) continue :outer;
                    }
                    break;
                }
                placed[placed_count] = .{ .row = row, .from = x, .to = x + label.width };
                placed_count += 1;
                rows = @max(rows, row + 1);
                segment.label_main = label_start + row;
                segment.label_cross = x;
            }
            if (rows != 0) cursor = label_start + rows;
        }
        cursor = c.assignTrunks(rank, .target, cursor);
        // Cards carry their own port, so a straight edge is just its
        // arrowhead; compact nodes keep one visible wire row first.
        return if (c.cards) cursor + 1 else @max(start + 1, cursor) + 1;
    }

    fn assignTrunks(c: *Chart, rank: usize, route: @FieldType(Segment, "route"), start: usize) usize {
        var owners: [max_entities]usize = undefined;
        var count: usize = 0;
        for (c.segments[0..c.segment_count]) |*segment| {
            if (c.entities[segment.from].rank != rank or segment.route != route) continue;
            const owner = if (route == .source) segment.from else segment.to;
            const at = for (owners[0..count], 0..) |item, i| {
                if (item == owner) break i;
            } else blk: {
                owners[count] = owner;
                count += 1;
                break :blk count - 1;
            };
            segment.trunk = start + at;
        }
        return start + count + @as(usize, @intFromBool(count != 0 and c.orientation == .horizontal));
    }

    fn drawSegment(c: *Chart, segment: Segment) void {
        const from = c.entities[segment.from];
        const to = c.entities[segment.to];
        const first = if (from.node != null) c.mainEnd(from) else c.mainStart(from);
        const last = if (to.node != null) c.mainStart(to) - 1 else c.mainEnd(to) - 1;
        if (segment.route == .straight) {
            c.lineMain(first, last, c.cross(from));
        } else {
            c.lineMain(first, segment.trunk, c.cross(from));
            c.lineCross(segment.trunk, c.cross(from), c.cross(to));
            c.lineMain(segment.trunk, last, c.cross(to));
        }
        // The node itself is the previous cell, so the stub should read as
        // a through wire rather than a loose endpoint.
        c.mark(first, c.cross(from), if (c.orientation == .horizontal) 8 else 1);
    }

    fn mark(c: *Chart, main: usize, cross_axis: usize, bits: u8) void {
        const x = if (c.orientation == .horizontal) main else cross_axis;
        const y = if (c.orientation == .horizontal) cross_axis else main;
        c.grid.items[y * c.width + x] |= bits;
    }

    fn lineMain(c: *Chart, from: usize, to: usize, cross_axis: usize) void {
        const forward: u8 = if (c.orientation == .horizontal) 2 else 4;
        const backward: u8 = if (c.orientation == .horizontal) 8 else 1;
        var main = from;
        while (main <= to) : (main += 1) {
            var bits: u8 = 0;
            if (main > from) bits |= backward;
            if (main < to) bits |= forward;
            c.mark(main, cross_axis, bits);
        }
    }

    fn lineCross(c: *Chart, main: usize, a: usize, b: usize) void {
        const forward: u8 = if (c.orientation == .horizontal) 4 else 2;
        const backward: u8 = if (c.orientation == .horizontal) 1 else 8;
        var cross_axis = @min(a, b);
        while (cross_axis <= @max(a, b)) : (cross_axis += 1) {
            var bits: u8 = 0;
            if (cross_axis > @min(a, b)) bits |= backward;
            if (cross_axis < @max(a, b)) bits |= forward;
            c.mark(main, cross_axis, bits);
        }
    }

    fn addText(c: *Chart, x: usize, y: usize, bytes: []const u8, width: usize, style: canvas.Style) std.mem.Allocator.Error!bool {
        if (y >= c.height or x + width > c.width) return false;
        for (x..x + width) |cell| if (c.grid.items[y * c.width + cell] & 0x80 != 0) return false;
        for (x..x + width) |cell| c.grid.items[y * c.width + cell] |= 0x80;
        try c.texts.append(c.allocator, .{ .x = x, .y = y, .bytes = bytes, .style = style });
        return true;
    }
};

const Parser = struct {
    rest: []const u8,

    fn take(p: *Parser, token: []const u8) bool {
        p.rest = std.mem.trimStart(u8, p.rest, " \t");
        if (!std.mem.startsWith(u8, p.rest, token)) return false;
        p.rest = p.rest[token.len..];
        return true;
    }

    fn until(p: *Parser, delimiter: []const u8) ?Label {
        const end = std.mem.find(u8, p.rest, delimiter) orelse return null;
        const text = p.rest[0..end];
        p.rest = p.rest[end + delimiter.len ..];
        return Label.init(text);
    }

    fn header(p: *Parser, c: *Chart) bool {
        if (!p.take("flowchart") and !p.take("graph")) return false;
        if (p.rest.len != 0 and p.rest[0] != ' ' and p.rest[0] != '\t' and p.rest[0] != ';') return false;
        p.rest = std.mem.trimStart(u8, p.rest, " \t");
        if (p.rest.len == 0 or p.rest[0] == ';' or std.mem.startsWith(u8, p.rest, "%%")) return true;
        for ([_]struct { []const u8, Orientation }{
            // Reversed directions keep their axis. The arrows still run
            // from a node to the one it feeds, which is the part a reader
            // needs, and the layout turns a chart that doesn't fit anyway.
            .{ "LR", .horizontal },
            .{ "RL", .horizontal },
            .{ "TD", .vertical },
            .{ "TB", .vertical },
            .{ "BT", .vertical },
        }) |direction| {
            if (!p.take(direction[0])) continue;
            if (p.rest.len != 0 and p.rest[0] != ' ' and p.rest[0] != '\t' and p.rest[0] != ';') return false;
            c.requested = direction[1];
            return true;
        }
        return false;
    }

    /// Dressing rather than graph: a subgraph's frame, a class, a style.
    /// The terminal has one wire and one card to draw with, so the line
    /// goes and the nodes it grouped or coloured stay.
    fn directive(p: *Parser) bool {
        const words = [_][]const u8{ "subgraph", "end", "direction", "classDef", "class", "style", "linkStyle", "click", "accTitle", "accDescr" };
        for (words) |word| {
            if (!std.mem.startsWith(u8, p.rest, word)) continue;
            const after = p.rest[word.len..];
            if (after.len != 0 and (std.ascii.isAlphanumeric(after[0]) or after[0] == '_' or after[0] == '-')) continue;
            p.rest = if (std.mem.findScalar(u8, after, ';')) |at| after[at..] else "";
            return true;
        }
        return false;
    }

    fn group(p: *Parser, c: *Chart, out: *[max_nodes]usize) ?usize {
        var n: usize = 0;
        while (true) {
            if (n == max_nodes) return null;
            out[n] = p.node(c) orelse return null;
            n += 1;
            if (!p.take("&")) return n;
        }
    }

    fn statement(p: *Parser, c: *Chart) bool {
        if (p.directive()) return true;
        var from_buf: [max_nodes]usize = undefined;
        var from = p.group(c, &from_buf) orelse return false;
        while (true) {
            var label: Label = .{};
            const present = p.arrow(&label) orelse return false;
            if (!present) return true;
            var to_buf: [max_nodes]usize = undefined;
            const to = p.group(c, &to_buf) orelse return false;
            for (from_buf[0..from]) |a| for (to_buf[0..to]) |b| {
                // A repeated edge would draw its label twice in one place.
                const seen = for (c.edges[0..c.links]) |edge| {
                    if (edge.from == a and edge.to == b) break true;
                } else false;
                if (seen) continue;
                if (c.links == max_edges) return false;
                c.edges[c.links] = .{ .from = a, .to = b, .label = label };
                c.links += 1;
            };
            from_buf = to_buf;
            from = to;
        }
    }

    /// Null means an edge spelling outside the subset; false means no edge.
    /// Plain, dotted and thick edges all draw as the one wire the terminal
    /// has, with or without a head: `-->` `---` `-.->` `-.-` `==>` `===`,
    /// longer runs for a longer edge, and a label in bars or in the middle.
    fn arrow(p: *Parser, label: *Label) ?bool {
        p.rest = std.mem.trimStart(u8, p.rest, " \t");
        // Models write these too, however the prompt spelled the arrow.
        for ([_][]const u8{ "→", "⟶", "➔", "➜", "—>", "–>", "->", "=>" }) |token| {
            if (!p.take(token)) continue;
            if (p.take("|")) label.* = p.until("|") orelse return null;
            return true;
        }
        const opens = [_][]const u8{ "--", "-.", "==" };
        const kind = for (opens, 0..) |open, i| {
            if (std.mem.startsWith(u8, p.rest, open)) break i;
        } else return false;
        var n: usize = 0;
        while (n < p.rest.len and std.mem.findScalar(u8, "-=.", p.rest[n]) != null) n += 1;
        const pointed = n < p.rest.len and p.rest[n] == '>';
        if (pointed or n >= 3) {
            p.rest = p.rest[n + @intFromBool(pointed) ..];
            if (p.take("|")) label.* = p.until("|") orelse return null;
            return true;
        }
        // Two characters open a label, and the matching edge closes it.
        p.rest = p.rest[n..];
        const closes = [_][2][]const u8{ .{ "-->", "---" }, .{ ".->", ".-" }, .{ "==>", "===" } };
        var at: ?usize = null;
        var len: usize = 0;
        for (closes[kind]) |close| if (std.mem.find(u8, p.rest, close)) |found| {
            if (at == null or found < at.? or (found == at.? and close.len > len)) {
                at = found;
                len = close.len;
            }
        };
        const end = at orelse return null;
        label.* = Label.init(p.rest[0..end]) orelse return null;
        p.rest = p.rest[end + len ..];
        while (p.rest.len != 0 and std.mem.findScalar(u8, "-=.>", p.rest[0]) != null) p.rest = p.rest[1..];
        return true;
    }

    fn node(p: *Parser, c: *Chart) ?usize {
        p.rest = std.mem.trimStart(u8, p.rest, " \t");
        var n: usize = 0;
        while (n < p.rest.len) : (n += 1) {
            const ch = p.rest[n];
            if (std.ascii.isAlphanumeric(ch) or ch == '_') continue;
            if (ch == '-' and n != 0 and !std.mem.startsWith(u8, p.rest[n..], "--") and !std.mem.startsWith(u8, p.rest[n..], "->")) continue;
            break;
        }
        if (n == 0) return null;
        const id = p.rest[0..n];
        for ([_][]const u8{ "class", "classDef", "click", "direction", "end", "linkStyle", "style", "subgraph" }) |word| {
            if (std.mem.eql(u8, id, word)) return null;
        }
        p.rest = p.rest[n..];
        const index = for (c.nodes[0..c.count], 0..) |item, i| {
            if (std.mem.eql(u8, item.id, id)) break i;
        } else blk: {
            if (c.count == max_nodes) return null;
            const i = c.count;
            c.nodes[i] = .{ .id = id, .label = .{ .text = id, .width = id.len } };
            c.count += 1;
            break :blk i;
        };
        const shapes = [_][2][]const u8{
            .{ "[[", "]]" }, .{ "((", "))" }, .{ "{{", "}}" },
            .{ "[(", ")]" }, .{ "([", "])" }, .{ "[", "]" },
            .{ "(", ")" },   .{ "{", "}" },   .{ ">", "]" },
        };
        for (shapes) |shape| {
            if (!p.take(shape[0])) continue;
            const item = &c.nodes[index];
            item.open = shape[0];
            item.close = shape[1];
            if (p.take("\"")) {
                item.label = p.until("\"") orelse return null;
                if (!p.take(shape[1])) return null;
            } else item.label = p.until(shape[1]) orelse return null;
            break;
        }
        // A class names a style the terminal can't spend.
        if (p.take(":::")) {
            var m: usize = 0;
            while (m < p.rest.len and (std.ascii.isAlphanumeric(p.rest[m]) or p.rest[m] == '_' or p.rest[m] == '-')) m += 1;
            if (m == 0) return null;
            p.rest = p.rest[m..];
        }
        return index;
    }
};

/// Word-wrapped label lines, breaking a word by cells only when it can't
/// fit whole. Null when a label needs more lines than a chart can carry.
fn wrapLabel(text: []const u8, width: usize, out: *[64][]const u8) ?usize {
    var rest = std.mem.trim(u8, text, " \t");
    var n: usize = 0;
    while (rest.len != 0) {
        if (n == out.len) return null;
        if (terminal.textWidth(rest) <= width) {
            out[n] = rest;
            return n + 1;
        }
        var at: usize = 0;
        for (rest, 0..) |ch, i| {
            if ((ch == ' ' or ch == '\t') and i != 0 and terminal.textWidth(rest[0..i]) <= width) at = i;
        }
        if (at == 0) {
            var i: usize = 0;
            var used: usize = 0;
            while (terminal.nextVisible(rest, &i)) |g| {
                if (at != 0 and used + g.width > width) break;
                used += g.width;
                at = g.start + g.len;
            }
            if (at == 0) return null;
        }
        out[n] = std.mem.trimEnd(u8, rest[0..at], " \t");
        n += 1;
        rest = std.mem.trimStart(u8, rest[at..], " \t");
    }
    return n;
}

fn rendered(source: []const u8, cols: usize) !?[]u8 {
    var chart = Chart.init(std.testing.allocator);
    defer chart.deinit();
    if (try chart.render(source, cols) == null) return null;
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    errdefer out.deinit();
    try chart.writeText(&out.writer);
    return try out.toOwnedSlice();
}

test "Mermaid forks and joins share their endpoint nodes" {
    const source =
        \\flowchart LR
        \\  driver -->|input| oracle[oracle (real Minestom, JVM)] -->|answer| compare
        \\  driver -->|input| subject[subject (the Zig port)] -->|answer| compare
    ;
    const wide = (try rendered(source, 100)).?;
    defer std.testing.allocator.free(wide);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, wide, "│ driver ├"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, wide, "compare │"));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, wide, "input"));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, wide, "answer"));
    try std.testing.expect(std.mem.find(u8, wide, "▶┤ compare │") != null);
    try std.testing.expect(std.mem.find(u8, wide, "╭─input─▶") != null);

    // The same chart turns downward before it ever clips a connector.
    const narrow = (try rendered(source, 60)).?;
    defer std.testing.allocator.free(narrow);
    try std.testing.expect(std.mem.find(u8, narrow, "▼") != null);
    // Narrower still, it stacks rather than turning into source.
    const stacked = (try rendered(source, 30)).?;
    defer std.testing.allocator.free(stacked);
    try std.testing.expect(std.mem.find(u8, stacked, "● driver") != null);
    try std.testing.expect(std.mem.find(u8, stacked, "○ compare ↑") != null);
}

test "Mermaid draws the spelling models actually write" {
    // An architecture chart as a model writes one unprompted: a subgraph,
    // a <br/> label, a class, and dotted and thick edges. None of that
    // changes the graph, so none of it costs the reader the drawing.
    const chart = (try rendered(
        \\flowchart TD
        \\  script[model script] -->|argv in, text out| cli[browser.zig CLI]
        \\  cli -->|socket| host[native host]
        \\  subgraph ext[extension]
        \\    direction TD
        \\    host --> bg[background.js] --> state[tab state<br/>frame merge]
        \\    state -.-> tree[tree.js]:::new
        \\    page[page.js] ==>|nodes as JSON| tree
        \\  end
        \\  classDef new fill:#222,stroke:#888
        \\  class tree new
        \\  style tree stroke-width:2px
        \\  linkStyle 0 stroke:#888
    , 100)).?;
    defer std.testing.allocator.free(chart);
    for ([_][]const u8{ "model script", "tab state frame merge", "tree.js", "nodes as JSON" }) |wanted| {
        try std.testing.expect(std.mem.find(u8, chart, wanted) != null);
    }
    try std.testing.expect(std.mem.find(u8, chart, "subgraph") == null);

    for ([_][]const u8{
        "flowchart RL\n A --- B ==> C",
        "flowchart BT\n A -. dotted .-> B\n B == thick ==> C",
        "flowchart TD\n A -- plain --- B --> C",
        "graph TD\n A & B --> C\n C --> D & E",
        "flowchart LR; subgraph x; A --> B; end",
        "---\ntitle: Browser driving\n---\nflowchart LR\n A -->|x| B\n A -->|x| B",
    }) |source| {
        const drawn = (try rendered(source, 80)) orelse return error.NotDrawn;
        std.testing.allocator.free(drawn);
    }
}

test "Mermaid keeps unsupported and cyclic charts as source" {
    for ([_][]const u8{
        "flowchart LR\n A --> B\n B --> A",
        "sequenceDiagram\n A->>B: hi",
        "flowchart LR\n A <--> B",
        "flowchart LR\n A -->",
    }) |source| try std.testing.expect(try rendered(source, 80) == null);

    const chart = (try rendered("graph TD; A{\"ready?\"} -- yes --> B[ship it] %% note", 40)).?;
    defer std.testing.allocator.free(chart);
    try std.testing.expect(std.mem.find(u8, chart, "< ready? >") != null);
    try std.testing.expect(std.mem.find(u8, chart, "yes") != null);
}

test "Mermaid routes an edge around the rank it skips" {
    const chart = (try rendered("flowchart LR\n A[start] --> C[done]\n A --> B[middle] --> C", 60)).?;
    defer std.testing.allocator.free(chart);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, chart, "done │"));
    try std.testing.expect(std.mem.find(u8, chart, "middle ├") != null);

    // A bypass sorted above every card owns the first row itself; trimming
    // its reserved card slot must not shift it past the top of the grid.
    const top = (try rendered("flowchart LR\n A --> C\n D --> B --> C\n D --> E --> C", 70)).?;
    defer std.testing.allocator.free(top);
    try std.testing.expectEqual(@as(usize, 9), std.mem.count(u8, top, "\n"));
    try std.testing.expect(std.mem.startsWith(u8, top, "           ╭───────────╮\n"));
}

test "Mermaid keeps vertical branches compact and aligned" {
    const source =
        \\flowchart TD
        \\ main[main.zig] --> interactive[interactive.zig] --> agent[agent.zig loop]
        \\ main --> agent
        \\ agent --> provider[provider.zig] --> apis[Model APIs]
        \\ agent --> script[script.zig] --> tools[tools.zig]
        \\ agent --> output[output.zig] --> library[tui library]
    ;
    const chart = (try rendered(source, 80)).?;
    defer std.testing.allocator.free(chart);
    try std.testing.expectEqual(@as(usize, 21), std.mem.count(u8, chart, "\n"));
    try std.testing.expect(std.mem.find(u8, chart,
        \\                ╭────────┴───────╮
        \\                │ agent.zig loop │
        \\                ╰────────┬───────╯
        \\        ╭────────────────┼───────────────╮
        \\        ▼                ▼               ▼
        \\╭───────┴──────╮  ╭──────┴─────╮  ╭──────┴─────╮
        \\│ provider.zig │  │ script.zig │  │ output.zig │
        \\╰───────┬──────╯  ╰──────┬─────╯  ╰──────┬─────╯
        \\        ▼                ▼               ▼
        \\ ╭──────┴─────╮    ╭─────┴─────╮  ╭──────┴──────╮
        \\ │ Model APIs │    │ tools.zig │  │ tui library │
        \\ ╰────────────╯    ╰───────────╯  ╰─────────────╯
    ) != null);

    // Cards give way to compact nodes, and then to a stack. Width never
    // turns the chart back into source.
    const tight = (try rendered(source, 42)).?;
    defer std.testing.allocator.free(tight);
    try std.testing.expect(std.mem.find(u8, tight, "[provider.zig]") != null);
    const stacked = (try rendered(source, 41)).?;
    defer std.testing.allocator.free(stacked);
    try std.testing.expect(std.mem.find(u8, stacked, "● main.zig") != null);
    try std.testing.expect(std.mem.find(u8, stacked, "○ agent.zig loop ↑") != null);
}

test "a chart too wide for the pane stacks instead of staying source" {
    // The chart from the transcript that prompted this: the model wrote
    // Unicode arrows, and its labels and three frames need about ninety
    // columns as cards. The pane it landed in had roughly fifty.
    const chart = (try rendered(
        \\flowchart TD
        \\  S[model script: m.browser click 'Sign in'] →|argv| C[cinnamon CLI: browser.zig]
        \\  C →|Unix socket: args array| H[cinnamon host: browser.zig]
        \\  H →|native messaging: id + args| B[extension: background.js + tree.js]
        \\  B →|CDP via chrome.debugger| T[tab]
        \\  T →|evaluate page.js| M[main frame: page.js]
        \\  T →|evaluate page.js| F[same-process iframe: page.js]
        \\  T →|child session, evaluate page.js| X[cross-site iframe: page.js]
    , 50)).?;
    defer std.testing.allocator.free(chart);
    try std.testing.expect(std.mem.find(u8, chart, "flowchart") == null);
    try std.testing.expect(std.mem.find(u8, chart, "● tab") != null);
    try std.testing.expect(std.mem.find(u8, chart, "├─ evaluate page.js") != null);
    try std.testing.expect(std.mem.find(u8, chart, "╰─ child session, evaluate page.js") != null);
    try std.testing.expect(std.mem.find(u8, chart, "cross-site iframe: page.js") != null);
    var lines = std.mem.splitScalar(u8, chart, '\n');
    while (lines.next()) |line| try std.testing.expect(terminal.textWidth(line) <= 50);

    // The other arrow spellings a model reaches for, and a join, which a
    // stack must not present as two different nodes.
    const joined = (try rendered("flowchart TD\n A ->|input| B[the oracle, running the real thing]\n A =>|input| C[the subject, which is our port]\n B ⟶|answer| D[compare]\n C →|answer| D", 40)).?;
    defer std.testing.allocator.free(joined);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, joined, "● compare"));
    try std.testing.expect(std.mem.find(u8, joined, "compare ↑") != null);
}
