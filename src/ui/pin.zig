//! One fixed live image viewport, owning just the last good raster.
const std = @import("std");
const Video = @import("video.zig").Video;
const Player = @import("video.zig").Player;
const tui = @import("tui");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Pin = struct {
    pub const interval_ms = 250;
    pub const max_path = 4000;
    const pixels_w = 640;
    const pixels_h = 320;
    const cols_per_row = 4; // terminal cells are roughly twice as tall as wide
    const max_rows = 12;
    const Stamp = struct {
        inode: u64,
        size: u64,
        written: i96,
        changed: i96,

        fn from(s: Io.File.Stat) Stamp {
            return .{ .inode = @intCast(s.inode), .size = s.size, .written = s.mtime.nanoseconds, .changed = s.ctime.nanoseconds };
        }
    };

    path: ?[]const u8 = null,
    player: Player = .{},
    picture: ?tui.picture.Picture = null,
    setups: std.ArrayList(u8) = .empty,
    setup_pending: bool = false,
    due: i64 = 0,
    stamp: ?Stamp = null,
    baseline_stamp: ?Stamp = null,
    hash: ?u64 = null,
    options: tui.cad.Options = .{},
    cad_active: bool = false,
    model: @import("model_view.zig") = .{},
    pending_pick: ?[2]f64 = null,
    failed_since: ?i64 = null,
    stale: bool = false,
    skipped_faces: usize = 0,
    external_buffers: bool = false,
    cache: ?Io.Writer.Allocating = null,
    key: ?FrameKey = null,

    const FrameKey = struct { cols: usize, rows: usize, hash: ?u64, state: Player.State, stale: bool };

    pub fn validPath(path: []const u8) bool {
        return path.len > 0 and path.len <= max_path and std.mem.findAny(u8, path, "\x00\r\n\t") == null and
            (std.mem.find(u8, path, "://") == null or Player.init(path).source == .stream);
    }

    pub fn set(p: *Pin, gpa: Allocator, path: []const u8) Allocator.Error!void {
        const copy = try gpa.dupe(u8, path);
        p.clear(gpa);
        p.path = copy;
        p.player = Player.init(copy);
    }

    pub fn clear(p: *Pin, gpa: Allocator) void {
        p.player.stop();
        p.model.deinit(gpa);
        if (p.path) |path| gpa.free(path);
        if (p.picture) |*picture| picture.deinit();
        if (p.cache) |*cache| cache.deinit();
        p.setups.deinit(gpa);
        p.* = .{};
    }

    pub fn exportPose(p: *const Pin, gpa: Allocator, io: Io, dest: []const u8) !void {
        if (!p.cad_active or p.stale or p.failed_since != null or p.skipped_faces != 0) return error.PartialPreview;
        const files = @import("../core/model_file.zig");
        var scene = try files.load(gpa, io, p.path orelse return error.FileChanged, p.model.pose);
        defer files.release(gpa, &scene);
        if (std.hash.Wyhash.hash(0, scene.source) != (p.hash orelse return error.FileChanged)) return error.FileChanged;
        try p.model.edit.apply(&scene.geometry);
        try @import("../tools/modeling_export.zig").exportMesh(gpa, io, &scene, dest);
    }

    pub fn selectView(p: *Pin, camera: tui.cad.View) void {
        p.setOptions(.{ .view = camera, .mode = p.options.mode });
    }

    pub const Control = enum { orbit, zoom, pan, fit, wireframe, solid, xray, uv, material };

    pub fn invalidate(p: *Pin) void {
        p.stamp = null;
        p.hash = null;
        p.key = null;
        p.due = 0;
    }

    // Commit only complete commands: a malformed adjustment must not
    // clear the last good preview or invalidate its render cache.
    pub fn adjust(p: *Pin, control: Control, args: []const u8) bool {
        if (p.path == null or p.player.source != .image) return false;
        var next = p.options;
        var words = std.mem.tokenizeAny(u8, args, " \t");
        switch (control) {
            .orbit, .pan => {
                const x = std.fmt.parseFloat(f64, words.next() orelse return false) catch return false;
                const y = std.fmt.parseFloat(f64, words.next() orelse return false) catch return false;
                if (control == .orbit) {
                    if (!(@abs(x) <= 360 and @abs(y) <= 360)) return false;
                    next.yaw = @rem(next.yaw + x, 360);
                    next.pitch = @rem(next.pitch + y, 360);
                } else {
                    next.pan_x += x;
                    next.pan_y += y;
                }
            },
            .zoom => next.zoom = std.fmt.parseFloat(f64, words.next() orelse return false) catch return false,
            .fit => {
                next.zoom = 1;
                next.pan_x = 0;
                next.pan_y = 0;
            },
            .wireframe => next.mode = .wireframe,
            .solid => next.mode = .solid,
            .xray => next.mode = .xray,
            .uv => next.mode = .uv,
            .material => next.mode = .material,
        }
        if (words.next() != null or !next.valid()) return false;
        p.setOptions(next);
        return true;
    }

    pub fn pick(p: *Pin, x: f64, y: f64) void {
        p.pending_pick = .{ x, y };
        p.invalidate();
    }

    pub fn setOptions(p: *Pin, options: tui.cad.Options) void {
        if (std.meta.eql(p.options, options)) return;
        p.options = options;
        p.invalidate();
    }

    // glTF can reference adjacent binary buffers. Only the main file is
    // watched; when it is saved again, reload even if its JSON is identical.
    const Buffers = @import("../core/model_file.zig").Buffers;

    pub fn refresh(p: *Pin, gpa: Allocator, io: Io, now: i64, graphics: bool) void {
        const path = p.path orelse return;
        if (now < p.due) return;
        p.due = now + p.interval();
        if (p.player.source == .stream) {
            if (p.player.state == .waiting) p.player.start(gpa, io, path);
            return p.advance(gpa, graphics);
        }
        if (p.model.display == .diff) {
            const stat = Io.Dir.cwd().statFile(io, p.model.baseline.?, .{}) catch null;
            const stamp: ?Stamp = if (stat) |s| Stamp.from(s) else null;
            if (!std.meta.eql(stamp, p.baseline_stamp)) {
                p.baseline_stamp = stamp;
                p.invalidate();
            }
        }
        if (p.model.playing) {
            p.model.advance(now);
            p.stamp = null;
            p.hash = null;
        }
        if (p.failed_since) |since| p.stale = now - since >= 2000;
        const dir = Io.Dir.cwd();
        // O_PATH never blocks on a FIFO. Reopen the checked inode rather
        // than the name, which an atomic save may swap under us.
        const handle = dir.openFile(io, path, .{ .path_only = true }) catch {
            if (p.picture != null and p.player.source == .image and p.failed_since == null) p.failed_since = now;
            p.player.stop();
            p.stamp = null;
            return;
        };
        defer handle.close(io);
        const stat = handle.stat(io) catch return;
        const stamp = Stamp.from(stat);
        if (p.stamp) |old| if (std.meta.eql(old, stamp)) return p.advance(gpa, graphics);
        p.stamp = stamp;
        if (p.player.source == .file) {
            if (stat.kind != .file or stat.size == 0) return p.player.stop();
            p.player.start(gpa, io, path);
            return;
        }
        // Keep the prior frame on every failed read or render. A short
        // grace period avoids flashing warnings during normal writes.
        if (p.failed_since == null) p.failed_since = now;
        if (stat.kind != .file or stat.size == 0 or stat.size > tui.cad.max_bytes) return;
        const file = @import("platform").reopen(io, handle) catch return;
        defer file.close(io);
        const bytes = gpa.alloc(u8, @intCast(stat.size)) catch return;
        defer gpa.free(bytes);
        const read = file.readPositionalAll(io, bytes, 0) catch return;
        if (read != bytes.len or !std.meta.eql(stamp, Stamp.from(file.stat(io) catch return))) {
            p.stamp = null; // a writer was still active; try again next tick
            return;
        }
        const hash = std.hash.Wyhash.hash(0, bytes);
        if (p.hash == hash and !p.external_buffers) {
            p.failed_since = null;
            p.stale = false;
            return;
        }
        var buffers: Buffers = .{ .io = io, .dir = std.fs.path.dirname(path) orelse "" };
        var skipped: usize = 0;
        var thumbnail = false;
        const is_model = tui.cad.recognized(bytes);
        const source: tui.picture.Raster = if (is_model) blk: {
            // A STEP file can have parseable faces before the exporter finishes.
            if (tui.cad.isStep(bytes) and !tui.cad.completeStep(bytes)) return;
            const click = p.pending_pick;
            p.pending_pick = null;
            const cad = p.model.render(gpa, io, bytes, .{ .ctx = &buffers, .load = Buffers.loadBuffer }, p.options, click, pixels_w, pixels_h) catch |e| {
                if (e != error.UnsupportedCad or !tui.cad.rhino.sniff(bytes)) return;
                const r = tui.cad.rhino.preview(gpa, bytes) catch return;
                thumbnail = true;
                break :blk .{ .width = r.width, .height = r.height, .rgba = r.rgba };
            };
            skipped = cad.skipped_faces;
            break :blk .{ .width = cad.width, .height = cad.height, .rgba = cad.rgba };
        } else if (bytes.len <= tui.picture.max_bytes)
            tui.picture.decode(gpa, bytes) catch return
        else
            return;
        defer gpa.free(source.rgba);
        const raster = tui.picture.letterbox(gpa, source, pixels_w, pixels_h) catch return;
        if (p.picture) |*picture| picture.deinit();
        p.picture = .{ .gpa = gpa, .raster = raster, .id = if (graphics) tui.picture.imageId() else 0, .graphics = graphics };
        p.hash = hash;
        p.cad_active = is_model and !thumbnail;
        if (p.cad_active and skipped == 0) p.model.history.record(gpa, bytes) catch {};
        p.model.thumbnail = thumbnail;
        p.external_buffers = buffers.used;
        p.failed_since = null;
        p.stale = false;
        p.skipped_faces = skipped;
        p.key = null;
    }

    fn advance(p: *Pin, gpa: Allocator, graphics: bool) void {
        const decoder = if (p.player.decoder) |*v| v else return;
        switch (decoder.update() catch .ended) {
            .pending => return,
            .ended => {
                p.player.stop();
                p.player.state = .ended;
            },
            .frame => {
                const hash = std.hash.Wyhash.hash(0, decoder.partial);
                if (hash == p.hash) return;
                // Swap the complete frame into the viewport. Only the first
                // frame needs another buffer. A new id invalidates placeholder
                // rows and lets Output retire the previous terminal image.
                const spare = if (p.picture) |pic| blk: {
                    if (pic.transmission) |payload| gpa.free(payload);
                    break :blk pic.raster.rgba;
                } else gpa.alloc(u8, Video.bytes) catch return;
                p.picture = .{
                    .gpa = gpa,
                    .graphics = graphics,
                    .cell_pixels = !graphics,
                    .id = if (graphics) tui.picture.imageId() else 0,
                    .raster = .{ .width = Video.width, .height = Video.height, .rgba = decoder.partial },
                };
                decoder.partial = spare;
                p.hash = hash;
            },
        }
    }

    pub fn interval(p: *const Pin) i32 {
        if (p.model.playing) return 125;
        if (p.player.decoder != null) return 100;
        return if (p.path != null) interval_ms else -1;
    }

    pub fn rows(p: *const Pin, cols: usize, height: usize, room: usize, graphics: bool) usize {
        if (p.path == null) return 0;
        const limit = if (!graphics and p.player.source != .image) @min(20, height / 2) else @min(max_rows, height / 3);
        return @min(limit, @min((cols -| 2) / cols_per_row, room));
    }

    pub fn frameSize(p: *const Pin, height: usize) tui.Size {
        const used = height -| (if (p.stale or p.skipped_faces > 0) @as(usize, 1) else p.model.rows(height));
        return .{ .cols = used * cols_per_row, .rows = used };
    }

    pub fn frame(p: *Pin, gpa: Allocator, canvas: *tui.Canvas, cols: usize, height: usize) ![]const u8 {
        const key: FrameKey = .{ .cols = cols, .rows = height, .hash = p.hash, .state = p.player.state, .stale = p.stale };
        if (p.key) |old| if (std.meta.eql(old, key)) return p.cache.?.written();
        if (p.cache == null) p.cache = .init(gpa);
        const cache = &p.cache.?;
        p.key = null;
        cache.writer.end = 0;
        const view = try canvas.begin(.{ .cols = cols, .rows = height });
        if (p.picture) |*picture| {
            const warning = p.stale or p.skipped_faces > 0;
            const size = p.frameSize(height);
            const rows_used = size.rows;
            const width = size.cols;
            if (rows_used > 0) try picture.draw(view.sub((cols - width) / 2, 0, width, rows_used));
            if (!warning) for (rows_used..height) |row| {
                var label: [512]u8 = undefined;
                _ = try tui.drawPreview(view.sub(0, row, cols, 1), p.model.label(&label, row - rows_used), .{ .dim = true });
            };
            if (warning) {
                var buf: [96]u8 = undefined;
                const text = if (p.stale) "Preview stale · showing last successful render" else try std.fmt.bufPrint(&buf, "Partial preview · skipped {d} STEP faces", .{p.skipped_faces});
                _ = try tui.drawPreview(view.sub(0, rows_used, cols, 1), text, .{ .fg = .yellow });
            }
        } else if (p.path) |path| {
            var label: [max_path + 24]u8 = undefined;
            const text = if (p.stale) "Cannot preview file · waiting for a new save" else if (p.player.source != .image) p.player.message() else std.fmt.bufPrint(&label, "Waiting for {s}…", .{std.fs.path.basename(path)}) catch unreachable;
            const x = (cols -| tui.textWidth(text)) / 2;
            _ = try tui.drawPreview(view.sub(x, height / 2, cols - x, 1), text, .{ .dim = true });
        }
        p.setups.clearRetainingCapacity();
        try canvas.takeSetups(gpa, &p.setups);
        p.setup_pending = p.setups.items.len > 0;
        try canvas.write(&cache.writer);
        p.key = key;
        return cache.written();
    }
};

test "modeling controls accumulate, validate atomically and reset with a new pin" {
    const gpa = std.testing.allocator;
    var pin: Pin = .{};
    defer pin.clear(gpa);
    try std.testing.expect(!pin.adjust(.zoom, "2"));
    try pin.set(gpa, "part.step");
    pin.selectView(.front);
    try std.testing.expect(pin.adjust(.orbit, "350 -20"));
    try std.testing.expect(pin.adjust(.orbit, "30 10"));
    try std.testing.expect(pin.adjust(.pan, "10 20"));
    try std.testing.expect(pin.adjust(.pan, "-5 -10"));
    try std.testing.expect(pin.adjust(.zoom, "2.5"));
    try std.testing.expect(pin.adjust(.wireframe, ""));
    const before = pin.options;
    try std.testing.expect(before.pan_x == 5 and before.pan_y == 10 and before.zoom == 2.5);
    pin.hash = 42;
    try std.testing.expect(!pin.adjust(.zoom, "nan"));
    try std.testing.expect(!pin.adjust(.zoom, "33"));
    try std.testing.expect(!pin.adjust(.orbit, "30"));
    try std.testing.expect(!pin.adjust(.pan, "1 2 3"));
    try std.testing.expect(!pin.adjust(.pan, "0 inf"));
    try std.testing.expect(!pin.adjust(.solid, "oops"));
    try std.testing.expectEqualDeep(before, pin.options);
    try std.testing.expect(pin.hash == 42);
    try std.testing.expect(pin.adjust(.fit, ""));
    try std.testing.expect(pin.hash == null);
    try std.testing.expectEqualDeep(tui.cad.Options{ .view = .front, .mode = .wireframe, .yaw = 20, .pitch = -10 }, pin.options);
    pin.selectView(.top);
    try std.testing.expectEqualDeep(tui.cad.Options{ .view = .top, .mode = .wireframe }, pin.options);
    try pin.set(gpa, "next.obj");
    try std.testing.expectEqualDeep(tui.cad.Options{}, pin.options);
}
