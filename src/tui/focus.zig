//! Focus reports in input that hasn't been decoded yet.
const std = @import("std");

/// Take the focus reports out of `bytes` from `from` on, and return what
/// the last one said. Typeahead set aside for later would otherwise replay
/// an old report over a newer one. Pasted text is left as it is.
pub fn take(bytes: *std.ArrayList(u8), from: usize) ?bool {
    var last: ?bool = null;
    var pasting = false;
    var kept = from;
    var i = from;
    while (i < bytes.items.len) {
        const rest = bytes.items[i..];
        if (std.mem.startsWith(u8, rest, if (pasting) "\x1b[201~" else "\x1b[200~")) {
            pasting = !pasting;
        } else if (!pasting and (std.mem.startsWith(u8, rest, "\x1b[I") or std.mem.startsWith(u8, rest, "\x1b[O"))) {
            last = rest[2] == 'I';
            i += 3;
            continue;
        }
        bytes.items[kept] = bytes.items[i];
        kept += 1;
        i += 1;
    }
    bytes.shrinkRetainingCapacity(kept);
    return last;
}

test "reports leave the bytes around them alone" {
    const t = std.testing;
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(t.allocator);
    try bytes.appendSlice(t.allocator, "\x1b[Oab\x1b[O\x1b[A\x1b\x1b[Ic\x1b[200~\x1b[O\x1b[201~\x1b[");
    try t.expectEqual(true, take(&bytes, 3).?);
    try t.expectEqualStrings("\x1b[Oab\x1b[A\x1bc\x1b[200~\x1b[O\x1b[201~\x1b[", bytes.items);
    try t.expectEqual(null, take(&bytes, 3));
    try t.expectEqual(false, take(&bytes, 0).?);
}
