//! A time limit for a worker that blocks in the standard library, which
//! retries reads on EINTR. The first alarm shuts the live socket down, so
//! the read ends and the caller can still tell the server. The second ends
//! the process, wherever it's stuck.

const std = @import("std");
const platform = @import("platform");
const posix = platform.posix;
const linux = @import("platform").linux;

var fired: std.atomic.Value(bool) = .init(false);
var socket: std.atomic.Value(i32) = .init(-1);
const grace_ms = 500;

pub fn start(ms: u64) void {
    fired.store(false, .seq_cst);
    const act: posix.Sigaction = .{ .handler = .{ .handler = handler }, .mask = posix.sigemptyset(), .flags = 0 };
    posix.sigaction(.ALRM, &act, null);
    arm(ms);
}

pub fn stop() void {
    arm(0);
}

pub fn passed() bool {
    return fired.load(.seq_cst);
}

/// The socket to shut down when time runs out. Returns the one before.
pub fn watch(fd: i32) i32 {
    const before = socket.swap(fd, .seq_cst);
    // It may have run out while connecting.
    if (passed() and fd >= 0) _ = linux.shutdown(fd, linux.SHUT.RDWR);
    return before;
}

/// Time for one last request after the limit.
pub fn extend() void {
    socket.store(-1, .seq_cst);
    fired.store(false, .seq_cst);
    arm(grace_ms);
}

fn arm(ms: u64) void {
    // The kernel takes microseconds here, whatever the field is called.
    const value: linux.itimerspec = .{
        .it_interval = .{ .sec = 0, .nsec = 0 },
        .it_value = .{ .sec = @intCast(ms / 1000), .nsec = @intCast(ms % 1000 * 1000) },
    };
    _ = linux.setitimer(@backingInt(linux.ITIMER.REAL), &value, null);
}

fn handler(_: posix.SIG) callconv(.c) void {
    if (fired.swap(true, .seq_cst)) {
        const text = "error: the MCP server timed out\n";
        _ = linux.write(2, text, text.len);
        linux.exit_group(1);
    }
    const fd = socket.load(.seq_cst);
    if (fd >= 0) _ = linux.shutdown(fd, linux.SHUT.RDWR);
    arm(grace_ms);
}
