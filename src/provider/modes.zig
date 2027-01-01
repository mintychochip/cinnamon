//! Inference modes: the cheaper or faster ways a provider will run the
//! same model. Providers name and request them differently, so one table
//! maps sairen's names to each provider's documented request.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// A preference can be saved before a provider has been selected. Only
/// the provider row determines what a named mode does on the wire.
pub const Mode = union(enum) {
    /// Leave the account or project default alone.
    none,
    /// Ask for ordinary capacity explicitly where a provider supports it.
    standard,
    /// Catalog-owned text, never a slice of a temporary command buffer.
    named: []const u8,

    pub fn name(self: Mode) []const u8 {
        return switch (self) {
            .none => "none",
            .standard => "standard",
            .named => |text| text,
        };
    }

    pub fn parse(text: []const u8) ?Mode {
        if (eql(text, "none") or eql(text, "off")) return .none;
        if (eql(text, "standard") or eql(text, "default") or eql(text, "on_demand")) return .standard;
        const wanted = if (eql(text, "performance")) "priority" else text;
        for (&table) |*r| if (find(r.modes, wanted)) |entry| return entry.choice();
        for ([_][]const Entry{ &custom_openai, &custom_anthropic }) |entries| {
            if (find(entries, wanted)) |entry| return entry.choice();
        }
        return null;
    }

    // Reload state uses the same string representation as settings and CLI.
    pub fn jsonStringify(self: Mode, out: *std.json.Stringify) !void {
        try out.write(self.name());
    }

    pub fn jsonParse(arena: Allocator, source: anytype, options: std.json.ParseOptions) !Mode {
        const text = try std.json.innerParse([]const u8, arena, source, options);
        return parse(text) orelse error.InvalidEnumTag;
    }
};

pub const names = "none, standard, or a mode offered by the provider";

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

pub const Entry = struct {
    name: []const u8,
    via: Via,

    pub fn choice(self: Entry) Mode {
        return if (eql(self.name, "standard")) .standard else .{ .named = self.name };
    }
};

const Row = struct {
    id: []const u8,
    modes: []const Entry = &.{},
    note: []const u8 = "",
    fast_is_priority: bool = false,
};

fn tier(name: []const u8) Entry {
    return mappedTier(name, name);
}

fn mappedTier(name: []const u8, value: []const u8) Entry {
    return .{ .name = name, .via = .{ .tier = value } };
}

fn suffix(name: []const u8, value: []const u8) Entry {
    return .{ .name = name, .via = .{ .suffix = value } };
}

const no_mode = "no documented mode";

/// Every catalog provider has a row, including those with nothing to
/// offer, so a new provider can't skip the question. Checked against the
/// providers' own documentation.
pub const table = [_]Row{
    .{ .id = "claude", .modes = &.{.{ .name = "fast", .via = .speed }}, .note = "select Claude models; the plan must allow it" },
    .{ .id = "chatgpt", .fast_is_priority = true, .modes = &.{ mappedTier("standard", "default"), tier("flex"), tier("priority"), mappedTier("fast", "priority"), tier("ultrafast") }, .note = "Astra defaults to standard; depends on model and plan" },
    .{ .id = "copilot", .note = no_mode },
    .{ .id = "muse-code", .note = no_mode },
    .{ .id = "antigravity", .note = no_mode },
    .{ .id = "mistral-vibe", .note = no_mode },
    .{ .id = "openrouter", .fast_is_priority = true, .modes = &.{ mappedTier("standard", "default"), tier("flex"), tier("priority"), mappedTier("fast", "priority"), tier("ultrafast") }, .note = "depends on the upstream endpoint" },
    .{ .id = "opencode-go", .note = "no request option; Go picks the capacity itself" },
    .{ .id = "anthropic", .modes = &.{ mappedTier("standard", "standard_only"), tier("auto"), .{ .name = "fast", .via = .speed } }, .note = "auto uses an existing Priority Tier commitment" },
    .{ .id = "openai", .fast_is_priority = true, .modes = &.{ mappedTier("standard", "default"), tier("auto"), tier("flex"), tier("priority"), tier("fast"), tier("ultrafast") }, .note = "select models; fast and priority are the same tier" },
    .{ .id = "google", .modes = &.{ tier("standard"), tier("flex"), tier("priority") }, .note = "select models" },
    .{ .id = "xai", .fast_is_priority = true, .modes = &.{ mappedTier("standard", "default"), tier("priority"), tier("fast") }, .note = "fast and priority are the same tier" },
    .{ .id = "deepseek", .note = "no request option; off-peak prices apply by themselves" },
    .{ .id = "mistral", .modes = &.{ mappedTier("standard", "standard_only"), tier("auto"), tier("priority"), tier("fast") }, .note = "priority needs an allocation" },
    .{ .id = "groq", .modes = &.{ mappedTier("standard", "on_demand"), tier("auto"), tier("flex"), mappedTier("priority", "performance") }, .note = "flex needs a paid plan, priority an enterprise one" },
    .{ .id = "cerebras", .modes = &.{ mappedTier("standard", "default"), tier("auto"), tier("flex"), tier("priority") }, .note = "dedicated endpoints with tiers enabled" },
    .{ .id = "together", .modes = &.{suffix("fast", "-fast")}, .note = "select models" },
    .{ .id = "fireworks", .modes = &.{
        .{ .name = "flex", .via = .{ .router = "-flex" } },
        tier("spot"),
        tier("priority"),
        .{ .name = "fast", .via = .{ .router = "-fast" } },
        .{ .name = "ultrafast", .via = .{ .router = "-ultrafast" } },
    }, .note = "select models; spot needs account tier 3" },
    .{ .id = "fireworks-nexus", .note = "use auto or a Nexus model alias" },
    .{ .id = "nvidia", .note = no_mode },
    .{ .id = "huggingface", .modes = &.{suffix("fast", ":fastest")}, .note = "routes to the highest-throughput provider" },
    .{ .id = "moonshot", .modes = &.{suffix("fast", "-highspeed")}, .note = "select models" },
    .{ .id = "zai", .note = no_mode },
    .{ .id = "baseten", .modes = &.{suffix("fast", "-Fast")}, .note = "select models" },
    .{ .id = "deepinfra", .modes = &.{ tier("flex"), tier("priority") }, .note = "other models run at standard" },
    .{ .id = "inception", .note = no_mode },
    .{ .id = "minimax", .modes = &.{ tier("priority"), suffix("fast", "-Highspeed") }, .note = "select models" },
    .{ .id = "nebius", .modes = &.{ mappedTier("standard", "default"), tier("auto"), tier("flex"), suffix("fast", "-fast") }, .note = "select models" },
    .{ .id = "novita", .modes = &.{suffix("fast", "-highspeed")}, .note = "select models" },
    .{ .id = "ollama-cloud", .note = no_mode },
    .{ .id = "ovhcloud", .note = no_mode },
    .{ .id = "sambanova", .note = "accepts service_tier but runs one tier" },
    .{ .id = "scaleway", .note = no_mode },
    .{ .id = "siliconflow", .note = no_mode },
    .{ .id = "venice", .note = "ignores service_tier" },
    .{ .id = "vercel", .modes = &.{
        .{ .name = "flex", .via = .{ .gateway = "flex" } },
        .{ .name = "priority", .via = .{ .gateway = "priority" } },
        .{ .name = "fast", .via = .{ .gateway = "fast" } },
        tier("ultrafast"),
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
    mappedTier("standard", "default"), tier("auto"), tier("flex"),      tier("spot"),
    tier("priority"),                  tier("fast"), tier("ultrafast"),
};
const custom_anthropic = [_]Entry{ mappedTier("standard", "standard_only"), tier("auto"), .{ .name = "fast", .via = .speed } };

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

fn find(entries: []const Entry, name: []const u8) ?Entry {
    for (entries) |entry| if (eql(entry.name, name)) return entry;
    return null;
}

/// Null when the provider doesn't offer the mode.
fn lookup(id: []const u8, anthropic: bool, mode: Mode) ?Via {
    const entry = find(offered(id, anthropic), mode.name()) orelse return null;
    return entry.via;
}

/// An omitted mode should not inherit a premium account tier on Astra.
/// Explicit `none` still delegates the decision to the provider.
pub fn defaultFor(id: []const u8, model: []const u8) Mode {
    if ((eql(id, "chatgpt") or eql(id, "openai")) and std.mem.endsWith(u8, model, "-astra")) return .standard;
    return .none;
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
            .expect = if (eql(mode.name(), "auto") or (mode == .standard and !eql(value, "default"))) null else value,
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

/// `srn modes [provider]`.
pub fn report(arena: Allocator, w: *std.Io.Writer, only: ?[]const u8) !void {
    try w.print("{s:<14} {s:<48} {s}\n", .{ "provider", "modes", "notes" });
    for (&table) |*r| {
        if (only) |id| if (!eql(id, r.id)) continue;
        try w.print("{s:<14} {s:<48} {s}\n", .{ r.id, try list(arena, r.id, false), r.note });
    }
    try w.writeAll("\nUse one with --mode, SAIREN_MODE, /mode, or srn settings set mode.\n");
    try w.flush();
}

/// A speed option, a model suffix and a priority tier are not interchangeable.
pub fn matches(id: []const u8, expect: []const u8, served: []const u8) bool {
    if (eql(expect, served)) return true;
    if (eql(expect, "default") and eql(served, "standard")) return true;
    const provider = row(id) orelse return false;
    return provider.fast_is_priority and isPriority(expect) and isPriority(served);
}

fn isPriority(text: []const u8) bool {
    return eql(text, "fast") or eql(text, "priority");
}

/// "flex, spot, priority", or "none".
pub fn list(arena: Allocator, id: []const u8, anthropic: bool) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (offered(id, anthropic)) |e| {
        if (out.items.len > 0) try out.appendSlice(arena, ", ");
        try out.appendSlice(arena, e.name);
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

    try testing.expectEqualStrings(",\"service_tier\":\"flex\"", (try plan(arena, "openai", false, "m", .{ .named = "flex" })).fields);
    try testing.expectEqualStrings(",\"service_tier\":\"performance\"", (try plan(arena, "groq", false, "m", .{ .named = "priority" })).fields);
    try testing.expectEqualStrings(",\"service_tier\":\"priority\"", (try plan(arena, "chatgpt", false, "m", .{ .named = "fast" })).fields);
    try testing.expectEqualStrings(",\"service_tier\":\"spot\"", (try plan(arena, "fireworks", false, "m", .{ .named = "spot" })).fields);
    try testing.expectEqualStrings(",\"providerOptions\":{\"gateway\":{\"serviceTier\":\"flex\"}}", (try plan(arena, "vercel", false, "m", .{ .named = "flex" })).fields);

    const fast = try plan(arena, "anthropic", true, "claude-opus-5-5", .{ .named = "fast" });
    try testing.expectEqualStrings(",\"speed\":\"fast\"", fast.fields);
    try testing.expect(fast.beta == null);
    try testing.expect((try plan(arena, "claude", true, "claude-opus-5", .{ .named = "fast" })).beta != null);

    // Model variants survive being applied twice, as a subagent does.
    for ([_][3][]const u8{
        .{ "fireworks", "accounts/fireworks/models/glm-5p3", "accounts/fireworks/routers/glm-5p3-fast" },
        .{ "moonshot", "kimi-k3.1-pro", "kimi-k3.1-pro-highspeed" },
        .{ "baseten", "zai-org/GLM-5.3", "zai-org/GLM-5.3-Fast" },
        .{ "huggingface", "openai/gpt-oss-120b", "openai/gpt-oss-120b:fastest" },
    }) |case| {
        const once = (try plan(arena, case[0], false, case[1], .{ .named = "fast" })).model;
        try testing.expectEqualStrings(case[2], once);
        try testing.expectEqualStrings(case[2], (try plan(arena, case[0], false, once, .{ .named = "fast" })).model);
    }
    try testing.expectError(error.NoVariant, plan(arena, "huggingface", false, "a/b:groq", .{ .named = "fast" }));
    try testing.expectError(error.NoVariant, plan(arena, "fireworks", false, "accounts/me/models/x", .{ .named = "flex" }));
    try testing.expectError(error.UnsupportedMode, plan(arena, "deepseek", false, "m", .{ .named = "flex" }));
    try testing.expectError(error.UnsupportedMode, plan(arena, "openai", false, "m", .{ .named = "spot" }));
    try testing.expectEqualStrings("", (try plan(arena, "ollama", false, "m", .standard)).fields);

    try testing.expect(matches("openai", "fast", "priority"));
    try testing.expect(!matches("anthropic", "fast", "priority"));
    try testing.expect(!matches("fireworks", "priority", "fast"));
    try testing.expect(!matches("custom", "fast", "priority"));
    try testing.expect(!matches("openai", "flex", "default") and !matches("openai", "ultrafast", "fast"));
    try testing.expect(Mode.parse("default").? == .standard);
    try testing.expect(Mode.parse("turbo") == null);
}

test "every offered name round trips without borrowing command text" {
    const t = std.testing;
    for (&table) |*provider| {
        for (provider.modes, 0..) |entry, i| {
            try t.expect(find(provider.modes[0..i], entry.name) == null);
            const input = try t.allocator.dupe(u8, entry.name);
            defer t.allocator.free(input);
            const mode = Mode.parse(input).?;
            @memset(input, 0);
            try t.expectEqualStrings(entry.name, mode.name());
            try t.expect(supports(provider.id, false, mode));
        }
    }
    try t.expectEqualStrings("priority", Mode.parse("performance").?.name());
    try t.expect(Mode.parse("on_demand").? == .standard);
    try t.expect(Mode.parse("off").? == .none);
    const text = try std.json.Stringify.valueAlloc(t.allocator, Mode.parse("fast").?, .{});
    defer t.allocator.free(text);
    try t.expectEqualStrings("\"fast\"", text);
}
