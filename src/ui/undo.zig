//! `/undo` and `/diff`: which turns changed files, and putting them back.
//!
//! Snapshots are taken by a child of sairen, so neither the prompt nor the
//! model's request waits for one. Only a turn's first tool does, and a
//! command the user runs right after a turn, because a snapshot has to be
//! done before anything else writes. One that isn't is no use to `/undo`.

const std = @import("std");
const platform = @import("platform");
const posix = platform.posix;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Env = std.process.Environ.Map;
const testing = std.testing;

const linux = @import("platform").linux;
const tui = @import("tui");

const Job = @import("../config/settings_job.zig").Job;
const interrupt = @import("../core/interrupt.zig");
const snapshot = @import("../core/snapshot.zig");
const Snapshot = snapshot.Snapshot;
const Trace = @import("../core/trace.zig");
const change = @import("../tools/change.zig");
const sandbox = @import("../tools/sandbox.zig");
const keep_ms = @import("sessions.zig").keep_ms;
const Output = @import("output.zig").Output;

/// How long a turn's first tool, or a command, waits for a snapshot.
const turn_wait_ms = 10_000;
const command_wait_ms = 5_000;
const poll_ms = 50;
const max_reply_bytes = 256 * 1024 * 1024;
const max_turns = 100;
const max_cards = 200;
const max_listed = 30;

const private_dir: Io.File.Permissions = @fromBackingInt(@as(posix.mode_t, 0o700));
const private_file: Io.File.Permissions = @fromBackingInt(@as(posix.mode_t, 0o600));

const dim: tui.Style = .{ .dim = true };
const accent: tui.Style = .{ .fg = .cyan, .bold = true };
const border: tui.Style = .{ .fg = tui.colors.accent };

/// Something for the transcript: a line, or a card in the look of an edit.
pub const Row = union(enum) {
    line: []const tui.Span,
    card: struct { text: []const u8, full: []const u8 },
};

const Turn = struct {
    before: Snapshot,
    after: Snapshot,
    /// A later turn couldn't be recorded, which `/undo` says before it goes
    /// past it.
    gap: bool = false,
    /// Some of its files couldn't be put back.
    tried: bool = false,
};

/// A turn that has ended and waits for the snapshot that comes after it.
const Pending = struct {
    turn: usize,
    before: Snapshot,
    ended: i96,
};

pub const History = struct {
    gpa: Allocator,
    io: Io,
    env: *const Env,
    out: *Output,
    /// Holds what lasts as long as the session.
    arena: std.heap.ArenaAllocator,
    /// This session's private directory, once there's a repository.
    dir: ?[]const u8 = null,
    lock: ?Io.File = null,

    job: ?Job = null,
    work: Work = .{ .kind = .before },
    /// Waiting for the running job; they share one index.
    queued: std.EnumSet(Kind) = .empty,

    in_turn: bool = false,
    /// Counts turns, so a snapshot can't be taken for another one's.
    turn: usize = 0,
    /// This turn could have changed files.
    ran: bool = false,
    /// It started changing them before the snapshot was there.
    missed: bool = false,
    /// Files the session began with, for `/diff`.
    base: ?Snapshot = null,
    base_late: bool = false,
    before: ?Snapshot = null,
    pending: ?Pending = null,
    now: ?Snapshot = null,
    turns: std.ArrayList(Turn) = .empty,
    /// Counts recorded turns, to tell one from another.
    recorded: usize = 0,
    /// `Turn.gap` when no turn has been recorded.
    gap: bool = false,

    /// Why the last snapshot failed, for the user.
    failure: ?[]const u8 = null,
    told: bool = false,
    wait_ms: i64 = turn_wait_ms,

    confirm: Confirm,

    /// In the order they run when several wait.
    const Kind = enum { after, before, now };

    /// The turn is the one a job was started for, or 0. A `before` counts
    /// only if it started after its turn did, since an older one can have
    /// read files before the user's latest edits. It still brings the index
    /// up to date, which makes the next one quick.
    const Work = struct { kind: Kind, turn: usize = 0 };

    pub fn init(gpa: Allocator, io: Io, env: *const Env, out: *Output) History {
        return .{ .gpa = gpa, .io = io, .env = env, .out = out, .arena = .init(gpa), .confirm = .{ .arena = .init(gpa) } };
    }

    /// Takes the session's private copies along.
    pub fn deinit(h: *History) void {
        h.stop();
        if (h.dir) |dir| {
            Io.Dir.cwd().deleteTree(h.io, dir) catch {};
            Io.Dir.cwd().deleteFile(h.io, h.lockPath(dir) catch "") catch {};
        }
        if (h.lock) |file| file.close(h.io);
        for ([_]*?Snapshot{ &h.base, &h.before, &h.now }) |s| drop(s);
        for (h.turns.items) |*t| {
            t.before.deinit();
            t.after.deinit();
        }
        h.turns.deinit(h.gpa);
        h.confirm.arena.deinit();
        h.arena.deinit();
    }

    /// Ends a snapshot in progress, git included. The next one starts over
    /// from what's in the index.
    pub fn stop(h: *History) void {
        h.abandon();
        h.queued = .empty;
        if (h.job) |*job| {
            if (comptime platform.is_windows) job.child.kill(h.io) else if (job.child.id) |pid| _ = linux.kill(-pid, .KILL);
            job.deinit(h.gpa, h.io);
        }
        h.job = null;
    }

    fn drop(s: *?Snapshot) void {
        if (s.*) |*snap| snap.deinit();
        s.* = null;
    }

    // -- Around a turn ----------------------------------------------------

    /// The first snapshot starts with the session, long before most first
    /// prompts are typed.
    pub fn begin(h: *History) void {
        if (h.available()) h.start(.before);
    }

    pub fn turnBegin(h: *History) void {
        h.in_turn = true;
        h.turn += 1;
        h.ran = false;
        h.missed = false;
        drop(&h.before);
        if (!h.available()) return;
        h.pump();
        h.start(.before);
    }

    /// Output's `background`: a snapshot that waits for another one starts
    /// while the model still answers, not when its first tool is waiting.
    pub fn tick(ctx: *anyopaque) void {
        const h: *History = @ptrCast(@alignCast(ctx));
        if (h.job != null) h.pump();
    }

    /// The agent's `before_tools`. Muse Code runs its own tools, so for that
    /// this comes before it starts, and everything after counts as the turn.
    pub fn wait(ctx: *anyopaque) void {
        const h: *History = @ptrCast(@alignCast(ctx));
        if (!h.in_turn or h.ran) return;
        switch (h.hold(ready)) {
            .done => {},
            // Nothing runs after this, so there's nothing to record.
            .stopped => return,
            .late => h.out.emit(.{ .notice = "this repository is still being read, so /undo won't cover this turn" }) catch {},
        }
        h.ran = true;
        // Whatever is still being read is about to change.
        h.missed = h.before == null;
        if (h.missed) {
            h.abandon();
            // It would only read what the turn is changing.
            h.queued.remove(.before);
        }
        if (h.base == null) h.base_late = true;
        // Last, right before the tool: what was saved until now isn't the
        // turn's, even if the snapshot was done long ago.
        if (h.before) |*before| before.began = snapshot.nextTick(h.io);
    }

    /// Before anything that isn't a turn changes files. Until the last
    /// turn's snapshot is done, a change would count as the turn's.
    pub fn close(h: *History) void {
        const how = h.hold(closed);
        if (h.pending == null) return;
        h.abandon();
        if (how == .late) h.out.emit(.{ .notice = "this repository is still being read, so /undo won't cover the last turn" }) catch {};
    }

    fn ready(h: *const History) bool {
        return h.before != null or h.job == null;
    }

    fn closed(h: *const History) bool {
        return h.pending == null or h.job == null;
    }

    fn hold(h: *History, until: *const fn (*const History) bool) enum { done, late, stopped } {
        const deadline = tui.session.milliseconds() + h.wait_ms;
        while (true) {
            h.pump();
            if (until(h)) return .done;
            if (interrupt.requested()) return .stopped;
            if (tui.session.milliseconds() >= deadline) return .late;
            var fds = [_]posix.pollfd{ h.watched(), undefined };
            if (h.out.composer != null) h.out.poll(&fds, poll_ms) catch return .late else _ = posix.poll(fds[0..1], poll_ms) catch return .late;
        }
    }

    pub fn turnEnd(h: *History) void {
        if (!h.in_turn) return;
        h.in_turn = false;
        h.queued.remove(.before);
        if (!h.ran) return drop(&h.before);
        h.abandon();
        if (h.before) |before| {
            h.pending = .{ .turn = h.turn, .before = before, .ended = snapshot.fileClock(h.io) };
            h.before = null;
        } else if (h.inRepository()) h.unrecorded();
        if (h.pending == null and h.base != null) return;
        if (h.available()) h.start(.after) else h.abandon();
    }

    /// Gives up on recording the last turn. A snapshot being taken for it
    /// may finish, but no longer counts.
    fn abandon(h: *History) void {
        if (h.pending) |*p| p.before.deinit() else return;
        h.pending = null;
        h.unrecorded();
    }

    fn unrecorded(h: *History) void {
        const n = h.turns.items.len;
        if (n > 0) h.turns.items[n - 1].gap = true else h.gap = true;
    }

    /// A failed snapshot, to be mentioned once.
    pub fn notice(h: *History) ?[]const u8 {
        h.pump();
        if (h.told or h.failure == null) return null;
        h.told = true;
        return h.failure;
    }

    // -- The child --------------------------------------------------------

    fn available(h: *History) bool {
        // A sandboxed command can give git here programs to run.
        // Putting files back safely needs inodes and atomic exchanges.
        if (platform.is_windows or sandbox.active != null) return false;
        if (!h.inRepository()) return false;
        if (h.dir != null) return true;
        h.open() catch |err| {
            h.fail("its private folder couldn't be made ({t})", .{err});
            return false;
        };
        return h.dir != null;
    }

    /// Looks for `.git` upward, so a session anywhere else never starts a
    /// process for this, and `git init` partway through a session counts.
    fn inRepository(h: *History) bool {
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const n = std.process.currentPath(h.io, &buf) catch return false;
        var dir: []const u8 = buf[0..n];
        while (true) {
            var path: [Io.Dir.max_path_bytes]u8 = undefined;
            const git = std.fmt.bufPrint(&path, "{s}/.git", .{dir}) catch return false;
            if (Io.Dir.cwd().statFile(h.io, git, .{})) |_| return true else |_| {}
            dir = std.fs.path.dirname(dir) orelse return false;
        }
    }

    fn lockPath(h: *History, dir: []const u8) ![]const u8 {
        return std.mem.concat(h.arena.allocator(), u8, &.{ dir, ".lock" });
    }

    fn open(h: *History) !void {
        const a = h.arena.allocator();
        const parent = try Trace.statePath(a, h.env, "undo");
        (try Io.Dir.cwd().createDirPathOpen(h.io, parent, .{ .permissions = private_dir })).close(h.io);
        var raw: [8]u8 = undefined;
        h.io.random(&raw);
        const dir = try std.fmt.allocPrint(a, "{s}/{s}", .{ parent, &std.fmt.bytesToHex(raw, .lower) });
        // Locked before the directory exists, or another session starting
        // up could take it for a leftover.
        h.lock = try Io.Dir.cwd().createFile(h.io, try h.lockPath(dir), .{ .lock = .exclusive, .lock_nonblocking = true, .permissions = private_file });
        try Io.Dir.cwd().createDir(h.io, dir, private_dir);
        h.dir = dir;
        h.clean(parent) catch {};
        h.cleanBackups(parent) catch {};
    }

    /// What `/undo` replaced is private and adds up, like conversations, so
    /// it's kept for as long as those are.
    fn cleanBackups(h: *History, parent: []const u8) !void {
        const a = h.arena.allocator();
        var dir = try Io.Dir.cwd().openDir(h.io, try snapshot.backupsDir(a, parent), .{ .iterate = true });
        defer dir.close(h.io);
        const oldest = Io.Clock.real.now(h.io).toMilliseconds() - keep_ms;
        var stale: std.ArrayList([]const u8) = .empty;
        var it = dir.iterate();
        while (try it.next(h.io)) |entry| {
            if (entry.kind != .directory) continue;
            const stat = dir.statFile(h.io, entry.name, .{ .follow_symlinks = false }) catch continue;
            if (stat.mtime.toMilliseconds() < oldest) try stale.append(a, try a.dupe(u8, entry.name));
        }
        for (stale.items) |name| dir.deleteTree(h.io, name) catch {};
    }

    /// Copies left by sessions that were killed. Whoever is alive holds a
    /// lock beside its directory.
    fn clean(h: *History, parent: []const u8) !void {
        const a = h.arena.allocator();
        var dir = try Io.Dir.cwd().openDir(h.io, parent, .{ .iterate = true });
        defer dir.close(h.io);
        var stale: std.ArrayList([]const u8) = .empty;
        var it = dir.iterate();
        while (try it.next(h.io)) |entry| {
            if (entry.kind == .directory and !std.mem.endsWith(u8, h.dir.?, entry.name)) try stale.append(a, try a.dupe(u8, entry.name));
        }
        for (stale.items) |name| {
            const lock = try std.mem.concat(a, u8, &.{ name, ".lock" });
            const held = dir.createFile(h.io, lock, .{ .truncate = false, .lock = .exclusive, .lock_nonblocking = true, .permissions = private_file }) catch continue;
            defer held.close(h.io);
            dir.deleteTree(h.io, name) catch continue;
            dir.deleteFile(h.io, lock) catch {};
        }
    }

    fn fail(h: *History, comptime fmt: []const u8, args: anytype) void {
        h.failure = std.fmt.allocPrint(h.arena.allocator(), fmt, args) catch return;
    }

    fn start(h: *History, kind: Kind) void {
        if (h.job != null) return h.queued.insert(kind);
        const work: Work = .{ .kind = kind, .turn = switch (kind) {
            .before => if (h.in_turn) h.turn else 0,
            .after => if (h.pending) |p| p.turn else 0,
            .now => 0,
        } };
        const phase: snapshot.Phase = if (kind == .before) .before else .after;
        var buf: [32]u8 = undefined;
        const args = [_][]const u8{ "--sairen-snapshot", @tagName(phase), h.dir.?, if (kind == .after and h.pending != null) std.fmt.bufPrint(&buf, "{d}", .{h.pending.?.ended}) catch unreachable else "" };
        var job = Job.start(h.gpa, h.io, h.env, if (args[3].len > 0) &args else args[0..3]) catch |err|
            return h.finish(work, null, @errorName(err));
        job.closeInput(h.io);
        h.job = job;
        h.work = work;
    }

    /// Collects a snapshot that's ready and starts the next. Never waits.
    fn pump(h: *History) void {
        while (h.job) |*job| {
            const ok = (job.poll(h.gpa, h.io) catch false) orelse return;
            const work = h.work;
            if (ok) {
                if (h.reply()) |snap| h.finish(work, snap, "") else |err| h.finish(work, null, @errorName(err));
            } else h.finish(work, null, job.output.items);
            job.deinit(h.gpa, h.io);
            h.job = null;
            for (std.enums.values(Kind)) |next| if (h.queued.contains(next)) {
                h.queued.remove(next);
                h.start(next);
                break;
            };
        }
    }

    fn reply(h: *History) !Snapshot {
        var arena: std.heap.ArenaAllocator = .init(h.gpa);
        defer arena.deinit();
        const path = try snapshot.replyPath(arena.allocator(), h.dir.?);
        const text = try Io.Dir.cwd().readFileAlloc(h.io, path, arena.allocator(), .limited(max_reply_bytes));
        return .parse(h.gpa, text);
    }

    fn finish(h: *History, work: Work, taken: ?Snapshot, why: []const u8) void {
        var snap = taken;
        defer drop(&snap);
        if (snap != null) h.failure = null else if (!std.mem.eql(u8, why, snapshot.outside)) h.fail("{s}", .{if (why.len > 0) why else "git stopped"});
        switch (work.kind) {
            .before => {
                const s = snap orelse return;
                if (h.base == null) h.base = s.clone(h.gpa) catch null;
                if (!h.in_turn or h.missed or work.turn != h.turn) return;
                drop(&h.before);
                h.before = s;
                snap = null;
            },
            .after => {
                if (snap) |*s| if (h.base == null) {
                    h.base = s.clone(h.gpa) catch null;
                };
                if (h.pending == null or h.pending.?.turn != work.turn) return;
                // Unless it gets recorded below.
                defer h.abandon();
                const s = snap orelse return;
                const first = h.pending.?.before;
                if (std.mem.eql(u8, first.tree, s.tree)) {
                    var arena: std.heap.ArenaAllocator = .init(h.gpa);
                    defer arena.deinit();
                    const skipped = snapshot.skippedChanges(arena.allocator(), &first, &s) catch return;
                    if (skipped.len == 0) {
                        // It changed nothing, which isn't a gap.
                        h.pending.?.before.deinit();
                        h.pending = null;
                        return;
                    }
                }
                if (h.turns.items.len == max_turns) {
                    var oldest = h.turns.orderedRemove(0);
                    oldest.before.deinit();
                    oldest.after.deinit();
                }
                h.turns.append(h.gpa, .{ .before = first, .after = s }) catch return;
                h.recorded += 1;
                h.pending = null;
                snap = null;
            },
            .now => {
                drop(&h.now);
                h.now = snap;
                snap = null;
            },
        }
    }

    fn watched(h: *History) posix.pollfd {
        const job = &h.job.?;
        const fd = if (!job.closed[0]) platform.fdOfHandle(job.child.stdout.?.handle) else if (!job.closed[1]) platform.fdOfHandle(job.child.stderr.?.handle) else -1;
        return .{ .fd = fd, .events = posix.POLL.IN, .revents = 0 };
    }

    /// False when it's still busy after a wait the user would notice.
    fn settle(h: *History) bool {
        const deadline = tui.session.milliseconds() + command_wait_ms;
        while (true) {
            h.pump();
            if (h.job == null) return true;
            if (tui.session.milliseconds() >= deadline) return false;
            var fds = [_]posix.pollfd{h.watched()};
            _ = posix.poll(&fds, poll_ms) catch {};
        }
    }

    /// Why neither command can work here, or null.
    fn unavailable(h: *History, a: Allocator) !?[]const Row {
        if (platform.is_windows) return try message(a, "/undo and /diff aren't available on Windows yet. Git can show and restore changes: git diff, git restore.");
        if (sandbox.active != null) return try message(a, "/undo and /diff are off in the sandbox, because they run git outside it.");
        if (!h.inRepository()) return try message(a, "This folder isn't in a git repository, so cinnamon can't track file changes here.");
        if (!h.settle()) return try message(a, "This repository is still being read. Try again in a moment.");
        if (h.base == null) return try message(a, try std.fmt.allocPrint(a, "File changes aren't being tracked: {s}.", .{h.failure orelse "the first snapshot comes with your next prompt"}));
        return null;
    }

    /// Whether changes made now could be undone, as far as is known.
    pub fn hopeful(h: *History) bool {
        return h.inRepository() and h.failure == null;
    }

    /// Which of these the next `/undo` won't put back, once the turn that
    /// wrote them has ended: all of them, unless that turn was the one
    /// recorded after `earlier` others. It asks what `/undo` itself does.
    pub fn uncovered(h: *History, a: Allocator, earlier: usize, paths: []const []const u8) ![]const []const u8 {
        if (h.dir == null or !h.settle() or h.recorded != earlier + 1) return paths;
        const last = &h.turns.items[h.turns.items.len - 1];
        var repo = snapshot.Repo.open(a, h.io, h.env, h.dir.?) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else paths;
        const plan = repo.plan(&last.before, &last.after) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else paths;
        var known: std.StringHashMapUnmanaged(void) = .empty;
        for (plan.items) |item| try known.put(a, item.path, {});
        var out: std.ArrayList([]const u8) = .empty;
        for (paths) |path| if (!known.contains(path)) try out.append(a, path);
        return out.items;
    }

    // -- /undo ------------------------------------------------------------

    /// Puts the question up, or says why there isn't one.
    pub fn ask(h: *History, a: Allocator) ![]const Row {
        if (try h.unavailable(a)) |rows| return rows;
        while (h.turns.items.len > 0) {
            const last = &h.turns.items[h.turns.items.len - 1];
            if (last.gap) {
                last.gap = false;
                return message(a, "The last turn's changes couldn't be recorded, so it can't be undone. /undo again looks at the turn before it.");
            }
            const c = &h.confirm;
            _ = c.arena.reset(.free_all);
            var repo = snapshot.Repo.open(c.arena.allocator(), h.io, h.env, h.dir.?) catch |err| return trouble(a, err);
            const plan = repo.plan(&last.before, &last.after) catch |err| {
                if (repo.why.len > 0) return message(a, try std.fmt.allocPrint(a, "The last turn's changes couldn't be read: {s}.", .{repo.why}));
                return trouble(a, err);
            };
            if (plan.items.len > 0) {
                c.show(plan, h.recorded);
                return &.{};
            }
            h.forget();
            // Already as it was, by an earlier undo or by hand.
            if (plan.left.len == 0) continue;
            var rows: std.ArrayList(Row) = .empty;
            try rows.appendSlice(a, try message(a, "Nothing from the last turn can be undone:"));
            try listLeft(&rows, a, plan.left, "left", false);
            if (h.turns.items.len > 0) try rows.appendSlice(a, try message(a, "/undo again looks at the turn before it."));
            return rows.items;
        }
        if (h.gap) return message(a, "Nothing to undo: the changes from the last turn couldn't be recorded.");
        return message(a, "Nothing to undo: no turn has changed files here since the last undo or the start of this session.");
    }

    fn trouble(a: Allocator, err: anyerror) ![]const Row {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return message(a, try std.fmt.allocPrint(a, "The last turn's changes couldn't be read ({t}).", .{err}));
    }

    fn forget(h: *History) void {
        var last = h.turns.pop().?;
        last.before.deinit();
        last.after.deinit();
    }

    /// After Enter. `note` is what the model should hear about it.
    pub fn apply(h: *History, a: Allocator, note: *[]const u8) ![]const Row {
        const c = &h.confirm;
        c.chosen = false;
        // Written while one is being taken, these files would count as
        // another turn's.
        if (!h.settle()) return message(a, "This repository is still being read, so nothing was undone. Try again in a moment.");
        // A message from another agent can start a turn behind the question.
        if (h.recorded != c.turn or h.turns.items.len == 0) return message(a, "Another turn has run since, so nothing was undone. Type /undo to look again.");
        const last = &h.turns.items[h.turns.items.len - 1];
        var repo = snapshot.Repo.open(a, h.io, h.env, h.dir.?) catch |err| return trouble(a, err);
        const done = repo.restore(&last.before, c.plan.items) catch |err| {
            if (err == error.OutOfMemory) return err;
            // Before the first file: nothing past that point can fail whole.
            return message(a, try std.fmt.allocPrint(a, "Nothing was undone ({t}).", .{err}));
        };
        const all_left = try std.mem.concat(a, snapshot.Left, &.{ c.plan.left, done.left.items });

        var rows: std.ArrayList(Row) = .empty;
        const n = done.restored.items.len;
        const ok = done.failed.items.len == 0;
        try rows.append(a, .{ .line = try a.dupe(tui.Span, &.{
            .{ .text = "  " },
            .{ .text = if (ok) "↶" else "✗", .style = .{ .fg = if (ok) .green else .red } },
            .{ .text = try std.fmt.allocPrint(a, " {s} {d} file{s} from the last turn", .{ if (ok) "Undid" else "Only undid", n, if (n == 1) "" else "s" }) },
        }) });
        // After a failure every file counts.
        const listed = if (ok) @min(n, max_listed) else n;
        for (done.restored.items[0..listed]) |item| try rows.append(a, try fileRow(a, if (item.before == null) "removed" else "restored", .{}, item.path, ""));
        if (listed < n) try rows.appendSlice(a, try message(a, try std.fmt.allocPrint(a, "  … and {d} more", .{n - listed})));
        try listLeft(&rows, a, done.failed.items, "not undone", true);
        try listLeft(&rows, a, all_left, "left alone", false);
        if (done.backup) |path| try rows.appendSlice(a, try message(a, try std.fmt.allocPrint(a, "The {s} versions are kept for 30 days in {s}", .{ if (done.rescued) "replaced and earlier" else "replaced", try snapshot.shown(a, path) })));

        if (n > 0) {
            var text: std.ArrayList(u8) = .empty;
            try text.print(a, "I used /undo. These files in {s} are back as they were before the last turn that changed them, so those edits are gone:\n", .{try snapshot.shown(a, repo.root)});
            for (done.restored.items[0..@min(n, 200)]) |item| try text.print(a, "- {s} ({s})\n", .{ try snapshot.shown(a, item.path), if (item.before == null) "removed" else "restored" });
            if (n > 200) try text.print(a, "- and {d} more\n", .{n - 200});
            const kept = try std.mem.concat(a, snapshot.Left, &.{ done.failed.items, all_left });
            if (kept.len > 0) {
                try text.appendSlice(a, "These were left as they are:\n");
                for (kept[0..@min(kept.len, 200)]) |l| try text.print(a, "- {s} ({s})\n", .{ try snapshot.shown(a, l.path), l.why });
            }
            if (done.backup) |path| try text.print(a, "The versions /undo replaced or removed are in {s}, only in case I ask for them.\n", .{try snapshot.shown(a, path)});
            try text.appendSlice(a, "Commits and other git state weren't touched. Read a file again before relying on what it held.");
            note.* = text.items;
        }
        // With files still to go, the same turn can be tried again, but not
        // forever, or one of them would keep every earlier turn out of reach.
        if (ok) h.forget() else if (n == 0 and last.tried) {
            h.forget();
            try rows.appendSlice(a, try message(a, if (h.turns.items.len > 0)
                "The rest of that turn can't be undone. /undo again looks at the turn before it."
            else
                "The rest of that turn can't be undone, and there's no earlier one."));
        } else last.tried = true;
        return rows.items;
    }

    // -- /diff ------------------------------------------------------------

    pub fn diff(h: *History, a: Allocator) ![]const Row {
        if (try h.unavailable(a)) |rows| return rows;
        drop(&h.now);
        h.start(.now);
        if (!h.settle()) return message(a, "This repository is still being read. Try again in a moment.");
        const now = if (h.now) |*s| s else return message(a, try std.fmt.allocPrint(a, "The files couldn't be read: {s}.", .{h.failure orelse "git stopped"}));
        const base = &h.base.?;
        var repo = snapshot.Repo.open(a, h.io, h.env, h.dir.?) catch |err| return trouble(a, err);
        const since: []const u8 = if (h.base_late) "since the first turn cinnamon could track" else "since this session started";
        const items = repo.changes(base.tree, now.tree) catch |err| return trouble(a, err);
        const skipped = try snapshot.skippedChanges(a, base, now);
        var rows: std.ArrayList(Row) = .empty;
        if (items.len == 0 and skipped.len == 0) return message(a, try std.fmt.allocPrint(a, "No files have changed {s}.", .{since}));
        var counts: [3]usize = @splat(0);
        for (items) |item| counts[if (item.before == null) 0 else if (item.after == null) 2 else 1] += 1;
        try rows.append(a, .{ .line = try a.dupe(tui.Span, &.{
            .{ .text = try std.fmt.allocPrint(a, "  Changes {s}", .{since}), .style = .{ .bold = true } },
            .{ .text = try std.fmt.allocPrint(a, "  {d} added, {d} changed, {d} deleted", .{ counts[0], counts[1], counts[2] }), .style = dim },
        }) });
        const text = if (items.len == 0) "" else repo.patch(base.tree, now.tree) catch |err| text: {
            if (err == error.OutOfMemory) return err;
            break :text "";
        };
        try cards(&rows, a, items, text);
        for (skipped) |s| try rows.append(a, try fileRow(a, "not shown", dim, s.path, s.reason()));
        return rows.items;
    }
};

/// Git's patch as cards, one for each hunk. Files past the limit, and
/// whatever has no lines to show, get a row with their name.
fn cards(rows: *std.ArrayList(Row), a: Allocator, items: []const snapshot.Item, text: []const u8) !void {
    const mark = "diff --git ";
    var lines = std.mem.splitScalar(u8, text, '\n');
    var line = lines.next();
    var made: usize = 0;
    for (items) |item| {
        const path = try snapshot.shown(a, item.path);
        // A file that became a link, or the reverse, is a removal and then
        // an addition.
        const sections: usize = if (item.before != null and item.after != null and (item.before.?.mode ^ item.after.?.mode) & linux.S.IFMT != 0) 2 else 1;
        const at = rows.items.len;
        var binary = false;
        for (0..sections) |_| {
            while (line) |l| : (line = lines.next()) if (std.mem.startsWith(u8, l, mark)) break;
            if (line != null) line = lines.next();
            while (line) |l| {
                if (std.mem.startsWith(u8, l, mark)) break;
                if (std.mem.startsWith(u8, l, "Binary files ")) binary = true;
                line = lines.next();
                if (!std.mem.startsWith(u8, l, "@@ ")) continue;
                var old: std.ArrayList([]const u8) = .empty;
                var new: std.ArrayList([]const u8) = .empty;
                while (line) |body| : (line = lines.next()) {
                    if (body.len == 0) break;
                    switch (body[0]) {
                        '-' => try old.append(a, body[1..]),
                        '+' => try new.append(a, body[1..]),
                        '\\' => {},
                        else => break,
                    }
                }
                made += 1;
                if (made > max_cards) continue;
                if (item.before == null) {
                    const content = try std.mem.join(a, "\n", try std.mem.concat(a, []const u8, &.{ new.items, &.{""} }));
                    const report = try change.encode(a, .{ .kind = .write, .path = path, .new = content }, 0);
                    const whole = try change.Report.parse(report).?.whole(a, content);
                    try rows.append(a, .{ .card = .{ .text = report, .full = if (whole) |w| w.lines else "" } });
                } else {
                    const card = try change.hunk(a, path, start(l, if (new.items.len == 0) '-' else '+'), old.items, new.items);
                    try rows.append(a, .{ .card = .{ .text = card.text, .full = card.full } });
                }
            }
        }
        const exec = item.before != null and item.after != null and sections == 1 and item.before.?.mode != item.after.?.mode;
        const why: []const u8 = if (exec)
            (if (item.after.?.mode == 0o100755) "now executable" else "no longer executable")
        else if (sections == 2)
            (if (item.after.?.mode == 0o120000) "now a symlink" else "no longer a symlink")
        else if (binary) "binary" else "";
        if (rows.items.len == at or why.len > 0 or item.after == null)
            try rows.insert(a, at, try fileRow(a, item.verb(), .{}, item.path, why));
    }
    if (made > max_cards) try rows.appendSlice(a, try message(a, try std.fmt.allocPrint(a, "The first {d} changes are shown in full; the rest have only their names.", .{max_cards})));
}

/// The line a hunk starts at on one side: "@@ -3,2 +4 @@".
fn start(header: []const u8, side: u8) usize {
    const at = std.mem.findScalar(u8, header, side) orelse return 1;
    const rest = header[at + 1 ..];
    const end = std.mem.findAny(u8, rest, ", ") orelse rest.len;
    return std.fmt.parseInt(usize, rest[0..end], 10) catch 1;
}

fn message(a: Allocator, text: []const u8) ![]const Row {
    const spans = try a.dupe(tui.Span, &.{.{ .text = try std.mem.concat(a, u8, &.{ "  ", text }), .style = dim }});
    return a.dupe(Row, &.{.{ .line = spans }});
}

fn fileRow(a: Allocator, verb: []const u8, style: tui.Style, path: []const u8, why: []const u8) !Row {
    return .{ .line = try a.dupe(tui.Span, &.{
        .{ .text = try std.fmt.allocPrint(a, "    {s:<10}  ", .{verb}), .style = if (std.meta.eql(style, tui.Style{})) dim else style },
        .{ .text = try snapshot.shown(a, path) },
        .{ .text = if (why.len > 0) try std.mem.concat(a, u8, &.{ "  ", why }) else "", .style = dim },
    }) };
}

fn listLeft(rows: *std.ArrayList(Row), a: Allocator, left: []const snapshot.Left, verb: []const u8, failed: bool) !void {
    for (left) |l| try rows.append(a, try fileRow(a, verb, if (failed) .{ .fg = .red } else dim, l.path, l.why));
}

/// What `/undo` is about to do, over the composer.
pub const Confirm = struct {
    placement: tui.Modal.Placement = .top,
    arena: std.heap.ArenaAllocator,
    open: bool = false,
    /// Left for the session loop, which can write to the transcript.
    chosen: bool = false,
    plan: snapshot.Plan = .{},
    /// `History.recorded` when it was asked, so a later one isn't undone by mistake.
    turn: usize = 0,
    viewport: tui.Viewport = .{},
    rows: ?tui.View = null,

    fn show(c: *Confirm, plan: snapshot.Plan, turn: usize) void {
        c.plan = plan;
        c.turn = turn;
        c.rows = null;
        c.viewport = .{};
        c.viewport.resize(c.count(), 1);
        c.chosen = false;
        c.open = true;
    }

    fn count(c: *const Confirm) usize {
        return c.plan.items.len + c.plan.left.len;
    }

    pub fn handle(c: *Confirm, ev: tui.Event) void {
        if (ev == .mouse) {
            if (!c.open or ev.mouse.action != .press) return;
            const hit = tui.mouseIn(c.rows orelse return, ev.mouse) orelse return;
            _ = c.viewport.handleKey(.{ .code = switch (hit.button) {
                .wheel_up => .up,
                .wheel_down => .down,
                else => return,
            } });
            return;
        }
        if (ev != .key) return;
        const key = ev.key;
        if (c.viewport.handleKey(key)) return;
        switch (tui.Dialog.handleKey(key)) {
            .pending => return,
            .cancel => c.open = false,
            .accept => {
                c.open = false;
                c.chosen = true;
            },
        }
    }

    pub fn draw(c: *Confirm, canvas: *tui.Canvas, size: tui.Size) !tui.Position {
        c.rows = null;
        const cols = @max(1, size.cols);
        var buf: [96]u8 = undefined;
        const n = c.plan.items.len;
        const s = if (n == 1) "" else "s";
        if (size.rows < 6 or cols < 24) {
            const frame = try canvas.begin(.{ .cols = cols, .rows = 1 });
            _ = try tui.drawPreview(frame, std.fmt.bufPrint(&buf, "Undo {d} file{s}? Enter/Esc", .{ n, s }) catch unreachable, accent);
            return .{ .row = 0, .col = 0 };
        }
        const total = c.count();
        const v = &c.viewport;
        v.resize(total, @min(12, size.rows - 5));
        const frame = try canvas.begin(.{ .cols = cols, .rows = v.page + 5 });
        var footer: [96]u8 = undefined;
        const dialog: tui.Dialog = .{
            .title = std.fmt.bufPrint(&buf, "Undo the last turn's changes to {d} file{s}?", .{ n, s }) catch unreachable,
            .subtitle = "Added files are removed, the others go back as they were",
            .footer = if (total > v.page) std.fmt.bufPrint(&footer, "Enter undo · Esc cancel · ↑↓ {d}–{d} of {d}", .{ v.top + 1, v.end(), total }) catch unreachable else "Enter undo · Esc cancel",
            .border_style = border,
        };
        const content = try dialog.draw(frame);
        const width = content.cols;
        if (total > v.page) try tui.drawScrollbar(frame.sub(cols - 2, content.y, 1, content.rows), total, v.top, dim);
        for (v.top..v.end(), 0..) |i, row| {
            var arena: std.heap.ArenaAllocator = .init(c.arena.child_allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const verb, const style: tui.Style, const path, const why = if (i < n) .{
                c.plan.items[i].verb(),
                @as(tui.Style, .{ .fg = if (c.plan.items[i].before == null) .green else if (c.plan.items[i].after == null) .red else .yellow }),
                c.plan.items[i].path,
                @as([]const u8, ""),
            } else .{ "left alone", dim, c.plan.left[i - n].path, c.plan.left[i - n].why };
            _ = try content.sub(0, row, width, 1).text(0, 0, verb, style);
            const name = try snapshot.shown(a, path);
            const text = if (why.len > 0) try std.mem.concat(a, u8, &.{ name, " · ", why }) else name;
            _ = try tui.drawPreview(content.sub(12, row, width -| 12, 1), text, if (i < n) .{} else dim);
        }
        c.rows = content;
        return .{ .row = 1, .col = 3 };
    }
};

test "the question lists everything, fits small terminals and only Enter agrees" {
    var items: [20]snapshot.Item = @splat(.{ .path = "src/\xff\x1b[2J a", .before = null, .after = .{ .mode = 0o100644, .oid = "1" } });
    items[1].before = items[1].after;
    items[2] = .{ .path = "gone", .before = items[1].before, .after = null };
    var c: Confirm = .{ .arena = .init(testing.allocator) };
    defer c.arena.deinit();
    c.show(.{ .items = &items, .left = &.{.{ .path = "mine", .why = "changed since" }} }, 1);
    var canvas = tui.Canvas.init(testing.allocator);
    defer canvas.deinit();
    for ([_]tui.Size{ .{ .cols = 10, .rows = 2 }, .{ .cols = 24, .rows = 6 }, .{ .cols = 80, .rows = 16 } }) |size| {
        _ = try c.draw(&canvas, size);
        try testing.expect(canvas.rows <= size.rows);
    }
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try canvas.write(&out.writer);
    for ([_][]const u8{ "added", "changed", "deleted", "\\xff\\x1b[2J a", "of 21" }) |text| try testing.expect(std.mem.find(u8, out.written(), text) != null);
    try testing.expect(std.mem.find(u8, out.written(), "█") != null);
    const down: tui.Event = .{ .mouse = .{ .action = .press, .button = .wheel_down, .row = 3, .col = 3 } };
    c.handle(.{ .mouse = .{ .action = .press, .button = .left, .row = 3, .col = 3 } });
    c.handle(.{ .mouse = .{ .action = .press, .button = .wheel_down, .row = 14, .col = 3 } });
    c.handle(.{ .mouse = .{ .action = .release, .button = .wheel_down, .row = 3, .col = 3 } });
    try testing.expect(c.open and !c.chosen and c.viewport.top == 0);
    c.handle(down);
    try testing.expectEqual(1, c.viewport.top);
    c.handle(.{ .mouse = .{ .action = .press, .button = .wheel_up, .row = 3, .col = 3 } });
    _ = try c.draw(&canvas, .{ .cols = 10, .rows = 2 });
    c.handle(down);
    try testing.expect(c.open and !c.chosen and c.viewport.top == 0);
    _ = try c.draw(&canvas, .{ .cols = 80, .rows = 16 });
    c.handle(.{ .key = .{ .code = .page_down } });
    try testing.expectEqual(10, c.viewport.top);
    c.handle(.{ .key = .{ .code = .page_up } });
    try testing.expectEqual(0, c.viewport.top);
    c.handle(.{ .key = .{ .code = .end } });
    _ = try c.draw(&canvas, .{ .cols = 80, .rows = 16 });
    try canvas.write(&out.writer);
    try testing.expect(std.mem.find(u8, out.written(), "mine · changed since") != null);
    c.handle(.{ .key = .{ .code = .character, .char = 'y' } });
    c.handle(.{ .key = .{ .code = .enter, .alt = true } });
    try testing.expect(c.open and !c.chosen);
    c.handle(.{ .key = .{ .code = .escape } });
    try testing.expect(!c.open and !c.chosen);
    c.show(c.plan, 1);
    c.handle(.{ .key = .{ .code = .enter } });
    try testing.expect(!c.open and c.chosen);
}

/// A history whose snapshots come from the test. The job is a process that
/// never finishes by itself.
const Bench = struct {
    env: Env,
    out: Output,
    text: std.Io.Writer.Discarding = .init(&.{}),
    h: History,

    fn init(b: *Bench) !void {
        b.* = .{ .env = .init(testing.allocator), .out = undefined, .h = undefined };
        b.out = .{ .mode = .text, .out = &b.text.writer, .err = &b.text.writer, .allocator = testing.allocator };
        b.h = .init(testing.allocator, testing.io, &b.env, &b.out);
        b.h.wait_ms = 20;
        interrupt.reset();
    }

    fn deinit(b: *Bench) void {
        b.h.deinit();
        b.out.deinit();
        b.env.deinit();
    }

    fn busy(b: *Bench, work: History.Work) !void {
        b.h.work = work;
        b.h.job = .{ .child = try std.process.spawn(testing.io, .{
            .argv = &.{ "sleep", "60" },
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
            .pgid = if (comptime platform.is_windows) null else 0,
        }) };
    }

    fn snap(tree: []const u8) Snapshot {
        return .{ .arena = .init(testing.allocator), .tree = tree };
    }

    fn pend(b: *Bench, turn: usize) void {
        b.h.pending = .{ .turn = turn, .before = snap("a"), .ended = 1 };
    }
};

test "a snapshot counts only for the turn it was taken for" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    const h = &b.h;
    h.in_turn = true;
    h.turn = 2;
    // From the start of the session, and from the turn before.
    h.finish(.{ .kind = .before }, Bench.snap("a"), "");
    h.finish(.{ .kind = .before, .turn = 1 }, Bench.snap("a"), "");
    try testing.expect(h.before == null and h.base != null);
    h.finish(.{ .kind = .before, .turn = 2 }, Bench.snap("b"), "");
    try testing.expectEqualStrings("b", h.before.?.tree);
    // The last turn's `after`, finishing when this one waits for its own.
    b.pend(2);
    h.finish(.{ .kind = .after, .turn = 1 }, Bench.snap("c"), "");
    h.finish(.{ .kind = .after }, null, "broken");
    try testing.expect(h.pending != null and h.turns.items.len == 0 and !h.gap);
    h.finish(.{ .kind = .after, .turn = 2 }, Bench.snap("d"), "");
    try testing.expect(h.pending == null and !h.gap);
    try testing.expectEqualStrings("d", h.turns.items[0].after.tree);
    // One that changed nothing leaves no trace, and one that failed does.
    b.pend(3);
    h.finish(.{ .kind = .after, .turn = 3 }, Bench.snap("a"), "");
    try testing.expect(h.turns.items.len == 1 and !h.turns.items[0].gap);
    b.pend(4);
    h.finish(.{ .kind = .after, .turn = 4 }, null, "broken");
    try testing.expect(h.turns.items.len == 1 and h.turns.items[0].gap and h.pending == null);
}

test "what was saved before the wait for the first tool ended isn't the turn's" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    const h = &b.h;
    h.in_turn = true;
    h.turn = 1;
    h.finish(.{ .kind = .before, .turn = 1 }, Bench.snap("a"), "");
    const saved = snapshot.fileClock(testing.io);
    History.wait(h);
    const first = h.before.?.began;
    try testing.expect(saved < first and first <= snapshot.fileClock(testing.io));
    // Only the turn's first tool, or its own files would look older too.
    History.wait(h);
    try testing.expectEqual(first, h.before.?.began);
}

test "undo skips a talk-only turn and steps back one recorded turn at a time" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    const h = &b.h;
    const trees = [_][]const u8{ "initial", "first", "second" };
    for (trees[0..2], trees[1..], 1..) |before, after, turn| {
        h.pending = .{ .turn = turn, .before = Bench.snap(before), .ended = 1 };
        h.finish(.{ .kind = .after, .turn = turn }, Bench.snap(after), "");
    }
    h.in_turn = true;
    h.turn = 3;
    h.finish(.{ .kind = .before, .turn = 3 }, Bench.snap("second"), "");
    h.turnEnd();
    try testing.expectEqual(2, h.turns.items.len);
    try testing.expectEqualStrings("first", h.turns.items[1].before.tree);
    h.forget();
    try testing.expectEqual(1, h.turns.items.len);
    try testing.expectEqualStrings("initial", h.turns.items[0].before.tree);
}

test "a snapshot nobody can wait for leaves a gap, not a wrong turn" {
    if (platform.is_windows) return error.SkipZigTest; // /undo is off there, and `sleep` isn't a Windows program
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    const h = &b.h;
    // The user's own command, right after a turn.
    b.pend(1);
    try b.busy(.{ .kind = .after, .turn = 1 });
    h.close();
    try testing.expect(h.pending == null and h.gap and h.job != null);
    h.finish(h.work, Bench.snap("b"), "");
    try testing.expectEqual(@as(usize, 0), h.turns.items.len);
    // Another turn's first tool.
    h.gap = false;
    b.pend(1);
    h.in_turn = true;
    h.turn = 2;
    History.wait(h);
    try testing.expect(h.pending == null and h.gap and h.missed);
    h.finish(.{ .kind = .before, .turn = 2 }, Bench.snap("c"), "");
    try testing.expect(h.before == null);
    // A reload that stops everything and then fails to start.
    h.gap = false;
    b.pend(2);
    h.stop();
    try testing.expect(h.pending == null and h.gap and h.job == null);
}

test "a patch becomes cards in the look of an edit" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const file: snapshot.Entry = .{ .mode = 0o100644, .oid = "1" };
    var rows: std.ArrayList(Row) = .empty;
    try cards(&rows, a, &.{
        .{ .path = "a", .before = file, .after = file },
        .{ .path = "bin", .before = file, .after = file },
        .{ .path = "gone", .before = file, .after = null },
        .{ .path = "new", .before = null, .after = file },
        .{ .path = "tool", .before = file, .after = .{ .mode = 0o100755, .oid = "1" } },
    },
        \\diff --git a/a b/a
        \\--- a/a
        \\+++ b/a
        \\@@ -2 +2,2 @@ x
        \\-diff --git
        \\+two
        \\+2
        \\@@ -9 +9,0 @@
        \\-nine
        \\\ No newline at end of file
        \\diff --git a/bin b/bin
        \\Binary files a/bin and b/bin differ
        \\diff --git a/gone b/gone
        \\@@ -1 +0,0 @@
        \\-x
        \\diff --git a/new b/new
        \\@@ -0,0 +1 @@
        \\+x
        \\diff --git a/tool b/tool
        \\old mode 100644
        \\new mode 100755
        \\
    );
    const expected = [_][]const u8{ "-diff --git\t+two\t+2", "-nine", "bin  binary", "gone", "-x", "+x", "tool  now executable" };
    try testing.expectEqual(expected.len, rows.items.len);
    for (expected, rows.items) |want, row| switch (row) {
        .card => |c| try testing.expectEqualStrings(want, change.Report.parse(c.text).?.lines),
        .line => |spans| try testing.expectEqualStrings(want, try std.mem.concat(a, u8, &.{ spans[1].text, spans[2].text })),
    };
    try testing.expectEqual(@as(usize, 9), change.Report.parse(rows.items[1].card.text).?.line);
}
