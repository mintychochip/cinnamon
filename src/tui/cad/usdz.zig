//! Read stored ZIP members directly from the package. Never extract files or
//! consult a filesystem resolver. Byte reads don't require 64-byte alignment.
const std = @import("std");
const Error = @import("mesh.zig").Error;
const Text = []const u8;
const eq = std.mem.eql;

fn get(comptime T: type, bytes: Text, at: usize) T {
    return std.mem.readInt(T, bytes[at..][0..@sizeOf(T)], .little);
}

pub fn layer(name: Text) bool {
    return std.ascii.endsWithIgnoreCase(name, ".usd") or std.ascii.endsWithIgnoreCase(name, ".usda") or std.ascii.endsWithIgnoreCase(name, ".usdc");
}

pub fn sniff(bytes: Text) bool {
    if (bytes.len < 30 or !std.mem.startsWith(u8, bytes, "PK\x03\x04")) return false;
    const end = 30 + @as(usize, get(u16, bytes, 26));
    return end <= bytes.len and layer(bytes[30..end]);
}

fn safe(name: Text) bool {
    if (name.len == 0 or name.len > 4096 or !std.unicode.utf8ValidateSlice(name)) return false;
    for (name) |c| if (c < 32 or c == 127 or c == ':' or c == '\\') return false;
    var parts = std.mem.splitScalar(u8, name, '/');
    while (parts.next()) |part| if (part.len == 0 or eq(u8, part, ".") or eq(u8, part, "..")) return false;
    return true;
}

const Entry = struct {
    offset: usize,
    header: Text,
    name: Text,

    fn less(_: void, a: Entry, b: Entry) bool {
        return a.offset < b.offset;
    }
};

pub const Package = struct {
    root: Text,
    files: std.StringHashMapUnmanaged(Text) = .empty,

    pub fn resolve(p: Package, from: Text, asset: Text) Error!Text {
        var ref = asset;
        while (std.mem.cutPrefix(u8, ref, "./")) |rest| ref = rest;
        if (!safe(ref)) return error.InvalidCad;
        if (!layer(ref)) return error.UnsupportedCad;
        const dir = if (std.mem.findLast(u8, from, "/")) |i| from[0 .. i + 1] else "";
        var buf: [4096]u8 = undefined;
        const path = std.fmt.bufPrint(&buf, "{s}{s}", .{ dir, ref }) catch return error.CadTooLarge;
        return p.files.getKey(path) orelse error.InvalidCad;
    }

    pub fn open(arena: std.mem.Allocator, bytes: Text) Error!Package {
        if (!sniff(bytes)) return error.InvalidCad;
        const start = bytes.len -| (22 + 65535);
        const end = start + (std.mem.findLast(u8, bytes[start..], "PK\x05\x06") orelse return error.InvalidCad);
        const tail = bytes[end..];
        if (tail.len < 22 or get(u16, tail, 20) != tail.len - 22 or get(u32, tail, 4) != 0) return error.InvalidCad;
        const count = get(u16, tail, 10);
        if (count == 0 or count != get(u16, tail, 8)) return error.InvalidCad;
        const first = get(u32, tail, 16);
        if (first > end or get(u32, tail, 12) != end - first) return error.InvalidCad;
        if (count > 8192 or end - first > 8 << 20) return error.CadTooLarge;
        var dir = bytes[first..end];
        const entries = try arena.alloc(Entry, count);
        for (entries) |*entry| {
            if (dir.len < 46 or !eq(u8, dir[0..4], "PK\x01\x02") or get(u16, dir, 34) != 0) return error.InvalidCad;
            const n: usize = get(u16, dir, 28);
            const size = 46 + n + get(u16, dir, 30) + get(u16, dir, 32);
            if (size > dir.len) return error.InvalidCad;
            entry.* = .{ .offset = get(u32, dir, 42), .header = dir[0..46], .name = dir[46..][0..n] };
            dir = dir[size..];
        }
        if (dir.len != 0) return error.InvalidCad;
        // The first *physical* member is the stage. Require contiguous,
        // non-overlapping records before hashing any member's contents.
        std.mem.sort(Entry, entries, {}, Entry.less);
        var package: Package = .{ .root = entries[0].name };
        var pos: usize = 0;
        for (entries) |entry| {
            const h = entry.header;
            const name = entry.name;
            if (pos != entry.offset or !safe(name) or package.files.contains(name)) return error.InvalidCad;
            const local = bytes[pos..first];
            if (local.len < 30 or !eq(u8, local[0..4], "PK\x03\x04")) return error.InvalidCad;
            if (get(u16, h, 8) & ~@as(u16, 0x800) != 0 or get(u16, h, 10) != 0) return error.UnsupportedCad;
            if (!eq(u8, local[6..10], h[8..12]) or !eq(u8, local[14..28], h[16..30])) return error.InvalidCad;
            const offset = 30 + name.len + get(u16, local, 28);
            const size = get(u32, h, 24);
            if (offset > local.len or size > local.len - offset or size != get(u32, h, 20)) return error.InvalidCad;
            if (!eq(u8, name, local[30..][0..name.len])) return error.InvalidCad;
            const data = local[offset..][0..size];
            if (std.hash.Crc32.hash(data) != get(u32, h, 16)) return error.InvalidCad;
            try package.files.put(arena, name, data);
            pos += offset + size;
        }
        if (pos != first) return error.InvalidCad;
        return package;
    }
};
