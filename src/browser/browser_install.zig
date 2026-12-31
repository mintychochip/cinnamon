//! `cmn browser install`: at most one password prompt, no developer mode.
//!
//! Chrome on Linux ignores --load-extension and per-user registration, but
//! installs a packed extension named in its system folder, which is what
//! the password is for. On a Mac the same registration lives in the user's
//! own profile, so there's nothing to ask. The browser packs
//! it with a key made here, so nobody else can sign an update for this ID,
//! and only that ID may start the native messaging host.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const sys = @import("sys");
const Trace = @import("../core/trace.zig");
const config = @import("../config/config.zig");
const max_file_bytes = 4 * 1024 * 1024;
const pack_wait_s = 60;

const files = [_]struct { name: []const u8, data: []const u8 }{
    .{ .name = "manifest.json", .data = @embedFile("extension/manifest.json") },
    .{ .name = "background.js", .data = @embedFile("extension/background.js") },
    .{ .name = "page.js", .data = @embedFile("extension/page.js") },
    .{ .name = "tree.js", .data = @embedFile("extension/tree.js") },
    .{ .name = "mark.js", .data = @embedFile("extension/mark.js") },
};

const Browser = struct { name: []const u8, binaries: []const []const u8, system: []const u8, profile: []const u8 };
const browsers = if (sys.is_linux) [_]Browser{
    .{ .name = "Chrome", .binaries = &.{ "google-chrome", "google-chrome-stable" }, .system = "/usr/share/google-chrome/extensions", .profile = "google-chrome" },
    .{ .name = "Chromium", .binaries = &.{ "chromium", "chromium-browser" }, .system = "/usr/share/chromium/extensions", .profile = "chromium" },
    .{ .name = "Brave", .binaries = &.{ "brave-browser", "brave" }, .system = "/usr/share/chromium/extensions", .profile = "BraveSoftware/Brave-Browser" },
} else [_]Browser{
    .{ .name = "Chrome", .binaries = &.{"/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"}, .system = "", .profile = "Google/Chrome" },
    .{ .name = "Chromium", .binaries = &.{"/Applications/Chromium.app/Contents/MacOS/Chromium"}, .system = "", .profile = "Chromium" },
    .{ .name = "Brave", .binaries = &.{"/Applications/Brave Browser.app/Contents/MacOS/Brave Browser"}, .system = "", .profile = "BraveSoftware/Brave-Browser" },
};
const host_name = "dev.cinnamon.browser";

const Install = struct {
    arena: Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    out: *Io.Writer,
    err: *Io.Writer,
    dir: []const u8,

    fn problem(s: Install, comptime fmt: []const u8, args: anytype) !u8 {
        try s.err.print("cinnamon: " ++ fmt ++ "\n", args);
        try s.err.flush();
        return 1;
    }

    fn at(s: Install, name: []const u8) ![]const u8 {
        return std.fs.path.join(s.arena, &.{ s.dir, name });
    }

    fn read(s: Install, path: []const u8) !?[]const u8 {
        return Io.Dir.cwd().readFileAlloc(s.io, path, s.arena, .limited(max_file_bytes)) catch |e| switch (e) {
            error.FileNotFound => null,
            else => e,
        };
    }

    fn find(s: Install, b: Browser) !?[]const u8 {
        for (b.binaries) |binary| {
            // Applications aren't on PATH; they're where they're installed.
            if (std.fs.path.isAbsolute(binary)) {
                Io.Dir.cwd().access(s.io, binary, .{ .execute = true }) catch continue;
                return binary;
            }
            var dirs = std.mem.tokenizeScalar(u8, s.env.get("PATH") orelse "", ':');
            while (dirs.next()) |dir| {
                const path = try std.fs.path.join(s.arena, &.{ dir, binary });
                Io.Dir.cwd().access(s.io, path, .{ .execute = true }) catch continue;
                return path;
            }
        }
        return null;
    }

    fn profileBase(s: Install) ![]const u8 {
        const home = s.env.get("HOME") orelse return error.NoHome;
        if (!sys.is_linux) return std.fs.path.join(s.arena, &.{ home, "Library/Application Support" });
        return s.env.get("XDG_CONFIG_HOME") orelse try std.fs.path.join(s.arena, &.{ home, ".config" });
    }

    fn hostManifest(s: Install, b: Browser) ![]const u8 {
        return std.fs.path.join(s.arena, &.{ try s.profileBase(), b.profile, "NativeMessagingHosts", host_name ++ ".json" });
    }

    /// Where the browser looks for an extension somebody else packed.
    fn registration(s: Install, b: Browser, id: []const u8) ![]const u8 {
        if (sys.is_linux) return std.fmt.allocPrint(s.arena, "{s}/{s}.json", .{ b.system, id });
        return std.fs.path.join(s.arena, &.{ try s.profileBase(), b.profile, "External Extensions", try std.fmt.allocPrint(s.arena, "{s}.json", .{id}) });
    }

    /// Runs one short script as root, through the desktop's password prompt.
    fn asRoot(s: Install, script: []const u8, args: []const []const u8) !bool {
        try s.out.flush();
        const argv = try std.mem.concat(s.arena, []const u8, &.{ &.{ "pkexec", "/bin/sh", "-c", script, "cinnamon" }, args });
        var child = std.process.spawn(s.io, .{ .argv = argv }) catch return false;
        return (try child.wait(s.io)).success();
    }

    fn pack(s: Install, binary: []const u8) !void {
        var hash: std.crypto.hash.sha2.Sha256 = .init(.{});
        for (files) |f| hash.update(f.data);
        const digest = std.fmt.bytesToHex(hash.finalResult(), .lower);
        if (try s.read(try s.at("digest"))) |old| if (std.mem.eql(u8, old, &digest) and try s.read(try s.at("extension.crx")) != null) return;

        // Chrome only takes an update with a higher version, and each part
        // of one is 16 bits.
        const now: u64 = @intCast(@divTrunc(Io.Clock.real.now(s.io).nanoseconds, std.time.ns_per_s));
        const version = try std.fmt.allocPrint(s.arena, "1.{d}.{d}", .{ now >> 16, now & 0xffff });
        for (files) |f| {
            const data = if (std.mem.eql(u8, f.name, "manifest.json"))
                try std.mem.replaceOwned(u8, s.arena, f.data, "\"version\": \"0\"", try std.fmt.allocPrint(s.arena, "\"version\": \"{s}\"", .{version}))
            else
                f.data;
            try config.save(s.io, try s.at(try std.fs.path.join(s.arena, &.{ "extension", f.name })), data);
        }
        const key = try s.at("extension.pem");
        const profile = try s.at("pack-profile");
        defer Io.Dir.cwd().deleteTree(s.io, profile) catch {};
        Io.Dir.cwd().deleteFile(s.io, try s.at("extension.crx")) catch {};
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(s.arena, &.{
            binary,                                                             "--headless=new",                                                                  "--no-first-run",
            try std.fmt.allocPrint(s.arena, "--user-data-dir={s}", .{profile}), try std.fmt.allocPrint(s.arena, "--pack-extension={s}", .{try s.at("extension")}),
        });
        if (try s.read(key) != null) try argv.append(s.arena, try std.fmt.allocPrint(s.arena, "--pack-extension-key={s}", .{key}));
        _ = try std.process.run(s.arena, s.io, .{ .argv = argv.items, .timeout = .{ .duration = .{ .raw = .fromSeconds(pack_wait_s), .clock = .awake } } });
        if (try s.read(try s.at("extension.crx")) == null) return error.PackFailed;
        try Io.Dir.cwd().setFilePermissions(s.io, key, @fromBackingInt(@as(std.posix.mode_t, 0o600)), .{});
        try config.save(s.io, try s.at("version"), version);
        try config.save(s.io, try s.at("digest"), &digest);
    }

    fn install(s: Install) !u8 {
        var found: std.ArrayList(Browser) = .empty;
        var binary: []const u8 = "";
        for (browsers) |b| if (try s.find(b)) |path| {
            if (found.items.len == 0) binary = path;
            try found.append(s.arena, b);
        };
        if (found.items.len == 0) return s.problem("no Chrome, Chromium or Brave found; Firefox can't be driven this way", .{});
        var dir = try Io.Dir.cwd().createDirPathOpen(s.io, s.dir, .{ .permissions = @fromBackingInt(@as(std.posix.mode_t, 0o700)) });
        dir.close(s.io);
        s.pack(binary) catch |e| return s.problem("{s} couldn't pack the extension ({t})", .{ binary, e });
        const id = try crxId((try s.read(try s.at("extension.crx"))).?);

        // A native host can't be given arguments, hence the script.
        const exe = try sys.ownExePath(s.arena, s.io);
        const launcher = try s.at("host.sh");
        try config.save(s.io, launcher, try std.fmt.allocPrint(s.arena, "#!/bin/sh\nexec {s} --cinnamon-browser-host {s}\n", .{ try quoted(s.arena, exe), try quoted(s.arena, s.dir) }));
        try Io.Dir.cwd().setFilePermissions(s.io, launcher, @fromBackingInt(@as(std.posix.mode_t, 0o700)), .{});
        const manifest = try std.json.Stringify.valueAlloc(s.arena, .{
            .name = host_name,
            .description = "Connects cinnamon to this browser",
            .path = launcher,
            .type = "stdio",
            .allowed_origins = [_][]const u8{try std.fmt.allocPrint(s.arena, "chrome-extension://{s}/", .{id})},
        }, .{});
        for (found.items) |b| try config.save(s.io, try s.hostManifest(b), manifest);

        const entry = try std.json.Stringify.valueAlloc(s.arena, .{
            .external_crx = try s.at("extension.crx"),
            .external_version = (try s.read(try s.at("version"))) orelse return error.PackFailed,
        }, .{});
        var targets: std.ArrayList([]const u8) = .empty;
        try targets.append(s.arena, entry);
        for (found.items) |b| {
            const target = try s.registration(b, id);
            if (try s.read(target)) |old| if (std.mem.eql(u8, old, entry)) continue;
            try targets.append(s.arena, target);
        }
        if (targets.items.len > 1) {
            if (sys.is_linux) {
                try s.out.writeAll("Registering the extension needs your password once.\n");
                if (!try s.asRoot("umask 022; entry=$1; shift; for f; do mkdir -p \"${f%/*}\" && printf %s \"$entry\" >\"$f\" || exit 1; done", targets.items))
                    return s.problem("the extension wasn't registered; run cmn browser install again to retry", .{});
            } else for (targets.items[1..]) |target| try config.save(s.io, target, entry);
        }
        try config.save(s.io, try s.at("id"), id);
        for (found.items) |b| try s.out.print("Installed for {s}.\n", .{b.name});
        try s.out.writeAll("Restart the browser if it's open, then start a new cinnamon session.\ncinnamon drives only tabs it opens, plus any you share with its toolbar button.\n");
        try s.out.flush();
        return 0;
    }

    fn uninstall(s: Install) !u8 {
        const id = try s.read(try s.at("id")) orelse return s.problem("the browser extension isn't installed", .{});
        var targets: std.ArrayList([]const u8) = .empty;
        for (browsers) |b| {
            const target = try s.registration(b, id);
            if (try s.read(target) != null) try targets.append(s.arena, target);
        }
        if (sys.is_linux) {
            if (targets.items.len > 0 and !try s.asRoot("rm -f -- \"$@\"", targets.items))
                return s.problem("the extension is still registered; run cmn browser uninstall again to retry", .{});
        } else for (targets.items) |target| Io.Dir.cwd().deleteFile(s.io, target) catch {};
        for (browsers) |b| Io.Dir.cwd().deleteFile(s.io, try s.hostManifest(b)) catch {};
        try Io.Dir.cwd().deleteTree(s.io, s.dir);
        try s.out.writeAll("Removed. The browser drops the extension when it next starts.\n");
        try s.out.flush();
        return 0;
    }
};

/// CRX3 stores the ID as 16 bytes in its signed header; Chrome spells it
/// with a to p for the hex digits.
fn crxId(crx: []const u8) ![]const u8 {
    const field = "\x82\xf1\x04\x12\x0a\x10";
    const at = std.mem.find(u8, crx, field) orelse return error.PackFailed;
    if (!std.mem.startsWith(u8, crx, "Cr24") or crx.len < at + field.len + 16) return error.PackFailed;
    const S = struct {
        var id: [32]u8 = undefined;
    };
    for (crx[at + field.len ..][0..16], 0..) |byte, i| {
        S.id[i * 2] = 'a' + (byte >> 4);
        S.id[i * 2 + 1] = 'a' + (byte & 15);
    }
    return &S.id;
}

fn quoted(arena: Allocator, text: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "'{s}'", .{try std.mem.replaceOwned(u8, arena, text, "'", "'\\''")});
}

pub fn installed(arena: Allocator, io: Io, env: *const std.process.Environ.Map) bool {
    const path = Trace.statePath(arena, env, "browser/id") catch return false;
    Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

pub fn run(arena: Allocator, io: Io, env: *const std.process.Environ.Map, out: *Io.Writer, err: *Io.Writer, verb: []const u8) !u8 {
    const s: Install = .{ .arena = arena, .io = io, .env = env, .out = out, .err = err, .dir = try Trace.statePath(arena, env, "browser") };
    if (std.mem.eql(u8, verb, "install")) return s.install();
    if (std.mem.eql(u8, verb, "uninstall")) return s.uninstall();
    return s.problem("usage: cmn browser install | uninstall", .{});
}

test "a packed extension's ID is read from its header" {
    try std.testing.expectEqualStrings("abcdefghijklmnopabcdefghijklmnop", try crxId("Cr24....\x82\xf1\x04\x12\x0a\x10\x01\x23\x45\x67\x89\xab\xcd\xef\x01\x23\x45\x67\x89\xab\xcd\xef"));
    try std.testing.expectError(error.PackFailed, crxId("Cr24"));
}
