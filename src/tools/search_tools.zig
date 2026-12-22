//! Search tools: `glob` (paths by wildmatch pattern, newest first) and `grep` (regex over
//! file lines). Both run in-process on the `.gitignore`-aware walker in `search/walk.zig`;
//! nothing here starts a child process. Patterns come from the model and `.gitignore` text
//! from the repo: both are untrusted, and every loop below is bounded by a count, a byte
//! cap, the regex work budget, or `ctx.cancel`.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const permissions = @import("../permissions/permissions.zig");
const tool = @import("tool.zig");
const file_tools = @import("file_tools.zig");
const regex = shared.regex;
const wildmatch = shared.wildmatch;
const walk = @import("search/walk.zig");
const state_guard = @import("state_guard.zig");
const summary = @import("summary.zig");
const chat = shared.chat;

const Context = tool.Context;
const Output = tool.Output;
const Tool = tool.Tool;

pub const list = [_]Tool{ glob, grep };

/// Longest `glob` pattern or `include` filter, in bytes.
pub const max_glob_pattern_bytes = 1024;
/// Most paths `glob` lists; the rest are counted.
pub const max_glob_results = 1000;
/// `grep` skips files larger than this.
pub const max_grep_file_bytes = 2 << 20;
/// Bytes of each matching line shown by `grep`.
pub const max_line_bytes = 300;
/// Default and largest `max_results`.
pub const default_max_results = 200;
pub const max_max_results = 5000;
/// Regex work units one `grep` call may spend (see `regex.Regex.matchesBounded`). Ordinary
/// patterns spend ~3 units per byte and per line searched (so ~90 MB of text fits); a
/// hostile pattern up to ~2 * 4096 per byte and per line, empty lines included. Measured
/// at 4-12 ns per unit (ReleaseSmall, Apple M-series), so this caps one call near 3.3 s.
/// A whole grep call is bounded by this plus `max_glob_work` (include) plus
/// `walk.max_ignore_work`: ~6.5 s of matching CPU in the worst case, plus file reads.
pub const max_regex_work: u64 = 1 << 28;

/// Wildmatch work (`wildmatch.matchCounted` units, each O(1)) one call may spend matching
/// the model's `glob` pattern or grep `include` against walked paths. Measured worst case
/// ~3.8 ns per unit (ReleaseSmall, Apple M-series), so ~1 s; an ordinary pattern costs a
/// few hundred units per path, so all `walk.max_entries` paths fit. A whole glob call is
/// bounded by this plus `walk.max_ignore_work`: ~3 s of matching CPU in the worst case,
/// plus listing and stat calls for at most `walk.max_entries` entries.
pub const max_glob_work: u64 = 1 << 28;

/// Per-call work limits; tests lower them.
const Limits = struct {
    glob_work: u64 = max_glob_work,
    ignore_work: u64 = walk.max_ignore_work,
    regex_work: u64 = max_regex_work,
};

/// Meters the model's glob across one call's matches.
const GlobMeter = struct {
    work: u64 = 0,
    limit: u64,
    over: bool = false,

    /// False when the limit is passed (then `over` is set and the call should stop).
    fn match(m: *GlobMeter, pattern: []const u8, text: []const u8) bool {
        return wildmatch.matchCounted(pattern, text, .{ .pathname = true }, &m.work, m.limit) orelse {
            m.over = true;
            return false;
        };
    }
};

const glob_limit_note = "[stopped: glob matching limit reached; use a simpler pattern or a narrower path]\n";

/// Where a search starts: the walker's root and the relative start below it.
const Base = struct {
    walk_root: []const u8,
    sub: []const u8,
    /// Whether `walk_root` is `ctx.root` (so displayed paths are root-relative).
    in_root: bool,
};

fn baseOf(ctx: *Context, abs: []const u8) Base {
    const root = std.mem.trimEnd(u8, ctx.root, "/");
    if (std.mem.eql(u8, abs, ctx.root) or std.mem.eql(u8, abs, root)) return .{ .walk_root = ctx.root, .sub = "", .in_root = true };
    if (std.mem.startsWith(u8, abs, root) and abs.len > root.len and abs[root.len] == '/')
        return .{ .walk_root = ctx.root, .sub = abs[root.len + 1 ..], .in_root = true };
    return .{ .walk_root = abs, .sub = "", .in_root = false };
}

/// `rel` (relative to `base.walk_root`) relative to the search start.
fn relToStart(base: Base, rel: []const u8) []const u8 {
    if (base.sub.len == 0) return rel;
    if (rel.len > base.sub.len and std.mem.startsWith(u8, rel, base.sub) and rel[base.sub.len] == '/') return rel[base.sub.len + 1 ..];
    return rel;
}

/// The path shown to the model: root-relative inside the project, absolute outside it.
fn display(base: Base, e: walk.Entry) []const u8 {
    return if (base.in_root) e.rel else e.abs;
}

/// Leaves out what `Context.policy` says, and for `grep` files with a secret's name.
const Rules = struct {
    ctx: *Context,
    /// Where the walk starts, as given and with symlinks resolved.
    start: []const u8,
    real: []const u8,
    contents: bool,
    left_out: usize = 0,

    fn init(ctx: *Context, abs: []const u8, path: []const u8, contents: bool) !Rules {
        const dir = try std.Io.Dir.cwd().openDir(ctx.io, abs, .{});
        defer dir.close(ctx.io);
        try file_tools.checkDecided(ctx, abs, path, .real, .{ .handle = dir.handle, .flags = .{ .nonblocking = false } });
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        return .{ .ctx = ctx, .start = abs, .real = try ctx.arena.dupe(u8, buf[0..try dir.realPath(ctx.io, &buf)]), .contents = contents };
    }

    fn hide(r: *Rules, e: walk.Entry) !bool {
        const p = r.ctx.policy orelse return false;
        // Nothing below the start is a symlink.
        const rest = std.mem.trimStart(u8, e.abs[r.start.len..], "/");
        var buf: [2 * std.Io.Dir.max_path_bytes]u8 = undefined;
        const real = std.fmt.bufPrint(&buf, "{s}/{s}", .{ std.mem.trimEnd(u8, r.real, "/"), rest }) catch return true;
        const secret = r.contents and (permissions.danger.secretFile(e.abs, p.places.home) or permissions.danger.secretFile(real, p.places.real_home));
        const hidden = secret or permissions.decide.leavesOut(p.*, .{ .given = e.abs, .real = real, .inside = true, .folder = e.kind == .dir }, r.contents);
        if (hidden) r.left_out += 1;
        return hidden;
    }

    fn note(r: *const Rules, wr: *std.Io.Writer) !void {
        if (r.left_out > 0) try wr.print("[left out: {d} {s}]\n", .{ r.left_out, if (r.contents) "secret files, or files that a permission rule covers; read one by its name to ask the user" else "paths that a permission rule denies" });
    }
};

fn cancelled(ctx: *Context) bool {
    return ctx.cancel.load(.monotonic);
}

// ---------------------------------------------------------------- glob

const glob_schema =
    \\{"type":"object","properties":{"pattern":{"type":"string","description":"Glob matched against paths relative to `path`: `*` and `?` stay within one directory, `**/` spans directories (e.g. `**/*.zig`, `src/*.c`)"},"path":{"type":"string","description":"Directory to search (default: project root)"}},"required":["pattern"]}
;

pub const glob: Tool = .{
    .name = "glob",
    .description = "Find files and directories by glob pattern, newest first. Honors .gitignore; skips .git. Lists up to 1000 paths.",
    .schema_json = glob_schema,
    .effect = .read,
    .run = runGlob,
};

const GlobArgs = struct { pattern: []const u8, path: ?[]const u8 = null };

const Hit = struct { path: []const u8, mtime: i96 };

fn runGlob(ctx: *Context, args: std.json.Value) anyerror!Output {
    return globWith(ctx, args, .{});
}

fn globWith(ctx: *Context, args: std.json.Value, limits: Limits) anyerror!Output {
    const a = try tool.decodeArgs(GlobArgs, ctx, args);
    if (a.pattern.len == 0) return tool.invalid(ctx, "invalid arguments: pattern is empty", .{});
    if (a.pattern.len > max_glob_pattern_bytes)
        return tool.invalid(ctx, "invalid arguments: pattern is longer than {d} bytes", .{max_glob_pattern_bytes});
    const abs = try file_tools.resolve(ctx, a.path orelse ".");
    const shown_path = a.path orelse ".";
    const st = std.Io.Dir.cwd().statFile(ctx.io, abs, .{}) catch |e| switch (e) {
        error.FileNotFound => return file_tools.failed(ctx, "path not found: {s}", .{shown_path}),
        else => return e,
    };
    if (st.kind != .directory) return file_tools.failed(ctx, "{s} is not a directory", .{shown_path});
    const base = baseOf(ctx, abs);

    var guard = try state_guard.Guard.init(ctx.arena, ctx.io, ctx.env, ctx.mounts);
    var w = walk.Walker.init(ctx.arena, ctx.gpa, ctx.io, base.walk_root, base.sub);
    w.cancel = ctx.cancel;
    w.max_ignore_work = limits.ignore_work;
    w.guard = &guard;
    var rules = try Rules.init(ctx, abs, shown_path, false);
    var gm: GlobMeter = .{ .limit = limits.glob_work };
    var hits: std.ArrayList(Hit) = .empty;
    const cwd = std.Io.Dir.cwd();
    while (try w.next()) |e| {
        if (!gm.match(a.pattern, relToStart(base, e.rel))) {
            if (gm.over) break;
            continue;
        }
        if (try rules.hide(e)) continue;
        const mtime: i96 = if (cwd.statFile(ctx.io, e.abs, .{ .follow_symlinks = false })) |s| s.mtime.nanoseconds else |err| if (err == error.Canceled) return err else 0;
        const shown = display(base, e);
        const p = if (e.kind == .dir) try std.fmt.allocPrint(ctx.arena, "{s}/", .{shown}) else try ctx.arena.dupe(u8, shown);
        try hits.append(ctx.arena, .{ .path = p, .mtime = mtime });
    }
    std.mem.sort(Hit, hits.items, {}, struct {
        fn newer(_: void, x: Hit, y: Hit) bool {
            if (x.mtime != y.mtime) return x.mtime > y.mtime;
            return std.mem.lessThan(u8, x.path, y.path);
        }
    }.newer);

    var out: std.Io.Writer.Allocating = .init(ctx.arena);
    const shown_n = @min(hits.items.len, max_glob_results);
    for (hits.items[0..shown_n]) |h| try out.writer.print("{s}\n", .{h.path});
    if (hits.items.len > shown_n) try out.writer.print("[{d} more not shown]\n", .{hits.items.len - shown_n});
    if (hits.items.len == 0 and !gm.over) try out.writer.print("no paths match {s}\n", .{a.pattern});
    if (gm.over) try out.writer.writeAll(glob_limit_note);
    try rules.note(&out.writer);
    try walkNotes(&out.writer, &w);
    if (w.cancelled) return .{ .text = out.written(), .status = .cancelled };
    return .{ .text = out.written(), .shown = .{ .summary = summary.globbed(ctx.arena, hits.items.len, gm.over or walkStopped(&w)) catch "" } };
}

fn walkNotes(wr: *std.Io.Writer, w: *const walk.Walker) !void {
    try limitNotes(wr, w);
    if (w.cancelled) try wr.writeAll("[cancelled]\n");
}

/// LA R2: the walk ended before it saw every entry (`limitNotes` says why).
fn walkStopped(w: *const walk.Walker) bool {
    return w.ignore_limit or w.truncated;
}

/// Why a walk ended early or left entries out, if it did.
fn limitNotes(wr: *std.Io.Writer, w: *const walk.Walker) !void {
    if (w.skipped_unknown) try wr.writeAll("[skipped what could not be checked]\n");
    if (w.skipped_private) try wr.writeAll("[skipped " ++ state_guard.explained ++ "]\n");
    if (w.ignore_limit) {
        try wr.writeAll("[stopped: .gitignore matching limit reached; narrow the path]\n");
    } else if (w.truncated) {
        try wr.print("[search stopped after {d} entries; narrow the path]\n", .{w.max_entries});
    }
}

// ---------------------------------------------------------------- grep

const grep_schema =
    \\{"type":"object","properties":{"pattern":{"type":"string","description":"Regular expression: literals, ., ^, $, groups, |, * + ? (and lazy forms), [classes], \\d \\w \\s \\D \\W \\S. No {n} bounds, backreferences, lookarounds or \\b"},"path":{"type":"string","description":"File or directory to search (default: project root)"},"include":{"type":"string","description":"Only search files matching this glob (e.g. `*.zig`; a pattern with `/` matches the path relative to `path`)"},"case_insensitive":{"type":"boolean","description":"Ignore ASCII case (default false)"},"max_results":{"type":"integer","minimum":1,"maximum":5000,"description":"Most matching lines to return (default 200)"}},"required":["pattern"]}
;

pub const grep: Tool = .{
    .name = "grep",
    .description = "Search file contents with a regular expression. Returns `path:line:text` for each matching line. Honors .gitignore; skips .git, binary files, and files over 2 MiB.",
    .schema_json = grep_schema,
    .effect = .read,
    .run = runGrep,
};

const GrepArgs = struct {
    pattern: []const u8,
    path: ?[]const u8 = null,
    include: ?[]const u8 = null,
    case_insensitive: bool = false,
    max_results: ?i64 = null,
};

const Search = struct {
    ctx: *Context,
    guard: *state_guard.Guard,
    re: *const regex.Regex,
    fold: bool,
    max_results: usize,
    out: *std.Io.Writer,
    results: usize = 0,
    budget: u64 = max_regex_work,
    out_of_budget: bool = false,
    was_cancelled: bool = false,
    line_buf: std.ArrayList(u8) = .empty,

    fn done(s: *const Search) bool {
        return s.results >= s.max_results or s.out_of_budget or s.was_cancelled;
    }

    /// Searches one file; skips it if unreadable, too large, or binary. `state_guard.Error` for
    /// one that is private. `named`: the path, when the call named the file itself.
    fn file(s: *Search, abs: []const u8, shown: []const u8, named: ?[]const u8) !void {
        const gpa = s.ctx.gpa;
        const bytes = (s.read(abs, named) catch |e| switch (e) {
            error.OutOfMemory, error.Canceled, error.PrivateState, error.Undecided, error.OwnFolder, error.PathDenied => return e,
            else => return,
        }) orelse return;
        defer gpa.free(bytes);
        if (std.mem.indexOfScalar(u8, bytes[0..@min(bytes.len, file_tools.binary_probe_bytes)], 0) != null) {
            // A skipped binary file was still read: one unit per byte keeps the bytes one
            // call reads bounded too (text bytes are charged by the matcher).
            if (s.budget < bytes.len) {
                s.budget = 0;
                s.out_of_budget = true;
            } else s.budget -= bytes.len;
            return;
        }
        var it = std.mem.splitScalar(u8, bytes, '\n');
        var lineno: usize = 0;
        while (it.next()) |raw| {
            lineno += 1;
            if (raw.len == 0 and it.index == null) break; // the empty piece after a final newline
            const line = std.mem.trimEnd(u8, raw, "\r");
            const subject = if (s.fold) try s.lowered(line) else line;
            const hit = s.re.matchesBounded(subject, &s.budget, s.ctx.cancel) orelse {
                if (cancelled(s.ctx)) s.was_cancelled = true else s.out_of_budget = true;
                return;
            };
            if (!hit) continue;
            try s.out.print("{s}:{d}:{s}\n", .{ shown, lineno, cutUtf8(line, max_line_bytes) });
            s.results += 1;
            if (s.done()) return;
        }
    }

    fn read(s: *Search, abs: []const u8, named: ?[]const u8) !?[]u8 {
        if (named == null) return walk.readFileNoFollow(s.ctx.io, abs, s.ctx.gpa, max_grep_file_bytes, s.guard);
        var f = try shared.regular_file.open(s.ctx.io, abs, .{ .follow_symlinks = false });
        defer f.close(s.ctx.io);
        try file_tools.checkDecided(s.ctx, abs, named.?, .real, f);
        return walk.readOpenFile(s.ctx.io, f, s.ctx.gpa, max_grep_file_bytes, s.guard);
    }

    fn lowered(s: *Search, line: []const u8) ![]const u8 {
        s.line_buf.clearRetainingCapacity();
        try s.line_buf.ensureTotalCapacity(s.ctx.gpa, line.len);
        for (line) |c| s.line_buf.appendAssumeCapacity(std.ascii.toLower(c));
        return s.line_buf.items;
    }
};

/// At most `max` bytes of `text`, not ending inside a UTF-8 sequence.
fn cutUtf8(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    var end = max;
    while (end > 0 and end > max - 3 and (text[end] & 0xC0) == 0x80) end -= 1;
    return text[0..end];
}

/// `pattern` with ASCII letters lowercased, except a character right after a `\` (so
/// `\D`, `\W`, `\S` keep their meaning).
fn lowerPattern(arena: std.mem.Allocator, pattern: []const u8) ![]const u8 {
    const out = try arena.alloc(u8, pattern.len);
    var escaped = false;
    for (pattern, out) |c, *o| {
        o.* = if (escaped) c else std.ascii.toLower(c);
        escaped = !escaped and c == '\\';
    }
    return out;
}

fn problemText(kind: regex.ProblemKind) []const u8 {
    return switch (kind) {
        .inline_flag => "inline flags like (?i) are not supported; use case_insensitive",
        .word_boundary => "\\b and \\B are not supported",
        .counted_repeat => "{n,m} repetition is not supported; repeat the atom or use * + ?",
        .lookaround => "lookahead and lookbehind are not supported",
        .backreference => "backreferences are not supported",
        .unmatched_close => "unmatched )",
        .unclosed_group => "unclosed (",
        .unclosed_class => "unclosed [",
        .dangling_quantifier => "quantifier with nothing to repeat",
        .other => "unsupported syntax",
    };
}

fn includeMatches(gm: *GlobMeter, include: []const u8, rel_to_start: []const u8) bool {
    if (std.mem.indexOfScalar(u8, include, '/') != null) return gm.match(include, rel_to_start);
    const name = if (std.mem.lastIndexOfScalar(u8, rel_to_start, '/')) |i| rel_to_start[i + 1 ..] else rel_to_start;
    return gm.match(include, name);
}

fn runGrep(ctx: *Context, args: std.json.Value) anyerror!Output {
    return grepWith(ctx, args, .{});
}

fn grepWith(ctx: *Context, args: std.json.Value, limits: Limits) anyerror!Output {
    const a = try tool.decodeArgs(GrepArgs, ctx, args);
    if (a.pattern.len == 0) return tool.invalid(ctx, "invalid arguments: pattern is empty", .{});
    const max_results = a.max_results orelse default_max_results;
    if (max_results < 1 or max_results > max_max_results)
        return tool.invalid(ctx, "invalid arguments: max_results must be between 1 and {d}", .{max_max_results});
    if (a.include) |inc| if (inc.len == 0 or inc.len > max_glob_pattern_bytes)
        return tool.invalid(ctx, "invalid arguments: include must be 1 to {d} bytes", .{max_glob_pattern_bytes});

    const pattern = if (a.case_insensitive) try lowerPattern(ctx.arena, a.pattern) else a.pattern;
    var re = regex.compile(ctx.gpa, pattern) catch |e| switch (e) {
        error.OutOfMemory => return e,
        error.PatternTooLong => return file_tools.failed(ctx, "invalid regex: pattern is longer than {d} bytes", .{regex.max_pattern_bytes}),
        error.InvalidPattern => {
            const p = regex.diagnose(pattern) orelse return file_tools.failed(ctx, "invalid regex: pattern is too complex", .{});
            return file_tools.failed(ctx, "invalid regex: {s} (at byte {d})", .{ problemText(p.kind), p.offset });
        },
    };
    defer re.deinit(ctx.gpa);

    const abs = try file_tools.resolve(ctx, a.path orelse ".");
    const shown_path = a.path orelse ".";
    const st = std.Io.Dir.cwd().statFile(ctx.io, abs, .{}) catch |e| switch (e) {
        error.FileNotFound => return file_tools.failed(ctx, "path not found: {s}", .{shown_path}),
        else => return e,
    };

    var out: std.Io.Writer.Allocating = .init(ctx.arena);
    var guard = try state_guard.Guard.init(ctx.arena, ctx.io, ctx.env, ctx.mounts);
    var s: Search = .{ .ctx = ctx, .guard = &guard, .re = &re, .fold = a.case_insensitive, .max_results = @intCast(max_results), .out = &out.writer, .budget = limits.regex_work };
    var gm: GlobMeter = .{ .limit = limits.glob_work };
    defer s.line_buf.deinit(ctx.gpa);

    var w: ?walk.Walker = null;
    var rules: ?Rules = null;
    if (st.kind == .directory) {
        const base = baseOf(ctx, abs);
        w = walk.Walker.init(ctx.arena, ctx.gpa, ctx.io, base.walk_root, base.sub);
        w.?.cancel = ctx.cancel;
        w.?.max_ignore_work = limits.ignore_work;
        w.?.guard = &guard;
        rules = try Rules.init(ctx, abs, shown_path, true);
        while (try w.?.next()) |e| {
            if (e.kind != .file) continue;
            if (a.include) |inc| if (!includeMatches(&gm, inc, relToStart(base, e.rel))) {
                if (gm.over) break;
                continue;
            };
            if (try rules.?.hide(e)) continue;
            s.file(e.abs, display(base, e), null) catch |err| switch (err) {
                error.PrivateState => w.?.skipped_private = true,
                error.Undecided, error.OwnFolder => w.?.skipped_unknown = true,
                else => return err,
            };
            if (s.done()) break;
        }
        if (w.?.cancelled) s.was_cancelled = true;
    } else if (st.kind != .file) {
        return file_tools.notRegular(ctx, shown_path);
    } else {
        const shown = if (baseOf(ctx, abs).in_root) baseOf(ctx, abs).sub else abs;
        s.file(abs, shown, shown_path) catch |e| return file_tools.refusePrivate(ctx, &guard, shown_path, e);
    }

    if (gm.over) try out.writer.writeAll(glob_limit_note);
    if (s.results == 0 and !s.was_cancelled and !s.out_of_budget and !gm.over) try out.writer.print("no matches for {s}\n", .{a.pattern});
    if (s.results >= s.max_results) try out.writer.print("[stopped at {d} results; narrow the pattern or path, or raise max_results]\n", .{s.max_results});
    if (s.out_of_budget) try out.writer.writeAll("[search stopped: regex work limit reached; use a simpler pattern or a narrower path]\n");
    if (rules) |*r| try r.note(&out.writer);
    if (w) |*wk| try limitNotes(&out.writer, wk);
    if (s.was_cancelled) {
        try out.writer.writeAll("[cancelled]\n");
        return .{ .text = out.written(), .status = .cancelled };
    }
    const stopped = gm.over or s.out_of_budget or s.results >= s.max_results or (if (w) |*wk| walkStopped(wk) else false);
    return .{ .text = out.written(), .shown = .{ .summary = summary.grepped(ctx.arena, s.results, stopped) catch "" } };
}

// ---------------------------------------------------------------- tests

const registry = @import("registry.zig");
const Registry = registry.Registry;
const TestEnv = registry.TestEnv;

test "glob honors .gitignore and ** patterns" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    try t.writeProjectFile(".gitignore", "build/\n*.log\n");
    try t.writeProjectFile("src/a.zig", "");
    try t.writeProjectFile("src/deep/b.zig", "");
    try t.writeProjectFile("build/c.zig", "");
    try t.writeProjectFile("x.log", "");
    const reg = Registry.init(&list);
    const r = reg.execute(&t.ctx, .{ .id = "1", .name = "glob", .args_json = "{\"pattern\":\"**/*.zig\"}" });
    try std.testing.expect(std.mem.indexOf(u8, r.content, "src/a.zig") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.content, "src/deep/b.zig") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.content, "build/c.zig") == null);
}

test "grep finds matches with line numbers, skips ignored and binary files" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    try t.writeProjectFile(".gitignore", "vendor/\n");
    try t.writeProjectFile("a.txt", "alpha\nBeta main\n");
    try t.writeProjectFile("vendor/v.txt", "main\n");
    try t.writeProjectFile("bin.dat", "main\x00\x01");
    const reg = Registry.init(&list);
    const r = reg.execute(&t.ctx, .{ .id = "1", .name = "grep", .args_json = "{\"pattern\":\"ma[i]n\"}" });
    try std.testing.expectEqualStrings("a.txt:2:Beta main", std.mem.trim(u8, r.content, "\n"));
    const ci = reg.execute(&t.ctx, .{ .id = "2", .name = "grep", .args_json = "{\"pattern\":\"BETA\",\"case_insensitive\":true}" });
    try std.testing.expect(std.mem.indexOf(u8, ci.content, "a.txt:2") != null);
    const bad = reg.execute(&t.ctx, .{ .id = "3", .name = "grep", .args_json = "{\"pattern\":\"a{2}\"}" });
    try std.testing.expectEqual(chat.ToolStatus.failed, bad.status);
}

test "search code never spawns processes" {
    // R21: structural guarantee — the search sources do not reference process spawning.
    const sources = [_][]const u8{ @embedFile("search_tools.zig"), @embedFile("search/walk.zig") };
    for (sources) |s| {
        try std.testing.expect(std.mem.indexOf(u8, s, "process." ++ "spawn") == null);
        try std.testing.expect(std.mem.indexOf(u8, s, "process." ++ "run") == null);
    }
}

test "glob matches relative to path, lists newest first, and rejects a file path" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    try t.writeProjectFile("src/old.zig", "");
    try t.writeProjectFile("src/new.zig", "");
    try t.writeProjectFile("src/sub/x.zig", "");
    const io = std.testing.io;
    const old_ns: i96 = 1_000_000_000 * std.time.ns_per_s;
    try t.tmp.dir.setTimestamps(io, "repo/src/old.zig", .{ .modify_timestamp = .{ .new = .{ .nanoseconds = old_ns } } });
    try t.tmp.dir.setTimestamps(io, "repo/src/new.zig", .{ .modify_timestamp = .{ .new = .{ .nanoseconds = old_ns + std.time.ns_per_s } } });
    try t.tmp.dir.setTimestamps(io, "repo/src/sub/x.zig", .{ .modify_timestamp = .{ .new = .{ .nanoseconds = old_ns - std.time.ns_per_s } } });
    const reg = Registry.init(&list);
    const r = reg.execute(&t.ctx, .{ .id = "1", .name = "glob", .args_json = "{\"pattern\":\"*.zig\",\"path\":\"src\"}" });
    try std.testing.expectEqualStrings("src/new.zig\nsrc/old.zig\n", r.content);
    const deep = reg.execute(&t.ctx, .{ .id = "2", .name = "glob", .args_json = "{\"pattern\":\"**/*.zig\",\"path\":\"src\"}" });
    try std.testing.expectEqualStrings("src/new.zig\nsrc/old.zig\nsrc/sub/x.zig\n", deep.content);
    const dirs = reg.execute(&t.ctx, .{ .id = "3", .name = "glob", .args_json = "{\"pattern\":\"s*\"}" });
    try std.testing.expectEqualStrings("src/\n", dirs.content);
    const file = reg.execute(&t.ctx, .{ .id = "4", .name = "glob", .args_json = "{\"pattern\":\"*\",\"path\":\"src/old.zig\"}" });
    try std.testing.expectEqual(chat.ToolStatus.failed, file.status);
    const none = reg.execute(&t.ctx, .{ .id = "5", .name = "glob", .args_json = "{\"pattern\":\"*.rs\"}" });
    try std.testing.expectEqualStrings("no paths match *.rs\n", none.content);
}

test "glob reports paths beyond the first 1000" {
    const t = try TestEnv.init(1 << 20);
    defer t.deinit();
    var name_buf: [32]u8 = undefined;
    for (0..max_glob_results + 3) |i| try t.writeProjectFile(try std.fmt.bufPrint(&name_buf, "f{d}.txt", .{i}), "");
    const reg = Registry.init(&list);
    const r = reg.execute(&t.ctx, .{ .id = "1", .name = "glob", .args_json = "{\"pattern\":\"*.txt\"}" });
    try std.testing.expect(std.mem.endsWith(u8, r.content, "\n[3 more not shown]\n"));
    try std.testing.expectEqual(@as(usize, max_glob_results + 1), std.mem.countScalar(u8, r.content, '\n'));
}

test "grep honors include, max_results, a file path, long lines, and case folding of escapes" {
    const t = try TestEnv.init(1 << 16);
    defer t.deinit();
    try t.writeProjectFile("a.zig", "hit 1\nhit 2\nhit 3\n");
    try t.writeProjectFile("b.txt", "hit b\n");
    var long: [500]u8 = @splat('y');
    @memcpy(long[0..3], "hit");
    try t.writeProjectFile("long.md", &long);
    const reg = Registry.init(&list);
    const inc = reg.execute(&t.ctx, .{ .id = "1", .name = "grep", .args_json = "{\"pattern\":\"hit\",\"include\":\"*.txt\"}" });
    try std.testing.expectEqualStrings("b.txt:1:hit b\n", inc.content);
    const capped = reg.execute(&t.ctx, .{ .id = "2", .name = "grep", .args_json = "{\"pattern\":\"hit \\\\d\",\"max_results\":2}" });
    try std.testing.expect(std.mem.startsWith(u8, capped.content, "a.zig:1:hit 1\na.zig:2:hit 2\n[stopped at 2 results;"));
    try std.testing.expectEqualStrings("2 matches, stopped", reg.executeShown(&t.ctx, .{ .id = "2", .name = "grep", .args_json = "{\"pattern\":\"hit \\\\d\",\"max_results\":2}" }).shown.summary);
    const one = reg.execute(&t.ctx, .{ .id = "3", .name = "grep", .args_json = "{\"pattern\":\"y$\",\"path\":\"long.md\"}" });
    try std.testing.expectEqual(@as(usize, "long.md:1:".len + max_line_bytes + 1), one.content.len);
    // `\D` must stay a class (non-digit), not become `\d`.
    const folded = reg.execute(&t.ctx, .{ .id = "4", .name = "grep", .args_json = "{\"pattern\":\"HIT\\\\D\\\\d\",\"case_insensitive\":true,\"include\":\"a.zig\"}" });
    try std.testing.expectEqual(@as(usize, 3), std.mem.countScalar(u8, folded.content, '\n'));
    const bad = reg.execute(&t.ctx, .{ .id = "5", .name = "grep", .args_json = "{\"pattern\":\"a{2}\"}" });
    try std.testing.expect(std.mem.startsWith(u8, bad.content, "invalid regex: {n,m} repetition"));
    const none = reg.execute(&t.ctx, .{ .id = "6", .name = "grep", .args_json = "{\"pattern\":\"zzz\"}" });
    try std.testing.expectEqualStrings("no matches for zzz\n", none.content);
}

test "grep stops when the regex work budget runs out or the call is cancelled" {
    const t = try TestEnv.init(1 << 16);
    defer t.deinit();
    const text: [4096]u8 = @splat('a');
    try t.writeProjectFile("a.txt", &text);
    var re = try regex.compile(std.testing.allocator, "a?a?a?a?a?a?a?a?aaaaaaaaz");
    defer re.deinit(std.testing.allocator);
    var out: std.Io.Writer.Allocating = .init(t.ctx.arena);
    var guard = try state_guard.Guard.init(t.ctx.arena, t.ctx.io, t.ctx.env, t.ctx.mounts);
    var s: Search = .{ .ctx = &t.ctx, .guard = &guard, .re = &re, .fold = false, .max_results = 10, .out = &out.writer, .budget = 1000 };
    defer s.line_buf.deinit(t.ctx.gpa);
    const abs = try std.fs.path.join(t.ctx.arena, &.{ t.root, "a.txt" });
    try s.file(abs, "a.txt", null);
    try std.testing.expect(s.out_of_budget and !s.was_cancelled);

    t.cancel.store(true, .monotonic);
    const reg = Registry.init(&list);
    const r = reg.execute(&t.ctx, .{ .id = "1", .name = "grep", .args_json = "{\"pattern\":\"a\"}" });
    try std.testing.expectEqual(chat.ToolStatus.cancelled, r.status);
    const g = reg.execute(&t.ctx, .{ .id = "2", .name = "glob", .args_json = "{\"pattern\":\"*\"}" });
    try std.testing.expectEqual(chat.ToolStatus.cancelled, g.status);
}

test "a hostile .gitignore stops the walk with a visible note" {
    const t = try TestEnv.init(1 << 16);
    defer t.deinit();
    var hostile: std.ArrayList(u8) = .empty;
    for (0..2000) |_| try hostile.appendSlice(t.ctx.arena, "a/**/**/**/**/**/**/**/**/**/**/**/**/**/**/**/[c]\n");
    try t.writeProjectFile(".gitignore", hostile.items);
    try t.writeProjectFile("a/a/a/a/a/a/a/a/a/a/a/a/a/a/a/a/a/a/a/a/x", "");
    // The tool's budget is ~2 s of release-mode CPU; a lower one keeps the debug test fast.
    var w = walk.Walker.init(t.ctx.arena, t.ctx.gpa, t.ctx.io, t.root, "");
    w.max_ignore_work = 5_000_000;
    while (try w.next()) |_| {}
    var out: std.Io.Writer.Allocating = .init(t.ctx.arena);
    try walkNotes(&out.writer, &w);
    try std.testing.expectEqualStrings("[stopped: .gitignore matching limit reached; narrow the path]\n", out.written());
    // The tools' summaries say the walk stopped, too.
    const g = try globWith(&t.ctx, try testArgs(t, "{\"pattern\":\"**/x\"}"), .{ .ignore_work = 5_000_000 });
    try std.testing.expect(std.mem.endsWith(u8, g.shown.summary, ", stopped"));
    const r = try grepWith(&t.ctx, try testArgs(t, "{\"pattern\":\"x\"}"), .{ .ignore_work = 5_000_000 });
    try std.testing.expect(std.mem.endsWith(u8, r.shown.summary, ", stopped"));
}

fn testArgs(t: *TestEnv, json: []const u8) !std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, t.ctx.arena, json, .{});
}

test "a hostile glob or include stops at the glob work limit with a visible note" {
    const t = try TestEnv.init(1 << 16);
    defer t.deinit();
    const dir = "a/a/a/a/a/a/a/a/a/a/a/a/a/a/a/a/a/a/a/a/";
    var name_buf: [64]u8 = undefined;
    for (0..50) |i| try t.writeProjectFile(try std.fmt.bufPrint(&name_buf, dir ++ "x{d}.txt", .{i}), "x\n");
    // Chained `**/` backtracks over every directory split until wildmatch's per-match limit.
    var pattern: std.ArrayList(u8) = .empty;
    for (0..20) |_| try pattern.appendSlice(t.ctx.arena, "**/");
    try pattern.append(t.ctx.arena, 'b');
    const limits: Limits = .{ .glob_work = 200_000 };
    // Unmetered, every entry would cost far more than the limit.
    var full: u64 = 0;
    _ = wildmatch.matchCounted(pattern.items, dir ++ "x0.txt", .{ .pathname = true }, &full, std.math.maxInt(u64));
    try std.testing.expect(full * 50 > 10 * limits.glob_work);

    const g = try globWith(&t.ctx, try testArgs(t, try std.fmt.allocPrint(t.ctx.arena, "{{\"pattern\":\"{s}\"}}", .{pattern.items})), limits);
    try std.testing.expectEqualStrings(glob_limit_note, g.text);
    try std.testing.expectEqualStrings("no files, stopped", g.shown.summary);
    const r = try grepWith(&t.ctx, try testArgs(t, try std.fmt.allocPrint(t.ctx.arena, "{{\"pattern\":\"x\",\"include\":\"{s}\"}}", .{pattern.items})), limits);
    try std.testing.expectEqualStrings(glob_limit_note, r.text);
    try std.testing.expectEqualStrings("no matches, stopped", r.shown.summary);
}

test "grep charges empty lines, so an epsilon-heavy pattern over many empty lines hits the regex limit" {
    const t = try TestEnv.init(1 << 16);
    defer t.deinit();
    const empties: [100_000]u8 = @splat('\n');
    try t.writeProjectFile("blank.txt", &empties);
    var pattern: [1024]u8 = undefined;
    pattern[0] = '(';
    @memset(pattern[1..1022], '|');
    @memcpy(pattern[1022..1024], ")z");
    const args = try std.fmt.allocPrint(t.ctx.arena, "{{\"pattern\":\"{s}\"}}", .{&pattern});
    const r = try grepWith(&t.ctx, try testArgs(t, args), .{ .regex_work = 10_000_000 });
    try std.testing.expect(std.mem.indexOf(u8, r.text, "regex work limit reached") != null);
    try std.testing.expectEqualStrings("no matches, stopped", r.shown.summary);
}

test "a cancel that meets a file does not skip it" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    try t.writeProjectFile("a.txt", "main\n");
    const S = struct {
        fn go(ctx: *Context) anyerror!void {
            var re = try regex.compile(ctx.gpa, "main");
            defer re.deinit(ctx.gpa);
            var out: std.Io.Writer.Allocating = .init(ctx.arena);
            var guard = try state_guard.Guard.init(ctx.arena, ctx.io, ctx.env, ctx.mounts);
            var s: Search = .{ .ctx = ctx, .guard = &guard, .re = &re, .fold = false, .max_results = 1, .out = &out.writer };
            defer s.line_buf.deinit(ctx.gpa);
            try s.file(try std.fs.path.join(ctx.arena, &.{ ctx.root, "a.txt" }), "a.txt", null);
        }
    };
    try std.testing.expectError(error.Canceled, registry.runCanceled(S.go, .{&t.ctx}));
}
