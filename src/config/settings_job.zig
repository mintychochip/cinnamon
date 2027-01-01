//! Run the existing login and models commands without blocking the live
//! composer on a browser callback, token refresh or catalog request.
const std = @import("std");
const platform = @import("platform");
const posix = platform.posix;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const max_output_bytes = 4 * 1024 * 1024;

pub const Job = struct {
    child: std.process.Child,
    output: std.ArrayList(u8) = .empty,
    errors: std.ArrayList(u8) = .empty,
    closed: [2]bool = .{ false, false },

    pub fn start(gpa: Allocator, io: Io, env: *const std.process.Environ.Map, args: []const []const u8) !Job {
        // Settings edits saved defaults. One run's selection overrides
        // must not redirect its catalog to a different endpoint, while
        // provider keys in the environment still have to reach the child.
        var child_env = try env.clone(gpa);
        defer child_env.deinit();
        for ([_][]const u8{ "SAIREN_PROVIDER", "SAIREN_BASE_URL", "SAIREN_MODEL", "SAIREN_MODE" }) |name|
            _ = child_env.swapRemove(name);
        var argv: [16][]const u8 = undefined;
        argv[0] = @import("platform").ownExe();
        @memcpy(argv[1..][0..args.len], args);
        return .{ .child = try std.process.spawn(io, .{
            .argv = argv[0 .. args.len + 1],
            .environ_map = &child_env,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
            .pgid = if (comptime platform.is_windows) null else 0,
        }) };
    }

    pub fn closeInput(j: *Job, io: Io) void {
        if (j.child.stdin) |input| input.close(io);
        j.child.stdin = null;
    }

    pub fn deinit(j: *Job, gpa: Allocator, io: Io) void {
        j.child.kill(io);
        j.output.deinit(gpa);
        j.errors.deinit(gpa);
    }

    /// Lets the command finish unwatched, for work that mustn't stop halfway.
    pub fn abandon(j: *Job, gpa: Allocator, io: Io) void {
        j.closeInput(io);
        if (j.child.stdout) |f| f.close(io);
        if (j.child.stderr) |f| f.close(io);
        j.output.deinit(gpa);
        j.errors.deinit(gpa);
    }

    /// One bounded line, never in argv, the environment or the transcript.
    pub fn answer(j: *Job, io: Io, line: []const u8) !void {
        const input = j.child.stdin.?;
        try input.writeStreamingAll(io, line);
        try input.writeStreamingAll(io, "\n");
        input.close(io);
        j.child.stdin = null;
    }

    /// Both pipes close when the command exits. Drain both, including the
    /// tail of a catalog larger than the pipe buffer, before reaping it.
    pub fn poll(j: *Job, gpa: Allocator, io: Io) !?bool {
        const streams = [_]*std.ArrayList(u8){ &j.output, &j.errors };
        const files = [_]Io.File{ j.child.stdout.?, j.child.stderr.? };
        while (!j.closed[0] or !j.closed[1]) {
            var fds: [2]posix.pollfd = undefined;
            for (&fds, files, j.closed) |*fd, file, closed|
                fd.* = .{ .fd = if (closed) -1 else platform.fdOfFile(file), .events = posix.POLL.IN, .revents = 0 };
            if (try posix.poll(&fds, 0) == 0) return null;
            for (fds, streams, &j.closed) |fd, stream, *closed| {
                if (fd.revents == 0) continue;
                var buf: [8192]u8 = undefined;
                const n = try posix.read(fd.fd, &buf);
                closed.* = n == 0;
                if (stream.items.len + n > max_output_bytes) return error.OutputTooLong;
                try stream.appendSlice(gpa, buf[0..n]);
            }
        }
        return (try j.child.wait(io)).success();
    }
};
