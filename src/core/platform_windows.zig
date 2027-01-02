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
extern "kernel32" fn SetFilePointerEx(handle: windows.HANDLE, distance: i64, new_pos: ?*i64, move_method: windows.DWORD) callconv(.winapi) windows.DWORD;
extern "kernel32" fn DuplicateHandle(src_proc: windows.HANDLE, src_handle: windows.HANDLE, dst_proc: windows.HANDLE, dst_handle: *windows.HANDLE, access: windows.DWORD, inherit: windows.DWORD, options: windows.DWORD) callconv(.winapi) windows.DWORD;
extern "kernel32" fn GetCurrentProcess() callconv(.winapi) windows.HANDLE;
extern "kernel32" fn WaitForSingleObject(handle: windows.HANDLE, ms: windows.DWORD) callconv(.winapi) windows.DWORD;

extern "kernel32" fn GetHandleInformation(handle: windows.HANDLE, flags: *windows.DWORD) callconv(.winapi) windows.DWORD;
extern "kernel32" fn GetProcessId(process: windows.HANDLE) callconv(.winapi) windows.DWORD;
extern "kernel32" fn OpenProcess(access: windows.DWORD, inherit: windows.DWORD, pid: windows.DWORD) callconv(.winapi) ?windows.HANDLE;
extern "kernel32" fn TerminateProcess(process: windows.HANDLE, code: windows.DWORD) callconv(.winapi) windows.DWORD;
extern "kernel32" fn CreateJobObjectW(attrs: ?*anyopaque, name: ?[*:0]const u16) callconv(.winapi) ?windows.HANDLE;
extern "kernel32" fn AssignProcessToJobObject(job: windows.HANDLE, process: windows.HANDLE) callconv(.winapi) windows.DWORD;
extern "kernel32" fn TerminateJobObject(job: windows.HANDLE, code: windows.DWORD) callconv(.winapi) windows.DWORD;
extern "kernel32" fn CreateToolhelp32Snapshot(flags: windows.DWORD, pid: windows.DWORD) callconv(.winapi) windows.HANDLE;
extern "kernel32" fn Process32FirstW(snapshot: windows.HANDLE, entry: *ProcessEntry) callconv(.winapi) windows.DWORD;
extern "kernel32" fn Process32NextW(snapshot: windows.HANDLE, entry: *ProcessEntry) callconv(.winapi) windows.DWORD;
extern "kernel32" fn SetConsoleCtrlHandler(routine: ?*const fn (windows.DWORD) callconv(.winapi) windows.DWORD, add: windows.DWORD) callconv(.winapi) windows.DWORD;
extern "kernel32" fn GetConsoleCP() callconv(.winapi) windows.DWORD;
extern "kernel32" fn GetConsoleOutputCP() callconv(.winapi) windows.DWORD;
extern "kernel32" fn SetConsoleCP(page: windows.DWORD) callconv(.winapi) windows.DWORD;
extern "kernel32" fn SetConsoleOutputCP(page: windows.DWORD) callconv(.winapi) windows.DWORD;
extern "kernel32" fn ReadConsoleInputW(handle: windows.HANDLE, records: [*]InputRecord, len: windows.DWORD, read: *windows.DWORD) callconv(.winapi) windows.DWORD;
extern "kernel32" fn ReadConsoleW(handle: windows.HANDLE, buf: [*]u16, len: windows.DWORD, read: *windows.DWORD, control: ?*anyopaque) callconv(.winapi) windows.DWORD;
extern "kernel32" fn QueryPerformanceCounter(count: *i64) callconv(.winapi) windows.DWORD;
extern "kernel32" fn QueryPerformanceFrequency(count: *i64) callconv(.winapi) windows.DWORD;
extern "kernel32" fn GetSystemTimePreciseAsFileTime(time: *u64) callconv(.winapi) void;
extern "kernel32" fn DeleteFileW(name: [*:0]const u16) callconv(.winapi) windows.DWORD;
extern "kernel32" fn RemoveDirectoryW(name: [*:0]const u16) callconv(.winapi) windows.DWORD;
extern "kernel32" fn CreateDirectoryW(name: [*:0]const u16, attrs: ?*anyopaque) callconv(.winapi) windows.DWORD;
extern "kernel32" fn MoveFileExW(from: [*:0]const u16, to: [*:0]const u16, flags: windows.DWORD) callconv(.winapi) windows.DWORD;
extern "kernel32" fn FlushFileBuffers(handle: windows.HANDLE) callconv(.winapi) windows.DWORD;
extern "kernel32" fn CreateEventW(attrs: ?*anyopaque, manual: windows.DWORD, initial: windows.DWORD, name: ?[*:0]const u16) callconv(.winapi) ?windows.HANDLE;
extern "kernel32" fn CreateNamedPipeW(name: [*:0]const u16, mode: windows.DWORD, kind: windows.DWORD, instances: windows.DWORD, out: windows.DWORD, in: windows.DWORD, timeout: windows.DWORD, attrs: ?*anyopaque) callconv(.winapi) windows.HANDLE;
extern "kernel32" fn ConnectNamedPipe(pipe: windows.HANDLE, over: ?*anyopaque) callconv(.winapi) windows.DWORD;
extern "ntdll" fn NtQueryInformationFile(handle: windows.HANDLE, status: *IoStatus, info: *anyopaque, len: windows.DWORD, class: windows.DWORD) callconv(.winapi) i32;
extern "ntdll" fn NtDeviceIoControlFile(handle: windows.HANDLE, event: ?windows.HANDLE, apc: ?*anyopaque, context: ?*anyopaque, status: *IoStatus, code: windows.DWORD, in: ?*const anyopaque, in_len: windows.DWORD, out: ?*anyopaque, out_len: windows.DWORD) callconv(.winapi) i32;

const IoStatus = extern struct { status: usize = 0, information: usize = 0 };
const ProcessEntry = extern struct {
    size: windows.DWORD = @sizeOf(ProcessEntry),
    usage: windows.DWORD = 0,
    pid: windows.DWORD = 0,
    heap: usize = 0,
    module: windows.DWORD = 0,
    threads: windows.DWORD = 0,
    parent: windows.DWORD = 0,
    priority: i32 = 0,
    flags: windows.DWORD = 0,
    exe: [260]u16 = @splat(0),
};
const KeyEvent = extern struct { down: i32, repeat: u16, key: u16, scan: u16, char: u16, control: u32 };
const InputRecord = extern struct { kind: u16, _: u16 = 0, event: extern union { key: KeyEvent, raw: [16]u8 align(4) } };

const FILE_BEGIN: windows.DWORD = 0;
const DUPLICATE_SAME_ACCESS: windows.DWORD = 0x00000002;

const STD_INPUT_HANDLE: windows.DWORD = @bitCast(@as(i32, -10));
const STD_OUTPUT_HANDLE: windows.DWORD = @bitCast(@as(i32, -11));
const STD_ERROR_HANDLE: windows.DWORD = @bitCast(@as(i32, -12));
const INVALID_HANDLE_VALUE: windows.HANDLE = @ptrFromInt(std.math.maxInt(usize));
const FILE_TYPE_CHAR: windows.DWORD = 2;
const FILE_TYPE_PIPE: windows.DWORD = 3;

// -- Descriptor table ---------------------------------------------------------

/// Handles this table hands out, and the mapping back. Zig's std closes some
/// of them by handle, so an entry can outlive what it named: a handle already
/// in the table keeps its descriptor, and a full table drops the dead ones.
/// Descriptors start past the ones scripts use by number.
const Table = struct {
    const first = 16;
    var handles: [1024]windows.HANDLE = @splat(INVALID_HANDLE_VALUE);
    /// Writes take only what the pipe has room for, as O_NONBLOCK asks.
    var nonblock: [1024]bool = @splat(false);

    fn cell(fd: i32) ?*windows.HANDLE {
        if (fd < first or fd >= handles.len) return null;
        const h = &handles[@intCast(fd)];
        if (h.* == INVALID_HANDLE_VALUE) return null;
        return h;
    }

    fn adopt(handle: windows.HANDLE) i32 {
        if (handle == INVALID_HANDLE_VALUE) return -1;
        for (0..2) |_| {
            var free: ?usize = null;
            for (handles[first..], first..) |h, i| {
                if (h == handle) return @intCast(i);
                if (free == null and h == INVALID_HANDLE_VALUE) free = i;
            }
            if (free) |i| {
                handles[i] = handle;
                nonblock[i] = false;
                return @intCast(i);
            }
            var flags: windows.DWORD = 0;
            for (handles[first..]) |*h| {
                if (GetHandleInformation(h.*, &flags) == 0) h.* = INVALID_HANDLE_VALUE;
            }
        }
        return -1;
    }

    fn release(fd: i32) void {
        if (cell(fd)) |h| h.* = INVALID_HANDLE_VALUE;
    }
};

// -- The console --------------------------------------------------------------

/// Raw input is read as key events rather than through ReadFile: that blocks on
/// events that type nothing (focus, key releases), and it loses anything that
/// isn't ASCII. The console is asked for VT input, so arrows and mouse reports
/// arrive as the escape sequences a Unix terminal would send.
const Console = struct {
    var raw = false;
    var typed: [512]u8 = undefined;
    var head: usize = 0;
    var tail: usize = 0;
    var high: u16 = 0;
    /// The size the program last heard about.
    var seen: posix.winsize = .{};
    var page_in: windows.DWORD = 0;
    var page_out: windows.DWORD = 0;

    /// The descriptor `watchResize` hands out. It names no handle.
    const resize_fd: i32 = 1 << 20;

    fn is(handle: windows.HANDLE) bool {
        var mode: windows.DWORD = 0;
        return GetConsoleMode(handle, &mode) != 0;
    }

    fn push(unit: u16) void {
        if (std.unicode.utf16IsHighSurrogate(unit)) {
            high = unit;
            return;
        }
        var point: u21 = unit;
        if (std.unicode.utf16IsLowSurrogate(unit)) {
            if (high == 0) return;
            point = std.unicode.utf16DecodeSurrogatePair(&.{ high, unit }) catch return;
        }
        high = 0;
        tail += std.unicode.utf8Encode(point, typed[tail..]) catch return;
    }

    /// Takes waiting events until one types something. Never blocks.
    fn pump(handle: windows.HANDLE) bool {
        if (head == tail) {
            head = 0;
            tail = 0;
        }
        while (tail + 64 < typed.len) {
            var waiting: windows.DWORD = 0;
            if (GetNumberOfConsoleInputEvents(handle, &waiting) == 0 or waiting == 0) break;
            var record: [1]InputRecord = undefined;
            var got: windows.DWORD = 0;
            if (ReadConsoleInputW(handle, &record, 1, &got) == 0 or got == 0) break;
            if (record[0].kind != 1) continue;
            const key = record[0].event.key;
            const alt_released = key.down == 0 and key.key == 0x12;
            if (key.down == 0 and !(alt_released and key.char != 0)) continue;
            const ctrl = key.control & 0x0c != 0;
            if (key.char == 0 and !(ctrl and (key.key == ' ' or key.key == '2'))) continue;
            for (0..std.math.clamp(key.repeat, 1, 16)) |_| push(key.char);
        }
        return tail > head;
    }

    fn take(buf: []u8) usize {
        const n = @min(buf.len, tail - head);
        @memcpy(buf[0..n], typed[head..][0..n]);
        head += n;
        return n;
    }

    /// A line the console edited itself, as UTF-8 and ending in one newline.
    fn line(handle: windows.HANDLE, buf: []u8) ?usize {
        var wide: [1024]u16 = undefined;
        var got: windows.DWORD = 0;
        const room = @min(wide.len, buf.len / 3);
        if (room == 0 or ReadConsoleW(handle, &wide, @intCast(room), &got, null) == 0) return null;
        if (got > 0 and wide[0] == 0x1a) return 0;
        const n = std.unicode.utf16LeToUtf8(buf, wide[0..got]) catch return null;
        if (n < 2 or !std.mem.endsWith(u8, buf[0..n], "\r\n")) return n;
        buf[n - 2] = '\n';
        return n - 1;
    }

    fn resized() bool {
        const now = posix.consoleSize(stdHandle(1).?) orelse return false;
        return now.row != seen.row or now.col != seen.col;
    }
};

/// Called once at startup: UTF-8 and escape sequences on the console.
pub fn start() void {
    Console.page_in = GetConsoleCP();
    Console.page_out = GetConsoleOutputCP();
    _ = SetConsoleCP(65001);
    _ = SetConsoleOutputCP(65001);
    for ([_]i32{ 1, 2 }) |fd| {
        var mode: windows.DWORD = 0;
        const handle = stdHandle(fd).?;
        if (GetConsoleMode(handle, &mode) != 0) _ = SetConsoleMode(handle, mode | 0x1 | 0x4);
    }
}

/// The code pages belong to the console, which outlives this process.
pub fn finish() void {
    if (Console.page_in != 0) _ = SetConsoleCP(Console.page_in);
    if (Console.page_out != 0) _ = SetConsoleOutputCP(Console.page_out);
}

// -- Processes ----------------------------------------------------------------

/// A child's job object, so stopping it reaches what it started. Parent links
/// aren't enough: Git's Bash starts programs through processes that are gone.
const Jobs = struct {
    const Entry = struct { pid: windows.DWORD = 0, job: windows.HANDLE = INVALID_HANDLE_VALUE };
    var entries: [32]Entry = @splat(.{});
    var next: usize = 0;

    fn find(pid: windows.DWORD) ?*Entry {
        for (&entries) |*e| if (e.pid == pid and pid != 0) return e;
        return null;
    }
};

/// Puts a child this process just started in a job of its own.
pub fn track(fd: i32) void {
    const process = if (Table.cell(fd)) |h| h.* else return;
    const pid = GetProcessId(process);
    if (pid == 0) return;
    // A pid is only reused once the last process that had it is gone.
    const e = Jobs.find(pid) orelse &Jobs.entries[Jobs.next];
    const job = CreateJobObjectW(null, null) orelse return;
    if (AssignProcessToJobObject(job, process) == 0) {
        _ = CloseHandle(job);
        return;
    }
    if (e.pid != pid) Jobs.next = (Jobs.next + 1) % Jobs.entries.len;
    if (e.pid != 0) _ = CloseHandle(e.job);
    e.* = .{ .pid = pid, .job = job };
}

fn alive(pid: windows.DWORD) bool {
    const h = OpenProcess(0x00100000, 0, pid) orelse return GetLastError() == 5;
    defer _ = CloseHandle(h);
    return WaitForSingleObject(h, 0) != 0;
}

fn end(pid: windows.DWORD) bool {
    const h = OpenProcess(0x0001, 0, pid) orelse return false;
    defer _ = CloseHandle(h);
    return TerminateProcess(h, 137) != 0;
}

/// `id` is a pid, or a descriptor from `fdOfHandle` for a child's handle.
/// There are no process groups or catchable signals, so every signal that asks
/// a program to stop ends it and everything below it.
fn signal(id: i64, sig: posix.SIG) usize {
    const n: u32 = @intCast(@abs(id));
    const own = if (n < Table.handles.len) if (Table.cell(@intCast(n))) |h| GetProcessId(h.*) else 0 else 0;
    const pid = if (own != 0) own else n;
    if (pid == 0) return failed(.SRCH);
    switch (sig) {
        .ZERO => return if (alive(pid)) 0 else failed(.SRCH),
        .INT, .TERM, .KILL, .HUP, .QUIT => {},
        else => return failed(.NOSYS),
    }
    var buf: [64 * 1024]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buf);
    var tree: std.ArrayList(i32) = .empty;
    tree.append(fixed.allocator(), @intCast(pid)) catch {};
    var list = processes(std.heap.page_allocator) catch std.ArrayList(Process).empty;
    defer list.deinit(std.heap.page_allocator);
    var i: usize = 0;
    while (i < tree.items.len) : (i += 1) for (list.items) |p| {
        if (p.parent != tree.items[i] or std.mem.findScalar(i32, tree.items, p.pid) != null) continue;
        tree.append(fixed.allocator(), p.pid) catch break;
    };
    var done = false;
    if (Jobs.find(pid)) |e| done = TerminateJobObject(e.job, 137) != 0;
    while (tree.pop()) |p| done = end(@intCast(p)) or done;
    return if (done) 0 else failed(.SRCH);
}

/// What a raw call that failed returns, as Linux encodes it.
fn failed(e: posix.E) usize {
    return @bitCast(-@as(isize, @backingInt(e)));
}

fn lastError() posix.E {
    return switch (GetLastError()) {
        2, 3, 123 => .NOENT,
        5, 32, 33 => .ACCES,
        6 => .BADF,
        80, 183 => .EXIST,
        112 => .NOSPC,
        145 => .NOTEMPTY,
        267 => .NOTDIR,
        else => .INVAL,
    };
}

/// `path` under the directory `dir`, NUL-terminated for the W calls.
fn widePath(dir: i32, path: []const u8, out: *[std.fs.max_path_bytes]u16) ?[*:0]const u16 {
    var joined: [std.fs.max_path_bytes]u8 = undefined;
    var full = path;
    if (std.mem.eql(u8, path, "/dev/null")) full = "NUL" else if (dir != posix.AT.FDCWD and !std.fs.path.isAbsolute(path)) {
        var base: [std.fs.max_path_bytes]u8 = undefined;
        const at = pathOf(dir, &base) orelse return null;
        full = std.fmt.bufPrint(&joined, "{s}\\{s}", .{ at, path }) catch return null;
    }
    if (full.len >= out.len) return null;
    const n = std.unicode.utf8ToUtf16Le(out, full) catch return null;
    if (n >= out.len) return null;
    for (out[0..n]) |*c| if (c.* == '/') {
        c.* = '\\';
    };
    out[n] = 0;
    return @ptrCast(out);
}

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
        3 => return Progress.handle(),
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
        IO = 5,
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
        SPIPE = 29,
        PIPE = 32,
        CONNREFUSED = 111,
        NOBUFS = 105,
        TIMEDOUT = 110,

        pub const NOTSUP = E.OPNOTSUPP;
    };
    pub const errno_t = i32;

    /// Decodes what `linux` here returns, which fails the way Linux does: with
    /// a small negative number.
    pub fn errno(rc: anytype) E {
        const info = @typeInfo(@TypeOf(rc));
        if (info != .int) return .SUCCESS;
        const n: i64 = if (info.int.signedness == .signed) rc else if (info.int.bits == 64) @bitCast(@as(u64, rc)) else return .SUCCESS;
        if (n >= 0 or n < -4095) return .SUCCESS;
        return std.enums.fromInt(E, @as(u32, @intCast(-n))) orelse .INVAL;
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

    fn ready(handle: windows.HANDLE, events: i16) ReadyState {
        switch (GetFileType(handle)) {
            FILE_TYPE_CHAR => {
                if (events & POLL.IN == 0) return .none;
                if (Console.raw and Console.is(handle)) return if (Console.pump(handle)) .ready else .none;
                var count: windows.DWORD = 0;
                if (GetNumberOfConsoleInputEvents(handle, &count) != 0) return if (count > 0) .ready else .none;
                return .ready;
            },
            FILE_TYPE_PIPE => {
                if (events & POLL.IN == 0) return .none;
                var available: windows.DWORD = 0;
                if (PeekNamedPipe(handle, null, 0, null, &available, null) != 0) return if (available > 0) .ready else .none;
                return switch (GetLastError()) {
                    // The other end closed. That reads as the end of the file.
                    109, 232, 233 => .hup,
                    // Sockets call themselves pipes too.
                    else => if (socketReady(handle, AFD_IN) orelse true) .ready else .none,
                };
            },
            else => return .ready,
        }
    }

    // Receive, disconnect, abort, close, accept and a failed connect.
    const AFD_IN: u32 = 0x1 | 0x8 | 0x10 | 0x20 | 0x80 | 0x100;
    const AFD_OUT: u32 = 0x4 | 0x10 | 0x20 | 0x100;

    /// Asks the socket driver, as std's sockets never go through Winsock.
    /// Null when the handle isn't a socket.
    fn socketReady(handle: windows.HANDLE, events: u32) ?bool {
        const Poll = extern struct {
            timeout: i64 = 0,
            count: u32 = 1,
            exclusive: u32 = 0,
            handle: windows.HANDLE,
            events: u32,
            status: i32 = 0,
        };
        const event = CreateEventW(null, 1, 0, null) orelse return null;
        defer _ = CloseHandle(event);
        var info: Poll = .{ .handle = handle, .events = events };
        var status: IoStatus = .{};
        var rc = NtDeviceIoControlFile(handle, event, null, null, &status, 0x00012024, &info, @sizeOf(Poll), &info, @sizeOf(Poll));
        if (rc == 0x103) {
            _ = WaitForSingleObject(event, 0xffffffff);
            rc = @bitCast(@as(u32, @truncate(status.status)));
        }
        if (rc == 0x102) return false; // STATUS_TIMEOUT
        if (rc < 0) return null;
        return info.count > 0 and info.events != 0;
    }

    /// Room left in a pipe. Null when the handle isn't one.
    fn pipeRoom(handle: windows.HANDLE) ?usize {
        var info: [10]u32 = @splat(0);
        var status: IoStatus = .{};
        // FilePipeLocalInformation; WriteQuotaAvailable is the eighth field.
        if (NtQueryInformationFile(handle, &status, &info, @sizeOf(@TypeOf(info)), 24) < 0) return null;
        return info[7];
    }

    fn writable(fd: fd_t, handle: windows.HANDLE) bool {
        if (GetFileType(handle) != FILE_TYPE_PIPE) return true;
        if (fd >= Table.first and Table.nonblock[@intCast(fd)]) if (pipeRoom(handle)) |room| return room > 0;
        return socketReady(handle, AFD_OUT) orelse true;
    }

    /// Milliseconds. GetTickCount64 moves 16 at a time, which ends waits early.
    fn uptime() u64 {
        var ts: linux.timespec = .{ .sec = 0, .nsec = 0 };
        _ = linux.clock_gettime(.MONOTONIC, &ts);
        return @intCast(@divFloor(@as(i128, ts.sec) * std.time.ns_per_s + ts.nsec, std.time.ns_per_ms));
    }

    pub fn poll(fds: []pollfd, timeout_ms: i32) PollError!usize {
        const began = uptime() + 1; // rounded up, so that no wait is short
        var sized: u64 = 0;
        while (true) {
            var count: usize = 0;
            for (fds) |*p| {
                p.revents = 0;
                if (p.fd < 0) continue;
                if (p.fd == Console.resize_fd) {
                    const now = uptime();
                    if (now - sized >= 50) {
                        sized = now;
                        if (Console.resized()) p.revents = POLL.IN;
                    }
                } else if (handleOf(p.fd)) |handle| {
                    if (p.events & POLL.OUT != 0 and writable(p.fd, handle)) p.revents |= POLL.OUT;
                    switch (ready(handle, p.events)) {
                        .ready => if (p.events & POLL.IN != 0) {
                            p.revents |= POLL.IN;
                        },
                        .hup => p.revents |= POLL.IN | POLL.HUP,
                        .none => {},
                    }
                } else p.revents = POLL.NVAL;
                if (p.revents != 0) count += 1;
            }
            if (count > 0 or timeout_ms == 0) return count;
            const waited = uptime() -| began;
            if (timeout_ms > 0 and waited >= timeout_ms) return 0;
            Sleep(if (timeout_ms > 0) @intCast(@min(5, @as(u64, @intCast(timeout_ms)) - waited)) else 5);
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
        if (Console.is(handle)) {
            if (!Console.raw) return Console.line(handle, buf) orelse error.InputOutput;
            while (!Console.pump(handle)) _ = WaitForSingleObject(handle, 50);
            return Console.take(buf);
        }
        var got: windows.DWORD = 0;
        if (ReadFile(handle, buf.ptr, @intCast(buf.len), &got, null) == 0) {
            return switch (GetLastError()) {
                109, 232, 233 => 0,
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
        var len = buf.len;
        if (fd >= Table.first and Table.nonblock[@intCast(fd)]) if (pipeRoom(handle)) |room| {
            if (room == 0) return error.WouldBlock;
            len = @min(len, room);
        };
        if (WriteFile(handle, buf.ptr, @intCast(len), &wrote, null) == 0) {
            return switch (GetLastError()) {
                109, 232, 233 => error.BrokenPipe,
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
        _ = mode;
        var wide: [std.fs.max_path_bytes]u16 = undefined;
        return openWide(widePath(dir, path, &wide) orelse return error.NameTooLong, .{
            .nofollow = flags.NOFOLLOW,
            .write = flags.ACCMODE != .RDONLY,
            .create = flags.CREAT,
            .exclusive = flags.EXCL,
            .truncate = flags.TRUNC,
            // `O.PATH` and `O.DIRECTORY` ask for the name itself: a directory
            // handle needs the backup-semantics flag on Windows.
            .directory = flags.DIRECTORY or flags.PATH,
        });
    }

    const How = struct { write: bool, create: bool, exclusive: bool, truncate: bool, directory: bool = false, nofollow: bool = false };

    fn openPath(path: []const u8, how: How) OpenError!fd_t {
        var wide: [std.fs.max_path_bytes]u16 = undefined;
        return openWide(widePath(AT.FDCWD, path, &wide) orelse return error.NameTooLong, how);
    }

    fn openWide(path: [*:0]const u16, how: How) OpenError!fd_t {
        var access: windows.DWORD = GENERIC_READ;
        if (how.write) access |= GENERIC_WRITE;
        const disposition: windows.DWORD = if (how.create and how.exclusive) CREATE_NEW else if (how.create and how.truncate) CREATE_ALWAYS else if (how.create) OPEN_ALWAYS else if (how.truncate) 5 else OPEN_EXISTING;
        var attributes: windows.DWORD = FILE_ATTRIBUTE_NORMAL;
        if (how.directory) attributes |= FILE_FLAG_BACKUP_SEMANTICS;
        if (how.nofollow) attributes |= 0x00200000; // open a link itself
        const share = FILE_SHARE_READ | FILE_SHARE_WRITE | 4; // and delete, as on Unix
        const handle = CreateFileW(path, access, share, null, disposition, attributes, null);
        if (handle == INVALID_HANDLE_VALUE) {
            return switch (GetLastError()) {
                2, 3 => error.FileNotFound,
                5, 32 => error.AccessDenied,
                80, 183 => error.FileBusy,
                206 => error.NameTooLong,
                else => error.Unexpected,
            };
        }
        if (how.nofollow) {
            var info: [2]u32 = @splat(0);
            var status: IoStatus = .{};
            // FileAttributeTagInformation, whose first field is the attributes.
            if (NtQueryInformationFile(handle, &status, &info, 8, 35) >= 0 and info[0] & 0x400 != 0) {
                _ = CloseHandle(handle);
                return error.SymLinkLoop;
            }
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
        const in = handleOf(fd) orelse return;
        if (t.input_mode != 0) {
            const processed = 0x1;
            const edited = 0x2 | 0x4; // line input and echo
            const pointer = 0x10 | 0x40; // mouse events and quick edit
            const vt = 0x200;
            const extended = 0x80; // or quick edit is left as it was
            var mode = t.input_mode;
            if (!t.lflag.ICANON) {
                mode = mode & ~@as(u32, processed | edited | pointer) | vt | extended;
                if (t.lflag.ISIG) {
                    mode |= processed;
                    // Ignoring Ctrl-C is inherited, from sshd for one.
                    _ = SetConsoleCtrlHandler(null, 0);
                }
            } else if (!t.lflag.ECHO) mode &= ~@as(u32, 0x4);
            _ = SetConsoleMode(in, mode);
            Console.raw = !t.lflag.ICANON;
            if (!Console.raw) {
                Console.head = 0;
                Console.tail = 0;
            }
        }
        // `start` turned escape sequences on, so they're in the saved mode.
        if (t.output_mode != 0) _ = SetConsoleMode(stdHandle(1).?, t.output_mode);
    }

    /// Signals. Ctrl-C and the window closing are the ones Windows reports, on
    /// a thread of their own; the other names only let shared code compile.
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
        set.* |= @as(u64, 1) << @intCast(@backingInt(sig) & 63);
    }
    pub fn sigprocmask(_: u32, _: *const sigset_t, old: ?*sigset_t) void {
        if (old) |o| o.* = 0;
    }
    var actions_set: [64]Sigaction = @splat(.{ .handler = .{ .handler = SIG.DFL } });
    var listening = false;

    pub fn sigaction(sig: SIG, act: ?*const Sigaction, old: ?*Sigaction) void {
        const slot = &actions_set[@backingInt(sig) & 63];
        if (old) |o| o.* = slot.*;
        if (act) |a| slot.* = a.*;
        if (act != null and !listening and (sig == .INT or sig == .HUP)) listening = SetConsoleCtrlHandler(&controlled, 1) != 0;
    }

    fn controlled(event: windows.DWORD) callconv(.winapi) windows.DWORD {
        const sig: SIG = if (event <= 1) .INT else .HUP;
        const act = actions_set[@backingInt(sig)].handler.handler;
        if (act == SIG.DFL) return 0;
        if (act != SIG.IGN) act.?(sig);
        return 1;
    }
    pub fn signalfd(_: fd_t, _: *const sigset_t, _: u32) !fd_t {
        return error.OperationNotSupported;
    }
    pub fn kill(pid: anytype, sig: SIG) error{OperationNotSupported}!void {
        if (errno(linux.kill(pid, sig)) != .SUCCESS) return error.OperationNotSupported;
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

    pub const F = struct {
        pub const GETFD: u32 = 1;
        pub const SETFD: u32 = 2;
    };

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

    pub const AF = struct {
        pub const UNIX: u16 = 1;
    };
    pub const SOCK = struct {
        pub const STREAM: u32 = 1;
        pub const DGRAM: u32 = 2;
        pub const CLOEXEC: u32 = 0x80000;
        pub const NONBLOCK: u32 = 0x800;
    };
    pub const MSG = struct {
        pub const DONTWAIT: u32 = 0x40;
        pub const NOSIGNAL: u32 = 0x4000;
    };
    pub const SOL = struct {
        pub const SOCKET: u32 = 1;
    };
    pub const SO = struct {
        pub const PEERCRED: u32 = 17;
        pub const SNDBUF: u32 = 7;
        pub const SNDTIMEO: u32 = 21;
    };
    pub const SEEK = struct {
        pub const SET: u32 = 0;
        pub const CUR: u32 = 1;
        pub const END: u32 = 2;
    };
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
        return failed(.NOSYS);
    }
    pub fn socket(_: u32, _: u32, _: u32) i32 {
        return -1;
    }
    pub fn socketpair(_: u32, _: u32, _: u32, _: *[2]i32) i32 {
        return -1;
    }
    pub fn bind(_: i32, _: *const anyopaque, _: u32) usize {
        return failed(.NOSYS);
    }
    pub fn connect(_: i32, _: *const anyopaque, _: u32) usize {
        return failed(.NOSYS);
    }
    pub fn listen(_: i32, _: u32) usize {
        return failed(.NOSYS);
    }
    pub fn accept4(_: i32, _: ?*anyopaque, _: ?*u32, _: u32) i32 {
        return -1;
    }
    pub fn recvfrom(_: i32, _: [*]u8, _: usize, _: u32, _: ?*anyopaque, _: ?*u32) usize {
        return failed(.NOSYS);
    }
    pub fn sendto(_: i32, _: [*]const u8, _: usize, _: u32, _: ?*const anyopaque, _: u32) usize {
        return failed(.NOSYS);
    }
    pub fn getsockopt(_: i32, _: u32, _: u32, _: [*]u8, _: *u32) usize {
        return failed(.NOSYS);
    }
    pub fn setsockopt(_: i32, _: u32, _: u32, _: *const anyopaque, _: u32) usize {
        return failed(.NOSYS);
    }
    pub fn statx(_: i32, _: [*:0]const u8, _: u32, _: STATX, _: *Statx) usize {
        return failed(.NOSYS);
    }
    pub fn unlinkat(dir: i32, path: [*:0]const u8, flags: u32) usize {
        var wide: [std.fs.max_path_bytes]u16 = undefined;
        const name = widePath(dir, std.mem.span(path), &wide) orelse return failed(.NOENT);
        const ok = if (flags & posix.AT.REMOVEDIR != 0) RemoveDirectoryW(name) else DeleteFileW(name);
        return if (ok != 0) 0 else failed(lastError());
    }
    pub const RENAME = packed struct(u32) { NOREPLACE: bool = false, EXCHANGE: bool = false, WHITEOUT: bool = false, _pad: u29 = 0 };

    pub fn renameat2(from_dir: i32, from: [*:0]const u8, to_dir: i32, to: [*:0]const u8, flags: RENAME) usize {
        if (flags.EXCHANGE or flags.WHITEOUT) return failed(.INVAL);
        var a: [std.fs.max_path_bytes]u16 = undefined;
        var b: [std.fs.max_path_bytes]u16 = undefined;
        const old = widePath(from_dir, std.mem.span(from), &a) orelse return failed(.NOENT);
        const new = widePath(to_dir, std.mem.span(to), &b) orelse return failed(.NOENT);
        return if (MoveFileExW(old, new, if (flags.NOREPLACE) 0 else 1) != 0) 0 else failed(lastError());
    }
    pub fn mkdirat(dir: i32, path: [*:0]const u8, _: u32) usize {
        var wide: [std.fs.max_path_bytes]u16 = undefined;
        const name = widePath(dir, std.mem.span(path), &wide) orelse return failed(.NOENT);
        return if (CreateDirectoryW(name, null) != 0) 0 else failed(lastError());
    }
    pub fn mknodat(_: i32, _: [*:0]const u8, _: u32, _: u64) usize {
        return failed(.NOSYS);
    }
    pub fn symlinkat(_: [*:0]const u8, _: i32, _: [*:0]const u8) usize {
        return failed(.NOSYS);
    }
    pub fn linkat(_: i32, _: [*:0]const u8, _: i32, _: [*:0]const u8, _: u32) usize {
        return failed(.NOSYS);
    }
    pub fn faccessat(_: i32, _: [*:0]const u8, _: u32, _: u32) usize {
        return failed(.NOSYS);
    }
    pub fn fchmodat(_: i32, _: [*:0]const u8, _: u32) usize {
        return failed(.NOSYS);
    }
    pub fn utimensat(_: i32, _: [*:0]const u8, _: *const [2]timespec, _: u32) usize {
        return failed(.NOSYS);
    }
    pub fn dup2(_: i32, _: i32) usize {
        return failed(.NOSYS);
    }
    pub fn dup3(_: i32, _: i32, _: u32) usize {
        return failed(.NOSYS);
    }
    pub fn socketShutdown(_: i32, _: u32) usize {
        return failed(.NOSYS);
    }
    pub fn ioctl(fd: fd_t, request: usize, arg: usize) usize {
        if (request == T.IOCGWINSZ) {
            const handle = handleOf(fd) orelse return failed(.NOSYS);
            const ws: *posix.winsize = @ptrFromInt(arg);
            ws.* = posix.consoleSize(handle) orelse return failed(.NOSYS);
            return 0;
        }
        return failed(.NOSYS);
    }
    pub fn clock_gettime(clock: CLOCK, ts: *timespec) usize {
        if (clock == .REALTIME or clock == .REALTIME_COARSE) {
            var ticks: u64 = 0;
            GetSystemTimePreciseAsFileTime(&ticks);
            const since_1970 = ticks - 116_444_736_000_000_000;
            ts.* = .{ .sec = @intCast(since_1970 / 10_000_000), .nsec = @intCast(since_1970 % 10_000_000 * 100) };
            return 0;
        }
        var count: i64 = 0;
        var rate: i64 = 1;
        _ = QueryPerformanceCounter(&count);
        _ = QueryPerformanceFrequency(&rate);
        ts.* = .{ .sec = @divTrunc(count, rate), .nsec = @intCast(@divTrunc(@as(i128, @rem(count, rate)) * 1_000_000_000, rate)) };
        return 0;
    }
    pub fn setitimer(_: u32, _: *const itimerspec, _: ?*itimerspec) usize {
        return failed(.NOSYS);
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
        return failed(.NOSYS);
    }
    pub fn lseek(_: fd_t, _: i64, _: u32) isize {
        return -1;
    }
    pub fn fsync(fd: fd_t) usize {
        const handle = handleOf(fd) orelse return failed(.BADF);
        return if (FlushFileBuffers(handle) != 0) 0 else failed(lastError());
    }
    pub fn futimens(_: fd_t, _: *const [2]timespec) usize {
        return failed(.NOSYS);
    }
    pub fn execve(_: [*:0]const u8, _: [*:null]const ?[*:0]const u8, _: [*:null]const ?[*:0]const u8) usize {
        return failed(.NOSYS);
    }
    pub fn chdir(_: [*:0]const u8) usize {
        return failed(.NOSYS);
    }
    pub fn mkdir(path: [*:0]const u8, mode: u32) usize {
        return mkdirat(posix.AT.FDCWD, path, mode);
    }
    pub fn rmdir(path: [*:0]const u8) usize {
        return unlinkat(posix.AT.FDCWD, path, posix.AT.REMOVEDIR);
    }
    pub fn chmod(_: [*:0]const u8, _: u32) usize {
        return failed(.NOSYS);
    }
    pub fn fchmod(_: i32, _: u32) usize {
        return failed(.NOSYS);
    }
    pub fn mknod(_: [*:0]const u8, _: u32, _: u32) usize {
        return failed(.NOSYS);
    }
    pub fn open(_: [*:0]const u8, _: O, _: u32) usize {
        return failed(.NOSYS);
    }
    pub fn openat2(_: i32, _: [*:0]const u8, _: *const anyopaque, _: usize) usize {
        return failed(.NOSYS);
    }
    pub fn unlink(path: [*:0]const u8) usize {
        return unlinkat(posix.AT.FDCWD, path, 0);
    }
    pub fn close_range(_: i32, _: i32, _: anytype) usize {
        return failed(.NOSYS);
    }
    pub fn exit(code: i32) noreturn {
        std.process.exit(@intCast(@as(u32, @bitCast(code)) & 0xff));
    }
    pub fn read(fd: anytype, buf: [*]u8, count: usize) usize {
        return posix.read(fd, buf[0..count]) catch failed(.IO);
    }
    pub const mark: u8 = 0;
    pub const STATX_MASK: u32 = 0;
    pub fn syscall3(_: anytype, _: anytype, _: anytype, _: anytype) usize {
        return failed(.NOSYS);
    }
    fn syscallN(_: anytype, _: anytype, _: anytype, _: anytype, _: anytype) usize {
        return failed(.NOSYS);
    }

    pub const SYS = struct {};
    pub const AT = posix.AT;
    pub const SFD = struct {
        pub const CLOEXEC: u32 = 0;
    };
    pub fn pipe(fds: *[2]fd_t) usize {
        var r: windows.HANDLE = undefined;
        var w: windows.HANDLE = undefined;
        if (CreatePipe(&r, &w, null, 0) == 0) return failed(.NOSYS);
        const rfd = Table.adopt(r);
        if (rfd < 0) {
            _ = CloseHandle(r);
            _ = CloseHandle(w);
            return failed(.NOSYS);
        }
        const wfd = Table.adopt(w);
        if (wfd < 0) {
            _ = CloseHandle(w);
            posix.close(rfd);
            return failed(.NOSYS);
        }
        fds.* = .{ rfd, wfd };
        return 0;
    }
    pub const MFD = struct {
        pub const CLOEXEC: u32 = 0x0001;
    };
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
        return posix.write(fd, buf[0..count]) catch |err| failed(switch (err) {
            error.WouldBlock => .AGAIN,
            error.BrokenPipe => .PIPE,
            error.NoSpaceLeft => .NOSPC,
            else => .IO,
        });
    }
    pub fn getpid() i32 {
        return @intCast(GetCurrentProcessId());
    }
    pub const errno = posix.errno;
    pub fn close(fd: fd_t) void {
        posix.close(fd);
    }
    pub fn pipe2(fds: *[2]i32, flags: struct { CLOEXEC: bool = false }) usize {
        _ = flags;
        return pipe(fds);
    }
    pub const SHUT = struct {
        pub const RD = 0;
        pub const WR = 1;
        pub const RDWR = 2;
    };
    pub fn shutdown(fd: fd_t, how: u8) usize {
        _ = fd;
        _ = how;
        return 0;
    }
    pub fn kill(pid: anytype, sig: SIG) usize {
        return signal(if (@typeInfo(@TypeOf(pid)) == .int or @TypeOf(pid) == comptime_int) pid else posix.toFd(pid), sig);
    }

    pub fn fcntl(fd: fd_t, cmd: u32, arg: usize) usize {
        if (handleOf(fd) == null) return failed(.BADF);
        switch (cmd) {
            F.GETFD, F.SETFD, F.GETFL => return 0,
            F.SETFL => {
                if (fd >= Table.first) Table.nonblock[@intCast(fd)] = arg & @as(u32, @bitCast(O{ .NONBLOCK = true })) != 0;
                return 0;
            },
            // Record locks and the rest: callers must not think they hold one.
            else => return failed(.NOSYS),
        }
    }
    pub fn syscall2(_: anytype, _: anytype, _: anytype) usize {
        return failed(.NOSYS);
    }
    pub fn syscall4(_: anytype, _: usize, _: usize, _: usize, _: usize) usize {
        return failed(.NOSYS);
    }
    pub fn readlinkat(_: i32, _: [*:0]const u8, _: []u8, _: usize) usize {
        return failed(.NOSYS);
    }
    pub fn waitpid(_: i32, _: ?*i32, _: u32) usize {
        return failed(.NOSYS);
    }
    pub fn pidfd_open(_: i32, _: u32) usize {
        return failed(.NOSYS);
    }
    pub fn fork() usize {
        return failed(.NOSYS);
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
        \\cinnamon's tools are Bash scripts, and none was found. Install Git for
        \\Windows (https://gitforwindows.org) and its bash.exe will be used, or set
        \\SAIREN_BASH to the path of one. --no-tools works without it.
    , .{});
}

/// Appended to the script prelude: what needs Linux, refused before it starts.
pub const shell_overrides =
    \\m.vfs() { printf 'm.vfs: needs Linux (Bubblewrap and OverlayFS), so it is unavailable on Windows\n' >&2; return 2; }
    \\m.term() { printf 'm.term: needs tmux, so terminals, jobs and m.agent --async are unavailable on Windows\n' >&2; return 2; }
    \\m.batch() { printf 'm.batch: needs Linux (Bubblewrap and OverlayFS), so it is unavailable on Windows\n' >&2; return 2; }
    \\__sairen_vfs() { printf 'm.agent: --vfs, --snapshot and --source need Linux (Bubblewrap and OverlayFS)\n' >&2; return 2; }
    \\__sairen_attempts_options() { printf 'm.agent: --attempts needs Linux (Bubblewrap and OverlayFS), so it is unavailable on Windows\n' >&2; return 2; }
    \\
;

pub const orientation = "Windows: no m.vfs, m.batch, m.term, m.agent --async or --attempts; subagents use Git worktrees. Paths use backslashes\n";

/// Explorer takes some URLs with a query for a folder; this hands any to the browser.
pub const open_argv = [_][]const u8{ "rundll32.exe", "url.dll,FileProtocolHandler" };

pub const Process = struct { pid: i32, parent: i32 };

pub fn processes(arena: Allocator) !std.ArrayList(Process) {
    var list: std.ArrayList(Process) = .empty;
    errdefer list.deinit(arena);
    const all = CreateToolhelp32Snapshot(0x2, 0);
    if (all == INVALID_HANDLE_VALUE) return list;
    defer _ = CloseHandle(all);
    var entry: ProcessEntry = .{};
    var more = Process32FirstW(all, &entry);
    while (more != 0) : (more = Process32NextW(all, &entry)) {
        if (entry.pid == 0) continue;
        try list.append(arena, .{ .pid = @bitCast(entry.pid), .parent = @bitCast(entry.parent) });
    }
    return list;
}

pub fn foreground(_: i32) ?bool {
    return null;
}

/// Windows has no SIGWINCH. `poll` compares the window's size with the one
/// last reported and calls this descriptor readable when they differ.
pub fn watchResize(_: *const posix.sigset_t) !posix.fd_t {
    if (Console.seen.col == 0) Console.seen = posix.consoleSize(stdHandle(1).?) orelse .{};
    return Console.resize_fd;
}

pub fn drainResize(_: posix.fd_t) !void {
    Console.seen = posix.consoleSize(stdHandle(1).?) orelse .{};
}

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

/// Descriptors aren't inherited by number here, so the number names a file in
/// the user's own temp folder, and reading it takes it away.
pub fn stash(_: Allocator, io: Io, data: []const u8) !i32 {
    var raw: [4]u8 = undefined;
    io.random(&raw);
    // Past every descriptor, so closing one does nothing.
    const id: i32 = @intCast(std.mem.readInt(u32, &raw, .little) >> 2 | 1 << 30);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const fd = try posix.openPath(try stashPath(&buf, id), .{ .write = true, .create = true, .exclusive = true, .truncate = true });
    errdefer dropStash(io, id);
    defer posix.close(fd);
    try Handoff.writeAll(io, fd, data);
    return id;
}

fn stashPath(buf: []u8, id: i32) ![]const u8 {
    return std.fmt.bufPrint(buf, "{s}sairen-stash-{d}.tmp", .{ tempDir(), id });
}

pub fn dropStash(io: Io, id: i32) void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    Io.Dir.cwd().deleteFile(io, stashPath(&buf, id) catch return) catch {};
}

pub fn unstash(arena: Allocator, io: Io, id: i32, limit: usize) ![]const u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    defer dropStash(io, id);
    return Io.Dir.cwd().readFileAlloc(io, try stashPath(&buf, id), arena, .limited(limit));
}

/// Ctrl-C is for the program that took over.
fn leaveControl(event: windows.DWORD) callconv(.winapi) windows.DWORD {
    return @intFromBool(event <= 1);
}

pub fn replace(io: Io, options: std.process.ReplaceOptions) std.process.SpawnError {
    var child = std.process.spawn(io, .{ .argv = options.argv, .environ_map = options.environ_map }) catch |err| return err;
    _ = SetConsoleCtrlHandler(&leaveControl, 1);
    const term = child.wait(io) catch std.process.exit(1);
    finish();
    std.process.exit(switch (term) {
        .exited => |code| @truncate(code),
        else => 1,
    });
}

/// A file with a path for another program to read, in the user's temp folder.
/// The directory Windows hands out for temporary files, as UTF-8 and ending in
/// a separator.
pub fn tempPath(arena: Allocator) ![]const u8 {
    var wbuf: [std.fs.max_path_bytes]u16 = undefined;
    const n = GetTempPathW(wbuf.len, &wbuf);
    if (n == 0 or n > wbuf.len) return arena.dupe(u8, "C:\\Windows\\Temp\\");
    return std.unicode.utf16LeToUtf8Alloc(arena, wbuf[0..n]);
}

/// The same once, for names built without an allocator.
pub fn tempDir() []const u8 {
    const kept = struct {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        var path: []const u8 = "";
    };
    if (kept.path.len == 0) {
        var wide: [1024]u16 = undefined;
        const n = GetTempPathW(wide.len, &wide);
        if (n == 0 or n > wide.len) return "C:\\Windows\\Temp\\";
        kept.path = kept.buf[0 .. std.unicode.utf16LeToUtf8(&kept.buf, wide[0..n]) catch return "C:\\Windows\\Temp\\"];
    }
    return kept.path;
}

/// What programs under a script write to descriptor 3. Appends are atomic, so
/// several can write at once, and the parent reads from where it left off.
pub const Progress = struct {
    pub const variable = "SAIREN_PROGRESS_FILE";
    file: Handoff,

    pub fn init(arena: Allocator, io: Io) !Progress {
        return .{ .file = try .init(arena, io, "sairen-progress", "") };
    }

    pub fn read(p: Progress, buf: []u8) usize {
        return posix.read(p.file.fd, buf) catch 0;
    }

    pub fn deinit(p: Progress, io: Io) void {
        p.file.deinit(io);
    }

    var opened: windows.HANDLE = INVALID_HANDLE_VALUE;

    fn handle() windows.HANDLE {
        if (opened != INVALID_HANDLE_VALUE) return opened;
        var path: [1024]u8 = undefined;
        const name = envVar(&path, variable) orelse return INVALID_HANDLE_VALUE;
        var wide: [std.fs.max_path_bytes]u16 = undefined;
        // FILE_APPEND_DATA alone is what makes each write land at the end.
        opened = CreateFileW(widePath(posix.AT.FDCWD, name, &wide) orelse return INVALID_HANDLE_VALUE, 0x4, 7, null, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, null);
        return opened;
    }
};

/// A pipe with a name only its two ends know. The default ACL lets other users
/// read one but not write, and nothing secret is sent the other way.
pub const Reply = struct {
    pub const prefix = "\\\\.\\pipe\\sairen-ask-";
    handle: windows.HANDLE,

    pub fn init(path: []const u8) ?Reply {
        var wide: [256]u16 = undefined;
        if (path.len >= wide.len) return null;
        wide[std.unicode.utf8ToUtf16Le(&wide, path) catch return null] = 0;
        // Inbound, the first of its name, and not reachable over the network.
        const handle = CreateNamedPipeW(@ptrCast(&wide), 0x1 | 0x00080000, 0x8, 1, 0, 4096, 0, null);
        return if (handle == INVALID_HANDLE_VALUE) null else .{ .handle = handle };
    }

    /// Waits for the other end, which opens the pipe once the user answers.
    pub fn wait(r: Reply) bool {
        return ConnectNamedPipe(r.handle, null) != 0 or GetLastError() == 535;
    }

    pub fn send(path: []const u8, line: []const u8) void {
        var wide: [256]u16 = undefined;
        if (path.len >= wide.len) return;
        wide[std.unicode.utf8ToUtf16Le(&wide, path) catch return] = 0;
        const handle = CreateFileW(@ptrCast(&wide), GENERIC_WRITE, 0, null, OPEN_EXISTING, 0, null);
        if (handle == INVALID_HANDLE_VALUE) return;
        defer _ = CloseHandle(handle);
        var wrote: windows.DWORD = 0;
        _ = WriteFile(handle, line.ptr, @intCast(line.len), &wrote, null);
    }
};

var handoff_seq: u32 = 0;

pub const Handoff = struct {
    fd: posix.fd_t,
    path: []const u8,

    pub fn init(arena: Allocator, io: Io, comptime name: [:0]const u8, data: []const u8) !Handoff {
        const tmp = try tempPath(arena);
        const path = try std.fmt.allocPrint(arena, "{s}{s}-{d}-{d}.tmp", .{ tmp, name, selfPid(), @atomicRmw(u32, &handoff_seq, .Add, 1, .monotonic) });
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
