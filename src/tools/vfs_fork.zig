//! Forks, checkpoints and rollback for `m.vfs`.
//!
//! A saved state is an ordered list of frozen upper directories. Saving never
//! copies: the writable directory joins that list and an empty one replaces
//! it, so a fork costs the same whatever the layer holds. Directories stay in
//! the layer that wrote them. `refs/` there names every layer that still reads
//! them, itself included, and `rmdir refs` succeeds for exactly one releaser.
//! The caller holds the layer's flock throughout.
const std = @import("std");
const platform = @import("platform");
const vfs = @import("vfs.zig");
const baseline = @import("vfs_baseline.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Str = []const u8;
const eql = std.mem.eql;

/// The kernel takes all directory paths in one page of mount options.
const max_depth = 32;
const first = "start";

pub const Save = struct {
    name: Str,
    created_ms: i64,
    /// The upper directory supplies the project root's permission bits.
    mode: u32,
    lowers: []const Str,
};

pub const State = struct {
    /// Writable directory inside this layer.
    upper: Str,
    /// Frozen `ID/upper` directories, newest first.
    lowers: []const Str,
    /// Layer holding the snapshot baseline; empty in live mode.
    base: Str,
    fork_of: Str,
    /// Checkpoint the writable directory started from.
    at: Str,
    next: u32,
    saves: []const Save,
};

pub const Policy = struct {
    read_only: []const Str = &.{},
    deny: []const Str = &.{},
};

/// Whether every rule in `outer` also holds in `inner`.
pub fn keepsPolicy(inner: ?Policy, outer: ?Policy) bool {
    const want = outer orelse return true;
    const have = inner orelse Policy{};
    return containsAll(have.read_only, want.read_only) and containsAll(have.deny, want.deny);
}

fn containsAll(have: []const Str, want: []const Str) bool {
    for (want) |glob| {
        for (have) |other| {
            if (eql(u8, glob, other)) break;
        } else return false;
    }
    return true;
}

/// Parse `--read-only GLOB` and `--deny GLOB` pairs, added to `inherited`.
pub fn parsePolicy(arena: Allocator, args: []const Str, inherited: ?Policy) !?Policy {
    if (args.len % 2 != 0) return error.InvalidArguments;
    if (args.len == 0) return inherited;
    var read_only: std.ArrayList(Str) = .empty;
    var deny: std.ArrayList(Str) = .empty;
    if (inherited) |policy| {
        try read_only.appendSlice(arena, policy.read_only);
        try deny.appendSlice(arena, policy.deny);
    }
    var i: usize = 0;
    while (i < args.len) : (i += 2) {
        const glob = std.mem.cutSuffix(u8, args[i + 1], "/") orelse args[i + 1];
        if (glob.len == 0 or glob.len > 1024) return error.InvalidPolicy;
        for (glob) |c| if (std.ascii.isControl(c)) return error.InvalidPolicy;
        if (!std.unicode.utf8ValidateSlice(glob)) return error.InvalidPolicy;
        var parts = std.mem.splitScalar(u8, glob, '/');
        while (parts.next()) |part| {
            for ([_]Str{ "", ".", "..", ".git" }) |bad| if (eql(u8, part, bad)) return error.InvalidPolicy;
            // Refuse shell forms the matcher would take literally: a rule
            // that protects nothing is worse than an error.
            if (std.mem.indexOfAny(u8, part, "{}\\") != null) return error.UnsupportedGlob;
            if (!eql(u8, part, "**") and std.mem.indexOf(u8, part, "**") != null) return error.UnsupportedGlob;
        }
        const list = if (eql(u8, args[i], "--read-only")) &read_only else if (eql(u8, args[i], "--deny")) &deny else return error.InvalidArguments;
        try list.append(arena, glob);
    }
    if (read_only.items.len + deny.items.len > 64) return error.InvalidPolicy;
    return .{ .read_only = read_only.items, .deny = deny.items };
}

fn openTree(io: Io, tmp: Io.Dir, id: Str, name: Str) !Io.Dir {
    const dir = try vfs.openLayer(io, tmp, id);
    defer dir.close(io);
    return vfs.openOwned(io, dir, name);
}

fn validUpper(name: Str) bool {
    if (eql(u8, name, "upper")) return true;
    const n = std.mem.cutPrefix(u8, name, "upper.") orelse return false;
    if (n.len == 0) return false;
    for (n) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

fn ownerOf(lower: Str) !Str {
    const id, const name = std.mem.cutScalar(u8, lower, '/') orelse return error.InvalidMetadata;
    if (!vfs.validId(id) or !validUpper(name)) return error.InvalidMetadata;
    return id;
}

/// Reject a layer whose directories are gone before anything mounts it.
pub fn validate(io: Io, tmp: Io.Dir, rec: vfs.Record) !void {
    const st = rec.state orelse return;
    if (!validUpper(st.upper) or st.lowers.len > max_depth or st.saves.len == 0 or
        rec.snapshot != (st.base.len != 0)) return error.InvalidMetadata;
    if (st.fork_of.len != 0 and !vfs.validId(st.fork_of)) return error.InvalidMetadata;
    for (st.saves) |save| for (save.lowers) |lower| {
        _ = try ownerOf(lower);
    };
    for (st.lowers) |lower| {
        const id = try ownerOf(lower);
        (openTree(io, tmp, id, lower[id.len + 1 ..]) catch return error.MissingSavedState).close(io);
    }
}

/// Lines for the mount: mode, policy marker, upper, baseline, frozen uppers.
pub fn printStack(out: *Io.Writer, rec: vfs.Record) !void {
    const upper = if (rec.state) |st| st.upper else "upper";
    const base = if (rec.state) |st| (if (st.base.len != 0) st.base else rec.id) else rec.id;
    const path = "/tmp/" ++ vfs.prefix;
    try out.print("{s}\n{s}\n" ++ path ++ "{s}/{s}\n" ++ path ++ "{s}/base\n", .{
        if (rec.snapshot) "snapshot" else "live", if (rec.policy == null) "-" else "policy", rec.id, upper, base,
    });
    if (rec.state) |st| for (st.lowers) |lower| try out.print(path ++ "{s}\n", .{lower});
}

pub fn printCheckpoints(out: *Io.Writer, rec: vfs.Record) !void {
    const st = rec.state orelse return out.print("{s} created_ms={d} current\n", .{ first, rec.created_ms });
    for (st.saves) |save| try out.print("{s} created_ms={d}{s}\n", .{
        save.name, save.created_ms, if (eql(u8, save.name, st.at)) " current" else "",
    });
}

fn modeOf(io: Io, tmp: Io.Dir, id: Str, name: Str) !u32 {
    const dir = try vfs.openLayer(io, tmp, id);
    defer dir.close(io);
    const stat = try dir.statFile(io, name, .{ .follow_symlinks = false });
    return platform.modeBits(stat.permissions) & 0o7777;
}

/// The state a layer had before it was ever saved or forked. `upper` and
/// `work` are created together, so `work` still has the original mode.
fn stateOf(arena: Allocator, io: Io, tmp: Io.Dir, rec: vfs.Record) !State {
    return rec.state orelse .{
        .upper = "upper",
        .lowers = &.{},
        .base = if (rec.snapshot) rec.id else "",
        .fork_of = "",
        .at = first,
        .next = 1,
        .saves = try arena.dupe(Save, &.{.{
            .name = first,
            .created_ms = rec.created_ms,
            .mode = try modeOf(io, tmp, rec.id, "work"),
            .lowers = &.{},
        }}),
    };
}

/// Registry replacement is the commit point; an unused directory left by a
/// crash before it is skipped here and removed with the layer.
fn freshUpper(arena: Allocator, io: Io, dir: Io.Dir, st: *State, mode: u32) !void {
    while (true) {
        const name = try std.fmt.allocPrint(arena, "upper.{d}", .{st.next});
        st.next += 1;
        dir.createDir(io, name, platform.withMode(0o700)) catch |e| switch (e) {
            error.PathAlreadyExists => continue,
            else => return e,
        };
        try dir.setFilePermissions(io, name, platform.withMode(@intCast(mode)), .{});
        st.upper = name;
        return;
    }
}

fn isEmpty(io: Io, dir: Io.Dir, name: Str) bool {
    // An unreadable root was changed by the layer: save it.
    const upper = dir.openDir(io, name, .{ .iterate = true, .follow_symlinks = false }) catch return false;
    defer upper.close(io);
    var it = upper.iterate();
    return (it.next(io) catch return false) == null;
}

/// Move the writable directory onto the frozen list. An unedited layer has
/// nothing to save, so forking it repeatedly never deepens the stack.
fn freeze(arena: Allocator, io: Io, tmp: Io.Dir, rec: vfs.Record, st: *State) !u32 {
    const dir = try vfs.openLayer(io, tmp, rec.id);
    defer dir.close(io);
    const mode = try modeOf(io, tmp, rec.id, st.upper);
    const before = if (st.lowers.len == 0) st.saves[0].mode else blk: {
        const id = try ownerOf(st.lowers[0]);
        break :blk try modeOf(io, tmp, id, st.lowers[0][id.len + 1 ..]);
    };
    if (mode == before and isEmpty(io, dir, st.upper)) return mode;
    if (st.lowers.len == max_depth) return error.TooManySavedStates;
    const frozen = try std.fmt.allocPrint(arena, "{s}/{s}", .{ rec.id, st.upper });
    try freshUpper(arena, io, dir, st, mode);
    st.lowers = try std.mem.concat(arena, Str, &.{ &.{frozen}, st.lowers });
    return mode;
}

fn commit(arena: Allocator, io: Io, tmp: Io.Dir, rec: vfs.Record) !void {
    const dir = try vfs.openLayer(io, tmp, rec.id);
    defer dir.close(io);
    const pending = vfs.registry ++ ".new";
    dir.deleteFile(io, pending) catch |e| if (e != error.FileNotFound) return e;
    try vfs.writeRecord(arena, io, dir, pending, rec);
    try dir.rename(pending, dir, vfs.registry, io);
}

fn findSave(st: State, name: Str) ?Save {
    for (st.saves) |save| if (eql(u8, save.name, name)) return save;
    return null;
}

pub fn checkpoint(arena: Allocator, io: Io, tmp: Io.Dir, rec: vfs.Record, wanted: ?Str) !Str {
    var st = try stateOf(arena, io, tmp, rec);
    var name = wanted orelse "";
    if (wanted != null) {
        if (name.len == 0 or name.len > 64 or name[0] == '-') return error.InvalidCheckpointName;
        for (name) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "._-", c) == null) return error.InvalidCheckpointName;
        if (findSave(st, name) != null) return error.CheckpointExists;
    } else {
        var n = st.saves.len;
        while (name.len == 0 or findSave(st, name) != null) : (n += 1) name = try std.fmt.allocPrint(arena, "c{d}", .{n});
    }
    const mode = try freeze(arena, io, tmp, rec, &st);
    st.saves = try std.mem.concat(arena, Save, &.{ st.saves, &.{.{
        .name = name,
        .created_ms = Io.Clock.real.now(io).toMilliseconds(),
        .mode = mode,
        .lowers = st.lowers,
    }} });
    st.at = name;
    var saved = rec;
    saved.state = st;
    try commit(arena, io, tmp, saved);
    return name;
}

pub const Rollback = struct { name: Str, discarded: Str };

/// Without a name, return to wherever the current edits started. Checkpoints
/// are never dropped, so a later one can still be restored.
pub fn rollback(arena: Allocator, io: Io, tmp: Io.Dir, rec: vfs.Record, name: ?Str) !Rollback {
    var st = try stateOf(arena, io, tmp, rec);
    const save = findSave(st, name orelse st.at) orelse return error.UnknownCheckpoint;
    const discarded = st.upper;
    const dir = try vfs.openLayer(io, tmp, rec.id);
    defer dir.close(io);
    try freshUpper(arena, io, dir, &st, save.mode);
    st.lowers = save.lowers;
    st.at = save.name;
    var saved = rec;
    saved.state = st;
    try commit(arena, io, tmp, saved);
    return .{ .name = save.name, .discarded = discarded };
}

/// Every layer whose directories this state can still mount.
fn owners(arena: Allocator, st: State) ![]const Str {
    var ids: std.StringArrayHashMapUnmanaged(void) = .empty;
    if (st.base.len != 0) try ids.put(arena, st.base, {});
    for (st.lowers) |lower| try ids.put(arena, try ownerOf(lower), {});
    for (st.saves) |save| for (save.lowers) |lower| try ids.put(arena, try ownerOf(lower), {});
    return ids.keys();
}

fn hold(io: Io, dir: Io.Dir, id: Str) !void {
    const refs = try vfs.openOwned(io, dir, "refs");
    defer refs.close(io);
    const file = try refs.createFile(io, id, .{});
    file.close(io);
}

/// True for the one caller that dropped the last reference.
fn letGo(arena: Allocator, io: Io, tmp: Io.Dir, owner: Str, id: Str) !bool {
    const dir = vfs.openLayer(io, tmp, owner) catch |e| return if (e == error.FileNotFound) false else e;
    defer dir.close(io);
    dir.deleteFile(io, try std.fmt.allocPrint(arena, "refs/{s}", .{id})) catch |e| if (e != error.FileNotFound) return e;
    dir.deleteDir(io, "refs") catch |e| return switch (e) {
        error.DirNotEmpty, error.FileNotFound => false,
        else => e,
    };
    return true;
}

pub fn fork(arena: Allocator, io: Io, tmp: Io.Dir, rec: vfs.Record, owner: Str) !Str {
    var st = try stateOf(arena, io, tmp, rec);
    const mode = try freeze(arena, io, tmp, rec, &st);
    if (rec.state != null or st.lowers.len != 0) {
        var saved = rec;
        saved.state = st;
        try commit(arena, io, tmp, saved);
    }

    var random: [10]u8 = undefined;
    io.random(&random);
    const letters = std.base64.standard_alphabet_chars[0..62];
    const id = try arena.alloc(u8, random.len);
    for (id, random) |*c, byte| c.* = letters[byte % letters.len];

    const now = Io.Clock.real.now(io).toMilliseconds();
    var child = rec;
    child.id = id;
    child.owner = owner;
    child.created_ms = now;
    child.state = .{
        .upper = "upper",
        .lowers = st.lowers,
        .base = st.base,
        .fork_of = rec.id,
        .at = first,
        .next = 1,
        .saves = try arena.dupe(Save, &.{.{ .name = first, .created_ms = now, .mode = mode, .lowers = st.lowers }}),
    };

    const name = try std.fmt.allocPrint(arena, vfs.prefix ++ "{s}", .{id});
    try tmp.createDir(io, name, platform.withMode(0o700));
    const sources = try owners(arena, child.state.?);
    errdefer {
        for (sources) |source| _ = letGo(arena, io, tmp, source, id) catch {};
        tmp.deleteTree(io, name) catch {};
    }
    const dir = try vfs.openLayer(io, tmp, id);
    defer dir.close(io);
    for ([_]Str{ "upper", "work" }) |sub| {
        try dir.createDir(io, sub, platform.withMode(0o700));
        try dir.setFilePermissions(io, sub, platform.withMode(@intCast(mode)), .{});
    }
    try dir.writeFile(io, .{ .sub_path = "root", .data = try std.mem.concat(arena, u8, &.{ rec.root, "\x00" }) });
    for (sources) |source| {
        const from = try vfs.openLayer(io, tmp, source);
        defer from.close(io);
        if (eql(u8, source, rec.id)) {
            from.createDir(io, "refs", platform.withMode(0o700)) catch |e| if (e != error.PathAlreadyExists) return e;
            try hold(io, from, rec.id);
        }
        try hold(io, from, id);
    }
    {
        // What the project was when the first of them was made, not now.
        const from = try vfs.openLayer(io, tmp, rec.id);
        defer from.close(io);
        baseline.inherit(from, dir);
    }
    // Registration makes the fork visible; its references already exist.
    try vfs.writeRecord(arena, io, dir, vfs.registry, child);
    return id;
}

/// Print each directory the caller must delete. A layer that forks still read
/// loses its registration and private edits, but keeps its frozen states.
pub fn release(arena: Allocator, io: Io, tmp: Io.Dir, out: *Io.Writer, rec: vfs.Record) !void {
    const path = "/tmp/" ++ vfs.prefix;
    const dir = try vfs.openLayer(io, tmp, rec.id);
    defer dir.close(io);
    const shared = if (dir.access(io, "refs", .{})) true else |_| false;
    if (rec.state != null or shared) try dir.deleteFile(io, vfs.registry);
    if (rec.state) |st| for (try owners(arena, st)) |owner| {
        if (!eql(u8, owner, rec.id) and try letGo(arena, io, tmp, owner, rec.id)) try out.print(path ++ "{s}\n", .{owner});
    };
    if (!shared or try letGo(arena, io, tmp, rec.id, rec.id)) return out.print(path ++ "{s}\n", .{rec.id});
    try dir.deleteFile(io, "root");
    try out.print(path ++ "{s}/{s}\n" ++ path ++ "{s}/work\n", .{ rec.id, if (rec.state) |st| st.upper else "upper", rec.id });
}

test "policies reject paths outside the project and inherit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]Str{ "", "/", "/etc", "../x", "a//b", "a/./b", ".git/config", "a\nb" }) |bad|
        try std.testing.expectError(error.InvalidPolicy, parsePolicy(a, &.{ "--deny", bad }, null));
    try std.testing.expectError(error.InvalidArguments, parsePolicy(a, &.{ "--allow", "x" }, null));
    try std.testing.expectEqual(null, try parsePolicy(a, &.{}, null));
    const policy = (try parsePolicy(a, &.{ "--read-only", "docs/", "--deny", "**/.env" }, .{ .deny = &.{"keys"} })).?;
    try std.testing.expectEqualStrings("docs", policy.read_only[0]);
    try std.testing.expectEqualStrings("keys", policy.deny[0]);
    try std.testing.expectEqualStrings("**/.env", policy.deny[1]);
}

test "forks share frozen states until the last reference goes" {
    if (@import("platform").is_windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const id = "A1b2C3d4E5";
    const name = vfs.prefix ++ id;
    for ([_]Str{ "", "/upper", "/work" }) |sub| {
        try tmp.dir.createDir(io, try std.mem.concat(a, u8, &.{ name, sub }), platform.withMode(0o700));
    }
    try tmp.dir.writeFile(io, .{ .sub_path = name ++ "/root", .data = "/repo\x00" });
    _ = try vfs.layer(a, io, tmp.dir, id, .{ .version = 1, .id = id, .root = "/repo", .created_ms = 1, .owner = "", .parent = "" });

    // Nothing to share yet: a fork of an unedited live layer stands alone.
    const plain = try fork(a, io, tmp.dir, try vfs.layer(a, io, tmp.dir, id, null), "");
    try std.testing.expectEqual(0, (try vfs.layer(a, io, tmp.dir, plain, null)).state.?.lowers.len);
    try std.testing.expect((try vfs.layer(a, io, tmp.dir, id, null)).state == null);

    try tmp.dir.writeFile(io, .{ .sub_path = name ++ "/upper/file", .data = "x" });
    const child = try fork(a, io, tmp.dir, try vfs.layer(a, io, tmp.dir, id, null), "");
    const twin = try fork(a, io, tmp.dir, try vfs.layer(a, io, tmp.dir, id, null), "");
    const rec = try vfs.layer(a, io, tmp.dir, id, null);
    try std.testing.expectEqual(1, rec.state.?.lowers.len);
    try std.testing.expectEqualStrings(id ++ "/upper", (try vfs.layer(a, io, tmp.dir, twin, null)).state.?.lowers[0]);

    var out: Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try release(a, io, tmp.dir, &out.writer, rec);
    try std.testing.expectEqualStrings("/tmp/" ++ name ++ "/upper.1\n/tmp/" ++ name ++ "/work\n", out.written());
    try std.testing.expectError(error.FileNotFound, vfs.layer(a, io, tmp.dir, id, null));
    out.clearRetainingCapacity();
    try release(a, io, tmp.dir, &out.writer, try vfs.layer(a, io, tmp.dir, child, null));
    try std.testing.expect(std.mem.indexOf(u8, out.written(), id) == null);
    out.clearRetainingCapacity();
    try release(a, io, tmp.dir, &out.writer, try vfs.layer(a, io, tmp.dir, twin, null));
    try std.testing.expect(std.mem.indexOf(u8, out.written(), id) != null);
}
