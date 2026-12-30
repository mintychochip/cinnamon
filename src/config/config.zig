//! Files in the user's cinnamon configuration directory.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub fn path(arena: Allocator, env: *const std.process.Environ.Map, comptime name: []const u8) ![]const u8 {
    if (env.get("CINNAMON_CONFIG_DIR")) |d| return std.fmt.allocPrint(arena, "{s}/" ++ name, .{d});
    if (env.get("XDG_CONFIG_HOME")) |d| if (d.len > 0) return std.fmt.allocPrint(arena, "{s}/cinnamon/" ++ name, .{d});
    const home = env.get("HOME") orelse "/tmp";
    return std.fmt.allocPrint(arena, "{s}/.config/cinnamon/" ++ name, .{home});
}

const private: Io.File.Permissions = @fromBackingInt(@as(std.posix.mode_t, 0o600));

/// Lock a sibling file across the read-modify-write: replacing the data
/// file changes its inode. Closing the lock file releases the lock.
pub fn lock(arena: Allocator, io: Io, file: []const u8) !Io.File {
    try Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(file).?);
    const name = try std.mem.concat(arena, u8, &.{ file, ".lock" });
    return Io.Dir.cwd().createFile(io, name, .{ .truncate = false, .lock = .exclusive, .permissions = private });
}

pub fn save(io: Io, file: []const u8, bytes: []const u8) !void {
    var tmp = try Io.Dir.cwd().createFileAtomic(io, file, .{ .replace = true, .permissions = private, .make_path = true });
    defer tmp.deinit(io);
    try tmp.file.writeStreamingAll(io, bytes);
    try tmp.replace(io);
}
