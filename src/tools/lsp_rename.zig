//! Strict, workspace-local interpretation of LSP text edits.
const std = @import("std");
const platform = @import("platform");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Value = std.json.Value;
const change = @import("change.zig");
pub const open_version = 1;
const max_file = 8 * 1024 * 1024;
const max_workspace = 64 * 1024 * 1024;
const max_files = 1024;
const max_edits = 100_000;

pub const Encoding = enum {
    utf8,
    utf16,
    utf32,

    pub fn parse(value: Value) ?Encoding {
        if (value == .null) return .utf16;
        if (value != .string) return null;
        for ([_][]const u8{ "utf-8", "utf-16", "utf-32" }, [_]Encoding{ .utf8, .utf16, .utf32 }) |name, encoding|
            if (std.mem.eql(u8, value.string, name)) return encoding;
        return null;
    }
};

const Position = struct {
    bytes: usize = 0,
    words: usize = 0,
    points: usize = 0,

    pub fn units(p: Position, encoding: Encoding) usize {
        return switch (encoding) {
            .utf8 => p.bytes,
            .utf16 => p.words,
            .utf32 => p.points,
        };
    }
};

// Unlike highlighting, never clamp a position or split a Unicode character.
fn locate(line: []const u8, column: usize, encoding: Encoding) !Position {
    var p: Position = .{};
    while (p.units(encoding) < column and p.bytes < line.len) {
        const len = std.unicode.utf8ByteSequenceLength(line[p.bytes]) catch return error.BadText;
        p.bytes += len;
        p.words += if (len == 4) @as(usize, 2) else 1;
        p.points += 1;
    }
    if (p.units(encoding) != column) return error.BadPosition;
    return p;
}

const Line = struct { from: usize, to: usize };
const Lines = struct {
    text: []const u8,
    next: ?usize = 0,

    fn take(it: *Lines) ?Line {
        const from = it.next orelse return null;
        const to = std.mem.findAnyPos(u8, it.text, from, "\r\n") orelse {
            it.next = null;
            return .{ .from = from, .to = it.text.len };
        };
        it.next = to + @as(usize, if (std.mem.startsWith(u8, it.text[to..], "\r\n")) 2 else 1);
        return .{ .from = from, .to = to };
    }
};

pub fn requestPosition(text: []const u8, line: usize, column: usize) !Position {
    if (line == 0 or column == 0) return error.BadPosition;
    var lines: Lines = .{ .text = text };
    for (1..line) |_| _ = lines.take() orelse return error.BadPosition;
    const row = lines.take() orelse return error.BadPosition;
    return locate(text[row.from..row.to], column - 1, .utf8);
}

fn field(value: Value, name: []const u8) Value {
    return if (value == .object) value.object.get(name) orelse .null else .null;
}

fn unsigned(value: Value) !usize {
    if (value != .integer or value.integer > std.math.maxInt(i32)) return error.BadPosition;
    return std.math.cast(usize, value.integer) orelse error.BadPosition;
}

fn uriPath(a: Allocator, uri: []const u8) ![]const u8 {
    const rest = if (std.ascii.startsWithIgnoreCase(uri, "file://")) uri[7..] else return error.NotLocalUri;
    const slash = std.mem.findScalar(u8, rest, '/') orelse return error.NotLocalUri;
    if (slash != 0 and !std.ascii.eqlIgnoreCase(rest[0..slash], "localhost")) return error.NotLocalUri;
    const raw = if (comptime @import("platform").is_windows) blk: {
        const s = rest[slash..];
        break :blk if (s.len >= 3 and std.ascii.isAlphabetic(s[1]) and s[2] == ':') s[1..] else s;
    } else rest[slash..];
    const path = try a.alloc(u8, raw.len);
    var from: usize = 0;
    var to: usize = 0;
    while (from < raw.len) : (to += 1) {
        const c = raw[from];
        if (c == '?' or c == '#') return error.NotLocalUri;
        if (c == '%') {
            if (raw.len - from < 3) return error.NotLocalUri;
            const high = std.fmt.charToDigit(raw[from + 1], 16) catch return error.NotLocalUri;
            const low = std.fmt.charToDigit(raw[from + 2], 16) catch return error.NotLocalUri;
            path[to] = high * 16 + low;
            from += 3;
        } else {
            path[to] = c;
            from += 1;
        }
    }
    return path[0..to];
}

const Snapshot = struct { path: []const u8, text: []const u8, stat: Io.File.Stat };
const File = struct { orig: Snapshot, edits: []Edit, result: []const u8 };
const Edit = struct {
    from: Endpoint,
    to: Endpoint,
    text: []const u8,
    order: usize,

    const Endpoint = struct { line: usize, byte: usize, offset: usize };

    fn endpoint(enc: Encoding, text: []const u8, lines: []const u32, p: Value, budget: *usize) !Endpoint {
        const line = try unsigned(field(p, "line"));
        if (line >= lines.len) return error.BadPosition;
        const from: usize = lines[line];
        var to: usize = text.len;
        if (line + 1 < lines.len) {
            to = lines[line + 1] - 1;
            if (text[to] == '\n' and to > from and text[to - 1] == '\r') to -= 1;
        }
        const row = text[from..to];
        const col = try unsigned(field(p, "character"));
        if (col > row.len) return error.BadPosition;
        const byte = if (enc == .utf8) utf8: {
            if (col < row.len and row[col] & 0xc0 == 0x80) return error.BadPosition;
            break :utf8 col;
        } else convert: {
            // Bound repeated scans of long lines (e.g. minified source).
            if (col > budget.*) return error.WorkspaceTooLarge;
            budget.* -= col;
            break :convert (try locate(row, col, enc)).bytes;
        };
        return .{ .line = line + 1, .byte = byte + 1, .offset = from + byte };
    }

    fn less(_: void, a: Edit, b: Edit) bool {
        if (a.from.offset != b.from.offset) return a.from.offset < b.from.offset;
        return a.order < b.order;
    }
};

const Parent = struct {
    dir: Io.Dir,
    leaf: []const u8,

    fn close(p: Parent, io: Io, root: Io.Dir) void {
        if (p.dir.handle != root.handle) p.dir.close(io);
    }
};

pub const AppliedFile = struct {
    path: []const u8,
    text: []const u8,
    stat: Io.File.Stat,
};

pub const ApplyOptions = struct {
    label: []const u8 = "quick-fix",
    encoding: Encoding = .utf16,
    root: Io.Dir,
    /// When non-null, every file touched by the edit must match an entry here.
    allowed_files: ?[]const []const u8 = null,
    /// Expected document version for `opened_path` in `documentChanges`.
    opened_version: i64 = open_version,
    /// When non-null, reject if `opened_path`'s current bytes don't match.
    expected_hash: ?u64 = null,
};

/// Validates and atomically applies a `WorkspaceEdit` anchored at `opened_path`.
/// Rejects edits outside `allowed_files` (when set), resource ops,
/// `needsConfirmation`, symlinks, `..`, non-regular files, overlapping edits,
/// and stale file stamps. Returns the newly written files (empty when
/// rejected or when no bytes changed).
pub fn applyWorkspaceEdit(
    a: Allocator,
    gpa: Allocator,
    io: Io,
    cwd: []const u8,
    opened_path: []const u8,
    workspace: Value,
    options: ApplyOptions,
) ![]const AppliedFile {
    var sink_buf: [64]u8 = undefined;
    var sink: Io.Writer.Discarding = .init(&sink_buf);
    var plan: Plan = .{
        .a = a,
        .gpa = gpa,
        .io = io,
        .cwd = cwd,
        .root = options.root,
        .err = &sink.writer,
        .encoding = options.encoding,
        .label = options.label,
        .opened_version = options.opened_version,
    };
    if (options.allowed_files) |raw_allowed| {
        var list: std.ArrayList([]const u8) = .empty;
        for (raw_allowed) |entry| {
            const rel = plan.relative(entry) catch continue;
            try list.append(a, rel);
        }
        plan.allowed_files = list.items;
    }
    const opened = plan.target(opened_path) catch return &.{};
    if (options.expected_hash) |want| {
        if (std.hash.Wyhash.hash(0, opened.text) != want) return &.{};
    }
    if (!(try plan.collect(opened, workspace))) return &.{};
    if (plan.files.items.len == 0) return &.{};
    plan.stillCurrent(opened) catch return &.{};
    for (plan.files.items) |file| plan.stillCurrent(file.orig) catch return &.{};
    var applied: std.ArrayList(AppliedFile) = .empty;
    for (plan.files.items) |file| {
        const wrote = plan.replace(file) catch return applied.items;
        if (!wrote) continue;
        const dir = plan.parent(file.orig.path) catch return applied.items;
        defer dir.close(io, plan.root);
        const handle, const new_stat = plan.regular(dir) catch return applied.items;
        handle.close(io);
        try applied.append(a, .{
            .path = file.orig.path,
            .text = file.result,
            .stat = new_stat,
        });
    }
    return applied.items;
}

pub const Plan = struct {
    a: Allocator,
    gpa: Allocator,
    io: Io,
    cwd: []const u8,
    root: Io.Dir,
    err: *Io.Writer,
    encoding: Encoding = .utf16,
    label: []const u8 = "rename",
    /// When non-null, every touched file's workspace-relative path must match
    /// an entry in this slice.
    allowed_files: ?[]const []const u8 = null,
    /// Expected document version for `opened` in `documentChanges`.
    opened_version: i64 = open_version,
    files: std.ArrayList(File) = .empty,
    seen: std.StringHashMapUnmanaged(void) = .empty,
    bytes: usize = 0,
    edits: usize = 0,
    scan_budget: usize = 128 * 1024 * 1024,

    fn relative(p: Plan, raw: []const u8) ![]const u8 {
        if (raw.len == 0 or raw[raw.len - 1] == '/' or std.mem.eql(u8, std.fs.path.basename(raw), ".") or
            !std.unicode.utf8ValidateSlice(raw) or std.mem.findScalar(u8, raw, 0) != null) return error.BadPath;
        // Do not normalize away a possible symlink traversal (link/../file).
        var components = std.mem.tokenizeScalar(u8, raw, '/');
        while (components.next()) |part| if (std.mem.eql(u8, part, "..")) return error.OutsideWorkspace;
        const abs = try std.fs.path.resolve(p.a, &.{ p.cwd, raw });
        if (std.mem.eql(u8, p.cwd, "/")) return if (abs.len > 1) abs[1..] else error.BadPath;
        if (!std.mem.startsWith(u8, abs, p.cwd) or abs.len <= p.cwd.len + 1 or (abs[p.cwd.len] != '/' and abs[p.cwd.len] != '\\')) return error.OutsideWorkspace;
        return abs[p.cwd.len + 1 ..];
    }

    // Descend one component at a time and never dereference a symlink.
    // Keep the resulting parent descriptor for the subsequent atomic rename.
    fn parent(p: Plan, path: []const u8) !Parent {
        var current: Parent = .{ .dir = p.root, .leaf = std.fs.path.basename(path) };
        errdefer current.close(p.io, p.root);
        if (std.fs.path.dirname(path)) |dirname| {
            var parts = std.mem.tokenizeScalar(u8, dirname, '/');
            while (parts.next()) |part| {
                const child = current.dir.openDir(p.io, part, .{ .follow_symlinks = false }) catch |why| switch (why) {
                    error.NotDir, error.SymLinkLoop => return error.UnsafePath,
                    else => return why,
                };
                current.close(p.io, p.root);
                current.dir = child;
            }
        }
        return current;
    }

    fn regular(p: Plan, dir: Parent) !struct { Io.File, Io.File.Stat } {
        const handle = try dir.dir.openFile(p.io, dir.leaf, .{ .follow_symlinks = false, .path_only = true });
        errdefer handle.close(p.io);
        const stat = try handle.stat(p.io);
        if (stat.kind != .file) return error.UnsafePath;
        return .{ handle, stat };
    }

    fn same(a: Io.File.Stat, b: Io.File.Stat) bool {
        return a.inode == b.inode and a.size == b.size and
            a.mtime.nanoseconds == b.mtime.nanoseconds and a.ctime.nanoseconds == b.ctime.nanoseconds;
    }

    fn snapshot(p: Plan, path: []const u8) !Snapshot {
        const dir = try p.parent(path);
        defer dir.close(p.io, p.root);
        const handle, const stat = try p.regular(dir);
        defer handle.close(p.io);
        if (stat.size > max_file) return error.FileTooLarge;
        // Reopen the verified regular file, not a potentially swapped path.
        const file = try @import("platform").reopen(p.io, handle);
        defer file.close(p.io);
        const text = try p.a.alloc(u8, @intCast(stat.size));
        if (try file.readPositionalAll(p.io, text, 0) != text.len or !same(stat, try file.stat(p.io))) return error.FileChanged;
        if (!std.unicode.utf8ValidateSlice(text)) return error.BadText;
        return .{ .path = path, .text = text, .stat = stat };
    }

    pub fn target(p: Plan, raw: []const u8) !Snapshot {
        return p.snapshot(try p.relative(raw));
    }

    fn unchanged(p: Plan, orig: Snapshot, dir: Parent) !void {
        const file, const stat = try p.regular(dir);
        defer file.close(p.io);
        if (!same(orig.stat, stat)) return error.FileChanged;
    }

    fn stillCurrent(p: Plan, orig: Snapshot) !void {
        const dir = try p.parent(orig.path);
        defer dir.close(p.io, p.root);
        try p.unchanged(orig, dir);
    }

    fn add(p: *Plan, opened: Snapshot, uri: Value, version: Value, edits: Value, annotations: Value) !void {
        if (uri != .string or edits != .array) return error.BadWorkspaceEdit;
        const path = try p.relative(try uriPath(p.a, uri.string));
        if (p.allowed_files) |allowed| {
            var ok = false;
            for (allowed) |entry| if (std.mem.eql(u8, path, entry)) {
                ok = true;
                break;
            };
            if (!ok) return error.FileNotAllowed;
        }
        if (p.seen.count() >= max_files or edits.array.items.len > max_edits - p.edits) return error.WorkspaceTooLarge;
        const slot = try p.seen.getOrPut(p.a, path);
        if (slot.found_existing) return error.DuplicateDocument;
        const is_opened = std.mem.eql(u8, path, opened.path);
        // gopls uses version 0 for an unopened, on-disk document.
        const expected_version: i64 = if (is_opened) p.opened_version else 0;
        if (version != .null and (version != .integer or version.integer != expected_version)) return error.WrongVersion;
        const orig = if (is_opened) opened else try p.snapshot(path);
        if (orig.text.len > max_workspace - p.bytes) return error.WorkspaceTooLarge;
        p.bytes += orig.text.len;
        if (edits.array.items.len == 0) return;
        var scratch = std.heap.ArenaAllocator.init(p.gpa);
        defer scratch.deinit();
        var table: std.ArrayList(u32) = .empty;
        var lines: Lines = .{ .text = orig.text };
        while (lines.take()) |line| try table.append(scratch.allocator(), @intCast(line.from));
        const sorted = try p.a.alloc(Edit, edits.array.items.len);
        for (edits.array.items, sorted, 0..) |edit, *dst, i| {
            const new = field(edit, "newText");
            if (new != .string or field(edit, "snippet") != .null) return error.UnsupportedTextEdit;
            const id = field(edit, "annotationId");
            if (id != .null) {
                if (id != .string) return error.BadAnnotation;
                const annotation = field(annotations, id.string);
                if (field(annotation, "label") != .string) return error.BadAnnotation;
                const confirmation = field(annotation, "needsConfirmation");
                if (confirmation != .null and confirmation != .bool) return error.BadAnnotation;
                if (confirmation == .bool and confirmation.bool) return error.AnnotatedEdit;
            }
            const range = field(edit, "range");
            dst.* = .{
                .from = try Edit.endpoint(p.encoding, orig.text, table.items, field(range, "start"), &p.scan_budget),
                .to = try Edit.endpoint(p.encoding, orig.text, table.items, field(range, "end"), &p.scan_budget),
                .text = new.string,
                .order = i,
            };
            if (dst.to.offset < dst.from.offset) return error.BadPosition;
        }
        std.mem.sortUnstable(Edit, sorted, {}, Edit.less);
        var cursor: usize = 0;
        var new_len: usize = 0;
        for (sorted) |edit| {
            if (edit.from.offset < cursor) return error.OverlappingEdits;
            new_len += edit.from.offset - cursor + edit.text.len;
            if (new_len > max_workspace - p.bytes) return error.WorkspaceTooLarge;
            cursor = edit.to.offset;
        }
        new_len += orig.text.len - cursor;
        if (new_len > max_workspace - p.bytes) return error.WorkspaceTooLarge;
        p.bytes += new_len;
        const result = try p.a.alloc(u8, new_len);
        var writer = Io.Writer.fixed(result);
        cursor = 0;
        for (sorted) |edit| {
            try writer.writeAll(orig.text[cursor..edit.from.offset]);
            try writer.writeAll(edit.text);
            cursor = edit.to.offset;
        }
        try writer.writeAll(orig.text[cursor..]);
        p.edits += sorted.len;
        try p.files.append(p.a, .{ .orig = orig, .edits = sorted, .result = result });
    }

    pub fn collect(p: *Plan, opened: Snapshot, workspace: Value) !bool {
        if (workspace != .object) return p.reject(.null, error.BadWorkspaceEdit);
        const changes = field(workspace, "changes");
        const documents = field(workspace, "documentChanges");
        const annotations = field(workspace, "changeAnnotations");
        if (annotations != .null and annotations != .object) return p.reject(.null, error.BadAnnotation);
        if ((changes != .null and changes != .object) or (documents != .null and documents != .array)) return p.reject(.null, error.BadWorkspaceEdit);
        if (changes == .object and changes.object.count() != 0 and documents == .array and documents.array.items.len != 0)
            return p.reject(.null, error.MixedRepresentations);
        if (changes == .object) {
            var it = changes.object.iterator();
            while (it.next()) |entry| {
                const uri: Value = .{ .string = entry.key_ptr.* };
                p.add(opened, uri, .null, entry.value_ptr.*, annotations) catch |why| return p.reject(uri, why);
            }
        }
        if (documents == .array) for (documents.array.items) |entry| {
            if (field(entry, "kind") != .null) return p.reject(field(entry, "uri"), error.ResourceOperation);
            const doc = field(entry, "textDocument");
            const uri = field(doc, "uri");
            p.add(opened, uri, field(doc, "version"), field(entry, "edits"), annotations) catch |why| return p.reject(uri, why);
        };
        return true;
    }

    fn reject(p: Plan, uri: Value, why: anyerror) !bool {
        _ = try p.failure(if (uri == .string) uri.string else "workspace edit", why);
        return false;
    }

    pub fn failure(p: Plan, path: []const u8, why: anyerror) !u8 {
        try p.err.print("cinnamon: {s}: ", .{p.label});
        try std.json.Stringify.value(path, .{}, p.err);
        try p.err.writeAll(": ");
        switch (why) {
            error.NotLocalUri => try p.err.writeAll("expected a local file URI"),
            error.BadPath => try p.err.writeAll("expected a UTF-8 path to a file"),
            error.OutsideWorkspace => try p.err.writeAll("path must stay inside the current directory and cannot contain '..'"),
            error.FileNotAllowed => try p.err.writeAll("edit touches a file outside the allowed set"),
            error.UnsafePath, error.SymLinkLoop => try p.err.writeAll("expected a regular file reached without symlinks"),
            error.BadText => try p.err.writeAll("expected UTF-8 text"),
            error.BadPosition => try p.err.writeAll("server returned an invalid range or split a Unicode character"),
            error.OverlappingEdits => try p.err.writeAll("server returned overlapping text edits"),
            error.UnsupportedTextEdit => try p.err.writeAll("server returned a non-plain-text edit"),
            error.BadAnnotation => try p.err.writeAll("server returned a malformed or undefined edit annotation"),
            error.AnnotatedEdit => try p.err.writeAll("server requires separate confirmation for an edit; use an LSP client that supports it"),
            error.ResourceOperation => try p.err.writeAll("server requested a file create, delete or move; only text edits are supported"),
            error.BadWorkspaceEdit => try p.err.writeAll("server returned a malformed workspace edit"),
            error.MixedRepresentations => try p.err.writeAll("server returned both changes and documentChanges; refusing an ambiguous edit"),
            error.DuplicateDocument => try p.err.writeAll("server returned multiple entries for the same file"),
            error.WrongVersion => try p.err.writeAll("server returned a version that cannot be verified against the open file"),
            error.FileChanged => try p.err.print("file changed during {s}; retry with the current contents", .{p.label}),
            error.FileTooLarge => try p.err.print("file exceeds the 8 MiB {s} limit", .{p.label}),
            error.WorkspaceTooLarge => try p.err.print("workspace edit exceeds {s} limits; use the language server directly for large changes", .{p.label}),
            else => try p.err.writeAll(@errorName(why)),
        }
        try p.err.writeByte('\n');
        try p.err.flush();
        return 1;
    }

    fn replace(p: Plan, file: File) !bool {
        const dir = try p.parent(file.orig.path);
        defer dir.close(p.io, p.root);
        try p.unchanged(file.orig, dir);
        if (std.mem.eql(u8, file.orig.text, file.result)) return false;
        var temp = try dir.dir.createFileAtomic(p.io, dir.leaf, .{ .replace = true, .permissions = platform.withMode(0o600) });
        defer temp.deinit(p.io);
        try temp.file.writeStreamingAll(p.io, file.result);
        // Creation permissions are subject to umask, so set the exact mode
        // after writing (writes may also clear special mode bits).
        try temp.file.setPermissions(p.io, file.orig.stat.permissions);
        try p.unchanged(file.orig, dir);
        try temp.replace(p.io);
        return true;
    }

    pub fn finish(p: Plan, opened: Snapshot, env: *const std.process.Environ.Map, out: *Io.Writer, apply: bool) !u8 {
        p.stillCurrent(opened) catch |why| return p.failure(opened.path, why);
        for (p.files.items) |file| p.stillCurrent(file.orig) catch |why| return p.failure(file.orig.path, why);
        if (apply) {
            var replaced: usize = 0;
            for (p.files.items) |file| {
                if (p.replace(file)) |wrote| {
                    if (wrote) {
                        replaced += 1;
                        const start = file.edits[0].from.offset;
                        const old_len = file.edits[file.edits.len - 1].to.offset - start;
                        const new_len = file.result.len - (file.orig.text.len - old_len);
                        var scratch = std.heap.ArenaAllocator.init(p.gpa);
                        defer scratch.deinit();
                        change.send(scratch.allocator(), p.io, env, change.ofEdit(file.orig.path, file.orig.text, file.result, start, old_len, new_len));
                    }
                } else |why| {
                    try p.err.print("cinnamon: {s}: stopped after replacing {d} file(s)\n", .{ p.label, replaced });
                    return p.failure(file.orig.path, why);
                }
            }
            try out.print("Applied rename: {d} text edit(s) in {d} file(s); {d} file(s) replaced.\n", .{ p.edits, p.files.items.len, replaced });
        } else {
            try out.print("Rename preview: {d} text edit(s) in {d} file(s) (not applied; rerun with --apply before PATH).\n", .{ p.edits, p.files.items.len });
            for (p.files.items) |file| {
                try std.json.Stringify.value(file.orig.path, .{}, out);
                try out.writeByte('\n');
                for (file.edits) |edit| {
                    try out.print("  {d}:{d}-{d}:{d} ", .{ edit.from.line, edit.from.byte, edit.to.line, edit.to.byte });
                    try previewText(out, file.orig.text[edit.from.offset..edit.to.offset]);
                    try out.writeAll(" -> ");
                    try previewText(out, edit.text);
                    try out.writeByte('\n');
                }
            }
        }
        try out.flush();
        return 0;
    }
};

fn previewText(out: *Io.Writer, text: []const u8) !void {
    var end = @min(text.len, 160);
    while (end < text.len and text[end] & 0xc0 == 0x80) end -= 1;
    try std.json.Stringify.value(text[0..end], .{}, out);
    if (end < text.len) try out.print(" (+{d} bytes)", .{text.len - end});
}

test "Plan uses parameterized label in failure messages" {
    const testing = std.testing;
    var buf: [256]u8 = undefined;
    var w = Io.Writer.fixed(&buf);
    const plan: Plan = .{.root = .cwd(), 
        .a = testing.allocator,
        .gpa = testing.allocator,
        .io = testing.io,
        .cwd = "/tmp",
        .err = &w,
        .label = "quick-fix",
    };
    try testing.expectEqual(@as(u8, 1), try plan.failure("a.zig", error.FileChanged));
    try testing.expectEqualStrings(
        "cinnamon: quick-fix: \"a.zig\": file changed during quick-fix; retry with the current contents\n",
        w.buffered(),
    );

    w = Io.Writer.fixed(&buf);
    const allow_plan: Plan = .{.root = .cwd(), 
        .a = testing.allocator,
        .gpa = testing.allocator,
        .io = testing.io,
        .cwd = "/tmp",
        .err = &w,
        .label = "quick-fix",
    };
    try testing.expectEqual(@as(u8, 1), try allow_plan.failure("b.zig", error.FileNotAllowed));
    try testing.expectEqualStrings(
        "cinnamon: quick-fix: \"b.zig\": edit touches a file outside the allowed set\n",
        w.buffered(),
    );
}

test "applyWorkspaceEdit enforces allowed_files and expected_hash" {
    if (@import("platform").is_windows) return error.SkipZigTest; // uses POSIX openat/renameat2
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const a_path = "a.zig";
    const b_path = "b.zig";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = a_path, .data = "const x = 1;\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = b_path, .data = "const y = 2;\n" });
    const cwd = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    const a_abs = if (comptime @import("platform").is_windows)
        try std.mem.replaceOwned(u8, a, try std.fs.path.join(a, &.{ cwd, a_path }), "\\", "/")
    else
        try std.fs.path.join(a, &.{ cwd, a_path });
    const b_abs = if (comptime @import("platform").is_windows)
        try std.mem.replaceOwned(u8, a, try std.fs.path.join(a, &.{ cwd, b_path }), "\\", "/")
    else
        try std.fs.path.join(a, &.{ cwd, b_path });

    // Out-of-scope edit affecting b.zig is rejected entirely; a.zig stays unchanged.
    const out_of_scope_json = try std.fmt.allocPrint(a,
        \\{{"changes":{{
        \\  "file://{s}":[{{"range":{{"start":{{"line":0,"character":10}},"end":{{"line":0,"character":11}}}},"newText":"9"}}],
        \\  "file://{s}":[{{"range":{{"start":{{"line":0,"character":10}},"end":{{"line":0,"character":11}}}},"newText":"8"}}]
        \\}}}}
    , .{ a_abs, b_abs });
    const out_of_scope = try std.json.parseFromSliceLeaky(Value, a, out_of_scope_json, .{});
    const rejected = try applyWorkspaceEdit(a, testing.allocator, testing.io, cwd, a_path, out_of_scope, .{
        .root = tmp.dir,
        .allowed_files = &.{a_path},
    });
    try testing.expectEqual(@as(usize, 0), rejected.len);
    try testing.expectEqualStrings("const x = 1;\n", try tmp.dir.readFileAlloc(testing.io, a_path, a, .limited(1024)));
    try testing.expectEqualStrings("const y = 2;\n", try tmp.dir.readFileAlloc(testing.io, b_path, a, .limited(1024)));

    // Mismatched expected_hash rejects before modifying anything.
    const in_scope_json = try std.fmt.allocPrint(a,
        \\{{"changes":{{
        \\  "file://{s}":[{{"range":{{"start":{{"line":0,"character":10}},"end":{{"line":0,"character":11}}}},"newText":"9"}}]
        \\}}}}
    , .{a_abs});
    const in_scope = try std.json.parseFromSliceLeaky(Value, a, in_scope_json, .{});
    const stale = try applyWorkspaceEdit(a, testing.allocator, testing.io, cwd, a_path, in_scope, .{
        .root = tmp.dir,
        .allowed_files = &.{a_path},
        .expected_hash = 0,
    });
    try testing.expectEqual(@as(usize, 0), stale.len);
    try testing.expectEqualStrings("const x = 1;\n", try tmp.dir.readFileAlloc(testing.io, a_path, a, .limited(1024)));

    // In-scope edit with matching hash applies atomically.
    const good_hash = std.hash.Wyhash.hash(0, "const x = 1;\n");
    const applied = try applyWorkspaceEdit(a, testing.allocator, testing.io, cwd, a_path, in_scope, .{
        .root = tmp.dir,
        .allowed_files = &.{a_path},
        .expected_hash = good_hash,
    });
    try testing.expectEqual(@as(usize, 1), applied.len);
    try testing.expectEqualStrings("a.zig", applied[0].path);
    try testing.expectEqualStrings("const x = 9;\n", applied[0].text);
    try testing.expectEqualStrings("const x = 9;\n", try tmp.dir.readFileAlloc(testing.io, a_path, a, .limited(1024)));
}
