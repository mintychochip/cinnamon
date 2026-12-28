//! User defaults in `settings.json`, shared by startup, `mcode settings`,
//! and `/settings`. Credentials deliberately stay in `auth.json`.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const auth = @import("auth.zig");
const config_file = @import("config.zig");

pub const Key = enum {
    provider,
    model,
    base_url,
    protocol,
    trace,

    pub fn parse(text: []const u8) ?Key {
        if (std.mem.eql(u8, text, "base-url")) return .base_url;
        return std.meta.stringToEnum(Key, text);
    }

    pub fn name(key: Key) []const u8 {
        return if (key == .base_url) "base-url" else @tagName(key);
    }
};

pub const keys = [_]Key{ .provider, .model, .base_url, .protocol, .trace };

const Value = union(enum) {
    text: []const u8,
    protocol: auth.Protocol,
    trace: bool,

    fn display(value: Value) []const u8 {
        return switch (value) {
            .text => |text| text,
            .protocol => |protocol| @tagName(protocol),
            .trace => |on| if (on) "on" else "off",
        };
    }
};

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
    trace: ?bool = null,
    /// Keys this version doesn't know, kept intact across writes so a
    /// newer mcode's settings survive an older binary editing one value.
    extra: std.json.ObjectMap = .empty,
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
        s.provider = null;
        s.model = null;
        s.base_url = null;
        s.protocol = null;
        s.trace = null;
        s.extra = .empty;

        const text = Io.Dir.cwd().readFileAlloc(s.io, s.path, s.arena, .limited(1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound => return,
            else => |e| return s.fail("can't read settings file {s}: {t}", .{ s.path, e }),
        };
        const root = std.json.parseFromSliceLeaky(std.json.Value, s.arena, text, .{}) catch
            return s.invalid("the file isn't valid JSON", .{});
        if (root != .object) return s.invalid("the top level must be a JSON object", .{});

        var seen: [keys.len]bool = @splat(false);
        var it = root.object.iterator();
        while (it.next()) |entry| {
            const key = Key.parse(entry.key_ptr.*) orelse {
                try s.extra.put(s.arena, entry.key_ptr.*, entry.value_ptr.*);
                continue;
            };
            if (seen[@backingInt(key)])
                return s.invalid("{s} is set more than once", .{key.name()});
            seen[@backingInt(key)] = true;
            const value = entry.value_ptr.*;
            if (value == .null) continue;
            if (key == .trace) {
                if (value != .bool) return s.invalid("trace must be true or false", .{});
                s.trace = value.bool;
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

    fn save(s: *Settings) !void {
        var object: std.json.ObjectMap = .empty;
        if (s.provider) |value| try object.put(s.arena, "provider", .{ .string = value });
        if (s.model) |value| try object.put(s.arena, "model", .{ .string = value });
        if (s.base_url) |value| try object.put(s.arena, "base_url", .{ .string = value });
        if (s.protocol) |value| try object.put(s.arena, "protocol", .{ .string = @tagName(value) });
        if (s.trace) |value| try object.put(s.arena, "trace", .{ .bool = value });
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
            .trace => s.trace = value.trace,
        }
    }

    fn clear(s: *Settings, key: Key) bool {
        const existed = switch (key) {
            .provider => s.provider != null,
            .model => s.model != null,
            .base_url => s.base_url != null,
            .protocol => s.protocol != null,
            .trace => s.trace != null,
        };
        switch (key) {
            .provider => s.provider = null,
            .model => s.model = null,
            .base_url => s.base_url = null,
            .protocol => s.protocol = null,
            .trace => s.trace = null,
        }
        return existed;
    }

    fn parseValue(s: *Settings, key: Key, text: []const u8) !Value {
        switch (key) {
            .provider => {
                if (auth.find(text) == null)
                    return s.fail("unknown provider \"{s}\"; run mcode providers", .{shown(text)});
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
            .trace => {
                inline for (.{ "on", "true", "1", "yes" }) |word|
                    if (std.mem.eql(u8, text, word)) return .{ .trace = true };
                inline for (.{ "off", "false", "0", "no" }) |word|
                    if (std.mem.eql(u8, text, word)) return .{ .trace = false };
                return s.fail("trace must be on or off", .{});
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
        if (s.env.get("MCODE_PROVIDER") != null or s.env.get("MCODE_BASE_URL") != null) return launch;
        var result = launch;
        if (result.model == null and s.env.get("MCODE_MODEL") == null)
            result.model = s.model;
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
            .trace => if (s.trace) |on| if (on) "on" else "off" else null,
        };
    }

    pub fn traceEnabled(s: *const Settings) bool {
        if (s.env.get("MCODE_TRACE")) |value| return !std.mem.eql(u8, value, "0");
        return s.trace orelse true;
    }

    pub fn effective(s: *const Settings, key: Key) Effective {
        const env_base = s.env.get("MCODE_BASE_URL");
        const env_provider = s.env.get("MCODE_PROVIDER");
        const custom = env_base != null or (env_provider == null and s.base_url != null);
        return switch (key) {
            .provider => if (env_base != null)
                .{ .source = "custom endpoint" }
            else if (env_provider) |value|
                .{ .value = shown(value), .source = "MCODE_PROVIDER" }
            else if (s.provider) |value|
                .{ .value = value, .source = "saved" }
            else
                .{ .source = if (custom) "custom endpoint" else "login default" },
            .model => if (s.env.get("MCODE_MODEL")) |value|
                .{ .value = shown(value), .source = "MCODE_MODEL" }
            else if (env_base != null or env_provider != null)
                .{ .source = if (s.model != null) "saved value ignored for this selection" else if (custom) "required for the custom endpoint" else "provider default" }
            else if (s.model) |value|
                .{ .value = value, .source = "saved" }
            else
                .{ .source = if (custom) "required for the custom endpoint" else "provider default" },
            .base_url => if (env_base) |value|
                .{ .value = safeUrl(value) orelse "<private or invalid URL>", .source = "MCODE_BASE_URL" }
            else if (env_provider != null)
                .{ .source = if (s.base_url != null) "saved value ignored while MCODE_PROVIDER is set" else "provider default" }
            else if (s.base_url) |value|
                .{ .value = value, .source = "saved" }
            else
                .{ .source = "provider default" },
            .protocol => if (env_base == null and env_provider == null and s.protocol != null)
                .{ .value = @tagName(s.protocol.?), .source = "saved · custom only" }
            else
                .{ .value = "chat", .source = "default · custom only" },
            .trace => if (s.env.get("MCODE_TRACE")) |value|
                .{ .value = if (std.mem.eql(u8, value, "0")) "off" else "on", .source = "MCODE_TRACE" }
            else if (s.trace) |on|
                .{ .value = if (on) "on" else "off", .source = "saved" }
            else
                .{ .value = "on", .source = "default" },
        };
    }

    /// The catalog provider settings or the environment select, for the
    /// marker in `mcode providers`. Null means a custom endpoint or the
    /// login default decides.
    pub fn selectedProvider(s: *const Settings) ?[]const u8 {
        if (s.env.get("MCODE_BASE_URL") != null) return null;
        if (s.env.get("MCODE_PROVIDER")) |id| return id;
        return s.provider;
    }

    pub fn customEndpoint(s: *const Settings) bool {
        return s.env.get("MCODE_BASE_URL") != null or
            (s.env.get("MCODE_PROVIDER") == null and s.base_url != null);
    }

    pub fn override(s: *const Settings, key: Key) ?[]const u8 {
        const selection: ?[]const u8 = if (s.env.get("MCODE_BASE_URL") != null)
            "MCODE_BASE_URL"
        else if (s.env.get("MCODE_PROVIDER") != null)
            "MCODE_PROVIDER"
        else
            null;
        return switch (key) {
            .provider, .base_url, .protocol => selection,
            .model => if (s.env.get("MCODE_MODEL") != null) "MCODE_MODEL" else selection,
            .trace => if (s.env.get("MCODE_TRACE") != null) "MCODE_TRACE" else null,
        };
    }

    fn locked(s: *Settings) !Io.File {
        return config_file.lock(s.arena, s.io, s.path) catch |err|
            return s.fail("can't lock settings file {s}: {t}", .{ s.path, err });
    }

    pub const Change = struct { existed: bool, note: ?[]const u8 = null };

    /// Returns a note about a selection this change replaced, if any.
    fn set(s: *Settings, key: Key, value: Value) !?[]const u8 {
        const lock = try s.locked();
        defer lock.close(s.io);
        try s.load();
        var note: ?[]const u8 = null;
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
        } else if (key == .base_url and (s.base_url == null or !eql(s.base_url.?, value.text))) {
            if (s.provider != null and s.model != null)
                note = "the saved provider and model were cleared"
            else if (s.provider != null)
                note = "the saved provider was cleared"
            else if (s.model != null)
                note = "the saved model was cleared";
            s.provider = null;
            s.model = null;
        }
        s.assign(key, value);
        try s.save();
        return note;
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
        if ((key == .provider or key == .base_url) and s.model != null) {
            s.model = null;
            change.note = "the saved model was cleared";
        }
        try s.save();
        return change;
    }

    /// Save a catalog choice as one transaction. A provider model can't
    /// land on the endpoint it replaced, and a custom model can't land
    /// on an endpoint somebody changed while its catalog was loading.
    pub fn selectModel(s: *Settings, provider: ?[]const u8, base_url: ?[]const u8, model_text: []const u8) !void {
        const model = (try s.parseValue(.model, model_text)).text;
        const chosen = if (provider) |id| (try s.parseValue(.provider, id)).text else null;
        const lock = try s.locked();
        defer lock.close(s.io);
        try s.load();
        if (chosen) |id| {
            s.provider = id;
            s.base_url = null;
            s.protocol = null;
        } else if (base_url == null or s.base_url == null or !eql(s.base_url.?, base_url.?)) {
            return s.fail("the saved endpoint changed while its models were loading; open Settings again", .{});
        }
        s.model = model;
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
        try s.save();
    }
};

fn displayable(text: []const u8) bool {
    if (!std.unicode.utf8ValidateSlice(text)) return false;
    for (text) |c| if (c < 0x20 or c == 0x7f) return false;
    return true;
}

fn shown(text: []const u8) []const u8 {
    return if (displayable(text)) text else "<invalid>";
}

/// A custom endpoint mcode is willing to save or print. The key for one
/// belongs in MCODE_API_KEY, never in the URL, where it would end up in
/// the settings file and in every listing of it.
fn safeUrl(text: []const u8) ?[]const u8 {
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
        try ui.err.print("mcode: {s}\n", .{message});
        if (hint) try ui.err.writeAll("Try mcode settings --help.\n");
        try ui.err.flush();
        return status;
    }
};

/// `mcode settings [list|get <key>|set <key> <value>|unset <key>]`.
/// Chat gets the overlay in settings_overlay.zig instead of text.
pub fn run(s: *Settings, args: []const []const u8, out: *Io.Writer, err: *Io.Writer) !u8 {
    const ui: Ui = .{ .out = out, .err = err };
    if (args.len == 1 and (eql(args[0], "--help") or eql(args[0], "-h") or eql(args[0], "help")))
        return help(s, ui);
    if (args.len == 0 or (args.len == 1 and eql(args[0], "list"))) {
        s.load() catch return ui.problem(s.message, 1, false);
        return list(s, ui);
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
    return ui.problem("usage: mcode settings [list] | get <key> | set <key> <value> | unset <key>", 2, true);
}

fn unknownKey(s: *Settings, text: []const u8) ![]const u8 {
    return std.fmt.allocPrint(s.arena, "unknown setting \"{s}\"; use provider, model, base-url, protocol, or trace", .{shown(text)});
}

fn list(s: *Settings, ui: Ui) !u8 {
    for (keys) |key| {
        const effective = s.effective(key);
        try ui.out.print("{s:<10} {s:<28} ({s})\n", .{
            key.name(), effective.value orelse "-", effective.source,
        });
    }
    try ui.out.print("\nFile: {s}\nChange one with mcode settings set <key> <value>, or clear it with unset <key>.\n", .{s.path});
    try ui.out.flush();
    return 0;
}

fn help(s: *Settings, ui: Ui) !u8 {
    try ui.out.writeAll(
        \\Usage: mcode settings [list]
        \\       mcode settings get <key>
        \\       mcode settings set <key> <value>
        \\       mcode settings unset <key>
        \\
        \\  provider   catalog provider id (mcode providers)
        \\  model      model name, saved for the current provider or endpoint
        \\  base-url   custom http(s) endpoint, replacing the provider
        \\  protocol   chat, anthropic, or responses, for a custom endpoint
        \\  trace      on or off
        \\
        \\Changing the provider or endpoint clears a model saved for the old
        \\one. Flags and MCODE_PROVIDER, MCODE_MODEL, MCODE_BASE_URL, and
        \\MCODE_TRACE win over saved values for one run. Keys and other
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

test "settings persist, keep unknown keys, and reject invalid files intact" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var env = std.process.Environ.Map.init(alloc);
    const dir = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}/config", .{tmp.sub_path});
    try env.put("MCODE_CONFIG_DIR", dir);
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

    try env.put("MCODE_PROVIDER", "nvidia");
    try env.put("MCODE_MODEL", "env-model");
    try env.put("MCODE_TRACE", "1");
    choice = s.choose(.{});
    try std.testing.expect(choice.provider == null and choice.base_url == null and choice.model == null);
    try std.testing.expect(s.traceEnabled());
}
