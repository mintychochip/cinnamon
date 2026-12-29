//! Clipboard images. A paste saves the picture under the state directory
//! and puts a marker such as `[Image 0123456789abcdef.png]` in the draft.
//! The marker is plain text, so history, steering, resending and `/reload`
//! carry it unchanged; the agent swaps in the picture when it sends.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const tui = @import("tui");
const config = @import("../config/config.zig");

/// Providers cap an image at 5 MB, counted after base64 adds a third.
pub const max_bytes = 3_750_000;
const max_side = 8000;
const open = "[Image ";
const id_len = 16;

pub const Kind = enum {
    png,
    jpeg,
    webp,
    gif,

    pub fn mime(k: Kind) []const u8 {
        return switch (k) {
            inline else => |tag| "image/" ++ @tagName(tag),
        };
    }
};

/// What the bytes are, whatever the clipboard called them.
pub fn sniff(bytes: []const u8) ?Kind {
    if (std.mem.startsWith(u8, bytes, "\x89PNG\r\n\x1a\n")) return .png;
    if (std.mem.startsWith(u8, bytes, "\xff\xd8\xff")) return .jpeg;
    if (std.mem.startsWith(u8, bytes, "GIF8")) return .gif;
    if (bytes.len >= 12 and std.mem.eql(u8, bytes[0..4], "RIFF") and std.mem.eql(u8, bytes[8..12], "WEBP")) return .webp;
    return null;
}

fn oversized(bytes: []const u8) bool {
    if (sniff(bytes) != .png or bytes.len < 24) return false;
    return std.mem.readInt(u32, bytes[16..20], .big) > max_side or
        std.mem.readInt(u32, bytes[20..24], .big) > max_side;
}

/// File names of the markers in a prompt. Only names this module could
/// have made count, so a prompt can't point at any other file.
pub const Markers = struct {
    text: []const u8,
    at: usize = 0,

    pub fn next(m: *Markers) ?[]const u8 {
        while (std.mem.findPos(u8, m.text, m.at, open)) |start| {
            m.at = start + open.len;
            const end = std.mem.findScalarPos(u8, m.text, m.at, ']') orelse return null;
            const name = m.text[m.at..end];
            if (valid(name)) {
                m.at = end + 1;
                return name;
            }
        }
        return null;
    }

    fn valid(name: []const u8) bool {
        if (name.len < id_len + 2 or name[id_len] != '.') return false;
        for (name[0..id_len]) |c| if (!std.ascii.isDigit(c) and (c < 'a' or c > 'f')) return false;
        return std.meta.stringToEnum(Kind, name[id_len + 1 ..]) != null;
    }
};

pub fn load(gpa: Allocator, io: Io, dir: []const u8, name: []const u8) ![]u8 {
    const path = try std.fs.path.join(gpa, &.{ dir, name });
    defer gpa.free(path);
    return Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max_bytes + 1));
}

/// The composer's Ctrl-V.
pub const Clipboard = struct {
    gpa: Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    dir: ?[]const u8,
    marker: [open.len + id_len + 8]u8 = undefined,

    pub fn source(c: *Clipboard) tui.ImageSource {
        return .{ .ctx = c, .paste = paste };
    }

    fn paste(ctx: *anyopaque) tui.ImageSource.Result {
        const c: *Clipboard = @ptrCast(@alignCast(ctx));
        return .{ .marker = c.take() catch |err| return .{ .problem = switch (err) {
            error.NoTool => "Pasting images needs wl-clipboard or xclip",
            error.NoImage => "No supported image in the clipboard",
            error.StreamTooLong => "That image is over 3.75 MB; paste a smaller one",
            error.TooWide => "That image is over 8000 pixels on a side; paste a smaller one",
            error.NoStateDirectory => "No state directory for images; set HOME",
            error.Timeout => "The clipboard didn't answer",
            else => "Couldn't read or save the clipboard image",
        } } };
    }

    fn take(c: *Clipboard) ![]const u8 {
        const dir = c.dir orelse return error.NoStateDirectory;
        var arena_state: std.heap.ArenaAllocator = .init(c.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const bytes = try c.read(arena);
        const kind = sniff(bytes) orelse return error.NoImage;
        if (oversized(bytes)) return error.TooWide;
        // Named by content, so pasting the same picture twice keeps one file.
        const marker = try std.fmt.bufPrint(&c.marker, open ++ "{x:0>16}.{t}]", .{ std.hash.Wyhash.hash(0, bytes), kind });
        const opened = try Io.Dir.cwd().createDirPathOpen(c.io, dir, .{
            .permissions = @fromBackingInt(@as(std.posix.mode_t, 0o700)),
        });
        opened.close(c.io);
        try config.save(c.io, try std.fs.path.join(arena, &.{ dir, marker[open.len .. marker.len - 1] }), bytes);
        return marker;
    }

    fn read(c: *Clipboard, arena: Allocator) ![]const u8 {
        var found = false;
        if (c.has("WAYLAND_DISPLAY")) {
            if (c.offer(arena, &.{ "wl-paste", "--list-types" }, &.{ "wl-paste", "--no-newline", "--type" })) |bytes| return bytes else |err| switch (err) {
                error.FileNotFound => {},
                error.NoImage => found = true,
                else => |e| return e,
            }
        }
        if (c.has("DISPLAY")) {
            if (c.offer(arena, &.{ "xclip", "-selection", "clipboard", "-o", "-t", "TARGETS" }, &.{ "xclip", "-selection", "clipboard", "-o", "-t" })) |bytes| return bytes else |err| switch (err) {
                error.FileNotFound => {},
                else => |e| return e,
            }
        }
        return if (found) error.NoImage else error.NoTool;
    }

    fn has(c: *Clipboard, name: []const u8) bool {
        const value = c.env.get(name) orelse return false;
        return value.len > 0;
    }

    /// Ask what the clipboard offers, then fetch the first type we can send.
    fn offer(c: *Clipboard, arena: Allocator, list: []const []const u8, fetch: []const []const u8) ![]const u8 {
        const types = try c.output(arena, list);
        for (std.enums.values(Kind)) |kind| {
            var lines = std.mem.tokenizeAny(u8, types, "\r\n");
            while (lines.next()) |line| if (std.mem.eql(u8, line, kind.mime()))
                return c.output(arena, try std.mem.concat(arena, []const u8, &.{ fetch, &.{kind.mime()} }));
        }
        return error.NoImage;
    }

    fn output(c: *Clipboard, arena: Allocator, argv: []const []const u8) ![]const u8 {
        const result = try std.process.run(arena, c.io, .{
            .argv = argv,
            .stdout_limit = .limited(max_bytes),
            .stderr_limit = .limited(64 * 1024),
            .timeout = .{ .duration = .{ .raw = .fromSeconds(3), .clock = .awake } },
        });
        // An empty clipboard is a failure to both tools.
        return if (result.term.success()) result.stdout else error.NoImage;
    }
};

test "only markers a paste could have made name a file" {
    const testing = std.testing;
    var m: Markers = .{ .text = "see [Image 0123456789abcdef.png] and [Image ../../secret.png] [Image " ++
        "[Image 0123456789ABCDEF.png] [Image 0123456789abcdef.txt] [Image fedcba9876543210.jpeg]" };
    try testing.expectEqualStrings("0123456789abcdef.png", m.next().?);
    try testing.expectEqualStrings("fedcba9876543210.jpeg", m.next().?);
    try testing.expectEqual(@as(?[]const u8, null), m.next());
}

test "images are recognized by content and side length" {
    const testing = std.testing;
    try testing.expectEqual(Kind.webp, sniff("RIFF....WEBPVP8 ").?);
    try testing.expectEqual(@as(?Kind, null), sniff("<svg/>"));
    const head = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR";
    try testing.expect(!oversized(head ++ "\x00\x00\x1f\x40\x00\x00\x00\x01"));
    try testing.expect(oversized(head ++ "\x00\x00\x1f\x41\x00\x00\x00\x01"));
}
