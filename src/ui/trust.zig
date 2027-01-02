//! A separate session so opening the dialog never starts the agent.
const std = @import("std");
const tui = @import("tui");
const platform = @import("platform");

pub fn confirm(gpa: std.mem.Allocator, out: *std.Io.Writer, cwd: []const u8) !bool {
    const path = try shown(gpa, cwd);
    defer gpa.free(path);
    var session = try tui.Session.init(gpa, out, .{ .alternate_screen = true, .hide_cursor = true });
    defer session.deinit();
    var canvas = tui.Canvas.init(gpa);
    defer canvas.deinit();
    var trust = false;
    try session.clear();
    while (true) {
        const fits = try draw(try canvas.begin(tui.size()), path, trust);
        try session.present(&canvas, .{ .row = 0, .col = 0 });
        switch (try session.next(-1)) {
            .eof => return false,
            .resize => try session.clear(),
            .key => |key| switch (key.code) {
                .escape => return false,
                .enter => return fits and trust,
                .up, .down, .tab => trust = fits and !trust,
                .character => {
                    if (key.ctrl and (key.char == 'c' or key.char == 'd')) return false;
                    if (!key.ctrl and !key.alt) switch (key.char) {
                        'y', 'Y' => trust = fits,
                        'n', 'N' => trust = false,
                        else => {},
                    };
                },
                else => {},
            },
            else => {}, // Pasted text is never a trust decision.
        }
    }
}

/// Escaped, so that no folder's name can steer the terminal or pose as another.
/// Windows allows neither control characters nor quotes in names, and its
/// separators are easier to recognise single.
fn shown(gpa: std.mem.Allocator, cwd: []const u8) ![]u8 {
    const path = try std.fmt.allocPrint(gpa, "{f}", .{std.zig.fmtString(cwd)});
    if (!platform.is_windows) return path;
    defer gpa.free(path);
    return std.mem.replaceOwned(u8, gpa, path, "\\\\", "\\");
}

fn draw(view: tui.View, path: []const u8, trust: bool) !bool {
    const width = @min(view.cols -| 1, 68);
    const cols = width -| 6;
    const warning = "cinnamon can read and edit files and run commands without asking for permission.";
    const path_rows = tui.measureSpans(cols, &.{.{ .text = path }}, .{ .wrap = .cells });
    const warning_rows = tui.measureSpans(cols, &.{.{ .text = warning }}, .{});
    const height = 11 + path_rows + warning_rows;
    // Never ask for approval with part of the folder identity hidden.
    if (cols < 26 or view.rows < height) {
        _ = try tui.drawText(view, "Resize to see the full folder path. Esc to exit.", .{});
        return false;
    }
    const screen: tui.Rect = .{ .cols = view.cols, .rows = view.rows };
    const panel: tui.Panel = .{ .title = "cinnamon", .border = .rounded, .style = .{ .fg = tui.colors.accent } };
    const inner = try panel.draw(screen.centered(width, height).view(view));
    const body = inner.sub(2, 1, cols, inner.rows - 2);
    _ = try body.text(0, 0, "Do you trust this folder?", .{ .bold = true });
    _ = try tui.drawText(body.sub(0, 1, cols, path_rows), path, .{ .wrap = .cells, .style = .{ .fg = .cyan } });
    _ = try tui.drawText(body.sub(0, 2 + path_rows, cols, warning_rows), warning, .{});
    const row = 3 + path_rows + warning_rows;
    const selected: tui.Style = .{ .fg = .cyan, .bold = true };
    _ = try body.text(0, row, if (trust) "› Trust and remember" else "  Trust and remember", if (trust) selected else .{});
    _ = try body.text(0, row + 1, if (trust) "  Exit" else "› Exit", if (trust) .{} else selected);
    _ = try body.text(0, row + 3, if (cols >= 38) "↑↓ Select   Enter Confirm   Esc Exit" else "↑↓ Move  Enter OK Esc Quit", .{ .dim = true });
    return true;
}
