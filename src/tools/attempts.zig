//! What `m.agent --attempts` needs beyond Bash: running one command so that
//! nothing outlives it, and measuring the patch it made.
const std = @import("std");
const platform = @import("platform");
const linux = platform.linux;
const posix = platform.posix;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Str = []const u8;
const Env = std.process.Environ.Map;
const Sha256 = std.crypto.hash.sha2.Sha256;
const eql = std.mem.eql;

// -- Supervise ----------------------------------------------------------------

/// `supervise LATE LIMIT CWD COMMAND...` runs inside a layer. A subreaper
/// adopts daemons, so nothing outlives the command to hold the layer or keep
/// writing to it. No new process group: cancelling the parent script must
/// still reach everything here. Creates LATE when LIMIT seconds run out.
pub fn supervise(arena: Allocator, io: Io, env: *const Env, err: *Io.Writer, args: []const Str) !u8 {
    if (args.len < 4) return error.InvalidArguments;
    const limit = try std.fmt.parseInt(u32, args[1], 10);
    const cwd = args[2];
    _ = linux.prctl(@backingInt(linux.PR.SET_CHILD_SUBREAPER), 1, 0, 0, 0);
    // Blocked rather than handled, so none can arrive between two steps.
    var mask = posix.sigemptyset();
    for ([_]posix.SIG{ .INT, .TERM, .HUP, .CHLD }) |sig| posix.sigaddset(&mask, sig);
    var previous: posix.sigset_t = undefined;
    posix.sigprocmask(posix.SIG.BLOCK, &mask, &previous);
    const signals = try posix.signalfd(-1, &mask, linux.SFD.CLOEXEC | linux.SFD.NONBLOCK);

    var code: u8 = 127;
    if (linux.errno(linux.chdir(try arena.dupeSentinel(u8, cwd, 0))) != .SUCCESS) {
        try err.print("m.agent: cannot enter {s}\n", .{cwd});
        try err.flush();
    } else {
        var inner = try env.clone(arena);
        try inner.put("PWD", cwd);
        const pid = try start(arena, &inner, &previous, args[3..]);
        code = try wait(io, pid, signals, limit, args[0]);
    }
    try reap(arena, io);
    return code;
}

fn start(arena: Allocator, env: *const Env, mask: *const posix.sigset_t, command: []const Str) !i32 {
    const argv = try arena.allocSentinel(?[*:0]const u8, command.len, null);
    for (argv, command) |*to, from| to.* = try arena.dupeSentinel(u8, from, 0);
    const envp = try env.createPosixBlock(arena, .{});
    var paths: std.ArrayList([*:0]const u8) = .empty;
    if (std.mem.findScalar(u8, command[0], '/') != null) {
        try paths.append(arena, argv[0].?);
    } else {
        var dirs = std.mem.splitScalar(u8, env.get("PATH") orelse "/usr/local/bin:/usr/bin:/bin", ':');
        while (dirs.next()) |dir| {
            const path = try std.fs.path.join(arena, &.{ if (dir.len > 0) dir else ".", command[0] });
            try paths.append(arena, try arena.dupeSentinel(u8, path, 0));
        }
    }
    const rc = linux.fork();
    if (linux.errno(rc) != .SUCCESS) return error.SystemResources;
    if (rc != 0) return @intCast(rc);
    // As Bubblewrap does for the command it starts.
    _ = linux.prctl(@backingInt(linux.PR.SET_PDEATHSIG), @backingInt(linux.SIG.KILL), 0, 0, 0);
    posix.sigprocmask(posix.SIG.SETMASK, mask, null);
    var refused = false;
    for (paths.items) |path| switch (linux.errno(linux.execve(path, argv.ptr, envp.slice.ptr))) {
        .NOENT, .NOTDIR => {},
        else => refused = true,
    };
    const why: Str = if (refused) "m.agent: cannot run " else "m.agent: command not found: ";
    for ([_]Str{ why, command[0], "\n" }) |text| _ = linux.write(2, text.ptr, text.len);
    linux.exit(127);
}

/// The command's exit status, 124 when time runs out, or 130 when stopped.
fn wait(io: Io, pid: i32, signals: posix.fd_t, limit: u32, late: Str) !u8 {
    const began = Io.Clock.awake.now(io);
    while (true) {
        var status: i32 = 0;
        if (linux.waitpid(pid, &status, linux.W.NOHANG) == pid) {
            const s: u32 = @bitCast(status);
            if (linux.W.IFEXITED(s)) return linux.W.EXITSTATUS(s);
            return 128 +| @as(u8, @intCast(s & 0x7f));
        }
        var timeout: i32 = -1;
        if (limit > 0) {
            const left = @as(i64, limit) * 1000 - began.durationTo(Io.Clock.awake.now(io)).toMilliseconds();
            if (left <= 0) {
                (try Io.Dir.cwd().createFile(io, late, .{})).close(io);
                return 124;
            }
            timeout = @intCast(@min(left, 1000 * 1000));
        }
        var fds = [_]posix.pollfd{.{ .fd = signals, .events = posix.POLL.IN, .revents = 0 }};
        if (try posix.poll(&fds, timeout) == 0) continue;
        var info: linux.signalfd_siginfo = undefined;
        while (posix.read(signals, std.mem.asBytes(&info))) |_| {
            if (info.signo != @backingInt(linux.SIG.CHLD)) return 130;
        } else |_| {}
    }
}

/// Kills everything below this process. One whose parent exits during the
/// scan can be missed, but then it is our child: only having no children
/// left proves that nothing remains.
fn reap(arena: Allocator, io: Io) !void {
    var scratch: std.heap.ArenaAllocator = .init(arena);
    const began = Io.Clock.awake.now(io);
    while (began.durationTo(Io.Clock.awake.now(io)).toMilliseconds() < 5000) {
        _ = scratch.reset(.retain_capacity);
        for (try descendants(scratch.allocator(), io)) |pid| _ = linux.kill(pid, .KILL);
        while (true) {
            var status: i32 = 0;
            const rc = linux.waitpid(-1, &status, linux.W.NOHANG);
            if (linux.errno(rc) == .CHILD) return;
            if (linux.errno(rc) != .SUCCESS or rc == 0) break;
        }
        try io.sleep(.fromMilliseconds(10), .awake);
    }
}

fn descendants(arena: Allocator, io: Io) ![]const i32 {
    const Process = struct { pid: i32, parent: i32 };
    var all: std.ArrayList(Process) = .empty;
    var proc = try Io.Dir.openDirAbsolute(io, "/proc", .{ .iterate = true });
    defer proc.close(io);
    var it = proc.iterate();
    while (try it.next(io)) |entry| {
        const pid = std.fmt.parseInt(i32, entry.name, 10) catch continue;
        var name: [32]u8 = undefined;
        var buf: [512]u8 = undefined;
        const text = proc.readFile(io, std.fmt.bufPrint(&name, "{d}/stat", .{pid}) catch continue, &buf) catch continue;
        // The command's name can hold anything, a parenthesis included.
        const end = std.mem.findScalarLast(u8, text, ')') orelse continue;
        var fields = std.mem.tokenizeScalar(u8, text[end + 1 ..], ' ');
        _ = fields.next();
        const parent = std.fmt.parseInt(i32, fields.next() orelse continue, 10) catch continue;
        try all.append(arena, .{ .pid = pid, .parent = parent });
    }
    var found: std.ArrayList(i32) = .empty;
    try found.append(arena, linux.getpid());
    var i: usize = 0;
    while (i < found.items.len) : (i += 1) for (all.items) |p| {
        if (p.parent == found.items[i]) try found.append(arena, p.pid);
    };
    return found.items[1..];
}

// -- Measure ------------------------------------------------------------------

const Scope = enum { none, case, group };

const File = struct {
    sha: Sha256 = .init(.{}),
    added: usize = 0,
    removed: usize = 0,
    binary: bool = false,
    /// It existed before the patch.
    old: bool = false,
    /// The patch changes a test that was already in it.
    tested: bool = false,
};

const Files = std.array_hash_map.String(File);

/// Reads `git diff --no-index a b` line by line.
const Patch = struct {
    arena: Allocator,
    files: Files = .empty,
    current: ?usize = null,
    hunk: bool = false,
    new: bool = false,
    scope: Scope = .none,

    fn feed(p: *Patch, line: Str) !void {
        if (std.mem.cutPrefix(u8, line, "diff --git ")) |rest| {
            // Both names are the same without rename detection: a/NAME b/NAME.
            const both = std.mem.trimEnd(u8, rest, "\n");
            var name = both[0 .. both.len / 2];
            if (std.mem.startsWith(u8, name, "\"")) name = try unquote(p.arena, name[1 .. name.len - 1]);
            if (name.len < 3) return error.InvalidPatch;
            const slot = try p.files.getOrPut(p.arena, try p.arena.dupe(u8, name[2..]));
            if (!slot.found_existing) slot.value_ptr.* = .{};
            p.current = slot.index;
            p.hunk = false;
            p.new = false;
            return;
        }
        const file = &p.files.values()[p.current orelse return error.InvalidPatch];
        file.sha.update(line);
        if (std.mem.startsWith(u8, line, "@@")) {
            if (!p.hunk and !p.new) file.old = true;
            p.hunk = true;
            const from = std.mem.findPos(u8, line, 2, "@@") orelse return error.InvalidPatch;
            p.scope = scopeOf(std.mem.trim(u8, line[from + 2 ..], &std.ascii.whitespace));
        } else if (p.hunk) {
            const op = line[0];
            const text = line[1..];
            if (op == '+') file.added += 1;
            if (op == '-') file.removed += 1;
            // Only a line at the margin can open or close a scope.
            if (text.len > 0 and std.mem.findScalar(u8, " \t\r\n})", text[0]) == null)
                p.scope = if (op == '+') .none else scopeOf(text);
            const blank = std.mem.trim(u8, text, &std.ascii.whitespace).len == 0;
            if (!blank and (op == '-' and p.scope != .none or op == '+' and p.scope == .case)) file.tested = true;
            if (text.len > 0 and (text[0] == '}' or text[0] == ')') and op != '+') p.scope = .none;
        } else if (std.mem.startsWith(u8, line, "new file mode")) {
            p.new = true;
        } else if (std.mem.startsWith(u8, line, "deleted file mode") or std.mem.startsWith(u8, line, "old mode")) {
            file.old = true;
        } else if (std.mem.startsWith(u8, line, "Binary files ")) {
            file.binary = true;
            if (!p.new) file.old = true;
        }
    }
};

/// Undoes the quoting Git applies to unusual names.
fn unquote(arena: Allocator, text: Str) !Str {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] != '\\') {
            try out.append(arena, text[i]);
            continue;
        }
        i += 1;
        if (i == text.len) return error.InvalidPatch;
        try out.append(arena, switch (text[i]) {
            'a' => 7,
            'b' => 8,
            't' => '\t',
            'n' => '\n',
            'v' => 11,
            'f' => 12,
            'r' => '\r',
            '0'...'3' => octal: {
                if (i + 3 > text.len) return error.InvalidPatch;
                defer i += 2;
                break :octal try std.fmt.parseInt(u8, text[i..][0..3], 8);
            },
            else => |c| c,
        });
    }
    return out.items;
}

fn isWord(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn wordAt(text: Str) Str {
    for (text, 0..) |c, i| if (!isWord(c)) return text[0..i];
    return text;
}

/// Whether a line opens an existing test inside a source file, or a group of
/// them. Adding a case to a group is fine; adding lines to a case is not.
fn scopeOf(text: Str) Scope {
    if (eql(u8, wordAt(text), "test") and std.mem.findScalar(u8, text, '{') != null) return .case;
    for ([_]Str{ "async def test", "def test", "func Test", "it(", "test(" }) |start_| if (std.mem.startsWith(u8, text, start_)) return .case;
    if (std.mem.startsWith(u8, text, "describe(")) return .group;
    if (std.mem.cutPrefix(u8, text, "class ")) |rest| return if (std.mem.find(u8, wordAt(rest), "Test") != null) .group else .none;
    var rest = text;
    if (std.mem.cutPrefix(u8, rest, "pub")) |public| {
        rest = public;
        if (std.mem.cutPrefix(u8, rest, "(")) |inner| {
            const word = wordAt(inner);
            if (word.len == 0) return .none;
            rest = std.mem.cutPrefix(u8, inner[word.len..], ")") orelse return .none;
        }
        rest = std.mem.cutPrefix(u8, rest, " ") orelse return .none;
    }
    const name = wordAt(std.mem.cutPrefix(u8, rest, "mod ") orelse return .none);
    return if (std.mem.endsWith(u8, name, "test") or std.mem.endsWith(u8, name, "tests")) .group else .none;
}

/// Scripts the verify command runs, such as ./check.sh or python3 check.py,
/// relative to the root. Quoting it can't follow ends the list early.
fn scriptsRun(arena: Allocator, prefix: Str, command: Str) !std.array_hash_map.String(void) {
    var runs: std.array_hash_map.String(void) = .empty;
    var previous: Str = ";";
    var i: usize = 0;
    while (try shellWord(arena, command, &i)) |word| : (previous = word) {
        if (separates(previous) or interprets(std.fs.path.basenamePosix(previous)))
            try runs.put(arena, try std.fs.path.resolvePosix(arena, &.{ prefix, word }), {});
    }
    return runs;
}

const punctuation = "();<>|&";

fn shellWord(arena: Allocator, text: Str, at: *usize) !?Str {
    var i = at.*;
    defer at.* = i;
    while (i < text.len and (std.ascii.isWhitespace(text[i]) or text[i] == '#')) {
        if (text[i] == '#') i = std.mem.findScalarPos(u8, text, i, '\n') orelse text.len else i += 1;
    }
    if (i == text.len) return null;
    const from = i;
    while (i < text.len and std.mem.findScalar(u8, punctuation, text[i]) != null) i += 1;
    if (i > from) return text[from..i];
    var word: std.ArrayList(u8) = .empty;
    var quote: u8 = 0;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (quote != 0 and c == quote) {
            quote = 0;
        } else if (c == '\\' and quote != '\'') {
            i += 1;
            if (i == text.len) return null;
            if (quote == '"' and text[i] != '"' and text[i] != '\\') try word.append(arena, '\\');
            try word.append(arena, text[i]);
        } else if (quote != 0) {
            try word.append(arena, c);
        } else if (c == '\'' or c == '"') {
            quote = c;
        } else if (std.ascii.isWhitespace(c) or std.mem.findScalar(u8, punctuation, c) != null) {
            break;
        } else try word.append(arena, c);
    }
    return if (quote == 0) word.items else null;
}

fn separates(word: Str) bool {
    for (word) |c| if (std.mem.findScalar(u8, ";&|()", c) == null) return false;
    return word.len > 0;
}

fn interprets(name: Str) bool {
    for ([_]Str{ "sh", "bash", "dash", "zsh", "node", "ruby", "perl", "php", "deno", "bun" }) |known| if (eql(u8, name, known)) return true;
    const version = std.mem.cutPrefix(u8, name, "python") orelse return false;
    for (version) |c| if (!std.ascii.isDigit(c) and c != '.') return false;
    return true;
}

fn isTestFolder(name: Str) bool {
    for ([_]Str{ "test", "tests", "__tests__", "spec", "specs", "testdata", "fixtures", "e2e", "__snapshots__" }) |known|
        if (std.ascii.eqlIgnoreCase(name, known)) return true;
    return false;
}

fn isTestName(arena: Allocator, name: Str) !bool {
    const lower = try std.ascii.allocLowerString(arena, name);
    for ([_]Str{ "test_", "test-", "test.", "tests." }) |start_| if (std.mem.startsWith(u8, lower, start_)) return true;
    if (eql(u8, lower, "conftest.py") or lower.len > 5 and std.mem.endsWith(u8, lower, ".snap")) return true;
    const dot = std.mem.findScalarLast(u8, name, '.') orelse return false;
    if (dot + 1 == name.len) return false;
    for ([_]Str{ "test", "tests", "spec" }) |word| {
        const before = std.mem.cutSuffix(u8, lower[0..dot], word) orelse continue;
        if (before.len > 1 and std.mem.findScalar(u8, "_.-", before[before.len - 1]) != null) return true;
    }
    for ([_]Str{ "java", "kt", "cs", "scala", "swift", "groovy" }) |ext| if (eql(u8, name[dot + 1 ..], ext)) {
        for ([_]Str{ "Test", "Tests", "Spec" }) |word| if (std.mem.endsWith(u8, name[0..dot], word)) return true;
    };
    return false;
}

/// Whether the patch changes something that existing checks depend on.
fn touchesTests(arena: Allocator, path: Str, file: File, runs: *const std.array_hash_map.String(void)) !bool {
    const name = std.fs.path.basenamePosix(path);
    if (!file.old) return eql(u8, name, "conftest.py");
    return file.tested or runs.contains(path) or try isTestPath(arena, path);
}

/// Whether a file is a test, or something tests read, by its path alone.
pub fn isTestPath(arena: Allocator, path: Str) !bool {
    const name = std.fs.path.basenamePosix(path);
    if (try isTestName(arena, name)) return true;
    var folders = std.mem.splitScalar(u8, path[0 .. path.len - name.len], '/');
    while (folders.next()) |folder| if (isTestFolder(folder)) return true;
    return false;
}

/// Git refuses a path beyond a symlink; count those rather than guess.
fn beyondLink(io: Io, root: Io.Dir, path: Str) bool {
    var from: usize = 0;
    while (std.mem.findScalarPos(u8, path, from, '/')) |end| : (from = end + 1) {
        const info = root.statFile(io, path[0..end], .{ .follow_symlinks = false }) catch return false;
        if (info.kind == .sym_link) return true;
    }
    return false;
}

fn byName(_: void, a: Str, b: Str) bool {
    return std.mem.lessThan(u8, a, b);
}

fn writeNames(arena: Allocator, io: Io, out: Str, suffix: Str, names: []const Str) !void {
    var data: std.ArrayList(u8) = .empty;
    for (names) |name| {
        try data.appendSlice(arena, name);
        try data.append(arena, 0);
    }
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fmt.allocPrint(arena, "{s}.{s}", .{ out, suffix }), .data = data.items });
}

/// `measure ROOT PREFIX GITDIR COMMON VERIFY OUT` reads one patch from stdin.
/// Its size leaves out what Git ignores in the parent, whose rules an attempt
/// cannot change. Writes the OUT.files, .tests and .skipped lists, and
/// OUT.stat: tests changed, binaries, lines added and removed, files, digest.
pub fn measure(arena: Allocator, io: Io, env: *const Env, args: []const Str) !u8 {
    if (args.len != 6) return error.InvalidArguments;
    const root, const prefix, const gitdir, const common, const verify, const out = args[0..6].*;
    var patch: Patch = .{ .arena = arena };
    var buf: [64 * 1024]u8 = undefined;
    var stdin = Io.File.stdin().readerStreaming(io, &buf);
    var line: Io.Writer.Allocating = .init(arena);
    while (true) {
        line.clearRetainingCapacity();
        _ = try stdin.interface.streamDelimiterEnding(&line.writer, '\n');
        const ended = stdin.interface.bufferedLen() > 0;
        if (ended) {
            stdin.interface.toss(1);
            try line.writer.writeByte('\n');
        }
        if (line.written().len > 0) try patch.feed(line.written());
        if (!ended) break;
    }

    const dir = try Io.Dir.openDirAbsolute(io, root, .{});
    defer dir.close(io);
    var names: std.ArrayList(Str) = .empty;
    for (patch.files.keys()) |path| if (!beyondLink(io, dir, path)) try names.append(arena, path);
    try writeNames(arena, io, out, "ask", names.items);
    var clean = try env.clone(arena);
    for ([_]Str{ "GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR", "GIT_PREFIX" }) |name| _ = clean.orderedRemove(name);
    var skipped: std.array_hash_map.String(void) = .empty;
    // Tracked files never count as ignored. The second pass adds the build and
    // cache folders that --source leaves out.
    for ([_]bool{ false, true }) |extra| {
        var argv: std.ArrayList(Str) = .empty;
        try argv.append(arena, "git");
        try argv.appendSlice(arena, if (gitdir.len > 0) &.{ "--git-dir", gitdir, "--work-tree", root } else &.{ "-C", root });
        if (extra) try argv.appendSlice(arena, &.{ "-c", try std.fmt.allocPrint(arena, "core.excludesFile={s}", .{common}) });
        try argv.appendSlice(arena, &.{ "check-ignore", "-z", "--stdin" });
        const ask = try Io.Dir.cwd().openFile(io, try std.fmt.allocPrint(arena, "{s}.ask", .{out}), .{});
        defer ask.close(io);
        var git = try std.process.spawn(io, .{
            .argv = argv.items,
            .cwd = .{ .path = root },
            .environ_map = &clean,
            .stdin = .{ .file = ask },
            .stdout = .pipe,
            .stderr = .ignore,
        });
        var reader = git.stdout.?.readerStreaming(io, &buf);
        const answer = try reader.interface.allocRemaining(arena, .unlimited);
        const term = try git.wait(io);
        if (term != .exited or term.exited != 0) continue;
        var ignored = std.mem.tokenizeScalar(u8, answer, 0);
        while (ignored.next()) |path| try skipped.put(arena, path, {});
    }

    const runs = try scriptsRun(arena, prefix, verify);
    const paths = try arena.dupe(Str, patch.files.keys());
    std.mem.sort(Str, paths, {}, byName);
    const left_out = try arena.dupe(Str, skipped.keys());
    std.mem.sort(Str, left_out, {}, byName);
    var kept: std.ArrayList(Str) = .empty;
    var tests: std.ArrayList(Str) = .empty;
    var sha: Sha256 = .init(.{});
    var binary: usize = 0;
    var added: usize = 0;
    var removed: usize = 0;
    for (paths) |path| {
        if (skipped.contains(path)) continue;
        var file = patch.files.get(path).?;
        try kept.append(arena, path);
        if (try touchesTests(arena, path, file, &runs)) try tests.append(arena, path);
        sha.update(try std.fmt.allocPrint(arena, "{d} {s} ", .{ path.len, path }));
        sha.update(&file.sha.finalResult());
        binary += @intFromBool(file.binary);
        added += file.added;
        removed += file.removed;
    }
    try writeNames(arena, io, out, "files", kept.items);
    try writeNames(arena, io, out, "tests", tests.items);
    try writeNames(arena, io, out, "skipped", left_out);
    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = try std.fmt.allocPrint(arena, "{s}.stat", .{out}),
        .data = try std.fmt.allocPrint(arena, "{d} {d} {d} {d} {d} {x}\n", .{ @intFromBool(tests.items.len > 0), binary, added, removed, kept.items.len, &sha.finalResult() }),
    });
    return 0;
}

const t = std.testing;

test "lines that open a test or a group of tests" {
    for ([_]Str{ "test \"x\" {", "test {", "def test_a():", "async def test_a():", "func TestA(t *testing.T) {", "it('works', () => {", "test('x'," }) |line| try t.expectEqual(.case, scopeOf(line));
    for ([_]Str{ "mod tests {", "pub mod my_test {", "pub(crate) mod tests {", "class CartTest(TestCase):", "describe('cart', () => {" }) |line| try t.expectEqual(.group, scopeOf(line));
    for ([_]Str{ "", "testing {", "test", "mod testing {", "public mod tests", "class Cart:", "class Cart(TestCase):", "fn it(x) {", "pub() mod tests {" }) |line| try t.expectEqual(.none, scopeOf(line));
}

test "test files by name" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    for ([_]Str{ "test_a.py", "Test-x", "tests.zig", "a_test.go", "x.spec.ts", "a-tests.js", "conftest.py", "ui.snap", "CartTest.java", "CartSpec.scala" }) |name| try t.expect(try isTestName(arena.allocator(), name));
    for ([_]Str{ "latest.py", "contest.py", "_test.go", "a_test", "a_test.", ".snap", "carttest.java", "CartTest.py", "testing.md" }) |name| try t.expect(!try isTestName(arena.allocator(), name));
}

test "scripts a verify command runs" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const runs = try scriptsRun(arena.allocator(), "sub", "./a.sh && python3.12 'b c.py' x.py; (bash ../d.sh | cat e) # f.sh\n./\"g\"\\ h; \"i");
    for ([_]Str{ "sub/a.sh", "sub/b c.py", "d.sh", "sub/python3.12" }) |path| try t.expect(runs.contains(path));
    for ([_]Str{ "sub/x.py", "sub/e", "sub/f.sh", "sub/i" }) |path| try t.expect(!runs.contains(path));
}

test "a patch's files, sizes and changed tests" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var patch: Patch = .{ .arena = arena.allocator() };
    var lines = std.mem.splitScalar(u8,
        \\diff --git a/m.zig b/m.zig
        \\@@ -1,3 +1,4 @@ test "old" {
        \\+    try expect(true);
        \\ }
        \\+test "new" {
        \\diff --git "a/\303\274 x" "b/\303\274 x"
        \\new file mode 100644
        \\@@ -0,0 +1 @@
        \\+one
        \\diff --git a/b b/b
        \\Binary files a/b and b/b differ
    , '\n');
    while (lines.next()) |line| try patch.feed(try std.mem.concat(arena.allocator(), u8, &.{ line, "\n" }));
    const zig = patch.files.get("m.zig").?;
    try t.expect(zig.old and zig.tested and zig.added == 2 and zig.removed == 0);
    const new = patch.files.get("ü x").?;
    try t.expect(!new.old and !new.tested and new.added == 1);
    const binary = patch.files.get("b").?;
    try t.expect(binary.old and binary.binary);
}
