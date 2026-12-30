//! Single-threaded Linux terminal session. stdin and the writer (stdout) must
//! refer to the same tty. The caller owns the writer and the event loop.
const std = @import("std");
const posix = std.posix;
const terminal = @import("terminal.zig");
const events = @import("events.zig");
const Canvas = @import("canvas.zig").Canvas;
const Writer = std.Io.Writer;
const Allocator = std.mem.Allocator;

pub const Options = struct {
    alternate_screen: bool = false,
    hide_cursor: bool = false,
    bracketed_paste: bool = true,
    mouse: bool = false,
    focus: bool = false,
};

pub const Session = struct {
    gpa: Allocator,
    w: *Writer,
    original: posix.termios,
    options: Options,
    input: ?terminal.Input = null,
    paste_on: bool = false,
    decoder: events.Decoder = .{},
    bytes: [4096]u8 = undefined,
    head: usize = 0,
    tail: usize = 0,
    escape_at: ?i64 = null,
    /// `next` times out early once this is readable, and says so in `woken`.
    wake: posix.fd_t = -1,
    woken: bool = false,
    region: terminal.Region,

    /// Enters raw input mode. Pair with `defer session.deinit()` even if a
    /// later draw or read fails. Don't nest sessions on the same tty.
    pub fn init(gpa: Allocator, w: *Writer, options: Options) !Session {
        var s = try capture(gpa, w, options);
        errdefer s.deinit();
        try s.start();
        return s;
    }

    pub fn capture(gpa: Allocator, w: *Writer, options: Options) !Session {
        return .{ .gpa = gpa, .w = w, .options = options, .original = try posix.tcgetattr(0), .region = .init(gpa) };
    }

    pub fn deinit(s: *Session) void {
        s.stop();
        s.restore();
        s.decoder.deinit(s.gpa);
        s.region.deinit();
    }

    /// Restore termios without allocating or touching a buffered writer.
    pub fn restore(s: *const Session) void {
        posix.tcsetattr(0, .NOW, s.original) catch {};
    }

    fn mode(s: *Session, signals: bool) !void {
        var t = s.original;
        t.lflag.ICANON = false;
        t.lflag.ECHO = false;
        t.lflag.IEXTEN = false;
        t.lflag.ISIG = signals;
        t.iflag.ICRNL = false;
        t.iflag.IXON = false;
        t.cc[@backingInt(posix.V.MIN)] = 1;
        t.cc[@backingInt(posix.V.TIME)] = 0;
        t.cc[@backingInt(posix.V.SUSP)] = 0;
        t.cc[@backingInt(posix.V.QUIT)] = 0;
        try posix.tcsetattr(0, .DRAIN, t);
    }

    /// Let Ctrl-C signal the application during work, without echoing
    /// typeahead or leaving SIGWINCH blocked in subprocesses. Bracketed
    /// paste stays on, though: a multi-line paste during output must
    /// arrive as one draft, not as keys whose first newline submits.
    pub fn beginOutput(s: *Session) !void {
        s.release(true);
        try s.mode(true);
        try s.enablePaste();
    }

    fn enablePaste(s: *Session) !void {
        if (!s.options.bracketed_paste or s.paste_on) return;
        try s.w.writeAll("\x1b[?2004h");
        try s.w.flush();
        s.paste_on = true;
    }

    pub fn start(s: *Session) !void {
        if (s.input != null) return;
        s.input = try terminal.Input.init();
        errdefer {
            s.stop();
            s.restore();
        }
        try s.mode(false);
        const opts = s.options;
        if (opts.alternate_screen) try s.w.writeAll("\x1b[?1049h\x1b[H");
        if (opts.hide_cursor) try s.w.writeAll("\x1b[?25l");
        try s.enablePaste();
        if (opts.mouse) try s.w.writeAll("\x1b[?1002h\x1b[?1006h");
        if (opts.focus) try s.w.writeAll("\x1b[?1004h");
        try s.w.flush();
    }

    /// Release input notifications and reporting modes, keeping typeahead.
    /// Teardown also turns bracketed paste back off, even when output mode
    /// had already released the input.
    pub fn stop(s: *Session) void {
        s.release(false);
    }

    fn release(s: *Session, keep_paste: bool) void {
        if (s.input) |input| {
            input.deinit();
            s.input = null;
            const opts = s.options;
            if (opts.focus) s.w.writeAll("\x1b[?1004l") catch {};
            if (opts.mouse) s.w.writeAll("\x1b[?1006l\x1b[?1002l") catch {};
            if (opts.hide_cursor) s.w.writeAll("\x1b[?25h") catch {};
            if (opts.alternate_screen) s.w.writeAll("\x1b[?1049l") catch {};
            s.region.reset();
        }
        if (s.paste_on and !keep_paste) {
            s.w.writeAll("\x1b[?2004l") catch {};
            s.paste_on = false;
        }
        s.w.flush() catch {};
    }

    pub fn buffered(s: *const Session) bool {
        return s.head != s.tail;
    }

    /// -1 waits indefinitely; 0 polls. A short timeout doesn't turn a split
    /// escape sequence into an Escape key. Paste storage lasts until next().
    pub fn next(s: *Session, timeout_ms: i32) !events.Event {
        const deadline = if (timeout_ms > 0) milliseconds() + timeout_ms else 0;
        while (true) {
            while (s.buffered()) {
                const b = s.bytes[s.head];
                s.head += 1;
                if (try s.decoder.feed(s.gpa, b)) |event| {
                    s.escape_at = null;
                    return event;
                }
            }
            const pending = s.decoder.pendingEscape();
            const now = if (pending or timeout_ms > 0) milliseconds() else 0;
            var wait_ms = if (timeout_ms > 0) @as(i32, @intCast(@max(0, deadline - now))) else timeout_ms;
            if (pending) {
                if (s.escape_at == null) s.escape_at = now;
                const remaining: i32 = @intCast(@max(0, s.escape_at.? + 50 - now));
                if (wait_ms < 0 or wait_ms > remaining) wait_ms = remaining;
            } else s.escape_at = null;
            const input = s.input orelse return error.SessionInactive;
            switch (try input.wait(wait_ms, s.wake)) {
                .wake => {
                    s.woken = true;
                    return .timeout;
                },
                .resize => return .{ .resize = terminal.size() },
                .timeout => {
                    if (s.escape_at) |t| {
                        if (milliseconds() - t >= 50) {
                            s.escape_at = null;
                            if (s.decoder.expire()) |event| return event;
                            continue;
                        }
                    }
                    return .timeout;
                },
                .key => {
                    s.head = 0;
                    s.tail = posix.read(0, &s.bytes) catch |err| switch (err) {
                        error.InputOutput => return .eof,
                        else => |other| return other,
                    };
                    if (s.tail == 0) return .eof;
                },
            }
        }
    }

    pub fn clear(s: *Session) !void {
        try s.clearAt(terminal.size());
    }

    /// Clear for a size the caller already took, so a test standing one
    /// in for the terminal doesn't get bypassed. Erasing first keeps the
    /// live rows — padding included — out of scrollback on terminals
    /// that save the screen a `2J` clears, at least when the rows are
    /// still reachable by counting. The cursor lands at the top, so the
    /// insertion point spans the whole screen.
    pub fn clearAt(s: *Session, screen: terminal.Size) !void {
        try s.region.erase(s.w);
        try s.w.writeAll("\x1b[H\x1b[2J");
        s.region.reset();
        s.region.anchorAt(screen.rows, screen.rows);
    }

    /// Present a viewport-sized canvas, or a shorter inline region. After
    /// terminal reflow call clear() before presenting the resized frame.
    pub fn present(s: *Session, canvas: *const Canvas, cursor: terminal.Position) !void {
        try canvas.write(s.region.begin());
        try s.region.present(s.w, cursor);
    }
};

pub fn milliseconds() i64 {
    var ts: std.os.linux.timespec = undefined;
    if (std.os.linux.clock_gettime(.MONOTONIC, &ts) != 0) unreachable;
    return ts.sec * 1000 + @divTrunc(ts.nsec, 1_000_000);
}
