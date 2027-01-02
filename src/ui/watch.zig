//! `cin watch`: a local page showing how roles get their models, what the
//! subagents do, and what `m.decide` answers, as it happens.
//!
//! Agents send small JSON datagrams to a socket in the state directory. With
//! nobody watching that send fails at once and is ignored, and nothing is
//! ever written to disk. The page can show task text, so its address carries
//! a random token and it listens on loopback only.

const std = @import("std");
const platform = @import("platform");
const posix = platform.posix;
const linux = platform.linux;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Trace = @import("../core/trace.zig");
const Settings = @import("../config/settings.zig").Settings;
const decide = @import("../tools/decide.zig");

const page = @embedFile("watch.html");
const max_event = 16 * 1024;
const max_history = 4000;
const poll_ms = 1000;

// -- Sending ------------------------------------------------------------

var fd: i32 = -1;
var address: linux.sockaddr.un = undefined;
var address_len: linux.socklen_t = 0;

fn socketAddress(path: []const u8) ?struct { linux.sockaddr.un, linux.socklen_t } {
    var un: linux.sockaddr.un = .{ .path = @splat(0) };
    if (path.len >= un.path.len) return null;
    @memcpy(un.path[0..path.len], path);
    return .{ un, @intCast(@offsetOf(linux.sockaddr.un, "path") + path.len + 1) };
}

fn dgram() ?i32 {
    const made = linux.socket(linux.AF.UNIX, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0);
    return if (linux.errno(made) == .SUCCESS) @intCast(made) else null;
}

/// Without this, `send` does nothing.
pub fn init(arena: Allocator, env: *const std.process.Environ.Map) void {
    const path = Trace.statePath(arena, env, "watch.sock") catch return;
    address, address_len = socketAddress(path) orelse return;
    fd = dgram() orelse return;
}

/// Reports one event about this process. It never blocks and never fails.
pub fn send(comptime name: []const u8, data: anytype) void {
    if (fd < 0) return;
    var buf: [max_event]u8 = undefined;
    var w = Io.Writer.fixed(&buf);
    w.print("{{\"ev\":\"" ++ name ++ "\",\"id\":{d},\"data\":", .{linux.getpid()}) catch return;
    std.json.Stringify.value(data, .{}, &w) catch return;
    w.writeByte('}') catch return;
    const bytes = w.buffered();
    _ = linux.sendto(fd, bytes.ptr, bytes.len, linux.MSG.NOSIGNAL | linux.MSG.DONTWAIT, @ptrCast(&address), address_len);
}

/// The start of a text, cut between characters.
pub fn clip(text: []const u8, max: usize) []const u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    var end = @min(trimmed.len, max);
    while (end > 0 and end < trimmed.len and trimmed[end] & 0xC0 == 0x80) end -= 1;
    return trimmed[0..end];
}

// -- Serving ------------------------------------------------------------

const Client = struct { fd: i32, streaming: bool = false };

const Server = struct {
    gpa: Allocator,
    io: Io,
    token: [32]u8,
    clients: std.ArrayList(Client) = .empty,
    history: std.ArrayList([]const u8) = .empty,
    /// Agents that started and haven't ended. One that's killed can't say so.
    running: std.ArrayList(i64) = .empty,

    fn drop(s: *Server, i: usize) void {
        _ = linux.close(s.clients.items[i].fd);
        _ = s.clients.swapRemove(i);
    }

    fn publish(s: *Server, event: []const u8) !void {
        const line = try std.fmt.allocPrint(s.gpa, "data: {{\"at\":{d},\"event\":{s}}}\n\n", .{ Io.Clock.real.now(s.io).toMilliseconds(), event });
        if (s.history.items.len >= max_history) {
            for (s.history.items[0 .. max_history / 4]) |old| s.gpa.free(old);
            try s.history.replaceRange(s.gpa, 0, max_history / 4, &.{});
        }
        try s.history.append(s.gpa, line);
        var i: usize = s.clients.items.len;
        while (i > 0) {
            i -= 1;
            const client = s.clients.items[i];
            if (client.streaming and !writeAll(client.fd, line)) s.drop(i);
        }
    }

    fn receive(s: *Server, text: []const u8) !void {
        var arena: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena.deinit();
        // It goes to the page as is, so it has to be one line of real JSON.
        if (std.mem.findAny(u8, text, "\r\n") != null) return;
        const event = std.json.parseFromSliceLeaky(struct { ev: []const u8, id: i64 }, arena.allocator(), text, .{ .ignore_unknown_fields = true }) catch return;
        const at = std.mem.findScalar(i64, s.running.items, event.id);
        if (std.mem.eql(u8, event.ev, "start") and at == null) try s.running.append(s.gpa, event.id);
        if (std.mem.eql(u8, event.ev, "end")) if (at) |i| {
            _ = s.running.swapRemove(i);
        };
        try s.publish(text);
    }

    fn reap(s: *Server) !void {
        var i: usize = s.running.items.len;
        while (i > 0) {
            i -= 1;
            var buf: [64]u8 = undefined;
            const pid = std.math.cast(i32, s.running.items[i]) orelse 0;
            // Signal 0 only asks. Another user's process answers EPERM.
            if (pid <= 0 or linux.errno(linux.kill(pid, @fromBackingInt(0))) == .SRCH) {
                const gone = std.fmt.bufPrint(&buf, "{{\"ev\":\"gone\",\"id\":{d}}}", .{s.running.items[i]}) catch continue;
                _ = s.running.swapRemove(i);
                try s.publish(gone);
            }
        }
    }

    /// Returns whether to keep the connection.
    fn answer(s: *Server, client: *Client) bool {
        var buf: [8192]u8 = undefined;
        const n = linux.read(client.fd, &buf, buf.len);
        if (linux.errno(n) != .SUCCESS or n == 0 or client.streaming) return false;
        var words = std.mem.tokenizeScalar(u8, buf[0 .. std.mem.findScalar(u8, buf[0..n], '\r') orelse n], ' ');
        const get = std.mem.eql(u8, words.next() orelse "", "GET");
        const target = words.next() orelse "";
        const known = get and target.len > s.token.len + 1 and target[0] == '/' and
            std.mem.eql(u8, target[1..][0..s.token.len], &s.token);
        const rest = if (known) target[s.token.len + 1 ..] else "";
        if (std.mem.eql(u8, rest, "/")) {
            var head: [512]u8 = undefined;
            const text = std.fmt.bufPrint(&head, "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: {d}\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nX-Frame-Options: DENY\r\nContent-Security-Policy: default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; connect-src 'self'; img-src data:\r\nConnection: close\r\n\r\n", .{page.len}) catch unreachable;
            _ = writeAll(client.fd, text) and writeAll(client.fd, page);
            return false;
        }
        if (std.mem.eql(u8, rest, "/events")) {
            if (!writeAll(client.fd, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-store\r\nConnection: close\r\n\r\nretry: 1000\nevent: hello\ndata: {}\n\n")) return false;
            for (s.history.items) |line| if (!writeAll(client.fd, line)) return false;
            client.streaming = true;
            return true;
        }
        _ = writeAll(client.fd, "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
        return false;
    }
};

/// The socket has a send timeout, so a stalled tab is dropped, not waited on.
fn writeAll(to: i32, bytes: []const u8) bool {
    var sent: usize = 0;
    while (sent < bytes.len) {
        const n = linux.sendto(to, bytes[sent..].ptr, bytes.len - sent, linux.MSG.NOSIGNAL, null, 0);
        if (linux.errno(n) != .SUCCESS or n == 0) return false;
        sent += n;
    }
    return true;
}

fn openBrowser(arena: Allocator, io: Io, url: []const u8) ?linux.pid_t {
    const argv = @import("../core/optional_tool.zig").argv(arena, io, platform.open_argv ++ [_][]const u8{url}) catch return null;
    const child = std.process.spawn(io, .{ .argv = argv, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore }) catch return null;
    return platform.fdOfHandle(child.id);
}

pub fn run(gpa: Allocator, arena: Allocator, io: Io, saved: *const Settings, open: bool, out: *Io.Writer, err: *Io.Writer) !u8 {
    if (platform.is_windows) {
        try err.writeAll("cinnamon: cin watch isn't available on Windows yet\n");
        try err.flush();
        return 1;
    }
    const path = Trace.statePath(arena, saved.env, "watch.sock") catch {
        try err.writeAll("cinnamon: no state directory; set HOME or an absolute XDG_STATE_HOME\n");
        try err.flush();
        return 1;
    };
    const un, const len = socketAddress(path) orelse {
        try err.print("cinnamon: {s} is too long for a socket path\n", .{path});
        try err.flush();
        return 1;
    };
    try Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(path).?);
    const inbox = dgram() orelse return error.SocketFailed;
    if (linux.errno(linux.connect(inbox, @ptrCast(&un), len)) == .SUCCESS) {
        try err.writeAll("cinnamon: another cin watch is already running; use its page or stop it first\n");
        try err.flush();
        return 1;
    }
    // Whatever is there was left behind by a watcher that stopped.
    Io.Dir.cwd().deleteFile(io, path) catch {};
    if (linux.errno(linux.bind(inbox, @ptrCast(&un), len)) != .SUCCESS) {
        try err.print("cinnamon: can't listen on {s}\n", .{path});
        try err.flush();
        return 1;
    }
    _ = linux.chmod(@ptrCast(&un.path), 0o600);

    var loopback = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try loopback.listen(io, .{});
    var id: [16]u8 = undefined;
    io.random(&id);
    var s: Server = .{ .gpa = gpa, .io = io, .token = std.fmt.bytesToHex(id, .lower) };
    const url = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}/{s}/", .{ listener.socket.address.getPort(), s.token });
    try out.print("Watching at {s}\nRun cin in another terminal. Ctrl-C stops watching.\n", .{url});
    try out.flush();
    var opener = if (open) openBrowser(arena, io, url) else null;

    var fds: std.ArrayList(posix.pollfd) = .empty;
    defer fds.deinit(gpa);
    var checked: i64 = 0;
    var decider: ?[]const u8 = null;
    while (true) {
        const now = Io.Clock.awake.now(io).toMilliseconds();
        if (checked == 0 or now - checked > 3000) {
            checked = now;
            const name: []const u8 = if (decide.resolve(saved)) |target| @tagName(target.host) else "";
            if (decider == null or !std.mem.eql(u8, decider.?, name)) {
                decider = name;
                var buf: [96]u8 = undefined;
                try s.publish(try std.fmt.bufPrint(&buf, "{{\"ev\":\"decider\",\"id\":0,\"data\":\"{s}\"}}", .{name}));
            }
        }
        // xdg-open can stay up as long as the browser does. Reap only
        // our opener, and never block the event loop waiting for it.
        if (opener) |pid| {
            var status: i32 = undefined;
            const rc = linux.waitpid(pid, &status, linux.W.NOHANG);
            if (rc != 0 and linux.errno(rc) != .INTR) opener = null;
        }
        try s.reap();
        fds.clearRetainingCapacity();
        try fds.append(gpa, .{ .fd = inbox, .events = posix.POLL.IN, .revents = 0 });
        try fds.append(gpa, .{ .fd = platform.fdOfHandle(listener.socket.handle), .events = posix.POLL.IN, .revents = 0 });
        for (s.clients.items) |client| try fds.append(gpa, .{ .fd = client.fd, .events = posix.POLL.IN, .revents = 0 });
        if (try posix.poll(fds.items, poll_ms) == 0) continue;
        // Backwards, since dropping one moves the last into its place.
        var i = s.clients.items.len;
        while (i > 0) {
            i -= 1;
            if (fds.items[i + 2].revents != 0 and !s.answer(&s.clients.items[i])) s.drop(i);
        }
        if (fds.items[0].revents != 0) while (true) {
            var buf: [max_event]u8 = undefined;
            const n = linux.read(inbox, &buf, buf.len);
            if (linux.errno(n) != .SUCCESS) break;
            try s.receive(buf[0..n]);
        };
        if (fds.items[1].revents != 0) {
            const stream = listener.accept(io) catch continue;
            const wait: linux.timeval = .{ .sec = 1, .usec = 0 };
            _ = linux.setsockopt(platform.fdOfHandle(stream.socket.handle), linux.SOL.SOCKET, linux.SO.SNDTIMEO, @ptrCast(&wait), @sizeOf(linux.timeval));
            if (s.clients.items.len >= 64) s.drop(0);
            try s.clients.append(gpa, .{ .fd = platform.fdOfHandle(stream.socket.handle) });
        }
    }
}

test "clipping keeps whole characters, and sending without a watcher is harmless" {
    try std.testing.expectEqualStrings("a", clip(" aé ", 2));
    try std.testing.expectEqualStrings("aé", clip(" aé ", 3));
    send("start", .{ .role = "x" });
    try std.testing.expect(socketAddress("/x/watch.sock") != null);
}
