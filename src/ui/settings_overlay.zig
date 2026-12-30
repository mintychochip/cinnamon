//! `/settings` as a panel over the live composer. It signs in to a
//! provider and edits model roles, whose picker lists every signed-in
//! provider together. The first role is always `default`, the saved
//! selection mcode starts on, so the main model needs no row of its own.
//! It also previews the predefined themes on a sample transcript.
//! `/login` opens the same panel at the sign-in step.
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
const theme = @import("theme.zig");
const settings_mod = @import("../config/settings.zig");
const Settings = settings_mod.Settings;
const Job = @import("../config/settings_job.zig").Job;

const accent: tui.Style = .{ .fg = .cyan, .bold = true };
const border: tui.Style = .{ .fg = .cyan };
const dim: tui.Style = .{ .dim = true };
const bad: tui.Style = .{ .fg = .red };
const good: tui.Style = .{ .fg = .green };

const Mode = enum { browse, providers, key, login, models, roles, role, field, themes };

/// Narrower panels keep their columns for text instead of a logo.
const logo_min_cols = 50;

const browse_rows = [_][]const u8{ "Provider login", "Model roles", "Decision model", "Theme", "Token stats" };
const role_rows = [_][]const u8{ "Model", "Used for", "Instructions", "Mode", "Remove" };
/// Default isn't delegated work, so it has no description or instructions
/// to edit, and mcode always starts on something.
const default_role_rows = [_][]const u8{ "Model", "Mode" };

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
    /// Roles were saved; the session clears this once the system prompt
    /// has them.
    roles_changed: bool = false,
    role_index: usize = 0,
    role_row: usize = 0,
    /// The role being edited, its text owned by the settings arena.
    draft: settings_mod.Role = .{ .name = "", .model = "auto" },
    /// The draft is new and nothing has been saved yet.
    adding: bool = false,
    removing: bool = false,
    field: Field = .name,
    /// Byte offset of the cursor in `input` while editing a field.
    field_at: usize = 0,
    /// The model list is for the draft role: `provider/model` from every
    /// signed-in provider, after an `auto` entry.
    picking_role: bool = false,
    /// "All", then each provider in the list. Empty outside a role's list.
    tabs: std.ArrayList([]const u8) = .empty,
    tab: usize = 0,
    /// The theme under the cursor, where zero is the terminal's own
    /// colours, and the one saved when the picker opened. Moving
    /// previews for real, so Esc has to know where to go back to.
    theme_index: usize = 0,
    theme_home: usize = 0,
    /// A theme was kept or previewed while work may have landed behind
    /// the panel; the session clears this once it has repainted the
    /// visible transcript in the saved one.
    theme_changed: bool = false,

    const Field = enum {
        name,
        description,
        prompt,
        /// Not a role's: the endpoint behind `m.decide`.
        decider,

        fn max(f: Field) usize {
            return switch (f) {
                .name => 32,
                .description => 200,
                .prompt => 16 * 1024,
                .decider => 256,
            };
        }
    };

    pub fn deinit(o: *Overlay) void {
        o.cancelJob();
        o.model_text.deinit(o.gpa);
        o.models.deinit(o.gpa);
        o.filtered.deinit(o.gpa);
        o.filter.deinit(o.gpa);
        o.tabs.deinit(o.gpa);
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
        // The file may have moved since startup, from another terminal
        // or a preview somebody walked away from. Saved wins here.
        const saved_theme = if (o.saved.theme) |id| theme.find(id) else null;
        if (theme.current() != saved_theme) {
            theme.use(saved_theme);
            o.theme_changed = true;
        }
        var words = std.mem.tokenizeAny(u8, std.mem.trim(u8, text, " \t\n"), " \t");
        _ = words.next();
        const arg = words.next();
        const extra = words.next() != null;
        if (panelCommand(text) == .login) return o.openLogin(arg, extra);
        if (arg) |word| {
            if (eql(word, "roles") and !extra) return o.beginRoles();
            if ((eql(word, "theme") or eql(word, "themes")) and !extra) return o.beginThemes();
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

    fn fetchModels(o: *Overlay, return_mode: Mode) !void {
        o.picking_role = false;
        var args: [2][]const u8 = .{ "models", undefined };
        var count: usize = 1;
        if (o.target_provider) |def| {
            args[1] = def.id;
            count = 2;
        }
        try o.fetch(return_mode, args[0..count]);
    }

    fn fetch(o: *Overlay, return_mode: Mode, args: []const []const u8) !void {
        o.cancelJob();
        o.mode = .models;
        o.models_return = return_mode;
        o.job_kind = .models;
        o.tabs.clearRetainingCapacity();
        o.tab = 0;
        o.models.clearRetainingCapacity();
        o.filtered.clearRetainingCapacity();
        o.filter.clearRetainingCapacity();
        o.model_index = 0;
        o.status.clearRetainingCapacity();
        o.job = Job.start(o.gpa, o.saved.io, o.saved.env, args) catch |err| {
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
            if (!done.?) return o.jobError(&finished);
            if (o.picking_role) std.mem.replaceScalar(u8, finished.output.items, '\t', '/');
            try o.installModels(finished.output.items);
            // One provider being down still leaves the others to choose from.
            if (o.picking_role and o.status.items.len == 0 and finished.errors.items.len > 0) try o.jobError(&finished);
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
        o.tabs.clearRetainingCapacity();
        o.tab = 0;
        if (o.picking_role) {
            // Auto falls back to the parent when nothing suits, which
            // makes no sense for the model mcode itself starts on.
            if (!o.onDefault()) try o.models.append(o.gpa, "auto");
            try o.tabs.append(o.gpa, "All");
        }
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
            if (o.picking_role) {
                const id = providerOf(model);
                for (o.tabs.items) |known| {
                    if (eql(known, id)) break;
                } else try o.tabs.append(o.gpa, id);
            }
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
            const everywhere = o.tab == 0 or eql(model, "auto");
            if (!everywhere and !eql(providerOf(model), o.tabs.items[o.tab])) continue;
            // Words match in any order, so "claude opus" and "opus 5" work.
            var words = std.mem.tokenizeScalar(u8, o.filter.items, ' ');
            while (words.next()) |word| {
                if (!containsIgnoreCase(model, word)) break;
            } else try o.filtered.append(o.gpa, i);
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
                .field => try o.insert(text),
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
                    .roles => try o.pickingRole(pressed),
                    .role => try o.editingRole(pressed),
                    .field => try o.editingField(pressed),
                    .themes => try o.pickingTheme(pressed),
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
            .roles => o.mode = .browse,
            .themes => {
                theme.use(themeAt(o.theme_home));
                o.mode = .browse;
            },
            .role => o.mode = .roles,
            .field => {
                o.clearInput();
                o.mode = if (o.field == .decider) .browse else if (o.adding) .roles else .role;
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
            1 => o.beginRoles(),
            2 => {
                o.adding = false;
                try o.beginField(.decider);
            },
            3 => o.beginThemes(),
            else => try o.toggleStats(),
        }
    }

    /// Steps through what the selected provider can run with this model.
    fn nextMode(o: *Overlay) !void {
        const def = o.currentProvider();
        if (def == null and o.saved.base_url == null) return o.setStatus(true, "Sign in to a provider first");
        const id = if (def) |d| d.id else "custom";
        const anthropic = (if (def) |d| d.protocol else o.saved.protocol orelse .chat) == .anthropic;
        const next = try o.modeAfter(id, anthropic, o.currentModel() orelse "", o.saved.mode orelse .none) orelse
            return o.setStatus(false, "This provider has no inference modes");
        _ = o.saved.setText(.mode, @tagName(next)) catch return o.setStatus(true, o.saved.message);
        o.draft = o.defaultRole();
        o.status.clearRetainingCapacity();
        o.status_bad = false;
        try o.status.print(o.gpa, "Mode {t} from the next start · /mode {t} for this session", .{ next, next });
    }

    fn modeAfter(o: *Overlay, id: []const u8, anthropic: bool, model: []const u8, now: modes.Mode) !?modes.Mode {
        const offers = modes.offered(id, anthropic);
        if (offers.len == 0) return null;
        var at: usize = for (offers, 1..) |e, i| {
            if (e.mode == now) break i;
        } else 0;
        while (true) {
            at = (at + 1) % (offers.len + 1);
            if (at == 0) return .none;
            if (try modes.fits(o.saved.arena, id, anthropic, model, offers[at - 1].mode)) return offers[at - 1].mode;
        }
    }

    // -- Themes ---------------------------------------------------------

    fn beginThemes(o: *Overlay) void {
        o.mode = .themes;
        o.signing_in = false;
        o.status.clearRetainingCapacity();
        o.theme_index = themeIndex(o.saved.theme);
        o.theme_home = o.theme_index;
        theme.use(themeAt(o.theme_index));
    }

    /// Arrows put the scheme in force rather than describing it. The
    /// panel, the preview and any work landing behind them all show the
    /// real thing, and Esc puts the saved one back.
    fn pickingTheme(o: *Overlay, pressed: tui.Key) !void {
        const count = theme.themes.len + 1;
        if (move(&o.theme_index, count, pressed)) return o.previewTheme();
        switch (pressed.code) {
            .enter => try o.keepTheme(),
            .character => if (!pressed.ctrl and !pressed.alt) switch (pressed.char) {
                'j' => {
                    o.theme_index = (o.theme_index + 1) % count;
                    o.previewTheme();
                },
                'k' => {
                    o.theme_index = (o.theme_index + count - 1) % count;
                    o.previewTheme();
                },
                ' ' => try o.keepTheme(),
                else => {},
            },
            else => {},
        }
    }

    fn previewTheme(o: *Overlay) void {
        theme.use(themeAt(o.theme_index));
        // Work landing behind the panel takes these colours, so even a
        // preview somebody escapes from earns one repaint on the way out.
        if (o.theme_index != o.theme_home) o.theme_changed = true;
    }

    fn keepTheme(o: *Overlay) !void {
        const chosen = themeAt(o.theme_index);
        _ = o.saved.setText(.theme, if (chosen) |t| t.id else theme.terminal_id) catch
            return o.setStatus(true, o.saved.message);
        // Keeping what's already saved doesn't earn a repaint.
        if (o.theme_index != o.theme_home) o.theme_changed = true;
        o.theme_home = o.theme_index;
        o.mode = .browse;
        o.status.clearRetainingCapacity();
        o.status_bad = false;
        try o.status.print(o.gpa, "Theme {s}", .{theme.nameOf(o.saved.theme)});
    }

    // -- Roles ----------------------------------------------------------

    fn beginRoles(o: *Overlay) void {
        o.mode = .roles;
        o.signing_in = false;
        o.status.clearRetainingCapacity();
        o.role_index = @min(o.role_index, o.saved.roles.items.len + 1);
    }

    /// Default comes first, then the saved roles. The last row adds one.
    fn pickingRole(o: *Overlay, pressed: tui.Key) !void {
        const count = o.saved.roles.items.len + 2;
        if (move(&o.role_index, count, pressed)) return;
        if (pressed.code == .character and !pressed.ctrl and !pressed.alt) switch (pressed.char) {
            'j' => o.role_index = (o.role_index + 1) % count,
            'k' => o.role_index = (o.role_index + count - 1) % count,
            'a' => o.role_index = count - 1,
            ' ' => {},
            else => return,
        };
        const opens = pressed.code == .enter or (pressed.code == .character and (pressed.char == ' ' or pressed.char == 'a'));
        if (!opens) return;
        o.status.clearRetainingCapacity();
        if (o.role_index == count - 1) {
            o.adding = true;
            return o.beginField(.name);
        }
        o.adding = false;
        o.removing = false;
        o.draft = if (o.role_index == 0) o.defaultRole() else o.saved.roles.items[o.role_index - 1];
        o.role_row = 0;
        o.mode = .role;
    }

    fn editingRole(o: *Overlay, pressed: tui.Key) !void {
        if (move(&o.role_row, o.roleRows().len, pressed)) {
            if (o.removing) o.status.clearRetainingCapacity();
            o.removing = false;
            return;
        }
        if (pressed.code != .enter and !(pressed.code == .character and pressed.char == ' ' and !pressed.ctrl)) return;
        if (o.onDefault()) return if (o.role_row == 0) o.beginRoleModels() else o.nextMode();
        switch (o.role_row) {
            0 => try o.beginRoleModels(),
            1 => try o.beginField(.description),
            2 => try o.beginField(.prompt),
            3 => {
                if (o.draft.auto()) return o.setStatus(true, "Choose a model first; auto picks run without a mode");
                const id = o.draft.provider orelse o.homeId();
                const anthropic = (if (auth.find(id)) |def| def.protocol else o.saved.protocol orelse .chat) == .anthropic;
                const next = try o.modeAfter(id, anthropic, o.draft.model, o.draft.mode orelse .none) orelse
                    return o.setStatus(false, "This provider has no inference modes");
                var role = o.draft;
                role.mode = if (next == .none) null else next;
                if (try o.saveRole(role)) try o.setStatus(false, "Saved · applies to the next subagent");
            },
            else => {
                if (!o.removing) {
                    o.removing = true;
                    return o.setStatus(true, "Press Enter again to remove this role");
                }
                o.removing = false;
                _ = o.saved.unsetRole(o.draft.name) catch return o.setStatus(true, o.saved.message);
                o.saved.load() catch return o.setStatus(true, o.saved.message);
                o.roles_changed = true;
                o.beginRoles();
                o.status_bad = false;
                for (o.saved.roles.items) |role| {
                    if (eql(role.name, o.draft.name)) break try o.status.print(o.gpa, "{s} is back to its default", .{role.name});
                } else try o.status.print(o.gpa, "Removed {s}", .{o.draft.name});
            },
        }
    }

    fn saveRole(o: *Overlay, role: settings_mod.Role) !bool {
        o.saved.setRole(role) catch {
            try o.setStatus(true, o.saved.message);
            return false;
        };
        o.saved.load() catch {
            try o.setStatus(true, o.saved.message);
            return false;
        };
        for (o.saved.roles.items, 0..) |saved, i| if (eql(saved.name, role.name)) {
            o.role_index = i + 1;
            o.draft = saved;
        };
        o.roles_changed = true;
        return true;
    }

    /// Default as a role, built from the saved selection rather than
    /// stored beside the other roles. Provider, endpoint, model and mode
    /// move as one choice at startup, and keeping that in one place is
    /// what stops a model landing on an endpoint it doesn't belong to.
    fn defaultRole(o: *Overlay) settings_mod.Role {
        return .{
            .name = settings_mod.default_role,
            .model = o.currentModel() orelse "",
            .provider = if (o.saved.base_url == null) if (o.currentProvider()) |def| def.id else null else null,
            .mode = o.saved.mode,
            .description = "what mcode starts on",
        };
    }

    fn onDefault(o: *Overlay) bool {
        return eql(o.draft.name, settings_mod.default_role);
    }

    fn roleRows(o: *Overlay) []const []const u8 {
        return if (o.onDefault()) &default_role_rows else &role_rows;
    }

    /// Default in the catalog's own `provider/model` spelling. Null when
    /// no catalog could list it, as with a model saved before any login.
    fn defaultEntry(o: *Overlay, buf: []u8) ?[]const u8 {
        const model = o.currentModel() orelse return null;
        const id = if (o.saved.base_url != null)
            "custom"
        else if (o.currentProvider()) |def|
            def.id
        else
            return null;
        return std.fmt.bufPrint(buf, "{s}/{s}", .{ id, model }) catch null;
    }

    /// What the catalog calls the endpoint a role without a provider uses.
    fn homeId(o: *Overlay) []const u8 {
        return if (o.currentProvider()) |def| def.id else "custom";
    }

    fn roleModel(o: *Overlay, buf: []u8, role: settings_mod.Role) []const u8 {
        if (eql(role.name, settings_mod.default_role)) {
            if (role.model.len == 0) return "Choose a model";
            const id = role.provider orelse if (o.saved.base_url != null) "custom" else return role.model;
            return std.fmt.bufPrint(buf, "{s}/{s}", .{ id, role.model }) catch role.model;
        }
        const text = if (role.auto())
            (if (role.provider) |id| std.fmt.bufPrint(buf, "auto from {s}", .{id}) else "auto")
        else
            std.fmt.bufPrint(buf, "{s}/{s}", .{ role.provider orelse o.homeId(), role.model });
        return text catch role.model;
    }

    fn beginRoleModels(o: *Overlay) !void {
        o.picking_role = true;
        // A custom model is only saved back onto the endpoint whose
        // catalog listed it.
        o.target_base = o.saved.base_url;
        var buf: [320]u8 = undefined;
        o.wanted_model = if (o.onDefault())
            if (o.defaultEntry(&buf)) |entry| try o.saved.arena.dupe(u8, entry) else null
        else if (o.draft.auto())
            "auto"
        else
            try std.fmt.allocPrint(o.saved.arena, "{s}/{s}", .{ o.draft.provider orelse o.homeId(), o.draft.model });
        try o.fetch(.role, &.{"--mcode-catalog"});
    }

    /// Default saves through the startup selection, so choosing from
    /// another provider replaces the endpoint and mode with it.
    fn chooseDefaultModel(o: *Overlay, choice: []const u8) !void {
        const id = providerOf(choice);
        if (id.len == choice.len) return o.setStatus(true, "That catalog entry doesn't name a provider");
        const model = choice[id.len + 1 ..];
        o.saved.selectModel(if (eql(id, "custom")) null else id, o.target_base, model) catch
            return o.setStatus(true, o.saved.message);
        o.changed = true;
        o.role_index = 0;
        o.draft = o.defaultRole();
        o.mode = .role;
        if (o.signed_out) o.open = false;
        o.status_bad = false;
        o.status.clearRetainingCapacity();
        try o.status.print(o.gpa, "Saved {s} · applies next launch", .{choice});
        if (o.saved.override(.model)) |name| try o.status.print(o.gpa, " · {s} still wins", .{name});
    }

    fn chooseRoleModel(o: *Overlay, choice: []const u8) !void {
        if (o.onDefault()) return o.chooseDefaultModel(choice);
        const arena = o.saved.arena;
        var role = o.draft;
        const auto = eql(choice, "auto");
        // On a provider's tab, auto means the best of that provider.
        const id = if (!auto) providerOf(choice) else if (o.tab > 0) o.tabs.items[o.tab] else "custom";
        role.provider = if (eql(id, "custom")) null else try arena.dupe(u8, id);
        role.model = if (auto) "auto" else try arena.dupe(u8, choice[id.len + 1 ..]);
        // A mode is chosen for one model.
        role.mode = null;
        if (!try o.saveRole(role)) return;
        o.mode = .role;
        o.status_bad = false;
        o.status.clearRetainingCapacity();
        var buf: [320]u8 = undefined;
        try o.status.print(o.gpa, "Saved {s} · applies to the next subagent", .{o.roleModel(&buf, o.draft)});
    }

    fn beginField(o: *Overlay, field: Field) !void {
        o.clearInput();
        o.status.clearRetainingCapacity();
        o.mode = .field;
        o.field = field;
        if (!o.adding) try o.input.appendSlice(o.gpa, switch (field) {
            .name => "",
            .description => o.draft.description orelse "",
            .prompt => o.draft.prompt orelse "",
            .decider => o.saved.decider orelse "",
        });
        o.field_at = o.input.items.len;
    }

    fn insert(o: *Overlay, text: []const u8) !void {
        var clean: std.ArrayList(u8) = .empty;
        defer clean.deinit(o.gpa);
        for (text) |c| {
            if (c == '\n' and o.field != .prompt) break;
            if (c == '\t') try clean.append(o.gpa, ' ') else if (c == '\n' or (c >= 0x20 and c != 0x7f)) try clean.append(o.gpa, c);
        }
        if (o.input.items.len + clean.items.len > o.field.max()) return o.setStatus(true, "That's too long");
        try o.input.insertSlice(o.gpa, o.field_at, clean.items);
        o.field_at += clean.items.len;
        o.status.clearRetainingCapacity();
    }

    fn editingField(o: *Overlay, pressed: tui.Key) !void {
        const text = o.input.items;
        var before = o.field_at -| 1;
        while (before > 0 and text[before] & 0xC0 == 0x80) before -= 1;
        var after = @min(o.field_at + 1, text.len);
        while (after < text.len and text[after] & 0xC0 == 0x80) after += 1;
        switch (pressed.code) {
            .enter => if (pressed.alt or pressed.shift) try o.insert("\n") else try o.saveField(),
            .left => o.field_at = before,
            .right => o.field_at = after,
            .home => o.field_at = 0,
            .end => o.field_at = text.len,
            .backspace => {
                o.input.replaceRangeAssumeCapacity(before, o.field_at - before, "");
                o.field_at = before;
            },
            .delete => o.input.replaceRangeAssumeCapacity(o.field_at, after - o.field_at, ""),
            .character => if (pressed.ctrl) switch (pressed.char) {
                'a' => o.field_at = 0,
                'e' => o.field_at = text.len,
                'j' => try o.insert("\n"),
                'u' => {
                    o.clearInput();
                    o.field_at = 0;
                },
                else => {},
            } else if (!pressed.alt) {
                var buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(pressed.char, &buf) catch return;
                try o.insert(buf[0..n]);
            },
            else => {},
        }
    }

    /// A new role asks for its name, then what it's for. That's enough to
    /// pick a model from, so it's saved there and the rest is optional.
    fn saveField(o: *Overlay) !void {
        const text = try o.saved.arena.dupe(u8, std.mem.trim(u8, o.input.items, " \t\r\n"));
        var role = o.draft;
        switch (o.field) {
            .name => {
                o.saved.checkRoleName(text) catch return o.setStatus(true, "Use 1 to 32 letters, digits, - or _");
                if (eql(text, settings_mod.default_role))
                    return o.setStatus(true, "default is already there · it's the model mcode starts on");
                for (o.saved.roles.items) |known| if (eql(known.name, text))
                    return o.setStatus(true, "There's already a role with that name");
                o.draft = .{ .name = text, .model = "auto" };
                return o.beginField(.description);
            },
            .description => role.description = if (text.len > 0) text else null,
            .prompt => role.prompt = if (text.len > 0) text else null,
            .decider => {
                if (text.len > 0) {
                    _ = o.saved.setText(.decider, text) catch return o.setStatus(true, o.saved.message);
                } else _ = o.saved.unset(.decider) catch return o.setStatus(true, o.saved.message);
                o.clearInput();
                o.mode = .browse;
                return o.setStatus(false, if (text.len > 0) "Saved · applies from the next start" else "Back to auto from the next start");
            },
        }
        if (o.adding and text.len == 0) return o.setStatus(true, "Say what it's for, so the right work and model go to it");
        if (!try o.saveRole(role)) return;
        const added = o.adding;
        o.adding = false;
        o.removing = false;
        o.role_row = if (added) 0 else o.role_row;
        o.clearInput();
        o.mode = .role;
        try o.setStatus(false, if (added) "Added · its model is picked automatically unless you choose one" else "Saved · applies to the next subagent");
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
        if (o.tabs.items.len > 0 and (pressed.code == .tab or pressed.code == .left or pressed.code == .right)) {
            const back_one = pressed.code == .left or pressed.shift;
            o.tab = (o.tab + if (back_one) o.tabs.items.len - 1 else 1) % o.tabs.items.len;
            o.model_index = 0;
            return o.rebuildFilter();
        }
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
        if (o.picking_role) return o.chooseRoleModel(model);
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
                .roles => "Default is what mcode starts on · the rest are for subagents",
                .themes => if (themeAt(o.theme_index)) |t| t.about else theme.terminal_about,
                .role => if (o.onDefault()) "Role default · what mcode starts on" else std.fmt.bufPrint(&buf, "Role {s}", .{o.draft.name}) catch "Role",
                .field => if (o.field == .decider) "Decision model · judges roles and answers m.decide" else if (o.field == .name) "Add a role" else std.fmt.bufPrint(&buf, "{s} {s}", .{ if (o.adding) "Add role" else "Role", o.draft.name }) catch "Role",
                .models => if (o.picking_role)
                    std.fmt.bufPrint(&buf, "Model for {s} · from every provider you're signed in to", .{o.draft.name}) catch "Models"
                else if (o.target_provider) |def|
                    std.fmt.bufPrint(&buf, "Model for default · fetched from the {s} catalog", .{def.name}) catch "Models"
                else
                    "Model for default · fetched from the custom endpoint",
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
            .roles => cursor = try o.drawRoles(body, x, y),
            .role => cursor = try o.drawRole(body, x, y),
            .field => cursor = try o.drawField(body, x, y),
            .themes => cursor = try o.drawThemes(body, x, y),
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
            .roles => "↑↓ move · Enter open · A add · Esc back",
            .themes => "↑↓ preview · Enter keep · Esc back without keeping it",
            .role => "↑↓ move · Enter change · Esc back",
            .field => if (o.field == .prompt) "Enter save · Ctrl-J new line · Ctrl-U clear · Esc cancel" else if (o.adding) "Enter continue · Esc cancel" else "Enter save · Esc cancel",
            .models => if (o.job != null) "Fetching the catalog · Esc cancels it" else if (o.tabs.items.len > 2) "↑↓ move · ←→ provider · type to filter · Enter choose · Esc back" else "↑↓ move · type to filter · Enter choose · Esc back",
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
            } else if (i == 1) {
                // The value is default's model. Removing its old row
                // shouldn't hide what mcode starts on.
                const model = o.currentModel();
                _ = try tui.drawPreview(body.sub(18, row, value_room, 1), model orelse "Choose a model", if (model == null) dim else .{});
                if (body.cols > detail_x + 8) {
                    var buf: [32]u8 = undefined;
                    const count = o.saved.roles.items.len + 1;
                    const text = std.fmt.bufPrint(&buf, "default · {d} role{s}", .{ count, if (count == 1) "" else "s" }) catch "";
                    _ = try tui.drawPreview(body.sub(detail_x, row, body.cols - detail_x, 1), text, dim);
                }
            } else if (i == 2) {
                _ = try tui.drawPreview(body.sub(18, row, value_room, 1), o.saved.decider orelse "auto", .{});
                if (body.cols > detail_x + 8) _ = try tui.drawPreview(body.sub(detail_x, row, body.cols - detail_x, 1), "quick yes/no and sorting", dim);
            } else if (i == 3) {
                _ = try tui.drawPreview(body.sub(18, row, value_room, 1), theme.nameOf(o.saved.theme), .{});
                if (body.cols > detail_x + 8) _ = try tui.drawPreview(body.sub(detail_x, row, body.cols - detail_x, 1), "colours for the chat", dim);
            } else {
                _ = try tui.drawPreview(body.sub(18, row, value_room, 1), if (o.saved.statsEnabled()) "On" else "Off", .{});
                if (body.cols > detail_x + 8) _ = try tui.drawPreview(body.sub(detail_x, row, body.cols - detail_x, 1), "↑ in ↓ out · tok/s", dim);
            }
        }
        return cursor;
    }

    fn drawThemes(o: *Overlay, body: tui.View, panel_x: usize, body_y: usize) !tui.Position {
        const total = theme.themes.len + 1;
        const first = firstRow(o.theme_index, total, body.rows);
        // A sample transcript needs real room. Narrower panels keep the
        // list and put each scheme's own colours beside its name, since
        // the panel itself is already previewing the one under the cursor.
        const preview = body.cols >= 60;
        const list = body.sub(0, 0, if (preview) 23 else body.cols, body.rows);
        var cursor: tui.Position = .{ .row = 1 + body_y, .col = panel_x + 3 };
        for (first..@min(total, first + body.rows), 0..) |i, row| {
            const selected = i == o.theme_index;
            if (selected) {
                _ = try list.text(0, row, "›", accent);
                cursor = .{ .row = 1 + body_y + row, .col = panel_x + 3 };
            }
            const candidate = themeAt(i);
            _ = try tui.drawPreview(list.sub(2, row, list.cols -| 2, 1), if (candidate) |c| c.name else "Terminal", if (selected) accent else .{});
            if (i == o.theme_home and list.cols > 20) _ = try list.text(20, row, "✓", good);
            if (!preview) if (candidate) |c| if (body.cols > 30) {
                for ([_]u24{ c.cyan, c.lavender, c.pink, c.green, c.yellow, c.red }, 0..) |color, n|
                    _ = try body.text(24 + n * 2, row, "●", .{ .fg = theme.ink(color) });
            };
        }
        if (preview) try drawThemePreview(body.sub(25, 0, body.cols - 25, body.rows), themeAt(o.theme_index));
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
        // One provider needs no tabs beside All.
        if (o.tabs.items.len > 2 and list.rows >= 5) {
            var tabs: tui.Tabs = .{ .items = o.tabs.items, .selected = o.tab, .selected_style = .{ .fg = .cyan, .bold = true, .underline = true } };
            try tabs.draw(list.sub(0, 0, list.cols, 1));
            list = list.sub(0, 2, list.cols, list.rows - 2);
            list_y += 2;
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
            if (list.cols <= 3) continue;
            const style: tui.Style = if (selected) accent else .{};
            if (!o.picking_role) {
                _ = try tui.drawPreview(list.sub(3, row, list.cols - 3, 1), model, style);
                continue;
            }
            if (eql(model, "auto")) {
                var buf: [128]u8 = undefined;
                const what = if (o.tab == 0) "picks one to suit the role" else std.fmt.bufPrint(&buf, "picks the best from {s} to suit the role", .{o.tabs.items[o.tab]}) catch "";
                const used = try list.text(3, row, "auto", style);
                _ = try tui.drawPreview(list.sub(@min(5 + used, list.cols), row, list.cols -| (5 + used), 1), what, dim);
                continue;
            }
            // The tab already says which provider it is.
            const shown = if (o.tab == 0) model else model[providerOf(model).len + 1 ..];
            var x = 5 + try tui.drawPreview(list.sub(3, row, list.cols - 3, 1), shown, style);
            var default_buf: [320]u8 = undefined;
            if (o.defaultEntry(&default_buf)) |entry| if (eql(entry, model) and x + tui.textWidth(settings_mod.default_role) <= list.cols) {
                x += 1 + try list.text(x, row, settings_mod.default_role, .{ .fg = .magenta });
            };
            for (o.saved.roles.items) |role| {
                var buf: [320]u8 = undefined;
                if (role.auto() or !eql(o.roleModel(&buf, role), model)) continue;
                if (x + tui.textWidth(role.name) > list.cols) break;
                x += 1 + try list.text(x, row, role.name, .{ .fg = .magenta });
            }
        }
        return cursor;
    }

    fn drawRoles(o: *Overlay, body: tui.View, panel_x: usize, body_y: usize) !tui.Position {
        const roles = o.saved.roles.items;
        const total = roles.len + 2;
        const first = firstRow(o.role_index, total, body.rows);
        var cursor: tui.Position = .{ .row = 1 + body_y, .col = panel_x + 3 };
        for (first..@min(total, first + body.rows), 0..) |i, row| {
            const selected = i == o.role_index;
            const style: tui.Style = if (selected) accent else .{};
            if (selected) {
                _ = try body.text(0, row, "›", accent);
                cursor = .{ .row = 1 + body_y + row, .col = panel_x + 3 };
            }
            if (i == roles.len + 1) {
                _ = try body.text(2, row, "+ Add a role", if (selected) accent else dim);
                break;
            }
            const role = if (i == 0) o.defaultRole() else roles[i - 1];
            if (body.cols <= 24) {
                _ = try tui.drawPreview(body.sub(2, row, body.cols -| 2, 1), role.name, style);
                continue;
            }
            _ = try tui.drawPreview(body.sub(2, row, 14, 1), role.name, style);
            var buf: [320]u8 = undefined;
            const wide = body.cols > 60;
            _ = try tui.drawPreview(body.sub(18, row, if (wide) 27 else body.cols - 18, 1), o.roleModel(&buf, role), .{});
            if (wide) _ = try tui.drawPreview(body.sub(47, row, body.cols - 47, 1), role.description orelse role.prompt orelse "", dim);
        }
        return cursor;
    }

    fn drawRole(o: *Overlay, body: tui.View, panel_x: usize, body_y: usize) !tui.Position {
        var cursor: tui.Position = .{ .row = 1 + body_y, .col = panel_x + 3 };
        const rows = o.roleRows();
        const step: usize = if (body.rows >= rows.len * 2 - 1) 2 else 1;
        const first = firstRow(o.role_row, rows.len, body.rows);
        for (first..@min(rows.len, first + body.rows)) |i| {
            const row = (i - first) * step;
            const selected = i == o.role_row;
            if (selected) {
                _ = try body.text(0, row, "›", accent);
                cursor = .{ .row = 1 + body_y + row, .col = panel_x + 3 };
            }
            _ = try body.text(2, row, rows[i], if (selected) accent else .{});
            if (body.cols <= 18) continue;
            var buf: [320]u8 = undefined;
            const value: ?[]const u8 = if (o.onDefault()) switch (i) {
                0 => o.roleModel(&buf, o.draft),
                else => @tagName(o.draft.mode orelse .none),
            } else switch (i) {
                0 => o.roleModel(&buf, o.draft),
                1 => o.draft.description,
                2 => o.draft.prompt,
                3 => @tagName(o.draft.mode orelse .none),
                else => "",
            };
            _ = try tui.drawPreview(body.sub(18, row, body.cols - 18, 1), value orelse "None", if (value == null) dim else .{});
        }
        return cursor;
    }

    fn drawField(o: *Overlay, body: tui.View, panel_x: usize, body_y: usize) !tui.Position {
        const used = try tui.drawText(body, switch (o.field) {
            .name => "A short name, such as review or task.",
            .description => "What is it for? The model reads this to decide which work goes to the role, and auto picks a model from it.",
            .prompt => "Instructions added to the system prompt of every subagent in this role.",
            .decider => "auto uses a local laya-serve when it's up. Or name one: laya, typesafe, openrouter/MODEL, or a System One URL with an optional #MODEL. off turns it off.",
        }, .{ .style = dim });
        const top = @min(body.rows -| 1, used + 1);
        const area = body.sub(2, top, body.cols -| 2, body.rows - top);
        _ = try body.text(0, top, "›", accent);
        const at = try flow(null, area.cols, o.input.items, o.field_at, 0);
        const skip = (at.row + 1) -| area.rows;
        _ = try flow(area, area.cols, o.input.items, o.field_at, skip);
        return .{ .row = 1 + body_y + top + at.row - skip, .col = panel_x + 5 + @min(at.col, area.cols -| 1) };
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

/// Zero is the terminal's own colours; the schemes follow it.
fn themeAt(index: usize) ?*const theme.Theme {
    return if (index == 0) null else &theme.themes[index - 1];
}

fn themeIndex(id: ?[]const u8) usize {
    const saved = id orelse return 0;
    for (theme.themes, 1..) |t, i| if (eql(t.id, saved)) return i;
    return 0;
}

/// A miniature transcript in the scheme under the cursor, painted on
/// that scheme's own background. The candidate is already in force, so
/// these are the ordinary styles the transcript draws with rather than
/// a likeness of them; only the page behind them is borrowed, since a
/// light scheme previewed on a dark terminal would otherwise be judged
/// on a background it never asked for.
fn drawThemePreview(view: tui.View, candidate: ?*const theme.Theme) !void {
    if (view.cols < 20 or view.rows == 0) return;
    const frame: tui.Style = .{ .fg = .{ .indexed = 141 } };
    const line = struct {
        fn draw(v: tui.View, row: usize, spans: []const tui.Span) !void {
            _ = try tui.drawSpans(v.sub(0, row, v.cols, 1), spans, .{ .wrap = .none });
        }
    }.draw;
    try line(view, 0, &.{.{ .text = " ◆ mcode", .style = .{ .fg = .{ .indexed = 212 }, .bold = true } }});
    try line(view, 1, &.{ .{ .text = " › ", .style = .{ .fg = .green, .bold = true } }, .{ .text = "fix the failing test" } });
    try line(view, 3, &.{ .{ .text = " ● ", .style = .{ .fg = .{ .indexed = 141 }, .bold = true } }, .{ .text = "Found it: the cache kept a stale entry." } });
    try line(view, 4, &.{
        .{ .text = "     " },
        .{ .text = "const", .style = .{ .fg = .magenta } },
        .{ .text = " ttl = " },
        .{ .text = "\"60s\"", .style = .{ .fg = .yellow } },
        .{ .text = "; " },
        .{ .text = "// fresh", .style = dim },
    });
    try line(view, 5, &.{ .{ .text = " ✓ ", .style = good }, .{ .text = "execute  ", .style = dim }, .{ .text = "zig build test" } });
    try line(view, 6, &.{
        .{ .text = "   ● ", .style = good },
        .{ .text = "Edit ", .style = .{ .bold = true } },
        .{ .text = "src/cache.zig", .style = .{ .fg = .{ .indexed = 75 } } },
        .{ .text = "  " },
        .{ .text = "+1", .style = good },
        .{ .text = " " },
        .{ .text = "-1", .style = bad },
    });
    try line(view, 7, &.{ .{ .text = " ✗ ", .style = bad }, .{ .text = "execute  ", .style = dim }, .{ .text = "zig build docs" } });
    if (view.rows > 8) {
        // The composer frame is the colour somebody will look at most.
        for ([_]struct { usize, []const u8, []const u8 }{ .{ 8, "╭", "╮" }, .{ 10, "╰", "╯" } }) |edge| {
            if (edge[0] >= view.rows) continue;
            _ = try view.text(1, edge[0], edge[1], frame);
            for (2..view.cols -| 1) |x| _ = try view.text(x, edge[0], "─", frame);
            _ = try view.text(view.cols - 1, edge[0], edge[2], frame);
        }
        try line(view, 9, &.{
            .{ .text = " │", .style = frame },
            .{ .text = " › ", .style = .{ .fg = .green, .bold = true } },
            .{ .text = "Ask mcode…", .style = .{ .italic = true } },
        });
        if (view.rows > 9) _ = try view.text(view.cols - 1, 9, "│", frame);
    }
    if (theme.shade(.user)) |s| view.sub(0, 1, view.cols, 1).tint(s);
    if (theme.shade(.ok)) |s| view.sub(0, 5, view.cols, 2).tint(s);
    if (theme.shade(.failed)) |s| view.sub(0, 7, view.cols, 1).tint(s);
    // Last, so it only fills the cells no block claimed.
    if (theme.page(candidate)) |s| view.tint(s);
}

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

/// The provider in a `provider/model` list entry; no provider id has a slash.
fn providerOf(entry: []const u8) []const u8 {
    return entry[0 .. std.mem.findScalar(u8, entry, '/') orelse entry.len];
}

/// Lays text out in `cols`, breaking anywhere so the cursor's cell is easy
/// to find. Draws from row `skip` when given a view.
fn flow(view: ?tui.View, cols: usize, text: []const u8, cursor: usize, skip: usize) !tui.Position {
    var at: tui.Position = .{ .row = 0, .col = 0 };
    var row: usize = 0;
    var col: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const len = @min(std.unicode.utf8ByteSequenceLength(text[i]) catch 1, text.len - i);
        const part = text[i..][0..len];
        const newline = part[0] == '\n';
        const width = if (newline) 0 else tui.textWidth(part);
        if (!newline and col + width > cols) {
            row += 1;
            col = 0;
        }
        if (i == cursor) at = .{ .row = row, .col = col };
        if (newline) {
            row += 1;
            col = 0;
        } else {
            if (view) |v| if (row >= skip) {
                _ = try v.text(col, row - skip, part, .{});
            };
            col += width;
        }
        i += len;
    }
    if (cursor >= text.len) at = .{ .row = row, .col = col };
    return at;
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

test "Roles are added, given a model from any provider, edited and removed" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var env = std.process.Environ.Map.init(alloc);
    try env.put("MCODE_CONFIG_DIR", try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}/config", .{tmp.sub_path}));
    var saved = try Settings.init(alloc, testing.io, &env);
    var o: Overlay = .{ .gpa = testing.allocator, .saved = &saved };
    defer o.deinit();
    var canvas = tui.Canvas.init(testing.allocator);
    defer canvas.deinit();
    const Do = struct {
        fn press(over: *Overlay, code: tui.Code) !void {
            try over.handle(.{ .key = .{ .code = code } });
        }
        fn shows(over: *Overlay, c: *tui.Canvas, a: Allocator, wanted: []const u8) !void {
            for ([_]tui.Size{ .{ .cols = 14, .rows = 5 }, .{ .cols = 34, .rows = 9 }, .{ .cols = 90, .rows = 24 } }) |size|
                _ = try over.draw(c, size);
            var out: std.Io.Writer.Allocating = .init(a);
            try c.write(&out.writer);
            if (std.mem.find(u8, out.written(), wanted) == null) {
                std.debug.print("missing {s} in:\n{s}\n", .{ wanted, out.written() });
                return error.TestUnexpectedResult;
            }
        }
    };

    try o.openText("/settings roles");
    try testing.expect(o.mode == .roles);
    try Do.shows(&o, &canvas, alloc, "designer");
    const shipped = saved.roles.items.len;
    try Do.press(&o, .end);
    try Do.shows(&o, &canvas, alloc, "+ Add a role");
    try Do.press(&o, .enter);
    try o.handle(.{ .paste = "bad name" });
    try Do.press(&o, .enter);
    try testing.expect(o.status_bad and o.field == .name);
    try o.handle(.{ .key = .{ .code = .character, .char = 'u', .ctrl = true } });
    try o.handle(.{ .paste = "audit" });
    try Do.press(&o, .enter);
    try Do.press(&o, .enter);
    try testing.expect(o.status_bad and saved.roles.items.len == shipped);
    try o.handle(.{ .paste = "finds bug" });
    try Do.press(&o, .home);
    try o.handle(.{ .paste = "really " });
    try Do.shows(&o, &canvas, alloc, "really");
    try Do.press(&o, .enter);
    try testing.expect(o.mode == .role and o.roles_changed);
    try testing.expect(saved.roles.items[0].auto());
    try testing.expectEqualStrings("really finds bug", saved.roles.items[0].description.?);

    // The list spans providers; tabs and words narrow it.
    o.mode = .models;
    o.models_return = .role;
    o.picking_role = true;
    o.wanted_model = "auto";
    try o.installModels("claude/opus-5\nclaude/haiku-5\nnvidia/z-ai/glm-5\n");
    try testing.expectEqual(4, o.filtered.items.len);
    try Do.shows(&o, &canvas, alloc, "nvidia");
    try Do.press(&o, .right);
    try testing.expectEqual(3, o.filtered.items.len);
    try Do.press(&o, .enter);
    try testing.expect(saved.roles.items[0].auto());
    try testing.expectEqualStrings("claude", saved.roles.items[0].provider.?);
    o.mode = .models;
    try o.installModels("claude/opus-5\nclaude/haiku-5\nnvidia/z-ai/glm-5\n");
    try o.handle(.{ .paste = "glm nvidia" });
    try testing.expectEqual(1, o.filtered.items.len);
    try Do.press(&o, .enter);
    try testing.expectEqualStrings("z-ai/glm-5", saved.roles.items[0].model);
    try testing.expectEqualStrings("nvidia", saved.roles.items[0].provider.?);
    try testing.expectEqualStrings("really finds bug", saved.roles.items[0].description.?);

    // Instructions keep their lines; removing takes a second Enter.
    try Do.press(&o, .down);
    try Do.press(&o, .down);
    try Do.press(&o, .enter);
    try o.handle(.{ .paste = "one\ntwo" });
    try Do.shows(&o, &canvas, alloc, "two");
    try Do.press(&o, .enter);
    try testing.expectEqualStrings("one\ntwo", saved.roles.items[0].prompt.?);
    try Do.press(&o, .end);
    try Do.press(&o, .enter);
    try testing.expectEqual(shipped + 1, saved.roles.items.len);
    try Do.press(&o, .enter);
    try testing.expect(o.mode == .roles and saved.roles.items.len == shipped);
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
    // Default's mode steps through what this endpoint accepts.
    try overlay.handle(key(.down));
    try overlay.handle(key(.down));
    try overlay.handle(key(.enter));
    try overlay.handle(key(.enter));
    try overlay.handle(key(.down));
    try overlay.handle(key(.enter));
    try std.testing.expectEqual(modes.Mode.standard, saved.mode.?);
    for (0..3) |_| try overlay.handle(key(.enter));
    try std.testing.expectEqual(modes.Mode.none, saved.mode.?);
    try overlay.handle(key(.escape));
    try overlay.handle(key(.escape));
    try overlay.handle(key(.up));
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

test "Default is the first model role, and its picker spans providers without auto" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var env = std.process.Environ.Map.init(alloc);
    try env.put("MCODE_CONFIG_DIR", try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}/config", .{tmp.sub_path}));
    var saved = try Settings.init(alloc, testing.io, &env);
    _ = try saved.setText(.base_url, "https://example.com/v1");
    _ = try saved.setText(.model, "mock-1");
    _ = try saved.setText(.protocol, "anthropic");
    _ = try saved.setText(.trace, "off");
    try saved.setRole(.{ .name = "task", .model = "g-2", .provider = "groq" });
    var o: Overlay = .{ .gpa = testing.allocator, .saved = &saved };
    defer o.deinit();
    var canvas = tui.Canvas.init(testing.allocator);
    defer canvas.deinit();
    const Do = struct {
        fn press(over: *Overlay, code: tui.Code) !void {
            try over.handle(.{ .key = .{ .code = code } });
        }
        fn shown(over: *Overlay, c: *tui.Canvas, a: Allocator) ![]const u8 {
            for ([_]tui.Size{ .{ .cols = 14, .rows = 5 }, .{ .cols = 34, .rows = 9 }, .{ .cols = 90, .rows = 24 } }) |size|
                _ = try over.draw(c, size);
            var out: std.Io.Writer.Allocating = .init(a);
            try c.write(&out.writer);
            return out.written();
        }
        fn shows(over: *Overlay, c: *tui.Canvas, a: Allocator, wanted: []const u8) !void {
            const text = try shown(over, c, a);
            if (std.mem.find(u8, text, wanted) == null) {
                std.debug.print("missing {s} in:\n{s}\n", .{ wanted, text });
                return error.TestUnexpectedResult;
            }
        }
    };

    // The main model has no row of its own, and neither does its mode.
    // Model roles still shows it, so removing the row hides nothing.
    try o.openText("/settings");
    try testing.expectEqual(5, browse_rows.len);
    for (browse_rows) |row| try testing.expect(!eql(row, "Model") and !eql(row, "Mode"));
    try Do.shows(&o, &canvas, alloc, "default · 5 roles");
    try Do.press(&o, .down);
    try Do.press(&o, .enter);
    try testing.expect(o.mode == .roles and o.role_index == 0);
    try Do.shows(&o, &canvas, alloc, "custom/mock-1");
    try Do.shows(&o, &canvas, alloc, "what mcode starts on");

    // Default edits only what belongs to it: the concrete model and its
    // inference mode. Delegation text and removal don't apply.
    try Do.press(&o, .enter);
    try testing.expectEqualStrings("default", o.draft.name);
    try Do.press(&o, .end);
    try testing.expectEqual(1, o.role_row);
    try Do.press(&o, .enter);
    try testing.expectEqual(modes.Mode.standard, saved.mode.?);
    try Do.press(&o, .home);

    // The same picker as the other roles, apart from auto. A model mcode
    // starts on has to be one model, and another role using a listed
    // model still shows beside it.
    o.mode = .models;
    o.models_return = .role;
    o.picking_role = true;
    o.target_base = saved.base_url;
    o.wanted_model = "custom/mock-1";
    const catalog = "groq/g-2\ncustom/mock-2\ncustom/mock-1\nnvidia/z-ai/glm-5\n";
    try o.installModels(catalog);
    try testing.expectEqual(4, o.filtered.items.len);
    try testing.expectEqual(4, o.tabs.items.len);
    try testing.expectEqual(2, o.model_index);
    try Do.shows(&o, &canvas, alloc, "task");
    try o.handle(.{ .paste = "custom mock-2" });
    try testing.expectEqual(1, o.filtered.items.len);
    try Do.press(&o, .enter);
    try testing.expect(o.mode == .role and o.changed);
    try testing.expectEqualStrings("mock-2", saved.model.?);
    try testing.expect(saved.base_url != null and saved.protocol == .anthropic and saved.trace == false);
    try testing.expectEqual(modes.Mode.standard, saved.mode.?);

    // Choosing across providers moves the whole saved selection, exactly
    // as signing in does, rather than sending a new provider the old
    // endpoint or a mode chosen for another model.
    o.mode = .models;
    o.wanted_model = "custom/mock-2";
    try o.installModels(catalog);
    try o.handle(.{ .paste = "groq g-2" });
    try Do.press(&o, .enter);
    try testing.expectEqualStrings("groq", saved.provider.?);
    try testing.expectEqualStrings("g-2", saved.model.?);
    try testing.expect(saved.base_url == null and saved.protocol == null and saved.mode == null and saved.trace == false);
    try testing.expectEqualStrings("g-2", o.draft.model);
    try testing.expectEqualStrings("groq", o.draft.provider.?);

    // Another role's picker keeps auto and names default beside the model
    // it uses. The name can't be added a second time.
    try Do.press(&o, .escape);
    try Do.press(&o, .down);
    try Do.press(&o, .enter);
    try testing.expectEqualStrings("task", o.draft.name);
    o.mode = .models;
    o.models_return = .role;
    o.picking_role = true;
    o.wanted_model = "groq/g-2";
    try o.installModels(catalog);
    try testing.expectEqual(5, o.filtered.items.len);
    try Do.shows(&o, &canvas, alloc, "default");
    try Do.press(&o, .escape);
    try Do.press(&o, .escape);
    try Do.press(&o, .end);
    try Do.press(&o, .enter);
    try o.handle(.{ .paste = "default" });
    try Do.press(&o, .enter);
    try testing.expect(o.status_bad and o.field == .name);
}

test "Themes preview for real, Esc puts the saved one back, and Enter keeps one" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var env = std.process.Environ.Map.init(alloc);
    try env.put("MCODE_CONFIG_DIR", try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}/config", .{tmp.sub_path}));
    var saved = try Settings.init(alloc, testing.io, &env);
    var o: Overlay = .{ .gpa = testing.allocator, .saved = &saved };
    defer o.deinit();
    var canvas = tui.Canvas.init(testing.allocator);
    defer canvas.deinit();
    // The palette is process-wide, so no test after this one inherits it.
    defer theme.use(null);
    defer theme.setShading(.indexed);
    theme.setShading(.rgb);
    const Do = struct {
        fn press(over: *Overlay, code: tui.Code) !void {
            try over.handle(.{ .key = .{ .code = code } });
        }
        fn shown(over: *Overlay, c: *tui.Canvas, a: Allocator, size: tui.Size) ![]const u8 {
            _ = try over.draw(c, size);
            var out: std.Io.Writer.Allocating = .init(a);
            try c.write(&out.writer);
            return out.written();
        }
    };

    try o.openText("/settings");
    const browse = try Do.shown(&o, &canvas, alloc, .{ .cols = 90, .rows = 24 });
    try testing.expect(std.mem.find(u8, browse, "Theme") != null);
    try testing.expect(std.mem.find(u8, browse, "Terminal") != null);

    // Moving puts the scheme in force, preview and panel included,
    // without saving anything yet.
    try o.openText("/settings theme");
    try testing.expect(o.mode == .themes and theme.current() == null);
    try Do.press(&o, .down);
    try testing.expectEqualStrings("catppuccin-mocha", theme.current().?.id);
    try testing.expect(saved.theme == null);
    const preview = try Do.shown(&o, &canvas, alloc, .{ .cols = 90, .rows = 24 });
    for ([_][]const u8{ "Catppuccin Mocha", "Terminal", "Solarized Light", "fix the failing test", "zig build test", "38;2;137;220;235", "48;2;30;30;46" }) |wanted|
        try testing.expect(std.mem.find(u8, preview, wanted) != null);
    // Esc is a real way out, not a save with extra steps.
    try Do.press(&o, .escape);
    try testing.expect(o.mode == .browse and theme.current() == null and saved.theme == null);
    // Rows that landed during the preview still owe a repaint.
    try testing.expect(o.theme_changed);
    o.theme_changed = false;

    // Enter keeps one, and the session hears it owes a repaint.
    try o.openText("/settings themes");
    try Do.press(&o, .end);
    try Do.press(&o, .enter);
    try testing.expect(o.mode == .browse and o.theme_changed);
    try testing.expectEqualStrings("solarized-light", saved.theme.?);
    try testing.expectEqualStrings("solarized-light", theme.current().?.id);
    try saved.load();
    try testing.expectEqualStrings("solarized-light", saved.theme.?);

    // The picker reopens on what's saved. Keeping it again earns no
    // repaint, and previewing the terminal then escaping restores it.
    o.theme_changed = false;
    try o.openText("/settings theme");
    try testing.expectEqual(theme.themes.len, o.theme_index);
    try Do.press(&o, .enter);
    try testing.expect(!o.theme_changed);
    try o.openText("/settings theme");
    try Do.press(&o, .home);
    try testing.expect(theme.current() == null);
    try o.handle(.{ .key = .{ .code = .character, .char = 'j' } });
    try testing.expectEqualStrings("catppuccin-mocha", theme.current().?.id);
    try Do.press(&o, .escape);
    try testing.expectEqualStrings("solarized-light", theme.current().?.id);

    // Every size draws, including ones with no room for the preview.
    try o.openText("/settings theme");
    for ([_]tui.Size{ .{ .cols = 14, .rows = 5 }, .{ .cols = 34, .rows = 9 }, .{ .cols = 44, .rows = 24 }, .{ .cols = 90, .rows = 24 } }) |size|
        _ = try Do.shown(&o, &canvas, alloc, size);
    const narrow = try Do.shown(&o, &canvas, alloc, .{ .cols = 44, .rows = 24 });
    try testing.expect(std.mem.find(u8, narrow, "Solarized Light") != null);
    try testing.expect(std.mem.find(u8, narrow, "●") != null);
}
