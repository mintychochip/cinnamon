//! Unified web search tool (`m.web_search`), modeled after omp's web search
//! provider chain.
//!
//! Resolves the first available provider across configured API keys, sairen's
//! stored credentials (reusing `auth.Auth` so OAuth refresh stays locked and
//! shared), and a credential-free DuckDuckGo HTML fallback. Parses Google-style
//! query directives (`site:`, `-site:`, `inurl:`, `intitle:`, `filetype:`,
//! `after:`, `before:`), maps them natively where a provider supports them, and
//! applies a lenient post-filter so a constraint that matches nothing is
//! relaxed and noted instead of erasing every result.

const std = @import("std");
const platform = @import("platform");
const posix = platform.posix;
const linux = @import("platform").linux;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const http = std.http;
const auth = @import("../provider/auth.zig");
const json = @import("../core/json.zig");
const sse = @import("../provider/sse.zig");
const tools = @import("tools.zig");
const change = @import("change.zig");
const Trace = @import("../core/trace.zig");
const Tokens = @import("../core/usage.zig").Tokens;
const spending = @import("../core/spending.zig");

pub const default_limit: usize = 10;
pub const max_limit: usize = 20;
pub const default_llm_timeout_ms: u32 = 60_000;
pub const default_api_timeout_ms: u32 = 20_000;

pub fn defaultTimeoutMs(id: ProviderId) u32 {
    return switch (id) {
        .perplexity, .anthropic, .codex, .xai => default_llm_timeout_ms,
        .exa, .tavily, .brave, .searxng, .duckduckgo => default_api_timeout_ms,
    };
}
const max_response_bytes: usize = 2 * 1024 * 1024;
const max_snippet_bytes: usize = 240;
const max_output_bytes: usize = tools.max_bytes - 512;

pub const ProviderId = enum {
    perplexity,
    anthropic,
    codex,
    xai,
    exa,
    tavily,
    brave,
    searxng,
    duckduckgo,

    pub fn label(id: ProviderId) []const u8 {
        return switch (id) {
            .perplexity => "Perplexity",
            .anthropic => "Anthropic",
            .codex => "OpenAI",
            .xai => "xAI",
            .exa => "Exa",
            .tavily => "Tavily",
            .brave => "Brave",
            .searxng => "SearXNG",
            .duckduckgo => "DuckDuckGo",
        };
    }

    pub fn parse(text: []const u8) ?ProviderId {
        if (std.mem.eql(u8, text, "openai") or std.mem.eql(u8, text, "chatgpt")) return .codex;
        if (std.mem.eql(u8, text, "claude")) return .anthropic;
        if (std.mem.eql(u8, text, "ddg")) return .duckduckgo;
        return std.meta.stringToEnum(ProviderId, text);
    }
};

pub const auto_order = [_]ProviderId{
    .perplexity,
    .anthropic,
    .codex,
    .xai,
    .exa,
    .tavily,
    .brave,
    .searxng,
    .duckduckgo,
};

pub const Recency = enum {
    day,
    week,
    month,
    year,

    pub fn parse(text: []const u8) ?Recency {
        return std.meta.stringToEnum(Recency, text);
    }
};

pub const Options = struct {
    query: []const u8,
    provider: ?ProviderId = null,
    /// True when `--provider` (including `--provider auto`) was passed explicitly,
    /// so `SAIREN_WEB_SEARCH_PROVIDER` doesn't override `--provider auto`.
    provider_set: bool = false,
    limit: usize = default_limit,
    recency: ?Recency = null,
};

pub const Source = struct {
    title: []const u8,
    url: []const u8,
    snippet: ?[]const u8 = null,
    published_date: ?[]const u8 = null,
};

pub const Citation = struct {
    title: []const u8,
    url: []const u8,
    cited_text: ?[]const u8 = null,
};

pub const Response = struct {
    provider: ProviderId,
    answer: ?[]const u8 = null,
    sources: []const Source = &.{},
    citations: []const Citation = &.{},
    search_queries: []const []const u8 = &.{},
    related_questions: []const []const u8 = &.{},
    model: ?[]const u8 = null,
    tokens: Tokens = .{},
};

pub const Endpoints = struct {
    perplexity: []const u8 = "https://api.perplexity.ai/chat/completions",
    anthropic: []const u8 = "https://api.anthropic.com/v1/messages",
    codex: []const u8 = "https://chatgpt.com/backend-api/codex/responses",
    xai: []const u8 = "https://api.x.ai/v1/responses",
    exa: []const u8 = "https://api.exa.ai/search",
    exa_mcp: []const u8 = "https://mcp.exa.ai/mcp",
    tavily: []const u8 = "https://api.tavily.com/search",
    brave: []const u8 = "https://api.search.brave.com/res/v1/web/search",
    duckduckgo: []const u8 = "https://html.duckduckgo.com/html/",
};

pub const Env = struct {
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    auth: *auth.Auth,
    endpoints: Endpoints = .{},
    /// Optional per-attempt override (used by tests); null picks
    /// `defaultTimeoutMs(provider)` (60s LLM-backed, 20s direct API/scraper).
    timeout_ms: ?u32 = null,
    record_usage: bool = false,
    /// Tell the transcript what was found, over the script's progress pipe.
    report: bool = false,
};

const SearchError = error{ OutOfMemory, Search, WriteFailed };

const Failure = struct {
    provider: ProviderId,
    message: []const u8,
    status: ?u16 = null,
};

const Context = struct {
    e: *const Env,
    last_error: []const u8 = "",
    last_status: ?u16 = null,
    /// What a model used before its search failed.
    spent: Tokens = .{},

    fn fail(c: *Context, status: ?u16, comptime fmt: []const u8, args: anytype) error{ Search, OutOfMemory } {
        c.last_status = status;
        c.last_error = try std.fmt.allocPrint(c.e.arena, fmt, args);
        return error.Search;
    }

    fn httpStatusError(c: *Context, provider: ProviderId, status: u16, body: []const u8) error{ Search, OutOfMemory } {
        if (status == 401 or status == 403) {
            return c.fail(status, "{s} authorization failed ({d}). Check API key or sign-in.", .{ provider.label(), status });
        }
        if (status == 429) {
            return c.fail(status, "{s} rate limit reached (429).", .{provider.label()});
        }
        if (provider == .anthropic and status == 404) {
            return c.fail(status, "Anthropic web search returned 404 (model or endpoint not found).", .{});
        }
        const detail = extractErrorMessage(c.e.arena, body);
        return c.fail(status, "{s} API error ({d}): {s}", .{ provider.label(), status, truncateBytes(detail, 240) });
    }
};

// --- CLI parsing & entrypoint ----------------------------------------------

pub const usage_text = "m.web_search [--provider P] [--limit N] [--recency day|week|month|year] QUERY...";

pub fn parseArgs(arena: Allocator, args: []const []const u8) error{OutOfMemory}!union(enum) {
    ok: Options,
    err: []const u8,
} {
    var opts: Options = .{ .query = "" };
    var terms: std.ArrayList([]const u8) = .empty;
    var only_query = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (!only_query and std.mem.eql(u8, arg, "--")) {
            only_query = true;
            continue;
        }
        if (!only_query and (std.mem.eql(u8, arg, "-p") or std.mem.eql(u8, arg, "--provider"))) {
            i += 1;
            if (i >= args.len) return .{ .err = "error: --provider needs a value (auto, perplexity, anthropic, codex, xai, exa, tavily, brave, searxng, duckduckgo)" };
            const value = args[i];
            if (std.mem.eql(u8, value, "auto")) {
                opts.provider = null;
                opts.provider_set = true;
            } else {
                opts.provider = ProviderId.parse(value) orelse
                    return .{ .err = try std.fmt.allocPrint(arena, "error: unknown web search provider \"{s}\"; use auto, perplexity, anthropic, codex, xai, exa, tavily, brave, searxng, or duckduckgo", .{value}) };
                opts.provider_set = true;
            }
            continue;
        }
        if (!only_query and (std.mem.eql(u8, arg, "-n") or std.mem.eql(u8, arg, "--limit"))) {
            i += 1;
            if (i >= args.len) return .{ .err = "error: --limit needs an integer between 1 and 20" };
            const n = std.fmt.parseInt(usize, args[i], 10) catch
                return .{ .err = try std.fmt.allocPrint(arena, "error: invalid --limit \"{s}\"; expected 1..{d}", .{ args[i], max_limit }) };
            if (n == 0) return .{ .err = "error: --limit must be at least 1" };
            opts.limit = @min(n, max_limit);
            continue;
        }
        if (!only_query and (std.mem.eql(u8, arg, "-r") or std.mem.eql(u8, arg, "--recency"))) {
            i += 1;
            if (i >= args.len) return .{ .err = "error: --recency needs day, week, month, or year" };
            opts.recency = Recency.parse(args[i]) orelse
                return .{ .err = try std.fmt.allocPrint(arena, "error: invalid --recency \"{s}\"; use day, week, month, or year", .{args[i]}) };
            continue;
        }
        if (!only_query and (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help"))) {
            return .{ .err = try std.fmt.allocPrint(arena, "usage: {s}", .{usage_text}) };
        }
        if (!only_query and arg.len > 1 and arg[0] == '-' and !std.mem.eql(u8, arg, "-")) {
            // Allow leading negative search terms like -site:example.com or -term
            // without requiring `--`, while rejecting flag-like `--foo`.
            if (std.mem.startsWith(u8, arg, "--")) {
                return .{ .err = try std.fmt.allocPrint(arena, "error: unknown option \"{s}\"; usage: {s}", .{ arg, usage_text }) };
            }
        }
        try terms.append(arena, arg);
    }
    if (terms.items.len == 0) {
        return .{ .err = try std.fmt.allocPrint(arena, "error: usage: {s}", .{usage_text}) };
    }
    const query = try std.mem.join(arena, " ", terms.items);
    if (std.mem.trim(u8, query, " \t\r\n").len == 0) {
        return .{ .err = "error: search query is empty" };
    }
    opts.query = query;
    return .{ .ok = opts };
}

pub fn resolveCliOptions(arena: Allocator, env: *const std.process.Environ.Map, args: []const []const u8) error{OutOfMemory}!union(enum) {
    ok: Options,
    err: []const u8,
} {
    var opts = switch (try parseArgs(arena, args)) {
        .ok => |o| o,
        .err => |msg| return .{ .err = msg },
    };
    if (!opts.provider_set) {
        if (env.get("SAIREN_WEB_SEARCH_PROVIDER")) |p| {
            const trimmed = std.mem.trim(u8, p, " \t\r\n");
            if (trimmed.len > 0 and !std.mem.eql(u8, trimmed, "auto")) {
                opts.provider = ProviderId.parse(trimmed) orelse
                    return .{ .err = try std.fmt.allocPrint(arena, "error: unknown SAIREN_WEB_SEARCH_PROVIDER \"{s}\"", .{trimmed}) };
            }
        }
    }
    return .{ .ok = opts };
}

pub fn runCli(gpa: Allocator, arena: Allocator, io: Io, env: *const std.process.Environ.Map, args: []const []const u8) error{OutOfMemory}!tools.Result {
    const opts = switch (try resolveCliOptions(arena, env, args)) {
        .ok => |o| o,
        .err => |msg| return .{ .ok = false, .text = msg },
    };
    var a = auth.Auth.init(gpa, arena, io, env) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidAuthFile => return tools.failure(arena, "credential file isn't valid JSON; fix or remove it", .{}),
        else => return tools.failure(arena, "auth init failed: {t}", .{err}),
    };
    defer a.deinit();
    if (spending.Budget.init(gpa, io, env, .{}, false)) |found| {
        var budget = found;
        defer budget.deinit();
        if (budget.refusal(null)) |why| return tools.failure(arena, "{s}", .{why});
    }

    const search_env: Env = .{
        .gpa = gpa,
        .arena = arena,
        .io = io,
        .env = env,
        .auth = &a,
        .record_usage = true,
        .report = true,
    };
    return run(&search_env, opts);
}

pub fn run(e: *const Env, opts: Options) error{OutOfMemory}!tools.Result {
    const parsed = try parseQuery(e.arena, opts.query);
    var failures: std.ArrayList(Failure) = .empty;
    var available_count: usize = 0;

    var order_buf: [auto_order.len]ProviderId = undefined;
    const candidates: []const ProviderId = if (opts.provider) |forced| blk: {
        order_buf[0] = forced;
        break :blk order_buf[0..1];
    } else &auto_order;
    const explicit = opts.provider != null;

    for (candidates) |id| {
        const available = isAvailable(e, id, explicit);
        if (!available) {
            if (explicit) {
                return tools.failure(e.arena, "{s} web search is unavailable. {s}", .{ id.label(), missingCredMessage(id) });
            }
            continue;
        }
        available_count += 1;
        var ctx: Context = .{ .e = e };
        const resp = dispatch(&ctx, id, opts, &parsed, explicit) catch |err| switch (err) {
            error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
            error.Search => {
                if (e.record_usage and hasUsage(ctx.spent)) spending.recordSearch(e.gpa, e.io, e.env, ctx.spent);
                try failures.append(e.arena, .{ .provider = id, .message = ctx.last_error, .status = ctx.last_status });
                continue;
            },
        };
        if (e.record_usage and hasUsage(resp.tokens)) {
            recordUsage(e, id, resp.model, resp.tokens);
        }

        const filtered = try applyConstraints(e.arena, resp.sources, &parsed);
        var final_resp = resp;
        final_resp.sources = filtered.sources;

        if (!hasRenderableContent(&final_resp)) {
            try failures.append(e.arena, .{
                .provider = id,
                .message = try std.fmt.allocPrint(e.arena, "{s} returned no renderable search content.", .{id.label()}),
                .status = 204,
            });
            continue;
        }

        if (e.report) change.sendLine(e.arena, try encodeReport(e.arena, opts.query, final_resp.sources));
        return .{
            .ok = true,
            .text = try formatForLlm(e.arena, &final_resp, filtered.dropped),
        };
    }

    if (available_count == 0 and failures.items.len == 0) {
        return tools.failure(e.arena, "no web search provider configured", .{});
    }
    if (failures.items.len == 1) {
        return .{ .ok = false, .text = try std.fmt.allocPrint(e.arena, "error: {s}", .{failures.items[0].message}) };
    }
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(e.arena, "error: all web search providers failed: ");
    for (failures.items, 0..) |f, i| {
        if (i > 0) try out.appendSlice(e.arena, "; ");
        try out.print(e.arena, "{s}: {s}", .{ @tagName(f.provider), f.message });
    }
    return .{ .ok = false, .text = out.items };
}

/// Sources a search row has room to list.
pub const max_reported = 5;

/// `web`, pid, how many sources, the query, then a title and URL for each
/// of the first few. The limits keep the line inside one 4096-byte write.
/// It goes to whoever is watching, so a search still shows its results
/// when the script pipes or captures the text.
fn encodeReport(arena: Allocator, query: []const u8, sources: []const Source) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "web\t{d}\t{d}\t", .{ linux.getpid(), sources.len });
    try appendReportField(&out, arena, query, 300);
    for (sources[0..@min(sources.len, max_reported)]) |source| {
        try out.append(arena, '\t');
        try appendReportField(&out, arena, source.title, 160);
        try out.append(arena, '\t');
        // Half a URL opens the wrong page, so a huge one leaves its site.
        const url = source.url;
        const site = if (std.mem.find(u8, url, "://")) |at| std.mem.findAnyPos(u8, url, at + 3, "/?#") orelse url.len else 0;
        try appendReportField(&out, arena, if (url.len <= 500) url else url[0..site], 500);
    }
    return out.items;
}

fn appendReportField(out: *std.ArrayList(u8), arena: Allocator, text: []const u8, limit: usize) error{OutOfMemory}!void {
    const start = out.items.len;
    var words = std.mem.tokenizeAny(u8, text, " \t\r\n");
    while (words.next()) |word| {
        if (out.items.len > start) try out.append(arena, ' ');
        try out.appendSlice(arena, word);
        if (out.items.len - start > limit) break;
    }
    if (out.items.len - start <= limit) return;
    var end = start + limit - "…".len;
    while (end > start and out.items[end] & 0xC0 == 0x80) end -= 1;
    out.shrinkRetainingCapacity(end);
    try out.appendSlice(arena, "…");
}

test "a search report fits one pipe write" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var long: std.ArrayList(u8) = .empty;
    for (0..400) |_| try long.appendSlice(a, "é");
    const path: [600]u8 = @splat('x');
    const huge: Source = .{
        .title = try std.mem.concat(a, u8, &.{ "a\tb\n", long.items }),
        .url = try std.mem.concat(a, u8, &.{ "https://example.com/", &path }),
    };
    const sources: [9]Source = @splat(huge);
    const line = try encodeReport(a, long.items, &sources);
    try std.testing.expect(line.len < 4096);
    try std.testing.expect(std.unicode.utf8ValidateSlice(line));
    try std.testing.expectEqual(3 + 2 * max_reported, std.mem.countScalar(u8, line, '\t'));
    try std.testing.expect(std.mem.endsWith(u8, line, "\thttps://example.com"));
    try std.testing.expect(std.mem.find(u8, line, "\t9\t") != null);
}

fn hasUsage(t: Tokens) bool {
    return t.input != null or t.output != null or t.total != null;
}

fn recordUsage(e: *const Env, id: ProviderId, model: ?[]const u8, tokens: Tokens) void {
    spending.recordSearch(e.gpa, e.io, e.env, tokens);
    var trace = Trace.init(e.io, e.env, true) orelse return;
    defer trace.deinit(e.io);
    const dummy_cfg: auth.Config = .{
        .id = @tagName(id),
        .protocol = .chat,
        .base_url = "",
        .endpoint = "",
        .models_url = "",
        .model = model orelse @tagName(id),
        .headers = &.{},
    };
    trace.recordUsage(e.arena, e.io, &dummy_cfg, tokens, null) catch {};
}

fn hasRenderableContent(r: *const Response) bool {
    if (r.answer) |a| if (std.mem.trim(u8, a, " \t\r\n").len > 0) return true;
    return r.sources.len > 0;
}

fn isAvailable(e: *const Env, id: ProviderId, explicit: bool) bool {
    return switch (id) {
        .perplexity => envNonEmpty(e.env, "PERPLEXITY_API_KEY") != null,
        .anthropic => envNonEmpty(e.env, "ANTHROPIC_SEARCH_API_KEY") != null or
            hasStoredAuth(e.auth, "claude") or
            hasStoredAuth(e.auth, "anthropic") or
            envNonEmpty(e.env, "ANTHROPIC_API_KEY") != null,
        .codex => hasStoredAuth(e.auth, "chatgpt"),
        .xai => hasStoredAuth(e.auth, "xai") or envNonEmpty(e.env, "XAI_API_KEY") != null,
        .exa => explicit or envNonEmpty(e.env, "EXA_API_KEY") != null,
        .tavily => envNonEmpty(e.env, "TAVILY_API_KEY") != null,
        .brave => envNonEmpty(e.env, "BRAVE_API_KEY") != null,
        .searxng => envNonEmpty(e.env, "SEARXNG_ENDPOINT") != null,
        .duckduckgo => true,
    };
}

fn missingCredMessage(id: ProviderId) []const u8 {
    return switch (id) {
        .perplexity => "Set PERPLEXITY_API_KEY.",
        .anthropic => "Sign in with `srn login claude`, or set ANTHROPIC_SEARCH_API_KEY / ANTHROPIC_API_KEY.",
        .codex => "Sign in with `srn login chatgpt`.",
        .xai => "Set XAI_API_KEY or run `srn login xai`.",
        .exa => "Set EXA_API_KEY.",
        .tavily => "Set TAVILY_API_KEY.",
        .brave => "Set BRAVE_API_KEY.",
        .searxng => "Set SEARXNG_ENDPOINT.",
        .duckduckgo => "",
    };
}

fn hasStoredAuth(a: *auth.Auth, id: []const u8) bool {
    const c = a.store.get(id) orelse return false;
    if (std.mem.eql(u8, c.type, "oauth")) return c.access != null or c.refresh != null;
    return c.key != null;
}

fn envNonEmpty(env: *const std.process.Environ.Map, key: []const u8) ?[]const u8 {
    const v = env.get(key) orelse return null;
    const t = std.mem.trim(u8, v, " \t\r\n");
    return if (t.len > 0) t else null;
}

fn dispatch(ctx: *Context, id: ProviderId, opts: Options, parsed: *const ParsedQuery, explicit: bool) SearchError!Response {
    return switch (id) {
        .perplexity => searchPerplexity(ctx, opts, parsed),
        .anthropic => searchAnthropic(ctx, opts, parsed),
        .codex => searchCodex(ctx, opts),
        .xai => searchXai(ctx, opts, parsed),
        .exa => if (envNonEmpty(ctx.e.env, "EXA_API_KEY")) |key|
            searchExaApi(ctx, key, opts, parsed)
        else if (explicit)
            searchExaMcp(ctx, opts)
        else
            ctx.fail(null, "EXA_API_KEY not set.", .{}),
        .tavily => searchTavily(ctx, opts, parsed),
        .brave => searchBrave(ctx, opts, parsed),
        .searxng => searchSearxng(ctx, opts, parsed),
        .duckduckgo => searchDuckDuckGo(ctx, opts, parsed),
    };
}

// --- Query directive parsing & lenient post-filtering -----------------------

pub const ParsedQuery = struct {
    raw: []const u8,
    /// Query text with natively-mapped directives stripped.
    text: []const u8,
    sites: []const []const u8 = &.{},
    excluded_sites: []const []const u8 = &.{},
    in_url: []const []const u8 = &.{},
    excluded_in_url: []const []const u8 = &.{},
    in_title: []const []const u8 = &.{},
    excluded_in_title: []const []const u8 = &.{},
    filetypes: []const []const u8 = &.{},
    after: ?[]const u8 = null,
    before: ?[]const u8 = null,
    has_directives: bool = false,
    has_constraints: bool = false,
};

pub fn parseQuery(arena: Allocator, raw: []const u8) error{OutOfMemory}!ParsedQuery {
    var sites: std.ArrayList([]const u8) = .empty;
    var excluded_sites: std.ArrayList([]const u8) = .empty;
    var in_url: std.ArrayList([]const u8) = .empty;
    var excluded_in_url: std.ArrayList([]const u8) = .empty;
    var in_title: std.ArrayList([]const u8) = .empty;
    var excluded_in_title: std.ArrayList([]const u8) = .empty;
    var filetypes: std.ArrayList([]const u8) = .empty;
    var kept: std.ArrayList([]const u8) = .empty;
    var after: ?[]const u8 = null;
    var before: ?[]const u8 = null;
    var has_directives = false;

    var i: usize = 0;
    while (i < raw.len) {
        while (i < raw.len and std.ascii.isWhitespace(raw[i])) i += 1;
        if (i >= raw.len) break;
        const start = i;
        var in_quotes = false;
        while (i < raw.len) : (i += 1) {
            const c = raw[i];
            if (c == '"') {
                in_quotes = !in_quotes;
            } else if (!in_quotes and std.ascii.isWhitespace(c)) {
                break;
            }
        }
        const token = raw[start..i];
        var negated = false;
        var body = token;
        if (std.mem.startsWith(u8, body, "-")) {
            negated = true;
            body = body[1..];
        }
        if (matchPrefix(body, &.{ "site:", "domain:", "host:" })) |val| {
            const norm = try normalizeSite(arena, val);
            if (norm.len > 0) {
                has_directives = true;
                if (negated) try excluded_sites.append(arena, norm) else try sites.append(arena, norm);
                continue;
            }
        } else if (matchPrefix(body, &.{ "inurl:", "url:", "allinurl:" })) |val| {
            const norm = try lowerTrimQuotes(arena, val);
            if (norm.len > 0) {
                has_directives = true;
                if (negated) try excluded_in_url.append(arena, norm) else try in_url.append(arena, norm);
                continue;
            }
        } else if (matchPrefix(body, &.{ "intitle:", "title:", "allintitle:" })) |val| {
            const norm = try lowerTrimQuotes(arena, val);
            if (norm.len > 0) {
                has_directives = true;
                if (negated) try excluded_in_title.append(arena, norm) else try in_title.append(arena, norm);
                continue;
            }
        } else if (matchPrefix(body, &.{ "filetype:", "ext:" })) |val| {
            const norm = std.mem.trimStart(u8, try lowerTrimQuotes(arena, val), ".");
            if (!negated and norm.len > 0) {
                has_directives = true;
                try filetypes.append(arena, norm);
                continue;
            }
        } else if (!negated) {
            if (matchPrefix(body, &.{"after:"})) |val| {
                if (parseIsoDate(val)) |d| {
                    has_directives = true;
                    after = d;
                    continue;
                }
            } else if (matchPrefix(body, &.{"before:"})) |val| {
                if (parseIsoDate(val)) |d| {
                    has_directives = true;
                    before = d;
                    continue;
                }
            }
        }
        try kept.append(arena, token);
    }

    const has_constraints = sites.items.len > 0 or excluded_sites.items.len > 0 or
        in_url.items.len > 0 or excluded_in_url.items.len > 0 or
        in_title.items.len > 0 or excluded_in_title.items.len > 0 or
        filetypes.items.len > 0 or after != null or before != null;
    const text = if (kept.items.len > 0) try std.mem.join(arena, " ", kept.items) else raw;
    return .{
        .raw = raw,
        .text = text,
        .sites = sites.items,
        .excluded_sites = excluded_sites.items,
        .in_url = in_url.items,
        .excluded_in_url = excluded_in_url.items,
        .in_title = in_title.items,
        .excluded_in_title = excluded_in_title.items,
        .filetypes = filetypes.items,
        .after = after,
        .before = before,
        .has_directives = has_directives,
        .has_constraints = has_constraints,
    };
}

fn matchPrefix(s: []const u8, prefixes: []const []const u8) ?[]const u8 {
    for (prefixes) |p| {
        if (s.len > p.len and std.ascii.startsWithIgnoreCase(s, p)) return s[p.len..];
    }
    return null;
}

fn lowerTrimQuotes(arena: Allocator, raw: []const u8) error{OutOfMemory}![]const u8 {
    const trimmed = std.mem.trim(u8, raw, "\"'");
    return std.ascii.allocLowerString(arena, trimmed);
}

fn normalizeSite(arena: Allocator, raw: []const u8) error{OutOfMemory}![]const u8 {
    var s = std.mem.trim(u8, raw, "\"'");
    if (std.ascii.startsWithIgnoreCase(s, "https://")) s = s[8..];
    if (std.ascii.startsWithIgnoreCase(s, "http://")) s = s[7..];
    if (std.mem.findScalar(u8, s, '?')) |q| s = s[0..q];
    if (std.mem.findScalar(u8, s, '#')) |h| s = s[0..h];
    s = std.mem.trimEnd(u8, s, "/");
    return std.ascii.allocLowerString(arena, s);
}

fn siteHost(site: []const u8) []const u8 {
    const slash = std.mem.findScalar(u8, site, '/') orelse return site;
    return site[0..slash];
}

fn siteHosts(arena: Allocator, sites: []const []const u8) error{OutOfMemory}![]const []const u8 {
    var hosts: std.ArrayList([]const u8) = .empty;
    for (sites) |site| {
        const h = siteHost(site);
        if (h.len == 0) continue;
        var dup = false;
        for (hosts.items) |existing| if (std.mem.eql(u8, existing, h)) {
            dup = true;
            break;
        };
        if (!dup) try hosts.append(arena, h);
    }
    return hosts.items;
}

fn parseIsoDate(s: []const u8) ?[]const u8 {
    const t = std.mem.trim(u8, s, "\"'");
    if (t.len != 10) return null;
    if (t[4] != '-' or t[7] != '-') return null;
    for (t, 0..) |c, idx| {
        if (idx == 4 or idx == 7) continue;
        if (!std.ascii.isDigit(c)) return null;
    }
    return t;
}

fn toPerplexityDate(arena: Allocator, iso: []const u8) error{OutOfMemory}![]const u8 {
    const year = iso[0..4];
    const month = std.mem.trimStart(u8, iso[5..7], "0");
    const day = std.mem.trimStart(u8, iso[8..10], "0");
    return std.fmt.allocPrint(arena, "{s}/{s}/{s}", .{
        if (month.len > 0) month else "0",
        if (day.len > 0) day else "0",
        year,
    });
}

fn buildSyntaxQuery(arena: Allocator, q: *const ParsedQuery, include_sites: bool, include_dates: bool) error{OutOfMemory}![]const u8 {
    if (!q.has_directives) return q.raw;
    var parts: std.ArrayList([]const u8) = .empty;
    if (q.text.len > 0 and !std.mem.eql(u8, q.text, q.raw)) {
        try parts.append(arena, q.text);
    }
    if (include_sites) {
        for (q.sites) |s| try parts.append(arena, try std.fmt.allocPrint(arena, "site:{s}", .{s}));
        for (q.excluded_sites) |s| try parts.append(arena, try std.fmt.allocPrint(arena, "-site:{s}", .{s}));
    }
    for (q.in_url) |v| try parts.append(arena, try std.fmt.allocPrint(arena, "inurl:{s}", .{v}));
    for (q.excluded_in_url) |v| try parts.append(arena, try std.fmt.allocPrint(arena, "-inurl:{s}", .{v}));
    for (q.in_title) |v| try parts.append(arena, try std.fmt.allocPrint(arena, "intitle:{s}", .{v}));
    for (q.excluded_in_title) |v| try parts.append(arena, try std.fmt.allocPrint(arena, "-intitle:{s}", .{v}));
    for (q.filetypes) |v| try parts.append(arena, try std.fmt.allocPrint(arena, "filetype:{s}", .{v}));
    if (include_dates) {
        if (q.after) |d| try parts.append(arena, try std.fmt.allocPrint(arena, "after:{s}", .{d}));
        if (q.before) |d| try parts.append(arena, try std.fmt.allocPrint(arena, "before:{s}", .{d}));
    }
    if (parts.items.len == 0) return q.raw;
    return std.mem.join(arena, " ", parts.items);
}

const FilterResult = struct {
    sources: []const Source,
    dropped: []const []const u8,
};

fn urlMatchesSite(url_lower: []const u8, site: []const u8) bool {
    var rest = url_lower;
    if (std.mem.startsWith(u8, rest, "https://")) rest = rest[8..] else if (std.mem.startsWith(u8, rest, "http://")) rest = rest[7..];
    if (std.mem.findScalar(u8, rest, '?')) |q| rest = rest[0..q];
    if (std.mem.findScalar(u8, rest, '#')) |h| rest = rest[0..h];

    const site_slash = std.mem.findScalar(u8, site, '/');
    const wanted_host = if (site_slash) |i| site[0..i] else site;
    const wanted_path = if (site_slash) |i| site[i..] else "";

    const url_slash = std.mem.findScalar(u8, rest, '/');
    var host = if (url_slash) |i| rest[0..i] else rest;
    if (std.mem.findScalar(u8, host, ':')) |c| host = host[0..c];
    const path = if (url_slash) |i| rest[i..] else "";

    const host_ok = std.mem.eql(u8, host, wanted_host) or
        (host.len > wanted_host.len and std.mem.endsWith(u8, host, wanted_host) and host[host.len - wanted_host.len - 1] == '.');
    if (!host_ok) return false;
    if (wanted_path.len == 0) return true;
    return std.mem.startsWith(u8, path, wanted_path);
}

pub fn applyConstraints(arena: Allocator, sources: []const Source, q: *const ParsedQuery) error{OutOfMemory}!FilterResult {
    if (!q.has_constraints or sources.len == 0) return .{ .sources = sources, .dropped = &.{} };
    var current: []const Source = sources;
    var dropped: std.ArrayList([]const u8) = .empty;

    if (q.sites.len > 0) {
        var kept: std.ArrayList(Source) = .empty;
        for (current) |s| {
            const url_l = try std.ascii.allocLowerString(arena, s.url);
            for (q.sites) |site| if (urlMatchesSite(url_l, site)) {
                try kept.append(arena, s);
                break;
            };
        }
        if (kept.items.len > 0) current = kept.items else {
            try dropped.append(arena, try std.fmt.allocPrint(arena, "site:{s}", .{q.sites[0]}));
        }
    }
    if (q.excluded_sites.len > 0) {
        var kept: std.ArrayList(Source) = .empty;
        for (current) |s| {
            const url_l = try std.ascii.allocLowerString(arena, s.url);
            var blocked = false;
            for (q.excluded_sites) |site| if (urlMatchesSite(url_l, site)) {
                blocked = true;
                break;
            };
            if (!blocked) try kept.append(arena, s);
        }
        if (kept.items.len > 0) current = kept.items else {
            try dropped.append(arena, try std.fmt.allocPrint(arena, "-site:{s}", .{q.excluded_sites[0]}));
        }
    }
    if (q.in_url.len > 0) {
        var kept: std.ArrayList(Source) = .empty;
        for (current) |s| {
            const url_l = try std.ascii.allocLowerString(arena, s.url);
            var ok = true;
            for (q.in_url) |needle| if (std.mem.find(u8, url_l, needle) == null) {
                ok = false;
                break;
            };
            if (ok) try kept.append(arena, s);
        }
        if (kept.items.len > 0) current = kept.items else {
            try dropped.append(arena, try std.fmt.allocPrint(arena, "inurl:{s}", .{q.in_url[0]}));
        }
    }
    if (q.excluded_in_url.len > 0) {
        var kept: std.ArrayList(Source) = .empty;
        for (current) |s| {
            const url_l = try std.ascii.allocLowerString(arena, s.url);
            var ok = true;
            for (q.excluded_in_url) |needle| if (std.mem.find(u8, url_l, needle) != null) {
                ok = false;
                break;
            };
            if (ok) try kept.append(arena, s);
        }
        if (kept.items.len > 0) current = kept.items else {
            try dropped.append(arena, try std.fmt.allocPrint(arena, "-inurl:{s}", .{q.excluded_in_url[0]}));
        }
    }
    if (q.in_title.len > 0) {
        var kept: std.ArrayList(Source) = .empty;
        for (current) |s| {
            const title_l = try std.ascii.allocLowerString(arena, s.title);
            var ok = true;
            for (q.in_title) |needle| if (std.mem.find(u8, title_l, needle) == null) {
                ok = false;
                break;
            };
            if (ok) try kept.append(arena, s);
        }
        if (kept.items.len > 0) current = kept.items else {
            try dropped.append(arena, try std.fmt.allocPrint(arena, "intitle:{s}", .{q.in_title[0]}));
        }
    }
    if (q.excluded_in_title.len > 0) {
        var kept: std.ArrayList(Source) = .empty;
        for (current) |s| {
            const title_l = try std.ascii.allocLowerString(arena, s.title);
            var ok = true;
            for (q.excluded_in_title) |needle| if (std.mem.find(u8, title_l, needle) != null) {
                ok = false;
                break;
            };
            if (ok) try kept.append(arena, s);
        }
        if (kept.items.len > 0) current = kept.items else {
            try dropped.append(arena, try std.fmt.allocPrint(arena, "-intitle:{s}", .{q.excluded_in_title[0]}));
        }
    }
    if (q.filetypes.len > 0) {
        var kept: std.ArrayList(Source) = .empty;
        for (current) |s| {
            const url_l = try std.ascii.allocLowerString(arena, s.url);
            const path_end = std.mem.findAny(u8, url_l, "?#") orelse url_l.len;
            const path = url_l[0..path_end];
            var ok = false;
            for (q.filetypes) |ft| {
                const suffix = try std.fmt.allocPrint(arena, ".{s}", .{ft});
                if (std.mem.endsWith(u8, path, suffix)) {
                    ok = true;
                    break;
                }
            }
            if (ok) try kept.append(arena, s);
        }
        if (kept.items.len > 0) current = kept.items else {
            try dropped.append(arena, try std.fmt.allocPrint(arena, "filetype:{s}", .{q.filetypes[0]}));
        }
    }
    if (q.after) |after| {
        var kept: std.ArrayList(Source) = .empty;
        for (current) |s| {
            const pd = s.published_date orelse continue;
            if (pd.len >= 10 and parseIsoDate(pd[0..10]) != null and std.mem.order(u8, pd[0..10], after) != .lt) {
                try kept.append(arena, s);
            }
        }
        if (kept.items.len > 0) current = kept.items else {
            try dropped.append(arena, try std.fmt.allocPrint(arena, "after:{s}", .{after}));
        }
    }
    if (q.before) |before| {
        var kept: std.ArrayList(Source) = .empty;
        for (current) |s| {
            const pd = s.published_date orelse continue;
            if (pd.len >= 10 and parseIsoDate(pd[0..10]) != null and std.mem.order(u8, pd[0..10], before) != .gt) {
                try kept.append(arena, s);
            }
        }
        if (kept.items.len > 0) current = kept.items else {
            try dropped.append(arena, try std.fmt.allocPrint(arena, "before:{s}", .{before}));
        }
    }

    return .{ .sources = current, .dropped = dropped.items };
}

// --- Formatting -------------------------------------------------------------

pub fn formatForLlm(arena: Allocator, r: *const Response, notes: []const []const u8) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (notes) |note| {
        try out.print(arena, "Note: no results matched `{s}`; the constraint was relaxed\n", .{note});
    }
    if (r.answer) |answer| {
        const trimmed = std.mem.trim(u8, answer, " \t\r\n");
        if (trimmed.len > 0) {
            try out.appendSlice(arena, trimmed);
            try out.append(arena, '\n');
            if (r.sources.len > 0) {
                try out.print(arena, "\n## Sources\n{d} {s}\n", .{ r.sources.len, if (r.sources.len == 1) "source" else "sources" });
            }
        }
    }
    for (r.sources, 1..) |src, idx| {
        try out.print(arena, "[{d}] {s}", .{ idx, src.title });
        if (src.published_date) |pd| if (pd.len > 0) try out.print(arena, " ({s})", .{pd});
        try out.print(arena, "\n    {s}\n", .{src.url});
        if (src.snippet) |snip| {
            const clean = std.mem.trim(u8, snip, " \t\r\n");
            if (clean.len > 0) try out.print(arena, "    {s}\n", .{truncateBytes(clean, max_snippet_bytes)});
        }
    }
    if (r.citations.len > 0) {
        try out.print(arena, "\n## Citations\n{d} {s}\n", .{ r.citations.len, if (r.citations.len == 1) "citation" else "citations" });
        for (r.citations, 1..) |c, idx| {
            const title = if (c.title.len > 0) c.title else c.url;
            try out.print(arena, "[{d}] {s}\n    {s}\n", .{ idx, title, c.url });
            if (c.cited_text) |ct| {
                const clean = std.mem.trim(u8, ct, " \t\r\n");
                if (clean.len > 0) try out.print(arena, "    {s}\n", .{truncateBytes(clean, max_snippet_bytes)});
            }
        }
    }
    if (r.related_questions.len > 0) {
        try out.print(arena, "\n## Related\n{d} {s}\n", .{ r.related_questions.len, if (r.related_questions.len == 1) "question" else "questions" });
        for (r.related_questions) |q| try out.print(arena, "- {s}\n", .{q});
    }
    if (r.search_queries.len > 0) {
        try out.print(arena, "Search queries: {d}\n", .{r.search_queries.len});
        for (r.search_queries[0..@min(r.search_queries.len, 3)]) |q| {
            try out.print(arena, "- {s}\n", .{truncateBytes(q, 120)});
        }
    }
    return truncateBytes(out.items, max_output_bytes);
}

// --- HTTP helper ------------------------------------------------------------

const HttpResponse = struct {
    status: u16,
    body: []const u8,
};

fn writeAllFd(fd: posix.fd_t, bytes: []const u8) void {
    var sent: usize = 0;
    while (sent < bytes.len) {
        const rc = linux.write(fd, bytes[sent..].ptr, bytes.len - sent);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return;
                sent += rc;
            },
            .INTR => continue,
            else => return,
        }
    }
}

fn monotonicMs() i64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(ts.nsec, 1_000_000);
}

fn httpRequestInner(
    ctx: *Context,
    provider: ProviderId,
    method: http.Method,
    url: []const u8,
    headers: []const http.Header,
    body: ?[]const u8,
    content_type: ?[]const u8,
    accept: []const u8,
    user_agent: []const u8,
) SearchError!HttpResponse {
    const uri = std.Uri.parse(url) catch |err| return ctx.fail(null, "{s}: invalid URL {s} ({t})", .{ provider.label(), url, err });
    var extra: std.ArrayList(http.Header) = .empty;
    try extra.append(ctx.e.arena, .{ .name = "Accept", .value = accept });
    try extra.appendSlice(ctx.e.arena, headers);

    var req = ctx.e.auth.client.request(method, uri, .{
        .redirect_behavior = .not_allowed,
        .headers = .{
            .authorization = .omit,
            .content_type = if (body != null) .{ .override = content_type orelse "application/json" } else .omit,
            .accept_encoding = .{ .override = "identity" },
            .user_agent = .{ .override = user_agent },
        },
        .extra_headers = extra.items,
    }) catch |err| return ctx.fail(null, "{s} request failed: {t}", .{ provider.label(), err });
    defer req.deinit();

    var response = exchange(&req, body) catch |err|
        return ctx.fail(null, "{s} request failed: {t}", .{ provider.label(), err });
    var transfer_buf: [8192]u8 = undefined;
    const reader = response.reader(&transfer_buf);
    const resp_body = reader.allocRemaining(ctx.e.arena, .limited(max_response_bytes)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StreamTooLong => return ctx.fail(null, "{s} response exceeded {d} bytes", .{ provider.label(), max_response_bytes }),
        else => return ctx.fail(null, "{s} read failed: {t}", .{ provider.label(), err }),
    };
    return .{ .status = @backingInt(response.head.status), .body = resp_body };
}

/// Runs each provider HTTP attempt in a forked child guarded by a monotonic
/// deadline via pidfd + poll so hung DNS, TCP connect, TLS handshake, or slow
/// body reads all turn into a Failure and allow auto fallback to continue.
fn httpRequest(
    ctx: *Context,
    provider: ProviderId,
    method: http.Method,
    url: []const u8,
    headers: []const http.Header,
    body: ?[]const u8,
    content_type: ?[]const u8,
    accept: []const u8,
    user_agent: []const u8,
) SearchError!HttpResponse {
    const timeout_ms = ctx.e.timeout_ms orelse defaultTimeoutMs(provider);
    if (timeout_ms == 0) {
        return httpRequestInner(ctx, provider, method, url, headers, body, content_type, accept, user_agent);
    }

    var pipe_fds: [2]posix.fd_t = undefined;
    if (linux.errno(linux.pipe2(&pipe_fds, .{ .CLOEXEC = true })) != .SUCCESS) {
        return httpRequestInner(ctx, provider, method, url, headers, body, content_type, accept, user_agent);
    }
    const read_fd = pipe_fds[0];
    const write_fd = pipe_fds[1];

    const pid_rc = linux.fork();
    const pid_err = linux.errno(pid_rc);
    if (pid_err != .SUCCESS) {
        _ = linux.close(read_fd);
        _ = linux.close(write_fd);
        return httpRequestInner(ctx, provider, method, url, headers, body, content_type, accept, user_agent);
    }
    if (pid_rc == 0) {
        _ = linux.close(read_fd);
        // Fresh client inside child so parent's pool stays untouched.
        var child_auth = ctx.e.auth.*;
        child_auth.client = .{ .allocator = ctx.e.gpa, .io = ctx.e.io };
        var child_env = ctx.e.*;
        child_env.auth = &child_auth;
        var child_ctx: Context = .{ .e = &child_env };
        if (httpRequestInner(&child_ctx, provider, method, url, headers, body, content_type, accept, user_agent)) |resp| {
            var hdr: [3]u8 = .{ 1, @intCast(resp.status >> 8), @intCast(resp.status & 0xff) };
            writeAllFd(write_fd, &hdr);
            writeAllFd(write_fd, resp.body);
        } else |_| {
            const msg = if (child_ctx.last_error.len > 0) child_ctx.last_error else "request failed";
            const hdr: [1]u8 = .{0};
            writeAllFd(write_fd, &hdr);
            writeAllFd(write_fd, msg[0..@min(msg.len, 1024)]);
        }
        _ = linux.close(write_fd);
        linux.exit_group(0);
    }

    const pid: linux.pid_t = @intCast(pid_rc);
    _ = linux.close(write_fd);
    defer _ = linux.close(read_fd);

    const pidfd_rc = linux.pidfd_open(pid, 0);
    if (linux.errno(pidfd_rc) != .SUCCESS) {
        // Fallback: wait synchronously if pidfd is unavailable.
        var buf: std.ArrayList(u8) = .empty;
        var tmp: [8192]u8 = undefined;
        while (buf.items.len < max_response_bytes + 4) {
            const n = posix.read(read_fd, &tmp) catch break;
            if (n == 0) break;
            try buf.appendSlice(ctx.e.arena, tmp[0..n]);
        }
        var status: i32 = 0;
        _ = linux.waitpid(pid, &status, 0);
        return decodeChildResult(ctx, provider, buf.items);
    }
    const pidfd: posix.fd_t = @intCast(pidfd_rc);
    defer _ = linux.close(pidfd);

    const deadline = monotonicMs() + @as(i64, timeout_ms);
    var out: std.ArrayList(u8) = .empty;
    var tmp: [8192]u8 = undefined;
    var fds = [_]posix.pollfd{
        .{ .fd = pidfd, .events = posix.POLL.IN, .revents = 0 },
        .{ .fd = read_fd, .events = posix.POLL.IN, .revents = 0 },
    };
    var timed_out = false;
    while (true) {
        const left = deadline - monotonicMs();
        if (left <= 0) {
            timed_out = true;
            _ = linux.kill(pid, .KILL);
            break;
        }
        const wait_ms: i32 = @intCast(@min(left, std.math.maxInt(i32)));
        _ = posix.poll(&fds, wait_ms) catch |err| switch (err) {
            else => break,
        };
        if (fds[1].revents != 0) {
            const n = posix.read(read_fd, &tmp) catch break;
            if (n == 0) {
                fds[1].fd = -1;
            } else if (out.items.len + n <= max_response_bytes + 4) {
                try out.appendSlice(ctx.e.arena, tmp[0..n]);
            }
        }
        if (fds[0].revents != 0) break;
    }
    // Drain any bytes already buffered in the pipe if child exited cleanly.
    if (!timed_out and fds[1].fd >= 0) {
        var rounds: usize = 0;
        while (rounds < 256 and out.items.len < max_response_bytes + 4) : (rounds += 1) {
            if ((posix.poll(fds[1..2], 0) catch 0) == 0) break;
            if (fds[1].revents == 0) break;
            const n = posix.read(read_fd, &tmp) catch break;
            if (n == 0) break;
            try out.appendSlice(ctx.e.arena, tmp[0..n]);
        }
    }
    var status: i32 = 0;
    _ = linux.waitpid(pid, &status, 0);
    if (timed_out) {
        return ctx.fail(null, "{s} timed out after {d}s.", .{ provider.label(), @max(1, timeout_ms / 1000) });
    }
    return decodeChildResult(ctx, provider, out.items);
}

fn decodeChildResult(ctx: *Context, provider: ProviderId, raw: []const u8) SearchError!HttpResponse {
    if (raw.len == 0) return ctx.fail(null, "{s} request failed: empty child response", .{provider.label()});
    if (raw[0] == 1 and raw.len >= 3) {
        const status: u16 = (@as(u16, raw[1]) << 8) | raw[2];
        return .{ .status = status, .body = raw[3..] };
    }
    const msg = if (raw.len > 1) raw[1..] else "request failed";
    return ctx.fail(null, "{s}", .{msg});
}

fn exchange(req: *http.Client.Request, body: ?[]const u8) !http.Client.Response {
    if (body) |payload| {
        req.transfer_encoding = .{ .content_length = payload.len };
        var bw = try req.sendBodyUnflushed(&.{});
        try bw.writer.writeAll(payload);
        try bw.end();
    } else {
        try req.sendBodiless();
    }
    try req.connection.?.flush();
    return req.receiveHead(&.{});
}

fn parseJson(ctx: *Context, provider: ProviderId, raw: []const u8) SearchError!std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, ctx.e.arena, raw, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return ctx.fail(500, "{s} returned invalid JSON", .{provider.label()}),
    };
}

// --- Provider: Perplexity ---------------------------------------------------

fn writeStringArray(w: *Io.Writer, items: []const []const u8) error{WriteFailed}!void {
    try w.writeByte('[');
    for (items, 0..) |item, i| {
        if (i > 0) try w.writeByte(',');
        try json.string(w, item);
    }
    try w.writeByte(']');
}

fn buildPerplexityBody(arena: Allocator, model: []const u8, opts: Options, parsed: *const ParsedQuery) error{ OutOfMemory, WriteFailed }![]const u8 {
    const query_text = try buildSyntaxQuery(arena, parsed, false, false);
    var out: Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    try w.writeAll("{\"model\":");
    try json.string(w, model);
    try w.writeAll(",\"messages\":[{\"role\":\"user\",\"content\":");
    try json.string(w, query_text);
    try w.print("}}],\"num_search_results\":{d}", .{opts.limit});
    if (parsed.sites.len > 0 or parsed.excluded_sites.len > 0) {
        var domains: std.ArrayList([]const u8) = .empty;
        for (try siteHosts(arena, parsed.sites)) |h| {
            if (domains.items.len >= 20) break;
            try domains.append(arena, h);
        }
        for (try siteHosts(arena, parsed.excluded_sites)) |h| {
            if (domains.items.len >= 20) break;
            try domains.append(arena, try std.fmt.allocPrint(arena, "-{s}", .{h}));
        }
        try w.writeAll(",\"search_domain_filter\":");
        try writeStringArray(w, domains.items);
    }
    if (parsed.after) |d| {
        try w.writeAll(",\"search_after_date_filter\":");
        try json.string(w, try toPerplexityDate(arena, d));
    }
    if (parsed.before) |d| {
        try w.writeAll(",\"search_before_date_filter\":");
        try json.string(w, try toPerplexityDate(arena, d));
    }
    if (opts.recency) |rec| {
        try w.writeAll(",\"search_recency_filter\":");
        try json.string(w, @tagName(rec));
    }
    try w.writeByte('}');
    return out.written();
}

fn searchPerplexity(ctx: *Context, opts: Options, parsed: *const ParsedQuery) SearchError!Response {
    const key = envNonEmpty(ctx.e.env, "PERPLEXITY_API_KEY") orelse
        return ctx.fail(null, "PERPLEXITY_API_KEY not set.", .{});
    const model = envNonEmpty(ctx.e.env, "PERPLEXITY_SEARCH_MODEL") orelse "sonar";
    const body = try buildPerplexityBody(ctx.e.arena, model, opts, parsed);
    const bearer = try std.fmt.allocPrint(ctx.e.arena, "Bearer {s}", .{key});
    const resp = try httpRequest(ctx, .perplexity, .POST, ctx.e.endpoints.perplexity, &.{
        .{ .name = "Authorization", .value = bearer },
    }, body, "application/json", "application/json", "sairen");
    if (resp.status != 200) return ctx.httpStatusError(.perplexity, resp.status, resp.body);
    return parsePerplexityResponse(ctx, try parseJson(ctx, .perplexity, resp.body), opts.limit);
}

fn parsePerplexityResponse(ctx: *Context, root: std.json.Value, limit: usize) error{OutOfMemory}!Response {
    var answer: ?[]const u8 = null;
    if (getArray(root, "choices")) |choices| {
        if (choices.len > 0) {
            if (getObject(choices[0], "message")) |msg| {
                answer = getNonEmptyString(msg, "content");
            }
        }
    }
    var sources: std.ArrayList(Source) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    if (getArray(root, "search_results")) |results| {
        for (results) |item| {
            if (sources.items.len >= limit) break;
            const url = getNonEmptyString(item, "url") orelse continue;
            if ((try seen.getOrPut(ctx.e.arena, url)).found_existing) continue;
            try sources.append(ctx.e.arena, .{
                .title = getNonEmptyString(item, "title") orelse url,
                .url = url,
                .snippet = getNonEmptyString(item, "snippet"),
                .published_date = getNonEmptyString(item, "date") orelse getNonEmptyString(item, "last_updated"),
            });
        }
    }
    if (sources.items.len == 0) {
        if (getArray(root, "citations")) |cits| {
            for (cits) |c| {
                if (sources.items.len >= limit) break;
                if (c != .string or c.string.len == 0) continue;
                if ((try seen.getOrPut(ctx.e.arena, c.string)).found_existing) continue;
                try sources.append(ctx.e.arena, .{ .title = c.string, .url = c.string });
            }
        }
    }
    var related: std.ArrayList([]const u8) = .empty;
    if (getArray(root, "related_questions")) |rqs| {
        for (rqs) |rq| {
            if (rq == .string and rq.string.len > 0) try related.append(ctx.e.arena, rq.string);
        }
    }
    var tokens: Tokens = .{};
    tokens.update(getField(root, "usage"));
    tokens.finish(false);
    return .{
        .provider = .perplexity,
        .answer = answer,
        .sources = sources.items,
        .related_questions = related.items,
        .model = getNonEmptyString(root, "model"),
        .tokens = tokens,
    };
}

// --- Provider: Anthropic ----------------------------------------------------

fn buildAnthropicBody(arena: Allocator, model: []const u8, oauth: bool, parsed: *const ParsedQuery) error{ OutOfMemory, WriteFailed }![]const u8 {
    const query_text = try buildSyntaxQuery(arena, parsed, false, true);
    const allowed = try siteHosts(arena, parsed.sites);
    const blocked = if (allowed.len == 0) try siteHosts(arena, parsed.excluded_sites) else &.{};

    var out: Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    try w.writeAll("{\"model\":");
    try json.string(w, model);
    try w.writeAll(",\"max_tokens\":4096");
    if (oauth) {
        try w.writeAll(",\"system\":[{\"type\":\"text\",\"text\":\"You are Claude Code, Anthropic's official CLI for Claude.\"},{\"type\":\"text\",\"text\":\"You are a helpful AI assistant with web search capabilities.\"}]");
    }
    try w.writeAll(",\"messages\":[{\"role\":\"user\",\"content\":");
    try json.string(w, query_text);
    try w.writeAll("}],\"tools\":[{\"type\":\"web_search_20250305\",\"name\":\"web_search\",\"max_uses\":5");
    if (allowed.len > 0) {
        try w.writeAll(",\"allowed_domains\":");
        try writeStringArray(w, allowed);
    } else if (blocked.len > 0) {
        try w.writeAll(",\"blocked_domains\":");
        try writeStringArray(w, blocked);
    }
    try w.writeAll("}]}");
    return out.written();
}

fn searchAnthropic(ctx: *Context, opts: Options, parsed: *const ParsedQuery) SearchError!Response {
    const model = envNonEmpty(ctx.e.env, "ANTHROPIC_SEARCH_MODEL") orelse "claude-haiku-4-5";
    var headers: std.ArrayList(http.Header) = .empty;
    var url: []const u8 = ctx.e.endpoints.anthropic;
    var oauth = false;

    if (envNonEmpty(ctx.e.env, "ANTHROPIC_SEARCH_API_KEY")) |key| {
        oauth = std.mem.find(u8, key, "sk-ant-oat") != null;
        if (oauth) {
            try headers.append(ctx.e.arena, .{ .name = "Authorization", .value = try std.fmt.allocPrint(ctx.e.arena, "Bearer {s}", .{key}) });
        } else {
            try headers.append(ctx.e.arena, .{ .name = "x-api-key", .value = key });
        }
        try headers.append(ctx.e.arena, .{ .name = "anthropic-version", .value = "2023-06-01" });
        try headers.append(ctx.e.arena, .{ .name = "anthropic-beta", .value = if (oauth) "claude-code-20250219,oauth-2025-04-20,web-search-2025-03-05" else "web-search-2025-03-05" });
        if (envNonEmpty(ctx.e.env, "ANTHROPIC_SEARCH_BASE_URL")) |base| {
            const trimmed = std.mem.trimEnd(u8, base, "/");
            const suffix = if (std.mem.endsWith(u8, trimmed, "/v1")) "/messages" else "/v1/messages";
            url = try std.fmt.allocPrint(ctx.e.arena, "{s}{s}", .{ trimmed, suffix });
        }
    } else {
        const def = (if (hasStoredAuth(ctx.e.auth, "claude")) auth.find("claude") else auth.find("anthropic")) orelse
            return ctx.fail(null, "Anthropic provider not found in catalog.", .{});
        const cfg = ctx.e.auth.resolveDefinition(def, model, null) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return ctx.fail(null, "{s}", .{ctx.e.auth.message}),
        };
        oauth = cfg.oauth;
        if (std.mem.eql(u8, ctx.e.endpoints.anthropic, "https://api.anthropic.com/v1/messages")) {
            url = cfg.endpoint;
        }
        var beta_set = false;
        for (cfg.headers) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "anthropic-beta")) {
                beta_set = true;
                try headers.append(ctx.e.arena, .{
                    .name = h.name,
                    .value = try std.fmt.allocPrint(ctx.e.arena, "{s},web-search-2025-03-05", .{h.value}),
                });
            } else {
                try headers.append(ctx.e.arena, h);
            }
        }
        if (!beta_set) {
            try headers.append(ctx.e.arena, .{ .name = "anthropic-beta", .value = "web-search-2025-03-05" });
        }
    }

    if (std.mem.findScalar(u8, url, '?') == null) {
        url = try std.fmt.allocPrint(ctx.e.arena, "{s}?beta=true", .{url});
    }

    const body = try buildAnthropicBody(ctx.e.arena, model, oauth, parsed);
    const resp = try httpRequest(ctx, .anthropic, .POST, url, headers.items, body, "application/json", "application/json", "sairen");
    if (resp.status != 200) return ctx.httpStatusError(.anthropic, resp.status, resp.body);
    return parseAnthropicResponse(ctx, try parseJson(ctx, .anthropic, resp.body), opts.limit);
}

fn parseAnthropicResponse(ctx: *Context, root: std.json.Value, limit: usize) error{OutOfMemory}!Response {
    var answer_parts: std.ArrayList([]const u8) = .empty;
    var queries: std.ArrayList([]const u8) = .empty;
    var sources: std.ArrayList(Source) = .empty;
    var citations: std.ArrayList(Citation) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;

    if (getArray(root, "content")) |blocks| {
        for (blocks) |block| {
            const btype = getNonEmptyString(block, "type") orelse continue;
            if (std.mem.eql(u8, btype, "server_tool_use")) {
                if (getNonEmptyString(block, "name")) |name| {
                    if (std.mem.eql(u8, name, "web_search")) {
                        if (getObject(block, "input")) |inp| {
                            if (getNonEmptyString(inp, "query")) |q| try queries.append(ctx.e.arena, q);
                        }
                    }
                }
            } else if (std.mem.eql(u8, btype, "web_search_tool_result")) {
                if (getArray(block, "content")) |results| {
                    for (results) |item| {
                        if (sources.items.len >= limit) break;
                        const itype = getNonEmptyString(item, "type") orelse continue;
                        if (!std.mem.eql(u8, itype, "web_search_result")) continue;
                        const url = getNonEmptyString(item, "url") orelse continue;
                        if ((try seen.getOrPut(ctx.e.arena, url)).found_existing) continue;
                        try sources.append(ctx.e.arena, .{
                            .title = getNonEmptyString(item, "title") orelse url,
                            .url = url,
                            .published_date = getNonEmptyString(item, "page_age"),
                        });
                    }
                }
            } else if (std.mem.eql(u8, btype, "text")) {
                if (auth.getString(block, "text")) |text| {
                    if (text.len > 0) try answer_parts.append(ctx.e.arena, text);
                }
                if (getArray(block, "citations")) |cits| {
                    for (cits) |c| {
                        const url = getNonEmptyString(c, "url") orelse continue;
                        try citations.append(ctx.e.arena, .{
                            .url = url,
                            .title = getNonEmptyString(c, "title") orelse url,
                            .cited_text = getNonEmptyString(c, "cited_text"),
                        });
                    }
                }
            }
        }
    }

    var tokens: Tokens = .{};
    tokens.update(getField(root, "usage"));
    tokens.finish(true);
    return .{
        .provider = .anthropic,
        .answer = if (answer_parts.items.len > 0) try std.mem.concat(ctx.e.arena, u8, answer_parts.items) else null,
        .sources = sources.items,
        .citations = citations.items,
        .search_queries = queries.items,
        .model = getNonEmptyString(root, "model"),
        .tokens = tokens,
    };
}

// --- Provider: OpenAI Codex (ChatGPT OAuth) ---------------------------------

fn buildCodexBody(arena: Allocator, model: []const u8, query_text: []const u8) error{WriteFailed}![]const u8 {
    var out: Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    try w.writeAll("{\"model\":");
    try json.string(w, model);
    try w.writeAll(",\"stream\":true,\"store\":false,\"include\":[\"web_search_call.action.sources\"],\"parallel_tool_calls\":true,\"input\":[{\"type\":\"message\",\"role\":\"user\",\"content\":[{\"type\":\"input_text\",\"text\":");
    try json.string(w, query_text);
    try w.writeAll("}]}],\"tools\":[{\"type\":\"web_search\",\"search_context_size\":\"high\"}],\"tool_choice\":{\"type\":\"web_search\"},\"instructions\":\"Search the web and provide a concise, well-sourced answer with citations.\"}");
    return out.written();
}

fn searchCodex(ctx: *Context, opts: Options) SearchError!Response {
    const def = auth.find("chatgpt") orelse return ctx.fail(null, "ChatGPT provider not in catalog.", .{});
    const model = envNonEmpty(ctx.e.env, "SAIREN_CODEX_SEARCH_MODEL") orelse def.default_model orelse "gpt-5.6-sol";
    const cfg = ctx.e.auth.resolveDefinition(def, model, null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return ctx.fail(null, "{s}", .{ctx.e.auth.message}),
    };
    const url = if (std.mem.eql(u8, ctx.e.endpoints.codex, "https://chatgpt.com/backend-api/codex/responses"))
        cfg.endpoint
    else
        ctx.e.endpoints.codex;
    const body = try buildCodexBody(ctx.e.arena, cfg.model, opts.query);
    const resp = try httpRequest(ctx, .codex, .POST, url, cfg.headers, body, "application/json", "text/event-stream", "sairen");
    if (resp.status != 200) return ctx.httpStatusError(.codex, resp.status, resp.body);
    return parseCodexSse(ctx, resp.body, cfg.model, opts.limit);
}

fn parseCodexSse(ctx: *Context, raw: []const u8, default_model: []const u8, limit: usize) SearchError!Response {
    var reader = Io.Reader.fixed(raw);
    var parser: sse.Parser = .{ .gpa = ctx.e.gpa };
    defer parser.deinit();

    var answer_parts: std.ArrayList([]const u8) = .empty;
    var streamed: std.ArrayList(u8) = .empty;
    var sources: std.ArrayList(Source) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var model: []const u8 = default_model;
    var tokens: Tokens = .{};
    var web_search_invoked = false;

    while (parser.next(&reader) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return ctx.fail(500, "Codex SSE stream parse failed", .{}),
    }) |data| {
        if (data.len == 0 or std.mem.eql(u8, data, "[DONE]")) continue;
        const ev = std.json.parseFromSliceLeaky(std.json.Value, ctx.e.arena, data, .{}) catch continue;
        const etype = getNonEmptyString(ev, "type") orelse continue;
        if (std.mem.startsWith(u8, etype, "response.web_search_call")) web_search_invoked = true;

        if (std.mem.eql(u8, etype, "response.output_text.delta")) {
            if (getNonEmptyString(ev, "delta")) |d| try streamed.appendSlice(ctx.e.arena, d);
        } else if (std.mem.eql(u8, etype, "response.output_item.done")) {
            const item = getObject(ev, "item") orelse continue;
            const itype = getNonEmptyString(item, "type") orelse continue;
            if (std.mem.eql(u8, itype, "web_search_call")) {
                web_search_invoked = true;
                if (getObject(item, "action")) |act| try collectCodexSources(ctx.e.arena, &sources, &seen, getArray(act, "sources"), limit);
                try collectCodexSources(ctx.e.arena, &sources, &seen, getArray(item, "sources"), limit);
                try collectCodexSources(ctx.e.arena, &sources, &seen, getArray(item, "results"), limit);
            } else if (std.mem.eql(u8, itype, "message")) {
                if (getArray(item, "content")) |parts| {
                    for (parts) |part| {
                        const ptype = getNonEmptyString(part, "type") orelse continue;
                        if (!std.mem.eql(u8, ptype, "output_text")) continue;
                        if (getNonEmptyString(part, "text")) |t| try answer_parts.append(ctx.e.arena, t);
                        if (getArray(part, "annotations")) |anns| {
                            for (anns) |ann| {
                                if (!std.mem.eql(u8, getNonEmptyString(ann, "type") orelse "", "url_citation")) continue;
                                const u = getNonEmptyString(ann, "url") orelse continue;
                                if (sources.items.len >= limit) break;
                                if ((try seen.getOrPut(ctx.e.arena, u)).found_existing) continue;
                                try sources.append(ctx.e.arena, .{
                                    .title = getNonEmptyString(ann, "title") orelse u,
                                    .url = u,
                                });
                            }
                        }
                    }
                }
            }
        } else if (std.mem.eql(u8, etype, "response.completed") or std.mem.eql(u8, etype, "response.done")) {
            if (getObject(ev, "response")) |r| {
                if (getNonEmptyString(r, "model")) |m| model = m;
                tokens.update(getField(r, "usage"));
            }
        } else if (std.mem.eql(u8, etype, "error") or std.mem.eql(u8, etype, "response.failed")) {
            if (getObject(ev, "response")) |r| tokens.update(getField(r, "usage"));
            ctx.spent = tokens;
            const msg = extractErrorMessage(ctx.e.arena, data);
            return ctx.fail(500, "Codex request failed: {s}", .{truncateBytes(msg, 240)});
        }
    }
    if (!web_search_invoked) {
        ctx.spent = tokens;
        return ctx.fail(null, "Codex returned a completion without invoking web search.", .{});
    }
    tokens.finish(false);
    const answer: ?[]const u8 = if (answer_parts.items.len > 0)
        try std.mem.join(ctx.e.arena, "\n\n", answer_parts.items)
    else if (streamed.items.len > 0)
        streamed.items
    else
        null;
    return .{
        .provider = .codex,
        .answer = answer,
        .sources = sources.items,
        .model = model,
        .tokens = tokens,
    };
}

fn collectCodexSources(
    arena: Allocator,
    sources: *std.ArrayList(Source),
    seen: *std.StringHashMapUnmanaged(void),
    items: ?[]const std.json.Value,
    limit: usize,
) error{OutOfMemory}!void {
    const arr = items orelse return;
    for (arr) |item| {
        if (sources.items.len >= limit) break;
        const url = getNonEmptyString(item, "url") orelse getNonEmptyString(item, "source_website_url") orelse continue;
        if ((try seen.getOrPut(arena, url)).found_existing) continue;
        try sources.append(arena, .{
            .title = getNonEmptyString(item, "title") orelse getNonEmptyString(item, "caption") orelse url,
            .url = url,
        });
    }
}

// --- Provider: xAI ----------------------------------------------------------

fn buildXaiBody(arena: Allocator, model: []const u8, parsed: *const ParsedQuery) error{ OutOfMemory, WriteFailed }![]const u8 {
    const query_text = try buildSyntaxQuery(arena, parsed, false, true);
    const allowed = try siteHosts(arena, parsed.sites);
    const excluded = if (allowed.len == 0) try siteHosts(arena, parsed.excluded_sites) else &.{};

    var out: Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    try w.writeAll("{\"model\":");
    try json.string(w, model);
    try w.writeAll(",\"reasoning\":{\"effort\":\"low\"},\"input\":");
    try json.string(w, query_text);
    try w.writeAll(",\"tools\":[{\"type\":\"web_search\"");
    if (allowed.len > 0) {
        try w.writeAll(",\"allowed_domains\":");
        try writeStringArray(w, allowed[0..@min(allowed.len, 5)]);
    } else if (excluded.len > 0) {
        try w.writeAll(",\"excluded_domains\":");
        try writeStringArray(w, excluded[0..@min(excluded.len, 5)]);
    }
    try w.writeAll("}]}");
    return out.written();
}

fn xaiResponsesUrl(arena: Allocator, endpoint_override: []const u8, base_url: []const u8) error{OutOfMemory}![]const u8 {
    if (std.mem.eql(u8, endpoint_override, "https://api.x.ai/v1/responses")) {
        return std.fmt.allocPrint(arena, "{s}/responses", .{std.mem.trimEnd(u8, base_url, "/")});
    }
    return endpoint_override;
}

fn searchXai(ctx: *Context, opts: Options, parsed: *const ParsedQuery) SearchError!Response {
    const def = auth.find("xai") orelse return ctx.fail(null, "xAI provider not in catalog.", .{});
    const model = envNonEmpty(ctx.e.env, "SAIREN_XAI_SEARCH_MODEL") orelse "grok-4.5";
    const cfg = ctx.e.auth.resolveDefinition(def, model, null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return ctx.fail(null, "{s}", .{ctx.e.auth.message}),
    };
    // xAI's catalog protocol is `.chat`, so `cfg.endpoint` points at
    // `/chat/completions`; web search uses the Responses API endpoint instead.
    const url = try xaiResponsesUrl(ctx.e.arena, ctx.e.endpoints.xai, cfg.base_url);
    const body = try buildXaiBody(ctx.e.arena, cfg.model, parsed);
    const resp = try httpRequest(ctx, .xai, .POST, url, cfg.headers, body, "application/json", "application/json", "sairen");
    if (resp.status != 200) return ctx.httpStatusError(.xai, resp.status, resp.body);
    return parseXaiResponse(ctx, try parseJson(ctx, .xai, resp.body), opts.limit);
}

fn parseXaiResponse(ctx: *Context, root: std.json.Value, limit: usize) error{OutOfMemory}!Response {
    var answer_parts: std.ArrayList([]const u8) = .empty;
    var sources: std.ArrayList(Source) = .empty;
    var citations: std.ArrayList(Citation) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;

    if (getNonEmptyString(root, "output_text")) |t| try answer_parts.append(ctx.e.arena, t);
    if (getArray(root, "output")) |output| {
        for (output) |item| {
            const itype = getNonEmptyString(item, "type") orelse "";
            if (std.mem.eql(u8, itype, "web_search_call")) {
                if (getObject(item, "action")) |act| try collectCodexSources(ctx.e.arena, &sources, &seen, getArray(act, "sources"), limit);
                try collectCodexSources(ctx.e.arena, &sources, &seen, getArray(item, "sources"), limit);
                try collectCodexSources(ctx.e.arena, &sources, &seen, getArray(item, "results"), limit);
            }
            if (getArray(item, "content")) |parts| {
                for (parts) |part| {
                    if (answer_parts.items.len == 0) {
                        if (getNonEmptyString(part, "output_text") orelse getNonEmptyString(part, "text")) |t|
                            try answer_parts.append(ctx.e.arena, t);
                    }
                    if (getArray(part, "annotations")) |anns| {
                        for (anns) |ann| {
                            if (!std.mem.eql(u8, getNonEmptyString(ann, "type") orelse "", "url_citation")) continue;
                            const u = getNonEmptyString(ann, "url") orelse continue;
                            if (sources.items.len >= limit) break;
                            if ((try seen.getOrPut(ctx.e.arena, u)).found_existing) continue;
                            const title = getNonEmptyString(ann, "title") orelse u;
                            const snippet = getNonEmptyString(ann, "cited_text") orelse getNonEmptyString(ann, "text");
                            try sources.append(ctx.e.arena, .{ .title = title, .url = u, .snippet = snippet });
                            try citations.append(ctx.e.arena, .{ .title = title, .url = u, .cited_text = snippet });
                        }
                    }
                }
            }
        }
    }
    var tokens: Tokens = .{};
    tokens.update(getField(root, "usage"));
    tokens.finish(false);
    return .{
        .provider = .xai,
        .answer = if (answer_parts.items.len > 0) try std.mem.join(ctx.e.arena, "\n\n", answer_parts.items) else null,
        .sources = sources.items,
        .citations = citations.items,
        .model = getNonEmptyString(root, "model"),
        .tokens = tokens,
    };
}

// --- Provider: Exa (API + keyless MCP fallback on explicit selection) -------

fn buildExaApiBody(arena: Allocator, opts: Options, parsed: *const ParsedQuery) error{ OutOfMemory, WriteFailed }![]const u8 {
    var out: Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    try w.writeAll("{\"query\":");
    try json.string(w, parsed.text);
    try w.print(",\"numResults\":{d},\"type\":\"auto\",\"contents\":{{\"summary\":{{\"query\":", .{opts.limit});
    try json.string(w, parsed.text);
    try w.writeAll("}}");
    const allowed = try siteHosts(arena, parsed.sites);
    const excluded = try siteHosts(arena, parsed.excluded_sites);
    if (allowed.len > 0) {
        try w.writeAll(",\"includeDomains\":");
        try writeStringArray(w, allowed);
    }
    if (excluded.len > 0) {
        try w.writeAll(",\"excludeDomains\":");
        try writeStringArray(w, excluded);
    }
    if (parsed.after) |d| {
        try w.writeAll(",\"startPublishedDate\":");
        try json.string(w, try std.fmt.allocPrint(arena, "{s}T00:00:00.000Z", .{d}));
    }
    if (parsed.before) |d| {
        try w.writeAll(",\"endPublishedDate\":");
        try json.string(w, try std.fmt.allocPrint(arena, "{s}T23:59:59.999Z", .{d}));
    }
    try w.writeByte('}');
    return out.written();
}

fn searchExaApi(ctx: *Context, key: []const u8, opts: Options, parsed: *const ParsedQuery) SearchError!Response {
    const body = try buildExaApiBody(ctx.e.arena, opts, parsed);
    const resp = try httpRequest(ctx, .exa, .POST, ctx.e.endpoints.exa, &.{
        .{ .name = "x-api-key", .value = key },
    }, body, "application/json", "application/json", "sairen");
    if (resp.status != 200) return ctx.httpStatusError(.exa, resp.status, resp.body);
    return parseExaJson(ctx, try parseJson(ctx, .exa, resp.body), opts.limit);
}

fn buildExaMcpBody(arena: Allocator, opts: Options) error{WriteFailed}![]const u8 {
    var out: Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    try w.writeAll("{\"jsonrpc\":\"2.0\",\"id\":\"sairen-1\",\"method\":\"tools/call\",\"params\":{\"name\":\"web_search_exa\",\"arguments\":{\"query\":");
    try json.string(w, opts.query);
    try w.print(",\"numResults\":{d}", .{opts.limit});
    try w.writeAll("}}}");
    return out.written();
}

fn searchExaMcp(ctx: *Context, opts: Options) SearchError!Response {
    const body = try buildExaMcpBody(ctx.e.arena, opts);
    const resp = try httpRequest(ctx, .exa, .POST, ctx.e.endpoints.exa_mcp, &.{
        .{ .name = "x-exa-source", .value = "sairen" },
    }, body, "application/json", "application/json, text/event-stream", "sairen");
    if (resp.status != 200) {
        if (resp.status == 429) {
            return ctx.fail(429, "Exa MCP rate limit reached (429); set EXA_API_KEY for higher limits.", .{});
        }
        return ctx.httpStatusError(.exa, resp.status, resp.body);
    }
    return parseExaMcpResponse(ctx, resp.body, opts.limit);
}

fn parseExaJson(ctx: *Context, root: std.json.Value, limit: usize) error{OutOfMemory}!Response {
    var sources: std.ArrayList(Source) = .empty;
    var summaries: std.ArrayList([]const u8) = .empty;
    if (getArray(root, "results")) |results| {
        for (results) |item| {
            if (sources.items.len >= limit) break;
            const url = getNonEmptyString(item, "url") orelse continue;
            const title = getNonEmptyString(item, "title") orelse url;
            const summary = getNonEmptyString(item, "summary");
            const text = getNonEmptyString(item, "text");
            if (summary) |s| if (summaries.items.len < 3) {
                try summaries.append(ctx.e.arena, try std.fmt.allocPrint(ctx.e.arena, "**{s}**: {s}", .{ title, s }));
            };
            try sources.append(ctx.e.arena, .{
                .title = title,
                .url = url,
                .snippet = summary orelse text,
                .published_date = getNonEmptyString(item, "publishedDate"),
            });
        }
    }
    return .{
        .provider = .exa,
        .answer = if (summaries.items.len > 0) try std.mem.join(ctx.e.arena, "\n\n", summaries.items) else null,
        .sources = sources.items,
    };
}

fn parseExaMcpResponse(ctx: *Context, body: []const u8, limit: usize) SearchError!Response {
    var json_payload: []const u8 = body;
    // MCP servers may respond with SSE (`data: {...}`) or plain JSON.
    var reader = Io.Reader.fixed(body);
    var parser: sse.Parser = .{ .gpa = ctx.e.gpa };
    defer parser.deinit();
    var last_data: ?[]const u8 = null;
    while (parser.next(&reader) catch null) |d| {
        if (d.len > 0 and !std.mem.eql(u8, d, "[DONE]")) last_data = try ctx.e.arena.dupe(u8, d);
    }
    if (last_data) |d| json_payload = d;

    const root = try parseJson(ctx, .exa, json_payload);
    if (getObject(root, "error")) |err| {
        return ctx.fail(500, "Exa MCP error: {s}", .{getNonEmptyString(err, "message") orelse "unknown error"});
    }
    const result = getObject(root, "result") orelse root;
    if (getBool(result, "isError") orelse false) {
        var msg: []const u8 = "Exa MCP returned an error";
        if (getArray(result, "content")) |c| {
            if (c.len > 0) msg = getNonEmptyString(c[0], "text") orelse msg;
        }
        return ctx.fail(500, "{s}", .{truncateBytes(msg, 240)});
    }
    if (getArray(result, "results") != null) return parseExaJson(ctx, result, limit);
    if (getObject(result, "structuredContent")) |sc| {
        if (getArray(sc, "results") != null) return parseExaJson(ctx, sc, limit);
    }
    if (getArray(result, "content")) |blocks| {
        var combined: std.ArrayList(u8) = .empty;
        for (blocks) |b| {
            const text = getNonEmptyString(b, "text") orelse continue;
            if (std.json.parseFromSliceLeaky(std.json.Value, ctx.e.arena, text, .{})) |inner| {
                if (getArray(inner, "results") != null) return parseExaJson(ctx, inner, limit);
            } else |_| {}
            if (combined.items.len > 0) try combined.appendSlice(ctx.e.arena, "\n\n");
            try combined.appendSlice(ctx.e.arena, text);
        }
        const sources = try parseExaTextBlocks(ctx.e.arena, combined.items, limit);
        if (sources.len > 0) return .{ .provider = .exa, .sources = sources };
    }
    return ctx.fail(500, "Exa MCP returned unexpected response shape.", .{});
}

fn parseExaTextBlocks(arena: Allocator, text: []const u8, limit: usize) error{OutOfMemory}![]const Source {
    var sources: std.ArrayList(Source) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var title: ?[]const u8 = null;
    var url: ?[]const u8 = null;
    var pub_date: ?[]const u8 = null;
    var snippet: std.ArrayList(u8) = .empty;
    var in_text = false;

    const flush = struct {
        fn run(a: Allocator, list: *std.ArrayList(Source), t: *?[]const u8, u: *?[]const u8, pd: *?[]const u8, sn: *std.ArrayList(u8), cap: usize) error{OutOfMemory}!void {
            if (u.*) |found_url| {
                if (list.items.len < cap) {
                    const sn_trim = std.mem.trim(u8, sn.items, " \t\r\n");
                    try list.append(a, .{
                        .title = t.* orelse found_url,
                        .url = found_url,
                        .published_date = pd.*,
                        .snippet = if (sn_trim.len > 0) try a.dupe(u8, sn_trim) else null,
                    });
                }
            }
            t.* = null;
            u.* = null;
            pd.* = null;
            sn.clearRetainingCapacity();
        }
    }.run;

    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (std.mem.startsWith(u8, line, "Title: ")) {
            try flush(arena, &sources, &title, &url, &pub_date, &snippet, limit);
            title = std.mem.trim(u8, line["Title: ".len..], " \t");
            in_text = false;
        } else if (std.mem.startsWith(u8, line, "URL: ")) {
            url = std.mem.trim(u8, line["URL: ".len..], " \t");
            in_text = false;
        } else if (std.mem.startsWith(u8, line, "Published Date: ")) {
            const v = std.mem.trim(u8, line["Published Date: ".len..], " \t");
            if (v.len > 0) pub_date = v;
            in_text = false;
        } else if (std.mem.startsWith(u8, line, "Author: ")) {
            in_text = false;
        } else if (std.mem.startsWith(u8, line, "Text: ")) {
            const v = std.mem.trim(u8, line["Text: ".len..], " \t");
            if (v.len > 0) try snippet.appendSlice(arena, v);
            in_text = true;
        } else if (in_text and line.len > 0 and snippet.items.len < max_snippet_bytes * 2) {
            if (snippet.items.len > 0) try snippet.append(arena, ' ');
            try snippet.appendSlice(arena, std.mem.trim(u8, line, " \t"));
        }
    }
    try flush(arena, &sources, &title, &url, &pub_date, &snippet, limit);
    return sources.items;
}

// --- Provider: Tavily -------------------------------------------------------

fn buildTavilyBody(arena: Allocator, opts: Options, parsed: *const ParsedQuery) error{ OutOfMemory, WriteFailed }![]const u8 {
    const query_text = try buildSyntaxQuery(arena, parsed, false, false);
    var out: Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    try w.writeAll("{\"query\":");
    try json.string(w, query_text);
    try w.print(",\"max_results\":{d},\"include_answer\":\"advanced\",\"include_raw_content\":false", .{opts.limit});
    const allowed = try siteHosts(arena, parsed.sites);
    const excluded = try siteHosts(arena, parsed.excluded_sites);
    if (allowed.len > 0) {
        try w.writeAll(",\"include_domains\":");
        try writeStringArray(w, allowed);
    }
    if (excluded.len > 0) {
        try w.writeAll(",\"exclude_domains\":");
        try writeStringArray(w, excluded);
    }
    if (parsed.after) |d| {
        try w.writeAll(",\"start_date\":");
        try json.string(w, d);
    }
    if (parsed.before) |d| {
        try w.writeAll(",\"end_date\":");
        try json.string(w, d);
    }
    if (opts.recency) |rec| if (parsed.after == null and parsed.before == null) {
        try w.writeAll(",\"time_range\":");
        try json.string(w, @tagName(rec));
    };
    try w.writeByte('}');
    return out.written();
}

fn searchTavily(ctx: *Context, opts: Options, parsed: *const ParsedQuery) SearchError!Response {
    const key = envNonEmpty(ctx.e.env, "TAVILY_API_KEY") orelse
        return ctx.fail(null, "TAVILY_API_KEY not set.", .{});
    const body = try buildTavilyBody(ctx.e.arena, opts, parsed);
    const bearer = try std.fmt.allocPrint(ctx.e.arena, "Bearer {s}", .{key});
    const resp = try httpRequest(ctx, .tavily, .POST, ctx.e.endpoints.tavily, &.{
        .{ .name = "Authorization", .value = bearer },
    }, body, "application/json", "application/json", "sairen");
    if (resp.status != 200) return ctx.httpStatusError(.tavily, resp.status, resp.body);
    return parseTavilyResponse(ctx, try parseJson(ctx, .tavily, resp.body), opts.limit);
}

fn parseTavilyResponse(ctx: *Context, root: std.json.Value, limit: usize) error{OutOfMemory}!Response {
    var sources: std.ArrayList(Source) = .empty;
    if (getArray(root, "results")) |results| {
        for (results) |item| {
            if (sources.items.len >= limit) break;
            const url = getNonEmptyString(item, "url") orelse continue;
            try sources.append(ctx.e.arena, .{
                .title = getNonEmptyString(item, "title") orelse url,
                .url = url,
                .snippet = getNonEmptyString(item, "content"),
                .published_date = getNonEmptyString(item, "published_date"),
            });
        }
    }
    return .{
        .provider = .tavily,
        .answer = getNonEmptyString(root, "answer"),
        .sources = sources.items,
    };
}

// --- Provider: Brave --------------------------------------------------------

fn searchBrave(ctx: *Context, opts: Options, parsed: *const ParsedQuery) SearchError!Response {
    const key = envNonEmpty(ctx.e.env, "BRAVE_API_KEY") orelse
        return ctx.fail(null, "BRAVE_API_KEY not set.", .{});
    const qtext = try buildSyntaxQuery(ctx.e.arena, parsed, true, false);
    const count_str = try std.fmt.allocPrint(ctx.e.arena, "{d}", .{opts.limit});
    var params: std.ArrayList([2][]const u8) = .empty;
    try params.append(ctx.e.arena, .{ "q", qtext });
    try params.append(ctx.e.arena, .{ "count", count_str });
    if (opts.recency) |rec| {
        try params.append(ctx.e.arena, .{ "freshness", switch (rec) {
            .day => "pd",
            .week => "pw",
            .month => "pm",
            .year => "py",
        } });
    }
    const url = try std.fmt.allocPrint(ctx.e.arena, "{s}?{s}", .{ ctx.e.endpoints.brave, try auth.query(ctx.e.arena, params.items) });
    const resp = try httpRequest(ctx, .brave, .GET, url, &.{
        .{ .name = "X-Subscription-Token", .value = key },
    }, null, null, "application/json", "sairen");
    if (resp.status != 200) return ctx.httpStatusError(.brave, resp.status, resp.body);
    return parseBraveResponse(ctx, try parseJson(ctx, .brave, resp.body), opts.limit);
}

fn parseBraveResponse(ctx: *Context, root: std.json.Value, limit: usize) error{OutOfMemory}!Response {
    var sources: std.ArrayList(Source) = .empty;
    if (getObject(root, "web")) |web| {
        if (getArray(web, "results")) |results| {
            for (results) |item| {
                if (sources.items.len >= limit) break;
                const url = getNonEmptyString(item, "url") orelse continue;
                try sources.append(ctx.e.arena, .{
                    .title = getNonEmptyString(item, "title") orelse url,
                    .url = url,
                    .snippet = getNonEmptyString(item, "description"),
                    .published_date = getNonEmptyString(item, "age"),
                });
            }
        }
    }
    return .{ .provider = .brave, .sources = sources.items };
}

// --- Provider: SearXNG ------------------------------------------------------

fn searchSearxng(ctx: *Context, opts: Options, parsed: *const ParsedQuery) SearchError!Response {
    const endpoint = envNonEmpty(ctx.e.env, "SEARXNG_ENDPOINT") orelse
        return ctx.fail(null, "SEARXNG_ENDPOINT not set.", .{});
    const base = std.mem.trimEnd(u8, endpoint, "/");
    const qtext = try buildSyntaxQuery(ctx.e.arena, parsed, true, false);
    var params: std.ArrayList([2][]const u8) = .empty;
    try params.append(ctx.e.arena, .{ "q", qtext });
    try params.append(ctx.e.arena, .{ "format", "json" });
    if (opts.recency) |rec| try params.append(ctx.e.arena, .{ "time_range", @tagName(rec) });
    const url = try std.fmt.allocPrint(ctx.e.arena, "{s}/search?{s}", .{ base, try auth.query(ctx.e.arena, params.items) });

    var headers: std.ArrayList(http.Header) = .empty;
    if (envNonEmpty(ctx.e.env, "SEARXNG_TOKEN")) |tok| {
        try headers.append(ctx.e.arena, .{ .name = "Authorization", .value = try std.fmt.allocPrint(ctx.e.arena, "Bearer {s}", .{tok}) });
    }
    const resp = try httpRequest(ctx, .searxng, .GET, url, headers.items, null, null, "application/json", "sairen");
    if (resp.status != 200) return ctx.httpStatusError(.searxng, resp.status, resp.body);
    return parseSearxngResponse(ctx, try parseJson(ctx, .searxng, resp.body), opts.limit);
}

fn parseSearxngResponse(ctx: *Context, root: std.json.Value, limit: usize) error{OutOfMemory}!Response {
    var sources: std.ArrayList(Source) = .empty;
    if (getArray(root, "results")) |results| {
        for (results) |item| {
            if (sources.items.len >= limit) break;
            const url = getNonEmptyString(item, "url") orelse continue;
            try sources.append(ctx.e.arena, .{
                .title = getNonEmptyString(item, "title") orelse url,
                .url = url,
                .snippet = getNonEmptyString(item, "content"),
                .published_date = getNonEmptyString(item, "publishedDate"),
            });
        }
    }
    var answer: ?[]const u8 = null;
    if (getArray(root, "answers")) |answers| {
        if (answers.len > 0 and answers[0] == .string and answers[0].string.len > 0) answer = answers[0].string;
    }
    return .{ .provider = .searxng, .answer = answer, .sources = sources.items };
}

// --- Provider: DuckDuckGo HTML (credential-free fallback) -------------------

const ddg_user_agent = "Mozilla/5.0 (X11; Linux x86_64; rv:137.0) Gecko/20100101 Firefox/137.0";

fn searchDuckDuckGo(ctx: *Context, opts: Options, parsed: *const ParsedQuery) SearchError!Response {
    const qtext = try buildSyntaxQuery(ctx.e.arena, parsed, true, false);
    var fields: std.ArrayList([2][]const u8) = .empty;
    try fields.append(ctx.e.arena, .{ "q", qtext });
    try fields.append(ctx.e.arena, .{ "kl", "us-en" });
    try fields.append(ctx.e.arena, .{ "b", "" });
    if (opts.recency) |rec| {
        try fields.append(ctx.e.arena, .{ "df", switch (rec) {
            .day => "d",
            .week => "w",
            .month => "m",
            .year => "y",
        } });
    }
    const form = try auth.query(ctx.e.arena, fields.items);
    const resp = try httpRequest(ctx, .duckduckgo, .POST, ctx.e.endpoints.duckduckgo, &.{
        .{ .name = "Referer", .value = "https://html.duckduckgo.com/" },
    }, form, "application/x-www-form-urlencoded", "text/html,application/xhtml+xml", ddg_user_agent);
    if (resp.status < 200 or resp.status >= 300) return ctx.httpStatusError(.duckduckgo, resp.status, resp.body);
    if (isDdgAnomaly(resp.body)) {
        return ctx.fail(429, "DuckDuckGo blocked the request with a bot-detection challenge. Configure PERPLEXITY_API_KEY, BRAVE_API_KEY, TAVILY_API_KEY, EXA_API_KEY, SEARXNG_ENDPOINT, or sign in to claude/chatgpt.", .{});
    }
    const sources = try parseDuckDuckGoHtml(ctx.e.arena, resp.body, opts.limit);
    return .{ .provider = .duckduckgo, .sources = sources };
}

fn isDdgAnomaly(html: []const u8) bool {
    return std.mem.find(u8, html, "anomaly-modal") != null or std.mem.find(u8, html, "anomaly.js") != null;
}

pub fn parseDuckDuckGoHtml(arena: Allocator, html: []const u8, limit: usize) error{OutOfMemory}![]const Source {
    var sources: std.ArrayList(Source) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var pos: usize = 0;

    while (sources.items.len < limit) {
        const marker = findClassOpenTag(html, pos, "result") orelse break;
        const next_block = findClassOpenTag(html, marker.tag_end, "result");
        const nav_at = std.mem.findPos(u8, html, marker.tag_end, "nav-link");
        var block_end = if (next_block) |nb| nb.tag_start else html.len;
        if (nav_at) |n| if (n < block_end) {
            block_end = n;
        };
        const block = html[marker.tag_end..block_end];
        pos = block_end;

        const a_tag = findClassOpenTag(block, 0, "result__a") orelse continue;
        const raw_href = extractAttr(block[a_tag.tag_start..a_tag.tag_end], "href") orelse continue;
        const url = try unwrapDdgUrl(arena, try decodeHtmlEntities(arena, raw_href)) orelse continue;
        const a_close = std.mem.findPos(u8, block, a_tag.tag_end, "</a>") orelse continue;
        const title = try cleanHtmlText(arena, block[a_tag.tag_end..a_close]);
        if (title.len == 0) continue;
        if ((try seen.getOrPut(arena, url)).found_existing) continue;

        var snippet: ?[]const u8 = null;
        if (findClassOpenTag(block, a_close, "result__snippet")) |sn_tag| {
            const sn_close = std.mem.findPos(u8, block, sn_tag.tag_end, "</") orelse block.len;
            const s = try cleanHtmlText(arena, block[sn_tag.tag_end..sn_close]);
            if (s.len > 0) snippet = s;
        }
        try sources.append(arena, .{ .title = title, .url = url, .snippet = snippet });
    }
    return sources.items;
}

const TagSpan = struct { tag_start: usize, tag_end: usize };

fn findClassOpenTag(html: []const u8, start: usize, class_token: []const u8) ?TagSpan {
    var pos = start;
    while (std.mem.findScalarPos(u8, html, pos, '<')) |lt| {
        const gt = std.mem.findScalarPos(u8, html, lt + 1, '>') orelse return null;
        const tag = html[lt .. gt + 1];
        if (tag.len > 2 and tag[1] != '/' and tag[1] != '!') {
            if (extractAttr(tag, "class")) |cls| {
                var it = std.mem.tokenizeScalar(u8, cls, ' ');
                while (it.next()) |tok| {
                    if (std.mem.eql(u8, tok, class_token)) {
                        return .{ .tag_start = lt, .tag_end = gt + 1 };
                    }
                }
            }
        }
        pos = gt + 1;
    }
    return null;
}

fn extractAttr(tag: []const u8, name: []const u8) ?[]const u8 {
    var pos: usize = 0;
    while (pos < tag.len) {
        const at = std.mem.findPos(u8, tag, pos, name) orelse return null;
        const before_ok = at > 0 and std.ascii.isWhitespace(tag[at - 1]);
        const after = at + name.len;
        if (before_ok and after < tag.len and tag[after] == '=') {
            const val_start = after + 1;
            if (val_start >= tag.len) return null;
            const quote = tag[val_start];
            if (quote == '"' or quote == '\'') {
                const end = std.mem.findScalarPos(u8, tag, val_start + 1, quote) orelse return null;
                return tag[val_start + 1 .. end];
            }
            var end = val_start;
            while (end < tag.len and !std.ascii.isWhitespace(tag[end]) and tag[end] != '>') end += 1;
            return tag[val_start..end];
        }
        pos = after;
    }
    return null;
}

fn unwrapDdgUrl(arena: Allocator, href: []const u8) error{OutOfMemory}!?[]const u8 {
    const trimmed = std.mem.trim(u8, href, " \t\r\n");
    if (std.mem.startsWith(u8, trimmed, "http://") or std.mem.startsWith(u8, trimmed, "https://")) {
        if (std.mem.find(u8, trimmed, "duckduckgo.com/y.js") != null) return null;
        if (extractQueryParam(trimmed, "uddg")) |uddg| {
            const decoded = try percentDecodeAlloc(arena, uddg);
            if (std.mem.startsWith(u8, decoded, "http://") or std.mem.startsWith(u8, decoded, "https://")) return decoded;
        }
        return trimmed;
    }
    if (std.mem.startsWith(u8, trimmed, "//duckduckgo.com/l/?")) {
        if (extractQueryParam(trimmed, "uddg")) |uddg| {
            const decoded = try percentDecodeAlloc(arena, uddg);
            if (std.mem.startsWith(u8, decoded, "http://") or std.mem.startsWith(u8, decoded, "https://")) return decoded;
        }
        return null;
    }
    return null;
}

fn extractQueryParam(url: []const u8, name: []const u8) ?[]const u8 {
    const q = std.mem.findScalar(u8, url, '?') orelse return null;
    var pairs = std.mem.splitScalar(u8, url[q + 1 ..], '&');
    while (pairs.next()) |pair| {
        const eq = std.mem.findScalar(u8, pair, '=') orelse continue;
        if (std.mem.eql(u8, pair[0..eq], name)) return pair[eq + 1 ..];
    }
    return null;
}

fn percentDecodeAlloc(arena: Allocator, s: []const u8) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '%' and i + 2 < s.len) {
            if (std.fmt.parseInt(u8, s[i + 1 ..][0..2], 16)) |b| {
                try out.append(arena, b);
                i += 3;
                continue;
            } else |_| {}
        }
        try out.append(arena, if (s[i] == '+') ' ' else s[i]);
        i += 1;
    }
    return out.items;
}

fn cleanHtmlText(arena: Allocator, raw: []const u8) error{OutOfMemory}![]const u8 {
    var stripped: std.ArrayList(u8) = .empty;
    var in_tag = false;
    for (raw) |c| {
        if (c == '<') {
            in_tag = true;
        } else if (c == '>') {
            in_tag = false;
        } else if (!in_tag) {
            try stripped.append(arena, c);
        }
    }
    const decoded = try decodeHtmlEntities(arena, stripped.items);
    // Collapse whitespace runs.
    var out: std.ArrayList(u8) = .empty;
    var prev_space = true;
    for (decoded) |c| {
        if (std.ascii.isWhitespace(c)) {
            if (!prev_space) {
                try out.append(arena, ' ');
                prev_space = true;
            }
        } else {
            try out.append(arena, c);
            prev_space = false;
        }
    }
    return std.mem.trimEnd(u8, out.items, " ");
}

fn decodeHtmlEntities(arena: Allocator, raw: []const u8) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '&') {
            if (std.mem.findScalarPos(u8, raw, i + 1, ';')) |semi| {
                if (semi - i <= 10) {
                    const ent = raw[i + 1 .. semi];
                    if (std.mem.eql(u8, ent, "amp")) {
                        try out.append(arena, '&');
                        i = semi + 1;
                        continue;
                    } else if (std.mem.eql(u8, ent, "lt")) {
                        try out.append(arena, '<');
                        i = semi + 1;
                        continue;
                    } else if (std.mem.eql(u8, ent, "gt")) {
                        try out.append(arena, '>');
                        i = semi + 1;
                        continue;
                    } else if (std.mem.eql(u8, ent, "quot")) {
                        try out.append(arena, '"');
                        i = semi + 1;
                        continue;
                    } else if (std.mem.eql(u8, ent, "apos")) {
                        try out.append(arena, '\'');
                        i = semi + 1;
                        continue;
                    } else if (std.mem.eql(u8, ent, "nbsp")) {
                        try out.append(arena, ' ');
                        i = semi + 1;
                        continue;
                    } else if (ent.len > 1 and ent[0] == '#') {
                        const cp_opt: ?u21 = if (ent.len > 2 and (ent[1] == 'x' or ent[1] == 'X'))
                            std.fmt.parseInt(u21, ent[2..], 16) catch null
                        else
                            std.fmt.parseInt(u21, ent[1..], 10) catch null;
                        if (cp_opt) |cp| {
                            var buf: [4]u8 = undefined;
                            if (std.unicode.utf8Encode(cp, &buf)) |n| {
                                try out.appendSlice(arena, buf[0..n]);
                                i = semi + 1;
                                continue;
                            } else |_| {}
                        }
                    }
                }
            }
        }
        try out.append(arena, raw[i]);
        i += 1;
    }
    return out.items;
}

// --- JSON helpers -----------------------------------------------------------

fn getField(v: std.json.Value, key: []const u8) ?std.json.Value {
    if (v != .object) return null;
    return v.object.get(key);
}

fn getObject(v: std.json.Value, key: []const u8) ?std.json.Value {
    const f = getField(v, key) orelse return null;
    return if (f == .object) f else null;
}

fn getArray(v: std.json.Value, key: []const u8) ?[]const std.json.Value {
    const f = getField(v, key) orelse return null;
    return if (f == .array) f.array.items else null;
}

fn getBool(v: std.json.Value, key: []const u8) ?bool {
    const f = getField(v, key) orelse return null;
    return if (f == .bool) f.bool else null;
}

fn getNonEmptyString(v: std.json.Value, key: []const u8) ?[]const u8 {
    const s = auth.getString(v, key) orelse return null;
    const t = std.mem.trim(u8, s, " \t\r\n");
    return if (t.len > 0) t else null;
}

fn extractErrorMessage(arena: Allocator, body: []const u8) []const u8 {
    const v = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{}) catch return std.mem.trim(u8, body, " \t\r\n");
    if (v != .object) return std.mem.trim(u8, body, " \t\r\n");
    if (getNonEmptyString(v, "error_description")) |s| return s;
    if (getField(v, "error")) |e| switch (e) {
        .string => |s| if (s.len > 0) return s,
        .object => if (getNonEmptyString(e, "message")) |s| return s,
        else => {},
    };
    if (getObject(v, "response")) |r| {
        if (getObject(r, "error")) |e| {
            if (getNonEmptyString(e, "message")) |s| return s;
        }
    }
    return getNonEmptyString(v, "message") orelse std.mem.trim(u8, body, " \t\r\n");
}

fn truncateBytes(text: []const u8, max_len: usize) []const u8 {
    if (text.len <= max_len) return text;
    var end = max_len;
    while (end > 0 and text[end] & 0xC0 == 0x80) end -= 1;
    return text[0..end];
}

// --- Tests ------------------------------------------------------------------

const testing = std.testing;

test "parseArgs handles flags, aliases, and negative search terms" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const ok = (try parseArgs(a, &.{ "--provider", "ddg", "-n", "5", "--recency", "week", "zig", "0.17", "-site:example.com" })).ok;
    try testing.expectEqual(ProviderId.duckduckgo, ok.provider.?);
    try testing.expectEqual(@as(usize, 5), ok.limit);
    try testing.expectEqual(Recency.week, ok.recency.?);
    try testing.expectEqualStrings("zig 0.17 -site:example.com", ok.query);

    const capped = (try parseArgs(a, &.{ "--limit", "99", "test" })).ok;
    try testing.expectEqual(max_limit, capped.limit);

    try testing.expect((try parseArgs(a, &.{})) == .err);
    try testing.expect((try parseArgs(a, &.{ "--provider", "nope", "q" })) == .err);
    try testing.expect((try parseArgs(a, &.{ "--recency", "decade", "q" })) == .err);
}

test "parseQuery and applyConstraints enforce and relax Google-style directives" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const q = try parseQuery(a, "zig release site:ziglang.org -site:spam.example inurl:docs after:2025-01-01 filetype:html");
    try testing.expect(q.has_directives);
    try testing.expectEqualStrings("zig release", q.text);
    try testing.expectEqualStrings("ziglang.org", q.sites[0]);
    try testing.expectEqualStrings("spam.example", q.excluded_sites[0]);
    try testing.expectEqualStrings("docs", q.in_url[0]);
    try testing.expectEqualStrings("2025-01-01", q.after.?);
    try testing.expectEqualStrings("html", q.filetypes[0]);

    const sources = [_]Source{
        .{ .title = "Zig Docs", .url = "https://ziglang.org/docs/master.html", .published_date = "2026-01-10" },
        .{ .title = "Other", .url = "https://other.example/post", .published_date = "2024-01-01" },
    };
    const filtered = try applyConstraints(a, &sources, &q);
    try testing.expectEqual(@as(usize, 1), filtered.sources.len);
    try testing.expectEqualStrings("Zig Docs", filtered.sources[0].title);
    try testing.expectEqual(@as(usize, 0), filtered.dropped.len);

    // Impossible constraint is relaxed instead of returning zero hits.
    const impossible = try parseQuery(a, "zig site:nonexistent.invalid");
    const relaxed = try applyConstraints(a, &sources, &impossible);
    try testing.expectEqual(@as(usize, 2), relaxed.sources.len);
    try testing.expectEqual(@as(usize, 1), relaxed.dropped.len);
    try testing.expectEqualStrings("site:nonexistent.invalid", relaxed.dropped[0]);
}

test "parseDuckDuckGoHtml unwraps redirects, decodes entities, and detects anomalies" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const html =
        \\<div class="result results_links">
        \\  <h2 class="result__title">
        \\    <a rel="nofollow" class="result__a" href="//duckduckgo.com/l/?uddg=https%3A%2F%2Fziglang.org%2Fdoc%2F&amp;rut=abc">Zig &amp; <b>Docs</b> &#39;17&#39;</a>
        \\  </h2>
        \\  <a class="result__snippet" href="#">Fast &amp; safe &quot;systems&quot; language.</a>
        \\</div>
        \\<div class="result results_links">
        \\  <a class="result__a" href="https://example.org/second">Second</a>
        \\  <div class="result__snippet">Snippet two</div>
        \\</div>
    ;
    const sources = try parseDuckDuckGoHtml(a, html, 10);
    try testing.expectEqual(@as(usize, 2), sources.len);
    try testing.expectEqualStrings("https://ziglang.org/doc/", sources[0].url);
    try testing.expectEqualStrings("Zig & Docs '17'", sources[0].title);
    try testing.expectEqualStrings("Fast & safe \"systems\" language.", sources[0].snippet.?);
    try testing.expectEqualStrings("https://example.org/second", sources[1].url);
    try testing.expect(isDdgAnomaly("<div class=\"anomaly-modal\"></div>"));
    try testing.expect(!isDdgAnomaly(html));
}

test "response parsers cover anthropic, codex SSE, xai, exa MCP, perplexity, brave, tavily, searxng" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env_map = std.process.Environ.Map.init(a);
    var au: auth.Auth = .{
        .gpa = a,
        .arena = a,
        .io = testing.io,
        .env = &env_map,
        .client = .{ .allocator = a, .io = testing.io },
        .store = .{ .path = "/tmp/sairen-test/auth.json" },
    };
    defer au.deinit();
    const e: Env = .{ .gpa = a, .arena = a, .io = testing.io, .env = &env_map, .auth = &au };
    var ctx: Context = .{ .e = &e };

    // Anthropic
    const ant = try parseJson(&ctx, .anthropic,
        \\{"model":"claude-haiku-4-5","content":[{"type":"server_tool_use","name":"web_search","input":{"query":"zig 0.17"}},{"type":"web_search_tool_result","content":[{"type":"web_search_result","title":"Zig","url":"https://ziglang.org","page_age":"2 days ago"}]},{"type":"text","text":"Zig is great.","citations":[{"url":"https://ziglang.org","title":"Zig","cited_text":"Zig lang"}]}],"usage":{"input_tokens":10,"output_tokens":20}}
    );
    const ant_resp = try parseAnthropicResponse(&ctx, ant, 5);
    try testing.expectEqualStrings("Zig is great.", ant_resp.answer.?);
    try testing.expectEqual(@as(usize, 1), ant_resp.sources.len);
    try testing.expectEqualStrings("2 days ago", ant_resp.sources[0].published_date.?);
    try testing.expectEqual(@as(usize, 1), ant_resp.citations.len);
    try testing.expectEqual(@as(u64, 30), ant_resp.tokens.total.?);

    // Codex SSE
    const codex_sse =
        \\data: {"type":"response.output_item.done","item":{"type":"web_search_call","action":{"sources":[{"title":"OpenAI","url":"https://openai.com"}]}}}
        \\data: {"type":"response.output_item.done","item":{"type":"message","content":[{"type":"output_text","text":"Summary","annotations":[{"type":"url_citation","title":"Zig","url":"https://ziglang.org"}]}]}}
        \\data: {"type":"response.completed","response":{"model":"gpt-5.6-sol","usage":{"input_tokens":5,"output_tokens":15,"total_tokens":20}}}
        \\data: [DONE]
    ;
    const codex_resp = try parseCodexSse(&ctx, codex_sse, "gpt-5.6-sol", 5);
    try testing.expectEqualStrings("Summary", codex_resp.answer.?);
    try testing.expectEqual(@as(usize, 2), codex_resp.sources.len);
    try testing.expectEqual(@as(u64, 20), codex_resp.tokens.total.?);

    // Exa MCP SSE with text blocks
    const exa_mcp =
        \\event: message
        \\data: {"jsonrpc":"2.0","result":{"content":[{"type":"text","text":"Title: Zig Lang\nURL: https://ziglang.org\nPublished Date: 2026-01-01\nText: Systems programming.\n\nTitle: Docs\nURL: https://ziglang.org/doc\nText: Reference."}]}}
    ;
    const exa_resp = try parseExaMcpResponse(&ctx, exa_mcp, 5);
    try testing.expectEqual(@as(usize, 2), exa_resp.sources.len);
    try testing.expectEqualStrings("Zig Lang", exa_resp.sources[0].title);
    try testing.expectEqualStrings("Systems programming.", exa_resp.sources[0].snippet.?);

    // Perplexity
    const pplx = try parseJson(&ctx, .perplexity,
        \\{"model":"sonar","choices":[{"message":{"content":"Answer"}}],"search_results":[{"title":"P","url":"https://p.example","snippet":"S","date":"2026-02-01"}],"related_questions":["Next?"],"usage":{"prompt_tokens":4,"completion_tokens":6,"total_tokens":10}}
    );
    const pplx_resp = try parsePerplexityResponse(&ctx, pplx, 5);
    try testing.expectEqualStrings("Answer", pplx_resp.answer.?);
    try testing.expectEqual(@as(usize, 1), pplx_resp.related_questions.len);

    // Brave, Tavily, SearXNG, xAI
    const brave = try parseBraveResponse(&ctx, try parseJson(&ctx, .brave,
        \\{"web":{"results":[{"title":"B","url":"https://b.example","description":"D","age":"1 day ago"}]}}
    ), 5);
    try testing.expectEqualStrings("B", brave.sources[0].title);

    const tav = try parseTavilyResponse(&ctx, try parseJson(&ctx, .tavily,
        \\{"answer":"TA","results":[{"title":"T","url":"https://t.example","content":"C","published_date":"2026-03-01"}]}
    ), 5);
    try testing.expectEqualStrings("TA", tav.answer.?);

    const sx = try parseSearxngResponse(&ctx, try parseJson(&ctx, .searxng,
        \\{"answers":["SA"],"results":[{"title":"S","url":"https://s.example","content":"SC"}]}
    ), 5);
    try testing.expectEqualStrings("SA", sx.answer.?);

    const xai = try parseXaiResponse(&ctx, try parseJson(&ctx, .xai,
        \\{"model":"grok-4.5","output":[{"type":"message","content":[{"type":"output_text","text":"XA","annotations":[{"type":"url_citation","title":"X","url":"https://x.example","cited_text":"XC"}]}]}]}
    ), 5);
    try testing.expectEqualStrings("XA", xai.answer.?);
    try testing.expectEqualStrings("XC", xai.citations[0].cited_text.?);
}

test "auto chain falls back past failing provider to next available one" {
    if (comptime platform.is_windows) return error.SkipZigTest; // uses linux.fork()
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var address = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try address.listen(testing.io, .{ .reuse_address = true });
    defer server.deinit(testing.io);
    const port = server.socket.address.getPort();

    const pid = linux.fork();
    if (pid == 0) {
        // Child: respond 429 for first request (Brave), 200 HTML for second (DDG).
        for (0..2) |idx| {
            var stream = server.accept(testing.io) catch std.process.exit(2);
            defer stream.close(testing.io);
            var buf: [4096]u8 = undefined;
            _ = posix.read(platform.fdOfHandle(stream.socket.handle), &buf) catch {};
            const body = if (idx == 0)
                "{\"error\":\"rate limited\"}"
            else
                "<div class=\"result\"><a class=\"result__a\" href=\"https://ziglang.org\">Zig Home</a><a class=\"result__snippet\">General-purpose language.</a></div>";
            const status_line = if (idx == 0) "429 Too Many Requests" else "200 OK";
            const ctype = if (idx == 0) "application/json" else "text/html";
            var resp_buf: [512]u8 = undefined;
            const reply = std.fmt.bufPrint(&resp_buf, "HTTP/1.1 {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ status_line, ctype, body.len, body }) catch std.process.exit(3);
            _ = linux.write(platform.fdOfHandle(stream.socket.handle), reply.ptr, reply.len);
        }
        std.process.exit(0);
    }

    var env_map = std.process.Environ.Map.init(a);
    try env_map.put("BRAVE_API_KEY", "test-key");
    var au: auth.Auth = .{
        .gpa = a,
        .arena = a,
        .io = testing.io,
        .env = &env_map,
        .client = .{ .allocator = a, .io = testing.io },
        .store = .{ .path = "/tmp/sairen-test/auth.json" },
    };
    defer au.deinit();
    const e: Env = .{
        .gpa = a,
        .arena = a,
        .io = testing.io,
        .env = &env_map,
        .auth = &au,
        .endpoints = .{
            .brave = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/brave", .{port}),
            .duckduckgo = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/ddg", .{port}),
        },
    };
    const r = try run(&e, .{ .query = "zig programming" });
    var status: i32 = 0;
    _ = linux.waitpid(@intCast(pid), &status, 0);

    try testing.expect(r.ok);
    try testing.expect(std.mem.find(u8, r.text, "Zig Home") != null);
    try testing.expect(std.mem.find(u8, r.text, "https://ziglang.org") != null);
}

test "all POST provider request bodies emit valid JSON with mapped filters" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const parsed = try parseQuery(a, "zig \"0.17\" site:ziglang.org/doc -site:spam.example inurl:ref after:2025-01-01 before:2026-06-01");
    const opts: Options = .{ .query = parsed.raw, .limit = 5, .recency = .month };

    const bodies = [_]struct { name: []const u8, body: []const u8 }{
        .{ .name = "perplexity", .body = try buildPerplexityBody(a, "sonar", opts, &parsed) },
        .{ .name = "anthropic_oauth", .body = try buildAnthropicBody(a, "claude-haiku-4-5", true, &parsed) },
        .{ .name = "anthropic_key", .body = try buildAnthropicBody(a, "claude-haiku-4-5", false, &parsed) },
        .{ .name = "codex", .body = try buildCodexBody(a, "gpt-5.6-sol", opts.query) },
        .{ .name = "xai", .body = try buildXaiBody(a, "grok-4.5", &parsed) },
        .{ .name = "exa_api", .body = try buildExaApiBody(a, opts, &parsed) },
        .{ .name = "exa_mcp", .body = try buildExaMcpBody(a, opts) },
        .{ .name = "tavily", .body = try buildTavilyBody(a, opts, &parsed) },
    };
    for (bodies) |item| {
        const v = try std.json.parseFromSliceLeaky(std.json.Value, a, item.body, .{});
        try testing.expect(v == .object);
        if (std.mem.eql(u8, item.name, "perplexity")) {
            try testing.expectEqualStrings("month", getNonEmptyString(v, "search_recency_filter").?);
            try testing.expectEqualStrings("1/1/2025", getNonEmptyString(v, "search_after_date_filter").?);
            try testing.expectEqual(@as(usize, 2), getArray(v, "search_domain_filter").?.len);
        } else if (std.mem.eql(u8, item.name, "anthropic_oauth")) {
            try testing.expect(getArray(v, "system") != null);
            const tool = getArray(v, "tools").?[0];
            try testing.expectEqualStrings("ziglang.org", getArray(tool, "allowed_domains").?[0].string);
        } else if (std.mem.eql(u8, item.name, "anthropic_key")) {
            try testing.expect(getField(v, "system") == null);
        } else if (std.mem.eql(u8, item.name, "exa_mcp")) {
            const args = getObject(getObject(v, "params").?, "arguments").?;
            try testing.expectEqual(@as(i64, 5), args.object.get("numResults").?.integer);
        } else if (std.mem.eql(u8, item.name, "tavily")) {
            try testing.expectEqualStrings("2025-01-01", getNonEmptyString(v, "start_date").?);
            try testing.expect(getField(v, "time_range") == null);
            try testing.expect(std.mem.find(u8, getNonEmptyString(v, "query").?, "inurl:ref") != null);
        }
    }
}

test "parseAnthropicResponse preserves whitespace across split citation text blocks" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env_map = std.process.Environ.Map.init(a);
    var au: auth.Auth = .{
        .gpa = a,
        .arena = a,
        .io = testing.io,
        .env = &env_map,
        .client = .{ .allocator = a, .io = testing.io },
        .store = .{ .path = "/tmp/sairen-test/auth.json" },
    };
    defer au.deinit();
    const e: Env = .{ .gpa = a, .arena = a, .io = testing.io, .env = &env_map, .auth = &au };
    var ctx: Context = .{ .e = &e };

    const doc = try parseJson(&ctx, .anthropic,
        \\{"model":"claude-haiku-4-5","content":[{"type":"text","text":"## Highlights\n\n"},{"type":"text","text":"- First point"},{"type":"text","text":"\n- Second point"}],"usage":{"input_tokens":1,"output_tokens":2}}
    );
    const resp = try parseAnthropicResponse(&ctx, doc, 5);
    try testing.expectEqualStrings("## Highlights\n\n- First point\n- Second point", resp.answer.?);
}

test "formatForLlm renders relaxed notes and explicit unavailable provider errors" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const resp: Response = .{
        .provider = .brave,
        .sources = &.{.{ .title = "Café", .url = "https://example.com", .snippet = "ok" }},
    };
    const formatted = try formatForLlm(a, &resp, &.{"site:missing.invalid"});
    try testing.expect(std.mem.find(u8, formatted, "Note: no results matched `site:missing.invalid`") != null);
    try testing.expect(std.mem.find(u8, formatted, "[1] Café") != null);

    // UTF-8 safe truncation stops before a split continuation byte.
    try testing.expectEqualStrings("a", truncateBytes("aé", 2));
    try testing.expectEqualStrings("aé", truncateBytes("aé", 3));

    var env_map = std.process.Environ.Map.init(a);
    var au: auth.Auth = .{
        .gpa = a,
        .arena = a,
        .io = testing.io,
        .env = &env_map,
        .client = .{ .allocator = a, .io = testing.io },
        .store = .{ .path = "/tmp/sairen-test/auth.json" },
    };
    defer au.deinit();
    const e: Env = .{ .gpa = a, .arena = a, .io = testing.io, .env = &env_map, .auth = &au };
    const unavailable = try run(&e, .{ .query = "zig", .provider = .tavily });
    try testing.expect(!unavailable.ok);
    try testing.expect(std.mem.find(u8, unavailable.text, "TAVILY_API_KEY") != null);

    try env_map.put("SAIREN_WEB_SEARCH_PROVIDER", "bogus");
    const bad_env = try runCli(a, a, testing.io, &env_map, &.{"zig"});
    try testing.expect(!bad_env.ok);
    try testing.expect(std.mem.find(u8, bad_env.text, "SAIREN_WEB_SEARCH_PROVIDER") != null);
}

fn readHttpRequest(arena: Allocator, fd: posix.fd_t) ![]const u8 {
    var data: std.ArrayList(u8) = .empty;
    var buf: [4096]u8 = undefined;
    var header_end: ?usize = null;
    var content_len: usize = 0;
    while (true) {
        const n = posix.read(fd, &buf) catch break;
        if (n == 0) break;
        try data.appendSlice(arena, buf[0..n]);
        if (header_end == null) {
            if (std.mem.find(u8, data.items, "\r\n\r\n")) |idx| {
                header_end = idx + 4;
                var lines = std.mem.splitSequence(u8, data.items[0..idx], "\r\n");
                _ = lines.next();
                while (lines.next()) |line| {
                    if (std.ascii.startsWithIgnoreCase(line, "content-length:")) {
                        const raw = std.mem.trim(u8, line["content-length:".len..], " \t");
                        content_len = std.fmt.parseInt(usize, raw, 10) catch 0;
                    }
                }
            }
        }
        if (header_end) |he| {
            if (data.items.len >= he + content_len) break;
        }
    }
    return data.items;
}

test "loopback request capture verifies POST provider URLs and JSON bodies" {
    if (comptime platform.is_windows) return error.SkipZigTest; // uses linux.fork()
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Production xAI default resolves to /v1/responses, never /v1/chat/completions.
    try testing.expectEqualStrings(
        "https://api.x.ai/v1/responses",
        try xaiResponsesUrl(a, "https://api.x.ai/v1/responses", "https://api.x.ai/v1"),
    );
    try testing.expectEqualStrings(
        "http://127.0.0.1:9999/custom",
        try xaiResponsesUrl(a, "http://127.0.0.1:9999/custom", "https://api.x.ai/v1"),
    );

    const Case = struct {
        provider: ProviderId,
        expected_target: []const u8,
        expected_header: []const u8,
        required_substr: []const u8,
        ctype: []const u8,
        resp_body: []const u8,
    };
    const cases = [_]Case{
        .{
            .provider = .perplexity,
            .expected_target = "POST /pplx/chat/completions ",
            .expected_header = "Authorization: Bearer p-key",
            .required_substr = "\"num_search_results\":",
            .ctype = "application/json",
            .resp_body = "{\"choices\":[{\"message\":{\"content\":\"ok\"}}],\"search_results\":[{\"title\":\"P\",\"url\":\"https://p.example\"}]}",
        },
        .{
            .provider = .anthropic,
            .expected_target = "POST /ant/messages?beta=true ",
            .expected_header = "web-search-2025-03-05",
            .required_substr = "\"web_search_20250305\"",
            .ctype = "application/json",
            .resp_body = "{\"content\":[{\"type\":\"text\",\"text\":\"ok\"}]}",
        },
        .{
            .provider = .codex,
            .expected_target = "POST /backend-api/codex/responses ",
            .expected_header = "chatgpt-account-id: acct-1",
            .required_substr = "\"type\":\"web_search\"",
            .ctype = "text/event-stream",
            .resp_body = "data: {\"type\":\"response.output_item.done\",\"item\":{\"type\":\"web_search_call\",\"action\":{\"sources\":[{\"title\":\"C\",\"url\":\"https://c.example\"}]}}}\n\ndata: {\"type\":\"response.output_item.done\",\"item\":{\"type\":\"message\",\"content\":[{\"type\":\"output_text\",\"text\":\"ok\"}]}}\n\ndata: [DONE]\n\n",
        },
        .{
            .provider = .xai,
            .expected_target = "POST /v1/responses ",
            .expected_header = "Authorization: Bearer x-key",
            .required_substr = "\"type\":\"web_search\"",
            .ctype = "application/json",
            .resp_body = "{\"output_text\":\"ok\",\"output\":[{\"type\":\"web_search_call\",\"action\":{\"sources\":[{\"title\":\"X\",\"url\":\"https://x.example\"}]}}]}",
        },
        .{
            .provider = .exa,
            .expected_target = "POST /exa/search ",
            .expected_header = "x-api-key: e-key",
            .required_substr = "\"numResults\":",
            .ctype = "application/json",
            .resp_body = "{\"results\":[{\"title\":\"E\",\"url\":\"https://e.example\",\"summary\":\"sum\"}]}",
        },
        .{
            .provider = .tavily,
            .expected_target = "POST /tavily/search ",
            .expected_header = "Authorization: Bearer t-key",
            .required_substr = "\"max_results\":",
            .ctype = "application/json",
            .resp_body = "{\"answer\":\"ok\",\"results\":[{\"title\":\"T\",\"url\":\"https://t.example\",\"content\":\"c\"}]}",
        },
    };

    var address = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try address.listen(testing.io, .{ .reuse_address = true });
    defer server.deinit(testing.io);
    const port = server.socket.address.getPort();

    const pid = linux.fork();
    if (pid == 0) {
        for (cases) |c| {
            var stream = server.accept(testing.io) catch std.process.exit(10);
            defer stream.close(testing.io);
            const raw = readHttpRequest(a, platform.fdOfHandle(stream.socket.handle)) catch std.process.exit(11);
            const he = std.mem.find(u8, raw, "\r\n\r\n") orelse std.process.exit(12);
            const head = raw[0..he];
            const body = raw[he + 4 ..];
            if (!std.mem.startsWith(u8, head, c.expected_target)) std.process.exit(20);
            if (std.mem.find(u8, head, c.expected_header) == null) std.process.exit(21);
            if (!(std.json.validate(a, body) catch false)) std.process.exit(22);
            if (std.mem.find(u8, body, c.required_substr) == null) std.process.exit(23);
            var resp_buf: [1024]u8 = undefined;
            const reply = std.fmt.bufPrint(&resp_buf, "HTTP/1.1 200 OK\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ c.ctype, c.resp_body.len, c.resp_body }) catch std.process.exit(13);
            _ = linux.write(platform.fdOfHandle(stream.socket.handle), reply.ptr, reply.len);
        }
        // Final request: Exa MCP without EXA_API_KEY.
        {
            var stream = server.accept(testing.io) catch std.process.exit(10);
            defer stream.close(testing.io);
            const raw = readHttpRequest(a, platform.fdOfHandle(stream.socket.handle)) catch std.process.exit(11);
            const he = std.mem.find(u8, raw, "\r\n\r\n") orelse std.process.exit(12);
            const head = raw[0..he];
            const body = raw[he + 4 ..];
            if (!std.mem.startsWith(u8, head, "POST /exa-mcp/mcp ")) std.process.exit(30);
            if (!(std.json.validate(a, body) catch false)) std.process.exit(31);
            if (std.mem.find(u8, body, "\"web_search_exa\"") == null) std.process.exit(32);
            const mcp_body = "{\"jsonrpc\":\"2.0\",\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"Title: M\\nURL: https://m.example\\nText: ok\"}]}}";
            var resp_buf: [512]u8 = undefined;
            const reply = std.fmt.bufPrint(&resp_buf, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ mcp_body.len, mcp_body }) catch std.process.exit(13);
            _ = linux.write(platform.fdOfHandle(stream.socket.handle), reply.ptr, reply.len);
        }
        std.process.exit(0);
    }

    var env_map = std.process.Environ.Map.init(a);
    try env_map.put("PERPLEXITY_API_KEY", "p-key");
    try env_map.put("ANTHROPIC_API_KEY", "a-key");
    try env_map.put("EXA_API_KEY", "e-key");
    try env_map.put("TAVILY_API_KEY", "t-key");
    var au: auth.Auth = .{
        .gpa = a,
        .arena = a,
        .io = testing.io,
        .env = &env_map,
        .client = .{ .allocator = a, .io = testing.io },
        .store = .{ .path = "/tmp/sairen-test/auth.json" },
    };
    defer au.deinit();
    // Use stored base_urls for codex and xai with default Endpoints so the test
    // exercises the exact production URL resolution branches.
    try au.store.put(a, "chatgpt", .{
        .type = "oauth",
        .access = "c-tok",
        .account_id = "acct-1",
        .base_url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/backend-api", .{port}),
    });
    try au.store.put(a, "xai", .{
        .key = "x-key",
        .base_url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/v1", .{port}),
    });
    const e: Env = .{
        .gpa = a,
        .arena = a,
        .io = testing.io,
        .env = &env_map,
        .auth = &au,
        .endpoints = .{
            .perplexity = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/pplx/chat/completions", .{port}),
            .anthropic = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/ant/messages", .{port}),
            .exa = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/exa/search", .{port}),
            .exa_mcp = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/exa-mcp/mcp", .{port}),
            .tavily = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/tavily/search", .{port}),
        },
    };
    for (cases) |c| {
        const r = try run(&e, .{ .query = "zig", .provider = c.provider });
        try testing.expect(r.ok);
    }
    _ = env_map.swapRemove("EXA_API_KEY");
    const mcp_r = try run(&e, .{ .query = "zig", .provider = .exa });
    try testing.expect(mcp_r.ok);
    try testing.expect(std.mem.find(u8, mcp_r.text, "https://m.example") != null);

    var status: i32 = 0;
    _ = linux.waitpid(@intCast(pid), &status, 0);
    try testing.expectEqual(@as(i32, 0), status);
}

test "hung provider times out and auto chain falls back to next provider" {
    if (comptime platform.is_windows) return error.SkipZigTest; // uses linux.fork()
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var address = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try address.listen(testing.io, .{ .reuse_address = true });
    defer server.deinit(testing.io);
    const port = server.socket.address.getPort();

    const pid = linux.fork();
    if (pid == 0) {
        // First request (Brave): accept and hold open without replying so the
        // client must hit its per-provider timeout to reach the fallback.
        var stalled = server.accept(testing.io) catch std.process.exit(2);
        defer stalled.close(testing.io);
        var buf: [2048]u8 = undefined;
        _ = posix.read(platform.fdOfHandle(stalled.socket.handle), &buf) catch {};

        // Second request (DDG): accept and reply immediately.
        var stream = server.accept(testing.io) catch std.process.exit(3);
        defer stream.close(testing.io);
        _ = posix.read(platform.fdOfHandle(stream.socket.handle), &buf) catch {};
        const body = "<div class=\"result\"><a class=\"result__a\" href=\"https://fallback.example\">Fallback Hit</a></div>";
        var resp_buf: [512]u8 = undefined;
        const reply = std.fmt.bufPrint(&resp_buf, "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ body.len, body }) catch std.process.exit(4);
        _ = linux.write(platform.fdOfHandle(stream.socket.handle), reply.ptr, reply.len);
        std.process.exit(0);
    }

    var env_map = std.process.Environ.Map.init(a);
    try env_map.put("BRAVE_API_KEY", "test-key");
    var au: auth.Auth = .{
        .gpa = a,
        .arena = a,
        .io = testing.io,
        .env = &env_map,
        .client = .{ .allocator = a, .io = testing.io },
        .store = .{ .path = "/tmp/sairen-test/auth.json" },
    };
    defer au.deinit();
    const e: Env = .{
        .gpa = a,
        .arena = a,
        .io = testing.io,
        .env = &env_map,
        .auth = &au,
        .timeout_ms = 200,
        .endpoints = .{
            .brave = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/brave", .{port}),
            .duckduckgo = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/ddg", .{port}),
        },
    };
    const start = monotonicMs();
    const r = try run(&e, .{ .query = "timeout test" });
    const elapsed = monotonicMs() - start;
    var status: i32 = 0;
    _ = linux.waitpid(@intCast(pid), &status, 0);

    try testing.expect(r.ok);
    try testing.expect(std.mem.find(u8, r.text, "Fallback Hit") != null);
    try testing.expect(elapsed < 1200);
}

test "explicit --provider auto overrides SAIREN_WEB_SEARCH_PROVIDER" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Explicit --provider auto + env var precedence.
    try testing.expectEqual(default_llm_timeout_ms, defaultTimeoutMs(.anthropic));
    try testing.expectEqual(default_llm_timeout_ms, defaultTimeoutMs(.codex));
    try testing.expectEqual(default_llm_timeout_ms, defaultTimeoutMs(.xai));
    try testing.expectEqual(default_llm_timeout_ms, defaultTimeoutMs(.perplexity));
    try testing.expectEqual(default_api_timeout_ms, defaultTimeoutMs(.brave));
    try testing.expectEqual(default_api_timeout_ms, defaultTimeoutMs(.searxng));
    try testing.expectEqual(default_api_timeout_ms, defaultTimeoutMs(.duckduckgo));

    const parsed_auto = (try parseArgs(a, &.{ "--provider", "auto", "zig" })).ok;
    try testing.expect(parsed_auto.provider == null);
    try testing.expect(parsed_auto.provider_set);

    const parsed_default = (try parseArgs(a, &.{"zig"})).ok;
    try testing.expect(parsed_default.provider == null);
    try testing.expect(!parsed_default.provider_set);

    var env_map = std.process.Environ.Map.init(a);
    try env_map.put("SAIREN_WEB_SEARCH_PROVIDER", "bogus");
    // Without --provider, invalid env var is rejected.
    const from_env = try resolveCliOptions(a, &env_map, &.{"zig"});
    try testing.expect(from_env == .err);
    try testing.expect(std.mem.find(u8, from_env.err, "SAIREN_WEB_SEARCH_PROVIDER") != null);

    // With --provider auto, env var must not override or fail validation.
    const explicit_auto = (try resolveCliOptions(a, &env_map, &.{ "--provider", "auto", "zig" })).ok;
    try testing.expect(explicit_auto.provider == null);
    try testing.expect(explicit_auto.provider_set);

    // With valid env provider, --provider auto still wins (stays null = auto).
    try env_map.put("SAIREN_WEB_SEARCH_PROVIDER", "tavily");
    const env_tavily = (try resolveCliOptions(a, &env_map, &.{"zig"})).ok;
    try testing.expectEqual(ProviderId.tavily, env_tavily.provider.?);
    const auto_beats_env = (try resolveCliOptions(a, &env_map, &.{ "--provider", "auto", "zig" })).ok;
    try testing.expect(auto_beats_env.provider == null);
}
