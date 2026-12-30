const std = @import("std");
const css = @import("svg_css.zig");
const svg_path = @import("svg_path.zig");

pub const Error = error{ InvalidSvg, UnsupportedSvg, SvgTooLarge, OutOfMemory };

pub const max_source_bytes = 8 << 20;
pub const max_tags = 65_536;
pub const max_attrs = 256;
const max_name_bytes = 512;
const max_magnitude = 1e9;

/// A single XML tag. All slices borrow the source; `text` is the raw
/// character data immediately before the tag (entities are not decoded,
/// but comments, processing instructions, and CDATA markers are removed).
pub const Tag = struct {
    name: []const u8,
    kind: enum { open, close, empty },
    text: []const u8,
    /// The validated attribute list, without the tag name or delimiters.
    attrs: []const u8 = "",
    /// Set for a tag from a `Document`: its attributes already split, and
    /// its stylesheet and inline declarations, weakest first.
    list: ?[]const Attr = null,
    decls: []const Attr = &.{},

    /// The raw value of attribute `key`, if present. Attribute names are
    /// case-sensitive, as XML requires.
    pub fn get(self: Tag, key: []const u8) ?[]const u8 {
        if (self.list) |list| {
            for (list) |attr| if (std.mem.eql(u8, attr.name, key)) return attr.value;
            return null;
        }
        var i: usize = 0;
        while (true) {
            skipWs(self.attrs, &i);
            if (i >= self.attrs.len) return null;
            const attr = parseAttr(self.attrs, &i) catch return null;
            if (std.mem.eql(u8, attr.name, key)) return attr.value;
        }
    }

    /// The effective declared value of presentation property `key`: an
    /// inline `style` declaration wins over the presentation attribute,
    /// and `!important` wins over a plainer declaration in the same style.
    pub fn property(self: Tag, key: []const u8) ?[]const u8 {
        if (self.list != null) {
            var i = self.decls.len;
            while (i > 0) {
                i -= 1;
                if (std.ascii.eqlIgnoreCase(self.decls[i].name, key)) return self.decls[i].value;
            }
            return self.get(key);
        }
        if (self.get("style")) |style| {
            if (styleValue(style, key)) |value| return value;
        }
        return self.get(key);
    }

    /// `href`, or the older `xlink:href` under whatever prefix it has.
    pub fn href(self: Tag) ?[]const u8 {
        if (self.get("href")) |v| return trim(v);
        for (self.list orelse return null) |attr|
            if (std.mem.endsWith(u8, attr.name, ":href")) return trim(attr.value);
        return null;
    }
};

/// A bounded, nonallocating stream of XML tags over untrusted input.
/// It validates each tag's syntax (quoted, non-duplicated attributes,
/// well-formed entity references) but leaves nesting to the caller.
/// A bare DOCTYPE is skipped without fetching its DTD, and an external
/// stylesheet is rejected, so there is never anything external to fetch.
/// An internal subset has to go through `expand` first.
pub const Reader = struct {
    rest: []const u8,
    started: bool = false,
    doctype: bool = false,
    tags: usize = 0,

    pub fn next(self: *Reader) Error!?Tag {
        if (!self.started) try self.start();
        var text: []const u8 = "";
        while (true) {
            const lt = std.mem.indexOfScalar(u8, self.rest, '<') orelse {
                const tail = self.rest;
                self.rest = "";
                try validateText(tail);
                try mergeText(&text, tail);
                if (!allWs(text)) return error.InvalidSvg; // junk after the last tag
                return null;
            };
            const before = self.rest[0..lt];
            try validateText(before);
            try mergeText(&text, before);
            self.rest = self.rest[lt..];
            if (std.mem.startsWith(u8, self.rest, "<!--")) {
                try self.skipComment();
            } else if (std.mem.startsWith(u8, self.rest, "<![CDATA[")) {
                try mergeText(&text, try self.cdata());
            } else if (std.mem.startsWith(u8, self.rest, "<?")) {
                try self.skipProcessingInstruction();
            } else if (std.mem.startsWith(u8, self.rest, "<!DOCTYPE") and
                (self.rest.len == 9 or isWs(self.rest[9])))
            {
                try self.skipDoctype(text);
            } else if (std.mem.startsWith(u8, self.rest, "<!")) {
                return error.InvalidSvg;
            } else {
                if (self.tags == 0 and !allWs(text)) return error.InvalidSvg; // junk before the root
                if (self.tags >= max_tags) return error.SvgTooLarge;
                const tag = try self.parseTag(text);
                self.tags += 1;
                return tag;
            }
        }
    }

    fn start(self: *Reader) Error!void {
        if (self.rest.len > max_source_bytes) return error.SvgTooLarge;
        if (std.mem.startsWith(u8, self.rest, "\xef\xbb\xbf")) self.rest = self.rest[3..];
        if (!std.unicode.utf8ValidateSlice(self.rest)) return error.InvalidSvg;
        for (self.rest) |c| {
            if (c < 0x20 and c != '\t' and c != '\n' and c != '\r') return error.InvalidSvg;
        }
        // The XML declaration is only legal as the very first thing.
        if (std.mem.startsWith(u8, self.rest, "<?xml") and
            (self.rest.len == 5 or isWs(self.rest[5]) or self.rest[5] == '?'))
        {
            try self.parseProlog();
        }
        self.started = true;
    }

    fn parseProlog(self: *Reader) Error!void {
        const s = self.rest;
        var i: usize = 5;
        var last: ?usize = null;
        while (true) {
            const before = i;
            skipWs(s, &i);
            if (std.mem.startsWith(u8, s[i..], "?>")) {
                i += 2;
                break;
            }
            if (i == before) return error.InvalidSvg;
            const attr = try parseAttr(s, &i);
            const order: usize = if (std.mem.eql(u8, attr.name, "version"))
                0
            else if (std.mem.eql(u8, attr.name, "encoding"))
                1
            else if (std.mem.eql(u8, attr.name, "standalone"))
                2
            else
                return error.InvalidSvg;
            if (last) |prev| if (order <= prev) return error.InvalidSvg;
            if (last == null and order != 0) return error.InvalidSvg; // version comes first
            last = order;
            switch (order) {
                0 => {
                    if (std.mem.eql(u8, attr.value, "1.1")) return error.UnsupportedSvg;
                    if (!std.mem.eql(u8, attr.value, "1.0")) return error.InvalidSvg;
                },
                1 => {
                    if (std.ascii.eqlIgnoreCase(attr.value, "utf-8") or
                        std.ascii.eqlIgnoreCase(attr.value, "utf8"))
                    {} else if (asciiSuperset(attr.value)) {
                        // The same bytes as UTF-8, as long as that's all they are.
                        for (s) |c| if (c >= 0x80) return error.UnsupportedSvg;
                    } else return error.UnsupportedSvg;
                },
                else => {
                    if (!std.mem.eql(u8, attr.value, "yes") and
                        !std.mem.eql(u8, attr.value, "no")) return error.InvalidSvg;
                },
            }
        }
        if (last == null) return error.InvalidSvg; // version is required
        self.rest = s[i..];
    }

    fn skipComment(self: *Reader) Error!void {
        const end = std.mem.indexOf(u8, self.rest[4..], "-->") orelse return error.InvalidSvg;
        const inner = self.rest[4..][0..end];
        if (std.mem.indexOf(u8, inner, "--") != null) return error.InvalidSvg;
        if (inner.len > 0 and inner[inner.len - 1] == '-') return error.InvalidSvg;
        self.rest = self.rest[4 + end + 3 ..];
    }

    fn cdata(self: *Reader) Error![]const u8 {
        const end = std.mem.indexOf(u8, self.rest[9..], "]]>") orelse return error.InvalidSvg;
        const content = self.rest[9..][0..end];
        self.rest = self.rest[9 + end + 3 ..];
        return content;
    }

    fn skipDoctype(self: *Reader, text: []const u8) Error!void {
        if (self.tags != 0 or self.doctype or !allWs(text)) return error.InvalidSvg;
        const s = self.rest;
        var i: usize = 9;
        if (i >= s.len or !isWs(s[i])) return error.InvalidSvg;
        skipWs(s, &i);
        _ = try scanName(s, &i);
        while (true) {
            const before = i;
            skipWs(s, &i);
            if (i >= s.len) return error.InvalidSvg;
            if (s[i] == '>') {
                self.doctype = true;
                self.rest = s[i + 1 ..];
                return;
            }
            if (i == before) return error.InvalidSvg;
            if (s[i] == '[') return error.UnsupportedSvg;
            if (s[i] == '"' or s[i] == '\'') {
                const quote = s[i];
                i += 1;
                while (i < s.len and s[i] != quote) i += 1;
                if (i >= s.len) return error.InvalidSvg;
                i += 1;
            } else _ = try scanName(s, &i);
        }
    }

    fn skipProcessingInstruction(self: *Reader) Error!void {
        const s = self.rest;
        var i: usize = 2;
        const target = try scanName(s, &i);
        if (std.ascii.eqlIgnoreCase(target, "xml-stylesheet")) return error.UnsupportedSvg;
        if (target.len >= 3 and std.ascii.eqlIgnoreCase(target[0..3], "xml")) return error.InvalidSvg;
        if (std.mem.startsWith(u8, s[i..], "?>")) {
            self.rest = s[i + 2 ..];
            return;
        }
        if (i >= s.len or !isWs(s[i])) return error.InvalidSvg;
        const end = std.mem.indexOf(u8, s[i..], "?>") orelse return error.InvalidSvg;
        self.rest = s[i + end + 2 ..];
    }

    fn parseTag(self: *Reader, text: []const u8) Error!Tag {
        const s = self.rest;
        var i: usize = 1;
        const close = i < s.len and s[i] == '/';
        if (close) i += 1;
        const name = try scanName(s, &i);
        if (close) {
            skipWs(s, &i);
            if (i >= s.len or s[i] != '>') return error.InvalidSvg;
            self.rest = s[i + 1 ..];
            return .{ .name = name, .kind = .close, .text = text };
        }
        const attrs_start = i;
        var names: [max_attrs][]const u8 = undefined;
        var count: usize = 0;
        var empty = false;
        var attrs_end: usize = undefined;
        while (true) {
            const before = i;
            skipWs(s, &i);
            if (i >= s.len) return error.InvalidSvg;
            if (s[i] == '>') {
                attrs_end = i;
                i += 1;
                break;
            }
            if (s[i] == '/') {
                if (i + 1 >= s.len or s[i + 1] != '>') return error.InvalidSvg;
                empty = true;
                attrs_end = i;
                i += 2;
                break;
            }
            if (i == before) return error.InvalidSvg; // attributes need separation
            if (count >= max_attrs) return error.SvgTooLarge;
            const attr = try parseAttr(s, &i);
            for (names[0..count]) |seen| {
                if (std.mem.eql(u8, seen, attr.name)) return error.InvalidSvg;
            }
            names[count] = attr.name;
            count += 1;
        }
        self.rest = s[i..];
        return .{
            .name = name,
            .kind = if (empty) .empty else .open,
            .text = text,
            .attrs = s[attrs_start..attrs_end],
        };
    }
};

fn asciiSuperset(name: []const u8) bool {
    for ([_][]const u8{ "ascii", "us-ascii", "iso-8859-", "windows-125", "cp125", "latin" }) |known|
        if (std.ascii.startsWithIgnoreCase(name, known)) return true;
    return false;
}

fn isWs(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r';
}

fn allWs(s: []const u8) bool {
    for (s) |c| if (!isWs(c)) return false;
    return true;
}

fn skipWs(s: []const u8, i: *usize) void {
    while (i.* < s.len and isWs(s[i.*])) i.* += 1;
}

/// Text runs broken by a comment or CDATA section can't be one borrow
/// of the source. Whitespace around the break is dropped; real text on
/// both sides is more than this stream will pretend to represent.
fn mergeText(text: *[]const u8, segment: []const u8) Error!void {
    if (segment.len == 0) return;
    if (text.len == 0) {
        text.* = segment;
    } else if (allWs(text.*)) {
        if (!allWs(segment)) text.* = segment;
    } else if (!allWs(segment)) {
        return error.UnsupportedSvg;
    }
}

fn scanName(s: []const u8, i: *usize) Error![]const u8 {
    if (i.* >= s.len or !(std.ascii.isAlphabetic(s[i.*]) or s[i.*] == '_' or s[i.*] >= 0x80))
        return error.InvalidSvg;
    const start = i.*;
    i.* += 1;
    while (i.* < s.len) : (i.* += 1) {
        const c = s[i.*];
        if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.' or c == ':' or c >= 0x80)) break;
    }
    if (i.* - start > max_name_bytes) return error.SvgTooLarge;
    return s[start..i.*];
}

pub const Attr = struct { name: []const u8, value: []const u8 };

fn parseAttr(s: []const u8, i: *usize) Error!Attr {
    const name = try scanName(s, i);
    skipWs(s, i);
    if (i.* >= s.len or s[i.*] != '=') return error.InvalidSvg;
    i.* += 1;
    skipWs(s, i);
    if (i.* >= s.len or (s[i.*] != '"' and s[i.*] != '\'')) return error.InvalidSvg;
    const quote = s[i.*];
    i.* += 1;
    const start = i.*;
    while (i.* < s.len and s[i.*] != quote) i.* += 1;
    if (i.* >= s.len) return error.InvalidSvg;
    const value = s[start..i.*];
    i.* += 1;
    try validateRefs(value, true);
    return .{ .name = name, .value = value };
}

fn validateText(s: []const u8) Error!void {
    if (std.mem.indexOf(u8, s, "]]>") != null) return error.InvalidSvg;
    try validateRefs(s, false);
}

/// Only the five predefined entities and numeric character references
/// exist here; anything else would have needed a DTD to define it.
fn validateRefs(s: []const u8, in_attr: bool) Error!void {
    var i: usize = 0;
    while (i < s.len) {
        if (in_attr and s[i] == '<') return error.InvalidSvg;
        if (s[i] != '&') {
            i += 1;
            continue;
        }
        const semi = std.mem.indexOfScalar(u8, s[i..], ';') orelse return error.InvalidSvg;
        const ref = s[i + 1 .. i + semi];
        if (ref.len == 0) return error.InvalidSvg;
        if (ref[0] == '#') {
            var digits = ref[1..];
            var base: u8 = 10;
            if (digits.len > 0 and digits[0] == 'x') {
                base = 16;
                digits = digits[1..];
            }
            if (digits.len == 0) return error.InvalidSvg;
            var cp: u32 = 0;
            for (digits) |c| {
                const d = std.fmt.charToDigit(c, base) catch return error.InvalidSvg;
                cp = cp * base + d;
                if (cp > 0x10FFFF) return error.InvalidSvg;
            }
            if (!(cp == 0x9 or cp == 0xA or cp == 0xD or
                (cp >= 0x20 and cp <= 0xD7FF) or (cp >= 0xE000 and cp <= 0xFFFD) or
                cp >= 0x10000)) return error.InvalidSvg;
        } else {
            const known = [_][]const u8{ "amp", "lt", "gt", "quot", "apos" };
            var found = false;
            for (known) |name| found = found or std.mem.eql(u8, ref, name);
            if (!found) return error.InvalidSvg;
        }
        i += semi + 1;
    }
}

pub fn trim(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n");
}

/// Trim, also dropping comments at either end. A comment buried in
/// the middle of a value stays, and the value parser will reject it.
fn trimCss(s: []const u8) []const u8 {
    var v = trim(s);
    while (true) {
        if (std.mem.startsWith(u8, v, "/*")) {
            const end = std.mem.indexOf(u8, v[2..], "*/") orelse return "";
            v = trim(v[2 + end + 2 ..]);
        } else if (std.mem.endsWith(u8, v, "*/")) {
            const start = std.mem.lastIndexOf(u8, v, "/*") orelse break;
            v = trim(v[0..start]);
        } else break;
    }
    return v;
}

/// One pass over a declaration block, honoring strings, parentheses, and
/// comments, so a `;` inside `url(data:…;base64,…)` doesn't split a
/// declaration. Malformed declarations are dropped, as CSS requires.
pub const Declarations = struct {
    style: []const u8,
    i: usize = 0,

    pub const Item = struct { name: []const u8, value: []const u8, important: bool };

    pub fn next(self: *Declarations) ?Item {
        const style = self.style;
        var i = self.i;
        defer self.i = i;
        while (true) {
            // Trivia: whitespace, stray semicolons, comments.
            while (i < style.len) {
                if (isWs(style[i]) or style[i] == ';') {
                    i += 1;
                } else if (std.mem.startsWith(u8, style[i..], "/*")) {
                    const end = std.mem.indexOf(u8, style[i + 2 ..], "*/") orelse {
                        i = style.len;
                        return null;
                    };
                    i += 2 + end + 2;
                } else break;
            }
            if (i >= style.len) return null;
            const start = i;
            var colon: ?usize = null;
            var depth: usize = 0;
            while (i < style.len) {
                const c = style[i];
                if (std.mem.startsWith(u8, style[i..], "/*")) {
                    const end = std.mem.indexOf(u8, style[i + 2 ..], "*/") orelse {
                        i = style.len;
                        break;
                    };
                    i += 2 + end + 2;
                    continue;
                }
                if (c == '"' or c == '\'') {
                    i += 1;
                    while (i < style.len and style[i] != c) i += if (style[i] == '\\') 2 else 1;
                    if (i < style.len) i += 1;
                    continue;
                }
                if (c == '\\') {
                    i += 2;
                    continue;
                }
                if (c == '(' or c == '[' or c == '{') {
                    depth += 1;
                } else if (c == ')' or c == ']' or c == '}') {
                    if (depth > 0) depth -= 1;
                } else if (depth == 0 and c == ';') {
                    break;
                } else if (depth == 0 and c == ':' and colon == null) {
                    colon = i;
                }
                i += 1;
            }
            i = @min(i, style.len); // an escape can step past the end
            const end = i;
            if (i < style.len) i += 1; // the semicolon
            const c = colon orelse continue;
            var value = trimCss(style[c + 1 .. end]);
            var important = false;
            if (value.len >= 9 and std.ascii.eqlIgnoreCase(value[value.len - 9 ..], "important")) {
                const before = std.mem.trimEnd(u8, value[0 .. value.len - 9], " \t\r\n");
                if (before.len > 0 and before[before.len - 1] == '!') {
                    value = trim(before[0 .. before.len - 1]);
                    important = true;
                }
            }
            if (value.len == 0) continue;
            return .{ .name = trimCss(style[start..c]), .value = value, .important = important };
        }
    }
};

fn styleValue(style: []const u8, key: []const u8) ?[]const u8 {
    var normal: ?[]const u8 = null;
    var important: ?[]const u8 = null;
    var it: Declarations = .{ .style = style };
    while (it.next()) |d| {
        if (!std.ascii.eqlIgnoreCase(d.name, key)) continue;
        if (d.important) important = d.value else normal = d.value;
    }
    return important orelse normal;
}

// --- Entities ----------------------------------------------------------

const max_entities = 256;
const max_entity_bytes = 64 << 10;

/// Resolve a DOCTYPE's internal entities, which older Illustrator files
/// use for namespaces and whole styles. The answer is `source` itself when
/// there's no internal subset, and otherwise a copy in `out` with the
/// subset gone and every reference replaced, never larger than a source
/// may be. An entity sees only those declared before it, so nothing can
/// recurse, and an external one is refused rather than fetched.
pub fn expand(gpa: std.mem.Allocator, out: *std.ArrayList(u8), source: []const u8) Error![]const u8 {
    if (source.len > max_source_bytes) return error.SvgTooLarge;
    out.clearRetainingCapacity();
    var i: usize = if (std.mem.startsWith(u8, source, "\xef\xbb\xbf")) 3 else 0;
    while (true) {
        skipWs(source, &i);
        const rest = source[i..];
        if (std.mem.startsWith(u8, rest, "<!DOCTYPE")) break;
        const close: []const u8 = if (std.mem.startsWith(u8, rest, "<?")) "?>" else if (std.mem.startsWith(u8, rest, "<!--")) "-->" else return source;
        i += (std.mem.indexOf(u8, rest, close) orelse return source) + close.len;
    }
    const head = i;
    while (true) : (i += 1) {
        if (i >= source.len or source[i] == '>') return source; // no subset, so the reader's business
        if (source[i] == '[') break;
        if (source[i] == '"' or source[i] == '\'')
            i = std.mem.indexOfScalarPos(u8, source, i + 1, source[i]) orelse return source;
    }
    i += 1;

    var entities: Entities = .{};
    while (true) {
        skipWs(source, &i);
        const rest = source[i..];
        if (rest.len == 0) return error.InvalidSvg;
        if (rest[0] == ']') break;
        if (rest[0] == '%') return error.UnsupportedSvg; // a parameter entity
        if (std.mem.startsWith(u8, rest, "<!--")) {
            i += (std.mem.indexOf(u8, rest, "-->") orelse return error.InvalidSvg) + 3;
        } else if (std.mem.startsWith(u8, rest, "<?")) {
            i += (std.mem.indexOf(u8, rest, "?>") orelse return error.InvalidSvg) + 2;
        } else if (std.mem.startsWith(u8, rest, "<!ENTITY") and rest.len > 8 and isWs(rest[8])) {
            i += 8;
            skipWs(source, &i);
            if (i < source.len and source[i] == '%') return error.UnsupportedSvg;
            const name = try scanName(source, &i);
            skipWs(source, &i);
            if (i >= source.len) return error.InvalidSvg;
            const quote = source[i];
            if (quote != '"' and quote != '\'') return error.UnsupportedSvg; // SYSTEM or PUBLIC
            const end = std.mem.indexOfScalarPos(u8, source, i + 1, quote) orelse return error.InvalidSvg;
            const start = out.items.len;
            try entities.substitute(gpa, out, source[i + 1 .. end], max_entity_bytes);
            i = end + 1;
            skipWs(source, &i);
            if (i >= source.len or source[i] != '>') return error.InvalidSvg;
            i += 1;
            if (entities.count == max_entities) return error.SvgTooLarge;
            entities.items[entities.count] = .{ .name = name, .start = start, .len = out.items.len - start };
            entities.count += 1;
        } else if (std.mem.startsWith(u8, rest, "<!")) {
            // ELEMENT, ATTLIST and NOTATION say nothing about the picture.
            while (i < source.len and source[i] != '>') : (i += 1) {
                if (source[i] == '"' or source[i] == '\'')
                    i = std.mem.indexOfScalarPos(u8, source, i + 1, source[i]) orelse return error.InvalidSvg;
            }
            if (i >= source.len) return error.InvalidSvg;
            i += 1;
        } else return error.InvalidSvg;
    }
    i += 1;
    skipWs(source, &i);
    if (i >= source.len or source[i] != '>') return error.InvalidSvg;
    i += 1;

    const base = out.items.len;
    const limit = base + max_source_bytes;
    try out.appendSlice(gpa, source[0..head]);
    try out.appendSlice(gpa, "<!DOCTYPE svg>");
    while (i < source.len) {
        const next = std.mem.indexOfAnyPos(u8, source, i, "&<") orelse source.len;
        const rest = source[next..];
        // References mean nothing in a comment or CDATA section.
        const close: ?[]const u8 = if (std.mem.startsWith(u8, rest, "<!--")) "-->" else if (std.mem.startsWith(u8, rest, "<![CDATA[")) "]]>" else null;
        const stop = if (close) |c|
            (std.mem.indexOfPos(u8, source, next, c) orelse return error.InvalidSvg) + c.len
        else if (std.mem.startsWith(u8, rest, "&"))
            (std.mem.indexOfScalarPos(u8, source, next, ';') orelse return error.InvalidSvg) + 1
        else
            @min(next + 1, source.len);
        if (close == null) {
            try entities.substitute(gpa, out, source[i..stop], limit);
        } else {
            if (out.items.len + (stop - i) > limit) return error.SvgTooLarge;
            try out.appendSlice(gpa, source[i..stop]);
        }
        i = stop;
    }
    return out.items[base..];
}

/// Values live at the front of the output buffer, by offset because the
/// buffer moves as it grows.
const Entities = struct {
    items: [max_entities]struct { name: []const u8, start: usize, len: usize } = undefined,
    count: usize = 0,

    fn substitute(self: *const Entities, gpa: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8, limit: usize) Error!void {
        var i: usize = 0;
        while (i < text.len) {
            const amp = std.mem.indexOfScalarPos(u8, text, i, '&') orelse text.len;
            const semi = std.mem.indexOfScalarPos(u8, text, amp, ';') orelse text.len;
            const found = if (semi < text.len) self.find(text[amp + 1 .. semi]) else null;
            // Anything else stays as written, for the reader to judge.
            const keep = text[i..if (found == null) @min(semi + 1, text.len) else amp];
            const len = if (found) |e| e[1] else 0;
            if (out.items.len + keep.len + len > limit) return error.SvgTooLarge;
            try out.ensureUnusedCapacity(gpa, keep.len + len);
            out.appendSliceAssumeCapacity(keep);
            if (found) |e| out.appendSliceAssumeCapacity(out.items[e[0]..][0..len]);
            i = @min(semi + 1, text.len);
        }
    }

    fn find(self: *const Entities, name: []const u8) ?[2]usize {
        for (self.items[0..self.count]) |e| if (std.mem.eql(u8, e.name, name)) return .{ e.start, e.len };
        return null;
    }
};

// --- Document ------------------------------------------------------------

pub const max_depth = 64;

/// What a node is, as far as drawing cares. The last three are never
/// spelled in a file: character data, another namespace, anything else.
pub const Element = enum {
    svg,
    g,
    a,
    @"switch",
    use,
    symbol,
    defs,
    style,
    title,
    desc,
    metadata,
    /// Inkscape's editor settings, once something has lost their prefix.
    namedview,
    clipPath,
    mask,
    pattern,
    linearGradient,
    radialGradient,
    stop,
    filter,
    marker,
    view,
    @"color-profile",
    cursor,
    font,
    @"font-face",
    text,
    tspan,
    rect,
    circle,
    ellipse,
    line,
    polyline,
    polygon,
    path,
    image,
    foreignObject,
    chars,
    foreign,
    unknown,

    fn of(name: []const u8) Element {
        const e = std.meta.stringToEnum(Element, name) orelse return .unknown;
        return if (e == .chars or e == .foreign) .unknown else e;
    }

    fn isResource(self: Element) bool {
        return switch (self) {
            .clipPath, .mask, .pattern, .linearGradient, .radialGradient, .filter, .marker => true,
            else => false,
        };
    }

    /// Definitions and descriptions: nothing to draw where they stand.
    pub fn silent(self: Element) bool {
        return switch (self) {
            .title, .desc, .defs, .metadata, .namedview, .style, .symbol, .clipPath, .mask, .pattern, .linearGradient, .radialGradient, .filter, .marker, .view, .@"color-profile", .cursor, .font, .@"font-face", .foreign => true,
            else => false,
        };
    }
};

pub const Node = struct {
    element: Element,
    name: []const u8 = "",
    text: []const u8 = "",
    parent: u32,
    /// Just past this node's descendants, so a sibling is one step away.
    end: u32,
    attrs: [2]u32 = .{ 0, 0 },
    decls: [2]u32 = .{ 0, 0 },
};

/// The whole source as nodes in document order, because references point
/// forward and a stylesheet can follow what it styles. Everything borrows
/// the source or these buffers, which keep their capacity between files.
pub const Document = struct {
    nodes: std.ArrayList(Node) = .empty,
    attrs: std.ArrayList(Attr) = .empty,
    decls: std.ArrayList(Attr) = .empty,
    ids: std.StringHashMapUnmanaged(u32) = .empty,
    definitions: std.StringHashMapUnmanaged(u32) = .empty,
    expanded: std.ArrayList(u8) = .empty,
    css_text: std.ArrayList(u8) = .empty,
    sheet: css.Sheet = .{},
    foreign: [32][]const u8 = undefined,
    foreign_count: usize = 0,

    pub fn deinit(self: *Document, gpa: std.mem.Allocator) void {
        self.nodes.deinit(gpa);
        self.attrs.deinit(gpa);
        self.decls.deinit(gpa);
        self.ids.deinit(gpa);
        self.definitions.deinit(gpa);
        self.expanded.deinit(gpa);
        self.css_text.deinit(gpa);
        self.sheet.deinit(gpa);
    }

    pub fn parse(self: *Document, gpa: std.mem.Allocator, given: []const u8) Error!void {
        self.nodes.clearRetainingCapacity();
        self.attrs.clearRetainingCapacity();
        self.decls.clearRetainingCapacity();
        self.ids.clearRetainingCapacity();
        self.definitions.clearRetainingCapacity();
        self.css_text.clearRetainingCapacity();
        self.foreign_count = 0;

        const source = try expand(gpa, &self.expanded, given);
        var reader: Reader = .{ .rest = source };
        var names: [max_depth][]const u8 = undefined;
        var open: [max_depth]u32 = undefined;
        var depth: usize = 0;
        while (try reader.next()) |found| {
            if (depth > 0 and found.text.len > 0) try self.characters(gpa, open[depth - 1], found.text);
            if (found.kind == .close) {
                if (depth == 0 or !std.mem.eql(u8, names[depth - 1], found.name)) return error.InvalidSvg;
                depth -= 1;
                self.nodes.items[open[depth]].end = @intCast(self.nodes.items.len);
                continue;
            }
            const index: u32 = @intCast(self.nodes.items.len);
            if (depth == 0 and (index != 0 or !std.mem.eql(u8, localName(found.name), "svg"))) return error.InvalidSvg;
            if (depth >= max_depth) return error.SvgTooLarge;

            const first: u32 = @intCast(self.attrs.items.len);
            var id: ?[]const u8 = null;
            var i: usize = 0;
            while (true) {
                skipWs(found.attrs, &i);
                if (i >= found.attrs.len) break;
                const attr = try parseAttr(found.attrs, &i);
                try self.attrs.append(gpa, attr);
                self.bind(attr);
                if (std.mem.eql(u8, attr.name, "id")) id = trim(attr.value);
            }
            const kind = self.classify(found.name, self.attrs.items[first..], index == 0);
            if (id) |key| {
                const slot = try self.ids.getOrPut(gpa, key);
                if (!slot.found_existing) slot.value_ptr.* = index;
                if (kind.isResource()) {
                    const def = try self.definitions.getOrPut(gpa, key);
                    if (!def.found_existing) def.value_ptr.* = index;
                }
            }
            try self.nodes.append(gpa, .{
                .element = kind,
                .name = localName(found.name),
                .parent = if (depth == 0) 0 else open[depth - 1],
                .end = index + 1,
                .attrs = .{ first, @intCast(self.attrs.items.len) },
            });
            if (found.kind == .open) {
                names[depth] = found.name;
                open[depth] = index;
                depth += 1;
            }
        }
        if (self.nodes.items.len == 0 or depth != 0) return error.InvalidSvg;
        try self.cascade(gpa);
    }

    pub fn tag(self: *const Document, index: u32) Tag {
        const node = self.nodes.items[index];
        return .{
            .name = node.name,
            .kind = .open,
            .text = "",
            .list = self.attrs.items[node.attrs[0]..node.attrs[1]],
            .decls = self.decls.items[node.decls[0]..node.decls[1]],
        };
    }

    pub fn element(self: *const Document, index: u32) Element {
        return self.nodes.items[index].element;
    }

    /// The node a `<use>` names.
    pub fn find(self: *const Document, id: []const u8) ?u32 {
        return self.ids.get(id);
    }

    /// The gradient, clip or other resource a property names. Icon editors
    /// give a shape and its gradient the same id, so shapes don't count.
    pub fn definition(self: *const Document, id: []const u8) ?u32 {
        return self.definitions.get(id);
    }

    pub fn contains(self: *const Document, outer: u32, inner: u32) bool {
        return outer <= inner and inner < self.nodes.items[outer].end;
    }

    pub fn children(self: *const Document, index: u32) Children {
        return .{ .nodes = self.nodes.items, .at = index + 1, .end = self.nodes.items[index].end };
    }

    pub const Children = struct {
        nodes: []const Node,
        at: u32,
        end: u32,

        pub fn next(self: *Children) ?u32 {
            if (self.at >= self.end) return null;
            defer self.at = self.nodes[self.at].end;
            return self.at;
        }
    };

    /// Text only matters inside `<text>`, or as a stylesheet.
    fn characters(self: *Document, gpa: std.mem.Allocator, parent: u32, text: []const u8) Error!void {
        switch (self.nodes.items[parent].element) {
            .style => {
                const sheet = self.tag(parent);
                if (sheet.get("type")) |t| if (trim(t).len > 0 and !std.ascii.eqlIgnoreCase(trim(t), "text/css")) return;
                if (sheet.get("media")) |media| if (std.mem.indexOf(u8, media, "all") == null and std.mem.indexOf(u8, media, "screen") == null) return;
                try css.clean(gpa, &self.css_text, text);
            },
            .text, .tspan, .a => try self.nodes.append(gpa, .{
                .element = .chars,
                .text = text,
                .parent = parent,
                .end = @intCast(self.nodes.items.len + 1),
            }),
            else => {},
        }
    }

    const svg_namespace = "http://www.w3.org/2000/svg";

    /// Remember prefixes bound to something other than SVG. Real files
    /// declare each once, so scoping isn't worth tracking.
    fn bind(self: *Document, attr: Attr) void {
        if (!std.mem.startsWith(u8, attr.name, "xmlns:") or std.mem.eql(u8, trim(attr.value), svg_namespace)) return;
        const prefix = attr.name[6..];
        if (self.foreign_count == self.foreign.len or self.isForeign(prefix)) return;
        self.foreign[self.foreign_count] = prefix;
        self.foreign_count += 1;
    }

    fn isForeign(self: *const Document, prefix: []const u8) bool {
        for (self.foreign[0..self.foreign_count]) |p| if (std.mem.eql(u8, p, prefix)) return true;
        return false;
    }

    fn classify(self: *const Document, name: []const u8, attrs: []const Attr, root: bool) Element {
        if (root) return .svg;
        const local = localName(name);
        if (local.len < name.len) {
            if (self.isForeign(name[0 .. name.len - local.len - 1])) return .foreign;
        } else for (attrs) |attr| {
            if (std.mem.eql(u8, attr.name, "xmlns") and attr.value.len > 0 and !std.mem.eql(u8, trim(attr.value), svg_namespace)) return .foreign;
        }
        return Element.of(local);
    }

    /// Resolve every element's declarations up front, so the slices a tag
    /// hands out never move while the document is being drawn.
    fn cascade(self: *Document, gpa: std.mem.Allocator) Error!void {
        try self.sheet.parse(gpa, self.css_text.items);
        var chain: [max_depth]Tag = undefined;
        var ends: [max_depth]u32 = undefined;
        var depth: usize = 0;
        for (self.nodes.items, 0..) |*node, i| {
            while (depth > 0 and ends[depth - 1] <= i) depth -= 1;
            if (node.element == .chars) continue;
            chain[depth] = self.tag(@intCast(i));
            ends[depth] = node.end;
            depth += 1;
            const first: u32 = @intCast(self.decls.items.len);
            try self.sheet.cascade(gpa, chain[0..depth], &self.decls);
            node.decls = .{ first, @intCast(self.decls.items.len) };
        }
    }
};

fn localName(name: []const u8) []const u8 {
    const colon = std.mem.lastIndexOfScalar(u8, name, ':') orelse return name;
    return name[colon + 1 ..];
}

// --- Property values -------------------------------------------------------

pub const Url = struct { id: []const u8, rest: []const u8 };

/// `url(#id)` at the start of a value, quoted or not, and what follows it.
/// Null when it isn't a url at all. One that leaves this file is refused.
pub fn parseUrl(raw: []const u8) Error!?Url {
    const v = trim(raw);
    if (v.len < 4 or !std.ascii.eqlIgnoreCase(v[0..4], "url(")) return null;
    const close = std.mem.indexOfScalar(u8, v, ')') orelse return error.InvalidSvg;
    var inner = trim(v[4..close]);
    for ([_][]const u8{ "\"", "'", "&quot;", "&apos;", "&#34;", "&#39;" }) |quote| {
        if (inner.len >= 2 * quote.len and std.mem.startsWith(u8, inner, quote) and std.mem.endsWith(u8, inner, quote)) {
            inner = trim(inner[quote.len .. inner.len - quote.len]);
            break;
        }
    }
    if (inner.len == 0 or inner[0] != '#') return error.UnsupportedSvg;
    return .{ .id = inner[1..], .rest = trim(v[close + 1 ..]) };
}

/// What a relative length is relative to: percentages of `ref`, and the
/// element's font size.
pub const Context = struct { ref: f64 = 0, font: f64 = 16 };

pub fn unitFactor(unit: []const u8, ref: f64, font: f64) Error!f64 {
    if (unit.len == 0 or std.ascii.eqlIgnoreCase(unit, "px")) return 1;
    if (std.mem.eql(u8, unit, "%")) return ref / 100;
    const units = .{
        .{ "in", 96.0 },        .{ "cm", 96.0 / 2.54 }, .{ "mm", 96.0 / 25.4 }, .{ "q", 96.0 / 101.6 },
        .{ "pt", 96.0 / 72.0 }, .{ "pc", 16.0 },        .{ "rem", 16.0 },
    };
    inline for (units) |u| if (std.ascii.eqlIgnoreCase(unit, u[0])) return u[1];
    if (std.ascii.eqlIgnoreCase(unit, "em")) return font;
    if (std.ascii.eqlIgnoreCase(unit, "ex") or std.ascii.eqlIgnoreCase(unit, "ch")) return font / 2;
    for (unit) |c| if (!std.ascii.isAlphabetic(c)) return error.InvalidSvg;
    return error.UnsupportedSvg; // vw, vh, vmin and friends
}

pub fn parseLength(raw: []const u8, ref: f64, font: f64, list: bool) Error!f64 {
    var rest = trim(raw);
    const value = try svg_path.number(&rest);
    var end: usize = 0;
    while (end < rest.len and (std.ascii.isAlphabetic(rest[end]) or rest[end] == '%')) end += 1;
    const factor = try unitFactor(rest[0..end], ref, font);
    if (!list and trim(rest[end..]).len != 0) return error.InvalidSvg;
    const out = value * factor;
    if (!std.math.isFinite(out) or @abs(out) > 1e9) return error.SvgTooLarge;
    return out;
}

pub fn parseTransform(raw: []const u8, viewport: [2]f64, font: f64) Error!svg_path.Matrix {
    var rest = raw;
    const Matrix = svg_path.Matrix;
    var out: Matrix = .{};
    while (true) {
        rest = std.mem.trimStart(u8, rest, " \t\r\n,");
        if (rest.len == 0) return out;
        var end: usize = 0;
        while (end < rest.len and std.ascii.isAlphabetic(rest[end])) end += 1;
        const name = rest[0..end];
        rest = std.mem.trimStart(u8, rest[end..], " \t\r\n");
        if (rest.len == 0 or rest[0] != '(') return error.InvalidSvg;
        rest = rest[1..];
        const Arg = struct { v: f64, unit: []const u8 };
        var args: [6]Arg = undefined;
        var n: usize = 0;
        while (true) {
            rest = std.mem.trimStart(u8, rest, " \t\r\n");
            if (rest.len > 0 and rest[0] == ')') {
                rest = rest[1..];
                break;
            }
            if (n >= 6) return error.InvalidSvg;
            const v = try svg_path.number(&rest);
            var u: usize = 0;
            while (u < rest.len and (std.ascii.isAlphabetic(rest[u]) or rest[u] == '%')) u += 1;
            args[n] = .{ .v = v, .unit = rest[0..u] };
            rest = rest[u..];
            n += 1;
        }
        const len = struct {
            fn at(a: Arg, ref: f64, f: f64) Error!f64 {
                return a.v * try unitFactor(a.unit, ref, f);
            }
            fn plain(a: Arg) Error!f64 {
                if (std.mem.eql(u8, a.unit, "%")) return a.v / 100;
                if (a.unit.len != 0) return error.InvalidSvg;
                return a.v;
            }
            fn angle(a: Arg) Error!f64 {
                if (a.unit.len == 0 or std.ascii.eqlIgnoreCase(a.unit, "deg")) return a.v * std.math.pi / 180;
                if (std.ascii.eqlIgnoreCase(a.unit, "rad")) return a.v;
                if (std.ascii.eqlIgnoreCase(a.unit, "grad")) return a.v * std.math.pi / 200;
                if (std.ascii.eqlIgnoreCase(a.unit, "turn")) return a.v * 2 * std.math.pi;
                return error.InvalidSvg;
            }
        };
        const m: Matrix = if (std.mem.eql(u8, name, "matrix") and n == 6) .{
            .a = try len.plain(args[0]),
            .b = try len.plain(args[1]),
            .c = try len.plain(args[2]),
            .d = try len.plain(args[3]),
            .e = try len.plain(args[4]),
            .f = try len.plain(args[5]),
        } else if (std.mem.eql(u8, name, "translate") and (n == 1 or n == 2)) .{
            .e = try len.at(args[0], viewport[0], font),
            .f = if (n == 2) try len.at(args[1], viewport[1], font) else 0,
        } else if (std.mem.eql(u8, name, "translateX") and n == 1) .{
            .e = try len.at(args[0], viewport[0], font),
        } else if (std.mem.eql(u8, name, "translateY") and n == 1) .{
            .f = try len.at(args[0], viewport[1], font),
        } else if (std.mem.eql(u8, name, "scale") and (n == 1 or n == 2)) .{
            .a = try len.plain(args[0]),
            .d = if (n == 2) try len.plain(args[1]) else try len.plain(args[0]),
        } else if (std.mem.eql(u8, name, "scaleX") and n == 1) .{ .a = try len.plain(args[0]) } else if (std.mem.eql(u8, name, "scaleY") and n == 1) .{ .d = try len.plain(args[0]) } else if (std.mem.eql(u8, name, "rotate") and (n == 1 or n == 3)) blk: {
            const t = try len.angle(args[0]);
            const rot: Matrix = .{ .a = @cos(t), .b = @sin(t), .c = -@sin(t), .d = @cos(t) };
            if (n == 1) break :blk rot;
            const cx = try len.at(args[1], viewport[0], font);
            const cy = try len.at(args[2], viewport[1], font);
            break :blk (Matrix{ .e = cx, .f = cy }).mul(rot).mul(.{ .e = -cx, .f = -cy });
        } else if (std.mem.eql(u8, name, "skewX") and n == 1) .{ .c = @tan(try len.angle(args[0])) } else if (std.mem.eql(u8, name, "skewY") and n == 1) .{ .b = @tan(try len.angle(args[0])) } else return error.InvalidSvg;
        if (!m.finite()) return error.InvalidSvg;
        out = out.mul(m);
    }
}

/// Inherited presentation state. `opacity` already includes every
/// ancestor's opacity, since a group's opacity compounds rather than
/// inheriting; multiply it by `fill_opacity`/`stroke_opacity` and the
/// matching `*_alpha` (the alpha of an rgba()/8-digit-hex color, kept
/// apart so a child's new color doesn't keep a parent's translucency).
pub const Paint = struct {
    color: [3]u8 = .{ 0, 0, 0 },
    fill: ?[3]u8 = .{ 0, 0, 0 },
    stroke: ?[3]u8 = null,
    stroke_width: f64 = 1,
    opacity: f64 = 1,
    fill_opacity: f64 = 1,
    stroke_opacity: f64 = 1,
    evenodd: bool = false,
    hidden: bool = false,
    color_alpha: f64 = 1,
    fill_alpha: f64 = 1,
    stroke_alpha: f64 = 1,
    /// An ancestor (or this element) had `display:none`, which no
    /// descendant can undo — unlike `visibility:hidden`.
    display_none: bool = false,
    /// This element's own opacity, for a child's `opacity:inherit`.
    element_opacity: f64 = 1,
    /// The id of a gradient or pattern. `fill` and `stroke` then hold only
    /// the fallback for a reference that leads nowhere.
    fill_ref: ?[]const u8 = null,
    stroke_ref: ?[]const u8 = null,
    /// What `context-fill` and `context-stroke` mean inside a marker or a
    /// `<use>`: the paint of whatever brought it here.
    context: [2]Source = @splat(.{}),

    pub const Source = struct { color: ?[3]u8 = null, alpha: f64 = 1, ref: ?[]const u8 = null };

    pub fn inherit(self: Paint, tag: Tag, about: Context) Error!Paint {
        var out = self;
        out.element_opacity = 1;

        // `color` first: currentColor means this element's color,
        // whatever order the declarations came in.
        if (tag.property("color")) |raw| {
            const v = trim(raw);
            if (try wide(v)) |w| {
                if (w == .initial) {
                    out.color = .{ 0, 0, 0 };
                    out.color_alpha = 1;
                }
            } else if (!std.ascii.eqlIgnoreCase(v, "currentColor")) {
                const c = try parseColor(v);
                out.color = c.rgb;
                out.color_alpha = c.alpha;
            }
        }
        const current = Color{ .rgb = out.color, .alpha = out.color_alpha };
        if (tag.property("fill")) |raw|
            try out.applyPaint(raw, current, .fill);
        if (tag.property("stroke")) |raw|
            try out.applyPaint(raw, current, .stroke);
        if (tag.property("stroke-width")) |raw| {
            const v = trim(raw);
            if (try wide(v)) |w| {
                if (w == .initial) out.stroke_width = 1;
            } else {
                out.stroke_width = try parseLength(v, about.ref, about.font, false);
                if (out.stroke_width < 0) return error.InvalidSvg;
            }
        }
        if (tag.property("fill-opacity")) |raw| try applyAlpha(raw, &out.fill_opacity);
        if (tag.property("stroke-opacity")) |raw| try applyAlpha(raw, &out.stroke_opacity);
        if (tag.property("opacity")) |raw| {
            const v = trim(raw);
            const own = if (try wide(v)) |w| switch (w) {
                .inherit => self.element_opacity,
                .initial, .unset => 1,
            } else try parseAlpha(v);
            out.element_opacity = own;
            out.opacity = self.opacity * own;
        }
        if (tag.property("fill-rule")) |raw| {
            const v = trim(raw);
            if (try wide(v)) |w| {
                if (w == .initial) out.evenodd = false;
            } else if (std.ascii.eqlIgnoreCase(v, "nonzero")) {
                out.evenodd = false;
            } else if (std.ascii.eqlIgnoreCase(v, "evenodd")) {
                out.evenodd = true;
            } else return error.InvalidSvg;
        }
        if (tag.property("display")) |raw| {
            const v = trim(raw);
            if (try wide(v) == null) {
                if (!isIdentifier(v)) return error.InvalidSvg;
                if (std.ascii.eqlIgnoreCase(v, "none")) {
                    out.display_none = true;
                    out.hidden = true;
                }
                // Any other display leaves an ancestor's none in force.
            }
        }
        if (tag.property("visibility")) |raw| {
            const v = trim(raw);
            if (try wide(v)) |w| {
                if (w == .initial) out.hidden = out.display_none;
            } else if (std.ascii.eqlIgnoreCase(v, "visible")) {
                out.hidden = out.display_none;
            } else if (std.ascii.eqlIgnoreCase(v, "hidden") or std.ascii.eqlIgnoreCase(v, "collapse")) {
                out.hidden = true;
            } else return error.InvalidSvg;
        }
        return out;
    }

    /// Give a child content that stands in for this element's paint.
    pub fn sources(self: Paint) [2]Source {
        return .{
            .{ .color = self.fill, .alpha = self.fill_alpha, .ref = self.fill_ref },
            .{ .color = self.stroke, .alpha = self.stroke_alpha, .ref = self.stroke_ref },
        };
    }

    fn applyPaint(self: *Paint, raw: []const u8, current: Color, which: enum { fill, stroke }) Error!void {
        var v = trim(raw);
        var out: Source = .{};
        if (try wide(v)) |w| {
            if (w != .initial) return;
            if (which == .fill) out.color = .{ 0, 0, 0 };
        } else if (std.ascii.eqlIgnoreCase(v, "context-fill")) {
            out = self.context[0];
        } else if (std.ascii.eqlIgnoreCase(v, "context-stroke")) {
            out = self.context[1];
        } else {
            if (try parseUrl(v)) |url| {
                out.ref = url.id;
                v = if (url.rest.len > 0) url.rest else "none";
            }
            if (!std.ascii.eqlIgnoreCase(v, "none")) {
                const c = if (std.ascii.eqlIgnoreCase(v, "currentColor")) current else try parseColor(v);
                out.color = c.rgb;
                out.alpha = c.alpha;
            }
        }
        switch (which) {
            .fill => {
                self.fill = out.color;
                self.fill_alpha = out.alpha;
                self.fill_ref = out.ref;
            },
            .stroke => {
                self.stroke = out.color;
                self.stroke_alpha = out.alpha;
                self.stroke_ref = out.ref;
            },
        }
    }
};

const Wide = enum { inherit, initial, unset };

fn wide(v: []const u8) Error!?Wide {
    if (std.ascii.eqlIgnoreCase(v, "inherit")) return .inherit;
    if (std.ascii.eqlIgnoreCase(v, "initial")) return .initial;
    if (std.ascii.eqlIgnoreCase(v, "unset")) return .unset;
    if (std.ascii.eqlIgnoreCase(v, "revert") or std.ascii.eqlIgnoreCase(v, "revert-layer"))
        return error.UnsupportedSvg;
    return null;
}

fn isIdentifier(v: []const u8) bool {
    if (v.len == 0) return false;
    for (v) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c >= 0x80)) return false;
    }
    return true;
}

fn applyAlpha(raw: []const u8, target: *f64) Error!void {
    const v = trim(raw);
    if (try wide(v)) |w| {
        if (w == .initial) target.* = 1;
        return;
    }
    target.* = try parseAlpha(v);
}

/// End of the number at the start of `s`, if there is one. An `e` only
/// starts an exponent when digits follow, so `1em` keeps its unit.
fn numberEnd(s: []const u8) ?usize {
    var i: usize = 0;
    if (i < s.len and (s[i] == '+' or s[i] == '-')) i += 1;
    var digits: usize = 0;
    while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) digits += 1;
    if (i < s.len and s[i] == '.') {
        i += 1;
        while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) digits += 1;
    }
    if (digits == 0) return null;
    if (i < s.len and (s[i] == 'e' or s[i] == 'E')) {
        var j = i + 1;
        if (j < s.len and (s[j] == '+' or s[j] == '-')) j += 1;
        if (j < s.len and std.ascii.isDigit(s[j])) {
            i = j;
            while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
        }
    }
    return i;
}

fn parseNumber(s: []const u8) Error!f64 {
    if (numberEnd(s) != s.len) return error.InvalidSvg;
    const v = std.fmt.parseFloat(f64, s) catch return error.InvalidSvg;
    if (!std.math.isFinite(v) or @abs(v) > max_magnitude) return error.SvgTooLarge;
    return v;
}

pub fn parseAlpha(s: []const u8) Error!f64 {
    const v = if (std.mem.endsWith(u8, s, "%"))
        (try parseNumber(s[0 .. s.len - 1])) / 100
    else
        try parseNumber(s);
    return std.math.clamp(v, 0, 1);
}

pub const Color = struct { rgb: [3]u8, alpha: f64 = 1 };

pub fn parseColor(v: []const u8) Error!Color {
    if (v.len == 0) return error.InvalidSvg;
    if (v[0] == '#') return parseHex(v[1..]);
    if (std.mem.indexOfScalar(u8, v, '(')) |open| {
        const name = v[0..open];
        const rgb = std.ascii.eqlIgnoreCase(name, "rgb") or std.ascii.eqlIgnoreCase(name, "rgba");
        const hsl = std.ascii.eqlIgnoreCase(name, "hsl") or std.ascii.eqlIgnoreCase(name, "hsla");
        if (!rgb and !hsl) return error.UnsupportedSvg; // url(), var(), calc(), oklch(), …
        if (!std.mem.endsWith(u8, v, ")")) return error.InvalidSvg;
        const args = try colorArgs(v[open + 1 .. v.len - 1]);
        const alpha = if (args.count == 4) try parseAlpha(args.items[3]) else 1;
        if (rgb) {
            var channels: [3]u8 = undefined;
            for (0..3) |k| channels[k] = try channel(args.items[k]);
            return .{ .rgb = channels, .alpha = alpha };
        }
        return .{ .rgb = try hslToRgb(args.items[0], args.items[1], args.items[2]), .alpha = alpha };
    }
    if (std.ascii.eqlIgnoreCase(v, "transparent")) return .{ .rgb = .{ 0, 0, 0 }, .alpha = 0 };
    if (std.ascii.eqlIgnoreCase(v, "context-fill") or std.ascii.eqlIgnoreCase(v, "context-stroke"))
        return error.UnsupportedSvg;
    for (named_colors) |entry| {
        if (std.ascii.eqlIgnoreCase(v, entry[0]))
            return .{ .rgb = .{ @intCast(entry[1] >> 16), @truncate(entry[1] >> 8), @truncate(entry[1]) } };
    }
    return error.InvalidSvg;
}

fn parseHex(digits: []const u8) Error!Color {
    var nibbles: [8]u8 = undefined;
    if (digits.len != 3 and digits.len != 4 and digits.len != 6 and digits.len != 8)
        return error.InvalidSvg;
    for (digits, 0..) |c, i| nibbles[i] = std.fmt.charToDigit(c, 16) catch return error.InvalidSvg;
    var bytes = [4]u8{ 0, 0, 0, 255 };
    if (digits.len <= 4) {
        for (0..digits.len) |i| bytes[i] = nibbles[i] * 17;
    } else {
        for (0..digits.len / 2) |i| bytes[i] = nibbles[2 * i] * 16 + nibbles[2 * i + 1];
    }
    return .{ .rgb = bytes[0..3].*, .alpha = @as(f64, @floatFromInt(bytes[3])) / 255 };
}

const Args = struct { items: [4][]const u8, count: usize };

/// Legacy `rgb(1, 2, 3)` and modern `rgb(1 2 3 / 50%)` alike. Nested
/// functions (calc, var) are recognized but unsupported.
fn colorArgs(s: []const u8) Error!Args {
    if (std.mem.indexOfAny(u8, s, "()") != null) return error.UnsupportedSvg;
    var args = Args{ .items = undefined, .count = 0 };
    if (std.mem.indexOfScalar(u8, s, ',') != null) {
        if (std.mem.indexOfScalar(u8, s, '/') != null) return error.InvalidSvg;
        var parts = std.mem.splitScalar(u8, s, ',');
        while (parts.next()) |part| {
            if (args.count == 4) return error.InvalidSvg;
            args.items[args.count] = trim(part);
            if (args.items[args.count].len == 0) return error.InvalidSvg;
            args.count += 1;
        }
    } else {
        var main = s;
        var alpha: ?[]const u8 = null;
        if (std.mem.indexOfScalar(u8, s, '/')) |slash| {
            if (std.mem.indexOfScalar(u8, s[slash + 1 ..], '/') != null) return error.InvalidSvg;
            main = s[0..slash];
            alpha = trim(s[slash + 1 ..]);
            if (alpha.?.len == 0 or std.mem.indexOfAny(u8, alpha.?, " \t\r\n") != null)
                return error.InvalidSvg;
        }
        var tokens = std.mem.tokenizeAny(u8, main, " \t\r\n");
        while (tokens.next()) |tok| {
            if (args.count == 3) return error.InvalidSvg;
            args.items[args.count] = tok;
            args.count += 1;
        }
        if (alpha) |a| {
            args.items[3] = a;
            args.count += 1;
        }
    }
    if (args.count != 3 and args.count != 4) return error.InvalidSvg;
    return args;
}

fn channel(s: []const u8) Error!u8 {
    const v = if (std.mem.endsWith(u8, s, "%"))
        (try parseNumber(s[0 .. s.len - 1])) * 255 / 100
    else
        try parseNumber(s);
    return @intFromFloat(@round(std.math.clamp(v, 0, 255)));
}

fn hslToRgb(hue: []const u8, sat: []const u8, light: []const u8) Error![3]u8 {
    const end = numberEnd(hue) orelse return error.InvalidSvg;
    var h = try parseNumber(hue[0..end]);
    const unit = hue[end..];
    if (unit.len == 0 or std.ascii.eqlIgnoreCase(unit, "deg")) {} else if (std.ascii.eqlIgnoreCase(unit, "turn")) {
        h *= 360;
    } else if (std.ascii.eqlIgnoreCase(unit, "rad")) {
        h *= 180.0 / std.math.pi;
    } else if (std.ascii.eqlIgnoreCase(unit, "grad")) {
        h *= 0.9;
    } else return error.InvalidSvg;
    if (!std.mem.endsWith(u8, sat, "%") or !std.mem.endsWith(u8, light, "%")) return error.InvalidSvg;
    const s = std.math.clamp((try parseNumber(sat[0 .. sat.len - 1])) / 100, 0, 1);
    const l = std.math.clamp((try parseNumber(light[0 .. light.len - 1])) / 100, 0, 1);
    const q = if (l < 0.5) l * (1 + s) else l + s - l * s;
    const p = 2 * l - q;
    const turn = @mod(h, 360) / 360;
    var rgb: [3]u8 = undefined;
    const offsets = [3]f64{ 1.0 / 3.0, 0, -1.0 / 3.0 };
    for (offsets, 0..) |offset, i| {
        var t = turn + offset;
        t -= @floor(t);
        const v = if (t < 1.0 / 6.0)
            p + (q - p) * 6 * t
        else if (t < 0.5)
            q
        else if (t < 2.0 / 3.0)
            p + (q - p) * (2.0 / 3.0 - t) * 6
        else
            p;
        rgb[i] = @intFromFloat(@round(std.math.clamp(v, 0, 1) * 255));
    }
    return rgb;
}

const named_colors = [_]struct { []const u8, u24 }{
    .{ "aliceblue", 0xf0f8ff },       .{ "antiquewhite", 0xfaebd7 },      .{ "aqua", 0x00ffff },                 .{ "aquamarine", 0x7fffd4 },
    .{ "azure", 0xf0ffff },           .{ "beige", 0xf5f5dc },             .{ "bisque", 0xffe4c4 },               .{ "black", 0x000000 },
    .{ "blanchedalmond", 0xffebcd },  .{ "blue", 0x0000ff },              .{ "blueviolet", 0x8a2be2 },           .{ "brown", 0xa52a2a },
    .{ "burlywood", 0xdeb887 },       .{ "cadetblue", 0x5f9ea0 },         .{ "chartreuse", 0x7fff00 },           .{ "chocolate", 0xd2691e },
    .{ "coral", 0xff7f50 },           .{ "cornflowerblue", 0x6495ed },    .{ "cornsilk", 0xfff8dc },             .{ "crimson", 0xdc143c },
    .{ "cyan", 0x00ffff },            .{ "darkblue", 0x00008b },          .{ "darkcyan", 0x008b8b },             .{ "darkgoldenrod", 0xb8860b },
    .{ "darkgray", 0xa9a9a9 },        .{ "darkgrey", 0xa9a9a9 },          .{ "darkgreen", 0x006400 },            .{ "darkkhaki", 0xbdb76b },
    .{ "darkmagenta", 0x8b008b },     .{ "darkolivegreen", 0x556b2f },    .{ "darkorange", 0xff8c00 },           .{ "darkorchid", 0x9932cc },
    .{ "darkred", 0x8b0000 },         .{ "darksalmon", 0xe9967a },        .{ "darkseagreen", 0x8fbc8f },         .{ "darkslateblue", 0x483d8b },
    .{ "darkslategray", 0x2f4f4f },   .{ "darkslategrey", 0x2f4f4f },     .{ "darkturquoise", 0x00ced1 },        .{ "darkviolet", 0x9400d3 },
    .{ "deeppink", 0xff1493 },        .{ "deepskyblue", 0x00bfff },       .{ "dimgray", 0x696969 },              .{ "dimgrey", 0x696969 },
    .{ "dodgerblue", 0x1e90ff },      .{ "firebrick", 0xb22222 },         .{ "floralwhite", 0xfffaf0 },          .{ "forestgreen", 0x228b22 },
    .{ "fuchsia", 0xff00ff },         .{ "gainsboro", 0xdcdcdc },         .{ "ghostwhite", 0xf8f8ff },           .{ "gold", 0xffd700 },
    .{ "goldenrod", 0xdaa520 },       .{ "gray", 0x808080 },              .{ "grey", 0x808080 },                 .{ "green", 0x008000 },
    .{ "greenyellow", 0xadff2f },     .{ "honeydew", 0xf0fff0 },          .{ "hotpink", 0xff69b4 },              .{ "indianred", 0xcd5c5c },
    .{ "indigo", 0x4b0082 },          .{ "ivory", 0xfffff0 },             .{ "khaki", 0xf0e68c },                .{ "lavender", 0xe6e6fa },
    .{ "lavenderblush", 0xfff0f5 },   .{ "lawngreen", 0x7cfc00 },         .{ "lemonchiffon", 0xfffacd },         .{ "lightblue", 0xadd8e6 },
    .{ "lightcoral", 0xf08080 },      .{ "lightcyan", 0xe0ffff },         .{ "lightgoldenrodyellow", 0xfafad2 }, .{ "lightgray", 0xd3d3d3 },
    .{ "lightgrey", 0xd3d3d3 },       .{ "lightgreen", 0x90ee90 },        .{ "lightpink", 0xffb6c1 },            .{ "lightsalmon", 0xffa07a },
    .{ "lightseagreen", 0x20b2aa },   .{ "lightskyblue", 0x87cefa },      .{ "lightslategray", 0x778899 },       .{ "lightslategrey", 0x778899 },
    .{ "lightsteelblue", 0xb0c4de },  .{ "lightyellow", 0xffffe0 },       .{ "lime", 0x00ff00 },                 .{ "limegreen", 0x32cd32 },
    .{ "linen", 0xfaf0e6 },           .{ "magenta", 0xff00ff },           .{ "maroon", 0x800000 },               .{ "mediumaquamarine", 0x66cdaa },
    .{ "mediumblue", 0x0000cd },      .{ "mediumorchid", 0xba55d3 },      .{ "mediumpurple", 0x9370db },         .{ "mediumseagreen", 0x3cb371 },
    .{ "mediumslateblue", 0x7b68ee }, .{ "mediumspringgreen", 0x00fa9a }, .{ "mediumturquoise", 0x48d1cc },      .{ "mediumvioletred", 0xc71585 },
    .{ "midnightblue", 0x191970 },    .{ "mintcream", 0xf5fffa },         .{ "mistyrose", 0xffe4e1 },            .{ "moccasin", 0xffe4b5 },
    .{ "navajowhite", 0xffdead },     .{ "navy", 0x000080 },              .{ "oldlace", 0xfdf5e6 },              .{ "olive", 0x808000 },
    .{ "olivedrab", 0x6b8e23 },       .{ "orange", 0xffa500 },            .{ "orangered", 0xff4500 },            .{ "orchid", 0xda70d6 },
    .{ "palegoldenrod", 0xeee8aa },   .{ "palegreen", 0x98fb98 },         .{ "paleturquoise", 0xafeeee },        .{ "palevioletred", 0xdb7093 },
    .{ "papayawhip", 0xffefd5 },      .{ "peachpuff", 0xffdab9 },         .{ "peru", 0xcd853f },                 .{ "pink", 0xffc0cb },
    .{ "plum", 0xdda0dd },            .{ "powderblue", 0xb0e0e6 },        .{ "purple", 0x800080 },               .{ "rebeccapurple", 0x663399 },
    .{ "red", 0xff0000 },             .{ "rosybrown", 0xbc8f8f },         .{ "royalblue", 0x4169e1 },            .{ "saddlebrown", 0x8b4513 },
    .{ "salmon", 0xfa8072 },          .{ "sandybrown", 0xf4a460 },        .{ "seagreen", 0x2e8b57 },             .{ "seashell", 0xfff5ee },
    .{ "sienna", 0xa0522d },          .{ "silver", 0xc0c0c0 },            .{ "skyblue", 0x87ceeb },              .{ "slateblue", 0x6a5acd },
    .{ "slategray", 0x708090 },       .{ "slategrey", 0x708090 },         .{ "snow", 0xfffafa },                 .{ "springgreen", 0x00ff7f },
    .{ "steelblue", 0x4682b4 },       .{ "tan", 0xd2b48c },               .{ "teal", 0x008080 },                 .{ "thistle", 0xd8bfd8 },
    .{ "tomato", 0xff6347 },          .{ "turquoise", 0x40e0d0 },         .{ "violet", 0xee82ee },               .{ "wheat", 0xf5deb3 },
    .{ "white", 0xffffff },           .{ "whitesmoke", 0xf5f5f5 },        .{ "yellow", 0xffff00 },               .{ "yellowgreen", 0x9acd32 },
};

fn tagOf(s: []const u8) !Tag {
    var r = Reader{ .rest = s };
    return (try r.next()).?;
}

test "stream skips prolog, comments, and instructions, keeping text" {
    var r = Reader{ .rest = "\xef\xbb\xbf<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n" ++
        "<!-- export --><!DOCTYPE svg PUBLIC \"-//W3C//DTD SVG 1.1//EN\" \"http://www.w3.org/Graphics/SVG/1.1/DTD/svg11.dtd\"><?generator tool?><svg xmlns:xlink='urn:x' viewBox=\"0 0 8 8\">" ++
        "<text> Hi &amp; &#x1F600;</text><text><![CDATA[a<b]]></text><path d=\"M0 0\"/></svg>\n" };
    const svg = (try r.next()).?;
    try std.testing.expectEqualStrings("svg", svg.name);
    try std.testing.expectEqual(.open, svg.kind);
    try std.testing.expectEqualStrings("urn:x", svg.get("xmlns:xlink").?);
    try std.testing.expect(svg.get("ViewBox") == null);
    _ = (try r.next()).?; // text open
    const close = (try r.next()).?;
    try std.testing.expectEqual(.close, close.kind);
    try std.testing.expectEqualStrings(" Hi &amp; &#x1F600;", close.text);
    _ = (try r.next()).?; // text open
    try std.testing.expectEqualStrings("a<b", (try r.next()).?.text);
    const path = (try r.next()).?;
    try std.testing.expectEqual(.empty, path.kind);
    try std.testing.expectEqualStrings("M0 0", path.get("d").?);
    _ = (try r.next()).?;
    try std.testing.expect((try r.next()) == null);
}

test "stream rejects externals, bad syntax, and unbounded input" {
    const cases = [_]struct { []const u8, Error }{
        .{ "<!DOCTYPE svg [<!ENTITY x SYSTEM \"file:///etc/passwd\">]><svg/>", error.UnsupportedSvg },
        .{ "<!DOCTYPE svg><!DOCTYPE svg><svg/>", error.InvalidSvg },
        .{ "<svg/><!DOCTYPE svg>", error.InvalidSvg },
        .{ "<?xml-stylesheet href=\"x.css\"?><svg/>", error.UnsupportedSvg },
        .{ "<?xml version=\"1.0\" encoding=\"ISO-8859-1\"?><svg a=\"é\"/>", error.UnsupportedSvg },
        .{ "<svg>&nbsp;</svg>", error.InvalidSvg },
        .{ "<svg>&#0;</svg>", error.InvalidSvg },
        .{ "<svg>&#xD800;</svg>", error.InvalidSvg },
        .{ "<svg width=8/>", error.InvalidSvg },
        .{ "<svg width=\"8\" width=\"9\"/>", error.InvalidSvg },
        .{ "<svg width=\"8\"height=\"8\"/>", error.InvalidSvg },
        .{ "<svg width=\"<8\"/>", error.InvalidSvg },
        .{ "<svg width=\"8></svg>", error.InvalidSvg },
        .{ "<!-- a -- b --><svg/>", error.InvalidSvg },
        .{ "</svg junk>", error.InvalidSvg },
        .{ "<?xml version=\"1.0\"?><?xml version=\"1.0\"?><svg/>", error.InvalidSvg },
        .{ "<svg/> trailing", error.InvalidSvg },
        .{ "junk<svg/>", error.InvalidSvg },
        .{ "<?xml encoding=\"UTF-8\"?><svg/>", error.InvalidSvg },
        .{ "<svg \xff/>", error.InvalidSvg },
        .{ "<text>a<!--x-->b</text>", error.UnsupportedSvg },
    };
    for (cases) |case| {
        var r = Reader{ .rest = case[0] };
        var result: Error!?Tag = null;
        while (true) {
            result = r.next();
            if (result) |maybe| {
                if (maybe == null) break;
            } else |_| break;
        }
        try std.testing.expectError(case[1], result);
    }
    var r = Reader{ .rest = "<a/>", .tags = max_tags, .started = true };
    try std.testing.expectError(error.SvgTooLarge, r.next());
}

test "inline style wins, important wins more, debris is dropped" {
    const tag = try tagOf("<rect fill=\"red\" stroke=\"blue\" style=\"/*c*/ fill: green !important /*keep*/; " ++
        "junk; FILL: yellow; background: url(data:image/png;base64,AAA;BBB); " ++
        "font-family: 'A;B'; stroke-width : 2 ; opacity:; stroke:\" />");
    try std.testing.expectEqualStrings("green", tag.property("fill").?);
    try std.testing.expectEqualStrings("2", tag.property("stroke-width").?);
    try std.testing.expectEqualStrings("blue", tag.property("stroke").?); // empty declaration dropped
    try std.testing.expect(tag.property("opacity") == null);
    const plain = try tagOf("<rect fill=\"red\" style=\"fill:green;fill:gold\"/>");
    try std.testing.expectEqualStrings("gold", plain.property("fill").?);
}

test "paint inherits, compounds opacity, and resolves currentColor late" {
    const group = try (Paint{}).inherit(try tagOf(
        "<g color=\"steelblue\" opacity=\"0.5\" stroke=\"#12345678\" stroke-width=\"0.5pt\" fill-rule=\"evenodd\">",
    ), .{});
    try std.testing.expect(group.evenodd);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5 * 96.0 / 72.0), group.stroke_width, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0x78) / 255, group.stroke_alpha, 1e-9);

    const child = try group.inherit(try tagOf("<rect fill=\"currentColor\" opacity=\"50%\"/>"), .{});
    try std.testing.expectEqual([3]u8{ 0x46, 0x82, 0xb4 }, child.fill.?);
    try std.testing.expectEqual(@as(f64, 0.25), child.opacity);
    // A color declared alongside wins for currentColor, in any order;
    // a fresh color also sheds the inherited translucency.
    const recolored = try group.inherit(try tagOf("<rect style=\"stroke:currentColor;color:rgb(1 2 3)\" />"), .{});
    try std.testing.expectEqual([3]u8{ 1, 2, 3 }, recolored.stroke.?);
    try std.testing.expectEqual(@as(f64, 1), recolored.stroke_alpha);
    const reset = try group.inherit(try tagOf("<rect fill=\"none\" stroke=\"initial\" fill-rule=\"initial\"/>"), .{});
    try std.testing.expect(reset.fill == null and reset.stroke == null and !reset.evenodd);
}

test "colors, lengths, and their failure modes" {
    try std.testing.expectEqual([3]u8{ 0xaa, 0xbb, 0xcc }, (try parseColor("#abc")).rgb);
    try std.testing.expectApproxEqAbs(@as(f64, 0xdd) / 255, (try parseColor("#abcD")).alpha, 1e-9);
    try std.testing.expectEqual([3]u8{ 255, 0, 128 }, (try parseColor("rgb( 300 ,-5, 50% )")).rgb);
    try std.testing.expectEqual(@as(f64, 0.25), (try parseColor("rgba(1 2 3 / 25%)")).alpha);
    try std.testing.expectEqual([3]u8{ 0, 128, 0 }, (try parseColor("hsl(120, 100%, 25%)")).rgb);
    try std.testing.expectEqual([3]u8{ 0, 128, 0 }, (try parseColor("GREEN")).rgb);
    try std.testing.expectEqual(@as(f64, 0), (try parseColor("transparent")).alpha);
    try std.testing.expectEqual(@as(f64, 96), try parseLength("1in", 0, 16, false));
    try std.testing.expectEqual(@as(f64, 2), try parseLength("2.0PX", 0, 16, false));
    try std.testing.expectEqual(@as(f64, 20), try parseLength("2em", 0, 10, false));
    try std.testing.expectEqual(@as(f64, 5), try parseLength("10%", 50, 16, false));
    try std.testing.expectError(error.UnsupportedSvg, parseColor("url(#gradient) red"));
    try std.testing.expectError(error.UnsupportedSvg, parseColor("var(--c)"));
    try std.testing.expectError(error.UnsupportedSvg, parseColor("rgb(calc(1) 2 3)"));
    try std.testing.expectError(error.UnsupportedSvg, parseLength("2vw", 0, 16, false));
    try std.testing.expectError(error.InvalidSvg, (Paint{}).inherit(try tagOf("<g stroke-width=\"-1\"/>"), .{}));
    try std.testing.expectError(error.InvalidSvg, parseColor("#ab"));
    try std.testing.expectError(error.InvalidSvg, parseColor("banana"));
    try std.testing.expectError(error.InvalidSvg, parseNumber("inf"));
    try std.testing.expectError(error.SvgTooLarge, parseNumber("1e10"));
    try std.testing.expectError(error.SvgTooLarge, parseNumber("1e999"));
    try std.testing.expectEqual(@as(f64, 1), try parseAlpha("2")); // CSS clamps
}

test "display none is final, visibility can come back" {
    const gone = try (Paint{}).inherit(try tagOf("<g style=\"display:none\">"), .{});
    const still = try gone.inherit(try tagOf("<rect display=\"inline\" visibility=\"visible\"/>"), .{});
    try std.testing.expect(still.hidden);
    const unseen = try (Paint{}).inherit(try tagOf("<g visibility=\"hidden\">"), .{});
    try std.testing.expect(unseen.hidden);
    try std.testing.expect(!(try unseen.inherit(try tagOf("<rect visibility=\"visible\"/>"), .{})).hidden);
}

test "paint references keep their id and fallback" {
    const plain = try (Paint{}).inherit(try tagOf("<rect fill=\"url( '#g' )\" stroke=\"url(#h) red\"/>"), .{});
    try std.testing.expectEqualStrings("g", plain.fill_ref.?);
    try std.testing.expect(plain.fill == null);
    try std.testing.expectEqualStrings("h", plain.stroke_ref.?);
    try std.testing.expectEqual([3]u8{ 255, 0, 0 }, plain.stroke.?);
    // A fresh colour sheds an inherited reference.
    try std.testing.expect((try plain.inherit(try tagOf("<rect fill=\"blue\"/>"), .{})).fill_ref == null);
    try std.testing.expectError(error.UnsupportedSvg, (Paint{}).inherit(try tagOf("<rect fill=\"url(other.svg#g)\"/>"), .{}));
}

test "internal entities expand within bounds and never reach outside" {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    const plain = "<!DOCTYPE svg PUBLIC \"[\" \"x\"><svg/>";
    try std.testing.expectEqual(plain.ptr, (try expand(gpa, &out, plain)).ptr);
    try std.testing.expectEqualStrings(
        "<?xml version=\"1.0\"?><!DOCTYPE svg><svg a=\"xAy\"><!--&b;-->&amp;A</svg>",
        try expand(gpa, &out, "<?xml version=\"1.0\"?><!DOCTYPE svg [<!-- ] --><!ENTITY a \"A\"><!ATTLIST svg b CDATA \">\">" ++
            "<!ENTITY b 'x&a;y'>]><svg a=\"&b;\"><!--&b;-->&amp;&a;</svg>"),
    );
    const bad = [_]struct { []const u8, Error }{
        .{ "<!DOCTYPE svg [<!ENTITY x SYSTEM \"file:///etc/passwd\">]><svg/>", error.UnsupportedSvg },
        .{ "<!DOCTYPE svg [<!ENTITY % x \"y\">]><svg/>", error.UnsupportedSvg },
        .{ "<!DOCTYPE svg [<!ENTITY x \"y\"", error.InvalidSvg },
        .{ "<!DOCTYPE svg [", error.InvalidSvg },
        .{ "<!DOCTYPE svg [<!ELEMENT a", error.InvalidSvg },
    };
    for (bad) |case| try std.testing.expectError(case[1], expand(gpa, &out, case[0]));

    // A billion laughs stops at the first bound; a cycle stays unresolved.
    var bomb: std.Io.Writer.Allocating = .init(gpa);
    defer bomb.deinit();
    try bomb.writer.writeAll("<!DOCTYPE svg [<!ENTITY a0 \"ha\">");
    for (1..30) |i| try bomb.writer.print("<!ENTITY a{d} \"&a{d};&a{d};&a{d};\">", .{ i, i - 1, i - 1, i - 1 });
    try bomb.writer.writeAll("]><svg>&a29;</svg>");
    try std.testing.expectError(error.SvgTooLarge, expand(gpa, &out, bomb.written()));
    var doc: Document = .{};
    defer doc.deinit(gpa);
    try std.testing.expectError(error.InvalidSvg, doc.parse(gpa, "<!DOCTYPE svg [<!ENTITY a \"&b;\"><!ENTITY b \"&a;\">]><svg><text>&b;</text></svg>"));
}

test "a document knows ids, namespaces and siblings" {
    const gpa = std.testing.allocator;
    var doc: Document = .{};
    defer doc.deinit(gpa);
    try doc.parse(gpa, "<svg xmlns:i='urn:ink' xmlns:s='http://www.w3.org/2000/svg'><i:view><g/></i:view>" ++
        "<s:g id='a' class='x'><text>hi<tspan>there</tspan></text></s:g><style>.x{fill:red}</style><chars/></svg>");
    var it = doc.children(0);
    try std.testing.expectEqual(.foreign, doc.element(it.next().?));
    const g = it.next().?;
    try std.testing.expectEqual(.g, doc.element(g));
    try std.testing.expectEqual(g, doc.find("a").?);
    try std.testing.expectEqualStrings("red", doc.tag(g).property("fill").?);
    try std.testing.expectEqual(.style, doc.element(it.next().?));
    try std.testing.expectEqual(.unknown, doc.element(it.next().?));
    try std.testing.expect(it.next() == null);
}
