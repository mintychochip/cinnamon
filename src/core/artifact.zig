//! Observe explicit file deliverables independently of reported check results.
const std = @import("std");
const platform = @import("platform");
const posix = platform.posix;
const Io = std.Io;
const Str = []const u8;
const limit = 16 * 1024 * 1024;

pub const Stamp = union(enum) { missing, file: [32]u8, invalid };
pub const Target = struct { path: Str, action: enum { create, change, remove } };

fn relative(path: Str) bool {
    if (std.mem.indexOfScalar(u8, path, 0) != null) return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, "..")) return false;
    }
    return true;
}

pub fn sample(io: Io, path: Str) Stamp {
    if (!relative(path)) return .invalid;
    var dir = Io.Dir.cwd();
    defer if (dir.handle != Io.Dir.cwd().handle) dir.close(io);
    var parts = std.mem.splitScalar(u8, path, '/');
    var name = parts.first();
    while (parts.next()) |next| {
        const child = dir.openDir(io, name, .{ .follow_symlinks = false }) catch |err| return switch (err) {
            error.FileNotFound => .missing,
            else => .invalid,
        };
        if (dir.handle != Io.Dir.cwd().handle) dir.close(io);
        dir = child;
        name = next;
    }

    // Inspect without opening devices, then recheck the descriptor in case
    // of replacement. NONBLOCK prevents a swapped-in FIFO from stalling us.
    const entry = dir.statFile(io, name, .{ .follow_symlinks = false }) catch |err| return switch (err) {
        error.FileNotFound => .missing,
        else => .invalid,
    };
    if (entry.kind != .file or entry.size > limit) return .invalid;
    const file: Io.File = if (comptime platform.is_windows)
        dir.openFile(io, name, .{}) catch return .invalid
    else .{
        .handle = platform.fileHandle(posix.openat(platform.fdOfHandle(dir.handle), name, .{ .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true, .NOCTTY = true }, 0) catch return .invalid),
        .flags = .{ .nonblocking = true },
    };
    defer file.close(io);
    const stat = file.stat(io) catch return .invalid;
    if (stat.kind != .file or stat.size > limit) return .invalid;
    var hash = std.crypto.hash.Blake3.init(.{});
    var buf: [16384]u8 = undefined;
    var offset: u64 = 0;
    while (true) {
        const n = file.readPositional(io, &.{buf[0..@min(buf.len, stat.size - offset + 1)]}, offset) catch return .invalid;
        if (n == 0) break;
        offset += n;
        if (offset > stat.size) return .invalid;
        hash.update(buf[0..n]);
    }
    if (offset != stat.size) return .invalid;
    var result: [32]u8 = undefined;
    hash.final(&result);
    return .{ .file = result };
}

// Fixed ASCII representation shared by the progress pipe and saved goals.
pub const Digest = [64]u8;

pub fn encode(stamp: Stamp) Digest {
    return switch (stamp) {
        .missing => @splat('-'),
        .invalid => @splat('?'),
        .file => |hash| std.fmt.bytesToHex(hash, .lower),
    };
}

pub fn digest(io: Io, path: Str) Digest {
    return encode(sample(io, path));
}

pub fn decode(encoded: Digest) Stamp {
    if (std.mem.eql(u8, &encoded, &encode(.missing))) return .missing;
    var hash: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&hash, &encoded) catch return .invalid;
    return .{ .file = hash };
}

const eq = std.ascii.eqlIgnoreCase;

/// Only an imperative with a single path object, never a path mentioned
/// elsewhere in a criterion. The returned path borrows the criterion.
pub fn target(criterion: Str) ?Target {
    var words = std.mem.tokenizeAny(u8, criterion, " \t\r\n");
    var verb = words.next() orelse return null;
    if (eq(verb, "okay") or eq(verb, "ok") or eq(verb, "ok,") or eq(verb, "okay,")) verb = words.next() orelse return null;
    if (eq(verb, "can") or eq(verb, "could") or eq(verb, "would") or eq(verb, "will")) {
        if (!eq(words.next() orelse return null, "you")) return null;
        verb = words.next() orelse return null;
    }
    if (eq(verb, "please") or eq(verb, "please,") or eq(verb, "kindly")) verb = words.next() orelse return null;
    var result: Target = .{ .path = undefined, .action = if (eq(verb, "create") or eq(verb, "write"))
        .create
    else if (eq(verb, "update") or eq(verb, "edit") or eq(verb, "modify") or eq(verb, "change"))
        .change
    else if (eq(verb, "delete") or eq(verb, "remove"))
        .remove
    else
        return null };
    var path = words.next() orelse return null;
    if (eq(path, "the")) path = words.next() orelse return null;
    const explicit = eq(path, "file");
    if (explicit) path = words.next() orelse return null;
    if (words.next() != null) return null;
    if (path[path.len - 1] == '.' or path[path.len - 1] == '?') path = path[0 .. path.len - 1];
    const quoted = path.len >= 2 and path[0] == '`' and path[path.len - 1] == '`';
    if (quoted) path = path[1 .. path.len - 1];
    if (!relative(path) or std.mem.eql(u8, std.fs.path.basename(path), ".")) return null;
    if (!explicit and !quoted and std.mem.indexOfAny(u8, path, "./") == null) return null;
    for (path) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "./_-", c) == null) return null;
    result.path = path;
    return result;
}

pub fn satisfied(t: Target, initial: Stamp, now: Stamp) bool {
    if (t.action == .remove) return initial == .file and now == .missing;
    if (now != .file) return false;
    return switch (initial) {
        .invalid => false,
        .missing => t.action == .create,
        .file => |before| !std.mem.eql(u8, &before, &now.file),
    };
}

test "require a direct file object and the requested transition" {
    const expect = std.testing.expect;
    const create = target("Please create alpha.txt").?;
    const change = target("update README.md").?;
    const remove = target("Delete file old.txt").?;
    try std.testing.expectEqualStrings("src/name.zig", target("write `src/name.zig`.").?.path);
    for ([_]Str{ "check alpha.txt", "write tests for alpha.txt", "create /abs.txt", "update ../x.txt", "remove bugs" }) |s| try expect(target(s) == null);
    const a: Stamp = .{ .file = @splat(0) };
    const b: Stamp = .{ .file = @splat(1) };
    try expect(satisfied(create, .missing, a) and satisfied(create, a, b));
    try expect(!satisfied(create, a, a) and !satisfied(create, .invalid, b));
    try expect(satisfied(change, a, b) and !satisfied(change, .missing, a));
    try expect(satisfied(remove, a, .missing) and !satisfied(remove, .missing, .missing));
}

test "observe contents without following links" {
    const io = std.testing.io;
    const expect = std.testing.expect;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = ".zig-cache/tmp/" ++ tmp.sub_path ++ "/";
    const path = root ++ "a";
    try expect(sample(io, path) == .missing);
    try tmp.dir.writeFile(io, .{ .sub_path = "a", .data = "one" });
    const initial = sample(io, path);
    try tmp.dir.writeFile(io, .{ .sub_path = "a", .data = "two" });
    try expect(satisfied(target("update a.txt").?, initial, sample(io, path)));
    const large = try tmp.dir.createFile(io, "large", .{});
    defer large.close(io);
    try large.setLength(io, limit + 1);
    try expect(sample(io, root ++ "large") == .invalid);
    if (comptime !platform.is_windows) {
        const linux = @import("platform").linux;
        try expect(linux.mknodat(platform.fdOfHandle(tmp.dir.handle), "fifo", linux.S.IFIFO | 0o600, 0) == 0);
        try expect(sample(io, root ++ "fifo") == .invalid);
    }
    try tmp.dir.symLink(io, "a", "link", .{});
    try tmp.dir.symLink(io, ".", "dir", .{});
    for ([_]Str{ root ++ "link", root ++ "dir/a", root ++ "../x", "/dev/null" }) |bad| try expect(sample(io, bad) == .invalid);
}
