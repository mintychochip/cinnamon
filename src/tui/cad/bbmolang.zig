//! Side-effect-free numeric subset for Blockbench keyframe axes. No variables,
//! statements, or dynamic dispatch; unsupported expressions leave the axis at rest.
const std = @import("std");
const Text = []const u8;
const Error = error{Invalid};
const eq = std.ascii.eqlIgnoreCase;

pub fn eval(source: Text, seconds: f64) ?f64 {
    if (source.len > 1024) return null;
    var parser: Parser = .{ .rest = source, .seconds = seconds };
    const result = parser.expr(0, 0) catch return null;
    _ = parser.take(';');
    parser.space();
    return if (parser.rest.len == 0) result else null;
}

fn checked(n: f64) Error!f64 {
    return if (@abs(n) <= 1e15) n else error.Invalid;
}

const Parser = struct {
    rest: Text,
    seconds: f64,
    budget: usize = 128,

    fn space(p: *Parser) void {
        p.rest = std.mem.trimStart(u8, p.rest, " \t\r\n");
    }

    fn take(p: *Parser, c: u8) bool {
        p.space();
        if (p.rest.len == 0 or p.rest[0] != c) return false;
        p.rest = p.rest[1..];
        return true;
    }

    fn expr(p: *Parser, min: u8, depth: usize) Error!f64 {
        if (depth >= 24 or p.budget == 0) return error.Invalid;
        p.budget -= 1;
        var left = try checked(try p.primary(depth + 1));
        while (true) {
            p.space();
            if (p.rest.len == 0) break;
            const op = p.rest[0];
            const prec: u8 = switch (op) {
                '+', '-' => 1,
                '*', '/', '%' => 2,
                else => break,
            };
            if (prec < min) break;
            p.rest = p.rest[1..];
            const right = try p.expr(prec + 1, depth + 1);
            left = try checked(switch (op) {
                '+' => left + right,
                '-' => left - right,
                '*' => left * right,
                '/' => if (right != 0) left / right else return error.Invalid,
                '%' => if (right != 0) @rem(left, right) else return error.Invalid,
                else => unreachable,
            });
        }
        return left;
    }

    fn primary(p: *Parser, depth: usize) Error!f64 {
        if (p.take('-')) return -try p.expr(3, depth);
        if (p.take('+')) return p.expr(3, depth);
        if (p.take('(')) {
            const n = try p.expr(0, depth);
            if (!p.take(')')) return error.Invalid;
            return n;
        }
        const s = p.rest;
        if (s.len == 0) return error.Invalid;
        var i: usize = 0;
        if (std.ascii.isDigit(s[0]) or s[0] == '.') {
            while (i < s.len and (std.ascii.isDigit(s[i]) or s[i] == '.')) i += 1;
            if (i < s.len and (s[i] == 'e' or s[i] == 'E')) {
                i += 1;
                if (i < s.len and (s[i] == '+' or s[i] == '-')) i += 1;
                while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
            }
            if (i > 64) return error.Invalid;
            p.rest = s[i..];
            return std.fmt.parseFloat(f64, s[0..i]) catch error.Invalid;
        }
        while (i < s.len and (std.ascii.isAlphanumeric(s[i]) or s[i] == '.' or s[i] == '_')) i += 1;
        const name = s[0..i];
        p.rest = s[i..];
        if (eq(name, "query.anim_time") or eq(name, "q.anim_time") or eq(name, "query.life_time") or eq(name, "q.life_time")) return p.seconds;
        if (eq(name, "math.pi")) return std.math.pi;
        if (!p.take('(')) return error.Invalid;
        var args: [3]f64 = undefined;
        for (&args, 1..) |*arg, count| {
            arg.* = try p.expr(0, depth);
            if (p.take(')')) return call(name, args[0..count]);
            if (!p.take(',')) return error.Invalid;
        }
        return error.Invalid;
    }
};

fn call(name: Text, args: []const f64) Error!f64 {
    const x = args[0];
    switch (args.len) {
        1 => {
            if (eq(name, "math.sin")) return @sin(std.math.degreesToRadians(x));
            if (eq(name, "math.cos")) return @cos(std.math.degreesToRadians(x));
            if (eq(name, "math.abs")) return @abs(x);
            if (eq(name, "math.floor")) return @floor(x);
            if (eq(name, "math.ceil")) return @ceil(x);
            if (eq(name, "math.round")) return @round(x);
            if (eq(name, "math.sqrt") and x >= 0) return @sqrt(x);
        },
        2 => {
            const y = args[1];
            if (eq(name, "math.min")) return @min(x, y);
            if (eq(name, "math.max")) return @max(x, y);
            if (eq(name, "math.mod") and y != 0) return @rem(x, y);
            if (eq(name, "math.pow")) return std.math.pow(f64, x, y);
        },
        3 => {
            if (eq(name, "math.clamp") and args[1] <= args[2]) return std.math.clamp(x, args[1], args[2]);
            if (eq(name, "math.lerp")) return x + (args[1] - x) * args[2];
        },
        else => unreachable,
    }
    return error.Invalid;
}

test "bounded numeric Molang, degree trig and invalid input" {
    try std.testing.expectApproxEqAbs(7.0, eval("1 + 2 * Math.Sin(180 * Q.anim_time) * (4 - 1);", 0.5).?, 1e-10);
    try std.testing.expectEqual(-2, eval("-math.clamp(math.pow(3, 2), 1, 2)", 0).?);
    const huge: [1025]u8 = @splat(32);
    const deep: [30]u8 = @splat(45);
    const many: [130][2]u8 = @splat(.{ 49, 43 });
    for ([_]Text{ "1/0", "math.sin(2,3)", "1e999", "math.pow(-1, .5)", "1;2", "exec(1)", deep ++ "1", std.mem.asBytes(&many).* ++ "1", &huge }) |bad| {
        try std.testing.expectEqual(null, eval(bad, 0));
    }
}
