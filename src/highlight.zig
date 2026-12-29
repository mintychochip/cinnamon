//! Small line highlighter for shell commands, code fences and file names.
//! It holds no state between lines, so a streaming preview costs the same
//! as a committed line. Tokens borrow the input and cover all of it.
const std = @import("std");
const canvas = @import("canvas.zig");
const Style = canvas.Style;

pub const path_style: Style = .{ .fg = .{ .indexed = 75 } };
const command_style: Style = .{ .fg = .green };
const keyword_style: Style = .{ .fg = .magenta };
const string_style: Style = .{ .fg = .yellow };
const comment_style: Style = .{ .dim = true };

pub const Lang = enum {
    plain,
    /// Ordinary writing: only unmistakable file names.
    prose,
    shell,
    /// A terminal session: only lines after a `$ ` prompt are commands.
    console,
    /// Code by its line comment: `//`, `#` or `--`.
    slash,
    hash,
    dash,
    /// JSON, YAML, TOML: literals but no keywords.
    data,
    diff,

    pub fn fromName(name: []const u8) Lang {
        const groups = [_]struct { Lang, []const []const u8 }{
            .{ .shell, &.{ "sh", "bash", "zsh", "shell", "fish" } },
            .{ .console, &.{ "console", "shellsession", "terminal" } },
            .{ .slash, &.{ "zig", "c", "h", "cpp", "c++", "cc", "hpp", "cs", "csharp", "js", "jsx", "javascript", "ts", "tsx", "typescript", "go", "rust", "rs", "java", "kotlin", "kt", "swift", "scala", "dart", "php" } },
            .{ .hash, &.{ "python", "py", "ruby", "rb", "perl", "r", "elixir", "nix", "make", "makefile", "dockerfile", "cmake" } },
            .{ .dash, &.{ "sql", "lua", "haskell", "hs" } },
            .{ .data, &.{ "json", "jsonc", "yaml", "yml", "toml", "ini" } },
            .{ .diff, &.{ "diff", "patch" } },
        };
        for (groups) |g| for (g[1]) |n| if (std.ascii.eqlIgnoreCase(name, n)) return g[0];
        return .plain;
    }
};

pub const Token = struct { text: []const u8, style: Style = .{} };

pub const Tokens = struct {
    text: []const u8,
    lang: Lang,
    i: usize = 0,
    /// The next shell word names a command.
    command: bool = true,

    pub fn next(t: *Tokens) ?Token {
        if (t.i >= t.text.len) return null;
        const start = t.i;
        const style = switch (t.lang) {
            .plain => t.all(.{}),
            .prose => t.prose(),
            .shell => t.shell(),
            .console => blk: {
                if (!std.mem.startsWith(u8, t.text, "$ ")) break :blk t.all(.{});
                break :blk t.shell();
            },
            .diff => t.all(switch (t.text[0]) {
                '+' => .{ .fg = .green },
                '-' => .{ .fg = .red },
                '@' => .{ .fg = .cyan },
                else => .{},
            }),
            .slash, .hash, .dash, .data => t.code(),
        };
        return .{ .text = t.text[start..t.i], .style = style };
    }

    fn all(t: *Tokens, style: Style) Style {
        t.i = t.text.len;
        return style;
    }

    fn spaces(t: *Tokens) bool {
        const start = t.i;
        while (t.i < t.text.len and isSpace(t.text[t.i])) t.i += 1;
        return t.i > start;
    }

    /// A string closed on this line. Anything else is an apostrophe.
    fn string(t: *Tokens) bool {
        const quote = t.text[t.i];
        var j = t.i + 1;
        while (j < t.text.len) : (j += 1) {
            if (t.text[j] == '\\') {
                j += 1;
            } else if (t.text[j] == quote) {
                t.i = j + 1;
                return true;
            }
        }
        return false;
    }

    fn prose(t: *Tokens) Style {
        const breaks = " \t\r\n()[]{}<>\"'`,;|*";
        const c = t.text[t.i];
        if (std.mem.findScalar(u8, breaks, c) != null) {
            t.i += 1;
            return .{};
        }
        const start = t.i;
        var end = std.mem.findAnyPos(u8, t.text, start, breaks) orelse t.text.len;
        while (end > start + 1 and std.mem.findScalar(u8, ".:!?", t.text[end - 1]) != null) end -= 1;
        t.i = end;
        return if (isPath(t.text[start..end], .prose)) path_style else .{};
    }

    fn shell(t: *Tokens) Style {
        const s = t.text;
        const start = t.i;
        if (t.spaces()) return .{};
        const c = s[start];
        if (start == 0 and std.mem.startsWith(u8, s, "$ ")) {
            t.i = 1;
            return comment_style;
        }
        switch (c) {
            '#' => if (start == 0 or isSpace(s[start - 1])) return t.all(comment_style),
            '\'', '"' => {
                if (!t.string()) t.i += 1;
                t.command = false;
                return string_style;
            },
            '|', ';', '(', ')', '`', '&' => {
                t.i += 1;
                // `2>&1` redirects rather than starting a command.
                if (c != '&' or start == 0 or s[start - 1] != '>') t.command = true;
                return .{};
            },
            '<', '>' => {
                t.i += 1;
                t.command = false;
                return .{};
            },
            '$' => {
                t.i += 1;
                if (t.i < s.len and s[t.i] == '{') {
                    t.i = if (std.mem.findScalarPos(u8, s, t.i, '}')) |end| end + 1 else s.len;
                } else while (t.i < s.len and isWord(s[t.i])) t.i += 1;
                if (t.i == start + 1) return .{};
                t.command = false;
                return string_style;
            },
            else => {},
        }
        t.i = std.mem.findAnyPos(u8, s, start + 1, " \t\r\n'\"|;&()<>$`") orelse s.len;
        const word = s[start..t.i];
        // Activity rows join a script's statements with a middle dot.
        if (std.mem.eql(u8, word, "·")) {
            t.command = true;
            return comment_style;
        }
        if (c == '-' and word.len > 1) return keyword_style;
        if (t.command) {
            if (oneOf(word, &.{ "if", "then", "else", "elif", "do", "while", "until", "time" })) return keyword_style;
            if (oneOf(word, &.{ "!", "{", "}" })) return .{};
            if (std.mem.findScalar(u8, word, '=')) |at| if (at > 0) {
                for (word[0..at]) |ch| {
                    if (!isWord(ch)) break;
                } else return .{};
            };
            t.command = false;
            if (oneOf(word, &.{ "for", "case", "fi", "done", "esac", "function" })) return keyword_style;
            if (isWord(c) and c < 0x80 or c == '.' or c == '/' or c == '~') return command_style;
            return .{};
        }
        return if (isPath(word, .shell)) path_style else .{};
    }

    fn code(t: *Tokens) Style {
        const s = t.text;
        const start = t.i;
        if (t.spaces()) return .{};
        const c = s[start];
        const rest = s[start..];
        const comment = switch (t.lang) {
            .slash => std.mem.startsWith(u8, rest, "//"),
            .dash => std.mem.startsWith(u8, rest, "--"),
            else => c == '#' and (start == 0 or isSpace(s[start - 1])),
        };
        if (comment) return t.all(comment_style);
        if (t.lang == .slash and std.mem.startsWith(u8, rest, "/*")) {
            t.i = if (std.mem.findPos(u8, s, start + 2, "*/")) |end| end + 2 else s.len;
            return comment_style;
        }
        if (c == '"' or c == '\'' or c == '`') {
            // Rust lifetimes open no string.
            const lifetime = c == '\'' and start > 0 and (s[start - 1] == '<' or s[start - 1] == '&');
            if (!lifetime and t.string()) return string_style;
        }
        t.i += 1;
        if (!isWord(c)) return .{};
        while (t.i < s.len and isWord(s[t.i])) t.i += 1;
        if (c >= '0' and c <= '9') return string_style;
        const word = s[start..t.i];
        if (oneOf(word, &.{ "true", "false", "null", "nil", "None", "True", "False", "undefined" })) return keyword_style;
        if (t.lang == .data) return .{};
        if (keywords.has(word)) return keyword_style;
        if (t.lang == .dash) {
            var buf: [16]u8 = undefined;
            if (word.len <= buf.len and sql.has(std.ascii.lowerString(&buf, word))) return keyword_style;
        }
        return if (t.i < s.len and s[t.i] == '(') command_style else .{};
    }
};

/// Whether inline code reads as a command line rather than an expression.
pub fn isCommand(s: []const u8) bool {
    if (std.mem.startsWith(u8, s, "$ ")) return true;
    const end = std.mem.findScalar(u8, s, ' ') orelse return false;
    const word = s[0..end];
    return std.mem.startsWith(u8, word, "./") or std.mem.startsWith(u8, word, "m.") or programs.has(word);
}

/// How much the surroundings vouch for a word being a file name.
pub const Context = enum { prose, code, shell };

pub fn isPath(raw: []const u8, context: Context) bool {
    var s = raw;
    // file.zig:12:5 names a file too.
    for (0..2) |_| {
        const colon = std.mem.findScalarLast(u8, s, ':') orelse break;
        if (colon + 1 == s.len) break;
        for (s[colon + 1 ..]) |c| {
            if ((c < '0' or c > '9') and c != '-') return false;
        }
        s = s[0..colon];
    }
    if (s.len < 2) return false;
    for (s) |c| if (c <= ' ' or std.mem.findScalar(u8, "()<>\"'`|;=,:", c) != null) return false;
    const slash = std.mem.findScalarLast(u8, s, '/');
    const base = if (slash) |at| s[at + 1 ..] else s;
    if (oneOf(base, &.{ "Makefile", "Dockerfile", "LICENSE", ".gitignore", ".env" })) return true;
    if (std.mem.findScalarLast(u8, base, '.')) |dot| if (dot > 0 and extensions.has(base[dot + 1 ..])) {
        // Node.js and friends are products, not files.
        const product = context == .prose and slash == null and base[0] >= 'A' and base[0] <= 'Z' and
            std.mem.eql(u8, base[dot + 1 ..], "js");
        return !product;
    };
    const first = slash orelse return false;
    if (context == .prose) return false;
    for ([_][]const u8{ "./", "../", "~/" }) |p| if (std.mem.startsWith(u8, s, p)) return true;
    if (context == .shell) return std.mem.find(u8, s, "://") == null;
    // `/help` is a slash command, and `a/b` could be anything.
    return first > 0 and (first + 1 == s.len or std.mem.findScalar(u8, s, '/').? != first);
}

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r' or c == '\n';
}

fn isWord(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c >= 0x80;
}

fn oneOf(word: []const u8, list: []const []const u8) bool {
    for (list) |item| if (std.mem.eql(u8, word, item)) return true;
    return false;
}

fn set(comptime words: []const u8) std.StaticStringMap(void) {
    @setEvalBranchQuota(100_000);
    comptime var list: []const struct { []const u8 } = &.{};
    comptime var it = std.mem.tokenizeScalar(u8, words, ' ');
    inline while (comptime it.next()) |word| list = list ++ .{.{word}};
    return .initComptime(list);
}

const extensions = set("zig zon c h cc cpp hpp cs js jsx mjs cjs ts tsx go rs java kt swift scala dart php py ipynb rb pl lua hs ex exs nix sql sh bash zsh fish " ++
    "json jsonl yaml yml toml ini cfg conf env lock xml html css scss svg png jpg jpeg gif pdf md mdx txt log csv tsv diff patch mmd proto tf cmake gradle");
const programs = set("git gh zig cargo rustc go python python3 pip uv node npm npx pnpm yarn bun deno make cmake docker kubectl brew apt " ++
    "ls cd cat cp mv rm mkdir touch chmod chown ln grep rg sed awk find xargs head tail sort wc diff tar curl wget ssh scp rsync " ++
    "sudo export source echo printf kill bash sh zsh systemctl journalctl pytest ruff jq tmux mcode");
const keywords = set("const var let fn func function def class struct enum union interface trait impl type pub public private protected static " ++
    "return if else elif switch match case default for while loop do break continue in is not and or orelse catch try except finally throw raise " ++
    "defer errdefer import from export use package mod async await yield new delete comptime inline extern test with as lambda pass end local then " ++
    "unreachable void int bool char float double long unsigned self this mut where go select chan map range");
const sql = set("select from where insert into update delete create table alter drop join left right inner outer on group by order having limit " ++
    "values set and or not null as distinct union index primary key");

fn styleOf(lang: Lang, text: []const u8, wanted: []const u8) !Style {
    var tokens: Tokens = .{ .text = text, .lang = lang };
    var covered: usize = 0;
    var found: ?Style = null;
    while (tokens.next()) |token| {
        try std.testing.expect(token.text.len > 0);
        covered += token.text.len;
        if (found == null and std.mem.eql(u8, token.text, wanted)) found = token.style;
    }
    try std.testing.expectEqual(text.len, covered);
    return found orelse error.TokenNotFound;
}

test "shell lines tell commands, flags, strings and files apart" {
    const line = "FOO=1 git diff --stat src/a.zig 2>&1 | grep -n 'x y' · zig build # done";
    const expect = std.testing.expectEqual;
    try expect(command_style, try styleOf(.shell, line, "git"));
    try expect(Style{}, try styleOf(.shell, line, "diff"));
    try expect(keyword_style, try styleOf(.shell, line, "--stat"));
    try expect(path_style, try styleOf(.shell, line, "src/a.zig"));
    try expect(command_style, try styleOf(.shell, line, "grep"));
    try expect(string_style, try styleOf(.shell, line, "'x y'"));
    try expect(command_style, try styleOf(.shell, line, "zig"));
    try expect(comment_style, try styleOf(.shell, line, "# done"));
    try expect(Style{}, try styleOf(.shell, line, "1"));
    try expect(Style{}, try styleOf(.console, "git output", "git output"));
}

test "code and hostile input stay fully covered" {
    const expect = std.testing.expectEqual;
    try expect(keyword_style, try styleOf(.slash, "const x = \"a // b\"; // c", "const"));
    try expect(string_style, try styleOf(.slash, "const x = \"a // b\"; // c", "\"a // b\""));
    try expect(comment_style, try styleOf(.slash, "const x = \"a // b\"; // c", "// c"));
    try expect(keyword_style, try styleOf(.dash, "SELECT 1", "SELECT"));
    for (std.enums.values(Lang)) |lang| {
        for ([_][]const u8{ "\"open \\", "${", "\xff\x00\x1b[31m'", "/*", "$", "· …" }) |text| {
            var tokens: Tokens = .{ .text = text, .lang = lang };
            var covered: usize = 0;
            while (tokens.next()) |token| covered += token.text.len;
            try expect(text.len, covered);
        }
    }
}

test "file names need evidence that fits their surroundings" {
    const expect = std.testing.expect;
    for ([_][]const u8{ "src/a.zig", "README.md", "a.zig:12:5", "Makefile" }) |s| try expect(isPath(s, .prose));
    for ([_][]const u8{ "and/or", "Node.js", "e.g", "v1.2", "/help", "std.mem", "https://x.test/a.md" }) |s| try expect(!isPath(s, .prose));
    try expect(isPath("src/tui/", .code));
    try expect(!isPath("/help", .code));
    try expect(isPath("/tmp", .shell));
    try expect(isCommand("zig build test"));
    try expect(!isCommand("const x"));
}
