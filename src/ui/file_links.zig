//! Resolve source references once, before the transcript takes ownership.
const std = @import("std");
const tui = @import("tui");
const Links = @This();
const Allocator = std.mem.Allocator;

io: std.Io,
home: ?[]const u8,
source_root: ?[]const u8,

pub fn init(io: std.Io, home: ?[]const u8, exe: []const u8) Links {
    const bin = std.fs.path.dirname(exe) orelse "";
    const suffix = "/zig-out/bin";
    return .{ .io = io, .home = home, .source_root = if (std.mem.endsWith(u8, bin, suffix)) bin[0 .. bin.len - suffix.len] else null };
}

fn regular(links: Links, arena: Allocator, path: []const u8) ?[]const u8 {
    const cwd = std.Io.Dir.cwd();
    const info = cwd.statFile(links.io, path, .{}) catch return null;
    if (info.kind != .file or info.permissions.toMode() & 0o111 != 0) return null;
    const absolute = cwd.realPathFileAlloc(links.io, path, arena) catch return null;
    if (std.mem.endsWith(u8, absolute, ".desktop")) return null;
    return absolute;
}

fn resolve(links: Links, arena: Allocator, raw: []const u8) ?[]const u8 {
    // isPath recognizes :line, :line:column and line ranges.
    if (!tui.highlight.isPath(raw, .code) or std.mem.find(u8, raw, "://") != null) return null;
    const name = raw[0 .. std.mem.findScalar(u8, raw, ':') orelse raw.len];
    if (std.mem.endsWith(u8, name, ".desktop")) return null;
    if (std.mem.startsWith(u8, name, "~/")) {
        const full = std.fs.path.join(arena, &.{ links.home orelse return null, name[2..] }) catch return null;
        return links.regular(arena, full);
    }
    if (links.regular(arena, name)) |path| return path;
    if (!std.mem.startsWith(u8, name, "src/") or std.mem.find(u8, name, "/../") != null) return null;
    const fallback = std.fs.path.join(arena, &.{ links.source_root orelse return null, name }) catch return null;
    return links.regular(arena, fallback);
}

fn uri(arena: Allocator, path: []const u8) ![]const u8 {
    var buf: std.Io.Writer.Allocating = .init(arena);
    try buf.writer.writeAll("file://");
    try (std.Uri.Component{ .raw = path }).formatPath(&buf.writer);
    return buf.written();
}

pub fn attach(links: Links, arena: Allocator, spans: []const tui.Span) ![]const tui.Span {
    var copy: ?[]tui.Span = null;
    for (spans, 0..) |span, i| {
        const target = span.style.link_url;
        if (target.len == 0 or tui.canvas.webUrl(target).len != 0) continue;
        if (copy == null) copy = try arena.dupe(tui.Span, spans);
        const style = &copy.?[i].style;
        style.link_url = "";
        if (links.resolve(arena, target)) |path| {
            style.link_url = try uri(arena, path);
            style.underline = true;
        }
    }
    return copy orelse spans;
}

test "local file targets encode paths and remove line numbers" {
    const t = std.testing;
    var dir = t.tmpDir(.{});
    defer dir.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try dir.dir.createDirPath(t.io, "src");
    try dir.dir.writeFile(t.io, .{ .sub_path = "src/example-test.zig", .data = "" });
    const root = try dir.dir.realPathFileAlloc(t.io, ".", a);
    const links = Links.init(t.io, root, try std.fs.path.join(a, &.{ root, "zig-out/bin/cinnamon" }));
    try t.expectEqualStrings("file:///a%20b/%23test.zig", try uri(a, "/a b/#test.zig"));
    try t.expectEqualStrings(links.resolve(a, "~/src/example-test.zig").?, links.resolve(a, "src/example-test.zig:12:9").?);
    for ([_][]const u8{ "src/no-file.xyz", "file:///tmp/test.zig", "src/", "src/../test.zig" }) |bad| try t.expect(links.resolve(a, bad) == null);
}
