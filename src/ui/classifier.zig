//! A separate headless `sairen --serve` loop that classifies `execute`
//! calls as they start and summarizes what happened when they finish.
//!
//! All communication runs over non-blocking JSONL pipes polled alongside
//! the terminal, so the main agent loop never waits on classification and
//! never adds these calls to its own conversation context.

const std = @import("std");
const platform = @import("platform");
const posix = platform.posix;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Writer = std.Io.Writer;
const json = @import("../core/json.zig");
const auth = @import("../provider/auth.zig");
const thinking = @import("../provider/thinking.zig");
const config_file = @import("../config/config.zig");

pub const Phase = enum { start, end };

pub const Fallback = struct {
    provider: []const u8,
    model: []const u8,
};

/// Direct providers tried in order when the active session runs inside a
/// client-only harness (`antigravity`, `muse-code`, `mistral-vibe`) and no
/// explicit `classify-provider` is set. `opencode-go` comes first, matching
/// `tools/decide.zig`, followed by fast/cheap inference providers. Heavy
/// subscription plans (`claude`, `chatgpt`, `copilot`) are omitted so
/// classification never spends their quota silently.
const fallback_providers = [_][]const u8{
    "opencode-go",
    "groq",
    "cerebras",
    "sambanova",
    "deepseek",
    "google",
    "mistral",
    "openai",
    "minimax",
    "zai",
    "together",
    "fireworks",
    "openrouter",
    "inception",
    "baseten",
    "deepinfra",
    "novita",
    "siliconflow",
    "nvidia",
    "moonshot",
    "ollama-cloud",
    "ovhcloud",
    "scaleway",
    "venice",
    "vercel",
    "huggingface",
};

/// Picks the first signed-in direct `.chat` provider from `fallback_providers`,
/// loading `auth.json` at most once.
pub fn defaultFallback(io: Io, env: *const std.process.Environ.Map) ?Fallback {
    var tmp = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer tmp.deinit();
    const arena = tmp.allocator();
    var store: ?auth.Store = null;
    var loaded = false;
    for (fallback_providers) |id| {
        const def = auth.find(id) orelse continue;
        if (def.kind == .local or def.protocol != .chat) continue;
        if (def.env_key) |name| {
            if (env.get(name)) |value| if (value.len > 0) {
                return .{ .provider = def.id, .model = def.default_model orelse "" };
            };
        }
        if (!loaded) {
            loaded = true;
            if (config_file.path(arena, env, "auth.json")) |path| {
                var s: auth.Store = .{ .path = path };
                if (s.load(arena, io)) |_| store = s else |_| {}
            } else |_| {}
        }
        if (store) |*s| {
            if (s.get(id)) |cred| {
                if (cred.key != null or cred.access != null) {
                    return .{ .provider = def.id, .model = def.default_model orelse "" };
                }
            }
        }
    }
    return null;
}

pub const Result = struct {
    id: u64,
    phase: Phase,
    label: []const u8 = "",
    outcome: []const u8 = "",
    ok: bool = false,
};

pub const Config = struct {
    enabled: bool = false,
    provider: []const u8 = "",
    model: []const u8 = "",
    /// Set by tests to drive a mock JSONL server instead of `ownExe()`.
    command: ?[]const []const u8 = null,
    /// Optional hook to pick a direct provider when the active session is
    /// client-only and no `classify-provider` is configured.
    fallback: ?*const fn (Io, *const std.process.Environ.Map) ?Fallback = defaultFallback,

    pub fn fromEnv(env: *const std.process.Environ.Map) Config {
        return fromSettings(true, "", "", env);
    }

    pub fn fromSettings(saved_on: bool, saved_provider: []const u8, saved_model: []const u8, env: *const std.process.Environ.Map) Config {
        const flag = env.get("SAIREN_CLASSIFY") orelse "";
        const env_provider = env.get("SAIREN_CLASSIFY_PROVIDER") orelse "";
        const env_model = env.get("SAIREN_CLASSIFY_MODEL") orelse "";
        const off = std.mem.eql(u8, flag, "0") or std.ascii.eqlIgnoreCase(flag, "off") or std.ascii.eqlIgnoreCase(flag, "false");
        const on = std.mem.eql(u8, flag, "1") or std.ascii.eqlIgnoreCase(flag, "on") or std.ascii.eqlIgnoreCase(flag, "true");
        return .{
            .enabled = if (off) false else if (on) true else if (env_provider.len > 0 or env_model.len > 0) true else saved_on,
            .provider = if (env_provider.len > 0) env_provider else saved_provider,
            .model = if (env_model.len > 0) env_model else saved_model,
        };
    }
};

const system_prompt =
    "Classify shell tool calls for a terminal UI. Reply with strict JSON only, no markdown.\n" ++
    "- PHASE: start -> {\"label\":\"<3-8 word phrase>\"}\n" ++
    "- PHASE: end with LABEL -> {\"outcome\":\"<3-10 word phrase>\"}\n" ++
    "- PHASE: end without LABEL -> {\"label\":\"<3-8 word phrase>\",\"outcome\":\"<3-10 word phrase>\"}\n" ++
    "Be concrete and brief. Never repeat secrets.";

const max_queue = 32;
const max_workers = 2;
const max_cache = 64;
const max_cache_key = 240;
const max_label_bytes = 120;
const max_outcome_bytes = 160;
const max_script_start = 900;
const max_script_end = 600;
const max_output_end = 800;
const max_line_bytes = 64 * 1024;
const max_failures = 3;

const Request = struct {
    id: u64,
    phase: Phase,
    payload: []u8,
    key: ?[]u8 = null,
};

const Inflight = struct { id: u64, phase: Phase, key: ?[]u8 = null };

const CacheEntry = struct {
    key: []u8,
    label: []u8,
};

const CachedResult = struct {
    id: u64,
    label: []u8,
};

const Worker = struct {
    child: ?std.process.Child = null,
    spawn_provider: std.ArrayList(u8) = .empty,
    spawn_model: std.ArrayList(u8) = .empty,
    spawn_base: std.ArrayList(u8) = .empty,
    spawn_protocol: std.ArrayList(u8) = .empty,
    stdout_buf: std.ArrayList(u8) = .empty,
    stderr_buf: std.ArrayList(u8) = .empty,
    stdout_closed: bool = false,
    stderr_closed: bool = false,
    inflight: ?Inflight = null,
    system_sent: bool = false,

    fn stop(w: *Worker, gpa: Allocator, io: Io) void {
        if (w.inflight) |inf| {
            if (inf.key) |k| gpa.free(k);
            w.inflight = null;
        }
        if (w.child) |*child| {
            // The serve loop catches SIGTERM and waits on stdin, so TERM
            // alone would leave kill() waiting forever for it.
            if (comptime !platform.is_windows) if (child.id) |pid| {
                _ = platform.linux.kill(pid, .KILL);
            };
            child.kill(io);
            w.child = null;
        }
        w.stdout_closed = true;
        w.stderr_closed = true;
        w.system_sent = false;
        w.stdout_buf.clearRetainingCapacity();
        w.stderr_buf.clearRetainingCapacity();
    }

    fn deinit(w: *Worker, gpa: Allocator, io: Io) void {
        w.stop(gpa, io);
        w.stdout_buf.deinit(gpa);
        w.stderr_buf.deinit(gpa);
        w.spawn_provider.deinit(gpa);
        w.spawn_model.deinit(gpa);
        w.spawn_base.deinit(gpa);
        w.spawn_protocol.deinit(gpa);
    }
};

pub const Classifier = struct {
    gpa: Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    config: Config,
    /// Updated when the interactive session switches provider/model.
    active_provider: []const u8 = "",
    active_model: []const u8 = "",
    /// The active session's resolved endpoint, so a custom base URL or
    /// protocol reaches the classifier child too.
    active_base: []const u8 = "",
    active_protocol: []const u8 = "",
    /// Optional model override from the `task` role (ignoring its prompt).
    task_provider: std.ArrayList(u8) = .empty,
    task_model: std.ArrayList(u8) = .empty,
    task_thinking: ?thinking.Level = null,
    fallback_checked: bool = false,
    fallback_value: ?Fallback = null,
    workers: [max_workers]Worker = @splat(.{}),
    queue: std.ArrayList(Request) = .empty,
    label_cache: std.ArrayList(CacheEntry) = .empty,
    ready: std.ArrayList(CachedResult) = .empty,
    failures: usize = 0,
    disabled: bool = false,
    warning: ?[]const u8 = null,
    warning_buf: [320]u8 = undefined,
    warning_sent: bool = false,
    next_id: u64 = 1,

    pub fn init(gpa: Allocator, io: Io, env: *const std.process.Environ.Map, config: Config) Classifier {
        return .{
            .gpa = gpa,
            .io = io,
            .env = env,
            .config = config,
        };
    }

    pub fn deinit(c: *Classifier) void {
        for (&c.workers) |*w| w.deinit(c.gpa, c.io);
        for (c.queue.items) |req| {
            c.gpa.free(req.payload);
            if (req.key) |k| c.gpa.free(k);
        }
        c.queue.deinit(c.gpa);
        for (c.label_cache.items) |entry| {
            c.gpa.free(entry.key);
            c.gpa.free(entry.label);
        }
        c.label_cache.deinit(c.gpa);
        for (c.ready.items) |r| c.gpa.free(r.label);
        c.ready.deinit(c.gpa);
        c.task_provider.deinit(c.gpa);
        c.task_model.deinit(c.gpa);
    }

    pub fn active(c: *const Classifier) bool {
        return c.config.enabled and !c.disabled;
    }

    pub fn inFlight(c: *const Classifier) bool {
        if (c.queue.items.len > 0 or c.ready.items.len > 0) return true;
        for (&c.workers) |*w| if (w.inflight != null) return true;
        return false;
    }

    fn cacheKey(c: *const Classifier, raw_args: []const u8) ?[]u8 {
        var scratch: std.heap.ArenaAllocator = .init(c.gpa);
        defer scratch.deinit();
        const s = extractScript(scratch.allocator(), raw_args);
        if (s.len == 0 or s.len > max_cache_key) return null;
        if (@import("secrets.zig").hasMarker(s)) return null;
        return c.gpa.dupe(u8, s) catch null;
    }

    fn lookupLabel(c: *const Classifier, key: []const u8) ?[]const u8 {
        for (c.label_cache.items) |entry| {
            if (std.mem.eql(u8, entry.key, key)) return entry.label;
        }
        return null;
    }

    fn rememberLabel(c: *Classifier, key: []const u8, label: []const u8) void {
        if (key.len == 0 or label.len == 0) return;
        for (c.label_cache.items) |*entry| {
            if (std.mem.eql(u8, entry.key, key)) {
                const copy = c.gpa.dupe(u8, label) catch return;
                c.gpa.free(entry.label);
                entry.label = copy;
                return;
            }
        }
        if (c.label_cache.items.len >= max_cache) {
            const oldest = c.label_cache.orderedRemove(0);
            c.gpa.free(oldest.key);
            c.gpa.free(oldest.label);
        }
        const key_copy = c.gpa.dupe(u8, key) catch return;
        const label_copy = c.gpa.dupe(u8, label) catch {
            c.gpa.free(key_copy);
            return;
        };
        c.label_cache.append(c.gpa, .{ .key = key_copy, .label = label_copy }) catch {
            c.gpa.free(key_copy);
            c.gpa.free(label_copy);
        };
    }

    fn anyChild(c: *const Classifier) bool {
        for (&c.workers) |*w| if (w.child != null) return true;
        return false;
    }

    fn anyInflight(c: *const Classifier) bool {
        for (&c.workers) |*w| if (w.inflight != null) return true;
        return false;
    }

    pub fn takeWarning(c: *Classifier) ?[]const u8 {
        if (c.warning_sent) return null;
        const msg = c.warning orelse return null;
        c.warning_sent = true;
        return msg;
    }

    fn isClientOnlyProvider(id: []const u8) bool {
        return std.mem.eql(u8, id, "antigravity") or std.mem.eql(u8, id, "muse-code") or std.mem.eql(u8, id, "mistral-vibe");
    }

    /// Reserve a correlation ID for an `execute` call even if the
    /// classifier is currently disabled, so the UI entry has a stable ID.
    pub fn allocId(c: *Classifier) u64 {
        const id = c.next_id;
        c.next_id += 1;
        return id;
    }

    pub fn setActiveModel(c: *Classifier, provider: []const u8, model: []const u8) void {
        const changed = !std.mem.eql(u8, c.active_provider, provider);
        c.active_provider = provider;
        c.active_model = model;
        if (changed) {
            c.fallback_checked = false;
            c.fallback_value = null;
            if (c.disabled and c.failures == 0) {
                c.disabled = false;
                c.warning = null;
                c.warning_sent = false;
            }
        }
    }

    /// Binds the classifier's default model to the `task` role when that role
    /// pins a concrete model (not `auto`). The role's editing prompt is never
    /// used; the classifier keeps its own strict JSON system prompt.
    pub fn setTaskRole(c: *Classifier, maybe_role: ?@import("../config/settings.zig").Role) void {
        const next_provider: []const u8 = if (maybe_role) |r| (if (!r.auto()) (r.provider orelse "") else "") else "";
        const next_model: []const u8 = if (maybe_role) |r| (if (!r.auto()) r.model else "") else "";
        const next_thinking: ?thinking.Level = if (maybe_role) |r| (if (!r.auto()) r.thinking else null) else null;
        if (std.mem.eql(u8, c.task_provider.items, next_provider) and
            std.mem.eql(u8, c.task_model.items, next_model) and
            c.task_thinking == next_thinking) return;
        c.task_provider.clearRetainingCapacity();
        c.task_provider.appendSlice(c.gpa, next_provider) catch {};
        c.task_model.clearRetainingCapacity();
        c.task_model.appendSlice(c.gpa, next_model) catch {};
        c.task_thinking = next_thinking;
        if (c.disabled and c.failures == 0) {
            c.disabled = false;
            c.warning = null;
            c.warning_sent = false;
        }
    }

    pub fn setActiveEndpoint(c: *Classifier, base_url: []const u8, protocol: []const u8) void {
        c.active_base = base_url;
        c.active_protocol = protocol;
    }

    /// Applies the settings panel's classify toggle or provider/model change
    /// to this session, instead of waiting for the next start.
    pub fn applySettings(c: *Classifier, env: *const std.process.Environ.Map, saved_on: bool, provider: []const u8, model: []const u8) void {
        const config = Config.fromSettings(saved_on, provider, model, env);
        if (c.config.enabled == config.enabled and
            std.mem.eql(u8, c.config.provider, config.provider) and
            std.mem.eql(u8, c.config.model, config.model)) return;
        c.config.enabled = config.enabled;
        c.config.provider = config.provider;
        c.config.model = config.model;
        // Turning it back on, or naming a different provider or model,
        // earns a fresh try after an earlier failure stopped it.
        c.disabled = false;
        c.failures = 0;
        c.warning = null;
        c.warning_sent = false;
        c.fallback_checked = false;
        c.fallback_value = null;
        if (!c.config.enabled and !c.anyInflight()) {
            for (&c.workers) |*w| w.stop(c.gpa, c.io);
        }
    }

    /// Pre-spawns the first headless `--serve` worker for client-only sessions
    /// (`antigravity`, `mistral-vibe`, `muse-code`) so the first tool call
    /// classifies immediately without paying process/auth startup lag.
    pub fn warm(c: *Classifier) void {
        if (!c.active() or c.config.command != null) return;
        if (!isClientOnlyProvider(c.active_provider)) return;
        _ = c.ensureWorker(&c.workers[0]);
    }

    pub fn enqueueStart(c: *Classifier, id: u64, summary: []const u8, raw_args: []const u8) void {
        if (!c.active()) return;
        const key = c.cacheKey(raw_args);
        if (key) |k| if (c.lookupLabel(k)) |cached| {
            defer c.gpa.free(k);
            const copy = c.gpa.dupe(u8, cached) catch return;
            c.ready.append(c.gpa, .{ .id = id, .label = copy }) catch c.gpa.free(copy);
            return;
        };
        const payload = buildStartRequest(c.gpa, summary, raw_args) catch {
            if (key) |k| c.gpa.free(k);
            return;
        };
        c.enqueue(id, .start, payload, key);
    }

    pub fn enqueueEnd(c: *Classifier, id: u64, ok: bool, elapsed_ms: ?u64, summary: []const u8, label: []const u8, raw_args: []const u8, output: []const u8) void {
        if (!c.active()) return;
        const key = if (label.len == 0) c.cacheKey(raw_args) else null;
        const payload = buildEndRequest(c.gpa, ok, elapsed_ms, summary, label, raw_args, output) catch {
            if (key) |k| c.gpa.free(k);
            return;
        };
        c.enqueue(id, .end, payload, key);
    }

    fn enqueue(c: *Classifier, id: u64, phase: Phase, payload: []u8, key: ?[]u8) void {
        // If an un-sent start request for this call is still queued when
        // the call already finished, drop the stale start.
        if (phase == .end) {
            var i: usize = 0;
            while (i < c.queue.items.len) {
                if (c.queue.items[i].id == id and c.queue.items[i].phase == .start) {
                    const dropped = c.queue.orderedRemove(i);
                    c.gpa.free(dropped.payload);
                    if (dropped.key) |k| c.gpa.free(k);
                } else i += 1;
            }
        }
        // Keep the queue bounded by dropping the oldest queued request.
        if (c.queue.items.len >= max_queue) {
            const oldest = c.queue.orderedRemove(0);
            c.gpa.free(oldest.payload);
            if (oldest.key) |k| c.gpa.free(k);
        }
        // Finished tool rows matter more than in-flight starts: insert `.end`
        // ahead of queued `.start` requests while preserving FIFO within each.
        const req: Request = .{ .id = id, .phase = phase, .payload = payload, .key = key };
        if (phase == .end) {
            var pos: usize = 0;
            while (pos < c.queue.items.len and c.queue.items[pos].phase == .end) pos += 1;
            c.queue.insert(c.gpa, pos, req) catch {
                c.gpa.free(payload);
                if (key) |k| c.gpa.free(k);
                return;
            };
        } else {
            c.queue.append(c.gpa, req) catch {
                c.gpa.free(payload);
                if (key) |k| c.gpa.free(k);
                return;
            };
        }
        c.pumpSend();
    }

    /// Non-blocking poll: drains any completed replies into `out`,
    /// handles child exit, and dispatches the next queued request.
    /// Caller owns `label` and `outcome` slices in `out` when allocated
    /// via `arena`.
    pub fn poll(c: *Classifier, arena: Allocator, out: *std.ArrayList(Result)) void {
        while (c.ready.items.len > 0) {
            const hit = c.ready.orderedRemove(0);
            defer c.gpa.free(hit.label);
            const copy = arena.dupe(u8, hit.label) catch continue;
            out.append(arena, .{ .id = hit.id, .phase = .start, .label = copy, .ok = true }) catch {};
        }
        if (!c.active() and !c.anyChild()) return;
        for (&c.workers) |*w| {
            if (w.child == null) continue;
            c.readAvailable(w);
            while (c.takeLine(w)) |line| {
                defer c.gpa.free(line);
                if (c.handleLine(w, arena, line)) |res| {
                    out.append(arena, res) catch {};
                }
            }
            if (w.stdout_closed) {
                // The child's last words are still in stderr_buf until
                // stop() clears it, so note the failure first.
                if (w.inflight) |req| {
                    w.inflight = null;
                    if (req.key) |k| c.gpa.free(k);
                    c.noteFailure(w);
                    out.append(arena, .{ .id = req.id, .phase = req.phase, .ok = false }) catch {};
                }
                w.stop(c.gpa, c.io);
            }
        }
        c.pumpSend();
    }

    const Target = struct {
        provider: []const u8,
        model: []const u8,
        use_active_endpoint: bool,
        client_only: bool = false,
        thinking_override: ?thinking.Level = null,
    };

    fn resolveTarget(c: *Classifier) Target {
        if (c.config.provider.len > 0) {
            return .{
                .provider = c.config.provider,
                .model = c.config.model,
                .use_active_endpoint = false,
                .client_only = isClientOnlyProvider(c.config.provider),
            };
        }
        // Reuse the user's `task` role when it names a concrete model instead
        // of `auto` (explicit `classify-provider` above still wins).
        if (c.task_model.items.len > 0) {
            const has_provider = c.task_provider.items.len > 0;
            const prov = if (has_provider) c.task_provider.items else c.active_provider;
            return .{
                .provider = prov,
                .model = if (c.config.model.len > 0) c.config.model else c.task_model.items,
                .use_active_endpoint = !has_provider,
                .client_only = isClientOnlyProvider(prov),
                .thinking_override = c.task_thinking,
            };
        }
        if (isClientOnlyProvider(c.active_provider)) {
            if (!c.fallback_checked) {
                c.fallback_checked = true;
                c.fallback_value = if (c.config.fallback) |pick| pick(c.io, c.env) else null;
            }
            if (c.fallback_value) |fb| {
                return .{
                    .provider = fb.provider,
                    .model = if (c.config.model.len > 0) c.config.model else fb.model,
                    .use_active_endpoint = false,
                };
            }
            return .{
                .provider = c.active_provider,
                .model = c.config.model,
                .use_active_endpoint = false,
                .client_only = true,
            };
        }
        return .{
            .provider = c.active_provider,
            .model = if (c.config.model.len > 0) c.config.model else c.active_model,
            .use_active_endpoint = true,
        };
    }

    /// Picks the lowest supported thinking level so reasoning models (such as
    /// `glm-5.3-flash`, where `auto` is `max`) don't spend seconds thinking to
    /// emit a 5-word JSON label.
    fn fastestThinking(provider: []const u8, protocol: []const u8, model: []const u8) ?[]const u8 {
        if (provider.len == 0 or std.mem.eql(u8, provider, "custom")) return null;
        const wire: thinking.Wire = .{
            .anthropic = std.mem.eql(u8, protocol, "anthropic"),
            .responses = std.mem.eql(u8, protocol, "responses"),
        };
        const levels = thinking.offered(provider, wire, model);
        if (thinking.supports(levels, .off)) return "off";
        if (thinking.supports(levels, .minimal)) return "minimal";
        if (thinking.supports(levels, .low)) return "low";
        return null;
    }

    /// The `--serve` argv for one classifier child. A session on a custom
    /// endpoint passes its base URL and protocol, since `--provider custom`
    /// is not a catalog id the child could resolve.
    fn childArgs(c: *Classifier, provider: []const u8, model: []const u8, use_active_endpoint: bool, thinking_override: ?thinking.Level, buf: *[20][]const u8) []const []const u8 {
        var n: usize = 0;
        buf[n] = @import("platform").ownExe();
        n += 1;
        buf[n] = "--serve";
        n += 1;
        buf[n] = "--json-object";
        n += 1;
        buf[n] = "--max-tokens";
        n += 1;
        const want_protocol = if (use_active_endpoint) c.active_protocol else "chat";
        const fast_level = if (thinking_override) |lvl| (if (lvl != .auto) @tagName(lvl) else fastestThinking(provider, want_protocol, model)) else fastestThinking(provider, want_protocol, model);
        buf[n] = if (fast_level != null and std.mem.eql(u8, fast_level.?, "off")) "128" else "256";
        n += 1;
        if (fast_level) |level| {
            buf[n] = "--thinking";
            n += 1;
            buf[n] = level;
            n += 1;
        }
        if (provider.len > 0 and !std.mem.eql(u8, provider, "custom")) {
            buf[n] = "--provider";
            n += 1;
            buf[n] = provider;
            n += 1;
        }
        // A session launched with --base-url (or a saved custom endpoint)
        // keeps its endpoint in the child; classify-provider or a fallback
        // provider replaces it.
        if (use_active_endpoint and c.active_base.len > 0) {
            buf[n] = "--base-url";
            n += 1;
            buf[n] = c.active_base;
            n += 1;
            if (c.active_protocol.len > 0) {
                buf[n] = "--protocol";
                n += 1;
                buf[n] = c.active_protocol;
                n += 1;
            }
        }
        if (model.len > 0) {
            buf[n] = "--model";
            n += 1;
            buf[n] = model;
            n += 1;
        }
        return buf[0..n];
    }

    fn ensureWorker(c: *Classifier, w: *Worker) bool {
        if (!c.active()) return false;
        const target = if (c.config.command == null) c.resolveTarget() else Target{
            .provider = c.config.provider,
            .model = c.config.model,
            .use_active_endpoint = false,
        };
        if (c.config.command == null and target.client_only) {
            c.disabled = true;
            c.warning = "classify: this provider can't run headless without tools; set cin settings set classify-provider <id> (and classify-model)";
            return false;
        }
        const want_provider = target.provider;
        const want_model = target.model;
        const want_base = if (target.use_active_endpoint) c.active_base else "";
        const want_protocol = if (target.use_active_endpoint) c.active_protocol else "";
        if (w.child != null) {
            // Restart only between requests when the user switched models
            // or the session's endpoint moved.
            if (w.inflight == null and
                c.config.command == null and
                (!std.mem.eql(u8, w.spawn_provider.items, want_provider) or
                    !std.mem.eql(u8, w.spawn_model.items, want_model) or
                    !std.mem.eql(u8, w.spawn_base.items, want_base) or
                    !std.mem.eql(u8, w.spawn_protocol.items, want_protocol)))
            {
                w.stop(c.gpa, c.io);
            } else return true;
        }

        var child_env = c.env.clone(c.gpa) catch return false;
        defer child_env.deinit();
        child_env.put("SAIREN_TRACE", "0") catch {};
        child_env.put("SAIREN_CLASSIFY", "0") catch {};

        var argv_buf: [20][]const u8 = undefined;
        const argv: []const []const u8 = if (c.config.command) |cmd| cmd else childArgs(c, want_provider, want_model, target.use_active_endpoint, target.thinking_override, &argv_buf);

        w.child = std.process.spawn(c.io, .{
            .argv = argv,
            .environ_map = &child_env,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
            .pgid = if (comptime platform.is_windows) null else 0,
        }) catch {
            c.noteFailure(w);
            return false;
        };
        w.stdout_closed = false;
        w.stderr_closed = false;
        w.system_sent = false;
        w.stdout_buf.clearRetainingCapacity();
        w.stderr_buf.clearRetainingCapacity();
        w.spawn_provider.clearRetainingCapacity();
        w.spawn_provider.appendSlice(c.gpa, want_provider) catch {};
        w.spawn_model.clearRetainingCapacity();
        w.spawn_model.appendSlice(c.gpa, want_model) catch {};
        w.spawn_base.clearRetainingCapacity();
        w.spawn_base.appendSlice(c.gpa, want_base) catch {};
        w.spawn_protocol.clearRetainingCapacity();
        w.spawn_protocol.appendSlice(c.gpa, want_protocol) catch {};
        return true;
    }

    fn noteFailure(c: *Classifier, w: *const Worker) void {
        c.failures += 1;
        if (c.failures < max_failures or c.disabled) return;
        c.disabled = true;
        // Silence here would look like the feature never existed: name what
        // the child said once, then stop asking.
        const raw = std.mem.trim(u8, w.stderr_buf.items, " \t\r\n");
        const line = std.mem.trim(u8, raw[0 .. std.mem.findScalar(u8, raw, '\n') orelse raw.len], " \t\r");
        const said = clipHead(line, 200);
        c.warning = if (said.len > 0)
            std.fmt.bufPrint(&c.warning_buf, "classify: stopped after {d} failures: {s}", .{ max_failures, said }) catch
                "classify: stopped after repeated failures; set classify-provider and classify-model, or turn classify off"
        else
            "classify: stopped after repeated failures; set classify-provider and classify-model, or turn classify off";
    }

    /// Picks an idle worker, preferring an already-spawned one before lazily
    /// starting a second worker for overlapping tool calls.
    fn pickIdleWorker(c: *Classifier) ?*Worker {
        for (&c.workers) |*w| {
            if (w.child != null and w.inflight == null) return w;
        }
        for (&c.workers) |*w| {
            if (w.inflight == null) return w;
        }
        return null;
    }

    fn pumpSend(c: *Classifier) void {
        if (!c.active()) {
            // Turned off mid-session: drop what was waiting and let idle
            // children go; busy ones stop after their reply lands.
            for (c.queue.items) |req| {
                c.gpa.free(req.payload);
                if (req.key) |k| c.gpa.free(k);
            }
            c.queue.clearRetainingCapacity();
            for (&c.workers) |*w| if (w.inflight == null) w.stop(c.gpa, c.io);
            return;
        }
        while (c.queue.items.len > 0) {
            const w = c.pickIdleWorker() orelse return;
            if (!c.ensureWorker(w)) {
                if (c.disabled) {
                    for (c.queue.items) |req| {
                        c.gpa.free(req.payload);
                        if (req.key) |k| c.gpa.free(k);
                    }
                    c.queue.clearRetainingCapacity();
                }
                return;
            }
            const req = c.queue.orderedRemove(0);
            defer c.gpa.free(req.payload);
            var line: Writer.Allocating = .init(c.gpa);
            defer line.deinit();
            const out = &line.writer;
            out.writeAll("{\"reset\":true") catch {
                if (req.key) |k| c.gpa.free(k);
                return;
            };
            if (!w.system_sent) json.field(out, "system", system_prompt) catch {
                if (req.key) |k| c.gpa.free(k);
                return;
            };
            json.field(out, "prompt", req.payload) catch {
                if (req.key) |k| c.gpa.free(k);
                return;
            };
            out.writeAll("}\n") catch {
                if (req.key) |k| c.gpa.free(k);
                return;
            };

            const stdin = w.child.?.stdin orelse {
                if (req.key) |k| c.gpa.free(k);
                w.stop(c.gpa, c.io);
                c.noteFailure(w);
                continue;
            };
            stdin.writeStreamingAll(c.io, line.written()) catch {
                if (req.key) |k| c.gpa.free(k);
                w.stop(c.gpa, c.io);
                c.noteFailure(w);
                continue;
            };
            w.system_sent = true;
            w.inflight = .{ .id = req.id, .phase = req.phase, .key = req.key };
        }
    }

    fn readAvailable(c: *Classifier, w: *Worker) void {
        const child = &(w.child orelse return);
        var fds: [2]posix.pollfd = .{
            .{ .fd = if (!w.stdout_closed and child.stdout != null) platform.fdOfHandle(child.stdout.?.handle) else -1, .events = posix.POLL.IN, .revents = 0 },
            .{ .fd = if (!w.stderr_closed and child.stderr != null) platform.fdOfHandle(child.stderr.?.handle) else -1, .events = posix.POLL.IN, .revents = 0 },
        };
        if (fds[0].fd < 0 and fds[1].fd < 0) return;
        // Loop while data is immediately readable so a full reply arrives in one poll.
        while (true) {
            fds[0].revents = 0;
            fds[1].revents = 0;
            const ready = posix.poll(&fds, 0) catch return;
            if (ready == 0) return;
            var progressed = false;
            if (fds[0].revents != 0) {
                var buf: [4096]u8 = undefined;
                const n = posix.read(fds[0].fd, &buf) catch 0;
                if (n == 0) {
                    w.stdout_closed = true;
                    fds[0].fd = -1;
                } else {
                    progressed = true;
                    if (w.stdout_buf.items.len + n <= max_line_bytes) {
                        w.stdout_buf.appendSlice(c.gpa, buf[0..n]) catch {};
                    } else {
                        w.stdout_buf.clearRetainingCapacity();
                    }
                }
            }
            if (fds[1].revents != 0) {
                var buf: [1024]u8 = undefined;
                const n = posix.read(fds[1].fd, &buf) catch 0;
                if (n == 0) {
                    w.stderr_closed = true;
                    fds[1].fd = -1;
                } else {
                    progressed = true;
                    // Discard stderr after a small cap so the pipe never blocks the child.
                    if (w.stderr_buf.items.len < 4096) {
                        const keep = @min(n, 4096 - w.stderr_buf.items.len);
                        w.stderr_buf.appendSlice(c.gpa, buf[0..keep]) catch {};
                    }
                }
            }
            if (!progressed) return;
        }
    }

    fn takeLine(c: *Classifier, w: *Worker) ?[]u8 {
        const nl = std.mem.findScalar(u8, w.stdout_buf.items, '\n') orelse return null;
        const line = c.gpa.dupe(u8, w.stdout_buf.items[0..nl]) catch return null;
        w.stdout_buf.replaceRangeAssumeCapacity(0, nl + 1, &.{});
        return line;
    }

    fn handleLine(c: *Classifier, w: *Worker, arena: Allocator, raw: []const u8) ?Result {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) return null;
        const ServeEvent = struct {
            type: []const u8 = "",
            text: []const u8 = "",
        };
        const ev = std.json.parseFromSliceLeaky(ServeEvent, arena, line, .{ .ignore_unknown_fields = true }) catch return null;
        if (std.mem.eql(u8, ev.type, "turn")) {
            const req = w.inflight orelse return null;
            w.inflight = null;
            defer if (req.key) |k| c.gpa.free(k);
            c.failures = 0;
            const parsed = parseReply(arena, ev.text);
            if (req.key) |k| if (parsed.label.len > 0) c.rememberLabel(k, parsed.label);
            return .{
                .id = req.id,
                .phase = req.phase,
                .label = parsed.label,
                .outcome = parsed.outcome,
                .ok = parsed.label.len > 0 or parsed.outcome.len > 0,
            };
        }
        if (std.mem.eql(u8, ev.type, "error")) {
            const req = w.inflight orelse return null;
            w.inflight = null;
            if (req.key) |k| c.gpa.free(k);
            c.noteFailure(w);
            return .{ .id = req.id, .phase = req.phase, .ok = false };
        }
        return null;
    }
};

/// Pulls the `script`, `CommandLine`, or `command` string out of tool call
/// JSON arguments, falling back to the raw trimmed text when not valid JSON.
pub fn extractScript(arena: Allocator, raw_args: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, raw_args, " \t\r\n");
    if (trimmed.len == 0) return "";
    if (trimmed[0] != '{') return trimmed;
    const Args = struct {
        script: ?[]const u8 = null,
        command: ?[]const u8 = null,
        CommandLine: ?[]const u8 = null,
        query: ?[]const u8 = null,
    };
    const parsed = std.json.parseFromSliceLeaky(Args, arena, trimmed, .{ .ignore_unknown_fields = true }) catch return trimmed;
    if (parsed.script) |s| return std.mem.trim(u8, s, " \t\r\n");
    if (parsed.CommandLine) |s| return std.mem.trim(u8, s, " \t\r\n");
    if (parsed.command) |s| return std.mem.trim(u8, s, " \t\r\n");
    if (parsed.query) |s| return std.mem.trim(u8, s, " \t\r\n");
    return trimmed;
}

pub fn buildStartRequest(gpa: Allocator, summary: []const u8, raw_args: []const u8) ![]u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const script = extractScript(arena.allocator(), raw_args);
    var out: Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const w = &out.writer;
    try w.writeAll("PHASE: start\nTOOL: execute\n");
    if (summary.len > 0) try w.print("SUMMARY: {s}\n", .{clipHead(summary, 240)});
    if (script.len > 0 and !std.mem.eql(u8, std.mem.trim(u8, summary, " \t\r\n"), script)) {
        try w.print("SCRIPT:\n{s}", .{clipHead(script, max_script_start)});
    }
    return out.toOwnedSlice();
}

pub fn buildEndRequest(gpa: Allocator, ok: bool, elapsed_ms: ?u64, summary: []const u8, label: []const u8, raw_args: []const u8, output: []const u8) ![]u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const script = if (label.len == 0) extractScript(arena.allocator(), raw_args) else "";
    var out: Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const w = &out.writer;
    try w.print("PHASE: end\nTOOL: execute\nSTATUS: {s}\n", .{if (ok) "ok" else "failed"});
    if (elapsed_ms) |ms| try w.print("DURATION: {d}ms\n", .{ms});
    if (summary.len > 0 and label.len == 0) try w.print("SUMMARY: {s}\n", .{clipHead(summary, 240)});
    if (label.len > 0) try w.print("LABEL: {s}\n", .{clipHead(label, max_label_bytes)});
    if (script.len > 0) try w.print("SCRIPT:\n{s}\n", .{clipHead(script, max_script_end)});
    if (output.len > 0) try w.print("OUTPUT:\n{s}", .{clipTail(output, max_output_end)});
    return out.toOwnedSlice();
}

pub const ParsedReply = struct {
    label: []const u8 = "",
    outcome: []const u8 = "",
};

/// Parses strict JSON, markdown-fenced JSON, complete fields from a
/// truncated/malformed JSON object, or a bare short non-JSON line.
/// Never leaks raw JSON fragments or fences into `label`.
pub fn parseReply(arena: Allocator, text: []const u8) ParsedReply {
    var body = std.mem.trim(u8, text, " \t\r\n");
    var fenced = false;
    if (std.mem.startsWith(u8, body, "```")) {
        fenced = true;
        if (std.mem.findScalar(u8, body, '\n')) |nl| {
            body = body[nl + 1 ..];
            if (std.mem.findLast(u8, body, "```")) |close| {
                body = body[0..close];
            }
            body = std.mem.trim(u8, body, " \t\r\n");
        } else {
            return .{};
        }
    }
    if (body.len == 0) return .{};
    const Reply = struct {
        label: ?[]const u8 = null,
        outcome: ?[]const u8 = null,
    };
    var search_from: usize = 0;
    while (std.mem.findScalarPos(u8, body, search_from, '{')) |start| {
        if (findJsonObjectEnd(body, start)) |end| {
            if (std.json.parseFromSliceLeaky(Reply, arena, body[start .. end + 1], .{ .ignore_unknown_fields = true })) |r| {
                return .{
                    .label = sanitize(arena, r.label orelse "", max_label_bytes),
                    .outcome = sanitize(arena, r.outcome orelse "", max_outcome_bytes),
                };
            } else |_| {}
        }
        const partial = parsePartialObject(arena, body[start..]);
        if (partial.label.len > 0 or partial.outcome.len > 0) return partial;
        search_from = start + 1;
    }
    if (fenced or looksLikeJson(body)) return .{};
    return .{ .label = sanitize(arena, body, max_label_bytes) };
}

fn looksLikeJson(body: []const u8) bool {
    if (body.len == 0) return true;
    switch (body[0]) {
        '{', '}', '[', ']' => return true,
        else => {},
    }
    return std.mem.findScalar(u8, body, '{') != null or
        std.mem.find(u8, body, "\"label\"") != null or
        std.mem.find(u8, body, "\"outcome\"") != null;
}

/// Finds the index of the `}` matching the `{` at `start`, ignoring braces
/// inside JSON strings. Returns null if the object is truncated or unbalanced.
fn findJsonObjectEnd(s: []const u8, start: usize) ?usize {
    if (start >= s.len or s[start] != '{') return null;
    var depth: usize = 0;
    var in_string = false;
    var escaped = false;
    var i = start;
    while (i < s.len) : (i += 1) {
        const ch = s[i];
        if (in_string) {
            if (escaped) {
                escaped = false;
            } else if (ch == '\\') {
                escaped = true;
            } else if (ch == '"') {
                in_string = false;
            }
            continue;
        }
        switch (ch) {
            '"' => in_string = true,
            '{' => depth += 1,
            '}' => {
                depth -= 1;
                if (depth == 0) return i;
            },
            else => {},
        }
    }
    return null;
}

/// Recovers complete `"label"` and `"outcome"` string fields from a
/// truncated or slightly malformed JSON object. Unclosed string values are
/// dropped so cut-off fragments never reach the UI.
fn parsePartialObject(arena: Allocator, s: []const u8) ParsedReply {
    var out: ParsedReply = .{};
    var i: usize = 0;
    while (i < s.len and s[i] != '{') : (i += 1) {}
    if (i >= s.len) return out;
    i += 1;
    while (i < s.len) {
        skipJsonWs(s, &i);
        if (i >= s.len or s[i] == '}') break;
        if (s[i] != '"') break;
        const key_end = jsonStringEnd(s, i) orelse break;
        const key = std.json.parseFromSliceLeaky([]const u8, arena, s[i..key_end], .{}) catch break;
        i = key_end;
        skipJsonWs(s, &i);
        if (i >= s.len or s[i] != ':') break;
        i += 1;
        skipJsonWs(s, &i);
        if (i >= s.len) break;
        if (s[i] == '"') {
            const val_end = jsonStringEnd(s, i) orelse break;
            var after = val_end;
            skipJsonWs(s, &after);
            // Reject unescaped quotes inside malformed strings (e.g. "Run "foo"").
            if (after < s.len and s[after] != ',' and s[after] != '}') break;
            if (std.json.parseFromSliceLeaky([]const u8, arena, s[i..val_end], .{})) |val| {
                if (std.mem.eql(u8, key, "label")) {
                    out.label = sanitize(arena, val, max_label_bytes);
                } else if (std.mem.eql(u8, key, "outcome")) {
                    out.outcome = sanitize(arena, val, max_outcome_bytes);
                }
            } else |_| {}
            i = after;
        } else {
            if (!skipJsonValue(s, &i)) break;
            skipJsonWs(s, &i);
        }
        if (i < s.len and s[i] == ',') {
            i += 1;
            continue;
        }
        break;
    }
    return out;
}

fn skipJsonWs(s: []const u8, i: *usize) void {
    while (i.* < s.len and std.mem.findScalar(u8, " \t\r\n", s[i.*]) != null) : (i.* += 1) {}
}

/// Returns the index just past the closing `"` of the JSON string starting at
/// `start`, or null if truncated.
fn jsonStringEnd(s: []const u8, start: usize) ?usize {
    if (start >= s.len or s[start] != '"') return null;
    var i = start + 1;
    var escaped = false;
    while (i < s.len) : (i += 1) {
        const ch = s[i];
        if (escaped) {
            escaped = false;
        } else if (ch == '\\') {
            escaped = true;
        } else if (ch == '"') {
            return i + 1;
        } else if (ch < 0x20) {
            return null;
        }
    }
    return null;
}

fn skipJsonValue(s: []const u8, i: *usize) bool {
    var depth: usize = 0;
    while (i.* < s.len) {
        switch (s[i.*]) {
            '"' => {
                i.* = jsonStringEnd(s, i.*) orelse return false;
                continue;
            },
            '{', '[' => depth += 1,
            '}', ']' => {
                if (depth == 0) return true;
                depth -= 1;
            },
            ',' => if (depth == 0) return true,
            else => {},
        }
        i.* += 1;
    }
    return false;
}

fn sanitize(arena: Allocator, raw: []const u8, max_bytes: usize) []const u8 {
    var buf: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    var pending_space = false;
    while (i < raw.len and buf.items.len < max_bytes) {
        const ch = raw[i];
        // Skip CSI / OSC ANSI escapes if any slipped in.
        if (ch == 0x1b and i + 1 < raw.len) {
            i += 2;
            if (raw[i - 1] == '[') {
                while (i < raw.len and (raw[i] < 0x40 or raw[i] > 0x7e)) i += 1;
                if (i < raw.len) i += 1;
            } else if (raw[i - 1] == ']') {
                while (i < raw.len and raw[i] != 0x07) {
                    if (raw[i] == 0x1b and i + 1 < raw.len and raw[i + 1] == '\\') {
                        i += 2;
                        break;
                    }
                    i += 1;
                }
                if (i < raw.len and raw[i] == 0x07) i += 1;
            }
            continue;
        }
        if (ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n') {
            pending_space = buf.items.len > 0;
            i += 1;
            continue;
        }
        if (ch < 0x20 or ch == 0x7f) {
            i += 1;
            continue;
        }
        const seq_len = std.unicode.utf8ByteSequenceLength(ch) catch 1;
        if (i + seq_len > raw.len) break;
        const extra = @as(usize, @intFromBool(pending_space)) + seq_len;
        if (buf.items.len + extra > max_bytes) break;
        if (pending_space) buf.append(arena, ' ') catch return "";
        pending_space = false;
        buf.appendSlice(arena, raw[i .. i + seq_len]) catch return "";
        i += seq_len;
    }
    return buf.items;
}

pub fn clipHead(s: []const u8, max_bytes: usize) []const u8 {
    if (s.len <= max_bytes) return s;
    var end = max_bytes;
    while (end > 0 and s[end] & 0xC0 == 0x80) end -= 1;
    return s[0..end];
}

pub fn clipTail(s: []const u8, max_bytes: usize) []const u8 {
    if (s.len <= max_bytes) return s;
    var start = s.len - max_bytes;
    while (start < s.len and s[start] & 0xC0 == 0x80) start += 1;
    return s[start..];
}

const testing = std.testing;

test "parseReply handles strict JSON, fenced JSON, ANSI, and bare text" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const strict = parseReply(a, "{\"label\":\"Sync scene3d tests\",\"outcome\":\"build.zig fmt passed\"}");
    try testing.expectEqualStrings("Sync scene3d tests", strict.label);
    try testing.expectEqualStrings("build.zig fmt passed", strict.outcome);

    const fenced = parseReply(a, "```json\n{\"label\":\"Run\\n\\u001b[31mtests\\u001b[0m\",\"outcome\":\"1 failed\"}\n```");
    try testing.expectEqualStrings("Run tests", fenced.label);
    try testing.expectEqualStrings("1 failed", fenced.outcome);

    const bare = parseReply(a, "  Check formatting\n\n");
    try testing.expectEqualStrings("Check formatting", bare.label);
    try testing.expectEqualStrings("", bare.outcome);
}

test "parseReply never leaks truncated or malformed JSON fragments as labels" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Truncated mid-object or mid-label: drop instead of displaying raw JSON.
    for ([_][]const u8{
        "{\"",
        "{\"label\":\"Inspect stamina and adapter",
        "{\"label\":\"Read field adapter lifecycle secti",
        "{\"label\":\"Inspecting damage and teleport cod",
        "```json\n{\"label\":\"Inspect stamina",
        "```json",
        "Here you go: {\"label\":\"Half",
        "{\"label\":\"Run \"foo\" tests\"}",
        "\"label\": \"orphan",
        "[]",
        "",
    }) |bad| {
        const parsed = parseReply(a, bad);
        try testing.expectEqualStrings("", parsed.label);
        try testing.expectEqualStrings("", parsed.outcome);
    }

    // Complete label preserved when outcome is cut off.
    const cut_outcome = parseReply(a, "{\"label\":\"Inspect stamina\",\"outcome\":\"found 2");
    try testing.expectEqualStrings("Inspect stamina", cut_outcome.label);
    try testing.expectEqualStrings("", cut_outcome.outcome);

    // Missing closing brace or trailing comma still recovers complete fields.
    const no_brace = parseReply(a, "{\"label\":\"Sync scene3d tests\",\"outcome\":\"build.zig fmt passed\"");
    try testing.expectEqualStrings("Sync scene3d tests", no_brace.label);
    try testing.expectEqualStrings("build.zig fmt passed", no_brace.outcome);

    const trailing_comma = parseReply(a, "{\"label\":\"Run unit tests\",}");
    try testing.expectEqualStrings("Run unit tests", trailing_comma.label);
    try testing.expectEqualStrings("", trailing_comma.outcome);

    // Balanced object matching skips trailing braces in surrounding prose.
    const wrapped = parseReply(a, "Result: {\"label\":\"Parse {config}\",\"outcome\":\"ok\"} (note: {x})");
    try testing.expectEqualStrings("Parse {config}", wrapped.label);
    try testing.expectEqualStrings("ok", wrapped.outcome);
}

test "extractScript unwraps JSON execute arguments" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expectEqualStrings("zig build test", extractScript(a, "{\"script\":\"zig build test\\n\"}"));
    try testing.expectEqualStrings("git status", extractScript(a, "{\"CommandLine\":\"git status\"}"));
    try testing.expectEqualStrings("ls -la", extractScript(a, "{\"command\":\"ls -la\"}"));
    try testing.expectEqualStrings("raw text", extractScript(a, "raw text"));
}

test "client-only providers disable classifier with a warning instead of failing silently" {
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    var c = Classifier.init(testing.allocator, testing.io, &env, .{ .enabled = true });
    defer c.deinit();
    c.setActiveModel("antigravity", "gemini-helium");
    c.enqueueStart(c.allocId(), "git log", "{\"CommandLine\":\"git log\"}");
    try testing.expect(c.disabled);
    const w = c.takeWarning().?;
    try testing.expect(std.mem.find(u8, w, "classify-provider") != null);
    try testing.expect(c.takeWarning() == null);
}

test "applySettings enables, disables and retries from the settings panel" {
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    var c = Classifier.init(testing.allocator, testing.io, &env, .{ .enabled = false });
    defer c.deinit();
    c.disabled = true;
    c.failures = max_failures;
    c.warning = "classify: stopped";
    c.warning_sent = true;

    c.applySettings(&env, true, "groq", "fast-m");
    try testing.expect(c.active());
    try testing.expectEqualStrings("groq", c.config.provider);
    try testing.expectEqualStrings("fast-m", c.config.model);
    try testing.expect(c.takeWarning() == null);

    c.applySettings(&env, false, "", "");
    try testing.expect(!c.active());
    c.config.enabled = true;
    try testing.expect(c.inFlight() == false);
}

test "a custom endpoint reaches the classifier child instead of an unknown provider" {
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    var c = Classifier.init(testing.allocator, testing.io, &env, .{ .enabled = true });
    defer c.deinit();
    c.setActiveModel("custom", "mock-1");
    c.setActiveEndpoint("http://127.0.0.1:9/v1", "anthropic");
    var buf: [20][]const u8 = undefined;
    const custom = c.resolveTarget();
    try testing.expect(custom.use_active_endpoint);
    const args = c.childArgs(custom.provider, custom.model, custom.use_active_endpoint, custom.thinking_override, &buf);
    try testing.expect(argAfter(args, "--provider") == null);
    try testing.expectEqualStrings("http://127.0.0.1:9/v1", argAfter(args, "--base-url").?);
    try testing.expectEqualStrings("anthropic", argAfter(args, "--protocol").?);

    // A catalog session still names its provider, plus its resolved base.
    c.setActiveModel("claude", "claude-sonnet-5-6");
    c.setActiveEndpoint("https://api.anthropic.com/v1", "anthropic");
    const catalog_t = c.resolveTarget();
    const catalog = c.childArgs(catalog_t.provider, catalog_t.model, catalog_t.use_active_endpoint, catalog_t.thinking_override, &buf);
    try testing.expectEqualStrings("claude", argAfter(catalog, "--provider").?);
    try testing.expectEqualStrings("https://api.anthropic.com/v1", argAfter(catalog, "--base-url").?);
    // An explicit classify-provider replaces the session's endpoint and model.
    c.config.provider = "groq";
    const chosen_t = c.resolveTarget();
    try testing.expect(!chosen_t.use_active_endpoint);
    try testing.expectEqualStrings("", chosen_t.model);
    const chosen = c.childArgs(chosen_t.provider, chosen_t.model, chosen_t.use_active_endpoint, chosen_t.thinking_override, &buf);
    try testing.expectEqualStrings("groq", argAfter(chosen, "--provider").?);
    try testing.expect(argAfter(chosen, "--base-url") == null);
    try testing.expect(argAfter(chosen, "--model") == null);
}

fn stubFallback(_: Io, _: *const std.process.Environ.Map) ?Fallback {
    return .{ .provider = "opencode-go", .model = "glm-5.3-flash" };
}

test "client-only session falls back to a signed-in direct provider without leaking model or endpoint" {
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    var c = Classifier.init(testing.allocator, testing.io, &env, .{ .enabled = true, .fallback = stubFallback });
    defer c.deinit();
    c.setActiveModel("antigravity", "gemini-helium");
    c.setActiveEndpoint("https://example.invalid/v1", "chat");

    const t = c.resolveTarget();
    try testing.expect(!t.client_only);
    try testing.expect(!t.use_active_endpoint);
    try testing.expectEqualStrings("opencode-go", t.provider);
    try testing.expectEqualStrings("glm-5.3-flash", t.model);

    var buf: [20][]const u8 = undefined;
    const args = c.childArgs(t.provider, t.model, t.use_active_endpoint, t.thinking_override, &buf);
    try testing.expectEqualStrings("opencode-go", argAfter(args, "--provider").?);
    try testing.expectEqualStrings("glm-5.3-flash", argAfter(args, "--model").?);
    try testing.expectEqualStrings("low", argAfter(args, "--thinking").?);
    try testing.expectEqualStrings("off", Classifier.fastestThinking("deepseek", "chat", "deepseek-flash").?);
    try testing.expectEqualStrings("low", Classifier.fastestThinking("google", "chat", "gemini-flash-latest").?);
    try testing.expect(argAfter(args, "--base-url") == null);

    // An explicit client-only classify-provider is never overridden by fallback.
    c.config.provider = "antigravity";
    const explicit = c.resolveTarget();
    try testing.expect(explicit.client_only);
}

test "switching off a disabled client-only provider re-enables classifier" {
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    var c = Classifier.init(testing.allocator, testing.io, &env, .{ .enabled = true, .fallback = null });
    defer c.deinit();
    c.setActiveModel("antigravity", "gemini-helium");
    c.enqueueStart(c.allocId(), "ls", "{\"CommandLine\":\"ls\"}");
    try testing.expect(c.disabled);
    try testing.expect(c.takeWarning() != null);

    c.setActiveModel("opencode-go", "glm-5.3-flash");
    try testing.expect(!c.disabled);
    try testing.expect(c.active());
    try testing.expect(c.takeWarning() == null);
}

test "defaultFallback picks opencode-go and skips heavy plan and client-only providers" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const xdg = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(xdg);
    try tmp.dir.createDirPath(testing.io, "sairen");

    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try env.put("XDG_CONFIG_HOME", xdg);

    // Only client-only and heavy plan providers signed in -> no auto fallback.
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "sairen/auth.json",
        .data = "{\"default\":\"antigravity\",\"providers\":{\"antigravity\":{\"type\":\"oauth\",\"access\":\"a\"},\"claude\":{\"type\":\"oauth\",\"access\":\"c\"},\"chatgpt\":{\"type\":\"oauth\",\"access\":\"g\"}}}",
    });
    try testing.expect(defaultFallback(testing.io, &env) == null);

    // Adding opencode-go enables automatic fallback to glm-5.3-flash.
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "sairen/auth.json",
        .data = "{\"default\":\"antigravity\",\"providers\":{\"antigravity\":{\"type\":\"oauth\",\"access\":\"a\"},\"opencode-go\":{\"type\":\"api_key\",\"key\":\"k\"}}}",
    });
    const fb = defaultFallback(testing.io, &env).?;
    try testing.expectEqualStrings("opencode-go", fb.provider);
    try testing.expectEqualStrings("glm-5.3-flash", fb.model);
}

test "classifier warns once with the child's words after repeated failures" {
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    const mock = [_][]const u8{ if (comptime platform.is_windows) platform.bash(testing.io) else "/bin/sh", "-c", "echo 'not signed in to claude: run cin login claude' >&2; exit 1" };
    var c = Classifier.init(testing.allocator, testing.io, &env, .{ .enabled = true, .command = &mock });
    defer c.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var results: std.ArrayList(Result) = .empty;
    for (0..max_failures) |_| {
        const id = c.allocId();
        c.enqueueStart(id, "ls", "{\"script\":\"ls\"}");
        var tries: usize = 0;
        while (results.items.len == 0 and tries < 200) : (tries += 1) {
            c.poll(arena.allocator(), &results);
            if (results.items.len == 0) c.poll(arena.allocator(), &results);
            if (results.items.len == 0) try testing.io.sleep(.fromMilliseconds(10), .awake);
        }
        _ = results.pop();
    }
    try testing.expect(c.disabled);
    const warning = c.takeWarning().?;
    try testing.expect(std.mem.find(u8, warning, "not signed in to claude") != null);
    try testing.expect(c.takeWarning() == null);
}

test "build requests include phase, status, summary, and clipped tail" {
    const start = try buildStartRequest(testing.allocator, "zig build", "{\"script\":\"zig build test\"}");
    defer testing.allocator.free(start);
    try testing.expect(std.mem.find(u8, start, "PHASE: start") != null);
    try testing.expect(std.mem.find(u8, start, "SUMMARY: zig build") != null);
    try testing.expect(std.mem.find(u8, start, "zig build test") != null);

    const end = try buildEndRequest(testing.allocator, false, 1100, "m.verify scene3d", "Run scene3d tests", "{\"script\":\"zig build test-scene3d\"}", "line1\n+- run python3 failure");
    defer testing.allocator.free(end);
    try testing.expect(std.mem.find(u8, end, "STATUS: failed") != null);
    try testing.expect(std.mem.find(u8, end, "DURATION: 1100ms") != null);
    try testing.expect(std.mem.find(u8, end, "LABEL: Run scene3d tests") != null);
    try testing.expect(std.mem.find(u8, end, "+- run python3 failure") != null);
}

test "enqueueEnd supersedes queued start and jumps ahead of other starts" {
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    // Mark all worker slots busy so requests stay queued for inspection.
    var c = Classifier.init(testing.allocator, testing.io, &env, .{ .enabled = false });
    defer c.deinit();
    for (&c.workers, 1..) |*w, i| w.inflight = .{ .id = i, .phase = .start };
    c.config.enabled = true;
    c.enqueueStart(10, "cmd-a", "{\"script\":\"echo a\"}");
    c.enqueueStart(11, "cmd-b", "{\"script\":\"echo b\"}");
    try testing.expectEqual(@as(usize, 2), c.queue.items.len);
    c.enqueueEnd(10, true, 500, "cmd-a", "", "{\"script\":\"echo a\"}", "a");
    try testing.expectEqual(@as(usize, 2), c.queue.items.len);
    try testing.expectEqual(Phase.end, c.queue.items[0].phase);
    try testing.expectEqual(@as(u64, 10), c.queue.items[0].id);
    try testing.expectEqual(Phase.start, c.queue.items[1].phase);
    try testing.expectEqual(@as(u64, 11), c.queue.items[1].id);
}

test "two-worker pool overlaps slow mock classification requests" {
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    const mock = [_][]const u8{
        if (comptime platform.is_windows) platform.bash(testing.io) else "/bin/sh",
        "-c",
        \\while IFS= read -r line; do
        \\  sleep 0.25
        \\  printf '%s\n' '{"type":"turn","text":"{\"label\":\"Mocked check\"}"}'
        \\done
        ,
    };
    var c = Classifier.init(testing.allocator, testing.io, &env, .{ .enabled = true, .command = &mock });
    defer c.deinit();
    const t0 = std.Io.Clock.awake.now(testing.io);
    c.enqueueStart(1, "job 1", "{\"script\":\"echo 1\"}");
    c.enqueueStart(2, "job 2", "{\"script\":\"echo 2\"}");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var results: std.ArrayList(Result) = .empty;
    while (results.items.len < 2) {
        c.poll(arena.allocator(), &results);
        if (results.items.len < 2) try testing.io.sleep(.fromMilliseconds(10), .awake);
    }
    const elapsed_ms = t0.durationTo(std.Io.Clock.awake.now(testing.io)).toMilliseconds();
    // Serial 1-worker would take >= 500ms; 2 workers finish near ~250ms.
    try testing.expect(elapsed_ms < 450);
    try testing.expect(c.workers[0].child != null and c.workers[1].child != null);
}

test "Config.fromSettings respects saved values and env overrides" {
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();

    const saved_on = Config.fromSettings(true, "groq", "fast-m", &env);
    try testing.expect(saved_on.enabled);
    try testing.expectEqualStrings("groq", saved_on.provider);
    try testing.expectEqualStrings("fast-m", saved_on.model);

    try env.put("SAIREN_CLASSIFY", "0");
    const env_off = Config.fromSettings(true, "groq", "fast-m", &env);
    try testing.expect(!env_off.enabled);

    _ = env.swapRemove("SAIREN_CLASSIFY");
    try env.put("SAIREN_CLASSIFY_MODEL", "override-m");
    const env_model = Config.fromSettings(false, "", "", &env);
    try testing.expect(env_model.enabled);
    try testing.expectEqualStrings("override-m", env_model.model);
}

test "persistent classifier communicates with a mock --serve JSONL subprocess" {
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    const mock = [_][]const u8{
        if (comptime platform.is_windows) platform.bash(testing.io) else "/bin/sh",
        "-c",
        \\while IFS= read -r line; do
        \\  case "$line" in
        \\    *"PHASE: start"*) printf '%s\n' '{"type":"turn","text":"{\"label\":\"Sync scene3d tests\"}"}' ;;
        \\    *"PHASE: end"*) printf '%s\n' '{"type":"turn","text":"{\"label\":\"Sync scene3d tests\",\"outcome\":\"test-scene3d failed in python3\"}"}' ;;
        \\  esac
        \\done
        ,
    };
    var c = Classifier.init(testing.allocator, testing.io, &env, .{ .enabled = true, .command = &mock });
    defer c.deinit();

    const id = c.allocId();
    c.enqueueStart(id, "m.vfs run ...", "{\"script\":\"m.vfs run foo zig build\"}");

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var results: std.ArrayList(Result) = .empty;
    var tries: usize = 0;
    while (results.items.len == 0 and tries < 200) : (tries += 1) {
        c.poll(arena.allocator(), &results);
        if (results.items.len == 0) try testing.io.sleep(.fromMilliseconds(10), .awake);
    }
    try testing.expectEqual(@as(usize, 1), results.items.len);
    try testing.expect(results.items[0].ok);
    try testing.expectEqual(id, results.items[0].id);
    try testing.expectEqual(Phase.start, results.items[0].phase);
    try testing.expectEqualStrings("Sync scene3d tests", results.items[0].label);

    results.clearRetainingCapacity();
    c.enqueueEnd(id, false, 1100, "m.verify scene3d", "Sync scene3d tests", "{\"script\":\"zig build test-scene3d\"}", "run python3 failure");
    tries = 0;
    while (results.items.len == 0 and tries < 200) : (tries += 1) {
        c.poll(arena.allocator(), &results);
        if (results.items.len == 0) try testing.io.sleep(.fromMilliseconds(10), .awake);
    }
    try testing.expectEqual(@as(usize, 1), results.items.len);
    try testing.expect(results.items[0].ok);
    try testing.expectEqual(Phase.end, results.items[0].phase);
    try testing.expectEqualStrings("test-scene3d failed in python3", results.items[0].outcome);
}

fn argAfter(args: []const []const u8, flag: []const u8) ?[]const u8 {
    for (args, 0..) |arg, i| if (std.mem.eql(u8, arg, flag)) return args[i + 1];
    return null;
}

test "task role supplies classifier provider, model, and thinking unless classify-provider overrides" {
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    var c = Classifier.init(testing.allocator, testing.io, &env, .{ .enabled = true, .fallback = stubFallback });
    defer c.deinit();
    c.setActiveModel("antigravity", "gemini-helium");
    c.setTaskRole(.{ .name = "task", .model = "auto", .builtin = true });
    // `auto` task role keeps the existing fallback.
    try testing.expectEqualStrings("opencode-go", c.resolveTarget().provider);

    c.setTaskRole(.{
        .name = "task",
        .provider = "opencode-go",
        .model = "deepseek-v4.1-flash-fast",
        .thinking = .off,
    });
    const rt = c.resolveTarget();
    try testing.expectEqualStrings("opencode-go", rt.provider);
    try testing.expectEqualStrings("deepseek-v4.1-flash-fast", rt.model);
    try testing.expectEqual(thinking.Level.off, rt.thinking_override.?);
    var buf: [20][]const u8 = undefined;
    const args = c.childArgs(rt.provider, rt.model, rt.use_active_endpoint, rt.thinking_override, &buf);
    try testing.expectEqualStrings("off", argAfter(args, "--thinking").?);
    try testing.expectEqualStrings("128", argAfter(args, "--max-tokens").?);

    // Explicit classify-provider still wins over task role.
    c.config.provider = "groq";
    try testing.expectEqualStrings("groq", c.resolveTarget().provider);
}

test "label cache returns repeat start calls immediately without spawning a worker" {
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    var c = Classifier.init(testing.allocator, testing.io, &env, .{ .enabled = true });
    defer c.deinit();
    c.rememberLabel("zig build test", "Run Zig unit tests");
    c.enqueueStart(99, "zig build test", "{\"script\":\"zig build test\"}");
    try testing.expect(!c.anyChild());
    try testing.expect(c.inFlight());

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var results: std.ArrayList(Result) = .empty;
    c.poll(arena.allocator(), &results);
    try testing.expectEqual(@as(usize, 1), results.items.len);
    try testing.expectEqual(@as(u64, 99), results.items[0].id);
    try testing.expectEqual(Phase.start, results.items[0].phase);
    try testing.expectEqualStrings("Run Zig unit tests", results.items[0].label);

    const start_dup = try buildStartRequest(testing.allocator, "git status", "{\"script\":\"git status\"}");
    defer testing.allocator.free(start_dup);
    try testing.expect(std.mem.find(u8, start_dup, "SCRIPT:") == null);

    const end_labeled = try buildEndRequest(testing.allocator, true, 120, "git status", "Check git status", "{\"script\":\"git status\"}", "clean");
    defer testing.allocator.free(end_labeled);
    try testing.expect(std.mem.find(u8, end_labeled, "SCRIPT:") == null);
    try testing.expect(std.mem.find(u8, end_labeled, "SUMMARY:") == null);
}
