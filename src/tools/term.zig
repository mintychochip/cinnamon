//! `m.term`: terminals that outlive a script, for programs that need one.
//!
//! They live on sairen's own tmux server, so nothing here can reach the
//! user's other terminals or tmux sessions. `cin terminal` attaches the
//! user to the same ones, which is how a terminal is shared.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const platform = @import("platform");
const linux = platform.linux;

const spending = @import("../core/spending.zig").variable;
const job = @import("job.zig");
const memguard = @import("memguard.zig");
const tools = @import("tools.zig");

const max_tmux_output = 4 * 1024 * 1024;
const max_tmux_errors = 64 * 1024;
const tmux_wait_s = 10;
const default_wait_s = 30;
const wait_poll_ms = 200;

pub const usage = "m.term start NAME [COMMAND] | job NAME COMMAND | watch NAME SECONDS CHECK | send NAME TEXT | key NAME KEY... | read NAME [LINES] | wait NAME [TEXT [SECONDS]] | list | stop NAME";
const session_format = "#{session_name}\t#{?session_attached,shared with the user,detached}\t#{pane_current_command}\t#{pane_current_path}#{?@sairen_job,\tjob #{@sairen_job},}";

pub const Tmux = struct {
    arena: Allocator,
    io: Io,
    env: *std.process.Environ.Map,

    pub fn run(t: Tmux, args: []const []const u8) !std.process.RunResult {
        const base_argv = try std.mem.concat(t.arena, []const u8, &.{ &base, args });
        // Starting the tmux server inside its own scope under `app-sairen.slice`
        // keeps it capped with the rest of sairen while preventing an ephemeral
        // script's `cmd-*` `cgroup.kill` from tearing down the server on exit.
        const argv = if (args.len > 0 and std.mem.eql(u8, args[0], "new-session"))
            try memguard.wrapSliceArgv(t.arena, t.io, t.env, base_argv)
        else
            base_argv;
        return @import("../core/optional_tool.zig").run(t.arena, t.io, .{
            .argv = argv,
            .environ_map = t.env,
            .stdout_limit = .limited(max_tmux_output),
            .stderr_limit = .limited(max_tmux_errors),
            .timeout = .{ .duration = .{ .raw = .fromSeconds(tmux_wait_s), .clock = .awake } },
        });
    }
};
/// The spending totals a terminal's shell passes on, so `send` can tell.
pub const limit_option = "@sairen_spending";
const base = [_][]const u8{ "tmux", "-L", "sairen", "-f", "/dev/null" };

/// A shell in here is a new root: it mustn't inherit a script's place in
/// the agent tree, nor think it's nested in the user's tmux.
pub fn cleanEnv(arena: Allocator, env: *const std.process.Environ.Map) !*std.process.Environ.Map {
    const copy = try arena.create(std.process.Environ.Map);
    copy.* = try env.clone(arena);
    for ([_][]const u8{ "SAIREN_AGENT_DEPTH", "SAIREN_AGENT_ID", "SAIREN_TRACE_RUN", "SAIREN_TRACE_PARENT", "SAIREN_STREAM_OPTIONS_REJECTED", spending, "TMUX", "TMUX_PANE" }) |name|
        _ = copy.swapRemove(name);
    return copy;
}

fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 32 or name[0] == '-') return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return false;
    return true;
}

pub fn runCli(arena: Allocator, io: Io, env: *const std.process.Environ.Map, args: []const []const u8) error{OutOfMemory}!tools.Result {
    // The tmux server outlives the script and must not hold its pipe.
    _ = linux.fcntl(3, linux.F.SETFD, linux.FD_CLOEXEC);
    const t: Tmux = .{ .arena = arena, .io = io, .env = try cleanEnv(arena, env) };
    return command(t, env, args) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.FileNotFound => tools.failure(arena, "m.term needs tmux, which isn't installed", .{}),
        else => tools.failure(arena, "m.term: {t}", .{err}),
    };
}

fn command(t: Tmux, script_env: *const std.process.Environ.Map, args: []const []const u8) !tools.Result {
    const a = t.arena;
    if (args.len == 0) return tools.failure(a, "usage: {s}", .{usage});
    const verb = std.meta.stringToEnum(enum { job, watch, start, send, key, read, wait, list, stop }, args[0]) orelse
        return tools.failure(a, "usage: {s}", .{usage});
    if (verb == .list) {
        const r = try t.run(&.{ "list-sessions", "-F", session_format });
        return .{ .ok = true, .text = if (r.term.success() and r.stdout.len > 0) r.stdout else "no terminals; start one with m.term start NAME" };
    }
    if (args.len < 2 or !validName(args[1])) return tools.failure(a, "a terminal name is 1 to 32 letters, digits, - or _", .{});
    const name = args[1];
    const rest = args[2..];
    // `=` asks for this exact session; the colon makes it a pane target.
    const pane = try std.fmt.allocPrint(a, "={s}:", .{name});
    if (verb == .job) return job.start(t, script_env, name, pane, rest, null);
    if (verb == .watch) {
        const seconds = if (rest.len == 2) std.fmt.parseInt(u16, rest[0], 10) catch 0 else 0;
        if (seconds == 0 or std.mem.trim(u8, rest[1], " \t\r\n").len == 0)
            return tools.failure(a, "usage: m.term watch NAME SECONDS 'CHECK' (1-65535 seconds)", .{});
        return job.start(t, script_env, name, pane, rest[1..], try std.fmt.allocPrint(a, "{d}", .{seconds}));
    }
    const found = if (verb != .start) try t.run(&.{ "has-session", "-t", pane, ";", "show-options", "-qv", "-t", pane, limit_option }) else null;
    if (found) |r| if (!r.term.success())
        return tools.failure(a, "no terminal \"{s}\"; see m.term list, or start it", .{name});
    switch (verb) {
        .list, .job, .watch => unreachable,
        .start => {
            // What it starts still counts toward this run's limit.
            const ids = script_env.get(spending) orelse "";
            const r = try t.run(try std.mem.concat(a, []const u8, &.{
                &.{ "new-session", "-d", "-s", name, "-x", "120", "-y", "40" },
                if (ids.len == 0) &.{} else &.{ "-e", try std.fmt.allocPrint(a, "{s}={s}", .{ spending, ids }), ";", "set-option", "-t", pane, limit_option, ids },
            }));
            if (!r.term.success()) return failed(a, r);
            if (rest.len > 0) try typeLine(t, pane, try std.mem.join(a, " ", rest));
            return done(a, "started {s}; the user can watch or type in it with: cin terminal {s}", .{ name, name });
        },
        .send => {
            if (rest.len != 1) return tools.failure(a, "usage: m.term send NAME TEXT", .{});
            try passLimit(t, pane, std.mem.trim(u8, found.?.stdout, "\n"), script_env.get(spending) orelse "");
            try typeLine(t, pane, rest[0]);
            return .{ .ok = true, .text = "" };
        },
        .key => {
            if (rest.len == 0) return tools.failure(a, "usage: m.term key NAME KEY..., such as Enter, C-c, Up or Escape", .{});
            const r = try t.run(try std.mem.concat(a, []const u8, &.{ &.{ "send-keys", "-t", pane, "--" }, rest }));
            return if (r.term.success()) .{ .ok = true, .text = "" } else failed(a, r);
        },
        .read => {
            const back = if (rest.len > 0) std.fmt.parseInt(u16, rest[0], 10) catch
                return tools.failure(a, "LINES must be a number", .{}) else 0;
            return .{ .ok = true, .text = try screen(t, pane, back) };
        },
        .wait => return wait(t, pane, name, rest),
        .stop => {
            const r = try t.run(&.{ "kill-session", "-t", pane });
            return if (r.term.success()) done(a, "stopped {s}", .{name}) else failed(a, r);
        },
    }
}

pub fn done(a: Allocator, comptime fmt: []const u8, args: anytype) !tools.Result {
    return .{ .ok = true, .text = try std.fmt.allocPrint(a, fmt, args) };
}

pub fn failed(a: Allocator, r: std.process.RunResult) !tools.Result {
    return tools.failure(a, "tmux: {s}", .{std.mem.trim(u8, r.stderr, " \r\n")});
}

/// A terminal can be older than the limit, or left over from an earlier one.
/// Only its shell can take the new totals, so a program running there is
/// left alone.
fn passLimit(t: Tmux, pane: []const u8, has: []const u8, ids: []const u8) !void {
    if (std.mem.eql(u8, has, ids)) return;
    const r = try t.run(&.{ "display-message", "-p", "-t", pane, "#{pane_pid}" });
    if (!try shellHasTerminal(t, r.stdout)) return;
    // The leading space keeps it out of most shells' history.
    try typeLine(t, pane, try std.fmt.allocPrint(t.arena, " export {s}={s}", .{ spending, ids }));
    _ = try t.run(&.{ "set-option", "-t", pane, limit_option, ids });
}

fn typeLine(t: Tmux, pane: []const u8, text: []const u8) !void {
    // Literal, so "Enter" as text stays text.
    if (text.len > 0 and !(try t.run(&.{ "send-keys", "-t", pane, "-l", "--", text })).term.success()) return error.SendFailed;
    if (!(try t.run(&.{ "send-keys", "-t", pane, "Enter" })).term.success()) return error.SendFailed;
}

/// The visible screen, plus `back` lines of scrollback.
fn screen(t: Tmux, pane: []const u8, back: u16) ![]const u8 {
    const from = try std.fmt.allocPrint(t.arena, "-{d}", .{back});
    const r = try t.run(&.{ "capture-pane", "-p", "-J", "-t", pane, "-S", if (back == 0) "0" else from });
    if (!r.term.success()) return error.TerminalClosed;
    return std.mem.trimEnd(u8, r.stdout, " \n");
}

/// Without TEXT, waits for the shell to have the terminal back.
fn wait(t: Tmux, pane: []const u8, name: []const u8, rest: []const []const u8) !tools.Result {
    const a = t.arena;
    if (rest.len > 2) return tools.failure(a, "usage: m.term wait NAME [TEXT [SECONDS]]", .{});
    const seconds = if (rest.len == 2) std.fmt.parseInt(u16, rest[1], 10) catch
        return tools.failure(a, "SECONDS must be a number", .{}) else default_wait_s;
    const text = if (rest.len > 0) rest[0] else "";
    const tries = @as(usize, seconds) * (std.time.ms_per_s / wait_poll_ms) + 1;
    var idle: usize = 0;
    for (0..tries) |_| {
        if (text.len > 0) {
            const shown = try screen(t, pane, 0);
            if (std.mem.find(u8, shown, text) != null) return .{ .ok = true, .text = shown };
        } else {
            const r = try t.run(&.{ "display-message", "-p", "-t", pane, "#{pane_pid} #{@sairen_job}" });
            // A job shares its runner's process group, so ask the runner.
            const running = std.mem.endsWith(u8, std.mem.trimEnd(u8, r.stdout, "\n"), " " ++ job.running);
            idle = if (!running and try shellHasTerminal(t, r.stdout)) idle + 1 else 0;
            // Three in a row: a command just sent may not have started.
            if (idle == 3) return .{ .ok = true, .text = try screen(t, pane, 0) };
        }
        try t.io.sleep(.fromMilliseconds(wait_poll_ms), .awake);
    }
    return tools.failure(a, "{s} was still {s} after {d}s. Its screen:\n{s}", .{ name, if (text.len > 0) "without that text" else "busy", seconds, try screen(t, pane, 0) });
}

/// The shell's process group is the terminal's foreground group.
pub fn shellHasTerminal(t: Tmux, described: []const u8) !bool {
    var it = std.mem.tokenizeAny(u8, described, " \n");
    const pid = it.next() orelse return error.TerminalClosed;
    if (platform.is_macos) return platform.foreground(std.fmt.parseInt(i32, pid, 10) catch return false) orelse error.TerminalClosed;
    const path = try std.fmt.allocPrint(t.arena, "/proc/{s}/stat", .{pid});
    const file = Io.Dir.cwd().openFile(t.io, path, .{}) catch return error.TerminalClosed;
    defer file.close(t.io);
    // Streamed, because /proc reports every file as empty.
    var buf: [1024]u8 = undefined;
    var reader = file.readerStreaming(t.io, &buf);
    const stat = reader.interface.allocRemaining(t.arena, .limited(tools.max_proc_stat)) catch return error.TerminalClosed;
    // The command name can hold spaces and parens; fields resume after it.
    const at = std.mem.findScalarLast(u8, stat, ')') orelse return false;
    var fields = std.mem.tokenizeScalar(u8, stat[at + 1 ..], ' ');
    _ = fields.next(); // state
    _ = fields.next(); // ppid
    const pgrp = fields.next() orelse return false;
    _ = fields.next(); // session
    _ = fields.next(); // tty
    return std.mem.eql(u8, pgrp, fields.next() orelse return false);
}

/// `cin terminal [NAME]`: the user's end. Only returns on failure.
pub fn attach(arena: Allocator, io: Io, env: *const std.process.Environ.Map, name: []const u8) !u8 {
    if (!validName(name)) return error.InvalidName;
    const t: Tmux = .{ .arena = arena, .io = io, .env = try cleanEnv(arena, env) };
    const hint = try std.fmt.allocPrint(arena, " cinnamon can see and type here | {s} | Ctrl-B D leaves ", .{name});
    const target = try std.fmt.allocPrint(arena, "={s}:", .{name});
    if (!(try t.run(&.{ "has-session", "-t", target })).term.success()) {
        const r = try t.run(&.{ "new-session", "-d", "-s", name });
        if (!r.term.success()) return error.TmuxFailed;
    }
    _ = try t.run(&.{ "set-option", "-t", target, "status-left-length", "100" });
    _ = try t.run(&.{ "set-option", "-t", target, "status-left", hint });
    const argv = try std.mem.concat(arena, []const u8, &.{ &base, &.{ "attach-session", "-t", target } });
    return std.process.replace(io, .{ .argv = argv, .environ_map = t.env });
}

pub fn available(io: Io, env: *const std.process.Environ.Map) bool {
    var dirs = std.mem.tokenizeScalar(u8, env.get("PATH") orelse "", ':');
    while (dirs.next()) |dir| {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrint(&buf, "{s}/tmux", .{dir}) catch continue;
        Io.Dir.cwd().access(io, path, .{ .execute = true }) catch continue;
        return true;
    }
    return false;
}

test "terminal names can't become tmux targets or flags" {
    for ([_][]const u8{ "", "-x", "a:b", "a.b", "a b", "=a" }) |bad| try std.testing.expect(!validName(bad));
    try std.testing.expect(validName("dev-server_1"));
}
