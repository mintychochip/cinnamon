//! Keys and passwords in the composer. One that's pasted or typed is swapped
//! for a marker such as `[Secret GitHub token, hidden; scripts can use
//! $SECRET_7F3A2C]` before it can reach the model, the prompt history or a
//! saved session. The value stays in this process: scripts get it as that
//! variable, and tool output has it swapped for the marker again.
//!
//! Detection prefers known key formats to guesses, so it misses secrets that
//! look like ordinary words. It's a guard against accidents, not a sandbox: a
//! script that encodes a value can still print it.
//!
//! Keys that already live somewhere, such as `.env`, are hidden from tool
//! output too. Scripts aren't handed those: the marker names the `m.secret`
//! argument that fetches one for a single command.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Str = []const u8;
const tui = @import("tui");
const config = @import("../config/config.zig");

pub const Secret = struct { name: Str, label: Str, value: Str };

/// Shorter values would match ordinary text in tool output.
const min_value = 8;
const max_secrets = 64;
const max_located = 1024;
const max_env_file = 1024 * 1024;
const max_walk = 20_000;
const small_walk = 2_000;

const located_open = "[hidden value; use it with m.secret run ";
const located_close = " -- COMMAND]";

/// Where a bare name is looked up, first match first.
pub const default_files = [_]Str{ ".env.local", ".env", ".dev.vars", ".envrc" };
/// Hidden as well, but a key from one of these has to be asked for by path.
pub const other_files = [_]Str{
    ".env.development", ".env.development.local", ".env.test",             ".env.test.local",
    ".env.staging",     ".env.production",        ".env.production.local",
};

/// A value with a home of its own, and the `m.secret` argument for it.
pub const Located = struct { spec: Str, value: Str };

/// Where truncation cut the text, a shorter piece of a key is enough.
const min_edge = 7;
const none = std.math.maxInt(u32);

const Owner = struct { pasted: bool, index: u32 };
/// One way a value can appear, and the shortest piece worth hiding: long
/// enough that a shared prefix such as `sk-ant-api03-` isn't one.
const Form = struct { bytes: Str, owner: Owner, min: usize };
/// Every fourth offset of every form. Any piece of seven bytes or more
/// contains one, so a single pass over the text finds them all.
const Block = struct { form: u32, at: u32, next: u32 };

pub const Store = struct {
    gpa: Allocator,
    io: Io,
    /// What a script would inherit without any secrets.
    base: *const std.process.Environ.Map,
    /// The saved setting; it can change while the session runs.
    setting: ?*const ?bool = null,
    items: std.ArrayList(Secret) = .empty,
    env: ?std.process.Environ.Map = null,
    located: std.ArrayList(Located) = .empty,
    learned_env: bool = false,
    /// Entries the last walk for env files saw; null before the first.
    walked: ?usize = null,

    forms: std.ArrayList(Form) = .empty,
    blocks: std.ArrayList(Block) = .empty,
    heads: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    /// Most text has no block at all, and this says so without a lookup.
    maybe: [1024]u64 = @splat(0),
    indexed_items: usize = 0,
    indexed_located: usize = 0,

    pub fn deinit(s: *Store) void {
        for (s.items.items) |item| {
            std.crypto.secureZero(u8, @constCast(item.value));
            s.gpa.free(item.name);
            s.gpa.free(item.label);
            s.gpa.free(item.value);
        }
        s.items.deinit(s.gpa);
        for (s.located.items) |item| {
            std.crypto.secureZero(u8, @constCast(item.value));
            s.gpa.free(item.spec);
            s.gpa.free(item.value);
        }
        s.located.deinit(s.gpa);
        for (s.forms.items) |form| {
            std.crypto.secureZero(u8, @constCast(form.bytes));
            s.gpa.free(form.bytes);
        }
        s.forms.deinit(s.gpa);
        s.blocks.deinit(s.gpa);
        s.heads.deinit(s.gpa);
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

    /// Keep `value` out of tool output. A key of several lines is hidden
    /// line by line, since output can indent or cut it.
    pub fn hide(s: *Store, spec: Str, value: Str) !void {
        if (!validSpec(spec)) return;
        var lines = std.mem.tokenizeAny(u8, value, "\r\n");
        next: while (lines.next()) |line| {
            if (!hideable(line) or std.mem.startsWith(u8, line, "-----")) continue;
            if (s.located.items.len >= max_located) return;
            for (s.items.items) |item| if (std.mem.eql(u8, item.value, line)) continue :next;
            for (s.located.items) |item| if (std.mem.eql(u8, item.value, line)) continue :next;
            const kept_spec = try s.gpa.dupe(u8, spec);
            errdefer s.gpa.free(kept_spec);
            const kept = try s.gpa.dupe(u8, line);
            errdefer s.gpa.free(kept);
            try s.located.append(s.gpa, .{ .spec = kept_spec, .value = kept });
        }
    }

    fn index(s: *Store) !void {
        while (s.indexed_items < s.items.items.len) : (s.indexed_items += 1) {
            const value = s.items.items[s.indexed_items].value;
            const owner: Owner = .{ .pasted = true, .index = @intCast(s.indexed_items) };
            var lines = std.mem.tokenizeAny(u8, value, "\r\n");
            while (lines.next()) |line| if (!std.mem.startsWith(u8, line, "-----")) try s.addForms(line, owner);
        }
        while (s.indexed_located < s.located.items.len) : (s.indexed_located += 1)
            try s.addForms(s.located.items[s.indexed_located].value, .{ .pasted = false, .index = @intCast(s.indexed_located) });
    }

    fn addForms(s: *Store, value: Str, owner: Owner) !void {
        var arena_state: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        try s.addForm(value, value, owner);
        const quoted = try std.json.Stringify.valueAlloc(a, value, .{});
        try s.addForm(quoted[1 .. quoted.len - 1], value, owner);
        var url: std.ArrayList(u8) = .empty;
        for (value) |c| if (std.ascii.isAlphanumeric(c) or std.mem.findScalar(u8, "-._~", c) != null) {
            try url.append(a, c);
        } else try url.print(a, "%{X:0>2}", .{c});
        try s.addForm(url.items, value, owner);
        try s.addForm(try std.fmt.allocPrint(a, "{x}", .{value}), value, owner);
        try s.addForm(try std.fmt.allocPrint(a, "{X}", .{value}), value, owner);
        // Text before the key, as in `user:KEY`, shifts its base64 in one of
        // three ways. Characters shared with a neighbour are left out.
        for ([_]usize{ 0, 2, 3 }, 0..) |skip, shift| {
            const bytes = try std.mem.concat(a, u8, &.{ "\x00\x00"[0..shift], value });
            for ([_]std.base64.Base64Encoder{ std.base64.standard_no_pad.Encoder, std.base64.url_safe_no_pad.Encoder }) |encoder| {
                const encoded = encoder.encode(try a.alloc(u8, encoder.calcSize(bytes.len)), bytes);
                try s.addForm(encoded[skip .. encoded.len - @intFromBool(bytes.len % 3 != 0)], value, owner);
            }
        }
    }

    fn addForm(s: *Store, bytes: Str, value: Str, owner: Owner) !void {
        if (bytes.len < min_value) return;
        if (bytes.ptr != value.ptr and std.mem.eql(u8, bytes, value)) return;
        if (s.forms.items.len > 0) if (std.mem.eql(u8, s.forms.items[s.forms.items.len - 1].bytes, bytes)) return;
        const kept = try s.gpa.dupe(u8, bytes);
        {
            errdefer s.gpa.free(kept);
            try s.forms.append(s.gpa, .{ .bytes = kept, .owner = owner, .min = std.math.clamp(kept.len * 3 / 5, 8, 16) });
        }
        var at: usize = 0;
        while (at + 4 <= kept.len) : (at += 4) {
            const key = std.mem.readInt(u32, kept[at..][0..4], .little);
            const head = try s.heads.getOrPut(s.gpa, key);
            if (!head.found_existing) head.value_ptr.* = none;
            try s.blocks.append(s.gpa, .{ .form = @intCast(s.forms.items.len - 1), .at = @intCast(at), .next = head.value_ptr.* });
            head.value_ptr.* = @intCast(s.blocks.items.len - 1);
            const bit = mix(key);
            s.maybe[bit >> 6] |= @as(u64, 1) << @intCast(bit & 63);
        }
    }

    const Match = struct { start: usize, end: usize, owner: Owner };

    /// The longest piece of a key through `text[i..][0..4]`, from `floor`.
    fn matchAt(s: *const Store, text: Str, i: usize, floor: usize) ?Match {
        const key = std.mem.readInt(u32, text[i..][0..4], .little);
        const bit = mix(key);
        if (s.maybe[bit >> 6] & @as(u64, 1) << @intCast(bit & 63) == 0) return null;
        var best: ?Match = null;
        var next = s.heads.get(key) orelse return null;
        while (next != none) {
            const block = s.blocks.items[next];
            next = block.next;
            const form = s.forms.items[block.form];
            var before: usize = 0;
            while (before < block.at and i - before > floor and text[i - before - 1] == form.bytes[block.at - before - 1]) before += 1;
            var after: usize = 4;
            while (block.at + after < form.bytes.len and i + after < text.len and text[i + after] == form.bytes[block.at + after]) after += 1;
            const start = i - before;
            const end = i + after;
            const length = end - start;
            const cut = std.mem.endsWith(u8, text[0..start], " bytes]\n") or std.mem.endsWith(u8, text[0..start], " bytes ...]\n") or
                std.mem.startsWith(u8, text[end..], "\n[... omitted ");
            if (length < (if (cut) min_edge else form.min)) continue;
            // On a tie, a whole key says more than a piece of a longer one.
            const most = if (best) |b| b.end - b.start else 0;
            if (length > most or (length == most and length == form.bytes.len)) best = .{ .start = start, .end = end, .owner = form.owner };
        }
        return best;
    }

    /// Env files anywhere in the project, so `grep -r` or `cd api; cat .env`
    /// can't show one that nothing named.
    fn walk(s: *Store, arena: Allocator) !void {
        const found = try envFiles(arena, s.io, ".");
        s.walked = found.seen;
        for (found.paths) |path| try s.learnFile(arena, path, false);
    }

    /// `SSL_KEY=/etc/ssl/app.pem` names a file. A random key can start with
    /// a slash too, so an absolute path has to exist.
    fn isPath(s: *Store, value: Str) bool {
        for ([_]Str{ "./", "../", "~/" }) |start| if (std.mem.startsWith(u8, value, start)) return true;
        if (value.len == 0 or value[0] != '/') return false;
        Io.Dir.cwd().access(s.io, value, .{}) catch return false;
        return true;
    }

    fn learnFile(s: *Store, arena: Allocator, path: Str, bare: bool) !void {
        const text = Io.Dir.cwd().readFileAlloc(s.io, path, arena, .limited(max_env_file)) catch |err|
            return if (err == error.OutOfMemory) error.OutOfMemory else {};
        for (try envEntries(arena, text)) |entry| {
            if (computed(entry.value) or std.mem.startsWith(u8, entry.value, "op://")) continue;
            const spec = if (bare) entry.name else try std.fmt.allocPrint(arena, "{s}={s}", .{ entry.name, path });
            if (s.isPath(entry.value)) continue;
            if (secretName(entry.name) and likelySecret(entry.value)) {
                try s.hide(spec, entry.value);
                continue;
            }
            var from: usize = 0;
            while (find(entry.value, from)) |hit| : (from = hit.end) try s.hide(spec, entry.value[hit.start..hit.end]);
        }
    }
};

/// Read the places keys usually live, and any env file `command` names, so
/// that printing one shows markers. Runs before and after a script: it may
/// remove such a file or create one.
pub fn learn(arena: Allocator, command: Str) !void {
    const s = active orelse return;
    if (s.setting) |setting| if (!(setting.* orelse true)) return;
    if (!s.learned_env) {
        s.learned_env = true;
        for (s.base.keys(), s.base.values()) |name, value|
            if (secretName(name) and likelySecret(value) and !s.isPath(value)) try s.hide(name, value);
    }
    for (default_files) |path| try s.learnFile(arena, path, true);
    for (other_files) |path| try s.learnFile(arena, path, false);
    try s.learnFile(arena, try config.path(arena, s.base, "secrets.env"), true);
    var words = std.mem.tokenizeAny(u8, command, " \t\r\n\"'`;|&()<>=#");
    while (words.next()) |word| if (envFile(word)) {
        const home: ?Str = for ([_]Str{ "~/", "$HOME/", "${HOME}/" }) |prefix| {
            if (std.mem.startsWith(u8, word, prefix)) break word[prefix.len..];
        } else null;
        const path = if (home) |rest| try std.fs.path.join(arena, &.{ s.base.get("HOME") orelse continue, rest }) else word;
        try s.learnFile(arena, path, false);
    };
    // Again for each script in a small project; in a large one only when the
    // script has something to do with env files.
    const due = if (s.walked) |seen| command.len > 0 and (seen < small_walk or std.mem.find(u8, command, "env") != null) else true;
    if (due) try s.walk(arena);
}

/// Env files under `root`, nearest first, and how many entries that took.
pub fn envFiles(arena: Allocator, io: Io, root: Str) !struct { paths: []const Str, seen: usize } {
    const Folder = struct { path: Str, depth: usize };
    var queue: std.ArrayList(Folder) = .empty;
    var paths: std.ArrayList(Str) = .empty;
    try queue.append(arena, .{ .path = root, .depth = 0 });
    var seen: usize = 0;
    var at: usize = 0;
    search: while (at < queue.items.len) : (at += 1) {
        const folder = queue.items[at];
        const dir = Io.Dir.cwd().openDir(io, folder.path, .{ .iterate = true }) catch continue;
        defer dir.close(io);
        var it = dir.iterate();
        while (it.next(io) catch null) |entry| {
            seen += 1;
            if (seen > max_walk) break :search;
            const deeper = entry.kind == .directory and folder.depth < 6 and !skipFolder(entry.name);
            if (!deeper and (entry.kind == .directory or !envFile(entry.name))) continue;
            const path = if (std.mem.eql(u8, folder.path, ".")) try arena.dupe(u8, entry.name) else try std.fs.path.join(arena, &.{ folder.path, entry.name });
            if (deeper) try queue.append(arena, .{ .path = path, .depth = folder.depth + 1 }) else try paths.append(arena, path);
        }
    }
    return .{ .paths = paths.items, .seen = seen };
}

fn skipFolder(name: Str) bool {
    if (name[0] == '.') return true;
    for ([_]Str{ "node_modules", "zig-out", "zig-cache", "target", "dist", "venv", "__pycache__" }) |skip| if (std.mem.eql(u8, name, skip)) return true;
    return false;
}

fn mix(key: u32) u16 {
    return @truncate((key *% 0x9E3779B1) >> 16);
}

/// `secret<TAB>SPEC<TAB>BASE64`, which `m.secret` sends on fd 3 before the
/// command it's about to run can print the value.
pub fn observe(arena: Allocator, line: Str) !bool {
    var parts = std.mem.splitScalar(u8, line, '\t');
    if (!std.mem.eql(u8, parts.first(), "secret")) return false;
    const spec = parts.next() orelse return true;
    const encoded = parts.next() orelse return true;
    const decoder = std.base64.standard.Decoder;
    const value = try arena.alloc(u8, decoder.calcSizeForSlice(encoded) catch return true);
    decoder.decode(value, encoded) catch return true;
    if (active) |s| try s.hide(spec, value);
    return true;
}

pub fn validSpec(spec: Str) bool {
    if (spec.len == 0 or spec.len > 512) return false;
    for (spec) |c| if (std.ascii.isControl(c) or c == ']' or c == '"' or c == '\\') return false;
    return true;
}

/// Short or repetitive values, like `postgres`, would garble ordinary output.
pub fn hideable(value: Str) bool {
    return value.len >= min_value and (varied(value) or value.len >= 16);
}

/// Stricter, for values nobody has pointed at.
fn likelySecret(value: Str) bool {
    return value.len >= min_value and varied(value) and (mixed(value) or value.len >= 16);
}

/// Shell code in `.envrc` and `${OTHER}` in `.env` stand for a value.
pub fn computed(value: Str) bool {
    return std.mem.find(u8, value, "$(") != null or std.mem.find(u8, value, "${") != null;
}

/// Whether text on its way into a file has a marker where a key should be.
pub fn hasMarker(text: Str) bool {
    if (std.mem.find(u8, text, located_open)) |at|
        if (std.mem.findPos(u8, text, at, located_close) != null) return true;
    var from: usize = 0;
    while (std.mem.findPos(u8, text, from, tui.secret_open)) |at| : (from = at + 1)
        if (tui.secretMarker(text[at..]) > 0) return true;
    return false;
}

pub fn envFile(path: Str) bool {
    const name = std.fs.path.basename(path);
    for ([_]Str{ ".example", ".sample", ".template", ".dist" }) |end| if (std.mem.endsWith(u8, name, end)) return false;
    return std.mem.endsWith(u8, name, ".env") or std.mem.startsWith(u8, name, ".env.") or
        std.mem.eql(u8, name, ".envrc") or std.mem.eql(u8, name, ".dev.vars");
}

pub fn secretName(name: Str) bool {
    var buffer: [128]u8 = undefined;
    var len: usize = 0;
    for (name) |c| {
        if (c == '_' or c == '-') continue;
        if (len == buffer.len) return false;
        buffer[len] = std.ascii.toLower(c);
        len += 1;
    }
    const plain = buffer[0..len];
    if (std.mem.eql(u8, plain, "pwd") or std.mem.eql(u8, plain, "oldpwd")) return false; // the shell's folders
    if (std.mem.find(u8, plain, "public") != null or std.mem.find(u8, plain, "publishable") != null) return false;
    for (names) |pair| if (std.mem.endsWith(u8, plain, pair[0])) return true;
    for ([_]Str{ "key", "pass", "pwd" }) |end| if (std.mem.endsWith(u8, plain, end)) return true;
    return false;
}

/// `from` and `to` bound the entry's lines, newline included.
pub const EnvEntry = struct { name: Str, value: Str, from: usize, to: usize };

/// The assignments in an env file. Quoted values may span lines.
pub fn envEntries(arena: Allocator, text: Str) ![]const EnvEntry {
    var out: std.ArrayList(EnvEntry) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        const end = std.mem.findScalarPos(u8, text, i, '\n') orelse text.len;
        const from = i;
        var start = i;
        i = end + 1;
        while (start < end and (text[start] == ' ' or text[start] == '\t')) start += 1;
        if (std.mem.startsWith(u8, text[start..end], "export ")) start += "export ".len;
        const eq = std.mem.findScalarPos(u8, text[0..end], start, '=') orelse continue;
        const name = std.mem.trim(u8, text[start..eq], " \t");
        if (!validName(name)) continue;
        start = eq + 1;
        while (start < end and (text[start] == ' ' or text[start] == '\t')) start += 1;
        if (start < end and std.mem.findScalar(u8, "\"'`", text[start]) != null) {
            const quote = text[start];
            var value: std.ArrayList(u8) = .empty;
            var at = start + 1;
            while (at < text.len and text[at] != quote) : (at += 1) {
                if (quote == '"' and text[at] == '\\' and at + 1 < text.len) {
                    at += 1;
                    switch (text[at]) {
                        'n' => try value.append(arena, '\n'),
                        'r' => try value.append(arena, '\r'),
                        't' => try value.append(arena, '\t'),
                        '"', '\\', '$' => try value.append(arena, text[at]),
                        else => try value.appendSlice(arena, text[at - 1 ..][0..2]),
                    }
                } else try value.append(arena, text[at]);
            }
            if (at < text.len) {
                i = (std.mem.findScalarPos(u8, text, at, '\n') orelse text.len) + 1;
                try out.append(arena, .{ .name = name, .value = value.items, .from = from, .to = @min(i, text.len) });
                continue;
            }
        }
        var value = text[start..end];
        if (std.mem.find(u8, value, " #")) |comment| value = value[0..comment];
        try out.append(arena, .{ .name = name, .value = std.mem.trim(u8, value, " \t\r"), .from = from, .to = @min(i, text.len) });
    }
    return out.items;
}

/// `text` with `name` set to `value`, in place of any earlier entries.
pub fn setEnvEntry(arena: Allocator, text: Str, name: Str, value: Str) !Str {
    var out: std.ArrayList(u8) = .empty;
    var copied: usize = 0;
    var written = false;
    for (try envEntries(arena, text)) |entry| {
        if (!std.mem.eql(u8, entry.name, name)) continue;
        try out.appendSlice(arena, text[copied..entry.from]);
        if (!written) try writeEntry(arena, &out, name, value);
        written = true;
        copied = entry.to;
    }
    try out.appendSlice(arena, text[copied..]);
    if (written) return out.items;
    if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') try out.append(arena, '\n');
    try writeEntry(arena, &out, name, value);
    return out.items;
}

fn writeEntry(arena: Allocator, out: *std.ArrayList(u8), name: Str, value: Str) !void {
    const plain = for (value) |c| {
        if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, "_-./:+=@%,~", c) == null) break false;
    } else true;
    if (plain) return out.print(arena, "{s}={s}\n", .{ name, value });
    // Single quotes keep everything as it is, wherever they can be used.
    if (std.mem.findAny(u8, value, "'\r\n") == null) return out.print(arena, "{s}='{s}'\n", .{ name, value });
    try out.print(arena, "{s}=\"", .{name});
    for (value) |c| switch (c) {
        '\n' => try out.appendSlice(arena, "\\n"),
        '\r' => try out.appendSlice(arena, "\\r"),
        '"', '\\', '$' => try out.appendSlice(arena, &.{ '\\', c }),
        else => try out.append(arena, c),
    };
    try out.appendSlice(arena, "\"\n");
}

pub fn validName(name: Str) bool {
    if (name.len == 0 or name.len > 128 or std.ascii.isDigit(name[0])) return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    return true;
}

/// The interactive session's store, or what a subagent adopted.
pub var active: ?*Store = null;

/// What a script should run with; null inherits as usual.
pub fn environment() ?*const std.process.Environ.Map {
    const s = active orelse return null;
    return if (s.env) |*env| env else null;
}

/// `text` with every kept value replaced by its marker: whole, encoded, or
/// a substantial piece, since truncation and line wrapping cut keys up.
pub fn scrub(arena: Allocator, text: Str) !Str {
    return replaceHits(arena, text, false);
}

/// The last gate: a whole JSON request body, whatever put text into it.
pub fn scrubRequest(arena: Allocator, body: Str) !Str {
    try learn(arena, "");
    return replaceHits(arena, body, true);
}

fn replaceHits(arena: Allocator, text: Str, json: bool) !Str {
    const s = active orelse return text;
    try s.index();
    if (s.blocks.items.len == 0 or text.len < min_edge) return text;
    var out: std.ArrayList(u8) = .empty;
    var copied: usize = 0;
    var last: ?Owner = null;
    var i: usize = 0;
    while (i + 4 <= text.len) {
        const match = s.matchAt(text, i, copied) orelse {
            i += 1;
            continue;
        };
        var start = match.start;
        var end = match.end;
        if (json) {
            // Never split an escape: `\nKEY` keeps its `\n`.
            if (slashes(text[0..start]) % 2 == 1) start += 1;
            if (slashes(text[0..end]) % 2 == 1) end -= 1;
        }
        // A key repeated back to back needs only one marker.
        const again = start == copied and last != null and std.meta.eql(last.?, match.owner);
        if (!again) {
            try out.appendSlice(arena, text[copied..start]);
            if (match.owner.pasted) {
                try writeMarker(arena, &out, s.items.items[match.owner.index]);
            } else for ([_]Str{ located_open, s.located.items[match.owner.index].spec, located_close }) |part| try out.appendSlice(arena, part);
        }
        last = match.owner;
        copied = end;
        i = end;
    }
    if (copied == 0) return text;
    try out.appendSlice(arena, text[copied..]);
    return out.items;
}

fn slashes(text: Str) usize {
    return text.len - std.mem.trimEnd(u8, text, "\\").len;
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

test "env files parse, and only values that look secret are hidden" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const list = try envEntries(a, "# c\nexport A=one # note\nB = 'two # kept'\nC=\"x\\ny\"\nD=\"l1\nl2\"\nbad line\nE=last");
    const expected = [_][2]Str{ .{ "A", "one" }, .{ "B", "two # kept" }, .{ "C", "x\ny" }, .{ "D", "l1\nl2" }, .{ "E", "last" } };
    try testing.expectEqual(expected.len, list.len);
    for (expected, list) |want, got| {
        try testing.expectEqualStrings(want[0], got.name);
        try testing.expectEqualStrings(want[1], got.value);
    }
    try testing.expect(secretName("STRIPE_KEY") and secretName("DB_PASSWORD") and !secretName("STRIPE_PUBLIC_KEY") and !secretName("MAX_TOKENS"));
    try testing.expect(!secretName("PWD") and !secretName("OLDPWD") and secretName("DB_PWD"));
    try testing.expect(!likelySecret("postgres") and !likelySecret("password") and likelySecret("a1b2c3d4e5"));
    try testing.expect(envFile("apps/api/.env") and envFile(".env.local") and envFile("prod.env") and !envFile(".env.example") and !envFile("src/env.zig"));

    var env: std.process.Environ.Map = .init(a);
    var s = testStore(&env);
    defer s.deinit();
    active = &s;
    defer active = null;
    try s.hide("K", "a1b2c3d4e5");
    try s.hide("LONG", "a1b2c3d4e5f6g7");
    try testing.expect(try observe(a, "secret\tPEM=key.env\tLS0tLS1CRUdJTi0tLS0tCmxpbmUxYWJjZGVmZw=="));
    try testing.expect(!try observe(a, "todo\t1\tdone"));
    try testing.expect(environment() == null); // scripts aren't handed these
    const shown = try scrub(a, "a1b2c3d4e5f6g7 a1b2c3d4e5\n  line1abcdefg");
    try testing.expectEqualStrings("[hidden value; use it with m.secret run LONG -- COMMAND] [hidden value; use it with m.secret run K -- COMMAND]\n  [hidden value; use it with m.secret run PEM=key.env -- COMMAND]", shown);
    try testing.expect(hasMarker(shown) and !hasMarker("[hidden value] and [Secret ]"));
}

test "pieces and encodings of a key are hidden, and JSON stays valid" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var env: std.process.Environ.Map = .init(a);
    var s = testStore(&env);
    defer s.deinit();
    s.walked = 0;
    active = &s;
    defer active = null;
    const key = "nQ7w/Er2+Ty9Ui4Op6As";
    try s.hide("K", key);
    const marker = "[hidden value; use it with m.secret run K -- COMMAND]";
    const encoder = std.base64.standard.Encoder;
    for ([_]Str{ "", "u:", "us:", "use:" }) |user| {
        const plain = try std.mem.concat(a, u8, &.{ user, key, "\n" });
        const shown = try scrub(a, encoder.encode(try a.alloc(u8, encoder.calcSize(plain.len)), plain));
        try testing.expect(std.mem.find(u8, shown, marker) != null and shown.len < marker.len + 12);
    }
    for ([_]Str{ key, key[3..], key[0..15], "nQ7w%2FEr2%2BTy9Ui4Op6As", "6e5137772f4572322b54793955693" }) |piece|
        try testing.expectEqualStrings("<" ++ marker ++ ">", try scrub(a, try std.mem.concat(a, u8, &.{ "<", piece, ">" })));
    try testing.expectEqualStrings(marker ++ "\n", try scrub(a, key ++ key ++ key ++ "\n"));
    try testing.expectEqualStrings("[showing the last 9 of 99 bytes]\n" ++ marker, try scrub(a, "[showing the last 9 of 99 bytes]\n" ++ key[12..]));
    try testing.expectEqualStrings("nQ7w/Er2 stays", try scrub(a, "nQ7w/Er2 stays"));
    // Wrapped right after an n, whose twin in the escape isn't the key's.
    for ([_]Str{ "{\"a\":\"x\\nQ7w/Er2+Ty9Ui4Op6As\"}", "{\"a\":\"nQ7w/Er2+Ty9Ui4Op6As\\n\"}" }) |body| {
        const sent = try replaceHits(a, body, true);
        try testing.expect(try std.json.validate(a, sent));
        try testing.expect(std.mem.find(u8, sent, "Ty9Ui4") == null);
    }
}

test "random keys never leave a long piece behind" {
    var random_state: std.Random.DefaultPrng = .init(7);
    const random = random_state.random();
    const alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_+/";
    for (0..400) |_| {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        var env: std.process.Environ.Map = .init(a);
        var s = testStore(&env);
        defer s.deinit();
        active = &s;
        defer active = null;
        var keys: [3][]u8 = undefined;
        for (&keys) |*key| {
            key.* = try a.alloc(u8, random.intRangeAtMost(usize, 16, 90));
            for (key.*) |*c| c.* = alphabet[random.uintLessThan(usize, alphabet.len)];
            try s.hide("K", key.*);
        }
        // Noise, whole keys, cut keys and encoded keys, with nothing between.
        var text: std.ArrayList(u8) = .empty;
        for (0..12) |_| {
            const key = keys[random.uintLessThan(usize, keys.len)];
            const from = random.uintLessThan(usize, key.len);
            switch (random.uintLessThan(u8, 5)) {
                0 => for (0..random.uintLessThan(usize, 20)) |_| try text.append(a, random.intRangeAtMost(u8, ' ', '~')),
                1 => try text.appendSlice(a, key),
                2 => try text.appendSlice(a, key[from..]),
                3 => try text.appendSlice(a, key[0..from]),
                else => try text.print(a, "{b64}", .{key}),
            }
        }
        const shown = try scrub(a, text.items);
        for (keys) |key| {
            const encoded = try std.fmt.allocPrint(a, "{b64}", .{key});
            for ([_]Str{ key, encoded[0 .. key.len / 3 * 4] }) |form| {
                const piece = std.math.clamp(form.len * 3 / 5, 8, 16);
                for (0..form.len - piece + 1) |at| try testing.expect(std.mem.find(u8, shown, form[at..][0..piece]) == null);
            }
        }
        const body = try std.json.Stringify.valueAlloc(a, .{ .text = text.items }, .{});
        try testing.expect(try std.json.validate(a, try replaceHits(a, body, true)));
    }
}

test "an env entry is replaced in place, and any value survives the trip" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const before = "# keep\nA=1\nexport K=\"old\nlines\" # x\nB=2\nK=again\nC=3";
    try testing.expectEqualStrings("# keep\nA=1\nK=new\nB=2\nC=3", try setEnvEntry(a, before, "K", "new"));
    for ([_]Str{ "a b", "it's $HOME \"q\" \\n", "-----BEGIN X-----\nab'c\n-----END X-----", "x #y", "${A}", "`t`" }) |value| {
        const list = try envEntries(a, try setEnvEntry(a, "A=1", "K", value));
        try testing.expectEqual(2, list.len);
        try testing.expectEqualStrings(value, list[1].value);
    }
}
