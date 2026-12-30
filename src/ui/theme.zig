//! The predefined themes, and the transcript shading they colour.
//!
//! A theme is a palette, not a coat of paint over the terminal. The
//! canvas resolves mcode's named and indexed colours through it at
//! write time, so the composer, syntax, links, usage charts and this
//! picker all move together, and a transcript kept for resize comes
//! back in the new scheme. Replies keep the terminal's own foreground
//! and background, because mcode lives in scrollback rather than on a
//! screen of its own; a light theme therefore wants a light terminal,
//! and the picker says which is which. Block backgrounds are the one
//! surface mcode does own, so each theme derives them from its base:
//! routine work barely lifts off it, and only prompts and trouble
//! keep a hue.
//!
//! No theme is the default, and it isn't a scheme with the colours
//! filled in: the terminal keeps deciding, exactly as it did before
//! themes existed.

const std = @import("std");
const tui = @import("tui");

/// How transcript blocks get their backgrounds. `NO_COLOR` turns the
/// shading off; a terminal that doesn't claim truecolor gets the
/// nearest entry in the 256-colour cube instead of a colour it may
/// only approximate or drop.
pub const Shading = enum {
    none,
    indexed,
    rgb,

    pub fn detect(no_color: ?[]const u8, colorterm: ?[]const u8) Shading {
        if (no_color) |v| if (v.len > 0) return .none;
        const claimed = colorterm orelse return .indexed;
        return if (std.mem.eql(u8, claimed, "truecolor") or std.mem.eql(u8, claimed, "24bit")) .rgb else .indexed;
    }
};

/// What a transcript block is, which picks its background. Replies
/// have none, so prose sits on the terminal's own.
pub const Block = enum {
    user,
    running,
    ok,
    agent,
    failed,
    notice,
    question,
    shell,

    /// The unthemed backgrounds, in the same hierarchy `themed`
    /// builds. A check mark already says a tool succeeded, so the
    /// shade under it doesn't repeat that in green across the whole
    /// transcript; finished work shares one quiet neutral, and
    /// colour is left for the blocks worth finding again.
    pub fn rgb(c: Block) [3]u8 {
        return switch (c) {
            .user => .{ 38, 35, 48 },
            .running => .{ 30, 32, 38 },
            .ok, .agent, .shell => .{ 26, 29, 30 },
            .failed => .{ 46, 29, 33 },
            .notice => .{ 44, 37, 25 },
            .question => .{ 25, 38, 40 },
        };
    }

    /// The 256-colour cube has few dark tints, so most kinds share
    /// greys there and lean on their icons.
    fn indexed(c: Block) u8 {
        return switch (c) {
            .user, .notice, .question => 236,
            .failed => 52,
            .running => 235,
            .ok, .agent, .shell => 234,
        };
    }

    /// This kind's background under a theme, derived from the base
    /// rather than the surface. Published surfaces suit small panels;
    /// a block runs the full transcript width and consecutive tools
    /// stack into one slab, so starting there and tinting toward a
    /// pastel made routine work the brightest thing on screen.
    /// Finished work takes a little of the surface and no hue at all,
    /// running work takes more because it's live, and prompts and
    /// trouble lean toward their colour. Yellow and cyan are already
    /// light, so they need less of it than red does.
    fn themed(c: Block, t: *const Theme) [3]u8 {
        const routine = blend(channels(t.base), channels(t.surface), 38);
        const live = blend(channels(t.base), channels(t.surface), 62);
        return switch (c) {
            .user => blend(live, channels(t.purple), 8),
            .running => live,
            .ok, .agent, .shell => routine,
            .failed => blend(routine, channels(t.red), 14),
            .notice => blend(routine, channels(t.yellow), 8),
            .question => blend(routine, channels(t.cyan), 10),
        };
    }
};

pub const Theme = struct {
    /// What settings stores, so it stays put when a name is reworded.
    id: []const u8,
    name: []const u8,
    about: []const u8,
    /// The theme's own background. Only the picker's preview paints
    /// it; the real transcript leaves that to the terminal.
    base: u24,
    /// The raised surface transcript shades lean toward.
    surface: u24,
    text: u24,
    muted: u24,
    red: u24,
    orange: u24,
    yellow: u24,
    green: u24,
    teal: u24,
    cyan: u24,
    blue: u24,
    lavender: u24,
    purple: u24,
    pink: u24,
};

pub const terminal_id = "terminal";
pub const terminal_about = "Your terminal decides · mcode only shades the blocks";

/// The schemes people already have in their editors, with their own
/// published colours. A few run short of hues — Nord has no pink,
/// Rosé Pine no green — and those roles take the nearest colour the
/// scheme does have rather than an invented one. Light schemes come
/// last, together.
pub const themes = [_]Theme{
    .{ .id = "catppuccin-mocha", .name = "Catppuccin Mocha", .about = "Dark pastel · for a dark terminal", .base = 0x1e1e2e, .surface = 0x313244, .text = 0xcdd6f4, .muted = 0x9399b2, .red = 0xf38ba8, .orange = 0xfab387, .yellow = 0xf9e2af, .green = 0xa6e3a1, .teal = 0x94e2d5, .cyan = 0x89dceb, .blue = 0x89b4fa, .lavender = 0xb4befe, .purple = 0xcba6f7, .pink = 0xf5c2e7 },
    .{ .id = "dracula", .name = "Dracula", .about = "Dark and vivid · for a dark terminal", .base = 0x282a36, .surface = 0x44475a, .text = 0xf8f8f2, .muted = 0x6272a4, .red = 0xff5555, .orange = 0xffb86c, .yellow = 0xf1fa8c, .green = 0x50fa7b, .teal = 0x8be9fd, .cyan = 0x8be9fd, .blue = 0xbd93f9, .lavender = 0xbd93f9, .purple = 0xbd93f9, .pink = 0xff79c6 },
    .{ .id = "tokyo-night", .name = "Tokyo Night", .about = "Dark blue, neon signs · for a dark terminal", .base = 0x1a1b26, .surface = 0x292e42, .text = 0xc0caf5, .muted = 0x737aa2, .red = 0xf7768e, .orange = 0xff9e64, .yellow = 0xe0af68, .green = 0x9ece6a, .teal = 0x73daca, .cyan = 0x7dcfff, .blue = 0x7aa2f7, .lavender = 0xbb9af7, .purple = 0x9d7cd8, .pink = 0xff007c },
    .{ .id = "nord", .name = "Nord", .about = "Dark, arctic and muted · for a dark terminal", .base = 0x2e3440, .surface = 0x3b4252, .text = 0xd8dee9, .muted = 0x7b88a1, .red = 0xbf616a, .orange = 0xd08770, .yellow = 0xebcb8b, .green = 0xa3be8c, .teal = 0x8fbcbb, .cyan = 0x88c0d0, .blue = 0x81a1c1, .lavender = 0xb48ead, .purple = 0xb48ead, .pink = 0xb48ead },
    .{ .id = "rose-pine", .name = "Rosé Pine", .about = "Dark, soft rose and pine · for a dark terminal", .base = 0x191724, .surface = 0x26233a, .text = 0xe0def4, .muted = 0x908caa, .red = 0xeb6f92, .orange = 0xf6c177, .yellow = 0xf6c177, .green = 0x9ccfd8, .teal = 0x31748f, .cyan = 0x9ccfd8, .blue = 0x31748f, .lavender = 0xc4a7e7, .purple = 0xc4a7e7, .pink = 0xebbcba },
    .{ .id = "gruvbox-dark", .name = "Gruvbox Dark", .about = "Dark, warm and retro · for a dark terminal", .base = 0x282828, .surface = 0x3c3836, .text = 0xebdbb2, .muted = 0xa89984, .red = 0xfb4934, .orange = 0xfe8019, .yellow = 0xfabd2f, .green = 0xb8bb26, .teal = 0x8ec07c, .cyan = 0x8ec07c, .blue = 0x83a598, .lavender = 0xd3869b, .purple = 0xd3869b, .pink = 0xd3869b },
    .{ .id = "one-dark", .name = "One Dark", .about = "Dark, plainspoken · for a dark terminal", .base = 0x282c34, .surface = 0x353b45, .text = 0xabb2bf, .muted = 0x7f848e, .red = 0xe06c75, .orange = 0xd19a66, .yellow = 0xe5c07b, .green = 0x98c379, .teal = 0x56b6c2, .cyan = 0x56b6c2, .blue = 0x61afef, .lavender = 0xc678dd, .purple = 0xc678dd, .pink = 0xe06c75 },
    .{ .id = "solarized-dark", .name = "Solarized Dark", .about = "Dark, low contrast on purpose · for a dark terminal", .base = 0x002b36, .surface = 0x073642, .text = 0x93a1a1, .muted = 0x657b83, .red = 0xdc322f, .orange = 0xcb4b16, .yellow = 0xb58900, .green = 0x859900, .teal = 0x2aa198, .cyan = 0x2aa198, .blue = 0x268bd2, .lavender = 0x6c71c4, .purple = 0x6c71c4, .pink = 0xd33682 },
    .{ .id = "catppuccin-latte", .name = "Catppuccin Latte", .about = "Light pastel · wants a light terminal", .base = 0xeff1f5, .surface = 0xdce0e8, .text = 0x4c4f69, .muted = 0x6c6f85, .red = 0xd20f39, .orange = 0xfe640b, .yellow = 0xdf8e1d, .green = 0x40a02b, .teal = 0x179299, .cyan = 0x04a5e5, .blue = 0x1e66f5, .lavender = 0x7287fd, .purple = 0x8839ef, .pink = 0xea76cb },
    .{ .id = "solarized-light", .name = "Solarized Light", .about = "Light, low contrast on purpose · wants a light terminal", .base = 0xfdf6e3, .surface = 0xeee8d5, .text = 0x586e75, .muted = 0x657b83, .red = 0xdc322f, .orange = 0xcb4b16, .yellow = 0xb58900, .green = 0x859900, .teal = 0x2aa198, .cyan = 0x2aa198, .blue = 0x268bd2, .lavender = 0x6c71c4, .purple = 0x6c71c4, .pink = 0xd33682 },
};

/// Every id settings accepts, for the error that rejects another one.
pub const ids = blk: {
    var text: []const u8 = terminal_id;
    for (themes) |t| text = text ++ ", " ++ t.id;
    break :blk text;
};

pub fn find(id: []const u8) ?*const Theme {
    for (&themes) |*t| if (std.mem.eql(u8, t.id, id)) return t;
    return null;
}

pub fn known(id: []const u8) bool {
    return std.mem.eql(u8, id, terminal_id) or find(id) != null;
}

pub fn nameOf(id: ?[]const u8) []const u8 {
    const t = find(id orelse return "Terminal") orelse return "Terminal";
    return t.name;
}

var active: ?*const Theme = null;
var depth: Shading = .indexed;

/// Startup says what the terminal can show. A theme already in use is
/// installed again at that depth, so the order here doesn't matter.
pub fn setShading(wanted: Shading) void {
    depth = wanted;
    use(active);
}

pub fn shading() Shading {
    return depth;
}

pub fn current() ?*const Theme {
    return active;
}

/// Puts a theme in force, or hands the colours back to the terminal.
/// Drawing code doesn't hear about it; the canvas resolves what it
/// already drew through whichever palette is installed when it writes.
pub fn use(t: ?*const Theme) void {
    active = t;
    tui.setPalette(if (t) |theme| palette(theme) else null);
}

/// mcode's colours as a canvas palette. The indexed entries are the
/// ones the interface actually draws with — the lavender frame, the
/// pink banner, blue paths, syntax from a language server, the usage
/// charts — and a scheme that missed one would leave a stray colour
/// from the terminal's cube sitting in the middle of it.
fn palette(t: *const Theme) tui.Palette {
    var p: tui.Palette = .{
        .black = ink(t.surface),
        .red = ink(t.red),
        .green = ink(t.green),
        .yellow = ink(t.yellow),
        .blue = ink(t.blue),
        .magenta = ink(t.purple),
        .cyan = ink(t.cyan),
        .white = ink(t.text),
    };
    const entries = .{
        .{ 75, t.blue }, // file paths, input tokens
        .{ 78, t.green }, // a usage chart part
        .{ 79, t.teal }, // commands, constants, cache
        .{ 110, t.lavender }, // properties
        .{ 141, t.lavender }, // composer frame, reply bullet
        .{ 180, t.orange }, // parameters
        .{ 203, t.red }, // a usage chart part
        .{ 209, t.orange }, // a usage chart part
        .{ 212, t.pink }, // banner, headings, shell frame
        .{ 215, t.orange }, // running subagents, output tokens
        .{ 221, t.yellow }, // queued tasks, a usage chart part
        .{ 240, t.muted }, // free context
        .{ 253, t.text }, // text on a shaded block
    };
    inline for (entries) |entry| p.indexed[entry[0]] = ink(entry[1]);
    return p;
}

/// A theme colour at the depth this terminal claimed.
pub fn ink(color: u24) tui.Color {
    return colorAt(channels(color), depth);
}

fn colorAt(rgb: [3]u8, shading_: Shading) tui.Color {
    return if (shading_ == .rgb) .{ .rgb = rgb } else .{ .indexed = nearest(rgb) };
}

/// The background for one kind of block under the theme in force.
pub fn shade(block: Block) ?tui.Shade {
    return shadeAt(block, depth);
}

pub fn shadeAt(block: Block, shading_: Shading) ?tui.Shade {
    if (shading_ == .none) return null;
    const t = active orelse return switch (shading_) {
        .none => unreachable,
        .indexed => .{ .bg = .{ .indexed = block.indexed() }, .fg = .{ .indexed = 253 } },
        .rgb => .{ .bg = .{ .rgb = block.rgb() }, .fg = .{ .rgb = .{ 222, 222, 228 } } },
    };
    return .{ .bg = colorAt(block.themed(t), shading_), .fg = colorAt(channels(t.text), shading_) };
}

/// The theme's own background and text, for the picker's preview. The
/// preview needs it because the transcript behind the panel is still
/// sitting on the terminal's background, which a light scheme on a
/// dark terminal wouldn't be judged fairly against.
pub fn page(t: ?*const Theme) ?tui.Shade {
    if (depth == .none) return null;
    const theme = t orelse return null;
    return .{ .bg = colorAt(channels(theme.base), depth), .fg = colorAt(channels(theme.text), depth) };
}

fn channels(color: u24) [3]u8 {
    return .{ @intCast(color >> 16), @truncate(color >> 8), @truncate(color) };
}

fn blend(a: [3]u8, b: [3]u8, percent: u16) [3]u8 {
    var out: [3]u8 = undefined;
    for (0..3) |i| out[i] = @intCast((@as(u16, a[i]) * (100 - percent) + @as(u16, b[i]) * percent + 50) / 100);
    return out;
}

/// The closest entry in the 256-colour cube or its grey ramp. The
/// first sixteen stay out of it: the terminal's theme owns those,
/// which is the thing a theme here is trying to get away from.
fn nearest(rgb: [3]u8) u8 {
    const levels = [_]u8{ 0, 95, 135, 175, 215, 255 };
    var best: u8 = 16;
    var best_distance: i32 = std.math.maxInt(i32);
    for (16..256) |n| {
        const c: [3]u8 = if (n < 232) .{
            levels[(n - 16) / 36],
            levels[(n - 16) / 6 % 6],
            levels[(n - 16) % 6],
        } else @splat(@intCast(8 + 10 * (n - 232)));
        var distance: i32 = 0;
        for (0..3) |i| {
            const d: i32 = @as(i32, rgb[i]) - c[i];
            distance += d * d;
        }
        if (distance < best_distance) {
            best_distance = distance;
            best = @intCast(n);
        }
    }
    return best;
}

test "themes are findable, readable on their blocks, and leave the terminal alone" {
    const testing = std.testing;
    defer use(null);
    defer setShading(.indexed);
    setShading(.indexed);

    for (themes, 0..) |t, i| {
        try testing.expect(known(t.id));
        try testing.expectEqualStrings(t.name, nameOf(t.id));
        for (themes[0..i]) |other| try testing.expect(!std.mem.eql(u8, t.id, other.id));
    }
    try testing.expect(known(terminal_id) and !known("chartreuse"));
    try testing.expectEqualStrings("Terminal", nameOf(null));

    // Unthemed shading keeps the same hierarchy, at both depths.
    use(null);
    try testing.expectEqual(tui.Shade{ .bg = .{ .rgb = .{ 38, 35, 48 } }, .fg = .{ .rgb = .{ 222, 222, 228 } } }, shadeAt(.user, .rgb).?);
    try testing.expectEqual(shadeAt(.ok, .rgb).?.bg, shadeAt(.agent, .rgb).?.bg);
    try testing.expectEqual(shadeAt(.ok, .rgb).?.bg, shadeAt(.shell, .rgb).?.bg);
    try testing.expectEqual(tui.Shade{ .bg = .{ .indexed = 52 }, .fg = .{ .indexed = 253 } }, shadeAt(.failed, .indexed).?);
    try testing.expect(shadeAt(.user, .none) == null and page(find("dracula")) != null);

    // The schemes don't all clear a document standard — Solarized is
    // low contrast on purpose — but text on a block has to stay
    // readable, which is what keeps a tint from creeping up later.
    const luminance = struct {
        fn of(rgb: [3]u8) f64 {
            var total: f64 = 0;
            for (rgb, [3]f64{ 0.2126, 0.7152, 0.0722 }) |channel, weight| {
                const v = @as(f64, @floatFromInt(channel)) / 255;
                total += weight * if (v <= 0.03928) v / 12.92 else std.math.pow(f64, (v + 0.055) / 1.055, 2.4);
            }
            return total;
        }
        fn ratio(a: [3]u8, b: [3]u8) f64 {
            const x = of(a);
            const y = of(b);
            return (@max(x, y) + 0.05) / (@min(x, y) + 0.05);
        }
    }.ratio;
    setShading(.rgb);
    for (&themes) |*t| {
        use(t);
        try testing.expectEqual(t, current().?);
        var seen: [8][3]u8 = undefined;
        for (std.enums.values(Block), 0..) |block, i| {
            const s = shade(block).?;
            seen[i] = s.bg.rgb;
            try testing.expectEqual(channels(t.text), s.fg.rgb);
            if (luminance(s.fg.rgb, s.bg.rgb) < 3.4) {
                std.debug.print("{s}: {t} text contrast {d:.2}\n", .{ t.id, block, luminance(s.fg.rgb, s.bg.rgb) });
                return error.TestUnexpectedResult;
            }
        }
        // Routine work shares one neutral that stays close to the
        // base, however bright the scheme's own surface is, while
        // prompts and trouble stand farther off it. This is the
        // check that keeps a slab of finished tools from becoming
        // the loudest thing in the transcript again.
        try testing.expectEqual(seen[2], seen[3]);
        try testing.expectEqual(seen[2], seen[7]);
        const base = channels(t.base);
        const routine = luminance(seen[2], base);
        if (routine > 1.2) {
            std.debug.print("{s}: routine shade {d:.2} from base\n", .{ t.id, routine });
            return error.TestUnexpectedResult;
        }
        for ([_][3]u8{ seen[0], seen[1], seen[4], seen[5], seen[6] }) |bg|
            try testing.expect(luminance(bg, base) > routine);
        // Without truecolor everything lands in the cube, and
        // NO_COLOR still means no shading at all.
        try testing.expect(shadeAt(.user, .indexed).?.bg == .indexed);
        try testing.expect(shadeAt(.user, .none) == null);
    }

    // A colour the cube holds exactly finds itself, never the
    // terminal-owned first sixteen.
    try testing.expectEqual(@as(u8, 196), nearest(.{ 255, 0, 0 }));
    try testing.expectEqual(@as(u8, 231), nearest(.{ 255, 255, 255 }));
    try testing.expectEqual(@as(u8, 16), nearest(.{ 0, 0, 0 }));
    try testing.expect(nearest(.{ 128, 128, 128 }) >= 232);
}
