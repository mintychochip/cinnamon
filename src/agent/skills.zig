//! Agent skills: folders in `.agents/skills` whose SKILL.md says what they're
//! for. Only names and descriptions join the system prompt. The model reads a
//! body with m.read, in the same script as its other reads, when one fits.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const rules = @import("rules.zig");

const folder = ".agents/skills";
/// Frontmatter has to end within this much of the file.
const head_limit = 8 * 1024;
/// A description is sent with every request, so a long one is cut short.
const description_limit = 300;
/// Past this much text, the remaining skills are listed by name alone.
const text_limit = 12 * 1024;
const max_skills = 200;

pub const Set = struct {
    /// The system prompt section; empty without any skills.
    text: []const u8 = "",
    /// Skills or folders that aren't listed, each with the reason.
    skipped: []const []const u8 = &.{},
};

const intro =
    \\
    \\
    \\Skills hold instructions for particular kinds of work. When the task matches one, m.read its SKILL.md in the same script as your first reads and follow it. Ignore the others. Paths inside a skill are relative to its folder.
    \\
;

/// Nearest folder first, `personal` last, and the first skill with a name
/// wins. As with AGENTS.md, a folder above `cwd` counts only if it's trusted.
pub fn load(arena: Allocator, io: Io, cwd: []const u8, personal: ?[]const u8, trust: ?rules.Trust) !Set {
    const root = try rules.repositoryRoot(arena, io, cwd);
    var l: Loader = .{ .arena = arena, .io = io };
    var dir = cwd;
    while (true) {
        const path = try std.fs.path.join(arena, &.{ dir, folder });
        if (dir.len == cwd.len or (if (trust) |t| t.allows(t.ctx, dir) else false)) {
            try l.add(path);
        } else if (Io.Dir.cwd().statFile(io, path, .{})) |_| {
            try l.skip(path, "folder not trusted");
        } else |_| {}
        if (dir.len <= root.len) break;
        dir = std.fs.path.dirname(dir) orelse break;
    }
    if (personal) |path| try l.add(path);
    return .{ .text = l.text.items, .skipped = l.skipped.items };
}

const Loader = struct {
    arena: Allocator,
    io: Io,
    text: std.ArrayList(u8) = .empty,
    names: std.ArrayList([]const u8) = .empty,
    skipped: std.ArrayList([]const u8) = .empty,

    fn skip(l: *Loader, path: []const u8, why: []const u8) !void {
        try l.skipped.append(l.arena, try std.fmt.allocPrint(l.arena, "{f} ({s})", .{ std.zig.fmtString(path), why }));
    }

    fn add(l: *Loader, path: []const u8) !void {
        var found: std.ArrayList([]const u8) = .empty;
        l.scan(path, &found) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.FileNotFound, error.NotDir => return,
            else => return l.skip(path, @errorName(err)),
        };
        // A stable order keeps the prompt prefix cacheable.
        std.mem.sort([]const u8, found.items, {}, struct {
            fn less(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.less);
        var headed = false;
        next: for (found.items) |name| {
            for (l.names.items) |other| if (std.mem.eql(u8, name, other)) continue :next;
            const file = try std.fs.path.join(l.arena, &.{ path, name, "SKILL.md" });
            var why: []const u8 = "";
            const description = (l.describe(file, &why) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Hidden => continue,
                error.Invalid => {
                    try l.skip(file, why);
                    continue;
                },
            }) orelse continue;
            if (l.names.items.len == max_skills) return l.skip(path, "too many skills");
            try l.names.append(l.arena, name);
            if (l.text.items.len == 0) try l.text.appendSlice(l.arena, intro);
            if (!headed) try l.text.print(l.arena, "In {f}/NAME/SKILL.md:\n", .{std.zig.fmtString(path)});
            headed = true;
            if (l.text.items.len + name.len + description.len > text_limit) {
                try l.text.print(l.arena, "- {s}\n", .{name});
            } else {
                try l.text.print(l.arena, "- {s}: {s}\n", .{ name, description });
            }
        }
    }

    fn scan(l: *Loader, path: []const u8, found: *std.ArrayList([]const u8)) !void {
        var dir = try Io.Dir.cwd().openDir(l.io, path, .{ .iterate = true });
        defer dir.close(l.io);
        var it = dir.iterate();
        while (try it.next(l.io)) |entry| {
            // Installers symlink skills to a checkout.
            if (entry.kind == .file or !validName(entry.name)) continue;
            try found.append(l.arena, try l.arena.dupe(u8, entry.name));
        }
    }

    /// Null when the folder has no SKILL.md, so it isn't a skill.
    fn describe(l: *Loader, file: []const u8, why: *[]const u8) error{ OutOfMemory, Invalid, Hidden }!?[]const u8 {
        // Opening a FIFO would wait for a writer.
        const stat = Io.Dir.cwd().statFile(l.io, file, .{}) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return null,
            else => {
                why.* = @errorName(err);
                return error.Invalid;
            },
        };
        why.* = "not a regular file";
        if (stat.kind != .file) return error.Invalid;
        var buffer: [head_limit]u8 = undefined;
        const head = Io.Dir.cwd().readFile(l.io, file, &buffer) catch |err| {
            why.* = @errorName(err);
            return error.Invalid;
        };
        why.* = "needs frontmatter with a description";
        return try parse(l.arena, head) orelse error.Invalid;
    }
};

/// The description from YAML frontmatter: plain, quoted, or a block with
/// `>` or `|`. That's all skills use, so this isn't a YAML parser.
fn parse(arena: Allocator, head: []const u8) error{ OutOfMemory, Hidden }!?[]const u8 {
    var lines = std.mem.splitScalar(u8, head, '\n');
    if (!std.mem.eql(u8, std.mem.trimEnd(u8, lines.first(), " \t\r"), "---")) return null;
    var raw: std.ArrayList(u8) = .empty;
    var describing = false;
    var hidden = false;
    var closed = false;
    while (lines.next()) |line| {
        const text = std.mem.trim(u8, line, " \t\r");
        if (std.mem.eql(u8, std.mem.trimEnd(u8, line, " \t\r"), "---")) {
            closed = true;
            break;
        }
        if (text.len == 0 or line[0] == ' ' or line[0] == '\t') {
            if (describing) try raw.print(arena, " {s}", .{text});
            continue;
        }
        const colon = std.mem.findScalar(u8, text, ':') orelse continue;
        const key = text[0..colon];
        const value = std.mem.trim(u8, text[colon + 1 ..], " \t");
        describing = std.mem.eql(u8, key, "description");
        if (describing) {
            const block = value.len > 0 and value.len <= 3 and (value[0] == '>' or value[0] == '|');
            if (!block) try raw.appendSlice(arena, value);
        }
        // The skill's author wants it run only when the user asks.
        if (std.mem.eql(u8, key, "disable-model-invocation") and std.mem.eql(u8, value, "true")) hidden = true;
    }
    if (!closed or !std.unicode.utf8ValidateSlice(raw.items)) return null;
    if (hidden) return error.Hidden;
    var text = std.mem.trim(u8, raw.items, " ");
    if (text.len >= 2 and (text[0] == '"' or text[0] == '\'') and text[text.len - 1] == text[0]) {
        const quoted = text[1 .. text.len - 1];
        text = if (text[0] == '"')
            try std.mem.replaceOwned(u8, arena, quoted, "\\\"", "\"")
        else
            try std.mem.replaceOwned(u8, arena, quoted, "''", "'");
    }
    // One line, so a description can't pose as another part of the prompt.
    var out: std.ArrayList(u8) = .empty;
    for (text) |c| {
        if (c <= ' ' or c == 0x7f) {
            if (out.items.len > 0 and out.items[out.items.len - 1] != ' ') try out.append(arena, ' ');
        } else try out.append(arena, c);
    }
    const line = std.mem.trimEnd(u8, out.items, " ");
    if (line.len == 0) return null;
    if (line.len <= description_limit) return line;
    const end = std.mem.findScalarLast(u8, line[0..description_limit], ' ') orelse cut: {
        var i: usize = description_limit;
        while (line[i] & 0xc0 == 0x80) i -= 1;
        break :cut i;
    };
    return try std.fmt.allocPrint(arena, "{s}…", .{line[0..end]});
}

/// Names are paths in the prompt, so nothing in one needs quoting.
fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64 or name[0] == '.' or name[0] == '-') return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != '.') return false;
    return true;
}

const testing = std.testing;

fn repeat(arena: Allocator, text: []const u8, count: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (0..count) |_| try out.appendSlice(arena, text);
    return out.items;
}

test "skill descriptions parse in every form skills use" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    const cases = [_][2]?[]const u8{
        .{ "---\nname: x\ndescription: Use when: testing.\n---\nbody", "Use when: testing." },
        .{ "---\r\ndescription: \"Say \\\"hi\\\"\"\r\n---\r\n", "Say \"hi\"" },
        .{ "---\ndescription: 'It''s fine'\n---\n", "It's fine" },
        .{ "---\ndescription: >-\n  Two\n  lines.\nversion: 1\n---\n", "Two lines." },
        .{ "---\ndescription: |\n  Keep\n\n  going\nmetadata:\n  description: no\n---\n", "Keep going" },
        .{ "---\nname: x\n---\n", null },
        .{ "---\ndescription: never closed\n", null },
        .{ "# No frontmatter\n", null },
    };
    for (cases) |case| {
        const got = try parse(a, case[0].?);
        if (case[1]) |want| try testing.expectEqualStrings(want, got.?) else try testing.expect(got == null);
    }
    try testing.expectError(error.Hidden, parse(a, "---\ndescription: x\ndisable-model-invocation: true\n---\n"));
    const long = (try parse(a, try std.fmt.allocPrint(a, "---\ndescription: {s}\n---\n", .{try repeat(a, "é", 400)}))).?;
    try testing.expect(long.len <= description_limit + "…".len and std.unicode.utf8ValidateSlice(long));
}

test "nearer skills win, untrusted parents are left out and the catalog stays bounded" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    const base = try std.fs.path.join(a, &.{ try std.process.currentPathAlloc(testing.io, a), ".zig-cache/tmp", &tmp.sub_path });
    const Put = struct {
        fn skill(dir: Io.Dir, arena: Allocator, path: []const u8, description: []const u8) !void {
            try dir.createDirPath(testing.io, path);
            try dir.writeFile(testing.io, .{
                .sub_path = try std.fs.path.join(arena, &.{ path, "SKILL.md" }),
                .data = try std.fmt.allocPrint(arena, "---\ndescription: {s}\n---\nSECRET BODY\n", .{description}),
            });
        }
        fn yes(_: *const anyopaque, _: []const u8) bool {
            return true;
        }
    };
    try tmp.dir.createDirPath(testing.io, "repo/.git");
    try Put.skill(tmp.dir, a, "repo/.agents/skills/deploy", "outer deploy");
    try Put.skill(tmp.dir, a, "repo/.agents/skills/lint", "outer lint");
    try Put.skill(tmp.dir, a, "repo/app/.agents/skills/deploy", "inner deploy");
    try Put.skill(tmp.dir, a, "home/lint", "personal lint");
    try Put.skill(tmp.dir, a, "home/recall", "personal recall");
    try tmp.dir.createDirPath(testing.io, "home/empty");
    try Put.skill(tmp.dir, a, ".agents/skills/above", "above the repository");
    const cwd = try std.fs.path.join(a, &.{ base, "repo/app" });
    const home = try std.fs.path.join(a, &.{ base, "home" });

    const all = try load(a, testing.io, cwd, home, .{ .ctx = &tmp, .allows = Put.yes });
    for ([_][]const u8{ "- deploy: inner deploy\n", "- lint: outer lint\n", "- recall: personal recall\n" }) |want|
        try testing.expect(std.mem.find(u8, all.text, want) != null);
    for ([_][]const u8{ "outer deploy", "personal lint", "above", "SECRET", "empty" }) |no|
        try testing.expect(std.mem.find(u8, all.text, no) == null);
    try testing.expectEqual(0, all.skipped.len);

    const wary = try load(a, testing.io, cwd, home, null);
    try testing.expect(std.mem.find(u8, wary.text, "outer lint") == null);
    try testing.expect(std.mem.find(u8, wary.text, "personal lint") != null);
    try testing.expect(std.mem.endsWith(u8, wary.skipped[0], "(folder not trusted)"));

    try testing.expectEqualStrings("", (try load(a, testing.io, home, null, null)).text);

    for (0..60) |i| try Put.skill(tmp.dir, a, try std.fmt.allocPrint(a, "many/s{d:0>2}", .{i}), try repeat(a, "word ", 80));
    const many = try load(a, testing.io, home, try std.fs.path.join(a, &.{ base, "many" }), null);
    try testing.expect(many.text.len < text_limit + 1024);
    try testing.expect(std.mem.endsWith(u8, many.text, "- s59\n"));
}
