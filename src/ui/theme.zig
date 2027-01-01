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
const Io = std.Io;
const Allocator = std.mem.Allocator;

const tui = @import("tui");

const config_file = @import("../config/config.zig");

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
pub const custom_id = "custom";
pub const file_name = "theme.json";
pub const max_file_bytes = 16 * 1024;
pub const max_name_len = 64;
pub const max_about_len = 128;

pub const Spec = struct {
    name: []const u8 = "Custom",
    about: []const u8 = "",
    base: u24,
    accent: u24,
    surface: ?u24 = null,
    text: ?u24 = null,
    muted: ?u24 = null,
    red: ?u24 = null,
    orange: ?u24 = null,
    yellow: ?u24 = null,
    green: ?u24 = null,
    teal: ?u24 = null,
    cyan: ?u24 = null,
    blue: ?u24 = null,
    lavender: ?u24 = null,
    purple: ?u24 = null,
    pink: ?u24 = null,
};

pub const LoadResult = union(enum) {
    loaded: *const Theme,
    missing,
    invalid: []const u8,
};

pub const RefreshResult = union(enum) {
    unchanged,
    loaded: *const Theme,
    removed,
    invalid: []const u8,
};

const FileSig = struct {
    inode: u64,
    mtime: i96,
    size: u64,

    fn eql(a: FileSig, b: FileSig) bool {
        return a.inode == b.inode and a.mtime == b.mtime and a.size == b.size;
    }
};

const dark_custom_about = "Dark custom · for a dark terminal";
const light_custom_about = "Light custom · wants a light terminal";

var custom_present: bool = false;
var custom_theme: Theme = undefined;
var custom_spec: Spec = .{ .base = 0x1e1e2e, .accent = 0xcba6f7 };
var custom_name_buf: [max_name_len]u8 = undefined;
var custom_name_len: usize = 0;
var custom_about_buf: [max_about_len]u8 = undefined;
var custom_about_len: usize = 0;
var custom_sig: ?FileSig = null;
var custom_path_buf: [512]u8 = undefined;
var custom_path_len: usize = 0;
var terminal_bg: ?u24 = null;

pub const Polarity = enum { dark, light };

pub const Wcag = struct {
    pub const aa_text: f64 = 4.5;
    pub const aa_ui: f64 = 3.0;
    pub const aaa_text: f64 = 7.0;

    bg: u24,
    text: f64,
    muted: f64,
    accent: f64,
    min_hue: f64,
    min_hue_name: []const u8,

    pub fn passesAA(w: Wcag) bool {
        return w.text >= aa_text and w.muted >= aa_text and w.min_hue >= aa_text;
    }

    pub fn passesAAA(w: Wcag) bool {
        return w.text >= aaa_text and w.muted >= aa_text and w.min_hue >= aa_text;
    }

    pub fn grade(w: Wcag) []const u8 {
        if (w.passesAAA()) return "AAA";
        if (w.passesAA()) return "AA";
        if (w.text >= aa_text and w.min_hue >= aa_ui) return "AA-large";
        return "fail";
    }

    pub fn worstName(w: Wcag) []const u8 {
        var name: []const u8 = "text";
        var ratio = w.text;
        if (w.muted < ratio) {
            ratio = w.muted;
            name = "muted";
        }
        if (w.min_hue < ratio) name = w.min_hue_name;
        return name;
    }

    pub fn worstRatio(w: Wcag) f64 {
        return @min(w.text, @min(w.muted, w.min_hue));
    }
};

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
    break :blk text ++ ", " ++ custom_id;
};

pub fn path(arena: Allocator, env: *const std.process.Environ.Map) ![]const u8 {
    return config_file.path(arena, env, file_name);
}

pub fn custom() ?*const Theme {
    return if (custom_present) &custom_theme else null;
}

pub fn customSpec() ?Spec {
    if (!custom_present) return null;
    var s = custom_spec;
    s.name = custom_name_buf[0..custom_name_len];
    s.about = custom_about_buf[0..custom_about_len];
    return s;
}

pub fn clearCustom() void {
    custom_present = false;
    custom_sig = null;
    custom_path_len = 0;
    if (active == &custom_theme) use(null);
}

pub fn find(id: []const u8) ?*const Theme {
    if (std.mem.eql(u8, id, custom_id)) return custom();
    for (&themes) |*t| if (std.mem.eql(u8, t.id, id)) return t;
    return null;
}

pub fn known(id: []const u8) bool {
    return std.mem.eql(u8, id, terminal_id) or std.mem.eql(u8, id, custom_id) or find(id) != null;
}

pub fn nameOf(id: ?[]const u8) []const u8 {
    const key = id orelse return "Terminal";
    if (std.mem.eql(u8, key, custom_id)) return if (custom()) |t| t.name else "Custom";
    const t = find(key) orelse return "Terminal";
    return t.name;
}

/// Parses `#rrggbb`, `rrggbb`, `#rgb` or `rgb`, ignoring surrounding blanks.
pub fn parseHex(raw: []const u8) ?u24 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    const hex = if (std.mem.startsWith(u8, trimmed, "#")) trimmed[1..] else trimmed;
    if (hex.len == 3) {
        var out: u24 = 0;
        for (hex) |c| {
            const d = std.fmt.charToDigit(c, 16) catch return null;
            out = (out << 8) | (@as(u24, d) * 17);
        }
        return out;
    }
    if (hex.len == 6) {
        return std.fmt.parseInt(u24, hex, 16) catch null;
    }
    return null;
}

pub fn formatHex(color: u24, buf: *[7]u8) []const u8 {
    return std.fmt.bufPrint(buf, "#{x:0>6}", .{color}) catch unreachable;
}

const Hsl = struct { h: f64, s: f64, l: f64 };

fn rgbToHsl(color: u24) Hsl {
    const rgb = channels(color);
    const r = @as(f64, @floatFromInt(rgb[0])) / 255.0;
    const g = @as(f64, @floatFromInt(rgb[1])) / 255.0;
    const b = @as(f64, @floatFromInt(rgb[2])) / 255.0;
    const hi = @max(r, @max(g, b));
    const lo = @min(r, @min(g, b));
    const delta = hi - lo;
    const l = (hi + lo) * 0.5;
    if (delta == 0) return .{ .h = 0, .s = 0, .l = l };
    const s = if (l > 0.5) delta / (2.0 - hi - lo) else delta / (hi + lo);
    var h: f64 = if (hi == r)
        (g - b) / delta + (if (g < b) @as(f64, 6.0) else 0.0)
    else if (hi == g)
        (b - r) / delta + 2.0
    else
        (r - g) / delta + 4.0;
    h *= 60.0;
    return .{ .h = h, .s = s, .l = l };
}

fn hueToChannel(p: f64, q: f64, t_in: f64) u8 {
    var t = t_in;
    if (t < 0) t += 1;
    if (t > 1) t -= 1;
    const v = if (t < 1.0 / 6.0)
        p + (q - p) * 6.0 * t
    else if (t < 0.5)
        q
    else if (t < 2.0 / 3.0)
        p + (q - p) * (2.0 / 3.0 - t) * 6.0
    else
        p;
    return @intFromFloat(@round(std.math.clamp(v, 0.0, 1.0) * 255.0));
}

fn hslToRgb(hsl: Hsl) u24 {
    const s = std.math.clamp(hsl.s, 0.0, 1.0);
    const l = std.math.clamp(hsl.l, 0.0, 1.0);
    if (s == 0) {
        const c: u24 = @intFromFloat(@round(l * 255.0));
        return (c << 16) | (c << 8) | c;
    }
    const q = if (l < 0.5) l * (1.0 + s) else l + s - l * s;
    const p = 2.0 * l - q;
    const h = @mod(hsl.h, 360.0) / 360.0;
    const r: u24 = hueToChannel(p, q, h + 1.0 / 3.0);
    const g: u24 = hueToChannel(p, q, h);
    const b: u24 = hueToChannel(p, q, h - 1.0 / 3.0);
    return (r << 16) | (g << 8) | b;
}

fn relLuminance(color: u24) f64 {
    const rgb = channels(color);
    var total: f64 = 0;
    for (rgb, [3]f64{ 0.2126, 0.7152, 0.0722 }) |channel, weight| {
        const v = @as(f64, @floatFromInt(channel)) / 255.0;
        total += weight * if (v <= 0.03928) v / 12.92 else std.math.pow(f64, (v + 0.055) / 1.055, 2.4);
    }
    return total;
}

pub fn rgbToHex(rgb: [3]u8) u24 {
    return (@as(u24, rgb[0]) << 16) | (@as(u24, rgb[1]) << 8) | rgb[2];
}

pub fn terminalBackground() ?u24 {
    return terminal_bg;
}

/// Records the terminal's reported background colour (OSC 11). If a custom
/// theme is loaded, its derived colours are tuned against the new background.
/// Returns true when the recorded value changed.
pub fn setTerminalBackground(rgb: ?[3]u8) bool {
    const next: ?u24 = if (rgb) |c| rgbToHex(c) else null;
    if (next == terminal_bg) return false;
    terminal_bg = next;
    if (custom_present) {
        var stored = custom_spec;
        stored.name = custom_name_buf[0..custom_name_len];
        stored.about = custom_about_buf[0..custom_about_len];
        custom_theme = deriveFor(stored, terminal_bg);
        if (active == &custom_theme) use(&custom_theme);
    }
    return true;
}

pub fn parseColorFgBg(value: ?[]const u8) ?Polarity {
    const raw = value orelse return null;
    var it = std.mem.splitScalar(u8, std.mem.trim(u8, raw, " \t\r\n"), ';');
    var last: []const u8 = "";
    while (it.next()) |part| last = part;
    const idx = std.fmt.parseInt(u8, last, 10) catch return null;
    return if (idx == 7 or (idx >= 9 and idx <= 15)) .light else if (idx <= 8) .dark else null;
}

pub fn isLightColor(color: u24) bool {
    return relLuminance(color) > 0.2;
}

pub fn polarityOf(color: u24) Polarity {
    return if (isLightColor(color)) .light else .dark;
}

pub fn polarityMismatch(theme_base: u24, term_bg: u24) bool {
    return isLightColor(theme_base) != isLightColor(term_bg);
}

pub fn contrastRatio(a: u24, b: u24) f64 {
    const x = relLuminance(a);
    const y = relLuminance(b);
    return (@max(x, y) + 0.05) / (@min(x, y) + 0.05);
}

pub fn wcag(t: *const Theme, bg: u24) Wcag {
    const named = [_]struct { []const u8, u24 }{
        .{ "red", t.red },
        .{ "orange", t.orange },
        .{ "yellow", t.yellow },
        .{ "green", t.green },
        .{ "teal", t.teal },
        .{ "cyan", t.cyan },
        .{ "blue", t.blue },
        .{ "lavender", t.lavender },
        .{ "purple", t.purple },
        .{ "pink", t.pink },
    };
    var min_hue: f64 = std.math.inf(f64);
    var min_name: []const u8 = "lavender";
    for (named) |entry| {
        const r = contrastRatio(entry[1], bg);
        if (r < min_hue) {
            min_hue = r;
            min_name = entry[0];
        }
    }
    return .{
        .bg = bg,
        .text = contrastRatio(t.text, bg),
        .muted = contrastRatio(t.muted, bg),
        .accent = contrastRatio(t.lavender, bg),
        .min_hue = min_hue,
        .min_hue_name = min_name,
    };
}

/// Checks WCAG contrast against both `t.base` and `term_bg` (when `term_bg`
/// has the same dark/light polarity as `t.base`), reporting the worse ratio.
pub fn wcagEffective(t: *const Theme, term_bg: ?u24) Wcag {
    const base_report = wcag(t, t.base);
    const bg = term_bg orelse return base_report;
    if (polarityMismatch(t.base, bg)) return base_report;
    const term_report = wcag(t, bg);
    const use_term_hue = term_report.min_hue < base_report.min_hue;
    return .{
        .bg = if (@min(term_report.text, @min(term_report.muted, term_report.min_hue)) <
            @min(base_report.text, @min(base_report.muted, base_report.min_hue))) bg else t.base,
        .text = @min(base_report.text, term_report.text),
        .muted = @min(base_report.muted, term_report.muted),
        .accent = @min(base_report.accent, term_report.accent),
        .min_hue = if (use_term_hue) term_report.min_hue else base_report.min_hue,
        .min_hue_name = if (use_term_hue) term_report.min_hue_name else base_report.min_hue_name,
    };
}

fn minContrast(color: u24, base: u24, term_bg: ?u24) f64 {
    const base_r = contrastRatio(color, base);
    const bg = term_bg orelse return base_r;
    return @min(base_r, contrastRatio(color, bg));
}

fn ensureContrastFor(color: u24, base: u24, term_bg: ?u24, light: bool, min_ratio: f64) u24 {
    // Only optimize against `term_bg` simultaneously when it shares polarity
    // with `base`; opposite poles cannot both clear WCAG AA cleanly.
    const same_term = if (term_bg) |bg| (if (isLightColor(bg) == light) bg else null) else null;
    if (minContrast(color, base, same_term) >= min_ratio) return color;
    var hsl = rgbToHsl(color);
    var best = color;
    var best_ratio = minContrast(color, base, same_term);
    var i: usize = 0;
    while (i < 48) : (i += 1) {
        hsl.l = if (light) @max(0.02, hsl.l - 0.025) else @min(0.98, hsl.l + 0.025);
        const candidate = hslToRgb(hsl);
        const r = minContrast(candidate, base, same_term);
        if (r >= min_ratio) return candidate;
        if (r > best_ratio) {
            best_ratio = r;
            best = candidate;
        }
    }
    for ([_]u24{ 0x000000, 0xffffff }) |pole| {
        const r = minContrast(pole, base, same_term);
        if (r > best_ratio) {
            best_ratio = r;
            best = pole;
        }
    }
    return best;
}

/// Derives a complete, WCAG AA compliant 14-colour palette from `base` and
/// `accent`, preserving any explicit colours in `spec`.
pub fn derive(spec: Spec) Theme {
    return deriveFor(spec, null);
}

/// Like `derive`, additionally enforcing WCAG AA contrast against the user's
/// detected terminal background when it shares dark/light polarity with `base`.
pub fn deriveFor(spec: Spec, term_bg: ?u24) Theme {
    const light = isLightColor(spec.base);
    const base_hsl = rgbToHsl(spec.base);
    const accent_hsl = rgbToHsl(spec.accent);
    const tint_s = @min(base_hsl.s, 0.25);

    const surface = spec.surface orelse hslToRgb(.{
        .h = base_hsl.h,
        .s = @min(base_hsl.s, 0.32),
        .l = if (light) @max(0.0, base_hsl.l - 0.08) else @min(1.0, base_hsl.l + 0.09),
    });
    // Target AAA (7.0:1) for main reading text, and strictly >= AA (4.6:1 margin)
    // for muted text and every semantic foreground hue.
    const text = spec.text orelse ensureContrastFor(
        hslToRgb(.{ .h = base_hsl.h, .s = tint_s, .l = if (light) 0.16 else 0.90 }),
        spec.base,
        term_bg,
        light,
        7.0,
    );
    const muted = spec.muted orelse ensureContrastFor(
        hslToRgb(.{ .h = base_hsl.h, .s = @min(base_hsl.s, 0.20), .l = if (light) 0.38 else 0.66 }),
        spec.base,
        term_bg,
        light,
        4.6,
    );

    // Anchor saturation to the accent so a muted accent yields a calm
    // palette and a vivid accent yields a punchy one, while keeping the
    // semantic hues recognisable across errors, diffs and syntax.
    const hue = struct {
        fn make(target_h: f64, target_s: f64, accent_s: f64, accent_l: f64, base: u24, tbg: ?u24, is_light: bool) u24 {
            const s = std.math.clamp(target_s * 0.45 + accent_s * 0.55, 0.28, 0.90);
            const l = if (is_light)
                std.math.clamp(0.34 + (accent_l - 0.5) * 0.12, 0.24, 0.42)
            else
                std.math.clamp(0.74 + (accent_l - 0.6) * 0.16, 0.66, 0.84);
            return ensureContrastFor(hslToRgb(.{ .h = target_h, .s = s, .l = l }), base, tbg, is_light, 4.6);
        }
    }.make;

    const lavender = spec.lavender orelse ensureContrastFor(spec.accent, spec.base, term_bg, light, 4.6);
    const about = if (spec.about.len > 0)
        spec.about
    else if (light)
        light_custom_about
    else
        dark_custom_about;

    return .{
        .id = custom_id,
        .name = if (spec.name.len > 0) spec.name else "Custom",
        .about = about,
        .base = spec.base,
        .surface = surface,
        .text = text,
        .muted = muted,
        .red = spec.red orelse hue(352, 0.78, accent_hsl.s, accent_hsl.l, spec.base, term_bg, light),
        .orange = spec.orange orelse hue(26, 0.80, accent_hsl.s, accent_hsl.l, spec.base, term_bg, light),
        .yellow = spec.yellow orelse hue(46, 0.76, accent_hsl.s, accent_hsl.l, spec.base, term_bg, light),
        .green = spec.green orelse hue(128, 0.58, accent_hsl.s, accent_hsl.l, spec.base, term_bg, light),
        .teal = spec.teal orelse hue(172, 0.56, accent_hsl.s, accent_hsl.l, spec.base, term_bg, light),
        .cyan = spec.cyan orelse hue(194, 0.72, accent_hsl.s, accent_hsl.l, spec.base, term_bg, light),
        .blue = spec.blue orelse hue(216, 0.78, accent_hsl.s, accent_hsl.l, spec.base, term_bg, light),
        .lavender = lavender,
        .purple = spec.purple orelse hue(276, 0.74, accent_hsl.s, accent_hsl.l, spec.base, term_bg, light),
        .pink = spec.pink orelse hue(326, 0.76, accent_hsl.s, accent_hsl.l, spec.base, term_bg, light),
    };
}

fn installCustom(spec: Spec, sig: ?FileSig, file_path: ?[]const u8) *const Theme {
    const trimmed_name = std.mem.trim(u8, if (spec.name.len > 0) spec.name else "Custom", " \t\r\n");
    const name = if (trimmed_name.len > 0) trimmed_name else "Custom";
    const name_len = @min(name.len, custom_name_buf.len);
    @memcpy(custom_name_buf[0..name_len], name[0..name_len]);
    custom_name_len = name_len;

    const trimmed_about = std.mem.trim(u8, spec.about, " \t\r\n");
    const about_src = if (trimmed_about.len > 0)
        trimmed_about
    else if (isLightColor(spec.base))
        light_custom_about
    else
        dark_custom_about;
    const about_len = @min(about_src.len, custom_about_buf.len);
    @memcpy(custom_about_buf[0..about_len], about_src[0..about_len]);
    custom_about_len = about_len;

    var stored = spec;
    stored.name = custom_name_buf[0..custom_name_len];
    stored.about = custom_about_buf[0..custom_about_len];
    custom_spec = stored;
    custom_theme = deriveFor(stored, terminal_bg);
    custom_present = true;
    custom_sig = sig;
    if (file_path) |p| {
        const plen = @min(p.len, custom_path_buf.len);
        @memcpy(custom_path_buf[0..plen], p[0..plen]);
        custom_path_len = plen;
    }
    if (active == &custom_theme) use(&custom_theme);
    return &custom_theme;
}

fn errMsg(buf: []u8, comptime fmt: []const u8, args: anytype) []const u8 {
    return std.fmt.bufPrint(buf, fmt, args) catch "invalid theme.json";
}

const color_fields = [_][]const u8{
    "surface", "text", "muted", "red", "orange", "yellow", "green", "teal", "cyan", "blue", "lavender", "purple", "pink",
};

fn isKnownField(key: []const u8) bool {
    for ([_][]const u8{ "name", "about", "base", "accent" }) |k| if (std.mem.eql(u8, key, k)) return true;
    for (color_fields) |k| if (std.mem.eql(u8, key, k)) return true;
    return false;
}

pub const ParseResult = union(enum) {
    ok: Spec,
    err: []const u8,
};

pub fn parseSpec(allocator: Allocator, text: []const u8, err_buf: []u8) ParseResult {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, text, .{}) catch
        return .{ .err = errMsg(err_buf, "theme.json isn't valid JSON", .{}) };
    defer parsed.deinit();
    if (parsed.value != .object)
        return .{ .err = errMsg(err_buf, "theme.json top level must be a JSON object", .{}) };
    const obj = parsed.value.object;
    const base_val = obj.get("base") orelse
        return .{ .err = errMsg(err_buf, "theme.json is missing \"base\"", .{}) };
    if (base_val != .string)
        return .{ .err = errMsg(err_buf, "theme.json \"base\" must be a hex string", .{}) };
    const base = parseHex(base_val.string) orelse
        return .{ .err = errMsg(err_buf, "theme.json \"base\" isn't a valid hex colour", .{}) };
    const accent_val = obj.get("accent") orelse
        return .{ .err = errMsg(err_buf, "theme.json is missing \"accent\"", .{}) };
    if (accent_val != .string)
        return .{ .err = errMsg(err_buf, "theme.json \"accent\" must be a hex string", .{}) };
    const accent = parseHex(accent_val.string) orelse
        return .{ .err = errMsg(err_buf, "theme.json \"accent\" isn't a valid hex colour", .{}) };

    var spec: Spec = .{ .base = base, .accent = accent };
    if (obj.get("name")) |v| {
        if (v != .string)
            return .{ .err = errMsg(err_buf, "theme.json \"name\" must be a string", .{}) };
        const trimmed = std.mem.trim(u8, v.string, " \t\r\n");
        if (trimmed.len > 0) {
            spec.name = allocator.dupe(u8, trimmed[0..@min(trimmed.len, max_name_len)]) catch
                return .{ .err = errMsg(err_buf, "out of memory reading theme.json", .{}) };
        }
    }
    if (obj.get("about")) |v| {
        if (v != .string)
            return .{ .err = errMsg(err_buf, "theme.json \"about\" must be a string", .{}) };
        const trimmed = std.mem.trim(u8, v.string, " \t\r\n");
        if (trimmed.len > 0) {
            spec.about = allocator.dupe(u8, trimmed[0..@min(trimmed.len, max_about_len)]) catch
                return .{ .err = errMsg(err_buf, "out of memory reading theme.json", .{}) };
        }
    }
    inline for (color_fields) |field_name| {
        if (obj.get(field_name)) |v| {
            if (v == .null) {
                @field(spec, field_name) = null;
            } else if (v != .string) {
                return .{ .err = errMsg(err_buf, "theme.json \"{s}\" must be a hex string", .{field_name}) };
            } else {
                @field(spec, field_name) = parseHex(v.string) orelse
                    return .{ .err = errMsg(err_buf, "theme.json \"{s}\" isn't a valid hex colour", .{field_name}) };
            }
        }
    }
    return .{ .ok = spec };
}

fn statSig(io: Io, file_path: []const u8) ?FileSig {
    const stat = Io.Dir.cwd().statFile(io, file_path, .{}) catch return null;
    return .{ .inode = @bitCast(stat.inode), .mtime = stat.mtime.nanoseconds, .size = stat.size };
}

fn recordPath(file_path: []const u8) void {
    const plen = @min(file_path.len, custom_path_buf.len);
    @memcpy(custom_path_buf[0..plen], file_path[0..plen]);
    custom_path_len = plen;
}

pub fn loadCustom(allocator: Allocator, io: Io, env: *const std.process.Environ.Map, err_buf: []u8) LoadResult {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const file_path = path(arena.allocator(), env) catch return .{ .invalid = errMsg(err_buf, "couldn't locate theme.json", .{}) };
    return loadCustomAt(arena.allocator(), io, file_path, err_buf);
}

pub fn loadCustomAt(allocator: Allocator, io: Io, file_path: []const u8, err_buf: []u8) LoadResult {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const text = Io.Dir.cwd().readFileAlloc(io, file_path, arena.allocator(), .limited(max_file_bytes)) catch |err| switch (err) {
        error.FileNotFound => {
            custom_present = false;
            custom_sig = null;
            recordPath(file_path);
            if (active == &custom_theme) use(null);
            return .missing;
        },
        else => |e| return .{ .invalid = errMsg(err_buf, "can't read theme.json: {t}", .{e}) },
    };
    const sig = statSig(io, file_path);
    const spec = switch (parseSpec(arena.allocator(), text, err_buf)) {
        .ok => |s| s,
        .err => |msg| {
            custom_sig = sig;
            recordPath(file_path);
            return .{ .invalid = msg };
        },
    };
    return .{ .loaded = installCustom(spec, sig, file_path) };
}

pub fn refreshCustom(allocator: Allocator, io: Io, env: *const std.process.Environ.Map, err_buf: []u8) RefreshResult {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const file_path = path(arena.allocator(), env) catch return .unchanged;
    const same_path = custom_path_len == file_path.len and std.mem.eql(u8, custom_path_buf[0..custom_path_len], file_path);
    const sig = statSig(io, file_path);
    if (sig == null) {
        if (!custom_present and custom_sig == null and same_path) return .unchanged;
        const had = custom_present;
        custom_present = false;
        custom_sig = null;
        recordPath(file_path);
        if (active == &custom_theme) use(null);
        return if (had) .removed else .unchanged;
    }
    if (same_path and custom_sig != null and FileSig.eql(custom_sig.?, sig.?)) return .unchanged;
    return switch (loadCustomAt(arena.allocator(), io, file_path, err_buf)) {
        .loaded => |t| .{ .loaded = t },
        .missing => .removed,
        .invalid => |msg| .{ .invalid = msg },
    };
}

pub fn formatSpecJson(allocator: Allocator, spec: Spec) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    var s: std.json.Stringify = .{ .writer = &out.writer, .options = .{ .whitespace = .indent_2 } };
    try s.beginObject();
    const trimmed_name = std.mem.trim(u8, if (spec.name.len > 0) spec.name else "Custom", " \t\r\n");
    try s.objectField("name");
    try s.write(if (trimmed_name.len > 0) trimmed_name else "Custom");
    const trimmed_about = std.mem.trim(u8, spec.about, " \t\r\n");
    if (trimmed_about.len > 0) {
        try s.objectField("about");
        try s.write(trimmed_about);
    }
    var hex: [7]u8 = undefined;
    try s.objectField("base");
    try s.write(formatHex(spec.base, &hex));
    try s.objectField("accent");
    try s.write(formatHex(spec.accent, &hex));
    inline for (color_fields) |field_name| {
        if (@field(spec, field_name)) |c| {
            try s.objectField(field_name);
            try s.write(formatHex(c, &hex));
        }
    }
    try s.endObject();
    try out.writer.writeByte('\n');
    return out.toOwnedSlice();
}

pub fn saveCustomAt(allocator: Allocator, io: Io, file_path: []const u8, spec: Spec) !*const Theme {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const held = try config_file.lock(arena.allocator(), io, file_path);
    defer held.close(io);
    const bytes = try formatSpecJson(arena.allocator(), spec);
    try config_file.save(io, file_path, bytes);
    return installCustom(spec, statSig(io, file_path), file_path);
}

pub fn saveCustom(allocator: Allocator, io: Io, env: *const std.process.Environ.Map, spec: Spec) !*const Theme {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const file_path = try path(arena.allocator(), env);
    return saveCustomAt(allocator, io, file_path, spec);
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

test "custom themes parse, derive readable palettes, save and refresh" {
    const testing = std.testing;
    defer {
        clearCustom();
        use(null);
        setShading(.indexed);
    }
    clearCustom();
    setShading(.rgb);

    try testing.expectEqual(@as(?u24, 0x1e1e2e), parseHex("#1e1e2e"));
    try testing.expectEqual(@as(?u24, 0x1e1e2e), parseHex("1E1E2E"));
    try testing.expectEqual(@as(?u24, 0xff00aa), parseHex("#f0a"));
    try testing.expectEqual(@as(?u24, 0xffffff), parseHex(" fff "));
    try testing.expect(parseHex("#12") == null);
    try testing.expect(parseHex("zzzzzz") == null);
    var hex_buf: [7]u8 = undefined;
    try testing.expectEqualStrings("#0a1b2c", formatHex(0x0a1b2c, &hex_buf));

    // Extreme base/accent pairs always satisfy WCAG AA (4.5:1) for text,
    // muted, and every semantic hue, and realistic dark/light bases keep
    // diff shades readable too.
    for ([_]u24{ 0x000000, 0xffffff, 0x002b36, 0xfdf6e3, 0x1a0d2e, 0x00ff00, 0xff5500 }) |base| {
        for ([_]u24{ 0x000000, 0xffffff, 0xff0000, 0x00ff88, 0x7c3aed, 0x333333 }) |accent| {
            const derived = derive(.{ .name = "Test", .base = base, .accent = accent });
            const report = wcag(&derived, base);
            try testing.expect(report.passesAA());
            try testing.expect(report.text >= Wcag.aa_text);
            try testing.expect(report.muted >= Wcag.aa_text);
            try testing.expect(report.min_hue >= Wcag.aa_text);
        }
    }

    // Derived themes also clear WCAG AA against a different same-polarity
    // terminal background, and flag polarity mismatches explicitly.
    const dual = deriveFor(.{ .name = "Slate", .base = 0x262638, .accent = 0x6d4c91 }, 0x0c0e14);
    try testing.expect(wcagEffective(&dual, 0x0c0e14).passesAA());
    try testing.expect(wcag(&dual, 0x262638).passesAA());
    try testing.expect(wcag(&dual, 0x0c0e14).passesAA());
    try testing.expect(!polarityMismatch(0x262638, 0x0c0e14));
    try testing.expect(polarityMismatch(0xfdf6e3, 0x0c0e14));
    try testing.expectEqual(Polarity.dark, parseColorFgBg("15;0").?);
    try testing.expectEqual(Polarity.light, parseColorFgBg("0;15").?);
    try testing.expect(parseColorFgBg(null) == null);

    // Updating the detected terminal background re-tunes an active custom theme.
    {
        defer {
            _ = setTerminalBackground(null);
            clearCustom();
        }
        _ = installCustom(.{ .name = "Retune", .base = 0x262638, .accent = 0x5c3d7a }, null, null);
        use(custom());
        try testing.expect(setTerminalBackground(.{ 0x0b, 0x0d, 0x12 }));
        try testing.expect(wcagEffective(custom().?, 0x0b0d12).passesAA());
    }
    for ([_]u24{ 0x000000, 0xffffff, 0x002b36, 0xfdf6e3, 0x1a0d2e, 0x120f08 }) |base| {
        for ([_]u24{ 0x000000, 0xffffff, 0xff0000, 0x00ff88, 0x7c3aed, 0x333333 }) |accent| {
            const derived = derive(.{ .name = "Test", .base = base, .accent = accent });
            use(&derived);
            const added = diffShade(.added).?;
            const removed = diffShade(.removed).?;
            try testing.expect(added.bg.rgb[1] > added.bg.rgb[0] and added.bg.rgb[1] > added.bg.rgb[2]);
            try testing.expect(removed.bg.rgb[0] > removed.bg.rgb[1] and removed.bg.rgb[0] > removed.bg.rgb[2]);
            for ([_]tui.Shade{ added, removed, wordShade(.added).?, wordShade(.removed).? }) |shade| {
                try testing.expect(contrastRatio(
                    (@as(u24, shade.fg.rgb[0]) << 16) | (@as(u24, shade.fg.rgb[1]) << 8) | shade.fg.rgb[2],
                    (@as(u24, shade.bg.rgb[0]) << 16) | (@as(u24, shade.bg.rgb[1]) << 8) | shade.bg.rgb[2],
                ) >= 3.0);
            }
        }
    }

    // Explicit overrides win over derived colours.
    const explicit = derive(.{ .name = "Plum", .base = 0x1a1423, .accent = 0xd9a7ff, .red = 0xff3344, .green = 0x44ee88 });
    try testing.expectEqual(@as(u24, 0xff3344), explicit.red);
    try testing.expectEqual(@as(u24, 0x44ee88), explicit.green);
    try testing.expectEqualStrings("Dark custom · for a dark terminal", explicit.about);

    // Save, load, refresh (unchanged / updated / invalid / removed).
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const cfg_dir = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}/cfg", .{tmp.sub_path});
    var env = std.process.Environ.Map.init(alloc);
    try env.put("SAIREN_CONFIG_DIR", cfg_dir);

    try testing.expect(known(custom_id));
    try testing.expect(find(custom_id) == null);
    try testing.expectEqualStrings("Custom", nameOf(custom_id));

    var err_buf: [256]u8 = undefined;
    try testing.expect(loadCustom(alloc, testing.io, &env, &err_buf) == .missing);
    try testing.expect(refreshCustom(alloc, testing.io, &env, &err_buf) == .unchanged);

    const saved = try saveCustom(alloc, testing.io, &env, .{
        .name = "Amber CRT",
        .about = "Warm phosphor glow",
        .base = 0x120f08,
        .accent = 0xffb347,
        .green = 0x8fd694,
    });
    try testing.expectEqualStrings("Amber CRT", saved.name);
    try testing.expectEqualStrings("Amber CRT", nameOf(custom_id));
    try testing.expectEqual(saved, find(custom_id).?);
    try testing.expectEqual(@as(u24, 0x8fd694), saved.green);
    try testing.expect(refreshCustom(alloc, testing.io, &env, &err_buf) == .unchanged);

    use(saved);
    try testing.expectEqual(saved, current().?);

    // External update is picked up on refresh.
    const file_path = try path(alloc, &env);
    try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = file_path, .data = "{\"name\":\"Mint\",\"base\":\"#0e1b18\",\"accent\":\"#6ee7b7\"}\n" });
    switch (refreshCustom(alloc, testing.io, &env, &err_buf)) {
        .loaded => |t| {
            try testing.expectEqualStrings("Mint", t.name);
            try testing.expectEqual(t, current().?);
        },
        else => return error.TestUnexpectedResult,
    }

    // Invalid file reports an error once without dropping the last good theme.
    try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = file_path, .data = "{\"base\":\"nope\"}" });
    try testing.expect(refreshCustom(alloc, testing.io, &env, &err_buf) == .invalid);
    try testing.expectEqualStrings("Mint", custom().?.name);
    try testing.expect(refreshCustom(alloc, testing.io, &env, &err_buf) == .unchanged);

    // Deleting the file removes the custom theme and clears active.
    try Io.Dir.cwd().deleteFile(testing.io, file_path);
    try testing.expect(refreshCustom(alloc, testing.io, &env, &err_buf) == .removed);
    try testing.expect(custom() == null and current() == null);
}
