const std = @import("std");
const platform = @import("platform");
const posix = platform.posix;
const attempts = @import("attempts.zig");
const baseline = @import("vfs_baseline.zig");
const forks = @import("vfs_fork.zig");
const Io = std.Io;
const linux = @import("platform").linux;
const Str = []const u8;
const Env = std.process.Environ.Map;
pub const prefix = "sairen-vfs.";
pub const registry = "registry.json";
const limit = 64 * 1024;
const eql = std.mem.eql;

pub const Record = struct {
    version: u8,
    id: Str,
    root: Str,
    created_ms: i64,
    owner: Str,
    parent: Str,
    snapshot: bool = false,
    // Absent on plain layers, which keeps their metadata in the first format.
    state: ?forks.State = null,
    policy: ?forks.Policy = null,
};

pub fn validId(id: Str) bool {
    if (id.len != 10) return false;
    for (id) |c| if (!std.ascii.isAlphanumeric(c)) return false;
    return true;
}

fn checkOwned(fd: linux.fd_t, kind: u16) !void {
    var stat: linux.Statx = undefined;
    if (linux.statx(fd, "", linux.AT.EMPTY_PATH, .BASIC_STATS, &stat) != 0 or
        !stat.mask.UID or stat.uid != linux.geteuid() or
        !stat.mask.TYPE or stat.mode & linux.S.IFMT != kind) return error.InvalidLayer;
}

// Check the open descriptor, not a path that could change before open.
// NONBLOCK prevents a FIFO masquerading as metadata from stalling list.
fn read(io: Io, dir: Io.Dir, name: Str, buf: []u8) !Str {
    const file: Io.File = .{
        .handle = platform.fileHandle(try posix.openat(platform.fdOfHandle(dir.handle), name, .{ .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true, .NOCTTY = true }, 0)),
        .flags = .{ .nonblocking = true },
    };
    defer file.close(io);
    try checkOwned(platform.fdOfHandle(file.handle), linux.S.IFREG);
    const n = try file.readPositionalAll(io, buf, 0);
    if (n == buf.len) return error.FileTooLarge;
    return buf[0..n];
}

pub fn openOwned(io: Io, dir: Io.Dir, name: Str) !Io.Dir {
    const sub = try dir.openDir(io, name, .{ .follow_symlinks = false });
    errdefer sub.close(io);
    try checkOwned(platform.fdOfHandle(sub.handle), linux.S.IFDIR);
    return sub;
}

pub fn openLayer(io: Io, tmp: Io.Dir, id: Str) !Io.Dir {
    if (!validId(id)) return error.InvalidId;
    var name: [prefix.len + 10]u8 = undefined;
    return openOwned(io, tmp, try std.fmt.bufPrint(&name, prefix ++ "{s}", .{id}));
}

pub fn writeRecord(arena: std.mem.Allocator, io: Io, dir: Io.Dir, name: Str, rec: Record) !void {
    const data = try std.json.Stringify.valueAlloc(arena, rec, .{ .emit_null_optional_fields = false });
    if (data.len > limit) return error.FileTooLarge;
    const file = try dir.createFile(io, name, .{ .exclusive = true });
    defer file.close(io);
    try file.writeStreamingAll(io, data);
}

pub fn layer(arena: std.mem.Allocator, io: Io, tmp: Io.Dir, id: Str, registration: ?Record) !Record {
    const dir = try openLayer(io, tmp, id);
    defer dir.close(io);
    var buf: [limit + 1]u8 = undefined;
    const rec = registration orelse try std.json.parseFromSliceLeaky(Record, arena, try read(io, dir, registry, &buf), .{ .allocate = .alloc_always });
    if (rec.version != 1 or !eql(u8, rec.id, id) or rec.created_ms <= 0 or
        rec.root.len < 2 or rec.root[0] != '/' or
        std.mem.indexOfScalar(u8, rec.root, 0) != null) return error.InvalidMetadata;
    const root = try read(io, dir, "root", &buf);
    if (root.len != rec.root.len + 1 or root[rec.root.len] != 0 or !eql(u8, root[0..rec.root.len], rec.root)) return error.RootMismatch;
    try forks.validate(io, tmp, rec);
    for ([_]Str{ if (rec.state) |st| st.upper else "upper", "work" }) |child| (try openOwned(io, dir, child)).close(io);
    if (rec.snapshot) {
        const from = try openLayer(io, tmp, if (rec.state) |st| st.base else id);
        defer from.close(io);
        (try openOwned(io, from, "base")).close(io);
    }
    if (registration != null) try writeRecord(arena, io, dir, registry, rec);
    return rec;
}

fn listLayers(io: Io, tmp: Io.Dir, out: *Io.Writer) !void {
    var it = tmp.iterate();
    while (try it.next(io)) |entry| {
        if (!std.mem.startsWith(u8, entry.name, prefix)) continue;
        var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer scratch.deinit();
        const rec = layer(scratch.allocator(), io, tmp, entry.name[prefix.len..], null) catch continue;
        try out.print("{s} root={f} owner={f} parent={f} mode={s}", .{ rec.id, std.json.fmt(rec.root, .{}), std.json.fmt(rec.owner, .{}), std.json.fmt(rec.parent, .{}), if (rec.snapshot) "snapshot" else "live" });
        if (rec.state) |st| if (st.fork_of.len != 0) try out.print(" fork_of={s}", .{st.fork_of});
        try out.writeByte('\n');
    }
}

const Command = enum { register, snapshot, list, inspect, stack, fork, checkpoint, checkpoints, rollback, release };

fn execute(arena: std.mem.Allocator, io: Io, env: *const Env, out: *Io.Writer, args: []const Str) !void {
    if (args.len == 0) return error.InvalidArguments;
    const cmd = std.meta.stringToEnum(Command, args[0]) orelse return error.InvalidArguments;
    const least: usize, const most: usize = switch (cmd) {
        .list => .{ 1, 1 },
        .register, .snapshot => .{ 3, args.len },
        .checkpoint, .rollback => .{ 2, 3 },
        else => .{ 2, 2 },
    };
    if (args.len < least or args.len > most) return error.InvalidArguments;
    const tmp = try Io.Dir.openDirAbsolute(io, "/tmp", .{ .iterate = cmd == .list, .follow_symlinks = false });
    defer tmp.close(io);
    if (cmd == .list) return listLayers(io, tmp, out);
    const creating = cmd == .register or cmd == .snapshot;
    // A nested layer of the same project keeps its parent's policy.
    const inherited = if (!creating) null else if (layer(arena, io, tmp, env.get("SAIREN_VFS_ID") orelse "", null)) |parent|
        (if (eql(u8, parent.root, args[2])) parent.policy else null)
    else |_|
        null;
    const rec = try layer(arena, io, tmp, args[1], if (creating) .{
        .policy = try forks.parsePolicy(arena, args[3..], inherited),
        .snapshot = cmd == .snapshot,
        .version = 1,
        .id = args[1],
        .root = args[2],
        .created_ms = Io.Clock.real.now(io).toMilliseconds(),
        .owner = env.get("SAIREN_AGENT_ID") orelse "",
        .parent = env.get("SAIREN_VFS_ID") orelse "",
    } else null);
    const name = if (args.len == 3) args[2] else null;
    switch (cmd) {
        .list => unreachable,
        .register, .snapshot => {
            if (cmd == .register) {
                const dir = try openLayer(io, tmp, rec.id);
                defer dir.close(io);
                baseline.record(io, dir, rec.root);
            }
            if (rec.policy != null) try out.writeAll("policy");
        },
        .inspect => try out.print("path=/tmp/" ++ prefix ++ "{s}\n{f}\n", .{ rec.id, std.json.fmt(rec, .{ .whitespace = .indent_2, .emit_null_optional_fields = false }) }),
        .stack => {
            // The nested mount reads the parent's unmasked view, so a layer
            // made without the parent's policy must not reopen inside it.
            if (layer(arena, io, tmp, env.get("SAIREN_VFS_ID") orelse "", null)) |parent| {
                if (eql(u8, parent.root, rec.root) and !forks.keepsPolicy(rec.policy, parent.policy)) return error.WeakerPolicyThanParent;
            } else |_| {}
            try forks.printStack(out, rec);
        },
        .fork => try out.print("{s}\n", .{try forks.fork(arena, io, tmp, rec, env.get("SAIREN_AGENT_ID") orelse "")}),
        .checkpoint => try out.print("{s}\n", .{try forks.checkpoint(arena, io, tmp, rec, name)}),
        .checkpoints => try forks.printCheckpoints(out, rec),
        .rollback => {
            const done = try forks.rollback(arena, io, tmp, rec, name);
            try out.print("/tmp/" ++ prefix ++ "{s}/{s}\n{s}\n", .{ rec.id, done.discarded, done.name });
        },
        .release => {
            // Every way to destroy a layer comes through here.
            try @import("vfs_review.zig").recover(arena, io, tmp, rec, env.get("SAIREN_VFS_ID") orelse "");
            try forks.release(arena, io, tmp, out, rec);
        },
    }
}

pub fn run(arena: std.mem.Allocator, io: Io, env: *const Env, out: *Io.Writer, err: *Io.Writer, args: []const []const u8) !u8 {
    if (@import("builtin").os.tag != .linux) {
        try err.writeAll("vfs: Linux required\n");
        try err.flush();
        return 1;
    }
    // Programs the scripts run, which keep their own exit status.
    const Program = enum { source, supervise, measure };
    if (args.len > 0) if (std.meta.stringToEnum(Program, args[0])) |program| return switch (program) {
        .source => @import("vfs_source.zig").run(arena, io, err, args[1..]),
        .supervise => attempts.supervise(arena, io, env, err, args[1..]),
        .measure => attempts.measure(arena, io, env, args[1..]),
    } catch |e| {
        try err.print("vfs {s}: {s}\n", .{ args[0], @errorName(e) });
        try err.flush();
        return 1;
    };
    execute(arena, io, env, out, args) catch |e| {
        if (e == error.Explained) return 1;
        try err.print("vfs: {s}\n", .{@errorName(e)});
        try err.flush();
        return 1;
    };
    try out.flush();
    return 0;
}

test "IDs and command arguments" {
    for ([_]Str{ "", "a12345678", "12345678901", "123456789_", "../1234567", "12345678é" }) |id| try std.testing.expect(!validId(id));
    var out: Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    const env = Env.init(std.testing.allocator);
    try std.testing.expectEqual(1, try run(std.testing.allocator, std.testing.io, &env, &out.writer, &out.writer, &.{"inspect"}));
}

const fixture: Record = .{ .version = 1, .id = "A1b2C3d4E5", .root = "/repo x", .created_ms = 1, .owner = "agent", .parent = "" };

fn prepareLayer(dir: Io.Dir, comptime id: Str) !void {
    const name = prefix ++ id;
    try dir.createDirPath(std.testing.io, name ++ "/upper");
    try dir.createDirPath(std.testing.io, name ++ "/work");
    try dir.writeFile(std.testing.io, .{ .sub_path = name ++ "/root", .data = fixture.root ++ "\x00" });
}

test "registration requires exact root and real layer directories" {
    if (@import("platform").is_windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const id = fixture.id;
    const name = prefix ++ id;
    const rec = fixture;
    try prepareLayer(tmp.dir, id);
    _ = try layer(a, io, tmp.dir, id, rec);
    try std.testing.expectEqualStrings("agent", (try layer(a, io, tmp.dir, id, null)).owner);
    try std.testing.expectError(error.PathAlreadyExists, layer(a, io, tmp.dir, id, rec));
    try tmp.dir.writeFile(io, .{ .sub_path = name ++ "/root", .data = "/repo x\x00extra" });
    try std.testing.expectError(error.RootMismatch, layer(a, io, tmp.dir, id, null));
    try tmp.dir.writeFile(io, .{ .sub_path = name ++ "/root", .data = "/repo x\x00" });
    try tmp.dir.rename(name, tmp.dir, "real", io);
    try tmp.dir.symLink(io, "real", name, .{ .is_directory = true });
    if (layer(a, io, tmp.dir, id, null)) |_| return error.AcceptedSymlink else |_| {}
}

test "metadata FIFO is rejected without waiting for a writer" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.testing.expectEqual(0, linux.mknodat(platform.fdOfHandle(tmp.dir.handle), registry, linux.S.IFIFO | 0o600, 0));
    var buf: [64]u8 = undefined;
    try std.testing.expectError(error.InvalidLayer, read(std.testing.io, tmp.dir, registry, &buf));
}

test "reject inconsistent records before creating registry metadata" {
    if (@import("platform").is_windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try prepareLayer(tmp.dir, fixture.id);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    inline for (.{ .{ "version", 2 }, .{ "id", "Z9y8X7w6V5" }, .{ "created_ms", 0 }, .{ "root", "/" }, .{ "root", "relative" }, .{ "root", "/foo\x00bar" } }) |bad| {
        var rec = fixture;
        @field(rec, bad[0]) = bad[1];
        try std.testing.expectError(error.InvalidMetadata, layer(a, io, tmp.dir, fixture.id, rec));
    }
    // Registration is exclusive: rejected records must not occupy the slot.
    _ = try layer(a, io, tmp.dir, fixture.id, fixture);
}

test "metadata size limit accepts exactly the bound and rejects one extra byte" {
    if (@import("platform").is_windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [limit + 1]u8 = undefined;
    @memset(&buf, 'x');
    try tmp.dir.writeFile(io, .{ .sub_path = registry, .data = buf[0..limit] });
    try std.testing.expectEqual(limit, (try read(io, tmp.dir, registry, &buf)).len);
    try tmp.dir.writeFile(io, .{ .sub_path = registry, .data = &buf });
    try std.testing.expectError(error.FileTooLarge, read(io, tmp.dir, registry, &buf));
}

test "list skips incomplete and corrupt layers and escapes owner as one row" {
    if (@import("platform").is_windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try prepareLayer(tmp.dir, "0000000000");
    try prepareLayer(tmp.dir, "1111111111");
    try tmp.dir.writeFile(io, .{ .sub_path = prefix ++ "1111111111/" ++ registry, .data = "{broken" });
    try prepareLayer(tmp.dir, fixture.id);
    var rec = fixture;
    rec.owner = "first\nsecond";
    rec.parent = "Z9y8X7w6V5";
    _ = try layer(arena.allocator(), io, tmp.dir, fixture.id, rec);
    var out: Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try listLayers(io, tmp.dir, &out.writer);
    try std.testing.expectEqualStrings("A1b2C3d4E5 root=\"/repo x\" owner=\"first\\nsecond\" parent=\"Z9y8X7w6V5\" mode=live\n", out.written());
}

test "a missing snapshot baseline cannot silently reopen as a live layer" {
    if (@import("platform").is_windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try prepareLayer(tmp.dir, fixture.id);
    const base = prefix ++ fixture.id ++ "/base";
    try tmp.dir.createDirPath(io, base);
    var rec = fixture;
    rec.snapshot = true;
    _ = try layer(a, io, tmp.dir, fixture.id, rec);
    try std.testing.expect((try layer(a, io, tmp.dir, fixture.id, null)).snapshot);
    try tmp.dir.deleteDir(io, base);
    try std.testing.expectError(error.FileNotFound, layer(a, io, tmp.dir, fixture.id, null));
}

test {
    _ = baseline;
    _ = forks;
    _ = @import("vfs_review.zig");
}
