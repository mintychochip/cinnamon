//! `m.ask`: one question or a batch, answered in the composer.
//!
//! The worker sends its question over the script's progress pipe (fd 3) and
//! waits on a private FIFO for the reply, so the script never touches the
//! terminal and concurrent callers can't take each other's answers. The
//! parent queues requests and shows one at a time; the script's timeout
//! pauses while a question is up, because thinking time isn't run time.

const std = @import("std");
const platform = @import("platform");
const posix = platform.posix;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;

const linux = @import("platform").linux;
const tui = @import("tui");

const tools = @import("../tools/tools.zig");

const max_options = 6;
const max_question_bytes = 600;
const max_option_bytes = 160;
const max_answer_bytes = 1000;
const max_queued = 16;

fn cleanText(text: []const u8) bool {
    if (!std.unicode.utf8ValidateSlice(text)) return false;
    var it = std.unicode.Utf8View.initUnchecked(text).iterator();
    while (it.nextCodepoint()) |cp| {
        if (cp < 0x20 or (cp >= 0x7f and cp <= 0x9f)) return false;
    }
    return true;
}

/// The reason a question won't run, or null when it will. Both ends check:
/// the worker so the model gets a useful error, the parent because fd 3 is
/// script-writable and gets the same suspicion as ordinary output.
fn validate(args: []const []const u8) ?[]const u8 {
    if (args.len == 0) return "m.ask needs a question: m.ask QUESTION [OPTION ...]";
    if (args.len == 2) return "m.ask needs at least two choices, or none for a typed answer";
    if (args.len > max_options + 1) return "m.ask accepts at most 6 choices";
    const question = std.mem.trim(u8, args[0], " ");
    if (question.len == 0) return "m.ask needs a non-empty question";
    if (question.len > max_question_bytes) return "m.ask questions are at most 600 bytes; ask something shorter";
    if (!cleanText(question)) return "m.ask questions must be one line of printable text";
    for (args[1..], 0..) |raw, i| {
        const option = std.mem.trim(u8, raw, " ");
        if (option.len == 0) return "m.ask choices must not be empty";
        if (option.len > max_option_bytes) return "m.ask choices are at most 160 bytes; keep them short";
        if (!cleanText(option)) return "m.ask choices must be one line of printable text";
        for (args[1..][0..i]) |other| {
            if (std.mem.eql(u8, option, std.mem.trim(u8, other, " "))) return "m.ask choices must be distinct";
        }
    }
    return null;
}

// -- Worker side --------------------------------------------------------------

fn writeAll(fd: posix.fd_t, bytes: []const u8) bool {
    var rest = bytes;
    while (rest.len > 0) {
        const rc = linux.write(fd, rest.ptr, rest.len);
        switch (posix.errno(rc)) {
            .SUCCESS => rest = rest[rc..],
            .INTR => continue,
            else => return false,
        }
    }
    return true;
}

const Answer = struct { question: []const u8, answer: ?[]const u8 };

pub fn request(arena: Allocator, io: Io, args: []const []const u8) error{OutOfMemory}!tools.Result {
    if (args.len == 0 or !std.mem.eql(u8, args[0], "--batch")) {
        if (validate(args)) |reason| return tools.failure(arena, "{s}", .{reason});
        return askOne(arena, io, args, false);
    }

    // Prepare the entire batch before asking the user for any input.
    const items = args[1..];
    var groups: std.ArrayList([][]const u8) = .empty;
    var start: usize = 0;
    for (0..items.len + 1) |i| {
        if (i < items.len and !std.mem.eql(u8, items[i], "--")) continue;
        if (groups.items.len == max_queued) return tools.failure(arena, "m.ask accepts at most {d} questions per batch", .{max_queued});
        const group = items[start..i];
        if (validate(group)) |reason| return tools.failure(arena, "question {d}: {s}", .{ groups.items.len + 1, reason });
        try groups.append(arena, try arena.dupe([]const u8, group));
        start = i + 1;
    }
    const answers = try arena.alloc(Answer, groups.items.len);
    for (groups.items, answers, 1..) |group, *result, n| {
        result.* = .{ .question = std.mem.trim(u8, group[0], " "), .answer = null };
        group[0] = try std.fmt.allocPrint(arena, "{d} of {d} — {s}", .{ n, answers.len, result.question });
        if (validate(group)) |reason| return tools.failure(arena, "question {d} including numbering: {s}", .{ n, reason });
    }
    for (groups.items, answers) |group, *result| {
        const reply = try askOne(arena, io, group, true);
        if (!reply.ok) return reply;
        if (reply.text.len != 0) result.answer = reply.text;
    }
    return .{ .ok = true, .text = try std.json.Stringify.valueAlloc(arena, answers, .{}) };
}

fn askOne(arena: Allocator, io: Io, args: []const []const u8, batch: bool) error{OutOfMemory}!tools.Result {
    if (posix.errno(linux.fcntl(3, linux.F.GETFD, 0)) != .SUCCESS)
        return tools.failure(arena, "m.ask requires an interactive parent session", .{});

    var id: [16]u8 = undefined;
    io.random(&id);
    if (comptime platform.is_windows) {
        const name = try std.fmt.allocPrint(arena, "{s}{s}", .{ platform.Reply.prefix, std.fmt.bytesToHex(id, .lower) });
        const pipe = platform.Reply.init(name) orelse return tools.failure(arena, "m.ask couldn't set up its reply channel", .{});
        const reply_fd = platform.fdOfHandle(pipe.handle);
        defer _ = linux.close(reply_fd);
        if (!try announce(arena, name, args, batch)) return tools.failure(arena, "m.ask couldn't reach the terminal", .{});
        if (!pipe.wait()) return tools.failure(arena, "m.ask lost its reply channel", .{});
        return receive(arena, reply_fd, batch);
    }
    const dir = try std.fmt.allocPrint(arena, "/tmp/sairen-ask-{s}", .{std.fmt.bytesToHex(id, .lower)});
    const dir_z = try arena.dupeSentinel(u8, dir, 0);
    if (posix.errno(linux.mkdir(dir_z, 0o700)) != .SUCCESS)
        return tools.failure(arena, "m.ask couldn't set up its reply channel", .{});
    defer _ = linux.rmdir(dir_z);
    const path = try std.fmt.allocPrint(arena, "{s}/answer", .{dir});
    const path_z = try arena.dupeSentinel(u8, path, 0);
    if (posix.errno(linux.mknod(path_z, linux.S.IFIFO | 0o600, 0)) != .SUCCESS)
        return tools.failure(arena, "m.ask couldn't set up its reply channel", .{});
    defer _ = linux.unlink(path_z);
    // Read-write, so the open doesn't wait for the parent and the reply
    // can't be missed between sending the question and listening for it.
    const fd_rc = linux.open(path_z, .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
    if (posix.errno(fd_rc) != .SUCCESS)
        return tools.failure(arena, "m.ask couldn't set up its reply channel", .{});
    const fd: posix.fd_t = @intCast(fd_rc);
    defer _ = linux.close(fd);

    if (!try announce(arena, path, args, batch))
        return tools.failure(arena, "m.ask couldn't reach the terminal", .{});
    return receive(arena, fd, batch);
}

fn announce(arena: Allocator, path: []const u8, args: []const []const u8, batch: bool) error{OutOfMemory}!bool {
    var line: std.ArrayList(u8) = .empty;
    try line.print(arena, "ask\t{d}\t{s}", .{ linux.getpid(), path });
    // An empty field before the nonempty question marks a skippable prompt.
    if (batch) try line.append(arena, '\t');
    for (args) |arg| {
        try line.append(arena, '\t');
        try line.appendSlice(arena, std.mem.trim(u8, arg, " "));
    }
    try line.append(arena, '\n');
    return writeAll(3, line.items);
}

fn receive(arena: Allocator, fd: posix.fd_t, batch: bool) error{OutOfMemory}!tools.Result {
    var reply: std.ArrayList(u8) = .empty;
    var buf: [512]u8 = undefined;
    while (std.mem.findScalar(u8, reply.items, '\n') == null) {
        const n = posix.read(fd, &buf) catch
            return tools.failure(arena, "m.ask lost its reply channel", .{});
        if (n == 0) return tools.failure(arena, "m.ask lost its reply channel", .{});
        try reply.appendSlice(arena, buf[0..n]);
        if (reply.items.len > max_answer_bytes + 64)
            return tools.failure(arena, "m.ask got an oversized reply", .{});
    }
    const whole = reply.items[0..std.mem.findScalar(u8, reply.items, '\n').?];
    if (std.mem.startsWith(u8, whole, "ok\t"))
        return .{ .ok = true, .text = whole[3..] };
    if (std.mem.eql(u8, whole, "cancel")) {
        if (batch) return .{ .ok = true, .text = "" };
        return tools.failure(arena, "the user cancelled the question; don't ask it again, make a reasonable choice or explain what you need", .{});
    }
    const reason = if (std.mem.startsWith(u8, whole, "error\t")) whole[6..] else "the question didn't reach the user";
    return tools.failure(arena, "{s}", .{reason});
}

// -- Parent side --------------------------------------------------------------

const Request = struct {
    reply: []u8,
    question: []u8,
    options: [][]u8,
    /// Asked by sairen itself for a client it drives, so the answer stays in
    /// this process.
    local: bool = false,
    /// Takes no typed answer, only a listed choice.
    fixed: bool = false,
    batch: bool = false,
    /// Several choices can be toggled before submitting.
    multi: bool = false,
    /// Parallel to `options` when `multi` is set; empty otherwise.
    checked: []bool = &.{},
    /// The choice highlighted when it comes up.
    start: usize = 0,

    fn deinit(r: *Request, gpa: Allocator) void {
        gpa.free(r.reply);
        gpa.free(r.question);
        for (r.options) |option| gpa.free(option);
        gpa.free(r.options);
        if (r.checked.len > 0) gpa.free(r.checked);
    }
};

pub fn sendReply(asked: []const u8, line: []const u8) void {
    var buf: [256]u8 = undefined;
    var host_buf: [256]u8 = undefined;
    const path = @import("../tools/sandbox.zig").hostPath(asked, &host_buf);
    if (path.len >= buf.len) return;
    if (comptime platform.is_windows) return platform.Reply.send(path, line);
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    // Non-blocking: a worker that died before listening must not hang the
    // terminal on a FIFO nobody will ever read.
    const rc = linux.open(@ptrCast(&buf), .{ .ACCMODE = .WRONLY, .NONBLOCK = true, .NOFOLLOW = true, .CLOEXEC = true }, 0);
    if (posix.errno(rc) != .SUCCESS) return;
    const fd: posix.fd_t = @intCast(rc);
    defer _ = linux.close(fd);
    // Only a pipe: a link in the directory could lead to any other file.
    if (posix.errno(linux.lseek(fd, 0, linux.SEEK.CUR)) != .SPIPE) return;
    _ = writeAll(fd, line);
}

const test_path = if (platform.is_windows) platform.Reply.prefix ++ "0123456789abcdef0123456789abcdef" else "/tmp/sairen-ask-0123456789abcdef0123456789abcdef/answer";

/// Only the shape the worker creates. A script writing to fd 3 by hand
/// can't point the terminal at arbitrary files.
pub fn replyPathOk(path: []const u8) bool {
    const prefix = if (platform.is_windows) platform.Reply.prefix else "/tmp/sairen-ask-";
    const suffix = if (platform.is_windows) "" else "/answer";
    if (!std.mem.startsWith(u8, path, prefix) or !std.mem.endsWith(u8, path, suffix)) return false;
    const id = path[prefix.len .. path.len - suffix.len];
    if (id.len != 32) return false;
    for (id) |c| if (!std.ascii.isHex(c)) return false;
    return true;
}

const accent: tui.Style = .{ .fg = .cyan, .bold = true };
// The composer's frame colour; cyan stays for the chosen answer.
const border: tui.Style = .{ .fg = tui.colors.accent };
const dim: tui.Style = .{ .dim = true };

/// A question for a client that draws it itself. Slices into the report.
pub const Shown = struct {
    path: []const u8,
    question: []const u8,
    options: [max_options][]const u8 = undefined,
    count: usize = 0,

    /// `rest` is what `Queue.enqueue` takes, checked the same way.
    pub fn parse(rest: []const u8) ?Shown {
        var fields = std.mem.splitScalar(u8, rest, '\t');
        const path = fields.next() orelse return null;
        if (!replyPathOk(path)) return null;
        if (std.mem.startsWith(u8, fields.rest(), "\t")) _ = fields.next();
        var args: [max_options + 1][]const u8 = undefined;
        var count: usize = 0;
        while (fields.next()) |field| : (count += 1) {
            if (count == args.len) return null;
            args[count] = field;
        }
        if (validate(args[0..count]) != null) return null;
        var shown: Shown = .{ .path = path, .question = args[0], .count = count - 1 };
        @memcpy(shown.options[0..shown.count], args[1..count]);
        return shown;
    }
};

pub const Queue = struct {
    placement: tui.Modal.Placement = .bottom,
    gpa: ?Allocator = null,
    current: ?Request = null,
    waiting: std.ArrayList(Request) = .empty,
    /// Answered questions the transcript hasn't committed yet.
    settled: std.ArrayList([]u8) = .empty,
    selected: usize = 0,
    text: std.ArrayList(u8) = .empty,
    cursor: usize = 0,
    /// The last local question's answer, until `takeLocal`.
    answered: ?Local = null,
    typed: std.ArrayList(u8) = .empty,
    picked: std.ArrayList(usize) = .empty,

    /// `typed` and `picked` are good until the next local question.
    pub const Local = union(enum) {
        chosen: usize,
        picked: struct { indices: []const usize, other: []const u8 = "" },
        typed: []const u8,
        dismissed,
    };

    pub const How = struct {
        /// The choice highlighted at first.
        start: usize = 0,
        /// Only the listed choices count, as for an approval.
        fixed: bool = false,
        /// One of several, so Esc skips it.
        skip: bool = false,
        /// Several choices can be toggled with Space or digits before Enter.
        multi: bool = false,
    };

    /// One at a time: the caller takes an answer before asking again.
    pub fn askLocal(q: *Queue, gpa: Allocator, question: []const u8, options: []const []const u8, how: How) error{OutOfMemory}!void {
        q.gpa = gpa;
        q.answered = null;
        try q.waiting.ensureUnusedCapacity(gpa, 1);
        const owned = try gpa.alloc([]u8, options.len);
        var made: usize = 0;
        errdefer {
            for (owned[0..made]) |option| gpa.free(option);
            gpa.free(owned);
        }
        for (options) |option| {
            owned[made] = try gpa.dupe(u8, option);
            made += 1;
        }
        const checked: []bool = if (how.multi and options.len > 0) try gpa.alloc(bool, options.len) else &.{};
        if (checked.len > 0) @memset(checked, false);
        errdefer if (checked.len > 0) gpa.free(checked);
        const entry: Request = .{
            .reply = &.{},
            .question = try gpa.dupe(u8, question),
            .options = owned,
            .local = true,
            .fixed = how.fixed,
            .batch = how.skip,
            .multi = how.multi,
            .checked = checked,
            .start = how.start,
        };
        if (q.current == null) {
            q.current = entry;
            q.resetInput();
        } else q.waiting.appendAssumeCapacity(entry);
    }

    /// Null while the question is still up. One that went away without an
    /// answer, as when the terminal closes, was dismissed.
    pub fn takeLocal(q: *Queue) ?Local {
        if (q.answered) |answer| {
            q.answered = null;
            return answer;
        }
        if (q.current) |r| if (r.local) return null;
        for (q.waiting.items) |r| if (r.local) return null;
        return .dismissed;
    }

    pub fn deinit(q: *Queue) void {
        const gpa = q.gpa orelse return;
        if (q.current) |*r| r.deinit(gpa);
        for (q.waiting.items) |*r| r.deinit(gpa);
        q.waiting.deinit(gpa);
        for (q.settled.items) |text| gpa.free(text);
        q.settled.deinit(gpa);
        q.typed.deinit(gpa);
        q.picked.deinit(gpa);
        q.text.deinit(gpa);
    }

    pub fn active(q: *const Queue) bool {
        return q.current != null;
    }

    /// `rest` is reply path, question and choices, tab-separated, as the
    /// worker sent it. Bad requests drop silently, like bad progress lines;
    /// a full queue still answers, so its worker doesn't wait forever.
    pub fn enqueue(q: *Queue, gpa: Allocator, rest: []const u8) bool {
        q.gpa = gpa;
        var fields = std.mem.splitScalar(u8, rest, '\t');
        const path = fields.next() orelse return false;
        if (!replyPathOk(path)) return false;
        const batch = std.mem.startsWith(u8, fields.rest(), "\t");
        if (batch) _ = fields.next();
        var args_buf: [max_options + 2][]const u8 = undefined;
        var count: usize = 0;
        while (fields.next()) |field| {
            if (count == args_buf.len) return false;
            args_buf[count] = field;
            count += 1;
        }
        if (validate(args_buf[0..count]) != null) return false;
        if (q.waiting.items.len >= max_queued) {
            sendReply(path, "error\ttoo many questions are already waiting\n");
            return false;
        }
        var entry: Request = .{
            .batch = batch,
            .reply = gpa.dupe(u8, path) catch return false,
            .question = gpa.dupe(u8, args_buf[0]) catch return false,
            .options = gpa.alloc([]u8, count - 1) catch return false,
        };
        for (args_buf[1..count], 0..) |option, i|
            entry.options[i] = gpa.dupe(u8, option) catch "";
        if (q.current == null) {
            q.current = entry;
            q.resetInput();
        } else q.waiting.append(gpa, entry) catch {
            entry.deinit(gpa);
            return false;
        };
        return true;
    }

    fn resetInput(q: *Queue) void {
        q.selected = if (q.current) |r| r.start else 0;
        q.text.clearRetainingCapacity();
        q.cursor = 0;
    }

    fn promote(q: *Queue) void {
        q.current = if (q.waiting.items.len > 0) q.waiting.orderedRemove(0) else null;
        q.resetInput();
    }

    /// The script ended or the terminal went away. Waiting workers get an
    /// answer either way, and nothing stays on screen for a dead script.
    pub fn dropAll(q: *Queue, reason: []const u8) void {
        const gpa = q.gpa orelse return;
        var line_buf: [128]u8 = undefined;
        const line = std.fmt.bufPrint(&line_buf, "error\t{s}\n", .{reason}) catch "cancel\n";
        if (q.current) |*r| {
            sendReply(r.reply, line);
            r.deinit(gpa);
            q.current = null;
        }
        for (q.waiting.items) |*r| {
            sendReply(r.reply, line);
            r.deinit(gpa);
        }
        q.waiting.clearRetainingCapacity();
        q.resetInput();
    }

    fn finish(q: *Queue, answer: ?[]const u8) void {
        const gpa = q.gpa.?;
        var entry = q.current.?;
        q.current = null;
        defer entry.deinit(gpa);
        if (entry.local) {
            q.answered = .dismissed;
            if (answer) |text| {
                for (entry.options, 0..) |option, i| {
                    if (!std.mem.eql(u8, option, text)) continue;
                    q.answered = .{ .chosen = i };
                    break;
                } else if (!entry.fixed) {
                    q.typed.clearRetainingCapacity();
                    if (q.typed.appendSlice(gpa, text)) |_| {
                        q.answered = .{ .typed = q.typed.items };
                    } else |_| {}
                }
            }
        }
        if (answer) |text| {
            var line: std.ArrayList(u8) = .empty;
            defer line.deinit(gpa);
            line.print(gpa, "ok\t{s}\n", .{text}) catch {};
            sendReply(entry.reply, line.items);
            if (std.fmt.allocPrint(gpa, "{s}\n› {s}", .{ entry.question, text })) |note|
                q.settled.append(gpa, note) catch gpa.free(note)
            else |_| {}
        } else {
            sendReply(entry.reply, "cancel\n");
            if (std.fmt.allocPrint(gpa, "{s}\n{s}", .{ entry.question, if (entry.batch) "Skipped." else "Cancelled." })) |note|
                q.settled.append(gpa, note) catch gpa.free(note)
            else |_| {}
        }
        q.promote();
    }

    fn finishMulti(q: *Queue) void {
        const gpa = q.gpa.?;
        var entry = q.current.?;
        const other = std.mem.trim(u8, q.text.items, " ");
        q.picked.clearRetainingCapacity();
        for (entry.checked, 0..) |on, i| if (on) q.picked.append(gpa, i) catch {};
        if (q.picked.items.len == 0 and other.len == 0) return;
        q.current = null;
        defer entry.deinit(gpa);
        q.typed.clearRetainingCapacity();
        if (other.len > 0) q.typed.appendSlice(gpa, other) catch {};
        if (entry.local) q.answered = .{ .picked = .{ .indices = q.picked.items, .other = q.typed.items } };
        var shown: std.ArrayList(u8) = .empty;
        defer shown.deinit(gpa);
        shown.print(gpa, "{s}\n› ", .{entry.question}) catch {};
        var first = true;
        for (q.picked.items) |i| {
            if (!first) shown.appendSlice(gpa, ", ") catch {};
            shown.appendSlice(gpa, entry.options[i]) catch {};
            first = false;
        }
        if (other.len > 0) {
            if (!first) shown.appendSlice(gpa, ", ") catch {};
            shown.appendSlice(gpa, other) catch {};
        }
        if (shown.toOwnedSlice(gpa)) |note|
            q.settled.append(gpa, note) catch gpa.free(note)
        else |_| {}
        q.promote();
    }

    fn custom(q: *const Queue) bool {
        return q.selected >= q.current.?.options.len;
    }

    /// The choices, and the typed answer where one is taken.
    fn answers(q: *const Queue) usize {
        const entry = &q.current.?;
        return entry.options.len + @intFromBool(!entry.fixed);
    }

    fn move(q: *Queue, down: bool) void {
        const rows = q.answers();
        q.selected = if (down) (q.selected + 1) % rows else (q.selected + rows - 1) % rows;
    }

    fn before(q: *const Queue, at: usize) usize {
        var i = at;
        if (i > 0) {
            i -= 1;
            while (i > 0 and q.text.items[i] & 0xc0 == 0x80) i -= 1;
        }
        return i;
    }

    fn after(q: *const Queue, at: usize) usize {
        var i = at;
        if (i < q.text.items.len) {
            i += 1;
            while (i < q.text.items.len and q.text.items[i] & 0xc0 == 0x80) i += 1;
        }
        return i;
    }

    fn insert(q: *Queue, bytes: []const u8) !void {
        const room = max_answer_bytes -| q.text.items.len;
        var clean: [max_answer_bytes]u8 = undefined;
        var n: usize = 0;
        var i: usize = 0;
        while (i < bytes.len and n < room) {
            const c = bytes[i];
            if (c < 0x80) {
                clean[n] = if (c < 0x20 or c == 0x7f) ' ' else c;
                n += 1;
                i += 1;
                continue;
            }
            const len = std.unicode.utf8ByteSequenceLength(c) catch {
                i += 1;
                continue;
            };
            if (i + len > bytes.len or n + len > room or !std.unicode.utf8ValidateSlice(bytes[i..][0..len])) {
                i += 1;
                continue;
            }
            const cp = std.unicode.utf8Decode(bytes[i..][0..len]) catch {
                i += 1;
                continue;
            };
            if (cp >= 0x7f and cp <= 0x9f) {
                i += len;
                continue;
            }
            @memcpy(clean[n..][0..len], bytes[i..][0..len]);
            n += len;
            i += len;
        }
        try q.text.insertSlice(q.gpa.?, q.cursor, clean[0..n]);
        q.cursor += n;
    }

    pub fn handle(q: *Queue, ev: tui.Event) !void {
        if (q.current == null) return;
        switch (ev) {
            .paste => |text| {
                if (q.current.?.fixed) return;
                q.selected = q.current.?.options.len;
                q.cursor = q.text.items.len;
                try q.insert(text);
            },
            .key => |pressed| try q.key(pressed),
            else => {},
        }
    }

    fn key(q: *Queue, pressed: tui.Key) !void {
        const entry = &q.current.?;
        switch (pressed.code) {
            .escape => return q.finish(null),
            .enter => {
                if (pressed.ctrl or pressed.alt) return;
                if (entry.multi) return q.finishMulti();
                if (!q.custom()) return q.finish(entry.options[q.selected]);
                const answer = std.mem.trim(u8, q.text.items, " ");
                if (answer.len > 0) q.finish(answer);
                return;
            },
            .up => return q.move(false),
            .down => return q.move(true),
            .tab => return q.move(!pressed.shift),
            .page_up => q.selected = 0,
            .page_down => q.selected = q.answers() - 1,
            else => {},
        }
        if (pressed.code == .character and pressed.ctrl) {
            switch (pressed.char) {
                'p' => return q.move(false),
                'n' => return q.move(true),
                else => {},
            }
        }
        // A digit picks (or toggles, in multi mode) a choice while one is
        // highlighted; Space toggles in multi mode; anything else printable
        // starts the typed answer, so the user never has to find Other first.
        if (!q.custom()) {
            if (pressed.code == .character and !pressed.ctrl and !pressed.alt) {
                if (entry.multi and pressed.char == ' ' and q.selected < entry.checked.len) {
                    entry.checked[q.selected] = !entry.checked[q.selected];
                    return;
                }
                if (pressed.char >= '1' and pressed.char <= '9') {
                    const at = pressed.char - '1';
                    if (at < entry.options.len) {
                        if (entry.multi) {
                            q.selected = at;
                            entry.checked[at] = !entry.checked[at];
                        } else q.finish(entry.options[at]);
                    }
                    return;
                }
                if (entry.fixed) return;
                q.selected = entry.options.len;
                q.cursor = q.text.items.len;
            } else return;
        }
        switch (pressed.code) {
            .backspace => {
                const from = q.before(q.cursor);
                q.text.replaceRangeAssumeCapacity(from, q.cursor - from, &.{});
                q.cursor = from;
            },
            .delete => q.text.replaceRangeAssumeCapacity(q.cursor, q.after(q.cursor) - q.cursor, &.{}),
            .left => q.cursor = q.before(q.cursor),
            .right => q.cursor = q.after(q.cursor),
            .home => q.cursor = 0,
            .end => q.cursor = q.text.items.len,
            .character => {
                if (pressed.ctrl) switch (pressed.char) {
                    'a' => q.cursor = 0,
                    'e' => q.cursor = q.text.items.len,
                    'u' => {
                        q.text.clearRetainingCapacity();
                        q.cursor = 0;
                    },
                    'k' => q.text.shrinkRetainingCapacity(q.cursor),
                    'w' => {
                        var from = q.cursor;
                        while (from > 0 and q.text.items[q.before(from)] == ' ') from = q.before(from);
                        while (from > 0 and q.text.items[q.before(from)] != ' ') from = q.before(from);
                        q.text.replaceRangeAssumeCapacity(from, q.cursor - from, &.{});
                        q.cursor = from;
                    },
                    else => {},
                } else if (!pressed.alt) {
                    var buf: [4]u8 = undefined;
                    const n = std.unicode.utf8Encode(pressed.char, &buf) catch return;
                    try q.insert(buf[0..n]);
                }
            },
            else => {},
        }
    }

    /// The slice of the typed answer that fits `cols`, keeping the cursor
    /// in it, and the cursor's column within that slice.
    fn window(q: *const Queue, cols: usize) struct { text: []const u8, col: usize } {
        if (cols == 0) return .{ .text = "", .col = 0 };
        var start: usize = 0;
        while (tui.textWidth(q.text.items[start..q.cursor]) >= cols) start = q.after(start);
        var end = q.cursor;
        while (end < q.text.items.len and tui.textWidth(q.text.items[start..q.after(end)]) <= cols)
            end = q.after(end);
        return .{ .text = q.text.items[start..end], .col = tui.textWidth(q.text.items[start..q.cursor]) };
    }

    pub fn draw(q: *Queue, canvas: *tui.Canvas, size: tui.Size) !tui.Position {
        const entry = &q.current.?;
        const cols = @max(1, size.cols);
        if (size.rows < 5 or cols < 16) {
            const height = @min(@max(1, size.rows), 2);
            const frame = try canvas.begin(.{ .cols = cols, .rows = height });
            _ = try frame.text(0, 0, "? ", accent);
            _ = try tui.drawPreview(frame.sub(2, 0, cols -| 2, 1), entry.question, .{ .bold = true });
            if (height < 2) return .{ .row = 0, .col = 0 };
            const label = if (q.custom()) (if (q.text.items.len > 0) q.text.items else "Type your answer…") else entry.options[q.selected];
            const mark = if (entry.multi and !q.custom()) (if (entry.checked[q.selected]) "› [x] " else "› [ ] ") else "› ";
            _ = try frame.text(0, 1, mark, accent);
            _ = try tui.drawPreview(frame.sub(mark.len, 1, cols -| mark.len, 1), label, if (q.custom() and q.text.items.len == 0) dim else .{});
            return .{ .row = 1, .col = 2 };
        }
        const content_cols = cols - 6;
        const question_rows = @max(1, tui.measureSpans(content_cols, &.{.{ .text = entry.question }}, .{}));
        const rows_wanted = q.answers();
        const height = @min(size.rows, 2 + question_rows + 1 + rows_wanted + 1 + 1);
        const frame = try canvas.begin(.{ .cols = cols, .rows = height });
        const inner = try (tui.Panel{ .border = .rounded, .style = border }).draw(frame);
        const content = inner.sub(2, 0, content_cols, inner.rows);

        // The question keeps its rows first, then one answer row at least;
        // gaps and the footer go before either does.
        const footer: usize = @intFromBool(inner.rows >= question_rows + rows_wanted + 2);
        const body = inner.rows - footer;
        const question_shown = @min(question_rows, body -| 1);
        const gap: usize = @intFromBool(body > question_shown + @min(rows_wanted, body - question_shown -| 1));
        const rows_shown = @min(rows_wanted, body - question_shown - gap);
        _ = try tui.drawText(content.sub(0, 0, content_cols, question_shown), entry.question, .{ .style = .{ .bold = true } });

        const first = if (q.selected >= rows_shown) q.selected - rows_shown + 1 else 0;
        var cursor: tui.Position = .{ .row = 1, .col = 3 };
        for (0..rows_shown) |y| {
            const i = first + y;
            const row = question_shown + gap + y;
            const chosen = i == q.selected;
            if (chosen) {
                _ = try content.text(0, row, "›", accent);
                cursor = .{ .row = 1 + row, .col = 3 };
            }
            if (i < entry.options.len) {
                var num: [4]u8 = undefined;
                const label = std.fmt.bufPrint(&num, "{d}.", .{i + 1}) catch unreachable;
                if (entry.multi) {
                    const on = entry.checked[i];
                    _ = try content.text(2, row, if (on) "[x]" else "[ ]", if (on or chosen) accent else dim);
                    _ = try content.text(6, row, label, if (chosen) accent else dim);
                    _ = try tui.drawPreview(content.sub(9, row, content_cols -| 9, 1), entry.options[i], if (chosen or on) accent else .{});
                } else {
                    _ = try content.text(2, row, label, if (chosen) accent else dim);
                    _ = try tui.drawPreview(content.sub(5, row, content_cols -| 5, 1), entry.options[i], if (chosen) accent else .{});
                }
            } else if (q.text.items.len == 0) {
                const placeholder = if (entry.options.len > 0) "Type another answer…" else "Type your answer…";
                _ = try tui.drawPreview(content.sub(2, row, content_cols -| 2, 1), placeholder, dim);
                if (chosen) cursor.col = 5;
            } else {
                const view = q.window(content_cols -| 2);
                _ = try content.text(2, row, view.text, .{});
                if (chosen) cursor.col = 5 + view.col;
            }
        }
        if (footer > 0) {
            var hint_buf: [96]u8 = undefined;
            const end = if (entry.batch) "skip" else "cancel";
            const top = @min(entry.options.len, 9);
            const hints = if (entry.options.len == 0)
                std.fmt.bufPrint(&hint_buf, "Enter answer · Esc {s}", .{end}) catch unreachable
            else if (entry.multi)
                std.fmt.bufPrint(&hint_buf, "↑↓ move · Space/1-{d} toggle · Enter done · Esc {s}", .{ top, end }) catch unreachable
            else
                std.fmt.bufPrint(&hint_buf, "↑↓ or 1-{d} choose · Enter answer · Esc {s}", .{ top, end }) catch unreachable;
            _ = try tui.drawPreview(content.sub(0, inner.rows - 1, content_cols, 1), hints, dim);
        }
        return cursor;
    }
};

test "m.ask validates its question before anything reaches the terminal" {
    try testing.expect(validate(&.{}) != null);
    try testing.expect(validate(&.{"  "}) != null);
    try testing.expect(validate(&.{ "Which?", "only" }) != null);
    try testing.expect(validate(&.{ "Which?", "a", "a" }) != null);
    try testing.expect(validate(&.{ "Which?\nreally", "a", "b" }) != null);
    try testing.expect(validate(&.{ "Which?", "a\tb", "c" }) != null);
    try testing.expect(validate(&.{ "Which?", "1", "2", "3", "4", "5", "6", "7" }) != null);
    try testing.expect(validate(&.{"What should I call it?"}) == null);
    try testing.expect(validate(&.{ "Which release?", "stable", "preview" }) == null);
    try testing.expect(replyPathOk(test_path));
    try testing.expect(!replyPathOk("/tmp/sairen-ask-../etc/answer"));
    try testing.expect(!replyPathOk("/home/user/answer"));
}

fn testQueue(q: *Queue, rest: []const u8) void {
    _ = q.enqueue(testing.allocator, rest);
}

test "batch validates later questions before prompting and marks skips" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const invalid = try request(arena.allocator(), testing.io, &.{ "--batch", "First?", "--", "Second?", "only" });
    try testing.expect(!invalid.ok);
    try testing.expect(std.mem.find(u8, invalid.text, "question 2:") != null);

    var q: Queue = .{};
    defer q.deinit();
    testQueue(&q, test_path ++ "\t\t1 of 2 — First?\tyes\tno");
    try testing.expect(q.current.?.batch);
    try q.handle(.{ .key = .{ .code = .escape } });
    try testing.expectEqualStrings("1 of 2 — First?\nSkipped.", q.settled.items[0]);
}

test "choices, typed answers, cancel and the queue keep their meanings" {
    var q: Queue = .{};
    defer q.deinit();
    const dead = test_path;
    testQueue(&q, dead ++ "\tWhich release?\tstable\tpreview");
    testQueue(&q, dead ++ "\tName it?");
    try testing.expect(q.active());
    try q.handle(.{ .key = .{ .code = .down } });
    try q.handle(.{ .key = .{ .code = .enter } });
    try testing.expect(std.mem.find(u8, q.settled.items[0], "› preview") != null);
    // The second question was already waiting; it comes up untouched.
    try q.handle(.{ .paste = "  café\nplease  " });
    try q.handle(.{ .key = .{ .code = .enter } });
    try testing.expect(std.mem.find(u8, q.settled.items[1], "› café please") != null);
    try testing.expect(!q.active());

    testQueue(&q, dead ++ "\tWhich?\ta\tb");
    try q.handle(.{ .key = .{ .code = .escape } });
    try testing.expect(std.mem.find(u8, q.settled.items[2], "Cancelled.") != null);

    // Typing from a choice writes the other answer; empty Enter does nothing.
    testQueue(&q, dead ++ "\tWhich?\ta\tb");
    try q.handle(.{ .key = .{ .code = .page_down } });
    try q.handle(.{ .key = .{ .code = .enter } });
    try testing.expect(q.active());
    try q.handle(.{ .key = .{ .code = .character, .char = 'z' } });
    try q.handle(.{ .key = .{ .code = .enter } });
    try testing.expect(std.mem.find(u8, q.settled.items[3], "› z") != null);
}

test "a local question takes only its own choices and starts where it's told" {
    var q: Queue = .{};
    defer q.deinit();
    const options = [_][]const u8{ "Allow", "Deny" };
    try q.askLocal(testing.allocator, "Run rm -rf build?", &options, .{ .start = 1, .fixed = true });
    try testing.expect(q.takeLocal() == null);
    // Typing meant for the composer can't answer it.
    try q.handle(.{ .paste = "yes" });
    try q.handle(.{ .key = .{ .code = .character, .char = 'y' } });
    try testing.expect(q.active() and q.takeLocal() == null);
    try q.handle(.{ .key = .{ .code = .enter } });
    try testing.expectEqual(Queue.Local{ .chosen = 1 }, q.takeLocal().?);
    try q.askLocal(testing.allocator, "Again?", &options, .{ .start = 1, .fixed = true });
    try q.handle(.{ .key = .{ .code = .page_down } });
    try q.handle(.{ .key = .{ .code = .down } }); // Around to the first; there's no typed row.
    try q.handle(.{ .key = .{ .code = .enter } });
    try testing.expectEqual(Queue.Local{ .chosen = 0 }, q.takeLocal().?);
    try q.askLocal(testing.allocator, "Again?", &options, .{ .start = 1, .fixed = true });
    try q.handle(.{ .key = .{ .code = .escape } });
    try testing.expectEqual(Queue.Local.dismissed, q.takeLocal().?);
    try q.askLocal(testing.allocator, "Again?", &options, .{ .start = 1, .fixed = true });
    q.dropAll("gone");
    try testing.expectEqual(Queue.Local.dismissed, q.takeLocal().?);
}

test "a local question can take a typed answer or be skipped" {
    var q: Queue = .{};
    defer q.deinit();
    const options = [_][]const u8{ "Blue", "Green" };
    try q.askLocal(testing.allocator, "Color?", &options, .{});
    try q.handle(.{ .paste = "purple" });
    try q.handle(.{ .key = .{ .code = .enter } });
    try testing.expectEqualStrings("purple", q.takeLocal().?.typed);
    try q.askLocal(testing.allocator, "Color?", &options, .{ .skip = true });
    try q.handle(.{ .key = .{ .code = .character, .char = '2' } });
    try testing.expectEqual(Queue.Local{ .chosen = 1 }, q.takeLocal().?);
    try q.askLocal(testing.allocator, "Color?", &options, .{ .skip = true });
    try q.handle(.{ .key = .{ .code = .escape } });
    try testing.expectEqual(Queue.Local.dismissed, q.takeLocal().?);
    try testing.expectEqualStrings("Color?\nSkipped.", q.settled.items[2]);
}

test "a local multi-select question toggles choices, accepts other text and rejects empty submit" {
    var q: Queue = .{};
    defer q.deinit();
    const options = [_][]const u8{ "Small", "Medium", "Large" };
    try q.askLocal(testing.allocator, "Sizes?", &options, .{ .multi = true, .skip = true });
    try q.handle(.{ .key = .{ .code = .enter } });
    try testing.expect(q.active() and q.takeLocal() == null);
    try q.handle(.{ .key = .{ .code = .character, .char = ' ' } });
    try q.handle(.{ .key = .{ .code = .character, .char = '3' } });
    try q.handle(.{ .key = .{ .code = .character, .char = '3' } });
    try q.handle(.{ .key = .{ .code = .character, .char = '2' } });
    try q.handle(.{ .paste = "XL" });
    try q.handle(.{ .key = .{ .code = .enter } });
    const picked = q.takeLocal().?.picked;
    try testing.expectEqualSlices(usize, &.{ 0, 1 }, picked.indices);
    try testing.expectEqualStrings("XL", picked.other);
    try testing.expectEqualStrings("Sizes?\n› Small, Medium, XL", q.settled.items[0]);

    var canvas = tui.Canvas.init(testing.allocator);
    defer canvas.deinit();
    try q.askLocal(testing.allocator, "Sizes?", &options, .{ .multi = true });
    try q.handle(.{ .key = .{ .code = .character, .char = '2' } });
    _ = try q.draw(&canvas, .{ .cols = 60, .rows = 12 });
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try canvas.write(&out.writer);
    try testing.expect(std.mem.find(u8, out.written(), "[x]") != null);
    try testing.expect(std.mem.find(u8, out.written(), "Space/1-3 toggle") != null);
    try q.handle(.{ .key = .{ .code = .escape } });
    try testing.expectEqual(Queue.Local.dismissed, q.takeLocal().?);
}

test "the question draws inside small and ordinary terminals" {
    var q: Queue = .{};
    defer q.deinit();
    testQueue(&q, test_path ++ "\tWhich release should I prepare for the team?\tstable\tpreview");
    var canvas = tui.Canvas.init(testing.allocator);
    defer canvas.deinit();
    for ([_]tui.Size{ .{ .cols = 80, .rows = 16 }, .{ .cols = 40, .rows = 6 }, .{ .cols = 20, .rows = 3 }, .{ .cols = 10, .rows = 2 } }) |size| {
        _ = try q.draw(&canvas, size);
        try testing.expect(canvas.rows <= size.rows);
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try canvas.write(&out.writer);
        try testing.expect(std.mem.find(u8, out.written(), "Which") != null);
    }
}
