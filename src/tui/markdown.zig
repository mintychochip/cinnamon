//! Line-oriented Markdown for both complete documents and live streams.
const std = @import("std");

const canvas = @import("canvas.zig");
const webUrl = canvas.webUrl;
const colors = @import("colors.zig");
const reply_accent: canvas.Color = colors.accent;
const highlight = @import("highlight.zig");
const language_icons = @import("language_icons.zig");
const mermaid = @import("mermaid.zig");
pub const panels = @import("panels.zig");
const picture = @import("picture.zig");
const plot = @import("plot.zig");
const Svg = @import("svg.zig").Svg;
const table = @import("table.zig");
const terminal = @import("terminal.zig");
const widgets = @import("widgets.zig");

const dim_style: canvas.Style = .{ .dim = true };
/// Reusable parser and layout buffers. A block borrows its input and the
/// renderer until the next call. Draw it before advancing the stream.
pub const Markdown = struct {
    allocator: std.mem.Allocator,
    spans: std.ArrayList(widgets.Span) = .empty,
    scratch: std.ArrayList(u8) = .empty,
    parse_len: usize = 0,
    first: bool = true,
    blank_pending: bool = false,
    after_heading: bool = false,
    timeline: bool = false,
    fence: ?Fence = null,
    code_prev: bool = false,
    /// A table still taking rows, held in `source` until a line ends it.
    held: ?Held = null,
    grid: table.Grid = .{},
    /// How a comparison table shows the notes after its marks. Only a caller
    /// that can open them again should fold them.
    notes: Notes = .in_place,
    note_hover: bool = false,
    /// Notes in the grid's comparison columns.
    note_count: usize = 0,
    /// Cell text with its escaped pipes undone, which the grid's spans borrow.
    cell_text: std.ArrayList(u8) = .empty,
    /// Whether `<br>` breaks the line, as it does in a table cell.
    breaks: bool = false,
    list_cont: ?usize = null,
    source: std.ArrayList(u8) = .empty,
    image: Svg,
    chart: mermaid.Chart,
    bar_chart: plot.BarChart = .{},
    panel_layout: panels.Layout = .{},
    panel_controls: bool = false,
    /// Maximum height of a fenced SVG diagram; zero keeps SVG as code.
    svg_rows: usize = 20,
    /// Where image files come from, and the pictures already decoded.
    /// Null keeps `![alt](path)` a readable link, which is also what
    /// a missing or unreadable file falls back to.
    pictures: ?*picture.Pictures = null,
    /// Maximum height of an image file, caption aside.
    image_rows: usize = 24,

    pub fn init(allocator: std.mem.Allocator) Markdown {
        return .{ .allocator = allocator, .image = Svg.init(allocator), .chart = mermaid.Chart.init(allocator) };
    }

    pub fn deinit(o: *Markdown) void {
        o.spans.deinit(o.allocator);
        o.scratch.deinit(o.allocator);
        o.source.deinit(o.allocator);
        o.image.deinit();
        o.chart.deinit();
        o.grid.deinit(o.allocator);
        o.cell_text.deinit(o.allocator);
    }

    pub fn reset(o: *Markdown) void {
        o.first = true;
        o.timeline = false;
        o.blank_pending = false;
        o.after_heading = false;
        o.fence = null;
        o.code_prev = false;
        o.held = null;
        o.list_cont = null;
        o.source.clearRetainingCapacity();
    }

    /// Start a new document, returning the number of rows used in this view.
    pub fn draw(o: *Markdown, view: canvas.View, text: []const u8) !usize {
        return o.layout(view.cols, view, text);
    }

    pub fn measure(o: *Markdown, cols: usize, text: []const u8) !usize {
        return o.layout(cols, null, text);
    }

    fn layout(o: *Markdown, cols: usize, target: ?canvas.View, text: []const u8) !usize {
        o.reset();
        if (cols == 0) return 0;
        const limit = if (target) |v| v.rows else std.math.maxInt(usize);
        var y: usize = 0;
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (y < limit) {
            const raw = lines.next();
            if (raw) |s| if (try o.before(cols, s, false)) |b| {
                y = try place(b, cols, target, y, limit);
                if (y >= limit) break;
            };
            const block = if (raw) |s| try o.push(cols, s, false) else try o.finish(cols);
            if (block) |b| y = try place(b, cols, target, y, limit);
            if (raw == null) break;
        }
        return y;
    }

    fn place(b: Block, cols: usize, target: ?canvas.View, top: usize, limit: usize) !usize {
        const y = top + @intFromBool(b.blank_before);
        if (target) |v| try b.draw(v.sub(0, y, cols, b.rows));
        return y + @min(b.rows, limit -| y);
    }

    /// The finished table when this line isn't one of its rows. Ask before
    /// every `push`, and draw the answer first: the line may be a block too.
    pub fn before(o: *Markdown, cols: usize, raw: []const u8, provisional: bool) !?Block {
        const held = o.held orelse return null;
        if (cols == 0) return null;
        const fits = o.source.items.len + raw.len < table.max_bytes;
        if (fits and held.continues(raw, provisional)) return null;
        return o.finishTable(cols);
    }

    fn finishTable(o: *Markdown, cols: usize) !?Block {
        const held = o.held.?;
        o.held = null;
        var block = try o.tableBlock(cols, o.source.items, held.x, held.bars) orelse return null;
        block.blank_before = o.blank_pending;
        if (o.timeline) block.timeline = .body;
        o.blank_pending = false;
        o.first = false;
        o.after_heading = false;
        return block;
    }

    /// One source line, without LF. A provisional line previews formatting
    /// but never advances state. Diagram fences wait for their last line,
    /// and so do tables, though a provisional line previews all of one;
    /// an empty line previews the rows so far.
    pub fn push(o: *Markdown, cols: usize, raw: []const u8, provisional: bool) !?Block {
        if (cols == 0) return null;
        if (o.held) |held| {
            const kept = o.source.items.len;
            const row = std.mem.trim(u8, raw, " \t\r");
            if (row.len > 0) {
                try o.source.appendSlice(o.allocator, row);
                try o.source.append(o.allocator, '\n');
            }
            if (!provisional) return null;
            defer o.source.items.len = kept;
            var block = try o.tableBlock(cols, o.source.items, held.x, held.bars) orelse return null;
            block.blank_before = o.blank_pending;
            if (o.timeline) block.timeline = .body;
            return block;
        }
        var parsed = try o.parseLine(cols, raw, provisional);
        if (parsed.plan) |*p| {
            p.spans = o.spans.items;
            p.section = parsed.heading and !o.first and !o.after_heading and o.fence == null;
            p.blank_before = o.blank_pending or p.section;
            if (p.timeline == .node) {
                if (!o.timeline) p.timeline = .start;
            } else if (o.timeline and !parsed.heading and !p.rule) p.timeline = .body;
            if (!provisional) o.timeline = p.timeline != .none;
        }
        if (!provisional) {
            if (parsed.plan != null) {
                o.first = false;
                o.blank_pending = false;
            }
            if (parsed.blank and !o.first and !o.after_heading) o.blank_pending = true;
            if (parsed.plan != null) o.after_heading = parsed.heading;
            o.fence = parsed.fence;
            o.code_prev = parsed.code_prev;
            o.held = parsed.held;
            o.list_cont = parsed.list_cont;
        }
        return parsed.plan;
    }

    /// Flush a table, or an unfinished diagram as literal source, at the
    /// end of input.
    pub fn finish(o: *Markdown, cols: usize) !?Block {
        if (o.held != null and cols > 0) return o.finishTable(cols);
        if (o.fence == null or o.fence.?.diagram == null or cols == 0) return null;
        const kind = o.fence.?.diagram.?;
        o.fence = null;
        o.spans.clearRetainingCapacity();
        try o.diagramCode(kind);
        var block = o.finishPlan(cols, code_plan) orelse return null;
        block.spans = o.spans.items;
        block.blank_before = o.blank_pending;
        if (o.timeline) block.timeline = .body;
        o.blank_pending = false;
        o.first = false;
        return block;
    }

    fn diagramCode(o: *Markdown, kind: Diagram) !void {
        try o.addSpan(switch (kind) {
            .svg => "svg\n",
            .mermaid => "mermaid\n",
            .mmd => "mmd\n",
            .chart => "chart\n",
            .panels => "panels\n",
        }, dim_style);
        try o.addSpan(o.source.items, .{});
    }

    /// An out-of-band Mermaid chart, such as execute's `mmd` detail. The
    /// returned block borrows `source`, so draw it before that dies.
    pub fn mermaidBlock(o: *Markdown, cols: usize, source: []const u8) !?Block {
        if (cols == 0 or std.mem.trim(u8, source, " \t\r\n").len == 0) return null;
        o.spans.clearRetainingCapacity();
        if (source.len <= mermaid.max_bytes) {
            if (try o.chart.render(source, cols)) |rows| {
                return .{ .x = 0, .rows = rows, .chart = &o.chart };
            }
        }
        // Unsupported, cyclic or oversized: the source is still more
        // useful than a drawing that means something different.
        try o.addSpan("mmd\n", dim_style);
        try o.addSpan(source[0..@min(source.len, mermaid.max_bytes)], .{});
        if (source.len > mermaid.max_bytes) try o.addSpan("\n…", dim_style);
        var block = o.finishPlan(cols, code_plan) orelse return null;
        block.spans = o.spans.items;
        return block;
    }

    pub fn panelBlock(o: *Markdown, cols: usize, source: []const u8, selection: ?panels.Selection) !?Block {
        if (cols == 0) return null;
        o.panel_layout = panels.Layout.render(source, cols, selection) orelse .{};
        if (o.panel_layout.rows != 0) return .{ .x = 0, .rows = o.panel_layout.rows, .panels_layout = &o.panel_layout };
        // Retain the fence kind for replay: a wider pane may fit the chart.
        o.spans.clearRetainingCapacity();
        try o.addSpan("panels\n", dim_style);
        try o.addSpan(source, .{});
        var block = o.finishPlan(cols, code_plan) orelse return null;
        block.spans = o.spans.items;
        block.panels_layout = &o.panel_layout;
        return block;
    }

    /// A bar chart redrawn from its source, which the block borrows. A
    /// width it no longer fits shows the source.
    pub fn barBlock(o: *Markdown, cols: usize, source: []const u8) !?Block {
        if (cols == 0) return null;
        if (o.bar_chart.render(source, cols)) |rows| return .{ .x = 0, .rows = rows, .bar_chart = &o.bar_chart };
        o.spans.clearRetainingCapacity();
        try o.addSpan("chart\n", dim_style);
        try o.addSpan(source, .{});
        var block = o.finishPlan(cols, code_plan) orelse return null;
        block.spans = o.spans.items;
        return block;
    }

    /// Ambiguous rows or a pane too narrow show the original source.
    pub fn tableBlock(o: *Markdown, cols: usize, source: []const u8, x: usize, bars: [2]?Bar) !?Block {
        if (cols == 0) return null;
        var block: Block = .{ .x = @min(x, cols - 1), .bars = bars, .wrap = .cells };
        if (try o.fillGrid(source)) if (o.grid.layout(o.spans.items, cols - block.x)) |rows| {
            block.rows = rows;
            block.table = &o.grid;
            if (o.notes != .in_place and o.note_count > 0) {
                block.rows += 1;
                block.notes = .{ .count = o.note_count, .open = o.notes == .open, .hover = o.note_hover };
            }
            return block;
        };
        o.spans.clearRetainingCapacity();
        try o.addSpan(std.mem.trimEnd(u8, source, "\n"), .{});
        block = o.finishPlan(cols, block) orelse return null;
        block.spans = o.spans.items;
        return block;
    }

    /// Parse every cell's inline Markdown into the grid.
    fn fillGrid(o: *Markdown, source: []const u8) !bool {
        var lines = std.mem.tokenizeScalar(u8, source, '\n');
        const header = lines.next() orelse return false;
        if (tableSeparator(header)) return false;
        const count = columnCount(header);
        if (count > table.max_columns) return false;
        const second = lines.peek() orelse return false;
        const separator = if (tableSeparator(second)) lines.next().? else inferred: {
            // Without a rule, require a bordered header and at least two
            // matching data rows. Leave the first data row in the iterator.
            if (count < 2 or !bordered(header)) return false;
            var check = lines;
            var rows: usize = 0;
            while (check.next()) |line| {
                if (!bordered(line) or tableSeparator(line) or columnCount(line) != count) return false;
                rows += 1;
            }
            if (rows < 2) return false;
            break :inferred "";
        };
        var cells: table.Cells = undefined;

        o.spans.clearRetainingCapacity();
        o.scratch.clearRetainingCapacity();
        o.cell_text.clearRetainingCapacity();
        // Spans borrow both buffers, so neither may move while filling.
        o.parse_len = source.len;
        try o.cell_text.ensureTotalCapacity(o.allocator, source.len);
        o.breaks = true;
        defer o.breaks = false;
        o.grid.reset(count);
        var numeric: [table.max_columns]?bool = @splat(null);
        var marked: [table.max_columns]?bool = @splat(null);
        var noted: [table.max_columns]usize = @splat(0);
        const body = lines;
        while (lines.next()) |line| {
            cells = .init(line, count);
            for (numeric[0..count], marked[0..count], noted[0..count]) |*number, *mark, *notes| {
                const cell = cells.next() orelse break;
                if (table.isBlank(cell)) continue;
                number.* = (number.* orelse true) and table.isNumber(cell);
                const badge = table.badge(cell);
                mark.* = (mark.* orelse true) and badge != null;
                if (badge) |b| notes.* += @intFromBool(std.mem.trim(u8, b.rest, " \t").len > 0);
            }
        }
        // Two columns of marks beside the field make a comparison. A lone
        // status column keeps its notes, which are often the whole point.
        marked[0] = null;
        var compared: usize = 0;
        for (marked[0..count]) |mark| compared += @intFromBool(mark orelse false);
        o.note_count = 0;
        if (compared >= 2) for (marked[0..count], noted[0..count]) |mark, notes| {
            if (mark orelse false) o.note_count += notes;
        };
        const folded = o.notes == .folded and o.note_count > 0;

        try o.addRow(header, true, null);
        lines = body;
        while (lines.next()) |line| try o.addRow(line, false, if (folded) &marked else null);
        cells = .init(separator, count);
        for (o.grid.columns[0..count], numeric[0..count], marked[0..count]) |*column, number, mark| {
            const asked = table.alignmentOf(cells.next() orelse "");
            column.alignment = asked orelse if (number orelse false) .end else if (mark orelse false) .center else .start;
        }
        return true;
    }

    /// Columns set in `folded` show their marks without the notes.
    fn addRow(o: *Markdown, line: []const u8, header: bool, folded: ?*const [table.max_columns]?bool) !void {
        var cells = table.Cells.init(line, o.grid.count);
        for (0..o.grid.count) |c_index| {
            const start = o.spans.items.len;
            var cell = cells.next() orelse "";
            var style: InlineStyle = .{ .style = .{ .bold = header } };
            if (!header) if (table.badge(cell)) |badge| {
                try o.addSpan(badge.text, badge.style);
                const hide = if (folded) |columns| columns[c_index] orelse false else false;
                cell = if (hide) "" else badge.rest;
                style = .{};
            };
            // `\|` is the table's own escape, undone before inline parsing
            // so that it also works in code.
            const from = o.cell_text.items.len;
            for (cell, 0..) |c, i| {
                if (c == '\\' and i + 1 < cell.len and cell[i + 1] == '|') continue;
                o.cell_text.appendAssumeCapacity(c);
            }
            try o.parseInline(o.cell_text.items[from..], style, false, 0);
            try o.grid.add(o.allocator, start, o.spans.items.len);
        }
    }

    /// The picture a Markdown image names, or null where there isn't
    /// a readable one and the line should stay text.
    fn fileBlock(o: *Markdown, cols: usize, link: Link) !?Block {
        const loaded = (try o.pictures.?.file(link.url)) orelse return null;
        switch (loaded) {
            .picture => |shown| {
                var block = pictureBlock(cols, shown, o.image_rows, link.text);
                if (shown.is_cad) block.model_path = link.url;
                return block;
            },
            .svg => |source| {
                defer o.pictures.?.gpa.free(source);
                const rows = o.image.render(source, .{ .cols = cols, .rows = o.image_rows }) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return null,
                };
                if (rows == 0) return null;
                // The source stays where a fence's would, so a caller
                // keeping blocks for a resize can render it again at
                // the new width without reading the file again.
                o.source.clearRetainingCapacity();
                try o.source.appendSlice(o.allocator, source);
                return .{
                    .x = 0,
                    .rows = rows + @intFromBool(link.text.len > 0),
                    .image = &o.image,
                    .caption = link.text,
                    .max_rows = o.image_rows,
                };
            },
        }
    }

    fn diagram(o: *Markdown, cols: usize, line: []const u8, fence: Fence) !Parsed {
        const kind = fence.diagram.?;
        if (closesFence(line, fence)) {
            if (kind == .panels) return .{ .plan = try o.panelBlock(cols, o.source.items, if (o.panel_controls) .{} else null) };
            if (kind == .chart) return .{ .plan = try o.barBlock(cols, o.source.items) };
            if (kind != .svg) {
                if (try o.chart.render(o.source.items, cols)) |rows| {
                    return .{ .plan = .{ .x = 0, .rows = rows, .chart = &o.chart } };
                }
                try o.diagramCode(kind);
                return .{ .plan = o.finishPlan(cols, code_plan) };
            }
            // Real pixels where the terminal has them and the diagram
            // has no text to lose; labelled diagrams stay in cells.
            if (o.pictures) |store| if (try store.svg(o.source.items)) |shown|
                return .{ .plan = pictureBlock(cols, shown, o.svg_rows, "") };
            const rows = o.image.render(o.source.items, .{ .cols = cols, .rows = o.svg_rows }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidSvg, error.UnsupportedSvg, error.SvgTooLarge => {
                    try o.diagramCode(kind);
                    return .{ .plan = o.finishPlan(cols, code_plan) };
                },
            };
            return .{ .plan = .{ .x = 0, .rows = rows, .image = &o.image, .max_rows = o.svg_rows } };
        }
        const body = stripIndent(line, fence.indent);
        // Bound buffering even when a stream never closes the fence. Switch
        // to ordinary code for the remaining lines, without losing this one.
        const limit: usize = switch (kind) {
            .svg => Svg.max_bytes,
            .mermaid, .mmd => mermaid.max_bytes,
            .chart, .panels => plot.max_bytes,
        };
        if (o.source.items.len + body.len + 1 > limit) {
            try o.diagramCode(kind);
            try o.addSpan(body, .{});
            var code = fence;
            code.diagram = null;
            return .{ .plan = o.finishPlan(cols, code_plan), .fence = code, .code_prev = true };
        }
        try o.source.appendSlice(o.allocator, body);
        try o.source.append(o.allocator, '\n');
        return .{ .fence = fence };
    }

    /// The row that names a fence's language: its icon where the terminal
    /// draws pictures, its name otherwise. A live partial stays text, so
    /// `cpp` doesn't pass through the icon for `c` on its way in.
    fn fenceLabel(o: *Markdown, cols: usize, info: []const u8, given: Block, provisional: bool) !?Block {
        if (!provisional and cols >= given.x + 4) if (o.pictures) |store| if (language_icons.find(info)) |found| {
            if (try store.icon(found.source)) |shown| {
                try o.addSpan("   ", .{});
                if (found.detailed) try o.addSpan(info, dim_style);
                var plan = o.finishPlan(cols, given) orelse given;
                plan.rows = @max(1, plan.rows);
                plan.icon = shown;
                return plan;
            }
        };
        try o.addSpan(info, dim_style);
        return o.finishPlan(cols, given);
    }

    fn finishPlan(o: *Markdown, cols: usize, given: Block) ?Block {
        var plan = given;
        plan.x = @min(plan.x, cols -| 1);
        if (plan.rule) {
            plan.rows = 1;
            return plan;
        }
        // Spaces and hostile bytes alone say nothing worth a row.
        const visible = blk: {
            for (o.spans.items) |span| {
                for (span.text) |c| if (c > ' ' and c != 0x7f) break :blk true;
            }
            break :blk false;
        };
        if (!visible) return null;
        plan.rows = widgets.measureSpans(cols - plan.x, o.spans.items, .{ .wrap = plan.wrap, .hanging = plan.hanging });
        return if (plan.rows == 0) null else plan;
    }

    /// Classify one source line into spans and a plan, without touching
    /// block state: the live partial reruns this on every chunk, and
    /// only committing applies the transitions in the result.
    fn parseLine(o: *Markdown, cols: usize, raw: []const u8, provisional: bool) std.mem.Allocator.Error!Parsed {
        o.spans.clearRetainingCapacity();
        o.scratch.clearRetainingCapacity();
        const line = std.mem.trimEnd(u8, raw, "\r");
        o.parse_len = line.len;
        var parsed: Parsed = .{ .fence = o.fence };
        if (o.fence) |fence| if (fence.diagram != null) {
            if (provisional) return parsed;
            return o.diagram(cols, line, fence);
        };
        if (std.mem.trim(u8, line, " \t\r").len == 0) {
            parsed.blank = true;
            parsed.code_prev = o.code_prev;
            parsed.list_cont = o.list_cont;
            return parsed;
        }
        if (o.fence) |fence| {
            if (fence.nested == null and closesFence(line, fence)) {
                parsed.fence = null;
                return parsed;
            }
            if (fence.document) {
                try o.document(cols, stripIndent(line, fence.indent), provisional, &parsed);
                return parsed;
            }
            parsed.fence.?.state = try o.addCode(stripIndent(line, fence.indent), fence.lang, fence.state);
            parsed.plan = o.finishPlan(cols, code_plan);
            parsed.code_prev = true;
            return parsed;
        }
        var rest = line;
        var depth: usize = 0;
        var bars: [2]?Bar = .{ null, null };
        while (depth < 2) {
            rest = stripQuote(rest) orelse break;
            // The bar this level adds sits where its content would have.
            bars[depth] = .{ .x = depth * 2, .style = dim_style };
            depth += 1;
        }
        if (depth > 0) {
            if (std.mem.trim(u8, rest, " \t\r").len == 0) return parsed;
            try o.classify(cols, rest, provisional, .{ .base_x = depth * 2, .bars = bars, .quoted = true }, &parsed);
            parsed.list_cont = null;
            parsed.code_prev = false;
            parsed.heading = false;
            return parsed;
        }
        try o.classify(cols, line, provisional, .{ .base_x = 0, .bars = bars, .quoted = false }, &parsed);
        return parsed;
    }

    /// A line of a Markdown fence, rendered behind the fence's bar. Models
    /// often nest ```java inside ```md without a longer outer fence, so a
    /// named fence opens a nested one and the next bare fence closes that.
    /// Nested diagrams stay as code.
    fn document(o: *Markdown, cols: usize, line: []const u8, provisional: bool, parsed: *Parsed) std.mem.Allocator.Error!void {
        const outer = &parsed.fence.?;
        const bar = code_plan.bars[0];
        const nested_plan: Block = .{ .x = 4, .wrap = .cells, .bars = .{ bar, .{ .x = 2, .style = dim_style } } };
        if (outer.nested) |*nested| {
            if (closesFence(line, .{ .marker = nested.marker, .len = nested.len, .indent = nested.indent })) {
                outer.nested = null;
                return;
            }
            nested.state = try o.addCode(stripIndent(line, nested.indent), nested.lang, nested.state);
            parsed.plan = o.finishPlan(cols, nested_plan);
            parsed.code_prev = true;
            return;
        }
        const ind = indentOf(line);
        if (ind.cols <= 3) if (opensFence(line[ind.bytes..])) |open| {
            outer.nested = .{ .marker = open.marker, .len = open.len, .indent = ind.cols, .lang = .fromName(open.info) };
            parsed.plan = try o.fenceLabel(cols, open.info, nested_plan, provisional);
            parsed.code_prev = true;
            return;
        };
        if (stripQuote(line)) |rest| {
            if (std.mem.trim(u8, rest, " \t").len == 0) return;
            // A fence inside the quote has no state to live in, and
            // `quoted` keeps classify from opening one.
            try o.classify(cols, rest, provisional, .{ .base_x = 4, .bars = nested_plan.bars, .quoted = true }, parsed);
            parsed.list_cont = null;
            parsed.heading = false;
            return;
        }
        try o.classify(cols, line, provisional, .{ .base_x = 2, .bars = .{ bar, null }, .quoted = false }, parsed);
    }

    fn classify(o: *Markdown, cols: usize, line: []const u8, provisional: bool, ctx: Ctx, parsed: *Parsed) std.mem.Allocator.Error!void {
        const ind = indentOf(line);
        const rest = line[ind.bytes..];
        const base: canvas.Style = if (ctx.quoted) .{ .italic = true } else .{};

        // A line that's only an image is a picture; one inside prose,
        // a list, a quote or a fence keeps its readable link. The file
        // loads when the line commits, never for a live partial, so a
        // half-streamed path can't touch the filesystem.
        if (!provisional and !ctx.quoted and ctx.base_x == 0 and ind.cols <= 3 and o.pictures != null) {
            const trimmed = std.mem.trim(u8, rest, " \t");
            if (std.mem.startsWith(u8, trimmed, "![")) if (parseLink(trimmed, 1, false)) |link| {
                if (link.end == trimmed.len and link.url.len > 0) if (try o.fileBlock(cols, link)) |block| {
                    parsed.plan = block;
                    return;
                };
            };
        }
        if (!ctx.quoted and ind.cols <= 3) if (opensFence(rest)) |open| {
            parsed.fence = .{ .marker = open.marker, .len = open.len, .indent = ind.cols, .lang = .fromName(open.info) };
            parsed.fence.?.document = std.ascii.eqlIgnoreCase(open.info, "md") or std.ascii.eqlIgnoreCase(open.info, "markdown");
            parsed.code_prev = true;
            parsed.fence.?.diagram = if (o.svg_rows != 0 and std.ascii.eqlIgnoreCase(open.info, "svg"))
                .svg
            else if (std.ascii.eqlIgnoreCase(open.info, "mermaid"))
                .mermaid
            else if (std.ascii.eqlIgnoreCase(open.info, "mmd"))
                .mmd
            else if (std.ascii.eqlIgnoreCase(open.info, "panels"))
                .panels
            else if (std.ascii.eqlIgnoreCase(open.info, "chart"))
                .chart
            else
                null;
            if (parsed.fence.?.diagram != null) {
                if (!provisional) o.source.clearRetainingCapacity();
                return;
            }
            parsed.plan = try o.fenceLabel(cols, open.info, code_plan, provisional);
            return;
        };
        if (ind.cols <= 3 and isRule(rest)) {
            parsed.plan = o.finishPlan(cols, .{ .x = ctx.base_x, .bars = ctx.bars, .rule = true });
            return;
        }
        if (ind.cols <= 3) if (parseHeading(rest)) |h| {
            if (h.text.len == 0) return;
            try o.parseInline(h.text, .{ .style = .{ .bold = true } }, provisional, 0);
            parsed.plan = o.finishPlan(cols, .{ .x = ctx.base_x, .bars = ctx.bars });
            parsed.heading = parsed.plan != null;
            if (!ctx.quoted) if (parseList(h.text)) |item| {
                if (item.ordered) if (parsed.plan) |*p| {
                    p.timeline = .node;
                };
            };
            return;
        };
        const item = parseList(line);
        // Indented code can't interrupt a paragraph, and a nested list
        // inside a live one isn't code just for being deep.
        if (!ctx.quoted and ind.cols >= 4 and
            (o.blank_pending or o.first or o.code_prev or o.after_heading) and
            !(item != null and o.list_cont != null))
        {
            try o.addSpan(std.mem.trimEnd(u8, stripIndent(line, 4), " \t"), .{});
            var plan = code_plan;
            if (ctx.base_x > 0) {
                plan.x += ctx.base_x;
                plan.bars = .{ ctx.bars[0], .{ .x = ctx.base_x, .style = dim_style } };
            }
            parsed.plan = o.finishPlan(cols, plan);
            parsed.code_prev = true;
            return;
        }
        if (item) |it| {
            const level = @min(ind.cols / 2, 4);
            const bullets = [_][]const u8{ "•", "◦", "▪", "◦", "▪" };
            const marker = if (it.checkbox) |done| (if (done) "✓" else "○") else if (it.ordered) it.marker else bullets[level];
            const marker_style: canvas.Style = if (it.checkbox orelse false) .{ .fg = .green } else if (level == 0 and !ctx.quoted) .{ .fg = reply_accent } else dim_style;
            try o.addSpan(marker, marker_style);
            if (it.content.len > 0) {
                try o.addSpan(" ", base);
                try o.parseInline(it.content, .{ .style = base }, provisional, 0);
            }
            const hanging = terminal.textWidth(marker) + 1;
            const x = ctx.base_x + level * 2;
            parsed.plan = o.finishPlan(cols, .{ .x = x, .bars = ctx.bars, .hanging = hanging });
            if (it.ordered and level == 0 and !ctx.quoted) if (parsed.plan) |*p| {
                p.timeline = .node;
            };
            // Continuation lines land under the item's text.
            parsed.list_cont = x + hanging;
            return;
        }
        if (ind.cols <= 3 and isTable(rest)) {
            const trimmed = std.mem.trim(u8, rest, " \t");
            // Quoted rows stay as written; nothing holds a quote open.
            if (!ctx.quoted and !provisional) {
                o.source.clearRetainingCapacity();
                try o.source.appendSlice(o.allocator, trimmed);
                try o.source.append(o.allocator, '\n');
                parsed.held = .{ .x = ctx.base_x, .bars = ctx.bars, .piped = trimmed[0] == '|' };
                return;
            }
            try o.addSpan(trimmed, if (tableSeparator(trimmed)) dim_style else base);
            parsed.plan = o.finishPlan(cols, .{ .x = ctx.base_x, .bars = ctx.bars, .wrap = .cells });
            return;
        }
        if (!ctx.quoted and ind.cols >= 2) if (o.list_cont) |x| {
            try o.parseInline(std.mem.trimEnd(u8, rest, " \t"), .{ .style = base }, provisional, 0);
            parsed.plan = o.finishPlan(cols, .{ .x = x, .bars = ctx.bars });
            parsed.list_cont = x;
            return;
        };
        var prose = std.mem.trimEnd(u8, rest, " \t");
        if (!ctx.quoted and (o.first or o.blank_pending)) {
            const n = labelLength(prose);
            if (n > 0) {
                try o.addSpan(prose[0..n], .{ .bold = true, .fg = reply_accent });
                prose = prose[n..];
            }
        }
        try o.parseInline(prose, .{ .style = base }, provisional, 0);
        parsed.plan = o.finishPlan(cols, .{ .x = ctx.base_x, .bars = ctx.bars });
    }

    // Plain paragraph leads like “Worth knowing:”. Leave markup, URLs,
    // paths and sentence-length introductions to the inline parser.
    fn labelLength(text: []const u8) usize {
        const end = std.mem.findScalar(u8, text[0..@min(text.len, 32)], ':') orelse return 0;
        if (end < 2 or (end + 1 < text.len and text[end + 1] != ' ')) return 0;
        for (text[0..end]) |c| if (!std.ascii.isAlphabetic(c) and c != ' ') return 0;
        return end + 1;
    }

    // -- Inline Markdown ------------------------------------------------

    fn addSpan(o: *Markdown, text: []const u8, style: canvas.Style) std.mem.Allocator.Error!void {
        if (text.len == 0) return;
        var shown = style;
        if (style.link_url.len == 0 and std.meta.eql(style.fg, highlight.path_style.fg) and highlight.isPath(text, .code)) shown.link_url = text;
        try o.spans.append(o.allocator, .{ .text = text, .style = shown });
    }

    /// Highlight over a base style. A link keeps its one colour.
    fn addTokens(o: *Markdown, text: []const u8, lang: highlight.Lang, st: InlineStyle) std.mem.Allocator.Error!void {
        if (lang == .prose and st.style.fg != .default) return o.addStyled(text, st);
        var tokens: highlight.Tokens = .{ .text = text, .lang = lang };
        return o.addTokenRuns(&tokens, st);
    }

    /// A fenced line of code. Returns what it leaves open.
    fn addCode(o: *Markdown, text: []const u8, lang: highlight.Lang, state: highlight.State) std.mem.Allocator.Error!highlight.State {
        var tokens: highlight.Tokens = .{ .text = text, .lang = lang, .state = state };
        try o.addTokenRuns(&tokens, .{});
        return tokens.state;
    }

    fn addTokenRuns(o: *Markdown, tokens: *highlight.Tokens, st: InlineStyle) std.mem.Allocator.Error!void {
        const text = tokens.text;
        // Runs of one style stay one span.
        var start: usize = 0;
        var run = st;
        while (tokens.next()) |token| {
            var styled = st;
            if (token.style.fg != .default) styled.style.fg = token.style.fg;
            if (token.style.dim) styled.style.dim = true;
            if (styled.style.link_url.len == 0) styled.style.link_url = token.path;
            if (!std.meta.eql(styled, run)) {
                const at = tokens.i - token.text.len;
                try o.addStyled(text[start..at], run);
                start = at;
                run = styled;
            }
        }
        try o.addStyled(text[start..], run);
    }

    fn addStyled(o: *Markdown, text: []const u8, st: InlineStyle) std.mem.Allocator.Error!void {
        if (text.len == 0 or !st.strike) return o.addSpan(text, st.style);
        // Style has no strikethrough, so the combining stroke carries
        // it. Reserving for the whole line up front keeps the span
        // slices into scratch valid however many struck runs follow.
        const scratch = &o.scratch;
        if (scratch.items.len == 0) try scratch.ensureTotalCapacity(o.allocator, o.parse_len * 3 + 16);
        const start = scratch.items.len;
        var i: usize = 0;
        while (i < text.len) {
            const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
            const n = @min(@as(usize, len), text.len - i);
            try scratch.appendSlice(o.allocator, text[i..][0..n]);
            if (text[i] >= ' ') try scratch.appendSlice(o.allocator, "\u{336}");
            i += n;
        }
        try o.addSpan(scratch.items[start..], st.style);
    }

    /// Spans borrow the source line (or scratch, for strikethrough), so
    /// a token costs no copies. `provisional` is the live partial line,
    /// where unclosed markers style what follows instead of printing
    /// themselves; a committed line keeps CommonMark's literal reading.
    fn parseInline(o: *Markdown, s: []const u8, st: InlineStyle, provisional: bool, depth: usize) std.mem.Allocator.Error!void {
        // Do not promote a URL inside a raw OSC payload to a Markdown link.
        if (depth > 16 or std.mem.find(u8, s, "\x1b]") != null or std.mem.find(u8, s, "\u{9d}") != null) return o.addStyled(s, st);
        var i: usize = 0;
        var plain: usize = 0;
        while (i < s.len) {
            const c = s[i];
            switch (c) {
                '\\' => {
                    if (i + 1 < s.len and isPunct(s[i + 1])) {
                        try o.addTokens(s[plain..i], .prose, st);
                        try o.addStyled(s[i + 1 .. i + 2], st);
                        i += 2;
                        plain = i;
                    } else if (i + 1 == s.len and provisional) {
                        try o.addTokens(s[plain..i], .prose, st);
                        i = s.len;
                        plain = i;
                    } else i += 1;
                },
                '`' => {
                    const n = runLen(s, i, '`');
                    const at = i + n;
                    const close = findCodeClose(s, at, n);
                    if (close == null and !provisional) {
                        i = at;
                        continue;
                    }
                    try o.addTokens(s[plain..i], .prose, st);
                    var content = s[at .. close orelse s.len];
                    if (close != null and content.len >= 2 and content[0] == ' ' and content[content.len - 1] == ' ' and
                        std.mem.trim(u8, content, " ").len > 0) content = content[1 .. content.len - 1];
                    var code = st;
                    code.style.fg = .cyan;
                    code.style.dim = false;
                    if (highlight.pathLength(content, .code)) |len| {
                        // The name alone gets the colour, not its folder or
                        // line numbers. Both parts link to the whole path.
                        code.style.fg = .default;
                        code.style.dim = true;
                        var folder = code;
                        if (folder.style.link_url.len == 0) folder.style.link_url = content[0..len];
                        var name = folder;
                        name.style.fg = highlight.path_style.fg;
                        name.style.dim = false;
                        const split = highlight.nameStart(content[0..len]);
                        try o.addTokens(content[0..split], .plain, folder);
                        try o.addTokens(content[split..len], .plain, name);
                        content = content[len..];
                    }
                    try o.addTokens(content, if (highlight.isCommand(content)) .shell else .plain, code);
                    i = if (close) |cl| cl + n else s.len;
                    plain = i;
                },
                '!', '[' => {
                    const image = c == '!';
                    if (image and (i + 1 >= s.len or s[i + 1] != '[')) {
                        i += 1;
                        continue;
                    }
                    const link = parseLink(s, i + @intFromBool(image), provisional) orelse {
                        i += 1;
                        continue;
                    };
                    try o.addTokens(s[plain..i], .prose, st);
                    var link_style = st;
                    link_style.style.fg = .cyan;
                    link_style.style.dim = false;
                    link_style.style.link_url = linkTarget(link.url);
                    link_style.style.underline = link_style.style.link_url.len > 0;
                    if (link.text.len > 0) {
                        try o.parseInline(link.text, link_style, link.open, depth + 1);
                    } else try o.addStyled(link.url, link_style);
                    // The destination stays readable: a transcript
                    // outlives whatever the link text promised.
                    if (link.url.len > 0 and link.text.len > 0 and !std.mem.eql(u8, link.text, link.url)) {
                        var dest = st;
                        dest.style.dim = true;
                        try o.addStyled(" (", dest);
                        dest.style.link_url = link_style.style.link_url;
                        try o.addStyled(link.url, dest);
                        dest.style.link_url = "";
                        try o.addStyled(")", dest);
                    }
                    i = link.end;
                    plain = i;
                },
                '<' => {
                    const close = std.mem.findScalarPos(u8, s, i, '>') orelse {
                        i += 1;
                        continue;
                    };
                    const inside = s[i + 1 .. close];
                    if (std.mem.eql(u8, inside, "br") or std.mem.eql(u8, inside, "br/") or std.mem.eql(u8, inside, "br /")) {
                        try o.addTokens(s[plain..i], .prose, st);
                        try o.addStyled(if (o.breaks) "\n" else " ", st);
                        i = close + 1;
                        plain = i;
                    } else if (isAutolink(inside)) {
                        try o.addTokens(s[plain..i], .prose, st);
                        var link_style = st;
                        link_style.style.link_url = webUrl(inside);
                        link_style.style.fg = .cyan;
                        link_style.style.underline = link_style.style.link_url.len > 0;
                        link_style.style.dim = false;
                        try o.addStyled(if (std.mem.startsWith(u8, inside, "mailto:")) inside[7..] else inside, link_style);
                        i = close + 1;
                        plain = i;
                    } else i += 1;
                },
                '&' => {
                    const entity = parseEntity(s[i..]) orelse {
                        i += 1;
                        continue;
                    };
                    try o.addTokens(s[plain..i], .prose, st);
                    try o.addStyled(entity.text, st);
                    i += entity.len;
                    plain = i;
                },
                '*', '_', '~' => {
                    const run = runLen(s, i, c);
                    const len: usize = if (c == '~') 2 else @min(run, 3);
                    const after = i + len;
                    // Intraword underscores are identifiers, and a marker
                    // with a space after it is arithmetic, not emphasis.
                    if ((c == '~' and run < 2) or (c == '_' and i > 0 and isAlnum(s[i - 1])) or
                        (after < s.len and (s[after] == ' ' or s[after] == '\t')))
                    {
                        i += run;
                        continue;
                    }
                    if (after >= s.len) {
                        if (provisional) {
                            try o.addTokens(s[plain..i], .prose, st);
                            i = s.len;
                            plain = i;
                        } else i += run;
                        continue;
                    }
                    const close = findClosing(s, after, c, len);
                    if (close == null and !provisional) {
                        i += run;
                        continue;
                    }
                    try o.addTokens(s[plain..i], .prose, st);
                    var inner = st;
                    if (c == '~') inner.strike = true else if (len == 1) {
                        inner.style.italic = true;
                    } else if (len == 2) {
                        inner.style.bold = true;
                    } else {
                        inner.style.bold = true;
                        inner.style.italic = true;
                    }
                    if (close) |cl| {
                        try o.parseInline(s[after..cl], inner, false, depth + 1);
                        i = cl + len;
                    } else {
                        try o.parseInline(s[after..], inner, true, depth + 1);
                        i = s.len;
                    }
                    plain = i;
                },
                'h' => {
                    const url = bareUrl(s, i) orelse {
                        i += 1;
                        continue;
                    };
                    try o.addTokens(s[plain..i], .prose, st);
                    var link_style = st;
                    link_style.style.fg = .cyan;
                    link_style.style.dim = false;
                    link_style.style.link_url = webUrl(url);
                    link_style.style.underline = link_style.style.link_url.len > 0;
                    try o.addStyled(url, link_style);
                    i += url.len;
                    plain = i;
                },
                else => i += 1,
            }
        }
        try o.addTokens(s[plain..], .prose, st);
    }
};

const Bar = struct { x: usize, style: canvas.Style };
pub const Notes = enum { in_place, folded, open };
/// The row under a comparison table that opens and folds its notes.
const NoteRow = struct {
    count: usize,
    open: bool,
    hover: bool,

    fn draw(n: NoteRow, view: canvas.View) !void {
        var buf: [64]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, "{s} {d} note{s}{s}", .{
            if (n.open) "▾" else "▸",
            n.count,
            if (n.count == 1) "" else "s",
            if (!n.hover) "" else if (n.open) " · click to hide" else " · click to show",
        }) catch unreachable;
        _ = try view.text(0, 0, text, if (n.hover) .{ .fg = .cyan, .underline = true } else dim_style);
    }
};
/// Where a table being collected will sit, and what its rows look like.
const Held = struct {
    x: usize,
    bars: [2]?Bar,
    piped: bool,

    fn continues(h: Held, raw: []const u8, provisional: bool) bool {
        const row = std.mem.trim(u8, raw, " \t\r");
        if (row.len == 0) return provisional;
        if (h.piped) return row[0] == '|';
        if (opensFence(row) != null or parseHeading(row) != null or parseList(row) != null or row[0] == '>') return false;
        return provisional or std.mem.findScalar(u8, row, '|') != null;
    }
};
const Diagram = enum { svg, mermaid, mmd, chart, panels };
const Fence = struct { marker: u8, len: usize, indent: usize, diagram: ?Diagram = null, lang: highlight.Lang = .plain, state: highlight.State = .{}, document: bool = false, nested: ?Nested = null };
/// A code fence inside a Markdown fence.
const Nested = struct { marker: u8, len: usize, indent: usize, lang: highlight.Lang, state: highlight.State = .{} };
const code_plan: Block = .{ .x = 2, .wrap = .cells, .bars = .{ .{ .x = 0, .style = dim_style }, null } };

fn pictureBlock(cols: usize, shown: *picture.Picture, max_rows: usize, caption: []const u8) Block {
    return .{
        .x = 0,
        .rows = shown.fit(cols, max_rows).rows + @intFromBool(caption.len > 0),
        .picture = shown,
        .caption = caption,
        .max_rows = max_rows,
    };
}

/// Rows a picture or SVG block wants at `cols`, for a caller laying a
/// kept block out again. Null where the block holds neither.
pub fn pictureRows(b: Block, cols: usize) ?usize {
    const shown = b.picture orelse return null;
    return shown.fit(cols, b.max_rows).rows + @intFromBool(b.caption.len > 0);
}

/// Content rows exclude the optional paragraph break before the block.
pub const Block = struct {
    x: usize,
    rows: usize = 0,
    hanging: usize = 0,
    wrap: widgets.Wrap = .words,
    word_tail: usize = 0,
    bars: [2]?Bar = .{ null, null },
    rule: bool = false,
    blank_before: bool = false,
    /// A heading that opens a new part of the reply. The blank row above
    /// it belongs to neither part.
    section: bool = false,
    /// Optional transcript gutter decoration; never consumes content columns.
    timeline: enum { none, start, node, body } = .none,
    spans: []const widgets.Span = &.{},
    image: ?*const Svg = null,
    /// A decoded picture, kept by the `Pictures` store rather than by
    /// this parser, so a block can outlive the stream that made it.
    picture: ?*picture.Picture = null,
    /// Source path of an inline CAD/3D model picture, so clicking it
    /// opens the interactive pinned viewport.
    model_path: []const u8 = "",
    /// A two-cell language icon over the blank start of `spans`.
    icon: ?*picture.Picture = null,
    /// One dim row under a picture; empty means no caption row.
    caption: []const u8 = "",
    /// The height a picture or SVG was fitted to, for laying it out
    /// again at another width.
    max_rows: usize = 0,
    chart: ?*const mermaid.Chart = null,
    bar_chart: ?*const plot.BarChart = null,
    panels_layout: ?*const panels.Layout = null,
    /// Borrowed from the parser, so the caller can resolve the links
    /// in its cells before drawing it.
    table: ?*table.Grid = null,
    /// Set when a table's notes fold; its last row is the control.
    notes: ?NoteRow = null,

    pub fn draw(b: Block, view: canvas.View) !void {
        if (view.cols == 0 or view.rows == 0) return;
        if (b.picture != null or b.image != null) {
            const caption: usize = @intFromBool(b.caption.len > 0 and view.rows > 1);
            const body = view.sub(0, 0, view.cols, view.rows - caption);
            if (b.picture) |shown| try shown.draw(body) else try b.image.?.draw(body);
            if (caption > 0) _ = try view.text(0, view.rows - 1, b.caption, dim_style);
            return;
        }
        if (b.chart) |chart| return chart.draw(view);
        if (b.bar_chart) |chart| return chart.draw(view);
        if (b.panels_layout) |layout| if (layout.rows > 0) return layout.draw(view);
        const rows = @min(view.rows, b.rows);
        for (b.bars) |maybe| if (maybe) |bar| {
            for (0..rows) |r| _ = try view.text(@min(bar.x, view.cols - 1), r, "│", bar.style);
        };
        if (b.table) |grid| {
            const control: usize = @intFromBool(b.notes != null);
            try grid.draw(view.sub(b.x, 0, view.cols, @min(rows, b.rows - control)));
            if (b.notes) |notes| if (rows == b.rows) try notes.draw(view.sub(b.x, rows - 1, view.cols, 1));
        } else if (b.rule) {
            for (@min(b.x, view.cols)..view.cols) |x| _ = try view.text(x, 0, "─", dim_style);
        } else {
            _ = try widgets.drawSpans(view.sub(b.x, 0, view.cols, rows), b.spans, .{ .wrap = b.wrap, .hanging = b.hanging, .word_tail = b.word_tail });
            if (b.icon) |shown| if (b.x + 2 <= view.cols) try shown.draw(view.sub(b.x, 0, 2, 1));
        }
    }
};

/// The block transitions a committed line applies, kept apart from the
/// plan so a partial line can be classified without side effects.
const Parsed = struct {
    plan: ?Block = null,
    blank: bool = false,
    fence: ?Fence = null,
    code_prev: bool = false,
    held: ?Held = null,
    list_cont: ?usize = null,
    heading: bool = false,
};

const Ctx = struct { base_x: usize, bars: [2]?Bar, quoted: bool };
const InlineStyle = struct { style: canvas.Style = .{}, strike: bool = false };

const Indent = struct { cols: usize, bytes: usize };

fn indentOf(line: []const u8) Indent {
    var cols: usize = 0;
    var i: usize = 0;
    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) : (i += 1) {
        cols += if (line[i] == '\t') 4 else 1;
    }
    return .{ .cols = cols, .bytes = i };
}

fn stripIndent(line: []const u8, wanted: usize) []const u8 {
    var cols: usize = 0;
    var i: usize = 0;
    while (i < line.len and cols < wanted and (line[i] == ' ' or line[i] == '\t')) : (i += 1) {
        cols += if (line[i] == '\t') 4 else 1;
    }
    return line[i..];
}

fn stripQuote(line: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < line.len and line[i] == ' ') i += 1;
    if (i > 3 or i >= line.len or line[i] != '>') return null;
    i += 1;
    if (i < line.len and (line[i] == ' ' or line[i] == '\t')) i += 1;
    return line[i..];
}

fn runLen(s: []const u8, at: usize, c: u8) usize {
    var i = at;
    while (i < s.len and s[i] == c) i += 1;
    return i - at;
}

const FenceOpen = struct { marker: u8, len: usize, info: []const u8 };

fn opensFence(rest: []const u8) ?FenceOpen {
    if (rest.len == 0 or (rest[0] != '`' and rest[0] != '~')) return null;
    const n = runLen(rest, 0, rest[0]);
    if (n < 3) return null;
    const info = std.mem.trim(u8, rest[n..], " \t");
    if (rest[0] == '`' and std.mem.findScalar(u8, info, '`') != null) return null;
    const end = std.mem.findAny(u8, info, " \t") orelse info.len;
    return .{ .marker = rest[0], .len = n, .info = info[0..end] };
}

fn closesFence(line: []const u8, fence: Fence) bool {
    const ind = indentOf(line);
    if (ind.cols > 3) return false;
    const rest = line[ind.bytes..];
    if (rest.len == 0 or rest[0] != fence.marker) return false;
    const n = runLen(rest, 0, fence.marker);
    return n >= fence.len and std.mem.trim(u8, rest[n..], " \t").len == 0;
}

fn isRule(rest: []const u8) bool {
    const s = std.mem.trim(u8, rest, " \t");
    if (s.len < 3) return false;
    const c = s[0];
    if (c == '=') return runLen(s, 0, '=') == s.len;
    if (c != '-' and c != '*' and c != '_') return false;
    var count: usize = 0;
    for (s) |ch| {
        if (ch == c) count += 1 else if (ch != ' ' and ch != '\t') return false;
    }
    return count >= 3;
}

const Heading = struct { level: usize, text: []const u8 };

fn parseHeading(rest: []const u8) ?Heading {
    const n = runLen(rest, 0, '#');
    if (n == 0 or n > 6) return null;
    if (n == rest.len) return .{ .level = n, .text = "" };
    if (rest[n] != ' ' and rest[n] != '\t') return null;
    var text = std.mem.trim(u8, rest[n..], " \t");
    // A closing run only counts when a space sets it apart.
    var end = text.len;
    while (end > 0 and text[end - 1] == '#') end -= 1;
    if (end < text.len and (end == 0 or text[end - 1] == ' ' or text[end - 1] == '\t')) {
        text = std.mem.trimEnd(u8, text[0..end], " \t");
    }
    return .{ .level = n, .text = text };
}

const ListItem = struct { ordered: bool, marker: []const u8, content: []const u8, checkbox: ?bool };

fn parseList(line: []const u8) ?ListItem {
    const rest = line[indentOf(line).bytes..];
    if (rest.len == 0) return null;
    var marker_len: usize = 0;
    var ordered = false;
    if (rest[0] == '-' or rest[0] == '*' or rest[0] == '+') {
        marker_len = 1;
    } else if (rest[0] >= '0' and rest[0] <= '9') {
        var i: usize = 0;
        while (i < rest.len and rest[i] >= '0' and rest[i] <= '9') i += 1;
        if (i > 9 or i >= rest.len or (rest[i] != '.' and rest[i] != ')')) return null;
        marker_len = i + 1;
        ordered = true;
    } else return null;
    if (marker_len < rest.len and rest[marker_len] != ' ' and rest[marker_len] != '\t') return null;
    var content = std.mem.trim(u8, rest[marker_len..], " \t");
    var checkbox: ?bool = null;
    if (!ordered and content.len >= 3 and content[0] == '[' and content[2] == ']' and
        (content[1] == ' ' or content[1] == 'x' or content[1] == 'X') and
        (content.len == 3 or content[3] == ' ' or content[3] == '\t'))
    {
        checkbox = content[1] != ' ';
        content = std.mem.trim(u8, content[3..], " \t");
    }
    return .{ .ordered = ordered, .marker = rest[0..marker_len], .content = content, .checkbox = checkbox };
}

fn columnCount(line: []const u8) usize {
    var cells = table.Cells.init(line, table.max_columns + 1);
    var count: usize = 0;
    while (cells.next() != null) count += 1;
    return count;
}

fn bordered(line: []const u8) bool {
    const s = std.mem.trim(u8, line, " \t\r");
    return s.len >= 3 and s[0] == '|' and s[s.len - 1] == '|' and s[s.len - 2] != '\\';
}

fn tableSeparator(s: []const u8) bool {
    if (std.mem.findScalar(u8, s, '-') == null or std.mem.findScalar(u8, s, '|') == null) return false;
    for (s) |c| if (c != '|' and c != '-' and c != ':' and c != ' ' and c != '\t') return false;
    return true;
}

/// Pipes in prose stay prose: a table opens with a line that starts or
/// ends with one, or is a separator.
fn isTable(rest: []const u8) bool {
    const s = std.mem.trim(u8, rest, " \t");
    var pipes: usize = 0;
    for (s) |c| pipes += @intFromBool(c == '|');
    if (pipes == 0) return false;
    if (tableSeparator(s)) return true;
    return pipes >= 2 and (s[0] == '|' or s[s.len - 1] == '|');
}

fn isAlnum(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c >= 0x80;
}

fn isPunct(c: u8) bool {
    return (c >= '!' and c <= '/') or (c >= ':' and c <= '@') or (c >= '[' and c <= '`') or (c >= '{' and c <= '~');
}

fn findCodeClose(s: []const u8, start: usize, n: usize) ?usize {
    var i = start;
    while (i < s.len) {
        if (s[i] != '`') {
            i += 1;
            continue;
        }
        const run = runLen(s, i, '`');
        if (run == n) return i;
        i += run;
    }
    return null;
}

/// The closer for an emphasis run, skipping escapes and code spans. A
/// single marker won't close on a double run, which is what lets bold
/// sit inside italic.
fn findClosing(s: []const u8, start: usize, c: u8, len: usize) ?usize {
    var i = start;
    while (i < s.len) {
        if (s[i] == '\\' and i + 1 < s.len) {
            i += 2;
            continue;
        }
        if (s[i] == '`') {
            const n = runLen(s, i, '`');
            i = if (findCodeClose(s, i + n, n)) |close| close + n else i + n;
            continue;
        }
        if (s[i] == c) {
            const run = runLen(s, i, c);
            const usable = if (len == 1) run == 1 else run >= len;
            const boundary = c != '_' or i + len >= s.len or !isAlnum(s[i + len]);
            if (usable and boundary and i > start and s[i - 1] != ' ' and s[i - 1] != '\t') return i;
            i += run;
            continue;
        }
        i += 1;
    }
    return null;
}

const Link = struct { text: []const u8, url: []const u8, end: usize, open: bool };

/// `at` points at the [. While the line is provisional, a link still
/// streaming in shows its text and hides the half-typed destination.
fn parseLink(s: []const u8, at: usize, provisional: bool) ?Link {
    var i = at + 1;
    var depth: usize = 0;
    var close: ?usize = null;
    while (i < s.len) {
        if (s[i] == '\\' and i + 1 < s.len) {
            i += 2;
            continue;
        }
        if (s[i] == '`') {
            const n = runLen(s, i, '`');
            i = if (findCodeClose(s, i + n, n)) |cl| cl + n else i + n;
            continue;
        }
        if (s[i] == '[') depth += 1 else if (s[i] == ']') {
            if (depth == 0) {
                close = i;
                break;
            }
            depth -= 1;
        }
        i += 1;
    }
    const bracket = close orelse return if (provisional)
        .{ .text = s[at + 1 ..], .url = "", .end = s.len, .open = true }
    else
        null;
    const text = s[at + 1 .. bracket];
    if (bracket + 1 >= s.len) return if (provisional) .{ .text = text, .url = "", .end = s.len, .open = false } else null;
    if (s[bracket + 1] != '(') return null;
    var j = bracket + 2;
    var parens: usize = 0;
    var paren: ?usize = null;
    while (j < s.len) {
        if (s[j] == '\\' and j + 1 < s.len) {
            j += 2;
            continue;
        }
        if (s[j] == '(') parens += 1 else if (s[j] == ')') {
            if (parens == 0) {
                paren = j;
                break;
            }
            parens -= 1;
        }
        j += 1;
    }
    const end = paren orelse return if (provisional) .{ .text = text, .url = "", .end = s.len, .open = false } else null;
    const inside = std.mem.trim(u8, s[bracket + 2 .. end], " \t");
    const url = if (inside.len > 0 and inside[0] == '<')
        inside[1 .. std.mem.findScalar(u8, inside, '>') orelse inside.len]
    else
        inside[0 .. std.mem.findAny(u8, inside, " \t") orelse inside.len];
    return .{ .text = text, .url = url, .end = end + 1, .open = false };
}

fn isAutolink(s: []const u8) bool {
    if (s.len == 0 or std.mem.findAny(u8, s, " \t") != null) return false;
    if (std.mem.find(u8, s, "://") != null or std.mem.startsWith(u8, s, "mailto:")) return true;
    const at = std.mem.findScalar(u8, s, '@') orelse return false;
    return at > 0 and std.mem.findScalarPos(u8, s, at, '.') != null;
}

fn parseEntity(s: []const u8) ?struct { text: []const u8, len: usize } {
    const entities = [_]struct { []const u8, []const u8 }{
        .{ "&amp;", "&" },
        .{ "&lt;", "<" },
        .{ "&gt;", ">" },
        .{ "&quot;", "\"" },
        .{ "&apos;", "'" },
        .{ "&#39;", "'" },
        .{ "&nbsp;", " " },
    };
    for (entities) |e| if (std.mem.startsWith(u8, s, e[0])) return .{ .text = e[1], .len = e[0].len };
    return null;
}

/// What a link the model wrote on purpose may point at. A local target
/// stays raw here, because only the transcript knows what's on disk;
/// the canvas won't emit it until that check has turned it into a
/// file URI. Other schemes never become targets at all.
fn linkTarget(url: []const u8) []const u8 {
    const web = webUrl(url);
    if (web.len > 0) return web;
    return if (highlight.localTarget(url) != null) url else "";
}

fn bareUrl(s: []const u8, at: usize) ?[]const u8 {
    if (at > 0 and (isAlnum(s[at - 1]) or s[at - 1] == '/')) return null;
    if (!std.mem.startsWith(u8, s[at..], "http://") and !std.mem.startsWith(u8, s[at..], "https://")) return null;
    var end = at;
    while (end < s.len and s[end] > ' ' and s[end] != '<' and s[end] != '>' and s[end] != '"' and s[end] != '\'') end += 1;
    while (end > at and std.mem.findScalar(u8, ".,;:!?", s[end - 1]) != null) end -= 1;
    while (end > at and s[end - 1] == ')') {
        var opens: usize = 0;
        var closes: usize = 0;
        for (s[at..end]) |c| {
            opens += @intFromBool(c == '(');
            closes += @intFromBool(c == ')');
        }
        if (closes <= opens) break;
        end -= 1;
    }
    return if (end == at) null else s[at..end];
}

fn renderedMarkdown(allocator: std.mem.Allocator, cols: usize, rows: usize, text: []const u8) !struct { rows: usize, bytes: []u8 } {
    var md = Markdown.init(allocator);
    defer md.deinit();
    var surface = canvas.Canvas.init(allocator);
    defer surface.deinit();
    const used = try md.draw(try surface.begin(.{ .cols = cols, .rows = rows }), text);
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try surface.write(&out.writer);
    return .{ .rows = used, .bytes = try out.toOwnedSlice() };
}

test "OSC 8 wraps each row independently and rejects unsafe destinations" {
    const t = std.testing;
    const url = "https://example.org/a?x=1&y=2";
    const result = try renderedMarkdown(t.allocator, 10, 10, url);
    defer t.allocator.free(result.bytes);
    try t.expect(result.rows > 1);
    var lines = std.mem.splitScalar(u8, result.bytes, 10);
    for (0..result.rows) |_| {
        const line = lines.next().?;
        try t.expect(std.mem.startsWith(u8, line, "\x1b]8;;" ++ url ++ "\x1b\\"));
        try t.expect(std.mem.endsWith(u8, line, "\x1b]8;;\x1b\\"));
    }
    for ([_][]const u8{ "file:///tmp", "https://x\x07", "https://x\x1b\\", "https://x\u{9c}", "https://x\xff" }) |unsafe| {
        try t.expectEqualStrings("", webUrl(unsafe));
    }
}

test "web links retain their targets across labels, wide cells and wrapping" {
    const t = std.testing;
    var md = Markdown.init(t.allocator);
    defer md.deinit();
    var surface = canvas.Canvas.init(t.allocator);
    defer surface.deinit();
    const url = "http://localhost:4321/path?q=a&b=2";
    _ = try md.draw(try surface.begin(.{ .cols = 16, .rows = 12 }), "[蜂](" ++ url ++ ")\n" ++ url ++ ".\n<https://x.test>\n[bad](file:///tmp)");
    var cells: usize = 0;
    var auto = false;
    for (surface.cells.items) |cell| {
        const target = cell.style.link_url;
        if (target.len == 0) continue;
        if (std.mem.eql(u8, target, "https://x.test")) {
            auto = true;
        } else {
            try t.expectEqualStrings(url, target);
            cells += 1;
        }
    }
    try t.expect(auto);
    try t.expectEqual(2 + url.len * 2, cells);
    try t.expectEqualStrings("", webUrl("https://a\x1b[0m"));
}

test "Markdown documents measure, wrap, and keep code literal" {
    const allocator = std.testing.allocator;
    const text = "# Title\n\nA **bold** [link](https://x.test) wraps here.\n\n- [x] done\n> quoted words\n\n```zig\nconst x = \"**not bold**\";\n```\n\x1b[31mhostile\x1b]8;;bad\x07";
    var md = Markdown.init(allocator);
    defer md.deinit();
    const measured = try md.measure(40, text);
    const result = try renderedMarkdown(allocator, 40, measured, text);
    defer allocator.free(result.bytes);
    try std.testing.expectEqual(measured, result.rows);
    try std.testing.expect(std.mem.find(u8, result.bytes, "Title") != null);
    try std.testing.expect(std.mem.find(u8, result.bytes, "✓") != null);
    try std.testing.expect(std.mem.find(u8, result.bytes, "done") != null);
    try std.testing.expect(std.mem.find(u8, result.bytes, "**not bold**") != null);
    try std.testing.expect(std.mem.find(u8, result.bytes, "\x1b]8;;https://x.test\x1b\\") != null);
    try std.testing.expect(std.mem.find(u8, result.bytes, "\x1b]8;;bad") == null);
    try std.testing.expect(std.mem.findScalar(u8, result.bytes, 0x07) == null);
}

test "reply labels and bullets accent only the lead, directories keep their links" {
    var md = Markdown.init(std.testing.allocator);
    defer md.deinit();
    _ = try md.push(52, "The main idea: less waiting", false);
    try std.testing.expectEqualStrings("The main idea:", md.spans.items[0].text);
    try std.testing.expect(md.spans.items[0].style.bold);
    try std.testing.expect(md.spans.items[1].style.fg == .default);
    _ = try md.push(52, "- src/agent/: planning", false);
    try std.testing.expectEqual(reply_accent, md.spans.items[0].style.fg);
    // The dim folder and the bright name are apart, but open the same place.
    for ([_][]const u8{ "src/", "agent/" }, md.spans.items[2..4]) |text, span| {
        try std.testing.expectEqualStrings(text, span.text);
        try std.testing.expectEqualStrings("src/agent/", span.style.link_url);
    }
    try std.testing.expectEqualStrings(": planning", md.spans.items[4].text);
    _ = try md.push(52, "in `src/ui/a.zig:12`", false);
    var linked: usize = 0;
    for (md.spans.items) |span| {
        if (span.style.link_url.len == 0) continue;
        try std.testing.expectEqualStrings("src/ui/a.zig", span.style.link_url);
        linked += 1;
    }
    try std.testing.expectEqual(2, linked);
    try std.testing.expectEqual(0, Markdown.labelLength("https://example.org"));
}

test "replies highlight fences, inline commands and file names" {
    const allocator = std.testing.allocator;
    const result = try renderedMarkdown(allocator, 60, 12, "See src/a.zig and `b.zig`, run `git log -3`.\n```bash\nzig build --release\n```\n```zig\nconst x = 1;\n```");
    defer allocator.free(result.bytes);
    for ([_][]const u8{ "\x1b[38;5;75ma.zig", "\x1b[38;5;75mb.zig", "\x1b[32mgit", "\x1b[35m-3", "\x1b[32mzig", "\x1b[35m--release", "\x1b[35mconst" }) |wanted| {
        try std.testing.expect(std.mem.find(u8, result.bytes, wanted) != null);
    }
}

test "Markdown fences render, nest code and close" {
    const allocator = std.testing.allocator;
    const result = try renderedMarkdown(allocator, 60, 20, "```md\n# Title\n\nSome **bold** text\n- item\n> quote\n```java\n/* open\nfinal */ final int x;\n```\n**inside**\n```\nplain **after**");
    defer allocator.free(result.bytes);
    for ([_][]const u8{ "Title", "•", "\x1b[35mfinal", "inside", "after" }) |wanted| {
        try std.testing.expect(std.mem.find(u8, result.bytes, wanted) != null);
    }
    for ([_][]const u8{ "# Title", "**", "```", "> quote" }) |source| {
        try std.testing.expect(std.mem.find(u8, result.bytes, source) == null);
    }

    var md = Markdown.init(allocator);
    defer md.deinit();
    for ([_][]const u8{ "```md", "```java", "/* open" }) |line| _ = try md.push(40, line, false);
    _ = try md.push(40, "done */", true);
    try std.testing.expect(md.fence.?.nested.?.state.open == .comment);
    _ = try md.push(40, "```", false);
    try std.testing.expect(md.fence.?.nested == null);
    try std.testing.expectEqual(@as(usize, 2), (try md.push(40, "still inside", false)).?.x);
    _ = try md.push(40, "```", false);
    try std.testing.expect(md.fence == null);
}

test "fence labels become icons where the terminal draws pictures" {
    const t = std.testing;
    const placeholder = "\u{10eeee}";
    for ([_]bool{ true, false }) |graphics| {
        var pictures = picture.Pictures.init(t.allocator, graphics);
        defer pictures.deinit();
        var md = Markdown.init(t.allocator);
        defer md.deinit();
        md.pictures = &pictures;
        var surface = canvas.Canvas.init(t.allocator);
        defer surface.deinit();
        for ([_]struct { []const u8, usize, bool }{
            .{ "```python\nx = 1\n```", 2, false },
            .{ "```go:main.go\nx\n```", 2, true },
            .{ "```md\n```java\nint x;\n```\n```", 3, false },
        }) |case| {
            const used = try md.draw(try surface.begin(.{ .cols = 40, .rows = 8 }), case[0]);
            try t.expectEqual(case[1], used);
            var out: std.Io.Writer.Allocating = .init(t.allocator);
            defer out.deinit();
            try surface.write(&out.writer);
            try t.expectEqual(graphics, std.mem.find(u8, out.written(), placeholder) != null);
            for ([_][]const u8{ "python", "java", "main.go" }) |name| if (std.mem.find(u8, case[0], name) != null)
                try t.expectEqual(!graphics or case[2], std.mem.find(u8, out.written(), name) != null);
        }
        // Narrow panes and unfinished lines keep the name.
        md.reset();
        try t.expect((try md.push(5, "```java", false)).?.icon == null);
        md.reset();
        try t.expect((try md.push(40, "```java", true)).?.icon == null);
        const block = (try md.push(40, "```java", false)).?;
        try t.expectEqual(graphics, block.icon != null);
        // The transcript measures a kept block again when it redraws.
        try t.expectEqual(@as(usize, 1), widgets.measureSpans(38, block.spans, .{ .wrap = block.wrap }));
    }
}

test "streaming previews don't advance Markdown state" {
    var md = Markdown.init(std.testing.allocator);
    defer md.deinit();
    _ = try md.push(20, "```zig", true);
    const block = (try md.push(20, "plain **text**", false)).?;
    try std.testing.expectEqual(@as(usize, 0), block.x);
    _ = try md.push(20, "still **open", true);
    try std.testing.expect(md.fence == null);
}

test "SVG fences draw diagrams and bad diagrams stay readable" {
    const allocator = std.testing.allocator;
    const good = "before\n\n```svg\n<svg viewBox=\"0 0 10 10\"><rect width=\"10\" height=\"10\" fill=\"#ff0000\"/></svg>\n```\n\nafter";
    const result = try renderedMarkdown(allocator, 10, 20, good);
    defer allocator.free(result.bytes);
    try std.testing.expect(std.mem.find(u8, result.bytes, "255;0;0") != null);
    try std.testing.expect(std.mem.find(u8, result.bytes, "after") != null);

    const bad = try renderedMarkdown(allocator, 30, 10, "```svg\n<svg><rect></svg>\n```");
    defer allocator.free(bad.bytes);
    try std.testing.expect(std.mem.find(u8, bad.bytes, "<svg><rect></svg>") != null);

    const unfinished = try renderedMarkdown(allocator, 30, 10, "```svg\n<svg viewBox=\"0 0 1 1\">");
    defer allocator.free(unfinished.bytes);
    try std.testing.expect(std.mem.find(u8, unfinished.bytes, "<svg viewBox") != null);
}

test "Mermaid fences draw when they close and bad charts stay readable" {
    const allocator = std.testing.allocator;
    const good = "before\n\n```mermaid\nflowchart LR\n driver -->|input| oracle -->|answer| compare\n driver -->|input| subject -->|answer| compare\n```\n\nafter";
    const result = try renderedMarkdown(allocator, 80, 12, good);
    defer allocator.free(result.bytes);
    try std.testing.expect(std.mem.find(u8, result.bytes, "driver") != null);
    try std.testing.expect(std.mem.find(u8, result.bytes, "compare") != null);
    try std.testing.expect(std.mem.find(u8, result.bytes, "after") != null);
    try std.testing.expect(std.mem.find(u8, result.bytes, "flowchart") == null);

    // The short name draws the same chart, rather than leaving the source
    // in a code fence for an agent that picked it.
    const short = try renderedMarkdown(allocator, 80, 12, "```mmd\nflowchart LR\n driver -->|input| oracle -->|answer| compare\n```");
    defer allocator.free(short.bytes);
    try std.testing.expect(std.mem.find(u8, short.bytes, "driver") != null);
    try std.testing.expect(std.mem.find(u8, short.bytes, "flowchart") == null);

    const bad = try renderedMarkdown(allocator, 40, 12, "```mmd\nflowchart LR\n A --> B\n B --> A\n```");
    defer allocator.free(bad.bytes);
    try std.testing.expect(std.mem.find(u8, bad.bytes, "mmd") != null);
    try std.testing.expect(std.mem.find(u8, bad.bytes, "B --> A") != null);
}

test "chart fences draw bars and bad charts stay readable" {
    const allocator = std.testing.allocator;
    const good = try renderedMarkdown(allocator, 60, 12, "before\n\n```chart\nbetter: higher\nold: 10\nnew: 20\n```\n\nafter");
    defer allocator.free(good.bytes);
    for ([_][]const u8{ "before", "█", "+100.0%", "after" }) |wanted| {
        try std.testing.expect(std.mem.find(u8, good.bytes, wanted) != null);
    }
    try std.testing.expect(std.mem.find(u8, good.bytes, "better: higher") == null);

    const line = try renderedMarkdown(allocator, 60, 16, "```chart\ntype: line\nunit: %\nMon: 30\nTue: 70\nWed: 50\n```");
    defer allocator.free(line.bytes);
    for ([_][]const u8{ "30–70%", "┤", "└", "Mon", "Wed" }) |wanted| {
        try std.testing.expect(std.mem.find(u8, line.bytes, wanted) != null);
    }
    try std.testing.expect(std.mem.find(u8, line.bytes, "type: line") == null);

    const bad = try renderedMarkdown(allocator, 60, 12, "```chart\nold: quick\n```");
    defer allocator.free(bad.bytes);
    try std.testing.expect(std.mem.find(u8, bad.bytes, "old: quick") != null);
}

const parity =
    \\**Feature parity**
    \\| Capability | sairen | OVNFS |
    \\|---|:---:|:---:|
    \\| Copy-on-write isolation | ✅ | ✅ |
    \\| Private Git state | Partial | ✅ |
    \\| Native workspace diff | ❌ | ✅ |
;

fn plainMarkdown(cols: usize, text: []const u8) ![]u8 {
    const result = try renderedMarkdown(std.testing.allocator, cols, 60, text);
    var n: usize = 0;
    var i: usize = 0;
    while (i < result.bytes.len) : (i += 1) {
        if (result.bytes[i] == 0x1b) {
            while (result.bytes[i] != 'm') i += 1;
            continue;
        }
        result.bytes[n] = result.bytes[i];
        n += 1;
    }
    return std.testing.allocator.realloc(result.bytes, n);
}

fn expectMarkdown(cols: usize, text: []const u8, wanted: []const u8) !void {
    const got = try plainMarkdown(cols, text);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings(wanted, std.mem.trimEnd(u8, got, "\n"));
}

test "tables line up, with status marks one cell wide" {
    try expectMarkdown(60, parity,
        \\Feature parity
        \\Capability               sairen   OVNFS
        \\━━━━━━━━━━━━━━━━━━━━━━━  ━━━━━━━  ━━━━━
        \\Copy-on-write isolation     ✓       ✓
        \\Private Git state        Partial    ✓
        \\Native workspace diff       ✗       ✓
    );
    // Numbers align right unasked, `<br>` breaks, and rows get rules
    // once one of them takes several lines.
    try expectMarkdown(40, "| k | n |\n|---|---|\n| `a\\|b` | 5 |\n| **x**<br>y | 1,200 |\nafter",
        \\k        n
        \\━━━  ━━━━━
        \\a|b      5
        \\───  ─────
        \\x    1,200
        \\y
        \\after
    );
}

const comparison =
    \\| Field | A | B |
    \\|---|---|---|
    \\| Works today | ✓ | ✗ needs work |
    \\| Portable | ✓ | ◐ source only |
;

test "comparison tables centre their marks and fold the notes" {
    const t = std.testing;
    try expectMarkdown(60, comparison,
        \\Field        A        B
        \\━━━━━━━━━━━  ━  ━━━━━━━━━━━━━
        \\Works today  ✓  ✗ needs work
        \\Portable     ✓  ◐ source only
    );
    var md = Markdown.init(t.allocator);
    defer md.deinit();
    var surface = canvas.Canvas.init(t.allocator);
    defer surface.deinit();
    for ([_]Notes{ .folded, .open }) |notes| for ([_]usize{ 60, 18 }) |cols| {
        md.notes = notes;
        const block = (try md.tableBlock(cols, comparison, 0, .{ null, null })).?;
        try t.expectEqual(@as(usize, 2), block.notes.?.count);
        try block.draw(try surface.begin(.{ .cols = cols, .rows = block.rows }));
        var out: std.Io.Writer.Allocating = .init(t.allocator);
        defer out.deinit();
        try surface.write(&out.writer);
        try t.expect(std.mem.find(u8, out.written(), if (notes == .open) "▾ 2 notes" else "▸ 2 notes") != null);
        try t.expectEqual(notes == .open, std.mem.find(u8, out.written(), "source") != null);
        try t.expect(std.mem.find(u8, out.written(), "◐") != null);
    };
    // One status column, or a column with other values, hides nothing.
    md.notes = .folded;
    for ([_][]const u8{
        "| Check | Result |\n|---|---|\n| unit | ✓ 42 passed |",
        "| Field | A | B |\n|---|---|---|\n| Limit | 512 MiB | none |\n| Git | ✓ yes | ✗ no |",
        "| Field | A | B |\n|---|---|---|\n| Git | ✓ | ✗ |",
    }) |source| try t.expect((try md.tableBlock(60, source, 0, .{ null, null })).?.notes == null);
}

test "narrow tables wrap their widest column, then become cards" {
    try expectMarkdown(24, "| Name | What it does |\n|---|---|\n| scan | reads every file it can find |",
        \\Name  What it does
        \\━━━━  ━━━━━━━━━━━━━━━━━━
        \\scan  reads every file
        \\      it can find
    );
    try expectMarkdown(22, "| Name | Command | Language | Owner |\n|---|---|---|---|\n| scan | grep | zig | |\n| plot | bars | c | me |",
        \\scan
        \\Command   grep
        \\Language  zig
        \\──────────────────────
        \\plot
        \\Command   bars
        \\Language  c
        \\Owner     me
    );
}

test "consistent pipe rows can omit the separator without losing the first data row" {
    const rows = "| GPU transcode | measured, unused |\n| Cast / AirPlay | absent |";
    const header = "| Missing | State |\n";
    const expected = try plainMarkdown(50, header ++ "|---|---|\n" ++ rows);
    defer std.testing.allocator.free(expected);
    try expectMarkdown(50, header ++ rows, std.mem.trimEnd(u8, expected, "\n"));
    const uneven = header ++ rows ++ "\n| extra | cell | here |";
    try expectMarkdown(50, uneven, uneven);
}

test "pipes without a separator, in quotes and in code stay as written" {
    try expectMarkdown(40, "|x| is absolute\n\n> | a | b |\n\n```\n| a | b |\n|---|---|\n```",
        \\|x| is absolute
        \\
        \\│ | a | b |
        \\
        \\│ | a | b |
        \\│ |---|---|
    );
}

test "a streamed table previews whole and ends at the first other line" {
    const t = std.testing;
    var md = Markdown.init(t.allocator);
    defer md.deinit();
    for ([_][]const u8{ "| a | b |", "|---|---|", "| 1 | 2 |" }) |line| {
        try t.expect(try md.before(30, line, false) == null);
        try t.expect(try md.push(30, line, false) == null);
    }
    try t.expect(try md.before(30, "", true) == null);
    try t.expectEqual(@as(usize, 3), (try md.push(30, "", true)).?.rows);
    try t.expectEqual(@as(usize, 4), (try md.push(30, "| 3", true)).?.rows);
    // The preview left nothing behind.
    try t.expectEqual(@as(usize, 3), (try md.push(30, "", true)).?.rows);
    try t.expectEqual(@as(usize, 3), (try md.before(30, "Then", true)).?.rows);
    try t.expect(md.held == null);
    try t.expect((try md.push(30, "Then", true)).?.table == null);
}

test "tables in a Markdown fence keep its bar, and any width measures as drawn" {
    try expectMarkdown(30, "```md\n| a | b |\n|---|---|\n| x | y |\n```",
        \\│ md
        \\│ a  b
        \\│ ━  ━
        \\│ x  y
    );
    var md = Markdown.init(std.testing.allocator);
    defer md.deinit();
    for (1..70) |cols| {
        const rows = try md.measure(cols, parity);
        const drawn = try renderedMarkdown(std.testing.allocator, cols, rows, parity);
        defer std.testing.allocator.free(drawn.bytes);
        try std.testing.expectEqual(rows, drawn.rows);
    }
}
