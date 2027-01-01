//! Which project the session is in: its directory and checked-out branch,
//! for the composer's frame.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Project = struct {
    io: Io,
    cwd: []const u8,
    /// The directory as shown, with the home directory as `~`.
    path: []const u8,
    branch_buf: [256]u8 = undefined,

    pub fn init(arena: Allocator, io: Io, home: ?[]const u8) !Project {
        const cwd = try std.process.currentPathAlloc(io, arena);
        return .{ .io = io, .cwd = cwd, .path = try shorten(arena, cwd, home orelse "") };
    }

    /// The branch now, or a short commit when detached; empty outside a
    /// repository. It reads HEAD directly, so asking before every prompt
    /// costs no process. The result lasts until the next call.
    pub fn branch(p: *Project) []const u8 {
        return branchAt(p.io, p.cwd, &p.branch_buf);
    }
};

/// `Project.branch` for a directory that isn't this session's, which is
/// how the inbox labels another agent's folder. The result lives in `buf`.
pub fn branchAt(io: Io, cwd: []const u8, buf: []u8) []const u8 {
    var dir = cwd;
    while (true) {
        var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
        var head_buf: [512]u8 = undefined;
        if (readHead(io, dir, &path_buf, &head_buf)) |head| {
            const name = headName(head);
            const len = @min(name.len, buf.len);
            @memcpy(buf[0..len], name[0..len]);
            return buf[0..len];
        }
        dir = std.fs.path.dirname(dir) orelse return "";
    }
}

fn readHead(io: Io, dir: []const u8, path_buf: []u8, head_buf: []u8) ?[]const u8 {
    const root = Io.Dir.cwd();
    const direct = std.fmt.bufPrint(path_buf, "{s}/.git/HEAD", .{dir}) catch return null;
    if (root.readFile(io, direct, head_buf)) |head| return head else |_| {}
    // In a linked worktree or submodule `.git` is a file naming the
    // real directory, possibly relative to this one.
    var link_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const link = std.fmt.bufPrint(path_buf, "{s}/.git", .{dir}) catch return null;
    const text = root.readFile(io, link, &link_buf) catch return null;
    const prefix = "gitdir: ";
    if (!std.mem.startsWith(u8, text, prefix)) return null;
    const target = std.mem.trimEnd(u8, text[prefix.len..], "\r\n");
    const head_path = (if (std.fs.path.isAbsolute(target))
        std.fmt.bufPrint(path_buf, "{s}/HEAD", .{target})
    else
        std.fmt.bufPrint(path_buf, "{s}/{s}/HEAD", .{ dir, target })) catch return null;
    return root.readFile(io, head_path, head_buf) catch null;
}

fn shorten(arena: Allocator, cwd: []const u8, home_dir: []const u8) ![]const u8 {
    const home = std.mem.trimEnd(u8, home_dir, "/");
    if (home.len == 0 or !std.mem.startsWith(u8, cwd, home)) return cwd;
    const rest = cwd[home.len..];
    if (rest.len > 0 and rest[0] != '/') return cwd;
    return std.fmt.allocPrint(arena, "~{s}", .{rest});
}

fn headName(head: []const u8) []const u8 {
    const line = std.mem.trim(u8, head, " \r\n");
    const prefix = "ref: refs/heads/";
    if (std.mem.startsWith(u8, line, prefix)) {
        const name = line[prefix.len..];
        // What a reftable repository leaves in HEAD for older readers.
        return if (std.mem.eql(u8, name, ".invalid")) "" else name;
    }
    if (std.mem.startsWith(u8, line, "ref:")) return "";
    return line[0..@min(line.len, 7)];
}

test "the project path shortens home and HEAD names a branch or commit" {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("~/dev/cinnamon", try shorten(a, "/home/jo/dev/cinnamon", "/home/jo/"));
    try testing.expectEqualStrings("~", try shorten(a, "/home/jo", "/home/jo"));
    try testing.expectEqualStrings("/home/joan/x", try shorten(a, "/home/joan/x", "/home/jo"));
    try testing.expectEqualStrings("/srv/x", try shorten(a, "/srv/x", ""));
    try testing.expectEqualStrings("feat/x", headName("ref: refs/heads/feat/x\n"));
    try testing.expectEqualStrings("0123456", headName("0123456789abcdef\n"));
    try testing.expectEqualStrings("", headName("ref: refs/heads/.invalid\n"));
}

test "the branch is found from a subdirectory and through a worktree link" {
    const testing = std.testing;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.createDirPath(io, "repo/.git/worktrees/w");
    try tmp.dir.createDirPath(io, "repo/src/deep");
    try tmp.dir.createDirPath(io, "linked");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.git/HEAD", .data = "ref: refs/heads/main\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.git/worktrees/w/HEAD", .data = "ref: refs/heads/side\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "linked/.git", .data = "gitdir: ../repo/.git/worktrees/w\n" });
    const base = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    var p: Project = .{ .io = io, .cwd = try std.fmt.allocPrint(a, "{s}/repo/src/deep", .{base}), .path = "" };
    try testing.expectEqualStrings("main", p.branch());
    p.cwd = try std.fmt.allocPrint(a, "{s}/linked", .{base});
    try testing.expectEqualStrings("side", p.branch());
}
