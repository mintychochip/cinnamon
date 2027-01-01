//! `grep -r` over one directory in GNU's order: readdir order, descending into
//! a directory where it appears, never following the symlinks it finds.
//! Everything is staged; any doubt discards it and leaves the search to grep.
const std = @import("std");
const Io = std.Io;
const mem = std.mem;

/// Beyond these GNU grep is the better tool anyway. The entry bound also stays
/// below the size at which gnulib's fts starts sorting a directory by inode.
pub const limits = struct {
    pub const entries = 4096;
    pub const file = 1024 * 1024;
    pub const total = 8 * 1024 * 1024;
    pub const output = 128 * 1024;
    pub const depth = 24;
};

pub fn Walk(comptime Search: type) type {
    return struct {
        io: Io,
        search: Search,
        utf8: bool,
        out: *Io.Writer,
        /// Inode of a regular file on stdout, which GNU refuses to read.
        output_inode: ?Io.File.INode,
        buffer: []u8,
        path: [4096]u8 = undefined,
        entries: usize = 0,
        total: usize = 0,
        matched: bool = false,

        const Self = @This();

        pub fn directory(w: *Self, dir: Io.Dir, len: usize, depth: usize) !void {
            if (depth == limits.depth) return error.Decline;
            // GNU reports every entry of a directory it can list but not search,
            // symlinks included, which the walk would otherwise skip silently.
            _ = try dir.statFile(w.io, ".", .{});
            var it = dir.iterate();
            while (try it.next(w.io)) |entry| {
                w.entries += 1;
                if (w.entries > limits.entries) return error.Decline;
                var end = len;
                if (w.path[end - 1] != '/') {
                    w.path[end] = '/';
                    end += 1;
                }
                if (end + entry.name.len + 1 >= w.path.len) return error.Decline;
                @memcpy(w.path[end..][0..entry.name.len], entry.name);
                end += entry.name.len;
                var kind = entry.kind;
                if (kind == .unknown) kind = (try dir.statFile(w.io, entry.name, .{ .follow_symlinks = false })).kind;
                switch (kind) {
                    .sym_link => {},
                    .directory => {
                        const child = try dir.openDir(w.io, entry.name, .{ .iterate = true, .follow_symlinks = false });
                        defer child.close(w.io);
                        try w.directory(child, end, depth + 1);
                    },
                    .file => try w.file(dir, entry.name, w.path[0..end]),
                    else => return error.Decline,
                }
            }
        }

        fn file(w: *Self, dir: Io.Dir, name: []const u8, path: []const u8) !void {
            const handle = try dir.openFile(w.io, name, .{ .follow_symlinks = false, .allow_directory = false });
            defer handle.close(w.io);
            const stat = try handle.stat(w.io);
            if (stat.kind != .file or stat.size > limits.file) return error.Decline;
            if (w.output_inode) |inode| if (stat.inode == inode) return error.Decline;
            w.total += @intCast(stat.size);
            if (w.total > limits.total) return error.Decline;
            const n = try handle.readPositionalAll(w.io, w.buffer[0..@intCast(stat.size + 1)], 0);
            if (n != stat.size) return error.Decline;
            const bytes = w.buffer[0..n];
            if (!w.search.reads(bytes, w.utf8)) return error.Decline;
            var search = w.search;
            search.path = path;
            search.label = path;
            if (try search.scan(bytes, w.out) == 0) w.matched = true;
        }
    };
}
