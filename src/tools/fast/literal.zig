//! A deliberately small subset of Bash. All words borrow the original script;
//! offsets rather than slices into Plan keep the returned value movable.
const std = @import("std");
const mem = std.mem;
const Env = std.process.Environ.Map;
const Word = []const u8;

pub const Plan = struct {
    words: [64]Word = undefined,
    ends: [4]usize = undefined,
    count: usize = 0,

    pub fn len(self: *const Plan) usize {
        return self.count;
    }

    pub fn argv(self: *const Plan, i: usize) []const Word {
        std.debug.assert(i < self.count);
        return self.words[if (i == 0) 0 else self.ends[i - 1]..self.ends[i]];
    }
};

fn oneOf(word: Word, names: []const Word) bool {
    for (names) |name| if (mem.eql(u8, word, name)) return true;
    return false;
}

fn takeWord(rest: *Word) ?Word {
    const s = rest.*;
    const quote = s[0];
    if (quote == '\'' or quote == '"') {
        const end = mem.findScalarPos(u8, s, 1, quote) orelse return null;
        const word = s[1..end];
        if (quote == '"' and mem.findAny(u8, word, "\\$`!") != null) return null;
        rest.* = s[end + 1 ..];
        return word;
    }
    const n = mem.findNone(u8, s, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.,:/+@%-") orelse s.len;
    if (n == 0) return null;
    rest.* = s[n..];
    return s[0..n];
}

pub fn parse(script: []const u8) ?Plan {
    var rest = mem.trimEnd(u8, script, " \t\n");
    if (mem.findAny(u8, rest, "\x00\r\n") != null) return null;
    var plan: Plan = .{};
    var n: usize = 0;
    while (plan.count < plan.ends.len) {
        const start = n;
        while (true) {
            rest = mem.trimStart(u8, rest, " \t");
            if (rest.len == 0 or rest[0] == '|') break;
            if (n == plan.words.len) return null;
            plan.words[n] = takeWord(&rest) orelse return null;
            n += 1;
            // No concatenation, even of adjacent quoted words.
            if (rest.len != 0 and mem.findScalar(u8, " \t|", rest[0]) == null) return null;
        }
        if (start == n) return null;
        const name = plan.words[start];
        if (!oneOf(name, &.{ "head", "tail", "wc", "sed", "sort", "uniq", "cut" }) and
            !(plan.count == 0 and oneOf(name, &.{ "grep", "ls", "cat", "find" }))) return null;
        plan.ends[plan.count] = n;
        plan.count += 1;
        if (rest.len == 0) return plan;
        rest = rest[1..];
    }
    return null;
}

// Resolve in the child's cwd. Even an uncertain earlier match is reason to
// defer to Bash; never skip a potential wrapper to find a system binary.
fn systemTool(io: std.Io, path: Word, name: Word) bool {
    var dirs = mem.splitScalar(u8, path, ':');
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    while (dirs.next()) |dir| {
        if (mem.startsWith(u8, dir, "~")) return false; // Bash may expand this.
        const file = if (dir.len == 0) name else std.fmt.bufPrint(&buf, "{s}/{s}", .{ dir, name }) catch return false;
        const stat = std.Io.Dir.cwd().statFile(io, file, .{}) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return false,
        };
        if (!oneOf(dir, &.{ "/usr/bin", "/bin" }) or stat.kind != .file) return false;
        std.Io.Dir.cwd().access(io, file, .{ .execute = true }) catch return false;
        return true;
    }
    return false;
}

pub fn eligible(io: std.Io, env: *const Env, plan: *const Plan) bool {
    if (mem.eql(u8, env.get("CINNAMON_FAST_SHELL") orelse "1", "0")) return false;
    for ([_]Word{ "BASH_ENV", "ENV", "SHELLOPTS", "BASHOPTS", "BASH_COMPAT", "BASH_XTRACEFD", "POSIXLY_CORRECT", "POSIX_PEDANTIC", "_POSIX2_VERSION", "QUOTING_STYLE", "LOCPATH", "GREP_OPTIONS", "LD_PRELOAD", "LD_AUDIT", "LD_LIBRARY_PATH" }) |key| {
        if (env.contains(key)) return false;
    }
    var it = env.iterator();
    while (it.next()) |entry| {
        if (mem.startsWith(u8, entry.key_ptr.*, "BASH_FUNC_") or mem.startsWith(u8, entry.value_ptr.*, "() {")) return false;
    }
    const path = env.get("PATH") orelse return false;
    if (!systemTool(io, path, "bash")) return false;
    for (0..plan.len()) |i| if (!systemTool(io, path, plan.argv(i)[0])) return false;
    return true;
}

test "whole literal words retain boundaries across pipes" {
    const plan = parse(" grep -n 'a|b$' \"two words\"|cut -d: -f1 | sort | uniq -c\n") orelse return error.Rejected;
    try std.testing.expectEqual(4, plan.len());
    try std.testing.expectEqualStrings("a|b$", plan.argv(0)[2]);
    try std.testing.expectEqualStrings("two words", plan.argv(0)[3]);
    try std.testing.expectEqualStrings("cut", plan.argv(1)[0]);
    try std.testing.expectEqualStrings("-c", plan.argv(3)[1]);
    try std.testing.expectEqualStrings("", parse("grep '' file").?.argv(0)[1]);
}

test "leave shell syntax and unsupported shapes to Bash" {
    for ([_]Word{ "", "|head", "ls|", "ls||head", "ls|cat", "cat|grep x", "cd dir", "ls|wc|wc|wc|wc", "cat a\nwc", "cat 'a\nb'", "cat a\x00b", "ls >f", "cat <(ls)", "cat x;ls", "ls && wc", "cat $x", "cat \"$(ls)\"", "cat `ls`", "cat *.zig", "cat a?", "cat [a]", "cat ~", "cat {a,b}", "ls #x", "X=y ls", "cat a\\ b", "cat \"a\\b\"", "cat a'b'", "cat 'a'b", "cat 'a" }) |script| {
        try std.testing.expect(parse(script) == null);
    }
    try std.testing.expect(parse("cat" ++ (comptime blk: {
        var args: Word = "";
        for (0..64) |_| args = args ++ " x";
        break :blk args;
    })) == null);
}

test "recheck PATH and Bash overrides for each invocation" {
    const plan = parse("cat data | wc -l").?;
    var env = Env.init(std.testing.allocator);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");
    try std.testing.expect(eligible(std.testing.io, &env, &plan));
    for ([_]Word{ "BASH_FUNC_wc%%", "BASH_ENV", "SHELLOPTS", "BASHOPTS", "CINNAMON_FAST_SHELL", "PATH" }) |key| {
        try env.put(key, "0");
        try std.testing.expect(!eligible(std.testing.io, &env, &plan));
        _ = env.swapRemove(key);
    }
}
