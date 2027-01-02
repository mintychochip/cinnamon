//! Provider catalog, credential store and sign-in flows.
//!
//! Subscription sign-ins use the same public OAuth clients as other open
//! harnesses (pi, jcode, omp): PKCE with a loopback callback for Claude,
//! ChatGPT and OpenRouter, and GitHub's device flow for Copilot.

const std = @import("std");
const platform = @import("platform");
const posix = platform.posix;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const http = std.http;

const linux = @import("platform").linux;

const config_file = @import("../config/config.zig");
const json = @import("../core/json.zig");
const modes = @import("modes.zig");
const thinking = @import("thinking.zig");

const max_store_bytes = 1024 * 1024;
const login_wait_s = 5 * std.time.s_per_min;
const login_poll_ms = 1000;

pub const Protocol = enum { chat, anthropic, responses };
pub const Kind = enum { claude, chatgpt, copilot, muse_code, antigravity, mistral_vibe, openrouter, api_key, local };

pub const Definition = struct {
    id: []const u8,
    name: []const u8,
    kind: Kind,
    protocol: Protocol = .chat,
    base_url: []const u8 = "",
    env_key: ?[]const u8 = null,
    default_model: ?[]const u8 = null,
    /// Official console/keys page where a user creates an API key.
    setup_url: ?[]const u8 = null,
    /// Short provider-specific caveat shown during API-key setup.
    setup_note: ?[]const u8 = null,
    /// A header that must name the conversation on every inference
    /// request, where the provider routes and caches by it.
    session_header: ?[]const u8 = null,
};

pub const catalog = [_]Definition{
    .{ .id = "claude", .name = "Claude Pro/Max", .kind = .claude, .protocol = .anthropic, .base_url = "https://api.anthropic.com/v1", .default_model = "claude-sonnet-4-6" },
    .{ .id = "chatgpt", .name = "ChatGPT Plus/Pro (Codex)", .kind = .chatgpt, .protocol = .responses, .base_url = "https://chatgpt.com/backend-api", .default_model = "gpt-6.2-sol" },
    .{ .id = "copilot", .name = "GitHub Copilot", .kind = .copilot, .default_model = "gpt-5.6-sol" },
    // Runs the installed `muse` command, which holds the sign-in.
    .{ .id = "muse-code", .name = "Muse Code (Meta plan)", .kind = .muse_code, .default_model = "muse-spark-1.3" },
    // Runs the installed `agy` command, which holds the sign-in.
    .{ .id = "antigravity", .name = "Antigravity (Google plan)", .kind = .antigravity, .default_model = "gemini-4-carbon" },
    // Runs the installed `vibe-acp` command over ACP, which holds the sign-in.
    .{ .id = "mistral-vibe", .name = "Mistral Vibe (Mistral plan)", .kind = .mistral_vibe, .default_model = "mistral-large-4-0" },
    // Interactive login uses OAuth; setup_url serves API-key capture and docs.
    .{ .id = "openrouter", .name = "OpenRouter", .kind = .openrouter, .base_url = "https://openrouter.ai/api/v1", .env_key = "OPENROUTER_API_KEY", .default_model = "openai/gpt-oss-120b", .setup_url = "https://openrouter.ai/settings/keys" },
    // A subscription reached with a Console API key rather than a
    // sign-in of its own. Its gateway serves every Go text model over
    // chat completions and translates the rest, but it refuses a
    // request that doesn't name its conversation.
    .{ .id = "opencode-go", .name = "OpenCode Go", .kind = .api_key, .base_url = "https://opencode.ai/inference/go/openai/v1", .env_key = "OPENCODE_API_KEY", .default_model = "glm-5.3-flash", .setup_url = "https://opencode.ai/console", .setup_note = "Select a Console workspace subscribed to OpenCode Go under Account → Personal API keys.", .session_header = "x-opencode-session" },
    .{ .id = "anthropic", .name = "Anthropic API", .kind = .api_key, .protocol = .anthropic, .base_url = "https://api.anthropic.com/v1", .env_key = "ANTHROPIC_API_KEY", .default_model = "claude-sonnet-4-6", .setup_url = "https://console.anthropic.com/settings/keys" },
    .{ .id = "openai", .name = "OpenAI API", .kind = .api_key, .base_url = "https://api.openai.com/v1", .env_key = "OPENAI_API_KEY", .default_model = "gpt-5.4-mini", .setup_url = "https://platform.openai.com/api-keys" },
    .{ .id = "google", .name = "Google Gemini", .kind = .api_key, .base_url = "https://generativelanguage.googleapis.com/v1beta/openai", .env_key = "GEMINI_API_KEY", .default_model = "gemini-flash-latest", .setup_url = "https://aistudio.google.com/apikey", .setup_note = "Select or confirm the Google Cloud project before creating the key." },
    .{ .id = "xai", .name = "xAI", .kind = .api_key, .base_url = "https://api.x.ai/v1", .env_key = "XAI_API_KEY", .default_model = "grok-4.7", .setup_url = "https://console.x.ai" },
    .{ .id = "deepseek", .name = "DeepSeek", .kind = .api_key, .base_url = "https://api.deepseek.com", .env_key = "DEEPSEEK_API_KEY", .default_model = "deepseek-flash", .setup_url = "https://platform.deepseek.com/api_keys" },
    .{ .id = "mistral", .name = "Mistral", .kind = .api_key, .base_url = "https://api.mistral.ai/v1", .env_key = "MISTRAL_API_KEY", .default_model = "mistral-small-latest", .setup_url = "https://console.mistral.ai/api-keys" },
    .{ .id = "groq", .name = "Groq", .kind = .api_key, .base_url = "https://api.groq.com/openai/v1", .env_key = "GROQ_API_KEY", .default_model = "openai/gpt-oss-120b", .setup_url = "https://console.groq.com/keys" },
    .{ .id = "cerebras", .name = "Cerebras", .kind = .api_key, .base_url = "https://api.cerebras.ai/v1", .env_key = "CEREBRAS_API_KEY", .default_model = "gpt-oss-120b", .setup_url = "https://cloud.cerebras.ai" },
    .{ .id = "together", .name = "Together", .kind = .api_key, .base_url = "https://api.together.ai/v1", .env_key = "TOGETHER_API_KEY", .default_model = "zai-org/GLM-5.3-Flash", .setup_url = "https://api.together.ai/settings/api-keys" },
    .{ .id = "fireworks", .name = "Fireworks", .kind = .api_key, .base_url = "https://api.fireworks.ai/inference/v1", .env_key = "FIREWORKS_API_KEY", .default_model = "accounts/fireworks/models/glm-5p3-flash", .setup_url = "https://fireworks.ai/account/api-keys" },
    .{ .id = "fireworks-nexus", .name = "Fireworks Nexus", .kind = .api_key, .base_url = "https://api.fireworks.ai/inference/v1", .env_key = "FIREWORKS_NEXUS_API_KEY", .default_model = "auto", .setup_url = "https://nexus.fireworks.ai/settings", .setup_note = "Use a Nexus API key from Settings, not a Fireworks platform key." },
    .{ .id = "nvidia", .name = "NVIDIA", .kind = .api_key, .base_url = "https://integrate.api.nvidia.com/v1", .env_key = "NVIDIA_API_KEY", .default_model = "qwen/qwen4-35b-a3b", .setup_url = "https://build.nvidia.com/settings/api-keys" },
    .{ .id = "huggingface", .name = "Hugging Face", .kind = .api_key, .base_url = "https://router.huggingface.co/v1", .env_key = "HF_TOKEN", .default_model = "openai/gpt-oss-120b", .setup_url = "https://huggingface.co/settings/tokens" },
    .{ .id = "moonshot", .name = "Moonshot AI", .kind = .api_key, .base_url = "https://api.moonshot.ai/v1", .env_key = "MOONSHOT_API_KEY", .default_model = "kimi-k3.1-pro", .setup_url = "https://platform.moonshot.ai/console/api-keys" },
    .{ .id = "zai", .name = "Z.AI", .kind = .api_key, .base_url = "https://api.z.ai/api/coding/paas/v4", .env_key = "ZAI_API_KEY", .default_model = "glm-5.3-flash", .setup_url = "https://z.ai/manage-apikey" },
    .{ .id = "baseten", .name = "Baseten", .kind = .api_key, .base_url = "https://inference.baseten.co/v1", .env_key = "BASETEN_API_KEY", .default_model = "openai/gpt-oss-120b", .setup_url = "https://app.baseten.co/settings/api_keys" },
    .{ .id = "deepinfra", .name = "DeepInfra", .kind = .api_key, .base_url = "https://api.deepinfra.com/v1/openai", .env_key = "DEEPINFRA_API_KEY", .default_model = "openai/gpt-oss-120b", .setup_url = "https://deepinfra.com/dash/api_keys" },
    .{ .id = "inception", .name = "Inception", .kind = .api_key, .base_url = "https://api.inceptionlabs.ai/v1", .env_key = "INCEPTION_API_KEY", .default_model = "mercury-3", .setup_url = "https://platform.inceptionlabs.ai" },
    .{ .id = "minimax", .name = "MiniMax", .kind = .api_key, .base_url = "https://api.minimax.io/v1", .env_key = "MINIMAX_API_KEY", .default_model = "MiniMax-M3.1-Flash", .setup_url = "https://platform.minimax.io/user-center/basic-information/interface-key" },
    .{ .id = "nebius", .name = "Nebius Token Factory", .kind = .api_key, .base_url = "https://api.tokenfactory.nebius.com/v1", .env_key = "NEBIUS_API_KEY", .default_model = "openai/gpt-oss-120b", .setup_url = "https://tokenfactory.nebius.com" },
    .{ .id = "novita", .name = "Novita AI", .kind = .api_key, .base_url = "https://api.novita.ai/openai/v1", .env_key = "NOVITA_API_KEY", .default_model = "qwen/qwen4-35b-a3b", .setup_url = "https://novita.ai/settings/key-management" },
    .{ .id = "ollama-cloud", .name = "Ollama Cloud", .kind = .api_key, .base_url = "https://ollama.com/v1", .env_key = "OLLAMA_API_KEY", .default_model = "gpt-oss:120b", .setup_url = "https://ollama.com/settings/keys" },
    .{ .id = "ovhcloud", .name = "OVHcloud AI Endpoints", .kind = .api_key, .base_url = "https://oai.endpoints.kepler.ai.cloud.ovh.net/v1", .env_key = "OVHCLOUD_API_KEY", .default_model = "gpt-oss-120b", .setup_url = "https://www.ovh.com/manager/", .setup_note = "Open Public Cloud → your project → AI → AI Endpoints → API keys." },
    .{ .id = "sambanova", .name = "SambaNova", .kind = .api_key, .base_url = "https://api.sambanova.ai/v1", .env_key = "SAMBANOVA_API_KEY", .default_model = "gpt-oss-120b", .setup_url = "https://cloud.sambanova.ai/apis" },
    .{ .id = "scaleway", .name = "Scaleway", .kind = .api_key, .base_url = "https://api.scaleway.ai/v1", .env_key = "SCALEWAY_API_KEY", .default_model = "gpt-oss-120b", .setup_url = "https://console.scaleway.com/iam/api-keys", .setup_note = "Create an IAM API key with access to Generative APIs." },
    .{ .id = "siliconflow", .name = "SiliconFlow", .kind = .api_key, .base_url = "https://api.siliconflow.com/v1", .env_key = "SILICONFLOW_API_KEY", .default_model = "Qwen/Qwen3.6-35B-A3B", .setup_url = "https://cloud.siliconflow.com/account/ak" },
    .{ .id = "venice", .name = "Venice", .kind = .api_key, .base_url = "https://api.venice.ai/api/v1", .env_key = "VENICE_API_KEY", .default_model = "openai-gpt-oss-120b", .setup_url = "https://venice.ai/settings/api" },
    .{ .id = "vercel", .name = "Vercel AI Gateway", .kind = .api_key, .base_url = "https://ai-gateway.vercel.sh/v1", .env_key = "AI_GATEWAY_API_KEY", .default_model = "openai/gpt-oss-120b", .setup_url = "https://vercel.com/ai-gateway", .setup_note = "Open AI Gateway → API Keys in your Vercel dashboard." },
    // Pay-as-you-go keys. Meta limits subscriptions to its own client, which
    // is what muse-code runs.
    .{ .id = "muse", .name = "Muse (Meta Model API)", .kind = .api_key, .base_url = "https://api.meta.ai/v1", .env_key = "META_API_KEY", .default_model = "muse-spark-1.3", .setup_url = "https://dev.meta.ai", .setup_note = "Pay-as-you-go Meta Model API key (separate from Muse Code subscriptions)." },
    // The base URL decides which of the two is billed, so each has its own
    // key variable and neither can spend the other's balance by accident.
    .{ .id = "stepfun", .name = "StepFun", .kind = .api_key, .base_url = "https://api.stepfun.ai/v1", .env_key = "STEP_API_KEY", .default_model = "step-5", .setup_url = "https://platform.stepfun.ai/interface-key", .setup_note = "Pay-as-you-go balance key (separate from Step Plan keys)." },
    .{ .id = "stepfun-plan", .name = "StepFun Step Plan", .kind = .api_key, .base_url = "https://api.stepfun.ai/step_plan/v1", .env_key = "STEP_PLAN_API_KEY", .default_model = "step-5", .setup_url = "https://platform.stepfun.ai/interface-key", .setup_note = "Step Plan subscription key (separate from regular StepFun keys)." },
    .{ .id = "ollama", .name = "Ollama (local)", .kind = .local, .base_url = "http://localhost:11434/v1" },
    .{ .id = "lmstudio", .name = "LM Studio (local)", .kind = .local, .base_url = "http://localhost:1234/v1" },
    .{ .id = "llamacpp", .name = "llama.cpp (local)", .kind = .local, .base_url = "http://localhost:8080/v1" },
};

pub fn openUrl(io: Io, url: []const u8) void {
    var child = std.process.spawn(io, .{
        .argv = @import("platform").open_argv ++ [_][]const u8{url},
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return;
    _ = child.wait(io) catch {};
}

pub fn find(id: []const u8) ?*const Definition {
    for (&catalog) |*d| if (std.mem.eql(u8, d.id, id)) return d;
    return null;
}

/// Whether a provider has a credential now, from the environment or the
/// credential file, without renewing anything.
pub fn signedIn(io: Io, env: *const std.process.Environ.Map, id: []const u8) bool {
    const def = find(id) orelse return false;
    if (def.env_key) |name| if (env.get(name)) |value| if (value.len > 0) return true;
    var tmp = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer tmp.deinit();
    const arena = tmp.allocator();
    var store: Store = .{ .path = config_file.path(arena, env, "auth.json") catch return false };
    store.load(arena, io) catch return false;
    const credential = store.get(id) orelse return false;
    return credential.key != null or credential.access != null;
}

pub const Credential = struct {
    type: []const u8 = "api_key",
    key: ?[]const u8 = null,
    access: ?[]const u8 = null,
    refresh: ?[]const u8 = null,
    expires: i64 = 0, // unix seconds; 0 never expires
    account_id: ?[]const u8 = null,
    base_url: ?[]const u8 = null,
    model: ?[]const u8 = null,
};

pub const Entry = struct { id: []const u8, credential: Credential };

pub const Store = struct {
    path: []const u8,
    default_provider: ?[]const u8 = null,
    entries: std.ArrayList(Entry) = .empty,

    pub fn get(s: *Store, id: []const u8) ?*Credential {
        for (s.entries.items) |*e| if (std.mem.eql(u8, e.id, id)) return &e.credential;
        return null;
    }

    pub fn put(s: *Store, arena: Allocator, id: []const u8, credential: Credential) !void {
        if (s.get(id)) |existing| existing.* = credential else try s.entries.append(arena, .{ .id = id, .credential = credential });
        s.default_provider = id;
    }

    pub fn remove(s: *Store, id: []const u8) bool {
        for (s.entries.items, 0..) |e, i| if (std.mem.eql(u8, e.id, id)) {
            _ = s.entries.orderedRemove(i);
            if (s.default_provider) |d| if (std.mem.eql(u8, d, id)) {
                s.default_provider = if (s.entries.items.len > 0) s.entries.items[0].id else null;
            };
            return true;
        };
        return false;
    }

    pub fn load(s: *Store, arena: Allocator, io: Io) !void {
        s.default_provider = null;
        s.entries = .empty;
        const text = Io.Dir.cwd().readFileAlloc(io, s.path, arena, .limited(max_store_bytes)) catch |err| switch (err) {
            error.FileNotFound => return,
            else => |e| return e,
        };
        const root = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch
            return error.InvalidAuthFile;
        if (root != .object) return error.InvalidAuthFile;
        s.default_provider = getString(root, "default");
        if (root.object.get("providers")) |providers| if (providers == .object) {
            var it = providers.object.iterator();
            while (it.next()) |kv| {
                const v = kv.value_ptr.*;
                if (v != .object) continue;
                try s.entries.append(arena, .{ .id = kv.key_ptr.*, .credential = .{
                    .type = getString(v, "type") orelse "api_key",
                    .key = getString(v, "key"),
                    .access = getString(v, "access"),
                    .refresh = getString(v, "refresh"),
                    .expires = getInt(v, "expires") orelse 0,
                    .account_id = getString(v, "account_id"),
                    .base_url = getString(v, "base_url"),
                    .model = getString(v, "model"),
                } });
            }
        };
    }

    pub fn lock(s: *Store, arena: Allocator, io: Io) !Io.File {
        return config_file.lock(arena, io, s.path);
    }

    /// Callers hold `lock` and have loaded since taking it.
    pub fn save(s: *Store, arena: Allocator, io: Io) !void {
        var out: Io.Writer.Allocating = .init(arena);
        const w = &out.writer;
        try w.writeAll("{\"default\":");
        if (s.default_provider) |d| try json.string(w, d) else try w.writeAll("null");
        try w.writeAll(",\"providers\":{");
        for (s.entries.items, 0..) |e, i| {
            if (i > 0) try w.writeByte(',');
            try json.string(w, e.id);
            try w.writeByte(':');
            try std.json.Stringify.value(e.credential, .{ .emit_null_optional_fields = false }, w);
        }
        try w.writeAll("}}\n");
        try config_file.save(io, s.path, out.written());
    }
};

pub const Config = struct {
    id: []const u8,
    protocol: Protocol,
    /// The resolved base, so a subagent can be given this exact provider
    /// without the parent having to expose its credential.
    base_url: []const u8,
    endpoint: []const u8,
    models_url: []const u8,
    model: []const u8,
    headers: []const http.Header,
    oauth: bool = false,
    user_agent: []const u8 = "cinnamon",
    /// The header this provider wants the conversation named in, and
    /// the conversation itself where a caller already knows it. A
    /// resolved provider normally doesn't: the agent fills the session
    /// in per request, and a hedge fallback gets the same conversation
    /// the primary is having.
    session_header: ?[]const u8 = null,
    session: ?[32]u8 = null,
    mode: modes.Mode = .none,
    /// The chosen model, before a mode swapped in a faster or cheaper
    /// variant. Empty until a mode has been applied.
    base_model: []const u8 = "",
    /// Headers before any the mode added.
    base_headers: []const http.Header = &.{},
    /// Request fields the mode adds after the conversation.
    mode_fields: []const u8 = "",
    /// The tier a reply should report, if it reports one.
    mode_expect: ?[]const u8 = null,
    thinking: thinking.Level = .auto,
    /// Request fields the level adds after the conversation.
    thinking_fields: []const u8 = "",
    /// Levels this provider published for this model, once a catalog
    /// reply has said. Null leaves the documented table in charge.
    thinking_levels: ?[]const thinking.Level = null,

    pub fn chosenModel(c: *const Config) []const u8 {
        return if (c.base_model.len > 0) c.base_model else c.model;
    }

    pub fn wire(c: *const Config) thinking.Wire {
        return .{ .anthropic = c.protocol == .anthropic, .responses = c.protocol == .responses };
    }

    /// The levels to offer for the chosen model, `auto` excluded. A
    /// mode's variant thinks like the model it came from, so the chosen
    /// name decides rather than the swapped-in one.
    pub fn thinkingLevels(c: *const Config) []const thinking.Level {
        return c.thinking_levels orelse thinking.offered(c.id, c.wire(), c.chosenModel());
    }

    /// Stands in while an interactive session has no working provider.
    /// The session never sends a request with it.
    pub const signed_out: Config = .{
        .id = "",
        .protocol = .chat,
        .base_url = "",
        .endpoint = "http://signed-out.invalid",
        .models_url = "",
        .model = "",
        .headers = &.{},
    };
};

const copilot_user_agent = "GitHubCopilotChat/0.35.0";

const copilot_headers = [_]http.Header{
    .{ .name = "Editor-Version", .value = "vscode/1.107.0" },
    .{ .name = "Editor-Plugin-Version", .value = "copilot-chat/0.35.0" },
    .{ .name = "Copilot-Integration-Id", .value = "vscode-chat" },
    .{ .name = "X-GitHub-Api-Version", .value = "2026-06-01" },
};

pub const Auth = struct {
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    client: http.Client,
    store: Store,
    message: []const u8 = "",
    /// The last failure was the mode, which signing in can't fix.
    mode_rejected: bool = false,
    thinking_rejected: bool = false,
    /// Lets `resolve` return an expired sign-in instead of renewing it,
    /// so a session can open before the network answers and a request
    /// that wants a second provider never waits on a token server or
    /// the credential lock. `stale` then says that nothing may be sent
    /// with it until a child has renewed it.
    defer_renewal: bool = false,
    stale: bool = false,

    pub fn init(gpa: Allocator, arena: Allocator, io: Io, env: *const std.process.Environ.Map) !Auth {
        var a: Auth = .{
            .gpa = gpa,
            .arena = arena,
            .io = io,
            .env = env,
            .client = .{ .allocator = gpa, .io = io },
            .store = .{ .path = try config_file.path(arena, env, "auth.json") },
        };
        try a.store.load(arena, io);
        return a;
    }

    pub fn deinit(a: *Auth) void {
        a.client.deinit();
    }

    pub fn fail(a: *Auth, comptime fmt: []const u8, args: anytype) error{Auth} {
        a.message = std.fmt.allocPrint(a.arena, fmt, args) catch "authentication failed";
        return error.Auth;
    }

    fn now(a: *Auth) i64 {
        return unixNow(a.io);
    }

    pub const Choice = struct {
        provider: ?[]const u8 = null,
        model: ?[]const u8 = null,
        base_url: ?[]const u8 = null,
        /// Null when the launch didn't say, so a saved protocol can fill
        /// it in and chat stays the final fallback.
        protocol: ?Protocol = null,
        /// Null falls through to SAIREN_MODE; `none` is a decision.
        mode: ?modes.Mode = null,
        /// Null falls through to SAIREN_THINKING; `auto` is a decision.
        thinking: ?thinking.Level = null,
        /// Levels the provider published for this model when it was
        /// picked, so a level the table hasn't heard of yet still runs.
        thinking_levels: ?[]const thinking.Level = null,
    };

    /// Explicit provider, then the saved default, then an environment key.
    /// A custom URL never receives a catalog credential.
    pub fn resolve(a: *Auth, choice: Choice) !Config {
        a.mode_rejected = false;
        a.thinking_rejected = false;
        a.stale = false;
        const mode: ?modes.Mode = choice.mode orelse if (a.env.get("SAIREN_MODE")) |text|
            modes.Mode.parse(text) orelse {
                a.mode_rejected = true;
                return a.fail("SAIREN_MODE must be " ++ modes.names, .{});
            }
        else
            null;
        const level = choice.thinking orelse if (a.env.get("SAIREN_THINKING")) |text|
            thinking.Level.parse(text) orelse {
                a.thinking_rejected = true;
                return a.fail("SAIREN_THINKING must be " ++ thinking.names, .{});
            }
        else
            .auto;
        const base = try a.resolveBase(choice);
        var cfg = try a.withMode(base, mode orelse modes.defaultFor(base.id, base.model));
        if (choice.thinking_levels) |levels| cfg.thinking_levels = levels;
        return a.withThinking(cfg, level);
    }

    /// Applies a thinking level to a resolved provider, replacing any
    /// earlier one. The conversation doesn't move: the fields follow it
    /// in every request, so this is a switch rather than a reconnect.
    pub fn withThinking(a: *Auth, resolved: Config, level: thinking.Level) !Config {
        var cfg = resolved;
        const levels = cfg.thinkingLevels();
        cfg.thinking_fields = thinking.fields(a.arena, cfg.id, cfg.wire(), cfg.chosenModel(), levels, level) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.Unsupported => {
                a.thinking_rejected = true;
                if (levels.len == 0)
                    return a.fail("{s} documents no thinking control for {s}", .{ cfg.id, cfg.chosenModel() });
                return a.fail("{s} {s} has no {t} thinking; it offers: {s}", .{ cfg.id, cfg.chosenModel(), level, try thinking.list(a.arena, levels) });
            },
        };
        cfg.thinking = level;
        return cfg;
    }

    /// Takes in the levels a catalog published for this model. A level
    /// already chosen stays chosen even when the catalog doesn't list
    /// it: the user asked for it, the wire form is still the provider's,
    /// and a refusal will name it. Only the cycle changes.
    pub fn withPublishedLevels(a: *Auth, resolved: Config, levels: []const thinking.Level) !Config {
        _ = a;
        var cfg = resolved;
        cfg.thinking_levels = levels;
        return cfg;
    }

    /// Applies a mode to a resolved provider, replacing any earlier one.
    pub fn withMode(a: *Auth, resolved: Config, mode: modes.Mode) !Config {
        var cfg = resolved;
        const model = cfg.chosenModel();
        const anthropic = cfg.protocol == .anthropic;
        const plan = modes.plan(a.arena, cfg.id, anthropic, model, mode) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.UnsupportedMode => {
                a.mode_rejected = true;
                return a.fail("{s} has no {s} mode; it offers: {s}", .{ cfg.id, mode.name(), try modes.list(a.arena, cfg.id, anthropic) });
            },
            error.NoVariant => {
                a.mode_rejected = true;
                return a.fail("{s} can't run {s} in {s} mode; choose another model or mode", .{ cfg.id, model, mode.name() });
            },
        };
        if (cfg.base_model.len == 0) cfg.base_headers = cfg.headers;
        cfg.base_model = model;
        cfg.model = plan.model;
        cfg.mode = mode;
        cfg.mode_fields = plan.fields;
        cfg.mode_expect = plan.expect;
        cfg.headers = cfg.base_headers;
        if (plan.beta) |beta| {
            const headers = try a.arena.dupe(http.Header, cfg.base_headers);
            const existing: ?*http.Header = for (headers) |*h| {
                if (std.mem.eql(u8, h.name, "anthropic-beta")) break h;
            } else null;
            if (existing) |h| {
                h.value = try std.fmt.allocPrint(a.arena, "{s},{s}", .{ h.value, beta });
                cfg.headers = headers;
            } else cfg.headers = try a.joinHeaders(headers, &.{.{ .name = "anthropic-beta", .value = beta }});
        }
        return cfg;
    }

    fn resolveBase(a: *Auth, choice: Choice) !Config {
        const wanted_model = choice.model orelse a.env.get("SAIREN_MODEL");
        if (choice.base_url orelse a.env.get("SAIREN_BASE_URL")) |url| {
            if (choice.provider == null) return a.config("custom", choice.protocol orelse .chat, std.mem.trimEnd(u8, url, "/"), wanted_model orelse return a.fail("no model for the custom endpoint: pass --model or run cin settings set model NAME", .{}), a.env.get("SAIREN_API_KEY"), false);
        }
        var def: *const Definition = undefined;
        if (choice.provider orelse a.env.get("SAIREN_PROVIDER")) |id| {
            def = find(id) orelse return a.fail("unknown provider \"{s}\"; run cin providers", .{id});
        } else if (a.store.default_provider) |id| {
            def = find(id) orelse return a.fail("saved default \"{s}\" is not a provider", .{id});
        } else {
            def = for (&catalog) |*d| {
                if (d.env_key) |k| if (a.env.get(k) != null) break d;
            } else return a.fail("no provider yet: run cin login", .{});
        }
        return a.resolveDefinition(def, wanted_model, choice.base_url);
    }

    pub fn resolveDefinition(a: *Auth, def: *const Definition, wanted_model: ?[]const u8, base_override: ?[]const u8) !Config {
        var credential = a.store.get(def.id);
        if (def.kind == .muse_code or def.kind == .antigravity or def.kind == .mistral_vibe) return .{
            .id = def.id,
            .protocol = def.protocol,
            .base_url = "",
            .endpoint = switch (def.kind) {
                .muse_code => "http://muse-code.invalid",
                .antigravity => "http://antigravity.invalid",
                else => "http://mistral-vibe.invalid",
            },
            .models_url = "",
            .model = wanted_model orelse (if (credential) |c| c.model else null) orelse def.default_model.?,
            .headers = &.{},
        };
        var key: ?[]const u8 = null;
        var oauth = false;
        var base = base_override orelse (if (credential) |c| c.base_url else null) orelse def.base_url;
        if (credential) |initial| {
            var c = initial;
            if (std.mem.eql(u8, c.type, "oauth")) {
                // Reloading under the lock can replace the whole entry, so
                // the pointer and anything read from it start again here.
                c = try a.ensureFresh(def, c);
                credential = c;
                if (base_override == null) base = c.base_url orelse def.base_url;
            }
            if (std.mem.eql(u8, c.type, "oauth")) {
                key = c.access;
                oauth = true;
                if (def.kind == .copilot) base = copilotBase(a.arena, c.access.?) catch def.base_url;
            } else key = c.key;
        }
        if (key == null and def.kind != .local) {
            if (def.env_key) |k| key = a.env.get(k);
        }
        if (key == null and def.kind != .local) return a.fail("not signed in to {s}: run cin login {s}", .{ def.name, def.id });
        _ = &credential;
        const model = wanted_model orelse (if (credential) |c| c.model else null) orelse def.default_model orelse
            return a.fail("no model for {s}: pass --model, or run cin models {s}", .{ def.id, def.id });
        var cfg = try a.config(def.id, def.protocol, std.mem.trimEnd(u8, base, "/"), model, key, oauth);
        cfg.session_header = def.session_header;
        if (std.mem.eql(u8, def.id, "xai") and std.mem.eql(u8, cfg.endpoint, "https://api.x.ai/v1/chat/completions") and
            !std.mem.eql(u8, a.env.get("SAIREN_PROMPT_CACHE_KEY") orelse "1", "0"))
            cfg.session_header = "x-grok-conv-id";
        if (def.kind == .chatgpt) {
            const account = (credential orelse return a.fail("run cin login chatgpt", .{})).account_id orelse
                return a.fail("the ChatGPT sign-in has no account id; log in again", .{});
            cfg.endpoint = try std.fmt.allocPrint(a.arena, "{s}/codex/responses", .{std.mem.trimEnd(u8, base, "/")});
            cfg.models_url = try std.fmt.allocPrint(a.arena, "{s}/codex/models?client_version=1.0.0", .{std.mem.trimEnd(u8, base, "/")});
            cfg.headers = try a.joinHeaders(cfg.headers, &.{
                .{ .name = "chatgpt-account-id", .value = account },
                .{ .name = "OpenAI-Beta", .value = "responses=experimental" },
                .{ .name = "originator", .value = "cinnamon" },
            });
        } else if (def.kind == .copilot) {
            // Inference must present the same identity the token was issued to.
            cfg.user_agent = copilot_user_agent;
            cfg.headers = try a.joinHeaders(cfg.headers, &copilot_headers);
        }
        return cfg;
    }

    fn joinHeaders(a: *Auth, x: []const http.Header, y: []const http.Header) ![]const http.Header {
        return std.mem.concat(a.arena, http.Header, &.{ x, y });
    }

    fn config(a: *Auth, id: []const u8, protocol: Protocol, base: []const u8, model: []const u8, key: ?[]const u8, oauth: bool) !Config {
        var headers: std.ArrayList(http.Header) = .empty;
        if (key) |k| {
            if (protocol == .anthropic and !oauth) {
                try headers.append(a.arena, .{ .name = "x-api-key", .value = k });
            } else {
                try headers.append(a.arena, .{ .name = "Authorization", .value = try std.fmt.allocPrint(a.arena, "Bearer {s}", .{k}) });
            }
        }
        if (protocol == .anthropic) {
            try headers.append(a.arena, .{ .name = "anthropic-version", .value = "2023-06-01" });
            if (oauth) try headers.append(a.arena, .{ .name = "anthropic-beta", .value = "claude-code-20250219,oauth-2025-04-20" });
        }
        return .{
            .id = id,
            .protocol = protocol,
            .base_url = base,
            .model = model,
            .headers = headers.items,
            .oauth = oauth,
            .endpoint = try std.fmt.allocPrint(a.arena, "{s}{s}", .{ base, switch (protocol) {
                .chat => "/chat/completions",
                .anthropic => "/messages",
                .responses => "/responses",
            } }),
            .models_url = try std.fmt.allocPrint(a.arena, "{s}/models", .{base}),
        };
    }

    // --- HTTP JSON ----------------------------------------------------------

    pub const Request = struct {
        method: http.Method = .GET,
        headers: []const http.Header = &.{},
        body: ?[]const u8 = null,
        content_type: []const u8 = "application/json",
        user_agent: []const u8 = "cinnamon",
        allow_error: bool = false,
    };

    pub fn fetchJson(a: *Auth, url: []const u8, req: Request) !std.json.Value {
        var out: Io.Writer.Allocating = .init(a.arena);
        const result = a.client.fetch(.{
            .location = .{ .url = url },
            .method = req.method,
            .payload = req.body,
            .response_writer = &out.writer,
            .redirect_behavior = .not_allowed,
            .headers = .{
                .authorization = .omit,
                .content_type = if (req.body != null) .{ .override = req.content_type } else .omit,
                .accept_encoding = .{ .override = "identity" },
                .user_agent = .{ .override = req.user_agent },
            },
            .extra_headers = try a.joinHeaders(&.{.{ .name = "Accept", .value = "application/json" }}, req.headers),
        }) catch |err| return a.fail("request to {s} failed: {t}", .{ url, err });
        const value = std.json.parseFromSliceLeaky(std.json.Value, a.arena, out.written(), .{}) catch {
            if (result.status == .ok) return a.fail("{s} returned unreadable JSON", .{url});
            return a.fail("HTTP {d} from {s}: {s}", .{ @backingInt(result.status), url, out.written()[0..@min(out.written().len, 300)] });
        };
        if (result.status != .ok and !req.allow_error)
            return a.fail("HTTP {d}: {s}", .{ @backingInt(result.status), errorText(value) orelse out.written()[0..@min(out.written().len, 300)] });
        return value;
    }

    fn postForm(a: *Auth, url: []const u8, fields: []const [2][]const u8, req: Request) !std.json.Value {
        var r = req;
        r.method = .POST;
        r.body = try query(a.arena, fields);
        r.content_type = "application/x-www-form-urlencoded";
        return a.fetchJson(url, r);
    }

    fn postJson(a: *Auth, url: []const u8, fields: []const [2][]const u8) !std.json.Value {
        var out: Io.Writer.Allocating = .init(a.arena);
        const w = &out.writer;
        try w.writeByte('{');
        for (fields, 0..) |f, i| {
            if (i > 0) try w.writeByte(',');
            try json.string(w, f[0]);
            try w.writeByte(':');
            try json.string(w, f[1]);
        }
        try w.writeByte('}');
        return a.fetchJson(url, .{ .method = .POST, .body = out.written() });
    }

    // --- Refresh ------------------------------------------------------------

    /// Parallel subagents can all reach an expiring token at once, and a
    /// refresh token may only be spendable once. One process refreshes under
    /// the store lock; every process that waited reloads, rechecks expiry,
    /// and reuses the token that process saved.
    fn ensureFresh(a: *Auth, def: *const Definition, initial: *Credential) !*Credential {
        if (initial.expires == 0 or initial.expires > a.now() + 60) return initial;
        // Even a sign-in with no refresh token defers: the lock below is
        // the part that can wait forever, and whoever renews reports it.
        if (a.defer_renewal) {
            a.stale = true;
            return initial;
        }
        const lock = a.store.lock(a.arena, a.io) catch |err| switch (err) {
            // Before the refresh token is spent, not after.
            error.ReadOnlyFileSystem => return a.fail("the {s} sign-in has to be renewed, which can't be saved from inside the sandbox; start a new cinnamon session to renew it", .{def.id}),
            else => |e| return e,
        };
        defer lock.close(a.io);
        try a.store.load(a.arena, a.io);
        const c = a.store.get(def.id) orelse
            return a.fail("the {s} sign-in expired; run cin login {s}", .{ def.id, def.id });
        if (!std.mem.eql(u8, c.type, "oauth") or c.expires == 0 or c.expires > a.now() + 60) return c;
        const refresh = c.refresh orelse return a.fail("the {s} sign-in expired; run cin login {s}", .{ def.id, def.id });
        a.refreshTokens(def, c, refresh) catch |err| switch (err) {
            error.Auth => return a.fail("couldn't refresh the {s} sign-in ({s}); run cin login {s}", .{ def.id, a.message, def.id }),
            else => |e| return e,
        };
        try a.store.save(a.arena, a.io);
        return c;
    }

    fn refreshTokens(a: *Auth, def: *const Definition, c: *Credential, refresh: []const u8) !void {
        switch (def.kind) {
            .claude => {
                const v = try a.postJson("https://platform.claude.com/v1/oauth/token", &.{
                    .{ "grant_type", "refresh_token" }, .{ "client_id", claude_client }, .{ "refresh_token", refresh },
                });
                try a.applyTokens(c, v);
            },
            .chatgpt => {
                const v = try a.postForm("https://auth.openai.com/oauth/token", &.{
                    .{ "grant_type", "refresh_token" }, .{ "refresh_token", refresh }, .{ "client_id", chatgpt_client },
                }, .{});
                try a.applyTokens(c, v);
                c.account_id = jwtAccount(a.arena, c.access.?) orelse c.account_id;
            },
            .copilot => try a.exchangeCopilot(c, refresh),
            else => {},
        }
    }

    fn applyTokens(a: *Auth, c: *Credential, v: std.json.Value) !void {
        c.type = "oauth";
        c.access = getString(v, "access_token") orelse return a.fail("the token response has no access token", .{});
        c.refresh = getString(v, "refresh_token") orelse c.refresh;
        c.expires = a.now() + (getInt(v, "expires_in") orelse 3600);
    }

    fn exchangeCopilot(a: *Auth, c: *Credential, github_token: []const u8) !void {
        const v = try a.fetchJson("https://api.github.com/copilot_internal/v2/token", .{
            .headers = try a.joinHeaders(&.{.{ .name = "Authorization", .value = try std.fmt.allocPrint(a.arena, "Bearer {s}", .{github_token}) }}, &copilot_headers),
            .user_agent = copilot_user_agent,
        });
        c.type = "oauth";
        c.refresh = github_token;
        c.access = getString(v, "token") orelse return a.fail("GitHub returned no Copilot token; is Copilot enabled for this account?", .{});
        c.expires = getInt(v, "expires_at") orelse a.now() + 1200;
    }

    // --- Sign-in flows --------------------------------------------------------
    // `say` prints instructions; `ask` reads one line from the user.

    pub const Io2 = struct {
        say: *const fn (*anyopaque, []const u8) void,
        ask: *const fn (*anyopaque, []const u8) anyerror![]const u8,
        ctx: *anyopaque,
        open_browser: bool = true,
        manual: bool = false,
    };

    pub fn loginOAuth(a: *Auth, def: *const Definition, ui: Io2) !Credential {
        return switch (def.kind) {
            .claude => a.loginClaude(ui),
            .chatgpt => a.loginChatgpt(ui),
            .copilot => a.loginCopilot(ui),
            .openrouter => a.loginOpenRouter(ui),
            else => a.fail("{s} uses an API key", .{def.id}),
        };
    }

    fn loginClaude(a: *Auth, ui: Io2) !Credential {
        const pkce = try a.makePkce();
        var server: ?Callback = if (ui.manual) null else Callback.listen(a.io, 53692, "/callback") catch Callback.listen(a.io, 0, "/callback") catch null;
        defer if (server) |*s| s.close(a.io);
        const redirect = if (server) |s|
            try std.fmt.allocPrint(a.arena, "http://localhost:{d}/callback", .{s.port})
        else
            "https://platform.claude.com/oauth/code/callback";
        const url = try std.fmt.allocPrint(a.arena, "https://claude.ai/oauth/authorize?{s}", .{try query(a.arena, &.{
            .{ "code", "true" },                  .{ "client_id", claude_client },                                                                                            .{ "response_type", "code" },
            .{ "redirect_uri", redirect },        .{ "scope", "org:create_api_key user:profile user:inference user:sessions:claude_code user:mcp_servers user:file_upload" }, .{ "code_challenge", pkce.challenge },
            .{ "code_challenge_method", "S256" }, .{ "state", pkce.verifier },
        })});
        const code = try a.authorize(ui, url, if (server) |*s| s else null, pkce.verifier);
        const v = try a.postJson("https://platform.claude.com/v1/oauth/token", &.{
            .{ "grant_type", "authorization_code" }, .{ "client_id", claude_client }, .{ "code", code },
            .{ "state", pkce.verifier },             .{ "redirect_uri", redirect },   .{ "code_verifier", pkce.verifier },
        });
        var c: Credential = .{};
        try a.applyTokens(&c, v);
        return c;
    }

    fn loginChatgpt(a: *Auth, ui: Io2) !Credential {
        const pkce = try a.makePkce();
        const state = try a.randomToken(24);
        var server: ?Callback = if (ui.manual) null else Callback.listen(a.io, 1455, "/auth/callback") catch null;
        defer if (server) |*s| s.close(a.io);
        const redirect = "http://localhost:1455/auth/callback";
        const url = try std.fmt.allocPrint(a.arena, "https://auth.openai.com/oauth/authorize?{s}", .{try query(a.arena, &.{
            .{ "response_type", "code" },                        .{ "client_id", chatgpt_client },          .{ "redirect_uri", redirect },
            .{ "scope", "openid profile email offline_access" }, .{ "code_challenge", pkce.challenge },     .{ "code_challenge_method", "S256" },
            .{ "state", state },                                 .{ "id_token_add_organizations", "true" }, .{ "codex_cli_simplified_flow", "true" },
            .{ "originator", "cinnamon" },
        })});
        const code = try a.authorize(ui, url, if (server) |*s| s else null, state);
        const v = try a.postForm("https://auth.openai.com/oauth/token", &.{
            .{ "grant_type", "authorization_code" }, .{ "client_id", chatgpt_client }, .{ "code", code },
            .{ "code_verifier", pkce.verifier },     .{ "redirect_uri", redirect },
        }, .{});
        var c: Credential = .{};
        try a.applyTokens(&c, v);
        c.account_id = jwtAccount(a.arena, c.access.?) orelse
            return a.fail("the ChatGPT token carries no account id", .{});
        return c;
    }

    fn loginOpenRouter(a: *Auth, ui: Io2) !Credential {
        const pkce = try a.makePkce();
        const path = try std.fmt.allocPrint(a.arena, "/oauth/callback/{s}", .{try a.randomToken(16)});
        var server: ?Callback = if (ui.manual) null else Callback.listen(a.io, 0, path) catch null;
        defer if (server) |*s| s.close(a.io);
        const redirect = if (server) |s| try std.fmt.allocPrint(a.arena, "http://localhost:{d}{s}", .{ s.port, path }) else "http://localhost:1455/oauth/callback";
        const url = try std.fmt.allocPrint(a.arena, "https://openrouter.ai/auth?{s}", .{try query(a.arena, &.{
            .{ "callback_url", redirect }, .{ "code_challenge", pkce.challenge }, .{ "code_challenge_method", "S256" },
        })});
        const code = try a.authorize(ui, url, if (server) |*s| s else null, null);
        const v = try a.postJson("https://openrouter.ai/api/v1/auth/keys", &.{
            .{ "code", code }, .{ "code_verifier", pkce.verifier }, .{ "code_challenge_method", "S256" },
        });
        // OpenRouter hands back a permanent, user-controlled key.
        return .{ .type = "api_key", .key = getString(v, "key") orelse return a.fail("OpenRouter returned no key", .{}) };
    }

    fn loginCopilot(a: *Auth, ui: Io2) !Credential {
        const start = try a.postForm("https://github.com/login/device/code", &.{
            .{ "client_id", copilot_client }, .{ "scope", "read:user" },
        }, .{ .user_agent = copilot_user_agent });
        const device_code = getString(start, "device_code") orelse return a.fail("GitHub returned no device code", .{});
        const user_code = getString(start, "user_code") orelse return a.fail("GitHub returned no user code", .{});
        const uri = getString(start, "verification_uri") orelse "https://github.com/login/device";
        ui.say(ui.ctx, try std.fmt.allocPrint(a.arena, "Open {s} and enter code {s}\n", .{ uri, user_code }));
        if (ui.open_browser) a.openBrowser(uri);
        var interval: i64 = getInt(start, "interval") orelse 5;
        const deadline = a.now() + (getInt(start, "expires_in") orelse 900);
        while (a.now() < deadline) {
            try a.sleep(interval);
            const v = try a.postForm("https://github.com/login/oauth/access_token", &.{
                .{ "client_id", copilot_client },                                  .{ "device_code", device_code },
                .{ "grant_type", "urn:ietf:params:oauth:grant-type:device_code" },
            }, .{ .user_agent = copilot_user_agent, .allow_error = true });
            if (getString(v, "access_token")) |token| {
                var c: Credential = .{};
                try a.exchangeCopilot(&c, token);
                return c;
            }
            const err = getString(v, "error") orelse return a.fail("unexpected device-flow response", .{});
            if (std.mem.eql(u8, err, "slow_down")) interval += 5 else if (!std.mem.eql(u8, err, "authorization_pending"))
                return a.fail("device flow failed: {s}", .{err});
        }
        return a.fail("the device code expired; try again", .{});
    }

    /// Shows the URL, then waits for the loopback callback or a pasted code.
    fn authorize(a: *Auth, ui: Io2, url: []const u8, server: ?*Callback, state: ?[]const u8) ![]const u8 {
        ui.say(ui.ctx, try std.fmt.allocPrint(a.arena, "Sign in here:\n{s}\n", .{url}));
        if (ui.open_browser) a.openBrowser(url);
        if (server) |s| {
            ui.say(ui.ctx, "Waiting for the browser… (Ctrl-C cancels)\n");
            const params = s.wait(a.io, a.arena) catch |err| switch (err) {
                else => return a.fail("the callback did not arrive ({t}); rerun with --manual", .{err}),
            };
            if (state) |expected| if (params.state) |got| if (!std.mem.eql(u8, got, expected))
                return a.fail("OAuth state mismatch", .{});
            return params.code;
        }
        const input = try ui.ask(ui.ctx, "Paste the redirect URL or code: ");
        const parsed = parseAuthorization(input);
        if (state) |expected| if (parsed.state) |got| if (!std.mem.eql(u8, got, expected))
            return a.fail("OAuth state mismatch", .{});
        return parsed.code orelse return a.fail("no authorization code in that input", .{});
    }

    pub fn openBrowser(a: *Auth, url: []const u8) void {
        openUrl(a.io, url);
    }

    fn sleep(a: *Auth, seconds: i64) !void {
        try a.io.sleep(.fromNanoseconds(@as(i96, seconds) * std.time.ns_per_s), .real);
    }

    const Pkce = struct { verifier: []const u8, challenge: []const u8 };

    fn makePkce(a: *Auth) !Pkce {
        const verifier = try a.randomToken(32);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(verifier, &digest, .{});
        return .{ .verifier = verifier, .challenge = try base64Url(a.arena, &digest) };
    }

    fn randomToken(a: *Auth, comptime n: usize) ![]const u8 {
        var bytes: [n]u8 = undefined;
        try a.io.randomSecure(&bytes);
        return base64Url(a.arena, &bytes);
    }
};

const claude_client = "9d1c250a-e61b-44d9-88ed-5944d1962f5e";
const chatgpt_client = "app_EMoamEEZ73f0CkXaXp7hrann";
const copilot_client = "Iv1.b507a08c87ecfe98";

/// One-shot loopback server for OAuth redirects.
const Callback = struct {
    server: Io.net.Server,
    path: []const u8,
    port: u16,

    fn listen(io: Io, port: u16, path: []const u8) !Callback {
        var address = try Io.net.IpAddress.parse("127.0.0.1", port);
        const server = try address.listen(io, .{ .reuse_address = true });
        return .{ .server = server, .path = path, .port = server.socket.address.getPort() };
    }

    fn close(c: *Callback, io: Io) void {
        c.server.deinit(io);
    }

    fn wait(c: *Callback, io: Io, arena: Allocator) !Params {
        const deadline = unixNow(io) + login_wait_s;
        while (unixNow(io) < deadline) {
            var fds = [_]posix.pollfd{.{ .fd = platform.fdOfHandle(c.server.socket.handle), .events = posix.POLL.IN, .revents = 0 }};
            if (try posix.poll(&fds, login_poll_ms) == 0) continue;
            var stream = try c.server.accept(io);
            defer stream.close(io);
            var buf: [8192]u8 = undefined;
            var used: usize = 0;
            while (used < buf.len and std.mem.find(u8, buf[0..used], "\r\n\r\n") == null) {
                const n = posix.read(platform.fdOfHandle(stream.socket.handle), buf[used..]) catch break;
                if (n == 0) break;
                used += n;
            }
            const target = requestTarget(buf[0..used]) orelse continue;
            if (!std.mem.startsWith(u8, target, c.path)) {
                respond(platform.fdOfHandle(stream.socket.handle), "404 Not Found", "not the callback");
                continue;
            }
            const params = parseAuthorization(try arena.dupe(u8, target));
            if (params.code == null) {
                respond(platform.fdOfHandle(stream.socket.handle), "400 Bad Request", "No code in the redirect. Return to cinnamon and try again.");
                return error.NoCode;
            }
            respond(platform.fdOfHandle(stream.socket.handle), "200 OK", "Signed in. You can close this tab and return to cinnamon.");
            return .{ .code = params.code.?, .state = params.state };
        }
        return error.TimedOut;
    }

    const Params = struct { code: []const u8, state: ?[]const u8 };

    fn respond(fd: posix.fd_t, status: []const u8, body: []const u8) void {
        var head: [256]u8 = undefined;
        const text = std.fmt.bufPrint(&head, "HTTP/1.1 {s}\r\nContent-Type: text/plain\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{ status, body.len }) catch return;
        _ = linux.write(fd, text.ptr, text.len);
        _ = linux.write(fd, body.ptr, body.len);
    }
};

fn requestTarget(request: []const u8) ?[]const u8 {
    var parts = std.mem.splitScalar(u8, request[0 .. std.mem.find(u8, request, "\r\n") orelse request.len], ' ');
    _ = parts.next();
    return parts.next();
}

pub const Parsed = struct { code: ?[]const u8 = null, state: ?[]const u8 = null };

/// Accepts a redirect URL, `code#state`, or a bare code.
pub fn parseAuthorization(input: []const u8) Parsed {
    const value = std.mem.trim(u8, input, " \t\r\n");
    if (value.len == 0) return .{};
    if (std.mem.findScalar(u8, value, '?')) |q| {
        var parsed: Parsed = .{};
        var pairs = std.mem.splitScalar(u8, value[q + 1 ..], '&');
        while (pairs.next()) |pair| {
            const eq = std.mem.findScalar(u8, pair, '=') orelse continue;
            const raw = pair[eq + 1 ..];
            const decoded = percentDecodeInPlace(@constCast(raw));
            if (std.mem.eql(u8, pair[0..eq], "code")) parsed.code = decoded;
            if (std.mem.eql(u8, pair[0..eq], "state")) parsed.state = decoded;
        }
        return parsed;
    }
    if (std.mem.findScalar(u8, value, '#')) |h| return .{ .code = value[0..h], .state = value[h + 1 ..] };
    return .{ .code = value };
}

/// Decodes %XX by compacting the slice; the result is a prefix of it.
fn percentDecodeInPlace(s: []u8) []u8 {
    var out: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '%' and i + 2 < s.len) {
            if (std.fmt.parseInt(u8, s[i + 1 ..][0..2], 16)) |b| {
                s[out] = b;
                out += 1;
                i += 3;
                continue;
            } else |_| {}
        }
        s[out] = if (s[i] == '+') ' ' else s[i];
        out += 1;
        i += 1;
    }
    return s[0..out];
}

pub fn query(arena: Allocator, fields: []const [2][]const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (fields, 0..) |f, i| {
        if (i > 0) try out.append(arena, '&');
        try out.appendSlice(arena, f[0]);
        try out.append(arena, '=');
        for (f[1]) |c| {
            if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '~') {
                try out.append(arena, c);
            } else try out.print(arena, "%{X:0>2}", .{c});
        }
    }
    return out.items;
}

fn base64Url(arena: Allocator, bytes: []const u8) ![]const u8 {
    const encoder = std.base64.url_safe_no_pad.Encoder;
    const out = try arena.alloc(u8, encoder.calcSize(bytes.len));
    return encoder.encode(out, bytes);
}

fn jwtAccount(arena: Allocator, token: []const u8) ?[]const u8 {
    var parts = std.mem.splitScalar(u8, token, '.');
    _ = parts.next();
    const payload = parts.next() orelse return null;
    const decoder = std.base64.url_safe_no_pad.Decoder;
    const size = decoder.calcSizeForSlice(std.mem.trimEnd(u8, payload, "=")) catch return null;
    const buf = arena.alloc(u8, size) catch return null;
    decoder.decode(buf, std.mem.trimEnd(u8, payload, "=")) catch return null;
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, buf, .{}) catch return null;
    if (root != .object) return null;
    const claims = root.object.get("https://api.openai.com/auth") orelse return null;
    return getString(claims, "chatgpt_account_id");
}

fn copilotBase(arena: Allocator, token: []const u8) ![]const u8 {
    const at = std.mem.find(u8, token, "proxy-ep=") orelse return "https://api.individual.githubcopilot.com";
    const rest = token[at + "proxy-ep=".len ..];
    const host = rest[0 .. std.mem.findScalar(u8, rest, ';') orelse rest.len];
    const api = if (std.mem.startsWith(u8, host, "proxy.")) host["proxy.".len..] else host;
    return std.fmt.allocPrint(arena, "https://api.{s}", .{api});
}

/// What the `--sairen-window` child needs to ask for one model's limit
/// and the thinking levels its catalog publishes.
pub const WindowQuery = struct {
    url: []const u8,
    provider: []const u8 = "",
    model: []const u8,
    /// The model a mode's variant came from. Catalogs often leave variants
    /// out, and both have the same limit.
    base_model: []const u8 = "",
    user_agent: []const u8,
    headers: []const http.Header,
    /// Set by a run that may not be there to stop the child: how long it
    /// may take, and the process it mustn't outlive.
    timeout_ms: u32 = 0,
    parent: i32 = 0,

    pub fn from(c: Config) WindowQuery {
        return .{ .url = c.models_url, .provider = c.id, .model = c.model, .base_model = c.chosenModel(), .user_agent = c.user_agent, .headers = c.headers };
    }
};

/// A model's context limit from a `/models` reply. There's no standard
/// field, and plenty of providers list none, which stays null.
pub fn contextWindow(value: std.json.Value, model: []const u8) ?u64 {
    if (value != .object) return null;
    for ([_][]const u8{ "data", "models" }) |field| {
        const list = value.object.get(field) orelse continue;
        if (list != .array) continue;
        for (list.array.items) |item| {
            const id = getString(item, "id") orelse getString(item, "slug") orelse getString(item, "name") orelse continue;
            const bare = if (std.mem.startsWith(u8, id, "models/")) id["models/".len..] else id;
            if (!std.mem.eql(u8, id, model) and !std.mem.eql(u8, bare, model)) continue;
            if (windowField(item)) |n| return n;
            // OpenCode lists the window, and the output cap, under `limit`.
            if (item.object.get("limit")) |limit| if (getInt(limit, "context")) |n| if (n > 0) return @intCast(n);
            // Copilot and llama.cpp nest it.
            if (item.object.get("capabilities")) |caps| if (caps == .object) if (caps.object.get("limits")) |limits|
                if (windowField(limits)) |n| return n;
            if (item.object.get("meta")) |meta| if (windowField(meta)) |n| return n;
        }
    }
    return null;
}

/// One model's entry in a `/models` reply, however the provider names it.
pub fn modelEntry(value: std.json.Value, model: []const u8) ?std.json.Value {
    if (value != .object) return null;
    for ([_][]const u8{ "data", "models" }) |field| {
        const list = value.object.get(field) orelse continue;
        if (list != .array) continue;
        for (list.array.items) |item| {
            const id = getString(item, "id") orelse getString(item, "slug") orelse getString(item, "name") orelse continue;
            const bare = if (std.mem.startsWith(u8, id, "models/")) id["models/".len..] else id;
            if (std.mem.eql(u8, id, model) or std.mem.eql(u8, bare, model)) return item;
        }
    }
    return null;
}

fn windowField(v: std.json.Value) ?u64 {
    for ([_][]const u8{
        "loaded_context_length", "context_length",            "context_window", "max_context_length",
        "max_model_len",         "max_context_window_tokens", "n_ctx",          "max_input_tokens",
    }) |name| if (getInt(v, name)) |n| if (n > 0) return @intCast(n);
    return null;
}

test "context limits come from whichever field a provider lists" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    for ([_]struct { []const u8, ?u64 }{
        .{ "{\"data\":[{\"id\":\"other\",\"context_window\":5},{\"id\":\"m\",\"context_window\":131072}]}", 131072 },
        .{ "{\"models\":[{\"slug\":\"m\",\"context_window\":400000}]}", 400000 },
        .{ "{\"data\":[{\"id\":\"m\",\"capabilities\":{\"limits\":{\"max_context_window_tokens\":128000}}}]}", 128000 },
        .{ "{\"data\":[{\"id\":\"models/m\",\"max_input_tokens\":200000}]}", 200000 },
        .{ "{\"data\":[{\"id\":\"m\",\"limit\":{\"context\":1000000,\"input\":922000,\"output\":128000}}]}", 1000000 },
        .{ "{\"data\":[{\"id\":\"m\",\"context_length\":null}]}", null },
        .{ "{\"data\":[\"m\",{\"id\":\"m\"}]}", null },
        .{ "[]", null },
    }) |case| {
        const value = try std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), case[0], .{});
        try std.testing.expectEqual(case[1], contextWindow(value, "m"));
    }
}

pub fn getString(v: std.json.Value, key: []const u8) ?[]const u8 {
    if (v != .object) return null;
    const found = v.object.get(key) orelse return null;
    return if (found == .string) found.string else null;
}

fn getInt(v: std.json.Value, key: []const u8) ?i64 {
    if (v != .object) return null;
    return switch (v.object.get(key) orelse return null) {
        .integer => |i| i,
        .float => |f| @intFromFloat(f),
        else => null,
    };
}

fn errorText(v: std.json.Value) ?[]const u8 {
    if (getString(v, "error_description")) |s| return s;
    if (v == .object) if (v.object.get("error")) |e| switch (e) {
        .string => |s| return s,
        .object => if (getString(e, "message")) |s| return s,
        else => {},
    };
    return getString(v, "message");
}

test "authorization input in every shape" {
    var buf1 = "http://localhost:1455/auth/callback?code=a%2Fb&state=xy".*;
    const url = parseAuthorization(&buf1);
    try std.testing.expectEqualStrings("a/b", url.code.?);
    try std.testing.expectEqualStrings("xy", url.state.?);
    const hash = parseAuthorization(" code#state ");
    try std.testing.expectEqualStrings("state", hash.state.?);
    try std.testing.expectEqualStrings("bare", parseAuthorization("bare").code.?);
}

test "catalog ids are unique and complete" {
    try std.testing.expectEqual(42, catalog.len);
    for (catalog, 0..) |d, i| {
        try std.testing.expect(d.id.len > 0 and d.name.len > 0);
        if (d.kind != .copilot and d.kind != .muse_code and d.kind != .antigravity and d.kind != .mistral_vibe) try std.testing.expect(d.base_url.len > 0);
        if (d.kind == .api_key or d.kind == .openrouter) {
            const url = d.setup_url orelse return error.MissingSetupUrl;
            try std.testing.expect(std.mem.startsWith(u8, url, "https://"));
        }
        // Bare startup can't strand a hosted provider without a model.
        // Local servers have no universal installed model to default to.
        if (d.kind == .local) try std.testing.expect(d.default_model == null) else try std.testing.expect(d.default_model.?.len > 0);
        if (d.kind == .api_key or d.kind == .openrouter) try std.testing.expect(d.env_key.?.len > 0);
        for (catalog[i + 1 ..]) |other| {
            try std.testing.expect(!std.mem.eql(u8, d.id, other.id));
            if (d.env_key) |key| if (other.env_key) |other_key|
                try std.testing.expect(!std.mem.eql(u8, key, other_key));
        }
    }
}

fn testAuth(arena: Allocator, env: *const std.process.Environ.Map) Auth {
    return .{
        .gpa = arena,
        .arena = arena,
        .io = std.testing.io,
        .env = env,
        .client = .{ .allocator = arena, .io = std.testing.io },
        .store = .{ .path = "/tmp/sairen-test/auth.json" },
    };
}

test "every catalog provider resolves credentials, model and endpoints" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var env = std.process.Environ.Map.init(alloc);
    var a = testAuth(alloc, &env);
    defer a.deinit();

    for (&catalog) |*d| {
        if (d.env_key) |key| try env.put(key, "token");
        switch (d.kind) {
            .claude => try a.store.put(alloc, d.id, .{ .type = "oauth", .access = "token" }),
            .chatgpt => try a.store.put(alloc, d.id, .{ .type = "oauth", .access = "token", .account_id = "acct-1" }),
            .copilot => try a.store.put(alloc, d.id, .{
                .type = "oauth",
                .access = "tid=1;proxy-ep=proxy.individual.githubcopilot.com",
                .refresh = "gh",
            }),
            .local => try a.store.put(alloc, d.id, .{ .key = "token", .model = "local-model" }),
            .openrouter, .api_key, .muse_code, .antigravity, .mistral_vibe => {},
        }
        const cfg = try a.resolveDefinition(d, null, null);
        try std.testing.expectEqualStrings(d.id, cfg.id);
        try std.testing.expectEqualStrings(d.default_model orelse "local-model", cfg.model);
        if (d.kind == .muse_code or d.kind == .antigravity or d.kind == .mistral_vibe) continue; // None has an endpoint.
        try std.testing.expect(std.mem.endsWith(u8, cfg.endpoint, if (d.kind == .chatgpt) "/codex/responses" else switch (d.protocol) {
            .chat => "/chat/completions",
            .anthropic => "/messages",
            .responses => "/responses",
        }));
        try std.testing.expect(std.mem.endsWith(u8, cfg.models_url, if (d.kind == .chatgpt) "/codex/models?client_version=1.0.0" else "/models"));
        const wanted = if (d.protocol == .anthropic and d.kind == .api_key) "x-api-key" else "Authorization";
        var found = false;
        for (cfg.headers) |header| if (std.mem.eql(u8, header.name, wanted)) {
            found = true;
            if (d.kind != .copilot)
                try std.testing.expectEqualStrings(if (d.protocol == .anthropic and d.kind == .api_key) "token" else "Bearer token", header.value);
        };
        try std.testing.expect(found);
    }

    // A key stays optional for a local server.
    a.store.get("ollama").?.* = .{ .type = "local", .model = "local-model" };
    const local = try a.resolveDefinition(find("ollama").?, null, null);
    try std.testing.expectEqual(0, local.headers.len);

    const xai = find("xai").?;
    try std.testing.expectEqualStrings("x-grok-conv-id", (try a.resolveDefinition(xai, null, null)).session_header.?);
    try std.testing.expect((try a.resolveDefinition(xai, null, "https://proxy.invalid")).session_header == null);
    try env.put("SAIREN_PROMPT_CACHE_KEY", "0");
    try std.testing.expect((try a.resolveDefinition(xai, null, null)).session_header == null);

    // Go is the one provider that has to be told which conversation a
    // request belongs to, and it identifies sairen rather than a
    // generic HTTP library, as its terms ask.
    const go = try a.resolveDefinition(find("opencode-go").?, null, null);
    try std.testing.expectEqualStrings("https://opencode.ai/inference/go/openai/v1/chat/completions", go.endpoint);
    try std.testing.expectEqualStrings("https://opencode.ai/inference/go/openai/v1/models", go.models_url);
    try std.testing.expectEqualStrings("x-opencode-session", go.session_header.?);
    try std.testing.expectEqualStrings("cinnamon", go.user_agent);
    try std.testing.expect(go.session == null);
    for (&catalog) |*d| if (!std.mem.eql(u8, d.id, "opencode-go"))
        try std.testing.expect(d.session_header == null);
}

test "every provider answers for its modes, and switching leaves nothing behind" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var env = std.process.Environ.Map.init(alloc);
    var a = testAuth(alloc, &env);
    defer a.deinit();
    try std.testing.expectEqual(catalog.len, modes.table.len);
    for (&catalog) |*d| try std.testing.expect(modes.row(d.id) != null);

    try a.store.put(alloc, "claude", .{ .type = "oauth", .access = "token" });
    const base = try a.resolve(.{ .provider = "claude", .model = "claude-opus-5" });
    const fast = try a.withMode(base, .{ .named = "fast" });
    for (fast.headers) |h| {
        if (std.mem.eql(u8, h.name, "anthropic-beta"))
            try std.testing.expectEqualStrings("claude-code-20250219,oauth-2025-04-20,fast-mode-2026-02-01", h.value);
    }
    const back = try a.withMode(fast, .none);
    try std.testing.expectEqualStrings("", back.mode_fields);
    try std.testing.expectEqual(base.headers.ptr, back.headers.ptr);

    try env.put("MOONSHOT_API_KEY", "token");
    try env.put("SAIREN_MODE", "fast");
    const variant = try a.resolve(.{ .provider = "moonshot" });
    try std.testing.expectEqualStrings("kimi-k3.1-pro-highspeed", variant.model);
    try std.testing.expectEqualStrings("kimi-k3.1-pro", variant.chosenModel());
    try std.testing.expectEqualStrings("kimi-k3.1-pro", (try a.withMode(variant, .none)).model);
    try std.testing.expectError(error.Auth, a.resolve(.{ .provider = "moonshot", .mode = .{ .named = "spot" } }));
    try std.testing.expect(a.mode_rejected);
}

test "a fresh Astra launch requests standard but reload preserves pinned none" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var env = std.process.Environ.Map.init(alloc);
    var a = testAuth(alloc, &env);
    defer a.deinit();
    try a.store.put(alloc, "chatgpt", .{ .type = "oauth", .access = "token", .account_id = "acct" });
    const fresh = try a.resolve(.{ .provider = "chatgpt", .model = "gpt-6.3-astra" });
    const pin = @import("../ui/reload.zig").pin;
    try std.testing.expectEqualStrings(",\"service_tier\":\"default\"", (try a.resolve(pin(&fresh))).mode_fields);
    // Older sessions also pinned none when the user had made no choice.
    const previous = try a.withMode(fresh, .none);
    try std.testing.expectEqualStrings("", (try a.resolve(pin(&previous))).mode_fields);
}

test "every provider answers for its thinking, and a level in a gap is refused" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var env = std.process.Environ.Map.init(alloc);
    var a = testAuth(alloc, &env);
    defer a.deinit();
    try std.testing.expectEqual(catalog.len, thinking.table.len);
    for (&catalog, &thinking.table) |*d, *r| try std.testing.expectEqualStrings(d.id, r.id);

    try a.store.put(alloc, "claude", .{ .type = "oauth", .access = "token" });
    const base = try a.resolve(.{ .provider = "claude", .model = "claude-sonnet-4-6" });
    try std.testing.expectEqual(thinking.Level.auto, base.thinking);
    try std.testing.expectEqualStrings("", base.thinking_fields);
    const deep = try a.withThinking(base, .max);
    try std.testing.expect(std.mem.find(u8, deep.thinking_fields, "\"effort\":\"max\"") != null);
    // A mode switch doesn't lose the level, and auto clears it cleanly.
    try std.testing.expectEqual(thinking.Level.max, (try a.withMode(deep, .none)).thinking);
    try std.testing.expectEqualStrings("", (try a.withThinking(deep, .auto)).thinking_fields);
    try std.testing.expectError(error.Auth, a.withThinking(base, .xhigh));
    try std.testing.expect(a.thinking_rejected);
    try std.testing.expect(std.mem.find(u8, a.message, "auto, off, low, medium, high, max") != null);
    // Published levels change the cycle without unchoosing a level.
    const published = try a.withPublishedLevels(deep, &.{ .low, .high });
    try std.testing.expectEqual(thinking.Level.max, published.thinking);
    try std.testing.expectEqual(@as(usize, 2), published.thinkingLevels().len);
    try env.put("SAIREN_THINKING", "sideways");
    try std.testing.expectError(error.Auth, a.resolve(.{ .provider = "claude" }));
}

test "NVIDIA model precedence" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var env = std.process.Environ.Map.init(alloc);
    var a = testAuth(alloc, &env);
    defer a.deinit();
    try a.store.put(alloc, "nvidia", .{ .key = "token" });

    try std.testing.expectEqualStrings("qwen/qwen4-35b-a3b", (try a.resolve(.{})).model);
    a.store.get("nvidia").?.model = "saved-model";
    try std.testing.expectEqualStrings("saved-model", (try a.resolve(.{})).model);
    try env.put("SAIREN_MODEL", "env-model");
    try std.testing.expectEqualStrings("env-model", (try a.resolve(.{})).model);
    try std.testing.expectEqualStrings("explicit-model", (try a.resolve(.{ .model = "explicit-model" })).model);
}

test "jwt account id and copilot base" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const payload = try base64Url(arena.allocator(), "{\"https://api.openai.com/auth\":{\"chatgpt_account_id\":\"acct-1\"}}");
    const token = try std.fmt.allocPrint(arena.allocator(), "x.{s}.y", .{payload});
    try std.testing.expectEqualStrings("acct-1", jwtAccount(arena.allocator(), token).?);
    try std.testing.expectEqualStrings("https://api.individual.githubcopilot.com", try copilotBase(arena.allocator(), "tid=1;proxy-ep=proxy.individual.githubcopilot.com;exp=2"));
}

fn unixNow(io: Io) i64 {
    return @intCast(@divTrunc(Io.Clock.real.now(io).nanoseconds, std.time.ns_per_s));
}

test "a process waiting on the store lock reuses the refreshed token" {
    if (platform.is_windows) return error.SkipZigTest; // uses flock
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var env = std.process.Environ.Map.init(alloc);
    var a = testAuth(alloc, &env);
    defer a.deinit();
    const dir = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    a.store.path = try std.fmt.allocPrint(alloc, "{s}/auth.json", .{dir});
    try a.store.put(alloc, "claude", .{
        .type = "oauth",
        .access = "old",
        .refresh = "spendable-once",
        .expires = 1,
    });

    // Another process holds the lock while it does what a refresh would do:
    // replace the expired credential, then release. This process must wait
    // for it and reuse that token rather than present the same refresh
    // token to Claude itself, which would fail here on the network.
    const script = try std.fmt.allocPrint(alloc, "touch {s}/ready; sleep 0.3; printf '%s' '{{\"default\":\"claude\",\"providers\":{{\"claude\":{{\"type\":\"oauth\",\"access\":\"new\",\"refresh\":\"next\",\"expires\":{d}}}}}}}' > {s}/auth.json", .{ dir, a.now() + 3600, dir });
    const lock_path = try std.fmt.allocPrint(alloc, "{s}/auth.json.lock", .{dir});
    var child = try std.process.spawn(std.testing.io, .{
        .argv = &.{ "flock", lock_path, "bash", "-c", script },
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer _ = child.wait(std.testing.io) catch unreachable;
    while (true) {
        Io.Dir.cwd().access(std.testing.io, try std.fmt.allocPrint(alloc, "{s}/ready", .{dir}), .{}) catch {
            try std.testing.io.sleep(.fromMilliseconds(5), .real);
            continue;
        };
        break;
    }

    const start = Io.Clock.awake.now(std.testing.io).nanoseconds;
    const cfg = try a.resolveDefinition(find("claude").?, null, null);
    const elapsed_ms = @divTrunc(Io.Clock.awake.now(std.testing.io).nanoseconds - start, std.time.ns_per_ms);
    try std.testing.expect(elapsed_ms >= 150);
    try std.testing.expectEqualStrings("new", a.store.get("claude").?.access.?);
    var bearer = false;
    for (cfg.headers) |h| if (std.mem.eql(u8, h.name, "Authorization")) {
        bearer = std.mem.eql(u8, h.value, "Bearer new");
    };
    try std.testing.expect(bearer);
}

test "a deferred renewal resolves at once and says the token is stale" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var env = std.process.Environ.Map.init(alloc);
    var a = testAuth(alloc, &env);
    defer a.deinit();
    a.defer_renewal = true;
    try a.store.put(alloc, "claude", .{ .type = "oauth", .access = "old", .refresh = "r", .expires = 1 });
    try std.testing.expectEqualStrings("claude", (try a.resolve(.{})).id);
    try std.testing.expect(a.stale);
    // No refresh token either: the lock is what waits, so this defers too.
    a.store.get("claude").?.refresh = null;
    _ = try a.resolve(.{});
    try std.testing.expect(a.stale);
    a.store.get("claude").?.expires = 0;
    _ = try a.resolve(.{});
    try std.testing.expect(!a.stale);
}

test "loopback callback receives code and state" {
    if (platform.is_windows) return error.SkipZigTest; // uses Winsock accept + curl
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var server = try Callback.listen(std.testing.io, 0, "/callback");
    defer server.close(std.testing.io);
    const url = try std.fmt.allocPrint(arena.allocator(), "http://127.0.0.1:{d}/callback?code=abc%2F1&state=xy", .{server.port});
    var child = try std.process.spawn(std.testing.io, .{ .argv = &.{ "curl", "-s", url }, .stdout = .ignore, .stderr = .ignore });
    const params = try server.wait(std.testing.io, arena.allocator());
    _ = try child.wait(std.testing.io);
    try std.testing.expectEqualStrings("abc/1", params.code);
    try std.testing.expectEqualStrings("xy", params.state.?);
}

test "copilot inference uses the identity its token was issued to" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var env = std.process.Environ.Map.init(arena.allocator());
    var a = testAuth(arena.allocator(), &env);
    defer a.deinit();
    try a.store.put(arena.allocator(), "copilot", .{
        .type = "oauth",
        .access = "tid=1;proxy-ep=proxy.individual.githubcopilot.com",
        .refresh = "gh",
        .expires = 0,
    });
    const cfg = try a.resolveDefinition(find("copilot").?, null, null);
    try std.testing.expectEqualStrings(copilot_user_agent, cfg.user_agent);
    try std.testing.expectEqualStrings("https://api.individual.githubcopilot.com/chat/completions", cfg.endpoint);
    var editor = false;
    for (cfg.headers) |h| if (std.mem.eql(u8, h.name, "Copilot-Integration-Id")) {
        editor = true;
    };
    try std.testing.expect(editor);
}
