//! Stylesheets for the SVG renderer: enough CSS for what drawing programs
//! export. Selectors are types, classes, ids, attributes, `*` and `:root`,
//! joined by descendant and child combinators. A selector using anything
//! else — states like `:hover` above all — is dropped, which is what it
//! would match in a still picture. At-rules are skipped whole: animation,
//! fonts and other media have no bearing here either.
//!
//! Everything borrows the cleaned text it was parsed from.

const std = @import("std");
const xml = @import("svg_xml.zig");

const Error = xml.Error;
const Allocator = std.mem.Allocator;

const max_selectors = 8_192;
const max_declarations = 1 << 18;
/// Selector tests and declarations handed out across one document.
const max_work = 16 << 20;

const Test = struct {
    kind: enum { type, id, class, attr, root },
    name: []const u8 = "",
    value: ?[]const u8 = null,
    /// For attributes: `=`, or the character before it in `^=` and so on.
    op: u8 = '=',
};

/// Tests one element has to pass, and how it relates to the one before it.
const Compound = struct { first: u32, last: u32, child: bool };

const Selector = struct { compounds: [2]u32, specificity: u32, decls: [2]u32 };

const Declaration = struct { attr: xml.Attr, important: bool };

pub const Sheet = struct {
    tests: std.ArrayList(Test) = .empty,
    compounds: std.ArrayList(Compound) = .empty,
    selectors: std.ArrayList(Selector) = .empty,
    decls: std.ArrayList(Declaration) = .empty,
    hits: std.ArrayList(u32) = .empty,
    work: usize = 0,

    pub fn deinit(self: *Sheet, gpa: Allocator) void {
        self.tests.deinit(gpa);
        self.compounds.deinit(gpa);
        self.selectors.deinit(gpa);
        self.decls.deinit(gpa);
        self.hits.deinit(gpa);
    }

    /// Replace the rules with those in `text`, which `clean` prepared.
    pub fn parse(self: *Sheet, gpa: Allocator, text: []const u8) Error!void {
        self.tests.clearRetainingCapacity();
        self.compounds.clearRetainingCapacity();
        self.selectors.clearRetainingCapacity();
        self.decls.clearRetainingCapacity();
        self.work = 0;
        var i: usize = 0;
        while (true) {
            while (i < text.len and (isSpace(text[i]) or text[i] == ';' or text[i] == '}')) i += 1;
            if (i >= text.len) return;
            const start = i;
            i = scan(text, i, "{;");
            if (text[start] == '@') {
                if (i < text.len) i = if (text[i] == '{') @min(scan(text, i + 1, "}") + 1, text.len) else i + 1;
                continue;
            }
            const prelude = text[start..i];
            if (i >= text.len) return;
            if (text[i] == ';') {
                i += 1;
                continue;
            }
            const end = scan(text, i + 1, "}");
            const first: u32 = @intCast(self.decls.items.len);
            var it: xml.Declarations = .{ .style = text[i + 1 .. end] };
            while (it.next()) |d| {
                if (self.decls.items.len >= max_declarations) return error.SvgTooLarge;
                try self.decls.append(gpa, .{ .attr = .{ .name = d.name, .value = d.value }, .important = d.important });
            }
            i = @min(end + 1, text.len);
            const range: [2]u32 = .{ first, @intCast(self.decls.items.len) };
            var from: usize = 0;
            while (from <= prelude.len) {
                const to = scan(prelude, from, ",");
                try self.selector(gpa, prelude[from..to], range);
                from = to + 1;
            }
        }
    }

    fn selector(self: *Sheet, gpa: Allocator, raw: []const u8, decls: [2]u32) Error!void {
        const s = std.mem.trim(u8, raw, " \t\r\n\x0c");
        if (s.len == 0) return;
        if (self.selectors.items.len >= max_selectors) return error.SvgTooLarge;
        const tests = self.tests.items.len;
        const compounds = self.compounds.items.len;
        var counts: [3]u32 = @splat(0); // ids, classes, types
        if (try self.compoundsOf(gpa, s, &counts)) {
            for (&counts) |*c| c.* = @min(c.*, 1023);
            try self.selectors.append(gpa, .{
                .compounds = .{ @intCast(compounds), @intCast(self.compounds.items.len) },
                .specificity = counts[0] << 20 | counts[1] << 10 | counts[2],
                .decls = decls,
            });
        } else {
            self.tests.shrinkRetainingCapacity(tests);
            self.compounds.shrinkRetainingCapacity(compounds);
        }
    }

    /// Append the compounds of one selector, or say it can't be matched.
    fn compoundsOf(self: *Sheet, gpa: Allocator, s: []const u8, counts: *[3]u32) Error!bool {
        var i: usize = 0;
        var child = false;
        while (i < s.len) {
            const first = self.tests.items.len;
            var any = false;
            while (i < s.len and !isSpace(s[i]) and s[i] != '>') {
                const lead = s[i];
                any = true;
                switch (lead) {
                    '*' => i += 1,
                    '#', '.' => {
                        const name = ident(s, i + 1) orelse return false;
                        i += 1 + name.len;
                        counts[if (lead == '#') 0 else 1] += 1;
                        try self.tests.append(gpa, .{ .kind = if (lead == '#') .id else .class, .name = name });
                    },
                    ':' => {
                        const name = ident(s, i + 1) orelse return false;
                        if (!std.ascii.eqlIgnoreCase(name, "root")) return false;
                        i += 1 + name.len;
                        counts[1] += 1;
                        try self.tests.append(gpa, .{ .kind = .root });
                    },
                    '[' => {
                        const end = scan(s, i + 1, "]");
                        if (end >= s.len) return false;
                        try self.tests.append(gpa, attribute(s[i + 1 .. end]) orelse return false);
                        counts[1] += 1;
                        i = end + 1;
                    },
                    else => {
                        const name = ident(s, i) orelse return false;
                        i += name.len;
                        counts[2] += 1;
                        try self.tests.append(gpa, .{ .kind = .type, .name = name });
                    },
                }
            }
            if (!any) return false;
            try self.compounds.append(gpa, .{ .first = @intCast(first), .last = @intCast(self.tests.items.len), .child = child });
            child = false;
            while (i < s.len and (isSpace(s[i]) or s[i] == '>')) : (i += 1) {
                if (s[i] != '>') continue;
                if (child) return false;
                child = true;
            }
        }
        return !child;
    }

    /// Append what the sheet and the inline style declare for the last of
    /// `chain`, whose ancestors precede it, weakest first.
    pub fn cascade(self: *Sheet, gpa: Allocator, chain: []const xml.Tag, out: *std.ArrayList(xml.Attr)) Error!void {
        const style = chain[chain.len - 1].get("style") orelse "";
        self.hits.clearRetainingCapacity();
        for (self.selectors.items, 0..) |sel, i| {
            self.work += 1;
            if (self.matches(sel, chain)) try self.hits.append(gpa, @intCast(i));
        }
        std.mem.sort(u32, self.hits.items, self.selectors.items, weaker);
        for ([_]bool{ false, true }) |important| {
            for (self.hits.items) |hit| {
                const range = self.selectors.items[hit].decls;
                self.work += range[1] - range[0];
                if (self.work > max_work) return error.SvgTooLarge;
                for (self.decls.items[range[0]..range[1]]) |d|
                    if (d.important == important) try out.append(gpa, d.attr);
            }
            var it: xml.Declarations = .{ .style = style };
            while (it.next()) |d|
                if (d.important == important) try out.append(gpa, .{ .name = d.name, .value = d.value });
        }
        if (self.work > max_work) return error.SvgTooLarge;
    }

    /// Walk the selector right to left, keeping every ancestor that could
    /// hold each compound as a bit. Trying them one at a time instead
    /// would backtrack exponentially on a hostile sheet.
    fn matches(self: *Sheet, sel: Selector, chain: []const xml.Tag) bool {
        var i = sel.compounds[1] - 1;
        if (!self.passes(self.compounds.items[i], chain, chain.len - 1)) return false;
        var at = @as(u64, 1) << @intCast(chain.len - 1);
        while (i > sel.compounds[0]) {
            const candidates = if (self.compounds.items[i].child)
                at >> 1
            else
                (@as(u64, 1) << @intCast(63 - @clz(at))) - 1;
            i -= 1;
            at = 0;
            var left = candidates;
            while (left != 0) : (left &= left - 1) {
                const k: u6 = @intCast(@ctz(left));
                if (self.passes(self.compounds.items[i], chain, k)) at |= @as(u64, 1) << k;
            }
            if (at == 0) return false;
        }
        return true;
    }

    fn passes(self: *Sheet, compound: Compound, chain: []const xml.Tag, k: usize) bool {
        const tag = chain[k];
        for (self.tests.items[compound.first..compound.last]) |t| {
            self.work += 1;
            const ok = switch (t.kind) {
                .type => std.mem.eql(u8, tag.name, t.name),
                .root => k == 0,
                .id => std.mem.eql(u8, std.mem.trim(u8, tag.get("id") orelse return false, " \t\r\n"), t.name),
                .class => hasWord(tag.get("class") orelse return false, t.name),
                .attr => ok: {
                    const have = tag.get(t.name) orelse return false;
                    const want = t.value orelse break :ok true;
                    if (t.op == '=') break :ok std.mem.eql(u8, have, want);
                    if (want.len == 0) break :ok false;
                    break :ok switch (t.op) {
                        '^' => std.mem.startsWith(u8, have, want),
                        '$' => std.mem.endsWith(u8, have, want),
                        '*' => std.mem.indexOf(u8, have, want) != null,
                        '~' => hasWord(have, want),
                        else => std.mem.startsWith(u8, have, want) and (have.len == want.len or have[want.len] == '-'),
                    };
                },
            };
            if (!ok) return false;
        }
        return true;
    }

    fn weaker(selectors: []const Selector, a: u32, b: u32) bool {
        const x = selectors[a].specificity;
        const y = selectors[b].specificity;
        return if (x == y) a < b else x < y;
    }
};

/// Append stylesheet text without its comments, HTML comment marks or XML
/// entities, so nothing later has to know about any of them.
pub fn clean(gpa: Allocator, out: *std.ArrayList(u8), raw: []const u8) Error!void {
    var i: usize = 0;
    while (i < raw.len) {
        const rest = raw[i..];
        const swaps = [_][2][]const u8{ .{ "&gt;", ">" }, .{ "&lt;", "<" }, .{ "&quot;", "\"" }, .{ "&apos;", "'" }, .{ "&amp;", "&" }, .{ "<!--", " " }, .{ "-->", " " } };
        if (std.mem.startsWith(u8, rest, "/*")) {
            i = if (std.mem.indexOfPos(u8, raw, i + 2, "*/")) |end| end + 2 else raw.len;
            try out.append(gpa, ' ');
        } else for (swaps) |swap| {
            if (!std.mem.startsWith(u8, rest, swap[0])) continue;
            try out.appendSlice(gpa, swap[1]);
            i += swap[0].len;
            break;
        } else {
            try out.append(gpa, raw[i]);
            i += 1;
        }
    }
    try out.append(gpa, '\n');
}

/// The next of `stops` at or after `from`, outside strings and brackets,
/// or the end of the text.
fn scan(s: []const u8, from: usize, stops: []const u8) usize {
    var i = from;
    var depth: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (depth == 0 and std.mem.indexOfScalar(u8, stops, c) != null) return i;
        switch (c) {
            '\\' => i += 1,
            '"', '\'' => {
                i += 1;
                while (i < s.len and s[i] != c) i += if (s[i] == '\\') 2 else 1;
            },
            '(', '[', '{' => depth += 1,
            ')', ']', '}' => depth -|= 1,
            else => {},
        }
    }
    return s.len;
}

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r' or c == '\n' or c == 0x0c;
}

fn ident(s: []const u8, from: usize) ?[]const u8 {
    var i = from;
    while (i < s.len and (std.ascii.isAlphanumeric(s[i]) or s[i] == '-' or s[i] == '_' or s[i] >= 0x80)) i += 1;
    return if (i > from) s[from..i] else null;
}

fn attribute(s: []const u8) ?Test {
    const eq = std.mem.indexOfScalar(u8, s, '=') orelse {
        const name = std.mem.trim(u8, s, " \t\r\n");
        return if (name.len > 0) .{ .kind = .attr, .name = name } else null;
    };
    if (eq == 0) return null;
    const op: u8 = if (std.mem.indexOfScalar(u8, "^$*~|", s[eq - 1]) != null) s[eq - 1] else '=';
    const name = std.mem.trim(u8, s[0 .. eq - @intFromBool(op != '=')], " \t\r\n");
    var value = std.mem.trim(u8, s[eq + 1 ..], " \t\r\n");
    if (value.len >= 2 and (value[0] == '"' or value[0] == '\'') and value[value.len - 1] == value[0]) value = value[1 .. value.len - 1];
    return if (name.len > 0) .{ .kind = .attr, .name = name, .value = value, .op = op } else null;
}

fn hasWord(list: []const u8, word: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, list, " \t\r\n");
    while (it.next()) |w| if (std.mem.eql(u8, w, word)) return true;
    return false;
}

const testing = std.testing;

fn expectFill(expected: ?[]const u8, sheet: []const u8, body: []const u8) !void {
    const gpa = testing.allocator;
    const source = try std.fmt.allocPrint(gpa, "<svg class='root'><style>{s}</style>{s}</svg>", .{ sheet, body });
    defer gpa.free(source);
    var doc: xml.Document = .{};
    defer doc.deinit(gpa);
    try doc.parse(gpa, source);
    const got = doc.tag(doc.find("t").?).property("fill");
    if (expected) |e| try testing.expectEqualStrings(e, got orelse return error.TestExpectedEqual) else try testing.expect(got == null);
}

test "specificity, order, inline style and importance" {
    const t = "<g class='a'><g id='mid'><path id='t' class='b c' fill='attr'/></g></g>";
    try expectFill("attr", "", t);
    try expectFill("x", "*{fill:x}", t); // any rule beats the attribute
    try expectFill("id", "#t{fill:id} .b{fill:class} path{fill:type}", t);
    try expectFill("two", ".b.c{fill:two} .b{fill:one}", t);
    try expectFill("late", ".b{fill:early} .c{fill:late}", t);
    try expectFill("group", "path, .c {fill:group;}", t);
    try expectFill("strong", ".b{fill:strong !important} #t{fill:id}", t);
    const styled = "<path id='t' class='b' style='fill:inline'/>";
    try expectFill("inline", "#t{fill:id}", styled);
    try expectFill("strong", ".b{fill:strong!important}", styled);
    try expectFill("mine", ".b{fill:strong!important}", "<path id='t' class='b' style='fill:mine !important'/>");
}

test "combinators, attributes and what gets skipped" {
    const t = "<g class='a'><g id='mid'><g><path id='t' class='b' data-k='one-two'/></g></g></g>";
    try expectFill("yes", ".a path{fill:yes}", t);
    try expectFill(null, ".a > path{fill:yes}", t);
    try expectFill("yes", "#mid &gt; g &gt; path{fill:yes}", t);
    // The nearest `g` can't satisfy the child step, but a farther one can.
    try expectFill("yes", ".root > g g > .b{fill:yes}", t);
    try expectFill("yes", ":root .b{fill:yes}", t);
    try expectFill("yes", "[data-k|=one][data-k$='two'][data-k]{fill:yes}", t);
    try expectFill(null, "path:hover{fill:no} a + .b{fill:no} .b::before{fill:no} > .b{fill:no}", t);
    try expectFill("yes", "@import url(x;y.css); @media print{.b{fill:no} #t{fill:no}} @font-face{src:url(a)} /* .b{} */ .b{fill:yes}", t);
    try expectFill("yes", "<![CDATA[ .b{fill:yes} ]]>", t);
    for ([_][]const u8{ "{", "}", ".b{fill:", ".b", "@", "@media{", "\\", ".b{'", "[", "[=]{a:b}", ",,{fill:x}", "\"" }) |junk|
        try expectFill(null, junk, "<path id='t'/>");
}
