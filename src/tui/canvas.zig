//! A cell buffer for composing one terminal frame. Callers draw through
//! clipped views and `Canvas.write` emits newline-separated rows; wrapping,
//! alignment, layout, and presenting the rows belong to the caller. Text is
//! never parsed as ANSI, so untrusted bytes cannot issue terminal commands.
const std = @import("std");
const terminal = @import("terminal.zig");
const Picture = @import("picture.zig").Picture;
const Writer = std.Io.Writer;

pub const Color = union(enum) {
    default,
    black,
    red,
    green,
    yellow,
    blue,
    magenta,
    cyan,
    white,
    /// A 256-colour palette index.
    indexed: u8,
    /// Red, green, and blue channels.
    rgb: [3]u8,
};

/// A colour scheme the canvas resolves at write time, the way a
/// terminal resolves its own palette. Callers keep drawing with named
/// and indexed colours, so rows composed before a scheme changed —
/// a transcript kept for resize, say — come back in the new one
/// without anybody threading a theme through every widget.
///
/// The default colour stays the terminal's, which is what lets prose
/// sit on whatever background the user already chose. Explicit RGB
/// stays exact too, so a logo or a diagram keeps its own colours and
/// an image id encoded as a colour still names its image, and an
/// indexed entry the palette doesn't name passes through.
pub const Palette = struct {
    black: Color,
    red: Color,
    green: Color,
    yellow: Color,
    blue: Color,
    magenta: Color,
    cyan: Color,
    white: Color,
    /// 256-colour entries this scheme replaces; null keeps the entry.
    indexed: [256]?Color = @splat(null),
};

var active_palette: ?Palette = null;

/// Installs a scheme for every canvas in the process, or hands the
/// colours back to the terminal with null. One terminal, one scheme:
/// there's no per-canvas palette to keep in step.
pub fn setPalette(palette: ?Palette) void {
    active_palette = palette;
}

/// Whether a theme palette is currently installed (truecolor or indexed).
pub fn hasPalette() bool {
    return active_palette != null;
}

/// Resolve a named or indexed colour through the active theme palette.
pub fn resolveColor(color: Color) Color {
    return resolve(color);
}

fn resolve(color: Color) Color {
    const palette = if (active_palette) |*p| p else return color;
    return switch (color) {
        .default, .rgb => color,
        .black => palette.black,
        .red => palette.red,
        .green => palette.green,
        .yellow => palette.yellow,
        .blue => palette.blue,
        .magenta => palette.magenta,
        .cyan => palette.cyan,
        .white => palette.white,
        .indexed => |n| palette.indexed[n] orelse color,
    };
}

pub const Style = struct {
    fg: Color = .default,
    bg: Color = .default,
    bold: bool = false,
    dim: bool = false,
    italic: bool = false,
    underline: bool = false,
    reverse: bool = false,
    /// Borrowed until drawn. The canvas validates and owns the OSC 8 target.
    link_url: []const u8 = "",

    /// Emit this style as one SGR sequence, or nothing for the default
    /// style. The sequence only adds attributes: it does not reset first,
    /// so callers switching styles themselves must end the previous one.
    pub fn start(self: Style, w: *Writer) !void {
        if (std.meta.eql(self, Style{})) return;
        try w.writeAll("\x1b[");
        var first = true;
        const flags = [_]struct { bool, usize }{
            .{ self.bold, 1 },
            .{ self.dim, 2 },
            .{ self.italic, 3 },
            .{ self.underline, 4 },
            .{ self.reverse, 7 },
        };
        for (flags) |flag| {
            if (flag[0]) try param(w, &first, flag[1]);
        }
        try writeColor(w, &first, self.fg, false);
        try writeColor(w, &first, self.bg, true);
        try w.writeByte('m');
    }

    /// Fully reset the terminal if this style changed it. A default style
    /// emits nothing, because its `start` did too.
    pub fn end(self: Style, w: *Writer) !void {
        if (!std.meta.eql(self, Style{})) try w.writeAll("\x1b[0m");
    }

    fn param(w: *Writer, first: *bool, n: usize) !void {
        if (!first.*) try w.writeByte(';');
        first.* = false;
        try w.print("{d}", .{n});
    }

    fn writeColor(w: *Writer, first: *bool, wanted: Color, bg: bool) !void {
        const color = resolve(wanted);
        const base: usize = if (bg) 40 else 30;
        const offset: usize = switch (color) {
            .default => return,
            .black => 0,
            .red => 1,
            .green => 2,
            .yellow => 3,
            .blue => 4,
            .magenta => 5,
            .cyan => 6,
            .white => 7,
            .indexed => |n| {
                try param(w, first, if (bg) 48 else 38);
                try param(w, first, 5);
                try param(w, first, n);
                return;
            },
            .rgb => |c| {
                try param(w, first, if (bg) 48 else 38);
                try param(w, first, 2);
                for (c) |channel| try param(w, first, channel);
                return;
            },
        };
        try param(w, first, base + offset);
    }
};

/// A block background, with a text colour that stays readable on it
/// whatever the terminal's own theme is.
pub const Shade = struct { bg: Color, fg: Color };

const Cell = struct {
    style: Style = .{},
    // This cell's cluster in Canvas.bytes. A blank has no bytes, whether it
    // came from begin, fill, a space, or a tab, so unstyled trailing blanks
    // trim uniformly. Clusters have no length limit.
    start: usize = 0,
    len: usize = 0,
    // A continuation cell of the wide glyph to its left, kept in that
    // glyph's style so a partial overwrite leaves a matching blank behind.
    tail: bool = false,
};

// One page redraw can alternate a large journal item with many small ones.
// Wait for sustained underuse before dropping a buffer, and keep headroom
// for the busiest of those recent frames. No old contents need copying.
const Retention = struct {
    const window = 128;
    quiet: usize = 0,
    peak: usize = 0,

    fn trim(self: *Retention, comptime T: type, list: *std.ArrayList(T), gpa: std.mem.Allocator) void {
        self.peak = @max(self.peak, list.items.len);
        if (list.capacity <= 1024 * 1024 / @sizeOf(T) or self.peak > list.capacity / 4) {
            self.* = .{};
            return;
        }
        self.quiet += 1;
        if (self.quiet < window) return;
        const keep = self.peak * 2;
        self.* = .{};
        const smaller = std.ArrayList(T).initCapacity(gpa, keep) catch return;
        list.deinit(gpa);
        list.* = smaller;
    }
};

/// One frame's cells plus the bytes of every cluster drawn into them.
///
/// A canvas copies the clusters it keeps, so text passed to a view may be
/// freed or reused as soon as the call returns. `begin` clears the cells
/// and bytes but reuses capacity except after sustained underuse of a
/// large buffer. Steady frames need no allocations; bytes from cells a
/// later draw overwrote stay orphaned until the next `begin`.
pub const Canvas = struct {
    gpa: std.mem.Allocator,
    links: std.heap.ArenaAllocator,
    last_url: []const u8 = "",
    cells: std.ArrayList(Cell) = .empty,
    cell_usage: Retention = .{},
    byte_usage: Retention = .{},
    setup_usage: Retention = .{},
    bytes: std.ArrayList(u8) = .empty,
    /// Trusted escape bytes the frame's cells need sent first — a
    /// graphics image transmission, say. `write` emits them ahead of
    /// the rows, so whoever presents or commits a frame doesn't have
    /// to know a picture is in it. A caller that may clip rows off
    /// the top should take them with `takeSetups` instead, since the
    /// bytes would otherwise leave with the row they rode on.
    setups: std.ArrayList(u8) = .empty,
    /// The pictures whose pixels are in this frame's setups, so whoever
    /// sends them can mark them resident. Valid until the next `begin`.
    uploads: std.ArrayList(*Picture) = .empty,
    cols: usize = 0,
    rows: usize = 0,

    pub fn addSetup(self: *Canvas, setup: []const u8) !void {
        try self.setups.appendSlice(self.gpa, setup);
    }

    /// Move the frame's setups into `into`, leaving the canvas
    /// forgetful of them.
    pub fn takeSetups(self: *Canvas, gpa: std.mem.Allocator, into: *std.ArrayList(u8)) !void {
        try into.appendSlice(gpa, self.setups.items);
        // Account for setups drained before begin samples this frame.
        self.setup_usage.peak = @max(self.setup_usage.peak, self.setups.items.len);
        self.setups.clearRetainingCapacity();
    }

    pub fn init(gpa: std.mem.Allocator) Canvas {
        return .{ .gpa = gpa, .links = .init(gpa) };
    }

    pub fn deinit(self: *Canvas) void {
        self.links.deinit();
        self.cells.deinit(self.gpa);
        self.bytes.deinit(self.gpa);
        self.setups.deinit(self.gpa);
        self.uploads.deinit(self.gpa);
    }

    /// Start a blank frame of `size` and return a view of all of it. Every
    /// view from an earlier frame is invalid from here on. A size whose
    /// cell count overflows is out of memory, and a failed begin leaves the
    /// previous frame intact.
    pub fn begin(self: *Canvas, size: terminal.Size) !View {
        const count = std.math.mul(usize, size.cols, size.rows) catch return error.OutOfMemory;
        // Only discard storage once the new frame is guaranteed to fit.
        try self.cells.resize(self.gpa, count);
        self.cell_usage.trim(Cell, &self.cells, self.gpa);
        self.byte_usage.trim(u8, &self.bytes, self.gpa);
        self.setup_usage.trim(u8, &self.setups, self.gpa);
        self.last_url = "";
        _ = self.links.reset(.{ .retain_with_limit = 16384 });
        self.cells.items.len = count;
        self.cols = size.cols;
        self.rows = size.rows;
        @memset(self.cells.items, .{});
        self.bytes.clearRetainingCapacity();
        self.setups.clearRetainingCapacity();
        self.uploads.clearRetainingCapacity();
        return .{
            .canvas = self,
            .x = 0,
            .y = 0,
            .cols = size.cols,
            .rows = size.rows,
        };
    }

    fn ownStyle(self: *Canvas, input: Style) !Style {
        if (input.link_url.len == 0) return input;
        var style = input;
        if (!std.mem.eql(u8, self.last_url, input.link_url)) {
            self.last_url = try self.links.allocator().dupe(u8, terminalUrl(input.link_url));
        }
        style.link_url = self.last_url;
        return style;
    }

    /// Render the frame as rows separated by newlines, with no trailing
    /// newline: the shape `terminal.Region` presents, and equally what a
    /// fullscreen presenter can split and place itself. Unstyled trailing
    /// blanks are trimmed (a presenter that overlays an old frame must
    /// clear lines itself, as Region does), styled blanks remain, and no
    /// style survives the end of its row. A zero-column frame still renders
    /// its rows as empty lines.
    pub fn write(self: *const Canvas, w: *Writer) !void {
        try w.writeAll(self.setups.items);
        for (0..self.rows) |y| {
            if (y != 0) try w.writeByte('\n');
            const row = self.cells.items[y * self.cols ..][0..self.cols];
            var end = row.len;
            while (end > 0) {
                const cell = row[end - 1];
                if (cell.tail or cell.len != 0 or !std.meta.eql(cell.style, Style{})) break;
                end -= 1;
            }
            var current = Style{};
            for (row[0..end]) |cell| {
                if (cell.tail) continue;
                if (!std.meta.eql(cell.style, current)) {
                    try current.end(w);
                    if (!std.mem.eql(u8, current.link_url, cell.style.link_url)) {
                        if (current.link_url.len > 0) try w.writeAll(osc_close);
                        if (cell.style.link_url.len > 0) try w.print("\x1b]8;;{s}\x1b\\", .{cell.style.link_url});
                    }
                    try cell.style.start(w);
                    current = cell.style;
                }
                if (cell.len == 0) {
                    try w.writeByte(' ');
                } else {
                    try w.writeAll(self.bytes.items[cell.start..][0..cell.len]);
                }
            }
            try current.end(w);
            if (current.link_url.len > 0) try w.writeAll(osc_close);
        }
    }

    /// Blank the parts of wide glyphs that a write to cells [a, b) of one
    /// row would leave dangling, keeping each glyph's style on its remains.
    fn clearOverlap(self: *Canvas, row: usize, a: usize, b: usize) void {
        if (a == b) return;
        const cells = self.cells.items[row..][0..self.cols];
        if (cells[a].tail) {
            var head = a;
            while (cells[head].tail) head -= 1;
            const style = cells[head].style;
            @memset(cells[head..a], .{ .style = style });
        }
        if (b < self.cols and cells[b].tail) {
            const style = cells[b].style;
            var i = b;
            while (i < self.cols and cells[i].tail) : (i += 1) cells[i] = .{ .style = style };
        }
    }
};

/// A clipped rectangle of a canvas, in the canvas's coordinates. Views are
/// cheap values that borrow the canvas: they stay valid while the canvas
/// hasn't moved, hasn't begun another frame, and hasn't been deinited.
/// Draws through a view can't touch cells outside it, apart from blanking
/// the dangling half of a wide glyph the view's edge cuts through.
pub const View = struct {
    canvas: *Canvas,
    x: usize,
    y: usize,
    cols: usize,
    rows: usize,

    /// The rectangle at (x, y) within this view, clipped to it. An origin
    /// or extent past an edge just yields a smaller or empty view.
    pub fn sub(self: View, x: usize, y: usize, cols: usize, rows: usize) View {
        const ox = @min(x, self.cols);
        const oy = @min(y, self.rows);
        return .{
            .canvas = self.canvas,
            .x = self.x + ox,
            .y = self.y + oy,
            .cols = @min(cols, self.cols - ox),
            .rows = @min(rows, self.rows - oy),
        };
    }

    /// Draw one line of `bytes` at (x, y), stopping at a newline or at the
    /// view's right edge, and return the cells it occupies. A wide glyph
    /// with only one cell left isn't drawn, and neither is what follows it,
    /// so the result always tells the caller where the line ended.
    ///
    /// Clusters come from `terminal.glyph`, at whatever length they have.
    /// Tabs draw as one space, matching the editor; other controls, invalid
    /// UTF-8 (including a bad scalar inside a joiner sequence), and
    /// standalone zero-width clusters are dropped rather than shown.
    pub fn text(self: View, x: usize, y: usize, bytes: []const u8, input: Style) !usize {
        if (x >= self.cols or y >= self.rows) return 0;
        const canvas = self.canvas;
        const style = try canvas.ownStyle(input);
        const row = (self.y + y) * canvas.cols;
        const limit = self.x + self.cols;
        var col = self.x + x;
        var i: usize = 0;
        while (terminal.nextVisible(bytes, &i)) |g| {
            if (g.width == 0) continue;
            const cluster = if (bytes[g.start] == '\t') " " else bytes[g.start..][0..g.len];
            const width = g.width;
            if (width > limit - col) break;
            var cell = Cell{ .style = style };
            if (!std.mem.eql(u8, cluster, " ")) {
                cell.start = canvas.bytes.items.len;
                try appendCluster(canvas, cluster);
                cell.len = canvas.bytes.items.len - cell.start;
            }
            canvas.clearOverlap(row, col, col + width);
            canvas.cells.items[row + col] = cell;
            for (1..width) |k| canvas.cells.items[row + col + k] = .{ .style = style, .tail = true };
            col += width;
        }
        return col - (self.x + x);
    }

    /// Lay a shade under what's already drawn. Colours a cell chose for
    /// itself stay.
    pub fn tint(self: View, shade: Shade) void {
        for (0..self.rows) |y| {
            const row = (self.y + y) * self.canvas.cols;
            for (self.canvas.cells.items[row + self.x ..][0..self.cols]) |*cell| {
                if (cell.style.bg == .default) cell.style.bg = shade.bg;
                if (cell.style.fg == .default) cell.style.fg = shade.fg;
            }
        }
    }

    /// Recolour cells already drawn, keeping their text and layout.
    pub fn paint(self: View, x: usize, y: usize, cols: usize, style: Style) void {
        if (x >= self.cols or y >= self.rows) return;
        const row = (self.y + y) * self.canvas.cols + self.x + x;
        for (self.canvas.cells.items[row..][0..@min(cols, self.cols - x)]) |*cell| {
            if (style.fg != .default) cell.style.fg = style.fg;
            if (style.dim) cell.style.dim = true;
            if (style.bold) cell.style.bold = true;
        }
    }

    /// Fill the view with blanks in `style`. The default style erases it;
    /// a background survives rendering, trailing cells included.
    pub fn fill(self: View, input: Style) !void {
        const canvas = self.canvas;
        const style = try canvas.ownStyle(input);
        for (0..self.rows) |y| {
            const row = (self.y + y) * canvas.cols;
            canvas.clearOverlap(row, self.x, self.x + self.cols);
            @memset(canvas.cells.items[row + self.x ..][0..self.cols], .{ .style = style });
        }
    }
};

const osc_close = "\x1b]8;;\x1b\\";

/// OSC payloads must never contain terminal controls, including C1 and ST.
fn terminalUrl(url: []const u8) []const u8 {
    if (std.mem.startsWith(u8, url, "file:///")) {
        if (url.len <= 8 or url.len > 8192) return "";
        for (url[8..]) |c| if (c <= 32 or c >= 127) return "";
        return url;
    }
    return webUrl(url);
}

pub fn webUrl(url: []const u8) []const u8 {
    const start: usize = if (std.mem.startsWith(u8, url, "https://")) 8 else if (std.mem.startsWith(u8, url, "http://")) 7 else return "";
    if (url.len <= start or url.len > 8192 or std.mem.findScalar(u8, "/?#", url[start]) != null) return "";
    var i = start;
    while (i < url.len) {
        const ch = scalar(url[i..]) orelse return "";
        if (control(ch.cp) or ch.cp == ' ') return "";
        i += ch.len;
    }
    return url;
}

fn control(cp: u21) bool {
    return cp < 0x20 or (cp >= 0x7f and cp <= 0x9f);
}

/// One valid scalar, or null where the bytes aren't UTF-8. The glyph code
/// folds invalid input into a replacement character, which loses the
/// distinction between a real U+FFFD and garbage we should drop.
fn scalar(s: []const u8) ?struct { cp: u21, len: usize } {
    if (s[0] < 0x80) return .{ .cp = s[0], .len = 1 };
    const len = std.unicode.utf8ByteSequenceLength(s[0]) catch return null;
    if (len > s.len) return null;
    const cp = std.unicode.utf8Decode(s[0..len]) catch return null;
    return .{ .cp = cp, .len = len };
}

/// Copy a cluster the glyph code measured, dropping any invalid or control
/// scalar it swallowed after a joiner, plus a joiner left joining nothing.
fn appendCluster(canvas: *Canvas, cluster: []const u8) !void {
    const mark = canvas.bytes.items.len;
    errdefer canvas.bytes.shrinkRetainingCapacity(mark);
    var i: usize = 0;
    while (i < cluster.len) {
        const s = scalar(cluster[i..]) orelse {
            i += 1;
            continue;
        };
        if (!control(s.cp)) try canvas.bytes.appendSlice(canvas.gpa, cluster[i..][0..s.len]);
        i += s.len;
    }
    const joiner = "\u{200d}";
    while (std.mem.endsWith(u8, canvas.bytes.items[mark..], joiner)) {
        canvas.bytes.shrinkRetainingCapacity(canvas.bytes.items.len - joiner.len);
    }
}

fn expectRender(canvas: *const Canvas, expected: []const u8) !void {
    var out: Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try canvas.write(&out.writer);
    try std.testing.expectEqualStrings(expected, out.written());
}

test "styles emit one SGR sequence and only styled ones reset" {
    var out: Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    const w = &out.writer;
    try (Style{}).start(w);
    try (Style{}).end(w);
    try std.testing.expectEqualStrings("", out.written());

    const loud = Style{ .fg = .red, .bg = .blue, .bold = true };
    try loud.start(w);
    try loud.end(w);
    const indexed = Style{ .dim = true, .italic = true, .underline = true, .reverse = true, .fg = .{ .indexed = 196 }, .bg = .{ .rgb = .{ 1, 20, 255 } } };
    try indexed.start(w);
    try (Style{ .bg = .white }).start(w);
    try (Style{ .fg = .black }).start(w);
    try std.testing.expectEqualStrings(
        "\x1b[1;31;44m\x1b[0m\x1b[2;3;4;7;38;5;196;48;2;1;20;255m\x1b[47m\x1b[30m",
        out.written(),
    );
}

test "a palette resolves named and indexed colours at write time" {
    var out: Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    const w = &out.writer;
    var palette: Palette = .{
        .black = .{ .rgb = .{ 1, 2, 3 } },
        .red = .{ .rgb = .{ 255, 85, 85 } },
        .green = .green,
        .yellow = .yellow,
        .blue = .blue,
        .magenta = .magenta,
        .cyan = .{ .indexed = 81 },
        .white = .white,
    };
    palette.indexed[212] = .{ .rgb = .{ 255, 121, 198 } };
    setPalette(palette);
    defer setPalette(null);
    // Named and replaced entries resolve; the terminal's default,
    // exact RGB from a diagram, and entries nobody named don't move.
    try (Style{ .fg = .red, .bg = .cyan }).start(w);
    try (Style{ .fg = .{ .indexed = 212 } }).start(w);
    try (Style{ .fg = .{ .indexed = 196 } }).start(w);
    try (Style{ .fg = .{ .rgb = .{ 9, 9, 9 } } }).start(w);
    try (Style{ .bold = true }).start(w);
    try std.testing.expectEqualStrings(
        "\x1b[38;2;255;85;85;48;5;81m\x1b[38;2;255;121;198m\x1b[38;5;196m\x1b[38;2;9;9;9m\x1b[1m",
        out.written(),
    );
    setPalette(null);
    out.clearRetainingCapacity();
    try (Style{ .fg = .red }).start(w);
    try std.testing.expectEqualStrings("\x1b[31m", out.written());
}

test "rows trim unstyled trailing blanks and never leak a style" {
    var canvas = Canvas.init(std.testing.allocator);
    defer canvas.deinit();
    const view = try canvas.begin(.{ .cols = 6, .rows = 3 });
    try std.testing.expectEqual(4, try view.text(1, 0, "hi  ", .{}));
    try view.sub(0, 1, 4, 1).fill(.{ .bg = .blue });
    // A default letter after the styled fill forces the reset mid-row.
    try std.testing.expectEqual(2, try view.text(1, 1, "xé", .{ .fg = .red }));
    _ = try view.text(4, 1, "y", .{});
    // The last row is empty, so the frame ends with its separating newline.
    try expectRender(&canvas, " hi\n\x1b[44m \x1b[0m\x1b[31mxé\x1b[0m\x1b[44m \x1b[0my\n");
}

test "views clip to their parent and text clips to its view" {
    var canvas = Canvas.init(std.testing.allocator);
    defer canvas.deinit();
    const view = try canvas.begin(.{ .cols = 8, .rows = 3 });
    const corner = view.sub(6, 2, 100, 100);
    try std.testing.expectEqual(2, corner.cols);
    try std.testing.expectEqual(1, corner.rows);
    try std.testing.expectEqual(0, view.sub(100, 100, 5, 5).cols);
    try view.sub(100, 100, 5, 5).fill(.{ .bg = .red });
    try std.testing.expectEqual(0, try view.text(8, 0, "x", .{}));
    try std.testing.expectEqual(0, try view.text(0, 3, "x", .{}));
    try std.testing.expectEqual(3, try view.sub(2, 0, 3, 1).text(0, 0, "abcdef", .{}));
    try std.testing.expectEqual(2, try corner.text(0, 0, "xyz", .{}));
    try expectRender(&canvas, "  abc\n\n      xy");

    // A wide glyph exactly fills the last two cells, but one cell short it
    // stops the line instead of splitting or skipping to what follows.
    const narrow = try canvas.begin(.{ .cols = 5, .rows = 2 });
    try std.testing.expectEqual(5, try narrow.text(0, 0, "abc界d", .{}));
    try std.testing.expectEqual(4, try narrow.text(0, 1, "abcd界e", .{}));
    try expectRender(&canvas, "abc界\nabcd");
}

test "overwriting either half of a wide glyph blanks the other" {
    var canvas = Canvas.init(std.testing.allocator);
    defer canvas.deinit();
    var view = try canvas.begin(.{ .cols = 6, .rows = 3 });
    _ = try view.text(0, 0, "界界", .{});
    _ = try view.text(1, 0, "x", .{}); // the first tail
    _ = try view.text(0, 1, "界界", .{});
    _ = try view.text(2, 1, "y", .{}); // the second head
    _ = try view.text(0, 2, "界", .{ .bg = .blue });
    _ = try view.text(0, 2, "z", .{}); // the remains keep the background
    try expectRender(&canvas, " x界\n界y\nz\x1b[44m \x1b[0m");

    // A fill whose edges cut through two wide glyphs clears both outsides.
    view = try canvas.begin(.{ .cols = 6, .rows = 1 });
    _ = try view.text(0, 0, "界界", .{});
    try view.sub(1, 0, 2, 1).fill(.{ .bg = .red });
    try expectRender(&canvas, " \x1b[41m  \x1b[0m");
}

test "text keeps long clusters and drops controls and invalid bytes" {
    var canvas = Canvas.init(std.testing.allocator);
    defer canvas.deinit();
    const view = try canvas.begin(.{ .cols = 20, .rows = 4 });
    // Joiner family, combining accent, flag, skin tone: no fixed cell size.
    const clusters = "👨‍👩‍👧‍👦e\u{301}🇺🇸👍🏽|";
    try std.testing.expectEqual(8, try view.text(0, 0, clusters, .{}));
    // An escape never reaches the terminal; its printable tail is text.
    try std.testing.expectEqual(6, try view.text(0, 1, "a\x1b[31m\x07b\nc", .{}));
    // \xff and a truncated \xc3 drop a byte each, the C1 control drops its
    // scalar, a real replacement character and a tab's space stay.
    try std.testing.expectEqual(8, try view.text(0, 2, "a\xffb\xc3(c\xc2\x85d\te�", .{}));
    // A joiner joined to garbage loses both, and standalone zero-width
    // clusters don't claim a cell.
    try std.testing.expectEqual(4, try view.text(0, 3, "👍\u{200d}\xffx\x07\u{301}\u{200b}y", .{}));
    try expectRender(&canvas, clusters ++ "\na[31mb\nab(cd e�\n👍xy");
}

test "large buffers survive mixed redraws but shrink after sustained small frames" {
    const a = std.testing.allocator;
    var canvas = Canvas.init(a);
    defer canvas.deinit();
    var drained: std.ArrayList(u8) = .empty;
    defer drained.deinit(a);
    const large = terminal.Size{ .cols = 200, .rows = 200 };
    const small = terminal.Size{ .cols = 4, .rows = 1 };
    const payload = try a.alloc(u8, 2 * 1024 * 1024);
    defer a.free(payload);
    @memset(payload, 'a');
    for (0..2) |_| {
        _ = try canvas.begin(large);
        try canvas.bytes.appendSlice(a, payload);
        try canvas.addSetup(payload);
        drained.clearRetainingCapacity();
        try canvas.takeSetups(a, &drained);
        for (0..Retention.window - 1) |_| _ = try canvas.begin(small);
        try std.testing.expect(canvas.cells.capacity >= large.cols * large.rows);
        try std.testing.expect(canvas.bytes.capacity >= payload.len);
        try std.testing.expect(canvas.setups.capacity >= payload.len);
    }
    var view = try canvas.begin(small);
    _ = try view.text(0, 0, "abc", .{});
    view = try canvas.begin(small);
    _ = try view.text(0, 0, "界", .{});
    try std.testing.expect(canvas.cells.capacity < large.cols * large.rows);
    try std.testing.expect(canvas.bytes.capacity < payload.len);
    try std.testing.expect(canvas.setups.capacity < payload.len);
    try std.testing.expectEqualSlices(u8, payload, drained.items);
    try expectRender(&canvas, "界");
}

test "empty frames, overflow, and allocation reuse across frames" {
    var canvas = Canvas.init(std.testing.allocator);
    defer canvas.deinit();
    var view = try canvas.begin(.{ .cols = 0, .rows = 3 });
    try std.testing.expectEqual(0, try view.text(0, 0, "x", .{}));
    try view.fill(.{ .bg = .red });
    try expectRender(&canvas, "\n\n");
    _ = try canvas.begin(.{ .cols = 5, .rows = 0 });
    try expectRender(&canvas, "");

    view = try canvas.begin(.{ .cols = 10, .rows = 2 });
    _ = try view.text(0, 0, "👨‍👩‍👧‍👦 first", .{ .bold = true });
    const cells = canvas.cells.items.ptr;
    const bytes = canvas.bytes.items.ptr;
    try std.testing.expectError(
        error.OutOfMemory,
        canvas.begin(.{ .cols = std.math.maxInt(usize), .rows = 2 }),
    );
    view = try canvas.begin(.{ .cols = 10, .rows = 2 });
    _ = try view.text(0, 1, "next", .{});
    try std.testing.expectEqual(cells, canvas.cells.items.ptr);
    try std.testing.expectEqual(bytes, canvas.bytes.items.ptr);
    try expectRender(&canvas, "\nnext");
}
