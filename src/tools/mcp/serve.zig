//! Stdio MCP server exposing Cinnamon's codemode surface (`execute`, `search`, `todo`, `goal`).
//!
//! Keeps stdout strictly reserved for single-line JSON-RPC 2.0 responses while
//! running Bash scripts and `m.*` helpers through `script.zig` with isolated
//! child pipes. Captures `m.todo` and `m.verify` updates over fd 3 into the
//! session task list and goal/autoresearch state, optionally mirrored to
//! `--todo-file PATH` and `--goal-file PATH`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Value = std.json.Value;
const Str = []const u8;

const goal_mod = @import("../../agent/goal.zig");
const plan_mod = @import("../../agent/plan.zig");
const files = @import("../../config/config.zig");
const Evidence = @import("../../core/evidence.zig");
const json = @import("../../core/json.zig");
const platform = @import("platform");
const Output = @import("../../ui/output.zig").Output;
const secrets = @import("../../ui/secrets.zig");
const script = @import("../script.zig");
const wire = @import("wire.zig");

const max_line_bytes = 16 * 1024 * 1024;
const default_timeout_s: u31 = 120;
const max_timeout_s: u31 = 600;
pub const max_todos = plan_mod.max_steps;
const max_todo_label = 120;
const server_name = "cinnamon-codemode";
const server_version = "1.0.1";
const supported_versions = [_]Str{ "2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05" };

pub const serve_usage =
    \\usage: cin mcp serve [--allow-agent] [--todo-file PATH] [--goal-file PATH]
    \\
    \\Runs a stdio MCP server exposing Cinnamon's codemode tools (execute, search,
    \\todo, and goal/autoresearch) for clients such as Antigravity (agy) and
    \\Mistral Vibe. stdout carries JSON-RPC 2.0 only.
    \\
    \\  --allow-agent     allow m.agent and m.batch inside execute (off by default)
    \\  --todo-file PATH  atomically write session todo snapshots as JSON to PATH
    \\  --goal-file PATH  atomically write session goal/autoresearch state as JSON
    \\  -h, --help        show this help
    \\
;

pub const Options = struct {
    allow_agent: bool = false,
    todo_file: ?Str = null,
    goal_file: ?Str = null,
};

/// Unwraps MCP server prefixes emitted by hosts such as `agy`
/// (`mcp__cinnamon__execute`, `mcp_cinnamon_execute`) and Mistral Vibe
/// (`cinnamon_execute`) back to the canonical tool name so tool classification
/// and row rendering recognize them. The earlier Sairen prefixes still work.
pub fn normalizeToolName(raw: Str) ?Str {
    const prefixes = [_]Str{
        "mcp__cinnamon__",
        "mcp_cinnamon_",
        "cinnamon__",
        "cinnamon:",
        "cinnamon.",
        "cinnamon_",
        "mcp__sairen__",
        "mcp_sairen_",
        "sairen__",
        "sairen:",
        "sairen.",
        "sairen_",
    };
    var tail: Str = "";
    for (prefixes) |prefix| {
        if (std.mem.startsWith(u8, raw, prefix)) {
            tail = raw[prefix.len..];
            break;
        }
    }
    if (tail.len == 0) return null;
    for ([_]Str{ "execute", "search", "todo", "goal" }) |known| {
        if (std.mem.eql(u8, tail, known)) return known;
    }
    return null;
}

/// Live stdio MCP wiring shared by `agy_acp.zig` and `vibe_acp.zig`.
/// Writes an ACP v1 `mcpServers` entry pointing at this binary's
/// `cin mcp serve --todo-file ... --goal-file ...` and mirrors updates from
/// `--todo-file` back into Cinnamon's `Output` todo panel.
pub const Bridge = struct {
    todo_path: []u8,
    goal_path: []u8,
    last_todo: ?[]u8 = null,

    pub fn init(gpa: Allocator, io: Io) error{OutOfMemory}!Bridge {
        var raw: [8]u8 = undefined;
        io.random(&raw);
        const id = std.fmt.bytesToHex(raw, .lower);
        const todo_path = try std.fmt.allocPrint(gpa, "/tmp/sairen-acp-{s}-todo.json", .{id});
        errdefer gpa.free(todo_path);
        const goal_path = try std.fmt.allocPrint(gpa, "/tmp/sairen-acp-{s}-goal.json", .{id});
        return .{ .todo_path = todo_path, .goal_path = goal_path };
    }

    pub fn deinit(b: *Bridge, gpa: Allocator, io: Io) void {
        Io.Dir.cwd().deleteFile(io, b.todo_path) catch {};
        Io.Dir.cwd().deleteFile(io, b.goal_path) catch {};
        gpa.free(b.todo_path);
        gpa.free(b.goal_path);
        if (b.last_todo) |old| gpa.free(old);
        b.last_todo = null;
    }

    /// Writes the `,"mcpServers":[...]` fragment for ACP `session/new` or `session/load`.
    pub fn writeMcpServers(b: *const Bridge, arena: Allocator, w: *Io.Writer) !void {
        const exe = platform.exePath(arena) catch {
            try w.writeAll(",\"mcpServers\":[]");
            return;
        };
        try w.writeAll(",\"mcpServers\":[{\"name\":\"cinnamon\",\"command\":");
        try json.string(w, exe);
        try w.writeAll(",\"args\":[\"mcp\",\"serve\",\"--todo-file\",");
        try json.string(w, b.todo_path);
        try w.writeAll(",\"--goal-file\",");
        try json.string(w, b.goal_path);
        try w.writeAll("],\"env\":[]}]");
    }

    /// Mirrors changes written to `todo_path` by `cin mcp serve` into `out`.
    pub fn syncTodos(b: *Bridge, gpa: Allocator, arena: Allocator, io: Io, out: *Output) void {
        const bytes = Io.Dir.cwd().readFileAlloc(io, b.todo_path, arena, .limited(64 * 1024)) catch return;
        if (b.last_todo) |prev| if (std.mem.eql(u8, prev, bytes)) return;
        const copy = gpa.dupe(u8, bytes) catch return;
        if (b.last_todo) |old| gpa.free(old);
        b.last_todo = copy;
        applyTodoSnapshot(arena, out, bytes) catch {};
    }
};

fn applyTodoSnapshot(arena: Allocator, out: *Output, bytes: Str) !void {
    const parsed = std.json.parseFromSliceLeaky(Value, arena, bytes, .{}) catch return;
    if (parsed != .object) return;
    const entries_val = parsed.object.get("entries") orelse return;
    if (entries_val != .array) return;
    const entries = entries_val.array.items;
    if (entries.len == 0) {
        out.clearTodo();
        return;
    }

    var set_line: std.ArrayList(u8) = .empty;
    try set_line.appendSlice(arena, "todo\t0\tset");
    var completed: std.ArrayList(usize) = .empty;
    var active: std.ArrayList(usize) = .empty;
    for (entries, 0..) |entry, idx| {
        if (entry != .object) continue;
        const content = if (entry.object.get("content")) |v| (if (v == .string) v.string else "") else "";
        if (content.len == 0) continue;
        try set_line.append(arena, '\t');
        for (content) |c| try set_line.append(arena, if (c == '\t' or c == '\r' or c == '\n') ' ' else c);
        if (entry.object.get("after")) |after_val| if (after_val == .array) {
            if (after_val.array.items.len == 0) {
                if (idx > 0) try set_line.appendSlice(arena, " [after none]");
            } else {
                const is_chained = idx > 0 and after_val.array.items.len == 1 and
                    after_val.array.items[0] == .integer and after_val.array.items[0].integer == @as(i64, @intCast(idx));
                if (!is_chained) {
                    try set_line.appendSlice(arena, " [after ");
                    var first = true;
                    for (after_val.array.items) |dep| {
                        if (dep != .integer or dep.integer < 1 or dep.integer > max_todos) continue;
                        if (!first) try set_line.append(arena, ',');
                        first = false;
                        try set_line.print(arena, "{d}", .{dep.integer});
                    }
                    try set_line.append(arena, ']');
                }
            }
        };
        const status = if (entry.object.get("status")) |v| (if (v == .string) v.string else "") else "";
        if (std.mem.eql(u8, status, "completed")) {
            try completed.append(arena, idx + 1);
        } else if (std.mem.eql(u8, status, "in_progress")) {
            try active.append(arena, idx + 1);
        }
    }
    try Output.childProgress(out, set_line.items);
    const done_flag = if (parsed.object.get("done")) |v| (v == .bool and v.bool) else false;
    if (done_flag) {
        try Output.childProgress(out, "todo\t0\tdone");
        return;
    }
    if (completed.items.len > 0) {
        var fin_line: std.ArrayList(u8) = .empty;
        try fin_line.appendSlice(arena, "todo\t0\tfinish");
        for (completed.items) |step| try fin_line.print(arena, "\t{d}", .{step});
        try Output.childProgress(out, fin_line.items);
    }
    if (active.items.len > 0) {
        var at_line: std.ArrayList(u8) = .empty;
        try at_line.appendSlice(arena, "todo\t0\tat");
        for (active.items) |step| try at_line.print(arena, "\t{d}", .{step});
        try Output.childProgress(out, at_line.items);
    }
}

const TodoItem = struct {
    buf: [max_todo_label]u8 = undefined,
    len: usize = 0,
    after: u16 = 0,
};

/// Session task list matching `Output.TodoList` / `m.todo` semantics (up to 12
/// items with optional `[after 1,3]` or `[after none]` dependency edges).
pub const TodoState = struct {
    items: [max_todos]TodoItem = undefined,
    count: usize = 0,
    finished: u16 = 0,
    active: u16 = 0,
    done: bool = false,
    touched: bool = false,

    pub const ItemState = enum { done, active, ready, waiting };

    pub fn load(self: *TodoState, items: [max_todos]TodoItem, count: usize) void {
        self.items = items;
        self.count = count;
        self.finished = 0;
        self.active = if (count > 0) 1 else 0;
        self.done = false;
    }

    pub fn add(self: *TodoState, items: [max_todos]TodoItem, count: usize) bool {
        if (count == 0 or self.count + count > max_todos) return false;
        if (self.count == 0) {
            self.load(items, count);
            return true;
        }
        @memcpy(self.items[self.count .. self.count + count], items[0..count]);
        self.count += count;
        self.done = false;
        return true;
    }

    pub fn remove(self: *TodoState, removed: u16) bool {
        if (removed == 0 or self.count == 0) return false;
        var keep_map: [max_todos]?usize = @splat(null);
        var new_count: usize = 0;
        var new_items: [max_todos]TodoItem = undefined;
        var new_finished: u16 = 0;
        var new_active: u16 = 0;
        var raw_after: [max_todos]u16 = @splat(0);
        for (0..self.count) |i| {
            const mine = plan_mod.bit(i);
            if (removed & mine != 0) continue;
            const ni = new_count;
            keep_map[i] = ni;
            new_items[ni] = self.items[i];
            if (self.finished & mine != 0) new_finished |= plan_mod.bit(ni);
            if (self.active & mine != 0) new_active |= plan_mod.bit(ni);
            const anc = self.before(i);
            for (0..i) |k| {
                if (anc & plan_mod.bit(k) != 0) {
                    if (keep_map[k]) |nk| raw_after[ni] |= plan_mod.bit(nk);
                }
            }
            new_count += 1;
        }
        if (new_count == 0) {
            self.clear();
            return true;
        }
        var new_anc: [max_todos]u16 = @splat(0);
        for (0..new_count) |ni| {
            var a = raw_after[ni];
            var j = ni;
            while (j > 0) {
                j -= 1;
                if (a & plan_mod.bit(j) != 0) a |= new_anc[j];
            }
            new_anc[ni] = a;
            var reduced = raw_after[ni];
            for (0..ni) |k| {
                const kb = plan_mod.bit(k);
                if (raw_after[ni] & kb == 0) continue;
                for (0..ni) |m| {
                    if (m == k) continue;
                    if (raw_after[ni] & plan_mod.bit(m) != 0 and new_anc[m] & kb != 0) {
                        reduced &= ~kb;
                        break;
                    }
                }
            }
            new_items[ni].after = reduced;
        }
        self.items = new_items;
        self.count = new_count;
        self.finished = new_finished;
        self.active = new_active & ~new_finished;
        self.done = self.doneCount() == self.count;
        return true;
    }

    pub fn state(self: *const TodoState, i: usize) ItemState {
        const mine = plan_mod.bit(i);
        if (self.done or self.finished & mine != 0) return .done;
        if (self.active & mine != 0) return .active;
        return if (self.items[i].after & ~self.finished == 0) .ready else .waiting;
    }

    pub fn start(self: *TodoState, i: usize) void {
        const mine = plan_mod.bit(i);
        var later = mine;
        for (i + 1..self.count) |j| {
            if (self.items[j].after & later != 0) later |= plan_mod.bit(j);
        }
        self.finished = (self.finished | self.before(i)) & ~later;
        self.active = (self.active & ~(later | self.finished)) | mine;
        self.done = false;
    }

    pub fn finish(self: *TodoState, i: usize) void {
        self.finished |= self.before(i) | plan_mod.bit(i);
        self.active &= ~self.finished;
        self.done = self.doneCount() == self.count;
    }

    pub fn finishAll(self: *TodoState) void {
        for (0..self.count) |i| self.finish(i);
    }

    fn before(self: *const TodoState, i: usize) u16 {
        var all = self.items[i].after;
        var j = i;
        while (j > 0) {
            j -= 1;
            if (all & plan_mod.bit(j) != 0) all |= self.items[j].after;
        }
        return all;
    }

    pub fn doneCount(self: *const TodoState) usize {
        return @popCount(self.finished);
    }

    pub fn clear(self: *TodoState) void {
        self.count = 0;
        self.finished = 0;
        self.active = 0;
        self.done = false;
    }

    /// Apply one TSV action payload emitted by `m.todo` on fd 3.
    pub fn applyTsv(self: *TodoState, action: Str, rest: Str) bool {
        if (std.mem.eql(u8, "set", action)) {
            var next: [max_todos]TodoItem = undefined;
            var count: usize = 0;
            var items = std.mem.splitScalar(u8, rest, '\t');
            while (items.next()) |raw| {
                if (count >= max_todos) break;
                const step = plan_mod.waits(raw, count);
                const len = sanitizeLabel(&next[count].buf, step.text);
                if (len == 0) continue;
                next[count].len = len;
                next[count].after = if (step.bad) plan_mod.chained(count) else step.after orelse plan_mod.chained(count);
                count += 1;
            }
            if (count == 0) return false;
            self.load(next, count);
            self.touched = true;
            return true;
        }
        if (std.mem.eql(u8, "add", action)) {
            if (rest.len == 0) return false;
            var next: [max_todos]TodoItem = undefined;
            var count: usize = 0;
            var items = std.mem.splitScalar(u8, rest, '\t');
            while (items.next()) |raw| {
                const idx = self.count + count;
                if (idx >= max_todos) return false;
                const step = plan_mod.waits(raw, idx);
                if (step.bad) return false;
                const len = sanitizeLabel(&next[count].buf, step.text);
                if (len == 0) return false;
                next[count].len = len;
                next[count].after = step.after orelse plan_mod.chained(idx);
                count += 1;
            }
            if (!self.add(next, count)) return false;
            self.touched = true;
            return true;
        }
        if (std.mem.eql(u8, "remove", action)) {
            if (self.count == 0 or rest.len == 0) return false;
            var removed: u16 = 0;
            var numbers = std.mem.splitScalar(u8, rest, '\t');
            while (numbers.next()) |number| {
                const n = std.fmt.parseInt(usize, number, 10) catch return false;
                if (n < 1 or n > self.count) return false;
                removed |= plan_mod.bit(n - 1);
            }
            if (!self.remove(removed)) return false;
            self.touched = true;
            return true;
        }
        const finishing = std.mem.eql(u8, "finish", action);
        if (finishing or std.mem.eql(u8, "at", action)) {
            if (rest.len == 0) return false;
            var numbers = std.mem.splitScalar(u8, rest, '\t');
            while (numbers.next()) |number| {
                const n = std.fmt.parseInt(usize, number, 10) catch return false;
                if (n < 1 or n > self.count) return false;
            }
            numbers.reset();
            while (numbers.next()) |number| {
                const i = (std.fmt.parseInt(usize, number, 10) catch unreachable) - 1;
                if (finishing) self.finish(i) else self.start(i);
            }
            self.touched = true;
            return true;
        }
        if (std.mem.eql(u8, "done", action)) {
            if (self.count == 0 or rest.len != 0) return false;
            self.finishAll();
            self.touched = true;
            return true;
        }
        return false;
    }

    pub fn formatText(self: *const TodoState, arena: Allocator) error{OutOfMemory}!Str {
        if (self.count == 0) return "No tasks.";
        var out: std.ArrayList(u8) = .empty;
        try out.print(arena, "Tasks ({d}/{d} done):", .{ self.doneCount(), self.count });
        for (self.items[0..self.count], 0..) |*item, i| {
            const mark = switch (self.state(i)) {
                .done => "[x]",
                .active => "[*]",
                .ready, .waiting => "[ ]",
            };
            var label_buf: [64]u8 = undefined;
            const waits = plan_mod.waitsLabel(&label_buf, item.after, i);
            try out.print(arena, "\n{s} {d}. {s}", .{ mark, i + 1, item.buf[0..item.len] });
            if (waits) |w| try out.print(arena, " [{s}]", .{w});
        }
        return out.items;
    }

    pub fn formatJson(self: *const TodoState, arena: Allocator) error{OutOfMemory}!Str {
        var out: Io.Writer.Allocating = .init(arena);
        const w = &out.writer;
        w.print("{{\"done\":{s},\"doneCount\":{d},\"count\":{d},\"entries\":[", .{
            if (self.done) "true" else "false",
            self.doneCount(),
            self.count,
        }) catch return error.OutOfMemory;
        for (self.items[0..self.count], 0..) |*item, i| {
            if (i > 0) w.writeByte(',') catch return error.OutOfMemory;
            const st = self.state(i);
            const acp_status = switch (st) {
                .done => "completed",
                .active => "in_progress",
                .ready, .waiting => "pending",
            };
            const content_json = try std.json.Stringify.valueAlloc(arena, item.buf[0..item.len], .{});
            w.print("{{\"index\":{d},\"content\":{s},\"status\":\"{s}\",\"state\":\"{s}\",\"after\":[", .{
                i + 1,
                content_json,
                acp_status,
                @tagName(st),
            }) catch return error.OutOfMemory;
            var first_dep = true;
            for (0..i) |k| {
                if (item.after & plan_mod.bit(k) == 0) continue;
                if (!first_dep) w.writeByte(',') catch return error.OutOfMemory;
                first_dep = false;
                w.print("{d}", .{k + 1}) catch return error.OutOfMemory;
            }
            w.writeAll("]}") catch return error.OutOfMemory;
        }
        w.writeAll("]}\n") catch return error.OutOfMemory;
        return out.written();
    }
};

fn sanitizeLabel(buf: *[max_todo_label]u8, raw: Str) usize {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    var len: usize = 0;
    for (trimmed) |b| {
        if (b < 0x20 or b == 0x7f) continue;
        if (len >= buf.len) break;
        buf[len] = b;
        len += 1;
    }
    return len;
}

pub const Session = struct {
    todos: TodoState = .{},
    goal: goal_mod.Goal = .{ .gpa = std.heap.page_allocator },
    io: Io,
    todo_file: ?Str = null,
    goal_file: ?Str = null,

    pub fn init(gpa: Allocator, io: Io, opts: Options) Session {
        return .{
            .goal = .{ .gpa = gpa },
            .io = io,
            .todo_file = opts.todo_file,
            .goal_file = opts.goal_file,
        };
    }

    pub fn deinit(self: *Session) void {
        self.goal.deinit();
    }

    fn onProgress(ctx: *anyopaque, line: Str) Io.Writer.Error!void {
        const self: *Session = @ptrCast(@alignCast(ctx));
        var fields = std.mem.splitScalar(u8, line, '\t');
        const kind = fields.first();
        if (!std.mem.eql(u8, kind, "todo")) return;
        const pid = fields.next() orelse return;
        _ = std.fmt.parseInt(u32, pid, 10) catch return;
        const action = fields.next() orelse return;
        if (self.todos.applyTsv(action, fields.rest())) {
            self.persistTodos();
        }
    }

    fn persistTodos(self: *const Session) void {
        const path = self.todo_file orelse return;
        var tmp_arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer tmp_arena.deinit();
        const bytes = self.todos.formatJson(tmp_arena.allocator()) catch return;
        files.save(self.io, path, bytes) catch {};
    }

    fn persistGoal(self: *const Session) void {
        const path = self.goal_file orelse return;
        var tmp_arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer tmp_arena.deinit();
        const bytes = formatGoalJson(tmp_arena.allocator(), &self.goal) catch return;
        files.save(self.io, path, bytes) catch {};
    }
};

fn formatGoalJson(arena: Allocator, g: *const goal_mod.Goal) error{OutOfMemory}!Str {
    var out: Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    const obj_json = try std.json.Stringify.valueAlloc(arena, g.objective, .{});
    w.print("{{\"kind\":\"{s}\",\"state\":\"{s}\",\"turns\":{d},\"requireVerify\":{s},\"objective\":{s},\"checks\":[", .{
        @tagName(g.kind),
        @tagName(g.state),
        g.turns,
        if (g.evaluation.required) "true" else "false",
        obj_json,
    }) catch return error.OutOfMemory;
    for (g.evaluation.items[0..g.evaluation.count], 0..) |*item, i| {
        if (i > 0) w.writeByte(',') catch return error.OutOfMemory;
        const label_json = try std.json.Stringify.valueAlloc(arena, item.name[0..item.len], .{});
        w.print("{{\"label\":{s},\"status\":\"{s}\",\"exit\":{d}}}", .{
            label_json,
            @tagName(item.status),
            item.exit,
        }) catch return error.OutOfMemory;
    }
    w.writeAll("]}\n") catch return error.OutOfMemory;
    return out.written();
}

const todo_tool_schema =
    \\{"name":"todo","description":"Read or update the session task list (up to 12 items with optional trailing [after 1,3] or [after none] dependencies). Shares the exact same state as m.todo inside execute.","inputSchema":{"type":"object","properties":{"action":{"type":"string","enum":["list","set","add","start","finish","remove","done","clear"],"description":"Operation to perform on the task list."},"items":{"type":"array","items":{"type":"string"},"description":"Task labels for action=set or action=add. Optional trailing [after 1,3] or [after none]."},"steps":{"type":"array","items":{"type":"integer"},"description":"1-based step numbers (1 to 12) for action=start, action=finish, or action=remove."}},"required":["action"]}}
;

const goal_tool_schema =
    \\{"name":"goal","description":"Drive Cinnamon goal mode or autoresearch mode across execute turns. Captures m.verify checks emitted by execute and blocks action=done when verification failed or is missing (with require_verify=true). With kind=autoresearch, returns the experiment loop rules for autoresearch.metrics and m.tradeoff --charts.","inputSchema":{"type":"object","properties":{"action":{"type":"string","enum":["status","set","pause","resume","done","blocked","clear"],"description":"Operation to perform on the session goal or autoresearch run."},"kind":{"type":"string","enum":["goal","autoresearch"],"description":"Mode for action=set (default goal)."},"objective":{"type":"string","description":"Goal or autoresearch objective for action=set."},"require_verify":{"type":"boolean","description":"Require a passing non-trivial m.verify check before action=done succeeds."},"note":{"type":"string","description":"Optional status or blocker note for action=done or action=blocked."}},"required":["action"]}}
;

const tools_list_result_default =
    \\{"tools":[{"name":"execute","description":"Run one Bash script in the working directory with Cinnamon's m.* helpers preloaded (m.parallel, m.verify, m.todo, m.vfs, m.inspect, m.context, m.rename, m.secret, m.3d, m.tradeoff, m.browser, m.term, m.decide, m.inbox, m.web_search, m.guide). Put independent jobs in m.parallel instead of spending a turn on each, and update todos with m.todo inside the same script (or via the todo tool). Run m.verify LABEL COMMAND to record goal evidence, and m.tradeoff --charts autoresearch.metrics during autoresearch. Use search when you need usage or examples for a helper. Returns combined stdout and stderr (last 50KB). m.agent and m.batch are disabled unless srn mcp serve is started with --allow-agent.","inputSchema":{"type":"object","properties":{"script":{"type":"string","description":"Bash script to execute with Cinnamon's m.* helpers available."},"timeout":{"type":"integer","description":"Timeout in seconds (1 to 600, default 120)."}},"required":["script"]}},{"name":"search","description":"Search Cinnamon's script helper catalog by name or task description. Returns usage, examples, and arguments without running anything.","inputSchema":{"type":"object","properties":{"query":{"type":"string","description":"Helper name or task description to search for."}},"required":["query"]},"annotations":{"readOnlyHint":true,"openWorldHint":false}},
++ todo_tool_schema ++ "," ++ goal_tool_schema ++
    \\]}
;

const tools_list_result_allow_agent =
    \\{"tools":[{"name":"execute","description":"Run one Bash script in the working directory with Cinnamon's m.* helpers preloaded (m.parallel, m.verify, m.todo, m.vfs, m.inspect, m.context, m.rename, m.secret, m.3d, m.tradeoff, m.browser, m.term, m.decide, m.inbox, m.web_search, m.guide, m.agent, m.batch). Put independent jobs in m.parallel instead of spending a turn on each, and update todos with m.todo inside the same script (or via the todo tool). Run m.verify LABEL COMMAND to record goal evidence, and m.tradeoff --charts autoresearch.metrics during autoresearch. Use search when you need usage or examples for a helper. Returns combined stdout and stderr (last 50KB).","inputSchema":{"type":"object","properties":{"script":{"type":"string","description":"Bash script to execute with Cinnamon's m.* helpers available."},"timeout":{"type":"integer","description":"Timeout in seconds (1 to 600, default 120)."}},"required":["script"]}},{"name":"search","description":"Search Cinnamon's script helper catalog by name or task description. Returns usage, examples, and arguments without running anything.","inputSchema":{"type":"object","properties":{"query":{"type":"string","description":"Helper name or task description to search for."}},"required":["query"]},"annotations":{"readOnlyHint":true,"openWorldHint":false}},
++ todo_tool_schema ++ "," ++ goal_tool_schema ++
    \\]}
;

const server_instructions = "Use search to discover Cinnamon m.* script helpers, execute to batch Bash commands and m.* calls (including m.todo, m.verify, and m.tradeoff), todo for the session task list, and goal to drive goal mode or autoresearch mode.";

pub fn run(arena: Allocator, io: Io, out: *Io.Writer, err: *Io.Writer, args: []const Str) !u8 {
    var opts: Options = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--allow-agent")) {
            opts.allow_agent = true;
        } else if (std.mem.eql(u8, arg, "--todo-file")) {
            if (i + 1 >= args.len or args[i + 1].len == 0) {
                try err.print("cinnamon: --todo-file requires a path\n{s}", .{serve_usage});
                try err.flush();
                return 2;
            }
            i += 1;
            opts.todo_file = args[i];
        } else if (std.mem.eql(u8, arg, "--goal-file")) {
            if (i + 1 >= args.len or args[i + 1].len == 0) {
                try err.print("cinnamon: --goal-file requires a path\n{s}", .{serve_usage});
                try err.flush();
                return 2;
            }
            i += 1;
            opts.goal_file = args[i];
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "help")) {
            try out.writeAll(serve_usage);
            try out.flush();
            return 0;
        } else {
            try err.print("cinnamon: unknown option for mcp serve: {s}\n{s}", .{ arg, serve_usage });
            try err.flush();
            return 2;
        }
    }

    var session = Session.init(std.heap.page_allocator, io, opts);
    defer session.deinit();

    // Use a dedicated arena per request so a long-lived session stays flat in memory.
    var req_arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer req_arena_state.deinit();

    var in_buf: [16 * 1024]u8 = undefined;
    var stdin_reader = Io.File.stdin().readerStreaming(io, &in_buf);

    while (true) {
        _ = req_arena_state.reset(.retain_capacity);
        const req_arena = req_arena_state.allocator();

        const maybe_line = readLine(&stdin_reader.interface, req_arena, max_line_bytes) catch |e| switch (e) {
            error.LineTooLong => {
                const reply = try errorResponse(req_arena, null, -32600, "request exceeds maximum size");
                writeLine(out, reply) catch return 0;
                continue;
            },
            error.OutOfMemory => {
                const reply = try errorResponse(req_arena, null, -32603, "out of memory reading request");
                writeLine(out, reply) catch return 0;
                continue;
            },
            error.ReadFailed => return 0,
        };
        const raw_line = maybe_line orelse break;
        const line = std.mem.trim(u8, raw_line, " \t\r\n");
        if (line.len == 0) continue;

        const maybe_reply = try handleMessageWithSession(req_arena, io, line, opts, &session);
        if (maybe_reply) |reply| {
            writeLine(out, reply) catch return 0;
        }
    }
    _ = arena;
    return 0;
}

const ReadLineError = error{ LineTooLong, OutOfMemory, ReadFailed };

fn readLine(reader: *Io.Reader, arena: Allocator, limit: usize) ReadLineError!?[]u8 {
    var buf: std.ArrayList(u8) = .empty;
    var too_long = false;
    while (true) {
        const chunk = reader.takeDelimiterInclusive('\n') catch |e| switch (e) {
            error.EndOfStream => {
                if (too_long) return error.LineTooLong;
                const tail = reader.take(reader.bufferedLen()) catch return error.ReadFailed;
                if (buf.items.len == 0 and tail.len == 0) return null;
                if (buf.items.len + tail.len > limit) return error.LineTooLong;
                try buf.appendSlice(arena, tail);
                return buf.items;
            },
            error.StreamTooLong => {
                const full = reader.take(reader.bufferedLen()) catch return error.ReadFailed;
                if (!too_long) {
                    if (buf.items.len + full.len > limit) {
                        too_long = true;
                        buf.clearRetainingCapacity();
                    } else {
                        try buf.appendSlice(arena, full);
                    }
                }
                continue;
            },
            error.ReadFailed => return error.ReadFailed,
        };
        if (too_long) return error.LineTooLong;
        if (buf.items.len + chunk.len > limit) return error.LineTooLong;
        try buf.appendSlice(arena, chunk);
        return buf.items;
    }
}

fn writeLine(out: *Io.Writer, line: Str) !void {
    try out.writeAll(line);
    try out.writeByte('\n');
    try out.flush();
}

/// Handle one JSON-RPC 2.0 line with an ephemeral session (useful for unit tests).
pub fn handleMessage(arena: Allocator, io: Io, text: Str, opts: Options) error{OutOfMemory}!?Str {
    var session = Session.init(std.heap.page_allocator, io, opts);
    defer session.deinit();
    return handleMessageWithSession(arena, io, text, opts, &session);
}

/// Handle one JSON-RPC 2.0 line against a persistent `Session`. Returns null for notifications.
pub fn handleMessageWithSession(arena: Allocator, io: Io, text: Str, opts: Options, session: *Session) error{OutOfMemory}!?Str {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len == 0) return null;
    if (wire.tooDeep(trimmed)) return try errorResponse(arena, null, -32600, "JSON nesting exceeds maximum depth");

    const parsed = std.json.parseFromSliceLeaky(Value, arena, trimmed, .{}) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return try errorResponse(arena, null, -32700, "invalid JSON"),
    };
    if (parsed != .object) return try errorResponse(arena, null, -32600, "expected a JSON-RPC request object");
    const obj = parsed.object;

    // Notifications omit `id`; never answer them.
    const id_val = obj.get("id");
    const method_val = obj.get("method") orelse {
        if (id_val == null) return null;
        return try errorResponse(arena, validId(id_val.?), -32600, "missing method");
    };
    if (method_val != .string) {
        if (id_val == null) return null;
        return try errorResponse(arena, validId(id_val.?), -32600, "method must be a string");
    }
    const method = method_val.string;

    if (id_val == null) return null;
    const id = validId(id_val.?) orelse return try errorResponse(arena, null, -32600, "id must be a string or integer");

    const params = obj.get("params");

    if (std.mem.eql(u8, method, "initialize")) {
        return try handleInitialize(arena, id, params);
    }
    if (std.mem.eql(u8, method, "ping")) {
        return try resultResponse(arena, id, "{}");
    }
    if (std.mem.eql(u8, method, "tools/list")) {
        const body = if (opts.allow_agent) tools_list_result_allow_agent else tools_list_result_default;
        return try resultResponse(arena, id, body);
    }
    if (std.mem.eql(u8, method, "tools/call")) {
        return try handleToolCall(arena, io, id, params, opts, session);
    }

    return try errorResponse(arena, id, -32601, "method not found");
}

fn validId(v: Value) ?Value {
    return switch (v) {
        .integer, .string => v,
        else => null,
    };
}

fn negotiateVersion(params: ?Value) Str {
    const requested = blk: {
        const p = params orelse break :blk "";
        if (p != .object) break :blk "";
        const v = p.object.get("protocolVersion") orelse break :blk "";
        if (v != .string) break :blk "";
        break :blk v.string;
    };
    for (supported_versions) |v| {
        if (std.mem.eql(u8, requested, v)) return v;
    }
    return wire.version;
}

fn handleInitialize(arena: Allocator, id: Value, params: ?Value) error{OutOfMemory}!Str {
    const version = negotiateVersion(params);
    const ver_json = try std.json.Stringify.valueAlloc(arena, version, .{});
    const name_json = try std.json.Stringify.valueAlloc(arena, server_name, .{});
    const sver_json = try std.json.Stringify.valueAlloc(arena, server_version, .{});
    const inst_json = try std.json.Stringify.valueAlloc(arena, server_instructions, .{});
    const body = try std.fmt.allocPrint(
        arena,
        "{{\"protocolVersion\":{s},\"capabilities\":{{\"tools\":{{}}}},\"serverInfo\":{{\"name\":{s},\"version\":{s}}},\"instructions\":{s}}}",
        .{ ver_json, name_json, sver_json, inst_json },
    );
    return resultResponse(arena, id, body);
}

fn handleToolCall(arena: Allocator, io: Io, id: Value, params_opt: ?Value, opts: Options, session: *Session) error{OutOfMemory}!Str {
    const params = params_opt orelse return errorResponse(arena, id, -32602, "missing params");
    if (params != .object) return errorResponse(arena, id, -32602, "params must be an object");

    const name_val = params.object.get("name") orelse return errorResponse(arena, id, -32602, "missing tool name");
    if (name_val != .string) return errorResponse(arena, id, -32602, "tool name must be a string");
    const name = name_val.string;

    const args_val: Value = params.object.get("arguments") orelse .{ .object = .empty };
    const args_obj = switch (args_val) {
        .object => |m| m,
        .null => std.json.ObjectMap.empty,
        else => return toolTextResponse(arena, id, "arguments must be a JSON object", true),
    };

    var ev: Evidence = .{
        .arena = arena,
        .depth = 0,
        .evaluation = &session.goal.evaluation,
    };
    const ctx: script.Context = .{
        .disable_agents = !opts.allow_agent,
        .progress = .{ .ctx = session, .line = Session.onProgress },
        .evidence = &ev,
    };

    if (std.mem.eql(u8, name, "execute")) {
        const script_text = requiredString(args_obj, "script") catch |e| switch (e) {
            error.Missing => return toolTextResponse(arena, id, "missing required string argument: script", true),
            error.WrongType => return toolTextResponse(arena, id, "argument 'script' must be a string", true),
        };
        if (std.mem.trim(u8, script_text, " \t\r\n").len == 0) {
            return toolTextResponse(arena, id, "argument 'script' must not be empty", true);
        }
        const timeout = parseTimeout(args_obj) catch |e| switch (e) {
            error.Invalid => return toolTextResponse(arena, id, "argument 'timeout' must be an integer from 1 to 600", true),
        };
        session.todos.touched = false;
        const call: script.Invocation = .{ .execute = .{ .script = script_text, .timeout = timeout } };
        const res = call.run(ctx, arena, io) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
        };
        if (session.goal.state == .active) {
            session.goal.sent = true;
            session.goal.turns += 1;
            session.goal.leg += 1;
        }
        if (ev.checks.items.len > 0 or ev.edited_files.items.len > 0 or session.goal.state == .active) {
            session.persistGoal();
        }
        const scrubbed = secrets.scrub(arena, res.text) catch res.text;
        var body: Str = if (!res.ok and scrubbed.len == 0) "script failed" else scrubbed;
        if (session.todos.touched) {
            const summary = try session.todos.formatText(arena);
            body = if (body.len == 0) summary else try std.fmt.allocPrint(arena, "{s}\n\n{s}", .{ body, summary });
        }
        if (ev.checks.items.len > 0) {
            const vsummary = std.mem.trim(u8, try evalSummary(arena, &session.goal), "\r\n");
            const block = try std.fmt.allocPrint(arena, "Checks:\n{s}", .{vsummary});
            body = if (body.len == 0) block else try std.fmt.allocPrint(arena, "{s}\n\n{s}", .{ body, block });
        }
        return toolTextResponse(arena, id, body, !res.ok);
    }

    if (std.mem.eql(u8, name, "search")) {
        const query = requiredString(args_obj, "query") catch |e| switch (e) {
            error.Missing => return toolTextResponse(arena, id, "missing required string argument: query", true),
            error.WrongType => return toolTextResponse(arena, id, "argument 'query' must be a string", true),
        };
        const call: script.Invocation = .{ .search = .{ .query = query } };
        const res = call.run(ctx, arena, io) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
        };
        const text = secrets.scrub(arena, res.text) catch res.text;
        return toolTextResponse(arena, id, text, !res.ok);
    }

    if (std.mem.eql(u8, name, "todo")) {
        return handleTodoTool(arena, id, args_obj, session);
    }

    if (std.mem.eql(u8, name, "goal")) {
        return handleGoalTool(arena, id, args_obj, session);
    }

    const msg = try std.fmt.allocPrint(arena, "unknown tool \"{s}\"; available tools are execute, search, todo, and goal", .{name});
    return errorResponse(arena, id, -32602, msg);
}

fn handleGoalTool(arena: Allocator, id: Value, args_obj: std.json.ObjectMap, session: *Session) error{OutOfMemory}!Str {
    const action = requiredString(args_obj, "action") catch |e| switch (e) {
        error.Missing => return toolTextResponse(arena, id, "missing required string argument: action", true),
        error.WrongType => return toolTextResponse(arena, id, "argument 'action' must be a string", true),
    };
    const g = &session.goal;

    if (std.mem.eql(u8, action, "status")) {
        return toolTextResponse(arena, id, try formatGoalStatus(arena, g), false);
    }
    if (std.mem.eql(u8, action, "clear")) {
        g.clear();
        session.persistGoal();
        return toolTextResponse(arena, id, "No active goal.", false);
    }
    if (std.mem.eql(u8, action, "pause")) {
        if (g.state == .none) return toolTextResponse(arena, id, "No active goal.", true);
        g.state = .paused;
        session.persistGoal();
        return toolTextResponse(arena, id, try formatGoalStatus(arena, g), false);
    }
    if (std.mem.eql(u8, action, "resume")) {
        if (g.state == .none) return toolTextResponse(arena, id, "No active goal to resume.", true);
        g.@"resume"();
        session.persistGoal();
        const msg = try goalMessage(arena, g);
        const vs = try evalSummary(arena, g);
        return toolTextResponse(arena, id, try std.fmt.allocPrint(arena, "{s}\n{s}", .{ msg, vs }), false);
    }
    if (std.mem.eql(u8, action, "blocked")) {
        if (g.state == .none) return toolTextResponse(arena, id, "No active goal.", true);
        g.state = .blocked;
        session.persistGoal();
        const note = if (args_obj.get("note")) |v| (if (v == .string) v.string else "") else "";
        const status = try formatGoalStatus(arena, g);
        const text = if (note.len > 0)
            try std.fmt.allocPrint(arena, "{s}\nBlocker: {s}", .{ status, note })
        else
            status;
        return toolTextResponse(arena, id, text, false);
    }
    if (std.mem.eql(u8, action, "set")) {
        const objective = requiredString(args_obj, "objective") catch |e| switch (e) {
            error.Missing => return toolTextResponse(arena, id, "missing required string argument: objective", true),
            error.WrongType => return toolTextResponse(arena, id, "argument 'objective' must be a string", true),
        };
        if (std.mem.trim(u8, objective, " \t\r\n").len == 0) {
            return toolTextResponse(arena, id, "argument 'objective' must not be empty", true);
        }
        const kind: goal_mod.Kind = if (args_obj.get("kind")) |kv| blk: {
            if (kv != .string) return toolTextResponse(arena, id, "argument 'kind' must be 'goal' or 'autoresearch'", true);
            break :blk std.meta.stringToEnum(goal_mod.Kind, kv.string) orelse
                return toolTextResponse(arena, id, "argument 'kind' must be 'goal' or 'autoresearch'", true);
        } else .goal;
        const require_verify = if (args_obj.get("require_verify")) |rv| blk: {
            if (rv != .bool) return toolTextResponse(arena, id, "argument 'require_verify' must be a boolean", true);
            break :blk rv.bool;
        } else false;

        g.set(kind, objective) catch return error.OutOfMemory;
        g.evaluation.required = require_verify;
        session.persistGoal();
        const msg = try goalMessage(arena, g);
        g.sent = true;
        const vs = try evalSummary(arena, g);
        return toolTextResponse(arena, id, try std.fmt.allocPrint(arena, "{s}\n{s}", .{ msg, vs }), false);
    }
    if (std.mem.eql(u8, action, "done")) {
        if (g.state == .none) return toolTextResponse(arena, id, "No active goal.", true);
        if (g.evaluation.gap()) |gap| {
            g.state = .paused;
            session.persistGoal();
            const reason = switch (gap) {
                .failure => |label| try std.fmt.allocPrint(arena, "{s} paused: verification check '{s}' failed. Fix it and rerun m.verify {s} ...", .{ g.kind.title(), label, label }),
                .missing => try std.fmt.allocPrint(arena, "{s} paused: no passing non-trivial m.verify check recorded yet. Run m.verify LABEL COMMAND in execute first.", .{g.kind.title()}),
                .stale => try std.fmt.allocPrint(arena, "{s} paused: recorded m.verify checks are stale. Rerun verification in execute first.", .{g.kind.title()}),
                .overflow => try std.fmt.allocPrint(arena, "{s} paused: too many check labels (max 32). Clear and start a new goal.", .{g.kind.title()}),
            };
            const vs = try evalSummary(arena, g);
            return toolTextResponse(arena, id, try std.fmt.allocPrint(arena, "{s}\n{s}", .{ reason, vs }), true);
        }
        const title = g.kind.title();
        const turns = g.turns;
        const note = if (args_obj.get("note")) |v| (if (v == .string) v.string else "") else "";
        const vs = try evalSummary(arena, g);
        g.evaluation.target = null;
        g.evaluation.initial = null;
        const saved_eval = g.evaluation;
        g.clear();
        g.evaluation = saved_eval;
        session.persistGoal();
        const base = try std.fmt.allocPrint(arena, "{s} done in {d} turn{s}.", .{ title, turns, if (turns == 1) "" else "s" });
        const text = if (note.len > 0)
            try std.fmt.allocPrint(arena, "{s}\n{s}\n{s}", .{ base, note, vs })
        else
            try std.fmt.allocPrint(arena, "{s}\n{s}", .{ base, vs });
        return toolTextResponse(arena, id, text, false);
    }

    return toolTextResponse(arena, id, "invalid action; use status, set, pause, resume, done, blocked, or clear", true);
}

fn evalSummary(arena: Allocator, g: *const goal_mod.Goal) error{OutOfMemory}!Str {
    return g.evaluation.summary(arena) catch return error.OutOfMemory;
}

fn goalMessage(arena: Allocator, g: *const goal_mod.Goal) error{OutOfMemory}!Str {
    return g.message(arena) catch return error.OutOfMemory;
}

fn formatGoalStatus(arena: Allocator, g: *const goal_mod.Goal) error{OutOfMemory}!Str {
    const vs = try evalSummary(arena, g);
    if (g.state == .none) {
        if (g.evaluation.count == 0) return "No active goal.";
        return std.fmt.allocPrint(arena, "No active goal.{s}", .{vs});
    }
    return std.fmt.allocPrint(arena, "{s} [{s}] (turns: {d})\nObjective: {s}{s}", .{
        g.kind.title(),
        @tagName(g.state),
        g.turns,
        g.objective,
        vs,
    });
}

fn handleTodoTool(arena: Allocator, id: Value, args_obj: std.json.ObjectMap, session: *Session) error{OutOfMemory}!Str {
    const action = requiredString(args_obj, "action") catch |e| switch (e) {
        error.Missing => return toolTextResponse(arena, id, "missing required string argument: action", true),
        error.WrongType => return toolTextResponse(arena, id, "argument 'action' must be a string", true),
    };

    if (std.mem.eql(u8, action, "list")) {
        return toolTextResponse(arena, id, try session.todos.formatText(arena), false);
    }
    if (std.mem.eql(u8, action, "clear")) {
        session.todos.clear();
        session.persistTodos();
        return toolTextResponse(arena, id, "No tasks.", false);
    }
    if (std.mem.eql(u8, action, "done")) {
        if (session.todos.count == 0) return toolTextResponse(arena, id, "no tasks to finish", true);
        session.todos.finishAll();
        session.persistTodos();
        return toolTextResponse(arena, id, try session.todos.formatText(arena), false);
    }
    if (std.mem.eql(u8, action, "set") or std.mem.eql(u8, action, "add")) {
        const items_val = args_obj.get("items") orelse return toolTextResponse(arena, id, "missing required array argument: items", true);
        if (items_val != .array or items_val.array.items.len == 0) {
            return toolTextResponse(arena, id, "argument 'items' must be a non-empty array of strings", true);
        }
        var tsv: std.ArrayList(u8) = .empty;
        for (items_val.array.items, 0..) |item_val, idx| {
            if (item_val != .string) return toolTextResponse(arena, id, "every entry in 'items' must be a string", true);
            if (idx > 0) try tsv.append(arena, '\t');
            // Replace tabs/newlines so each item stays a single TSV field.
            for (item_val.string) |c| try tsv.append(arena, if (c == '\t' or c == '\r' or c == '\n') ' ' else c);
        }
        if (!session.todos.applyTsv(action, tsv.items)) {
            return toolTextResponse(arena, id, "could not update tasks (max 12 items; [after ...] must reference earlier steps or none)", true);
        }
        session.persistTodos();
        return toolTextResponse(arena, id, try session.todos.formatText(arena), false);
    }
    if (std.mem.eql(u8, action, "start") or std.mem.eql(u8, action, "finish") or std.mem.eql(u8, action, "remove")) {
        const steps_val = args_obj.get("steps") orelse return toolTextResponse(arena, id, "missing required array argument: steps", true);
        if (steps_val != .array or steps_val.array.items.len == 0) {
            return toolTextResponse(arena, id, "argument 'steps' must be a non-empty array of 1-based integers", true);
        }
        var tsv: std.ArrayList(u8) = .empty;
        for (steps_val.array.items, 0..) |step_val, idx| {
            const n = parseStepInt(step_val) catch return toolTextResponse(arena, id, "every entry in 'steps' must be an integer from 1 to 12", true);
            if (idx > 0) try tsv.append(arena, '\t');
            try tsv.print(arena, "{d}", .{n});
        }
        const tsv_action = if (std.mem.eql(u8, action, "start")) "at" else action;
        if (!session.todos.applyTsv(tsv_action, tsv.items)) {
            return toolTextResponse(arena, id, "step number out of range for the current task list", true);
        }
        session.persistTodos();
        return toolTextResponse(arena, id, try session.todos.formatText(arena), false);
    }

    return toolTextResponse(arena, id, "invalid action; use list, set, add, start, finish, remove, done, or clear", true);
}

fn parseStepInt(val: Value) error{Invalid}!usize {
    const raw: i64 = switch (val) {
        .integer => |n| n,
        .float => |f| blk: {
            if (!std.math.isFinite(f) or @floor(f) != f or f < 1 or f > max_todos) return error.Invalid;
            break :blk @intFromFloat(f);
        },
        else => return error.Invalid,
    };
    if (raw < 1 or raw > max_todos) return error.Invalid;
    return @intCast(raw);
}

fn requiredString(obj: std.json.ObjectMap, key: Str) error{ Missing, WrongType }!Str {
    const val = obj.get(key) orelse return error.Missing;
    return switch (val) {
        .string => |s| s,
        else => error.WrongType,
    };
}

/// Accept integers (and integral floats such as `30.0` from loose serializers).
fn parseTimeout(obj: std.json.ObjectMap) error{Invalid}!u31 {
    const val = obj.get("timeout") orelse return default_timeout_s;
    const raw: i64 = switch (val) {
        .null => return default_timeout_s,
        .integer => |n| n,
        .float => |f| blk: {
            if (!std.math.isFinite(f) or @floor(f) != f) return error.Invalid;
            if (f < 1 or f > max_timeout_s) return error.Invalid;
            break :blk @intFromFloat(f);
        },
        else => return error.Invalid,
    };
    if (raw < 1 or raw > max_timeout_s) return error.Invalid;
    return @intCast(raw);
}

fn toolTextResponse(arena: Allocator, id: Value, text: Str, is_error: bool) error{OutOfMemory}!Str {
    const text_json = try std.json.Stringify.valueAlloc(arena, text, .{});
    const body = try std.fmt.allocPrint(
        arena,
        "{{\"content\":[{{\"type\":\"text\",\"text\":{s}}}],\"isError\":{s}}}",
        .{ text_json, if (is_error) "true" else "false" },
    );
    return resultResponse(arena, id, body);
}

fn resultResponse(arena: Allocator, id: Value, raw_result: Str) error{OutOfMemory}!Str {
    const id_json = try std.json.Stringify.valueAlloc(arena, id, .{});
    return std.fmt.allocPrint(arena, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{s}}}", .{ id_json, raw_result });
}

fn errorResponse(arena: Allocator, id: ?Value, code: i32, message: Str) error{OutOfMemory}!Str {
    const id_json = if (id) |v| try std.json.Stringify.valueAlloc(arena, v, .{}) else "null";
    const msg_json = try std.json.Stringify.valueAlloc(arena, message, .{});
    return std.fmt.allocPrint(arena, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"error\":{{\"code\":{d},\"message\":{s}}}}}", .{ id_json, code, msg_json });
}

// -- tests ----------------------------------------------------------------

const testing = std.testing;

test "initialize negotiates supported version and omits notifications" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();

    const r1 = (try handleMessage(a, testing.io,
        \\{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26"}}
    , .{})).?;
    const p1 = try std.json.parseFromSliceLeaky(Value, a, r1, .{});
    try testing.expectEqual(@as(i64, 1), p1.object.get("id").?.integer);
    try testing.expectEqualStrings("2025-03-26", p1.object.get("result").?.object.get("protocolVersion").?.string);
    try testing.expect(p1.object.get("result").?.object.get("capabilities").?.object.get("tools") != null);

    // Unknown version falls back to wire.version.
    const r2 = (try handleMessage(a, testing.io,
        \\{"jsonrpc":"2.0","id":"init-2","method":"initialize","params":{"protocolVersion":"2099-01-01"}}
    , .{})).?;
    const p2 = try std.json.parseFromSliceLeaky(Value, a, r2, .{});
    try testing.expectEqualStrings("init-2", p2.object.get("id").?.string);
    try testing.expectEqualStrings(wire.version, p2.object.get("result").?.object.get("protocolVersion").?.string);

    // Notification produces no reply.
    try testing.expectEqual(@as(?Str, null), try handleMessage(a, testing.io,
        \\{"jsonrpc":"2.0","method":"notifications/initialized"}
    , .{}));
}

test "tools/list exposes valid codemode schemas including todo and goal" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();

    const raw = (try handleMessage(a, testing.io,
        \\{"jsonrpc":"2.0","id":2,"method":"tools/list"}
    , .{})).?;
    try testing.expect(std.mem.findScalar(u8, raw, '\n') == null);
    const parsed = try std.json.parseFromSliceLeaky(Value, a, raw, .{});
    const list = parsed.object.get("result").?.object.get("tools").?.array;
    try testing.expectEqual(@as(usize, 4), list.items.len);
    try testing.expectEqualStrings("execute", list.items[0].object.get("name").?.string);
    try testing.expectEqualStrings("search", list.items[1].object.get("name").?.string);
    try testing.expectEqualStrings("todo", list.items[2].object.get("name").?.string);
    try testing.expectEqualStrings("goal", list.items[3].object.get("name").?.string);
    for (list.items) |tool| {
        const schema = tool.object.get("inputSchema").?.object;
        try testing.expectEqualStrings("object", schema.get("type").?.string);
        try testing.expect(schema.get("properties").? == .object);
        try testing.expect(schema.get("required").? == .array);
    }
}

test "goal and autoresearch track m.verify evidence and enforce done gates" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    var session = Session.init(testing.allocator, testing.io, .{});
    defer session.deinit();

    // Goal with require_verify blocks done until a non-trivial m.verify passes.
    const set_g = (try handleMessageWithSession(a, testing.io,
        \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"goal","arguments":{"action":"set","kind":"goal","objective":"fix parser","require_verify":true}}}
    , .{}, &session)).?;
    const set_gp = try std.json.parseFromSliceLeaky(Value, a, set_g, .{});
    try testing.expectEqual(false, set_gp.object.get("result").?.object.get("isError").?.bool);

    // Trivial check does not count.
    var ev: Evidence = .{ .arena = a, .depth = 0, .evaluation = &session.goal.evaluation };
    ev.observe("verify\t42\t0\tnoop\t0\ttrivial");
    const early_done = (try handleMessageWithSession(a, testing.io,
        \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"goal","arguments":{"action":"done"}}}
    , .{}, &session)).?;
    const early_p = try std.json.parseFromSliceLeaky(Value, a, early_done, .{});
    try testing.expectEqual(true, early_p.object.get("result").?.object.get("isError").?.bool);
    try testing.expectEqual(.paused, session.goal.state);

    // Resume + failing check still blocks.
    _ = try handleMessageWithSession(a, testing.io,
        \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"goal","arguments":{"action":"resume"}}}
    , .{}, &session);
    ev.observe("verify\t42\t1\tunit\t0\tcheck");
    const fail_done = (try handleMessageWithSession(a, testing.io,
        \\{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"goal","arguments":{"action":"done"}}}
    , .{}, &session)).?;
    const fail_p = try std.json.parseFromSliceLeaky(Value, a, fail_done, .{});
    try testing.expectEqual(true, fail_p.object.get("result").?.object.get("isError").?.bool);

    // Repairing the same label lets done succeed.
    ev.observe("verify\t42\t0\tunit\t0\tcheck");
    const ok_done = (try handleMessageWithSession(a, testing.io,
        \\{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"goal","arguments":{"action":"done","note":"all green"}}}
    , .{}, &session)).?;
    const ok_p = try std.json.parseFromSliceLeaky(Value, a, ok_done, .{});
    try testing.expectEqual(false, ok_p.object.get("result").?.object.get("isError").?.bool);
    try testing.expect(std.mem.find(u8, ok_p.object.get("result").?.object.get("content").?.array.items[0].object.get("text").?.string, "Goal done") != null);

    // Autoresearch returns research_rules including m.tradeoff --charts.
    const set_ar = (try handleMessageWithSession(a, testing.io,
        \\{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"goal","arguments":{"action":"set","kind":"autoresearch","objective":"cut latency below 50ms"}}}
    , .{}, &session)).?;
    const set_arp = try std.json.parseFromSliceLeaky(Value, a, set_ar, .{});
    const ar_text = set_arp.object.get("result").?.object.get("content").?.array.items[0].object.get("text").?.string;
    try testing.expectEqual(false, set_arp.object.get("result").?.object.get("isError").?.bool);
    try testing.expect(std.mem.find(u8, ar_text, "m.tradeoff --charts autoresearch.metrics") != null);
    try testing.expect(std.mem.find(u8, ar_text, "autoresearch/NAME") != null);
}

test "todo tool and TSV progress share DAG state across calls" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    var session = Session.init(testing.allocator, testing.io, .{});
    defer session.deinit();

    const set_r = (try handleMessageWithSession(a, testing.io,
        \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"todo","arguments":{"action":"set","items":["Read","Edit","Test [after 1,2]"]}}}
    , .{}, &session)).?;
    const set_p = try std.json.parseFromSliceLeaky(Value, a, set_r, .{});
    try testing.expectEqual(false, set_p.object.get("result").?.object.get("isError").?.bool);
    try testing.expectEqual(@as(usize, 3), session.todos.count);
    try testing.expectEqual(TodoState.ItemState.active, session.todos.state(0));

    // m.todo fd 3 line mutates the exact same session state.
    try Session.onProgress(&session, "todo\t42\tfinish\t1");
    try testing.expectEqual(@as(usize, 1), session.todos.doneCount());
    try testing.expectEqual(TodoState.ItemState.ready, session.todos.state(1));

    // Add + start + remove keep transitive links coherent.
    const add_r = (try handleMessageWithSession(a, testing.io,
        \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"todo","arguments":{"action":"add","items":["Ship [after 3]"]}}}
    , .{}, &session)).?;
    const add_p = try std.json.parseFromSliceLeaky(Value, a, add_r, .{});
    try testing.expectEqual(false, add_p.object.get("result").?.object.get("isError").?.bool);
    try testing.expectEqual(@as(usize, 4), session.todos.count);

    const rem_r = (try handleMessageWithSession(a, testing.io,
        \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"todo","arguments":{"action":"remove","steps":[2]}}}
    , .{}, &session)).?;
    const rem_p = try std.json.parseFromSliceLeaky(Value, a, rem_r, .{});
    try testing.expectEqual(false, rem_p.object.get("result").?.object.get("isError").?.bool);
    try testing.expectEqual(@as(usize, 3), session.todos.count);

    const snap = try session.todos.formatJson(a);
    const snap_p = try std.json.parseFromSliceLeaky(Value, a, snap, .{});
    try testing.expectEqual(@as(i64, 3), snap_p.object.get("count").?.integer);
    try testing.expectEqual(@as(i64, 1), snap_p.object.get("doneCount").?.integer);

    // Finish all via todo tool.
    const done_r = (try handleMessageWithSession(a, testing.io,
        \\{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"todo","arguments":{"action":"done"}}}
    , .{}, &session)).?;
    const done_p = try std.json.parseFromSliceLeaky(Value, a, done_r, .{});
    try testing.expectEqual(false, done_p.object.get("result").?.object.get("isError").?.bool);
    try testing.expect(session.todos.done);
}

test "tools/call validates arguments, search works, and errors stay structured" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();

    // search finds catalog helpers without spawning a shell.
    const sr = (try handleMessage(a, testing.io,
        \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"search","arguments":{"query":"inspect zig"}}}
    , .{})).?;
    const sp = try std.json.parseFromSliceLeaky(Value, a, sr, .{});
    const sres = sp.object.get("result").?.object;
    try testing.expectEqual(false, sres.get("isError").?.bool);
    try testing.expect(std.mem.find(u8, sres.get("content").?.array.items[0].object.get("text").?.string, "m.inspect") != null);

    // Invalid execute args produce isError: true rather than a crash.
    const bad_exec = (try handleMessage(a, testing.io,
        \\{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"execute","arguments":{"script":"   "}}}
    , .{})).?;
    const bp = try std.json.parseFromSliceLeaky(Value, a, bad_exec, .{});
    try testing.expectEqual(true, bp.object.get("result").?.object.get("isError").?.bool);

    // Out-of-range timeout rejected.
    const bad_to = (try handleMessage(a, testing.io,
        \\{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"execute","arguments":{"script":"echo hi","timeout":9999}}}
    , .{})).?;
    const tp = try std.json.parseFromSliceLeaky(Value, a, bad_to, .{});
    try testing.expectEqual(true, tp.object.get("result").?.object.get("isError").?.bool);

    // Integral float timeout accepted.
    var map: std.json.ObjectMap = .empty;
    try map.put(a, "timeout", .{ .float = 30.0 });
    try testing.expectEqual(@as(u31, 30), try parseTimeout(map));

    // Unknown tool returns -32602.
    const unk = (try handleMessage(a, testing.io,
        \\{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"nope","arguments":{}}}
    , .{})).?;
    const up = try std.json.parseFromSliceLeaky(Value, a, unk, .{});
    try testing.expectEqual(@as(i64, -32602), up.object.get("error").?.object.get("code").?.integer);

    // Invalid JSON returns -32700.
    const bad_json = (try handleMessage(a, testing.io, "{broken", .{})).?;
    const jp = try std.json.parseFromSliceLeaky(Value, a, bad_json, .{});
    try testing.expectEqual(@as(i64, -32700), jp.object.get("error").?.object.get("code").?.integer);
}

test "ping and unknown method responses match JSON-RPC 2.0" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();

    const ping = (try handleMessage(a, testing.io,
        \\{"jsonrpc":"2.0","id":7,"method":"ping"}
    , .{})).?;
    try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{}}", ping);

    const miss = (try handleMessage(a, testing.io,
        \\{"jsonrpc":"2.0","id":8,"method":"resources/list"}
    , .{})).?;
    const mp = try std.json.parseFromSliceLeaky(Value, a, miss, .{});
    try testing.expectEqual(@as(i64, -32601), mp.object.get("error").?.object.get("code").?.integer);
}

test "normalizeToolName unwraps agy and vibe MCP prefixes" {
    try testing.expectEqualStrings("execute", normalizeToolName("mcp__cinnamon__execute").?);
    try testing.expectEqualStrings("execute", normalizeToolName("cinnamon_execute").?);
    try testing.expectEqualStrings("todo", normalizeToolName("cinnamon:todo").?);
    try testing.expectEqualStrings("execute", normalizeToolName("mcp__sairen__execute").?);
    try testing.expectEqualStrings("execute", normalizeToolName("mcp_sairen_execute").?);
    try testing.expectEqualStrings("execute", normalizeToolName("sairen_execute").?);
    try testing.expectEqualStrings("search", normalizeToolName("sairen__search").?);
    try testing.expectEqualStrings("todo", normalizeToolName("sairen:todo").?);
    try testing.expectEqualStrings("goal", normalizeToolName("sairen.goal").?);
    try testing.expectEqual(@as(?Str, null), normalizeToolName("other_execute"));
    try testing.expectEqual(@as(?Str, null), normalizeToolName("sairen_unknown"));
}

test "Bridge writes ACP v1 mcpServers JSON with env array" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    var bridge = try Bridge.init(testing.allocator, testing.io);
    defer bridge.deinit(testing.allocator, testing.io);

    var out: Io.Writer.Allocating = .init(a);
    try out.writer.writeAll("{\"cwd\":\"/tmp\"");
    try bridge.writeMcpServers(a, &out.writer);
    try out.writer.writeByte('}');
    const parsed = try std.json.parseFromSliceLeaky(Value, a, out.written(), .{});
    const servers = parsed.object.get("mcpServers").?.array;
    try testing.expectEqual(@as(usize, 1), servers.items.len);
    const s = servers.items[0].object;
    try testing.expectEqualStrings("cinnamon", s.get("name").?.string);
    try testing.expect(s.get("env").? == .array);
    try testing.expectEqual(@as(usize, 0), s.get("env").?.array.items.len);
    const args = s.get("args").?.array;
    try testing.expectEqualStrings("mcp", args.items[0].string);
    try testing.expectEqualStrings("serve", args.items[1].string);
    try testing.expectEqualStrings("--todo-file", args.items[2].string);
    try testing.expectEqualStrings("--goal-file", args.items[4].string);
}
