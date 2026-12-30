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
            return .{ .inode = s.inode, .size = s.size, .written = s.mtime.nanoseconds, .changed = s.ctime.nanoseconds };
        }
    };

    path: ?[]const u8 = null,
    player: Player = .{},
    picture: ?tui.picture.Picture = null,
    setups: std.ArrayList(u8) = .empty,
    setup_pending: bool = false,
    due: i64 = 0,
    stamp: ?Stamp = null,
    hash: ?u64 = null,
    cache: ?Io.Writer.Allocating = null,
    key: ?FrameKey = null,

    const FrameKey = struct { cols: usize, rows: usize, hash: ?u64, state: Player.State };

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
        if (p.path) |path| gpa.free(path);
        if (p.picture) |*picture| picture.deinit();
        if (p.cache) |*cache| cache.deinit();
        p.setups.deinit(gpa);
        p.* = .{};
    }

    pub fn refresh(p: *Pin, gpa: Allocator, io: Io, now: i64, graphics: bool) void {
        const path = p.path orelse return;
        if (now < p.due) return;
        p.due = now + p.interval();
        if (p.player.source == .stream) {
            if (p.player.state == .waiting) p.player.start(gpa, io, path);
            return p.advance(gpa, graphics);
        }
        const dir = Io.Dir.cwd();
        // O_PATH never blocks on a FIFO. Reopen the checked inode rather
        // than the name, which an atomic save may swap under us.
        const handle = dir.openFile(io, path, .{ .path_only = true }) catch {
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
        if (stat.kind != .file or stat.size == 0 or stat.size > tui.cad.max_bytes) return;
        var proc: [64]u8 = undefined;
        const fd_path = std.fmt.bufPrint(&proc, "/proc/self/fd/{d}", .{handle.handle}) catch unreachable;
        const file = dir.openFile(io, fd_path, .{}) catch return;
        defer file.close(io);
        const bytes = gpa.alloc(u8, @intCast(stat.size)) catch return;
        defer gpa.free(bytes);
        const read = file.readPositionalAll(io, bytes, 0) catch return;
        if (read != bytes.len or !std.meta.eql(stamp, Stamp.from(file.stat(io) catch return))) {
            p.stamp = null; // a writer was still active; try again next tick
            return;
        }
        const hash = std.hash.Wyhash.hash(0, bytes);
        if (p.hash == hash) return;
        // A STEP file can have parseable faces before the exporter finishes.
        const source: tui.picture.Raster = if (tui.cad.completeStep(bytes)) blk: {
            const cad = tui.cad.render(gpa, bytes, null, pixels_w, pixels_h) catch return;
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
        if (p.player.decoder != null) return 100;
        return if (p.path != null) interval_ms else -1;
    }

    pub fn rows(p: *const Pin, cols: usize, height: usize, room: usize, graphics: bool) usize {
        if (p.path == null) return 0;
        const limit = if (!graphics and p.player.source != .image) @min(20, height / 2) else @min(max_rows, height / 3);
        return @min(limit, @min((cols -| 2) / cols_per_row, room));
    }

    pub fn frame(p: *Pin, gpa: Allocator, canvas: *tui.Canvas, cols: usize, height: usize) ![]const u8 {
        const key: FrameKey = .{ .cols = cols, .rows = height, .hash = p.hash, .state = p.player.state };
        if (p.key) |old| if (std.meta.eql(old, key)) return p.cache.?.written();
        if (p.cache == null) p.cache = .init(gpa);
        const cache = &p.cache.?;
        p.key = null;
        cache.writer.end = 0;
        const view = try canvas.begin(.{ .cols = cols, .rows = height });
        if (p.picture) |*picture| {
            const width = height * cols_per_row;
            try picture.draw(view.sub((cols - width) / 2, 0, width, height));
        } else if (p.path) |path| {
            var label: [max_path + 24]u8 = undefined;
            const text = if (p.player.source != .image) p.player.message() else std.fmt.bufPrint(&label, "Waiting for {s}…", .{std.fs.path.basename(path)}) catch unreachable;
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
