//! What a live layer's project looked like when the layer was made: each
//! file's inode and change time, so `/review` can prove that a file is still
//! the one the layer started from. Contents aren't read, only written out if
//! they're dirty: until then a program that has a file mapped can keep
//! changing it without a new change time. `vfs_review.bash`
//! is the only reader, and whatever isn't in here can only be viewed.
//!
//! A line of JSON, then a block for each folder that was read in full, then
//! the SHA-256 of the blocks and that line, in this order. A block is the length of its path, the length of
//! its entries and its inode, followed by both. An entry is a kind, an inode,
//! a change time in nanoseconds and a name that ends in NUL.
//! Numbers are little-endian.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const platform = @import("platform");
const linux = platform.linux;
const posix = platform.posix;
const Str = []const u8;

pub const name = "baseline";

/// Creating a layer mustn't wait for a huge project. Folders come nearest
/// first and build output last, so what's cut is the least likely to matter.
const limit_ms = 400;
const max_entries = 400_000;
const checked_every = 16;
/// Written out at a time, with a look at the clock in between.
const step_bytes = 8 << 20;
/// Change times come from a clock that ticks up to every 10 ms. A file
/// this young could change again and keep the same one.
const settle_ns = 20 * std.time.ns_per_ms;

/// Local filesystems that keep change times in nanoseconds and set them
/// from this machine's clock, also for the first write through a mapping
/// after each write-out. tmpfs never does that.
const trusted = [_]usize{
    0xEF53, // ext4
    0x58465342, // XFS
    0x9123683E, // Btrfs
};

const output_dirs = [_]Str{ ".zig-cache", "zig-out", "zig-pkg", "node_modules", "__pycache__", ".cache", "target", "build", "dist" };

const Header = struct {
    version: u8 = 2,
    root: Str,
    boot: Str,
    /// Real time minus time since boot. Setting the clock changes it.
    offset_ns: i64,
    dev_major: u32,
    dev_minor: u32,
    /// Something was left out for time or size.
    cut: bool,
    /// Why nothing could be recorded.
    why: Str = "",
};

/// Never fails a layer: without this file its changes are view-only.
pub fn record(io: Io, layer: Io.Dir, root: Str) void {
    if (platform.is_macos or platform.is_windows) return;
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    write(arena.allocator(), io, layer, root, limit_ms) catch layer.deleteFile(io, name) catch {};
}

/// A fork shares its source's file, so it can't differ from it.
pub fn inherit(from: Io.Dir, to: Io.Dir) void {
    _ = linux.linkat(platform.fdOfHandle(from.handle), name, platform.fdOfHandle(to.handle), name, 0);
}

fn clock(id: linux.clockid_t) i64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(id, &ts);
    return @as(i64, @intCast(ts.sec)) * std.time.ns_per_s + @as(i64, @intCast(ts.nsec));
}

fn offset() i64 {
    var best: i64 = std.math.maxInt(i64);
    var found: i64 = 0;
    for (0..5) |_| {
        const before = clock(.BOOTTIME);
        const real = clock(.REALTIME);
        const took = clock(.BOOTTIME) - before;
        if (took >= best) continue;
        best = took;
        found = real - before - @divTrunc(took, 2);
    }
    return found;
}

/// Such files say they're empty, so it's read without asking for a size.
fn bootId(buf: []u8) !Str {
    const fd = try posix.openat(posix.AT.FDCWD, "/proc/sys/kernel/random/boot_id", .{ .CLOEXEC = true }, 0);
    defer _ = linux.close(fd);
    const id = std.mem.trim(u8, buf[0..try posix.read(fd, buf)], "\n");
    return if (id.len == 0) error.Unreadable else id;
}

fn changed(s: linux.Statx) i64 {
    return @as(i64, s.ctime.sec) * std.time.ns_per_s + s.ctime.nsec;
}

/// Whole seconds are a filesystem that keeps nothing finer.
fn young(s: linux.Statx, started: i64) bool {
    return changed(s) + settle_ns >= started or s.ctime.nsec == 0;
}

fn stat(fd: posix.fd_t, path: [*:0]const u8, flags: u32) !linux.Statx {
    var out: linux.Statx = undefined;
    if (posix.errno(linux.statx(fd, path, flags | linux.AT.SYMLINK_NOFOLLOW, .BASIC_STATS, &out)) != .SUCCESS or
        !out.mask.TYPE or !out.mask.INO or !out.mask.CTIME) return error.Unreadable;
    return out;
}

/// The status of a file whose pages have all been written out, so that any
/// later change to it shows in there. Null once there's no time left.
fn settled(dir: posix.fd_t, path: [*:0]const u8, deadline: i64) !?linux.Statx {
    const fd = try posix.openatZ(dir, path, .{ .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true, .NOCTTY = true }, 0);
    defer _ = linux.close(fd);
    const size = (try stat(fd, "", linux.AT.EMPTY_PATH)).size;
    var at: u64 = 0;
    while (at + step_bytes < size) : (at += step_bytes) {
        if (!platform.writeOut(fd, at, step_bytes)) return error.Unreadable;
        if (clock(.BOOTTIME) >= deadline) return null;
    }
    // The rest, and whatever was added in the meantime.
    if (!platform.writeOut(fd, at, 0)) return error.Unreadable;
    return try stat(fd, "", linux.AT.EMPTY_PATH);
}

fn write(a: Allocator, io: Io, layer: Io.Dir, root: Str, limit: i64) !void {
    const started = clock(.REALTIME);
    const deadline = clock(.BOOTTIME) + limit * std.time.ns_per_ms;
    const top = try Io.Dir.openDirAbsolute(io, root, .{ .iterate = true, .follow_symlinks = false });
    defer top.close(io);
    const at = try stat(platform.fdOfHandle(top.handle), "", linux.AT.EMPTY_PATH);
    var boot: [64]u8 = undefined;
    var head: Header = .{
        .root = root,
        .boot = try bootId(&boot),
        .offset_ns = offset(),
        .dev_major = at.dev_major,
        .dev_minor = at.dev_minor,
        .cut = false,
    };
    var body: std.ArrayList(u8) = .empty;
    var hash: std.crypto.hash.sha2.Sha256 = .init(.{});
    const fs = platform.filesystem(platform.fdOfHandle(top.handle)) orelse 0;
    if (std.mem.findScalar(usize, &trusted, fs) == null) {
        head.why = try std.fmt.allocPrint(a, "the project's filesystem (type {x}) isn't one whose change times can be trusted", .{fs});
    } else {
        const Folder = struct { path: [:0]const u8, ino: u64 };
        var queues: [2]std.ArrayList(Folder) = @splat(.empty);
        try queues[0].append(a, .{ .path = "", .ino = at.ino });
        var next: [2]usize = @splat(0);
        var entries: usize = 0;
        walk: while (true) {
            const q: usize = if (next[0] < queues[0].items.len) 0 else if (next[1] < queues[1].items.len) 1 else break;
            const folder = queues[q].items[next[q]];
            next[q] += 1;
            if (clock(.BOOTTIME) >= deadline) {
                head.cut = true;
                break;
            }
            const dir = if (folder.path.len == 0) top else top.openDir(io, folder.path, .{ .iterate = true, .follow_symlinks = false }) catch continue;
            defer if (folder.path.len > 0) dir.close(io);
            if ((stat(platform.fdOfHandle(dir.handle), "", linux.AT.EMPTY_PATH) catch continue).ino != folder.ino) continue;
            const start = body.items.len;
            try int(&body, a, u32, @intCast(folder.path.len));
            try int(&body, a, u32, 0);
            try int(&body, a, u64, folder.ino);
            try body.appendSlice(a, folder.path);
            const from = body.items.len;
            var it = dir.iterate();
            const whole = while (true) {
                const entry = (it.next(io) catch break false) orelse break true;
                entries += 1;
                if (entries > max_entries or entries % checked_every == 0 and clock(.BOOTTIME) >= deadline) {
                    body.shrinkRetainingCapacity(start);
                    head.cut = true;
                    break :walk;
                }
                const child = try a.dupeSentinel(u8, entry.name, 0);
                var s = stat(platform.fdOfHandle(dir.handle), child, 0) catch break false;
                const plain = s.mode & linux.S.IFMT == linux.S.IFREG and s.dev_major == at.dev_major and s.dev_minor == at.dev_minor;
                const ino = s.ino;
                var sure = true;
                // One that's too young can't be trusted either way.
                if (plain and !young(s, started)) {
                    if (settled(platform.fdOfHandle(dir.handle), child, deadline)) |after| {
                        s = after orelse {
                            body.shrinkRetainingCapacity(start);
                            head.cut = true;
                            break :walk;
                        };
                    } else |_| sure = false;
                    if (s.ino != ino or s.mode & linux.S.IFMT != linux.S.IFREG) sure = false;
                }
                const here = s.dev_major == at.dev_major and s.dev_minor == at.dev_minor;
                const kind: u8 = if (!here) 'x' else switch (s.mode & linux.S.IFMT) {
                    linux.S.IFDIR => 'd',
                    linux.S.IFREG => if (young(s, started)) 'r' else if (sure) 'f' else 'u',
                    else => 'x',
                };
                try body.append(a, kind);
                try int(&body, a, u64, s.ino);
                try int(&body, a, i64, changed(s));
                try body.appendSlice(a, child[0 .. child.len + 1]);
                if (kind != 'd' or std.mem.eql(u8, child, ".git")) continue;
                const last = for (output_dirs) |other| {
                    if (std.mem.eql(u8, child, other)) break true;
                } else false;
                try queues[if (last) 1 else q].append(a, .{
                    .path = if (folder.path.len == 0) child else try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ folder.path, child }, 0),
                    .ino = s.ino,
                });
            };
            if (whole) {
                std.mem.writeInt(u32, body.items[start + 4 ..][0..4], @intCast(body.items.len - from), .little);
                // Here, so that it counts against the time limit.
                hash.update(body.items[start..]);
            } else body.shrinkRetainingCapacity(start);
        }
    }

    const json = try std.json.Stringify.valueAlloc(a, head, .{});
    for ([_]Str{ json, "\n" }) |part| hash.update(part);
    const file = try layer.createFile(io, name, .{ .exclusive = true, .permissions = platform.withMode(0o600) });
    defer file.close(io);
    for ([_]Str{ json, "\n", body.items, &hash.finalResult() }) |part| try file.writeStreamingAll(io, part);
}

fn int(out: *std.ArrayList(u8), a: Allocator, comptime T: type, value: T) !void {
    var buf: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &buf, value, .little);
    try out.appendSlice(a, &buf);
}

test "a record names each file, marks young ones and ends in its own hash" {
    if (platform.is_macos or platform.is_windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "project/sub");
    try tmp.dir.createDirPath(io, "layer");
    try tmp.dir.createDirPath(io, "fork");
    try tmp.dir.writeFile(io, .{ .sub_path = "project/sub/young", .data = "x" });
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(io, "project", &buf)];
    const dir = try tmp.dir.openDir(io, "layer", .{});
    defer dir.close(io);
    record(io, dir, root);
    const text = try dir.readFileAlloc(io, name, std.testing.allocator, .limited(1 << 20));
    defer std.testing.allocator.free(text);
    const Sha256 = std.crypto.hash.sha2.Sha256;
    var digest: [Sha256.digest_length]u8 = undefined;
    const line = std.mem.findScalar(u8, text, '\n').? + 1;
    var hash: Sha256 = .init(.{});
    for ([_]Str{ text[line .. text.len - digest.len], text[0..line] }) |part| hash.update(part);
    digest = hash.finalResult();
    try std.testing.expectEqualStrings(&digest, text[text.len - digest.len ..]);
    // On a filesystem it doesn't trust, it says so and names nothing.
    if (std.mem.find(u8, text, "\"why\":\"\"") != null) {
        const at = std.mem.find(u8, text, "young\x00").?;
        try std.testing.expectEqual('r', text[at - 17]);
    } else try std.testing.expect(std.mem.find(u8, text, "young") == null);
    const other = try tmp.dir.openDir(io, "fork", .{});
    defer other.close(io);
    inherit(dir, other);
    const copy = try other.readFileAlloc(io, name, std.testing.allocator, .limited(1 << 20));
    defer std.testing.allocator.free(copy);
    try std.testing.expectEqualStrings(text, copy);
}

test "no folder is opened once there's no time left" {
    if (platform.is_macos or platform.is_windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "project/sub/deeper");
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(io, "project", &buf)];
    try write(a, io, tmp.dir, root, 0);
    const text = try tmp.dir.readFileAlloc(io, name, a, .limited(1 << 20));
    if (std.mem.find(u8, text, "\"why\":\"\"") == null) return error.SkipZigTest;
    try std.testing.expect(std.mem.find(u8, text, "\"cut\":true") != null);
    try std.testing.expectEqual(std.mem.findScalar(u8, text, '\n').? + 1 + std.crypto.hash.sha2.Sha256.digest_length, text.len);
}
