//! UTF-8 alone says nothing about sorting. Skip empty locale settings.
const std = @import("std");
const mem = std.mem;
const Env = std.process.Environ.Map;

pub fn bytewise(env: *const Env) bool {
    if (env.get("LOCPATH") != null) return false;
    for ([_][]const u8{ "LC_ALL", "LC_COLLATE", "LANG" }) |key| {
        const locale = env.get(key) orelse continue;
        if (locale.len == 0) continue;
        return mem.eql(u8, locale, "C") or mem.eql(u8, locale, "POSIX") or
            mem.eql(u8, locale, "C.UTF-8") or mem.eql(u8, locale, "C.utf8");
    }
    return true;
}
