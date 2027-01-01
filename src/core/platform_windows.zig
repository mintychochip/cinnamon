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
extern "kernel32" fn GetEnvironmentVariableW(name: [*:0]const u16, buf: [*]u16, n: windows.DWORD) callconv(.winapi) windows.DWORD;
extern "kernel32" fn GetTempPathW(n: windows.DWORD, buf: [*]u16) callconv(.winapi) windows.DWORD;
extern "kernel32" fn CloseHandle(handle: windows.HANDLE) callconv(.winapi) windows.DWORD;
extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) windows.DWORD;
extern "kernel32" fn GetLastError() callconv(.winapi) windows.DWORD;
extern "kernel32" fn GetModuleFileNameW(module: ?windows.HANDLE, name: [*]u16, len: windows.DWORD) callconv(.winapi) windows.DWORD;
extern "kernel32" fn GetConsoleScreenBufferInfo(handle: windows.HANDLE, info: *ConsoleScreenBufferInfo) callconv(.winapi) windows.DWORD;
extern "kernel32" fn GetFinalPathNameByHandleW(handle: windows.HANDLE, buf: [*]u16, len: windows.DWORD, flags: windows.DWORD) callconv(.winapi) windows.DWORD;
extern "kernel32" fn CreatePipe(read: *windows.HANDLE, write: *windows.HANDLE, attrs: ?*anyopaque, size: windows.DWORD) callconv(.winapi) windows.DWORD;
extern "kernel32" fn CreateFileW(name: [*:0]const u16, access: windows.DWORD, share: windows.DWORD, attrs: ?*anyopaque, disposition: windows.DWORD, flags: windows.DWORD, template: ?windows.HANDLE) callconv(.winapi) windows.HANDLE;
extern "kernel32" fn Sleep(ms: windows.DWORD) callconv(.winapi) void;
extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
extern "kernel32" fn SetFilePointerEx(handle: windows.HANDLE, distance: i64, new_pos: ?*i64, move_method: windows.DWORD) callconv(.winapi) windows.DWORD;
extern "kernel32" fn DuplicateHandle(src_proc: windows.HANDLE, src_handle: windows.HANDLE, dst_proc: windows.HANDLE, dst_handle: *windows.HANDLE, access: windows.DWORD, inherit: windows.DWORD, options: windows.DWORD) callconv(.winapi) windows.DWORD;
extern "kernel32" fn GetCurrentProcess() callconv(.winapi) windows.HANDLE;
extern "kernel32" fn WaitForSingleObject(handle: windows.HANDLE, ms: windows.DWORD) callconv(.winapi) windows.DWORD;

const FILE_BEGIN: windows.DWORD = 0;
const DUPLICATE_SAME_ACCESS: windows.DWORD = 0x00000002;

const STD_INPUT_HANDLE: windows.DWORD = @bitCast(@as(i32, -10));
const STD_OUTPUT_HANDLE: windows.DWORD = @bitCast(@as(i32, -11));
const STD_ERROR_HANDLE: windows.DWORD = @bitCast(@as(i32, -12));
const INVALID_HANDLE_VALUE: windows.HANDLE = @ptrFromInt(std.math.maxInt(usize));
const FILE_TYPE_CHAR: windows.DWORD = 2;
const FILE_TYPE_PIPE: windows.DWORD = 3;

// -- Descriptor table ---------------------------------------------------------

/// Handles this table hands out, and the mapping back.
const Table = struct {
        var handles: [1024]windows.HANDLE = @splat(INVALID_HANDLE_VALUE);
    var next: i32 = 3;

    fn cell(fd: i32) ?*windows.HANDLE {
        if (fd < 0 or fd >= handles.len) return null;
        const h = &handles[@intCast(fd)];
        if (h.* == INVALID_HANDLE_VALUE) return null;
        return h;
    }

    fn adopt(handle: windows.HANDLE) i32 {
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

const Coord = extern struct { X: i16 = 0, Y: i16 = 0 };
const SmallRect = extern struct { Left: i16 = 0, Top: i16 = 0, Right: i16 = 0, Bottom: i16 = 0 };
const ConsoleScreenBufferInfo = extern struct {
    dwSize: Coord = .{},
    dwCursorPosition: Coord = .{},
    wAttributes: u16 = 0,
    srWindow: SmallRect = .{},
    dwMaximumWindowSize: Coord = .{},
};

const GENERIC_READ: u32 = 0x80000000;
const GENERIC_WRITE: u32 = 0x40000000;
const CREATE_NEW: u32 = 1;
const CREATE_ALWAYS: u32 = 2;
const OPEN_EXISTING: u32 = 3;
const OPEN_ALWAYS: u32 = 4;
const FILE_ATTRIBUTE_NORMAL: u32 = 0x80;
const FILE_FLAG_BACKUP_SEMANTICS: u32 = 0x02000000;
const FILE_SHARE_READ: u32 = 1;
const FILE_SHARE_WRITE: u32 = 2;

pub const posix = struct {
    pub const fd_t = i32;
    pub const mode_t = u32;
    pub const pid_t = i32;

    pub const E = enum(u32) {
        SUCCESS = 0,
        PERM = 1,
        NOENT = 2,
        SRCH = 3,
        INTR = 4,
        NOMEM = 12,
        ACCES = 13,
        BADF = 9,
        AGAIN = 11,
        EXIST = 17,
        NOTDIR = 20,
        ISDIR = 21,
        NOTEMPTY = 39,
        MSGSIZE = 90,
        NOSPC = 28,
        DQUOT = 122,
        BUSY = 16,
        TXTBSY = 26,
        INVAL = 22,
        NOSYS = 38,
        OPNOTSUPP = 95,
        ROFS = 30,
        LOOP = 40,
        SPIPE = 32,
        CONNREFUSED = 111,
        NOBUFS = 105,
        TIMEDOUT = 110,

        pub const NOTSUP = E.OPNOTSUPP;
    };
    pub const errno_t = i32;

    /// Decode a syscall return value the same way `linux.errno` does:
    /// negative signed returns and `maxInt` unsigned returns signal failure.
    pub fn errno(rc: anytype) E {
        return switch (@typeInfo(@TypeOf(rc))) {
            .int => |info| if (info.signedness == .signed)
                (if (rc < 0) .NOSYS else .SUCCESS)
            else
                (if (rc == std.math.maxInt(@TypeOf(rc))) .NOSYS else .SUCCESS),
            else => .SUCCESS,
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

    const ReadyState = enum { none, ready, hup };

    fn ready(handle: windows.HANDLE) ReadyState {
        switch (GetFileType(handle)) {
            FILE_TYPE_CHAR => {
                var events: windows.DWORD = 0;
                if (GetNumberOfConsoleInputEvents(handle, &events) != 0) return if (events > 0) .ready else .none;
                return .ready;
            },
            FILE_TYPE_PIPE => {
                var available: windows.DWORD = 0;
                if (PeekNamedPipe(handle, null, 0, null, &available, null) != 0) return if (available > 0) .ready else .none;
                // A pipe whose other end closed still counts as readable so the
                // reader sees the end and stops.
                return if (GetLastError() == 109) .hup else .none;
            },
            else => return .ready,
        }
    }

    pub fn poll(fds: []pollfd, timeout_ms: i32) PollError!usize {
        var waited_ms: i32 = 0;
        while (true) {
            var count: usize = 0;
            for (fds) |*p| {
                p.revents = 0;
                if (p.fd < 0) continue;
                const handle = handleOf(p.fd) orelse {
                    p.revents = POLL.NVAL;
                    count += 1;
                    continue;
                };
                if ((p.events & POLL.OUT) != 0) p.revents |= POLL.OUT;
                if ((p.events & POLL.IN) != 0) switch (ready(handle)) {
                    .ready => p.revents |= POLL.IN,
                    .hup => p.revents |= POLL.IN | POLL.HUP,
                    .none => {},
                };
                if (p.revents != 0) count += 1;
            }
            if (count > 0 or timeout_ms == 0) return count;
            if (timeout_ms > 0 and waited_ms >= timeout_ms) return 0;
            const step: windows.DWORD = if (timeout_ms > 0) @intCast(@min(2, timeout_ms - waited_ms)) else 2;
            Sleep(step);
            waited_ms += @intCast(step);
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
        const n = fd;
        if (n >= 0 and n <= 2) return;
        if (Table.cell(n)) |h| {
            _ = CloseHandle(h.*);
            Table.release(n);
        }
    }

    /// A descriptor or a handle: callers pass whichever they hold.
    pub fn toFd(fd: anytype) fd_t {
        return switch (@typeInfo(@TypeOf(fd))) {
            .int, .comptime_int => @intCast(fd),
            .optional => if (fd) |h| Table.adopt(h) else -1,
            else => Table.adopt(fd),
        };
    }

    // Files. Windows has no openat(2): the directory descriptor is ignored and
    // the path is used as it stands.
    pub const AT = struct {
        pub const FDCWD: fd_t = -100;
        pub const REMOVEDIR: u32 = 0x200;
        pub const SYMLINK_NOFOLLOW: u32 = 0x100;
        pub const EMPTY_PATH: u32 = 0x1000;
    };

    pub const O = packed struct(u32) {
        ACCMODE: enum(u2) { RDONLY = 0, WRONLY = 1, RDWR = 2 } = .RDONLY,
        CREAT: bool = false,
        EXCL: bool = false,
        NOCTTY: bool = false,
        TRUNC: bool = false,
        APPEND: bool = false,
        NONBLOCK: bool = false,
        DSYNC: bool = false,
        ASYNC: bool = false,
        DIRECT: bool = false,
        LARGEFILE: bool = false,
        DIRECTORY: bool = false,
        NOFOLLOW: bool = false,
        NOATIME: bool = false,
        CLOEXEC: bool = false,
        SYNC: bool = false,
        PATH: bool = false,
        TMPFILE: bool = false,
        _pad: u13 = 0,
    };

    pub const OpenError = error{
        AccessDenied,
        PermissionDenied,
        SymLinkLoop,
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

    /// The NUL-terminated spelling, for callers holding a C string.
    pub fn openatZ(dir: fd_t, path: [*:0]const u8, flags: O, mode: mode_t) OpenError!fd_t {
        return openat(dir, std.mem.span(path), flags, mode);
    }

    pub fn openat(dir: fd_t, path: []const u8, flags: O, mode: mode_t) OpenError!fd_t {
        _ = dir;
        _ = mode;
        return openPath(path, .{
            .write = flags.ACCMODE != .RDONLY,
            .create = flags.CREAT,
            .exclusive = flags.EXCL,
            .truncate = flags.TRUNC,
            // `O.PATH` and `O.DIRECTORY` ask for the name itself: a directory
            // handle needs the backup-semantics flag on Windows.
            .directory = flags.DIRECTORY or flags.PATH,
        });
    }

    fn openPath(path: []const u8, how: struct { write: bool, create: bool, exclusive: bool, truncate: bool, directory: bool = false }) OpenError!fd_t {
        var wbuf: [std.fs.max_path_bytes]u16 = undefined;
        const wide = std.unicode.utf8ToUtf16Le(&wbuf, path) catch return error.NameTooLong;
        wbuf[wide] = 0;
        const wpath: [*:0]const u16 = @ptrCast(&wbuf);
        var access: windows.DWORD = GENERIC_READ;
        if (how.write) access |= GENERIC_WRITE;
        var disposition: windows.DWORD = OPEN_EXISTING;
        if (how.create and how.exclusive) disposition = CREATE_NEW else if (how.create and how.truncate) disposition = CREATE_ALWAYS else if (how.create) disposition = OPEN_ALWAYS;
        var attributes: windows.DWORD = FILE_ATTRIBUTE_NORMAL;
        if (how.directory) attributes |= FILE_FLAG_BACKUP_SEMANTICS;
        const handle = CreateFileW(wpath, access, FILE_SHARE_READ | FILE_SHARE_WRITE, null, disposition, attributes, null);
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
        row: u16 = 0,
        col: u16 = 0,
        xpixel: u16 = 0,
        ypixel: u16 = 0,
    };

    pub const LFlag = packed struct(u32) {
        ISIG: bool = true,
        ICANON: bool = true,
        XCASE: bool = false,
        ECHO: bool = true,
        ECHOE: bool = true,
        ECHOK: bool = true,
        ECHONL: bool = false,
        NOFLSH: bool = false,
        TOSTOP: bool = false,
        ECHOCTL: bool = true,
        ECHOPRT: bool = false,
        ECHOKE: bool = true,
        FLUSHO: bool = false,
        PENDIN: bool = false,
        IEXTEN: bool = true,
        _pad: u17 = 0,
    };

    pub const IFlag = packed struct(u32) {
        IGNBRK: bool = false,
        BRKINT: bool = false,
        IGNPAR: bool = false,
        PARMRK: bool = false,
        INPCK: bool = false,
        ISTRIP: bool = false,
        INLCR: bool = false,
        IGNCR: bool = false,
        ICRNL: bool = true,
        IUCLC: bool = false,
        IXON: bool = true,
        IXANY: bool = false,
        IXOFF: bool = false,
        IMAXBEL: bool = true,
        IUTF8: bool = true,
        _pad: u17 = 0,
    };

    pub const OFlag = packed struct(u32) {
        OPOST: bool = true,
        OLCUC: bool = false,
        ONLCR: bool = true,
        OCRNL: bool = false,
        ONOCR: bool = false,
        ONLRET: bool = false,
        _pad: u26 = 0,
    };

    pub const termios = struct {
        iflag: IFlag = .{},
        oflag: OFlag = .{},
        cflag: u32 = 0,
        lflag: LFlag = .{},
        line: u8 = 0,
        cc: [32]u8 = @splat(0),
        input_mode: windows.DWORD = 0,
        output_mode: windows.DWORD = 0,
    };

    pub const TCSA = enum(u32) { NOW = 1, DRAIN = 2, FLUSH = 4 };

    /// The control characters, by index into `termios.cc`.
    pub const V = enum(u8) { INTR = 0, QUIT = 1, ERASE = 2, KILL = 3, EOF = 4, TIME = 5, MIN = 6, SUSP = 10 };

    /// The window's size, from the console buffer the handle names.
    pub fn consoleSize(handle: windows.HANDLE) ?winsize {
        var info: ConsoleScreenBufferInfo = .{};
        if (GetConsoleScreenBufferInfo(handle, &info) == 0) return null;
        const cols: i32 = @as(i32, info.srWindow.Right) - info.srWindow.Left + 1;
        const rows: i32 = @as(i32, info.srWindow.Bottom) - info.srWindow.Top + 1;
        if (cols <= 0 or rows <= 0) return null;
        return .{ .row = @intCast(rows), .col = @intCast(cols) };
    }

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
        ZERO = 0,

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
    pub const siginfo_t = extern struct { signo: i32 = 0, errno: i32 = 0, code: i32 = 0, pad: [116]u8 = @splat(0) };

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
    pub fn kill(pid: anytype, sig: SIG) error{OperationNotSupported}!void {
        _ = pid;
        _ = sig;
        return error.OperationNotSupported;
    }

    pub fn setsockopt(_: fd_t, _: u32, _: u32, _: []const u8) void {}
    pub fn setrlimit(_: anytype, _: anytype) error{OperationNotSupported}!void {
        return error.OperationNotSupported;
    }
    pub const system = struct {
        pub fn fcntl(fd: fd_t, cmd: u32, arg: usize) usize {
            _ = fd;
            _ = cmd;
            _ = arg;
            return 0;
        }
    };

    pub fn mmap(_: anytype, _: usize, _: i32, _: i32, _: fd_t, _: u64) ![*]align(std.heap.page_size_min) u8 {
        return error.OperationNotSupported;
    }
    pub fn munmap(_: []align(std.heap.page_size_min) const u8) void {}
    pub fn memfd_create(_: []const u8, _: u32) !fd_t {
        return error.OperationNotSupported;
    }

    pub const F = struct { pub const GETFD: u32 = 1; pub const SETFD: u32 = 2; };

    pub const X_OK: u32 = 1;
    pub const W_OK: u32 = 2;
    pub const F_OK: u32 = 0;
};

/// The linux namespace the rest of the program reaches for. Windows has none of
/// it, so what is only used behind Linux-only code paths is a refusal, and what
/// is used in shared code (the pid) is real.
pub const linux = struct {
    // -- What Linux-only code paths ask of the kernel -------------------------
    // These exist so the modules that reach for them compile. Everything fails
    // closed: an error or a failed call, never a cheerful lie. The features they
    // serve (unix-socket inboxes, overlay layers, the sandbox, pty interrupts)
    // are refused at the platform seam, so nothing calls them on Windows.

    pub const fd_t = i32;
    pub const pid_t = i32;
    pub const socklen_t = u32;
    pub const NAME_MAX: usize = 255;
    pub const E = posix.E;
    pub const SIG = posix.SIG;

    pub const AF = struct { pub const UNIX: u16 = 1; };
    pub const SOCK = struct {
        pub const STREAM: u32 = 1;
        pub const DGRAM: u32 = 2;
        pub const CLOEXEC: u32 = 0x80000;
        pub const NONBLOCK: u32 = 0x800;
    };
    pub const MSG = struct { pub const DONTWAIT: u32 = 0x40; pub const NOSIGNAL: u32 = 0x4000; };
    pub const SOL = struct { pub const SOCKET: u32 = 1; };
    pub const SO = struct { pub const PEERCRED: u32 = 17; pub const SNDBUF: u32 = 7; pub const SNDTIMEO: u32 = 21; };
    pub const SEEK = struct { pub const SET: u32 = 0; pub const CUR: u32 = 1; pub const END: u32 = 2; };
    pub const CLOCK = enum(i32) { REALTIME = 0, MONOTONIC = 1, REALTIME_COARSE = 5, BOOTTIME = 7 };
    pub const clockid_t = CLOCK;
    pub const ITIMER = enum(u32) { REAL = 0, VIRTUAL = 1, PROF = 2 };
    pub const SA = struct {
        pub const ONSTACK: u64 = 0x08000000;
        pub const RESTART: u64 = 0x10000000;
        pub const SIGINFO: u64 = 4;
    };
    pub const PR = enum(u32) {
        SET_PDEATHSIG = 1,
        SET_CHILD_SUBREAPER = 36,
        SET_NO_NEW_PRIVS = 38,
    };

    pub const timespec = extern struct { sec: i64 = 0, nsec: i64 = 0 };
    pub const timeval = extern struct { sec: i64 = 0, usec: i64 = 0 };
    pub const itimerspec = extern struct { it_interval: timespec = .{}, it_value: timespec = .{} };
    pub const statx_timestamp = extern struct {
        /// Number of seconds before or after `1970-01-01T00:00:00Z`.
        sec: i64,
        /// Number of nanoseconds (0..999,999,999) after `sec`.
        nsec: u32,
        // Reserved for future increases in resolution.
        __pad1: u32,
    };
    pub const Statx = extern struct {
        /// Mask of bits indicating filled fields. Updated with what information
        /// the kernel returned. Callers must check this field since support varies
        /// by kernel version and filesystem.
        mask: STATX,
        /// Block size for filesystem I/O.
        blksize: u32,
        /// Extra file attribute indicators.
        attributes: STATX_ATTR,
        /// Number of hard links.
        nlink: u32,
        /// User ID of owner.
        uid: u32,
        /// Group ID of owner.
        gid: u32,
        /// File type and mode.
        mode: u16,
        __spare0: u16,
        /// Inode number.
        ino: u64,
        /// Total size in bytes.
        size: u64,
        /// Number of 512B blocks allocated.
        blocks: u64,
        /// Mask to show what's supported in `attributes`.
        attributes_mask: STATX_ATTR,
        /// Last access file timestamp.
        atime: statx_timestamp,
        /// Creation file timestamp.
        btime: statx_timestamp,
        /// Last status change file timestamp.
        ctime: statx_timestamp,
        /// Last modification file timestamp.
        mtime: statx_timestamp,
        /// Major ID, if this file represents a device.
        rdev_major: u32,
        /// Minor ID, if this file represents a device.
        rdev_minor: u32,
        /// Major ID of the device containing the filesystem where this file resides.
        dev_major: u32,
        /// Minor ID of the device containing the filesystem where this file resides.
        dev_minor: u32,
        /// Mount ID
        mnt_id: u64,
        /// Memory buffer alignment for direct I/O.
        dio_mem_align: u32,
        /// File offset alignment for direct I/O.
        dio_offset_align: u32,
        /// Subvolume identifier.
        subvol: u64,
        /// Min atomic write unit in bytes.
        atomic_write_unit_min: u32,
        /// Max atomic write unit in bytes.
        atomic_write_unit_max: u32,
        /// Max atomic write segment count.
        atomic_write_segments_max: u32,
        /// File offset alignment for direct I/O reads.
        dio_read_offset_align: u32,
        /// Optimised max atomic write unit in bytes.
        atomic_write_unit_max_opt: u32,
        __spare2: [1]u32,
        __spare3: [8]u64,
    };
    pub const STATX_ATTR = packed struct(u64) {
        __pad1: u3 = 0,
        /// [I] File is compressed by the fs.
        COMPRESSED: bool = false,
        __pad2: u1 = 0,
        /// [I] File is marked immutable.
        IMMUTABLE: bool = false,
        /// [I] File is append-only.
        APPEND: bool = false,
        /// [I] File is not to be dumped.
        NODUMP: bool = false,
        /// [I] File requires a key to decrypt in the filesystem.
        ENCRYPTED: bool = false,
        /// File names a directory that triggers an automount.
        AUTOMOUNT: bool = false,
        /// File names the root of a mount.
        MOUNT_ROOT: bool = false,
        /// [I] File is protected by the `dm-verity` device.
        VERITY: bool = false,
        /// File is currently in the CPU direct access state.
        /// Does not correspond to the per-inode DAX flag that some filesystems support.
        DAX: bool = false,
        /// File supports atomic write operations.
        WRITE_ATOMIC: bool = false,
        __pad3: u50 = 0,
    };

    pub const STATX = packed struct(u32) {
        TYPE: bool = false,
        MODE: bool = false,
        NLINK: bool = false,
        UID: bool = false,
        GID: bool = false,
        ATIME: bool = false,
        MTIME: bool = false,
        CTIME: bool = false,
        INO: bool = false,
        SIZE: bool = false,
        BLOCKS: bool = false,
        BTIME: bool = false,
        MNT_ID: bool = false,
        DIOALIGN: bool = false,
        MNT_ID_UNIQUE: bool = false,
        SUBVOL: bool = false,
        WRITE_ATOMIC: bool = false,
        DIO_READ_ALIGN: bool = false,
        __pad: u13 = 0,
        __RESERVED: bool = false,

        pub const BASIC_STATS: STATX = @bitCast(@as(u32, 0x7ff));
    };
    pub const S = struct {
        pub const IFMT: u32 = 0o170000;
        pub const IFDIR: u32 = 0o040000;
        pub const IFREG: u32 = 0o100000;
        pub const IFLNK: u32 = 0o120000;
        pub const IFIFO: u32 = 0o010000;
        pub const IFCHR: u32 = 0o020000;
        pub const IFBLK: u32 = 0o060000;
        pub fn ISDIR(mode: anytype) bool {
            return (@as(u32, @intCast(mode)) & IFMT) == IFDIR;
        }
    };
    pub const T = struct {
        pub const IOCGWINSZ: usize = 0x5413;
        pub const IOCSPTLCK: usize = 0x40045431;
        pub const IOCGPTPEER: usize = 0x5441;
    };
    pub const W = struct {
        pub const NOHANG: u32 = 1;
        pub fn IFEXITED(status: i32) bool {
            _ = status;
            return false;
        }
        pub fn EXITSTATUS(status: i32) u8 {
            _ = status;
            return 0;
        }
    };
    pub const Flock = extern struct {
        type: i16 = 0,
        whence: i16 = 0,
        start: i64 = 0,
        len: i64 = 0,
        pid: i32 = 0,
        _unused: void = {},
    };
    /// The flags as the callers write them: an initialised struct literal.
    pub const O = packed struct(u32) {
        ACCMODE: enum(u2) { RDONLY = 0, WRONLY = 1, RDWR = 2 } = .RDONLY,
        CREAT: bool = false,
        EXCL: bool = false,
        NOCTTY: bool = false,
        TRUNC: bool = false,
        APPEND: bool = false,
        NONBLOCK: bool = false,
        DSYNC: bool = false,
        ASYNC: bool = false,
        DIRECT: bool = false,
        LARGEFILE: bool = false,
        DIRECTORY: bool = false,
        NOFOLLOW: bool = false,
        NOATIME: bool = false,
        CLOEXEC: bool = false,
        SYNC: bool = false,
        PATH: bool = false,
        TMPFILE: bool = false,
        _pad: u13 = 0,
    };
    pub const sockaddr = struct {
        pub const un = extern struct {
            family: u16 = 1,
            path: [108]u8 = @splat(0),
        };
    };

    pub fn prctl(_: u32, _: usize, _: usize, _: usize, _: usize) usize {
        return std.math.maxInt(usize);
    }
    pub fn socket(_: u32, _: u32, _: u32) i32 {
        return -1;
    }
    pub fn socketpair(_: u32, _: u32, _: u32, _: *[2]i32) i32 {
        return -1;
    }
    pub fn bind(_: i32, _: *const anyopaque, _: u32) usize {
        return std.math.maxInt(usize);
    }
    pub fn connect(_: i32, _: *const anyopaque, _: u32) usize {
        return std.math.maxInt(usize);
    }
    pub fn listen(_: i32, _: u32) usize {
        return std.math.maxInt(usize);
    }
    pub fn accept4(_: i32, _: ?*anyopaque, _: ?*u32, _: u32) i32 {
        return -1;
    }
    pub fn recvfrom(_: i32, _: [*]u8, _: usize, _: u32, _: ?*anyopaque, _: ?*u32) usize {
        return std.math.maxInt(usize);
    }
    pub fn sendto(_: i32, _: [*]const u8, _: usize, _: u32, _: ?*const anyopaque, _: u32) usize {
        return std.math.maxInt(usize);
    }
    pub fn getsockopt(_: i32, _: u32, _: u32, _: [*]u8, _: *u32) usize {
        return std.math.maxInt(usize);
    }
    pub fn setsockopt(_: i32, _: u32, _: u32, _: *const anyopaque, _: u32) usize {
        return std.math.maxInt(usize);
    }
    pub fn statx(_: i32, _: [*:0]const u8, _: u32, _: STATX, _: *Statx) usize {
        return std.math.maxInt(usize);
    }
    pub fn unlinkat(_: i32, _: [*:0]const u8, _: u32) usize {
        return std.math.maxInt(usize);
    }
    pub const RENAME = packed struct(u32) { NOREPLACE: bool = false, EXCHANGE: bool = false, WHITEOUT: bool = false, _pad: u29 = 0 };

    pub fn renameat2(_: i32, _: [*:0]const u8, _: i32, _: [*:0]const u8, _: RENAME) usize {
        return std.math.maxInt(usize);
    }
    pub fn mkdirat(_: i32, _: [*:0]const u8, _: u32) usize {
        return std.math.maxInt(usize);
    }
    pub fn mknodat(_: i32, _: [*:0]const u8, _: u32, _: u64) usize {
        return std.math.maxInt(usize);
    }
    pub fn symlinkat(_: [*:0]const u8, _: i32, _: [*:0]const u8) usize {
        return std.math.maxInt(usize);
    }
    pub fn linkat(_: i32, _: [*:0]const u8, _: i32, _: [*:0]const u8, _: u32) usize {
        return std.math.maxInt(usize);
    }
    pub fn faccessat(_: i32, _: [*:0]const u8, _: u32, _: u32) usize {
        return std.math.maxInt(usize);
    }
    pub fn fchmodat(_: i32, _: [*:0]const u8, _: u32) usize {
        return std.math.maxInt(usize);
    }
    pub fn utimensat(_: i32, _: [*:0]const u8, _: *const [2]timespec, _: u32) usize {
        return std.math.maxInt(usize);
    }
    pub fn dup2(_: i32, _: i32) usize {
        return std.math.maxInt(usize);
    }
    pub fn dup3(_: i32, _: i32, _: u32) usize {
        return std.math.maxInt(usize);
    }
    pub fn socketShutdown(_: i32, _: u32) usize {
        return std.math.maxInt(usize);
    }
    pub fn ioctl(fd: fd_t, request: usize, arg: usize) usize {
        if (request == T.IOCGWINSZ) {
            const handle = handleOf(fd) orelse return std.math.maxInt(usize);
            const ws: *posix.winsize = @ptrFromInt(arg);
            ws.* = posix.consoleSize(handle) orelse return std.math.maxInt(usize);
            return 0;
        }
        return std.math.maxInt(usize);
    }
    pub fn clock_gettime(_: CLOCK, ts: *timespec) usize {
        const ms = GetTickCount64();
        ts.* = .{ .sec = @intCast(ms / 1000), .nsec = @intCast((ms % 1000) * 1_000_000) };
        return 0;
    }
    pub fn setitimer(_: u32, _: *const itimerspec, _: ?*itimerspec) usize {
        return std.math.maxInt(usize);
    }
    pub fn setsid() usize {
        return 0;
    }
    pub fn getppid() i32 {
        return 0;
    }
    pub fn gettid() u32 {
        return 0;
    }
    pub fn getuid() u32 {
        return 0;
    }
    pub fn geteuid() u32 {
        return 0;
    }
    pub fn tkill(_: anytype, _: anytype) usize {
        return std.math.maxInt(usize);
    }
    pub fn lseek(_: fd_t, _: i64, _: u32) isize {
        return -1;
    }
    pub fn fsync(_: fd_t) usize {
        return std.math.maxInt(usize);
    }
    pub fn futimens(_: fd_t, _: *const [2]timespec) usize {
        return std.math.maxInt(usize);
    }
    pub fn execve(_: [*:0]const u8, _: [*:null]const ?[*:0]const u8, _: [*:null]const ?[*:0]const u8) usize {
        return std.math.maxInt(usize);
    }
    pub fn chdir(_: [*:0]const u8) usize {
        return std.math.maxInt(usize);
    }
    pub fn mkdir(_: [*:0]const u8, _: u32) usize {
        return std.math.maxInt(usize);
    }
    pub fn rmdir(_: [*:0]const u8) usize {
        return std.math.maxInt(usize);
    }
    pub fn chmod(_: [*:0]const u8, _: u32) usize {
        return std.math.maxInt(usize);
    }
    pub fn fchmod(_: i32, _: u32) usize {
        return std.math.maxInt(usize);
    }
    pub fn mknod(_: [*:0]const u8, _: u32, _: u32) usize {
        return std.math.maxInt(usize);
    }
    pub fn open(_: [*:0]const u8, _: O, _: u32) usize {
        return std.math.maxInt(usize);
    }
    pub fn openat2(_: i32, _: [*:0]const u8, _: *const anyopaque, _: usize) usize {
        return std.math.maxInt(usize);
    }
    pub fn unlink(_: [*:0]const u8) usize {
        return std.math.maxInt(usize);
    }
    pub fn close_range(_: i32, _: i32, _: anytype) usize {
        return std.math.maxInt(usize);
    }
    pub fn exit(code: i32) noreturn {
        std.process.exit(@intCast(@as(u32, @bitCast(code)) & 0xff));
    }
    pub fn read(fd: anytype, buf: [*]u8, count: usize) usize {
        return posix.read(fd, buf[0..count]) catch std.math.maxInt(usize);
    }
    pub const mark: u8 = 0;
    pub const STATX_MASK: u32 = 0;
    pub fn syscall3(_: anytype, _: anytype, _: anytype, _: anytype) usize {
        return std.math.maxInt(usize);
    }
    fn syscallN(_: anytype, _: anytype, _: anytype, _: anytype, _: anytype) usize {
        return std.math.maxInt(usize);
    }

    pub const SYS = struct {};
    pub const AT = posix.AT;
    pub const SFD = struct { pub const CLOEXEC: u32 = 0; };
    pub fn pipe(fds: *[2]fd_t) usize {
        var r: windows.HANDLE = undefined;
        var w: windows.HANDLE = undefined;
        if (CreatePipe(&r, &w, null, 0) == 0) return std.math.maxInt(usize);
        const rfd = Table.adopt(r);
        if (rfd < 0) {
            _ = CloseHandle(r);
            _ = CloseHandle(w);
            return std.math.maxInt(usize);
        }
        const wfd = Table.adopt(w);
        if (wfd < 0) {
            _ = CloseHandle(w);
            posix.close(rfd);
            return std.math.maxInt(usize);
        }
        fds.* = .{ rfd, wfd };
        return 0;
    }
    pub const MFD = struct { pub const CLOEXEC: u32 = 0x0001; };
    pub const FD_CLOEXEC: u32 = 1;
    pub const F = struct {
        pub const RDLCK: u32 = 0;
        pub const WRLCK: u32 = 1;
        pub const UNLCK: u32 = 2;
        pub const SETLK: u32 = 6;
        pub const GETFL: u32 = 3;
        pub const SETFL: u32 = 4;
        pub const OFD_SETLK: u32 = 37;
        pub const OFD_SETLKW: u32 = 38;
        pub const GETFD: u32 = 1;
        pub const SETFD: u32 = 2;
        pub const DUPFD_CLOEXEC: u32 = 1030;
    };
    pub const signalfd_siginfo = struct {
        signo: u32 = 0,
        _pad: [124]u8 = @splat(0),
    };

    pub fn write(fd: anytype, buf: [*]const u8, count: usize) usize {
        return posix.write(fd, buf[0..count]) catch 0;
    }
    pub fn getpid() i32 {
        return @intCast(GetCurrentProcessId());
    }
    /// Negative signed returns and `maxInt` unsigned returns signal failure.
    pub fn errno(rc: anytype) posix.E {
        return switch (@typeInfo(@TypeOf(rc))) {
            .int => |info| if (info.signedness == .signed)
                (if (rc < 0) .NOSYS else .SUCCESS)
            else
                (if (rc == std.math.maxInt(@TypeOf(rc))) .NOSYS else .SUCCESS),
            else => .SUCCESS,
        };
    }
    pub fn close(fd: fd_t) void {
        posix.close(fd);
    }
    pub fn pipe2(fds: *[2]i32, flags: struct { CLOEXEC: bool = false }) usize {
        _ = flags;
        return pipe(fds);
    }
    pub const SHUT = struct { pub const RD = 0; pub const WR = 1; pub const RDWR = 2; };
    pub fn shutdown(fd: fd_t, how: u8) usize {
        _ = fd;
        _ = how;
        return 0;
    }
    pub fn kill(pid: anytype, sig: SIG) usize {
        _ = pid;
        _ = sig;
        return 0;
    }

    pub fn fcntl(fd: fd_t, cmd: u32, arg: usize) usize {
        _ = fd;
        _ = cmd;
        _ = arg;
        return 0;
    }
    pub fn syscall2(_: anytype, _: anytype, _: anytype) usize {
        return std.math.maxInt(usize);
    }
    pub fn syscall4(_: anytype, _: usize, _: usize, _: usize, _: usize) usize {
        return 0;
    }
    pub fn readlinkat(_: i32, _: [*:0]const u8, _: []u8, _: usize) usize {
        return 0;
    }
    pub fn waitpid(_: i32, _: ?*i32, _: u32) usize {
        return std.math.maxInt(usize);
    }
    pub fn pidfd_open(_: i32, _: u32) usize {
        return std.math.maxInt(usize);
    }
    pub fn fork() usize {
        return std.math.maxInt(usize);
    }
    pub fn exit_group(code: u8) noreturn {
        std.process.exit(code);
    }
};

// -- The platform functions ---------------------------------------------------


pub fn processExited(handle: windows.HANDLE) bool {
    return WaitForSingleObject(handle, 0) == 0;
}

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
                buf[0..10].* = "sairen.exe".*;
                len = 10;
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

/// One environment variable, as UTF-8 into `buf`. Null when it isn't set.
fn envVar(buf: []u8, comptime name: []const u8) ?[]const u8 {
    var wide_name: [128]u16 = undefined;
    const name_len = std.unicode.utf8ToUtf16Le(&wide_name, name) catch return null;
    wide_name[name_len] = 0;
    var wide_value: [1024]u16 = undefined;
    const n = GetEnvironmentVariableW(@ptrCast(&wide_name), &wide_value, wide_value.len);
    if (n == 0 or n > wide_value.len) return null;
    const len = std.unicode.utf16LeToUtf8(buf, wide_value[0..n]) catch return null;
    return buf[0..len];
}

/// Git for Windows ships bash.exe; SAIREN_BASH overrides it.
pub fn bash(io: Io) []const u8 {
    const found = struct {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        var path: []const u8 = "";
    };
    if (found.path.len > 0) return found.path;
    if (envVar(&found.buf, "SAIREN_BASH")) |named| if (named.len > 0) {
        found.path = named;
        return found.path;
    };
    const candidates = [_][]const u8{
        "C:\\Program Files\\Git\\bin\\bash.exe",
        "C:\\Program Files (x86)\\Git\\bin\\bash.exe",
        "C:\\Program Files\\Git\\usr\\bin\\bash.exe",
    };
    for (candidates) |c| {
        std.Io.Dir.cwd().access(io, c, .{}) catch continue;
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
        \\sairen's tools are Bash scripts, and none was found. Install Git for
        \\Windows (https://gitforwindows.org) and its bash.exe will be used, or set
        \\SAIREN_BASH to the path of one. --no-tools works without it.
    , .{});
}

/// Appended to the script prelude: what needs Linux, refused before it starts.
pub const shell_overrides =
    \\m.vfs() { printf 'm.vfs: needs Linux (Bubblewrap and OverlayFS), so it is unavailable on Windows\n' >&2; return 2; }
    \\m.batch() { printf 'm.batch: needs Linux (Bubblewrap and OverlayFS), so it is unavailable on Windows\n' >&2; return 2; }
    \\__sairen_vfs() { printf 'm.agent: --vfs, --snapshot and --source need Linux (Bubblewrap and OverlayFS)\n' >&2; return 2; }
    \\__sairen_attempts_options() { printf 'm.agent: --attempts needs Linux (Bubblewrap and OverlayFS), so it is unavailable on Windows\n' >&2; return 2; }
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

/// Windows has no SIGWINCH. The console tells the size on every draw, so this
/// hands back the read end of a pipe nobody writes to: it stays quiet, and the
/// TUI's poll simply never reports a resize.
pub fn watchResize(_: *const posix.sigset_t) !posix.fd_t {
    var read: windows.HANDLE = undefined;
    var write: windows.HANDLE = undefined;
    if (CreatePipe(&read, &write, null, 0) == 0) return error.OutOfMemory;
    // The write end stays open for the life of the process so the read end
    // never sees EOF and never turns readable.
    const fd = Table.adopt(read);
    if (fd < 0) {
        _ = CloseHandle(read);
        return error.OutOfMemory;
    }
    return fd;
}

pub fn drainResize(_: posix.fd_t) !void {}

/// The path a descriptor names. Windows has no `/proc`, so this asks the
/// kernel for the final name, which also resolves what the handle refers to.
pub fn pathOf(fd: posix.fd_t, buf: *[std.fs.max_path_bytes]u8) ?[]const u8 {
    const handle = handleOf(fd) orelse return null;
    var wbuf: [std.fs.max_path_bytes]u16 = undefined;
    const n = GetFinalPathNameByHandleW(handle, &wbuf, wbuf.len, 0);
    if (n == 0 or n >= wbuf.len) return null;
    var wide = wbuf[0..n];
    // `\\?\C:\dir` is the same file as `C:\dir`.
    if (std.mem.startsWith(u16, wide, &.{ '\\', '\\', '?', '\\' })) wide = wide[4..];
    const len = std.unicode.utf16LeToUtf8(buf, wide) catch return null;
    return buf[0..len];
}

pub fn reopen(io: Io, file: Io.File) !Io.File {
    _ = io;
    var dup: windows.HANDLE = undefined;
    const proc = GetCurrentProcess();
    if (DuplicateHandle(proc, file.handle, proc, &dup, 0, 0, DUPLICATE_SAME_ACCESS) == 0) return error.SystemResources;
    return .{ .handle = dup, .flags = file.flags };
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
    const h = try Handoff.init(arena, io, "sairen-reload", data);
    return h.fd;
}

pub fn unstash(arena: Allocator, io: Io, fd: i32, limit: usize) ![]const u8 {
    _ = io;
    const handle = handleOf(fd) orelse return error.InvalidStash;
    if (SetFilePointerEx(handle, 0, null, FILE_BEGIN) == 0) return error.InvalidStash;
    var out: std.ArrayList(u8) = .empty;
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = posix.read(fd, &buf) catch return error.InvalidStash;
        if (n == 0) break;
        if (out.items.len + n > limit) return error.StreamTooLong;
        try out.appendSlice(arena, buf[0..n]);
    }
    return out.toOwnedSlice(arena);
}

/// A file with a path for another program to read, in the user's temp folder.
/// The directory Windows hands out for temporary files, as UTF-8.
pub fn tempPath(arena: Allocator) ![]const u8 {
    var wbuf: [std.fs.max_path_bytes]u16 = undefined;
    const n = GetTempPathW(wbuf.len, &wbuf);
    if (n == 0 or n > wbuf.len) return arena.dupe(u8, "C:\\Windows\\Temp");
    return std.unicode.utf16LeToUtf8Alloc(arena, wbuf[0..n]);
}

var handoff_seq: u32 = 0;

pub const Handoff = struct {
    fd: posix.fd_t,
    path: []const u8,

    pub fn init(arena: Allocator, io: Io, comptime name: [:0]const u8, data: []const u8) !Handoff {
        const tmp = try tempPath(arena);
        const path = try std.fmt.allocPrint(arena, "{s}\\{s}-{d}-{d}.tmp", .{ tmp, name, selfPid(), @atomicRmw(u32, &handoff_seq, .Add, 1, .monotonic) });
        const fd = try posix.openPath(path, .{ .write = true, .create = true, .exclusive = true, .truncate = true });
        const h: Handoff = .{ .fd = fd, .path = path };
        errdefer h.deinit(io);
        try writeAll(io, fd, data);
        if (handleOf(fd)) |handle| _ = SetFilePointerEx(handle, 0, null, FILE_BEGIN);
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
