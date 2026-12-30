//! Inference modes: the cheaper or faster ways a provider will run the
//! same model. Providers name and request them differently, so one table
//! maps mcode's names to each provider's documented request.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Mode = enum {
    /// Send nothing about modes.
    none,
    /// Ordinary capacity, asked for by name where a provider has one. That
    /// differs from no mode, which leaves an account or project default alone.
    standard,
    /// The provider picks a tier, usually falling back when one is full.
    auto,
    /// Cheaper or higher-limit, slower, and refused when capacity is short.
    flex,
    /// Spare capacity only.
    spot,
    /// Ahead of standard traffic, at a premium.
    priority,
    /// Faster generation, at a premium.
    fast,
    ultrafast,

    pub fn parse(text: []const u8) ?Mode {
        if (eql(text, "off")) return .none;
        if (eql(text, "default") or eql(text, "on_demand")) return .standard;
        if (eql(text, "performance")) return .priority;
        return std.meta.stringToEnum(Mode, text);
    }
};

pub const names = "none, standard, auto, flex, spot, priority, fast, or ultrafast";

/// How a provider takes the request.
const Via = union(enum) {
    /// Top-level `service_tier`.
    tier: []const u8,
    /// Vercel's cross-provider option.
    gateway: []const u8,
    /// Anthropic's `speed: "fast"`.
    speed,
    /// A separate model ID with this ending.
    suffix: []const u8,
    /// Fireworks: models/NAME becomes routers/NAME plus this ending.
    router: []const u8,
};

pub const Entry = struct { mode: Mode, via: Via };

const Row = struct {
    id: []const u8,
    modes: []const Entry = &.{},
    note: []const u8 = "",
};

fn tier(mode: Mode, value: []const u8) Entry {
    return .{ .mode = mode, .via = .{ .tier = value } };
}

fn suffix(mode: Mode, value: []const u8) Entry {
    return .{ .mode = mode, .via = .{ .suffix = value } };
}

const no_mode = "no documented mode";

/// Every catalog provider has a row, including those with nothing to
/// offer, so a new provider can't skip the question. Checked against the
/// providers' own documentation.
pub const table = [_]Row{
    .{ .id = "claude", .modes = &.{.{ .mode = .fast, .via = .speed }}, .note = "select Claude models; the plan must allow it" },
    .{ .id = "chatgpt", .modes = &.{ tier(.flex, "flex"), tier(.priority, "priority"), tier(.fast, "priority"), tier(.ultrafast, "ultrafast") }, .note = "depends on model and plan" },
    .{ .id = "copilot", .note = no_mode },
    .{ .id = "muse-code", .note = no_mode },
    .{ .id = "openrouter", .modes = &.{ tier(.standard, "default"), tier(.flex, "flex"), tier(.priority, "priority"), tier(.fast, "priority"), tier(.ultrafast, "ultrafast") }, .note = "depends on the upstream endpoint" },
    .{ .id = "anthropic", .modes = &.{ tier(.standard, "standard_only"), tier(.auto, "auto"), .{ .mode = .fast, .via = .speed } }, .note = "auto uses an existing Priority Tier commitment" },
    .{ .id = "openai", .modes = &.{ tier(.standard, "default"), tier(.auto, "auto"), tier(.flex, "flex"), tier(.priority, "priority"), tier(.fast, "fast"), tier(.ultrafast, "ultrafast") }, .note = "select models; fast and priority are the same tier" },
    .{ .id = "google", .modes = &.{ tier(.standard, "standard"), tier(.flex, "flex"), tier(.priority, "priority") }, .note = "select models" },
    .{ .id = "xai", .modes = &.{ tier(.standard, "default"), tier(.priority, "priority"), tier(.fast, "fast") }, .note = "fast and priority are the same tier" },
    .{ .id = "deepseek", .note = "no request option; off-peak prices apply by themselves" },
    .{ .id = "mistral", .modes = &.{ tier(.standard, "standard_only"), tier(.auto, "auto"), tier(.priority, "priority"), tier(.fast, "fast") }, .note = "priority needs an allocation" },
    .{ .id = "groq", .modes = &.{ tier(.standard, "on_demand"), tier(.auto, "auto"), tier(.flex, "flex"), tier(.priority, "performance") }, .note = "flex needs a paid plan, priority an enterprise one" },
    .{ .id = "cerebras", .modes = &.{ tier(.standard, "default"), tier(.auto, "auto"), tier(.flex, "flex"), tier(.priority, "priority") }, .note = "dedicated endpoints with tiers enabled" },
    .{ .id = "together", .modes = &.{suffix(.fast, "-fast")}, .note = "select models" },
    .{ .id = "fireworks", .modes = &.{
        .{ .mode = .flex, .via = .{ .router = "-flex" } },
        tier(.spot, "spot"),
        tier(.priority, "priority"),
        .{ .mode = .fast, .via = .{ .router = "-fast" } },
        .{ .mode = .ultrafast, .via = .{ .router = "-ultrafast" } },
    }, .note = "select models; spot needs account tier 3" },
    .{ .id = "nvidia", .note = no_mode },
    .{ .id = "huggingface", .modes = &.{suffix(.fast, ":fastest")}, .note = "routes to the highest-throughput provider" },
    .{ .id = "moonshot", .modes = &.{suffix(.fast, "-highspeed")}, .note = "select models" },
    .{ .id = "zai", .note = no_mode },
    .{ .id = "baseten", .modes = &.{suffix(.fast, "-Fast")}, .note = "select models" },
    .{ .id = "deepinfra", .modes = &.{ tier(.flex, "flex"), tier(.priority, "priority") }, .note = "other models run at standard" },
    .{ .id = "inception", .note = no_mode },
    .{ .id = "minimax", .modes = &.{ tier(.priority, "priority"), suffix(.fast, "-Highspeed") }, .note = "select models" },
    .{ .id = "nebius", .modes = &.{ tier(.standard, "default"), tier(.auto, "auto"), tier(.flex, "flex"), suffix(.fast, "-fast") }, .note = "select models" },
    .{ .id = "novita", .modes = &.{suffix(.fast, "-highspeed")}, .note = "select models" },
    .{ .id = "ollama-cloud", .note = no_mode },
    .{ .id = "ovhcloud", .note = no_mode },
    .{ .id = "sambanova", .note = "accepts service_tier but runs one tier" },
    .{ .id = "scaleway", .note = no_mode },
    .{ .id = "siliconflow", .note = no_mode },
    .{ .id = "venice", .note = "ignores service_tier" },
    .{ .id = "vercel", .modes = &.{
        .{ .mode = .flex, .via = .{ .gateway = "flex" } },
        .{ .mode = .priority, .via = .{ .gateway = "priority" } },
        .{ .mode = .fast, .via = .{ .gateway = "fast" } },
        tier(.ultrafast, "ultrafast"),
    }, .note = "depends on the upstream provider" },
    .{ .id = "muse", .note = "lists service tiers without saying what they do" },
    .{ .id = "stepfun", .note = no_mode },
    .{ .id = "stepfun-plan", .note = no_mode },
    .{ .id = "ollama", .note = "runs on your hardware" },
    .{ .id = "lmstudio", .note = "runs on your hardware" },
    .{ .id = "llamacpp", .note = "runs on your hardware" },
};

/// A custom endpoint gets the plain names: whoever set it up knows what
/// it accepts, and an unsupported one is the endpoint's error to report.
const custom_openai = [_]Entry{
    tier(.standard, "default"),  tier(.auto, "auto"), tier(.flex, "flex"),           tier(.spot, "spot"),
    tier(.priority, "priority"), tier(.fast, "fast"), tier(.ultrafast, "ultrafast"),
};
const custom_anthropic = [_]Entry{ tier(.standard, "standard_only"), tier(.auto, "auto"), .{ .mode = .fast, .via = .speed } };

pub fn row(id: []const u8) ?*const Row {
    for (&table) |*r| if (eql(r.id, id)) return r;
    return null;
}

pub fn offered(id: []const u8, anthropic: bool) []const Entry {
    if (row(id)) |r| return r.modes;
    return if (anthropic) &custom_anthropic else &custom_openai;
}

pub const Plan = struct {
    model: []const u8,
    /// Request fields to add after the conversation, comma first.
    fields: []const u8 = "",
    beta: ?[]const u8 = null,
    /// What the reply should name as its tier, when it names one.
    expect: ?[]const u8 = null,
};

/// Null when the provider doesn't offer the mode.
fn lookup(id: []const u8, anthropic: bool, mode: Mode) ?Via {
    for (offered(id, anthropic)) |e| if (e.mode == mode) return e.via;
    return null;
}

/// Standard always works: without a name for it, it's the absence of one.
pub fn supports(id: []const u8, anthropic: bool, mode: Mode) bool {
    return mode == .none or mode == .standard or lookup(id, anthropic, mode) != null;
}

pub fn plan(arena: Allocator, id: []const u8, anthropic: bool, model: []const u8, mode: Mode) error{ OutOfMemory, UnsupportedMode, NoVariant }!Plan {
    if (mode == .none) return .{ .model = model };
    const via = lookup(id, anthropic, mode) orelse
        return if (mode == .standard) .{ .model = model } else error.UnsupportedMode;
    switch (via) {
        .tier => |value| return .{
            .model = model,
            .fields = try std.fmt.allocPrint(arena, ",\"service_tier\":\"{s}\"", .{value}),
            .expect = if (mode == .auto or mode == .standard) null else value,
        },
        .gateway => |value| return .{
            .model = model,
            .fields = try std.fmt.allocPrint(arena, ",\"providerOptions\":{{\"gateway\":{{\"serviceTier\":\"{s}\"}}}}", .{value}),
            .expect = value,
        },
        .speed => return .{
            .model = model,
            .fields = ",\"speed\":\"fast\"",
            // Only the Opus 5 preview still needs the beta header.
            .beta = if (eql(model, "claude-opus-5") or std.mem.startsWith(u8, model, "claude-opus-5-20")) "fast-mode-2026-02-01" else null,
            .expect = "fast",
        },
        // Subagents receive the resolved model with the same mode, so a
        // model that already carries the ending stays as it is.
        .suffix => |end| {
            if (std.ascii.endsWithIgnoreCase(model, end)) return .{ .model = model };
            // A model pinned to a Hugging Face provider has no second slot.
            if (end[0] == ':' and std.mem.findScalar(u8, model, ':') != null) return error.NoVariant;
            return .{ .model = try std.mem.concat(arena, u8, &.{ model, end }) };
        },
        .router => |end| {
            const routers = "accounts/fireworks/routers/";
            const models = "accounts/fireworks/models/";
            if (std.mem.startsWith(u8, model, routers) and std.mem.endsWith(u8, model, end)) return .{ .model = model };
            if (!std.mem.startsWith(u8, model, models)) return error.NoVariant;
            return .{ .model = try std.mem.concat(arena, u8, &.{ routers, model[models.len..], end }) };
        },
    }
}

/// Whether a launch with this choice would resolve.
pub fn fits(arena: Allocator, id: []const u8, anthropic: bool, model: []const u8, mode: Mode) error{OutOfMemory}!bool {
    _ = plan(arena, id, anthropic, model, mode) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => return false,
    };
    return true;
}

/// `mcode modes [provider]`.
pub fn report(arena: Allocator, w: *std.Io.Writer, only: ?[]const u8) !void {
    try w.print("{s:<14} {s:<48} {s}\n", .{ "provider", "modes", "notes" });
    for (&table) |*r| {
        if (only) |id| if (!eql(id, r.id)) continue;
        try w.print("{s:<14} {s:<48} {s}\n", .{ r.id, try list(arena, r.id, false), r.note });
    }
    try w.writeAll("\nUse one with --mode, MCODE_MODE, /mode, or mcode settings set mode.\n");
    try w.flush();
}

/// Whether a reported tier is the one asked for. `fast` and `priority`
/// are two spellings of one tier wherever both exist.
pub fn matches(expect: []const u8, served: []const u8) bool {
    if (eql(expect, served)) return true;
    return isPriority(expect) and isPriority(served);
}

fn isPriority(text: []const u8) bool {
    return eql(text, "fast") or eql(text, "priority");
}

/// "flex, spot, priority", or "none".
pub fn list(arena: Allocator, id: []const u8, anthropic: bool) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (offered(id, anthropic)) |e| {
        if (out.items.len > 0) try out.appendSlice(arena, ", ");
        try out.appendSlice(arena, @tagName(e.mode));
    }
    return if (out.items.len == 0) "none" else out.items;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

test "modes become each provider's own request" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqualStrings(",\"service_tier\":\"flex\"", (try plan(arena, "openai", false, "m", .flex)).fields);
    try testing.expectEqualStrings(",\"service_tier\":\"performance\"", (try plan(arena, "groq", false, "m", .priority)).fields);
    try testing.expectEqualStrings(",\"service_tier\":\"priority\"", (try plan(arena, "chatgpt", false, "m", .fast)).fields);
    try testing.expectEqualStrings(",\"service_tier\":\"spot\"", (try plan(arena, "fireworks", false, "m", .spot)).fields);
    try testing.expectEqualStrings(",\"providerOptions\":{\"gateway\":{\"serviceTier\":\"flex\"}}", (try plan(arena, "vercel", false, "m", .flex)).fields);

    const fast = try plan(arena, "anthropic", true, "claude-opus-5-5", .fast);
    try testing.expectEqualStrings(",\"speed\":\"fast\"", fast.fields);
    try testing.expect(fast.beta == null);
    try testing.expect((try plan(arena, "claude", true, "claude-opus-5", .fast)).beta != null);

    // Model variants survive being applied twice, as a subagent does.
    for ([_][3][]const u8{
        .{ "fireworks", "accounts/fireworks/models/glm-5p3", "accounts/fireworks/routers/glm-5p3-fast" },
        .{ "moonshot", "kimi-k3.1-pro", "kimi-k3.1-pro-highspeed" },
        .{ "baseten", "zai-org/GLM-5.3", "zai-org/GLM-5.3-Fast" },
        .{ "huggingface", "openai/gpt-oss-120b", "openai/gpt-oss-120b:fastest" },
    }) |case| {
        const once = (try plan(arena, case[0], false, case[1], .fast)).model;
        try testing.expectEqualStrings(case[2], once);
        try testing.expectEqualStrings(case[2], (try plan(arena, case[0], false, once, .fast)).model);
    }
    try testing.expectError(error.NoVariant, plan(arena, "huggingface", false, "a/b:groq", .fast));
    try testing.expectError(error.NoVariant, plan(arena, "fireworks", false, "accounts/me/models/x", .flex));
    try testing.expectError(error.UnsupportedMode, plan(arena, "deepseek", false, "m", .flex));
    try testing.expectError(error.UnsupportedMode, plan(arena, "openai", false, "m", .spot));
    try testing.expectEqualStrings("", (try plan(arena, "ollama", false, "m", .standard)).fields);

    try testing.expect(matches("fast", "priority") and !matches("flex", "default") and !matches("ultrafast", "fast"));
    try testing.expectEqual(Mode.standard, Mode.parse("default").?);
    try testing.expect(Mode.parse("turbo") == null);
}
