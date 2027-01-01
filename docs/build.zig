//! Build the docs site from README.md, docs/*.md and the source. Run from the repo root.
//!
//!     zig run docs/build.zig                # writes zig-out/docs
//!     zig run docs/build.zig -- --check     # writes nothing, fails on stale docs
//!
//! The README is the home page and each `##` section of a docs/*.md file is a page.
//! The command list comes from src/ui/interactive.zig and the CLI reference from
//! src/main.zig, so neither has a second copy to maintain. Pages work from file://
//! and any static host.
const std = @import("std");
const mem = std.mem;

const Strings = std.ArrayList([]const u8);

const repo = "https://github.com/mintychochip/cinnamon/blob/main/";

const Entry = struct { []const u8, ?[]const u8 };
const Group = struct { name: []const u8, entries: []const Entry };

/// Sidebar order, by heading, with an optional shorter page title.
/// A section missing here still gets a page, under "More"; --check reports it.
const nav = [_]Group{
    .{ .name = "Start", .entries = &.{
        .{ "Cinnamon", "Overview" },
        .{ "Your first session", null },
        .{ "Providers", null },
        .{ "Inside Paseo and other clients", "Paseo and other clients" },
        .{ "macOS", "macOS (experimental)" },
    } },
    .{ .name = "Everyday use", .entries = &.{
        .{ "Using the terminal", "Conversations" },
        .{ "Keys and passwords in the composer", "Keys and passwords" },
        .{ "Keys that already live somewhere", "Keys stored elsewhere" },
        .{ "The prompt", null },
        .{ "Slash commands", null },
        .{ "The transcript", null },
        .{ "While it drives a browser", "Watching the browser" },
        .{ "Images, CAD models and video", "Images, CAD and video" },
        .{ "Bar charts", null },
        .{ "Comparison tables", null },
        .{ "Usage", "Token usage" },
        .{ "Christmas mode and the pet", "Christmas and the pet" },
    } },
    .{ .name = "Configure and extend", .entries = &.{
        .{ "Settings", null },
        .{ "Folder trust", null },
        .{ "Sandbox", null },
        .{ "Skills", null },
        .{ "Plugins", null },
        .{ "MCP servers", null },
        .{ "Browser and terminal", null },
        .{ "Language servers", null },
    } },
    .{ .name = "How it works", .entries = &.{
        .{ "Two tools, and where the turns go", "Tools and turns" },
        .{ "Task runtime", null },
        .{ "Tool traces", null },
        .{ "How it stays small", null },
        .{ "Measured", "Measurements" },
    } },
    .{ .name = "Reference", .entries = &.{
        .{ "Command line", null },
        .{ "The TUI library", "TUI library" },
        .{ "Model picker radar", null },
    } },
};

/// Files that stay one page instead of splitting at each `##`.
fn isWhole(source: []const u8) bool {
    for ([_][]const u8{ "README.md", "docs/first-session.md", "docs/model-radar.md", "docs/macos.md" }) |whole| if (mem.eql(u8, source, whole)) return true;
    return false;
}

// One short run: everything lives in one arena until exit.
var a: mem.Allocator = undefined;
var io: std.Io = undefined;
var problems: Strings = .empty;

fn problem(comptime format: []const u8, args: anytype) !void {
    try problems.append(a, try fmt(format, args));
}

fn fmt(comptime format: []const u8, args: anytype) ![]const u8 {
    return std.fmt.allocPrint(a, format, args);
}

fn read(path: []const u8) ![]const u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited);
}

fn isSpace(c: u8) bool {
    return std.ascii.isWhitespace(c);
}

fn isWord(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn strip(text: []const u8) []const u8 {
    return mem.trim(u8, text, &std.ascii.whitespace);
}

fn rstrip(text: []const u8) []const u8 {
    return mem.trimEnd(u8, text, &std.ascii.whitespace);
}

fn blank(line: []const u8) bool {
    return strip(line).len == 0;
}

fn splitLines(text: []const u8) ![]const []const u8 {
    var out: Strings = .empty;
    var it = mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| try out.append(a, line);
    if (out.items.len > 0 and out.getLast().len == 0) _ = out.pop();
    return out.items;
}

fn collapse(text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (text, 0..) |c, i| {
        if (!isSpace(c)) try out.append(a, c) else if (i == 0 or !isSpace(text[i - 1])) try out.append(a, ' ');
    }
    return out.items;
}

fn esc(text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (text) |c| switch (c) {
        '&' => try out.appendSlice(a, "&amp;"),
        '<' => try out.appendSlice(a, "&lt;"),
        '>' => try out.appendSlice(a, "&gt;"),
        '"' => try out.appendSlice(a, "&quot;"),
        '\'' => try out.appendSlice(a, "&#x27;"),
        else => try out.append(a, c),
    };
    return out.items;
}

/// Without backticks, asterisks, brackets and link targets.
fn plain(text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) : (i += 1) switch (text[i]) {
        '`', '*', '[' => {},
        ']' => if (mem.startsWith(u8, text[i + 1 ..], "(")) {
            if (mem.findScalarPos(u8, text, i, ')')) |end| i = end;
        },
        else => |c| try out.append(a, c),
    };
    return out.items;
}

fn slug(text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (try plain(text)) |c| if (isWord(c) or c == '-' or c == ' ') try out.append(a, std.ascii.toLower(c));
    const name = try a.dupe(u8, strip(out.items));
    mem.replaceScalar(u8, name, ' ', '-');
    return name;
}

/// How many of `c` the text starts with.
fn run(text: []const u8, c: u8) usize {
    for (text, 0..) |x, i| if (x != c) return i;
    return text.len;
}

/// The marker and spaces that open a list item, `- ` or `1. `.
fn itemWidth(line: []const u8, ordered: bool) ?usize {
    var at: usize = 0;
    if (ordered) {
        while (at < line.len and std.ascii.isDigit(line[at])) at += 1;
        if (at == 0 or at == line.len or line[at] != '.') return null;
    } else if (line.len == 0 or line[0] != '-') return null;
    const spaces = run(line[at + 1 ..], ' ');
    return if (spaces == 0) null else at + 1 + spaces;
}

const Heading = struct { line: usize = 0, level: usize, text: []const u8 };

fn headingOf(line: []const u8, low: usize, high: usize) ?Heading {
    const level = run(line, '#');
    if (level < low or level > high or line.len < level + 2 or line[level] != ' ') return null;
    return .{ .level = level, .text = line[level + 1 ..] };
}

/// Each heading outside a code fence.
fn headings(lines: []const []const u8, low: usize, high: usize) ![]const Heading {
    var out: std.ArrayList(Heading) = .empty;
    var fence: ?[]const u8 = null;
    for (lines, 0..) |line, n| {
        const ticks = run(line, '`');
        if (ticks >= 3) {
            if (fence) |open| {
                if (mem.eql(u8, rstrip(line), open)) fence = null;
            } else fence = line[0..ticks];
        } else if (fence == null) if (headingOf(line, low, high)) |found| {
            try out.append(a, .{ .line = n, .level = found.level, .text = found.text });
        };
    }
    return out.items;
}

const Link = struct { label: []const u8, url: []const u8, len: usize };

/// `[label](url)` at the start of the text.
fn linkAt(text: []const u8) ?Link {
    if (text.len == 0 or text[0] != '[') return null;
    const close = mem.findScalar(u8, text, ']') orelse return null;
    if (!mem.startsWith(u8, text[close + 1 ..], "(")) return null;
    const end = mem.findScalarPos(u8, text, close, ')') orelse return null;
    const url = text[close + 2 .. end];
    if (url.len == 0) return null;
    for (url) |c| if (isSpace(c)) return null;
    return .{ .label = text[1..close], .url = url, .len = end + 1 };
}

const Section = struct { page: []const u8, title: []const u8, url: []const u8, text: Strings = .empty };
const Toc = struct { anchor: []const u8, title: []const u8 };

const Page = struct {
    source: []const u8,
    heading: []const u8,
    body: []const []const u8,
    shift: usize,
    title: []const u8,
    group: []const u8 = "More",
    file: []const u8,
    placed: bool = false,
    anchors: std.array_hash_map.String(void) = .empty,
    toc: std.ArrayList(Toc) = .empty,
    index: std.ArrayList(Section) = .empty,

    fn create(source: []const u8, heading: []const u8, body: []const []const u8) !*Page {
        const page = try a.create(Page);
        page.* = .{
            .source = source,
            .heading = heading,
            .body = body,
            .shift = if (isWhole(source)) 0 else 1,
            .title = heading,
            .file = try fmt("{s}.html", .{try slug(heading)}),
        };
        return page;
    }
};

const Map = std.array_hash_map.String([]const u8);
const Command = struct { name: []const u8, description: []const u8 };

/// Links between the Markdown files, to where each part lives on the site.
fn resolve(places: *const Map, url: []const u8, page: *const Page) ![]const u8 {
    var scheme: usize = 0;
    while (scheme < url.len and std.ascii.isLower(url[scheme])) scheme += 1;
    if (scheme > 0 and scheme < url.len and url[scheme] == ':') return url;
    const path, const anchor = mem.cut(u8, url, "#") orelse .{ url, "" };
    const name = if (path.len > 0) try fromPage(page, path) else page.source;
    const exists = if (std.Io.Dir.cwd().access(io, name, .{})) true else |_| false;
    if (mem.startsWith(u8, name, "..") or !exists) {
        try problem("{s}: link to missing file {s}", .{ page.source, url });
        return url;
    }
    const key = if (anchor.len > 0) try fmt("{s}#{s}", .{ name, anchor }) else name;
    if (places.get(key)) |place| return place;
    if (places.contains(name)) try problem("{s}: broken link {s}", .{ page.source, url });
    return fmt("{s}{s}", .{ repo, key });
}

/// A path written in a page, relative to the repo root.
fn fromPage(page: *const Page, path: []const u8) ![]const u8 {
    if (std.fs.path.isAbsolute(path)) return "..";
    return std.fs.path.resolve(a, &.{ std.fs.path.dirname(page.source) orelse ".", path });
}

/// The Markdown these docs use: no HTML, no reference links.
const Renderer = struct {
    page: *Page,
    places: *const Map,
    commands: *const Map,
    images: *Map,
    linked: std.array_hash_map.String(void) = .empty,

    fn section(r: *Renderer, title: []const u8, anchor: []const u8) !void {
        const url = if (anchor.len > 0) try fmt("{s}#{s}", .{ r.page.file, anchor }) else r.page.file;
        try r.page.index.append(a, .{ .page = r.page.title, .title = title, .url = url });
    }

    fn unique(r: *Renderer, name: []const u8) ![]const u8 {
        var made = name;
        var n: usize = 0;
        while (r.page.anchors.contains(made)) {
            n += 1;
            made = try fmt("{s}-{d}", .{ name, n });
        }
        try r.page.anchors.put(a, made, {});
        return made;
    }

    fn codeSpan(r: *Renderer, text: []const u8) ![]const u8 {
        const out = try fmt("<code>{s}</code>", .{try esc(text)});
        if (text.len < 2 or text[0] != '/') return out;
        var end: usize = 1;
        while (end < text.len and std.ascii.isLower(text[end])) end += 1;
        if (end == 1 or (end < text.len and !isSpace(text[end]))) return out;
        const name = text[1..end];
        const target = r.commands.get(name) orelse return out;
        if (r.linked.contains(name) or mem.startsWith(u8, target, r.page.file)) return out;
        try r.linked.put(a, name, {});
        return fmt("<a href=\"{s}\">{s}</a>", .{ target, out });
    }

    /// Finished markup waits in `held` as \0N\0 so later rules can't touch it.
    fn hold(held: *Strings, markup: []const u8) ![]const u8 {
        try held.append(a, markup);
        return fmt("\x00{d}\x00", .{held.items.len - 1});
    }

    fn release(held: *const Strings, text: []const u8, unlink: bool) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        var parts = mem.splitScalar(u8, text, 0);
        var inside = false;
        while (parts.next()) |part| : (inside = !inside) {
            if (!inside) {
                try out.appendSlice(a, part);
                continue;
            }
            const markup = try release(held, held.items[try std.fmt.parseInt(usize, part, 10)], false);
            try out.appendSlice(a, if (unlink) try withoutLinks(markup) else markup);
        }
        return out.items;
    }

    fn withoutLinks(markup: []const u8) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < markup.len) {
            const rest = markup[i..];
            const name: usize = if (mem.startsWith(u8, rest, "</a")) 3 else if (mem.startsWith(u8, rest, "<a")) 2 else 0;
            if (name > 0 and name < rest.len and !isWord(rest[name])) if (mem.findScalar(u8, rest, '>')) |end| {
                i += end + 1;
                continue;
            };
            try out.append(a, markup[i]);
            i += 1;
        }
        return out.items;
    }

    fn inlineText(r: *Renderer, source: []const u8) ![]const u8 {
        var held: Strings = .empty;
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        spans: while (i < source.len) {
            const ticks = run(source[i..], '`');
            if (ticks == 0) {
                try out.append(a, source[i]);
                i += 1;
                continue;
            }
            var end = i + ticks;
            while (mem.findScalarPos(u8, source, end, '`')) |at| {
                const closing = run(source[at..], '`');
                if (closing == ticks) {
                    const code = strip(try collapse(source[i + ticks .. at]));
                    try out.appendSlice(a, try hold(&held, try r.codeSpan(code)));
                    i = at + ticks;
                    continue :spans;
                }
                end = at + closing;
            }
            try out.appendSlice(a, source[i..][0..ticks]);
            i += ticks;
        }

        var text = try esc(out.items);
        out = .empty;
        i = 0;
        while (i < text.len) {
            const link = linkAt(text[i..]) orelse {
                try out.append(a, text[i]);
                i += 1;
                continue;
            };
            if (link.label.len == 0) {
                try out.append(a, text[i]);
                i += 1;
                continue;
            }
            // A code span inside a link must not become a second, nested link.
            var label: std.ArrayList(u8) = .empty;
            var parts = mem.splitScalar(u8, link.label, 0);
            var inside = false;
            while (parts.next()) |part| : (inside = !inside) {
                if (inside) {
                    const markup = held.items[try std.fmt.parseInt(usize, part, 10)];
                    try label.appendSlice(a, try hold(&held, try withoutLinks(markup)));
                } else try label.appendSlice(a, part);
            }
            const url = try esc(try resolve(r.places, link.url, r.page));
            try out.appendSlice(a, try hold(&held, try fmt("<a href=\"{s}\">", .{url})));
            try out.appendSlice(a, label.items);
            try out.appendSlice(a, try hold(&held, "</a>"));
            i += link.len;
        }

        text = out.items;
        out = .empty;
        i = 0;
        while (i < text.len) {
            if (mem.startsWith(u8, text[i..], "**") and i + 3 <= text.len) if (mem.findPos(u8, text, i + 3, "**")) |end| {
                try out.print(a, "<strong>{s}</strong>", .{text[i + 2 .. end]});
                i = end + 2;
                continue;
            };
            try out.append(a, text[i]);
            i += 1;
        }

        text = out.items;
        out = .empty;
        i = 0;
        while (i < text.len) {
            if (text[i] == '*' and (i == 0 or !(isWord(text[i - 1]) or text[i - 1] == '*'))) {
                if (mem.findScalarPos(u8, text, i + 1, '*')) |end| {
                    const open = end > i + 1 and !isSpace(text[i + 1]) and !isSpace(text[end - 1]);
                    if (open and (end + 1 == text.len or !(isWord(text[end + 1]) or text[end + 1] == '*'))) {
                        try out.print(a, "<em>{s}</em>", .{text[i + 1 .. end]});
                        i = end + 1;
                        continue;
                    }
                }
            }
            try out.append(a, text[i]);
            i += 1;
        }
        return release(&held, out.items, false);
    }

    fn indexText(r: *Renderer, text: []const u8) !void {
        const sections = r.page.index.items;
        try sections[sections.len - 1].text.append(a, try collapse(text));
    }

    fn codeBlock(r: *Renderer, given: []const []const u8) ![]const u8 {
        var lines = given;
        while (lines.len > 0 and blank(lines[lines.len - 1])) lines.len -= 1;
        const raw = try mem.join(a, "\n", lines);
        try r.indexText(raw);
        const text = try esc(raw);
        var out: std.ArrayList(u8) = .empty;
        // Trailing comments carry the explanation, so set them apart.
        var i: usize = 0;
        while (i < text.len) {
            var mark = i;
            while (mark < text.len and isSpace(text[mark])) mark += 1;
            const opens = mark - i >= 2 or (mark == i and (i == 0 or text[i - 1] == '\n'));
            if (opens and mem.startsWith(u8, text[mark..], "# ")) {
                const end = mem.findScalarPos(u8, text, mark, '\n') orelse text.len;
                try out.print(a, "<i>{s}</i>", .{text[i..end]});
                i = end;
            } else {
                try out.append(a, text[i]);
                i += 1;
            }
        }
        return fmt("<pre tabindex=\"0\"><code>{s}</code></pre>", .{out.items});
    }

    /// `/goal --review TEXT` opens an item that other pages can link to.
    fn commandAnchor(r: *Renderer, item: []const u8) !?[]const u8 {
        if (!mem.startsWith(u8, item, "`/")) return null;
        const close = mem.findScalarPos(u8, item, 2, '`') orelse return null;
        const text = item[2..close];
        var end: usize = 0;
        while (end < text.len and std.ascii.isLower(text[end])) end += 1;
        if (end == 0) return null;
        var words: Strings = .empty;
        var names: Strings = .empty;
        try words.append(a, text[0..end]);
        try names.append(a, text[0..end]);
        var it = mem.tokenizeAny(u8, mem.sliceTo(text[end..], '['), &std.ascii.whitespace);
        tokens: while (it.next()) |token| {
            const name = mem.cutPrefix(u8, token, "--") orelse token;
            if (name.len == 0) continue;
            for (name) |c| if (!std.ascii.isLower(c)) continue :tokens;
            try words.append(a, token);
            try names.append(a, name);
        }
        const name = try r.unique(try mem.join(a, "-", names.items));
        // Keep old fragment links, but don't promote incidental mentions in
        // checklists above the command's own documentation in search.
        if (r.commands.get(text[0..end])) |target| {
            if (words.items.len == 1 and !mem.startsWith(u8, target, r.page.file)) return name;
        }
        const title = try fmt("/{s}", .{try mem.join(a, " ", words.items)});
        try r.page.toc.append(a, .{ .anchor = name, .title = title });
        try r.section(title, name);
        return name;
    }

    fn image(r: *Renderer, picture: Link) ![]const u8 {
        const path = try fromPage(r.page, picture.url);
        const data = (if (mem.startsWith(u8, path, "..")) error.FileNotFound else read(path)) catch {
            try problem("{s}: missing image {s}", .{ r.page.source, picture.url });
            return "";
        };
        const name = std.fs.path.basename(path);
        try r.images.put(a, name, data);
        const size = if (mem.startsWith(u8, data, "GIF") and data.len >= 10) try fmt(" width=\"{d}\" height=\"{d}\"", .{
            mem.readInt(u16, data[6..8], .little), mem.readInt(u16, data[8..10], .little),
        }) else "";
        return fmt("<p><img src=\"{s}\" alt=\"{s}\"{s} loading=\"lazy\"></p>", .{ try esc(name), try esc(picture.label), size });
    }

    fn cells(line: []const u8) ![]const []const u8 {
        var out: Strings = .empty;
        var it = mem.splitScalar(u8, mem.trim(u8, strip(line), "|"), '|');
        while (it.next()) |cell| try out.append(a, strip(cell));
        return out.items;
    }

    fn row(r: *Renderer, tag: []const u8, line: []const u8, sides: []const []const u8) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        try r.indexText(try plain(line));
        const values = try cells(line);
        const n = @min(values.len, sides.len);
        for (values[0..n], sides[0..n]) |value, side| {
            const number = mem.endsWith(u8, side, ":") and !mem.startsWith(u8, side, ":");
            try out.print(a, "<{s}{s}>{s}</{s}>", .{ tag, if (number) " class=num" else "", try r.inlineText(value), tag });
        }
        return fmt("<tr>{s}</tr>", .{out.items});
    }

    fn table(r: *Renderer, lines: []const []const u8) ![]const u8 {
        const sides = try cells(lines[1]);
        // Body first: only the first mention of a command on a page is a link.
        var body: std.ArrayList(u8) = .empty;
        for (lines[2..]) |line| try body.appendSlice(a, try r.row("td", line, sides));
        return fmt("<div class=\"scroll\" tabindex=\"0\"><table><thead>{s}</thead><tbody>{s}</tbody></table></div>", .{ try r.row("th", lines[0], sides), body.items });
    }

    fn isRule(line: []const u8) bool {
        if (line.len < 2 or line[0] != '|') return false;
        for (line[1..]) |c| if (!isSpace(c) and mem.findScalar(u8, ":|-", c) == null) return false;
        return true;
    }

    /// Whether a line ends the paragraph above it.
    fn interrupts(line: []const u8) bool {
        if (blank(line) or run(line, '`') >= 3) return true;
        for ([_][]const u8{ "- ", "|", ">", "![" }) |mark| if (mem.startsWith(u8, line, mark)) return true;
        const hashes = run(line, '#');
        if (hashes >= 1 and hashes <= 6 and mem.startsWith(u8, line[hashes..], " ")) return true;
        return itemWidth(line, true) != null;
    }

    fn render(r: *Renderer, lines: []const []const u8, top: bool) anyerror![]const u8 {
        var out: Strings = .empty;
        var i: usize = 0;
        while (i < lines.len) {
            const line = lines[i];
            const trimmed = strip(line);
            const ticks = run(line, '`');
            var end = i + 1;
            if (trimmed.len == 0) {
                // Between blocks.
            } else if (ticks >= 3) {
                while (end < lines.len and !mem.eql(u8, rstrip(lines[end]), line[0..ticks])) end += 1;
                if (end == lines.len) try problem("{s}: unclosed code fence", .{r.page.heading});
                try out.append(a, try r.codeBlock(lines[i + 1 .. end]));
                end += 1;
            } else if (mem.startsWith(u8, line, "    ")) {
                while (end < lines.len and (mem.startsWith(u8, lines[end], "    ") or blank(lines[end]))) end += 1;
                const code = try a.dupe([]const u8, lines[i..end]);
                for (code) |*l| l.* = l.*[@min(4, l.len)..];
                try out.append(a, try r.codeBlock(code));
            } else if (pictureOf(trimmed)) |picture| {
                try out.append(a, try r.image(picture));
            } else if (line[0] == '>') {
                while (end < lines.len and mem.startsWith(u8, lines[end], ">")) end += 1;
                var quote = try a.dupe([]const u8, lines[i..end]);
                for (quote) |*l| l.* = mem.cutPrefix(u8, l.*, "> ") orelse l.*[1..];
                var label: []const u8 = "";
                const note = strip(quote[0]);
                if (note.len > 3 and mem.startsWith(u8, note, "[!") and note[note.len - 1] == ']') {
                    const word = try std.ascii.allocLowerString(a, note[2 .. note.len - 1]);
                    if (for (word) |c| {
                        if (!isWord(c)) break false;
                    } else true) {
                        word[0] = std.ascii.toUpper(word[0]);
                        label = try fmt("<strong>{s}</strong>", .{word});
                        quote = quote[1..];
                    }
                }
                try out.append(a, try fmt("<blockquote>{s}{s}</blockquote>", .{ label, try r.render(quote, false) }));
            } else if (headingOf(line, 2, 6)) |head| {
                const name = try r.unique(try slug(head.text));
                const level = head.level - r.page.shift;
                const title = try plain(head.text);
                if (level == 2) try r.page.toc.append(a, .{ .anchor = name, .title = title });
                try r.section(title, name);
                try out.append(a, try fmt("<h{d} id=\"{s}\">{s} <a class=\"self\" href=\"#{s}\" aria-label=\"Link to this section\">#</a></h{d}>", .{ level, name, try r.inlineText(head.text), name, level }));
            } else if (itemWidth(line, false) orelse itemWidth(line, true)) |_| {
                const ordered = line[0] != '-';
                var items: std.ArrayList(u8) = .empty;
                end = i;
                while (end < lines.len) {
                    const width = itemWidth(lines[end], ordered) orelse break;
                    var item: Strings = .empty;
                    try item.append(a, lines[end][width..]);
                    end += 1;
                    while (end < lines.len and (run(lines[end], ' ') >= width or blank(lines[end]))) : (end += 1)
                        try item.append(a, lines[end][@min(width, lines[end].len)..]);
                    const name = if (top) try r.commandAnchor(item.items[0]) else null;
                    const attrs = if (name) |n| try fmt(" id=\"{s}\" class=\"command\"", .{n}) else "";
                    try items.print(a, "<li{s}>{s}</li>", .{ attrs, try r.render(item.items, false) });
                }
                const tag = if (ordered) "ol" else "ul";
                try out.append(a, try fmt("<{s}>{s}</{s}>", .{ tag, items.items, tag }));
            } else if (line[0] == '|' and end < lines.len and isRule(lines[end])) {
                while (end < lines.len and mem.startsWith(u8, lines[end], "|")) end += 1;
                try out.append(a, try r.table(lines[i..end]));
            } else {
                while (end < lines.len and !interrupts(lines[end])) end += 1;
                const parts = try a.dupe([]const u8, lines[i..end]);
                for (parts) |*l| l.* = strip(l.*);
                const text = try mem.join(a, "\n", parts);
                try r.indexText(try plain(text));
                try out.append(a, try fmt("<p>{s}</p>", .{try r.inlineText(text)}));
            }
            i = end;
        }
        return mem.join(a, "\n", out.items);
    }

    /// A line that holds only `![alt](path)`.
    fn pictureOf(line: []const u8) ?Link {
        if (line.len == 0 or line[0] != '!') return null;
        const link = linkAt(line[1..]) orelse return null;
        return if (link.len == line.len - 1) link else null;
    }
};

fn lessThan(_: void, x: []const u8, y: []const u8) bool {
    return mem.lessThan(u8, x, y);
}

fn readPages() ![]*Page {
    var sources: Strings = .empty;
    var dir = try std.Io.Dir.cwd().openDir(io, "docs", .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (mem.endsWith(u8, entry.name, ".md")) try sources.append(a, try fmt("docs/{s}", .{entry.name}));
    }
    mem.sort([]const u8, sources.items, {}, lessThan);
    try sources.insert(a, 0, "README.md");

    var pages: std.ArrayList(*Page) = .empty;
    for (sources.items) |source| {
        var lines: Strings = .empty;
        // The way back to the README is for GitHub; the site has a sidebar.
        for (try splitLines(try read(source))) |line| {
            if (!mem.startsWith(u8, line, "[← Back to the README]")) try lines.append(a, line);
        }
        const starts = try headings(lines.items, 1, if (isWhole(source)) 1 else 2);
        for (starts, 0..) |start, n| {
            const end = if (n + 1 < starts.len) starts[n + 1].line else lines.items.len;
            const body = lines.items[start.line + 1 .. end];
            for (body) |line| if (!blank(line)) {
                try pages.append(a, try .create(source, start.text, body));
                break;
            };
        }
    }
    pages.items[0].file = "index.html";
    for (pages.items) |page| {
        var same: usize = 0;
        for (pages.items) |other| same += @intFromBool(mem.eql(u8, page.file, other.file));
        if (same > 1) try problem("two pages are called \"{s}\"", .{page.heading});
    }
    try pages.append(a, try .create("src/main.zig", "Command line", try readHelp()));
    return pages.items;
}

/// The slash commands in the source, in menu order.
fn readCommands() ![]Command {
    var found: std.ArrayList(Command) = .empty;
    const source = try read("src/ui/interactive.zig");
    const complaint = "could not read every command in src/ui/interactive.zig";
    const start = mem.find(u8, source, "\nconst commands = [_]struct") orelse {
        try problem(complaint, .{});
        return &.{};
    };
    const table = source[start .. mem.findPos(u8, source, start, "\n};") orelse source.len];
    var rest = table;
    while (mem.cut(u8, rest, ".action = .")) |entry| {
        rest = entry[1];
        var name = mem.cutPrefix(u8, rest, "@\"") orelse rest;
        var end: usize = 0;
        while (end < name.len and isWord(name[end])) end += 1;
        var after = name[end..];
        name = name[0..end];
        after = mem.cutPrefix(u8, after, "\"") orelse after;
        after = mem.cutPrefix(u8, after, ",") orelse continue;
        after = mem.trimStart(u8, after, &std.ascii.whitespace);
        after = mem.cutPrefix(u8, after, ".description = \"") orelse continue;
        end = 0;
        while (end < after.len and after[end] != '"') end += if (after[end] == '\\') 2 else 1;
        if (name.len > 0 and end < after.len) try found.append(a, .{ .name = name, .description = after[0..end] });
    }
    if (found.items.len == 0 or found.items.len != mem.count(u8, table, ".action =")) try problem(complaint, .{});
    if (mem.find(u8, table, "\"Reply speed: \" ++ Typing.range") != null) {
        if (mem.cut(u8, try read("src/ui/typing.zig"), "const range = \"")) |limits| {
            for (found.items) |*c| if (mem.eql(u8, c.name, "wpm")) {
                c.description = try fmt("{s}{s}", .{ c.description, mem.sliceTo(limits[1], '"') });
            };
        } else try problem("no speed range found in src/ui/typing.zig", .{});
    }
    return found.items;
}

/// The `--help` text in the source, as an indented code block.
fn readHelp() ![]const []const u8 {
    var out: Strings = .empty;
    try appendUsage(&out, "src/main.zig", "const usage =", "");
    return out.items;
}

// Fail on unfamiliar concatenations instead of silently truncating the page.
fn appendUsage(out: *Strings, path: []const u8, declaration: []const u8, indent: []const u8) !void {
    const start = out.items.len;
    var active = false;
    for (try splitLines(try read(path))) |line| {
        if (!active) {
            active = mem.eql(u8, strip(line), declaration);
            continue;
        }
        if (mem.cutPrefix(u8, mem.trimStart(u8, line, " "), "\\\\")) |text| {
            try out.append(a, try fmt("    {s}{s}", .{ if (out.items.len == start) indent else "", text }));
        } else if (mem.eql(u8, strip(line), ";") and out.items.len > start) {
            return;
        } else if (mem.eql(u8, path, "src/main.zig") and mem.eql(u8, strip(line),
            \\++ "\n       " ++ @import("tools/modeling.zig").usage ++ "\n" ++
        )) {
            try appendUsage(out, "src/tools/modeling.zig", "pub const usage =", "       ");
        } else break;
    }
    try problem("could not read complete help text in {s}", .{path});
}

/// Sets titles and sidebar groups. Returns the pages in reading order.
fn arrange(pages: []*Page) ![]*Page {
    var ordered: std.ArrayList(*Page) = .empty;
    for (nav) |group| for (group.entries) |entry| {
        const heading, const title = entry;
        const page = for (pages) |p| {
            if (!p.placed and mem.eql(u8, p.heading, heading)) break p;
        } else {
            try problem("docs/build.zig lists \"{s}\", which is not a section in the docs", .{heading});
            continue;
        };
        page.placed = true;
        page.title = title orelse heading;
        page.group = group.name;
        try ordered.append(a, page);
    };
    for (pages) |page| if (!page.placed) {
        try problem("{s} section \"{s}\" is not in nav in docs/build.zig", .{ page.source, page.heading });
        try ordered.append(a, page);
    };
    return ordered.items;
}

fn mentions(page: *const Page, name: []const u8) bool {
    for (page.body) |line| {
        var rest = line;
        while (mem.cut(u8, rest, "`")) |found| {
            rest = found[1];
            const path = mem.cutPrefix(u8, rest, ".") orelse rest;
            if (namesCommand(path, name)) return true;
        }
    }
    return false;
}

/// Whether the text starts with `/name` as a whole word.
fn namesCommand(text: []const u8, name: []const u8) bool {
    const after = mem.cutPrefix(u8, mem.cutPrefix(u8, text, "/") orelse return false, name) orelse return false;
    return after.len == 0 or !isWord(after[0]);
}

/// Where each command is explained: its own entry, else the first page naming it.
fn commandTargets(pages: []*Page, commands: []const Command) !Map {
    var targets: Map = .empty;
    const main_page: ?*Page = for (pages) |p| {
        if (mem.eql(u8, p.heading, "Slash commands")) break p;
    } else null;
    commands: for (commands) |command| {
        if (main_page) |page| for (page.body) |line| {
            if (namesCommand(mem.cutPrefix(u8, line, "- `") orelse continue, command.name)) {
                try targets.put(a, command.name, try fmt("{s}#{s}", .{ page.file, command.name }));
                continue :commands;
            }
        };
        for (pages[1..]) |page| if (page != main_page and mentions(page, command.name)) {
            try targets.put(a, command.name, page.file);
            continue :commands;
        };
        if (main_page == null or !mentions(main_page.?, command.name)) try problem("/{s} is not in the docs", .{command.name});
    }
    return targets;
}

fn commandList(commands: []const Command, targets: *const Map) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "<dl class=\"commands\">");
    for (commands) |command| {
        var label = try fmt("<code>/{s}</code>", .{command.name});
        if (targets.get(command.name)) |target| label = try fmt("<a href=\"{s}\">{s}</a>", .{ target, label });
        const quoted = try mem.replaceOwned(u8, a, command.description, "\\\"", "\"");
        const text = try mem.replaceOwned(u8, a, quoted, "\\\\", "\\");
        try out.print(a, "<div><dt>{s}</dt><dd>{s}</dd></div>", .{ label, try esc(text) });
    }
    try out.appendSlice(a, "</dl>");
    return out.items;
}

fn sidebar(pages: []*Page, current: *const Page) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var group: ?[]const u8 = null;
    for (pages) |page| {
        if (group == null or !mem.eql(u8, group.?, page.group)) {
            try out.print(a, "{s}<h2>{s}</h2><ul>", .{ if (group != null) "</ul>" else "", try esc(page.group) });
            group = page.group;
        }
        const here = if (page == current) " aria-current=\"page\"" else "";
        try out.print(a, "<li><a href=\"{s}\"{s}>{s}</a></li>", .{ page.file, here, try esc(page.title) });
    }
    try out.appendSlice(a, "</ul>");
    return out.items;
}

fn layout(pages: []*Page, at: usize, content: []const u8) ![]const u8 {
    const page = pages[at];
    var turn: std.ArrayList(u8) = .empty;
    if (at > 0) try turn.print(a, "<a rel=\"prev\" href=\"{s}\"><span>Previous</span>{s}</a>", .{ pages[at - 1].file, try esc(pages[at - 1].title) });
    if (at + 1 < pages.len) try turn.print(a, "<a rel=\"next\" href=\"{s}\"><span>Next</span>{s}</a>", .{ pages[at + 1].file, try esc(pages[at + 1].title) });
    var toc: std.ArrayList(u8) = .empty;
    if (page.toc.items.len > 1) {
        try toc.appendSlice(a, "<nav class=\"toc\" aria-label=\"On this page\"><h2>On this page</h2><ul>");
        for (page.toc.items) |entry| try toc.print(a, "<li><a href=\"#{s}\">{s}</a></li>", .{ entry.anchor, try esc(entry.title) });
        try toc.appendSlice(a, "</ul></nav>");
    }
    const source = if (page.shift > 0 and mem.endsWith(u8, page.source, ".md"))
        try fmt("{s}#{s}", .{ page.source, try slug(page.heading) })
    else
        page.source;
    const title = if (mem.eql(u8, page.file, "index.html")) "cinnamon docs" else try fmt("{s} · cinnamon docs", .{page.title});
    const links = try sidebar(pages, page);
    return fmt(
        \\<!doctype html>
        \\<html lang="en">
        \\<head>
        \\<meta charset="utf-8">
        \\<meta name="viewport" content="width=device-width, initial-scale=1">
        \\<title>{s}</title>
        \\<link rel="icon" href="data:,">
        \\<link rel="stylesheet" href="style.css">
        \\<script src="search.js" defer></script>
        \\</head>
        \\<body>
        \\<a class="skip" href="#content">Skip to content</a>
        \\<header>
        \\<a class="brand" href="index.html">cinnamon</a>
        \\<search hidden><input type="search" placeholder="Search docs" aria-label="Search docs" autocomplete="off" spellcheck="false"><kbd>/</kbd><div class="results" hidden></div></search>
        \\</header>
        \\<div class="frame">
        \\<nav class="side" aria-label="Pages">{s}</nav>
        \\<main id="content">
        \\<details class="menu"><summary>All pages</summary><nav aria-label="Pages">{s}</nav></details>
        \\<h1>{s}</h1>
        \\{s}
        \\<nav class="turn" aria-label="Previous and next page">{s}</nav>
        \\<p class="source"><a href="{s}{s}">View the source of this page</a></p>
        \\</main>
        \\{s}
        \\</div>
        \\</body>
        \\</html>
        \\
    , .{ try esc(title), links, links, try esc(page.title), content, turn.items, repo, source, toc.items });
}

/// Reports links to pages or anchors that the site doesn't have.
fn checkLinks(pages: []*Page, file: []const u8, content: []const u8) !void {
    var rest = content;
    links: while (mem.cut(u8, rest, "href=\"")) |found| {
        rest = found[1];
        const url = mem.sliceTo(rest, '"');
        const name, const anchor = mem.cut(u8, url, "#") orelse .{ url, "" };
        if (!mem.endsWith(u8, name, ".html") or mem.findScalar(u8, name, ':') != null) continue;
        for (pages) |page| if (mem.eql(u8, page.file, name)) {
            if (anchor.len == 0 or page.anchors.contains(anchor)) continue :links;
        };
        try problem("{s}: broken link {s}#{s}", .{ file, name, anchor });
    }
}

fn build() !Map {
    const found = try readPages();
    const commands = try readCommands();
    const pages = try arrange(found);
    const targets = try commandTargets(pages, commands);

    var places: Map = .empty;
    for (pages) |page| {
        if (!places.contains(page.source)) try places.put(a, page.source, page.file);
        try places.put(a, try fmt("{s}#{s}", .{ page.source, try slug(page.heading) }), page.file);
        for (try headings(page.body, 2, 6)) |heading| {
            const name = try slug(heading.text);
            const slot = try places.getOrPut(a, try fmt("{s}#{s}", .{ page.source, name }));
            if (!slot.found_existing) slot.value_ptr.* = try fmt("{s}#{s}", .{ page.file, name });
        }
    }

    var images: Map = .empty;
    var index: std.ArrayList([4][]const u8) = .empty;
    const contents = try a.alloc([]const u8, pages.len);
    for (pages, contents) |page, *content| {
        var renderer: Renderer = .{ .page = page, .places = &places, .commands = &targets, .images = &images };
        try renderer.section(page.title, "");
        content.* = try renderer.render(page.body, true);
        if (mem.eql(u8, page.heading, "Slash commands")) {
            content.* = try fmt("{s}{s}", .{ try commandList(commands, &targets), content.* });
            for (commands) |command| {
                const target = targets.get(command.name) orelse continue;
                if (mem.findScalar(u8, target, '#') == null)
                    try index.append(a, .{ page.title, try fmt("/{s}", .{command.name}), target, command.description });
            }
        }
        for (page.index.items) |entry| try index.append(a, .{ entry.page, entry.title, entry.url, try mem.join(a, " ", entry.text.items) });
    }
    var files: Map = .empty;
    for (pages, contents, 0..) |page, content, at| {
        try checkLinks(pages, page.file, content);
        try files.put(a, page.file, try layout(pages, at, content));
    }
    try files.put(a, "index.js", try fmt("window.cinnamonIndex={s}\n", .{try std.json.Stringify.valueAlloc(a, index.items, .{})}));
    for ([_][]const u8{ "style.css", "search.js" }) |asset| try files.put(a, asset, try read(try fmt("docs/{s}", .{asset})));
    for (images.keys(), images.values()) |name, data| try files.put(a, name, data);
    return files;
}

fn fail(comptime format: []const u8, args: anytype) noreturn {
    std.debug.print("docs: " ++ format ++ "\n", args);
    std.process.exit(1);
}

pub fn main(init: std.process.Init) !void {
    a = init.arena.allocator();
    io = init.io;
    const cwd = std.Io.Dir.cwd();
    var out: []const u8 = "zig-out/docs";
    var check = false;
    const args = try init.minimal.args.toSlice(a);
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (mem.eql(u8, args[i], "--check")) {
            check = true;
        } else if (mem.eql(u8, args[i], "--out") and i + 1 < args.len) {
            i += 1;
            out = args[i];
        } else {
            std.debug.print("usage: docs/build.zig [--out DIR] [--check]\n", .{});
            std.process.exit(2);
        }
    }
    cwd.access(io, "docs/build.zig", .{}) catch fail("run this from the repo root", .{});

    const files = try build();
    for (problems.items) |text| std.debug.print("docs: {s}\n", .{text});
    if (check) std.process.exit(if (problems.items.len > 0) 1 else 0);

    // Only ever clear a directory this script made.
    if (cwd.openDir(io, out, .{ .iterate = true })) |opened| {
        var dir = opened;
        defer dir.close(io);
        var it = dir.iterate();
        if (try it.next(io) != null) {
            dir.access(io, "index.js", .{}) catch fail("{s} has other files in it", .{out});
            try cwd.deleteTree(io, out);
        }
    } else |err| if (err != error.FileNotFound) return err;
    try cwd.createDirPath(io, out);
    var dir = try cwd.openDir(io, out, .{});
    defer dir.close(io);
    var pages: usize = 0;
    var text: usize = 0;
    var images: usize = 0;
    for (files.keys(), files.values()) |name, data| {
        try dir.writeFile(io, .{ .sub_path = name, .data = data });
        const html = mem.endsWith(u8, name, ".html");
        pages += @intFromBool(html);
        if (html or mem.endsWith(u8, name, ".css") or mem.endsWith(u8, name, ".js")) text += data.len else images += data.len;
    }
    try std.Io.File.stdout().writeStreamingAll(io, try fmt("{d} pages, {d} KB plus {d} KB of images: {s}\n", .{
        pages, (text + 512) / 1024, (images + 512) / 1024, try dir.realPathFileAlloc(io, "index.html", a),
    }));
}
