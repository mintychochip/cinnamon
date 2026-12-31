//! Copies the Git paths named on stdin from the current directory, for
//! `m.vfs create --source`.
//!
//! The tree can change while it's read, and a tracked directory may now be a
//! link out of it. So every component is opened without following links and
//! nothing is resolved by path a second time.
const std = @import("std");
const sys = @import("sys");
const Io = std.Io;
const Str = []const u8;

const budget = 512 * 1024 * 1024;
const max_path = 4096;

/// The path being copied when an error stopped everything.
var at: Str = "";

const Copy = struct {
    arena: std.mem.Allocator,
    base: Str,
    remaining: u64 = budget,
    /// Destination directories and the modes they get at the end.
    folders: std.array_hash_map.String(u16) = .empty,

    /// At least one block per entry, including empty files and directories.
    fn charge(c: *Copy, size: u64) !void {
        const cost = @max(4096, std.mem.alignForward(u64, @min(size, budget + 1), 4096));
        if (cost > c.remaining) return error.@"source snapshot exceeds 512 MiB";
        c.remaining -= cost;
    }

    fn copy(c: *Copy, path: Str) !void {
        at = path;
        // Git reports an untracked nested repository as dir/.
        if (std.mem.endsWith(u8, path, "/")) return;
        var parts = std.mem.splitScalar(u8, path, '/');
        while (parts.next()) |part| for ([_]Str{ "", ".", "..", ".git" }) |bad| {
            if (std.mem.eql(u8, part, bad)) return error.@"invalid Git path";
        };
        var folder = c.base;
        var dir = try open(sys.AT.FDCWD, ".", .{ .DIRECTORY = true, .CLOEXEC = true });
        defer _ = sys.close(dir);
        parts.reset();
        var name = parts.next().?;
        while (parts.next()) |next| : (name = next) {
            const sub = open(dir, name, .{ .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true }) catch |err| return ifGone(err);
            _ = sys.close(dir);
            dir = sub;
            folder = try std.fmt.allocPrint(c.arena, "{s}/{s}", .{ folder, name });
            const slot = try c.folders.getOrPut(c.arena, folder);
            if (slot.found_existing) continue;
            slot.value_ptr.* = (try stat(dir, "")).mode;
            try c.charge(0);
            _ = try check(sys.mkdirat(sys.AT.FDCWD, &try std.posix.toPosixPath(folder), 0o700));
        }
        const info = stat(dir, name) catch |err| return ifGone(err);
        const dest = try std.posix.toPosixPath(try std.fmt.allocPrint(c.arena, "{s}/{s}", .{ folder, name }));
        switch (info.mode & sys.S.IFMT) {
            sys.S.IFDIR => {}, // A gitlink, or a file replaced by a directory.
            sys.S.IFLNK => {
                try c.charge(info.size);
                var target: [max_path]u8 = undefined;
                const n = try check(sys.readlinkat(dir, &try std.posix.toPosixPath(name), &target, target.len - 1));
                target[n] = 0;
                _ = try check(sys.symlinkat(target[0..n :0], sys.AT.FDCWD, &dest));
            },
            sys.S.IFREG => {
                try c.charge(info.size);
                const src = try open(dir, name, .{ .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true });
                defer _ = sys.close(src);
                const now = try stat(src, "");
                if (now.ino != info.ino or now.dev != info.dev) return error.@"file replaced";
                const out = try check(sys.openat(sys.AT.FDCWD, &dest, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true }, 0o600));
                defer _ = sys.close(@intCast(out));
                try copyData(src, @intCast(out), info.size);
                _ = try check(sys.fchmod(@intCast(out), info.mode & 0o777));
            },
            else => return error.@"unsupported file",
        }
    }

    fn copyData(src: sys.fd_t, out: sys.fd_t, size: u64) !void {
        var buf: [128 * 1024]u8 = undefined;
        var left = size;
        while (left > 0) {
            const n = try check(sys.read(src, &buf, @intCast(@min(left, buf.len))));
            if (n == 0) return error.@"file shortened";
            var done: usize = 0;
            while (done < n) done += try check(sys.write(out, buf[done..].ptr, n - done));
            left -= n;
        }
    }

    fn run(c: *Copy, names: *Io.Reader) !void {
        at = c.base;
        try c.folders.put(c.arena, c.base, (try stat(sys.AT.FDCWD, ".")).mode);
        _ = try check(sys.mkdirat(sys.AT.FDCWD, &try std.posix.toPosixPath(c.base), 0o700));
        while (names.takeDelimiterInclusive(0)) |name| {
            // The buffer is about to be reused, and folders keep their names.
            try c.copy(try c.arena.dupe(u8, name[0 .. name.len - 1]));
        } else |err| switch (err) {
            error.EndOfStream => if (names.bufferedLen() > 0) return error.@"truncated Git path",
            error.StreamTooLong => return error.@"overlong Git path",
            else => |e| return e,
        }
        at = c.base;
        // Tells removal that some directories need their write bit back first.
        for (c.folders.values()) |mode| if (mode & 0o700 != 0o700) {
            const marker = try std.fmt.allocPrint(c.arena, "{s}.readonly", .{c.base});
            _ = sys.close(@intCast(try check(sys.openat(sys.AT.FDCWD, &try std.posix.toPosixPath(marker), .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o600))));
            break;
        };
        // Children first: a parent may lose the bit that lets us reach them.
        var i = c.folders.count();
        while (i > 0) {
            i -= 1;
            _ = try check(sys.fchmodat(sys.AT.FDCWD, &try std.posix.toPosixPath(c.folders.keys()[i]), c.folders.values()[i] & 0o777));
        }
    }
};

/// A tracked file that was deleted, or whose directory was replaced.
fn ifGone(err: anyerror) !void {
    return switch (err) {
        error.NOENT, error.NOTDIR, error.LOOP => {},
        else => err,
    };
}

fn check(rc: usize) !usize {
    return switch (sys.errno(rc)) {
        .SUCCESS => rc,
        .NOENT => error.NOENT,
        .NOTDIR => error.NOTDIR,
        .LOOP => error.LOOP,
        .ACCES, .PERM => error.@"permission denied",
        .NOSPC, .DQUOT => error.@"no space left",
        .EXIST => error.@"path exists twice",
        else => error.@"cannot copy",
    };
}

fn open(dir: sys.fd_t, name: Str, flags: sys.O) !sys.fd_t {
    return @intCast(try check(sys.openat(dir, &try std.posix.toPosixPath(name), flags, 0)));
}

/// The entry itself, never a link's target. An empty name is the descriptor.
fn stat(dir: sys.fd_t, name: Str) !sys.Stat {
    var info: sys.Stat = undefined;
    const flags: u32 = sys.AT.SYMLINK_NOFOLLOW | @as(u32, if (name.len == 0) sys.AT.EMPTY_PATH else 0);
    _ = try check(sys.statAt(dir, &try std.posix.toPosixPath(name), flags, &info));
    return info;
}

pub fn run(arena: std.mem.Allocator, io: Io, err: *Io.Writer, args: []const Str) !u8 {
    if (args.len != 1) return error.InvalidArguments;
    var buf: [max_path]u8 = undefined;
    var stdin = Io.File.stdin().readerStreaming(io, &buf);
    var c: Copy = .{ .arena = arena, .base = args[0] };
    c.run(&stdin.interface) catch |e| {
        try err.print("m.vfs --source: {s}: {f}\n", .{ @errorName(e), std.json.fmt(at, .{}) });
        try err.flush();
        return 1;
    };
    return 0;
}
