//! The one place that knows which operating system this is.
//!
//! Most of what cinnamon needs from the kernel is plain POSIX, but Zig
//! spells it two ways: raw `std.os.linux` syscalls on Linux, where no libc
//! is linked, and libc on Darwin, where libc is the stable ABI. The two
//! also disagree about errors. A Linux syscall returns the negated errno
//! as a `usize`, while libc returns -1 and leaves the number elsewhere.
//!
//! This module picks a backend at comptime and normalizes every result to
//! the Linux shape, so callers keep one habit everywhere: check `errno(rc)`,
//! then use `rc` as the count or descriptor it is. Anything only one kernel
//! has — `statx`, `renameat2`, pidfds, `signalfd`, anonymous files — gets a
//! named operation here with the other kernel's equivalent, or an honest
//! refusal where there isn't one. Nothing else should import `std.os.linux`.
//!
//! Windows isn't a POSIX system and none of this applies to it. Building
//! for it fails here, on purpose, rather than pretending.

const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;

pub const is_linux = builtin.os.tag == .linux;
pub const is_darwin = builtin.os.tag.isDarwin();

comptime {
    if (!is_linux and !is_darwin)
        @compileError("cinnamon needs a sys backend for " ++ @tagName(builtin.os.tag) ++ "; Linux and Darwin have one");
}

const linux = if (is_linux) std.os.linux else void;
const c = std.c;

// -- Types and constants ---------------------------------------------------
//
// `std.posix` already re-exports these from whichever backend the target
// uses, including Darwin's own values for things like `MSG.NOSIGNAL`.

pub const fd_t = posix.fd_t;
pub const pid_t = posix.pid_t;
pub const socklen_t = posix.socklen_t;
pub const mode_t = posix.mode_t;
pub const timespec = posix.timespec;
pub const timeval = posix.timeval;
pub const sockaddr = posix.sockaddr;
pub const E = posix.E;
pub const O = posix.O;
pub const S = posix.S;
pub const AF = posix.AF;
pub const SOCK = posix.SOCK;
pub const MSG = posix.MSG;
pub const SOL = posix.SOL;
pub const SO = posix.SO;
pub const SA = posix.SA;
pub const SHUT = posix.SHUT;
pub const SEEK = posix.SEEK;
pub const W = posix.W;
pub const NAME_MAX = posix.NAME_MAX;

/// `AT_*`, plus `EMPTY_PATH`, which Darwin doesn't have as a flag. There it
/// only tells `statAt` to stat the descriptor itself, so the bit just has
/// to not clash with a real one.
pub const AT = struct {
    pub const FDCWD = posix.AT.FDCWD;
    pub const SYMLINK_NOFOLLOW = posix.AT.SYMLINK_NOFOLLOW;
    pub const REMOVEDIR = posix.AT.REMOVEDIR;
    pub const EMPTY_PATH: u32 = if (is_linux) linux.AT.EMPTY_PATH else 0x1000;
};

/// Opening something only to name it: `O_PATH` on Linux. Darwin has no
/// equivalent, so it opens for reading instead, which needs permission
/// `O_PATH` wouldn't and is why these aren't just constants at call sites.
pub const path_flags: O = if (is_linux)
    .{ .PATH = true, .CLOEXEC = true }
else
    .{ .CLOEXEC = true, .NONBLOCK = true, .NOCTTY = true };
pub const path_dir_flags: O = if (is_linux)
    .{ .PATH = true, .DIRECTORY = true, .CLOEXEC = true }
else
    .{ .DIRECTORY = true, .CLOEXEC = true };
pub const path_dir_nofollow_flags: O = if (is_linux)
    .{ .PATH = true, .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true }
else
    .{ .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true };

// -- Results ---------------------------------------------------------------

/// Which error a result carries, or `.SUCCESS`.
pub fn errno(rc: usize) E {
    const signed: isize = @bitCast(rc);
    if (signed >= 0 or signed < -4095) return .SUCCESS;
    return @fromBackingInt(@intCast(-signed));
}

/// A failed result, for tests that stand in for a kernel that can't.
pub fn failed(e: E) usize {
    return @bitCast(-@as(isize, @backingInt(e)));
}

/// A libc result in the shape above. The errno has to be read before
/// anything else runs, which is why this wraps the call directly.
fn wrap(rc: anytype) usize {
    return if (rc == -1) failed(c.errno(rc)) else @intCast(rc);
}

// -- Process ---------------------------------------------------------------

pub fn getpid() pid_t {
    return if (is_linux) linux.getpid() else c.getpid();
}

pub fn getppid() pid_t {
    return if (is_linux) linux.getppid() else c.getppid();
}

pub fn geteuid() posix.uid_t {
    return if (is_linux) linux.geteuid() else c.geteuid();
}

pub fn kill(pid: pid_t, sig: posix.SIG) usize {
    return if (is_linux) linux.kill(pid, sig) else wrap(c.kill(pid, sig));
}

pub fn fork() usize {
    return if (is_linux) linux.fork() else wrap(c.fork());
}

pub fn waitpid(pid: pid_t, status: *i32, flags: u32) usize {
    return if (is_linux) linux.waitpid(pid, status, flags) else wrap(c.waitpid(pid, status, @intCast(flags)));
}

/// Ends the process without running anything on the way out, which is what
/// a signal handler and a forked child both need.
pub fn exitNow(code: i32) noreturn {
    if (is_linux) linux.exit_group(code) else c._exit(code);
}

/// Sends this thread a signal again, once the handler that caught it is
/// gone. Darwin's `raise` already means this thread.
pub fn reraise(sig: posix.SIG) void {
    if (is_linux) _ = linux.tkill(linux.gettid(), sig) else _ = c.raise(sig);
}

/// Asks the kernel to kill this process when its parent dies, where it can.
/// Darwin can't, so a caller there has to notice a changed parent itself;
/// the one caller already checks before it does anything.
pub fn dieWithParent() void {
    if (is_linux) _ = linux.prctl(@backingInt(linux.PR.SET_PDEATHSIG), @backingInt(posix.SIG.KILL), 0, 0, 0);
}

/// A descriptor that becomes readable when `pid` exits, or null. Linux
/// calls it a pidfd. Darwin answers the same question with a kqueue
/// watching one process, and a kqueue polls like any other descriptor.
/// Either way the child still has to be reaped.
pub fn childExitFd(pid: pid_t) ?fd_t {
    if (is_linux) {
        const rc = linux.pidfd_open(pid, 0);
        return if (errno(rc) == .SUCCESS) @intCast(rc) else null;
    }
    const queue = c.kqueue();
    if (queue < 0) return null;
    const evfilt_proc = -5;
    const ev_add = 0x0001;
    const ev_oneshot = 0x0010;
    const note_exit: u32 = 0x8000_0000;
    const change = [_]c.Kevent{.{
        .ident = @intCast(pid),
        .filter = evfilt_proc,
        .flags = ev_add | ev_oneshot,
        .fflags = note_exit,
        .data = 0,
        .udata = 0,
    }};
    var none: [0]c.Kevent = .{};
    // Registering a process that's already gone fails here, which is the
    // same answer a caller gets from a pidfd they can't open.
    if (c.kevent(queue, &change, 1, &none, 0, null) < 0) {
        _ = close(queue);
        return null;
    }
    setCloexec(queue);
    return queue;
}

// -- Clocks ----------------------------------------------------------------
//
// `clock_gettime` itself is async-signal-safe on both kernels, so these
// stay usable inside a handler. Only the clock names differ.

fn clockNs(comptime which: enum { monotonic, file }) ?i96 {
    var ts: timespec = .{ .sec = 0, .nsec = 0 };
    const rc = if (is_linux)
        linux.clock_gettime(switch (which) {
            .monotonic => .MONOTONIC,
            // The coarse clock is the one that stamps files, and it moves
            // in visible steps, which is the point of asking for it.
            .file => .REALTIME_COARSE,
        }, &ts)
    else
        wrap(c.clock_gettime(switch (which) {
            .monotonic => .MONOTONIC,
            // Darwin has no coarse variant and stamps from the real clock.
            .file => .REALTIME,
        }, &ts));
    if (errno(rc) != .SUCCESS) return null;
    return @as(i96, ts.sec) * std.time.ns_per_s + ts.nsec;
}

pub fn monotonicNs() ?u64 {
    const ns = clockNs(.monotonic) orelse return null;
    return @intCast(@max(0, ns));
}

pub fn monotonicMs() i64 {
    const ns = clockNs(.monotonic) orelse return 0;
    return @intCast(@divTrunc(ns, std.time.ns_per_ms));
}

/// The clock that stamps files, in nanoseconds.
pub fn fileClockNs() ?i96 {
    return clockNs(.file);
}

// -- Descriptors -----------------------------------------------------------

pub fn close(fd: fd_t) usize {
    return if (is_linux) linux.close(fd) else wrap(c.close(fd));
}

pub fn read(fd: fd_t, buf: [*]u8, count: usize) usize {
    return if (is_linux) linux.read(fd, buf, count) else wrap(c.read(fd, buf, count));
}

pub fn write(fd: fd_t, buf: [*]const u8, count: usize) usize {
    return if (is_linux) linux.write(fd, buf, count) else wrap(c.write(fd, buf, count));
}

pub fn dup2(old: fd_t, new: fd_t) usize {
    return if (is_linux) linux.dup2(old, new) else wrap(c.dup2(old, new));
}

pub fn pipe(fds: *[2]fd_t) usize {
    return if (is_linux) linux.pipe(fds) else wrap(c.pipe(fds));
}

/// A pipe whose ends don't survive exec. Darwin has no `pipe2`, so the
/// flags go on afterwards; nothing else runs in between here, since the
/// process is single-threaded.
pub fn pipeCloexec(fds: *[2]fd_t) usize {
    if (is_linux) return linux.pipe2(fds, .{ .CLOEXEC = true });
    const rc = wrap(c.pipe(fds));
    if (errno(rc) == .SUCCESS) for (fds.*) |fd| setCloexec(fd);
    return rc;
}

fn fcntl(fd: fd_t, cmd: i32, arg: usize) usize {
    return if (is_linux) linux.fcntl(fd, cmd, arg) else wrap(c.fcntl(fd, cmd, @as(c_int, @intCast(arg))));
}

pub fn setCloexec(fd: fd_t) void {
    _ = fcntl(fd, posix.F.SETFD, posix.FD_CLOEXEC);
}

/// Whether anything is open on `fd` at all.
pub fn fdOpen(fd: fd_t) bool {
    return errno(fcntl(fd, posix.F.GETFD, 0)) == .SUCCESS;
}

/// Whether `fd` is a pipe, which is how a script's report channel is told
/// apart from a file the script pointed the same number at.
pub fn isPipe(fd: fd_t) bool {
    var stat: Stat = undefined;
    return errno(statAt(fd, "", AT.EMPTY_PATH, &stat)) == .SUCCESS and stat.mode & S.IFMT == S.IFIFO;
}

pub fn setNonBlocking(fd: fd_t) bool {
    const flags = fcntl(fd, posix.F.GETFL, 0);
    if (errno(flags) != .SUCCESS) return false;
    const nonblock: u32 = @bitCast(O{ .NONBLOCK = true });
    return errno(fcntl(fd, posix.F.SETFL, flags | nonblock)) == .SUCCESS;
}

pub fn fsync(fd: fd_t) usize {
    return if (is_linux) linux.fsync(fd) else wrap(c.fsync(fd));
}

pub fn lseek(fd: fd_t, offset: i64, whence: u32) usize {
    // Linux spells the result u64; the error rides in it the same way.
    return if (is_linux) @intCast(linux.lseek(fd, offset, whence)) else wrap(c.lseek(fd, @intCast(offset), @intCast(whence)));
}

/// The terminal's size, where there is a terminal. The request number and
/// the variadic libc call are both things no caller should have to know.
pub fn windowSize(fd: fd_t) ?posix.winsize {
    var ws: posix.winsize = undefined;
    const rc = if (is_linux)
        linux.ioctl(fd, linux.T.IOCGWINSZ, @intFromPtr(&ws))
    else
        wrap(c.ioctl(fd, @as(c_int, @bitCast(@as(u32, @intCast(posix.T.IOCGWINSZ)))), &ws));
    return if (errno(rc) == .SUCCESS) ws else null;
}

// -- Sockets ---------------------------------------------------------------
//
// Darwin's `SOCK.CLOEXEC` and `SOCK.NONBLOCK` are Zig's own invented bits,
// not kernel flags, so they're taken off before the call and applied with
// `fcntl` after it. Callers pass them the same way on both systems.

fn socketFlags(kind: u32, fds: []const fd_t) void {
    if (is_linux) return;
    for (fds) |fd| {
        if (kind & SOCK.CLOEXEC != 0) setCloexec(fd);
        if (kind & SOCK.NONBLOCK != 0) _ = setNonBlocking(fd);
    }
}

fn bareKind(kind: u32) u32 {
    return if (is_linux) kind else kind & ~@as(u32, SOCK.CLOEXEC | SOCK.NONBLOCK);
}

pub fn socket(domain: u32, kind: u32, protocol: u32) usize {
    const rc = if (is_linux) linux.socket(domain, kind, protocol) else wrap(c.socket(domain, bareKind(kind), protocol));
    if (errno(rc) == .SUCCESS) socketFlags(kind, &.{@intCast(rc)});
    return rc;
}

pub fn socketpair(domain: u32, kind: u32, protocol: u32, fds: *[2]fd_t) usize {
    const rc = if (is_linux) linux.socketpair(domain, kind, protocol, fds) else wrap(c.socketpair(domain, bareKind(kind), protocol, fds));
    if (errno(rc) == .SUCCESS) socketFlags(kind, fds);
    return rc;
}

/// The next client, on a descriptor that doesn't survive exec. Darwin has
/// no `accept4`, so the flag goes on afterwards.
pub fn acceptCloexec(fd: fd_t) usize {
    const rc = if (is_linux) linux.accept4(fd, null, null, linux.SOCK.CLOEXEC) else wrap(c.accept(fd, null, null));
    if (!is_linux and errno(rc) == .SUCCESS) setCloexec(@intCast(rc));
    return rc;
}

pub fn bind(fd: fd_t, addr: *const sockaddr, len: socklen_t) usize {
    return if (is_linux) linux.bind(fd, addr, len) else wrap(c.bind(fd, addr, len));
}

pub fn connect(fd: fd_t, addr: *const anyopaque, len: socklen_t) usize {
    return if (is_linux) linux.connect(fd, addr, len) else wrap(c.connect(fd, @ptrCast(addr), len));
}

pub fn sendto(fd: fd_t, buf: [*]const u8, len: usize, flags: u32, addr: ?*const sockaddr, alen: socklen_t) usize {
    return if (is_linux) linux.sendto(fd, buf, len, flags, addr, alen) else wrap(c.sendto(fd, buf, len, flags, addr, alen));
}

pub fn recvfrom(fd: fd_t, buf: [*]u8, len: usize, flags: u32, addr: ?*sockaddr, alen: ?*socklen_t) usize {
    return if (is_linux) linux.recvfrom(fd, buf, len, flags, addr, alen) else wrap(c.recvfrom(fd, buf, len, flags, addr, alen));
}

pub fn setsockopt(fd: fd_t, level: i32, optname: u32, optval: [*]const u8, optlen: socklen_t) usize {
    return if (is_linux) linux.setsockopt(fd, level, optname, optval, optlen) else wrap(c.setsockopt(fd, level, optname, optval, optlen));
}

pub fn shutdown(fd: fd_t, how: i32) usize {
    return if (is_linux) linux.shutdown(fd, how) else wrap(c.shutdown(fd, how));
}

// -- Files -----------------------------------------------------------------

pub fn open(path: [*:0]const u8, flags: O, mode: mode_t) usize {
    return if (is_linux) linux.open(path, flags, mode) else wrap(c.open(path, flags, mode));
}

pub fn openat(dir: fd_t, path: [*:0]const u8, flags: O, mode: mode_t) usize {
    return if (is_linux) linux.openat(dir, path, flags, mode) else wrap(c.openat(dir, path, flags, mode));
}

pub fn mkdir(path: [*:0]const u8, mode: mode_t) usize {
    return if (is_linux) linux.mkdir(path, mode) else wrap(c.mkdir(path, mode));
}

pub fn mkdirat(dir: fd_t, path: [*:0]const u8, mode: mode_t) usize {
    return if (is_linux) linux.mkdirat(dir, path, mode) else wrap(c.mkdirat(dir, path, mode));
}

pub fn rmdir(path: [*:0]const u8) usize {
    return if (is_linux) linux.rmdir(path) else wrap(c.rmdir(path));
}

pub fn unlink(path: [*:0]const u8) usize {
    return if (is_linux) linux.unlink(path) else wrap(c.unlink(path));
}

pub fn unlinkat(dir: fd_t, path: [*:0]const u8, flags: u32) usize {
    return if (is_linux) linux.unlinkat(dir, path, flags) else wrap(c.unlinkat(dir, path, flags));
}

pub fn symlinkat(target: [*:0]const u8, dir: fd_t, path: [*:0]const u8) usize {
    return if (is_linux) linux.symlinkat(target, dir, path) else wrap(c.symlinkat(target, dir, path));
}

pub fn linkat(old_dir: fd_t, old: [*:0]const u8, dir: fd_t, path: [*:0]const u8, flags: u32) usize {
    return if (is_linux) linux.linkat(old_dir, old, dir, path, flags) else wrap(c.linkat(old_dir, old, dir, path, flags));
}

pub fn readlinkat(dir: fd_t, path: [*:0]const u8, buf: [*]u8, len: usize) usize {
    return if (is_linux) linux.readlinkat(dir, path, buf, len) else wrap(c.readlinkat(dir, path, buf, len));
}

pub fn chmod(path: [*:0]const u8, mode: mode_t) usize {
    return if (is_linux) linux.chmod(path, mode) else wrap(c.chmod(path, mode));
}

pub fn fchmod(fd: fd_t, mode: mode_t) usize {
    return if (is_linux) linux.fchmod(fd, mode) else wrap(c.fchmod(fd, mode));
}

pub fn fchmodat(dir: fd_t, path: [*:0]const u8, mode: mode_t) usize {
    return if (is_linux) linux.fchmodat(dir, path, mode) else wrap(c.fchmodat(dir, path, mode, 0));
}

pub fn utimensat(dir: fd_t, path: [*:0]const u8, times: *const [2]timespec, flags: u32) usize {
    return if (is_linux) linux.utimensat(dir, path, times, flags) else wrap(c.utimensat(dir, path, times, flags));
}

pub fn futimens(fd: fd_t, times: *const [2]timespec) usize {
    return if (is_linux) linux.futimens(fd, times) else wrap(c.futimens(fd, times));
}

const darwin_extra = struct {
    extern "c" fn mkfifo(path: [*:0]const u8, mode: mode_t) c_int;
    extern "c" fn mkstemp(template: [*:0]u8) c_int;
    extern "c" fn posix_openpt(flags: c_int) c_int;
    extern "c" fn grantpt(fd: fd_t) c_int;
    extern "c" fn unlockpt(fd: fd_t) c_int;
    extern "c" fn ptsname(fd: fd_t) ?[*:0]u8;
};

pub fn makeFifo(path: [*:0]const u8, mode: mode_t) usize {
    return if (is_linux) linux.mknod(path, S.IFIFO | mode, 0) else wrap(darwin_extra.mkfifo(path, mode));
}

/// Darwin has no `mknodat` and no `mkfifoat`, so a FIFO under an open
/// directory isn't something it can make. The only caller left is a test of
/// a Linux-only feature.
pub fn makeFifoAt(dir: fd_t, name: [*:0]const u8, mode: mode_t) usize {
    _ = .{ dir, name, mode };
    return if (is_linux) linux.mknodat(dir, name, S.IFIFO | mode, 0) else failed(.NOSYS);
}

/// How a rename should treat a file already at the destination. Both
/// kernels can refuse to replace and can exchange two files; they just
/// spell it `renameat2` and `renameatx_np`, and a file system may still
/// refuse either, which callers already fall back from.
pub const Rename = enum { replace, no_replace, exchange };

pub fn renameAt(old_dir: fd_t, old: [*:0]const u8, dir: fd_t, path: [*:0]const u8, how: Rename) usize {
    if (is_linux) return linux.renameat2(old_dir, old, dir, path, switch (how) {
        .replace => .{},
        .no_replace => .{ .NOREPLACE = true },
        .exchange => .{ .EXCHANGE = true },
    });
    return wrap(c.renameatx_np(old_dir, old, dir, path, switch (how) {
        .replace => .{},
        .no_replace => .{ .EXCL = true },
        .exchange => .{ .SWAP = true },
    }));
}

// -- What a file is --------------------------------------------------------
//
// Linux answers with `statx`, because the birth time matters and `stat`
// hasn't got it. Darwin's `stat` carries one already. Callers see one
// struct either way, with the birth time optional rather than a mask to
// remember to check, and with the device as the single number git records
// in its index instead of two halves each library packs differently.

pub const Timestamp = struct {
    sec: i64,
    nsec: u32,
};

pub const Stat = struct {
    mode: u16,
    nlink: u32,
    uid: posix.uid_t,
    ino: u64,
    size: u64,
    dev: u64,
    atime: Timestamp,
    ctime: Timestamp,
    mtime: Timestamp,
    /// Null where the file system doesn't keep one.
    btime: ?Timestamp,
};

/// `name` under `dir`, or the descriptor itself with `AT.EMPTY_PATH`.
/// `AT.SYMLINK_NOFOLLOW` describes the link rather than its target.
pub fn statAt(dir: fd_t, name: [*:0]const u8, flags: u32, out: *Stat) usize {
    if (is_linux) {
        var raw: linux.Statx = undefined;
        const mask: linux.STATX = mask: {
            var m: linux.STATX = .BASIC_STATS;
            m.BTIME = true;
            break :mask m;
        };
        const rc = linux.statx(dir, name, flags, mask, &raw);
        if (errno(rc) != .SUCCESS) return rc;
        // A file system that won't even say what kind of thing this is
        // hasn't answered, whatever else it filled in.
        if (!raw.mask.TYPE or !raw.mask.UID) return failed(.INVAL);
        out.* = .{
            .mode = raw.mode,
            .nlink = raw.nlink,
            .uid = raw.uid,
            .ino = raw.ino,
            .size = raw.size,
            // As the C library packs a device's two numbers, which is what
            // git saw when it wrote its index.
            .dev = (@as(u64, raw.dev_major) & 0xfff) << 8 | raw.dev_minor & 0xff |
                (@as(u64, raw.dev_minor) & ~@as(u64, 0xff)) << 12,
            .atime = .{ .sec = raw.atime.sec, .nsec = raw.atime.nsec },
            .ctime = .{ .sec = raw.ctime.sec, .nsec = raw.ctime.nsec },
            .mtime = .{ .sec = raw.mtime.sec, .nsec = raw.mtime.nsec },
            .btime = if (raw.mask.BTIME) .{ .sec = raw.btime.sec, .nsec = raw.btime.nsec } else null,
        };
        return rc;
    }
    var raw: c.Stat = undefined;
    const rc = if (flags & AT.EMPTY_PATH != 0)
        wrap(c.fstat(dir, &raw))
    else
        wrap(c.fstatat(dir, name, &raw, flags & AT.SYMLINK_NOFOLLOW));
    if (errno(rc) != .SUCCESS) return rc;
    out.* = .{
        .mode = @intCast(raw.mode),
        .nlink = @intCast(raw.nlink),
        .uid = raw.uid,
        .ino = @intCast(raw.ino),
        .size = @intCast(@max(0, raw.size)),
        .dev = @as(u32, @bitCast(raw.dev)),
        .atime = stamp(raw.atimespec),
        .ctime = stamp(raw.ctimespec),
        .mtime = stamp(raw.mtimespec),
        // A zero birth time is Darwin saying it doesn't know.
        .btime = if (raw.birthtimespec.sec == 0 and raw.birthtimespec.nsec == 0) null else stamp(raw.birthtimespec),
    };
    return rc;
}

fn stamp(ts: timespec) Timestamp {
    return .{ .sec = ts.sec, .nsec = @intCast(ts.nsec) };
}

// -- Terminal resize -------------------------------------------------------
//
// A descriptor that becomes readable when the terminal changes size, so an
// input loop can poll it beside the keyboard. Linux has `signalfd` for
// exactly this. Darwin doesn't, so it gets the older trick: a handler whose
// only job is writing one byte into a pipe. The signal mask is scoped to
// the watch either way, so subprocesses inherit it unchanged.

var resize_pipe: fd_t = -1;

fn resizeHandler(_: posix.SIG) callconv(.c) void {
    if (resize_pipe >= 0) _ = write(resize_pipe, "w", 1);
}

pub const ResizeWatch = struct {
    fd: fd_t,
    previous: posix.sigset_t,
    old_action: posix.Sigaction = undefined,
    write_fd: fd_t = -1,

    pub fn init() !ResizeWatch {
        var mask = posix.sigemptyset();
        posix.sigaddset(&mask, .WINCH);
        if (is_linux) {
            const fd = try posix.signalfd(-1, &mask, linux.SFD.CLOEXEC);
            var previous: posix.sigset_t = undefined;
            posix.sigprocmask(posix.SIG.BLOCK, &mask, &previous);
            return .{ .fd = fd, .previous = previous };
        }
        var fds: [2]fd_t = undefined;
        if (errno(pipeCloexec(&fds)) != .SUCCESS) return error.PipeFailed;
        errdefer {
            _ = close(fds[0]);
            _ = close(fds[1]);
        }
        // The handler must never block on a pipe nobody has drained yet.
        if (!setNonBlocking(fds[1]) or !setNonBlocking(fds[0])) return error.PipeFailed;
        var previous: posix.sigset_t = undefined;
        posix.sigprocmask(posix.SIG.BLOCK, &mask, &previous);
        resize_pipe = fds[1];
        var old: posix.Sigaction = undefined;
        const act: posix.Sigaction = .{ .handler = .{ .handler = resizeHandler }, .mask = posix.sigemptyset(), .flags = 0 };
        posix.sigaction(.WINCH, &act, &old);
        // Unlike a signalfd, a handler only runs while the signal is let
        // through, whatever mask this process was started with.
        posix.sigprocmask(posix.SIG.UNBLOCK, &mask, null);
        return .{ .fd = fds[0], .previous = previous, .old_action = old, .write_fd = fds[1] };
    }

    pub fn deinit(watch: ResizeWatch) void {
        if (is_linux) {
            posix.sigprocmask(posix.SIG.SETMASK, &watch.previous, null);
        } else {
            posix.sigprocmask(posix.SIG.SETMASK, &watch.previous, null);
            resize_pipe = -1;
            posix.sigaction(.WINCH, &watch.old_action, null);
            if (watch.write_fd >= 0) _ = close(watch.write_fd);
        }
        _ = close(watch.fd);
    }

    /// Takes what's waiting, so the next resize rings again.
    pub fn drain(watch: ResizeWatch) void {
        if (is_linux) {
            var info: linux.signalfd_siginfo = undefined;
            _ = posix.read(watch.fd, std.mem.asBytes(&info)) catch {};
        } else {
            var buf: [64]u8 = undefined;
            while (true) {
                const n = read(watch.fd, &buf, buf.len);
                if (errno(n) != .SUCCESS or n == 0) break;
            }
        }
    }
};

/// A pseudo-terminal pair, for tests that need a real terminal. Linux hands
/// the slave over with an ioctl; Darwin names it and it gets opened.
pub fn openPty() !struct { master: fd_t, slave: fd_t } {
    if (is_linux) {
        const master = try posix.openat(AT.FDCWD, "/dev/ptmx", .{ .ACCMODE = .RDWR, .NOCTTY = true, .CLOEXEC = true }, 0);
        errdefer _ = close(master);
        var unlocked: c_int = 0;
        if (errno(linux.ioctl(master, linux.T.IOCSPTLCK, @intFromPtr(&unlocked))) != .SUCCESS) return error.NoPty;
        const opened = linux.ioctl(master, linux.T.IOCGPTPEER, @as(u32, @bitCast(O{ .ACCMODE = .RDWR, .NOCTTY = true })));
        if (errno(opened) != .SUCCESS) return error.NoPty;
        return .{ .master = master, .slave = @intCast(opened) };
    }
    const master = darwin_extra.posix_openpt(@bitCast(O{ .ACCMODE = .RDWR, .NOCTTY = true }));
    if (master < 0) return error.NoPty;
    errdefer _ = close(master);
    setCloexec(master);
    if (darwin_extra.grantpt(master) != 0 or darwin_extra.unlockpt(master) != 0) return error.NoPty;
    const name = darwin_extra.ptsname(master) orelse return error.NoPty;
    const rc = open(name, .{ .ACCMODE = .RDWR, .NOCTTY = true }, 0);
    if (errno(rc) != .SUCCESS) return error.NoPty;
    return .{ .master = master, .slave = @intCast(rc) };
}

// -- Files that aren't really files ----------------------------------------

/// A private file another program can open by path, for a prompt too large
/// for argv and too eager for a pipe. On Linux it never touches a disk and
/// `/proc` gives it a name. Darwin has nothing like that, so it's a
/// `mkstemp` file under `/tmp` with the permissions `mkstemp` gives it,
/// removed when the caller is done. That difference is real: a prompt is
/// briefly on disk there.
pub const ScratchFile = struct {
    fd: fd_t,
    path: []const u8,

    pub fn init(arena: std.mem.Allocator, name: []const u8) !ScratchFile {
        if (is_linux) {
            const fd = try anonymousFd(try arena.dupeSentinel(u8, name, 0), true);
            return .{ .fd = fd, .path = try std.fmt.allocPrint(arena, "/proc/{d}/fd/{d}", .{ getpid(), fd }) };
        }
        const template = try std.fmt.allocPrintSentinel(arena, "/tmp/{s}-XXXXXX", .{name}, 0);
        const fd = darwin_extra.mkstemp(template.ptr);
        if (fd < 0) return error.NoScratchFile;
        setCloexec(fd);
        return .{ .fd = fd, .path = template };
    }

    pub fn deinit(file: ScratchFile) void {
        _ = close(file.fd);
        if (!is_linux) {
            var buf: [256]u8 = undefined;
            if (file.path.len < buf.len) {
                @memcpy(buf[0..file.path.len], file.path);
                buf[file.path.len] = 0;
                _ = unlink(@ptrCast(&buf));
            }
        }
    }
};

/// A file with no name and no disk behind it, for state carried across
/// `exec`. Only Linux has one, and the caller carries secrets in it, so
/// this refuses elsewhere rather than quietly writing them to `/tmp`.
/// `/reload` is what that costs on Darwin.
pub fn anonymousFd(name: [*:0]const u8, cloexec: bool) !fd_t {
    if (!is_linux) return error.NoAnonymousFile;
    return posix.memfd_create(std.mem.sliceTo(name, 0), if (cloexec) linux.MFD.CLOEXEC else 0);
}

// -- Naming this process and its descriptors -------------------------------
//
// Linux has /proc for all of this. Darwin doesn't, and the replacements
// aren't all equivalent, so each one says what it loses.

/// This binary, for calling it back as a helper. On Linux it goes through
/// /proc, so a rebuild that replaces the file mid-session can't swap the
/// helpers out from under a running session. Darwin has no such handle:
/// the path is the real one, and a rebuild there does change what a later
/// helper runs. Nothing better is on offer, short of copying the binary.
pub fn ownExe(arena: std.mem.Allocator, io: std.Io) ![]const u8 {
    if (is_linux) return std.fmt.allocPrint(arena, "/proc/{d}/exe", .{getpid()});
    return std.process.executablePathAlloc(io, arena);
}

/// The real path of this binary, where a file has to name it for later.
pub fn ownExePath(arena: std.mem.Allocator, io: std.Io) ![]const u8 {
    const path = try std.process.executablePathAlloc(io, arena);
    const mark = " (deleted)";
    return if (std.mem.endsWith(u8, path, mark)) path[0 .. path.len - mark.len] else path;
}

/// A path that reopens what's already open on `fd`, rather than whatever
/// a name points at now.
pub fn fdPath(buf: []u8, fd: fd_t) []const u8 {
    return std.fmt.bufPrint(buf, if (is_linux) "/proc/self/fd/{d}" else "/dev/fd/{d}", .{fd}) catch unreachable;
}

/// Where an open descriptor actually is, symlinks and all resolved.
pub fn descriptorPath(fd: fd_t, buf: []u8) ?[]const u8 {
    if (is_linux) {
        var link: [64]u8 = undefined;
        const n = readlinkat(AT.FDCWD, std.fmt.bufPrintSentinel(&link, "/proc/self/fd/{d}", .{fd}, 0) catch unreachable, buf.ptr, buf.len);
        return if (errno(n) == .SUCCESS) buf[0..n] else null;
    }
    const f_getpath = 50;
    if (buf.len < 1024) return null;
    buf[0] = 0;
    if (c.fcntl(fd, f_getpath, buf.ptr) < 0) return null;
    return std.mem.sliceTo(buf, 0);
}

pub fn processAlive(pid: pid_t) bool {
    // Signal 0 asks whether it's there without sending anything. A process
    // this user can't signal still exists.
    return switch (errno(kill(pid, @fromBackingInt(0)))) {
        .SUCCESS, .PERM => true,
        else => false,
    };
}

pub const Process = struct {
    pid: pid_t,
    parent: pid_t,
    group: pid_t,
    /// The foreground group of its terminal, or -1 without one.
    foreground: pid_t,
};

/// Every process, with just enough to walk a tree or ask who holds a
/// terminal. Linux lists /proc; Darwin has no readable equivalent worth
/// binding to, so it asks `ps`, which is always there.
pub fn processes(arena: std.mem.Allocator, io: std.Io) ![]const Process {
    var out: std.ArrayList(Process) = .empty;
    if (is_linux) {
        const dir = std.Io.Dir.openDirAbsolute(io, "/proc", .{ .iterate = true }) catch return out.items;
        defer dir.close(io);
        var it = dir.iterate();
        while (it.next(io) catch null) |entry| {
            const pid = std.fmt.parseInt(pid_t, entry.name, 10) catch continue;
            const path = try std.fmt.allocPrint(arena, "{s}/stat", .{entry.name});
            const file = dir.openFile(io, path, .{}) catch continue;
            defer file.close(io);
            var buf: [1024]u8 = undefined;
            var reader = file.readerStreaming(io, &buf);
            const stat = reader.interface.allocRemaining(arena, .limited(4096)) catch continue;
            // The command name can hold spaces and parens; fields resume after it.
            const at = std.mem.findScalarLast(u8, stat, ')') orelse continue;
            var fields = std.mem.tokenizeScalar(u8, stat[at + 1 ..], ' ');
            _ = fields.next(); // state
            const parent = std.fmt.parseInt(pid_t, fields.next() orelse continue, 10) catch continue;
            const group = std.fmt.parseInt(pid_t, fields.next() orelse continue, 10) catch continue;
            _ = fields.next(); // session
            _ = fields.next(); // tty
            const foreground = std.fmt.parseInt(pid_t, fields.next() orelse continue, 10) catch -1;
            try out.append(arena, .{ .pid = pid, .parent = parent, .group = group, .foreground = foreground });
        }
        return out.items;
    }
    const result = std.process.run(arena, io, .{
        .argv = &.{ "/bin/ps", "-axo", "pid=,ppid=,pgid=,tpgid=" },
        .stdout_limit = .limited(4 * 1024 * 1024),
        .stderr_limit = .limited(4096),
    }) catch return out.items;
    var lines = std.mem.tokenizeScalar(u8, result.stdout, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeAny(u8, line, " \t");
        const pid = std.fmt.parseInt(pid_t, fields.next() orelse continue, 10) catch continue;
        const parent = std.fmt.parseInt(pid_t, fields.next() orelse continue, 10) catch continue;
        const group = std.fmt.parseInt(pid_t, fields.next() orelse continue, 10) catch continue;
        const foreground = std.fmt.parseInt(pid_t, fields.next() orelse continue, 10) catch -1;
        try out.append(arena, .{ .pid = pid, .parent = parent, .group = group, .foreground = foreground });
    }
    return out.items;
}

/// Binds or connects a Unix socket named `name` under an open directory.
/// A socket path holds barely a hundred bytes and a state directory can be
/// deeper than that, so Linux goes through /proc. Darwin has no path for a
/// descriptor, so this steps into the directory, names the socket there and
/// steps back; the process is single-threaded, so nothing else sees it.
fn unixAt(comptime what: enum { bind, connect }, fd: fd_t, dir: fd_t, name: []const u8) usize {
    var address: sockaddr.un = .{ .path = @splat(0) };
    if (is_linux) {
        _ = std.fmt.bufPrint(address.path[0 .. address.path.len - 1], "/proc/self/fd/{d}/{s}", .{ dir, name }) catch return failed(.NAMETOOLONG);
        return switch (what) {
            .bind => bind(fd, @ptrCast(&address), @sizeOf(sockaddr.un)),
            .connect => connect(fd, @ptrCast(&address), @sizeOf(sockaddr.un)),
        };
    }
    if (name.len >= address.path.len) return failed(.NAMETOOLONG);
    @memcpy(address.path[0..name.len], name);
    const here = posix.openat(AT.FDCWD, ".", .{ .DIRECTORY = true, .CLOEXEC = true }, 0) catch return failed(.NOENT);
    defer _ = close(here);
    if (c.fchdir(dir) != 0) return failed(c.errno(@as(c_int, -1)));
    defer _ = c.fchdir(here);
    const len: socklen_t = @intCast(@offsetOf(sockaddr.un, "path") + name.len + 1);
    return switch (what) {
        .bind => bind(fd, @ptrCast(&address), len),
        .connect => connect(fd, @ptrCast(&address), len),
    };
}

pub fn bindUnixAt(fd: fd_t, dir: fd_t, name: []const u8) usize {
    return unixAt(.bind, fd, dir, name);
}

pub fn connectUnixAt(fd: fd_t, dir: fd_t, name: []const u8) usize {
    return unixAt(.connect, fd, dir, name);
}

/// What opens a URL or file with whatever the desktop prefers.
pub const open_command = if (is_linux) "xdg-open" else "open";

/// The bash scripts run under. Apple still ships 3.2, which the prelude
/// now tolerates, but a newer one is worth preferring when it's there:
/// `lastpipe` and the fast command guards only exist from bash 4.
pub fn bashPath(io: std.Io) []const u8 {
    if (is_linux) return "bash";
    for ([_][]const u8{ "/opt/homebrew/bin/bash", "/usr/local/bin/bash" }) |path| {
        std.Io.Dir.cwd().access(io, path, .{ .execute = true }) catch continue;
        return path;
    }
    return "bash";
}

test "results carry their error the same way on both kernels" {
    const t = std.testing;
    try t.expectEqual(E.SUCCESS, errno(0));
    try t.expectEqual(E.SUCCESS, errno(12));
    try t.expectEqual(E.NOENT, errno(failed(.NOENT)));
    try t.expectEqual(E.INTR, errno(failed(.INTR)));
    // A count isn't an error just because it's large.
    try t.expectEqual(E.SUCCESS, errno(1 << 40));
}

test "a file describes itself, and a rename can refuse to replace" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "a", .data = "hello" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "b", .data = "x" });
    var stat: Stat = undefined;
    try t.expectEqual(E.SUCCESS, errno(statAt(tmp.dir.handle, "a", AT.SYMLINK_NOFOLLOW, &stat)));
    try t.expect(stat.mode & S.IFMT == S.IFREG);
    try t.expectEqual(@as(u64, 5), stat.size);
    try t.expectEqual(geteuid(), stat.uid);
    try t.expect(stat.ino != 0);
    // The descriptor itself, which is the case Darwin needs fstat for.
    var dir_stat: Stat = undefined;
    try t.expectEqual(E.SUCCESS, errno(statAt(tmp.dir.handle, "", AT.EMPTY_PATH, &dir_stat)));
    try t.expect(dir_stat.mode & S.IFMT == S.IFDIR);
    try t.expectEqual(E.NOENT, errno(statAt(tmp.dir.handle, "missing", 0, &stat)));

    // Refusing, then exchanging, are the two a plain rename can't do.
    try t.expect(errno(renameAt(tmp.dir.handle, "a", tmp.dir.handle, "b", .no_replace)) != .SUCCESS);
    try t.expectEqual(E.SUCCESS, errno(renameAt(tmp.dir.handle, "a", tmp.dir.handle, "b", .exchange)));
    try t.expectEqual(E.SUCCESS, errno(statAt(tmp.dir.handle, "a", 0, &stat)));
    try t.expectEqual(@as(u64, 1), stat.size);
}

test "a child that exits makes its descriptor readable" {
    const t = std.testing;
    const rc = fork();
    try t.expectEqual(E.SUCCESS, errno(rc));
    if (rc == 0) {
        // Long enough for the parent to start watching, which Darwin needs:
        // a kqueue can't be registered for a process that's already gone.
        var none: [0]posix.pollfd = .{};
        _ = posix.poll(&none, 200) catch {};
        exitNow(0);
    }
    const pid: pid_t = @intCast(rc);
    var status: i32 = 0;
    const watched = childExitFd(pid);
    try t.expect(watched != null);
    if (watched) |fd| {
        defer _ = close(fd);
        var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
        try t.expect(try posix.poll(&fds, 5000) != 0);
    }
    _ = waitpid(pid, &status, 0);
}
