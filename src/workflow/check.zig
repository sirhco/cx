//! A workflow's check command (M4b-1 R10–R13): which one runs, whether it may, running it, and
//! the part of its output a fix turn gets. A check found from the project's files runs the
//! project's code, so it needs the project's trust. Its output is the project's text: data,
//! redacted and cleaned before a model sees it.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const gateway = @import("../gateway/gateway.zig");
const vcs = @import("../vcs/vcs.zig");

/// R13: the output kept of one run.
pub const max_kept_bytes = 64 * 1024;
/// R10: what a fix turn gets of it.
pub const max_fix_bytes = 16 * 1024;

pub const Source = enum { flag, config, detected };

pub const Choice = struct {
    cmd: []const u8,
    source: Source,
    /// The file it was found from (`detected`).
    marker: []const u8 = "",
};

/// R11: in this order, at the top level of `HEAD`.
pub const markers = [_][2][]const u8{
    .{ "Taskfile.yml", "task ci" },
    .{ "build.zig", "zig build test" },
    .{ "Cargo.toml", "cargo test" },
    .{ "go.mod", "go test ./..." },
    .{ "package.json", "npm test" },
    .{ "pyproject.toml", "pytest" },
};

pub const trust_note = "(needs a trusted project: a stored yes or --trust-project)";
pub const none_text = "no --check, no workflow.check in your config, and none of Taskfile.yml, build.zig, Cargo.toml, go.mod, package.json or pyproject.toml in HEAD";
pub const no_check_line = "check: none (--no-check)";

/// R11: the check of the first marker among `files`, in the order of `markers`.
pub fn detect(files: []const []const u8) ?Choice {
    for (markers) |m| for (files) |f| if (std.mem.eql(u8, f, m[0])) return .{ .cmd = m[1], .source = .detected, .marker = m[0] };
    return null;
}

/// R11: `--check`, then the user's `workflow.check`, then a marker in `HEAD` of the repository
/// whose main folder is `root`; null for none, also when there is no commit. R4: the only git
/// it runs is `ls-tree`. Other failures are `g`'s (`g.why`).
pub fn choose(g: *vcs.Git, a: std.mem.Allocator, root: []const u8, flag: ?[]const u8, configured: ?[]const u8) vcs.Error!?Choice {
    if (flag) |f| return .{ .cmd = f, .source = .flag };
    if (configured) |c| return .{ .cmd = c, .source = .config };
    const files = vcs.repo.topFiles(g, a, root) catch |e| switch (e) {
        // git ran and said no: no `HEAD` yet.
        error.Failed => if (g.exited) return null else return e,
        else => return e,
    };
    return detect(files);
}

/// R12: a detected check runs only in a trusted project.
pub fn allowed(c: Choice, trusted: bool) bool {
    return c.source != .detected or trusted;
}

pub fn untrustedText(a: std.mem.Allocator, cmd: []const u8) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(a, "the check `{s}` was detected from the project's files and runs its code: pass --check \"{s}\" to run it, or --trust-project", .{ cmd, cmd });
}

/// R4: the dry run's check line; `why_none` says why there is none.
pub fn lineText(a: std.mem.Allocator, c: ?Choice, why_none: []const u8) error{OutOfMemory}![]const u8 {
    const x = c orelse return std.fmt.allocPrint(a, "check: none: {s}", .{try shared.sanitize.line(a, why_none)});
    const cmd = try shared.sanitize.line(a, x.cmd);
    return switch (x.source) {
        .flag => std.fmt.allocPrint(a, "check: {s} (from --check)", .{cmd}),
        .config => std.fmt.allocPrint(a, "check: {s} (from workflow.check in your config)", .{cmd}),
        .detected => std.fmt.allocPrint(a, "check: {s} (detected from {s}) " ++ trust_note, .{ cmd, x.marker }),
    };
}

pub const RunOptions = struct {
    cmd: []const u8,
    /// The task's tree.
    cwd: []const u8,
    env: *const std.process.Environ.Map,
    timeout_s: u32,
    cancel: ?*const std.atomic.Value(bool) = null,
};

pub const Result = struct {
    passed: bool,
    timed_out: bool = false,
    cancelled: bool = false,
    exit_code: ?u8 = null,
    /// The last 64 KiB of the output, stdout and stderr as they came; in the caller's arena.
    tail: []const u8 = "",
    /// Why the check could not start; "" when it ran.
    start_error: []const u8 = "",
};

/// R13: `/bin/sh -c "exec 2>&1\n<cmd>"` in `cwd`, in its own process group with `AI_AGENT=cx`
/// (`shared.process`). A timeout or a cancel ends the group; output never does.
pub fn run(gpa: std.mem.Allocator, io: std.Io, a: std.mem.Allocator, o: RunOptions) error{ OutOfMemory, Canceled }!Result {
    const script = try std.fmt.allocPrint(a, "exec 2>&1\n{s}", .{o.cmd});
    const r = shared.process.run(gpa, io, .{
        .argv = &.{ "/bin/sh", "-c", script },
        .cwd = o.cwd,
        .env = o.env,
        .timeout_ms = @as(u64, o.timeout_s) * 1000,
        .cancel = o.cancel,
        .max_output_bytes = max_kept_bytes,
        .keep = .tail,
    }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return error.Canceled,
        else => return .{ .passed = false, .start_error = try std.fmt.allocPrint(a, "the check could not start: {t}", .{e}) },
    };
    defer gpa.free(r.output);
    return .{
        .passed = r.exit_code == 0 and !r.signaled and !r.timed_out and !r.cancelled,
        .timed_out = r.timed_out,
        .cancelled = r.cancelled,
        .exit_code = r.exit_code,
        .tail = try a.dupe(u8, r.output),
    };
}

/// R10: the last 16 KiB of already redacted output, its control characters removed (line breaks
/// and tabs stay). In `a`.
pub fn fixText(a: std.mem.Allocator, redacted: []const u8) error{OutOfMemory}![]const u8 {
    const clean = shared.sanitize.strip(a, redacted) catch return error.OutOfMemory;
    var at = clean.len -| max_fix_bytes;
    while (at < clean.len and clean[at] & 0xC0 == 0x80) at += 1;
    return clean[at..];
}

/// R10: `fixText` of `tail` with the secrets of the run's providers hidden first.
pub fn forFix(gw: *gateway.Gateway, a: std.mem.Allocator, model: []const u8, tail: []const u8) error{ OutOfMemory, Canceled }![]const u8 {
    return fixText(a, try gateway.secrets.redact(gw, a, &.{model}, tail));
}

const testing = std.testing;

fn env(a: std.mem.Allocator, extra: []const [2][]const u8) !std.process.Environ.Map {
    var m: std.process.Environ.Map = .init(a);
    try m.put("PATH", "/usr/bin:/bin");
    for (extra) |kv| try m.put(kv[0], kv[1]);
    return m;
}

test "M4b-1 R11: --check, then the config, then the first marker in HEAD; none without a commit; a marker only in the folder is not used" {
    {
        const empty = try vcs.testing.TestRepo.init(false);
        defer empty.deinit();
        var g = empty.git();
        try testing.expectEqual(@as(?Choice, null), try choose(&g, empty.arena.allocator(), empty.root, null, null));
    }
    const t = try vcs.testing.TestRepo.init(true);
    defer t.deinit();
    const a = t.arena.allocator();
    var g = t.git();
    try testing.expectEqual(@as(?Choice, null), try choose(&g, a, t.root, null, null));
    try t.sh(t.root, "echo x > package.json && echo y > go.mod && git add . && " ++ vcs.testing.commit ++ " -m markers && echo z > Taskfile.yml");
    const found = (try choose(&g, a, t.root, null, null)).?;
    try testing.expectEqualStrings("go test ./...", found.cmd);
    try testing.expectEqual(Source.detected, found.source);
    try testing.expectEqualStrings("go.mod", found.marker);
    const configured = (try choose(&g, a, t.root, null, "make test")).?;
    try testing.expectEqual(Source.config, configured.source);
    const flagged = (try choose(&g, a, t.root, "true", "make test")).?;
    try testing.expectEqualStrings("true", flagged.cmd);
    try testing.expectEqual(Source.flag, flagged.source);
}

test "M4b-1 R11: each marker and its check" {
    for (markers) |m| {
        const c = detect(&.{ "README.md", m[0] }).?;
        try testing.expectEqualStrings(m[1], c.cmd);
    }
    try testing.expectEqualStrings("task ci", detect(&.{ "pyproject.toml", "Taskfile.yml" }).?.cmd);
    try testing.expectEqual(@as(?Choice, null), detect(&.{ "src", "README.md" }));
}

test "M4b-1 R12, R4: a detected check needs trust; the refusal and the dry-run lines" {
    const det: Choice = .{ .cmd = "zig build test", .source = .detected, .marker = "build.zig" };
    try testing.expect(!allowed(det, false));
    try testing.expect(allowed(det, true));
    try testing.expect(allowed(.{ .cmd = "x", .source = .flag }, false));
    try testing.expect(allowed(.{ .cmd = "x", .source = .config }, false));
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("the check `zig build test` was detected from the project's files and runs its code: pass --check \"zig build test\" to run it, or --trust-project", try untrustedText(a, "zig build test"));
    try testing.expectEqualStrings("check: zig build test (detected from build.zig) (needs a trusted project: a stored yes or --trust-project)", try lineText(a, det, ""));
    try testing.expectEqualStrings("check: make (from --check)", try lineText(a, .{ .cmd = "make", .source = .flag }, ""));
    try testing.expectEqualStrings("check: make (from workflow.check in your config)", try lineText(a, .{ .cmd = "make", .source = .config }, ""));
    try testing.expectEqualStrings("check: none: " ++ none_text, try lineText(a, null, none_text));
}

test "M4b-1 R13: pass, a failing exit, interleaved stderr, AI_AGENT=cx and /bin/sh whatever SHELL says" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    var e = try env(a, &.{.{ "SHELL", "/bin/csh" }});
    const ok = try run(testing.allocator, testing.io, a, .{ .cmd = "echo one; echo two >&2; echo \"agent=$AI_AGENT shell=$0\"", .cwd = dir, .env = &e, .timeout_s = 30 });
    try testing.expect(ok.passed);
    try testing.expectEqualStrings("one\ntwo\nagent=cx shell=/bin/sh\n", ok.tail);
    const bad = try run(testing.allocator, testing.io, a, .{ .cmd = "echo broken; exit 3", .cwd = dir, .env = &e, .timeout_s = 30 });
    try testing.expect(!bad.passed and !bad.timed_out);
    try testing.expectEqual(@as(?u8, 3), bad.exit_code);
    try testing.expectEqualStrings("broken\n", bad.tail);
    // Nothing is left in the folder.
    var it = tmp.dir.iterate();
    try testing.expectEqual(null, try it.next(testing.io));
}

test "M4b-1 R13: a timeout kills a sleeping group; a cancel stops it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var e = try env(a, &.{});
    const start = std.Io.Timestamp.now(testing.io, .awake).toMilliseconds();
    const slow = try run(testing.allocator, testing.io, a, .{ .cmd = "sleep 30 & sleep 30; echo never", .cwd = "/tmp", .env = &e, .timeout_s = 1 });
    try testing.expect(!slow.passed and slow.timed_out);
    try testing.expect(std.Io.Timestamp.now(testing.io, .awake).toMilliseconds() - start < 10_000);
    var flag = std.atomic.Value(bool).init(true);
    const stopped = try run(testing.allocator, testing.io, a, .{ .cmd = "sleep 30", .cwd = "/tmp", .env = &e, .timeout_s = 60, .cancel = &flag });
    try testing.expect(!stopped.passed and stopped.cancelled);
}

test "M4b-1 R13: 3 MiB of output still passes; the kept part is the last 64 KiB" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var e = try env(a, &.{});
    const r = try run(testing.allocator, testing.io, a, .{ .cmd = "head -c 3145728 /dev/zero | tr '\\0' y; echo; echo the-last-line", .cwd = "/tmp", .env = &e, .timeout_s = 60 });
    try testing.expect(r.passed);
    try testing.expectEqual(@as(usize, max_kept_bytes), r.tail.len);
    try testing.expect(std.mem.endsWith(u8, r.tail, "\nthe-last-line\n"));
}

test "M4b-1 R10: a fix turn gets the last 16 KiB without control characters but line breaks and tabs" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try a.alloc(u8, 40 * 1024);
    @memset(out, 'x');
    const text = try std.mem.concat(a, u8, &.{ "\x1b[2Jstart\n", out, "\n\tend\x07\n" });
    const got = try fixText(a, text);
    try testing.expect(got.len <= max_fix_bytes);
    try testing.expect(std.mem.endsWith(u8, got, "\n\tend\n"));
    for (got) |c| try testing.expect(c >= 0x20 or c == '\n' or c == '\t');
}
