//! Colour icons for code fence labels, embedded so drawing one never
//! fetches anything. The source and license are in `icons/README.md`.
const std = @import("std");
const highlight = @import("highlight.zig");
const languages = @import("languages.zig");

/// Keyed by a language's first name in `languages.zig`, plus the aliases
/// and markup kinds that have an icon of their own.
const sources = std.StaticStringMapWithEql([]const u8, std.static_string_map.eqlAsciiIgnoreCase).initComptime(.{
    .{ "ada", @embedFile("icons/ada.svg") },
    .{ "asm", @embedFile("icons/assembly.svg") },
    .{ "astro", @embedFile("icons/astro.svg") },
    .{ "awk", @embedFile("icons/console.svg") },
    .{ "bash", @embedFile("icons/console.svg") },
    .{ "batch", @embedFile("icons/console.svg") },
    .{ "bicep", @embedFile("icons/bicep.svg") },
    .{ "c", @embedFile("icons/c.svg") },
    .{ "cairo", @embedFile("icons/cairo.svg") },
    .{ "clojure", @embedFile("icons/clojure.svg") },
    .{ "cmake", @embedFile("icons/cmake.svg") },
    .{ "cobol", @embedFile("icons/cobol.svg") },
    .{ "console", @embedFile("icons/console.svg") },
    .{ "cpp", @embedFile("icons/cpp.svg") },
    .{ "crystal", @embedFile("icons/crystal.svg") },
    .{ "csharp", @embedFile("icons/csharp.svg") },
    .{ "css", @embedFile("icons/css.svg") },
    .{ "d", @embedFile("icons/d.svg") },
    .{ "dart", @embedFile("icons/dart.svg") },
    .{ "diff", @embedFile("icons/diff.svg") },
    .{ "dockerfile", @embedFile("icons/docker.svg") },
    .{ "elixir", @embedFile("icons/elixir.svg") },
    .{ "elm", @embedFile("icons/elm.svg") },
    .{ "erlang", @embedFile("icons/erlang.svg") },
    .{ "fish", @embedFile("icons/console.svg") },
    .{ "fortran", @embedFile("icons/fortran.svg") },
    .{ "fsharp", @embedFile("icons/fsharp.svg") },
    .{ "gdscript", @embedFile("icons/godot.svg") },
    .{ "gleam", @embedFile("icons/gleam.svg") },
    .{ "glsl", @embedFile("icons/shader.svg") },
    .{ "go", @embedFile("icons/go.svg") },
    .{ "graphql", @embedFile("icons/graphql.svg") },
    .{ "groovy", @embedFile("icons/groovy.svg") },
    .{ "haskell", @embedFile("icons/haskell.svg") },
    .{ "haxe", @embedFile("icons/haxe.svg") },
    .{ "hcl", @embedFile("icons/terraform.svg") },
    .{ "htm", @embedFile("icons/html.svg") },
    .{ "html", @embedFile("icons/html.svg") },
    .{ "idris", @embedFile("icons/idris.svg") },
    .{ "ini", @embedFile("icons/settings.svg") },
    .{ "java", @embedFile("icons/java.svg") },
    .{ "javascript", @embedFile("icons/javascript.svg") },
    .{ "json", @embedFile("icons/json.svg") },
    .{ "jsx", @embedFile("icons/react.svg") },
    .{ "julia", @embedFile("icons/julia.svg") },
    .{ "just", @embedFile("icons/just.svg") },
    .{ "kotlin", @embedFile("icons/kotlin.svg") },
    .{ "ksh", @embedFile("icons/console.svg") },
    .{ "latex", @embedFile("icons/tex.svg") },
    .{ "lean", @embedFile("icons/lean.svg") },
    .{ "less", @embedFile("icons/less.svg") },
    .{ "lisp", @embedFile("icons/lisp.svg") },
    .{ "log", @embedFile("icons/log.svg") },
    .{ "lua", @embedFile("icons/lua.svg") },
    .{ "luau", @embedFile("icons/luau.svg") },
    .{ "make", @embedFile("icons/makefile.svg") },
    .{ "markdown", @embedFile("icons/markdown.svg") },
    .{ "matlab", @embedFile("icons/matlab.svg") },
    .{ "md", @embedFile("icons/markdown.svg") },
    .{ "mojo", @embedFile("icons/mojo.svg") },
    .{ "nginx", @embedFile("icons/nginx.svg") },
    .{ "nim", @embedFile("icons/nim.svg") },
    .{ "nix", @embedFile("icons/nix.svg") },
    .{ "nu", @embedFile("icons/console.svg") },
    .{ "nushell", @embedFile("icons/console.svg") },
    .{ "objc", @embedFile("icons/objective-c.svg") },
    .{ "ocaml", @embedFile("icons/ocaml.svg") },
    .{ "odin", @embedFile("icons/odin.svg") },
    .{ "pascal", @embedFile("icons/pascal.svg") },
    .{ "patch", @embedFile("icons/diff.svg") },
    .{ "perl", @embedFile("icons/perl.svg") },
    .{ "php", @embedFile("icons/php.svg") },
    .{ "plist", @embedFile("icons/xml.svg") },
    .{ "powershell", @embedFile("icons/powershell.svg") },
    .{ "prisma", @embedFile("icons/prisma.svg") },
    .{ "prolog", @embedFile("icons/prolog.svg") },
    .{ "protobuf", @embedFile("icons/proto.svg") },
    .{ "purescript", @embedFile("icons/purescript.svg") },
    .{ "purs", @embedFile("icons/purescript.svg") },
    .{ "pytb", @embedFile("icons/log.svg") },
    .{ "python", @embedFile("icons/python.svg") },
    .{ "r", @embedFile("icons/r.svg") },
    .{ "racket", @embedFile("icons/racket.svg") },
    .{ "rkt", @embedFile("icons/racket.svg") },
    .{ "rss", @embedFile("icons/xml.svg") },
    .{ "ruby", @embedFile("icons/ruby.svg") },
    .{ "rust", @embedFile("icons/rust.svg") },
    .{ "scala", @embedFile("icons/scala.svg") },
    .{ "scheme", @embedFile("icons/scheme.svg") },
    .{ "scm", @embedFile("icons/scheme.svg") },
    .{ "scss", @embedFile("icons/sass.svg") },
    .{ "sh", @embedFile("icons/console.svg") },
    .{ "sh-session", @embedFile("icons/console.svg") },
    .{ "shell", @embedFile("icons/console.svg") },
    .{ "shell-session", @embedFile("icons/console.svg") },
    .{ "shellsession", @embedFile("icons/console.svg") },
    .{ "solidity", @embedFile("icons/solidity.svg") },
    .{ "sql", @embedFile("icons/database.svg") },
    .{ "stacktrace", @embedFile("icons/log.svg") },
    .{ "styl", @embedFile("icons/stylus.svg") },
    .{ "stylus", @embedFile("icons/stylus.svg") },
    .{ "svelte", @embedFile("icons/svelte.svg") },
    .{ "svg", @embedFile("icons/svg.svg") },
    .{ "swift", @embedFile("icons/swift.svg") },
    .{ "tcl", @embedFile("icons/tcl.svg") },
    .{ "terminal", @embedFile("icons/console.svg") },
    .{ "toml", @embedFile("icons/toml.svg") },
    .{ "trace", @embedFile("icons/log.svg") },
    .{ "traceback", @embedFile("icons/log.svg") },
    .{ "tsx", @embedFile("icons/react_ts.svg") },
    .{ "typescript", @embedFile("icons/typescript.svg") },
    .{ "typst", @embedFile("icons/typst.svg") },
    .{ "v", @embedFile("icons/vlang.svg") },
    .{ "vala", @embedFile("icons/vala.svg") },
    .{ "vb", @embedFile("icons/visualstudio.svg") },
    .{ "verilog", @embedFile("icons/verilog.svg") },
    .{ "vim", @embedFile("icons/vim.svg") },
    .{ "vue", @embedFile("icons/vue.svg") },
    .{ "wasm", @embedFile("icons/webassembly.svg") },
    .{ "wat", @embedFile("icons/webassembly.svg") },
    .{ "wgsl", @embedFile("icons/shader.svg") },
    .{ "wolfram", @embedFile("icons/wolframlanguage.svg") },
    .{ "xaml", @embedFile("icons/xml.svg") },
    .{ "xhtml", @embedFile("icons/html.svg") },
    .{ "xml", @embedFile("icons/xml.svg") },
    .{ "xsl", @embedFile("icons/xml.svg") },
    .{ "yaml", @embedFile("icons/yaml.svg") },
    .{ "zig", @embedFile("icons/zig.svg") },
    .{ "zsh", @embedFile("icons/console.svg") },
});

pub const Found = struct {
    source: []const u8,
    /// The label says more than the language, such as `go:main.go`, so
    /// the icon goes beside it rather than in its place.
    detailed: bool,
};

/// The icon for a fence's info string, or null to leave it as text.
pub fn find(info: []const u8) ?Found {
    const name = highlight.fenceName(info);
    if (named(name)) |source| return .{ .source = source, .detailed = name.len != info.len };
    const dot = std.mem.findScalarLast(u8, name, '.') orelse return null;
    return .{ .source = named(name[dot + 1 ..]) orelse return null, .detailed = true };
}

fn named(name: []const u8) ?[]const u8 {
    if (sources.get(name)) |source| return source;
    const language = languages.find(name) orelse return null;
    return sources.get(language.names[0]);
}

test "fence names find their icons" {
    const t = std.testing;
    for ([_][2][]const u8{ .{ "py", "python" }, .{ "JS", "javascript" }, .{ "rs", "rust" }, .{ "c++", "cpp" }, .{ "yml", "yaml" }, .{ "zsh", "bash" } }) |case| {
        const found = find(case[0]).?;
        try t.expect(!found.detailed);
        try t.expectEqualStrings(sources.get(case[1]).?, found.source);
    }
    // An alias with its own icon beats the language it highlights as.
    try t.expect(find("tsx").?.source.ptr != find("ts").?.source.ptr);
    for ([_][]const u8{ "rust,ignore", "go:main.go", "main.odin", "{.python}" }) |info| try t.expect(find(info).?.detailed);
    for ([_][]const u8{ "", "text", "output", ".", "what.ever" }) |info| try t.expect(find(info) == null);
}

test "every language icon renders in colour" {
    const t = std.testing;
    var pictures = @import("picture.zig").Pictures.init(t.allocator, true);
    defer pictures.deinit();
    for (sources.keys(), sources.values()) |name, source| {
        errdefer std.debug.print("icon: {s}\n", .{name});
        const shown = (try pictures.icon(source)) orelse return error.MissingIcon;
        const size = shown.fit(2, 1);
        try t.expectEqual(@as(usize, 2), size.cols);
        try t.expectEqual(@as(usize, 1), size.rows);
        // Enough pixels to see, and not black, which dark themes swallow.
        var visible: usize = 0;
        var bright: usize = 0;
        var at: usize = 0;
        while (at < shown.raster.rgba.len) : (at += 4) {
            const p = shown.raster.rgba[at..][0..4];
            if (p[3] < 128) continue;
            visible += 1;
            if (@max(p[0], p[1], p[2]) >= 96) bright += 1;
        }
        try t.expect(visible > 200);
        try t.expect(bright * 4 > visible);
    }
}
