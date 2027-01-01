//! Small line highlighter for shell commands, code fences and file names.
//! The only state between lines is what one leaves open, which the caller
//! carries, so a streaming preview costs the same as a committed line.
//! Tokens borrow the input and cover all of it.
const std = @import("std");
const canvas = @import("canvas.zig");
const colors = @import("colors.zig");
const languages = @import("languages.zig");
const Language = languages.Language;
const Style = canvas.Style;

pub const path_style: Style = .{ .fg = colors.path };
pub const command_style: Style = .{ .fg = .green };
pub const keyword_style: Style = .{ .fg = .magenta };
pub const string_style: Style = .{ .fg = .yellow };
pub const comment_style: Style = .{ .dim = true };
pub const type_style: Style = .{ .fg = .cyan };
/// The user's own words, a step back from the reply. No background is known
/// here, so this grey has to read on dark and light terminals alike.
pub const prompt_style: Style = .{ .fg = colors.prompt };
/// What an activity row did: looked, changed something, or ran it.
pub const look_style: Style = .{ .fg = .cyan, .bold = true };
pub const change_style: Style = .{ .fg = colors.running, .bold = true };
pub const run_style: Style = .{ .fg = .green, .bold = true };
/// How bad a line of program output says it is.
pub const error_style: Style = .{ .fg = .red, .bold = true };
pub const warning_style: Style = .{ .fg = .yellow, .bold = true };
pub const note_style: Style = .{ .fg = .cyan };
pub const pass_style: Style = .{ .fg = .green };

/// A fence's info string without the decorations around its name.
pub fn fenceName(info: []const u8) []const u8 {
    const bare = std.mem.trimStart(u8, info, "{.");
    return bare[0 .. std.mem.findAny(u8, bare, ",{}:=") orelse bare.len];
}

pub const Lang = union(enum) {
    plain,
    /// Ordinary writing: only unmistakable file names.
    prose,
    /// File-tool details: paths and line ranges without command highlighting.
    path,
    shell,
    /// An activity row: shell, plus the verbs a summary puts in its place.
    action,
    /// Compiler errors, stack traces and test output.
    trace,
    /// A terminal session: only lines after a `$ ` prompt are commands.
    console,
    diff,
    /// HTML and XML, with scripts and styles in their own language.
    markup,
    code: *const Language,

    /// The language of a fence, whose name may carry decorations such as
    /// `rust,ignore`, `js{1,3}`, `{.python}`, `go:main.go` or `main.odin`.
    pub fn fromName(info: []const u8) Lang {
        const name = fenceName(info);
        if (named(name)) |lang| return lang;
        const dot = std.mem.findScalarLast(u8, name, '.') orelse return .plain;
        return named(name[dot + 1 ..]) orelse .plain;
    }

    fn named(name: []const u8) ?Lang {
        const groups = [_]struct { Lang, []const []const u8 }{
            .{ .shell, &.{ "sh", "bash", "zsh", "shell", "fish", "ksh", "nu", "nushell" } },
            .{ .console, &.{ "console", "shellsession", "shell-session", "sh-session", "terminal" } },
            .{ .diff, &.{ "diff", "patch" } },
            .{ .trace, &.{ "log", "trace", "traceback", "stacktrace", "pytb" } },
            .{ .markup, &.{ "html", "htm", "xhtml", "xml", "svg", "vue", "svelte", "astro", "xaml", "plist", "rss", "xsl" } },
        };
        for (groups) |g| for (g[1]) |n| if (std.ascii.eqlIgnoreCase(name, n)) return g[0];
        return if (languages.find(name)) |language| .{ .code = language } else null;
    }
};

/// What a line leaves open for the next one in its fence.
pub const State = struct {
    open: union(enum) { none, comment, string: usize } = .none,
    /// Inside a markup tag, and the element whose content is code.
    tag: bool = false,
    embed: ?*const Language = null,
};

pub const Token = struct {
    text: []const u8,
    style: Style = .{},
    /// The whole path this is a part of, so a link on the name alone
    /// still knows its folder.
    path: []const u8 = "",
};

pub const Tokens = struct {
    text: []const u8,
    lang: Lang,
    i: usize = 0,
    /// The next shell word names a command.
    command: bool = true,
    /// Carry it into the next line of a fence.
    state: State = .{},
    /// The last path found, whose folder, name and line numbers are
    /// tokens of their own.
    found: struct { from: usize = 0, to: usize = 0, suffix: usize = 0 } = .{},

    pub fn next(t: *Tokens) ?Token {
        if (t.i >= t.text.len) return null;
        const start = t.i;
        if (t.found.to > start) {
            t.i = t.found.to;
            return .{ .text = t.text[start..t.i], .style = path_style, .path = t.text[t.found.from..t.i] };
        }
        if (t.found.suffix > start) {
            t.i = t.found.suffix;
            return .{ .text = t.text[start..t.i], .style = comment_style };
        }
        const style = switch (t.lang) {
            .plain => t.all(.{}),
            .prose => t.prose(.prose),
            .path => t.prose(.shell),
            .shell, .action => t.shell(),
            .trace => t.trace(),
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
            .markup => t.markup(),
            .code => |language| t.code(language),
        };
        const whole = if (t.found.to > start) t.text[t.found.from..t.found.to] else "";
        return .{ .text = t.text[start..t.i], .style = style, .path = whole };
    }

    /// Colours the word from `start` if it names a file. Only the name gets
    /// the colour: its folder, and a colon or line numbers after it, are dim.
    fn file(t: *Tokens, start: usize, context: Context) ?Style {
        return t.fileIn(start, start, t.i, context);
    }

    /// The same for a path between quotes, which are as quiet as the folder.
    fn fileIn(t: *Tokens, start: usize, from: usize, end: usize, context: Context) ?Style {
        const n = pathLength(t.text[from..end], context) orelse return null;
        t.found = .{ .from = from, .to = from + n, .suffix = t.i };
        const name = from + nameStart(t.text[from..][0..n]);
        t.i = if (name > start) name else from + n;
        return if (name > start) comment_style else path_style;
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

    fn prose(t: *Tokens, context: Context) Style {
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
        return t.file(start, context) orelse .{};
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
        // A summary lists files with commas between them.
        if (t.lang == .action and t.i > start + 1 and s[t.i - 1] == ',') t.i -= 1;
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
            if (t.lang == .action) {
                if (oneOf(word, &.{ "read", "list", "search", "find", "count", "show", "web_search" })) return look_style;
                if (oneOf(word, &.{ "edit", "write", "append", "patch", "sed", "rm", "mv", "cp", "mkdir", "touch", "chmod", "ln" })) return change_style;
            }
            if (isWord(c) and c < 0x80 or c == '.' or c == '/' or c == '~') return if (t.lang == .action) run_style else command_style;
            return .{};
        }
        return t.file(start, .shell) orelse .{};
    }

    /// Colours what a person looks for in a failure: where it happened
    /// and how bad it is. Everything else keeps the terminal's colour.
    fn trace(t: *Tokens) Style {
        const breaks = " \t\r\n()[]{}<>\"'`,;|=\x1b";
        const s = t.text;
        const start = t.i;
        const c = s[start];
        if (start == 0) {
            if (std.mem.startsWith(u8, s, "[timed out ")) return t.all(warning_style);
            for ([_][]const u8{ "[exited ", "[terminated ", "[interrupted ", "[m.parallel ", "[job " }) |marker| {
                if (std.mem.startsWith(u8, s, marker)) return t.all(comment_style);
            }
        }
        // An escape sequence stays whole, so drawing can drop all of it.
        if (c == 0x1b) {
            if (start + 1 >= s.len or s[start + 1] != '[') return t.all(.{});
            t.i = start + 2;
            while (t.i < s.len and (s[t.i] < 0x40 or s[t.i] > 0x7e)) t.i += 1;
            t.i = @min(t.i + 1, s.len);
            return .{};
        }
        if (t.spaces()) return .{};
        const before = std.mem.trimEnd(u8, s[0..start], " \t");
        // The apostrophe in `can't` opens nothing.
        const quote = c == '"' or c == '`' or (c == '\'' and (start == 0 or !isWord(s[start - 1])));
        if (quote and std.mem.findScalar(u8, s[start..], 0x1b) == null and t.string())
            return t.fileIn(start, start + 1, t.i - 1, .code) orelse string_style;
        t.i = start + 1;
        if (std.mem.findScalar(u8, breaks, c) != null) return .{};
        t.i = std.mem.findAnyPos(u8, s, start, breaks) orelse s.len;
        while (t.i > start + 1 and std.mem.findScalar(u8, ".:!?", s[t.i - 1]) != null) t.i -= 1;
        const word = s[start..t.i];
        // The underline beneath a compiler's source line.
        if (std.mem.findScalar(u8, word, '^') != null and std.mem.trim(u8, word, "^~").len == 0) return error_style;
        if (t.file(start, .code)) |style| return style;
        const labels = t.i < s.len and s[t.i] == ':';
        // `0 failed` is good news.
        const none = std.mem.eql(u8, before, "0") or std.ascii.eqlIgnoreCase(before, "no") or
            std.mem.endsWith(u8, before, " 0") or std.ascii.endsWithIgnoreCase(before, " no");
        const words = struct {
            const bad = "error errors fatal panic panicked fail fails failed failure failures exception traceback \u{2717} \u{2718} \u{d7}";
            const wary = "warning warnings warn";
            const good = "ok pass passed success \u{2713} \u{2714}";
        };
        if (listed(words.bad, word, true)) return if (none) .{} else error_style;
        if (listed(words.wary, word, true)) return if (none) .{} else warning_style;
        if (listed(words.good, word, true))
            return if (none) .{} else if (std.ascii.eqlIgnoreCase(before, "not")) error_style else pass_style;
        if (labels and listed("note hint help info", word, true)) return note_style;
        // `TypeError`, `java.lang.NullPointerException`
        const name = word[if (std.mem.findScalarLast(u8, word, '.')) |dot| dot + 1 else 0..];
        if (name.len > 0 and std.ascii.isUpper(name[0])) for ([_][]const u8{ "Error", "Exception" }) |end| {
            if (std.mem.endsWith(u8, name, end)) return error_style;
        };
        return .{};
    }

    /// Up to the closer, or the whole line with the state left open.
    fn until(t: *Tokens, pair: languages.Pair, from: usize, state: @FieldType(State, "open")) void {
        var at = from;
        while (at < t.text.len) : (at += 1) {
            if (std.mem.startsWith(u8, t.text[at..], pair.close)) {
                t.i = at + pair.close.len;
                t.state.open = .none;
                return;
            }
            if (state == .string and !pair.raw and t.text[at] == '\\') at += 1;
        }
        t.i = t.text.len;
        t.state.open = state;
    }

    fn comment(t: *Tokens, pair: languages.Pair, from: usize) Style {
        t.until(pair, from, .comment);
        return comment_style;
    }

    /// `'x'` or `'\n'`, and not a lifetime, a prime or a digit separator.
    fn character(t: *Tokens) bool {
        const at = t.i + 1;
        if (at >= t.text.len or t.text[at] == '\'') return false;
        if (t.text[at] == '\\') return t.string();
        const end = at + (std.unicode.utf8ByteSequenceLength(t.text[at]) catch 1);
        if (end >= t.text.len or t.text[end] != '\'') return false;
        t.i = end + 1;
        return true;
    }

    /// Only spaces come before this token.
    fn leads(t: *const Tokens, start: usize) bool {
        return std.mem.trim(u8, t.text[0..start], " \t").len == 0;
    }

    fn startsComment(t: *const Tokens, language: *const Language, marker: []const u8, start: usize) bool {
        const s = t.text;
        const rest = s[start..];
        if (marker.len > rest.len or !std.ascii.eqlIgnoreCase(rest[0..marker.len], marker)) return false;
        const before = if (start > 0) s[start - 1] else ' ';
        return switch (marker[0]) {
            '#' => isSpace(before) and !(language.quirk == .php and std.mem.startsWith(u8, rest, "#[")),
            '%' => before != '\\',
            // `url(https://…)` holds no comment.
            '/' => language.quirk != .css or before != ':',
            '"', ':', 'r' => t.leads(start),
            else => true,
        };
    }

    fn code(t: *Tokens, language: *const Language) Style {
        const s = t.text;
        const start = t.i;
        switch (t.state.open) {
            .none => {},
            .comment => return t.comment(language.block.?, start),
            .string => |at| {
                t.until(language.long[at], start, .{ .string = at });
                return string_style;
            },
        }
        if (t.spaces()) return .{};
        const c = s[start];
        const rest = s[start..];
        const before = if (start > 0) s[start - 1] else ' ';
        if (language.block) |pair| if (std.mem.startsWith(u8, rest, pair.open)) return t.comment(pair, start + pair.open.len);
        for (language.line) |marker| if (t.startsComment(language, marker, start)) return t.all(comment_style);
        for (language.long, 0..) |pair, at| if (std.mem.startsWith(u8, rest, pair.open)) {
            t.until(pair, start + pair.open.len, .{ .string = at });
            return string_style;
        };
        if (language.quirk == .zig and std.mem.startsWith(u8, rest, "\\\\")) return t.all(string_style);
        if (std.mem.findScalar(u8, language.quotes, c) != null) {
            // MATLAB's `A'` transposes.
            const transpose = language.quirk == .matlab and c == '\'' and (isWord(before) or before == ')' or before == ']' or before == '\'');
            if (!transpose and t.string()) return string_style;
        } else if (c == '\'' and t.character()) return string_style;
        t.i += 1;
        const css = language.quirk == .css;
        if (std.mem.findScalar(u8, language.sigils, c) != null and (css or !isWord(before)) and t.i < s.len and isWord(s[t.i]) and
            !(c == '.' and std.ascii.isDigit(s[t.i])))
        {
            t.takeWord(language);
            if (c == '$') return string_style;
            if (language.quirk == .zig) return command_style;
            return if (c == '#' and !css) keyword_style else type_style;
        }
        if (!isWord(c)) return .{};
        t.takeWord(language);
        if (c >= '0' and c <= '9') return string_style;
        const name = s[start..t.i];
        const after = if (t.i < s.len) s[t.i] else ' ';
        // `x.type` is a field, while `0..end` is a range.
        const field = before == '.' and !(start > 1 and s[start - 2] == '.');
        if (!field) {
            if (oneOf(name, &.{ "true", "false", "null", "nil", "None", "True", "False", "undefined" })) return keyword_style;
            if (listed(language.words, name, language.nocase)) return keyword_style;
            if (listed(language.types, name, language.nocase)) return type_style;
        }
        switch (language.quirk) {
            .zig => if (isSizedInt(name)) return type_style,
            .rust => if (after == '!' and !std.mem.startsWith(u8, s[t.i..], "!=")) return command_style,
            .lisp => if (before == '(') return command_style,
            // `color: red`, but not the selector `a:hover`.
            .css => if (after == ':' and t.i + 1 < s.len and isSpace(s[t.i + 1])) return path_style,
            .assembly => if (t.leads(start)) return if (after == ':') type_style else command_style,
            else => {},
        }
        if (language.capitals and isType(name)) return type_style;
        return if (after == '(') command_style else .{};
    }

    fn takeWord(t: *Tokens, language: *const Language) void {
        while (t.i < t.text.len and (isWord(t.text[t.i]) or language.dashes and t.text[t.i] == '-')) t.i += 1;
    }

    fn markup(t: *Tokens) Style {
        const s = t.text;
        const start = t.i;
        const rest = s[start..];
        if (!t.state.tag) if (t.state.embed) |language| {
            if (t.state.open != .none or !std.mem.startsWith(u8, rest, "</")) return t.code(language);
            t.state.embed = null;
        };
        const pair: languages.Pair = .{ .open = "<!--", .close = "-->" };
        if (t.state.open == .comment) return t.comment(pair, start);
        if (t.spaces()) return .{};
        const c = s[start];
        if (t.state.tag) {
            if ((c == '"' or c == '\'') and t.string()) return string_style;
            t.i += 1;
            if (c == '>') {
                t.state.tag = false;
                if (s[start - @min(start, 1)] == '/') t.state.embed = null;
                return keyword_style;
            }
            if (c == '/') return keyword_style;
            if (!isWord(c) and c != ':' and c != '@') return .{};
            while (t.i < s.len and (isWord(s[t.i]) or std.mem.findScalar(u8, "-:.@", s[t.i]) != null)) t.i += 1;
            return type_style;
        }
        if (std.mem.startsWith(u8, rest, pair.open)) return t.comment(pair, start + pair.open.len);
        t.i += 1;
        if (c == '<' and t.i < s.len and (std.ascii.isAlphabetic(s[t.i]) or std.mem.findScalar(u8, "/!?>", s[t.i]) != null)) {
            const closing = s[t.i] == '/';
            if (s[t.i] != '>' and !isWord(s[t.i])) t.i += 1;
            const name = t.i;
            while (t.i < s.len and (isWord(s[t.i]) or std.mem.findScalar(u8, "-:.", s[t.i]) != null)) t.i += 1;
            t.state.tag = true;
            if (!closing) {
                if (std.ascii.eqlIgnoreCase(s[name..t.i], "script")) t.state.embed = languages.find("ts");
                if (std.ascii.eqlIgnoreCase(s[name..t.i], "style")) t.state.embed = languages.find("scss");
            }
            return keyword_style;
        }
        if (c == '&') if (std.mem.findScalarPos(u8, s, t.i, ';')) |end| {
            for (s[t.i..end]) |ch| {
                if (!isWord(ch) and ch != '#') break;
            } else if (end > t.i) {
                t.i = end + 1;
                return string_style;
            }
        };
        t.i = std.mem.findAnyPos(u8, s, t.i, "<&") orelse s.len;
        return .{};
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

/// file.zig:12:5 names a file too, and so does file.zig:12–20. Any
/// other colon is a scheme or a label, and neither names a local path.
fn withoutLine(raw: []const u8) ?[]const u8 {
    var s = raw;
    for (0..2) |_| {
        const colon = std.mem.findScalarLast(u8, s, ':') orelse break;
        if (colon == 1 and std.ascii.isAlphabetic(s[0])) break;
        if (colon + 1 == s.len) return null;
        for (s[colon + 1 ..]) |c| {
            if ((c < '0' or c > '9') and c != '-' and std.mem.findScalar(u8, "–", c) == null) return null;
        }
        s = s[0..colon];
    }
    return s;
}

/// The path an explicit link names, or null where it isn't local. The
/// link itself is the evidence here, so this doesn't ask a folder for a
/// trailing slash or a file for a familiar extension the way `isPath`
/// asks a word in prose; whether anything is actually there is the
/// resolver's question. A fragment or query aims inside the file, so it
/// isn't part of the name.
pub fn localTarget(raw: []const u8) ?[]const u8 {
    var s = raw;
    if (std.mem.findAny(u8, s, "#?")) |at| s = s[0..at];
    s = withoutLine(s) orelse return null;
    if (s.len == 0) return null;
    for (s, 0..) |c, i| if (c < ' ' or c == 0x7f or (c == ':' and !(i == 1 and std.ascii.isAlphabetic(s[0])))) return null;
    return s;
}

/// How much of a word is the file it names, before any `:12:5` or the
/// colon that introduces a match. Null where it names none.
pub fn pathLength(raw: []const u8, context: Context) ?usize {
    const word = if (std.mem.endsWith(u8, raw, ":")) raw[0 .. raw.len - 1] else raw;
    if (!isPath(word, context)) return null;
    return withoutLine(word).?.len;
}

/// Where a path's own name starts, after its folder. A folder's name keeps
/// its trailing slash.
pub fn nameStart(path: []const u8) usize {
    const bare = std.mem.trimEnd(u8, path, "/");
    return if (std.mem.findScalarLast(u8, bare, '/')) |at| at + 1 else 0;
}

pub fn isPath(raw: []const u8, context: Context) bool {
    const s = withoutLine(raw) orelse return false;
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
    if (context == .prose) return first + 1 == s.len and s[first - 1] != '/';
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

/// `Capitalised` words name types by convention; `ALL_CAPS` are constants.
fn isType(word: []const u8) bool {
    if (!std.ascii.isUpper(word[0])) return false;
    for (word[1..]) |c| if (std.ascii.isLower(c)) return true;
    return false;
}

/// Zig's integers of any width: `u8`, `i7`, `u21`.
fn isSizedInt(word: []const u8) bool {
    if (word.len < 2 or (word[0] != 'u' and word[0] != 'i')) return false;
    for (word[1..]) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

fn listed(words: []const u8, word: []const u8, nocase: bool) bool {
    var it = std.mem.tokenizeScalar(u8, words, ' ');
    while (it.next()) |item| {
        if (item.len == word.len and (if (nocase) std.ascii.eqlIgnoreCase(item, word) else std.mem.eql(u8, item, word))) return true;
    }
    return false;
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

const extensions = set("odin hpp hh cxx m mm v d nim jl erl hrl clj cljs ml mli fs fsx elm gleam sol wgsl glsl hlsl vert frag asm s r pas adb ads f90 vb gd cr vala vue svelte sass less graphql prisma ps1 bat vim tcl sv vhd tex bib typ tfvars zig zon c h cc cpp cs js jsx mjs cjs ts tsx go rs java kt swift scala dart php py ipynb rb pl lua hs ex exs nix sql sh bash zsh fish " ++
    "json jsonl yaml yml toml ini cfg conf env lock xml html css scss svg png jpg jpeg gif pdf md mdx txt log csv tsv diff patch mmd proto tf cmake gradle");
const programs = set("git gh zig cargo rustc go python python3 pip uv node npm npx pnpm yarn bun deno make cmake docker kubectl brew apt " ++
    "ls cd cat cp mv rm mkdir touch chmod chown ln grep rg sed awk find xargs head tail sort wc diff tar curl wget ssh scp rsync " ++
    "sudo export source echo printf kill bash sh zsh systemctl journalctl pytest ruff jq tmux sairen");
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
    try expect(comment_style, try styleOf(.shell, line, "src/"));
    try expect(path_style, try styleOf(.shell, line, "a.zig"));
    try expect(command_style, try styleOf(.shell, line, "grep"));
    try expect(string_style, try styleOf(.shell, line, "'x y'"));
    try expect(command_style, try styleOf(.shell, line, "zig"));
    try expect(comment_style, try styleOf(.shell, line, "# done"));
    try expect(Style{}, try styleOf(.shell, line, "1"));
    try expect(Style{}, try styleOf(.console, "git output", "git output"));
}

test "activity rows tell looking, changing and running apart" {
    const line = "read src/a.zig:20–45, b.zig · edit c.zig · zig build test · sed -i s/a/b/ d.zig";
    const expect = std.testing.expectEqual;
    for ([_][]const u8{ "a.zig", "b.zig", "c.zig", "d.zig" }) |path| try expect(path_style, try styleOf(.action, line, path));
    try expect(comment_style, try styleOf(.action, line, ":20–45"));
    try expect(look_style, try styleOf(.action, line, "read"));
    try expect(change_style, try styleOf(.action, line, "edit"));
    try expect(change_style, try styleOf(.action, line, "sed"));
    try expect(run_style, try styleOf(.action, line, "zig"));
    try expect(Style{}, try styleOf(.action, line, "test"));
}

test "path mode dims folders and line ranges while colouring file names" {
    const expect = std.testing.expectEqual;
    const read = "src/tui/panels.zig:1-800";
    try expect(comment_style, try styleOf(.path, read, "src/tui/"));
    try expect(path_style, try styleOf(.path, read, "panels.zig"));
    try expect(comment_style, try styleOf(.path, read, ":1-800"));

    // Extensionless paths and directories still highlight, and notes stay plain.
    const extra = "src/tui/README (empty)";
    try expect(comment_style, try styleOf(.path, extra, "src/tui/"));
    try expect(path_style, try styleOf(.path, extra, "README"));
    try expect(Style{}, try styleOf(.path, extra, "empty"));
}

test "a path's parts all know the whole path" {
    for ([_]struct { Lang, []const u8 }{ .{ .prose, "see src/ui/a.zig:12 now" }, .{ .shell, "cat src/ui/a.zig" }, .{ .trace, "in \"src/ui/a.zig\", line 3" } }) |case| {
        var tokens: Tokens = .{ .text = case[1], .lang = case[0] };
        var parts: usize = 0;
        while (tokens.next()) |token| {
            if (token.path.len == 0) continue;
            parts += 1;
            try std.testing.expectEqualStrings("src/ui/a.zig", token.path);
        }
        try std.testing.expectEqual(@as(usize, 2), parts);
    }
    const expect = std.testing.expectEqual;
    try expect(@as(usize, 4), nameStart("src/tui/"));
    try expect(@as(usize, 1), nameStart("/tmp"));
    try expect(@as(usize, 0), nameStart("a.zig"));
}

test "a file name is coloured without the colon after it" {
    const expect = std.testing.expectEqual;
    for ([_]Lang{ .prose, .shell, .action, .trace }) |lang| {
        const line = "echo antigravity.zig: 12";
        try expect(path_style, try styleOf(lang, line, "antigravity.zig"));
        try std.testing.expect(!std.meta.eql(path_style, try styleOf(lang, line, ":")));
    }
}

test "traces show where it failed and how badly" {
    const Case = struct { []const u8, []const u8, Style };
    for ([_]Case{
        .{ "src/a.zig:12:5: error: no field 'x'", "a.zig", path_style },
        .{ "src/a.zig:12:5: error: no field 'x'", ":12:5", comment_style },
        .{ "src/a.zig:12:5: error: no field 'x'", "error", error_style },
        .{ "src/a.zig:12:5: error: no field 'x'", "'x'", string_style },
        .{ "error[E0425]: cannot find value", "error", error_style },
        .{ "    ~~~^~~~", "~~~^~~~", error_style },
        .{ "  File \"app/main.py\", line 3, in go", "main.py", path_style },
        .{ "TypeError: can't read 'id'", "TypeError", error_style },
        .{ "TypeError: can't read 'id'", "'id'", string_style },
        .{ "    at go (/srv/app/x.js:3:9)", "x.js", path_style },
        .{ "java.lang.NullPointerException: x", "java.lang.NullPointerException", error_style },
        .{ "warning: unused", "warning", warning_style },
        .{ "note: called here", "note", note_style },
        .{ "take note of it", "note", .{} },
        .{ "3 passed, 0 failed", "passed", pass_style },
        .{ "3 passed, 0 failed", "failed", .{} },
        .{ "10 failed", "failed", error_style },
        .{ "not ok 3", "ok", error_style },
        .{ "\x1b[31merror\x1b[0m", "error", error_style },
        .{ "[exited with code 1]", "[exited with code 1]", comment_style },
        .{ "[timed out after 120s and was killed]", "[timed out after 120s and was killed]", warning_style },
    }) |case| std.testing.expectEqual(case[2], try styleOf(.trace, case[0], case[1])) catch |err| {
        std.debug.print("{s}: '{s}'\n", .{ case[0], case[1] });
        return err;
    };
}

fn expectStyles(name: []const u8, line: []const u8, wanted: []const struct { []const u8, Style }) !void {
    for (wanted) |w| {
        const style = styleOf(.fromName(name), line, w[0]) catch |err| {
            std.debug.print("{s}: no token '{s}'\n", .{ name, w[0] });
            return err;
        };
        std.testing.expectEqual(w[1], style) catch |err| {
            std.debug.print("{s}: '{s}'\n", .{ name, w[0] });
            return err;
        };
    }
}

test "common languages highlight their own syntax" {
    const k = keyword_style;
    const ty = type_style;
    const f = command_style;
    const str = string_style;
    const com = comment_style;
    try expectStyles("zig", "pub fn main(b: u21) !void { @import(\"x\"); a.type; } // hi", &.{ .{ "pub", k }, .{ "main", f }, .{ "u21", ty }, .{ "void", ty }, .{ "@import", f }, .{ "\"x\"", str }, .{ "type", .{} }, .{ "// hi", com } });
    try expectStyles("zig", "  \\\\raw const", &.{.{ "\\\\raw const", str }});
    try expectStyles("odin", "@(private) main :: proc(x: i32) -> string { defer free(x); #partial switch y {} }", &.{ .{ "proc", k }, .{ "i32", ty }, .{ "string", ty }, .{ "defer", k }, .{ "free", f }, .{ "#partial", k } });
    try expectStyles("go", "func (s *Server) Run(ch chan int) error { x := 'a'; go f() }", &.{ .{ "func", k }, .{ "Server", ty }, .{ "chan", k }, .{ "int", ty }, .{ "error", ty }, .{ "'a'", str }, .{ "go", k }, .{ "f", f } });
    try expectStyles("rust", "impl<'a> Foo<'a> { fn x(&'a self) { println!(\"hi\") } }", &.{ .{ "impl", k }, .{ "Foo", ty }, .{ "'", .{} }, .{ "a", .{} }, .{ "println", f }, .{ "\"hi\"", str } });
    try expectStyles("c", "#include <a.h> /* x */ static size_t n = sizeof(int);", &.{ .{ "#include", k }, .{ "/* x */", com }, .{ "static", k }, .{ "size_t", ty } });
    try expectStyles("c++", "template <typename T> constexpr auto f(int x) { return nullptr; }", &.{ .{ "template", k }, .{ "constexpr", k }, .{ "f", f }, .{ "nullptr", k } });
    try expectStyles("c#", "public async Task<string> Get() => await x;", &.{ .{ "async", k }, .{ "Task", ty }, .{ "string", ty } });
    try expectStyles("Java", "@Override public final List<String> names() throws IOException { return MAX; }", &.{ .{ "@Override", ty }, .{ "final", k }, .{ "String", ty }, .{ "names", f }, .{ "throws", k }, .{ "MAX", .{} } });
    try expectStyles("kotlin", "override fun go(): Unit = when (x) {}", &.{ .{ "override", k }, .{ "fun", k }, .{ "Unit", ty }, .{ "when", k } });
    try expectStyles("swift", "@MainActor guard let x else { return }", &.{ .{ "@MainActor", ty }, .{ "guard", k } });
    try expectStyles("tsx", "export const f = (x: number) => `a ${x}`;", &.{ .{ "export", k }, .{ "number", ty }, .{ "`a ${x}`", str } });
    try expectStyles("php", "function f(int $x) { # note", &.{ .{ "function", k }, .{ "int", ty }, .{ "$x", str }, .{ "# note", com } });
    try expectStyles("python", "@cache def f(x: int) -> str: # hi", &.{ .{ "@cache", ty }, .{ "def", k }, .{ "f", f }, .{ "str", ty }, .{ "# hi", com } });
    try expectStyles("ruby", "def x = @name unless nil", &.{ .{ "def", k }, .{ "@name", ty }, .{ "unless", k } });
    try expectStyles("elixir", "defmodule App do", &.{ .{ "defmodule", k }, .{ "App", ty } });
    try expectStyles("haskell", "foldl' x where -- hi", &.{ .{ "foldl", .{} }, .{ "where", k }, .{ "-- hi", com } });
    try expectStyles("ocaml", "let rec f = (* hi *) 1", &.{ .{ "rec", k }, .{ "(* hi *)", com } });
    try expectStyles("clojure", "(defn go-on [x] (map-it x)) ; hi", &.{ .{ "defn", k }, .{ "go-on", .{} }, .{ "map-it", f }, .{ "; hi", com } });
    try expectStyles("lua", "local x = [[a]] -- hi", &.{ .{ "local", k }, .{ "[[a]]", str }, .{ "-- hi", com } });
    try expectStyles("sql", "SELECT id::UUID FROM Users WHERE a = 'b' -- hi", &.{ .{ "SELECT", k }, .{ "UUID", ty }, .{ "Users", .{} }, .{ "'b'", str }, .{ "-- hi", com } });
    try expectStyles("css", ".btn-big a:hover { color: #fff; margin: 10px } /* x */", &.{ .{ ".btn-big", ty }, .{ "a", .{} }, .{ "color", path_style }, .{ "#fff", ty }, .{ "10px", str }, .{ "/* x */", com } });
    try expectStyles("html", "<!-- c --><a href=\"x\">if &amp;</a>", &.{ .{ "<!-- c -->", com }, .{ "<a", k }, .{ "href", ty }, .{ "\"x\"", str }, .{ "if ", .{} }, .{ "&amp;", str }, .{ "</a", k } });
    try expectStyles("asm", "  mov %rax, 1 ; hi", &.{ .{ "mov", f }, .{ "%rax", ty }, .{ "; hi", com } });
    try expectStyles("matlab", "y = A' * 'b'; % hi", &.{ .{ "'b'", str }, .{ "% hi", com } });
    try expectStyles("dockerfile", "FROM alpine AS x", &.{ .{ "FROM", k }, .{ "alpine", .{} }, .{ "AS", k } });
    try expectStyles("powershell", "Get-Item $x | ForEach { } <# hi #>", &.{ .{ "$x", str }, .{ "<# hi #>", com } });
    try expectStyles("json", "{\"a\": true}", &.{ .{ "\"a\"", str }, .{ "true", k } });
}

test "fence names carry decorations" {
    const expect = std.testing.expect;
    const rust = languages.find("rust").?;
    for ([_][]const u8{ "rust,ignore", "RUST", "rs{1,3}", "{.rust}", "rust:src/a.rs", "main.rs" }) |name| {
        try expect(Lang.fromName(name).code == rust);
    }
    for ([_][]const u8{ "", "text", "output", "{", ".", "what.ever" }) |name| try expect(Lang.fromName(name) == .plain);
}

fn carried(lang: Lang, lines: []const []const u8) !Tokens {
    var state: State = .{};
    for (lines) |line| {
        var tokens: Tokens = .{ .text = line, .lang = lang, .state = state };
        while (tokens.next()) |_| {}
        state = tokens.state;
    }
    return .{ .text = "", .lang = lang, .state = state };
}

test "comments, strings and scripts stay open across lines" {
    const Case = struct { []const u8, []const u8, []const u8, Style };
    for ([_]Case{
        .{ "java", "/** Returns", "* it */ return", comment_style },
        .{ "python", "x = \"\"\"doc", "if \"\"\" return", string_style },
        .{ "go", "x := `a", "b \\` return", string_style },
        .{ "js", "x = `a", "b \\` c` return", string_style },
        .{ "lua", "--[[ a", "b ]] return", comment_style },
        .{ "ocaml", "(* a", "b *) match", comment_style },
        .{ "html", "<!-- a", "b --> <a", comment_style },
    }) |case| {
        const lang: Lang = .fromName(case[0]);
        var tokens = try carried(lang, &.{case[1]});
        tokens.text = case[2];
        try std.testing.expectEqual(case[3], tokens.next().?.style);
        _ = tokens.next();
        try std.testing.expectEqual(keyword_style, tokens.next().?.style);
        try std.testing.expect(tokens.state.open == .none);
    }
    var script = try carried(.markup, &.{ "<script", " lang=\"ts\">" });
    script.text = "const</script>";
    try std.testing.expectEqualStrings("const", script.next().?.text);
    try std.testing.expectEqualStrings("</script", script.next().?.text);
    try std.testing.expect(script.state.embed == null);
}

test "every language covers hostile input" {
    const hostile = [_][]const u8{ "\"open \\", "${", "\xff\x00\x1b[31m'", "/*", "$", "· …", "'", "'\\", "<", "</", "<a b='", "&;", "\"\"\"\\", "@", "x.", "#[" };
    for (languages.all) |language| {
        const lang: Lang = .fromName(language.names[0]);
        var state: State = .{};
        for (hostile) |text| {
            var tokens: Tokens = .{ .text = text, .lang = lang, .state = state };
            var covered: usize = 0;
            while (tokens.next()) |token| {
                try std.testing.expect(token.text.len > 0);
                covered += token.text.len;
            }
            try std.testing.expectEqual(text.len, covered);
            state = tokens.state;
        }
        // The first keyword in each table must win over the other rules.
        var words = std.mem.tokenizeScalar(u8, language.words, ' ');
        if (words.next()) |word| try std.testing.expectEqual(keyword_style, try styleOf(lang, word, word));
    }
    for ([_]Lang{ .plain, .prose, .shell, .action, .trace, .console, .diff, .markup }) |lang| for (hostile) |text| {
        var tokens: Tokens = .{ .text = text, .lang = lang };
        var covered: usize = 0;
        while (tokens.next()) |token| covered += token.text.len;
        try std.testing.expectEqual(text.len, covered);
    };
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
