//! The predefined themes.
//!
//! A theme is a palette, not a coat of paint over the terminal. The
//! canvas resolves sairen's named and indexed colours through it at
//! write time, so the composer, syntax, links, usage charts and this
//! picker all move together, and a transcript kept for resize comes
//! back in the new scheme. The transcript keeps the terminal's own
//! foreground and background, because sairen lives in scrollback rather
//! than on a screen of its own; a light theme therefore wants a light
//! terminal, and the picker says which is which. The transcript paints
//! backgrounds only behind a diff's added and removed lines and, one step
//! off the terminal's own, behind replies. Icons, rails and syntax already
//! say what every other row is, and shading those too turned the whole
//! session into slabs.
//!
//! No theme is the default, and it isn't a scheme with the colours
//! filled in: the terminal keeps deciding, exactly as it did before
//! themes existed.

const std = @import("std");
const tui = @import("tui");

/// How much colour the terminal claimed. A terminal that doesn't
/// claim truecolor gets the nearest entry in the 256-colour cube
/// instead of a colour it may only approximate or drop, and
/// `NO_COLOR` drops the preview's page.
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

pub const Theme = struct {
    /// What settings stores, so it stays put when a name is reworded.
    id: []const u8,
    name: []const u8,
    about: []const u8,
    /// The theme's own background. Only the picker's preview paints
    /// it; the real transcript leaves that to the terminal.
    base: u24,
    /// The scheme's raised surface, which the palette uses for black.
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
pub const terminal_about = "Your terminal decides the colours";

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

/// sairen's colours as a canvas palette. The indexed entries are the
/// ones the interface actually draws with — the lavender frame, the
/// pink headings, blue paths, syntax from a language server, the usage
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
        .{ tui.colors.path, t.blue }, // file paths, input tokens
        .{ tui.colors.chart_green, t.green }, // a usage chart part
        .{ tui.colors.command, t.teal }, // commands, constants, cache
        .{ tui.colors.property, t.lavender }, // properties
        .{ tui.colors.accent, t.lavender }, // frames, prompt rail, reply bullet
        .{ tui.colors.parameter, t.orange }, // parameters
        .{ tui.colors.chart_red, t.red }, // a usage chart part
        .{ tui.colors.chart_orange, t.orange }, // a usage chart part
        .{ tui.colors.heading, t.pink }, // headings, shell frame
        .{ tui.colors.running, t.orange }, // running subagents, output tokens
        .{ tui.colors.queued, t.yellow }, // queued tasks, a usage chart part
        .{ tui.colors.free_context, t.muted }, // free context
        .{ tui.colors.panel_surface, t.surface }, // panel tile background
        .{ tui.colors.panel_track, between(t.surface, between(t.surface, t.muted)) }, // bar tracks, subtle rules, pill active
        .{ tui.colors.prompt, between(t.text, t.muted) }, // the user's messages
        .{ tui.colors.festive_green, t.green }, // the banner's name
        .{ tui.colors.festive_red, t.red }, // the banner's greeting
        .{ tui.colors.fir_light, t.green }, // the banner's trees
        .{ tui.colors.fir_dark, t.teal },
    };
    inline for (entries) |entry| p.indexed[entry[0].indexed] = ink(entry[1]);
    return p;
}

/// Search scores from worst to best, which the transcript blends between.
pub fn scoreStops() [5][3]u8 {
    const t = active orelse return .{ .{ 239, 82, 92 }, .{ 255, 130, 99 }, .{ 245, 206, 88 }, .{ 143, 211, 103 }, .{ 48, 205, 139 } };
    return .{ channels(t.red), channels(t.orange), channels(t.yellow), channels(between(t.yellow, t.green)), channels(t.green) };
}

/// Halfway between two colours. Muted alone is too faint for a whole
/// message in the low-contrast schemes.
fn between(a: u24, b: u24) u24 {
    var mixed: u24 = 0;
    for (channels(a), channels(b)) |x, y| mixed = mixed << 8 | @as(u24, @intCast((@as(u16, x) + y) / 2));
    return mixed;
}

/// A theme colour at the depth this terminal claimed.
pub fn ink(color: u24) tui.Color {
    return colorAt(channels(color), depth);
}

fn colorAt(rgb: [3]u8, shading_: Shading) tui.Color {
    return if (shading_ == .rgb) .{ .rgb = rgb } else .{ .indexed = nearest(rgb) };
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

/// The quiet surface behind a reply: the terminal's own background and one
/// small step toward its text, so it keeps the terminal's tint. It follows
/// what the terminal shows, not the theme's base, which may differ.
pub fn replyShade(background: [3]u8) ?tui.Shade {
    if (depth != .rgb) return null;
    const light = @as(u16, background[0]) + background[1] + background[2] > 384;
    var bg: [3]u8 = undefined;
    for (&bg, background) |*out, c| {
        const away: u16 = if (light) 255 - c else c;
        const step: u8 = @intCast(std.math.clamp(3 + away * 3 / 10, 7, 10));
        out.* = if (light) c -| step else c +| step;
    }
    return .{ .bg = .{ .rgb = bg }, .fg = .default };
}

test "every interface colour follows the theme" {
    const p = palette(&themes[0]);
    inline for (comptime std.meta.declarations(tui.colors)) |name| {
        if (p.indexed[@field(tui.colors, name).indexed] == null) {
            std.debug.print("{s} has no theme colour\n", .{name});
            return error.TestUnexpectedResult;
        }
    }
}

test "a reply's surface stays one step off the terminal's own background" {
    const testing = std.testing;
    defer setShading(.indexed);
    setShading(.rgb);
    try testing.expectEqual([3]u8{ 23, 29, 30 }, replyShade(.{ 16, 20, 21 }).?.bg.rgb);
    try testing.expectEqual([3]u8{ 7, 7, 7 }, replyShade(.{ 0, 0, 0 }).?.bg.rgb);
    try testing.expectEqual([3]u8{ 248, 248, 248 }, replyShade(.{ 255, 255, 255 }).?.bg.rgb);
    try testing.expect(replyShade(.{ 16, 20, 21 }).?.fg == .default);
    for ([_]Shading{ .indexed, .none }) |plain| {
        setShading(plain);
        try testing.expect(replyShade(.{ 16, 20, 21 }) == null);
    }
}

/// The highlight behind an added or removed line, and the text colour
/// that reads on it. A theme's own base carries the tint. The cube is
/// too coarse to blend in, so without truecolor the highlight is one of
/// its fixed greens or reds. Null when `NO_COLOR` asked for none.
pub fn diffShade(side: Side) ?tui.Shade {
    return shadeOf(side, 16, .{ 194, 224, 22, 52 });
}

/// The stronger one behind the words that changed within such a line.
pub fn wordShade(side: Side) ?tui.Shade {
    var shade = shadeOf(side, 32, .{ 157, 217, 28, 88 }) orelse return null;
    // A soft scheme's own text would fade into the stronger colour.
    shade.fg = ink(if (lightBase()) 0x000000 else 0xffffff);
    return shade;
}

fn lightBase() bool {
    const base = channels(if (active) |t| t.base else 0x1a1a1a);
    return @as(u16, base[0]) + base[1] + base[2] > 384;
}

pub const Side = enum { added, removed };

/// `strength` is hundredths of the hue over the base. `cube` has the light
/// pair and then the dark one, added first.
fn shadeOf(side: Side, strength: u16, cube: [4]u8) ?tui.Shade {
    if (depth == .none) return null;
    const added = side == .added;
    const base = channels(if (active) |t| t.base else 0x1a1a1a);
    const light = lightBase();
    const fg = ink(if (active) |t| t.text else 0xe6e6e6);
    if (depth == .indexed) return .{ .bg = .{ .indexed = if (light)
        (if (added) cube[0] else cube[1])
    else
        (if (added) cube[2] else cube[3]) }, .fg = fg };
    // Not the theme's own green and red: Rosé Pine's green is a blue.
    const hue = channels(if (added) 0x2ea043 else 0xf85149);
    // On strongly tinted bases (like Solarized Dark), nudge just enough
    // so added stays green-dominant and removed stays red-dominant.
    var s = strength;
    var bg: [3]u8 = undefined;
    while (true) {
        for (&bg, base, hue) |*out, b, h| out.* = @intCast((@as(u16, b) * (100 - s) + @as(u16, h) * s) / 100);
        const ok = if (added) bg[1] > bg[0] and bg[1] > bg[2] else bg[0] > bg[1] and bg[0] > bg[2];
        if (ok or s >= 40) break;
        s += 2;
    }
    return .{ .bg = .{ .rgb = bg }, .fg = fg };
}

fn channels(color: u24) [3]u8 {
    return .{ @intCast(color >> 16), @truncate(color >> 8), @truncate(color) };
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

test "themes are findable, readable in the preview, and leave the terminal alone" {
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

    // No theme means no page either: the terminal is already showing
    // the answer.
    use(null);
    try testing.expect(page(null) == null and page(find("dracula")) != null);

    // The schemes don't all clear a document standard — Solarized is
    // low contrast on purpose — but the preview still has to read.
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
        const s = page(t).?;
        try testing.expectEqual(channels(t.base), s.bg.rgb);
        try testing.expectEqual(channels(t.text), s.fg.rgb);
        if (luminance(s.fg.rgb, s.bg.rgb) < 3.4) {
            std.debug.print("{s}: preview contrast {d:.2}\n", .{ t.id, luminance(s.fg.rgb, s.bg.rgb) });
            return error.TestUnexpectedResult;
        }
        // A diff's two sides stay green and red on every base, and
        // its text still reads.
        const added = diffShade(.added).?;
        const removed = diffShade(.removed).?;
        try testing.expect(added.bg.rgb[1] > added.bg.rgb[0] and added.bg.rgb[1] > added.bg.rgb[2]);
        try testing.expect(removed.bg.rgb[0] > removed.bg.rgb[1] and removed.bg.rgb[0] > removed.bg.rgb[2]);
        for ([_]tui.Shade{ added, removed, wordShade(.added).?, wordShade(.removed).? }) |shade| {
            const ratio = luminance(shade.fg.rgb, shade.bg.rgb);
            if (ratio < 3) {
                std.debug.print("{s}: shade contrast {d:.2}\n", .{ t.id, ratio });
                return error.TestUnexpectedResult;
            }
        }
        // Without truecolor the page lands in the cube, and NO_COLOR
        // drops it altogether.
        setShading(.indexed);
        try testing.expect(page(t).?.bg == .indexed);
        setShading(.none);
        try testing.expect(page(t) == null and diffShade(.added) == null);
        setShading(.rgb);
    }

    // A colour the cube holds exactly finds itself, never the
    // terminal-owned first sixteen.
    try testing.expectEqual(@as(u8, 196), nearest(.{ 255, 0, 0 }));
    try testing.expectEqual(@as(u8, 231), nearest(.{ 255, 255, 255 }));
    try testing.expectEqual(@as(u8, 16), nearest(.{ 0, 0, 0 }));
    try testing.expect(nearest(.{ 128, 128, 128 }) >= 232);
}
