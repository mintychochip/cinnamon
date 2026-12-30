//! Ctrl-C handling. std retries reads on EINTR, so a flag alone cannot unblock
//! a turn: the handler shuts the live socket down and kills the live child's
//! process group. Everything it calls is async-signal-safe.

const std = @import("std");
const linux = std.os.linux;
const tui = @import("tui");
const posix = std.posix;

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
}

fn handler(_: posix.SIG) callconv(.c) void {
    // A Ctrl-C after Esc is still the first one, not a request to exit.
    const again = flag.swap(true, .seq_cst) and !by_key;
    by_key = false;
    killChild();
    const idle_now = idle.load(.seq_cst);
    if (again and !idle_now and quicklyAgain()) {
        if (editor) |ed| ed.restore();
        linux.exit_group(130);
    }
    if (idle_now or again) {
        if (editor) |ed| ed.restore();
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
