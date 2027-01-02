//! One small process per server and script, which keeps the server alive
//! between that script's `m.mcp` calls, m.parallel's included.
//!
//! The first call binds a private abstract socket and forks the broker; the
//! rest connect to it. The broker leads its own session, so whatever ends
//! the script (its last line, a timeout or Ctrl-C) leaves the broker able to
//! notice through a pidfd and stop the server properly. A guard above it
//! waits for its end, so even a killed broker leaves nothing. A stdio server lives
//! under the broker and answers every caller through it. An HTTP server is
//! called directly, and only its session is kept here.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Env = std.process.Environ.Map;
const Str = []const u8;
const platform = @import("platform");
const linux = platform.linux;
const posix = platform.posix;
const config = @import("config.zig");
const wire = @import("wire.zig");
const http = @import("http.zig");
const memguard = @import("../memguard.zig");
const tools = @import("../tools.zig");
const term = @import("../term.zig");

const nowMs = wire.nowMs;
const connect_ms = 5000;
const retry_ms = 5;
/// How long a server gets to leave once its input closes, and again after
/// SIGTERM, before it's killed.
const exit_ms = 1000;
/// How long to wait for the status of one that closed its output.
const reap_ms = 200;
const http_end_s = 3;
const max_stderr = 4096;
const max_noise = 200;
const max_clients = 256;
/// Reads of a dead server's last output, which its children could go on with.
const max_last_reads = 64;
const read_bytes = 64 * 1024;

// -- Caller's side --------------------------------------------------------

/// A connection to the broker `owner`'s script has for this server, started
/// if there is none. `owner` is the process whose end stops the server, and
/// `until` when the call is out of time.
pub fn connect(gpa: Allocator, arena: Allocator, io: Io, env: *const Env, owner: i32, server: *const config.Server, until: i64) !posix.fd_t {
    // This relies on abstract sockets, namespaces and a subreaper.
    if (platform.is_macos or platform.is_windows) return error.Unsupported;
    var address: linux.sockaddr.un = .{ .path = @splat(0) };
    const name = try std.fmt.bufPrint(address.path[1..], "sairen-mcp-{s}", .{try key(arena, io, owner, server)});
    const len: linux.socklen_t = @intCast(@offsetOf(linux.sockaddr.un, "path") + 1 + name.len);
    const deadline = @min(nowMs() + connect_ms, until);
    while (nowMs() < deadline) {
        const fd = try socket();
        switch (posix.errno(linux.connect(fd, &address, len))) {
            .SUCCESS => {
                // Anyone in this network namespace could have taken an
                // abstract name first. One that just ended can't be told
                // from that, so it's tried again.
                const known = ours(io, fd) catch null;
                if (known == true) return fd;
                _ = linux.close(fd);
                if (known == false) return error.UntrustedBroker;
            },
            .CONNREFUSED => {
                _ = linux.close(fd);
                const listener = try socket();
                defer _ = linux.close(listener);
                // Whoever binds starts the broker, so there's only one.
                if (posix.errno(linux.bind(listener, @ptrCast(&address), len)) == .SUCCESS) {
                    try start(gpa, io, env, owner, server, listener);
                    continue;
                }
            },
            else => _ = linux.close(fd),
        }
        try io.sleep(.fromMilliseconds(retry_ms), .awake);
    }
    return error.Unreachable;
}

fn socket() !posix.fd_t {
    const rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
    return if (posix.errno(rc) == .SUCCESS) @intCast(rc) else error.NoSocket;
}

/// Whether the other end is this user's and in this sandbox. Abstract sockets
/// follow the network namespace alone, which sandboxes often share.
fn ours(io: Io, fd: posix.fd_t) !bool {
    var peer: extern struct { pid: i32, uid: u32, gid: u32 } = .{ .pid = 0, .uid = std.math.maxInt(u32), .gid = 0 };
    var len: linux.socklen_t = @sizeOf(@TypeOf(peer));
    if (posix.errno(linux.getsockopt(fd, linux.SOL.SOCKET, linux.SO.PEERCRED, @ptrCast(&peer), &len)) != .SUCCESS) return false;
    // One from a pid namespace that can't be seen from here has pid 0.
    if (peer.uid != linux.getuid() or peer.pid <= 0) return false;
    inline for (.{ "pid", "user", "mnt" }) |space| {
        var path: [64]u8 = undefined;
        var mine: [64]u8 = undefined;
        var theirs: [64]u8 = undefined;
        const own = mine[0..try Io.Dir.cwd().readLink(io, "/proc/self/ns/" ++ space, &mine)];
        const other = theirs[0..try Io.Dir.cwd().readLink(io, try std.fmt.bufPrint(&path, "/proc/{d}/ns/" ++ space, .{peer.pid}), &theirs)];
        if (!std.mem.eql(u8, own, other)) return false;
    }
    return true;
}

/// Names one run of one script, since a pid alone comes around again and
/// repeats between pid namespaces, which abstract sockets don't follow.
fn key(arena: Allocator, io: Io, owner: i32, server: *const config.Server) ![32]u8 {
    var hash: std.crypto.hash.sha2.Sha256 = .init(.{});
    var buf: [128]u8 = undefined;
    hash.update(buf[0..try Io.Dir.cwd().readLink(io, "/proc/self/ns/pid", &buf)]);
    const file = try Io.Dir.cwd().openFile(io, try std.fmt.allocPrint(arena, "/proc/{d}/stat", .{owner}), .{});
    defer file.close(io);
    var file_buf: [1024]u8 = undefined;
    var reader = file.readerStreaming(io, &file_buf);
    const stat = try reader.interface.allocRemaining(arena, .limited(tools.max_proc_stat));
    var fields = std.mem.tokenizeScalar(u8, stat[(std.mem.findScalarLast(u8, stat, ')') orelse return error.NoProcess) + 1 ..], ' ');
    // The start time is field 22, and the command name was the second.
    for (0..19) |_| _ = fields.next();
    hash.update(fields.next() orelse return error.NoProcess);
    hash.update(try std.fmt.allocPrint(arena, " {d} {d} {x} {s}", .{ linux.getuid(), owner, server.fingerprint, server.name }));
    var digest: [32]u8 = undefined;
    hash.final(&digest);
    return std.fmt.bytesToHex(digest[0..16].*, .lower);
}

fn start(gpa: Allocator, io: Io, env: *const Env, owner: i32, server: *const config.Server, listener: posix.fd_t) !void {
    const rc = linux.fork();
    if (posix.errno(rc) != .SUCCESS) return error.CantFork;
    if (rc != 0) {
        var status: i32 = 0;
        while (posix.errno(linux.waitpid(@intCast(rc), &status, 0)) == .INTR) {}
        return;
    }
    // Forked twice, so no process tree a timeout kills still reaches it.
    _ = linux.setsid();
    if (linux.fork() != 0) linux.exit_group(0);
    guard(gpa, io, env, owner, server, listener) catch {};
    linux.exit_group(0);
}

// -- Broker ---------------------------------------------------------------

const Call = struct {
    method: Str,
    params: Str,
    /// Null until it's sent.
    id: ?i64 = null,
    deadline: i64,
    /// What the caller's limit was in all, to name it.
    timeout_s: u32,
};

const Client = struct {
    /// Its own memory, freed when it leaves.
    arena: std.heap.ArenaAllocator,
    fd: posix.fd_t,
    in: std.ArrayList(u8) = .empty,
    out: std.ArrayList(u8) = .empty,
    sent: usize = 0,
    call: ?Call = null,
    /// Waiting to hear about the HTTP session.
    asking: bool = false,
    gone: bool = false,
};

const Child = struct {
    process: std.process.Child,
    pid: i32,
    /// Readable once the server ends, whoever still holds its pipes.
    pidfd: posix.fd_t,
    in: std.ArrayList(u8) = .empty,
    out: std.ArrayList(u8) = .empty,
    sent: usize = 0,
    /// Set once `initialize` is answered.
    ready: bool = false,

    fn deinit(c: *Child, gpa: Allocator) void {
        c.in.deinit(gpa);
        c.out.deinit(gpa);
        if (c.pidfd >= 0) _ = linux.close(c.pidfd);
        inline for (.{ "stdin", "stdout", "stderr" }) |name| if (@field(c.process, name)) |file| {
            _ = linux.close(platform.fdOfHandle(file.handle));
        };
    }
};

const Broker = struct {
    gpa: Allocator,
    io: Io,
    env: *const Env,
    server: *const config.Server,
    clients: std.ArrayList(*Client) = .empty,
    child: ?Child = null,
    next_id: i64 = 1,
    /// A server that was ready went away, and with it whatever it held.
    lost: bool = false,
    stderr: std.ArrayList(u8) = .empty,
    /// The start of the last line on stdout that wasn't a message.
    noise: [max_noise]u8 = undefined,
    noise_len: usize = 0,
    /// "SESSION\nVERSION" once an HTTP caller has initialized.
    session: ?[]u8 = null,
    initializing: ?*Client = null,
    /// Reset after each round of events.
    scratch: std.heap.ArenaAllocator,

    fn reply(b: *Broker, c: *Client, kind: u8, text: Str) !void {
        try c.out.appendSlice(b.gpa, &std.mem.toBytes(std.mem.nativeToLittle(u32, @intCast(text.len + 1))));
        try c.out.append(b.gpa, kind);
        try c.out.appendSlice(b.gpa, text);
    }

    // Requests --------------------------------------------------------------

    fn receive(b: *Broker, c: *Client) !void {
        if (!try fill(b.gpa, c.fd, &c.in)) c.gone = true;
        while (c.in.items.len >= 4) {
            const len = std.mem.readInt(u32, c.in.items[0..4], .little);
            if (len > wire.max_message) {
                c.gone = true;
                return;
            }
            if (c.in.items.len < 4 + len) return;
            try b.accept(c, c.in.items[4..][0..len]);
            try c.in.replaceRange(b.gpa, 0, 4 + len, &.{});
        }
    }

    fn accept(b: *Broker, c: *Client, body: Str) !void {
        var lines = std.mem.splitScalar(u8, body, '\n');
        const verb = lines.next().?;
        if (std.mem.eql(u8, verb, "call")) {
            const left_ms = std.fmt.parseInt(u32, lines.next() orelse "", 10) catch return;
            const timeout_s = std.fmt.parseInt(u32, lines.next() orelse "", 10) catch return;
            _ = c.arena.reset(.free_all);
            const a = c.arena.allocator();
            c.call = .{
                .method = try a.dupe(u8, lines.next() orelse return),
                .params = try a.dupe(u8, lines.rest()),
                .deadline = nowMs() + left_ms,
                .timeout_s = timeout_s,
            };
            if (b.child == null) {
                if (b.lost) try b.reply(c, 'n', "it was started again, so anything it kept from earlier calls is gone");
                try b.spawn();
            }
            try b.send();
        } else if (std.mem.eql(u8, verb, "session")) {
            c.asking = true;
        } else if (std.mem.eql(u8, verb, "ready") and b.initializing == c) {
            b.session = try b.gpa.dupe(u8, lines.rest());
            b.initializing = null;
        } else if (std.mem.eql(u8, verb, "expired")) if (b.session) |old| {
            // Someone else may have replaced it already.
            if (std.mem.startsWith(u8, old, lines.rest())) {
                b.gpa.free(old);
                b.session = null;
            }
        };
    }

    /// One caller initializes the HTTP session and the rest wait for it.
    fn share(b: *Broker) !void {
        for (b.clients.items) |c| if (c.asking and !c.gone) {
            if (b.session) |session| {
                try b.reply(c, 's', session);
            } else if (b.initializing == null) {
                b.initializing = c;
                try b.reply(c, 'i', "");
            } else continue;
            c.asking = false;
        };
    }

    /// Sends every call that's still waiting, once the server is ready.
    fn send(b: *Broker) !void {
        const child = if (b.child) |*child| child else return;
        if (!child.ready) return;
        for (b.clients.items) |c| if (c.call) |*call| if (call.id == null and !c.gone) {
            call.id = b.next_id;
            b.next_id += 1;
            try b.say(try wire.request(b.scratch.allocator(), call.id.?, call.method, call.params));
        };
    }

    fn say(b: *Broker, message: Str) !void {
        const child = if (b.child) |*child| child else return;
        try child.out.appendSlice(b.gpa, message);
        try child.out.append(b.gpa, '\n');
    }

    fn cancel(b: *Broker, call: Call) !void {
        if (call.id) |id| try b.say(try wire.cancelled(b.scratch.allocator(), id));
    }

    fn expire(b: *Broker) !void {
        const now = nowMs();
        for (b.clients.items) |c| if (c.call) |call| if (now >= call.deadline) {
            try b.cancel(call);
            c.call = null;
            const what = if (call.id == null) "didn't finish starting within" else "didn't answer within";
            try b.reply(c, 'f', try b.explain(try std.fmt.allocPrint(b.scratch.allocator(), "{s} {d}s", .{ what, call.timeout_s })));
        };
    }

    // The server ------------------------------------------------------------

    fn spawn(b: *Broker) !void {
        const a = b.scratch.allocator();
        b.stderr.clearRetainingCapacity();
        b.noise_len = 0;
        // Its parent's place in the agent tree isn't the server's.
        const env = try term.cleanEnv(a, b.env);
        for (b.server.env) |pair| try env.put(pair.name, pair.value);
        const process = std.process.spawn(b.io, .{
            .argv = try std.mem.concat(a, Str, &.{ &.{b.server.command}, b.server.args }),
            .cwd = .{ .path = b.server.dir },
            .environ_map = env,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
            .pgid = if (comptime platform.is_windows) null else 0,
        }) catch |err| {
            const text = try std.fmt.allocPrint(a, "couldn't start: {s} ({t})", .{ try wire.clean(a, b.server.shown, 200), err });
            return b.failAll(text);
        };
        const pidfd = linux.pidfd_open(platform.fdOfHandle(process.id.?), 0);
        b.child = .{ .process = process, .pid = platform.fdOfHandle(process.id.?,), .pidfd = if (posix.errno(pidfd) == .SUCCESS) @intCast(pidfd) else -1 };
        // Blocking on a server that's blocked on us would end both.
        for ([_]posix.fd_t{ platform.fdOfHandle(process.stdin.?.handle), platform.fdOfHandle(process.stdout.?.handle), platform.fdOfHandle(process.stderr.?.handle) }) |fd| nonblock(fd);
        try b.say(try wire.request(a, 0, "initialize", wire.initialize_params));
    }

    fn failAll(b: *Broker, text: Str) !void {
        for (b.clients.items) |c| if (c.call != null) {
            c.call = null;
            try b.reply(c, 'f', text);
        };
    }

    /// The failure with what the server last said, which usually is the why.
    fn explain(b: *Broker, what: Str) !Str {
        const a = b.scratch.allocator();
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(a, what);
        if (b.noise_len > 0) try out.print(a, "\nit printed this on stdout, which isn't an MCP message: {s}", .{try wire.clean(a, b.noise[0..b.noise_len], max_noise)});
        if (b.stderr.items.len > 0) {
            try out.appendSlice(a, "\nits stderr ends with:");
            var lines = std.mem.splitScalar(u8, std.mem.trim(u8, b.stderr.items, " \r\n"), '\n');
            while (lines.next()) |line| try out.print(a, "\n  {s}", .{try wire.clean(a, line, 500)});
        }
        return out.items;
    }

    /// Ends this server and tells everyone waiting. The next call starts it.
    fn fail(b: *Broker, comptime what: Str) !void {
        const child = if (b.child) |*child| child else return;
        const a = b.scratch.allocator();
        var status: ?i32 = null;
        const deadline = nowMs() + reap_ms;
        while (status == null and nowMs() < deadline) {
            status = reap(child.pid);
            if (status == null) b.io.sleep(.fromMilliseconds(2), .awake) catch break;
        }
        _ = b.hear() catch false;
        _ = linux.kill(-child.pid, .KILL);
        if (status == null) _ = await_(b.io, child.pid, exit_ms);
        const text = if (status) |s| try std.fmt.allocPrint(a, "{s} ({s} {d})", .{ what, if (s & 0x7f == 0) "exit" else "signal", if (s & 0x7f == 0) (s >> 8) & 0xff else s & 0x7f }) else what;
        b.lost = b.lost or child.ready;
        child.deinit(b.gpa);
        b.child = null;
        try b.failAll(try b.explain(text));
    }

    /// Keeps the end of stderr. False once it's closed.
    fn hear(b: *Broker) !bool {
        const file = b.child.?.process.stderr orelse return false;
        const open = try fill(b.gpa, platform.fdOfHandle(file.handle), &b.stderr);
        if (b.stderr.items.len > max_stderr) try b.stderr.replaceRange(b.gpa, 0, b.stderr.items.len - max_stderr, &.{});
        return open;
    }

    fn listen(b: *Broker) !void {
        const from = b.child.?.in.items.len;
        const open = try fill(b.gpa, platform.fdOfHandle(b.child.?.process.stdout.?.handle), &b.child.?.in);
        const in = &b.child.?.in;
        var start_at: usize = 0;
        var search = from;
        while (std.mem.findScalarPos(u8, in.items, search, '\n')) |end| {
            for (try wire.messages(b.scratch.allocator(), in.items[start_at..end])) |message| if (!try b.handle(message)) return;
            start_at = end + 1;
            search = start_at;
        }
        try in.replaceRange(b.gpa, 0, start_at, &.{});
        if (in.items.len > wire.max_message) return b.fail("sent a message over 64 MB, so it was stopped");
        if (!open) return b.fail("exited before it answered");
    }

    /// The server ended. Its last answer may still be in the pipe, and a child
    /// of its own can hold that open for as long as it likes.
    fn exited(b: *Broker) !void {
        for (0..max_last_reads) |_| {
            const child = if (b.child) |*child| child else return;
            var polled = [_]posix.pollfd{.{ .fd = platform.fdOfHandle(child.process.stdout.?.handle), .events = posix.POLL.IN, .revents = 0 }};
            if (try posix.poll(&polled, 0) == 0) break;
            try b.listen();
        }
        return b.fail("exited before it answered");
    }

    /// False when the message ended the server.
    fn handle(b: *Broker, text: Str) !bool {
        const a = b.scratch.allocator();
        // Plenty of servers log to stdout by mistake; only a call that
        // then fails has a use for it.
        const head = try wire.Head.parse(a, text) orelse {
            b.noise_len = @min(text.len, max_noise);
            @memcpy(b.noise[0..b.noise_len], text[0..b.noise_len]);
            return true;
        };
        if (try head.respond(a)) |answer| {
            try b.say(answer);
            return true;
        }
        if (head.method != null) return true;
        const child = &b.child.?;
        if (!child.ready) {
            if (!head.answers(0)) return true;
            var why: Str = "";
            _ = wire.negotiate(a, text, &why) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Refused => {
                    b.stop();
                    try b.failAll(try b.explain(why));
                    return false;
                },
            };
            child.ready = true;
            try b.say(wire.initialized);
            try b.send();
            return true;
        }
        var waiting: ?*Client = null;
        var count: usize = 0;
        for (b.clients.items) |c| if (c.call) |call| if (call.id) |id| {
            if (head.answers(id)) {
                waiting = c;
                break;
            }
            // A server that couldn't read a request answers without its id.
            if (head.id == .null and head.@"error" != null) {
                waiting = c;
                count += 1;
            }
        };
        if (count > 1) return true;
        const c = waiting orelse return true;
        c.call = null;
        try b.reply(c, 'm', text);
        return true;
    }

    /// Asks the server to leave, then makes it.
    fn stop(b: *Broker) void {
        const child = if (b.child) |*child| child else return;
        _ = linux.close(platform.fdOfHandle(child.process.stdin.?.handle));
        child.process.stdin = null;
        if (!b.leaves(child)) {
            _ = linux.kill(-child.pid, .TERM);
            if (!b.leaves(child)) {
                _ = linux.kill(-child.pid, .KILL);
                _ = await_(b.io, child.pid, exit_ms);
            }
        }
        // What it started and left behind goes with it.
        _ = linux.kill(-child.pid, .KILL);
        child.deinit(b.gpa);
        b.child = null;
    }

    fn leaves(b: *Broker, child: *Child) bool {
        const deadline = nowMs() + exit_ms;
        while (nowMs() < deadline) {
            if (reap(child.pid) != null) return true;
            // It may have more to say than its pipes hold.
            _ = b.hear() catch {};
            child.in.clearRetainingCapacity();
            _ = fill(b.gpa, platform.fdOfHandle(child.process.stdout.?.handle), &child.in) catch {};
            b.io.sleep(.fromMilliseconds(5), .awake) catch return false;
        }
        return false;
    }

    fn drop(b: *Broker, i: usize) !void {
        const c = b.clients.items[i];
        if (c.call) |call| try b.cancel(call);
        if (b.initializing == c) b.initializing = null;
        _ = linux.close(c.fd);
        c.in.deinit(b.gpa);
        c.out.deinit(b.gpa);
        c.arena.deinit();
        b.gpa.destroy(c);
        _ = b.clients.swapRemove(i);
    }

    fn loop(b: *Broker, owner: posix.fd_t, listener: posix.fd_t) !void {
        var fds: std.ArrayList(posix.pollfd) = .empty;
        while (true) {
            _ = b.scratch.reset(.{ .retain_with_limit = read_bytes });
            fds.clearRetainingCapacity();
            const child = if (b.child) |*child| child else null;
            const writing = child != null and child.?.sent < child.?.out.items.len;
            for ([_]posix.fd_t{
                owner,
                if (b.clients.items.len < max_clients) listener else -1,
                if (child) |c| platform.fdOfHandle(c.process.stdout.?.handle) else -1,
                if (child) |c| if (c.process.stderr) |file| platform.fdOfHandle(file.handle) else -1 else -1,
            }) |fd| try fds.append(b.gpa, .{ .fd = fd, .events = posix.POLL.IN, .revents = 0 });
            try fds.append(b.gpa, .{ .fd = if (writing) platform.fdOfHandle(child.?.process.stdin.?.handle) else -1, .events = posix.POLL.OUT, .revents = 0 });
            try fds.append(b.gpa, .{ .fd = if (child) |c| c.pidfd else -1, .events = posix.POLL.IN, .revents = 0 });
            var wait: i64 = std.math.maxInt(i32);
            for (b.clients.items) |c| {
                try fds.append(b.gpa, .{ .fd = c.fd, .events = if (c.sent < c.out.items.len) posix.POLL.IN | posix.POLL.OUT else posix.POLL.IN, .revents = 0 });
                if (c.call) |call| wait = @min(wait, @max(0, call.deadline - nowMs()));
            }
            _ = try posix.poll(fds.items, @intCast(wait));
            const ready = fds.items;
            if (ready[0].revents != 0) return;
            // The server comes first, so a call doesn't go to one that ended.
            if (child != null) {
                if (ready[3].revents != 0 and !try b.hear()) {
                    _ = linux.close(platform.fdOfHandle(b.child.?.process.stderr.?.handle));
                    b.child.?.process.stderr = null;
                }
                // A server that's gone is noticed on its output instead.
                if (ready[4].revents != 0 and !flush(ready[4].fd, &b.child.?.out, &b.child.?.sent)) {
                    b.child.?.out.clearRetainingCapacity();
                    b.child.?.sent = 0;
                }
                if (ready[2].revents != 0) try b.listen();
                if (ready[5].revents != 0) try b.exited();
            }
            // Before anyone new is let in, who'd have no entry here.
            for (b.clients.items, ready[6..]) |c, polled| {
                if (polled.revents & posix.POLL.OUT != 0 and !flush(c.fd, &c.out, &c.sent)) c.gone = true;
                if (polled.revents & ~@as(i16, posix.POLL.OUT) != 0) try b.receive(c);
            }
            if (ready[1].revents != 0) try b.welcome(listener);
            try b.expire();
            try b.share();
            var i = b.clients.items.len;
            while (i > 0) {
                i -= 1;
                if (b.clients.items[i].gone) try b.drop(i);
            }
            try b.share();
        }
    }

    fn welcome(b: *Broker, listener: posix.fd_t) !void {
        const rc = linux.accept4(listener, null, null, linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK);
        if (posix.errno(rc) != .SUCCESS) return;
        const fd: posix.fd_t = @intCast(rc);
        if (!(ours(b.io, fd) catch false)) {
            _ = linux.close(fd);
            return;
        }
        const c = try b.gpa.create(Client);
        c.* = .{ .fd = fd, .arena = .init(b.gpa) };
        try b.clients.append(b.gpa, c);
    }
};

/// Runs the broker and outlives it, so that a crash or kill doesn't leave
/// servers behind, whatever they do about their closed input.
fn guard(gpa: Allocator, io: Io, env: *const Env, owner: i32, server: *const config.Server, given: posix.fd_t) !void {
    // Only the listener stays. The script's pipes would otherwise stay open
    // with it, and a `$(m.mcp …)` would never see the end of its output.
    const moved = linux.fcntl(given, linux.F.DUPFD_CLOEXEC, 10);
    if (posix.errno(moved) != .SUCCESS) return;
    const listener: posix.fd_t = @intCast(moved);
    _ = linux.close_range(3, listener - 1, .{ .UNSHARE = false, .CLOEXEC = false });
    _ = linux.close_range(listener + 1, -1, .{ .UNSHARE = false, .CLOEXEC = false });
    const null_file = try Io.Dir.cwd().openFile(io, "/dev/null", .{ .mode = .read_write });
    for (0..3) |fd| _ = linux.dup2(platform.fdOfFile(null_file), @intCast(fd));
    null_file.close(io);
    // Whatever a broker leaves behind lands here, where it can be found.
    _ = linux.prctl(@backingInt(linux.PR.SET_CHILD_SUBREAPER), 1, 0, 0, 0);
    // Move out of an ephemeral `cmd-*` cgroup into a sibling `mcp-*` cgroup so
    // the script's exit `cgroup.kill` does not interrupt clean MCP shutdown
    // (such as HTTP DELETE) while keeping the broker memory-capped and reaped.
    var cgroup_buf: [std.fs.max_path_bytes]u8 = undefined;
    const detached = memguard.detachFromCommandCgroup(io, "mcp", &cgroup_buf);
    defer if (detached) |dir| memguard.cleanupDetachedCgroup(io, dir);
    const rc = linux.fork();
    if (posix.errno(rc) != .SUCCESS) return;
    if (rc == 0) {
        run(gpa, io, env, owner, server, listener) catch {};
        linux.exit_group(0);
    }
    // Callers would otherwise reach a socket nobody answers.
    _ = linux.close(listener);
    var status: i32 = 0;
    while (posix.errno(linux.waitpid(@intCast(rc), &status, 0)) == .INTR) {}
    var arena: std.heap.ArenaAllocator = .init(gpa);
    tools.killTree(arena.allocator(), io, linux.getpid());
}

fn run(gpa: Allocator, io: Io, env: *const Env, owner: i32, server: *const config.Server, listener: posix.fd_t) !void {
    // A handler rather than SIG_IGN, which the server would inherit.
    const act: posix.Sigaction = .{ .handler = .{ .handler = nothing }, .mask = posix.sigemptyset(), .flags = 0 };
    posix.sigaction(.PIPE, &act, null);
    // Whatever a server leaves behind lands here, where it can be found.
    _ = linux.prctl(@backingInt(linux.PR.SET_CHILD_SUBREAPER), 1, 0, 0, 0);
    const rc = linux.pidfd_open(owner, 0);
    if (posix.errno(rc) != .SUCCESS) return;
    // Here rather than after bind, since callers see who listened.
    if (posix.errno(linux.listen(listener, 128)) != .SUCCESS) return;

    var b: Broker = .{ .gpa = gpa, .io = io, .env = env, .server = server, .scratch = .init(gpa) };
    b.loop(@intCast(rc), listener) catch {};
    _ = linux.close(listener);
    for (b.clients.items) |c| _ = linux.close(c.fd);
    b.stop();
    if (b.session) |session| {
        // By default the alarm ends the process, and there's nothing else
        // left to do.
        const default: posix.Sigaction = .{ .handler = .{ .handler = posix.SIG.DFL }, .mask = posix.sigemptyset(), .flags = 0 };
        posix.sigaction(.ALRM, &default, null);
        _ = linux.setitimer(@backingInt(linux.ITIMER.REAL), &.{ .it_interval = .{ .sec = 0, .nsec = 0 }, .it_value = .{ .sec = http_end_s, .nsec = 0 } }, null);
        http.end(gpa, io, server, session) catch {};
    }
    // Takes this process too, last.
    tools.killTree(b.scratch.allocator(), io, linux.getpid());
}

fn nothing(_: posix.SIG) callconv(.c) void {}

fn nonblock(fd: posix.fd_t) void {
    const flags = linux.fcntl(fd, linux.F.GETFL, 0);
    if (posix.errno(flags) != .SUCCESS) return;
    const bit: u32 = @bitCast(linux.O{ .NONBLOCK = true });
    _ = linux.fcntl(fd, linux.F.SETFL, flags | bit);
}

/// Takes what a nonblocking descriptor has now. False at its end.
fn fill(gpa: Allocator, fd: posix.fd_t, into: *std.ArrayList(u8)) !bool {
    try into.ensureUnusedCapacity(gpa, read_bytes);
    const space = into.unusedCapacitySlice();
    const rc = linux.read(fd, space.ptr, space.len);
    switch (posix.errno(rc)) {
        .SUCCESS => into.items.len += rc,
        .AGAIN, .INTR => return true,
        else => return false,
    }
    return rc > 0;
}

/// Writes what fits. False when the other end is gone.
fn flush(fd: posix.fd_t, out: *std.ArrayList(u8), sent: *usize) bool {
    while (sent.* < out.items.len) {
        const rc = linux.write(fd, out.items[sent.*..].ptr, out.items.len - sent.*);
        switch (posix.errno(rc)) {
            .SUCCESS => sent.* += rc,
            .INTR => {},
            .AGAIN => return true,
            else => return false,
        }
    }
    out.clearRetainingCapacity();
    sent.* = 0;
    return true;
}

fn reap(pid: i32) ?i32 {
    var status: i32 = 0;
    const rc = linux.waitpid(pid, &status, linux.W.NOHANG);
    return if (posix.errno(rc) != .SUCCESS or rc == @as(usize, @intCast(pid))) status else null;
}

fn await_(io: Io, pid: i32, ms: i64) ?i32 {
    const deadline = nowMs() + ms;
    while (nowMs() < deadline) {
        if (reap(pid)) |status| return status;
        io.sleep(.fromMilliseconds(5), .awake) catch return null;
    }
    return null;
}
