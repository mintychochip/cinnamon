//! Plugins the user installed: `plugins/NAME/plugin.json` in the config
//! directory. Each can add script helpers, slash commands and instructions.
//! Everything is read once at startup, so using one costs no extra turn.
//! Projects can't supply plugins: opening a repository mustn't install code.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const config = @import("config.zig");
const script = @import("../tools/script.zig");
const interactive = @import("../ui/interactive.zig");
const max_manifest_bytes = 64 * 1024;

pub const Tool = struct {
    name: []const u8,
    description: []const u8,
    /// An executable, relative to the plugin's directory until it's loaded.
    run: []const u8,
    /// Arguments only; the `m.NAME` in front is generated.
    usage: []const u8 = "",
    example: []const u8 = "",
    concepts: []const u8 = "",
};

pub const Command = struct {
    name: []const u8,
    description: []const u8,
    prompt: []const u8,
};

const Manifest = struct {
    description: []const u8 = "",
    instructions: []const u8 = "",
    tools: []const Tool = &.{},
    commands: []const Command = &.{},
};

const Plugin = struct { name: []const u8, manifest: Manifest };

/// Loaded plugins, sorted by name so the prompt prefix stays cacheable.
pub const Set = struct {
    path: []const u8 = "",
    plugins: []const Plugin = &.{},
    tools: []const Tool = &.{},
    commands: []const Command = &.{},
    /// One line for each plugin that was skipped, and why.
    problems: []const []const u8 = &.{},

    /// What the system prompt says about them; empty without any.
    pub fn prompt(s: Set, arena: Allocator) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        if (s.tools.len > 0) try out.appendSlice(arena, "\nPlugins the user installed add these to execute:");
        for (s.tools) |tool| try out.print(arena, "\n  {s} — {s}", .{ try signature(arena, tool), tool.description });
        for (s.plugins) |plugin| {
            const text = std.mem.trim(u8, plugin.manifest.instructions, " \t\r\n");
            if (text.len > 0) try out.print(arena, "\n\nInstructions from the user's {s} plugin:\n{s}\n", .{ plugin.name, text });
        }
        return out.items;
    }

    /// The prompt a slash command stands for, or null if no plugin has it.
    /// `text` is a whole line that starts with `/` or `./`.
    pub fn expand(s: Set, arena: Allocator, text: []const u8) !?[]const u8 {
        const rest = text[(std.mem.findScalar(u8, text, '/') orelse return null) + 1 ..];
        const end = std.mem.findAny(u8, rest, " \t") orelse rest.len;
        const args = std.mem.trim(u8, rest[end..], " \t");
        for (s.commands) |cmd| {
            if (!std.mem.eql(u8, cmd.name, rest[0..end])) continue;
            const slot = "$ARGUMENTS";
            if (std.mem.find(u8, cmd.prompt, slot) != null)
                return try std.mem.replaceOwned(u8, arena, cmd.prompt, slot, args);
            return try std.mem.concat(arena, u8, &.{ cmd.prompt, if (args.len > 0) "\n\n" else "", args });
        }
        return null;
    }
};

pub fn signature(arena: Allocator, tool: Tool) ![]const u8 {
    return std.mem.concat(arena, u8, &.{ "m.", tool.name, if (tool.usage.len > 0) " " else "", tool.usage });
}

pub fn load(arena: Allocator, io: Io, env: *const std.process.Environ.Map) !Set {
    return loadFrom(arena, io, try config.path(arena, env, "plugins"));
}

fn loadFrom(arena: Allocator, io: Io, configured: []const u8) !Set {
    // Scripts can cd, so the paths they run have to be absolute.
    const path = if (std.fs.path.isAbsolute(configured)) configured else try std.fs.path.join(arena, &.{ try std.process.currentPathAlloc(io, arena), configured });
    var set: Set = .{ .path = path };
    var problems: std.ArrayList([]const u8) = .empty;
    var names: std.ArrayList([]const u8) = .empty;
    scan(arena, io, path, &names) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound => return set,
        else => try problems.append(arena, try std.fmt.allocPrint(arena, "can't read {s} ({t})", .{ path, err })),
    };
    std.mem.sort([]const u8, names.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);

    var plugins: std.ArrayList(Plugin) = .empty;
    var tools: std.ArrayList(Tool) = .empty;
    var commands: std.ArrayList(Command) = .empty;
    for (names.items) |name| {
        const dir = try std.fs.path.join(arena, &.{ path, name });
        var why: []const u8 = "";
        const manifest = read(arena, io, dir, name, set, &why) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Invalid => {
                try problems.append(arena, try std.fmt.allocPrint(arena, "plugin {s} skipped: {s}", .{ if (validName(name)) name else "with an invalid name", why }));
                continue;
            },
        };
        try plugins.append(arena, .{ .name = name, .manifest = manifest });
        try tools.appendSlice(arena, manifest.tools);
        try commands.appendSlice(arena, manifest.commands);
        set.tools = tools.items;
        set.commands = commands.items;
    }
    set.plugins = plugins.items;
    set.problems = problems.items;
    return set;
}

fn scan(arena: Allocator, io: Io, path: []const u8, names: *std.ArrayList([]const u8)) !void {
    var dir = try Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        // A symlink to a checkout is a normal way to develop a plugin.
        if (entry.name[0] == '.' or entry.kind == .file) continue;
        try names.append(arena, try arena.dupe(u8, entry.name));
    }
}

/// All or nothing, so a plugin never runs with half of its helpers.
fn read(arena: Allocator, io: Io, dir: []const u8, name: []const u8, loaded: Set, why: *[]const u8) error{ OutOfMemory, Invalid }!Manifest {
    if (!validName(name)) return invalid(arena, why, "{s}", .{name_rule});
    const file = try std.fs.path.join(arena, &.{ dir, "plugin.json" });
    const text = Io.Dir.cwd().readFileAlloc(io, file, arena, .limited(max_manifest_bytes)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return invalid(arena, why, "can't read plugin.json ({t})", .{err}),
    };
    var scanner: std.json.Scanner = .initCompleteInput(arena, text);
    var diagnostics: std.json.Diagnostics = .{};
    scanner.enableDiagnostics(&diagnostics);
    var manifest = std.json.parseFromTokenSourceLeaky(Manifest, arena, &scanner, .{ .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return invalid(arena, why, "plugin.json line {d}: {t}", .{ diagnostics.getLine(), err }),
    };
    if (!plain(manifest.description)) return invalid(arena, why, "description must be one line", .{});

    const tools = try arena.dupe(Tool, manifest.tools);
    for (tools, 0..) |*tool, i| {
        if (!validName(tool.name)) return invalid(arena, why, "tool {d}: {s}", .{ i + 1, name_rule });
        if (script.reserved(tool.name)) return invalid(arena, why, "m.{s} is built in", .{tool.name});
        if (taken(tools[0..i], tool.name) or taken(loaded.tools, tool.name)) return invalid(arena, why, "m.{s} is already defined", .{tool.name});
        if (tool.description.len == 0 or !plain(tool.description) or !plain(tool.usage))
            return invalid(arena, why, "m.{s} needs a one-line description, and usage must be one line", .{tool.name});
        if (tool.run.len == 0 or std.fs.path.isAbsolute(tool.run)) return invalid(arena, why, "m.{s}: run must be a path inside the plugin", .{tool.name});
        tool.run = try std.fs.path.join(arena, &.{ dir, tool.run });
        const stat = Io.Dir.cwd().statFile(io, tool.run, .{}) catch |err| return invalid(arena, why, "m.{s}: can't open its run file ({t})", .{ tool.name, err });
        if (stat.kind != .file) return invalid(arena, why, "m.{s}: run isn't a file", .{tool.name});
        Io.Dir.cwd().access(io, tool.run, .{ .execute = true }) catch return invalid(arena, why, "m.{s}: its run file isn't executable; chmod +x it", .{tool.name});
    }
    manifest.tools = tools;
    for (manifest.commands, 0..) |cmd, i| {
        if (!validName(cmd.name)) return invalid(arena, why, "command {d}: {s}", .{ i + 1, name_rule });
        if (interactive.reserved(cmd.name)) return invalid(arena, why, "/{s} is built in", .{cmd.name});
        if (taken(manifest.commands[0..i], cmd.name) or taken(loaded.commands, cmd.name)) return invalid(arena, why, "/{s} is already defined", .{cmd.name});
        if (cmd.description.len == 0 or !plain(cmd.description)) return invalid(arena, why, "/{s} needs a one-line description", .{cmd.name});
        if (std.mem.trim(u8, cmd.prompt, " \t\r\n").len == 0) return invalid(arena, why, "/{s} needs a prompt", .{cmd.name});
    }
    return manifest;
}

fn invalid(arena: Allocator, why: *[]const u8, comptime fmt: []const u8, args: anytype) error{ OutOfMemory, Invalid } {
    why.* = try std.fmt.allocPrint(arena, fmt, args);
    return error.Invalid;
}

fn taken(items: anytype, name: []const u8) bool {
    for (items) |item| if (std.mem.eql(u8, item.name, name)) return true;
    return false;
}

const name_rule = "names are 1 to 32 lowercase letters, digits, - or _, starting with a letter";

/// Names become Bash functions and slash commands, so nothing needs quoting.
fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 32 or !std.ascii.isLower(name[0])) return false;
    for (name) |c| if (!std.ascii.isLower(c) and !std.ascii.isDigit(c) and c != '-' and c != '_') return false;
    return true;
}

/// One line without control bytes, since it's drawn in the terminal.
fn plain(text: []const u8) bool {
    for (text) |c| if (std.ascii.isControl(c)) return false;
    return true;
}

/// `cmn plugins`
pub fn report(set: Set, out: *Io.Writer, err: *Io.Writer) !u8 {
    if (set.plugins.len == 0 and set.problems.len == 0) try out.print("No plugins in {s}\n", .{set.path});
    for (set.plugins) |plugin| {
        try out.print("{s}{s}{s}\n", .{ plugin.name, if (plugin.manifest.description.len > 0) "  " else "", plugin.manifest.description });
        for (plugin.manifest.tools) |tool| try out.print("  m.{s}  {s}\n", .{ tool.name, tool.description });
        for (plugin.manifest.commands) |cmd| try out.print("  /{s}  {s}\n", .{ cmd.name, cmd.description });
        if (plugin.manifest.instructions.len > 0) try out.writeAll("  adds instructions\n");
    }
    try out.flush();
    try warn(set, err);
    return if (set.problems.len > 0) 1 else 0;
}

pub fn warn(set: Set, err: *Io.Writer) !void {
    for (set.problems) |problem| try err.print("cinnamon: {s}\n", .{problem});
    try err.flush();
}

const testing = std.testing;

test "plugins load in order, and a broken one is skipped whole" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const cases = [_][2][]const u8{
        .{ "zeta", "{\"instructions\":\"Be brief.\"}" },
        .{ "alpha", "{\"commands\":[{\"name\":\"review\",\"description\":\"Review\",\"prompt\":\"Review $ARGUMENTS now\"},{\"name\":\"tidy\",\"description\":\"Tidy\",\"prompt\":\"Tidy up\"}]}" },
        .{ "clash", "{\"commands\":[{\"name\":\"fine\",\"description\":\"x\",\"prompt\":\"x\"},{\"name\":\"review\",\"description\":\"x\",\"prompt\":\"x\"}]}" },
        .{ "builtin", "{\"tools\":[{\"name\":\"read\",\"description\":\"x\",\"run\":\"x\"}]}" },
        .{ "slash", "{\"commands\":[{\"name\":\"quit\",\"description\":\"x\",\"prompt\":\"x\"}]}" },
        .{ "typo", "{\n\"tool\":[]}" },
        .{ "gone", "{\"tools\":[{\"name\":\"gone\",\"description\":\"x\",\"run\":\"missing\"}]}" },
        .{ "Bad", "{}" },
    };
    for (cases) |case| {
        try tmp.dir.createDirPath(io, case[0]);
        try tmp.dir.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}/plugin.json", .{case[0]}), .data = case[1] });
    }
    const set = try loadFrom(a, io, try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path}));
    try testing.expect(std.fs.path.isAbsolute(set.path));
    try testing.expectEqual(2, set.plugins.len);
    try testing.expectEqualStrings("alpha", set.plugins[0].name);
    try testing.expectEqualStrings("zeta", set.plugins[1].name);
    try testing.expectEqual(2, set.commands.len);
    const problems = try std.mem.join(a, "\n", set.problems);
    for ([_][]const u8{ "/review is already defined", "m.read is built in", "/quit is built in", "typo skipped: plugin.json line 2: UnknownField", "can't open its run file", "invalid name" }) |want|
        try testing.expect(std.mem.find(u8, problems, want) != null);
    try testing.expect(std.mem.find(u8, try set.prompt(a), "zeta plugin:\nBe brief.") != null);

    try testing.expectEqualStrings("Review src/a b now", (try set.expand(a, "/review  src/a b")).?);
    try testing.expectEqualStrings("Tidy up", (try set.expand(a, "./tidy")).?);
    try testing.expectEqualStrings("Tidy up\n\nsrc", (try set.expand(a, "/tidy src")).?);
    try testing.expectEqual(@as(?[]const u8, null), try set.expand(a, "/fine"));
}

test "no plugin directory means nothing in the prompt" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const set = try loadFrom(a, testing.io, "/nonexistent/cinnamon/plugins");
    try testing.expectEqual(0, set.problems.len);
    try testing.expectEqualStrings("", try set.prompt(a));
}
