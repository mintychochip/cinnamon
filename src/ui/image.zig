//! Images at both ends of a session. A clipboard paste saves the
//! picture under the state directory and puts a marker such as
//! `[Image 0123456789abcdef.png]` in the draft; the marker is plain
//! text, so history, steering, resending and `/reload` carry it
//! unchanged, and the agent swaps in the picture when it sends. The
//! other way round, `Files` reads the local image a reply names in
//! Markdown so the transcript can draw it.

const std = @import("std");
const platform = @import("platform");
const posix = platform.posix;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const optional_tool = @import("../core/optional_tool.zig");
const tui = @import("tui");
const config = @import("../config/config.zig");

/// Providers cap an image at 5 MB, counted after base64 adds a third.
pub const max_bytes = 3_750_000;
const max_side = 8000;
const max_error_bytes = 64 * 1024;
const clipboard_wait_s = if (platform.is_windows) 15 else 3; // .NET can start slowly
const convert_wait_s = 5;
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

pub fn oversized(bytes: []const u8) bool {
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
/// Room for any marker `keep` writes.
pub const marker_len = open.len + id_len + ".jpeg]".len;

/// Saves a picture for a prompt and returns the marker that names it.
pub fn keep(arena: Allocator, io: Io, dir: []const u8, bytes: []const u8, buf: []u8) ![]const u8 {
    const kind = sniff(bytes) orelse return error.NoImage;
    if (oversized(bytes)) return error.TooWide;
    // Named by content, so pasting the same picture twice keeps one file.
    const marker = try std.fmt.bufPrint(buf, open ++ "{x:0>16}.{t}]", .{ std.hash.Wyhash.hash(0, bytes), kind });
    const opened = try Io.Dir.cwd().createDirPathOpen(io, dir, .{
        .permissions = @fromBackingInt(@as(posix.mode_t, 0o700)),
    });
    opened.close(io);
    try config.save(io, try std.fs.path.join(arena, &.{ dir, marker[open.len .. marker.len - 1] }), bytes);
    return marker;
}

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
        return keep(arena, c.io, dir, bytes, &c.marker);
    }

    fn read(c: *Clipboard, arena: Allocator) ![]const u8 {
        if (platform.is_macos) return c.appleScript(arena);
        if (platform.is_windows) return c.powerShell(arena);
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

    /// macOS converts whatever picture it holds to PNG, and AppleScript
    /// prints the bytes as «data PNGf89504E47…».
    fn appleScript(c: *Clipboard, arena: Allocator) ![]const u8 {
        const result = optional_tool.run(arena, c.io, .{
            .argv = &.{ "osascript", "-e", "the clipboard as «class PNGf»" },
            .stdout_limit = .limited(2 * max_bytes + 64),
            .stderr_limit = .limited(max_error_bytes),
            .timeout = .{ .duration = .{ .raw = .fromSeconds(clipboard_wait_s), .clock = .awake } },
        }) catch |err| return if (err == error.FileNotFound) error.NoTool else err;
        return if (result.term.success()) appleData(arena, result.stdout) else error.NoImage;
    }

    /// Windows converts whatever picture it holds to a bitmap, and .NET writes
    /// that as PNG.
    fn powerShell(c: *Clipboard, arena: Allocator) ![]const u8 {
        return c.output(arena, &.{
            "powershell.exe", "-NoProfile", "-NonInteractive", "-STA", "-Command",
            \\Add-Type -AssemblyName System.Windows.Forms, System.Drawing
            \\$image = [Windows.Forms.Clipboard]::GetImage()
            \\if (-not $image) { exit 1 }
            \\$png = New-Object IO.MemoryStream
            \\$image.Save($png, [Drawing.Imaging.ImageFormat]::Png)
            \\$png.WriteTo([Console]::OpenStandardOutput())
        }) catch |err| if (err == error.FileNotFound) error.NoTool else err;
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
        const result = try optional_tool.run(arena, c.io, .{
            .argv = argv,
            .stdout_limit = .limited(max_bytes),
            .stderr_limit = .limited(max_error_bytes),
            .timeout = .{ .duration = .{ .raw = .fromSeconds(clipboard_wait_s), .clock = .awake } },
        });
        // An empty clipboard is a failure to both tools.
        return if (result.term.success()) result.stdout else error.NoImage;
    }
};

/// Local image files for the transcript. Only regular files load,
/// relative to the working directory or `~/`, and a URL stays a link:
/// a reply shouldn't be able to make the terminal fetch anything, and
/// the model can download a picture itself when it wants one shown.
///
/// PNG, JPEG, GIF, BMP, SVG and CAD models decode in the TUI library. Anything
/// else — WebP, AVIF, HEIC, TIFF — goes through `ffmpeg` when the
/// machine has it, the way language servers are an optional extra,
/// and stays a link when it doesn't. The conversion runs once, when
/// the line commits; the decoded picture is what gets kept.
pub const Files = struct {
    io: Io,
    home: ?[]const u8,

    pub fn source(f: *Files) tui.Pictures.Loader {
        return .{ .ctx = f, .load = loadFile, .raw = loadRaw };
    }

    fn loadRaw(ctx: *anyopaque, gpa: Allocator, named: []const u8) ?[]u8 {
        const f: *Files = @ptrCast(@alignCast(ctx));
        const path = (f.resolve(gpa, named) catch return null) orelse return null;
        defer gpa.free(path);
        return f.contents(gpa, path);
    }

    fn contents(f: *Files, gpa: Allocator, named: []const u8) ?[]u8 {
        var host: [std.fs.max_path_bytes]u8 = undefined;
        const path = @import("../tools/sandbox.zig").hostPath(named, &host);
        const limit = tui.picture.max_file_bytes;
        const stat = Io.Dir.cwd().statFile(f.io, path, .{}) catch return null;
        if (stat.kind != .file or stat.size == 0 or stat.size > limit) return null;
        return Io.Dir.cwd().readFileAlloc(f.io, path, gpa, .limited(limit + 1)) catch null;
    }

    fn loadFile(ctx: *anyopaque, gpa: Allocator, named: []const u8) ?[]u8 {
        const f: *Files = @ptrCast(@alignCast(ctx));
        return f.read(gpa, named) catch null;
    }

    fn read(f: *Files, gpa: Allocator, named: []const u8) !?[]u8 {
        const path = (try f.resolve(gpa, named)) orelse return null;
        defer gpa.free(path);
        const bytes = f.contents(gpa, path) orelse return null;
        if (tui.picture.native(bytes)) return bytes;
        defer gpa.free(bytes);
        if (bytes.len > tui.picture.max_bytes) return null;
        return f.convert(gpa, path);
    }

    /// The filesystem path a Markdown destination means, or null for
    /// anything that isn't a local file.
    fn resolve(f: *Files, gpa: Allocator, named: []const u8) !?[]u8 {
        var rest = named;
        if (std.mem.startsWith(u8, rest, "file://")) {
            rest = rest[7..];
            if (std.mem.startsWith(u8, rest, "localhost/")) rest = rest[9..];
            if (!std.mem.startsWith(u8, rest, "/")) return null;
            // `file:///C:/a.png`
            if (platform.is_windows and rest.len >= 3 and std.ascii.isAlphabetic(rest[1]) and rest[2] == ':') rest = rest[1..];
        } else if (std.mem.find(u8, rest, "://") != null) {
            return null;
        }
        const plain = try unescape(gpa, rest);
        defer gpa.free(plain);
        if (std.mem.startsWith(u8, plain, "~/")) {
            const home = f.home orelse return null;
            return try std.fs.path.join(gpa, &.{ home, plain[2..] });
        }
        if (plain.len == 0 or std.mem.findScalar(u8, plain, 0) != null) return null;
        return try gpa.dupe(u8, plain);
    }

    fn convert(f: *Files, gpa: Allocator, path: []const u8) !?[]u8 {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const named = if (std.mem.startsWith(u8, path, "-"))
            try std.fmt.allocPrint(arena, "./{s}", .{path})
        else
            path;
        const result = optional_tool.run(arena, f.io, .{
            .argv = &.{
                "ffmpeg",  "-nostdin", "-v",        "error", "-protocol_whitelist", "file",
                "-i",      named,      "-frames:v", "1",     "-f",                  "image2pipe",
                "-vcodec", "png",      "-",
            },
            .stdout_limit = .limited(tui.picture.max_bytes),
            .stderr_limit = .limited(max_error_bytes),
            .timeout = .{ .duration = .{ .raw = .fromSeconds(convert_wait_s), .clock = .awake } },
        }) catch return null;
        if (!result.term.success() or result.stdout.len == 0) return null;
        const bytes: ?[]u8 = try gpa.dupe(u8, result.stdout);
        return bytes;
    }
};

/// Percent escapes in a Markdown destination, decoded. A bad escape
/// stays as it was written, because a file can honestly be called
/// `100%.png`.
fn unescape(gpa: Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == '%' and i + 2 < text.len) {
            if (std.fmt.parseInt(u8, text[i + 1 ..][0..2], 16)) |byte| {
                try out.append(gpa, byte);
                i += 3;
                continue;
            } else |_| {}
        }
        try out.append(gpa, text[i]);
        i += 1;
    }
    return out.toOwnedSlice(gpa);
}

test "missing clipboard tools leave no child behind" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const env = std.process.Environ.Map.init(gpa);
    var clipboard: Clipboard = .{ .gpa = gpa, .io = io, .env = &env, .dir = null };
    if (platform.is_macos or platform.is_windows) return error.SkipZigTest; // counts them in /proc
    const children = "/proc/thread-self/children";
    const before = try Io.Dir.cwd().readFileAlloc(io, children, gpa, .limited(4096));
    defer gpa.free(before);
    for (0..3) |_| try std.testing.expectError(error.FileNotFound, clipboard.output(gpa, &.{"/proc/self/no-such-sairen-command"}));
    const after = try Io.Dir.cwd().readFileAlloc(io, children, gpa, .limited(4096));
    defer gpa.free(after);
    try std.testing.expectEqualStrings(before, after);
}

fn appleData(arena: Allocator, text: []const u8) ![]const u8 {
    const open_mark = "«data PNGf";
    const from = (std.mem.find(u8, text, open_mark) orelse return error.NoImage) + open_mark.len;
    const to = std.mem.findPos(u8, text, from, "»") orelse return error.NoImage;
    const bytes = try arena.alloc(u8, (to - from) / 2);
    return std.fmt.hexToBytes(bytes, text[from..to]) catch error.NoImage;
}

test "a picture is read out of what AppleScript prints" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try std.testing.expectEqualStrings("\x89PNG", try appleData(a, "«data PNGf89504E47»\n"));
    for ([_][]const u8{ "", "«data PNGf8950", "«data PNGf8»", "«data TIFF00»" }) |bad| try std.testing.expectError(error.NoImage, appleData(a, bad));
}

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
