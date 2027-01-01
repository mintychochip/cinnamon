//! A silent, paced decoder. Socket backpressure bounds
//! memory even when a modal covers the panel and the UI stops reading.
const std = @import("std");
const platform = @import("platform");
const posix = platform.posix;
const linux = @import("platform").linux;
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Video = struct {
    pub const width = 384;
    pub const height = 192;
    pub const bytes = width * height * 4;
    const filter = std.fmt.comptimePrint("fps=8,scale={d}:{d}:force_original_aspect_ratio=decrease,pad={d}:{d}:(ow-iw)/2:(oh-ih)/2", .{ width, height, width, height });

    io: Io,
    child: std.process.Child,
    gpa: Allocator,
    fd: posix.fd_t,
    partial: []u8,
    used: usize = 0,

    pub fn start(gpa: Allocator, io: Io, path: []const u8, remote: bool) !Video {
        // A regular pipe can hold only a few scanlines between UI ticks.
        // Give the decoder space for a frame without a reader thread.
        const partial = try gpa.alloc(u8, bytes);
        errdefer gpa.free(partial);
        var pair: [2]posix.fd_t = undefined;
        if (posix.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &pair)) != .SUCCESS) return error.SocketPairFailed;
        errdefer _ = linux.close(pair[0]);
        defer _ = linux.close(pair[1]);
        const capacity: i32 = bytes + 65536;
        if (comptime platform.is_windows) return error.OperationNotSupported;
        try posix.setsockopt(pair[1], linux.SOL.SOCKET, linux.SO.SNDBUF, std.mem.asBytes(&capacity));
        // Never let a local playlist initiate a network request or a
        // streaming playlist open files on the host.
        const local = [_][]const u8{ "-protocol_whitelist", "file" };
        const network = [_][]const u8{ "-protocol_whitelist", "http,https,tcp,tls,crypto", "-rw_timeout", "15000000" };
        const input = [_][]const u8{ "ffmpeg", "-nostdin", "-v", "error", "-filter_threads", "1", "-threads", "2", "-re" };
        const output = [_][]const u8{ "-i", path, "-map", "0:v:0", "-an", "-vf", filter, "-pix_fmt", "rgba", "-threads", "1", "-f", "rawvideo", "-flush_packets", "1", "pipe:1" };
        const child = try std.process.spawn(io, .{
            .argv = if (remote) &(input ++ network ++ output) else &(input ++ local ++ output),
            .stdin = .ignore,
            .stdout = .{ .file = .{ .handle = pair[1], .flags = .{ .nonblocking = false } } },
            .stderr = .ignore,
            .pgid = if (comptime platform.is_windows) null else 0,
        });
        return .{ .io = io, .child = child, .fd = pair[0], .gpa = gpa, .partial = partial };
    }

    pub fn stop(v: *Video) void {
        // FFmpeg handles TERM and can hang flushing a full pipe on unpin.
        _ = linux.kill(platform.fdOfHandle(v.child.id.?), .KILL);
        v.child.kill(v.io);
        _ = linux.close(v.fd);
        v.gpa.free(v.partial);
    }

    /// A complete frame stays valid until the next update. Never wait
    /// for a partial frame, even if the system capped the socket buffer.
    pub fn update(v: *Video) !enum { pending, frame, ended } {
        var fds = [_]posix.pollfd{.{ .fd = v.fd, .events = posix.POLL.IN, .revents = 0 }};
        for (0..16) |_| {
            if (try posix.poll(&fds, 0) == 0) break;
            const n = try posix.read(v.fd, v.partial[v.used..]);
            if (n == 0) return .ended;
            v.used += n;
            if (v.used == bytes) {
                v.used = 0;
                return .frame;
            }
        }
        return .pending;
    }
};

pub const Player = struct {
    source: enum { image, file, stream } = .image,
    decoder: ?Video = null,
    state: State = .waiting,

    pub const State = enum { waiting, loading, unavailable, ended };

    pub fn message(p: *const Player) []const u8 {
        return switch (p.state) {
            .waiting => "Waiting for video…",
            .loading => "Loading video…",
            .unavailable => "Cannot start ffmpeg",
            .ended => "No video frames received",
        };
    }

    pub fn init(path: []const u8) Player {
        if (std.mem.startsWith(u8, path, "http://") or std.mem.startsWith(u8, path, "https://")) return .{ .source = .stream };
        const ext = std.fs.path.extension(path);
        for ([_][]const u8{ ".mp4", ".webm", ".mov", ".mkv", ".avi", ".ts", ".m4v", ".gif" }) |suffix|
            if (std.ascii.eqlIgnoreCase(ext, suffix)) return .{ .source = .file };
        return .{};
    }

    pub fn start(p: *Player, gpa: Allocator, io: Io, path: []const u8) void {
        p.stop();
        p.decoder = Video.start(gpa, io, path, p.source == .stream) catch {
            p.state = .unavailable;
            return;
        };
        p.state = .loading;
    }

    pub fn stop(p: *Player) void {
        if (p.decoder) |*v| v.stop();
        p.decoder = null;
        p.state = .waiting;
    }
};

test "media paths choose local video or explicit HTTP stream" {
    const expect = std.testing.expect;
    try expect(Player.init("file with spaces.MP4").source == .file);
    try expect(Player.init("folder.mp4/file.step").source == .image);
    try expect(Player.init("https://example.org/feed").source == .stream);
    try expect(Player.init("http://localhost:8888/live.m3u8").source == .stream);
    try expect(Player.init("ftp://localhost/feed").source != .stream);
}
