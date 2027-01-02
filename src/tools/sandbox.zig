//! The optional sandbox for model-run scripts and the user's `!` commands.
//!
//! Each command gets its own Bubblewrap mount, process and IPC namespace,
//! where only the project and a private /tmp can be written. The boundary is
//! the kernel's, so a child can't leave it or turn it off, and a nested
//! sairen simply runs inside its parent's. The agent itself stays outside:
//! anything it does on the project's behalf has to be safe against files a
//! command planted there, or be refused while this is on.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Env = std.process.Environ.Map;
const Str = []const u8;
const platform = @import("platform");
const linux = platform.linux;
const posix = platform.posix;
const config = @import("../config/config.zig");
const clean = @import("mcp/wire.zig").clean;
const Trace = @import("../core/trace.zig");
const spending = @import("../core/spending.zig");

pub const Network = enum { on, off };

/// How scripts reach this binary: its /proc/PID/exe isn't visible in there.
/// A read-only mount, because a descriptor would let them change its mode.
pub const exe_path = "/run/sairen-exe";
/// The progress pipe, while stderr carries Bubblewrap's own errors.
const progress_fd = 250;
/// The first thing a script does is say that it runs at all.
pub const redirect = "exec 3>&250 2>&1 250>&-\nprintf '" ++ started ++ "\\n' >&3\n";
pub const started = "sandbox-started";
/// Bubblewrap fails when something it was to mount over has just gone.
pub const max_tries = 20;

/// Only root can create this outside, and /run is private inside.
const marker = "/run/sairen-sandbox";
/// The project without the mounts that protect parts of it, for m.vfs.
const plain_root = "/run/sairen-project";
const max_proc_net = 16 * 1024 * 1024;
const max_git_output = 256 * 1024 * 1024;
const max_repositories = 256;
/// A search this quick is repeated after every script.
const quick_scan_ms = 50;
const probe_wait_s = 15;
const private: Io.File.Permissions = @fromBackingInt(@as(posix.mode_t, 0o700));
const records = [_]Str{ "traces", "usage", "requests" };
/// Where m.mcp saves images and long results for the model to open.
const mcp_files = "mcp-files";

/// Set in the process that wraps commands.
pub var active: ?*Box = null;
/// Set there and in every sairen running inside.
pub var network: ?Network = null;
/// What this launch's flags said, for a process that takes over from it.
pub var asked: struct { on: ?bool = null, network: ?Network = null } = .{};

pub const Box = struct {
    /// Lasts as long as the sandbox.
    arena: Allocator,
    root: Str,
    /// Where it was started, which is where commands start too.
    cwd: Str = "",
    /// The host directory that commands see as /tmp.
    tmp: Str,
    /// bwrap and its fixed arguments, up to the project's own mounts.
    argv: []const Str,
    /// Fixed arguments that come after those.
    tail: []const Str = &.{},
    guard: Guard = .{},
    /// A copy of this binary, once its file has been replaced.
    exe_copy: Str = "",
    exe_copied: bool = false,
    /// Repositories that were there at the start, and any found since.
    known: std.StringArrayHashMapUnmanaged(void) = .empty,
    fresh: std.ArrayList(Str) = .empty,
    /// Whether to look everywhere after every script, or only at the end.
    quick: bool = false,
    ran: bool = false,
    /// Host paths searched for sockets that nothing lists.
    socket_dirs: []const Str,
    /// Where children leave their traces, and where those belong.
    drop: ?Str = null,
    state: Str = "",
    /// The host's directory behind m.mcp's saved files.
    mcp: Str = "",
};

/// File names can hold anything, and these end up in a terminal.
fn refuse(arena: Allocator, comptime fmt: Str, args: anytype) !?Str {
    return try clean(arena, try std.fmt.allocPrint(arena, fmt, args), 8 * 1024);
}

/// The network policy of the sandbox this process already runs in.
pub fn inside(io: Io) ?Network {
    if (platform.is_macos or platform.is_windows) return null;
    var buf: [16]u8 = undefined;
    const n = Io.Dir.readLinkAbsolute(io, marker, &buf) catch return null;
    return std.meta.stringToEnum(Network, buf[0..n]) orelse .off;
}

fn within(path: Str, dir: Str) bool {
    return std.mem.startsWith(u8, path, dir) and (path.len == dir.len or path[dir.len] == '/');
}

fn kind(io: Io, path: Str) ?Io.File.Kind {
    const stat = Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return null;
    return stat.kind;
}

fn real(arena: Allocator, io: Io, path: Str) ?Str {
    return Io.Dir.cwd().realPathFileAlloc(io, path, arena) catch null;
}

/// Finds every Git repository in the project by its files alone: .git
/// entries, and directories laid out like a bare one. What it finds becomes
/// read-only, so it either sees everything or says why it can't.
const Scan = struct {
    max_entries: usize = 4_000_000,
    wait_ms: i64 = 10_000,
    /// Not only the project's own directory.
    deep: bool = true,
    entries: usize = 0,
    took_ms: i64 = 0,
    found: std.StringArrayHashMapUnmanaged(void) = .empty,

    fn run(s: *Scan, arena: Allocator, io: Io, root: Str) !?Str {
        var temporary: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer temporary.deinit();
        const scratch = temporary.allocator();
        const began = Io.Clock.awake.now(io);
        defer s.took_ms = began.durationTo(Io.Clock.awake.now(io)).toMilliseconds();
        var left: std.ArrayList(Str) = .empty;
        try left.append(scratch, root);
        while (left.pop()) |path| {
            const dir = Io.Dir.cwd().openDir(io, path, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
                // It went away meanwhile.
                error.FileNotFound, error.NotDir, error.SymLinkLoop => continue,
                error.AccessDenied => if (try closed(scratch, path)) continue else return unseen(arena, path, err),
                else => return unseen(arena, path, err),
            };
            defer dir.close(io);
            const first = left.items.len;
            var head, var common, var objects, var refs = @as([4]bool, @splat(false));
            var it = dir.iterate();
            while (it.next(io) catch |err| return unseen(arena, path, err)) |entry| {
                s.entries += 1;
                if (s.entries > s.max_entries or (s.entries % 1024 == 0 and began.durationTo(Io.Clock.awake.now(io)).toMilliseconds() > s.wait_ms))
                    return refuse(arena, "{s} has too many files to search it for Git repositories (stopped at {d}); start in a smaller directory", .{ root, s.entries });
                // Some filesystems ignore case, and git then does too.
                if (std.ascii.eqlIgnoreCase(entry.name, ".git")) {
                    try s.found.put(arena, try std.fs.path.join(arena, &.{ path, entry.name }), {});
                    continue;
                }
                if (std.ascii.eqlIgnoreCase(entry.name, "HEAD")) head = true;
                if (std.ascii.eqlIgnoreCase(entry.name, "commondir")) common = true;
                if (std.ascii.eqlIgnoreCase(entry.name, "objects")) objects = true;
                if (std.ascii.eqlIgnoreCase(entry.name, "refs")) refs = true;
                const below = try std.fs.path.join(scratch, &.{ path, entry.name });
                if (s.deep and (entry.kind == .directory or (entry.kind == .unknown and kind(io, below) == .directory))) try left.append(scratch, below);
            }
            if (!head or !(common or (objects and refs))) continue;
            // Git prefers a working .git beside it. The rest is still searched there,
            // or planting this in the project would hide what's below.
            if (std.mem.eql(u8, path, root)) {
                if (kind(io, try std.fs.path.join(scratch, &.{ root, ".git" })) == .file or kind(io, try std.fs.path.join(scratch, &.{ root, ".git/HEAD" })) != null) continue;
            } else left.shrinkRetainingCapacity(first);
            try s.found.put(arena, try arena.dupe(u8, path), {});
        }
        return null;
    }

    /// Whether this user can neither change nor enter a directory.
    fn closed(arena: Allocator, path: Str) !bool {
        if (platform.is_macos or platform.is_windows) return false;
        const name = try arena.dupeSentinel(u8, path, 0);
        var stat: linux.Statx = undefined;
        if (linux.errno(linux.statx(linux.AT.FDCWD, name, linux.AT.SYMLINK_NOFOLLOW, .{ .UID = true }, &stat)) != .SUCCESS) return false;
        if (stat.uid == linux.getuid()) return false;
        for ([_]u32{ posix.W_OK, posix.X_OK }) |mode| if (linux.errno(linux.faccessat(linux.AT.FDCWD, name, mode, 0)) == .SUCCESS) return false;
        return true;
    }

    fn unseen(arena: Allocator, path: Str, err: anyerror) !?Str {
        return refuse(arena, "{s} can't be searched for Git repositories ({t})", .{ path, err });
    }
};

/// The project's read-only paths: Git repositories as a whole, and the files
/// in the project that their configuration has git run or read. Every
/// directory above one is a mount too, or a command could rename it away and
/// put its own in place. Nothing is ever created for this, so a path that
/// doesn't exist yet can't be protected.
const Guard = struct {
    root: Str = "",
    cwd: Str = "",
    pins: std.ArrayList(Str) = .empty,
    /// Repositories with their working trees.
    seen: std.StringArrayHashMapUnmanaged(void) = .empty,

    fn pin(g: *Guard, arena: Allocator, path: Str) !void {
        for (g.pins.items) |old| if (std.mem.eql(u8, old, path)) return;
        try g.pins.append(arena, path);
    }

    fn first(g: *Guard, arena: Allocator, name: Str) !bool {
        return !(try g.seen.getOrPut(arena, name)).found_existing;
    }

    /// Protects what `path` leads to if commands could change it. Links in
    /// `fixed` can't be swapped. Returns why it can't be protected.
    fn protect(g: *Guard, arena: Allocator, io: Io, path: Str, fixed: Str, what: Str) !?Str {
        const at = try follow(arena, io, path, g.root, fixed) orelse return refuse(arena, "{s} {s} has too many symbolic links", .{ what, path });
        if (at.linked) return refuse(arena, "{s} {s} goes through a symbolic link in the project, which commands could change", .{ what, path });
        if (!within(at.path, g.root)) return null;
        if (std.mem.eql(u8, at.path, g.root)) return refuse(arena, "{s} {s} holds the whole project, so it can't be protected", .{ what, path });
        // Nothing can appear in what's read-only already.
        for (g.pins.items) |above| if (within(at.path, above)) return null;
        if (kind(io, at.path) == null) return refuse(arena, "{s} {s} doesn't exist, so commands could create it; create it, or remove what names it", .{ what, path });
        try g.pin(arena, at.path);
        return null;
    }

    /// The same for each link in a directory that's read-only itself.
    fn protectLinks(g: *Guard, arena: Allocator, io: Io, path: Str, what: Str) !?Str {
        const target = real(arena, io, path) orelse return null;
        const dir = Io.Dir.cwd().openDir(io, target, .{ .iterate = true }) catch |err| return switch (err) {
            error.FileNotFound, error.NotDir => null,
            else => refuse(arena, "{s} can't be read ({t})", .{ target, err }),
        };
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (entry.kind != .sym_link) continue;
            if (try g.protect(arena, io, try std.fs.path.join(arena, &.{ target, entry.name }), target, what)) |why| return why;
        }
        return null;
    }

    fn protectHooks(g: *Guard, arena: Allocator, io: Io, path: Str) !?Str {
        return try g.protect(arena, io, path, "", "the Git hooks directory") orelse g.protectLinks(arena, io, path, "the Git hook");
    }

    /// Everything the scan found, and what applies to the project from outside.
    fn survey(g: *Guard, arena: Allocator, io: Io, env: *const Env, found: []const Str) !?Str {
        if (found.len > max_repositories) return refuse(arena, "{s} holds {d} Git repositories, and only {d} can be protected; start in a smaller directory", .{ g.root, found.len, max_repositories });
        for (found) |path| try g.pin(arena, path);
        for (found) |path| {
            if (try if (std.ascii.eqlIgnoreCase(std.fs.path.basename(path), ".git")) g.dotGit(arena, io, env, path) else g.repository(arena, io, env, path, null)) |why| return why;
        }
        const home = env.get("HOME") orelse "";
        const own = env.get("GIT_CONFIG_GLOBAL") orelse "";
        const settings = env.get("XDG_CONFIG_HOME") orelse "";
        const files = [_]Str{
            if (own.len > 0) own else try std.fs.path.join(arena, &.{ home, ".gitconfig" }),
            if (own.len > 0) own else try std.fs.path.join(arena, &.{ if (settings.len > 0) settings else try std.fs.path.join(arena, &.{ home, ".config" }), "git/config" }),
        };
        for (files) |path| if (std.fs.path.isAbsolute(path)) if (try g.protect(arena, io, path, "", "your Git configuration")) |why| return why;

        // Without a repository of its own, the project can be part of one above.
        var dir: ?Str = g.root;
        while (dir) |path| : (dir = std.fs.path.dirname(path)) {
            const dot_git = try std.fs.path.join(arena, &.{ path, ".git" });
            if (kind(io, dot_git) == null) continue;
            return if (std.mem.eql(u8, path, g.root)) null else g.dotGit(arena, io, env, dot_git);
        }
        if (found.len == 0 and try find(arena, io, env, g.root, "git") == null) return null;
        return g.configured(arena, io, env, null, null);
    }

    /// A .git directory, or a file that names one.
    fn dotGit(g: *Guard, arena: Allocator, io: Io, env: *const Env, dot_git: Str) !?Str {
        const tree = std.fs.path.dirname(dot_git).?;
        var dir = dot_git;
        switch (kind(io, dot_git) orelse return null) {
            .directory => {},
            .file => {
                const text = Io.Dir.cwd().readFileAlloc(io, dot_git, arena, .limited(16 * 1024)) catch |err| return refuse(arena, "{s} can't be read ({t})", .{ dot_git, err });
                const name = std.mem.cutPrefix(u8, std.mem.trimEnd(u8, text, "\r\n"), "gitdir: ") orelse return null;
                dir = if (std.fs.path.isAbsolute(name)) name else try std.fs.path.join(arena, &.{ tree, name });
                if (try g.protect(arena, io, dir, "", "the Git repository")) |why| return why;
            },
            else => if (within(dot_git, g.root)) return refuse(arena, "{s} is a symbolic link, so its repository can't be protected", .{dot_git}),
        }
        return g.repository(arena, io, env, real(arena, io, dir) orelse return null, tree);
    }

    /// What a repository leads to outside its own directory.
    fn repository(g: *Guard, arena: Allocator, io: Io, env: *const Env, dir: Str, tree: ?Str) anyerror!?Str {
        if (!try g.first(arena, try std.mem.concat(arena, u8, &.{ dir, "\n", tree orelse "" }))) return null;
        if (try g.protectLinks(arena, io, dir, "the Git repository's")) |why| return why;
        if (try g.protectLinks(arena, io, try std.fs.path.join(arena, &.{ dir, "hooks" }), "the Git hook")) |why| return why;
        const link = try std.fs.path.join(arena, &.{ dir, "commondir" });
        if (kind(io, link) != null) {
            const text = Io.Dir.cwd().readFileAlloc(io, link, arena, .limited(16 * 1024)) catch |err| return refuse(arena, "{s} can't be read ({t})", .{ link, err });
            const name = std.mem.trimEnd(u8, text, "\r\n");
            const common = if (std.fs.path.isAbsolute(name)) name else try std.fs.path.join(arena, &.{ dir, name });
            if (try g.protect(arena, io, common, "", "the Git repository")) |why| return why;
            if (real(arena, io, common)) |path| if (try g.repository(arena, io, env, path, null)) |why| return why;
        }
        // Git doesn't take it for a repository, and commands can't make it one.
        if (kind(io, try std.fs.path.join(arena, &.{ dir, "HEAD" })) == null) return null;
        if (try g.configured(arena, io, env, dir, tree)) |why| return why;
        if (tree) |path| if (within(path, g.root)) if (try g.submodules(arena, io, env, dir, path)) |why| return why;

        // Other working trees, whose own configuration can name hooks here.
        const list = try std.fs.path.join(arena, &.{ dir, "worktrees" });
        const trees = Io.Dir.cwd().openDir(io, list, .{ .iterate = true }) catch |err| return switch (err) {
            error.FileNotFound, error.NotDir => null,
            else => refuse(arena, "{s} can't be read ({t})", .{ list, err }),
        };
        defer trees.close(io);
        var it = trees.iterate();
        while (try it.next(io)) |record| {
            const own = try std.fs.path.join(arena, &.{ list, record.name });
            const text = Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(arena, &.{ own, "gitdir" }), arena, .limited(16 * 1024)) catch continue;
            const place = real(arena, io, std.fs.path.dirname(try std.fs.path.resolve(arena, &.{ own, std.mem.trimEnd(u8, text, "\r\n") })) orelse continue) orelse continue;
            if (!within(place, g.root) and kind(io, try std.fs.path.join(arena, &.{ own, "config.worktree" })) == null) continue;
            if (try g.repository(arena, io, env, real(arena, io, own) orelse continue, place)) |why| return why;
        }
        return null;
    }

    /// Hooks and included files that a repository's configuration names, or
    /// without one the user's. Every value counts, since a condition or a
    /// later one can change which applies.
    fn configured(g: *Guard, arena: Allocator, io: Io, env: *const Env, dir: ?Str, tree: ?Str) !?Str {
        const wanted = [_]Str{ "config", "-z", "--show-origin", "--get-regexp", "^(core\\.(hookspath|worktree)|include\\.path|includeif\\..*\\.path)$" };
        var files: std.ArrayList(Str) = .empty;
        var hooks: std.ArrayList(Str) = .empty;
        var trees: std.ArrayList(Str) = .empty;
        if (tree orelse dir) |path| try trees.append(arena, path);
        const at: []const Str = if (dir) |path| &.{try std.fmt.allocPrint(arena, "--git-dir={s}", .{path})} else &.{ "-C", g.root };
        switch (try git(arena, io, env, g.root, try std.mem.concat(arena, Str, &.{ at, &wanted }))) {
            .ok => |text| if (try g.entries(arena, io, env, dir, text, &files, &hooks, &trees)) |why| return why,
            // Git outside fails the same way, and commands can't repair it.
            .failed => |why| if (dir == null or std.mem.eql(u8, tree orelse "", g.root)) return refuse(arena, "git can't read the configuration of {s}: {s}", .{ dir orelse g.root, why }),
            .broken => |why| return refuse(arena, "git doesn't work: {s}", .{why}),
        }
        var i: usize = 0;
        while (i < files.items.len) : (i += 1) switch (try git(arena, io, env, g.root, try std.mem.concat(arena, Str, &.{ wanted[0..1], &.{ "--file", files.items[i] }, wanted[1..] }))) {
            .ok => |text| if (try g.entries(arena, io, env, dir, text, &files, &hooks, &trees)) |why| return why,
            .failed => {},
            .broken => |why| return refuse(arena, "git doesn't work: {s}", .{why}),
        };
        for (hooks.items) |value| {
            if (std.fs.path.isAbsolute(value)) {
                if (try g.protectHooks(arena, io, value)) |why| return why;
            } else for (trees.items) |path| if (try g.protectHooks(arena, io, try std.fs.path.join(arena, &.{ path, value }))) |why| return why;
        }
        return null;
    }

    fn entries(g: *Guard, arena: Allocator, io: Io, env: *const Env, dir: ?Str, text: Str, files: *std.ArrayList(Str), hooks: *std.ArrayList(Str), trees: *std.ArrayList(Str)) !?Str {
        var fields = std.mem.splitScalar(u8, text, 0);
        while (fields.next()) |origin| {
            const key, const raw = std.mem.cutScalar(u8, fields.next() orelse break, '\n') orelse continue;
            const value = try expand(arena, env, raw) orelse continue;
            if (std.mem.eql(u8, key, "core.hookspath")) {
                try hooks.append(arena, value);
            } else if (std.mem.eql(u8, key, "core.worktree")) {
                if (dir) |path| try trees.append(arena, if (std.fs.path.isAbsolute(value)) value else try std.fs.path.join(arena, &.{ path, value }));
            } else {
                const file = std.mem.cutPrefix(u8, origin, "file:") orelse "";
                // Relative to the file that says so.
                var from = value;
                if (!std.fs.path.isAbsolute(from)) from = try std.fs.path.join(arena, &.{ std.fs.path.dirname(file) orelse ".", from });
                if (!std.fs.path.isAbsolute(from)) from = try std.fs.path.join(arena, &.{ g.cwd, from });
                if (try g.protect(arena, io, from, "", "the included Git configuration")) |why| return why;
                for (files.items) |old| {
                    if (std.mem.eql(u8, old, from)) break;
                } else try files.append(arena, from);
            }
        }
        return null;
    }

    /// A path as git understands it, or null for one that isn't in a project.
    fn expand(arena: Allocator, env: *const Env, raw: Str) !?Str {
        const value = std.mem.cutPrefix(u8, raw, ":(optional)") orelse raw;
        if (value.len == 0 or std.mem.startsWith(u8, value, "%(prefix)/")) return null;
        if (value[0] != '~') return value;
        const home = env.get("HOME") orelse return null;
        const end = std.mem.findScalar(u8, value, '/') orelse value.len;
        // Another user's home isn't in the project.
        if (end > 1 and !std.mem.eql(u8, value[1..end], env.get("USER") orelse "") and !std.mem.eql(u8, value[1..end], std.fs.path.basename(home))) return null;
        return try std.mem.concat(arena, u8, &.{ home, value[end..] });
    }

    /// `git status` runs git in every submodule, so a folder waiting for one
    /// must not get a repository from a command. Those with one were found.
    fn submodules(g: *Guard, arena: Allocator, io: Io, env: *const Env, dir: Str, tree: Str) !?Str {
        // The configuration may name a program for this one.
        const listed = try git(arena, io, env, g.root, &.{ "-C", tree, try std.fmt.allocPrint(arena, "--git-dir={s}", .{dir}), try std.fmt.allocPrint(arena, "--work-tree={s}", .{tree}), "-c", "core.fsmonitor=false", "ls-files", "-s", "-z" });
        const text = switch (listed) {
            .ok => |text| text,
            .failed => |why| return if (std.mem.eql(u8, tree, g.root)) refuse(arena, "git can't list the submodules of {s}: {s}", .{ tree, why }) else null,
            .broken => |why| return refuse(arena, "git doesn't work: {s}", .{why}),
        };
        var lines = std.mem.splitScalar(u8, text, 0);
        while (lines.next()) |line| {
            if (!std.mem.startsWith(u8, line, "160000 ")) continue;
            _, const name = std.mem.cutScalar(u8, line, '\t') orelse continue;
            const path = try std.fs.path.join(arena, &.{ tree, name });
            if (kind(io, try std.fs.path.join(arena, &.{ path, ".git" })) != null) continue;
            if (try g.protect(arena, io, path, "", "the submodule directory")) |why| return why;
        }
        return null;
    }

    /// Appends the mounts, or says why it can't.
    fn mount(g: *const Guard, arena: Allocator, io: Io, out: *std.ArrayList(Str)) !?Str {
        const before = struct {
            fn before(_: void, a: Str, b: Str) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.before;
        const pins = try arena.dupe(Str, g.pins.items);
        std.mem.sort(Str, pins, {}, before);
        var held: std.StringArrayHashMapUnmanaged(void) = .empty;
        var read_only: std.ArrayList(Str) = .empty;
        next: for (pins) |path| {
            var end = g.root.len + 1;
            while (std.mem.findScalarPos(u8, path, end, '/')) |at| : (end = at + 1)
                for (pins) |other| if (std.mem.eql(u8, other, path[0..at])) continue :next;
            const what = kind(io, path) orelse return refuse(arena, "{s} is gone, so commands could put their own in its place; restore it, or restart sairen", .{path});
            if (what != .file and what != .directory) return refuse(arena, "{s} is no longer a file or directory, so it can't be protected; restore it, or restart sairen", .{path});
            end = g.root.len + 1;
            while (std.mem.findScalarPos(u8, path, end, '/')) |at| : (end = at + 1) try held.put(arena, path[0..at], {});
            try read_only.appendSlice(arena, &.{ "--ro-bind", path, path });
        }
        // A mount hides those below it, so parents come first and the
        // read-only ones after everything writable.
        std.mem.sort(Str, held.keys(), {}, before);
        for (held.keys()) |path| try out.appendSlice(arena, &.{ "--bind", path, path });
        try out.appendSlice(arena, read_only.items);
        return null;
    }
};

const Followed = struct { path: Str, linked: bool };

/// Where an absolute path leads, whether or not it exists, and whether a link
/// that commands could swap decided that. Null for a loop.
fn follow(arena: Allocator, io: Io, path: Str, root: Str, fixed: Str) !?Followed {
    var at: Str = "/";
    var linked = false;
    var links: usize = 0;
    var rest: Str = path;
    while (true) {
        rest = std.mem.trimStart(u8, rest, "/");
        if (rest.len == 0) return .{ .path = at, .linked = linked };
        const end = std.mem.findScalar(u8, rest, '/') orelse rest.len;
        const name = rest[0..end];
        rest = rest[end..];
        if (std.mem.eql(u8, name, ".")) continue;
        if (std.mem.eql(u8, name, "..")) {
            at = std.fs.path.dirname(at) orelse "/";
            continue;
        }
        const next = try std.fs.path.join(arena, &.{ at, name });
        if (kind(io, next) != .sym_link) {
            at = next;
            continue;
        }
        links += 1;
        if (links > 40) return null;
        if (within(next, root) and !(fixed.len > 0 and within(next, fixed))) linked = true;
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const n = Io.Dir.readLinkAbsolute(io, next, &buf) catch return null;
        rest = try std.mem.concat(arena, u8, &.{ buf[0..n], "/", rest });
        if (std.fs.path.isAbsolute(rest)) at = "/";
    }
}

/// Git from outside the project, reading only. Neither command runs anything
/// a configuration names. `failed` is git's own verdict, `broken` no answer.
fn git(arena: Allocator, io: Io, env: *const Env, root: Str, args: []const Str) !union(enum) { ok: Str, failed: Str, broken: Str } {
    const exe = try find(arena, io, env, root, "git") orelse return .{ .broken = "it isn't installed" };
    var plain = try env.clone(arena);
    for ([_]Str{ "GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR", "GIT_PREFIX", "GIT_CONFIG" }) |name| _ = plain.swapRemove(name);
    const done = std.process.run(arena, io, .{
        .argv = try std.mem.concat(arena, Str, &.{ &.{exe}, args }),
        .environ_map = &plain,
        .stdout_limit = .limited(max_git_output),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(probe_wait_s), .clock = .awake } },
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .broken = @errorName(err) },
    };
    if (done.term.success()) return .{ .ok = done.stdout };
    const why = std.mem.trim(u8, done.stderr, " \r\n");
    if (done.term != .exited) return .{ .broken = why };
    // No such setting, which isn't an error.
    return if (done.term.exited == 1 and why.len == 0) .{ .ok = "" } else .{ .failed = why };
}

/// Returns why it can't, and then nothing may run. Null once every command
/// this process starts will be sandboxed.
pub fn start(arena: Allocator, io: Io, env: *const Env, net: Network) !?Str {
    if (platform.is_macos or platform.is_windows) return "it needs Linux (Bubblewrap)";
    const cwd = try std.process.currentPathAlloc(io, arena);
    const home = if (env.get("HOME")) |dir| real(arena, io, dir) orelse dir else "";

    // The whole repository if there is one, not only the current folder.
    var root: Str = cwd;
    var dir: Str = cwd;
    while (!std.mem.eql(u8, dir, home) and dir.len > 1) : (dir = std.fs.path.dirname(dir) orelse break) {
        // Commands could give git here hooks and a configuration.
        const bare = for ([_]Str{ "HEAD", "objects", "refs" }) |name| {
            if (kind(io, try std.fs.path.join(arena, &.{ dir, name })) == null) break false;
        } else true;
        if (bare) return refuse(arena, "{s} is itself a Git repository, whose hooks and configuration can't be protected; start in a working tree", .{dir});
        if (kind(io, try std.fs.path.join(arena, &.{ dir, ".git" })) != null) {
            root = dir;
            break;
        }
    }
    const base = try std.fmt.allocPrint(arena, "/tmp/sairen-sandbox-{d}", .{linux.getuid()});
    for ([_]Str{ "/", "/tmp", "/var/tmp", "/dev/shm", "/run", "/home" }) |shared| if (std.mem.eql(u8, root, shared))
        return refuse(arena, "{s} is shared with other programs; start in a project directory", .{root});
    if (home.len > 0 and within(home, root)) return refuse(arena, "{s} holds your home directory; start in a project directory", .{root});
    if (within(root, base) or within(root, "/proc") or within(root, "/sys")) return refuse(arena, "{s} can't be a project directory", .{root});

    const bwrap = try find(arena, io, env, root, "bwrap") orelse
        return refuse(arena, "Bubblewrap (bwrap) isn't installed", .{});

    var guard: Guard = .{ .root = root, .cwd = cwd };
    var binds: std.ArrayList(Str) = .empty;

    // -- Settings and credentials --
    const configured = std.fs.path.dirname(try config.path(arena, env, "settings.json")).?;
    const settings = try std.fs.path.resolve(arena, &.{ cwd, configured });
    if (within(settings, root)) try Io.Dir.cwd().createDirPath(io, settings);
    const settings_real = real(arena, io, settings) orelse settings;
    if (within(root, settings_real)) return refuse(arena, "the project is inside cinnamon's settings directory, which stays read-only", .{});
    if (within(settings_real, root)) {
        if (!std.mem.eql(u8, settings, settings_real) and within(settings, root)) return refuse(arena, "{s} goes through a symbolic link in the project", .{settings});
        try guard.pin(arena, settings_real);
    } else if (kind(io, settings_real) != null) try binds.appendSlice(arena, &.{ "--ro-bind", settings_real, settings_real });
    for ([_]Str{ "auth.json", "settings.json", "secrets.env" }) |name| {
        const file = real(arena, io, try std.fs.path.join(arena, &.{ settings_real, name })) orelse continue;
        if (within(file, root) and !within(file, settings_real))
            return refuse(arena, "cinnamon's {s} is a link into the project, where commands could change it", .{name});
    }

    // -- Git: hooks and config name programs that run outside later --
    var box: Box = .{ .arena = arena, .root = root, .tmp = "", .argv = &.{}, .socket_dirs = &.{} };
    var scan: Scan = .{};
    if (try scan.run(arena, io, root)) |why| return why;
    box.known = scan.found;
    box.quick = scan.took_ms <= quick_scan_ms;
    if (try guard.survey(arena, io, env, scan.found.keys())) |why| return why;

    // -- State: children only add records, in a folder of their own --
    if (Trace.statePath(arena, env, "")) |path| {
        const state = try std.fs.path.resolve(arena, &.{path});
        try Io.Dir.cwd().createDirPath(io, state);
        const state_real = real(arena, io, state) orelse state;
        if (within(root, state_real)) return refuse(arena, "the project is inside cinnamon's state directory", .{});
        if (within(state_real, root)) {
            if (!std.mem.eql(u8, state, state_real)) return refuse(arena, "{s} goes through a symbolic link in the project", .{state});
            try guard.pin(arena, state_real);
        }
        box.state = state_real;
        box.drop = try std.fmt.allocPrint(arena, "{s}/sandbox/{d}", .{ state_real, linux.getpid() });
        for (records) |name| {
            const from = try std.fs.path.join(arena, &.{ box.drop.?, name });
            const to = try std.fs.path.join(arena, &.{ state_real, name });
            for ([_]Str{ from, to }) |each| _ = try Io.Dir.cwd().createDirPathStatus(io, each, private);
            try binds.appendSlice(arena, &.{ "--bind", from, to });
        }
        _ = try Io.Dir.cwd().createDirPathStatus(io, try std.fs.path.join(arena, &.{ state_real, mcp_files }), private);
    } else |err| if (err != error.NoStateDirectory) return err;

    // -- A private /tmp that lasts, so scripts and workspaces find their files --
    if (kind(io, base) == null) Io.Dir.cwd().createDir(io, base, private) catch {};
    if (!try ownPrivate(arena, base)) return refuse(arena, "{s} isn't a private directory of yours; remove it", .{base});
    const key = std.hash.Wyhash.hash(0, root);
    const place = try std.fmt.allocPrint(arena, "{s}/{x:0>16}-{t}", .{ base, key, net });
    box.tmp = try std.fs.path.join(arena, &.{ place, "tmp" });
    box.exe_copy = try std.fmt.allocPrint(arena, "{s}/exe-{d}", .{ base, linux.getpid() });
    // /reload keeps the process ID, and the old binary isn't needed any more.
    Io.Dir.cwd().deleteFile(io, box.exe_copy) catch {};
    const var_tmp = try std.fs.path.join(arena, &.{ place, "var" });
    box.mcp = try std.fs.path.join(arena, &.{ place, mcp_files });
    for ([_]Str{ box.tmp, var_tmp, box.mcp }) |each| _ = try Io.Dir.cwd().createDirPathStatus(io, each, private);
    if (box.state.len > 0) try binds.appendSlice(arena, &.{ "--bind", box.mcp, try std.fs.path.join(arena, &.{ box.state, mcp_files }) });

    const runtime = try std.fmt.allocPrint(arena, "/run/user/{d}", .{linux.getuid()});
    var out: std.ArrayList(Str) = .empty;
    try out.appendSlice(arena, &.{
        bwrap,       "--die-with-parent", "--new-session", "--unshare-user", "--unshare-pid", "--unshare-ipc",
        // Everything is readable and nothing is writable, except as below.
        "--ro-bind", "/",                 "/",             "--dev",          "/dev",          "--proc",
        "/proc",     "--tmpfs",           "/run",          "--perms",        "0700",          "--dir",
        runtime,     "--symlink",         @tagName(net),   marker,           "--bind",        box.tmp,
        "/tmp",
    });
    if (net == .off) try out.append(arena, "--unshare-net");
    if (kind(io, "/var/tmp") == .directory) try out.appendSlice(arena, &.{ "--bind", var_tmp, "/var/tmp" });
    // DNS settings and NixOS's programs live in /run on some systems.
    for ([_]Str{ "/etc/resolv.conf", "/run/current-system", "/run/opengl-driver" }) |path| {
        const target = real(arena, io, path) orelse continue;
        if (std.mem.startsWith(u8, path, "/run/")) {
            try out.appendSlice(arena, &.{ "--symlink", target, path });
        } else if (within(target, "/run")) try out.appendSlice(arena, &.{ "--ro-bind", target, target });
    }
    // Login-session sockets, when they aren't in /run.
    var login: ?Str = null;
    if (env.get("XDG_RUNTIME_DIR")) |path| if (std.fs.path.isAbsolute(path)) if (real(arena, io, path)) |dir_real| {
        if (within(root, dir_real)) return refuse(arena, "the project is inside XDG_RUNTIME_DIR", .{});
        if (!within(dir_real, "/run") and !within(dir_real, "/tmp")) login = dir_real;
    };
    try out.appendSlice(arena, &.{ "--ro-bind", root, plain_root, "--setenv", "SAIREN_SANDBOX_ROOT", root });
    try out.appendSlice(arena, &.{ "--bind", root, root });
    box.argv = out.items;
    out = .empty;
    if (login) |path| try out.appendSlice(arena, &.{ "--tmpfs", path });
    try out.appendSlice(arena, binds.items);
    for ([_]Str{ "DBUS_SESSION_BUS_ADDRESS", "SSH_AUTH_SOCK", "GPG_AGENT_INFO", "DISPLAY", "WAYLAND_DISPLAY", "TMUX", "TMUX_PANE", "TMUX_TMPDIR" }) |name|
        try out.appendSlice(arena, &.{ "--unsetenv", name });
    try out.appendSlice(arena, &.{ "--setenv", "XDG_RUNTIME_DIR", runtime, "--setenv", "TMPDIR", "/tmp" });
    // Compilers and package managers can't write the usual cache.
    if (env.get("XDG_CACHE_HOME") == null) try out.appendSlice(arena, &.{ "--setenv", "XDG_CACHE_HOME", "/tmp/.cache" });
    if (env.get("npm_config_cache") == null) try out.appendSlice(arena, &.{ "--setenv", "npm_config_cache", "/tmp/.npm" });
    try out.appendSlice(arena, &.{ "--chdir", cwd });
    box.tail = out.items;
    box.guard = guard;
    box.socket_dirs = if (home.len == 0) &.{} else try arena.dupe(Str, &.{
        home,
        try std.fs.path.join(arena, &.{ home, ".ssh" }),
        try std.fs.path.join(arena, &.{ home, ".gnupg" }),
        try std.fs.path.join(arena, &.{ home, ".docker/run" }),
        try std.fs.path.join(arena, &.{ home, ".1password" }),
    });

    box.cwd = cwd;
    const kept = try arena.create(Box);
    kept.* = box;
    active = kept;
    network = net;
    var tries: usize = 1;
    while (true) : (tries += 1) {
        const probe = std.process.run(arena, io, .{
            .argv = try wrapBox(kept, arena, io, "", &.{"true"}),
            .timeout = .{ .duration = .{ .raw = .fromSeconds(probe_wait_s), .clock = .awake } },
        }) catch |err| return refuse(arena, "Bubblewrap doesn't start ({t})", .{err});
        if (probe.term.success()) return null;
        if (tries < max_tries and std.mem.startsWith(u8, probe.stdout, "bwrap: ")) continue;
        return refuse(arena, "{s}", .{std.mem.trim(u8, if (probe.stdout.len > 0) probe.stdout else probe.stderr, " \r\n")});
    }
}

/// Moves the sandbox after this process changed directory, as an editor's
/// session does. Returns why it can't, and then nothing may run; asking
/// again tries again.
pub fn relocate(arena: Allocator, io: Io, env: *const Env) !?Str {
    const box = active orelse return null;
    if (std.mem.eql(u8, box.cwd, try std.process.currentPathAlloc(io, arena))) return null;
    finish(io);
    box.cwd = "";
    box.ran = false;
    const why = try start(arena, io, env, network.?);
    if (why != null) active.?.cwd = "";
    return why;
}

pub fn finish(io: Io) void {
    if (platform.is_macos or platform.is_windows) return;
    const box = active orelse return;
    if (box.drop) |path| Io.Dir.cwd().deleteTree(io, path) catch {};
    if (box.exe_copied) Io.Dir.cwd().deleteFile(io, box.exe_copy) catch {};
    report(io);
}

/// Names the repositories that commands left, for the user to check.
pub fn report(io: Io) void {
    if (platform.is_macos or platform.is_windows) return;
    const box = active orelse return;
    if (!box.ran) return;
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    if (!box.quick) if (search(box, arena.allocator(), io, true) catch null) |why| std.debug.print("cinnamon: {s}, so check for new ones yourself before you use git there\n", .{why});
    for (box.fresh.items) |path| if (kind(io, path) != null)
        std.debug.print("cinnamon: {s} is a Git repository that appeared while sandboxed commands ran. Git and tools that use it can run programs its configuration and hooks name, so check those first.\n", .{clean(arena.allocator(), path, 4096) catch return});
}

/// Adds repositories that weren't there before to `fresh`.
fn search(box: *Box, arena: Allocator, io: Io, deep: bool) !?Str {
    var scan: Scan = .{ .deep = deep };
    const why = try scan.run(arena, io, box.root);
    for (scan.found.keys()) |path| if (!box.known.contains(path)) {
        const kept = try box.arena.dupe(u8, path);
        try box.known.put(box.arena, kept, {});
        try box.fresh.append(box.arena, kept);
    };
    return why;
}

/// What to add to a script's result about repositories it left. Nothing of
/// the script runs any more, so none can appear behind this.
pub fn notice(arena: Allocator, io: Io) !Str {
    const box = active orelse return "";
    const before = box.fresh.items.len;
    var out: std.ArrayList(u8) = .empty;
    if (try search(box, arena, io, box.quick)) |why| try out.print(arena, "[sandbox: {s}]\n", .{why});
    for (box.fresh.items[before..]) |path| try out.print(arena, "[sandbox: {s} is a new Git repository. Used outside the sandbox, git can run programs its configuration and hooks name; tell the user to check it first]\n", .{try clean(arena, path, 4096)});
    return out.items;
}

/// The options that give a process taking over the same choices, even when
/// the saved settings have changed since.
pub fn flags(arena: Allocator) ![]const Str {
    var out: std.ArrayList(Str) = .empty;
    const on = if (active != null) true else asked.on;
    if (on) |yes| try out.append(arena, if (yes) "--sandbox" else "--no-sandbox");
    if (if (active != null) network else asked.network) |net| try out.appendSlice(arena, &.{ "--sandbox-network", @tagName(net) });
    return out.items;
}

/// The composer's footer, which says so first and clips its end.
pub fn footer(arena: Allocator, text: Str) !Str {
    return std.fmt.allocPrint(arena, "sandbox (network {t}) · {s}", .{ network orelse return text, text });
}

/// Never one the project supplies.
fn find(arena: Allocator, io: Io, env: *const Env, root: Str, name: Str) !?Str {
    const usual = "/usr/bin:/bin:/usr/local/bin:/run/current-system/sw/bin:";
    var dirs = std.mem.tokenizeScalar(u8, try std.mem.concat(arena, u8, &.{ usual, env.get("PATH") orelse "" }), ':');
    while (dirs.next()) |dir| {
        if (!std.fs.path.isAbsolute(dir)) continue;
        const path = try std.fs.path.join(arena, &.{ dir, name });
        const target = real(arena, io, path) orelse continue;
        if (within(target, root) or within(path, root)) continue;
        Io.Dir.cwd().access(io, path, .{ .execute = true }) catch continue;
        return path;
    }
    return null;
}

/// This running binary as a file to mount, whatever has replaced it since.
fn ownExe(box: *Box, arena: Allocator, io: Io) !Str {
    if (box.exe_copied) return box.exe_copy;
    const cwd = Io.Dir.cwd();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try arena.dupe(u8, buf[0..try Io.Dir.readLinkAbsolute(io, "/proc/self/exe", &buf)]);
    const running = try cwd.statFile(io, "/proc/self/exe", .{});
    if (cwd.statFile(io, path, .{ .follow_symlinks = false })) |now| {
        if (now.kind == .file and now.inode == running.inode and now.size == running.size and now.ctime.nanoseconds == running.ctime.nanoseconds) return path;
    } else |_| {}
    try cwd.copyFile("/proc/self/exe", cwd, box.exe_copy, io, .{});
    box.exe_copied = true;
    return box.exe_copy;
}

fn ownPrivate(arena: Allocator, path: Str) !bool {
    var stat: linux.Statx = undefined;
    const rc = linux.statx(linux.AT.FDCWD, try arena.dupeSentinel(u8, path, 0), linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true, .MODE = true, .UID = true }, &stat);
    return linux.errno(rc) == .SUCCESS and linux.S.ISDIR(stat.mode) and stat.uid == linux.getuid() and stat.mode & 0o077 == 0;
}

/// Whether a sandboxed command could have written this path.
pub fn writable(path: Str) bool {
    const box = active orelse return false;
    return within(path, box.root) or within(path, box.tmp);
}

/// Where a path a command named is for this process. /tmp isn't the same one.
pub fn hostPath(path: Str, buf: []u8) Str {
    const box = active orelse return path;
    if (box.state.len > 0 and within(path, box.state) and std.mem.startsWith(u8, path[box.state.len..], "/" ++ mcp_files ++ "/"))
        return std.fmt.bufPrint(buf, "{s}{s}", .{ box.mcp, path[box.state.len + 1 + mcp_files.len ..] }) catch path;
    if (!within(path, "/tmp") or within(path, box.root)) return path;
    return std.fmt.bufPrint(buf, "{s}{s}", .{ box.tmp, path["/tmp".len..] }) catch path;
}

/// `argv` inside the sandbox, or as it is without one. `totals` are the
/// spending totals the command's subagents add to.
pub fn wrap(arena: Allocator, io: Io, totals: Str, argv: []const Str) ![]const Str {
    if (platform.is_macos or platform.is_windows) return argv;
    const box = active orelse return argv;
    box.ran = true;
    return wrapBox(box, arena, io, totals, argv);
}

fn wrapBox(box: *Box, arena: Allocator, io: Io, totals: Str, argv: []const Str) ![]const Str {
    var out: std.ArrayList(Str) = .empty;
    // This binary first, to close what bwrap would pass on. It becomes bwrap,
    // so signals and exit codes work as they do for the command itself.
    try out.appendSlice(arena, &.{ "/proc/self/exe", "--sairen-tool", "sandbox-run", @tagName(network.?) });
    try out.appendSlice(arena, box.argv);
    // The command line that says so and runs nothing.
    if (try box.guard.mount(arena, io, &out)) |text| return arena.dupe(Str, &.{ "/proc/self/exe", "--sairen-tool", "sandbox-run", "refused", text });
    try out.appendSlice(arena, &.{ "--ro-bind", try ownExe(box, arena, io), exe_path });
    try out.appendSlice(arena, box.tail);
    // Only this run's, and in /run, where no earlier script or other session
    // can have left something under the same name.
    var ids = std.mem.tokenizeScalar(u8, totals, ':');
    while (ids.next()) |id| try out.appendSlice(arena, &.{
        "--bind",
        try std.mem.concat(arena, u8, &.{ spending.prefix, id }),
        try std.mem.concat(arena, u8, &.{ spending.sandbox_prefix, id }),
    });
    for (try sockets(arena, io, box)) |path| {
        try out.appendSlice(arena, &.{ "--ro-bind", "/dev/null", path });
        if (within(path, box.root)) try out.appendSlice(arena, &.{ "--ro-bind", "/dev/null", try std.mem.concat(arena, u8, &.{ plain_root, path[box.root.len..] }) });
    }
    try out.append(arena, "--");
    try out.appendSlice(arena, argv);
    return out.items;
}

/// Socket files outside the directories that are private anyway. Connecting
/// to one works on a read-only mount, so each gets covered. This finds what
/// the kernel lists by its real path, and what sits in the usual places.
fn sockets(arena: Allocator, io: Io, box: *const Box) ![]const Str {
    var found: std.StringArrayHashMapUnmanaged(void) = .empty;
    const file = try Io.Dir.cwd().openFile(io, "/proc/net/unix", .{});
    defer file.close(io);
    var buf: [16 * 1024]u8 = undefined;
    var reader = file.readerStreaming(io, &buf);
    const text = try reader.interface.allocRemaining(arena, .limited(max_proc_net));
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        // Num RefCount Protocol Flags Type St Inode Path
        var fields = std.mem.tokenizeScalar(u8, line, ' ');
        for (0..7) |_| _ = fields.next();
        const path = std.mem.trimStart(u8, fields.rest(), " ");
        if (path.len == 0 or path[0] == '@') continue;
        if (path[0] == '/') try addSocket(arena, io, box, &found, path) else {
            // Bound from the directory it's in, most likely one of these.
            try addSocket(arena, io, box, &found, try std.fs.path.resolve(arena, &.{ box.root, path }));
            for (box.socket_dirs) |dir| try addSocket(arena, io, box, &found, try std.fs.path.resolve(arena, &.{ dir, path }));
        }
    }
    for (box.socket_dirs) |path| {
        const dir = Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch continue;
        defer dir.close(io);
        var it = dir.iterate();
        while (it.next(io) catch null) |entry| if (entry.kind == .unix_domain_socket)
            try addSocket(arena, io, box, &found, try std.fs.path.join(arena, &.{ path, entry.name }));
    }
    return found.keys();
}

fn addSocket(arena: Allocator, io: Io, box: *const Box, found: *std.StringArrayHashMapUnmanaged(void), path: Str) !void {
    // By its real path, since a mount over a link would miss it.
    const target = real(arena, io, path) orelse return;
    // Private in there, except for a project that's inside one of them.
    if (!within(target, box.root)) for ([_]Str{ "/run", "/tmp", "/var/tmp", "/dev", "/proc" }) |own| if (within(target, own)) return;
    if (kind(io, target) == .unix_domain_socket) try found.put(arena, target, {});
}

/// Takes in what a finished command left for this process: children's trace
/// records, never over existing ones.
pub fn settle(arena: Allocator, io: Io) !void {
    const box = active orelse return;
    if (box.drop) |drop| for (records) |name| {
        const path = try std.fs.path.join(arena, &.{ drop, name });
        const dir = Io.Dir.cwd().openDir(io, path, .{ .iterate = true, .follow_symlinks = false }) catch continue;
        defer dir.close(io);
        const to = Io.Dir.cwd().openDir(io, try std.fs.path.join(arena, &.{ box.state, name }), .{}) catch continue;
        defer to.close(io);
        var it = dir.iterate();
        while (it.next(io) catch null) |entry| {
            const stem = std.mem.cutSuffix(u8, entry.name, ".jsonl") orelse continue;
            if (stem.len != 32 or for (stem) |c| {
                if (!std.ascii.isHex(c)) break true;
            } else false) continue;
            const stat = dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch continue;
            if (stat.kind != .file or stat.nlink != 1) continue;
            const file = try arena.dupe(u8, entry.name);
            dir.renamePreserve(file, to, file, io) catch continue;
        }
    };
}

/// `--sairen-tool sandbox-run NETWORK BWRAP...`: the last step outside.
pub fn launch(io: Io, err: *Io.Writer, args: []const Str) !u8 {
    if (platform.is_macos or platform.is_windows) return 126;
    const why = if (args.len == 2 and std.mem.eql(u8, args[0], "refused")) args[1] else prepare(args) orelse replaced: {
        const failed = std.process.replace(io, .{ .argv = args[1..] });
        break :replaced @errorName(failed);
    };
    try err.print("the sandbox couldn't start, so nothing ran: {s}\n", .{why});
    try err.flush();
    return 126;
}

fn prepare(args: []const Str) ?Str {
    if (args.len < 2) return "no command";
    const failed = struct {
        fn failed(rc: usize) bool {
            return linux.errno(rc) != .SUCCESS;
        }
    }.failed;
    // Whatever the shell that started sairen had open stops here.
    if (failed(linux.close_range(3, std.math.maxInt(i32), .{ .CLOEXEC = true, .UNSHARE = false }))) return "can't close inherited files (needs Linux 5.11)";
    // Bubblewrap's errors belong in the result; stderr is the progress pipe.
    if (failed(linux.dup3(2, progress_fd, 0)) or failed(linux.dup3(1, 2, 0))) return "can't set up its output";
    if (failed(linux.prctl(@backingInt(linux.PR.SET_NO_NEW_PRIVS), 1, 0, 0, 0))) return "can't drop privileges";

    // X11 and some D-Bus sockets have a name instead of a file, and only a
    // network namespace or Landlock keeps those out. This Landlock domain
    // covers no files, so nested mounts still work.
    const Ruleset = extern struct { fs: u64 = 0, net: u64 = 0, scoped: u64 };
    const abstract_sockets = 1;
    const ruleset: Ruleset = .{ .scoped = abstract_sockets };
    const fd = linux.syscall3(.landlock_create_ruleset, @intFromPtr(&ruleset), @sizeOf(Ruleset), 0);
    if (failed(fd) or failed(linux.syscall2(.landlock_restrict_self, fd, 0))) {
        if (!std.mem.eql(u8, args[0], @tagName(Network.off)))
            return "this kernel can't keep commands away from X11 and D-Bus while the network is on (needs Landlock from Linux 6.12); turn the network off with --sandbox-network off";
    } else _ = linux.close(@intCast(fd));
    return null;
}

/// Explains git's "Read-only file system" for commands that change a
/// repository. A layer from m.vfs has a writable copy, which this leaves alone.
pub const git_function =
    \\git() {
    \\  local __sairen_git=0 __sairen_dir
    \\  command git "$@" || __sairen_git=$?
    \\  if (( __sairen_git )); then
    \\    local -a __sairen_at=()
    \\    while [[ ${1-} == -* ]]; do
    \\      case $1 in
    \\        -C|-c|--git-dir|--work-tree|--namespace|--config-env) __sairen_at+=("$1" "${2-}"); shift ;;
    \\        *) __sairen_at+=("$1") ;;
    \\      esac
    \\      if (( $# )); then shift; fi
    \\    done
    \\    case ${1-} in
    \\      add|am|branch|checkout|cherry-pick|commit|config|fetch|gc|merge|mv|notes|pull|rebase|remote|reset|restore|revert|rm|stash|submodule|switch|tag|update-index|update-ref|worktree)
    \\        if __sairen_dir=$(command git "${__sairen_at[@]}" rev-parse --absolute-git-dir 2>/dev/null) && [[ ! -w $__sairen_dir ]]; then
    \\          printf 'The sandbox keeps this Git repository read-only. Commits and other changes to it have to be made outside the sandbox.\n' >&2
    \\        fi ;;
    \\    esac
    \\  fi
    \\  return "$__sairen_git"
    \\}
    \\
;

/// Shell functions for what would reach outside, replaced so that the reason
/// is clear. The kernel stops them either way.
pub fn functions(net: Network) Str {
    const local =
        \\__sairen_off() { printf 'error: %s is off in the sandbox: %s\n' "$1" "$2" >&2; return 1; }
        \\m.term() { __sairen_off m.term 'nothing may outlive the script. Run the command in this script instead'; }
        \\m.browser() { __sairen_off m.browser 'the browser runs outside it with the logins of the user'; }
        \\m.inbox() { __sairen_off m.inbox 'other agents may run outside it'; }
        \\__sairen_delegate_job() { __sairen_off 'm.agent --async' 'nothing may outlive the script. Use m.agent without it, several at once in m.parallel'; }
        \\
    ;
    const offline =
        \\m.agent() { __sairen_off m.agent 'a subagent needs its provider and the network is off'; }
        \\m.batch() { __sairen_off m.batch 'subagents need their provider and the network is off'; }
        \\m.web_search() { __sairen_off m.web_search 'the network is off'; }
        \\
    ;
    return if (net == .off) local ++ offline else local;
}

/// What the model is told, in place of the tools that are off.
pub fn prompt(net: Network) Str {
    return switch (net) {
        .on => "\nCommands run in a sandbox: only the project and /tmp are writable, Git repositories are read-only (never commit; the user does that outside), and nothing outlives a script. m.term, m.browser, m.inbox and m.agent --async are off.",
        .off => "\nCommands run in a sandbox: only the project and /tmp are writable, Git repositories are read-only (never commit; the user does that outside), nothing outlives a script and there's no network. m.term, m.browser, m.inbox, m.agent, m.batch and m.web_search are off.",
    };
}

test "paths a command could have written" {
    var box: Box = .{ .arena = std.testing.allocator, .root = "/home/a/project", .tmp = "/tmp/sairen-sandbox-1/x/tmp", .argv = &.{}, .socket_dirs = &.{} };
    active = &box;
    defer active = null;
    try std.testing.expect(writable("/home/a/project/zig-out/bin/cin"));
    try std.testing.expect(!writable("/home/a/project-2/cin"));
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("/tmp/sairen-sandbox-1/x/tmp/a", hostPath("/tmp/a", &buf));
    try std.testing.expectEqualStrings("/home/a/project/a", hostPath("/home/a/project/a", &buf));
    try std.testing.expectEqualStrings("/tmpfile", hostPath("/tmpfile", &buf));
}

test "links that commands could swap" {
    if (platform.is_windows) return error.SkipZigTest;
    const io = std.testing.io;
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const top = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try tmp.dir.createDirPath(io, "project/hooks");
    try tmp.dir.writeFile(io, .{ .sub_path = "project/real", .data = "" });
    try tmp.dir.symLink(io, "../real", "project/hooks/direct", .{});
    try tmp.dir.symLink(io, "real", "project/swap", .{});
    try tmp.dir.symLink(io, "../swap", "project/hooks/indirect", .{});
    const root = try std.fs.path.join(arena, &.{ top, "project" });
    const hooks = try std.fs.path.join(arena, &.{ root, "hooks" });
    var g: Guard = .{ .root = root };
    const direct = (try follow(arena, io, try std.fs.path.join(arena, &.{ hooks, "direct" }), root, hooks)).?;
    try std.testing.expect(!direct.linked);
    try std.testing.expectEqualStrings(try std.fs.path.join(arena, &.{ root, "real" }), direct.path);
    try std.testing.expect((try follow(arena, io, try std.fs.path.join(arena, &.{ hooks, "indirect" }), root, hooks)).?.linked);
    try std.testing.expect((try g.protect(arena, io, root, "", "x")) != null);
    try std.testing.expect((try g.protect(arena, io, try std.fs.path.join(arena, &.{ root, "missing" }), "", "x")) != null);
    try std.testing.expect((try g.protect(arena, io, top, "", "x")) == null);
    try std.testing.expectEqual(0, g.pins.items.len);
}

test "a directory above a protected path can't be moved away" {
    const io = std.testing.io;
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try tmp.dir.createDirPath(io, "a/b/c/d");
    try tmp.dir.createDirPath(io, "a/x");
    var g: Guard = .{ .root = root };
    // The deeper one first: its parents still have to be mounted before it.
    for ([_]Str{ "a/b/c/d", "a/b/c", "a/x" }) |name| try g.pin(arena, try std.fs.path.join(arena, &.{ root, name }));
    var out: std.ArrayList(Str) = .empty;
    try std.testing.expect(try g.mount(arena, io, &out) == null);
    const expected = [_]Str{ "--bind", "a", "--bind", "a/b", "--ro-bind", "a/b/c", "--ro-bind", "a/x" };
    try std.testing.expectEqual(expected.len / 2 * 3, out.items.len);
    for (0..expected.len / 2) |i| {
        try std.testing.expectEqualStrings(expected[i * 2], out.items[i * 3]);
        try std.testing.expectEqualStrings(expected[i * 2 + 1], out.items[i * 3 + 1][root.len + 1 ..]);
    }
    try tmp.dir.deleteTree(io, "a/x");
    try std.testing.expect((try g.mount(arena, io, &out)) != null);
}

test "the search finds every repository or says that it can't" {
    if (platform.is_windows) return error.SkipZigTest;
    const io = std.testing.io;
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    for ([_]Str{ ".git/x/.git", "a/b/.git", "bare/objects", "bare/refs", "bare/sub/.git", "half/refs" }) |name| try tmp.dir.createDirPath(io, name);
    for ([_]Str{ ".git/HEAD", "HEAD", "bare/HEAD", "half/HEAD", "objects", "refs" }) |name| try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "" });
    var scan: Scan = .{};
    try std.testing.expect(try scan.run(arena, io, root) == null);
    try std.testing.expectEqual(3, scan.found.count());
    for ([_]Str{ ".git", "a/b/.git", "bare" }) |name| try std.testing.expect(scan.found.contains(try std.fs.path.join(arena, &.{ root, name })));
    // Without a working .git, the project itself counts as one.
    try tmp.dir.deleteFile(io, ".git/HEAD");
    var broken: Scan = .{};
    try std.testing.expect(try broken.run(arena, io, root) == null);
    try std.testing.expect(broken.found.count() == 4 and broken.found.contains(root));
    var small: Scan = .{ .max_entries = 4 };
    try std.testing.expect((try small.run(arena, io, root)) != null);
    var late: Scan = .{ .wait_ms = -1 };
    for (0..1100) |i| try tmp.dir.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(arena, "a/{d}", .{i}), .data = "" });
    try std.testing.expect((try late.run(arena, io, root)) != null);
}
