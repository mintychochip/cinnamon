//! Cheap first-turn hints, not the opt-in project snapshot. Never read file
//! contents or execute repository code. Only the source listing has free names.
const std = @import("std");
const platform = @import("platform");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Name = []const u8;

const markers = [_]Name{
    "build.zig",      "Cargo.toml",  "go.mod",      "go.work",          "package.json", "pnpm-lock.yaml", "yarn.lock",     "bun.lock", "package-lock.json", "deno.json",    "tsconfig.json",
    "pyproject.toml", "uv.lock",     "poetry.lock", "requirements.txt", "setup.py",     "Gemfile",        "composer.json", "mix.exs",  "pom.xml",           "build.gradle", "build.gradle.kts",
    "CMakeLists.txt", "meson.build", "Makefile",    "justfile",         "Dockerfile",   "README.md",
};
const sources = [_]Name{ "src", "lib", "app", "packages", "apps", "cmd", "internal", "pkg", "crates", "api", "server", "client", "web", "backend", "frontend" };
const roots = sources ++ [_]Name{ "include", "test", "tests", "spec", "scripts", "docs", "bench" };
const max_bytes = 640;

pub fn build(arena: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map) ![]const u8 {
    return render(arena, io, .cwd(), env.get("PATH"));
}

fn available(io: Io, cwd: Io.Dir, path: ?Name, tool: Name) Name {
    // Bash treats empty PATH components as the working directory. Don't
    // claim absence when there is no PATH or an unusually large search.
    var parts = std.mem.splitScalar(u8, path orelse return "unknown", ':');
    for (0..128) |_| {
        const part = parts.next() orelse return "no";
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const file = if (part.len == 0) tool else std.fmt.bufPrint(&buf, "{s}/{s}", .{ part, tool }) catch continue;
        cwd.access(io, file, .{ .execute = true }) catch continue;
        const stat = cwd.statFile(io, file, .{}) catch continue;
        if (stat.kind == .file) return "yes";
    }
    return if (parts.next() == null) "no" else "unknown";
}

fn render(arena: Allocator, io: Io, cwd: Io.Dir, path: ?Name) !Name {
    var out: std.ArrayList(u8) = .empty;
    const rg = available(io, cwd, path, "rg");
    try out.print(arena, "PATH: rg={s} git={s}", .{ rg, available(io, cwd, path, "git") });
    if (std.mem.eql(u8, rg, "no")) try out.appendSlice(arena, " (use grep instead)");
    try out.append(arena, '\n');
    try out.appendSlice(arena, platform.orientation);

    // Fixed probes keep the result independent of filesystem order and of
    // how many generated files share the root. Never follow repo symlinks.
    const start = out.items.len;
    var source: ?Name = null;
    for (markers) |name| {
        const stat = cwd.statFile(io, name, .{ .follow_symlinks = false }) catch continue;
        if (stat.kind != .file or out.items.len - start + name.len > 192) continue;
        try out.print(arena, "{s}{s}", .{ if (out.items.len == start) "Root (selected): " else " ", name });
    }
    for (roots, 0..) |name, i| {
        const stat = cwd.statFile(io, name, .{ .follow_symlinks = false }) catch continue;
        if (stat.kind != .directory) continue;
        if (source == null and i < sources.len) source = name;
        try out.print(arena, "{s}{s}/", .{ if (out.items.len == start) "Root (selected): " else " ", name });
    }
    if (out.items.len != start) try out.append(arena, '\n');
    if (source) |name| try listSource(arena, io, cwd, name, &out);
    std.debug.assert(out.items.len <= max_bytes + platform.orientation.len);
    return out.toOwnedSlice(arena);
}

fn useful(entry: Io.Dir.Entry) bool {
    const name = entry.name;
    if (entry.kind == .file) {
        const stem = std.fs.path.stem(name);
        for ([_]Name{ "main", "index", "lib", "root", "app", "__init__" }) |known| {
            if (std.mem.eql(u8, stem, known)) {
                for ([_]Name{ ".zig", ".rs", ".go", ".py", ".js", ".ts", ".jsx", ".tsx", ".c", ".cpp", ".java", ".rb" }) |ext|
                    if (std.mem.eql(u8, std.fs.path.extension(name), ext)) return true;
            }
        }
        return false;
    }
    if (entry.kind != .directory or name.len == 0 or name.len > 32 or !std.ascii.isAlphanumeric(name[0])) return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return false;
    for ([_]Name{ "node_modules", "vendor", "target", "dist", "build", "out", "coverage", "generated", "venv", "zig-out", "secrets", "credentials" }) |skip|
        if (std.ascii.eqlIgnoreCase(name, skip)) return false;
    return true;
}

fn listSource(arena: Allocator, io: Io, cwd: Io.Dir, name: Name, out: *std.ArrayList(u8)) !void {
    const dir = cwd.openDir(io, name, .{ .iterate = true, .follow_symlinks = false }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    var entries: std.ArrayList(Name) = .empty;
    for (0..256) |_| {
        const entry = (it.next(io) catch return) orelse break;
        if (!useful(entry)) continue;
        try entries.append(arena, if (entry.kind == .directory) try std.fmt.allocPrint(arena, "{s}/", .{entry.name}) else try arena.dupe(u8, entry.name));
    } else return; // no order-dependent subset of a huge directory
    if (entries.items.len == 0) return;
    std.mem.sort(Name, entries.items, {}, struct {
        fn less(_: void, a: Name, b: Name) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    try out.print(arena, "{s}/ (selected, untrusted names):", .{name});
    for (entries.items) |entry| {
        if (out.items.len + entry.len + 2 > max_bytes) break;
        try out.print(arena, " {s}", .{entry});
    }
    try out.append(arena, '\n');
}

const testing = std.testing;

test "PATH checks execute permission, regular files, links and empty components" {
    if (@import("platform").is_windows) return error.SkipZigTest; // Zig 0.17 dirSetFilePermissions TODO on Windows
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.createDirPath(io, "bin/git");
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/rg", .data = "" });
    try testing.expectEqualStrings("no", available(io, tmp.dir, "bin", "git"));
    try testing.expectEqualStrings("no", available(io, tmp.dir, "bin", "rg"));
    try tmp.dir.setFilePermissions(io, "bin/rg", .executable_file, .{});
    try tmp.dir.symLink(io, "bin/rg", "git", .{});
    try testing.expectEqualStrings("yes", available(io, tmp.dir, "missing:bin", "rg"));
    try testing.expectEqualStrings("yes", available(io, tmp.dir, "bin:", "git"));
    try testing.expectEqualStrings("unknown", available(io, tmp.dir, null, "git"));
}

test "selected layout is shallow, filtered, sorted and bounded" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    for ([_]Name{ "tests", "src/zeta/deeper", "src/.env", "src/alpha", "src/not safe", "src/node_modules", "src/evil\nname", "src/-flag", "src/$(id)" }) |path| try tmp.dir.createDirPath(io, path);
    try tmp.dir.symLink(io, "alpha", "src/link", .{ .is_directory = true });
    for ([_]Name{ "build.zig", "src/main.zig", "src/main.key" }) |file| try tmp.dir.writeFile(io, .{ .sub_path = file, .data = "ignored" });
    try testing.expectEqualStrings("PATH: rg=no git=no (use grep instead)\n" ++ platform.orientation ++ "Root (selected): build.zig src/ tests/\nsrc/ (selected, untrusted names): alpha/ main.zig zeta/\n", try render(arena, io, tmp.dir, "missing"));
    for (0..60) |i| try tmp.dir.createDirPath(io, try std.fmt.allocPrint(arena, "src/long_module_name_{d}", .{i}));
    const text = try render(arena, io, tmp.dir, "missing");
    try testing.expect(text.len <= max_bytes);
    try testing.expectEqualStrings(text, try render(arena, io, tmp.dir, "missing"));
}
