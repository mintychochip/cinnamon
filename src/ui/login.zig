//! `cin login`, `logout`, `providers` and `models`.

const std = @import("std");
const platform = @import("platform");
const posix = platform.posix;
const Io = std.Io;

const Settings = @import("../config/settings.zig").Settings;
const antigravity = @import("../provider/antigravity.zig");
const auth = @import("../provider/auth.zig");
const Auth = auth.Auth;
const muse = @import("../provider/muse.zig");
const thinking = @import("../provider/thinking.zig");
const vibe_acp = @import("../provider/vibe_acp.zig");

pub const Ui = struct {
    out: *Io.Writer,
    err: *Io.Writer,
    io: Io,
    arena: std.mem.Allocator,

    fn say(ctx: *anyopaque, text: []const u8) void {
        const ui: *Ui = @ptrCast(@alignCast(ctx));
        ui.out.writeAll(text) catch {};
        ui.out.flush() catch {};
    }

    fn ask(ctx: *anyopaque, prompt: []const u8) anyerror![]const u8 {
        const ui: *Ui = @ptrCast(@alignCast(ctx));
        try ui.out.writeAll(prompt);
        try ui.out.flush();
        return ui.readLine(false);
    }

    fn readLine(ui: *Ui, hidden: bool) ![]const u8 {
        const tty = Io.File.stdin().isTty(ui.io) catch false;
        var original: ?posix.termios = null;
        if (hidden and tty) {
            original = posix.tcgetattr(0) catch null;
            if (original) |o| {
                var t = o;
                t.lflag.ECHO = false;
                posix.tcsetattr(0, .DRAIN, t) catch {};
            }
        }
        defer if (original) |o| {
            posix.tcsetattr(0, .DRAIN, o) catch {};
            ui.out.writeByte('\n') catch {};
            ui.out.flush() catch {};
        };
        var buf: [4096]u8 = undefined;
        var reader = Io.File.stdin().readerStreaming(ui.io, &buf);
        // takeDelimiter returns null at end of input with nothing read.
        const line = reader.interface.takeDelimiter('\n') catch |err| switch (err) {
            error.StreamTooLong => return error.InputTooLong,
            else => |e| return e,
        };
        return std.mem.trim(u8, try ui.arena.dupe(u8, line orelse ""), " \t\r");
    }
};

pub const Options = struct {
    id: ?[]const u8 = null,
    model: ?[]const u8 = null,
    base_url: ?[]const u8 = null,
    api_key_stdin: bool = false,
    api_key_env: ?[]const u8 = null,
    manual: bool = false,
    /// Internal: each model followed by the thinking levels its
    /// catalog publishes, for the picker.
    levels: bool = false,
    /// Internal: list only decision (System One) models from the catalog.
    decision: bool = false,
};

pub fn run(a: *Auth, ui: *Ui, command: []const u8, options: Options, saved: *Settings) !u8 {
    if (std.mem.eql(u8, command, "providers")) return providers(a, ui, saved);
    if (std.mem.eql(u8, command, "logout")) {
        const id = options.id orelse return usage(ui, "logout needs a provider");
        const lock = try a.store.lock(a.arena, a.io);
        defer lock.close(a.io);
        try a.store.load(a.arena, a.io);
        if (!a.store.remove(id)) {
            try ui.err.print("cinnamon: no saved sign-in for {s}\n", .{id});
            try ui.err.flush();
            return 1;
        }
        try a.store.save(a.arena, a.io);
        saved.forgetProvider(id) catch {
            try ui.err.print("cinnamon: signed out of {s}, but settings couldn't be updated: {s}\n", .{ id, saved.message });
            try ui.err.flush();
            return 1;
        };
        try ui.out.print("Signed out of {s}.\n", .{id});
        try ui.out.flush();
        return 0;
    }
    if (std.mem.eql(u8, command, "models")) return models(a, ui, options, saved);
    return login(a, ui, options, saved);
}

fn usage(ui: *Ui, text: []const u8) !u8 {
    try ui.err.print("cinnamon: {s}\nTry cin --help.\n", .{text});
    try ui.err.flush();
    return 2;
}

pub fn status(store: *auth.Store, env: *const std.process.Environ.Map, d: *const auth.Definition) []const u8 {
    if (store.get(d.id)) |c| {
        if (std.mem.eql(u8, c.type, "oauth") or d.kind == .muse_code or d.kind == .antigravity or d.kind == .mistral_vibe) return "signed in";
        if (c.key != null) return "key saved";
    }
    if (d.kind == .local) return "local";
    if (d.env_key) |k| if (env.get(k) != null) return "env key";
    return "-";
}

fn authMethod(kind: auth.Kind) []const u8 {
    return switch (kind) {
        .claude, .chatgpt, .copilot => "oauth",
        .muse_code => "muse cli",
        .antigravity => "agy cli",
        .mistral_vibe => "vibe cli",
        .openrouter => "oauth/key",
        .api_key => "api key",
        .local => "local/key",
    };
}

fn providers(a: *Auth, ui: *Ui, saved: *const Settings) !u8 {
    const selected = saved.selectedProvider() orelse
        if (saved.customEndpoint()) null else a.store.default_provider;
    try ui.out.writeAll("     provider       auth      status     name                     key variable\n");
    for (&auth.catalog) |*d| {
        const mark = if (selected) |def| if (std.mem.eql(u8, def, d.id)) "*" else " " else " ";
        try ui.out.print("  {s}  {s:<14} {s:<9} {s:<10} {s:<24} {s}\n", .{
            mark, d.id, authMethod(d.kind), status(&a.store, a.env, d), d.name, d.env_key orelse "-",
        });
    }
    try ui.out.print("\n* selected. Credentials: {s}\n", .{a.store.path});
    if (saved.customEndpoint())
        try ui.out.writeAll("A custom endpoint is selected; see cin settings.\n");
    try ui.out.writeAll("Sign in with cin login <provider>.\n");
    try ui.out.flush();
    return 0;
}

fn pick(a: *Auth, ui: *Ui) !?*const auth.Definition {
    for (&auth.catalog, 1..) |*d, i|
        try ui.out.print("  {d:>2}  {s:<14} {s:<9} {s:<10} {s}\n", .{ i, d.id, authMethod(d.kind), status(&a.store, a.env, d), d.name });
    const answer = try Ui.ask(ui, "Provider number or id: ");
    if (auth.find(answer)) |d| return d;
    const n = std.fmt.parseInt(usize, answer, 10) catch return null;
    return if (n >= 1 and n <= auth.catalog.len) &auth.catalog[n - 1] else null;
}

fn login(a: *Auth, ui: *Ui, options: Options, saved: *Settings) !u8 {
    const def: *const auth.Definition = if (options.id) |id|
        auth.find(id) orelse {
            try ui.err.print("cinnamon: unknown provider \"{s}\"; run cin providers\n", .{id});
            try ui.err.flush();
            return 2;
        }
    else
        (try pick(a, ui)) orelse return usage(ui, "no provider chosen");

    const wants_key = options.api_key_stdin or options.api_key_env != null;
    var credential: auth.Credential = undefined;
    switch (def.kind) {
        .claude, .chatgpt, .copilot => {
            if (wants_key) return usage(ui, "that provider signs in with your account, not a key");
            credential = try a.loginOAuth(def, .{
                .say = Ui.say,
                .ask = Ui.ask,
                .ctx = ui,
                .open_browser = !options.manual,
                .manual = options.manual,
            });
        },
        .muse_code => {
            if (wants_key) return usage(ui, "muse-code uses your Meta account; for an API key, use cin login muse");
            if (!try museSignedIn(a)) {
                if (!try muse.login(a.io) or !try museSignedIn(a)) return a.fail("Muse Code isn't signed in", .{});
            }
            credential = .{ .type = "muse" };
        },
        .antigravity => {
            if (wants_key) return usage(ui, "antigravity uses your Google account; for an API key, use cin login google");
            if (!try agySignedIn(a)) {
                if (!try antigravity.login(a.io, options.manual) or !try agySignedIn(a)) return a.fail("Antigravity isn't signed in", .{});
            }
            credential = .{ .type = "agy" };
        },
        .mistral_vibe => {
            if (wants_key) return usage(ui, "mistral-vibe uses your Mistral Vibe CLI login; for an API key, use cin login mistral");
            if (!vibe_acp.probe(a.gpa, a.arena, a.io, a.env)) {
                if (!try vibe_acp.login(a.io) or !vibe_acp.probe(a.gpa, a.arena, a.io, a.env))
                    return a.fail(vibe_acp.not_installed, .{});
            }
            credential = .{ .type = "vibe" };
        },
        .openrouter => credential = if (wants_key)
            .{ .key = try readKey(a, ui, options, def) }
        else
            try a.loginOAuth(def, .{ .say = Ui.say, .ask = Ui.ask, .ctx = ui, .open_browser = !options.manual, .manual = options.manual }),
        .api_key, .local => credential = if (def.kind == .local and !wants_key)
            .{ .type = "local" }
        else
            .{ .key = try readKey(a, ui, options, def) },
    }
    credential.model = options.model orelse (if (a.store.get(def.id)) |c| c.model else null);
    credential.base_url = if (options.base_url) |u| std.mem.trimEnd(u8, u, "/") else if (a.store.get(def.id)) |c| c.base_url else null;
    if (credential.model == null and def.default_model == null and Io.File.stdin().isTty(a.io) catch false) {
        const model = try Ui.ask(ui, "Model (blank to choose later with --model): ");
        if (model.len > 0) credential.model = model;
    }
    // The sign-in itself can take minutes, so only the store change is
    // locked, and it starts from what other processes saved meanwhile.
    const lock = try a.store.lock(a.arena, a.io);
    defer lock.close(a.io);
    try a.store.load(a.arena, a.io);
    try a.store.put(a.arena, def.id, credential);
    try a.store.save(a.arena, a.io);
    @import("../provider/plans.zig").forget(a.arena, a.io, a.env, def.id);
    // The claim below has to be true on the next run, so settings move
    // with the sign-in: a saved endpoint and its model don't outrank it.
    saved.selectProvider(def.id) catch {
        try ui.err.print("cinnamon: signed in to {s}, but settings couldn't select it: {s}\n", .{ def.name, saved.message });
        try ui.err.flush();
        return 1;
    };
    try ui.out.print("Signed in to {s}; it's now the default provider.\n", .{def.name});
    if (credential.model orelse def.default_model) |m| try ui.out.print("Model: {s}\n", .{m});
    try ui.out.flush();
    return 0;
}

/// `muse usage` answers only for an account sign-in.
fn museSignedIn(a: *Auth) !bool {
    const result = try muse.capture(a.arena, a.io, &.{"usage"}) orelse
        return a.fail("the muse command isn't installed; get Muse Code from https://dev.meta.ai first", .{});
    return result.term.success();
}

fn agySignedIn(a: *Auth) !bool {
    return try antigravity.signedIn(a.arena, a.io) orelse a.fail(antigravity.not_installed, .{});
}

fn vibeModels(a: *Auth, ui: *Ui, levels: bool) !u8 {
    switch (try vibe_acp.models(a.gpa, a.arena, a.io, a.env, levels)) {
        .missing => return a.fail(vibe_acp.not_installed, .{}),
        .failed => |why| return a.fail("{s}", .{why}),
        .listed => |text| try ui.out.writeAll(text),
    }
    try ui.out.flush();
    return 0;
}

fn agyModels(a: *Auth, ui: *Ui, levels: bool) !u8 {
    switch (try antigravity.models(a.arena, a.io, levels)) {
        .missing => return a.fail(antigravity.not_installed, .{}),
        .failed => |why| return a.fail("{s}", .{why}),
        .listed => |text| try ui.out.writeAll(text),
    }
    try ui.out.flush();
    return 0;
}

fn museModels(a: *Auth, ui: *Ui) !u8 {
    const result = try muse.capture(a.arena, a.io, &.{ "exec", "--list-models" }) orelse
        return a.fail("the muse command isn't installed", .{});
    if (!result.term.success()) return a.fail("{s}", .{std.mem.trim(u8, result.stderr, " \r\n")});
    try ui.out.writeAll(result.stdout);
    try ui.out.flush();
    return 0;
}

fn readKey(a: *Auth, ui: *Ui, options: Options, def: *const auth.Definition) ![]const u8 {
    const interactive = !options.api_key_stdin and options.api_key_env == null and (Io.File.stdin().isTty(a.io) catch false);
    const key = if (options.api_key_env) |name|
        a.env.get(name) orelse return a.fail("{s} is not set", .{name})
    else if (!interactive)
        try ui.readLine(false)
    else key: {
        if (def.setup_url) |url| {
            try ui.out.print("API key page: {s}\n", .{url});
            if (def.setup_note) |note| try ui.out.print("Note: {s}\n", .{note});
            try ui.out.flush();
            if (!options.manual) a.openBrowser(url);
        }
        try ui.out.writeAll("API key (hidden): ");
        try ui.out.flush();
        break :key try ui.readLine(true);
    };
    if (key.len == 0) return a.fail("no API key given", .{});
    return key;
}

fn models(a: *Auth, ui: *Ui, options: Options, saved: *const Settings) !u8 {
    const cfg = if (options.id) |id| cfg: {
        const def = auth.find(id) orelse {
            try ui.err.print("cinnamon: unknown provider \"{s}\"\n", .{id});
            try ui.err.flush();
            return 2;
        };
        // A model isn't needed to list models, so supply a placeholder.
        break :cfg try a.resolveDefinition(def, options.model orelse def.default_model orelse "placeholder", options.base_url);
    } else try a.resolve(saved.choose(.{ .model = options.model orelse "placeholder", .base_url = options.base_url, .mode = .none, .thinking = .auto }));
    if (std.mem.eql(u8, cfg.id, muse.id)) return museModels(a, ui);
    if (std.mem.eql(u8, cfg.id, antigravity.id)) return agyModels(a, ui, options.levels);
    if (std.mem.eql(u8, cfg.id, vibe_acp.id)) return vibeModels(a, ui, options.levels);
    const value = try a.fetchJson(cfg.models_url, .{ .headers = cfg.headers, .user_agent = cfg.user_agent });
    // Nexus Auto is a routing choice, not necessarily in the model list.
    const nexus = std.mem.eql(u8, cfg.id, "fireworks-nexus") and !options.decision;
    var count: usize = 0;
    if (nexus) {
        try ui.out.writeAll(if (options.levels) "auto\t\n" else "auto\n");
        count += 1;
    }
    if (value == .object) {
        for ([_][]const u8{ "data", "models" }) |field| {
            const list = value.object.get(field) orelse continue;
            if (list != .array) continue;
            for (list.array.items) |item| {
                const id = auth.getString(item, "id") orelse auth.getString(item, "slug") orelse auth.getString(item, "name") orelse continue;
                if (nexus and std.mem.eql(u8, id, "auto")) continue;
                // Go's catalog also lists decision and embedding models,
                // and it says which is which. Neither can hold a
                // conversation, so neither belongs in the LLM picker;
                // `--sairen-decision` asks for the decision ones instead.
                const is_go = std.mem.eql(u8, cfg.id, "opencode-go");
                if (options.decision) {
                    if (!is_go) continue;
                    const kind = auth.getString(item, "type") orelse continue;
                    if (!std.mem.eql(u8, kind, "decision")) continue;
                } else if (is_go) if (auth.getString(item, "type")) |kind| {
                    if (!std.mem.eql(u8, kind, "chat")) continue;
                };
                if (options.levels) {
                    const published = try thinking.metadata(ui.arena, cfg.id, item);
                    try ui.out.print("{s}\t{s}\n", .{ id, if (published) |levels| try thinking.encode(ui.arena, levels) else "" });
                } else try ui.out.print("{s}\n", .{id});
                count += 1;
            }
        }
    }
    try ui.out.flush();
    if (count == 0) {
        if (options.decision) return 0;
        try ui.err.print("cinnamon: {s} listed no models\n", .{cfg.models_url});
        try ui.err.flush();
        return 1;
    }
    return 0;
}
