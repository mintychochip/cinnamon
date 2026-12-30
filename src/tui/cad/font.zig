//! A single-stroke font for text in drawings, in the spirit of the pen
//! plotter fonts CAD programs shipped with. Letters become a handful of
//! straight strokes, because at terminal size a real outline would only
//! blur, and because a drawing's own font is never in the file.
//!
//! Each glyph is a string of two-digit points, x then y, with a space
//! lifting the pen. The baseline is y 2 and capitals reach y 8, which
//! leaves two units for descenders.

const std = @import("std");

pub const baseline = 2;
pub const cap = 6;
pub const descent = 2;
/// Between one glyph and the next.
pub const gap = 1.6;

pub const Glyph = struct { strokes: []const u8, width: f64 };

pub fn glyph(cp: u21) Glyph {
    const strokes = switch (cp) {
        ' ', 0xa0 => return .{ .strokes = "", .width = 1.2 },
        '!'...'~' => ascii[cp - '!'],
        0xb0, 0xba => "1807162718",
        0xb1 => "0646 2824 0343",
        0x2300, 0x2205, 0xd8, 0xf8 => "180703123243473818 0248",
        0xd7 => "0436 0634",
        0xb2 => return glyph('2'),
        0xb3 => return glyph('3'),
        0xb5, 0x3bc => return glyph('u'),
        0xb7, 0x2022 => "0506",
        0x2010...0x2015, 0x2212 => return glyph('-'),
        0x2018, 0x2019 => return glyph('\''),
        0x201c, 0x201d => return glyph('"'),
        // An accent is lost at this size, but the word stays readable.
        0xc0...0xd6, 0xd9...0xf6, 0xf9...0xff => return glyph(latin[cp - 0xc0]),
        else => "0208383202",
    };
    return .{ .strokes = strokes, .width = widest(strokes) };
}

fn widest(strokes: []const u8) f64 {
    var most: u8 = '0';
    var i: usize = 0;
    while (i < strokes.len) : (i += 2) {
        if (strokes[i] == ' ') i += 1;
        most = @max(most, strokes[i]);
    }
    return @floatFromInt(most - '0');
}

const latin = "AAAAAAACEEEEIIIIDNOOOOOxOUUUUYPsaaaaaaaceeeeiiiidnooooo/ouuuuypy";

const ascii = [_][]const u8{
    "0804 0302", // !
    "0806 1816", // "
    "1218 3238 0444 0646", // #
    "47170615354433 3303 2822", // $
    "0248 0818170708 3343423233", // %
    "4216172837360403122244", // &
    "0806", // '
    "18060412", // (
    "08161402", // )
    "0426 0624 1713", // *
    "0545 2723", // +
    "1301", // ,
    "0535", // -
    "0302", // .
    "0238", // /
    "180703122233372818", // 0
    "071812 0222", // 1
    "07182837360232", // 2
    "07182837362515 253433221203", // 3
    "22280434", // 4
    "380805253433221203", // 5
    "3728180703122233342505", // 6
    "083812", // 7
    "180706152536372818 1504031222333425", // 8
    "0312223337281807061535", // 9
    "0605 0302", // :
    "1615 1301", // ;
    "370533", // <
    "0636 0434", // =
    "073503", // >
    "07182837361514 1312", // ?
    "36344447381807031242 3626151434", // @
    "022842 1535", // A
    "02083847463505 3544433202", // B
    "4738180703123243", // C
    "02082846442202", // D
    "48080242 0535", // E
    "480802 0535", // F
    "47381807031232434525", // G
    "0208 4248 0545", // H
    "0222 1218 0828", // I
    "040312223338", // J
    "0208 4804 1542", // K
    "080242", // L
    "0208254842", // M
    "02084248", // N
    "180703123243473818", // O
    "02083847453404", // P
    "180703123243473818 2442", // Q
    "02083847463505 2542", // R
    "473818070615354443321203", // S
    "0848 2822", // T
    "080312324348", // U
    "082248", // V
    "0812263248", // W
    "0248 0842", // X
    "082548 2522", // Y
    "08480242", // Z
    "18080212", // [
    "0832", // backslash
    "08181202", // ]
    "061826", // ^
    "0141", // _
    "0817", // `
    "28171605141322", // {
    "0801", // |
    "08171625141302", // }
    "04152435", // ~
    "3632 3526160503122233", // a
    "0802 0516263533221203", // b
    "3526160503122233", // c
    "3832 3526160503122233", // d
    "04343526160503122233", // e
    "281712 0626", // f
    "3631201001 3526160503122233", // g
    "0802 0516263532", // h
    "0602 0807", // i
    "161100 1817", // j
    "0802 3603 1432", // k
    "0802", // l
    "0602 05162522 25364542", // m
    "0602 0516263532", // n
    "160503122233352616", // o
    "0600 0516263533221203", // p
    "3630 3526160503122233", // q
    "0602 051626", // r
    "3616051424332202", // s
    "181322 0626", // t
    "0603122233 3632", // u
    "061226", // v
    "0612263246", // w
    "0632 0236", // x
    "0612 3600", // y
    "06360232", // z
};

test "every glyph is whole points inside the cell" {
    try std.testing.expectEqual(@as(usize, '~' - '!' + 1), ascii.len);
    try std.testing.expectEqual(@as(usize, 64), latin.len);
    for (0..0x2400) |cp| {
        const g = glyph(@intCast(cp));
        try std.testing.expect(g.width >= 0 and g.width <= 4);
        var strokes = std.mem.tokenizeScalar(u8, g.strokes, ' ');
        while (strokes.next()) |s| {
            try std.testing.expect(s.len >= 4 and s.len % 2 == 0);
            for (s) |c| try std.testing.expect(c >= '0' and c <= '8');
        }
    }
}
