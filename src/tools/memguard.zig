//! Tiered memory safeguards for harness-executed shell scripts, jobs, and servers.
//!
//! Bubblewrap isolates filesystems and namespaces, not RAM. This module puts
//! a cheap pre-spawn decision boundary in front of harness subprocesses:
//! - Tier 0 (`fast/pipeline.zig`): bounded in-process worker arena.
//! - Tier 1: direct bash + lazy /proc RSS watchdog for a strict allowlist of
//!   known-lightweight commands (zero extra spawn cost).
//! - Tier 2: kernel-enforced cgroup v2 child under one lazily-created
//!   delegated session scope inside a shared `app-sairen.slice` aggregate
//!   ceiling (`memory.max`, `memory.swap.max=0`, `memory.oom.group=1`,
//!   `pids.max`), with automatic fallback to the lazy watchdog when cgroup v2
//!   delegation isn't available.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Env = std.process.Environ.Map;
const Str = []const u8;
const platform = @import("platform");
const posix = platform.posix;
const sandbox = @import("sandbox.zig");

const mib: u64 = 1024 * 1024;
const gib: u64 = 1024 * mib;
const min_limit_bytes: u64 = 256 * mib;
const default_fallback_bytes: u64 = 4 * gib;
const min_session_bytes: u64 = 512 * mib;
const default_pids_max: u64 = 2048;
const host_pressure_floor_bytes: u64 = 64 * mib;
const default_lsp_cap_bytes: u64 = 4 * gib;

const tier1_grace_ms: i64 = 250;
const tier1_interval_ms: i64 = 200;
const tier2_grace_ms: i64 = 100;
const tier2_interval_ms: i64 = 100;

/// Shared systemd user slice holding every sairen session scope, m.term
/// server/job, LSP server, and ACP bridge so concurrent sessions share one
/// aggregate memory ceiling while `cin` itself stays outside it.
pub const slice_name = "app-sairen.slice";

pub const Tier = enum { tier1, tier2 };

pub const Config = struct {
    enabled: bool = true,
    limit_bytes: ?u64 = null,
    total_limit_bytes: ?u64 = null,
    total_disabled: bool = false,
    pids_max: u64 = default_pids_max,
};

pub const Source = enum { cgroup, aggregate, watchdog, host_pressure };

pub const Outcome = struct {
    killed: bool = false,
    limit_bytes: u64 = 0,
    peak_bytes: u64 = 0,
    high_events: u64 = 0,
    source: Source = .cgroup,
};

/// Parse `off`/`0` (returns 0) or an integer with optional K/M/G/T[i]B suffix.
pub fn parseBytes(raw: Str) ?u64 {
    const text = std.mem.trim(u8, raw, " \t\r\n");
    if (text.len == 0) return null;
    if (std.ascii.eqlIgnoreCase(text, "off") or std.ascii.eqlIgnoreCase(text, "none")) return 0;
    var split: usize = 0;
    while (split < text.len and std.ascii.isDigit(text[split])) : (split += 1) {}
    if (split == 0) return null;
    const base = std.fmt.parseInt(u64, text[0..split], 10) catch return null;
    if (base == 0) return 0;
    const unit = std.mem.trim(u8, text[split..], " \t");
    const mult: u64 = if (unit.len == 0 or std.ascii.eqlIgnoreCase(unit, "b"))
        1
    else if (std.ascii.eqlIgnoreCase(unit, "k") or std.ascii.eqlIgnoreCase(unit, "kb") or std.ascii.eqlIgnoreCase(unit, "kib"))
        1024
    else if (std.ascii.eqlIgnoreCase(unit, "m") or std.ascii.eqlIgnoreCase(unit, "mb") or std.ascii.eqlIgnoreCase(unit, "mib"))
        mib
    else if (std.ascii.eqlIgnoreCase(unit, "g") or std.ascii.eqlIgnoreCase(unit, "gb") or std.ascii.eqlIgnoreCase(unit, "gib"))
        gib
    else if (std.ascii.eqlIgnoreCase(unit, "t") or std.ascii.eqlIgnoreCase(unit, "tb") or std.ascii.eqlIgnoreCase(unit, "tib"))
        1024 * gib
    else
        return null;
    return std.math.mul(u64, base, mult) catch std.math.maxInt(u64);
}

var process_env: ?*const Env = null;

/// Remember the process environment at startup (no libc required on Linux).
pub fn setProcessEnv(env: *const Env) void {
    process_env = env;
}

fn getEnv(env: ?*const Env, name: []const u8) ?Str {
    if (env) |map| {
        if (map.get(name)) |v| return v;
    }
    if (process_env) |map| {
        if (map.get(name)) |v| return v;
    }
    return null;
}

pub fn configFromEnv(env: ?*const Env) Config {
    if (getEnv(env, "SAIREN_MEMORY_GUARD")) |flag| {
        if (std.mem.eql(u8, flag, "0") or std.ascii.eqlIgnoreCase(flag, "off") or std.ascii.eqlIgnoreCase(flag, "false"))
            return .{ .enabled = false };
    }
    var cfg: Config = .{};
    if (getEnv(env, "SAIREN_MEMORY_LIMIT")) |raw| {
        if (parseBytes(raw)) |bytes| {
            if (bytes == 0) return .{ .enabled = false };
            cfg.limit_bytes = bytes;
        }
    }
    if (getEnv(env, "SAIREN_TOTAL_MEMORY_LIMIT")) |raw| {
        if (parseBytes(raw)) |bytes| {
            if (bytes == 0) {
                cfg.total_disabled = true;
            } else {
                cfg.total_limit_bytes = bytes;
            }
        }
    }
    return cfg;
}

pub fn defaultLimitBytes(io: Io) u64 {
    const info = platform.memInfo(io) orelse return default_fallback_bytes;
    const third_total = info.total_bytes / 3;
    const avail_share = if (info.available_bytes > 0) (info.available_bytes / 4) * 3 else third_total;
    return @max(min_limit_bytes, @min(third_total, avail_share));
}

pub fn defaultSessionBytes(io: Io) u64 {
    const info = platform.memInfo(io) orelse return 0;
    return @max(min_session_bytes, (info.total_bytes * 3) / 5);
}

pub fn defaultAggregateBytes(io: Io) u64 {
    const info = platform.memInfo(io) orelse return 0;
    return @max(min_session_bytes, (info.total_bytes * 7) / 10);
}

pub fn defaultLspLimitBytes(io: Io) u64 {
    return @min(defaultLimitBytes(io), default_lsp_cap_bytes);
}

pub fn hostReserveBytes(total_bytes: u64) u64 {
    return @min(4 * gib, @max(256 * mib, total_bytes / 8));
}

/// Fast, zero-allocation allowlist deciding whether a script is guaranteed
/// lightweight enough for the Tier 1 lazy watchdog, or warrants a
/// kernel-enforced cgroup v2 child (Tier 2).
///
/// Anything not explicitly allowlisted — compilers, runtimes, shells
/// (`bash`, `sh`, `timeout`), local scripts/binaries (`./...`, `/...`),
/// subshells, loops, background jobs, and verification/fan-out helpers
/// (`m.check`, `m.verify`, `m.agent`, `m.batch`, `m.term`) — goes to Tier 2.
pub fn classify(script: Str) Tier {
    if (script.len > 1024) return .tier2;
    if (hasBackgroundJob(script)) return .tier2;
    if (hasComplexSyntax(script)) return .tier2;

    var lines = std.mem.splitScalar(u8, script, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        // Split simple chained commands on ; && || | without full shell parsing.
        var parts = std.mem.tokenizeAny(u8, line, ";|&");
        while (parts.next()) |part| {
            var words = std.mem.tokenizeAny(u8, part, " \t");
            var cmd: ?Str = null;
            while (words.next()) |word| {
                if (std.mem.findScalar(u8, word, '=') != null and !std.mem.startsWith(u8, word, "-")) continue;
                if (isLightPrefix(word)) continue;
                cmd = word;
                break;
            }
            const name = cmd orelse continue;
            // Any explicit path (`./script`, `/usr/bin/cargo`, `tools/build.py`) runs in Tier 2.
            if (std.mem.findScalar(u8, name, '/') != null) return .tier2;
            const clean = std.mem.trim(u8, name, "\"'");
            if (std.mem.eql(u8, clean, "git")) {
                if (!isLightGit(&words)) return .tier2;
                continue;
            }
            if (!isLightCommand(clean)) return .tier2;
        }
    }
    return .tier1;
}

fn hasComplexSyntax(script: Str) bool {
    if (std.mem.find(u8, script, "$(") != null) return true;
    if (std.mem.find(u8, script, "<<") != null) return true;
    for (script) |c| {
        switch (c) {
            '`', '(', ')', '{', '}' => return true,
            else => {},
        }
    }
    return false;
}

fn isLightPrefix(word: Str) bool {
    const prefixes = [_]Str{ "command", "time", "nice", "ionice" };
    for (prefixes) |p| if (std.mem.eql(u8, word, p)) return true;
    return false;
}

fn isLightGit(words: *std.mem.TokenIterator(u8, .any)) bool {
    while (words.next()) |w| {
        if (std.mem.eql(u8, w, "-C") or std.mem.eql(u8, w, "-c") or std.mem.eql(u8, w, "--git-dir") or std.mem.eql(u8, w, "--work-tree")) {
            _ = words.next();
            continue;
        }
        if (std.mem.startsWith(u8, w, "-")) continue;
        const sub = std.mem.trim(u8, w, "\"'");
        const allowed = [_]Str{
            "status",      "diff",         "log",          "show",         "branch",
            "rev-parse",   "ls-files",     "ls-tree",      "symbolic-ref", "describe",
            "shortlog",    "blame",        "grep",         "tag",          "remote",
            "config",      "add",          "rm",           "mv",           "commit",
            "checkout",    "switch",       "restore",      "stash",        "reset",
            "merge-base",  "rev-list",     "cat-file",     "check-ignore", "worktree",
            "for-each-ref","name-rev",
        };
        for (allowed) |ok| if (std.mem.eql(u8, sub, ok)) return true;
        return false;
    }
    return true;
}

fn isLightCommand(name: Str) bool {
    const light = [_]Str{
        // Shell builtins & trivial file/text utilities
        "echo",         "printf",       "true",         "false",        ":",
        "pwd",          "cd",           "export",       "unset",        "test",
        "[",            "[[",           "ls",           "cat",          "head",
        "tail",         "wc",           "stat",         "readlink",     "realpath",
        "basename",     "dirname",      "mkdir",        "rmdir",        "rm",
        "mv",           "cp",           "touch",        "chmod",        "ln",
        "mktemp",       "date",         "id",           "whoami",       "uname",
        "hostname",     "printenv",     "which",        "type",         "grep",
        "egrep",        "fgrep",        "rg",           "sed",          "cut",
        "tr",           "sort",         "uniq",         "diff",         "comm",
        "cmp",          "tee",          "seq",          "nl",           "fold",
        "fmt",          "column",       "rev",          "paste",        "join",
        "md5sum",       "sha256sum",    "b2sum",        "base64",       "jq",
        "sleep",        "kill",         "ps",           "pgrep",        "free",
        "df",           "du",           "uptime",
        // Lightweight sairen helpers (never compilers, builds, fan-out, or servers)
        "m.read",       "m.write",      "m.edit",       "m.patch",      "m.patch_file",
        "m.replace",    "m.grep",       "m.find",       "m.ls",         "m.todo",
        "m.ask",        "m.secret",     "m.inbox",      "m.goal",       "m.plan",
        "m.decide",     "m.tradeoff",   "m.pin",        "m.browser",
    };
    for (light) |cmd| if (std.mem.eql(u8, name, cmd)) return true;
    return false;
}

fn hasBackgroundJob(script: Str) bool {
    for (script, 0..) |c, i| {
        if (c != '&') continue;
        if (i != 0 and std.mem.findScalar(u8, "&<>", script[i - 1]) != null) continue;
        if (i + 1 < script.len and std.mem.findScalar(u8, "&>", script[i + 1]) != null) continue;
        return true;
    }
    return false;
}

// -- Session delegated cgroup v2 scope & shared slice -------------------------

var lock: std.atomic.Value(bool) = .init(false);
var session_ready: bool = false;
var session_failed: bool = false;
var slice_configured: bool = false;
var session_scope_buf: [std.fs.max_path_bytes]u8 = undefined;
var session_scope_len: usize = 0;
var anchor_child: ?std.process.Child = null;
var cmd_seq: std.atomic.Value(u64) = .init(0);

fn acquireLock() void {
    while (lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
        std.atomic.spinLoopHint();
    }
}

fn releaseLock() void {
    lock.store(false, .release);
}

fn ensureSessionScope(io: Io, env: ?*const Env) ?Str {
    if (platform.is_macos or platform.is_windows or builtin.is_test) return null;
    acquireLock();
    defer releaseLock();
    if (session_ready) return session_scope_buf[0..session_scope_len];
    if (session_failed) return null;

    if (startAnchor(io, env, &session_scope_buf)) |len| {
        session_scope_len = len;
        session_ready = true;
        const scope = session_scope_buf[0..session_scope_len];
        configureSliceLocked(io, env, std.fs.path.dirname(scope));
        return scope;
    }
    session_failed = true;
    return null;
}

/// Ensure the shared `app-sairen.slice` aggregate cap is configured.
pub fn ensureSlice(io: Io, env: ?*const Env) void {
    if (platform.is_macos or builtin.is_test) return;
    acquireLock();
    defer releaseLock();
    configureSliceLocked(io, env, null);
}

fn configureSliceLocked(io: Io, env: ?*const Env, slice_dir: ?Str) void {
    const cfg = configFromEnv(env);
    if (!cfg.enabled or cfg.total_disabled) return;
    if (slice_configured and cfg.total_limit_bytes == null) return;

    const default_cap = defaultAggregateBytes(io);
    const target_cap = cfg.total_limit_bytes orelse blk: {
        if (default_cap == 0) return;
        break :blk if (cfg.limit_bytes) |lim| @max(default_cap, lim) else default_cap;
    };
    if (target_cap == 0) return;

    // Fast path: if the slice already has a finite memory.max and the user did
    // not pass an explicit SAIREN_TOTAL_MEMORY_LIMIT override, avoid spawning
    // systemctl on every new session.
    if (cfg.total_limit_bytes == null) {
        if (slice_dir) |dir| {
            var path_buf: [std.fs.max_path_bytes]u8 = undefined;
            var file_buf: [64]u8 = undefined;
            if (std.fmt.bufPrint(&path_buf, "{s}/memory.max", .{dir})) |p| {
                if (readSmallFile(io, p, &file_buf)) |cur| {
                    const trimmed = std.mem.trim(u8, cur, " \t\r\n");
                    if (trimmed.len > 0 and !std.mem.eql(u8, trimmed, "max")) {
                        if (std.fmt.parseInt(u64, trimmed, 10)) |existing| {
                            if (existing >= target_cap or cfg.limit_bytes == null) {
                                slice_configured = true;
                                return;
                            }
                        } else |_| {}
                    }
                }
            } else |_| {}
        }
    }

    const systemctl = findBinary(io, &.{ "/usr/bin/systemctl", "/bin/systemctl", "/run/current-system/sw/bin/systemctl" }) orelse return;
    var max_prop_buf: [48]u8 = undefined;
    const max_prop = std.fmt.bufPrint(&max_prop_buf, "MemoryMax={d}", .{target_cap}) catch return;
    var child = std.process.spawn(io, .{
        .argv = &.{
            systemctl,
            "--user",
            "set-property",
            "--runtime",
            slice_name,
            "MemoryAccounting=yes",
            "TasksAccounting=yes",
            max_prop,
            "MemorySwapMax=0",
        },
        .environ_map = env orelse process_env,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return;
    _ = child.wait(io) catch {};
    slice_configured = true;
}

fn userBusAvailable(io: Io, env: ?*const Env) bool {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = if (getEnv(env, "XDG_RUNTIME_DIR")) |runtime|
        std.fmt.bufPrint(&buf, "{s}/bus", .{runtime}) catch return false
    else
        std.fmt.bufPrint(&buf, "/run/user/{d}/bus", .{platform.linux.getuid()}) catch return false;
    Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

/// Wrap an independent long-lived daemon (such as `tmux -L sairen`) so it
/// starts in its own scope directly under `app-sairen.slice`, outside any
/// ephemeral `cmd-*` cgroup that gets killed when a script finishes.
pub fn wrapSliceArgv(arena: Allocator, io: Io, env: ?*const Env, argv: []const Str) ![]const Str {
    if (platform.is_macos or builtin.is_test or sandbox.inside(io) != null) return argv;
    const cfg = configFromEnv(env);
    if (!cfg.enabled or !userBusAvailable(io, env)) return argv;
    const systemd_run = findSystemdRun(io) orelse return argv;
    ensureSlice(io, env);
    var out: std.ArrayList(Str) = .empty;
    try out.appendSlice(arena, &.{
        systemd_run,
        "--user",
        "--scope",
        "--slice=" ++ slice_name,
        "-q",
        "-p",
        "MemoryAccounting=yes",
        "-p",
        "TasksAccounting=yes",
        "--",
    });
    try out.appendSlice(arena, argv);
    return out.items;
}

fn findBinary(io: Io, paths: []const Str) ?Str {
    for (paths) |p| {
        Io.Dir.cwd().access(io, p, .{ .execute = true }) catch continue;
        return p;
    }
    return null;
}

fn findSystemdRun(io: Io) ?Str {
    return findBinary(io, &.{ "/usr/bin/systemd-run", "/bin/systemd-run", "/run/current-system/sw/bin/systemd-run" });
}

fn startAnchor(io: Io, env: ?*const Env, out_buf: []u8) ?usize {
    const systemd_run = findSystemdRun(io) orelse return null;
    const cfg = configFromEnv(env);
    const default_sess = defaultSessionBytes(io);
    const session_cap = if (cfg.limit_bytes) |lim| @max(default_sess, lim) else default_sess;
    var cap_buf: [32]u8 = undefined;
    const cap_arg = std.fmt.bufPrint(&cap_buf, "{d}", .{session_cap}) catch "0";
    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    const exe_path = platform.exePathBuf(&exe_buf) catch return null;
    var child = std.process.spawn(io, .{
        .argv = &.{
            systemd_run,
            "--user",
            "--scope",
            "--slice=" ++ slice_name,
            "-q",
            "-p",
            "Delegate=yes",
            "-p",
            "MemoryAccounting=yes",
            "-p",
            "TasksAccounting=yes",
            "--",
            exe_path,
            "--sairen-tool",
            "mem-anchor",
            cap_arg,
        },
        .environ_map = env orelse process_env,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    }) catch return null;

    if (child.stdin) |f| platform.setCloexec(platform.fdOfHandle(f.handle));
    if (child.stdout) |f| platform.setCloexec(platform.fdOfHandle(f.handle));

    const out = child.stdout orelse {
        child.kill(io);
        return null;
    };
    var buf: [std.fs.max_path_bytes + 64]u8 = undefined;
    var n_total: usize = 0;
    while (n_total < buf.len) {
        const n = platform.posix.read(platform.fdOfHandle(out.handle), buf[n_total..]) catch break;
        if (n == 0) break;
        n_total += n;
        if (std.mem.findScalar(u8, buf[0..n_total], '\n') != null) break;
    }
    out.close(io);
    child.stdout = null;

    const line = std.mem.trim(u8, buf[0..n_total], " \r\n");
    if (line.len == 0 or line.len > out_buf.len or !std.fs.path.isAbsolute(line)) {
        child.kill(io);
        return null;
    }
    @memcpy(out_buf[0..line.len], line);
    anchor_child = child;
    return line.len;
}

/// Tear down the session anchor scope when sairen exits. Closing stdin wakes
/// `mem-anchor`, which kills every child cgroup before exiting cleanly.
pub fn finishSession(io: Io) void {
    if (platform.is_macos or platform.is_windows) return;
    acquireLock();
    var child = anchor_child;
    anchor_child = null;
    session_ready = false;
    session_scope_len = 0;
    releaseLock();
    if (child) |*c| {
        if (c.stdin) |f| {
            f.close(io);
            c.stdin = null;
        }
        _ = c.wait(io) catch {};
    }
}

// -- Per-command and managed-service guard ------------------------------------

pub const Guard = struct {
    enabled: bool = false,
    tier: Tier = .tier1,
    limit_bytes: u64 = 0,
    pids_max: u64 = default_pids_max,
    oom_score_adj: ?i16 = 300,
    cgroup_path_buf: [std.fs.max_path_bytes]u8 = undefined,
    cgroup_path_len: usize = 0,
    next_poll_ms: i64 = 0,
    poll_interval_ms: i64 = tier1_interval_ms,
    peak_rss: u64 = 0,
    watchdog_killed: bool = false,
    kill_source: Source = .watchdog,

    pub fn cgroupDir(g: *const Guard) ?Str {
        return if (g.cgroup_path_len > 0) g.cgroup_path_buf[0..g.cgroup_path_len] else null;
    }

    pub fn needsPoll(g: *const Guard) bool {
        return g.enabled and g.cgroup_path_len == 0 and !g.watchdog_killed;
    }

    pub fn nextWaitMs(g: *const Guard, now_ms: i64) i32 {
        if (!g.needsPoll()) return std.math.maxInt(i32);
        const left = g.next_poll_ms - now_ms;
        if (left <= 0) return 0;
        return @intCast(@min(left, std.math.maxInt(i32)));
    }

    /// Wrap `argv` with `--sairen-tool mem-run <cgroup_dir>` when a kernel
    /// cgroup v2 child was allocated for this command.
    pub fn wrapArgv(g: *const Guard, arena: Allocator, argv: []const Str) ![]const Str {
        const dir = g.cgroupDir() orelse return argv;
        var out: std.ArrayList(Str) = .empty;
        if (g.oom_score_adj) |adj| {
            const flag = try std.fmt.allocPrint(arena, "--oom-adj={d}", .{adj});
            try out.appendSlice(arena, &.{ platform.ownExe(), "--sairen-tool", "mem-run", flag, dir });
        } else {
            try out.appendSlice(arena, &.{ platform.ownExe(), "--sairen-tool", "mem-run", dir });
        }
        try out.appendSlice(arena, argv);
        return out.items;
    }

    /// Kill the whole cgroup atomically when available (handles double-fork/setsid).
    pub fn killCgroup(g: *const Guard, io: Io) void {
        const dir = g.cgroupDir() orelse return;
        killCgroupDir(io, dir);
    }

    /// Lazy memory poll for commands without a dedicated cgroup child.
    /// Returns true if the caller should kill the child process tree now.
    pub fn pollTick(g: *Guard, io: Io, pid: i32, now_ms: i64) bool {
        if (!g.needsPoll()) return false;
        if (now_ms < g.next_poll_ms) return false;
        g.next_poll_ms = now_ms + g.poll_interval_ms;

        const rss = platform.processTreeRss(io, pid);
        if (rss > g.peak_rss) g.peak_rss = rss;
        if (g.limit_bytes > 0 and rss > g.limit_bytes) {
            g.watchdog_killed = true;
            g.kill_source = .watchdog;
            return true;
        }
        if (platform.memInfo(io)) |info| {
            if (info.available_bytes > 0 and info.available_bytes < hostReserveBytes(info.total_bytes) and rss > host_pressure_floor_bytes) {
                g.watchdog_killed = true;
                g.kill_source = .host_pressure;
                return true;
            }
        }
        return false;
    }

    /// Clean up the child cgroup and inspect whether memory enforcement killed it.
    pub fn finish(g: *Guard, io: Io) ?Outcome {
        if (g.cgroupDir()) |dir| {
            var path_buf: [std.fs.max_path_bytes]u8 = undefined;
            var file_buf: [4096]u8 = undefined;
            var ev: Events = .{};
            if (std.fmt.bufPrint(&path_buf, "{s}/memory.events", .{dir})) |ev_path| {
                if (readSmallFile(io, ev_path, &file_buf)) |text| {
                    ev = parseMemoryEvents(text);
                }
            } else |_| {}
            var peak: u64 = 0;
            if (std.fmt.bufPrint(&path_buf, "{s}/memory.peak", .{dir})) |pk_path| {
                if (readSmallFile(io, pk_path, &file_buf)) |text| {
                    peak = std.fmt.parseInt(u64, std.mem.trim(u8, text, " \r\n"), 10) catch 0;
                }
            } else |_| {}
            if (peak == 0) {
                if (std.fmt.bufPrint(&path_buf, "{s}/memory.current", .{dir})) |cur_path| {
                    if (readSmallFile(io, cur_path, &file_buf)) |text| {
                        peak = std.fmt.parseInt(u64, std.mem.trim(u8, text, " \r\n"), 10) catch 0;
                    }
                } else |_| {}
            }
            // Ensure no stray descendant keeps the cgroup busy, then remove it.
            removeCgroupDir(io, dir);
            g.cgroup_path_len = 0;
            if (ev.oom_kill > 0) return .{
                .killed = true,
                .limit_bytes = g.limit_bytes,
                .peak_bytes = peak,
                .high_events = ev.high,
                .source = if (ev.oom == 0) .aggregate else .cgroup,
            };
            return null;
        }
        if (g.watchdog_killed) return .{
            .killed = true,
            .limit_bytes = g.limit_bytes,
            .peak_bytes = g.peak_rss,
            .source = g.kill_source,
        };
        return null;
    }
};

pub fn begin(io: Io, env: ?*const Env, command: Str, now_ms: i64, tier_override: ?Tier) Guard {
    const cfg = configFromEnv(env);
    if (!cfg.enabled) return .{};
    const tier = tier_override orelse classify(command);
    const limit_bytes = cfg.limit_bytes orelse defaultLimitBytes(io);
    const grace: i64 = if (tier == .tier2) tier2_grace_ms else tier1_grace_ms;
    const interval: i64 = if (tier == .tier2) tier2_interval_ms else tier1_interval_ms;

    var g: Guard = .{
        .enabled = true,
        .tier = tier,
        .limit_bytes = limit_bytes,
        .pids_max = cfg.pids_max,
        .next_poll_ms = now_ms + grace,
        .poll_interval_ms = interval,
    };

    // Inside a nested sandbox, /sys is read-only; rely on parent cgroup + lazy poll.
    if (tier == .tier2 and !platform.is_macos and !platform.is_windows and sandbox.inside(io) == null) {
        allocateChildCgroup(io, env, &g, "cmd", true);
    }
    return g;
}

/// Allocate a dedicated cgroup v2 child for a long-lived session subprocess
/// (such as an LSP server or ACP bridge). `oom_group=false` lets the kernel
/// OOM-kill a runaway child compiler inside an ACP bridge without killing the
/// bridge process itself.
pub fn beginManaged(io: Io, env: ?*const Env, prefix: Str, limit_override: ?u64, oom_group: bool, oom_score_adj: ?i16) Guard {
    const cfg = configFromEnv(env);
    if (!cfg.enabled) return .{};
    const limit_bytes = cfg.limit_bytes orelse limit_override orelse defaultLimitBytes(io);
    var g: Guard = .{
        .enabled = true,
        .tier = .tier2,
        .limit_bytes = limit_bytes,
        .pids_max = cfg.pids_max,
        .oom_score_adj = oom_score_adj,
    };
    if (!platform.is_macos and sandbox.inside(io) == null) {
        allocateChildCgroup(io, env, &g, prefix, oom_group);
    }
    return g;
}

fn allocateChildCgroup(io: Io, env: ?*const Env, g: *Guard, prefix: Str, oom_group: bool) void {
    const scope = ensureSessionScope(io, env) orelse return;
    const seq = cmd_seq.fetchAdd(1, .monotonic) + 1;
    const path = std.fmt.bufPrint(&g.cgroup_path_buf, "{s}/{s}-{d}", .{ scope, prefix, seq }) catch return;
    if (createChildCgroup(io, path, g.limit_bytes, g.pids_max, oom_group)) {
        g.cgroup_path_len = path.len;
    }
}

/// Move a forked short-lived daemon (like the MCP broker) out of an ephemeral
/// `cmd-*` cgroup into a sibling `{prefix}-{pid}` cgroup under the same
/// delegated session scope so `cmd-*`'s `cgroup.kill` doesn't interrupt its
/// graceful shutdown while still capping its memory and reaping it on exit.
/// Returns the allocated sibling cgroup path (in `buf`) if moved.
pub fn detachFromCommandCgroup(io: Io, prefix: Str, buf: []u8) ?Str {
    if (platform.is_macos or builtin.is_test) return null;
    var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena_state.deinit();
    const cur = platform.selfCgroupPath(arena_state.allocator(), io) orelse return null;
    const base = std.fs.path.basename(cur);
    if (!std.mem.startsWith(u8, base, "cmd-")) return null;
    const scope = std.fs.path.dirname(cur) orelse return null;

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    var val_buf: [64]u8 = undefined;
    var limit_bytes: u64 = defaultLimitBytes(io);
    if (std.fmt.bufPrint(&path_buf, "{s}/memory.max", .{cur})) |p| {
        if (readSmallFile(io, p, &val_buf)) |text| {
            if (std.fmt.parseInt(u64, std.mem.trim(u8, text, " \t\r\n"), 10)) |v| limit_bytes = v else |_| {}
        }
    } else |_| {}
    var pids_max: u64 = default_pids_max;
    if (std.fmt.bufPrint(&path_buf, "{s}/pids.max", .{cur})) |p| {
        if (readSmallFile(io, p, &val_buf)) |text| {
            if (std.fmt.parseInt(u64, std.mem.trim(u8, text, " \t\r\n"), 10)) |v| pids_max = v else |_| {}
        }
    } else |_| {}

    const pid = platform.selfPid();
    const dest = std.fmt.bufPrint(buf, "{s}/{s}-{d}", .{ scope, prefix, pid }) catch return null;
    if (!createChildCgroup(io, dest, limit_bytes, pids_max, true)) return null;

    const procs = std.fmt.bufPrint(&path_buf, "{s}/cgroup.procs", .{dest}) catch {
        Io.Dir.cwd().deleteDir(io, dest) catch {};
        return null;
    };
    const pid_str = std.fmt.bufPrint(&val_buf, "{d}", .{pid}) catch {
        Io.Dir.cwd().deleteDir(io, dest) catch {};
        return null;
    };
    if (!writeSmallFileCheck(io, procs, pid_str)) {
        Io.Dir.cwd().deleteDir(io, dest) catch {};
        return null;
    }
    return dest;
}

/// Move back to the session's `anchor/` cgroup and remove a detached sibling
/// cgroup created by `detachFromCommandCgroup` right before the daemon exits.
pub fn cleanupDetachedCgroup(io: Io, dir: Str) void {
    if (platform.is_macos) return;
    const scope = std.fs.path.dirname(dir) orelse return;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    var pid_buf: [24]u8 = undefined;
    const anchor_procs = std.fmt.bufPrint(&path_buf, "{s}/anchor/cgroup.procs", .{scope}) catch return;
    const pid_str = std.fmt.bufPrint(&pid_buf, "{d}", .{platform.selfPid()}) catch return;
    if (writeSmallFileCheck(io, anchor_procs, pid_str)) {
        removeCgroupDir(io, dir);
    }
}

fn createChildCgroup(io: Io, dir: Str, limit_bytes: u64, pids_max: u64, oom_group: bool) bool {
    Io.Dir.cwd().createDir(io, dir, .default_dir) catch return false;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    var val_buf: [32]u8 = undefined;

    const max_path = std.fmt.bufPrint(&path_buf, "{s}/memory.max", .{dir}) catch {
        Io.Dir.cwd().deleteDir(io, dir) catch {};
        return false;
    };
    const max_val = std.fmt.bufPrint(&val_buf, "{d}", .{limit_bytes}) catch {
        Io.Dir.cwd().deleteDir(io, dir) catch {};
        return false;
    };
    if (!writeSmallFileCheck(io, max_path, max_val)) {
        Io.Dir.cwd().deleteDir(io, dir) catch {};
        return false;
    }

    // Do not set memory.high alongside memory.swap.max=0: anonymous allocations
    // cannot be swapped or reclaimed, so memory.high traps the process in D-state
    // reclaim throttling instead of letting memory.max trigger an immediate OOM kill.
    if (std.fmt.bufPrint(&path_buf, "{s}/memory.swap.max", .{dir})) |p| writeSmallFile(io, p, "0") else |_| {}
    if (std.fmt.bufPrint(&path_buf, "{s}/memory.oom.group", .{dir})) |p| writeSmallFile(io, p, if (oom_group) "1" else "0") else |_| {}
    if (std.fmt.bufPrint(&path_buf, "{s}/pids.max", .{dir})) |p| {
        if (std.fmt.bufPrint(&val_buf, "{d}", .{pids_max})) |v| writeSmallFile(io, p, v) else |_| {}
    } else |_| {}
    return true;
}

fn killCgroupDir(io: Io, dir: Str) void {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const kill_path = std.fmt.bufPrint(&path_buf, "{s}/cgroup.kill", .{dir}) catch return;
    writeSmallFile(io, kill_path, "1");
}

/// Kill any remaining tasks in `dir` and retry `rmdir` briefly because
/// `cgroup.kill` delivers SIGKILL asynchronously and immediate `rmdir` can
/// otherwise return EBUSY and leak the cgroup directory.
fn removeCgroupDir(io: Io, dir: Str) void {
    killCgroupDir(io, dir);
    Io.Dir.cwd().deleteDir(io, dir) catch {
        var attempt: usize = 0;
        while (attempt < 40) : (attempt += 1) {
            io.sleep(.fromMilliseconds(5), .awake) catch {};
            if (attempt % 8 == 7) killCgroupDir(io, dir);
            Io.Dir.cwd().deleteDir(io, dir) catch continue;
            return;
        }
        return;
    };
}

/// Kill and remove every non-`anchor` child cgroup inside `scope` when the
/// owning `cin` process exits, crashes, gets SIGKILL'd, or `/reload`s.
fn cleanupScope(io: Io, scope: Str) void {
    var scope_dir = Io.Dir.openDirAbsolute(io, scope, .{ .iterate = true }) catch return;
    defer scope_dir.close(io);

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    var pass: usize = 0;
    while (pass < 40) : (pass += 1) {
        var remaining: usize = 0;
        var it = scope_dir.iterate();
        while (it.next(io) catch null) |entry| {
            if (entry.kind != .directory) continue;
            if (std.mem.eql(u8, entry.name, "anchor")) continue;
            const child_path = std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ scope, entry.name }) catch continue;
            if (pass == 0 or pass % 8 == 0) killCgroupDir(io, child_path);
            Io.Dir.cwd().deleteDir(io, child_path) catch {
                remaining += 1;
            };
        }
        if (remaining == 0) return;
        io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
}

pub const Events = struct { oom: u64 = 0, oom_kill: u64 = 0, high: u64 = 0 };

pub fn parseMemoryEvents(text: Str) Events {
    var ev: Events = .{};
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.cutPrefix(u8, line, "oom ")) |v| {
            ev.oom = std.fmt.parseInt(u64, std.mem.trim(u8, v, " \r\t"), 10) catch 0;
        } else if (std.mem.cutPrefix(u8, line, "oom_kill ")) |v| {
            ev.oom_kill = std.fmt.parseInt(u64, std.mem.trim(u8, v, " \r\t"), 10) catch 0;
        } else if (std.mem.cutPrefix(u8, line, "high ")) |v| {
            ev.high = std.fmt.parseInt(u64, std.mem.trim(u8, v, " \r\t"), 10) catch 0;
        }
    }
    return ev;
}

pub fn formatFooter(arena: Allocator, outcome: Outcome) !Str {
    const peak_mib = outcome.peak_bytes / mib;
    const limit_mib = outcome.limit_bytes / mib;
    return switch (outcome.source) {
        .host_pressure => std.fmt.allocPrint(
            arena,
            "[killed: host memory low while command used {d} MiB; narrow the command or close other memory-heavy processes]",
            .{peak_mib},
        ),
        .aggregate => std.fmt.allocPrint(
            arena,
            "[killed: shared cinnamon memory ceiling exceeded (peak {d} MiB); reduce concurrent builds/sessions or raise SAIREN_TOTAL_MEMORY_LIMIT]",
            .{peak_mib},
        ),
        .cgroup, .watchdog => std.fmt.allocPrint(
            arena,
            "[killed: memory limit {d} MiB exceeded (peak {d} MiB); narrow the command, lower parallelism, or raise SAIREN_MEMORY_LIMIT]",
            .{ limit_mib, peak_mib },
        ),
    };
}

// -- `--sairen-tool mem-anchor` and `mem-run` -------------------------------

/// Long-lived helper inside a delegated `systemd-run --user --scope` unit.
/// Moves initial processes into `anchor/`, enables `+memory +pids` on the
/// parent scope, prints the scope path, waits until stdin closes, and then
/// kills and removes every child cgroup so crashes/SIGKILL never leak work.
pub fn runAnchor(arena: Allocator, io: Io, out: *Io.Writer, args: []const Str) !u8 {
    if (platform.is_macos or platform.is_windows) return 1;
    const scope = platform.selfCgroupPath(arena, io) orelse return 1;
    const anchor_dir = try std.fs.path.join(arena, &.{ scope, "anchor" });
    Io.Dir.cwd().createDir(io, anchor_dir, .default_dir) catch return 1;

    const procs_path = try std.fs.path.join(arena, &.{ scope, "cgroup.procs" });
    const anchor_procs = try std.fs.path.join(arena, &.{ anchor_dir, "cgroup.procs" });
    const subtree_path = try std.fs.path.join(arena, &.{ scope, "cgroup.subtree_control" });

    var enabled = false;
    var tries: usize = 0;
    while (tries < 20) : (tries += 1) {
        var pid_buf: [24]u8 = undefined;
        if (std.fmt.bufPrint(&pid_buf, "{d}", .{platform.selfPid()})) |s| writeSmallFile(io, anchor_procs, s) else |_| {}
        var file_buf: [4096]u8 = undefined;
        if (readAllSmall(arena, io, procs_path, &file_buf)) |text| {
            var it = std.mem.tokenizeAny(u8, text, " \t\r\n");
            while (it.next()) |pid_str| writeSmallFile(io, anchor_procs, pid_str);
        }
        if (writeSmallFileCheck(io, subtree_path, "+memory +pids")) {
            enabled = true;
            break;
        }
        io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    if (!enabled) return 1;

    if (args.len >= 1) {
        if (std.fmt.parseInt(u64, args[0], 10)) |session_max| {
            if (session_max > 0) {
                var val_buf: [32]u8 = undefined;
                if (std.fmt.bufPrint(&val_buf, "{d}", .{session_max})) |v| {
                    writeSmallFile(io, try std.fs.path.join(arena, &.{ scope, "memory.max" }), v);
                } else |_| {}
                writeSmallFile(io, try std.fs.path.join(arena, &.{ scope, "memory.swap.max" }), "0");
            }
        } else |_| {}
    }

    try out.print("{s}\n", .{scope});
    try out.flush();

    var buf: [64]u8 = undefined;
    while (true) {
        const n = platform.posix.read(0, &buf) catch break;
        if (n == 0) break;
    }
    cleanupScope(io, scope);
    return 0;
}

/// `--sairen-tool mem-run [--oom-adj=N] CGROUP_DIR ARGV...`: join the cgroup
/// (and optionally raise `oom_score_adj` so workloads die before anchors or
/// tmux) before exec.
pub fn runExec(io: Io, err: *Io.Writer, args: []const Str) !u8 {
    if (platform.is_macos or platform.is_windows) return 126;
    var idx: usize = 0;
    var oom_adj: ?Str = null;
    if (args.len > 0) {
        if (std.mem.cutPrefix(u8, args[0], "--oom-adj=")) |v| {
            oom_adj = v;
            idx = 1;
        }
    }
    if (args.len < idx + 2) return 126;
    const dir = args[idx];
    const argv = args[idx + 1 ..];

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    var pid_buf: [24]u8 = undefined;
    const procs = std.fmt.bufPrint(&path_buf, "{s}/cgroup.procs", .{dir}) catch return 126;
    const pid_str = std.fmt.bufPrint(&pid_buf, "{d}", .{platform.selfPid()}) catch return 126;
    if (!writeSmallFileCheck(io, procs, pid_str)) {
        try err.print("[memguard: failed to join cgroup {s}]\n", .{dir});
        try err.flush();
        return 126;
    }
    if (oom_adj) |adj| {
        platform.setOomScoreAdj(io, adj);
    }
    const failed = std.process.replace(io, .{ .argv = argv });
    try err.print("[memguard: exec failed: {s}]\n", .{@errorName(failed)});
    try err.flush();
    return 126;
}

fn writeSmallFile(io: Io, path: Str, data: Str) void {
    _ = writeSmallFileCheck(io, path, data);
}

fn writeSmallFileCheck(io: Io, path: Str, data: Str) bool {
    const file = Io.Dir.cwd().openFile(io, path, .{ .mode = .write_only }) catch return false;
    defer file.close(io);
    file.writeStreamingAll(io, data) catch return false;
    return true;
}

fn readSmallFile(io: Io, path: Str, buf: []u8) ?Str {
    const file = Io.Dir.cwd().openFile(io, path, .{}) catch return null;
    defer file.close(io);
    var reader = file.readerStreaming(io, buf);
    return reader.interface.peekGreedy(1) catch null;
}

fn readAllSmall(arena: Allocator, io: Io, path: Str, buf: []u8) ?Str {
    const file = Io.Dir.cwd().openFile(io, path, .{}) catch return null;
    defer file.close(io);
    var reader = file.readerStreaming(io, buf);
    return reader.interface.allocRemaining(arena, .limited(64 * 1024)) catch null;
}

// -- Tests --------------------------------------------------------------------

test "parseBytes handles suffixes and disable values" {
    try std.testing.expectEqual(@as(?u64, 0), parseBytes("0"));
    try std.testing.expectEqual(@as(?u64, 0), parseBytes("off"));
    try std.testing.expectEqual(@as(?u64, 0), parseBytes("NONE"));
    try std.testing.expectEqual(@as(?u64, 1024), parseBytes("1024"));
    try std.testing.expectEqual(@as(?u64, 512 * mib), parseBytes("512M"));
    try std.testing.expectEqual(@as(?u64, 512 * mib), parseBytes("512 MiB"));
    try std.testing.expectEqual(@as(?u64, 4 * gib), parseBytes("4g"));
    try std.testing.expectEqual(@as(?u64, 4 * gib), parseBytes("4GB"));
    try std.testing.expectEqual(@as(?u64, null), parseBytes(""));
    try std.testing.expectEqual(@as(?u64, null), parseBytes("abc"));
    try std.testing.expectEqual(@as(?u64, null), parseBytes("4X"));
}

test "classify uses strict allowlist so wrappers and unknown binaries go to Tier 2" {
    // Allowlisted lightweight commands stay Tier 1
    try std.testing.expectEqual(Tier.tier1, classify("git status --short"));
    try std.testing.expectEqual(Tier.tier1, classify("git -C repo diff HEAD~1"));
    try std.testing.expectEqual(Tier.tier1, classify("ls -la src/tools"));
    try std.testing.expectEqual(Tier.tier1, classify("echo hello && pwd"));
    try std.testing.expectEqual(Tier.tier1, classify("FOO=1 rg pattern src"));
    try std.testing.expectEqual(Tier.tier1, classify("m.read src/main.zig 1 40"));

    // Compilers, runtimes, shells, local scripts, wrappers, and verification helpers go to Tier 2
    try std.testing.expectEqual(Tier.tier2, classify("zig build test"));
    try std.testing.expectEqual(Tier.tier2, classify("FOO=1 /usr/bin/cargo test --workspace"));
    try std.testing.expectEqual(Tier.tier2, classify("git status && npm run build"));
    try std.testing.expectEqual(Tier.tier2, classify("python3 -c 'print(1)'"));
    try std.testing.expectEqual(Tier.tier2, classify("rg foo | xargs rm"));
    try std.testing.expectEqual(Tier.tier2, classify("for f in *.txt; do echo $f; done"));
    try std.testing.expectEqual(Tier.tier2, classify("sleep 1 & wait"));
    try std.testing.expectEqual(Tier.tier2, classify("m.agent 'check tests'"));
    try std.testing.expectEqual(Tier.tier2, classify("command -v node && node app.js"));
    try std.testing.expectEqual(Tier.tier2, classify("bash /tmp/build.sh"));
    try std.testing.expectEqual(Tier.tier2, classify("./tools/build.py bench"));
    try std.testing.expectEqual(Tier.tier2, classify("timeout 400 ./run-tests"));
    try std.testing.expectEqual(Tier.tier2, classify("m.check --fast"));
    try std.testing.expectEqual(Tier.tier2, classify("m.verify check zig build test"));
    try std.testing.expectEqual(Tier.tier2, classify("m.term job bld zig build"));
    try std.testing.expectEqual(Tier.tier2, classify("git clone https://example.com/repo.git"));
    try std.testing.expectEqual(Tier.tier2, classify("echo $(zig version)"));
}

test "parseMemoryEvents and formatFooter report per-command, aggregate, and host kills" {
    const ev = parseMemoryEvents("low 0\nhigh 12\nmax 3\noom 1\noom_kill 2\n");
    try std.testing.expectEqual(@as(u64, 1), ev.oom);
    try std.testing.expectEqual(@as(u64, 2), ev.oom_kill);
    try std.testing.expectEqual(@as(u64, 12), ev.high);

    const a = std.testing.allocator;
    const msg = try formatFooter(a, .{
        .killed = true,
        .limit_bytes = 512 * mib,
        .peak_bytes = 515 * mib,
        .source = .cgroup,
    });
    defer a.free(msg);
    try std.testing.expect(std.mem.find(u8, msg, "512 MiB") != null);
    try std.testing.expect(std.mem.find(u8, msg, "515 MiB") != null);
    try std.testing.expect(std.mem.find(u8, msg, "SAIREN_MEMORY_LIMIT") != null);

    const agg = try formatFooter(a, .{
        .killed = true,
        .peak_bytes = 4096 * mib,
        .source = .aggregate,
    });
    defer a.free(agg);
    try std.testing.expect(std.mem.find(u8, agg, "shared cinnamon memory ceiling") != null);
    try std.testing.expect(std.mem.find(u8, agg, "SAIREN_TOTAL_MEMORY_LIMIT") != null);

    const hp = try formatFooter(a, .{
        .killed = true,
        .peak_bytes = 900 * mib,
        .source = .host_pressure,
    });
    defer a.free(hp);
    try std.testing.expect(std.mem.find(u8, hp, "host memory low") != null);
}

test "hostReserveBytes scales sensibly on large hosts" {
    try std.testing.expectEqual(@as(u64, 256 * mib), hostReserveBytes(1 * gib));
    try std.testing.expectEqual(@as(u64, 1 * gib), hostReserveBytes(8 * gib));
    try std.testing.expectEqual(@as(u64, 4 * gib), hostReserveBytes(64 * gib));
}

test "watchdog polls don't grow the process" {
    if (platform.is_macos or platform.is_windows) return error.SkipZigTest;
    const mapped = struct {
        fn bytes() !u64 {
            var buf: [128]u8 = undefined;
            const text = try Io.Dir.cwd().readFile(std.testing.io, "/proc/self/statm", &buf);
            const pages = text[0 .. std.mem.findScalar(u8, text, ' ') orelse text.len];
            return try std.fmt.parseInt(u64, pages, 10) * std.heap.pageSize();
        }
    }.bytes;
    var g: Guard = .{ .enabled = true, .poll_interval_ms = 1 };
    const pid = platform.selfPid();
    const before = try mapped();
    for (0..200) |now| _ = g.pollTick(std.testing.io, pid, @intCast(now));
    try std.testing.expect(g.peak_rss > 0);
    try std.testing.expect(try mapped() -| before < 16 * mib);
}
