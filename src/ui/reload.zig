//! `/reload`: replace the running process with the binary now on disk and
//! carry the conversation across. Same pid and terminal, new code.

const std = @import("std");
const platform = @import("platform");
const linux = platform.linux;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const auth = @import("../provider/auth.zig");
const sandbox = @import("../tools/sandbox.zig");

/// What a binary prints when it can take over a session. Bump the number
/// whenever `State` or the serialized history changes meaning, so an older
/// or newer build is refused while the conversation is still safe.
pub const handshake = "sairen-reload 8\n";
/// Shared with saved sessions, which use the same format.
pub const max_state_bytes = 1 << 30;
const max_check_output = 4096;
const check_wait_s = 5;

/// Tells the next process which build it replaced. It's in the environment
/// because `State` must stay readable by older builds.
pub const from_build = "SAIREN_RELOADED_FROM";

/// Travels in an anonymous file: conversations are private and can be far
/// larger than argv allows. Credentials aren't here; the new process
/// resolves them itself.
pub const State = struct {
    /// The exact provider and model the history belongs to, which saved
    /// settings may have moved on from. Null when nothing was connected.
    pinned: ?auth.Auth.Choice = null,
    history: []const u8 = "",
    next_id: usize = 0,
    recent_edits: @import("../core/evidence.zig").Recent = .{},
    evidence_goal: ?@import("../agent/goal.zig").Saved = null,
    /// Prompts for Up, oldest first.
    inputs: []const []const u8 = &.{},
    unsent: ?[]const u8 = null,
    /// Keys hidden from the conversation, which only a reload may carry:
    /// this file never touches a disk, and saved sessions leave them out.
    secrets: []const @import("secrets.zig").Secret = &.{},
    /// Values `m.secret` fetched, so they stay hidden.
    located: []const @import("secrets.zig").Located = &.{},
    /// Raw terminal bytes typed after `/reload`.
    typed: []const u8 = "",
    /// The saved conversation this one is, once it has been saved.
    session: []const u8 = "",
};

pub fn pin(config: *const auth.Config) auth.Auth.Choice {
    return .{
        .provider = if (std.mem.eql(u8, config.id, "custom")) null else config.id,
        .model = config.chosenModel(),
        .base_url = config.base_url,
        .protocol = config.protocol,
        .mode = config.mode,
        .thinking = config.thinking,
        .thinking_levels = config.thinking_levels,
    };
}

/// Where this binary was installed. Linux marks the path once a rebuild
/// has replaced the file, and the replacement is what a reload wants.
pub fn installedPath(arena: Allocator, io: Io) ![]const u8 {
    const path = try std.process.executablePathAlloc(io, arena);
    const mark = " (deleted)";
    return if (std.mem.endsWith(u8, path, mark)) path[0 .. path.len - mark.len] else path;
}

/// Null when the binary at `exe` can take over, otherwise why it can't.
pub fn refusal(arena: Allocator, io: Io, exe: []const u8) !?[]const u8 {
    // The new process starts outside the sandbox.
    if (sandbox.writable(exe)) return try std.fmt.allocPrint(arena, "{s} is where sandboxed commands can write, so it can't take over; exit and start it yourself", .{exe});
    const result = std.process.run(arena, io, .{
        .argv = &.{ exe, "--sairen-reload", "check" },
        .stdout_limit = .limited(max_check_output),
        .stderr_limit = .limited(max_check_output),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(check_wait_s), .clock = .awake } },
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return try std.fmt.allocPrint(arena, "{s} doesn't start ({t})", .{ exe, err }),
    };
    if (result.term.success() and std.mem.eql(u8, result.stdout, handshake)) return null;
    const why = std.mem.trim(u8, result.stderr, " \r\n");
    return try std.fmt.allocPrint(arena, "{s} can't take over this session{s}{s}", .{ exe, if (why.len > 0) ": " else "", why });
}

/// The descriptor deliberately survives exec.
pub fn store(arena: Allocator, io: Io, state: State) !i32 {
    return platform.stash(arena, io, try std.json.Stringify.valueAlloc(arena, state, .{}));
}

pub fn load(arena: Allocator, io: Io, fd: i32) !State {
    const text = try platform.unstash(arena, io, fd, max_state_bytes);
    // Tools and subagents mustn't inherit the conversation.
    _ = linux.close(fd);
    return std.json.parseFromSliceLeaky(State, arena, text, .{});
}

/// Only returns if exec failed.
pub fn exec(arena: Allocator, io: Io, exe: []const u8, fd: i32, launch: auth.Auth.Choice, env: *const std.process.Environ.Map) !void {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ exe, "--sairen-reload", try std.fmt.allocPrint(arena, "{d}", .{fd}) });
    if (launch.provider) |v| try argv.appendSlice(arena, &.{ "--provider", v });
    if (launch.model) |v| try argv.appendSlice(arena, &.{ "--model", v });
    if (launch.base_url) |v| try argv.appendSlice(arena, &.{ "--base-url", v });
    if (launch.protocol) |v| try argv.appendSlice(arena, &.{ "--protocol", @tagName(v) });
    if (launch.mode) |v| try argv.appendSlice(arena, &.{ "--mode", v.name() });
    if (launch.thinking) |v| try argv.appendSlice(arena, &.{ "--thinking", @tagName(v) });
    const limits = @import("../core/spending.zig").launch;
    if (limits.tokens) |n| try argv.appendSlice(arena, &.{ "--limit-tokens", if (n == std.math.maxInt(u64)) "none" else try std.fmt.allocPrint(arena, "{d}", .{n}) });
    if (limits.cost) |n| try argv.appendSlice(arena, &.{ "--limit-cost", if (n == std.math.maxInt(u64)) "none" else try std.fmt.allocPrint(arena, "{d}.{d:0>9}", .{ n / 1_000_000_000, n % 1_000_000_000 }) });
    try argv.appendSlice(arena, try sandbox.flags(arena));
    // The next process takes every repository it finds as an old one.
    sandbox.report(io);
    @import("../tools/memguard.zig").finishSession(io);
    return std.process.replace(io, .{ .argv = argv.items, .environ_map = env });
}

test "reload state survives the trip, whatever bytes it holds" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var recent: @import("../core/evidence.zig").Recent = .{};
    recent.remember(&.{"evicted"}, 1);
    for (2..10) |turn| recent.remember(&.{"kept"}, turn);
    const fd = try store(arena, testing.io, .{
        .recent_edits = recent,
        .pinned = .{ .model = "m", .base_url = "http://x", .protocol = .anthropic, .mode = .{ .named = "fast" } },
        .history = ",{\"role\":\"user\"}",
        .next_id = 7,
        .inputs = &.{ "one\ntwo", "bad \xff byte" },
        .typed = "\x1b[A\r",
    });
    const state = try load(arena, testing.io, fd);
    try testing.expectEqualStrings(try recent.mail(arena, "ping"), try state.recent_edits.mail(arena, "ping"));
    try testing.expectEqual(auth.Protocol.anthropic, state.pinned.?.protocol.?);
    try testing.expectEqualStrings("fast", state.pinned.?.mode.?.name());
    try testing.expectEqualStrings(",{\"role\":\"user\"}", state.history);
    try testing.expectEqual(@as(usize, 7), state.next_id);
    try testing.expectEqualStrings("bad \xff byte", state.inputs[1]);
    try testing.expectEqual(@as(?[]const u8, null), state.unsent);
    try testing.expectEqualStrings("\x1b[A\r", state.typed);
}
