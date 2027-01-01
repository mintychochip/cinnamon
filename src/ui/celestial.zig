//! Thinking levels as small celestial bodies, one ink and eleven forms:
//! loose dust for auto, an eclipse for off, then a comet and moons and
//! planets up through a sun to a galaxy. This is the solid texture from
//! the prototype, with its animation kept: the caller hands in a
//! quantized frame, and the same formulas turn the moons, rays, comet,
//! spiral, corona, phases and loose dust at that moment.
//!
//! The artwork has a single colour, and tone comes from opacity alone.
//! One light from the top left falls across every body in four hard
//! sections over a faint full disc, so a crescent still reads as a sphere
//! and band and crater cuts land in shadow rather than punching through
//! to the background. Sizes stay large and sparse, because at two footer
//! cells there's no room for a halo or ambient stars to lean on.

const std = @import("std");
const tui = @import("tui");
const logos = @import("logos.zig");
const Level = @import("../provider/thinking.zig").Level;

// Footer icons all shared seed 1 in the prototype, and its idle clock
// stood at 1.2 when the artwork was approved. Frame zero is that
// moment; each frame after it advances the clock by the caller's 160ms
// step, so a caller that wants a turn to run livelier just accumulates
// phase faster and hands in the frames it reaches.
const seed: f64 = 1;
const frame_seconds: f64 = 0.16;

// A slate a little brighter than the footer's middle grey, because tone
// here is opacity and the darkest sections were sinking into a dark
// terminal. It stays mid enough to read on a light one too — an image
// can't ask the terminal for its foreground.
const ink = "#95a0ae";

// Transmitted pixels, square. Two footer cells are roughly this tall
// even doubled, and this image goes over the wire on every animation
// frame, so a logo's 64 would mostly buy SSH traffic.
const raster_size = 36;

/// What one level draws. Everything a form doesn't name stays at the
/// prototype's base, which is how its table read too: a plain disc with
/// the shadow well clear of it, and nothing else in the sky.
const Params = struct {
    r: f64 = 9,
    shadow: f64 = 2.6,
    flat: f64 = 0,
    surface: f64 = 0,
    craters: f64 = 0,
    corona: f64 = 0,
    mass: f64 = 0,
    ring: f64 = 0,
    orbits: f64 = 0,
    moons: f64 = 0,
    satellite: f64 = 0,
    rays: f64 = 0,
    ray_fill: f64 = 0,
    comet: f64 = 0,
    spiral: f64 = 0,
    tilt: f64 = 0,
    /// How far the view crops in on the 48-unit frame. The prototype
    /// drew every form to one scale, which left a plain moon marooned
    /// in margin the ring and the galaxy needed; each level instead
    /// crops to just past its own farthest reach over the whole
    /// animation, so the forms share a footprint and none clips.
    zoom: f64 = 1,
};

fn params(level: Level) Params {
    return switch (level) {
        // No level is sent, so the dust never settled into a planet.
        .auto => .{ .r = 0, .mass = 1, .zoom = 1.07 },
        // A total eclipse: only the corona remains.
        .off => .{ .r = 12, .shadow = 0.05, .corona = 1, .zoom = 1.55 },
        // A plain toggle with no depth gets eight short, even rays.
        .on => .{ .r = 9, .rays = 0.48, .zoom = 1.42 },
        // Barely thinking. There's no body at all, just head and tail,
        // stretched along their diagonal nearly corner to corner.
        .instant => .{ .r = 0, .comet = 1 },
        .minimal => .{ .r = 12.5, .shadow = 0.48, .craters = 0.7, .tilt = 5, .zoom = 1.65 },
        .low => .{ .r = 12.5, .shadow = 1.02, .flat = 1, .craters = 1, .zoom = 1.65 },
        .medium => .{ .r = 13, .shadow = 1.8, .surface = 1, .moons = 1, .satellite = 1, .zoom = 1.13 },
        // The wide forms can't crop, so the body inside grows instead:
        // a bigger globe under the ring and inside the orbits, where
        // the prototype's sheet could afford the air.
        .high => .{ .r = 12.5, .surface = 0.55, .ring = 1, .tilt = -24 },
        .xhigh => .{ .r = 11, .surface = 0.8, .orbits = 3, .moons = 3, .tilt = -10 },
        // The planet ignites: sixteen uneven rays, twice plain on's count.
        .max => .{ .r = 10.5, .surface = 0.35, .rays = 1, .ray_fill = 1, .zoom = 1.04 },
        .ultra => .{ .r = 5.5, .spiral = 1, .tilt = -14, .zoom = 1.04 },
    };
}

const orbit_shape = [3][3]f64{ .{ 17, 7, -16 }, .{ 20, 8.5, 14 }, .{ 22, 11, -38 } };
const crater_shape = [4][3]f64{ .{ -0.38, -0.28, 0.17 }, .{ 0.08, 0.18, 0.23 }, .{ 0.42, -0.42, 0.12 }, .{ -0.12, 0.52, 0.13 } };

/// The current level's body as a two-cell terminal image, rebuilt only
/// when the level or the animation frame changes. The placement
/// itself — placeholder cells and chunked Kitty transmission — is the
/// one the provider logos use.
pub const Icon = struct {
    gpa: std.mem.Allocator,
    image: tui.Svg,
    /// From the process-wide counter in the TUI library, so this can't
    /// meet the provider logo beside it or a picture in the transcript.
    id: u24,
    shown: ?Level = null,
    shown_frame: i64 = 0,
    setup: std.ArrayList(u8) = .empty,
    generation: u64 = 0,
    spans: [1]tui.Span,

    pub fn init(gpa: std.mem.Allocator) Icon {
        const id = tui.picture.imageId();
        return .{ .gpa = gpa, .image = tui.Svg.init(gpa), .id = id, .spans = logos.Placement.spans(id) };
    }

    pub fn deinit(i: *Icon) void {
        i.image.deinit();
        i.setup.deinit(i.gpa);
    }

    /// The icon for `level` at animation `frame`, a quantized count of
    /// 160ms steps from the prototype's approved moment. Every level
    /// has a form, so null only means the generated SVG wouldn't
    /// rasterize and the text stands alone. Borrowed until the next
    /// call that changes the level or the frame.
    pub fn show(i: *Icon, level: Level, frame: i64) !?tui.Icon {
        if (i.shown != level or i.shown_frame != frame) {
            i.shown = null;
            if (!try i.build(level, frame)) return null;
            i.shown = level;
            i.shown_frame = frame;
            i.generation += 1;
        }
        return .{ .spans = &i.spans, .setup = i.setup.items, .generation = i.generation };
    }

    fn build(i: *Icon, level: Level, frame: i64) !bool {
        const source = try svg(i.gpa, level, frame);
        defer i.gpa.free(source);
        const size = raster_size;
        // The rasterizer counts half-blocks, so a square takes half as
        // many rows as columns. Each level's crop carries its own
        // padding, so the artwork fills the square.
        _ = i.image.render(source, .{ .cols = size, .rows = size / 2 }) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return false,
        };
        const raster = (try i.image.toRaster(i.gpa)) orelse return false;
        defer i.gpa.free(raster.rgba);
        if (raster.width != size or raster.height != size) return false;
        try logos.Placement.transmit(i.gpa, &i.setup, i.id, raster.rgba, size);
        return true;
    }
};

fn clamp(x: f64) f64 {
    return @min(1, @max(0, x));
}

fn lerp(a: f64, b: f64, x: f64) f64 {
    return a + (b - a) * x;
}

/// One level's SVG, in the prototype's 48-unit frame and its own drawing
/// order. What the prototype set through CSS for the footer cells rather
/// than the larger sheet — ring 3.2, orbits 1.5, the ring's cut lane 5.6,
/// solid spiral arms at 2 — is written straight into the shapes here,
/// since thin strokes that read at sheet size vanish in two cells. The
/// rasterizer takes radial gradients, luminance masks and transforms, so
/// nothing needed flattening into explicit clips; only the `<use>` of the
/// near ring arc became the path itself, twice.
fn svg(gpa: std.mem.Allocator, level: Level, frame: i64) ![]u8 {
    var d: Drawing = .{
        .gpa = gpa,
        .p = params(level),
        .t = 1.2 + @as(f64, @floatFromInt(frame)) * frame_seconds,
    };
    errdefer d.out.deinit(gpa);
    try d.draw();
    return d.out.toOwnedSlice(gpa);
}

const Drawing = struct {
    gpa: std.mem.Allocator,
    p: Params,
    /// The prototype's clock, in seconds.
    t: f64,
    out: std.ArrayList(u8) = .empty,

    fn print(d: *Drawing, comptime format: []const u8, args: anytype) !void {
        try d.out.print(d.gpa, format, args);
    }

    fn draw(d: *Drawing) !void {
        const p = d.p;
        const t = d.t;
        const sin = std.math.sin;
        const cos = std.math.cos;
        const r = p.r * (1 + sin(t * 1.5 + seed) * 0.02);
        // The eclipse is only its corona, and the galaxy core stays small
        // enough for the arms to separate.
        const body = r * (1 - p.corona) * (1 - 0.35 * p.spiral);

        // The crop is the view itself rather than a transform, so the
        // masks in user space keep lining up with what they cut.
        const half = 24 / p.zoom;
        try d.print("<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"{d:.3} {d:.3} {d:.3} {d:.3}\"><defs>", .{
            24 - half, 24 - half, half * 2, half * 2,
        });
        // One light, top left, cut into four hard sections by paired stops
        // at each boundary. Planets and moons step down toward the dark
        // limb; the sun makes its own light, so its sections stay close,
        // and plain on sits partway between the two by its ray amount.
        try d.print("<radialGradient id=\"shade\" cx=\"34%\" cy=\"28%\" r=\"78%\">", .{});
        const falloff = [4]f64{ 1, 0.85, 0.68, 0.50 };
        const flat = [4]f64{ 1, 0.94, 0.87, 0.8 };
        for ([8]f64{ 0, 0.36, 0.36, 0.6, 0.6, 0.82, 0.82, 1 }, 0..) |offset, i| {
            const section = i >> 1;
            try d.print("<stop offset=\"{d:.3}\" stop-color=\"{s}\" stop-opacity=\"{d:.3}\"/>", .{
                offset, ink, lerp(falloff[section], flat[section], clamp(p.rays)),
            });
        }
        try d.print("</radialGradient>", .{});
        if (p.ring > 0) {
            // The far arc hides behind the globe even where the globe is
            // faint, and the near arc cuts its own clear lane through it.
            try d.print("<mask id=\"rear\" maskUnits=\"userSpaceOnUse\" x=\"0\" y=\"0\" width=\"48\" height=\"48\">" ++
                "<rect width=\"48\" height=\"48\" fill=\"#fff\"/><circle cx=\"24\" cy=\"24\" r=\"{d:.3}\" fill=\"#000\"/></mask>", .{r + 1});
            try d.print("<mask id=\"gap\" maskUnits=\"userSpaceOnUse\" x=\"0\" y=\"0\" width=\"48\" height=\"48\">" ++
                "<rect width=\"48\" height=\"48\" fill=\"#fff\"/><path d=\"{s}\" fill=\"none\" stroke=\"#000\" stroke-width=\"5.6\" ", .{near_arc});
            try d.ringTransform();
            try d.print("/></mask>", .{});
        }
        if (body > 0) {
            // The phase, the bands and the craters all live in this mask,
            // so the solid disc gets its detail from cuts rather than a
            // second colour. Moving the shadow's centre out as it grows is
            // what straightens the quarter moon's terminator.
            const shadow_r = 1.03 + 16 * p.flat;
            // The terminator breathes across the disc — over a tenth of
            // the radius each way, damped on the flat quarter moon
            // where the straight edge would read as sliding. This is
            // the only motion a plain moon has, so it can't be shy.
            const shadow = p.shadow + 16 * p.flat + sin(t * 0.9 + seed) * 0.10 * (1 - 0.4 * p.flat);
            try d.print("<mask id=\"solid\" maskUnits=\"userSpaceOnUse\" x=\"0\" y=\"0\" width=\"48\" height=\"48\">" ++
                "<rect width=\"48\" height=\"48\" fill=\"#fff\"/>" ++
                "<circle cx=\"{d:.3}\" cy=\"{d:.3}\" r=\"{d:.3}\" fill=\"#000\"/>", .{ 24 + shadow * r, 24 - r * 0.08, r * shadow_r });
            // Three thin stripes for planets, none once the sun takes over.
            const band_opacity = clamp((p.surface - 0.4) * 7);
            if (band_opacity > 0) for ([3]f64{ -0.42, 0.05, 0.48 }, 0..) |f, i| {
                const fi: f64 = @floatFromInt(i);
                try d.print("<ellipse cx=\"{d:.3}\" cy=\"{d:.3}\" rx=\"{d:.3}\" ry=\"{d:.3}\" transform=\"rotate(-3 24 24)\" fill=\"#000\" opacity=\"{d:.3}\"/>", .{
                    // Mostly the vertical drift, since a band wider
                    // than the disc barely notices sliding sideways.
                    24 + sin(t * 1.1 + fi * 1.7) * r * 0.1, 24 + r * f + sin(t * 0.9 + fi * 1.7) * 0.6, r * 1.05, @max(0.55, r * 0.06), band_opacity,
                });
            };
            if (p.craters > 0) for (crater_shape[0..3]) |crater| {
                try d.print("<circle cx=\"{d:.3}\" cy=\"{d:.3}\" r=\"{d:.3}\" fill=\"#000\" opacity=\"{d:.3}\"/>", .{
                    // The surface turns a little under the light.
                    24 + (crater[0] + sin(t * 0.8 + seed) * 0.09) * r, 24 + crater[1] * r, crater[2] * r * 0.82, p.craters,
                });
            };
            try d.print("</mask>", .{});
        }
        try d.print("</defs>", .{});

        if (p.spiral > 0) {
            const scale = 0.72 + 0.28 * p.spiral;
            try d.print("<g fill=\"none\" stroke=\"{s}\" stroke-linecap=\"round\" stroke-width=\"2.3\" opacity=\"{d:.3}\" " ++
                "transform=\"translate(24 24) rotate({d:.3}) scale({d:.3} {d:.3}) translate(-24 -24)\">", .{
                ink, p.spiral, -16 + t * 18, scale, scale * 0.74,
            });
            for ([3]f64{ 0, 2.09, 4.19 }) |offset| {
                try d.print("<path d=\"", .{});
                for (0..43) |i| {
                    const a: f64 = @as(f64, @floatFromInt(i)) / 42 * 4.4;
                    const reach = 2.5 + a * 4.1;
                    try d.print("{s}{d:.1} {d:.1}", .{
                        if (i > 0) "L" else "M",
                        24 + cos(a + offset) * reach,
                        24 + sin(a + offset) * reach,
                    });
                }
                try d.print("\"/>", .{});
            }
            try d.print("</g>", .{});
        }

        if (p.rays > 0) {
            try d.print("<g fill=\"none\" stroke=\"{s}\" stroke-linecap=\"round\" transform=\"rotate({d:.3} 24 24)\">", .{ ink, t * 10 });
            for (0..16) |i| {
                // On gets eight short rays; the odd eight only arrive at max.
                const amount = if (i % 2 == 1) p.ray_fill else p.rays;
                if (amount <= 0) continue;
                const fi: f64 = @floatFromInt(i);
                const a = fi / 16 * std.math.pi * 2;
                const flicker = 0.92 + 0.08 * sin(t * 3.2 + fi * 1.93);
                const inner = r + 1.2;
                const outer = inner + amount * (if (i % 2 == 1) @as(f64, 6) else 9) * flicker;
                try d.print("<line x1=\"{d:.3}\" y1=\"{d:.3}\" x2=\"{d:.3}\" y2=\"{d:.3}\" stroke-width=\"{d:.1}\" opacity=\"{d:.3}\"/>", .{
                    24 + cos(a) * inner,                    24 + sin(a) * inner,
                    24 + cos(a) * outer,                    24 + sin(a) * outer,
                    if (i % 2 == 1) @as(f64, 1.8) else 2.4, clamp(amount * 4),
                });
            }
            try d.print("</g>", .{});
        }

        for (orbit_shape, 0..) |orbit, i| {
            const fi: f64 = @floatFromInt(i);
            const opacity = clamp(p.orbits - fi) * 0.78;
            if (opacity <= 0) continue;
            try d.print("<ellipse cx=\"24\" cy=\"24\" rx=\"{d:.3}\" ry=\"{d:.3}\" fill=\"none\" stroke=\"{s}\" stroke-width=\"1.7\" " ++
                "opacity=\"{d:.3}\" transform=\"rotate({d:.3} 24 24)\"/>", .{
                orbit[0], orbit[1], ink, opacity, orbit[2] + p.tilt + sin(t * 0.45 + fi) * 3,
            });
        }

        if (p.ring > 0) {
            try d.print("<g mask=\"url(#rear)\"><path d=\"M1.5 24A22.5 5 0 0 1 46.5 24\" fill=\"none\" stroke=\"{s}\" " ++
                "stroke-width=\"3.2\" opacity=\"{d:.3}\" ", .{ ink, p.ring });
            try d.ringTransform();
            try d.print("/></g>", .{});
        }

        // The body proper. The faint full disc is the dark side the lit
        // core sits on, and the gap mask takes the ring's lane out of
        // both of them at once.
        if (p.ring > 0) try d.print("<g mask=\"url(#gap)\">", .{}) else try d.print("<g>", .{});
        if (body > 0)
            try d.print("<circle cx=\"24\" cy=\"24\" r=\"{d:.3}\" fill=\"{s}\" opacity=\"0.20\"/>", .{ body, ink });
        if (p.mass > 0) try d.mass();
        if (body > 0)
            try d.print("<circle cx=\"24\" cy=\"24\" r=\"{d:.3}\" fill=\"url(#shade)\" mask=\"url(#solid)\"/>", .{body});
        try d.print("</g>", .{});

        if (p.corona > 0)
            // Pulsing in radius and weight together; the crop magnifies
            // the stroke, so the drawn one is thinner than it looks.
            try d.print("<circle cx=\"24\" cy=\"24\" r=\"{d:.3}\" fill=\"none\" stroke=\"{s}\" stroke-width=\"{d:.3}\" opacity=\"{d:.3}\"/>", .{
                r + 0.4 + sin(t * 2.0) * 0.7, ink, 2.0 + 0.4 * sin(t * 2.0 + 1.2), p.corona,
            });

        if (p.ring > 0) {
            try d.print("<path d=\"{s}\" fill=\"none\" stroke=\"{s}\" stroke-width=\"3.2\" opacity=\"{d:.3}\" ", .{ near_arc, ink, p.ring });
            try d.ringTransform();
            try d.print("/>", .{});
        }

        for (orbit_shape, 0..) |orbit, i| {
            const fi: f64 = @floatFromInt(i);
            const amount = clamp(p.moons - fi);
            if (amount <= 0) continue;
            // A lone satellite rides a circle clear of the planet's edge;
            // the system's moons keep to their tilted ellipses.
            const a = t * (0.85 - fi * 0.17) * (if (i % 2 == 1) @as(f64, -1) else 1) + seed + fi * 2.2;
            const th = (orbit[2] + p.tilt + sin(t * 0.45 + fi) * 3) * std.math.pi / 180;
            const x = cos(a) * orbit[0];
            const y = sin(a) * lerp(orbit[1], orbit[0], p.satellite);
            try d.print("<circle cx=\"{d:.3}\" cy=\"{d:.3}\" r=\"{d:.3}\" fill=\"url(#shade)\" opacity=\"{d:.3}\"/>", .{
                24 + x * cos(th) - y * sin(th),
                24 + x * sin(th) + y * cos(th),
                (3.1 - fi * 0.35) * amount,
                amount,
            });
        }

        if (p.comet > 0) {
            // The meteor is the whole mark at instant, so the tail nearly
            // spans the frame and the ride along the diagonal shuttles
            // without either end leaving it.
            const q = sin(t * 1.6 + seed);
            try d.print("<g opacity=\"{d:.3}\" transform=\"translate({d:.3} {d:.3}) rotate({d:.3})\">" ++
                "<path d=\"M-4 0H-34M-3 3.5-26 8M-3-3.5-25-8\" fill=\"none\" stroke=\"{s}\" stroke-width=\"2.6\" stroke-linecap=\"round\"/>" ++
                "<circle r=\"4.6\" fill=\"url(#shade)\"/></g>", .{
                p.comet, 36.5 + 2 * q, 15.5 - 1.2 * q, -28 + 4 * sin(t * 0.9 + seed), ink,
            });
        }
        try d.print("</svg>", .{});
    }

    const near_arc = "M1.5 24A22.5 5 0 0 0 46.5 24";

    fn ringTransform(d: *Drawing) !void {
        const p = d.p;
        try d.print("transform=\"translate(24 24) rotate({d:.3}) scale({d:.3} {d:.3}) translate(-24 -24)\"", .{
            p.tilt + std.math.sin(d.t * 0.9) * 3, 0.6 + 0.4 * p.ring, 0.35 + 0.65 * p.ring,
        });
    }

    /// Auto's nebula. Without a screen to fade the edge, the main body
    /// pulls in tighter than the rolling contour and loose clumps carry
    /// the rest of the mass.
    fn mass(d: *Drawing) !void {
        try d.print("<path fill=\"url(#shade)\" d=\"", .{});
        try d.contour(24, 24, 96, .main);
        // The clumps ride visibly around the mass, a few tenths of a
        // radian a second either way; the prototype sheet could let
        // them drift, but in two cells that read as still.
        for ([_][5]f64{
            .{ -0.7, 17, 2.8, 1.7, 0.28 },
            .{ 2.5, 17.5, 2.1, 4.2, -0.22 },
            .{ 0.9, 18, 1.6, 2.6, 0.36 },
            .{ -2.2, 18.5, 1.1, 5.9, -0.31 },
        }) |clump| {
            const a = clump[0] + d.t * clump[4];
            try d.contour(
                24 + std.math.cos(a) * clump[1] * d.p.mass,
                24 + std.math.sin(a) * clump[1] * d.p.mass,
                40,
                .{ .clump = .{ clump[2], clump[3] } },
            );
        }
        try d.print("\"/>", .{});
    }

    const Contour = union(enum) { main, clump: [2]f64 };

    fn contour(d: *Drawing, cx: f64, cy: f64, n: usize, shape: Contour) !void {
        const sin = std.math.sin;
        const cos = std.math.cos;
        for (0..n) |i| {
            const a: f64 = @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n)) * std.math.pi * 2;
            const radius = switch (shape) {
                // The same contour that bounded the dust field, plumped
                // up: a higher base and the variance compressed, or the
                // spikes kept the mass itself small.
                .main => @max(9, 14.6 + (cloudRadius(a, d.t) - 12.7) * 0.92),
                .clump => |clump| clump[0] * (1 + 0.24 * sin(3 * a + clump[1] + d.t * 0.8) + 0.12 * cos(5 * a - clump[1])),
            } * d.p.mass;
            try d.print("{s}{d:.2} {d:.2}", .{
                if (i > 0) "L" else "M", cx + cos(a) * radius, cy + sin(a) * radius,
            });
        }
        try d.print("Z", .{});
    }
};

fn cloudRadius(a: f64, t: f64) f64 {
    const sin = std.math.sin;
    const cos = std.math.cos;
    // The long axis itself turns slowly while the edge rolls over it,
    // the harmonics at about twice the sheet's pace.
    return 12.7 + 2.9 * cos(2 * (a - t * 0.12) + 1.1) + 2.1 * sin(3 * a + t * 1.0) +
        1.6 * cos(5 * a - t * 0.8) + 0.8 * sin(7 * a + t * 1.3);
}

fn rasterFor(level: Level) !tui.Svg.Raster {
    return rasterAt(level, 0);
}

fn rasterAt(level: Level, frame: i64) !tui.Svg.Raster {
    const gpa = std.testing.allocator;
    const source = try svg(gpa, level, frame);
    defer gpa.free(source);
    var image = tui.Svg.init(gpa);
    defer image.deinit();
    _ = try image.render(source, .{ .cols = raster_size, .rows = raster_size / 2 });
    return (try image.toRaster(gpa)).?;
}

fn alphaAt(raster: tui.Svg.Raster, x: usize, y: usize) u8 {
    return raster.rgba[(y * raster.width + x) * 4 + 3];
}

test "every level draws its own form in the one ink" {
    const testing = std.testing;
    const levels = std.meta.tags(Level);
    var hashes: [levels.len]u64 = undefined;
    for (levels, 0..) |level, n| {
        const raster = try rasterFor(level);
        defer testing.allocator.free(raster.rgba);
        try testing.expectEqual(@as(usize, raster_size), raster.width);
        try testing.expectEqual(@as(usize, raster_size), raster.height);
        hashes[n] = std.hash.Wyhash.hash(0, raster.rgba);

        var visible: usize = 0;
        var x0: usize = raster_size;
        var y0: usize = raster_size;
        var x1: usize = 0;
        var y1: usize = 0;
        for (0..raster_size) |y| for (0..raster_size) |x| {
            const p = raster.rgba[(y * raster_size + x) * 4 ..][0..4];
            if (p[3] == 0) continue;
            visible += 1;
            x0 = @min(x0, x);
            y0 = @min(y0, y);
            x1 = @max(x1, x + 1);
            y1 = @max(y1, y + 1);
            // Tone is opacity, never colour: an antialiased edge may
            // round a step, but the ink itself never moves.
            for (p[0..3], [3]u8{ 0x95, 0xa0, 0xae }) |channel, want|
                try testing.expect(channel +| 1 >= want and want +| 1 >= channel);
        };
        // Every form fills most of its frame in at least one direction
        // — the diagonal comet and the ringed planet are shallow the
        // other way — and leaves the corners to the terminal. A full
        // moon's disc legitimately covers past half the square.
        try testing.expect(visible > 100 and visible < raster_size * raster_size * 2 / 3);
        try testing.expect(@max(x1 - x0, y1 - y0) >= 40);
        try testing.expect(x1 - x0 >= 24 and y1 - y0 >= 18);
        try testing.expectEqual(@as(u8, 0), alphaAt(raster, 0, 0));
        try testing.expectEqual(@as(u8, 0), alphaAt(raster, raster_size - 1, raster_size - 1));
    }
    // Eleven levels, eleven pictures. A table entry collapsing onto its
    // neighbour would still render, and this is what catches it.
    for (hashes, 0..) |hash, i| for (hashes[i + 1 ..]) |other|
        try testing.expect(hash != other);
}

test "the light falls in four hard sections, flatter on the sun" {
    const testing = std.testing;
    // Paired stops at every boundary are what makes the sections hard;
    // the tones between them lerp from a planet's falloff to the sun's
    // by the ray amount, which puts plain on partway along.
    for ([_]struct { Level, [4][]const u8 }{
        .{ .medium, .{ "1.000", "0.850", "0.680", "0.500" } },
        .{ .on, .{ "1.000", "0.893", "0.771", "0.644" } },
        .{ .max, .{ "1.000", "0.940", "0.870", "0.800" } },
    }) |case| {
        const source = try svg(testing.allocator, case[0], 0);
        defer testing.allocator.free(source);
        for ([_][]const u8{ "0.360", "0.600", "0.820" }) |boundary| {
            var needle: [32]u8 = undefined;
            const text = try std.fmt.bufPrint(&needle, "offset=\"{s}\"", .{boundary});
            try testing.expectEqual(@as(usize, 2), std.mem.count(u8, source, text));
        }
        for (case[1]) |tone| {
            var needle: [32]u8 = undefined;
            const text = try std.fmt.bufPrint(&needle, "stop-opacity=\"{s}\"", .{tone});
            try testing.expectEqual(@as(usize, 2), std.mem.count(u8, source, text));
        }
    }

    // And the sections survive the rasterizer, sitting on the faint disc:
    // a section at opacity a over the dark side lands at a + .20(1-a).
    // The sun's dimmest section stays far brighter than a planet's.
    for ([_]struct { Level, [4]u8 }{
        .{ .medium, .{ 255, 224, 190, 153 } },
        .{ .max, .{ 255, 243, 229, 214 } },
    }) |case| {
        const raster = try rasterFor(case[0]);
        defer testing.allocator.free(raster.rgba);
        for (case[1]) |tone| {
            var found = false;
            var at: usize = 3;
            while (at < raster.rgba.len) : (at += 4) {
                const alpha = raster.rgba[at];
                if (alpha +| 2 >= tone and tone +| 2 >= alpha) found = true;
            }
            try testing.expect(found);
        }
    }
}

test "the ring cuts its lane and the eclipse keeps only its corona" {
    const testing = std.testing;
    // Well inside the globe, a planet's dark side means no pixel is ever
    // empty — bands and shadow cut the lit core, not the disc under it.
    // The near ring is the exception, because its clear lane takes both.
    for ([_]struct { Level, bool }{ .{ .medium, false }, .{ .high, true } }) |case| {
        const raster = try rasterFor(case[0]);
        defer testing.allocator.free(raster.rgba);
        var empty: usize = 0;
        for (0..raster_size) |y| for (0..raster_size) |x| {
            const dx: f64 = @as(f64, @floatFromInt(x)) + 0.5 - raster_size / 2;
            const dy: f64 = @as(f64, @floatFromInt(y)) + 0.5 - raster_size / 2;
            if (dx * dx + dy * dy <= 12 * 12 and alphaAt(raster, x, y) == 0) empty += 1;
        };
        try testing.expectEqual(case[1], empty > 10);
    }

    // Off has no disc to be dark: the centre is the terminal's, and the
    // corona is a ring of ink around it.
    const eclipse = try rasterFor(.off);
    defer testing.allocator.free(eclipse.rgba);
    try testing.expectEqual(@as(u8, 0), alphaAt(eclipse, raster_size / 2, raster_size / 2));
    var corona: usize = 0;
    for (0..raster_size) |x| if (alphaAt(eclipse, x, raster_size / 2) > 0) {
        corona += 1;
    };
    try testing.expect(corona >= 4 and corona <= 12);

    // The nebula is solid where an eclipse is empty, and its clumps put
    // ink well outside the main contour.
    const nebula = try rasterFor(.auto);
    defer testing.allocator.free(nebula.rgba);
    try testing.expect(alphaAt(nebula, raster_size / 2, raster_size / 2) > 100);
    var reach: f64 = 0;
    for (0..raster_size) |y| for (0..raster_size) |x| {
        if (alphaAt(nebula, x, y) == 0) continue;
        const dx: f64 = @as(f64, @floatFromInt(x)) + 0.5 - raster_size / 2;
        const dy: f64 = @as(f64, @floatFromInt(y)) + 0.5 - raster_size / 2;
        reach = @max(reach, @sqrt(dx * dx + dy * dy));
    };
    try testing.expect(reach > 22);
}

test "every form moves each frame and never clips the frame edge" {
    const testing = std.testing;
    for (std.meta.tags(Level)) |level| {
        const first = try rasterAt(level, 0);
        defer testing.allocator.free(first.rgba);
        const next = try rasterAt(level, 1);
        defer testing.allocator.free(next.rgba);
        // One 160ms step has to read as motion, not a re-encode: the
        // plain moons rely on the terminator and craters alone, and
        // even they shift ink across a good stretch of pixels.
        var changed: usize = 0;
        for (0..raster_size * raster_size) |at| {
            if (first.rgba[at * 4 + 3] != next.rgba[at * 4 + 3]) changed += 1;
        }
        try testing.expect(changed >= 32);

        // Sampled across minutes of phase — moons at their extremes,
        // rays and spiral arms swung onto the axes, the comet at both
        // ends of its ride — the outermost pixel ring stays clear, so
        // each level's crop holds for the whole animation.
        for ([_]i64{ 0, 3, 9, 17, 31, 53, 97, 211, 499, 1009 }) |frame| {
            const raster = try rasterAt(level, frame);
            defer testing.allocator.free(raster.rgba);
            for (0..raster_size) |at| {
                try testing.expectEqual(@as(u8, 0), alphaAt(raster, at, 0));
                try testing.expectEqual(@as(u8, 0), alphaAt(raster, at, raster_size - 1));
                try testing.expectEqual(@as(u8, 0), alphaAt(raster, 0, at));
                try testing.expectEqual(@as(u8, 0), alphaAt(raster, raster_size - 1, at));
            }
        }
    }
}

test "the icon caches its level and frame, bumping the generation only on a change" {
    const testing = std.testing;
    var icon = Icon.init(testing.allocator);
    defer icon.deinit();

    const high = (try icon.show(.high, 7)).?;
    try testing.expectEqual(@as(usize, 2), tui.textWidth(high.spans[0].text));
    try testing.expect(std.mem.startsWith(u8, high.setup, "\x1b_Ga=T,U=1,q=2,f=32,s=36,v=36,c=2,r=1,i="));
    // The same level and frame again hands back the very bytes sent.
    const again = (try icon.show(.high, 7)).?;
    try testing.expectEqual(high.generation, again.generation);
    try testing.expectEqual(high.setup.ptr, again.setup.ptr);

    // The next frame is a new picture, and so is another level standing
    // at that same frame; returning rebuilds rather than remembering.
    const moved = (try icon.show(.high, 8)).?;
    try testing.expectEqual(high.generation + 1, moved.generation);
    const ultra = (try icon.show(.ultra, 8)).?;
    try testing.expectEqual(moved.generation + 1, ultra.generation);
    try testing.expectEqual(ultra.generation + 1, (try icon.show(.high, 8)).?.generation);
}
