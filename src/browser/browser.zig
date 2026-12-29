//! `m.browser`: drives Chrome through mcode's own extension.
//!
//! The extension starts this binary as its native messaging host. The host
//! listens on a private Unix socket, and each `m.browser` call is one
//! request over it, so no port is open and no page can reach the browser.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const linux = std.os.linux;
const posix = std.posix;
const tools = @import("../tools/tools.zig");
const Trace = @import("../core/trace.zig");

pub const usage = "m.browser [-t TAB] open URL | read | click ELEMENT | type ELEMENT TEXT | key KEY | wait TEXT [SECONDS] | tabs | shot PATH | eval JS | back | close";
const max_reply = 64 * 1024 * 1024;

fn writeAll(fd: posix.fd_t, bytes: []const u8) !void {
    var rest = bytes;
    while (rest.len > 0) {
        const rc = linux.write(fd, rest.ptr, rest.len);
        switch (posix.errno(rc)) {
            .SUCCESS => rest = rest[rc..],
            .INTR => {},
            else => return error.Closed,
        }
    }
}

fn readExact(fd: posix.fd_t, buf: []u8) !void {
    var rest = buf;
    while (rest.len > 0) {
        const n = posix.read(fd, rest) catch return error.Closed;
        if (n == 0) return error.Closed;
        rest = rest[n..];
    }
}

/// Native messaging's framing, which the socket uses too.
fn readFrame(gpa: Allocator, fd: posix.fd_t) ![]u8 {
    var head: [4]u8 = undefined;
    try readExact(fd, &head);
    const len = std.mem.readInt(u32, &head, .little);
    if (len > max_reply) return error.TooLong;
    const body = try gpa.alloc(u8, len);
    errdefer gpa.free(body);
    try readExact(fd, body);
    return body;
}

fn writeFrame(fd: posix.fd_t, parts: []const []const u8) !void {
    var len: u32 = 0;
    for (parts) |part| len += @intCast(part.len);
    var head: [4]u8 = undefined;
    std.mem.writeInt(u32, &head, len, .little);
    try writeAll(fd, &head);
    for (parts) |part| try writeAll(fd, part);
}

// -- Host -----------------------------------------------------------------

/// One request at a time: calls from parallel jobs queue on the socket. A
/// caller that dies is dropped, and its late reply is recognised by id.
pub fn host(gpa: Allocator, arena: Allocator, io: Io, dir: []const u8) !u8 {
    const ignore: posix.Sigaction = .{ .handler = .{ .handler = posix.SIG.IGN }, .mask = posix.sigemptyset(), .flags = 0 };
    posix.sigaction(.PIPE, &ignore, null);
    var opened = try Io.Dir.cwd().createDirPathOpen(io, dir, .{ .permissions = @fromBackingInt(@as(posix.mode_t, 0o700)) });
    opened.close(io);
    const path = try std.fmt.allocPrint(arena, "{s}/{d}.sock", .{ dir, linux.getpid() });
    Io.Dir.cwd().deleteFile(io, path) catch {};
    const address: Io.net.UnixAddress = try .init(path);
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    defer Io.Dir.cwd().deleteFile(io, path) catch {};

    var client: ?posix.fd_t = null;
    var id: u32 = 0;
    while (true) {
        var fds = [_]posix.pollfd{
            .{ .fd = 0, .events = posix.POLL.IN, .revents = 0 },
            .{ .fd = client orelse server.socket.handle, .events = posix.POLL.IN, .revents = 0 },
        };
        _ = try posix.poll(&fds, -1);
        if (fds[0].revents != 0) {
            // The browser closing its end is how a host is told to quit.
            const reply = readFrame(gpa, 0) catch return 0;
            defer gpa.free(reply);
            var buf: [32]u8 = undefined;
            const mine = std.fmt.bufPrint(&buf, "{{\"id\":{d},", .{id}) catch unreachable;
            if (client) |fd| if (std.mem.startsWith(u8, reply, mine)) {
                writeFrame(fd, &.{reply}) catch {};
                _ = linux.close(fd);
                client = null;
            };
            continue;
        }
        if (fds[1].revents == 0) continue;
        if (client) |fd| {
            // It has nothing more to say, so this is the caller leaving.
            _ = linux.close(fd);
            client = null;
            continue;
        }
        const rc = linux.accept4(server.socket.handle, null, null, linux.SOCK.CLOEXEC);
        if (posix.errno(rc) != .SUCCESS) continue;
        const fd: posix.fd_t = @intCast(rc);
        const request = readFrame(gpa, fd) catch {
            _ = linux.close(fd);
            continue;
        };
        defer gpa.free(request);
        id +%= 1;
        var buf: [48]u8 = undefined;
        const head = std.fmt.bufPrint(&buf, "{{\"id\":{d},\"args\":", .{id}) catch unreachable;
        writeFrame(1, &.{ head, request, "}" }) catch return 0;
        client = fd;
    }
}

// -- Script side ----------------------------------------------------------

/// The most recently started browser that still answers.
fn connect(arena: Allocator, io: Io, dir_path: []const u8) !?posix.fd_t {
    var dir = Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return null;
    defer dir.close(io);
    var best: ?posix.fd_t = null;
    var newest: i96 = 0;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".sock")) continue;
        const stat = dir.statFile(io, entry.name, .{}) catch continue;
        const path = try std.fs.path.join(arena, &.{ dir_path, entry.name });
        const address: Io.net.UnixAddress = try .init(path);
        const stream = address.connect(io) catch {
            dir.deleteFile(io, entry.name) catch {};
            continue;
        };
        const fd = stream.socket.handle;
        if (best == null or stat.mtime.nanoseconds > newest) {
            if (best) |old| _ = linux.close(old);
            best = fd;
            newest = stat.mtime.nanoseconds;
        } else _ = linux.close(fd);
    }
    return best;
}

const Reply = struct { ok: bool, text: []const u8 = "", image: ?[]const u8 = null };

pub fn runCli(arena: Allocator, io: Io, env: *const std.process.Environ.Map, args: []const []const u8) error{OutOfMemory}!tools.Result {
    return call(arena, io, env, args) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Closed => tools.failure(arena, "the browser closed before it answered", .{}),
        else => tools.failure(arena, "m.browser: {t}", .{err}),
    };
}

fn call(arena: Allocator, io: Io, env: *const std.process.Environ.Map, args: []const []const u8) !tools.Result {
    if (args.len == 0) return tools.failure(arena, "usage: {s}", .{usage});
    const fd = try connect(arena, io, try Trace.statePath(arena, env, "browser")) orelse
        return tools.failure(arena, "no browser is connected. The user needs a running Chrome, Chromium or Brave with mcode's extension; `mcode browser install` sets it up", .{});
    defer _ = linux.close(fd);
    try writeFrame(fd, &.{try std.json.Stringify.valueAlloc(arena, args, .{})});
    const reply = try std.json.parseFromSliceLeaky(Reply, arena, try readFrame(arena, fd), .{ .ignore_unknown_fields = true });
    if (!reply.ok) return tools.failure(arena, "{s}", .{reply.text});
    const image = reply.image orelse return .{ .ok = true, .text = reply.text };
    const decoder = std.base64.standard.Decoder;
    const png = try arena.alloc(u8, try decoder.calcSizeForSlice(image));
    try decoder.decode(png, image);
    const path = args[args.len - 1];
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = png });
    return .{ .ok = true, .text = try std.fmt.allocPrint(arena, "saved {s}", .{path}) };
}
