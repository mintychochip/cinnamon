const std = @import("std");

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

    /// The raw value of attribute `key`, if present. Attribute names are
    /// case-sensitive, as XML requires.
    pub fn get(self: Tag, key: []const u8) ?[]const u8 {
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
        if (self.get("style")) |style| {
            if (styleValue(style, key)) |value| return value;
        }
        return self.get(key);
    }
};

/// A bounded, nonallocating stream of XML tags over untrusted input.
/// It validates each tag's syntax (quoted, non-duplicated attributes,
/// well-formed entity references) but leaves nesting to the caller.
/// A bare DOCTYPE is skipped without fetching its DTD; an internal
/// subset or external stylesheet is rejected, so there is never
/// anything external to fetch or expand.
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
                    {} else if (std.ascii.eqlIgnoreCase(attr.value, "us-ascii") or
                        std.ascii.eqlIgnoreCase(attr.value, "ascii"))
                    {
                        for (s) |c| if (c >= 0x80) return error.InvalidSvg;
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

const Attr = struct { name: []const u8, value: []const u8 };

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

fn trim(s: []const u8) []const u8 {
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

/// One pass over an inline style, honoring strings, parentheses, and
/// comments, so a `;` inside `url(data:…;base64,…)` doesn't split a
/// declaration. Malformed declarations are dropped, as CSS requires.
fn styleValue(style: []const u8, key: []const u8) ?[]const u8 {
    var normal: ?[]const u8 = null;
    var important: ?[]const u8 = null;
    var i: usize = 0;
    while (true) {
        // Trivia: whitespace, stray semicolons, comments.
        while (i < style.len) {
            if (isWs(style[i]) or style[i] == ';') {
                i += 1;
            } else if (std.mem.startsWith(u8, style[i..], "/*")) {
                const end = std.mem.indexOf(u8, style[i + 2 ..], "*/") orelse return important orelse normal;
                i += 2 + end + 2;
            } else break;
        }
        if (i >= style.len) break;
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
                i = @min(style.len, i + 2);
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
        const end = i;
        if (i < style.len) i += 1; // the semicolon
        if (colon) |c| {
            if (!std.ascii.eqlIgnoreCase(trimCss(style[start..c]), key)) continue;
            var value = trimCss(style[c + 1 .. end]);
            var is_important = false;
            if (value.len >= 9 and std.ascii.eqlIgnoreCase(value[value.len - 9 ..], "important")) {
                const before = std.mem.trimEnd(u8, value[0 .. value.len - 9], " \t\r\n");
                if (before.len > 0 and before[before.len - 1] == '!') {
                    value = trim(before[0 .. before.len - 1]);
                    is_important = true;
                }
            }
            if (value.len == 0) continue;
            if (is_important) important = value else normal = value;
        }
    }
    return important orelse normal;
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

    pub fn inherit(self: Paint, tag: Tag) Error!Paint {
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
            try applyPaint(raw, current, &out.fill, &out.fill_alpha, .{ 0, 0, 0 });
        if (tag.property("stroke")) |raw|
            try applyPaint(raw, current, &out.stroke, &out.stroke_alpha, null);
        if (tag.property("stroke-width")) |raw| {
            const v = trim(raw);
            if (try wide(v)) |w| {
                if (w == .initial) out.stroke_width = 1;
            } else out.stroke_width = try parseLength(v);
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

fn applyPaint(raw: []const u8, current: Color, target: *?[3]u8, alpha: *f64, initial: ?[3]u8) Error!void {
    const v = trim(raw);
    if (try wide(v)) |w| {
        if (w == .initial) {
            target.* = initial;
            alpha.* = 1;
        }
        return;
    }
    if (std.ascii.eqlIgnoreCase(v, "none")) {
        target.* = null;
        alpha.* = 1;
        return;
    }
    const c = if (std.ascii.eqlIgnoreCase(v, "currentColor")) current else try parseColor(v);
    target.* = c.rgb;
    alpha.* = c.alpha;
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

fn parseAlpha(s: []const u8) Error!f64 {
    const v = if (std.mem.endsWith(u8, s, "%"))
        (try parseNumber(s[0 .. s.len - 1])) / 100
    else
        try parseNumber(s);
    return std.math.clamp(v, 0, 1);
}

/// Absolute lengths in user units (px), at CSS's 96 per inch. Relative
/// and percentage lengths need context this layer doesn't have.
fn parseLength(s: []const u8) Error!f64 {
    const end = numberEnd(s) orelse return error.InvalidSvg;
    const value = try parseNumber(s[0..end]);
    const unit = s[end..];
    const units = [_]struct { []const u8, f64 }{
        .{ "", 1 },             .{ "px", 1 },           .{ "in", 96 },
        .{ "cm", 96.0 / 2.54 }, .{ "mm", 96.0 / 25.4 }, .{ "q", 96.0 / 101.6 },
        .{ "pt", 96.0 / 72.0 }, .{ "pc", 16 },
    };
    for (units) |u| {
        if (std.ascii.eqlIgnoreCase(unit, u[0])) {
            const result = value * u[1];
            if (!std.math.isFinite(result) or @abs(result) > max_magnitude) return error.SvgTooLarge;
            if (result < 0) return error.InvalidSvg;
            return result;
        }
    }
    if (std.mem.eql(u8, unit, "%") or isIdentifier(unit)) return error.UnsupportedSvg;
    return error.InvalidSvg;
}

const Color = struct { rgb: [3]u8, alpha: f64 = 1 };

fn parseColor(v: []const u8) Error!Color {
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
        .{ "<?xml version=\"1.0\" encoding=\"ISO-8859-1\"?><svg/>", error.UnsupportedSvg },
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
    ));
    try std.testing.expect(group.evenodd);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5 * 96.0 / 72.0), group.stroke_width, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0x78) / 255, group.stroke_alpha, 1e-9);

    const child = try group.inherit(try tagOf("<rect fill=\"currentColor\" opacity=\"50%\"/>"));
    try std.testing.expectEqual([3]u8{ 0x46, 0x82, 0xb4 }, child.fill.?);
    try std.testing.expectEqual(@as(f64, 0.25), child.opacity);
    // A color declared alongside wins for currentColor, in any order;
    // a fresh color also sheds the inherited translucency.
    const recolored = try group.inherit(try tagOf("<rect style=\"stroke:currentColor;color:rgb(1 2 3)\" />"));
    try std.testing.expectEqual([3]u8{ 1, 2, 3 }, recolored.stroke.?);
    try std.testing.expectEqual(@as(f64, 1), recolored.stroke_alpha);
    const reset = try group.inherit(try tagOf("<rect fill=\"none\" stroke=\"initial\" fill-rule=\"initial\"/>"));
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
    try std.testing.expectEqual(@as(f64, 96), try parseLength("1in"));
    try std.testing.expectEqual(@as(f64, 2), try parseLength("2.0PX"));
    try std.testing.expectError(error.UnsupportedSvg, parseColor("url(#gradient) red"));
    try std.testing.expectError(error.UnsupportedSvg, parseColor("var(--c)"));
    try std.testing.expectError(error.UnsupportedSvg, parseColor("rgb(calc(1) 2 3)"));
    try std.testing.expectError(error.UnsupportedSvg, parseLength("2em"));
    try std.testing.expectError(error.UnsupportedSvg, parseLength("10%"));
    try std.testing.expectError(error.InvalidSvg, parseColor("#ab"));
    try std.testing.expectError(error.InvalidSvg, parseColor("banana"));
    try std.testing.expectError(error.InvalidSvg, parseNumber("inf"));
    try std.testing.expectError(error.InvalidSvg, parseLength("-1"));
    try std.testing.expectError(error.SvgTooLarge, parseNumber("1e10"));
    try std.testing.expectError(error.SvgTooLarge, parseNumber("1e999"));
    try std.testing.expectEqual(@as(f64, 1), try parseAlpha("2")); // CSS clamps
}

test "display none is final, visibility can come back" {
    const gone = try (Paint{}).inherit(try tagOf("<g style=\"display:none\">"));
    const still = try gone.inherit(try tagOf("<rect display=\"inline\" visibility=\"visible\"/>"));
    try std.testing.expect(still.hidden);
    const unseen = try (Paint{}).inherit(try tagOf("<g visibility=\"hidden\">"));
    try std.testing.expect(unseen.hidden);
    try std.testing.expect(!(try unseen.inherit(try tagOf("<rect visibility=\"visible\"/>"))).hidden);
    try std.testing.expectError(error.UnsupportedSvg, (Paint{}).inherit(try tagOf("<rect fill=\"url(#g)\"/>")));
}
