//! Keep Bash in charge of quoting, redirection, and shell state. A worker
//! can decline with 125 only before writing anything or consuming stdin.
const std = @import("std");
const grep = @import("grep/root.zig");
const ls = @import("ls.zig");
const find = @import("find.zig");
const text = @import("text.zig");

const lines = @import("lines.zig");
const mem = std.mem;
const file_commands = [_][]const u8{ "ls", "cat", "head", "tail", "wc", "sed", "sort", "uniq", "cut", "find" };

/// Simple navigation and inspection don't need to parse the agent, workspace,
/// or scheduling functions. Bash still runs the unmodified script: only its
/// builtin cd can update PWD, OLDPWD, CDPATH and logical symlink state.
pub fn simple(script: []const u8) bool {
    var i: usize = 0;
    var named = false;
    while (i < script.len) {
        const c = script[i];
        switch (c) {
            ';', '&', '|', '\n' => {
                named = false;
                i += 1;
            },
            ' ', '\t' => i += 1,
            else => {
                // The two redirections scripts use to tidy errors.
                for ([_][]const u8{ "2>/dev/null", "2>&1" }) |redirect| {
                    if (!mem.startsWith(u8, script[i..], redirect)) continue;
                    const after = i + redirect.len;
                    if (after != script.len and mem.findScalar(u8, " \t\n;&|", script[after]) == null) continue;
                    i = after;
                    break;
                } else {
                    // One word, which may join quoted and bare parts.
                    var end = i;
                    while (end < script.len and mem.findScalar(u8, " \t\n;&|", script[end]) == null) {
                        const q = script[end];
                        if (q == '\'' or q == '"') {
                            const close = mem.findScalarPos(u8, script, end + 1, q) orelse return false;
                            // Double quotes still expand; single quotes never do.
                            if (q == '"' and mem.findAny(u8, script[end + 1 .. close], "\\$`!") != null) return false;
                            end = close + 1;
                        } else if (std.ascii.isAlphanumeric(q) or mem.findScalar(u8, "_./,:+-", q) != null) {
                            end += 1;
                        } else return false;
                    }
                    if (!named) {
                        for (file_commands ++ .{ "cd", "pwd", "grep", "basename", "dirname", "echo", "true" }) |known| {
                            if (mem.eql(u8, script[i..end], known)) break;
                        } else return false;
                        named = true;
                    }
                    i = end;
                }
            },
        }
    }
    return true;
}

/// Emit just the guard for this tool. Avoid a second Bash function call,
/// argument shift and dispatch switch on every invocation. The worker remains
/// authoritative: these checks only skip obvious fallback cases.
fn wrapper(comptime name: []const u8) []const u8 {
    const locale = "case ${LC_ALL:-${LC_COLLATE:-${LANG:-C}}} in C|POSIX|C.UTF-8|C.utf8) ;; *) command " ++ name ++ " \"$@\"; return ;; esac\n";
    const guard = if (mem.eql(u8, name, "ls"))
        locale ++ "case ${1-} in -*[!aA1-]*) command ls \"$@\"; return ;; esac\n"
    else if (mem.eql(u8, name, "sed"))
        "if (( $# != 3 )) || [[ $1 != -n ]]; then command sed \"$@\"; return; fi\n"
    else if (mem.eql(u8, name, "find"))
        locale ++ "case \" $* \" in \" -\"[HLPDO]*|*\" -exec\"*|*\" -ok\"*|*\" -delete \"*|*\" -o \"*|*\" ! \"*|*\" -print0 \"*|*\" -printf \"*) command find \"$@\"; return ;; esac\n"
    else
        (if (mem.eql(u8, name, "sort")) locale else "") ++
            "if (( ! $# )) || [[ ${!#} == - || ! -f ${!#} ]]; then command " ++ name ++ " \"$@\"; return; fi\n";
    return "if __cinnamon_install " ++ name ++ "; then\n" ++ name ++ "() {\n" ++
        "case $- in *x*) { local -; set +x; } 2>/dev/null ;; esac\n" ++ guard ++
        "if ! __cinnamon_system " ++ name ++ "; then command " ++ name ++ " \"$@\"; return; fi\n" ++
        "\"$__cinnamon_exe\" --cinnamon-tool shell-" ++ name ++ " \"$@\" || { case $? in 125) command " ++ name ++ " \"$@\" ;; *) return \"$?\" ;; esac; }\n}\nfi\n";
}

/// Avoid loading ls for `else`, cat for `location`, etc. A command constructed
/// dynamically can always fall back to the system implementation.
fn mentions(script: []const u8, name: []const u8) bool {
    var start: usize = 0;
    while (mem.findPos(u8, script, start, name)) |pos| {
        start = pos + name.len;
        // `m.find` is its own helper, not a use of the system command.
        if (mem.eql(u8, name, "find") and mem.endsWith(u8, script[0..pos], "m.")) continue;
        if (pos != 0 and std.ascii.isAlphanumeric(script[pos - 1])) continue;
        if (start == script.len or !std.ascii.isAlphanumeric(script[start])) return true;
    }
    return false;
}

/// Only install families the script mentions. A false negative just runs the
/// original command. Don't interpose a function between $! and a background
/// process, or obscure executable paths during command discovery.
pub fn prelude(arena: mem.Allocator, script: []const u8) ![]const u8 {
    const discovery = mem.find(u8, script, "command -v") != null or mem.find(u8, script, "command -V") != null;
    if (discovery) return "";
    var background = false;
    for (script, 0..) |c, i| {
        if (c != '&') continue;
        if (i != 0 and mem.findScalar(u8, "&<>", script[i - 1]) != null) continue;
        if (i + 1 < script.len and mem.findScalar(u8, "&>", script[i + 1]) != null) continue;
        background = true;
        break;
    }
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(arena);
    inline for (file_commands) |name| {
        if (!background and mentions(script, name)) try body.appendSlice(arena, comptime wrapper(name));
    }
    if (mentions(script, "basename") or mentions(script, "dirname"))
        try body.appendSlice(arena, @embedFile("paths.bash"));
    if (mentions(script, "grep"))
        try body.appendSlice(arena, @embedFile("grep/prelude.bash"));
    if (body.items.len == 0) return "";
    return mem.concat(arena, u8, &.{
        "if [[ ${CINNAMON_FAST_SHELL-1} != 0 ]]; then\n",
        @embedFile("guard.bash"),
        body.items,
        "fi\n",
    });
}

test "only literal navigation and inspection skip the helper library" {
    try std.testing.expect(simple("cd src && ls -A; pwd\ncd -"));
    try std.testing.expect(simple("grep -n 'two words' data | head -n 3"));
    try std.testing.expect(simple("sed -n '1,20p' file"));
    try std.testing.expect(simple("find src -name '*.zig'; grep -E 'a|$(b); m.read' f"));
    try std.testing.expect(!simple("grep \"$x\" f"));
    try std.testing.expect(!simple("grep 'open f"));
    try std.testing.expect(simple("ls x 2>/dev/null || true; echo ---; grep a f 2>&1"));
    try std.testing.expect(!simple("ls > f"));
    try std.testing.expect(!simple("ls 2>/dev/nullx"));
    try std.testing.expect(!simple("ls 2>file"));
    try std.testing.expect(!simple("cat *.zig"));
    try std.testing.expect(!simple("cat f | m.read main.zig"));
    try std.testing.expect(!simple("cd src && m.read main.zig"));
    try std.testing.expect(!simple("cd $(m.agent choose)"));
}

pub fn run(arena: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, name: []const u8, args: []const []const u8) u8 {
    if (std.mem.eql(u8, name, "grep")) return grep.run(io, env, args);
    if (std.mem.eql(u8, name, "ls")) return ls.run(arena, io, env, args);
    if (std.mem.eql(u8, name, "find")) return find.run(arena, io, env, args);
    if (std.mem.eql(u8, name, "sort") or std.mem.eql(u8, name, "uniq") or std.mem.eql(u8, name, "cut"))
        return lines.run(arena, io, env, name, args);
    return text.run(arena, io, env, name, args);
}

test "load native command tests" {
    _ = grep;
    _ = ls;
    _ = find;
    _ = text;
    _ = lines;
}

test "keep executable discovery and background tail outside functions" {
    const a = std.testing.allocator;
    try std.testing.expectEqualStrings("", try prelude(a, "if true; then echo location; else echo headers; fi"));
    try std.testing.expectEqualStrings("", try prelude(a, "command -v cat"));
    try std.testing.expectEqualStrings("", try prelude(a, "tail -f log & wait"));
    const setup = try prelude(a, "cat data 2>&1");
    defer a.free(setup);
    try std.testing.expect(mem.find(u8, setup, "cat()") != null);
    try std.testing.expect(mem.find(u8, setup, "tail()") == null);
}

test "find wrapper leaves the m.find helper alone" {
    const a = std.testing.allocator;
    try std.testing.expectEqualStrings("", try prelude(a, "m.find 'refresh token'"));
    const setup = try prelude(a, "m.find x; find . -name x");
    defer a.free(setup);
    try std.testing.expect(mem.find(u8, setup, "\nfind() {") != null);
    try std.testing.expect(mem.find(u8, setup, "m.find()") == null);
    try std.testing.expect(simple("find src -type f | head -3"));
}
