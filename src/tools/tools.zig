const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const platform = @import("platform");
const linux = platform.linux;
const posix = platform.posix;
const sandbox = @import("sandbox.zig");
const memguard = @import("memguard.zig");
const secrets = @import("../ui/secrets.zig");
const interrupt = @import("../core/interrupt.zig");
const picture = @import("../ui/image.zig");
const change_mod = @import("change.zig");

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
        .usage = "read({path, offset?, limit?, hash?})",
        .contract = "text from 1-based offset; up to 2000 lines/50KB; hash:true adds LINE#hhhh anchors for patch; cinnamon remembers the lines, so a later change to them arrives as a diff",
        .example = "read({\"path\":\"README.md\",\"offset\":1,\"limit\":20})",
        .concepts = "inspect view show display open peek preview contents examine fetch load cat head tail lines page",
        .tool = .{ .name = "read", .description = "Read a text file. Returns at most 2000 lines or 50KB; continue with offset. Set hash: true to include LINE#hhhh anchors for patch. Cinnamon remembers lines read here and reports later changes as a diff.", .parameters =
        \\{"type":"object","properties":{"path":{"type":"string"},"offset":{"type":"integer","description":"First line, 1-based"},"limit":{"type":"integer","description":"Maximum lines"},"hash":{"type":"boolean","description":"Include LINE#hhhh anchors for patch"}},"required":["path"]}
        },
    },
    .{
        .usage = "write({path, content})",
        .contract = "create parents and overwrite path with content; reports bytes",
        .example = "write({\"path\":\"notes.txt\",\"content\":\"hello\\n\"})",
        .concepts = "save store persist generate new make output dump create overwrite directory folders",
        .tool = .{ .name = "write", .description = "Create or overwrite a file, creating parent directories.", .parameters =
        \\{"type":"object","properties":{"path":{"type":"string"},"content":{"type":"string"}},"required":["path","content"]}
        },
    },
    .{
        .usage = "edit({path, old, new})",
        .contract = "replace one exact, nonempty old; missing/ambiguous leaves path unchanged, shows context when available",
        .example = "edit({\"path\":\"notes.txt\",\"old\":\"old text\",\"new\":\"new text\"})",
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
pub fn renderSchemas(comptime protocol: @import("../provider/auth.zig").Protocol, comptime definitions: []const Definition) []const u8 {
    return renderSchemasOpts(protocol, definitions, false);
}

pub fn renderSchemasOpts(comptime protocol: @import("../provider/auth.zig").Protocol, comptime definitions: []const Definition, comptime cache_last: bool) []const u8 {
    comptime var out: []const u8 = "[";
    inline for (definitions, 0..) |d, i| {
        if (i > 0) out = out ++ ",";
        const cc = if (cache_last and protocol == .anthropic and i + 1 == definitions.len)
            ",\"cache_control\":{\"type\":\"ephemeral\"}"
        else
            "";
        out = out ++ switch (protocol) {
            .chat => "{\"type\":\"function\",\"function\":{\"name\":\"" ++ d.name ++ "\",\"description\":\"" ++ d.description ++ "\",\"parameters\":" ++ d.parameters ++ "}}",
            .anthropic => "{\"name\":\"" ++ d.name ++ "\",\"description\":\"" ++ d.description ++ "\",\"input_schema\":" ++ d.parameters ++ cc ++ "}",
            .responses => "{\"type\":\"function\",\"name\":\"" ++ d.name ++ "\",\"description\":\"" ++ d.description ++ "\",\"parameters\":" ++ d.parameters ++ ",\"strict\":false}",
        };
    }
    return out ++ "]";
}

pub const max_bytes = 50 * 1024;
const max_lines = 2000;
const max_edit_file = 16 * 1024 * 1024;
pub const max_proc_stat = 4096;
pub const default_timeout_s = 120;

pub const Result = struct {
    ok: bool,
    text: []const u8,
    /// What a file operation did, for the terminal; the model never sees it.
    change: ?change_mod.Change = null,
    /// A picture the model should see beside the text: the file's own bytes.
    image: ?[]const u8 = null,
};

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
        var result = try asResult(arena, read(arena, io, .{ .path = args[0], .offset = numbers[0], .limit = numbers[1] }));
        if (result.ok) {
            const first = @max(numbers[0] orelse 1, 1);
            const last = if (std.mem.findScalarLast(u8, result.text, '\n')) |i| result.text[i + 1 ..] else result.text;
            const partial = last.len > 0 and !std.mem.startsWith(u8, last, "[more follows; ");
            result.change = .{ .kind = .read, .path = args[0], .line = first, .end = first - 1 + std.mem.countScalar(u8, result.text, '\n') + @intFromBool(partial) };
        }
        return result;
    }
    if (std.mem.eql(u8, name, "write")) {
        if (args.len != 1) return failure(arena, "usage: {s}", .{natives[1].usage});
        var change: change_mod.Change = .{ .kind = .write, .path = args[0], .new = content };
        change.recall(arena, io);
        var result = try asResult(arena, write(arena, io, .{ .path = args[0], .content = content }));
        if (result.ok) result.change = change;
        return result;
    }
    if (std.mem.eql(u8, name, "edit")) {
        if (args.len != 3) return failure(arena, "usage: {s}", .{natives[2].usage});
        return asResult(arena, edit(arena, io, .{ .path = args[0], .old = args[1], .new = args[2], .evidence = evidence }));
    }
    return failure(arena, "no script function \"{s}\"; use search to find available functions", .{name});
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

fn withChange(result: Result, change: change_mod.Change) Result {
    var out = result;
    out.change = change;
    return out;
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
    // Lines of a picture are noise. Only the direct read tool can show one.
    if (r.peekGreedy(12)) |head| if (picture.sniff(head)) |kind|
        return success(arena, "{s} is a {t} image, not text. Call the read tool directly on it to see it.", .{ args.path, kind })
    else {} else |_| {}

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

/// Where an anchor would match if its escapes meant what the model
/// thought they meant. Each \n, \t or \r may match either itself or
/// its decoded byte, because exact source lines often contain a
/// string literal like "\n" and get joined by the same two characters;
/// decoding the whole anchor would ruin the first kind while fixing
/// the second. At least one escape has to decode, or this is just the
/// literal search that already missed.
fn escapedMatch(text: []const u8, old: []const u8) ?usize {
    const decoded = struct {
        fn of(bytes: []const u8) ?u8 {
            if (bytes.len < 2 or bytes[0] != '\\') return null;
            return switch (bytes[1]) {
                'n' => '\n',
                't' => '\t',
                'r' => '\r',
                else => null,
            };
        }
        fn match(rest_in: []const u8, old_in: []const u8, changed_in: bool) bool {
            var rest = rest_in;
            var want = old_in;
            while (true) {
                if (want.len == 0) return changed_in;
                if (of(want)) |c| {
                    if (rest.len > 0 and rest[0] == c and match(rest[1..], want[2..], true)) return true;
                    if (rest.len < 2 or !std.mem.eql(u8, rest[0..2], want[0..2])) return false;
                    rest = rest[2..];
                    want = want[2..];
                    continue;
                }
                if (rest.len == 0 or rest[0] != want[0]) return false;
                rest = rest[1..];
                want = want[1..];
            }
        }
    };
    if (old.len == 0) return null;
    var has_escape = false;
    for (0..old.len -| 1) |i| if (decoded.of(old[i..]) != null) {
        has_escape = true;
    };
    if (!has_escape) return null;
    for (text, 0..) |c, i| {
        if (c != old[0] and c != (decoded.of(old) orelse old[0])) continue;
        if (decoded.match(text[i..], old, false)) return i;
    }
    return null;
}

fn missingEdit(arena: Allocator, text: []const u8, args: EditArgs) !Result {
    if (escapedMatch(text, args.old)) |at| {
        return failure(arena, "old was not found in {s}, but it matches at line {d} once literal \\n escapes become real newlines. The file is unchanged", .{ args.path, 1 + std.mem.countScalar(u8, text[0..at], '\n') });
    }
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
    const change = change_mod.ofEdit(args.path, text, result, at, args.old.len, args.new.len);
    const line = 1 + std.mem.countScalar(u8, text[0..at], '\n');
    // A single-line anchor can match while the replacement still joins
    // lines with a literal escape, which lands in the source as two
    // characters. Say so now; it's cheap to ignore when a string
    // literal meant it, and it saves a repair turn when it didn't.
    if (std.mem.find(u8, args.new, "\\n") != null and std.mem.find(u8, args.old, "\\n") == null)
        return withChange(try success(arena, "edited {s} at line {d} (note: the replacement contains literal \\n, two characters, not a newline; ignore this if a string literal meant it)", .{ args.path, line }), change);
    return withChange(try success(arena, "edited {s} at line {d}", .{ args.path, line }), change);
}

const BashArgs = struct { command: []const u8, timeout: ?u31 = null };

/// Finishes when the shell exits, not at end of output: a background process
/// may hold the pipe open for as long as it likes.
fn bash(arena: Allocator, io: Io, args: BashArgs) !Result {
    return shell(arena, io, "", args.command, args.timeout, true, .{ .memguard = true });
}

/// Live lines from a script's fd 3. They reach the interface while the
/// script is still running and never enter the result the model reads.
pub const Progress = struct {
    ctx: *anyopaque,
    line: *const fn (*anyopaque, []const u8) Io.Writer.Error!void,
};

pub const ShellUi = struct {
    evidence: ?*@import("../core/evidence.zig") = null,
    progress: ?Progress = null,
    output: ?*@import("../ui/output.zig").Output = null,
    client: ?@import("../ui/output.zig").Output.Acp = null,
    compact: bool = false,
    /// Spending totals its subagents share, which a sandbox has to let in.
    spending: []const u8 = "",
    /// Enable tiered memory safeguards (Tier 1 lazy watchdog / Tier 2 cgroup v2).
    memguard: bool = false,
};

/// A root script leads its own process group, so Ctrl-C or a timeout can
/// take the whole tree at once. A subagent's script stays in that group for
/// the same reason; its own timeout sweeps only its descendants.
pub fn shell(arena: Allocator, io: Io, prelude: []const u8, command: []const u8, timeout: ?u31, own_group: bool, ui: ?ShellUi) !Result {
    return shellWithWorker(arena, io, prelude, command, timeout, own_group, ui, null);
}

pub fn shellWithWorker(arena: Allocator, io: Io, prelude: []const u8, command: []const u8, timeout: ?u31, own_group: bool, ui: ?ShellUi, worker: ?[]const u8) !Result {
    if (sandbox.active == null) return shellOnce(arena, io, prelude, command, timeout, own_group, ui, worker, null);
    var tries: usize = 1;
    while (true) : (tries += 1) {
        var ran = true;
        const result = try shellOnce(arena, io, prelude, command, timeout, own_group, ui, worker, &ran);
        // A socket or file to hide can vanish while the sandbox is set up.
        if (ran or tries == sandbox.max_tries) return result;
    }
}

/// Run an internal file tool worker (`read`, `write`, `edit`, `patch`) inside
/// the active Bubblewrap sandbox, passing arguments directly without shell
/// interpolation and streaming `stdin_data` over a non-blocking pipe.
pub fn runSandboxedTool(arena: Allocator, io: Io, tool_name: []const u8, tool_args: []const []const u8, stdin_data: []const u8, ui: ?ShellUi) !Result {
    const sandbox_exec = "exec 3>&250 2>&1 250>&-\nprintf '%s\\n' \"$1\" >&3\nshift\nexec \"$@\"\n";
    var raw_argv: std.ArrayList([]const u8) = .empty;
    try raw_argv.appendSlice(arena, &.{ platform.bash(io), "-c", sandbox_exec, "_", sandbox.started, sandbox.exe_path, "--sairen-tool", tool_name });
    try raw_argv.appendSlice(arena, tool_args);
    const hooks = ui orelse ShellUi{};
    var tries: usize = 1;
    while (true) : (tries += 1) {
        try sandbox.settle(arena, io);
        var child = try std.process.spawn(io, .{
            .argv = try sandbox.wrap(arena, io, hooks.spending, raw_argv.items),
            .environ_map = secrets.environment(),
            .stdin = if (stdin_data.len > 0) .pipe else .ignore,
            .stdout = .pipe,
            .stderr = .pipe,
        });
        const pid = child.id.?;
        interrupt.setChild(platform.fdOfHandle(pid));
        defer interrupt.clearChild();
        errdefer {
            stop(arena, io, platform.fdOfHandle(pid), false);
            child.kill(io);
        }
        const rc = linux.pidfd_open(platform.fdOfHandle(pid), 0);
        if (posix.errno(rc) != .SUCCESS) return error.PidfdUnavailable;
        const pidfd: posix.fd_t = @intCast(rc);
        defer _ = linux.close(pidfd);

        const pipe = platform.fdOfHandle(child.stdout.?.handle);
        const progress_pipe = platform.fdOfHandle(child.stderr.?.handle);
        var stdin_fd: posix.fd_t = -1;
        var sent: usize = 0;
        if (child.stdin) |f| {
            stdin_fd = platform.fdOfHandle(f.handle);
            const flags = linux.fcntl(stdin_fd, linux.F.GETFL, 0);
            const nonblock: u32 = @bitCast(linux.O{ .NONBLOCK = true });
            if (posix.errno(flags) == .SUCCESS) {
                _ = linux.fcntl(stdin_fd, linux.F.SETFL, flags | nonblock);
            }
        }
        var fds = [_]posix.pollfd{
            .{ .fd = pidfd, .events = posix.POLL.IN, .revents = 0 },
            .{ .fd = pipe, .events = posix.POLL.IN, .revents = 0 },
            .{ .fd = progress_pipe, .events = posix.POLL.IN, .revents = 0 },
            .{ .fd = stdin_fd, .events = posix.POLL.OUT, .revents = 0 },
        };
        var tail: Tail = .{ .arena = arena };
        var lines: Lines = .{ .arena = arena, .progress = hooks.progress, .evidence = hooks.evidence };
        const deadline = nowMs() + @as(i64, default_timeout_s) * std.time.ms_per_s;
        var timed_out = false;
        while (true) {
            const left = deadline - nowMs();
            if (left <= 0 and !timed_out) {
                timed_out = true;
                stop(arena, io, platform.fdOfHandle(pid), false);
            }
            const wait_ms: i32 = if (timed_out) -1 else @intCast(@min(left, std.math.maxInt(i32)));
            _ = try posix.poll(&fds, wait_ms);
            if (fds[3].fd >= 0 and fds[3].revents != 0) {
                if (fds[3].revents & (posix.POLL.ERR | posix.POLL.HUP) != 0) {
                    child.stdin.?.close(io);
                    child.stdin = null;
                    fds[3].fd = -1;
                } else if (sent < stdin_data.len) {
                    const rc_w = linux.write(stdin_fd, stdin_data[sent..].ptr, stdin_data.len - sent);
                    switch (posix.errno(rc_w)) {
                        .SUCCESS => sent += rc_w,
                        .AGAIN => {},
                        else => sent = stdin_data.len,
                    }
                }
                if (sent >= stdin_data.len and child.stdin != null) {
                    child.stdin.?.close(io);
                    child.stdin = null;
                    fds[3].fd = -1;
                }
            }
            if (fds[2].revents != 0 and !try lines.readFrom(progress_pipe)) fds[2].fd = -1;
            if (fds[1].revents != 0 and !try tail.readFrom(pipe)) fds[1].fd = -1;
            if (fds[0].revents != 0) break;
        }
        if (child.stdin) |f| {
            f.close(io);
            child.stdin = null;
        }
        fds[0].fd = -1;
        fds[3].fd = -1;
        var rounds: usize = 0;
        while ((fds[1].fd >= 0 or fds[2].fd >= 0) and rounds < 256) : (rounds += 1) {
            if (try posix.poll(fds[0..3], 0) == 0) break;
            if (fds[2].revents != 0 and !try lines.readFrom(progress_pipe)) fds[2].fd = -1;
            if (fds[1].revents != 0 and !try tail.readFrom(pipe)) fds[1].fd = -1;
        }
        interrupt.clearChild();
        const term = try child.wait(io);
        var out = try tail.finish();
        try sandbox.settle(arena, io);
        const ran = term.success() or lines.started or timed_out or interrupt.requested() or !std.mem.startsWith(u8, out.items, "bwrap: ");
        if (!ran and tries < sandbox.max_tries) continue;
        try out.appendSlice(arena, try sandbox.notice(arena, io));
        if (interrupt.requested()) {
            try out.appendSlice(arena, "\n[interrupted by the user]");
            return .{ .ok = false, .text = try secrets.scrub(arena, out.items) };
        }
        if (timed_out) {
            try out.print(arena, "\n[timed out after {d}s and was killed]", .{default_timeout_s});
            return .{ .ok = false, .text = try secrets.scrub(arena, out.items) };
        }
        return .{
            .ok = term.success(),
            .text = try secrets.scrub(arena, if (std.mem.eql(u8, tool_name, "read") and term.success()) out.items else std.mem.trimEnd(u8, out.items, "\n")),
        };
    }
}

/// `ran` becomes false when the sandbox failed before the script began.
fn shellOnce(arena: Allocator, io: Io, prelude: []const u8, command: []const u8, timeout: ?u31, own_group: bool, ui: ?ShellUi, worker: ?[]const u8, ran: ?*bool) !Result {
    if (std.mem.findScalar(u8, command, 0) != null) return failure(arena, "Bash scripts cannot contain NUL bytes", .{});
    const hooks = ui orelse ShellUi{};
    // Fd 3 keeps the stderr pipe for progress before stderr joins the result.
    // On its own line so that a syntax error in the command is captured too.
    // A composer means a user is there, which is the whole licence `m.ask`
    // needs; headless and subagent scripts never get the flag.
    const aside: ?platform.Progress = if (comptime platform.is_windows) try .init(arena, io) else null;
    defer if (comptime platform.is_windows) aside.?.deinit(io);
    const announced = if (comptime platform.is_windows) try std.fmt.allocPrint(arena, "export {s}='{s}'\n", .{ platform.Progress.variable, aside.?.file.path }) else "";
    const script = try std.mem.concat(arena, u8, &.{ announced, if (sandbox.active != null) sandbox.redirect else "exec 3>&2 2>&1\n", if (hooks.output != null or hooks.client != null) "__sairen_interactive=1\n" else "", if (sandbox.network != null) sandbox.git_function else "", prelude, command });
    try secrets.learn(arena, command);
    try sandbox.settle(arena, io);
    const guard_tier: ?memguard.Tier = if (worker != null) .tier1 else null;
    var mem = if (hooks.memguard) memguard.begin(io, secrets.environment(), command, nowMs(), guard_tier) else memguard.Guard{};
    defer _ = mem.finish(io);
    const script_file: ?platform.Handoff = if (comptime platform.is_windows)
        if (worker == null) try platform.Handoff.init(arena, io, "sairen-script", script) else null
    else
        null;
    defer if (script_file) |sf| sf.deinit(io);
    const base_argv = try sandbox.wrap(arena, io, hooks.spending, if (worker) |exe|
        &.{ exe, "--sairen-tool", "shell-native", command, script }
    else if (script_file) |sf|
        &.{ platform.bash(io), sf.path }
    else
        &.{ platform.bash(io), "-c", script });
    var child = try std.process.spawn(io, .{
        .argv = try mem.wrapArgv(arena, base_argv),
        .environ_map = secrets.environment(),
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .pgid = if (comptime platform.is_windows) null else if (own_group) 0 else null,
    });
    const pid = child.id.?;
    interrupt.setChild(platform.fdOfHandle(pid));
    defer interrupt.clearChild();
    errdefer {
        mem.killCgroup(io);
        stop(arena, io, platform.fdOfHandle(pid), own_group);
        child.kill(io);
    }

    const pidfd: posix.fd_t = if (comptime platform.is_windows) -1 else pidfd: {
        const rc = linux.pidfd_open(platform.fdOfHandle(pid), 0);
        if (posix.errno(rc) != .SUCCESS) return error.PidfdUnavailable;
        break :pidfd @intCast(rc);
    };
    defer if (comptime !platform.is_windows) {
        _ = linux.close(pidfd);
    };

    const pipe = platform.fdOfHandle(child.stdout.?.handle);
    const progress_pipe = platform.fdOfHandle(child.stderr.?.handle);
    var fds = [_]posix.pollfd{
        .{ .fd = pidfd, .events = posix.POLL.IN, .revents = 0 },
        .{ .fd = pipe, .events = posix.POLL.IN, .revents = 0 },
        .{ .fd = progress_pipe, .events = posix.POLL.IN, .revents = 0 },
        undefined, // composer, only while waiting for the process
    };
    const seconds: i64 = timeout orelse default_timeout_s;
    var deadline = nowMs() + seconds * std.time.ms_per_s;
    var tail: Tail = .{ .arena = arena };
    var compact_out: CompactOutput = .{ .arena = arena, .limit = max_bytes, .preserve_head = false };
    var lines: Lines = .{ .arena = arena, .progress = hooks.progress, .evidence = hooks.evidence };
    var reports: Lines = .{ .arena = arena, .progress = hooks.progress, .evidence = hooks.evidence, .file = aside };
    if (comptime platform.is_windows) lines.aside = &reports;
    var timed_out = false;
    var paused_at: ?i64 = null;
    while (true) {
        // Time the user spends answering `m.ask` isn't run time, so the
        // deadline moves by however long a question was up.
        const asking = if (hooks.output) |out| out.questions.active() else if (hooks.client) |client| client.asking(client.ctx) else false;
        if (hooks.output != null or hooks.client != null) {
            if (asking) {
                if (paused_at == null) paused_at = nowMs();
            } else if (paused_at) |at| {
                deadline += nowMs() - at;
                paused_at = null;
            }
        }
        const now = nowMs();
        if (paused_at == null and mem.pollTick(io, platform.fdOfHandle(pid), now)) {
            mem.killCgroup(io);
            stop(arena, io, platform.fdOfHandle(pid), own_group);
        }
        const left = if (paused_at != null) 1000 else deadline - now;
        if (paused_at == null and left <= 0 and !timed_out) {
            timed_out = true;
            mem.killCgroup(io);
            stop(arena, io, platform.fdOfHandle(pid), own_group);
        }
        const mem_wait = if (paused_at == null and !timed_out) mem.nextWaitMs(now) else std.math.maxInt(i32);
        var wait_ms: i32 = if (timed_out or mem.watchdog_killed) -1 else @intCast(@min(@min(left, mem_wait), std.math.maxInt(i32)));
        if (comptime platform.is_windows) {
            if (wait_ms < 0 or wait_ms > 20) wait_ms = 20;
        }
        if (hooks.output) |out| {
            try out.poll(&fds, wait_ms);
        } else {
            _ = try posix.poll(fds[0..3], wait_ms);
        }
        if (fds[2].revents != 0 and !try lines.readFrom(progress_pipe)) fds[2].fd = -1;
        if (fds[1].revents != 0) {
            const alive = if (hooks.compact) try compact_out.readFrom(pipe) else try tail.readFrom(pipe);
            if (!alive) fds[1].fd = -1;
        }
        if (comptime platform.is_windows) {
            reports.drain();
            if (platform.processExited(pid)) break;
        } else if (fds[0].revents != 0) break;
    }
    // Take what is already in the pipes, bounded in case a survivor keeps writing.
    fds[0].fd = -1;
    var rounds: usize = 0;
    while ((fds[1].fd >= 0 or fds[2].fd >= 0) and rounds < 256) : (rounds += 1) {
        if (try posix.poll(fds[0..3], 0) == 0) break;
        if (fds[2].revents != 0 and !try lines.readFrom(progress_pipe)) fds[2].fd = -1;
        if (fds[1].revents != 0) {
            const alive = if (hooks.compact) try compact_out.readFrom(pipe) else try tail.readFrom(pipe);
            if (!alive) fds[1].fd = -1;
        }
    }

    reports.drain();
    // Ctrl-C, a timeout or an early exit can leave a question up for a
    // script that's gone; it doesn't outlive its script.
    if (hooks.output) |out| out.questions.dropAll("the script ended before the question was answered");
    interrupt.clearChild();
    const term = try child.wait(io);
    const mem_outcome = mem.finish(io);
    var out = if (hooks.compact) try compact_out.finish() else try tail.finish();
    if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') try out.append(arena, '\n');
    try sandbox.settle(arena, io);
    if (ran) |r| r.* = term.success() or lines.started or timed_out or (mem_outcome != null and mem_outcome.?.killed) or interrupt.requested() or !std.mem.startsWith(u8, out.items, "bwrap: ");
    try out.appendSlice(arena, try sandbox.notice(arena, io));
    try secrets.learn(arena, command);
    if (interrupt.requested()) {
        try out.appendSlice(arena, "[interrupted by the user]");
    } else if (mem_outcome) |outcome| {
        try out.appendSlice(arena, try memguard.formatFooter(arena, outcome));
    } else if (timed_out) {
        try out.print(arena, "[timed out after {d}s and was killed]", .{seconds});
    } else if (!term.success()) {
        try out.print(arena, "[{f}]", .{term});
    } else {
        return .{ .ok = true, .text = if (out.items.len == 0) "[no output]" else try secrets.scrub(arena, out.items) };
    }
    return .{ .ok = false, .text = try secrets.scrub(arena, out.items) };
}

/// Complete progress lines, with an overlong one dropped rather than
/// buffered: fd 3 is script-writable, so it gets the same suspicion as
/// ordinary output.
const Lines = struct {
    arena: Allocator,
    evidence: ?*@import("../core/evidence.zig") = null,
    progress: ?Progress,
    list: std.ArrayList(u8) = .empty,
    dropping: bool = false,
    /// The sandbox was set up and the script began.
    started: bool = false,
    /// On Windows, the reports that programs send by file.
    aside: ?*Lines = null,
    file: ?platform.Progress = null,

    fn readFrom(l: *Lines, fd: posix.fd_t) !bool {
        var buf: [4096]u8 = undefined;
        const n = try posix.read(fd, &buf);
        // What programs reported before this came first.
        if (l.aside) |from| from.drain();
        if (n == 0) return false;
        try l.feed(buf[0..n]);
        return true;
    }

    /// Takes what programs under the script have written to `file`.
    fn drain(l: *Lines) void {
        if (comptime !platform.is_windows) return;
        var buf: [4096]u8 = undefined;
        while (true) {
            const n = l.file.?.read(&buf);
            if (n == 0) return;
            l.feed(buf[0..n]) catch return;
        }
    }

    fn feed(l: *Lines, bytes: []u8) !void {
        var rest = bytes;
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
            if (!l.started and std.mem.eql(u8, l.list.items, sandbox.started)) {
                l.started = true;
                l.list.clearRetainingCapacity();
                rest = rest[at + 1 ..];
                continue;
            }
            if (!l.dropping and try secrets.observe(l.arena, l.list.items)) {
                std.crypto.secureZero(u8, l.list.items);
                l.list.shrinkRetainingCapacity(0);
                rest = rest[at + 1 ..];
                continue;
            }
            // `m.verify` sends its arguments expanded, and a reviewer reads them.
            if (!l.dropping) {
                const clean = try secrets.scrub(l.arena, l.list.items);
                if (clean.ptr != l.list.items.ptr) {
                    l.list.clearRetainingCapacity();
                    try l.list.appendSlice(l.arena, clean);
                }
            }
            if (!l.dropping) if (l.evidence) |e| e.observe(l.list.items);
            if (!l.dropping and !std.mem.startsWith(u8, l.list.items, "verify\t") and !std.mem.startsWith(u8, l.list.items, "verifying\t") and !std.mem.startsWith(u8, l.list.items, "merged\t") and !std.mem.startsWith(u8, l.list.items, "touched\t") and !std.mem.startsWith(u8, l.list.items, "defined\t") and !std.mem.startsWith(u8, l.list.items, "seen\t")) if (l.progress) |p| try p.line(p.ctx, l.list.items);
            l.list.shrinkRetainingCapacity(0);
            l.dropping = false;
            rest = rest[at + 1 ..];
        }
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
pub fn killTree(arena: Allocator, io: Io, root: i32) void {
    if (platform.is_windows) {
        _ = linux.kill(root, .KILL);
        return;
    }
    var procs: std.ArrayList(platform.Process) = .empty;
    if (platform.is_macos) {
        procs = platform.processes(arena) catch .empty;
    } else if (Io.Dir.openDirAbsolute(io, "/proc", .{ .iterate = true })) |dir| {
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
            const stat = reader.interface.allocRemaining(arena, .limited(max_proc_stat)) catch continue;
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

/// Strips ANSI CSI escapes and resolves `\r` progress overwrites while
/// keeping either head+tail (for `fold`/`waterfill`) or a full-budget tail
/// (for top-level `execute` so linear multi-file reads don't shrink tail space).
pub const CompactOutput = struct {
    arena: Allocator,
    limit: usize = max_bytes,
    preserve_head: bool = true,
    head: std.ArrayList(u8) = .empty,
    tail: std.ArrayList(u8) = .empty,
    line_buf: std.ArrayList(u8) = .empty,
    total: usize = 0,
    ansi_state: enum { normal, esc, csi } = .normal,
    ansi_len: usize = 0,
    pending_cr: bool = false,

    pub fn readFrom(c: *CompactOutput, fd: posix.fd_t) !bool {
        var buf: [16 * 1024]u8 = undefined;
        const n = try posix.read(fd, &buf);
        if (n == 0) return false;
        try c.feed(buf[0..n]);
        return true;
    }

    pub fn feed(c: *CompactOutput, data: []const u8) !void {
        for (data) |b| {
            switch (c.ansi_state) {
                .normal => {
                    if (b == 0x1b) {
                        c.ansi_state = .esc;
                        c.ansi_len = 0;
                    } else if (b == '\r') {
                        c.pending_cr = true;
                    } else if (b == '\n') {
                        c.pending_cr = false;
                        try c.line_buf.append(c.arena, '\n');
                        try c.emit(c.line_buf.items);
                        c.line_buf.shrinkRetainingCapacity(0);
                    } else {
                        if (c.pending_cr) {
                            // Overwrite the current line (progress bar / spinner).
                            c.line_buf.shrinkRetainingCapacity(0);
                            c.pending_cr = false;
                        }
                        try c.line_buf.append(c.arena, b);
                        if (c.line_buf.items.len >= 4096) {
                            try c.emit(c.line_buf.items);
                            c.line_buf.shrinkRetainingCapacity(0);
                        }
                    }
                },
                .esc => {
                    if (b == '[') {
                        c.ansi_state = .csi;
                        c.ansi_len = 0;
                    } else {
                        // Drop two-byte escape or return to normal cleanly.
                        c.ansi_state = .normal;
                    }
                },
                .csi => {
                    c.ansi_len += 1;
                    if ((b >= 0x40 and b <= 0x7e) or c.ansi_len > 64) {
                        c.ansi_state = .normal;
                    }
                },
            }
        }
    }

    fn emit(c: *CompactOutput, chunk: []const u8) !void {
        if (chunk.len == 0) return;
        const head_cap = if (c.preserve_head) @max(@as(usize, 512), (c.limit * 35) / 100) else 0;
        const tail_cap = c.limit -| head_cap;
        c.total += chunk.len;
        if (c.head.items.len < c.limit) {
            const room = c.limit - c.head.items.len;
            const take = @min(room, chunk.len);
            try c.head.appendSlice(c.arena, chunk[0..take]);
        }
        if (tail_cap > 0) {
            if (c.tail.items.len + chunk.len > 2 * tail_cap) {
                const keep = @min(c.tail.items.len, tail_cap);
                const drop = c.tail.items.len - keep;
                std.mem.copyForwards(u8, c.tail.items[0..keep], c.tail.items[drop..]);
                c.tail.shrinkRetainingCapacity(keep);
            }
            if (chunk.len >= tail_cap) {
                c.tail.shrinkRetainingCapacity(0);
                try c.tail.appendSlice(c.arena, chunk[chunk.len - tail_cap ..]);
            } else {
                try c.tail.appendSlice(c.arena, chunk);
            }
        }
    }

    pub fn finish(c: *CompactOutput) !std.ArrayList(u8) {
        if (c.line_buf.items.len > 0) {
            try c.emit(c.line_buf.items);
            c.line_buf.shrinkRetainingCapacity(0);
        }
        if (c.total <= c.limit) return c.head;

        if (!c.preserve_head) {
            const tail_start = c.tail.items.len -| c.limit;
            var tail_slice = c.tail.items[tail_start..];
            if (std.mem.findScalar(u8, tail_slice[0 .. tail_slice.len / 2], '\n')) |nl| {
                tail_slice = tail_slice[nl + 1 ..];
            }
            var out: std.ArrayList(u8) = .empty;
            try out.print(c.arena, "[showing the last {d} of {d} bytes]\n", .{ tail_slice.len, c.total });
            try out.appendSlice(c.arena, tail_slice);
            return out;
        }

        const marker_reserve: usize = 64;
        const usable = c.limit -| marker_reserve;
        const head_cap = @max(@as(usize, 128), (usable * 35) / 100);
        const tail_cap = usable -| head_cap;
        var head_slice = c.head.items[0..@min(c.head.items.len, head_cap)];
        if (std.mem.findScalarLast(u8, head_slice, '\n')) |nl| {
            if (nl >= head_slice.len / 3) head_slice = head_slice[0 .. nl + 1];
        } else {
            var end = head_slice.len;
            while (end > 0 and head_slice[end - 1] & 0xC0 == 0x80) end -= 1;
            head_slice = head_slice[0..end];
        }

        const tail_start = c.tail.items.len -| tail_cap;
        var tail_slice = c.tail.items[tail_start..];
        if (std.mem.findScalar(u8, tail_slice[0 .. tail_slice.len / 2], '\n')) |nl| {
            tail_slice = tail_slice[nl + 1 ..];
        } else {
            var start: usize = 0;
            while (start < tail_slice.len and tail_slice[start] & 0xC0 == 0x80) start += 1;
            tail_slice = tail_slice[start..];
        }

        const omitted = c.total -| (head_slice.len + tail_slice.len);
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(c.arena, head_slice);
        if (head_slice.len > 0 and head_slice[head_slice.len - 1] != '\n') try out.append(c.arena, '\n');
        try out.print(c.arena, "[... omitted {d} of {d} bytes ...]\n", .{ omitted, c.total });
        try out.appendSlice(c.arena, tail_slice);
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

test "edit names literal escapes instead of sending the model back to read" {
    var t: TestDir = .init();
    defer t.deinit();
    const a = t.arena.allocator();
    const path = try t.path("f");
    const content = "    /// HTTP status when known.\n    provider_status: ?u16 = null,\n";
    _ = try write(a, testing.io, .{ .path = path, .content = content });
    // The exact failure from the ChatGPT traces: right text, wrong quoting.
    const missed = try edit(a, testing.io, .{ .path = path, .old = "    /// HTTP status when known.\\n    provider_status: ?u16 = null,\\n", .new = "x" });
    try testing.expect(!missed.ok);
    try testing.expect(std.mem.find(u8, missed.text, "matches at line 1") != null);
    try testing.expect(std.mem.find(u8, missed.text, "real newlines") != null);
    try testing.expectEqualStrings(content, (try read(a, testing.io, .{ .path = path })).text);
    // An unrelated miss keeps the generic message.
    const other = try edit(a, testing.io, .{ .path = path, .old = "nope\\nmore", .new = "x" });
    try testing.expect(std.mem.find(u8, other.text, "copy the text exactly") != null);
    // Source that legitimately contains "\n", joined by the same two
    // characters: each escape has to be free to match either way.
    _ = try write(a, testing.io, .{ .path = path, .content = "const s = \"a\\n\";\nconst t = 2;\n" });
    const mixed = try edit(a, testing.io, .{ .path = path, .old = "const s = \"a\\n\";\\nconst t = 2;", .new = "x" });
    try testing.expect(!mixed.ok);
    try testing.expect(std.mem.find(u8, mixed.text, "matches at line 1") != null);
    _ = try write(a, testing.io, .{ .path = path, .content = content });
    // A matching anchor whose replacement smuggles in a literal escape
    // still lands, with a note.
    const landed = try edit(a, testing.io, .{ .path = path, .old = "provider_status: ?u16 = null,", .new = "provider_status: ?u16 = null,\\n    request_id: ?[]const u8 = null," });
    try testing.expect(landed.ok);
    try testing.expect(std.mem.find(u8, landed.text, "literal \\n, two characters") != null);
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

test "compact output strips ANSI and CR progress bars and preserves head+tail" {
    var t: TestDir = .init();
    defer t.deinit();
    const a = t.arena.allocator();

    var c: CompactOutput = .{ .arena = a, .limit = 2000 };
    try c.feed("\x1b[32mSTART\x1b[0m\nloading 10%\rloading 50%\rloading 100%\n");
    for (0..200) |i| {
        const line = try std.fmt.allocPrint(a, "middle line {d:04} xxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\n", .{i});
        try c.feed(line);
    }
    try c.feed("\x1b[31mEND_MARKER\x1b[0m\n");
    const out = try c.finish();
    try testing.expect(std.mem.find(u8, out.items, "START\n") != null);
    try testing.expect(std.mem.find(u8, out.items, "loading 100%\n") != null);
    try testing.expect(std.mem.find(u8, out.items, "loading 10%") == null);
    try testing.expect(std.mem.find(u8, out.items, "\x1b[") == null);
    try testing.expect(std.mem.find(u8, out.items, "[... omitted ") != null);
    try testing.expect(std.mem.endsWith(u8, out.items, "END_MARKER\n"));
    try testing.expect(out.items.len <= 2000);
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
    if (platform.is_windows) return error.SkipZigTest; // no POSIX process groups / kill(pid, 0) on Windows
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
