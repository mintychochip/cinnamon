//! Provider logos, embedded so neither sign-in nor the composer footer
//! ever fetches one. Sources and licenses are in `logos/README.md`.

const std = @import("std");

const tui = @import("tui");

const auth = @import("../provider/auth.zig");

const sources = std.StaticStringMap([]const u8).initComptime(.{
    .{ "claude", @embedFile("logos/claude.svg") },
    .{ "chatgpt", @embedFile("logos/openai.svg") },
    .{ "copilot", @embedFile("logos/copilot.svg") },
    .{ "muse-code", @embedFile("logos/muse.svg") },
    .{ "antigravity", @embedFile("logos/antigravity.svg") },
    .{ "mistral-vibe", @embedFile("logos/mistral.svg") },
    .{ "openrouter", @embedFile("logos/openrouter.svg") },
    .{ "opencode-go", @embedFile("logos/opencode.svg") },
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
    .{ "fireworks-nexus", @embedFile("logos/fireworks.svg") },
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

/// The colour a provider paints its mark with, for the sources that
/// arrive as `currentColor`. The gradients carry the stops from the
/// colour variants upstream ships — Meta's own is thirteen segments, so
/// its two blues stand in for the lot at this size — and the solids are
/// each provider's brand or main accent colour. Marks that really are
/// black and white, like OpenAI's, OpenCode's, Vercel's and xAI's, aren't here:
/// the login panel gives those the terminal's foreground, and the
/// footer a middle grey, since an image can't ask for either.
const Paint = struct {
    from: [3]u8,
    to: ?[3]u8 = null,
    /// A gradient straight across, rather than corner to corner.
    across: bool = false,

    /// One colour for the login panel's half-blocks.
    fn solid(p: Paint) [3]u8 {
        return p.at(1, 1, 3, 3);
    }

    fn at(p: Paint, x: usize, y: usize, width: usize, height: usize) [3]u8 {
        const to = p.to orelse return p.from;
        const across: f32 = @as(f32, @floatFromInt(x)) / @as(f32, @floatFromInt(width - 1));
        const down: f32 = @as(f32, @floatFromInt(y)) / @as(f32, @floatFromInt(height - 1));
        const t = if (p.across) across else (across + down) / 2;
        var out: [3]u8 = undefined;
        for (0..3) |k| {
            const a: f32 = @floatFromInt(p.from[k]);
            const b: f32 = @floatFromInt(to[k]);
            out[k] = @intFromFloat(@round(a + (b - a) * t));
        }
        return out;
    }
};

fn rgb(comptime hex: u24) [3]u8 {
    return .{ @intCast(hex >> 16), @truncate(hex >> 8), @truncate(hex) };
}

fn paint(provider: []const u8) ?Paint {
    const paints = [_]struct { []const u8, Paint }{
        .{ "anthropic", .{ .from = rgb(0xd97757) } },
        .{ "antigravity", .{ .from = rgb(0x3186ff) } },
        .{ "baseten", .{ .from = rgb(0x19e76e) } },
        // Only Cerebras's black parts take this; its orange is in the source.
        .{ "cerebras", .{ .from = rgb(0x8a8a8a) } },
        .{ "groq", .{ .from = rgb(0xf43e01) } },
        .{ "inception", .{ .from = rgb(0x17c4c4) } },
        .{ "lmstudio", .{ .from = rgb(0x5d45d7) } },
        .{ "minimax", .{ .from = rgb(0xe2167e), .to = rgb(0xfe603c), .across = true } },
        .{ "muse", .{ .from = rgb(0x0064e0), .to = rgb(0x0082fb) } },
        .{ "muse-code", .{ .from = rgb(0x0040dc), .to = rgb(0x0082fb) } },
        .{ "nebius", .{ .from = rgb(0xe0ff4f) } },
        .{ "ovhcloud", .{ .from = rgb(0x0050d7) } },
        .{ "scaleway", .{ .from = rgb(0x8d40ee) } },
        .{ "stepfun", .{ .from = rgb(0x01a9ff), .to = rgb(0x0160ff) } },
        .{ "stepfun-plan", .{ .from = rgb(0x01a9ff), .to = rgb(0x0160ff) } },
    };
    for (paints) |entry| if (std.mem.eql(u8, provider, entry[0])) return entry[1];
    return null;
}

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
        // A single-colour mark takes its provider's colour, keeping any
        // colours the source carried. The black-and-white ones take the
        // terminal's own foreground, since black vanishes on dark ones.
        if (!l.mono) return l.image.draw(view);
        if (paint(def.id)) |p| return l.image.drawTinted(view, p.solid());
        return l.image.drawMono(view, .{});
    }
};

/// Whether this terminal can show a real logo in the footer. One row of
/// half-blocks is two pixels tall, and thin marks like Muse's and
/// OpenAI's vanish from it altogether, so the icon needs the Kitty
/// graphics protocol's Unicode placeholders rather than glyphs. Only
/// the terminals known to implement placeholders get asked: `TERM`
/// names them directly, which also keeps tmux and screen out, since
/// their outer terminal never sees the transmission. Everything else
/// keeps the provider's name in text. No query goes to the terminal,
/// because a decorative icon doesn't earn a round trip at startup.
pub fn graphics(env: *const std.process.Environ.Map) bool {
    if (env.get("NO_COLOR")) |v| if (v.len > 0) return false;
    if (env.get("TMUX") != null) return false;
    const term = env.get("TERM") orelse return false;
    return std.mem.find(u8, term, "ghostty") != null or std.mem.find(u8, term, "kitty") != null;
}

/// A two-cell, one-row Kitty graphics placement, for the footer's small
/// images. The placeholder cells are ordinary text as far as layout,
/// diffing and scrolling are concerned; the caller owns the image ID,
/// the span and the setup bytes, because what it caches around them —
/// a provider, a thinking level — is its own business.
pub const Placement = struct {
    pub const size = 64; // transmitted pixels, square and mostly transparent

    // The diacritics encode row then column: U+0305 is 0 and U+030D is 1
    // in the protocol's table.
    const cells = "\u{10eeee}\u{305}\u{305}\u{10eeee}\u{305}\u{30d}";

    /// The placeholder cells, whose foreground colour carries the image ID.
    pub fn spans(id: u24) [1]tui.Span {
        return .{.{ .text = cells, .style = .{ .fg = .{ .rgb = .{
            @intCast(id >> 16), @truncate(id >> 8), @truncate(id),
        } } } }};
    }

    /// Replace `setup` with the transmission of `pixels`, which is
    /// `pixels_size` square straight-alpha RGBA. Logos keep `size`; an
    /// image retransmitted every animation frame can afford fewer.
    pub fn transmit(gpa: std.mem.Allocator, setup: *std.ArrayList(u8), id: u24, pixels: []const u8, pixels_size: usize) !void {
        std.debug.assert(pixels.len == pixels_size * pixels_size * 4);
        const encoded = try gpa.alloc(u8, std.base64.standard.Encoder.calcSize(pixels.len));
        defer gpa.free(encoded);
        const payload = std.base64.standard.Encoder.encode(encoded, pixels);
        setup.clearRetainingCapacity();
        // `U=1` makes the placement virtual — invisible itself, and the
        // prototype the placeholder cells draw — and `q=2` keeps the
        // terminal from answering into the editor's input. Chunks stay
        // inside the protocol's 4096-byte payload.
        var at: usize = 0;
        while (at < payload.len) {
            const chunk = payload[at..@min(payload.len, at + 4096)];
            const more: u8 = @intFromBool(at + chunk.len < payload.len);
            if (at == 0) {
                try setup.print(gpa, "\x1b_Ga=T,U=1,q=2,f=32,s={d},v={d},c=2,r=1,i={d},m={d};", .{ pixels_size, pixels_size, id, more });
            } else {
                try setup.print(gpa, "\x1b_Gm={d};", .{more});
            }
            try setup.appendSlice(gpa, chunk);
            try setup.appendSlice(gpa, "\x1b\\");
            at += chunk.len;
        }
    }
};

/// The current provider's logo as a two-cell terminal image. The
/// placeholder cells are ordinary text as far as layout, diffing and
/// scrolling are concerned, and the transmission is rebuilt only when
/// the provider changes — a frame never rasterizes or encodes anything.
pub const Icon = struct {
    gpa: std.mem.Allocator,
    image: tui.Svg,
    /// From the process-wide counter in the TUI library, so the logo
    /// can't meet a picture in the transcript. A reload keeps its pid
    /// and replaces its own image instead of leaving one behind.
    id: u24,
    shown: ?[]const u8 = null,
    setup: std.ArrayList(u8) = .empty,
    /// A scrolled page already sent this one; `Output` keeps it true.
    resident: bool = false,
    generation: u64 = 0,
    spans: [1]tui.Span,

    const size = Placement.size;
    const mark = 56; // the logo inside them, short of the row's full height

    pub fn init(gpa: std.mem.Allocator) Icon {
        const id = tui.picture.imageId();
        return .{ .gpa = gpa, .image = tui.Svg.init(gpa), .id = id, .spans = Placement.spans(id) };
    }

    pub fn deinit(i: *Icon) void {
        i.image.deinit();
        i.setup.deinit(i.gpa);
    }

    /// The icon for `provider`, or null where there's no logo for it —
    /// a custom endpoint, say. Borrowed until the next call.
    pub fn show(i: *Icon, provider: []const u8) !?tui.Icon {
        const source = sources.get(provider) orelse {
            i.shown = null;
            return null;
        };
        if (i.shown == null or i.shown.?.ptr != source.ptr) {
            i.shown = null;
            if (!try i.build(provider, source)) return null;
            i.shown = source;
            i.generation += 1;
        }
        return .{ .spans = &i.spans, .setup = i.setup.items, .generation = i.generation };
    }

    fn build(i: *Icon, provider: []const u8, source: []const u8) !bool {
        _ = i.image.render(source, .{ .cols = mark, .rows = mark / 2 }) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return false,
        };
        const raster = (try i.image.toRaster(i.gpa)) orelse return false;
        defer i.gpa.free(raster.rgba);
        if (raster.width > size or raster.height > size) return false;
        // A single-colour mark rasterizes black. The provider's own
        // colour goes in per pixel, gradient and all, and only the black
        // parts move, so Cerebras keeps its orange. A mark with no brand
        // colour gets a middle grey, which reads on either background;
        // an image can't ask the terminal for its foreground.
        if (std.mem.find(u8, source, "currentColor") != null) {
            const brand = paint(provider);
            for (0..raster.height) |y| for (0..raster.width) |x| {
                const p = raster.rgba[(y * raster.width + x) * 4 ..][0..4];
                if (p[3] == 0 or @max(p[0], p[1], p[2]) >= 16) continue;
                p[0..3].* = if (brand) |b| b.at(x, y, raster.width, raster.height) else .{ 0x8a, 0x8a, 0x8a };
            };
        }
        const pixels = try i.gpa.alloc(u8, size * size * 4);
        defer i.gpa.free(pixels);
        @memset(pixels, 0);
        const x0 = (size - raster.width) / 2;
        const y0 = (size - raster.height) / 2;
        for (0..raster.height) |y|
            @memcpy(pixels[((y0 + y) * size + x0) * 4 ..][0 .. raster.width * 4], raster.rgba[y * raster.width * 4 ..][0 .. raster.width * 4]);

        try Placement.transmit(i.gpa, &i.setup, i.id, pixels, Placement.size);
        return true;
    }
};

/// Logos for transcript rows, one image per provider and kept for the
/// session, because rows already in scrollback go on naming them.
pub const Icons = struct {
    gpa: std.mem.Allocator,
    known: std.ArrayList(*Icon) = .empty,

    pub fn deinit(all: *Icons) void {
        for (all.known.items) |icon| {
            icon.deinit();
            all.gpa.destroy(icon);
        }
        all.known.deinit(all.gpa);
    }

    /// Null for a provider without a logo. The icon never moves.
    pub fn get(all: *Icons, provider: []const u8) !?*const Icon {
        const source = sources.get(provider) orelse return null;
        for (all.known.items) |icon| if (icon.shown.?.ptr == source.ptr) return icon;
        try all.known.ensureUnusedCapacity(all.gpa, 1);
        const icon = try all.gpa.create(Icon);
        icon.* = .init(all.gpa);
        errdefer {
            icon.deinit();
            all.gpa.destroy(icon);
        }
        if (try icon.show(provider) == null) {
            icon.deinit();
            all.gpa.destroy(icon);
            return null;
        }
        all.known.appendAssumeCapacity(icon);
        return icon;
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

test "only terminals with placeholders get a footer image" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]struct { []const [2][]const u8, bool }{
        .{ &.{.{ "TERM", "xterm-ghostty" }}, true },
        .{ &.{.{ "TERM", "xterm-kitty" }}, true },
        .{ &.{.{ "TERM", "xterm-256color" }}, false },
        .{ &.{ .{ "TERM", "tmux-256color" }, .{ "GHOSTTY_BIN_DIR", "/usr/bin" } }, false },
        .{ &.{ .{ "TERM", "xterm-ghostty" }, .{ "TMUX", "/tmp/t,1,1" } }, false },
        .{ &.{ .{ "TERM", "xterm-kitty" }, .{ "NO_COLOR", "1" } }, false },
        .{ &.{}, false },
    }) |case| {
        var env = std.process.Environ.Map.init(arena.allocator());
        for (case[0]) |pair| try env.put(pair[0], pair[1]);
        try std.testing.expectEqual(case[1], graphics(&env));
    }
}

test "a footer icon transmits real pixels in protocol-sized chunks" {
    const testing = std.testing;
    var icon = Icon.init(testing.allocator);
    defer icon.deinit();
    try testing.expect((try icon.show("custom")) == null);

    for (&auth.catalog) |*def| {
        const shown = (try icon.show(def.id)).?;
        // Two placeholder cells, coloured with the image ID.
        try testing.expectEqual(@as(usize, 2), tui.textWidth(shown.spans[0].text));
        try testing.expect(std.mem.startsWith(u8, shown.setup, "\x1b_Ga=T,U=1,q=2,f=32,s=64,v=64,c=2,r=1,i="));
        // Reassemble the chunks the way a terminal does, so a header or
        // a boundary mistake can't pass as a picture.
        var payload: std.ArrayList(u8) = .empty;
        defer payload.deinit(testing.allocator);
        var rest = shown.setup;
        var chunks: usize = 0;
        while (rest.len > 0) {
            const semi = std.mem.findScalar(u8, rest, ';').?;
            const end = std.mem.find(u8, rest, "\x1b\\").?;
            const chunk = rest[semi + 1 .. end];
            try testing.expect(chunk.len <= 4096 and chunk.len > 0);
            try payload.appendSlice(testing.allocator, chunk);
            rest = rest[end + 2 ..];
            chunks += 1;
            if (rest.len > 0) try testing.expect(std.mem.startsWith(u8, rest, "\x1b_Gm="));
        }
        try testing.expect(chunks > 1);
        const pixels = try testing.allocator.alloc(u8, try std.base64.standard.Decoder.calcSizeForSlice(payload.items));
        defer testing.allocator.free(pixels);
        try std.base64.standard.Decoder.decode(pixels, payload.items);
        try testing.expectEqual(@as(usize, 64 * 64 * 4), pixels.len);
        // Every mark lands visible pixels — the thin ones included —
        // inside a transparent frame, and none of them is the black a
        // single-colour logo rasterizes to.
        var visible: usize = 0;
        var at: usize = 0;
        while (at < pixels.len) : (at += 4) {
            const p = pixels[at..][0..4];
            if (p[3] > 0) visible += 1;
            if (std.mem.eql(u8, def.id, "muse-code"))
                try testing.expect(p[3] == 0 or @max(p[0], p[1], p[2]) >= 16);
        }
        try testing.expect(visible > 200 and visible < 64 * 64);
        try testing.expectEqual(@as(u8, 0), pixels[3]);
    }
    // The same provider again rebuilds nothing; a new one does.
    const again = (try icon.show(auth.catalog[auth.catalog.len - 1].id)).?;
    const generation = again.generation;
    try testing.expectEqual(generation, (try icon.show(auth.catalog[auth.catalog.len - 1].id)).?.generation);
    try testing.expect((try icon.show("claude")).?.generation > generation);
}

fn shownPixels(icon: *Icon, provider: []const u8) ![]u8 {
    const shown = (try icon.show(provider)).?;
    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(std.testing.allocator);
    var rest = shown.setup;
    while (rest.len > 0) {
        const semi = std.mem.findScalar(u8, rest, ';').?;
        const end = std.mem.find(u8, rest, "\x1b\\").?;
        try payload.appendSlice(std.testing.allocator, rest[semi + 1 .. end]);
        rest = rest[end + 2 ..];
    }
    const pixels = try std.testing.allocator.alloc(u8, try std.base64.standard.Decoder.calcSizeForSlice(payload.items));
    errdefer std.testing.allocator.free(pixels);
    try std.base64.standard.Decoder.decode(pixels, payload.items);
    return pixels;
}

test "single-colour logos carry their brand colour, gradients included" {
    const testing = std.testing;
    var icon = Icon.init(testing.allocator);
    defer icon.deinit();

    // Meta and Muse are blue all the way across, and shaded: the green
    // channel really moves between the gradient's ends.
    for ([_][]const u8{ "muse", "muse-code" }) |provider| {
        const pixels = try shownPixels(&icon, provider);
        defer testing.allocator.free(pixels);
        var low: u8 = 255;
        var high: u8 = 0;
        var at: usize = 0;
        while (at < pixels.len) : (at += 4) {
            const p = pixels[at..][0..4];
            if (p[3] == 0) continue;
            try testing.expect(p[0] < 20 and p[2] > 200);
            low = @min(low, p[1]);
            high = @max(high, p[1]);
        }
        try testing.expect(high - low > 10);
    }
    // MiniMax runs pink to orange across the mark.
    {
        const pixels = try shownPixels(&icon, "minimax");
        defer testing.allocator.free(pixels);
        var pink = false;
        var orange = false;
        var at: usize = 0;
        while (at < pixels.len) : (at += 4) {
            const p = pixels[at..][0..4];
            if (p[3] == 0) continue;
            if (p[0] > 200 and p[1] < 60 and p[2] > 90) pink = true;
            if (p[0] > 240 and p[1] > 70 and p[2] < 90) orange = true;
        }
        try testing.expect(pink and orange);
    }
    // A solid brand colour lands exactly, a black-and-white mark stays
    // grey, and Cerebras keeps the orange its source carried.
    for ([_]struct { []const u8, [3]u8 }{
        .{ "groq", rgb(0xf43e01) },
        .{ "openai", rgb(0x8a8a8a) },
        .{ "cerebras", rgb(0xf15a29) },
    }) |case| {
        const pixels = try shownPixels(&icon, case[0]);
        defer testing.allocator.free(pixels);
        var found = false;
        var at: usize = 0;
        while (at < pixels.len) : (at += 4) {
            const p = pixels[at..][0..4];
            if (p[3] > 0 and std.mem.eql(u8, p[0..3], &case[1])) found = true;
            if (std.mem.eql(u8, case[0], "openai") and p[3] > 0)
                try testing.expect(p[0] == p[1] and p[1] == p[2]);
        }
        try testing.expect(found);
    }

    // The login panel gets the same colours in half-blocks, with
    // Cerebras's orange no longer flattened into the foreground.
    var logo: Logo = .{ .image = tui.Svg.init(testing.allocator) };
    defer logo.image.deinit();
    var canvas = tui.Canvas.init(testing.allocator);
    defer canvas.deinit();
    for ([_]struct { []const u8, []const u8 }{
        .{ "muse", "0;115;238" },
        .{ "groq", "244;62;1" },
        .{ "cerebras", "241;90;41" },
    }) |case| {
        try logo.draw(try canvas.begin(.{ .cols = cols, .rows = rows }), auth.find(case[0]).?);
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try canvas.write(&out.writer);
        try testing.expect(std.mem.find(u8, out.written(), case[1]) != null);
    }
}
