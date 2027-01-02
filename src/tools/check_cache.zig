//! Passing `m.verify` checks, kept by the inputs they ran on.
//!
//! The worker here fingerprints what a check in a Git tree can reasonably
//! be said to read, and the shell skips the command only when a pass is
//! already stored under exactly that fingerprint. Anything it can't
//! establish means no cache at all, and the real command runs.
//!
//! No fingerprint of an arbitrary command is a proof. Ignored directories
//! count by name rather than by contents, because hashing a build cache
//! would cost more than the check and the check itself rewrites it, and
//! files outside the tree, the clock and the network aren't inputs here.
//! A check that depends on those belongs behind SAIREN_NO_CHECK_CACHE.
//! Within the tree the stance is stricter: the command, its executable,
//! the environment, HEAD, the index, the refs and configuration, and the
//! contents of every changed, untracked and individually ignored file
//! all have to match, before the run and again after it.

const std = @import("std");
const platform = @import("platform");
const posix = platform.posix;
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Str = []const u8;

pub const bypass = "SAIREN_NO_CHECK_CACHE";

const max_files = 16_384;
const max_content = 256 * 1024 * 1024;
const max_index = 64 * 1024 * 1024;
const max_entries = 512;
const keep_ms = std.time.ms_per_day;
const budget_ms = 10_000;
/// An executable this small is a script or a shim, so its bytes go in.
/// A compiler is far bigger, and hashing it would eat the saving, so it
/// counts by identity instead: where it is, and when it last changed.
const small_executable = 4 * 1024 * 1024;

/// Variables sairen itself churns, plus the bypass. Trace and agent
/// identities change on every script, so keeping them would mean the
/// cache never hits at all; where the work is isolated (the workspace
/// and sandbox variables) stays in, because that does change what a
/// check sees.
const volatile_env = [_]Str{
    "_",
    bypass,
    "SAIREN_TRACE_RUN",
    "SAIREN_TRACE_PARENT",
    "SAIREN_TASK_ID",
    "SAIREN_AGENT_ID",
    "SAIREN_SPENDING",
};

const Hasher = struct {
    h: std.crypto.hash.Blake3 = .init(.{}),

    /// Lengths go in with the bytes, so no two sets of fields can be
    /// read as one another.
    fn field(h: *Hasher, name: Str, bytes: Str) void {
        h.h.update(name);
        h.h.update(&.{0});
        var len: [8]u8 = undefined;
        std.mem.writeInt(u64, &len, bytes.len, .little);
        h.h.update(&len);
        h.h.update(bytes);
    }

    fn num(h: *Hasher, name: Str, value: i128) void {
        var buf: [48]u8 = undefined;
        h.field(name, std.fmt.bufPrint(&buf, "{d}", .{value}) catch unreachable);
    }
};

const Fingerprint = struct {
    arena: Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    git_env: std.process.Environ.Map,
    deadline: i64,
    files: usize = 0,
    content: u64 = 0,

    fn inTime(f: *const Fingerprint) !void {
        if (Io.Clock.awake.now(f.io).toMilliseconds() > f.deadline) return error.NoCache;
    }

    /// Git in the tree as it is, but never a program the tree names:
    /// the status call turns the monitor off and reads attributes from
    /// the empty tree, so no clean filter runs. A word on stderr is
    /// doubt, and doubt means the real command runs.
    fn git(f: *Fingerprint, cwd: ?Str, args: []const Str, limit: usize) !Str {
        try f.inTime();
        const argv = try std.mem.concat(f.arena, Str, &.{ &.{ "git", "--no-optional-locks" }, args });
        const result = @import("../core/optional_tool.zig").run(f.arena, f.io, .{
            .argv = argv,
            .cwd = if (cwd) |path| .{ .path = path } else .inherit,
            .environ_map = &f.git_env,
            .stdout_limit = .limited(limit),
            .stderr_limit = .limited(64 * 1024),
            .timeout = .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } },
        }) catch return error.NoCache;
        if (!result.term.success() or result.stderr.len != 0) return error.NoCache;
        try f.inTime();
        return result.stdout;
    }

    fn contents(f: *Fingerprint, h: *Hasher, path: Str, stat: Io.File.Stat) !void {
        // Inspect first, then open without following or blocking, the
        // way artifact.zig does: a file swapped for a FIFO between the
        // two can't stall the fingerprint.
        const file: Io.File = .{
            .handle = platform.fileHandle(posix.openat(platform.fdOfHandle(Io.Dir.cwd().handle), path, .{ .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true, .NOCTTY = true }, 0) catch return error.NoCache),
            .flags = .{ .nonblocking = true },
        };
        defer file.close(f.io);
        const now = file.stat(f.io) catch return error.NoCache;
        if (now.kind != .file or now.inode != stat.inode or now.size != stat.size) return error.NoCache;
        h.field("kind", "file");
        h.num("mode", if (comptime platform.is_windows) 0 else platform.modeBits(stat.permissions) & 0o7777);
        h.num("size", stat.size);
        var buf: [64 * 1024]u8 = undefined;
        var offset: u64 = 0;
        while (offset < stat.size) {
            const want = @min(buf.len, stat.size - offset);
            const n = file.readPositionalAll(f.io, buf[0..want], offset) catch return error.NoCache;
            if (n != want) return error.NoCache;
            h.h.update(buf[0..n]);
            offset += n;
            try f.inTime();
        }
        // Grew while it was read: what went in isn't any one version.
        var extra: [1]u8 = undefined;
        if ((file.readPositionalAll(f.io, &extra, offset) catch return error.NoCache) != 0) return error.NoCache;
    }

    fn atPath(f: *Fingerprint, h: *Hasher, label: Str, at: Str, missing_ok: bool) !void {
        h.field("path", label);
        const stat = Io.Dir.cwd().statFile(f.io, at, .{ .follow_symlinks = false }) catch |err| {
            if (err == error.FileNotFound and missing_ok) return h.field("kind", "missing");
            return error.NoCache;
        };
        switch (stat.kind) {
            .file => {
                f.files += 1;
                f.content += stat.size;
                if (f.files > max_files or f.content > max_content) return error.NoCache;
                try f.contents(h, at, stat);
            },
            .sym_link => {
                var buf: [Io.Dir.max_path_bytes]u8 = undefined;
                const n = Io.Dir.cwd().readLink(f.io, at, &buf) catch return error.NoCache;
                h.field("kind", "link");
                h.field("target", buf[0..n]);
            },
            else => return error.NoCache,
        }
    }
};

const Entry = struct { kind: enum { tracked, untracked, ignored }, path: Str };

fn plainPath(path: Str) bool {
    if (path.len == 0 or path[0] == '/') return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
    }
    return true;
}

/// Porcelain v2 with renames off, so every record is one path and a
/// rename is a deletion beside a new file, both hashed. Conflicts,
/// submodules and nested repositories come back as doubt rather than
/// as paths, because none of them is a file this can fingerprint.
fn parseStatus(arena: Allocator, text: Str) ![]Entry {
    if (text.len != 0 and text[text.len - 1] != 0) return error.NoCache;
    var entries: std.ArrayList(Entry) = .empty;
    var records = std.mem.splitScalar(u8, text, 0);
    while (records.next()) |record| {
        if (record.len == 0) continue;
        if (record.len < 3 or record[1] != ' ') return error.NoCache;
        const entry: Entry = switch (record[0]) {
            '1' => blk: {
                // 1 XY sub mH mI mW hH hI path, where the path itself
                // may hold spaces or tabs.
                var rest = record;
                var fields: [8]Str = undefined;
                for (&fields) |*field| {
                    const at = std.mem.findScalar(u8, rest, ' ') orelse return error.NoCache;
                    field.* = rest[0..at];
                    rest = rest[at + 1 ..];
                }
                if (fields[2].len == 0 or fields[2][0] != 'N') return error.NoCache;
                for (fields[3..6]) |mode| if (std.mem.eql(u8, mode, "160000")) return error.NoCache;
                break :blk .{ .kind = .tracked, .path = rest };
            },
            // A directory here is a nested repository or one git
            // couldn't read, since untracked files list individually.
            '?' => if (std.mem.endsWith(u8, record, "/")) return error.NoCache else .{ .kind = .untracked, .path = record[2..] },
            '!' => .{ .kind = .ignored, .path = record[2..] },
            else => return error.NoCache,
        };
        if (!plainPath(std.mem.trimEnd(u8, entry.path, "/"))) return error.NoCache;
        if (entries.items.len >= max_files) return error.NoCache;
        try entries.append(arena, entry);
    }
    return entries.items;
}

fn within(path: Str, root: Str) bool {
    return std.mem.startsWith(u8, path, root) and (path.len == root.len or path[root.len] == '/');
}

fn exists(io: Io, path: Str) !bool {
    _ = Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch |err| {
        if (err == error.FileNotFound) return false;
        return error.NoCache;
    };
    return true;
}

/// The key for one check, run from this directory with this environment.
/// `executable` is where the shell resolved the command, which is the
/// one fact about the command only the shell knows.
fn key(f: *Fingerprint, cache: Str, executable: Str, umask: Str, argv: []const Str) ![64]u8 {
    const arena = f.arena;
    const io = f.io;
    var h: Hasher = .{};
    h.field("version", "cinnamon check cache 1");
    h.field("os", @tagName(builtin.os.tag));
    h.field("cpu", @tagName(builtin.cpu.arch));
    h.field("umask", umask);
    for (argv) |arg| h.field("arg", arg);
    const cwd = std.process.currentPathAlloc(io, arena) catch return error.NoCache;
    h.field("cwd", cwd);

    // The program, where the shell actually finds it now. A different
    // one earlier on PATH, or the same one rebuilt, is a different key.
    h.field("executable", executable);
    const real = Io.Dir.cwd().realPathFileAlloc(io, executable, arena) catch return error.NoCache;
    h.field("executable-real", real);
    const program = Io.Dir.cwd().statFile(io, real, .{ .follow_symlinks = false }) catch return error.NoCache;
    if (program.kind != .file) return error.NoCache;
    h.num("executable-inode", @intCast(program.inode));
    h.num("executable-mtime", program.mtime.nanoseconds);
    h.num("executable-ctime", program.ctime.nanoseconds);
    if (program.size <= small_executable) try f.contents(&h, real, program) else {
        h.num("executable-size", program.size);
        h.num("executable-mode", if (comptime platform.is_windows) 0 else platform.modeBits(program.permissions) & 0o7777);
    }

    var names: std.ArrayList(Str) = .empty;
    var it = f.env.iterator();
    while (it.next()) |entry| {
        if (for (volatile_env) |name| {
            if (std.mem.eql(u8, name, entry.key_ptr.*)) break true;
        } else false) continue;
        try names.append(arena, entry.key_ptr.*);
    }
    std.mem.sort(Str, names.items, {}, struct {
        fn less(_: void, a: Str, b: Str) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    for (names.items) |name| {
        h.field("env-name", name);
        h.field("env-value", f.env.get(name).?);
    }
    try f.inTime();
    return tree(f, &h, cache, cwd);
}

/// The tree itself. Unchanged tracked files aren't read: HEAD and the
/// index already name their contents, and git only calls one unchanged
/// when its stat cache, which lives in that index, still agrees with
/// the file. That's what keeps this cheap on a large tree, and it's also
/// why a file rewritten to the same size and time can fool git and this
/// alike. Everything git does report gets its bytes hashed.
fn tree(f: *Fingerprint, h: *Hasher, cache: Str, cwd: Str) ![64]u8 {
    const arena = f.arena;
    const io = f.io;
    const asked = try f.git(null, &.{
        "rev-parse",            "--path-format=absolute",
        "--show-toplevel",      "--absolute-git-dir",
        "--git-common-dir",     "--git-path",
        "index",                "--git-path",
        "info/exclude",         "--git-path",
        "info/sparse-checkout", "HEAD^{commit}",
        "--symbolic-full-name", "HEAD",
    }, 64 * 1024);
    var lines: [8]Str = undefined;
    var split = std.mem.splitScalar(u8, asked, '\n');
    for (&lines) |*line| line.* = split.next() orelse return error.NoCache;
    if (!std.mem.eql(u8, split.next() orelse return error.NoCache, "") or split.next() != null) return error.NoCache;
    const root, const git_dir, const common = .{ lines[0], lines[1], lines[2] };
    const head = lines[6];
    if (root.len == 0 or !within(cwd, root) or within(cache, root)) return error.NoCache;
    if (head.len != 40 and head.len != 64) return error.NoCache;
    for (head) |c| if (!std.ascii.isHex(c)) return error.NoCache;
    for ([_]Str{ "root", "git-dir", "common", "index-path", "exclude-path", "sparse-path", "head", "ref" }, lines) |name, line|
        h.field(name, line);

    // States this won't try to describe: submodules (another tree,
    // with its own HEAD), a rebase in flight, and a split index, whose
    // other half lives in a file the index only names.
    if (try exists(io, try std.fs.path.join(arena, &.{ root, ".gitmodules" }))) return error.NoCache;
    for ([_]Str{ "rebase-merge", "rebase-apply", "sequencer" }) |name|
        if (try exists(io, try std.fs.path.join(arena, &.{ git_dir, name }))) return error.NoCache;
    {
        var dir = Io.Dir.cwd().openDir(io, git_dir, .{ .iterate = true }) catch return error.NoCache;
        defer dir.close(io);
        var entries = dir.iterate();
        while (entries.next(io) catch return error.NoCache) |entry|
            if (std.mem.startsWith(u8, entry.name, "sharedindex.")) return error.NoCache;
    }

    // Attributes from the empty tree, in whichever object format this
    // repository uses. The files then count as the bytes they are, and
    // no filter the configuration names ever runs.
    const empty_tree = if (head.len == 40)
        "--attr-source=4b825dc642cb6eb9a060e54bf8d69288fbee4904"
    else
        "--attr-source=6ef19b41225c5369f1c104d45d8d85efa9b057b53b14b4b9b939dd74decc5321";
    const status = try f.git(root, &.{
        "-c",                 "core.fsmonitor=false",      "-c",           "core.autocrlf=false",
        "-c",                 "core.untrackedCache=false", empty_tree,     "status",
        "--porcelain=v2",     "-z",                        "--no-renames", "--untracked-files=all",
        "--ignored=matching", "--ignore-submodules=none",
    }, 16 * 1024 * 1024);
    // The record exactly as git wrote it, modes and staged objects and
    // ignored directory names included, then the bytes behind it.
    h.field("status", status);
    for (try parseStatus(arena, status)) |entry| {
        // An ignored directory is a build cache or installed
        // dependencies. Its name is already in the status above, so
        // deleting it changes the key; its contents stay out.
        if (entry.kind == .ignored and std.mem.endsWith(u8, entry.path, "/")) continue;
        try f.atPath(h, entry.path, try std.fs.path.join(arena, &.{ root, entry.path }), entry.kind == .tracked);
    }

    // The index names every tracked file, staged state, sparse and
    // skip-worktree bits included, and it carries the stat cache git
    // just trusted for the files it called unchanged.
    const index = Io.Dir.cwd().statFile(io, lines[3], .{ .follow_symlinks = false }) catch return error.NoCache;
    if (index.kind != .file or index.size > max_index) return error.NoCache;
    h.field("path", "index");
    try f.contents(h, lines[3], index);
    try f.atPath(h, "info/exclude", lines[4], true);
    try f.atPath(h, "info/sparse-checkout", lines[5], true);
    try f.atPath(h, "shallow", try std.fs.path.join(arena, &.{ common, "shallow" }), true);
    // A merge halfway through is part of what a check sees.
    for ([_]Str{ "MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "REBASE_HEAD", "BISECT_LOG" }) |name|
        try f.atPath(h, name, try std.fs.path.join(arena, &.{ git_dir, name }), true);
    // Effective configuration and every ref: a build that stamps
    // itself from git describe, or a test that reads the user's name,
    // depends on both. Only the hash is ever kept, since either can
    // hold a token in a remote's address.
    h.field("config", try f.git(root, &.{ "config", "--list", "-z" }, 1024 * 1024));
    h.field("refs", try f.git(root, &.{ "for-each-ref", "--format=%(refname)%00%(objectname)%00%(*objectname)%00" }, 8 * 1024 * 1024));
    try f.inTime();

    var digest: [32]u8 = undefined;
    h.h.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

/// The user's cache, where the sandbox already points it at that
/// project's private temporary directory. A sandboxed check therefore
/// can't leave a pass for work outside the sandbox to trust.
fn cachePath(arena: Allocator, env: *const std.process.Environ.Map) !Str {
    if (env.get("XDG_CACHE_HOME")) |dir| if (std.fs.path.isAbsolute(dir))
        return std.fs.path.join(arena, &.{ dir, "sairen", "checks" });
    const home = env.get("HOME") orelse return error.NoCache;
    if (!std.fs.path.isAbsolute(home)) return error.NoCache;
    return std.fs.path.join(arena, &.{ home, ".cache", "sairen", "checks" });
}

fn openCache(io: Io, path: Str, create: bool) !?Io.Dir {
    const dir = if (create)
        Io.Dir.cwd().createDirPathOpen(io, path, .{
            .permissions = if (comptime platform.is_windows) .default_file else platform.withMode(0o700),
            .open_options = .{ .iterate = true, .follow_symlinks = false },
        }) catch return error.NoCache
    else
        Io.Dir.cwd().openDir(io, path, .{ .iterate = true, .follow_symlinks = false }) catch |err| {
            if (err == error.FileNotFound) return null;
            return error.NoCache;
        };
    // Made private, and kept that way: a directory other users can
    // write could hand this a pass nobody ran.
    const stat = dir.stat(io) catch {
        dir.close(io);
        return error.NoCache;
    };
    if (comptime platform.is_windows) {
        // Windows has no group or world bits to refuse.
        if (stat.kind != .directory) {
            dir.close(io);
            return error.NoCache;
        }
    } else {
        if (stat.kind != .directory or platform.modeBits(stat.permissions) & 0o077 != 0) {
            dir.close(io);
            return error.NoCache;
        }
    }
    return dir;
}

fn validKey(text: Str) bool {
    if (text.len != 64) return false;
    for (text) |c| if (!std.ascii.isDigit(c) and (c < 'a' or c > 'f')) return false;
    return true;
}

/// An entry is a version and the time of the pass, nothing else. Output
/// and arguments can hold secrets, so neither is ever written down.
fn hit(arena: Allocator, io: Io, dir: Io.Dir, name: Str) bool {
    const stat = dir.statFile(io, name, .{ .follow_symlinks = false }) catch return false;
    if (stat.kind != .file or stat.size > 64 or platform.modeBits(stat.permissions) & 0o077 != 0) return false;
    const text = dir.readFileAlloc(io, name, arena, .limited(64)) catch return false;
    var fields = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text, "\n"), ' ');
    if (!std.mem.eql(u8, fields.next() orelse return false, "1")) return false;
    const at = std.fmt.parseInt(i64, fields.next() orelse return false, 10) catch return false;
    if (fields.next() != null) return false;
    const age = Io.Clock.real.now(io).toMilliseconds() -| at;
    return age >= -std.time.ms_per_min and age <= keep_ms;
}

/// Yesterday's toolchain and dependencies aren't today's, and nothing
/// here can tell them apart, so a pass lasts a day and the directory
/// holds only so many. Concurrent agents race harmlessly: names are
/// keys, writes replace atomically, and a file another prune already
/// removed is the outcome this one wanted.
fn prune(arena: Allocator, io: Io, dir: Io.Dir) void {
    const Kept = struct { name: Str, mtime: i96 };
    var kept: std.ArrayList(Kept) = .empty;
    var it = dir.iterate();
    const now = Io.Clock.real.now(io).nanoseconds;
    while (it.next(io) catch null) |entry| {
        if (!validKey(entry.name) or entry.kind != .file) continue;
        const name = arena.dupe(u8, entry.name) catch return;
        const stat = dir.statFile(io, name, .{ .follow_symlinks = false }) catch continue;
        if (now - stat.mtime.nanoseconds > keep_ms * std.time.ns_per_ms)
            dir.deleteFile(io, name) catch {}
        else
            kept.append(arena, .{ .name = name, .mtime = stat.mtime.nanoseconds }) catch return;
    }
    if (kept.items.len <= max_entries) return;
    std.mem.sort(Kept, kept.items, {}, struct {
        fn less(_: void, a: Kept, b: Kept) bool {
            return a.mtime < b.mtime;
        }
    }.less);
    for (kept.items[0 .. kept.items.len - max_entries]) |old| dir.deleteFile(io, old.name) catch {};
}

fn fingerprint(arena: Allocator, io: Io, env: *const std.process.Environ.Map, cache: Str, args: []const Str) ![64]u8 {
    // args: the resolved executable, the umask, "--", then the command
    // exactly as the shell will run it.
    if (args.len < 4 or !std.mem.eql(u8, args[2], "--") or args[0].len == 0) return error.NoCache;
    var git_env = env.clone(arena) catch return error.NoCache;
    git_env.put("LC_ALL", "C") catch return error.NoCache;
    git_env.put("GIT_OPTIONAL_LOCKS", "0") catch return error.NoCache;
    git_env.put("GIT_TERMINAL_PROMPT", "0") catch return error.NoCache;
    git_env.put("GIT_NO_LAZY_FETCH", "1") catch return error.NoCache;
    var f: Fingerprint = .{
        .arena = arena,
        .io = io,
        .env = env,
        .git_env = git_env,
        .deadline = Io.Clock.awake.now(io).toMilliseconds() + budget_ms,
    };
    return key(&f, cache, args[0], args[1], args[3..]);
}

/// `check-cache lookup|store KEY|forget KEY ...`, for the shell alone.
/// A nonzero status is the whole error vocabulary, because the shell's
/// answer to every doubt is the same: run the real command.
pub fn run(arena: Allocator, io: Io, env: *const std.process.Environ.Map, out: *Io.Writer, args: []const Str) !u8 {
    return runInner(arena, io, env, out, args) catch 1;
}

fn runInner(arena: Allocator, io: Io, env: *const std.process.Environ.Map, out: *Io.Writer, args: []const Str) !u8 {
    if (args.len == 0) return error.NoCache;
    const cache = try cachePath(arena, env);
    if (std.mem.eql(u8, args[0], "lookup")) {
        const name = try fingerprint(arena, io, env, cache, args[1..]);
        // The bypass still fingerprints, so the run it forces can
        // refresh or drop the entry it didn't trust.
        const bypassed = if (env.get(bypass)) |value| value.len != 0 and !std.mem.eql(u8, value, "0") else false;
        var found = false;
        if (!bypassed) if (try openCache(io, cache, false)) |dir| {
            defer dir.close(io);
            found = hit(arena, io, dir, &name);
        };
        try out.print("{s} {s}\n", .{ if (found) "hit" else "miss", name });
        try out.flush();
        return 0;
    }
    if (args.len < 2 or !validKey(args[1])) return error.NoCache;
    if (std.mem.eql(u8, args[0], "forget")) {
        if (try openCache(io, cache, false)) |dir| {
            defer dir.close(io);
            dir.deleteFile(io, args[1]) catch {};
        }
        return 0;
    }
    if (!std.mem.eql(u8, args[0], "store")) return error.NoCache;
    // Fingerprinted again now the check has passed. A tree the check
    // itself changed, or one somebody edited while it ran, isn't the
    // tree that passed, so nothing is kept for it.
    const name = try fingerprint(arena, io, env, cache, args[2..]);
    if (!std.mem.eql(u8, &name, args[1])) return 1;
    const dir = (try openCache(io, cache, true)).?;
    defer dir.close(io);
    var tmp = dir.createFileAtomic(io, &name, .{ .replace = true, .permissions = if (comptime platform.is_windows) .default_file else platform.withMode(0o600) }) catch return error.NoCache;
    defer tmp.deinit(io);
    var buf: [64]u8 = undefined;
    try tmp.file.writeStreamingAll(io, try std.fmt.bufPrint(&buf, "1 {d}\n", .{Io.Clock.real.now(io).toMilliseconds()}));
    try tmp.replace(io);
    prune(arena, io, dir);
    return 0;
}

test "status records name files, and everything else is doubt" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const good = "1 .M N... 100644 100644 100755 abc abc sp ace\t.txt\x00? new.py\x00! out/\x00! ignored.txt\x00";
    const entries = try parseStatus(a, good);
    try t.expectEqual(4, entries.len);
    try t.expectEqualStrings("sp ace\t.txt", entries[0].path);
    try t.expectEqual(.untracked, entries[1].kind);
    try t.expectEqualStrings("out/", entries[2].path);
    try t.expectEqual(0, (try parseStatus(a, "")).len);
    // A conflict, a submodule, a nested repository, an escaping path
    // and a record nobody can finish reading.
    for ([_]Str{
        "u UU N... 100644 100644 100644 100644 a a a x\x00",
        "1 .M S.MU 160000 160000 160000 a a sub\x00",
        "? nested/\x00",
        "? ../outside\x00",
        "1 .M N...",
        "# branch.head main\x00",
    }) |bad| try t.expectError(error.NoCache, parseStatus(a, bad));
    try t.expect(validKey(&@as([64]u8, @splat('a'))));
    try t.expect(!validKey("../" ++ &@as([61]u8, @splat('0'))));
    try t.expect(within("/repo/sub", "/repo") and !within("/repo-2", "/repo"));
}
