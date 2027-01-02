//! `m.secret`: finds, saves and uses keys by name and place, so the model
//! never sees a value. Whatever this worker fetches, it first tells the agent
//! on fd 3 to hide. `run` then becomes the command that needs the key.

const std = @import("std");
const platform = @import("platform");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Env = std.process.Environ.Map;
const Str = []const u8;
const secrets = @import("../ui/secrets.zig");
const config = @import("../config/config.zig");

const max_value = 64 * 1024;
/// A line on fd 3 holds 4096 bytes, base64 and the source included.
const max_line = 2048;
pub const usage = "m.secret search WORD... | m.secret save NAME[=SOURCE] [--to ENVFILE] [--replace] | m.secret run NAME[=SOURCE]... -- COMMAND [ARG ...] | m.secret list";
/// How a key saved by `m.secret` is filed in the desktop keyring.
const service = "sairen";

const Fetch = struct {
    arena: Allocator,
    io: Io,
    env: *const Env,
    err: *Io.Writer,

    fn fail(f: Fetch, comptime fmt: Str, args: anytype) error{ Reported, WriteFailed } {
        try f.err.print("error: " ++ fmt ++ "\n", args);
        try f.err.flush();
        return error.Reported;
    }

    fn entries(f: Fetch, path: Str) !?[]const secrets.EnvEntry {
        const text = Io.Dir.cwd().readFileAlloc(f.io, path, f.arena, .limited(1024 * 1024)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.FileNotFound => return null,
            else => return f.fail("can't read {s} ({t})", .{ path, err }),
        };
        return try secrets.envEntries(f.arena, text);
    }

    /// The last assignment wins, as it does in a shell.
    fn inFile(f: Fetch, path: Str, key: Str) !?Str {
        const all = try f.entries(path) orelse return null;
        var found: ?Str = null;
        for (all) |entry| if (std.mem.eql(u8, entry.name, key) and entry.value.len > 0) {
            found = entry.value;
        };
        return found;
    }

    fn folders(f: Fetch) ![]const Str {
        const cwd = try std.process.currentPathAlloc(f.io, f.arena);
        const first = f.env.get("SAIREN_AGENT_CWD") orelse cwd;
        return if (std.mem.eql(u8, cwd, first)) try f.arena.dupe(Str, &.{cwd}) else try f.arena.dupe(Str, &.{ cwd, first });
    }

    fn value(f: Fetch, name: Str, source: ?Str) !Str {
        const from = source orelse {
            for (try f.folders()) |dir| for (secrets.default_files) |file| {
                const path = try std.fs.path.join(f.arena, &.{ dir, file });
                if (try f.inFile(path, name)) |text| return f.fromProject(name, path, text);
            };
            if (try f.inFile(try config.path(f.arena, f.env, "secrets.env"), name)) |text|
                return try f.reference(name, text) orelse text;
            if (f.env.get(name)) |text| if (text.len > 0) return text;
            return f.fail("{s} isn't in this project's env files, the user's secrets.env or the environment; m.secret search looks further", .{name});
        };
        if (try f.reference(name, from)) |text| return text;
        const hash = std.mem.findScalarLast(u8, from, '#');
        const path = from[0 .. hash orelse from.len];
        const key = if (hash) |at| from[at + 1 ..] else name;
        const text = try f.inFile(path, key) orelse return f.fail("{s} has no value in {s}", .{ key, path });
        return f.fromProject(name, path, text);
    }

    /// In a project's file only `op://` is a reference: `file:./dev.db` is
    /// an ordinary database address.
    fn fromProject(f: Fetch, name: Str, path: Str, text: Str) !Str {
        if (std.mem.startsWith(u8, text, "op://")) return (try f.reference(name, text)).?;
        if (secrets.computed(text)) return f.fail("{s} in {s} is computed by a shell, not stored there", .{ name, path });
        return text;
    }

    fn reference(f: Fetch, name: Str, text: Str) !?Str {
        if (std.mem.startsWith(u8, text, "op://")) return try f.command(name, &.{ "op", "read", "--no-newline", text });
        if (after(text, "pass:")) |entry| {
            const all = try f.command(name, &.{ "pass", "show", "--", entry });
            return all[0 .. std.mem.findScalar(u8, all, '\n') orelse all.len];
        }
        if (after(text, "keyring:")) |attributes| {
            var argv: std.ArrayList(Str) = .empty;
            try argv.appendSlice(f.arena, &.{ "secret-tool", "lookup" });
            var pairs = std.mem.splitScalar(u8, attributes, ',');
            while (pairs.next()) |pair| {
                const eq = std.mem.findScalar(u8, pair, '=') orelse return f.fail("{s}: a keyring source looks like keyring:service=github,user=me", .{name});
                try argv.appendSlice(f.arena, &.{ pair[0..eq], pair[eq + 1 ..] });
            }
            return try f.command(name, argv.items);
        }
        if (after(text, "file:")) |path| {
            const all = Io.Dir.cwd().readFileAlloc(f.io, path, f.arena, .limited(max_value)) catch |err|
                return f.fail("{s}: can't read {s} ({t})", .{ name, path, err });
            return std.mem.trimEnd(u8, all, "\r\n");
        }
        if (after(text, "env:")) |other| return f.env.get(other) orelse return f.fail("{s}: {s} isn't set", .{ name, other });
        return null;
    }

    fn command(f: Fetch, name: Str, argv: []const Str) !Str {
        const result = std.process.run(f.arena, f.io, .{ .argv = argv, .environ_map = f.env, .stdout_limit = .limited(max_value), .stderr_limit = .limited(max_value) }) catch |err|
            return f.fail("{s}: can't run {s} ({t})", .{ name, argv[0], err });
        if (!result.term.success()) {
            const why = std.mem.trim(u8, result.stderr, " \r\n");
            return f.fail("{s}: {s} failed: {s}", .{ name, argv[0], why[0..@min(why.len, 400)] });
        }
        const text = std.mem.trimEnd(u8, result.stdout, "\r\n");
        return if (text.len == 0) f.fail("{s}: {s} returned nothing", .{ name, argv[0] }) else text;
    }

    /// Without the agent's pipe nothing would hide the values, so the
    /// command doesn't run. A script may have pointed fd 3 at a file.
    fn report(f: Fetch, lines: Str) !void {
        const refused = "m.secret can't reach cinnamon to hide the values, so it did nothing; use it directly in a script, with fd 3 untouched";
        const pipe: Io.File = .{ .handle = platform.fileHandle(3), .flags = .{ .nonblocking = false } };
        const stat = pipe.stat(f.io) catch return f.fail(refused, .{});
        // On Windows it's the file that `platform.Progress` opens.
        if (!platform.is_windows and stat.kind != .named_pipe) return f.fail(refused, .{});
        // Whole lines at a time: jobs in m.parallel share the pipe.
        var rest = std.mem.splitScalar(u8, lines, '\n');
        while (rest.next()) |line| if (line.len > 0)
            pipe.writeStreamingAll(f.io, lines[@intFromPtr(line.ptr) - @intFromPtr(lines.ptr) ..][0 .. line.len + 1]) catch return f.fail(refused, .{});
    }

    /// Tell the agent what to hide before anything can show it.
    fn announce(f: Fetch, lines: *std.ArrayList(u8), name: Str, spec: Str, text: Str) !void {
        if (std.mem.findScalar(u8, text, 0) != null) return f.fail("{s} holds a NUL byte", .{name});
        var parts = std.mem.tokenizeAny(u8, text, "\r\n");
        var hidden = false;
        while (parts.next()) |line| {
            if (!secrets.hideable(line)) continue;
            // Pieces of an overlong line hide it just as well.
            var pieces = std.mem.window(u8, line, max_line, max_line);
            while (pieces.next()) |piece| {
                const encoder = std.base64.standard.Encoder;
                const encoded = try f.arena.alloc(u8, encoder.calcSize(piece.len));
                try lines.print(f.arena, "secret\t{s}\t{s}\n", .{ spec, encoder.encode(encoded, piece) });
            }
            hidden = true;
        }
        if (!hidden) {
            try f.err.print("note: {s} is too short or simple to hide, so don't print it\n", .{name});
            try f.err.flush();
        }
    }

    const Found = struct { spec: Str, place: Str };

    /// Keys on this machine that need nothing unlocked to be listed.
    fn nearby(f: Fetch) ![]const Found {
        var out: std.ArrayList(Found) = .empty;
        for (try f.folders(), 0..) |dir, n| {
            const here = n == 0;
            for ((try secrets.envFiles(f.arena, f.io, if (here) "." else dir)).paths) |path| {
                const bare = for (secrets.default_files) |file| {
                    if (std.mem.eql(u8, path, if (here) file else try std.fs.path.join(f.arena, &.{ dir, file }))) break true;
                } else false;
                for (try f.entries(path) orelse continue) |entry| if (entry.value.len > 0) try out.append(f.arena, .{
                    .spec = if (bare) entry.name else try std.fmt.allocPrint(f.arena, "{s}={s}", .{ entry.name, path }),
                    .place = path,
                });
            }
        }
        for (try f.entries(try config.path(f.arena, f.env, "secrets.env")) orelse &.{}) |entry|
            try out.append(f.arena, .{ .spec = entry.name, .place = "saved by the user, for every project" });
        for (f.env.keys(), f.env.values()) |name, text|
            if (text.len > 0 and secrets.secretName(name)) try out.append(f.arena, .{ .spec = name, .place = "environment" });
        return out.items;
    }

    fn list(f: Fetch, out: *Io.Writer) !void {
        const found = try f.nearby();
        for (found) |key| try show(out, key);
        if (found.len == 0) try out.writeAll("no keys in this project's env files, the user's secrets.env or the environment\n");
        try out.flush();
    }

    fn show(out: *Io.Writer, key: Found) !void {
        // A 1Password title can have spaces, and the line is there to copy.
        const quote = if (std.mem.findAny(u8, key.spec, " $&;()#*?!") != null) "'" else "";
        try out.print("{s}{s}{s}  ({s})\n", .{ quote, key.spec, quote, key.place });
    }

    /// Password managers come second: asking one can put an unlock prompt
    /// in front of the user.
    fn search(f: Fetch, out: *Io.Writer, words: []const Str) !void {
        var count: usize = 0;
        for (try f.nearby()) |key| if (try f.matches(words, &.{ key.spec, key.place })) {
            count += 1;
            try show(out, key);
        };
        if (count == 0) {
            count += try f.searchPass(out, words);
            count += try f.searchOp(out, words);
        }
        if (count == 0)
            try out.writeAll("no key matches here, in the user's secrets.env, the environment, pass or 1Password. Ask the user where it is, or to paste it into the composer\n")
        else
            try out.writeAll("use one with: m.secret run ONE_OF_THESE -- COMMAND\n");
        try out.flush();
    }

    /// Every word, in any case, with `_`, `-` and spaces ignored.
    fn matches(f: Fetch, words: []const Str, texts: []const Str) !bool {
        const all = try plain(f.arena, try std.mem.join(f.arena, "\n", texts));
        for (words) |word| if (std.mem.find(u8, all, try plain(f.arena, word)) == null) return false;
        return true;
    }

    fn searchPass(f: Fetch, out: *Io.Writer, words: []const Str) !usize {
        const root = f.env.get("PASSWORD_STORE_DIR") orelse try std.fs.path.join(f.arena, &.{ f.env.get("HOME") orelse return 0, ".password-store" });
        const dir = Io.Dir.cwd().openDir(f.io, root, .{ .iterate = true }) catch return 0;
        defer dir.close(f.io);
        var walker = try dir.walk(f.arena);
        var count: usize = 0;
        while (count < 20) {
            const entry = walker.next(f.io) catch break orelse break;
            if (entry.kind == .directory or !std.mem.endsWith(u8, entry.path, ".gpg")) continue;
            const name = entry.path[0 .. entry.path.len - ".gpg".len];
            if (!try f.matches(words, &.{name})) continue;
            count += 1;
            try show(out, .{ .spec = try std.fmt.allocPrint(f.arena, "NAME=pass:{s}", .{name}), .place = "pass; NAME is yours to choose" });
        }
        return count;
    }

    fn searchOp(f: Fetch, out: *Io.Writer, words: []const Str) !usize {
        const Item = struct { id: Str, title: Str = "", vault: struct { id: Str = "", name: Str = "" } = .{} };
        const Detail = struct { fields: []const struct { type: Str = "", reference: Str = "" } = &.{} };
        const items = try f.op([]const Item, &.{ "op", "item", "list", "--format", "json" }) orelse return 0;
        var count: usize = 0;
        var opened: usize = 0;
        for (items) |item| {
            if (!try f.matches(words, &.{ item.title, item.vault.name })) continue;
            if (opened == 5) break;
            opened += 1;
            // This holds the values too. Only the references leave here.
            const detail = try f.op(Detail, &.{ "op", "item", "get", item.id, "--vault", item.vault.id, "--format", "json" }) orelse continue;
            for (detail.fields) |field| if (std.mem.eql(u8, field.type, "CONCEALED") and std.mem.startsWith(u8, field.reference, "op://")) {
                count += 1;
                try show(out, .{ .spec = try std.fmt.allocPrint(f.arena, "NAME={s}", .{field.reference}), .place = "1Password; NAME is yours to choose" });
            };
        }
        return count;
    }

    /// Null when `op` is missing, signed out or left waiting for an unlock.
    fn op(f: Fetch, comptime T: type, argv: []const Str) !?T {
        const result = std.process.run(f.arena, f.io, .{
            .argv = argv,
            .environ_map = f.env,
            .stdout_limit = .limited(16 * 1024 * 1024),
            .stderr_limit = .limited(max_value),
            .timeout = .{ .duration = .{ .raw = .fromSeconds(30), .clock = .awake } },
        }) catch |err| {
            if (err != error.FileNotFound) try f.err.print("note: 1Password wasn't searched ({t})\n", .{err});
            try f.err.flush();
            return null;
        };
        if (!result.term.success()) {
            const why = std.mem.trim(u8, result.stderr, " \r\n");
            try f.err.print("note: 1Password wasn't searched: {s}\n", .{why[0..@min(why.len, 200)]});
            try f.err.flush();
            return null;
        }
        return std.json.parseFromSliceLeaky(T, f.arena, result.stdout, .{ .ignore_unknown_fields = true }) catch null;
    }

    fn save(f: Fetch, out: *Io.Writer, args: []const Str) !void {
        var spec: ?Str = null;
        var to: ?Str = null;
        var replace = false;
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            if (std.mem.eql(u8, args[i], "--replace")) {
                replace = true;
            } else if (std.mem.eql(u8, args[i], "--to") and i + 1 < args.len) {
                i += 1;
                to = args[i];
            } else if (spec == null and !std.mem.startsWith(u8, args[i], "-")) {
                spec = args[i];
            } else return f.fail("usage: " ++ usage, .{});
        }
        const given = spec orelse return f.fail("usage: " ++ usage, .{});
        const eq = std.mem.findScalar(u8, given, '=');
        const name = given[0 .. eq orelse given.len];
        if (!secrets.validName(name)) return f.fail("{s} isn't NAME or NAME=SOURCE", .{name});
        const source: ?Str = if (eq) |at| given[at + 1 ..] else null;
        if (to) |path| if (!secrets.envFile(path)) return f.fail("--to takes an env file such as .env, not {s}", .{path});
        const file = to orelse try config.path(f.arena, f.env, "secrets.env");
        const held: ?Io.File = if (to == null) try config.lock(f.arena, f.io, file) else null;
        defer if (held) |lock| lock.close(f.io);
        if (!replace and try f.inFile(file, name) != null)
            return f.fail("{s} already has a value in {s}, and it's unchanged. Use another name, or --replace if the user wants the old one gone", .{ name, file });

        const text = if (source != null and std.mem.eql(u8, source.?, "-")) piped: {
            var buf: [4096]u8 = undefined;
            var stdin = Io.File.stdin().readerStreaming(f.io, &buf);
            const all = stdin.interface.allocRemaining(f.arena, .limited(max_value)) catch |err| return f.fail("reading the value: {t}", .{err});
            break :piped std.mem.trimEnd(u8, all, "\r\n");
        } else try f.value(name, source);
        if (text.len == 0) return f.fail("the value for {s} is empty", .{name});
        if (secrets.hasMarker(text)) return f.fail("that's a hidden secret's marker, not its value. For a pasted key use {s}=env:SECRET_…, with the variable the marker names", .{name});
        var lines: std.ArrayList(u8) = .empty;
        const kept_spec = if (to) |path| try std.fmt.allocPrint(f.arena, "{s}={s}", .{ name, path }) else name;
        if (!secrets.validSpec(kept_spec)) return f.fail("{s} can't be used as a path here", .{file});
        try f.announce(&lines, name, kept_spec, text);
        try f.report(lines.items);

        // A pointer to a password manager is better kept than a copy. A
        // project's file can only point to 1Password.
        const pointer: ?Str = if (source) |from|
            if (after(from, "op://") != null or (to == null and (after(from, "pass:") != null or after(from, "keyring:") != null))) from else null
        else
            null;
        const in_keyring = pointer == null and to == null and try f.keep(name, text);
        const entry = pointer orelse if (in_keyring) try std.fmt.allocPrint(f.arena, "keyring:service=" ++ service ++ ",name={s}", .{name}) else text;
        if (to == null and pointer == null and !in_keyring) for ([_]Str{ "op://", "pass:", "keyring:", "file:", "env:" }) |start_|
            if (after(text, start_) != null) return f.fail("{s} looks like a place to find a key, not a key", .{name});

        const old = Io.Dir.cwd().readFileAlloc(f.io, file, f.arena, .limited(1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return f.fail("can't read {s} ({t})", .{ file, err }),
        };
        const new = try secrets.setEnvEntry(f.arena, old orelse "", name, entry);
        // A project's file keeps its own permissions; a new one is private.
        (if (to != null and old != null)
            Io.Dir.cwd().writeFile(f.io, .{ .sub_path = file, .data = new })
        else
            config.save(f.io, file, new)) catch |err| return f.fail("can't write {s} ({t})", .{ file, err });

        try out.print("saved {s} {s}; use it with: m.secret run {s} -- COMMAND\n", .{
            name,
            if (to != null) try std.fmt.allocPrint(f.arena, "in {s}", .{file}) else if (pointer != null) "as a pointer to its password manager" else if (in_keyring) "in the user's keyring" else try std.fmt.allocPrint(f.arena, "as plain text in {s}, readable only by the user, since no keyring is available", .{file}),
            kept_spec,
        });
        if (to != null and try f.committable(file)) try out.print("warning: Git doesn't ignore {s}, so add it to .gitignore before anything is committed\n", .{file});
        try out.flush();
    }

    /// Into the desktop keyring, and read back to be sure. A locked one asks
    /// the user, for up to 30 seconds.
    fn keep(f: Fetch, name: Str, text: Str) !bool {
        const label = try std.fmt.allocPrint(f.arena, "--label=Cinnamon: {s}", .{name});
        var child = std.process.spawn(f.io, .{
            .argv = &.{ "timeout", "30", "secret-tool", "store", label, "service", service, "name", name },
            .environ_map = f.env,
            .stdin = .pipe,
            .stdout = .ignore,
            .stderr = .ignore,
        }) catch return false;
        const wrote = if (child.stdin.?.writeStreamingAll(f.io, text)) true else |_| false;
        child.stdin.?.close(f.io);
        child.stdin = null;
        const term = child.wait(f.io) catch return false;
        if (!wrote or !term.success()) return false;
        const back = std.process.run(f.arena, f.io, .{ .argv = &.{ "timeout", "30", "secret-tool", "lookup", "service", service, "name", name }, .environ_map = f.env }) catch return false;
        return back.term.success() and std.mem.eql(u8, std.mem.trimEnd(u8, back.stdout, "\r\n"), text);
    }

    /// In a Git repository that doesn't ignore it.
    fn committable(f: Fetch, path: Str) !bool {
        const result = std.process.run(f.arena, f.io, .{ .argv = &.{ "git", "-C", std.fs.path.dirname(path) orelse ".", "check-ignore", "-q", "--", std.fs.path.basename(path) }, .environ_map = f.env }) catch return false;
        return result.term == .exited and result.term.exited == 1;
    }
};

fn plain(arena: Allocator, text: Str) !Str {
    var out: std.ArrayList(u8) = .empty;
    for (text) |c| if (c != '_' and c != '-' and c != ' ') try out.append(arena, std.ascii.toLower(c));
    return out.items;
}

fn after(text: Str, prefix: Str) ?Str {
    return if (std.mem.startsWith(u8, text, prefix)) text[prefix.len..] else null;
}

pub fn run(arena: Allocator, io: Io, env: *const Env, out: *Io.Writer, err: *Io.Writer, args: []const Str) !u8 {
    const f: Fetch = .{ .arena = arena, .io = io, .env = env, .err = err };
    return start(f, out, args) catch |e| if (e == error.Reported) 1 else e;
}

fn start(f: Fetch, out: *Io.Writer, args: []const Str) !u8 {
    if (args.len == 1 and std.mem.eql(u8, args[0], "list")) {
        try f.list(out);
        return 0;
    }
    if (args.len > 1 and std.mem.eql(u8, args[0], "search")) {
        try f.search(out, args[1..]);
        return 0;
    }
    if (args.len > 1 and std.mem.eql(u8, args[0], "save")) {
        try f.save(out, args[1..]);
        return 0;
    }
    if (args.len == 0 or !std.mem.eql(u8, args[0], "run")) return f.fail("usage: " ++ usage, .{});
    const split = for (args, 0..) |arg, i| {
        if (std.mem.eql(u8, arg, "--")) break i;
    } else return f.fail("usage: " ++ usage, .{});
    if (split < 2 or split + 1 == args.len) return f.fail("usage: " ++ usage, .{});

    var child = try f.env.clone(f.arena);
    var lines: std.ArrayList(u8) = .empty;
    for (args[1..split]) |spec| {
        const eq = std.mem.findScalar(u8, spec, '=');
        const name = spec[0 .. eq orelse spec.len];
        if (!secrets.validName(name) or !secrets.validSpec(spec)) return f.fail("{s} isn't NAME or NAME=SOURCE", .{name});
        const text = try f.value(name, if (eq) |at| spec[at + 1 ..] else null);
        try child.put(name, text);
        try f.announce(&lines, name, spec, text);
    }
    try f.report(lines.items);
    const command = args[split + 1 ..];
    // Windows itself doesn't know scripts, nor the programs in Git's /usr/bin.
    const argv = if (platform.is_windows) try std.mem.concat(f.arena, Str, &.{ &.{ platform.bash(f.io), "-c", "exec \"$@\"", "sairen" }, command }) else command;
    const failed = platform.replace(f.io, .{ .argv = argv, .environ_map = &child });
    return f.fail("can't run {s} ({t})", .{ args[split + 1], failed });
}
