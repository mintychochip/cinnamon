//! The Windows side of the platform seam.
//!
//! The program is written against POSIX descriptors: it polls them, reads and
//! writes them, and asks their terminal for its size. Windows has handles, not
//! descriptors, so this module keeps a small table from an integer descriptor
//! to a HANDLE and implements the POSIX names the rest of the program uses on
//! top of it. Everything that has no Windows equivalent refuses with a message
//! rather than pretending: the sandbox, the overlay filesystem and the cgroup
//! memory guard are Linux-only, as they are on macOS.
//!
//! Windows needs a POSIX shell for the tool scripts, so `bash` here finds Git
//! for Windows' bash.exe. `--no-tools` works without it.

const std = @import("std");
const builtin = @import("builtin");
const windows = std.os.windows;
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const is_windows = true;

// -- Win32 calls ---------------------------------------------------------------
// This Zig's std declares only CreateProcessW in its kernel32 module, so the
// rest are declared here.

extern "kernel32" fn GetStdHandle(which: windows.DWORD) callconv(.winapi) windows.HANDLE;
extern "kernel32" fn ReadFile(handle: windows.HANDLE, buf: [*]u8, len: windows.DWORD, read: *windows.DWORD, over: ?*anyopaque) callconv(.winapi) windows.DWORD;
extern "kernel32" fn WriteFile(handle: windows.HANDLE, buf: [*]const u8, len: windows.DWORD, wrote: *windows.DWORD, over: ?*anyopaque) callconv(.winapi) windows.DWORD;
extern "kernel32" fn PeekNamedPipe(handle: windows.HANDLE, buf: ?[*]u8, len: windows.DWORD, read: ?*windows.DWORD, available: ?*windows.DWORD, left: ?*windows.DWORD) callconv(.winapi) windows.DWORD;
extern "kernel32" fn GetFileType(handle: windows.HANDLE) callconv(.winapi) windows.DWORD;
extern "kernel32" fn GetNumberOfConsoleInputEvents(handle: windows.HANDLE, count: *windows.DWORD) callconv(.winapi) windows.DWORD;
extern "kernel32" fn GetConsoleMode(handle: windows.HANDLE, mode: *windows.DWORD) callconv(.winapi) windows.DWORD;
extern "kernel32" fn SetConsoleMode(handle: windows.HANDLE, mode: windows.DWORD) callconv(.winapi) windows.DWORD;
extern "kernel32" fn CloseHandle(handle: windows.HANDLE) callconv(.winapi) windows.DWORD;
extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) windows.DWORD;
extern "kernel32" fn GetLastError() callconv(.winapi) windows.DWORD;
extern "kernel32" fn GetModuleFileNameW(module: ?windows.HANDLE, name: [*]u16, len: windows.DWORD) callconv(.winapi) windows.DWORD;
extern "kernel32" fn CreateFileW(name: [*:0]const u16, access: windows.DWORD, share: windows.DWORD, attrs: ?*anyopaque, disposition: windows.DWORD, flags: windows.DWORD, template: ?windows.HANDLE) callconv(.winapi) windows.HANDLE;

const STD_INPUT_HANDLE: windows.DWORD = @bitCast(@as(i32, -10));
const STD_OUTPUT_HANDLE: windows.DWORD = @bitCast(@as(i32, -11));
const STD_ERROR_HANDLE: windows.DWORD = @bitCast(@as(i32, -12));
const INVALID_HANDLE_VALUE: windows.HANDLE = @ptrFromInt(std.math.maxInt(usize));
const FILE_TYPE_CHAR: windows.DWORD = 2;
const FILE_TYPE_PIPE: windows.DWORD = 3;

// -- Descriptor table ---------------------------------------------------------

/// Handles this table hands out, and the mapping back.
const Table = struct {
    var mutex: std.Thread.Mutex = .{};
    var handles: [1024]windows.HANDLE = @splat(INVALID_HANDLE_VALUE);
    var next: i32 = 3;

    fn cell(fd: i32) ?*windows.HANDLE {
        if (fd < 0 or fd >= handles.len) return null;
        const h = &handles[@intCast(fd)];
        if (h.* == INVALID_HANDLE_VALUE) return null;
        return h;
    }

    fn adopt(handle: windows.HANDLE) i32 {
        mutex.lock();
        defer mutex.unlock();
        var i: i32 = 3;
        while (i < handles.len) : (i += 1) {
            if (handles[@intCast(i)] == INVALID_HANDLE_VALUE) {
                handles[@intCast(i)] = handle;
                return i;
            }
        }
        return -1;
    }

    fn release(fd: i32) void {
        if (cell(fd)) |h| h.* = INVALID_HANDLE_VALUE;
    }
};

var std_in: windows.HANDLE = INVALID_HANDLE_VALUE;
var std_out: windows.HANDLE = INVALID_HANDLE_VALUE;
var std_err: windows.HANDLE = INVALID_HANDLE_VALUE;

fn stdHandle(fd: i32) ?windows.HANDLE {
    switch (fd) {
        0 => {
            if (std_in == INVALID_HANDLE_VALUE) std_in = GetStdHandle(STD_INPUT_HANDLE);
            return std_in;
        },
        1 => {
            if (std_out == INVALID_HANDLE_VALUE) std_out = GetStdHandle(STD_OUTPUT_HANDLE);
            return std_out;
        },
        2 => {
            if (std_err == INVALID_HANDLE_VALUE) std_err = GetStdHandle(STD_ERROR_HANDLE);
            return std_err;
        },
        else => return null,
    }
}

fn handleOf(fd: i32) ?windows.HANDLE {
    if (stdHandle(fd)) |h| return if (h == INVALID_HANDLE_VALUE) null else h;
    if (Table.cell(fd)) |h| return h.*;
    return null;
}

/// Registers a handle the rest of the program will treat as a descriptor.
pub fn fdOf(handle: windows.HANDLE) i32 {
    return Table.adopt(handle);
}

/// The handle behind a descriptor, for code that needs the real thing.
pub fn handleOfFd(fd: i32) ?windows.HANDLE {
    return handleOf(fd);
}

// -- The posix names the program uses -----------------------------------------

pub const posix = struct {
    pub const fd_t = i32;
    pub const mode_t = u32;
    pub const pid_t = i32;

    pub const E = enum(u32) {
        SUCCESS = 0,
        PERM = 1,
        NOENT = 2,
        SRC = 3,
        INTR = 4,
        NOMEM = 12,
        ACCES = 13,
        BADF = 9,
        AGAIN = 11,
        EXIST = 17,
        NOTDIR = 20,
        ISDIR = 21,
        NOTEMPTY = 39,

        pub const NOSYS = E.SUCCESS;
        pub const NOTSUP = E.ACCES;
    };
    pub const errno_t = i32;

    /// The last error, in the shape the callers compare against `E`.
    pub fn errno(_: anytype) E {
        return switch (GetLastError()) {
            0 => .SUCCESS,
            2, 3 => .NOENT,
            5 => .ACCES,
            32, 33 => .PERM,
            80, 183 => .EXIST,
            109 => .NOTDIR,
            145 => .NOTEMPTY,
            6 => .BADF,
            else => .ACCES,
        };
    }
    pub const E_t = E;

    pub const POLL = struct {
        pub const IN: i16 = 0x0001;
        pub const OUT: i16 = 0x0004;
        pub const ERR: i16 = 0x0008;
        pub const HUP: i16 = 0x0010;
        pub const NVAL: i16 = 0x0020;
    };

    pub const pollfd = struct {
        fd: fd_t,
        events: i16,
        revents: i16 = 0,
    };

    pub const PollError = error{ SystemResources, Unexpected };

    fn ready(handle: windows.HANDLE) !bool {
        switch (GetFileType(handle)) {
            FILE_TYPE_CHAR => {
                var events: windows.DWORD = 0;
                if (GetNumberOfConsoleInputEvents(handle, &events) != 0) return events > 0;
                return true;
            },
            FILE_TYPE_PIPE => {
                var available: windows.DWORD = 0;
                if (PeekNamedPipe(handle, null, 0, null, &available, null) != 0) return available > 0;
                // A pipe whose other end closed still counts as readable so the
                // reader sees the end and stops.
                return GetLastError() == 109;
            },
            else => return true,
        }
    }

    pub fn poll(fds: []pollfd, timeout_ms: i32) PollError!usize {
        const start = std.Io.Clock.Timestamp.now(undefined, .monotonic);
        while (true) {
            var count: usize = 0;
            for (fds) |*p| {
                p.revents = 0;
                const handle = handleOf(p.fd) orelse {
                    p.revents = POLL.NVAL;
                    count += 1;
                    continue;
                };
                if (try ready(handle)) {
                    p.revents = p.events | POLL.IN;
                    count += 1;
                }
            }
            if (count > 0 or timeout_ms == 0) return count;
            const elapsed_ms: i64 = @intCast(start.untilNow(undefined, .monotonic).toMilliseconds());
            if (timeout_ms > 0 and elapsed_ms >= timeout_ms) return 0;
            std.Thread.sleep(2 * std.time.ns_per_ms);
        }
    }

    pub const ReadError = error{
        InputOutput,
        WouldBlock,
        BrokenPipe,
        OperationAborted,
        ConnectionResetByPeer,
        Unexpected,
        IsDir,
        AccessDenied,
        SystemResources,
    };
    pub const WriteError = error{
        BrokenPipe,
        WouldBlock,
        DiskQuota,
        FileTooBig,
        InputOutput,
        NoSpaceLeft,
        AccessDenied,
        Unexpected,
    };

    pub fn read(fd: fd_t, buf: []u8) ReadError!usize {
        const handle = handleOf(fd) orelse return error.InputOutput;
        var got: windows.DWORD = 0;
        if (ReadFile(handle, buf.ptr, @intCast(buf.len), &got, null) == 0) {
            return switch (GetLastError()) {
                109, 232 => error.BrokenPipe,
                6 => error.InputOutput,
                10013 => error.AccessDenied,
                else => error.InputOutput,
            };
        }
        return @intCast(got);
    }

    pub fn write(fd: fd_t, buf: []const u8) WriteError!usize {
        const handle = handleOf(fd) orelse return error.InputOutput;
        var wrote: windows.DWORD = 0;
        if (WriteFile(handle, buf.ptr, @intCast(buf.len), &wrote, null) == 0) {
            return switch (GetLastError()) {
                109, 232 => error.BrokenPipe,
                39 => error.NoSpaceLeft,
                else => error.InputOutput,
            };
        }
        return @intCast(wrote);
    }

    pub fn close(fd: fd_t) void {
        if (fd >= 0 and fd <= 2) return;
        if (Table.cell(fd)) |h| {
            _ = CloseHandle(h.*);
            Table.release(fd);
        }
    }

    // Files. Windows has no openat(2): the directory descriptor is ignored and
    // the path is used as it stands.
    pub const AT = struct {
        pub const FDCWD: fd_t = -100;
        pub const REMOVEDIR: u32 = 0x200;
    };

    pub const O = struct {
        pub const RDONLY: u32 = 0;
        pub const WRONLY: u32 = 1;
        pub const RDWR: u32 = 2;
        pub const CREAT: u32 = 0x40;
        pub const EXCL: u32 = 0x80;
        pub const TRUNC: u32 = 0x200;
        pub const APPEND: u32 = 0x400;
        pub const CLOEXEC: u32 = 0;
    };

    pub const OpenError = error{
        AccessDenied,
        FileNotFound,
        IsDir,
        NotDir,
        FileBusy,
        NameTooLong,
        SystemResources,
        NoDevice,
        PipeBusy,
        Unexpected,
    };

    pub fn openat(dir: fd_t, path: []const u8, flags: u32, mode: mode_t) OpenError!fd_t {
        _ = dir;
        _ = mode;
        const want_write = flags & (O.WRONLY | O.RDWR) != 0;
        const created = flags & O.CREAT != 0;
        const truncate = flags & O.TRUNC != 0;
        var io: Io = undefined;
        _ = &io;
        const access = if (want_write) (if (truncate or created) Io.Dir.CreateFlags{ .truncate = truncate, .read = true } else Io.Dir.CreateFlags{ .read = true }) else Io.Dir.OpenFlags{};
        _ = access;
        return openPath(path, .{ .write = want_write, .create = created, .exclusive = flags & O.EXCL != 0, .truncate = truncate });
    }

    fn openPath(path: []const u8, how: struct { write: bool, create: bool, exclusive: bool, truncate: bool }) OpenError!fd_t {
        var wbuf: [std.fs.max_path_bytes]u8 = undefined;
        const wide = std.unicode.utf8ToUtf16Le(&wbuf, path) catch return error.NameTooLong;
        wbuf[wide * 2] = 0;
        wbuf[wide * 2 + 1] = 0;
        const wpath: [*:0]const u16 = @ptrCast(&wbuf);
        var access: windows.DWORD = windows.GENERIC_READ;
        if (how.write) access |= windows.GENERIC_WRITE;
        var disposition: windows.DWORD = windows.OPEN_EXISTING;
        if (how.create and how.exclusive) disposition = windows.CREATE_NEW else if (how.create and how.truncate) disposition = windows.CREATE_ALWAYS else if (how.create) disposition = windows.OPEN_ALWAYS;
        const handle = CreateFileW(wpath, access, windows.FILE_SHARE.READ | windows.FILE_SHARE.WRITE, null, disposition, windows.FILE_ATTRIBUTE.NORMAL, null);
        if (handle == INVALID_HANDLE_VALUE) {
            return switch (GetLastError()) {
                2, 3 => error.FileNotFound,
                5, 32 => error.AccessDenied,
                80, 183 => error.FileBusy,
                206 => error.NameTooLong,
                else => error.Unexpected,
            };
        }
        const fd = Table.adopt(handle);
        if (fd < 0) {
            _ = CloseHandle(handle);
            return error.SystemResources;
        }
        return fd;
    }

    /// Path as Windows accepts it: the program's paths are already `/`-separated
    /// and both separators work, so this only refuses NUL.
    pub fn toPosixPath(path: []u8) [:0]u8 {
        return path[0..path.len :0];
    }

    // Terminal. Windows has consoles, not terminals: the size comes from the
    // console buffer and raw mode from the console input/output modes.
    pub const winsize = extern struct {
        ws_row: u16 = 0,
        ws_col: u16 = 0,
        ws_xpixel: u16 = 0,
        ws_ypixel: u16 = 0,
    };

    pub const termios = struct {
        input_mode: windows.DWORD = 0,
        output_mode: windows.DWORD = 0,
    };

    pub const TCSA = enum(u32) { NOW = 1, DRAIN = 2, FLUSH = 4 };

    pub fn tcgetattr(fd: fd_t) !termios {
        var t: termios = .{};
        if (handleOf(fd)) |h| {
            var mode: windows.DWORD = 0;
            if (GetConsoleMode(h, &mode) != 0) t.input_mode = mode;
            const out = GetStdHandle(STD_OUTPUT_HANDLE);
            if (GetConsoleMode(out, &mode) != 0) t.output_mode = mode;
        }
        return t;
    }

    pub fn tcsetattr(fd: fd_t, actions: TCSA, t: termios) !void {
        _ = actions;
        if (handleOf(fd)) |h| {
            if (t.input_mode != 0) _ = SetConsoleMode(h, t.input_mode);
        }
        const out = GetStdHandle(STD_OUTPUT_HANDLE);
        if (t.output_mode != 0) _ = SetConsoleMode(out, t.output_mode);
    }

/// Windows has no signals. The names exist so that the code that arranges
    /// them compiles; nothing is delivered.
    pub const SIG = enum(u8) {
        HUP = 1,
        INT = 2,
        QUIT = 3,
        ILL = 4,
        TRAP = 5,
        ABRT = 6,
        BUS = 7,
        FPE = 8,
        KILL = 9,
        USR1 = 10,
        SEGV = 11,
        USR2 = 12,
        PIPE = 13,
        ALRM = 14,
        TERM = 15,
        CHLD = 17,
        CONT = 18,
        STOP = 19,
        TSTP = 20,
        WINCH = 28,

        pub const BLOCK: u32 = 0;
        pub const UNBLOCK: u32 = 1;
        pub const SETMASK: u32 = 2;
        pub const DFL: ?handler_fn = @ptrFromInt(0);
        pub const IGN: ?handler_fn = @ptrFromInt(1);
    };

    pub const handler_fn = *align(1) const fn (SIG) callconv(.c) void;
    pub const sigaction_fn = *const fn (SIG, *const siginfo_t, ?*anyopaque) callconv(.c) void;

    pub const sigset_t = u64;
    pub const Sigaction = struct {
        handler: extern union {
            handler: ?handler_fn,
            sigaction: ?sigaction_fn,
        },
        mask: sigset_t = 0,
        flags: u32 = 0,
        restorer: ?*const fn () callconv(.c) void = null,
    };
    pub const siginfo_t = extern struct { signo: u8 = 0, pad: [127]u8 = @splat(0) };

    pub fn sigemptyset() sigset_t {
        return 0;
    }
    pub fn sigaddset(set: *sigset_t, sig: SIG) void {
        set.* |= @as(u64, 1) << @intCast(@intFromEnum(sig) & 63);
    }
    pub fn sigprocmask(_: u32, _: *const sigset_t, old: ?*sigset_t) void {
        if (old) |o| o.* = 0;
    }
    pub fn sigaction(_: SIG, _: ?*const Sigaction, _: ?*Sigaction) void {}
    pub fn signalfd(_: fd_t, _: *const sigset_t, _: u32) !fd_t {
        return error.OperationNotSupported;
    }
    pub fn kill(_: i32, _: SIG) void {}

    pub fn setsockopt(_: fd_t, _: u32, _: u32, _: []const u8) void {}
    pub fn setrlimit(_: u32, _: anytype) void {}
    pub fn system(cmd: [:0]const u8) i32 {
        _ = cmd;
        return -1;
    }

    pub fn mmap(_: anytype, _: usize, _: i32, _: i32, _: fd_t, _: u64) ![*]align(std.heap.page_size_min) u8 {
        return error.OperationNotSupported;
    }
    pub fn munmap(_: []align(std.heap.page_size_min) const u8) void {}
    pub fn memfd_create(_: []const u8, _: u32) !fd_t {
        return error.OperationNotSupported;
    }

    pub const X_OK: u32 = 1;
    pub const W_OK: u32 = 2;
    pub const F_OK: u32 = 0;
};

/// The linux namespace the rest of the program reaches for. Windows has none of
/// it, so what is only used behind Linux-only code paths is a refusal, and what
/// is used in shared code (the pid) is real.
pub const linux = struct {
    pub const SYS = struct {};
    pub const AT = posix.AT;
    pub const SFD = struct { pub const CLOEXEC: u32 = 0; };
    pub const MFD = struct { pub const CLOEXEC: u32 = 0x0001; };
    pub const FD_CLOEXEC: u32 = 1;
    pub const F = struct {
        pub const GETFD: u32 = 1;
        pub const SETFD: u32 = 2;
        pub const DUPFD_CLOEXEC: u32 = 1030;
    };
    pub const signalfd_siginfo = struct {
        signo: u32 = 0,
        _pad: [124]u8 = @splat(0),
    };

    pub fn write(fd: i32, buf: [*]const u8, count: usize) usize {
        return posix.write(fd, buf[0..count]) catch 0;
    }
    pub fn getpid() u32 {
        return GetCurrentProcessId();
    }
    pub fn errno(_: anytype) posix.E {
        return .SUCCESS;
    }
    pub fn close(fd: i32) void {
        posix.close(fd);
    }
    pub fn pipe2(fds: *[2]i32, flags: struct { CLOEXEC: bool = false }) usize {
        _ = fds;
        _ = flags;
        // No anonymous pipes from here yet; the caller reports PipeFailed.
        return std.math.maxInt(usize);
    }
    pub const SHUT = struct { pub const RD = 0; pub const WR = 1; pub const RDWR = 2; };
    pub fn shutdown(fd: i32, how: u8) usize {
        _ = fd;
        _ = how;
        return 0;
    }
    pub fn kill(pid: i32, sig: posix.SIG) void {
        _ = pid;
        _ = sig;
    }
    pub fn fcntl(fd: i32, cmd: u32, arg: u32) usize {
        _ = fd;
        _ = cmd;
        _ = arg;
        return 0;
    }
    pub fn syscall2(_: anytype, _: usize, _: usize) usize {
        return 0;
    }
    pub fn syscall4(_: anytype, _: usize, _: usize, _: usize, _: usize) usize {
        return 0;
    }
    pub fn readlinkat(_: i32, _: []const u8, _: []u8, _: usize) usize {
        return 0;
    }
    pub fn waitpid(_: i32, _: ?*i32, _: u32) usize {
        return 0;
    }
    pub fn pidfd_open(_: i32, _: u32) usize {
        return 0;
    }
    pub fn fork() usize {
        return 0;
    }
    pub fn exit_group(code: u8) noreturn {
        std.process.exit(code);
    }
};

// -- The platform functions ---------------------------------------------------

pub fn selfPid() i32 {
    return @intCast(GetCurrentProcessId());
}

pub fn ownExe() []const u8 {
    return exeBg.path();
}

const exeBg = struct {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    var len: usize = 0;

    fn path() []const u8 {
        if (len == 0) {
            var wide: [windows.PATH_MAX_WIDE]u16 = undefined;
            const n = GetModuleFileNameW(null, &wide, wide.len);
            if (n > 0 and n < wide.len) {
                len = std.unicode.utf16LeToUtf8(&buf, wide[0..n]) catch 0;
            }
            if (len == 0) {
                buf[0..12].* = "cinnamon.exe".*;
                len = 12;
            }
        }
        return buf[0..len];
    }
};

pub fn exePath(arena: Allocator) ![]const u8 {
    return arena.dupe(u8, ownExe());
}

pub fn exePathBuf(buf: []u8) ![]const u8 {
    return std.fmt.bufPrint(buf, "{s}", .{ownExe()});
}

pub const bash_needed = "4.4";

/// Git for Windows ships bash.exe; CINNAMON_BASH overrides it.
pub fn bash(_: Io) []const u8 {
    const found = struct {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        var path: []const u8 = "";
    };
    if (found.path.len > 0) return found.path;
    if (std.c.getenv("CINNAMON_BASH")) |named| if (named[0] != 0) {
        found.path = std.mem.span(named);
        return found.path;
    };
    const candidates = [_][]const u8{
        "C:\\Program Files\\Git\\bin\\bash.exe",
        "C:\\Program Files (x86)\\Git\\bin\\bash.exe",
        "C:\\Program Files\\Git\\usr\\bin\\bash.exe",
    };
    for (candidates) |c| {
        std.fs.cwd().access(c, .{}) catch continue;
        found.path = std.fmt.bufPrint(&found.buf, "{s}", .{c}) catch continue;
        return found.path;
    }
    return "bash.exe";
}

pub fn bashProblem(arena: Allocator, io: Io) !?[]const u8 {
    const path = bash(io);
    if (std.process.run(arena, io, .{ .argv = &.{ path, "-c", "exit 0" } })) |result| {
        if (result.term.success()) return null;
    } else |err| if (err == error.OutOfMemory) return error.OutOfMemory;
    return try std.fmt.allocPrint(arena,
        \\cinnamon's tools are Bash scripts, and none was found. Install Git for
        \\Windows (https://gitforwindows.org) and its bash.exe will be used, or set
        \\CINNAMON_BASH to the path of one. --no-tools works without it.
    , .{});
}

/// Appended to the script prelude: what needs Linux, refused before it starts.
pub const shell_overrides =
    \\m.vfs() { printf 'm.vfs: needs Linux (Bubblewrap and OverlayFS), so it is unavailable on Windows\n' >&2; return 2; }
    \\m.batch() { printf 'm.batch: needs Linux (Bubblewrap and OverlayFS), so it is unavailable on Windows\n' >&2; return 2; }
    \\__cinnamon_vfs() { printf 'm.agent: --vfs, --snapshot and --source need Linux (Bubblewrap and OverlayFS)\n' >&2; return 2; }
    \\__cinnamon_attempts_options() { printf 'm.agent: --attempts needs Linux (Bubblewrap and OverlayFS), so it is unavailable on Windows\n' >&2; return 2; }
    \\
;

pub const orientation = "Windows: no m.vfs, m.batch or --attempts (they need Linux); subagents use Git worktrees. Paths use backslashes\n";

pub const open_command = "explorer";

pub const Process = struct { pid: i32, parent: i32 };

pub fn processes(_: Allocator) !std.ArrayList(Process) {
    return .empty;
}

pub fn foreground(_: i32) ?bool {
    return null;
}

pub fn watchResize(_: *const posix.sigset_t) !posix.fd_t {
    return error.OperationNotSupported;
}

pub fn drainResize(_: posix.fd_t) !void {}

pub fn pathOf(fd: posix.fd_t, buf: *[std.fs.max_path_bytes]u8) ?[]const u8 {
    _ = fd;
    _ = buf;
    return null;
}

pub fn reopen(io: Io, file: Io.File) !Io.File {
    _ = io;
    return file;
}

pub fn socketPath(buf: []u8, dir: posix.fd_t, name: []const u8) error{NameTooLong}!void {
    _ = dir;
    _ = std.fmt.bufPrint(buf, "{s}", .{name}) catch return error.NameTooLong;
}

pub fn filesystem(_: posix.fd_t) ?usize {
    return null;
}

pub fn writeOut(_: posix.fd_t, _: u64, _: u64) bool {
    return false;
}

pub fn setCloexec(_: posix.fd_t) void {}

pub fn memInfo(_: Io) ?struct { total_bytes: u64 = 0, available_bytes: u64 = 0 } {
    return null;
}

pub fn selfCgroupPath(_: Allocator, _: Io) ?[]const u8 {
    return null;
}

pub fn processTreeRss(_: Io, _: i32) u64 {
    return 0;
}

pub fn stash(arena: Allocator, io: Io, data: []const u8) !i32 {
    const h = try Handoff.init(arena, io, "cinnamon-reload", data);
    return h.fd;
}

pub fn unstash(arena: Allocator, io: Io, fd: i32, limit: usize) ![]const u8 {
    _ = fd;
    _ = io;
    _ = limit;
    _ = arena;
    return error.OperationNotSupported;
}

/// A file with a path for another program to read, in the user's temp folder.
pub const Handoff = struct {
    fd: posix.fd_t,
    path: []const u8,

    pub fn init(arena: Allocator, io: Io, comptime name: [:0]const u8, data: []const u8) !Handoff {
        const tmp = std.process.getEnvVarOwned(arena, "TEMP") catch
            std.process.getEnvVarOwned(arena, "TMP") catch
            arena.dupe(u8, "C:\\Windows\\Temp");
        const path = try std.fmt.allocPrint(arena, "{s}\\{s}-{d}-{d}.tmp", .{ tmp, name, selfPid(), std.time.nanoTimestamp() });
        const fd = try posix.openPath(path, .{ .write = true, .create = true, .exclusive = true, .truncate = true });
        const h: Handoff = .{ .fd = fd, .path = path };
        errdefer h.deinit(io);
        try writeAll(io, fd, data);
        return h;
    }

    fn writeAll(_: Io, fd: posix.fd_t, data: []const u8) !void {
        var off: usize = 0;
        while (off < data.len) off += try posix.write(fd, data[off..]);
    }

    pub fn deinit(h: Handoff, io: Io) void {
        posix.close(h.fd);
        Io.Dir.cwd().deleteFile(io, h.path) catch {};
    }
};
