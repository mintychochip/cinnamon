//! Terminal input events, decoded from bytes without doing any I/O.
//!
//! A `Decoder` accepts one byte at a time, so sequences may be split across
//! reads at any point. It covers legacy CSI and SS3 keys, xterm
//! `modifyOtherKeys`, kitty `CSI u`, bracketed paste, focus reports, and
//! mouse reports. The session layer supplies `timeout`, `eof`, and signalled
//! `resize` events; the decoder also reports a `CSI 8;rows;cols t` size
//! report as `resize`.
//!
//! Characters carry their actual code point (`A`, not `a`), and `shift` is
//! set only when the encoding says so. Control bytes become `ctrl` plus a
//! lowercase letter, with the usual exceptions: CR is `enter`, tab is
//! `tab`, and both BS and DEL are `backspace`, because terminals use those
//! bytes for those keys. LF therefore stays distinguishable as Ctrl-J.
//! Modifiers beyond ctrl, alt and shift (super, hyper, meta, locks) aren't
//! represented in `Key` and are dropped. Key-release reports are dropped
//! too, rather than arriving as a second press.

const std = @import("std");
const terminal = @import("terminal.zig");

pub const Code = enum {
    character,
    enter,
    tab,
    backspace,
    escape,
    up,
    down,
    left,
    right,
    home,
    end,
    delete,
    insert,
    page_up,
    page_down,
    f1,
    f2,
    f3,
    f4,
    f5,
    f6,
    f7,
    f8,
    f9,
    f10,
    f11,
    f12,
    f13,
    f14,
    f15,
    f16,
    f17,
    f18,
    f19,
    f20,
    f21,
    f22,
    f23,
    f24,
};

pub const Key = struct {
    code: Code,
    /// The code point for `character`; 0 for every other code.
    char: u21 = 0,
    ctrl: bool = false,
    alt: bool = false,
    shift: bool = false,
};

pub const Mouse = struct {
    /// `none` is a move (or a legacy release, which doesn't say which
    /// button came up); `other` is a button past `forward`.
    pub const Button = enum {
        none,
        left,
        middle,
        right,
        wheel_up,
        wheel_down,
        wheel_left,
        wheel_right,
        back,
        forward,
        other,
    };

    /// `motion` with a button held is a drag.
    pub const Action = enum { press, release, motion };

    button: Button,
    action: Action,
    /// Zero-based cell, whatever numbering the terminal used.
    col: usize,
    row: usize,
    ctrl: bool = false,
    alt: bool = false,
    shift: bool = false,
};

pub const Event = union(enum) {
    key: Key,
    /// Sanitized text, borrowed from the decoder until the next `feed`.
    paste: []const u8,
    mouse: Mouse,
    /// True when the terminal gained focus.
    focus: bool,
    resize: terminal.Size,
    /// The terminal's own background, in answer to `Session.askBackground`.
    background: [3]u8,
    timeout,
    eof,
    /// A complete sequence, or a byte, that doesn't mean anything here.
    /// Truncated input isn't `unknown`: it's dropped without an event, and
    /// the byte that broke it is decoded afresh so no key is eaten.
    unknown,
};

pub const Decoder = struct {
    state: State = .ground,
    pasted: std.ArrayList(u8) = .empty,
    /// Set while a colour question is out. Only then can Esc ] open a
    /// reply; the rest of the time it's the Alt-] key and nothing waits.
    awaiting_color: bool = false,

    /// Feed one input byte. Null means the byte is part of something longer
    /// (or a key release). Only paste allocates, and `gpa` must be the same
    /// allocator across calls and at `deinit`. A `paste` event borrows the
    /// decoder's buffer, so the next `feed` invalidates it.
    pub fn feed(d: *Decoder, gpa: std.mem.Allocator, byte: u8) !?Event {
        if (d.state != .paste) d.pasted.clearRetainingCapacity();
        while (true) switch (d.state) {
            .ground => return d.ground(byte, false),
            .escape => switch (byte) {
                // The first Esc is a key in its own right; the second may
                // still introduce a sequence or an Alt key.
                0x1b => return keyEvent(.{ .code = .escape }),
                '[' => {
                    d.state = .{ .csi = .{} };
                    return null;
                },
                'O' => {
                    d.state = .{ .ss3 = .{} };
                    return null;
                },
                // Alt-Enter arrives as Esc CR, and as Esc LF from some
                // terminals, so both mean the same key here.
                '\r', '\n' => {
                    d.state = .ground;
                    return keyEvent(.{ .code = .enter, .alt = true });
                },
                ']' => {
                    if (!d.awaiting_color) {
                        d.state = .ground;
                        return d.ground(byte, true);
                    }
                    d.state = .{ .color = .{} };
                    return null;
                },
                // Everything else is an Alt key, including Alt-[ companions
                // such as Alt-] and Alt-(: string replies aren't swallowed,
                // because doing so would eat ordinary keys typed after them.
                else => {
                    d.state = .ground;
                    return d.ground(byte, true);
                },
            },
            .utf8 => |u| {
                if (byte < 0x80 or byte > 0xbf) {
                    // Broken UTF-8 shouldn't take the following key with it.
                    d.state = .ground;
                    continue;
                }
                var next = u;
                next.buf[next.len] = byte;
                next.len += 1;
                if (next.len < next.need) {
                    d.state = .{ .utf8 = next };
                    return null;
                }
                d.state = .ground;
                const bytes = next.buf[0..next.need];
                if (!std.unicode.utf8ValidateSlice(bytes)) return .unknown;
                const cp = std.unicode.utf8Decode(bytes) catch return .unknown;
                // C1 controls are valid UTF-8, but the terminal would still
                // obey them if they reached the screen.
                if (cp >= 0x80 and cp <= 0x9f) return .unknown;
                return keyEvent(.{ .code = .character, .char = cp, .alt = next.alt });
            },
            .csi => |seq| switch (d.sequence(seq, byte, false)) {
                .pending => |s| {
                    d.state = .{ .csi = s };
                    return null;
                },
                .done => |e| return e,
                .reprocess => continue,
            },
            .ss3 => |seq| switch (d.sequence(seq, byte, true)) {
                .pending => |s| {
                    d.state = .{ .ss3 = s };
                    return null;
                },
                .done => |e| return e,
                .reprocess => continue,
            },
            .color => |reply| {
                var next = reply;
                if (byte == 0x07 or (reply.escaped and byte == '\\')) {
                    d.state = .ground;
                    d.awaiting_color = false;
                    return if (reply.background()) |rgb| .{ .background = rgb } else .unknown;
                }
                if (reply.escaped) {
                    d.state = .escape;
                    continue;
                }
                if (byte == 0x1b) next.escaped = true else {
                    if (next.len < next.buf.len) next.buf[next.len] = byte;
                    next.len +|= 1;
                }
                d.state = .{ .color = next };
                return null;
            },
            .linux_fkey => {
                d.state = .ground;
                // The Linux console sends F1-F5 as Esc [ [ A-E.
                if (byte >= 'A' and byte <= 'E')
                    return keyEvent(.{ .code = functionCode(byte - 'A' + 1).? });
                continue;
            },
            .x10 => |x| {
                if (byte < 0x20) {
                    d.state = .ground;
                    continue;
                }
                var next = x;
                next.buf[next.len] = byte;
                next.len += 1;
                if (next.len < 3) {
                    d.state = .{ .x10 = next };
                    return null;
                }
                d.state = .ground;
                return legacyMouse(next.buf[0] - 32, next.buf[1] - 32, next.buf[2] - 32);
            },
            .paste => {
                const end = "\x1b[201~";
                try d.pasted.append(gpa, byte);
                if (!std.mem.endsWith(u8, d.pasted.items, end)) return null;
                d.state = .ground;
                const body = d.pasted.items[0 .. d.pasted.items.len - end.len];
                d.pasted.items.len = sanitizePaste(body).len;
                return .{ .paste = d.pasted.items };
            },
        };
    }

    /// True while an escape sequence is incomplete, so the session layer can
    /// wait briefly for the rest of it. Paste and UTF-8 don't count: a slow
    /// paste must not be cut off by the escape timeout.
    pub fn pendingEscape(d: *const Decoder) bool {
        return switch (d.state) {
            .escape, .csi, .ss3, .linux_fkey, .x10, .color => true,
            .ground, .utf8, .paste => false,
        };
    }

    /// Give up on an incomplete escape sequence. A lone Esc becomes the
    /// escape key; anything longer is reset silently. Partial UTF-8 and an
    /// open paste are left alone.
    pub fn expire(d: *Decoder) ?Event {
        switch (d.state) {
            .escape => {
                d.state = .ground;
                return keyEvent(.{ .code = .escape });
            },
            // Nothing followed, so it was typed.
            .color => |reply| {
                d.state = .ground;
                if (reply.len == 0 and !reply.escaped) return keyEvent(asciiKey(']', true));
            },
            .csi, .ss3, .linux_fkey, .x10 => d.state = .ground,
            .ground, .utf8, .paste => {},
        }
        return null;
    }

    pub fn deinit(d: *Decoder, gpa: std.mem.Allocator) void {
        d.pasted.deinit(gpa);
        d.* = .{};
    }

    /// One byte outside a sequence; `alt` means Esc preceded it.
    fn ground(d: *Decoder, byte: u8, alt: bool) ?Event {
        if (byte == 0x1b) {
            d.state = .escape;
            return null;
        }
        if (byte < 0x80) return keyEvent(asciiKey(byte, alt));
        const need = std.unicode.utf8ByteSequenceLength(byte) catch return .unknown;
        if (need == 1) return .unknown;
        var u: Utf8 = .{ .need = need, .alt = alt };
        u.buf[0] = byte;
        d.state = .{ .utf8 = u };
        return null;
    }

    /// One byte of a CSI or SS3 sequence. Both take parameters here, because
    /// older terminals send modified SS3 keys such as `Esc O 5 D`, and
    /// parameters stay separate: `1;5D` (Ctrl-Left) isn't `5D`.
    fn sequence(d: *Decoder, seq: Sequence, byte: u8, ss3: bool) Outcome {
        var s = seq;
        switch (byte) {
            0x30...0x3f => {
                if (s.intermediate_len > 0) {
                    // Parameters after an intermediate: consume to the final
                    // byte, then call the whole thing unknown.
                    s.bad = true;
                    return .{ .pending = s };
                }
                switch (byte) {
                    '0'...'9' => {
                        s.saw_params = true;
                        if (s.count <= s.params.len) {
                            const param = &s.params[s.count - 1];
                            if (param.len <= param.values.len) {
                                const slot = &param.values[param.len - 1];
                                slot.* = (slot.* orelse 0) *| 10 +| (byte - '0');
                            }
                        }
                    },
                    ';' => {
                        s.saw_params = true;
                        s.count += 1;
                    },
                    ':' => {
                        s.saw_params = true;
                        if (s.count <= s.params.len) s.params[s.count - 1].len += 1;
                    },
                    else => { // < = > ?
                        if (s.saw_params or s.private != 0) s.bad = true else s.private = byte;
                    },
                }
                return .{ .pending = s };
            },
            0x20...0x2f => {
                // rxvt puts `$` where a final byte belongs for shifted keys
                // (`Esc [ 3 $` is Shift-Delete). Reports with a real `$`
                // intermediate carry a private marker or a second parameter,
                // so a lone known key code can end the sequence here instead
                // of eating the next key as its final byte.
                if (byte == '$' and !ss3 and !s.bad and s.private == 0 and
                    s.intermediate_len == 0 and s.count == 1)
                {
                    if (s.value(0)) |v| if (tildeCode(v)) |code| {
                        d.state = .ground;
                        return .{ .done = keyEvent(.{ .code = code, .shift = true }) };
                    };
                }
                if (s.intermediate_len < s.intermediates.len)
                    s.intermediates[s.intermediate_len] = byte;
                s.intermediate_len += 1;
                return .{ .pending = s };
            },
            0x40...0x7e => {
                d.state = .ground;
                return .{ .done = d.finish(s, byte, ss3) };
            },
            else => {
                // A control byte, Esc, DEL or a UTF-8 byte can't belong to a
                // sequence. Drop the sequence and decode the byte afresh,
                // so Ctrl-C mid-sequence still lands.
                d.state = .ground;
                return .reprocess;
            },
        }
    }

    /// The final byte of a sequence. May leave the decoder mid-paste, or
    /// waiting for the rest of a legacy mouse report or console function key.
    fn finish(d: *Decoder, s: Sequence, final: u8, ss3: bool) ?Event {
        if (s.bad or s.intermediate_len > 0) return .unknown;
        if (s.private != 0) {
            if (!ss3 and s.private == '<' and (final == 'M' or final == 'm'))
                return sgrMouse(s, final == 'm');
            return .unknown; // mode reports, kitty flags, and the like
        }
        if (ss3) return ss3Key(s, final);

        switch (final) {
            '[' => {
                if (s.saw_params) return .unknown;
                d.state = .linux_fkey;
                return null;
            },
            'M' => {
                if (!s.saw_params) { // X10: three raw bytes follow
                    d.state = .{ .x10 = .{} };
                    return null;
                }
                // urxvt: Cb;Cx;Cy in decimal, Cb still offset by 32.
                const cb = plain(s, 0) orelse return .unknown;
                if (s.count != 3 or cb < 32 or cb > 32 + 255) return .unknown;
                return legacyMouse(cb - 32, plain(s, 1) orelse return .unknown, plain(s, 2) orelse return .unknown);
            },
            'I', 'O' => {
                if (s.saw_params) return .unknown;
                return .{ .focus = final == 'I' };
            },
            't' => {
                if (s.count != 3 or (s.value(0) orelse 0) != 8) return .unknown;
                const rows = plain(s, 1) orelse return .unknown;
                const cols = plain(s, 2) orelse return .unknown;
                if (rows == 0 or cols == 0) return .unknown;
                return .{ .resize = .{ .cols = cols, .rows = rows } };
            },
            'u' => return kittyKey(s),
            '~', '^', '@' => {
                const v = s.value(0) orelse return .unknown;
                if (final == '~' and v == 200 and s.count == 1) {
                    d.state = .paste;
                    d.pasted.clearRetainingCapacity();
                    return null;
                }
                if (s.released()) return null;
                if (final == '~' and v == 27) { // xterm modifyOtherKeys
                    if (s.count < 3) return .unknown;
                    return codePointKey(s.value(2) orelse return .unknown, s.mods(false));
                }
                const code = tildeCode(v) orelse return .unknown;
                var m = s.mods(false);
                if (final != '~') m.ctrl = true; // rxvt: ^ is Ctrl, @ is Ctrl-Shift
                if (final == '@') m.shift = true;
                return keyEvent(withMods(code, 0, m));
            },
            'Z' => {
                if (s.released()) return null;
                var m = s.mods(true);
                m.shift = true;
                return keyEvent(withMods(.tab, 0, m));
            },
            'A'...'D', 'F', 'H', 'P'...'S' => {
                if (s.released()) return null;
                // `CSI row;col R` is a cursor position report, not F3.
                if (final == 'R' and s.count > 1 and (s.value(0) orelse 1) != 1)
                    return .unknown;
                const code: Code = switch (final) {
                    'A' => .up,
                    'B' => .down,
                    'C' => .right,
                    'D' => .left,
                    'F' => .end,
                    'H' => .home,
                    else => functionCode(final - 'P' + 1).?,
                };
                return keyEvent(withMods(code, 0, s.mods(true)));
            },
            'a'...'d' => { // rxvt shifted arrows; the Ctrl forms are SS3
                if (s.released()) return null;
                var m = s.mods(true);
                m.shift = true;
                return keyEvent(withMods(arrow(final), 0, m));
            },
            else => return .unknown,
        }
    }
};

const State = union(enum) {
    ground,
    utf8: Utf8,
    escape,
    csi: Sequence,
    ss3: Sequence,
    linux_fkey,
    x10: X10,
    color: ColorReply,
    paste,
};

/// `11;rgb:1010/1414/1515`, up to the BEL or Esc \ that ends it.
const ColorReply = struct {
    buf: [40]u8 = undefined,
    len: usize = 0,
    escaped: bool = false,

    fn background(r: *const ColorReply) ?[3]u8 {
        if (r.len > r.buf.len) return null;
        const text = r.buf[0..r.len];
        const at = std.mem.findScalar(u8, text, ':') orelse return null;
        if (!std.mem.eql(u8, text[0..at], "11;rgb") and !std.mem.eql(u8, text[0..at], "11;rgba")) return null;
        var parts = std.mem.splitScalar(u8, text[at + 1 ..], '/');
        var rgb: [3]u8 = undefined;
        for (&rgb) |*channel| {
            const part = parts.next() orelse return null;
            if (part.len == 0 or part.len > 4) return null;
            var value: u32 = 0;
            for (part) |c| value = value * 16 + (std.fmt.charToDigit(c, 16) catch return null);
            // One to four digits, each scaled to its own full range.
            const full = (@as(u32, 1) << @intCast(4 * part.len)) - 1;
            channel.* = @intCast((value * 255 + full / 2) / full);
        }
        return rgb;
    }
};

const Utf8 = struct {
    buf: [4]u8 = @splat(0),
    len: u8 = 1,
    need: u8,
    alt: bool,
};

const X10 = struct {
    buf: [3]u8 = @splat(0),
    len: u8 = 0,
};

const Outcome = union(enum) {
    pending: Sequence,
    done: ?Event,
    reprocess,
};

/// Parameters as written, sub-parameters included: kitty needs `97:65` and
/// `2:3` apart, and a missing parameter isn't zero. Anything past the sixth
/// parameter or fourth sub-parameter (associated text, say) is counted but
/// not kept.
const Sequence = struct {
    params: [6]Param = @splat(.{}),
    count: usize = 1,
    intermediates: [4]u8 = @splat(0),
    intermediate_len: usize = 0,
    private: u8 = 0,
    saw_params: bool = false,
    bad: bool = false,

    const Param = struct {
        values: [4]?u32 = @splat(null),
        len: usize = 1,
    };

    fn value(s: Sequence, index: usize) ?u32 {
        return s.sub(index, 0);
    }

    fn sub(s: Sequence, index: usize, sub_index: usize) ?u32 {
        if (index >= s.count or index >= s.params.len) return null;
        const param = s.params[index];
        if (sub_index >= param.len or sub_index >= param.values.len) return null;
        return param.values[sub_index];
    }

    /// Kitty event type 3, on the modifier parameter.
    fn released(s: Sequence) bool {
        return (s.sub(1, 1) orelse 1) == 3;
    }

    /// The modifier parameter, where `1;5D` means Ctrl. With `legacy`, a
    /// bare `5D` also means Ctrl, as older terminals send it; `5~` is
    /// Page-Up, so tilde keys don't get that reading.
    fn mods(s: Sequence, legacy: bool) Mods {
        if (s.value(1)) |m| {
            if (m == 0) return .{};
            const bits = m - 1;
            return .{
                .shift = bits & 1 != 0,
                .alt = bits & 2 != 0,
                .ctrl = bits & 4 != 0,
            };
        }
        if (legacy and (s.value(0) orelse 0) == 5) return .{ .ctrl = true };
        return .{};
    }
};

const Mods = struct {
    ctrl: bool = false,
    alt: bool = false,
    shift: bool = false,
};

fn keyEvent(k: Key) Event {
    return .{ .key = k };
}

fn withMods(code: Code, chr: u21, m: Mods) Key {
    return .{ .code = code, .char = chr, .ctrl = m.ctrl, .alt = m.alt, .shift = m.shift };
}

fn asciiKey(byte: u8, alt: bool) Key {
    switch (byte) {
        '\r' => return .{ .code = .enter, .alt = alt },
        '\t' => return .{ .code = .tab, .alt = alt },
        0x08, 0x7f => return .{ .code = .backspace, .alt = alt },
        0x1b => return .{ .code = .escape, .alt = alt },
        0 => return withMods(.character, ' ', .{ .ctrl = true, .alt = alt }),
        0x01...0x07, 0x0a...0x0c, 0x0e...0x1a => return withMods(.character, 'a' + byte - 1, .{ .ctrl = true, .alt = alt }),
        0x1c...0x1f => return withMods(.character, "\\]^_"[byte - 0x1c], .{ .ctrl = true, .alt = alt }),
        else => return withMods(.character, byte, .{ .alt = alt }),
    }
}

fn arrow(final: u8) Code {
    return switch (final) {
        'a' => .up,
        'b' => .down,
        'c' => .right,
        else => .left,
    };
}

fn functionCode(n: u32) ?Code {
    return switch (n) {
        1 => .f1,
        2 => .f2,
        3 => .f3,
        4 => .f4,
        5 => .f5,
        6 => .f6,
        7 => .f7,
        8 => .f8,
        9 => .f9,
        10 => .f10,
        11 => .f11,
        12 => .f12,
        13 => .f13,
        14 => .f14,
        15 => .f15,
        16 => .f16,
        17 => .f17,
        18 => .f18,
        19 => .f19,
        20 => .f20,
        21 => .f21,
        22 => .f22,
        23 => .f23,
        24 => .f24,
        else => null,
    };
}

fn tildeCode(v: u32) ?Code {
    return switch (v) {
        1, 7 => .home,
        2 => .insert,
        3 => .delete,
        4, 8 => .end,
        5 => .page_up,
        6 => .page_down,
        11 => .f1,
        12 => .f2,
        13 => .f3,
        14 => .f4,
        15 => .f5,
        17 => .f6,
        18 => .f7,
        19 => .f8,
        20 => .f9,
        21 => .f10,
        23 => .f11,
        24 => .f12,
        25 => .f13,
        26 => .f14,
        28 => .f15,
        29 => .f16,
        31 => .f17,
        32 => .f18,
        33 => .f19,
        34 => .f20,
        else => null,
    };
}

fn ss3Key(s: Sequence, final: u8) ?Event {
    if (s.released()) return null;
    const m = s.mods(true);
    const code: Code = switch (final) {
        'A' => .up,
        'B' => .down,
        'C' => .right,
        'D' => .left,
        'F' => .end,
        'H' => .home,
        'P'...'S' => functionCode(final - 'P' + 1).?,
        'M' => .enter, // keypad Enter
        'a'...'d' => {
            var ctrl = m;
            ctrl.ctrl = true; // rxvt Ctrl-arrows
            return keyEvent(withMods(arrow(final), 0, ctrl));
        },
        'p'...'y' => return keyEvent(withMods(.character, '0' + final - 'p', m)),
        'j', 'k', 'l', 'm', 'n', 'o', 'X' => return keyEvent(withMods(.character, switch (final) {
            'j' => '*',
            'k' => '+',
            'l' => ',',
            'm' => '-',
            'n' => '.',
            'o' => '/',
            else => '=',
        }, m)),
        else => return .unknown,
    };
    return keyEvent(withMods(code, 0, m));
}

/// Kitty `CSI codepoint[:shifted[:base]] [; modifiers[:event]] [; text] u`.
/// The shifted code point wins when the terminal offers it, so Shift-A with
/// alternate keys reported is `A` rather than `a` plus a hint.
fn kittyKey(s: Sequence) ?Event {
    if (s.released()) return null;
    var cp = s.value(0) orelse return .unknown;
    const m = s.mods(false);
    if (m.shift and !m.ctrl and cp >= 0x20 and cp < 57344) {
        if (s.sub(0, 1)) |shifted| cp = shifted;
    }
    return codePointKey(cp, m);
}

/// A key named by code point, from kitty or `modifyOtherKeys`. Kitty's
/// private-use function and keypad keys land here too; lock keys, bare
/// modifiers and media keys have no `Code`, so they're unknown.
fn codePointKey(cp: u32, m: Mods) ?Event {
    switch (cp) {
        9 => return keyEvent(withMods(.tab, 0, m)),
        13 => return keyEvent(withMods(.enter, 0, m)),
        27 => return keyEvent(withMods(.escape, 0, m)),
        127 => return keyEvent(withMods(.backspace, 0, m)),
        57364...57387 => return keyEvent(withMods(functionCode(cp - 57363).?, 0, m)),
        57399...57408 => return keyEvent(withMods(.character, @intCast('0' + cp - 57399), m)),
        57409...57416 => {
            const chr: u21 = switch (cp) {
                57409 => '.',
                57410 => '/',
                57411 => '*',
                57412 => '-',
                57413 => '+',
                57414 => return keyEvent(withMods(.enter, 0, m)),
                57415 => '=',
                else => ',',
            };
            return keyEvent(withMods(.character, chr, m));
        },
        57417...57426 => return keyEvent(withMods(switch (cp) {
            57417 => .left,
            57418 => .right,
            57419 => .up,
            57420 => .down,
            57421 => .page_up,
            57422 => .page_down,
            57423 => .home,
            57424 => .end,
            57425 => .insert,
            else => .delete,
        }, 0, m)),
        else => {},
    }
    if (cp < 0x20 or (cp >= 0x80 and cp <= 0x9f) or cp > 0x10ffff or
        (cp >= 0xd800 and cp <= 0xdfff) or (cp >= 57344 and cp <= 57454))
        return .unknown;
    // Ctrl-A and Ctrl-a are the same key to an application, however the
    // terminal chose to spell it.
    const chr: u21 = @intCast(if (m.ctrl and cp >= 'A' and cp <= 'Z') cp + 32 else cp);
    return keyEvent(withMods(.character, chr, m));
}

/// A parameter with no sub-parameters, as numeric reports write them.
fn plain(s: Sequence, index: usize) ?u32 {
    if (index >= s.count or index >= s.params.len) return null;
    if (s.params[index].len != 1) return null;
    return s.params[index].values[0];
}

fn sgrMouse(s: Sequence, release: bool) Event {
    if (s.count != 3) return .unknown;
    const cb = plain(s, 0) orelse return .unknown;
    const col = plain(s, 1) orelse return .unknown;
    const row = plain(s, 2) orelse return .unknown;
    return mouse(cb, col, row, if (release) .release else null);
}

/// X10 and urxvt, where a release is button 3 rather than a final byte.
fn legacyMouse(cb: u32, col: u32, row: u32) Event {
    const release = cb & 64 == 0 and cb & 128 == 0 and cb & 32 == 0 and cb & 3 == 3;
    return mouse(cb, col, row, if (release) .release else null);
}

/// `forced` settles a release; otherwise the motion bit decides.
fn mouse(cb: u32, col: u32, row: u32, forced: ?Mouse.Action) Event {
    if (cb > 255 or (cb & 64 != 0 and cb & 128 != 0)) return .unknown;
    const button: Mouse.Button = if (cb & 64 != 0)
        switch (cb & 3) {
            0 => .wheel_up,
            1 => .wheel_down,
            2 => .wheel_left,
            else => .wheel_right,
        }
    else if (cb & 128 != 0)
        switch (cb & 3) {
            0 => .back,
            1 => .forward,
            else => .other,
        }
    else switch (cb & 3) {
        0 => .left,
        1 => .middle,
        2 => .right,
        else => .none,
    };
    return .{
        .mouse = .{
            .button = button,
            .action = forced orelse if (cb & 32 != 0) .motion else .press,
            // Reports are one-based; a stray zero shouldn't wrap.
            .col = col -| 1,
            .row = row -| 1,
            .shift = cb & 4 != 0,
            .alt = cb & 8 != 0,
            .ctrl = cb & 16 != 0,
        },
    };
}

/// Paste happens in place: CRLF and lone CR become one newline rather than
/// a blank line, and controls or broken UTF-8 drop out without losing the
/// rest of the paste. Escapes can't survive, so pasted text can't drive the
/// terminal when it's drawn.
pub fn sanitizePaste(bytes: []u8) []u8 {
    var out: usize = 0;
    var i: usize = 0;
    while (i < bytes.len) {
        const c = bytes[i];
        if (c == '\r') {
            bytes[out] = '\n';
            out += 1;
            i += if (i + 1 < bytes.len and bytes[i + 1] == '\n') 2 else 1;
        } else if (c < 0x80) {
            if (c == '\n' or c == '\t' or (c >= 0x20 and c != 0x7f)) {
                bytes[out] = c;
                out += 1;
            }
            i += 1;
        } else {
            const n = std.unicode.utf8ByteSequenceLength(c) catch {
                i += 1;
                continue;
            };
            if (i + n > bytes.len or !std.unicode.utf8ValidateSlice(bytes[i..][0..n])) {
                i += 1;
                continue;
            }
            const cp = std.unicode.utf8Decode(bytes[i..][0..n]) catch unreachable;
            if (cp < 0x80 or cp > 0x9f) {
                std.mem.copyForwards(u8, bytes[out..], bytes[i..][0..n]);
                out += n;
            }
            i += n;
        }
    }
    return bytes[0..out];
}

const testing = std.testing;

/// Feed a whole spelling and insist it meant exactly one thing, so a test
/// can't pass by quietly dropping a second event on the floor.
fn one(d: *Decoder, bytes: []const u8) !Event {
    var found: ?Event = null;
    for (bytes) |b| {
        if (try d.feed(testing.allocator, b)) |e| {
            try testing.expect(found == null);
            found = e;
        }
    }
    return found.?;
}

fn none(d: *Decoder, bytes: []const u8) !void {
    for (bytes) |b| try testing.expectEqual(@as(?Event, null), try d.feed(testing.allocator, b));
}

fn expectKey(d: *Decoder, bytes: []const u8, expected: Key) !void {
    try testing.expectEqual(Event{ .key = expected }, try one(d, bytes));
}

test "plain bytes keep their character, controls become ctrl plus a letter" {
    var d: Decoder = .{};
    defer d.deinit(testing.allocator);
    try expectKey(&d, "a", .{ .code = .character, .char = 'a' });
    try expectKey(&d, "A", .{ .code = .character, .char = 'A' });
    try expectKey(&d, " ", .{ .code = .character, .char = ' ' });
    try expectKey(&d, "\x03", .{ .code = .character, .char = 'c', .ctrl = true });
    try expectKey(&d, "\x01", .{ .code = .character, .char = 'a', .ctrl = true });
    // LF isn't Enter: Ctrl-J is how a newline gets into a draft.
    try expectKey(&d, "\n", .{ .code = .character, .char = 'j', .ctrl = true });
    try expectKey(&d, "\r", .{ .code = .enter });
    try expectKey(&d, "\t", .{ .code = .tab });
    try expectKey(&d, "\x1f", .{ .code = .character, .char = '_', .ctrl = true });
    try expectKey(&d, "\x00", .{ .code = .character, .char = ' ', .ctrl = true });
    // Terminals disagree about which byte Backspace is.
    try expectKey(&d, "\x7f", .{ .code = .backspace });
    try expectKey(&d, "\x08", .{ .code = .backspace });
}

test "UTF-8 arrives whole, and broken UTF-8 doesn't eat the next key" {
    var d: Decoder = .{};
    defer d.deinit(testing.allocator);
    try expectKey(&d, "界", .{ .code = .character, .char = '界' });
    try expectKey(&d, "é", .{ .code = .character, .char = 'é' });
    try expectKey(&d, "\xf0\x9f\x99\x82", .{ .code = .character, .char = 0x1f642 });
    try testing.expectEqual(Event.unknown, try one(&d, "\xc2\x85")); // C1 control
    try testing.expectEqual(Event.unknown, try one(&d, "\xff"));
    try testing.expectEqual(Event.unknown, try one(&d, "\xed\xa0\x80")); // surrogate
    try testing.expectEqual(Event.unknown, try one(&d, "\xc0\x80")); // overlong

    try none(&d, "\xc3");
    try testing.expect(!d.pendingEscape()); // half a character isn't an escape
    try expectKey(&d, "x", .{ .code = .character, .char = 'x' });
    try none(&d, "\xe7\x95");
    // The escape timeout leaves half a character where it is.
    try testing.expectEqual(@as(?Event, null), d.expire());
    try expectKey(&d, "\x8c", .{ .code = .character, .char = '界' });
}

test "Esc prefixes Alt keys, and a lone Esc expires into the escape key" {
    var d: Decoder = .{};
    defer d.deinit(testing.allocator);
    try expectKey(&d, "\x1bb", .{ .code = .character, .char = 'b', .alt = true });
    try expectKey(&d, "\x1bf", .{ .code = .character, .char = 'f', .alt = true });
    try expectKey(&d, "\x1b<", .{ .code = .character, .char = '<', .alt = true });
    try expectKey(&d, "\x1b]", .{ .code = .character, .char = ']', .alt = true });
    try expectKey(&d, "\x1b\r", .{ .code = .enter, .alt = true });
    try expectKey(&d, "\x1b\n", .{ .code = .enter, .alt = true });
    try expectKey(&d, "\x1b\x7f", .{ .code = .backspace, .alt = true });
    try expectKey(&d, "\x1b\t", .{ .code = .tab, .alt = true });
    try expectKey(&d, "\x1b\x03", .{ .code = .character, .char = 'c', .ctrl = true, .alt = true });
    try expectKey(&d, "\x1b界", .{ .code = .character, .char = '界', .alt = true });

    try none(&d, "\x1b");
    try testing.expect(d.pendingEscape());
    try testing.expectEqual(@as(?Event, keyEvent(.{ .code = .escape })), d.expire());
    try testing.expect(!d.pendingEscape());
    try testing.expectEqual(@as(?Event, null), d.expire());

    // Esc Esc is an escape key followed by a live prefix, not one lost key.
    try none(&d, "\x1b");
    try testing.expectEqual(@as(?Event, keyEvent(.{ .code = .escape })), try d.feed(testing.allocator, 0x1b));
    try expectKey(&d, "[A", .{ .code = .up });

    // A truncated sequence resets silently, and typing carries on.
    try none(&d, "\x1b[1;5");
    try testing.expect(d.pendingEscape());
    try testing.expectEqual(@as(?Event, null), d.expire());
    try expectKey(&d, "a", .{ .code = .character, .char = 'a' });
    try none(&d, "\x1bO");
    try testing.expectEqual(@as(?Event, null), d.expire());
    try expectKey(&d, "a", .{ .code = .character, .char = 'a' });
}

test "CSI and SS3 keys carry their modifiers, in every spelling we meet" {
    var d: Decoder = .{};
    defer d.deinit(testing.allocator);
    try expectKey(&d, "\x1b[A", .{ .code = .up });
    try expectKey(&d, "\x1b[B", .{ .code = .down });
    try expectKey(&d, "\x1b[C", .{ .code = .right });
    try expectKey(&d, "\x1b[H", .{ .code = .home });
    try expectKey(&d, "\x1b[F", .{ .code = .end });
    try expectKey(&d, "\x1b[1;5D", .{ .code = .left, .ctrl = true });
    try expectKey(&d, "\x1b[5D", .{ .code = .left, .ctrl = true }); // older terminals
    try expectKey(&d, "\x1b[1;3D", .{ .code = .left, .alt = true });
    try expectKey(&d, "\x1b[1;6D", .{ .code = .left, .ctrl = true, .shift = true });
    try expectKey(&d, "\x1b[;5D", .{ .code = .left, .ctrl = true });
    try expectKey(&d, "\x1b[1;5H", .{ .code = .home, .ctrl = true });
    try expectKey(&d, "\x1b[3~", .{ .code = .delete });
    try expectKey(&d, "\x1b[3;5~", .{ .code = .delete, .ctrl = true });
    try expectKey(&d, "\x1b[2~", .{ .code = .insert });
    try expectKey(&d, "\x1b[5~", .{ .code = .page_up }); // 5 isn't Ctrl here
    try expectKey(&d, "\x1b[6;5~", .{ .code = .page_down, .ctrl = true });
    try expectKey(&d, "\x1b[7~", .{ .code = .home });
    try expectKey(&d, "\x1b[8~", .{ .code = .end });
    try expectKey(&d, "\x1b[Z", .{ .code = .tab, .shift = true });
    try expectKey(&d, "a", .{ .code = .character, .char = 'a' });

    try expectKey(&d, "\x1bOA", .{ .code = .up });
    try expectKey(&d, "\x1bOH", .{ .code = .home });
    try expectKey(&d, "\x1bO5D", .{ .code = .left, .ctrl = true });
    try expectKey(&d, "\x1bOP", .{ .code = .f1 });
    try expectKey(&d, "\x1bOS", .{ .code = .f4 });
    try expectKey(&d, "\x1bOp", .{ .code = .character, .char = '0' });
    try expectKey(&d, "\x1bOM", .{ .code = .enter });
    try expectKey(&d, "\x1bOa", .{ .code = .up, .ctrl = true }); // rxvt
    try expectKey(&d, "\x1b[a", .{ .code = .up, .shift = true });
    try expectKey(&d, "\x1b[3$", .{ .code = .delete, .shift = true });
    try expectKey(&d, "a", .{ .code = .character, .char = 'a' }); // $ ate nothing
    try expectKey(&d, "\x1b[3^", .{ .code = .delete, .ctrl = true });
    try expectKey(&d, "\x1b[[A", .{ .code = .f1 }); // Linux console
    try expectKey(&d, "\x1b[[E", .{ .code = .f5 });
}

test "function keys, kitty keys and modifyOtherKeys" {
    var d: Decoder = .{};
    defer d.deinit(testing.allocator);
    try expectKey(&d, "\x1b[11~", .{ .code = .f1 });
    try expectKey(&d, "\x1b[15~", .{ .code = .f5 });
    try expectKey(&d, "\x1b[17;5~", .{ .code = .f6, .ctrl = true });
    try expectKey(&d, "\x1b[24~", .{ .code = .f12 });
    try expectKey(&d, "\x1b[34~", .{ .code = .f20 });
    try expectKey(&d, "\x1b[1;5P", .{ .code = .f1, .ctrl = true });
    try expectKey(&d, "\x1b[1;2R", .{ .code = .f3, .shift = true });
    try testing.expectEqual(Event.unknown, try one(&d, "\x1b[12;40R")); // cursor report

    try expectKey(&d, "\x1b[13u", .{ .code = .enter });
    try expectKey(&d, "\x1b[13;2u", .{ .code = .enter, .shift = true });
    try expectKey(&d, "\x1b[13;5u", .{ .code = .enter, .ctrl = true });
    try expectKey(&d, "\x1b[9;2u", .{ .code = .tab, .shift = true });
    try expectKey(&d, "\x1b[127u", .{ .code = .backspace });
    try expectKey(&d, "\x1b[27u", .{ .code = .escape });
    try expectKey(&d, "\x1b[99;5u", .{ .code = .character, .char = 'c', .ctrl = true });
    try expectKey(&d, "\x1b[67;5u", .{ .code = .character, .char = 'c', .ctrl = true });
    try expectKey(&d, "\x1b[97:65;2u", .{ .code = .character, .char = 'A', .shift = true });
    try expectKey(&d, "\x1b[97;;97u", .{ .code = .character, .char = 'a' }); // associated text
    try expectKey(&d, "\x1b[57376u", .{ .code = .f13 });
    try expectKey(&d, "\x1b[57414u", .{ .code = .enter }); // keypad
    try expectKey(&d, "\x1b[57400;5u", .{ .code = .character, .char = '1', .ctrl = true });
    try expectKey(&d, "\x1b[27;2;13~", .{ .code = .enter, .shift = true });
    try expectKey(&d, "\x1b[27;5;106~", .{ .code = .character, .char = 'j', .ctrl = true });

    // A release isn't a second press, and it doesn't swallow what follows.
    try expectKey(&d, "\x1b[13;2:2u", .{ .code = .enter, .shift = true }); // repeat
    try none(&d, "\x1b[13;2:3u");
    try none(&d, "\x1b[1;5:3D");
    try none(&d, "\x1b[3;1:3~");
    try expectKey(&d, "a", .{ .code = .character, .char = 'a' });
    try testing.expectEqual(Event.unknown, try one(&d, "\x1b[1114112u")); // past Unicode
    try testing.expectEqual(Event.unknown, try one(&d, "\x1b[55296u")); // surrogate
    try testing.expectEqual(Event.unknown, try one(&d, "\x1b[57358u")); // Caps Lock
    try testing.expectEqual(Event.unknown, try one(&d, "\x1b[u"));
}

test "bracketed paste survives split reads and comes back sanitized" {
    var d: Decoder = .{};
    defer d.deinit(testing.allocator);
    // The end marker arrives a byte at a time, and the paste itself holds a
    // colour sequence and a near-miss end marker.
    try none(&d, "\x1b[200~a\r\nb\x1b[31m c\x1b[201");
    try testing.expect(!d.pendingEscape());
    try none(&d, "x\x1b[20");
    const event = try one(&d, "1~");
    try testing.expectEqualStrings("a\nb[31m c[201x", event.paste);
    try expectKey(&d, "a", .{ .code = .character, .char = 'a' });
    try testing.expectEqual(@as(usize, 0), d.pasted.items.len); // the borrow ended

    try testing.expectEqualStrings("", (try one(&d, "\x1b[200~\x1b[201~")).paste);
    // The escape timeout must not cut off a slow paste.
    try none(&d, "\x1b[200~half");
    try testing.expectEqual(@as(?Event, null), d.expire());
    try testing.expectEqualStrings("half typed", (try one(&d, " typed\x1b[201~")).paste);
    try testing.expectEqual(Event.unknown, try one(&d, "\x1b[201~")); // stray end
}

test "paste keeps its text without blank lines or terminal controls" {
    var bytes = "a\r\nb\rc\x1b[31m\t\x7f\xff\xc2\x85界\x00end".*;
    try testing.expectEqualStrings("a\nb\nc[31m\t界end", sanitizePaste(&bytes));
}

test "a colour reply is read only when asked for, and never eats Alt-]" {
    var d: Decoder = .{};
    defer d.deinit(testing.allocator);
    const alt: Key = .{ .code = .character, .char = ']', .alt = true };
    try expectKey(&d, "\x1b]", alt);

    for ([_][]const u8{ "\x1b]11;rgb:1010/1414/1515\x1b\\", "\x1b]11;rgb:10/14/15\x07", "\x1b]11;rgba:1010/1414/1515/ffff\x07" }) |reply| {
        d.awaiting_color = true;
        try testing.expectEqual(Event{ .background = .{ 16, 20, 21 } }, try one(&d, reply));
        try testing.expect(!d.awaiting_color);
        try expectKey(&d, "\x1b]", alt);
    }
    // Typed while the answer is still out.
    d.awaiting_color = true;
    try none(&d, "\x1b]");
    try testing.expect(d.pendingEscape());
    try testing.expectEqual(@as(?Event, keyEvent(alt)), d.expire());
    try testing.expect(d.awaiting_color);
    // Half an answer, or one that isn't a colour, changes nothing.
    try none(&d, "\x1b]11;rgb:10");
    try testing.expectEqual(@as(?Event, null), d.expire());
    try expectKey(&d, "a", .{ .code = .character, .char = 'a' });
    for ([_][]const u8{ "\x1b]11;?\x07", "\x1b]10;rgb:1/2/3\x07", "\x1b]11;rgb:zz/1/1\x07", "\x1b]11;rgb:1/2\x07", "\x1b]" ++ "11;rgb:0000000000000000000000000000000000000000000000\x07" }) |bad| {
        d.awaiting_color = true;
        try testing.expectEqual(Event.unknown, try one(&d, bad));
    }
}

test "mouse, focus and size reports" {
    var d: Decoder = .{};
    defer d.deinit(testing.allocator);
    try testing.expectEqual(Event{ .focus = true }, try one(&d, "\x1b[I"));
    try testing.expectEqual(Event{ .focus = false }, try one(&d, "\x1b[O"));
    try testing.expectEqual(
        Event{ .resize = .{ .cols = 80, .rows = 24 } },
        try one(&d, "\x1b[8;24;80t"),
    );
    try testing.expectEqual(Event{ .mouse = .{
        .button = .left,
        .action = .press,
        .col = 9,
        .row = 4,
    } }, try one(&d, "\x1b[<0;10;5M"));
    try testing.expectEqual(Event{ .mouse = .{
        .button = .left,
        .action = .release,
        .col = 9,
        .row = 4,
    } }, try one(&d, "\x1b[<0;10;5m"));
    try testing.expectEqual(Event{ .mouse = .{
        .button = .wheel_down,
        .action = .press,
        .col = 0,
        .row = 0,
        .ctrl = true,
    } }, try one(&d, "\x1b[<81;1;1M"));
    try testing.expectEqual(Event{ .mouse = .{
        .button = .none,
        .action = .motion,
        .col = 2,
        .row = 3,
    } }, try one(&d, "\x1b[<35;3;4M"));
    try testing.expectEqual(Event{ .mouse = .{
        .button = .right,
        .action = .motion,
        .col = 2,
        .row = 3,
        .shift = true,
        .alt = true,
    } }, try one(&d, "\x1b[<46;3;4M"));
    try testing.expectEqual(Event{ .mouse = .{
        .button = .back,
        .action = .press,
        .col = 0,
        .row = 0,
    } }, try one(&d, "\x1b[<128;0;0M")); // a zero coordinate doesn't wrap
    // X10 and urxvt, so their reports don't turn into typed characters.
    try testing.expectEqual(Event{ .mouse = .{
        .button = .left,
        .action = .press,
        .col = 9,
        .row = 4,
    } }, try one(&d, "\x1b[M\x20\x2a\x25"));
    try testing.expectEqual(Event{ .mouse = .{
        .button = .none,
        .action = .release,
        .col = 9,
        .row = 4,
    } }, try one(&d, "\x1b[35;10;5M"));
    try testing.expectEqual(Event.unknown, try one(&d, "\x1b[<0;10M"));
    try testing.expectEqual(Event.unknown, try one(&d, "\x1b[<192;1;1M"));
}

test "malformed and unknown input costs one event at most, never a key" {
    var d: Decoder = .{};
    defer d.deinit(testing.allocator);
    try testing.expectEqual(Event.unknown, try one(&d, "\x1b[?25l"));
    try testing.expectEqual(Event.unknown, try one(&d, "\x1b[>4;2m"));
    try testing.expectEqual(Event.unknown, try one(&d, "\x1b[?25;1$y")); // $ intermediate
    try testing.expectEqual(Event.unknown, try one(&d, "\x1b[1 q"));
    try testing.expectEqual(Event.unknown, try one(&d, "\x1b[1 2A")); // params too late
    try testing.expectEqual(Event.unknown, try one(&d, "\x1b[999~"));
    try testing.expectEqual(Event.unknown, try one(&d, "\x1b[6n"));
    try testing.expectEqual(Event.unknown, try one(&d, "\x1bOg"));
    try expectKey(&d, "a", .{ .code = .character, .char = 'a' });

    // Ctrl-C or Esc in the middle of a sequence is decoded, not eaten.
    try none(&d, "\x1b[1;5");
    try expectKey(&d, "\x03", .{ .code = .character, .char = 'c', .ctrl = true });
    try none(&d, "\x1b[1;");
    try expectKey(&d, "\x1b[A", .{ .code = .up });
    try none(&d, "\x1b[[");
    try expectKey(&d, "a", .{ .code = .character, .char = 'a' });
    try none(&d, "\x1b[M\x20");
    try expectKey(&d, "\x03", .{ .code = .character, .char = 'c', .ctrl = true });

    // Numbers saturate instead of wrapping round to a key we know.
    try testing.expectEqual(Event.unknown, try one(&d, "\x1b[99999999999999999999~"));
    try testing.expectEqual(Event.unknown, try one(&d, "\x1b[1;2;3;4;5;6;7;8t"));
    // A long parameter list still ends at its final byte.
    try expectKey(&d, "\x1b[97;1;97:98:99:100:101:102:103u", .{ .code = .character, .char = 'a' });
    try expectKey(&d, "b", .{ .code = .character, .char = 'b' });
}
