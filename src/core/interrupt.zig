//! Ctrl-C handling. std retries reads on EINTR, so a flag alone cannot unblock
//! a turn: the handler shuts the live socket down and kills the live child's
//! process group. Everything it calls is async-signal-safe. Crashes come
//! through here as well, because the terminal has to be put back first.

const std = @import("std");
const platform = @import("platform");
const linux = platform.linux;
const tui = @import("tui");
const posix = platform.posix;

var flag: std.atomic.Value(bool) = .init(false);
var socket: std.atomic.Value(i32) = .init(-1);
var child: std.atomic.Value(i32) = .init(0);
/// When the first Ctrl-C of a turn landed, in nanoseconds. A plain word the
/// handler and `reset` exchange; the value only gates the exit window.
var cancel_at: usize = 0;
var by_key = false;

/// Terminal state to put back if the process dies inside the handler.
pub var editor: ?*const tui.Editor = null;
/// Set while no turn is running: a signal then means exit, not cancel.
pub var idle: std.atomic.Value(bool) = .init(false);

pub fn install() void {
    const act: posix.Sigaction = .{
        .handler = .{ .handler = handler },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    posix.sigaction(.INT, &act, null);
    posix.sigaction(.TERM, &act, null);
    posix.sigaction(.HUP, &act, null);
    const crash: posix.Sigaction = .{
        .handler = .{ .sigaction = crashed },
        .mask = posix.sigemptyset(),
        // A stack overflow leaves no room for a handler on the stack itself.
        .flags = linux.SA.SIGINFO | linux.SA.ONSTACK,
    };
    for (fatal, &before) |sig, *old| {
        posix.sigaction(sig, &crash, old);
        // Whoever started sairen can have a signal ignored, as shells do
        // with QUIT for background jobs, and then it isn't fatal.
        if (old.handler.handler == posix.SIG.IGN) posix.sigaction(sig, old, null);
    }
}

/// Signals whose default is to dump core. Zig catches the first four only
/// in builds with safety checks, and has no reason to touch the terminal.
const fatal = [_]posix.SIG{ .SEGV, .BUS, .ILL, .FPE, .TRAP, .ABRT, .QUIT };
var before: [fatal.len]posix.Sigaction = undefined;

/// Puts the terminal back and lets the process die as it would have. A
/// second fault in here finds the signal blocked, which kills outright.
fn crashed(sig: posix.SIG, info: *const posix.siginfo_t, _: ?*anyopaque) callconv(.c) void {
    restoreTerminal();
    for (fatal, &before) |s, *old| posix.sigaction(s, old, null);
    switch (sig) {
        // Returning runs the faulting instruction again, so Zig's handler
        // or the core dump sees the fault itself and not this function.
        .SEGV, .BUS, .ILL, .FPE => if (info.code > 0) return,
        else => {},
    }
    _ = linux.tkill(linux.gettid(), sig);
}

/// The root panic handler: the default one, on a terminal that works.
pub fn panic(msg: []const u8, first_trace_addr: ?usize) noreturn {
    @branchHint(.cold);
    restoreTerminal();
    std.debug.defaultPanic(msg, first_trace_addr orelse @returnAddress());
}

/// Only once, so a crash while restoring can't come back here.
fn restoreTerminal() void {
    const ed = editor orelse return;
    editor = null;
    ed.restore();
}

fn handler(_: posix.SIG) callconv(.c) void {
    // First: on Windows this runs beside the turn it stops, which can end and
    // leave the prompt idle before this is done.
    const idle_now = idle.load(.seq_cst);
    // A Ctrl-C after Esc is still the first one, not a request to exit.
    const again = flag.swap(true, .seq_cst) and !by_key;
    by_key = false;
    killChild();
    if (again and !idle_now and quicklyAgain()) {
        restoreTerminal();
        linux.exit_group(130);
    }
    if (idle_now or again) {
        restoreTerminal();
        linux.exit_group(130);
    }
    shutdownSocket();
}

/// True when the previous Ctrl-C landed within the exit window. A raw vdso
/// clock_gettime is async-signal-safe, so this stays usable in the handler.
fn quicklyAgain() bool {
    var ts: linux.timespec = .{ .sec = 0, .nsec = 0 };
    if (linux.clock_gettime(linux.CLOCK.MONOTONIC, &ts) != 0) return false;
    const now: u64 = @intCast(@as(i128, ts.sec) * std.time.ns_per_s + ts.nsec);
    const prev: u64 = cancel_at;
    cancel_at = now;
    return prev != 0 and now -| prev < std.time.ns_per_s * 2;
}

fn shutdownSocket() void {
    const fd = socket.load(.seq_cst);
    if (fd >= 0) _ = linux.shutdown(fd, linux.SHUT.RDWR);
}

fn killChild() void {
    const pid = child.load(.seq_cst);
    if (pid > 0) _ = linux.kill(-pid, .KILL);
}

/// Esc: cancels like Ctrl-C but never exits, so pressing it again is harmless.
pub fn cancel() void {
    if (flag.swap(true, .seq_cst)) return;
    by_key = true;
    killChild();
    shutdownSocket();
}

/// Whether the pending cancel was Esc, which doesn't arm the exit window.
pub fn byKey() bool {
    return by_key;
}

pub fn requested() bool {
    return flag.load(.seq_cst);
}

pub fn reset() void {
    flag.store(false, .seq_cst);
    cancel_at = 0;
    by_key = false;
}

/// Registers the socket; a signal that landed just before still takes effect.
pub fn setSocket(fd: i32) void {
    socket.store(fd, .seq_cst);
    if (requested()) shutdownSocket();
}

pub fn clearSocket() void {
    socket.store(-1, .seq_cst);
}

pub fn setChild(pid: i32) void {
    platform.trackChild(pid);
    child.store(pid, .seq_cst);
    if (requested()) killChild();
}

/// For a child that was already asked to stop: only a further signal kills it.
pub fn killChildNext(pid: i32) void {
    child.store(pid, .seq_cst);
}

/// Must run before the child is reaped, or its pid could be reused.
pub fn clearChild() void {
    child.store(0, .seq_cst);
}

test "a crash puts the terminal back before it kills the process" {
    if (platform.is_macos or platform.is_windows) return error.SkipZigTest; // opens its terminal the Linux way
    const t = std.testing;
    for ([_]enum { panic, fault, sent, bare }{ .panic, .fault, .sent, .bare }) |how| {
        const master = try posix.openat(linux.AT.FDCWD, "/dev/ptmx", .{ .ACCMODE = .RDWR, .NOCTTY = true, .CLOEXEC = true }, 0);
        defer _ = linux.close(master);
        var unlocked: c_int = 0;
        try t.expectEqual(posix.E.SUCCESS, linux.errno(linux.ioctl(master, linux.T.IOCSPTLCK, @intFromPtr(&unlocked))));
        const opened = linux.ioctl(master, linux.T.IOCGPTPEER, @as(u32, @bitCast(linux.O{ .ACCMODE = .RDWR, .NOCTTY = true })));
        try t.expectEqual(posix.E.SUCCESS, linux.errno(opened));
        const slave: posix.fd_t = @intCast(opened);
        defer _ = linux.close(slave);
        const cooked = try posix.tcgetattr(slave);

        const forked = linux.fork();
        try t.expectEqual(posix.E.SUCCESS, linux.errno(forked));
        if (forked == 0) {
            crashChild(slave, how) catch {};
            linux.exit_group(1);
        }
        var status: i32 = 0;
        while (linux.errno(linux.waitpid(@intCast(forked), &status, 0)) == .INTR) {}
        // It died of a signal rather than exiting.
        try t.expect(status & 0x7f != 0);
        try t.expectEqualDeep(cooked, try posix.tcgetattr(slave));
        var buf: [4096]u8 = undefined;
        var fds = [_]posix.pollfd{.{ .fd = master, .events = posix.POLL.IN, .revents = 0 }};
        const shown = if (try posix.poll(&fds, 0) == 0) "" else buf[0..try posix.read(master, &buf)];
        for ([_][]const u8{ "\x1b[?2004", "\x1b[?1004", "\x1b[?1003" }) |mode| {
            const last = std.mem.findLast(u8, shown, mode) orelse {
                try t.expect(how == .bare);
                continue;
            };
            try t.expectEqual('l', shown[last + mode.len]);
            try t.expectEqual(@as(usize, 2), std.mem.count(u8, shown, mode));
        }
    }
}

fn crashChild(slave: posix.fd_t, how: anytype) !void {
    // Neither a core file nor a stack trace belongs in the test's output.
    try posix.setrlimit(.CORE, .{ .cur = 0, .max = 0 });
    const quiet = try posix.openat(linux.AT.FDCWD, "/dev/null", .{ .ACCMODE = .WRONLY }, 0);
    for ([_]posix.fd_t{ slave, slave, quiet }, 0..) |fd, to| _ = linux.dup2(fd, @intCast(to));
    var out_buf: [256]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(std.testing.io, &out_buf);
    var ed = try tui.Editor.init(std.testing.allocator, &out.interface, .{ .text = "> " });
    if (how != .bare) {
        ed.mouse(true);
        ed.term.options.focus = true;
        try ed.beginOutput();
        editor = &ed;
    }
    switch (how) {
        // Without the handlers, which would catch the abort that ends a
        // panic and restore the terminal only after the message.
        .panic, .bare => panic("on purpose", null),
        else => install(),
    }
    switch (how) {
        .panic, .bare => unreachable,
        .fault => @as(*allowzero volatile u8, @ptrFromInt(0)).* = 0,
        .sent => _ = linux.kill(linux.getpid(), .TRAP),
    }
}
