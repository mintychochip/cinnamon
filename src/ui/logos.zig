//! Provider logos for the login panel, embedded so sign-in never fetches one.
//! Sources and licenses are in `logos/README.md`.

const std = @import("std");
const tui = @import("tui");
const auth = @import("../provider/auth.zig");

const sources = std.StaticStringMap([]const u8).initComptime(.{
    .{ "claude", @embedFile("logos/claude.svg") },
    .{ "chatgpt", @embedFile("logos/openai.svg") },
    .{ "copilot", @embedFile("logos/copilot.svg") },
    .{ "openrouter", @embedFile("logos/openrouter.svg") },
    .{ "anthropic", @embedFile("logos/anthropic.svg") },
    .{ "openai", @embedFile("logos/openai.svg") },
    .{ "google", @embedFile("logos/google.svg") },
    .{ "xai", @embedFile("logos/xai.svg") },
    .{ "deepseek", @embedFile("logos/deepseek.svg") },
    .{ "mistral", @embedFile("logos/mistral.svg") },
    .{ "groq", @embedFile("logos/groq.svg") },
    .{ "cerebras", @embedFile("logos/cerebras.svg") },
    .{ "together", @embedFile("logos/together.svg") },
    .{ "fireworks", @embedFile("logos/fireworks.svg") },
    .{ "nvidia", @embedFile("logos/nvidia.svg") },
    .{ "huggingface", @embedFile("logos/huggingface.svg") },
    .{ "moonshot", @embedFile("logos/moonshot.svg") },
    .{ "zai", @embedFile("logos/zai.svg") },
    .{ "baseten", @embedFile("logos/baseten.svg") },
    .{ "deepinfra", @embedFile("logos/deepinfra.svg") },
    .{ "inception", @embedFile("logos/inception.svg") },
    .{ "minimax", @embedFile("logos/minimax.svg") },
    .{ "nebius", @embedFile("logos/nebius.svg") },
    .{ "novita", @embedFile("logos/novita.svg") },
    .{ "ollama-cloud", @embedFile("logos/ollama.svg") },
    .{ "ovhcloud", @embedFile("logos/ovh.svg") },
    .{ "sambanova", @embedFile("logos/sambanova.svg") },
    .{ "scaleway", @embedFile("logos/scaleway.svg") },
    .{ "siliconflow", @embedFile("logos/siliconflow.svg") },
    .{ "venice", @embedFile("logos/venice.svg") },
    .{ "vercel", @embedFile("logos/vercel.svg") },
    .{ "muse", @embedFile("logos/meta.svg") },
    .{ "stepfun", @embedFile("logos/stepfun.svg") },
    .{ "stepfun-plan", @embedFile("logos/stepfun.svg") },
    .{ "ollama", @embedFile("logos/ollama.svg") },
    .{ "lmstudio", @embedFile("logos/lmstudio.svg") },
    .{ "llamacpp", @embedFile("logos/llamacpp.svg") },
});

pub const cols = 18;
pub const rows = 9;

/// Draws one provider's logo at a time, rasterizing only when it changes.
pub const Logo = struct {
    image: tui.Svg,
    shown: ?*const auth.Definition = null,
    mono: bool = false,

    pub fn draw(l: *Logo, view: tui.View, def: *const auth.Definition) !void {
        const source = sources.get(def.id) orelse return;
        if (l.shown != def) {
            l.shown = null;
            _ = l.image.render(source, .{ .cols = cols, .rows = rows }) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => return,
            };
            l.shown = def;
            l.mono = std.mem.find(u8, source, "currentColor") != null;
        }
        // Black marks vanish on dark terminals, so single-colour ones
        // take the terminal's own foreground.
        if (l.mono) try l.image.drawMono(view, .{}) else try l.image.draw(view);
    }
};

test "every provider has a logo that renders" {
    for (sources.keys()) |id| try std.testing.expect(auth.find(id) != null);
    var image = tui.Svg.init(std.testing.allocator);
    defer image.deinit();
    for (&auth.catalog) |*def| {
        const source = sources.get(def.id) orelse return error.MissingLogo;
        try std.testing.expectEqual(@as(usize, rows), try image.render(source, .{ .cols = cols, .rows = rows }));
    }
}
