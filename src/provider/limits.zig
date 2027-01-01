//! Output caps: what each provider calls the field, and which providers
//! need one sent because their own default cuts a long script short.

const std = @import("std");

const auth = @import("auth.zig");

pub const Field = enum { max_tokens, max_completion_tokens, max_output_tokens };

pub const Row = struct {
    id: []const u8,
    /// Null when the endpoint refuses every form of the field.
    field: ?Field = .max_completion_tokens,
    /// Sent from the first request. Null leaves the provider's default,
    /// which is either roomy or undocumented; `raised` covers the latter.
    cap: ?u32 = null,
    note: []const u8,
};

/// Large enough for a long script, and within most models' limits. Some
/// providers count the cap against a rate limit, so it isn't larger.
const roomy = 32_768;
/// Asked for after a reply was cut off below it.
pub const raised = 65_536;
/// Below this a refused cap is dropped rather than halved again.
const smallest = 8192;

/// Every catalog provider has a row, so a new one can't skip the question.
/// Checked against the providers' own documentation where it says.
pub const table = [_]Row{
    .{ .id = "claude", .field = .max_tokens, .note = "required; follows the model" },
    .{ .id = "chatgpt", .field = null, .note = "refuses max_output_tokens" },
    .{ .id = "copilot", .note = "default undocumented" },
    .{ .id = "muse-code", .field = null, .note = "Muse Code sets its own" },
    .{ .id = "antigravity", .field = null, .note = "agy sets its own" },
    .{ .id = "mistral-vibe", .field = null, .note = "vibe-acp sets its own" },
    .{ .id = "openrouter", .note = "the upstream default applies; a cap narrows routing" },
    .{ .id = "opencode-go", .note = "the gateway leaves each model its own default" },
    .{ .id = "anthropic", .field = .max_tokens, .note = "required; follows the model" },
    .{ .id = "openai", .note = "no default stated; reasoning models refuse max_tokens" },
    .{ .id = "google", .field = .max_tokens, .note = "default varies by model" },
    .{ .id = "xai", .note = "defaults to 128000" },
    .{ .id = "deepseek", .field = .max_tokens, .note = "defaults to 64K thinking, 8K otherwise" },
    .{ .id = "mistral", .field = .max_tokens, .note = "default undocumented" },
    .{ .id = "groq", .cap = roomy, .note = "defaults to 1024" },
    .{ .id = "cerebras", .note = "defaults to about 16K; a cap is reserved from the rate limit" },
    .{ .id = "together", .field = .max_tokens, .note = "documented as unlimited" },
    .{ .id = "fireworks", .cap = roomy, .note = "defaults to 2048" },
    .{ .id = "fireworks-nexus", .cap = roomy, .note = "same Fireworks chat endpoint" },
    .{ .id = "nvidia", .field = .max_tokens, .cap = roomy, .note = "defaults from 512 to 16384 by model" },
    .{ .id = "huggingface", .field = .max_tokens, .note = "the upstream default applies" },
    .{ .id = "moonshot", .note = "defaults to 131072" },
    .{ .id = "zai", .field = .max_tokens, .note = "defaults to 65536" },
    .{ .id = "baseten", .cap = roomy, .note = "defaults to 4096" },
    .{ .id = "deepinfra", .field = .max_tokens, .note = "documented as both 65536 and 16384" },
    .{ .id = "inception", .cap = roomy, .note = "defaults to 16384 or 24576; models allow 50000 or more" },
    .{ .id = "minimax", .note = "defaults to 64K or 128K" },
    .{ .id = "nebius", .note = "defaults to 131072" },
    .{ .id = "novita", .field = .max_tokens, .cap = roomy, .note = "documented as required" },
    .{ .id = "ollama-cloud", .field = .max_tokens, .note = "default undocumented" },
    .{ .id = "ovhcloud", .note = "default undocumented" },
    .{ .id = "sambanova", .note = "bounded by context" },
    .{ .id = "scaleway", .note = "default varies by model" },
    .{ .id = "siliconflow", .field = .max_tokens, .cap = roomy, .note = "an older reference gives 512" },
    .{ .id = "venice", .note = "defaults to the model's maximum" },
    .{ .id = "vercel", .note = "default undocumented" },
    .{ .id = "muse", .note = "default varies by model" },
    .{ .id = "stepfun", .field = .max_tokens, .note = "documented as unlimited" },
    .{ .id = "stepfun-plan", .field = .max_tokens, .note = "documented as unlimited" },
    .{ .id = "ollama", .field = .max_tokens, .note = "no cap by default; 0.40.19 ignores max_completion_tokens" },
    .{ .id = "lmstudio", .field = .max_tokens, .note = "default undocumented" },
    .{ .id = "llamacpp", .note = "no cap by default" },
};

fn find(id: []const u8) ?*const Row {
    for (&table) |*row| if (std.mem.eql(u8, row.id, id)) return row;
    return null;
}

/// The name this endpoint takes a cap under, or null if it takes none.
pub fn field(id: []const u8, protocol: auth.Protocol) ?Field {
    if (find(id)) |row| return row.field;
    return switch (protocol) {
        .chat => .max_completion_tokens,
        .anthropic => .max_tokens,
        .responses => .max_output_tokens,
    };
}

/// The cap a new connection starts with.
pub fn initial(id: []const u8, protocol: auth.Protocol, model: []const u8) ?u32 {
    if (protocol == .anthropic) return claude(model) orelse 16_384;
    return if (find(id)) |row| row.cap else null;
}

/// The cap to try after a reply was cut off at `output` tokens, or null
/// when asking for more can't help. An unreported count is left alone,
/// since the "raise" could then be a cut.
pub fn afterCutoff(id: []const u8, protocol: auth.Protocol, model: []const u8, output: ?u64) ?u32 {
    if (field(id, protocol) == null) return null;
    if (protocol == .anthropic and claude(model) != null) return null;
    return if ((output orelse return null) < raised) raised else null;
}

/// The next cap to try after `cap` was refused. `floor` is what worked
/// before a raise, so stepping down never ends below it.
pub fn lower(cap: u32, floor: ?u32) ?u32 {
    const half = cap / 2;
    if (floor) |f| if (f < cap) return @max(half, f);
    return if (half >= smallest) half else null;
}

/// Whether a refusal is about the cap rather than something else.
pub fn blames(message: []const u8) bool {
    for ([_][]const u8{ "max_tokens", "max_completion_tokens", "max_output_tokens", "max_new_tokens", "maximum output tokens" }) |name|
        if (std.mem.find(u8, message, name) != null) return true;
    return false;
}

/// A Claude model's documented output limit; null for unrecognized names.
fn claude(model: []const u8) ?u32 {
    var parts = std.mem.splitScalar(u8, model, '-');
    if (!std.mem.eql(u8, parts.first(), "claude")) return null;
    const family = parts.next() orelse return null;
    // Older ids put the version first, as in claude-3-5-sonnet.
    if (family.len == 0 or !std.ascii.isAlphabetic(family[0])) return null;
    const major = std.fmt.parseInt(u32, parts.next() orelse return null, 10) catch return null;
    if (major >= 5) return 128_000;
    if (major != 4) return null;
    // A date in this position means the original 4.0.
    const minor = std.fmt.parseInt(u32, parts.next() orelse "0", 10) catch 0;
    if (minor >= 6 and minor < 100) return 128_000;
    return if (minor != 5 and std.mem.eql(u8, family, "opus")) 32_000 else 64_000;
}

test "every catalog provider has one limits row" {
    try std.testing.expectEqual(auth.catalog.len, table.len);
    for (&auth.catalog, &table) |*d, *row| {
        try std.testing.expectEqualStrings(d.id, row.id);
        if (d.protocol == .anthropic) try std.testing.expectEqual(Field.max_tokens, row.field.?);
        if (row.cap != null) try std.testing.expect(row.field != null);
    }
}

test "Anthropic output caps follow the model" {
    for ([_]struct { []const u8, u32 }{
        .{ "claude-opus-5-6", 128_000 },
        .{ "claude-haiku-5-5", 128_000 },
        .{ "claude-opus-5", 128_000 },
        .{ "claude-opus-4-6", 128_000 },
        .{ "claude-opus-4-5-20251101", 64_000 },
        .{ "claude-opus-4-1-20250805", 32_000 },
        .{ "claude-opus-4-20250514", 32_000 },
        .{ "claude-sonnet-4-6", 128_000 },
        .{ "claude-haiku-4-5", 64_000 },
        .{ "claude-sonnet-4-20250514", 64_000 },
        .{ "claude-3-5-sonnet-20241022", 16_384 },
        .{ "claude-mock", 16_384 },
        .{ "MiniMax-M3.1", 16_384 },
    }) |case| try std.testing.expectEqual(case[1], initial("custom", .anthropic, case[0]).?);
}

test "caps rise after a cutoff and step down when refused" {
    const expectEqual = std.testing.expectEqual;
    try expectEqual(@as(?u32, raised), afterCutoff("cerebras", .chat, "m", 16_000));
    try expectEqual(@as(?u32, null), afterCutoff("cerebras", .chat, "m", null));
    try expectEqual(@as(?u32, null), afterCutoff("xai", .chat, "m", 128_000));
    try expectEqual(@as(?u32, null), afterCutoff("chatgpt", .responses, "m", 100));
    try expectEqual(@as(?u32, null), afterCutoff("claude", .anthropic, "claude-opus-4-1", 32_000));
    // From the start, down to the provider's own default.
    try expectEqual(@as(?u32, 16_384), lower(32_768, null));
    try expectEqual(@as(?u32, 8192), lower(16_384, null));
    try expectEqual(@as(?u32, null), lower(8192, null));
    // After a raise, down to what worked before it.
    try expectEqual(@as(?u32, 32_768), lower(65_536, 20_000));
    try expectEqual(@as(?u32, 20_000), lower(32_768, 20_000));
}
