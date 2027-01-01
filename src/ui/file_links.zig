//! Resolve local link targets to paths the transcript can open.
const std = @import("std");
const platform = @import("platform");
const tui = @import("tui");
const Links = @This();
const Allocator = std.mem.Allocator;

io: std.Io,
home: ?[]const u8,
source_root: ?[]const u8,

pub fn init(io: std.Io, home: ?[]const u8, exe: []const u8) Links {
    const bin = std.fs.path.dirname(exe) orelse "";
    const suffix = "/zig-out/bin";
    const matched = bin.len >= suffix.len and blk: {
        const tail = bin[bin.len - suffix.len ..];
        for (tail, suffix) |a, b| {
            const na = if (a == '\\') '/' else a;
            if (na != b) break :blk false;
        }
        break :blk true;
    };
    return .{ .io = io, .home = home, .source_root = if (matched) bin[0 .. bin.len - suffix.len] else null };
}

fn openable(links: Links, arena: Allocator, path: []const u8) ?[]const u8 {
    const cwd = std.Io.Dir.cwd();
    const info = cwd.statFile(links.io, path, .{}) catch return null;
    // A folder opens in the file manager and needs its execute bits to
    // be entered at all. An executable file stays closed, because a
    // click in a transcript shouldn't be able to run a program.
    if (info.kind != .file and info.kind != .directory) return null;
    if (info.kind == .file and platform.modeBits(info.permissions) & 0o111 != 0) return null;
    const absolute = cwd.realPathFileAlloc(links.io, path, arena) catch return null;
    if (std.mem.endsWith(u8, absolute, ".desktop")) return null;
    return absolute;
}

fn resolve(links: Links, arena: Allocator, raw: []const u8) ?[]const u8 {
    const name = tui.highlight.localTarget(raw) orelse return null;
    if (links.resolveName(arena, name)) |path| return path;
    // A Markdown destination is a URI, so a space may arrive as %20.
    // The literal name goes first, because a file can really be called
    // that, and the decoded one earns no checks the first didn't pass.
    if (std.mem.findScalar(u8, name, '%') == null) return null;
    const copy = arena.dupe(u8, name) catch return null;
    const decoded = std.Uri.percentDecodeInPlace(copy);
    if (std.mem.eql(u8, decoded, name)) return null;
    return links.resolveName(arena, decoded);
}

fn resolveName(links: Links, arena: Allocator, name: []const u8) ?[]const u8 {
    if (std.mem.endsWith(u8, name, ".desktop")) return null;
    if (std.mem.eql(u8, name, "~")) return links.openable(arena, links.home orelse return null);
    if (std.mem.startsWith(u8, name, "~/")) {
        const full = std.fs.path.join(arena, &.{ links.home orelse return null, name[2..] }) catch return null;
        return links.openable(arena, full);
    }
    if (links.openable(arena, name)) |path| return path;
    const source = std.mem.eql(u8, name, "src") or std.mem.startsWith(u8, name, "src/");
    if (!source or std.mem.find(u8, name, "/../") != null or std.mem.endsWith(u8, name, "/..")) return null;
    const fallback = std.fs.path.join(arena, &.{ links.source_root orelse return null, name }) catch return null;
    return links.openable(arena, fallback);
}

fn uri(arena: Allocator, path: []const u8) ![]const u8 {
    var buf: std.Io.Writer.Allocating = .init(arena);
    const norm = if (comptime platform.is_windows) try std.mem.replaceOwned(u8, arena, path, "\\", "/") else path;
    if (comptime platform.is_windows) {
        if (norm.len >= 2 and std.ascii.isAlphabetic(norm[0]) and norm[1] == ':') {
            try buf.writer.writeAll("file:///");
            try buf.writer.writeAll(norm[0..2]);
            try (std.Uri.Component{ .raw = norm[2..] }).formatPath(&buf.writer);
            return buf.written();
        }
    }
    try buf.writer.writeAll(if (std.mem.startsWith(u8, norm, "/")) "file://" else "file:///");
    try (std.Uri.Component{ .raw = norm }).formatPath(&buf.writer);
    return buf.written();
}

pub fn attach(links: Links, arena: Allocator, spans: []const tui.Span) ![]const tui.Span {
    var copy: ?[]tui.Span = null;
    // A label and the destination beside it name the same target, and
    // a table asks again at every width, so don't stat either twice.
    var last: ?struct { target: []const u8, uri: ?[]const u8 } = null;
    for (spans, 0..) |span, i| {
        const target = span.style.link_url;
        if (target.len == 0 or tui.canvas.webUrl(target).len != 0) continue;
        if (copy == null) copy = try arena.dupe(tui.Span, spans);
        const style = &copy.?[i].style;
        style.link_url = "";
        // The underline promises a click will do something, so a
        // missing or closed target doesn't keep one.
        style.underline = false;
        if (last == null or !std.mem.eql(u8, last.?.target, target)) {
            last = .{ .target = target, .uri = if (links.resolve(arena, target)) |path| try uri(arena, path) else null };
        }
        if (last.?.uri) |resolved| {
            style.link_url = resolved;
            style.underline = true;
        }
    }
    return copy orelse spans;
}

test "local targets open files and folders, but never programs" {
    if (platform.is_windows) return error.SkipZigTest; // Zig 0.17 dirSetFilePermissions TODO on Windows
    const t = std.testing;
    var dir = t.tmpDir(.{});
    defer dir.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try dir.dir.createDirPath(t.io, "src/example-dir");
    try dir.dir.writeFile(t.io, .{ .sub_path = "src/example-test.zig", .data = "" });
    try dir.dir.writeFile(t.io, .{ .sub_path = "src/run-test", .data = "" });
    try dir.dir.writeFile(t.io, .{ .sub_path = "src/app-test.desktop", .data = "" });
    try dir.dir.writeFile(t.io, .{ .sub_path = "src/my file-test.zig", .data = "" });
    try dir.dir.setFilePermissions(t.io, "src/run-test", .executable_file, .{});
    const root = try dir.dir.realPathFileAlloc(t.io, ".", a);
    const links = Links.init(t.io, root, try std.fs.path.join(a, &.{ root, "zig-out/bin/sairen" }));
    try t.expectEqualStrings("file:///a%20b/%23test.zig", try uri(a, "/a b/#test.zig"));
    try t.expectEqualStrings(links.resolve(a, "~/src/example-test.zig").?, links.resolve(a, "src/example-test.zig:12:9").?);
    try t.expectEqualStrings(links.resolve(a, "~/src/example-test.zig").?, links.resolve(a, "~/src/example-test.zig#heading").?);
    // A folder carries execute bits of its own, and an explicit link
    // doesn't need a trailing slash or a familiar extension to name one.
    const folder = try std.fs.path.join(a, &.{ root, "src/example-dir" });
    for ([_][]const u8{ folder, "~/src/example-dir", "src/example-dir", "src/example-dir/" }) |target| {
        try t.expectEqualStrings(folder, links.resolve(a, target).?);
    }
    try t.expectEqualStrings(try std.fs.path.join(a, &.{ root, "src" }), links.resolve(a, "~/src").?);
    try t.expectEqualStrings(links.resolve(a, "~/src/my file-test.zig").?, links.resolve(a, "~/src/my%20file-test.zig").?);
    for ([_][]const u8{ "src/no-file.xyz", "file:///tmp/test.zig", "javascript:alert(1)", "mailto:a@example.org", "#anchor", "src/../test.zig", "~/src/run-test", "~/src/app-test.desktop", "~/src/app-test%2edesktop" }) |bad| {
        try t.expect(links.resolve(a, bad) == null);
    }
}
