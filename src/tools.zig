const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const linux = std.os.linux;
const posix = std.posix;
const interrupt = @import("interrupt.zig");

pub const Definition = struct {
    name: []const u8,
    description: []const u8,
    parameters: []const u8,
};

pub const natives = [_]struct {
    tool: Definition,
    usage: []const u8,
    contract: []const u8,
    example: []const u8,
    concepts: []const u8,
}{
    .{
        .usage = "m.read PATH [OFFSET [LIMIT]]",
        .contract = "text from 1-based OFFSET; up to 2000 lines/50KB, continuation offset if more",
        .example = "m.read README.md 1 20",
        .concepts = "inspect view show display open peek preview contents examine fetch load cat head tail lines page",
        .tool = .{ .name = "read", .description = "Read a text file. Returns at most 2000 lines or 50KB; continue with offset.", .parameters =
        \\{"type":"object","properties":{"path":{"type":"string"},"offset":{"type":"integer","description":"First line, 1-based"},"limit":{"type":"integer","description":"Maximum lines"}},"required":["path"]}
        },
    },
    .{
        .usage = "m.write PATH <<'EOF' … EOF",
        .contract = "create parents and overwrite PATH with stdin; reports bytes",
        .example = "m.write notes.txt <<'EOF'\nhello\nEOF",
        .concepts = "save store persist generate new make output dump create overwrite directory folders",
        .tool = .{ .name = "write", .description = "Create or overwrite a file, creating parent directories.", .parameters =
        \\{"type":"object","properties":{"path":{"type":"string"},"content":{"type":"string"}},"required":["path","content"]}
        },
    },
    .{
        .usage = "m.edit PATH OLD NEW",
        .contract = "replace one exact, nonempty OLD; missing/ambiguous leaves PATH unchanged, shows context when available",
        .example = "m.edit notes.txt 'old text' 'new text'",
        .concepts = "change modify update patch fix correct swap substitute rename tweak adjust alter replace revise typo word wording string snippet",
        .tool = .{ .name = "edit", .description = "Replace old with new in a file. old must match exactly, whitespace included, and occur exactly once.", .parameters =
        \\{"type":"object","properties":{"path":{"type":"string"},"old":{"type":"string"},"new":{"type":"string"}},"required":["path","old","new"]}
        },
    },
    .{
        .usage = "Bash commands directly",
        .contract = "pipe or capture stdout; branch on exit status; execute returns the last 50KB of combined output",
        .example = "git status --short",
        .concepts = "execute terminal shell cli process launch build compile test tests check lint verify git diff list files find grep search directory",
        .tool = .{ .name = "bash", .description = "Run a bash command in the working directory. Returns stdout and stderr, last 50KB. Redirect the output of background processes.", .parameters =
        \\{"type":"object","properties":{"command":{"type":"string"},"timeout":{"type":"integer","description":"Seconds, default 120"}},"required":["command"]}
        },
    },
};

/// The request's `tools` field, in each protocol's shape.
pub fn renderSchemas(comptime protocol: @import("auth.zig").Protocol, comptime definitions: []const Definition) []const u8 {
    comptime var out: []const u8 = "[";
    inline for (definitions, 0..) |d, i| {
        if (i > 0) out = out ++ ",";
        out = out ++ switch (protocol) {
            .chat => "{\"type\":\"function\",\"function\":{\"name\":\"" ++ d.name ++ "\",\"description\":\"" ++ d.description ++ "\",\"parameters\":" ++ d.parameters ++ "}}",
            .anthropic => "{\"name\":\"" ++ d.name ++ "\",\"description\":\"" ++ d.description ++ "\",\"input_schema\":" ++ d.parameters ++ "}",
            .responses => "{\"type\":\"function\",\"name\":\"" ++ d.name ++ "\",\"description\":\"" ++ d.description ++ "\",\"parameters\":" ++ d.parameters ++ ",\"strict\":false}",
        };
    }
    return out ++ "]";
}

pub const max_bytes = 50 * 1024;
const max_lines = 2000;
const max_edit_file = 16 * 1024 * 1024;

pub const Result = struct { ok: bool, text: []const u8 };

/// A native tool called from inside a script, with shell arguments and, for
/// `write`, the script's stdin as the content. Bash needs no entry here: the
/// script already is Bash, and neither model-visible tool is reachable, so a
/// script cannot recurse into `execute` or `search`.
///
/// Failures are results, not errors: the model gets to read and correct them.
/// Everything returned lives in `arena`.
pub fn runNative(arena: Allocator, io: Io, name: []const u8, args: []const []const u8, content: []const u8, evidence: bool) error{OutOfMemory}!Result {
    if (std.mem.eql(u8, name, "read")) {
        if (args.len == 0 or args.len > 3) return failure(arena, "usage: {s}", .{natives[0].usage});
        var numbers: [2]?usize = .{ null, null };
        for (args[1..], 0..) |arg, i| numbers[i] = std.fmt.parseInt(usize, arg, 10) catch
            return failure(arena, "offset and limit must be non-negative integers, not \"{s}\"", .{arg});
        return asResult(arena, read(arena, io, .{ .path = args[0], .offset = numbers[0], .limit = numbers[1] }));
    }
    if (std.mem.eql(u8, name, "write")) {
        if (args.len != 1) return failure(arena, "usage: {s}", .{natives[1].usage});
        return asResult(arena, write(arena, io, .{ .path = args[0], .content = content }));
    }
    if (std.mem.eql(u8, name, "edit")) {
        if (args.len != 3) return failure(arena, "usage: {s}", .{natives[2].usage});
        return asResult(arena, edit(arena, io, .{ .path = args[0], .old = args[1], .new = args[2], .evidence = evidence }));
    }
    return failure(arena, "no script function \"{s}\"; use m.read, m.write, m.edit, m.agent, m.parallel or m.guide", .{name});
}

pub fn asResult(arena: Allocator, result: anytype) error{OutOfMemory}!Result {
    return result catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return failure(arena, "{t}", .{err});
    };
}

fn success(arena: Allocator, comptime fmt: []const u8, args: anytype) error{OutOfMemory}!Result {
    return .{ .ok = true, .text = try std.fmt.allocPrint(arena, fmt, args) };
}

pub fn failure(arena: Allocator, comptime fmt: []const u8, args: anytype) error{OutOfMemory}!Result {
    return .{ .ok = false, .text = try std.fmt.allocPrint(arena, "error: " ++ fmt, args) };
}

const ReadArgs = struct { path: []const u8, offset: ?usize = null, limit: ?usize = null };

fn read(arena: Allocator, io: Io, args: ReadArgs) !Result {
    const file = try Io.Dir.cwd().openFile(io, args.path, .{});
    defer file.close(io);
    var buf: [16 * 1024]u8 = undefined;
    var file_reader = file.readerStreaming(io, &buf);
    const r = &file_reader.interface;

    const first = @max(args.offset orelse 1, 1);
    const wanted = @min(args.limit orelse max_lines, max_lines);
    var out: std.ArrayList(u8) = .empty;
    var line: usize = 1;
    while (line < first +| wanted) {
        const chunk = r.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => {
                if (out.items.len == 0 and first > 1) return failure(arena, "offset {d} is past the end of the file", .{first});
                return .{ .ok = true, .text = out.items };
            },
            error.ReadFailed => return file_reader.err orelse err,
        };
        const newline = std.mem.findScalar(u8, chunk, '\n');
        const piece = chunk[0..if (newline) |i| i + 1 else chunk.len];
        if (line >= first) {
            if (out.items.len + piece.len > max_bytes) {
                if (std.mem.findScalarLast(u8, out.items, '\n')) |i| {
                    out.shrinkRetainingCapacity(i + 1);
                } else {
                    try out.appendSlice(arena, piece[0 .. max_bytes - out.items.len]);
                    try out.print(arena, "\n[line {d} is longer than 50KB and was cut]", .{line});
                    return .{ .ok = true, .text = out.items };
                }
                break;
            }
            try out.appendSlice(arena, piece);
        }
        if (newline != null) line += 1;
        r.toss(piece.len);
    }
    if (r.peekGreedy(1)) |_| {
        try out.print(arena, "[more follows; continue with offset={d}]", .{line});
    } else |_| {}
    return .{ .ok = true, .text = out.items };
}

const WriteArgs = struct { path: []const u8, content: []const u8 };

fn write(arena: Allocator, io: Io, args: WriteArgs) !Result {
    if (std.fs.path.dirname(args.path)) |parent| try Io.Dir.cwd().createDirPath(io, parent);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = args.path, .data = args.content });
    return success(arena, "wrote {d} bytes to {s}", .{ args.content.len, args.path });
}

const EditArgs = struct { path: []const u8, old: []const u8, new: []const u8, evidence: bool = false };

/// Show one line on either side, with a byte bound even for minified files.
fn context(out: *std.ArrayList(u8), arena: Allocator, text: []const u8, at: usize) !void {
    const left = at -| 160;
    const right = @min(text.len, at + 320);
    const before = text[left..at];
    const after = text[at..right];
    const start = if (std.mem.findScalarLast(u8, before, '\n')) |i|
        if (std.mem.findScalarLast(u8, before[0..i], '\n')) |j| left + j + 1 else left
    else
        left;
    const end = if (std.mem.findScalar(u8, after, '\n')) |i|
        if (std.mem.findScalar(u8, after[i + 1 ..], '\n')) |j| at + i + 1 + j else right
    else
        right;
    try out.print(arena, "\nline {d}, column {d}:\n{s}", .{
        1 + std.mem.countScalar(u8, text[0..at], '\n'),
        at + 1 - (if (std.mem.findScalarLast(u8, text[0..at], '\n')) |i| i + 1 else 0),
        text[start..end],
    });
}

fn missingEdit(arena: Allocator, text: []const u8, args: EditArgs) !Result {
    const message = try failure(arena, "old was not found in {s}; read the file and copy the text exactly", .{args.path});
    if (!args.evidence) return message;
    // A literal anchor is a lead, never permission to perform a fuzzy edit.
    var words = std.mem.tokenizeAny(u8, args.old, " \t\r\n=(){}[]:;,.\"'");
    var anchor: []const u8 = "";
    while (words.next()) |word| {
        if (word.len > anchor.len) anchor = word;
    }
    if (anchor.len < 4) return message;
    const at = std.mem.find(u8, text, anchor) orelse return message;
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "{s}\nPossible context (unchanged):", .{message.text});
    try context(&out, arena, text, at);
    return .{ .ok = false, .text = out.items };
}

fn edit(arena: Allocator, io: Io, args: EditArgs) !Result {
    if (args.old.len == 0) return failure(arena, "old is empty; use write to create a file", .{});
    const text = try Io.Dir.cwd().readFileAlloc(io, args.path, arena, .limited(max_edit_file));
    const at = std.mem.find(u8, text, args.old) orelse return missingEdit(arena, text, args);
    if (std.mem.findPos(u8, text, at + 1, args.old)) |second| {
        const message = try failure(arena, "old occurs more than once in {s}; include more surrounding lines", .{args.path});
        if (!args.evidence) return message;
        var out: std.ArrayList(u8) = .empty;
        try out.print(arena, "{s}\nFirst two matches (unchanged):", .{message.text});
        try context(&out, arena, text, at);
        try context(&out, arena, text, second);
        return .{ .ok = false, .text = out.items };
    }
    const result = try std.mem.concat(arena, u8, &.{ text[0..at], args.new, text[at + args.old.len ..] });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = args.path, .data = result });
    return success(arena, "edited {s} at line {d}", .{ args.path, 1 + std.mem.countScalar(u8, text[0..at], '\n') });
}

const BashArgs = struct { command: []const u8, timeout: ?u31 = null };

/// Finishes when the shell exits, not at end of output: a background process
/// may hold the pipe open for as long as it likes.
fn bash(arena: Allocator, io: Io, args: BashArgs) !Result {
    return shell(arena, io, "", args.command, args.timeout, true, null);
}

/// Live lines from a script's fd 3. They reach the interface while the
/// script is still running and never enter the result the model reads.
pub const Progress = struct {
    ctx: *anyopaque,
    line: *const fn (*anyopaque, []const u8) Io.Writer.Error!void,
};

const ShellUi = struct {
    progress: ?Progress = null,
    output: ?*@import("output.zig").Output = null,
};

/// A root script leads its own process group, so Ctrl-C or a timeout can
/// take the whole tree at once. A subagent's script stays in that group for
/// the same reason; its own timeout sweeps only its descendants.
pub fn shell(arena: Allocator, io: Io, prelude: []const u8, command: []const u8, timeout: ?u31, own_group: bool, ui: ?ShellUi) !Result {
    if (std.mem.findScalar(u8, command, 0) != null) return failure(arena, "Bash scripts cannot contain NUL bytes", .{});
    // Fd 3 keeps the stderr pipe for progress before stderr joins the result.
    // On its own line so that a syntax error in the command is captured too.
    const script = try std.mem.concat(arena, u8, &.{ "exec 3>&2 2>&1\n", prelude, command });
    var child = try std.process.spawn(io, .{
        .argv = &.{ "bash", "-c", script },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .pgid = if (own_group) 0 else null,
    });
    const pid = child.id.?;
    interrupt.setChild(pid);
    defer interrupt.clearChild();
    errdefer {
        stop(arena, io, pid, own_group);
        child.kill(io);
    }

    const rc = linux.pidfd_open(pid, 0);
    if (posix.errno(rc) != .SUCCESS) return error.PidfdUnavailable;
    const pidfd: posix.fd_t = @intCast(rc);
    defer _ = linux.close(pidfd);

    const pipe = child.stdout.?.handle;
    const progress_pipe = child.stderr.?.handle;
    var fds = [_]posix.pollfd{
        .{ .fd = pidfd, .events = posix.POLL.IN, .revents = 0 },
        .{ .fd = pipe, .events = posix.POLL.IN, .revents = 0 },
        .{ .fd = progress_pipe, .events = posix.POLL.IN, .revents = 0 },
        undefined, // composer, only while waiting for the process
    };
    const seconds: i64 = timeout orelse 120;
    const deadline = nowMs() + seconds * 1000;
    var tail: Tail = .{ .arena = arena };
    const hooks = ui orelse ShellUi{};
    var lines: Lines = .{ .arena = arena, .progress = hooks.progress };
    var timed_out = false;
    while (true) {
        const left = deadline - nowMs();
        if (left <= 0 and !timed_out) {
            timed_out = true;
            stop(arena, io, pid, own_group);
        }
        const wait_ms: i32 = if (timed_out) -1 else @intCast(@min(left, std.math.maxInt(i32)));
        if (hooks.output) |out| {
            try out.poll(&fds, wait_ms);
        } else {
            _ = try posix.poll(fds[0..3], wait_ms);
        }
        if (fds[2].revents != 0 and !try lines.readFrom(progress_pipe)) fds[2].fd = -1;
        if (fds[1].revents != 0 and !try tail.readFrom(pipe)) fds[1].fd = -1;
        if (fds[0].revents != 0) break;
    }
    // Take what is already in the pipes, bounded in case a survivor keeps writing.
    fds[0].fd = -1;
    var rounds: usize = 0;
    while ((fds[1].fd >= 0 or fds[2].fd >= 0) and rounds < 256) : (rounds += 1) {
        if (try posix.poll(fds[0..3], 0) == 0) break;
        if (fds[2].revents != 0 and !try lines.readFrom(progress_pipe)) fds[2].fd = -1;
        if (fds[1].revents != 0 and !try tail.readFrom(pipe)) fds[1].fd = -1;
    }

    interrupt.clearChild();
    const term = try child.wait(io);
    var out = try tail.finish();
    if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') try out.append(arena, '\n');
    if (interrupt.requested()) {
        try out.appendSlice(arena, "[interrupted by the user]");
    } else if (timed_out) {
        try out.print(arena, "[timed out after {d}s and was killed]", .{seconds});
    } else if (!term.success()) {
        try out.print(arena, "[{f}]", .{term});
    } else {
        return .{ .ok = true, .text = if (out.items.len == 0) "[no output]" else out.items };
    }
    return .{ .ok = false, .text = out.items };
}

/// Complete progress lines, with an overlong one dropped rather than
/// buffered: fd 3 is script-writable, so it gets the same suspicion as
/// ordinary output.
const Lines = struct {
    arena: Allocator,
    progress: ?Progress,
    list: std.ArrayList(u8) = .empty,
    dropping: bool = false,

    fn readFrom(l: *Lines, fd: posix.fd_t) !bool {
        var buf: [4096]u8 = undefined;
        const n = try posix.read(fd, &buf);
        if (n == 0) return false;
        var rest = buf[0..n];
        while (rest.len > 0) {
            if (l.dropping) {
                const at = std.mem.findScalar(u8, rest, '\n') orelse break;
                rest = rest[at + 1 ..];
                l.dropping = false;
                continue;
            }
            const at = std.mem.findScalar(u8, rest, '\n') orelse {
                try l.append(rest);
                break;
            };
            try l.append(rest[0..at]);
            if (!l.dropping) if (l.progress) |p| try p.line(p.ctx, l.list.items);
            l.list.shrinkRetainingCapacity(0);
            l.dropping = false;
            rest = rest[at + 1 ..];
        }
        return true;
    }

    fn append(l: *Lines, text: []const u8) !void {
        if (l.list.items.len + text.len > 4096) {
            l.list.shrinkRetainingCapacity(0);
            l.dropping = true;
            return;
        }
        try l.list.appendSlice(l.arena, text);
    }
};

fn stop(arena: Allocator, io: Io, pid: i32, own_group: bool) void {
    if (own_group) {
        _ = linux.kill(-pid, .KILL);
    } else killTree(arena, io, pid);
}

/// Kills a process and everything under it, deepest first in practice: the
/// list grows outward from the root, so it is killed backward. Only a
/// subagent needs this, since killing its group would kill the parent too.
fn killTree(arena: Allocator, io: Io, root: i32) void {
    const Proc = struct { pid: i32, parent: i32 };
    var procs: std.ArrayList(Proc) = .empty;
    if (Io.Dir.openDirAbsolute(io, "/proc", .{ .iterate = true })) |dir| {
        defer dir.close(io);
        var it = dir.iterate();
        while (it.next(io) catch null) |entry| {
            const pid = std.fmt.parseInt(i32, entry.name, 10) catch continue;
            const path = std.fmt.allocPrint(arena, "{s}/stat", .{entry.name}) catch break;
            // A process can exit between the listing and the read, and proc
            // files claim to be empty, so this can't size itself from a stat.
            const file = dir.openFile(io, path, .{}) catch continue;
            defer file.close(io);
            var buf: [1024]u8 = undefined;
            var reader = file.readerStreaming(io, &buf);
            const stat = reader.interface.allocRemaining(arena, .limited(4096)) catch continue;
            const close = std.mem.findScalarLast(u8, stat, ')') orelse continue;
            var fields = std.mem.tokenizeScalar(u8, stat[close + 1 ..], ' ');
            _ = fields.next(); // state; the command name may hold spaces
            const parent = std.fmt.parseInt(i32, fields.next() orelse continue, 10) catch continue;
            procs.append(arena, .{ .pid = pid, .parent = parent }) catch break;
        }
    } else |_| {}

    var targets: std.ArrayList(i32) = .empty;
    targets.append(arena, root) catch return;
    var i: usize = 0;
    while (i < targets.items.len) : (i += 1) {
        for (procs.items) |proc| if (proc.parent == targets.items[i])
            targets.append(arena, proc.pid) catch break;
    }
    var n = targets.items.len;
    while (n > 0) {
        n -= 1;
        _ = linux.kill(targets.items[n], .KILL);
    }
}

/// Keeps the end of a stream of any length in bounded memory.
const Tail = struct {
    arena: Allocator,
    list: std.ArrayList(u8) = .empty,
    total: usize = 0,

    /// False at end of stream.
    fn readFrom(t: *Tail, fd: posix.fd_t) !bool {
        var buf: [16 * 1024]u8 = undefined;
        const n = try posix.read(fd, &buf);
        if (n == 0) return false;
        t.total += n;
        if (t.list.items.len + n > 2 * max_bytes) {
            const drop = t.list.items.len - max_bytes;
            std.mem.copyForwards(u8, t.list.items[0..max_bytes], t.list.items[drop..]);
            t.list.shrinkRetainingCapacity(max_bytes);
        }
        try t.list.appendSlice(t.arena, buf[0..n]);
        return true;
    }

    fn finish(t: *Tail) !std.ArrayList(u8) {
        if (t.total <= max_bytes) return t.list;
        var kept = t.list.items[t.list.items.len - max_bytes ..];
        // Start on a whole line unless that would discard most of the output.
        if (std.mem.findScalar(u8, kept[0 .. kept.len / 2], '\n')) |i| kept = kept[i + 1 ..];
        var out: std.ArrayList(u8) = .empty;
        try out.print(t.arena, "[showing the last {d} of {d} bytes]\n", .{ kept.len, t.total });
        try out.appendSlice(t.arena, kept);
        return out;
    }
};

fn nowMs() i64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(ts.nsec, 1_000_000);
}

const testing = std.testing;

const TestDir = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,

    fn init() TestDir {
        return .{ .tmp = testing.tmpDir(.{}), .arena = .init(testing.allocator) };
    }

    fn deinit(t: *TestDir) void {
        t.tmp.cleanup();
        t.arena.deinit();
    }

    fn path(t: *TestDir, name: []const u8) ![]const u8 {
        return std.fmt.allocPrint(t.arena.allocator(), ".zig-cache/tmp/{s}/{s}", .{ t.tmp.sub_path, name });
    }
};

test "edit needs exactly one match, counting overlaps" {
    var t: TestDir = .init();
    defer t.deinit();
    const a = t.arena.allocator();
    const path = try t.path("sub/f");
    try testing.expect((try write(a, testing.io, .{ .path = path, .content = "aaa\nb\n" })).ok);
    try testing.expect(!(try edit(a, testing.io, .{ .path = path, .old = "zz", .new = "" })).ok);
    try testing.expect(!(try edit(a, testing.io, .{ .path = path, .old = "aa", .new = "" })).ok);
    try testing.expect(!(try edit(a, testing.io, .{ .path = path, .old = "", .new = "x" })).ok);
    try testing.expectEqualStrings("aaa\nb\n", (try read(a, testing.io, .{ .path = path })).text);
    try testing.expect((try edit(a, testing.io, .{ .path = path, .old = "b", .new = "c" })).ok);
    try testing.expectEqualStrings("aaa\nc\n", (try read(a, testing.io, .{ .path = path })).text);
}

test "edit evidence shows bounded context without changing the file" {
    var t: TestDir = .init();
    defer t.deinit();
    const a = t.arena.allocator();
    const path = try t.path("f");
    const content = "fn initialize() {\n    timeout = 30;\n}\nfn reconnect() {\n    timeout = 30;\n}\n";
    _ = try write(a, testing.io, .{ .path = path, .content = content });

    const plain = try edit(a, testing.io, .{ .path = path, .old = "timeout = 30;", .new = "timeout = 5;" });
    try testing.expect(std.mem.find(u8, plain.text, "First two matches") == null);
    const ambiguous = try edit(a, testing.io, .{ .path = path, .old = "timeout = 30;", .new = "timeout = 5;", .evidence = true });
    try testing.expect(std.mem.find(u8, ambiguous.text, "initialize") != null);
    try testing.expect(std.mem.find(u8, ambiguous.text, "reconnect") != null);
    const missing = try edit(a, testing.io, .{ .path = path, .old = "timeout = 99;", .new = "", .evidence = true });
    try testing.expect(std.mem.find(u8, missing.text, "Possible context") != null);
    try testing.expectEqualStrings(content, (try read(a, testing.io, .{ .path = path })).text);

    const filler = try a.alloc(u8, 5000);
    @memset(filler, 'x');
    const long = try std.mem.concat(a, u8, &.{ filler, " needle\n", filler, " needle\n" });
    _ = try write(a, testing.io, .{ .path = path, .content = long });
    const bounded = try edit(a, testing.io, .{ .path = path, .old = "needle", .new = "", .evidence = true });
    try testing.expect(bounded.text.len < 1200);
}

test "read pages through a file without losing or repeating lines" {
    var t: TestDir = .init();
    defer t.deinit();
    const a = t.arena.allocator();
    const path = try t.path("f");
    var content: std.ArrayList(u8) = .empty;
    for (1..5001) |i| try content.print(a, "line {d} {s}\n", .{ i, "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx" });
    _ = try write(a, testing.io, .{ .path = path, .content = content.items });

    var joined: std.ArrayList(u8) = .empty;
    var offset: usize = 1;
    while (true) {
        const text = (try read(a, testing.io, .{ .path = path, .offset = offset })).text;
        const marker = "[more follows; continue with offset=";
        const at = std.mem.find(u8, text, marker) orelse {
            try joined.appendSlice(a, text);
            break;
        };
        try joined.appendSlice(a, text[0..at]);
        offset = try std.fmt.parseInt(usize, text[at + marker.len .. text.len - 1], 10);
    }
    try testing.expectEqualStrings(content.items, joined.items);
    try testing.expect(!(try read(a, testing.io, .{ .path = path, .offset = 6000 })).ok);
}

test "bash reports exit codes, stderr and syntax errors" {
    var t: TestDir = .init();
    defer t.deinit();
    const a = t.arena.allocator();
    const failed = try bash(a, testing.io, .{ .command = "echo out; echo err >&2; exit 3" });
    try testing.expect(!failed.ok);
    try testing.expectEqualStrings("out\nerr\n[exited with code 3]", failed.text);
    const syntax = try bash(a, testing.io, .{ .command = "if" });
    try testing.expect(std.mem.find(u8, syntax.text, "syntax error") != null);
}

test "bash keeps the end of long output" {
    var t: TestDir = .init();
    defer t.deinit();
    const r = try bash(t.arena.allocator(), testing.io, .{ .command = "seq 1 200000" });
    try testing.expect(r.ok);
    try testing.expect(r.text.len <= max_bytes + 100);
    try testing.expect(std.mem.endsWith(u8, r.text, "\n199999\n200000\n"));
}

test "bash returns when the shell exits though a background process holds the pipe" {
    var t: TestDir = .init();
    defer t.deinit();
    const start = nowMs();
    const r = try bash(t.arena.allocator(), testing.io, .{ .command = "sleep 5 & echo hi" });
    try testing.expectEqualStrings("hi\n", r.text);
    try testing.expect(nowMs() - start < 3000);
}

test "a timeout kills grandchildren, in a group or a subagent's tree" {
    var t: TestDir = .init();
    defer t.deinit();
    for ([_]bool{ true, false }) |own_group| {
        const r = try shell(t.arena.allocator(), testing.io, "", "sleep 30 & echo $!; wait", 1, own_group, null);
        try testing.expect(!r.ok);
        try testing.expect(std.mem.endsWith(u8, r.text, "[timed out after 1s and was killed]"));
        const pid = try std.fmt.parseInt(i32, r.text[0..std.mem.findScalar(u8, r.text, '\n').?], 10);
        // Its new parent reaps it asynchronously.
        const deadline = nowMs() + 2000;
        while (posix.errno(linux.kill(pid, @fromBackingInt(@as(u32, 0)))) == .SUCCESS) {
            if (nowMs() > deadline) return error.GrandchildSurvived;
        }
    }
}
