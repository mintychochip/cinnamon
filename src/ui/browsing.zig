//! What the agent is doing in the user's browser, for the panel above the
//! composer. Each `m.browser` call reports its start and its end on the
//! script's fd 3, and the panel outlives the calls: between two scripts the
//! agent still has the tab, and that's worth seeing too.
//!
//! The reports say where and what, never the text being typed, the source
//! being run, or a URL's query, since any of them can hold a secret.

const std = @import("std");
const Allocator = std.mem.Allocator;
const linux = @import("platform").linux;
const tui = @import("tui");
const change = @import("../tools/change.zig");
const Browsing = @This();

const dim: tui.Style = .{ .dim = true };
const max_calls = 8;

pub const Op = enum {
    open,
    read,
    changes,
    click,
    type,
    capture,
    key,
    wait,
    shot,
    eval,
    back,
    close,

    const Words = struct { doing: []const u8, did: []const u8, plain: []const u8 };
    fn words(op: Op) Words {
        return switch (op) {
            .open => .{ .doing = "opening", .did = "opened", .plain = "open" },
            .read => .{ .doing = "reading the page", .did = "read the page", .plain = "read the page" },
            .changes => .{ .doing = "checking what changed", .did = "checked what changed", .plain = "check what changed" },
            .click => .{ .doing = "clicking", .did = "clicked", .plain = "click" },
            .type => .{ .doing = "typing in", .did = "typed in", .plain = "type in" },
            .capture => .{ .doing = "capturing a key for", .did = "captured a key for", .plain = "capture a key for" },
            .key => .{ .doing = "pressing", .did = "pressed", .plain = "press" },
            .wait => .{ .doing = "waiting for", .did = "found", .plain = "find" },
            .shot => .{ .doing = "taking a screenshot", .did = "took a screenshot", .plain = "take a screenshot" },
            .eval => .{ .doing = "running JavaScript", .did = "ran JavaScript", .plain = "run JavaScript" },
            .back => .{ .doing = "going back", .did = "went back", .plain = "go back" },
            .close => .{ .doing = "closing the tab", .did = "closed the tab", .plain = "close the tab" },
        };
    }

    /// Looking leaves the page as it was; the rest can change something.
    fn looks(op: Op) bool {
        return switch (op) {
            .read, .changes, .wait, .shot => true,
            else => false,
        };
    }
};

// -- Worker side ------------------------------------------------------------

/// One `m.browser` command line, as much of it as anyone gets to see.
pub const Action = struct {
    op: Op,
    tab: []const u8 = "",
    target: []const u8 = "",

    /// Null for `tabs` and for anything that isn't a command.
    pub fn parse(arena: Allocator, args: []const []const u8) !?Action {
        const at: usize = if (args.len >= 3 and std.mem.eql(u8, args[0], "-t")) 2 else 0;
        if (args.len <= at) return null;
        const op = if (std.mem.eql(u8, args[at], "capture-key"))
            Op.capture
        else
            std.meta.stringToEnum(Op, args[at]) orelse return null;
        const first = if (args.len > at + 1) args[at + 1] else "";
        return .{ .op = op, .tab = if (at > 0) args[1] else "", .target = switch (op) {
            .open => place(first),
            .key, .capture => first,
            .click, .type => target: {
                const named = if (numbered(first)) try std.fmt.allocPrint(arena, "control {s}", .{first}) else try quoted(arena, first);
                // Where the scope goes, past the text a type carries.
                const in = at + @as(usize, if (op == .click) 2 else 3);
                if (args.len != in + 2 or !std.mem.eql(u8, args[in], "--in")) break :target named;
                break :target try std.fmt.allocPrint(arena, "{s} in \"{s}\"", .{ named, args[in + 1] });
            },
            .wait => try quoted(arena, first),
            else => "",
        } };
    }

    /// `click "Save"`, for the row of the script that will do it.
    pub fn summary(action: Action, arena: Allocator) ![]const u8 {
        return std.mem.concat(arena, u8, &.{ "browser ", action.op.words().plain, if (action.target.len > 0) " " else "", action.target });
    }
};

fn numbered(text: []const u8) bool {
    for (text) |c| if (!std.ascii.isDigit(c) and c != '.') return false;
    return text.len > 0;
}

fn quoted(arena: Allocator, text: []const u8) ![]const u8 {
    return if (text.len == 0) "" else std.fmt.allocPrint(arena, "\"{s}\"", .{text});
}

/// A URL without its scheme, login, query and fragment.
pub fn place(url: []const u8) []const u8 {
    var rest = url[0 .. std.mem.findAny(u8, url, "?#") orelse url.len];
    if (std.mem.find(u8, rest, "://")) |at| rest = rest[at + 3 ..];
    const host = std.mem.findScalar(u8, rest, '/') orelse rest.len;
    if (std.mem.findScalarLast(u8, rest[0..host], '@')) |at| rest = rest[at + 1 ..];
    return std.mem.trimEnd(u8, rest, "/");
}

const Page = struct { tab: []const u8 = "", title: []const u8 = "", place: []const u8 = "", target: []const u8 = "" };

/// Where a successful call left the browser, from the reply the model reads.
fn pageOf(op: Op, reply: []const u8) Page {
    var lines = std.mem.splitScalar(u8, reply, '\n');
    const first = lines.first();
    const second = lines.next() orelse return .{};
    if (op == .read) {
        if (!std.mem.startsWith(u8, second, "http://") and !std.mem.startsWith(u8, second, "https://")) return .{};
        return .{ .title = first, .place = place(second) };
    }
    if (op == .eval or op == .changes or op == .shot or op == .capture or !std.mem.startsWith(u8, second, "tab ")) return .{};
    const colon = std.mem.find(u8, second, ": ") orelse return .{};
    const about = second[colon + 2 ..];
    const space = std.mem.findScalarLast(u8, about, ' ') orelse return .{};
    var page: Page = .{ .tab = second["tab ".len..colon], .title = about[0..space], .place = place(about[space + 1 ..]) };
    // `clicked [3 button "Save"]` names what a bare number only points at.
    if (op == .click or op == .type) if (std.mem.findScalar(u8, first, '[')) |open| {
        const label = first[open + 1 ..];
        // A field's value follows its name, and stays here.
        const end = std.mem.find(u8, label, " = ") orelse std.mem.findScalarLast(u8, label, ']') orelse label.len;
        const number = std.mem.findScalar(u8, label[0..end], ' ') orelse return page;
        page.target = label[number + 1 .. end];
    };
    return page;
}

/// Errors name a control the way a read does, with what's in it. That
/// value ends where the label does, so a quote inside it can't end it early.
fn withoutValues(arena: Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var rest = text;
    while (std.mem.find(u8, rest, " = \"")) |at| {
        try out.appendSlice(arena, rest[0..at]);
        const value = rest[at + 4 ..];
        const end = std.mem.find(u8, value, "\"]") orelse std.mem.find(u8, value, "\" (disabled)]") orelse return out.items;
        rest = value[end + 1 ..];
    }
    try out.appendSlice(arena, rest);
    return out.items;
}

fn report(arena: Allocator, env: *const std.process.Environ.Map, fields: []const []const u8) void {
    const depth = std.fmt.parseInt(u8, env.get("CINNAMON_AGENT_DEPTH") orelse "0", 10) catch 0;
    var out: std.ArrayList(u8) = .empty;
    out.print(arena, "browser\t{d}\t{d}", .{ linux.getpid(), depth }) catch return;
    for (fields) |field| {
        out.append(arena, '\t') catch return;
        change.appendField(&out, arena, field, max_text) catch return;
    }
    change.sendLine(arena, out.items);
}

pub fn started(arena: Allocator, env: *const std.process.Environ.Map, action: Action) void {
    report(arena, env, &.{ "start", @tagName(action.op), action.tab, action.target });
}

pub fn ended(arena: Allocator, env: *const std.process.Environ.Map, action: Action, ok: bool, reply: []const u8) void {
    const page: Page = if (ok) pageOf(action.op, reply) else .{};
    // These two failures can quote what was typed or run.
    const secret = action.op == .type or action.op == .eval or action.op == .capture;
    const line = reply[0 .. std.mem.findScalar(u8, reply, '\n') orelse reply.len];
    const reason = if (ok or secret) "" else if (std.mem.startsWith(u8, line, "error: ")) line["error: ".len..] else line;
    report(arena, env, &.{
        "done",                                                  @tagName(action.op),                       if (page.tab.len > 0) page.tab else action.tab,
        if (page.target.len > 0) page.target else action.target, if (ok) "1" else "0",                      page.place,
        page.title,                                              withoutValues(arena, reason) catch return,
    });
}

// -- Interface side ---------------------------------------------------------

const max_text = 160;
const Text = struct {
    // A clipped field ends in a three-byte ellipsis.
    buf: [max_text + 3]u8 = undefined,
    len: usize = 0,

    /// Scripts can write to the pipe too, so nothing about a field is a given.
    fn set(t: *Text, text: []const u8) void {
        var end = @min(text.len, t.buf.len);
        while (end > 0 and end < text.len and text[end] & 0xC0 == 0x80) end -= 1;
        t.len = 0;
        if (!std.unicode.utf8ValidateSlice(text[0..end])) return;
        @memcpy(t.buf[0..end], text[0..end]);
        t.len = end;
    }
    fn slice(t: *const Text) []const u8 {
        return t.buf[0..t.len];
    }
};

const Call = struct { pid: u32, op: Op, nested: bool, since: i64, target: Text };
const Outcome = enum { ok, failed, stopped };
const Last = struct { op: Op, outcome: Outcome, nested: bool, target: Text, reason: Text };

/// Calls queue in the browser, so the first is the one being served.
calls: [max_calls]Call = undefined,
waiting: usize = 0,
last: ?Last = null,
tab: Text = .{},
title: Text = .{},
where: Text = .{},
closed: bool = false,
steps: usize = 0,
failures: usize = 0,

/// One report, everything after its kind. False when it changed nothing.
pub fn apply(b: *Browsing, line: []const u8, now: i64) bool {
    var fields = std.mem.splitScalar(u8, line, '\t');
    const pid = std.fmt.parseInt(u32, fields.first(), 10) catch return false;
    const depth = std.fmt.parseInt(u8, fields.next() orelse return false, 10) catch return false;
    const phase = fields.next() orelse return false;
    const op = std.meta.stringToEnum(Op, fields.next() orelse return false) orelse return false;
    const tab = fields.next() orelse return false;
    const target = fields.next() orelse return false;
    const at = for (b.calls[0..b.waiting], 0..) |call, i| {
        if (call.pid == pid) break i;
    } else null;
    if (std.mem.eql(u8, phase, "start")) {
        if (at != null or b.waiting == max_calls) return false;
        const call = &b.calls[b.waiting];
        call.* = .{ .pid = pid, .op = op, .nested = depth > 0, .since = now, .target = .{} };
        call.target.set(target);
        b.waiting += 1;
        return true;
    }
    if (!std.mem.eql(u8, phase, "done")) return false;
    const ok = std.mem.eql(u8, fields.next() orelse return false, "1");
    const where = fields.next() orelse return false;
    const title = fields.next() orelse return false;
    const i = at orelse return false;
    std.mem.copyForwards(Call, b.calls[i .. b.waiting - 1], b.calls[i + 1 .. b.waiting]);
    b.waiting -= 1;
    // The next one starts being served now, not when it joined the queue.
    if (i == 0 and b.waiting > 0) b.calls[0].since = now;
    b.last = .{ .op = op, .outcome = if (ok) .ok else .failed, .nested = depth > 0, .target = .{}, .reason = .{} };
    b.last.?.target.set(target);
    b.last.?.reason.set(fields.rest());
    if (!ok) {
        b.failures += 1;
        return true;
    }
    b.steps += 1;
    // Another tab's old address would be worse than none.
    if (tab.len > 0 and !std.mem.eql(u8, tab, b.tab.slice())) {
        b.tab.set(tab);
        if (op != .close) {
            b.where.set("");
            b.title.set("");
        }
    }
    if (where.len > 0) {
        b.where.set(where);
        b.title.set(title);
    }
    b.closed = op == .close;
    return true;
}

/// The script ended, and a killed one can't report the call it was in.
pub fn stop(b: *Browsing) void {
    if (b.waiting == 0) return;
    const call = &b.calls[0];
    b.last = .{ .op = call.op, .outcome = .stopped, .nested = call.nested, .target = call.target, .reason = .{} };
    b.waiting = 0;
}

pub fn activeCall(b: *const Browsing) ?struct { looks: bool, since: i64 } {
    if (b.waiting == 0) return null;
    const call = &b.calls[0];
    return .{ .looks = call.op.looks(), .since = call.since };
}

pub fn rows(b: *const Browsing) usize {
    if (b.waiting == 0 and (b.last == null or b.closed)) return 0;
    return if (b.where.len > 0) 2 else 1;
}

fn sentence(buf: []u8, verb: []const u8, target: []const u8, reason: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "{s}{s}{s}{s}{s}", .{
        verb, if (target.len > 0) " " else "", target, if (reason.len > 0) ": " else "", reason,
    }) catch unreachable;
}

const State = struct { glyph: []const u8, style: tui.Style, text: []const u8, quiet: bool = false };

fn state(b: *const Browsing, buf: []u8, now: i64) State {
    if (b.waiting > 0) {
        const call = &b.calls[0];
        return .{
            .glyph = if (@mod(@divTrunc(now - call.since, 480), 2) == 0) "◉" else "◎",
            // The transcript's colours: cyan looked, orange changed something.
            .style = .{ .fg = if (call.op.looks()) .cyan else tui.colors.running, .bold = true },
            .text = sentence(buf, call.op.words().doing, call.target.slice(), ""),
        };
    }
    const last = &b.last.?;
    const words = last.op.words();
    var verb: [48]u8 = undefined;
    return switch (last.outcome) {
        .ok => .{ .glyph = "◎", .style = dim, .quiet = true, .text = sentence(buf, words.did, last.target.slice(), "") },
        .failed => .{ .glyph = "✗", .style = .{ .fg = .red, .bold = true }, .text = sentence(buf, std.fmt.bufPrint(&verb, "couldn't {s}", .{words.plain}) catch unreachable, last.target.slice(), last.reason.slice()) },
        .stopped => .{ .glyph = "◎", .style = .{ .fg = .yellow }, .text = sentence(buf, std.fmt.bufPrint(&verb, "stopped {s}", .{words.doing}) catch unreachable, last.target.slice(), "") },
    };
}

pub const globe_step_ms = 60;
const globe_count = 12;

fn globeFrames(comptime color: []const u8) [globe_count][]const u8 {
    @setEvalBranchQuota(200_000);
    var all: [globe_count][]const u8 = undefined;
    for (&all, 0..) |*source, i| {
        const phase = @as(f64, @floatFromInt(i)) / globe_count * std.math.pi;
        const m1: u32 = @max(8, @as(u32, @intFromFloat(@round(@abs(@cos(phase)) * 200))));
        const m2: u32 = @max(8, @as(u32, @intFromFloat(@round(@abs(@sin(phase)) * 200))));
        source.* = std.fmt.comptimePrint(
            "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 640 640\"><g fill=\"none\" stroke=\"{s}\">" ++
                "<circle cx=\"270\" cy=\"320\" r=\"200\" stroke-width=\"30\"/>" ++
                "<ellipse cx=\"270\" cy=\"320\" rx=\"{d}\" ry=\"200\" stroke-width=\"22\" stroke-opacity=\"0.88\"/>" ++
                "<ellipse cx=\"270\" cy=\"320\" rx=\"{d}\" ry=\"200\" stroke-width=\"18\" stroke-opacity=\"0.42\"/>" ++
                "<line x1=\"70\" y1=\"320\" x2=\"470\" y2=\"320\" stroke-width=\"22\"/>" ++
                "<line x1=\"97\" y1=\"220\" x2=\"443\" y2=\"220\" stroke-width=\"16\" stroke-opacity=\"0.5\"/>" ++
                "<line x1=\"97\" y1=\"420\" x2=\"443\" y2=\"420\" stroke-width=\"16\" stroke-opacity=\"0.5\"/>" ++
                "</g></svg>",
            .{ color, m1, m2 },
        );
    }
    return all;
}

/// Wireframe globe frames: cyan when reading/looking, orange when acting.
pub const read_frames: [globe_count][]const u8 = globeFrames("#5ccfe6");
pub const act_frames: [globe_count][]const u8 = globeFrames("#e8825f");

pub fn globeAt(elapsed: i64) usize {
    return @intCast(@mod(@divFloor(elapsed, globe_step_ms), globe_count));
}

/// What it's doing, then where. With one row the address follows the
/// action, and a narrow pane gives up the count, then the title.
pub fn draw(b: *const Browsing, view: tui.View, x: usize, given: usize, now: i64, picture: ?*tui.Picture) !void {
    if (given == 0 or b.rows() == 0 or view.cols <= x + 2) return;
    var buf: [512]u8 = undefined;
    const s = b.state(&buf, now);
    if (b.waiting > 0 and picture != null) {
        try picture.?.drawHeld(view.sub(x, 0, 2, 1), .{ .cols = 2, .rows = 1 });
    } else {
        _ = try view.text(x, 0, s.glyph, s.style);
    }
    const body = x + 2;
    var side_buf: [64]u8 = undefined;
    const side = b.aside(&side_buf, now);
    const side_width = tui.textWidth(side);
    const roomy = side.len > 0 and view.cols >= body + 40 + side_width;
    const right = if (roomy) view.cols - side_width - 2 else view.cols;
    if (roomy) _ = try view.text(right + 2, 0, side, dim);
    var at = body;
    const nested = if (b.waiting > 0) b.calls[0].nested else b.last.?.nested;
    for ([_]struct { []const u8, tui.Style }{
        .{ "Browser", .{ .bold = true } },
        .{ if (nested) " (subagent)" else "", dim },
        .{ "  ", .{} },
        .{ s.text, if (s.quiet) dim else .{} },
        .{ if (given == 1 and b.where.len > 0) " · " else "", dim },
        .{ if (given == 1) b.where.slice() else "", .{ .fg = .blue } },
    }) |part| {
        if (at >= right) return;
        at += try tui.drawPreview(view.sub(at, 0, right - at, 1), part[0], part[1]);
    }
    if (given < 2) return;
    at = body + try tui.drawPreview(view.sub(body, 1, view.cols - body, 1), b.where.slice(), .{ .fg = .blue });
    if (b.title.len == 0 or view.cols < at + 12) return;
    at += try view.text(at, 1, " · ", dim);
    _ = try tui.drawPreview(view.sub(at, 1, view.cols - at, 1), b.title.slice(), dim);
}

fn aside(b: *const Browsing, buf: []u8, now: i64) []const u8 {
    var w = std.Io.Writer.fixed(buf);
    if (b.waiting > 1) w.print("+{d} queued", .{b.waiting - 1}) catch unreachable;
    if (b.waiting > 0) {
        const seconds = @divTrunc(@max(0, now - b.calls[0].since), 1000);
        if (seconds > 0) w.print("{s}{d}s", .{ if (w.end > 0) " · " else "", seconds }) catch unreachable;
    }
    if (w.end == 0) b.count(&w);
    return w.buffered();
}

fn count(b: *const Browsing, w: *std.Io.Writer) void {
    if (b.steps > 0) w.print("{d} {s}", .{ b.steps, if (b.steps == 1) "step" else "steps" }) catch unreachable;
    if (b.failures > 0) w.print("{s}{d} failed", .{ if (b.steps > 0) " · " else "", b.failures }) catch unreachable;
}

pub const Settled = struct { ok: bool, text: []const u8 };

/// The line the turn leaves behind, or null when it never used a browser.
/// A tab stays connected after the turn, until someone closes or takes it.
pub fn settle(b: *Browsing, buf: *[512]u8) ?Settled {
    b.stop();
    if (b.last == null) return null;
    if (b.steps == 0) return .{ .ok = false, .text = b.state(buf, 0).text };
    var w = std.Io.Writer.fixed(buf);
    if (b.where.len > 0) w.print("{s} · ", .{b.where.slice()}) catch unreachable;
    b.count(&w);
    if (!b.closed) w.writeAll(" · tab still connected") catch unreachable;
    return .{ .ok = true, .text = w.buffered() };
}

test "browser actions name their target and keep secrets out" {
    const testing = std.testing;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    for ([_]struct { []const []const u8, []const u8 }{
        .{ &.{ "open", "https://me:pw@shop.test/cart/?token=abc#x" }, "browser open shop.test/cart" },
        .{ &.{ "open", "localhost:3000" }, "browser open localhost:3000" },
        .{ &.{ "type", "Email", "hunter2" }, "browser type in \"Email\"" },
        .{ &.{ "type", "Email", "hunter2", "--in", "Billing" }, "browser type in \"Email\" in \"Billing\"" },
        .{ &.{ "click", "Delete", "--in", "Invoice 42" }, "browser click \"Delete\" in \"Invoice 42\"" },
        .{ &.{ "-t", "7", "click", "1.2" }, "browser click control 1.2" },
        .{ &.{ "eval", "steal('hunter2')" }, "browser run JavaScript" },
        .{ &.{ "read", "goal" }, "browser read the page" },
    }) |case| try testing.expectEqualStrings(case[1], try (try Action.parse(a, case[0])).?.summary(a));
    for ([_][]const []const u8{ &.{"tabs"}, &.{}, &.{"-t"}, &.{ "bogus", "x" } }) |args|
        try testing.expectEqual(null, try Action.parse(a, args));

    const page = pageOf(.type, "filled [4 text \"Card\" = \"4242\"]\ntab 9: My Shop https://shop.test/pay?id=1");
    try testing.expectEqualStrings("text \"Card\"", page.target);
    try testing.expectEqualStrings("My Shop", page.title);
    try testing.expectEqualStrings("shop.test/pay", page.place);
    try testing.expectEqualStrings("9", page.tab);
    try testing.expectEqualStrings("shop.test", pageOf(.read, "Shop\nhttps://shop.test/\n\n# Order").place);
    try testing.expectEqualStrings("[4 text \"Card\"] is covered by <div>", try withoutValues(a, "[4 text \"Card\" = \"42\"42\"] is covered by <div>"));
    try testing.expectEqualStrings("", pageOf(.eval, "x\ntab 1: a https://b").place);
}

test "a browser panel follows calls, tabs, failures and the script's end" {
    const testing = std.testing;
    var b: Browsing = .{};
    var buf: [512]u8 = undefined;
    try testing.expectEqual(null, b.settle(&buf));
    try testing.expect(b.apply("1\t0\tstart\topen\t\tshop.test", 0));
    try testing.expect(!b.apply("1\t0\tstart\topen\t\tshop.test", 0));
    try testing.expect(!b.apply("9\t0\tdone\topen\t\tx\t1\tx\tx\t", 0));
    try testing.expect(b.apply("2\t0\tstart\tclick\t\t\"Buy\"", 10));
    try testing.expectEqualStrings("opening shop.test", b.state(&buf, 0).text);
    try testing.expect(b.apply("1\t0\tdone\topen\t9\tshop.test\t1\tshop.test\tShop\t", 5000));
    try testing.expectEqual(5000, b.calls[0].since);
    try testing.expectEqual(2, b.rows());
    try testing.expect(b.apply("2\t0\tdone\tclick\t\t\"Buy\"\t0\t\t\tit is disabled", 6000));
    try testing.expectEqualStrings("couldn't click \"Buy\": it is disabled", b.state(&buf, 0).text);
    // Reading a different tab can't keep the first one's address.
    try testing.expect(b.apply("3\t0\tstart\tshot\t12\t", 0));
    try testing.expect(b.apply("3\t0\tdone\tshot\t12\t\t1\t\t\t", 0));
    try testing.expectEqual(0, b.where.len);
    try testing.expect(b.apply("4\t0\tstart\twait\t\t\"Paid\"", 0));
    b.stop();
    try testing.expectEqualStrings("stopped waiting for \"Paid\"", b.state(&buf, 0).text);
    try testing.expectEqualStrings("2 steps · 1 failed · tab still connected", b.settle(&buf).?.text);
    try testing.expect(b.apply("5\t0\tstart\tclose\t\t", 0));
    try testing.expect(b.apply("5\t0\tdone\tclose\t\t\t1\t\t\t", 0));
    try testing.expectEqual(0, b.rows());
    try testing.expectEqualStrings("3 steps · 1 failed", b.settle(&buf).?.text);
    for ([_][]const u8{ "", "x", "1", "1\t0", "1\t0\tstart", "1\t0\tstart\tnope\t\t", "1\t0\tdone\topen\t\t" }) |bad|
        try testing.expect(!b.apply(bad, 0));
}

test "browser globe frames animate cleanly in cyan and orange" {
    const testing = std.testing;
    var pictures = tui.Pictures.init(testing.allocator, true);
    defer pictures.deinit();
    for ([_][]const []const u8{ &read_frames, &act_frames }) |set| {
        for (set, 0..) |source, i| {
            const now = (try pictures.icon(source)).?;
            const next = (try pictures.icon(set[(i + 1) % globe_count])).?;
            try testing.expect(!std.mem.eql(u8, now.raster.rgba, next.raster.rgba));
            const r = now.raster;
            for (0..r.height) |y| for (r.width * 9 / 10..r.width) |x| try testing.expectEqual(0, r.rgba[(y * r.width + x) * 4 + 3]);
        }
    }
    try testing.expect(std.mem.find(u8, read_frames[0], "#5ccfe6") != null);
    try testing.expect(std.mem.find(u8, act_frames[0], "#e8825f") != null);
    try testing.expectEqual(0, globeAt(0));
    try testing.expectEqual(1, globeAt(globe_step_ms));
    try testing.expectEqual(0, globeAt(globe_step_ms * globe_count));
}
