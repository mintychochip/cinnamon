//! `/settings` and `/model` as one panel over the live composer, with
//! two homes. `/model` opens straight on the picker for `default`, the
//! saved selection cinnamon starts on, listing every signed-in provider
//! together, and Tab reaches the roles behind it. `/settings` is the
//! shorter list — logins, the decision model, themes, isolation, compaction, token
//! stats, notifications and Christmas mode —
//! and typing there searches those settings rather than models, which
//! is the whole reason the two split. `/login` opens the same panel at
//! the sign-in step.
//! Login and catalog requests run as child commands, so a
//! browser callback or slow endpoint never blocks the agent behind it.
//! Custom endpoints, protocols and tracing stay in `cmn settings`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const tui = @import("tui");
const auth = @import("../provider/auth.zig");
const browser = @import("../browser/browser.zig");
const modes = @import("../provider/modes.zig");
const thinking = @import("../provider/thinking.zig");
const config_file = @import("../config/config.zig");
const login_mod = @import("login.zig");
const logos = @import("logos.zig");
const radar = @import("model_radar.zig");
const theme = @import("theme.zig");
const settings_mod = @import("../config/settings.zig");
const Settings = settings_mod.Settings;
const Job = @import("../config/settings_job.zig").Job;

const accent: tui.Style = .{ .fg = .cyan, .bold = true };
// The composer's frame colour, so a panel over it doesn't introduce a
// second glowing rectangle; cyan stays for what's chosen inside.
const border: tui.Style = .{ .fg = tui.colors.accent };
const dim: tui.Style = .{ .dim = true };
const bad: tui.Style = .{ .fg = .red };
const good: tui.Style = .{ .fg = .green };

const Mode = enum { browse, providers, key, login, models, roles, role, field, themes, isolation, compaction, stats, christmas, skills, approval };
const christmas_choices = std.enums.values(settings_mod.Christmas);
const compaction_modes = std.enums.values(settings_mod.Compaction);
const isolation_modes = std.enums.values(settings_mod.Isolation);
const skills_choices = std.enums.values(settings_mod.Skills);
const approvals = std.enums.values(@import("../provider/antigravity.zig").Approval);
const stats_rows = [_]struct { key: settings_mod.Key, label: []const u8 }{
    .{ .key = .stats, .label = "Token stats" },
    .{ .key = .stats_input, .label = "Input tokens" },
    .{ .key = .stats_output, .label = "Output tokens" },
    .{ .key = .stats_rate, .label = "Token rate" },
    .{ .key = .stats_headers, .label = "File headers" },
    .{ .key = .stats_footer, .label = "Composer total" },
    .{ .key = .stats_context, .label = "Context meter" },
};

/// Narrower panels keep their columns for text instead of a logo.
const logo_min_cols = 50;
/// Model IDs run longer than provider names, so their list asks for more.
const model_logo_min_cols = 60;
/// The provider column, its divider and a space either side.
const sidebar_cols = logos.cols + 3;
const tab_selected: tui.Style = .{ .fg = .cyan, .bold = true, .reverse = true };

/// A settings row and the words that should find it. The row's own
/// values join them when a query runs, so a theme's name finds Theme
/// and a provider's name finds its login. Models and roles aren't
/// here at all: `/model` is their home.
const BrowseRow = struct { name: []const u8, search: []const u8 };
const browse_rows = [_]BrowseRow{
    .{ .name = "Provider login", .search = "provider login sign in account credential api key endpoint custom" },
    .{ .name = "Decision model", .search = "decision decider m.decide quick yes/no sorting judge auto laya opencode jev" },
    .{ .name = "Theme", .search = "theme colours colors appearance chat dark light" },
    .{ .name = "Isolation", .search = "subagent workspace m.agent git auto worktree vfs overlay snapshot shared" },
    .{ .name = "Token stats", .search = "token stats usage in out tok/s rate footer" },
    .{ .name = "Notifications", .search = "notifications notify desktop alert bell away unfocused done" },
    .{ .name = "Christmas mode", .search = "christmas snow snowball festive seasonal december" },
    .{ .name = "Compaction", .search = "context cleanup auto shake compact handoff off summary" },
    .{ .name = "Skills", .search = "agent skill.md project personal all off" },
    .{ .name = "Hide secrets", .search = "secret keys password redact mask lock paste composer" },
    .{ .name = "Sandbox", .search = "sandbox safety protect commands write bwrap bubblewrap" },
    .{ .name = "Sandbox network", .search = "sandbox network web access commands" },
    .{ .name = "Antigravity", .search = "agy approval approve permission ask auto full" },
    .{ .name = "Tool classifier", .search = "tool classifier classify execute label outcome summary headless" },
};
const role_rows = [_][]const u8{ "Model", "Used for", "Instructions", "Thinking", "Mode", "Remove" };
/// Default isn't delegated work, so it has no description or instructions
/// to edit, and cinnamon always starts on something.
const default_role_rows = [_][]const u8{ "Model", "Thinking", "Mode" };

const model_height = 30; // Tall, narrow panes can stack the chart below the list.

/// Only the last frame owns mouse targets. Store cell coordinates, not
/// the temporary canvas, and leave non-selectable model headings empty.
const MouseList = struct {
    mode: Mode,
    x: usize,
    y: usize,
    cols: usize,
    count: usize,
    indices: [model_height]?usize = @splat(null),
};

pub const Overlay = struct {
    placement: tui.Modal.Placement = .top,
    gpa: Allocator,
    saved: *Settings,
    open: bool = false,
    /// The session opened without a provider and hasn't sent a prompt, so
    /// a sign-in or model chosen here applies to it right away.
    signed_out: bool = false,
    /// A sign-in or model was saved; the session clears this once it has
    /// looked at the change.
    changed: bool = false,
    /// A default model was chosen, which the session should move to.
    picked: bool = false,
    /// How much of a catalog still loading is on screen, and whether the
    /// user has moved in it.
    merged: usize = 0,
    touched: bool = false,
    /// Opened by /login: Enter signs in even where a credential is saved,
    /// since that credential may be the one that stopped working.
    signing_in: bool = false,
    broken: bool = false,
    /// Which command opened the panel. It names the panel and decides
    /// where a finished login lands, so the two homes don't leak into
    /// each other.
    home: enum { settings, model } = .settings,
    /// The exact `provider/model` this session is running, borrowed
    /// from the connection. A flag or an env var can put it somewhere
    /// other than the saved default, and `/model` has always said so.
    active_label: []const u8 = "",
    mode: Mode = .browse,
    mouse_list: ?MouseList = null,
    /// The chosen row among the settings the query matches, not among
    /// all of them.
    selected: usize = 0,
    browse_filter: std.ArrayList(u8) = .empty,
    provider: usize = 0,
    provider_filter: std.ArrayList(u8) = .empty,
    model_index: usize = 0,
    store: ?auth.Store = null,
    logo: ?logos.Logo = null,
    /// Whether the terminal takes real pixels for the model radar.
    graphics: bool = false,
    chart: ?radar.Chart = null,
    target_provider: ?*const auth.Definition = null,
    target_base: ?[]const u8 = null,
    wanted_model: ?[]const u8 = null,
    login_provider: ?*const auth.Definition = null,
    /// Where Esc goes from the picker. Null when the picker is the
    /// panel's first page, so Esc simply closes it.
    models_return: ?Mode = .browse,
    /// Where Esc or Tab goes from the roles list: back to the picker
    /// Tab came from, or nowhere when the list was opened directly.
    roles_return: ?Mode = null,
    model_text: std.ArrayList(u8) = .empty,
    models: std.ArrayList([]const u8) = .empty,
    /// The levels each catalog published, beside its model; empty where
    /// the provider published none and the table decides.
    model_levels: std.ArrayList([]const u8) = .empty,
    /// A level chosen for the highlighted model, saved with it on Enter.
    /// Moving to another model lets go of it.
    picked_thinking: ?thinking.Level = null,
    picked_for: []const u8 = "",
    filtered: std.ArrayList(usize) = .empty,
    filter: std.ArrayList(u8) = .empty,
    input: std.ArrayList(u8) = .empty,
    awaiting_code: bool = false,
    browser_ok: bool = false,
    no_open: bool = false,
    pending_prompt: ?[]u8 = null,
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
    /// Whether the last frame stacked the providers beside the models,
    /// and whether ↑↓ currently move through them.
    sidebar: bool = false,
    in_sidebar: bool = false,
    /// The theme under the cursor, where zero is the terminal's own
    /// colours, and the one saved when the picker opened. Moving
    /// previews for real, so Esc has to know where to go back to.
    theme_index: usize = 0,
    theme_home: usize = 0,
    compaction_index: usize = 0,
    isolation_index: usize = 0,
    skills_index: usize = 0,
    approval_index: usize = 0,
    christmas_index: usize = 0,
    christmas_changed: bool = false,
    stats_index: usize = 0,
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
                .name => settings_mod.max_role_name,
                .description => settings_mod.max_role_description,
                .prompt => settings_mod.max_role_prompt,
                .decider => 256,
            };
        }
    };

    pub fn deinit(o: *Overlay) void {
        o.cancelJob();
        o.model_text.deinit(o.gpa);
        o.models.deinit(o.gpa);
        o.model_levels.deinit(o.gpa);
        o.filtered.deinit(o.gpa);
        o.filter.deinit(o.gpa);
        o.browse_filter.deinit(o.gpa);
        o.provider_filter.deinit(o.gpa);
        o.tabs.deinit(o.gpa);
        o.clearInput();
        o.input.deinit(o.gpa);
        if (o.pending_prompt) |p| o.gpa.free(p);
        o.status.deinit(o.gpa);
        if (o.logo) |*logo| logo.image.deinit();
        if (o.chart) |*chart| chart.deinit();
    }

    pub fn modal(o: *Overlay) tui.Modal {
        return .{ .ctx = o, .submit = submit, .active = active, .placement = modalPlacement, .polling = polling, .event = event, .render = render };
    }

    fn modalPlacement(ctx: *anyopaque) tui.Modal.Placement {
        return cast(ctx).placement;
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
        o.mouse_list = null;
        o.cancelJob();
        o.open = true;
        o.signing_in = false;
        o.home = if (panelCommand(text) == .model) .model else .settings;
        o.mode = .browse;
        o.selected = 0;
        o.browse_filter.clearRetainingCapacity();
        o.roles_return = null;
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
        if (o.home == .model) return o.openModel(arg, extra);
        if (arg) |word| {
            // The old address still works; it just opens the other home.
            if (eql(word, "roles") and !extra) {
                o.home = .model;
                return o.beginRoles();
            }
            if ((eql(word, "theme") or eql(word, "themes")) and !extra) return o.beginThemes();
            if (eql(word, "compaction") and !extra) return o.beginCompaction();
            if (eql(word, "isolation") and !extra) return o.beginIsolation();
            if (eql(word, "skills") and !extra) return o.beginSkills();
            if ((eql(word, "agy") or eql(word, "antigravity")) and !extra) return o.beginApproval();
            if (eql(word, "christmas") and !extra) return o.beginChristmas();
            const bare = (eql(word, "list") or eql(word, "help") or eql(word, "--help")) and !extra;
            if (!bare) try o.setStatus(true, "Type to search settings here · /model picks models and roles");
        }
    }

    /// `/model` starts at the picker itself, for the model cinnamon starts
    /// on. Naming `roles` starts at the list instead, and naming a role
    /// starts at that role's picker, since somebody who knows the name
    /// shouldn't have to walk the list to change one model.
    fn openModel(o: *Overlay, arg: ?[]const u8, extra: bool) !void {
        if (extra) {
            o.beginRoles();
            return o.setStatus(true, "Usage: /model [roles|role]");
        }
        if (arg) |word| {
            if (eql(word, "roles")) return o.beginRoles();
            if (!eql(word, settings_mod.default_role)) {
                for (o.saved.roles.items, 0..) |role, i| if (eql(role.name, word)) {
                    o.role_index = i + 1;
                    o.role_row = 0;
                    o.adding = false;
                    o.draft = role;
                    return o.beginRoleModels();
                };
                o.beginRoles();
                return o.setStatus(true, "No role by that name · choose one here");
            }
        }
        o.role_index = 0;
        o.role_row = 0;
        o.adding = false;
        o.draft = o.defaultRole();
        // An empty catalog would only say this less usefully. Signing
        // in here goes straight on to that provider's models, and a
        // session that hasn't sent a prompt moves to the choice.
        if (o.currentProvider() == null and o.saved.base_url == null) {
            o.beginProviders();
            o.signing_in = true;
            return o.setStatus(true, "Sign in to a provider first");
        }
        try o.beginRoleModelsFrom(null);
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

    /// Adds what the session did with a pick to the line that reports it.
    pub fn note(o: *Overlay, text: []const u8) !void {
        try o.status.appendSlice(o.gpa, text);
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
        o.provider_filter.clearRetainingCapacity();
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

    fn fetchModels(o: *Overlay, return_mode: ?Mode) !void {
        o.picking_role = false;
        var args: [3][]const u8 = .{ "models", "--cinnamon-levels", undefined };
        var count: usize = 2;
        if (o.target_provider) |def| {
            args[2] = def.id;
            count = 3;
        }
        try o.fetch(return_mode, args[0..count]);
    }

    fn fetch(o: *Overlay, return_mode: ?Mode, args: []const []const u8) !void {
        o.cancelJob();
        o.mode = .models;
        o.models_return = return_mode;
        o.job_kind = .models;
        o.tabs.clearRetainingCapacity();
        o.tab = 0;
        o.in_sidebar = false;
        o.models.clearRetainingCapacity();
        o.filtered.clearRetainingCapacity();
        o.filter.clearRetainingCapacity();
        o.model_index = 0;
        o.merged = 0;
        o.touched = false;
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
            var arena_state: std.heap.ArenaAllocator = .init(o.gpa);
            defer arena_state.deinit();
            o.browser_ok = !o.no_open and browser.connected(arena_state.allocator(), o.saved.io, o.saved.env);
            if (!o.no_open) if (def.setup_url) |url| auth.openUrl(o.saved.io, url);
            return;
        }
        if (try o.startLogin(&.{ "login", def.id }) and def.kind == .local)
            o.job.?.closeInput(o.saved.io);
    }

    pub fn takePendingPrompt(o: *Overlay) ?[]u8 {
        const prompt = o.pending_prompt;
        o.pending_prompt = null;
        return prompt;
    }

    fn buildSetupPrompt(gpa: Allocator, def: *const auth.Definition) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        try out.print(gpa, "Set up the {s} provider (id: {s}).", .{ def.name, def.id });
        if (def.setup_url) |url| try out.print(gpa, "\nSetup page: {s}", .{url});
        if (def.env_key) |name| try out.print(gpa, "\nEnv key name: {s} (check presence only with `[ -n \"${{{s}:-}}\" ]`, never print its value).", .{ name, name });
        if (def.setup_note) |setup_note| try out.print(gpa, "\nNote: {s}", .{setup_note});
        try out.appendSlice(gpa,
            \\
            \\1. If the env key is already set, say so and stop.
            \\2. Otherwise open the setup page with `m.browser open <url>` (ignore any tab the user may have opened earlier).
            \\3. Stop and ask the user for any login/password, MFA, CAPTCHA, payment, subscription, plan change, terms acceptance, or ambiguous workspace/project/team choice.
            \\4. When signed in and the workspace is clear, create an API key named `cinnamon`.
            \\5. Capture the created key ONLY with `m.browser capture-key 
        );
        try out.appendSlice(gpa, def.id);
        try out.appendSlice(gpa,
            \\ ELEMENT [--in TEXT]` so it goes straight into cinnamon's credential store over the private socket. Never run `m.browser eval`, `m.browser shot`, clipboard tools, or print the key.
            \\6. If the page prevents sealed capture, ask the user to paste the key into `/login 
        );
        try out.appendSlice(gpa, def.id);
        try out.appendSlice(gpa,
            \\` instead. Do not spend money on a test inference request by default.
        );
        return out.toOwnedSlice(gpa);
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
        var buf: ProviderRows = undefined;
        if (o.providerMatches(&buf).len == 0) return;
        const def = &auth.catalog[o.provider];
        if (o.signing_in or eql(o.providerStatus(def), "-")) return o.beginLogin(def);
        o.setProviderTarget(def);
        try o.fetchModels(.providers);
    }

    /// Shows what the catalog has sent so far. The filter, the tab and a
    /// cursor the user moved stay put while later providers arrive.
    fn mergeModels(o: *Overlay, text: []const u8, done: bool) !void {
        const end = if (done) text.len else (std.mem.findScalarLast(u8, text, '\n') orelse return) + 1;
        if (!done and end == o.merged) return;
        o.merged = end;
        var arena_state: std.heap.ArenaAllocator = .init(o.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        // Providers answer in any order; the list keeps one.
        var lines: std.ArrayList([]const u8) = .empty;
        var each = std.mem.tokenizeScalar(u8, text[0..end], '\n');
        while (each.next()) |line| {
            const copy = try arena.dupe(u8, line);
            // Provider and model become one name; the levels stay apart.
            if (std.mem.findScalar(u8, copy, '\t')) |tab| copy[tab] = '/';
            try lines.append(arena, copy);
        }
        const Order = struct {
            fn place(home: []const u8, entry: []const u8) usize {
                const id = providerOf(entry);
                if (eql(id, home)) return 0;
                for (&auth.catalog, 1..) |def, i| if (eql(def.id, id)) return i;
                return auth.catalog.len + 1;
            }
            fn before(home: []const u8, a: []const u8, b: []const u8) bool {
                return place(home, a) < place(home, b);
            }
        };
        std.mem.sort([]const u8, lines.items, o.homeId(), Order.before);
        const filter = try arena.dupe(u8, o.filter.items);
        const tab = if (o.tab < o.tabs.items.len) try arena.dupe(u8, o.tabs.items[o.tab]) else "";
        const selected = if (o.touched and o.model_index < o.filtered.items.len) try arena.dupe(u8, o.models.items[o.filtered.items[o.model_index]]) else null;
        const status = try arena.dupe(u8, o.status.items);
        const status_bad = o.status_bad;
        try o.installModels(try std.mem.join(arena, "\n", lines.items));
        try o.filter.appendSlice(o.gpa, filter);
        for (o.tabs.items, 0..) |name, i| if (eql(name, tab)) {
            o.tab = i;
        };
        const wanted = o.model_index;
        try o.rebuildFilter();
        o.model_index = if (o.touched) 0 else @min(wanted, o.filtered.items.len -| 1);
        if (selected) |name| for (o.filtered.items, 0..) |at, i| if (eql(o.models.items[at], name)) {
            o.model_index = i;
        };
        // Not every provider has answered, so nothing is missing yet.
        if (!done) {
            o.status.clearRetainingCapacity();
            try o.status.appendSlice(o.gpa, status);
            o.status_bad = status_bad;
        }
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
            if (o.job_kind == .models and o.picking_role) try o.mergeModels(o.job.?.output.items, false);
            return;
        }
        var finished = o.job.?;
        o.job = null;
        defer finished.deinit(o.gpa, o.saved.io);
        if (o.job_kind == .models) {
            if (!done.?) return o.jobError(&finished);
            if (o.picking_role) try o.mergeModels(finished.output.items, true) else try o.installModels(finished.output.items);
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
        if (std.mem.startsWith(u8, text, "cinnamon: ")) text = text["cinnamon: ".len..];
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
        o.mouse_list = null;
        o.models.clearRetainingCapacity();
        o.model_levels.clearRetainingCapacity();
        o.picked_thinking = null;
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
            // makes no sense for the model cinnamon itself starts on.
            if (!o.onDefault()) {
                try o.models.append(o.gpa, "auto");
                try o.model_levels.append(o.gpa, "");
            }
            try o.tabs.append(o.gpa, "All");
        }
        var lines = std.mem.splitScalar(u8, o.model_text.items, '\n');
        while (lines.next()) |whole| {
            const tab = std.mem.findScalar(u8, whole, '\t') orelse whole.len;
            const line = whole[0..tab];
            const levels = if (tab < whole.len) std.mem.trim(u8, whole[tab + 1 ..], " \r") else "";
            const model = std.mem.trim(u8, line, " \t\r");
            if (model.len == 0 or !std.unicode.utf8ValidateSlice(model)) continue;
            var printable = true;
            for (model) |c| if (c < 0x20 or c == 0x7f) {
                printable = false;
            };
            if (!printable or seen.contains(model)) continue;
            try seen.put(model, {});
            try o.models.append(o.gpa, model);
            try o.model_levels.append(o.gpa, levels);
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
        o.mouse_list = null;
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

    fn trackList(o: *Overlay, view: tui.View, count: usize, first: ?usize) void {
        o.mouse_list = .{ .mode = o.mode, .x = view.x, .y = view.y, .cols = view.cols, .count = count };
        if (first) |start| {
            for (0..@min(view.rows, count -| start)) |row| o.mouse_list.?.indices[row] = start + row;
        }
    }

    fn mouse(o: *Overlay, m: tui.Mouse) void {
        if (!o.open or o.broken or m.action != .press) return;
        const list = &(o.mouse_list orelse return);
        if (list.mode != o.mode or m.col < list.x or m.col - list.x >= list.cols or m.row < list.y) return;
        const row = m.row - list.y;
        if (row >= list.indices.len) return;
        const hit = list.indices[row] orelse return;
        const index = switch (o.mode) {
            .browse => &o.selected,
            .providers => &o.provider,
            .models => &o.model_index,
            .stats => &o.stats_index,
            .compaction => &o.compaction_index,
            .isolation => &o.isolation_index,
            .skills => &o.skills_index,
            .approval => &o.approval_index,
            .christmas => &o.christmas_index,
            else => return,
        };
        switch (m.button) {
            .left => index.* = hit,
            // Its rows are catalog positions, which a search leaves gaps in.
            .wheel_up, .wheel_down => if (o.mode == .providers) {
                _ = o.moveProvider(.{ .code = if (m.button == .wheel_up) .up else .down });
            } else {
                _ = move(index, list.count, .{ .code = if (m.button == .wheel_up) .up else .down });
            },
            else => return,
        }
        if (o.mode == .models) {
            o.in_sidebar = false;
            o.touched = true;
        }
    }

    fn handle(o: *Overlay, ev: tui.Event) !void {
        switch (ev) {
            .mouse => |m| return o.mouse(m),
            .key, .paste, .resize => o.mouse_list = null,
            else => {},
        }
        switch (ev) {
            .timeout => try o.pollJob(),
            .paste => |text| switch (o.mode) {
                .browse => if (!o.broken) {
                    try o.appendQuery(&o.browse_filter, text);
                    o.selected = 0;
                },
                .key => try o.appendInput(text),
                .login => if (o.awaiting_code) try o.appendInput(text),
                .models => {
                    o.touched = true;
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
                    .compaction => try o.pickingCompaction(pressed),
                    .isolation => try o.pickingIsolation(pressed),
                    .skills => try o.pickingSkills(pressed),
                    .approval => try o.pickingApproval(pressed),
                    .stats => try o.pickingStats(pressed),
                    .christmas => try o.pickingChristmas(pressed),
                }
            },
            else => {},
        }
    }

    fn back(o: *Overlay) void {
        switch (o.mode) {
            // A query is the first thing Esc takes away; a second one
            // closes the panel, so clearing a search can't lose it.
            .browse => if (o.browse_filter.items.len > 0) {
                o.browse_filter.clearRetainingCapacity();
                o.selected = 0;
            } else {
                o.open = false;
            },
            .providers => if (o.provider_filter.items.len > 0) {
                o.provider_filter.clearRetainingCapacity();
            } else if (o.signing_in) {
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
                if (o.signing_in or o.models_return == null) o.open = false else o.mode = o.models_return.?;
            },
            .roles => if (o.roles_return) |return_mode| {
                o.mode = return_mode;
            } else {
                o.open = false;
            },
            .themes => {
                theme.use(themeAt(o.theme_home));
                o.mode = .browse;
            },
            .isolation, .compaction, .stats, .christmas, .skills, .approval => o.mode = .browse,
            .role => o.mode = .roles,
            .field => {
                o.clearInput();
                o.mode = if (o.field == .decider) .browse else if (o.adding) .roles else .role;
            },
        }
        o.status.clearRetainingCapacity();
    }

    /// The settings a query matches, as row numbers. Every word has to
    /// land somewhere in the row — its name, the words kept for it, or
    /// what it currently says — so `token`, `decider`, `provider` and
    /// a theme's own name all work, in any order.
    fn browseMatches(o: *Overlay, buf: *[browse_rows.len]usize) []usize {
        var count: usize = 0;
        for (browse_rows, 0..) |row, i| {
            var text_buf: [512]u8 = undefined;
            const value: []const u8 = switch (i) {
                0 => if (o.saved.base_url) |base| base else if (o.currentProvider()) |def| def.name else "not signed in",
                1 => o.saved.decider orelse "auto (OpenCode Go jev-1.16) quick yes/no and sorting",
                2 => theme.nameOf(o.saved.theme),
                3 => @tagName(o.saved.isolation orelse .auto),
                4 => if (o.saved.statsEnabled()) "on" else "off",
                5 => if (o.saved.notifyEnabled()) "on" else "off",
                6 => @tagName(o.saved.christmas),
                7 => @tagName(o.saved.compaction orelse .auto),
                8 => @tagName(o.saved.skillsChoice()),
                9 => if (o.saved.secretsHidden()) "on" else "off",
                10 => if (o.saved.sandbox orelse false) "on" else "off",
                11 => if (o.saved.sandbox_network orelse true) "on" else "off",
                12 => @tagName(o.saved.agy_approval orelse .full),
                13 => if (o.saved.classifyEnabled()) "on" else "off",
                else => unreachable,
            };
            const extra: []const u8 = switch (i) {
                0 => if (o.currentProvider()) |def| def.id else "custom endpoint",
                2 => o.saved.theme orelse "terminal",
                else => "",
            };
            const text = std.fmt.bufPrint(&text_buf, "{s} {s} {s} {s}", .{ row.name, row.search, value, extra }) catch row.name;
            var words = std.mem.tokenizeScalar(u8, o.browse_filter.items, ' ');
            while (words.next()) |word| {
                if (!containsIgnoreCase(text, word)) break;
            } else {
                buf[count] = i;
                count += 1;
            }
        }
        return buf[0..count];
    }

    /// Typing searches, so letters can't also be shortcuts here. Arrows
    /// and Tab move through what's left, and Enter opens it.
    fn browse(o: *Overlay, pressed: tui.Key) !void {
        var buf: [browse_rows.len]usize = undefined;
        const matches = o.browseMatches(&buf);
        o.selected = @min(o.selected, matches.len -| 1);
        if (move(&o.selected, matches.len, pressed)) return;
        switch (pressed.code) {
            .tab => if (matches.len > 0) {
                o.selected = (o.selected + if (pressed.shift) matches.len - 1 else 1) % matches.len;
            },
            .enter => if (matches.len > 0) try o.activate(matches[o.selected]),
            .backspace, .delete => {
                popQuery(&o.browse_filter);
                o.selected = 0;
            },
            .character => {
                if (pressed.ctrl and pressed.char == 'u') {
                    o.browse_filter.clearRetainingCapacity();
                } else if (!pressed.ctrl and !pressed.alt) {
                    var text: [4]u8 = undefined;
                    const n = std.unicode.utf8Encode(pressed.char, &text) catch return;
                    try o.appendQuery(&o.browse_filter, text[0..n]);
                } else return;
                o.selected = 0;
            },
            else => {},
        }
    }

    fn activate(o: *Overlay, row: usize) !void {
        switch (row) {
            0 => o.beginProviders(),
            1 => {
                o.adding = false;
                try o.beginField(.decider);
            },
            2 => o.beginThemes(),
            3 => o.beginIsolation(),
            4 => {
                o.stats_index = 0;
                o.mode = .stats;
                o.status.clearRetainingCapacity();
            },
            5 => try o.toggleNotify(),
            6 => o.beginChristmas(),
            7 => o.beginCompaction(),
            8 => o.beginSkills(),
            9 => try o.toggleSecrets(),
            10 => try o.toggleSandbox(.sandbox, "Sandbox", o.saved.sandbox orelse false),
            11 => try o.toggleSandbox(.sandbox_network, "Sandbox network", o.saved.sandbox_network orelse true),
            12 => o.beginApproval(),
            13 => try o.toggleClassify(),
            else => unreachable,
        }
    }

    fn beginIsolation(o: *Overlay) void {
        o.mode = .isolation;
        o.status.clearRetainingCapacity();
        o.isolation_index = @backingInt(o.saved.isolation orelse .auto);
    }

    fn pickingIsolation(o: *Overlay, pressed: tui.Key) !void {
        if (move(&o.isolation_index, isolation_modes.len, pressed)) return;
        if (pressed.code != .enter) return;
        const choice = isolation_modes[o.isolation_index];
        _ = o.saved.setText(.isolation, @tagName(choice)) catch return o.setStatus(true, o.saved.message);
        o.mode = .browse;
        try o.setStatus(false, "Saved · applies to the next subagent");
    }

    fn beginSkills(o: *Overlay) void {
        o.mode = .skills;
        o.status.clearRetainingCapacity();
        o.skills_index = @backingInt(o.saved.skills orelse .project);
    }

    fn pickingSkills(o: *Overlay, pressed: tui.Key) !void {
        if (move(&o.skills_index, skills_choices.len, pressed)) return;
        if (pressed.code != .enter) return;
        const choice = skills_choices[o.skills_index];
        _ = o.saved.setText(.skills, @tagName(choice)) catch return o.setStatus(true, o.saved.message);
        o.mode = .browse;
        try o.setStatus(false, if (o.saved.skillsChoice() == choice) "Saved · applies from the next conversation" else "Saved · CINNAMON_SKILLS still overrides it here");
    }

    fn drawSkills(o: *Overlay, body: tui.View, panel_x: usize, body_y: usize) !tui.Position {
        const first = firstRow(o.skills_index, skills_choices.len, body.rows);
        o.trackList(body, skills_choices.len, first);
        for (skills_choices[first..@min(skills_choices.len, first + body.rows)], 0..) |choice, row| {
            const selected = first + row == o.skills_index;
            if (selected) _ = try body.text(0, row, "›", accent);
            _ = try tui.drawPreview(body.sub(2, row, body.cols - 2, 1), @tagName(choice), if (selected) accent else .{});
            if (body.cols <= 12) continue;
            if (choice == o.saved.skills orelse .project) _ = try body.text(11, row, "✓", good);
            if (body.cols <= 14) continue;
            _ = try tui.drawPreview(body.sub(14, row, body.cols - 14, 1), switch (choice) {
                .project => "This project's, from .agents, .claude and others",
                .all => "Adds your personal ones · more tokens per request",
                .off => "Don't list any",
            }, dim);
        }
        return .{ .row = 1 + body_y + o.skills_index - first, .col = panel_x + 3 };
    }

    fn beginApproval(o: *Overlay) void {
        o.mode = .approval;
        o.status.clearRetainingCapacity();
        o.approval_index = @backingInt(o.saved.agy_approval orelse .full);
    }

    fn pickingApproval(o: *Overlay, pressed: tui.Key) !void {
        if (move(&o.approval_index, approvals.len, pressed)) return;
        if (pressed.code != .enter) return;
        _ = o.saved.setText(.agy_approval, @tagName(approvals[o.approval_index])) catch return o.setStatus(true, o.saved.message);
        o.mode = .browse;
        try o.setStatus(false, "Saved · applies from Antigravity's next turn");
    }

    fn drawApproval(o: *Overlay, body: tui.View, panel_x: usize, body_y: usize) !tui.Position {
        const first = firstRow(o.approval_index, approvals.len, body.rows);
        o.trackList(body, approvals.len, first);
        for (approvals[first..@min(approvals.len, first + body.rows)], 0..) |choice, row| {
            const selected = first + row == o.approval_index;
            if (selected) _ = try body.text(0, row, "›", accent);
            _ = try tui.drawPreview(body.sub(2, row, body.cols - 2, 1), @tagName(choice), if (selected) accent else .{});
            if (body.cols <= 12) continue;
            if (choice == o.saved.agy_approval orelse .full) _ = try body.text(11, row, "✓", good);
            if (body.cols <= 14) continue;
            _ = try tui.drawPreview(body.sub(14, row, body.cols - 14, 1), switch (choice) {
                .ask => "Ask unless agy's settings allow it",
                .auto => "Ask only about what agy judges risky",
                .full => "Never ask · runs any command",
            }, if (choice == .full) bad else dim);
        }
        return .{ .row = 1 + body_y + o.approval_index - first, .col = panel_x + 3 };
    }

    fn beginCompaction(o: *Overlay) void {
        o.mode = .compaction;
        o.status.clearRetainingCapacity();
        o.compaction_index = @backingInt(o.saved.compaction orelse .auto);
    }

    fn pickingCompaction(o: *Overlay, pressed: tui.Key) !void {
        if (move(&o.compaction_index, compaction_modes.len, pressed)) return;
        if (pressed.code != .enter) return;
        const choice = compaction_modes[o.compaction_index];
        _ = o.saved.setText(.compaction, @tagName(choice)) catch return o.setStatus(true, o.saved.message);
        o.mode = .browse;
        try o.setStatus(false, "Saved · applies at the next context check");
    }

    /// Steps through what the selected provider can run with this model.
    fn nextMode(o: *Overlay) !void {
        const def = o.currentProvider();
        if (def == null and o.saved.base_url == null) return o.setStatus(true, "Sign in to a provider first");
        const id = if (def) |d| d.id else "custom";
        const anthropic = (if (def) |d| d.protocol else o.saved.protocol orelse .chat) == .anthropic;
        const next = try o.modeAfter(id, anthropic, o.currentModel() orelse "", o.saved.mode orelse .none) orelse
            return o.setStatus(false, "This provider has no inference modes");
        _ = o.saved.setText(.mode, next.name()) catch return o.setStatus(true, o.saved.message);
        o.draft = o.defaultRole();
        o.status.clearRetainingCapacity();
        o.status_bad = false;
        try o.status.print(o.gpa, "Mode {s} from the next start · /mode {s} for this session", .{ next.name(), next.name() });
    }

    fn modeAfter(o: *Overlay, id: []const u8, anthropic: bool, model: []const u8, now: modes.Mode) !?modes.Mode {
        const offers = modes.offered(id, anthropic);
        if (offers.len == 0) return null;
        var at: usize = for (offers, 1..) |e, i| {
            if (std.mem.eql(u8, e.name, now.name())) break i;
        } else 0;
        while (true) {
            at = (at + 1) % (offers.len + 1);
            if (at == 0) return .none;
            const next = offers[at - 1].choice();
            if (try modes.fits(o.saved.arena, id, anthropic, model, next)) return next;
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
        // Tab brought the picker here, so Tab takes it back.
        if (pressed.code == .tab and o.roles_return == .models) {
            o.mode = .models;
            o.status.clearRetainingCapacity();
            return;
        }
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
        // Going into a role leaves the picker behind for good; coming
        // back to it would show one role's list under another's name.
        o.roles_return = null;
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
        // The composer's keys work here too, wherever the cursor is.
        if (pressed.code == .tab and pressed.shift) return o.nextThinking(false);
        if (pressed.code == .character and pressed.alt and (pressed.char == 't' or pressed.char == 'T'))
            return o.nextThinking(pressed.char == 'T');
        if (pressed.code != .enter and !(pressed.code == .character and pressed.char == ' ' and !pressed.ctrl)) return;
        if (o.onDefault()) return switch (o.role_row) {
            0 => o.beginRoleModels(),
            1 => o.nextThinking(false),
            else => o.nextMode(),
        };
        switch (o.role_row) {
            0 => try o.beginRoleModels(),
            1 => try o.beginField(.description),
            2 => try o.beginField(.prompt),
            3 => try o.nextThinking(false),
            4 => {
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

    /// Steps the draft's thinking through what its model takes, and
    /// saves it where it lands.
    fn nextThinking(o: *Overlay, backwards: bool) !void {
        if (o.draft.auto())
            return o.setStatus(true, "Choose a model first; m.agent --thinking sets a level for one run");
        if (o.draft.model.len == 0) return o.setStatus(true, "Choose a model first");
        const levels = o.roleLevels(o.draft);
        if (levels.len == 0) {
            o.status_bad = false;
            o.status.clearRetainingCapacity();
            return o.status.print(o.gpa, "{s} documents no thinking control for {s}", .{ o.draft.provider orelse o.homeId(), o.draft.model });
        }
        const next = thinking.cycle(levels, o.draft.thinking orelse .auto, backwards);
        if (o.onDefault()) {
            if (next == .auto) {
                _ = o.saved.unset(.thinking) catch return o.setStatus(true, o.saved.message);
                o.saved.load() catch return o.setStatus(true, o.saved.message);
            } else _ = o.saved.setText(.thinking, @tagName(next)) catch return o.setStatus(true, o.saved.message);
            o.draft = o.defaultRole();
            o.status.clearRetainingCapacity();
            o.status_bad = false;
            return o.status.print(o.gpa, "Thinking {t} from the next start · Shift-Tab in the composer for this session", .{next});
        }
        var role = o.draft;
        role.thinking = if (next == .auto) null else next;
        if (try o.saveRole(role)) try o.setStatus(false, "Saved · applies to the next subagent");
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
            .thinking = o.saved.thinking,
            .thinking_levels = o.saved.thinking_levels,
            .description = "what cinnamon starts on",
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
        try o.beginRoleModelsFrom(.role);
    }

    fn beginRoleModelsFrom(o: *Overlay, return_mode: ?Mode) !void {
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
        try o.fetch(return_mode, &.{"--cinnamon-catalog"});
    }

    /// Default saves through the startup selection, so choosing from
    /// another provider replaces the endpoint and mode with it.
    fn chooseDefaultModel(o: *Overlay, choice: []const u8) !void {
        const id = providerOf(choice);
        if (id.len == choice.len) return o.setStatus(true, "That catalog entry doesn't name a provider");
        const model = choice[id.len + 1 ..];
        const chosen = o.chosenThinking(choice);
        o.saved.selectModelThinking(if (eql(id, "custom")) null else id, o.target_base, model, chosen.level, chosen.published) catch
            return o.setStatus(true, o.saved.message);
        o.cancelJob();
        o.changed = true;
        o.picked = true;
        o.role_index = 0;
        o.draft = o.defaultRole();
        o.roles_return = null;
        o.mode = .role;
        if (o.signed_out) o.open = false;
        o.status_bad = false;
        o.status.clearRetainingCapacity();
        try o.status.print(o.gpa, "Saved {s}", .{choice});
        if (o.saved.thinking) |level| try o.status.print(o.gpa, " · {t} thinking", .{level});
        if (o.saved.override(.model)) |name| try o.status.print(o.gpa, " · {s} still wins at launch", .{name});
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
        const chosen = o.chosenThinking(choice);
        role.thinking_levels = chosen.published;
        role.thinking = if (auto) null else if (chosen.level) |level|
            (if (level == .auto) null else level)
        else if (role.thinking) |level|
            (if (thinking.supports(o.roleLevels(role), level)) level else null)
        else
            null;
        if (!try o.saveRole(role)) return;
        o.cancelJob();
        o.roles_return = null;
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
                    return o.setStatus(true, "default is already there · it's the model cinnamon starts on");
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

    fn pickingStats(o: *Overlay, pressed: tui.Key) !void {
        if (move(&o.stats_index, stats_rows.len, pressed)) return;
        const row = stats_rows[o.stats_index];
        var toggle: tui.Toggle = .{ .on = eql(o.saved.effective(row.key).value.?, "on") };
        if (!toggle.handleKey(pressed)) return;
        const next = if (toggle.on) "on" else "off";
        _ = o.saved.setText(row.key, next) catch return o.setStatus(true, o.saved.message);
        o.status.clearRetainingCapacity();
        o.status_bad = false;
        try o.status.print(o.gpa, "{s} {s}", .{ row.label, next });
    }

    fn drawStats(o: *Overlay, body: tui.View, panel_x: usize, body_y: usize) !tui.Position {
        const first = firstRow(o.stats_index, stats_rows.len, body.rows);
        o.trackList(body, stats_rows.len, first);
        for (stats_rows[first..@min(stats_rows.len, first + body.rows)], 0..) |item, row| {
            const selected = first + row == o.stats_index;
            if (selected) _ = try body.text(0, row, "›", accent);
            const toggle: tui.Toggle = .{
                .on = eql(o.saved.effective(item.key).value.?, "on"),
                .style = if (item.key != .stats and !o.saved.statsEnabled()) dim else .{},
            };
            const value_x = body.cols -| 5;
            _ = try tui.drawPreview(body.sub(2, row, value_x -| 3, 1), item.label, if (selected) accent else .{});
            try toggle.draw(body.sub(value_x, row, 5, 1));
        }
        return .{ .row = 1 + body_y + o.stats_index - first, .col = panel_x + 3 };
    }

    fn christmasLabel(choice: settings_mod.Christmas) []const u8 {
        return switch (choice) {
            .auto => "Auto (December only)",
            .on => "On",
            .off => "Off",
        };
    }

    fn beginChristmas(o: *Overlay) void {
        o.mode = .christmas;
        o.status.clearRetainingCapacity();
        o.christmas_index = @backingInt(o.saved.christmas);
    }

    fn pickingChristmas(o: *Overlay, pressed: tui.Key) !void {
        if (move(&o.christmas_index, christmas_choices.len, pressed)) return;
        if (pressed.code != .enter) return;
        const choice = christmas_choices[o.christmas_index];
        _ = o.saved.setText(.christmas, @tagName(choice)) catch return o.setStatus(true, o.saved.message);
        o.christmas_changed = true;
        o.mode = .browse;
        return o.setStatus(false, switch (choice) {
            .auto => "Christmas mode set to Auto (December only)",
            .on => "Christmas mode on",
            .off => "Christmas mode off",
        });
    }

    fn drawChristmas(o: *Overlay, body: tui.View, panel_x: usize, body_y: usize) !tui.Position {
        var labels: [christmas_choices.len][]const u8 = undefined;
        for (christmas_choices, &labels) |choice, *label| label.* = christmasLabel(choice);
        var group: tui.RadioGroup = .{
            .items = &labels,
            .cursor = o.christmas_index,
            .selected = @backingInt(o.saved.christmas),
            .cursor_style = accent,
        };
        try group.draw(body.sub(2, 0, body.cols -| 2, body.rows));
        o.trackList(body, christmas_choices.len, group.scroll.offset);
        const row = group.cursor - group.scroll.offset;
        _ = try body.text(0, row, "›", accent);
        return .{ .row = 1 + body_y + row, .col = panel_x + 3 };
    }

    fn toggleSecrets(o: *Overlay) !void {
        const next = if (o.saved.secretsHidden()) "off" else "on";
        _ = o.saved.setText(.secrets, next) catch return o.setStatus(true, o.saved.message);
        try o.setStatus(false, if (o.saved.secretsHidden()) "Keys entered in the composer are hidden" else "Keys now go to the model as you enter them");
    }

    /// A running session keeps what it started with.
    fn toggleSandbox(o: *Overlay, key: settings_mod.Key, name: []const u8, on: bool) !void {
        const next = if (on) "off" else "on";
        _ = o.saved.setText(key, next) catch return o.setStatus(true, o.saved.message);
        var buf: [64]u8 = undefined;
        try o.setStatus(false, std.fmt.bufPrint(&buf, "{s} {s} from the next start", .{ name, next }) catch unreachable);
    }

    fn toggleClassify(o: *Overlay) !void {
        const next = if (o.saved.classifyEnabled()) "off" else "on";
        _ = o.saved.setText(.classify, next) catch return o.setStatus(true, o.saved.message);
        o.status.clearRetainingCapacity();
        o.status_bad = false;
        try o.status.print(o.gpa, "Tool classifier {s}{s}", .{
            next,
            if (eql(next, "on")) " · labels Execute calls" else "",
        });
    }

    fn toggleNotify(o: *Overlay) !void {
        const next = if (o.saved.notifyEnabled()) "off" else "on";
        _ = o.saved.setText(.notify, next) catch return o.setStatus(true, o.saved.message);
        o.status.clearRetainingCapacity();
        o.status_bad = false;
        try o.status.print(o.gpa, "Notifications {s}", .{next});
    }

    const ProviderRows = [auth.catalog.len]usize;

    /// Catalog positions of the providers a search finds, in order. Each
    /// word has to be part of the name or id; agy is also known by its
    /// command.
    fn matchProviders(query: []const u8, buf: *ProviderRows) []const usize {
        var n: usize = 0;
        for (&auth.catalog, 0..) |*def, i| {
            var words = std.mem.tokenizeScalar(u8, query, ' ');
            const also: []const u8 = if (def.kind == .antigravity) "agy gemini" else if (def.kind == .mistral_vibe) "vibe mistral" else "";
            const all = while (words.next()) |word| {
                if (!containsIgnoreCase(def.name, word) and !containsIgnoreCase(def.id, word) and !containsIgnoreCase(also, word)) break false;
            } else true;
            if (!all) continue;
            buf[n] = i;
            n += 1;
        }
        return buf[0..n];
    }

    fn providerMatches(o: *const Overlay, buf: *ProviderRows) []const usize {
        return matchProviders(o.provider_filter.items, buf);
    }

    fn moveProvider(o: *Overlay, pressed: tui.Key) bool {
        var buf: ProviderRows = undefined;
        const rows = o.providerMatches(&buf);
        var at = std.mem.findScalar(usize, rows, o.provider) orelse 0;
        if (!move(&at, rows.len, pressed)) return false;
        if (rows.len > 0) o.provider = rows[at];
        return true;
    }

    /// Keeps the cursor on something the search found, starting with an
    /// id that begins with it: `google` is Gemini before Antigravity.
    fn searchedProvider(o: *Overlay) void {
        o.status.clearRetainingCapacity();
        var buf: ProviderRows = undefined;
        const rows = o.providerMatches(&buf);
        if (rows.len == 0) return;
        const query = std.mem.trim(u8, o.provider_filter.items, " ");
        if (query.len > 0) for (rows) |i| if (std.ascii.startsWithIgnoreCase(auth.catalog[i].id, query)) {
            o.provider = i;
            return;
        };
        if (std.mem.findScalar(usize, rows, o.provider) == null) o.provider = rows[0];
    }

    /// Letters search, as in the model list. A paste isn't taken: it may
    /// be a key, and this row would show it.
    fn pickingProvider(o: *Overlay, pressed: tui.Key) !void {
        if (o.moveProvider(pressed)) return;
        switch (pressed.code) {
            .enter => try o.activateProvider(),
            .backspace, .delete => {
                popQuery(&o.provider_filter);
                o.searchedProvider();
            },
            .character => if (pressed.ctrl) switch (pressed.char) {
                'l' => {
                    var buf: ProviderRows = undefined;
                    if (o.providerMatches(&buf).len > 0) try o.beginLogin(&auth.catalog[o.provider]);
                },
                'u' => {
                    o.provider_filter.clearRetainingCapacity();
                    o.searchedProvider();
                },
                else => {},
            } else if (!pressed.alt) {
                var buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(pressed.char, &buf) catch return;
                try o.appendQuery(&o.provider_filter, buf[0..n]);
                o.searchedProvider();
            },
            else => {},
        }
    }

    /// The highlighted model and the levels it takes: what its catalog
    /// published where it published any, and the documented table
    /// otherwise. Null for an `auto` entry, which has no model yet.
    const Highlighted = struct { entry: []const u8, id: []const u8, model: []const u8, levels: []const thinking.Level, published: bool };

    fn highlighted(o: *Overlay, buf: *[10]thinking.Level) ?Highlighted {
        if (o.filtered.items.len == 0) return null;
        const at = o.filtered.items[o.model_index];
        const entry = o.models.items[at];
        if (eql(entry, "auto")) return null;
        const id = if (o.picking_role) providerOf(entry) else if (o.target_provider) |def| def.id else "custom";
        const model = if (o.picking_role and id.len < entry.len) entry[id.len + 1 ..] else entry;
        if (thinking.decodeInto(o.model_levels.items[at], buf)) |levels|
            return .{ .entry = entry, .id = id, .model = model, .levels = levels, .published = true };
        const protocol = if (auth.find(id)) |def| def.protocol else o.saved.protocol orelse .chat;
        return .{
            .entry = entry,
            .id = id,
            .model = model,
            .levels = thinking.offered(id, .{ .anthropic = protocol == .anthropic, .responses = protocol == .responses }, model),
            .published = false,
        };
    }

    /// What Enter would save for this model: a level chosen beside it,
    /// the one already saved where it's the model already in use, or
    /// auto for a model nobody has chosen a level for.
    fn shownThinking(o: *Overlay, entry: []const u8) thinking.Level {
        if (o.picked_thinking) |level| if (eql(o.picked_for, entry)) return level;
        const wanted = o.wanted_model orelse return .auto;
        if (!eql(wanted, entry)) return .auto;
        return (if (o.picking_role) o.draft.thinking else o.saved.thinking) orelse .auto;
    }

    fn cycleThinking(o: *Overlay, backwards: bool) !void {
        var buf: [10]thinking.Level = undefined;
        const found = o.highlighted(&buf) orelse
            return o.setStatus(false, "Auto has no model yet; m.agent --thinking sets a level for one run");
        if (found.levels.len == 0) {
            o.status_bad = false;
            o.status.clearRetainingCapacity();
            return o.status.print(o.gpa, "{s} documents no thinking control for {s}", .{ found.id, found.model });
        }
        o.picked_thinking = thinking.cycle(found.levels, o.shownThinking(found.entry), backwards);
        o.picked_for = found.entry;
        o.status.clearRetainingCapacity();
    }

    /// A level to save with this entry, and the published set beside it.
    /// Null where nobody cycled anything, so a saved level the new
    /// model still offers stays.
    fn chosenThinking(o: *Overlay, entry: []const u8) struct { level: ?thinking.Level, published: ?[]const thinking.Level } {
        var buf: [10]thinking.Level = undefined;
        const found = o.highlighted(&buf) orelse return .{ .level = null, .published = null };
        if (!eql(found.entry, entry)) return .{ .level = null, .published = null };
        return .{
            .level = if (o.picked_thinking != null and eql(o.picked_for, entry)) o.picked_thinking else null,
            .published = if (found.published) o.saved.arena.dupe(thinking.Level, found.levels) catch null else null,
        };
    }

    /// The levels a saved role's model takes, for its Thinking row.
    fn roleLevels(o: *Overlay, role: settings_mod.Role) []const thinking.Level {
        if (role.thinking_levels) |levels| return levels;
        const id = role.provider orelse o.homeId();
        const protocol = if (auth.find(id)) |def| def.protocol else o.saved.protocol orelse .chat;
        return thinking.offered(id, .{ .anthropic = protocol == .anthropic, .responses = protocol == .responses }, role.model);
    }

    fn pickingModel(o: *Overlay, pressed: tui.Key) !void {
        // Plain letters filter, so Tab is what switches roles. It works
        // while the catalog is still loading, and the list — filter and
        // all — is waiting when Tab comes back.
        // Shift-Tab cycles the highlighted model's thinking, here as in
        // the composer, and Enter saves the level with the model.
        if (pressed.code == .tab and pressed.shift) return o.cycleThinking(false);
        if (pressed.code == .character and pressed.alt and (pressed.char == 't' or pressed.char == 'T'))
            return o.cycleThinking(pressed.char == 'T');
        if (pressed.code == .tab and o.picking_role) {
            o.roles_return = .models;
            o.role_index = 0;
            for (o.saved.roles.items, 0..) |role, i| if (eql(role.name, o.draft.name)) {
                o.role_index = i + 1;
            };
            return o.beginRoles();
        }
        // Beside the sidebar, ←→ pick a column and ↑↓ move within it.
        // A row of tabs has no column to enter: ←→ change provider.
        const columns = o.sidebar and o.tabs.items.len > 2;
        if (columns and (pressed.code == .left or pressed.code == .right)) {
            o.in_sidebar = pressed.code == .left;
            return;
        }
        if (columns and o.in_sidebar) {
            if (move(&o.tab, o.tabs.items.len, pressed)) {
                o.touched = true;
                o.model_index = 0;
                return o.rebuildFilter();
            }
            // Enter steps into the provider's models rather than
            // choosing one that was never highlighted.
            const enter = pressed.code == .enter;
            o.in_sidebar = false;
            if (enter) return;
        }
        if (move(&o.model_index, o.filtered.items.len, pressed)) {
            o.touched = true;
            return;
        }
        switch (pressed.code) {
            .left, .right, .backspace, .delete, .character => o.touched = true,
            else => {},
        }
        if (!columns and o.tabs.items.len > 0 and (pressed.code == .left or pressed.code == .right)) {
            const back_one = pressed.code == .left;
            o.tab = (o.tab + if (back_one) o.tabs.items.len - 1 else 1) % o.tabs.items.len;
            o.model_index = 0;
            return o.rebuildFilter();
        }
        switch (pressed.code) {
            .enter => try o.chooseModel(),
            .backspace, .delete => {
                popQuery(&o.filter);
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

    /// The provider a search with no models was for, when it's missing
    /// only because nobody signed in to it here.
    fn unsignedMatch(o: *Overlay) ?*const auth.Definition {
        if (!o.picking_role or !o.onDefault() or o.filter.items.len == 0 or o.filtered.items.len > 0) return null;
        var buf: ProviderRows = undefined;
        for (matchProviders(o.filter.items, &buf)) |i|
            if (eql(o.providerStatus(&auth.catalog[i]), "-")) return &auth.catalog[i];
        return null;
    }

    fn chooseModel(o: *Overlay) !void {
        if (o.unsignedMatch()) |def| {
            o.cancelJob();
            o.beginProviders();
            o.signing_in = true;
            o.highlight(def);
            return o.beginLogin(def);
        }
        if (o.filtered.items.len == 0) return;
        const model = o.models.items[o.filtered.items[o.model_index]];
        if (o.picking_role) return o.chooseRoleModel(model);
        const def = o.target_provider;
        const chosen = o.chosenThinking(model);
        o.saved.selectModelThinking(if (def) |d| d.id else null, o.target_base, model, chosen.level, chosen.published) catch
            return o.setStatus(true, o.saved.message);
        o.cancelJob();
        o.changed = true;
        o.picked = true;
        o.signing_in = false;
        if (o.signed_out) o.open = false;
        // A login that started in `/model` ends on the model it chose,
        // not on a settings list nobody asked for.
        if (o.home == .model) {
            o.role_index = 0;
            o.role_row = 0;
            o.draft = o.defaultRole();
            o.mode = .role;
        } else {
            o.mode = .browse;
            o.selected = 0;
        }
        o.status_bad = false;
        o.status.clearRetainingCapacity();
        if (def) |d|
            try o.status.print(o.gpa, "Saved {s}/{s}", .{ d.id, model })
        else
            try o.status.print(o.gpa, "Saved {s}", .{model});
        if (o.saved.override(.model)) |name| try o.status.print(o.gpa, " · {s} still wins at launch", .{name});
    }

    fn enteringKey(o: *Overlay, pressed: tui.Key) !void {
        if (pressed.ctrl and pressed.code == .character and pressed.char == 'o') {
            const def = o.login_provider.?;
            if (def.setup_url) |url| {
                if (!o.no_open) auth.openUrl(o.saved.io, url);
                return o.setStatus(false, "Opened API key page in your browser");
            }
            return;
        }
        if (pressed.ctrl and pressed.code == .character and pressed.char == 'a') {
            if (o.signed_out)
                return o.setStatus(true, "Agent setup needs a signed-in provider first");
            if (!o.browser_ok)
                return o.setStatus(true, "Agent setup needs the browser extension connected");
            const def = o.login_provider.?;
            const prompt = try buildSetupPrompt(o.gpa, def);
            if (o.pending_prompt) |old| o.gpa.free(old);
            o.pending_prompt = prompt;
            o.clearInput();
            o.open = false;
            return;
        }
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
        try o.appendQuery(&o.filter, text);
    }

    fn appendQuery(o: *Overlay, query: *std.ArrayList(u8), text: []const u8) !void {
        for (text) |c| {
            if (c == '\n' or c == '\r') break;
            if (c >= 0x20 and c != 0x7f and query.items.len < 128) try query.append(o.gpa, c);
        }
    }

    fn draw(o: *Overlay, canvas: *tui.Canvas, size: tui.Size) !tui.Position {
        o.mouse_list = null;
        errdefer o.mouse_list = null;
        const wanted_height: usize = switch (o.mode) {
            .browse => 8 + browse_rows.len,
            .compaction => 7 + compaction_modes.len,
            .isolation => 7 + isolation_modes.len,
            .skills => 7 + skills_choices.len,
            .approval => 7 + approvals.len,
            .stats => 7 + stats_rows.len,
            .christmas => 8 + christmas_choices.len,
            .key => if (size.cols >= logo_min_cols + 6) 18 else 11,
            // Horizontal provider tabs take two more rows than the sidebar.
            .models => if (size.cols < 80) model_height else 24,
            else => 18,
        };
        const height = @min(size.rows, wanted_height);
        const frame = try canvas.begin(.{ .cols = size.cols, .rows = height });
        if (height < 3 or size.cols < 12) {
            _ = try tui.drawPreview(frame.sub(0, 0, size.cols, 1), if (o.home == .model) "Model · Esc close" else "Settings · Esc close", accent);
            return .{ .row = 0, .col = 0 };
        }
        const width = @min(size.cols, if (o.mode == .models) @as(usize, 82 + radar.cols) else 82);
        const x = (size.cols - width) / 2;
        const inner = try (tui.Panel{ .title = if (o.home == .model) "Model" else "Settings", .border = .rounded, .style = border }).draw(frame.sub(x, 0, width, height));
        const content = inner.sub(2, 0, inner.cols -| 4, inner.rows);

        const subtitle: usize = @intFromBool(inner.rows >= 7);
        const gap: usize = @intFromBool(inner.rows >= 9 and (o.mode != .models or height >= 23));
        const status_rows: usize = @intFromBool(inner.rows >= 6);
        const body_rows = inner.rows - subtitle - gap * 2 - status_rows - 1;
        var y: usize = 0;
        if (subtitle > 0) {
            var buf: [256]u8 = undefined;
            const text: []const u8 = switch (o.mode) {
                .browse => "Type to search · /model picks models and roles",
                .compaction => "Context compaction at 80%",
                .isolation => "Isolation for subagents",
                .skills => "Skills listed for the model",
                .approval => "What Antigravity runs without asking",
                .stats => "Token stats · choose what appears and where",
                .christmas => "Christmas mode · festive greeting and snow",
                .providers => if (o.signing_in) "Choose a provider to sign in to" else "Choose a provider · Enter signs in when needed",
                .key, .login => std.fmt.bufPrint(&buf, "Sign in to {s}", .{o.login_provider.?.name}) catch "Sign in",
                .roles => "Default is what cinnamon starts on · the rest are for subagents",
                .themes => if (themeAt(o.theme_index)) |t| t.about else theme.terminal_about,
                .role => if (o.onDefault()) "Role default · what cinnamon starts on" else std.fmt.bufPrint(&buf, "Role {s}", .{o.draft.name}) catch "Role",
                .field => if (o.field == .decider) "Decision model · judges roles and answers m.decide" else if (o.field == .name) "Add a role" else std.fmt.bufPrint(&buf, "{s} {s}", .{ if (o.adding) "Add role" else "Role", o.draft.name }) catch "Role",
                .models => o.modelsSubtitle(&buf),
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
            .compaction => cursor = try o.drawPolicy(body, x, y, true),
            .isolation => cursor = try o.drawPolicy(body, x, y, false),
            .skills => cursor = try o.drawSkills(body, x, y),
            .approval => cursor = try o.drawApproval(body, x, y),
            .stats => cursor = try o.drawStats(body, x, y),
            .christmas => cursor = try o.drawChristmas(body, x, y),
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
            .browse => if (o.browse_filter.items.len > 0) "↑↓ move · Enter open · Ctrl-U clear · Esc clear" else "Type to search · ↑↓ move · Enter open · Esc close",
            .providers => if (o.signing_in) "↑↓ move · type to search · Enter sign in · Esc back" else "↑↓ move · Enter choose or sign in · Ctrl-L sign in again · Esc back",
            .key => "Enter sign in · Ctrl-O open page · Ctrl-A agent setup · Esc back",
            .login => if (o.awaiting_code) "Enter continue · Esc cancel" else "Waiting for sign-in · Esc cancels it",
            .roles => if (o.roles_return == .models) "↑↓ move · Enter open · A add · Tab picker · Esc picker" else "↑↓ move · Enter open · A add · Esc close",
            .themes => "↑↓ preview · Enter keep · Esc back without keeping it",
            .isolation, .compaction, .christmas, .skills, .approval => "↑↓ move · Enter save · Esc back",
            .stats => "↑↓ move · Space/Enter toggle · Esc back",
            .role => "↑↓ move · Enter change · Esc back",
            .field => if (o.field == .prompt) "Enter save · Ctrl-J new line · Ctrl-U clear · Esc cancel" else if (o.adding) "Enter continue · Esc cancel" else "Enter save · Esc cancel",
            .models => if (o.job != null and o.models.items.len == 0)
                (if (o.picking_role) "Fetching the catalog · Tab roles · Esc cancels it" else "Fetching the catalog · Esc cancels it")
            else if (o.sidebar and o.tabs.items.len > 2)
                (if (o.in_sidebar)
                    "↑↓ provider · → models · type filters · Enter open · Esc"
                else if (o.picking_role)
                    "↑↓ move · ← providers · Tab roles · type filters · Enter choose · Esc"
                else
                    "↑↓ move · ← providers · type to filter · Enter choose · Esc back")
            else if (o.picking_role and o.tabs.items.len > 2)
                "↑↓ move · ←→ provider · Tab roles · type filters · Enter choose · Esc"
            else if (o.picking_role)
                "↑↓ move · Tab roles · type to filter · Enter choose · Esc"
            else
                "↑↓ move · type to filter · Enter choose · Esc back",
        }, dim);
        return cursor;
    }

    /// What the picker is choosing for, in the catalog's exact spelling.
    /// Default also names this session's model when a flag or an env var
    /// put it somewhere else, since `/model` is where that exact form
    /// has always lived and the footer may be showing a readable name.
    fn modelsSubtitle(o: *Overlay, buf: []u8) []const u8 {
        if (o.picking_role) {
            var model_buf: [320]u8 = undefined;
            const chosen = o.roleModel(&model_buf, o.draft);
            if (o.onDefault() and o.active_label.len > 0 and !eql(o.active_label, chosen))
                return std.fmt.bufPrint(buf, "session {s} · default {s}", .{ o.active_label, chosen }) catch "Models";
            return std.fmt.bufPrint(buf, "{s} · {s}", .{ o.draft.name, chosen }) catch "Models";
        }
        if (o.target_provider) |def|
            return std.fmt.bufPrint(buf, "Model for default · fetched from the {s} catalog", .{def.name}) catch "Models";
        return "Model for default · fetched from the custom endpoint";
    }

    fn drawBrowse(o: *Overlay, full: tui.View, panel_x: usize, body_y: usize) !tui.Position {
        // The search row is always there and the panel keeps its height
        // as the list shrinks, so typing doesn't make anything jump.
        var search_buf: [192]u8 = undefined;
        const search = if (o.browse_filter.items.len == 0)
            "Search: type a setting"
        else
            std.fmt.bufPrint(&search_buf, "Search: {s}", .{o.browse_filter.items}) catch "Search:";
        _ = try tui.drawPreview(full.sub(0, 0, full.cols, 1), search, dim);
        const cursor: tui.Position = .{
            .row = 1 + body_y,
            .col = panel_x + 3 + @min(full.cols -| 1, 8 + tui.textWidth(o.browse_filter.items)),
        };
        if (full.rows < 2) return cursor;
        const list = full.sub(0, 1, full.cols, full.rows - 1);
        var matches_buf: [browse_rows.len]usize = undefined;
        const matches = o.browseMatches(&matches_buf);
        if (matches.len == 0) {
            _ = try tui.drawText(list, "Nothing here matches that · /model picks models and roles", .{ .style = dim });
            return cursor;
        }
        const selected = @min(o.selected, matches.len - 1);
        const first = firstRow(selected, matches.len, list.rows);
        o.trackList(list, matches.len, first);
        for (first..@min(matches.len, first + list.rows)) |at| {
            const i = matches[at];
            const row = at - first;
            const body = list;
            const chosen = at == selected;
            if (chosen) _ = try body.text(0, row, "›", accent);
            _ = try body.text(2, row, browse_rows[i].name, if (chosen) accent else .{});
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
                _ = try tui.drawPreview(body.sub(18, row, value_room, 1), o.saved.decider orelse "auto", .{});
                if (body.cols > detail_x + 8) _ = try tui.drawPreview(body.sub(detail_x, row, body.cols - detail_x, 1), "quick yes/no and sorting", dim);
            } else if (i == 2) {
                _ = try tui.drawPreview(body.sub(18, row, value_room, 1), theme.nameOf(o.saved.theme), .{});
                if (body.cols > detail_x + 8) _ = try tui.drawPreview(body.sub(detail_x, row, body.cols - detail_x, 1), "colours for the chat", dim);
            } else if (i == 3) {
                _ = try tui.drawPreview(body.sub(18, row, value_room, 1), @tagName(o.saved.isolation orelse .auto), .{});
                if (body.cols > detail_x + 8) _ = try tui.drawPreview(body.sub(detail_x, row, body.cols - detail_x, 1), "subagent workspace", dim);
            } else if (i == 4) {
                _ = try tui.drawPreview(body.sub(18, row, value_room, 1), if (o.saved.statsEnabled()) "On" else "Off", .{});
                if (body.cols > detail_x + 8) _ = try tui.drawPreview(body.sub(detail_x, row, body.cols - detail_x, 1), "↑ in ↓ out · tok/s", dim);
            } else if (i == 7) {
                _ = try tui.drawPreview(body.sub(18, row, value_room, 1), @tagName(o.saved.compaction orelse .auto), .{});
                if (body.cols > detail_x + 8) _ = try tui.drawPreview(body.sub(detail_x, row, body.cols - detail_x, 1), "context cleanup at 80%", dim);
            } else if (i == 9) {
                _ = try tui.drawPreview(body.sub(18, row, value_room, 1), if (o.saved.secretsHidden()) "On" else "Off", .{});
                if (body.cols > detail_x + 8) _ = try tui.drawPreview(body.sub(detail_x, row, body.cols - detail_x, 1), "keys entered in the composer", dim);
            } else if (i == 10 or i == 11) {
                const on = if (i == 10) o.saved.sandbox orelse false else o.saved.sandbox_network orelse true;
                _ = try tui.drawPreview(body.sub(18, row, value_room, 1), if (on) "On" else "Off", .{});
                if (body.cols > detail_x + 8) _ = try tui.drawPreview(body.sub(detail_x, row, body.cols - detail_x, 1), if (i == 10) "limit what commands write" else "for sandboxed commands", dim);
            } else if (i == 12) {
                _ = try tui.drawPreview(body.sub(18, row, value_room, 1), @tagName(o.saved.agy_approval orelse .full), .{});
                if (body.cols > detail_x + 8) _ = try tui.drawPreview(body.sub(detail_x, row, body.cols - detail_x, 1), "what agy runs unasked", dim);
            } else if (i == 13) {
                _ = try tui.drawPreview(body.sub(18, row, value_room, 1), if (o.saved.classifyEnabled()) "On" else "Off", .{});
                if (body.cols > detail_x + 8) _ = try tui.drawPreview(body.sub(detail_x, row, body.cols - detail_x, 1), "labels Execute calls with a model", dim);
            } else if (i == 8) {
                _ = try tui.drawPreview(body.sub(18, row, value_room, 1), @tagName(o.saved.skillsChoice()), .{});
                if (body.cols > detail_x + 8) _ = try tui.drawPreview(body.sub(detail_x, row, body.cols - detail_x, 1), "instructions it can look up", dim);
            } else if (i == 6) {
                _ = try tui.drawPreview(body.sub(18, row, value_room, 1), christmasLabel(o.saved.christmas), .{});
                if (body.cols > detail_x + 8) _ = try tui.drawPreview(body.sub(detail_x, row, body.cols - detail_x, 1), "festive greeting and snow", dim);
            } else {
                _ = try tui.drawPreview(body.sub(18, row, value_room, 1), if (o.saved.notifyEnabled()) "On" else "Off", .{});
                if (body.cols > detail_x + 8) _ = try tui.drawPreview(body.sub(detail_x, row, body.cols - detail_x, 1), "when you're away", dim);
            }
        }
        return cursor;
    }

    fn drawPolicy(o: *Overlay, body: tui.View, panel_x: usize, body_y: usize, comptime context: bool) !tui.Position {
        const options = if (context) compaction_modes else isolation_modes;
        const index = if (context) o.compaction_index else o.isolation_index;
        const current = if (context) o.saved.compaction orelse .auto else o.saved.isolation orelse .auto;
        const first = firstRow(index, options.len, body.rows);
        o.trackList(body, options.len, first);
        for (options[first..@min(options.len, first + body.rows)], 0..) |mode, row| {
            const selected = first + row == index;
            if (selected) _ = try body.text(0, row, "›", accent);
            _ = try tui.drawPreview(body.sub(2, row, body.cols - 2, 1), @tagName(mode), if (selected) accent else .{});
            if (body.cols <= 12) continue;
            if (mode == current) _ = try body.text(11, row, "✓", good);
            if (body.cols <= 14) continue;
            const description: []const u8 = if (context) switch (mode) {
                .auto => "Trim first, then summarize if needed",
                .shake => "Trim old tool output only · no model call",
                .compact => "Summarize and keep recent turns",
                .handoff => "Summarize without recent turns",
                .off => "Manual commands only",
            } else switch (mode) {
                .auto => "Git: vfs or worktree · elsewhere: shared",
                .worktree => "Detached Git checkout at HEAD",
                .vfs => "Private writes over live project files",
                .snapshot => "Private writes over a fixed copy",
                .shared => if (body.cols < 43) "Direct writes" else "Writes directly to your files",
            };
            _ = try tui.drawPreview(body.sub(14, row, body.cols - 14, 1), description, if (!context and mode == .shared) bad else dim);
        }
        return .{ .row = 1 + body_y + index - first, .col = panel_x + 3 };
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

    /// Puts the logo at column `at`, the right edge when null, and returns
    /// what is left of `body`, or all of it when there is no room.
    fn drawLogo(o: *Overlay, body: tui.View, def: *const auth.Definition, at: ?usize) !tui.View {
        if (body.cols < logo_min_cols or body.rows < logos.rows) return body;
        if (o.logo == null) o.logo = .{ .image = tui.Svg.init(o.gpa) };
        try o.logo.?.draw(body.sub(at orelse body.cols - logos.cols, 0, logos.cols, logos.rows), def);
        return body.sub(0, 0, body.cols - logos.cols - 2, body.rows);
    }

    fn drawProviders(o: *Overlay, full: tui.View, panel_x: usize, body_y: usize) !tui.Position {
        var rows_buf: ProviderRows = undefined;
        const rows = o.providerMatches(&rows_buf);
        var body = if (rows.len > 0) try o.drawLogo(full, &auth.catalog[o.provider], null) else full;
        var list_y = body_y;
        if (body.rows >= 3) {
            var buf: [192]u8 = undefined;
            const text = if (o.provider_filter.items.len == 0)
                std.fmt.bufPrint(&buf, "Type to search · {d} providers", .{rows.len}) catch "Type to search"
            else
                std.fmt.bufPrint(&buf, "Search: {s} · {d} of {d}", .{ o.provider_filter.items, rows.len, auth.catalog.len }) catch "Search";
            _ = try tui.drawPreview(body.sub(0, 0, body.cols, 1), text, dim);
            body = body.sub(0, 1, body.cols, body.rows - 1);
            list_y += 1;
        }
        var cursor: tui.Position = .{ .row = 1 + list_y, .col = panel_x + 3 };
        if (rows.len == 0) {
            _ = try tui.drawText(body, "No provider by that name. Esc clears the search.", .{ .style = dim });
            return cursor;
        }
        const at = std.mem.findScalar(usize, rows, o.provider) orelse 0;
        const first = firstRow(at, rows.len, body.rows);
        o.trackList(body, rows.len, null);
        const current = o.currentProvider();
        for (rows[first..@min(rows.len, first + body.rows)], 0..) |i, row| {
            if (row < o.mouse_list.?.indices.len) o.mouse_list.?.indices[row] = i;
            const def = &auth.catalog[i];
            const selected = i == o.provider;
            if (selected) {
                _ = try body.text(0, row, "›", accent);
                cursor = .{ .row = 1 + list_y + row, .col = panel_x + 3 };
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
        if (o.job != null and o.models.items.len == 0) {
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
                std.fmt.bufPrint(&buf, "Type to filter · {d} models{s}", .{ o.models.items.len, if (o.job != null) " · loading more…" else "" }) catch "Type to filter"
            else
                std.fmt.bufPrint(&buf, "Filter: {s} · {d} of {d}", .{ o.filter.items, o.filtered.items.len, o.models.items.len }) catch "Filter";
            _ = try tui.drawPreview(body.sub(0, 0, body.cols, 1), text, dim);
            list = body.sub(0, 1, body.cols, body.rows - 1);
            list_y += 1;
        }
        // The highlighted model's thinking keeps the bottom row, so the
        // levels change under the cursor rather than behind another page.
        const strip: ?tui.View = if (list.rows >= 4) body.sub(0, body.rows - 1, body.cols, 1) else null;
        if (strip != null) list = list.sub(0, 0, list.cols, list.rows - 1);
        // One provider needs no tabs beside All. A wide panel stacks them
        // down the left; a narrow one keeps them in a row.
        const many = o.tabs.items.len > 2;
        // Keep the tabs horizontal until both list and chart fit beside them.
        const side_by_side_cols = radar.cols + 26;
        const sidebar = many and list.cols >= sidebar_cols + side_by_side_cols and list.rows >= 5;
        o.sidebar = sidebar;
        if (sidebar) {
            if (o.in_sidebar) cursor = .{ .row = 1 + list_y + o.tab - firstRow(o.tab, o.tabs.items.len, list.rows), .col = panel_x + 3 };
            list = try o.drawProviderSidebar(list);
        } else if (many and list.rows >= 5) {
            var tabs: tui.Tabs = .{ .items = o.tabs.items, .selected = o.tab, .selected_style = tab_selected };
            try tabs.draw(list.sub(0, 0, list.cols, 1));
            for (0..list.cols) |x| _ = try list.text(x, 1, "─", dim);
            list = list.sub(0, 2, list.cols, list.rows - 2);
            list_y += 2;
        }
        if (o.filtered.items.len == 0) {
            if (o.unsignedMatch()) |def| {
                var buf: [160]u8 = undefined;
                _ = try tui.drawText(list, std.fmt.bufPrint(&buf, "{s} isn't signed in here. Enter signs in and lists its models.", .{def.name}) catch "Enter signs in to that provider.", .{});
                return cursor;
            }
            _ = try tui.drawText(list, "Nothing in the catalog matches that filter.", .{ .style = dim });
            return cursor;
        }
        const list_x: usize = if (sidebar) sidebar_cols else 0;
        const entry_id = o.models.items[o.filtered.items[o.model_index]];
        const beside = list.cols >= side_by_side_cols and list.rows >= radar.rows;
        const below = list.cols >= radar.cols and list.rows >= radar.rows + 5;
        const scores = if (beside or below) radar.lookup(entry_id) else null;
        if (scores) |values| {
            if (o.chart == null) o.chart = .init(o.gpa, o.graphics);
            const chart = &o.chart.?;
            if (beside) {
                const split = list.cols - radar.cols;
                try chart.draw(list.sub(split, 0, radar.cols, list.rows), values);
                list = list.sub(0, 0, split, list.rows);
            } else {
                const split = list.rows - radar.rows;
                try chart.draw(list.sub((list.cols - radar.cols) / 2, split, radar.cols, radar.rows), values);
                list = list.sub(0, 0, list.cols, split);
            }
        } else if (!sidebar) list = try o.drawModelLogo(list);
        // All reads by provider, in the catalog's own order, rather
        // than repeating a provider on every row. Headings aren't
        // choices, so navigation still counts models and only the
        // drawing knows they take rows.
        const grouped = o.picking_role and o.tab == 0 and o.tabs.items.len > 2;
        var display_total = o.filtered.items.len;
        var selected_display = o.model_index;
        if (grouped) {
            var previous: ?[]const u8 = null;
            for (o.filtered.items, 0..) |at, i| {
                const entry = o.models.items[at];
                if (eql(entry, "auto")) continue;
                const id = providerOf(entry);
                if (previous == null or !eql(previous.?, id)) {
                    display_total += 1;
                    if (i <= o.model_index) selected_display += 1;
                    previous = id;
                }
            }
        }
        o.trackList(list, o.filtered.items.len, null);
        const first = firstRow(selected_display, display_total, list.rows);
        var display: usize = 0;
        var previous: ?[]const u8 = null;
        for (o.filtered.items, 0..) |at, i| {
            const model = o.models.items[at];
            if (grouped and !eql(model, "auto")) {
                const id = providerOf(model);
                if (previous == null or !eql(previous.?, id)) {
                    if (display >= first and display < first + list.rows) {
                        const name = if (auth.find(id)) |def| def.name else if (eql(id, "custom")) "Custom endpoint" else id;
                        _ = try tui.drawPreview(list.sub(0, display - first, list.cols, 1), name, .{ .dim = true, .bold = true });
                    }
                    display += 1;
                    previous = id;
                }
            }
            if (display < first or display >= first + list.rows) {
                display += 1;
                continue;
            }
            const row = display - first;
            o.mouse_list.?.indices[row] = i;
            display += 1;
            const selected = i == o.model_index;
            const focused = !(sidebar and o.in_sidebar);
            if (selected) {
                _ = try list.text(0, row, "›", if (focused) accent else dim);
                if (focused) cursor = .{ .row = 1 + list_y + row, .col = panel_x + 3 + list_x };
            }
            if (o.wanted_model) |wanted| if (eql(model, wanted)) {
                _ = try list.text(1, row, "●", good);
            };
            if (list.cols <= 3) continue;
            const style: tui.Style = if (selected and focused) accent else .{};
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
            // A heading or a tab already says which provider it is.
            const shown = if (grouped or o.tab > 0) model[providerOf(model).len + 1 ..] else model;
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
        if (strip) |row| try o.drawThinking(row);
        return cursor;
    }

    /// `Thinking  auto  off  low  high  max`, with the chosen one lit.
    /// The set is the highlighted model's, gaps and all, which is the
    /// whole point: Claude 4.6 has max and no xhigh, and a generic
    /// cycle would offer it anyway.
    fn drawThinking(o: *Overlay, row: tui.View) !void {
        var buf: [10]thinking.Level = undefined;
        const found = o.highlighted(&buf) orelse {
            _ = try tui.drawPreview(row, "Thinking  auto picks a model first · m.agent --thinking for one run", dim);
            return;
        };
        if (found.levels.len == 0) {
            var text_buf: [192]u8 = undefined;
            const text = std.fmt.bufPrint(&text_buf, "Thinking  {s} documents no control for this model", .{found.id}) catch "Thinking  no control";
            _ = try tui.drawPreview(row, text, dim);
            return;
        }
        var x = try row.text(0, 0, "Thinking", dim);
        const now = o.shownThinking(found.entry);
        var shown: [11]thinking.Level = undefined;
        shown[0] = .auto;
        @memcpy(shown[1..][0..found.levels.len], found.levels);
        for (shown[0 .. found.levels.len + 1]) |level| {
            const name = @tagName(level);
            if (x + 2 + name.len > row.cols) break;
            x += 2;
            if (level == now) {
                for (0..name.len) |i| _ = try row.text(x + i, 0, " ", tab_selected);
                x += try row.text(x, 0, name, tab_selected);
            } else x += try row.text(x, 0, name, dim);
        }
        const hint = if (found.published) "Shift-Tab · from its catalog" else "Shift-Tab";
        if (x + 3 + hint.len <= row.cols) _ = try row.text(x + 3 - 1, 0, hint, dim);
    }

    /// Providers stacked down the left, with the highlighted model's logo
    /// under them when they leave room. Returns what is left for models.
    fn drawProviderSidebar(o: *Overlay, area: tui.View) !tui.View {
        const names = o.tabs.items;
        const first = firstRow(o.tab, names.len, area.rows);
        for (0..@min(area.rows, names.len - first)) |row| {
            const i = first + row;
            const style: tui.Style = if (i != o.tab) dim else if (o.in_sidebar) tab_selected else accent;
            if (i == o.tab and o.in_sidebar) for (0..logos.cols) |x| {
                _ = try area.text(x, row, " ", style);
            };
            _ = try tui.drawPreview(area.sub(1, row, logos.cols - 2, 1), names[i], style);
        }
        for (0..area.rows) |row| _ = try area.text(logos.cols + 1, row, "│", dim);
        if (area.rows > names.len + logos.rows and o.filtered.items.len > 0) {
            if (o.modelProvider()) |def|
                _ = try o.drawLogo(area.sub(0, area.rows - logos.rows, area.cols, logos.rows), def, 0);
        }
        return area.sub(sidebar_cols, 0, area.cols - sidebar_cols, area.rows);
    }

    /// Whoever serves the highlighted model, if the catalog knows them.
    fn modelProvider(o: *Overlay) ?*const auth.Definition {
        if (!o.picking_role) return o.target_provider;
        const entry = o.models.items[o.filtered.items[o.model_index]];
        if (!eql(entry, "auto")) return auth.find(providerOf(entry));
        return if (o.tab > 0) auth.find(o.tabs.items[o.tab]) else null;
    }

    /// The logo and name of whoever serves the highlighted model, at the
    /// right of the list, for pickers too small or plain for a sidebar.
    fn drawModelLogo(o: *Overlay, list: tui.View) !tui.View {
        if (list.cols < model_logo_min_cols or list.rows < logos.rows) return list;
        const rest = list.sub(0, 0, list.cols - logos.cols - 2, list.rows);
        const def = o.modelProvider() orelse return rest;
        _ = try o.drawLogo(list, def, list.cols - logos.cols);
        const width = tui.textWidth(def.name);
        if (list.rows > logos.rows and width <= logos.cols)
            _ = try list.text(list.cols - logos.cols + (logos.cols - width) / 2, logos.rows, def.name, dim);
        return rest;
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

    /// `high · Enter cycles auto, off, low, medium, high, max`
    fn thinkingValue(o: *Overlay, buf: []u8) []const u8 {
        if (o.draft.auto() or o.draft.model.len == 0) return "auto · choose a model first";
        const levels = o.roleLevels(o.draft);
        if (levels.len == 0) return "no documented control";
        var w: std.Io.Writer = .fixed(buf);
        w.print("{t} · Enter cycles auto", .{o.draft.thinking orelse .auto}) catch return @tagName(o.draft.thinking orelse .auto);
        for (levels) |level| w.print(", {t}", .{level}) catch break;
        return w.buffered();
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
                1 => o.thinkingValue(&buf),
                else => if (o.draft.mode) |mode| mode.name() else "none",
            } else switch (i) {
                0 => o.roleModel(&buf, o.draft),
                1 => o.draft.description,
                2 => o.draft.prompt,
                3 => o.thinkingValue(&buf),
                4 => if (o.draft.mode) |mode| mode.name() else "none",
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
            .decider => "auto uses OpenCode Go jev-1.16 when you're signed in. Or name one: opencode[/MODEL], laya, typesafe, openrouter/MODEL, or a System One URL with an optional #MODEL. off turns it off.",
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
        const def = o.login_provider.?;
        const body = try o.drawLogo(full, def, null);
        var used: usize = 0;
        if (def.setup_url) |url| {
            var buf: [256]u8 = undefined;
            const line = std.fmt.bufPrint(&buf, "API key page: {s}", .{url}) catch url;
            used += try tui.drawText(body.sub(0, used, body.cols, body.rows -| used), line, .{ .style = accent });
        }
        if (def.setup_note) |setup_note| {
            used += try tui.drawText(body.sub(0, used, body.cols, body.rows -| used), setup_note, .{ .style = dim });
        }
        const agent_line = if (o.signed_out)
            "Agent setup needs a signed-in provider first."
        else if (!o.browser_ok)
            "Agent setup needs the browser extension."
        else
            "Ctrl-A: Let cinnamon create the key in your browser.";
        if (used < body.rows)
            used += try tui.drawText(body.sub(0, used, body.cols, body.rows -| used), agent_line, .{ .style = dim });
        if (used < body.rows)
            used += try tui.drawText(body.sub(0, used, body.cols, body.rows -| used), "Paste or type the API key. It stays hidden here and goes only to the credential file.", .{ .style = dim });
        const row = @min(body.rows -| 1, used + @intFromBool(used + 1 < body.rows));
        return o.drawSecret(body, row, panel_x, body_y);
    }

    fn drawLogin(o: *Overlay, full: tui.View, panel_x: usize, body_y: usize) !tui.Position {
        const output = if (o.job) |job| std.mem.trim(u8, job.output.items, " \t\r\n") else "";
        const reserve: usize = if (o.awaiting_code and full.rows >= 4) 2 else 0;
        // A long sign-in URL needs the space more than the logo does.
        const needed = tui.measureSpans(full.cols -| (logos.cols + 2), &.{.{ .text = output }}, .{});
        const body = if (needed <= full.rows - reserve) try o.drawLogo(full, o.login_provider.?, null) else full;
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
    const frame: tui.Style = .{ .fg = tui.colors.accent };
    const line = struct {
        fn draw(v: tui.View, row: usize, spans: []const tui.Span) !void {
            _ = try tui.drawSpans(v.sub(0, row, v.cols, 1), spans, .{ .wrap = .none });
        }
    }.draw;
    try line(view, 0, &.{ .{ .text = " ▎ ", .style = frame }, .{ .text = "fix the failing test" } });
    try line(view, 2, &.{ .{ .text = " ● ", .style = .{ .fg = tui.colors.accent, .bold = true } }, .{ .text = "Found it: the cache kept a stale entry." } });
    try line(view, 3, &.{
        .{ .text = "     " },
        .{ .text = "const", .style = .{ .fg = .magenta } },
        .{ .text = " ttl = " },
        .{ .text = "\"60s\"", .style = .{ .fg = .yellow } },
        .{ .text = "; " },
        .{ .text = "// fresh", .style = dim },
    });
    try line(view, 4, &.{ .{ .text = " ✓ ", .style = good }, .{ .text = "Execute  " }, .{ .text = "zig build test" } });
    try line(view, 5, &.{
        .{ .text = "   ● ", .style = good },
        .{ .text = "Edit ", .style = .{ .bold = true } },
        .{ .text = "src/", .style = dim },
        .{ .text = "cache.zig", .style = .{ .fg = tui.colors.path } },
        .{ .text = "  " },
        .{ .text = "+1", .style = good },
        .{ .text = " " },
        .{ .text = "-1", .style = bad },
    });
    try line(view, 6, &.{ .{ .text = " ✗ ", .style = bad }, .{ .text = "Execute  " }, .{ .text = "zig build docs" } });
    if (view.rows > 7) {
        // The composer frame is the colour somebody will look at most.
        for ([_]struct { usize, []const u8, []const u8 }{ .{ 7, "╭", "╮" }, .{ 9, "╰", "╯" } }) |edge| {
            if (edge[0] >= view.rows) continue;
            _ = try view.text(1, edge[0], edge[1], frame);
            for (2..view.cols -| 1) |x| _ = try view.text(x, edge[0], "─", frame);
            _ = try view.text(view.cols - 1, edge[0], edge[2], frame);
        }
        try line(view, 8, &.{
            .{ .text = " │", .style = frame },
            .{ .text = " › ", .style = .{ .fg = .green, .bold = true } },
            .{ .text = "Ask cinnamon…", .style = .{ .italic = true } },
        });
        if (view.rows > 8) _ = try view.text(view.cols - 1, 8, "│", frame);
    }
    // The preview's own page is the one background left, and it exists
    // only so a scheme is judged on the terminal it asks for.
    if (theme.page(candidate)) |s| view.tint(s);
}

fn move(index: *usize, count: usize, pressed: tui.Key) bool {
    return tui.navigate(index, count, 8, true, pressed);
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

/// Drops the last character of a query, whole rather than a byte of it.
fn popQuery(query: *std.ArrayList(u8)) void {
    if (query.items.len == 0) return;
    var end = query.items.len - 1;
    while (end > 0 and query.items[end] & 0xC0 == 0x80) end -= 1;
    query.shrinkRetainingCapacity(end);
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

/// The single-line `/settings`, `/model` or `/login` command (or its
/// `./` form). Pasting a block that mentions one stays a prompt, and a
/// longer name that merely starts with one of these isn't claimed.
fn panelCommand(text: []const u8) ?enum { settings, model, login } {
    const trimmed = std.mem.trim(u8, text, " \t\n");
    if (std.mem.findScalar(u8, trimmed, '\n') != null) return null;
    const name = trimmed[0 .. std.mem.findAny(u8, trimmed, " \t") orelse trimmed.len];
    if (eql(name, "/settings") or eql(name, "./settings")) return .settings;
    if (eql(name, "/model") or eql(name, "./model")) return .model;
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
    try env.put("CINNAMON_CONFIG_DIR", try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}/config", .{tmp.sub_path}));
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
    // ← enters the providers, where ↓ moves; Enter steps back out.
    try Do.press(&o, .left);
    try Do.press(&o, .down);
    try testing.expectEqual(3, o.filtered.items.len);
    try Do.press(&o, .enter);
    try testing.expect(o.mode == .models and !o.in_sidebar);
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
    try env.put("CINNAMON_CONFIG_DIR", try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}/config", .{tmp.sub_path}));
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
    try std.testing.expect(std.mem.find(u8, out.written(), "Search: type a setting") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "/model picks models and roles") != null);
    for ([_][]const u8{ "base-url", "protocol", "trace", "Model roles" }) |gone|
        try std.testing.expect(std.mem.find(u8, out.written(), gone) == null);
    _ = try overlay.draw(&canvas, .{ .cols = 40, .rows = 6 });
    try std.testing.expectEqual(@as(usize, 6), canvas.rows);

    const key = struct {
        fn press(code: tui.Code) tui.Event {
            return .{ .key = .{ .code = code } };
        }
    }.press;
    // Christmas has an Auto / On / Off picker; choosing Off sticks.
    try overlay.openText("/settings christmas");
    try std.testing.expect(overlay.mode == .christmas and saved.christmas == .auto);
    try overlay.handle(key(.up));
    try overlay.handle(key(.enter));
    try saved.load();
    try std.testing.expect(saved.christmas == .off and overlay.christmas_changed);
    try overlay.openText("/settings");
    // The classifier row sits last and toggles the running session too.
    try overlay.handle(key(.up));
    try overlay.handle(key(.enter));
    try std.testing.expect(overlay.mode == .browse and !saved.classifyEnabled());
    try overlay.handle(key(.enter));
    try std.testing.expect(saved.classifyEnabled());
    try overlay.openText("/settings");
    // The sandbox rows toggle in place, and so do notifications further up;
    // stats has its own page.
    try overlay.handle(key(.up));
    try overlay.handle(key(.up));
    try overlay.handle(key(.up));
    try overlay.handle(key(.enter));
    try std.testing.expect(overlay.mode == .browse and saved.sandbox_network == false and saved.sandbox == null);
    try overlay.handle(key(.up));
    try overlay.handle(key(.enter));
    try std.testing.expect(saved.sandbox == true);
    try overlay.handle(key(.enter));
    try std.testing.expect(saved.sandbox == false);
    try overlay.handle(key(.up));
    try overlay.handle(key(.enter));
    try std.testing.expect(overlay.mode == .browse and !saved.secretsHidden());
    try overlay.handle(key(.enter));
    try std.testing.expect(saved.secretsHidden());
    try overlay.handle(key(.up));
    try overlay.handle(key(.up));
    try overlay.handle(key(.up));
    try overlay.handle(key(.up));
    try overlay.handle(key(.enter));
    try std.testing.expect(overlay.mode == .browse and !saved.notifyEnabled() and saved.statsEnabled());
    try overlay.handle(key(.enter));
    try std.testing.expect(saved.notifyEnabled());
    // Token stats have their own page, with independent saved switches.
    try overlay.handle(key(.up));
    try overlay.handle(key(.enter));
    try std.testing.expect(overlay.mode == .stats);
    try overlay.handle(.{ .key = .{ .code = .character, .char = ' ' } });
    try std.testing.expect(!saved.statsEnabled());
    try overlay.handle(key(.down));
    try overlay.handle(key(.enter));
    try std.testing.expect(!saved.statsDisplay().input and saved.statsDisplay().output);
    try overlay.handle(key(.up));
    try overlay.handle(key(.enter));
    try std.testing.expect(saved.statsEnabled() and !saved.statsDisplay().input and saved.trace == false);
    // Default's mode steps through what this endpoint accepts, from
    // the roles behind /model rather than a settings row.
    try overlay.openText("/model roles");
    try std.testing.expect(overlay.home == .model and overlay.mode == .roles);
    try overlay.handle(key(.enter));
    try overlay.handle(key(.down));
    // Thinking sits between the model and its mode, and Enter cycles it.
    try overlay.handle(key(.enter));
    try std.testing.expectEqual(thinking.Level.off, saved.thinking.?);
    try overlay.handle(key(.down));
    try overlay.handle(key(.enter));
    try std.testing.expect(saved.mode.? == .standard);
    for (0..3) |_| try overlay.handle(key(.enter));
    try std.testing.expect(saved.mode.? == .none);
    try overlay.handle(key(.escape));
    try overlay.handle(key(.escape));
    try std.testing.expect(!overlay.open);
    overlay.no_open = true;
    try overlay.openText("/settings");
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
    try std.testing.expect(std.mem.find(u8, out.written(), "console.groq.com/keys") != null);
    // Agent setup explains why it's unavailable without a browser or sign-in.
    try std.testing.expect(std.mem.find(u8, out.written(), "browser extension") != null);
    try overlay.handle(.{ .key = .{ .code = .character, .char = 'a', .ctrl = true } });
    try std.testing.expect(overlay.mode == .key and overlay.status_bad and overlay.pending_prompt == null);
    // When signed out, explain that too.
    overlay.signed_out = true;
    _ = try overlay.draw(&canvas, .{ .cols = 80, .rows = 24 });
    out.clearRetainingCapacity();
    try canvas.write(&out.writer);
    try std.testing.expect(std.mem.find(u8, out.written(), "signed-in provider") != null);
    overlay.signed_out = false;
    // When available, Ctrl-A queues the setup prompt and closes the overlay.
    overlay.browser_ok = true;
    try overlay.handle(.{ .key = .{ .code = .character, .char = 'a', .ctrl = true } });
    try std.testing.expect(!overlay.open and overlay.pending_prompt != null);
    const setup_prompt = overlay.takePendingPrompt().?;
    defer std.testing.allocator.free(setup_prompt);
    try std.testing.expect(std.mem.find(u8, setup_prompt, "m.browser capture-key groq") != null);
    try std.testing.expect(std.mem.find(u8, setup_prompt, "https://console.groq.com/keys") != null);
    try overlay.openText("/login");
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

test "settings mouse selects only visible rows without opening or saving" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var env = std.process.Environ.Map.init(alloc);
    try env.put("CINNAMON_CONFIG_DIR", try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}/config", .{tmp.sub_path}));
    var saved = try Settings.init(alloc, t.io, &env);
    var o: Overlay = .{ .gpa = t.allocator, .saved = &saved, .open = true };
    defer o.deinit();
    var canvas = tui.Canvas.init(t.allocator);
    defer canvas.deinit();
    const press = struct {
        fn send(over: *Overlay, button: tui.Mouse.Button, row: usize) !void {
            try over.handle(.{ .mouse = .{ .button = button, .action = .press, .col = 5, .row = row } });
        }
    }.send;
    const size: tui.Size = .{ .cols = 40, .rows = 24 };
    _ = try o.draw(&canvas, size);
    try press(&o, .left, 9); // Notifications would toggle immediately on Enter.
    try press(&o, .wheel_down, 3); // Search
    try o.handle(.{ .mouse = .{ .button = .left, .action = .press, .col = 37, .row = 4 } });
    try o.handle(.{ .mouse = .{ .button = .left, .action = .release, .col = 5, .row = 4 } });
    try t.expect(o.selected == 5 and o.mode == .browse and saved.notify == null);
    try press(&o, .wheel_up, 4);
    try t.expectEqual(4, o.selected);
    try o.handle(.{ .paste = "nothing matches" });
    try press(&o, .left, 7);
    try t.expectEqual(0, o.selected);

    o.mode = .stats;
    o.stats_index = 4;
    _ = try o.draw(&canvas, .{ .cols = 40, .rows = 5 });
    try press(&o, .left, 1);
    try t.expectEqual(3, o.stats_index);
    _ = try o.draw(&canvas, size);
    try press(&o, .left, 3);
    try t.expect(o.stats_index == 0 and saved.stats == null);
    o.beginIsolation();
    _ = try o.draw(&canvas, size);
    try press(&o, .left, 4);
    try t.expect(o.isolation_index == 1 and o.mode == .isolation and saved.isolation == null);
    o.beginChristmas();
    _ = try o.draw(&canvas, size);
    try press(&o, .left, 4);
    try press(&o, .left, 6); // Blank row
    try t.expect(o.christmas_index == 1 and !o.christmas_changed and saved.christmas == .auto);
    _ = try o.draw(&canvas, .{ .cols = 10, .rows = 2 });
    try press(&o, .left, 3);
    try t.expectEqual(1, o.christmas_index);

    o.mode = .providers;
    _ = try o.draw(&canvas, size);
    try press(&o, .left, 5); // Under the search row
    try t.expect(o.provider == 1 and o.mode == .providers);
    o.mode = .models;
    o.picking_role = true;
    o.draft = o.defaultRole();
    try o.installModels("groq/a\ngroq/b\nxai/c");
    _ = try o.draw(&canvas, size);
    try press(&o, .left, 9); // Second provider heading
    try t.expect(!o.touched);
    try press(&o, .left, 10);
    try t.expect(o.touched and o.model_index == 2 and !o.picked and !o.changed);
    try press(&o, .wheel_up, 7);
    try t.expectEqual(1, o.model_index);
}

test "model radar fits beside horizontal tabs and stacks in tall narrow panes" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var env = std.process.Environ.Map.init(alloc);
    var saved = try Settings.init(alloc, t.io, &env);
    var o: Overlay = .{ .gpa = t.allocator, .saved = &saved, .picking_role = true, .mode = .models, .open = true };
    defer o.deinit();
    o.draft = o.defaultRole();
    const snapshot = @embedFile("model_radar.tsv");
    const slug = snapshot[0..std.mem.findScalar(u8, snapshot, '\t').?];
    try o.installModels(try std.fmt.allocPrint(alloc, "claude/{s}\ngroq/unranked\n", .{slug}));
    var canvas = tui.Canvas.init(t.allocator);
    defer canvas.deinit();
    for ([_]tui.Size{ .{ .cols = 60, .rows = 64 }, .{ .cols = 60, .rows = 22 }, .{ .cols = 50, .rows = 40 }, .{ .cols = 70, .rows = 24 }, .{ .cols = 80, .rows = 24 } }) |size| {
        for (0..2) |index| {
            o.model_index = index;
            _ = try o.draw(&canvas, size);
            var out: std.Io.Writer.Allocating = .init(alloc);
            try canvas.write(&out.writer);
            try t.expectEqual(index == 0, std.mem.find(u8, out.written(), "Artificial Analysis") != null);
        }
    }
}

test "A catalog still loading keeps the filter and a moved cursor" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var env = std.process.Environ.Map.init(alloc);
    try env.put("CINNAMON_CONFIG_DIR", try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}/config", .{tmp.sub_path}));
    var saved = try Settings.init(alloc, testing.io, &env);
    var o: Overlay = .{ .gpa = testing.allocator, .saved = &saved, .picking_role = true, .mode = .models, .open = true };
    defer o.deinit();
    o.draft = o.defaultRole();

    // Half a line waits for the rest of it.
    try o.mergeModels("groq\tg-1\ngroq\tg-2\nclaude\top", false);
    try testing.expectEqual(2, o.models.items.len);
    try o.handle(.{ .key = .{ .code = .down } });
    // An earlier provider arriving doesn't move the row under the cursor.
    try o.mergeModels("groq\tg-1\ngroq\tg-2\nclaude\topus\n", false);
    try testing.expectEqualStrings("claude/opus", o.models.items[0]);
    try testing.expectEqualStrings("groq/g-2", o.models.items[o.filtered.items[o.model_index]]);
    try o.handle(.{ .paste = "g-" });
    try o.mergeModels("groq\tg-1\ngroq\tg-2\nclaude\topus\nxai\tg-3\n", true);
    try testing.expectEqualStrings("g-", o.filter.items);
    try testing.expectEqual(3, o.filtered.items.len);
}

test "Default is the first model role, and its picker spans providers without auto" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var env = std.process.Environ.Map.init(alloc);
    try env.put("CINNAMON_CONFIG_DIR", try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}/config", .{tmp.sub_path}));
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

    // Settings has no model row at all now, and says where they went.
    try o.openText("/settings");
    try testing.expectEqual(14, browse_rows.len);
    for (browse_rows) |row| try testing.expect(!eql(row.name, "Model") and !eql(row.name, "Mode") and !eql(row.name, "Model roles"));
    try Do.shows(&o, &canvas, alloc, "/model picks models and roles");
    try o.openText("/model roles");
    try testing.expect(o.mode == .roles and o.role_index == 0);
    try Do.shows(&o, &canvas, alloc, "custom/mock-1");
    try Do.shows(&o, &canvas, alloc, "what cinnamon starts on");

    // Default edits only what belongs to it: the concrete model, its
    // thinking and its inference mode. Delegation text and removal
    // don't apply.
    try Do.press(&o, .enter);
    try testing.expectEqualStrings("default", o.draft.name);
    try Do.press(&o, .end);
    try testing.expectEqual(2, o.role_row);
    try Do.press(&o, .enter);
    try testing.expect(saved.mode.? == .standard);
    try Do.press(&o, .home);

    // The same picker as the other roles, apart from auto. A model cinnamon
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
    try testing.expect(saved.mode.? == .standard);

    // Choosing across providers moves the whole saved selection, exactly
    // as signing in does, rather than sending a new provider the old
    // endpoint or a mode chosen for another model.
    o.mode = .models;
    o.wanted_model = "custom/mock-2";
    // The strip under the list is the highlighted model's own set, with
    // what its catalog published winning over the table, and Shift-Tab
    // cycles a level that Enter saves beside the model.
    try o.installModels("groq/g-2\tlow,high,max\ncustom/mock-2\ncustom/mock-1\nnvidia/z-ai/glm-5\n");
    try o.handle(.{ .paste = "groq g-2" });
    try Do.shows(&o, &canvas, alloc, "Thinking");
    try Do.shows(&o, &canvas, alloc, "from its catalog");
    for (0..3) |_| try o.handle(.{ .key = .{ .code = .tab, .shift = true } });
    try testing.expectEqual(thinking.Level.max, o.picked_thinking.?);
    try Do.press(&o, .enter);
    try testing.expectEqual(thinking.Level.max, saved.thinking.?);
    try testing.expectEqual(@as(usize, 3), saved.thinking_levels.?.len);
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

test "Typing searches settings, while /model owns the grouped picker and roles" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var env = std.process.Environ.Map.init(alloc);
    try env.put("CINNAMON_CONFIG_DIR", try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}/config", .{tmp.sub_path}));
    var saved = try Settings.init(alloc, testing.io, &env);
    _ = try saved.setText(.base_url, "https://example.com/v1");
    _ = try saved.setText(.model, "mock-1");
    _ = try saved.setText(.theme, "dracula");
    try saved.setRole(.{ .name = "task", .model = "g-2", .provider = "groq" });
    var o: Overlay = .{ .gpa = testing.allocator, .saved = &saved, .active_label = "anthropic/claude-opus-5-6" };
    defer o.deinit();
    defer theme.use(null);
    var canvas = tui.Canvas.init(testing.allocator);
    defer canvas.deinit();
    const Do = struct {
        fn press(over: *Overlay, code: tui.Code) !void {
            try over.handle(.{ .key = .{ .code = code } });
        }
        fn typed(over: *Overlay, text: []const u8) !void {
            for (text) |c| try over.handle(.{ .key = .{ .code = .character, .char = c } });
        }
        fn shown(over: *Overlay, c: *tui.Canvas, a: Allocator) ![]const u8 {
            _ = try over.draw(c, .{ .cols = 90, .rows = 24 });
            var out: std.Io.Writer.Allocating = .init(a);
            try c.write(&out.writer);
            return out.written();
        }
        fn matches(over: *Overlay, query: []const u8) ![]usize {
            over.browse_filter.clearRetainingCapacity();
            try over.browse_filter.appendSlice(over.gpa, query);
            over.selected = 0;
            var buf: [browse_rows.len]usize = undefined;
            return over.saved.arena.dupe(usize, over.browseMatches(&buf));
        }
    };

    try testing.expect(panelCommand("/model") == .model);
    try testing.expect(panelCommand(" ./model roles ") == .model);
    try testing.expect(panelCommand("/model\nplease") == null);
    try testing.expect(panelCommand("/models") == null);
    try testing.expect(panelCommand("./model-review") == null);

    // Names, kept words and the values on the rows all answer a query.
    try o.openText("/settings");
    const height = blk: {
        _ = try Do.shown(&o, &canvas, alloc);
        break :blk canvas.rows;
    };
    try testing.expectEqualSlices(usize, &.{0}, try Do.matches(&o, "provider"));
    try testing.expectEqualSlices(usize, &.{0}, try Do.matches(&o, "api key"));
    try testing.expectEqualSlices(usize, &.{1}, try Do.matches(&o, "decider"));
    try testing.expectEqualSlices(usize, &.{1}, try Do.matches(&o, "model"));
    try testing.expectEqualSlices(usize, &.{2}, try Do.matches(&o, "theme"));
    try testing.expectEqualSlices(usize, &.{2}, try Do.matches(&o, "colours"));
    try testing.expectEqualSlices(usize, &.{2}, try Do.matches(&o, "dracula"));
    try testing.expectEqualSlices(usize, &.{3}, try Do.matches(&o, "subagent vfs"));
    try testing.expectEqualSlices(usize, &.{4}, try Do.matches(&o, "token"));
    try testing.expectEqualSlices(usize, &.{ 0, 1, 4 }, try Do.matches(&o, "in"));
    try testing.expectEqualSlices(usize, &.{5}, try Do.matches(&o, "notify"));
    try testing.expectEqualSlices(usize, &.{6}, try Do.matches(&o, "snowball"));
    try testing.expectEqualSlices(usize, &.{ 10, 11 }, try Do.matches(&o, "sandbox"));
    try testing.expectEqualSlices(usize, &.{11}, try Do.matches(&o, "network"));
    try testing.expectEqualSlices(usize, &.{12}, try Do.matches(&o, "agy approval"));
    try testing.expectEqualSlices(usize, &.{13}, try Do.matches(&o, "classify"));
    try testing.expectEqualSlices(usize, &.{}, try Do.matches(&o, "roles"));
    const no_match = try Do.shown(&o, &canvas, alloc);
    try testing.expect(std.mem.find(u8, no_match, "Nothing here matches that · /model picks") != null);
    try testing.expectEqual(height, canvas.rows);
    try Do.press(&o, .enter);
    try Do.press(&o, .down);
    try testing.expect(o.open and o.mode == .browse);

    // Letters are query text, not the old browse shortcuts. Esc clears
    // the query before it closes anything.
    try Do.press(&o, .escape);
    try testing.expect(o.open and o.browse_filter.items.len == 0);
    try Do.typed(&o, "jq k");
    try testing.expectEqualStrings("jq k", o.browse_filter.items);
    try testing.expect(o.open);
    try Do.press(&o, .backspace);
    try testing.expectEqualStrings("jq ", o.browse_filter.items);
    try o.handle(.{ .key = .{ .code = .character, .char = 'u', .ctrl = true } });
    try testing.expectEqual(@as(usize, 0), o.browse_filter.items.len);

    // Movement and Enter act on the matches, not the full rows: the
    // third match for "in" is token stats, which isn't row two.
    try Do.typed(&o, "in");
    try Do.press(&o, .tab);
    try testing.expectEqual(@as(usize, 1), o.selected);
    try Do.press(&o, .down);
    try testing.expectEqual(@as(usize, 2), o.selected);
    _ = try Do.shown(&o, &canvas, alloc);
    try testing.expectEqual(height, canvas.rows);
    try Do.press(&o, .enter);
    try testing.expect(o.mode == .stats);
    try Do.press(&o, .enter);
    try testing.expect(!saved.statsEnabled());
    try Do.press(&o, .escape);
    try Do.press(&o, .escape);
    try testing.expect(o.open and o.browse_filter.items.len == 0);
    try Do.press(&o, .escape);
    try testing.expect(!o.open);

    // Searching and the direct shortcut share the same picker. Esc
    // leaves the file alone, while Enter saves the highlighted mode.
    try o.openText("/settings");
    try Do.typed(&o, "isolation");
    try Do.press(&o, .enter);
    try testing.expect(o.mode == .isolation and o.isolation_index == 0);
    try Do.press(&o, .end);
    _ = try o.draw(&canvas, .{ .cols = 14, .rows = 5 });
    _ = try o.draw(&canvas, .{ .cols = 34, .rows = 9 });
    const choices = try Do.shown(&o, &canvas, alloc);
    for (isolation_modes) |mode| try testing.expect(std.mem.find(u8, choices, @tagName(mode)) != null);
    try testing.expect(std.mem.find(u8, choices, "Writes directly to your files") != null);
    try Do.press(&o, .escape);
    try testing.expect(o.mode == .browse and saved.isolation == null);
    try Do.press(&o, .enter);
    try Do.press(&o, .down);
    try Do.press(&o, .enter);
    try testing.expect(o.mode == .browse and saved.isolation == .worktree);
    try o.openText("/settings isolation");
    try testing.expect(o.mode == .isolation and isolation_modes[o.isolation_index] == .worktree);
    try Do.press(&o, .home);
    try Do.press(&o, .enter);
    try testing.expect((saved.isolation orelse .auto) == .auto);
    try Do.press(&o, .escape);

    try o.openText("/settings");
    try Do.typed(&o, "skill");
    try Do.press(&o, .enter);
    try testing.expect(o.mode == .skills and o.skills_index == 0);
    _ = try o.draw(&canvas, .{ .cols = 14, .rows = 5 });
    const listed = try Do.shown(&o, &canvas, alloc);
    for (skills_choices) |choice| try testing.expect(std.mem.find(u8, listed, @tagName(choice)) != null);
    try Do.press(&o, .down);
    try Do.press(&o, .enter);
    try testing.expect(o.mode == .browse and saved.skills == .all);
    try o.openText("./settings skills");
    try testing.expect(o.mode == .skills and skills_choices[o.skills_index] == .all);
    try Do.press(&o, .home);
    try Do.press(&o, .enter);
    try testing.expect(saved.skillsChoice() == .project);
    try Do.press(&o, .escape);

    try o.openText("./settings");
    try Do.typed(&o, "context");
    try Do.press(&o, .enter);
    try testing.expect(o.mode == .compaction and o.compaction_index == 0);
    const methods = try Do.shown(&o, &canvas, alloc);
    for (compaction_modes) |method| try testing.expect(std.mem.find(u8, methods, @tagName(method)) != null);
    try Do.press(&o, .end);
    try Do.press(&o, .enter);
    try testing.expect(o.mode == .browse and saved.compaction == .off);
    try o.openText("./settings compaction");
    try testing.expect(o.mode == .compaction and compaction_modes[o.compaction_index] == .off);
    try Do.press(&o, .home);
    try Do.press(&o, .escape);
    try testing.expect(saved.compaction == .off);
    try Do.press(&o, .escape);

    // The picker as /model opens it: default first, every provider
    // under its own heading, and the exact session model in the
    // subtitle even though a flag put it elsewhere. Installing the
    // catalog directly keeps a unit test from spawning itself.
    o.home = .model;
    o.open = true;
    o.mode = .models;
    o.models_return = null;
    o.roles_return = null;
    o.picking_role = true;
    o.role_index = 0;
    o.draft = o.defaultRole();
    o.target_base = saved.base_url;
    o.wanted_model = "custom/mock-1";
    try o.installModels("custom/mock-1\ncustom/mock-2\ngroq/g-2\nanthropic/claude-opus-5-6\n");
    const picker = try Do.shown(&o, &canvas, alloc);
    for ([_][]const u8{ "Model", "session anthropic/claude-opus-5-6 · default custom/mock-1", "Custom endpoint", "Groq", "Anthropic API", "All", "Tab roles" }) |wanted|
        try testing.expect(std.mem.find(u8, picker, wanted) != null);
    // Headings carry the provider, so rows under them don't repeat it.
    try testing.expect(std.mem.find(u8, picker, "groq/g-2") == null);
    try testing.expectEqual(@as(usize, 4), o.tabs.items.len);
    try Do.press(&o, .left);
    try Do.press(&o, .down);
    try testing.expectEqual(@as(usize, 1), o.tab);
    try testing.expectEqual(@as(usize, 2), o.filtered.items.len);
    try Do.press(&o, .up);
    try Do.press(&o, .right);
    try o.handle(.{ .paste = "opus anthropic" });
    try testing.expectEqual(@as(usize, 1), o.filtered.items.len);

    // Tab reaches the roles without losing the picker, and going into
    // a role leaves that picker behind for good.
    try Do.press(&o, .tab);
    try testing.expect(o.mode == .roles and o.roles_return == .models);
    try Do.press(&o, .tab);
    try testing.expect(o.mode == .models);
    try testing.expectEqualStrings("opus anthropic", o.filter.items);
    // Choosing lands on the role, and Esc from its list must close
    // rather than resurrect the picker Tab came from.
    try Do.press(&o, .enter);
    try testing.expect(o.mode == .role and o.roles_return == null);
    try Do.press(&o, .escape);
    try Do.press(&o, .down);
    try Do.press(&o, .enter);
    try testing.expect(o.mode == .role and o.roles_return == null);
    try Do.press(&o, .escape);
    try Do.press(&o, .escape);
    try testing.expect(!o.open);

    // Direct addresses, the old one included, and a name that isn't a
    // role lands on the list rather than an empty picker.
    try o.openText("./model roles");
    try testing.expect(o.home == .model and o.mode == .roles and o.roles_return == null);
    try o.openText("/settings roles");
    try testing.expect(o.home == .model and o.mode == .roles);
    try o.openText("/model nobody");
    try testing.expect(o.mode == .roles and o.status_bad);
    try o.openText("/model roles extra");
    try testing.expect(o.mode == .roles and o.status_bad);

    // With nowhere to fetch a catalog from, /model starts at the
    // sign-in that leads to one.
    _ = try saved.unset(.base_url);
    _ = try saved.unset(.provider);
    if (o.store) |*store| store.default_provider = null;
    try o.openText("/model");
    try testing.expect(o.home == .model and o.mode == .providers and o.signing_in);

    // Typing searches the providers. An l is a letter here, not a sign-in.
    const Type = struct {
        fn text(over: *Overlay, letters: []const u8) !void {
            for (letters) |c| try over.handle(.{ .key = .{ .code = .character, .char = c } });
        }
        fn id(over: *Overlay) []const u8 {
            return auth.catalog[over.provider].id;
        }
    };
    for ([_][2][]const u8{ .{ "antigravity", "antigravity" }, .{ "agy", "antigravity" }, .{ "google", "google" }, .{ "google plan", "antigravity" }, .{ "claude", "claude" }, .{ "llama", "llamacpp" } }) |case| {
        try Type.text(&o, case[0]);
        try testing.expect(o.mode == .providers);
        try testing.expectEqualStrings(case[1], Type.id(&o));
        _ = try o.draw(&canvas, .{ .cols = 90, .rows = 24 });
        try o.handle(.{ .key = .{ .code = .escape } });
        try testing.expect(o.open and o.provider_filter.items.len == 0);
    }
    // Moving stays inside what was found, and nothing found chooses nothing.
    try Type.text(&o, "stepfun");
    try o.handle(.{ .key = .{ .code = .down } });
    try testing.expectEqualStrings("stepfun-plan", Type.id(&o));
    try o.handle(.{ .key = .{ .code = .down } });
    try testing.expectEqualStrings("stepfun", Type.id(&o));
    try Type.text(&o, "zzz");
    _ = try o.draw(&canvas, .{ .cols = 90, .rows = 24 });
    try o.handle(.{ .key = .{ .code = .enter } });
    try testing.expect(o.mode == .providers);
    // A pasted key isn't put on screen.
    try o.handle(.{ .key = .{ .code = .escape } });
    try o.handle(.{ .paste = "sk-secret" });
    try testing.expectEqual(0, o.provider_filter.items.len);

    // Searching the models for a provider that isn't signed in says so.
    o.mode = .models;
    o.picking_role = true;
    o.draft = o.defaultRole();
    try o.installModels("groq/g-1\n");
    try Type.text(&o, "antigrav");
    try testing.expectEqualStrings("antigravity", o.unsignedMatch().?.id);
    _ = try o.draw(&canvas, .{ .cols = 90, .rows = 24 });
    try Type.text(&o, "zzz");
    try testing.expect(o.unsignedMatch() == null);
}

test "Themes preview for real, Esc puts the saved one back, and Enter keeps one" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var env = std.process.Environ.Map.init(alloc);
    try env.put("CINNAMON_CONFIG_DIR", try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}/config", .{tmp.sub_path}));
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
