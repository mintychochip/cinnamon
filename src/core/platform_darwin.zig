//! macOS stand-ins for the parts of `std.os.linux` and `std.posix` this
//! project calls. Same names, arguments and results (an error comes back as
//! `-errno` in a usize), on top of libc, because macOS has no stable syscall
//! numbers. Whatever isn't here fails to compile for macOS, which is the
//! point: add it with its real macOS meaning, or refuse the feature.
//!
//! Never run on a Mac so far; see docs/macos.md.

const std = @import("std");
const c = std.c;
const darwin_posix = std.posix;

// -- The shape of std.os.linux ------------------------------------------------

pub const linux = struct {
    pub const fd_t = c.fd_t;
    pub const pid_t = c.pid_t;
    pub const socklen_t = c.socklen_t;
    pub const timespec = c.timespec;
    pub const timeval = c.timeval;
    pub const sockaddr = c.sockaddr;
    pub const E = c.E;
    pub const F = c.F;
    pub const SA = c.SA;
    pub const SIG = c.SIG;
    pub const S = c.S;
    pub const W = c.W;
    pub const AF = c.AF;
    pub const SOL = c.SOL;
    pub const SO = c.SO;
    pub const SHUT = c.SHUT;
    /// CLOEXEC and NONBLOCK are std's own bits; `socket` applies them.
    pub const SOCK = c.SOCK;
    pub const SEEK = struct {
        pub const CUR = 1;
        pub const END = 2;
    };
    pub const T = struct {
        pub const IOCGWINSZ: u32 = @bitCast(@as(i32, @truncate(@as(i64, c.T.IOCGWINSZ))));
    };
    comptime {
        std.debug.assert(T.IOCGWINSZ == 0x40087468);
    }
    pub const FD_CLOEXEC = 1;
    pub const NAME_MAX = 255;
    pub const MSG = struct {
        pub const DONTWAIT = 0x80;
        /// Not a macOS flag, so `sendto` drops it. std's Io handles SIGPIPE.
        pub const NOSIGNAL = 0x4000_0000;
    };
    pub const AT = struct {
        pub const FDCWD = c.AT.FDCWD;
        pub const SYMLINK_NOFOLLOW = c.AT.SYMLINK_NOFOLLOW;
        pub const REMOVEDIR = c.AT.REMOVEDIR;
        /// Ours alone: `statx` turns it into fstat.
        pub const EMPTY_PATH = 0x1000_0000;
    };
    pub const CLOCK = enum { MONOTONIC, REALTIME_COARSE };
    pub const ITIMER = enum(i32) { REAL = 0 };
    pub const PR = enum(i32) { SET_PDEATHSIG = 1 };

    /// macOS's flags at their real bits, and a bit it doesn't use for PATH.
    pub const O = packed struct(u32) {
        ACCMODE: darwin_posix.ACCMODE = .RDONLY,
        NONBLOCK: bool = false,
        _3: u5 = 0,
        NOFOLLOW: bool = false,
        CREAT: bool = false,
        TRUNC: bool = false,
        EXCL: bool = false,
        _12: u5 = 0,
        NOCTTY: bool = false,
        _18: u2 = 0,
        DIRECTORY: bool = false,
        _21: u3 = 0,
        CLOEXEC: bool = false,
        _25: u5 = 0,
        PATH: bool = false,
        _31: u1 = 0,

        /// There's no O_PATH. An ordinary read-only descriptor does the same
        /// for a directory, though it needs permission to read it as well.
        fn native(flags: O) c.O {
            var out = flags;
            out.PATH = false;
            return @bitCast(out);
        }

        comptime {
            for (.{ "NONBLOCK", "NOFOLLOW", "CREAT", "TRUNC", "EXCL", "NOCTTY", "DIRECTORY", "CLOEXEC" }) |name|
                std.debug.assert(@bitOffsetOf(O, name) == @bitOffsetOf(c.O, name));
        }
    };

    pub const STATX = packed struct(u32) {
        TYPE: bool = false,
        UID: bool = false,
        BTIME: bool = false,
        _: u29 = 0,
        pub const BASIC_STATS: STATX = .{ .TYPE = true, .UID = true };
    };
    pub const statx_timestamp = struct { sec: i64, nsec: u32 };
    pub const Statx = struct {
        mask: STATX,
        mode: u16,
        nlink: u32,
        uid: u32,
        ino: u64,
        size: u64,
        atime: statx_timestamp,
        mtime: statx_timestamp,
        ctime: statx_timestamp,
        btime: statx_timestamp,
        dev_major: u32,
        dev_minor: u32,
    };
    pub const itimerspec = struct { it_interval: timespec, it_value: timespec };
    pub const RENAME = packed struct(u32) { NOREPLACE: bool = false, EXCHANGE: bool = false, _: u30 = 0 };

    pub fn errno(rc: usize) E {
        const signed: isize = @bitCast(rc);
        return if (signed > -4096 and signed < 0) @fromBackingInt(@intCast(-signed)) else .SUCCESS;
    }

    fn failure(e: E) usize {
        return @bitCast(-@as(isize, @intCast(@backingInt(e))));
    }

    fn result(rc: anytype) usize {
        return if (rc == -1) failure(c.errno(rc)) else @bitCast(@as(isize, @intCast(rc)));
    }

    // Files ---------------------------------------------------------------

    pub fn close(fd: fd_t) usize {
        return result(c.close(fd));
    }
    pub fn read(fd: fd_t, buf: [*]u8, len: usize) usize {
        return result(c.read(fd, buf, len));
    }
    pub fn write(fd: fd_t, buf: [*]const u8, len: usize) usize {
        return result(c.write(fd, buf, len));
    }
    pub fn lseek(fd: fd_t, offset: i64, whence: c_int) usize {
        return result(c.lseek(fd, offset, whence));
    }
    pub fn open(path: [*:0]const u8, flags: O, mode: c.mode_t) usize {
        return result(c.open(path, flags.native(), @as(c_uint, mode)));
    }
    pub fn dup2(old: fd_t, new: fd_t) usize {
        return result(c.dup2(old, new));
    }
    pub fn fcntl(fd: fd_t, cmd: i32, arg: usize) usize {
        // F_GETPIPE_SZ, which callers use to ask whether it's a pipe at all.
        if (cmd == 1032) {
            var stat: c.Stat = undefined;
            const rc = c.fstat(fd, &stat);
            if (rc == -1) return result(rc);
            return if (stat.mode & S.IFMT == S.IFIFO) 16 * 1024 else failure(.BADF);
        }
        return result(c.fcntl(fd, cmd, arg));
    }
    pub fn ioctl(fd: fd_t, request: u32, arg: usize) usize {
        return result(c.ioctl(fd, @bitCast(request), arg));
    }
    pub fn pipe(fds: *[2]fd_t) usize {
        return result(c.pipe(fds));
    }
    pub fn pipe2(fds: *[2]fd_t, flags: O) usize {
        const rc = pipe(fds);
        if (errno(rc) == .SUCCESS) for (fds) |fd| mark(fd, flags.CLOEXEC, flags.NONBLOCK);
        return rc;
    }
    pub fn fsync(fd: fd_t) usize {
        return result(c.fsync(fd));
    }
    pub fn mkdir(path: [*:0]const u8, mode: c.mode_t) usize {
        return result(c.mkdir(path, mode));
    }
    pub fn mkdirat(dir: fd_t, path: [*:0]const u8, mode: c.mode_t) usize {
        return result(c.mkdirat(dir, path, mode));
    }
    pub fn rmdir(path: [*:0]const u8) usize {
        return result(c.rmdir(path));
    }
    pub fn unlink(path: [*:0]const u8) usize {
        return result(c.unlink(path));
    }
    pub fn unlinkat(dir: fd_t, path: [*:0]const u8, flags: u32) usize {
        return result(c.unlinkat(dir, path, flags));
    }
    pub fn linkat(from_dir: fd_t, from: [*:0]const u8, dir: fd_t, path: [*:0]const u8, flags: u32) usize {
        return result(c.linkat(from_dir, from, dir, path, flags));
    }
    pub fn symlinkat(target: [*:0]const u8, dir: fd_t, path: [*:0]const u8) usize {
        return result(c.symlinkat(target, dir, path));
    }
    pub fn readlinkat(dir: fd_t, path: [*:0]const u8, buf: [*]u8, len: usize) usize {
        return result(c.readlinkat(dir, path, buf, len));
    }
    pub fn chmod(path: [*:0]const u8, mode: c.mode_t) usize {
        return result(c.chmod(path, mode));
    }
    pub fn fchmod(fd: fd_t, mode: c.mode_t) usize {
        return result(c.fchmod(fd, mode));
    }
    pub fn fchmodat(dir: fd_t, path: [*:0]const u8, mode: c.mode_t) usize {
        return result(c.fchmodat(dir, path, mode, 0));
    }
    pub fn utimensat(dir: fd_t, path: [*:0]const u8, times: *const [2]timespec, flags: u32) usize {
        return result(c.utimensat(dir, path, times, flags));
    }
    pub fn futimens(fd: fd_t, times: *const [2]timespec) usize {
        return result(c.futimens(fd, times));
    }
    /// Only for FIFOs, the one kind an ordinary user can make.
    pub fn mknod(path: [*:0]const u8, mode: u32, _: u32) usize {
        return if (mode & S.IFMT == S.IFIFO) result(mkfifo(path, @intCast(mode & 0o777))) else failure(.PERM);
    }
    pub fn mknodat(dir: fd_t, path: [*:0]const u8, mode: u32, _: u32) usize {
        return if (mode & S.IFMT == S.IFIFO) result(mkfifoat(dir, path, @intCast(mode & 0o777))) else failure(.PERM);
    }

    pub fn renameat2(from_dir: fd_t, from: [*:0]const u8, dir: fd_t, path: [*:0]const u8, flags: RENAME) usize {
        // A file system that can't answers OPNOTSUPP, where Linux says INVAL.
        return result(c.renameatx_np(from_dir, from, dir, path, .{ .EXCL = flags.NOREPLACE, .SWAP = flags.EXCHANGE }));
    }

    pub fn statx(dir: fd_t, path: [*:0]const u8, flags: u32, _: STATX, out: *Statx) usize {
        var stat: c.Stat = undefined;
        const rc = if (flags & AT.EMPTY_PATH != 0 and path[0] == 0)
            c.fstat(dir, &stat)
        else
            c.fstatat(dir, path, &stat, flags & AT.SYMLINK_NOFOLLOW);
        if (rc == -1) return result(rc);
        const dev: u32 = @bitCast(stat.dev);
        out.* = .{
            // Zero or -1 where the file system doesn't record it.
            .mask = .{ .TYPE = true, .UID = true, .BTIME = stat.birthtimespec.sec > 0 },
            .mode = stat.mode,
            .nlink = stat.nlink,
            .uid = stat.uid,
            .ino = stat.ino,
            .size = @intCast(@max(0, stat.size)),
            .atime = time(stat.atimespec),
            .mtime = time(stat.mtimespec),
            .ctime = time(stat.ctimespec),
            .btime = time(stat.birthtimespec),
            // Split so that packing them the way glibc does, as snapshot.zig
            // must to compare with git's index, gives st_dev back.
            .dev_major = dev >> 8 & 0xfff,
            .dev_minor = dev & 0xff | dev >> 20 << 8,
        };
        return 0;
    }

    fn time(t: c.timespec) statx_timestamp {
        return .{ .sec = t.sec, .nsec = @intCast(@max(0, t.nsec)) };
    }

    // Sockets -------------------------------------------------------------

    fn mark(fd: fd_t, cloexec: bool, nonblock: bool) void {
        if (cloexec) _ = c.fcntl(fd, F.SETFD, @as(usize, FD_CLOEXEC));
        if (nonblock) {
            const flags = c.fcntl(fd, F.GETFL, @as(usize, 0));
            if (flags != -1) _ = c.fcntl(fd, F.SETFL, @as(usize, @as(u32, @bitCast(flags)) | @as(u32, @bitCast(O{ .NONBLOCK = true }))));
        }
    }

    pub fn socket(domain: u32, kind: u32, protocol: u32) usize {
        const plain = kind & ~@as(u32, SOCK.CLOEXEC | SOCK.NONBLOCK);
        const rc = c.socket(domain, plain, protocol);
        if (rc == -1) return result(rc);
        mark(rc, kind & SOCK.CLOEXEC != 0, kind & SOCK.NONBLOCK != 0);
        // The default is 2 KB for a datagram and 4 KB waiting to be read, too
        // little for one long message between agents.
        if (domain == AF.UNIX and plain == SOCK.DGRAM) {
            const send: c_int = 256 * 1024;
            const wait: c_int = 1024 * 1024;
            _ = c.setsockopt(rc, SOL.SOCKET, SO.SNDBUF, &send, @sizeOf(c_int));
            _ = c.setsockopt(rc, SOL.SOCKET, SO.RCVBUF, &wait, @sizeOf(c_int));
        }
        return result(rc);
    }
    pub fn socketpair(domain: u32, kind: u32, protocol: u32, fds: *[2]fd_t) usize {
        const rc = c.socketpair(domain, kind & ~@as(u32, SOCK.CLOEXEC | SOCK.NONBLOCK), protocol, fds);
        if (rc == 0) for (fds) |fd| mark(fd, kind & SOCK.CLOEXEC != 0, kind & SOCK.NONBLOCK != 0);
        return result(rc);
    }
    pub fn accept4(fd: fd_t, addr: ?*sockaddr, len: ?*socklen_t, flags: u32) usize {
        const rc = c.accept(fd, addr, len);
        if (rc != -1) mark(rc, flags & SOCK.CLOEXEC != 0, flags & SOCK.NONBLOCK != 0);
        return result(rc);
    }
    pub fn connect(fd: fd_t, addr: *const anyopaque, len: socklen_t) usize {
        return result(c.connect(fd, @ptrCast(@alignCast(addr)), len));
    }
    pub fn bind(fd: fd_t, addr: *const sockaddr, len: socklen_t) usize {
        return result(c.bind(fd, addr, len));
    }
    pub fn shutdown(fd: fd_t, how: i32) usize {
        return result(c.shutdown(fd, how));
    }
    pub fn setsockopt(fd: fd_t, level: i32, name: u32, value: [*]const u8, len: socklen_t) usize {
        return result(c.setsockopt(fd, level, name, value, len));
    }
    pub fn sendto(fd: fd_t, buf: [*]const u8, len: usize, flags: u32, addr: ?*const sockaddr, addr_len: socklen_t) usize {
        const rc = result(c.sendto(fd, buf, len, flags & ~@as(u32, MSG.NOSIGNAL), addr, addr_len));
        // A reader with a full buffer, for which Linux says EAGAIN.
        return if (errno(rc) == .NOBUFS) failure(.AGAIN) else rc;
    }
    pub fn recvfrom(fd: fd_t, buf: [*]u8, len: usize, flags: u32, addr: ?*sockaddr, addr_len: ?*socklen_t) usize {
        return result(c.recvfrom(fd, buf, len, flags, addr, addr_len));
    }

    // Processes and time --------------------------------------------------

    pub fn fork() usize {
        return result(c.fork());
    }
    pub fn exit_group(status: i32) noreturn {
        c._exit(status);
    }
    pub fn getpid() pid_t {
        return c.getpid();
    }
    pub fn getppid() pid_t {
        return c.getppid();
    }
    pub fn geteuid() u32 {
        return c.geteuid();
    }
    pub fn getuid() u32 {
        return c.getuid();
    }
    pub fn kill(pid: pid_t, sig: SIG) usize {
        return result(c.kill(pid, sig));
    }
    /// There's no number for a thread here, and `tkill` only signals its own.
    pub fn gettid() pid_t {
        return 0;
    }
    pub fn tkill(_: pid_t, sig: SIG) usize {
        return if (c.pthread_kill(c.pthread_self(), sig) == 0) 0 else failure(.INVAL);
    }
    pub fn waitpid(pid: pid_t, status: *i32, flags: u32) usize {
        return result(c.waitpid(pid, status, @bitCast(flags)));
    }
    pub fn clock_gettime(clock: CLOCK, out: *timespec) usize {
        const rc = result(c.clock_gettime(switch (clock) {
            .MONOTONIC => .MONOTONIC,
            .REALTIME_COARSE => .REALTIME,
        }, out));
        // There's no coarse clock. Callers want one that never runs ahead of
        // the times on files, so this one is 2 ms behind.
        if (clock == .REALTIME_COARSE and rc == 0) {
            out.nsec -= 2 * std.time.ns_per_ms;
            if (out.nsec < 0) {
                out.nsec += std.time.ns_per_s;
                out.sec -= 1;
            }
        }
        return rc;
    }
    /// As on Linux, `nsec` really counts microseconds.
    pub fn setitimer(which: i32, value: *const itimerspec, _: ?*itimerspec) usize {
        const Value = extern struct { interval: timeval, value: timeval };
        const f = @extern(*const fn (c_int, *const Value, ?*Value) callconv(.c) c_int, .{ .name = "setitimer" });
        return result(f(which, &.{
            .interval = .{ .sec = @intCast(value.it_interval.sec), .usec = @intCast(value.it_interval.nsec) },
            .value = .{ .sec = @intCast(value.it_value.sec), .usec = @intCast(value.it_value.nsec) },
        }, null));
    }

    /// A descriptor `poll` reports once `pid` ends: a kqueue in place of a
    /// pidfd. A forked child doesn't inherit it.
    pub fn pidfd_open(pid: pid_t, _: u32) usize {
        const kq = c.kqueue();
        if (kq == -1) return result(kq);
        mark(kq, true, false);
        // One that ended but hasn't been waited for can't be watched any
        // more, though kill still finds it. That counts as ended. Neither
        // may find one that is just ending, hence the few tries.
        for (0..20) |_| {
            if (watchExit(kq, pid)) return result(kq);
            const zombie = c.kill(pid, @fromBackingInt(0)) == 0;
            if (zombie and
                change(kq, 0, c.EVFILT.USER, c.EV.ADD, 0) and
                change(kq, 0, c.EVFILT.USER, 0, c.NOTE.TRIGGER)) return result(kq);
            const wait: timespec = .{ .sec = 0, .nsec = std.time.ns_per_ms };
            _ = c.nanosleep(&wait, null);
        }
        _ = c.close(kq);
        return failure(.SRCH);
    }

    /// Only PDEATHSIG with SIGKILL. A thread waits for the parent's end,
    /// since the kernel has nothing like it. It makes only system calls, so
    /// it's safe in a build that is otherwise single-threaded. As on Linux,
    /// the caller compares `getppid` afterwards.
    pub fn prctl(option: i32, sig: usize, _: usize, _: usize, _: usize) usize {
        if (option != @backingInt(PR.SET_PDEATHSIG) or sig != @backingInt(SIG.KILL)) return failure(.INVAL);
        const parent = c.getppid();
        var thread: c.pthread_t = undefined;
        if (c.pthread_create(&thread, null, dieWith, @ptrFromInt(@as(usize, @intCast(parent)))) != .SUCCESS) return failure(.AGAIN);
        return 0;
    }

    fn dieWith(arg: ?*anyopaque) callconv(.c) ?*anyopaque {
        const parent: pid_t = @intCast(@intFromPtr(arg));
        const kq = c.kqueue();
        if (kq == -1) return null;
        if (watchExit(kq, parent)) {
            var event: [1]c.Kevent = undefined;
            while (c.kevent(kq, &event, 0, &event, 1, null) == -1) if (c.errno(-1) != .INTR) return null;
        }
        _ = c.kill(c.getpid(), .KILL);
        return null;
    }

    fn watchExit(kq: fd_t, pid: pid_t) bool {
        return change(kq, @intCast(pid), c.EVFILT.PROC, c.EV.ADD, 0x8000_0000); // NOTE_EXIT
    }
};

fn change(kq: c.fd_t, ident: usize, filter: i16, flags: u16, fflags: u32) bool {
    const event = [_]c.Kevent{.{ .ident = ident, .filter = filter, .flags = flags, .fflags = fflags, .data = 0, .udata = 0 }};
    var none: [1]c.Kevent = undefined;
    return c.kevent(kq, &event, 1, &none, 0, null) != -1;
}

// -- The shape of std.posix ---------------------------------------------------

/// std.posix, but for `errno` of the results above and flags with PATH.
pub const posix = struct {
    pub const E = darwin_posix.E;
    pub const SIG = darwin_posix.SIG;
    pub const POLL = darwin_posix.POLL;
    pub const AT = darwin_posix.AT;
    pub const V = darwin_posix.V;
    pub const fd_t = darwin_posix.fd_t;
    pub const mode_t = darwin_posix.mode_t;
    pub const pollfd = darwin_posix.pollfd;
    pub const termios = darwin_posix.termios;
    pub const winsize = darwin_posix.winsize;
    pub const sigset_t = darwin_posix.sigset_t;
    pub const siginfo_t = darwin_posix.siginfo_t;
    pub const Sigaction = darwin_posix.Sigaction;
    pub const errno = linux.errno;
    pub const read = darwin_posix.read;
    pub const poll = darwin_posix.poll;
    pub const sigaction = darwin_posix.sigaction;
    pub const sigemptyset = darwin_posix.sigemptyset;
    pub const sigaddset = darwin_posix.sigaddset;
    pub const sigprocmask = darwin_posix.sigprocmask;
    pub const setsockopt = darwin_posix.setsockopt;
    pub const setrlimit = darwin_posix.setrlimit;
    pub const tcgetattr = darwin_posix.tcgetattr;
    pub const tcsetattr = darwin_posix.tcsetattr;

    pub fn openat(dir: fd_t, path: []const u8, flags: linux.O, mode: mode_t) darwin_posix.OpenError!fd_t {
        return darwin_posix.openat(dir, path, flags.native(), mode) catch |err| sameError(flags, err);
    }
    pub fn openatZ(dir: fd_t, path: [*:0]const u8, flags: linux.O, mode: mode_t) darwin_posix.OpenError!fd_t {
        return darwin_posix.openatZ(dir, path, flags.native(), mode) catch |err| sameError(flags, err);
    }
    /// For a symlink where a directory should be, Linux says NOTDIR.
    fn sameError(flags: linux.O, err: darwin_posix.OpenError) darwin_posix.OpenError {
        return if (err == error.SymLinkLoop and flags.DIRECTORY and flags.NOFOLLOW) error.NotDir else err;
    }
};

// -- What only macOS has ------------------------------------------------------

/// Readable when the terminal changes size, whether or not the signal is
/// blocked. `drain` makes it quiet again.
pub fn watchSignal(sig: c.SIG) !c.fd_t {
    const kq = c.kqueue();
    if (kq == -1) return error.SystemResources;
    linux.mark(kq, true, false);
    if (change(kq, @backingInt(sig), c.EVFILT.SIGNAL, c.EV.ADD | c.EV.CLEAR, 0)) return kq;
    _ = c.close(kq);
    return error.SystemResources;
}

pub fn drain(kq: c.fd_t) void {
    var events: [1]c.Kevent = undefined;
    const now: c.timespec = .{ .sec = 0, .nsec = 0 };
    _ = c.kevent(kq, &events, 0, &events, 1, &now);
}

pub fn pathOf(fd: c.fd_t, buf: *[std.fs.max_path_bytes]u8) ?[]const u8 {
    if (c.fcntl(fd, c.F.GETPATH, buf) == -1) return null;
    return buf[0 .. std.mem.findScalar(u8, buf, 0) orelse return null];
}

pub const Process = struct { pid: i32, parent: i32 };

/// proc_bsdinfo from <sys/proc_info.h>.
const Info = extern struct {
    flags: u32,
    status: u32,
    xstatus: u32,
    pid: u32,
    ppid: u32,
    ids: [6]u32,
    reserved: u32,
    comm: [16]u8,
    name: [32]u8,
    nfiles: u32,
    pgid: u32,
    pjobc: u32,
    tdev: u32,
    tpgid: u32,
    nice: i32,
    start: [2]u64,

    comptime {
        std.debug.assert(@sizeOf(Info) == 136);
    }

    fn of(pid: i32) ?Info {
        var info: Info = undefined;
        const PROC_PIDTBSDINFO = 3;
        return if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, @sizeOf(Info)) == @sizeOf(Info)) info else null;
    }
};

/// Every process this user may look at, with its parent.
pub fn processes(arena: std.mem.Allocator) !std.ArrayList(Process) {
    const PROC_ALL_PIDS = 1;
    var out: std.ArrayList(Process) = .empty;
    const needed = proc_listpids(PROC_ALL_PIDS, 0, null, 0);
    if (needed <= 0) return out;
    // Room for those that start in between.
    const pids = try arena.alloc(i32, @as(usize, @intCast(needed)) / @sizeOf(i32) + 256);
    const used = proc_listpids(PROC_ALL_PIDS, 0, pids.ptr, @intCast(pids.len * @sizeOf(i32)));
    if (used <= 0) return out;
    for (pids[0..@min(pids.len, @as(usize, @intCast(used)) / @sizeOf(i32))]) |pid| {
        if (pid <= 0) continue;
        const info = Info.of(pid) orelse continue;
        try out.append(arena, .{ .pid = pid, .parent = @bitCast(info.ppid) });
    }
    return out;
}

/// Whether the process's group is its terminal's foreground group.
pub fn foreground(pid: i32) ?bool {
    const info = Info.of(pid) orelse return null;
    return info.pgid == info.tpgid;
}

/// This user's own temporary directory, which nobody else can enter.
pub fn privateTemp(buf: []u8) []const u8 {
    const CS_DARWIN_USER_TEMP_DIR = 65537;
    const len = confstr(CS_DARWIN_USER_TEMP_DIR, buf.ptr, buf.len);
    if (len < 2 or len > buf.len) return "/tmp/";
    return buf[0 .. len - 1]; // ends in a slash
}

/// A copy of `data` in memory that no path leads to. Only the descriptor
/// does, and it survives exec.
pub fn stash(io: std.Io, data: []const u8) !c.fd_t {
    var id: [8]u8 = undefined;
    io.random(&id);
    var buf: [32]u8 = undefined;
    const name = std.fmt.bufPrintSentinel(&buf, "/cinnamon-{s}", .{std.fmt.bytesToHex(id, .lower)}, 0) catch unreachable;
    const RDWR_CREAT_EXCL = 0x2 | 0x200 | 0x800;
    const fd = c.shm_open(name, RDWR_CREAT_EXCL, @as(c_uint, 0o600));
    if (fd == -1) return error.SystemResources;
    errdefer _ = c.close(fd);
    _ = c.shm_unlink(name);
    // It can't be written to like a file, and its size is rounded up to a
    // page, so the length goes in front.
    const total = stash_head + data.len;
    if (c.ftruncate(fd, @intCast(total)) == -1) return error.SystemResources;
    const bytes = try darwin_posix.mmap(null, total, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, fd, 0);
    defer darwin_posix.munmap(bytes);
    std.mem.writeInt(u64, bytes[0..stash_head], data.len, .little);
    @memcpy(bytes[stash_head..], data);
    // shm_open sets CLOEXEC.
    if (c.fcntl(fd, c.F.SETFD, @as(usize, 0)) == -1) return error.SystemResources;
    return fd;
}

const stash_head = 8;

pub fn unstash(arena: std.mem.Allocator, fd: c.fd_t, limit: usize) ![]const u8 {
    var stat: c.Stat = undefined;
    if (c.fstat(fd, &stat) == -1 or stat.size < stash_head) return error.InvalidStash;
    const size: usize = @intCast(stat.size);
    const bytes = try darwin_posix.mmap(null, size, .{ .READ = true }, .{ .TYPE = .SHARED }, fd, 0);
    defer darwin_posix.munmap(bytes);
    const len = std.math.cast(usize, std.mem.readInt(u64, bytes[0..stash_head], .little)) orelse return error.InvalidStash;
    if (len > size - stash_head) return error.InvalidStash;
    if (len >= limit) return error.StreamTooLong;
    return arena.dupe(u8, bytes[stash_head..][0..len]);
}

/// An empty file only this user can read. The caller removes it.
pub fn tempFile(buf: [:0]u8) !c.fd_t {
    const fd = mkstemp(buf);
    if (fd == -1) return error.SystemResources;
    linux.mark(fd, true, false);
    return fd;
}

var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
var exe_len: usize = 0;

/// The path this process was started from, with symlinks resolved. Found
/// once, so a link that moves later doesn't change it.
pub fn ownExe() []const u8 {
    if (exe_len == 0) {
        var raw: [std.fs.max_path_bytes]u8 = undefined;
        var size: u32 = raw.len;
        if (c._NSGetExecutablePath(&raw, &size) != 0) return "cinnamon";
        raw[raw.len - 1] = 0;
        const text: [*:0]const u8 = @ptrCast(&raw);
        if (realpath(text, &exe_buf) == null) {
            const plain = std.mem.span(text);
            @memcpy(exe_buf[0..plain.len], plain);
            exe_len = plain.len;
        } else exe_len = std.mem.findScalar(u8, &exe_buf, 0) orelse return "cinnamon";
    }
    return exe_buf[0..exe_len];
}

extern "c" fn mkfifo(path: [*:0]const u8, mode: c.mode_t) c_int;
extern "c" fn mkfifoat(dir: c_int, path: [*:0]const u8, mode: c.mode_t) c_int;
extern "c" fn mkstemp(template: [*:0]u8) c_int;
extern "c" fn realpath(path: [*:0]const u8, out: *[std.fs.max_path_bytes]u8) ?[*:0]u8;
extern "c" fn confstr(name: c_int, buf: [*]u8, len: usize) usize;
extern "c" fn proc_listpids(kind: u32, info: u32, buf: ?*anyopaque, size: c_int) c_int;
extern "c" fn proc_pidinfo(pid: c_int, flavor: c_int, arg: u64, buf: *anyopaque, size: c_int) c_int;
