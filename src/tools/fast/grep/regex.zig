//! A small ERE subset as a Thompson NFA of at most 64 instructions, so a state
//! set is one word. Lines are matched in linear time with a bounded lazy DFA in
//! front; there is no backtracking. Anything whose GNU meaning is in doubt
//! fails to compile, and the caller leaves it to grep.
const std = @import("std");
const mem = std.mem;

const max_nodes = 64;
const max_states = 32;
const unknown = 0xff;
const Set = std.StaticBitSet(256);

const Node = struct {
    op: enum { byte, split, jump, bol, eol, match },
    /// Targets are relative, so a fragment can be shifted to wrap it.
    x: i8 = 1,
    y: i8 = 1,
    set: Set = .empty,
};

pub const Regex = struct {
    nodes: [max_nodes]Node,
    len: u7,
    /// True when no atom could match part of a multibyte character or depend on
    /// what the locale thinks of it: only plain bytes and listed members.
    any_bytes: bool,
    ignore_case: bool,
    ranges: bool,
    restart: u64,
    matching: u64,
    states: [max_states]u64,
    count: u8,
    next: [max_states][256]u8,

    pub fn compile(re: *Regex, pattern: []const u8, ignore_case: bool) bool {
        if (pattern.len == 0 or pattern.len > max_nodes) return false;
        for (pattern) |c| if (c == 0 or c == '\n' or c >= 128) return false;
        re.len = 0;
        re.any_bytes = true;
        re.ignore_case = ignore_case;
        re.ranges = false;
        var p: Parser = .{ .re = re, .pattern = pattern };
        p.alternation(0) catch return false;
        if (p.pos != pattern.len) return false;
        _ = p.add(.{ .op = .match }) catch return false;
        re.matching = @as(u64, 1) << @intCast(re.len - 1);
        re.restart = re.closure(0, false, false);
        re.states[0] = re.closure(0, true, false);
        re.count = 1;
        @memset(&re.next[0], unknown);
        return true;
    }

    /// Resting instructions reachable without consuming. An `$` rests until the
    /// end of the line is known.
    fn closure(re: *const Regex, from: u7, bol: bool, eol: bool) u64 {
        var stack: [2 * max_nodes + 1]u7 = undefined;
        var top: usize = 1;
        var seen: u64 = 0;
        var result: u64 = 0;
        stack[0] = from;
        while (top > 0) {
            top -= 1;
            const pc = stack[top];
            const bit = @as(u64, 1) << @intCast(pc);
            if (seen & bit != 0) continue;
            seen |= bit;
            const node = &re.nodes[pc];
            const x: u7 = @intCast(@as(i16, pc) + node.x);
            switch (node.op) {
                .byte, .match => result |= bit,
                .eol => if (eol) {
                    stack[top] = pc + 1;
                    top += 1;
                } else {
                    result |= bit;
                },
                .bol => if (bol) {
                    stack[top] = pc + 1;
                    top += 1;
                },
                .jump => {
                    stack[top] = x;
                    top += 1;
                },
                .split => {
                    stack[top] = x;
                    stack[top + 1] = @intCast(@as(i16, pc) + node.y);
                    top += 2;
                },
            }
        }
        return result;
    }

    fn step(re: *const Regex, set: u64, c: u8) u64 {
        var result = re.restart;
        var rest = set;
        while (rest != 0) : (rest &= rest - 1) {
            const pc: u7 = @ctz(rest);
            const node = &re.nodes[pc];
            if (node.op == .byte and node.set.isSet(c)) result |= re.closure(pc + 1, false, false);
        }
        return result;
    }

    /// `line` has no newline.
    pub fn matches(re: *Regex, line: []const u8) bool {
        var state: u8 = 0;
        var set = re.states[0];
        if (set & re.matching != 0) return true;
        var i: usize = 0;
        while (i < line.len) : (i += 1) {
            const c = line[i];
            var to = re.next[state][c];
            if (to == unknown) {
                const target = re.step(set, c);
                to = for (re.states[0..re.count], 0..) |s, n| {
                    if (s == target) break @intCast(n);
                } else blk: {
                    if (re.count == max_states) {
                        // Too many states to cache: simulate the rest of the line.
                        set = target;
                        for (line[i + 1 ..]) |d| {
                            if (set & re.matching != 0) return true;
                            set = re.step(set, d);
                        }
                        return re.accepts(set, line.len == 0);
                    }
                    re.states[re.count] = target;
                    @memset(&re.next[re.count], unknown);
                    re.count += 1;
                    break :blk re.count - 1;
                };
                re.next[state][c] = to;
            }
            state = to;
            set = re.states[state];
            if (set & re.matching != 0) return true;
        }
        return re.accepts(set, line.len == 0);
    }

    fn accepts(re: *const Regex, set: u64, empty: bool) bool {
        if (set & re.matching != 0) return true;
        var rest = set;
        while (rest != 0) : (rest &= rest - 1) {
            const pc: u7 = @ctz(rest);
            if (re.nodes[pc].op == .eol and re.closure(pc + 1, empty, true) & re.matching != 0) return true;
        }
        return false;
    }
};

const Parser = struct {
    re: *Regex,
    pattern: []const u8,
    pos: usize = 0,

    const Error = error{Unsupported};

    fn peek(p: *const Parser) ?u8 {
        return if (p.pos < p.pattern.len) p.pattern[p.pos] else null;
    }

    fn insert(p: *Parser, at: u7, node: Node) Error!void {
        const re = p.re;
        if (re.len == max_nodes) return error.Unsupported;
        var i = re.len;
        while (i > at) : (i -= 1) re.nodes[i] = re.nodes[i - 1];
        re.nodes[at] = node;
        re.len += 1;
    }

    fn add(p: *Parser, node: Node) Error!u7 {
        const at = p.re.len;
        try p.insert(at, node);
        return at;
    }

    fn alternation(p: *Parser, depth: u8) Error!void {
        const start = p.re.len;
        try p.branch(depth);
        if (p.peek() != '|') return;
        p.pos += 1;
        try p.insert(start, .{ .op = .split });
        const jump = try p.add(.{ .op = .jump });
        p.re.nodes[start].y = @intCast(p.re.len - start);
        try p.alternation(depth);
        p.re.nodes[jump].x = @intCast(p.re.len - jump);
    }

    fn branch(p: *Parser, depth: u8) Error!void {
        const first = p.pos;
        var empty = true;
        while (p.peek()) |c| : (empty = false) {
            if (c == '|' or (c == ')' and depth > 0)) break;
            p.pos += 1;
            const start = p.re.len;
            var set: Set = .empty;
            switch (c) {
                // Anchors only where their meaning is beyond question.
                '^' => {
                    if (p.pos - 1 != first) return error.Unsupported;
                    _ = try p.add(.{ .op = .bol });
                    if (p.repeats()) return error.Unsupported;
                    continue;
                },
                '$' => {
                    if (p.peek()) |n| if (n != '|' and !(n == ')' and depth > 0)) return error.Unsupported;
                    _ = try p.add(.{ .op = .eol });
                    continue;
                },
                '(' => {
                    if (depth == 8) return error.Unsupported;
                    try p.alternation(depth + 1);
                    if (p.peek() != ')') return error.Unsupported;
                    p.pos += 1;
                },
                '*', '+', '?', '{', '}', ')', ']' => return error.Unsupported,
                '.' => {
                    set = .full;
                    p.re.any_bytes = false;
                    _ = try p.add(.{ .op = .byte, .set = set });
                },
                '[' => _ = try p.add(.{ .op = .byte, .set = try p.bracket() }),
                else => {
                    var literal = c;
                    if (c == '\\') {
                        literal = p.peek() orelse return error.Unsupported;
                        // Others are operators, or GNU warns that they are stray.
                        if (mem.findScalar(u8, ".[()*+?|^$\\{}", literal) == null) return error.Unsupported;
                        p.pos += 1;
                    }
                    set.set(literal);
                    p.fold(&set);
                    _ = try p.add(.{ .op = .byte, .set = set });
                },
            }
            if (!p.repeats()) continue;
            const op = p.pattern[p.pos];
            p.pos += 1;
            // `a**` and `a+?` are GNU extensions with no use here.
            if (p.repeats()) return error.Unsupported;
            const size: i8 = @intCast(p.re.len - start);
            switch (op) {
                '?' => try p.insert(start, .{ .op = .split, .y = size + 1 }),
                '+' => _ = try p.add(.{ .op = .split, .x = -size, .y = 1 }),
                '*' => {
                    try p.insert(start, .{ .op = .split, .y = size + 2 });
                    _ = try p.add(.{ .op = .jump, .x = -size - 1 });
                },
                else => return error.Unsupported,
            }
        }
        if (empty) return error.Unsupported;
    }

    fn repeats(p: *const Parser) bool {
        const c = p.peek() orelse return false;
        return c == '*' or c == '+' or c == '?' or c == '{';
    }

    fn fold(p: *const Parser, set: *Set) void {
        if (!p.re.ignore_case) return;
        for ('a'..'z' + 1) |lower| {
            const upper = lower - 32;
            if (set.isSet(lower) or set.isSet(upper)) {
                set.set(lower);
                set.set(upper);
            }
        }
    }

    const classes = .{
        .{ "alnum", std.ascii.isAlphanumeric },
        .{ "alpha", std.ascii.isAlphabetic },
        .{ "digit", std.ascii.isDigit },
        .{ "lower", std.ascii.isLower },
        .{ "upper", std.ascii.isUpper },
        .{ "xdigit", std.ascii.isHex },
        .{ "space", std.ascii.isWhitespace },
        .{ "blank", isBlank },
        .{ "punct", isPunct },
    };

    fn isBlank(c: u8) bool {
        return c == ' ' or c == '\t';
    }

    fn isPunct(c: u8) bool {
        return c > ' ' and c < 127 and !std.ascii.isAlphanumeric(c);
    }

    fn bracket(p: *Parser) Error!Set {
        var set: Set = .empty;
        const negate = p.peek() == '^';
        if (negate) {
            p.pos += 1;
            p.re.any_bytes = false;
        }
        // `[:digit:]` is an error to GNU; collating forms aren't supported.
        if (p.peek()) |c| if (c == ':' or c == '.' or c == '=') return error.Unsupported;
        var first = true;
        while (true) : (first = false) {
            const c = p.peek() orelse return error.Unsupported;
            p.pos += 1;
            if (c == ']' and !first) break;
            if (c == '[') {
                if (p.peek()) |n| {
                    if (n == '.' or n == '=') return error.Unsupported;
                    if (n == ':') {
                        try p.named(&set);
                        // A class can't start a range.
                        if (p.peek() == '-' and p.pos + 1 < p.pattern.len and p.pattern[p.pos + 1] != ']')
                            return error.Unsupported;
                        continue;
                    }
                }
            }
            if (p.peek() == '-' and p.pos + 1 < p.pattern.len and p.pattern[p.pos + 1] != ']') {
                const end = p.pattern[p.pos + 1];
                p.pos += 2;
                // Only ranges every supported locale reads the same way.
                const same = (std.ascii.isDigit(c) and std.ascii.isDigit(end)) or
                    (std.ascii.isLower(c) and std.ascii.isLower(end)) or
                    (std.ascii.isUpper(c) and std.ascii.isUpper(end));
                if (!same or end < c) return error.Unsupported;
                for (c..@as(usize, end) + 1) |member| set.set(member);
                p.re.any_bytes = false;
                p.re.ranges = true;
                // `a-b-c` is invalid to GNU.
                if (p.peek() == '-' and p.pos + 1 < p.pattern.len and p.pattern[p.pos + 1] != ']')
                    return error.Unsupported;
            } else set.set(c);
        }
        p.fold(&set);
        if (negate) set.toggleAll();
        return set;
    }

    fn named(p: *Parser, set: *Set) Error!void {
        const rest = p.pattern[p.pos + 1 ..];
        const end = mem.find(u8, rest, ":]") orelse return error.Unsupported;
        inline for (classes) |class| if (mem.eql(u8, rest[0..end], class[0])) {
            for (0..128) |c| if (class[1](@intCast(c))) set.set(c);
            p.pos += end + 3;
            p.re.any_bytes = false;
            return;
        };
        return error.Unsupported;
    }
};

const testing = std.testing;

test "ERE subset matches lines without backtracking" {
    var re: Regex = undefined;
    const cases = [_]struct { []const u8, []const u8, bool }{
        .{ "a.c", "xxabc", true },          .{ "a.c", "ac", false },
        .{ "^ab|cd$", "abzz", true },       .{ "^ab|cd$", "zzcd", true },
        .{ "^ab|cd$", "zabcdz", false },    .{ "^$", "", true },
        .{ "^$", "a", false },              .{ "x(ab)*y", "xababy", true },
        .{ "x(ab)*y", "xaby_", true },      .{ "x(ab)*y", "xaay", false },
        .{ "x(a|b)+$", "xabba", true },     .{ "x(a|b)+$", "x", false },
        .{ "colou?r", "color", true },      .{ "(a*)*b", "aaaa", false },
        .{ "[]a-c]", "]", true },           .{ "[^a-c-]", "ab-c", false },
        .{ "[[:digit:]_]+x", "9_x", true }, .{ "a\\.b", "axb", false },
        .{ "(^a|b)c", "ac", true },         .{ "(^a|b)c", "zac", false },
        .{ "a($|b)", "za", true },          .{ "a($|b)", "ac", false },
    };
    for (cases) |case| {
        try testing.expect(re.compile(case[0], false));
        testing.expectEqual(case[2], re.matches(case[1])) catch |err| {
            std.debug.print("{s} on {s}\n", .{ case[0], case[1] });
            return err;
        };
    }
    try testing.expect(re.compile("A[^b]", true));
    try testing.expect(re.matches("ax"));
    try testing.expect(!re.matches("aB"));
    // More states than the cache holds still gives the same answers.
    try testing.expect(re.compile("a......$", false));
    var line: [4096]u8 = undefined;
    var random = std.Random.DefaultPrng.init(1);
    for (&line) |*c| c.* = if (random.random().boolean()) 'a' else 'b';
    line[line.len - 7] = 'a';
    try testing.expect(re.matches(&line));
    line[line.len - 7] = 'b';
    try testing.expect(!re.matches(&line));
}

test "ERE syntax outside the subset doesn't compile" {
    var re: Regex = undefined;
    for ([_][]const u8{ "", "a{2}", "a{", "}", "(a)\\1", "\\w", "\\<a", "a\\]", "*a", "a**", "a+?", "a|", "|a", "()", "(a", "a)", "a^", "$a", "^*", "[a", "[[.a.]]", "[[=a=]]", "[:digit:]", "[[:word:]]", "[z-a]", "[A-z]", "[a-c-e]", "é", "a\nb", &@as([65]u8, @splat('a')) }) |pattern| {
        testing.expect(!re.compile(pattern, false)) catch |err| {
            std.debug.print("compiled {s}\n", .{pattern});
            return err;
        };
    }
}
