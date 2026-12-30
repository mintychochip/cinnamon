//! One writer per agent process, so parallel children cannot interleave records.
const std = @import("std");
const Io = std.Io;
const json = @import("json.zig");
const usage = @import("usage.zig");
const provider = @import("../provider/provider.zig");
const modes = @import("../provider/modes.zig");
const Result = @import("../tools/tools.zig").Result;
const Trace = @This();

env: *const std.process.Environ.Map,
agent_id: [32]u8,
root: ?[]const u8,
parent: ?[]const u8,
sequence: u64 = 1,
file: ?Io.File = null,
failed: bool = false,
usage_file: ?Io.File = null,
usage_failed: bool = false,
request_sequence: u64 = 1,
request_file: ?Io.File = null,
request_failed: bool = false,

pub const Started = struct { awake: Io.Timestamp, wall_ms: i64 };

pub fn init(io: Io, env: *const std.process.Environ.Map, subagent: bool) ?Trace {
    // On by default while the v1 format settles; only an explicit 0 opts out.
    if (std.mem.eql(u8, env.get("MCODE_TRACE") orelse "", "0")) return null;
    var id: [16]u8 = undefined;
    io.random(&id);
    return .{
        .env = env,
        .agent_id = std.fmt.bytesToHex(id, .lower),
        .root = if (subagent) env.get("MCODE_TRACE_RUN") else null,
        .parent = if (subagent) env.get("MCODE_TRACE_PARENT") else null,
    };
}

pub fn deinit(t: *Trace, io: Io) void {
    if (t.file) |file| file.close(io);
    if (t.usage_file) |file| file.close(io);
    if (t.request_file) |file| file.close(io);
}

pub fn runId(t: *const Trace) []const u8 {
    return t.root orelse &t.agent_id;
}

pub fn begin(io: Io) Started {
    return .{ .awake = Io.Clock.awake.now(io), .wall_ms = Io.Clock.real.now(io).toMilliseconds() };
}

/// The ID the next record will carry, so a script can name its own call as
/// the parent of any subagents it starts.
pub fn spanId(t: *const Trace, arena: std.mem.Allocator) !?[]const u8 {
    if (t.failed) return null;
    return try std.fmt.allocPrint(arena, "{s}:{d}", .{ t.agent_id, t.sequence });
}

pub fn statePath(arena: std.mem.Allocator, env: *const std.process.Environ.Map, comptime subdir: []const u8) ![]const u8 {
    const state = env.get("XDG_STATE_HOME") orelse "";
    const home = env.get("HOME") orelse "";
    if (std.fs.path.isAbsolute(state)) return std.mem.concat(arena, u8, &.{ state, "/mcode/" ++ subdir });
    if (std.fs.path.isAbsolute(home)) return std.mem.concat(arena, u8, &.{ home, "/.local/state/mcode/" ++ subdir });
    return error.NoStateDirectory;
}

fn open(t: *const Trace, arena: std.mem.Allocator, io: Io, comptime subdir: []const u8) !Io.File {
    const path = try statePath(arena, t.env, subdir);
    const dir = try Io.Dir.cwd().createDirPathOpen(io, path, .{
        .permissions = @fromBackingInt(@as(std.posix.mode_t, 0o700)),
        .open_options = .{ .follow_symlinks = false },
    });
    defer dir.close(io);
    const name: []const u8 = t.agent_id ++ ".jsonl";
    return dir.createFile(io, name, .{
        .exclusive = true,
        .permissions = @fromBackingInt(@as(std.posix.mode_t, 0o600)),
    });
}

/// A reply may have zero or many tool calls. Keep its counts out of the
/// tool log so reporting never needs to read arguments or tool output.
pub fn recordUsage(t: *Trace, arena: std.mem.Allocator, io: Io, config: *const provider.Config, tokens: usage.Tokens, tier: ?[]const u8) !void {
    if (t.usage_failed) return;
    errdefer t.usage_failed = true;
    if (t.usage_file == null) t.usage_file = try t.open(arena, io, "usage");
    var buf: [1024]u8 = undefined;
    var stream = t.usage_file.?.writerStreaming(io, &buf);
    const w = &stream.interface;
    try w.print("{{\"version\":1,\"timestamp_ms\":{d}", .{Io.Clock.real.now(io).toMilliseconds()});
    try json.field(w, "provider", config.id);
    try json.field(w, "model", config.model);
    if (config.mode != .none) try json.field(w, "mode", @tagName(config.mode));
    if (config.thinking != .auto) try json.field(w, "thinking", @tagName(config.thinking));
    // Only a tier other than the one asked for: that's what gets billed.
    if (config.mode_expect) |wanted| if (tier) |served| if (!modes.matches(wanted, served))
        try json.field(w, "served", served);
    try w.writeAll(",\"tokens\":");
    try std.json.Stringify.value(tokens, .{ .emit_null_optional_fields = false }, w);
    try w.writeAll("}\n");
    try w.flush();
}

/// Request timing gets its own file: usage readers count every usage line,
/// while this log also contains refused and interrupted HTTP attempts.
pub fn recordRequest(t: *Trace, arena: std.mem.Allocator, io: Io, config: *const provider.Config, depth: u8, request: usize, attempt: usize, timing: provider.RequestTiming) !void {
    if (t.request_failed) return;
    errdefer t.request_failed = true;
    if (t.request_file == null) t.request_file = try t.open(arena, io, "requests");
    var buf: [1024]u8 = undefined;
    var stream = t.request_file.?.writerStreaming(io, &buf);
    const w = &stream.interface;
    try w.print("{{\"version\":1,\"started_ms\":{d},\"elapsed_ms\":{d},\"depth\":{d},\"id\":\"{s}:r{d}\"", .{ timing.started_ms, timing.elapsed_ms, depth, t.agent_id, t.request_sequence });
    try json.field(w, "run_id", t.runId());
    if (t.parent) |id| try json.field(w, "parent_id", id);
    try json.field(w, "provider", config.id);
    try json.field(w, "model", config.model);
    if (config.mode != .none) try json.field(w, "mode", @tagName(config.mode));
    if (config.thinking != .auto) try json.field(w, "thinking", @tagName(config.thinking));
    try w.print(",\"request\":{d},\"attempt\":{d}", .{ request, attempt });
    inline for (.{
        .{ "head_ms", timing.head_ms },
        .{ "first_event_ms", timing.first_event_ms },
        .{ "first_content_ms", timing.first_content_ms },
        .{ "finished_ms", timing.finished_ms },
    }) |field| if (field[1]) |value| try w.print(",\"{s}\":{d}", .{ field[0], value });
    if (timing.status) |status| try w.print(",\"status\":{d}", .{status});
    if (timing.retry_delay_ms) |delay| try w.print(",\"retry_delay_ms\":{d}", .{delay});
    try w.print(",\"ok\":{},\"connection_reused\":{},\"stale_connection_retry\":{},\"request_bytes\":{d},\"tokens\":", .{
        timing.ok, timing.connection_reused, timing.stale_connection_retry, timing.request_bytes,
    });
    try std.json.Stringify.value(timing.tokens, .{ .emit_null_optional_fields = false }, w);
    try w.writeAll("}\n");
    try w.flush();
    t.request_sequence += 1;
}

pub fn record(t: *Trace, arena: std.mem.Allocator, io: Io, started: Started, config: *const provider.Config, depth: u8, call: *const provider.Call, result: Result) !void {
    if (t.failed) return;
    t.write(arena, io, started, config, depth, call, result) catch |err| {
        // A partial line is possible after a write failure; don't compound it.
        t.failed = true;
        return err;
    };
}

fn write(t: *Trace, arena: std.mem.Allocator, io: Io, started: Started, config: *const provider.Config, depth: u8, call: *const provider.Call, result: Result) !void {
    const elapsed = started.awake.durationTo(Io.Clock.awake.now(io)).toMilliseconds();
    if (t.file == null) t.file = try t.open(arena, io, "traces");
    var buf: [4096]u8 = undefined;
    var stream = t.file.?.writerStreaming(io, &buf);
    const w = &stream.interface;
    try w.print("{{\"version\":1,\"started_ms\":{d},\"elapsed_ms\":{d},\"depth\":{d},\"id\":\"{s}:{d}\"", .{ started.wall_ms, elapsed, depth, t.agent_id, t.sequence });
    try json.field(w, "run_id", t.runId());
    if (t.parent) |id| try json.field(w, "parent_id", id);
    try json.field(w, "provider", config.id);
    try json.field(w, "model", config.model);
    if (config.mode != .none) try json.field(w, "mode", @tagName(config.mode));
    if (config.thinking != .auto) try json.field(w, "thinking", @tagName(config.thinking));
    try json.field(w, "call_id", call.id.items);
    try json.field(w, "name", call.name.items);
    // Preserve malformed arguments too: these calls have useful error results.
    try json.field(w, "arguments", call.arguments.items);
    try w.print(",\"ok\":{}", .{result.ok});
    try json.field(w, "output", result.text);
    try w.writeAll("}\n");
    try w.flush();
    t.sequence += 1;
}
