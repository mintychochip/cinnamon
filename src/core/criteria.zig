//! Local English heuristics for ordinary chat, not a general intent parser.
const std = @import("std");
const Str = []const u8;
const space = " \t\r\n";

fn clean(raw: Str) Str {
    const s = std.mem.trim(u8, raw, space);
    for ([_]Str{ "-", "*", "+", "•" }) |marker| {
        if (s.len > marker.len and std.mem.startsWith(u8, s, marker) and std.ascii.isWhitespace(s[marker.len]))
            return std.mem.trimStart(u8, s[marker.len..], space);
    }
    var n: usize = 0;
    while (n < s.len and std.ascii.isDigit(s[n])) n += 1;
    if (n > 0 and n + 1 < s.len and (s[n] == '.' or s[n] == ')') and std.ascii.isWhitespace(s[n + 1]))
        return std.mem.trimStart(u8, s[n + 1 ..], space);
    return s;
}

fn oneOf(word: Str, choices: Str) bool {
    var words = std.mem.tokenizeScalar(u8, choices, ' ');
    while (words.next()) |w| if (std.ascii.eqlIgnoreCase(word, w)) return true;
    return false;
}

/// Only classify the leading request. Examples later in a question don't count.
pub fn actionable(text: Str) bool {
    const s = clean(text);
    var words = std.mem.tokenizeAny(u8, s, space);
    var verb = words.next() orelse return false;
    if (oneOf(verb, "okay ok okay, ok,")) verb = words.next() orelse return false;
    const polite = oneOf(verb, "can could would will");
    if (polite) {
        if (!oneOf(words.next() orelse return false, "you")) return false;
        verb = words.next() orelse return false;
    } else if (s[s.len - 1] == '?') return false;
    if (oneOf(verb, "please please, kindly")) verb = words.next() orelse return false;
    if (!oneOf(verb, "add implement build create write edit change modify update fix repair refactor " ++
        "remove delete replace rename move migrate convert extend support integrate wire enable disable " ++
        "optimize improve simplify make generate install configure set run test verify debug patch port")) return false;
    const object = words.next() orelse return false;
    if (oneOf(verb, "update") and oneOf(object, "me on")) return false;
    return !oneOf(object, "whether if") and !(oneOf(verb, "run build test") and oneOf(object, "status results failures"));
}

fn emit(raw: Str, out: []Str, count: *usize) bool {
    const item = clean(raw);
    if (item.len == 0) return true;
    if (count.* == out.len) return false;
    out[count.*] = item;
    count.* += 1;
    return true;
}

/// Borrow contiguous criteria from text. Null means the list didn't fit.
pub fn split(text: Str, out: []Str) ?usize {
    var count: usize = 0;
    var start: usize = 0;
    var quote: u8 = 0;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (quote != 0) {
            if (c == quote) quote = 0 else if (c == '\\' and i + 1 < text.len) i += 1;
            continue;
        }
        if (c == '"' or c == '`' or (c == '\'' and (i == 0 or !std.ascii.isAlphanumeric(text[i - 1])))) {
            quote = c;
            continue;
        }
        var end = i + 1;
        if (c == ',' and end < text.len and std.ascii.isWhitespace(text[end])) {
            // Don't turn the salutation in "Please, create ..." into a criterion.
            if (oneOf(clean(text[start..i]), "please kindly ok okay")) continue;
        } else if (c == '.' and end < text.len and std.ascii.isWhitespace(text[end])) {
            if (i == start or std.ascii.isDigit(text[i - 1])) continue;
            var next = std.mem.tokenizeAny(u8, text[end..], space);
            _ = next.next() orelse continue;
            _ = next.next() orelse continue;
            if (!actionable(text[end..][0..next.index])) continue;
        } else if (c != '\n' and c != ';') {
            if (i == 0 or !std.ascii.isWhitespace(text[i - 1])) continue;
            if (std.ascii.startsWithIgnoreCase(text[i..], "and")) {
                end = i + 3;
            } else if (std.ascii.startsWithIgnoreCase(text[i..], "then")) {
                end = i + 4;
            } else continue;
            if (end == text.len or !std.ascii.isWhitespace(text[end])) continue;
        }
        if (!emit(text[start..i], out, &count)) return null;
        start = end;
        i = end - 1;
    }
    if (!emit(text[start..], out, &count)) return null;
    return count;
}

test "leading instructions, not questions or quoted examples" {
    for ([_]Str{
        "Please create foo.txt and write bar.txt", "Implement workspace isolation, snapshots and conflict-aware merging",
        "Add support for UTF-8",                   "Could you please fix the parser?",
        "- Update tests",                          "Run the tests",
    }) |s| try std.testing.expect(actionable(s));
    for ([_]Str{
        "",                                        "Any update on this?", "What is the build status?",      "Can you explain this?", "Explain how to fix this",
        "Could you tell me whether tests passed?", "`create foo`",        "Example:\nAdd support for this", "Build status",
    }) |s| try std.testing.expect(!actionable(s));
}

test "borrow clauses, keeping quoted lists intact" {
    var out: [3]Str = undefined;
    const pair = "Create alpha.txt and write beta.txt";
    try std.testing.expectEqual(2, split(pair, &out).?);
    try std.testing.expectEqualStrings("Create alpha.txt", out[0]);
    try std.testing.expectEqualStrings("write beta.txt", out[1]);
    try std.testing.expectEqual(2, split("Fix logging. Run tests.", &out).?);
    const list = "Implement workspace isolation, snapshots and conflict-aware merging";
    try std.testing.expect(split(list, out[0..2]) == null);
    try std.testing.expectEqual(3, split(list, &out).?);
    try std.testing.expectEqualStrings("Implement workspace isolation", out[0]);
    try std.testing.expectEqualStrings("snapshots", out[1]);
    try std.testing.expectEqualStrings("conflict-aware merging", out[2]);
    const quoted = "1. Write `a; b and c`\n- Add 'x, y'; then test \"d and e\"";
    try std.testing.expectEqual(3, split(quoted, &out).?);
    try std.testing.expectEqualStrings("Write `a; b and c`", out[0]);
    try std.testing.expectEqualStrings("Add 'x, y'", out[1]);
    try std.testing.expectEqualStrings("test \"d and e\"", out[2]);
}
