//! Runs the command hooks of one firing (M2c R11, R14). Each one runs as `/bin/sh -c <command>`
//! in the project root, in its own process group, with cx's environment plus `AI_AGENT=cx`,
//! `CX_PROJECT_DIR` and `CLAUDE_PROJECT_DIR`, and the payload on stdin. stdout and stderr are
//! read apart, at most 64 KiB each; more is cut, and the group is not killed for it. A timeout
//! or Esc (`Ctx.cancel`) kills the group; members still running 200 ms after the direct child
//! exited are killed too. Identical command strings run once per firing. The hooks of a firing
//! run at once, at most `max_parallel` at a time, and their results are combined in config
//! order, the user's first.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const config = @import("../config/config.zig");
const names = @import("names.zig");
const verdict = @import("verdict.zig");
const process = shared.process;

pub const max_stream_bytes = 64 * 1024;
/// Most hooks that run at the same time. `shared.process` has 32 process groups for all of cx,
/// background shell jobs included; the rest of a firing waits for the next wave.
pub const max_parallel = 16;
/// R11: what is left of a group 200 ms after its direct child exited is killed.
const linger_ms = 200;

pub const Ctx = struct {
    /// Thread-safe.
    gpa: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    /// The project root: cwd of every hook and value of CX_PROJECT_DIR and CLAUDE_PROJECT_DIR.
    root: []const u8,
    cancel: ?*const std.atomic.Value(bool) = null,
};

pub const Selected = struct { hook: config.Hook, project: bool };

/// R11: runs the hooks of `list` whose matcher fits `cx_tool` (tool events only), identical
/// command strings once, all at once, and combines what they gave (R14). Never fails a turn:
/// only `error.OutOfMemory` comes out. A `payload_json` over `payload.max_bytes` starts no hook:
/// each is a failed hook. After Esc (`ctx.cancel`) no more hooks start; each that did not is
/// a stopped one.
pub fn fire(ctx: Ctx, a: std.mem.Allocator, event: config.HookEvent, payload_json: []const u8, list: []const Selected, cx_tool: ?[]const u8) error{OutOfMemory}!verdict.Outcome {
    const chosen = try choose(a, event, list, cx_tool);
    if (chosen.len == 0) return .{};

    var env = try ctx.env.clone(ctx.gpa);
    defer env.deinit();
    try env.put("CX_PROJECT_DIR", ctx.root);
    try env.put("CLAUDE_PROJECT_DIR", ctx.root);

    const jobs = try a.alloc(Job, chosen.len);
    for (jobs, chosen) |*j, s| j.* = .{ .ctx = &ctx, .env = &env, .hook = s.hook, .payload = payload_json };
    // Every path frees what the processes gave, after it was copied to `a`.
    defer for (jobs) |*j| j.free(ctx.gpa);
    {
        // Esc reaches the hooks through `ctx.cancel`; the wait for them is not cut short.
        const was = ctx.io.swapCancelProtection(.blocked);
        defer _ = ctx.io.swapCancelProtection(was);
        var start: usize = 0;
        while (start < jobs.len) : (start += max_parallel) {
            const wave = jobs[start..@min(jobs.len, start + max_parallel)];
            if (payload_json.len > process.max_split_stdin_bytes) {
                for (wave) |*j| j.got = error.PayloadTooLarge;
                continue;
            }
            if (if (ctx.cancel) |c| c.load(.acquire) else false) {
                for (wave) |*j| j.got = error.Canceled;
                continue;
            }
            var group: std.Io.Group = .init;
            for (wave) |*j| group.concurrent(ctx.io, Job.go, .{j}) catch Job.go(j);
            group.await(ctx.io) catch unreachable; // cancellation is blocked
        }
    }
    const from = try a.alloc(verdict.From, jobs.len);
    for (jobs, chosen, from) |*j, s, *out| out.* = .{
        .one = try verdict.ofRun(a, s.hook, try j.ran(a)),
        .project = s.project,
        .source = s.hook.source,
    };
    return verdict.combine(a, from);
}

/// The hooks of `event` that fit `cx_tool`, without a command that came before.
fn choose(a: std.mem.Allocator, event: config.HookEvent, list: []const Selected, cx_tool: ?[]const u8) error{OutOfMemory}![]const Selected {
    var out: std.ArrayList(Selected) = .empty;
    if (event == .SubagentStop) return out.items; // from M3, with subagents
    next: for (list) |s| {
        if (s.hook.event != event) continue;
        if (config.hook_rules.isToolEvent(event)) {
            if (cx_tool) |tool| if (!try names.matches(a, s.hook.matcher, tool)) continue;
        }
        for (out.items) |o| if (std.mem.eql(u8, o.hook.command, s.hook.command)) continue :next;
        try out.append(a, s);
    }
    return out.items;
}

const Job = struct {
    ctx: *const Ctx,
    env: *const std.process.Environ.Map,
    hook: config.Hook,
    payload: []const u8,
    got: anyerror!process.SplitResult = error.NotStarted,

    fn go(j: *Job) void {
        const argv = [_][]const u8{ "/bin/sh", "-c", j.hook.command };
        j.got = process.runSplit(j.ctx.gpa, j.ctx.io, .{
            .argv = &argv,
            .cwd = j.ctx.root,
            .env = j.env,
            .timeout_ms = @as(u64, j.hook.timeout_s) * 1000,
            .cancel = j.ctx.cancel,
            .linger_ms = linger_ms,
            .stdin_bytes = j.payload,
        }, .{ .stdout_bytes = max_stream_bytes, .stderr_bytes = max_stream_bytes });
    }

    /// What the hook gave, its output copied to `a`.
    fn ran(j: *const Job, a: std.mem.Allocator) error{OutOfMemory}!verdict.Ran {
        const r = j.got catch |e| return switch (e) {
            error.Canceled => .{ .cancelled = true },
            else => .{ .start_error = e },
        };
        return .{
            .exit_code = r.exit_code,
            .signaled = r.signaled,
            .timed_out = r.timed_out,
            .cancelled = r.cancelled,
            .stdout = try a.dupe(u8, r.stdout),
            .stderr = try a.dupe(u8, r.stderr),
            .stdout_cut = r.stdout_cut,
            .stderr_cut = r.stderr_cut,
        };
    }

    fn free(j: *Job, gpa: std.mem.Allocator) void {
        if (j.got) |r| r.deinit(gpa) else |_| {}
        j.got = error.NotStarted;
    }
};

// ---------------------------------------------------------------- tests

const Fixture = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    env: std.process.Environ.Map,
    root: []const u8,
    cancel: std.atomic.Value(bool) = .init(false),

    /// On the heap: `fire` gets a pointer to `cancel`.
    fn init() !*Fixture {
        const gpa = std.testing.allocator;
        const f = try gpa.create(Fixture);
        errdefer gpa.destroy(f);
        f.* = .{ .tmp = std.testing.tmpDir(.{}), .arena = .init(gpa), .env = .init(gpa), .root = "" };
        errdefer f.deinitFields();
        f.root = try f.tmp.dir.realPathFileAlloc(std.testing.io, ".", f.arena.allocator());
        try f.env.put("PATH", "/usr/bin:/bin");
        return f;
    }
    fn deinitFields(f: *Fixture) void {
        f.env.deinit();
        f.arena.deinit();
        f.tmp.cleanup();
    }
    fn deinit(f: *Fixture) void {
        f.deinitFields();
        std.testing.allocator.destroy(f);
    }
    fn ctx(f: *Fixture) Ctx {
        return .{ .gpa = std.testing.allocator, .io = std.testing.io, .env = &f.env, .root = f.root, .cancel = &f.cancel };
    }
    fn fireOn(f: *Fixture, event: config.HookEvent, list: []const Selected, cx_tool: ?[]const u8) !verdict.Outcome {
        return fire(f.ctx(), f.arena.allocator(), event, "{\"hook_event_name\":\"test\"}", list, cx_tool);
    }
    fn exists(f: *Fixture, name: []const u8) bool {
        f.tmp.dir.access(std.testing.io, name, .{}) catch return false;
        return true;
    }
    fn read(f: *Fixture, name: []const u8) ![]u8 {
        return f.tmp.dir.readFileAlloc(std.testing.io, name, f.arena.allocator(), .limited(1 << 20));
    }
};

const user_source = "/home/me/.cx/config.jsonc";
const project_source = "/repo/cx.jsonc";

fn user(event: config.HookEvent, matcher: []const u8, command: []const u8) Selected {
    return .{ .hook = .{ .event = event, .matcher = matcher, .command = command, .source = user_source }, .project = false };
}

fn project(event: config.HookEvent, matcher: []const u8, command: []const u8) Selected {
    return .{ .hook = .{ .event = event, .matcher = matcher, .command = command, .source = project_source }, .project = true };
}

fn nowMs() i64 {
    return std.Io.Timestamp.now(std.testing.io, .awake).toMilliseconds();
}

/// Waits up to 2 s for `pid` to be gone (a killed process may linger briefly as a zombie of init).
fn expectGone(pid: std.posix.pid_t) !void {
    for (0..200) |_| {
        std.posix.kill(pid, @fromBackingInt(@intCast(0))) catch |e| switch (e) {
            error.ProcessNotFound => return,
            else => return e,
        };
        try std.testing.io.sleep(.fromMilliseconds(10), .awake);
    }
    return error.ProcessStillRuns;
}

test "R14: exit 0 with JSON, exit 0 with text, exit 2 with stderr, and other exits" {
    const f = try Fixture.init();
    defer f.deinit();
    {
        const o = try f.fireOn(.PreToolUse, &.{user(.PreToolUse, "", "printf '%s' '{\"hookSpecificOutput\":{\"hookEventName\":\"PreToolUse\",\"permissionDecision\":\"deny\",\"permissionDecisionReason\":\"no Bash\"}}'")}, "shell");
        try std.testing.expectEqual(verdict.Decision.deny, o.decision);
        try std.testing.expectEqualStrings("no Bash", o.reason);
        try std.testing.expectEqual(@as(usize, 0), o.warnings.len);
    }
    {
        const o = try f.fireOn(.UserPromptSubmit, &.{user(.UserPromptSubmit, "", "printf 'remember the tests'")}, null);
        try std.testing.expectEqual(verdict.Decision.none, o.decision);
        try std.testing.expect(std.mem.indexOf(u8, o.context, "remember the tests") != null);
    }
    {
        // Exit 2 of a PreToolUse hook is a deny (Task 4's `blocking`).
        const o = try f.fireOn(.PreToolUse, &.{user(.PreToolUse, "", "printf 'not now' >&2; exit 2")}, "shell");
        try std.testing.expectEqual(verdict.Decision.deny, o.decision);
        try std.testing.expectEqualStrings("not now", o.reason);
    }
    {
        const o = try f.fireOn(.PreToolUse, &.{user(.PreToolUse, "", "exit 2")}, "shell");
        try std.testing.expectEqual(verdict.Decision.deny, o.decision);
        try std.testing.expectEqualStrings("blocked by hook", o.reason);
    }
    {
        // Exit 2 of any other event is a block.
        const o = try f.fireOn(.Stop, &.{user(.Stop, "", "printf 'go on' >&2; exit 2")}, null);
        try std.testing.expectEqual(verdict.Decision.block, o.decision);
        try std.testing.expectEqualStrings("go on", o.reason);
    }
    for ([_][2][]const u8{
        .{ "printf 'x' >&2; exit 1", "hook PreToolUse (" ++ user_source ++ "): exit code 1" },
        .{ "exit 3", "hook PreToolUse (" ++ user_source ++ "): exit code 3" },
        .{ "kill -9 $$", "hook PreToolUse (" ++ user_source ++ "): killed by signal" },
    }) |c| {
        const o = try f.fireOn(.PreToolUse, &.{user(.PreToolUse, "", c[0])}, "shell");
        errdefer std.debug.print("{s}\n", .{c[0]});
        try std.testing.expectEqual(verdict.Decision.none, o.decision);
        try std.testing.expectEqual(@as(usize, 1), o.warnings.len);
        try std.testing.expectEqualStrings(c[1], o.warnings[0]);
    }
}

test "R14: exit 2 with 100 KiB of stderr denies with the cut stderr; 1 MiB of stdout is cut and not read" {
    const f = try Fixture.init();
    defer f.deinit();
    {
        const o = try f.fireOn(.PreToolUse, &.{user(.PreToolUse, "", "head -c 102400 /dev/zero | tr '\\0' e >&2; exit 2")}, "shell");
        try std.testing.expectEqual(verdict.Decision.deny, o.decision);
        // Exactly what was read: the first 64 KiB, all `e`.
        try std.testing.expectEqual(@as(usize, max_stream_bytes), o.reason.len);
        try std.testing.expect(std.mem.allEqual(u8, o.reason, 'e'));
    }
    {
        const t0 = nowMs();
        const o = try f.fireOn(.PreToolUse, &.{user(.PreToolUse, "", "head -c 1048576 /dev/zero | tr '\\0' a; exit 0")}, "shell");
        // The stream was cut, not the group killed: the hook ran to its end.
        try std.testing.expect(nowMs() - t0 < 5000);
        try std.testing.expectEqual(verdict.Decision.none, o.decision);
        try std.testing.expectEqual(@as(usize, 1), o.warnings.len);
        try std.testing.expect(std.mem.endsWith(u8, o.warnings[0], "stdout over 64 KiB; its JSON is not read"));
    }
}

test "R14: cutting one stream leaves the other whole" {
    const f = try Fixture.init();
    defer f.deinit();
    {
        // 100 KiB on stderr is cut; 60 KiB on stdout (exit 0) is read whole.
        const o = try f.fireOn(.UserPromptSubmit, &.{user(.UserPromptSubmit, "", "head -c 102400 /dev/zero | tr '\\0' e >&2; head -c 61440 /dev/zero | tr '\\0' o; exit 0")}, null);
        try std.testing.expectEqual(@as(usize, 0), o.warnings.len);
        try std.testing.expectEqual(@as(usize, 61440), o.context.len);
        try std.testing.expect(std.mem.allEqual(u8, o.context, 'o'));
    }
    {
        // 100 KiB on stdout is cut; the stderr of exit 2 is read whole.
        const o = try f.fireOn(.UserPromptSubmit, &.{user(.UserPromptSubmit, "", "head -c 102400 /dev/zero | tr '\\0' o; printf 'too vague' >&2; exit 2")}, null);
        try std.testing.expectEqual(verdict.Decision.block, o.decision);
        try std.testing.expectEqualStrings("too vague", o.reason);
    }
}

test "R11: a timeout kills the hook's whole group, and cx goes on" {
    const f = try Fixture.init();
    defer f.deinit();
    var slow = user(.UserPromptSubmit, "", "sleep 30 & echo $! > child.pid; wait");
    slow.hook.timeout_s = 1;
    const t0 = nowMs();
    const o = try f.fireOn(.UserPromptSubmit, &.{slow}, null);
    try std.testing.expect(nowMs() - t0 < 3000);
    try std.testing.expectEqual(verdict.Decision.none, o.decision);
    try std.testing.expectEqual(@as(usize, 1), o.warnings.len);
    try std.testing.expectEqualStrings("hook UserPromptSubmit (" ++ user_source ++ "): timed out after 1 s", o.warnings[0]);
    const pid = try std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, try f.read("child.pid"), " \n"), 10);
    try expectGone(pid);
}

test "R11: Esc kills a running hook within 1.5 s, not after its 30 s" {
    const f = try Fixture.init();
    defer f.deinit();
    const Flip = struct {
        fn go(c: *std.atomic.Value(bool)) void {
            std.testing.io.sleep(.fromMilliseconds(100), .awake) catch {};
            c.store(true, .release);
        }
    };
    var flip = try std.testing.io.concurrent(Flip.go, .{&f.cancel});
    defer flip.cancel(std.testing.io);
    const t0 = nowMs();
    const o = try f.fireOn(.Stop, &.{user(.Stop, "", "sleep 30")}, null);
    // Esc comes at 100 ms and is polled every 50 ms; the rest is slack for a loaded CI machine.
    try std.testing.expect(nowMs() - t0 < 1500);
    try std.testing.expectEqual(@as(usize, 1), o.warnings.len);
    try std.testing.expectEqualStrings("hook Stop (" ++ user_source ++ "): stopped", o.warnings[0]);
}

test "R11, R14: the hooks of one firing run at once, and their reasons keep the config's order" {
    const f = try Fixture.init();
    defer f.deinit();
    const t0 = nowMs();
    // The first one ends last. One after the other they take 2.2 s; at once, about 1.2 s.
    const o = try f.fireOn(.PreToolUse, &.{
        user(.PreToolUse, "", "sleep 1.2; printf one >&2; exit 2"),
        project(.PreToolUse, "", "sleep 1; printf two >&2; exit 2"),
    }, "shell");
    try std.testing.expect(nowMs() - t0 < 1900);
    try std.testing.expectEqual(verdict.Decision.deny, o.decision);
    try std.testing.expectEqualStrings("one\ntwo", o.reason);
}

test "R11: identical commands run once per firing" {
    const f = try Fixture.init();
    defer f.deinit();
    _ = try f.fireOn(.UserPromptSubmit, &.{
        user(.UserPromptSubmit, "", "echo x >> count.txt"),
        project(.UserPromptSubmit, "", "echo x >> count.txt"),
        project(.UserPromptSubmit, "", "echo y >> other.txt"),
    }, null);
    try std.testing.expectEqualStrings("x\n", try f.read("count.txt"));
    try std.testing.expectEqualStrings("y\n", try f.read("other.txt"));
    // A second firing runs it again.
    _ = try f.fireOn(.UserPromptSubmit, &.{user(.UserPromptSubmit, "", "echo x >> count.txt")}, null);
    try std.testing.expectEqualStrings("x\nx\n", try f.read("count.txt"));
}

test "R11: a hook runs in the project root with cx's environment, both project variables and the payload on stdin" {
    const f = try Fixture.init();
    defer f.deinit();
    const o = try f.fireOn(.UserPromptSubmit, &.{user(.UserPromptSubmit, "", "printf '%s|%s|%s|%s|' \"$(pwd -P)\" \"$CX_PROJECT_DIR\" \"$CLAUDE_PROJECT_DIR\" \"$AI_AGENT\"; cat")}, null);
    const want = try std.fmt.allocPrint(f.arena.allocator(), "{s}|{s}|{s}|cx|{{\"hook_event_name\":\"test\"}}", .{ f.root, f.root, f.root });
    try std.testing.expect(std.mem.indexOf(u8, o.context, want) != null);
}

test "R11: a payload of 1 MiB is read whole by a hook that writes before it reads" {
    const f = try Fixture.init();
    defer f.deinit();
    const big = try f.arena.allocator().alloc(u8, process.max_split_stdin_bytes);
    @memset(big, 'a');
    const o = try fire(f.ctx(), f.arena.allocator(), .UserPromptSubmit, big, &.{user(.UserPromptSubmit, "", "printf started; wc -c | tr -d ' '")}, null);
    try std.testing.expectEqual(@as(usize, 0), o.warnings.len);
    try std.testing.expect(std.mem.indexOf(u8, o.context, "started1048576") != null);
}

test "R4: a matcher names Claude Code's tool or cx's, whole; other events ignore it" {
    const f = try Fixture.init();
    defer f.deinit();
    _ = try f.fireOn(.PreToolUse, &.{
        user(.PreToolUse, "Bash", "touch bash"),
        user(.PreToolUse, "shell", "touch cx"),
        user(.PreToolUse, "Edit|Write", "touch edit"),
        user(.PreToolUse, ".*", "touch dotstar"),
        user(.PreToolUse, "", "touch all"),
        user(.PreToolUse, "*", "touch star"),
        user(.PreToolUse, "Bas", "touch bas"),
        // Another event's hook in the list does not run.
        user(.PostToolUse, "", "touch post"),
    }, "shell");
    for ([_][]const u8{ "bash", "cx", "dotstar", "all", "star" }) |n| try std.testing.expect(f.exists(n));
    for ([_][]const u8{ "edit", "bas", "post" }) |n| try std.testing.expect(!f.exists(n));
    _ = try f.fireOn(.UserPromptSubmit, &.{user(.UserPromptSubmit, "Edit", "touch prompt")}, null);
    try std.testing.expect(f.exists("prompt"));
}

test "R1: SubagentStop never fires, and nothing selected runs nothing" {
    const f = try Fixture.init();
    defer f.deinit();
    const o = try f.fireOn(.SubagentStop, &.{user(.SubagentStop, "", "touch sub")}, null);
    try std.testing.expect(!f.exists("sub"));
    try std.testing.expectEqual(verdict.Decision.none, o.decision);
    const none = try f.fireOn(.Stop, &.{}, null);
    try std.testing.expectEqual(@as(usize, 0), none.warnings.len);
}

test "R11: more hooks than run at once all run, in waves" {
    const f = try Fixture.init();
    defer f.deinit();
    const a = f.arena.allocator();
    var list: std.ArrayList(Selected) = .empty;
    for (0..max_parallel + 4) |i| try list.append(a, user(.Stop, "", try std.fmt.allocPrint(a, "touch done{d}", .{i})));
    const o = try f.fireOn(.Stop, list.items, null);
    try std.testing.expectEqual(@as(usize, 0), o.warnings.len);
    for (0..max_parallel + 4) |i| try std.testing.expect(f.exists(try std.fmt.allocPrint(a, "done{d}", .{i})));
}

test "R11: after Esc no hook starts, also in a later wave" {
    const f = try Fixture.init();
    defer f.deinit();
    const a = f.arena.allocator();
    f.cancel.store(true, .release);
    var list: std.ArrayList(Selected) = .empty;
    for (0..max_parallel + 2) |i| try list.append(a, user(.Stop, "", try std.fmt.allocPrint(a, "touch done{d}", .{i})));
    const o = try f.fireOn(.Stop, list.items, null);
    for (0..max_parallel + 2) |i| try std.testing.expect(!f.exists(try std.fmt.allocPrint(a, "done{d}", .{i})));
    try std.testing.expectEqual(verdict.Decision.none, o.decision);
    for (o.warnings) |w| try std.testing.expect(std.mem.endsWith(u8, w, ": stopped"));
}

test "R11, R14: a payload over 1 MiB starts no hook; each is a failed hook with a warning" {
    const f = try Fixture.init();
    defer f.deinit();
    const big = try f.arena.allocator().alloc(u8, process.max_split_stdin_bytes + 1);
    @memset(big, 'a');
    const o = try fire(f.ctx(), f.arena.allocator(), .PreToolUse, big, &.{user(.PreToolUse, "", "touch ran; exit 2")}, "shell");
    try std.testing.expect(!f.exists("ran"));
    try std.testing.expectEqual(verdict.Decision.none, o.decision);
    try std.testing.expectEqual(@as(usize, 1), o.warnings.len);
    try std.testing.expectEqualStrings("hook PreToolUse (" ++ user_source ++ "): could not start (PayloadTooLarge)", o.warnings[0]);
}
