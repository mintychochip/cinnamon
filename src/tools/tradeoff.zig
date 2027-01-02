//! Noise-aware multi-metric Pareto frontier and tradeoff recommender for `/autoresearch`.
//!
//! Reads metric definitions and candidate runs from a file or stdin:
//!   metric latency lower ms max=120 weight=2
//!   metric memory lower MB
//!   baseline 142.0±3.1 28.0±0.5
//!   exp1 98.2±1.5 34.0±0.6 ref=autoresearch/p-exp1 note=simd scan
//!
//! Classifies the candidate under check as `keep`, `frontier`, or `drop`
//! against the current best and existing eligible candidates, picks a
//! recommended default (weighted if weights are given, balanced knee
//! otherwise), and prints plain-language parameter-to-outcome choices.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const History = @import("research_history.zig").History;
const Result = @import("tools.zig").Result;

pub const usage = "m.tradeoff [--history | --search | [--charts] [--svg] [--obj PATH] [--x NAME] [--y NAME] [--z NAME] [--current NAME] [--check NAME]] [FILE]";
const max_bytes = 64 * 1024;
const max_metrics = 16;
const max_candidates = 128;
const max_chart_rows = 40;

pub const Direction = enum { lower, higher };

pub const Metric = struct {
    name: []const u8,
    dir: Direction,
    unit: []const u8 = "",
    min: ?f64 = null,
    max: ?f64 = null,
    weight: f64 = 1.0,
    explicit_weight: bool = false,
};

pub const Measurement = struct {
    value: f64,
    noise: f64 = 0,
    value_text: []const u8 = "",
    noise_text: []const u8 = "",
};

pub const Candidate = struct {
    name: []const u8,
    values: []const Measurement,
    ref: []const u8 = "",
    note: []const u8 = "",
    eligible: bool = true,
    exclusion: ?[]const u8 = null,
    violation_metric: usize = 0,
    violation_is_min: bool = false,
    violation_limit: f64 = 0,
};

pub const Relation = enum { better, worse, tie };

pub const Verdict = enum { keep, frontier, drop };

pub const Dataset = struct {
    metrics: []Metric,
    candidates: []Candidate,
    baseline_idx: usize,
    has_weights: bool,
    history: History,
};

pub const Options = struct {
    history: bool = false,
    search: bool = false,
    charts: bool = false,
    svg: bool = false,
    obj: ?[]const u8 = null,
    svg_x: ?[]const u8 = null,
    svg_y: ?[]const u8 = null,
    svg_z: ?[]const u8 = null,
    current: ?[]const u8 = null,
    check: ?[]const u8 = null,
    path: ?[]const u8 = null,
};

pub fn run(arena: Allocator, io: Io, args: []const []const u8) !Result {
    const opts = parseArgs(args) orelse return .{ .ok = false, .text = "usage: " ++ usage };
    const input = if (opts.path) |p| blk: {
        if (std.mem.eql(u8, p, "-")) break :blk try readStdin(arena, io);
        break :blk Io.Dir.cwd().readFileAlloc(io, p, arena, .limited(max_bytes)) catch |err| {
            return .{ .ok = false, .text = try std.fmt.allocPrint(arena, "error: cannot read {s}: {t}", .{ p, err }) };
        };
    } else try readStdin(arena, io);

    const res = analyzeCore(arena, input, opts, opts.obj != null) catch |err| {
        return .{ .ok = false, .text = try std.fmt.allocPrint(arena, "error: {s}", .{errorMessage(err)}) };
    };
    if (res.obj_data) |data| {
        const out_path = opts.obj.?;
        Io.Dir.cwd().writeFile(io, .{ .sub_path = out_path, .data = data }) catch |err| {
            return .{ .ok = false, .text = try std.fmt.allocPrint(arena, "error: cannot write {s}: {t}", .{ out_path, err }) };
        };
    }
    return .{ .ok = true, .text = res.text };
}

fn readStdin(arena: Allocator, io: Io) ![]const u8 {
    var buf: [4096]u8 = undefined;
    var stdin = Io.File.stdin().readerStreaming(io, &buf);
    return stdin.interface.allocRemaining(arena, .limited(max_bytes));
}

fn parseArgs(args: []const []const u8) ?Options {
    var opts: Options = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--history")) {
            opts.history = true;
        } else if (std.mem.eql(u8, arg, "--search")) {
            opts.search = true;
        } else if (std.mem.eql(u8, arg, "--charts")) {
            opts.charts = true;
        } else if (std.mem.eql(u8, arg, "--svg")) {
            opts.svg = true;
        } else if (std.mem.eql(u8, arg, "--obj")) {
            i += 1;
            if (i >= args.len or args[i].len == 0) return null;
            opts.obj = args[i];
        } else if (std.mem.eql(u8, arg, "--x")) {
            i += 1;
            if (i >= args.len or args[i].len == 0) return null;
            opts.svg_x = args[i];
        } else if (std.mem.eql(u8, arg, "--y")) {
            i += 1;
            if (i >= args.len or args[i].len == 0) return null;
            opts.svg_y = args[i];
        } else if (std.mem.eql(u8, arg, "--z")) {
            i += 1;
            if (i >= args.len or args[i].len == 0) return null;
            opts.svg_z = args[i];
        } else if (std.mem.eql(u8, arg, "--current")) {
            i += 1;
            if (i >= args.len or args[i].len == 0) return null;
            opts.current = args[i];
        } else if (std.mem.eql(u8, arg, "--check")) {
            i += 1;
            if (i >= args.len or args[i].len == 0) return null;
            opts.check = args[i];
        } else if (std.mem.startsWith(u8, arg, "--")) {
            return null;
        } else {
            if (opts.path != null) return null;
            opts.path = arg;
        }
    }
    if ((opts.history or opts.search) and args.len != 1 + @as(usize, @intFromBool(opts.path != null))) return null;
    return opts;
}

fn errorMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.NoMetrics => "no metric definitions found (expected: metric NAME lower|higher [UNIT] [min=X] [max=X] [weight=W])",
        error.NoCandidates => "no candidate rows found",
        error.TooManyMetrics => "too many metrics (max 16)",
        error.TooManyCandidates => "too many candidates (max 128)",
        error.DuplicateMetric => "duplicate metric name",
        error.DuplicateCandidate => "duplicate candidate name",
        error.InvalidAxis => "expected #axis NAME VALUE VALUE ... with distinct names and distinct values",
        error.MeshTooLarge => "search supports at most 12 axes and 4096 combinations",
        error.InvalidPoint => "each trial and proxy needs one unique in-range #point NAME ID (zero-based)",
        error.MissingAxes => "declare #axis before using points or a search policy",
        error.InvalidPolicy => "expected one #policy grid|population|surrogate",
        error.InvalidBudget => "#budget and #patience each take one count from 1 to 128, once",
        error.InvalidSample => "expected #sample MEASURED_NAME VAL... (one finite number per metric)",
        error.UnalignedSamples => "all eligible candidates need equal counts of at least three paired samples",
        error.InvalidChallenge => "declare independent #require CHECK before one #challenge NAME CHECK pass|fail per measured row and check",
        error.InvalidFidelity => "declare #fidelity lower|higher FRACTION (0 < fraction <= 1) before unique #proxy NAME SCORE rows",
        error.InvalidTrial => "expected #trial NAME PARENT[,PARENT...] IDEA",
        error.DuplicateTrial => "trial name already used",
        error.InvalidParent => "trial parents must be distinct earlier measured rows",
        error.InvalidResult => "expected one #result NAME kept|frontier|dropped after measurement or #result NAME failed REASON before it",
        error.InvalidMetric => "invalid metric line (expected: metric NAME lower|higher [UNIT] [min=X] [max=X] [weight=W])",
        error.InvalidCandidate => "invalid candidate line (expected: NAME VALUE[±NOISE]... [ref=REF] [note=TEXT])",
        error.InvalidNumber => "invalid number (must be finite; noise must be >= 0; weight must be > 0)",
        error.InvalidBounds => "metric min cannot be greater than max",
        error.UnknownOption => "unknown metric or candidate option",
        error.UnknownCurrent => "--current candidate not found",
        error.UnknownCheck => "--check candidate not found",
        error.WrongMetricCount => "candidate has wrong number of metric values",
        error.SvgNeedsTwoMetrics => "--svg requires at least 2 metrics",
        error.ObjNeedsThreeMetrics => "--obj requires at least 3 metrics",
        error.UnknownAxisMetric => "--x/--y/--z metric not found",
        error.DuplicateAxisMetric => "--x/--y/--z must be different metrics",
        else => @errorName(err),
    };
}

pub fn parse(arena: Allocator, input: []const u8) !Dataset {
    var metrics: std.ArrayList(Metric) = .empty;
    var candidates: std.ArrayList(Candidate) = .empty;
    var has_weights = false;
    var baseline_idx: ?usize = null;
    var history = History{};

    var lines = std.mem.splitScalar(u8, input, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (startsWithWord(line, "#trial")) try history.start(arena, line[6..]);
        if (startsWithWord(line, "#result")) try history.finish(line[7..]);
        if (line.len == 0 or line[0] == '#') continue;

        if (startsWithWord(line, "metric")) {
            if (candidates.items.len != 0) return error.InvalidMetric;
            if (metrics.items.len >= max_metrics) return error.TooManyMetrics;
            const metric = try parseMetricLine(line);
            for (metrics.items) |existing| {
                if (std.mem.eql(u8, existing.name, metric.name)) return error.DuplicateMetric;
            }
            if (metric.explicit_weight) has_weights = true;
            try metrics.append(arena, metric);
        } else {
            if (metrics.items.len == 0) return error.NoMetrics;
            if (candidates.items.len >= max_candidates) return error.TooManyCandidates;
            const cand = try parseCandidateLine(arena, line, metrics.items);
            for (candidates.items) |existing| {
                if (std.mem.eql(u8, existing.name, cand.name)) return error.DuplicateCandidate;
            }
            if (std.mem.eql(u8, cand.name, "baseline")) baseline_idx = candidates.items.len;
            try candidates.append(arena, cand);
            try history.measure(arena, cand.name, line);
        }
    }

    if (metrics.items.len == 0) return error.NoMetrics;
    if (candidates.items.len == 0) return error.NoCandidates;

    return .{
        .metrics = metrics.items,
        .candidates = candidates.items,
        .baseline_idx = baseline_idx orelse 0,
        .has_weights = has_weights,
        .history = history,
    };
}

fn startsWithWord(line: []const u8, word: []const u8) bool {
    if (!std.mem.startsWith(u8, line, word)) return false;
    return line.len == word.len or line[word.len] == ' ' or line[word.len] == '\t';
}

fn parseMetricLine(line: []const u8) !Metric {
    var it = std.mem.tokenizeAny(u8, line, " \t");
    _ = it.next() orelse return error.InvalidMetric; // "metric"
    const name = it.next() orelse return error.InvalidMetric;
    const dir_str = it.next() orelse return error.InvalidMetric;
    const dir: Direction = if (std.mem.eql(u8, dir_str, "lower"))
        .lower
    else if (std.mem.eql(u8, dir_str, "higher"))
        .higher
    else
        return error.InvalidMetric;

    var m: Metric = .{ .name = name, .dir = dir };
    var saw_opt = false;
    while (it.next()) |tok| {
        if (std.mem.findScalar(u8, tok, '=')) |eq| {
            saw_opt = true;
            const key = tok[0..eq];
            const val = tok[eq + 1 ..];
            if (val.len == 0) return error.InvalidMetric;
            if (std.mem.eql(u8, key, "min")) {
                m.min = try parseFinite(val);
            } else if (std.mem.eql(u8, key, "max")) {
                m.max = try parseFinite(val);
            } else if (std.mem.eql(u8, key, "weight")) {
                const w = try parseFinite(val);
                if (w <= 0) return error.InvalidNumber;
                m.weight = w;
                m.explicit_weight = true;
            } else {
                return error.UnknownOption;
            }
        } else {
            if (saw_opt or m.unit.len != 0) return error.InvalidMetric;
            m.unit = tok;
        }
    }
    if (m.min != null and m.max != null and m.min.? > m.max.?) return error.InvalidBounds;
    return m;
}

fn parseCandidateLine(arena: Allocator, line: []const u8, metrics: []const Metric) !Candidate {
    var pos: usize = 0;
    const name = nextToken(line, &pos) orelse return error.InvalidCandidate;
    if (std.mem.findScalar(u8, name, '=') != null) return error.InvalidCandidate;

    const vals = try arena.alloc(Measurement, metrics.len);
    for (0..metrics.len) |i| {
        const tok = nextToken(line, &pos) orelse return error.WrongMetricCount;
        if (std.mem.findScalar(u8, tok, '=') != null) return error.WrongMetricCount;
        vals[i] = try parseMeasurement(tok);
    }

    var cand: Candidate = .{ .name = name, .values = vals };
    // Check hard limits in metric order.
    for (metrics, 0..) |m, i| {
        if (m.min) |lo| if (vals[i].value < lo) {
            cand.eligible = false;
            cand.violation_metric = i;
            cand.violation_is_min = true;
            cand.violation_limit = lo;
            break;
        };
        if (m.max) |hi| if (vals[i].value > hi) {
            cand.eligible = false;
            cand.violation_metric = i;
            cand.violation_is_min = false;
            cand.violation_limit = hi;
            break;
        };
    }

    while (pos < line.len) {
        while (pos < line.len and (line[pos] == ' ' or line[pos] == '\t')) pos += 1;
        if (pos >= line.len) break;
        if (std.mem.startsWith(u8, line[pos..], "note=")) {
            const raw_note = std.mem.trim(u8, line[pos + 5 ..], " \t");
            var note_parts: std.ArrayList([]const u8) = .empty;
            var stripped_ref = false;
            var nit = std.mem.tokenizeAny(u8, raw_note, " \t");
            while (nit.next()) |ntok| {
                if (std.mem.startsWith(u8, ntok, "ref=")) {
                    cand.ref = ntok[4..];
                    stripped_ref = true;
                } else {
                    try note_parts.append(arena, ntok);
                }
            }
            if (stripped_ref) {
                cand.note = try std.mem.join(arena, " ", note_parts.items);
            } else {
                cand.note = raw_note;
            }
            break;
        }
        const tok = nextToken(line, &pos) orelse break;
        if (std.mem.startsWith(u8, tok, "ref=")) {
            cand.ref = tok[4..];
        } else {
            return error.UnknownOption;
        }
    }
    return cand;
}

fn nextToken(line: []const u8, pos: *usize) ?[]const u8 {
    while (pos.* < line.len and (line[pos.*] == ' ' or line[pos.*] == '\t')) pos.* += 1;
    if (pos.* >= line.len) return null;
    const start = pos.*;
    while (pos.* < line.len and line[pos.*] != ' ' and line[pos.*] != '\t') pos.* += 1;
    return line[start..pos.*];
}

fn parseMeasurement(tok: []const u8) !Measurement {
    if (std.mem.find(u8, tok, "±")) |idx| {
        const vt = tok[0..idx];
        const nt = tok[idx + "±".len ..];
        const v = try parseFinite(vt);
        const n = try parseFinite(nt);
        if (n < 0) return error.InvalidNumber;
        return .{ .value = v, .noise = n, .value_text = vt, .noise_text = nt };
    }
    if (std.mem.find(u8, tok, "+-")) |idx| {
        const vt = tok[0..idx];
        const nt = tok[idx + 2 ..];
        const v = try parseFinite(vt);
        const n = try parseFinite(nt);
        if (n < 0) return error.InvalidNumber;
        return .{ .value = v, .noise = n, .value_text = vt, .noise_text = nt };
    }
    return .{ .value = try parseFinite(tok), .value_text = tok };
}

fn parseFinite(text: []const u8) !f64 {
    if (text.len == 0) return error.InvalidNumber;
    const val = std.fmt.parseFloat(f64, text) catch return error.InvalidNumber;
    if (!std.math.isFinite(val)) return error.InvalidNumber;
    return val;
}

pub fn compareMetric(m: Metric, a: Measurement, b: Measurement) Relation {
    const band = @max(a.noise, b.noise);
    const diff = switch (m.dir) {
        .higher => a.value - b.value,
        .lower => b.value - a.value,
    };
    if (diff > band) return .better;
    if (diff < -band) return .worse;
    return .tie;
}

/// Returns true when `a` strictly dominates `b`.
pub fn dominates(metrics: []const Metric, a: Candidate, b: Candidate) bool {
    if (!a.eligible) return false;
    if (!b.eligible) return true;
    var won = false;
    for (metrics, 0..) |m, i| {
        switch (compareMetric(m, a.values[i], b.values[i])) {
            .worse => return false,
            .better => won = true,
            .tie => {},
        }
    }
    return won;
}

fn findByName(candidates: []const Candidate, name: []const u8) ?usize {
    for (candidates, 0..) |c, i| {
        if (std.mem.eql(u8, c.name, name)) return i;
    }
    return null;
}

fn isOnFrontier(metrics: []const Metric, candidates: []const Candidate, idx: usize) bool {
    if (!candidates[idx].eligible) return false;
    for (candidates, 0..) |other, j| {
        if (j == idx or !other.eligible) continue;
        if (dominates(metrics, other, candidates[idx])) return false;
    }
    return true;
}

const AnalyzeResult = struct {
    text: []const u8,
    obj_data: ?[]const u8 = null,
};

pub fn analyze(arena: Allocator, input: []const u8, opts: Options) ![]const u8 {
    return (try analyzeCore(arena, input, opts, false)).text;
}

fn analyzeCore(arena: Allocator, input: []const u8, opts: Options, emit_obj: bool) !AnalyzeResult {
    const ds = try parse(arena, input);
    if (opts.history) return .{ .text = try ds.history.json(arena) };
    if (opts.search) return .{ .text = try @import("research_search.zig").plan(arena, input, ds) };
    // In planned runs a failed challenge or a discarded implementation
    // must not displace the best retained version in the human report.
    var gated = false;
    if (std.mem.find(u8, input, "#require") != null or std.mem.find(u8, input, "#challenge") != null or std.mem.find(u8, input, "#axis") != null or std.mem.find(u8, input, "#fidelity") != null) {
        const report = try @import("research_gates.zig").assess(arena, input, ds);
        gated = report.filter(ds);
    }
    const metrics = ds.metrics;
    const candidates = ds.candidates;
    const baseline = candidates[ds.baseline_idx];

    const current_idx = if (opts.current) |name|
        findByName(candidates, name) orelse return error.UnknownCurrent
    else
        ds.baseline_idx;
    const check_idx: ?usize = if (opts.check) |name|
        findByName(candidates, name) orelse return error.UnknownCheck
    else if (candidates.len >= 2)
        candidates.len - 1
    else
        null;

    // Collect Pareto frontier indices.
    var frontier: std.ArrayList(usize) = .empty;
    var dominated_by: []?usize = try arena.alloc(?usize, candidates.len);
    @memset(dominated_by, null);
    var eligible_count: usize = 0;

    for (candidates, 0..) |cand, i| {
        if (!cand.eligible) continue;
        eligible_count += 1;
        var dom: ?usize = null;
        for (candidates, 0..) |other, j| {
            if (j == i or !other.eligible) continue;
            if (dominates(metrics, other, cand)) {
                dom = j;
                break;
            }
        }
        if (dom) |d| {
            dominated_by[i] = d;
        } else {
            try frontier.append(arena, i);
        }
    }

    // Noise ties are non-transitive, so 3+ eligible candidates can form a
    // domination cycle that empties the frontier. Restore all eligible runs.
    var cycle_restored = false;
    if (eligible_count > 0 and frontier.items.len == 0) {
        cycle_restored = true;
        for (candidates, 0..) |cand, i| {
            if (!cand.eligible) continue;
            dominated_by[i] = null;
            try frontier.append(arena, i);
        }
    }

    // Correlation-aware effective weights (prevents redundant metrics from
    // double-counting in unweighted scoring) and baseline-relative log-ratio scores.
    const corr_info = try computeCorrelation(arena, metrics, candidates, ds.has_weights);
    const rec_idx: ?usize = chooseRecommended(metrics, candidates, frontier.items, baseline, ds.has_weights, corr_info.eff_weights);

    var out: std.ArrayList(u8) = .empty;

    // 1. Verdict on candidate under check (if any).
    if (check_idx) |ci| {
        try writeVerdict(arena, &out, ds, ci, current_idx, rec_idx, cycle_restored);
    }

    // 2. Frontier / dominated / over-limit summary.
    if (frontier.items.len == 0) {
        try out.appendSlice(arena, if (gated) "frontier: none (no retained candidate passed all requirements)\n" else "frontier: none (all candidates violate a hard limit)\n");
    } else {
        try out.appendSlice(arena, "frontier:\n");
        for (frontier.items) |fi| {
            const c = candidates[fi];
            try out.print(arena, "- {s}", .{c.name});
            if (c.ref.len != 0) try out.print(arena, " [{s}]", .{c.ref});
            if (rec_idx != null and fi == rec_idx.?) try out.appendSlice(arena, " (recommended)");
            if (fi == ds.baseline_idx) try out.appendSlice(arena, " (baseline)");
            try out.appendSlice(arena, ": ");
            try writeCandidateMetrics(arena, &out, metrics, c, baseline, fi == ds.baseline_idx);
            if (c.note.len != 0) try out.print(arena, " — {s}", .{c.note});
            try out.append(arena, '\n');
        }
        if (cycle_restored) {
            try out.appendSlice(arena, "cycle note: non-transitive noise cycle among eligible runs; kept all on frontier.\n");
        }
    }

    var printed_dropped = false;
    for (candidates, 0..) |c, i| {
        if (c.eligible and dominated_by[i] == null) continue;
        if (!printed_dropped) {
            try out.appendSlice(arena, "dropped:\n");
            printed_dropped = true;
        }
        try out.print(arena, "- {s}: ", .{c.name});
        if (c.exclusion) |reason| {
            try out.print(arena, "{s}\n", .{reason});
        } else if (!c.eligible) {
            const m = metrics[c.violation_metric];
            const meas = c.values[c.violation_metric];
            const op = if (c.violation_is_min) "<" else ">";
            try out.print(arena, "over limit ({s} {s} {s} ", .{ m.name, meas.value_text, op });
            try writeCleanFloat(arena, &out, c.violation_limit);
            if (m.unit.len != 0) try out.print(arena, " {s}", .{m.unit});
            if (isWithinNoiseOfLimit(meas, c.violation_limit)) {
                try out.appendSlice(arena, ", within noise of limit");
            }
            try out.appendSlice(arena, ")\n");
        } else {
            try out.print(arena, "dominated by {s}\n", .{candidates[dominated_by[i].?].name});
        }
    }

    // 3. Human-readable recommendation and parameter-to-outcome choices.
    if (rec_idx) |ri| {
        try writeRecommendations(arena, &out, ds, frontier.items, corr_info, ri);
    }

    // 4. Optional ```chart blocks (one per metric, baseline first, Plot-compatible).
    if (opts.charts) {
        try writeCharts(arena, &out, ds, dominated_by, rec_idx);
    }

    // 5. Optional ```svg 2D Pareto frontier scatter/curve plot.
    if (opts.svg) {
        try writeParetoSvg(arena, &out, ds, frontier.items, dominated_by, rec_idx, corr_info, opts);
    }

    // 6. Optional --obj 3D Pareto surface mesh export (vertex-colored OBJ).
    var obj_data: ?[]const u8 = null;
    if (opts.obj) |obj_path| {
        var obj_buf: std.ArrayList(u8) = .empty;
        const stats = try writeParetoObj(arena, &obj_buf, ds, frontier.items, dominated_by, rec_idx, corr_info, opts);
        try out.print(arena, "obj: {s} ({d} vertices, {d} triangles; axes {s}, {s}, {s})\n", .{
            obj_path,
            stats.vertices,
            stats.triangles,
            ds.metrics[stats.axes[0]].name,
            ds.metrics[stats.axes[1]].name,
            ds.metrics[stats.axes[2]].name,
        });
        if (emit_obj) obj_data = obj_buf.items;
    }

    return .{ .text = out.items, .obj_data = obj_data };
}

const CorrPair = struct { a: usize, b: usize, r: f64 };
const CorrInfo = struct {
    eff_weights: []f64,
    group_size: []usize,
    pairs: []CorrPair,
};

const corr_threshold = 0.85;
const min_corr_eligible = 4;

fn isWithinNoiseOfLimit(meas: Measurement, limit: f64) bool {
    return meas.noise > 0 and @abs(meas.value - limit) <= meas.noise;
}

fn computeCorrelation(arena: Allocator, metrics: []const Metric, candidates: []const Candidate, has_weights: bool) !CorrInfo {
    const n = metrics.len;
    const eff_weights = try arena.alloc(f64, n);
    const group_size = try arena.alloc(usize, n);
    for (0..n) |i| {
        group_size[i] = 1;
        eff_weights[i] = if (has_weights) metrics[i].weight else 1.0;
    }
    var pairs: std.ArrayList(CorrPair) = .empty;
    if (n < 2) {
        return .{ .eff_weights = eff_weights, .group_size = group_size, .pairs = pairs.items };
    }

    // Use eligible candidates only so broken over-limit outliers cannot skew r.
    var eligible: std.ArrayList(Candidate) = .empty;
    for (candidates) |c| {
        if (c.eligible) try eligible.append(arena, c);
    }
    if (eligible.items.len < min_corr_eligible) {
        return .{ .eff_weights = eff_weights, .group_size = group_size, .pairs = pairs.items };
    }

    // Oriented Pearson correlation matrix (positive = move better together).
    const corr = try arena.alloc(?f64, n * n);
    @memset(corr, null);
    for (0..n) |i| {
        for (i + 1..n) |j| {
            const r = pearsonOriented(metrics[i], i, metrics[j], j, eligible.items) orelse continue;
            corr[i * n + j] = r;
            corr[j * n + i] = r;
            if (r >= corr_threshold) {
                try pairs.append(arena, .{ .a = i, .b = j, .r = r });
            }
        }
    }

    if (!has_weights and pairs.items.len != 0) {
        // Complete-linkage clustering: two clusters merge only when every
        // cross-cluster pair has oriented r >= corr_threshold.
        const cluster_id = try arena.alloc(usize, n);
        for (0..n) |i| cluster_id[i] = i;

        const merge_order = try arena.dupe(CorrPair, pairs.items);
        std.mem.sort(CorrPair, merge_order, {}, struct {
            fn lessThan(_: void, lhs: CorrPair, rhs: CorrPair) bool {
                if (lhs.r != rhs.r) return lhs.r > rhs.r;
                if (lhs.a != rhs.a) return lhs.a < rhs.a;
                return lhs.b < rhs.b;
            }
        }.lessThan);

        for (merge_order) |p| {
            const ca = cluster_id[p.a];
            const cb = cluster_id[p.b];
            if (ca == cb) continue;
            var all_linked = true;
            for (0..n) |x| {
                if (cluster_id[x] != ca) continue;
                for (0..n) |y| {
                    if (cluster_id[y] != cb) continue;
                    const r_xy = corr[x * n + y] orelse {
                        all_linked = false;
                        break;
                    };
                    if (r_xy < corr_threshold) {
                        all_linked = false;
                        break;
                    }
                }
                if (!all_linked) break;
            }
            if (all_linked) {
                const keep = @min(ca, cb);
                const drop = @max(ca, cb);
                for (0..n) |x| {
                    if (cluster_id[x] == drop) cluster_id[x] = keep;
                }
            }
        }

        const counts = try arena.alloc(usize, n);
        @memset(counts, 0);
        for (0..n) |i| counts[cluster_id[i]] += 1;
        for (0..n) |i| {
            const sz = counts[cluster_id[i]];
            group_size[i] = sz;
            eff_weights[i] = 1.0 / @as(f64, @floatFromInt(sz));
        }
    }
    return .{ .eff_weights = eff_weights, .group_size = group_size, .pairs = pairs.items };
}

fn pearsonOriented(ma: Metric, ia: usize, mb: Metric, ib: usize, candidates: []const Candidate) ?f64 {
    const sa: f64 = if (ma.dir == .higher) 1.0 else -1.0;
    const sb: f64 = if (mb.dir == .higher) 1.0 else -1.0;
    var mean_a: f64 = 0;
    var mean_b: f64 = 0;
    for (candidates) |c| {
        mean_a += sa * c.values[ia].value;
        mean_b += sb * c.values[ib].value;
    }
    const denom_n: f64 = @floatFromInt(candidates.len);
    mean_a /= denom_n;
    mean_b /= denom_n;

    var cov: f64 = 0;
    var var_a: f64 = 0;
    var var_b: f64 = 0;
    for (candidates) |c| {
        const da = sa * c.values[ia].value - mean_a;
        const db = sb * c.values[ib].value - mean_b;
        cov += da * db;
        var_a += da * da;
        var_b += db * db;
    }
    if (var_a <= 1e-18 or var_b <= 1e-18) return null;
    return cov / @sqrt(var_a * var_b);
}

/// Symmetric relative gain vs baseline: positive = better, negative = worse.
/// Values within the noise band count as 0 so jitter cannot sway the pick.
/// Uses ln(ratio) when both values are positive (2x better = +ln2, 2x worse = -ln2),
/// falling back to a bounded signed relative difference for zero/negative values.
fn gainVsBaseline(m: Metric, val: Measurement, base: Measurement) f64 {
    if (compareMetric(m, val, base) == .tie) return 0.0;
    if (val.value > 0 and base.value > 0) {
        return switch (m.dir) {
            .higher => @log(val.value / base.value),
            .lower => @log(base.value / val.value),
        };
    }
    const diff = switch (m.dir) {
        .higher => val.value - base.value,
        .lower => base.value - val.value,
    };
    const scale = @abs(base.value) + @max(@abs(val.value), 1.0);
    return diff / scale;
}

fn balancedScore(metrics: []const Metric, c: Candidate, baseline: Candidate, eff_weights: []const f64) f64 {
    var sum_w: f64 = 0;
    var sum_v: f64 = 0;
    for (metrics, 0..) |m, i| {
        sum_w += eff_weights[i];
        sum_v += eff_weights[i] * gainVsBaseline(m, c.values[i], baseline.values[i]);
    }
    return if (sum_w > 0) sum_v / sum_w else 0;
}

fn chooseRecommended(
    metrics: []const Metric,
    candidates: []const Candidate,
    frontier: []const usize,
    baseline: Candidate,
    has_weights: bool,
    eff_weights: []const f64,
) ?usize {
    _ = has_weights;
    if (frontier.len == 0) return null;
    if (frontier.len == 1) return frontier[0];

    var best_fi = frontier[0];
    var best_score: f64 = -std.math.inf(f64);
    var best_regressions: usize = std.math.maxInt(usize);

    for (frontier) |fi| {
        const c = candidates[fi];
        const s = balancedScore(metrics, c, baseline, eff_weights);
        var regressions: usize = 0;
        for (metrics, 0..) |m, i| {
            if (compareMetric(m, c.values[i], baseline.values[i]) == .worse) regressions += 1;
        }
        if (s > best_score + 1e-9 or (@abs(s - best_score) <= 1e-9 and regressions < best_regressions)) {
            best_fi = fi;
            best_score = s;
            best_regressions = regressions;
        }
    }
    return best_fi;
}

fn writeVerdict(arena: Allocator, out: *std.ArrayList(u8), ds: Dataset, ci: usize, current_idx: usize, rec_idx: ?usize, cycle_restored: bool) !void {
    const metrics = ds.metrics;
    const candidates = ds.candidates;
    const cand = candidates[ci];
    const current = candidates[current_idx];

    if (cand.exclusion) |reason| {
        try out.print(arena, "verdict: drop {s} ({s})\n", .{ cand.name, reason });
        return;
    }
    if (!cand.eligible) {
        const m = metrics[cand.violation_metric];
        const meas = cand.values[cand.violation_metric];
        const op = if (cand.violation_is_min) "<" else ">";
        try out.print(arena, "verdict: drop {s} (over limit: {s} {s} {s} ", .{ cand.name, m.name, meas.value_text, op });
        try writeCleanFloat(arena, out, cand.violation_limit);
        if (m.unit.len != 0) try out.print(arena, " {s}", .{m.unit});
        if (isWithinNoiseOfLimit(meas, cand.violation_limit)) {
            try out.appendSlice(arena, ", within noise of limit");
        }
        try out.appendSlice(arena, ")\n");
        return;
    }

    if (cycle_restored) {
        try out.print(arena, "verdict: frontier {s} (non-transitive noise cycle; kept on frontier)\n", .{cand.name});
        return;
    }

    // Check if another eligible candidate strictly dominates `cand`.
    for (candidates, 0..) |other, j| {
        if (j == ci or !other.eligible) continue;
        if (dominates(metrics, other, cand)) {
            try out.print(arena, "verdict: drop {s} (dominated by {s})\n", .{ cand.name, other.name });
            return;
        }
    }

    var wins: std.ArrayList([]const u8) = .empty;
    var losses: std.ArrayList([]const u8) = .empty;
    for (metrics, 0..) |m, i| {
        switch (compareMetric(m, cand.values[i], current.values[i])) {
            .better => try wins.append(arena, m.name),
            .worse => try losses.append(arena, m.name),
            .tie => {},
        }
    }

    const v: Verdict = if (ci == current_idx)
        .keep
    else if (wins.items.len > 0 and losses.items.len == 0)
        .keep
    else if (!current.eligible)
        .keep
    else if (wins.items.len > 0 and losses.items.len > 0)
        if (ds.has_weights and rec_idx != null and rec_idx.? == ci) .keep else .frontier
    else
        .drop;

    try out.print(arena, "verdict: {t} {s}", .{ v, cand.name });
    if (ci == current_idx) {
        try out.appendSlice(arena, " (is current)\n");
    } else if (v == .keep and !current.eligible) {
        try out.print(arena, " (eligible; {s} is {s})\n", .{ current.name, if (current.exclusion != null) "excluded" else "over limit" });
    } else if (v == .keep and losses.items.len == 0) {
        try out.appendSlice(arena, " (improves ");
        try writeNames(arena, out, wins.items);
        try out.appendSlice(arena, ", no regressions beyond noise)\n");
    } else if (v == .keep) {
        try out.appendSlice(arena, " (leads weighted objective; improves ");
        try writeNames(arena, out, wins.items);
        try out.appendSlice(arena, ", regresses ");
        try writeNames(arena, out, losses.items);
        try out.appendSlice(arena, ")\n");
    } else if (v == .frontier) {
        try out.appendSlice(arena, " (tradeoff: improves ");
        try writeNames(arena, out, wins.items);
        try out.appendSlice(arena, ", regresses ");
        try writeNames(arena, out, losses.items);
        try out.appendSlice(arena, ")\n");
    } else {
        try out.print(arena, " (within noise of {s}; repeat if close)\n", .{current.name});
    }

    // Report any earlier eligible candidates dominated by `cand`.
    var dom_list: std.ArrayList([]const u8) = .empty;
    for (candidates, 0..) |other, j| {
        if (j == ci or !other.eligible) continue;
        if (dominates(metrics, cand, other)) try dom_list.append(arena, other.name);
    }
    if (dom_list.items.len != 0) {
        try out.appendSlice(arena, "dominates: ");
        try writeNames(arena, out, dom_list.items);
        try out.append(arena, '\n');
    }
}

fn writeRecommendations(
    arena: Allocator,
    out: *std.ArrayList(u8),
    ds: Dataset,
    frontier: []const usize,
    corr_info: CorrInfo,
    rec_idx: usize,
) !void {
    const metrics = ds.metrics;
    const candidates = ds.candidates;
    const baseline = candidates[ds.baseline_idx];
    const rec = candidates[rec_idx];

    try out.print(arena, "recommended: {s}", .{rec.name});
    if (rec.ref.len != 0) try out.print(arena, " [{s}]", .{rec.ref});
    if (metrics.len == 1) {
        try out.appendSlice(arena, " — ");
        try writeCandidateMetrics(arena, out, metrics, rec, baseline, rec_idx == ds.baseline_idx);
        try out.append(arena, '\n');
        return;
    }

    if (ds.has_weights) {
        try out.appendSlice(arena, " — highest weighted gain vs baseline (");
    } else if (corr_info.pairs.len != 0) {
        try out.appendSlice(arena, " — best balanced gain vs baseline, correlation-adjusted (");
    } else {
        try out.appendSlice(arena, " — best balanced gain vs baseline (");
    }
    for (metrics, 0..) |m, i| {
        if (i != 0) try out.appendSlice(arena, ", ");
        try out.print(arena, "{s} ", .{m.name});
        if (rec_idx == ds.baseline_idx) {
            try out.appendSlice(arena, "0%");
        } else if (compareMetric(m, rec.values[i], baseline.values[i]) == .tie) {
            try writePercentChange(arena, out, rec.values[i].value, baseline.values[i].value);
            try out.appendSlice(arena, " (noise)");
        } else {
            try writePercentChange(arena, out, rec.values[i].value, baseline.values[i].value);
        }
    }
    try out.appendSlice(arena, ")\n");

    if (corr_info.pairs.len != 0) {
        try out.appendSlice(arena, "correlation note: ");
        for (corr_info.pairs, 0..) |p, pi| {
            if (pi != 0) try out.appendSlice(arena, ", ");
            try out.print(arena, "{s} and {s} move together (r={d:.2})", .{ metrics[p.a].name, metrics[p.b].name, p.r });
        }
        if (!ds.has_weights) {
            try out.appendSlice(arena, "; unweighted scoring shares 1 vote per cluster so redundant metrics don't double-count.\n");
        } else {
            try out.appendSlice(arena, "; explicit weights kept as given.\n");
        }
    }

    if (frontier.len <= 1) return;

    // Warn when one metric's proportional spread across the frontier is >10x smaller than another's.
    if (!ds.has_weights) {
        var min_span: f64 = std.math.inf(f64);
        var max_span: f64 = 0;
        var min_mi: usize = 0;
        var max_mi: usize = 0;
        for (metrics, 0..) |m, mi| {
            var lo = gainVsBaseline(m, candidates[frontier[0]].values[mi], baseline.values[mi]);
            var hi = lo;
            for (frontier[1..]) |fi| {
                const g = gainVsBaseline(m, candidates[fi].values[mi], baseline.values[mi]);
                lo = @min(lo, g);
                hi = @max(hi, g);
            }
            const span = hi - lo;
            if (span > 1e-6 and span < min_span) {
                min_span = span;
                min_mi = mi;
            }
            if (span > max_span) {
                max_span = span;
                max_mi = mi;
            }
        }
        if (max_span > 1e-6 and min_span < std.math.inf(f64) and max_span / min_span > 10.0) {
            try out.print(arena, "scale note: {s} moves much less proportionally than {s}; set weight= if small {s} shifts matter more.\n", .{ metrics[min_mi].name, metrics[max_mi].name, metrics[min_mi].name });
        }
    }

    // Parameter-to-outcome choices for each specialist distinct from the recommendation.
    var shown = try arena.alloc(bool, candidates.len);
    @memset(shown, false);
    shown[rec_idx] = true;

    for (metrics, 0..) |m, mi| {
        var best_fi: ?usize = null;
        for (frontier) |fi| {
            if (best_fi == null) {
                best_fi = fi;
            } else if (compareMetric(m, candidates[fi].values[mi], candidates[best_fi.?].values[mi]) == .better) {
                best_fi = fi;
            }
        }
        const bi = best_fi orelse continue;
        if (bi == rec_idx or shown[bi]) continue;
        if (compareMetric(m, candidates[bi].values[mi], rec.values[mi]) != .better) continue;
        shown[bi] = true;

        const spec = candidates[bi];
        try out.print(arena, "if you prioritize {s}: use {s}", .{ m.name, spec.name });
        if (spec.ref.len != 0) try out.print(arena, " [{s}]", .{spec.ref});
        try out.appendSlice(arena, " — ");
        try writeCandidateMetrics(arena, out, metrics, spec, baseline, bi == ds.baseline_idx);
        try out.append(arena, '\n');

        // Tradeoff callout vs recommended pick (absolute + % delta, flagging diminishing returns).
        var worst_cost_mi: ?usize = null;
        var worst_cost_pct: f64 = 0;
        for (metrics, 0..) |om, omi| {
            if (omi == mi) continue;
            if (compareMetric(om, spec.values[omi], rec.values[omi]) != .worse) continue;
            const denom = if (@abs(rec.values[omi].value) > 1e-12) @abs(rec.values[omi].value) else 1.0;
            const pct = @abs(spec.values[omi].value - rec.values[omi].value) / denom;
            if (worst_cost_mi == null or pct > worst_cost_pct) {
                worst_cost_mi = omi;
                worst_cost_pct = pct;
            }
        }
        if (worst_cost_mi) |wmi| {
            const gain = spec.values[mi].value - rec.values[mi].value;
            const cost = spec.values[wmi].value - rec.values[wmi].value;
            const gain_denom = if (@abs(rec.values[mi].value) > 1e-12) @abs(rec.values[mi].value) else 1.0;
            const gain_pct = @abs(gain) / gain_denom;
            try out.print(arena, "  tradeoff vs {s}: {s} ", .{ rec.name, m.name });
            try writeSignedDelta(arena, out, gain, m.unit);
            if (@abs(rec.values[mi].value) > 1e-12) {
                try out.appendSlice(arena, " (");
                try writePercentChange(arena, out, spec.values[mi].value, rec.values[mi].value);
                try out.append(arena, ')');
            }
            try out.print(arena, ", costing {s} ", .{metrics[wmi].name});
            try writeSignedDelta(arena, out, cost, metrics[wmi].unit);
            if (@abs(rec.values[wmi].value) > 1e-12) {
                try out.appendSlice(arena, " (");
                try writePercentChange(arena, out, spec.values[wmi].value, rec.values[wmi].value);
                try out.append(arena, ')');
            }
            if (gain_pct > 1e-6 and worst_cost_pct > 2.0 * gain_pct) {
                try out.appendSlice(arena, " — diminishing return");
            }
            try out.append(arena, '\n');
        }
    }

    if (!shown[ds.baseline_idx] and isOnFrontier(metrics, candidates, ds.baseline_idx)) {
        try out.print(arena, "if you want zero regressions: stay on {s} — ", .{baseline.name});
        try writeCandidateMetrics(arena, out, metrics, baseline, baseline, true);
        try out.append(arena, '\n');
    }

    if (!ds.has_weights) {
        try out.appendSlice(arena, "preference note: no metric weights given; set weight= on a metric or pick a specialist above if your priority differs.\n");
    }
}

fn writePercentChange(arena: Allocator, out: *std.ArrayList(u8), val: f64, ref: f64) !void {
    if (@abs(ref) <= 1e-12) {
        try out.appendSlice(arena, "n/a");
        return;
    }
    const pct = (val - ref) / @abs(ref) * 100.0;
    if (@abs(pct) < 0.05) {
        try out.appendSlice(arena, "0%");
        return;
    }
    if (pct >= 0) try out.append(arena, '+');
    try writeCleanFloat(arena, out, pct);
    try out.append(arena, '%');
}

fn writeCandidateMetrics(
    arena: Allocator,
    out: *std.ArrayList(u8),
    metrics: []const Metric,
    cand: Candidate,
    baseline: Candidate,
    is_baseline: bool,
) !void {
    for (metrics, 0..) |m, i| {
        if (i != 0) try out.appendSlice(arena, ", ");
        const v = cand.values[i];
        try out.print(arena, "{s} {s}", .{ m.name, v.value_text });
        if (m.unit.len != 0) try out.print(arena, " {s}", .{m.unit});
        if (!is_baseline) {
            const delta = v.value - baseline.values[i].value;
            if (@abs(delta) > 1e-12) {
                try out.appendSlice(arena, " (");
                try writeSignedDelta(arena, out, delta, "");
                try out.append(arena, ')');
            }
        }
    }
}

fn writeCleanFloat(arena: Allocator, out: *std.ArrayList(u8), val: f64) !void {
    if (@abs(val - @round(val)) < 0.005) {
        const r = @round(val);
        try out.print(arena, "{d:.0}", .{if (r == 0) 0.0 else r});
        return;
    }
    var buf: [64]u8 = undefined;
    const raw = if (@abs(val) >= 10)
        try std.fmt.bufPrint(&buf, "{d:.1}", .{val})
    else
        try std.fmt.bufPrint(&buf, "{d:.2}", .{val});
    var end = raw.len;
    while (end > 0 and raw[end - 1] == '0') end -= 1;
    if (end > 0 and raw[end - 1] == '.') end -= 1;
    try out.appendSlice(arena, raw[0..end]);
}

fn writeSignedDelta(arena: Allocator, out: *std.ArrayList(u8), delta: f64, unit: []const u8) !void {
    if (delta >= 0) try out.append(arena, '+');
    try writeCleanFloat(arena, out, delta);
    if (unit.len != 0) try out.print(arena, " {s}", .{unit});
}

fn writeNames(arena: Allocator, out: *std.ArrayList(u8), names: []const []const u8) !void {
    for (names, 0..) |name, i| {
        if (i != 0) try out.appendSlice(arena, ", ");
        try out.appendSlice(arena, name);
    }
}

fn writeCharts(arena: Allocator, out: *std.ArrayList(u8), ds: Dataset, dominated_by: []const ?usize, rec_idx: ?usize) !void {
    const candidates = ds.candidates;
    const omitted = candidates.len > max_chart_rows;
    const selected = try arena.alloc(bool, candidates.len);
    if (!omitted) {
        @memset(selected, true);
    } else {
        @memset(selected, false);
        var chosen: usize = 0;
        // Priority: baseline, recommended, remaining frontier, newest from end, then file order.
        selected[ds.baseline_idx] = true;
        chosen += 1;
        if (rec_idx) |ri| {
            if (!selected[ri] and chosen < max_chart_rows) {
                selected[ri] = true;
                chosen += 1;
            }
        }
        for (candidates, 0..) |c, ci| {
            if (chosen >= max_chart_rows) break;
            if (!selected[ci] and c.eligible and dominated_by[ci] == null) {
                selected[ci] = true;
                chosen += 1;
            }
        }
        var rev = candidates.len;
        while (rev > 0 and chosen < max_chart_rows) {
            rev -= 1;
            if (!selected[rev]) {
                selected[rev] = true;
                chosen += 1;
            }
        }
        for (0..candidates.len) |ci| {
            if (chosen >= max_chart_rows) break;
            if (!selected[ci]) {
                selected[ci] = true;
                chosen += 1;
            }
        }
    }

    for (ds.metrics, 0..) |m, mi| {
        try out.print(arena, "\n```chart\ntitle: {s}\n", .{m.name});
        if (m.unit.len != 0) try out.print(arena, "unit: {s}\n", .{m.unit});
        try out.print(arena, "better: {t}\n", .{m.dir});

        // Baseline always goes first so Plot computes deltas from it.
        try writeChartRow(arena, out, candidates[ds.baseline_idx], mi, ds.baseline_idx, dominated_by, rec_idx);
        for (candidates, 0..) |c, ci| {
            if (ci == ds.baseline_idx or !selected[ci]) continue;
            try writeChartRow(arena, out, c, mi, ci, dominated_by, rec_idx);
        }
        try out.appendSlice(arena, "```\n");
    }
    if (omitted) {
        try out.print(arena, "\nnote: charts show {d} of {d} candidates (baseline, recommended, frontier, and newest kept).\n", .{ max_chart_rows, candidates.len });
    }
}

fn writeChartRow(arena: Allocator, out: *std.ArrayList(u8), c: Candidate, mi: usize, ci: usize, dominated_by: []const ?usize, rec_idx: ?usize) !void {
    const v = c.values[mi];
    try out.print(arena, "{s}: {s}", .{ c.name, v.value_text });
    if (v.noise_text.len != 0) try out.print(arena, " ±{s}", .{v.noise_text});
    if (!c.eligible) {
        try out.appendSlice(arena, if (c.exclusion != null) " excluded" else " over-limit");
    } else if (dominated_by[ci] != null) {
        try out.appendSlice(arena, " dropped");
    } else if (rec_idx != null and ci == rec_idx.?) {
        try out.appendSlice(arena, " recommended");
    } else if (c.ref.len != 0) {
        try out.print(arena, " frontier {s}", .{c.ref});
    } else {
        try out.appendSlice(arena, " frontier");
    }
    try out.append(arena, '\n');
}

test "multi-metric Pareto classifies keep, frontier, drop, and over-limit" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const input =
        \\# parser benchmarks
        \\metric latency lower ms max=150
        \\metric memory lower MB max=64
        \\metric accuracy higher % min=95
        \\baseline 142.0±3.1 28.0±0.5 96.2±0.1
        \\exp1 98.2±1.5 38.0±0.6 96.1±0.1 ref=autoresearch/p-exp1 note=simd scan
        \\exp2 110.0±2.0 28.4±0.5 96.5±0.1 ref=autoresearch/p-exp2 note=compact table
        \\exp3 115.0±2.0 31.0±0.5 96.1±0.1 note=dominated
        \\exp4 90.0±1.0 70.0±1.0 96.3±0.1 note=too much RAM
        \\
    ;
    const report = try analyze(a, input, .{ .check = "exp2" });
    try t.expect(std.mem.find(u8, report, "verdict: keep exp2 (improves latency, accuracy, no regressions beyond noise)") != null);
    try t.expect(std.mem.find(u8, report, "dominates: baseline, exp3") != null);
    try t.expect(std.mem.find(u8, report, "dropped:\n- baseline: dominated by exp2\n- exp3: dominated by exp2") != null);
    try t.expect(std.mem.find(u8, report, "- exp4: over limit (memory 70.0 > 64 MB)") != null);
    try t.expect(std.mem.find(u8, report, "recommended: exp2") != null);
    try t.expect(std.mem.find(u8, report, "if you prioritize latency: use exp1 [autoresearch/p-exp1]") != null);
    try t.expect(std.mem.find(u8, report, "tradeoff vs exp2: latency -11.8 ms (-10.7%), costing memory +9.6 MB (+33.8%) — diminishing return") != null);
    try t.expect(std.mem.find(u8, report, "scale note: accuracy moves much less proportionally than memory") != null);
    try t.expect(std.mem.find(u8, report, "preference note:") != null);

    // Check exp1 explicitly: it is a tradeoff vs baseline (eligible), not dominated.
    const exp1_report = try analyze(a, input, .{ .check = "exp1" });
    try t.expect(std.mem.find(u8, exp1_report, "verdict: frontier exp1") != null);
}

test "correlated metrics share one vote so speed is not double-counted" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const input =
        \\metric latency lower ms max=150
        \\metric memory lower MB max=64
        \\metric throughput higher req/s
        \\baseline 142.0±3.1 28.0±0.5 720±15
        \\exp1 98.2±1.5 38.0±0.6 1050±20 ref=autoresearch/router-exp1 note=simd scan
        \\exp2 110.0±2.0 28.4±0.5 940±18 ref=autoresearch/router-exp2 note=compact table
        \\exp3 115.0±2.0 31.0±0.5 890±15 note=naive cache
        \\exp4 90.0±1.0 70.0±1.0 1120±20 note=huge arena
        \\
    ;
    const report = try analyze(a, input, .{});
    try t.expect(std.mem.find(u8, report, "recommended: exp2 [autoresearch/router-exp2] — best balanced gain vs baseline, correlation-adjusted") != null);
    try t.expect(std.mem.find(u8, report, "correlation note: latency and throughput move together") != null);
    try t.expect(std.mem.find(u8, report, "diminishing return") != null);

    // Adding an extreme outlier on the frontier must not flip exp2 -> exp1.
    const with_outlier = input ++ "tiny 900.0±10.0 10.0±0.5 100±5 note=extreme low memory\n";
    const outlier_report = try analyze(a, with_outlier, .{});
    try t.expect(std.mem.find(u8, outlier_report, "recommended: exp2 [autoresearch/router-exp2]") != null);
}

test "zero baseline values stay finite without NaN or Inf" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const input =
        \\metric errors lower
        \\metric speed higher req/s
        \\baseline 0 100
        \\exp1 0 140
        \\exp2 2 180
        \\
    ;
    const report = try analyze(a, input, .{ .check = "exp1" });
    try t.expect(std.mem.find(u8, report, "verdict: keep exp1") != null);
    try t.expect(std.mem.find(u8, report, "nan") == null and std.mem.find(u8, report, "inf") == null);
}

test "weights promote the matching tradeoff candidate to keep" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const input =
        \\metric latency lower ms weight=4
        \\metric memory lower MB weight=1
        \\baseline 100±2 20±1
        \\fast 60±1 28±1 ref=autoresearch/p-fast
        \\lean 95±1 18±1 ref=autoresearch/p-lean
        \\
    ;
    const report = try analyze(a, input, .{ .check = "fast" });
    try t.expect(std.mem.find(u8, report, "verdict: keep fast (leads weighted objective") != null);
    try t.expect(std.mem.find(u8, report, "recommended: fast [autoresearch/p-fast]") != null);
    try t.expect(std.mem.find(u8, report, "if you prioritize memory: use lean [autoresearch/p-lean]") != null);
    try t.expect(std.mem.find(u8, report, "preference note:") == null);
}

test "noise band treats close results as ties and --charts emits Plot-valid fences" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const input =
        \\metric time lower ms
        \\baseline 100.0+-3.0
        \\jitter 98.0+-2.0
        \\win 80.0+-1.5
        \\
    ;
    const noise_report = try analyze(a, input, .{ .check = "jitter" });
    try t.expect(std.mem.find(u8, noise_report, "verdict: drop jitter") != null);

    const chart_report = try analyze(a, input, .{ .charts = true });
    try t.expect(std.mem.find(u8, chart_report, "```chart\ntitle: time\nunit: ms\nbetter: lower\nbaseline: 100.0 ±3.0") != null);
    try t.expect(std.mem.find(u8, chart_report, "win: 80.0 ±1.5 recommended") != null);
}

test "rejects malformed inputs cleanly" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try t.expectError(error.NoMetrics, parse(a, "baseline 1 2\n"));
    try t.expectError(error.NoCandidates, parse(a, "metric a lower\n"));
    try t.expectError(error.WrongMetricCount, parse(a, "metric a lower\nmetric b lower\nbaseline 1\n"));
    try t.expectError(error.InvalidBounds, parse(a, "metric a lower min=10 max=5\nbaseline 7\n"));
    try t.expectError(error.InvalidNumber, parse(a, "metric a lower weight=-1\nbaseline 7\n"));
    try t.expectError(error.InvalidNumber, parse(a, "metric a lower\nbaseline 7±-1\n"));
}

test "3-cycle noise guard keeps all eligible runs on frontier" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // B dominates A (on m3), C dominates B (on m1), A dominates C (on m2).
    const input =
        \\metric m1 higher
        \\metric m2 higher
        \\metric m3 higher
        \\candA 2±2.0 1±0.1 0±0.1
        \\candB 0±0.1 2±2.0 1±0.1
        \\candC 1±0.1 0±0.1 2±2.0
        \\
    ;
    const report = try analyze(a, input, .{ .check = "candB" });
    try t.expect(std.mem.find(u8, report, "cycle note: non-transitive noise cycle among eligible runs; kept all on frontier.") != null);
    try t.expect(std.mem.find(u8, report, "verdict: frontier candB (non-transitive noise cycle; kept on frontier)") != null);
    try t.expect(std.mem.find(u8, report, "verdict: drop") == null);
    try t.expect(std.mem.find(u8, report, "dominated by") == null);
    try t.expect(std.mem.find(u8, report, "- candA") != null);
    try t.expect(std.mem.find(u8, report, "- candB") != null);
    try t.expect(std.mem.find(u8, report, "- candC") != null);
}

test "correlation requires 4 eligible candidates and ignores over-limit outliers" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Only 3 eligible points: even r = 1.0 must not trigger correlation.
    const three_eligible =
        \\metric speed higher
        \\metric ops higher
        \\baseline 10 100
        \\exp1 20 200
        \\exp2 30 300
        \\
    ;
    const report3 = try analyze(a, three_eligible, .{});
    try t.expect(std.mem.find(u8, report3, "correlation note:") == null);

    // 4 uncorrelated eligible points + 1 extreme over-limit outlier that would pull r > 0.85.
    const with_overlimit_outlier =
        \\metric m1 higher max=100
        \\metric m2 higher
        \\baseline 1 1
        \\e1 1 3
        \\e2 3 1
        \\e3 3 3
        \\outlier 1000 1000
        \\
    ;
    const report_outlier = try analyze(a, with_overlimit_outlier, .{});
    try t.expect(std.mem.find(u8, report_outlier, "correlation note:") == null);
}

test "complete-linkage prevents chaining and prints all correlated pairs" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Orthogonal zero-mean vectors u=(1,1,-1,-1), v=(1,-1,1,-1):
    // r(a,b) = r(b,c) = 90/sqrt(9700) ~= 0.914 >= 0.85, r(a,c) = 65/97 ~= 0.670 < 0.85.
    const input =
        \\metric a higher
        \\metric b higher
        \\metric c higher
        \\baseline 33 30 25
        \\e1 25 30 33
        \\e2 15 10 7
        \\e3 7 10 15
        \\
    ;
    const ds = try parse(a, input);
    const info = try computeCorrelation(a, ds.metrics, ds.candidates, false);
    try t.expectEqual(@as(usize, 2), info.pairs.len);
    // Complete-linkage must NOT merge all 3 metrics into one cluster (1/3 each).
    try t.expectEqual(@as(usize, 2), info.group_size[0]);
    try t.expectEqual(@as(usize, 2), info.group_size[1]);
    try t.expectEqual(@as(usize, 1), info.group_size[2]);
    try t.expectApproxEqAbs(@as(f64, 0.5), info.eff_weights[0], 1e-9);
    try t.expectApproxEqAbs(@as(f64, 0.5), info.eff_weights[1], 1e-9);
    try t.expectApproxEqAbs(@as(f64, 1.0), info.eff_weights[2], 1e-9);

    const report = try analyze(a, input, .{});
    try t.expect(std.mem.find(u8, report, "a and b move together (r=0.91)") != null);
    try t.expect(std.mem.find(u8, report, "b and c move together (r=0.91)") != null);
}

test "charts keep baseline, recommended, frontier, and newest when over 40 candidates" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var buf: std.ArrayList(u8) = .empty;
    try buf.appendSlice(a, "metric latency lower ms\nmetric memory lower MB\n");
    try buf.appendSlice(a, "baseline 100 50\n");
    try buf.appendSlice(a, "rec 50 50\n"); // best balanced / recommended, early in file
    try buf.appendSlice(a, "spec 100 20\n"); // memory frontier specialist, early in file
    for (0..42) |i| {
        try buf.print(a, "mid{d} 120 60\n", .{i}); // dominated filler rows
    }

    const report = try analyze(a, buf.items, .{ .charts = true });
    try t.expect(std.mem.find(u8, report, "note: charts show 40 of 45 candidates (baseline, recommended, frontier, and newest kept).") != null);
    try t.expect(std.mem.find(u8, report, "```chart\ntitle: latency\nunit: ms\nbetter: lower\nbaseline: 100") != null);

    // Inspect the first chart block rows.
    const chart_start = std.mem.find(u8, report, "better: lower\n").? + "better: lower\n".len;
    const chart_end = std.mem.findPos(u8, report, chart_start, "```\n").?;
    const rows_text = report[chart_start..chart_end];
    var row_count: usize = 0;
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, rows_text, "\n"), '\n');
    while (it.next()) |_| row_count += 1;
    try t.expectEqual(@as(usize, 40), row_count);
    try t.expect(std.mem.find(u8, rows_text, "baseline: 100") != null);
    try t.expect(std.mem.find(u8, rows_text, "rec: 50") != null);
    try t.expect(std.mem.find(u8, rows_text, "spec: 100") != null);
    try t.expect(std.mem.find(u8, rows_text, "mid41: 120") != null);
    // Oldest filler row should be dropped first.
    try t.expect(std.mem.find(u8, rows_text, "mid0:") == null);
}

test "ref= is parsed before or after note=" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const input =
        \\metric latency lower ms
        \\baseline 100 ref=r0 note=base run
        \\after 90 note=fast simd scan ref=autoresearch/after
        \\middle 85 note=fast   ref=autoresearch/mid   scan
        \\onlyref 80 note= ref=autoresearch/empty
        \\noref 75 note=plain note without ref
        \\
    ;
    const ds = try parse(a, input);
    try t.expectEqualStrings("r0", ds.candidates[0].ref);
    try t.expectEqualStrings("base run", ds.candidates[0].note);
    try t.expectEqualStrings("autoresearch/after", ds.candidates[1].ref);
    try t.expectEqualStrings("fast simd scan", ds.candidates[1].note);
    try t.expectEqualStrings("autoresearch/mid", ds.candidates[2].ref);
    try t.expectEqualStrings("fast scan", ds.candidates[2].note);
    try t.expectEqualStrings("autoresearch/empty", ds.candidates[3].ref);
    try t.expectEqualStrings("", ds.candidates[3].note);
    try t.expectEqualStrings("", ds.candidates[4].ref);
    try t.expectEqualStrings("plain note without ref", ds.candidates[4].note);
}

test "hard-limit near-miss prints within noise of limit hint" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const input =
        \\metric memory lower MB max=64
        \\metric accuracy higher % min=95
        \\baseline 30±0.5 96.0±0.1
        \\near_max 64.5±0.5 96.0±0.1
        \\near_min 30±0.5 94.7±0.5
        \\far_max 70.0±1.0 96.0±0.1
        \\
    ;
    const max_report = try analyze(a, input, .{ .check = "near_max" });
    try t.expect(std.mem.find(u8, max_report, "verdict: drop near_max (over limit: memory 64.5 > 64 MB, within noise of limit)") != null);
    try t.expect(std.mem.find(u8, max_report, "- near_max: over limit (memory 64.5 > 64 MB, within noise of limit)") != null);
    try t.expect(std.mem.find(u8, max_report, "- near_min: over limit (accuracy 94.7 < 95 %, within noise of limit)") != null);
    try t.expect(std.mem.find(u8, max_report, "- far_max: over limit (memory 70.0 > 64 MB)\n") != null);

    const min_report = try analyze(a, input, .{ .check = "near_min" });
    try t.expect(std.mem.find(u8, min_report, "verdict: drop near_min (over limit: accuracy 94.7 < 95 %, within noise of limit)") != null);
}

fn findMetricIndex(metrics: []const Metric, name: []const u8) ?usize {
    for (metrics, 0..) |m, i| {
        if (std.mem.eql(u8, m.name, name)) return i;
    }
    return null;
}

fn writeXmlEscaped(arena: Allocator, out: *std.ArrayList(u8), text: []const u8) !void {
    for (text) |ch| switch (ch) {
        '&' => try out.appendSlice(arena, "&amp;"),
        '<' => try out.appendSlice(arena, "&lt;"),
        '>' => try out.appendSlice(arena, "&gt;"),
        '"' => try out.appendSlice(arena, "&quot;"),
        '\'' => try out.appendSlice(arena, "&#x27;"),
        else => try out.append(arena, ch),
    };
}

fn areMetricsCorrelated(pairs: []const CorrPair, a: usize, b: usize) bool {
    for (pairs) |p| {
        if ((p.a == a and p.b == b) or (p.a == b and p.b == a)) return true;
    }
    return false;
}

fn writeParetoSvg(
    arena: Allocator,
    out: *std.ArrayList(u8),
    ds: Dataset,
    frontier: []const usize,
    dominated_by: []const ?usize,
    rec_idx: ?usize,
    corr_info: CorrInfo,
    opts: Options,
) !void {
    if (ds.metrics.len < 2) return error.SvgNeedsTwoMetrics;

    const xi: usize = if (opts.svg_x) |name|
        findMetricIndex(ds.metrics, name) orelse return error.UnknownAxisMetric
    else
        0;
    const yi: usize = if (opts.svg_y) |name|
        findMetricIndex(ds.metrics, name) orelse return error.UnknownAxisMetric
    else blk: {
        // Prefer the first metric not strongly correlated with X so the 2D plot shows a real tradeoff.
        for (0..ds.metrics.len) |j| {
            if (j == xi) continue;
            if (!areMetricsCorrelated(corr_info.pairs, xi, j)) break :blk j;
        }
        break :blk if (xi == 0) 1 else 0;
    };
    if (xi == yi) return error.DuplicateAxisMetric;

    const mx = ds.metrics[xi];
    const my = ds.metrics[yi];
    const cands = ds.candidates;

    var x_lo = cands[0].values[xi].value;
    var x_hi = x_lo;
    var y_lo = cands[0].values[yi].value;
    var y_hi = y_lo;
    for (cands[1..]) |c| {
        x_lo = @min(x_lo, c.values[xi].value);
        x_hi = @max(x_hi, c.values[xi].value);
        y_lo = @min(y_lo, c.values[yi].value);
        y_hi = @max(y_hi, c.values[yi].value);
    }
    if (mx.min) |v| {
        x_lo = @min(x_lo, v);
        x_hi = @max(x_hi, v);
    }
    if (mx.max) |v| {
        x_lo = @min(x_lo, v);
        x_hi = @max(x_hi, v);
    }
    if (my.min) |v| {
        y_lo = @min(y_lo, v);
        y_hi = @max(y_hi, v);
    }
    if (my.max) |v| {
        y_lo = @min(y_lo, v);
        y_hi = @max(y_hi, v);
    }

    const x_span = if (@abs(x_hi - x_lo) > 1e-12) x_hi - x_lo else 1.0;
    const y_span = if (@abs(y_hi - y_lo) > 1e-12) y_hi - y_lo else 1.0;
    x_lo -= x_span * 0.1;
    x_hi += x_span * 0.1;
    y_lo -= y_span * 0.1;
    y_hi += y_span * 0.1;

    const w: usize = 60;
    const h_rows: usize = 15;
    const h: f64 = @floatFromInt(h_rows * 2); // 30 half-block px = 15 rows
    const left: f64 = 6.0;
    const right: f64 = 2.0;
    const top: f64 = 5.0; // starts cleanly below rows 0 (title) and 1 (y-label + legend)
    const bottom: f64 = 4.0; // leaves rows 13 (x ticks) and 14 (x label) clean
    const pw: f64 = @as(f64, @floatFromInt(w)) - left - right;
    const ph: f64 = h - top - bottom;

    const SvgMap = struct {
        left: f64,
        top: f64,
        pw: f64,
        ph: f64,
        x_lo: f64,
        x_hi: f64,
        y_lo: f64,
        y_hi: f64,

        fn sx(s: @This(), v: f64) f64 {
            return s.left + (v - s.x_lo) / (s.x_hi - s.x_lo) * s.pw;
        }
        fn sy(s: @This(), v: f64) f64 {
            return s.top + (1.0 - (v - s.y_lo) / (s.y_hi - s.y_lo)) * s.ph;
        }
    };
    const m: SvgMap = .{ .left = left, .top = top, .pw = pw, .ph = ph, .x_lo = x_lo, .x_hi = x_hi, .y_lo = y_lo, .y_hi = y_hi };

    // Exact 1-col x 2-half-block-row cell coordinates so Sairen's cell-mode
    // SVG renderer keeps every stroke crisp and every glyph collision-free.
    try out.print(arena, "\n```svg\n<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 {d} {d:.0}\">\n", .{ w, h });

    // Row 0: title.
    try out.appendSlice(arena, "<text x=\"1\" y=\"1.0\" dominant-baseline=\"middle\" fill=\"#e2e8f0\" font-weight=\"bold\">");
    try writeXmlEscaped(arena, out, mx.name);
    try out.appendSlice(arena, " vs ");
    try writeXmlEscaped(arena, out, my.name);
    try out.appendSlice(arena, "</text>\n");

    // Row 1: Y-axis caption on left, spaced legend on right.
    try out.appendSlice(arena, "<text x=\"6\" y=\"3.0\" dominant-baseline=\"middle\" fill=\"#94a3b8\">");
    try writeXmlEscaped(arena, out, my.name);
    if (my.unit.len != 0) {
        try out.appendSlice(arena, " (");
        try writeXmlEscaped(arena, out, my.unit);
        try out.appendSlice(arena, ")");
    }
    try out.appendSlice(arena, "</text>\n");

    try out.appendSlice(arena, "<circle cx=\"33.5\" cy=\"3.0\" r=\"0.8\" fill=\"#22c55e\"/><text x=\"35\" y=\"3.0\" dominant-baseline=\"middle\" fill=\"#cbd5e1\">rec</text>\n");
    try out.appendSlice(arena, "<circle cx=\"39.5\" cy=\"3.0\" r=\"0.8\" fill=\"#38bdf8\"/><text x=\"41\" y=\"3.0\" dominant-baseline=\"middle\" fill=\"#cbd5e1\">fr</text>\n");
    try out.appendSlice(arena, "<circle cx=\"44.5\" cy=\"3.0\" r=\"0.7\" fill=\"#64748b\"/><text x=\"46\" y=\"3.0\" dominant-baseline=\"middle\" fill=\"#cbd5e1\">drop</text>\n");
    try out.appendSlice(arena, "<circle cx=\"51.5\" cy=\"3.0\" r=\"0.7\" fill=\"#ef4444\"/><text x=\"53\" y=\"3.0\" dominant-baseline=\"middle\" fill=\"#cbd5e1\">over</text>\n");

    // Quiet midpoint cross-grid.
    const x_mid = (x_lo + x_hi) * 0.5;
    const y_mid = (y_lo + y_hi) * 0.5;
    try out.print(arena, "<line x1=\"{d:.1}\" y1=\"{d:.1}\" x2=\"{d:.1}\" y2=\"{d:.1}\" stroke=\"#64748b\" stroke-opacity=\"0.28\" stroke-width=\"0.6\"/>\n", .{ left, m.sy(y_mid), left + pw, m.sy(y_mid) });
    try out.print(arena, "<line x1=\"{d:.1}\" y1=\"{d:.1}\" x2=\"{d:.1}\" y2=\"{d:.1}\" stroke=\"#64748b\" stroke-opacity=\"0.28\" stroke-width=\"0.6\"/>\n", .{ m.sx(x_mid), top, m.sx(x_mid), top + ph });

    // Clean L-axes.
    try out.print(arena, "<line x1=\"{d:.1}\" y1=\"{d:.1}\" x2=\"{d:.1}\" y2=\"{d:.1}\" stroke=\"#64748b\" stroke-width=\"0.9\"/>\n", .{ left, top + ph, left + pw, top + ph });
    try out.print(arena, "<line x1=\"{d:.1}\" y1=\"{d:.1}\" x2=\"{d:.1}\" y2=\"{d:.1}\" stroke=\"#64748b\" stroke-width=\"0.9\"/>\n", .{ left, top, left, top + ph });

    // 3 crisp Y ticks (top, mid, bottom) right-aligned in cols 0..4.
    const y_ticks = [_]struct { val: f64, row: usize }{
        .{ .val = y_hi, .row = 2 },
        .{ .val = y_mid, .row = 7 },
        .{ .val = y_lo, .row = 12 },
    };
    for (y_ticks) |t| {
        try out.print(arena, "<text x=\"5\" y=\"{d:.1}\" text-anchor=\"end\" dominant-baseline=\"middle\" fill=\"#94a3b8\">", .{@as(f64, @floatFromInt(t.row * 2 + 1))});
        try writeCleanFloat(arena, out, t.val);
        try out.appendSlice(arena, "</text>\n");
    }

    // 3 crisp X ticks on row 13.
    try out.print(arena, "<text x=\"{d:.1}\" y=\"27.0\" text-anchor=\"start\" dominant-baseline=\"middle\" fill=\"#94a3b8\">", .{left});
    try writeCleanFloat(arena, out, x_lo);
    try out.appendSlice(arena, "</text>\n");
    try out.print(arena, "<text x=\"{d:.1}\" y=\"27.0\" text-anchor=\"middle\" dominant-baseline=\"middle\" fill=\"#94a3b8\">", .{left + pw * 0.5});
    try writeCleanFloat(arena, out, x_mid);
    try out.appendSlice(arena, "</text>\n");
    try out.print(arena, "<text x=\"{d:.1}\" y=\"27.0\" text-anchor=\"end\" dominant-baseline=\"middle\" fill=\"#94a3b8\">", .{left + pw});
    try writeCleanFloat(arena, out, x_hi);
    try out.appendSlice(arena, "</text>\n");

    // X-axis label on row 14 (compact single gap below ticks).
    try out.print(arena, "<text x=\"{d:.1}\" y=\"29.0\" text-anchor=\"middle\" dominant-baseline=\"middle\" fill=\"#cbd5e1\">", .{left + pw * 0.5});
    try writeXmlEscaped(arena, out, mx.name);
    if (mx.unit.len != 0) {
        try out.appendSlice(arena, " (");
        try writeXmlEscaped(arena, out, mx.unit);
        try out.print(arena, ", {t} better)</text>\n", .{mx.dir});
    } else {
        try out.print(arena, " ({t} better)</text>\n", .{mx.dir});
    }

    // Hard-limit dashed lines on plotted axes.
    var occupied: [h_rows][w]bool = @splat(@splat(false));
    const reserve = struct {
        fn box(occ: *[h_rows][w]bool, r: usize, c0: usize, c1: usize) void {
            if (r >= h_rows) return;
            const lo = @min(c0, w);
            const hi = @min(c1, w);
            for (lo..hi) |c| occ[r][c] = true;
        }
        fn free(occ: *const [h_rows][w]bool, r: usize, c0: isize, len: usize) bool {
            if (r < 2 or r > 12) return false;
            if (c0 < 7 or c0 + @as(isize, @intCast(len)) > @as(isize, @intCast(w - 1))) return false;
            const start: usize = @intCast(c0);
            for (start..start + len) |c| if (occ[r][c]) return false;
            return true;
        }
    };
    // Reserve rows 0..1 and 13..15 and left tick gutter.
    for (0..2) |r| reserve.box(&occupied, r, 0, w);
    for (13..h_rows) |r| reserve.box(&occupied, r, 0, w);
    for (2..13) |r| reserve.box(&occupied, r, 0, 7);

    if (mx.max) |lim| {
        const xx = m.sx(lim);
        try out.print(arena, "<line x1=\"{d:.1}\" y1=\"{d:.1}\" x2=\"{d:.1}\" y2=\"{d:.1}\" stroke=\"#f59e0b\" stroke-width=\"0.9\" stroke-dasharray=\"2 2\"/>\n", .{ xx, top, xx, top + ph });
    }
    if (mx.min) |lim| {
        const xx = m.sx(lim);
        try out.print(arena, "<line x1=\"{d:.1}\" y1=\"{d:.1}\" x2=\"{d:.1}\" y2=\"{d:.1}\" stroke=\"#f59e0b\" stroke-width=\"0.9\" stroke-dasharray=\"2 2\"/>\n", .{ xx, top, xx, top + ph });
    }
    if (my.max) |lim| {
        const yy = m.sy(lim);
        try out.print(arena, "<line x1=\"{d:.1}\" y1=\"{d:.1}\" x2=\"{d:.1}\" y2=\"{d:.1}\" stroke=\"#f59e0b\" stroke-width=\"0.9\" stroke-dasharray=\"2 2\"/>\n", .{ left, yy, left + pw, yy });
        const lr: usize = @min(12, @max(2, @as(usize, @intFromFloat(@floor(yy / 2.0)))));
        var buf: [24]u8 = undefined;
        var lstr: std.ArrayList(u8) = .empty;
        lstr.appendSlice(arena, "max ") catch {};
        writeCleanFloat(arena, &lstr, lim) catch {};
        _ = &buf;
        if (lstr.items.len < w - 8) {
            const c0 = w - 2 - lstr.items.len;
            try out.print(arena, "<text x=\"{d}\" y=\"{d:.1}\" text-anchor=\"end\" dominant-baseline=\"middle\" fill=\"#f59e0b\">{s}</text>\n", .{ w - 2, @as(f64, @floatFromInt(lr * 2 + 1)), lstr.items });
            reserve.box(&occupied, lr, c0, w - 1);
        }
    }
    if (my.min) |lim| {
        const yy = m.sy(lim);
        try out.print(arena, "<line x1=\"{d:.1}\" y1=\"{d:.1}\" x2=\"{d:.1}\" y2=\"{d:.1}\" stroke=\"#f59e0b\" stroke-width=\"0.9\" stroke-dasharray=\"2 2\"/>\n", .{ left, yy, left + pw, yy });
        const lr: usize = @min(12, @max(2, @as(usize, @intFromFloat(@floor(yy / 2.0)))));
        var lstr: std.ArrayList(u8) = .empty;
        lstr.appendSlice(arena, "min ") catch {};
        writeCleanFloat(arena, &lstr, lim) catch {};
        if (lstr.items.len < w - 8) {
            const c0 = w - 2 - lstr.items.len;
            try out.print(arena, "<text x=\"{d}\" y=\"{d:.1}\" text-anchor=\"end\" dominant-baseline=\"middle\" fill=\"#f59e0b\">{s}</text>\n", .{ w - 2, @as(f64, @floatFromInt(lr * 2 + 1)), lstr.items });
            reserve.box(&occupied, lr, c0, w - 1);
        }
    }

    // Pareto frontier curve (sorted by X ascending).
    if (frontier.len >= 2) {
        const sorted = try arena.dupe(usize, frontier);
        for (0..sorted.len) |a| {
            for (a + 1..sorted.len) |b| {
                if (cands[sorted[b]].values[xi].value < cands[sorted[a]].values[xi].value) {
                    const tmp = sorted[a];
                    sorted[a] = sorted[b];
                    sorted[b] = tmp;
                }
            }
        }
        try out.appendSlice(arena, "<polyline fill=\"none\" stroke=\"#38bdf8\" stroke-width=\"1.3\" stroke-linejoin=\"round\" stroke-linecap=\"round\" points=\"");
        for (sorted, 0..) |fi, si| {
            if (si != 0) try out.append(arena, ' ');
            try out.print(arena, "{d:.1},{d:.1}", .{ m.sx(cands[fi].values[xi].value), m.sy(cands[fi].values[yi].value) });
        }
        try out.appendSlice(arena, "\"/>\n");
    }

    // Draw dots first and reserve their cells so labels never cover a dot.
    for (0..2) |pass| {
        for (cands, 0..) |c, ci| {
            const is_front = c.eligible and dominated_by[ci] == null;
            if ((pass == 0 and is_front) or (pass == 1 and !is_front)) continue;
            const is_rec = rec_idx != null and ci == rec_idx.?;
            const px = m.sx(c.values[xi].value);
            const py = m.sy(c.values[yi].value);
            const fill: []const u8 = if (!c.eligible) "#ef4444" else if (is_rec) "#22c55e" else if (is_front) "#38bdf8" else "#64748b";
            const r: f64 = if (is_rec) 1.15 else if (is_front) 0.9 else 0.75;
            try out.print(arena, "<circle cx=\"{d:.1}\" cy=\"{d:.1}\" r=\"{d:.2}\" fill=\"{s}\"/>\n", .{ px, py, r, fill });
            const dc: usize = @min(w - 1, @as(usize, @intFromFloat(@max(0.0, @floor(px)))));
            const dr: usize = @min(h_rows - 1, @as(usize, @intFromFloat(@max(0.0, @floor(py / 2.0)))));
            reserve.box(&occupied, dr, dc -| 1, dc + 2);
        }
    }

    // Place labels (recommended & frontier first) with row collision avoidance.
    for (0..2) |pass| {
        for (cands, 0..) |c, ci| {
            const is_front = c.eligible and dominated_by[ci] == null;
            if ((pass == 0 and !is_front) or (pass == 1 and is_front)) continue;
            const is_rec = rec_idx != null and ci == rec_idx.?;
            const px = m.sx(c.values[xi].value);
            const py = m.sy(c.values[yi].value);
            const dc: isize = @intFromFloat(@floor(px));
            const dr: isize = @intFromFloat(@floor(py / 2.0));
            const label = if (c.name.len <= 10) c.name else c.name[0..10];
            const len = label.len;

            const Slot = struct { row: isize, col: isize };
            const tries = [_]Slot{
                .{ .row = dr, .col = dc + 2 },
                .{ .row = dr, .col = dc - @as(isize, @intCast(len)) - 1 },
                .{ .row = dr - 1, .col = dc + 1 },
                .{ .row = dr + 1, .col = dc + 1 },
                .{ .row = dr - 1, .col = dc - @as(isize, @intCast(len)) },
                .{ .row = dr + 1, .col = dc - @as(isize, @intCast(len)) },
            };
            var picked: ?Slot = null;
            for (tries) |s| {
                if (s.row >= 2 and s.row <= 12 and reserve.free(&occupied, @intCast(s.row), s.col, len)) {
                    picked = s;
                    break;
                }
            }
            const slot = picked orelse continue;
            const sr: usize = @intCast(slot.row);
            const sc: usize = @intCast(slot.col);
            reserve.box(&occupied, sr, sc, sc + len + 1);

            const text_fill: []const u8 = if (is_rec) "#86efac" else if (is_front) "#bae6fd" else if (!c.eligible) "#fca5a5" else "#94a3b8";
            const weight: []const u8 = if (is_rec) " font-weight=\"bold\"" else "";
            try out.print(arena, "<text x=\"{d}\" y=\"{d:.1}\" dominant-baseline=\"middle\" fill=\"{s}\"{s}>", .{ sc, @as(f64, @floatFromInt(sr * 2 + 1)), text_fill, weight });
            try writeXmlEscaped(arena, out, label);
            try out.appendSlice(arena, "</text>\n");
        }
    }

    try out.appendSlice(arena, "</svg>\n```\n");
}

test "svg emits a valid Pareto frontier curve and skips correlated default Y axis" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const input =
        \\metric latency lower ms max=150
        \\metric throughput higher req/s
        \\metric memory lower MB max=64
        \\baseline 142.0±3.1 720±15 28.0±0.5
        \\exp1 98.2±1.5 1050±20 38.0±0.6 ref=autoresearch/router-exp1
        \\exp2 110.0±2.0 940±18 28.4±0.5 ref=autoresearch/router-exp2
        \\exp3 115.0±2.0 890±15 31.0±0.5
        \\exp4 90.0±1.0 1120±20 70.0±1.0
        \\
    ;
    const report = try analyze(a, input, .{ .svg = true });
    try t.expect(std.mem.find(u8, report, "```svg\n<svg") != null);
    try t.expect(std.mem.find(u8, report, "viewBox=\"0 0 60 30\"") != null);
    try t.expect(std.mem.find(u8, report, "latency vs memory") != null);
    try t.expect(std.mem.find(u8, report, "rotate(") == null);
    try t.expect(std.mem.find(u8, report, "<polyline") != null);
    try t.expect(std.mem.find(u8, report, "max 64</text>") != null);
    try t.expect(std.mem.find(u8, report, "</svg>\n```") != null);

    // Explicit --x/--y overrides default axis choice.
    const explicit = try analyze(a, input, .{ .svg = true, .svg_x = "memory", .svg_y = "throughput" });
    try t.expect(std.mem.find(u8, explicit, "memory vs throughput") != null);
    try t.expectError(error.DuplicateAxisMetric, analyze(a, input, .{ .svg = true, .svg_x = "latency", .svg_y = "latency" }));
}

const Vec3 = [3]f64;
const Color = [3]f64;

const ObjVertex = struct {
    pos: Vec3,
    col: Color,
};

const ObjStats = struct {
    vertices: usize,
    triangles: usize,
    axes: [3]usize,
};

const ObjMesh = struct {
    arena: Allocator,
    verts: std.ArrayList(ObjVertex) = .empty,
    faces: std.ArrayList([3]usize) = .empty,

    fn addVertex(self: *ObjMesh, pos: Vec3, col: Color) !usize {
        const idx = self.verts.items.len;
        const safe_pos: Vec3 = .{
            cleanCoord(pos[0]),
            cleanCoord(pos[1]),
            cleanCoord(pos[2]),
        };
        const safe_col: Color = .{
            std.math.clamp(if (std.math.isFinite(col[0])) col[0] else 0.0, 0.0, 1.0),
            std.math.clamp(if (std.math.isFinite(col[1])) col[1] else 0.0, 0.0, 1.0),
            std.math.clamp(if (std.math.isFinite(col[2])) col[2] else 0.0, 0.0, 1.0),
        };
        try self.verts.append(self.arena, .{ .pos = safe_pos, .col = safe_col });
        return idx;
    }

    fn addTri(self: *ObjMesh, a: usize, b: usize, c: usize) !void {
        try self.faces.append(self.arena, .{ a, b, c });
    }

    fn addRod(self: *ObjMesh, a: Vec3, b: Vec3, radius: f64, col: Color) !void {
        const d = vecSub(b, a);
        const len = vecLen(d);
        if (!std.math.isFinite(len) or len <= 1e-9) return;
        const dir = vecScale(d, 1.0 / len);
        const ref: Vec3 = if (@abs(dir[2]) < 0.9) .{ 0.0, 0.0, 1.0 } else .{ 1.0, 0.0, 0.0 };
        const raw_u = vecCross(dir, ref);
        const u_len = vecLen(raw_u);
        if (!std.math.isFinite(u_len) or u_len <= 1e-9) return;
        const u = vecScale(raw_u, 1.0 / u_len);
        const v = vecCross(dir, u);

        const offsets = [4]Vec3{
            vecScale(u, radius),
            vecScale(v, radius),
            vecScale(u, -radius),
            vecScale(v, -radius),
        };
        var av: [4]usize = undefined;
        var bv: [4]usize = undefined;
        for (0..4) |k| {
            av[k] = try self.addVertex(vecAdd(a, offsets[k]), col);
            bv[k] = try self.addVertex(vecAdd(b, offsets[k]), col);
        }
        for (0..4) |k| {
            const kn = (k + 1) % 4;
            try self.addTri(av[k], av[kn], bv[kn]);
            try self.addTri(av[k], bv[kn], bv[k]);
        }
        // End caps keep rods closed.
        try self.addTri(av[0], av[2], av[1]);
        try self.addTri(av[0], av[3], av[2]);
        try self.addTri(bv[0], bv[1], bv[2]);
        try self.addTri(bv[0], bv[2], bv[3]);
    }

    fn addOctahedron(self: *ObjMesh, center: Vec3, radius: f64, col: Color) !void {
        const px = try self.addVertex(.{ center[0] + radius, center[1], center[2] }, col);
        const nx = try self.addVertex(.{ center[0] - radius, center[1], center[2] }, col);
        const py = try self.addVertex(.{ center[0], center[1] + radius, center[2] }, col);
        const ny = try self.addVertex(.{ center[0], center[1] - radius, center[2] }, col);
        const pz = try self.addVertex(.{ center[0], center[1], center[2] + radius }, col);
        const nz = try self.addVertex(.{ center[0], center[1], center[2] - radius }, col);

        // Top hemisphere (+Z).
        try self.addTri(pz, px, py);
        try self.addTri(pz, py, nx);
        try self.addTri(pz, nx, ny);
        try self.addTri(pz, ny, px);
        // Bottom hemisphere (-Z).
        try self.addTri(nz, py, px);
        try self.addTri(nz, nx, py);
        try self.addTri(nz, ny, nx);
        try self.addTri(nz, px, ny);
    }
};

fn cleanCoord(v: f64) f64 {
    if (!std.math.isFinite(v) or @abs(v) < 1e-9) return 0.0;
    return v;
}

fn vecSub(a: Vec3, b: Vec3) Vec3 {
    return .{ a[0] - b[0], a[1] - b[1], a[2] - b[2] };
}

fn vecAdd(a: Vec3, b: Vec3) Vec3 {
    return .{ a[0] + b[0], a[1] + b[1], a[2] + b[2] };
}

fn vecScale(a: Vec3, s: f64) Vec3 {
    return .{ a[0] * s, a[1] * s, a[2] * s };
}

fn vecCross(a: Vec3, b: Vec3) Vec3 {
    return .{
        a[1] * b[2] - a[2] * b[1],
        a[2] * b[0] - a[0] * b[2],
        a[0] * b[1] - a[1] * b[0],
    };
}

fn vecLen(a: Vec3) f64 {
    return @sqrt(a[0] * a[0] + a[1] * a[1] + a[2] * a[2]);
}

fn normCoord(val: f64, lo: f64, hi: f64) f64 {
    const span = hi - lo;
    if (!std.math.isFinite(span) or @abs(span) <= 1e-12) return 0.0;
    const t = (val - lo) / span;
    return std.math.clamp(t * 2.0 - 1.0, -1.0, 1.0);
}

fn frontierSurfaceColor(nz: f64) Color {
    const t = std.math.clamp((nz + 1.0) * 0.5, 0.0, 1.0);
    return .{
        0.12 + 0.10 * (1.0 - t),
        0.62 + 0.25 * t,
        0.92 - 0.30 * t,
    };
}

fn pickObjAxes(metrics: []const Metric, pairs: []const CorrPair, opts: Options) ![3]usize {
    if (metrics.len < 3) return error.ObjNeedsThreeMetrics;

    var axes: [3]?usize = .{ null, null, null };
    const names = [3]?[]const u8{ opts.svg_x, opts.svg_y, opts.svg_z };
    for (names, 0..) |maybe_name, slot| {
        if (maybe_name) |name| {
            const idx = findMetricIndex(metrics, name) orelse return error.UnknownAxisMetric;
            for (0..slot) |prev| {
                if (axes[prev] != null and axes[prev].? == idx) return error.DuplicateAxisMetric;
            }
            axes[slot] = idx;
        }
    }

    // Fill unset slots: pick first unused (0 when available) for X, then prefer uncorrelated axes.
    for (0..3) |slot| {
        if (axes[slot] != null) continue;
        var chosen: ?usize = null;
        // First pass: prefer a metric not correlated with any already-chosen axis.
        for (0..metrics.len) |j| {
            var used = false;
            var corr = false;
            for (axes) |a| {
                const ai = a orelse continue;
                if (ai == j) {
                    used = true;
                    break;
                }
                if (areMetricsCorrelated(pairs, ai, j)) corr = true;
            }
            if (!used and !corr) {
                chosen = j;
                break;
            }
        }
        // Second pass: fill remaining slot in order.
        if (chosen == null) {
            for (0..metrics.len) |j| {
                var used = false;
                for (axes) |a| {
                    if (a != null and a.? == j) {
                        used = true;
                        break;
                    }
                }
                if (!used) {
                    chosen = j;
                    break;
                }
            }
        }
        axes[slot] = chosen.?;
    }

    const xi = axes[0].?;
    const yi = axes[1].?;
    const zi = axes[2].?;
    if (xi == yi or xi == zi or yi == zi) return error.DuplicateAxisMetric;
    return .{ xi, yi, zi };
}

const Tri2 = struct { a: usize, b: usize, c: usize };
const Edge2 = struct { u: usize, v: usize };

fn orient2d(a: [2]f64, b: [2]f64, c: [2]f64) f64 {
    return (b[0] - a[0]) * (c[1] - a[1]) - (b[1] - a[1]) * (c[0] - a[0]);
}

fn makeCCWTri(pts: []const [2]f64, a: usize, b: usize, c: usize) Tri2 {
    if (orient2d(pts[a], pts[b], pts[c]) < 0.0) return .{ .a = a, .b = c, .c = b };
    return .{ .a = a, .b = b, .c = c };
}

fn inCircumcircle(pts: []const [2]f64, tri: Tri2, p: [2]f64) bool {
    const a = pts[tri.a];
    const b = pts[tri.b];
    const c = pts[tri.c];
    const ax = a[0] - p[0];
    const ay = a[1] - p[1];
    const bx = b[0] - p[0];
    const by = b[1] - p[1];
    const cx = c[0] - p[0];
    const cy = c[1] - p[1];
    const a2 = ax * ax + ay * ay;
    const b2 = bx * bx + by * by;
    const c2 = cx * cx + cy * cy;
    const det = ax * (by * c2 - b2 * cy) - ay * (bx * c2 - b2 * cx) + a2 * (bx * cy - by * cx);
    return std.math.isFinite(det) and det > 1e-12;
}

fn sameUnorderedEdge(e1: Edge2, e2: Edge2) bool {
    return (e1.u == e2.u and e1.v == e2.v) or (e1.u == e2.v and e1.v == e2.u);
}

/// 2D Bowyer-Watson Delaunay triangulation over unique normalized XY points.
/// Returns non-degenerate triangles referencing indices into `uniq_pts`.
fn delaunay2D(arena: Allocator, uniq_pts: []const [2]f64) ![]Tri2 {
    const n = uniq_pts.len;
    if (n < 3) return &.{};

    var pts = try arena.alloc([2]f64, n + 3);
    @memcpy(pts[0..n], uniq_pts);
    // Super-triangle comfortably enclosing [-1, 1]^2 (CCW orientation).
    const s0 = n;
    const s1 = n + 1;
    const s2 = n + 2;
    pts[s0] = .{ -10.0, -10.0 };
    pts[s1] = .{ 20.0, -10.0 };
    pts[s2] = .{ 0.0, 20.0 };

    var tris: std.ArrayList(Tri2) = .empty;
    try tris.append(arena, makeCCWTri(pts, s0, s1, s2));

    var bad_flags: std.ArrayList(bool) = .empty;
    var bad_edges: std.ArrayList(Edge2) = .empty;
    var next_tris: std.ArrayList(Tri2) = .empty;

    for (0..n) |pi| {
        const p = pts[pi];
        bad_flags.clearRetainingCapacity();
        bad_edges.clearRetainingCapacity();
        next_tris.clearRetainingCapacity();

        var bad_count: usize = 0;
        for (tris.items) |tri| {
            const is_bad = inCircumcircle(pts, tri, p);
            try bad_flags.append(arena, is_bad);
            if (is_bad) {
                bad_count += 1;
                try bad_edges.append(arena, .{ .u = tri.a, .v = tri.b });
                try bad_edges.append(arena, .{ .u = tri.b, .v = tri.c });
                try bad_edges.append(arena, .{ .u = tri.c, .v = tri.a });
            }
        }
        if (bad_count == 0) continue;

        for (tris.items, 0..) |tri, ti| {
            if (!bad_flags.items[ti]) try next_tris.append(arena, tri);
        }

        // Keep only cavity boundary edges (edges appearing exactly once among bad triangles).
        for (bad_edges.items, 0..) |edge, ei| {
            var shared = false;
            for (bad_edges.items, 0..) |other, oj| {
                if (ei == oj) continue;
                if (sameUnorderedEdge(edge, other)) {
                    shared = true;
                    break;
                }
            }
            if (!shared) {
                try next_tris.append(arena, makeCCWTri(pts, edge.u, edge.v, pi));
            }
        }

        std.mem.swap(std.ArrayList(Tri2), &tris, &next_tris);
    }

    // Discard triangles touching the super-triangle or with near-zero area.
    var result: std.ArrayList(Tri2) = .empty;
    for (tris.items) |tri| {
        if (tri.a >= n or tri.b >= n or tri.c >= n) continue;
        if (@abs(orient2d(uniq_pts[tri.a], uniq_pts[tri.b], uniq_pts[tri.c])) <= 1e-12) continue;
        try result.append(arena, tri);
    }
    return result.items;
}

fn addUniqueEdge(arena: Allocator, edges: *std.ArrayList(Edge2), a: usize, b: usize) !void {
    const u = @min(a, b);
    const v = @max(a, b);
    if (u == v) return;
    for (edges.items) |e| {
        if (e.u == u and e.v == v) return;
    }
    try edges.append(arena, .{ .u = u, .v = v });
}

fn writeParetoObj(
    arena: Allocator,
    out: *std.ArrayList(u8),
    ds: Dataset,
    frontier: []const usize,
    dominated_by: []const ?usize,
    rec_idx: ?usize,
    corr_info: CorrInfo,
    opts: Options,
) !ObjStats {
    const axes = try pickObjAxes(ds.metrics, corr_info.pairs, opts);
    const mx = ds.metrics[axes[0]];
    const my = ds.metrics[axes[1]];
    const mz = ds.metrics[axes[2]];
    const cands = ds.candidates;

    var lo: [3]f64 = .{ cands[0].values[axes[0]].value, cands[0].values[axes[1]].value, cands[0].values[axes[2]].value };
    var hi: [3]f64 = lo;
    for (cands[1..]) |c| {
        inline for (0..3) |k| {
            const val = c.values[axes[k]].value;
            lo[k] = @min(lo[k], val);
            hi[k] = @max(hi[k], val);
        }
    }

    const norm_pts = try arena.alloc(Vec3, cands.len);
    for (cands, 0..) |c, ci| {
        norm_pts[ci] = .{
            normCoord(c.values[axes[0]].value, lo[0], hi[0]),
            normCoord(c.values[axes[1]].value, lo[1], hi[1]),
            normCoord(c.values[axes[2]].value, lo[2], hi[2]),
        };
    }

    var mesh: ObjMesh = .{ .arena = arena };

    // 1. Double-sided triangulated Pareto frontier surface mesh + crisp wireframe rods.
    if (frontier.len >= 2) {
        var surf_verts = try arena.alloc(usize, frontier.len);
        for (frontier, 0..) |ci, fi_pos| {
            const p = norm_pts[ci];
            surf_verts[fi_pos] = try mesh.addVertex(p, frontierSurfaceColor(p[2]));
        }

        var unique_edges: std.ArrayList(Edge2) = .empty;
        var emitted_surface = false;

        if (frontier.len >= 3) {
            var xy_pts: std.ArrayList([2]f64) = .empty;
            var uniq_fi: std.ArrayList(usize) = .empty;
            for (frontier, 0..) |ci, fi_pos| {
                const p = norm_pts[ci];
                var dup: ?usize = null;
                for (xy_pts.items, 0..) |ex, ui| {
                    if (@abs(ex[0] - p[0]) <= 1e-9 and @abs(ex[1] - p[1]) <= 1e-9) {
                        dup = ui;
                        break;
                    }
                }
                if (dup) |ui| {
                    const prev_ci = frontier[uniq_fi.items[ui]];
                    if (p[2] > norm_pts[prev_ci][2]) {
                        uniq_fi.items[ui] = fi_pos;
                        xy_pts.items[ui] = .{ p[0], p[1] };
                    }
                } else {
                    try xy_pts.append(arena, .{ p[0], p[1] });
                    try uniq_fi.append(arena, fi_pos);
                }
            }

            if (xy_pts.items.len >= 3) {
                const tris = try delaunay2D(arena, xy_pts.items);
                if (tris.len > 0) {
                    emitted_surface = true;
                    for (tris) |tri| {
                        const fa = uniq_fi.items[tri.a];
                        const fb = uniq_fi.items[tri.b];
                        const fc = uniq_fi.items[tri.c];
                        const va = surf_verts[fa];
                        const vb = surf_verts[fb];
                        const vc = surf_verts[fc];
                        try mesh.addTri(va, vb, vc);
                        try mesh.addTri(va, vc, vb); // back face
                        try addUniqueEdge(arena, &unique_edges, fa, fb);
                        try addUniqueEdge(arena, &unique_edges, fb, fc);
                        try addUniqueEdge(arena, &unique_edges, fc, fa);
                    }
                }
            }
        }

        // Fallback for 2 frontier points or strictly collinear/coincident XY points.
        if (!emitted_surface) {
            const SortCtx = struct {
                pts: []const Vec3,
                fr: []const usize,
            };
            const order = try arena.alloc(usize, frontier.len);
            for (0..frontier.len) |k| order[k] = k;
            std.mem.sort(usize, order, SortCtx{ .pts = norm_pts, .fr = frontier }, struct {
                fn lessThan(ctx: SortCtx, a: usize, b: usize) bool {
                    const pa = ctx.pts[ctx.fr[a]];
                    const pb = ctx.pts[ctx.fr[b]];
                    if (pa[0] != pb[0]) return pa[0] < pb[0];
                    if (pa[1] != pb[1]) return pa[1] < pb[1];
                    return pa[2] < pb[2];
                }
            }.lessThan);
            for (0..order.len - 1) |k| {
                try addUniqueEdge(arena, &unique_edges, order[k], order[k + 1]);
            }
        }

        const wire_col: Color = .{ 0.55, 0.88, 1.0 };
        for (unique_edges.items) |edge| {
            try mesh.addRod(norm_pts[frontier[edge.u]], norm_pts[frontier[edge.v]], 0.016, wire_col);
        }
    }

    // 2. Axis rods at (-1.05, -1.05, -1.05) + 2 faint floor back edges.
    const axis_col: Color = .{ 0.48, 0.55, 0.65 };
    const floor_col: Color = .{ 0.30, 0.36, 0.45 };
    const lo_e: f64 = -1.05;
    const hi_e: f64 = 1.05;
    try mesh.addRod(.{ lo_e, lo_e, lo_e }, .{ hi_e, lo_e, lo_e }, 0.014, axis_col);
    try mesh.addRod(.{ lo_e, lo_e, lo_e }, .{ lo_e, hi_e, lo_e }, 0.014, axis_col);
    try mesh.addRod(.{ lo_e, lo_e, lo_e }, .{ lo_e, lo_e, hi_e }, 0.014, axis_col);
    try mesh.addRod(.{ lo_e, hi_e, lo_e }, .{ hi_e, hi_e, lo_e }, 0.008, floor_col);
    try mesh.addRod(.{ hi_e, lo_e, lo_e }, .{ hi_e, hi_e, lo_e }, 0.008, floor_col);

    // 3. Vertical emerald drop rod from floor z=-1.05 up to the recommended point.
    if (rec_idx) |ri| {
        const rp = norm_pts[ri];
        try mesh.addRod(.{ rp[0], rp[1], lo_e }, rp, 0.015, .{ 0.20, 0.85, 0.48 });
    }

    // 4. Color-coded octahedron markers on every candidate.
    var dom_count: usize = 0;
    var over_count: usize = 0;
    for (cands, 0..) |c, ci| {
        const is_rec = rec_idx != null and ci == rec_idx.?;
        const is_front = c.eligible and dominated_by[ci] == null;
        if (!c.eligible) {
            over_count += 1;
            try mesh.addOctahedron(norm_pts[ci], 0.085, .{ 0.95, 0.30, 0.30 });
        } else if (is_rec) {
            try mesh.addOctahedron(norm_pts[ci], 0.13, .{ 0.18, 0.90, 0.50 });
        } else if (is_front) {
            try mesh.addOctahedron(norm_pts[ci], 0.075, .{ 0.35, 0.82, 0.98 });
        } else {
            dom_count += 1;
            try mesh.addOctahedron(norm_pts[ci], 0.06, .{ 0.55, 0.60, 0.68 });
        }
    }

    // 5. Write header comment, vertex-colored vertices, and 1-indexed triangles.
    try out.appendSlice(arena, "# Cinnamon m.tradeoff 3D Pareto frontier mesh\n");
    try out.appendSlice(arena, "# axes: ");
    const axis_metrics = [3]Metric{ mx, my, mz };
    const axis_labels = [3][]const u8{ "X", "Y", "Z" };
    for (axis_metrics, axis_labels, 0..) |m, lbl, k| {
        if (k != 0) try out.appendSlice(arena, ", ");
        try out.print(arena, "{s}={s}", .{ lbl, m.name });
        if (m.unit.len != 0) try out.print(arena, " [{s}]", .{m.unit});
        try out.print(arena, " ({t} better)", .{m.dir});
    }
    try out.append(arena, '\n');
    try out.print(arena, "# candidates: {d} (frontier: {d}, dominated: {d}, over-limit: {d}", .{
        cands.len,
        frontier.len,
        dom_count,
        over_count,
    });
    if (rec_idx) |ri| {
        try out.print(arena, ", recommended: {s}", .{cands[ri].name});
    } else {
        try out.appendSlice(arena, ", recommended: none");
    }
    try out.appendSlice(arena, ")\n");
    try out.appendSlice(arena, "# colors: surface cyan->emerald (Z), frontier rods light-cyan, rec green, frontier cyan, dominated slate, over-limit red\n");

    for (mesh.verts.items) |v| {
        try out.print(arena, "v {d:.5} {d:.5} {d:.5} {d:.3} {d:.3} {d:.3}\n", .{
            v.pos[0], v.pos[1], v.pos[2],
            v.col[0], v.col[1], v.col[2],
        });
    }
    for (mesh.faces.items) |f| {
        try out.print(arena, "f {d} {d} {d}\n", .{ f[0] + 1, f[1] + 1, f[2] + 1 });
    }

    return .{
        .vertices = mesh.verts.items.len,
        .triangles = mesh.faces.items.len,
        .axes = axes,
    };
}

test "obj exports vertex-colored 3D Pareto mesh and validates axis flags" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const input =
        \\metric latency lower ms max=150
        \\metric memory lower MB max=64
        \\metric accuracy higher % min=90
        \\baseline 140±2 30±0.5 92±0.1
        \\fast 90±1 50±0.5 93±0.1
        \\balanced 110±1 34±0.5 95±0.1
        \\accurate 130±1 40±0.5 98±0.1
        \\dom 135±1 55±0.5 91±0.1
        \\over 80±1 70±0.5 97±0.1
        \\
    ;

    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "input.txt", .data = input });
    const tmp_root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const input_path = try std.fs.path.join(a, &.{ tmp_root, "input.txt" });
    const obj_path = try std.fs.path.join(a, &.{ tmp_root, "pareto.obj" });

    // End-to-end run() writes the .obj file and prints the confirmation line.
    const run_res = try run(a, t.io, &.{ "--obj", obj_path, input_path });
    try t.expect(run_res.ok);
    try t.expect(std.mem.find(u8, run_res.text, "obj: ") != null);
    try t.expect(std.mem.find(u8, run_res.text, "vertices, ") != null);
    try t.expect(std.mem.find(u8, run_res.text, "triangles; axes latency, memory, accuracy)") != null);

    const obj_bytes = try tmp.dir.readFileAlloc(t.io, "pareto.obj", a, .limited(1024 * 1024));

    try t.expect(std.mem.find(u8, obj_bytes, "# axes: X=latency [ms] (lower better), Y=memory [MB] (lower better), Z=accuracy [%] (higher better)") != null);
    try t.expect(std.mem.find(u8, obj_bytes, "\nv ") != null);
    try t.expect(std.mem.find(u8, obj_bytes, "\nf ") != null);
    try t.expect(std.mem.find(u8, obj_bytes, "nan") == null);
    try t.expect(std.mem.find(u8, obj_bytes, "inf") == null);

    // Every vertex line has 7 tokens (`v x y z r g b`) and every face index is in 1..v_count.
    var v_count: usize = 0;
    var f_count: usize = 0;
    var lines = std.mem.splitScalar(u8, obj_bytes, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "v ")) {
            v_count += 1;
            var it = std.mem.tokenizeScalar(u8, line, ' ');
            var tok_n: usize = 0;
            while (it.next()) |tok| {
                if (tok_n >= 1) {
                    const val = try std.fmt.parseFloat(f64, tok);
                    try t.expect(std.math.isFinite(val));
                    if (tok_n >= 4) try t.expect(val >= 0.0 and val <= 1.0);
                }
                tok_n += 1;
            }
            try t.expectEqual(@as(usize, 7), tok_n);
        } else if (std.mem.startsWith(u8, line, "f ")) {
            f_count += 1;
            var it = std.mem.tokenizeScalar(u8, line, ' ');
            var tok_n: usize = 0;
            while (it.next()) |tok| {
                if (tok_n >= 1) {
                    const idx = try std.fmt.parseInt(usize, tok, 10);
                    try t.expect(idx >= 1 and idx <= v_count);
                }
                tok_n += 1;
            }
            try t.expectEqual(@as(usize, 4), tok_n);
        }
    }
    try t.expect(v_count > 0 and f_count > 0);

    // Explicit axis override including --z.
    const explicit = try run(a, t.io, &.{ "--obj", obj_path, "--x", "accuracy", "--y", "latency", "--z", "memory", input_path });
    try t.expect(explicit.ok);
    try t.expect(std.mem.find(u8, explicit.text, "axes accuracy, latency, memory)") != null);

    // Write error when destination directory does not exist.
    const bad_path = try std.fs.path.join(a, &.{ tmp_root, "missing_dir", "pareto.obj" });
    const bad_res = try run(a, t.io, &.{ "--obj", bad_path, input_path });
    try t.expect(!bad_res.ok);
    try t.expect(std.mem.find(u8, bad_res.text, "error: cannot write ") != null);

    // Duplicate and unknown axis errors.
    try t.expectError(error.DuplicateAxisMetric, analyze(a, input, .{ .obj = obj_path, .svg_x = "latency", .svg_z = "latency" }));
    try t.expectError(error.UnknownAxisMetric, analyze(a, input, .{ .obj = obj_path, .svg_z = "missing" }));

    // Fewer than 3 metrics fails cleanly.
    const two_metrics =
        \\metric latency lower ms
        \\metric memory lower MB
        \\baseline 100 20
        \\exp1 80 25
        \\
    ;
    try t.expectError(error.ObjNeedsThreeMetrics, analyze(a, two_metrics, .{ .obj = obj_path }));
}

test "obj handles 2-point and collinear frontiers without NaN or panic" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const two_pts =
        \\metric a lower
        \\metric b lower
        \\metric c higher
        \\baseline 10 20 5
        \\exp1 8 24 8
        \\
    ;
    const r2 = try analyzeCore(a, two_pts, .{ .obj = "two.obj" }, true);
    try t.expect(std.mem.find(u8, r2.text, "obj: two.obj") != null);
    try t.expect(std.mem.find(u8, r2.obj_data.?, "nan") == null);
    try t.expect(std.mem.find(u8, r2.obj_data.?, "inf") == null);

    const collinear =
        \\metric a lower
        \\metric b lower
        \\metric c higher
        \\baseline 10 10 1
        \\exp1 8 8 2
        \\exp2 6 6 3
        \\exp3 4 4 4
        \\
    ;
    const rc = try analyzeCore(a, collinear, .{ .obj = "collinear.obj" }, true);
    try t.expect(std.mem.find(u8, rc.text, "obj: collinear.obj") != null);
    try t.expect(std.mem.find(u8, rc.obj_data.?, "nan") == null);
    try t.expect(std.mem.find(u8, rc.obj_data.?, "inf") == null);
    try t.expect(std.mem.find(u8, rc.obj_data.?, "\nf ") != null);

    // Zero-span constant metric axis must not divide by zero.
    const flat =
        \\metric a lower
        \\metric b lower
        \\metric c higher
        \\baseline 5 10 1
        \\exp1 5 8 2
        \\exp2 5 6 3
        \\
    ;
    const rf = try analyzeCore(a, flat, .{ .obj = "flat.obj" }, true);
    try t.expect(std.mem.find(u8, rf.obj_data.?, "nan") == null);
    try t.expect(std.mem.find(u8, rf.obj_data.?, "inf") == null);
}
