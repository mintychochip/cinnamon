//! Run read-only pipelines inside one killable child. Keep the original Bash
//! invocation intact: no bytes leave this worker until every stage accepts.
const std = @import("std");
const sys = @import("sys");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Env = std.process.Environ.Map;
const literal = @import("literal.zig");
const text = @import("text.zig");
const lines = @import("lines.zig");
const grep = @import("grep/root.zig");
const ls = @import("ls.zig");
const eql = std.mem.eql;
const fallback = 125;
const limit = 128 * 1024;

/// Check syntax in the parent so arbitrary shell scripts pay no extra exec.
/// Resolve PATH and open files only inside the supervised child.
pub fn candidate(script: []const u8) bool {
    if (script.len > 8192) return false;
    // Process-relative paths can see different file descriptors (notably
    // Bash's fd 3 progress channel) or change when a fallback exec occurs.
    if (std.mem.find(u8, script, "/dev/") != null or std.mem.find(u8, script, "/proc/") != null) return false;
    var it = std.mem.tokenizeScalar(u8, script, '\n');
    var count: usize = 0;
    while (it.next()) |line| {
        count += 1;
        if (count > 8) return false;
        const plan = literal.parse(line) orelse return false;
        // Keep common nonliteral searches and detailed listings on the
        // original Bash path instead of starting a worker only to decline.
        const source = plan.argv(0);
        if (eql(u8, source[0], "grep") and !grep.accepts(source[1..])) return false;
        if (eql(u8, source[0], "ls") and !ls.accepts(source[1..])) return false;
    }
    return count != 0;
}

fn evaluate(arena: Allocator, io: Io, env: *const Env, script: []const u8, result: *Io.Writer) u8 {
    if (!candidate(script)) return fallback;
    // A sort may build a line index much larger than the input itself.
    // Nothing allocated by a stage survives beyond its output buffer.
    var workspace = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer workspace.deinit();
    var scratch: [2]?[]u8 = .{ null, null };
    var it = std.mem.tokenizeScalar(u8, script, '\n');
    while (it.next()) |line| {
        const plan = literal.parse(line) orelse return fallback;
        if (!literal.eligible(io, env, &plan)) return fallback;
        if (plan.len() == 2) {
            if (text.countPipeline(io, plan.argv(0), plan.argv(1), result)) |status| {
                if (status != 0) return status;
                continue;
            }
        }
        var input: ?[]const u8 = null;
        var status: u8 = 0;
        for (0..plan.len()) |i| {
            defer _ = workspace.reset(.retain_capacity);
            const argv = plan.argv(i);
            const name = argv[0];
            const args = argv[1..];
            // Ping-pong intermediate bytes. The last stage writes directly
            // into the pending result, not the process's stdout.
            var buffer: Io.Writer = undefined;
            const out = if (i + 1 == plan.len()) result else blk: {
                const slot = &scratch[i % 2];
                if (slot.* == null) slot.* = arena.alloc(u8, limit) catch return fallback;
                buffer = .fixed(slot.*.?);
                break :blk &buffer;
            };
            const rc = if (eql(u8, name, "grep"))
                grep.stage(io, env, args, out, if (plan.len() > 1) text.headLines(plan.argv(1)) else null)
            else if (eql(u8, name, "ls"))
                ls.stage(workspace.allocator(), io, env, args, out)
            else if (eql(u8, name, "sort") or eql(u8, name, "uniq") or eql(u8, name, "cut"))
                lines.stage(workspace.allocator(), io, env, name, args, input, out)
            else
                text.stage(workspace.allocator(), io, env, name, args, input, out);
            if (rc == fallback) return fallback;
            if (rc != 0) status = rc; // pipefail: still run filters on empty input.
            input = out.buffered();
        }
        if (status != 0) return status; // Same fail-fast boundary as Bash's ERR trap.
    }
    return 0;
}

pub fn worker(arena: Allocator, io: Io, env: *const Env, stdout: *Io.Writer, args: []const []const u8) !u8 {
    if (args.len != 1 and args.len != 2) return fallback;
    var pending = Io.Writer.fixed(try arena.alloc(u8, limit));
    const status = evaluate(arena, io, env, args[0], &pending);
    if (status == fallback) {
        if (args.len == 1) return fallback;
        // exec, not spawn: the same pidfd, deadline, process group and pipes
        // remain under the parent's supervision during fallback.
        return std.process.replace(io, .{ .argv = &.{ sys.bashPath(io), "-c", args[1] } });
    }
    try stdout.writeAll(pending.buffered());
    try stdout.flush();
    return status;
}

test "pipeline eligibility is all-or-nothing" {
    try std.testing.expect(candidate("ls | head -10\ngrep -n 'a b' file | wc -l\n"));
    try std.testing.expect(!candidate("ls\ncd src\nls"));
    try std.testing.expect(!candidate("ls\nls\nls\nls\nls\nls\nls\nls\nls"));
    try std.testing.expect(!candidate("ls | head > out"));
    try std.testing.expect(!candidate("ls -la"));
    try std.testing.expect(!candidate("grep -r needle src"));
    try std.testing.expect(!candidate("ls /dev/fd | wc -l"));
    try std.testing.expect(!candidate("ls /proc/self/fd"));
}
