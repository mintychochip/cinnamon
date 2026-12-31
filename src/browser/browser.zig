//! `m.browser`: drives Chrome through cinnamon's own extension.
//!
//! The extension starts this binary as its native messaging host. The host
//! listens on a private Unix socket, and each `m.browser` call is one
//! request over it, so no port is open and no page can reach the browser.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const linux = @import("platform").linux;
const posix = @import("platform").posix;
const tools = @import("../tools/tools.zig");
const decide = @import("../tools/decide.zig");
const Trace = @import("../core/trace.zig");
const Browsing = @import("../ui/browsing.zig");
const inbox = @import("../agent/inbox.zig");

pub const usage_full = "m.browser [-t TAB] open URL | read | click ELEMENT | type ELEMENT TEXT | key KEY | wait TEXT [SECONDS] | tabs | shot PATH | eval JS | back | close";
pub const usage = "m.browser [-t TAB] open URL [--new | --reload] | read [GOAL ... | rN | css=SELECTOR | full] | changes | click ELEMENT [--in TEXT] | type ELEMENT TEXT [--in TEXT] | key KEY | wait TEXT|css=SELECTOR [SECONDS] | tabs | shot PATH | eval JS | back | close";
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

pub fn runCli(gpa: Allocator, arena: Allocator, io: Io, env: *const std.process.Environ.Map, args: []const []const u8) error{OutOfMemory}!tools.Result {
    const action = try Browsing.Action.parse(arena, args);
    if (action) |a| Browsing.started(arena, env, a);
    const result = call(gpa, arena, io, env, args) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Closed => try tools.failure(arena, "the browser closed before it answered", .{}),
        else => try tools.failure(arena, "m.browser: {t}", .{err}),
    };
    if (action) |a| Browsing.ended(arena, env, a, result.ok, result.text);
    return result;
}

/// How `read` works. Ranking the page against a goal is the default;
/// `web_full` keeps the earlier whole-page read, prompt included, as the
/// benchmark's control, so goal reads and `changes` stay unreachable
/// from it rather than merely unmentioned.
const Arm = enum { control, vector, decide };

fn arm(env: *const std.process.Environ.Map) Arm {
    const name = env.get("CINNAMON_HARNESS") orelse "a";
    if (std.mem.eql(u8, name, "web_full")) return .control;
    if (std.mem.eql(u8, name, "web_decide")) return .decide;
    return .vector;
}

/// A node the model named, as against words it wants ranked.
fn nodeId(text: []const u8) bool {
    var rest = text;
    if (std.mem.findScalar(u8, rest, '.')) |dot| {
        for (rest[0..dot]) |c| if (!std.ascii.isDigit(c)) return false;
        rest = rest[dot + 1 ..];
    }
    if (std.mem.eql(u8, rest, "frame")) return true;
    if (rest.len > 0 and rest[0] == 'r') rest = rest[1..];
    if (rest.len == 0) return false;
    for (rest) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

/// Checks a click or type and names its scoped form. Leftover words are
/// an error: `click Buy now` would otherwise press whatever is called Buy.
fn aim(arena: Allocator, args: [][]const u8) !union(enum) { ok: [][]const u8, bad: []const u8 } {
    const click = std.mem.eql(u8, args[0], "click");
    if (!click and !std.mem.eql(u8, args[0], "type")) return .{ .ok = args };
    const plain: usize = if (click) 2 else 3;
    if (args.len == plain) return .{ .ok = args };
    if (args.len != plain + 2 or !std.mem.eql(u8, args[plain], "--in"))
        return .{ .bad = if (click) "usage: m.browser click ELEMENT [--in TEXT]; quote a name with spaces" else "usage: m.browser type ELEMENT TEXT [--in TEXT]; quote anything with spaces" };
    const scoped = try arena.dupe([]const u8, args[0 .. plain + 1]);
    scoped[0] = if (click) "click_in" else "type_in";
    scoped[plain] = args[plain + 1];
    return .{ .ok = scoped };
}

/// Checks an open, and turns its flag into the word the extension takes.
fn opening(arena: Allocator, args: [][]const u8, named: bool) !union(enum) { ok: [][]const u8, bad: []const u8 } {
    if (!std.mem.eql(u8, args[0], "open")) return .{ .ok = args };
    const bad = "usage: m.browser [-t TAB] open URL [--new | --reload]; --new takes no TAB";
    if (args.len < 2 or args.len > 3) return .{ .bad = bad };
    var mode: []const u8 = "";
    if (args.len == 3) {
        if (std.mem.eql(u8, args[2], "--new") and !named) mode = "new" else if (std.mem.eql(u8, args[2], "--reload")) mode = "reload" else return .{ .bad = bad };
    }
    return .{ .ok = try arena.dupe([]const u8, &.{ "open", args[1], mode }) };
}

/// Sends one command and waits for its reply, or null without a browser.
fn ask(arena: Allocator, io: Io, dir: []const u8, args: []const []const u8) !?Reply {
    const fd = try connect(arena, io, dir) orelse return null;
    defer _ = linux.close(fd);
    try writeFrame(fd, &.{try std.json.Stringify.valueAlloc(arena, args, .{})});
    return try std.json.parseFromSliceLeaky(Reply, arena, try readFrame(arena, fd), .{ .ignore_unknown_fields = true });
}

/// What an extension says to a command it doesn't know, having done nothing.
const unknown = "see m.browser usage";

fn call(gpa: Allocator, arena: Allocator, io: Io, env: *const std.process.Environ.Map, given: []const []const u8) !tools.Result {
    if (given.len == 0) return tools.failure(arena, "usage: {s}", .{usage});
    var args = try arena.dupe([]const u8, given);
    const at: usize = if (args.len >= 3 and std.mem.eql(u8, args[0], "-t")) 2 else 0;
    var scoped = false;
    switch (try aim(arena, args[at..])) {
        .bad => |text| return tools.failure(arena, "{s}", .{text}),
        .ok => |rest| {
            scoped = std.mem.endsWith(u8, rest[0], "_in");
            args = try std.mem.concat(arena, []const u8, &.{ args[0..at], rest });
        },
    }
    switch (try opening(arena, args[at..], at > 0)) {
        .bad => |text| return tools.failure(arena, "{s}", .{text}),
        .ok => |rest| args = try std.mem.concat(arena, []const u8, &.{ args[0..at], rest }),
    }
    const which = arm(env);
    var deciding = false;
    if (std.mem.eql(u8, args[at], "read")) {
        if (which == .control) {
            args = args[0 .. at + 1];
        } else if (which == .decide and args.len > at + 1 and
            !(args.len == at + 2 and (std.mem.eql(u8, args[at + 1], "full") or nodeId(args[at + 1]))) and
            !std.mem.startsWith(u8, args[at + 1], "css=") and !std.mem.startsWith(u8, args[at + 1], "text="))
        {
            args[at] = "shortlist";
            deciding = true;
        } else args[at] = "nread";
    } else if (std.mem.eql(u8, args[at], "changes") and which == .control) {
        return tools.failure(arena, "usage: {s}", .{usage_full});
    }
    const dir = try Trace.statePath(arena, env, "browser");
    const owner = env.get(inbox.id_variable) orelse "";
    const no_browser = "no browser is connected. The user needs a running Chrome, Chromium or Brave with cinnamon's extension; `cmn browser install` sets it up";
    // Each agent has a tab of its own, so the command says whose it is.
    const signed = if (owner.len == 0) args else try std.mem.concat(arena, []const u8, &.{ &.{ "as", owner }, args });
    var reply = try ask(arena, io, dir, signed) orelse return tools.failure(arena, no_browser, .{});
    var old = false;
    if (owner.len > 0 and !reply.ok and std.mem.eql(u8, reply.text, unknown)) {
        old = true;
        reply = try ask(arena, io, dir, args) orelse return tools.failure(arena, no_browser, .{});
    }
    if (!reply.ok and scoped and std.mem.eql(u8, reply.text, unknown))
        return tools.failure(arena, "the browser has an older cinnamon extension without --in, so nothing was done. The user can run `cmn browser install` and restart the browser; until then, use a number from read", .{});
    if (!reply.ok) return tools.failure(arena, "{s}", .{reply.text});
    if (old and std.mem.eql(u8, args[at], "open"))
        return .{ .ok = true, .text = try std.fmt.allocPrint(arena, "{s}\nThe browser has an older cinnamon extension, where every open makes another tab. Stay in this one with click, back and eval, and close it when you're done. Tell the user that running `cmn browser install` and restarting the browser fixes this.", .{reply.text}) };
    if (deciding) return chosen(gpa, arena, io, env, reply.text);
    const image = reply.image orelse return .{ .ok = true, .text = reply.text };
    const decoder = std.base64.standard.Decoder;
    const png = try arena.alloc(u8, try decoder.calcSizeForSlice(image));
    try decoder.decode(png, image);
    const path = args[args.len - 1];
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = png });
    return .{ .ok = true, .text = try std.fmt.allocPrint(arena, "saved {s}", .{path}) };
}

const Candidate = struct { id: []const u8, score: f64 = 0, block: []const u8 };
const Shortlist = struct {
    text: ?[]const u8 = null,
    title: []const u8 = "",
    url: []const u8 = "",
    pinned: []const u8 = "",
    note: ?[]const u8 = null,
    queries: []const struct { query: []const u8, candidates: []const Candidate } = &.{},
};

/// Form values stay out of what the decider sees, as passwords already
/// stay out of reads. Labels write them as `= "value"`.
fn redact(arena: Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var rest = text;
    while (std.mem.find(u8, rest, " = \"")) |at| {
        try out.appendSlice(arena, rest[0..at]);
        const from = at + 4;
        const end = std.mem.findScalar(u8, rest[from..], '"') orelse rest.len - from;
        rest = rest[from + end + @min(1, rest.len - from - end) ..];
    }
    try out.appendSlice(arena, rest);
    return out.items;
}

/// The decision-model arm. Lexical search finds the candidates, because
/// a small decider reads about 512 tokens and can't judge a page; the
/// decider then picks the one that serves the goal. When it isn't sure,
/// or isn't running, the model gets the top candidates instead, which
/// is the vector arm's answer with less of it.
fn chosen(gpa: Allocator, arena: Allocator, io: Io, env: *const std.process.Environ.Map, raw: []const u8) !tools.Result {
    const list = std.json.parseFromSliceLeaky(Shortlist, arena, raw, .{ .ignore_unknown_fields = true }) catch
        return .{ .ok = true, .text = raw };
    if (list.text) |text| return .{ .ok = true, .text = text };
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "{s}\n{s}\n", .{ list.title, list.url });
    if (list.pinned.len > 0) try out.print(arena, "\n{s}\n", .{list.pinned});
    var shown: std.ArrayList([]const u8) = .empty;
    for (list.queries) |query| {
        if (query.candidates.len == 0) continue;
        const pool = query.candidates[0..@min(6, query.candidates.len)];
        const choices = try arena.alloc(decide.Choice, pool.len);
        for (choices, pool) |*choice, candidate| {
            const clean = try redact(arena, candidate.block);
            choice.* = .{ .key = candidate.id, .meaning = clean[0..@min(220, clean.len)] };
        }
        const state = try std.fmt.allocPrint(arena, "Goal: {s}\nPage: {s} {s}", .{ query.query, list.title, list.url });
        const picked = if (pool.len == 1) pool[0].id else try decide.choose(gpa, arena, io, env, state, "Which part of the page is the one the goal needs?", choices, 0.4);
        var wanted = pool[0..@min(3, pool.len)];
        if (picked) |id| for (pool, 0..) |candidate, i| {
            if (std.mem.eql(u8, candidate.id, id)) wanted = pool[i .. i + 1];
        };
        for (wanted) |candidate| {
            for (shown.items) |id| if (std.mem.eql(u8, id, candidate.id)) break else {} else {
                try shown.append(arena, candidate.id);
                try out.print(arena, "\n{s}\n", .{candidate.block});
            }
        }
    }
    if (list.note) |note| try out.print(arena, "\n{s}\n", .{note});
    return .{ .ok = true, .text = out.items };
}

test "a scoped action gets a name old extensions refuse, and loose words are errors" {
    const testing = std.testing;
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    for ([_]struct { []const []const u8, []const []const u8 }{
        .{ &.{ "click", "Delete" }, &.{ "click", "Delete" } },
        .{ &.{ "click", "Delete", "--in", "Invoice 42" }, &.{ "click_in", "Delete", "Invoice 42" } },
        .{ &.{ "type", "Qty", "--in" }, &.{ "type", "Qty", "--in" } },
        .{ &.{ "type", "Qty", "2", "--in", "Tent" }, &.{ "type_in", "Qty", "2", "Tent" } },
        .{ &.{ "read", "a", "b" }, &.{ "read", "a", "b" } },
    }) |case| {
        const got = (try aim(arena, try arena.dupe([]const u8, case[0]))).ok;
        try testing.expectEqual(case[1].len, got.len);
        for (case[1], got) |want, word| try testing.expectEqualStrings(want, word);
    }
    for ([_][]const []const u8{ &.{"click"}, &.{ "click", "Buy", "now" }, &.{ "click", "Buy", "--in" }, &.{ "type", "Name", "Ada", "Example" } }) |bad|
        try testing.expect(try aim(arena, try arena.dupe([]const u8, bad)) == .bad);
}

test "opening a page takes one flag, and loose words are errors" {
    const testing = std.testing;
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    for ([_]struct { []const []const u8, bool, []const u8 }{
        .{ &.{ "open", "a.test" }, false, "" },
        .{ &.{ "open", "a.test", "--new" }, false, "new" },
        .{ &.{ "open", "a.test", "--reload" }, true, "reload" },
    }) |case| {
        const got = (try opening(arena, try arena.dupe([]const u8, case[0]), case[1])).ok;
        for ([_][]const u8{ "open", "a.test", case[2] }, got) |want, word| try testing.expectEqualStrings(want, word);
    }
    for ([_][]const []const u8{ &.{"open"}, &.{ "open", "a.test", "b.test" }, &.{ "open", "a.test", "--new", "--reload" } }) |bad|
        try testing.expect(try opening(arena, try arena.dupe([]const u8, bad), false) == .bad);
    try testing.expect(try opening(arena, try arena.dupe([]const u8, &.{ "open", "a.test", "--new" }), true) == .bad);
}

test "node ids and goals tell apart, and form values stay out" {
    const testing = std.testing;
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    for ([_][]const u8{ "12", "r4", "1.2", "1.r4", "1.frame" }) |id| try testing.expect(nodeId(id));
    for ([_][]const u8{ "checkout", "read full", "r", "1.2.3", "" }) |word| try testing.expect(!nodeId(word));
    try testing.expectEqualStrings("[3 text \"Email\"] [4 button \"Go\"]", try redact(arena, "[3 text \"Email\" = \"a@example.com\"] [4 button \"Go\"]"));
}
