//! The model's context limit for a run without a session: -p, --json and
//! subagents. Nothing is asked until the conversation has grown enough for
//! the answer to matter, and nothing ever waits for it.

const std = @import("std");
const platform = @import("platform");
const posix = platform.posix;
const Io = std.Io;
const linux = @import("platform").linux;
const tui = @import("tui");
const Agent = @import("agent.zig").Agent;
const Output = @import("../ui/output.zig").Output;
const Job = @import("../config/settings_job.zig").Job;
const WindowQuery = @import("../provider/auth.zig").WindowQuery;

/// Most runs end below this and never start the lookup. A window too small
/// for it to help is noticed when the provider refuses a request.
const min_tokens = 16_000;
const deadline_ms = 10_000;

pub const Lookup = struct {
    agent: *Agent,
    env: *const std.process.Environ.Map,
    window: ?u64 = null,
    job: ?Job = null,
    /// One attempt per run, so a failing endpoint isn't asked every step.
    tried: bool = false,
    deadline: i64 = 0,

    pub fn source(l: *Lookup) Output.TokensSource {
        return .{ .ctx = l, .get = get };
    }

    pub fn deinit(l: *Lookup) void {
        if (l.job) |*job| job.deinit(l.agent.gpa, l.agent.io);
        l.job = null;
    }

    fn get(ctx: *anyopaque) ?u64 {
        const l: *Lookup = @ptrCast(@alignCast(ctx));
        if (l.window != null) return l.window;
        if (!l.tried) {
            if (l.agent.config.models_url.len == 0 or l.agent.contextTokens() < min_tokens) return null;
            l.tried = true;
            l.deadline = tui.session.milliseconds() + deadline_ms;
            l.start() catch l.deinit();
        }
        if (l.job) |*job| {
            if (job.poll(l.agent.gpa, l.agent.io) catch false) |ok| {
                if (ok) l.window = parse(job.output.items);
                l.deinit();
            } else if (tui.session.milliseconds() >= l.deadline) l.deinit();
        }
        return l.window;
    }

    fn start(l: *Lookup) !void {
        // Credentials go through the pipe, never argv or the environment.
        var line: Io.Writer.Allocating = .init(l.agent.gpa);
        defer line.deinit();
        var query: WindowQuery = .from(l.agent.config);
        query.timeout_ms = deadline_ms;
        query.parent = linux.getpid();
        try std.json.Stringify.value(query, .{}, &line.writer);
        l.job = try Job.start(l.agent.gpa, l.agent.io, l.env, &.{"--sairen-window"});
        try l.job.?.answer(l.agent.io, line.written());
    }
};

/// For the child. `get` only checks the deadline between steps, and a
/// killed parent never does, so the kernel ends the child in both cases.
pub fn confine(parent: i32, timeout_ms: u32) void {
    _ = linux.prctl(@backingInt(linux.PR.SET_PDEATHSIG), @backingInt(linux.SIG.KILL), 0, 0, 0);
    // The parent may have died before that took effect.
    if (linux.getppid() != parent) linux.exit_group(1);
    limitTime(timeout_ms);
}

/// Ends this process after a while, whatever it's blocked on.
pub fn limitTime(timeout_ms: u32) void {
    posix.sigaction(.ALRM, &.{
        .handler = .{ .handler = posix.SIG.DFL },
        .mask = posix.sigemptyset(),
        .flags = 0,
    }, null);
    // setitimer counts microseconds, whatever std calls the field.
    _ = linux.setitimer(@backingInt(linux.ITIMER.REAL), &.{
        .it_interval = .{ .sec = 0, .nsec = 0 },
        .it_value = .{ .sec = timeout_ms / 1000, .nsec = timeout_ms % 1000 * 1000 },
    }, null);
}

/// A blank first line means the catalog had thinking levels but no window.
fn parse(output: []const u8) ?u64 {
    const end = std.mem.findScalar(u8, output, '\n') orelse output.len;
    const window = std.fmt.parseInt(u64, std.mem.trim(u8, output[0..end], " \r"), 10) catch return null;
    return if (window > 0) window else null;
}

test "the lookup's first line is the window or nothing" {
    try std.testing.expectEqual(@as(?u64, 200000), parse("200000\nlow high\n"));
    for ([_][]const u8{ "", "\nlow high\n", "0\n", "many\n" }) |text| try std.testing.expectEqual(null, parse(text));
}
