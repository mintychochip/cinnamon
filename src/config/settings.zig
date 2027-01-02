//! User defaults in `settings.json`, shared by startup, `cin settings`,
//! and `/settings`. Credentials deliberately stay in `auth.json`.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const decide = @import("../tools/decide.zig");
const auth = @import("../provider/auth.zig");
const config_file = @import("config.zig");
const modes = @import("../provider/modes.zig");
const AgyApproval = @import("../provider/antigravity.zig").Approval;
const thinking = @import("../provider/thinking.zig");
const rules = @import("../agent/rules.zig");
const themes = @import("../ui/theme.zig");
const season = @import("season.zig");
const spending = @import("../core/spending.zig");
const max_file_bytes = 1024 * 1024;
pub const max_role_name = 32;
pub const max_role_description = 200;
pub const max_role_prompt = 16 * 1024;

pub const Christmas = enum { auto, on, off };

pub const Compaction = enum { auto, shake, compact, handoff, off };
pub const Isolation = enum { auto, worktree, vfs, snapshot, shared };
/// Which agent skills the system prompt lists. Personal ones aren't on by
/// default: every description costs tokens in each request.
pub const Skills = enum { project, all, off };

pub const StatsDisplay = struct {
    enabled: bool = true,
    input: bool = true,
    output: bool = true,
    rate: bool = true,
    headers: bool = true,
    footer: bool = true,
    context: bool = true,

    const Option = enum { input, output, rate, headers, footer, context };
};

pub const Key = enum {
    compaction,
    isolation,
    /// What Antigravity's own client may do without asking.
    agy_approval,
    skills,
    provider,
    model,
    base_url,
    protocol,
    /// Inference mode, saved for the current provider or endpoint.
    mode,
    /// How hard the saved model reasons, in the levels it offers.
    thinking,
    trace,
    /// Whether commands can write outside the project, and use the network.
    sandbox,
    sandbox_network,
    /// Master switch for interactive usage displays.
    stats,
    stats_input,
    stats_output,
    stats_rate,
    stats_headers,
    stats_footer,
    stats_context,
    /// Desktop notifications when the user is away. Interactive only.
    notify,
    /// Swap keys in the composer for markers. Interactive only.
    secrets,
    /// The decision model behind `m.decide`.
    decider,
    /// A predefined colour scheme for the chat. Interactive only.
    theme,
    /// Snow and a festive greeting, on in December unless overridden.
    christmas,
    /// The pixel person above the composer. Interactive only.
    pet,
    /// Caps for -p, --json and goals; see core/spending.zig.
    limit_tokens,
    limit_cost,
    /// A second request when the first hasn't produced a token in time.
    hedge,
    /// The role whose model that second request goes to.
    hedge_role,
    /// How long the first request gets alone.
    hedge_after,
    /// Separate headless `--serve` loop that classifies `execute` calls.
    classify,
    /// Optional provider override for tool classification.
    classify_provider,
    /// Optional model override for tool classification.
    classify_model,

    pub fn parse(text: []const u8) ?Key {
        if (std.mem.eql(u8, text, "base-url")) return .base_url;
        if (std.mem.eql(u8, text, "sandbox-network")) return .sandbox_network;
        if (std.mem.eql(u8, text, "agy-approval")) return .agy_approval;
        if (std.mem.eql(u8, text, "limit-tokens")) return .limit_tokens;
        if (std.mem.eql(u8, text, "limit-cost")) return .limit_cost;
        if (std.mem.eql(u8, text, "hedge-role")) return .hedge_role;
        if (std.mem.eql(u8, text, "hedge-after")) return .hedge_after;
        if (std.mem.eql(u8, text, "classify-provider")) return .classify_provider;
        if (std.mem.eql(u8, text, "classify-model")) return .classify_model;
        inline for (stats_option_keys) |key| {
            if (std.mem.eql(u8, text, key.name())) return key;
        }
        return std.meta.stringToEnum(Key, text);
    }

    pub fn name(key: Key) []const u8 {
        return switch (key) {
            .base_url => "base-url",
            .sandbox_network => "sandbox-network",
            .agy_approval => "agy-approval",
            .limit_tokens => "limit-tokens",
            .limit_cost => "limit-cost",
            .hedge_role => "hedge-role",
            .hedge_after => "hedge-after",
            .classify_provider => "classify-provider",
            .classify_model => "classify-model",
            .stats_input => "stats-input",
            .stats_output => "stats-output",
            .stats_rate => "stats-rate",
            .stats_headers => "stats-headers",
            .stats_footer => "stats-footer",
            .stats_context => "stats-context",
            else => @tagName(key),
        };
    }

    fn statsOption(key: Key) ?StatsDisplay.Option {
        return switch (key) {
            .stats_input => .input,
            .stats_output => .output,
            .stats_rate => .rate,
            .stats_headers => .headers,
            .stats_footer => .footer,
            .stats_context => .context,
            else => null,
        };
    }
};

const stats_option_keys = [_]Key{ .stats_input, .stats_output, .stats_rate, .stats_headers, .stats_footer, .stats_context };
pub const keys = [_]Key{ .provider, .model, .base_url, .protocol, .mode, .thinking, .trace, .stats } ++ stats_option_keys ++ [_]Key{ .notify, .secrets, .sandbox, .sandbox_network, .isolation, .agy_approval, .skills, .compaction, .decider, .theme, .christmas, .pet, .limit_tokens, .limit_cost, .hedge, .hedge_role, .hedge_after, .classify, .classify_provider, .classify_model };

const Value = union(enum) {
    text: []const u8,
    protocol: auth.Protocol,
    mode: modes.Mode,
    thinking: thinking.Level,
    trace: bool,
    sandbox: bool,
    stats: bool,
    compaction: Compaction,
    isolation: Isolation,
    agy_approval: AgyApproval,
    skills: Skills,
    notify: bool,
    secrets: bool,
    christmas: Christmas,
    pet: bool,
    hedge: bool,
    classify: bool,

    fn display(value: Value) []const u8 {
        return switch (value) {
            .text => |text| text,
            .protocol => |protocol| @tagName(protocol),
            .mode => |mode| mode.name(),
            .compaction => |mode| @tagName(mode),
            .isolation => |mode| @tagName(mode),
            .agy_approval => |choice| @tagName(choice),
            .skills => |choice| @tagName(choice),
            .thinking => |level| @tagName(level),
            .christmas => |choice| @tagName(choice),
            .trace, .sandbox, .stats, .notify, .secrets, .pet, .hedge, .classify => |on| if (on) "on" else "off",
        };
    }
};

/// The role sairen starts in. It isn't stored with the other roles: the
/// saved provider or endpoint, model, mode and thinking are default.
pub const default_role = "default";

/// A named model for one kind of delegated work, picked with
/// `m.agent --role`. Without a provider it runs on the parent's endpoint.
pub const Role = struct {
    name: []const u8,
    model: []const u8,
    provider: ?[]const u8 = null,
    mode: ?modes.Mode = null,
    thinking: ?thinking.Level = null,
    /// Levels its provider published for its model when it was picked.
    thinking_levels: ?[]const thinking.Level = null,
    /// Tells the parent model when to pick this role.
    description: ?[]const u8 = null,
    /// Instructions added to the subagent's own system prompt.
    prompt: ?[]const u8 = null,
    /// Ships with sairen and isn't in the settings file.
    builtin: bool = false,

    /// No model of its own: `pick.zig` chooses one when it's launched.
    pub fn auto(role: Role) bool {
        return eql(role.model, "auto");
    }
};

/// Roles everyone starts with. Saving a role under the same name replaces
/// one, and a null in the settings file turns it off.
const builtin_roles = [_]Role{
    .{
        .name = "task",
        .model = "auto",
        .builtin = true,
        .description = "small, well-specified edits and chores where speed matters",
        .prompt = "Do exactly the task you were given, with the smallest change that completes it. Match the code around it. Don't refactor, rename or add features on the side. Run the quickest check that would catch a mistake. If the task turns out to be larger or less clear than described, stop and say what you found.",
    },
    .{
        .name = "designer",
        .model = "auto",
        .builtin = true,
        .description = "building and polishing user interfaces: layout, styling, wording and accessibility",
        .prompt = "You design and build user interfaces. Read the project's existing components, styles and tokens first and work within them. Get hierarchy, spacing and alignment right before adding decoration. Cover the empty, loading, error, narrow and long-content states, keyboard use, focus and contrast. Write short, concrete interface text. Look at the rendered result when you can, and say plainly when you couldn't.",
    },
    .{
        .name = "review",
        .model = "auto",
        .builtin = true,
        .description = "in-depth review of code or a diff for real bugs, without changing files",
        .prompt = "Review for bugs that would really happen: wrong results, crashes, data loss, races, security holes and broken error handling. Correctness matters more than speed. Read the callers and check each suspicion against the code before reporting it. Don't change any files. List findings most serious first, each with file, line, what triggers it and what goes wrong. Leave out style, and say so if you find nothing.",
    },
    .{
        .name = "scout",
        .model = "auto",
        .builtin = true,
        .description = "finding where and how something works in the codebase, without changing files",
        .prompt = "Find the answer in the code quickly and report it. Search broadly, then read only what matters. Don't change any files. Give the answer first, then the files and lines that show it, and say what you couldn't confirm.",
    },
};

fn builtinRole(name: []const u8) ?Role {
    for (builtin_roles) |role| if (eql(role.name, name)) return role;
    return null;
}

pub const Effective = struct {
    value: ?[]const u8 = null,
    source: []const u8,
};

pub const Settings = struct {
    arena: Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    path: []const u8,
    provider: ?[]const u8 = null,
    model: ?[]const u8 = null,
    base_url: ?[]const u8 = null,
    protocol: ?auth.Protocol = null,
    mode: ?modes.Mode = null,
    thinking: ?thinking.Level = null,
    /// Not a key of its own: what the provider published for the saved
    /// model, kept so a level newer than the table still launches.
    thinking_levels: ?[]const thinking.Level = null,
    trace: ?bool = null,
    sandbox: ?bool = null,
    sandbox_network: ?bool = null,
    stats: ?bool = null,
    stats_options: std.EnumArray(StatsDisplay.Option, ?bool) = .initFill(null),
    compaction: ?Compaction = null,
    isolation: ?Isolation = null,
    agy_approval: ?AgyApproval = null,
    skills: ?Skills = null,
    notify: ?bool = null,
    secrets: ?bool = null,
    decider: ?[]const u8 = null,
    theme: ?[]const u8 = null,
    christmas: Christmas = .auto,
    pet: ?bool = null,
    /// As typed, once they've been checked.
    limit_tokens: ?[]const u8 = null,
    limit_cost: ?[]const u8 = null,
    hedge: ?bool = null,
    hedge_role: ?[]const u8 = null,
    hedge_after: ?[]const u8 = null,
    classify: ?bool = null,
    classify_provider: ?[]const u8 = null,
    classify_model: ?[]const u8 = null,
    /// Keys this version doesn't know, kept intact across writes so a
    /// newer sairen's settings survive an older binary editing one value.
    extra: std.json.ObjectMap = .empty,
    /// Parsed from the `roles` object, whose raw form stays in `extra` so
    /// fields from another version survive a write.
    roles: std.ArrayList(Role) = .empty,
    message: []const u8 = "",

    pub fn init(arena: Allocator, io: Io, env: *const std.process.Environ.Map) !Settings {
        return .{
            .arena = arena,
            .io = io,
            .env = env,
            .path = try config_file.path(arena, env, "settings.json"),
        };
    }

    fn fail(s: *Settings, comptime fmt: []const u8, args: anytype) error{Settings} {
        s.message = std.fmt.allocPrint(s.arena, fmt, args) catch "settings failed";
        return error.Settings;
    }

    fn invalid(s: *Settings, comptime fmt: []const u8, args: anytype) error{Settings} {
        const detail = std.fmt.allocPrint(s.arena, fmt, args) catch "unreadable value";
        return s.fail("invalid settings in {s}: {s}. Fix or remove the file", .{ s.path, detail });
    }

    pub fn load(s: *Settings) !void {
        try s.loadFile();
        const raw = s.rawRoles();
        for (builtin_roles) |role| if (!raw.contains(role.name)) try s.roles.append(s.arena, role);
    }

    fn loadFile(s: *Settings) !void {
        s.provider = null;
        s.model = null;
        s.base_url = null;
        s.protocol = null;
        s.mode = null;
        s.thinking = null;
        s.thinking_levels = null;
        s.trace = null;
        s.sandbox = null;
        s.sandbox_network = null;
        s.stats = null;
        s.stats_options = .initFill(null);
        s.compaction = null;
        s.isolation = null;
        s.agy_approval = null;
        s.skills = null;
        s.notify = null;
        s.secrets = null;
        s.decider = null;
        s.theme = null;
        s.christmas = .auto;
        s.pet = null;
        s.limit_tokens = null;
        s.limit_cost = null;
        s.hedge = null;
        s.hedge_role = null;
        s.hedge_after = null;
        s.classify = null;
        s.classify_provider = null;
        s.classify_model = null;
        s.extra = .empty;
        s.roles = .empty;
        var theme_err: [256]u8 = undefined;
        _ = themes.loadCustom(s.arena, s.io, s.env, &theme_err);

        const text = Io.Dir.cwd().readFileAlloc(s.io, s.path, s.arena, .limited(max_file_bytes)) catch |err| switch (err) {
            error.FileNotFound => return,
            else => |e| return s.fail("can't read settings file {s}: {t}", .{ s.path, e }),
        };
        const root = std.json.parseFromSliceLeaky(std.json.Value, s.arena, text, .{}) catch
            return s.invalid("the file isn't valid JSON", .{});
        if (root != .object) return s.invalid("the top level must be a JSON object", .{});

        var seen: [keys.len]bool = @splat(false);
        var it = root.object.iterator();
        while (it.next()) |entry| {
            if (eql(entry.key_ptr.*, "thinking_levels")) {
                if (entry.value_ptr.* == .string) s.thinking_levels = try thinking.decode(s.arena, entry.value_ptr.*.string);
                continue;
            }
            const key = Key.parse(entry.key_ptr.*) orelse {
                try s.extra.put(s.arena, entry.key_ptr.*, entry.value_ptr.*);
                if (eql(entry.key_ptr.*, "roles")) try s.loadRoles(entry.value_ptr.*);
                continue;
            };
            if (seen[@backingInt(key)])
                return s.invalid("{s} is set more than once", .{key.name()});
            seen[@backingInt(key)] = true;
            const value = entry.value_ptr.*;
            if (value == .null) continue;
            if (key == .trace or key == .sandbox or key == .sandbox_network or key == .stats or key == .notify or key == .secrets or key == .pet or key == .hedge or key == .classify or key.statsOption() != null) {
                if (value != .bool) return s.invalid("{s} must be true or false", .{key.name()});
                s.assign(key, switchValue(key, value.bool));
                continue;
            }
            if (value != .string)
                return s.invalid("{s} must be a string", .{key.name()});
            const parsed = s.parseValue(key, value.string) catch
                return s.invalid("{s}", .{s.message});
            s.assign(key, parsed);
        }
        if (s.provider != null and s.base_url != null)
            return s.invalid("provider and base_url can't both be set; remove one", .{});
    }

    fn loadRoles(s: *Settings, value: std.json.Value) !void {
        if (value == .null) return;
        if (value != .object) return s.invalid("roles must be an object", .{});
        var it = value.object.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.* == .null) continue;
            // A default written before default was the selection itself.
            // Its raw entry survives writes, but it names no second role.
            if (eql(entry.key_ptr.*, default_role)) continue;
            const role = s.parseRole(entry.key_ptr.*, entry.value_ptr.*) catch
                return s.invalid("role \"{s}\": {s}", .{ shown(entry.key_ptr.*), s.message });
            try s.roles.append(s.arena, role);
        }
    }

    fn parseRole(s: *Settings, name: []const u8, value: std.json.Value) !Role {
        try s.checkRoleName(name);
        if (value != .object) return s.fail("must be an object with a model", .{});
        const object = value.object;
        var role: Role = .{
            .name = name,
            .model = (try s.parseValue(.model, try s.roleText(object, "model") orelse "auto")).text,
        };
        if (try s.roleText(object, "provider")) |text| role.provider = (try s.parseValue(.provider, text)).text;
        if (try s.roleText(object, "mode")) |text| role.mode = (try s.parseValue(.mode, text)).mode;
        if (try s.roleText(object, "thinking")) |text| role.thinking = (try s.parseValue(.thinking, text)).thinking;
        if (try s.roleText(object, "thinking_levels")) |text| role.thinking_levels = try thinking.decode(s.arena, text);
        if (try s.roleText(object, "description")) |text| {
            // It goes into the system prompt, so it stays one short line.
            if (!displayable(text) or text.len > max_role_description)
                return s.fail("the description must be one line of at most {d} bytes", .{max_role_description});
            role.description = text;
        }
        if (try s.roleText(object, "prompt")) |text| {
            if (!std.unicode.utf8ValidateSlice(text) or text.len > max_role_prompt or std.mem.trim(u8, text, " \t\r\n").len == 0)
                return s.fail("the prompt must be 1 byte to {d} KB of UTF-8 text", .{max_role_prompt / 1024});
            role.prompt = text;
        }
        if (role.auto()) {
            if (role.description == null and role.prompt == null)
                return s.fail("needs a model, or a description or prompt to choose one from", .{});
            if (role.mode != null) return s.fail("a mode needs a model of its own", .{});
            if (role.thinking != null) return s.fail("a thinking level needs a model of its own; use m.agent --thinking for one run", .{});
        }
        return role;
    }

    fn roleText(s: *Settings, object: std.json.ObjectMap, field: []const u8) !?[]const u8 {
        const value = object.get(field) orelse return null;
        return switch (value) {
            .null => null,
            .string => |text| text,
            else => s.fail("{s} must be a string", .{field}),
        };
    }

    pub fn checkRoleName(s: *Settings, name: []const u8) !void {
        const ok = name.len > 0 and name.len <= max_role_name and name[0] != '-' and for (name) |c| {
            if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') break false;
        } else true;
        if (!ok) return s.fail("a role name is 1 to {d} letters, digits, - or _", .{max_role_name});
    }

    pub fn findRole(s: *Settings, name: []const u8) !Role {
        for (s.roles.items) |role| if (eql(role.name, name)) return role;
        var names: std.ArrayList(u8) = .empty;
        try names.appendSlice(s.arena, default_role);
        for (s.roles.items) |role| {
            try names.appendSlice(s.arena, ", ");
            try names.appendSlice(s.arena, role.name);
        }
        return s.fail("no role \"{s}\"; choose from: {s}", .{ shown(name), names.items });
    }

    pub fn setRole(s: *Settings, role: Role) !void {
        if (eql(role.name, default_role))
            return s.fail("default is the model cinnamon starts on; change provider and model, or pick it in /settings roles", .{});
        const lock = try s.locked();
        defer lock.close(s.io);
        try s.load();
        var object: std.json.ObjectMap = .empty;
        if (role.provider) |id| try object.put(s.arena, "provider", .{ .string = id });
        try object.put(s.arena, "model", .{ .string = role.model });
        if (role.mode) |mode| try object.put(s.arena, "mode", .{ .string = mode.name() });
        if (role.thinking) |level| try object.put(s.arena, "thinking", .{ .string = @tagName(level) });
        if (role.thinking_levels) |levels| try object.put(s.arena, "thinking_levels", .{ .string = try thinking.encode(s.arena, levels) });
        if (role.description) |text| try object.put(s.arena, "description", .{ .string = text });
        if (role.prompt) |text| try object.put(s.arena, "prompt", .{ .string = text });
        // Refuse what a launch would refuse, before it's on disk.
        const checked = try s.parseRole(role.name, .{ .object = object });
        if (checked.provider) |id| if (checked.mode) |mode| {
            const anthropic = auth.find(id).?.protocol == .anthropic;
            if (!modes.supports(id, anthropic, mode))
                return s.fail("{s} has no {s} mode; it offers: {s}", .{ id, mode.name(), try modes.list(s.arena, id, anthropic) });
            if (!try modes.fits(s.arena, id, anthropic, checked.model, mode))
                return s.fail("{s} can't run {s} in {s} mode", .{ id, checked.model, mode.name() });
        };
        if (checked.provider) |id| if (checked.thinking) |level|
            try s.checkThinking(id, auth.find(id).?.protocol, checked.model, checked.thinking_levels, level);
        var roles = s.rawRoles();
        try roles.put(s.arena, role.name, .{ .object = object });
        try s.extra.put(s.arena, "roles", .{ .object = roles });
        try s.save();
    }

    pub fn unsetRole(s: *Settings, name: []const u8) !bool {
        const lock = try s.locked();
        defer lock.close(s.io);
        try s.load();
        var roles = s.rawRoles();
        if (eql(name, default_role)) {
            // Only an ignored entry from before can be cleared here.
            if (!roles.orderedRemove(name))
                return s.fail("default is the model cinnamon starts on, so it can't be removed", .{});
            try s.extra.put(s.arena, "roles", .{ .object = roles });
            try s.save();
            return true;
        }
        const known = roles.get(name);
        if (known == null and builtinRole(name) != null) {
            try roles.put(s.arena, name, .null);
        } else if (known == null or known.? == .null) {
            return false;
        } else _ = roles.orderedRemove(name);
        try s.extra.put(s.arena, "roles", .{ .object = roles });
        try s.save();
        return true;
    }

    /// Puts a role that ships with sairen back the way it came.
    fn resetRole(s: *Settings, name: []const u8) !void {
        if (eql(name, default_role))
            return s.fail("default is the model cinnamon starts on, so there's no shipped one to go back to", .{});
        if (builtinRole(name) == null) return s.fail("\"{s}\" doesn't ship with cinnamon, so there's no default to go back to", .{shown(name)});
        const lock = try s.locked();
        defer lock.close(s.io);
        try s.load();
        var roles = s.rawRoles();
        if (!roles.orderedRemove(name)) return;
        try s.extra.put(s.arena, "roles", .{ .object = roles });
        try s.save();
    }

    fn trustedFolders(s: *const Settings) std.json.ObjectMap {
        const value = s.extra.get("trusted_folders") orelse return .empty;
        return if (value == .object) value.object else .empty;
    }

    pub fn trusts(s: *const Settings, cwd: []const u8) bool {
        const value = s.trustedFolders().get(cwd) orelse return false;
        return value == .bool and value.bool;
    }

    /// Settings as something to ask about trust, for as long as they live.
    pub fn trust(s: *const Settings) rules.Trust {
        return .{ .ctx = s, .allows = struct {
            fn allows(ctx: *const anyopaque, dir: []const u8) bool {
                return @as(*const Settings, @ptrCast(@alignCast(ctx))).trusts(dir);
            }
        }.allows };
    }

    pub fn setTrust(s: *Settings, cwd: []const u8, allow: bool) !void {
        if (!std.unicode.utf8ValidateSlice(cwd)) return s.fail("can't save a non-UTF-8 folder path", .{});
        const lock = try s.locked();
        defer lock.close(s.io);
        try s.load();
        if (s.extra.get("trusted_folders")) |value| {
            if (value != .object) return s.invalid("trusted_folders must be an object", .{});
        }
        if (s.trusts(cwd) == allow) return;
        var folders = s.trustedFolders();
        if (allow) {
            try folders.put(s.arena, cwd, .{ .bool = true });
        } else _ = folders.orderedRemove(cwd);
        try s.extra.put(s.arena, "trusted_folders", .{ .object = folders });
        try s.save();
    }

    fn rawRoles(s: *const Settings) std.json.ObjectMap {
        const value = s.extra.get("roles") orelse return .empty;
        return if (value == .object) value.object else .empty;
    }

    /// What the system prompt says about roles; empty when there are none,
    /// so nobody pays tokens for a feature they haven't set up.
    pub fn rolesPrompt(s: *const Settings) ![]const u8 {
        if (s.roles.items.len == 0) return "";
        var out: Io.Writer.Allocating = .init(s.arena);
        const w = &out.writer;
        try w.writeAll("\nm.agent --role NAME <<'TASK' … TASK runs that subagent in one of the roles below, with its own instructions and a model chosen for that work; without --role it keeps your model. Use a role when the task fits it:\n");
        for (s.roles.items) |role| {
            try w.print("  {s} — {s}", .{ role.name, if (role.auto()) "model picked to suit it" else role.model });
            if (role.description orelse firstOf(role.prompt)) |text| try w.print(": {s}", .{text});
            try w.writeByte('\n');
        }
        return std.mem.trimEnd(u8, out.written(), "\n");
    }

    /// Without a description, a prompt's first line says what a role is for.
    fn firstOf(prompt: ?[]const u8) ?[]const u8 {
        const text = std.mem.trim(u8, prompt orelse return null, " \t\r\n");
        const line = std.mem.trimEnd(u8, text[0 .. std.mem.findScalar(u8, text, '\n') orelse text.len], "\r");
        var end = @min(line.len, 200);
        while (end > 0 and end < line.len and line[end] & 0xC0 == 0x80) end -= 1;
        return if (displayable(line[0..end])) line[0..end] else null;
    }

    fn save(s: *Settings) !void {
        var object: std.json.ObjectMap = .empty;
        if (s.provider) |value| try object.put(s.arena, "provider", .{ .string = value });
        if (s.model) |value| try object.put(s.arena, "model", .{ .string = value });
        if (s.base_url) |value| try object.put(s.arena, "base_url", .{ .string = value });
        if (s.protocol) |value| try object.put(s.arena, "protocol", .{ .string = @tagName(value) });
        if (s.mode) |value| try object.put(s.arena, "mode", .{ .string = value.name() });
        if (s.thinking) |value| try object.put(s.arena, "thinking", .{ .string = @tagName(value) });
        if (s.thinking_levels) |levels| try object.put(s.arena, "thinking_levels", .{ .string = try thinking.encode(s.arena, levels) });
        if (s.trace) |value| try object.put(s.arena, "trace", .{ .bool = value });
        if (s.sandbox) |value| try object.put(s.arena, "sandbox", .{ .bool = value });
        if (s.sandbox_network) |value| try object.put(s.arena, "sandbox_network", .{ .bool = value });
        if (s.compaction) |value| try object.put(s.arena, "compaction", .{ .string = @tagName(value) });
        if (s.isolation) |value| try object.put(s.arena, "isolation", .{ .string = @tagName(value) });
        if (s.agy_approval) |value| try object.put(s.arena, "agy_approval", .{ .string = @tagName(value) });
        if (s.skills) |value| try object.put(s.arena, "skills", .{ .string = @tagName(value) });
        if (s.stats) |value| try object.put(s.arena, "stats", .{ .bool = value });
        for (stats_option_keys) |key| {
            if (s.stats_options.get(key.statsOption().?)) |value| try object.put(s.arena, @tagName(key), .{ .bool = value });
        }
        if (s.notify) |value| try object.put(s.arena, "notify", .{ .bool = value });
        if (s.secrets) |value| try object.put(s.arena, "secrets", .{ .bool = value });
        if (s.decider) |value| try object.put(s.arena, "decider", .{ .string = value });
        if (s.theme) |value| try object.put(s.arena, "theme", .{ .string = value });
        if (s.christmas != .auto) try object.put(s.arena, "christmas", .{ .string = @tagName(s.christmas) });
        if (s.pet) |value| try object.put(s.arena, "pet", .{ .bool = value });
        if (s.limit_tokens) |value| try object.put(s.arena, "limit_tokens", .{ .string = value });
        if (s.limit_cost) |value| try object.put(s.arena, "limit_cost", .{ .string = value });
        if (s.hedge) |value| try object.put(s.arena, "hedge", .{ .bool = value });
        if (s.hedge_role) |value| try object.put(s.arena, "hedge_role", .{ .string = value });
        if (s.hedge_after) |value| try object.put(s.arena, "hedge_after", .{ .string = value });
        if (s.classify) |value| try object.put(s.arena, "classify", .{ .bool = value });
        if (s.classify_provider) |value| try object.put(s.arena, "classify_provider", .{ .string = value });
        if (s.classify_model) |value| try object.put(s.arena, "classify_model", .{ .string = value });
        var it = s.extra.iterator();
        while (it.next()) |entry| try object.put(s.arena, entry.key_ptr.*, entry.value_ptr.*);

        var out: Io.Writer.Allocating = .init(s.arena);
        try std.json.Stringify.value(std.json.Value{ .object = object }, .{ .whitespace = .indent_2 }, &out.writer);
        try out.writer.writeByte('\n');
        config_file.save(s.io, s.path, out.written()) catch |err|
            return s.fail("can't write settings file {s}: {t}", .{ s.path, err });
    }

    fn assign(s: *Settings, key: Key, value: Value) void {
        switch (key) {
            .provider => s.provider = value.text,
            .model => s.model = value.text,
            .base_url => s.base_url = value.text,
            .protocol => s.protocol = value.protocol,
            .mode => s.mode = value.mode,
            .thinking => s.thinking = value.thinking,
            .trace => s.trace = value.trace,
            .sandbox => s.sandbox = value.sandbox,
            .sandbox_network => s.sandbox_network = value.sandbox,
            .stats => s.stats = value.stats,
            .stats_input, .stats_output, .stats_rate, .stats_headers, .stats_footer, .stats_context => s.stats_options.set(key.statsOption().?, value.stats),
            .compaction => s.compaction = value.compaction,
            .isolation => s.isolation = value.isolation,
            .agy_approval => s.agy_approval = value.agy_approval,
            .skills => s.skills = value.skills,
            .notify => s.notify = value.notify,
            .secrets => s.secrets = value.secrets,
            .decider => s.decider = value.text,
            .theme => s.theme = value.text,
            .christmas => s.christmas = value.christmas,
            .pet => s.pet = value.pet,
            .limit_tokens => s.limit_tokens = value.text,
            .limit_cost => s.limit_cost = value.text,
            .hedge => s.hedge = value.hedge,
            .hedge_role => s.hedge_role = value.text,
            .hedge_after => s.hedge_after = value.text,
            .classify => s.classify = value.classify,
            .classify_provider => s.classify_provider = value.text,
            .classify_model => s.classify_model = value.text,
        }
    }

    fn clear(s: *Settings, key: Key) bool {
        const existed = switch (key) {
            .provider => s.provider != null,
            .model => s.model != null,
            .base_url => s.base_url != null,
            .protocol => s.protocol != null,
            .mode => s.mode != null,
            .thinking => s.thinking != null,
            .trace => s.trace != null,
            .sandbox => s.sandbox != null,
            .sandbox_network => s.sandbox_network != null,
            .stats => s.stats != null,
            .stats_input, .stats_output, .stats_rate, .stats_headers, .stats_footer, .stats_context => s.stats_options.get(key.statsOption().?) != null,
            .compaction => s.compaction != null,
            .isolation => s.isolation != null,
            .agy_approval => s.agy_approval != null,
            .skills => s.skills != null,
            .notify => s.notify != null,
            .secrets => s.secrets != null,
            .decider => s.decider != null,
            .theme => s.theme != null,
            .christmas => s.christmas != .auto,
            .pet => s.pet != null,
            .limit_tokens => s.limit_tokens != null,
            .limit_cost => s.limit_cost != null,
            .hedge => s.hedge != null,
            .hedge_role => s.hedge_role != null,
            .hedge_after => s.hedge_after != null,
            .classify => s.classify != null,
            .classify_provider => s.classify_provider != null,
            .classify_model => s.classify_model != null,
        };
        switch (key) {
            .provider => s.provider = null,
            .model => s.model = null,
            .base_url => s.base_url = null,
            .protocol => s.protocol = null,
            .mode => s.mode = null,
            .thinking => s.thinking = null,
            .trace => s.trace = null,
            .sandbox => s.sandbox = null,
            .sandbox_network => s.sandbox_network = null,
            .stats => s.stats = null,
            .stats_input, .stats_output, .stats_rate, .stats_headers, .stats_footer, .stats_context => s.stats_options.set(key.statsOption().?, null),
            .compaction => s.compaction = null,
            .isolation => s.isolation = null,
            .agy_approval => s.agy_approval = null,
            .skills => s.skills = null,
            .notify => s.notify = null,
            .secrets => s.secrets = null,
            .decider => s.decider = null,
            .theme => s.theme = null,
            .christmas => s.christmas = .auto,
            .pet => s.pet = null,
            .limit_tokens => s.limit_tokens = null,
            .limit_cost => s.limit_cost = null,
            .hedge => s.hedge = null,
            .hedge_role => s.hedge_role = null,
            .hedge_after => s.hedge_after = null,
            .classify => s.classify = null,
            .classify_provider => s.classify_provider = null,
            .classify_model => s.classify_model = null,
        }
        return existed;
    }

    fn switchValue(key: Key, on: bool) Value {
        return switch (key) {
            .trace => .{ .trace = on },
            .sandbox, .sandbox_network => .{ .sandbox = on },
            .stats, .stats_input, .stats_output, .stats_rate, .stats_headers, .stats_footer, .stats_context => .{ .stats = on },
            .notify => .{ .notify = on },
            .secrets => .{ .secrets = on },
            .pet => .{ .pet = on },
            .hedge => .{ .hedge = on },
            .classify => .{ .classify = on },
            else => unreachable,
        };
    }

    fn parseValue(s: *Settings, key: Key, text: []const u8) !Value {
        switch (key) {
            .provider => {
                if (auth.find(text) == null)
                    return s.fail("unknown provider \"{s}\"; run cin providers", .{shown(text)});
                return .{ .text = try s.arena.dupe(u8, text) };
            },
            .model => {
                if (text.len == 0 or !std.mem.eql(u8, text, std.mem.trim(u8, text, " \t\r\n")) or !displayable(text))
                    return s.fail("model can't be empty, padded with whitespace, or contain control characters", .{});
                return .{ .text = try s.arena.dupe(u8, text) };
            },
            .base_url => {
                const url = safeUrl(text) orelse
                    return s.fail("base-url must be an http(s) URL with a host and no credentials, query, or fragment", .{});
                return .{ .text = try s.arena.dupe(u8, url) };
            },
            .protocol => return .{ .protocol = std.meta.stringToEnum(auth.Protocol, text) orelse
                return s.fail("protocol must be chat, anthropic, or responses", .{}) },
            .mode => return .{ .mode = modes.Mode.parse(text) orelse
                return s.fail("mode must be " ++ modes.names, .{}) },
            .thinking => return .{ .thinking = thinking.Level.parse(text) orelse
                return s.fail("thinking must be " ++ thinking.names, .{}) },
            .decider => {
                if (decide.Target.parse(text) == null)
                    return s.fail("decider must be auto, off, opencode[/MODEL], laya, typesafe, openrouter/MODEL, or an http(s) URL with an optional #MODEL", .{});
                return .{ .text = try s.arena.dupe(u8, text) };
            },
            .theme => {
                if (!themes.known(text))
                    return s.fail("theme must be " ++ themes.ids, .{});
                return .{ .text = try s.arena.dupe(u8, text) };
            },
            .limit_tokens => {
                if (spending.parseTokens(text) == null) return s.fail("limit-tokens must be a number of tokens such as 500000, 500k or 2m, or none", .{});
                return .{ .text = try s.arena.dupe(u8, text) };
            },
            .limit_cost => {
                if (spending.parseCost(text) == null) return s.fail("limit-cost must be an amount in US dollars such as 2.50, or none", .{});
                return .{ .text = try s.arena.dupe(u8, text) };
            },
            .hedge_role => {
                try s.checkRoleName(text);
                return .{ .text = try s.arena.dupe(u8, text) };
            },
            .hedge_after => {
                if (hedgeAfterMs(text) == null) return s.fail("hedge-after must be a wait such as 500ms, 8s or 1m, from 100ms to 5m", .{});
                return .{ .text = try s.arena.dupe(u8, text) };
            },
            .classify_provider => {
                if (auth.find(text) == null)
                    return s.fail("unknown provider \"{s}\"; run cin providers", .{shown(text)});
                return .{ .text = try s.arena.dupe(u8, text) };
            },
            .classify_model => {
                if (text.len == 0 or !std.mem.eql(u8, text, std.mem.trim(u8, text, " \t\r\n")) or !displayable(text))
                    return s.fail("classify-model can't be empty, padded with whitespace, or contain control characters", .{});
                return .{ .text = try s.arena.dupe(u8, text) };
            },
            .christmas => return .{ .christmas = std.meta.stringToEnum(Christmas, text) orelse
                return s.fail("christmas must be auto, on, or off", .{}) },
            .compaction => return .{ .compaction = std.meta.stringToEnum(Compaction, text) orelse
                return s.fail("compaction must be auto, shake, compact, handoff, or off", .{}) },
            .isolation => return .{ .isolation = std.meta.stringToEnum(Isolation, text) orelse
                return s.fail("isolation must be auto, worktree, vfs, snapshot, or shared", .{}) },
            .agy_approval => return .{ .agy_approval = std.meta.stringToEnum(AgyApproval, text) orelse
                return s.fail("agy-approval must be ask, auto, or full", .{}) },
            .skills => return .{ .skills = std.meta.stringToEnum(Skills, text) orelse
                return s.fail("skills must be project, all, or off", .{}) },
            .trace, .sandbox, .sandbox_network, .stats, .notify, .secrets, .pet, .hedge, .classify, .stats_input, .stats_output, .stats_rate, .stats_headers, .stats_footer, .stats_context => {
                const on = parseSwitch(text) orelse return s.fail("{s} must be on or off", .{key.name()});
                return switchValue(key, on);
            },
        }
    }

    /// Fold saved defaults into a launch choice. Selection moves as a
    /// unit: an explicit or environment provider or endpoint inherits
    /// nothing saved, model included, since a model saved for one
    /// selection means nothing to another. That is also what keeps
    /// subagents, which receive their parent's exact selection, unaffected.
    pub fn choose(s: *const Settings, launch: auth.Auth.Choice) auth.Auth.Choice {
        if (launch.provider != null or launch.base_url != null) return launch;
        if (s.env.get("SAIREN_PROVIDER") != null or s.env.get("SAIREN_BASE_URL") != null) return launch;
        var result = launch;
        if (result.model == null and s.env.get("SAIREN_MODEL") == null)
            result.model = s.model;
        if (result.mode == null and s.env.get("SAIREN_MODE") == null) result.mode = s.mode;
        if (result.thinking == null and s.env.get("SAIREN_THINKING") == null) result.thinking = s.thinking;
        // Published levels only describe the model they were read for.
        if (result.model != null and s.model != null and eql(result.model.?, s.model.?)) result.thinking_levels = s.thinking_levels;
        result.provider = s.provider;
        result.base_url = s.base_url;
        if (s.base_url != null and result.protocol == null) result.protocol = s.protocol;
        return result;
    }

    pub fn savedValue(s: *const Settings, key: Key) ?[]const u8 {
        return switch (key) {
            .provider => s.provider,
            .model => s.model,
            .base_url => s.base_url,
            .protocol => if (s.protocol) |value| @tagName(value) else null,
            .mode => if (s.mode) |value| value.name() else null,
            .thinking => if (s.thinking) |value| @tagName(value) else null,
            .trace => if (s.trace) |on| if (on) "on" else "off" else null,
            .sandbox => if (s.sandbox) |on| if (on) "on" else "off" else null,
            .sandbox_network => if (s.sandbox_network) |on| if (on) "on" else "off" else null,
            .compaction => if (s.compaction) |mode| @tagName(mode) else null,
            .isolation => if (s.isolation) |mode| @tagName(mode) else null,
            .agy_approval => if (s.agy_approval) |choice| @tagName(choice) else null,
            .skills => if (s.skills) |choice| @tagName(choice) else null,
            .stats => if (s.stats) |on| if (on) "on" else "off" else null,
            .stats_input, .stats_output, .stats_rate, .stats_headers, .stats_footer, .stats_context => if (s.stats_options.get(key.statsOption().?)) |on| if (on) "on" else "off" else null,
            .notify => if (s.notify) |on| if (on) "on" else "off" else null,
            .secrets => if (s.secrets) |on| if (on) "on" else "off" else null,
            .decider => s.decider,
            .theme => s.theme,
            .christmas => if (s.christmas == .auto) null else @tagName(s.christmas),
            .pet => if (s.pet) |on| if (on) "on" else "off" else null,
            .limit_tokens => s.limit_tokens,
            .limit_cost => s.limit_cost,
            .hedge => if (s.hedge) |on| if (on) "on" else "off" else null,
            .hedge_role => s.hedge_role,
            .hedge_after => s.hedge_after,
            .classify => if (s.classify) |on| if (on) "on" else "off" else null,
            .classify_provider => s.classify_provider,
            .classify_model => s.classify_model,
        };
    }

    pub fn spendingCap(s: *const Settings) spending.Cap {
        return .{
            .tokens = if (s.limit_tokens) |text| spending.parseTokens(text) else null,
            .cost = if (s.limit_cost) |text| spending.parseCost(text) else null,
        };
    }

    /// How long a request may go without a first token before the
    /// fallback is asked too, or null while hedging isn't set up. The
    /// role itself is checked where it's used, since a role can be
    /// removed after it was named here.
    pub fn hedgeAfter(s: *const Settings) ?u64 {
        if (!(s.hedge orelse false) or s.hedge_role == null) return null;
        return if (s.hedge_after) |text| hedgeAfterMs(text) orelse default_hedge_ms else default_hedge_ms;
    }

    /// Only the interactive session asks; headless modes draw nothing.
    pub fn statsEnabled(s: *const Settings) bool {
        return s.stats orelse true;
    }

    pub fn statsDisplay(s: *const Settings) StatsDisplay {
        var result: StatsDisplay = .{ .enabled = s.statsEnabled() };
        inline for (std.enums.values(StatsDisplay.Option)) |option| {
            @field(result, @tagName(option)) = s.stats_options.get(option) orelse true;
        }
        return result;
    }

    pub fn notifyEnabled(s: *const Settings) bool {
        return s.notify orelse true;
    }

    fn skillsOverride(s: *const Settings) ?Skills {
        return std.meta.stringToEnum(Skills, s.env.get("SAIREN_SKILLS") orelse return null);
    }

    pub fn skillsChoice(s: *const Settings) Skills {
        return s.skillsOverride() orelse s.skills orelse .project;
    }

    pub fn secretsHidden(s: *const Settings) bool {
        return s.secrets orelse true;
    }

    pub fn petEnabled(s: *const Settings) bool {
        return s.pet orelse false;
    }

    fn classifyEnv(s: *const Settings) ?bool {
        const flag = s.env.get("SAIREN_CLASSIFY") orelse return null;
        if (eql(flag, "1") or std.ascii.eqlIgnoreCase(flag, "on") or std.ascii.eqlIgnoreCase(flag, "true")) return true;
        if (eql(flag, "0") or std.ascii.eqlIgnoreCase(flag, "off") or std.ascii.eqlIgnoreCase(flag, "false")) return false;
        return null;
    }

    pub fn classifyEnabled(s: *const Settings) bool {
        return s.classifyEnv() orelse s.classify orelse true;
    }

    pub fn classifyProvider(s: *const Settings) []const u8 {
        return s.env.get("SAIREN_CLASSIFY_PROVIDER") orelse s.classify_provider orelse "";
    }

    pub fn classifyModel(s: *const Settings) []const u8 {
        return s.env.get("SAIREN_CLASSIFY_MODEL") orelse s.classify_model orelse "";
    }

    fn christmasOverride(s: *const Settings) ?bool {
        return switch (s.christmas) {
            .on => true,
            .off => false,
            .auto => if (s.env.get("SAIREN_CHRISTMAS")) |value| if (eql(value, "1")) true else if (eql(value, "0")) false else null else null,
        };
    }

    pub fn christmasEnabled(s: *const Settings) bool {
        return s.christmasOverride() orelse season.december(s.io, s.env);
    }

    pub fn deciderValue(s: *const Settings) []const u8 {
        if (s.env.get("SAIREN_DECIDER")) |value| return value;
        return s.decider orelse "auto";
    }

    pub fn traceEnabled(s: *const Settings) bool {
        if (s.env.get("SAIREN_TRACE")) |value| return !std.mem.eql(u8, value, "0");
        return s.trace orelse true;
    }

    pub fn effective(s: *const Settings, key: Key) Effective {
        const env_base = s.env.get("SAIREN_BASE_URL");
        const env_provider = s.env.get("SAIREN_PROVIDER");
        const custom = env_base != null or (env_provider == null and s.base_url != null);
        return switch (key) {
            .provider => if (env_base != null)
                .{ .source = "custom endpoint" }
            else if (env_provider) |value|
                .{ .value = shown(value), .source = "SAIREN_PROVIDER" }
            else if (s.provider) |value|
                .{ .value = value, .source = "saved" }
            else
                .{ .source = if (custom) "custom endpoint" else "login default" },
            .model => if (s.env.get("SAIREN_MODEL")) |value|
                .{ .value = shown(value), .source = "SAIREN_MODEL" }
            else if (env_base != null or env_provider != null)
                .{ .source = if (s.model != null) "saved value ignored for this selection" else if (custom) "required for the custom endpoint" else "provider default" }
            else if (s.model) |value|
                .{ .value = value, .source = "saved" }
            else
                .{ .source = if (custom) "required for the custom endpoint" else "provider default" },
            .base_url => if (env_base) |value|
                .{ .value = safeUrl(value) orelse "<private or invalid URL>", .source = "SAIREN_BASE_URL" }
            else if (env_provider != null)
                .{ .source = if (s.base_url != null) "saved value ignored while SAIREN_PROVIDER is set" else "provider default" }
            else if (s.base_url) |value|
                .{ .value = value, .source = "saved" }
            else
                .{ .source = "provider default" },
            .protocol => if (env_base == null and env_provider == null and s.protocol != null)
                .{ .value = @tagName(s.protocol.?), .source = "saved · custom only" }
            else
                .{ .value = "chat", .source = "default · custom only" },
            .mode => if (s.env.get("SAIREN_MODE")) |value|
                .{ .value = shown(value), .source = "SAIREN_MODE" }
            else if (s.mode != null and (env_base != null or env_provider != null))
                .{ .source = "saved value ignored for this selection" }
            else if (s.mode) |value|
                .{ .value = value.name(), .source = "saved" }
            else
                .{ .value = "none", .source = "provider default" },
            .thinking => if (s.env.get("SAIREN_THINKING")) |value|
                .{ .value = shown(value), .source = "SAIREN_THINKING" }
            else if (s.thinking != null and (env_base != null or env_provider != null))
                .{ .source = "saved value ignored for this selection" }
            else if (s.thinking) |value|
                .{ .value = @tagName(value), .source = "saved" }
            else
                .{ .value = "auto", .source = "provider default" },
            .trace => if (s.env.get("SAIREN_TRACE")) |value|
                .{ .value = if (std.mem.eql(u8, value, "0")) "off" else "on", .source = "SAIREN_TRACE" }
            else if (s.trace) |on|
                .{ .value = if (on) "on" else "off", .source = "saved" }
            else
                .{ .value = "on", .source = "default" },
            .sandbox => .{ .value = if (s.sandbox orelse false) "on" else "off", .source = if (s.sandbox != null) "saved" else "default" },
            .sandbox_network => .{ .value = if (s.sandbox_network orelse true) "on" else "off", .source = if (s.sandbox_network != null) "saved · in the sandbox" else "default · in the sandbox" },
            .compaction => .{ .value = @tagName(s.compaction orelse .auto), .source = if (s.compaction != null) "saved" else "default" },
            .isolation => .{ .value = @tagName(s.isolation orelse .auto), .source = if (s.isolation != null) "saved" else "default" },
            .agy_approval => .{ .value = @tagName(s.agy_approval orelse .full), .source = if (s.agy_approval != null) "saved · Antigravity only" else "default · Antigravity only" },
            .skills => .{
                .value = @tagName(s.skillsChoice()),
                .source = if (s.skillsOverride() != null) "SAIREN_SKILLS" else if (s.skills != null) "saved" else "default",
            },
            .stats => .{
                .value = if (s.statsEnabled()) "on" else "off",
                .source = if (s.stats != null) "saved · chat only" else "default · chat only",
            },
            .stats_input, .stats_output, .stats_rate, .stats_headers, .stats_footer, .stats_context => blk: {
                const saved = s.savedValue(key);
                break :blk .{ .value = saved orelse "on", .source = if (saved != null) "saved · chat only" else "default · chat only" };
            },
            .notify => .{
                .value = if (s.notifyEnabled()) "on" else "off",
                .source = if (s.notify != null) "saved · chat only" else "default · chat only",
            },
            .decider => if (s.env.get("SAIREN_DECIDER")) |value|
                .{ .value = shown(value), .source = "SAIREN_DECIDER" }
            else
                .{ .value = s.decider orelse "auto", .source = if (s.decider != null) "saved" else "default · OpenCode Go jev-1.16 when signed in" },
            .christmas => .{
                .value = if (s.christmasEnabled()) "on" else "off",
                .source = if (s.christmas != .auto) "saved · chat only" else if (s.christmasOverride() != null) "SAIREN_CHRISTMAS" else "default · December only",
            },
            .secrets => .{
                .value = if (s.secretsHidden()) "on" else "off",
                .source = if (s.secrets != null) "saved · chat only" else "default · chat only",
            },
            .pet => .{
                .value = if (s.petEnabled()) "on" else "off",
                .source = if (s.pet != null) "saved · chat only" else "default · chat only",
            },
            .limit_tokens, .limit_cost => .{
                .value = s.savedValue(key) orelse "none",
                .source = if (s.savedValue(key) != null) "saved · -p, --json and goals" else "default · -p, --json and goals",
            },
            .hedge => .{
                .value = if (s.hedge orelse false) "on" else "off",
                .source = if (s.hedge != null) "saved" else "default",
            },
            .hedge_role => .{
                .value = s.hedge_role,
                .source = if (s.hedge_role != null) "saved · the fallback role" else "default · no fallback",
            },
            .hedge_after => .{
                .value = s.hedge_after orelse "8s",
                .source = if (s.hedge_after != null) "saved" else "default",
            },
            .classify => .{
                .value = if (s.classifyEnabled()) "on" else "off",
                .source = if (s.classifyEnv() != null) "SAIREN_CLASSIFY" else if (s.classify != null) "saved · chat only" else "default · chat only (on)",
            },
            .classify_provider => .{
                .value = if (s.classifyProvider().len > 0) s.classifyProvider() else null,
                .source = if (s.env.get("SAIREN_CLASSIFY_PROVIDER") != null) "SAIREN_CLASSIFY_PROVIDER" else if (s.classify_provider != null) "saved · chat only" else "default · active provider",
            },
            .classify_model => .{
                .value = if (s.classifyModel().len > 0) s.classifyModel() else null,
                .source = if (s.env.get("SAIREN_CLASSIFY_MODEL") != null) "SAIREN_CLASSIFY_MODEL" else if (s.classify_model != null) "saved · chat only" else "default · active model",
            },
            .theme => .{
                .value = s.theme orelse themes.terminal_id,
                .source = if (s.theme != null) "saved · chat only" else "default · your terminal's colours",
            },
        };
    }

    /// The catalog provider settings or the environment select, for the
    /// marker in `cin providers`. Null means a custom endpoint or the
    /// login default decides.
    pub fn selectedProvider(s: *const Settings) ?[]const u8 {
        if (s.env.get("SAIREN_BASE_URL") != null) return null;
        if (s.env.get("SAIREN_PROVIDER")) |id| return id;
        return s.provider;
    }

    pub fn customEndpoint(s: *const Settings) bool {
        return s.env.get("SAIREN_BASE_URL") != null or
            (s.env.get("SAIREN_PROVIDER") == null and s.base_url != null);
    }

    pub fn override(s: *const Settings, key: Key) ?[]const u8 {
        const selection: ?[]const u8 = if (s.env.get("SAIREN_BASE_URL") != null)
            "SAIREN_BASE_URL"
        else if (s.env.get("SAIREN_PROVIDER") != null)
            "SAIREN_PROVIDER"
        else
            null;
        return switch (key) {
            .provider, .base_url, .protocol => selection,
            .model => if (s.env.get("SAIREN_MODEL") != null) "SAIREN_MODEL" else selection,
            .mode => if (s.env.get("SAIREN_MODE") != null) "SAIREN_MODE" else selection,
            .thinking => if (s.env.get("SAIREN_THINKING") != null) "SAIREN_THINKING" else selection,
            .trace => if (s.env.get("SAIREN_TRACE") != null) "SAIREN_TRACE" else null,
            .decider => if (s.env.get("SAIREN_DECIDER") != null) "SAIREN_DECIDER" else null,
            .skills => if (s.skillsOverride() != null) "SAIREN_SKILLS" else null,
            .classify => if (s.classifyEnv() != null) "SAIREN_CLASSIFY" else null,
            .classify_provider => if (s.env.get("SAIREN_CLASSIFY_PROVIDER") != null) "SAIREN_CLASSIFY_PROVIDER" else null,
            .classify_model => if (s.env.get("SAIREN_CLASSIFY_MODEL") != null) "SAIREN_CLASSIFY_MODEL" else null,
            .stats, .stats_input, .stats_output, .stats_rate, .stats_headers, .stats_footer, .stats_context, .notify, .secrets, .sandbox, .sandbox_network, .isolation, .agy_approval, .compaction, .theme, .christmas, .pet, .limit_tokens, .limit_cost, .hedge, .hedge_role, .hedge_after => null,
        };
    }

    fn locked(s: *Settings) !Io.File {
        return config_file.lock(s.arena, s.io, s.path) catch |err|
            return s.fail("can't lock settings file ({t}): {s}", .{ err, s.path });
    }

    pub const Change = struct { existed: bool, note: ?[]const u8 = null };

    /// Returns a note about a selection this change replaced, if any.
    fn set(s: *Settings, key: Key, value: Value) !?[]const u8 {
        const lock = try s.locked();
        defer lock.close(s.io);
        try s.load();
        var note: ?[]const u8 = null;
        const old_mode = s.mode;
        const old_thinking = s.thinking;
        // A catalog provider and a custom endpoint are one choice, and
        // the model belongs to that choice. Changing the selection
        // clears a model saved for the old one instead of sending a
        // Claude model to Groq; setting the same selection keeps it.
        if (key == .provider and (s.provider == null or !eql(s.provider.?, value.text) or s.base_url != null)) {
            if (s.base_url != null and s.model != null)
                note = "the saved custom endpoint and model were cleared"
            else if (s.base_url != null)
                note = "the saved custom endpoint was cleared"
            else if (s.model != null)
                note = "the saved model was cleared";
            s.base_url = null;
            s.protocol = null;
            s.model = null;
            s.mode = null;
            s.thinking = null;
            s.thinking_levels = null;
        } else if (key == .base_url and (s.base_url == null or !eql(s.base_url.?, value.text))) {
            if (s.provider != null and s.model != null)
                note = "the saved provider and model were cleared"
            else if (s.provider != null)
                note = "the saved provider was cleared"
            else if (s.model != null)
                note = "the saved model was cleared";
            s.provider = null;
            s.model = null;
            s.mode = null;
            s.thinking = null;
            s.thinking_levels = null;
        }
        const dropped: ?[]const u8 = if (old_mode != null and s.mode == null and old_thinking != null and s.thinking == null)
            "the mode and thinking"
        else if (old_mode != null and s.mode == null)
            "the mode"
        else if (old_thinking != null and s.thinking == null)
            "the thinking"
        else
            null;
        if (dropped) |what| note = if (note) |text|
            try std.fmt.allocPrint(s.arena, "{s}, and so was {s}", .{ text, what })
        else
            try std.fmt.allocPrint(s.arena, "the saved {s} was cleared", .{what[4..]});
        // Refuse a mode the saved provider can't run now, rather than at
        // every launch after this one.
        if (key == .mode) if (s.provider) |id| {
            const anthropic = auth.find(id).?.protocol == .anthropic;
            if (!modes.supports(id, anthropic, value.mode))
                return s.fail("{s} has no {s} mode; it offers: {s}", .{ id, value.mode.name(), try modes.list(s.arena, id, anthropic) });
            if (s.model) |model| if (!try modes.fits(s.arena, id, anthropic, model, value.mode))
                return s.fail("{s} can't run {s} in {s} mode", .{ id, model, value.mode.name() });
        };
        if (key == .thinking) if (s.provider) |id|
            try s.checkThinking(id, auth.find(id).?.protocol, s.model orelse auth.find(id).?.default_model orelse "", s.thinking_levels, value.thinking);
        if (key == .model) s.thinking_levels = null;
        if (key == .hedge_role) {
            // Named now rather than at the first stall, when nobody is
            // watching a settings file. A role removed later is caught
            // where the hedge would have started.
            if (eql(value.text, default_role)) return s.fail("default is the model already running, so it can't be the fallback", .{});
            const role = for (s.roles.items) |role| {
                if (eql(role.name, value.text)) break role;
            } else return s.fail("no role \"{s}\"; add one with cin settings role set {s} MODEL", .{ shown(value.text), shown(value.text) });
            if (role.auto()) return s.fail("role \"{s}\" picks its model when it's launched, so it can't be the fallback; give it a model first", .{shown(value.text)});
        }
        s.assign(key, value);
        if (key == .model) {
            const mode_gone = try s.dropUnfitMode();
            const thinking_gone = s.dropUnfitThinking();
            if (mode_gone and thinking_gone)
                note = "the saved mode and thinking were cleared; they can't run this model"
            else if (mode_gone)
                note = "the saved mode was cleared; it can't run this model"
            else if (thinking_gone)
                note = "the saved thinking was cleared; this model doesn't offer it";
        }
        try s.save();
        return note;
    }

    fn checkThinking(s: *Settings, id: []const u8, protocol: auth.Protocol, model: []const u8, published: ?[]const thinking.Level, level: thinking.Level) !void {
        const levels = published orelse thinking.offered(id, .{ .anthropic = protocol == .anthropic, .responses = protocol == .responses }, model);
        if (thinking.supports(levels, level)) return;
        if (levels.len == 0) return s.fail("{s} documents no thinking control for {s}", .{ id, model });
        return s.fail("{s} {s} has no {t} thinking; it offers: {s}", .{ id, model, level, try thinking.list(s.arena, levels) });
    }

    /// A level belongs to one model, so a new model that doesn't offer
    /// it clears it rather than failing every launch after this one.
    fn dropUnfitThinking(s: *Settings) bool {
        const level = s.thinking orelse return false;
        const id = s.provider orelse return false;
        const model = s.model orelse return false;
        const protocol = auth.find(id).?.protocol;
        const levels = s.thinking_levels orelse thinking.offered(id, .{ .anthropic = protocol == .anthropic, .responses = protocol == .responses }, model);
        if (thinking.supports(levels, level)) return false;
        s.thinking = null;
        return true;
    }

    /// A mode that swaps in a model variant may not have one for a new model.
    fn dropUnfitMode(s: *Settings) !bool {
        const mode = s.mode orelse return false;
        const id = s.provider orelse return false;
        if (try modes.fits(s.arena, id, auth.find(id).?.protocol == .anthropic, s.model orelse return false, mode)) return false;
        s.mode = null;
        return true;
    }

    pub fn setText(s: *Settings, key: Key, text: []const u8) !?[]const u8 {
        return s.set(key, try s.parseValue(key, text));
    }

    pub fn unset(s: *Settings, key: Key) !Change {
        const lock = try s.locked();
        defer lock.close(s.io);
        try s.load();
        if (!s.clear(key)) return .{ .existed = false };
        var change: Change = .{ .existed = true };
        if (key == .provider or key == .base_url) {
            if (s.model != null or s.mode != null or s.thinking != null)
                change.note = "the saved model, mode and thinking were cleared";
            s.model = null;
            s.mode = null;
            s.thinking = null;
            s.thinking_levels = null;
        }
        try s.save();
        return change;
    }

    /// Save a catalog choice as one transaction. A provider model can't
    /// land on the endpoint it replaced, and a custom model can't land
    /// on an endpoint somebody changed while its catalog was loading.
    pub fn selectModel(s: *Settings, provider: ?[]const u8, base_url: ?[]const u8, model_text: []const u8) !void {
        return s.selectModelThinking(provider, base_url, model_text, null, null);
    }

    /// The same transaction with the level chosen beside the model, and
    /// the levels its catalog published. A null level keeps whatever
    /// was saved when the new model still offers it.
    pub fn selectModelThinking(s: *Settings, provider: ?[]const u8, base_url: ?[]const u8, model_text: []const u8, level: ?thinking.Level, published: ?[]const thinking.Level) !void {
        const model = (try s.parseValue(.model, model_text)).text;
        const chosen = if (provider) |id| (try s.parseValue(.provider, id)).text else null;
        const lock = try s.locked();
        defer lock.close(s.io);
        try s.load();
        if (chosen) |id| {
            if (s.provider == null or !eql(s.provider.?, id)) {
                s.mode = null;
                if (level == null) s.thinking = null;
            }
            s.provider = id;
            s.base_url = null;
            s.protocol = null;
        } else if (base_url == null or s.base_url == null or !eql(s.base_url.?, base_url.?)) {
            return s.fail("the saved endpoint changed while its models were loading; open Settings again", .{});
        }
        s.model = model;
        s.thinking_levels = published;
        if (level) |chosen_level| s.thinking = if (chosen_level == .auto) null else chosen_level;
        _ = try s.dropUnfitMode();
        _ = s.dropUnfitThinking();
        try s.save();
    }

    /// Signing in makes a provider the selection, settings included.
    pub fn selectProvider(s: *Settings, id: []const u8) !void {
        _ = try s.setText(.provider, id);
    }

    /// A signed-out provider can't stay selected.
    pub fn forgetProvider(s: *Settings, id: []const u8) !void {
        const lock = try s.locked();
        defer lock.close(s.io);
        try s.load();
        if (s.provider == null or !eql(s.provider.?, id)) return;
        s.provider = null;
        s.model = null;
        s.mode = null;
        s.thinking = null;
        s.thinking_levels = null;
        try s.save();
    }
};

pub const default_hedge_ms = 8_000;

/// `500ms`, `8s`, `1.5s`, `1m`, or bare seconds. Eight seconds is the
/// default because ordinary first tokens, thinking blocks included,
/// land well inside it, while a queued request sits there for far longer;
/// a learned number would move under the user and explain nothing.
pub fn hedgeAfterMs(text: []const u8) ?u64 {
    const units = [_]struct { []const u8, f64 }{ .{ "ms", 1 }, .{ "s", 1000 }, .{ "m", 60_000 } };
    var number = text;
    var scale: f64 = 1000;
    for (units) |unit| if (std.mem.endsWith(u8, text, unit[0])) {
        number = text[0 .. text.len - unit[0].len];
        scale = unit[1];
        break;
    };
    if (number.len == 0) return null;
    for (number) |c| if (!std.ascii.isDigit(c) and c != '.') return null;
    const ms = @round((std.fmt.parseFloat(f64, number) catch return null) * scale);
    return if (ms >= 100 and ms <= 300_000) @intFromFloat(ms) else null;
}

fn parseSwitch(text: []const u8) ?bool {
    inline for (.{ "on", "true", "1", "yes" }) |word| if (eql(text, word)) return true;
    inline for (.{ "off", "false", "0", "no" }) |word| if (eql(text, word)) return false;
    return null;
}

pub fn displayable(text: []const u8) bool {
    if (!std.unicode.utf8ValidateSlice(text)) return false;
    for (text) |c| if (c < 0x20 or c == 0x7f) return false;
    return true;
}

fn shown(text: []const u8) []const u8 {
    return if (displayable(text)) text else "<invalid>";
}

/// A custom endpoint sairen is willing to save or print. The key for one
/// belongs in SAIREN_API_KEY, never in the URL, where it would end up in
/// the settings file and in every listing of it.
pub fn safeUrl(text: []const u8) ?[]const u8 {
    if (!displayable(text) or std.mem.findScalar(u8, text, ' ') != null) return null;
    const uri = std.Uri.parse(text) catch return null;
    if (!std.mem.eql(u8, uri.scheme, "http") and !std.mem.eql(u8, uri.scheme, "https")) return null;
    if (uri.user != null or uri.password != null or uri.query != null or uri.fragment != null) return null;
    const host = uri.host orelse return null;
    if (host.isEmpty()) return null;
    return std.mem.trimEnd(u8, text, "/");
}

const Ui = struct {
    out: *Io.Writer,
    err: *Io.Writer,

    fn problem(ui: Ui, message: []const u8, status: u8, hint: bool) !u8 {
        try ui.err.print("cinnamon: {s}\n", .{message});
        if (hint) try ui.err.writeAll("Try cin settings --help.\n");
        try ui.err.flush();
        return status;
    }
};

/// `cin settings [list|get <key>|set <key> <value>|unset <key>]`.
/// Chat gets the overlay in settings_overlay.zig instead of text.
pub fn run(s: *Settings, args: []const []const u8, out: *Io.Writer, err: *Io.Writer) !u8 {
    const ui: Ui = .{ .out = out, .err = err };
    if (args.len == 1 and (eql(args[0], "--help") or eql(args[0], "-h") or eql(args[0], "help")))
        return help(s, ui);
    if (args.len == 0 or (args.len == 1 and eql(args[0], "list"))) {
        s.load() catch return ui.problem(s.message, 1, false);
        return list(s, ui);
    }
    if (eql(args[0], "role") or eql(args[0], "roles")) return roleCommand(s, ui, args[1..]);
    if (eql(args[0], "trust")) {
        const action = if (args.len < 2) "list" else args[1];
        if (args.len > 2 or !(eql(action, "list") or eql(action, "add") or eql(action, "remove")))
            return ui.problem("expected settings trust [list|add|remove]", 2, false);
        if (eql(action, "list")) {
            s.load() catch return ui.problem(s.message, 1, false);
            for (s.trustedFolders().keys()) |path| {
                if (s.trusts(path)) try out.print("{f}\n", .{std.zig.fmtString(path)});
            }
        } else {
            const cwd = try std.process.currentPathAlloc(s.io, s.arena);
            const allow = eql(action, "add");
            s.setTrust(cwd, allow) catch return ui.problem(s.message, 1, false);
            try out.print("{s}: {f}\n", .{ if (allow) "Trusted" else "Not trusted", std.zig.fmtString(cwd) });
        }
        try out.flush();
        return 0;
    }
    if (args.len == 2 and eql(args[0], "get")) {
        const key = Key.parse(args[1]) orelse
            return ui.problem(try unknownKey(s, args[1]), 2, true);
        s.load() catch return ui.problem(s.message, 1, false);
        const value = s.effective(key).value orelse return 1;
        try out.print("{s}\n", .{value});
        try out.flush();
        return 0;
    }
    if (args.len == 3 and eql(args[0], "set")) {
        const key = Key.parse(args[1]) orelse
            return ui.problem(try unknownKey(s, args[1]), 2, true);
        const value = s.parseValue(key, args[2]) catch
            return ui.problem(s.message, 2, true);
        const note = s.set(key, value) catch return ui.problem(s.message, 1, false);
        try out.print("{s} = {s} (saved", .{ key.name(), value.display() });
        if (note) |text| try out.print("; {s}", .{text});
        if (s.override(key)) |name| try out.print("; {s} still wins", .{name});
        try out.writeAll(")\n");
        try out.flush();
        return 0;
    }
    if (args.len == 2 and eql(args[0], "unset")) {
        const key = Key.parse(args[1]) orelse
            return ui.problem(try unknownKey(s, args[1]), 2, true);
        const change = s.unset(key) catch return ui.problem(s.message, 1, false);
        if (change.existed)
            try out.print("{s} cleared", .{key.name()})
        else
            try out.print("{s} was not set", .{key.name()});
        if (change.note) |text| try out.print("; {s}", .{text});
        if (s.override(key)) |name| try out.print("; {s} still applies", .{name});
        try out.writeAll("\n");
        try out.flush();
        return 0;
    }
    return ui.problem("usage: cin settings [list] | get <key> | set <key> <value> | unset <key>", 2, true);
}

/// The choice a subagent launches with once a role is laid over its
/// parent's. The parent's base URL survives only on the same provider, and
/// its mode and thinking never do: both are chosen for one model, and may cost more.
pub fn roleChoice(role: Role, parent: auth.Auth.Choice) auth.Auth.Choice {
    var choice = if (movesEndpoint(role, parent)) auth.Auth.Choice{ .provider = role.provider } else parent;
    choice.model = role.model;
    choice.mode = role.mode orelse modes.defaultFor(choice.provider orelse "", role.model);
    choice.thinking = role.thinking orelse .auto;
    choice.thinking_levels = role.thinking_levels;
    return choice;
}

/// Whether the role leaves the endpoint its parent runs on.
pub fn movesEndpoint(role: Role, parent: auth.Auth.Choice) bool {
    const id = role.provider orelse return false;
    return parent.provider == null or !eql(parent.provider.?, id);
}

const role_usage = "usage: cin settings role | role set <name> [<model>] [--provider ID] [--mode MODE] [--thinking LEVEL] [--description TEXT] [--prompt TEXT] | role unset <name> | role reset <name>";

fn roleCommand(s: *Settings, ui: Ui, args: []const []const u8) !u8 {
    if (args.len == 0 or (args.len == 1 and eql(args[0], "list"))) {
        s.load() catch return ui.problem(s.message, 1, false);
        try listRoles(s, ui);
        try ui.out.flush();
        return 0;
    }
    if (args.len >= 3 and eql(args[0], "set")) {
        const named = !std.mem.startsWith(u8, args[2], "--");
        var role: Role = .{ .name = args[1], .model = if (named) args[2] else "auto" };
        var i: usize = if (named) 3 else 2;
        while (i < args.len) : (i += 2) {
            if (i + 1 == args.len) return ui.problem(role_usage, 2, false);
            const value = args[i + 1];
            if (eql(args[i], "--provider")) {
                role.provider = value;
            } else if (eql(args[i], "--mode")) {
                role.mode = (s.parseValue(.mode, value) catch return ui.problem(s.message, 2, false)).mode;
            } else if (eql(args[i], "--thinking")) {
                role.thinking = (s.parseValue(.thinking, value) catch return ui.problem(s.message, 2, false)).thinking;
            } else if (eql(args[i], "--description")) {
                role.description = value;
            } else if (eql(args[i], "--prompt")) {
                role.prompt = value;
            } else return ui.problem(role_usage, 2, false);
        }
        s.setRole(role) catch return ui.problem(s.message, 1, false);
        try ui.out.print("role {s} = {s} (saved)\n", .{ role.name, role.model });
        try ui.out.flush();
        return 0;
    }
    if (args.len == 2 and eql(args[0], "unset")) {
        const existed = s.unsetRole(args[1]) catch return ui.problem(s.message, 1, false);
        const after: []const u8 = if (!existed)
            "was not set"
        else if (builtinRole(args[1]) == null)
            "cleared"
        else if (s.rawRoles().contains(args[1]))
            "turned off; role reset brings it back"
        else
            "is back to its default";
        try ui.out.print("role {s} {s}\n", .{ shown(args[1]), after });
        try ui.out.flush();
        return 0;
    }
    if (args.len == 2 and eql(args[0], "reset")) {
        s.resetRole(args[1]) catch return ui.problem(s.message, 1, false);
        try ui.out.print("role {s} is back to its default\n", .{args[1]});
        try ui.out.flush();
        return 0;
    }
    return ui.problem(role_usage, 2, false);
}

fn listRoles(s: *Settings, ui: Ui) !void {
    // Settings alone doesn't know a login's default provider or model,
    // so say that instead of inventing one here.
    const model = s.effective(.model);
    const where = if (s.customEndpoint()) "custom endpoint" else s.effective(.provider).value orelse "login default";
    try ui.out.print("role {s}: {s} ({s}", .{
        default_role,
        model.value orelse if (eql(model.source, "provider default")) "the provider's default model" else "not chosen",
        where,
    });
    if (s.effective(.mode).value) |mode| if (!eql(mode, "none")) try ui.out.print(", {s} mode", .{mode});
    if (s.effective(.thinking).value) |level| if (!eql(level, "auto")) try ui.out.print(", {s} thinking", .{level});
    try ui.out.writeAll(") — what cinnamon starts on\n");
    if (s.roles.items.len == 0)
        try ui.out.writeAll("No other roles; subagents use their parent's model. Add one with cin settings role set <name> --prompt TEXT.\n");
    for (s.roles.items) |role| {
        try ui.out.print("role {s}: {s} ({s}", .{ role.name, role.model, role.provider orelse if (role.auto()) "any signed-in provider" else "parent's provider" });
        if (role.mode) |mode| try ui.out.print(", {s} mode", .{mode.name()});
        if (role.thinking) |level| try ui.out.print(", {t} thinking", .{level});
        if (role.builtin) try ui.out.writeAll(", built in");
        try ui.out.writeByte(')');
        if (role.description) |text| try ui.out.print(" — {s}", .{text});
        try ui.out.writeByte('\n');
        if (role.prompt) |text| {
            const trimmed = std.mem.trim(u8, text, " \t\r\n");
            const first = std.mem.trimEnd(u8, trimmed[0 .. std.mem.findScalar(u8, trimmed, '\n') orelse trimmed.len], "\r");
            try ui.out.print("    prompt: {s}{s}\n", .{ shown(first), if (first.len < trimmed.len) " …" else "" });
        }
    }
}

fn unknownKey(s: *Settings, text: []const u8) ![]const u8 {
    return std.fmt.allocPrint(s.arena, "unknown setting \"{s}\"; use provider, model, base-url, protocol, mode, thinking, trace, stats (or stats-input/output/rate/headers/footer/context), notify, secrets, sandbox, sandbox-network, isolation, agy-approval, skills, compaction, decider, theme, christmas, pet, limit-tokens, limit-cost, hedge, hedge-role, or hedge-after", .{shown(text)});
}

fn list(s: *Settings, ui: Ui) !u8 {
    for (keys) |key| {
        const effective = s.effective(key);
        try ui.out.print("{s:<10} {s:<28} ({s})\n", .{
            key.name(), effective.value orelse "-", effective.source,
        });
    }
    try listRoles(s, ui);
    try ui.out.print("\nFile: {s}\nChange one with cin settings set <key> <value>, or clear it with unset <key>.\n", .{s.path});
    try ui.out.flush();
    return 0;
}

fn help(s: *Settings, ui: Ui) !u8 {
    try ui.out.writeAll(
        \\Usage: cin settings [list]
        \\       cin settings get <key>
        \\       cin settings set <key> <value>
        \\       cin settings unset <key>
        \\       cin settings trust [list|add|remove]   (add/remove the current folder)
        \\       cin settings role [list]
        \\       cin settings role set <name> [<model>] [--provider ID]
        \\                               [--mode MODE] [--thinking LEVEL] [--description TEXT]
        \\                               [--prompt TEXT]
        \\       cin settings role unset <name>
        \\       cin settings role reset <name>
        \\
        \\  provider   catalog provider id (cin providers)
        \\  model      model name, saved for the current provider or endpoint
        \\  base-url   custom http(s) endpoint, replacing the provider
        \\  protocol   chat, anthropic, or responses, for a custom endpoint
        \\  mode       inference mode for the current provider (cin modes)
        \\  thinking   how hard the saved model reasons (cin thinking)
        \\  trace      on or off
        \\  compaction  automatic context cleanup: auto, shake, compact, handoff, or off
        \\  sandbox    on or off: limit commands' writes to the project and /tmp
        \\  sandbox-network  on or off: network for sandboxed commands
        \\  isolation  subagents: auto, worktree, vfs, snapshot, or shared (direct writes)
        \\  agy-approval  what Antigravity runs without asking: ask (what its own
        \\             settings allow), auto (what it judges safe), or full (everything);
        \\             only a session can ask
        \\  skills     listed for the model: project, all (project and personal), or off
        \\  stats      on or off: master switch for chat usage displays
        \\  stats-input, stats-output, stats-rate      on or off: individual metrics
        \\  stats-headers, stats-footer, stats-context on or off: display locations
        \\  notify     on or off: desktop notifications while the terminal is unfocused
        \\  secrets    on or off: hide keys and passwords entered in the composer
        \\  christmas  auto (December only), on, or off: festive greeting and snow
        \\  pet        on or off: a pixel person above the prompt
        \\  decider    decision model: auto (OpenCode Go jev-1.16), off,
        \\             opencode[/MODEL], laya, typesafe,
        \\             openrouter/MODEL, or URL#MODEL
        \\  limit-tokens  most tokens one -p, --json or goal run may use: 500k, 2m, none
        \\  limit-cost    the same in US dollars, where the price is known: 2.50, none
        \\  hedge         on or off: ask a fallback model too when a request stalls
        \\                before its first token, and keep whichever answers first
        \\  hedge-role    the role whose model is that fallback
        \\  hedge-after   how long the first model gets alone: 500ms, 8s (the default), 1m
        \\  theme      chat colours: terminal, catppuccin-mocha, dracula,
        \\             tokyo-night, nord, rose-pine, gruvbox-dark, one-dark,
        \\             solarized-dark, catppuccin-latte, solarized-light, or
        \\             custom (reads theme.json in the config directory)
        \\
        \\Default is the role cinnamon starts in, so provider, base-url, model
        \\mode and thinking above are default rather than a role you can set or remove.
        \\The other roles name a model that subagents can be given for one kind
        \\of work. Without --provider one runs on the endpoint of the agent
        \\that starts it. Leave its model out and cinnamon picks one from its
        \\description and prompt.
        \\
        \\Changing the provider or endpoint clears a model saved for the old
        \\one. Flags and SAIREN_PROVIDER, SAIREN_MODEL, SAIREN_BASE_URL,
        \\SAIREN_MODE, SAIREN_THINKING and SAIREN_TRACE win over saved values for one run. Keys and other
        \\credentials aren't settings; they stay in the environment or the
        \\credential file.
        \\
        \\
    );
    try ui.out.print("File: {s}\n", .{s.path});
    try ui.out.flush();
    return 0;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

test "custom theme id loads cleanly with or without theme.json" {
    const t = std.testing;
    defer {
        themes.clearCustom();
        themes.use(null);
    }
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const dir = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}/cfg", .{tmp.sub_path});
    var env = std.process.Environ.Map.init(alloc);
    try env.put("SAIREN_CONFIG_DIR", dir);
    var s = try Settings.init(alloc, t.io, &env);
    _ = try s.set(.theme, try s.parseValue(.theme, themes.custom_id));
    try s.load();
    try t.expectEqualStrings(themes.custom_id, s.theme.?);
    try t.expect(themes.find(themes.custom_id) == null);
    _ = try themes.saveCustom(alloc, t.io, &env, .{ .name = "Midnight Plum", .base = 0x17121e, .accent = 0xd9a7ff });
    try s.load();
    try t.expectEqualStrings("Midnight Plum", themes.find(themes.custom_id).?.name);
    try t.expectEqualStrings("Midnight Plum", themes.nameOf(s.theme));
}

test "a hedge threshold takes a unit and stays sane" {
    const t = std.testing;
    try t.expectEqual(500, hedgeAfterMs("500ms").?);
    try t.expectEqual(8_000, hedgeAfterMs("8s").?);
    try t.expectEqual(1_500, hedgeAfterMs("1.5s").?);
    try t.expectEqual(60_000, hedgeAfterMs("1m").?);
    try t.expectEqual(8_000, hedgeAfterMs("8").?);
    for ([_][]const u8{ "", "soon", "0s", "50ms", "10m", "-1s", "8x", "1e3s" }) |bad|
        try t.expectEqual(null, hedgeAfterMs(bad));
}

test "settings persist, keep unknown keys, and reject invalid files intact" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var env = std.process.Environ.Map.init(alloc);
    const dir = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}/config", .{tmp.sub_path});
    try env.put("SAIREN_CONFIG_DIR", dir);
    var s = try Settings.init(alloc, std.testing.io, &env);

    try s.load();
    try std.testing.expect(s.provider == null and s.traceEnabled());

    // An unknown key from another version rides through every write.
    try Io.Dir.cwd().createDirPath(std.testing.io, dir);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "config/settings.json", .data = "{\"future\":{\"x\":[1,true]},\"trace\":false}\n" });
    _ = try s.set(.provider, try s.parseValue(.provider, "groq"));
    _ = try s.set(.model, try s.parseValue(.model, "mock-1"));
    var again = try Settings.init(alloc, std.testing.io, &env);
    try again.load();
    try std.testing.expectEqualStrings("groq", again.provider.?);
    try std.testing.expectEqualStrings("mock-1", again.model.?);
    try std.testing.expectEqual(false, again.trace.?);
    try std.testing.expect(again.extra.get("future") != null);
    try std.testing.expect((try again.unset(.model)).existed);
    try std.testing.expect(!(try again.unset(.model)).existed);

    // Setting a custom endpoint replaces the provider, and vice versa.
    const note = try again.set(.base_url, try again.parseValue(.base_url, "http://127.0.0.1:9/v1/"));
    try std.testing.expect(note != null and again.provider == null);
    try std.testing.expectEqualStrings("http://127.0.0.1:9/v1", again.base_url.?);
    _ = try again.set(.protocol, try again.parseValue(.protocol, "responses"));
    _ = try again.set(.model, try again.parseValue(.model, "custom-model"));
    _ = try again.set(.provider, try again.parseValue(.provider, "nvidia"));
    try std.testing.expect(again.base_url == null and again.protocol == null and again.model == null);
    // So does the mode, and one the provider lacks is refused.
    try std.testing.expectError(error.Settings, again.setText(.mode, "flex"));
    _ = try again.setText(.provider, "openai");
    _ = try again.setText(.mode, "flex");
    try again.load();
    try std.testing.expectEqualStrings("flex", again.choose(.{}).mode.?.name());
    try std.testing.expect(again.choose(.{ .provider = "groq" }).mode == null);
    try std.testing.expectEqualStrings("the saved mode was cleared", (try again.setText(.provider, "nvidia")).?);
    try std.testing.expect(again.mode == null);
    // The model belongs to the selection: a new provider clears one
    // saved before it, and the same provider keeps its own.
    _ = try again.setText(.model, "claude-sonnet-4-6");
    _ = try again.setText(.provider, "groq");
    try std.testing.expect(again.model == null);
    _ = try again.setText(.model, "groq-model");
    _ = try again.setText(.provider, "groq");
    try std.testing.expectEqualStrings("groq-model", again.model.?);

    try std.testing.expectError(error.Settings, again.parseValue(.provider, "nope"));
    try std.testing.expectError(error.Settings, again.parseValue(.base_url, "https://user:secret@example.com/v1"));
    try std.testing.expectError(error.Settings, again.parseValue(.base_url, "file:///etc/passwd"));
    try std.testing.expectError(error.Settings, again.parseValue(.protocol, "grpc"));
    try std.testing.expectError(error.Settings, again.parseValue(.trace, "maybe"));
    try std.testing.expectError(error.Settings, again.parseValue(.stats, "maybe"));
    try std.testing.expectEqualStrings("auto", again.effective(.isolation).value.?);
    try std.testing.expectError(error.Settings, again.setText(.isolation, "unknown"));
    inline for (std.enums.values(Isolation)) |mode| {
        _ = try again.setText(.isolation, @tagName(mode));
        try again.load();
        try std.testing.expectEqual(mode, again.isolation.?);
    }
    _ = try again.unset(.isolation);
    try std.testing.expectEqualStrings("full", again.effective(.agy_approval).value.?);
    try std.testing.expectError(error.Settings, again.setText(.agy_approval, "always"));
    _ = try again.setText(.agy_approval, "ask");
    try again.load();
    try std.testing.expectEqual(AgyApproval.ask, again.agy_approval.?);
    _ = try again.unset(.agy_approval);
    try std.testing.expect(again.isolation == null);
    try std.testing.expectEqual(Skills.project, again.skillsChoice());
    try std.testing.expectError(error.Settings, again.setText(.skills, "personal"));
    for (std.enums.values(Skills)) |choice| {
        _ = try again.setText(.skills, @tagName(choice));
        try again.load();
        try std.testing.expectEqual(choice, again.skills.?);
    }
    try env.put("SAIREN_SKILLS", "all");
    try std.testing.expect(again.skillsChoice() == .all and again.skills == .off);
    try std.testing.expectEqualStrings("SAIREN_SKILLS", again.effective(.skills).source);
    _ = env.swapRemove("SAIREN_SKILLS");
    try std.testing.expect((try again.unset(.skills)).existed and again.skillsChoice() == .project);
    try std.testing.expectEqualStrings("auto", again.effective(.compaction).value.?);
    try std.testing.expectError(error.Settings, again.setText(.compaction, "unknown"));
    for (std.enums.values(Compaction)) |method| {
        _ = try again.setText(.compaction, @tagName(method));
        try again.load();
        try std.testing.expectEqual(method, again.compaction.?);
    }
    _ = try again.unset(.compaction);
    try again.load();
    try std.testing.expect(again.compaction == null);
    try std.testing.expect(again.statsEnabled());
    _ = try again.setText(.stats, "off");
    try again.load();
    try std.testing.expect(!again.statsEnabled() and again.trace == false);
    _ = try again.setText(Key.parse("stats-rate").?, "off");
    _ = try again.setText(.stats_headers, "off");
    try again.load();
    const display = again.statsDisplay();
    try std.testing.expect(!display.enabled and !display.rate and !display.headers and display.input and display.output and display.footer);
    try std.testing.expect((try again.unset(.stats)).existed and again.statsEnabled());
    try std.testing.expect(!again.statsDisplay().rate);
    try std.testing.expect((try again.unset(.stats_rate)).existed and again.statsDisplay().rate);
    try std.testing.expectError(error.Settings, again.parseValue(.notify, "maybe"));
    try std.testing.expectEqualStrings("on", again.effective(.notify).value.?);
    _ = try again.setText(.notify, "off");
    try again.load();
    try std.testing.expect(!again.notifyEnabled() and again.statsEnabled());
    try std.testing.expectEqualStrings("off", again.savedValue(.notify).?);
    try std.testing.expect((try again.unset(.notify)).existed and again.notifyEnabled());
    try std.testing.expectError(error.Settings, again.setText(.christmas, "maybe"));
    try env.put("SAIREN_CHRISTMAS", "1");
    try std.testing.expect(again.christmasEnabled());
    _ = try again.setText(.christmas, "off");
    try again.load();
    try std.testing.expectEqual(Christmas.off, again.christmas);
    try std.testing.expect(!again.christmasEnabled());
    try env.put("SAIREN_CHRISTMAS", "0");
    _ = try again.setText(.christmas, "on");
    try again.load();
    try std.testing.expect(again.christmasEnabled());
    _ = try again.setText(.secrets, "off");
    try again.load();
    try std.testing.expect(!again.secretsHidden());
    try std.testing.expect((try again.unset(.secrets)).existed and again.secretsHidden());
    // Saved as a boolean, so it has to load as one too.
    _ = try again.setText(.pet, "on");
    try again.load();
    try std.testing.expect(again.petEnabled());
    try std.testing.expect((try again.unset(.pet)).existed and !again.petEnabled());
    _ = try again.setText(.christmas, "auto");
    try again.load();
    try std.testing.expect(again.savedValue(.christmas) == null and !again.christmasEnabled());
    try env.put("SAIREN_CHRISTMAS", "1");
    _ = try again.setText(.christmas, "off");
    try std.testing.expect((try again.unset(.christmas)).existed);
    try std.testing.expect(again.christmasEnabled());
    // A theme is one of the predefined ids, and it belongs to the chat
    // rather than to a provider selection, so switching provider keeps it.
    try std.testing.expectError(error.Settings, again.parseValue(.theme, "chartreuse"));
    try std.testing.expectEqualStrings("terminal", again.effective(.theme).value.?);
    _ = try again.setText(.theme, "dracula");
    _ = try again.setText(.provider, "nvidia");
    try again.load();
    try std.testing.expectEqualStrings("dracula", again.theme.?);
    try std.testing.expect((try again.unset(.theme)).existed and again.theme == null);

    const broken = "{\"provider\":\"groq\",\"base_url\":\"https://example.com/v1\"}\n";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "config/settings.json", .data = broken });
    try std.testing.expectError(error.Settings, again.set(.trace, .{ .trace = true }));
    const after = try Io.Dir.cwd().readFileAlloc(std.testing.io, again.path, alloc, .limited(4096));
    try std.testing.expectEqualStrings(broken, after);
}

test "flags and environment beat saved settings as a whole selection" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var env = std.process.Environ.Map.init(alloc);
    var s = try Settings.init(alloc, std.testing.io, &env);
    s.base_url = "https://saved.example/v1";
    s.protocol = .responses;
    s.model = "saved-model";
    s.trace = false;

    var choice = s.choose(.{});
    try std.testing.expectEqualStrings("https://saved.example/v1", choice.base_url.?);
    try std.testing.expectEqual(auth.Protocol.responses, choice.protocol.?);
    try std.testing.expectEqualStrings("saved-model", choice.model.?);
    try std.testing.expect(!s.traceEnabled());

    // A saved endpoint never attaches itself to an explicit provider,
    // which is what stops it from receiving a catalog credential.
    choice = s.choose(.{ .provider = "groq" });
    try std.testing.expect(choice.base_url == null and choice.protocol == null and choice.model == null);
    choice = s.choose(.{ .base_url = "https://once.example/v1", .model = "once" });
    try std.testing.expect(choice.provider == null and choice.protocol == null);
    try std.testing.expectEqualStrings("once", choice.model.?);
    // An explicit protocol still refines the saved endpoint.
    choice = s.choose(.{ .protocol = .anthropic });
    try std.testing.expectEqual(auth.Protocol.anthropic, choice.protocol.?);

    try env.put("SAIREN_PROVIDER", "nvidia");
    try env.put("SAIREN_MODEL", "env-model");
    try env.put("SAIREN_TRACE", "1");
    choice = s.choose(.{});
    try std.testing.expect(choice.provider == null and choice.base_url == null and choice.model == null);
    try std.testing.expect(s.traceEnabled());
}

test "roles round-trip, and replace the parent's choice without mixing endpoints" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var env = std.process.Environ.Map.init(alloc);
    try env.put("SAIREN_CONFIG_DIR", try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}/config", .{tmp.sub_path}));
    var s = try Settings.init(alloc, std.testing.io, &env);
    try s.load();
    // The built-in roles need no file, can be replaced or turned off, and
    // come back.
    try std.testing.expectEqual(builtin_roles.len, s.roles.items.len);
    try std.testing.expect(std.mem.find(u8, try s.rolesPrompt(), "  designer — model picked to suit it: building") != null);
    for (builtin_roles) |role| _ = try s.parseRole(role.name, try std.json.parseFromSliceLeaky(std.json.Value, alloc, try std.json.Stringify.valueAlloc(alloc, .{ .description = role.description, .prompt = role.prompt }, .{}), .{}));
    try std.testing.expect(try s.unsetRole("scout"));
    try std.testing.expect(!try s.unsetRole("scout"));
    try s.load();
    try std.testing.expectEqual(builtin_roles.len - 1, s.roles.items.len);
    try s.resetRole("scout");
    try std.testing.expectError(error.Settings, s.resetRole("nope"));
    try std.testing.expectError(error.Settings, s.setText(.decider, "claude/opus"));
    _ = try s.setText(.decider, "laya/english");
    try s.load();
    try std.testing.expectEqualStrings("laya/english", s.decider.?);
    _ = try s.setText(.decider, "opencode/jev-1.16");
    try s.load();
    try std.testing.expectEqualStrings("opencode/jev-1.16", s.decider.?);

    try s.setRole(.{ .name = "fast", .model = "small" });
    try s.setRole(.{ .name = "deep", .model = "big", .provider = "groq", .mode = .{ .named = "flex" }, .description = "hard reviews" });
    try std.testing.expectError(error.Settings, s.setRole(.{ .name = "a b", .model = "m" }));
    try std.testing.expectError(error.Settings, s.setRole(.{ .name = "x", .model = "m", .provider = "nope" }));
    try std.testing.expectError(error.Settings, s.setRole(.{ .name = "x", .model = "auto" }));
    try s.setRole(.{ .name = "task", .model = "auto", .prompt = "Small edits.\nBe quick." });
    try s.load();
    try std.testing.expect(std.mem.find(u8, try s.rolesPrompt(), "  task — model picked to suit it: Small edits.\n") != null);
    try std.testing.expect(try s.unsetRole("task"));
    // An unrelated write keeps them.
    _ = try s.setText(.trace, "off");
    try s.load();
    try std.testing.expectEqual(2 + builtin_roles.len, s.roles.items.len);
    try std.testing.expect(std.mem.find(u8, try s.rolesPrompt(), "  deep — big: hard reviews") != null);

    const custom: auth.Auth.Choice = .{ .base_url = "http://x/v1", .protocol = .responses, .model = "m", .mode = .none };
    const fast = roleChoice(try s.findRole("fast"), custom);
    try std.testing.expectEqualStrings("http://x/v1", fast.base_url.?);
    try std.testing.expectEqualStrings("small", fast.model.?);
    const deep = roleChoice(try s.findRole("deep"), custom);
    try std.testing.expect(deep.base_url == null and deep.protocol == null and eql(deep.mode.?.name(), "flex"));
    const same: auth.Auth.Choice = .{ .provider = "groq", .base_url = "http://gateway/v1", .model = "m", .mode = .{ .named = "flex" } };
    try std.testing.expectEqualStrings("http://gateway/v1", roleChoice(try s.findRole("deep"), same).base_url.?);
    try std.testing.expect(roleChoice(try s.findRole("fast"), same).mode.? == .none);

    try std.testing.expect(try s.unsetRole("fast"));
    try std.testing.expect(!try s.unsetRole("fast"));
    try s.load();
    try std.testing.expectError(error.Settings, s.findRole("fast"));
    try std.testing.expect(std.mem.find(u8, s.message, "choose from: default, deep") != null);

    // Default is the selection itself. It can't be set, removed or reset
    // as another role, and an old entry under that name doesn't become a
    // second default or make the whole file invalid.
    try std.testing.expectError(error.Settings, s.setRole(.{ .name = "default", .model = "other" }));
    try std.testing.expectError(error.Settings, s.unsetRole("default"));
    try std.testing.expectError(error.Settings, s.resetRole("default"));
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "config/settings.json",
        .data = "{\"provider\":\"groq\",\"model\":\"g-1\",\"roles\":{\"default\":{\"model\":\"other\"},\"fast\":{\"model\":\"small\"}}}",
    });
    try s.load();
    try std.testing.expectEqualStrings("g-1", s.model.?);
    for (s.roles.items) |role| try std.testing.expect(!eql(role.name, "default"));
    try std.testing.expect(std.mem.find(u8, try s.rolesPrompt(), "default") == null);
    try std.testing.expect(try s.unsetRole("default"));
    try s.load();
    try std.testing.expectEqualStrings("small", (try s.findRole("fast")).model);
}

test "classify settings persist, validate, and yield to environment overrides" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena.allocator());
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("SAIREN_CONFIG_DIR", try std.fs.path.join(arena.allocator(), &.{ base, "config" }));

    var s = try Settings.init(arena.allocator(), std.testing.io, &env);
    try s.load();
    // Tool classification labels execute rows out of the box.
    try std.testing.expect(s.classifyEnabled());
    try std.testing.expectEqualStrings("on", s.effective(.classify).value.?);
    try std.testing.expectEqualStrings("", s.classifyProvider());
    try std.testing.expectEqualStrings("", s.classifyModel());

    _ = try s.setText(.classify, "off");
    try s.load();
    try std.testing.expect(!s.classifyEnabled());
    _ = try s.setText(.classify, "on");
    _ = try s.setText(.classify_provider, "groq");
    _ = try s.setText(.classify_model, "fast-model");
    try s.load();
    try std.testing.expect(s.classifyEnabled());
    try std.testing.expectEqualStrings("groq", s.classifyProvider());
    try std.testing.expectEqualStrings("fast-model", s.classifyModel());
    try std.testing.expectEqualStrings("on", s.effective(.classify).value.?);
    try std.testing.expectError(error.Settings, s.setText(.classify_provider, "no-such-provider"));
    try std.testing.expectError(error.Settings, s.setText(.classify_model, " padded "));

    try env.put("SAIREN_CLASSIFY", "0");
    try env.put("SAIREN_CLASSIFY_MODEL", "override-model");
    try std.testing.expect(!s.classifyEnabled());
    try std.testing.expectEqualStrings("override-model", s.classifyModel());
    try std.testing.expectEqualStrings("SAIREN_CLASSIFY", s.effective(.classify).source);

    try env.put("SAIREN_DECIDER", "off");
    try std.testing.expectEqualStrings("off", s.deciderValue());
    try std.testing.expectEqualStrings("SAIREN_DECIDER", s.effective(.decider).source);
    _ = env.swapRemove("SAIREN_DECIDER");

    _ = env.swapRemove("SAIREN_CLASSIFY");
    _ = env.swapRemove("SAIREN_CLASSIFY_MODEL");
    try std.testing.expect((try s.unset(.classify)).existed);
    try std.testing.expect((try s.unset(.classify_provider)).existed);
    try std.testing.expect((try s.unset(.classify_model)).existed);
    try s.load();
    try std.testing.expect(s.classifyEnabled());
}
