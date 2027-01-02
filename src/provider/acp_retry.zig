//! Stall detection, non-blocking pipe writes, and transient error
//! classification shared by external client harnesses (`agy_acp`, `vibe_acp`,
//! headless `antigravity`, and `muse`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const platform = @import("platform");
const posix = platform.posix;
const tui = @import("tui");
const interrupt = @import("../core/interrupt.zig");
const Output = @import("../ui/output.zig").Output;

/// Default silence watchdog for ACP / external client turns when
/// `SAIREN_STALL_MS` is not explicitly set. Unlike buffered HTTP gateways,
/// ACP clients stream thought/text/tool updates incrementally, so 90s of
/// total silence while waiting on the model indicates a wedged request.
pub const default_stall_ms: u32 = 90_000;

/// Maximum wait for fast setup RPCs (`initialize`, `session/new`,
/// `session/resume`, `session/load`, `session/set_config_option`).
pub const rpc_timeout_ms: u32 = 30_000;

/// Maximum brief grace after sending `session/cancel` on a stall before
/// tearing down the stuck subprocess.
pub const stall_cancel_ms: i64 = 500;

const poll_ms = 50;

/// Effective timeout for an ACP setup RPC given the configured stall timeout.
/// `0` disables the watchdog completely, matching `SAIREN_STALL_MS=0`.
pub fn setupTimeoutMs(stall_ms: u32) u32 {
    if (stall_ms == 0) return 0;
    return @min(stall_ms, rpc_timeout_ms);
}

/// Bounded grace wait after sending `session/cancel` during a stall so fast
/// test timeouts don't sit through a long shutdown window.
pub fn cancelGraceMs(deadline_ms: u32) i64 {
    if (deadline_ms == 0) return stall_cancel_ms;
    return @min(stall_cancel_ms, @max(@as(i64, 100), @divTrunc(@as(i64, deadline_ms), 4)));
}

pub const SendStatus = enum { ok, closed, stalled };

pub const PollHook = struct {
    ctx: *anyopaque,
    tick: *const fn (*anyopaque) void,
};

/// Writes `message` to an ACP child's stdin in pipe-safe chunks while
/// draining its stdout into `line_buf`, keeping the composer responsive,
/// checking interrupts, and enforcing `deadline_ms` (0 disables).
///
/// Interleaving `POLL.OUT` and `POLL.IN` avoids two-pipe deadlocks when a
/// large prompt (such as one with base64 images) exceeds the OS pipe buffer.
pub fn sendPipe(
    gpa: Allocator,
    io: Io,
    child: *std.process.Child,
    line_buf: *std.ArrayList(u8),
    out: *Output,
    message: []const u8,
    deadline_ms: u32,
    check_interrupt: bool,
    hook: ?PollHook,
) !SendStatus {
    const stdin_file = child.stdin orelse return .closed;
    const stdout_file = child.stdout orelse return .closed;
    const in_fd = platform.fdOfHandle(stdin_file.handle);
    const out_fd = platform.fdOfHandle(stdout_file.handle);
    // PIPE_BUF guarantees a write up to this size won't block after POLL.OUT.
    const chunk_max: usize = if (platform.is_macos) 512 else 4096;
    var sent: usize = 0;
    var last_activity = tui.session.milliseconds();
    while (sent < message.len) {
        if (check_interrupt and interrupt.requested()) return error.Interrupted;
        var fds = [_]posix.pollfd{
            .{ .fd = out_fd, .events = posix.POLL.IN, .revents = 0 },
            .{ .fd = in_fd, .events = posix.POLL.OUT, .revents = 0 },
            undefined, // composer slot filled by out.poll
        };
        if (out.composer != null)
            try out.poll(&fds, poll_ms)
        else
            _ = try posix.poll(fds[0..2], poll_ms);
        if (hook) |h| h.tick(h.ctx);
        const now = tui.session.milliseconds();
        if (fds[0].revents & posix.POLL.IN != 0) {
            var buf: [16 * 1024]u8 = undefined;
            const n = posix.read(out_fd, &buf) catch return .closed;
            if (n == 0) return .closed;
            try line_buf.appendSlice(gpa, buf[0..n]);
            last_activity = now;
        } else if (fds[0].revents & (posix.POLL.HUP | posix.POLL.ERR | posix.POLL.NVAL) != 0) {
            return .closed;
        }
        if (fds[1].revents & (posix.POLL.ERR | posix.POLL.HUP | posix.POLL.NVAL) != 0) {
            return .closed;
        }
        if (fds[1].revents & posix.POLL.OUT != 0) {
            const end = @min(message.len, sent + chunk_max);
            stdin_file.writeStreamingAll(io, message[sent..end]) catch return .closed;
            sent = end;
            last_activity = now;
            continue;
        }
        if (deadline_ms != 0 and now - last_activity > deadline_ms) return .stalled;
    }
    return .ok;
}

/// Classifies an ACP JSON-RPC error as transient (returning a short static
/// label for the retry footer) or permanent (`null`).
pub fn classifyError(code: i64, message: []const u8) ?[]const u8 {
    // Protocol/auth/missing-session codes are never transient.
    if (code == -32000 or code == -32002 or code == -32700 or code == -32600 or code == -32601 or code == -32602)
        return null;
    if (containsAnyFold(message, &.{
        "insufficient_quota",
        "weekly limit",
        "quota exceeded",
        "daily limit",
        "plan limit",
        "billing",
        "not signed in",
        "unauthorized",
        "unauthenticated",
        "authentication",
        "permission denied",
        "forbidden",
        "not recognized",
        "unknown model",
        "invalid model",
        "context length",
        "context window",
        "too many tokens",
        "401",
        "403",
        "404",
    })) return null;

    if (containsAnyFold(message, &.{
        "429",
        "rate limit",
        "rate_limit",
        "too many requests",
        "resource_exhausted",
        "resource exhausted",
    })) return "Rate limited";

    if (containsAnyFold(message, &.{
        "500",
        "502",
        "503",
        "504",
        "529",
        "overloaded",
        "temporarily unavailable",
        "service unavailable",
        "unavailable",
        "bad gateway",
        "gateway timeout",
        "capacity",
    })) return "Provider overloaded";

    if (containsAnyFold(message, &.{
        "timed out",
        "timeout",
        "deadline exceeded",
        "deadline_exceeded",
    })) return "ACP timed out";

    if (containsAnyFold(message, &.{
        "connection reset",
        "connection closed",
        "connection refused",
        "econnreset",
        "econnrefused",
        "broken pipe",
        "socket hang up",
        "unexpected eof",
        "stream ended",
        "network error",
        "transport error",
        "internal error",
    })) return "ACP connection error";

    return null;
}

/// Extracts an optional `retry after Ns` / `retry-after: N` hint from an
/// error message in milliseconds, bounded to 10 minutes.
pub fn retryAfterMs(message: []const u8) ?u64 {
    const markers = [_][]const u8{ "retry-after:", "retry after ", "retry in " };
    for (markers) |marker| {
        const at = findFold(message, marker) orelse continue;
        const rest = std.mem.trimStart(u8, message[at + marker.len ..], " \t");
        var end: usize = 0;
        while (end < rest.len and std.ascii.isDigit(rest[end])) end += 1;
        if (end == 0) continue;
        const value = std.fmt.parseInt(u64, rest[0..end], 10) catch continue;
        const suffix = rest[end..];
        const ms = if (startsWithFold(suffix, "ms")) value else value *| 1000;
        if (ms > 0 and ms <= 600_000) return ms;
    }
    return null;
}

fn containsAnyFold(haystack: []const u8, needles: []const []const u8) bool {
    for (needles) |needle| if (findFold(haystack, needle) != null) return true;
    return false;
}

fn findFold(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0 or needle.len > haystack.len) return null;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return i;
    }
    return null;
}

fn startsWithFold(text: []const u8, prefix: []const u8) bool {
    return text.len >= prefix.len and std.ascii.eqlIgnoreCase(text[0..prefix.len], prefix);
}

const testing = std.testing;

test "setupTimeoutMs caps setup RPCs and honors zero disable" {
    try testing.expectEqual(@as(u32, 0), setupTimeoutMs(0));
    try testing.expectEqual(@as(u32, 1500), setupTimeoutMs(1500));
    try testing.expectEqual(rpc_timeout_ms, setupTimeoutMs(default_stall_ms));
    try testing.expectEqual(rpc_timeout_ms, setupTimeoutMs(300_000));
}

test "classifyError distinguishes transient ACP failures from permanent refusals" {
    try testing.expectEqualStrings("Rate limited", classifyError(-32603, "HTTP 429 Too Many Requests").?);
    try testing.expectEqualStrings("Rate limited", classifyError(0, "RESOURCE_EXHAUSTED: try again later").?);
    try testing.expectEqualStrings("Provider overloaded", classifyError(-32603, "503 Service Unavailable").?);
    try testing.expectEqualStrings("Provider overloaded", classifyError(0, "Model is overloaded right now").?);
    try testing.expectEqualStrings("ACP timed out", classifyError(-32603, "request timed out upstream").?);
    try testing.expectEqualStrings("ACP connection error", classifyError(-32603, "connection reset by peer").?);

    // Permanent errors must not be retried.
    try testing.expect(classifyError(-32000, "429 auth required") == null);
    try testing.expect(classifyError(-32002, "session not found") == null);
    try testing.expect(classifyError(-32602, "invalid params: timeout") == null);
    try testing.expect(classifyError(-32603, "weekly limit reached") == null);
    try testing.expect(classifyError(-32603, "insufficient_quota: 429") == null);
    try testing.expect(classifyError(-32603, "model nope is not recognized") == null);
    try testing.expect(classifyError(-32603, "401 Unauthorized") == null);
    try testing.expect(classifyError(-32603, "context window exceeded") == null);
}

test "retryAfterMs parses seconds and millisecond hints" {
    try testing.expectEqual(@as(?u64, 5000), retryAfterMs("HTTP 429 (retry after 5s)"));
    try testing.expectEqual(@as(?u64, 3000), retryAfterMs("Rate limited; Retry-After: 3"));
    try testing.expectEqual(@as(?u64, 750), retryAfterMs("busy, retry in 750ms"));
    try testing.expectEqual(@as(?u64, null), retryAfterMs("overloaded without delay"));
}
