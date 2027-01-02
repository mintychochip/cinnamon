//! Everything that differs between Linux and macOS, chosen at compile time.
//!
//! On Linux `linux` and `posix` are the standard library's own, so code that
//! uses them compiles to what it always did. On macOS they are the same
//! names over libc (platform_darwin.zig). Take both from here, never from
//! `std.os.linux`, whose raw syscalls compile for macOS and then do
//! something else. `zig build check-macos` enforces that.
//!
//! The macOS side has never run on a Mac; see docs/macos.md.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const is_macos = builtin.os.tag == .macos;
pub const is_windows = builtin.os.tag == .windows;
const darwin = if (is_macos) @import("platform_darwin.zig") else struct {};
const win = if (is_windows) @import("platform_windows.zig") else struct {};

pub const linux = if (is_windows) win.linux else if (is_macos) darwin.linux else std.os.linux;
pub const posix = if (is_windows) win.posix else if (is_macos) darwin.posix else std.posix;

comptime {
    if (!is_windows and !is_macos and builtin.os.tag != .linux) @compileError("cinnamon supports Linux and, experimentally, macOS and Windows");
}

/// Opens a URL in the user's browser. The URL goes after these arguments.
pub const open_argv: []const []const u8 = if (is_windows) &win.open_argv else if (is_macos) &.{"open"} else &.{"xdg-open"};

/// Becomes another program, or returns why it couldn't. Windows can't replace
/// a process, so there this one waits for the other and ends as it did.
pub fn replace(io: Io, options: std.process.ReplaceOptions) (std.process.ReplaceError || std.process.SpawnError) {
    if (is_windows) return win.replace(io, options);
    return std.process.replace(io, options);
}

/// Before any output: Windows consoles start without UTF-8 or escape sequences.
pub fn start() void {
    if (is_windows) win.start();
}

/// Undoes `start` for whatever uses the console next.
pub fn finish() void {
    if (is_windows) win.finish();
}

/// Lets `kill` reach everything a child starts. Process groups do it elsewhere.
pub fn trackChild(fd: posix.fd_t) void {
    if (is_windows) win.track(fd);
}

/// The user's temporary directory, ending in a separator. Windows only: the
/// rest of the program's temporary files are in /tmp.
pub fn tempDir() []const u8 {
    return if (is_windows) win.tempDir() else "/tmp/";
}

/// Gives every program its usual HOME, which Windows calls USERPROFILE.
pub fn setHome(env: *std.process.Environ.Map) !void {
    if (!is_windows) return;
    if (env.get("HOME")) |home| if (home.len > 0) return;
    if (env.get("USERPROFILE")) |home| try env.put("HOME", home);
}

/// Progress from the programs a script runs. They write to descriptor 3, which
/// Bash can't hand to a native Windows program, so there it's a file that they
/// find by name.
pub const Progress = if (is_windows) win.Progress else struct {};
/// How `m.ask` hears back on Windows, in place of a FIFO.
pub const Reply = if (is_windows) win.Reply else struct {};

// -- This executable ----------------------------------------------------------

/// The type Io.File.handle has on this system: a descriptor on POSIX, a HANDLE
/// on Windows. Code that builds an Io.File out of a descriptor goes through
/// `fileHandle` so both spellings stay in one place.
pub const FileHandle = if (is_windows) std.os.windows.HANDLE else posix.fd_t;

pub fn fileHandle(fd: posix.fd_t) FileHandle {
    if (is_windows) return win.handleOfFd(fd) orelse std.os.windows.INVALID_HANDLE_VALUE;
    return fd;
}

/// The descriptor for a raw handle, for a socket or a child process.
pub fn fdOfHandle(handle: anytype) posix.fd_t {
    if (comptime is_windows) return win.posix.toFd(handle);
    return switch (@typeInfo(@TypeOf(handle))) {
        .optional => handle orelse -1,
        else => handle,
    };
}

/// The permission bits, for code that reports them. Windows has no mode bits,
/// so the answer there is zero rather than a guess.
pub fn modeBits(perm: anytype) u32 {
    if (comptime is_windows) {
        return 0;
    } else {
        return perm.toMode();
    }
}

/// The permissions for a mode. Windows keeps the default ACL instead, so
/// 0o600 and 0o644 ask for the same thing there.
pub fn withMode(mode: u32) Io.File.Permissions {
    if (comptime is_windows) {
        return .default_file;
    } else {
        return .fromMode(@intCast(mode));
    }
}

/// The reverse, for code holding an Io.File and wanting the descriptor.
pub fn fdOfFile(file: Io.File) posix.fd_t {
    if (is_windows) return win.fdOf(file.handle);
    return file.handle;
}

/// This binary's path, for a script or program that outlasts the call.
/// Through /proc on Linux, so a rebuild that replaces the file mid-session
/// can't pull it out from under them. macOS has only the file's own path,
/// so there a rebuild does change it.
pub fn exePath(arena: Allocator) ![]const u8 {
    if (is_windows) return win.exePath(arena);
    if (is_macos) return arena.dupe(u8, darwin.ownExe());
    return std.fmt.allocPrint(arena, "/proc/{d}/exe", .{linux.getpid()});
}

/// This binary's path into a caller-provided buffer (no allocation).
/// Uses /proc/<pid>/exe on Linux so callers like systemd-run don't resolve
/// /proc/self/exe to themselves after exec.
pub fn exePathBuf(buf: []u8) ![]const u8 {
    if (is_windows) return win.exePathBuf(buf);
    if (is_macos) return std.fmt.bufPrint(buf, "{s}", .{darwin.ownExe()});
    return std.fmt.bufPrint(buf, "/proc/{d}/exe", .{linux.getpid()});
}

/// The same for a child this process starts itself.
pub fn ownExe() []const u8 {
    if (is_windows) return win.ownExe();
    return if (is_macos) darwin.ownExe() else "/proc/self/exe";
}

// -- Bash ---------------------------------------------------------------------

/// The script prelude expands empty arrays under `set -u` and uses lastpipe.
pub const bash_needed = "4.4";
const bash_check = "(( BASH_VERSINFO[0] * 100 + BASH_VERSINFO[1] >= 404 ))";
const bash_dirs = [_][]const u8{ "/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin" };

/// The Bash that runs scripts. macOS's own is 3.2 from 2007, so there it's
/// $SAIREN_BASH, else the first on PATH that isn't the system's, else
/// Homebrew's or MacPorts' for a PATH that leaves them out.
pub fn bash(io: Io) []const u8 {
    if (is_windows) return win.bash(io);
    if (!is_macos) return "bash";
    const found = struct {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        var path: []const u8 = "";

        fn try_(i: Io, dir: []const u8) bool {
            if (!std.fs.path.isAbsolute(dir)) return false;
            const plain = std.mem.trimEnd(u8, dir, "/");
            if (std.mem.eql(u8, plain, "/bin") or std.mem.eql(u8, plain, "/usr/bin")) return false;
            const file = std.fmt.bufPrint(&buf, "{s}/bash", .{plain}) catch return false;
            Io.Dir.cwd().access(i, file, .{ .execute = true }) catch return false;
            path = file;
            return true;
        }
    };
    if (found.path.len > 0) return found.path;
    if (std.c.getenv("SAIREN_BASH")) |named| if (named[0] != 0) {
        found.path = std.mem.span(named);
        return found.path;
    };
    if (std.c.getenv("PATH")) |path| {
        var dirs = std.mem.tokenizeScalar(u8, std.mem.span(path), ':');
        while (dirs.next()) |dir| if (found.try_(io, dir)) return found.path;
    }
    for (bash_dirs) |dir| if (found.try_(io, dir)) return found.path;
    return "bash";
}

/// Null when scripts can run, otherwise what to tell the user.
pub fn bashProblem(arena: Allocator, io: Io) !?[]const u8 {
    if (is_windows) return win.bashProblem(arena, io);
    if (!is_macos) return null;
    const path = bash(io);
    if (std.process.run(arena, io, .{ .argv = &.{ path, "-c", bash_check } })) |result| {
        if (result.term.success()) return null;
    } else |err| if (err == error.OutOfMemory) return error.OutOfMemory;
    return try std.fmt.allocPrint(arena,
        \\cinnamon's scripts need Bash {s} or newer, and the one found here ({s}) isn't. macOS comes with 3.2.
        \\Install one with `brew install bash`, or set SAIREN_BASH to the path of yours. --no-tools works without it.
    , .{ bash_needed, path });
}

/// Appended to the script prelude. Replaces what needs Bubblewrap and
/// OverlayFS with a refusal that says what to use, before anything starts.
pub const shell_overrides = if (is_windows) win.shell_overrides else if (!is_macos) "" else
    \\m.vfs() { printf 'm.vfs: needs Linux (Bubblewrap and OverlayFS), so it is unavailable on macOS; m.agent --worktree isolates a subagent\n' >&2; return 2; }
    \\m.batch() { printf 'm.batch: needs Linux (Bubblewrap and OverlayFS), so it is unavailable on macOS; run m.agent --worktree jobs in m.parallel\n' >&2; return 2; }
    \\__sairen_vfs() { printf 'm.agent: --vfs, --snapshot and --source need Linux (Bubblewrap and OverlayFS); use --worktree or --shared on macOS\n' >&2; return 2; }
    \\__sairen_attempts_options() { printf 'm.agent: --attempts needs Linux (Bubblewrap and OverlayFS), so it is unavailable on macOS\n' >&2; return 2; }
    \\
;

/// For the model, so that it doesn't spend a turn finding out.
pub const orientation = if (is_windows) win.orientation else if (!is_macos) "" else "macOS: BSD tools, not GNU. No m.vfs, m.batch, m.mcp or --attempts; subagents use Git worktrees\n";

// -- Processes ----------------------------------------------------------------

pub const Process = if (is_windows) win.Process else if (is_macos) darwin.Process else struct { pid: i32, parent: i32 };

/// macOS only. Linux callers read /proc.
pub fn processes(arena: Allocator) !std.ArrayList(Process) {
    if (is_windows) return win.processes(arena);
    return darwin.processes(arena);
}

/// macOS only. Whether a process has its terminal, or null once it's gone.
pub fn foreground(pid: i32) ?bool {
    if (is_windows) return win.foreground(pid);
    return darwin.foreground(pid);
}

// -- Signals ------------------------------------------------------------------

/// Readable after each resize of the terminal. SIGWINCH has to be blocked.
pub fn watchResize(mask: *const posix.sigset_t) !posix.fd_t {
    if (is_windows) return win.watchResize(mask);
    if (is_macos) return darwin.watchSignal(.WINCH);
    return posix.signalfd(-1, mask, linux.SFD.CLOEXEC);
}

pub fn drainResize(fd: posix.fd_t) !void {
    if (is_windows) return win.drainResize(fd);
    if (is_macos) return darwin.drain(fd);
    var info: linux.signalfd_siginfo = undefined;
    _ = try posix.read(fd, std.mem.asBytes(&info));
}

// -- Files --------------------------------------------------------------------

/// Where an open file or directory is now.
pub fn pathOf(fd: posix.fd_t, buf: *[std.fs.max_path_bytes]u8) ?[]const u8 {
    if (is_windows) return win.pathOf(fd, buf);
    if (is_macos) return darwin.pathOf(fd, buf);
    var link: [64]u8 = undefined;
    const n = linux.readlinkat(posix.AT.FDCWD, std.fmt.bufPrintSentinel(&link, "/proc/self/fd/{d}", .{fd}, 0) catch unreachable, buf, buf.len);
    return if (posix.errno(n) == .SUCCESS) buf[0..n] else null;
}

/// A readable file for one opened with `path_only`: the same file, whatever
/// its name leads to by now. macOS has no such mode and opened it for
/// reading in the first place.
pub fn reopen(io: Io, file: Io.File) !Io.File {
    if (is_windows) return win.reopen(io, file);
    if (is_macos) {
        const rc = linux.fcntl(file.handle, linux.F.DUPFD_CLOEXEC, 0);
        if (linux.errno(rc) != .SUCCESS) return error.SystemResources;
        return .{ .handle = @intCast(rc), .flags = file.flags };
    }
    var buf: [64]u8 = undefined;
    return Io.Dir.cwd().openFile(io, std.fmt.bufPrint(&buf, "/proc/self/fd/{d}", .{file.handle}) catch unreachable, .{});
}

/// The path of a socket in an open directory. A socket's path holds about
/// 100 bytes and a state directory can be deeper, which only Linux has a way
/// around.
pub fn socketPath(buf: []u8, dir: posix.fd_t, name: []const u8) error{NameTooLong}!void {
    if (is_windows) return win.socketPath(buf, dir, name);
    if (is_macos) {
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = darwin.pathOf(dir, &path_buf) orelse return error.NameTooLong;
        _ = std.fmt.bufPrint(buf, "{s}/{s}", .{ path, name }) catch return error.NameTooLong;
        return;
    }
    _ = std.fmt.bufPrint(buf, "/proc/self/fd/{d}/{s}", .{ dir, name }) catch return error.NameTooLong;
}

/// The magic number of an open file's filesystem, as in statfs(2). macOS
/// has none.
pub fn filesystem(fd: posix.fd_t) ?usize {
    if (is_windows) return win.filesystem(fd);
    if (is_macos) return null;
    // The number comes first in a structure of at most this many words.
    var words: [32]usize = @splat(0);
    return if (posix.errno(linux.syscall2(.fstatfs, @as(usize, @intCast(fd)), @intFromPtr(&words))) == .SUCCESS) words[0] else null;
}

/// Writes out what's dirty in part of a file (a `len` of 0 is up to its end)
/// and waits, without a costly flush of the disk. The kernel write-protects
/// each page it writes out, so a program that has the file mapped can't change
/// it from then on without a new change time. False if that isn't certain.
pub fn writeOut(fd: posix.fd_t, offset: u64, len: u64) bool {
    if (is_windows) return win.writeOut(fd, offset, len);
    if (is_macos or @sizeOf(usize) != 8 or !@hasField(linux.SYS, "sync_file_range")) return false;
    const wait_before_write_and_wait_after = 7;
    return posix.errno(linux.syscall4(.sync_file_range, @as(usize, @intCast(fd)), offset, len, wait_before_write_and_wait_after)) == .SUCCESS;
}

/// Data for the program that replaces this one: a descriptor that survives
/// exec, to memory that never touches a disk.
pub fn stash(arena: Allocator, io: Io, data: []const u8) !i32 {
    if (is_windows) return win.stash(arena, io, data);
    if (is_macos) return darwin.stash(io, data);
    const fd = try posix.memfd_create("sairen-reload", 0);
    errdefer _ = linux.close(fd);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fmt.allocPrint(arena, "/proc/self/fd/{d}", .{fd}), .data = data });
    return fd;
}

pub fn unstash(arena: Allocator, io: Io, fd: i32, limit: usize) ![]const u8 {
    if (is_windows) return win.unstash(arena, io, fd, limit);
    if (is_macos) return darwin.unstash(arena, fd, limit);
    return Io.Dir.cwd().readFileAlloc(io, try std.fmt.allocPrint(arena, "/proc/self/fd/{d}", .{fd}), arena, .limited(limit));
}

/// For a stash nobody took. Elsewhere closing the descriptor is enough.
pub fn dropStash(io: Io, fd: i32) void {
    if (is_windows) win.dropStash(io, fd);
}

/// A file with a path for another program to read. Linux keeps it in memory.
/// macOS can't, so there it's in the user's private temporary directory
/// until `deinit`.
pub const Handoff = if (is_windows) win.Handoff else struct {
    fd: posix.fd_t,
    path: []const u8,

    pub fn init(arena: Allocator, io: Io, comptime name: [:0]const u8, data: []const u8) !Handoff {
        const h: Handoff = if (is_macos) h: {
            var buf: [1024]u8 = undefined;
            const path = try std.fmt.allocPrintSentinel(arena, "{s}{s}.XXXXXXXX", .{ darwin.privateTemp(&buf), name }, 0);
            break :h .{ .fd = try darwin.tempFile(path), .path = path };
        } else h: {
            const fd = try posix.memfd_create(name, linux.MFD.CLOEXEC);
            errdefer _ = linux.close(fd);
            break :h .{ .fd = fd, .path = try std.fmt.allocPrint(arena, "/proc/{d}/fd/{d}", .{ linux.getpid(), fd }) };
        };
        errdefer h.deinit(io);
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = h.path, .data = data });
        return h;
    }

    pub fn deinit(h: Handoff, io: Io) void {
        _ = linux.close(h.fd);
        if (is_macos) Io.Dir.cwd().deleteFile(io, h.path) catch {};
    }
};

// -- Memory & cgroups ---------------------------------------------------------

pub const MemInfo = struct {
    total_bytes: u64 = 0,
    available_bytes: u64 = 0,
};

/// System RAM totals from /proc/meminfo on Linux; null on macOS or if unreadable.
pub fn memInfo(io: Io) ?MemInfo {
    if (is_windows) return null;
    if (is_macos) return null;
    const file = Io.Dir.openFileAbsolute(io, "/proc/meminfo", .{}) catch return null;
    defer file.close(io);
    var buf: [4096]u8 = undefined;
    var reader = file.readerStreaming(io, &buf);
    const text = reader.interface.peekGreedy(1) catch return null;
    var info: MemInfo = .{};
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.cutPrefix(u8, line, "MemTotal:")) |rest| {
            info.total_bytes = parseMeminfoKiB(rest) orelse 0;
        } else if (std.mem.cutPrefix(u8, line, "MemAvailable:")) |rest| {
            info.available_bytes = parseMeminfoKiB(rest) orelse 0;
        }
        if (info.total_bytes > 0 and info.available_bytes > 0) return info;
    }
    return if (info.total_bytes > 0) info else null;
}

fn parseMeminfoKiB(rest: []const u8) ?u64 {
    var tokens = std.mem.tokenizeAny(u8, rest, " \t");
    const num = tokens.next() orelse return null;
    const kib = std.fmt.parseInt(u64, num, 10) catch return null;
    return kib *| 1024;
}

/// Full cgroup v2 directory path of this process on Linux; null on macOS or v1.
pub fn selfCgroupPath(arena: Allocator, io: Io) ?[]const u8 {
    if (is_windows) return null;
    if (is_macos) return null;
    const file = Io.Dir.openFileAbsolute(io, "/proc/self/cgroup", .{}) catch return null;
    defer file.close(io);
    var buf: [4096]u8 = undefined;
    var reader = file.readerStreaming(io, &buf);
    const text = reader.interface.allocRemaining(arena, .limited(16 * 1024)) catch return null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const rel = std.mem.cutPrefix(u8, std.mem.trimEnd(u8, line, "\r"), "0::") orelse continue;
        if (rel.len == 0) continue;
        return std.fmt.allocPrint(arena, "/sys/fs/cgroup{s}", .{rel}) catch return null;
    }
    return null;
}

/// Best-effort adjustment of Linux `/proc/self/oom_score_adj` (no-op on macOS).
pub fn setOomScoreAdj(io: Io, value: []const u8) void {
    if (is_macos or is_windows) return;
    const file = Io.Dir.openFileAbsolute(io, "/proc/self/oom_score_adj", .{ .mode = .write_only }) catch return;
    defer file.close(io);
    file.writeStreamingAll(io, value) catch {};
}

/// Sum of resident memory (bytes) for `root` and its descendants via /proc.
/// Returns 0 on macOS or if /proc cannot be read. Walks each process's
/// `/proc/<pid>/task/<tid>/children` with fixed stack buffers so polling a
/// long-lived command never scans all of /proc or retains memory; falls back
/// to a stack-buffered /proc scan if `children` is unavailable or huge.
pub fn processTreeRss(io: Io, root: i32) u64 {
    if (is_windows or is_macos or root <= 0) return 0;
    const dir = Io.Dir.openDirAbsolute(io, "/proc", .{}) catch return 0;
    defer dir.close(io);
    const page_bytes: u64 = @intCast(std.heap.pageSize());
    return processTreeRssChildren(io, dir, root, page_bytes) orelse processTreeRssScan(io, root, page_bytes);
}

fn readRssBytes(io: Io, dir: Io.Dir, pid: i32, page_bytes: u64) u64 {
    var path_buf: [32]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "{d}/statm", .{pid}) catch return 0;
    var buf: [128]u8 = undefined;
    const line = dir.readFile(io, path, &buf) catch return 0;
    var fields = std.mem.tokenizeAny(u8, line, " \t\n");
    _ = fields.next(); // total program size
    const rss_pages_str = fields.next() orelse return 0;
    const rss_pages = std.fmt.parseInt(u64, rss_pages_str, 10) catch return 0;
    return rss_pages *| page_bytes;
}

fn processTreeRssChildren(io: Io, dir: Io.Dir, root: i32, page_bytes: u64) ?u64 {
    var queue: [256]i32 = undefined;
    var head: usize = 0;
    var tail: usize = 1;
    queue[0] = root;
    var total: u64 = 0;

    while (head < tail) : (head += 1) {
        const pid = queue[head];
        total +|= readRssBytes(io, dir, pid, page_bytes);

        var task_path_buf: [32]u8 = undefined;
        const task_path = std.fmt.bufPrint(&task_path_buf, "{d}/task", .{pid}) catch return null;
        var task_dir = dir.openDir(io, task_path, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => if (pid == root) return 0 else continue,
            error.AccessDenied => if (pid == root) return null else continue,
            else => return null,
        };
        defer task_dir.close(io);

        var it = task_dir.iterate();
        while (it.next(io) catch return null) |entry| {
            _ = std.fmt.parseInt(i32, entry.name, 10) catch continue;
            var child_path_buf: [64]u8 = undefined;
            const child_path = std.fmt.bufPrint(&child_path_buf, "{s}/children", .{entry.name}) catch return null;
            var cbuf: [4096]u8 = undefined;
            const text = task_dir.readFile(io, child_path, &cbuf) catch |err| switch (err) {
                error.FileNotFound, error.AccessDenied => if (pid == root) return null else continue,
                else => return null,
            };
            // Avoid silently truncating a huge children list.
            if (text.len == cbuf.len) return null;
            var tokens = std.mem.tokenizeAny(u8, text, " \t\r\n");
            while (tokens.next()) |tok| {
                const child_pid = std.fmt.parseInt(i32, tok, 10) catch continue;
                if (child_pid <= 0) continue;
                var seen = false;
                for (queue[0..tail]) |q| {
                    if (q == child_pid) {
                        seen = true;
                        break;
                    }
                }
                if (seen) continue;
                if (tail >= queue.len) return null;
                queue[tail] = child_pid;
                tail += 1;
            }
        }
    }
    return total;
}

fn processTreeRssScan(io: Io, root: i32, page_bytes: u64) u64 {
    var scratch: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const dir = Io.Dir.openDirAbsolute(io, "/proc", .{ .iterate = true }) catch return 0;
    defer dir.close(io);
    var procs: std.ArrayList(Process) = .empty;
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        const pid = std.fmt.parseInt(i32, entry.name, 10) catch continue;
        var path_buf: [64]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buf, "{s}/stat", .{entry.name}) catch continue;
        var stat_buf: [2048]u8 = undefined;
        const stat = dir.readFile(io, path, &stat_buf) catch continue;
        const close = std.mem.findScalarLast(u8, stat, ')') orelse continue;
        var fields = std.mem.tokenizeScalar(u8, stat[close + 1 ..], ' ');
        _ = fields.next(); // state
        const parent = std.fmt.parseInt(i32, fields.next() orelse continue, 10) catch continue;
        procs.append(arena, .{ .pid = pid, .parent = parent }) catch break;
    }
    var targets: std.ArrayList(i32) = .empty;
    targets.append(arena, root) catch return 0;
    var i: usize = 0;
    while (i < targets.items.len) : (i += 1) {
        for (procs.items) |proc| if (proc.parent == targets.items[i])
            targets.append(arena, proc.pid) catch break;
    }
    var total: u64 = 0;
    for (targets.items) |pid| {
        total +|= readRssBytes(io, dir, pid, page_bytes);
    }
    return total;
}

/// Set FD_CLOEXEC on a descriptor so child processes don't keep anchor pipes alive.
pub fn setCloexec(fd: posix.fd_t) void {
    if (is_windows) return win.setCloexec(fd);
    if (is_macos) return;
    const flags = linux.fcntl(fd, linux.F.GETFD, 0);
    if (linux.errno(flags) != .SUCCESS) return;
    _ = linux.fcntl(fd, linux.F.SETFD, flags | @as(usize, linux.FD_CLOEXEC));
}

pub fn processExited(handle: std.process.Child.Id) bool {
    if (is_windows) return win.processExited(handle);
    return false;
}

pub fn selfPid() i32 {
    if (is_windows) return win.selfPid();
    return @intCast(linux.getpid());
}

// -- Tests --------------------------------------------------------------------

test "a stash comes back whole" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{ "", "some \x00 text" }) |text| {
        const fd = try stash(arena, std.testing.io, text);
        defer _ = linux.close(fd);
        try std.testing.expectEqualStrings(text, try unstash(arena, std.testing.io, fd, 1 << 20));
    }
}

test "a handoff can be read by its path and its descriptor" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const h: Handoff = try .init(arena, io, "sairen-test", "hello");
    defer h.deinit(io);
    try std.testing.expectEqualStrings("hello", try Io.Dir.cwd().readFileAlloc(io, h.path, arena, .limited(64)));
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("hello", buf[0..try posix.read(h.fd, &buf)]);
}

test "a descriptor's path and a second handle lead to the same file" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "f", .data = "x" });
    const file = try tmp.dir.openFile(io, "f", .{ .path_only = true });
    defer file.close(io);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    try std.testing.expect(std.mem.endsWith(u8, pathOf(fdOfFile(file), &buf).?, if (is_windows) "\\f" else "/f"));
    const again = try reopen(io, file);
    defer again.close(io);
    var byte: [2]u8 = undefined;
    try std.testing.expectEqual(1, try again.readPositionalAll(io, &byte, 0));
}

test "a process's end can be waited for with poll, before and after it's a zombie" {
    if (is_windows) return error.SkipZigTest;
    for ([_]bool{ false, true }) |late| {
        const rc = linux.fork();
        try std.testing.expectEqual(posix.E.SUCCESS, linux.errno(rc));
        if (rc == 0) linux.exit_group(0);
        const pid: i32 = @intCast(rc);
        var none: [0]posix.pollfd = .{};
        if (late) _ = try posix.poll(&none, 50);
        const opened = linux.pidfd_open(pid, 0);
        try std.testing.expectEqual(posix.E.SUCCESS, linux.errno(opened));
        const fd: posix.fd_t = @intCast(opened);
        defer _ = linux.close(fd);
        var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
        try std.testing.expectEqual(1, try posix.poll(&fds, 5000));
        var status: i32 = 1;
        try std.testing.expectEqual(@as(usize, @intCast(pid)), linux.waitpid(pid, &status, 0));
        try std.testing.expectEqual(0, status);
        // Gone altogether: nothing left to wait for.
        try std.testing.expectEqual(posix.E.SRCH, linux.errno(linux.pidfd_open(pid, 0)));
    }
}

test "a resize wakes whoever polls, once" {
    var mask = posix.sigemptyset();
    if (is_windows) {
        const fd = try watchResize(&mask);
        defer _ = linux.close(fd);
        var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
        try std.testing.expectEqual(0, try posix.poll(&fds, 0));
        try drainResize(fd);
        return;
    }
    posix.sigaddset(&mask, .WINCH);
    var before: posix.sigset_t = undefined;
    posix.sigprocmask(posix.SIG.BLOCK, &mask, &before);
    defer posix.sigprocmask(posix.SIG.SETMASK, &before, null);
    const fd = try watchResize(&mask);
    defer _ = linux.close(fd);
    var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
    try std.testing.expectEqual(0, try posix.poll(&fds, 0));
    _ = linux.kill(linux.getpid(), .WINCH);
    try std.testing.expectEqual(1, try posix.poll(&fds, 5000));
    try drainResize(fd);
    try std.testing.expectEqual(0, try posix.poll(&fds, 0));
}

test "processTreeRss walks children without scanning /proc and matches fallback scan" {
    if (is_windows or is_macos) return error.SkipZigTest;
    const io = std.testing.io;
    const page_bytes: u64 = @intCast(std.heap.pageSize());
    const self_pid = selfPid();

    const fast = processTreeRss(io, self_pid);
    try std.testing.expect(fast > 0);
    const scan = processTreeRssScan(io, self_pid, page_bytes);
    try std.testing.expect(scan > 0);

    // Non-existent / invalid PIDs yield 0.
    try std.testing.expectEqual(@as(u64, 0), processTreeRss(io, -1));
    try std.testing.expectEqual(@as(u64, 0), processTreeRss(io, 0));

    // A live child's RSS is included in the parent's total.
    var pipe_fds: [2]posix.fd_t = undefined;
    try std.testing.expectEqual(posix.E.SUCCESS, linux.errno(linux.pipe2(&pipe_fds, .{})));
    const rc = linux.fork();
    try std.testing.expectEqual(posix.E.SUCCESS, linux.errno(rc));
    if (rc == 0) {
        _ = linux.close(pipe_fds[1]);
        var b: [1]u8 = undefined;
        _ = linux.read(pipe_fds[0], &b, 1);
        linux.exit_group(0);
    }
    _ = linux.close(pipe_fds[0]);
    const child_pid: i32 = @intCast(rc);
    defer {
        _ = linux.close(pipe_fds[1]);
        var status: i32 = 0;
        _ = linux.waitpid(child_pid, &status, 0);
    }

    const dir = try Io.Dir.openDirAbsolute(io, "/proc", .{});
    defer dir.close(io);
    const tree = processTreeRssChildren(io, dir, self_pid, page_bytes).?;
    const child_rss = readRssBytes(io, dir, child_pid, page_bytes);
    try std.testing.expect(child_rss > 0);
    try std.testing.expect(tree > child_rss);
    const scan_tree = processTreeRssScan(io, self_pid, page_bytes);
    try std.testing.expect(scan_tree > child_rss);
}
