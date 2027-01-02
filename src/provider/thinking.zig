//! Thinking: how hard a model reasons before it answers. Providers name
//! the field and the levels differently — an effort string here, a
//! thinking toggle or a token budget there — and the same provider
//! rarely offers one set to every model it hosts. One table gives each
//! provider its wire form and its levels for a model nobody has rules
//! for; the model rules below it narrow that set where the provider
//! documents a family, and `metadata` reads the exact set from a
//! `/models` reply where one publishes it. A published set always wins
//! over both, because it's the only list that can't go stale.
//!
//! `auto` is sairen's name for sending nothing, not a value any provider
//! accepts. That isn't always a middle setting: Claude 4.6 and Mistral
//! Small don't think at all without a field, while GLM and Kimi default
//! to their top level. The notes in the table say so where it matters.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Level = enum {
    /// Send nothing and take the provider's own default.
    auto,
    off,
    /// A toggle with no depth to choose, as on Novita and NVIDIA.
    on,
    /// Mercury's name for barely thinking.
    instant,
    minimal,
    low,
    medium,
    high,
    xhigh,
    max,
    /// Muse Code's top tier, which its own client resolves.
    ultra,

    pub fn parse(text: []const u8) ?Level {
        if (eql(text, "none") or eql(text, "disabled") or eql(text, "no")) return .off;
        if (eql(text, "enabled") or eql(text, "true")) return .on;
        if (eql(text, "default") or eql(text, "adaptive")) return .auto;
        if (eql(text, "x-high") or eql(text, "extra-high") or eql(text, "extra_high")) return .xhigh;
        if (eql(text, "maximum")) return .max;
        if (eql(text, "med")) return .medium;
        return std.meta.stringToEnum(Level, text);
    }
};

pub const names = "auto, off, on, instant, minimal, low, medium, high, xhigh, max, or ultra";

const L = Level;
const none_offered: []const L = &.{};
const toggle: []const L = &.{ .off, .on };
const oss: []const L = &.{ .low, .medium, .high };
const low_high_max: []const L = &.{ .low, .high, .max };
const five: []const L = &.{ .low, .medium, .high, .xhigh, .max };
const union_levels: []const L = &.{ .off, .minimal, .low, .medium, .high, .xhigh, .max };

const Row = struct {
    id: []const u8,
    /// For a model no rule below knows. Gateways take their documented
    /// schema, since a level one hosted model refuses is the provider's
    /// error to report, exactly as with modes.
    levels: []const L = union_levels,
    note: []const u8 = "",
};

/// Every catalog provider has a row, including those with nothing to
/// offer, so a new provider can't skip the question. Checked against
/// the providers' own documentation, December 2026.
pub const table = [_]Row{
    .{ .id = "claude", .levels = &.{ .off, .low, .medium, .high, .xhigh, .max }, .note = "adaptive thinking plus effort; 4.6 doesn't think on auto, 5+ always does" },
    .{ .id = "chatgpt", .levels = five, .note = "the Codex catalog names each model's levels; ultra is a client mode, so cinnamon stops at max" },
    .{ .id = "copilot", .levels = &.{ .low, .medium, .high, .xhigh, .max }, .note = "the catalog names each model's levels" },
    .{ .id = "muse-code", .levels = &.{ .off, .minimal, .low, .medium, .high, .xhigh, .max, .ultra }, .note = "Muse Code's own --reasoning-effort" },
    .{ .id = "antigravity", .levels = &.{ .low, .medium, .high, .xhigh }, .note = "agy's own --effort; its model list names each model's levels" },
    .{ .id = "mistral-vibe", .levels = &.{ .off, .low, .medium, .high, .max }, .note = "vibe-acp's thinking config; its model list names each model's levels" },
    .{ .id = "openrouter", .note = "one reasoning object for every upstream; the catalog names each model's levels" },
    .{ .id = "opencode-go", .note = "the catalog names each model's levels; the gateway translates effort to the model's own control" },
    .{ .id = "anthropic", .levels = &.{ .off, .low, .medium, .high, .xhigh, .max }, .note = "adaptive thinking plus effort; older models take a token budget" },
    .{ .id = "openai", .note = "levels follow the model generation; non-reasoning models refuse the field" },
    .{ .id = "google", .levels = &.{ .low, .medium, .high }, .note = "Gemini 3 and 4 can't turn thinking off; 2.5 can" },
    .{ .id = "xai", .levels = &.{ .low, .medium, .high, .xhigh }, .note = "only Grok 4.3 can turn thinking off" },
    .{ .id = "deepseek", .levels = &.{ .off, .low, .high, .max }, .note = "auto thinks at high" },
    .{ .id = "mistral", .levels = &.{ .off, .high }, .note = "Small and Medium only switch it on or off, and auto is off; Large 4 has depths" },
    .{ .id = "groq", .note = "a level outside a model's set is a 400" },
    .{ .id = "cerebras", .note = "sets vary by model" },
    .{ .id = "together", .levels = &.{ .low, .medium, .high, .max }, .note = "effort on GLM-5.3 and Kimi K3, a toggle on the hybrids" },
    .{ .id = "fireworks", .levels = &.{ .off, .low, .medium, .high, .xhigh, .max }, .note = "GLM-5.3 Flash documents low and max, and auto is max" },
    .{ .id = "fireworks-nexus", .levels = oss, .note = "Nexus Auto uses effort when picking a model" },
    .{ .id = "nvidia", .levels = toggle, .note = "no unified field: a template toggle for most, effort for a few" },
    .{ .id = "huggingface", .note = "the router catalog names each model's levels" },
    .{ .id = "moonshot", .levels = low_high_max, .note = "K3 can't turn thinking off and auto is max; K2 takes a toggle" },
    .{ .id = "zai", .levels = low_high_max, .note = "GLM-5.3 can't turn thinking off and auto is max" },
    .{ .id = "baseten", .note = "levels collapse per model, and off doesn't stop the always-on ones" },
    .{ .id = "deepinfra", .note = "the guide, the schema and the model pages disagree; model pages win here" },
    .{ .id = "inception", .levels = &.{ .instant, .low, .medium, .high }, .note = "no off" },
    .{ .id = "minimax", .levels = five, .note = "M3.1 and later can't turn thinking off and auto is max" },
    .{ .id = "nebius", .note = "a gateway enum with no per-model mapping documented" },
    .{ .id = "novita", .levels = toggle, .note = "on or off only, and always-on models ignore it" },
    .{ .id = "ollama-cloud", .levels = &.{ .off, .low, .medium, .high }, .note = "unsupported names silently take the model default" },
    .{ .id = "ovhcloud", .levels = none_offered, .note = "no documented request field" },
    .{ .id = "sambanova", .note = "sets vary by model" },
    .{ .id = "scaleway", .note = "a documented table per model" },
    .{ .id = "siliconflow", .levels = &.{ .off, .low, .medium, .high, .xhigh, .max }, .note = "a token budget for most models, effort for a named few" },
    .{ .id = "venice", .note = "the catalog names each model's options" },
    .{ .id = "vercel", .note = "the gateway maps effort to native levels, budgets and toggles" },
    .{ .id = "muse", .levels = &.{ .minimal, .low, .medium, .high, .xhigh, .max }, .note = "every model always reasons" },
    .{ .id = "stepfun", .levels = five, .note = "no off on Step models" },
    .{ .id = "stepfun-plan", .levels = five, .note = "the same parameters as the open platform" },
    .{ .id = "ollama", .levels = &.{ .off, .low, .medium, .high }, .note = "boolean models take any depth as on" },
    .{ .id = "lmstudio", .levels = none_offered, .note = "its chat endpoint documents no field; the native API is another protocol" },
    .{ .id = "llamacpp", .levels = union_levels, .note = "whatever the model's chat template recognizes" },
};

pub fn row(id: []const u8) ?*const Row {
    for (&table) |*r| if (eql(r.id, id)) return r;
    return null;
}

/// Which protocol a connection speaks, in the terms this file needs.
/// Spelled as the two questions rather than an import, since `auth`
/// imports this file.
pub const Wire = struct { anthropic: bool = false, responses: bool = false };

/// The levels this provider and model take, `auto` excluded because
/// sending nothing always works. Empty means no documented control.
/// A set the provider published for this model isn't here: callers that
/// have one use it instead, through `Config.thinking_levels` or the
/// catalog line the model arrived on.
pub fn offered(id: []const u8, wire: Wire, model: []const u8) []const L {
    if (modelLevels(id, wire, model)) |levels| return levels;
    if (row(id)) |r| return r.levels;
    // A custom endpoint gets the plain names for its protocol: whoever
    // set it up knows what it accepts, as with modes.
    return if (wire.anthropic) &.{ .off, .low, .medium, .high, .xhigh, .max } else union_levels;
}

pub fn supports(levels: []const L, level: L) bool {
    if (level == .auto) return true;
    for (levels) |one| if (one == level) return true;
    return false;
}

/// The next level in the cycle, `auto` first. Cycling from a level the
/// model doesn't offer — a saved one, after a model change — lands on
/// `auto` rather than somewhere arbitrary.
pub fn cycle(levels: []const L, now: L, back: bool) L {
    if (levels.len == 0) return .auto;
    const count = levels.len + 1;
    var at: usize = 0;
    if (now != .auto) {
        at = for (levels, 1..) |one, i| {
            if (one == now) break i;
        } else return .auto;
    }
    const next = (at + if (back) count - 1 else 1) % count;
    return if (next == 0) .auto else levels[next - 1];
}

/// "auto, low, medium, high", or a plain statement that there aren't any.
pub fn list(arena: Allocator, levels: []const L) error{OutOfMemory}![]const u8 {
    if (levels.len == 0) return "auto only";
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "auto");
    for (levels) |level| try out.print(arena, ", {t}", .{level});
    return out.items;
}

// -- Model rules ----------------------------------------------------------
//
// Only families a provider documents. An unknown model keeps the
// provider's row, because keeping a list of models is a job sairen
// doesn't do anywhere else, and a refusal names the level.

fn modelLevels(id: []const u8, wire: Wire, model: []const u8) ?[]const L {
    if (wire.anthropic) return claudeLevels(model);
    if (eql(id, "muse-code") or eql(id, "mistral-vibe")) return null;
    if (eql(id, "antigravity")) {
        if (has(model, "orchestrator")) return none_offered;
        return if (has(model, "claude") or has(model, "carbon")) oss else null;
    }
    if (eql(id, "chatgpt") or eql(id, "openai") or eql(id, "copilot")) return gptLevels(id, model);
    if (eql(id, "google")) return geminiLevels(model);
    if (eql(id, "xai")) return grokLevels(model);
    if (eql(id, "mistral")) return mistralLevels(model);
    if (eql(id, "moonshot")) return kimiLevels(model);
    if (eql(id, "zai")) return glmLevels(model);
    if (eql(id, "minimax")) return minimaxLevels(model);
    if (eql(id, "stepfun") or eql(id, "stepfun-plan")) return stepLevels(model);
    if (eql(id, "muse")) return museLevels(model);
    if (eql(id, "siliconflow")) return if (siliconEffort(model)) &.{ .high, .max } else null;
    if (eql(id, "nvidia")) return nvidiaLevels(model);
    if (eql(id, "novita") or eql(id, "ovhcloud") or eql(id, "lmstudio") or eql(id, "inception") or eql(id, "deepseek")) return null;
    if (eql(id, "fireworks") or eql(id, "fireworks-nexus")) {
        // Fireworks documents glm-5p3-flash as maximum by default with
        // low suggested, and says nothing about the middle.
        if (has(model, "glm-5p3")) return &.{ .low, .max };
        return hostedLevels(model);
    }
    if (eql(id, "together")) {
        if (has(model, "glm-5.3") or has(model, "glm-5p3")) return &.{ .low, .medium, .high, .max };
        if (has(model, "kimi") or has(model, "k3")) return low_high_max;
        return toggle;
    }
    // Everyone else hosts other people's models, and the families keep
    // their shape across hosts even where a schema lists more.
    return hostedLevels(model);
}

/// Families as hosts actually serve them. Baseten lists gpt-oss at
/// none through max, for example, but none doesn't stop it and the
/// rest collapse, so three levels is the honest set.
fn hostedLevels(model: []const u8) ?[]const L {
    if (has(model, "gpt-oss")) return oss;
    if (has(model, "glm-5.3") or has(model, "glm-5p3") or has(model, "glm-5.4")) return low_high_max;
    if (has(model, "glm-5.2") or has(model, "glm-5p2")) return &.{ .off, .high, .max };
    if (has(model, "kimi-k3") or has(model, "k3.1") or has(model, "k3-")) return low_high_max;
    if (has(model, "minimax-m3.1") or has(model, "minimax-m4") or has(model, "m3.1-flash")) return five;
    if (has(model, "deepseek")) return &.{ .off, .low, .high, .max };
    if (has(model, "muse-spark") or has(model, "muse-wonder") or has(model, "muse-ember")) return museLevels(model);
    if (has(model, "qwen")) return &.{ .off, .low, .medium, .high };
    if (has(model, "gemma")) return toggle;
    if (has(model, "nemotron")) return &.{ .off, .medium, .high };
    return null;
}

const Claude = struct { family: []const u8, major: u32, minor: u32 };

fn claudeModel(model: []const u8) ?Claude {
    var parts = std.mem.splitScalar(u8, model, '-');
    if (!std.ascii.eqlIgnoreCase(parts.first(), "claude")) return null;
    const family = parts.next() orelse return null;
    if (family.len == 0 or !std.ascii.isAlphabetic(family[0])) return null;
    const major = std.fmt.parseInt(u32, parts.next() orelse return null, 10) catch return null;
    // A date in this position means the original x.0.
    const minor = std.fmt.parseInt(u32, parts.next() orelse "0", 10) catch 0;
    return .{ .family = family, .major = major, .minor = if (minor >= 100) 0 else minor };
}

fn claudeLevels(model: []const u8) ?[]const L {
    const c = claudeModel(model) orelse return null;
    const version = c.major * 10 + c.minor;
    // Fable and Mythos never take disabled, and neither do the 5.5s.
    const always = std.ascii.eqlIgnoreCase(c.family, "fable") or
        std.ascii.eqlIgnoreCase(c.family, "mythos") or
        (version >= 55 and !std.ascii.eqlIgnoreCase(c.family, "haiku"));
    if (version >= 47) return if (always) five else &.{ .off, .low, .medium, .high, .xhigh, .max };
    // 4.6 has max but no xhigh, which is exactly the sort of gap a
    // generic cycle would walk straight into.
    if (version == 46) return &.{ .off, .low, .medium, .high, .max };
    // 4.5 and earlier think against a token budget.
    return &.{ .off, .low, .medium, .high };
}

/// Whether a Claude model thinks adaptively rather than against a budget.
fn claudeAdaptive(model: []const u8) bool {
    const c = claudeModel(model) orelse return true;
    return c.major * 10 + c.minor >= 46;
}

fn gptLevels(id: []const u8, model: []const u8) ?[]const L {
    if (has(model, "gpt-oss")) return oss;
    if (findIgnoreCase(model, "claude-")) |at| return claudeLevels(model[at..]);
    const at = findIgnoreCase(model, "gpt-") orelse return if (has(model, "o3") or has(model, "o4")) oss else null;
    const rest = model[at + 4 ..];
    const major = leadingInt(rest) orelse return null;
    const minor: u32 = if (rest.len > 1 and rest[1] == '.') leadingInt(rest[2..]) orelse 0 else 0;
    const version = major * 10 + minor;
    const subscription = eql(id, "chatgpt");
    if (version >= 60) return if (subscription) five else &.{ .low, .medium, .high, .xhigh };
    // Copilot stops at xhigh and has no off; its catalog says exactly.
    if (eql(id, "copilot") and version >= 52) return &.{ .low, .medium, .high, .xhigh };
    if (version >= 56) return if (subscription) five else &.{ .off, .low, .medium, .high, .xhigh, .max };
    if (version >= 52) return &.{ .off, .low, .medium, .high, .xhigh };
    if (version >= 50) return &.{ .minimal, .low, .medium, .high };
    return null;
}

fn geminiLevels(model: []const u8) []const L {
    if (has(model, "2.5") or has(model, "2-5")) return &.{ .off, .low, .medium, .high };
    if (has(model, "helium")) return &.{ .minimal, .low, .medium, .high, .xhigh };
    if (has(model, "gemini-4") or has(model, "neon") or has(model, "hydrogen")) return &.{ .low, .medium, .high, .xhigh };
    if (has(model, "gemini-3")) return &.{ .minimal, .low, .medium, .high };
    // A -latest alias follows whatever it points at this month, so it
    // gets the levels every target takes.
    return &.{ .low, .medium, .high };
}

fn grokLevels(model: []const u8) ?[]const L {
    if (has(model, "4.3") or has(model, "4-3")) return &.{ .off, .low, .medium };
    if (has(model, "4.5") or has(model, "4-5")) return oss;
    if (has(model, "multi-agent")) return &.{.high};
    return null;
}

fn mistralLevels(model: []const u8) ?[]const L {
    if (has(model, "large")) return oss;
    if (has(model, "glm")) return low_high_max;
    if (has(model, "magistral")) return none_offered;
    if (has(model, "small") or has(model, "medium")) return &.{ .off, .high };
    return null;
}

fn kimiLevels(model: []const u8) []const L {
    // K2.7 Code thinks whatever you send it, so it offers no choice.
    if (has(model, "k2.7")) return none_offered;
    if (has(model, "k2")) return toggle;
    if (has(model, "k3.2")) return five;
    return low_high_max;
}

fn glmLevels(model: []const u8) []const L {
    if (has(model, "5.3") or has(model, "5.4") or has(model, "5p3")) return low_high_max;
    if (has(model, "5.2")) return &.{ .off, .high, .max };
    return toggle;
}

fn minimaxLevels(model: []const u8) []const L {
    if (has(model, "deepseek")) return &.{ .off, .low, .high, .max };
    // M3 toggles and ignores depth; M3.1 onward can't turn off.
    if (has(model, "-m3") and !has(model, "m3.1") and !has(model, "m3-1")) return toggle;
    return five;
}

fn stepLevels(model: []const u8) []const L {
    if (has(model, "deepseek")) return &.{ .off, .low, .high, .max };
    if (has(model, "preview") or has(model, "3.7")) return oss;
    if (has(model, "3.5")) return &.{ .low, .high };
    return five;
}

fn museLevels(model: []const u8) []const L {
    // Spark 1.1 and 1.2 top out at xhigh.
    if (has(model, "spark-1.2") or has(model, "spark-1.1")) return &.{ .minimal, .low, .medium, .high, .xhigh };
    return &.{ .minimal, .low, .medium, .high, .xhigh, .max };
}

/// The named SiliconFlow models that take reasoning_effort instead of a budget.
fn siliconEffort(model: []const u8) bool {
    return has(model, "deepseek-v4") or has(model, "glm-5.2");
}

fn nvidiaLevels(model: []const u8) []const L {
    if (has(model, "nemotron")) return &.{ .off, .medium, .high };
    if (has(model, "mistral") and has(model, "large")) return &.{ .off, .high };
    return toggle;
}

fn leadingInt(text: []const u8) ?u32 {
    var end: usize = 0;
    while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
    if (end == 0) return null;
    return std.fmt.parseInt(u32, text[0..end], 10) catch null;
}

fn findIgnoreCase(text: []const u8, needle: []const u8) ?usize {
    if (needle.len > text.len) return null;
    for (0..text.len - needle.len + 1) |i|
        if (std.ascii.eqlIgnoreCase(text[i..][0..needle.len], needle)) return i;
    return null;
}

fn has(text: []const u8, needle: []const u8) bool {
    return findIgnoreCase(text, needle) != null;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

// -- The wire -------------------------------------------------------------

/// The effort string a level travels as, where a provider takes one.
fn effort(level: L) []const u8 {
    return switch (level) {
        .off => "none",
        // A toggle model on a host that speaks effort: any depth turns
        // it on, and high is the one those models document.
        .on => "high",
        else => @tagName(level),
    };
}

/// Request fields to add after the conversation, comma first, or empty
/// for `auto`. After it, so changing the level leaves the cached
/// prefix alone wherever the provider caches by prefix at all —
/// Anthropic says top-level effort busts its cache either way, which is
/// a cost of switching rather than a reason to hide the switch.
pub fn fields(arena: Allocator, id: []const u8, wire: Wire, model: []const u8, levels: []const L, level: L) error{ OutOfMemory, Unsupported }![]const u8 {
    if (level == .auto) return "";
    if (!supports(levels, level)) return error.Unsupported;
    // These clients take a flag, not a request field; muse.zig and
    // antigravity.zig add it.
    if (eql(id, "muse-code") or eql(id, "antigravity") or eql(id, "mistral-vibe")) return "";
    if (wire.anthropic) {
        if (level == .off) return ",\"thinking\":{\"type\":\"disabled\"}";
        if (!claudeAdaptive(model)) {
            const budget: u32 = switch (level) {
                .low => 4096,
                .medium => 16_384,
                else => 32_768,
            };
            return std.fmt.allocPrint(arena, ",\"thinking\":{{\"type\":\"enabled\",\"budget_tokens\":{d}}}", .{budget});
        }
        // 4.6 through 4.8 don't think without the adaptive field, so an
        // effort on its own would scale a response that never reasons.
        return std.fmt.allocPrint(arena, ",\"thinking\":{{\"type\":\"adaptive\"}},\"output_config\":{{\"effort\":\"{s}\"}}", .{effort(level)});
    }
    if (wire.responses)
        return std.fmt.allocPrint(arena, ",\"reasoning\":{{\"effort\":\"{s}\"}}", .{effort(level)});
    if (eql(id, "openrouter")) {
        if (level == .on) return ",\"reasoning\":{\"enabled\":true}";
        return std.fmt.allocPrint(arena, ",\"reasoning\":{{\"effort\":\"{s}\"}}", .{effort(level)});
    }
    if (eql(id, "novita"))
        return if (level == .off) ",\"enable_thinking\":false" else ",\"enable_thinking\":true";
    if (eql(id, "nvidia") and !has(model, "nemotron") and !(has(model, "mistral") and has(model, "large")))
        return if (level == .off)
            ",\"chat_template_kwargs\":{\"enable_thinking\":false}"
        else
            ",\"chat_template_kwargs\":{\"enable_thinking\":true}";
    if (eql(id, "siliconflow") and !siliconEffort(model)) {
        if (level == .off) return ",\"enable_thinking\":false";
        const budget: u32 = switch (level) {
            .low => 4096,
            .medium => 8192,
            .high => 16_384,
            .xhigh => 24_576,
            else => 32_768,
        };
        return std.fmt.allocPrint(arena, ",\"enable_thinking\":true,\"thinking_budget\":{d}", .{budget});
    }
    if (eql(id, "moonshot") and has(model, "k2"))
        return if (level == .off)
            ",\"thinking\":{\"type\":\"disabled\"}"
        else
            ",\"thinking\":{\"type\":\"enabled\",\"keep\":\"all\"}";
    if (eql(id, "zai")) {
        const depths = has(model, "5.3") or has(model, "5.4") or has(model, "5p3") or has(model, "5.2");
        if (!depths) return if (level == .off)
            ",\"thinking\":{\"type\":\"disabled\"}"
        else
            ",\"thinking\":{\"type\":\"enabled\"}";
        if (level == .off) return ",\"reasoning_effort\":\"none\"";
        return std.fmt.allocPrint(arena, ",\"thinking\":{{\"type\":\"enabled\"}},\"reasoning_effort\":\"{s}\"", .{effort(level)});
    }
    if (eql(id, "together") and (level == .off or level == .on))
        return if (level == .off) ",\"reasoning\":{\"enabled\":false}" else ",\"reasoning\":{\"enabled\":true}";
    if (eql(id, "minimax") and (level == .off or level == .on))
        return if (level == .off)
            ",\"thinking\":{\"type\":\"disabled\"}"
        else
            ",\"thinking\":{\"type\":\"adaptive\"}";
    return std.fmt.allocPrint(arena, ",\"reasoning_effort\":\"{s}\"", .{effort(level)});
}

/// Whether a level chosen between turns costs the provider its prompt
/// cache on the next one. Anthropic keys the cache on the request as a
/// whole, so a different thinking field or effort misses it — and `auto`
/// misses it too, since it's the absence of a field rather than a value
/// every provider accepts. Everywhere else the level rides beside the
/// cached prefix: an effort in the body of a request whose input tokens
/// didn't move, or a setting inside the client that owns the
/// conversation, so a switch there is free to make and free to undo.
/// A gateway carrying Claude keeps Anthropic's own rule.
pub fn clearsCache(id: []const u8, wire: Wire, model: []const u8) bool {
    if (wire.anthropic) return true;
    return eql(id, "openrouter") and std.mem.startsWith(u8, model, "anthropic/claude-");
}

test "a level switch costs the cache only where the provider keys the request" {
    const testing = std.testing;
    try testing.expect(clearsCache("claude", .{ .anthropic = true }, "claude-sonnet-4-6"));
    try testing.expect(clearsCache("anthropic", .{ .anthropic = true }, "claude-haiku-4-5"));
    // OpenRouter's Claude models get the same ephemeral markers, so the
    // same rule applies behind the gateway.
    try testing.expect(clearsCache("openrouter", .{}, "anthropic/claude-sonnet-4-6"));
    // Beside an unchanged prefix everywhere else, the level is free.
    try testing.expect(!clearsCache("openrouter", .{}, "openai/gpt-oss-120b"));
    try testing.expect(!clearsCache("openai", .{}, "gpt-5.4-mini"));
    try testing.expect(!clearsCache("chatgpt", .{ .responses = true }, "gpt-5.6-sol"));
    try testing.expect(!clearsCache("muse-code", .{}, "muse-spark-1.3"));
    try testing.expect(!clearsCache("mistral-vibe", .{}, "mistral-large-4-0"));
}

/// What Muse Code's client is told, or null to leave it to its own
/// saved tier. Its spellings are sairen's except for off.
pub fn museEffort(level: L) ?[]const u8 {
    return switch (level) {
        .auto => null,
        .off => "none",
        .on, .instant => "high",
        else => @tagName(level),
    };
}

/// What a chat provider wants done with the reasoning it just sent,
/// on the assistant message that carried the tool calls. This isn't
/// housekeeping: DeepSeek refuses a tool request whose history is
/// missing it, Baseten's Beam does the same, and GLM, Kimi and MiniMax
/// lose the chain of thought at every tool call without it. Just as
/// many providers document no way to carry it at all, and sending an
/// invented field to those is how a working session breaks.
pub const Replay = enum {
    none,
    /// A string field beside the content, under the name it arrived in.
    text,
    /// Signed details, plus the plain text where the provider's own
    /// example sends both.
    details,
    /// Mistral wants its thinking chunk back inside the content list.
    chunks,
};

pub fn replay(id: []const u8) Replay {
    if (eql(id, "mistral")) return .chunks;
    // OpenCode belongs with the gateways rather than the hosts: a
    // translated model can sign its reasoning, and one that doesn't
    // still gets its plain text back, which DeepSeek there demands.
    for ([_][]const u8{ "openrouter", "opencode-go", "vercel", "novita", "venice" }) |name|
        if (eql(id, name)) return .details;
    for ([_][]const u8{
        "fireworks-nexus",
        "deepseek",
        "moonshot",
        "zai",
        "minimax",
        "stepfun",
        "stepfun-plan",
        "together",
        "fireworks",
        "cerebras",
        "baseten",
        "deepinfra",
        "nvidia",
        "siliconflow",
        "nebius",
        "ollama",
        "ollama-cloud",
        "llamacpp",
        "custom",
    }) |name| if (eql(id, name)) return .text;
    return .none;
}

/// `cin thinking [provider]`.
pub fn report(arena: Allocator, w: *std.Io.Writer, only: ?[]const u8, models: []const []const u8) !void {
    try w.print("{s:<14} {s:<44} {s}\n", .{ "provider", "levels for its default model", "notes" });
    for (&table, models) |*r, model| {
        if (only) |id| if (!eql(id, r.id)) continue;
        const wire: Wire = .{
            .anthropic = eql(r.id, "claude") or eql(r.id, "anthropic"),
            .responses = eql(r.id, "chatgpt"),
        };
        try w.print("{s:<14} {s:<44} {s}\n", .{ r.id, try list(arena, offered(r.id, wire, model)), r.note });
    }
    try w.writeAll("\nLevels follow the model, and a provider that publishes them per model\nwins over this table. Use one with --thinking, SAIREN_THINKING, /thinking,\nShift-Tab in the composer or /model, or cin settings set thinking.\n");
    try w.flush();
}

// -- What a catalog publishes ---------------------------------------------
//
// Anthropic, the Codex backend, Copilot, DeepSeek, Mistral, OpenRouter,
// OpenCode, Hugging Face, Vercel and Venice all name a model's levels in their
// model list, each in its own shape. That list is the only one that
// can't go stale when a model gains xhigh overnight, so it wins over
// the table wherever sairen has it: in /model, and in a session once
// the context-window lookup has fetched the same reply.

fn member(v: std.json.Value, name: []const u8) ?std.json.Value {
    return if (v == .object) v.object.get(name) else null;
}

fn flag(v: std.json.Value) bool {
    return switch (v) {
        .bool => |b| b,
        .object => if (v.object.get("supported")) |s| s == .bool and s.bool else false,
        else => false,
    };
}

/// The levels one `/models` entry publishes, or null when it says
/// nothing about thinking. An entry that says there's no control
/// returns an empty set, which isn't the same answer.
pub fn metadata(arena: Allocator, id: []const u8, item: std.json.Value) error{OutOfMemory}!?[]const L {
    var found: std.ArrayList(L) = .empty;
    const add = struct {
        fn one(list_: *std.ArrayList(L), alloc: Allocator, text: []const u8) !void {
            const level = L.parse(text) orelse return;
            if (level == .auto) return;
            for (list_.items) |one_| if (one_ == level) return;
            try list_.append(alloc, level);
        }
        fn many(list_: *std.ArrayList(L), alloc: Allocator, value: std.json.Value) !void {
            if (value != .array) return;
            for (value.array.items) |entry| switch (entry) {
                .string => |text| try one(list_, alloc, text),
                .object => if (member(entry, "effort")) |e| if (e == .string) try one(list_, alloc, e.string),
                else => {},
            };
        }
    };

    // OpenCode: capabilities.reasoning carries an effort list, a toggle,
    // or both. A toggle beside depths is what lets a model turn thinking
    // off, since its depths don't name none; a model that reasons with
    // neither takes no control at all.
    if (eql(id, "opencode-go")) if (member(item, "capabilities")) |caps| {
        if (member(caps, "reasoning")) |reasoning| if (reasoning == .object) {
            if (member(reasoning, "supported")) |s| if (s == .bool and !s.bool) return none_offered;
            if (member(reasoning, "effort")) |levels| try add.many(&found, arena, levels);
            const toggles = if (member(reasoning, "toggle")) |t| t == .bool and t.bool else false;
            if (toggles and found.items.len == 0) return toggle;
            if (toggles) try add.one(&found, arena, "none");
            return try sorted(arena, found.items);
        };
    };
    // Anthropic: capabilities.effort.<level>.supported, with off
    // living over in the thinking types.
    if (member(item, "capabilities")) |caps| {
        if (member(caps, "effort")) |efforts| if (efforts == .object) {
            var it = efforts.object.iterator();
            while (it.next()) |entry| if (flag(entry.value_ptr.*)) try add.one(&found, arena, entry.key_ptr.*);
            if (member(caps, "thinking")) |thinking| if (member(thinking, "types")) |types| {
                if (member(types, "disabled")) |disabled| if (flag(disabled)) try found.append(arena, .off);
            };
            return try sorted(arena, found.items);
        };
        // Copilot: capabilities.supports.reasoning_effort is the array.
        if (member(caps, "supports")) |supports_| if (member(supports_, "reasoning_effort")) |levels| {
            try add.many(&found, arena, levels);
            return try sorted(arena, found.items);
        };
    }
    // The Codex catalog. Ultra there is max plus automatic delegation
    // in OpenAI's own client, and persistent isn't a depth, so neither
    // goes on the wire from here.
    if (member(item, "supported_reasoning_levels")) |levels| {
        try add.many(&found, arena, levels);
        remove(&found, .ultra);
        return try sorted(arena, found.items);
    }
    // Mistral: null means it doesn't apply and [] means the model
    // reasons without taking a field. Both are no control.
    if (item == .object and item.object.contains("reasoning_efforts")) {
        try add.many(&found, arena, item.object.get("reasoning_efforts").?);
        return try sorted(arena, found.items);
    }
    // DeepSeek leaves none out of the list it publishes.
    if (member(item, "effort")) |efforts| if (member(efforts, "supported_levels")) |levels| {
        try add.many(&found, arena, levels);
        if (eql(id, "deepseek") and found.items.len > 0) try add.one(&found, arena, "none");
        return try sorted(arena, found.items);
    };
    // OpenRouter and Hugging Face. A null list means every level, and
    // a mandatory model refuses none whatever the list says.
    if (member(item, "reasoning")) |reasoning| if (reasoning == .object and reasoning.object.contains("supported_efforts")) {
        const levels = reasoning.object.get("supported_efforts").?;
        if (levels == .null) try found.appendSlice(arena, union_levels) else try add.many(&found, arena, levels);
        if (member(reasoning, "mandatory")) |m| if (m == .bool and m.bool) remove(&found, .off);
        return try sorted(arena, found.items);
    };
    // Vercel: options that are efforts, budgets or a plain toggle. The
    // gateway maps effort onto all three, so a budget model keeps the
    // table's set and a toggle model gets the toggle.
    if (member(item, "reasoning_options")) |options| if (options == .array) {
        var toggle_only = options.array.items.len > 0;
        for (options.array.items) |option| {
            if (member(option, "values")) |values| {
                toggle_only = false;
                try add.many(&found, arena, values);
            } else if (member(option, "effort")) |values| {
                toggle_only = false;
                try add.many(&found, arena, values);
            } else if (member(option, "budget_tokens") != null) toggle_only = false;
        }
        if (found.items.len > 0) return try sorted(arena, found.items);
        return if (toggle_only) toggle else null;
    };
    // Venice.
    if (member(item, "model_spec")) |spec| if (member(spec, "capabilities")) |caps| {
        if (member(caps, "reasoningEffortOptions")) |levels| {
            try add.many(&found, arena, levels);
            return try sorted(arena, found.items);
        }
        if (member(caps, "supportsReasoningEffort")) |s| if (s == .bool and !s.bool) return none_offered;
    };
    return null;
}

fn remove(found: *std.ArrayList(L), level: L) void {
    for (found.items, 0..) |one, i| if (one == level) {
        _ = found.orderedRemove(i);
        return;
    };
}

fn sorted(arena: Allocator, levels: []const L) error{OutOfMemory}![]const L {
    const copy = try arena.dupe(L, levels);
    std.mem.sort(L, copy, {}, struct {
        fn less(_: void, a: L, b: L) bool {
            return @backingInt(a) < @backingInt(b);
        }
    }.less);
    return copy;
}

/// A published set as one catalog field: "low,high,max", "-" for a
/// model that publishes no control, and "" handled by the caller for
/// a provider that publishes nothing.
pub fn encode(arena: Allocator, levels: []const L) error{OutOfMemory}![]const u8 {
    if (levels.len == 0) return "-";
    var out: std.ArrayList(u8) = .empty;
    for (levels, 0..) |level, i| {
        if (i > 0) try out.append(arena, ',');
        try out.appendSlice(arena, @tagName(level));
    }
    return out.items;
}

/// The same, into a caller's buffer, for drawing a panel every frame.
pub fn decodeInto(text: []const u8, buf: *[10]L) ?[]const L {
    if (text.len == 0) return null;
    if (eql(text, "-")) return none_offered;
    var count: usize = 0;
    var parts = std.mem.splitScalar(u8, text, ',');
    while (parts.next()) |part| if (L.parse(part)) |level| {
        if (level != .auto and count < buf.len) {
            buf[count] = level;
            count += 1;
        }
    };
    return if (count == 0) null else buf[0..count];
}

pub fn decode(arena: Allocator, text: []const u8) error{OutOfMemory}!?[]const L {
    if (text.len == 0) return null;
    if (eql(text, "-")) return none_offered;
    var found: std.ArrayList(L) = .empty;
    var parts = std.mem.splitScalar(u8, text, ',');
    while (parts.next()) |part| if (L.parse(part)) |level| {
        if (level != .auto) try found.append(arena, level);
    };
    return if (found.items.len == 0) null else found.items;
}

test "levels follow the provider and the model, gaps included" {
    const testing = std.testing;
    const cases = [_]struct { []const u8, Wire, []const u8, []const L }{
        // The gap that motivates the whole table: 4.6 has max, no xhigh.
        .{ "claude", .{ .anthropic = true }, "claude-sonnet-4-6", &.{ .off, .low, .medium, .high, .max } },
        .{ "claude", .{ .anthropic = true }, "claude-opus-4-8", &.{ .off, .low, .medium, .high, .xhigh, .max } },
        .{ "claude", .{ .anthropic = true }, "claude-opus-5-6", five },
        .{ "claude", .{ .anthropic = true }, "claude-haiku-5-5", &.{ .off, .low, .medium, .high, .xhigh, .max } },
        .{ "claude", .{ .anthropic = true }, "claude-haiku-4-5-20251001", &.{ .off, .low, .medium, .high } },
        .{ "chatgpt", .{ .responses = true }, "gpt-5.6-sol", five },
        .{ "openai", .{}, "gpt-5.4-mini", &.{ .off, .low, .medium, .high, .xhigh } },
        .{ "google", .{}, "gemini-flash-latest", oss },
        .{ "google", .{}, "gemini-2.5-pro", &.{ .off, .low, .medium, .high } },
        .{ "xai", .{}, "grok-4.7", &.{ .low, .medium, .high, .xhigh } },
        .{ "deepseek", .{}, "deepseek-flash", &.{ .off, .low, .high, .max } },
        .{ "mistral", .{}, "mistral-small-latest", &.{ .off, .high } },
        .{ "mistral", .{}, "mistral-large-4-0", oss },
        .{ "groq", .{}, "openai/gpt-oss-120b", oss },
        .{ "together", .{}, "zai-org/GLM-5.3-Flash", &.{ .low, .medium, .high, .max } },
        .{ "fireworks", .{}, "accounts/fireworks/models/glm-5p3-flash", &.{ .low, .max } },
        .{ "nvidia", .{}, "qwen/qwen4-35b-a3b", toggle },
        .{ "moonshot", .{}, "kimi-k3.1-pro", low_high_max },
        .{ "moonshot", .{}, "kimi-k2.7-code", none_offered },
        .{ "zai", .{}, "glm-5.3-flash", low_high_max },
        .{ "inception", .{}, "mercury-3", &.{ .instant, .low, .medium, .high } },
        .{ "minimax", .{}, "MiniMax-M3.1-Flash", five },
        .{ "novita", .{}, "qwen/qwen4-35b-a3b", toggle },
        .{ "ovhcloud", .{}, "gpt-oss-120b", none_offered },
        .{ "lmstudio", .{}, "anything", none_offered },
        .{ "muse", .{}, "muse-spark-1.3", &.{ .minimal, .low, .medium, .high, .xhigh, .max } },
        .{ "antigravity", .{}, "gemini-4-carbon", oss },
        .{ "antigravity", .{}, "gemini-4-neon", &.{ .low, .medium, .high, .xhigh } },
        .{ "muse", .{}, "muse-spark-1.2", &.{ .minimal, .low, .medium, .high, .xhigh } },
        .{ "stepfun", .{}, "step-5", five },
        // An unknown model keeps its provider's row, and a custom
        // endpoint gets the plain names for its protocol.
        .{ "groq", .{}, "something-new", union_levels },
        .{ "custom", .{}, "m", union_levels },
    };
    for (cases) |case| try testing.expectEqualSlices(L, case[3], offered(case[0], case[1], case[2]));

    // Cycling wraps through auto, and a level the model doesn't offer
    // lands there rather than somewhere arbitrary.
    const levels = offered("claude", .{ .anthropic = true }, "claude-sonnet-4-6");
    try testing.expectEqual(L.off, cycle(levels, .auto, false));
    try testing.expectEqual(L.low, cycle(levels, .off, false));
    try testing.expectEqual(L.max, cycle(levels, .high, false));
    try testing.expectEqual(L.auto, cycle(levels, .max, false));
    try testing.expectEqual(L.max, cycle(levels, .auto, true));
    try testing.expectEqual(L.auto, cycle(levels, .xhigh, false));
    try testing.expectEqual(L.auto, cycle(none_offered, .auto, false));
    try testing.expectEqual(L.off, L.parse("none").?);
    try testing.expect(L.parse("turbo") == null);
}

test "each provider gets its own form of a level" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Case = struct { []const u8, Wire, []const u8, L, []const u8 };
    for ([_]Case{
        .{ "claude", .{ .anthropic = true }, "claude-sonnet-4-6", .high, ",\"thinking\":{\"type\":\"adaptive\"},\"output_config\":{\"effort\":\"high\"}" },
        .{ "claude", .{ .anthropic = true }, "claude-sonnet-4-6", .off, ",\"thinking\":{\"type\":\"disabled\"}" },
        .{ "anthropic", .{ .anthropic = true }, "claude-haiku-4-5", .medium, ",\"thinking\":{\"type\":\"enabled\",\"budget_tokens\":16384}" },
        .{ "chatgpt", .{ .responses = true }, "gpt-5.6-sol", .xhigh, ",\"reasoning\":{\"effort\":\"xhigh\"}" },
        .{ "openrouter", .{}, "some/model", .max, ",\"reasoning\":{\"effort\":\"max\"}" },
        .{ "opencode-go", .{}, "glm-5.3-flash", .low, ",\"reasoning_effort\":\"low\"" },
        .{ "openai", .{}, "gpt-5.4-mini", .off, ",\"reasoning_effort\":\"none\"" },
        .{ "zai", .{}, "glm-5.3-flash", .low, ",\"thinking\":{\"type\":\"enabled\"},\"reasoning_effort\":\"low\"" },
        .{ "moonshot", .{}, "kimi-k2.6", .on, ",\"thinking\":{\"type\":\"enabled\",\"keep\":\"all\"}" },
        .{ "novita", .{}, "qwen/qwen4-35b-a3b", .off, ",\"enable_thinking\":false" },
        .{ "nvidia", .{}, "qwen/qwen4-35b-a3b", .off, ",\"chat_template_kwargs\":{\"enable_thinking\":false}" },
        .{ "siliconflow", .{}, "Qwen/Qwen3.6-35B-A3B", .high, ",\"enable_thinking\":true,\"thinking_budget\":16384" },
        .{ "siliconflow", .{}, "deepseek-ai/DeepSeek-V4-Flash", .max, ",\"reasoning_effort\":\"max\"" },
        .{ "together", .{}, "Qwen/Qwen3.5", .off, ",\"reasoning\":{\"enabled\":false}" },
        .{ "muse-code", .{}, "muse-spark-1.3", .ultra, "" },
        .{ "antigravity", .{}, "gemini-4-neon", .xhigh, "" },
        .{ "groq", .{}, "openai/gpt-oss-120b", .auto, "" },
    }) |case| {
        const levels = offered(case[0], case[1], case[2]);
        try testing.expectEqualStrings(case[4], try fields(arena, case[0], case[1], case[2], levels, case[3]));
    }
    // A level in the gap is refused before any request, not sent.
    try testing.expectError(error.Unsupported, fields(arena, "claude", .{ .anthropic = true }, "claude-sonnet-4-6", offered("claude", .{ .anthropic = true }, "claude-sonnet-4-6"), .xhigh));
    try testing.expectEqualStrings("none", museEffort(.off).?);
    try testing.expect(museEffort(.auto) == null);
}

test "a published set comes out of whichever shape a catalog uses" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { []const u8, []const u8, ?[]const L }{
        .{ "anthropic", "{\"id\":\"m\",\"capabilities\":{\"effort\":{\"low\":{\"supported\":true},\"high\":{\"supported\":true},\"xhigh\":{\"supported\":false},\"max\":{\"supported\":true}},\"thinking\":{\"types\":{\"adaptive\":{\"supported\":true},\"disabled\":{\"supported\":true}}}}}", &.{ .off, .low, .high, .max } },
        .{ "chatgpt", "{\"slug\":\"m\",\"supported_reasoning_levels\":[{\"effort\":\"low\"},{\"effort\":\"max\"},{\"effort\":\"ultra\"},{\"effort\":\"persistent\"}]}", &.{ .low, .max } },
        .{ "copilot", "{\"id\":\"m\",\"capabilities\":{\"supports\":{\"reasoning_effort\":[\"medium\",\"low\"]}}}", &.{ .low, .medium } },
        .{ "mistral", "{\"id\":\"m\",\"reasoning_efforts\":[\"none\",\"high\"]}", &.{ .off, .high } },
        .{ "mistral", "{\"id\":\"m\",\"reasoning_efforts\":null}", none_offered },
        .{ "mistral", "{\"id\":\"m\",\"reasoning_efforts\":[]}", none_offered },
        .{ "deepseek", "{\"id\":\"m\",\"effort\":{\"supported_levels\":[\"low\",\"high\",\"max\"],\"default_level\":\"high\"}}", &.{ .off, .low, .high, .max } },
        .{ "openrouter", "{\"id\":\"m\",\"reasoning\":{\"supported_efforts\":[\"max\",\"high\",\"none\"],\"mandatory\":true}}", &.{ .high, .max } },
        .{ "openrouter", "{\"id\":\"m\",\"reasoning\":{\"supported_efforts\":null,\"mandatory\":false}}", union_levels },
        .{ "vercel", "{\"id\":\"m\",\"reasoning_options\":[{\"effort\":true,\"values\":[\"low\",\"high\"]}]}", &.{ .low, .high } },
        .{ "vercel", "{\"id\":\"m\",\"reasoning_options\":[{\"toggle\":true}]}", toggle },
        .{ "venice", "{\"id\":\"m\",\"model_spec\":{\"capabilities\":{\"reasoningEffortOptions\":[\"low\",\"xhigh\"]}}}", &.{ .low, .xhigh } },
        .{ "opencode-go", "{\"id\":\"glm-5.3\",\"capabilities\":{\"reasoning\":{\"supported\":true,\"effort\":[\"low\",\"high\",\"max\"]}}}", low_high_max },
        .{ "opencode-go", "{\"id\":\"claude-haiku-5-5\",\"capabilities\":{\"reasoning\":{\"supported\":true,\"toggle\":true,\"effort\":[\"low\",\"medium\",\"high\",\"xhigh\",\"max\"]}}}", &.{ .off, .low, .medium, .high, .xhigh, .max } },
        .{ "opencode-go", "{\"id\":\"gpt-6-luna\",\"capabilities\":{\"reasoning\":{\"supported\":true,\"effort\":[\"none\",\"low\",\"medium\",\"high\",\"xhigh\",\"max\"]}}}", &.{ .off, .low, .medium, .high, .xhigh, .max } },
        .{ "opencode-go", "{\"id\":\"minimax-m3\",\"capabilities\":{\"reasoning\":{\"supported\":true,\"toggle\":true}}}", toggle },
        // Qwen adds a budget to the toggle, and MiMo Pro reasons
        // without taking a control, which aren't the same answer.
        .{ "opencode-go", "{\"id\":\"qwen3.7-plus\",\"capabilities\":{\"reasoning\":{\"supported\":true,\"toggle\":true,\"budget\":{\"max\":262144}}}}", toggle },
        .{ "opencode-go", "{\"id\":\"mimo-v2.6-pro\",\"capabilities\":{\"reasoning\":{\"supported\":true}}}", none_offered },
        .{ "opencode-go", "{\"id\":\"jev-1.16\",\"capabilities\":{\"reasoning\":{\"supported\":false}}}", none_offered },
        .{ "groq", "{\"id\":\"m\",\"context_window\":131072}", null },
    };
    for (cases) |case| {
        const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, case[1], .{});
        const found = try metadata(arena, case[0], value);
        if (case[2]) |wanted| try testing.expectEqualSlices(L, wanted, found.?) else try testing.expect(found == null);
    }
    try testing.expectEqualStrings("low,high,max", try encode(arena, low_high_max));
    try testing.expectEqualStrings("-", try encode(arena, none_offered));
    try testing.expectEqualSlices(L, low_high_max, (try decode(arena, "low,high,max")).?);
    try testing.expectEqualSlices(L, none_offered, (try decode(arena, "-")).?);
    try testing.expect((try decode(arena, "")) == null);
}
