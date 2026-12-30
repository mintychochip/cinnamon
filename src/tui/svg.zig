//! A bounded static SVG renderer for terminal diagrams.
//!
//! The renderer accepts ordinary shapes, paths, groups and text, then
//! rasterizes them into half-block pixels: one pixel per column and two
//! per row. Fills and strokes get exact horizontal coverage at four
//! vertical samples per pixel, so colours already on the canvas blend
//! cleanly at their edges. Transparency stays transparent, which means
//! the caller's terminal background shows through untouched cells.
//!
//! This isn't a browser. Definitions, stylesheets, gradients, markers,
//! clips, masks, filters, images, `<use>`, foreign objects, scripts and
//! animation aren't rendered; visible unsupported constructs return
//! `error.UnsupportedSvg` where silently dropping them would misrepresent
//! the diagram, letting the caller fall back to source. Text uses the
//! terminal's own glyphs at cell size rather than the requested font, and
//! labels draw last so diagram strokes can't make them unreadable. Group
//! opacity compounds into each child rather than isolating the group.

const std = @import("std");
const canvas = @import("canvas.zig");
const terminal = @import("terminal.zig");
const xml = @import("svg_xml.zig");
const svg_path = @import("svg_path.zig");

const Allocator = std.mem.Allocator;
const Error = xml.Error;
const Point = svg_path.Point;
const Edge = svg_path.Edge;

const max_depth = 64;
const max_shapes = 16_384;
const max_labels = 4_096;
const max_text_bytes = 256 << 10;
/// One budget covers edge scans, intersections and touched pixels. A
/// normal 20-row diagram uses a tiny fraction of it; pathological paths
/// hit it long before they can monopolize a frame.
const max_work: u64 = 64 << 20;
const samples = 4; // vertical samples per half-block pixel
const visible_alpha: f32 = 0.15;
const mono_alpha: f32 = 0.45; // no shades to soften an edge, so round it

const Rect = struct {
    x0: f64,
    y0: f64,
    x1: f64,
    y1: f64,

    fn intersect(a: Rect, b: Rect) Rect {
        return .{
            .x0 = @max(a.x0, b.x0),
            .y0 = @max(a.y0, b.y0),
            .x1 = @min(a.x1, b.x1),
            .y1 = @min(a.y1, b.y1),
        };
    }
};

/// Affine transform; `a b` / `c d` follow SVG's matrix(a,b,c,d,e,f).
const Matrix = struct {
    a: f64 = 1,
    b: f64 = 0,
    c: f64 = 0,
    d: f64 = 1,
    e: f64 = 0,
    f: f64 = 0,

    fn mul(m: Matrix, n: Matrix) Matrix {
        return .{
            .a = m.a * n.a + m.c * n.b,
            .b = m.b * n.a + m.d * n.b,
            .c = m.a * n.c + m.c * n.d,
            .d = m.b * n.c + m.d * n.d,
            .e = m.a * n.e + m.c * n.f + m.e,
            .f = m.b * n.e + m.d * n.f + m.f,
        };
    }

    fn apply(m: Matrix, p: Point) Point {
        return .{ .x = m.a * p.x + m.c * p.y + m.e, .y = m.b * p.x + m.d * p.y + m.f };
    }

    fn delta(m: Matrix, p: Point) Point {
        return .{ .x = m.a * p.x + m.c * p.y, .y = m.b * p.x + m.d * p.y };
    }

    fn scale(m: Matrix) f64 {
        return @max(std.math.hypot(m.a, m.b), std.math.hypot(m.c, m.d));
    }

    fn finite(m: Matrix) bool {
        inline for (.{ m.a, m.b, m.c, m.d, m.e, m.f }) |v|
            if (!std.math.isFinite(v)) return false;
        return true;
    }
};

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
};

const Kind = enum { container, leaf, text, tspan, skipped };
const Frame = struct {
    name: []const u8,
    kind: Kind,
    state: State,
    matrix: Matrix,
    clip: Rect,
    viewport: [2]f64,
    // Pending text position, consumed by the first run inside this frame.
    tx: ?f64 = null,
    ty: ?f64 = null,
    tdx: f64 = 0,
    tdy: f64 = 0,
    positioned: bool = false,
};

const Seg = struct {
    a: Point,
    b: Point,
    join_prev: bool = false,
    cap_start: bool = true,
    cap_end: bool = true,
};
const Cross = struct { x: f64, dir: i32 };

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
    pixels: std.ArrayList(f32) = .empty, // premultiplied RGBA, cols x rows*2
    coverage: std.ArrayList(f32) = .empty,
    edges: std.ArrayList(Edge) = .empty,
    outline: std.ArrayList(Edge) = .empty,
    segs: std.ArrayList(Seg) = .empty,
    crossings: std.ArrayList(Cross) = .empty,
    runs: std.ArrayList(Run) = .empty,
    labels: std.ArrayList(Label) = .empty,
    label_bytes: std.ArrayList(u8) = .empty,
    cols: usize = 0,
    rows: usize = 0,
    ready: bool = false,
    work: u64 = 0,
    shapes: usize = 0,
    text_runs: usize = 0,

    pub fn init(allocator: Allocator) Svg {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Svg) void {
        self.pixels.deinit(self.allocator);
        self.coverage.deinit(self.allocator);
        self.edges.deinit(self.allocator);
        self.outline.deinit(self.allocator);
        self.segs.deinit(self.allocator);
        self.crossings.deinit(self.allocator);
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

        var reader = xml.Reader{ .rest = source };
        var stack: [max_depth]Frame = undefined;
        var depth: usize = 0;
        var seen_root = false;

        while (try reader.next()) |tag| {
            // Character data belongs to the element that's still open.
            if (depth > 0) try self.textData(stack[0..depth], tag.text);
            const name = localName(tag.name);

            if (tag.kind == .close) {
                if (depth == 0 or !std.mem.eql(u8, stack[depth - 1].name, tag.name))
                    return error.InvalidSvg;
                depth -= 1;
                if (stack[depth].kind == .text) try self.finishText();
                continue;
            }
            if (depth == 0) {
                if (seen_root or !std.mem.eql(u8, name, "svg")) return error.InvalidSvg;
                seen_root = true;
                const frame = try self.rootFrame(tag, size);
                if (tag.kind == .open) {
                    stack[0] = frame;
                    depth = 1;
                }
                continue;
            }
            if (depth >= max_depth) return error.SvgTooLarge;
            const parent = stack[depth - 1];
            const frame = try self.element(tag, name, parent) orelse continue;
            if (tag.kind == .open) {
                stack[depth] = frame;
                depth += 1;
            }
        }
        if (!seen_root or depth != 0) return error.InvalidSvg;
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
        if (self.work > max_work) return error.SvgTooLarge;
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
        return .{ .name = tag.name, .kind = .container, .state = state, .matrix = matrix, .clip = clip, .viewport = viewport };
    }

    // --- Elements --------------------------------------------------------

    /// Handle one element, returning the frame to push if it stays open.
    fn element(self: *Svg, tag: xml.Tag, name: []const u8, parent: Frame) Error!?Frame {
        const skipped = .{ "title", "desc", "defs", "metadata", "style", "symbol", "clipPath", "mask", "pattern", "linearGradient", "radialGradient", "filter", "marker", "view", "color-profile", "cursor", "font" };
        if (parent.kind == .skipped or isOneOf(name, &skipped)) {
            var frame = parent;
            frame.name = tag.name;
            frame.kind = .skipped;
            return frame;
        }
        if (parent.kind == .leaf) return error.UnsupportedSvg;

        const in_text = parent.kind == .text or parent.kind == .tspan;
        if (in_text and !isOneOf(name, &.{ "tspan", "a" })) return error.UnsupportedSvg;

        var frame = parent;
        frame.name = tag.name;
        frame.tx = null;
        frame.ty = null;
        frame.tdx = 0;
        frame.tdy = 0;
        frame.positioned = false;

        if (std.mem.eql(u8, name, "svg") and !in_text) {
            try self.nestedSvg(tag, &frame);
            frame.kind = .container;
            return frame;
        }
        frame.state = try inherit(parent.state, tag, parent.viewport);
        if (tag.property("transform")) |raw|
            frame.matrix = parent.matrix.mul(try parseTransform(raw, parent.viewport, frame.state.font_size));
        if (!frame.matrix.finite()) return error.InvalidSvg;

        if (isOneOf(name, &.{ "g", "a" }) and !in_text) {
            frame.kind = .container;
        } else if (std.mem.eql(u8, name, "text") and !in_text) {
            frame.kind = .text;
            self.runs.clearRetainingCapacity();
            try textPosition(tag, &frame, true);
        } else if (isOneOf(name, &.{ "tspan", "a" }) and in_text) {
            frame.kind = .tspan;
            try textPosition(tag, &frame, false);
        } else if (isOneOf(name, &.{ "rect", "circle", "ellipse", "line", "polyline", "polygon", "path" })) {
            frame.kind = .leaf;
            try self.shape(tag, name, frame);
        } else {
            // image, use, foreignObject, script, animation, textPath and
            // anything unknown: nothing here fetches or guesses.
            return error.UnsupportedSvg;
        }
        return frame;
    }

    fn nestedSvg(self: *Svg, tag: xml.Tag, frame: *Frame) Error!void {
        _ = self;
        const vp = frame.viewport;
        frame.state = try inherit(frame.state, tag, vp);
        const font = frame.state.font_size;
        const x = try attrLength(tag, "x", 0, vp[0], font);
        const y = try attrLength(tag, "y", 0, vp[1], font);
        const w = try attrLength(tag, "width", vp[0], vp[0], font);
        const h = try attrLength(tag, "height", vp[1], vp[1], font);
        if (w < 1e-6 or h < 1e-6) return error.InvalidSvg;
        var matrix = frame.matrix;
        if (tag.property("transform")) |raw|
            matrix = matrix.mul(try parseTransform(raw, vp, font));
        matrix = matrix.mul(.{ .e = x, .f = y });
        // Clip to the box's bounds; a rotated box gets its bounding rect.
        var clip: Rect = .{ .x0 = 1e30, .y0 = 1e30, .x1 = -1e30, .y1 = -1e30 };
        for ([_]Point{ .{ .x = 0, .y = 0 }, .{ .x = w, .y = 0 }, .{ .x = 0, .y = h }, .{ .x = w, .y = h } }) |corner| {
            const p = matrix.apply(corner);
            clip.x0 = @min(clip.x0, p.x);
            clip.y0 = @min(clip.y0, p.y);
            clip.x1 = @max(clip.x1, p.x);
            clip.y1 = @max(clip.y1, p.y);
        }
        frame.clip = frame.clip.intersect(clip);
        if (tag.get("viewBox")) |raw| {
            const box = try parseViewBox(raw);
            const par = try parseAspect(tag.get("preserveAspectRatio"));
            matrix = matrix.mul(mapViewBox(box, .{ .x0 = 0, .y0 = 0, .x1 = w, .y1 = h }, par));
            frame.viewport = .{ box.x1 - box.x0, box.y1 - box.y0 };
        } else frame.viewport = .{ w, h };
        if (!matrix.finite()) return error.InvalidSvg;
        frame.matrix = matrix;
    }

    // --- Shapes ----------------------------------------------------------

    fn shape(self: *Svg, tag: xml.Tag, name: []const u8, frame: Frame) Error!void {
        self.shapes += 1;
        if (self.shapes > max_shapes) return error.SvgTooLarge;
        const state = frame.state;
        if (state.paint.hidden or state.paint.opacity <= 0) return;
        self.edges.clearRetainingCapacity();
        const gpa = self.allocator;
        const vp = frame.viewport;
        const font = state.font_size;
        const diag = std.math.hypot(vp[0], vp[1]) / std.math.sqrt2;
        const scale = frame.matrix.scale();

        if (std.mem.eql(u8, name, "rect")) {
            const x = try attrLength(tag, "x", 0, vp[0], font);
            const y = try attrLength(tag, "y", 0, vp[1], font);
            const w = try attrLength(tag, "width", 0, vp[0], font);
            const h = try attrLength(tag, "height", 0, vp[1], font);
            if (w < 0 or h < 0) return error.InvalidSvg;
            if (w == 0 or h == 0) return;
            var rx = try optLength(tag, "rx", vp[0], font);
            var ry = try optLength(tag, "ry", vp[1], font);
            if (rx == null) rx = ry;
            if (ry == null) ry = rx;
            const r = Point{
                .x = std.math.clamp(rx orelse 0, 0, w / 2),
                .y = std.math.clamp(ry orelse 0, 0, h / 2),
            };
            if ((rx orelse 0) < 0 or (ry orelse 0) < 0) return error.InvalidSvg;
            try self.roundedRect(x, y, w, h, r, scale);
        } else if (std.mem.eql(u8, name, "circle") or std.mem.eql(u8, name, "ellipse")) {
            const cx = try attrLength(tag, "cx", 0, vp[0], font);
            const cy = try attrLength(tag, "cy", 0, vp[1], font);
            var rx: f64 = undefined;
            var ry: f64 = undefined;
            if (name[0] == 'c') {
                rx = try attrLength(tag, "r", 0, diag, font);
                ry = rx;
            } else {
                const given_x = try optLength(tag, "rx", vp[0], font);
                const given_y = try optLength(tag, "ry", vp[1], font);
                rx = given_x orelse given_y orelse 0;
                ry = given_y orelse rx;
            }
            if (rx < 0 or ry < 0) return error.InvalidSvg;
            if (rx == 0 or ry == 0) return;
            try self.ellipse(.{ .x = cx, .y = cy }, rx, ry, segments(@max(rx, ry) * scale));
        } else if (std.mem.eql(u8, name, "line")) {
            const a: Point = .{ .x = try attrLength(tag, "x1", 0, vp[0], font), .y = try attrLength(tag, "y1", 0, vp[1], font) };
            const b: Point = .{ .x = try attrLength(tag, "x2", 0, vp[0], font), .y = try attrLength(tag, "y2", 0, vp[1], font) };
            try self.edges.append(gpa, .{ .a = a, .b = b });
        } else if (std.mem.eql(u8, name, "path")) {
            const d = tag.get("d") orelse return;
            const tolerance = if (scale > 0) 0.15 / scale else 0.25;
            try svg_path.path(gpa, &self.edges, d, tolerance);
        } else {
            const points = tag.get("points") orelse return;
            try svg_path.poly(gpa, &self.edges, points, std.mem.eql(u8, name, "polygon"));
        }
        if (self.edges.items.len == 0) return;

        const paint = state.paint;
        if (paint.fill) |color| if (!std.mem.eql(u8, name, "line")) {
            self.outline.clearRetainingCapacity();
            try self.outline.appendSlice(gpa, self.edges.items);
            transformEdges(self.outline.items, frame.matrix);
            try self.raster(self.outline.items, frame.clip, color, paint.opacity * paint.fill_opacity * paint.fill_alpha, paint.evenodd);
        };
        if (paint.stroke) |color| if (paint.stroke_width > 0 and scale > 0) {
            self.outline.clearRetainingCapacity();
            // A hairline scaled to a tenth of a pixel still marks a
            // connection, so widen it just enough to survive the grid.
            const width = @max(paint.stroke_width, 0.5 / scale);
            try self.strokeOutline(state, width, scale);
            transformEdges(self.outline.items, frame.matrix);
            try self.raster(self.outline.items, frame.clip, color, paint.opacity * paint.stroke_opacity * paint.stroke_alpha, false);
        };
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

    fn roundedRect(self: *Svg, x: f64, y: f64, w: f64, h: f64, r: Point, scale: f64) Error!void {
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
    fn strokeOutline(self: *Svg, state: State, width: f64, scale: f64) Error!void {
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

    fn dashChain(self: *Svg, state: State, edges: []const Edge) Error!void {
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
        if (self.segs.items.len >= 65_536) return error.SvgTooLarge;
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

    fn outlineChain(self: *Svg, state: State, given: []Seg, start: Point, end: Point, h: f64, scale: f64) Error!void {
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

    fn outlineSeg(self: *Svg, state: State, seg: Seg, h: f64, scale: f64) Error!void {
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

    fn outlineJoin(self: *Svg, state: State, prev: Seg, next: Seg, h: f64, scale: f64) Error!void {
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

    fn raster(self: *Svg, edges: []const Edge, clip: Rect, color: [3]u8, alpha: f64, evenodd: bool) Error!void {
        const a: f32 = @floatCast(std.math.clamp(alpha, 0, 1));
        if (edges.len == 0 or a <= 0) return;
        var bounds: Rect = .{ .x0 = 1e30, .y0 = 1e30, .x1 = -1e30, .y1 = -1e30 };
        for (edges) |e| for ([_]Point{ e.a, e.b }) |p| {
            bounds.x0 = @min(bounds.x0, p.x);
            bounds.y0 = @min(bounds.y0, p.y);
            bounds.x1 = @max(bounds.x1, p.x);
            bounds.y1 = @max(bounds.y1, p.y);
        };
        bounds = bounds.intersect(clip).intersect(.{ .x0 = 0, .y0 = 0, .x1 = @floatFromInt(self.cols), .y1 = @floatFromInt(self.rows * 2) });
        if (bounds.x1 <= bounds.x0 or bounds.y1 <= bounds.y0) return;
        const x0: usize = @intFromFloat(@floor(bounds.x0));
        const x1: usize = @intFromFloat(@ceil(bounds.x1));
        const y0: usize = @intFromFloat(@floor(bounds.y0));
        const y1: usize = @intFromFloat(@ceil(bounds.y1));
        try self.charge(@as(u64, edges.len) * (y1 - y0) * samples + (x1 - x0) * (y1 - y0));
        for (y0..y1) |y| @memset(self.coverage.items[y * self.cols + x0 .. y * self.cols + x1], 0);

        for (y0..y1) |y| for (0..samples) |s| {
            const sy = @as(f64, @floatFromInt(y)) + (@as(f64, @floatFromInt(s)) + 0.5) / samples;
            if (sy < clip.y0 or sy >= clip.y1) continue;
            self.crossings.clearRetainingCapacity();
            for (edges) |e| {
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
                try self.charge(px1 - px0);
                for (px0..px1) |x| {
                    const covered = @min(to, @as(f64, @floatFromInt(x + 1))) - @max(from, @as(f64, @floatFromInt(x)));
                    self.coverage.items[y * self.cols + x] += @floatCast(covered / samples);
                }
            }
        };

        const rgb: [3]f32 = .{
            @as(f32, @floatFromInt(color[0])) / 255,
            @as(f32, @floatFromInt(color[1])) / 255,
            @as(f32, @floatFromInt(color[2])) / 255,
        };
        for (y0..y1) |y| for (x0..x1) |x| {
            const cov = @min(self.coverage.items[y * self.cols + x], 1);
            if (cov <= 0) continue;
            const sa = cov * a;
            const p = self.pixels.items[(y * self.cols + x) * 4 ..][0..4];
            for (0..3) |k| p[k] = rgb[k] * sa + p[k] * (1 - sa);
            p[3] = sa + p[3] * (1 - sa);
        };
    }

    // --- Text --------------------------------------------------------------

    fn textData(self: *Svg, stack: []Frame, raw: []const u8) Error!void {
        if (raw.len == 0) return;
        const top = stack[stack.len - 1];
        if (top.kind != .text and top.kind != .tspan) return;
        const start = self.label_bytes.items.len;
        try self.decodeText(raw);
        const len = self.label_bytes.items.len - start;
        if (len == 0) return;
        self.text_runs += 1;
        if (self.text_runs > max_labels) return error.SvgTooLarge;

        // A pending position anywhere between <text> and here applies to
        // this run; inner absolutes win, relative shifts add up.
        var run: Run = .{ .start = start, .len = len, .state = top.state, .matrix = top.matrix, .clip = top.clip };
        var i = stack.len;
        while (i > 0) {
            i -= 1;
            if (stack[i].kind == .text) break;
        }
        for (stack[i..]) |*frame| {
            if (!frame.positioned) continue;
            if (frame.tx) |v| run.x = v;
            if (frame.ty) |v| run.y = v;
            run.dx += frame.tdx;
            run.dy += frame.tdy;
            frame.positioned = false;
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
                const color = paint.fill orelse paint.stroke orelse continue;
                const alpha = if (paint.fill != null)
                    paint.opacity * paint.fill_opacity * paint.fill_alpha
                else
                    paint.opacity * paint.stroke_opacity * paint.stroke_alpha;
                if (alpha <= 0) continue;
                if (self.labels.items.len >= max_labels) return error.SvgTooLarge;
                const py = cursor.y + run.oy;
                const row = switch (run.state.baseline) {
                    .alphabetic => @floor((py - 1e-6) / 2),
                    .middle, .hanging => @floor(py / 2),
                };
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
};

// --- Shared helpers ------------------------------------------------------

fn localName(name: []const u8) []const u8 {
    const colon = std.mem.lastIndexOfScalar(u8, name, ':') orelse return name;
    return name[colon + 1 ..];
}

fn isOneOf(name: []const u8, names: []const []const u8) bool {
    for (names) |n| if (std.mem.eql(u8, name, n)) return true;
    return false;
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

fn unitFactor(unit: []const u8, ref: f64, font: f64) Error!f64 {
    if (unit.len == 0 or std.ascii.eqlIgnoreCase(unit, "px")) return 1;
    if (std.mem.eql(u8, unit, "%")) return ref / 100;
    const units = .{
        .{ "in", 96.0 },        .{ "cm", 96.0 / 2.54 }, .{ "mm", 96.0 / 25.4 }, .{ "q", 96.0 / 101.6 },
        .{ "pt", 96.0 / 72.0 }, .{ "pc", 16.0 },        .{ "rem", 16.0 },
    };
    inline for (units) |u| if (std.ascii.eqlIgnoreCase(unit, u[0])) return u[1];
    if (std.ascii.eqlIgnoreCase(unit, "em")) return font;
    if (std.ascii.eqlIgnoreCase(unit, "ex") or std.ascii.eqlIgnoreCase(unit, "ch")) return font / 2;
    for (unit) |c| if (!std.ascii.isAlphabetic(c)) return error.InvalidSvg;
    return error.UnsupportedSvg; // vw, vh, vmin and friends
}

fn parseLength(raw: []const u8, ref: f64, font: f64, list: bool) Error!f64 {
    var rest = std.mem.trim(u8, raw, " \t\r\n");
    const value = try svg_path.number(&rest);
    var end: usize = 0;
    while (end < rest.len and (std.ascii.isAlphabetic(rest[end]) or rest[end] == '%')) end += 1;
    const factor = try unitFactor(rest[0..end], ref, font);
    if (!list and std.mem.trim(u8, rest[end..], " \t\r\n").len != 0) return error.InvalidSvg;
    const out = value * factor;
    if (!std.math.isFinite(out) or @abs(out) > 1e9) return error.SvgTooLarge;
    return out;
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

fn parseTransform(raw: []const u8, viewport: [2]f64, font: f64) Error!Matrix {
    var rest = raw;
    var out: Matrix = .{};
    while (true) {
        rest = std.mem.trimStart(u8, rest, " \t\r\n,");
        if (rest.len == 0) return out;
        var end: usize = 0;
        while (end < rest.len and std.ascii.isAlphabetic(rest[end])) end += 1;
        const name = rest[0..end];
        rest = std.mem.trimStart(u8, rest[end..], " \t\r\n");
        if (rest.len == 0 or rest[0] != '(') return error.InvalidSvg;
        rest = rest[1..];
        const Arg = struct { v: f64, unit: []const u8 };
        var args: [6]Arg = undefined;
        var n: usize = 0;
        while (true) {
            rest = std.mem.trimStart(u8, rest, " \t\r\n");
            if (rest.len > 0 and rest[0] == ')') {
                rest = rest[1..];
                break;
            }
            if (n >= 6) return error.InvalidSvg;
            const v = try svg_path.number(&rest);
            var u: usize = 0;
            while (u < rest.len and (std.ascii.isAlphabetic(rest[u]) or rest[u] == '%')) u += 1;
            args[n] = .{ .v = v, .unit = rest[0..u] };
            rest = rest[u..];
            n += 1;
        }
        const len = struct {
            fn at(a: Arg, ref: f64, f: f64) Error!f64 {
                return a.v * try unitFactor(a.unit, ref, f);
            }
            fn plain(a: Arg) Error!f64 {
                if (std.mem.eql(u8, a.unit, "%")) return a.v / 100;
                if (a.unit.len != 0) return error.InvalidSvg;
                return a.v;
            }
            fn angle(a: Arg) Error!f64 {
                if (a.unit.len == 0 or std.ascii.eqlIgnoreCase(a.unit, "deg")) return a.v * std.math.pi / 180;
                if (std.ascii.eqlIgnoreCase(a.unit, "rad")) return a.v;
                if (std.ascii.eqlIgnoreCase(a.unit, "grad")) return a.v * std.math.pi / 200;
                if (std.ascii.eqlIgnoreCase(a.unit, "turn")) return a.v * 2 * std.math.pi;
                return error.InvalidSvg;
            }
        };
        const m: Matrix = if (std.mem.eql(u8, name, "matrix") and n == 6) .{
            .a = try len.plain(args[0]),
            .b = try len.plain(args[1]),
            .c = try len.plain(args[2]),
            .d = try len.plain(args[3]),
            .e = try len.plain(args[4]),
            .f = try len.plain(args[5]),
        } else if (std.mem.eql(u8, name, "translate") and (n == 1 or n == 2)) .{
            .e = try len.at(args[0], viewport[0], font),
            .f = if (n == 2) try len.at(args[1], viewport[1], font) else 0,
        } else if (std.mem.eql(u8, name, "translateX") and n == 1) .{
            .e = try len.at(args[0], viewport[0], font),
        } else if (std.mem.eql(u8, name, "translateY") and n == 1) .{
            .f = try len.at(args[0], viewport[1], font),
        } else if (std.mem.eql(u8, name, "scale") and (n == 1 or n == 2)) .{
            .a = try len.plain(args[0]),
            .d = if (n == 2) try len.plain(args[1]) else try len.plain(args[0]),
        } else if (std.mem.eql(u8, name, "scaleX") and n == 1) .{ .a = try len.plain(args[0]) } else if (std.mem.eql(u8, name, "scaleY") and n == 1) .{ .d = try len.plain(args[0]) } else if (std.mem.eql(u8, name, "rotate") and (n == 1 or n == 3)) blk: {
            const t = try len.angle(args[0]);
            const rot: Matrix = .{ .a = @cos(t), .b = @sin(t), .c = -@sin(t), .d = @cos(t) };
            if (n == 1) break :blk rot;
            const cx = try len.at(args[1], viewport[0], font);
            const cy = try len.at(args[2], viewport[1], font);
            break :blk (Matrix{ .e = cx, .f = cy }).mul(rot).mul(.{ .e = -cx, .f = -cy });
        } else if (std.mem.eql(u8, name, "skewX") and n == 1) .{ .c = @tan(try len.angle(args[0])) } else if (std.mem.eql(u8, name, "skewY") and n == 1) .{ .b = @tan(try len.angle(args[0])) } else return error.InvalidSvg;
        if (!m.finite()) return error.InvalidSvg;
        out = out.mul(m);
    }
}

/// Inherit colour through `svg_xml.Paint`, plus the text and stroke state
/// that layer deliberately doesn't own.
fn inherit(parent: State, tag: xml.Tag, viewport: [2]f64) Error!State {
    for ([_][]const u8{ "clip-path", "mask", "filter" }) |key| {
        if (tag.property(key)) |raw| {
            const v = std.mem.trim(u8, raw, " \t\r\n");
            if (v.len > 0 and !std.ascii.eqlIgnoreCase(v, "none")) return error.UnsupportedSvg;
        }
    }
    var out = parent;
    out.paint = try parent.paint.inherit(tag);
    const diag = std.math.hypot(viewport[0], viewport[1]) / std.math.sqrt2;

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
        if (std.mem.trim(u8, rest, " \t\r\n").len != 0 or out.miter_limit < 1) return error.InvalidSvg;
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
        .{ "<svg><use href=\"#x\"/></svg>", error.UnsupportedSvg },
        .{ "<svg><foreignObject/></svg>", error.UnsupportedSvg },
        .{ "<svg><script>1</script></svg>", error.UnsupportedSvg },
        .{ "<svg><rect width=\"1\" height=\"1\" fill=\"url(#g)\"/></svg>", error.UnsupportedSvg },
        .{ "<svg><rect width=\"1\" height=\"1\" clip-path=\"url(#c)\"/></svg>", error.UnsupportedSvg },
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
    const source = "<svg viewBox=\"0 0 20 10\"><circle cx=\"5\" cy=\"5\" r=\"4\" fill=\"#f00\" stroke=\"#000\"/><text x=\"12\" y=\"6\">label</text></svg>";
    _ = try svg.render(source, .{ .cols = 20, .rows = 5 });
    const pixels = svg.pixels.items.ptr;
    const edges = svg.edges.capacity;
    const labels = svg.label_bytes.items.ptr;
    _ = try svg.render(source, .{ .cols = 20, .rows = 5 });
    try testing.expectEqual(pixels, svg.pixels.items.ptr);
    try testing.expectEqual(edges, svg.edges.capacity);
    try testing.expectEqual(labels, svg.label_bytes.items.ptr);
}
