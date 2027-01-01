//! Files in the user's sairen configuration directory.
const std = @import("std");
const platform = @import("platform");
const posix = platform.posix;
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub fn path(arena: Allocator, env: *const std.process.Environ.Map, comptime name: []const u8) ![]const u8 {
    if (env.get("SAIREN_CONFIG_DIR")) |d| return std.fmt.allocPrint(arena, "{s}/" ++ name, .{d});
    if (env.get("XDG_CONFIG_HOME")) |d| if (d.len > 0) return std.fmt.allocPrint(arena, "{s}/sairen/" ++ name, .{d});
    const home = env.get("HOME") orelse "/tmp";
    return std.fmt.allocPrint(arena, "{s}/.config/sairen/" ++ name, .{home});
}

const private: Io.File.Permissions = @fromBackingInt(@as(posix.mode_t, 0o600));

/// A migrated config directory may be a symlink. Open it normally first:
/// createDirPath rejects a symlink as its final component with NotDir.
fn parent(io: Io, file: []const u8) !Io.Dir {
    const dir = std.fs.path.dirname(file) orelse ".";
    return Io.Dir.cwd().openDir(io, dir, .{}) catch |err| switch (err) {
        error.FileNotFound => Io.Dir.cwd().createDirPathOpen(io, dir, .{}),
        else => err,
    };
}

/// Lock a sibling file across the read-modify-write: replacing the data
/// file changes its inode. Closing the lock file releases the lock.
pub fn lock(arena: Allocator, io: Io, file: []const u8) !Io.File {
    const dir = try parent(io, file);
    defer dir.close(io);
    const name = try std.mem.concat(arena, u8, &.{ std.fs.path.basename(file), ".lock" });
    return dir.createFile(io, name, .{ .truncate = false, .lock = .exclusive, .permissions = private });
}

pub fn save(io: Io, file: []const u8, bytes: []const u8) !void {
    const dir = try parent(io, file);
    defer dir.close(io);
    var tmp = try dir.createFileAtomic(io, std.fs.path.basename(file), .{ .replace = true, .permissions = private });
    defer tmp.deinit(io);
    try tmp.file.writeStreamingAll(io, bytes);
    try tmp.replace(io);
}

test "linked config directory shares the lock and atomic settings file" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(t.io, "sairen", .default_dir);
    try tmp.dir.symLink(t.io, "sairen", "linked", .{ .is_directory = true });
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const file = try std.fmt.allocPrint(arena.allocator(), ".zig-cache/tmp/{s}/linked/settings.json", .{tmp.sub_path});
    const held = try lock(arena.allocator(), t.io, file);
    defer held.close(t.io);
    try tmp.dir.access(t.io, "sairen/settings.json.lock", .{});
    try save(t.io, file, "{}");
    try save(t.io, file, "{\"trace\":false}");
    var bytes: [64]u8 = undefined;
    try t.expectEqualStrings("{\"trace\":false}", try tmp.dir.readFile(t.io, "sairen/settings.json", &bytes));
}
