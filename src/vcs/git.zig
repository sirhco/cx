//! M3b R30: every git command that cx runs itself. First the safety check that auto mode uses
//! (given by the caller: `vcs` cannot import `tools`); then git, found in a `PATH` without the
//! project's folders, with the settings that start programs turned off on its command line, only
//! the user's own `GIT_*` variables, and caps on time and output.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const testing = @import("testing.zig");

/// The git folder of the project at `real_root` when git can start no program there; null when it
/// can, or when that cannot be told. `tools.git_files.checkAt`.
pub const SafeCheck = *const fn (arena: std.mem.Allocator, io: std.Io, real_root: []const u8) error{ OutOfMemory, Canceled }!?[]const u8;

/// `Failed` and `NotARepository` leave their text in `Git.why`. `Canceled`: a cancel of the task
/// (`std.Io`); the cancel flag gives `Failed`.
pub const Error = error{ OutOfMemory, Canceled, Failed, NotARepository };

pub const unsafe_text = "cx does not run git in this repository: its settings or files could make git start other programs";
pub const not_a_repository_text = "not in a git repository";
/// R35: the longest a command may take.
pub const default_timeout_ms: u64 = 30_000;
/// R35: the most bytes a command may write.
pub const max_output_bytes = 1 << 20;
const max_stderr_bytes = 64 * 1024;
/// The most bytes of the reason in a failure's text.
pub const max_reason_bytes = 200;

/// A command that only reads takes no optional locks.
pub const Kind = enum { read, write };

pub const Out = struct { code: u8, stdout: []const u8 };

pub const Git = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    /// The caller's environment; each command gets a cleaned copy.
    env: *const std.process.Environ.Map,
    safe: SafeCheck,
    /// Stops a running command; null: only its time does.
    cancel: ?*const std.atomic.Value(bool) = null,
    /// Hidden from failure texts.
    secrets: []const []const u8 = &.{},
    timeout_ms: u64 = default_timeout_ms,
    /// The text of the last `Failed` or `NotARepository`, in the arena of that call.
    why: []const u8 = "",
    /// After a `Failed` from `run` or `exec`: git ran to its end and exited with a failing code.
    /// False when it was stopped (cancel, time, signal), could not start, or did not fail.
    exited: bool = false,

    pub fn fail(g: *Git, text: []const u8) error{Failed} {
        g.why = text;
        return error.Failed;
    }

    /// `git <args>` in `dir` (absolute): its stdout, in `arena`. Any exit but 0 fails.
    pub fn run(g: *Git, arena: std.mem.Allocator, dir: []const u8, args: []const []const u8, kind: Kind) Error![]const u8 {
        return (try g.exec(arena, dir, args, kind, &.{0})).stdout;
    }

    /// `run` for a command whose exit codes in `ok` are answers, such as `check-ignore`'s 1.
    pub fn exec(g: *Git, arena: std.mem.Allocator, dir: []const u8, args: []const []const u8, kind: Kind, ok: []const u8) Error!Out {
        const sub = subOf(args);
        g.exited = false;
        const real = std.Io.Dir.realPathFileAbsoluteAlloc(g.io, dir, arena) catch |e| switch (e) {
            error.OutOfMemory, error.Canceled => |x| return x,
            else => return g.fail(try std.fmt.allocPrint(arena, "git {s}: the folder {s} cannot be found ({t})", .{ sub, try shared.sanitize.line(arena, dir), e })),
        };
        const git_dir = try g.safe(arena, g.io, real) orelse return g.fail(unsafe_text);
        // Nothing is found in `/dev/null`. An empty PATH would be the current folder for some programs.
        const path = try shared.git_env.programPath(arena, g.io, g.env.get("PATH"), real, git_dir) orelse "/dev/null";
        const program = try find(arena, g.io, path) orelse return g.fail("git was not found in PATH");
        var env = try shared.git_env.clean(g.gpa, g.env);
        defer env.deinit();
        try env.put("PATH", path);
        try env.put("GIT_TERMINAL_PROMPT", "0");
        // git would start a transport for an object that is missing.
        try env.put("GIT_NO_LAZY_FETCH", "1");
        if (kind == .read) try env.put("GIT_OPTIONAL_LOCKS", "0");
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.append(arena, program);
        for (shared.git_env.settings) |s| try argv.appendSlice(arena, &.{ "-c", try std.fmt.allocPrint(arena, "{s}={s}", .{ s[0], s[1] }) });
        // A user's `worktree.useRelativePaths` would write `extensions.relativeWorktrees`, which the
        // safety check refuses, and relative `gitdir` files, which `Worktrees` does not read.
        try argv.appendSlice(arena, &.{ "-c", "worktree.useRelativePaths=false" });
        try argv.appendSlice(arena, args);
        const res = shared.process.runSplit(g.gpa, g.io, .{ .argv = argv.items, .cwd = dir, .env = &env, .timeout_ms = g.timeout_ms, .cancel = g.cancel }, .{ .stdout_bytes = max_output_bytes, .stderr_bytes = max_stderr_bytes }) catch |e| switch (e) {
            error.OutOfMemory, error.Canceled => |x| return x,
            else => return g.fail(try std.fmt.allocPrint(arena, "git {s} could not start: {t}", .{ sub, e })),
        };
        defer res.deinit(g.gpa);
        if (res.cancelled) return g.fail(try std.fmt.allocPrint(arena, "git {s} was cancelled", .{sub}));
        if (res.timed_out) return g.fail(if (g.timeout_ms < 1000)
            try std.fmt.allocPrint(arena, "git {s} took longer than {d} ms", .{ sub, g.timeout_ms })
        else
            try std.fmt.allocPrint(arena, "git {s} took longer than {d} s", .{ sub, g.timeout_ms / 1000 }));
        if (res.stdout_cut) return g.fail(try std.fmt.allocPrint(arena, "git {s} wrote more than 1 MiB", .{sub}));
        const code = res.exit_code orelse return g.fail(try std.fmt.allocPrint(arena, "git {s} failed: it was stopped by a signal", .{sub}));
        if (std.mem.indexOfScalar(u8, ok, code) == null) {
            const text = try g.reason(arena, sub, res.stderr, code);
            g.exited = true;
            return g.fail(text);
        }
        return .{ .code = code, .stdout = try arena.dupe(u8, res.stdout) };
    }

    /// `git <sub> failed: <first stderr line>`, redacted, its controls written out, cut to 200 bytes.
    fn reason(g: *Git, arena: std.mem.Allocator, sub: []const u8, stderr: []const u8, code: u8) error{OutOfMemory}![]const u8 {
        var lines = std.mem.splitScalar(u8, stderr, '\n');
        const first = std.mem.trim(u8, lines.first(), " \t\r");
        if (first.len == 0) return std.fmt.allocPrint(arena, "git {s} failed: exit status {d}", .{ sub, code });
        const shown = try shared.sanitize.visible(arena, try shared.secret.redact(arena, first, g.secrets));
        return std.fmt.allocPrint(arena, "git {s} failed: {s}", .{ sub, cut(shown, max_reason_bytes) });
    }
};

/// The git subcommand of `args`: the first argument after leading `-c <key=value>` pairs, so
/// that a failure says `git commit failed: …` and not `git -c failed: …` (M4b-1 R9).
fn subOf(args: []const []const u8) []const u8 {
    var i: usize = 0;
    while (i + 1 < args.len and std.mem.eql(u8, args[i], "-c")) i += 2;
    return if (i < args.len) args[i] else "";
}

/// The first `git` in `path` that is a regular file that may be run.
fn find(arena: std.mem.Allocator, io: std.Io, path: []const u8) error{ OutOfMemory, Canceled }!?[]const u8 {
    var dirs = std.mem.splitScalar(u8, path, ':');
    while (dirs.next()) |dir| {
        if (dir.len == 0 or dir[0] != '/') continue;
        const full = try std.fs.path.join(arena, &.{ dir, "git" });
        const st = std.Io.Dir.cwd().statFile(io, full, .{}) catch |e| switch (e) {
            error.Canceled => return error.Canceled,
            else => continue,
        };
        if (st.kind != .file) continue;
        std.Io.Dir.cwd().access(io, full, .{ .execute = true }) catch |e| switch (e) {
            error.Canceled => return error.Canceled,
            else => continue,
        };
        return full;
    }
    return null;
}

/// At most `max` bytes of `text`, a `sanitize.visible` result: not ending inside a UTF-8 sequence
/// or inside a written-out `\x1b` or `\u{202e}`.
fn cut(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    var n = max;
    while (n > 0 and (text[n] & 0xc0) == 0x80) n -= 1;
    // A written-out character is at most 10 bytes (`\u{10ffff}`): one that starts in the last 9
    // and ends past the cut is left out whole.
    var p = n -| 9;
    while (p < n) : (p += 1) {
        if (text[p] != '\\') continue;
        const end = escapeEnd(text, p) orelse continue;
        if (end > n) return text[0..p];
        p = end - 1;
    }
    return text[0..n];
}

/// Where the written-out character `\x..` or `\u{..}` at `p` ends; null when none starts there.
fn escapeEnd(text: []const u8, p: usize) ?usize {
    if (p + 1 >= text.len) return null;
    if (text[p + 1] == 'x') return @min(p + 4, text.len);
    if (text[p + 1] != 'u' or p + 2 >= text.len or text[p + 2] != '{') return null;
    const close = std.mem.indexOfScalarPos(u8, text, p + 3, '}') orelse return null;
    return if (close - p < 10) close + 1 else null;
}

fn has(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

/// Writes the fake `git` `<base>/fake/git` that runs `body`, and makes `PATH` only its folder.
fn fakeGit(t: *testing.TestRepo, body: []const u8) !void {
    const io = std.testing.io;
    const a = t.arena.allocator();
    try t.tmp.dir.createDirPath(io, "fake");
    try t.tmp.dir.writeFile(io, .{ .sub_path = "fake/git", .data = try std.mem.concat(a, u8, &.{ "#!/bin/sh\n", body, "\n" }) });
    try t.sh(t.base, "chmod +x fake/git");
    try t.env.put("PATH", try t.path("fake"));
}

test "M3b R30: git gets cx's settings on its command line and a clean environment" {
    const t = try testing.TestRepo.init(false);
    defer t.deinit();
    const a = t.arena.allocator();
    try t.env.put("GIT_DIR", "/elsewhere");
    try t.env.put("GIT_CONFIG_COUNT", "0");
    try fakeGit(t, "/usr/bin/env; echo \"args: $*\"");
    var g = t.git();
    const read = try g.run(a, t.root, &.{"status"}, .read);
    for ([_][]const u8{ "GIT_NO_LAZY_FETCH=1\n", "GIT_OPTIONAL_LOCKS=0\n", "GIT_TERMINAL_PROMPT=0\n", "AI_AGENT=cx\n", "GIT_CONFIG_GLOBAL=/dev/null\n", "GIT_CONFIG_COUNT=0\n", "args: -c diff.autoRefreshIndex=false -c core.fsmonitor=false -c core.hooksPath=/dev/null ", " -c gpg.ssh.program=/dev/null -c worktree.useRelativePaths=false status\n" }) |want| {
        errdefer std.debug.print("missing {s} in:\n{s}\n", .{ want, read });
        try std.testing.expect(has(read, want));
    }
    try std.testing.expect(has(read, try std.fmt.allocPrint(a, "PATH={s}\n", .{try t.path("fake")})));
    try std.testing.expect(!has(read, "GIT_DIR="));
    // A command that writes takes git's optional locks.
    const wrote = try g.run(a, t.root, &.{ "worktree", "add" }, .write);
    try std.testing.expect(has(wrote, "GIT_NO_LAZY_FETCH=1\n") and !has(wrote, "GIT_OPTIONAL_LOCKS"));
}

test "M3b R30: no git runs in a repository that the safety check refuses" {
    const t = try testing.TestRepo.init(false);
    defer t.deinit();
    try fakeGit(t, "/usr/bin/touch \"$0.ran\"");
    var g = t.git();
    g.safe = testing.refusing;
    try std.testing.expectError(error.Failed, g.run(t.arena.allocator(), t.root, &.{"status"}, .read));
    try std.testing.expectEqualStrings(unsafe_text, g.why);
    try std.testing.expect(!t.exists("fake/git.ran"));
}

test "M3b R30, R35: output past 1 MiB, a command past its time, and a failure's first line" {
    const t = try testing.TestRepo.init(false);
    defer t.deinit();
    const a = t.arena.allocator();
    try fakeGit(t,
        \\for a; do last=$a; done
        \\case "$last" in
        \\big) /usr/bin/head -c 2097152 /dev/zero ;;
        \\slow) /bin/sleep 5 ;;
        \\bad) printf 'fatal: \033[31mno\033[0m sk-secret-123 here\nsecond line\n' >&2; exit 3 ;;
        \\quiet) exit 4 ;;
        \\long) /usr/bin/head -c 300 /dev/zero | /usr/bin/tr '\000' x >&2; exit 1 ;;
        \\answer) echo yes; exit 1 ;;
        \\esac
    );
    var g = t.git();
    g.secrets = &.{"sk-secret-123"};
    try std.testing.expectError(error.Failed, g.run(a, t.root, &.{"big"}, .read));
    try std.testing.expectEqualStrings("git big wrote more than 1 MiB", g.why);
    g.timeout_ms = 1000;
    try std.testing.expectError(error.Failed, g.run(a, t.root, &.{"slow"}, .read));
    try std.testing.expectEqualStrings("git slow took longer than 1 s", g.why);
    try std.testing.expect(!g.exited);
    g.timeout_ms = default_timeout_ms;
    try std.testing.expectError(error.Failed, g.run(a, t.root, &.{"bad"}, .read));
    try std.testing.expectEqualStrings("git bad failed: fatal: \\x1b[31mno\\x1b[0m [REDACTED] here", g.why);
    try std.testing.expect(g.exited);
    try std.testing.expectError(error.Failed, g.run(a, t.root, &.{"quiet"}, .read));
    try std.testing.expectEqualStrings("git quiet failed: exit status 4", g.why);
    try std.testing.expectError(error.Failed, g.run(a, t.root, &.{"long"}, .read));
    try std.testing.expectEqual(@as(usize, "git long failed: ".len + max_reason_bytes), g.why.len);
    // An exit code that the caller expects is an answer.
    const out = try g.exec(a, t.root, &.{"answer"}, .read, &.{ 0, 1 });
    try std.testing.expectEqual(@as(u8, 1), out.code);
    try std.testing.expectEqualStrings("yes\n", out.stdout);
}

test "M3b R30: git is looked for only in the clean PATH" {
    const t = try testing.TestRepo.init(false);
    defer t.deinit();
    const a = t.arena.allocator();
    // A `git` in the project is never run.
    try t.sh(t.root, "mkdir bin && printf '#!/bin/sh\\n/usr/bin/touch \"$0.ran\"\\n' > bin/git && chmod +x bin/git");
    try t.env.put("PATH", try std.fs.path.join(a, &.{ t.root, "bin" }));
    var g = t.git();
    try std.testing.expectError(error.Failed, g.run(a, t.root, &.{"status"}, .read));
    try std.testing.expectEqualStrings("git was not found in PATH", g.why);
    try std.testing.expect(!t.exists("repo/bin/git.ran"));
}

test "M3b R30, R35: a cancel, a signal, a git that cannot start, and a time under 1 s" {
    const t = try testing.TestRepo.init(false);
    defer t.deinit();
    const a = t.arena.allocator();
    try fakeGit(t,
        \\for a; do last=$a; done
        \\case "$last" in
        \\slow) /bin/sleep 5 ;;
        \\killed) kill -9 $$ ;;
        \\esac
    );
    var g = t.git();
    var stop: std.atomic.Value(bool) = .init(true);
    g.cancel = &stop;
    try std.testing.expectError(error.Failed, g.run(a, t.root, &.{"slow"}, .read));
    try std.testing.expectEqualStrings("git slow was cancelled", g.why);
    try std.testing.expect(!g.exited);
    g.cancel = null;
    try std.testing.expectError(error.Failed, g.run(a, t.root, &.{"killed"}, .read));
    try std.testing.expectEqualStrings("git killed failed: it was stopped by a signal", g.why);
    try std.testing.expect(!g.exited);
    g.timeout_ms = 300;
    try std.testing.expectError(error.Failed, g.run(a, t.root, &.{"slow"}, .read));
    try std.testing.expectEqualStrings("git slow took longer than 300 ms", g.why);
    g.timeout_ms = default_timeout_ms;
    // A `git` whose interpreter is missing: found, but it cannot start.
    try t.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "fake/git", .data = "#!/nonexistent/sh\n" });
    try std.testing.expectError(error.Failed, g.run(a, t.root, &.{"status"}, .read));
    try std.testing.expect(std.mem.startsWith(u8, g.why, "git status could not start: "));
    try std.testing.expect(!g.exited);
}

const repeat = @import("fuzz_seed").repeat;

test "M3b R30: a failure's reason is never cut inside a written-out character" {
    // 197 bytes, then `\x1b`: a cut at 200 would end in `\x1`.
    const shown = repeat("y", 197) ++ "\\x1b" ++ "z";
    try std.testing.expectEqualStrings(repeat("y", 197), cut(shown, max_reason_bytes));
    try std.testing.expectEqualStrings(repeat("y", 194) ++ "\\x1b" ++ "zz", cut(repeat("y", 194) ++ "\\x1b" ++ "zzz", max_reason_bytes));
    try std.testing.expectEqualStrings(repeat("y", 195), cut(repeat("y", 195) ++ "\\u{202e}", max_reason_bytes));
    try std.testing.expectEqualStrings(repeat("y", 191) ++ "\\u{202e}" ++ "z", cut(repeat("y", 191) ++ "\\u{202e}" ++ "zzz", max_reason_bytes));
    try std.testing.expectEqualStrings(repeat("y", 200), cut(repeat("y", 201), max_reason_bytes));
    // Through the runner: git's stderr has the control character itself.
    const t = try testing.TestRepo.init(false);
    defer t.deinit();
    const a = t.arena.allocator();
    try fakeGit(t, "/usr/bin/head -c 197 /dev/zero | /usr/bin/tr '\\000' y >&2; printf '\\033zz\\n' >&2; exit 1");
    var g = t.git();
    try std.testing.expectError(error.Failed, g.run(a, t.root, &.{"esc"}, .read));
    try std.testing.expectEqualStrings("git esc failed: " ++ repeat("y", 197), g.why);
}

test "M4b-1 R9: the subcommand in a failure text comes after the -c settings" {
    try std.testing.expectEqualStrings("commit", subOf(&.{ "-c", "commit.gpgsign=false", "-c", "gc.auto=0", "commit", "-q" }));
    try std.testing.expectEqualStrings("status", subOf(&.{"status"}));
    try std.testing.expectEqualStrings("-c", subOf(&.{"-c"}));
}
