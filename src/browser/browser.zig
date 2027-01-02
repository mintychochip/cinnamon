//! `m.browser`: drives Chrome through sairen's own extension.
//!
//! The extension starts this binary as its native messaging host. The host
//! listens on a private Unix socket, and each `m.browser` call is one
//! request over it, so no port is open and no page can reach the browser.

const std = @import("std");
const platform = @import("platform");
const posix = platform.posix;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const linux = @import("platform").linux;
const tools = @import("../tools/tools.zig");
const decide = @import("../tools/decide.zig");
const Trace = @import("../core/trace.zig");
const Browsing = @import("../ui/browsing.zig");
const inbox = @import("../agent/inbox.zig");
const handoff = @import("handoff.zig");

pub const usage_full = "m.browser [-t TAB] open URL | read | click ELEMENT | type ELEMENT TEXT | key KEY | wait TEXT [SECONDS] | tabs | shot PATH | eval JS | back | close";
pub const usage = "m.browser [-t TAB] open URL [--new | --reload] | read [GOAL ... | rN | css=SELECTOR | full] | changes | click ELEMENT [--in TEXT] | type ELEMENT TEXT [--in TEXT] | capture-key PROVIDER ELEMENT [--in TEXT] | key KEY | wait TEXT|css=SELECTOR [SECONDS] | tabs | shot PATH | eval JS | back | close | handoff";
const max_reply = 64 * 1024 * 1024;
const auth = @import("../provider/auth.zig");
const plans = @import("../provider/plans.zig");
const Settings = @import("../config/settings.zig").Settings;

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
pub fn readFrame(gpa: Allocator, fd: posix.fd_t) ![]u8 {
    var head: [4]u8 = undefined;
    try readExact(fd, &head);
    const len = std.mem.readInt(u32, &head, .little);
    if (len > max_reply) return error.TooLong;
    const body = try gpa.alloc(u8, len);
    errdefer gpa.free(body);
    try readExact(fd, body);
    return body;
}

pub fn writeFrame(fd: posix.fd_t, parts: []const []const u8) !void {
    var len: u32 = 0;
    for (parts) |part| len += @intCast(part.len);
    var head: [4]u8 = undefined;
    std.mem.writeInt(u32, &head, len, .little);
    try writeAll(fd, &head);
    for (parts) |part| try writeAll(fd, part);
}

// -- Host -----------------------------------------------------------------

/// One request at a time: calls from parallel jobs queue on the socket. A
/// caller that dies is dropped, and its late reply is recognised by id. While
/// the user has a tab on loan, only what they do gets through.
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
    var desk: handoff.Desk = .{ .gpa = gpa, .io = io, .path = path };
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    while (true) {
        _ = scratch.reset(.{ .retain_with_limit = 64 * 1024 });
        var fds = [_]posix.pollfd{
            .{ .fd = 0, .events = posix.POLL.IN, .revents = 0 },
            .{ .fd = client orelse platform.fdOfHandle(server.socket.handle), .events = posix.POLL.IN, .revents = 0 },
        };
        _ = try posix.poll(&fds, -1);
        if (fds[0].revents != 0) {
            // The browser closing its end is how a host is told to quit.
            const reply = readFrame(gpa, 0) catch return 0;
            defer gpa.free(reply);
            desk.outstanding -|= 1;
            var buf: [32]u8 = undefined;
            const mine = std.fmt.bufPrint(&buf, "{{\"id\":{d},", .{desk.id}) catch unreachable;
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
        const rc = linux.accept4(platform.fdOfHandle(server.socket.handle), null, null, linux.SOCK.CLOEXEC);
        if (posix.errno(rc) != .SUCCESS) continue;
        const fd: posix.fd_t = @intCast(rc);
        const request = readFrame(gpa, fd) catch {
            _ = linux.close(fd);
            continue;
        };
        defer gpa.free(request);
        const passed = switch (desk.screen(scratch.allocator(), request) catch return 0) {
            .forward => |args| args,
            .answer => |text| {
                writeFrame(fd, &.{text}) catch {};
                _ = linux.close(fd);
                continue;
            },
        };
        desk.id +%= 1;
        desk.outstanding += 1;
        var buf: [48]u8 = undefined;
        const head = std.fmt.bufPrint(&buf, "{{\"id\":{d},\"args\":", .{desk.id}) catch unreachable;
        writeFrame(1, &.{ head, passed, "}" }) catch return 0;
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
        const fd = platform.fdOfHandle(stream.socket.handle);
        if (best == null or stat.mtime.nanoseconds > newest) {
            if (best) |old| _ = linux.close(old);
            best = fd;
            newest = stat.mtime.nanoseconds;
        } else _ = linux.close(fd);
    }
    return best;
}

/// True when at least one browser extension host socket answers right now.
pub fn connected(arena: Allocator, io: Io, env: *const std.process.Environ.Map) bool {
    const dir = Trace.statePath(arena, env, "browser") catch return false;
    const fd = (connect(arena, io, dir) catch return false) orelse return false;
    _ = linux.close(fd);
    return true;
}

const Reply = struct { ok: bool, text: []const u8 = "", image: ?[]const u8 = null, secret: ?[]const u8 = null };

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
    const name = env.get("SAIREN_HARNESS") orelse "a";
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

/// Checks a capture-key command and maps it to extension op `capture`/`capture_in`.
const CaptureArgs = struct { provider: []const u8, send: [][]const u8 };
fn parseCapture(arena: Allocator, args: [][]const u8) !union(enum) { none, ok: CaptureArgs, bad: []const u8 } {
    if (!std.mem.eql(u8, args[0], "capture-key")) return .none;
    const bad = "usage: m.browser [-t TAB] capture-key PROVIDER ELEMENT [--in TEXT]";
    if (args.len != 3 and args.len != 5) return .{ .bad = bad };
    if (args.len == 5 and !std.mem.eql(u8, args[3], "--in")) return .{ .bad = bad };
    const def = auth.find(args[1]) orelse return .{ .bad = "unknown provider; run cin providers" };
    if (def.kind != .api_key and def.kind != .openrouter) return .{ .bad = "capture-key is only for API-key providers and OpenRouter" };
    const send = if (args.len == 5)
        try arena.dupe([]const u8, &.{ "capture_in", args[2], args[4] })
    else
        try arena.dupe([]const u8, &.{ "capture", args[2] });
    return .{ .ok = .{ .provider = def.id, .send = send } };
}

fn secretOk(secret: []const u8) bool {
    if (secret.len < 8 or secret.len > 512) return false;
    for (secret) |c| if (c < 0x20 or c >= 0x7f) return false;
    return true;
}

const KeyCheck = enum { verified, public_endpoint, rejected, unverified };

fn verifyKeyAt(gpa: Allocator, arena: Allocator, io: Io, protocol: auth.Protocol, models_url: []const u8, key: []const u8) KeyCheck {
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    var headers_buf: [2]std.http.Header = undefined;
    var header_count: usize = 0;
    if (protocol == .anthropic) {
        headers_buf[0] = .{ .name = "x-api-key", .value = key };
        headers_buf[1] = .{ .name = "anthropic-version", .value = "2023-06-01" };
        header_count = 2;
    } else {
        headers_buf[0] = .{ .name = "Authorization", .value = std.fmt.allocPrint(arena, "Bearer {s}", .{key}) catch return .unverified };
        header_count = 1;
    }
    var body: Io.Writer.Allocating = .init(arena);
    const authed = client.fetch(.{
        .location = .{ .url = models_url },
        .method = .GET,
        .response_writer = &body.writer,
        .redirect_behavior = .not_allowed,
        .headers = .{ .authorization = .omit, .accept_encoding = .{ .override = "identity" }, .user_agent = .{ .override = "cinnamon" } },
        .extra_headers = headers_buf[0..header_count],
    }) catch return .unverified;
    const code = @backingInt(authed.status);
    if (code == 401 or code == 403) return .rejected;
    if (code < 200 or code >= 300) return .unverified;
    // Probe without auth to tell auth-gated verification from public catalogs.
    var probe_body: Io.Writer.Allocating = .init(arena);
    const anon = client.fetch(.{
        .location = .{ .url = models_url },
        .method = .GET,
        .response_writer = &probe_body.writer,
        .redirect_behavior = .not_allowed,
        .headers = .{ .authorization = .omit, .accept_encoding = .{ .override = "identity" }, .user_agent = .{ .override = "cinnamon" } },
    }) catch return .public_endpoint;
    const anon_code = @backingInt(anon.status);
    return if (anon_code == 401 or anon_code == 403) .verified else .public_endpoint;
}

fn saveCapturedKey(gpa: Allocator, arena: Allocator, io: Io, env: *const std.process.Environ.Map, def: *const auth.Definition, raw_secret: []const u8, models_url_override: ?[]const u8) !tools.Result {
    const secret = std.mem.trim(u8, raw_secret, " \t\r\n");
    if (!secretOk(secret))
        return tools.failure(arena, "captured value is not a valid single-line API key; nothing saved", .{});
    const base = std.mem.trimEnd(u8, def.base_url, "/");
    const models_url = models_url_override orelse try std.fmt.allocPrint(arena, "{s}/models", .{base});
    const check = verifyKeyAt(gpa, arena, io, def.protocol, models_url, secret);
    if (check == .rejected)
        return tools.failure(arena, "captured key was rejected by {s} (HTTP 401/403); existing credential unchanged", .{def.name});

    var a = try auth.Auth.init(gpa, arena, io, env);
    defer a.deinit();
    const lock = try a.store.lock(arena, io);
    defer lock.close(io);
    try a.store.load(arena, io);
    const existing = a.store.get(def.id);
    if (check == .unverified and existing != null and existing.?.key != null)
        return tools.failure(arena, "couldn't verify the captured key against {s}; existing saved key kept unchanged", .{models_url});
    const credential: auth.Credential = .{
        .type = "api_key",
        .key = secret,
        .model = if (existing) |c| c.model else null,
        .base_url = if (existing) |c| c.base_url else null,
    };
    try a.store.put(arena, def.id, credential);
    try a.store.save(arena, io);
    plans.forget(arena, io, env, def.id);
    var saved = try Settings.init(arena, io, env);
    saved.load() catch {};
    saved.selectProvider(def.id) catch {
        return .{ .ok = true, .text = try std.fmt.allocPrint(arena, "Saved API key for {s}, but settings couldn't select it: {s}", .{ def.name, saved.message }) };
    };
    return switch (check) {
        .verified => .{ .ok = true, .text = try std.fmt.allocPrint(arena, "Saved verified API key for {s} and selected it as the default provider.", .{def.name}) },
        .public_endpoint => .{ .ok = true, .text = try std.fmt.allocPrint(arena, "Saved API key for {s} and selected it as the default provider (/models is public, so run a prompt to confirm the key).", .{def.name}) },
        .unverified => .{ .ok = true, .text = try std.fmt.allocPrint(arena, "Saved API key for {s} and selected it as the default provider (couldn't verify against /models).", .{def.name}) },
        .rejected => unreachable,
    };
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
pub fn ask(arena: Allocator, io: Io, dir: []const u8, args: anytype) !?Reply {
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
    if (std.mem.eql(u8, args[at], "handoff")) {
        if (args.len != at + 1) return tools.failure(arena, "usage: m.browser [-t TAB] handoff", .{});
        args[at] = "tabs";
        const who = env.get(inbox.id_variable) orelse "";
        return handoff.start(arena, io, env, try Trace.statePath(arena, env, "browser"), try std.mem.concat(arena, []const u8, &.{ &.{ "as", who }, args }));
    }
    var scoped = false;
    var capture_provider: ?[]const u8 = null;
    switch (try parseCapture(arena, args[at..])) {
        .none => {},
        .bad => |text| return tools.failure(arena, "{s}", .{text}),
        .ok => |cap| {
            capture_provider = cap.provider;
            scoped = std.mem.endsWith(u8, cap.send[0], "_in");
            args = try std.mem.concat(arena, []const u8, &.{ args[0..at], cap.send });
        },
    }
    if (capture_provider == null) switch (try aim(arena, args[at..])) {
        .bad => |text| return tools.failure(arena, "{s}", .{text}),
        .ok => |rest| {
            scoped = std.mem.endsWith(u8, rest[0], "_in");
            args = try std.mem.concat(arena, []const u8, &.{ args[0..at], rest });
        },
    };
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
    const no_browser = "no browser is connected. The user needs a running Chrome, Chromium or Brave with cinnamon's extension; `cin browser install` sets it up";
    // Each agent has a tab of its own, so the command says whose it is.
    const signed = if (owner.len == 0) args else try std.mem.concat(arena, []const u8, &.{ &.{ "as", owner }, args });
    var reply = try ask(arena, io, dir, signed) orelse return tools.failure(arena, no_browser, .{});
    var old = false;
    if (owner.len > 0 and !reply.ok and std.mem.eql(u8, reply.text, unknown)) {
        old = true;
        reply = try ask(arena, io, dir, args) orelse return tools.failure(arena, no_browser, .{});
    }
    if (!reply.ok and capture_provider != null and std.mem.eql(u8, reply.text, unknown))
        return tools.failure(arena, "the browser has an older cinnamon extension without sealed capture-key; paste the key into cin login {s} or ask the user to run `cin browser install` and restart the browser", .{capture_provider.?});
    if (!reply.ok and scoped and std.mem.eql(u8, reply.text, unknown))
        return tools.failure(arena, "the browser has an older cinnamon extension without --in, so nothing was done. The user can run `cin browser install` and restart the browser; until then, use a number from read", .{});
    if (!reply.ok) return tools.failure(arena, "{s}", .{reply.text});
    if (capture_provider) |id| {
        const secret = reply.secret orelse
            return tools.failure(arena, "the browser extension returned no sealed key; nothing saved", .{});
        return saveCapturedKey(gpa, arena, io, env, auth.find(id).?, secret, null);
    }
    if (old and std.mem.eql(u8, args[at], "open"))
        return .{ .ok = true, .text = try std.fmt.allocPrint(arena, "{s}\nThe browser has an older cinnamon extension, where every open makes another tab. Stay in this one with click, back and eval, and close it when you're done. Tell the user that running `cin browser install` and restarting the browser fixes this.", .{reply.text}) };
    if (deciding) return chosen(gpa, arena, io, env, reply.text);
    const image = reply.image orelse return .{ .ok = true, .text = try redactSecrets(arena, reply.text) };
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

/// Redacts API keys from browser output before the model sees it: known
/// key prefixes, values inside key/secret/token controls, and bare
/// high-entropy tokens (alphanumeric or UUID-shaped) on sensitive lines.
pub fn redactSecrets(arena: Allocator, text: []const u8) ![]const u8 {
    const prefixes = [_][]const u8{
        "sk-ant-", "oc_sk_", "sk-proj-", "sk-or-", "sk-", "gsk_", "xai-",
        "AIza", "hf_", "LLM_", "nvapi-", "csk-", "fw_", "vck_", "r8_",
    };
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var first_line = true;
    while (lines.next()) |line| {
        if (!first_line) try out.append(arena, '\n');
        first_line = false;
        const sensitive_line = isSensitiveLine(line);
        var i: usize = 0;
        while (i < line.len) {
            // Preserve element ref while redacting `= "value"` inside key/secret/token controls.
            if (std.mem.startsWith(u8, line[i..], " = \"")) {
                const val_start = i + 4;
                if (std.mem.findScalarPos(u8, line, val_start, '"')) |val_end| {
                    const val = line[val_start..val_end];
                    if ((sensitive_line and looksLikeBareKey(val)) or isHighEntropyKey(val)) {
                        try out.appendSlice(arena, " = \"[redacted key]\"");
                        i = val_end + 1;
                        continue;
                    }
                }
            }
            const at_boundary = i == 0 or !isKeyChar(line[i - 1]);
            if (at_boundary) {
                var matched_prefix = false;
                for (prefixes) |prefix| {
                    if (std.mem.startsWith(u8, line[i..], prefix)) {
                        const start = i + prefix.len;
                        var end = start;
                        while (end < line.len and isKeyChar(line[end])) end += 1;
                        const min_tail: usize = if (std.mem.eql(u8, prefix, "sk-")) 20 else 16;
                        if (end - start >= min_tail) {
                            try out.appendSlice(arena, prefix);
                            try out.appendSlice(arena, "[redacted]");
                            i = end;
                            matched_prefix = true;
                            break;
                        }
                    }
                }
                if (matched_prefix) continue;
                var end = i;
                while (end < line.len and isKeyChar(line[end])) end += 1;
                const tok = line[i..end];
                const after_url_scheme = i >= 3 and std.mem.eql(u8, line[i - 3 .. i], "://");
                if (!after_url_scheme and tok.len >= 16 and (isHighEntropyKey(tok) or (sensitive_line and looksLikeBareKey(tok)))) {
                    try out.appendSlice(arena, "[redacted key]");
                    i = end;
                    continue;
                }
            }
            try out.append(arena, line[i]);
            i += 1;
        }
    }
    return out.items;
}

fn isSensitiveLine(line: []const u8) bool {
    const words = [_][]const u8{ "api key", "api_key", "api-key", "apikey", "secret", "token", "bearer", "credential" };
    for (words) |w| if (containsIgnoreCase(line, w)) return true;
    return false;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn isUuidShape(tok: []const u8) bool {
    if (tok.len != 36) return false;
    for (tok, 0..) |c, i| {
        if (i == 8 or i == 13 or i == 18 or i == 23) {
            if (c != '-') return false;
        } else if (!std.ascii.isHex(c)) return false;
    }
    return true;
}

/// True for bare tokens on sensitive lines (UUIDs or >=16 chars with >=2 classes).
fn looksLikeBareKey(tok: []const u8) bool {
    if (tok.len < 16 or std.mem.findScalar(u8, tok, ' ') != null) return false;
    if (std.ascii.startsWithIgnoreCase(tok, "http://") or std.ascii.startsWithIgnoreCase(tok, "https://")) return false;
    if (isUuidShape(tok)) return true;
    var lower = false;
    var upper = false;
    var digit = false;
    for (tok) |c| {
        if (std.ascii.isLower(c)) lower = true else if (std.ascii.isUpper(c)) upper = true else if (std.ascii.isDigit(c)) digit = true;
    }
    return (@as(u8, @intFromBool(lower)) + @intFromBool(upper) + @intFromBool(digit)) >= 2;
}

/// True anywhere for strong unprefixed key shapes: >=24 chars with lower+upper+digit.
fn isHighEntropyKey(tok: []const u8) bool {
    if (tok.len < 24 or std.mem.findScalar(u8, tok, '/') != null) return false;
    var lower = false;
    var upper = false;
    var digit = false;
    for (tok) |c| {
        if (!isKeyChar(c)) return false;
        if (std.ascii.isLower(c)) lower = true else if (std.ascii.isUpper(c)) upper = true else if (std.ascii.isDigit(c)) digit = true;
    }
    return lower and upper and digit;
}

fn isKeyChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.';
}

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
/// a decider answers a short typed choice rather than judging a whole
/// page; the configured decider then picks the one that serves the goal.
/// When it isn't sure or isn't available, the model gets the top
/// candidates instead, which is the vector arm's answer with less of it.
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

test "API key prefixes are redacted and capture-key parses safely" {
    const testing = std.testing;
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    try testing.expectEqualStrings(
        "Key: oc_sk_[redacted] and sk-ant-[redacted] and gsk_[redacted]",
        try redactSecrets(arena, "Key: oc_sk_1234567890abcdefghij and sk-ant-api03-abcdefghijklmnop and gsk_1234567890abcdefgh"),
    );
    // Unprefixed keys (Mistral-style alphanumeric, UUID-style Scaleway secret,
    // and input value on a key control) are redacted while keeping refs intact.
    try testing.expectEqualStrings(
        "API key: [redacted key] [3 text \"API key\" = \"[redacted key]\"]",
        try redactSecrets(arena, "API key: 9xK2mP7qR4tV8wY1zB3cD5eF6gH0jL2n [3 text \"API key\" = \"a1b2c3d4-e5f6-4890-abcd-ef1234567890\"]"),
    );
    try testing.expectEqualStrings(
        "Secret: [redacted key]",
        try redactSecrets(arena, "Secret: b8f2a1c4d9e0f3a7b6c5d4e3f2a1"),
    );
    // Bare high-entropy mixed-case token is redacted even without a label.
    try testing.expectEqualStrings(
        "Value [redacted key] done",
        try redactSecrets(arena, "Value 9xK2mP7qR4tV8wY1zB3cD5eF6gH0jL2n done"),
    );
    // Short prefixes / ordinary words / kebab-case stay intact.
    try testing.expectEqualStrings("task-123456789012345678901234", try redactSecrets(arena, "task-123456789012345678901234"));
    try testing.expectEqualStrings("my-workspace-settings-panel", try redactSecrets(arena, "my-workspace-settings-panel"));
    try testing.expectEqualStrings("sk-short", try redactSecrets(arena, "sk-short"));
    try testing.expect(secretOk("oc_sk_1234567890abcdefghij"));
    try testing.expect(!secretOk("short"));
    try testing.expect(!secretOk("oc_sk_bad\nline1234567890"));
    const cap = (try parseCapture(arena, try arena.dupe([]const u8, &.{ "capture-key", "opencode-go", "css=.key", "--in", "API keys" }))).ok;
    try testing.expectEqualStrings("opencode-go", cap.provider);
    try testing.expectEqualStrings("capture_in", cap.send[0]);
    try testing.expect((try parseCapture(arena, try arena.dupe([]const u8, &.{ "capture-key", "claude", "3" }))) == .bad);
}

test "saveCapturedKey verifies against local mock server without overwriting on reject or error" {
    if (platform.is_windows) return error.SkipZigTest; // spawns python3 loopback server helper
    const testing = std.testing;
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg_dir = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var env: std.process.Environ.Map = .init(arena);
    try env.put("SAIREN_CONFIG_DIR", cfg_dir);

    const script =
        \\import http.server, sys
        \\mode = sys.argv[1]
        \\class H(http.server.BaseHTTPRequestHandler):
        \\    def log_message(self, *a): pass
        \\    def do_GET(self):
        \\        ok = (mode == "public") or (mode == "auth_gated" and self.headers.get("Authorization") == "Bearer good-key-1234567890")
        \\        code = 200 if ok else 401
        \\        body = b'{"data":[]}' if ok else b'{}'
        \\        self.send_response(code)
        \\        self.send_header("Content-Length", str(len(body)))
        \\        self.end_headers()
        \\        self.wfile.write(body)
        \\srv = http.server.HTTPServer(("127.0.0.1", 0), H)
        \\print(srv.server_port, flush=True)
        \\srv.serve_forever()
    ;
    const def = auth.find("groq").?;
    const Helper = struct {
        fn start(io_: Io, arena_: Allocator, code: []const u8, mode: []const u8) !struct { child: std.process.Child, url: []const u8 } {
            var child = try std.process.spawn(io_, .{
                .argv = &.{ "python3", "-c", code, mode },
                .stdin = .ignore,
                .stdout = .pipe,
                .stderr = .ignore,
            });
            var buf: [64]u8 = undefined;
            var r = child.stdout.?.readerStreaming(io_, &buf);
            const line = (try r.interface.takeDelimiter('\n')) orelse return error.NoPort;
            const port = std.mem.trim(u8, line, " \r\n");
            return .{ .child = child, .url = try std.fmt.allocPrint(arena_, "http://127.0.0.1:{s}/models", .{port}) };
        }
        fn stop(io_: Io, child: *std.process.Child) void {
            _ = linux.kill(child.id.?, .TERM);
            _ = child.wait(io_) catch {};
        }
    };

    // 1. Auth-gated 200 -> verified and saved, secret absent from returned message.
    {
        var srv = try Helper.start(io, arena, script, "auth_gated");
        defer Helper.stop(io, &srv.child);
        const res = try saveCapturedKey(testing.allocator, arena, io, &env, def, "good-key-1234567890", srv.url);
        try testing.expect(res.ok);
        try testing.expect(std.mem.find(u8, res.text, "verified") != null);
        try testing.expect(std.mem.find(u8, res.text, "good-key-1234567890") == null);
        var a = try auth.Auth.init(testing.allocator, arena, io, &env);
        defer a.deinit();
        try a.store.load(arena, io);
        try testing.expectEqualStrings("good-key-1234567890", a.store.get("groq").?.key.?);
    }
    // 2. Rejected 401 -> fails and keeps existing credential.
    {
        var srv = try Helper.start(io, arena, script, "reject_all");
        defer Helper.stop(io, &srv.child);
        const res = try saveCapturedKey(testing.allocator, arena, io, &env, def, "bad-key-1234567890", srv.url);
        try testing.expect(!res.ok);
        try testing.expect(std.mem.find(u8, res.text, "bad-key-1234567890") == null);
        var a = try auth.Auth.init(testing.allocator, arena, io, &env);
        defer a.deinit();
        try a.store.load(arena, io);
        try testing.expectEqualStrings("good-key-1234567890", a.store.get("groq").?.key.?);
    }
    // 3. Public /models -> saves with honest note.
    {
        var srv = try Helper.start(io, arena, script, "public");
        defer Helper.stop(io, &srv.child);
        const res = try saveCapturedKey(testing.allocator, arena, io, &env, def, "pub-key-1234567890", srv.url);
        try testing.expect(res.ok);
        try testing.expect(std.mem.find(u8, res.text, "public") != null);
        try testing.expect(std.mem.find(u8, res.text, "pub-key-1234567890") == null);
    }
}
