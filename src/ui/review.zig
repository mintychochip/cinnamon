//! `/review`: what subagents left in layers of their own, read as a diff and
//! taken over hunk by hunk.
//!
//! The layers are read and merged by `vfs_review.bash` in a child, because
//! only a mounted layer shows its deletions, and a large one takes a while.
//! Paths and lines come from a subagent, so they're cleaned before drawing.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Env = std.process.Environ.Map;
const testing = std.testing;

const platform = @import("platform");
const linux = platform.linux;
const posix = platform.posix;
const tui = @import("tui");

const Job = @import("../config/settings_job.zig").Job;
const sandbox = @import("../tools/sandbox.zig");
const vfs = @import("../tools/vfs.zig");
const line_diff = @import("line_diff.zig");
const Row = @import("undo.zig").Row;
const theme = @import("theme.zig");

const Str = []const u8;

const max_reading = 4;
const max_named = 200;
const max_listed = 30;
const poll_ms = 50;
/// The program stops by itself before this. When it doesn't, it's asked to
/// finish the file it's on, and killed only after that.
const apply_limit_ms = 120_000;
const stop_limit_ms = 10_000;
const pan_cols = 16;
const wheel_rows = 3;

const dim: tui.Style = .{ .dim = true };
const accent: tui.Style = .{ .fg = .cyan, .bold = true };
const border: tui.Style = .{ .fg = tui.colors.accent };

const Choice = enum { open, yes, no };

const Hunk = struct {
    /// 'o' can be taken, 'a' is in the project already, 'c' conflicts there,
    /// 'v' can only be viewed.
    state: u8,
    old: usize,
    new: usize,
    count: usize,
    lines: Str = "",
    hidden: usize = 0,
    choice: Choice = .open,
};

const File = struct {
    path: Str = "",
    status: u8,
    /// 'h' by hunk, 'w' only as a whole, 'n' not at all.
    cap: u8,
    token: Str,
    note: Str = "",
    mode: Str = "",
    /// Why `/undo` won't take it back.
    lost: Str = "",
    hunks: []Hunk = &.{},
    choice: Choice = .open,

    fn verb(f: File) Str {
        return switch (f.status) {
            'A' => "added",
            'D' => "deleted",
            else => "changed",
        };
    }

    fn style(f: File) tui.Style {
        return .{ .fg = switch (f.status) {
            'A' => .green,
            'D' => .red,
            else => .yellow,
        } };
    }

    const Tally = struct { yes: usize = 0, no: usize = 0, open: usize = 0, blocked: usize = 0 };

    /// Counted in what can be decided one by one.
    fn tally(f: File) Tally {
        var t: Tally = .{};
        if (f.cap == 'n') return t;
        if (f.cap == 'w') switch (f.choice) {
            .open => t.open = 1,
            .yes => t.yes = 1,
            .no => t.no = 1,
        } else for (f.hunks) |h| switch (h.state) {
            'o' => switch (h.choice) {
                .open => t.open += 1,
                .yes => t.yes += 1,
                .no => t.no += 1,
            },
            'c' => t.blocked += 1,
            else => {},
        };
        return t;
    }
};

const Contents = struct {
    files: []File = &.{},
    ignored: Str = "0",
    done: Str = "0",
    more: Str = "0",
    /// Versions of the user's own files that a review set aside.
    kept: []Str = &.{},
    /// What else an interrupted one may have left.
    warnings: []Str = &.{},
};

/// Records are a letter and a value, separated by NUL. The last is an 'E',
/// without which something is missing.
fn parse(a: Allocator, text: Str) !Contents {
    var out: Contents = .{};
    var files: std.ArrayList(File) = .empty;
    var hunks: std.ArrayList(Hunk) = .empty;
    var kept: std.ArrayList(Str) = .empty;
    var warnings: std.ArrayList(Str) = .empty;
    var whole = false;
    var it = std.mem.splitScalar(u8, text, 0);
    while (it.next()) |record| {
        if (record.len == 0) continue;
        const value = record[1..];
        const file = if (files.items.len > 0) &files.items[files.items.len - 1] else null;
        switch (record[0]) {
            'F' => {
                if (file) |f| f.hunks = try hunks.toOwnedSlice(a);
                if (value.len < 3) return error.Malformed;
                try files.append(a, .{ .status = value[0], .cap = value[1], .token = value[2..] });
            },
            'p' => (file orelse return error.Malformed).path = value,
            'n' => (file orelse return error.Malformed).note = value,
            'm' => (file orelse return error.Malformed).mode = value,
            'u' => (file orelse return error.Malformed).lost = value,
            'H' => {
                if (value.len < 2) return error.Malformed;
                var n: [4]usize = undefined;
                var words = std.mem.splitScalar(u8, value[1..], ' ');
                for (&n) |*x| x.* = std.fmt.parseInt(usize, words.next() orelse return error.Malformed, 10) catch return error.Malformed;
                try hunks.append(a, .{ .state = value[0], .old = n[0], .new = n[2], .count = if (n[3] == 0) n[1] else n[3] });
            },
            'L', 't' => {
                if (hunks.items.len == 0) return error.Malformed;
                const h = &hunks.items[hunks.items.len - 1];
                if (record[0] == 'L') h.lines = value else h.hidden = std.fmt.parseInt(usize, value, 10) catch return error.Malformed;
            },
            'K' => try kept.append(a, value),
            'W' => try warnings.append(a, value),
            'I' => out.ignored = value,
            'D' => out.done = value,
            'X' => out.more = value,
            'E' => whole = true,
            else => return error.Malformed,
        }
    }
    if (!whole) return error.Malformed;
    if (files.items.len > 0) files.items[files.items.len - 1].hunks = try hunks.toOwnedSlice(a);
    out.files = files.items;
    out.kept = kept.items;
    out.warnings = warnings.items;
    return out;
}

const Checkpoint = struct {
    name: Str,
    created_ms: i64 = 0,
    current: bool = false,
};

const Info = struct {
    mode: Str = "",
    fork_of: Str = "",
    parent: Str = "",
    at: Str = "",
    upper: Str = "",
    base: Str = "",
    lowers: []Str = &.{},
    read_only: []Str = &.{},
    deny: []Str = &.{},
    checkpoints: []Checkpoint = &.{},
};

/// NUL-separated metadata records from `vfs-review ID info`, ending in 'E'.
fn parseInfo(a: Allocator, text: Str) !Info {
    var out: Info = .{};
    var lowers: std.ArrayList(Str) = .empty;
    var read_only: std.ArrayList(Str) = .empty;
    var deny: std.ArrayList(Str) = .empty;
    var checkpoints: std.ArrayList(Checkpoint) = .empty;
    var whole = false;
    var it = std.mem.splitScalar(u8, text, 0);
    while (it.next()) |record| {
        if (record.len == 0) continue;
        const value = record[1..];
        switch (record[0]) {
            'M' => out.mode = value,
            'F' => out.fork_of = value,
            'P' => out.parent = value,
            'A' => out.at = value,
            'U' => out.upper = value,
            'B' => out.base = value,
            'S' => try lowers.append(a, value),
            'R' => try read_only.append(a, value),
            'D' => try deny.append(a, value),
            'C' => {
                var words = std.mem.splitScalar(u8, value, ' ');
                const name = words.next() orelse return error.Malformed;
                if (name.len == 0) return error.Malformed;
                const ts = std.fmt.parseInt(i64, words.next() orelse return error.Malformed, 10) catch return error.Malformed;
                const cur = words.next() orelse return error.Malformed;
                if (!std.mem.eql(u8, cur, "0") and !std.mem.eql(u8, cur, "1")) return error.Malformed;
                try checkpoints.append(a, .{ .name = name, .created_ms = ts, .current = cur[0] == '1' });
            },
            'E' => whole = true,
            else => return error.Malformed,
        }
    }
    if (!whole) return error.Malformed;
    out.lowers = lowers.items;
    out.read_only = read_only.items;
    out.deny = deny.items;
    out.checkpoints = checkpoints.items;
    return out;
}

/// What was accepted, as `take` reads it.
fn request(a: Allocator, files: []const File) !Str {
    var out: std.ArrayList(u8) = .empty;
    for (files) |f| {
        const t = f.tally();
        if (t.yes == 0) continue;
        try out.print(a, "{s}\x00{s}\x00", .{ f.path, f.token });
        if (t.no + t.open + t.blocked == 0) try out.append(a, 'w') else {
            var first = true;
            for (f.hunks, 0..) |h, i| if (h.state == 'o' and h.choice == .yes) {
                try out.print(a, "{s}{d}", .{ if (first) "" else ",", i });
                first = false;
            };
        }
        try out.append(a, 0);
    }
    return out.items;
}

/// One line for the terminal: no control bytes, nothing that reorders or
/// hides text, and tabs as spaces when `tabs` says so.
fn clean(a: Allocator, text: Str, tabs: bool) !Str {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 0;
        const cp: ?u21 = if (len > 0 and i + len <= text.len) std.unicode.utf8Decode(text[i..][0..len]) catch null else null;
        if (cp == null) {
            try out.print(a, "\\x{x:0>2}", .{text[i]});
            i += 1;
            continue;
        }
        defer i += len;
        switch (cp.?) {
            '\t' => try out.appendSlice(a, if (tabs) "    " else "\\t"),
            '\n' => try out.appendSlice(a, "\\n"),
            // Common at the end of a line, and nothing to see there.
            '\r' => if (i + 1 < text.len or !tabs) try out.appendSlice(a, "\\r"),
            0...8, 0xb, 0xc, 0xe...0x1f, 0x7f...0x9f => try out.print(a, "\\x{x:0>2}", .{cp.?}),
            0xad, 0x61c, 0x200b, 0x200e, 0x200f, 0x2028...0x202e, 0x2060...0x206f, 0xfeff, 0xe0000...0xe007f => try out.print(a, "\\u{{{x}}}", .{cp.?}),
            else => try out.appendSlice(a, text[i..][0..len]),
        }
    }
    return out.items;
}

const Layer = struct {
    id: Str,
    owner: Str,
    created_ms: i64,
    snapshot: bool,
    fork: Str,
    parent: Str = "",
    policy: Str = "",
    at: Str = "start",
    checkpoints: usize = 1,
    lowers: usize = 0,
    state: enum { waiting, reading, ready, busy, failed, nested } = .waiting,
    /// Its files, or why it can't be read.
    text: Str = "",
    count: usize = 0,
};

fn policyTag(a: Allocator, rec: vfs.Record) !Str {
    const pol = rec.policy orelse return "";
    if (pol.read_only.len > 0 and pol.deny.len > 0) return std.fmt.allocPrint(a, "ro:{d} deny:{d}", .{ pol.read_only.len, pol.deny.len });
    if (pol.read_only.len > 0) return std.fmt.allocPrint(a, "ro:{d}", .{pol.read_only.len});
    if (pol.deny.len > 0) return std.fmt.allocPrint(a, "deny:{d}", .{pol.deny.len});
    return "";
}

fn policyTagCounts(a: Allocator, ro: usize, deny: usize) !Str {
    if (ro > 0 and deny > 0) return std.fmt.allocPrint(a, "ro:{d} deny:{d}", .{ ro, deny });
    if (ro > 0) return std.fmt.allocPrint(a, "ro:{d}", .{ro});
    if (deny > 0) return std.fmt.allocPrint(a, "deny:{d}", .{deny});
    return "";
}

fn layerMeta(a: Allocator, l: Layer) !Str {
    var buf: std.ArrayList(u8) = .empty;
    if (l.fork.len > 0) try buf.print(a, "fork:{s}", .{try clean(a, l.fork, false)});
    if (l.checkpoints > 1) {
        if (buf.items.len > 0) try buf.appendSlice(a, " · ");
        try buf.print(a, "{d} ckpt", .{l.checkpoints});
    }
    if (l.lowers > 0) {
        if (buf.items.len > 0) try buf.appendSlice(a, " · ");
        try buf.print(a, "stack:{d}", .{l.lowers});
    }
    if (l.policy.len > 0) {
        if (buf.items.len > 0) try buf.appendSlice(a, " · ");
        try buf.appendSlice(a, l.policy);
    }
    return buf.items;
}

/// Short display name for a frozen lower path like `/tmp/sairen-vfs.ID/upper.1`.
fn shortLower(path: Str) Str {
    return std.mem.cutPrefix(u8, path, "/tmp/" ++ vfs.prefix) orelse path;
}

const Line = struct {
    kind: enum { head, file, note, hunk, line, hidden },
    file: usize = 0,
    hunk: usize = 0,
    number: usize = 0,
    text: Str = "",
};

pub const Review = struct {
    placement: tui.Modal.Placement = .top,
    gpa: Allocator,
    io: Io,
    env: *const Env,
    /// This session's own ID, to say so.
    me: Str = "",
    open: bool = false,
    /// Left for the session loop, which applies it between turns.
    chosen: bool = false,
    /// Whether `/undo` works in this folder, to say so before applying.
    undoable: bool = true,

    screen: enum { list, files, confirm, destroy, info, rollback } = .list,
    info_from: enum { list, files } = .list,
    /// The list lasts while it's open, the rest until another layer is.
    arena: std.heap.ArenaAllocator,
    detail: std.heap.ArenaAllocator,
    info_arena: std.heap.ArenaAllocator,
    root: Str = "",
    now_ms: i64 = 0,
    layers: []Layer = &.{},
    selected: usize = 0,
    reading: [max_reading]?struct { job: Job, layer: usize } = @splat(null),
    /// The open layer's diff, info, checkpoint, rollback, or destruction.
    job: ?Job = null,
    job_kind: enum { none, list, destroy, info, checkpoint, rollback } = .none,
    job_arg: [64]u8 = undefined,
    job_arg_len: usize = 0,
    wanted: bool = false,
    contents: Contents = .{},
    info: Info = .{},
    info_loaded: bool = false,
    ckpt_selected: usize = 0,
    lines: []Line = &.{},
    cursor: usize = 0,
    view: tui.Viewport = .{},
    pan: usize = 0,
    /// Said in the footer until the next key.
    status: Str = "",
    status_buf: [512]u8 = undefined,
    /// Nothing can be decided in a window too small to show it.
    cramped: bool = false,
    rows: ?tui.View = null,

    pub fn init(gpa: Allocator, io: Io, env: *const Env) Review {
        return .{ .gpa = gpa, .io = io, .env = env, .arena = .init(gpa), .detail = .init(gpa), .info_arena = .init(gpa) };
    }

    pub fn deinit(r: *Review) void {
        r.stop();
        r.arena.deinit();
        r.detail.deinit();
        r.info_arena.deinit();
    }

    fn end(r: *Review, job: *Job) void {
        // Bash, Bubblewrap and Python with it, or the layer stays locked.
        if (comptime platform.is_windows) job.child.kill(r.io) else if (job.child.id) |pid| _ = linux.kill(-pid, .KILL);
        job.deinit(r.gpa, r.io);
    }

    fn stop(r: *Review) void {
        for (&r.reading) |*slot| {
            if (slot.*) |*s| r.end(&s.job);
            slot.* = null;
        }
        if (r.job) |*job| r.end(job);
        r.job = null;
        r.job_kind = .none;
        r.wanted = false;
    }

    pub fn close(r: *Review) void {
        r.stop();
        r.open = false;
    }

    // -- The list ---------------------------------------------------------

    /// Opens the list, or says why there's nothing to list.
    pub fn show(r: *Review, a: Allocator) ![]const Row {
        if (platform.is_macos or platform.is_windows) return message(a, "/review needs Linux (Bubblewrap and OverlayFS), so it's unavailable here. Subagents leave Git worktrees instead.");
        // A sandboxed command can give git here programs to run.
        if (sandbox.active != null) return message(a, "/review is off in the sandbox, because it runs git outside it. Open a session without --sandbox to review layers.");
        r.stop();
        r.chosen = false;
        r.status = "";
        r.selected = 0;
        r.screen = .list;
        r.find() catch |err| {
            if (err == error.OutOfMemory) return err;
            return message(a, try std.fmt.allocPrint(a, "The layers couldn't be listed ({t}).", .{err}));
        };
        if (r.layers.len == 0) return message(a, "No subagent layers to review for this project. One is kept when a subagent in a workspace of its own changes files.");
        r.open = true;
        try r.tick();
        return &.{};
    }

    /// The repository this session is in, as layers record it.
    fn project(r: *Review, a: Allocator) !Str {
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const cwd = try a.dupe(u8, buf[0..try std.process.currentPath(r.io, &buf)]);
        var dir: Str = cwd;
        while (true) {
            const git = try std.fs.path.join(a, &.{ dir, ".git" });
            if (Io.Dir.cwd().statFile(r.io, git, .{})) |_| return dir else |_| {}
            dir = std.fs.path.dirname(dir) orelse return cwd;
        }
    }

    fn find(r: *Review) !void {
        _ = r.arena.reset(.free_all);
        r.layers = &.{};
        const a = r.arena.allocator();
        r.root = try r.project(a);
        r.now_ms = Io.Clock.real.now(r.io).toMilliseconds();
        const inside = r.env.get("SAIREN_VFS_ID") orelse "";
        const tmp = try Io.Dir.openDirAbsolute(r.io, "/tmp", .{ .iterate = true, .follow_symlinks = false });
        defer tmp.close(r.io);
        var found: std.ArrayList(Layer) = .empty;
        var it = tmp.iterate();
        while (try it.next(r.io)) |entry| {
            if (!std.mem.startsWith(u8, entry.name, vfs.prefix)) continue;
            const rec = vfs.layer(a, r.io, tmp, try a.dupe(u8, entry.name[vfs.prefix.len..]), null) catch |err| {
                if (err == error.OutOfMemory) return err;
                continue;
            };
            if (!std.mem.eql(u8, rec.root, r.root)) continue;
            const nested = !std.mem.eql(u8, rec.parent, inside);
            try found.append(a, .{
                .id = rec.id,
                .owner = if (rec.owner.len == 0) "started by hand" else if (std.mem.eql(u8, rec.owner, r.me)) "from this session" else try std.fmt.allocPrint(a, "from {s}", .{try clean(a, rec.owner, false)}),
                .created_ms = rec.created_ms,
                .snapshot = rec.snapshot,
                .fork = if (rec.state) |st| st.fork_of else "",
                .parent = rec.parent,
                .policy = try policyTag(a, rec),
                .at = if (rec.state) |st| st.at else "start",
                .checkpoints = if (rec.state) |st| st.saves.len else 1,
                .lowers = if (rec.state) |st| st.lowers.len else 0,
                .state = if (nested) .nested else .waiting,
                .text = if (!nested) "" else if (rec.parent.len == 0) "made outside this layer; review it there" else try std.fmt.allocPrint(a, "made inside layer {s}; review it there", .{try clean(a, rec.parent, false)}),
            });
        }
        std.mem.sort(Layer, found.items, {}, struct {
            fn newer(_: void, x: Layer, y: Layer) bool {
                return if (x.created_ms != y.created_ms) x.created_ms > y.created_ms else std.mem.lessThan(u8, x.id, y.id);
            }
        }.newer);
        r.layers = found.items;
        r.selected = @min(r.selected, r.layers.len -| 1);
    }

    fn start(r: *Review, id: Str, what: Str) !Job {
        return Job.start(r.gpa, r.io, r.env, &.{ "--sairen-tool", "vfs-review", id, what });
    }

    fn startArg(r: *Review, id: Str, what: Str, arg: ?Str) !Job {
        if (arg) |val| return Job.start(r.gpa, r.io, r.env, &.{ "--sairen-tool", "vfs-review", id, what, val });
        return r.start(id, what);
    }

    /// Whether anything is on its way, which is when `tick` has to be called.
    pub fn polling(r: *const Review) bool {
        if (!r.open) return false;
        for (r.reading) |slot| if (slot != null) return true;
        return r.job != null or r.wanted;
    }

    fn tick(r: *Review) !void {
        for (&r.reading) |*slot| if (slot.*) |*s| {
            const ok = (s.job.poll(r.gpa, r.io) catch false) orelse continue;
            try r.summarize(&r.layers[s.layer], ok, &s.job);
            s.job.deinit(r.gpa, r.io);
            slot.* = null;
        };
        if (r.job) |*job| done: {
            const ok = (job.poll(r.gpa, r.io) catch false) orelse break :done;
            var finished = job.*;
            const kind = r.job_kind;
            r.job = null;
            r.job_kind = .none;
            defer finished.deinit(r.gpa, r.io);
            switch (kind) {
                .destroy => try r.destroyed(ok, &finished),
                .list => try r.loaded(ok, &finished),
                .info => try r.infoLoaded(ok, &finished),
                .checkpoint => try r.checkpointSaved(ok, &finished),
                .rollback => try r.rolledBack(ok, &finished),
                .none => {},
            }
        }
        if (r.wanted and !r.busyReading(r.selected)) {
            r.wanted = false;
            const id = r.layers[r.selected].id;
            const cmd: Str = switch (r.job_kind) {
                .destroy => "destroy",
                .list => "list",
                .info => "info",
                .checkpoint => "checkpoint",
                .rollback => "rollback",
                .none => return,
            };
            const arg: ?Str = if (r.job_kind == .rollback and r.job_arg_len > 0) r.job_arg[0..r.job_arg_len] else null;
            r.job = try r.startArg(id, cmd, arg);
            r.job.?.closeInput(r.io);
        }
        // Everything else can wait for what the user is looking at.
        if (r.job != null or r.wanted or r.screen != .list) return;
        for (&r.reading) |*slot| {
            if (slot.* != null) continue;
            for (r.layers, 0..) |*l, i| if (l.state == .waiting) {
                slot.* = .{ .job = try r.start(l.id, "summary"), .layer = i };
                slot.*.?.job.closeInput(r.io);
                l.state = .reading;
                break;
            };
        }
    }

    /// Only one process can have a layer.
    fn busyReading(r: *const Review, layer: usize) bool {
        for (r.reading) |slot| if (slot) |s| if (s.layer == layer) return true;
        return false;
    }

    fn fail(l: *Layer, a: Allocator, job: *const Job) !void {
        const why = std.mem.trim(u8, job.errors.items, " \n");
        const last = why[if (std.mem.findScalarLast(u8, why, '\n')) |n| n + 1 else 0..];
        l.state = if (std.mem.find(u8, why, "busy") != null) .busy else .failed;
        l.text = if (l.state == .busy) "in use by its subagent; it can be reviewed when that ends" else if (last.len == 0) "couldn't be read" else try clean(a, last, false);
    }

    fn summarize(r: *Review, l: *Layer, ok: bool, job: *const Job) !void {
        const a = r.arena.allocator();
        if (!ok) return fail(l, a, job);
        var scratch: std.heap.ArenaAllocator = .init(r.gpa);
        defer scratch.deinit();
        const c = parse(scratch.allocator(), job.output.items) catch return fail(l, a, job);
        l.state = .ready;
        l.count = c.files.len;
        var names: std.ArrayList(u8) = .empty;
        for (c.kept) |path| try names.print(a, "set aside {s} · ", .{try clean(scratch.allocator(), path, false)});
        for (c.warnings) |text| try names.print(a, "{s} · ", .{try clean(scratch.allocator(), text, false)});
        for (c.files, 0..) |f, i| {
            if (names.items.len > max_named) break;
            try names.print(a, "{s}{s}", .{ if (i > 0) ", " else "", try clean(scratch.allocator(), f.path, false) });
        }
        if (c.files.len == 0) try names.appendSlice(a, if (std.mem.eql(u8, c.done, "0")) "nothing but ignored files" else "everything is in the project already");
        l.text = names.items;
    }

    // -- One layer --------------------------------------------------------

    fn enter(r: *Review) !void {
        const l = r.layers[r.selected];
        switch (l.state) {
            .busy, .nested => return r.say("{s}", .{l.text}),
            else => {},
        }
        _ = r.detail.reset(.free_all);
        r.contents = .{};
        r.lines = &.{};
        r.cursor = 0;
        r.pan = 0;
        r.view = .{};
        r.screen = .files;
        r.job_kind = .list;
        r.wanted = true;
        try r.tick();
    }

    // -- Checkpoints & info -----------------------------------------------

    fn lastError(a: Allocator, job: *const Job, fallback: Str) !Str {
        const why = std.mem.trim(u8, job.errors.items, " \n");
        const last = why[if (std.mem.findScalarLast(u8, why, '\n')) |n| n + 1 else 0..];
        const stripped = std.mem.cutPrefix(u8, last, "m.vfs: ") orelse last;
        return if (stripped.len == 0) fallback else clean(a, stripped, false);
    }

    fn openInfo(r: *Review, from: @TypeOf(r.info_from)) !void {
        if (r.job) |*job| r.end(job);
        r.job = null;
        r.job_kind = .none;
        r.wanted = false;
        _ = r.info_arena.reset(.free_all);
        r.info = .{};
        r.info_loaded = false;
        r.ckpt_selected = 0;
        r.view = .{};
        r.info_from = from;
        r.screen = .info;
        r.job_kind = .info;
        r.wanted = true;
        try r.tick();
    }

    fn infoLoaded(r: *Review, ok: bool, job: *const Job) !void {
        const l = &r.layers[r.selected];
        const a = r.info_arena.allocator();
        if (ok) if (parseInfo(a, try a.dupe(u8, job.output.items))) |parsed| {
            r.info = parsed;
            r.info_loaded = true;
            r.ckpt_selected = 0;
            for (parsed.checkpoints, 0..) |cp, i| if (cp.current) {
                r.ckpt_selected = i;
                break;
            };
            const la = r.arena.allocator();
            l.fork = if (parsed.fork_of.len > 0) try la.dupe(u8, parsed.fork_of) else "";
            l.parent = if (parsed.parent.len > 0) try la.dupe(u8, parsed.parent) else "";
            l.at = if (parsed.at.len > 0) try la.dupe(u8, parsed.at) else "start";
            l.checkpoints = parsed.checkpoints.len;
            l.lowers = parsed.lowers.len;
            l.policy = try policyTagCounts(la, parsed.read_only.len, parsed.deny.len);
            return;
        } else |err| if (err == error.OutOfMemory) return err;
        var scratch: std.heap.ArenaAllocator = .init(r.gpa);
        defer scratch.deinit();
        const why = try lastError(scratch.allocator(), job, "couldn't read layer info");
        if (!r.info_loaded) r.screen = switch (r.info_from) {
            .list => .list,
            .files => .files,
        };
        r.say("{s}: {s}", .{ l.id, why });
    }

    fn saveCheckpoint(r: *Review) !void {
        if (r.job != null or r.wanted) return;
        const l = r.layers[r.selected];
        switch (l.state) {
            .busy => return r.say("It's in use, so a checkpoint can't be saved.", .{}),
            .nested => return r.say("{s}", .{l.text}),
            else => {},
        }
        r.job_arg_len = 0;
        r.job_kind = .checkpoint;
        r.wanted = true;
        try r.tick();
    }

    fn checkpointSaved(r: *Review, ok: bool, job: *const Job) !void {
        var scratch: std.heap.ArenaAllocator = .init(r.gpa);
        defer scratch.deinit();
        if (!ok) {
            const why = try lastError(scratch.allocator(), job, "couldn't save checkpoint");
            if (std.mem.find(u8, job.errors.items, "busy") != null or std.mem.find(u8, job.errors.items, "still used") != null)
                r.layers[r.selected].state = .busy;
            return r.say("Checkpoint failed: {s}", .{why});
        }
        const name = std.mem.trim(u8, job.output.items, " \r\n");
        r.say("Saved checkpoint {s}.", .{if (name.len > 0) try clean(scratch.allocator(), name, false) else "ok"});
        r.job_kind = .info;
        r.wanted = true;
    }

    fn confirmRollback(r: *Review) void {
        if (r.job != null or r.wanted) return;
        const l = r.layers[r.selected];
        switch (l.state) {
            .busy => return r.say("It's in use, so it can't be rolled back.", .{}),
            .nested => return r.say("{s}", .{l.text}),
            else => {},
        }
        if (!r.info_loaded or r.info.checkpoints.len == 0) return r.say("No checkpoints loaded yet.", .{});
        r.ckpt_selected = @min(r.ckpt_selected, r.info.checkpoints.len - 1);
        r.screen = .rollback;
        r.view = .{};
    }

    fn startRollback(r: *Review) !void {
        if (r.job != null or r.wanted or r.info.checkpoints.len == 0) return;
        const name = r.info.checkpoints[r.ckpt_selected].name;
        const n = @min(name.len, r.job_arg.len);
        @memcpy(r.job_arg[0..n], name[0..n]);
        r.job_arg_len = n;
        r.job_kind = .rollback;
        r.wanted = true;
        try r.tick();
    }

    fn rolledBack(r: *Review, ok: bool, job: *const Job) !void {
        var scratch: std.heap.ArenaAllocator = .init(r.gpa);
        defer scratch.deinit();
        r.screen = .info;
        r.view = .{};
        if (!ok) {
            const why = try lastError(scratch.allocator(), job, "couldn't roll back");
            if (std.mem.find(u8, job.errors.items, "busy") != null or std.mem.find(u8, job.errors.items, "still used") != null)
                r.layers[r.selected].state = .busy;
            return r.say("Rollback failed: {s}", .{why});
        }
        const target = if (r.job_arg_len > 0) r.job_arg[0..r.job_arg_len] else "checkpoint";
        r.say("Rolled back to {s}.", .{try clean(scratch.allocator(), target, false)});
        _ = r.detail.reset(.free_all);
        r.contents = .{};
        r.lines = &.{};
        r.info_from = .list;
        r.layers[r.selected].state = .waiting;
        r.layers[r.selected].text = "";
        r.job_kind = .info;
        r.wanted = true;
    }

    fn loaded(r: *Review, ok: bool, job: *const Job) !void {
        const l = &r.layers[r.selected];
        const a = r.detail.allocator();
        if (ok) if (parse(a, try a.dupe(u8, job.output.items))) |c| {
            r.contents = c;
            try r.lay();
            r.cursor = r.next(0, 1, true) orelse 0;
            return;
        } else |err| if (err == error.OutOfMemory) return err;
        try fail(l, r.arena.allocator(), job);
        r.screen = .list;
        r.say("{s}: {s}", .{ l.id, l.text });
    }

    /// Everything there is to scroll through, one entry for each row.
    fn lay(r: *Review) !void {
        const a = r.detail.allocator();
        var out: std.ArrayList(Line) = .empty;
        const c = &r.contents;
        for (c.kept) |path| try out.append(a, .{ .kind = .head, .text = try std.fmt.allocPrint(a, "Your version, set aside by a review: {s}", .{try clean(a, path, false)}) });
        for (c.warnings) |text| try out.append(a, .{ .kind = .head, .text = try clean(a, text, false) });
        if (!r.layers[r.selected].snapshot) for ([_]Str{
            "Live layer: it kept no copy of the files it started from.",
            "Only files proven unchanged since can be applied, the rest viewed,",
            "and applying part of a file gives up the rest of it here.",
        }) |text| try out.append(a, .{ .kind = .head, .text = text });
        for (c.files, 0..) |f, i| {
            try out.append(a, .{ .kind = .file, .file = i, .text = try clean(a, f.path, false) });
            if (f.cap == 'n') try out.append(a, .{ .kind = .note, .file = i, .text = try std.fmt.allocPrint(a, "view only: {s}", .{try clean(a, f.note, false)}) }) else {
                if (f.note.len > 0) try out.append(a, .{ .kind = .note, .file = i, .text = try clean(a, f.note, false) });
                if (f.cap == 'w' and (f.hunks.len == 0 or f.status != 'M')) try out.append(a, .{ .kind = .note, .file = i, .text = "whole file only" });
            }
            if (f.mode.len > 0) try out.append(a, .{ .kind = .note, .file = i, .text = try std.fmt.allocPrint(a, "permissions {s}{s}", .{ try clean(a, f.mode, false), if (f.cap == 'h') ", with the whole file" else "" }) });
            if (f.lost.len > 0) try out.append(a, .{ .kind = .note, .file = i, .text = try clean(a, f.lost, false) });
            for (f.hunks, 0..) |h, j| {
                if (f.cap == 'h' or f.cap == 'n' and f.status == 'M') try out.append(a, .{ .kind = .hunk, .file = i, .hunk = j, .number = h.new });
                var old = h.old;
                var new = h.new;
                var it = std.mem.splitScalar(u8, h.lines, '\n');
                if (h.lines.len > 0) while (it.next()) |text| {
                    const side: u8 = if (text.len > 0) text[0] else ' ';
                    try out.append(a, .{ .kind = .line, .file = i, .hunk = j, .number = if (side == '\\') 0 else if (side == '-') old else new, .text = text });
                    if (side == '-' or side == ' ') old += 1;
                    if (side == '+' or side == ' ') new += 1;
                };
                if (h.hidden > 0) try out.append(a, .{ .kind = .hidden, .file = i, .hunk = j, .number = h.hidden });
            }
        }
        const id = r.layers[r.selected].id;
        if (c.files.len == 0) try out.append(a, .{ .kind = .head, .text = "No changes left to review." });
        for ([_]struct { Str, Str }{
            .{ c.done, "already in the project" },
            .{ c.ignored, "ignored by Git" },
            .{ c.more, "past the limit" },
        }) |x| if (!std.mem.eql(u8, x[0], "0"))
            try out.append(a, .{ .kind = .head, .text = try std.fmt.allocPrint(a, "Not shown: {s} {s}. sairen-vfs diff {s}", .{ try clean(a, x[0], false), x[1], id }) });
        r.lines = out.items;
    }

    /// The closest row from `from` that something can be decided on.
    fn next(r: *const Review, from: usize, step: i2, same: bool) ?usize {
        var i = from;
        if (!same) i = if (step > 0) i + 1 else std.math.sub(usize, i, 1) catch return null;
        while (i < r.lines.len) {
            const l = r.lines[i];
            const f = r.contents.files;
            switch (l.kind) {
                .file => if (f[l.file].cap == 'w') return i,
                .hunk => if (f[l.file].hunks[l.hunk].state == 'o') return i,
                else => {},
            }
            i = if (step > 0) i + 1 else std.math.sub(usize, i, 1) catch return null;
        }
        return null;
    }

    fn decide(r: *Review, choice: ?Choice, whole: bool) void {
        if (r.cursor >= r.lines.len) return;
        const l = r.lines[r.cursor];
        if (l.kind == .head) return;
        const f = &r.contents.files[l.file];
        if (f.cap == 'n') return r.say("This file is view only; see the reason under its name.", .{});
        const t = f.tally();
        if (f.cap == 'w') {
            f.choice = choice orelse if (f.choice == .yes) .open else .yes;
        } else if (whole or l.kind == .file or l.kind == .note) {
            if (t.yes + t.no + t.open == 0) return r.say("Nothing in this file can be applied.", .{});
            const to = choice orelse if (t.no + t.open == 0) Choice.open else .yes;
            for (f.hunks) |*h| if (h.state == 'o') {
                h.choice = to;
            };
            if (to == .yes and t.blocked > 0) r.say("Without the {d} that conflict with the project.", .{t.blocked});
        } else {
            const h = &f.hunks[l.hunk];
            if (h.state == 'c') return r.say("This one conflicts with a change in the project.", .{});
            if (h.state == 'a') return r.say("This one is in the project already.", .{});
            h.choice = choice orelse if (h.choice == .yes) .open else .yes;
        }
        // On to the next, so a review can be y and n all the way down.
        if (choice == null) return;
        var at = r.cursor;
        while (r.next(at, 1, false)) |i| {
            at = i;
            if (r.lines[i].file != l.file or !(whole or l.kind == .file or l.kind == .note or f.cap == 'w')) {
                r.cursor = i;
                return r.follow();
            }
        }
    }

    fn follow(r: *Review) void {
        const v = &r.view;
        if (r.cursor < v.top) v.top = r.cursor;
        if (v.page > 0 and r.cursor >= v.end()) v.top = r.cursor - v.page + 1;
    }

    fn total(r: *const Review) struct { files: usize, all: File.Tally } {
        var files: usize = 0;
        var all: File.Tally = .{};
        for (r.contents.files) |f| {
            const t = f.tally();
            files += @intFromBool(t.yes > 0);
            all.yes += t.yes;
            all.no += t.no;
            all.open += t.open;
        }
        return .{ .files = files, .all = all };
    }

    fn destroyed(r: *Review, ok: bool, job: *const Job) !void {
        const id = r.layers[r.selected].id;
        var buf: [16]u8 = undefined;
        const name = buf[0..id.len];
        @memcpy(name, id);
        r.screen = .list;
        if (!ok) {
            try fail(&r.layers[r.selected], r.arena.allocator(), job);
            return r.say("{s} wasn't destroyed: {s}", .{ name, r.layers[r.selected].text });
        }
        // The others still being read point into the list that's replaced.
        r.stop();
        r.find() catch |err| if (err == error.OutOfMemory) return err;
        // With it go the notes on any version of the user's that was set aside.
        const said = std.mem.trim(u8, job.errors.items, " \n");
        if (said.len == 0) return r.say("Layer {s} is gone.", .{name});
        const line = said[0 .. std.mem.findScalar(u8, said, '\n') orelse said.len];
        const more = std.mem.count(u8, said, "\n");
        var scratch: std.heap.ArenaAllocator = .init(r.gpa);
        defer scratch.deinit();
        const text = try clean(scratch.allocator(), if (std.mem.cutPrefix(u8, line, "m.vfs: ")) |rest| rest else line, false);
        r.say("{s} is gone; {s}{s}", .{ name, text, if (more > 0) " (and others)" else "" });
    }

    // -- Applying ---------------------------------------------------------

    /// After Enter. `note` is what the model should hear about it, and
    /// `changed` gets the files that were written, for `History.covers`.
    pub fn apply(r: *Review, a: Allocator, note: *Str, changed: *std.ArrayList(Str)) ![]const Row {
        r.chosen = false;
        const id = r.layers[r.selected].id;
        var job = r.start(id, "take") catch |err| return message(a, try std.fmt.allocPrint(a, "Nothing was applied ({t}).", .{err}));
        defer r.end(&job);
        // A child that stops early says why below.
        job.answer(r.io, try request(a, r.contents.files)) catch job.closeInput(r.io);
        var deadline = tui.session.milliseconds() + apply_limit_ms;
        var asked = false;
        const ok = while (true) {
            if (job.poll(r.gpa, r.io) catch false) |ok| break ok;
            if (tui.session.milliseconds() >= deadline) {
                if (asked) break false;
                asked = true;
                deadline += stop_limit_ms;
                if (comptime platform.is_windows) job.child.kill(r.io) else if (job.child.id) |pid| _ = linux.kill(-pid, .TERM);
            }
            var fds = [_]posix.pollfd{.{ .fd = if (job.closed[0]) -1 else platform.fdOfHandle(job.child.stdout.?.handle), .events = posix.POLL.IN, .revents = 0 }};
            _ = posix.poll(&fds, poll_ms) catch {};
        };

        const Said = struct { kind: u8, path: Str = "", why: Str = "" };
        var said: std.ArrayList(Said) = .empty;
        var it = std.mem.splitScalar(u8, job.output.items, 0);
        while (it.next()) |record| {
            if (record.len == 0) continue;
            if (record[0] == 'R' and record.len == 2) {
                try said.append(a, .{ .kind = record[1] });
            } else if (said.items.len > 0) switch (record[0]) {
                'p' => {
                    said.items[said.items.len - 1].path = try clean(a, record[1..], false);
                    if (std.mem.findScalar(u8, "amd", said.items[said.items.len - 1].kind) != null) try changed.append(a, try a.dupe(u8, record[1..]));
                },
                'n' => said.items[said.items.len - 1].why = try clean(a, record[1..], false),
                else => {},
            };
        }
        var done: usize = 0;
        var left: usize = 0;
        for (said.items) |s| {
            done += @intFromBool(std.mem.findScalar(u8, "amd", s.kind) != null);
            left += @intFromBool(s.kind == 'c');
        }
        var rows: std.ArrayList(Row) = .empty;
        const good = ok and left == 0;
        try rows.append(a, .{ .line = try a.dupe(tui.Span, &.{
            .{ .text = "  " },
            .{ .text = if (good) "✓" else "✗", .style = .{ .fg = if (good) .green else .red } },
            .{ .text = try std.fmt.allocPrint(a, " Applied {d} file{s} from layer {s}", .{ done, if (done == 1) "" else "s", id }) },
        }) });
        for (said.items, 0..) |s, i| {
            if (i >= max_listed and s.kind != 'c') continue;
            try rows.append(a, .{ .line = try a.dupe(tui.Span, &.{
                .{ .text = try std.fmt.allocPrint(a, "    {s:<10}  ", .{word(s.kind)}), .style = if (s.kind == 'c') .{ .fg = .red } else dim },
                .{ .text = s.path },
                .{ .text = if (s.why.len > 0) try std.mem.concat(a, u8, &.{ "  ", s.why }) else "", .style = dim },
            }) });
        }
        if (said.items.len > max_listed) try rows.appendSlice(a, try message(a, "  … the rest applied without conflicts"));
        if (!ok) {
            const why = std.mem.trim(u8, job.errors.items, " \n");
            try rows.appendSlice(a, try message(a, try std.fmt.allocPrint(a, "It stopped early: {s}", .{if (why.len > 0) try clean(a, why, false) else "out of time"})));
        }
        if (left > 0) try rows.appendSlice(a, try message(a, "Type /review again to see those files as they are now."));
        try rows.appendSlice(a, try message(a, if (done > 0) "The layer is kept, and /review shows what's left." else "The layer is kept, and the project is as it was."));

        var text: std.ArrayList(u8) = .empty;
        if (done > 0) {
            try text.print(a, "I used /review on subagent layer {s}. These changes from it are now in {s}:\n", .{ id, try clean(a, r.root, false) });
            for (said.items[0..@min(said.items.len, max_named)]) |s| if (s.kind != 'c' and s.kind != 'u') try text.print(a, "- {s} ({s}{s}{s})\n", .{ s.path, word(s.kind), if (s.why.len > 0) ", " else "", s.why });
            for (said.items[0..@min(said.items.len, max_named)]) |s| if (s.kind == 'c') try text.print(a, "- not applied: {s} ({s})\n", .{ s.path, s.why });
            for (r.contents.files[0..@min(r.contents.files.len, max_named)]) |f| {
                const t = f.tally();
                if (t.no > 0) try text.print(a, "- I rejected {s} of {s}\n", .{ if (t.yes + t.open == 0) "all" else "some", try clean(a, f.path, false) });
            }
            try text.appendSlice(a, "The layer still has everything. Read a file again before relying on what it held.");
        }
        note.* = text.items;
        return rows.items;
    }

    fn word(kind: u8) Str {
        return switch (kind) {
            'a' => "added",
            'd' => "deleted",
            'm' => "merged",
            'u' => "unchanged",
            else => "left alone",
        };
    }

    // -- Input ------------------------------------------------------------

    fn say(r: *Review, comptime fmt: Str, args: anytype) void {
        var w = Io.Writer.fixed(&r.status_buf);
        w.print(fmt, args) catch {};
        r.status = w.buffered();
        // Cut in the middle of a character, if the text was too long.
        while (r.status.len > 0 and !std.unicode.utf8ValidateSlice(r.status)) r.status.len -= 1;
    }

    pub fn handle(r: *Review, ev: tui.Event) !void {
        switch (ev) {
            .timeout => try r.tick(),
            .mouse => |mouse| r.pointer(mouse),
            .key => |key| {
                r.status = "";
                switch (r.screen) {
                    .list => try r.listKey(key),
                    .files => try r.filesKey(key),
                    .info => try r.infoKey(key),
                    .confirm, .destroy, .rollback => {
                        if (r.view.handleKey(key)) return;
                        switch (if (r.cramped and key.code == .enter) .pending else tui.Dialog.handleKey(key)) {
                            .pending => {},
                            .cancel => if (r.job == null and !r.wanted) {
                                r.screen = switch (r.screen) {
                                    .confirm => .files,
                                    .rollback => .info,
                                    else => .list,
                                };
                                r.view = .{};
                            },
                            .accept => if (r.screen == .confirm) {
                                r.close();
                                r.chosen = true;
                            } else if (r.screen == .rollback) {
                                try r.startRollback();
                            } else if (r.job == null) {
                                r.job_kind = .destroy;
                                r.wanted = true;
                                try r.tick();
                            },
                        }
                    },
                }
            },
            else => {},
        }
    }

    fn listKey(r: *Review, key: tui.Key) !void {
        if (tui.Dialog.handleKey(key) == .cancel) return r.close();
        if (r.layers.len == 0) return;
        if (tui.navigate(&r.selected, r.layers.len, @max(1, r.view.page), true, key)) return;
        if (tui.Dialog.handleKey(key) == .accept) return if (!r.cramped) r.enter();
        if (key.code != .character or key.ctrl or key.alt) return;
        switch (key.char) {
            'c' => if (!r.cramped) try r.openInfo(.list),
            'd' => if (!r.cramped) switch (r.layers[r.selected].state) {
                .busy => r.say("It's in use, so it can't be destroyed.", .{}),
                .nested => r.say("{s}", .{r.layers[r.selected].text}),
                else => {
                    r.screen = .destroy;
                    r.view = .{};
                },
            },
            'r' => {
                r.stop();
                try r.find();
                try r.tick();
            },
            else => {},
        }
    }

    fn infoKey(r: *Review, key: tui.Key) !void {
        if (tui.Dialog.handleKey(key) == .cancel) {
            if (r.job_kind == .checkpoint or r.job_kind == .rollback) return;
            if (r.job) |*job| r.end(job);
            r.job = null;
            r.job_kind = .none;
            r.wanted = false;
            r.screen = switch (r.info_from) {
                .list => .list,
                .files => .files,
            };
            r.view = .{};
            return r.tick();
        }
        if (r.cramped) return;
        if (r.info.checkpoints.len > 0 and tui.navigate(&r.ckpt_selected, r.info.checkpoints.len, @max(1, r.view.page), true, key)) return;
        if (key.code != .character or key.ctrl or key.alt) return;
        switch (key.char) {
            's' => try r.saveCheckpoint(),
            'r' => r.confirmRollback(),
            else => {},
        }
    }

    fn filesKey(r: *Review, key: tui.Key) !void {
        if (tui.Dialog.handleKey(key) == .cancel) {
            if (r.job) |*job| r.end(job);
            r.job = null;
            r.job_kind = .none;
            r.wanted = false;
            r.screen = .list;
            r.view = .{};
            return r.tick();
        }
        if (r.cramped or r.lines.len == 0) return;
        if (key.code == .tab) {
            if (r.next(r.cursor, if (key.shift) -1 else 1, false)) |i| r.cursor = i;
            return r.follow();
        }
        if (tui.navigate(&r.cursor, r.lines.len, @max(1, r.view.page), false, key)) return r.follow();
        if (tui.Dialog.handleKey(key) == .accept) {
            if (r.total().files == 0) return r.say("Accept something with y first.", .{});
            r.screen = .confirm;
            r.view = .{};
            return;
        }
        switch (key.code) {
            .left => r.pan -|= pan_cols,
            .right => r.pan = @min(r.pan + pan_cols, 1024),
            .character => if (!key.ctrl and !key.alt) switch (key.char) {
                'y' => r.decide(.yes, false),
                'n' => r.decide(.no, false),
                'Y' => r.decide(.yes, true),
                'N' => r.decide(.no, true),
                ' ' => r.decide(null, false),
                'c' => try r.openInfo(.files),
                else => {},
            },
            else => {},
        }
    }

    fn pointer(r: *Review, mouse: tui.Mouse) void {
        if (mouse.action != .press) return;
        const hit = tui.mouseIn(r.rows orelse return, mouse) orelse return;
        const v = &r.view;
        const down = hit.button == .wheel_down;
        const wheel = down or hit.button == .wheel_up;
        switch (r.screen) {
            .list => if (wheel) {
                _ = tui.navigate(&r.selected, r.layers.len, @max(1, v.page), true, .{ .code = if (down) .down else .up });
            } else if (hit.button == .left and v.top + hit.row / 2 < r.layers.len) {
                r.selected = v.top + hit.row / 2;
            },
            .files => if (wheel) {
                v.top = if (down) @min(v.top + wheel_rows, v.total -| v.page) else v.top -| wheel_rows;
                if (v.page > 0) r.cursor = std.math.clamp(r.cursor, v.top, v.end() - 1);
            } else if (hit.button == .left and v.top + hit.row < r.lines.len) {
                r.status = "";
                r.cursor = v.top + hit.row;
                const kind = r.lines[r.cursor].kind;
                if ((kind == .file or kind == .hunk) and hit.col >= 2 and hit.col < 5) r.decide(null, kind == .file);
            },
            .info => if (wheel and r.info.checkpoints.len > 0) {
                _ = tui.navigate(&r.ckpt_selected, r.info.checkpoints.len, @max(1, v.page), true, .{ .code = if (down) .down else .up });
            },
            .confirm, .destroy, .rollback => if (wheel) {
                _ = v.handleKey(.{ .code = if (down) .down else .up });
            },
        }
    }

    // -- Drawing ----------------------------------------------------------

    pub fn draw(r: *Review, canvas: *tui.Canvas, size: tui.Size) !tui.Position {
        r.rows = null;
        const cols = @max(1, size.cols);
        r.cramped = size.rows < 7 or cols < 24;
        if (r.cramped) {
            const frame = try canvas.begin(.{ .cols = cols, .rows = 1 });
            _ = try tui.drawPreview(frame, "/review needs a larger window · Esc", accent);
            return .{ .row = 0, .col = 0 };
        }
        var arena: std.heap.ArenaAllocator = .init(r.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        return switch (r.screen) {
            .list => r.drawList(a, canvas, cols, size.rows),
            .files => r.drawFiles(a, canvas, cols, size.rows),
            .info => r.drawInfo(a, canvas, cols, size.rows),
            .confirm, .destroy, .rollback => r.drawQuestion(a, canvas, cols, size.rows),
        };
    }

    fn drawList(r: *Review, a: Allocator, canvas: *tui.Canvas, cols: usize, rows: usize) !tui.Position {
        const v = &r.view;
        v.resize(r.layers.len, @min(8, @max(1, (rows - 5) / 2)));
        if (r.selected < v.top) v.top = r.selected;
        // The page is empty once the last layer is destroyed.
        if (v.page > 0 and r.selected >= v.end()) v.top = (r.selected + 1) -| v.page;
        const frame = try canvas.begin(.{ .cols = cols, .rows = @max(1, v.page * 2) + 5 });
        const content = try (tui.Dialog{
            .title = "Review subagent layers",
            .subtitle = try clean(a, r.root, false),
            .footer = if (r.status.len > 0) r.status else "Enter open · c ckpts · d del · r refresh · Esc",
            .border_style = border,
        }).draw(frame);
        if (r.layers.len == 0) _ = try content.text(0, 0, "No layers left for this project.", dim);
        for (r.layers[v.top..v.end()], v.top.., 0..) |l, i, at| {
            const picked = i == r.selected;
            if (picked) _ = try content.text(0, at * 2, "›", accent);
            var buf: [32]u8 = undefined;
            const what = switch (l.state) {
                .waiting, .reading => "reading…",
                .ready => try std.fmt.allocPrint(a, "{d} file{s}", .{ l.count, if (l.count == 1) "" else "s" }),
                .busy => "busy",
                .failed => "can't be read",
                .nested => "nested",
            };
            const head = try std.fmt.allocPrint(a, "{s} · {s} · {s} · {s}", .{ what, @import("sessions.zig").age(&buf, r.now_ms - l.created_ms), if (l.snapshot) "snapshot" else "live", l.owner });
            const x = 2 + try content.sub(2, at * 2, content.cols -| 2, 1).text(0, 0, l.id, if (picked) accent else .{});
            _ = try tui.drawPreview(content.sub(x + 2, at * 2, content.cols -| (x + 2), 1), head, if (l.state == .ready) .{} else dim);
            const meta = try layerMeta(a, l);
            const sub = if (meta.len > 0 and l.text.len > 0)
                try std.fmt.allocPrint(a, "{s} · {s}", .{ meta, l.text })
            else if (meta.len > 0)
                meta
            else
                l.text;
            _ = try tui.drawPreview(content.sub(4, at * 2 + 1, content.cols -| 4, 1), sub, dim);
        }
        if (r.layers.len > v.page) try tui.drawScrollbar(frame.sub(cols - 2, content.y, 1, content.rows), r.layers.len, v.top, dim);
        r.rows = content;
        return .{ .row = content.y + (r.selected - v.top) * 2, .col = 3 };
    }

    fn drawInfo(r: *Review, a: Allocator, canvas: *tui.Canvas, cols: usize, rows: usize) !tui.Position {
        const l = r.layers[r.selected];
        const InfoRow = struct { text: Str, style: tui.Style = dim, cp: ?usize = null };
        var list: std.ArrayList(InfoRow) = .empty;
        if (!r.info_loaded) {
            try list.append(a, .{ .text = "Reading layer metadata…", .style = dim });
        } else {
            if (r.info.fork_of.len > 0) try list.append(a, .{ .text = try std.fmt.allocPrint(a, "fork of {s}", .{try clean(a, r.info.fork_of, false)}), .style = .{ .fg = .cyan } });
            if (r.info.parent.len > 0) try list.append(a, .{ .text = try std.fmt.allocPrint(a, "parent {s}", .{try clean(a, r.info.parent, false)}), .style = dim });
            if (r.info.lowers.len > 0) {
                try list.append(a, .{ .text = try std.fmt.allocPrint(a, "stack: {d} frozen layer{s}", .{ r.info.lowers.len, if (r.info.lowers.len == 1) "" else "s" }), .style = dim });
                for (r.info.lowers) |lower| try list.append(a, .{ .text = try std.fmt.allocPrint(a, "  {s}", .{try clean(a, shortLower(lower), false)}), .style = dim });
            }
            for (r.info.read_only) |glob| try list.append(a, .{ .text = try std.fmt.allocPrint(a, "read-only  {s}", .{try clean(a, glob, false)}), .style = .{ .fg = .yellow } });
            for (r.info.deny) |glob| try list.append(a, .{ .text = try std.fmt.allocPrint(a, "deny       {s}", .{try clean(a, glob, false)}), .style = .{ .fg = .red } });
            if (r.info.checkpoints.len == 0) {
                try list.append(a, .{ .text = "No checkpoints.", .style = dim });
            } else {
                try list.append(a, .{ .text = try std.fmt.allocPrint(a, "Checkpoints ({d})", .{r.info.checkpoints.len}), .style = .{ .bold = true } });
                var buf: [32]u8 = undefined;
                for (r.info.checkpoints, 0..) |cp, i| {
                    const age = @import("sessions.zig").age(&buf, r.now_ms - cp.created_ms);
                    const label = try std.fmt.allocPrint(a, "{s} · {s}{s}", .{ try clean(a, cp.name, false), age, if (cp.current) " · current" else "" });
                    try list.append(a, .{ .text = label, .style = if (cp.current) .{ .fg = .green, .bold = i == r.ckpt_selected } else if (i == r.ckpt_selected) accent else .{}, .cp = i });
                }
            }
        }
        var selected_row: usize = 0;
        for (list.items, 0..) |item, i| if (item.cp) |cp| if (cp == r.ckpt_selected) {
            selected_row = i;
            break;
        };
        const v = &r.view;
        v.resize(list.items.len, @min(16, rows - 5));
        if (r.ckpt_selected == 0 and selected_row < v.page) {
            v.top = 0;
        } else {
            if (selected_row < v.top) v.top = selected_row;
            if (v.page > 0 and selected_row >= v.end()) v.top = selected_row - v.page + 1;
        }
        const frame = try canvas.begin(.{ .cols = cols, .rows = @max(1, v.page) + 5 });
        const mode = if (r.info.mode.len > 0) try clean(a, r.info.mode, false) else if (l.snapshot) "snapshot" else "live";
        const sub = if (r.info_loaded)
            try std.fmt.allocPrint(a, "{s} · stack:{d} · ro:{d} deny:{d}", .{
                if (r.info.fork_of.len > 0) try std.fmt.allocPrint(a, "fork:{s}", .{try clean(a, r.info.fork_of, false)}) else "no fork",
                r.info.lowers.len,
                r.info.read_only.len,
                r.info.deny.len,
            })
        else
            try layerMeta(a, l);
        const footer = if (r.status.len > 0)
            r.status
        else if (r.job_kind == .checkpoint)
            "Saving checkpoint…"
        else if (r.job_kind == .rollback)
            "Rolling back…"
        else
            "s save · r rollback · Esc back";
        const content = try (tui.Dialog{
            .title = try std.fmt.allocPrint(a, "{s} · {s} · checkpoints", .{ l.id, mode }),
            .subtitle = if (sub.len > 0) sub else "No fork or file policy",
            .footer = footer,
            .border_style = border,
        }).draw(frame);
        for (list.items[v.top..v.end()], 0..) |item, y| {
            const row = content.sub(0, y, content.cols, 1);
            const picked = item.cp != null and item.cp.? == r.ckpt_selected;
            if (picked) _ = try row.text(0, 0, "›", accent);
            _ = try tui.drawPreview(row.sub(if (item.cp != null) 2 else 0, 0, row.cols, 1), item.text, item.style);
        }
        if (list.items.len > v.page) try tui.drawScrollbar(frame.sub(cols - 2, content.y, 1, content.rows), list.items.len, v.top, dim);
        r.rows = content;
        return .{ .row = content.y + (selected_row -| v.top), .col = 3 };
    }

    fn drawFiles(r: *Review, a: Allocator, canvas: *tui.Canvas, cols: usize, rows: usize) !tui.Position {
        const v = &r.view;
        v.resize(r.lines.len, rows - 5);
        r.follow();
        const l = r.layers[r.selected];
        const t = r.total().all;
        const meta = try layerMeta(a, l);
        const base_sub = try std.fmt.allocPrint(a, "{d} accepted · {d} rejected · {d} undecided", .{ t.yes, t.no, t.open });
        const frame = try canvas.begin(.{ .cols = cols, .rows = @max(1, v.page) + 5 });
        const content = try (tui.Dialog{
            .title = try std.fmt.allocPrint(a, "{s} · {s} · {d} file{s}", .{ l.id, if (l.snapshot) "snapshot" else "live", r.contents.files.len, if (r.contents.files.len == 1) "" else "s" }),
            .subtitle = if (meta.len > 0) try std.fmt.allocPrint(a, "{s} · {s}", .{ base_sub, meta }) else base_sub,
            .footer = if (r.status.len > 0) r.status else "y/n hunk · Y/N file · c ckpts · Tab · Enter · Esc",
            .border_style = border,
        }).draw(frame);
        if (r.lines.len == 0) {
            _ = try content.text(0, 0, "Reading the layer…", dim);
            return .{ .row = content.y, .col = 3 };
        }
        for (r.lines[v.top..v.end()], v.top.., 0..) |line, i, y| {
            const row = content.sub(0, y, content.cols, 1);
            if (i == r.cursor) _ = try row.text(0, 0, "›", accent);
            try r.drawLine(a, i, row.sub(2, 0, row.cols, 1), line, i == r.cursor);
        }
        if (r.lines.len > v.page) try tui.drawScrollbar(frame.sub(cols - 2, content.y, 1, content.rows), r.lines.len, v.top, dim);
        r.rows = content;
        return .{ .row = content.y + r.cursor - v.top, .col = 3 };
    }

    const BlockIter = struct {
        items: []const Str,
        index: usize = 0,
        pub fn next(it: *BlockIter) ?Str {
            if (it.index >= it.items.len) return null;
            defer it.index += 1;
            return it.items[it.index];
        }
    };

    /// Computes intra-line changed span for a paired `-`/`+` line within its
    /// contiguous removed/added block. Uses cleaned text so byte offsets match
    /// what `drawLine` renders, and passes `room = 0` to keep `pan` intact.
    fn wordSpan(r: *const Review, a: Allocator, index: usize) !line_diff.Span {
        const line = r.lines[index];
        if (line.kind != .line or line.text.len == 0) return .{};
        const side = line.text[0];
        if (side != '-' and side != '+') return .{};

        // Walk to start of this [-]+ block within the same hunk.
        var block_start = index;
        if (side == '+') {
            while (block_start > 0) {
                const p = r.lines[block_start - 1];
                if (p.kind == .line and p.file == line.file and p.hunk == line.hunk and p.text.len > 0 and p.text[0] == '+') {
                    block_start -= 1;
                } else break;
            }
            while (block_start > 0) {
                const p = r.lines[block_start - 1];
                if (p.kind == .line and p.file == line.file and p.hunk == line.hunk and p.text.len > 0 and p.text[0] == '-') {
                    block_start -= 1;
                } else break;
            }
        } else {
            while (block_start > 0) {
                const p = r.lines[block_start - 1];
                if (p.kind == .line and p.file == line.file and p.hunk == line.hunk and p.text.len > 0 and p.text[0] == '-') {
                    block_start -= 1;
                } else break;
            }
        }

        var minus_count: usize = 0;
        var plus_count: usize = 0;
        var block_end = block_start;
        var seen_plus = false;
        var pos_in_side: usize = 0;
        const max_scan = 256;
        while (block_end < r.lines.len) : (block_end += 1) {
            const cur = r.lines[block_end];
            if (cur.kind != .line or cur.file != line.file or cur.hunk != line.hunk or cur.text.len == 0) break;
            const s = cur.text[0];
            if (s == '-') {
                if (seen_plus) break;
                if (block_end == index) pos_in_side = minus_count;
                minus_count += 1;
                if (minus_count > max_scan) return .{};
            } else if (s == '+') {
                seen_plus = true;
                if (block_end == index) pos_in_side = plus_count;
                plus_count += 1;
                if (plus_count > max_scan) return .{};
            } else break;
        }
        if (minus_count == 0 or plus_count == 0) return .{};

        const cleaned = try a.alloc(Str, block_end - block_start);
        for (r.lines[block_start..block_end], 0..) |cur, k| {
            const body = try clean(a, cur.text[1..], true);
            const signed = try a.alloc(u8, 1 + body.len);
            signed[0] = cur.text[0];
            @memcpy(signed[1..], body);
            cleaned[k] = signed;
        }
        const pairs: line_diff.Pairs = .of(BlockIter{ .items = cleaned }, 0);
        return pairs.get(side, pos_in_side);
    }

    fn drawLine(r: *Review, a: Allocator, index: usize, view: tui.View, line: Line, here: bool) !void {
        const inset = view.sub(4, 0, view.cols, 1);
        switch (line.kind) {
            .head => _ = try tui.drawPreview(view, line.text, .{ .fg = .yellow }),
            .note => _ = try tui.drawPreview(inset, line.text, .{ .fg = .yellow, .dim = true }),
            .file => {
                const f = r.contents.files[line.file];
                const t = f.tally();
                try mark(view, if (f.cap == 'n' or t.yes + t.no + t.open == 0) null else if (t.yes > 0 and t.no + t.open + t.blocked > 0) '~' else if (t.yes > 0) 'y' else if (t.open == 0) 'n' else ' ');
                _ = try inset.text(0, 0, f.verb(), f.style());
                // The end of a path says more than its start.
                const room = inset.cols -| 8;
                var path = line.text;
                const cut = tui.textWidth(path) > room;
                while (path.len > 0 and tui.textWidth(path) > room -| 1) path = path[std.unicode.utf8ByteSequenceLength(path[0]) catch 1 ..];
                _ = try inset.text(8, 0, if (cut) try std.mem.concat(a, u8, &.{ "…", path }) else line.text, .{ .bold = true, .fg = if (here) .cyan else .default });
            },
            .hunk => {
                const h = r.contents.files[line.file].hunks[line.hunk];
                try mark(view, if (h.state != 'o') null else switch (h.choice) {
                    .open => ' ',
                    .yes => 'y',
                    .no => 'n',
                });
                const text = try std.fmt.allocPrint(a, "@@ line {d}{s}", .{ @max(1, h.new), switch (h.state) {
                    'a' => " · in the project already",
                    'c' => " · conflicts with the project",
                    else => "",
                } });
                _ = try tui.drawPreview(inset, text, if (h.state == 'c') .{ .fg = .red } else .{ .fg = .cyan });
            },
            .hidden => _ = try tui.drawPreview(inset, try std.fmt.allocPrint(a, "… {d} more lines, too many to show", .{line.number}), .{ .fg = .yellow }),
            .line => {
                const side: u8 = if (line.text.len > 0) line.text[0] else ' ';
                const wide = view.cols >= 48;
                var x: usize = 0;
                if (wide) {
                    if (line.number > 0) _ = try view.text(0, 0, try std.fmt.allocPrint(a, "{d:>5}", .{line.number}), dim);
                    x = 6;
                }
                const style: tui.Style = switch (side) {
                    '-' => .{ .fg = .red },
                    '+' => .{ .fg = .green },
                    else => dim,
                };
                _ = try view.text(x, 0, &.{side}, style);
                const text = try clean(a, if (line.text.len > 0) line.text[1..] else "", true);
                var from: usize = 0;
                while (from < text.len and tui.textWidth(text[0..from]) < r.pan) from += std.unicode.utf8ByteSequenceLength(text[from]) catch 1;
                _ = try tui.drawPreview(view.sub(x + 2, 0, view.cols, 1), text[from..], style);
                if (side == '-' or side == '+') {
                    const span = try r.wordSpan(a, index);
                    if (span.to > span.from and span.to > from) {
                        const hi_from = @max(span.from, from);
                        const hi_to = @min(span.to, text.len);
                        if (hi_to > hi_from) {
                            const before = tui.textWidth(text[from..hi_from]);
                            const width = tui.textWidth(text[hi_from..hi_to]);
                            const avail = view.cols -| (x + 2 + before);
                            if (width > 0 and avail > 0) {
                                const w = @min(width, avail);
                                if (theme.wordShade(if (side == '-') .removed else .added)) |shade|
                                    view.sub(x + 2 + before, 0, w, 1).tint(shade)
                                else
                                    view.paint(x + 2 + before, 0, w, .{ .bold = true });
                            }
                        }
                    }
                }
                if (if (side == '-') theme.diffShade(.removed) else if (side == '+') theme.diffShade(.added) else null) |shade| view.tint(shade);
            },
        }
    }

    /// Without a mark there's nothing to decide.
    fn mark(view: tui.View, what: ?u8) !void {
        const glyph: Str, const style: tui.Style = switch (what orelse 0) {
            0 => .{ " – ", dim },
            'y' => .{ "[✓]", .{ .fg = .green, .bold = true } },
            'n' => .{ "[✗]", .{ .fg = .red, .bold = true } },
            '~' => .{ "[~]", .{ .fg = .yellow, .bold = true } },
            else => .{ "[ ]", .{} },
        };
        _ = try view.text(0, 0, glyph, style);
    }

    fn drawQuestion(r: *Review, a: Allocator, canvas: *tui.Canvas, cols: usize, rows: usize) !tui.Position {
        const l = r.layers[r.selected];
        const applying = r.screen == .confirm;
        const rolling = r.screen == .rollback;
        var names: std.ArrayList(struct { Str, Str, tui.Style }) = .empty;
        var lost: usize = 0;
        const cp_name = if (rolling and r.ckpt_selected < r.info.checkpoints.len) try clean(a, r.info.checkpoints[r.ckpt_selected].name, false) else "checkpoint";
        if (rolling) {
            try names.append(a, .{ "", try std.fmt.allocPrint(a, "layer {s} · current edits discarded", .{l.id}), dim });
            try names.append(a, .{ "", "checkpoints themselves are kept", dim });
        } else if (!applying) {
            try names.append(a, .{ "", if (l.text.len > 0) l.text else "its changes haven't been read yet", dim });
        }
        for (r.contents.files) |f| {
            const t = f.tally();
            if (!applying or t.yes == 0) continue;
            const all = t.yes + t.no + t.open + t.blocked;
            const path = try clean(a, f.path, false);
            lost += @intFromBool(f.lost.len > 0);
            const label = if (t.yes == all) path else try std.fmt.allocPrint(a, "{s} · {d} of {d} hunks", .{ path, t.yes, all });
            try names.append(a, .{ f.verb(), if (f.lost.len > 0) try std.mem.concat(a, u8, &.{ label, " · not by /undo" }) else label, f.style() });
        }
        const n = names.items.len;
        const v = &r.view;
        v.resize(n, @min(12, rows - 5));
        const frame = try canvas.begin(.{ .cols = cols, .rows = v.page + 5 });
        const content = try (tui.Dialog{
            .title = if (applying)
                try std.fmt.allocPrint(a, "Apply {d} file{s} to the project?", .{ n, if (n == 1) "" else "s" })
            else if (rolling)
                try std.fmt.allocPrint(a, "Rollback to {s}?", .{cp_name})
            else
                try std.fmt.allocPrint(a, "Destroy layer {s}?", .{l.id}),
            .subtitle = if (applying)
                (if (!r.undoable) "/undo can't take this back here. The layer is kept" else if (lost > 0) try std.fmt.allocPrint(a, "/undo can't take back {d} of these. The layer is kept", .{lost}) else "The layer is kept. Conflicts are left alone")
            else if (rolling)
                "Edits after this checkpoint are discarded"
            else
                "Its changes are deleted for good, /undo can't help",
            .footer = if (r.status.len > 0)
                r.status
            else if (rolling)
                (if (r.job != null or r.wanted) "Rolling back…" else "Enter rollback · Esc cancel")
            else if (!applying and (r.job != null or r.wanted))
                "Destroying…"
            else if (applying)
                "Enter apply · Esc back"
            else
                "Enter destroy · Esc cancel",
            .border_style = if (applying) border else .{ .fg = .red },
        }).draw(frame);
        for (names.items[v.top..v.end()], 0..) |item, y| {
            const x: usize = if (item[0].len > 0) 9 else 0;
            _ = try content.text(0, y, item[0], item[2]);
            _ = try tui.drawPreview(content.sub(x, y, content.cols, 1), item[1], if (x > 0) .{} else dim);
        }
        if (n > v.page) try tui.drawScrollbar(frame.sub(cols - 2, content.y, 1, content.rows), n, v.top, dim);
        r.rows = content;
        return .{ .row = 1, .col = 3 };
    }
};

pub fn message(a: Allocator, text: Str) ![]const Row {
    const spans = try a.dupe(tui.Span, &.{.{ .text = try std.mem.concat(a, u8, &.{ "  ", text }), .style = dim }});
    return a.dupe(Row, &.{.{ .line = spans }});
}

const sample = "FMhtok1\x00ppath/a\x00H" ++ "o1 3 1 3\x00L one\n-two\n+2\n three\x00Hc20 1 20 1\x00L-x\n+y\x00Ho40 1 40 0\x00L-\x1b[2Jz\u{202e}\xff\x00t9\x00" ++
    "FAwtok2\x00pn\x1b]0;x\x07ew\x00H" ++ "o1 0 1 1\x00L+hi\x00FMn0\x00plink\x00nsymbolic link\x00I2\x00D0\x00X0\x00E\x00";

fn bench(r: *Review) !void {
    r.layers = try r.arena.allocator().dupe(Layer, &.{
        .{ .id = "A1b2C3d4E5", .owner = "from x", .created_ms = 1, .snapshot = false, .fork = "", .state = .ready, .count = 3, .text = "path/a, …" },
        .{ .id = "Z1b2C3d4E5", .owner = "from y", .created_ms = 1, .snapshot = true, .fork = "", .state = .busy, .text = "in use" },
    });
    r.open = true;
    r.screen = .files;
    r.contents = try parse(r.detail.allocator(), sample);
    try r.lay();
    r.cursor = r.next(0, 1, true).?;
}

fn press(r: *Review, key: tui.Key) !void {
    try r.handle(.{ .key = key });
}

fn typed(r: *Review, char: u21) !void {
    try press(r, .{ .code = .character, .char = char });
}

test "records parse, and one that's cut short or out of order doesn't" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = try parse(a, sample);
    try testing.expectEqual(3, c.files.len);
    try testing.expectEqual(3, c.files[0].hunks.len);
    try testing.expectEqual(9, c.files[0].hunks[2].hidden);
    try testing.expectEqualStrings("2", c.ignored);
    for ([_]Str{ "", sample[0 .. sample.len - 2], "px\x00E", "L+x\x00E", "FM\x00E", "FMhx\x00Ho1 2\x00E", "?\x00E" }) |bad|
        try testing.expectError(error.Malformed, parse(a, bad));
}

test "a review goes down with y and n, skips what can't be taken, and asks before applying" {
    const env: Env = .init(testing.allocator);
    var r: Review = .init(testing.allocator, testing.io, &env);
    defer r.deinit();
    try bench(&r);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try press(&r, .{ .code = .enter });
    try testing.expect(r.screen == .files and r.status.len > 0);
    try typed(&r, 'y');
    try testing.expectEqual(2, r.lines[r.cursor].hunk);
    try typed(&r, 'n');
    try testing.expect(r.lines[r.cursor].kind == .file and r.lines[r.cursor].file == 1);
    try typed(&r, ' ');
    try testing.expectEqualStrings("path/a\x00tok1\x000\x00n\x1b]0;x\x07ew\x00tok2\x00w\x00", try request(arena.allocator(), r.contents.files));
    try typed(&r, ' ');
    try testing.expectEqualStrings("path/a\x00tok1\x000\x00", try request(arena.allocator(), r.contents.files));
    // The whole file, from anywhere in it, still without the conflict.
    try press(&r, .{ .code = .home });
    while (r.lines[r.cursor].kind != .line) try press(&r, .{ .code = .down });
    try typed(&r, 'Y');
    try testing.expectEqualStrings("path/a\x00tok1\x000,2\x00", try request(arena.allocator(), r.contents.files));
    try press(&r, .{ .code = .end });
    try typed(&r, 'y');
    try press(&r, .{ .code = .up });
    try typed(&r, 'y');
    try testing.expectEqual('n', r.contents.files[2].cap);
    try testing.expectEqual(1, r.total().files);
    try press(&r, .{ .code = .enter });
    try testing.expect(r.screen == .confirm);
    try typed(&r, 'y');
    try testing.expect(r.open and !r.chosen);
    try press(&r, .{ .code = .escape });
    try testing.expect(r.screen == .files);
    try press(&r, .{ .code = .enter });
    try press(&r, .{ .code = .enter });
    try testing.expect(!r.open and r.chosen);
}

test "every screen fits small terminals and lets no control byte or bidi override through" {
    const env: Env = .init(testing.allocator);
    var r: Review = .init(testing.allocator, testing.io, &env);
    defer r.deinit();
    try bench(&r);
    r.contents.files[0].hunks[0].choice = .yes;
    var canvas = tui.Canvas.init(testing.allocator);
    defer canvas.deinit();
    for ([_]@TypeOf(r.screen){ .list, .files, .info, .confirm, .destroy, .rollback }) |screen| {
        r.screen = screen;
        for ([_]tui.Size{ .{ .cols = 10, .rows = 2 }, .{ .cols = 24, .rows = 7 }, .{ .cols = 40, .rows = 12 }, .{ .cols = 50, .rows = 16 }, .{ .cols = 100, .rows = 40 } }) |size| {
            const at = try r.draw(&canvas, size);
            try testing.expect(canvas.rows <= size.rows and at.row < canvas.rows and at.col < size.cols);
            // Nothing is decided blind.
            try testing.expectEqual(size.rows < 7, r.cramped);
        }
    }
    r.screen = .files;
    _ = try r.draw(&canvas, .{ .cols = 100, .rows = 40 });
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try canvas.write(&out.writer);
    for ([_]Str{ "Live layer", "\\x1b[2Jz\\u{202e}\\xff", "n\\x1b]0;x\\x07ew", "conflicts with the project", "9 more lines", "view only: symbolic link", "[~]", "2 ignored" }) |text|
        try testing.expect(std.mem.find(u8, out.written(), text) != null);
    for ([_]Str{ "\x1b]", "\x1b[2J", "\x07", "\u{202e}" }) |text| try testing.expect(std.mem.find(u8, out.written(), text) == null);
}

test "clicks move and tick, the wheel scrolls, and busy layers stay shut" {
    const env: Env = .init(testing.allocator);
    var r: Review = .init(testing.allocator, testing.io, &env);
    defer r.deinit();
    try bench(&r);
    var canvas = tui.Canvas.init(testing.allocator);
    defer canvas.deinit();
    const size: tui.Size = .{ .cols = 80, .rows = 12 };
    _ = try r.draw(&canvas, size);
    const at = r.rows.?;
    const first = for (r.lines, 0..) |l, i| {
        if (l.kind == .hunk) break i;
    } else unreachable;
    try r.handle(.{ .mouse = .{ .action = .press, .button = .left, .col = at.x + 3, .row = at.y + first } });
    try testing.expectEqual(.yes, r.contents.files[0].hunks[0].choice);
    try r.handle(.{ .mouse = .{ .action = .press, .button = .left, .col = at.x + 9, .row = at.y } });
    try testing.expectEqual(0, r.cursor);
    try r.handle(.{ .mouse = .{ .action = .press, .button = .wheel_down, .col = at.x, .row = at.y } });
    try testing.expect(r.view.top == wheel_rows and r.cursor == wheel_rows);
    r.screen = .list;
    r.view = .{};
    _ = try r.draw(&canvas, size);
    try r.handle(.{ .mouse = .{ .action = .press, .button = .left, .col = r.rows.?.x, .row = r.rows.?.y + 3 } });
    try testing.expectEqual(1, r.selected);
    try press(&r, .{ .code = .enter });
    try testing.expect(r.screen == .list and std.mem.eql(u8, r.status, "in use") and r.job == null);
    try typed(&r, 'd');
    try testing.expect(r.screen == .list);
    try press(&r, .{ .code = .escape });
    try testing.expect(!r.open);
}

const sample_info = "Msnapshot\x00U/tmp/sairen-vfs.A1b2C3d4E5/upper.1\x00B/tmp/sairen-vfs.Z9y8X7w6V5/base\x00" ++
    "S/tmp/sairen-vfs.Z9y8X7w6V5/upper\x00Acp1\x00Cstart 1000 0\x00Ccp1 2000 1\x00Pparent1234\x00FZ9y8X7w6V5\x00" ++
    "Rdocs/**\x00D.env\x00E\x00";

test "info records parse and reject malformed input" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const info = try parseInfo(a, sample_info);
    try testing.expectEqualStrings("snapshot", info.mode);
    try testing.expectEqualStrings("Z9y8X7w6V5", info.fork_of);
    try testing.expectEqualStrings("parent1234", info.parent);
    try testing.expectEqualStrings("cp1", info.at);
    try testing.expectEqual(1, info.lowers.len);
    try testing.expectEqual(1, info.read_only.len);
    try testing.expectEqualStrings("docs/**", info.read_only[0]);
    try testing.expectEqual(1, info.deny.len);
    try testing.expectEqualStrings(".env", info.deny[0]);
    try testing.expectEqual(2, info.checkpoints.len);
    try testing.expect(!info.checkpoints[0].current);
    try testing.expect(info.checkpoints[1].current);
    try testing.expectEqualStrings("cp1", info.checkpoints[1].name);
    for ([_]Str{ "", "Mlive\x00", "C\x00E\x00", "Conlyname\x00E\x00", "Cbad ts 1\x00E\x00", "Cname 1 2\x00E\x00", "?\x00E\x00" }) |bad|
        try testing.expectError(error.Malformed, parseInfo(a, bad));
}

test "checkpoint info panel requires confirmation before rollback and respects busy layers" {
    const env: Env = .init(testing.allocator);
    var r: Review = .init(testing.allocator, testing.io, &env);
    defer r.deinit();
    try bench(&r);
    r.info = try parseInfo(r.info_arena.allocator(), sample_info);
    r.info_loaded = true;
    r.info_from = .list;
    r.screen = .info;
    r.ckpt_selected = 1;

    var canvas = tui.Canvas.init(testing.allocator);
    defer canvas.deinit();
    const at = try r.draw(&canvas, .{ .cols = 50, .rows = 16 });
    try testing.expect(canvas.rows <= 16 and at.row < canvas.rows and at.col < 50);
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try canvas.write(&out.writer);
    for ([_]Str{ "fork of Z9y8X7w6V5", "read-only  docs/**", "deny       .env", "cp1", "current" }) |needle|
        try testing.expect(std.mem.find(u8, out.written(), needle) != null);

    // Move to first checkpoint and press r -> opens confirmation screen, does not launch job.
    try press(&r, .{ .code = .up });
    try testing.expectEqual(0, r.ckpt_selected);
    try typed(&r, 'r');
    try testing.expect(r.screen == .rollback and !r.wanted and r.job == null);

    // Esc cancels rollback and returns to info without mutating.
    try press(&r, .{ .code = .escape });
    try testing.expect(r.screen == .info and !r.wanted and r.job == null);

    // Busy layer refuses rollback and save safely.
    r.selected = 1;
    try typed(&r, 'r');
    try testing.expect(r.screen == .info and !r.wanted and r.status.len > 0);
    try typed(&r, 's');
    try testing.expect(r.screen == .info and !r.wanted and r.status.len > 0);

    // Esc from info returns to info_from.
    try press(&r, .{ .code = .escape });
    try testing.expect(r.screen == .list);
}

test "paired diff lines highlight intra-line changed spans without changing pan" {
    const env: Env = .init(testing.allocator);
    var r: Review = .init(testing.allocator, testing.io, &env);
    defer r.deinit();
    try bench(&r);
    const paired_sample = "FMhtok1\x00pfile.zig\x00Ho1 3 1 3\x00L ctx\n-    old_state = 1;\n+    new_state = 1;\n end\x00I0\x00D0\x00X0\x00E\x00";
    r.contents = try parse(r.detail.allocator(), paired_sample);
    try r.lay();
    r.pan = 0;

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const old_idx = for (r.lines, 0..) |l, i| {
        if (l.kind == .line and std.mem.startsWith(u8, l.text, "-")) break i;
    } else unreachable;
    const new_idx = old_idx + 1;

    const old_span = try r.wordSpan(a, old_idx);
    const new_span = try r.wordSpan(a, new_idx);
    try testing.expectEqualStrings("old_state", r.lines[old_idx].text[1..][old_span.from..old_span.to]);
    try testing.expectEqualStrings("new_state", r.lines[new_idx].text[1..][new_span.from..new_span.to]);
    try testing.expectEqual(0, old_span.skip);
    try testing.expectEqual(0, new_span.skip);

    var canvas = tui.Canvas.init(testing.allocator);
    defer canvas.deinit();
    _ = try r.draw(&canvas, .{ .cols = 80, .rows = 16 });
    try testing.expectEqual(0, r.pan);
    try press(&r, .{ .code = .right });
    try testing.expectEqual(pan_cols, r.pan);
    _ = try r.draw(&canvas, .{ .cols = 80, .rows = 16 });
    try testing.expectEqual(pan_cols, r.pan);
}
