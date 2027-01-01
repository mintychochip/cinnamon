//! Width breakpoints and dynamic styling helpers for responsive TUI layout.
//!
//! Callers ask for the active `Tier`, pick per-tier values/styles with
//! `Responsive(T)` / `pick`, or read the shared `Layout` instead of scattering
//! literal column checks through render code. Because frames re-compose on
//! resize from raw state, shedding chrome at `narrow` or `tiny` is lossless
//! when the pane widens again.

const std = @import("std");
const canvas = @import("canvas.zig");
const terminal = @import("terminal.zig");
const Style = canvas.Style;

pub const Tier = enum {
    /// Full desktop layout (`cols >= narrow_below`).
    wide,
    /// Mobile / split-pane layout (`tiny_below <= cols < narrow_below`).
    narrow,
    /// Ultra-compact layout (`cols < tiny_below`).
    tiny,

    pub const narrow_below: usize = 68;
    /// A 44-column terminal reports `43` usable cells, so keep `43` narrow.
    pub const tiny_below: usize = 43;

    pub fn of(cols: usize) Tier {
        if (cols < tiny_below) return .tiny;
        if (cols < narrow_below) return .narrow;
        return .wide;
    }

    pub fn isNarrow(t: Tier) bool {
        return t != .wide;
    }

    pub fn isTiny(t: Tier) bool {
        return t == .tiny;
    }
};

pub const HeightTier = enum {
    /// Full vertical layout (`rows >= short_below`).
    tall,
    /// Short split-pane layout (`cramped_below <= rows < short_below`).
    short,
    /// Very short pane (`rows < cramped_below`).
    cramped,

    pub const short_below: usize = 18;
    pub const cramped_below: usize = 10;

    pub fn of(rows: usize) HeightTier {
        if (rows < cramped_below) return .cramped;
        if (rows < short_below) return .short;
        return .tall;
    }

    pub fn isShort(t: HeightTier) bool {
        return t != .tall;
    }

    pub fn isCramped(t: HeightTier) bool {
        return t == .cramped;
    }
};

/// A value that adapts by width tier. Omitting `narrow` falls back to `wide`;
/// omitting `tiny` falls back to the resolved `narrow` value.
pub fn Responsive(comptime T: type) type {
    return struct {
        wide: T,
        narrow: ?T = null,
        tiny: ?T = null,

        pub fn at(self: @This(), tier: Tier) T {
            return switch (tier) {
                .wide => self.wide,
                .narrow => self.narrow orelse self.wide,
                .tiny => self.tiny orelse self.narrow orelse self.wide,
            };
        }

        pub fn forCols(self: @This(), cols: usize) T {
            return self.at(Tier.of(cols));
        }
    };
}

/// Picks a tier-appropriate value for `cols`.
pub fn pick(comptime T: type, cols: usize, values: Responsive(T)) T {
    return values.forCols(cols);
}

/// A `Style` that adapts across width tiers.
pub const Styles = Responsive(Style);

/// Picks a tier-appropriate `Style` for `cols`.
pub fn style(cols: usize, values: Styles) Style {
    return values.forCols(cols);
}

/// Dynamic element visibility and spacing resolved for a terminal size.
pub const Layout = struct {
    tier: Tier,
    height_tier: HeightTier,
    /// Outer left margin before transcript markers.
    margin: usize,
    /// Extra indent per nested subagent depth level.
    depth_step: usize,
    /// Whether tool verbs pad to a shared alignment column.
    verb_pad: bool,
    /// Whether settled tool scripts expand into multi-line action lists.
    expand_scripts: bool,
    /// Whether file edit diffs render changed lines under their header.
    show_diff_body: bool,
    /// Maximum changed lines rendered per folded diff preview.
    max_diff_rows: usize,
    /// Whether subagent rows show the `"Subagent "` prefix and provider logo.
    subagent_chrome: bool,
    /// Whether subagent rows show their task description line.
    show_subagent_detail: bool,
    /// Maximum cells for a mail sender label (`0` hides the sender prefix).
    mail_sender_max: usize,
    /// Whether the live task panel expands to list individual items.
    expand_tasks: bool,
    /// Whether the docked agents panel expands to list individual agents.
    expand_agents: bool,
    /// Maximum agent rows shown beneath the panel header when expanded.
    max_agent_rows: usize,
    /// Whether the composer's top edge keeps the git branch while busy.
    show_branch_when_busy: bool,
    /// Whether an idle composer keeps its footer row when height allows.
    show_idle_footer: bool,

    pub fn of(cols: usize) Layout {
        return ofSize(.{ .cols = cols, .rows = std.math.maxInt(usize) });
    }

    pub fn ofSize(size: terminal.Size) Layout {
        const tier = Tier.of(size.cols);
        const height_tier = HeightTier.of(size.rows);
        var layout: Layout = switch (tier) {
            .wide => .{
                .tier = tier,
                .height_tier = height_tier,
                .margin = 2,
                .depth_step = 2,
                .verb_pad = true,
                .expand_scripts = true,
                .show_diff_body = true,
                .max_diff_rows = std.math.maxInt(usize),
                .subagent_chrome = true,
                .show_subagent_detail = true,
                .mail_sender_max = std.math.maxInt(usize),
                .expand_tasks = true,
                .expand_agents = true,
                .max_agent_rows = 6,
                .show_branch_when_busy = true,
                .show_idle_footer = true,
            },
            .narrow => .{
                .tier = tier,
                .height_tier = height_tier,
                .margin = 2,
                .depth_step = 0,
                .verb_pad = false,
                .expand_scripts = false,
                .show_diff_body = true,
                .max_diff_rows = std.math.maxInt(usize),
                .subagent_chrome = false,
                .show_subagent_detail = true,
                .mail_sender_max = 10,
                .expand_tasks = false,
                .expand_agents = false,
                .max_agent_rows = 0,
                .show_branch_when_busy = false,
                .show_idle_footer = true,
            },
            .tiny => .{
                .tier = tier,
                .height_tier = height_tier,
                .margin = 0,
                .depth_step = 0,
                .verb_pad = false,
                .expand_scripts = false,
                .show_diff_body = false,
                .max_diff_rows = 0,
                .subagent_chrome = false,
                .show_subagent_detail = false,
                .mail_sender_max = 0,
                .expand_tasks = false,
                .expand_agents = false,
                .max_agent_rows = 0,
                .show_branch_when_busy = false,
                .show_idle_footer = true,
            },
        };
        // Short/cramped panes trade vertical expansion for scrollback room.
        switch (height_tier) {
            .tall => {},
            .short => {
                layout.expand_scripts = false;
                layout.max_diff_rows = @min(layout.max_diff_rows, 3);
                layout.max_agent_rows = @min(layout.max_agent_rows, 3);
            },
            .cramped => {
                layout.expand_scripts = false;
                layout.expand_tasks = false;
                layout.expand_agents = false;
                layout.max_agent_rows = 0;
                layout.show_diff_body = false;
                layout.max_diff_rows = 0;
                layout.show_subagent_detail = false;
                layout.show_idle_footer = size.rows >= 8;
            },
        }
        return layout;
    }
};

/// Returns the decimal width of `n` (at least 1).
pub fn digitWidth(n: u64) usize {
    var v = n;
    var digits: usize = 1;
    while (v >= 10) : (digits += 1) v /= 10;
    return digits;
}

test "tier boundaries and responsive fallbacks" {
    const testing = std.testing;
    try testing.expectEqual(Tier.tiny, Tier.of(0));
    try testing.expectEqual(Tier.tiny, Tier.of(42));
    try testing.expectEqual(Tier.narrow, Tier.of(43));
    try testing.expectEqual(Tier.narrow, Tier.of(67));
    try testing.expectEqual(Tier.wide, Tier.of(68));
    try testing.expectEqual(Tier.wide, Tier.of(120));

    try testing.expect(Tier.tiny.isTiny());
    try testing.expect(Tier.tiny.isNarrow());
    try testing.expect(Tier.narrow.isNarrow());
    try testing.expect(!Tier.narrow.isTiny());
    try testing.expect(!Tier.wide.isNarrow());

    const widths: Responsive(usize) = .{ .wide = 5, .narrow = 2 };
    try testing.expectEqual(@as(usize, 5), widths.forCols(80));
    try testing.expectEqual(@as(usize, 2), widths.forCols(52));
    try testing.expectEqual(@as(usize, 2), widths.forCols(30));

    const only_wide: Responsive(usize) = .{ .wide = 9 };
    try testing.expectEqual(@as(usize, 9), only_wide.forCols(20));

    const s = style(50, .{
        .wide = .{ .bold = true, .fg = .cyan },
        .narrow = .{ .dim = true },
    });
    try testing.expect(s.dim and !s.bold);

    try testing.expectEqual(@as(usize, 1), digitWidth(0));
    try testing.expectEqual(@as(usize, 1), digitWidth(9));
    try testing.expectEqual(@as(usize, 2), digitWidth(71));
    try testing.expectEqual(@as(usize, 4), digitWidth(1204));
}

test "layout sheds chrome progressively from wide to narrow to tiny" {
    const testing = std.testing;
    const wide = Layout.of(80);
    const narrow = Layout.of(52);
    const tiny = Layout.of(36);

    try testing.expect(wide.expand_scripts and wide.expand_tasks and wide.expand_agents and wide.max_agent_rows == 6 and wide.subagent_chrome and wide.show_diff_body and wide.show_branch_when_busy);
    try testing.expect(!narrow.expand_scripts and !narrow.expand_tasks and !narrow.expand_agents and narrow.max_agent_rows == 0 and !narrow.subagent_chrome and !narrow.show_branch_when_busy);
    try testing.expect(narrow.show_diff_body and narrow.show_subagent_detail and narrow.mail_sender_max == 10);
    try testing.expect(!tiny.show_diff_body and !tiny.show_subagent_detail and !tiny.expand_agents and tiny.mail_sender_max == 0);
}

test "height tiers compact vertical expansion independently of width" {
    const testing = std.testing;
    try testing.expectEqual(HeightTier.cramped, HeightTier.of(0));
    try testing.expectEqual(HeightTier.cramped, HeightTier.of(9));
    try testing.expectEqual(HeightTier.short, HeightTier.of(10));
    try testing.expectEqual(HeightTier.short, HeightTier.of(17));
    try testing.expectEqual(HeightTier.tall, HeightTier.of(18));

    const wide_short = Layout.ofSize(.{ .cols = 100, .rows = 14 });
    try testing.expectEqual(Tier.wide, wide_short.tier);
    try testing.expectEqual(HeightTier.short, wide_short.height_tier);
    try testing.expect(!wide_short.expand_scripts and wide_short.expand_tasks and wide_short.expand_agents and wide_short.max_agent_rows == 3);
    try testing.expect(wide_short.show_diff_body and wide_short.max_diff_rows == 3);
    try testing.expect(wide_short.subagent_chrome and wide_short.show_idle_footer);

    const wide_cramped = Layout.ofSize(.{ .cols = 100, .rows = 7 });
    try testing.expectEqual(HeightTier.cramped, wide_cramped.height_tier);
    try testing.expect(!wide_cramped.show_diff_body and wide_cramped.max_diff_rows == 0);
    try testing.expect(!wide_cramped.expand_agents and wide_cramped.max_agent_rows == 0);
    try testing.expect(!wide_cramped.show_subagent_detail and !wide_cramped.show_idle_footer);
}
