//! Regular local model files and adjacent glTF buffers, shared by CLI and live pins.
const std = @import("std");
const cad = @import("tui").cad;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Str = []const u8;

pub const Buffers = struct {
    io: Io,
    dir: Str,
    used: bool = false,

    pub fn loadBuffer(ctx: *anyopaque, gpa: Allocator, name: Str) ?[]u8 {
        const b: *Buffers = @ptrCast(@alignCast(ctx));
        b.used = true;
        const path = cad.assetPath(gpa, b.dir, name) catch return null;
        defer gpa.free(path);
        return read(gpa, b.io, path) catch null;
    }
};

pub fn read(gpa: Allocator, io: Io, path: Str) ![]u8 {
    const handle = try Io.Dir.cwd().openFile(io, path, .{ .path_only = true });
    defer handle.close(io);
    const stat = try handle.stat(io);
    if (stat.kind != .file) return error.NotRegularFile;
    if (stat.size > cad.max_bytes) return error.CadTooLarge;
    const file = try @import("platform").reopen(io, handle);
    defer file.close(io);
    const bytes = try gpa.alloc(u8, @intCast(stat.size));
    errdefer gpa.free(bytes);
    const n = try file.readPositionalAll(io, bytes, 0);
    const end = try file.stat(io);
    if (n != bytes.len or stat.size != end.size or stat.ctime.nanoseconds != end.ctime.nanoseconds) return error.FileChanged;
    return bytes;
}

/// Unlike cad.loadWith, this call owns the file bytes too. Pair with release.
pub fn load(gpa: Allocator, io: Io, path: Str, pose: cad.Pose) !cad.Scene {
    const bytes = try read(gpa, io, path);
    errdefer gpa.free(bytes);
    if (cad.isStep(bytes) and !cad.completeStep(bytes)) return error.IncompleteStep;
    var files: Buffers = .{ .io = io, .dir = std.fs.path.dirname(path) orelse "" };
    return cad.loadWith(gpa, bytes, .{ .ctx = &files, .load = Buffers.loadBuffer }, pose, @import("tui").picture.decodeTexture);
}

pub fn release(gpa: Allocator, scene: *cad.Scene) void {
    scene.deinit();
    gpa.free(scene.source);
}
