//! Single-threaded Linux terminal session. stdin and the writer (stdout) must
//! refer to the same tty. The caller owns the writer and the event loop.
const std = @import("std");
const platform = @import("platform");
const posix = platform.posix;
const linux = @import("platform").linux;
const terminal = @import("terminal.zig");
const events = @import("events.zig");
const frames = @import("frames.zig");
const Canvas = @import("canvas.zig").Canvas;
const Writer = std.Io.Writer;
const Allocator = std.mem.Allocator;

pub const Options = struct {
    alternate_screen: bool = false,
    hide_cursor: bool = false,
    bracketed_paste: bool = true,
    /// Clicks, drags and the wheel. While it's on the terminal's own wheel
    /// scrolling and drag selection don't work; see `lendMouse`.
    mouse: bool = false,
    /// With `mouse`, also reports moves with no button down.
    hover: bool = false,
    /// Focus reports; `trackFocus` can change it later.
    focus: bool = false,
    /// Ask once for the terminal's own background colour.
    background: bool = false,
};

pub const Session = struct {
    gpa: Allocator,
    w: *Writer,
    original: posix.termios,
    options: Options,
    input: ?terminal.Input = null,
    paste_on: bool = false,
    mouse_on: bool = false,
    link_pointer: bool = false,
    mouse_lent: bool = false,
    /// When a lent mouse comes back by itself.
    mouse_due: i64 = 0,
    focus_on: bool = false,
    /// What the terminal last reported, kept by whoever handles the events.
    /// Null until it says something, and plenty of terminals never do.
    focused: ?bool = null,
    /// The terminal's background, kept the same way.
    background: ?[3]u8 = null,
    background_asked: bool = false,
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
    /// A signal handler may be exiting, and a shell left with mouse
    /// reporting on fills with junk, so that goes straight to the tty.
    /// Focus reports would do the same each time it's clicked, and
    /// bracketed paste would wrap whatever is pasted next.
    pub fn restore(s: *const Session) void {
        if (frames.interrupted()) _ = linux.write(1, frames.end_mark, frames.end_mark.len);
        if (s.link_pointer) _ = linux.write(1, text_pointer, text_pointer.len);
        if (s.mouse_on) _ = linux.write(1, mouse_off, mouse_off.len);
        if (s.focus_on) _ = linux.write(1, focus_off, focus_off.len);
        if (s.paste_on) _ = linux.write(1, paste_off, paste_off.len);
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
        try s.enableMouse();
        try s.enableFocus();
        try s.askBackground();
    }

    const focus_off = "\x1b[?1004l";

    /// Ask for focus reports or stop them, right away when input is on.
    pub fn trackFocus(s: *Session, on: bool) !void {
        s.options.focus = on;
        if (!on) {
            s.disableFocus();
            s.focused = null;
        } else if (s.input != null or s.paste_on) try s.enableFocus();
    }

    fn enableFocus(s: *Session) !void {
        if (!s.options.focus or s.focus_on) return;
        try s.w.writeAll("\x1b[?1004h");
        try s.w.flush();
        s.focus_on = true;
    }

    fn disableFocus(s: *Session) void {
        if (!s.focus_on) return;
        s.w.writeAll(focus_off) catch {};
        s.w.flush() catch {};
        s.focus_on = false;
    }

    /// The answer, if one comes, is a `background` event. Input has to be
    /// raw by then, or the terminal would echo it.
    fn askBackground(s: *Session) !void {
        if (!s.options.background or s.background_asked) return;
        s.background_asked = true;
        s.decoder.awaiting_color = true;
        try s.w.writeAll("\x1b]11;?\x1b\\");
        try s.w.flush();
    }

    const text_pointer = "\x1b]22;text\x1b\\";

    /// OSC 22 changes the mouse shape, not the text insertion cursor.
    pub fn linkPointer(s: *Session, on: bool) !void {
        if (on == s.link_pointer or !s.mouse_on) return;
        try s.w.writeAll(if (on) "\x1b]22;pointer\x1b\\" else text_pointer);
        try s.w.flush();
        s.link_pointer = on;
    }

    const mouse_off = "\x1b[?1006l\x1b[?1003l\x1b[?1002l";

    /// Does nothing while the mouse is lent out.
    pub fn enableMouse(s: *Session) !void {
        if (!s.options.mouse or s.mouse_on or s.mouse_lent) return;
        try s.w.writeAll(if (s.options.hover) "\x1b[?1003h\x1b[?1006h" else "\x1b[?1002h\x1b[?1006h");
        try s.w.flush();
        s.mouse_on = true;
    }

    /// Stop reporting until `start` or `beginOutput` next runs.
    pub fn pauseMouse(s: *Session) void {
        if (!s.mouse_on) return;
        s.linkPointer(false) catch {};
        s.w.writeAll(mouse_off) catch {};
        s.w.flush() catch {};
        s.mouse_on = false;
    }

    /// Give the wheel and drag selection back to the terminal for `ms`, or
    /// until `reclaimMouse`. An inline interface does this when the user
    /// scrolls or selects, since scrollback is the terminal's to move
    /// through. The terminal reports nothing meanwhile, not even a click,
    /// so whoever waits for input should wait no longer than `mouseWait`.
    pub fn lendMouse(s: *Session, ms: i64) void {
        s.pauseMouse();
        s.mouse_lent = true;
        s.mouse_due = milliseconds() + ms;
    }

    /// Milliseconds until a lent mouse is due, null when it isn't lent.
    /// Takes it back once the time has come.
    pub fn mouseWait(s: *Session) !?i32 {
        if (!s.mouse_lent) return null;
        const left = s.mouse_due - milliseconds();
        if (left > 0) return @intCast(left);
        try s.reclaimMouse();
        return null;
    }

    pub fn reclaimMouse(s: *Session) !void {
        if (!s.mouse_lent) return;
        s.mouse_lent = false;
        try s.enableMouse();
    }

    const paste_off = "\x1b[?2004l";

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
        try s.enableMouse();
        try s.enableFocus();
        try s.askBackground();
        try s.w.flush();
    }

    /// Release input notifications and reporting modes, keeping typeahead.
    /// Teardown also turns bracketed paste back off, even when output mode
    /// had already released the input.
    pub fn stop(s: *Session) void {
        s.release(false);
    }

    /// Output mode keeps paste, the mouse and focus: input still arrives then.
    fn release(s: *Session, output: bool) void {
        if (!output) {
            s.pauseMouse();
            s.disableFocus();
        }
        if (s.input) |input| {
            input.deinit();
            s.input = null;
            const opts = s.options;
            if (opts.hide_cursor) s.w.writeAll("\x1b[?25h") catch {};
            if (opts.alternate_screen) s.w.writeAll("\x1b[?1049l") catch {};
            s.region.reset();
        }
        if (s.paste_on and !output) {
            s.w.writeAll(paste_off) catch {};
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
    var ts: linux.timespec = undefined;
    if (linux.clock_gettime(.MONOTONIC, &ts) != 0) unreachable;
    return ts.sec * 1000 + @divTrunc(ts.nsec, 1_000_000);
}
