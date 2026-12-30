//! Syntax-based Zig navigation. Identifier matches are candidates, not resolved bindings.
const std = @import("std");
const Ast = std.zig.Ast;
const Allocator = std.mem.Allocator;
const Result = @import("tools.zig").Result;
const max_files = 32;
const max_bytes = 1024 * 1024;
const max_tokens = 150_000;
const max_depth = 64;

const Kind = enum { declaration, member, call, reference, @"test", diagnostic };
const Report = struct {
    arena: Allocator,
    sections: [6]std.ArrayList(u8) = @splat(.empty),
    omitted: [6]usize = @splat(0),

    fn add(r: *Report, kind: Kind, comptime fmt: []const u8, args: anytype) !void {
        const i = @backingInt(kind);
        const out = &r.sections[i];
        if (out.items.len >= 4096) {
            r.omitted[i] += 1;
            return;
        }
        try out.print(r.arena, fmt, args);
    }

    fn finish(r: *Report) !Result {
        var text: std.ArrayList(u8) = .empty;
        for (r.sections, 0..) |section, i| {
            if (section.items.len == 0) continue;
            try text.print(r.arena, "[{t}]\n{s}", .{ @as(Kind, @fromBackingInt(@intCast(i))), section.items });
            if (r.omitted[i] != 0) try text.print(r.arena, "... {d} more omitted\n", .{r.omitted[i]});
        }
        if (text.items.len == 0) return .{ .ok = false, .text = "No matching Zig identifier found." };
        return .{ .ok = r.sections[@backingInt(Kind.diagnostic)].items.len == 0, .text = text.items };
    }
};

pub fn run(arena: Allocator, io: std.Io, args: []const []const u8) !Result {
    const usage: Result = .{ .ok = false, .text = "usage: m.inspect SYMBOL PATH.zig... (1-32 files, up to 1 MiB each)" };
    if (args.len < 2 or args.len > max_files + 1 or args[0].len == 0 or args[0].len > 256) return usage;
    var report: Report = .{ .arena = arena };
    for (args[1..]) |path| {
        if (!std.mem.endsWith(u8, path, ".zig") or path.len > 512) return usage;
        // Do not retain source, tokens or ASTs across files in the request arena.
        var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer scratch.deinit();
        const a = scratch.allocator();
        const src = std.Io.Dir.cwd().readFileAllocOptions(io, path, a, .limited(max_bytes), .of(u8), 0) catch |err| {
            try report.add(.diagnostic, "{s}: {t}\n", .{ path, err });
            continue;
        };
        if (!withinLimits(src)) {
            try report.add(.diagnostic, "{s}: token or nesting limit exceeded\n", .{path});
            continue;
        }
        const tree = try Ast.parse(a, src, .{ .recover = false });
        if (tree.errors.len != 0) {
            const err = tree.errors[0];
            try report.add(.diagnostic, "{s}:{d}: parse error: {t}\n", .{ path, tree.tokenLocation(0, err.token).line + 1, err.tag });
            continue;
        }
        try inspect(a, &report, tree, args[0], path);
    }
    return report.finish();
}

// Bound recursive parser inputs before constructing the AST.
fn withinLimits(src: [:0]const u8) bool {
    var tokens = std.zig.Tokenizer.init(src);
    var depth: usize = 0;
    var run_len: usize = 0;
    for (0..max_tokens) |_| {
        run_len += 1;
        switch (tokens.next().tag) {
            .eof => return true,
            .l_brace, .l_bracket, .l_paren => depth += 1,
            .r_brace, .r_bracket, .r_paren => depth -|= 1,
            .semicolon, .comma, .doc_comment, .container_doc_comment, .multiline_string_literal_line => run_len = 0,
            else => {},
        }
        if (depth > max_depth or run_len > 512) return false;
    }
    return false;
}

const Mark = struct {
    role: ?Kind = null,
    scope_end: Ast.TokenIndex = 0,
};

fn nameToken(tree: Ast, node: Ast.Node.Index) ?Ast.TokenIndex {
    if (tree.fullVarDecl(node)) |v| return v.ast.mut_token + 1;
    if (tree.fullContainerField(node)) |f| {
        // A tuple field such as Editor.Fill is a type use, not a declaration.
        if (f.ast.tuple_like and tree.nodeTag(f.ast.type_expr.unwrap().?) != .identifier) return null;
        return f.ast.main_token;
    }
    var buf: [1]Ast.Node.Index = undefined;
    if (tree.fullFnProto(&buf, node)) |f| return f.name_token;
    return null;
}

fn inspect(a: Allocator, report: *Report, tree: Ast, symbol: []const u8, path: []const u8) !void {
    const marks = try a.alloc(Mark, tree.tokens.len);
    @memset(marks, .{});
    for (1..tree.nodes.len) |i| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
        switch (tree.nodeTag(node)) {
            .fn_decl, .test_decl => marks[tree.nodeMainToken(node)].scope_end = tree.lastToken(node),
            else => {},
        }
        const name = nameToken(tree, node) orelse continue;
        if (tree.tokenTag(name) != .identifier or !std.mem.eql(u8, tree.tokenSlice(name), symbol)) continue;
        marks[name].role = .declaration;
        const v = tree.fullVarDecl(node) orelse continue;
        const init = v.ast.init_node.unwrap() orelse continue;
        var buf: [2]Ast.Node.Index = undefined;
        const container = tree.fullContainerDecl(&buf, init) orelse continue;
        for (container.ast.members) |member| {
            const id = nameToken(tree, member) orelse continue;
            marks[id].role = .member;
        }
    }

    var scopes: [max_depth]Ast.TokenIndex = undefined;
    var depth: usize = 0;
    var cursor: usize = 0;
    var start: usize = 0;
    var line: usize = 1;
    var last_line: [6]usize = @splat(0);
    for (marks, 0..) |mark, i| {
        const tok: Ast.TokenIndex = @intCast(i);
        while (depth > 0 and tok > marks[scopes[depth - 1]].scope_end) depth -= 1;
        if (mark.scope_end != 0 and depth < scopes.len) {
            scopes[depth] = tok;
            depth += 1;
        }
        const is_decl = mark.role != null;
        if (!is_decl and (tree.tokenTag(tok) != .identifier or !std.mem.eql(u8, tree.tokenSlice(tok), symbol))) continue;
        const pos = tree.tokenStart(tok);
        while (cursor < pos) : (cursor += 1) {
            if (tree.source[cursor] == '\n') {
                start = cursor + 1;
                line += 1;
            }
        }
        const scope = if (depth > 0) scopes[depth - 1] else null;
        const in_test = scope != null and tree.tokenTag(scope.?) == .keyword_test;
        const kind: Kind = mark.role orelse if (in_test) .@"test" else if (tree.tokenTag(tok + 1) == .l_paren) .call else .reference;
        const previous = &last_line[@backingInt(kind)];
        if (!is_decl and previous.* == line) continue;
        previous.* = line;
        const label = if (is_decl or scope == null) "" else if (in_test and tree.tokenTag(scope.? + 1) == .l_brace) "anonymous" else tree.tokenSlice(scope.? + 1);
        var lo = @max(start, pos -| 72);
        while (lo < pos and tree.source[lo] & 0xc0 == 0x80) lo += 1;
        const window = prefix(tree.source[lo..], 192);
        const snippet = std.mem.trim(u8, std.mem.sliceTo(window, '\n'), " \t\r");
        try report.add(kind, "{s}:{d}:{d}: {s}{s}{s}\n", .{ path, line, pos - start + 1, prefix(label, 64), if (label.len > 0) ": " else "", snippet });
    }
}

fn prefix(s: []const u8, limit: usize) []const u8 {
    if (s.len <= limit) return s;
    var end = limit;
    while (end > 0 and s[end] & 0xc0 == 0x80) end -= 1;
    return s[0..end];
}

const testing = std.testing;
test "inspect Zig declarations, direct members, callers and tests across files" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const def = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/def.zig", .{tmp.sub_path});
    const use = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/use.zig", .{tmp.sub_path});
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "def.zig", .data =
        \\pub const Box = struct {
        \\    width: usize,
        \\    pub fn open(b: Box) void { _ = b; }
        \\};
    });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "use.zig", .data =
        \\// open Box
        \\const s = "open Box";
        \\fn caller() void {
        \\    Box.open(undefined);
        \\    const f = Box.open;
        \\}
        \\test "works" { Box.open(undefined); }
        \\const Pair = struct { Box.Value, u8 };
    });
    const box = try run(a, testing.io, &.{ "Box", def, use });
    try testing.expect(box.ok);
    const references = std.mem.find(u8, box.text, "[reference]").?;
    try testing.expect(std.mem.find(u8, box.text[references..], "Box.Value") != null);
    for ([_][]const u8{ "[declaration]", "def.zig:1:11", "[member]", "width: usize", "pub fn open" }) |expected| try testing.expect(std.mem.indexOf(u8, box.text, expected) != null);
    const result = try run(a, testing.io, &.{ "open", def, use });
    try testing.expect(result.ok);
    for ([_][]const u8{ "def.zig:3:12", "[call]", "use.zig:4:9: caller:", "[reference]", "use.zig:5:", "[test]", "use.zig:7:20: \"works\":" }) |expected| try testing.expect(std.mem.indexOf(u8, result.text, expected) != null);
    try testing.expect(std.mem.indexOf(u8, result.text, "open Box") == null);
}

test "inspect rejects invalid paths and reports syntax errors and truncation" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expect(!(try run(a, testing.io, &.{ "F", "a.txt" })).ok);
    const path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/test.zig", .{tmp.sub_path});
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = "const F = ;" });
    const bad = try run(a, testing.io, &.{ "F", path });
    try testing.expect(!bad.ok and std.mem.indexOf(u8, bad.text, "parse error") != null);
    var large: std.ArrayList(u8) = .empty;
    try large.appendSlice(a, "fn foo() void {\n");
    for (0..500) |_| try large.appendSlice(a, "F();\n");
    try large.append(a, '}');
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "test.zig", .data = large.items });
    const many = try run(a, testing.io, &.{ "F", path });
    try testing.expect(many.ok and many.text.len < 5000 and std.mem.indexOf(u8, many.text, "omitted") != null);
    const deep: [1000:0]u8 = @splat('(');
    try testing.expect(!withinLimits(&deep));
}
