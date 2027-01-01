//! `srn --sairen-tool vfs-review ID summary|list|take|destroy|info|checkpoint [NAME]|rollback [NAME]`:
//! layer functions as a process of their own, so `/review` can wait for them
//! without holding up the screen. Nothing the model sees mentions it.

const std = @import("std");
const vfs = @import("vfs.zig");
const is_macos = @import("platform").is_macos or @import("platform").is_windows;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Str = []const u8;

const merge_source = @embedFile("vfs.bash");
const review_source = @embedFile("vfs_review.bash");
const source = merge_source ++ review_source ++
    \\
    \\case $2 in
    \\  destroy) m.vfs destroy "$1" ;;
    \\  # A polite end is for the program itself, which is in the middle of a file.
    \\  take) trap '' TERM; m.vfs review "$1" take ;;
    \\  summary|list) m.vfs review "$1" "$2" ;;
    \\  info) __sairen_vfs_review_info "$1" ;;
    \\  checkpoint) if (( $# == 3 )); then m.vfs checkpoint "$1" "$3"; else m.vfs checkpoint "$1"; fi ;;
    \\  rollback) if (( $# == 3 )); then m.vfs rollback "$1" "$3"; else m.vfs rollback "$1"; fi ;;
    \\  *) exit 2 ;;
    \\esac
    \\
;

/// Bash takes this process's place, and so its parent: the running sairen,
/// which stays the same build after another one is installed.
pub fn run(arena: Allocator, io: Io, args: []const Str) !u8 {
    if (is_macos or args.len < 2 or args.len > 3 or !vfs.validId(args[0])) return 2;
    if (args.len == 3 and !std.mem.eql(u8, args[1], "checkpoint") and !std.mem.eql(u8, args[1], "rollback")) return 2;
    const script = try std.mem.concat(arena, u8, &.{ "__sairen_exe=/proc/$PPID/exe\n", source });
    if (args.len == 3) {
        return std.process.replace(io, .{ .argv = &.{ "bash", "-o", "pipefail", "-c", script, "sairen-review", args[0], args[1], args[2] } });
    }
    return std.process.replace(io, .{ .argv = &.{ "bash", "-o", "pipefail", "-c", script, "sairen-review", args[0], args[1] } });
}

/// Before a layer is destroyed: a review that was killed may have left a
/// user's file under a name only the layer knows. That gets a proper one, and
/// is said on stderr. The caller holds the layer's lock.
pub fn recover(arena: Allocator, io: Io, tmp: Io.Dir, rec: vfs.Record, inside: Str) !void {
    if (is_macos) return;
    const dir = try vfs.openLayer(io, tmp, rec.id);
    defer dir.close(io);
    for ([_]Str{ "staging", "rescued", "damaged" }) |name| {
        if (dir.statFile(io, name, .{ .follow_symlinks = false })) |_| break else |err| if (err != error.FileNotFound) return err;
    } else return;
    const program = try std.mem.concat(arena, u8, &.{ heredoc(merge_source, "merge_lib").?, heredoc(review_source, "recover_lib").?, "\nrecover(paths[0])\n" });
    var child = try std.process.spawn(io, .{
        // The arguments the merge helpers expect: no views, only the project.
        .argv = &.{ "python3", "-I", "-c", program, rec.root, "", "", rec.parent, inside },
        .cwd = .{ .dir = dir },
        .stdin = .ignore,
        .stdout = .ignore,
    });
    if (!(try child.wait(io)).success()) return error.Explained;
}

/// A program these scripts read into the variable `name`.
fn heredoc(text: Str, comptime name: Str) ?Str {
    const head = "read -r -d '' " ++ name ++ " <<'PY' || :\n";
    const from = (std.mem.find(u8, text, head) orelse return null) + head.len;
    const len = std.mem.find(u8, text[from..], "\nPY\n") orelse return null;
    return text[from..][0 .. len + 1];
}

test "both halves of what runs before a layer is destroyed are found" {
    try std.testing.expect(std.mem.startsWith(u8, heredoc(merge_source, "merge_lib").?, "import contextlib"));
    try std.testing.expect(std.mem.find(u8, heredoc(review_source, "recover_lib").?, "\ndef recover(") != null);
}
