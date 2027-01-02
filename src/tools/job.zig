//! `m.term job`: a command that reports back when it ends.
//!
//! The job's terminal runs this binary, which starts the command, waits for
//! it and sends the outcome to the inbox of the agent that asked. The runner
//! lives in the terminal, so nothing polls and the script can end at once.
//! Afterwards a shell takes the terminal over, with the output still there.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const platform = @import("platform");
const posix = platform.posix;
const linux = platform.linux;

const inbox = @import("../agent/inbox.zig");
const config = @import("../config/config.zig");
const Budget = @import("../core/spending.zig").Budget;
const spending = @import("../core/spending.zig").variable;
const memguard = @import("memguard.zig");
const term = @import("term.zig");
const tools = @import("tools.zig");

/// The terminal's `@sairen_job` option until the job ends; then the outcome.
pub const running = "running";
const tail_lines = 30;
const tail_bytes = 4 * 1024;
const max_spec_bytes = 16 * 1024 * 1024;
const start_tries = 250;
const start_poll_ms = 20;
const output_tries = 50;
const output_poll_ms = 100;

/// What the runner needs. The tmux server's own environment dates from its
/// first terminal, maybe in another project, so the script's comes along.
const Spec = struct {
    name: []const u8,
    command: []const u8,
    watch_seconds: ?[]const u8 = null,
    /// The inbox directory and the agent in it to tell.
    dir: []const u8,
    agent: []const u8,
    /// Keys and values in turn.
    env: []const []const u8,
};

pub fn start(t: term.Tmux, script_env: *const std.process.Environ.Map, name: []const u8, pane: []const u8, rest: []const []const u8, watch_seconds: ?[]const u8) !tools.Result {
    const a = t.arena;
    const text = try std.mem.join(a, " ", rest);
    if (std.mem.trim(u8, text, " \t\r\n").len == 0) return tools.failure(a, "usage: m.term job NAME COMMAND", .{});
    const agent = script_env.get(inbox.id_variable) orelse "";
    if (agent.len == 0) return tools.failure(a, "a job reports to an agent's inbox, and this one has none; use m.term start", .{});

    const exists = (try t.run(&.{ "has-session", "-t", pane })).term.success();
    if (exists) {
        const r = try t.run(&.{ "display-message", "-p", "-t", pane, "#{pane_pid} #{@sairen_job}" });
        const described = std.mem.trimEnd(u8, r.stdout, " \n");
        const space = std.mem.findScalar(u8, described, ' ') orelse
            return tools.failure(a, "the terminal \"{s}\" isn't a finished job; pick another name", .{name});
        if (std.mem.eql(u8, described[space + 1 ..], running))
            return tools.failure(a, "the job \"{s}\" is still running; stop it or pick another name", .{name});
        if (!try term.shellHasTerminal(t, r.stdout))
            return tools.failure(a, "something else is running in \"{s}\" now; pick another name", .{name});
    }

    var env: std.ArrayList([]const u8) = .empty;
    for (t.env.keys(), t.env.values()) |key, value| try env.appendSlice(a, &.{ key, value });
    // The job still counts toward this run's limit, and so does anything a
    // script types into its shell afterwards.
    if (script_env.get(spending)) |ids| try env.appendSlice(a, &.{ spending, ids });
    const dir = try inbox.directory(a, script_env);
    const path = try std.fmt.allocPrint(a, "{s}/job-{d}", .{ dir, linux.getpid() });
    try config.save(t.io, path, try std.json.Stringify.valueAlloc(a, Spec{
        .name = name,
        .command = text,
        .watch_seconds = watch_seconds,
        .dir = dir,
        .agent = agent,
        .env = env.items,
    }, .{}));
    // The runner deletes it once read. It holds the environment, so it
    // mustn't stay behind if the runner never came up.
    defer Io.Dir.cwd().deleteFile(t.io, path) catch {};

    // Through /proc, which still works after a build replaced the binary.
    // This process outlasts the exec, since it waits for the file to go.
    const exe = try platform.exePath(a);
    const cwd = try std.process.currentPathAlloc(t.io, a);
    const runner = [_][]const u8{ exe, "--sairen-tool", "term-job", path };
    const r = try t.run(try std.mem.concat(a, []const u8, &.{
        // Respawning keeps a user who has the old job open attached.
        if (exists) &.{ "respawn-pane", "-k", "-t", pane, "-c", cwd } else &.{ "new-session", "-d", "-s", name, "-x", "120", "-y", "40", "-c", cwd },
        &runner,
    }));
    if (!r.term.success()) return term.failed(a, r);
    for (0..start_tries) |_| {
        Io.Dir.cwd().access(t.io, path, .{}) catch
            return term.done(a, "job {s} is running; a message will say how it ended. The user can watch it with: cin terminal {s}", .{ name, name });
        try t.io.sleep(.fromMilliseconds(start_poll_ms), .awake);
    }
    _ = try t.run(&.{ "kill-session", "-t", pane });
    return tools.failure(a, "the job \"{s}\" didn't start", .{name});
}

/// The runner, inside the job's terminal. Ends as the user's shell.
pub fn run(arena: Allocator, io: Io, own_env: *const std.process.Environ.Map, args: []const []const u8) !u8 {
    if (args.len != 1) return 2;
    const text = try Io.Dir.cwd().readFileAlloc(io, args[0], arena, .limited(max_spec_bytes));
    const spec = try std.json.parseFromSliceLeaky(Spec, arena, text, .{});
    var env: std.process.Environ.Map = .init(arena);
    var i: usize = 0;
    while (i + 1 < spec.env.len) : (i += 2) try env.put(spec.env[i], spec.env[i + 1]);
    try env.put("TERM", own_env.get("TERM") orelse "screen");

    const t: term.Tmux = .{ .arena = arena, .io = io, .env = &env };
    const pane = try std.fmt.allocPrint(arena, "={s}:", .{spec.name});
    // Ctrl-C is for the command. A handler, because exec resets one, while
    // the command would inherit an ignored signal.
    const act: posix.Sigaction = .{ .handler = .{ .handler = leaveToCommand }, .mask = posix.sigemptyset(), .flags = linux.SA.RESTART };
    posix.sigaction(.INT, &act, null);
    posix.sigaction(.QUIT, &act, null);
    memguard.setProcessEnv(&env);
    defer memguard.finishSession(io);
    const ids = env.get(spending) orelse "";
    _ = try t.run(&.{ "set-option", "-t", pane, "@sairen_job", running, ";", "set-option", "-t", pane, term.limit_option, ids });
    // A reused terminal still has the previous job's output.
    _ = try t.run(&.{ "clear-history", "-t", pane });
    // Taken before the script can go on, so the total outlives the run that
    // started this job for as long as the job needs it.
    var budget = Budget.init(arena, io, &env, .{}, false);
    try Io.Dir.cwd().deleteFile(io, args[0]);

    const started = Io.Clock.awake.now(io);
    const outcome = if (execute(arena, io, &env, spec)) |ended|
        try describe(arena, ended.term, ended.mem, @intCast(@max(0, started.durationTo(Io.Clock.awake.now(io)).toMilliseconds())))
    else |err|
        try std.fmt.allocPrint(arena, "couldn't start: {t}", .{err});

    if (budget) |*b| b.deinit();

    const closing = try std.fmt.allocPrint(arena, "[job {s} {s}]", .{ spec.name, outcome });
    var buf: [256]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(io, &buf);
    try stdout.interface.print("\x1b[0m\n{s}\n", .{closing});
    try stdout.interface.flush();
    const output = lastOutput(t, pane, closing) catch "";
    _ = t.run(&.{ "set-option", "-t", pane, "@sairen_job", outcome }) catch {};

    const said = if (output.len > 0) try std.fmt.allocPrint(arena, "{s}\n\n{s}", .{ outcome, output }) else outcome;
    // An agent that's gone can't be told; the terminal still shows it.
    inbox.report(arena, io, spec.dir, spec.agent, .{ .job = spec.name, .text = said }) catch {};
    // Tear down our session scope before exec replaces this process with the shell.
    memguard.finishSession(io);
    return std.process.replace(io, .{ .argv = &.{env.get("SHELL") orelse platform.bash(io)}, .environ_map = &env });
}

fn leaveToCommand(_: posix.SIG) callconv(.c) void {}

const RunOutcome = struct {
    term: std.process.Child.Term,
    mem: ?memguard.Outcome = null,
};

fn nowMs() i64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, @intCast(ts.sec)) * std.time.ms_per_s + @divTrunc(@as(i64, @intCast(ts.nsec)), std.time.ns_per_ms);
}

fn execute(arena: Allocator, io: Io, env: *const std.process.Environ.Map, spec: Spec) !RunOutcome {
    // As in a script, `build | tail` fails when the build does.
    const bash = platform.bash(io);
    const base_argv: []const []const u8 = if (spec.watch_seconds) |seconds|
        &.{ bash, "-c", @embedFile("watch.bash"), "watch", seconds, spec.command }
    else
        &.{ bash, "-o", "pipefail", "-c", spec.command };
    var mem = memguard.begin(io, env, spec.command, nowMs(), .tier2);
    defer _ = mem.finish(io);
    var child = try std.process.spawn(io, .{
        .argv = try mem.wrapArgv(arena, base_argv),
        .environ_map = env,
    });
    const pid = platform.fdOfHandle(child.id.?);
    errdefer {
        mem.killCgroup(io);
        tools.killTree(arena, io, pid);
        child.kill(io);
    }
    if (mem.needsPoll()) {
        const rc = linux.pidfd_open(pid, 0);
        if (posix.errno(rc) == .SUCCESS) {
            const pidfd: posix.fd_t = @intCast(rc);
            defer _ = linux.close(pidfd);
            var fds = [_]posix.pollfd{.{ .fd = pidfd, .events = posix.POLL.IN, .revents = 0 }};
            while (true) {
                const now = nowMs();
                if (mem.pollTick(io, pid, now)) {
                    mem.killCgroup(io);
                    tools.killTree(arena, io, pid);
                }
                const wait_ms: i32 = if (mem.watchdog_killed) -1 else mem.nextWaitMs(now);
                _ = posix.poll(&fds, wait_ms) catch break;
                if (fds[0].revents != 0) break;
            }
        }
    }
    const ended = try child.wait(io);
    return .{ .term = ended, .mem = mem.finish(io) };
}

fn describe(arena: Allocator, ended: std.process.Child.Term, mem_outcome: ?memguard.Outcome, ms: u64) ![]const u8 {
    const s = ms / 1000;
    const took = if (s < 60)
        try std.fmt.allocPrint(arena, "{d}.{d}s", .{ s, ms % 1000 / 100 })
    else if (s < 3600)
        try std.fmt.allocPrint(arena, "{d}m{d}s", .{ s / 60, s % 60 })
    else
        try std.fmt.allocPrint(arena, "{d}h{d}m", .{ s / 3600, s % 3600 / 60 });
    if (mem_outcome) |outcome| if (outcome.killed) {
        return std.fmt.allocPrint(arena, "was killed after {s}: {s}", .{ took, try memguard.formatFooter(arena, outcome) });
    };
    return switch (ended) {
        .exited => |code| if (code == 0)
            std.fmt.allocPrint(arena, "finished after {s}", .{took})
        else
            std.fmt.allocPrint(arena, "failed with exit {d} after {s}", .{ code, took }),
        .signal, .stopped => |sig| std.fmt.allocPrint(arena, "was killed by {t} after {s}", .{ sig, took }),
        .unknown => std.fmt.allocPrint(arena, "ended abnormally after {s}", .{took}),
    };
}

/// tmux reads the terminal in its own time, so the output is complete only
/// once the closing line after it shows up.
fn lastOutput(t: term.Tmux, pane: []const u8, closing: []const u8) ![]const u8 {
    for (0..output_tries) |_| {
        const r = try t.run(&.{ "capture-pane", "-p", "-J", "-t", pane, "-S", "-200" });
        if (std.mem.findLast(u8, r.stdout, closing)) |end| return tail(t.arena, r.stdout[0..end]);
        try t.io.sleep(.fromMilliseconds(output_poll_ms), .awake);
    }
    return "";
}

fn tail(arena: Allocator, text: []const u8) ![]const u8 {
    var kept: std.ArrayList([]const u8) = .empty;
    var bytes: usize = 0;
    var lines = std.mem.splitBackwardsScalar(u8, std.mem.trim(u8, text, " \r\n"), '\n');
    while (lines.next()) |raw| {
        var line = std.mem.trimEnd(u8, raw, " \r");
        // One enormous line keeps its end, from a whole character on.
        if (kept.items.len == 0 and line.len > tail_bytes) {
            line = line[line.len - tail_bytes ..];
            while (line.len > 0 and line[0] & 0xc0 == 0x80) line = line[1..];
        }
        bytes += line.len + 1;
        if (kept.items.len == tail_lines or (kept.items.len > 0 and bytes > tail_bytes)) break;
        try kept.append(arena, line);
    }
    std.mem.reverse([]const u8, kept.items);
    return std.mem.join(arena, "\n", kept.items);
}

test "a report says how a job ended and how long it took" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try std.testing.expectEqualStrings("finished after 1.2s", try describe(a, .{ .exited = 0 }, null, 1250));
    try std.testing.expectEqualStrings("failed with exit 2 after 3m12s", try describe(a, .{ .exited = 2 }, null, 192_000));
    try std.testing.expectEqualStrings("was killed by TERM after 1h1m", try describe(a, .{ .signal = .TERM }, null, 3_660_000));
    const ended: std.process.Child.Term = if (comptime platform.is_windows) .{ .exited = 137 } else .{ .signal = .KILL };
    const mem_msg = try describe(a, ended, .{
        .killed = true,
        .limit_bytes = 512 * 1024 * 1024,
        .peak_bytes = 520 * 1024 * 1024,
        .source = .cgroup,
    }, 2100);
    try std.testing.expect(std.mem.find(u8, mem_msg, "memory limit 512 MiB exceeded") != null);
}

test "a report keeps only the end of the output" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try std.testing.expectEqualStrings("a\n\nb", try tail(a, "\na   \n\nb\n\n"));
    var text: std.ArrayList(u8) = .empty;
    for (0..40) |_| try text.appendSlice(a, "x\n");
    const many = try tail(a, try std.mem.concat(a, u8, &.{ "first\n", text.items, "last\n" }));
    try std.testing.expectEqual(tail_lines, std.mem.countScalar(u8, many, '\n') + 1);
    try std.testing.expect(std.mem.endsWith(u8, many, "x\nlast"));
    text.clearRetainingCapacity();
    for (0..tail_bytes) |_| try text.appendSlice(a, "é");
    try text.append(a, 'x');
    const long = try tail(a, text.items);
    try std.testing.expect(long.len <= tail_bytes and std.unicode.utf8ValidateSlice(long));
}
