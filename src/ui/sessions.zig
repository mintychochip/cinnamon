//! Saved conversations, for `cin --continue` and `/resume`.
//!
//! Each is one private file: a header line that's cheap to list, then the
//! same state `/reload` carries. Whoever has a conversation open holds a
//! lock beside it, so two terminals can't overwrite each other's turns.

const std = @import("std");
const platform = @import("platform");
const posix = platform.posix;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;

const tui = @import("tui");

const config = @import("../config/config.zig");
const reload = @import("reload.zig");

pub const keep_ms = 30 * std.time.ms_per_day;
const max_title = 200;
const head_bytes = 16 * 1024;
const private_dir: Io.File.Permissions = @fromBackingInt(@as(posix.mode_t, 0o700));
const private_file: Io.File.Permissions = @fromBackingInt(@as(posix.mode_t, 0o600));

pub const Id = [16]u8;

const Header = struct {
    /// The reload handshake: another number means the state below may not
    /// mean the same thing, so it isn't offered.
    format: []const u8 = "",
    cwd: []const u8 = "",
    title: []const u8 = "",
    updated_ms: i64 = 0,
};

pub const Entry = struct { id: Id, title: []const u8, updated_ms: i64 };

const format = std.mem.trimEnd(u8, reload.handshake, "\n");

fn compatible(saved: []const u8) bool {
    // Only the number says what the state means, so a conversation outlives
    // a change of name. V6 lacks artifact baselines and V4/5 goal state.
    // Defaults are conservative.
    const mark = "-reload ";
    const at = std.mem.find(u8, saved, mark) orelse return false;
    const number = saved[at + mark.len ..];
    return at > 0 and number.len == 1 and number[0] >= '4' and number[0] <= format[format.len - 1];
}

test "the number decides which saved conversations open" {
    for ([_][]const u8{ "sairen-reload 4", "sairen-reload 8", "other-reload 6" }) |saved| try std.testing.expect(compatible(saved));
    for ([_][]const u8{ "sairen-reload 3", "sairen-reload 9", "sairen-reload 77", "-reload 7", "" }) |saved| try std.testing.expect(!compatible(saved));
}

pub const Store = struct {
    gpa: Allocator,
    io: Io,
    /// Null without a state directory: nothing is saved or found.
    dir: ?[]const u8,
    cwd: []const u8,
    /// Off when the user turned local recording off.
    saving: bool = true,
    id: ?Id = null,
    held: ?Io.File = null,
    title_buf: [max_title]u8 = undefined,
    title_len: usize = 0,
    /// What the file already holds, so an idle prompt writes nothing.
    mark: ?u64 = null,
    cleaned: bool = false,
    warned: bool = false,

    pub fn deinit(s: *Store) void {
        s.reset();
    }

    /// The next save starts another conversation; this one stays on disk.
    pub fn reset(s: *Store) void {
        s.release();
        s.title_len = 0;
    }

    fn release(s: *Store) void {
        if (s.held) |file| file.close(s.io);
        s.held = null;
        s.id = null;
        s.mark = null;
    }

    fn newId(s: *Store) Id {
        var raw: [8]u8 = undefined;
        s.io.random(&raw);
        return std.fmt.bytesToHex(raw, .lower);
    }

    /// Names a new conversation before there's anything to save, for a
    /// client that has to be told. Nothing reaches the disk until then.
    pub fn begin(s: *Store) Id {
        s.reset();
        s.id = s.newId();
        return s.id.?;
    }

    pub fn title(s: *const Store) []const u8 {
        return if (s.title_len > 0) s.title_buf[0..s.title_len] else "Untitled";
    }

    pub fn entitle(s: *Store, text: []const u8) void {
        s.title_len = 0;
        const trimmed = std.mem.trim(u8, text, " \t\r\n");
        if (!std.unicode.utf8ValidateSlice(trimmed)) return;
        var it = std.unicode.Utf8View.initUnchecked(trimmed).iterator();
        while (it.nextCodepointSlice()) |raw| {
            const cp = std.unicode.utf8Decode(raw) catch unreachable;
            const shown = if (cp < 0x20 or (cp >= 0x7f and cp <= 0x9f)) " " else raw;
            if (s.title_len + shown.len > max_title) return;
            @memcpy(s.title_buf[s.title_len..][0..shown.len], shown);
            s.title_len += shown.len;
        }
    }

    fn fingerprint(state: reload.State) u64 {
        var hash: std.hash.Wyhash = .init(state.history.len);
        if (state.pinned) |p| {
            hash.update(p.provider orelse "");
            hash.update("\x00");
            hash.update(p.model orelse "");
        }
        state.recent_edits.fingerprint(&hash);
        if (state.evidence_goal) |goal| {
            hash.update("evidence-goal");
            hash.update(goal.objective);
            if (goal.clarified.len > 0) {
                hash.update("\x00clarified\x00");
                hash.update(goal.clarified);
            }
            hash.update(&.{ @intFromBool(goal.natural), @intFromBool(goal.semantic) });
            for (goal.status, goal.initial) |status, initial| {
                hash.update(&.{ @backingInt(status), @intFromBool(initial != null) });
                if (initial) |digest| hash.update(&digest);
            }
        }
        return hash.final();
    }

    pub fn save(s: *Store, state: reload.State) !void {
        if (s.mark == fingerprint(state)) return;
        _ = try s.write(state, "");
    }

    /// Leaves the full conversation on disk before compaction. What follows
    /// is saved as another one, under the same title. That holds when this
    /// fails too: an earlier save may be the fullest copy there is, and the
    /// summary mustn't replace it.
    pub fn archive(s: *Store, state: reload.State) !bool {
        errdefer s.release();
        if (!try s.write(state, " (before compacting)")) return false;
        s.release();
        return true;
    }

    /// Leaves a copy under another name, for a client whose session has to
    /// keep the one it was given.
    pub fn fork(s: *Store, state: reload.State, suffix: []const u8) !bool {
        const id, const held, const mark = .{ s.id, s.held, s.mark };
        s.id = null;
        s.held = null;
        defer {
            if (s.held) |file| file.close(s.io);
            s.id, s.held, s.mark = .{ id, held, mark };
        }
        return s.write(state, suffix);
    }

    fn write(s: *Store, state: reload.State, suffix: []const u8) !bool {
        const dir = s.dir orelse return false;
        if (!s.saving) return false;
        const mark = fingerprint(state);
        var arena_state: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const opened = try Io.Dir.cwd().createDirPathOpen(s.io, dir, .{ .permissions = private_dir });
        opened.close(s.io);
        if (s.held == null) {
            const id = s.id orelse s.newId();
            s.held = try s.lock(arena, id);
            s.id = id;
        }
        const header = try std.json.Stringify.valueAlloc(arena, Header{
            .format = format,
            .cwd = s.cwd,
            .title = try std.mem.concat(arena, u8, &.{ s.title(), suffix }),
            .updated_ms = Io.Clock.real.now(s.io).toMilliseconds(),
        }, .{});
        const body = try std.json.Stringify.valueAlloc(arena, state, .{});
        try config.save(s.io, try s.path(arena, s.id.?, ".json"), try std.mem.concat(arena, u8, &.{ header, "\n", body }));
        s.mark = mark;
        if (!s.cleaned) {
            s.cleaned = true;
            s.clean(arena) catch {};
        }
        return true;
    }

    /// Takes over a saved conversation, letting go of the current one only
    /// once the other is locked and readable. The state lives in `arena`.
    pub fn open(s: *Store, arena: Allocator, id: Id) !reload.State {
        if (s.dir == null) return error.FileNotFound;
        const held = try s.lock(arena, id);
        errdefer held.close(s.io);
        const text = try Io.Dir.cwd().readFileAlloc(s.io, try s.path(arena, id, ".json"), arena, .limited(reload.max_state_bytes));
        const end = std.mem.findScalar(u8, text, '\n') orelse return error.Unreadable;
        const header = std.json.parseFromSliceLeaky(Header, arena, text[0..end], .{ .ignore_unknown_fields = true }) catch return error.Unreadable;
        if (!compatible(header.format) or !std.mem.eql(u8, header.cwd, s.cwd)) return error.Unreadable;
        const state = std.json.parseFromSliceLeaky(reload.State, arena, text[end + 1 ..], .{}) catch return error.Unreadable;
        if (state.pinned == null) return error.Unreadable;
        s.reset();
        s.held = held;
        s.id = id;
        s.entitle(header.title);
        s.mark = fingerprint(state);
        return state;
    }

    /// Provider configs can borrow the pinned choice past the next switch.
    /// Keep only those fields and the unsent prompt in the long-lived arena.
    pub fn openForSwitch(s: *Store, scratch: Allocator, persistent: Allocator, id: Id) !reload.State {
        var state = try s.open(scratch, id);
        const pin = &state.pinned.?;
        if (pin.provider) |v| pin.provider = try persistent.dupe(u8, v);
        if (pin.model) |v| pin.model = try persistent.dupe(u8, v);
        if (pin.base_url) |v| pin.base_url = try persistent.dupe(u8, v);
        if (pin.thinking_levels) |v| pin.thinking_levels = try persistent.dupe(@TypeOf(v[0]), v);
        if (state.unsent) |v| state.unsent = try persistent.dupe(u8, v);
        return state;
    }

    /// The conversation a `/reload` was in. Losing the race for it only
    /// means the next turn is saved as another one.
    pub fn rejoin(s: *Store, name: []const u8) void {
        if (name.len != @sizeOf(Id)) return;
        var scratch: std.heap.ArenaAllocator = .init(s.gpa);
        defer scratch.deinit();
        _ = s.open(scratch.allocator(), name[0..@sizeOf(Id)].*) catch return;
        s.mark = null;
    }

    /// The latest conversation here that no other terminal has open.
    pub fn openLatest(s: *Store, arena: Allocator) !?reload.State {
        for (try s.list(arena)) |entry| {
            return s.open(arena, entry.id) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => continue,
            };
        }
        return null;
    }

    /// Conversations from this directory, newest first, without the one
    /// that's already open here.
    pub fn list(s: *Store, arena: Allocator) ![]const Entry {
        var found: std.ArrayList(Entry) = .empty;
        const dir_path = s.dir orelse return found.items;
        var dir = Io.Dir.cwd().openDir(s.io, dir_path, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => return found.items,
            else => return err,
        };
        defer dir.close(s.io);
        const buf = try arena.alloc(u8, head_bytes);
        var it = dir.iterate();
        while (try it.next(s.io)) |file| {
            const id = idOf(file.name) orelse continue;
            if (s.id) |own| if (std.mem.eql(u8, &own, &id)) continue;
            const start = dir.readFile(s.io, file.name, buf) catch continue;
            const end = std.mem.findScalar(u8, start, '\n') orelse continue;
            const header = std.json.parseFromSliceLeaky(Header, arena, start[0..end], .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch continue;
            if (!compatible(header.format) or !std.mem.eql(u8, header.cwd, s.cwd)) continue;
            try found.append(arena, .{ .id = id, .title = header.title, .updated_ms = header.updated_ms });
        }
        std.mem.sort(Entry, found.items, {}, newer);
        return found.items;
    }

    fn newer(_: void, a: Entry, b: Entry) bool {
        return a.updated_ms > b.updated_ms;
    }

    fn lock(s: *Store, arena: Allocator, id: Id) !Io.File {
        return Io.Dir.cwd().createFile(s.io, try s.path(arena, id, ".lock"), .{
            .truncate = false,
            .lock = .exclusive,
            .lock_nonblocking = true,
            .permissions = private_file,
        }) catch |err| switch (err) {
            error.WouldBlock => error.InUse,
            else => |e| e,
        };
    }

    fn path(s: *const Store, arena: Allocator, id: Id, ext: []const u8) ![]const u8 {
        return std.fmt.allocPrint(arena, "{s}/{s}{s}", .{ s.dir.?, &id, ext });
    }

    /// Conversations are private and add up, so untouched ones go.
    fn clean(s: *Store, arena: Allocator) !void {
        var dir = try Io.Dir.cwd().openDir(s.io, s.dir.?, .{ .iterate = true });
        defer dir.close(s.io);
        const oldest = Io.Clock.real.now(s.io).toMilliseconds() - keep_ms;
        var stale: std.ArrayList(Id) = .empty;
        var it = dir.iterate();
        while (try it.next(s.io)) |file| {
            const id = idOf(file.name) orelse continue;
            const stat = dir.statFile(s.io, file.name, .{}) catch continue;
            if (stat.mtime.toMilliseconds() < oldest) try stale.append(arena, id);
        }
        for (stale.items) |id| {
            const held = s.lock(arena, id) catch continue;
            defer held.close(s.io);
            Io.Dir.cwd().deleteFile(s.io, try s.path(arena, id, ".json")) catch continue;
            Io.Dir.cwd().deleteFile(s.io, try s.path(arena, id, ".lock")) catch {};
        }
    }
};

fn idOf(name: []const u8) ?Id {
    if (name.len != @sizeOf(Id) + ".json".len or !std.mem.endsWith(u8, name, ".json")) return null;
    for (name[0..@sizeOf(Id)]) |c| if (!std.ascii.isHex(c)) return null;
    return name[0..@sizeOf(Id)].*;
}

pub fn age(buf: []u8, ms: i64) []const u8 {
    const minutes: u64 = @intCast(@divFloor(@max(0, ms), std.time.ms_per_min));
    if (minutes == 0) return "just now";
    const amount, const unit = if (minutes < 60) .{ minutes, "m" } else if (minutes < 24 * 60) .{ minutes / 60, "h" } else .{ minutes / (24 * 60), "d" };
    return std.fmt.bufPrint(buf, "{d}{s} ago", .{ amount, unit }) catch unreachable;
}

const accent: tui.Style = .{ .fg = .cyan, .bold = true };
const border: tui.Style = .{ .fg = tui.colors.accent };
const dim: tui.Style = .{ .dim = true };

/// `/resume`, over the composer.
pub const Picker = struct {
    placement: tui.Modal.Placement = .top,
    arena: std.heap.ArenaAllocator,
    open: bool = false,
    /// Left for the session loop, which can redraw the transcript.
    chosen: ?Id = null,
    search: tui.SearchPicker(Entry, title) = .{},
    now_ms: i64 = 0,
    rows: ?tui.View = null,
    first: usize = 0,

    fn title(entry: Entry) []const u8 {
        return entry.title;
    }

    pub fn deinit(p: *Picker) void {
        p.arena.deinit();
    }

    /// False when there's nothing to pick.
    pub fn show(p: *Picker, store: *Store) !bool {
        p.rows = null;
        p.search = .{};
        p.open = false;
        _ = p.arena.reset(.free_all);
        p.search.items = try store.list(p.arena.allocator());
        p.now_ms = Io.Clock.real.now(store.io).toMilliseconds();
        p.open = p.search.items.len > 0;
        return p.open;
    }

    pub fn handle(p: *Picker, ev: tui.Event) !void {
        if (ev == .mouse) {
            if (!p.open or ev.mouse.action != .press) return;
            const hit = tui.mouseIn(p.rows orelse return, ev.mouse) orelse return;
            const n = p.search.results().len;
            switch (hit.button) {
                .left => if (hit.row < n -| p.first) {
                    p.search.selected = p.first + hit.row;
                },
                .wheel_up, .wheel_down => _ = tui.navigate(&p.search.selected, n, p.search.page, true, .{ .code = if (hit.button == .wheel_up) .up else .down }),
                else => {},
            }
            return;
        }
        // A filter edit can replace the results before the next frame.
        p.rows = null;
        if (ev == .key) {
            const key = ev.key;
            if (key.code == .escape or (key.code == .character and key.ctrl and key.char == 'c')) {
                p.open = false;
                return;
            }
            if (key.code == .enter) {
                const entry = p.search.current() orelse return;
                p.chosen = entry.id;
                p.open = false;
                return;
            }
        }
        try p.search.handle(p.arena.allocator(), ev);
    }

    pub fn draw(p: *Picker, canvas: *tui.Canvas, size: tui.Size) !tui.Position {
        const cols = @max(1, size.cols);
        p.rows = null;
        const entries = p.search.results();
        const selected = p.search.selected;
        const query = &p.search.query;
        if (size.rows < 5 or cols < 24) {
            p.search.page = 1;
            const editing = query.text.items.len != 0 and size.rows > 1;
            const frame = try canvas.begin(.{ .cols = cols, .rows = if (editing) 2 else 1 });
            const row: usize = @intFromBool(editing);
            _ = try frame.text(0, row, "› ", accent);
            _ = try tui.drawPreview(frame.sub(2, row, cols -| 2, 1), if (p.search.current()) |e| e.title else "No matches", .{});
            return .{ .row = 0, .col = if (editing) try query.draw(frame.sub(0, 0, cols, 1), accent) else 0 };
        }
        p.search.page = @min(10, size.rows - 4);
        const shown = @min(@max(1, entries.len), p.search.page);
        const frame = try canvas.begin(.{ .cols = cols, .rows = shown + 4 });
        const inner = try (tui.Panel{ .border = .rounded, .style = border }).draw(frame);
        const width = cols - 6;
        const content = inner.sub(2, 0, width, inner.rows);
        _ = try tui.drawPreview(content.sub(0, 0, width, 1), "Resume a conversation", .{ .bold = true });
        if (entries.len == 0) _ = try content.text(0, 1, "No matches", dim);
        const first = selected -| (shown - 1);
        for (entries[first..][0..@min(entries.len, shown)], first.., 1..) |entry, i, row| {
            const picked = i == selected;
            if (picked) _ = try content.text(0, row, "›", accent);
            var buf: [32]u8 = undefined;
            const when = age(&buf, p.now_ms - entry.updated_ms);
            const when_cols = tui.textWidth(when);
            _ = try tui.drawPreview(content.sub(2, row, width -| (when_cols + 4), 1), entry.title, if (picked) accent else .{});
            _ = try content.text(width - when_cols, row, when, dim);
        }
        p.first = first;
        p.rows = content.sub(0, 1, width, @min(entries.len, shown));
        errdefer p.rows = null;
        const footer = content.sub(0, inner.rows - 1, width, 1);
        if (query.text.items.len != 0) {
            _ = try footer.text(0, 0, "Filter: ", dim);
            const x = try query.draw(footer.sub(8, 0, width - 8, 1), accent);
            return .{ .row = shown + 2, .col = 11 + x };
        }
        _ = try tui.drawPreview(footer, "Type to filter · ↑↓ choose · Enter resume · Esc close", dim);
        return .{ .row = 2 + selected - first, .col = 3 };
    }
};

fn testStore(arena: Allocator, tmp: *const testing.TmpDir, cwd: []const u8) !Store {
    return .{ .gpa = testing.allocator, .io = testing.io, .dir = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}/sessions", .{tmp.sub_path}), .cwd = cwd };
}

test "a conversation comes back only here, and only while nobody has it open" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var a = try testStore(arena, &tmp, "/work");
    defer a.deinit();
    var b = try testStore(arena, &tmp, "/work");
    defer b.deinit();
    var other = try testStore(arena, &tmp, "/elsewhere");
    defer other.deinit();

    try testing.expectEqual(@as(?reload.State, null), try b.openLatest(arena));
    a.entitle("fix the\nparser");
    try a.save(.{ .pinned = .{ .model = "m" }, .history = ",{\"x\":1}", .next_id = 3, .inputs = &.{"bad \xff byte"} });
    try testing.expectEqual(@as(usize, 0), (try a.list(arena)).len);
    try testing.expectEqual(@as(usize, 0), (try other.list(arena)).len);
    const seen = try b.list(arena);
    try testing.expectEqualStrings("fix the parser", seen[0].title);
    try testing.expectError(error.InUse, b.open(arena, seen[0].id));
    try testing.expectEqual(@as(?reload.State, null), try b.openLatest(arena));

    a.reset();
    const state = (try b.openLatest(arena)).?;
    try testing.expectEqualStrings(",{\"x\":1}", state.history);
    try testing.expectEqual(@as(usize, 3), state.next_id);
    try testing.expectEqualStrings("bad \xff byte", state.inputs[0]);
    try testing.expectEqualStrings("fix the parser", b.title());

    // Another format is left alone rather than misread.
    const file = try b.path(arena, b.id.?, ".json");
    const id = b.id.?;
    b.reset();
    try config.save(testing.io, file, "{\"format\":\"sairen-reload 0\",\"cwd\":\"/work\"}\n{}");
    try testing.expectEqual(@as(usize, 0), (try b.list(arena)).len);
    try testing.expectError(error.Unreadable, b.open(arena, id));
}

test "switching and rejoining keep full session files out of the persistent arena" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var s = try testStore(arena.allocator(), &tmp, "/work");
    defer s.deinit();
    const history = try arena.allocator().alloc(u8, 24 * 1024);
    @memset(history, 10);
    try s.save(.{
        .pinned = .{ .provider = "custom", .model = "m", .base_url = "http://x", .thinking_levels = &.{.auto} },
        .history = history,
        .unsent = "retry",
    });
    const id = s.id.?;
    s.reset();
    var buf: [512]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buf);
    for (0..8) |_| {
        var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
        defer scratch.deinit();
        const state = try s.openForSwitch(scratch.allocator(), fixed.allocator(), id);
        try testing.expectEqualStrings(history, state.history);
        _ = scratch.reset(.free_all);
        const pin = state.pinned.?;
        try testing.expectEqualStrings("custom", pin.provider.?);
        try testing.expectEqualStrings("m", pin.model.?);
        try testing.expectEqualStrings("http://x", pin.base_url.?);
        try testing.expect(pin.thinking_levels.?[0] == .auto);
        try testing.expectEqualStrings("retry", state.unsent.?);
        s.reset();
        s.rejoin(&id);
        try testing.expectEqual(id, s.id.?);
        s.reset();
    }
}

test "a failed archive never lets the summary replace an earlier save" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var s = try testStore(arena, &tmp, "/work");
    defer s.deinit();
    s.entitle("long talk");
    try s.save(.{ .pinned = .{ .model = "m" }, .history = "full" });
    const full = s.id.?;
    s.gpa = testing.failing_allocator;
    try testing.expectError(error.OutOfMemory, s.archive(.{ .pinned = .{ .model = "m" }, .history = "full and more" }));
    s.gpa = testing.allocator;
    try s.save(.{ .pinned = .{ .model = "m" }, .history = "summary" });
    try testing.expect(!std.mem.eql(u8, &full, &s.id.?));
    try testing.expectEqualStrings("long talk", s.title());
    var other = try testStore(arena, &tmp, "/work");
    defer other.deinit();
    try testing.expectEqualStrings("full", (try other.open(arena, full)).history);
    try testing.expectEqualStrings("long talk", other.title());
}

test "resume mouse only selects rendered filtered rows" {
    var p: Picker = .{ .arena = .init(testing.allocator), .open = true, .search = .{ .items = &.{
        .{ .id = @splat('a'), .title = "other", .updated_ms = 0 },
        .{ .id = @splat('b'), .title = "match one", .updated_ms = 0 },
        .{ .id = @splat('c'), .title = "match two", .updated_ms = 0 },
        .{ .id = @splat('d'), .title = "match three", .updated_ms = 0 },
    } } };
    defer p.deinit();
    var canvas = tui.Canvas.init(testing.allocator);
    defer canvas.deinit();
    const size: tui.Size = .{ .cols = 24, .rows = 6 };
    const click: tui.Event = .{ .mouse = .{ .action = .press, .button = .left, .col = 3, .row = 3 } };
    _ = try p.draw(&canvas, size);
    try p.handle(.{ .paste = "match" });
    try p.handle(click);
    try testing.expectEqual(0, p.search.selected);
    _ = try p.draw(&canvas, size);
    try p.handle(.{ .mouse = .{ .action = .press, .button = .left, .col = 21, .row = 3 } });
    try p.handle(.{ .mouse = .{ .action = .release, .button = .left, .col = 3, .row = 3 } });
    try testing.expectEqual(0, p.search.selected);
    try p.handle(click);
    try testing.expectEqualStrings("match two", p.search.current().?.title);
    try p.handle(.{ .mouse = .{ .action = .press, .button = .wheel_down, .col = 3, .row = 2 } });
    try testing.expectEqual(2, p.search.selected);
    _ = try p.draw(&canvas, size);
    try p.handle(.{ .mouse = .{ .action = .press, .button = .left, .col = 3, .row = 2 } });
    try testing.expectEqual(1, p.search.selected);
    _ = try p.draw(&canvas, .{ .cols = 10, .rows = 2 });
    try p.handle(.{ .mouse = .{ .action = .press, .button = .wheel_up, .col = 3, .row = 2 } });
    try testing.expectEqual(1, p.search.selected);
    try testing.expect(p.open and p.chosen == null);
}

test "the resume picker chooses and fits small terminals" {
    var p: Picker = .{ .arena = .init(testing.allocator), .open = true, .now_ms = 3 * std.time.ms_per_hour, .search = .{ .items = &.{
        .{ .id = @splat('a'), .title = "first", .updated_ms = 0 },
        .{ .id = @splat('b'), .title = "second", .updated_ms = 0 },
    } } };
    defer p.deinit();
    var canvas = tui.Canvas.init(testing.allocator);
    defer canvas.deinit();
    for ([_]tui.Size{ .{ .cols = 80, .rows = 16 }, .{ .cols = 24, .rows = 5 }, .{ .cols = 10, .rows = 2 } }) |size| {
        _ = try p.draw(&canvas, size);
        try testing.expect(canvas.rows <= size.rows);
    }
    try p.handle(.{ .paste = "SECOND!" });
    try p.handle(.{ .key = .{ .code = .enter } });
    try testing.expect(p.open and p.chosen == null);
    _ = try p.draw(&canvas, .{ .cols = 24, .rows = 5 });
    _ = try p.draw(&canvas, .{ .cols = 10, .rows = 2 });
    try p.handle(.{ .key = .{ .code = .backspace } });
    try p.handle(.{ .key = .{ .code = .enter } });
    try testing.expect(!p.open);
    try testing.expectEqualStrings("bbbbbbbbbbbbbbbb", &p.chosen.?);
}

test "recent edits belong only to the saved conversation; legacy and invalid metadata start empty" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var s = try testStore(arena, &tmp, "/work");
    defer s.deinit();
    var state: reload.State = .{ .pinned = .{ .model = "m" }, .history = "history" };
    try s.save(state);
    state.recent_edits.remember(&.{"src/a.zig"}, 42);
    try s.save(state);
    const id = s.id.?;
    s.reset();
    const restored = (try s.openLatest(arena)).?;
    try testing.expectEqualStrings(try state.recent_edits.mail(arena, "ping"), try restored.recent_edits.mail(arena, "ping"));

    s.reset();
    try s.save(.{ .pinned = state.pinned, .history = "other" });
    const other = s.id.?;
    const file = try s.path(arena, other, ".json");
    s.reset();
    for ([_][]const u8{
        "",
        \\,"recent_edits":{"count":999,"next":999}
        ,
        \\,"recent_edits":[{"path":"a","turn":1},{"path":"b","turn":-1}]
        ,
        \\,"recent_edits":[{"path":"bad\u0000path","turn":1}]
        ,
    }) |metadata| {
        _ = try s.open(arena, id);
        try config.save(testing.io, file, try std.mem.concat(arena, u8, &.{
            "{\"format\":\"sairen-reload 4\",\"cwd\":\"/work\"}\n",
            "{\"pinned\":{\"model\":\"m\"},\"history\":\"other\"",
            metadata,
            "}",
        }));
        const switched = (try s.openLatest(arena)).?;
        try testing.expectEqualStrings("other", switched.history);
        try testing.expectEqualStrings("ping", try switched.recent_edits.mail(arena, "ping"));
    }
}

test "goal changes are saved even without a chat turn; v5 sessions have no goal" {
    var storage = std.heap.ArenaAllocator.init(testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var s = try testStore(arena, &tmp, "/work");
    defer s.deinit();
    var state: reload.State = .{ .pinned = .{ .model = "m" }, .history = "same" };
    try s.save(state);
    const id = s.id.?;
    state.evidence_goal = .{ .objective = "check diff" };
    try s.save(state);
    state.evidence_goal.?.status[0] = .failed;
    try s.save(state);
    state.evidence_goal.?.clarified = "concrete parser fix";
    try s.save(state);
    s.reset();
    const reopened = (try s.open(arena, id)).evidence_goal.?;
    try testing.expect(reopened.status[0] == .failed);
    try testing.expectEqualStrings("check diff", reopened.objective);
    try testing.expectEqualStrings("concrete parser fix", reopened.clarified);
    state.evidence_goal = null;
    try s.save(state);
    s.reset();
    try testing.expect((try s.open(arena, id)).evidence_goal == null);
    s.reset();
    try config.save(testing.io, try s.path(arena, id, ".json"),
        \\{"format":"sairen-reload 5","cwd":"/work"}
        \\{"pinned":{"model":"m"},"history":"old"}
    );
    try testing.expect((try s.open(arena, id)).evidence_goal == null);
}
