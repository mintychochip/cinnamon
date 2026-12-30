//! Keys and passwords in the composer. One that's pasted or typed is swapped
//! for a marker such as `[Secret GitHub token, hidden; scripts can use
//! $SECRET_7F3A2C]` before it can reach the model, the prompt history or a
//! saved session. The value stays in this process: scripts get it as that
//! variable, and tool output has it swapped for the marker again.
//!
//! Detection prefers known key formats to guesses, so it misses secrets that
//! look like ordinary words. It's a guard against accidents, not a sandbox: a
//! script that encodes a value can still print it.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Str = []const u8;
const tui = @import("tui");

pub const Secret = struct { name: Str, label: Str, value: Str };

/// Shorter values would match ordinary text in tool output.
const min_value = 8;
const max_secrets = 64;

pub const Store = struct {
    gpa: Allocator,
    io: Io,
    /// What a script would inherit without any secrets.
    base: *const std.process.Environ.Map,
    /// The saved setting; it can change while the session runs.
    setting: ?*const ?bool = null,
    items: std.ArrayList(Secret) = .empty,
    env: ?std.process.Environ.Map = null,

    pub fn deinit(s: *Store) void {
        for (s.items.items) |item| {
            std.crypto.secureZero(u8, @constCast(item.value));
            s.gpa.free(item.name);
            s.gpa.free(item.label);
            s.gpa.free(item.value);
        }
        s.items.deinit(s.gpa);
        if (s.env) |*env| env.deinit();
        if (active == s) active = null;
    }

    pub fn filter(s: *Store) tui.SecretFilter {
        return .{ .ctx = s, .run = run };
    }

    fn run(ctx: *anyopaque, gpa: Allocator, text: Str) anyerror!?[]u8 {
        const s: *Store = @ptrCast(@alignCast(ctx));
        const on = if (s.setting) |setting| setting.* orelse true else true;
        return if (on) s.redact(gpa, text) else null;
    }

    /// `text` with each secret kept and replaced by its marker, or null when
    /// there's nothing to hide. The caller owns it.
    pub fn redact(s: *Store, gpa: Allocator, text: Str) !?[]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        var from: usize = 0;
        while (find(text, from)) |hit| {
            const secret = try s.keep(hit.label, text[hit.start..hit.end]) orelse break;
            try out.appendSlice(gpa, text[from..hit.start]);
            try writeMarker(gpa, &out, secret);
            from = hit.end;
        }
        if (from == 0) return null;
        try out.appendSlice(gpa, text[from..]);
        return try out.toOwnedSlice(gpa);
    }

    /// The same value keeps its name. Null once there are too many.
    fn keep(s: *Store, label: Str, value: Str) !?Secret {
        for (s.items.items) |item| if (std.mem.eql(u8, item.value, value)) return item;
        if (s.items.items.len == max_secrets) return null;
        // Random rather than numbered: a resumed conversation can name a
        // variable from an earlier process, and mustn't get another key.
        var id: [3]u8 = undefined;
        s.io.random(&id);
        const name = try std.fmt.allocPrint(s.gpa, "SECRET_{s}", .{std.fmt.bytesToHex(id, .upper)});
        defer s.gpa.free(name);
        return try s.add(.{ .name = name, .label = label, .value = value });
    }

    /// A subagent finds its parent's secrets in the environment, so its own
    /// tool output is scrubbed too.
    pub fn adopt(s: *Store) !void {
        for (s.base.keys(), s.base.values()) |name, value| {
            if (name.len != "SECRET_".len + 6 or !std.mem.startsWith(u8, name, "SECRET_")) continue;
            for (name["SECRET_".len..]) |c| {
                if (!std.ascii.isDigit(c) and (c < 'A' or c > 'F')) break;
            } else if (value.len >= min_value) _ = try s.add(.{ .name = name, .label = "value", .value = value });
        }
    }

    /// Also takes back what `/reload` carried over.
    pub fn add(s: *Store, secret: Secret) !Secret {
        if (s.env == null) s.env = try s.base.clone(s.gpa);
        const name = try s.gpa.dupe(u8, secret.name);
        errdefer s.gpa.free(name);
        const label = try s.gpa.dupe(u8, secret.label);
        errdefer s.gpa.free(label);
        const value = try s.gpa.dupe(u8, secret.value);
        errdefer s.gpa.free(value);
        try s.items.ensureUnusedCapacity(s.gpa, 1);
        try s.env.?.put(name, value);
        const kept: Secret = .{ .name = name, .label = label, .value = value };
        s.items.appendAssumeCapacity(kept);
        return kept;
    }
};

/// The interactive session's store, or what a subagent adopted.
pub var active: ?*Store = null;

/// What a script should run with; null inherits as usual.
pub fn environment() ?*const std.process.Environ.Map {
    const s = active orelse return null;
    return if (s.env) |*env| env else null;
}

/// `text` with every kept value replaced by its marker.
pub fn scrub(arena: Allocator, text: Str) !Str {
    const s = active orelse return text;
    var result = text;
    for (s.items.items) |item| {
        if (item.value.len < min_value or std.mem.find(u8, result, item.value) == null) continue;
        var marker: std.ArrayList(u8) = .empty;
        try writeMarker(arena, &marker, item);
        result = try std.mem.replaceOwned(u8, arena, result, item.value, marker.items);
    }
    return result;
}

/// `text` with markers turned back into values, for a command the user runs.
pub fn reveal(arena: Allocator, text: Str) !Str {
    const s = active orelse return text;
    var result = text;
    for (s.items.items) |item| {
        var marker: std.ArrayList(u8) = .empty;
        try writeMarker(arena, &marker, item);
        if (std.mem.find(u8, result, marker.items) == null) continue;
        result = try std.mem.replaceOwned(u8, arena, result, marker.items, item.value);
    }
    return result;
}

fn writeMarker(gpa: Allocator, out: *std.ArrayList(u8), secret: Secret) !void {
    try out.print(gpa, tui.secret_open ++ "{s}" ++ tui.secret_middle ++ "{s}]", .{ secret.label, secret.name });
}

const Hit = struct { start: usize, end: usize, label: Str };

const Prefix = struct {
    text: Str,
    label: Str,
    /// Characters after the prefix, at least.
    min: usize = 20,
    /// Dots join the parts of a few formats and end a sentence in others.
    dots: bool = false,
};

/// The first match wins, so a longer prefix goes before a shorter one.
const prefixes = [_]Prefix{
    .{ .text = "sk-ant-", .label = "Anthropic API key" },
    .{ .text = "sk-or-", .label = "OpenRouter API key" },
    .{ .text = "sk-", .label = "OpenAI API key" },
    .{ .text = "gsk_", .label = "Groq API key" },
    .{ .text = "xai-", .label = "xAI API key" },
    .{ .text = "nvapi-", .label = "NVIDIA API key" },
    .{ .text = "AIza", .label = "Google API key", .min = 30 },
    .{ .text = "ya29.", .label = "Google token" },
    .{ .text = "hf_", .label = "Hugging Face token" },
    .{ .text = "github_pat_", .label = "GitHub token" },
    .{ .text = "ghp_", .label = "GitHub token" },
    .{ .text = "gho_", .label = "GitHub token" },
    .{ .text = "ghu_", .label = "GitHub token" },
    .{ .text = "ghs_", .label = "GitHub token" },
    .{ .text = "ghr_", .label = "GitHub token" },
    .{ .text = "glpat-", .label = "GitLab token", .min = 16 },
    .{ .text = "xoxb-", .label = "Slack token" },
    .{ .text = "xoxp-", .label = "Slack token" },
    .{ .text = "xoxa-", .label = "Slack token" },
    .{ .text = "xapp-", .label = "Slack token" },
    .{ .text = "sk_live_", .label = "Stripe key", .min = 16 },
    .{ .text = "sk_test_", .label = "Stripe key", .min = 16 },
    .{ .text = "rk_live_", .label = "Stripe key", .min = 16 },
    .{ .text = "whsec_", .label = "Stripe key", .min = 16 },
    .{ .text = "npm_", .label = "npm token", .min = 30 },
    .{ .text = "pypi-", .label = "PyPI token", .min = 40 },
    .{ .text = "SG.", .label = "SendGrid key", .min = 40, .dots = true },
    .{ .text = "dop_v1_", .label = "DigitalOcean token", .min = 40 },
    .{ .text = "shpat_", .label = "Shopify token" },
    .{ .text = "tskey-", .label = "Tailscale key" },
    .{ .text = "AGE-SECRET-KEY-1", .label = "age key", .min = 40 },
};

/// Names whose value is worth hiding, matched without case, `_` or `-`.
const names = [_][2]Str{
    .{ "password", "password" },    .{ "passwd", "password" },        .{ "apikey", "API key" },
    .{ "accesskey", "access key" }, .{ "privatekey", "private key" }, .{ "secret", "secret" },
    .{ "authkey", "key" },          .{ "token", "token" },            .{ "credential", "credential" },
    .{ "encryptionkey", "key" },    .{ "signingkey", "key" },
};

/// The first secret at or after `from`.
fn find(text: Str, from: usize) ?Hit {
    var i = from;
    while (i < text.len) : (i += 1) {
        if (text[i] == '[') {
            const marker = tui.secretMarker(text[i..]);
            if (marker > 0) {
                i += marker - 1;
                continue;
            }
        }
        if (i > 0 and wordy(text[i - 1])) {
            // Only separators can start something in the middle of a word.
            if (text[i] == ':' or text[i] == '=') if (assigned(text, i)) |hit| return hit;
            if (text[i] == ':') if (urlPassword(text, i)) |hit| return hit;
            continue;
        }
        if (pem(text, i) orelse known(text, i) orelse aws(text, i) orelse jwt(text, i) orelse bearer(text, i)) |hit| return hit;
        // `"api_key": "…"` has a quote before its colon.
        if (text[i] == ':' or text[i] == '=') if (assigned(text, i)) |hit| return hit;
    }
    return null;
}

fn wordy(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-';
}

fn runEnd(text: Str, from: usize, extra: Str) usize {
    var end = from;
    while (end < text.len and (wordy(text[end]) or std.mem.findScalar(u8, extra, text[end]) != null)) end += 1;
    return end;
}

/// Real keys are random enough to hold a digit; `sk-learn-…` isn't.
fn mixed(value: Str) bool {
    var digit = false;
    var letter = false;
    for (value) |c| {
        digit = digit or std.ascii.isDigit(c);
        letter = letter or std.ascii.isAlphabetic(c);
    }
    return digit and letter;
}

fn varied(value: Str) bool {
    var seen: [256]bool = @splat(false);
    var count: usize = 0;
    for (value) |c| {
        if (!seen[c]) count += 1;
        seen[c] = true;
    }
    return count >= 8;
}

fn known(text: Str, i: usize) ?Hit {
    for (prefixes) |p| {
        if (!std.mem.startsWith(u8, text[i..], p.text)) continue;
        const start = i + p.text.len;
        const end = runEnd(text, start, if (p.dots) "." else "");
        if (end - start < p.min or !mixed(text[start..end]) or !varied(text[start..end])) return null;
        return .{ .start = i, .end = end, .label = p.label };
    }
    return null;
}

/// The id is public by design, but it travels with the key.
fn aws(text: Str, i: usize) ?Hit {
    if (!std.mem.startsWith(u8, text[i..], "AKIA") and !std.mem.startsWith(u8, text[i..], "ASIA")) return null;
    const end = runEnd(text, i, "");
    if (end - i != 20) return null;
    for (text[i..end]) |c| if (!std.ascii.isUpper(c) and !std.ascii.isDigit(c)) return null;
    return .{ .start = i, .end = end, .label = "AWS access key" };
}

fn jwt(text: Str, i: usize) ?Hit {
    if (!std.mem.startsWith(u8, text[i..], "eyJ")) return null;
    const header = runEnd(text, i, "");
    if (header - i < 10 or header >= text.len or text[header] != '.') return null;
    const body = runEnd(text, header + 1, "");
    if (body - header < 10 or body >= text.len or text[body] != '.') return null;
    const end = runEnd(text, body + 1, "");
    return if (end - body < 10) null else .{ .start = i, .end = end, .label = "JSON web token" };
}

fn bearer(text: Str, i: usize) ?Hit {
    const word = "bearer ";
    if (!std.ascii.startsWithIgnoreCase(text[i..], word)) return null;
    const start = i + word.len;
    if (known(text, start) orelse jwt(text, start)) |hit| return hit;
    const end = runEnd(text, start, "./+=~");
    if (end - start < 20 or !mixed(text[start..end]) or !varied(text[start..end])) return null;
    return .{ .start = start, .end = end, .label = "bearer token" };
}

fn pem(text: Str, i: usize) ?Hit {
    if (!std.mem.startsWith(u8, text[i..], "-----BEGIN ")) return null;
    const line = std.mem.findPos(u8, text, i + 11, "-----") orelse return null;
    if (std.mem.find(u8, text[i..line], "PRIVATE KEY") == null or std.mem.findScalar(u8, text[i..line], '\n') != null) return null;
    // Without its end, the rest of the text may still be the key.
    const footer = std.mem.findPos(u8, text, line, "-----END ") orelse return .{ .start = i, .end = text.len, .label = "private key" };
    const end = std.mem.findPos(u8, text, footer + 9, "-----") orelse return .{ .start = i, .end = text.len, .label = "private key" };
    return .{ .start = i, .end = end + 5, .label = "private key" };
}

/// `NAME=value`, `name: value` and `"name": "value"`, from the separator.
/// Code such as `token = getToken()` has no literal to hide.
fn assigned(text: Str, at: usize) ?Hit {
    var name_end = at;
    while (name_end > 0 and (text[name_end - 1] == ' ' or text[name_end - 1] == '"' or text[name_end - 1] == '\'')) name_end -= 1;
    var name_start = name_end;
    while (name_start > 0 and wordy(text[name_start - 1])) name_start -= 1;
    var buffer: [64]u8 = undefined;
    var len: usize = 0;
    for (text[name_start..name_end]) |c| {
        if (c == '_' or c == '-') continue;
        if (len == buffer.len) return null;
        buffer[len] = std.ascii.toLower(c);
        len += 1;
    }
    const label = for (names) |pair| {
        if (std.mem.endsWith(u8, buffer[0..len], pair[0])) break pair[1];
    } else return null;

    var start = at + 1;
    while (start < text.len and text[start] == ' ') start += 1;
    const quote: ?u8 = if (start < text.len and (text[start] == '"' or text[start] == '\'')) text[start] else null;
    if (quote != null) start += 1;
    if (known(text, start) orelse aws(text, start) orelse jwt(text, start) orelse pem(text, start)) |hit| return hit;
    const password = std.mem.eql(u8, label, "password");
    const end = if (password and quote != null)
        std.mem.findAnyPos(u8, text, start, &.{ quote.?, '\n' }) orelse return null
    else
        runEnd(text, start, if (password) "/+=~!@#%^&*.?" else "/+=~");
    if (end < text.len and std.mem.findScalar(u8, " \t\r\n\"',;", text[end]) == null) return null;
    const value = text[start..end];
    if (value.len < @as(usize, if (password) min_value else 16) or !mixed(value) or (!password and !varied(value))) return null;
    return .{ .start = start, .end = end, .label = label };
}

/// The password in `scheme://user:password@host`, from its colon.
fn urlPassword(text: Str, at: usize) ?Hit {
    var user = at;
    while (user > 0 and (wordy(text[user - 1]) or text[user - 1] == '.')) user -= 1;
    if (user == at or !std.mem.endsWith(u8, text[0..user], "://")) return null;
    const end = std.mem.findAnyPos(u8, text, at + 1, "@/ \t\r\n\"'<>") orelse return null;
    if (text[end] != '@' or end - at - 1 < min_value) return null;
    // `$PASSWORD`, `{password}` and the like stand for a value.
    if (std.mem.findAny(u8, text[at + 1 .. end], "${}[]") != null) return null;
    return .{ .start = at + 1, .end = end, .label = "password" };
}

const testing = std.testing;

fn testStore(env: *const std.process.Environ.Map) Store {
    return .{ .gpa = testing.allocator, .io = testing.io, .base = env };
}

test "known keys, assignments and private keys are found, ordinary text isn't" {
    const hidden = [_][3]Str{
        .{ "use sk-ant-api03-Ab12Cd34Ef56Gh78Ij90Kl please", "sk-ant-api03-Ab12Cd34Ef56Gh78Ij90Kl", "Anthropic API key" },
        .{ "sk-proj-Ab12Cd34Ef56Gh78Ij90Kl.", "sk-proj-Ab12Cd34Ef56Gh78Ij90Kl", "OpenAI API key" },
        .{ "(ghp_Ab12Cd34Ef56Gh78Ij90KlMn12Op34Qr56St)", "ghp_Ab12Cd34Ef56Gh78Ij90KlMn12Op34Qr56St", "GitHub token" },
        .{ "OPENAI_API_KEY=sk-Ab12Cd34Ef56Gh78Ij90Kl\n", "sk-Ab12Cd34Ef56Gh78Ij90Kl", "OpenAI API key" },
        .{ "id AKIAIOSFODNN7EXAMPLE ok", "AKIAIOSFODNN7EXAMPLE", "AWS access key" },
        .{ "AWS_SECRET_ACCESS_KEY=wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY", "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY", "access key" },
        .{ "{\"client_secret\": \"a1b2c3d4e5f6g7h8i9\"}", "a1b2c3d4e5f6g7h8i9", "secret" },
        .{ "password: hunter2hunter2!", "hunter2hunter2!", "password" },
        .{ "db_password = 'two words 4 me'", "two words 4 me", "password" },
        .{ "postgres://app:s3cretpass@db/x", "s3cretpass", "password" },
        .{ "-H 'Authorization: Bearer abcdef0123456789abcdef'", "abcdef0123456789abcdef", "bearer token" },
        .{ "t eyJhbGciOiJI.eyJzdWIiOiIx.SflKxwRJSMeK z", "eyJhbGciOiJI.eyJzdWIiOiIx.SflKxwRJSMeK", "JSON web token" },
        .{ "a\n-----BEGIN RSA PRIVATE KEY-----\nMII\n-----END RSA PRIVATE KEY-----\nb", "-----BEGIN RSA PRIVATE KEY-----\nMII\n-----END RSA PRIVATE KEY-----", "private key" },
    };
    for (hidden) |case| {
        const hit = find(case[0], 0) orelse {
            std.debug.print("missed: {s}\n", .{case[0]});
            return error.TestUnexpectedResult;
        };
        try testing.expectEqualStrings(case[1], case[0][hit.start..hit.end]);
        try testing.expectEqualStrings(case[2], hit.label);
    }
    for ([_]Str{
        "install sk-learn-contrib-something-long-name",
        "sk-xxxxxxxxxxxxxxxxxxxxxxxx1",
        "api_key = os.environ[\"OPENAI_API_KEY\"]",
        "token = getTokenFromStore1234()",
        "const secretKey = process.env.STRIPE_KEY_2024",
        "max_tokens=4096 and tokens: 1234567890123456",
        "cache_key: 3f2a9c1b8d7e6f5a4b3c2d1e",
        "commit 3f2a9c1b8d7e6f5a4b3c2d1e0f9a8b7c6d5e4f3a",
        "password: required",
        "password=$DB_PASSWORD1",
        "http://localhost:8080/a@b",
        "https://user:{password}@host/x",
        "postgres://app:$PASSWORD1@db/x",
        "ssh git@github.com:org/repo1234.git",
        "Bearer token authentication is required1",
        "-----BEGIN PUBLIC KEY-----\nMII\n-----END PUBLIC KEY-----",
        "risk-Ab12Cd34Ef56Gh78Ij90Kl",
    }) |text| if (find(text, 0)) |hit| {
        std.debug.print("hid \"{s}\" in: {s}\n", .{ text[hit.start..hit.end], text });
        return error.TestUnexpectedResult;
    };
}

test "a secret becomes a marker, reaches scripts, and is scrubbed from output" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var env: std.process.Environ.Map = .init(a);
    try env.put("HOME", "/h");
    var s = testStore(&env);
    defer s.deinit();
    active = &s;
    defer active = null;
    try testing.expect(environment() == null);
    try testing.expect(try s.redact(a, "nothing here") == null);

    const key = "sk-ant-api03-Ab12Cd34Ef56Gh78Ij90Kl";
    const text = (try s.redact(a, "A=" ++ key ++ " B=" ++ key ++ " and ghp_Ab12Cd34Ef56Gh78Ij90KlMn12Op34Qr56St")).?;
    try testing.expectEqual(2, s.items.items.len); // one name for a repeat
    try testing.expect(std.mem.find(u8, text, "Ab12") == null);
    const name = s.items.items[0].name;
    try testing.expectEqual(2, std.mem.count(u8, text, name));
    try testing.expectEqualStrings(key, environment().?.get(name).?);
    try testing.expectEqualStrings("/h", environment().?.get("HOME").?);
    // Submitting scans again, and markers must come through untouched.
    try testing.expect(try s.redact(a, text) == null);

    const marker_at = std.mem.find(u8, text, tui.secret_open).?;
    const marker = text[marker_at..][0..tui.secretMarker(text[marker_at..])];
    try testing.expectEqualStrings(try std.mem.concat(a, u8, &.{ "KEY=", marker, "\n" }), try scrub(a, "KEY=" ++ key ++ "\n"));
    try testing.expectEqualStrings("echo '" ++ key ++ "'", try reveal(a, try std.mem.concat(a, u8, &.{ "echo '", marker, "'" })));
    const off: ?bool = false;
    s.setting = &off;
    try testing.expect(try Store.run(&s, a, key) == null);

    var child = testStore(environment().?);
    defer child.deinit();
    try child.adopt();
    try testing.expectEqual(2, child.items.items.len);
    active = &child;
    try testing.expect(std.mem.find(u8, try scrub(a, key), "Ab12") == null);
}
