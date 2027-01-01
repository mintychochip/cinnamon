//! Run read-only pipelines inside one killable child. Keep the original Bash
//! invocation intact: no bytes leave this worker until every stage accepts.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Env = std.process.Environ.Map;
const eql = std.mem.eql;

const find = @import("find.zig");
const grep = @import("grep/root.zig");
const lines = @import("lines.zig");
const literal = @import("literal.zig");
const ls = @import("ls.zig");
const text = @import("text.zig");

const fallback = 125;
const limit = 128 * 1024;
const workspace_limit = 64 * 1024 * 1024;
const workspace_retain_limit = 4 * 1024 * 1024;

/// Backing allocator that bounds live bytes inside Tier 0 pipeline stages so a
/// huge `sort`/`ls` falls back cleanly instead of spiking host RAM.
const ByteCapAllocator = struct {
    backing: Allocator,
    used: usize = 0,
    max: usize,

    fn allocator(self: *ByteCapAllocator) Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *ByteCapAllocator = @ptrCast(@alignCast(ctx));
        if (len > self.max -| self.used) return null;
        const ptr = self.backing.rawAlloc(len, alignment, ret_addr) orelse return null;
        self.used += len;
        return ptr;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *ByteCapAllocator = @ptrCast(@alignCast(ctx));
        if (new_len > memory.len and new_len - memory.len > self.max -| self.used) return false;
        if (!self.backing.rawResize(memory, alignment, new_len, ret_addr)) return false;
        if (new_len >= memory.len) {
            self.used += new_len - memory.len;
        } else {
            self.used -= memory.len - new_len;
        }
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *ByteCapAllocator = @ptrCast(@alignCast(ctx));
        if (new_len > memory.len and new_len - memory.len > self.max -| self.used) return null;
        const ptr = self.backing.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        if (new_len >= memory.len) {
            self.used += new_len - memory.len;
        } else {
            self.used -= memory.len - new_len;
        }
        return ptr;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *ByteCapAllocator = @ptrCast(@alignCast(ctx));
        self.backing.rawFree(memory, alignment, ret_addr);
        self.used -|= memory.len;
    }
};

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
        if (eql(u8, source[0], "find") and !find.accepts(source[1..])) return false;
    }
    return count != 0;
}

fn evaluate(arena: Allocator, io: Io, env: *const Env, script: []const u8, result: *Io.Writer) u8 {
    if (!candidate(script)) return fallback;
    // A sort may build a line index much larger than the input itself.
    // Bound live backing memory so oversized stages fall back cleanly.
    var cap: ByteCapAllocator = .{ .backing = std.heap.page_allocator, .max = workspace_limit };
    var workspace = std.heap.ArenaAllocator.init(cap.allocator());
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
            defer _ = workspace.reset(if (cap.used > workspace_retain_limit) .free_all else .retain_capacity);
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
            else if (eql(u8, name, "find"))
                find.stage(io, env, args, out)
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
        return std.process.replace(io, .{ .argv = &.{ "bash", "-c", args[1] } });
    }
    try stdout.writeAll(pending.buffered());
    try stdout.flush();
    return status;
}

test "ByteCapAllocator refuses allocations past its budget" {
    var cap: ByteCapAllocator = .{ .backing = std.testing.allocator, .max = 1024 };
    const a = cap.allocator();
    const first = try a.alloc(u8, 600);
    defer a.free(first);
    try std.testing.expectError(error.OutOfMemory, a.alloc(u8, 500));
    const second = try a.alloc(u8, 400);
    a.free(second);
    try std.testing.expectEqual(@as(usize, 600), cap.used);
}

test "pipeline eligibility is all-or-nothing" {
    try std.testing.expect(candidate("ls | head -10\ngrep -n 'a b' file | wc -l\n"));
    try std.testing.expect(!candidate("ls\ncd src\nls"));
    try std.testing.expect(!candidate("ls\nls\nls\nls\nls\nls\nls\nls\nls"));
    try std.testing.expect(!candidate("ls | head > out"));
    try std.testing.expect(candidate("find src -name '*.zig' | head -3"));
    try std.testing.expect(!candidate("find . -delete"));
    try std.testing.expect(!candidate("ls | find"));
    try std.testing.expect(candidate("grep -rn needle src | head"));
    try std.testing.expect(!candidate("grep -rc needle src"));
    try std.testing.expect(!candidate("ls /dev/fd | wc -l"));
    try std.testing.expect(!candidate("ls /proc/self/fd"));
}
