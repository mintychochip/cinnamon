//! `/settings` as a panel over the live composer. It does two things:
//! sign in to a provider and choose a model from that provider's live
//! catalog. `/login` opens the same panel at the sign-in step.
//! Login and catalog requests run as child commands, so a
//! browser callback or slow endpoint never blocks the agent behind it.
//! Custom endpoints, protocols and tracing stay in `mcode settings`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const tui = @import("tui");
const auth = @import("../provider/auth.zig");
const modes = @import("../provider/modes.zig");
const config_file = @import("../config/config.zig");
const login_mod = @import("login.zig");
const logos = @import("logos.zig");
const settings_mod = @import("../config/settings.zig");
const Settings = settings_mod.Settings;
const Job = @import("../config/settings_job.zig").Job;

const accent: tui.Style = .{ .fg = .cyan, .bold = true };
const border: tui.Style = .{ .fg = .cyan };
const dim: tui.Style = .{ .dim = true };
const bad: tui.Style = .{ .fg = .red };
const good: tui.Style = .{ .fg = .green };

const Mode = enum { browse, providers, key, login, models };

/// Narrower panels keep their columns for text instead of a logo.
const logo_min_cols = 50;

const browse_rows = [_][]const u8{ "Provider login", "Model", "Mode", "Token stats" };

pub const Overlay = struct {
    gpa: Allocator,
    saved: *Settings,
    open: bool = false,
    /// The session opened without a provider and hasn't sent a prompt, so
    /// a sign-in or model chosen here applies to it right away.
    signed_out: bool = false,
    /// A sign-in or model was saved; the session clears this once it has
    /// looked at the change.
    changed: bool = false,
    /// Opened by /login: Enter signs in even where a credential is saved,
    /// since that credential may be the one that stopped working.
    signing_in: bool = false,
    broken: bool = false,
    mode: Mode = .browse,
    selected: usize = 0,
    provider: usize = 0,
    model_index: usize = 0,
    store: ?auth.Store = null,
    logo: ?logos.Logo = null,
    target_provider: ?*const auth.Definition = null,
    target_base: ?[]const u8 = null,
    wanted_model: ?[]const u8 = null,
    login_provider: ?*const auth.Definition = null,
    models_return: Mode = .browse,
    model_text: std.ArrayList(u8) = .empty,
    models: std.ArrayList([]const u8) = .empty,
    filtered: std.ArrayList(usize) = .empty,
    filter: std.ArrayList(u8) = .empty,
    input: std.ArrayList(u8) = .empty,
    awaiting_code: bool = false,
    job: ?Job = null,
    job_kind: enum { login, models } = .models,
    status: std.ArrayList(u8) = .empty,
    status_bad: bool = false,

    pub fn deinit(o: *Overlay) void {
        o.cancelJob();
        o.model_text.deinit(o.gpa);
        o.models.deinit(o.gpa);
        o.filtered.deinit(o.gpa);
        o.filter.deinit(o.gpa);
        o.clearInput();
        o.input.deinit(o.gpa);
        o.status.deinit(o.gpa);
        if (o.logo) |*logo| logo.image.deinit();
    }

    pub fn modal(o: *Overlay) tui.Modal {
        return .{ .ctx = o, .submit = submit, .active = active, .polling = polling, .event = event, .render = render };
    }

    fn cast(ctx: *anyopaque) *Overlay {
        return @ptrCast(@alignCast(ctx));
    }

    fn active(ctx: *anyopaque) bool {
        return cast(ctx).open;
    }

    fn polling(ctx: *anyopaque) bool {
        return cast(ctx).job != null;
    }

    fn submit(ctx: *anyopaque, text: []const u8) anyerror!bool {
        if (panelCommand(text) == null) return false;
        try cast(ctx).openText(text);
        return true;
    }

    fn event(ctx: *anyopaque, ev: tui.Event) anyerror!void {
        return cast(ctx).handle(ev);
    }

    fn render(ctx: *anyopaque, canvas: *tui.Canvas, size: tui.Size) anyerror!tui.Position {
        return cast(ctx).draw(canvas, size);
    }

    pub fn openText(o: *Overlay, text: []const u8) !void {
        o.cancelJob();
        o.open = true;
        o.signing_in = false;
        o.mode = .browse;
        o.selected = 0;
        o.clearInput();
        o.status.clearRetainingCapacity();
        o.status_bad = false;
        try o.reload();
        if (o.broken) return;
        var words = std.mem.tokenizeAny(u8, std.mem.trim(u8, text, " \t\n"), " \t");
        _ = words.next();
        const arg = words.next();
        const extra = words.next() != null;
        if (panelCommand(text) == .login) return o.openLogin(arg, extra);
        if (arg) |word| {
            const bare = (eql(word, "list") or eql(word, "help") or eql(word, "--help")) and !extra;
            if (!bare) try o.setStatus(true, "Choose a login or model here · other defaults stay in mcode settings");
        }
    }

    /// `/login` starts at the provider list. Naming a provider goes
    /// straight to its sign-in, even when it already has a credential.
    fn openLogin(o: *Overlay, id: ?[]const u8, extra: bool) !void {
        o.beginProviders();
        o.signing_in = true;
        const wanted = id orelse return;
        // The words aren't echoed: one of them may be a pasted key.
        if (extra) return o.setStatus(true, "Usage: /login [provider] · the panel asks for any key");
        const def = auth.find(wanted) orelse return o.setStatus(true, "Unknown provider · choose one here");
        o.highlight(def);
        try o.beginLogin(def);
    }

    /// Brings the panel back when the session couldn't use what was saved.
    pub fn reopen(o: *Overlay, problem: []const u8) !void {
        try o.openText("/settings");
        if (!o.broken) try o.setStatus(true, problem);
    }

    fn reload(o: *Overlay) !void {
        o.saved.load() catch {
            o.broken = true;
            return o.setStatus(true, o.saved.message);
        };
        if (o.store == null)
            o.store = .{ .path = try config_file.path(o.saved.arena, o.saved.env, "auth.json") };
        o.store.?.load(o.saved.arena, o.saved.io) catch {
            o.broken = true;
            return o.setStatus(true, "The credential file isn't valid JSON; fix or remove it");
        };
        o.broken = false;
    }

    fn setStatus(o: *Overlay, is_bad: bool, text: []const u8) !void {
        o.status_bad = is_bad;
        o.status.clearRetainingCapacity();
        try o.status.appendSlice(o.gpa, text);
    }

    fn currentProvider(o: *Overlay) ?*const auth.Definition {
        if (o.saved.base_url != null) return null;
        if (o.saved.provider) |id| return auth.find(id);
        if (o.store) |store| if (store.default_provider) |id| if (auth.find(id)) |def| return def;
        for (&auth.catalog) |*def| if (def.env_key) |key| if (o.saved.env.get(key) != null) return def;
        return null;
    }

    fn credential(o: *Overlay, def: *const auth.Definition) ?*auth.Credential {
        if (o.store) |*store| return store.get(def.id);
        return null;
    }

    fn providerStatus(o: *Overlay, def: *const auth.Definition) []const u8 {
        if (o.store) |*store| return login_mod.status(store, o.saved.env, def);
        return "-";
    }

    fn currentModel(o: *Overlay) ?[]const u8 {
        if (o.saved.model) |model| return model;
        const def = o.currentProvider() orelse return null;
        if (o.credential(def)) |c| if (c.model) |model| return model;
        return def.default_model;
    }

    fn cancelJob(o: *Overlay) void {
        if (o.job) |*job| job.deinit(o.gpa, o.saved.io);
        o.job = null;
        o.awaiting_code = false;
    }

    fn clearInput(o: *Overlay) void {
        @memset(o.input.items, 0);
        o.input.clearRetainingCapacity();
    }

    fn beginProviders(o: *Overlay) void {
        o.mode = .providers;
        o.signing_in = false;
        o.status.clearRetainingCapacity();
        if (o.currentProvider()) |def| o.highlight(def);
    }

    fn highlight(o: *Overlay, def: *const auth.Definition) void {
        for (&auth.catalog, 0..) |*candidate, i| if (candidate == def) {
            o.provider = i;
        };
    }

    fn setProviderTarget(o: *Overlay, def: *const auth.Definition) void {
        o.target_provider = def;
        o.target_base = null;
        o.wanted_model = if (o.saved.base_url == null and o.currentProvider() == def and o.saved.model != null)
            o.saved.model
        else if (o.credential(def)) |c|
            c.model orelse def.default_model
        else
            def.default_model;
    }

    fn beginCurrentModels(o: *Overlay) !void {
        if (o.saved.base_url) |base| {
            o.target_provider = null;
            o.target_base = base;
            o.wanted_model = o.saved.model;
        } else if (o.currentProvider()) |def| {
            if (eql(o.providerStatus(def), "-")) {
                o.beginProviders();
                return o.setStatus(true, "Sign in to a provider first");
            }
            o.setProviderTarget(def);
        } else {
            o.beginProviders();
            return o.setStatus(true, "Sign in to a provider first");
        }
        try o.fetchModels(.browse);
    }

    fn fetchModels(o: *Overlay, return_mode: Mode) !void {
        o.cancelJob();
        o.mode = .models;
        o.models_return = return_mode;
        o.job_kind = .models;
        o.models.clearRetainingCapacity();
        o.filtered.clearRetainingCapacity();
        o.filter.clearRetainingCapacity();
        o.model_index = 0;
        o.status.clearRetainingCapacity();
        var args: [2][]const u8 = .{ "models", undefined };
        var count: usize = 1;
        if (o.target_provider) |def| {
            args[1] = def.id;
            count = 2;
        }
        o.job = Job.start(o.gpa, o.saved.io, o.saved.env, args[0..count]) catch |err| {
            o.status_bad = true;
            try o.status.print(o.gpa, "Couldn't fetch models: {t}", .{err});
            return;
        };
        o.job.?.closeInput(o.saved.io);
    }

    fn beginLogin(o: *Overlay, def: *const auth.Definition) !void {
        o.login_provider = def;
        o.clearInput();
        o.status.clearRetainingCapacity();
        if (def.kind == .api_key) {
            o.mode = .key;
            return;
        }
        if (try o.startLogin(&.{ "login", def.id }) and def.kind == .local)
            o.job.?.closeInput(o.saved.io);
    }

    fn startLogin(o: *Overlay, args: []const []const u8) !bool {
        o.mode = .login;
        o.job_kind = .login;
        o.awaiting_code = false;
        o.job = Job.start(o.gpa, o.saved.io, o.saved.env, args) catch |err| {
            o.mode = .providers;
            o.status_bad = true;
            o.status.clearRetainingCapacity();
            try o.status.print(o.gpa, "Couldn't start sign-in: {t}", .{err});
            return false;
        };
        return true;
    }

    fn activateProvider(o: *Overlay) !void {
        const def = &auth.catalog[o.provider];
        if (o.signing_in or eql(o.providerStatus(def), "-")) return o.beginLogin(def);
        o.setProviderTarget(def);
        try o.fetchModels(.providers);
    }

    fn pollJob(o: *Overlay) !void {
        if (o.job == null) return;
        const done = o.job.?.poll(o.gpa, o.saved.io) catch {
            const was_login = o.job_kind == .login;
            o.cancelJob();
            if (was_login) o.mode = .providers;
            return o.setStatus(true, "The settings command couldn't be read; try again");
        };
        if (done == null) {
            if (o.job_kind == .login and o.job.?.child.stdin != null and
                std.mem.find(u8, o.job.?.output.items, "Paste the redirect URL or code:") != null)
                o.awaiting_code = true;
            return;
        }
        var finished = o.job.?;
        o.job = null;
        defer finished.deinit(o.gpa, o.saved.io);
        if (o.job_kind == .models) {
            if (done.?) try o.installModels(finished.output.items) else try o.jobError(&finished);
            return;
        }
        o.awaiting_code = false;
        o.clearInput();
        if (!done.?) {
            o.mode = .providers;
            return o.jobError(&finished);
        }
        try o.reload();
        if (o.broken) {
            o.mode = .browse;
            return;
        }
        o.changed = true;
        const def = o.login_provider.?;
        o.setProviderTarget(def);
        try o.fetchModels(.browse);
        if (o.job != null) {
            o.status_bad = false;
            try o.status.print(o.gpa, "Signed in to {s}", .{def.name});
        }
    }

    fn jobError(o: *Overlay, job: *const Job) !void {
        const raw = if (std.mem.trim(u8, job.errors.items, " \t\r\n").len > 0) job.errors.items else job.output.items;
        var text = std.mem.trim(u8, raw, " \t\r\n");
        if (std.mem.startsWith(u8, text, "mcode: ")) text = text["mcode: ".len..];
        o.status_bad = true;
        o.status.clearRetainingCapacity();
        if (text.len == 0) return o.status.appendSlice(o.gpa, "That didn't work; try again");
        for (text) |c| {
            if (c == '\n' or c == '\r' or c == '\t') {
                if (o.status.items.len > 0 and o.status.items[o.status.items.len - 1] != ' ')
                    try o.status.append(o.gpa, ' ');
            } else if (c >= 0x20 and c != 0x7f) try o.status.append(o.gpa, c);
        }
    }

    fn installModels(o: *Overlay, text: []const u8) !void {
        o.models.clearRetainingCapacity();
        o.filtered.clearRetainingCapacity();
        o.filter.clearRetainingCapacity();
        o.model_text.clearRetainingCapacity();
        try o.model_text.appendSlice(o.gpa, text);
        var seen: std.StringHashMap(void) = .init(o.gpa);
        defer seen.deinit();
        var lines = std.mem.splitScalar(u8, o.model_text.items, '\n');
        while (lines.next()) |line| {
            const model = std.mem.trim(u8, line, " \t\r");
            if (model.len == 0 or !std.unicode.utf8ValidateSlice(model)) continue;
            var printable = true;
            for (model) |c| if (c < 0x20 or c == 0x7f) {
                printable = false;
            };
            if (!printable or seen.contains(model)) continue;
            try seen.put(model, {});
            try o.models.append(o.gpa, model);
        }
        try o.rebuildFilter();
        o.status.clearRetainingCapacity();
        o.status_bad = false;
        if (o.models.items.len == 0) {
            try o.setStatus(true, "The catalog listed no models");
        } else if (o.wanted_model) |wanted| {
            var found: ?usize = null;
            for (o.models.items, 0..) |model, i| if (eql(model, wanted)) {
                found = i;
            };
            if (found) |i| o.model_index = i else {
                o.status_bad = true;
                try o.status.print(o.gpa, "{s} isn't in the catalog anymore · Esc keeps it", .{wanted});
            }
        }
    }

    fn rebuildFilter(o: *Overlay) !void {
        o.filtered.clearRetainingCapacity();
        for (o.models.items, 0..) |model, i| {
            if (o.filter.items.len == 0 or containsIgnoreCase(model, o.filter.items))
                try o.filtered.append(o.gpa, i);
        }
        o.model_index = @min(o.model_index, o.filtered.items.len -| 1);
    }

    fn handle(o: *Overlay, ev: tui.Event) !void {
        switch (ev) {
            .timeout => try o.pollJob(),
            .paste => |text| switch (o.mode) {
                .key => try o.appendInput(text),
                .login => if (o.awaiting_code) try o.appendInput(text),
                .models => if (o.job == null) {
                    try o.appendFilter(text);
                    o.model_index = 0;
                    try o.rebuildFilter();
                },
                else => {},
            },
            .key => |pressed| {
                if (pressed.code == .escape or (pressed.ctrl and pressed.code == .character and pressed.char == 'c'))
                    return o.back();
                if (o.broken) return;
                switch (o.mode) {
                    .browse => try o.browse(pressed),
                    .providers => try o.pickingProvider(pressed),
                    .key => try o.enteringKey(pressed),
                    .login => if (o.awaiting_code) try o.enteringCode(pressed),
                    .models => try o.pickingModel(pressed),
                }
            },
            else => {},
        }
    }

    fn back(o: *Overlay) void {
        switch (o.mode) {
            .browse => o.open = false,
            .providers => if (o.signing_in) {
                o.open = false;
            } else {
                o.mode = .browse;
            },
            .key, .login => {
                o.cancelJob();
                o.clearInput();
                o.mode = .providers;
            },
            .models => {
                o.cancelJob();
                if (o.signing_in) o.open = false else o.mode = o.models_return;
            },
        }
        o.status.clearRetainingCapacity();
    }

    fn browse(o: *Overlay, pressed: tui.Key) !void {
        if (move(&o.selected, browse_rows.len, pressed)) return;
        switch (pressed.code) {
            .tab => o.selected = (o.selected + 1) % browse_rows.len,
            .enter => try o.activate(),
            .character => if (!pressed.ctrl and !pressed.alt) switch (pressed.char) {
                'j' => o.selected = (o.selected + 1) % browse_rows.len,
                'k' => o.selected = (o.selected + browse_rows.len - 1) % browse_rows.len,
                'q' => o.open = false,
                ' ' => try o.activate(),
                else => {},
            },
            else => {},
        }
    }

    fn activate(o: *Overlay) !void {
        switch (o.selected) {
            0 => o.beginProviders(),
            1 => try o.beginCurrentModels(),
            2 => try o.nextMode(),
            else => try o.toggleStats(),
        }
    }

    /// Steps through what the selected provider can run with this model.
    fn nextMode(o: *Overlay) !void {
        const def = o.currentProvider();
        if (def == null and o.saved.base_url == null) return o.setStatus(true, "Sign in to a provider first");
        const id = if (def) |d| d.id else "custom";
        const anthropic = (if (def) |d| d.protocol else o.saved.protocol orelse .chat) == .anthropic;
        const model = o.currentModel() orelse "";
        const offers = modes.offered(id, anthropic);
        if (offers.len == 0) return o.setStatus(false, "This provider has no inference modes");
        const now = o.saved.mode orelse .none;
        var at: usize = for (offers, 1..) |e, i| {
            if (e.mode == now) break i;
        } else 0;
        const next: modes.Mode = while (true) {
            at = (at + 1) % (offers.len + 1);
            if (at == 0) break .none;
            if (try modes.fits(o.saved.arena, id, anthropic, model, offers[at - 1].mode)) break offers[at - 1].mode;
        };
        _ = o.saved.setText(.mode, @tagName(next)) catch return o.setStatus(true, o.saved.message);
        o.status.clearRetainingCapacity();
        o.status_bad = false;
        try o.status.print(o.gpa, "Mode {t} from the next start · /mode {t} for this session", .{ next, next });
    }

    fn toggleStats(o: *Overlay) !void {
        const next = if (o.saved.statsEnabled()) "off" else "on";
        _ = o.saved.setText(.stats, next) catch return o.setStatus(true, o.saved.message);
        o.status.clearRetainingCapacity();
        o.status_bad = false;
        try o.status.print(o.gpa, "Token stats {s}", .{next});
    }

    fn pickingProvider(o: *Overlay, pressed: tui.Key) !void {
        if (move(&o.provider, auth.catalog.len, pressed)) return;
        switch (pressed.code) {
            .enter => try o.activateProvider(),
            .character => if (!pressed.ctrl and !pressed.alt) switch (pressed.char) {
                'j' => o.provider = (o.provider + 1) % auth.catalog.len,
                'k' => o.provider = (o.provider + auth.catalog.len - 1) % auth.catalog.len,
                'l' => try o.beginLogin(&auth.catalog[o.provider]),
                ' ' => try o.activateProvider(),
                else => if (pressed.char < 128) {
                    const wanted = std.ascii.toLower(@intCast(pressed.char));
                    for (1..auth.catalog.len + 1) |step| {
                        const i = (o.provider + step) % auth.catalog.len;
                        if (auth.catalog[i].id[0] == wanted) {
                            o.provider = i;
                            break;
                        }
                    }
                },
            },
            else => {},
        }
    }

    fn pickingModel(o: *Overlay, pressed: tui.Key) !void {
        if (o.job != null) return;
        if (move(&o.model_index, o.filtered.items.len, pressed)) return;
        switch (pressed.code) {
            .enter => try o.chooseModel(),
            .backspace, .delete => {
                if (o.filter.items.len > 0) {
                    var end = o.filter.items.len - 1;
                    while (end > 0 and o.filter.items[end] & 0xC0 == 0x80) end -= 1;
                    o.filter.shrinkRetainingCapacity(end);
                }
                o.model_index = 0;
                try o.rebuildFilter();
            },
            .character => {
                if (pressed.ctrl and pressed.char == 'u') {
                    o.filter.clearRetainingCapacity();
                } else if (!pressed.ctrl and !pressed.alt) {
                    var buf: [4]u8 = undefined;
                    const n = std.unicode.utf8Encode(pressed.char, &buf) catch return;
                    try o.appendFilter(buf[0..n]);
                } else return;
                o.model_index = 0;
                try o.rebuildFilter();
            },
            else => {},
        }
    }

    fn chooseModel(o: *Overlay) !void {
        if (o.filtered.items.len == 0) return;
        const model = o.models.items[o.filtered.items[o.model_index]];
        const def = o.target_provider;
        o.saved.selectModel(if (def) |d| d.id else null, o.target_base, model) catch
            return o.setStatus(true, o.saved.message);
        o.changed = true;
        o.mode = .browse;
        o.signing_in = false;
        if (o.signed_out) o.open = false;
        o.selected = 1;
        o.status_bad = false;
        o.status.clearRetainingCapacity();
        if (def) |d|
            try o.status.print(o.gpa, "Saved {s}/{s} · applies next launch", .{ d.id, model })
        else
            try o.status.print(o.gpa, "Saved {s} · applies next launch", .{model});
        if (o.saved.override(.model)) |name| try o.status.print(o.gpa, " · {s} still wins", .{name});
    }

    fn enteringKey(o: *Overlay, pressed: tui.Key) !void {
        if (pressed.code == .enter) {
            if (o.input.items.len == 0) return o.setStatus(true, "Paste an API key first");
            const def = o.login_provider.?;
            if (!try o.startLogin(&.{ "login", def.id, "--api-key", "-" })) {
                o.clearInput();
                return;
            }
            o.job.?.answer(o.saved.io, o.input.items) catch {
                o.cancelJob();
                o.clearInput();
                o.mode = .providers;
                return o.setStatus(true, "Couldn't send the API key to the sign-in command");
            };
            o.clearInput();
            return;
        }
        try o.editInput(pressed);
    }

    fn enteringCode(o: *Overlay, pressed: tui.Key) !void {
        if (pressed.code == .enter) {
            if (o.input.items.len == 0 or o.job == null) return;
            o.job.?.answer(o.saved.io, o.input.items) catch {
                o.cancelJob();
                o.clearInput();
                o.mode = .providers;
                return o.setStatus(true, "Couldn't send that code to the sign-in command");
            };
            o.clearInput();
            o.awaiting_code = false;
            return;
        }
        try o.editInput(pressed);
    }

    fn editInput(o: *Overlay, pressed: tui.Key) !void {
        switch (pressed.code) {
            .backspace, .delete => if (o.input.items.len > 0) {
                var end = o.input.items.len - 1;
                while (end > 0 and o.input.items[end] & 0xC0 == 0x80) end -= 1;
                @memset(o.input.items[end..], 0);
                o.input.shrinkRetainingCapacity(end);
            },
            .character => {
                if (pressed.ctrl and pressed.char == 'u') {
                    o.clearInput();
                } else if (!pressed.ctrl and !pressed.alt) {
                    var buf: [4]u8 = undefined;
                    const n = std.unicode.utf8Encode(pressed.char, &buf) catch return;
                    try o.appendInput(buf[0..n]);
                }
            },
            else => {},
        }
    }

    fn appendInput(o: *Overlay, text: []const u8) !void {
        for (text) |c| {
            if (c == '\n' or c == '\r') break;
            if (c > 0x20 and c != 0x7f and o.input.items.len < 4096) try o.input.append(o.gpa, c);
        }
    }

    fn appendFilter(o: *Overlay, text: []const u8) !void {
        for (text) |c| {
            if (c == '\n' or c == '\r') break;
            if (c >= 0x20 and c != 0x7f and o.filter.items.len < 128) try o.filter.append(o.gpa, c);
        }
    }

    fn draw(o: *Overlay, canvas: *tui.Canvas, size: tui.Size) !tui.Position {
        const wanted_height: usize = switch (o.mode) {
            .browse => 12,
            .key => if (size.cols >= logo_min_cols + 6) 18 else 11,
            else => 18,
        };
        const height = @min(size.rows, wanted_height);
        const frame = try canvas.begin(.{ .cols = size.cols, .rows = height });
        if (height < 3 or size.cols < 12) {
            _ = try tui.drawPreview(frame.sub(0, 0, size.cols, 1), "Settings · Esc close", accent);
            return .{ .row = 0, .col = 0 };
        }
        const width = @min(size.cols, 82);
        const x = (size.cols - width) / 2;
        const inner = try (tui.Panel{ .title = "Settings", .border = .rounded, .style = border }).draw(frame.sub(x, 0, width, height));
        const content = inner.sub(2, 0, inner.cols -| 4, inner.rows);

        const subtitle: usize = @intFromBool(inner.rows >= 7);
        const gap: usize = @intFromBool(inner.rows >= 9);
        const status_rows: usize = @intFromBool(inner.rows >= 6);
        const body_rows = inner.rows - subtitle - gap * 2 - status_rows - 1;
        var y: usize = 0;
        if (subtitle > 0) {
            var buf: [256]u8 = undefined;
            const text: []const u8 = switch (o.mode) {
                .browse => "Provider logins and model selection · this session keeps running",
                .providers => if (o.signing_in) "Choose a provider to sign in to" else "Choose a provider · Enter signs in when needed",
                .key, .login => std.fmt.bufPrint(&buf, "Sign in to {s}", .{o.login_provider.?.name}) catch "Sign in",
                .models => if (o.target_provider) |def|
                    std.fmt.bufPrint(&buf, "Models from {s} · fetched from its catalog", .{def.name}) catch "Models"
                else
                    "Models from the custom endpoint · fetched from its catalog",
            };
            _ = try tui.drawPreview(content.sub(0, y, content.cols, 1), text, dim);
            y += subtitle + gap;
        }
        const body = content.sub(0, y, content.cols, body_rows);
        var cursor: tui.Position = .{ .row = 1 + y, .col = x + 3 };
        if (o.broken) {
            _ = try tui.drawText(body, "Fix the configuration file before changing a login or model here.", .{ .style = bad });
        } else switch (o.mode) {
            .browse => cursor = try o.drawBrowse(body, x, y),
            .providers => cursor = try o.drawProviders(body, x, y),
            .key => cursor = try o.drawKey(body, x, y),
            .login => cursor = try o.drawLogin(body, x, y),
            .models => cursor = try o.drawModels(body, x, y),
        }
        y += body_rows + gap;
        if (status_rows > 0) {
            if (o.status.items.len > 0) {
                _ = try content.text(0, y, if (o.status_bad) "✗ " else "✓ ", if (o.status_bad) bad else good);
                _ = try tui.drawPreview(content.sub(2, y, content.cols -| 2, 1), o.status.items, if (o.status_bad) bad else dim);
            }
            y += 1;
        }
        _ = try tui.drawPreview(content.sub(0, y, content.cols, 1), switch (o.mode) {
            .browse => "↑↓ move · Enter open · Esc close",
            .providers => if (o.signing_in) "↑↓ move · Enter sign in · Esc back" else "↑↓ move · Enter choose or sign in · L sign in again · Esc back",
            .key => "Enter sign in · Esc back",
            .login => if (o.awaiting_code) "Enter continue · Esc cancel" else "Waiting for sign-in · Esc cancels it",
            .models => if (o.job != null) "Fetching the catalog · Esc cancels it" else "↑↓ move · type to filter · Enter choose · Esc back",
        }, dim);
        return cursor;
    }

    fn drawBrowse(o: *Overlay, body: tui.View, panel_x: usize, body_y: usize) !tui.Position {
        var cursor: tui.Position = .{ .row = 1 + body_y, .col = panel_x + 3 };
        const step: usize = if (body.rows >= browse_rows.len * 2 - 1) 2 else 1;
        const first = firstRow(o.selected, browse_rows.len, body.rows);
        for (first..@min(browse_rows.len, first + body.rows)) |i| {
            const row = (i - first) * step;
            const selected = i == o.selected;
            if (selected) {
                _ = try body.text(0, row, "›", accent);
                cursor = .{ .row = 1 + body_y + row, .col = panel_x + 3 };
            }
            _ = try body.text(2, row, browse_rows[i], if (selected) accent else .{});
            if (body.cols <= 18) continue;
            const detail_x: usize = 47;
            const value_room = if (body.cols > detail_x + 8) detail_x - 19 else body.cols - 18;
            if (i == 0) {
                if (o.saved.base_url) |base| {
                    _ = try tui.drawPreview(body.sub(18, row, value_room, 1), "Custom endpoint", .{});
                    if (body.cols > detail_x + 8) _ = try tui.drawPreview(body.sub(detail_x, row, body.cols - detail_x, 1), base, dim);
                } else if (o.currentProvider()) |def| {
                    _ = try tui.drawPreview(body.sub(18, row, value_room, 1), def.name, .{});
                    if (body.cols > detail_x + 8) {
                        _ = try body.text(detail_x, row, def.id, dim);
                        if (body.cols > detail_x + 16) _ = try body.text(detail_x + 16, row, o.providerStatus(def), dim);
                    }
                } else {
                    _ = try tui.drawPreview(body.sub(18, row, value_room, 1), "Not signed in", dim);
                }
            } else if (i == 2) {
                _ = try tui.drawPreview(body.sub(18, row, value_room, 1), @tagName(o.saved.mode orelse .none), .{});
                if (body.cols > detail_x + 8) _ = try tui.drawPreview(body.sub(detail_x, row, body.cols - detail_x, 1), "cost and speed · Enter for next", dim);
            } else if (i == 3) {
                _ = try tui.drawPreview(body.sub(18, row, value_room, 1), if (o.saved.statsEnabled()) "On" else "Off", .{});
                if (body.cols > detail_x + 8) _ = try tui.drawPreview(body.sub(detail_x, row, body.cols - detail_x, 1), "↑ in ↓ out · tok/s", dim);
            } else {
                const model = o.currentModel();
                _ = try tui.drawPreview(body.sub(18, row, value_room, 1), model orelse "Choose a model", if (model == null) dim else .{});
                if (body.cols > detail_x + 8) _ = try tui.drawPreview(body.sub(detail_x, row, body.cols - detail_x, 1), "from the catalog", dim);
            }
        }
        return cursor;
    }

    /// Puts the logo at the right edge and returns what is left of `body`,
    /// or all of it when there is no room.
    fn drawLogo(o: *Overlay, body: tui.View, def: *const auth.Definition) !tui.View {
        if (body.cols < logo_min_cols or body.rows < logos.rows) return body;
        if (o.logo == null) o.logo = .{ .image = tui.Svg.init(o.gpa) };
        try o.logo.?.draw(body.sub(body.cols - logos.cols, 0, logos.cols, logos.rows), def);
        return body.sub(0, 0, body.cols - logos.cols - 2, body.rows);
    }

    fn drawProviders(o: *Overlay, full: tui.View, panel_x: usize, body_y: usize) !tui.Position {
        const body = try o.drawLogo(full, &auth.catalog[o.provider]);
        const first = firstRow(o.provider, auth.catalog.len, body.rows);
        var cursor: tui.Position = .{ .row = 1 + body_y, .col = panel_x + 3 };
        const current = o.currentProvider();
        for (0..@min(body.rows, auth.catalog.len - first)) |row| {
            const i = first + row;
            const def = &auth.catalog[i];
            const selected = i == o.provider;
            if (selected) {
                _ = try body.text(0, row, "›", accent);
                cursor = .{ .row = 1 + body_y + row, .col = panel_x + 3 };
            }
            if (current == def) _ = try body.text(1, row, "●", good);
            const has_status = body.cols > 24;
            const status_x = if (has_status) body.cols - 11 else body.cols;
            // The id is what `/login ID` takes, shown where it fits whole.
            const id_x = 29;
            const has_id = has_status and status_x >= id_x + 13;
            const name_end = if (has_id) id_x else status_x;
            _ = try tui.drawPreview(body.sub(3, row, name_end -| 4, 1), def.name, if (selected) accent else .{});
            if (has_id) _ = try body.text(id_x, row, def.id, dim);
            if (has_status) _ = try body.text(status_x, row, o.providerStatus(def), dim);
        }
        return cursor;
    }

    fn drawModels(o: *Overlay, body: tui.View, panel_x: usize, body_y: usize) !tui.Position {
        var cursor: tui.Position = .{ .row = 1 + body_y, .col = panel_x + 3 };
        if (o.job != null) {
            _ = try tui.drawText(body, "Loading models…", .{ .style = dim });
            return cursor;
        }
        if (o.models.items.len == 0) {
            _ = try tui.drawText(body, "No models to choose from. Esc goes back without changing anything.", .{ .style = dim });
            return cursor;
        }
        var list = body;
        var list_y = body_y;
        if (body.rows >= 3) {
            var buf: [256]u8 = undefined;
            const text = if (o.filter.items.len == 0)
                std.fmt.bufPrint(&buf, "Type to filter · {d} models", .{o.models.items.len}) catch "Type to filter"
            else
                std.fmt.bufPrint(&buf, "Filter: {s} · {d} of {d}", .{ o.filter.items, o.filtered.items.len, o.models.items.len }) catch "Filter";
            _ = try tui.drawPreview(body.sub(0, 0, body.cols, 1), text, dim);
            list = body.sub(0, 1, body.cols, body.rows - 1);
            list_y += 1;
        }
        if (o.filtered.items.len == 0) {
            _ = try tui.drawText(list, "Nothing in the catalog matches that filter.", .{ .style = dim });
            return cursor;
        }
        const first = firstRow(o.model_index, o.filtered.items.len, list.rows);
        for (0..@min(list.rows, o.filtered.items.len - first)) |row| {
            const i = first + row;
            const model = o.models.items[o.filtered.items[i]];
            const selected = i == o.model_index;
            if (selected) {
                _ = try list.text(0, row, "›", accent);
                cursor = .{ .row = 1 + list_y + row, .col = panel_x + 3 };
            }
            if (o.wanted_model) |wanted| if (eql(model, wanted)) {
                _ = try list.text(1, row, "●", good);
            };
            if (list.cols > 3) _ = try tui.drawPreview(list.sub(3, row, list.cols - 3, 1), model, if (selected) accent else .{});
        }
        return cursor;
    }

    fn drawKey(o: *Overlay, full: tui.View, panel_x: usize, body_y: usize) !tui.Position {
        const body = try o.drawLogo(full, o.login_provider.?);
        const used = try tui.drawText(body, "Paste or type the API key. It stays hidden here and goes only to the credential file.", .{ .style = dim });
        const row = @min(body.rows -| 1, used + 1);
        return o.drawSecret(body, row, panel_x, body_y);
    }

    fn drawLogin(o: *Overlay, full: tui.View, panel_x: usize, body_y: usize) !tui.Position {
        const output = if (o.job) |job| std.mem.trim(u8, job.output.items, " \t\r\n") else "";
        const reserve: usize = if (o.awaiting_code and full.rows >= 4) 2 else 0;
        // A long sign-in URL needs the space more than the logo does.
        const needed = tui.measureSpans(full.cols -| (logos.cols + 2), &.{.{ .text = output }}, .{});
        const body = if (needed <= full.rows - reserve) try o.drawLogo(full, o.login_provider.?) else full;
        _ = try tui.drawText(body.sub(0, 0, body.cols, body.rows - reserve), if (output.len > 0) output else "Signing in…", .{});
        if (reserve == 0) return .{ .row = 1 + body_y, .col = panel_x + 3 };
        return o.drawSecret(body, body.rows - 1, panel_x, body_y);
    }

    fn drawSecret(o: *Overlay, body: tui.View, row: usize, panel_x: usize, body_y: usize) !tui.Position {
        _ = try body.text(0, row, "›", accent);
        const room = body.cols -| 2;
        const shown = @min(room, o.input.items.len);
        for (0..shown) |i| _ = try body.text(2 + i, row, "•", .{});
        return .{ .row = 1 + body_y + row, .col = panel_x + 3 + 2 + shown };
    }
};

fn move(index: *usize, count: usize, pressed: tui.Key) bool {
    if (count == 0) return false;
    switch (pressed.code) {
        .up => index.* = (index.* + count - 1) % count,
        .down => index.* = (index.* + 1) % count,
        .page_up => index.* -|= 8,
        .page_down => index.* = @min(index.* + 8, count - 1),
        .home => index.* = 0,
        .end => index.* = count - 1,
        else => return false,
    }
    return true;
}

fn containsIgnoreCase(text: []const u8, needle: []const u8) bool {
    if (needle.len > text.len) return false;
    for (0..text.len - needle.len + 1) |i|
        if (std.ascii.eqlIgnoreCase(text[i..][0..needle.len], needle)) return true;
    return false;
}

fn firstRow(selected: usize, total: usize, rows: usize) usize {
    if (rows == 0) return 0;
    return @min(selected -| (rows - 1), total -| rows);
}

/// The single-line `/settings` or `/login` command (or its `./` form).
/// Pasting a block that mentions one stays a prompt.
fn panelCommand(text: []const u8) ?enum { settings, login } {
    const trimmed = std.mem.trim(u8, text, " \t\n");
    if (std.mem.findScalar(u8, trimmed, '\n') != null) return null;
    const name = trimmed[0 .. std.mem.findAny(u8, trimmed, " \t") orelse trimmed.len];
    if (eql(name, "/settings") or eql(name, "./settings")) return .settings;
    if (eql(name, "/login") or eql(name, "./login")) return .login;
    return null;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

test "Settings only logs in and chooses catalog models" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var env = std.process.Environ.Map.init(alloc);
    try env.put("MCODE_CONFIG_DIR", try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}/config", .{tmp.sub_path}));
    var saved = try Settings.init(alloc, std.testing.io, &env);
    _ = try saved.setText(.base_url, "https://example.com/v1");
    _ = try saved.setText(.model, "mock-1");
    _ = try saved.setText(.protocol, "anthropic");
    _ = try saved.setText(.trace, "off");
    var overlay: Overlay = .{ .gpa = std.testing.allocator, .saved = &saved };
    defer overlay.deinit();

    try std.testing.expect(panelCommand("/settings") == .settings);
    try std.testing.expect(panelCommand(" ./settings ") == .settings);
    try std.testing.expect(panelCommand("/settings\nplease") == null);
    try overlay.openText("/settings");
    var canvas = tui.Canvas.init(std.testing.allocator);
    defer canvas.deinit();
    _ = try overlay.draw(&canvas, .{ .cols = 80, .rows = 24 });
    var out: std.Io.Writer.Allocating = .init(alloc);
    try canvas.write(&out.writer);
    try std.testing.expect(std.mem.find(u8, out.written(), "Provider login") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "Model") != null);
    for ([_][]const u8{ "base-url", "protocol", "trace" }) |gone|
        try std.testing.expect(std.mem.find(u8, out.written(), gone) == null);
    _ = try overlay.draw(&canvas, .{ .cols = 40, .rows = 6 });
    try std.testing.expectEqual(@as(usize, 6), canvas.rows);

    const key = struct {
        fn press(code: tui.Code) tui.Event {
            return .{ .key = .{ .code = code } };
        }
    }.press;
    // Token stats toggle in place and wrap back round to the first row.
    try overlay.handle(key(.up));
    try overlay.handle(key(.enter));
    try std.testing.expect(overlay.mode == .browse and !saved.statsEnabled());
    try overlay.handle(key(.enter));
    try std.testing.expect(saved.statsEnabled() and saved.trace == false);
    // The mode row steps through what this endpoint accepts.
    try overlay.handle(key(.up));
    try overlay.handle(key(.enter));
    try std.testing.expectEqual(modes.Mode.standard, saved.mode.?);
    for (0..3) |_| try overlay.handle(key(.enter));
    try std.testing.expectEqual(modes.Mode.none, saved.mode.?);
    try overlay.handle(key(.down));
    try overlay.handle(key(.down));
    // An unsigned API-key provider asks for a hidden key, not a model.
    try overlay.handle(key(.enter));
    for (auth.catalog, 0..) |def, i| if (eql(def.id, "groq")) {
        overlay.provider = i;
    };
    try overlay.handle(key(.enter));
    try std.testing.expect(overlay.mode == .key);
    try overlay.handle(.{ .paste = "secret-key\n" });
    _ = try overlay.draw(&canvas, .{ .cols = 80, .rows = 24 });
    out.clearRetainingCapacity();
    try canvas.write(&out.writer);
    try std.testing.expect(std.mem.find(u8, out.written(), "secret-key") == null);
    try overlay.handle(key(.escape));
    try overlay.handle(key(.escape));

    // /login lands on the provider list, or on a named provider's sign-in.
    try std.testing.expect(panelCommand(" ./login groq ") == .login);
    try std.testing.expect(panelCommand("/login\nplease") == null);
    try std.testing.expect(panelCommand("/logins") == null);
    try overlay.openText("/login");
    try std.testing.expect(overlay.open and overlay.mode == .providers and !overlay.status_bad);
    _ = try overlay.draw(&canvas, .{ .cols = 80, .rows = 24 });
    out.clearRetainingCapacity();
    try canvas.write(&out.writer);
    try std.testing.expect(std.mem.find(u8, out.written(), "█") != null);
    // A 60-column split still has room for the logo beside the names.
    _ = try overlay.draw(&canvas, .{ .cols = 60, .rows = 24 });
    out.clearRetainingCapacity();
    try canvas.write(&out.writer);
    try std.testing.expect(std.mem.find(u8, out.written(), "█") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), auth.catalog[overlay.provider].name) != null);
    _ = try overlay.draw(&canvas, .{ .cols = 50, .rows = 24 });
    out.clearRetainingCapacity();
    try canvas.write(&out.writer);
    try std.testing.expect(std.mem.find(u8, out.written(), "█") == null);
    try overlay.openText("/login groq");
    try std.testing.expect(overlay.mode == .key);
    try std.testing.expectEqualStrings("groq", overlay.login_provider.?.id);
    try overlay.handle(key(.escape));
    try std.testing.expect(overlay.mode == .providers);
    try std.testing.expectEqualStrings("groq", auth.catalog[overlay.provider].id);
    // Neither a typo nor a key typed after the provider is echoed or used.
    for ([_][]const u8{ "/login sk-secret", "/login groq sk-secret" }) |text| {
        try overlay.openText(text);
        try std.testing.expect(overlay.mode == .providers and overlay.status_bad);
        try std.testing.expect(std.mem.find(u8, overlay.status.items, "sk-secret") == null);
    }
    try overlay.handle(key(.escape));

    // Catalog text drives the picker: duplicates collapse, the current
    // model starts selected, and filtering doesn't require its full id.
    overlay.mode = .models;
    overlay.models_return = .browse;
    overlay.target_provider = null;
    overlay.target_base = saved.base_url;
    overlay.wanted_model = saved.model;
    try overlay.installModels("mock-2\nmock-1\nmock-2\n");
    try std.testing.expectEqual(@as(usize, 2), overlay.models.items.len);
    try std.testing.expectEqual(@as(usize, 1), overlay.model_index);
    try overlay.handle(.{ .key = .{ .code = .character, .char = '2' } });
    try overlay.handle(key(.enter));
    try std.testing.expectEqualStrings("mock-2", saved.model.?);
    try std.testing.expect(saved.base_url != null and saved.protocol == .anthropic and saved.trace == false);

    // A catalog that dropped the saved model doesn't silently replace it.
    overlay.mode = .models;
    overlay.wanted_model = saved.model;
    try overlay.installModels("other\n");
    try std.testing.expect(std.mem.find(u8, overlay.status.items, "isn't in the catalog") != null);
    try overlay.handle(key(.escape));
    try std.testing.expectEqualStrings("mock-2", saved.model.?);

    // Provider and model save together; unrelated defaults survive.
    overlay.mode = .models;
    overlay.models_return = .providers;
    overlay.target_provider = auth.find("groq").?;
    overlay.target_base = null;
    overlay.wanted_model = null;
    try overlay.installModels("g-1\ng-2\n");
    try overlay.handle(key(.down));
    try overlay.handle(key(.enter));
    try std.testing.expectEqualStrings("groq", saved.provider.?);
    try std.testing.expectEqualStrings("g-2", saved.model.?);
    try std.testing.expect(saved.base_url == null and saved.protocol == null and saved.trace == false);

    overlay.mode = .models;
    try overlay.installModels("");
    try std.testing.expect(std.mem.find(u8, overlay.status.items, "listed no models") != null);
    try overlay.handle(key(.escape));
    try overlay.handle(key(.escape));
    try std.testing.expect(!overlay.open);
}
