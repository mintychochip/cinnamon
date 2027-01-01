//! The actions in a script's one-line summary that only look at things.
//! The summarizer groups them and the transcript labels them, so both
//! have to agree on what counts.

const std = @import("std");

pub const separator = " · ";

pub const Look = struct {
    kind: Kind,
    /// The action without its verb, which the label says instead.
    text: []const u8,

    pub const Kind = enum {
        read,
        search,
        web,
        list,

        pub fn label(kind: Kind) []const u8 {
            return switch (kind) {
                .read => "Read",
                .search => "Search",
                .web => "Web",
                .list => "List",
            };
        }

        pub fn running(kind: Kind) []const u8 {
            return switch (kind) {
                .read => "Reading",
                .search, .web => "Searching",
                .list => "Listing",
            };
        }
    };
};

/// An action that provably only looks. A pipe into another program, a
/// redirection, or a `find` that kept its raw flags may do more, so those
/// stay commands.
pub fn look(item: []const u8) ?Look {
    for ([_][]const u8{ " → ", " | ", ", then ", "\n" }) |more|
        if (std.mem.find(u8, item, more) != null) return null;
    // A subshell's summary arrives already joined, and may hold anything.
    var it: Iterator = .{ .text = item };
    if ((it.next() orelse return null).len != item.len) return null;
    const verbs = [_]struct { []const u8, Look.Kind }{ .{ "read ", .read }, .{ "search ", .search }, .{ "find ", .search }, .{ "web_search ", .web }, .{ "list ", .list } };
    for (verbs) |verb| if (std.mem.cutPrefix(u8, item, verb[0])) |text| {
        if (text.len == 0 or text[0] == '-') return null;
        if (std.mem.eql(u8, verb[0], "find ")) {
            if (std.mem.find(u8, text, " -") != null) return null;
            if (text[0] != '"' and !std.mem.startsWith(u8, text, "files") and !std.mem.startsWith(u8, text, "directories")) return null;
        }
        return .{ .kind = verb[1], .text = text };
    };
    return null;
}

/// `+4 more`, the count a long summary leaves behind.
pub fn isCount(item: []const u8) bool {
    const digits = std.mem.cutSuffix(u8, std.mem.cutPrefix(u8, item, "+") orelse return false, " more") orelse return false;
    if (digits.len == 0) return false;
    for (digits) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

/// Actions of a joined summary. A separator inside a quoted search
/// pattern doesn't end the action.
pub const Iterator = struct {
    text: []const u8,
    at: usize = 0,

    pub fn next(it: *Iterator) ?[]const u8 {
        if (it.at >= it.text.len) return null;
        const start = it.at;
        var i = start;
        while (i < it.text.len) {
            if (it.text[i] == '"' and i > start and it.text[i - 1] == ' ') {
                i = closing(it.text, i + 1) orelse i + 1;
            } else if (std.mem.startsWith(u8, it.text[i..], separator)) {
                it.at = i + separator.len;
                return it.text[start..i];
            } else i += 1;
        }
        it.at = it.text.len;
        return it.text[start..];
    }

    fn closing(text: []const u8, from: usize) ?usize {
        var i = from;
        while (std.mem.findScalarPos(u8, text, i, '"')) |at| {
            i = at + 1;
            if (i == text.len or text[i] == ' ' or text[i] == ',') return i;
        }
        return null;
    }
};
