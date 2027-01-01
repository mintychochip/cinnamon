//! The project's instructions: the AGENTS.md, or failing that the CLAUDE.md,
//! of every directory from the repository root down to the current one, as
//! text for the system prompt. Trusting a
//! folder says nothing about the ones above it, so a file further up counts
//! only if its own folder is trusted too.

const std = @import("std");
const platform = @import("platform");
const linux = @import("platform").linux;
const Allocator = std.mem.Allocator;
const Io = std.Io;

const name = "AGENTS.md";
/// Read only in a directory whose AGENTS.md is missing or empty.
const other_name = "CLAUDE.md";
/// Reading stops with an error at this size, so it bounds each file, and
/// all of them together get no more than one file may use.
const limit = 256 * 1024;

pub const Rules = struct {
    /// Introduces `text` in the system prompt; empty without any files.
    heading: []const u8 = "",
    text: []const u8 = "",
    /// Files that didn't fit beside the ones nearer the current directory.
    left_out: []const []const u8 = &.{},
    /// Files further up that couldn't be read, each with the reason.
    unread: []const []const u8 = &.{},
    /// Files further up in folders the user hasn't trusted. Never opened.
    untrusted: []const []const u8 = &.{},
};

/// Which folders the user has trusted, by exact path.
pub const Trust = struct {
    ctx: *const anyopaque,
    allows: *const fn (*const anyopaque, []const u8) bool,
};

const File = struct { path: []const u8, text: []const u8 };
const Identity = struct { major: u32, minor: u32, inode: u64 };

/// `here` is the open directory at `cwd`. Its own file is an error when it
/// can't be read, and `failed` names it. One further up may be somebody
/// else's to fix, so it's skipped and listed. Without `trust` nothing
/// further up is read.
pub fn load(arena: Allocator, io: Io, here: Io.Dir, cwd: []const u8, trust: ?Trust, failed: *[]const u8) !Rules {
    const root = try repositoryRoot(arena, io, cwd);
    var files: std.ArrayList(File) = .empty;
    var seen: std.ArrayList(Identity) = .empty;
    var seen_paths: std.ArrayList([]const u8) = .empty;
    var left_out: std.ArrayList([]const u8) = .empty;
    var unread: std.ArrayList([]const u8) = .empty;
    var untrusted: std.ArrayList([]const u8) = .empty;
    var room: usize = limit;
    var dir = cwd;
    // Nearest first, so those files get the room, and a symlink to a file
    // further up counts where it's closest and therefore strongest.
    while (true) {
        const local = dir.len == cwd.len;
        const chosen = try choose(arena, io, here, if (local) platform.fdOfHandle(here.handle) else linux.AT.FDCWD, if (local) "" else dir);
        const path = try std.fs.path.join(arena, &.{ dir, chosen });
        if (local) failed.* = path;
        const allowed = local or (if (trust) |t| t.allows(t.ctx, dir) else false);
        const found = if (!allowed) blocked: {
            if (try unseen(arena, io, path, seen.items, seen_paths.items)) try untrusted.append(arena, path);
            break :blocked null;
        } else read(arena, io, here, if (local) chosen else path, &seen, &seen_paths) catch |err| skipped: {
            if (local or err == error.OutOfMemory) return err;
            try unread.append(arena, try std.fmt.allocPrint(arena, "{s} ({s})", .{ path, reason(err) }));
            break :skipped null;
        };
        if (found) |text| {
            // An empty file says nothing, so it isn't worth a label.
            if (text.len > room) {
                try left_out.append(arena, path);
            } else if (text.len > 0) {
                room -= text.len;
                try files.append(arena, .{ .path = path, .text = text });
            }
        }
        if (dir.len <= root.len) break;
        dir = std.fs.path.dirname(dir) orelse break;
    }
    std.mem.reverse(File, files.items);
    std.mem.reverse([]const u8, left_out.items);
    std.mem.reverse([]const u8, unread.items);
    std.mem.reverse([]const u8, untrusted.items);
    var rules = try format(arena, files.items, cwd);
    rules.left_out = left_out.items;
    rules.unread = unread.items;
    rules.untrusted = untrusted.items;
    return rules;
}

pub fn reason(err: anyerror) []const u8 {
    return switch (err) {
        error.StreamTooLong => std.fmt.comptimePrint("it's {d} KB or more", .{limit / 1024}),
        error.IsDir => "it's a directory",
        error.AccessDenied, error.PermissionDenied => "no permission",
        else => @errorName(err),
    };
}

/// The nearest directory with a `.git`, which is a file in a worktree or
/// submodule. Outside a repository it's `cwd`, so nothing above is read.
pub fn repositoryRoot(arena: Allocator, io: Io, cwd: []const u8) ![]const u8 {
    var dir = cwd;
    while (true) {
        const git = try std.fs.path.join(arena, &.{ dir, ".git" });
        if (Io.Dir.cwd().statFile(io, git, .{})) |stat| {
            if (stat.kind == .directory or stat.kind == .file) return dir;
        } else |_| {}
        dir = std.fs.path.dirname(dir) orelse return cwd;
    }
}

/// Which file speaks for `dir`, by its directory entries alone. An AGENTS.md
/// that can't be read still wins, so the problem is reported, not hidden.
fn choose(arena: Allocator, io: Io, here: Io.Dir, at: i32, dir: []const u8) ![]const u8 {
    if (comptime platform.is_windows) {
        const base = if (dir.len == 0) here else Io.Dir.cwd();
        const first = if (dir.len == 0) name else try std.fs.path.join(arena, &.{ dir, name });
        if (base.statFile(io, first, .{})) |st| {
            if (st.size > 0 or st.kind != .file) return name;
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return name,
        }
        const second = if (dir.len == 0) other_name else try std.fs.path.join(arena, &.{ dir, other_name });
        _ = base.statFile(io, second, .{}) catch |err| return if (err == error.FileNotFound) name else other_name;
        return other_name;
    }
    var stat: linux.Statx = undefined;
    const first = try std.fs.path.joinZ(arena, &.{ dir, name });
    switch (linux.errno(linux.statx(at, first, 0, .BASIC_STATS, &stat))) {
        .SUCCESS => if (stat.size > 0 or stat.mode & linux.S.IFMT != linux.S.IFREG) return name,
        .NOENT => {},
        else => return name,
    }
    const second = try std.fs.path.joinZ(arena, &.{ dir, other_name });
    return if (linux.errno(linux.statx(at, second, 0, .BASIC_STATS, &stat)) == .NOENT) name else other_name;
}

/// Whether there's a file with something in it that wasn't read by another
/// path. This only looks at the directory entry.
fn unseen(arena: Allocator, io: Io, path: []const u8, seen: []const Identity, seen_paths: []const []const u8) !bool {
    if (comptime platform.is_windows) {
        const st = Io.Dir.cwd().statFile(io, path, .{}) catch return false;
        if (st.size == 0) return false;
        const real = Io.Dir.cwd().realPathFileAlloc(io, path, arena) catch return true;
        for (seen_paths) |other| if (std.mem.eql(u8, real, other)) return false;
        return true;
    }
    var stat: linux.Statx = undefined;
    if (linux.errno(linux.statx(linux.AT.FDCWD, try arena.dupeSentinel(u8, path, 0), 0, .BASIC_STATS, &stat)) != .SUCCESS or stat.size == 0) return false;
    const id: Identity = .{ .major = stat.dev_major, .minor = stat.dev_minor, .inode = stat.ino };
    for (seen) |other| if (std.meta.eql(id, other)) return false;
    return true;
}

/// Null when there is no file, or it's one already read by another path.
fn read(arena: Allocator, io: Io, dir: Io.Dir, path: []const u8, seen: *std.ArrayList(Identity), seen_paths: *std.ArrayList([]const u8)) !?[]const u8 {
    const file = dir.openFile(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => |e| return e,
    };
    defer file.close(io);
    if (comptime platform.is_windows) {
        if (dir.realPathFileAlloc(io, path, arena)) |real| {
            for (seen_paths.items) |other| if (std.mem.eql(u8, real, other)) return null;
            try seen_paths.append(arena, real);
        } else |_| {}
    } else {
        var stat: linux.Statx = undefined;
        // Without an identity the worst case is reading the same text twice.
        if (linux.statx(platform.fdOfHandle(file.handle), "", linux.AT.EMPTY_PATH, .BASIC_STATS, &stat) == 0) {
            const id: Identity = .{ .major = stat.dev_major, .minor = stat.dev_minor, .inode = stat.ino };
            for (seen.items) |other| if (std.meta.eql(id, other)) return null;
            try seen.append(arena, id);
        }
    }
    var reader = file.reader(io, &.{});
    // This one refuses a file of exactly `limit`; allocRemaining takes it.
    return reader.interface.allocRemainingAlignedSentinel(arena, .limited(limit), .of(u8), null) catch |err| switch (err) {
        error.ReadFailed => return reader.err.?,
        else => |e| return e,
    };
}

fn format(arena: Allocator, files: []const File, cwd: []const u8) !Rules {
    if (files.len == 0) return .{};
    if (files.len == 1) {
        // The usual case keeps its original wording, and with it the
        // provider's prompt cache.
        const local = std.mem.eql(u8, std.fs.path.dirname(files[0].path) orelse "", cwd);
        return .{
            .heading = try std.fmt.allocPrint(arena, "\n\nProject instructions ({s}):\n", .{if (local) std.fs.path.basename(files[0].path) else files[0].path}),
            .text = files[0].text,
        };
    }
    var text: std.ArrayList(u8) = .empty;
    for (files, 0..) |file, i| {
        if (i > 0) try text.appendSlice(arena, "\n\n");
        try text.print(arena, "{s}:\n{s}", .{ file.path, file.text });
    }
    return .{
        .heading = "\n\nProject instructions, outermost first. Where they conflict, the deeper file wins.\n\n",
        .text = text.items,
    };
}

const testing = std.testing;

/// A tree under the test directory. Every case marks its own repository
/// root, because the build directory sits inside sairen's.
const Tree = struct {
    tmp: std.testing.TmpDir,
    arena_state: std.heap.ArenaAllocator,
    base: []const u8 = "",
    failed: []const u8 = "",
    /// Null trusts every folder.
    trusted: ?[]const []const u8 = null,

    fn normSlash(arena: Allocator, s: []const u8) ![]const u8 {
        if (comptime !platform.is_windows) return s;
        return std.mem.replaceOwned(u8, arena, s, "\\", "/");
    }

    fn allows(ctx: *const anyopaque, dir: []const u8) bool {
        const t: *const Tree = @ptrCast(@alignCast(ctx));
        for (t.trusted orelse return true) |path| {
            if (!std.mem.startsWith(u8, dir, t.base)) continue;
            const rel = dir[t.base.len..];
            if (rel.len != path.len) continue;
            var same = true;
            for (rel, path) |a, b| {
                const na = if (a == '\\') '/' else a;
                const nb = if (b == '\\') '/' else b;
                if (na != nb) {
                    same = false;
                    break;
                }
            }
            if (same) return true;
        }
        return false;
    }

    fn init() !Tree {
        var t: Tree = .{ .tmp = testing.tmpDir(.{}), .arena_state = .init(testing.allocator) };
        const arena = t.arena_state.allocator();
        t.base = try std.fs.path.join(arena, &.{ try std.process.currentPathAlloc(testing.io, arena), ".zig-cache/tmp", &t.tmp.sub_path });
        return t;
    }

    fn deinit(t: *Tree) void {
        t.tmp.cleanup();
        t.arena_state.deinit();
    }

    fn put(t: *Tree, path: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(path)) |dir| try t.tmp.dir.createDirPath(testing.io, dir);
        try t.tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
    }

    fn loadFrom(t: *Tree, path: []const u8) !Rules {
        const arena = t.arena_state.allocator();
        var here = try t.tmp.dir.openDir(testing.io, path, .{});
        defer here.close(testing.io);
        return load(arena, testing.io, here, try std.fs.path.join(arena, &.{ t.base, path }), .{ .ctx = t, .allows = allows }, &t.failed);
    }

    /// `text` with each `@` standing for the test directory.
    fn expectText(t: *Tree, text: []const u8, rules: Rules) !void {
        const a = t.arena_state.allocator();
        const expected = try normSlash(a, try std.mem.replaceOwned(u8, a, text, "@", t.base));
        const actual = try normSlash(a, rules.text);
        try testing.expectEqualStrings(expected, actual);
    }
};

test "rules run from the repository root down, and never above it" {
    var t = try Tree.init();
    defer t.deinit();
    try t.put("AGENTS.md", "above");
    try t.put("repo/AGENTS.md", "root\n");
    try t.put("repo/a/AGENTS.md", "");
    try t.put("repo/a/b/AGENTS.md", "deep \xff");
    try t.put("repo/a/b/below/AGENTS.md", "below");
    try t.put("repo/c/x", "");
    try t.tmp.dir.createDirPath(testing.io, "repo/.git");
    const nested = try t.loadFrom("repo/a/b");
    try testing.expectEqualStrings("\n\nProject instructions, outermost first. Where they conflict, the deeper file wins.\n\n", nested.heading);
    try t.expectText("@/repo/AGENTS.md:\nroot\n\n\n@/repo/a/b/AGENTS.md:\ndeep \xff", nested);
    try testing.expectEqual(@as(usize, 0), nested.left_out.len);

    // One file reads as it always has where it's local, and says where it
    // is otherwise.
    const local = try t.loadFrom("repo");
    try testing.expectEqualStrings("\n\nProject instructions (AGENTS.md):\n", local.heading);
    try testing.expectEqualStrings("root\n", local.text);
    const outer = try t.loadFrom("repo/c");
    try testing.expect(std.mem.endsWith(u8, try Tree.normSlash(t.arena_state.allocator(), outer.heading), "/repo/AGENTS.md):\n"));
    try testing.expectEqualStrings("root\n", outer.text);
}

test "CLAUDE.md stands in where a directory has no AGENTS.md" {
    var t = try Tree.init();
    defer t.deinit();
    try t.put("repo/.git", "");
    try t.put("repo/CLAUDE.md", "claude root");
    try t.put("repo/a/AGENTS.md", "agents");
    try t.put("repo/a/CLAUDE.md", "not this");
    try t.put("repo/a/b/AGENTS.md", "");
    try t.put("repo/a/b/CLAUDE.md", "beside an empty one");
    try t.expectText("@/repo/CLAUDE.md:\nclaude root\n\n@/repo/a/AGENTS.md:\nagents\n\n@/repo/a/b/CLAUDE.md:\nbeside an empty one", try t.loadFrom("repo/a/b"));
    const local = try t.loadFrom("repo");
    try testing.expectEqualStrings("\n\nProject instructions (CLAUDE.md):\n", local.heading);

    // Trust covers it by the same rule.
    t.trusted = &.{};
    const wary = try t.loadFrom("repo/a");
    try testing.expectEqualStrings("agents", wary.text);
    try testing.expect(std.mem.endsWith(u8, try Tree.normSlash(t.arena_state.allocator(), wary.untrusted[0]), "/repo/CLAUDE.md"));

    // An AGENTS.md read by another path already, or one that can't be
    // read, isn't a missing one.
    t.trusted = null;
    try t.tmp.dir.createDirPath(testing.io, "repo/c/d");
    try t.put("repo/c/AGENTS.md", "shared");
    try t.tmp.dir.symLink(testing.io, "../AGENTS.md", "repo/c/d/AGENTS.md", .{});
    try t.put("repo/c/CLAUDE.md", "not this either");
    try t.expectText("@/repo/CLAUDE.md:\nclaude root\n\n@/repo/c/d/AGENTS.md:\nshared", try t.loadFrom("repo/c/d"));
    try t.tmp.dir.deleteFile(testing.io, "repo/a/AGENTS.md");
    try t.tmp.dir.createDirPath(testing.io, "repo/a/AGENTS.md");
    try testing.expectError(error.IsDir, t.loadFrom("repo/a"));
}

test "a .git file marks a root too, and outside a repository only the current directory counts" {
    var t = try Tree.init();
    defer t.deinit();
    try t.put("repo/AGENTS.md", "outer");
    try t.put("repo/linked/.git", "gitdir: ../.git/worktrees/linked\n");
    try t.put("repo/linked/AGENTS.md", "linked");
    try t.put("repo/linked/src/x", "");
    try t.tmp.dir.createDirPath(testing.io, "repo/.git");
    try testing.expectEqualStrings("linked", (try t.loadFrom("repo/linked/src")).text);

    const arena = t.arena_state.allocator();
    try testing.expectEqualStrings("/nowhere/deep", try repositoryRoot(arena, testing.io, "/nowhere/deep"));
    var here = try t.tmp.dir.openDir(testing.io, "repo", .{});
    defer here.close(testing.io);
    try testing.expectEqualStrings("outer", (try load(arena, testing.io, here, "/nowhere/deep", null, &t.failed)).text);
    try testing.expectEqualStrings("", (try load(arena, testing.io, t.tmp.dir, "/nowhere/deep", null, &t.failed)).heading);
}

test "a folder further up needs trust of its own" {
    var t = try Tree.init();
    defer t.deinit();
    try t.put("repo/.git", "");
    try t.put("repo/AGENTS.md", "root");
    try t.put("repo/a/AGENTS.md", "middle");
    try t.put("repo/a/empty/AGENTS.md", "");
    try t.put("repo/a/empty/here/AGENTS.md", "here");
    // Trust in the folder itself, or in one beside or above the file's own,
    // doesn't carry over.
    t.trusted = &.{ "/repo/a/empty/here", "/repo/a", "" };
    const some = try t.loadFrom("repo/a/empty/here");
    try t.expectText("@/repo/a/AGENTS.md:\nmiddle\n\n@/repo/a/empty/here/AGENTS.md:\nhere", some);
    try testing.expectEqual(@as(usize, 1), some.untrusted.len);
    try testing.expect(std.mem.endsWith(u8, try Tree.normSlash(t.arena_state.allocator(), some.untrusted[0]), "/repo/AGENTS.md"));
    // Nobody to ask about trust means none.
    const arena = t.arena_state.allocator();
    var here = try t.tmp.dir.openDir(testing.io, "repo/a", .{});
    defer here.close(testing.io);
    const alone = try load(arena, testing.io, here, try std.fs.path.join(arena, &.{ t.base, "repo/a" }), null, &t.failed);
    try testing.expectEqualStrings("middle", alone.text);
    try testing.expectEqual(@as(usize, 1), alone.untrusted.len);
    // The trusted folder's own link to it is the user's choice, once.
    try t.tmp.dir.deleteFile(testing.io, "repo/a/AGENTS.md");
    try t.tmp.dir.symLink(testing.io, "../AGENTS.md", "repo/a/AGENTS.md", .{});
    t.trusted = &.{};
    const linked = try t.loadFrom("repo/a");
    try testing.expectEqualStrings("root", linked.text);
    try testing.expectEqual(@as(usize, 0), linked.untrusted.len);
}

test "one file behind two paths counts once, at its deepest" {
    var t = try Tree.init();
    defer t.deinit();
    try t.put(".git", "");
    try t.put("AGENTS.md", "root");
    try t.put("a/AGENTS.md", "middle");
    try t.tmp.dir.createDirPath(testing.io, "a/b/c");
    try t.tmp.dir.symLink(testing.io, "../../AGENTS.md", "a/b/AGENTS.md", .{});
    try t.tmp.dir.symLink(testing.io, "missing", "a/b/c/AGENTS.md", .{});
    try t.expectText("@/a/AGENTS.md:\nmiddle\n\n@/a/b/AGENTS.md:\nroot", try t.loadFrom("a/b/c"));
}

test "the nearest rules get the room, and only a bad file right here is an error" {
    var t = try Tree.init();
    defer t.deinit();
    const big = try testing.allocator.alloc(u8, limit);
    defer testing.allocator.free(big);
    @memset(big, 'x');
    try t.put(".git", "");
    try t.put("AGENTS.md", "small");
    try t.put("a/AGENTS.md", big[0 .. limit / 2]);
    try t.put("a/b/AGENTS.md", big[0 .. limit / 2 + 1]);
    const rules = try t.loadFrom("a/b");
    try testing.expectEqual(@as(usize, 1), rules.left_out.len);
    try testing.expect(std.mem.endsWith(u8, try Tree.normSlash(t.arena_state.allocator(), rules.left_out[0]), "/a/AGENTS.md"));
    try testing.expect(std.mem.find(u8, rules.text, "small") != null);

    // Further up, files that can't be read are skipped and named.
    try t.put("AGENTS.md", big);
    try t.tmp.dir.deleteFile(testing.io, "a/AGENTS.md");
    try t.tmp.dir.createDirPath(testing.io, "a/AGENTS.md");
    const skipped = try t.loadFrom("a/b");
    try testing.expectEqualStrings(big[0 .. limit / 2 + 1], skipped.text);
    try testing.expectEqual(@as(usize, 2), skipped.unread.len);
    try testing.expect(std.mem.endsWith(u8, try Tree.normSlash(t.arena_state.allocator(), skipped.unread[0]), "/AGENTS.md (it's 256 KB or more)"));
    try testing.expect(std.mem.endsWith(u8, try Tree.normSlash(t.arena_state.allocator(), skipped.unread[1]), "/a/AGENTS.md (it's a directory)"));

    try testing.expectError(error.IsDir, t.loadFrom("a"));
    try testing.expect(std.mem.endsWith(u8, try Tree.normSlash(t.arena_state.allocator(), t.failed), "/a/AGENTS.md"));
    try testing.expectError(error.StreamTooLong, t.loadFrom("."));
}
