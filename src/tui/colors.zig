//! The interface's own colours, one name for each job.
//!
//! Each is a slot in the terminal's 256-colour palette. With no theme the
//! terminal shows that entry; a theme in `src/ui/theme.zig` fills the slot
//! with its own colour. Draw with these names or the named colours (`.red`,
//! `.cyan`) and a theme change reaches it. Names that share a slot change
//! together until one gets a slot of its own.
const Color = @import("canvas.zig").Color;

/// File names, wherever they appear.
pub const path = slot(75);
/// Frames, the prompt rail and reply bullets.
pub const accent = slot(141);
pub const heading = slot(212);
/// Work in progress, and rows that change something.
pub const running = slot(215);
pub const queued = slot(221);
pub const command = slot(79);
pub const caret = command;
/// The user's own messages.
pub const prompt = slot(246);

pub const parameter = slot(180);
pub const property = slot(110);
pub const constant = command;

pub const input_tokens = path;
pub const output_tokens = running;
pub const cache_tokens = command;
pub const free_context = slot(240);
/// Raised tile background and recessed bar/grid tracks for panels.
pub const panel_surface = slot(236);
pub const panel_track = slot(238);
pub const chart_green = slot(78);
pub const chart_red = slot(203);
pub const chart_orange = slot(209);

pub const festive_green = slot(114);
pub const festive_red = slot(210);
pub const fir_light = slot(121);
pub const fir_dark = slot(36);

fn slot(comptime n: u8) Color {
    return .{ .indexed = n };
}
