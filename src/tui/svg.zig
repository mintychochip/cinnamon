//! A bounded static SVG renderer for terminal diagrams.
//!
//! The source becomes a small document first, because references point
//! forward and a stylesheet can follow what it styles. Shapes, paths,
//! groups, text, `<use>`, symbols, markers and nested `<svg>` are then
//! rasterized into half-block pixels: one pixel per column and two per
//! row. Fills and strokes get exact horizontal coverage at four vertical
//! samples per pixel, so colours already on the canvas blend cleanly at
//! their edges. Transparency stays transparent, which means the caller's
//! terminal background shows through untouched cells.
//!
//! Gradients are looked up per pixel. A clip becomes a mask of coverage,
//! or just a smaller box when it's an upright rectangle. Masks, pattern
//! tiles and blended elements are drawn off to the side with the same code
//! and then applied.
//!
//! This isn't a browser. Images, foreign objects, scripts, text on a path
//! and animation aren't rendered; visible unsupported constructs return
//! `error.UnsupportedSvg` where silently dropping them would misrepresent
//! the diagram, letting the caller fall back to source. Filters that only
//! add a shadow, a glow or a blur are left out, a lone colour matrix is
//! applied, and any other is unsupported. Text uses the terminal's own glyphs at cell size rather
//! than the requested font, and labels draw last so diagram strokes can't
//! make them unreadable. Group opacity compounds into each child rather
//! than isolating the group.
//!
//! Nothing is ever fetched, and every way a small file can ask for a lot
//! of work — reuse, nesting, tiny dashes, huge shapes — meets a limit.

const std = @import("std");
const canvas = @import("canvas.zig");
const terminal = @import("terminal.zig");
const xml = @import("svg_xml.zig");
const svg_path = @import("svg_path.zig");
const svg_paint = @import("svg_paint.zig");

const Allocator = std.mem.Allocator;
const Error = xml.Error;
const Point = svg_path.Point;
const Edge = svg_path.Edge;
const Rect = svg_path.Rect;
const Matrix = svg_path.Matrix;
const Element = xml.Element;
const parseLength = xml.parseLength;
const parseTransform = xml.parseTransform;

/// Nested elements, counting each trip through a reference.
const max_level = 128;
const max_references = 32;
/// Elements visited, however many times each. Reuse multiplies a small
/// file into any amount of work, and this is where that stops.
const max_visits = 1 << 18;
const max_shapes = 1 << 16;
const max_masks = 16;
const max_layers = 4;
const max_labels = 4_096;
const max_text_bytes = 256 << 10;
/// One budget covers edge scans, intersections and touched pixels, about a
/// nanosecond each. A normal 20-row diagram uses a tiny fraction of it;
/// pathological paths hit it long before they can monopolize a frame. A
/// real picture has a thousand times the pixels to fill, so each one adds
/// enough for a few hundred layers over it.
const max_work: u64 = 64 << 20;
const pixel_work: u64 = 192;
const samples = 4; // vertical samples per half-block pixel
const visible_alpha: f32 = 0.15;
const mono_alpha: f32 = 0.45; // no shades to soften an edge, so round it

const Anchor = enum { start, middle, end };
const Baseline = enum { alphabetic, middle, hanging };
const Cap = enum { butt, round, square };
const Join = enum { miter, round, bevel };

/// Inherited presentation beyond colour: text placement and stroke style.
const State = struct {
    paint: xml.Paint = .{},
    anchor: Anchor = .start,
    baseline: Baseline = .alphabetic,
    bold: bool = false,
    italic: bool = false,
    font_size: f64 = 16,
    cap: Cap = .butt,
    join: Join = .miter,
    miter_limit: f64 = 4,
    dash: [32]f64 = @splat(0),
    dash_len: u8 = 0,
    dash_offset: f64 = 0,
    clip_evenodd: bool = false,
    /// Marker ids for the first vertex, those between, and the last.
    markers: [3]?[]const u8 = @splat(null),
};

const Kind = enum { container, text, tspan };
const Frame = struct {
    kind: Kind = .container,
    state: State,
    matrix: Matrix,
    clip: Rect,
    /// A coverage mask on top of `clip`, already combined with any outer.
    mask: ?u8 = null,
    viewport: [2]f64,
    /// A colour change and a way of mixing that wait for the element's
    /// finished picture.
    recolor: ?svg_paint.Recolor = null,
    blend: svg_paint.Blend = .normal,
    /// The enclosing frame, for a run of text to find its position in.
    up: ?*Frame = null,
    // Pending text position, consumed by the first run inside this frame.
    tx: ?f64 = null,
    ty: ?f64 = null,
    tdx: f64 = 0,
    tdy: f64 = 0,
    positioned: bool = false,

    /// A frame for contents, starting from here.
    fn inner(frame: *Frame) Frame {
        return .{ .state = frame.state, .matrix = frame.matrix, .clip = frame.clip, .mask = frame.mask, .viewport = frame.viewport, .up = frame };
    }
};

const Seg = struct {
    a: Point,
    b: Point,
    join_prev: bool = false,
    cap_start: bool = true,
    cap_end: bool = true,
};
const Cross = struct { x: f64, dir: i32 };
/// The scanlines an edge might cross, so each looks only at its own.
const Span = struct { first: u32, last: u32, edge: u32 };

/// A rendered pattern tile, in the layer kept for it.
const Tile = struct {
    layer: usize,
    width: usize,
    height: usize,
    /// From canvas pixels to tile pixels.
    inverse: Matrix,
};
const Ink = struct {
    paint: union(enum) { solid: [3]u8, gradient: *const svg_paint.Gradient, tile: Tile },
    alpha: f64,
};
/// What a clip mask was made from. The same clip on the next sibling, as
/// plotting programs write it, finds its mask still there.
const MaskKey = struct { node: u32, matrix: Matrix, clip: Rect, mask: ?u8, stamp: u64 };

const Run = struct {
    start: usize,
    len: usize,
    x: ?f64 = null,
    y: ?f64 = null,
    dx: f64 = 0,
    dy: f64 = 0,
    state: State,
    matrix: Matrix,
    clip: Rect,
    mask: ?u8,
    // Filled in while laying out the chunk.
    ox: f64 = 0,
    oy: f64 = 0,
    width: usize = 0,
};

const Label = struct {
    start: usize,
    len: usize,
    x: i32,
    y: i32,
    color: [3]u8,
    alpha: f32,
    bold: bool,
    italic: bool,
    clip: Rect,
};

/// Reusable SVG renderer. Every buffer it owns keeps its capacity between
/// renders, so a steady stream of diagrams doesn't allocate here after the
/// largest one; only the canvas it draws into may still grow.
pub const Svg = struct {
    pub const max_bytes = xml.max_source_bytes;

    allocator: Allocator,
    doc: xml.Document = .{},
    pixels: std.ArrayList(f32) = .empty, // premultiplied RGBA, cols x rows*2
    coverage: std.ArrayList(f32) = .empty,
    edges: std.ArrayList(Edge) = .empty,
    outline: std.ArrayList(Edge) = .empty,
    segs: std.ArrayList(Seg) = .empty,
    spans: std.ArrayList(Span) = .empty,
    active: std.ArrayList(Span) = .empty,
    crossings: std.ArrayList(Cross) = .empty,
    marks: std.ArrayList(svg_path.Mark) = .empty,
    masks: std.ArrayList(u8) = .empty, // max_masks at most, cols x rows*2 each
    mask_keys: [max_masks]?MaskKey = @splat(null),
    mask_stamps: [max_masks]u64 = @splat(0),
    mask_top: usize = 0,
    stamp: u64 = 0,
    layers: [max_layers]std.ArrayList(f32) = @splat(.empty),
    layer_top: usize = 0,
    /// Drawing something labels can't be part of: they're terminal glyphs,
    /// which no mask or tile can hold.
    glyphless: bool = false,
    gradient: svg_paint.Gradient = .{},
    runs: std.ArrayList(Run) = .empty,
    labels: std.ArrayList(Label) = .empty,
    label_bytes: std.ArrayList(u8) = .empty,
    cols: usize = 0,
    rows: usize = 0,
    ready: bool = false,
    work: u64 = 0,
    shapes: usize = 0,
    text_runs: usize = 0,
    visits: usize = 0,
    level: usize = 0,
    references: [max_references]u32 = undefined,
    reference_count: usize = 0,
    /// Drawing, adding shapes to the mask `sink`, or growing `box`.
    mode: enum { paint, clip, measure } = .paint,
    sink: u8 = 0,
    box: Rect = .nothing,
    /// Canvas pixels per unit of what `measure` works in.
    measure_scale: f64 = 1,

    pub fn init(allocator: Allocator) Svg {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Svg) void {
        self.doc.deinit(self.allocator);
        self.pixels.deinit(self.allocator);
        self.coverage.deinit(self.allocator);
        self.edges.deinit(self.allocator);
        self.outline.deinit(self.allocator);
        self.segs.deinit(self.allocator);
        self.spans.deinit(self.allocator);
        self.active.deinit(self.allocator);
        self.crossings.deinit(self.allocator);
        self.marks.deinit(self.allocator);
        self.masks.deinit(self.allocator);
        for (&self.layers) |*layer| layer.deinit(self.allocator);
        self.runs.deinit(self.allocator);
        self.labels.deinit(self.allocator);
        self.label_bytes.deinit(self.allocator);
    }

    /// Render `source` to fit `size`, preserving aspect unless the SVG asks
    /// otherwise, and return the rows actually used. Nothing from an earlier
    /// or failed render survives: on error, `draw` draws nothing at all.
    pub fn render(self: *Svg, source: []const u8, size: terminal.Size) Error!usize {
        self.ready = false;
        self.cols = 0;
        self.rows = 0;
        self.labels.clearRetainingCapacity();
        self.label_bytes.clearRetainingCapacity();
        self.runs.clearRetainingCapacity();
        return self.renderInner(source, size) catch |err| {
            self.ready = false;
            self.cols = 0;
            self.rows = 0;
            self.labels.clearRetainingCapacity();
            return err;
        };
    }

    fn renderInner(self: *Svg, source: []const u8, size: terminal.Size) Error!usize {
        if (source.len > max_bytes) return error.SvgTooLarge;
        if (size.cols == 0 or size.rows == 0) return 0;
        if (size.cols > 4096 or size.rows > 1024 or size.cols * size.rows > 1 << 20)
            return error.SvgTooLarge;
        self.work = 0;
        self.shapes = 0;
        self.text_runs = 0;
        self.visits = 0;
        self.level = 0;
        self.reference_count = 0;
        self.mode = .paint;
        self.marks.clearRetainingCapacity();
        self.mask_keys = @splat(null);
        self.mask_top = 0;
        self.layer_top = 0;
        self.glyphless = false;

        try self.doc.parse(self.allocator, source);
        const tag = self.doc.tag(0);
        var frame = try self.rootFrame(tag, size);
        if (!frame.state.paint.display_none and try self.effects(0, tag, &frame)) try self.children(0, &frame);
        self.ready = true;
        return self.rows;
    }

    /// Draw the last successful render, clipped to `view`.
    pub fn draw(self: *const Svg, view: canvas.View) !void {
        return self.drawTinted(view, null);
    }

    /// Like `draw`, with near-black pixels in `tint` instead. That's what
    /// a `currentColor` mark rasterizes to, so a caller can give it its
    /// own colour without losing any colours the source did carry.
    pub fn drawTinted(self: *const Svg, view: canvas.View, tint: ?[3]u8) !void {
        if (!self.ready) return;
        const cols = @min(self.cols, view.cols);
        const rows = @min(self.rows, view.rows);
        for (0..rows) |y| for (0..cols) |x| {
            const top = tinted(self.pixelColor(x, 2 * y), tint);
            const bottom = tinted(self.pixelColor(x, 2 * y + 1), tint);
            if (top) |t| {
                if (bottom) |b| {
                    if (std.mem.eql(u8, &t, &b)) {
                        _ = try view.text(x, y, "█", .{ .fg = .{ .rgb = t } });
                    } else {
                        _ = try view.text(x, y, "▀", .{ .fg = .{ .rgb = t }, .bg = .{ .rgb = b } });
                    }
                } else _ = try view.text(x, y, "▀", .{ .fg = .{ .rgb = t } });
            } else if (bottom) |b| {
                _ = try view.text(x, y, "▄", .{ .fg = .{ .rgb = b } });
            }
        };
        for (self.labels.items) |label| try self.drawLabel(view, label);
    }

    /// Draw the last render as a silhouette in `style`, ignoring its colours
    /// and labels, so a black mark stays visible on any terminal background.
    pub fn drawMono(self: *const Svg, view: canvas.View, style: canvas.Style) !void {
        if (!self.ready) return;
        for (0..@min(self.rows, view.rows)) |y| for (0..@min(self.cols, view.cols)) |x| {
            const top = self.pixel(x, 2 * y)[3] >= mono_alpha;
            const bottom = self.pixel(x, 2 * y + 1)[3] >= mono_alpha;
            if (!top and !bottom) continue;
            _ = try view.text(x, y, if (top and bottom) "█" else if (top) "▀" else "▄", style);
        };
    }

    pub const Raster = struct { width: usize, height: usize, rgba: []u8 };

    /// The last render's shapes as straight-alpha RGBA, one pixel per
    /// half-block, for a caller sending real pixels somewhere a canvas
    /// can't go. Labels aren't in it; they only exist as terminal glyphs.
    /// The caller owns `rgba`, and a failed or missing render gives null.
    pub fn toRaster(self: *const Svg, allocator: Allocator) !?Raster {
        if (!self.ready) return null;
        const height = self.rows * 2;
        const rgba = try allocator.alloc(u8, self.cols * height * 4);
        for (0..self.cols * height) |i| {
            const p = self.pixels.items[i * 4 ..][0..4];
            const alpha = std.math.clamp(p[3], 0, 1);
            if (alpha == 0) {
                @memset(rgba[i * 4 ..][0..4], 0);
                continue;
            }
            rgba[i * 4 ..][0..3].* = unpremultiply(p[0..3].*, alpha);
            rgba[i * 4 + 3] = @intFromFloat(@round(alpha * 255));
        }
        return .{ .width = self.cols, .height = height, .rgba = rgba };
    }

    fn tinted(color: ?[3]u8, tint: ?[3]u8) ?[3]u8 {
        const c = color orelse return null;
        if (tint) |t| if (@max(c[0], c[1], c[2]) < 16) return t;
        return c;
    }

    fn pixel(self: *const Svg, x: usize, y: usize) []const f32 {
        return self.pixels.items[(y * self.cols + x) * 4 ..][0..4];
    }

    /// A pixel's shown colour. The terminal has no alpha, so faint or
    /// partial pixels keep their hue instead of blending toward an unknown
    /// background; only negligible coverage disappears.
    fn pixelColor(self: *const Svg, x: usize, y: usize) ?[3]u8 {
        const p = self.pixel(x, y);
        if (p[3] < visible_alpha) return null;
        return unpremultiply(p[0..3].*, p[3]);
    }

    fn drawLabel(self: *const Svg, view: canvas.View, label: Label) !void {
        if (label.y < 0 or label.y >= @as(i32, @intCast(@min(self.rows, view.rows)))) return;
        if (@as(f64, @floatFromInt(label.y * 2 + 2)) <= label.clip.y0 or
            @as(f64, @floatFromInt(label.y * 2)) >= label.clip.y1) return;
        const bytes = self.label_bytes.items[label.start..][0..label.len];
        var i: usize = 0;
        var col = label.x;
        // nextVisible is the canvas's own filter, and View.text applies it
        // again, so a hostile label can't smuggle controls or escapes out.
        while (terminal.nextVisible(bytes, &i)) |g| {
            if (g.width == 0) continue;
            defer col += @intCast(g.width);
            if (col < 0 or col >= @as(i32, @intCast(@min(self.cols, view.cols)))) continue;
            if (@as(f64, @floatFromInt(col)) + 1 <= label.clip.x0 or
                @as(f64, @floatFromInt(col)) >= label.clip.x1) continue;
            const bg = self.cellBackground(@intCast(col), @intCast(label.y), g.width);
            var fg = label.color;
            if (bg) |b| {
                fg = blend(fg, b, label.alpha);
                if (tooClose(fg, b)) fg = if (luminance(b) > 0.5) .{ 0, 0, 0 } else .{ 255, 255, 255 };
            }
            _ = try view.text(@intCast(col), @intCast(label.y), bytes[g.start..][0..g.len], .{
                .fg = .{ .rgb = fg },
                .bg = if (bg) |b| .{ .rgb = b } else .default,
                .bold = label.bold,
                .italic = label.italic,
            });
        }
    }

    /// Solid background from the shapes under a glyph, if any. Averaging the
    /// halves keeps text readable where a stroke crosses it.
    fn cellBackground(self: *const Svg, x: usize, y: usize, width: usize) ?[3]u8 {
        var sum: [4]f32 = @splat(0);
        var count: f32 = 0;
        for (x..@min(x + width, self.cols)) |cx| for (2 * y..2 * y + 2) |cy| {
            const p = self.pixel(cx, cy);
            for (0..4) |k| sum[k] += p[k];
            count += 1;
        };
        if (count == 0 or sum[3] / count < visible_alpha) return null;
        return unpremultiply(.{ sum[0] / count, sum[1] / count, sum[2] / count }, sum[3] / count);
    }

    fn charge(self: *Svg, n: u64) Error!void {
        self.work += n;
        if (self.work > max_work + pixel_work * self.pixels.items.len / 4) return error.SvgTooLarge;
    }

    // --- Root geometry -------------------------------------------------

    fn rootFrame(self: *Svg, tag: xml.Tag, size: terminal.Size) Error!Frame {
        const state = try inherit(.{}, tag, .{ @floatFromInt(size.cols), @floatFromInt(size.rows * 2) });
        const vb: ?Rect = if (tag.get("viewBox")) |raw| try parseViewBox(raw) else null;
        const w = try dimension(tag, "width");
        const h = try dimension(tag, "height");
        const par = try parseAspect(tag.get("preserveAspectRatio"));
        const req: [2]f64 = .{ @floatFromInt(size.cols), @floatFromInt(size.rows * 2) };

        var rows: usize = size.rows;
        var matrix: Matrix = undefined;
        var clip: Rect = undefined;
        var viewport: [2]f64 = undefined;

        if (vb != null and (w == null or h == null)) {
            // Only a viewBox fixes the contents, so the requested box is the
            // viewport: none stretches it, slice fills and clips it, and meet
            // hands back the rows it didn't need rather than padding them.
            const box = vb.?;
            viewport = .{ box.x1 - box.x0, box.y1 - box.y0 };
            if (par.mode == .meet) {
                const s = @min(req[0] / viewport[0], req[1] / viewport[1]);
                rows = rowsFor(viewport[1] * s, size.rows);
                const used: Rect = .{ .x0 = 0, .y0 = 0, .x1 = req[0], .y1 = @floatFromInt(rows * 2) };
                matrix = mapViewBox(box, used, par);
                clip = used;
            } else {
                const full: Rect = .{ .x0 = 0, .y0 = 0, .x1 = req[0], .y1 = req[1] };
                matrix = mapViewBox(box, full, par);
                clip = full;
            }
        } else {
            // A definite viewport keeps its own aspect inside the request;
            // the viewBox, if there is one, maps into that viewport.
            viewport = if (w != null and h != null)
                .{ w.?, h.? }
            else if (vb) |box|
                .{ box.x1 - box.x0, box.y1 - box.y0 }
            else if (w) |v|
                .{ v, v * req[1] / req[0] }
            else if (h) |v|
                .{ v * req[0] / req[1], v }
            else
                req;
            const s = @min(req[0] / viewport[0], req[1] / viewport[1]);
            rows = rowsFor(viewport[1] * s, size.rows);
            const x = alignOffset(req[0] - viewport[0] * s, par.x);
            const y = alignOffset(@as(f64, @floatFromInt(rows * 2)) - viewport[1] * s, par.y);
            clip = .{ .x0 = x, .y0 = y, .x1 = x + viewport[0] * s, .y1 = y + viewport[1] * s };
            if (vb) |box| {
                matrix = mapViewBox(box, clip, par);
                viewport = .{ box.x1 - box.x0, box.y1 - box.y0 };
            } else matrix = .{ .a = s, .d = s, .e = x, .f = y };
        }
        if (tag.property("transform")) |raw|
            matrix = matrix.mul(try parseTransform(raw, viewport, state.font_size));
        if (!matrix.finite()) return error.InvalidSvg;

        self.cols = size.cols;
        self.rows = rows;
        try self.pixels.resize(self.allocator, self.cols * rows * 2 * 4);
        try self.coverage.resize(self.allocator, self.cols * rows * 2);
        @memset(self.pixels.items, 0);
        return .{ .state = state, .matrix = matrix, .clip = clip, .viewport = viewport };
    }

    // --- Elements --------------------------------------------------------

    fn children(self: *Svg, index: u32, frame: *Frame) Error!void {
        var it = self.doc.children(index);
        while (it.next()) |child| try self.visit(child, frame);
    }

    /// Draw one element, wherever it's being drawn from.
    fn visit(self: *Svg, index: u32, parent: *Frame) Error!void {
        const el = self.doc.element(index);
        if (el == .chars) return self.textData(parent, self.doc.nodes.items[index].text);
        if (el.silent()) return;
        self.visits += 1;
        if (self.visits > max_visits or self.level >= max_level) return error.SvgTooLarge;
        self.level += 1;
        defer self.level -= 1;
        const mask_top = self.mask_top;
        defer self.mask_top = mask_top;

        const tag = self.doc.tag(index);
        if (!applies(tag)) return;
        const in_text = parent.kind != .container;
        if (in_text and el != .tspan and el != .a) return error.UnsupportedSvg;
        var frame = parent.inner();
        frame.state = try inherit(parent.state, tag, parent.viewport);
        if (frame.state.paint.display_none) return;
        if (tag.property("transform")) |raw|
            frame.matrix = parent.matrix.mul(try parseTransform(raw, parent.viewport, frame.state.font_size));
        if (!frame.matrix.finite()) return error.InvalidSvg;

        if (in_text) {
            frame.kind = .tspan;
            try textPosition(tag, &frame, false);
            return self.children(index, &frame);
        }
        // A clip is made of shapes, not of groups of them.
        if (self.mode == .clip) switch (el) {
            .g, .a, .svg, .@"switch" => return,
            else => {},
        };
        if (!try self.effects(index, tag, &frame)) return;
        const apart = frame.recolor != null or (frame.blend != .normal and self.layer_top < max_layers);
        if (apart) try self.composited(index, el, tag, &frame) else try self.contents(index, el, tag, &frame);
    }

    fn contents(self: *Svg, index: u32, el: Element, tag: xml.Tag, frame: *Frame) Error!void {
        switch (el) {
            .g, .a => try self.children(index, frame),
            .svg => try self.nestedSvg(index, tag, null, frame),
            .use => try self.instance(index, tag, frame),
            .@"switch" => {
                var it = self.doc.children(index);
                while (it.next()) |child| {
                    const e = self.doc.element(child);
                    // Exporters put a drawable version after one that isn't.
                    if (e == .chars or e.silent() or e == .foreignObject or !applies(self.doc.tag(child))) continue;
                    return self.visit(child, frame);
                }
            },
            .text => {
                if (self.mode == .measure) return;
                if (self.mode == .clip or self.glyphless) return error.UnsupportedSvg;
                frame.kind = .text;
                self.runs.clearRetainingCapacity();
                try textPosition(tag, frame, true);
                try self.children(index, frame);
                try self.finishText();
            },
            .rect, .circle, .ellipse, .line, .polyline, .polygon, .path => {
                try self.shape(tag, el, frame);
                var it = self.doc.children(index);
                while (it.next()) |child| if (!self.doc.element(child).silent()) return error.UnsupportedSvg;
            },
            // image, foreignObject, script, animation, textPath and
            // anything unknown: nothing here fetches or guesses.
            else => return error.UnsupportedSvg,
        }
    }

    /// Draw off to the side, then bring the result back in other colours or
    /// mixed another way. Clips and masks come after filters, so they wait.
    fn composited(self: *Svg, index: u32, el: Element, tag: xml.Tag, frame: *Frame) Error!void {
        const box = self.pixelBox(frame.clip);
        if (box.empty()) return;
        const cells = cellsOf(box);
        const layer = try self.newLayer(cells);
        defer self.layer_top = layer;
        const mask = frame.mask;
        if (frame.recolor != null) frame.mask = null;
        const glyphless = self.glyphless;
        defer self.glyphless = glyphless;
        self.glyphless = glyphless or frame.recolor != null;
        self.swapLayer(layer);
        try self.contents(index, el, tag, frame);
        self.swapLayer(layer);
        try self.charge((cells[1] - cells[0]) * (cells[3] - cells[2]) * @as(u64, if (frame.recolor != null) 40 else 8));
        for (cells[2]..cells[3]) |y| for (cells[0]..cells[1]) |x| {
            const i = y * self.cols + x;
            var c = self.layers[layer].items[i * 4 ..][0..4].*;
            if (frame.recolor) |change| {
                c = change.apply(c);
                if (mask) |m| for (&c) |*v| {
                    v.* *= @as(f32, @floatFromInt(self.masks.items[@as(usize, m) * self.cols * self.rows * 2 + i])) / 255;
                };
            }
            const p = self.pixels.items[i * 4 ..][0..4];
            p.* = frame.blend.over(c, p.*);
        };
    }

    /// Hold `node` as being drawn from, so that needing it again inside is
    /// a cycle. The caller releases it by restoring `reference_count`.
    fn enter(self: *Svg, node: u32) Error!void {
        for (self.references[0..self.reference_count]) |r| if (r == node) return error.InvalidSvg;
        if (self.reference_count == max_references) return error.SvgTooLarge;
        self.references[self.reference_count] = node;
        self.reference_count += 1;
    }

    /// What `<use>` refers to, drawn here in this element's style.
    fn instance(self: *Svg, index: u32, tag: xml.Tag, frame: *Frame) Error!void {
        const href = tag.href() orelse return;
        if (href.len == 0) return;
        if (href[0] != '#') return error.UnsupportedSvg;
        // A browser shows nothing for a missing target either.
        const target = self.doc.find(href[1..]) orelse return;
        if (self.doc.contains(target, index)) return error.InvalidSvg;
        const held = self.reference_count;
        defer self.reference_count = held;
        try self.enter(target);

        const font = frame.state.font_size;
        const x = try attrLength(tag, "x", 0, frame.viewport[0], font);
        const y = try attrLength(tag, "y", 0, frame.viewport[1], font);
        frame.matrix = frame.matrix.mul(.{ .e = x, .f = y });
        frame.state.paint.context = frame.state.paint.sources();
        const el = self.doc.element(target);
        if (el != .symbol and el != .svg) return self.visit(target, frame);

        // These two take their size from here, so they can't be drawn as
        // they stand in the file.
        if (self.mode == .clip) return;
        const own = self.doc.tag(target);
        var inner = frame.inner();
        inner.state = try inherit(frame.state, own, frame.viewport);
        if (inner.state.paint.display_none) return;
        if (own.property("transform")) |raw|
            inner.matrix = inner.matrix.mul(try parseTransform(raw, frame.viewport, font));
        if (!try self.effects(target, own, &inner)) return;
        if (inner.recolor != null) return error.UnsupportedSvg;
        try self.nestedSvg(target, own, tag, &inner);
    }

    /// The contents of an `<svg>` or `<symbol>` in a viewport of its own,
    /// sized by the `<use>` that asked for it if that says.
    fn nestedSvg(self: *Svg, index: u32, tag: xml.Tag, user: ?xml.Tag, frame: *Frame) Error!void {
        const vp = frame.viewport;
        const font = frame.state.font_size;
        var x: f64 = 0;
        var y: f64 = 0;
        var w = vp[0];
        var h = vp[1];
        if (self.doc.element(index) == .svg) {
            x = try attrLength(tag, "x", 0, vp[0], font);
            y = try attrLength(tag, "y", 0, vp[1], font);
        }
        w = try attrLength(tag, "width", w, vp[0], font);
        h = try attrLength(tag, "height", h, vp[1], font);
        if (user) |by| {
            w = try attrLength(by, "width", w, vp[0], font);
            h = try attrLength(by, "height", h, vp[1], font);
        }
        if (w < 0 or h < 0) return error.InvalidSvg;
        if (w < 1e-6 or h < 1e-6) return;
        var matrix = frame.matrix.mul(.{ .e = x, .f = y });
        const box: Rect = .{ .x0 = 0, .y0 = 0, .x1 = w, .y1 = h };
        if (!spills(tag)) try self.clipBox(frame, matrix, box);
        if (tag.get("viewBox")) |raw| {
            const view = try parseViewBox(raw);
            const par = try parseAspect(tag.get("preserveAspectRatio"));
            matrix = matrix.mul(mapViewBox(view, box, par));
            frame.viewport = .{ view.x1 - view.x0, view.y1 - view.y0 };
        } else frame.viewport = .{ w, h };
        if (!matrix.finite()) return error.InvalidSvg;
        frame.matrix = matrix;
        try self.children(index, frame);
    }

    /// The style a definition's contents start from: its own ancestors',
    /// not that of whatever refers to it.
    fn definedState(self: *Svg, node: u32, viewport: [2]f64) Error!State {
        var chain: [xml.max_depth]u32 = undefined;
        var n: usize = 0;
        var at = node;
        while (true) {
            chain[n] = at;
            n += 1;
            if (at == 0) break;
            at = self.doc.nodes.items[at].parent;
        }
        var state: State = .{};
        while (n > 0) {
            n -= 1;
            state = try inherit(state, self.doc.tag(chain[n]), viewport);
            // Where a definition sits is never shown, so hiding or fading
            // that place doesn't touch it.
            if (state.paint.display_none) {
                state.paint.display_none = false;
                state.paint.hidden = false;
            }
            state.paint.opacity = 1;
        }
        return state;
    }

    // --- Clips and masks -------------------------------------------------

    /// Apply this element's clip, mask and filter to its frame. False means
    /// they leave nothing of it to draw.
    fn effects(self: *Svg, index: u32, tag: xml.Tag, frame: *Frame) Error!bool {
        if (self.mode == .measure) return true;
        if (self.mode == .paint) if (tag.property("mix-blend-mode")) |raw| {
            frame.blend = .of(raw);
        };
        if (self.mode == .paint) if (tag.property("filter")) |raw|
            switch (try svg_paint.filter(&self.doc, raw)) {
                .draw => {},
                .hide => return false,
                .recolor => |change| frame.recolor = change,
            };
        if (try self.reference(tag, "clip-path", .clipPath)) |node| {
            try self.clipTo(node, index, frame);
            if (frame.clip.empty()) return false;
        }
        if (self.mode == .paint) if (try self.reference(tag, "mask", .mask)) |node| {
            try self.maskTo(node, index, frame);
            if (frame.clip.empty()) return false;
        };
        return true;
    }

    /// The definition a property names, if it's there and the right kind.
    fn reference(self: *Svg, tag: xml.Tag, key: []const u8, el: Element) Error!?u32 {
        const id = try referenceId(tag.property(key) orelse return null) orelse return null;
        const node = self.doc.definition(id) orelse return null;
        return if (self.doc.element(node) == el) node else null;
    }

    fn clipTo(self: *Svg, node: u32, index: u32, frame: *Frame) Error!void {
        const held = self.reference_count;
        defer self.reference_count = held;
        try self.enter(node);
        const tag = self.doc.tag(node);
        var inner = frame.inner();
        inner.state = try self.definedState(node, frame.viewport);
        if (try self.reference(tag, "clip-path", .clipPath)) |outer| try self.clipTo(outer, index, &inner);
        if (tag.property("transform")) |raw|
            inner.matrix = inner.matrix.mul(try parseTransform(raw, frame.viewport, inner.state.font_size));
        if (try svg_paint.boxUnits(tag.get("clipPathUnits"), false)) {
            const box = try self.measure(index, frame);
            if (box.empty()) {
                frame.clip = .nothing;
                return;
            }
            inner.matrix = inner.matrix.mul(box.unit());
            inner.viewport = .{ 1, 1 };
        }
        if (!inner.matrix.finite()) return error.InvalidSvg;
        if (try self.clipRect(node, &inner)) |box| {
            frame.clip = inner.clip.intersect(box);
            frame.mask = inner.mask;
            return;
        }
        const key: MaskKey = .{
            .node = node,
            .matrix = inner.matrix,
            .clip = inner.clip,
            .mask = inner.mask,
            .stamp = if (inner.mask) |m| self.mask_stamps[m] else 0,
        };
        if (self.mask_top < max_masks) if (self.mask_keys[self.mask_top]) |made| if (std.meta.eql(made, key)) {
            frame.clip = inner.clip.intersect(self.pixelBox(inner.clip));
            frame.mask = @intCast(self.mask_top);
            self.mask_top += 1;
            return;
        };
        const slot = try self.newMask(&inner) orelse {
            frame.clip = .nothing;
            return;
        };
        const mode = self.mode;
        const sink = self.sink;
        self.mode = .clip;
        self.sink = slot;
        try self.children(node, &inner);
        self.mode = mode;
        self.sink = sink;
        self.mask_keys[slot] = key;
        frame.clip = inner.clip;
        frame.mask = slot;
    }

    /// The device box of a clip that's only an upright rectangle, by far
    /// the most common kind and one the rasterizer handles for free.
    fn clipRect(self: *Svg, node: u32, inner: *Frame) Error!?Rect {
        var only: ?u32 = null;
        var it = self.doc.children(node);
        while (it.next()) |child| {
            if (self.doc.element(child).silent()) continue;
            if (only != null or self.doc.element(child) != .rect) return null;
            only = child;
        }
        const tag = self.doc.tag(only orelse return .nothing);
        for ([_][]const u8{ "rx", "ry", "clip-path", "display", "visibility", "requiredExtensions", "requiredFeatures", "systemLanguage" }) |key|
            if (tag.property(key) != null) return null;
        if (inner.state.paint.hidden) return null;
        const state = try inherit(inner.state, tag, inner.viewport);
        var matrix = inner.matrix;
        if (tag.property("transform")) |raw| matrix = matrix.mul(try parseTransform(raw, inner.viewport, state.font_size));
        if (!matrix.finite()) return error.InvalidSvg;
        if (!matrix.upright()) return null;
        const box = try rectBox(tag, inner.viewport, state.font_size);
        return if (box.empty()) .nothing else matrix.bounds(box);
    }

    /// Clip to a box in the coordinates of `matrix`.
    fn clipBox(self: *Svg, frame: *Frame, matrix: Matrix, box: Rect) Error!void {
        if (self.mode == .measure) return;
        if (matrix.upright()) {
            frame.clip = frame.clip.intersect(matrix.bounds(box));
            return;
        }
        const slot = try self.newMask(frame) orelse return;
        self.outline.clearRetainingCapacity();
        const p = box.corners();
        for (0..4) |i| try self.outline.append(self.allocator, .{ .a = p[i], .b = p[(i + 1) % 4] });
        transformEdges(self.outline.items, matrix);
        const mode = self.mode;
        const sink = self.sink;
        self.mode = .clip;
        self.sink = slot;
        try self.raster(self.outline.items, frame, .{ .paint = .{ .solid = @splat(0) }, .alpha = 1 }, false);
        self.mode = mode;
        self.sink = sink;
        frame.mask = slot;
    }

    /// Whole pixels touched by `clip`, within the canvas.
    fn pixelBox(self: *const Svg, clip: Rect) Rect {
        const r = clip.intersect(.{ .x0 = 0, .y0 = 0, .x1 = @floatFromInt(self.cols), .y1 = @floatFromInt(self.rows * 2) });
        return .{ .x0 = @floor(r.x0), .y0 = @floor(r.y0), .x1 = @ceil(r.x1), .y1 = @ceil(r.y1) };
    }

    /// An empty mask over the frame's clip, which shrinks to where the mask
    /// has been cleared. Null when there's nothing there.
    fn newMask(self: *Svg, frame: *Frame) Error!?u8 {
        const region = self.pixelBox(frame.clip);
        if (region.empty()) {
            frame.clip = .nothing;
            return null;
        }
        if (self.mask_top == max_masks) return error.SvgTooLarge;
        const slot = self.mask_top;
        const size = self.cols * self.rows * 2;
        if (self.masks.items.len < (slot + 1) * size) try self.masks.resize(self.allocator, (slot + 1) * size);
        const cells = cellsOf(region);
        try self.charge((cells[1] - cells[0]) * (cells[3] - cells[2]));
        for (cells[2]..cells[3]) |y| @memset(self.masks.items[slot * size + y * self.cols ..][cells[0]..cells[1]], 0);
        self.mask_top += 1;
        self.stamp += 1;
        self.mask_stamps[slot] = self.stamp;
        self.mask_keys[slot] = null;
        frame.clip = frame.clip.intersect(region);
        return @intCast(slot);
    }

    fn maskTo(self: *Svg, node: u32, index: u32, frame: *Frame) Error!void {
        const held = self.reference_count;
        defer self.reference_count = held;
        try self.enter(node);
        const tag = self.doc.tag(node);
        const boxed = try svg_paint.boxUnits(tag.get("maskUnits"), true);
        const inside = try svg_paint.boxUnits(tag.get("maskContentUnits"), false);
        const box = if (boxed or inside) try self.measure(index, frame) else Rect.nothing;
        if ((boxed or inside) and box.empty()) {
            frame.clip = .nothing;
            return;
        }
        var inner = frame.inner();
        inner.mask = null;
        inner.state = try self.definedState(node, frame.viewport);
        const font = inner.state.font_size;
        const vp: [2]f64 = if (boxed) .{ 1, 1 } else frame.viewport;
        const x = try attrLength(tag, "x", -0.1 * vp[0], vp[0], font);
        const y = try attrLength(tag, "y", -0.1 * vp[1], vp[1], font);
        const w = try attrLength(tag, "width", 1.2 * vp[0], vp[0], font);
        const h = try attrLength(tag, "height", 1.2 * vp[1], vp[1], font);
        const place = if (boxed) frame.matrix.mul(box.unit()) else frame.matrix;
        inner.clip = inner.clip.intersect(place.bounds(.{ .x0 = x, .y0 = y, .x1 = x + w, .y1 = y + h }));
        if (inside) {
            inner.matrix = inner.matrix.mul(box.unit());
            inner.viewport = .{ 1, 1 };
        }
        const region = self.pixelBox(inner.clip);
        if (w <= 0 or h <= 0 or region.empty() or !inner.matrix.finite()) {
            frame.clip = .nothing;
            return;
        }
        const layer = try self.newLayer(cellsOf(region));
        defer self.layer_top = layer;
        self.swapLayer(layer);
        const glyphless = self.glyphless;
        self.glyphless = true;
        // A mask or clip on the mask itself works on its contents.
        if (try self.effects(index, tag, &inner)) try self.children(node, &inner);
        self.glyphless = glyphless;
        self.swapLayer(layer);

        const alpha_only = if (tag.property("mask-type")) |v| std.ascii.eqlIgnoreCase(xml.trim(v), "alpha") else false;
        frame.clip = frame.clip.intersect(region);
        const outer = frame.mask;
        const slot = try self.newMask(frame) orelse return;
        const size = self.cols * self.rows * 2;
        const cells = cellsOf(self.pixelBox(frame.clip));
        for (cells[2]..cells[3]) |py| for (cells[0]..cells[1]) |px| {
            const i = py * self.cols + px;
            const p = self.layers[layer].items[i * 4 ..][0..4];
            var v = if (alpha_only) p[3] else 0.2125 * p[0] + 0.7154 * p[1] + 0.0721 * p[2];
            if (outer) |m| v *= @as(f32, @floatFromInt(self.masks.items[m * size + i])) / 255;
            self.masks.items[slot * size + i] = @intFromFloat(@round(std.math.clamp(v, 0, 1) * 255));
        };
        frame.mask = slot;
    }

    /// Clear another canvas over `cells` and return which it is. The caller
    /// gives it back through `layer_top`.
    fn newLayer(self: *Svg, cells: [4]usize) Error!usize {
        if (self.layer_top == max_layers) return error.SvgTooLarge;
        const layer = &self.layers[self.layer_top];
        try layer.resize(self.allocator, self.cols * self.rows * 2 * 4);
        try self.charge((cells[1] - cells[0]) * (cells[3] - cells[2]) * 2);
        for (cells[2]..cells[3]) |y| @memset(layer.items[(y * self.cols + cells[0]) * 4 .. (y * self.cols + cells[1]) * 4], 0);
        self.layer_top += 1;
        return self.layer_top - 1;
    }

    /// Draw on a layer instead of the canvas, or go back.
    fn swapLayer(self: *Svg, layer: usize) void {
        std.mem.swap(std.ArrayList(f32), &self.pixels, &self.layers[layer]);
    }

    /// The box an element's shapes fill, in its own coordinates and before
    /// strokes, clips or anything else that isn't geometry.
    fn measure(self: *Svg, index: u32, frame: *Frame) Error!Rect {
        var inner = frame.inner();
        inner.kind = .container;
        inner.matrix = .{};
        const saved = .{ self.mode, self.box, self.measure_scale };
        self.mode = .measure;
        self.box = .nothing;
        self.measure_scale = frame.matrix.scale();
        const el = self.doc.element(index);
        const tag = self.doc.tag(index);
        switch (el) {
            .rect, .circle, .ellipse, .line, .polyline, .polygon, .path => try self.shape(tag, el, &inner),
            .use => {
                // The drawing this is for may hold the same target.
                const held = .{ self.references, self.reference_count };
                self.reference_count = 0;
                try self.instance(index, tag, &inner);
                self.references, self.reference_count = held;
            },
            else => try self.children(index, &inner),
        }
        const box = self.box;
        self.mode, self.box, self.measure_scale = saved;
        return box;
    }

    // --- Shapes ----------------------------------------------------------

    /// Flatten a shape into `edges`, and its vertices into `marks` if asked.
    /// False when there's nothing of it.
    fn geometry(self: *Svg, tag: xml.Tag, el: Element, frame: *const Frame, marks: ?*std.ArrayList(svg_path.Mark)) Error!bool {
        self.edges.clearRetainingCapacity();
        const gpa = self.allocator;
        const vp = frame.viewport;
        const font = frame.state.font_size;
        const diag = std.math.hypot(vp[0], vp[1]) / std.math.sqrt2;
        const scale = self.pixelScale(frame);

        switch (el) {
            .rect => {
                const box = try rectBox(tag, vp, font);
                const w = box.x1 - box.x0;
                const h = box.y1 - box.y0;
                if (w == 0 or h == 0) return false;
                var rx = try optLength(tag, "rx", vp[0], font);
                var ry = try optLength(tag, "ry", vp[1], font);
                if (rx == null) rx = ry;
                if (ry == null) ry = rx;
                const r = Point{
                    .x = std.math.clamp(rx orelse 0, 0, w / 2),
                    .y = std.math.clamp(ry orelse 0, 0, h / 2),
                };
                if ((rx orelse 0) < 0 or (ry orelse 0) < 0) return error.InvalidSvg;
                try self.roundedRect(box, r, scale);
            },
            .circle, .ellipse => {
                const cx = try attrLength(tag, "cx", 0, vp[0], font);
                const cy = try attrLength(tag, "cy", 0, vp[1], font);
                var rx: f64 = undefined;
                var ry: f64 = undefined;
                if (el == .circle) {
                    rx = try attrLength(tag, "r", 0, diag, font);
                    ry = rx;
                } else {
                    const given_x = try optLength(tag, "rx", vp[0], font);
                    const given_y = try optLength(tag, "ry", vp[1], font);
                    rx = given_x orelse given_y orelse 0;
                    ry = given_y orelse rx;
                }
                if (rx < 0 or ry < 0) return error.InvalidSvg;
                if (rx == 0 or ry == 0) return false;
                try self.ellipse(.{ .x = cx, .y = cy }, rx, ry, segments(@max(rx, ry) * scale));
            },
            .line => {
                const a: Point = .{ .x = try attrLength(tag, "x1", 0, vp[0], font), .y = try attrLength(tag, "y1", 0, vp[1], font) };
                const b: Point = .{ .x = try attrLength(tag, "x2", 0, vp[0], font), .y = try attrLength(tag, "y2", 0, vp[1], font) };
                try self.edges.append(gpa, .{ .a = a, .b = b });
                const d: Point = .{ .x = b.x - a.x, .y = b.y - a.y };
                if (marks) |m| try m.appendSlice(gpa, &.{ .{ .p = a, .out = d }, .{ .p = b, .in = d } });
            },
            .path => {
                const d = tag.get("d") orelse return false;
                const tolerance = if (scale > 0) 0.15 / scale else 0.25;
                try svg_path.path(gpa, &self.edges, marks, d, tolerance);
            },
            else => {
                const points = tag.get("points") orelse return false;
                try svg_path.poly(gpa, &self.edges, marks, points, el == .polygon);
            },
        }
        return self.edges.items.len > 0;
    }

    /// Canvas pixels per user unit, whatever the matrix currently maps to.
    fn pixelScale(self: *const Svg, frame: *const Frame) f64 {
        return frame.matrix.scale() * if (self.mode == .measure) self.measure_scale else 1;
    }

    fn shape(self: *Svg, tag: xml.Tag, el: Element, frame: *Frame) Error!void {
        self.shapes += 1;
        if (self.shapes > max_shapes) return error.SvgTooLarge;
        const state = &frame.state;
        const paint = state.paint;
        if (self.mode != .measure and paint.hidden) return;
        if (self.mode == .paint and paint.opacity <= 0) return;
        if (!try self.geometry(tag, el, frame, null)) return;
        if (self.mode == .measure) {
            for (self.edges.items) |e| {
                self.box.include(frame.matrix.apply(e.a));
                self.box.include(frame.matrix.apply(e.b));
            }
            return self.charge(self.edges.items.len);
        }
        if (self.mode == .clip) {
            try self.placeEdges(frame.matrix);
            return self.raster(self.outline.items, frame, .{ .paint = .{ .solid = @splat(0) }, .alpha = 1 }, state.clip_evenodd);
        }

        var box: Rect = .nothing;
        if (paint.fill_ref != null or paint.stroke_ref != null) for (self.edges.items) |e| {
            box.include(e.a);
            box.include(e.b);
        };
        const sources = paint.sources();
        const layer = self.layer_top;
        defer self.layer_top = layer;
        if (el != .line) if (try self.ink(sources[0], frame, box)) |found| {
            var fill = found;
            fill.alpha *= paint.opacity * paint.fill_opacity;
            if (sources[0].ref == null) fill.alpha = paint.opacity * paint.fill_opacity * paint.fill_alpha;
            // Drawing a tile went through these same buffers.
            if (fill.paint == .tile) _ = try self.geometry(tag, el, frame, null);
            try self.placeEdges(frame.matrix);
            try self.raster(self.outline.items, frame, fill, paint.evenodd);
        };
        const scale = frame.matrix.scale();
        if (paint.stroke_width > 0 and scale > 0) if (try self.ink(sources[1], frame, box)) |found| {
            var stroke = found;
            stroke.alpha *= paint.opacity * paint.stroke_opacity;
            if (sources[1].ref == null) stroke.alpha = paint.opacity * paint.stroke_opacity * paint.stroke_alpha;
            if (stroke.paint == .tile) _ = try self.geometry(tag, el, frame, null);
            self.outline.clearRetainingCapacity();
            // A hairline scaled to a tenth of a pixel still marks a
            // connection, so widen it just enough to survive the grid.
            const width = @max(paint.stroke_width, 0.5 / scale);
            try self.strokeOutline(state, width, scale);
            transformEdges(self.outline.items, frame.matrix);
            try self.raster(self.outline.items, frame, stroke, false);
        };
        switch (el) {
            .line, .polyline, .polygon, .path => try self.markers(tag, el, frame),
            else => {},
        }
    }

    fn placeEdges(self: *Svg, matrix: Matrix) Error!void {
        self.outline.clearRetainingCapacity();
        try self.outline.appendSlice(self.allocator, self.edges.items);
        transformEdges(self.outline.items, matrix);
    }

    // --- Paint servers -----------------------------------------------------

    /// What to paint with, and its own alpha. Null paints nothing.
    fn ink(self: *Svg, source: xml.Paint.Source, frame: *Frame, box: Rect) Error!?Ink {
        if (source.ref) |id| if (self.doc.definition(id)) |node| switch (self.doc.element(node)) {
            .linearGradient, .radialGradient => {
                try self.charge(1024);
                if (try self.gradient.resolve(&self.doc, node, frame.matrix, box, frame.viewport, frame.state.font_size))
                    return .{ .paint = .{ .gradient = &self.gradient }, .alpha = 1 };
            },
            .pattern => if (try self.drawTile(node, frame, box)) |tile| return .{ .paint = .{ .tile = tile }, .alpha = 1 },
            else => {},
        };
        return .{ .paint = .{ .solid = source.color orelse return null }, .alpha = source.alpha };
    }

    /// Draw one tile of a pattern at the size it shows, so filling only has
    /// to look it up. A tile smaller than a pixel comes out as one pixel of
    /// its average colour.
    fn drawTile(self: *Svg, node: u32, frame: *Frame, box: Rect) Error!?Tile {
        const from = try svg_paint.holder(&self.doc, node, false) orelse return null;
        const held = self.reference_count;
        defer self.reference_count = held;
        try self.enter(node);
        const boxed = try svg_paint.boxUnits(try svg_paint.attr(&self.doc, node, "patternUnits"), true);
        const view: ?Rect = if (try svg_paint.attr(&self.doc, node, "viewBox")) |raw| try parseViewBox(raw) else null;
        const inside = view == null and try svg_paint.boxUnits(try svg_paint.attr(&self.doc, node, "patternContentUnits"), false);
        if ((boxed or inside) and box.empty()) return null;
        var inner = frame.inner();
        inner.mask = null;
        inner.state = try self.definedState(from, frame.viewport);
        const font = frame.state.font_size;
        const vp: [2]f64 = if (boxed) .{ 1, 1 } else frame.viewport;
        var area: [4]f64 = undefined;
        for ([_][]const u8{ "x", "y", "width", "height" }, 0..) |key, i| {
            const raw = try svg_paint.attr(&self.doc, node, key);
            area[i] = if (raw) |v| try parseLength(v, vp[i % 2], font, false) else 0;
        }
        var tile: Rect = .{ .x0 = area[0], .y0 = area[1], .x1 = area[0] + area[2], .y1 = area[1] + area[3] };
        if (boxed) tile = box.unit().bounds(tile);
        const w = tile.x1 - tile.x0;
        const h = tile.y1 - tile.y0;
        if (area[2] < 0 or area[3] < 0) return error.InvalidSvg;
        if (w < 1e-9 or h < 1e-9) return null;
        var to = frame.matrix;
        if (try svg_paint.attr(&self.doc, node, "patternTransform")) |raw| to = to.mul(try parseTransform(raw, frame.viewport, font));
        const cols: f64 = @floatFromInt(self.cols);
        const rows: f64 = @floatFromInt(self.rows * 2);
        const tw = std.math.clamp(@round(w * std.math.hypot(to.a, to.b)), 1, cols);
        const th = std.math.clamp(@round(h * std.math.hypot(to.c, to.d)), 1, rows);
        // Contents start at the tile's corner, as every browser has it.
        const shrink: Matrix = .{ .a = tw / w, .d = th / h };
        const back = to.inverse() orelse return null;
        inner.matrix = shrink;
        if (view) |v| {
            const par = try parseAspect(try svg_paint.attr(&self.doc, node, "preserveAspectRatio"));
            inner.matrix = shrink.mul(mapViewBox(v, .{ .x0 = 0, .y0 = 0, .x1 = w, .y1 = h }, par));
            inner.viewport = .{ v.x1 - v.x0, v.y1 - v.y0 };
        } else if (inside) {
            inner.matrix = shrink.mul(.{ .a = box.x1 - box.x0, .d = box.y1 - box.y0 });
            inner.viewport = .{ 1, 1 };
        }
        if (!inner.matrix.finite()) return null;
        inner.clip = .{ .x0 = 0, .y0 = 0, .x1 = tw, .y1 = th };
        const cells = cellsOf(inner.clip);
        const layer = try self.newLayer(cells);
        self.swapLayer(layer);
        const mask_top = self.mask_top;
        const glyphless = self.glyphless;
        self.glyphless = true;
        try self.children(from, &inner);
        self.glyphless = glyphless;
        self.mask_top = mask_top;
        self.swapLayer(layer);
        return .{ .layer = layer, .width = cells[1], .height = cells[3], .inverse = shrink.mul(.{ .e = -tile.x0, .f = -tile.y0 }).mul(back) };
    }

    // --- Markers -----------------------------------------------------------

    fn markers(self: *Svg, tag: xml.Tag, el: Element, frame: *Frame) Error!void {
        const refs = frame.state.markers;
        if (refs[0] == null and refs[1] == null and refs[2] == null) return;
        // Another shape's marks may be waiting below, when this is one of
        // its markers.
        const base = self.marks.items.len;
        defer self.marks.shrinkRetainingCapacity(base);
        _ = try self.geometry(tag, el, frame, &self.marks);
        const end = self.marks.items.len;
        if (end == base) return;
        const ranges = [3][2]usize{ .{ base, base + 1 }, .{ base + 1, @max(base + 1, end - 1) }, .{ end - 1, end } };
        for (refs, ranges, 0..) |ref, range, which| {
            const node = self.doc.definition(ref orelse continue) orelse continue;
            if (self.doc.element(node) != .marker) continue;
            const held = self.reference_count;
            defer self.reference_count = held;
            try self.enter(node);
            const own = self.doc.tag(node);
            var state = try self.definedState(node, frame.viewport);
            state.paint.context = frame.state.paint.sources();
            state.paint.opacity = frame.state.paint.opacity;
            const vp = frame.viewport;
            const font = state.font_size;
            const w = try attrLength(own, "markerWidth", 3, vp[0], font);
            const h = try attrLength(own, "markerHeight", 3, vp[1], font);
            if (w <= 0 or h <= 0) continue;
            const units = xml.trim(own.get("markerUnits") orelse "strokeWidth");
            const size = if (std.mem.eql(u8, units, "userSpaceOnUse")) 1 else frame.state.paint.stroke_width;
            const box: Rect = .{ .x0 = 0, .y0 = 0, .x1 = w, .y1 = h };
            var fit: Matrix = .{};
            var view = [2]f64{ w, h };
            if (own.get("viewBox")) |raw| {
                const v = try parseViewBox(raw);
                fit = mapViewBox(v, box, try parseAspect(own.get("preserveAspectRatio")));
                view = .{ v.x1 - v.x0, v.y1 - v.y0 };
            }
            const ref_point = fit.apply(.{
                .x = try markerRef(own, "refX", view[0], font),
                .y = try markerRef(own, "refY", view[1], font),
            });
            const orient = xml.trim(own.get("orient") orelse "0");
            const auto = std.mem.startsWith(u8, orient, "auto");
            const fixed = if (auto) 0 else try parseAngle(orient);
            for (range[0]..range[1]) |i| {
                const mark = self.marks.items[i];
                var angle = fixed;
                if (auto) angle = bisector(mark);
                if (which == 0 and std.mem.eql(u8, orient, "auto-start-reverse")) angle += std.math.pi;
                var inner = frame.inner();
                inner.state = state;
                inner.viewport = view;
                const place = frame.matrix.mul(.{ .a = @cos(angle) * size, .b = @sin(angle) * size, .c = -@sin(angle) * size, .d = @cos(angle) * size, .e = mark.p.x, .f = mark.p.y })
                    .mul(.{ .e = -ref_point.x, .f = -ref_point.y });
                inner.matrix = place.mul(fit);
                if (!inner.matrix.finite()) return error.InvalidSvg;
                self.visits += 1;
                const mask_top = self.mask_top;
                defer self.mask_top = mask_top;
                if (!spills(own)) try self.clipBox(&inner, place, box);
                if (!inner.clip.empty()) try self.children(node, &inner);
            }
        }
    }

    fn edge(self: *Svg, a: Point, b: Point) Error!void {
        try self.edges.append(self.allocator, .{ .a = a, .b = b });
    }

    fn ellipse(self: *Svg, c: Point, rx: f64, ry: f64, n: usize) Error!void {
        var prev: Point = .{ .x = c.x + rx, .y = c.y };
        for (1..n + 1) |i| {
            const t = 2 * std.math.pi * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n));
            const p: Point = if (i == n) .{ .x = c.x + rx, .y = c.y } else .{ .x = c.x + rx * @cos(t), .y = c.y + ry * @sin(t) };
            try self.edge(prev, p);
            prev = p;
        }
    }

    fn roundedRect(self: *Svg, box: Rect, r: Point, scale: f64) Error!void {
        const x = box.x0;
        const y = box.y0;
        const w = box.x1 - x;
        const h = box.y1 - y;
        if (r.x == 0 or r.y == 0) {
            const p = [_]Point{ .{ .x = x, .y = y }, .{ .x = x + w, .y = y }, .{ .x = x + w, .y = y + h }, .{ .x = x, .y = y + h } };
            for (0..4) |i| try self.edge(p[i], p[(i + 1) % 4]);
            return;
        }
        const n = @max(2, segments(@max(r.x, r.y) * scale) / 4);
        const centers = [_]Point{
            .{ .x = x + w - r.x, .y = y + r.y }, .{ .x = x + w - r.x, .y = y + h - r.y },
            .{ .x = x + r.x, .y = y + h - r.y }, .{ .x = x + r.x, .y = y + r.y },
        };
        var prev: Point = .{ .x = x + r.x, .y = y };
        for (centers, 0..) |c, corner| {
            const start = -std.math.pi / 2.0 + @as(f64, @floatFromInt(corner)) * std.math.pi / 2.0;
            for (0..n + 1) |i| {
                const t = start + std.math.pi / 2.0 * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n));
                const p: Point = .{ .x = c.x + r.x * @cos(t), .y = c.y + r.y * @sin(t) };
                if (p.x != prev.x or p.y != prev.y) try self.edge(prev, p);
                prev = p;
            }
        }
        try self.edge(prev, .{ .x = x + r.x, .y = y });
    }

    // --- Strokes ---------------------------------------------------------

    /// Expand the local edges into filled outline polygons, all wound the
    /// same way, so one nonzero fill unions quads, joins and caps. Doing
    /// this before the transform keeps anisotropic strokes honest.
    fn strokeOutline(self: *Svg, state: *const State, width: f64, scale: f64) Error!void {
        self.segs.clearRetainingCapacity();
        const edges = self.edges.items;
        var i: usize = 0;
        while (i < edges.len) {
            if (edges[i].fill_only) {
                i += 1;
                continue;
            }
            var j = i + 1;
            while (j < edges.len and !edges[j].fill_only and
                edges[j].a.x == edges[j - 1].b.x and edges[j].a.y == edges[j - 1].b.y) j += 1;
            const first_seg = self.segs.items.len;
            try self.dashChain(state, edges[i..j]);
            try self.outlineChain(state, self.segs.items[first_seg..], edges[i].a, edges[j - 1].b, width / 2, scale);
            i = j;
        }
    }

    fn dashChain(self: *Svg, state: *const State, edges: []const Edge) Error!void {
        const pattern = state.dash[0..state.dash_len];
        var total: f64 = 0;
        for (pattern) |v| total += v;
        var index: usize = 0;
        var remain: f64 = std.math.inf(f64);
        if (total > 0) {
            var pos = @mod(state.dash_offset, total);
            while (pos >= pattern[index]) {
                pos -= pattern[index];
                index = (index + 1) % pattern.len;
            }
            remain = pattern[index] - pos;
        }
        var steps: usize = 0;
        for (edges) |e| {
            const dx = e.b.x - e.a.x;
            const dy = e.b.y - e.a.y;
            const len = std.math.hypot(dx, dy);
            if (len == 0) {
                if (index % 2 == 0) try self.addSeg(e.a, e.b);
                continue;
            }
            var t: f64 = 0;
            while (t < len) {
                steps += 1;
                if (steps > 131_072) return error.SvgTooLarge;
                if (remain <= 0) {
                    index = (index + 1) % pattern.len;
                    remain = pattern[index];
                    continue;
                }
                const take = @min(remain, len - t);
                if (index % 2 == 0) {
                    const a: Point = .{ .x = e.a.x + dx * t / len, .y = e.a.y + dy * t / len };
                    const end = t + take;
                    const b: Point = if (end >= len) e.b else .{ .x = e.a.x + dx * end / len, .y = e.a.y + dy * end / len };
                    try self.addSeg(a, b);
                }
                t += take;
                remain -= take;
            }
        }
    }

    fn addSeg(self: *Svg, a: Point, b: Point) Error!void {
        if (self.segs.items.len >= 1 << 17) return error.SvgTooLarge;
        var seg: Seg = .{ .a = a, .b = b };
        if (self.segs.items.len > 0) {
            const prev = &self.segs.items[self.segs.items.len - 1];
            if (prev.b.x == a.x and prev.b.y == a.y and prev.cap_end) {
                // Adjacent in the same chain: dashChain runs per chain, but a
                // chain boundary also lands here, so strokeOutline repairs
                // the first segment's flags before outlining.
                seg.join_prev = true;
                seg.cap_start = false;
                prev.cap_end = false;
            }
        }
        try self.segs.append(self.allocator, seg);
    }

    fn outlineChain(self: *Svg, state: *const State, given: []Seg, start: Point, end: Point, h: f64, scale: f64) Error!void {
        if (given.len == 0) return;
        var segs = given;
        segs[0].join_prev = false;
        segs[0].cap_start = true;
        // A closed chain whose stroke is solid across the seam needs a join
        // there, not two caps.
        const closed = start.x == end.x and start.y == end.y and segs.len > 1 and
            segs[0].a.x == start.x and segs[0].a.y == start.y and
            segs[segs.len - 1].b.x == end.x and segs[segs.len - 1].b.y == end.y;
        if (closed) {
            segs[0].cap_start = false;
            segs[segs.len - 1].cap_end = false;
        }
        for (segs, 0..) |seg, i| {
            try self.outlineSeg(state, seg, h, scale);
            if (seg.join_prev and i > 0) try self.outlineJoin(state, segs[i - 1], seg, h, scale);
        }
        if (closed) try self.outlineJoin(state, segs[segs.len - 1], segs[0], h, scale);
    }

    fn outlineSeg(self: *Svg, state: *const State, seg: Seg, h: f64, scale: f64) Error!void {
        const d = direction(seg.a, seg.b) orelse {
            // A dot: only round and square caps show one.
            if (!seg.cap_start and !seg.cap_end) return;
            switch (state.cap) {
                .butt => {},
                .round => try self.disk(seg.a, h, scale),
                .square => try self.polygon(&.{
                    .{ .x = seg.a.x - h, .y = seg.a.y - h }, .{ .x = seg.a.x + h, .y = seg.a.y - h },
                    .{ .x = seg.a.x + h, .y = seg.a.y + h }, .{ .x = seg.a.x - h, .y = seg.a.y + h },
                }),
            }
            return;
        };
        const n: Point = .{ .x = -d.y * h, .y = d.x * h };
        var a = seg.a;
        var b = seg.b;
        if (state.cap == .square) {
            if (seg.cap_start) a = .{ .x = a.x - d.x * h, .y = a.y - d.y * h };
            if (seg.cap_end) b = .{ .x = b.x + d.x * h, .y = b.y + d.y * h };
        }
        try self.polygon(&.{
            .{ .x = a.x - n.x, .y = a.y - n.y }, .{ .x = b.x - n.x, .y = b.y - n.y },
            .{ .x = b.x + n.x, .y = b.y + n.y }, .{ .x = a.x + n.x, .y = a.y + n.y },
        });
        if (state.cap == .round) {
            if (seg.cap_start) try self.disk(seg.a, h, scale);
            if (seg.cap_end) try self.disk(seg.b, h, scale);
        }
    }

    fn outlineJoin(self: *Svg, state: *const State, prev: Seg, next: Seg, h: f64, scale: f64) Error!void {
        const d1 = direction(prev.a, prev.b) orelse return;
        const d2 = direction(next.a, next.b) orelse return;
        const cross = d1.x * d2.y - d1.y * d2.x;
        if (@abs(cross) < 1e-12) return; // straight, or doubling back under a capless seam
        if (state.join == .round) return self.disk(next.a, h, scale);
        const side: f64 = if (cross > 0) -1 else 1; // outer side of the bend
        const p1: Point = .{ .x = next.a.x - d1.y * h * side, .y = next.a.y + d1.x * h * side };
        const p2: Point = .{ .x = next.a.x - d2.y * h * side, .y = next.a.y + d2.x * h * side };
        if (state.join == .miter) {
            const dot = std.math.clamp(d1.x * d2.x + d1.y * d2.y, -1, 1);
            const ratio = 1 / @sqrt(@max((1 + dot) / 2, 1e-12));
            if (ratio <= state.miter_limit) {
                const m: Point = .{
                    .x = next.a.x + (p1.x + p2.x - 2 * next.a.x) * ratio * ratio / 2,
                    .y = next.a.y + (p1.y + p2.y - 2 * next.a.y) * ratio * ratio / 2,
                };
                return self.polygon(&.{ next.a, p1, m, p2 });
            }
        }
        try self.polygon(&.{ next.a, p1, p2 });
    }

    fn disk(self: *Svg, c: Point, r: f64, scale: f64) Error!void {
        const n = std.math.clamp(segments(r * scale), 8, 32);
        var points: [32]Point = undefined;
        for (0..n) |i| {
            const t = 2 * std.math.pi * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n));
            points[i] = .{ .x = c.x + r * @cos(t), .y = c.y + r * @sin(t) };
        }
        try self.polygon(points[0..n]);
    }

    /// Append a polygon wound positively, whatever order it arrived in.
    fn polygon(self: *Svg, points: []const Point) Error!void {
        if (points.len < 3) return;
        if (self.outline.items.len + points.len > 1 << 19) return error.SvgTooLarge;
        var area: f64 = 0;
        for (points, 0..) |p, i| {
            const q = points[(i + 1) % points.len];
            area += p.x * q.y - q.x * p.y;
        }
        if (area == 0) return;
        for (0..points.len) |i| {
            const a = if (area > 0) points[i] else points[points.len - 1 - i];
            const b = if (area > 0) points[(i + 1) % points.len] else points[(2 * points.len - 2 - i) % points.len];
            try self.outline.append(self.allocator, .{ .a = a, .b = b });
        }
    }

    // --- Rasterization ---------------------------------------------------

    /// Fill `edges`, already in canvas pixels, through the frame's clip and
    /// mask: with `with` onto the canvas, or into the mask being made.
    fn raster(self: *Svg, edges: []const Edge, frame: *const Frame, with: Ink, evenodd: bool) Error!void {
        const clip = frame.clip;
        const a: f32 = @floatCast(std.math.clamp(with.alpha, 0, 1));
        if (edges.len == 0 or a <= 0) return;
        try self.charge(edges.len);
        var bounds: Rect = .nothing;
        for (edges) |e| {
            bounds.include(e.a);
            bounds.include(e.b);
        }
        bounds = bounds.intersect(clip).intersect(.{ .x0 = 0, .y0 = 0, .x1 = @floatFromInt(self.cols), .y1 = @floatFromInt(self.rows * 2) });
        if (bounds.x1 <= bounds.x0 or bounds.y1 <= bounds.y0) return;
        const x0: usize = @intFromFloat(@floor(bounds.x0));
        const x1: usize = @intFromFloat(@ceil(bounds.x1));
        const y0: usize = @intFromFloat(@floor(bounds.y0));
        const y1: usize = @intFromFloat(@ceil(bounds.y1));
        try self.charge(@as(u64, edges.len) * 8 + (x1 - x0) * (y1 - y0));
        for (y0..y1) |y| @memset(self.coverage.items[y * self.cols + x0 .. y * self.cols + x1], 0);

        // Generous by a scanline either way; the real test is below.
        self.spans.clearRetainingCapacity();
        const lines: f64 = @floatFromInt((y1 - y0) * samples);
        for (edges, 0..) |e, i| {
            if (e.a.y == e.b.y) continue;
            const top: f64 = (@min(e.a.y, e.b.y) - @as(f64, @floatFromInt(y0))) * samples;
            const bottom: f64 = (@max(e.a.y, e.b.y) - @as(f64, @floatFromInt(y0))) * samples;
            if (bottom < 0 or top > lines) continue;
            try self.spans.append(self.allocator, .{
                .first = @intFromFloat(@floor(@max(top - 1.5, 0))),
                .last = @intFromFloat(@ceil(@min(bottom + 0.5, lines))),
                .edge = @intCast(i),
            });
        }
        std.mem.sortUnstable(Span, self.spans.items, {}, spanLess);
        self.active.clearRetainingCapacity();
        var next_span: usize = 0;

        for (y0..y1) |y| for (0..samples) |s| {
            const line = (y - y0) * samples + s;
            while (next_span < self.spans.items.len and self.spans.items[next_span].first <= line) : (next_span += 1)
                try self.active.append(self.allocator, self.spans.items[next_span]);
            const sy = @as(f64, @floatFromInt(y)) + (@as(f64, @floatFromInt(s)) + 0.5) / samples;
            if (sy < clip.y0 or sy >= clip.y1) continue;
            self.crossings.clearRetainingCapacity();
            try self.charge(self.active.items.len + 1);
            var k: usize = 0;
            while (k < self.active.items.len) {
                if (self.active.items[k].last < line) {
                    _ = self.active.swapRemove(k);
                    continue;
                }
                const e = edges[self.active.items[k].edge];
                k += 1;
                var dir: i32 = 0;
                if (e.a.y <= sy and e.b.y > sy) dir = 1 else if (e.b.y <= sy and e.a.y > sy) dir = -1 else continue;
                const x = e.a.x + (sy - e.a.y) * (e.b.x - e.a.x) / (e.b.y - e.a.y);
                try self.crossings.append(self.allocator, .{ .x = x, .dir = dir });
            }
            try self.charge(@as(u64, self.crossings.items.len) * 16);
            std.mem.sort(Cross, self.crossings.items, {}, crossLess);
            var winding: i32 = 0;
            var i: usize = 0;
            const crossings = self.crossings.items;
            while (i < crossings.len) {
                const at = crossings[i].x;
                while (i < crossings.len and crossings[i].x == at) : (i += 1) winding += crossings[i].dir;
                if (i >= crossings.len) break;
                const inside = if (evenodd) @mod(winding, 2) != 0 else winding != 0;
                if (!inside) continue;
                const from = @max(at, bounds.x0);
                const to = @min(crossings[i].x, bounds.x1);
                if (to <= from) continue;
                const px0: usize = @intFromFloat(@floor(from));
                const px1: usize = @intFromFloat(@ceil(to));
                try self.charge((px1 - px0) / 8 + 1);
                const row = self.coverage.items[y * self.cols ..][0..self.cols];
                row[px0] += @floatCast((@min(to, @as(f64, @floatFromInt(px0 + 1))) - from) / samples);
                if (px1 - px0 < 2) continue;
                for (row[px0 + 1 .. px1 - 1]) |*c| c.* += 1.0 / @as(f32, samples);
                row[px1 - 1] += @floatCast((to - @as(f64, @floatFromInt(px1 - 1))) / samples);
            }
        };

        const size = self.cols * self.rows * 2;
        const mask: ?[]const u8 = if (frame.mask) |m| self.masks.items[m * size ..][0..size] else null;
        if (self.mode == .clip) {
            const out = self.masks.items[self.sink * size ..][0..size];
            for (y0..y1) |y| for (x0..x1) |x| {
                const i = y * self.cols + x;
                var cov = @min(self.coverage.items[i], 1);
                if (cov <= 0) continue;
                if (mask) |m| cov *= @as(f32, @floatFromInt(m[i])) / 255;
                // Overlapping shapes join; they don't add up past full.
                const old = @as(f32, @floatFromInt(out[i])) / 255;
                out[i] = @intFromFloat(@round((old + cov - old * cov) * 255));
            };
            return;
        }
        var rgb: [3]f32 = undefined;
        if (with.paint == .solid) {
            for (&rgb, with.paint.solid) |*out, c| out.* = @as(f32, @floatFromInt(c)) / 255;
        } else try self.charge((x1 - x0) * (y1 - y0) * @as(u64, if (with.paint == .tile) 12 else 3));
        for (y0..y1) |y| for (x0..x1) |x| {
            const i = y * self.cols + x;
            const cov = @min(self.coverage.items[i], 1);
            if (cov <= 0) continue;
            var sa = cov * a;
            if (mask) |m| sa *= @as(f32, @floatFromInt(m[i])) / 255;
            const px = @as(f64, @floatFromInt(x)) + 0.5;
            const py = @as(f64, @floatFromInt(y)) + 0.5;
            switch (with.paint) {
                .solid => {},
                .gradient => |g| {
                    const c = g.at(px, py);
                    rgb = c[0..3].*;
                    sa *= c[3];
                },
                .tile => |tile| {
                    const c = self.tileColor(tile, px, py);
                    if (c[3] <= 0) continue;
                    for (0..3) |k| rgb[k] = c[k] / c[3];
                    sa *= @min(c[3], 1);
                },
            }
            const p = self.pixels.items[i * 4 ..][0..4];
            for (0..3) |k| p[k] = rgb[k] * sa + p[k] * (1 - sa);
            p[3] = sa + p[3] * (1 - sa);
        };
    }

    /// The premultiplied colour of the repeated tile at a canvas position,
    /// blended between its four nearest pixels.
    fn tileColor(self: *const Svg, tile: Tile, x: f64, y: f64) [4]f32 {
        const p = tile.inverse.apply(.{ .x = x, .y = y });
        const u = wrap(p.x - 0.5, tile.width);
        const v = wrap(p.y - 0.5, tile.height);
        const layer = self.layers[tile.layer].items;
        var out: [4]f32 = @splat(0);
        for (v.at, v.share) |ty, sy| for (u.at, u.share) |tx, sx| {
            for (&out, layer[(ty * self.cols + tx) * 4 ..][0..4]) |*o, c| o.* += c * sx * sy;
        };
        return out;
    }

    fn wrap(v: f64, size: usize) struct { at: [2]usize, share: [2]f32 } {
        const n: f64 = @floatFromInt(size);
        const m = if (std.math.isFinite(v)) @mod(v, n) else 0;
        const first = @min(@as(usize, @intFromFloat(m)), size - 1);
        const part: f32 = @floatCast(std.math.clamp(m - @as(f64, @floatFromInt(first)), 0, 1));
        return .{ .at = .{ first, (first + 1) % size }, .share = .{ 1 - part, part } };
    }

    // --- Text --------------------------------------------------------------

    fn textData(self: *Svg, parent: *Frame, raw: []const u8) Error!void {
        if (raw.len == 0 or parent.kind == .container) return;
        const start = self.label_bytes.items.len;
        try self.decodeText(raw);
        const len = self.label_bytes.items.len - start;
        if (len == 0) return;
        self.text_runs += 1;
        if (self.text_runs > max_labels) return error.SvgTooLarge;

        // A pending position anywhere between <text> and here applies to
        // this run; inner absolutes win, relative shifts add up.
        var run: Run = .{ .start = start, .len = len, .state = parent.state, .matrix = parent.matrix, .clip = parent.clip, .mask = parent.mask };
        var at: ?*Frame = parent;
        while (at) |frame| {
            if (frame.positioned) {
                if (run.x == null) run.x = frame.tx;
                if (run.y == null) run.y = frame.ty;
                run.dx += frame.tdx;
                run.dy += frame.tdy;
                frame.positioned = false;
            }
            at = if (frame.kind == .text) null else frame.up;
        }
        try self.runs.append(self.allocator, run);
    }

    /// Decode entities and collapse whitespace, as SVG text layout does.
    fn decodeText(self: *Svg, raw: []const u8) Error!void {
        var i: usize = 0;
        var space = false;
        while (i < raw.len) {
            var buf: [4]u8 = undefined;
            var bytes: []const u8 = undefined;
            if (raw[i] == '&') {
                if (entity(raw[i..], &buf)) |decoded| {
                    bytes = decoded.bytes;
                    i += decoded.len;
                } else {
                    // CDATA can hold a bare ampersand; normal text can't,
                    // and the XML reader has already rejected bad references.
                    bytes = raw[i..][0..1];
                    i += 1;
                }
            } else {
                const len = std.unicode.utf8ByteSequenceLength(raw[i]) catch 1;
                bytes = raw[i..@min(i + len, raw.len)];
                i += bytes.len;
            }
            if (bytes.len == 1 and (bytes[0] == ' ' or bytes[0] == '\t' or bytes[0] == '\r' or bytes[0] == '\n')) {
                if (!space) try self.textByte(' ');
                space = true;
            } else {
                space = false;
                for (bytes) |b| try self.textByte(b);
            }
        }
    }

    fn textByte(self: *Svg, b: u8) Error!void {
        if (self.label_bytes.items.len >= max_text_bytes) return error.SvgTooLarge;
        try self.label_bytes.append(self.allocator, b);
    }

    /// Lay out one `<text>`: chunks split at absolute positions, the anchor
    /// positions each chunk as a whole, and runs advance by terminal cells.
    fn finishText(self: *Svg) Error!void {
        const runs = self.runs.items;
        defer self.runs.clearRetainingCapacity();
        if (runs.len == 0) return;
        trimRuns(runs, self.label_bytes.items);

        var cursor: Point = .{ .x = 0, .y = 0 };
        var i: usize = 0;
        while (i < runs.len) {
            var j = i + 1;
            while (j < runs.len and runs[j].x == null and runs[j].y == null) j += 1;
            const chunk = runs[i..j];
            const first = chunk[0];
            const placed = first.matrix.apply(.{ .x = first.x orelse 0, .y = first.y orelse 0 });
            if (first.x != null) cursor.x = placed.x;
            if (first.y != null) cursor.y = placed.y;

            var ox: f64 = 0;
            var oy: f64 = 0;
            for (chunk) |*run| {
                const shift = run.matrix.delta(.{ .x = run.dx, .y = run.dy });
                ox += shift.x;
                oy += shift.y;
                run.ox = ox;
                run.oy = oy;
                run.width = terminal.textWidth(self.label_bytes.items[run.start..][0..run.len]);
                ox += @floatFromInt(run.width);
            }
            const factor: f64 = switch (first.state.anchor) {
                .start => 0,
                .middle => 0.5,
                .end => 1,
            };
            const base = cursor.x - factor * ox;
            for (chunk) |run| {
                if (run.len == 0 or run.state.paint.hidden) continue;
                const paint = run.state.paint;
                const sources = paint.sources();
                const filled = try self.textInk(sources[0], run);
                const ink_found = filled orelse try self.textInk(sources[1], run) orelse continue;
                const color = ink_found.paint.solid;
                const alpha = paint.opacity * (if (filled != null) paint.fill_opacity else paint.stroke_opacity) * ink_found.alpha;
                if (alpha <= 0) continue;
                const py = cursor.y + run.oy;
                const row = switch (run.state.baseline) {
                    .alphabetic => @floor((py - 1e-6) / 2),
                    .middle, .hanging => @floor(py / 2),
                };
                if (run.mask) |mask| if (!self.maskShows(mask, base + run.ox + @as(f64, @floatFromInt(run.width)) / 2, row)) continue;
                if (self.labels.items.len >= max_labels) return error.SvgTooLarge;
                try self.labels.append(self.allocator, .{
                    .start = run.start,
                    .len = run.len,
                    .x = clampI32(@round(base + run.ox)),
                    .y = clampI32(row),
                    .color = color,
                    .alpha = @floatCast(std.math.clamp(alpha, 0, 1)),
                    .bold = run.state.bold,
                    .italic = run.state.italic,
                    .clip = run.clip,
                });
            }
            cursor.x = base + ox;
            cursor.y += oy;
            i = j;
        }
    }

    /// One colour for glyphs, which can't carry more: a gradient's average.
    fn textInk(self: *Svg, source: xml.Paint.Source, run: Run) Error!?Ink {
        var frame: Frame = .{ .state = run.state, .matrix = .{}, .clip = run.clip, .viewport = .{ 1, 1 } };
        var out = source;
        if (source.ref) |id| if (self.doc.definition(id)) |node| {
            if (self.doc.element(node) == .pattern) return error.UnsupportedSvg;
            out.color = source.color orelse .{ 0, 0, 0 };
        };
        const found = try self.ink(out, &frame, .{ .x0 = 0, .y0 = 0, .x1 = 1, .y1 = 1 }) orelse return null;
        if (found.paint == .solid) return found;
        const c = self.gradient.average();
        return .{ .paint = .{ .solid = unpremultiply(c[0..3].*, 1) }, .alpha = c[3] };
    }

    /// Whether a mask leaves the middle of a label showing. Glyphs are all
    /// or nothing, so that decides for the whole of it.
    fn maskShows(self: *const Svg, mask: u8, x: f64, row: f64) bool {
        const cols: f64 = @floatFromInt(self.cols);
        const rows: f64 = @floatFromInt(self.rows);
        if (!(x >= 0 and x < cols and row >= 0 and row < rows)) return true; // off the canvas anyway
        const i = @as(usize, @intFromFloat(row)) * 2 * self.cols + @as(usize, @intFromFloat(x));
        return self.masks.items[@as(usize, mask) * self.cols * self.rows * 2 + i] >= 64;
    }
};

// --- Shared helpers ------------------------------------------------------

fn isOneOf(name: []const u8, names: []const []const u8) bool {
    for (names) |n| if (std.mem.eql(u8, name, n)) return true;
    return false;
}

fn spanLess(_: void, a: Span, b: Span) bool {
    return a.first < b.first;
}

/// The columns and rows of a box already on whole pixels.
fn cellsOf(r: Rect) [4]usize {
    return .{ @intFromFloat(r.x0), @intFromFloat(r.x1), @intFromFloat(r.y0), @intFromFloat(r.y1) };
}

/// Which way a marker faces: along the path, or halfway round a corner.
fn bisector(mark: svg_path.Mark) f64 {
    const zero: Point = .{ .x = 0, .y = 0 };
    const in = direction(zero, mark.in) orelse direction(zero, mark.out) orelse return 0;
    const out = direction(zero, mark.out) orelse in;
    const sum: Point = .{ .x = in.x + out.x, .y = in.y + out.y };
    // Doubling straight back has no middle; a quarter turn is as good.
    if (@abs(sum.x) + @abs(sum.y) < 1e-9) return std.math.atan2(in.x, -in.y);
    return std.math.atan2(sum.y, sum.x);
}

fn crossLess(_: void, a: Cross, b: Cross) bool {
    return a.x < b.x;
}

fn direction(a: Point, b: Point) ?Point {
    const dx = b.x - a.x;
    const dy = b.y - a.y;
    const len = std.math.hypot(dx, dy);
    if (len == 0 or !std.math.isFinite(len)) return null;
    return .{ .x = dx / len, .y = dy / len };
}

fn segments(radius_pixels: f64) usize {
    if (!std.math.isFinite(radius_pixels)) return 160;
    const n = @ceil(8 * @sqrt(@max(radius_pixels, 0)));
    return @intFromFloat(std.math.clamp(n, 12, 160));
}

fn transformEdges(edges: []Edge, matrix: Matrix) void {
    for (edges) |*e| {
        // Clamping far-away geometry keeps scanline arithmetic finite; at
        // this distance the distortion is far below a pixel.
        inline for (.{ &e.a, &e.b }) |p| {
            const q = matrix.apply(p.*);
            p.* = .{
                .x = if (std.math.isFinite(q.x)) std.math.clamp(q.x, -1e7, 1e7) else 1e7,
                .y = if (std.math.isFinite(q.y)) std.math.clamp(q.y, -1e7, 1e7) else 1e7,
            };
        }
    }
}

fn unpremultiply(rgb: [3]f32, alpha: f32) [3]u8 {
    var out: [3]u8 = undefined;
    for (0..3) |k| out[k] = @intFromFloat(@round(std.math.clamp(rgb[k] / alpha, 0, 1) * 255));
    return out;
}

fn blend(fg: [3]u8, bg: [3]u8, alpha: f32) [3]u8 {
    var out: [3]u8 = undefined;
    for (0..3) |k| {
        const v = @as(f32, @floatFromInt(fg[k])) * alpha + @as(f32, @floatFromInt(bg[k])) * (1 - alpha);
        out[k] = @intFromFloat(@round(std.math.clamp(v, 0, 255)));
    }
    return out;
}

fn luminance(c: [3]u8) f32 {
    return (0.299 * @as(f32, @floatFromInt(c[0])) + 0.587 * @as(f32, @floatFromInt(c[1])) +
        0.114 * @as(f32, @floatFromInt(c[2]))) / 255;
}

fn tooClose(a: [3]u8, b: [3]u8) bool {
    var dist: f32 = 0;
    for (0..3) |k| {
        const d = (@as(f32, @floatFromInt(a[k])) - @as(f32, @floatFromInt(b[k]))) / 255;
        dist += d * d;
    }
    return dist < 0.12 and @abs(luminance(a) - luminance(b)) < 0.25;
}

fn clampI32(v: f64) i32 {
    if (!std.math.isFinite(v)) return 100_000;
    return @intFromFloat(std.math.clamp(v, -100_000, 100_000));
}

fn trimRuns(runs: []Run, bytes: []const u8) void {
    for (runs) |*run| {
        while (run.len > 0 and bytes[run.start] == ' ') {
            run.start += 1;
            run.len -= 1;
        }
        if (run.len > 0) break;
    }
    var i = runs.len;
    while (i > 0) {
        i -= 1;
        while (runs[i].len > 0 and bytes[runs[i].start + runs[i].len - 1] == ' ') runs[i].len -= 1;
        if (runs[i].len > 0) break;
    }
}

fn entity(raw: []const u8, buf: *[4]u8) ?struct { bytes: []const u8, len: usize } {
    const semi = std.mem.indexOfScalar(u8, raw, ';') orelse return null;
    if (semi > 12) return null;
    const ref = raw[1..semi];
    const named = .{ .{ "amp", "&" }, .{ "lt", "<" }, .{ "gt", ">" }, .{ "quot", "\"" }, .{ "apos", "'" } };
    inline for (named) |n| if (std.mem.eql(u8, ref, n[0])) {
        buf[0] = n[1][0];
        return .{ .bytes = buf[0..1], .len = semi + 1 };
    };
    if (ref.len < 2 or ref[0] != '#') return null;
    var digits = ref[1..];
    var base: u8 = 10;
    if (digits[0] == 'x') {
        base = 16;
        digits = digits[1..];
    }
    const cp = std.fmt.parseInt(u21, digits, base) catch return null;
    const len = std.unicode.utf8Encode(cp, buf) catch return null;
    return .{ .bytes = buf[0..len], .len = semi + 1 };
}

// --- Attribute parsing ----------------------------------------------------

const Aspect = struct {
    mode: enum { none, meet, slice } = .meet,
    x: u2 = 1,
    y: u2 = 1,
};

fn parseAspect(raw: ?[]const u8) Error!Aspect {
    var out: Aspect = .{};
    var it = std.mem.tokenizeAny(u8, raw orelse return out, " \t\r\n");
    var token = it.next() orelse return out;
    if (std.mem.eql(u8, token, "defer")) token = it.next() orelse return error.InvalidSvg;
    if (std.mem.eql(u8, token, "none")) {
        out.mode = .none;
    } else {
        if (token.len != 8 or token[0] != 'x' or token[4] != 'Y') return error.InvalidSvg;
        out.x = try alignIndex(token[1..4]);
        out.y = try alignIndex(token[5..8]);
        if (it.next()) |mode| {
            if (std.mem.eql(u8, mode, "meet")) out.mode = .meet else if (std.mem.eql(u8, mode, "slice")) out.mode = .slice else return error.InvalidSvg;
        }
    }
    if (it.next() != null) return error.InvalidSvg;
    return out;
}

fn alignIndex(s: []const u8) Error!u2 {
    if (std.mem.eql(u8, s, "Min")) return 0;
    if (std.mem.eql(u8, s, "Mid")) return 1;
    if (std.mem.eql(u8, s, "Max")) return 2;
    return error.InvalidSvg;
}

fn alignOffset(extra: f64, align_at: u2) f64 {
    return extra * @as(f64, @floatFromInt(align_at)) / 2;
}

fn rowsFor(pixels: f64, limit: usize) usize {
    if (!std.math.isFinite(pixels)) return limit;
    const rows: usize = @intFromFloat(std.math.clamp(@ceil((pixels - 1e-9) / 2), 1, @as(f64, @floatFromInt(limit))));
    return rows;
}

fn mapViewBox(box: Rect, into: Rect, par: Aspect) Matrix {
    const bw = box.x1 - box.x0;
    const bh = box.y1 - box.y0;
    const w = into.x1 - into.x0;
    const h = into.y1 - into.y0;
    var sx = w / bw;
    var sy = h / bh;
    switch (par.mode) {
        .none => {},
        .meet => {
            const s = @min(sx, sy);
            sx = s;
            sy = s;
        },
        .slice => {
            const s = @max(sx, sy);
            sx = s;
            sy = s;
        },
    }
    const x = into.x0 + if (par.mode == .none) 0 else alignOffset(w - bw * sx, par.x);
    const y = into.y0 + if (par.mode == .none) 0 else alignOffset(h - bh * sy, par.y);
    return .{ .a = sx, .d = sy, .e = x - box.x0 * sx, .f = y - box.y0 * sy };
}

fn parseViewBox(raw: []const u8) Error!Rect {
    var rest = raw;
    var v: [4]f64 = undefined;
    for (0..4) |i| v[i] = try svg_path.number(&rest);
    if (std.mem.trim(u8, rest, " \t\r\n,").len != 0 or v[2] < 1e-6 or v[3] < 1e-6) return error.InvalidSvg;
    return .{ .x0 = v[0], .y0 = v[1], .x1 = v[0] + v[2], .y1 = v[1] + v[3] };
}

/// Root width/height: percentages and `auto` leave the size to the caller.
fn dimension(tag: xml.Tag, key: []const u8) Error!?f64 {
    const raw = std.mem.trim(u8, tag.property(key) orelse return null, " \t\r\n");
    if (std.ascii.eqlIgnoreCase(raw, "auto")) return null;
    if (std.mem.endsWith(u8, raw, "%")) {
        _ = try parseLength(raw, 100, 16, false);
        return null;
    }
    const v = try parseLength(raw, 0, 16, false);
    if (v < 1e-6) return error.InvalidSvg;
    return v;
}

fn attrLength(tag: xml.Tag, key: []const u8, default: f64, ref: f64, font: f64) Error!f64 {
    return (try optLength(tag, key, ref, font)) orelse default;
}

fn optLength(tag: xml.Tag, key: []const u8, ref: f64, font: f64) Error!?f64 {
    const raw = tag.property(key) orelse return null;
    if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, raw, " \t\r\n"), "auto")) return null;
    return try parseLength(raw, ref, font, false);
}

/// The id a property refers to, or null for `none` and other keywords.
fn referenceId(raw: []const u8) Error!?[]const u8 {
    const v = xml.trim(raw);
    if (v.len == 0) return null;
    for ([_][]const u8{ "none", "inherit", "initial", "unset" }) |word| if (std.ascii.eqlIgnoreCase(v, word)) return null;
    const url = try xml.parseUrl(v) orelse return error.UnsupportedSvg; // a CSS shape
    return url.id;
}

/// Whether an element that normally clips its contents says not to.
fn spills(tag: xml.Tag) bool {
    const v = xml.trim(tag.property("overflow") orelse return false);
    return std.ascii.eqlIgnoreCase(v, "visible") or std.ascii.eqlIgnoreCase(v, "auto");
}

/// The conditions `<switch>` picks by, which count outside one too. No
/// extension is understood here, foreign objects can't be drawn, and the
/// language is English.
fn applies(tag: xml.Tag) bool {
    if (tag.get("requiredExtensions")) |v| if (xml.trim(v).len > 0) return false;
    if (tag.get("requiredFeatures")) |v| if (std.mem.indexOf(u8, v, "#Extensibility") != null) return false;
    var languages = std.mem.tokenizeAny(u8, tag.get("systemLanguage") orelse return true, ", \t\r\n");
    while (languages.next()) |l| if (std.ascii.eqlIgnoreCase(l, "en") or std.ascii.startsWithIgnoreCase(l, "en-")) return true;
    return false;
}

fn rectBox(tag: xml.Tag, vp: [2]f64, font: f64) Error!Rect {
    const x = try attrLength(tag, "x", 0, vp[0], font);
    const y = try attrLength(tag, "y", 0, vp[1], font);
    const w = try attrLength(tag, "width", 0, vp[0], font);
    const h = try attrLength(tag, "height", 0, vp[1], font);
    if (w < 0 or h < 0) return error.InvalidSvg;
    return .{ .x0 = x, .y0 = y, .x1 = x + w, .y1 = y + h };
}

fn markerRef(tag: xml.Tag, key: []const u8, size: f64, font: f64) Error!f64 {
    const v = xml.trim(tag.get(key) orelse return 0);
    if (std.mem.eql(u8, v, "left") or std.mem.eql(u8, v, "top")) return 0;
    if (std.mem.eql(u8, v, "center")) return size / 2;
    if (std.mem.eql(u8, v, "right") or std.mem.eql(u8, v, "bottom")) return size;
    return parseLength(v, size, font, false);
}

fn parseAngle(raw: []const u8) Error!f64 {
    var rest = raw;
    const v = try svg_path.number(&rest);
    const units = .{ .{ "", std.math.pi / 180.0 }, .{ "deg", std.math.pi / 180.0 }, .{ "rad", 1.0 }, .{ "grad", std.math.pi / 200.0 }, .{ "turn", 2 * std.math.pi } };
    inline for (units) |u| if (std.ascii.eqlIgnoreCase(xml.trim(rest), u[0])) return v * u[1];
    return error.InvalidSvg;
}

fn textPosition(tag: xml.Tag, frame: *Frame, is_text: bool) Error!void {
    const vp = frame.viewport;
    const font = frame.state.font_size;
    frame.positioned = true;
    if (tag.property("x")) |raw| frame.tx = try parseLength(raw, vp[0], font, true) else if (is_text) {
        frame.tx = 0;
    }
    if (tag.property("y")) |raw| frame.ty = try parseLength(raw, vp[1], font, true) else if (is_text) {
        frame.ty = 0;
    }
    if (tag.property("dx")) |raw| frame.tdx = try parseLength(raw, vp[0], font, true);
    if (tag.property("dy")) |raw| frame.tdy = try parseLength(raw, vp[1], font, true);
}

/// Inherit colour through `svg_xml.Paint`, plus the text and stroke state
/// that layer deliberately doesn't own.
fn inherit(parent: State, tag: xml.Tag, viewport: [2]f64) Error!State {
    var out = parent;
    const diag = std.math.hypot(viewport[0], viewport[1]) / std.math.sqrt2;

    // The font size first, since the rest can be in terms of it.
    if (tag.property("font-size")) |raw| {
        const v = std.mem.trim(u8, raw, " \t\r\n");
        const keywords = .{ .{ "xx-small", 9.0 }, .{ "x-small", 10.0 }, .{ "small", 13.0 }, .{ "medium", 16.0 }, .{ "large", 18.0 }, .{ "x-large", 24.0 }, .{ "xx-large", 32.0 } };
        var found = false;
        inline for (keywords) |k| if (std.ascii.eqlIgnoreCase(v, k[0])) {
            out.font_size = k[1];
            found = true;
        };
        if (!found) {
            if (std.ascii.eqlIgnoreCase(v, "smaller")) out.font_size = parent.font_size / 1.2 else if (std.ascii.eqlIgnoreCase(v, "larger")) out.font_size = parent.font_size * 1.2 else out.font_size = try parseLength(v, parent.font_size, parent.font_size, false);
        }
        if (out.font_size <= 0) return error.InvalidSvg;
    }
    out.paint = try parent.paint.inherit(tag, .{ .ref = diag, .font = out.font_size });
    if (tag.property("clip-rule")) |raw| {
        const v = xml.trim(raw);
        if (std.ascii.eqlIgnoreCase(v, "evenodd")) out.clip_evenodd = true else if (std.ascii.eqlIgnoreCase(v, "nonzero")) out.clip_evenodd = false;
    }
    for ([_][]const u8{ "marker-start", "marker-mid", "marker-end" }, &out.markers) |key, *ref| {
        const raw = tag.property(key) orelse tag.property("marker") orelse continue;
        if (!std.ascii.eqlIgnoreCase(xml.trim(raw), "inherit")) ref.* = try referenceId(raw);
    }
    if (tag.property("text-anchor")) |raw| {
        const v = std.mem.trim(u8, raw, " \t\r\n");
        if (std.ascii.eqlIgnoreCase(v, "start")) out.anchor = .start else if (std.ascii.eqlIgnoreCase(v, "middle")) out.anchor = .middle else if (std.ascii.eqlIgnoreCase(v, "end")) out.anchor = .end else if (!std.ascii.eqlIgnoreCase(v, "inherit")) return error.InvalidSvg;
    }
    const baseline = tag.property("dominant-baseline") orelse tag.property("alignment-baseline");
    if (baseline) |raw| {
        const v = std.mem.trim(u8, raw, " \t\r\n");
        if (isOneOf(v, &.{ "middle", "central", "center" })) out.baseline = .middle else if (isOneOf(v, &.{ "hanging", "text-before-edge", "before-edge" })) out.baseline = .hanging else if (isOneOf(v, &.{ "auto", "alphabetic", "baseline", "ideographic", "text-after-edge", "after-edge", "mathematical", "use-script", "no-change", "reset-size", "inherit" })) out.baseline = .alphabetic else return error.InvalidSvg;
    }
    if (tag.property("font-weight")) |raw| {
        const v = std.mem.trim(u8, raw, " \t\r\n");
        if (std.ascii.eqlIgnoreCase(v, "bold") or std.ascii.eqlIgnoreCase(v, "bolder")) out.bold = true else if (std.ascii.eqlIgnoreCase(v, "normal") or std.ascii.eqlIgnoreCase(v, "lighter")) out.bold = false else if (!std.ascii.eqlIgnoreCase(v, "inherit")) {
            const n = std.fmt.parseInt(u32, v, 10) catch return error.InvalidSvg;
            if (n < 1 or n > 1000) return error.InvalidSvg;
            out.bold = n >= 600;
        }
    }
    if (tag.property("font-style")) |raw| {
        const v = std.mem.trim(u8, raw, " \t\r\n");
        if (std.mem.startsWith(u8, v, "italic") or std.mem.startsWith(u8, v, "oblique")) out.italic = true else if (std.ascii.eqlIgnoreCase(v, "normal")) out.italic = false else if (!std.ascii.eqlIgnoreCase(v, "inherit")) return error.InvalidSvg;
    }
    if (tag.property("stroke-linecap")) |raw| {
        const v = std.mem.trim(u8, raw, " \t\r\n");
        if (std.ascii.eqlIgnoreCase(v, "butt")) out.cap = .butt else if (std.ascii.eqlIgnoreCase(v, "round")) out.cap = .round else if (std.ascii.eqlIgnoreCase(v, "square")) out.cap = .square else if (!std.ascii.eqlIgnoreCase(v, "inherit")) return error.InvalidSvg;
    }
    if (tag.property("stroke-linejoin")) |raw| {
        const v = std.mem.trim(u8, raw, " \t\r\n");
        if (std.ascii.eqlIgnoreCase(v, "miter") or std.ascii.eqlIgnoreCase(v, "miter-clip") or std.ascii.eqlIgnoreCase(v, "arcs")) out.join = .miter else if (std.ascii.eqlIgnoreCase(v, "round")) out.join = .round else if (std.ascii.eqlIgnoreCase(v, "bevel")) out.join = .bevel else if (!std.ascii.eqlIgnoreCase(v, "inherit")) return error.InvalidSvg;
    }
    if (tag.property("stroke-miterlimit")) |raw| {
        var rest = std.mem.trim(u8, raw, " \t\r\n");
        out.miter_limit = try svg_path.number(&rest);
        if (std.mem.trim(u8, rest, " \t\r\n").len != 0) return error.InvalidSvg;
        if (out.miter_limit < 1) out.miter_limit = parent.miter_limit; // out of range, so ignored
    }
    if (tag.property("stroke-dasharray")) |raw| {
        var rest = std.mem.trim(u8, raw, " \t\r\n");
        out.dash_len = 0;
        if (!std.ascii.eqlIgnoreCase(rest, "none") and !std.ascii.eqlIgnoreCase(rest, "inherit")) {
            var count: usize = 0;
            while (true) {
                rest = std.mem.trimStart(u8, rest, " \t\r\n,");
                if (rest.len == 0) break;
                var end: usize = 0;
                while (end < rest.len and !isSep(rest[end])) end += 1;
                if (count >= 16) return error.SvgTooLarge;
                const v = try parseLength(rest[0..end], diag, out.font_size, false);
                if (v < 0) return error.InvalidSvg;
                out.dash[count] = v;
                count += 1;
                rest = rest[end..];
            }
            if (count == 0) return error.InvalidSvg;
            if (count % 2 == 1) {
                @memcpy(out.dash[count..][0..count], out.dash[0..count]);
                count *= 2;
            }
            var any = false;
            for (out.dash[0..count]) |v| any = any or v > 0;
            out.dash_len = if (any) @intCast(count) else 0;
        } else if (std.ascii.eqlIgnoreCase(rest, "inherit")) out.dash_len = parent.dash_len;
    }
    if (tag.property("stroke-dashoffset")) |raw|
        out.dash_offset = try parseLength(raw, diag, out.font_size, false);
    return out;
}

fn isSep(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r' or c == '\n' or c == ',';
}

// --- Tests -----------------------------------------------------------------

const testing = std.testing;

fn drawn(svg: *const Svg, cols: usize, rows: usize) !std.Io.Writer.Allocating {
    var screen = canvas.Canvas.init(testing.allocator);
    defer screen.deinit();
    const view = try screen.begin(.{ .cols = cols, .rows = rows });
    try svg.draw(view);
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    errdefer out.deinit();
    try screen.write(&out.writer);
    return out;
}

test "geometry, alpha, antialiasing and transparency" {
    var svg = Svg.init(testing.allocator);
    defer svg.deinit();
    const rows = try svg.render(
        \\<svg viewBox="0 0 10 10"><rect width="10" height="10" fill="#fff"/>
        \\<rect x="0.5" width="4.5" height="10" fill="red" opacity="0.5"/>
        \\<circle cx="8" cy="8" r="1.5" fill="#00f"/></svg>
    , .{ .cols = 10, .rows = 5 });
    try testing.expectEqual(@as(usize, 5), rows);
    // Half-covered, half-opaque red over white; then full half-opacity red.
    try testing.expectEqual([3]u8{ 255, 191, 191 }, svg.pixelColor(0, 0).?);
    try testing.expectEqual([3]u8{ 255, 128, 128 }, svg.pixelColor(2, 0).?);
    try testing.expectEqual([3]u8{ 0, 0, 255 }, svg.pixelColor(8, 8).?);
    // The circle's edge blends rather than snapping to either colour.
    const edge = svg.pixelColor(6, 8).?;
    try testing.expect(edge[0] > 0 and edge[0] < 255 and edge[2] == 255);

    _ = try svg.render(
        "<svg viewBox=\"0 0 4 4\"><rect width=\"2\" height=\"2\" fill=\"#f00\"/></svg>",
        .{ .cols = 4, .rows = 2 },
    );
    try testing.expect(svg.pixelColor(3, 0) == null);
    var out = try drawn(&svg, 4, 2);
    defer out.deinit();
    try testing.expectEqualStrings("\x1b[38;2;255;0;0m██\x1b[0m\n", out.written());
}

test "a raster carries straight alpha and transparency" {
    var svg = Svg.init(testing.allocator);
    defer svg.deinit();
    try testing.expect((try svg.toRaster(testing.allocator)) == null);
    _ = try svg.render(
        "<svg viewBox=\"0 0 2 2\"><rect width=\"1\" height=\"2\" fill=\"#f00\" opacity=\"0.5\"/></svg>",
        .{ .cols = 2, .rows = 1 },
    );
    const raster = (try svg.toRaster(testing.allocator)).?;
    defer testing.allocator.free(raster.rgba);
    try testing.expectEqual(@as(usize, 2), raster.width);
    try testing.expectEqual(@as(usize, 2), raster.height);
    // Half-opaque red keeps its hue in RGB and its coverage in alpha;
    // the uncovered column stays fully transparent.
    try testing.expectEqualSlices(u8, &.{ 255, 0, 0, 128, 0, 0, 0, 0 }, raster.rgba[0..8]);
}

test "aspect modes, alignment and transforms" {
    var svg = Svg.init(testing.allocator);
    defer svg.deinit();
    // Wide diagrams hand rows back; a viewBox origin and group transform
    // land the square in the middle.
    try testing.expectEqual(@as(usize, 3), try svg.render(
        \\<svg viewBox="10 20 40 10"><g transform="translate(20 20) scale(2)">
        \\<rect width="5" height="5" fill="#0a0"/></g></svg>
    , .{ .cols = 20, .rows = 20 }));
    try testing.expect(svg.pixelColor(4, 0) == null and svg.pixelColor(5, 0) != null);
    // Tall ones centre themselves in the columns.
    try testing.expectEqual(@as(usize, 5), try svg.render(
        "<svg viewBox=\"0 0 10 20\" preserveAspectRatio=\"xMidYMid meet\"><rect width=\"10\" height=\"20\" fill=\"#00f\"/></svg>",
        .{ .cols = 20, .rows = 5 },
    ));
    try testing.expect(svg.pixelColor(6, 0) == null and svg.pixelColor(13, 0) == null);
    try testing.expect(svg.pixelColor(7, 0) != null and svg.pixelColor(12, 0) != null);
    // Slice fills the box and clips; none stretches to it.
    try testing.expectEqual(@as(usize, 2), try svg.render(
        \\<svg viewBox="0 0 10 10" preserveAspectRatio="xMidYMid slice">
        \\<rect width="10" height="10" fill="#00f"/><rect height="3" width="10" fill="#f00"/></svg>
    , .{ .cols = 10, .rows = 2 }));
    try testing.expectEqual([3]u8{ 0, 0, 255 }, svg.pixelColor(5, 0).?); // red band clipped away
    _ = try svg.render(
        "<svg width=\"100\" height=\"50\"><rect width=\"100\" height=\"50\" fill=\"#000\"/></svg>",
        .{ .cols = 20, .rows = 20 },
    );
    try testing.expectEqual(@as(usize, 5), svg.rows);
    try testing.expectEqual(@as(usize, 2), try svg.render(
        "<svg viewBox=\"0 0 10 10\" preserveAspectRatio=\"none\"><rect width=\"10\" height=\"10\" fill=\"#000\"/></svg>",
        .{ .cols = 10, .rows = 2 },
    ));
    try testing.expect(svg.pixelColor(9, 3) != null);
    // Rotation about a centre.
    _ = try svg.render(
        "<svg viewBox=\"0 0 10 10\"><g transform=\"rotate(90 5 5)\"><rect width=\"2\" height=\"10\" fill=\"#000\"/></g></svg>",
        .{ .cols = 10, .rows = 5 },
    );
    try testing.expect(svg.pixelColor(5, 0) != null and svg.pixelColor(5, 5) == null);
}

test "paths, fill rules, strokes and dashes" {
    var svg = Svg.init(testing.allocator);
    defer svg.deinit();
    _ = try svg.render(
        \\<svg viewBox="0 0 20 10">
        \\<path d="M1 1H9V9H1Z M3 3H7V7H3Z" fill="#000" fill-rule="evenodd"/>
        \\<path d="M11 5 C13 0 17 0 19 5" fill="none" stroke="#f00" stroke-width="1"/>
        \\<line x1="11" y1="8.5" x2="19" y2="8.5" stroke="#00f" stroke-dasharray="2 2"/>
        \\<polygon points="11,9 13,9 12,10" fill="#0f0"/></svg>
    , .{ .cols = 20, .rows = 5 });
    try testing.expect(svg.pixelColor(1, 1) != null);
    try testing.expect(svg.pixelColor(5, 5) == null); // evenodd hole
    try testing.expect(svg.pixelColor(15, 1) != null); // curve apex
    try testing.expect(svg.pixelColor(11, 8) != null and svg.pixelColor(14, 8) == null); // dash gap
    // Joins bending both ways get mitered, not left as gaps (or crashes).
    _ = try svg.render(
        "<svg viewBox=\"0 0 10 10\"><path d=\"M1 8 L5 8 L5 2 L9 2\" fill=\"none\" stroke=\"#000\" stroke-width=\"2\"/></svg>",
        .{ .cols = 10, .rows = 5 },
    );
    try testing.expect(svg.pixelColor(5, 8) != null and svg.pixelColor(5, 1) != null);
    // Nonzero keeps the same-direction inner square filled.
    _ = try svg.render(
        "<svg viewBox=\"0 0 10 10\"><path d=\"M1 1H9V9H1Z M3 3H7V7H3Z\" fill=\"#000\"/></svg>",
        .{ .cols = 10, .rows = 5 },
    );
    try testing.expect(svg.pixelColor(5, 5) != null);
    // Rounded rects, ellipses and inherited paint.
    _ = try svg.render(
        \\<svg viewBox="0 0 10 10"><g fill="#123456"><rect width="10" height="10" rx="4"/>
        \\<ellipse cx="5" cy="5" rx="3" ry="2" fill="#fff"/></g></svg>
    , .{ .cols = 10, .rows = 5 });
    try testing.expect(svg.pixelColor(0, 0) == null);
    try testing.expectEqual([3]u8{ 0x12, 0x34, 0x56 }, svg.pixelColor(5, 0).?);
    try testing.expectEqual([3]u8{ 255, 255, 255 }, svg.pixelColor(5, 5).?);
}

test "labels anchor, decode, and stay readable" {
    var svg = Svg.init(testing.allocator);
    defer svg.deinit();
    const rows = try svg.render(
        \\<svg viewBox="0 0 20 10"><title>ignored</title><defs><path id="x" d="M0 0H1"/></defs>
        \\<rect width="20" height="10" fill="#000"/>
        \\<text x="10" y="5" text-anchor="middle" fill="#000">a &amp; <tspan font-weight="bold">b&#x7f;</tspan></text>
        \\<text x="20" y="10" text-anchor="end" fill="#fff">end</text></svg>
    , .{ .cols = 20, .rows = 5 });
    var out = try drawn(&svg, 20, rows);
    defer out.deinit();
    const text = out.written();
    try testing.expect(std.mem.indexOf(u8, text, "&") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\x7f") == null); // View.text filter
    // Black label on a black shape flips to white on black.
    try testing.expect(std.mem.indexOf(u8, text, "38;2;255;255;255;48;2;0;0;0") != null);
    try testing.expect(std.mem.indexOf(u8, text, "end") != null);
    // Middle anchor: five visible cells centred on column 10 start at 8
    // (the dropped DEL takes no cell), baseline y=5 sits in row 2.
    try testing.expectEqual(@as(usize, 3), svg.labels.items.len);
    try testing.expectEqual(@as(i32, 8), svg.labels.items[0].x);
    try testing.expectEqual(@as(i32, 2), svg.labels.items[0].y);
    try testing.expect(svg.labels.items[1].bold);
    try testing.expectEqual(@as(i32, 17), svg.labels.items[2].x);
}

fn expectPixels(source: []const u8, expected: []const struct { usize, usize, ?[3]u8 }) !void {
    var svg = Svg.init(testing.allocator);
    defer svg.deinit();
    _ = try svg.render(source, .{ .cols = 40, .rows = 10 });
    for (expected) |e| {
        const got = svg.pixelColor(e[0], e[1]);
        const same = if (e[2]) |want| if (got) |have| for (want, have) |a, b| {
            if (@max(a, b) - @min(a, b) > 4) break false;
        } else true else false else got == null;
        if (!same) {
            std.debug.print("at {d},{d}: {any}, not {any}\n", .{ e[0], e[1], got, e[2] });
            return error.TestExpectedEqual;
        }
    }
}

const test_red: [3]u8 = .{ 255, 0, 0 };
const test_blue: [3]u8 = .{ 0, 0, 255 };

test "use, symbols and nested viewports" {
    // Forward references, a symbol's own box and clip, and style handed in.
    try expectPixels(
        \\<svg viewBox="0 0 40 20"><use href="#late" x="2" y="2" fill="red"/>
        \\<use xmlns:xlink="http://www.w3.org/1999/xlink" xlink:href="#s" x="20" width="10" height="10" color="blue"/>
        \\<svg x="30" y="10" width="50%" height="5"><rect width="4" height="20" fill="red"/></svg>
        \\<defs><g id="late"><rect width="4" height="4"/><rect x="6" width="4" height="4" fill="blue"/></g></defs>
        \\<symbol id="s" viewBox="0 0 2 2"><rect x="1" width="5" height="1" fill="currentColor"/></symbol>
        \\<use href="#missing"/></svg>
    , &.{
        .{ 3, 3, test_red },   .{ 9, 3, test_blue },  .{ 1, 1, null },
        .{ 22, 2, null },      .{ 27, 2, test_blue }, .{ 32, 2, null },
        .{ 31, 12, test_red }, .{ 31, 16, null },
    });
}

test "stylesheets, gradients, clips, masks, patterns and markers" {
    try expectPixels(
        \\<svg viewBox="0 0 40 20"><style>.a{fill:red} rect.b{fill:url(#g)} #c{clip-path:url(#k)} .gone{display:none}</style>
        \\<linearGradient id="g"><stop offset=".5" stop-color="red"/><stop offset=".5" stop-color="blue"/></linearGradient>
        \\<clipPath id="k" clipPathUnits="objectBoundingBox"><circle cx=".5" cy=".5" r=".5"/></clipPath>
        \\<rect class="a" width="8" height="8" fill="blue"/><rect class="b" x="10" width="8" height="8"/>
        \\<g id="c" fill="blue"><rect x="20" width="4" height="8"/><rect x="24" width="4" height="8"/></g>
        \\<foreignObject class="gone"/></svg>
    , &.{ .{ 4, 4, test_red }, .{ 11, 4, test_red }, .{ 16, 4, test_blue }, .{ 20, 0, null }, .{ 24, 4, test_blue }, .{ 27, 7, null } });

    try expectPixels(
        \\<svg viewBox="0 0 40 20"><mask id="m"><rect width="4" height="8" fill="#fff"/><rect x="4" width="4" height="8" fill="#000"/></mask>
        \\<pattern id="p" width="4" height="4" patternUnits="userSpaceOnUse"><rect width="2" height="4" fill="red"/><rect x="2" width="2" height="4" fill="blue"/></pattern>
        \\<marker id="a" markerWidth="2" markerHeight="2" refX="1" refY="1" orient="auto"><rect width="1" height="2" fill="red"/><rect x="1" width="1" height="2" fill="context-stroke"/></marker>
        \\<rect width="8" height="8" fill="red" mask="url(#m)"/><rect x="10" width="8" height="8" fill="url(#p)"/>
        \\<path d="M24 2V14" stroke="blue" stroke-width="2" style="marker-end:url(#a)"/>
        \\<g style="mix-blend-mode:multiply"><rect x="10" y="4" width="2" height="4" fill="blue"/></g></svg>
    , &.{
        .{ 2, 4, test_red },   .{ 6, 4, null },       .{ 10, 1, test_blue },  .{ 12, 1, test_red },
        .{ 14, 2, test_blue }, .{ 22, 13, test_red }, .{ 22, 15, test_blue }, .{ 22, 8, null },
        .{ 10, 6, test_blue },
    });
    // Paint order leaves blue multiplied by blue; over red it goes black.
    try expectPixels(
        \\<svg viewBox="0 0 40 20"><rect width="40" height="20" fill="red"/><rect width="9" height="9" fill="blue" style="mix-blend-mode:multiply"/>
        \\<filter id="s"><feGaussianBlur in="SourceAlpha"/></filter><rect x="20" width="9" height="9" filter="url(#s)"/>
        \\<switch><foreignObject/><rect y="12" width="9" height="8" systemLanguage="fr"/><rect y="12" width="9" height="8" fill="blue"/><rect width="40" height="20"/></switch></svg>
    , &.{ .{ 4, 4, .{ 0, 0, 0 } }, .{ 24, 4, test_red }, .{ 4, 15, test_blue }, .{ 30, 15, test_red } });
}

test "reuse is bounded and cycles end" {
    var svg = Svg.init(testing.allocator);
    defer svg.deinit();
    var bomb: std.Io.Writer.Allocating = .init(testing.allocator);
    defer bomb.deinit();
    try bomb.writer.writeAll("<svg viewBox='0 0 9 9'><g id='a0'><rect width='1' height='1'/></g>");
    for (1..25) |i| {
        try bomb.writer.print("<g id='a{d}'>", .{i});
        for (0..8) |_| try bomb.writer.print("<use href='#a{d}'/>", .{i - 1});
        try bomb.writer.writeAll("</g>");
    }
    try bomb.writer.writeAll("</svg>");
    try testing.expectError(error.SvgTooLarge, svg.render(bomb.written(), .{ .cols = 40, .rows = 10 }));

    const cycles = [_][]const u8{
        "<g id='a'><use href='#b'/></g><g id='b'><use href='#a'/></g>",
        "<clipPath id='a'><rect width='9' height='9' rx='1' clip-path='url(#a)'/></clipPath><rect width='9' height='9' clip-path='url(#a)'/>",
        "<mask id='a'><rect width='9' height='9' mask='url(#a)'/></mask><rect width='9' height='9' mask='url(#a)'/>",
        "<pattern id='a' width='1' height='1'><rect width='9' height='9' fill='url(#a)'/></pattern><rect width='9' height='9' fill='url(#a)'/>",
        "<marker id='a'><path d='M0 0H9' marker-end='url(#a)'/></marker><path d='M0 0H9' marker-end='url(#a)'/>",
    };
    for (cycles) |body| {
        const source = try std.fmt.allocPrint(testing.allocator, "<svg viewBox='0 0 9 9'>{s}</svg>", .{body});
        defer testing.allocator.free(source);
        try testing.expectError(error.InvalidSvg, svg.render(source, .{ .cols = 40, .rows = 10 }));
    }
    // Still usable after all of that.
    _ = try svg.render("<svg viewBox='0 0 9 9'><rect width='9' height='9'/></svg>", .{ .cols = 40, .rows = 10 });
    try testing.expectEqual([3]u8{ 0, 0, 0 }, svg.pixelColor(20, 9).?);
}

test "hostile and unsupported input leaves nothing drawable" {
    var svg = Svg.init(testing.allocator);
    defer svg.deinit();
    _ = try svg.render("<svg viewBox=\"0 0 4 4\"><rect width=\"4\" height=\"4\"/></svg>", .{ .cols = 4, .rows = 2 });

    const bad = [_]struct { []const u8, Error }{
        .{ "", error.InvalidSvg },
        .{ "<svg><g></svg>", error.InvalidSvg },
        .{ "<svg/><svg/>", error.InvalidSvg },
        .{ "<html/>", error.InvalidSvg },
        .{ "<svg viewBox=\"0 0 0 4\"/>", error.InvalidSvg },
        .{ "<svg viewBox=\"0 0 1e-300 1e-300\"/>", error.InvalidSvg },
        .{ "<svg width=\"1e-300\" height=\"1e-300\"/>", error.InvalidSvg },
        .{ "<svg><g transform=\"spin(1)\"/></svg>", error.InvalidSvg },
        .{ "<svg><image href=\"https://example.com/x.png\"/></svg>", error.UnsupportedSvg },
        .{ "<svg><use href=\"icons.svg#x\"/></svg>", error.UnsupportedSvg },
        .{ "<svg><g id=\"x\"><use href=\"#x\"/></g></svg>", error.InvalidSvg },
        .{ "<svg><foreignObject/></svg>", error.UnsupportedSvg },
        .{ "<svg><script>1</script></svg>", error.UnsupportedSvg },
        .{ "<svg><rect width=\"1\" height=\"1\" fill=\"url(x.svg#g)\"/></svg>", error.UnsupportedSvg },
        .{ "<svg><rect width=\"1\" height=\"1\" clip-path=\"circle(5px)\"/></svg>", error.UnsupportedSvg },
        .{ "<svg><rect width=\"1\" height=\"1\" filter=\"invert(1)\"/></svg>", error.UnsupportedSvg },
    };
    for (bad) |case| {
        // Start each case from a good render, so leftovers would show.
        _ = try svg.render("<svg viewBox=\"0 0 4 4\"><rect width=\"4\" height=\"4\"/><text x=\"0\" y=\"2\">hi</text></svg>", .{ .cols = 4, .rows = 2 });
        try testing.expectError(case[1], svg.render(case[0], .{ .cols = 4, .rows = 2 }));
        var out = try drawn(&svg, 4, 2);
        defer out.deinit();
        try testing.expectEqualStrings("\n", out.written());
    }
    try testing.expectError(error.SvgTooLarge, svg.render("<svg/>", .{ .cols = 100_000, .rows = 20 }));

    const huge = try testing.allocator.alloc(u8, Svg.max_bytes + 1);
    defer testing.allocator.free(huge);
    @memset(huge, ' ');
    try testing.expectError(error.SvgTooLarge, svg.render(huge, .{ .cols = 4, .rows = 2 }));

    var deep: std.Io.Writer.Allocating = .init(testing.allocator);
    defer deep.deinit();
    try deep.writer.writeAll("<svg>");
    for (0..200) |_| try deep.writer.writeAll("<g>");
    try testing.expectError(error.SvgTooLarge, svg.render(deep.written(), .{ .cols = 4, .rows = 2 }));

    var busy: std.Io.Writer.Allocating = .init(testing.allocator);
    defer busy.deinit();
    try busy.writer.writeAll("<svg viewBox=\"0 0 100 100\">");
    for (0..4000) |_| try busy.writer.writeAll("<path d=\"M0 0L100 100\" stroke=\"#000\" stroke-dasharray=\"0.01 0.01\"/>");
    try busy.writer.writeAll("</svg>");
    try testing.expectError(error.SvgTooLarge, svg.render(busy.written(), .{ .cols = 100, .rows = 50 }));
}

test "steady-state renders reuse their buffers" {
    var svg = Svg.init(testing.allocator);
    defer svg.deinit();
    const source = "<svg viewBox=\"0 0 20 10\"><style>circle{stroke-width:2;clip-path:url(#c)}</style><clipPath id=\"c\"><ellipse rx=\"9\" ry=\"9\"/></clipPath><circle cx=\"5\" cy=\"5\" r=\"4\" fill=\"#f00\" stroke=\"#000\"/><text x=\"12\" y=\"6\">label</text></svg>";
    _ = try svg.render(source, .{ .cols = 20, .rows = 5 });
    const pixels = svg.pixels.items.ptr;
    const edges = svg.edges.capacity;
    const labels = svg.label_bytes.items.ptr;
    const masks = svg.masks.items.ptr;
    const nodes = svg.doc.nodes.items.ptr;
    _ = try svg.render(source, .{ .cols = 20, .rows = 5 });
    try testing.expectEqual(pixels, svg.pixels.items.ptr);
    try testing.expectEqual(edges, svg.edges.capacity);
    try testing.expectEqual(labels, svg.label_bytes.items.ptr);
    try testing.expectEqual(masks, svg.masks.items.ptr);
    try testing.expectEqual(nodes, svg.doc.nodes.items.ptr);
}
