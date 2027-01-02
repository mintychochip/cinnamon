//! `m.browser handoff`: lends the agent's tab to the user for a login, a
//! code or a check that only they can pass.
//!
//! Three processes take part. The native host holds the lease: from the
//! moment the user takes over until they hand the tab back, it turns every
//! agent's request away, so the promise doesn't rest on the agent or on the
//! page server. The page server is a child of the host that shows the tab on
//! a loopback address and passes taps and typing on. The script that asked
//! gives the link to the interface and ends; the agent hears back through its
//! inbox. What's typed goes to the browser and is kept nowhere.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const platform = @import("platform");
const linux = platform.linux;
const posix = platform.posix;

const inbox = @import("../agent/inbox.zig");
const change = @import("../tools/change.zig");
const tools = @import("../tools/tools.zig");
const browser = @import("browser.zig");

/// An https address that leads to `public_port` here, such as a tunnel's.
pub const url_variable = "SAIREN_HANDOFF_URL";
pub const public_port = 18791;

/// For a link to be opened.
const offer_ms = 10 * std.time.ms_per_min;
/// Without a sign of the user, who may be in another app for a code.
const idle_ms = 5 * std.time.ms_per_min;
/// However busy they are.
const whole_ms = 20 * std.time.ms_per_min;
/// The page server notices the time first, since it can tell the agent.
const grace_ms = 10 * std.time.ms_per_s;
const step_ms = 15 * std.time.ms_per_s;
const call_ms = 45 * std.time.ms_per_s;
const max_request = 20 * 1024;
const max_connections = 16;

const Key = [32]u8;

fn newKey(io: Io) !Key {
    var entropy: [16]u8 = undefined;
    try io.randomSecure(&entropy);
    return std.fmt.bytesToHex(entropy, .lower);
}

fn same(given: []const u8, key: Key) bool {
    return given.len == key.len and std.crypto.timing_safe.eql(Key, given[0..key.len].*, key);
}

fn ticks(io: Io) i64 {
    return Io.Clock.awake.now(io).toMilliseconds();
}

/// What reaches the host beside the agents' commands, which are arrays.
const Ask = struct {
    op: enum { offer, begin, drive, end },
    lease: []const u8 = "",
    args: []const []const u8 = &.{},
    tab: u32 = 0,
    site: []const u8 = "",
    url: []const u8 = "",
    agent: []const u8 = "",
    inbox: []const u8 = "",
};

const Answer = struct {
    ok: bool,
    text: []const u8 = "",
    image: []const u8 = "",
    /// The handoff has ended, or never was.
    over: bool = false,
};

const paused = "the user has taken the browser over and no agent can use it until they hand it back. Don't retry or wait for it: go on with other work or end your turn";

// -- The lease, in the native host ------------------------------------------

const State = struct {
    stage: enum { none, offered, active } = .none,
    lease: Key = @splat(0),
    tab: u32 = 0,
    agent_buf: [64]u8 = undefined,
    agent_len: usize = 0,
    until: i64 = 0,
    last: i64 = 0,

    fn agent(s: *const State) []const u8 {
        return s.agent_buf[0..s.agent_len];
    }

    fn offer(s: *State, who: []const u8, tab: u32, lease: Key, now: i64) !void {
        if (who.len == 0 or who.len > s.agent_buf.len) return error.BadAgent;
        if (s.stage == .active or (s.stage == .offered and now < s.until and !std.mem.eql(u8, s.agent(), who))) return error.Taken;
        s.* = .{ .stage = .offered, .tab = tab, .lease = lease, .agent_len = who.len, .until = now + offer_ms };
        @memcpy(s.agent_buf[0..who.len], who);
    }

    fn holds(s: *const State, lease: []const u8, now: i64) bool {
        return s.stage != .none and now < s.until and same(lease, s.lease);
    }

    fn take(s: *State, now: i64) void {
        s.stage = .active;
        s.last = now + whole_ms + grace_ms;
        s.until = now + idle_ms + grace_ms;
    }

    fn renew(s: *State, now: i64) void {
        s.until = @min(s.last, now + idle_ms + grace_ms);
    }
};

/// Empties the password fields, so that one left in a form isn't there for
/// an agent to read.
const wipe =
    \\(() => {
    \\  const set = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set;
    \\  (function clear(root) {
    \\    for (const e of root.querySelectorAll('*')) {
    \\      if (e.shadowRoot) clear(e.shadowRoot);
    \\      e.removeAttribute('data-sairen-pick');
    \\      if (e.localName === 'input' && (e.type === 'password' || e.hasAttribute('data-sairen-secret')) && e.value) { set.call(e, ''); e.dispatchEvent(new Event('input', { bubbles: true })); }
    \\      e.removeAttribute('data-sairen-secret');
    \\    }
    \\  })(document);
    \\  return 'clear';
    \\})()
;

/// The host's side. It serves one request at a time, so once the user has
/// the lease no agent's request can be between it and the browser.
pub const Desk = struct {
    gpa: Allocator,
    io: Io,
    /// The host's own socket, which the page server comes back to.
    path: []const u8,
    state: State = .{},
    page: ?std.process.Child = null,
    /// The last request's number, and how many are still without a reply.
    id: u32 = 0,
    outstanding: u32 = 0,

    pub const Verdict = union(enum) { forward: []const u8, answer: []const u8 };

    /// What to do with a request. Only a closed browser is an error.
    pub fn screen(d: *Desk, arena: Allocator, request: []const u8) !Verdict {
        if (d.state.stage != .none and ticks(d.io) >= d.state.until) {
            if (d.state.stage == .active) _ = try d.finish(arena) else d.state = .{};
        }
        if (request.len == 0 or request[0] != '{')
            return if (d.state.stage == .active) say(arena, .{ .ok = false, .text = paused }) else .{ .forward = request };
        const ask = std.json.parseFromSliceLeaky(Ask, arena, request, .{ .ignore_unknown_fields = true }) catch
            return say(arena, .{ .ok = false, .text = "invalid handoff request" });
        if (ask.op == .offer) {
            const link = d.offer(arena, ask) catch |err| return say(arena, .{ .ok = false, .text = switch (err) {
                error.Taken => "the user already has another handoff waiting or under way; try again later",
                error.PortTaken => std.fmt.comptimePrint("port {d} is in use, and " ++ url_variable ++ " needs it", .{public_port}),
                error.OutOfMemory => return error.OutOfMemory,
                else => "the handoff page didn't start",
            } });
            return say(arena, .{ .ok = true, .text = link });
        }
        const now = ticks(d.io);
        const wanted: @TypeOf(d.state.stage) = if (ask.op == .begin) .offered else .active;
        if (d.state.stage != wanted or !d.state.holds(ask.lease, now))
            return say(arena, .{ .ok = false, .over = true });
        switch (ask.op) {
            .offer => unreachable,
            .begin => {
                // A script that was killed can leave its command running.
                if (d.outstanding > 0) return say(arena, .{ .ok = false, .text = "An agent's last step is still running. Try again in a moment." });
                d.state.take(now);
                return say(arena, .{ .ok = true });
            },
            .drive => {
                d.state.renew(now);
                const tab = try std.fmt.allocPrint(arena, "{d}", .{d.state.tab});
                return .{ .forward = try json(arena, try std.mem.concat(arena, []const u8, &.{ &.{ "-t", tab }, ask.args })) };
            },
            .end => {
                const done = try d.finish(arena);
                return say(arena, .{ .ok = done, .text = if (done) "" else "The browser didn't answer. Try again." });
            },
        }
    }

    fn say(arena: Allocator, answer: Answer) !Verdict {
        return .{ .answer = try json(arena, answer) };
    }

    fn offer(d: *Desk, arena: Allocator, ask: Ask) ![]const u8 {
        const lease = try newKey(d.io);
        try d.state.offer(ask.agent, ask.tab, lease, ticks(d.io));
        errdefer d.state = .{};
        // An earlier link stops working, and gives up its port.
        if (d.page) |*old| old.kill(d.io);
        d.page = null;
        var child = try std.process.spawn(d.io, .{
            .argv = &.{ platform.ownExe(), "--sairen-browser-handoff" },
            // This process's own stdout is the browser's.
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
        });
        errdefer child.kill(d.io);
        const link = try newKey(d.io);
        try browser.writeFrame(platform.fdOfHandle(child.stdin.?.handle), &.{try json(arena, Job{
            .path = d.path,
            .lease = &lease,
            .link = &link,
            .site = ask.site,
            .agent = ask.agent,
            .inbox = ask.inbox,
            .port = if (ask.url.len > 0) public_port else 0,
        })});
        const out = platform.fdOfHandle(child.stdout.?.handle);
        if (!try ready(out, 5000)) return error.NoPage;
        const port = try std.fmt.parseInt(u16, try browser.readFrame(arena, out), 10);
        if (port == 0) return error.PortTaken;
        d.page = child;
        return if (ask.url.len > 0)
            std.fmt.allocPrint(arena, "{s}/#{s}", .{ ask.url, &link })
        else
            std.fmt.allocPrint(arena, "http://127.0.0.1:{d}/#{s}", .{ port, &link });
    }

    /// Ends the lease once nothing typed is left to read. False keeps it.
    fn finish(d: *Desk, arena: Allocator) !bool {
        const tab = try std.fmt.allocPrint(arena, "{d}", .{d.state.tab});
        for (0..3) |try_| {
            if (try_ > 0) try d.io.sleep(.fromMilliseconds(300), .awake);
            const got = try d.exchange(arena, &.{ "-t", tab, "eval", wipe }) orelse return false;
            // A tab that's gone, or that the user took back, has no form here.
            if (got.ok or std.mem.startsWith(u8, got.text, "no such driven tab")) break;
        } else {
            // A page that can't be cleaned is closed rather than handed over.
            const got = try d.exchange(arena, &.{ "-t", tab, "close" }) orelse return false;
            if (!got.ok and !std.mem.startsWith(u8, got.text, "no such driven tab")) return false;
        }
        d.state = .{};
        return true;
    }

    /// One request of the host's own. Null when no answer came in time.
    fn exchange(d: *Desk, arena: Allocator, args: []const []const u8) !?Answer {
        d.id +%= 1;
        d.outstanding += 1;
        const mine = try std.fmt.allocPrint(arena, "{{\"id\":{d},", .{d.id});
        try browser.writeFrame(1, &.{ mine, "\"args\":", try json(arena, args), "}" });
        const end = ticks(d.io) + step_ms;
        while (true) {
            const left = end - ticks(d.io);
            if (left <= 0 or !try ready(0, left)) return null;
            const reply = try browser.readFrame(arena, 0);
            d.outstanding -|= 1;
            if (!std.mem.startsWith(u8, reply, mine)) continue;
            return std.json.parseFromSliceLeaky(Answer, arena, reply, .{ .ignore_unknown_fields = true }) catch null;
        }
    }
};

fn json(arena: Allocator, value: anytype) ![]const u8 {
    return std.json.Stringify.valueAlloc(arena, value, .{});
}

fn ready(fd: posix.fd_t, ms: i64) !bool {
    var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
    return try posix.poll(&fds, @intCast(std.math.clamp(ms, 0, call_ms))) > 0;
}

// -- The script's side ------------------------------------------------------

/// Trims a saved public address, or null when it can't be one.
fn publicUrl(text: []const u8) ?[]const u8 {
    const url = std.mem.trimEnd(u8, std.mem.trim(u8, text, " \t\r\n"), "/");
    if (!std.mem.startsWith(u8, url, "https://") or url.len == "https://".len or url.len > 200) return null;
    for (url) |c| if (c <= ' ' or c >= 0x7f or c == '#' or c == '?' or c == '@') return null;
    return url;
}

const Current = struct { tab: u32, site: []const u8 };

/// The tab a list marks as current, and its site. The address comes last,
/// after a title that the page chose.
fn current(list: []const u8) ?Current {
    const mark = " (current): ";
    var lines = std.mem.splitScalar(u8, list, '\n');
    while (lines.next()) |line| {
        const at = std.mem.find(u8, line, mark) orelse continue;
        const tab = std.fmt.parseInt(u32, line[0..at], 10) catch continue;
        const url = line[(std.mem.findScalarLast(u8, line, ' ') orelse continue) + 1 ..];
        const scheme = (std.mem.find(u8, url, "://") orelse continue) + 3;
        const host = url[scheme .. std.mem.findAnyPos(u8, url, scheme, "/?#") orelse url.len];
        const from = if (std.mem.findScalarLast(u8, host, '@')) |user| user + 1 else 0;
        return .{ .tab = tab, .site = host[from..] };
    }
    return null;
}

/// `signed` asks for the list of tabs, as this agent.
pub fn start(arena: Allocator, io: Io, env: *const std.process.Environ.Map, dir: []const u8, signed: []const []const u8) !tools.Result {
    const no_browser = "no browser is connected; the user can run `cin browser install`";
    const agent = env.get(inbox.id_variable) orelse "";
    if (agent.len == 0) return tools.failure(arena, "a handoff reports to an agent's inbox, and this one has none", .{});
    var url: []const u8 = "";
    if (env.get(url_variable)) |text| if (text.len > 0) {
        url = publicUrl(text) orelse return tools.failure(arena, url_variable ++ " must be an https:// address without a login, query or fragment", .{});
    };
    const listed = try browser.ask(arena, io, dir, signed) orelse return tools.failure(arena, no_browser, .{});
    if (!listed.ok) return tools.failure(arena, "{s}", .{listed.text});
    const tab = current(listed.text) orelse return tools.failure(arena, "there's no tab to hand over; open the page first, or name a tab from m.browser tabs with -t", .{});
    const got = try browser.ask(arena, io, dir, Ask{
        .op = .offer,
        .tab = tab.tab,
        .site = tab.site,
        .url = url,
        .agent = agent,
        .inbox = try inbox.directory(arena, env),
    }) orelse return tools.failure(arena, no_browser, .{});
    // An older host passes this on, and the extension can't make sense of it.
    if (!got.ok and std.mem.find(u8, got.text, "iterable") != null)
        return tools.failure(arena, "the running browser still uses an older cinnamon; ask the user to restart the browser", .{});
    if (!got.ok) return tools.failure(arena, "{s}", .{got.text});

    var line: std.ArrayList(u8) = .empty;
    try line.print(arena, "handoff\t{d}", .{linux.getpid()});
    for ([_][]const u8{ tab.site, got.text }) |field| {
        try line.append(arena, '\t');
        try change.appendField(&line, arena, field, 400);
    }
    change.sendLine(arena, line.items);
    return .{ .ok = true, .text = try std.fmt.allocPrint(arena, "The user now sees a link to take over tab {d} ({s}); you don't get it. Say what you need them to do there, never ask for a password or code, and end your turn. A message comes when they hand the tab back.", .{ tab.tab, tab.site }) };
}

/// One report for the interface, everything after its process ID.
pub const Notice = struct {
    site: []const u8,
    link: []const u8,

    /// Scripts can write to the pipe too.
    pub fn parse(fields: []const u8) ?Notice {
        const tab = std.mem.findScalar(u8, fields, '\t') orelse return null;
        const n: Notice = .{ .site = fields[0..tab], .link = fields[tab + 1 ..] };
        if (!std.mem.startsWith(u8, n.link, "https://") and !std.mem.startsWith(u8, n.link, "http://127.0.0.1:")) return null;
        for ([_][]const u8{ n.site, n.link }) |text| for (text) |c| if (c <= ' ' or c >= 0x7f) return null;
        return n;
    }

    pub const how = "Opens once, within 10 minutes. Agents can't use the browser while you have it. Don't forward it.";
};

// -- The page server --------------------------------------------------------

const Job = struct {
    path: []const u8,
    lease: []const u8,
    link: []const u8,
    site: []const u8,
    agent: []const u8,
    inbox: []const u8,
    port: u16,
};

/// Marks what's at a point, and says what it is. What comes back is the
/// page's word and only ever shown as text.
const pick =
    \\((x, y, mark) => {
    \\  const PICK = 'data-sairen-pick';
    \\  (function clear(root) { for (const e of root.querySelectorAll('*')) { e.removeAttribute(PICK); if (e.shadowRoot) clear(e.shadowRoot); } })(document);
    \\  const px = x * innerWidth, py = y * innerHeight, all = innerWidth * innerHeight;
    \\  const size = e => { const r = e.getBoundingClientRect(); return r.width * r.height; };
    \\  let at = document.elementFromPoint(px, py);
    \\  for (let inner; (inner = at?.shadowRoot?.elementFromPoint(px, py)) && inner !== at;) at = inner;
    \\  if (!at) return JSON.stringify({ kind: 'none' });
    \\  if (at.localName === 'iframe') return JSON.stringify({ kind: 'frame' });
    \\  const control = 'a[href],button,input,select,textarea,summary,[contenteditable=""],[contenteditable=true]';
    \\  const plain = 'button,submit,reset,checkbox,radio,image,range,color'.split(',');
    \\  let el = at.closest(control + ',label,[role],[onclick],[tabindex]') ?? at;
    \\  if (el.localName === 'label' && el.control?.matches('input,textarea,select') && !plain.includes(el.control.type)) el = el.control;
    \\  if (!el.matches(control) && size(el) > all * .4) el = at;
    \\  if (!el.matches(control) && size(el) > all * .4) return JSON.stringify({ kind: 'none' });
    \\  if (el.type === 'file') return JSON.stringify({ kind: 'file' });
    \\  el.setAttribute(PICK, mark);
    \\  const text = s => String(s ?? '').replace(/\s+/g, ' ').trim().slice(0, 120);
    \\  const label = text(el.getAttribute('aria-label') || el.labels?.[0]?.innerText || el.placeholder || el.title || el.name);
    \\  if (el.localName === 'select') return JSON.stringify({ kind: 'select', label, value: text(el.selectedOptions[0]?.text), options: [...el.options].slice(0, 300).map(o => text(o.text)) });
    \\  if (el.isContentEditable || (el.matches('input,textarea') && !plain.includes(el.type))) {
    \\    const secret = el.type === 'password';
    \\    if (secret) el.setAttribute('data-sairen-secret', '');
    \\    return JSON.stringify({ kind: 'field', label, type: el.type || 'text', mode: el.inputMode || '', complete: el.autocomplete || '', value: secret || el.isContentEditable ? '' : String(el.value).slice(0, 2000) });
    \\  }
    \\  return JSON.stringify({ kind: 'click' });
    \\})
;

/// Where the form is, for a small screen to start close to it.
const spot =
    \\(() => {
    \\  const fields = [...document.querySelectorAll('input:not([type=hidden]),select')].filter(e => e.checkVisibility({ visibilityProperty: true, opacityProperty: true })).map(e => e.getBoundingClientRect()).filter(r => r.width > 20 && r.height > 5 && r.top >= 0 && r.bottom <= innerHeight);
    \\  if (!fields.length) return '';
    \\  const low = k => Math.min(...fields.map(r => r[k])), high = k => Math.max(...fields.map(r => r[k]));
    \\  return JSON.stringify([low('left') / innerWidth, low('top') / innerHeight, high('right') / innerWidth, high('bottom') / innerHeight]);
    \\})()
;

const scroll =
    \\(d => {
    \\  let e = document.elementFromPoint(innerWidth / 2, innerHeight / 2);
    \\  while (e && !(e.scrollHeight > e.clientHeight + 8 && /auto|scroll/.test(getComputedStyle(e).overflowY))) e = e.parentElement;
    \\  (e ?? document.scrollingElement ?? document.documentElement).scrollBy({ top: d * innerHeight, behavior: 'instant' });
    \\  return '';
    \\})
;

const common_headers = "Connection: close\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nReferrer-Policy: no-referrer\r\nContent-Security-Policy: default-src 'none'; script-src 'self'; style-src 'unsafe-inline'; img-src data:; connect-src 'self'; frame-ancestors 'none'; form-action 'none'; base-uri 'none'\r\n";

const Request = struct {
    get: bool,
    path: []const u8,
    key: []const u8 = "",
    body: []const u8 = "",
};

/// Null until all of it is there.
fn parseRequest(bytes: []const u8) !?Request {
    const end = std.mem.find(u8, bytes, "\r\n\r\n") orelse return if (bytes.len >= max_request) error.TooLong else null;
    var lines = std.mem.splitSequence(u8, bytes[0..end], "\r\n");
    var words = std.mem.splitScalar(u8, lines.first(), ' ');
    const method = words.first();
    const target = words.next() orelse return error.Bad;
    var r: Request = .{ .get = std.mem.eql(u8, method, "GET"), .path = target[0 .. std.mem.findScalar(u8, target, '?') orelse target.len] };
    if (!r.get and !std.mem.eql(u8, method, "POST")) return error.Bad;
    var len: usize = 0;
    while (lines.next()) |line| {
        const colon = std.mem.findScalar(u8, line, ':') orelse return error.Bad;
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(line[0..colon], "authorization")) r.key = std.mem.cutPrefix(u8, value, "Bearer ") orelse "";
        if (std.ascii.eqlIgnoreCase(line[0..colon], "content-length")) len = std.fmt.parseInt(usize, value, 10) catch return error.Bad;
        if (std.ascii.eqlIgnoreCase(line[0..colon], "transfer-encoding")) return error.Bad;
    }
    if (len > max_request - @min(max_request, end + 4)) return error.TooLong;
    if (bytes.len < end + 4 + len) return null;
    r.body = bytes[end + 4 ..][0..len];
    return r;
}

const Action = enum { claim, look, tap, type, key, scroll, back, done, stop };
const Body = struct { text: []const u8 = "", x: f64 = 0, y: f64 = 0 };
const Shown = struct {
    ok: bool,
    text: []const u8 = "",
    over: bool = false,
    site: []const u8 = "",
    image: []const u8 = "",
    session: []const u8 = "",
    spot: []const u8 = "",
};

const Connection = struct { fd: posix.fd_t, len: usize = 0, buf: [max_request]u8 = undefined };

const Page = struct {
    gpa: Allocator,
    io: Io,
    job: Job,
    /// What the phone that took over holds from then on.
    session: Key,
    taken: bool = false,
    over: bool = false,
    mark: Key = @splat('0'),
    until: i64,
    last: i64 = 0,

    fn host(p: *Page, arena: Allocator, ask: Ask) !Answer {
        var mine = ask;
        mine.lease = p.job.lease;
        const address: Io.net.UnixAddress = try .init(p.job.path);
        const stream = address.connect(p.io) catch return .{ .ok = false, .over = true };
        const fd = platform.fdOfHandle(stream.socket.handle);
        defer _ = linux.close(fd);
        try browser.writeFrame(fd, &.{try json(arena, mine)});
        if (!try ready(fd, call_ms)) return error.NoAnswer;
        return std.json.parseFromSliceLeaky(Answer, arena, try browser.readFrame(arena, fd), .{ .ignore_unknown_fields = true });
    }

    fn drive(p: *Page, arena: Allocator, args: []const []const u8) !Answer {
        const got = try p.host(arena, .{ .op = .drive, .args = args });
        return if (got.over) error.Over else got;
    }

    fn eval(p: *Page, arena: Allocator, source: []const u8) ![]const u8 {
        const got = try p.drive(arena, &.{ "eval", source });
        return if (got.ok) got.text else error.Refused;
    }

    /// A command of the user's. A failure can quote the page or name the
    /// mark, so it isn't passed on.
    fn attempt(p: *Page, arena: Allocator, args: []const []const u8) !Shown {
        const got = try p.drive(arena, args);
        return if (got.ok) .{ .ok = true } else .{ .ok = false, .text = "That didn't work on this page. Look again and retry." };
    }

    fn picked(p: *Page, arena: Allocator) ![]const u8 {
        return std.fmt.allocPrint(arena, "css=[data-sairen-pick=\"{s}\"]", .{&p.mark});
    }

    fn step(p: *Page, arena: Allocator, action: Action, body: Body) !Shown {
        switch (action) {
            .claim => {
                const got = try p.host(arena, .{ .op = .begin });
                if (got.over) return error.Over;
                if (!got.ok) return .{ .ok = false, .text = got.text };
                p.taken = true;
                p.last = ticks(p.io) + whole_ms;
                // Only a place to start, and the tab is theirs by now.
                return .{ .ok = true, .session = &p.session, .spot = p.eval(arena, spot) catch "" };
            },
            .look => {
                const tabs = try p.drive(arena, &.{"tabs"});
                const site = if (current(tabs.text)) |tab| tab.site else return .{ .ok = false, .text = "The tab was closed. Press Stop to let cinnamon know." };
                const got = try p.drive(arena, &.{ "shot", "handoff.png" });
                if (!got.ok or got.image.len == 0) return .{ .ok = false, .text = "This page can't be shown here. Use the browser window itself." };
                return .{ .ok = true, .site = site, .image = got.image };
            },
            .tap => {
                p.mark = try newKey(p.io);
                const found = try p.eval(arena, try std.fmt.allocPrint(arena, "({s})({d},{d},\"{s}\")", .{ pick, std.math.clamp(body.x, 0, 1), std.math.clamp(body.y, 0, 1), &p.mark }));
                const kind = (std.json.parseFromSliceLeaky(struct { kind: []const u8 }, arena, found, .{ .ignore_unknown_fields = true }) catch return error.Refused).kind;
                if (std.mem.eql(u8, kind, "click")) {
                    const clicked = try p.attempt(arena, &.{ "click", try p.picked(arena) });
                    if (!clicked.ok) return clicked;
                }
                return .{ .ok = true, .text = found };
            },
            .type => return p.attempt(arena, &.{ "type", try p.picked(arena), body.text }),
            .key => {
                for ([_][]const u8{ "Enter", "Tab", "Escape", "Backspace" }) |key|
                    if (std.mem.eql(u8, key, body.text)) return p.attempt(arena, &.{ "key", key });
                return .{ .ok = false, .text = "That key can't be sent." };
            },
            .scroll => {
                _ = try p.eval(arena, try std.fmt.allocPrint(arena, "({s})({d})", .{ scroll, std.math.clamp(body.y, -1, 1) }));
                return .{ .ok = true };
            },
            .back => return p.attempt(arena, &.{"back"}),
            .done, .stop => {
                const got = try p.host(arena, .{ .op = .end });
                if (got.over) return error.Over;
                if (!got.ok) return .{ .ok = false, .text = got.text };
                p.over = true;
                if (p.tell(arena, if (action == .done)
                    "the user is done in the browser and handed the tab back. Read the page to see where it stands, and go on"
                else
                    "the user handed the tab back without finishing. Ask how they'd like to go on")) return .{ .ok = true };
                return .{ .ok = true, .text = "The browser is cinnamon's again, but the agent that asked is gone." };
            },
        }
    }

    /// Wakes the agent that asked. False when it's gone.
    fn tell(p: *Page, arena: Allocator, text: []const u8) bool {
        inbox.report(arena, p.io, p.job.inbox, p.job.agent, .{ .handoff = p.job.site, .text = text }) catch return false;
        return true;
    }

    fn respond(fd: posix.fd_t, status: []const u8, kind: []const u8, body: []const u8) void {
        var head: [1024]u8 = undefined;
        const text = std.fmt.bufPrint(&head, "HTTP/1.1 {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\n{s}\r\n", .{ status, kind, body.len, common_headers }) catch unreachable;
        send(fd, text) catch return;
        send(fd, body) catch return;
    }

    fn send(fd: posix.fd_t, bytes: []const u8) !void {
        var rest = bytes;
        while (rest.len > 0) {
            const n = linux.sendto(fd, rest.ptr, rest.len, linux.MSG.NOSIGNAL, null, 0);
            switch (posix.errno(n)) {
                .SUCCESS => rest = rest[n..],
                .INTR => {},
                else => return error.Closed,
            }
        }
    }

    fn handle(p: *Page, arena: Allocator, fd: posix.fd_t, r: Request) !void {
        const json_type = "application/json";
        if (r.get) {
            if (std.mem.eql(u8, r.path, "/")) return respond(fd, "200 OK", "text/html; charset=utf-8", @embedFile("handoff.html"));
            if (std.mem.eql(u8, r.path, "/app.js")) return respond(fd, "200 OK", "text/javascript; charset=utf-8", @embedFile("handoff.js"));
            return respond(fd, "404 Not Found", "text/plain", "");
        }
        const action = std.meta.stringToEnum(Action, std.mem.trimStart(u8, r.path, "/")) orelse return respond(fd, "404 Not Found", "text/plain", "");
        const gone = try json(arena, Shown{ .ok = false, .over = true, .text = "This link has been used or is out of date. Ask for a new one in the chat." });
        const fits = if (action == .claim) !p.taken and p.job.link.len == @sizeOf(Key) and same(r.key, p.job.link[0..@sizeOf(Key)].*) else p.taken and same(r.key, p.session);
        if (p.over or !fits) return respond(fd, "401 Unauthorized", json_type, gone);
        const body = std.json.parseFromSliceLeaky(Body, arena, if (r.body.len > 0) r.body else "{}", .{ .ignore_unknown_fields = true }) catch
            return respond(fd, "400 Bad Request", json_type, try json(arena, Shown{ .ok = false, .text = "That wasn't understood." }));
        const shown = p.step(arena, action, body) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Over => {
                if (p.taken) _ = p.tell(arena, "the handoff ended before the user finished, because the browser closed or the time ran out. Ask how they'd like to go on");
                p.over = true;
                return respond(fd, "401 Unauthorized", json_type, gone);
            },
            else => Shown{ .ok = false, .text = "The browser didn't answer. Try again." },
        };
        if (p.taken) p.until = @min(p.last, ticks(p.io) + idle_ms);
        respond(fd, "200 OK", json_type, try json(arena, shown));
    }

    /// Nobody came, or nobody's been there for a while.
    fn expire(p: *Page, arena: Allocator) void {
        p.over = true;
        if (!p.taken) return;
        // Should this fail, the host still cleans up before any agent's request.
        _ = p.host(arena, .{ .op = .end }) catch {};
        _ = p.tell(arena, "the handoff ran out of time and cinnamon took the tab back. Ask how they'd like to go on");
    }

    /// Whether the connection has more to say.
    fn read(p: *Page, arena: Allocator, c: *Connection) !bool {
        const n = linux.recvfrom(c.fd, c.buf[c.len..].ptr, c.buf.len - c.len, 0, null, null);
        if (posix.errno(n) == .INTR) return true;
        if (posix.errno(n) != .SUCCESS or n == 0) return false;
        c.len += n;
        // It can hold a password.
        const request_ = parseRequest(c.buf[0..c.len]) catch |err| {
            respond(c.fd, if (err == error.TooLong) "413 Content Too Large" else "400 Bad Request", "application/json", "{\"ok\":false,\"text\":\"That's too long or wasn't understood.\"}");
            return false;
        } orelse return true;
        try p.handle(arena, c.fd, request_);
        return false;
    }

    fn close(p: *Page, c: *Connection) void {
        _ = linux.close(c.fd);
        std.crypto.secureZero(u8, &c.buf);
        p.gpa.destroy(c);
    }

    fn serve(p: *Page, listener: *Io.net.Server) !void {
        var connections: std.ArrayList(*Connection) = .empty;
        defer for (connections.items) |c| p.close(c);
        var scratch: std.heap.ArenaAllocator = .init(p.gpa);
        defer scratch.deinit();
        while (!p.over) {
            _ = scratch.reset(.retain_capacity);
            const left = p.until - ticks(p.io);
            if (left <= 0) return p.expire(scratch.allocator());
            var fds: [max_connections + 1]posix.pollfd = undefined;
            fds[0] = .{ .fd = platform.fdOfHandle(listener.socket.handle), .events = posix.POLL.IN, .revents = 0 };
            for (connections.items, 1..) |c, i| fds[i] = .{ .fd = c.fd, .events = posix.POLL.IN, .revents = 0 };
            const open = connections.items.len;
            _ = try posix.poll(fds[0 .. open + 1], @intCast(@min(left, 60_000)));
            var i = open;
            while (i > 0) {
                i -= 1;
                if (fds[i + 1].revents == 0) continue;
                const c = connections.items[i];
                if (!p.over and try p.read(scratch.allocator(), c)) continue;
                _ = connections.orderedRemove(i);
                p.close(c);
            }
            if (fds[0].revents == 0) continue;
            const stream = listener.accept(p.io) catch continue;
            const wait: linux.timeval = .{ .sec = 10, .usec = 0 };
            _ = linux.setsockopt(platform.fdOfHandle(stream.socket.handle), linux.SOL.SOCKET, linux.SO.SNDTIMEO, @ptrCast(&wait), @sizeOf(linux.timeval));
            // The one that's said nothing for longest makes room.
            if (connections.items.len == max_connections) p.close(connections.orderedRemove(0));
            const c = try p.gpa.create(Connection);
            c.* = .{ .fd = platform.fdOfHandle(stream.socket.handle) };
            try connections.append(p.gpa, c);
        }
    }
};

/// `--sairen-browser-handoff`, which the host starts with its job on stdin.
pub fn serve(gpa: Allocator, arena: Allocator, io: Io) !u8 {
    const ignore: posix.Sigaction = .{ .handler = .{ .handler = posix.SIG.IGN }, .mask = posix.sigemptyset(), .flags = 0 };
    posix.sigaction(.PIPE, &ignore, null);
    const job = try std.json.parseFromSliceLeaky(Job, arena, try browser.readFrame(arena, 0), .{});
    var loopback = try Io.net.IpAddress.parse("127.0.0.1", job.port);
    // Reusing an address also lets two servers share one, so look first.
    if (job.port != 0) if (loopback.connect(io, .{ .mode = .stream })) |taken| {
        taken.close(io);
        try browser.writeFrame(1, &.{"0"});
        return 1;
    } else |_| {};
    var listener = loopback.listen(io, .{ .reuse_address = job.port != 0 }) catch {
        try browser.writeFrame(1, &.{"0"});
        return 1;
    };
    defer listener.deinit(io);
    var page: Page = .{ .gpa = gpa, .io = io, .job = job, .session = try newKey(io), .until = ticks(io) + offer_ms };
    try browser.writeFrame(1, &.{try std.fmt.allocPrint(arena, "{d}", .{listener.socket.address.getPort()})});
    try page.serve(&listener);
    return 0;
}

test "a lease is one agent's offer, and runs out however busy it is" {
    const t = std.testing;
    const lease: Key = @splat('a');
    var s: State = .{};
    try t.expect(!s.holds(&lease, 0));
    try s.offer("7", 3, lease, 0);
    try t.expectError(error.Taken, s.offer("8", 4, lease, 1));
    try s.offer("7", 5, lease, 1);
    try t.expect(s.holds(&lease, 2) and !s.holds(&@as(Key, @splat('b')), 2) and !s.holds("", 2));
    try t.expect(!s.holds(&lease, 1 + offer_ms));
    s.take(10);
    try t.expectError(error.Taken, s.offer("7", 5, lease, 11));
    try t.expect(s.holds(&lease, 9 + idle_ms) and !s.holds(&lease, 10 + idle_ms + grace_ms));
    s.renew(whole_ms);
    try t.expect(s.holds(&lease, 9 + whole_ms) and !s.holds(&lease, 10 + whole_ms + grace_ms));
}

test "a tab's site is its address's, whatever its title says" {
    const t = std.testing;
    const tab = current("4: Other https://other.example/\n12 (current): Sign in https://bank.example https://me@evil.example/login?next=https://bank.example").?;
    try t.expectEqual(12, tab.tab);
    try t.expectEqualStrings("evil.example", tab.site);
    try t.expect(current("4: A (current): b https://a.test/") == null);
    try t.expect(current("no tabs") == null);
}

test "a request waits for all of its body" {
    const t = std.testing;
    const text = "POST /type?x HTTP/1.1\r\nAuthorization: Bearer abc\r\nContent-Length: 4\r\n\r\n{\"a\"";
    try t.expect(try parseRequest(text[0 .. text.len - 1]) == null);
    const r = (try parseRequest(text)).?;
    try t.expectEqualStrings("/type", r.path);
    try t.expectEqualStrings("abc", r.key);
    try t.expectEqualStrings("{\"a\"", r.body);
    try t.expectError(error.TooLong, parseRequest("POST / HTTP/1.1\r\nContent-Length: 99999999\r\n\r\n"));
    try t.expectError(error.Bad, parseRequest("PUT / HTTP/1.1\r\n\r\n"));
}

test "only a plain https address is public, and only a link is shown" {
    const t = std.testing;
    try t.expectEqualStrings("https://me.ts.net/x", publicUrl(" https://me.ts.net/x/ ").?);
    for ([_][]const u8{ "http://me.test", "https://", "https://a.test/#b", "https://a@b.test", "https://a b" }) |bad| try t.expect(publicUrl(bad) == null);
    try t.expectEqualStrings("bank.test", Notice.parse("bank.test\thttps://me.test/#k").?.site);
    try t.expect(Notice.parse("bank.test\tfile:///etc/passwd") == null);
    try t.expect(Notice.parse("bank.test\thttps://me.test/\x1b[2J") == null);
}
