//! Pictures in the transcript: PNG, JPEG, GIF, BMP, SVG and the CAD
//! formats `cad.zig` reads, decoded
//! with the standard library alone and drawn as real pixels where the
//! terminal can, half-block cells where it can't.
//!
//! Real pixels use the Kitty graphics protocol's Unicode placeholders,
//! the same mechanism the composer footer logo uses. The placeholder
//! cells are ordinary text as far as layout, diffing and scrolling are
//! concerned, so a picture commits to scrollback, replays after a
//! resize and clips at the edge of a page without anybody tracking
//! where it went. A canvas carries the transmission beside its rows
//! and writes it first; the caller only has to draw.
//!
//! Decoding is bounded before it allocates: file size belongs to the
//! loader, and dimensions, pixel counts and inflated data all have
//! ceilings here, so a hostile or simply enormous image stays a link
//! in the text instead of a memory problem. Decoded pictures shrink
//! to something a terminal can show, because keeping a 24-megapixel
//! photo around to draw it in a hundred columns helps nobody.

const std = @import("std");
const linux = @import("platform").linux;
const canvas = @import("canvas.zig");
const terminal = @import("terminal.zig");
const Svg = @import("svg.zig").Svg;
const jpeg = @import("jpeg.zig");
const cad = @import("cad.zig");

const Allocator = std.mem.Allocator;

pub const Error = error{ InvalidImage, UnsupportedImage, ImageTooLarge } || Allocator.Error;

/// The largest image file worth decoding.
pub const max_bytes = 16 << 20;
/// The largest file a loader should bother reading, which only a CAD
/// model may reach.
pub const max_file_bytes = cad.max_bytes;
pub const max_pixels: usize = 32_000_000;
const max_side: usize = 16_384;

/// Straight-alpha RGBA, four bytes a pixel, rows top to bottom.
pub const Raster = struct {
    width: usize,
    height: usize,
    rgba: []u8,
};

/// Image IDs are a global namespace on a terminal screen, so they come
/// from the pid rather than a number another program might already
/// have in scrollback. One counter serves every image in the process,
/// the footer logo included, because two counters could meet.
var next_id: u24 = 0;

pub fn imageId() u24 {
    if (next_id == 0) {
        const pid: u32 = @intCast(linux.getpid());
        next_id = @truncate(pid *% 2654435761 ^ 0x6d636f);
        if (next_id == 0) next_id = 1;
    }
    defer {
        next_id +%= 1;
        if (next_id == 0) next_id = 1;
    }
    return next_id;
}

/// One decoded picture, ready to draw at whatever width it's offered.
/// The graphics transmission is built on first use and kept, so a
/// resize resends bytes it already has instead of compressing the
/// picture again for every step of a drag.
pub const Picture = struct {
    gpa: Allocator,
    raster: Raster,
    id: u24,
    graphics: bool,
    /// Decoded from a CAD/3D model format (including a `.3dm` preview).
    is_cad: bool = false,
    /// Already sampled for half-block output (two pixels per cell).
    cell_pixels: bool = false,
    transmission: ?[]u8 = null,
    /// The terminal still holds the pixels, so drawing sends only a
    /// placement. Whoever writes the frame out keeps this true: a canvas
    /// may be measured, held back or dropped without reaching the screen.
    resident: bool = false,

    pub fn deinit(p: *Picture) void {
        p.gpa.free(p.raster.rgba);
        if (p.transmission) |t| p.gpa.free(t);
    }

    /// The cells this picture wants inside `cols` by `max_rows`. A cell
    /// is about twice as tall as it is wide, which is the measure the
    /// SVG renderer already assumes, and the graphics protocol
    /// letterboxes whatever rounding leaves over rather than
    /// stretching the picture. Small pictures keep roughly their own
    /// size at eight pixels a column instead of blowing up to the
    /// full measure.
    pub fn fit(p: *const Picture, cols: usize, max_rows: usize) terminal.Size {
        if (cols == 0 or max_rows == 0) return .{ .cols = 0, .rows = 0 };
        const w = p.raster.width;
        const h = p.raster.height;
        var c = @min(cols, @min(diacritics.len, if (p.cell_pixels) w else @max(16, (w + 7) / 8)));
        var r = @max(1, (c * h + w) / (2 * w));
        if (r > max_rows) {
            r = @min(max_rows, diacritics.len);
            c = @min(c, @max(1, r * 2 * w / h));
        }
        return .{ .cols = c, .rows = r };
    }

    /// Draw the picture fitted to `view`, anchored at its top left.
    pub fn draw(p: *Picture, view: canvas.View) !void {
        const size = p.fit(view.cols, view.rows);
        if (size.cols == 0 or size.rows == 0) return;
        if (p.graphics) try p.drawGraphics(view, size) else try p.drawBlocks(view, size);
    }

    fn drawGraphics(p: *Picture, view: canvas.View, size: terminal.Size) !void {
        if (!p.resident) {
            try view.canvas.addSetup(try p.transmit());
            try view.canvas.uploads.append(view.canvas.gpa, p);
        }
        var buf: [80]u8 = undefined;
        // A fresh virtual placement each time, under one placement id:
        // a transmission deletes the old one, and this size is the one the cells below were laid out for.
        try view.canvas.addSetup(std.fmt.bufPrint(
            &buf,
            "\x1b_Ga=p,U=1,q=2,i={d},p=1,c={d},r={d}\x1b\\",
            .{ p.id, size.cols, size.rows },
        ) catch unreachable);
        try p.drawHeld(view, size);
    }

    /// Only the cells, for a picture the terminal already holds and has
    /// placed at this size. Animation frames take turns this way without
    /// putting an escape payload among the rows.
    pub fn drawHeld(p: *const Picture, view: canvas.View, size: terminal.Size) !void {
        const style: canvas.Style = .{ .fg = .{ .rgb = .{
            @intCast(p.id >> 16), @truncate(p.id >> 8), @truncate(p.id),
        } } };
        // Each row names itself, since a page may clip the ones above it
        // or a region resend it alone. Cells after the first inherit
        // from their left neighbour: half the bytes, and the terminal
        // needn't keep a combining cluster for every cell it scrolls.
        for (0..size.rows) |y| for (0..size.cols) |x| {
            var cell: [16]u8 = undefined;
            var n: usize = 0;
            const cps = [_]u21{ 0x10eeee, diacritics[y], diacritics[0] };
            for (cps[0..if (x == 0) 3 else 1]) |cp|
                n += std.unicode.utf8Encode(cp, cell[n..]) catch unreachable;
            _ = try view.text(x, y, cell[0..n], style);
        };
    }

    /// Half-blocks: two pixels a row, each the average of the source
    /// box under it, so shrinking a photo doesn't turn it into noise.
    fn drawBlocks(p: *const Picture, view: canvas.View, size: terminal.Size) !void {
        for (0..size.rows) |y| for (0..size.cols) |x| {
            const top = p.cellPixel(size, x, 2 * y);
            const bottom = p.cellPixel(size, x, 2 * y + 1);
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
    }

    fn cellPixel(p: *const Picture, size: terminal.Size, x: usize, y: usize) ?[3]u8 {
        const r = p.raster;
        const px = average(r, x * r.width / size.cols, @max(x * r.width / size.cols + 1, (x + 1) * r.width / size.cols), y * r.height / (size.rows * 2), @max(y * r.height / (size.rows * 2) + 1, (y + 1) * r.height / (size.rows * 2)));
        // Cells have no alpha, so faint coverage keeps its hue and
        // only negligible coverage disappears, as SVG drawing does.
        return if (px[3] < 38) null else px[0..3].*;
    }

    /// The picture as a chunked, zlib-compressed transmission, built
    /// once. `q=2` keeps the terminal from answering into the editor's
    /// input, and a solid picture travels as RGB rather than paying
    /// for an alpha channel of 255s.
    fn transmit(p: *Picture) ![]const u8 {
        if (p.transmission) |t| return t;
        const r = p.raster;
        var solid = true;
        var i: usize = 3;
        while (i < r.rgba.len) : (i += 4) if (r.rgba[i] != 255) {
            solid = false;
            break;
        };
        const pixels = if (solid) blk: {
            const rgb = try p.gpa.alloc(u8, r.width * r.height * 3);
            for (0..r.width * r.height) |n| @memcpy(rgb[n * 3 ..][0..3], r.rgba[n * 4 ..][0..3]);
            break :blk rgb;
        } else r.rgba;
        defer if (solid) p.gpa.free(pixels);

        var compressed: std.Io.Writer.Allocating = .init(p.gpa);
        defer compressed.deinit();
        try compressed.ensureTotalCapacity(4096);
        const window = try p.gpa.alloc(u8, std.compress.flate.max_window_len);
        defer p.gpa.free(window);
        var flate = try std.compress.flate.Compress.init(&compressed.writer, window, .zlib, .fastest);
        try flate.writer.writeAll(pixels);
        try flate.finish();

        const encoded = try p.gpa.alloc(u8, std.base64.standard.Encoder.calcSize(compressed.written().len));
        defer p.gpa.free(encoded);
        const payload = std.base64.standard.Encoder.encode(encoded, compressed.written());
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(p.gpa);
        var at: usize = 0;
        while (at < payload.len) {
            const chunk = payload[at..@min(payload.len, at + 4096)];
            const more: u8 = @intFromBool(at + chunk.len < payload.len);
            if (at == 0) {
                try out.print(p.gpa, "\x1b_Ga=t,q=2,f={d},s={d},v={d},o=z,i={d},m={d};", .{
                    if (solid) @as(u8, 24) else 32, r.width, r.height, p.id, more,
                });
            } else {
                try out.print(p.gpa, "\x1b_Gm={d};", .{more});
            }
            try out.appendSlice(p.gpa, chunk);
            try out.appendSlice(p.gpa, "\x1b\\");
            at += chunk.len;
        }
        p.transmission = try out.toOwnedSlice(p.gpa);
        return p.transmission.?;
    }
};

/// The protocol's row and column diacritics, enough for any picture
/// this library lays out. The full table runs to 297 entries; a wider
/// placement than this wouldn't fit a transcript worth reading.
const diacritics = [_]u21{
    0x305,  0x30d,  0x30e,  0x310,  0x312,  0x33d,  0x33e,  0x33f,  0x346,  0x34a,  0x34b,  0x34c,  0x350,  0x351,  0x352,  0x357,
    0x35b,  0x363,  0x364,  0x365,  0x366,  0x367,  0x368,  0x369,  0x36a,  0x36b,  0x36c,  0x36d,  0x36e,  0x36f,  0x483,  0x484,
    0x485,  0x486,  0x487,  0x592,  0x593,  0x594,  0x595,  0x597,  0x598,  0x599,  0x59c,  0x59d,  0x59e,  0x59f,  0x5a0,  0x5a1,
    0x5a8,  0x5a9,  0x5ab,  0x5ac,  0x5af,  0x5c4,  0x610,  0x611,  0x612,  0x613,  0x614,  0x615,  0x616,  0x617,  0x657,  0x658,
    0x659,  0x65a,  0x65b,  0x65d,  0x65e,  0x6d6,  0x6d7,  0x6d8,  0x6d9,  0x6da,  0x6db,  0x6dc,  0x6df,  0x6e0,  0x6e1,  0x6e2,
    0x6e4,  0x6e7,  0x6e8,  0x6eb,  0x6ec,  0x730,  0x732,  0x733,  0x735,  0x736,  0x73a,  0x73d,  0x73f,  0x740,  0x741,  0x743,
    0x745,  0x747,  0x749,  0x74a,  0x7eb,  0x7ec,  0x7ed,  0x7ee,  0x7ef,  0x7f0,  0x7f1,  0x7f3,  0x816,  0x817,  0x818,  0x819,
    0x81b,  0x81c,  0x81d,  0x81e,  0x81f,  0x820,  0x821,  0x822,  0x823,  0x825,  0x826,  0x827,  0x829,  0x82a,  0x82b,  0x82c,
    0x82d,  0x951,  0x953,  0x954,  0xf82,  0xf83,  0xf86,  0xf87,  0x135d, 0x135e, 0x135f, 0x17dd, 0x193a, 0x1a17, 0x1a75, 0x1a76,
    0x1a77, 0x1a78, 0x1a79, 0x1a7a, 0x1a7b, 0x1a7c, 0x1b6b, 0x1b6d, 0x1b6e, 0x1b6f, 0x1b70, 0x1b71, 0x1b72, 0x1b73, 0x1cd0, 0x1cd1,
    0x1cd2, 0x1cda, 0x1cdb, 0x1ce0, 0x1dc0, 0x1dc1, 0x1dc3, 0x1dc4, 0x1dc5, 0x1dc6, 0x1dc7, 0x1dc8, 0x1dc9, 0x1dcb, 0x1dcc, 0x1dd1,
};

/// What a load produced. An SVG that shouldn't become pixels — it has
/// text, which only exists as terminal glyphs, or the terminal has no
/// graphics — comes back as its source, for the caller's own SVG
/// renderer to draw in cells. The caller owns that source.
pub const Loaded = union(enum) { picture: *Picture, svg: []u8 };

/// The pictures a session has shown, kept for as long as the
/// transcript might replay them. Entries are keyed by content rather
/// than path, because a screenshot regenerated at the same path is a
/// different picture and has to show as one, while the same file
/// shown twice shouldn't decode or transmit twice.
pub const Pictures = struct {
    gpa: Allocator,
    graphics: bool,
    loader: ?Loader = null,
    items: std.ArrayList(Entry) = .empty,
    icons: std.ArrayList(struct { source: []const u8, picture: *Picture }) = .empty,

    const Entry = struct { hash: u64, len: usize, picture: *Picture };

    /// Where file bytes come from. The library doesn't touch the
    /// filesystem: the application knows its working directory, its
    /// home, and what it's willing to read. Null means no such
    /// picture, whatever the reason, and the text simply stays text.
    /// The bytes belong to the caller's allocator and are freed here.
    pub const Loader = struct {
        ctx: *anyopaque,
        load: *const fn (*anyopaque, Allocator, []const u8) ?[]u8,
        /// The same file with no picture expected in it, for the
        /// buffers a glTF keeps beside itself.
        raw: ?*const fn (*anyopaque, Allocator, []const u8) ?[]u8 = null,
    };

    const Beside = struct {
        loader: Loader,
        dir: []const u8,

        fn load(ctx: *anyopaque, gpa: Allocator, name: []const u8) ?[]u8 {
            const b: *Beside = @ptrCast(@alignCast(ctx));
            const read = b.loader.raw orelse return null;
            const path = cad.assetPath(gpa, b.dir, name) catch return null;
            defer gpa.free(path);
            return read(b.loader.ctx, gpa, path);
        }
    };

    pub fn init(gpa: Allocator, graphics: bool) Pictures {
        return .{ .gpa = gpa, .graphics = graphics };
    }

    pub fn deinit(s: *Pictures) void {
        for (s.items.items) |entry| {
            entry.picture.deinit();
            s.gpa.destroy(entry.picture);
        }
        s.items.deinit(s.gpa);
        for (s.icons.items) |entry| {
            entry.picture.deinit();
            s.gpa.destroy(entry.picture);
        }
        s.icons.deinit(s.gpa);
    }

    /// The picture at `path`, or null where there isn't a readable one.
    pub fn file(s: *Pictures, path: []const u8) Allocator.Error!?Loaded {
        const loader = s.loader orelse return null;
        const bytes = loader.load(loader.ctx, s.gpa, path) orelse return null;
        defer s.gpa.free(bytes);
        var beside: Beside = .{ .loader = loader, .dir = std.fs.path.dirname(path) orelse "" };
        return s.decoded(bytes, .{ .ctx = &beside, .load = Beside.load });
    }

    pub fn fromBytes(s: *Pictures, bytes: []const u8) Allocator.Error!?Loaded {
        return s.decoded(bytes, null);
    }

    fn decoded(s: *Pictures, bytes: []const u8, files: ?cad.Files) Allocator.Error!?Loaded {
        if (bytes.len > max_file_bytes) return null;
        // Sidecar files can differ even with byte-identical model files.
        const format = cad.detect(bytes);
        const local = if (format) |f| switch (f) {
            .gltf, .bbmodel, .minecraft, .dae, .fbx => true,
            .mesh => |k| k == .obj,
            else => false,
        } else false;
        if (!local) if (s.cached(bytes)) |p| return .{ .picture = p };
        if (format != null) {
            const size: [2]usize = if (s.graphics) .{ 1200, 900 } else .{ 512, 384 };
            var scene = cad.loadWith(s.gpa, bytes, files, .{}, decodeTexture) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                if (err != error.UnsupportedCad or format.? != .rhino) return null;
                const thumb = cad.rhino.preview(s.gpa, bytes) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return null,
                };
                const p = try s.add(bytes, .{ .width = thumb.width, .height = thumb.height, .rgba = thumb.rgba });
                p.is_cad = true;
                return .{ .picture = p };
            };
            defer scene.deinit();
            const r = scene.geometry.render(s.gpa, size[0], size[1]) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return null,
            };
            const p = try s.add(bytes, .{ .width = r.width, .height = r.height, .rgba = r.rgba });
            p.is_cad = true;
            return .{ .picture = p };
        }
        if (bytes.len > max_bytes) return null;
        if (decode(s.gpa, bytes)) |raster| {
            return .{ .picture = try s.add(bytes, raster) };
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {},
        }
        if (!looksSvg(bytes)) return null;
        if (try s.svg(bytes)) |p| return .{ .picture = p };
        return .{ .svg = try s.gpa.dupe(u8, bytes) };
    }

    /// An SVG as real pixels, where that's both possible and faithful.
    /// Text rules it out: labels exist only as terminal glyphs at cell
    /// size, so a labelled diagram stays in cells and keeps them.
    pub fn svg(s: *Pictures, source: []const u8) Allocator.Error!?*Picture {
        if (!s.graphics) return null;
        if (s.cached(source)) |p| return p;
        var renderer = Svg.init(s.gpa);
        defer renderer.deinit();
        // Twice the pixels a wide transcript can show, so the terminal
        // scales down rather than up. The renderer's buffers go away
        // with it; only the trimmed picture stays.
        _ = renderer.render(source, .{ .cols = 1024, .rows = 512 }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        if (renderer.labels.items.len > 0) return null;
        const raster = (try renderer.toRaster(s.gpa)) orelse return null;
        const trimmed = trim(s.gpa, .{ .width = raster.width, .height = raster.height, .rgba = raster.rgba }) catch |err| {
            s.gpa.free(raster.rgba);
            return err;
        } orelse {
            s.gpa.free(raster.rgba);
            return null;
        };
        return try s.add(source, trimmed);
    }

    /// An embedded SVG as a square two-cell icon, or null without
    /// graphics: one row of half-blocks is too coarse to recognize.
    /// `source` must be static, since its address is the key.
    pub fn icon(s: *Pictures, source: []const u8) Allocator.Error!?*Picture {
        if (!s.graphics) return null;
        for (s.icons.items) |entry| if (entry.source.ptr == source.ptr) return entry.picture;
        var rendered = (try renderIcon(s.gpa, source, 64)) orelse return null;
        errdefer rendered.deinit();
        const p = try s.gpa.create(Picture);
        errdefer s.gpa.destroy(p);
        p.* = rendered;
        try s.icons.append(s.gpa, .{ .source = source, .picture = p });
        return p;
    }

    /// Rasterize transient SVG without retaining its address. The caller owns
    /// the result and can cache it by animation and frame instead.
    pub fn renderIcon(gpa: Allocator, source: []const u8, comptime side: usize) Allocator.Error!?Picture {
        var renderer = Svg.init(gpa);
        defer renderer.deinit();
        _ = renderer.render(source, .{ .cols = side, .rows = side / 2 }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        const raster = (try renderer.toRaster(gpa)) orelse return null;
        defer gpa.free(raster.rgba);
        const square = try letterbox(gpa, .{ .width = raster.width, .height = raster.height, .rgba = raster.rgba }, side, side);
        return .{ .gpa = gpa, .raster = square, .id = imageId(), .graphics = true };
    }

    fn cached(s: *Pictures, bytes: []const u8) ?*Picture {
        const hash = std.hash.Wyhash.hash(0, bytes);
        for (s.items.items) |entry|
            if (entry.hash == hash and entry.len == bytes.len) return entry.picture;
        return null;
    }

    fn add(s: *Pictures, bytes: []const u8, raster: Raster) Allocator.Error!*Picture {
        // Real pixels want enough to fill a wide, dense terminal;
        // half-blocks are a few hundred across at most, and keeping
        // more only costs memory and averaging time.
        const shrunk = try downscale(s.gpa, raster, if (s.graphics) 1600 else 512, if (s.graphics) 1200 else 512);
        errdefer s.gpa.free(shrunk.rgba);
        const p = try s.gpa.create(Picture);
        errdefer s.gpa.destroy(p);
        p.* = .{ .gpa = s.gpa, .raster = shrunk, .id = imageId(), .graphics = s.graphics };
        try s.items.append(s.gpa, .{ .hash = std.hash.Wyhash.hash(0, bytes), .len = bytes.len, .picture = p });
        return p;
    }
};

/// Whether the built-in decoders claim these bytes. A loader can use
/// this to convert the rest — WebP and friends — some other way.
pub fn native(bytes: []const u8) bool {
    return std.mem.startsWith(u8, bytes, "\x89PNG\r\n\x1a\n") or
        std.mem.startsWith(u8, bytes, "\xff\xd8\xff") or
        std.mem.startsWith(u8, bytes, "GIF8") or
        std.mem.startsWith(u8, bytes, "BM") or looksSvg(bytes) or cad.recognized(bytes);
}

fn looksSvg(bytes: []const u8) bool {
    const text = std.mem.trimStart(u8, bytes, " \t\r\n\xef\xbb\xbf");
    if (!std.mem.startsWith(u8, text, "<")) return false;
    // The root element, allowing for a declaration, a doctype and
    // comments ahead of it. The SVG renderer has the real say.
    return std.mem.find(u8, text[0..@min(text.len, 4096)], "<svg") != null;
}

pub fn decodeTexture(gpa: Allocator, bytes: []const u8) cad.Error!cad.Texture {
    if (bytes.len > max_bytes) return error.CadTooLarge;
    const raster = decode(gpa, bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ImageTooLarge => return error.CadTooLarge,
        else => return error.InvalidCad,
    };
    return .{ .width = raster.width, .height = raster.height, .rgba = raster.rgba };
}

pub fn decode(gpa: Allocator, bytes: []const u8) Error!Raster {
    if (std.mem.startsWith(u8, bytes, "\x89PNG\r\n\x1a\n")) return decodePng(gpa, bytes);
    if (std.mem.startsWith(u8, bytes, "\xff\xd8\xff")) {
        const r = jpeg.decode(gpa, bytes, max_pixels, max_side) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ImageTooLarge => return error.ImageTooLarge,
            error.UnsupportedImage => return error.UnsupportedImage,
            error.InvalidImage => return error.InvalidImage,
        };
        return .{ .width = r.width, .height = r.height, .rgba = r.rgba };
    }
    if (std.mem.startsWith(u8, bytes, "GIF8")) return decodeGif(gpa, bytes);
    if (std.mem.startsWith(u8, bytes, "BM")) return decodeBmp(gpa, bytes);
    return error.UnsupportedImage;
}

pub fn checkSize(width: usize, height: usize) Error!void {
    if (width == 0 or height == 0) return error.InvalidImage;
    if (width > max_side or height > max_side or width * height > max_pixels) return error.ImageTooLarge;
}

/// A pixel box averaged in premultiplied alpha, so transparent pixels
/// don't drag their invisible colour into the result.
fn average(r: Raster, x0: usize, x1: usize, y0: usize, y1: usize) [4]u8 {
    var sums: [4]u64 = @splat(0);
    var count: u64 = 0;
    for (y0..y1) |y| for (x0..x1) |x| {
        const px = r.rgba[(y * r.width + x) * 4 ..][0..4];
        for (0..3) |c| sums[c] += @as(u64, px[c]) * px[3];
        sums[3] += px[3];
        count += 1;
    };
    if (count == 0 or sums[3] == 0) return .{ 0, 0, 0, 0 };
    return .{
        @intCast((sums[0] + sums[3] / 2) / sums[3]),
        @intCast((sums[1] + sums[3] / 2) / sums[3]),
        @intCast((sums[2] + sums[3] / 2) / sums[3]),
        @intCast((sums[3] + count / 2) / count),
    };
}

/// `raster` shrunk to fit, by box averages rather than dropped pixels.
/// Takes ownership either way.
fn downscale(gpa: Allocator, raster: Raster, max_w: usize, max_h: usize) Allocator.Error!Raster {
    if (raster.width <= max_w and raster.height <= max_h) return raster;
    defer gpa.free(raster.rgba);
    const scale = @min(
        @as(f64, @floatFromInt(max_w)) / @as(f64, @floatFromInt(raster.width)),
        @as(f64, @floatFromInt(max_h)) / @as(f64, @floatFromInt(raster.height)),
    );
    const w = @max(1, @as(usize, @intFromFloat(@as(f64, @floatFromInt(raster.width)) * scale)));
    const h = @max(1, @as(usize, @intFromFloat(@as(f64, @floatFromInt(raster.height)) * scale)));
    const rgba = try gpa.alloc(u8, w * h * 4);
    for (0..h) |y| for (0..w) |x| {
        rgba[(y * w + x) * 4 ..][0..4].* = average(
            raster,
            x * raster.width / w,
            @max(x * raster.width / w + 1, (x + 1) * raster.width / w),
            y * raster.height / h,
            @max(y * raster.height / h + 1, (y + 1) * raster.height / h),
        );
    };
    return .{ .width = w, .height = h, .rgba = rgba };
}

/// Fit an image into an exact transparent canvas, without stretching it.
/// The source stays owned by the caller.
pub fn letterbox(gpa: Allocator, raster: Raster, width: usize, height: usize) Allocator.Error!Raster {
    const w = @max(1, @min(width, raster.width * height / raster.height));
    const h = @max(1, @min(height, raster.height * width / raster.width));
    const rgba = try gpa.alloc(u8, width * height * 4);
    @memset(rgba, 0);
    const x0 = (width - w) / 2;
    const y0 = (height - h) / 2;
    for (0..h) |y| for (0..w) |x| {
        rgba[((y + y0) * width + x + x0) * 4 ..][0..4].* = average(
            raster,
            x * raster.width / w,
            @max(x * raster.width / w + 1, (x + 1) * raster.width / w),
            y * raster.height / h,
            @max(y * raster.height / h + 1, (y + 1) * raster.height / h),
        );
    };
    return .{ .width = width, .height = height, .rgba = rgba };
}

/// The picture without its fully transparent border, or null where
/// nothing is visible. An SVG renders into the box it was offered, so
/// a tall one arrives centred in transparency the transcript
/// shouldn't spend columns on. Takes ownership only on success.
fn trim(gpa: Allocator, raster: Raster) Allocator.Error!?Raster {
    var x0 = raster.width;
    var y0 = raster.height;
    var x1: usize = 0;
    var y1: usize = 0;
    for (0..raster.height) |y| for (0..raster.width) |x| {
        if (raster.rgba[(y * raster.width + x) * 4 + 3] == 0) continue;
        x0 = @min(x0, x);
        y0 = @min(y0, y);
        x1 = @max(x1, x + 1);
        y1 = @max(y1, y + 1);
    };
    if (x1 == 0) return null;
    if (x0 == 0 and y0 == 0 and x1 == raster.width and y1 == raster.height) return raster;
    const w = x1 - x0;
    const h = y1 - y0;
    const rgba = try gpa.alloc(u8, w * h * 4);
    defer gpa.free(raster.rgba);
    for (0..h) |y|
        @memcpy(rgba[y * w * 4 ..][0 .. w * 4], raster.rgba[((y0 + y) * raster.width + x0) * 4 ..][0 .. w * 4]);
    return .{ .width = w, .height = h, .rgba = rgba };
}

// -- PNG -----------------------------------------------------------------
//
// Every colour type and bit depth the format allows, both interlacings,
// filters, palettes and tRNS. Colour management isn't here: gamma and
// profiles go unread and pixels pass through as sRGB, which is what
// screenshots and generated images already are, and close enough for
// the rest in a transcript.

const Png = struct {
    width: usize,
    height: usize,
    depth: u8,
    kind: u8,
    interlace: u8,
    palette: []const u8 = &.{},
    transparency: []const u8 = &.{},

    fn channels(p: Png) usize {
        return switch (p.kind) {
            0, 3 => 1,
            4 => 2,
            2 => 3,
            else => 4,
        };
    }
};

fn decodePng(gpa: Allocator, bytes: []const u8) Error!Raster {
    var at: usize = 8;
    var head: ?Png = null;
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(gpa);
    var ended = false;
    while (at + 12 <= bytes.len) {
        const len = std.mem.readInt(u32, bytes[at..][0..4], .big);
        const name = bytes[at + 4 ..][0..4];
        if (len > bytes.len or at + 12 + len > bytes.len) return error.InvalidImage;
        const body = bytes[at + 8 ..][0..len];
        // A bad checksum means the file isn't what it claims, and half
        // a picture is worse than the link the caller falls back to.
        var crc = std.hash.Crc32.init();
        crc.update(name);
        crc.update(body);
        if (crc.final() != std.mem.readInt(u32, bytes[at + 8 + len ..][0..4], .big)) return error.InvalidImage;
        at += 12 + len;
        if (std.mem.eql(u8, name, "IHDR")) {
            if (head != null or len != 13) return error.InvalidImage;
            head = .{
                .width = std.mem.readInt(u32, body[0..4], .big),
                .height = std.mem.readInt(u32, body[4..8], .big),
                .depth = body[8],
                .kind = body[9],
                .interlace = body[12],
            };
            const p = head.?;
            try checkSize(p.width, p.height);
            const depths: []const u8 = switch (p.kind) {
                0 => &.{ 1, 2, 4, 8, 16 },
                3 => &.{ 1, 2, 4, 8 },
                2, 4, 6 => &.{ 8, 16 },
                else => return error.UnsupportedImage,
            };
            if (std.mem.findScalar(u8, depths, p.depth) == null) return error.InvalidImage;
            if (body[10] != 0 or body[11] != 0 or p.interlace > 1) return error.UnsupportedImage;
        } else if (std.mem.eql(u8, name, "PLTE")) {
            if (head == null or len % 3 != 0 or len > 768) return error.InvalidImage;
            head.?.palette = body;
        } else if (std.mem.eql(u8, name, "tRNS")) {
            if (head == null) return error.InvalidImage;
            head.?.transparency = body;
        } else if (std.mem.eql(u8, name, "IDAT")) {
            if (head == null) return error.InvalidImage;
            if (data.items.len + len > max_bytes) return error.ImageTooLarge;
            try data.appendSlice(gpa, body);
        } else if (std.mem.eql(u8, name, "IEND")) {
            ended = true;
            break;
        }
    }
    const p = head orelse return error.InvalidImage;
    if (!ended or data.items.len == 0) return error.InvalidImage;
    if (p.kind == 3 and p.palette.len == 0) return error.InvalidImage;

    // The inflated size is known exactly from the header, so a bomb
    // gets no room to grow into: the buffer is the claim, and anything
    // that doesn't fill it exactly is invalid.
    const passes: []const [4]usize = if (p.interlace == 1) &.{
        .{ 0, 0, 8, 8 }, .{ 4, 0, 8, 8 }, .{ 0, 4, 4, 8 }, .{ 2, 0, 4, 4 },
        .{ 0, 2, 2, 4 }, .{ 1, 0, 2, 2 }, .{ 0, 1, 1, 2 },
    } else &.{.{ 0, 0, 1, 1 }};
    var total: usize = 0;
    for (passes) |pass| {
        const w = passSize(p.width, pass[0], pass[2]);
        const h = passSize(p.height, pass[1], pass[3]);
        if (w > 0 and h > 0) total += h * (1 + rowBytes(p, w));
    }
    const raw = try gpa.alloc(u8, total);
    defer gpa.free(raw);
    var input: std.Io.Reader = .fixed(data.items);
    const window = try gpa.alloc(u8, std.compress.flate.max_window_len);
    defer gpa.free(window);
    var inflate = std.compress.flate.Decompress.init(&input, .zlib, window);
    inflate.reader.readSliceAll(raw) catch return error.InvalidImage;
    // One more byte would mean the data outgrew its header.
    var extra: [1]u8 = undefined;
    if ((inflate.reader.readSliceShort(&extra) catch 0) != 0) return error.InvalidImage;

    const rgba = try gpa.alloc(u8, p.width * p.height * 4);
    errdefer gpa.free(rgba);
    @memset(rgba, 0);
    var rest = raw;
    for (passes) |pass| {
        const w = passSize(p.width, pass[0], pass[2]);
        const h = passSize(p.height, pass[1], pass[3]);
        if (w == 0 or h == 0) continue;
        const stride = rowBytes(p, w);
        const bpp = @max(1, p.channels() * p.depth / 8);
        var previous: ?[]u8 = null;
        for (0..h) |row| {
            const filter = rest[0];
            const line = rest[1..][0..stride];
            rest = rest[1 + stride ..];
            try unfilter(filter, line, previous, bpp);
            previous = line;
            const y = pass[1] + row * pass[3];
            for (0..w) |i| {
                const x = pass[0] + i * pass[2];
                rgba[(y * p.width + x) * 4 ..][0..4].* = try pngPixel(p, line, i);
            }
        }
    }
    return .{ .width = p.width, .height = p.height, .rgba = rgba };
}

fn passSize(full: usize, start: usize, step: usize) usize {
    return if (full <= start) 0 else (full - start + step - 1) / step;
}

fn rowBytes(p: Png, width: usize) usize {
    return (width * p.channels() * p.depth + 7) / 8;
}

fn unfilter(filter: u8, line: []u8, previous: ?[]u8, bpp: usize) Error!void {
    for (line, 0..) |*byte, i| {
        const left: usize = if (i >= bpp) line[i - bpp] else 0;
        const up: usize = if (previous) |prev| prev[i] else 0;
        const corner: usize = if (previous != null and i >= bpp) previous.?[i - bpp] else 0;
        const add: usize = switch (filter) {
            0 => 0,
            1 => left,
            2 => up,
            3 => (left + up) / 2,
            4 => paeth(@intCast(left), @intCast(up), @intCast(corner)),
            else => return error.InvalidImage,
        };
        byte.* = @truncate(byte.* + add);
    }
}

fn paeth(a: i32, b: i32, c: i32) usize {
    const p = a + b - c;
    const pa = @abs(p - a);
    const pb = @abs(p - b);
    const pc = @abs(p - c);
    return @intCast(if (pa <= pb and pa <= pc) a else if (pb <= pc) b else c);
}

/// One raw sample, before depth scaling: tRNS compares at full depth.
fn pngSample(p: Png, line: []const u8, index: usize) u16 {
    return switch (p.depth) {
        16 => std.mem.readInt(u16, line[index * 2 ..][0..2], .big),
        8 => line[index],
        else => blk: {
            const bit = index * p.depth;
            const shift: u3 = @intCast(8 - p.depth - bit % 8);
            const mask: u8 = @intCast((@as(usize, 1) << @intCast(p.depth)) - 1);
            break :blk (line[bit / 8] >> shift) & mask;
        },
    };
}

fn to8(depth: u8, value: u16) u8 {
    return switch (depth) {
        1 => @intCast(value * 255),
        2 => @intCast(value * 85),
        4 => @intCast(value * 17),
        8 => @intCast(value),
        else => @intCast(value >> 8),
    };
}

fn pngPixel(p: Png, line: []const u8, i: usize) Error![4]u8 {
    const base = i * p.channels();
    var samples: [4]u16 = @splat(0);
    for (0..p.channels()) |c| samples[c] = pngSample(p, line, base + c);
    const t = p.transparency;
    return switch (p.kind) {
        0 => blk: {
            const grey = to8(p.depth, samples[0]);
            const clear = t.len >= 2 and samples[0] == std.mem.readInt(u16, t[0..2], .big);
            break :blk .{ grey, grey, grey, if (clear) 0 else 255 };
        },
        2 => blk: {
            const clear = t.len >= 6 and
                samples[0] == std.mem.readInt(u16, t[0..2], .big) and
                samples[1] == std.mem.readInt(u16, t[2..4], .big) and
                samples[2] == std.mem.readInt(u16, t[4..6], .big);
            break :blk .{ to8(p.depth, samples[0]), to8(p.depth, samples[1]), to8(p.depth, samples[2]), if (clear) 0 else 255 };
        },
        3 => blk: {
            const at = @as(usize, samples[0]) * 3;
            if (at + 3 > p.palette.len) return error.InvalidImage;
            break :blk .{
                p.palette[at],                                  p.palette[at + 1], p.palette[at + 2],
                if (samples[0] < t.len) t[samples[0]] else 255,
            };
        },
        4 => blk: {
            const grey = to8(p.depth, samples[0]);
            break :blk .{ grey, grey, grey, to8(p.depth, samples[1]) };
        },
        else => .{ to8(p.depth, samples[0]), to8(p.depth, samples[1]), to8(p.depth, samples[2]), to8(p.depth, samples[3]) },
    };
}

// -- GIF -----------------------------------------------------------------
//
// The first frame, statically. Animation in scrollback would need the
// transcript to keep repainting rows it has already committed, which
// isn't a trade worth making for a coding session.

fn decodeGif(gpa: Allocator, bytes: []const u8) Error!Raster {
    if (bytes.len < 13 or (!std.mem.eql(u8, bytes[0..6], "GIF87a") and !std.mem.eql(u8, bytes[0..6], "GIF89a")))
        return error.InvalidImage;
    const width = std.mem.readInt(u16, bytes[6..8], .little);
    const height = std.mem.readInt(u16, bytes[8..10], .little);
    try checkSize(width, height);
    var at: usize = 13;
    var global: []const u8 = &.{};
    if (bytes[10] & 0x80 != 0) {
        const n = @as(usize, 3) << @intCast((bytes[10] & 7) + 1);
        if (at + n > bytes.len) return error.InvalidImage;
        global = bytes[at..][0..n];
        at += n;
    }
    var transparent: ?u8 = null;
    while (at < bytes.len) {
        switch (bytes[at]) {
            0x3b => break, // trailer, no image arrived
            0x21 => { // extension: only the graphics control matters
                if (at + 2 > bytes.len) return error.InvalidImage;
                const label = bytes[at + 1];
                at += 2;
                while (true) {
                    if (at >= bytes.len) return error.InvalidImage;
                    const n = bytes[at];
                    at += 1;
                    if (n == 0) break;
                    if (at + n > bytes.len) return error.InvalidImage;
                    if (label == 0xf9 and n >= 4 and bytes[at] & 1 != 0) transparent = bytes[at + 3];
                    at += n;
                }
            },
            0x2c => return gifFrame(gpa, bytes, at + 1, width, height, global, transparent),
            else => return error.InvalidImage,
        }
    }
    return error.InvalidImage;
}

fn gifFrame(gpa: Allocator, bytes: []const u8, start: usize, width: usize, height: usize, global: []const u8, transparent: ?u8) Error!Raster {
    var at = start;
    if (at + 9 > bytes.len) return error.InvalidImage;
    const left: usize = std.mem.readInt(u16, bytes[at..][0..2], .little);
    const top: usize = std.mem.readInt(u16, bytes[at + 2 ..][0..2], .little);
    const w: usize = std.mem.readInt(u16, bytes[at + 4 ..][0..2], .little);
    const h: usize = std.mem.readInt(u16, bytes[at + 6 ..][0..2], .little);
    const flags = bytes[at + 8];
    at += 9;
    if (w == 0 or h == 0 or left + w > width or top + h > height) return error.InvalidImage;
    var palette = global;
    if (flags & 0x80 != 0) {
        const n = @as(usize, 3) << @intCast((flags & 7) + 1);
        if (at + n > bytes.len) return error.InvalidImage;
        palette = bytes[at..][0..n];
        at += n;
    }
    if (palette.len == 0 or at >= bytes.len) return error.InvalidImage;
    const min_code = bytes[at];
    at += 1;
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(gpa);
    while (true) {
        if (at >= bytes.len) return error.InvalidImage;
        const n = bytes[at];
        at += 1;
        if (n == 0) break;
        if (at + n > bytes.len) return error.InvalidImage;
        try data.appendSlice(gpa, bytes[at..][0..n]);
        at += n;
    }
    const indices = try gpa.alloc(u8, w * h);
    defer gpa.free(indices);
    try gifLzw(data.items, min_code, indices);

    const rgba = try gpa.alloc(u8, width * height * 4);
    errdefer gpa.free(rgba);
    @memset(rgba, 0);
    // Interlaced rows arrive in four passes of eighths.
    const order: []const [2]usize = if (flags & 0x40 != 0)
        &.{ .{ 0, 8 }, .{ 4, 8 }, .{ 2, 4 }, .{ 1, 2 } }
    else
        &.{.{ 0, 1 }};
    var row: usize = 0;
    for (order) |pass| {
        var y = pass[0];
        while (y < h) : (y += pass[1]) {
            defer row += 1;
            for (0..w) |x| {
                const index = indices[row * w + x];
                if (transparent != null and index == transparent.?) continue;
                const p = @as(usize, index) * 3;
                if (p + 3 > palette.len) return error.InvalidImage;
                rgba[((top + y) * width + left + x) * 4 ..][0..4].* =
                    .{ palette[p], palette[p + 1], palette[p + 2], 255 };
            }
        }
    }
    return .{ .width = width, .height = height, .rgba = rgba };
}

fn gifLzw(data: []const u8, min_code: u8, out: []u8) Error!void {
    if (min_code < 2 or min_code > 8) return error.InvalidImage;
    const clear: usize = @as(usize, 1) << @intCast(min_code);
    const end = clear + 1;
    var prefix: [4096]i32 = @splat(-1);
    var suffix: [4096]u8 = @splat(0);
    var entries: usize = end + 1;
    var size: u6 = @intCast(min_code + 1);
    var previous: ?usize = null;
    var written: usize = 0;
    var bit: usize = 0;
    var stack: [4096]u8 = undefined;
    while (written < out.len) {
        if (bit + size > data.len * 8) return error.InvalidImage;
        var code: usize = 0;
        for (0..size) |i| {
            const b = bit + i;
            code |= @as(usize, (data[b / 8] >> @intCast(b % 8)) & 1) << @intCast(i);
        }
        bit += size;
        if (code == clear) {
            entries = end + 1;
            size = @intCast(min_code + 1);
            previous = null;
            continue;
        }
        if (code == end) break;
        if (code > entries) return error.InvalidImage;
        // The string for `code`, with the KwKwK case — a code the
        // dictionary hasn't quite reached — built from the previous
        // string plus its own first byte.
        var n: usize = 0;
        var walk = code;
        if (code == entries) {
            const prev = previous orelse return error.InvalidImage;
            var first = prev;
            while (first >= clear) first = @intCast(prefix[first]);
            stack[n] = @intCast(first);
            n += 1;
            walk = prev;
        }
        while (walk >= clear) {
            if (n >= stack.len) return error.InvalidImage;
            stack[n] = suffix[walk];
            n += 1;
            walk = @intCast(prefix[walk]);
        }
        stack[n] = @intCast(walk);
        n += 1;
        const first_byte = stack[n - 1];
        if (written + n > out.len) return error.InvalidImage;
        for (0..n) |i| out[written + i] = stack[n - 1 - i];
        written += n;
        if (previous) |prev| {
            if (entries < 4096) {
                prefix[entries] = @intCast(prev);
                suffix[entries] = first_byte;
                entries += 1;
                // Codes widen as the dictionary outgrows them, one
                // entry before the new width is strictly needed.
                if (entries == (@as(usize, 1) << @intCast(size)) and size < 12) size += 1;
            }
        }
        previous = code;
    }
    if (written != out.len) return error.InvalidImage;
}

// -- BMP -----------------------------------------------------------------

fn decodeBmp(gpa: Allocator, bytes: []const u8) Error!Raster {
    if (bytes.len < 54) return error.InvalidImage;
    const offset = std.mem.readInt(u32, bytes[10..14], .little);
    const header = std.mem.readInt(u32, bytes[14..18], .little);
    if (header < 40 or 14 + header > bytes.len) return error.UnsupportedImage;
    const signed_w = std.mem.readInt(i32, bytes[18..22], .little);
    const signed_h = std.mem.readInt(i32, bytes[22..26], .little);
    if (signed_w <= 0 or signed_h == 0) return error.InvalidImage;
    const width: usize = @intCast(signed_w);
    const height: usize = @intCast(@abs(signed_h));
    try checkSize(width, height);
    const bpp = std.mem.readInt(u16, bytes[28..30], .little);
    const compression = std.mem.readInt(u32, bytes[30..34], .little);
    if (std.mem.readInt(u16, bytes[26..28], .little) != 1) return error.InvalidImage;
    if (bpp != 8 and bpp != 24 and bpp != 32) return error.UnsupportedImage;
    if (compression != 0 and compression != 3) return error.UnsupportedImage;
    // Bitfield masks, where they exist, sit right after the header.
    var masks = [_]u32{ 0x00ff0000, 0x0000ff00, 0x000000ff, 0xff000000 };
    if (compression == 3) {
        const at = 14 + header;
        if (at + 12 > bytes.len) return error.InvalidImage;
        for (0..3) |i| masks[i] = std.mem.readInt(u32, bytes[at + i * 4 ..][0..4], .little);
        if (header >= 56) masks[3] = std.mem.readInt(u32, bytes[54..58], .little);
    }
    const palette_at = 14 + header + @as(usize, if (compression == 3 and header < 56) 12 else 0);
    const stride = (width * bpp + 31) / 32 * 4;
    if (offset > bytes.len or height * stride > bytes.len - offset) return error.InvalidImage;

    const rgba = try gpa.alloc(u8, width * height * 4);
    errdefer gpa.free(rgba);
    var any_alpha = false;
    for (0..height) |row| {
        const y = if (signed_h < 0) row else height - 1 - row;
        const line = bytes[offset + row * stride ..][0..stride];
        for (0..width) |x| {
            const px = rgba[(y * width + x) * 4 ..][0..4];
            switch (bpp) {
                8 => {
                    const at = palette_at + @as(usize, line[x]) * 4;
                    if (at + 3 > bytes.len) return error.InvalidImage;
                    px.* = .{ bytes[at + 2], bytes[at + 1], bytes[at], 255 };
                },
                24 => px.* = .{ line[x * 3 + 2], line[x * 3 + 1], line[x * 3], 255 },
                else => {
                    const value = std.mem.readInt(u32, line[x * 4 ..][0..4], .little);
                    for (0..4) |c| px[c] = bmpChannel(value, masks[c]);
                    if (px[3] != 0) any_alpha = true;
                },
            }
        }
    }
    // Plenty of 32-bit BMPs leave alpha at zero and mean opaque.
    if (bpp == 32 and !any_alpha) {
        var i: usize = 3;
        while (i < rgba.len) : (i += 4) rgba[i] = 255;
    }
    return .{ .width = width, .height = height, .rgba = rgba };
}

fn bmpChannel(value: u32, mask: u32) u8 {
    if (mask == 0) return 0;
    const shift: u5 = @intCast(@ctz(mask));
    const max = mask >> shift;
    return @intCast(((value & mask) >> shift) * 255 / max);
}

test "a CAD model is a picture and a glTF finds its buffer" {
    const gpa = std.testing.allocator;
    const Disk = struct {
        fn load(_: *anyopaque, a: Allocator, path: []const u8) ?[]u8 {
            const model = "{\"asset\":{\"version\":\"2.0\"},\"buffers\":[{\"uri\":\"t.bin\",\"byteLength\":36}]," ++
                "\"bufferViews\":[{\"buffer\":0,\"byteLength\":36}],\"accessors\":[{\"bufferView\":0,\"componentType\":5126,\"count\":3,\"type\":\"VEC3\"}]," ++
                "\"meshes\":[{\"primitives\":[{\"attributes\":{\"POSITION\":0}}]}],\"nodes\":[{\"mesh\":0}],\"scenes\":[{\"nodes\":[0]}],\"scene\":0}";
            return if (std.mem.eql(u8, path, "parts/t.gltf")) a.dupe(u8, model) catch null else null;
        }
        fn raw(_: *anyopaque, a: Allocator, path: []const u8) ?[]u8 {
            if (!std.mem.eql(u8, path, "parts/t.bin")) return null;
            const corners = [9]f32{ 0, 0, 0, 4, 0, 0, 0, 3, 2 };
            return a.dupe(u8, std.mem.asBytes(&corners)) catch null;
        }
    };
    var disk: Disk = .{};
    var s: Pictures = .init(gpa, false);
    defer s.deinit();
    s.loader = .{ .ctx = &disk, .load = Disk.load, .raw = Disk.raw };
    try std.testing.expect((try s.file("parts/t.gltf")).?.picture.raster.width > 100);

    const stl = "solid t\nfacet normal 0 0 1\nouter loop\nvertex 0 0 0\nvertex 9 0 0\nvertex 0 9 0\nendloop\nendfacet\nendsolid t\n";
    try std.testing.expect(native(stl));
    const shown = (try s.fromBytes(stl)).?.picture;
    try std.testing.expectEqual(shown, (try s.fromBytes(stl)).?.picture);
    // A claimed model that doesn't parse stays a link.
    try std.testing.expect((try s.fromBytes("ISO-10303-21;\nHEADER;\nENDSEC;\nDATA;\n#1=")) == null);
}
