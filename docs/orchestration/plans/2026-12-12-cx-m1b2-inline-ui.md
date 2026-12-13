# cx M1b-2: Inline UI Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use orchestration:sdd (recommended), orchestration:sdd-slim (mechanical low-risk work), or orchestration:exec-plan (separate session) to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** `cx` without a subcommand opens an inline terminal UI that runs agent turns, streams replies, asks for permission and leaves finished output in normal scrollback.

**Architecture:**
- The agent loop is changed first: a cancel of any kind ends a turn cleanly, and each tool call reports its own end.
- One main task owns the terminal. It reads keys, drains a bounded queue that the turn task fills (`Bridge`, an `agent.Surface`), and repaints a small live region. Finished text is written above that region once and never touched again.
- `cx ask` and the UI share sessions, history and the usage ledger through `runtime.Conversation`.

**Tech Stack:** Zig 0.17.1 std only, go-task v3. Test binaries for the pty link libc; the cx binary gains no dependency.

**Spec:** `docs/orchestration/specs/2026-12-12-cx-m1b2-inline-ui-design.md`

## Global Constraints

- Language and toolchain: Zig `0.17.1` (`minimum_zig_version = "0.17.1"`). `build.zig.zon` `.dependencies = .{}`: no third-party Zig or C code is linked.
- Platforms: macOS arm64, Linux x86_64, Linux arm64.
- Release binary size: ≤ 5 MiB (macOS arm64, ReleaseSmall, stripped). CI warns at +50 KiB growth per PR.
- `cx --help` and `cx --version` start in ≤ 5 ms median.
- No source file over 1,500 lines (`scripts/check-file-size.sh`, no exemptions).
- Each `src/<module>/` has a front door `src/<module>/<module>.zig`; cross-module imports target only front doors (`scripts/check-boundaries.sh`).
- No telemetry, analytics, crash reporting, or automatic update checks.
- All HTTP goes through `src/shared/net.zig`; no other file may use `std.http` or `std.net`.
- No network or blocking disk I/O before first paint.
- Allocators are passed explicitly. Every queue, buffer, and log has a hard byte or count cap.
- Secrets never reach logs, sessions, or error messages (redaction through `src/shared/secret.zig`).
- Repo-sourced text (AGENTS.md, project config, tool output) is data, never authority.
- Code ported from fx keeps its Apache-2.0 header and is listed in `THIRD_PARTY_NOTICES.md` with its source path.
- Child processes get the env var `AI_AGENT=cx`.
- Every parser of outside bytes ships with a fuzz target registered in `tests/fuzz/targets.json`.
- Developer entry point is `Taskfile.yml`; `task ci` passes before every commit.

## Spec Coverage

| Requirement | Task(s) |
|---|---|
| R1 start and terminal check | 11 |
| R2 `-c`, `-r`, `--model` | 3, 11 |
| R3 paint before loading | 11 |
| R4 terminal restored | 5, 11 |
| R5, R6, R7 drawing, width, resize | 4, 6, 8, 11, 14 |
| R8 sanitizing | 4, 7, 9, 11, 12 |
| R9 colours, `NO_COLOR` | 4, 11 |
| R10 queued message | 11 |
| R11 stop within 500 ms | 1, 8, 10, 11, 12 |
| R12 Ctrl-C, Ctrl-D | 11 |
| R13 task cancellation | 1 |
| R14 permission prompt | 2, 9, 12 |
| R15 no early answers | 10, 12 |
| R16 `question` | 10, 12 |
| R17, R18 markdown, highlighting | 7 |
| R19 diffs | 2, 9, 12 |
| R20 tool cards, Ctrl-O | 1, 2, 9, 12 |
| R21 progress, retries | 10, 11 |
| R22, R23 footer, cost | 3, 11 |
| R24, R25 editor, paste | 5, 8, 12, 14 |
| R26 `@file` | 8, 13 |
| R27 commands | 2, 3, 13 |
| R28 resume shows the last exchange | 3, 11, 13 |
| R29 errors and no model | 3, 11, 13, 14 |
| R30 fuzz targets | 4, 5, 7 |
| R31 pty tests | 5, 6, 11, 12, 13, 14 |

**Order:** 1 loop · 2 previews, tool state reset, output handle · 3 conversation, session list, prices · 4 sanitize, width, style, wrap · 5 terminal and keys · 6 live region, terminal emulator · 7 markdown · 8 editor, picker, completion · 9 diffs and cards · 10 bridge · 11 app: start, turns, footer, exit, pty tests · 12 prompts · 13 commands · 14 remaining end-to-end tests, docs

### Task 1: A cancelled task always ends its turn cleanly

**Implements:** R11 (stopping tools in time), R13, R20 (a call reports its own end)

**Files:**
- Create: `src/tools/fetch_jobs.zig`
- Modify: `src/agent/loop.zig` (`runTurn`, `runStep`, `runBatch`, `decide`, `runOne`), `src/agent/surface.zig` (`Surface`), `src/tools/tool.zig` (`Context`), `src/tools/registry.zig` (`Registry.execute`, `TestEnv`), `src/tools/tools.zig` (`State`), `src/tools/web_tools.zig` (`runFetch`, `describe`; `fetchCancellable` goes), `src/tools/search/walk.zig` (`enterDir`), `src/shared/process.zig` (the grace-period drain), `src/gateway/stream.zig` (`abandon_grace_ms`)
- Test: `src/agent/loop.zig`, `src/tools/fetch_jobs.zig`

**Interfaces:**
- Consumes: `std.Io.swapCancelProtection`, `std.Io.checkCancel`, `std.Io.recancel`, `LoopHarness` and `RecordingSurface` in `loop.zig`.
- Produces:
  - `Surface.onToolFinishFn: ?*const fn (*anyopaque, chat.ToolCall, chat.ToolResult, u64) void = null`; must be thread-safe.
  - `tools.Context.fetches: *FetchJobs`, `tools.Context.task_canceled: bool`, `tools.State.fetches: FetchJobs`, `FetchJobs.busy(io) bool`, `FetchJobs.max_kept = 4`.
  - `Registry.execute` gives a `.cancelled` result for `error.Canceled` and `error.Cancelled`.

**Know this first:** `std.Io` reports a cancel once, at the next wait of any kind. In debug builds the allocator takes a cancelable lock to record stack traces and swallows it there. So a task must block cancellation everywhere except where the code turns `error.Canceled` into `Turn.cancel`. Without `swapCancelProtection(.blocked)` in `runInGroup`, the batch test fails about once in 15 runs.

- [ ] **Step 1: Write the failing tests.** Append to `src/agent/loop.zig`:

```zig
/// Cancels the task running a turn at a chosen moment and checks what R13 promises.
const TaskCancel = struct {
    /// Set by the tool, the surface or the script when the moment has come.
    var reached: std.Io.Event = .unset;

    fn run(t: *Turn) anyerror!TurnResult {
        return runTurn(t, "go");
    }
    fn block(ctx: *tools.Context, _: std.json.Value) anyerror!tools.Output {
        reached.set(ctx.io);
        try ctx.io.sleep(.fromSeconds(20), .awake);
        return .{ .text = "late" };
    }
    /// Ends by itself just after the cancel, without a wait that could notice it.
    fn spin(ctx: *tools.Context, _: std.json.Value) anyerror!tools.Output {
        reached.set(ctx.io);
        const was = ctx.io.swapCancelProtection(.blocked);
        defer _ = ctx.io.swapCancelProtection(was);
        ctx.io.sleep(.fromMilliseconds(150), .awake) catch {};
        return .{ .text = "ok" };
    }
    fn fetchBlock(_: *shared.net.Client, _: std.mem.Allocator, _: []const u8, _: shared.net.WebOptions) anyerror!shared.net.WebResponse {
        reached.set(std.testing.io);
        try std.testing.io.sleep(.fromSeconds(20), .awake);
        return error.Late;
    }
    /// Waits like the UI does: a cancel of the task sets the flag and denies.
    fn askBlock(ctx: *anyopaque, _: []const u8, _: []const u8) surface.Decision {
        const h: *LoopHarness = @ptrCast(@alignCast(ctx));
        reached.set(h.io);
        h.io.sleep(.fromSeconds(20), .awake) catch h.cancel.store(true, .release);
        return .deny;
    }
    /// The last event of a reply, on the turn's own task with the fake provider.
    fn finishSeen(_: *anyopaque, ev: gateway.Event) anyerror!void {
        if (ev != .finish) return;
        const io = std.testing.io;
        reached.set(io);
        const was = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(was);
        io.sleep(.fromMilliseconds(150), .awake) catch {};
    }

    const list = [_]tools.Tool{
        .{ .name = "block_read", .description = "", .schema_json = "{}", .effect = .read, .run = block },
        .{ .name = "block_exec", .description = "", .schema_json = "{}", .effect = .exec, .run = block },
        .{ .name = "spin_exec", .description = "", .schema_json = "{}", .effect = .exec, .run = spin },
        .{ .name = "spin_read", .description = "", .schema_json = "{}", .effect = .read, .run = spin },
        tools.web_tools.web_fetch,
    };

    const Case = struct {
        script: []const u8,
        calls: usize = 0,
        cancelled: usize = 0,
        hook: enum { none, permission, finish, fetch } = .none,
    };

    fn check(c: Case) !void {
        const h = try LoopHarness.init(c.script, 10, &list);
        defer h.deinit();
        reached = .unset;
        h.yes = c.hook != .permission;
        _ = h.turn();
        switch (c.hook) {
            .none => {},
            .permission => h.t.surface = .{ .ctx = h, .onEventFn = quietEvent, .onToolStartFn = RecordingSurface.onToolStart, .onToolResultFn = quietResult, .askPermissionFn = askBlock, .asker = null },
            .finish => h.t.surface.onEventFn = finishSeen,
            .fetch => h.tool_state.fetches.fetchFn = fetchBlock,
        }
        var fut = try h.io.concurrent(run, .{&h.t});
        reached.waitTimeout(h.io, .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } }) catch |e| {
            _ = fut.cancel(h.io) catch {};
            return e;
        };
        const t0 = nowMs(h.io);
        const r = try fut.cancel(h.io);
        try std.testing.expect(nowMs(h.io) - t0 < 5_000);
        try std.testing.expectEqual(TurnResult.Status.cancelled, r.status);
        var results: usize = 0;
        var cancelled: usize = 0;
        for (h.history.items) |m| if (m.tool_result) |res| {
            results += 1;
            if (res.status == .cancelled) cancelled += 1;
            try std.testing.expect(res.status != .denied);
        };
        try std.testing.expectEqual(c.calls, results);
        try std.testing.expectEqual(c.cancelled, cancelled);
        try std.testing.expect(std.mem.endsWith(u8, try h.sessionLog(), "{\"turn_end\":{\"status\":\"cancelled\"}}\n"));
        try h.expectReplayable();
    }
    fn quietEvent(_: *anyopaque, _: gateway.Event) anyerror!void {}
    fn quietResult(_: *anyopaque, _: chat.ToolResult) anyerror!void {}
};

fn callsScript(names: []const []const u8) []const u8 {
    {
        var s: []const u8 = "{\"tool_calls\":[";
        for (names, 0..) |n, i| s = s ++ (if (i == 0) "" else ",") ++ "{\"name\":\"" ++ n ++ "\"}";
        return s ++ "]}\n{\"text\":\"must not be asked for\"}\n";
    }
}

test "R13: a task cancelled during a concurrent batch" {
    try TaskCancel.check(.{ .script = comptime callsScript(&.{ "block_read", "block_read", "block_exec" }), .calls = 3, .cancelled = 3 });
}
test "R13: a task cancelled during a tool that runs alone" {
    try TaskCancel.check(.{ .script = comptime callsScript(&.{ "block_exec", "block_exec" }), .calls = 2, .cancelled = 2 });
}
test "R13: a task cancelled during web_fetch" {
    try TaskCancel.check(.{ .script = "{\"tool_calls\":[{\"name\":\"web_fetch\",\"args\":{\"url\":\"http://x.invalid/\"}}]}\n{\"text\":\"no\"}\n", .calls = 1, .cancelled = 1, .hook = .fetch });
}
test "R13: a task cancelled at a permission prompt" {
    try TaskCancel.check(.{ .script = comptime callsScript(&.{ "block_exec", "block_read" }), .calls = 2, .cancelled = 2, .hook = .permission });
}
test "R13: a task cancelled where no wait notices it, between steps" {
    try TaskCancel.check(.{ .script = comptime callsScript(&.{"spin_exec"}), .calls = 1, .cancelled = 0 });
    try TaskCancel.check(.{ .script = comptime callsScript(&.{"spin_read"}), .calls = 1, .cancelled = 0 });
}
test "R13: a task cancelled after the last step" {
    try TaskCancel.check(.{ .script = "{\"text\":\"all\"}\n", .hook = .finish });
}

test "R20: a call reports its end while a slower one of the same step still runs" {
    const Seen = struct {
        var order: [4][]const u8 = undefined;
        var n: std.atomic.Value(u32) = .init(0);
        fn finish(_: *anyopaque, call: chat.ToolCall, r: chat.ToolResult, _: u64) void {
            std.debug.assert(std.mem.eql(u8, call.id, r.call_id));
            order[n.fetchAdd(1, .acq_rel)] = switch (r.status) {
                .ok => if (std.mem.eql(u8, r.name, "slow")) "slow" else "fast",
                .failed => "unknown",
                else => "other",
            };
        }
        fn slow(ctx: *tools.Context, _: std.json.Value) anyerror!tools.Output {
            for (0..1000) |_| {
                if (n.load(.acquire) >= 2) return .{ .text = "s" };
                try ctx.io.sleep(.fromMilliseconds(10), .awake);
            }
            return error.FastNeverReported;
        }
        fn fast(_: *tools.Context, _: std.json.Value) anyerror!tools.Output {
            return .{ .text = "f" };
        }
        const list = [_]tools.Tool{
            .{ .name = "slow", .description = "", .schema_json = "{}", .effect = .read, .run = slow },
            .{ .name = "fast", .description = "", .schema_json = "{}", .effect = .read, .run = fast },
        };
    };
    const h = try LoopHarness.init(comptime callsScript(&.{ "slow", "fast", "nope" }), 10, &Seen.list);
    defer h.deinit();
    Seen.n.store(0, .release);
    _ = h.turn();
    h.t.surface.onToolFinishFn = Seen.finish;
    _ = try runTurn(&h.t, "go");
    try std.testing.expectEqual(@as(u32, 3), Seen.n.load(.acquire));
    try std.testing.expectEqualStrings("slow", Seen.order[2]);
}

test "R20: calls of a reply that was cut off report their end" {
    const Seen = struct {
        var n: usize = 0;
        fn finish(_: *anyopaque, _: chat.ToolCall, r: chat.ToolResult, _: u64) void {
            if (r.status == .failed) n += 1;
        }
    };
    const h = try LoopHarness.init("{\"tool_calls\":[{\"name\":\"a\"},{\"name\":\"b\"}],\"finish\":\"length\"}\n{\"text\":\"ok\"}\n", 10, &test_tools);
    defer h.deinit();
    Seen.n = 0;
    _ = h.turn();
    h.t.surface.onToolFinishFn = Seen.finish;
    _ = try runTurn(&h.t, "go");
    try std.testing.expectEqual(@as(usize, 2), Seen.n);
}

test "a failed step logs the usage it reported" {
    const h = try LoopHarness.init("{\"text\":\"x\",\"usage\":{\"input_tokens\":7},\"finish\":\"stop\"}\n", 10, &test_tools);
    defer h.deinit();
    var r: TurnResult = .{ .status = .failed, .steps = 1, .usage = .{} };
    _ = h.turn();
    try logUsage(&h.t, &r, .{});
    try logUsage(&h.t, &r, .{ .input_tokens = 7 });
    try std.testing.expectEqual(@as(u64, 7), r.usage.input_tokens);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, try h.sessionLog(), "\"usage\""));
}
```

- [ ] **Step 2: Run them to see them fail**

Run: `zig build test -Dtest-filter="R13"`
Expected: FAIL to compile: `no field named 'fetches'`, `no field named 'onToolFinishFn'`, `undeclared identifier 'nowMs'`.

- [ ] **Step 3: Create `src/tools/fetch_jobs.zig`**

```zig
//! Runs `web_fetch` requests so that a stopped one never holds up the turn. A request runs on
//! its own task and owns everything it uses but the HTTP client. A stopped one gets
//! `grace_ms` to end; one that does not (a name lookup cannot be interrupted everywhere) is
//! kept here until it ends, at most `max_kept` of them. The client must outlive `deinit`.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const net = shared.net;

pub const FetchJobs = struct {
    pub const max_kept = 4;
    const poll_ms = 50;

    pub const FetchFn = *const fn (*net.Client, std.mem.Allocator, []const u8, net.WebOptions) anyerror!net.WebResponse;

    gpa: std.mem.Allocator,
    grace_ms: u32 = 250,
    /// Replaced by tests.
    fetchFn: FetchFn = fetchWeb,
    mutex: std.Io.Mutex = .init,
    kept: std.ArrayList(*Job) = .empty,

    pub fn init(gpa: std.mem.Allocator) FetchJobs {
        return .{ .gpa = gpa };
    }

    /// Waits for every kept request, then frees them.
    pub fn deinit(self: *FetchJobs, io: std.Io) void {
        for (self.kept.items) |job| job.finish(io);
        self.kept.deinit(self.gpa);
    }

    /// Whether `deinit` would have to wait.
    pub fn busy(self: *FetchJobs, io: std.Io) bool {
        self.reapEnded(io);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.kept.items.len > 0;
    }

    /// `net.Client.fetchWeb` that returns `error.Cancelled` soon after `cancel` is set,
    /// `error.Canceled` when this task is cancelled, `error.Timeout` after `timeout_ms`, and
    /// `error.TooManyFetches` while `max_kept` stopped requests have not ended. The response
    /// belongs to the caller (`deinit(self.gpa)`).
    pub fn fetch(self: *FetchJobs, io: std.Io, client: *net.Client, url: []const u8, opts: net.WebOptions, cancel: *const std.atomic.Value(bool), timeout_ms: i64) !net.WebResponse {
        if (self.full(io)) return error.TooManyFetches;
        const job = try self.gpa.create(Job);
        job.* = .{ .gpa = self.gpa, .client = client, .url = &.{}, .opts = opts, .fetchFn = self.fetchFn };
        job.url = self.gpa.dupe(u8, url) catch |e| {
            self.gpa.destroy(job);
            return e;
        };
        job.fut = io.concurrent(Job.main, .{ job, io }) catch |e| {
            self.gpa.free(job.url);
            self.gpa.destroy(job);
            return e;
        };
        const start = nowMs(io);
        while (true) {
            job.done.waitTimeout(io, after(poll_ms)) catch |e| switch (e) {
                error.Timeout => {},
                error.Canceled => {
                    self.giveUp(io, job);
                    return error.Canceled;
                },
            };
            if (job.done.isSet()) {
                const result = job.result;
                job.result = error.Taken;
                job.finish(io);
                return result;
            }
            const stop: anyerror = if (cancel.load(.acquire)) error.Cancelled else if (nowMs(io) - start >= timeout_ms) error.Timeout else continue;
            self.giveUp(io, job);
            return stop;
        }
    }

    fn full(self: *FetchJobs, io: std.Io) bool {
        self.reapEnded(io);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.kept.items.len >= max_kept;
    }

    fn reapEnded(self: *FetchJobs, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        var i: usize = 0;
        while (i < self.kept.items.len) {
            if (self.kept.items[i].reaped.isSet()) self.kept.swapRemove(i).finish(io) else i += 1;
        }
    }

    /// Stops `job` and frees it, or keeps it when it does not end in time.
    fn giveUp(self: *FetchJobs, io: std.Io, job: *Job) void {
        const was = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(was);
        job.reaper = io.concurrent(Job.reap, .{ job, io }) catch null;
        if (job.reaper != null) {
            job.reaped.waitTimeout(io, after(self.grace_ms)) catch {};
            if (!job.reaped.isSet()) {
                self.mutex.lockUncancelable(io);
                defer self.mutex.unlock(io);
                if (self.kept.append(self.gpa, job)) |_| return else |_| {}
            }
        }
        job.finish(io);
    }
};

const Job = struct {
    gpa: std.mem.Allocator,
    client: *net.Client,
    url: []const u8,
    opts: net.WebOptions,
    fetchFn: FetchJobs.FetchFn,
    result: anyerror!net.WebResponse = error.Taken,
    done: std.Io.Event = .unset,
    fut: std.Io.Future(void) = undefined,
    reaper: ?std.Io.Future(void) = null,
    reaped: std.Io.Event = .unset,

    fn main(job: *Job, io: std.Io) void {
        job.result = job.fetchFn(job.client, job.gpa, job.url, job.opts);
        job.done.set(io);
    }

    fn reap(job: *Job, io: std.Io) void {
        job.fut.cancel(io);
        job.reaped.set(io);
    }

    /// Waits for the task to end and frees the job with a response nobody took.
    fn finish(job: *Job, io: std.Io) void {
        if (job.reaper) |*r| r.await(io) else job.fut.cancel(io);
        if (job.result) |r| {
            var res = r;
            res.deinit(job.gpa);
        } else |_| {}
        job.gpa.free(job.url);
        job.gpa.destroy(job);
    }
};

fn fetchWeb(client: *net.Client, gpa: std.mem.Allocator, url: []const u8, opts: net.WebOptions) anyerror!net.WebResponse {
    return client.fetchWeb(gpa, url, opts);
}

fn after(ms: u32) std.Io.Timeout {
    return .{ .duration = .{ .raw = .fromMilliseconds(ms), .clock = .awake } };
}

fn nowMs(io: std.Io) i64 {
    return std.Io.Timestamp.now(io, .awake).toMilliseconds();
}

// ---------------------------------------------------------------- tests

/// Like a name lookup that cannot be interrupted.
fn stubborn(_: *net.Client, _: std.mem.Allocator, _: []const u8, _: net.WebOptions) anyerror!net.WebResponse {
    const io = std.testing.io;
    _ = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(.unblocked);
    io.sleep(.fromMilliseconds(1500), .awake) catch {};
    return error.Late;
}

test "R11: a fetch that cannot be interrupted is left behind within 400 ms, and a fifth is refused" {
    const io = std.testing.io;
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    var client = try net.Client.init(std.testing.allocator, io, &env);
    defer client.deinit();
    var jobs = FetchJobs.init(std.testing.allocator);
    defer jobs.deinit(io);
    jobs.fetchFn = stubborn;
    jobs.grace_ms = 20;
    const cancel = std.atomic.Value(bool).init(true);
    for (0..FetchJobs.max_kept) |_| {
        const t0 = nowMs(io);
        try std.testing.expectError(error.Cancelled, jobs.fetch(io, &client, "http://x/", .{ .limit = 1 }, &cancel, 60_000));
        try std.testing.expect(nowMs(io) - t0 < 400);
    }
    try std.testing.expect(jobs.busy(io));
    try std.testing.expectError(error.TooManyFetches, jobs.fetch(io, &client, "http://x/", .{ .limit = 1 }, &cancel, 60_000));
}
```

- [ ] **Step 4: Change the tools, the registry and the surface**

```diff
diff --git a/src/agent/surface.zig b/src/agent/surface.zig
index 3827a76..8634059 100644
--- a/src/agent/surface.zig
+++ b/src/agent/surface.zig
@@ -18,4 +18,10 @@ pub const Surface = struct {
     onToolStartFn: *const fn (*anyopaque, chat.ToolCall) anyerror!void,
     onToolResultFn: *const fn (*anyopaque, chat.ToolResult) anyerror!void,
+    /// Optional. Called once for every call of a step as soon as it has its result, also when
+    /// it did not run (`elapsed_ms` 0). Calls that run together report from their own tasks,
+    /// so unlike the others this one must be thread-safe. `result` is valid during the call.
+    onToolFinishFn: ?*const fn (*anyopaque, call: chat.ToolCall, result: chat.ToolResult, elapsed_ms: u64) void = null,
+    /// May wait for the user. When `Turn.cancel` is set, or the wait returns
+    /// `error.Canceled` (then it sets `Turn.cancel` itself), it returns `deny`.
     /// `summary` is the call's raw argument JSON (model-supplied, untrusted).
     askPermissionFn: *const fn (*anyopaque, tool: []const u8, summary: []const u8) Decision,
@@ -32,4 +38,7 @@ pub const Surface = struct {
         return self.onToolResultFn(self.ctx, result);
     }
+    pub fn onToolFinish(self: Surface, call: chat.ToolCall, result: chat.ToolResult, elapsed_ms: u64) void {
+        if (self.onToolFinishFn) |f| f(self.ctx, call, result, elapsed_ms);
+    }
     pub fn askPermission(self: Surface, tool: []const u8, summary: []const u8) Decision {
         return self.askPermissionFn(self.ctx, tool, summary);
diff --git a/src/gateway/stream.zig b/src/gateway/stream.zig
index 7783438..f9348a9 100644
--- a/src/gateway/stream.zig
+++ b/src/gateway/stream.zig
@@ -88,5 +88,5 @@ pub const Gateway = struct {
     /// How long a stopped attempt may take to honour cancellation before it is
     /// left behind as an orphan. Below the 500 ms a cancelled turn has to stop in (R15).
-    abandon_grace_ms: u64 = 400,
+    abandon_grace_ms: u64 = 250,
     before_request: ?Hook = null,
     orphans: std.ArrayList(*Attempt) = .empty,
diff --git a/src/shared/process.zig b/src/shared/process.zig
index 498bf51..02ccd2c 100644
--- a/src/shared/process.zig
+++ b/src/shared/process.zig
@@ -215,5 +215,9 @@ pub fn run(gpa: std.mem.Allocator, io: Io, opts: RunOptions) !RunResult {
         const grace_end = nowMs(io) + opts.kill_grace_ms;
         while (!pump.finished() and !pump.overCap() and nowMs(io) < grace_end) {
-            pump.step(io) catch break;
+            pump.step(io) catch |e| {
+                // Reported again by the next wait, after the group is dead.
+                if (e == error.Canceled) io.recancel();
+                break;
+            };
         }
         killGroup(pid, .KILL);
diff --git a/src/tools/registry.zig b/src/tools/registry.zig
index 3ce3464..ed51a27 100644
--- a/src/tools/registry.zig
+++ b/src/tools/registry.zig
@@ -17,4 +17,5 @@ const TodoList = tool_mod.TodoList;
 const ReadTracker = tool_mod.ReadTracker;
 const ShellJobs = tool_mod.ShellJobs;
+const FetchJobs = tool_mod.FetchJobs;
 
 pub const Registry = struct {
@@ -41,4 +42,7 @@ pub const Registry = struct {
     /// (invalid bytes become U+FFFD) and at most the output cap; longer output is stored as a session blob behind a preview and handle.
     /// Content may point into `ctx.arena`.
+    ///
+    /// The tool runs with task cancellation unblocked whatever the caller's setting; a tool
+    /// that ends with `error.Canceled` gives a `.cancelled` result and `ctx.task_canceled`.
     pub fn execute(self: *const Registry, ctx: *Context, call: chat.ToolCall) chat.ToolResult {
         const tool = self.find(call.name) orelse {
@@ -52,5 +56,14 @@ pub const Registry = struct {
         if (args != .object) return fail(ctx, call, "invalid arguments: expected a JSON object");
         ctx.arg_error = "";
-        const out = tool.run(ctx, args) catch |e| {
+        const was = ctx.io.swapCancelProtection(.unblocked);
+        const ran = tool.run(ctx, args);
+        // Storing the output must not be what notices a cancel: it would hide it.
+        _ = ctx.io.swapCancelProtection(.blocked);
+        defer _ = ctx.io.swapCancelProtection(was);
+        const out = ran catch |e| {
+            if (e == error.Canceled or e == error.Cancelled) {
+                if (e == error.Canceled) ctx.task_canceled = true;
+                return .{ .call_id = call.id, .name = call.name, .content = cancelled_text, .status = .cancelled };
+            }
             if (e == error.InvalidArguments) return fail(ctx, call, if (ctx.arg_error.len > 0) ctx.arg_error else "invalid arguments");
             if (e == error.PathDenied) {
@@ -68,4 +81,7 @@ pub const Registry = struct {
 pub const max_args_bytes = 8 << 20;
 
+/// The result of a call that was cancelled while it ran.
+pub const cancelled_text = "[cancelled]";
+
 /// Longest tool name echoed back in an "unknown tool" message.
 const max_name_in_message = 128;
@@ -110,4 +126,5 @@ pub const TestEnv = struct {
     todos: TodoList,
     shells: ShellJobs,
+    fetches: FetchJobs,
     net: shared.net.Client,
     cancel: std.atomic.Value(bool),
@@ -145,4 +162,5 @@ pub const TestEnv = struct {
         t.todos = .{ .arena = std.heap.ArenaAllocator.init(gpa) };
         t.shells = ShellJobs.init(gpa);
+        t.fetches = FetchJobs.init(gpa);
         t.net = try shared.net.Client.init(gpa, io, &t.env);
         t.cancel = std.atomic.Value(bool).init(false);
@@ -160,4 +178,5 @@ pub const TestEnv = struct {
             .net = &t.net,
             .shells = &t.shells,
+            .fetches = &t.fetches,
             .asker = null,
         };
@@ -168,4 +187,5 @@ pub const TestEnv = struct {
         const gpa = t.gpa;
         const io = std.testing.io;
+        t.fetches.deinit(io);
         t.net.deinit();
         t.shells.deinit(io);
diff --git a/src/tools/search/walk.zig b/src/tools/search/walk.zig
index af1eceb..d9795d0 100644
--- a/src/tools/search/walk.zig
+++ b/src/tools/search/walk.zig
@@ -214,9 +214,15 @@ pub const Walker = struct {
             // nothing is followed.
             const is_start = std.mem.eql(u8, dir_rel, self.sub);
-            var dir = std.Io.Dir.cwd().openDir(self.io, abs, .{ .iterate = true, .follow_symlinks = is_start }) catch break :list;
+            var dir = std.Io.Dir.cwd().openDir(self.io, abs, .{ .iterate = true, .follow_symlinks = is_start }) catch |e| switch (e) {
+                error.Canceled => return error.Canceled,
+                else => break :list,
+            };
             defer dir.close(self.io);
             var it = dir.iterate();
             while (true) {
-                const e = (it.next(self.io) catch break) orelse break;
+                const e = (it.next(self.io) catch |err| switch (err) {
+                    error.Canceled => return error.Canceled,
+                    else => break,
+                }) orelse break;
                 if (std.mem.eql(u8, e.name, ".git")) continue;
                 if (self.listed >= self.max_entries) {
diff --git a/src/tools/tool.zig b/src/tools/tool.zig
index f43f64b..2edf885 100644
--- a/src/tools/tool.zig
+++ b/src/tools/tool.zig
@@ -11,4 +11,5 @@ const chat = shared.chat;
 pub const ReadTracker = @import("read_tracker.zig").ReadTracker;
 pub const ShellJobs = @import("shell_jobs.zig").ShellJobs;
+pub const FetchJobs = @import("fetch_jobs.zig").FetchJobs;
 
 /// Asks the interactive user a question. Returns the answer (owned by the asker or
@@ -48,5 +49,9 @@ pub const Context = struct {
     net: *shared.net.Client,
     shells: *ShellJobs,
+    fetches: *FetchJobs,
     asker: ?Asker,
+    /// Set by `Registry.execute` when the tool ended with `error.Canceled`: the task that
+    /// ran it was cancelled, and `std.Io` will not report that again.
+    task_canceled: bool = false,
     /// Set by `decodeArgs` (or a tool) before returning `error.InvalidArguments`.
     arg_error: []const u8 = "",
diff --git a/src/tools/tools.zig b/src/tools/tools.zig
index c5ad892..b8eb2a6 100644
--- a/src/tools/tools.zig
+++ b/src/tools/tools.zig
@@ -23,4 +23,5 @@ pub const TodoList = tool.TodoList;
 pub const ReadTracker = tool.ReadTracker;
 pub const ShellJobs = tool.ShellJobs;
+pub const FetchJobs = tool.FetchJobs;
 pub const decodeArgs = tool.decodeArgs;
 pub const Registry = registry.Registry;
@@ -32,4 +33,5 @@ pub const State = struct {
     todos: TodoList,
     shells: ShellJobs,
+    fetches: FetchJobs,
 
     pub fn init(gpa: std.mem.Allocator) State {
@@ -38,10 +40,13 @@ pub const State = struct {
             .todos = .{ .arena = std.heap.ArenaAllocator.init(gpa) },
             .shells = ShellJobs.init(gpa),
+            .fetches = FetchJobs.init(gpa),
         };
     }
 
-    /// Kills every background job's process group, then frees everything.
+    /// Kills every background job's process group, waits for abandoned fetches, then frees
+    /// everything. Fetches use the HTTP client, so call this before freeing it.
     pub fn deinit(self: *State, io: std.Io) void {
         self.shells.deinit(io);
+        self.fetches.deinit(io);
         self.todos.arena.deinit();
         self.reads.deinit();
@@ -85,4 +90,5 @@ test {
     _ = @import("shell_tool.zig");
     _ = @import("web_tools.zig");
+    _ = @import("fetch_jobs.zig");
     _ = @import("html_md.zig");
     _ = @import("search_tools.zig");
diff --git a/src/tools/web_tools.zig b/src/tools/web_tools.zig
index 10b5f8f..dce4109 100644
--- a/src/tools/web_tools.zig
+++ b/src/tools/web_tools.zig
@@ -22,5 +22,4 @@ pub const max_url_bytes = 8192;
 /// One hop, connect to last body byte.
 pub const fetch_timeout_ms = 60_000;
-const poll_ms = 50;
 
 const schema =
@@ -46,5 +45,5 @@ fn runFetch(ctx: *Context, args: std.json.Value) anyerror!Output {
     var hops: usize = 0;
     while (true) {
-        var res = fetchCancellable(ctx, url, opts) catch |e| return describe(ctx, url, e);
+        var res = ctx.fetches.fetch(ctx.io, ctx.net, url, opts, ctx.cancel, fetch_timeout_ms) catch |e| return describe(ctx, url, e);
         defer res.deinit(ctx.gpa);
         if (isRedirect(res.status) and res.location.len > 0) {
@@ -107,52 +106,4 @@ fn textPrefix(body: []const u8, truncated: bool) ?[]const u8 {
 }
 
-const FetchError = error{ Cancelled, Timeout };
-
-/// `fetchWeb` on its own task, abandoned when `ctx.cancel` is set or after
-/// `fetch_timeout_ms`; a blocked connect or read is interrupted, not waited for.
-fn fetchCancellable(ctx: *Context, url: []const u8, opts: net.WebOptions) !net.WebResponse {
-    const Task = struct {
-        result: ?(anyerror!net.WebResponse) = null,
-        done: std.atomic.Value(bool) = .init(false),
-
-        fn go(t: *@This(), client: *net.Client, gpa: std.mem.Allocator, u: []const u8, o: net.WebOptions) void {
-            t.result = client.fetchWeb(gpa, u, o);
-            t.done.store(true, .release);
-        }
-
-        /// Cancels the task and frees a response it may have finished meanwhile.
-        fn abandon(t: *@This(), fut: anytype, io: std.Io, gpa: std.mem.Allocator) void {
-            fut.cancel(io);
-            if (t.result) |r| if (r) |ok| {
-                var res = ok;
-                res.deinit(gpa);
-            } else |_| {};
-        }
-    };
-    var task: Task = .{};
-    var fut = try ctx.io.concurrent(Task.go, .{ &task, ctx.net, ctx.gpa, url, opts });
-    const start = nowMs(ctx.io);
-    while (!task.done.load(.acquire)) {
-        if (ctx.cancel.load(.acquire)) {
-            task.abandon(&fut, ctx.io, ctx.gpa);
-            return error.Cancelled;
-        }
-        if (nowMs(ctx.io) - start >= fetch_timeout_ms) {
-            task.abandon(&fut, ctx.io, ctx.gpa);
-            return error.Timeout;
-        }
-        ctx.io.sleep(.fromMilliseconds(poll_ms), .awake) catch |e| {
-            task.abandon(&fut, ctx.io, ctx.gpa);
-            return e;
-        };
-    }
-    fut.await(ctx.io);
-    return task.result.?;
-}
-
-fn nowMs(io: std.Io) i64 {
-    return std.Io.Timestamp.now(io, .awake).toMilliseconds();
-}
-
 fn describe(ctx: *Context, url: []const u8, err: anyerror) !Output {
     return switch (err) {
@@ -161,5 +112,7 @@ fn describe(ctx: *Context, url: []const u8, err: anyerror) !Output {
         error.UnsupportedScheme => failed(ctx, "refused {s}: only http and https URLs can be fetched", .{url}),
         error.CredentialsInUrl => failed(ctx, "refused {s}: URLs with a user name or password are not fetched", .{url}),
-        error.Cancelled => .{ .text = "[cancelled]", .status = .cancelled },
+        // The registry turns both into a cancelled result.
+        error.Canceled, error.Cancelled => err,
+        error.TooManyFetches => failed(ctx, "not fetched: {d} earlier fetches that were stopped are still ending; try again later", .{tool_mod.FetchJobs.max_kept}),
         error.Timeout => failed(ctx, "fetching {s} timed out after {d}s", .{ url, fetch_timeout_ms / 1000 }),
         error.OutOfMemory => err,
```

- [ ] **Step 5: Change the loop**

```diff
diff --git a/src/agent/loop.zig b/src/agent/loop.zig
index 0991e2d..87e896a 100644
--- a/src/agent/loop.zig
+++ b/src/agent/loop.zig
@@ -75,5 +75,13 @@ pub const TurnResult = struct {
 /// Runs one user turn. Writes `turn_start`, the messages, and `turn_end` to the session.
 /// Returns an error only for session I/O, allocation, or a surface callback error.
+///
+/// A cancel of the task that runs the turn (`std.Io` cancellation) ends the turn the way
+/// `Turn.cancel` does. `std.Io` reports such a cancel once, at whatever wait comes next, so
+/// it is blocked here except at the places that turn it into `Turn.cancel`: `unblocked`
+/// calls, `drain`, `pollCancel`, and `Registry.execute` around a tool. Session writes are
+/// never interrupted.
 pub fn runTurn(t: *Turn, user_text: []const u8) !TurnResult {
+    const was = t.io.swapCancelProtection(.blocked);
+    defer _ = t.io.swapCancelProtection(was);
     const ha = t.history_arena;
     const user: chat.Message = .{ .role = .user, .text = try ha.dupe(u8, user_text) };
@@ -91,5 +99,7 @@ pub fn runTurn(t: *Turn, user_text: []const u8) !TurnResult {
         result.steps = step;
         if (try runStep(t, &result, base_prompt, step == t.cfg.max_steps, &cut_off_replies) == .stop) break;
+        if (pollCancel(t)) break;
     }
+    if (pollCancel(t) and result.status == .done) result.status = .cancelled;
     try t.session.append(.{ .turn_end = .{ .status = @tagName(result.status) } });
     try t.session.sync();
@@ -97,4 +107,12 @@ pub fn runTurn(t: *Turn, user_text: []const u8) !TurnResult {
 }
 
+/// Turns a pending cancel of this task into `Turn.cancel`. Returns whether the turn is cancelled.
+fn pollCancel(t: *Turn) bool {
+    const was = t.io.swapCancelProtection(.unblocked);
+    defer _ = t.io.swapCancelProtection(was);
+    t.io.checkCancel() catch t.cancel.store(true, .release);
+    return t.cancel.load(.acquire);
+}
+
 const Next = enum { next, stop };
 
@@ -111,9 +129,17 @@ fn runStep(t: *Turn, result: *TurnResult, base_prompt: []const u8, final: bool,
     var tee: Tee = .{ .acc = &acc, .surface = t.surface };
     const req: gateway.Request = .{ .model = t.model_ref, .system = system, .messages = t.history.items, .tools = specs };
-    const out = t.gw.run(req, t.model_ref, tee.sink(), t.cancel) catch |err| out: {
-        if (tee.surface_err) |e| return e;
+    const ran = ran: {
+        const was = t.io.swapCancelProtection(.unblocked);
+        defer _ = t.io.swapCancelProtection(was);
+        break :ran t.gw.run(req, t.model_ref, tee.sink(), t.cancel);
+    };
+    const out = ran catch |err| out: {
+        if (tee.surface_err) |e| if (e != error.Canceled) return e;
         const kind = runErrorKind(err, t.model_ref) orelse switch (err) {
             // The task itself was cancelled: end the turn like a user's cancel.
-            error.Canceled => break :out .cancelled,
+            error.Canceled => {
+                t.cancel.store(true, .release);
+                break :out .cancelled;
+            },
             else => return err,
         };
@@ -123,4 +149,5 @@ fn runStep(t: *Turn, result: *TurnResult, base_prompt: []const u8, final: bool,
         return .stop;
     };
+    if (out != .completed) try logUsage(t, result, acc.usage);
     switch (out) {
         .cancelled => {
@@ -159,6 +186,6 @@ fn runStep(t: *Turn, result: *TurnResult, base_prompt: []const u8, final: bool,
 
     const results = if (cut_off) |why|
-        try fixedResults(ha, msg.tool_calls, .failed, try ha.print("not run: the reply was cut off before its end ({s}), so this call may be incomplete; call again, with less in one reply", .{why}))
-    else if (final) try fixedResults(ha, msg.tool_calls, .denied, final_step_text) else try runBatch(t, msg.tool_calls, result);
+        try fixedResults(t, msg.tool_calls, .failed, try ha.print("not run: the reply was cut off before its end ({s}), so this call may be incomplete; call again, with less in one reply", .{why}))
+    else if (final) try fixedResults(t, msg.tool_calls, .denied, final_step_text) else try runBatch(t, msg.tool_calls, result);
     // Persist the whole batch before reporting it, so a failing surface cannot leave
     // calls without results.
@@ -178,4 +205,11 @@ fn runStep(t: *Turn, result: *TurnResult, base_prompt: []const u8, final: bool,
 }
 
+/// Records what a step that did not complete used, if the provider said.
+fn logUsage(t: *Turn, result: *TurnResult, u: chat.Usage) !void {
+    if (std.meta.eql(u, chat.Usage{})) return;
+    try t.session.append(.{ .usage = u });
+    addUsage(&result.usage, u);
+}
+
 /// Ends the turn as failed over a reply that completed but is of no use.
 fn failTurn(t: *Turn, result: *TurnResult, message: []const u8) !void {
@@ -197,4 +231,7 @@ const Slot = struct {
     arena: std.heap.ArenaAllocator,
     result: chat.ToolResult = undefined,
+    /// Set when a call that runs in the group has ended.
+    ended: std.Io.Event = .unset,
+    in_group: bool = false,
 };
 
@@ -216,9 +253,9 @@ fn runBatch(t: *Turn, calls: []const chat.ToolCall, result: *TurnResult) ![]chat
     for (calls, slots, 0..) |call, *slot, i| {
         if (i >= max_calls_per_step) {
-            slot.result = fixed(call, .failed, too_many_calls_text);
+            settle(t, call, slot, .failed, too_many_calls_text);
             continue;
         }
         if (t.cancel.load(.acquire)) {
-            slot.result = fixed(call, .cancelled, cancelled_text);
+            settle(t, call, slot, .cancelled, cancelled_text);
             continue;
         }
@@ -228,22 +265,26 @@ fn runBatch(t: *Turn, calls: []const chat.ToolCall, result: *TurnResult) ![]chat
             continue;
         };
-        if (decide(t, tool, call, result)) |denied| {
-            slot.result = fixed(call, .denied, denied);
+        const alone = !concurrentSafe(tool);
+        // Also before the question: what it shows may depend on those reads.
+        if (alone) drain(t, &group, slots[0..i]);
+        const denied = if (t.cancel.load(.acquire)) null else decide(t, tool, call, result);
+        // First, because a cancelled permission prompt answers `deny`.
+        if (t.cancel.load(.acquire)) {
+            settle(t, call, slot, .cancelled, cancelled_text);
             continue;
         }
-        if (concurrentSafe(tool)) {
-            try t.surface.onToolStart(call);
-            group.concurrent(t.io, runOne, .{ t, call, slot }) catch runOne(t, call, slot);
+        if (denied) |text| {
+            settle(t, call, slot, .denied, text);
             continue;
         }
-        try group.await(t.io);
-        if (t.cancel.load(.acquire)) {
-            slot.result = fixed(call, .cancelled, cancelled_text);
+        try t.surface.onToolStart(call);
+        if (alone) {
+            runOne(t, call, slot);
             continue;
         }
-        try t.surface.onToolStart(call);
-        runOne(t, call, slot);
+        slot.in_group = true;
+        group.concurrent(t.io, runInGroup, .{ t, call, slot }) catch runInGroup(t, call, slot);
     }
-    try group.await(t.io);
+    drain(t, &group, slots);
 
     const out = try t.history_arena.alloc(chat.ToolResult, calls.len);
@@ -252,4 +293,38 @@ fn runBatch(t: *Turn, calls: []const chat.ToolCall, result: *TurnResult) ![]chat
 }
 
+/// Waits for the group's calls. A cancel of this task meanwhile first sets `Turn.cancel`,
+/// which the tools poll, and then cancels the group; `Group.await` would cancel it without
+/// setting the flag.
+fn drain(t: *Turn, group: *std.Io.Group, slots: []Slot) void {
+    const was = t.io.swapCancelProtection(.unblocked);
+    defer _ = t.io.swapCancelProtection(was);
+    for (slots) |*s| {
+        if (!s.in_group) continue;
+        s.ended.wait(t.io) catch {
+            t.cancel.store(true, .release);
+            group.cancel(t.io); // returns when every call has ended
+        };
+        s.in_group = false;
+    }
+    _ = t.io.swapCancelProtection(.blocked);
+    group.await(t.io) catch unreachable; // blocked
+}
+
+/// `runOne` for a call in the group. Blocks the cancel of its task except while the tool runs
+/// (`Registry.execute`): any wait uses it up, even the lock that the debug allocator takes to
+/// record a stack trace, and the tool would then not hear of it.
+fn runInGroup(t: *Turn, call: chat.ToolCall, slot: *Slot) void {
+    const was = t.io.swapCancelProtection(.blocked);
+    defer _ = t.io.swapCancelProtection(was);
+    runOne(t, call, slot);
+    slot.ended.set(t.io);
+}
+
+/// Gives a call that does not run its result.
+fn settle(t: *Turn, call: chat.ToolCall, slot: *Slot, status: chat.ToolStatus, text: []const u8) void {
+    slot.result = fixed(call, status, text);
+    t.surface.onToolFinish(call, slot.result, 0);
+}
+
 /// Read and bookkeeping tools may overlap. `question` talks to the user, so it runs alone.
 fn concurrentSafe(tool: tools.Tool) bool {
@@ -265,5 +340,10 @@ fn decide(t: *Turn, tool: tools.Tool, call: chat.ToolCall, result: *TurnResult)
     }
     if (t.yes) return null;
-    return switch (t.surface.askPermission(call.name, call.args_json)) {
+    const answer = answer: {
+        const was = t.io.swapCancelProtection(.unblocked);
+        defer _ = t.io.swapCancelProtection(was);
+        break :answer t.surface.askPermission(call.name, call.args_json);
+    };
+    return switch (answer) {
         .allow => null,
         .deny => denied_by_user_text,
@@ -290,7 +370,15 @@ fn runOne(t: *Turn, call: chat.ToolCall, slot: *Slot) void {
         .net = t.net,
         .shells = &t.tool_state.shells,
+        .fetches = &t.tool_state.fetches,
         .asker = t.surface.asker,
     };
+    const start = nowMs(t.io);
     slot.result = t.registry.execute(&ctx, call);
+    if (ctx.task_canceled) t.cancel.store(true, .release);
+    t.surface.onToolFinish(call, slot.result, @intCast(@max(0, nowMs(t.io) - start)));
+}
+
+fn nowMs(io: std.Io) i64 {
+    return std.Io.Timestamp.now(io, .awake).toMilliseconds();
 }
 
@@ -299,7 +387,10 @@ fn fixed(call: chat.ToolCall, status: chat.ToolStatus, text: []const u8) chat.To
 }
 
-fn fixedResults(a: std.mem.Allocator, calls: []const chat.ToolCall, status: chat.ToolStatus, text: []const u8) ![]chat.ToolResult {
-    const out = try a.alloc(chat.ToolResult, calls.len);
-    for (calls, out) |c, *r| r.* = fixed(c, status, text);
+fn fixedResults(t: *Turn, calls: []const chat.ToolCall, status: chat.ToolStatus, text: []const u8) ![]chat.ToolResult {
+    const out = try t.history_arena.alloc(chat.ToolResult, calls.len);
+    for (calls, out) |c, *r| {
+        r.* = fixed(c, status, text);
+        t.surface.onToolFinish(c, r.*, 0);
+    }
     return out;
 }
```

- [ ] **Step 6: Run the tests, and the batch test often**

Run: `zig build test --summary all`
Expected: all pass, 1 skipped.

Run: `for i in $(seq 1 50); do zig build test -Dtest-filter="R13" || break; done`
Expected: 50 passes. One failure means a cancel is still lost somewhere; find it, do not raise a timeout.

- [ ] **Step 7: Commit**

```bash
task ci
git add src && git commit -m "fix(agent): a cancelled task ends its turn as cancelled, with a result for every call"
```

### Task 2: Previews, session reset, stored output

**Implements:** R14 and R19 (the diff a question shows), R20 (finding the whole output), R27 (`/clear` and `/resume` reset tool state); test support for R2, R16, R28

**Files:**
- Create: `src/tools/preview.zig`
- Modify: `src/tools/file_tools.zig` (`runWrite`, `runEdit`), `src/tools/patch.zig` (`Step`, `runApplyPatch`, `validate`), `src/tools/registry.zig`, `src/tools/tools.zig` (`State`, exports), `src/agent/surface.zig` (`askPermissionFn`), `src/agent/loop.zig` (`decide`, `runOne`), `src/cli/ask_cmd.zig` (`Ui.askPermission`), `src/gateway/fake.zig` (`appendLog`)
- Test: in `preview.zig`, `tools.zig`, `registry.zig`, `loop.zig`

**Interfaces:**
- Consumes: Task 1's `drain`, which has ended the step's reads before `decide` runs.
- Produces:
  - `tools.preview(ctx: *Context, call: chat.ToolCall) ?Preview`, `Preview{ files: []const File, texts: bool = true }` (`texts` false: too large to compare, `old` and `new` are empty), `preview_mod.File{ kind: enum { created, changed, deleted, moved }, path, to, real, real_to, old, new }` (`real`, `real_to`: where a symlink really leads, else empty)
  - `Surface.askPermissionFn: *const fn (*anyopaque, call: chat.ToolCall, preview: ?tools.Preview) Decision`
  - `tools.State.resetSession(io) usize` (running jobs killed), `tools.outputHandle(content) ?[]const u8`
  - each `CX_FAKE_LOG` line gains `"history":[{"role":"user","text":"…"}]`, text cut at 200 bytes

- [ ] **Step 1: Create `src/tools/preview.zig`, with its tests**

```zig
//! What a `write`, `edit` or `apply_patch` call would change, worked out before the user is
//! asked to allow it. Uses the tools' own planning code (`planWrite`, `planEdit`,
//! `patch.plan`), so it passes the same path, state and read checks, and writes nothing.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const tool = @import("tool.zig");
const file_tools = @import("file_tools.zig");
const patch = @import("patch.zig");
const chat = shared.chat;

const Context = tool.Context;

/// Larger files have no preview: a diff of them would hold up the question.
pub const max_preview_bytes = 1 << 20;
/// All old and new texts of one call together.
const max_total_bytes = 8 * max_preview_bytes;

pub const File = struct {
    pub const Kind = enum { created, changed, deleted, moved };
    kind: Kind,
    /// As the model wrote it.
    path: []const u8,
    /// Where a moved file goes; empty otherwise.
    to: []const u8 = "",
    /// The file that `path` or `to` really names when a symlink leads somewhere else; else empty.
    real: []const u8 = "",
    real_to: []const u8 = "",
    old: []const u8,
    new: []const u8,
};

pub const Preview = struct {
    files: []const File,
    /// False: too large to compare, so every `old` and `new` is empty.
    texts: bool = true,
};

/// Null for other tools and for calls the tool would refuse. Without texts above
/// `max_preview_bytes` in any file, and above 8 MiB in all. Everything is in `ctx.arena`.
pub fn preview(ctx: *Context, call: chat.ToolCall) ?Preview {
    const files = (build(ctx, call) catch return null) orelse return null;
    var total: usize = 0;
    var large = false;
    for (files) |f| {
        if (f.old.len > max_preview_bytes or f.new.len > max_preview_bytes) large = true;
        total += f.old.len + f.new.len;
    }
    if (!large and total <= max_total_bytes) return .{ .files = files };
    for (files) |*f| {
        f.old = "";
        f.new = "";
    }
    return .{ .files = files, .texts = false };
}

fn build(ctx: *Context, call: chat.ToolCall) !?[]File {
    const run = for ([_]struct { []const u8, *const fn (*Context, std.json.Value) anyerror!?[]File }{
        .{ "write", ofWrite }, .{ "edit", ofEdit }, .{ "apply_patch", ofPatch },
    }) |t| {
        if (std.mem.eql(u8, call.name, t[0])) break t[1];
    } else return null;
    return run(ctx, try std.json.parseFromSliceLeaky(std.json.Value, ctx.arena, call.args_json, .{}));
}

fn ofWrite(ctx: *Context, args: std.json.Value) anyerror!?[]File {
    const p = switch (try file_tools.planWrite(ctx, args)) {
        .failed => return null,
        .ok => |p| p,
    };
    const old = if (p.exists) try readSmall(ctx, p.abs) else "";
    return try one(ctx, .{ .kind = if (p.exists) .changed else .created, .path = p.path, .real = try redirected(ctx, p.abs, true), .old = old, .new = p.content });
}

fn ofEdit(ctx: *Context, args: std.json.Value) anyerror!?[]File {
    const p = switch (try file_tools.planEdit(ctx, args)) {
        .failed => return null,
        .ok => |p| p,
    };
    defer ctx.gpa.free(p.applied.text);
    return try one(ctx, .{ .kind = .changed, .path = p.path, .real = try redirected(ctx, p.abs, true), .old = p.old, .new = try ctx.arena.dupe(u8, p.applied.text) });
}

fn ofPatch(ctx: *Context, args: std.json.Value) anyerror!?[]File {
    const steps = switch (try patch.plan(ctx, args)) {
        .failed => return null,
        .ok => |s| s,
    };
    defer patch.freeSteps(ctx, steps);
    const files = try ctx.arena.alloc(File, steps.len);
    for (steps, files) |s, *f| {
        f.* = try ofStep(ctx, s);
        // A file that goes away is removed itself, not what it links to.
        f.real = try redirected(ctx, s.abs, f.kind == .created or f.kind == .changed);
        if (s.abs_dest.len > 0) f.real_to = try redirected(ctx, s.abs_dest, true);
    }
    return files;
}

fn ofStep(ctx: *Context, s: patch.Step) !File {
    return switch (s.op) {
        .add => |x| add: {
            const old = readSmall(ctx, s.abs) catch |e| switch (e) {
                error.FileNotFound => break :add .{ .kind = .created, .path = x.path, .old = "", .new = x.content },
                else => return e,
            };
            break :add .{ .kind = .changed, .path = x.path, .old = old, .new = x.content };
        },
        .delete => |path| .{ .kind = .deleted, .path = path, .old = s.old, .new = "" },
        .update => |x| .{ .kind = if (x.move_to != null) .moved else .changed, .path = x.path, .to = x.move_to orelse "", .old = s.old, .new = try ctx.arena.dupe(u8, s.content) },
    };
}

/// The real path behind `abs` when a symlink below the project's root, or anywhere in a path
/// outside of it, leads somewhere else; else empty. `follow`: also when the file itself is one.
fn redirected(ctx: *Context, abs: []const u8, follow: bool) ![]const u8 {
    const real = try realPath(ctx, abs, follow);
    const below = std.mem.startsWith(u8, abs, ctx.root) and abs.len > ctx.root.len and abs[ctx.root.len] == '/';
    const plain = if (below) try std.mem.concat(ctx.arena, u8, &.{ try realPath(ctx, ctx.root, true), abs[ctx.root.len..] }) else abs;
    return if (std.mem.eql(u8, real, plain)) "" else real;
}

/// Resolves as much of `abs` as exists.
fn realPath(ctx: *Context, abs: []const u8, follow: bool) ![]const u8 {
    var part = if (follow) abs else std.fs.path.dirnamePosix(abs) orelse return abs;
    while (true) {
        if (std.Io.Dir.realPathFileAbsoluteAlloc(ctx.io, part, ctx.arena)) |real| {
            const rest = std.mem.trimStart(u8, abs[part.len..], "/");
            return if (rest.len == 0) real else std.fs.path.join(ctx.arena, &.{ real, rest });
        } else |e| switch (e) {
            error.FileNotFound => part = std.fs.path.dirnamePosix(part) orelse return abs,
            else => return e,
        }
    }
}

fn one(ctx: *Context, f: File) ![]File {
    const out = try ctx.arena.alloc(File, 1);
    out[0] = f;
    return out;
}

fn readSmall(ctx: *Context, abs: []const u8) ![]const u8 {
    return std.Io.Dir.cwd().readFileAlloc(ctx.io, abs, ctx.arena, .limited(file_tools.max_file_bytes));
}

// ---------------------------------------------------------------- tests

const registry = @import("registry.zig");

fn expectFile(p: ?Preview, want: File) !void {
    try std.testing.expectEqual(@as(usize, 1), p.?.files.len);
    const f = p.?.files[0];
    try std.testing.expectEqual(want.kind, f.kind);
    try std.testing.expectEqualStrings(want.path, f.path);
    try std.testing.expectEqualStrings(want.old, f.old);
    try std.testing.expectEqualStrings(want.new, f.new);
}

test "R19: previews show the change and write nothing" {
    const t = try registry.TestEnv.init(32768);
    defer t.deinit();
    const reg = registry.Registry.init(&file_tools.list);
    try t.writeProjectFile("a.txt", "one\ntwo\n");
    const edit_a: chat.ToolCall = .{ .id = "1", .name = "edit", .args_json = "{\"path\":\"a.txt\",\"old_string\":\"two\",\"new_string\":\"2\"}" };
    const write_a: chat.ToolCall = .{ .id = "1", .name = "write", .args_json = "{\"path\":\"a.txt\",\"content\":\"new\\n\"}" };
    // The tools would refuse: not read yet.
    try std.testing.expect(preview(&t.ctx, edit_a) == null);
    try std.testing.expect(preview(&t.ctx, write_a) == null);
    _ = reg.execute(&t.ctx, .{ .id = "0", .name = "read", .args_json = "{\"path\":\"a.txt\"}" });
    try expectFile(preview(&t.ctx, edit_a), .{ .kind = .changed, .path = "a.txt", .old = "one\ntwo\n", .new = "one\n2\n" });
    try expectFile(preview(&t.ctx, write_a), .{ .kind = .changed, .path = "a.txt", .old = "one\ntwo\n", .new = "new\n" });
    try expectFile(preview(&t.ctx, .{ .id = "1", .name = "write", .args_json = "{\"path\":\"b.txt\",\"content\":\"x\"}" }), .{ .kind = .created, .path = "b.txt", .old = "", .new = "x" });
    try std.testing.expectEqualStrings("one\ntwo\n", try t.readProjectFile("a.txt"));
    try std.testing.expectError(error.FileNotFound, t.readProjectFile("b.txt"));
    // The tool still works afterwards and gives what the preview said.
    try std.testing.expectEqual(chat.ToolStatus.ok, reg.execute(&t.ctx, edit_a).status);
    try std.testing.expectEqualStrings("one\n2\n", try t.readProjectFile("a.txt"));
}

test "R19: a patch preview lists every file" {
    const t = try registry.TestEnv.init(32768);
    defer t.deinit();
    const reg = registry.Registry.init(&file_tools.list);
    try t.writeProjectFile("a.txt", "one\ntwo\n");
    try t.writeProjectFile("gone.txt", "bye\n");
    for ([_][]const u8{ "{\"path\":\"a.txt\"}", "{\"path\":\"gone.txt\"}" }) |args| _ = reg.execute(&t.ctx, .{ .id = "0", .name = "read", .args_json = args });
    const p = preview(&t.ctx, .{ .id = "1", .name = "apply_patch", .args_json = "{\"patch\":\"*** Begin Patch\\n*** Add File: n.txt\\n+hi\\n*** Update File: a.txt\\n@@\\n one\\n-two\\n+2\\n*** Delete File: gone.txt\\n*** End Patch\"}" }).?;
    try std.testing.expectEqual(@as(usize, 3), p.files.len);
    try std.testing.expectEqual(File.Kind.created, p.files[0].kind);
    try std.testing.expectEqualStrings("hi\n", p.files[0].new);
    try std.testing.expectEqualStrings("one\n2\n", p.files[1].new);
    try std.testing.expectEqualStrings("one\ntwo\n", p.files[1].old);
    try std.testing.expectEqual(File.Kind.deleted, p.files[2].kind);
    try std.testing.expectEqualStrings("bye\n", p.files[2].old);
    try std.testing.expectEqualStrings("bye\n", try t.readProjectFile("gone.txt"));
}

test "R14: a preview names the file that a symlink leads to" {
    const t = try registry.TestEnv.init(32768);
    defer t.deinit();
    const reg = registry.Registry.init(&file_tools.list);
    const a = t.ctx.arena;
    const root = try std.Io.Dir.realPathFileAbsoluteAlloc(t.ctx.io, t.ctx.root, a);
    const outside = std.fs.path.dirnamePosix(root).?;
    var dir = try std.Io.Dir.cwd().openDir(t.ctx.io, root, .{});
    defer dir.close(t.ctx.io);
    try dir.writeFile(t.ctx.io, .{ .sub_path = "../outside.txt", .data = "one\n" });
    try dir.symLink(t.ctx.io, "../outside.txt", "notes.md", .{});
    try dir.symLink(t.ctx.io, "..", "up", .{ .is_directory = true });
    _ = reg.execute(&t.ctx, .{ .id = "0", .name = "read", .args_json = "{\"path\":\"notes.md\"}" });
    const target = try std.fs.path.join(a, &.{ outside, "outside.txt" });

    const edit = preview(&t.ctx, .{ .id = "1", .name = "edit", .args_json = "{\"path\":\"notes.md\",\"old_string\":\"one\",\"new_string\":\"2\"}" }).?;
    try std.testing.expectEqualStrings(target, edit.files[0].real);
    const new = preview(&t.ctx, .{ .id = "1", .name = "write", .args_json = "{\"path\":\"up/a/new.txt\",\"content\":\"x\"}" }).?;
    try std.testing.expectEqualStrings(try std.fs.path.join(a, &.{ outside, "a/new.txt" }), new.files[0].real);
    const plain = preview(&t.ctx, .{ .id = "1", .name = "write", .args_json = "{\"path\":\"b/new.txt\",\"content\":\"x\"}" }).?;
    try std.testing.expectEqualStrings("", plain.files[0].real);
    // Deleting a link removes the link.
    const gone = preview(&t.ctx, .{ .id = "1", .name = "apply_patch", .args_json = "{\"patch\":\"*** Begin Patch\\n*** Delete File: notes.md\\n*** End Patch\"}" }).?;
    try std.testing.expectEqualStrings("", gone.files[0].real);
    const moved = preview(&t.ctx, .{ .id = "1", .name = "apply_patch", .args_json = "{\"patch\":\"*** Begin Patch\\n*** Update File: notes.md\\n*** Move to: up/m.txt\\n@@\\n-one\\n+2\\n*** End Patch\"}" }).?;
    try std.testing.expectEqualStrings("", moved.files[0].real);
    try std.testing.expectEqualStrings(try std.fs.path.join(a, &.{ outside, "m.txt" }), moved.files[0].real_to);
}

test "R14: no preview for private files, other tools and bad arguments, and no texts of large files" {
    const t = try registry.TestEnv.init(32768);
    defer t.deinit();
    const home = t.env.get("CX_HOME").?;
    const private = try std.fmt.allocPrint(t.ctx.arena, "{{\"path\":\"{s}/auth.json\",\"content\":\"x\"}}", .{home});
    try std.testing.expect(preview(&t.ctx, .{ .id = "1", .name = "write", .args_json = private }) == null);
    try std.testing.expect(preview(&t.ctx, .{ .id = "1", .name = "shell", .args_json = "{\"command\":\"ls\"}" }) == null);
    try std.testing.expect(preview(&t.ctx, .{ .id = "1", .name = "write", .args_json = "{cut" }) == null);
    const big = try std.fmt.allocPrint(t.ctx.arena, "{{\"path\":\"b\",\"content\":\"{s}\"}}", .{shared.text.repeat("x", max_preview_bytes + 1)});
    const p = preview(&t.ctx, .{ .id = "1", .name = "write", .args_json = big }).?;
    try std.testing.expect(!p.texts and p.files[0].new.len == 0);
    try std.testing.expectEqualStrings("b", p.files[0].path);
}
```

- [ ] **Step 2: Run the tests to see them fail.** Add `_ = @import("preview.zig");` to the test block of `src/tools/tools.zig`.

Run: `zig build test -Dtest-filter="R19"`
Expected: FAIL to compile: `file_tools.zig` has no member named `planWrite`.

- [ ] **Step 3: Split planning from writing in the tools, and add the two helpers**

```diff
diff --git a/src/tools/file_tools.zig b/src/tools/file_tools.zig
index b70ae07..105c397 100644
--- a/src/tools/file_tools.zig
+++ b/src/tools/file_tools.zig
@@ -178,22 +178,36 @@ pub fn refusal(ctx: *Context, verb: []const u8, path: []const u8, err: anyerror)
 }
 
-fn runWrite(ctx: *Context, args: std.json.Value) anyerror!Output {
+pub const WritePlan = union(enum) {
+    failed: Output,
+    ok: struct { path: []const u8, abs: []const u8, content: []const u8, exists: bool },
+};
+
+/// Every check of a `write`, without writing. Also used by `preview`.
+pub fn planWrite(ctx: *Context, args: std.json.Value) !WritePlan {
     const a = try tool.decodeArgs(WriteArgs, ctx, args);
     if (a.content.len >= max_file_bytes)
         return tool.invalid(ctx, "invalid arguments: content must be under {d} bytes", .{max_file_bytes});
     const abs = try resolve(ctx, a.path);
-    const cwd = std.Io.Dir.cwd();
-    if (cwd.statFile(ctx.io, abs, .{})) |st| {
-        if (st.kind == .directory) return failed(ctx, "{s} is a directory, not a file", .{a.path});
-        ctx.reads.check(ctx.io, abs) catch |e| return refusal(ctx, "write", a.path, e);
+    const exists = if (std.Io.Dir.cwd().statFile(ctx.io, abs, .{})) |st| exists: {
+        if (st.kind == .directory) return .{ .failed = try failed(ctx, "{s} is a directory, not a file", .{a.path}) };
+        ctx.reads.check(ctx.io, abs) catch |e| return .{ .failed = try refusal(ctx, "write", a.path, e) };
+        break :exists true;
     } else |e| switch (e) {
-        error.FileNotFound => {},
+        error.FileNotFound => false,
         else => return e,
-    }
-    writeFileAtomic(ctx.io, ctx.arena, abs, a.content) catch |e| switch (e) {
+    };
+    return .{ .ok = .{ .path = a.path, .abs = abs, .content = a.content, .exists = exists } };
+}
+
+fn runWrite(ctx: *Context, args: std.json.Value) anyerror!Output {
+    const a = switch (try planWrite(ctx, args)) {
+        .failed => |o| return o,
+        .ok => |p| p,
+    };
+    writeFileAtomic(ctx.io, ctx.arena, a.abs, a.content) catch |e| switch (e) {
         error.DanglingSymlink => return failed(ctx, "refusing to write {s}: it is a symlink to a missing file", .{a.path}),
         else => return e,
     };
-    try ctx.reads.record(ctx.io, abs, a.content);
+    try ctx.reads.record(ctx.io, a.abs, a.content);
     return .{ .text = try std.fmt.allocPrint(ctx.arena, "wrote {d} bytes to {s}", .{ a.content.len, a.path }) };
 }
@@ -215,5 +229,12 @@ pub const edit: Tool = .{
 const EditArgs = struct { path: []const u8, old_string: []const u8, new_string: []const u8, replace_all: bool = false };
 
-fn runEdit(ctx: *Context, args: std.json.Value) anyerror!Output {
+pub const EditPlan = union(enum) {
+    failed: Output,
+    /// `applied.text` belongs to `ctx.gpa`.
+    ok: struct { path: []const u8, abs: []const u8, old: []const u8, applied: edit_apply.Applied },
+};
+
+/// Every check of an `edit` and its result, without writing. Also used by `preview`.
+pub fn planEdit(ctx: *Context, args: std.json.Value) !EditPlan {
     const a = try tool.decodeArgs(EditArgs, ctx, args);
     if (a.old_string.len == 0)
@@ -227,25 +248,34 @@ fn runEdit(ctx: *Context, args: std.json.Value) anyerror!Output {
     const abs = try resolve(ctx, a.path);
     const content = std.Io.Dir.cwd().readFileAlloc(ctx.io, abs, ctx.arena, .limited(max_file_bytes)) catch |e| switch (e) {
-        error.StreamTooLong => return failed(ctx, "file too large to edit (>10 MiB): {s}", .{a.path}),
-        error.FileNotFound => return failed(ctx, "file not found: {s}; use write to create a new file", .{a.path}),
-        error.IsDir => return failed(ctx, "{s} is a directory, not a file", .{a.path}),
+        error.StreamTooLong => return .{ .failed = try failed(ctx, "file too large to edit (>10 MiB): {s}", .{a.path}) },
+        error.FileNotFound => return .{ .failed = try failed(ctx, "file not found: {s}; use write to create a new file", .{a.path}) },
+        error.IsDir => return .{ .failed = try failed(ctx, "{s} is a directory, not a file", .{a.path}) },
         else => return e,
     };
     // Compares the bytes being edited, so nothing can change between check and edit.
-    ctx.reads.checkContent(ctx.io, abs, content) catch |e| return refusal(ctx, "edit", a.path, e);
+    ctx.reads.checkContent(ctx.io, abs, content) catch |e| return .{ .failed = try refusal(ctx, "edit", a.path, e) };
 
     var diag: edit_apply.Diagnostics = .{};
     const applied = edit_apply.applyDiag(ctx.gpa, content, a.old_string, a.new_string, a.replace_all, &diag) catch |e| switch (e) {
-        error.NotFound => return failed(ctx, "old_string not found in {s}; read the file again and copy the text exactly", .{a.path}),
-        error.Ambiguous => return ambiguous(ctx, a.path, &diag),
-        error.ResultTooLarge => return failed(ctx, "the edited {s} would be 10 MiB or larger", .{a.path}),
+        error.NotFound => return .{ .failed = try failed(ctx, "old_string not found in {s}; read the file again and copy the text exactly", .{a.path}) },
+        error.Ambiguous => return .{ .failed = try ambiguous(ctx, a.path, &diag) },
+        error.ResultTooLarge => return .{ .failed = try failed(ctx, "the edited {s} would be 10 MiB or larger", .{a.path}) },
         else => return e,
     };
+    return .{ .ok = .{ .path = a.path, .abs = abs, .old = content, .applied = applied } };
+}
+
+fn runEdit(ctx: *Context, args: std.json.Value) anyerror!Output {
+    const a = switch (try planEdit(ctx, args)) {
+        .failed => |o| return o,
+        .ok => |p| p,
+    };
+    const applied = a.applied;
     defer ctx.gpa.free(applied.text);
-    writeFileAtomic(ctx.io, ctx.arena, abs, applied.text) catch |e| switch (e) {
+    writeFileAtomic(ctx.io, ctx.arena, a.abs, applied.text) catch |e| switch (e) {
         error.DanglingSymlink => return failed(ctx, "refusing to edit {s}: it is a symlink to a missing file", .{a.path}),
         else => return e,
     };
-    try ctx.reads.record(ctx.io, abs, applied.text);
+    try ctx.reads.record(ctx.io, a.abs, applied.text);
     return .{ .text = try std.fmt.allocPrint(ctx.arena, "edited {s} ({t}, {d} replacement(s))", .{ a.path, applied.strategy, applied.count }) };
 }
diff --git a/src/tools/patch.zig b/src/tools/patch.zig
index 3ada91b..3c26ec5 100644
--- a/src/tools/patch.zig
+++ b/src/tools/patch.zig
@@ -577,5 +577,5 @@ const Args = struct { patch: []const u8 };
 
 /// One validated operation, ready to write.
-const Step = struct {
+pub const Step = struct {
     op: Op,
     abs: []const u8,
@@ -585,9 +585,15 @@ const Step = struct {
     content: []const u8 = "",
     owned: bool = false,
+    /// The file before a delete or update, in `ctx.arena`.
+    old: []const u8 = "",
     /// Bytes read from disk to validate the step.
     read_len: usize = 0,
 };
 
-fn runApplyPatch(ctx: *Context, args: std.json.Value) anyerror!Output {
+pub const Plan = union(enum) { failed: Output, ok: []Step };
+
+/// Parses the patch and checks every operation without writing. Also used by `preview`.
+/// Free the steps with `freeSteps`.
+pub fn plan(ctx: *Context, args: std.json.Value) !Plan {
     const a = try tool.decodeArgs(Args, ctx, args);
     if (a.patch.len > max_patch_bytes)
@@ -595,5 +601,5 @@ fn runApplyPatch(ctx: *Context, args: std.json.Value) anyerror!Output {
     var diag: Diag = .{};
     const ops = parseDiag(ctx.arena, a.patch, &diag) catch |e| switch (e) {
-        error.InvalidPatch => return file_tools.failed(ctx, "invalid patch: {s}", .{diag.message()}),
+        error.InvalidPatch => return .{ .failed = try file_tools.failed(ctx, "invalid patch: {s}", .{diag.message()}) },
         else => return e,
     };
@@ -605,19 +611,34 @@ fn runApplyPatch(ctx: *Context, args: std.json.Value) anyerror!Output {
     for (ops, steps) |op, *s| {
         s.* = .{ .op = op, .abs = try file_tools.resolve(ctx, opPath(op)) };
-        if (try claim(ctx, &seen, s.abs, opPath(op))) |o| return o;
+        if (try claim(ctx, &seen, s.abs, opPath(op))) |o| return .{ .failed = o };
         if (op == .update) if (op.update.move_to) |dest| {
             s.abs_dest = try file_tools.resolve(ctx, dest);
-            if (try claim(ctx, &seen, s.abs_dest, dest)) |o| return o;
+            if (try claim(ctx, &seen, s.abs_dest, dest)) |o| return .{ .failed = o };
         };
     }
 
-    defer for (steps) |s| if (s.owned) ctx.gpa.free(s.content);
+    var keep = false;
+    defer if (!keep) freeSteps(ctx, steps);
     var held: usize = 0;
     for (steps) |*s| {
-        if (try validate(ctx, s, &diag)) |o| return o;
+        if (try validate(ctx, s, &diag)) |o| return .{ .failed = o };
         held += s.read_len + s.content.len;
         if (held > max_plan_bytes)
-            return file_tools.failed(ctx, "the patch touches more than {d} MiB of file content; split it into smaller patches", .{max_plan_bytes >> 20});
+            return .{ .failed = try file_tools.failed(ctx, "the patch touches more than {d} MiB of file content; split it into smaller patches", .{max_plan_bytes >> 20}) };
     }
+    keep = true;
+    return .{ .ok = steps };
+}
+
+pub fn freeSteps(ctx: *Context, steps: []const Step) void {
+    for (steps) |s| if (s.owned) ctx.gpa.free(s.content);
+}
+
+fn runApplyPatch(ctx: *Context, args: std.json.Value) anyerror!Output {
+    const steps = switch (try plan(ctx, args)) {
+        .failed => |o| return o,
+        .ok => |x| x,
+    };
+    defer freeSteps(ctx, steps);
 
     var out: std.Io.Writer.Allocating = .init(ctx.arena);
@@ -671,4 +692,5 @@ fn validate(ctx: *Context, s: *Step, diag: *Diag) !?Output {
             };
             s.read_len = bytes.len;
+            s.old = bytes;
             ctx.reads.checkContent(ctx.io, s.abs, bytes) catch |e| return try file_tools.refusal(ctx, "delete", p, e);
         },
@@ -679,4 +701,5 @@ fn validate(ctx: *Context, s: *Step, diag: *Diag) !?Output {
             };
             s.read_len = bytes.len;
+            s.old = bytes;
             ctx.reads.checkContent(ctx.io, s.abs, bytes) catch |e| return try file_tools.refusal(ctx, "edit", x.path, e);
             if (x.move_to) |dest| if (try checkTarget(ctx, s.abs_dest, dest)) |o| return o;
diff --git a/src/tools/registry.zig b/src/tools/registry.zig
index ed51a27..49f2d74 100644
--- a/src/tools/registry.zig
+++ b/src/tools/registry.zig
@@ -105,4 +105,16 @@ fn capOutput(ctx: *Context, text: []const u8) ![]const u8 {
 }
 
+/// The blob handle in the truncation notice that ends a tool result, or null.
+pub fn outputHandle(content: []const u8) ?[]const u8 {
+    if (!std.mem.endsWith(u8, content, ")]")) return null;
+    const line = if (std.mem.lastIndexOfScalar(u8, content, '\n')) |i| content[i + 1 ..] else content;
+    if (!std.mem.startsWith(u8, line, "[output truncated: ")) return null;
+    const key = "read_tool_result(handle=\"";
+    const at = (std.mem.indexOf(u8, line, key) orelse return null) + key.len;
+    const len = std.mem.indexOfScalar(u8, line[at..], '"') orelse return null;
+    const handle = line[at..][0..len];
+    return if (session.validBlobHandle(handle)) handle else null;
+}
+
 /// The preview without a handle, for when the blob could not be stored.
 fn unstoredPreview(ctx: *Context, text: []const u8, err: anyerror) []const u8 {
@@ -240,4 +252,7 @@ test "oversized output becomes preview + handle; read_tool_result returns the re
     const h_start = std.mem.indexOf(u8, r.content, "handle=\"").? + 8;
     const handle = r.content[h_start .. h_start + 17];
+    try std.testing.expectEqualStrings(handle, outputHandle(r.content).?);
+    try std.testing.expect(outputHandle("x\n[output truncated: 9 bytes total. Read more with read_tool_result(handle=\"../../etc/passwd\", offset=1)]") == null);
+    try std.testing.expect(outputHandle("plain") == null);
     const args = try std.fmt.allocPrint(t.ctx.arena, "{{\"handle\":\"{s}\",\"offset\":1000,\"limit\":100}}", .{handle});
     const r2 = reg.execute(&t.ctx, .{ .id = "2", .name = "read_tool_result", .args_json = args });
diff --git a/src/tools/tools.zig b/src/tools/tools.zig
index b8eb2a6..a6f4303 100644
--- a/src/tools/tools.zig
+++ b/src/tools/tools.zig
@@ -11,4 +11,7 @@ pub const file_tools = @import("file_tools.zig");
 pub const edit_apply = @import("edit_apply.zig");
 pub const patch = @import("patch.zig");
+pub const preview_mod = @import("preview.zig");
+pub const preview = preview_mod.preview;
+pub const Preview = preview_mod.Preview;
 pub const search_tools = @import("search_tools.zig");
 pub const shell_tool = @import("shell_tool.zig");
@@ -26,4 +29,5 @@ pub const FetchJobs = tool.FetchJobs;
 pub const decodeArgs = tool.decodeArgs;
 pub const Registry = registry.Registry;
+pub const outputHandle = registry.outputHandle;
 
 /// Per-session tool state shared by every call: what the model has read, its todo list,
@@ -44,4 +48,19 @@ pub const State = struct {
     }
 
+    /// Forgets what belongs to one session: files read, todos, and background jobs, which
+    /// are killed. Returns how many of those were still running.
+    pub fn resetSession(self: *State, io: std.Io) usize {
+        const gpa = self.shells.gpa;
+        var running: usize = 0;
+        for (self.shells.jobs.items) |job| running += @intFromBool(!job.exited.load(.acquire));
+        self.shells.deinit(io);
+        self.shells = ShellJobs.init(gpa);
+        self.reads.deinit();
+        self.reads = ReadTracker.init(gpa);
+        self.todos.items = .empty;
+        _ = self.todos.arena.reset(.free_all);
+        return running;
+    }
+
     /// Kills every background job's process group, waits for abandoned fetches, then frees
     /// everything. Fetches use the HTTP client, so call this before freeing it.
@@ -64,4 +83,29 @@ pub fn builtin(cfg: *const config.Config) []const Tool {
 }
 
+test "R27: resetSession forgets reads and todos and kills background jobs" {
+    const io = std.testing.io;
+    const gpa = std.testing.allocator;
+    var tmp = std.testing.tmpDir(.{});
+    defer tmp.cleanup();
+    const dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
+    defer gpa.free(dir);
+    const log = try std.fs.path.join(gpa, &.{ dir, "job.log" });
+    defer gpa.free(log);
+    var env: std.process.Environ.Map = .init(gpa);
+    defer env.deinit();
+    try env.put("PATH", "/usr/bin:/bin");
+    var s = State.init(gpa);
+    defer s.deinit(io);
+    try s.reads.record(io, "/x", "x");
+    try s.todos.items.append(s.todos.arena.allocator(), .{ .content = "c", .status = "pending" });
+    _ = try s.shells.start(io, &env, dir, &.{ "sleep", "30" }, log);
+    const pid = s.shells.jobs.items[0].pid;
+    try std.testing.expectEqual(@as(usize, 1), s.resetSession(io));
+    try std.testing.expectEqual(@as(usize, 0), s.todos.items.items.len);
+    try std.testing.expectError(error.NotRead, s.reads.check(io, "/x"));
+    try std.testing.expectError(error.ProcessNotFound, std.posix.kill(pid, @fromBackingInt(@intCast(0))));
+    try std.testing.expectEqual(@as(usize, 0), s.resetSession(io));
+}
+
 test "builtin list hides web_search and includes core tools" {
     const cfg: config.Config = .{};
@@ -87,4 +131,5 @@ test {
     _ = @import("state_guard.zig");
     _ = @import("patch.zig");
+    _ = @import("preview.zig");
     _ = @import("shell_jobs.zig");
     _ = @import("shell_tool.zig");
```

- [ ] **Step 4: Ask with the call and its preview; log the history in the fake provider**

```diff
diff --git a/src/agent/loop.zig b/src/agent/loop.zig
index 87e896a..69b07f0 100644
--- a/src/agent/loop.zig
+++ b/src/agent/loop.zig
@@ -340,8 +340,12 @@ fn decide(t: *Turn, tool: tools.Tool, call: chat.ToolCall, result: *TurnResult)
     }
     if (t.yes) return null;
+    var arena = std.heap.ArenaAllocator.init(t.gpa);
+    defer arena.deinit();
+    var ctx = context(t, arena.allocator());
+    const preview = tools.preview(&ctx, call);
     const answer = answer: {
         const was = t.io.swapCancelProtection(.unblocked);
         defer _ = t.io.swapCancelProtection(was);
-        break :answer t.surface.askPermission(call.name, call.args_json);
+        break :answer t.surface.askPermission(call, preview);
     };
     return switch (answer) {
@@ -357,8 +361,16 @@ fn decide(t: *Turn, tool: tools.Tool, call: chat.ToolCall, result: *TurnResult)
 /// Runs one call into `slot`. Never fails: the registry turns every error into a result.
 fn runOne(t: *Turn, call: chat.ToolCall, slot: *Slot) void {
-    var ctx: tools.Context = .{
+    var ctx = context(t, slot.arena.allocator());
+    const start = nowMs(t.io);
+    slot.result = t.registry.execute(&ctx, call);
+    if (ctx.task_canceled) t.cancel.store(true, .release);
+    t.surface.onToolFinish(call, slot.result, @intCast(@max(0, nowMs(t.io) - start)));
+}
+
+fn context(t: *Turn, arena: std.mem.Allocator) tools.Context {
+    return .{
         .gpa = t.gpa,
         .io = t.io,
-        .arena = slot.arena.allocator(),
+        .arena = arena,
         .env = t.env,
         .root = t.root,
@@ -373,8 +385,4 @@ fn runOne(t: *Turn, call: chat.ToolCall, slot: *Slot) void {
         .asker = t.surface.asker,
     };
-    const start = nowMs(t.io);
-    slot.result = t.registry.execute(&ctx, call);
-    if (ctx.task_canceled) t.cancel.store(true, .release);
-    t.surface.onToolFinish(call, slot.result, @intCast(@max(0, nowMs(t.io) - start)));
 }
 
@@ -523,4 +531,5 @@ const RecordingSurface = struct {
     decision: surface.Decision = .allow,
     asks: u32 = 0,
+    previews: u32 = 0,
     last_failure: [256]u8 = undefined,
     last_failure_len: usize = 0,
@@ -541,6 +550,7 @@ const RecordingSurface = struct {
         of(ctx).tool_results += 1;
     }
-    fn ask(ctx: *anyopaque, _: []const u8, _: []const u8) surface.Decision {
+    fn ask(ctx: *anyopaque, _: chat.ToolCall, preview: ?tools.Preview) surface.Decision {
         of(ctx).asks += 1;
+        of(ctx).previews += @intFromBool(preview != null);
         return of(ctx).decision;
     }
@@ -1130,5 +1140,5 @@ const TaskCancel = struct {
     }
     /// Waits like the UI does: a cancel of the task sets the flag and denies.
-    fn askBlock(ctx: *anyopaque, _: []const u8, _: []const u8) surface.Decision {
+    fn askBlock(ctx: *anyopaque, _: chat.ToolCall, _: ?tools.Preview) surface.Decision {
         const h: *LoopHarness = @ptrCast(@alignCast(ctx));
         reached.set(h.io);
@@ -1289,2 +1299,14 @@ test "a failed step logs the usage it reported" {
     try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, try h.sessionLog(), "\"usage\""));
 }
+
+test "R14: an edit of a file read in the same step is asked with its diff" {
+    const script = "{\"tool_calls\":[{\"name\":\"read\",\"args\":{\"path\":\"a.txt\"}},{\"name\":\"edit\",\"args\":{\"path\":\"a.txt\",\"old_string\":\"1\",\"new_string\":\"2\"}}]}\n{\"text\":\"ok\"}\n";
+    for (0..20) |_| {
+        const h = try LoopHarness.init(script, 10, &tools.file_tools.list);
+        defer h.deinit();
+        try h.tmp.dir.writeFile(h.io, .{ .sub_path = "repo/a.txt", .data = "1\n" });
+        _ = try runTurn(h.turn(), "go");
+        try std.testing.expectEqual(@as(u32, 1), h.surface_state.previews);
+        try std.testing.expectEqual(chat.ToolStatus.ok, h.history.items[3].tool_result.?.status);
+    }
+}
diff --git a/src/agent/surface.zig b/src/agent/surface.zig
index 8634059..a8745b5 100644
--- a/src/agent/surface.zig
+++ b/src/agent/surface.zig
@@ -24,6 +24,7 @@ pub const Surface = struct {
     /// May wait for the user. When `Turn.cancel` is set, or the wait returns
     /// `error.Canceled` (then it sets `Turn.cancel` itself), it returns `deny`.
-    /// `summary` is the call's raw argument JSON (model-supplied, untrusted).
-    askPermissionFn: *const fn (*anyopaque, tool: []const u8, summary: []const u8) Decision,
+    /// `call` is model-supplied and untrusted. `preview` is the change it would make to files,
+    /// if that could be worked out; both are valid during the call.
+    askPermissionFn: *const fn (*anyopaque, call: chat.ToolCall, preview: ?tools.Preview) Decision,
     /// Passed to tools as `Context.asker` (the `question` tool); null when headless.
     asker: ?tools.Asker,
@@ -41,6 +42,6 @@ pub const Surface = struct {
         if (self.onToolFinishFn) |f| f(self.ctx, call, result, elapsed_ms);
     }
-    pub fn askPermission(self: Surface, tool: []const u8, summary: []const u8) Decision {
-        return self.askPermissionFn(self.ctx, tool, summary);
+    pub fn askPermission(self: Surface, call: chat.ToolCall, preview: ?tools.Preview) Decision {
+        return self.askPermissionFn(self.ctx, call, preview);
     }
 };
diff --git a/src/cli/ask_cmd.zig b/src/cli/ask_cmd.zig
index 92bd197..058ba8c 100644
--- a/src/cli/ask_cmd.zig
+++ b/src/cli/ask_cmd.zig
@@ -435,5 +435,5 @@ const Ui = union(enum) {
     }
     /// Headless: nobody can answer. (`--yes` approves before this is asked.)
-    fn askPermission(_: *anyopaque, _: []const u8, _: []const u8) agent.Decision {
+    fn askPermission(_: *anyopaque, _: chat.ToolCall, _: ?tools.Preview) agent.Decision {
         return .deny_noninteractive;
     }
diff --git a/src/gateway/fake.zig b/src/gateway/fake.zig
index 37acf13..918765f 100644
--- a/src/gateway/fake.zig
+++ b/src/gateway/fake.zig
@@ -7,4 +7,6 @@ const event = @import("event.zig");
 /// The most bytes `play` reads from `CX_FAKE_SCRIPT`.
 pub const max_script_bytes = 8 << 20;
+/// The most bytes of each message's text or result that `CX_FAKE_LOG` records.
+const max_logged_bytes = 200;
 
 pub const Step = struct {
@@ -89,5 +91,13 @@ pub const Script = struct {
             last_user = m.text;
         };
-        const line = try std.json.Stringify.valueAlloc(a, .{ .model = req.model, .system_len = req.system.len, .messages = req.messages.len, .tools = names.items, .last_user = last_user }, .{});
+        const Brief = struct { role: []const u8, text: []const u8 };
+        const history = try a.alloc(Brief, req.messages.len);
+        for (req.messages, history) |m, *b| {
+            const body = if (m.tool_result) |r| r.content else m.text;
+            var n = @min(body.len, max_logged_bytes);
+            while (n > 0 and n < body.len and body[n] & 0xC0 == 0x80) n -= 1;
+            b.* = .{ .role = @tagName(m.role), .text = body[0..n] };
+        }
+        const line = try std.json.Stringify.valueAlloc(a, .{ .model = req.model, .system_len = req.system.len, .messages = req.messages.len, .tools = names.items, .last_user = last_user, .history = history }, .{});
         var f = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = false });
         defer f.close(io);
```

- [ ] **Step 5: Run all tests, then commit**

Run: `task ci`
Expected: PASS

```bash
git add src && git commit -m "feat(tools): previews of file changes, session reset, stored output handles"
```

### Task 3: One conversation for `cx ask` and the UI, with its cost

**Implements:** R2 and R28 (opening and replaying a session), R22, R23, R27 (`/resume` list, `/cost` numbers), R29 (the messages of a session that cannot be opened)

**Files:**
- Create: `src/gateway/prices.zig`, `src/runtime/ledger.zig`, `src/runtime/conversation.zig`
- Modify: `src/gateway/gateway.zig` (exports), `src/gateway/models.zig` (`table`: Claude context windows), `src/session/replay.zig` (`History`, `load`), `src/session/store.zig` (`Store.list`), `src/session/session.zig` (export), `src/runtime/runtime.zig` (exports), `src/agent/surface.zig` (`onUsageFn`), `src/agent/loop.zig` (`logUsage`, `Tee`), `src/cli/ask_cmd.zig` (`execute`; `openSession`, `openId`, `printableId`, `replayInto`, `updateMeta`, `readMeta`, `makeTitle` move out)
- Test: in the new files, `store.zig`, `loop.zig`; `src/cli/ask_test.zig` guards that `cx ask` behaves as before

**Interfaces:**
- Consumes: Task 1's `logUsage` (changed here to take the `Tee`).
- Produces:
  - `runtime.Conversation.start(store: *session.Store, root: []const u8, choice: Choice, diag: *conversation.Diag) error{ Reported, OutOfMemory }!*Conversation`, `Choice = union(enum) { new: []const u8, newest, id: []const u8 }`, `Diag.text`; fields `sess`, `history: std.ArrayList(chat.Message)`, `arena`, `ledger: Ledger`, `recorded_model`; `updateMeta(model, prompt) !void`, `close() void`
  - `runtime.Ledger{ rows, context_tokens: ?u64 }`, `add(model_ref, usage, context_tokens) !void`, `total() struct { row: Row, priced: bool }`, `Row{ model, usage, cost: u64, unpriced: bool }`
  - `gateway.prices.cost(model_ref, usage) ?u64` in units of 10^-12 dollar, `gateway.prices.as_of`
  - `session.Store.list(arena, project_root, max) ![]const session.Summary{ id, title, updated_ms }`
  - `Surface.onUsageFn: ?*const fn (*anyopaque, record: chat.Usage, context_tokens: u64) void = null`; `context_tokens` is 0 for a step that was cut off, and `Ledger.add` then keeps the last value

- [ ] **Step 1: Create the price table `src/gateway/prices.zig`, with its tests.** The numbers are from models.dev on 2026-12-12. Copy them; do not look prices up again.

```zig
//! What models cost, for the estimates in the footer and `/cost`. From models.dev on
//! `as_of`; like the limits in `models.zig`, changed only by releases. A model that models.dev
//! does not list for its provider has no entry and no cost; subscriptions (`chatgpt`,
//! `copilot`) and custom providers never have one.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const models = @import("models.zig");
const chat = shared.chat;

pub const as_of = "2026-12-12";

/// Micro-dollars per million tokens. Without a separate cache price, the input price.
pub const Price = struct { input: u32, output: u32, cache_read: u32, cache_write: u32 };
/// `price` applies to the whole request when its input has more than `above` tokens.
pub const Tier = struct { above: u32, price: Price };
pub const Entry = struct { provider: []const u8, id: []const u8, price: Price, tier: ?Tier = null };

pub const table = [_]Entry{
    .{ .provider = "anthropic", .id = "claude-opus-5-5", .price = .{ .input = 4_000_000, .output = 20_000_000, .cache_read = 200_000, .cache_write = 5_000_000 } },
    .{ .provider = "anthropic", .id = "claude-sonnet-5-5", .price = .{ .input = 2_000_000, .output = 10_000_000, .cache_read = 100_000, .cache_write = 2_500_000 } },
    .{ .provider = "anthropic", .id = "claude-haiku-5-5", .price = .{ .input = 100_000, .output = 500_000, .cache_read = 10_000, .cache_write = 125_000 }, .tier = .{ .above = 100_000, .price = .{ .input = 500_000, .output = 2_500_000, .cache_read = 50_000, .cache_write = 625_000 } } },
    .{ .provider = "google-cloud", .id = "gemini-3.8-flash", .price = .{ .input = 750_000, .output = 3_750_000, .cache_read = 75_000, .cache_write = 750_000 } },
    .{ .provider = "google", .id = "gemini-3.8-flash", .price = .{ .input = 750_000, .output = 3_750_000, .cache_read = 75_000, .cache_write = 750_000 } },
    .{ .provider = "google", .id = "gemini-3.5-flash", .price = .{ .input = 1_500_000, .output = 9_000_000, .cache_read = 150_000, .cache_write = 1_500_000 } },
    .{ .provider = "google", .id = "gemini-3.1-pro-preview", .price = .{ .input = 2_000_000, .output = 12_000_000, .cache_read = 200_000, .cache_write = 2_000_000 }, .tier = .{ .above = 200_000, .price = .{ .input = 4_000_000, .output = 18_000_000, .cache_read = 400_000, .cache_write = 4_000_000 } } },
    .{ .provider = "google", .id = "gemini-2.5-pro", .price = .{ .input = 750_000, .output = 3_750_000, .cache_read = 75_000, .cache_write = 750_000 } },
    .{ .provider = "google", .id = "gemini-2.5-flash", .price = .{ .input = 300_000, .output = 2_500_000, .cache_read = 30_000, .cache_write = 300_000 } },
    .{ .provider = "openai", .id = "gpt-5.5", .price = .{ .input = 5_000_000, .output = 30_000_000, .cache_read = 500_000, .cache_write = 5_000_000 }, .tier = .{ .above = 272_000, .price = .{ .input = 10_000_000, .output = 45_000_000, .cache_read = 1_000_000, .cache_write = 10_000_000 } } },
    .{ .provider = "openai", .id = "gpt-5.4", .price = .{ .input = 2_500_000, .output = 15_000_000, .cache_read = 250_000, .cache_write = 2_500_000 }, .tier = .{ .above = 272_000, .price = .{ .input = 5_000_000, .output = 22_500_000, .cache_read = 500_000, .cache_write = 5_000_000 } } },
    .{ .provider = "openai", .id = "gpt-5.4-mini", .price = .{ .input = 750_000, .output = 4_500_000, .cache_read = 75_000, .cache_write = 750_000 } },
    .{ .provider = "openai", .id = "gpt-5.3-codex", .price = .{ .input = 1_750_000, .output = 14_000_000, .cache_read = 175_000, .cache_write = 1_750_000 } },
    .{ .provider = "openai", .id = "gpt-5.2", .price = .{ .input = 1_750_000, .output = 14_000_000, .cache_read = 175_000, .cache_write = 1_750_000 } },
    .{ .provider = "openai", .id = "gpt-5.1", .price = .{ .input = 1_250_000, .output = 10_000_000, .cache_read = 125_000, .cache_write = 1_250_000 } },
    .{ .provider = "openai", .id = "gpt-5.5-pro", .price = .{ .input = 30_000_000, .output = 180_000_000, .cache_read = 30_000_000, .cache_write = 30_000_000 }, .tier = .{ .above = 272_000, .price = .{ .input = 60_000_000, .output = 270_000_000, .cache_read = 60_000_000, .cache_write = 60_000_000 } } },
    .{ .provider = "openai", .id = "gpt-5.4-pro", .price = .{ .input = 30_000_000, .output = 180_000_000, .cache_read = 30_000_000, .cache_write = 30_000_000 }, .tier = .{ .above = 272_000, .price = .{ .input = 60_000_000, .output = 270_000_000, .cache_read = 60_000_000, .cache_write = 60_000_000 } } },
    .{ .provider = "openai", .id = "gpt-5.4-nano", .price = .{ .input = 200_000, .output = 1_250_000, .cache_read = 20_000, .cache_write = 200_000 } },
    .{ .provider = "openai", .id = "gpt-5.2-pro", .price = .{ .input = 21_000_000, .output = 168_000_000, .cache_read = 21_000_000, .cache_write = 21_000_000 } },
    .{ .provider = "openai", .id = "gpt-4.1", .price = .{ .input = 2_000_000, .output = 8_000_000, .cache_read = 500_000, .cache_write = 2_000_000 } },
};

pub fn find(provider: []const u8, id: []const u8) ?Entry {
    for (table) |e| if (std.mem.eql(u8, e.provider, provider) and std.mem.eql(u8, e.id, id)) return e;
    return null;
}

/// Cost of one usage record in millionths of a micro-dollar (10^12 to the dollar), or null
/// when the model has no price. Saturates instead of overflowing.
pub fn cost(model_ref: []const u8, u: chat.Usage) ?u64 {
    const ref = models.splitRef(model_ref) catch return null;
    return costOf(find(ref.provider, ref.model) orelse return null, u);
}

fn costOf(e: Entry, u: chat.Usage) u64 {
    const p = if (e.tier) |t| (if (u.input_tokens > t.above) t.price else e.price) else e.price;
    // `input_tokens` includes the cached ones.
    const uncached = u.input_tokens -| u.cache_read_tokens -| u.cache_write_tokens;
    return (uncached *| p.input) +| (u.cache_read_tokens *| p.cache_read) +|
        (u.cache_write_tokens *| p.cache_write) +| (u.output_tokens *| p.output);
}

test "R23: cached input, cache writes, the higher tier and saturation" {
    const e: Entry = .{ .provider = "p", .id = "m", .price = .{ .input = 10, .output = 100, .cache_read = 1, .cache_write = 20 }, .tier = .{ .above = 1000, .price = .{ .input = 11, .output = 101, .cache_read = 2, .cache_write = 21 } } };
    try std.testing.expectEqual(@as(u64, 0), costOf(e, .{}));
    try std.testing.expectEqual(@as(u64, 700 * 10 + 200 * 1 + 100 * 20 + 5 * 100), costOf(e, .{ .input_tokens = 1000, .cache_read_tokens = 200, .cache_write_tokens = 100, .output_tokens = 5 }));
    try std.testing.expectEqual(@as(u64, 1001 * 11 + 101), costOf(e, .{ .input_tokens = 1001, .output_tokens = 1 }));
    // Counts come from providers: more cached than input must not wrap.
    try std.testing.expectEqual(@as(u64, 9), costOf(e, .{ .input_tokens = 1, .cache_read_tokens = 9 }));
    try std.testing.expectEqual(@as(u64, std.math.maxInt(u64)), costOf(e, .{ .output_tokens = std.math.maxInt(u64) }));
}

test "R23: priced and unpriced references" {
    // 1M input and 1M output tokens of Sonnet 5.5, above no tier: $2 + $10.
    try std.testing.expectEqual(@as(u64, 12_000_000_000_000), cost("anthropic/claude-sonnet-5-5", .{ .input_tokens = 1_000_000, .output_tokens = 1_000_000 }).?);
    for ([_][]const u8{ "chatgpt/gpt-5.5", "copilot/gpt-5.5", "fake/m", "local/llama", "nope", "" }) |ref| try std.testing.expect(cost(ref, .{ .input_tokens = 1 }) == null);
}

test "every price belongs to a model in the table" {
    for (table) |e| {
        const known = for (models.table) |m| {
            if (std.mem.eql(u8, m.provider, e.provider) and std.mem.eql(u8, m.id, e.id)) break true;
        } else false;
        try std.testing.expect(known);
    }
}
```

- [ ] **Step 2: Create the ledger `src/runtime/ledger.zig`, with its tests**

```zig
//! Tokens and cost of one session, per model. Adds up the session log's usage records, so the
//! numbers are the same live and after a resume.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const gateway = @import("../gateway/gateway.zig");
const chat = shared.chat;

pub const Ledger = struct {
    /// Most models listed; the rest are added up in one row named `other_models`.
    pub const max_rows = 32;
    pub const other_models = "other models";

    pub const Row = struct {
        model: []const u8,
        usage: chat.Usage = .{},
        /// See `gateway.prices.cost`.
        cost: u64 = 0,
        /// Records of this model had no price.
        unpriced: bool = false,
    };

    gpa: std.mem.Allocator,
    rows: std.ArrayList(Row) = .empty,
    /// Input plus output tokens of the last model step, for the context percentage.
    context_tokens: ?u64 = null,

    pub fn init(gpa: std.mem.Allocator) Ledger {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Ledger) void {
        for (self.rows.items) |r| self.gpa.free(r.model);
        self.rows.deinit(self.gpa);
        self.* = undefined;
    }

    pub fn add(self: *Ledger, model_ref: []const u8, u: chat.Usage, context_tokens: u64) !void {
        const row = try self.rowFor(model_ref);
        addUsage(&row.usage, u);
        if (gateway.prices.cost(model_ref, u)) |c| row.cost +|= c else row.unpriced = true;
        // 0: the provider did not say.
        if (context_tokens > 0) self.context_tokens = context_tokens;
    }

    fn rowFor(self: *Ledger, model_ref: []const u8) !*Row {
        for (self.rows.items) |*r| if (std.mem.eql(u8, r.model, model_ref)) return r;
        if (self.rows.items.len == max_rows) return &self.rows.items[max_rows - 1];
        const last = self.rows.items.len == max_rows - 1;
        const name = try self.gpa.dupe(u8, if (last) other_models else model_ref);
        errdefer self.gpa.free(name);
        try self.rows.append(self.gpa, .{ .model = name });
        return &self.rows.items[self.rows.items.len - 1];
    }

    /// The sum of all rows; `model` is empty. `priced` says whether any record had a price.
    pub fn total(self: *const Ledger) struct { row: Row, priced: bool } {
        var t: Row = .{ .model = "" };
        var priced = false;
        for (self.rows.items) |r| {
            addUsage(&t.usage, r.usage);
            t.cost +|= r.cost;
            t.unpriced = t.unpriced or r.unpriced;
            priced = priced or r.cost > 0 or !r.unpriced;
        }
        return .{ .row = t, .priced = priced };
    }
};

fn addUsage(sum: *chat.Usage, u: chat.Usage) void {
    sum.input_tokens +|= u.input_tokens;
    sum.output_tokens +|= u.output_tokens;
    sum.cache_read_tokens +|= u.cache_read_tokens;
    sum.cache_write_tokens +|= u.cache_write_tokens;
}

test "R23: rows per model, totals, and models without a price" {
    var l = Ledger.init(std.testing.allocator);
    defer l.deinit();
    try std.testing.expect(!l.total().priced);
    try l.add("fake/m", .{ .input_tokens = 5, .output_tokens = 2 }, 7);
    try std.testing.expect(!l.total().priced and l.total().row.unpriced);
    try l.add("anthropic/claude-sonnet-5-5", .{ .input_tokens = 1_000_000 }, 1_000_000);
    try l.add("anthropic/claude-sonnet-5-5", .{ .input_tokens = 1_000_000 }, 1_000_000);
    try l.add("fake/m", .{}, 0); // the provider reported nothing
    const t = l.total();
    try std.testing.expect(t.priced and t.row.unpriced);
    try std.testing.expectEqual(@as(u64, 4_000_000_000_000), t.row.cost);
    try std.testing.expectEqual(@as(u64, 2_000_005), t.row.usage.input_tokens);
    try std.testing.expectEqual(@as(usize, 2), l.rows.items.len);
    try std.testing.expectEqual(@as(?u64, 1_000_000), l.context_tokens);
}

test "more models than rows end up in one row, and no token is lost" {
    var l = Ledger.init(std.testing.allocator);
    defer l.deinit();
    var buf: [16]u8 = undefined;
    for (0..100) |i| try l.add(try std.fmt.bufPrint(&buf, "x/{d}", .{i}), .{ .input_tokens = 1 }, 1);
    try std.testing.expectEqual(@as(usize, Ledger.max_rows), l.rows.items.len);
    try std.testing.expectEqualStrings(Ledger.other_models, l.rows.items[Ledger.max_rows - 1].model);
    try std.testing.expectEqual(@as(u64, 100), l.total().row.usage.input_tokens);
}
```

- [ ] **Step 3: Create the conversation `src/runtime/conversation.zig`, with its tests** (`makeTitle` and its test move here unchanged from `ask_cmd.zig`)

```zig
//! One open session with everything a turn continues: its history, its recorded model and its
//! usage ledger. Shared by `cx ask` and the inline UI.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const session = @import("../session/session.zig");
const Ledger = @import("ledger.zig").Ledger;
const chat = shared.chat;

pub const no_session_text = "no session to continue in this project";
/// A new session's title: the first this many characters of its first prompt.
pub const title_chars = 60;

/// Heap-allocated: `Turn` keeps pointers to `history`. Uses one task at a time.
pub const Conversation = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    /// Borrowed; outlives the conversation.
    root: []const u8,
    sess: *session.Session,
    /// Holds `history` and its strings, and `recorded_model`.
    arena: std.heap.ArenaAllocator,
    history: std.ArrayList(chat.Message) = .empty,
    ledger: Ledger,
    /// The model in the session's meta data; empty when unknown.
    recorded_model: []const u8 = "",

    /// Which session to open. `new` takes the model to record.
    pub const Choice = union(enum) { new: []const u8, newest, id: []const u8 };

    /// Creates a session, or opens one and loads its history. Calls that a kill left without a
    /// result get an `interrupted` one, in the log too. On `error.Reported`, `diag` says why.
    pub fn start(store: *session.Store, root: []const u8, choice: Choice, diag: *Diag) error{ Reported, OutOfMemory }!*Conversation {
        var newest: ?[]u8 = null;
        defer if (newest) |n| store.gpa.free(n);
        var id: ?[]const u8 = null;
        const got: anyerror!*Conversation = got: switch (choice) {
            .new => |model| wrap(store, root, store.create(root, model) catch |e| break :got e, false),
            .newest => {
                newest = store.newest(store.gpa, root) catch |e| break :got e;
                id = newest orelse break :got error.NoSession;
                break :got wrap(store, root, store.open(root, id.?) catch |e| break :got e, true);
            },
            .id => |x| {
                id = x;
                break :got wrap(store, root, store.open(root, x) catch |e| break :got e, true);
            },
        };
        return got catch |e| {
            if (e == error.OutOfMemory) return error.OutOfMemory;
            diag.set(id, e);
            return error.Reported;
        };
    }

    /// Takes over `sess`, also on errors.
    fn wrap(store: *session.Store, root: []const u8, sess: *session.Session, load: bool) !*Conversation {
        errdefer sess.close();
        const self = try store.gpa.create(Conversation);
        errdefer store.gpa.destroy(self);
        self.* = .{ .gpa = store.gpa, .io = store.io, .root = root, .sess = sess, .arena = .init(store.gpa), .ledger = .init(store.gpa) };
        errdefer self.arena.deinit();
        errdefer self.ledger.deinit();
        if (load) try self.replay();
        return self;
    }

    /// Closes the session and frees everything.
    pub fn close(self: *Conversation) void {
        self.sess.close();
        self.ledger.deinit();
        self.arena.deinit();
        self.gpa.destroy(self);
    }

    fn replay(self: *Conversation) !void {
        const a = self.arena.allocator();
        if (readMeta(a, self.io, self.sess)) |m| self.recorded_model = m.model;
        const bytes = try self.sess.logBytes(self.gpa);
        defer self.gpa.free(bytes);
        const h = try session.replay.load(a, bytes);
        try self.history.appendSlice(a, h.messages);
        for (h.records) |r| try self.ledger.add(r.model, r.usage, r.usage.input_tokens +| r.usage.output_tokens);
        if (h.repaired_tail == 0) return;
        for (h.messages[h.messages.len - h.repaired_tail ..]) |m| try self.sess.append(.{ .message = m });
        try self.sess.sync();
    }

    /// Records the turn just run in the meta data: time, model, and the title if there is none.
    pub fn updateMeta(self: *Conversation, model: []const u8, prompt: []const u8) !void {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const now = std.Io.Timestamp.now(self.io, .real).toMilliseconds();
        var meta: session.Meta = readMeta(arena.allocator(), self.io, self.sess) orelse .{ .id = self.sess.id, .project_root = self.root, .created_ms = now, .updated_ms = now };
        meta.updated_ms = now;
        meta.model = model;
        var buf: [title_chars * 4]u8 = undefined;
        if (meta.title.len == 0) meta.title = makeTitle(&buf, prompt);
        try self.sess.writeMeta(meta);
    }
};

/// Why `Conversation.start` failed, for the user.
pub const Diag = struct {
    buf: [160]u8 = undefined,
    text: []const u8 = "",

    fn set(d: *Diag, id: ?[]const u8, err: anyerror) void {
        d.text = if (err == error.NoSession) no_session_text else (if (id) |x| switch (err) {
            error.SessionInUse => std.fmt.bufPrint(&d.buf, "session {s} is in use by another cx process", .{printableId(x)}),
            error.SessionNotFound => std.fmt.bufPrint(&d.buf, "session {s} not found in this project", .{printableId(x)}),
            else => std.fmt.bufPrint(&d.buf, "could not open session {s}: {t}", .{ printableId(x), err }),
        } else std.fmt.bufPrint(&d.buf, "could not create a session: {t}", .{err})) catch "could not open the session";
    }
};

/// User-typed ids are echoed only when well-formed (20 lowercase hex characters).
fn printableId(id: []const u8) []const u8 {
    if (id.len != 20) return "<invalid id>";
    for (id) |c| switch (c) {
        '0'...'9', 'a'...'f' => {},
        else => return "<invalid id>",
    };
    return id;
}

/// The session's `meta.json`, or null if it is missing or unreadable. Lives in `ar`.
fn readMeta(ar: std.mem.Allocator, io: std.Io, sess: *session.Session) ?session.Meta {
    const path = std.fs.path.join(ar, &.{ sess.dir_path, "meta.json" }) catch return null;
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, ar, .limited(1 << 20)) catch return null;
    return std.json.parseFromSliceLeaky(session.Meta, ar, text, .{ .ignore_unknown_fields = true }) catch null;
}

/// The first `title_chars` characters of `prompt` on one line, as valid UTF-8:
/// whitespace and control bytes become spaces, invalid bytes '?'.
pub fn makeTitle(buf: *[title_chars * 4]u8, prompt: []const u8) []const u8 {
    const p = std.mem.trim(u8, prompt, " \t\r\n");
    var n: usize = 0;
    var chars: usize = 0;
    var i: usize = 0;
    while (i < p.len and chars < title_chars) : (chars += 1) {
        const len = std.unicode.utf8ByteSequenceLength(p[i]) catch 0;
        if (len == 0 or i + len > p.len or !std.unicode.utf8ValidateSlice(p[i .. i + len])) {
            buf[n] = '?';
            n += 1;
            i += 1;
            continue;
        }
        if (len == 1) {
            const c = p[i];
            buf[n] = if (c < 0x20 or c == 0x7f) ' ' else c;
        } else if (len == 2 and p[i] == 0xC2 and p[i + 1] <= 0x9f) {
            buf[n] = ' '; // C1 control
            n += 1;
            i += 2;
            continue;
        } else @memcpy(buf[n..][0..len], p[i .. i + len]);
        n += len;
        i += len;
    }
    return buf[0..n];
}

test "R2, R23: a reopened conversation has the history, the model and the same ledger" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(home);
    var store = session.Store.init(gpa, io, home);
    var d: Diag = .{};
    try std.testing.expectError(error.Reported, Conversation.start(&store, "/p", .newest, &d));
    try std.testing.expectEqualStrings(no_session_text, d.text);

    const c = try Conversation.start(&store, "/p", .{ .new = "a/first" }, &d);
    const id = try gpa.dupe(u8, c.sess.id);
    defer gpa.free(id);
    for ([_]session.Record{
        .{ .turn_start = .{ .model = "anthropic/claude-sonnet-5-5" } },
        .{ .message = .{ .role = .user, .text = "hi" } },
        .{ .usage = .{ .input_tokens = 1_000_000 } },
        .{ .turn_start = .{ .model = "fake/m" } },
        .{ .usage = .{ .input_tokens = 10, .output_tokens = 5 } },
        .{ .message = .{ .role = .assistant, .tool_calls = &.{.{ .id = "c1", .name = "shell", .args_json = "{}" }} } },
    }) |r| try c.sess.append(r);
    try c.updateMeta("fake/m", "hi there");
    // `-c` names the session it found in use.
    try std.testing.expectError(error.Reported, Conversation.start(&store, "/p", .newest, &d));
    var want: [160]u8 = undefined;
    try std.testing.expectEqualStrings(try std.fmt.bufPrint(&want, "session {s} is in use by another cx process", .{id}), d.text);
    c.close();

    for (0..2) |_| { // the second time the repair is already in the log
        const r = try Conversation.start(&store, "/p", .newest, &d);
        defer r.close();
        try std.testing.expectEqualStrings("fake/m", r.recorded_model);
        try std.testing.expectEqual(@as(usize, 3), r.history.items.len);
        try std.testing.expectEqual(chat.ToolStatus.interrupted, r.history.items[2].tool_result.?.status);
        try std.testing.expectEqual(@as(usize, 2), r.ledger.rows.items.len);
        try std.testing.expectEqual(@as(u64, 2_000_000_000_000), r.ledger.total().row.cost);
        try std.testing.expectEqual(@as(?u64, 15), r.ledger.context_tokens);
    }
    try std.testing.expectError(error.Reported, Conversation.start(&store, "/p", .{ .id = "../x" }, &d));
    try std.testing.expectEqualStrings("session <invalid id> not found in this project", d.text);
}

test "makeTitle keeps 60 characters on one line as valid UTF-8" {
    var buf: [title_chars * 4]u8 = undefined;
    try std.testing.expectEqualStrings("fix the bug in x", makeTitle(&buf, "  fix the\nbug\tin x\n"));
    const long = shared.text.repeat("é", 70);
    const t = makeTitle(&buf, long);
    try std.testing.expectEqual(@as(usize, 120), t.len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(t));
    try std.testing.expectEqualStrings("a?b c ", makeTitle(&buf, "a\xffb\xc2\x9bc\x1b"));
}
```

- [ ] **Step 4: Run the tests to see them fail.** Add the exports of `gateway.zig` and `runtime.zig` from Step 5 first, so that the new files are compiled.

Run: `zig build test -Dtest-filter="R23"`
Expected: FAIL to compile: `History` has no field named `records`.

- [ ] **Step 5: Replay usage by model, list sessions, export the new files, correct Claude's context windows**

```diff
diff --git a/src/gateway/gateway.zig b/src/gateway/gateway.zig
index 9af4bc8..da71841 100644
--- a/src/gateway/gateway.zig
+++ b/src/gateway/gateway.zig
@@ -4,4 +4,5 @@ pub const sse = @import("sse.zig");
 pub const recovery = @import("recovery.zig");
 pub const models = @import("models.zig");
+pub const prices = @import("prices.zig");
 pub const providers = @import("providers.zig");
 pub const stream = @import("stream.zig");
@@ -26,4 +27,5 @@ test {
     _ = @import("recovery.zig");
     _ = @import("models.zig");
+    _ = @import("prices.zig");
     _ = @import("providers.zig");
     _ = @import("stream.zig");
diff --git a/src/gateway/models.zig b/src/gateway/models.zig
index e1e0c79..5ec254d 100644
--- a/src/gateway/models.zig
+++ b/src/gateway/models.zig
@@ -7,9 +7,9 @@ pub const Model = struct { provider: []const u8, id: []const u8, context_window:
 /// limit where it lists one. For `openai` and `copilot`, `reasoning` selects the Responses
 /// API (`providers.resolve`), so `copilot` models that Copilot serves only through Chat
-/// Completions leave it unset.
+/// Completions leave it unset. `max_output` is also the output size cx asks for.
 pub const table = [_]Model{
-    .{ .provider = "anthropic", .id = "claude-opus-5-5", .context_window = 200_000, .max_output = 32_000, .reasoning = true },
-    .{ .provider = "anthropic", .id = "claude-sonnet-5-5", .context_window = 200_000, .max_output = 64_000, .reasoning = true },
-    .{ .provider = "anthropic", .id = "claude-haiku-5-5", .context_window = 200_000, .max_output = 32_000 },
+    .{ .provider = "anthropic", .id = "claude-opus-5-5", .context_window = 1_000_000, .max_output = 32_000, .reasoning = true },
+    .{ .provider = "anthropic", .id = "claude-sonnet-5-5", .context_window = 1_000_000, .max_output = 64_000, .reasoning = true },
+    .{ .provider = "anthropic", .id = "claude-haiku-5-5", .context_window = 1_000_000, .max_output = 32_000 },
     .{ .provider = "google-cloud", .id = "gemini-3.8-flash", .context_window = 1_048_576, .max_output = 65_536, .reasoning = true },
     .{ .provider = "google-cloud", .id = "gemini-2.5-pro", .context_window = 1_048_576, .max_output = 65_536, .reasoning = true },
diff --git a/src/runtime/runtime.zig b/src/runtime/runtime.zig
index 9835372..e98f202 100644
--- a/src/runtime/runtime.zig
+++ b/src/runtime/runtime.zig
@@ -13,4 +13,7 @@ const gateway = @import("../gateway/gateway.zig");
 const session = @import("../session/session.zig");
 const tools = @import("../tools/tools.zig");
+pub const conversation = @import("conversation.zig");
+pub const Conversation = conversation.Conversation;
+pub const Ledger = @import("ledger.zig").Ledger;
 
 pub const Runtime = struct {
@@ -173,2 +176,7 @@ test {
     std.testing.refAllDecls(@This());
 }
+
+test {
+    _ = @import("conversation.zig");
+    _ = @import("ledger.zig");
+}
diff --git a/src/session/replay.zig b/src/session/replay.zig
index b5675cf..b300ad9 100644
--- a/src/session/replay.zig
+++ b/src/session/replay.zig
@@ -7,5 +7,8 @@ const Record = @import("record.zig").Record;
 /// `repaired_tail`: how many of the last messages are repairs. Those are the ones to
 /// persist; a repair placed before a later message is redone on every load instead.
-pub const History = struct { messages: []chat.Message, usage: chat.Usage, repaired: usize, repaired_tail: usize = 0 };
+pub const History = struct { messages: []chat.Message, usage: chat.Usage, records: []const UsageRecord = &.{}, repaired: usize, repaired_tail: usize = 0 };
+
+/// One usage record with the model of the turn it belongs to; empty if the log does not say.
+pub const UsageRecord = struct { model: []const u8, usage: chat.Usage };
 
 pub const interrupted_text = "interrupted: cx stopped before this tool finished";
@@ -19,4 +22,6 @@ pub fn load(arena: std.mem.Allocator, log_bytes: []const u8) !History {
     var msgs: std.ArrayList(chat.Message) = .empty;
     var usage: chat.Usage = .{};
+    var records: std.ArrayList(UsageRecord) = .empty;
+    var model: []const u8 = "";
     const complete_end = if (std.mem.lastIndexOfScalar(u8, log_bytes, '\n')) |i| i + 1 else 0;
     var lines = std.mem.splitScalar(u8, log_bytes[0..complete_end], '\n');
@@ -32,5 +37,7 @@ pub fn load(arena: std.mem.Allocator, log_bytes: []const u8) !History {
                 usage.cache_read_tokens +|= u.cache_read_tokens;
                 usage.cache_write_tokens +|= u.cache_write_tokens;
+                try records.append(arena, .{ .model = model, .usage = u });
             },
+            .turn_start => |t| model = t.model,
             else => {},
         }
@@ -61,5 +68,5 @@ pub fn load(arena: std.mem.Allocator, log_bytes: []const u8) !History {
         i = j - 1;
     }
-    return .{ .messages = out.items, .usage = usage, .repaired = repaired, .repaired_tail = tail };
+    return .{ .messages = out.items, .usage = usage, .records = records.items, .repaired = repaired, .repaired_tail = tail };
 }
 
diff --git a/src/session/session.zig b/src/session/session.zig
index 96d6204..0326383 100644
--- a/src/session/session.zig
+++ b/src/session/session.zig
@@ -7,4 +7,5 @@ pub const Store = store.Store;
 pub const Session = store.Session;
 pub const Meta = store.Meta;
+pub const Summary = store.Summary;
 pub const validBlobHandle = store.validBlobHandle;
 pub const Record = record.Record;
diff --git a/src/session/store.zig b/src/session/store.zig
index 21f51e8..a0e71a1 100644
--- a/src/session/store.zig
+++ b/src/session/store.zig
@@ -23,4 +23,9 @@ const max_blob_read: usize = 1 << 30;
 pub const Meta = struct { id: []const u8, project_root: []const u8, created_ms: i64, updated_ms: i64, title: []const u8 = "", model: []const u8 = "" };
 
+/// One session in `Store.list`.
+pub const Summary = struct { id: []const u8, title: []const u8, updated_ms: i64 };
+/// Most `meta.json` files `Store.list` reads.
+pub const max_listed_metas = 1000;
+
 const IndexLine = struct { id: []const u8, project: []const u8, created_ms: i64 };
 
@@ -136,4 +141,39 @@ pub const Store = struct {
     }
 
+    /// The project's sessions, last used first, at most `max`. Reads the metas of the newest
+    /// `max_listed_metas` sessions and skips what it cannot read. All in `arena`.
+    pub fn list(self: *Store, arena: std.mem.Allocator, project_root: []const u8, max: usize) ![]const Summary {
+        const path = try self.sessionDir(arena, project_root, "");
+        var dir = std.Io.Dir.cwd().openDir(self.io, path, .{ .iterate = true }) catch |e| switch (e) {
+            error.FileNotFound => return &.{},
+            else => return e,
+        };
+        defer dir.close(self.io);
+        var ids: std.ArrayList([]const u8) = .empty;
+        var it = dir.iterate();
+        while (try it.next(self.io)) |e| if (validId(e.name)) try ids.append(arena, try arena.dupe(u8, e.name));
+        std.mem.sort([]const u8, ids.items, {}, struct {
+            fn newer(_: void, a: []const u8, b: []const u8) bool {
+                return std.mem.lessThan(u8, b, a);
+            }
+        }.newer);
+        var out: std.ArrayList(Summary) = .empty;
+        for (ids.items[0..@min(ids.items.len, max_listed_metas)]) |id| {
+            const meta_path = try std.fs.path.join(arena, &.{ id, "meta.json" });
+            const text = dir.readFileAlloc(self.io, meta_path, arena, .limited(64 << 10)) catch |e| switch (e) {
+                error.OutOfMemory, error.Canceled => return e,
+                else => continue,
+            };
+            const m = std.json.parseFromSliceLeaky(Meta, arena, text, .{ .ignore_unknown_fields = true }) catch continue;
+            try out.append(arena, .{ .id = id, .title = m.title, .updated_ms = m.updated_ms });
+        }
+        std.mem.sort(Summary, out.items, {}, struct {
+            fn newer(_: void, a: Summary, b: Summary) bool {
+                return if (a.updated_ms != b.updated_ms) a.updated_ms > b.updated_ms else std.mem.lessThan(u8, b.id, a.id);
+            }
+        }.newer);
+        return out.items[0..@min(out.items.len, max)];
+    }
+
     fn appendIndex(self: *Store, line: IndexLine) !void {
         const dir = try std.fs.path.join(self.gpa, &.{ self.home, "sessions" });
@@ -382,4 +422,30 @@ test "create, append, sync, reopen after close, read log" {
 }
 
+test "R27: list gives the project's sessions, last used first" {
+    const gpa = std.testing.allocator;
+    const io = std.testing.io;
+    var tmp = std.testing.tmpDir(.{});
+    defer tmp.cleanup();
+    const home = try tmp.dir.realPathFileAlloc(io, ".", gpa);
+    defer gpa.free(home);
+    var arena = std.heap.ArenaAllocator.init(gpa);
+    defer arena.deinit();
+    var store = Store.init(gpa, io, home);
+    try std.testing.expectEqual(@as(usize, 0), (try store.list(arena.allocator(), "/p", 50)).len);
+    var ids: [3][20]u8 = undefined;
+    for (&ids, [_]i64{ 300, 100, 200 }) |*id, at| {
+        const s = try store.create("/p", "m");
+        defer s.close();
+        @memcpy(id, s.id);
+        try s.writeMeta(.{ .id = s.id, .project_root = "/p", .created_ms = 1, .updated_ms = at, .title = "t" });
+    }
+    const other = try store.create("/other", "m");
+    other.close();
+    const got = try store.list(arena.allocator(), "/p", 2);
+    try std.testing.expectEqual(@as(usize, 2), got.len);
+    try std.testing.expectEqualStrings(&ids[0], got[0].id);
+    try std.testing.expectEqualStrings(&ids[2], got[1].id);
+}
+
 test "second writer gets SessionInUse" {
     const gpa = std.testing.allocator;
```

- [ ] **Step 6: Report each usage record from the loop**

```diff
diff --git a/src/agent/loop.zig b/src/agent/loop.zig
index 69b07f0..3abec4b 100644
--- a/src/agent/loop.zig
+++ b/src/agent/loop.zig
@@ -149,5 +149,5 @@ fn runStep(t: *Turn, result: *TurnResult, base_prompt: []const u8, final: bool,
         return .stop;
     };
-    if (out != .completed) try logUsage(t, result, acc.usage);
+    if (out != .completed and !std.meta.eql(acc.usage, chat.Usage{})) try logUsage(t, result, &tee, false);
     switch (out) {
         .cancelled => {
@@ -175,6 +175,5 @@ fn runStep(t: *Turn, result: *TurnResult, base_prompt: []const u8, final: bool,
     // does not need it: the next user message simply follows the previous one.
     if (chat.sendable(msg) or msg.reasoning.len > 0) try persist(t, msg);
-    try t.session.append(.{ .usage = acc.usage });
-    addUsage(&result.usage, acc.usage);
+    try logUsage(t, result, &tee, true);
     try t.session.sync();
     if (msg.tool_calls.len == 0) {
@@ -205,9 +204,11 @@ fn runStep(t: *Turn, result: *TurnResult, base_prompt: []const u8, final: bool,
 }
 
-/// Records what a step that did not complete used, if the provider said.
-fn logUsage(t: *Turn, result: *TurnResult, u: chat.Usage) !void {
-    if (std.meta.eql(u, chat.Usage{})) return;
+/// Records what a step used, its retried attempts included.
+fn logUsage(t: *Turn, result: *TurnResult, tee: *const Tee, completed: bool) !void {
+    const u = tee.acc.usage;
     try t.session.append(.{ .usage = u });
     addUsage(&result.usage, u);
+    // A step that was cut off does not say how full the context is.
+    t.surface.onUsage(u, if (completed) (u.input_tokens +| u.output_tokens) -| tee.retried_tokens else 0);
 }
 
@@ -494,4 +495,6 @@ const Tee = struct {
     surface: surface.Surface,
     surface_err: ?anyerror = null,
+    /// Input plus output tokens of the attempts before the last retry.
+    retried_tokens: u64 = 0,
 
     fn sink(self: *Tee) gateway.Sink {
@@ -502,4 +505,5 @@ const Tee = struct {
         const self: *Tee = @ptrCast(@alignCast(ctx));
         try self.acc.add(ev);
+        if (ev == .retry) self.retried_tokens = self.acc.usage.input_tokens +| self.acc.usage.output_tokens;
         self.surface.onEvent(ev) catch |e| {
             self.surface_err = e;
@@ -1289,13 +1293,29 @@ test "R20: calls of a reply that was cut off report their end" {
 }
 
-test "a failed step logs the usage it reported" {
-    const h = try LoopHarness.init("{\"text\":\"x\",\"usage\":{\"input_tokens\":7},\"finish\":\"stop\"}\n", 10, &test_tools);
+test "R22: usage is reported per step, with the context of its last attempt" {
+    const h = try LoopHarness.init("", 10, &test_tools);
     defer h.deinit();
-    var r: TurnResult = .{ .status = .failed, .steps = 1, .usage = .{} };
+    const Seen = struct {
+        var step_context: u64 = 0;
+        fn usage(_: *anyopaque, _: chat.Usage, tokens: u64) void {
+            step_context = tokens;
+        }
+    };
     _ = h.turn();
-    try logUsage(&h.t, &r, .{});
-    try logUsage(&h.t, &r, .{ .input_tokens = 7 });
-    try std.testing.expectEqual(@as(u64, 7), r.usage.input_tokens);
-    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, try h.sessionLog(), "\"usage\""));
+    h.t.surface.onUsageFn = Seen.usage;
+    var acc = gateway.Accumulator.init(h.gpa);
+    defer acc.deinit();
+    var tee: Tee = .{ .acc = &acc, .surface = h.t.surface };
+    try tee.sink().emit(.{ .usage = .{ .input_tokens = 100, .output_tokens = 1 } });
+    try tee.sink().emit(.{ .retry = .{ .attempt = 1, .delay_ms = 0, .reason = "x" } });
+    try tee.sink().emit(.{ .usage = .{ .input_tokens = 100, .output_tokens = 7 } });
+    var r: TurnResult = .{ .status = .failed, .steps = 1, .usage = .{} };
+    try logUsage(&h.t, &r, &tee, false);
+    try std.testing.expectEqual(@as(u64, 0), Seen.step_context);
+    r.usage = .{};
+    try logUsage(&h.t, &r, &tee, true);
+    try std.testing.expectEqual(@as(u64, 107), Seen.step_context);
+    try std.testing.expectEqual(@as(u64, 200), r.usage.input_tokens);
+    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, try h.sessionLog(), "\"usage\""));
 }
 
diff --git a/src/agent/surface.zig b/src/agent/surface.zig
index a8745b5..da9d764 100644
--- a/src/agent/surface.zig
+++ b/src/agent/surface.zig
@@ -22,4 +22,7 @@ pub const Surface = struct {
     /// so unlike the others this one must be thread-safe. `result` is valid during the call.
     onToolFinishFn: ?*const fn (*anyopaque, call: chat.ToolCall, result: chat.ToolResult, elapsed_ms: u64) void = null,
+    /// Optional. Called after each usage record that the turn logs. `context_tokens`: input plus
+    /// output of the step's last attempt, or 0 for a step that was cut off. Runs on the turn's task.
+    onUsageFn: ?*const fn (*anyopaque, record: chat.Usage, context_tokens: u64) void = null,
     /// May wait for the user. When `Turn.cancel` is set, or the wait returns
     /// `error.Canceled` (then it sets `Turn.cancel` itself), it returns `deny`.
@@ -42,4 +45,7 @@ pub const Surface = struct {
         if (self.onToolFinishFn) |f| f(self.ctx, call, result, elapsed_ms);
     }
+    pub fn onUsage(self: Surface, record: chat.Usage, context_tokens: u64) void {
+        if (self.onUsageFn) |f| f(self.ctx, record, context_tokens);
+    }
     pub fn askPermission(self: Surface, call: chat.ToolCall, preview: ?tools.Preview) Decision {
         return self.askPermissionFn(self.ctx, call, preview);
```

- [ ] **Step 7: Make `cx ask` use the conversation**

```diff
diff --git a/src/cli/ask_cmd.zig b/src/cli/ask_cmd.zig
index 058ba8c..89a92d4 100644
--- a/src/cli/ask_cmd.zig
+++ b/src/cli/ask_cmd.zig
@@ -19,11 +19,8 @@ const chat = shared.chat;
 pub const usage_text = "usage: cx ask [flags] <prompt>";
 pub const no_model_text = "no model configured: pass --model provider/model or set \"model\" in ~/.cx/config.jsonc";
-pub const no_session_text = "no session to continue in this project";
 /// Most bytes of the prompt words joined with spaces.
 pub const max_prompt_words_bytes = 64 * 1024;
 /// Most bytes read from a non-terminal stdin.
 pub const max_stdin_bytes = 1 << 20;
-/// A new session's title: the first this many characters of its first prompt.
-pub const title_chars = 60;
 
 pub const AskArgs = struct {
@@ -187,28 +184,16 @@ pub fn execute(ctx: Ctx, a: AskArgs, out: *std.Io.Writer, err: *std.Io.Writer) !
     }
 
-    const sess = openSession(rt, a, a.model orelse fallback_model orelse "", err) catch |e| switch (e) {
+    const conv = openConversation(rt, a, a.model orelse fallback_model orelse "", err) catch |e| switch (e) {
         error.Reported => return 1,
         else => |x| return x,
     };
-    var sess_open = true;
-    defer if (sess_open) sess.close();
-
-    var model_arena = std.heap.ArenaAllocator.init(gpa);
-    defer model_arena.deinit();
-    const recorded: ?[]const u8 = if (resumed and a.model == null) blk: {
-        const m = readMeta(model_arena.allocator(), ctx.io, sess) orelse break :blk null;
-        break :blk nonEmpty(m.model);
-    } else null;
-    const model = a.model orelse recorded orelse fallback_model orelse {
+    var conv_open = true;
+    defer if (conv_open) conv.close();
+
+    const model = a.model orelse (if (resumed) nonEmpty(conv.recorded_model) else null) orelse fallback_model orelse {
         try fail(err, no_model_text);
         return 1;
     };
 
-    var history_arena = std.heap.ArenaAllocator.init(gpa);
-    defer history_arena.deinit();
-    const ha = history_arena.allocator();
-    var history: std.ArrayList(chat.Message) = .empty;
-    if (resumed) try replayInto(gpa, ha, sess, &history);
-
     var ui: Ui = if (a.json) .{ .json = .{ .w = out } } else .{ .plain = .{ .out = out, .err = err, .hold = if (ctx.stdout_tty) null else gpa } };
     defer switch (ui) {
@@ -223,7 +208,7 @@ pub fn execute(ctx: Ctx, a: AskArgs, out: *std.Io.Writer, err: *std.Io.Writer) !
         .gw = &rt.gw,
         .registry = &rt.registry,
-        .session = sess,
-        .history = &history,
-        .history_arena = ha,
+        .session = conv.sess,
+        .history = &conv.history,
+        .history_arena = conv.arena.allocator(),
         .surface = ui.surface(),
         .cancel = &rt.cancel,
@@ -254,12 +239,12 @@ pub fn execute(ctx: Ctx, a: AskArgs, out: *std.Io.Writer, err: *std.Io.Writer) !
     }
 
-    updateMeta(gpa, ctx.io, sess, rt.root, model, prompt) catch |e| {
+    conv.updateMeta(model, prompt) catch |e| {
         err.print("cx: warning: could not update the session meta: {t}\n", .{e}) catch {};
     };
     var id_buf: [20]u8 = undefined;
-    const id_len = sess.id.len;
-    @memcpy(id_buf[0..id_len], sess.id);
-    sess.close();
-    sess_open = false;
+    const id_len = conv.sess.id.len;
+    @memcpy(id_buf[0..id_len], conv.sess.id);
+    conv.close();
+    conv_open = false;
 
     const id = id_buf[0..id_len];
@@ -295,107 +280,13 @@ pub fn buildPrompt(gpa: std.mem.Allocator, words: []const u8, stdin_text: ?[]con
 /// Opens the session `a` asks for, or creates one. Errors the user should see are
 /// printed and returned as `error.Reported`.
-fn openSession(rt: *runtime.Runtime, a: AskArgs, model: []const u8, err: *std.Io.Writer) !*session.Session {
-    if (a.cont) {
-        const id = try rt.store.newest(rt.gpa, rt.root) orelse {
-            try fail(err, no_session_text);
-            return error.Reported;
-        };
-        defer rt.gpa.free(id);
-        return openId(rt, id, err);
-    }
-    if (a.resume_id) |id| return openId(rt, id, err);
-    return rt.store.create(rt.root, model) catch |e| {
-        try err.print("cx: could not create a session: {t}\n", .{e});
-        return error.Reported;
-    };
-}
-
-fn openId(rt: *runtime.Runtime, id: []const u8, err: *std.Io.Writer) !*session.Session {
-    return rt.store.open(rt.root, id) catch |e| {
-        var buf: [128]u8 = undefined;
-        const msg = switch (e) {
-            error.SessionInUse => std.fmt.bufPrint(&buf, "session {s} is in use by another cx process", .{printableId(id)}),
-            error.SessionNotFound => std.fmt.bufPrint(&buf, "session {s} not found in this project", .{printableId(id)}),
-            else => std.fmt.bufPrint(&buf, "could not open session {s}: {t}", .{ printableId(id), e }),
-        } catch "could not open the session";
-        try fail(err, msg);
-        return error.Reported;
+fn openConversation(rt: *runtime.Runtime, a: AskArgs, model: []const u8, err: *std.Io.Writer) !*runtime.Conversation {
+    var diag: runtime.conversation.Diag = .{};
+    const choice: runtime.Conversation.Choice = if (a.cont) .newest else if (a.resume_id) |id| .{ .id = id } else .{ .new = model };
+    return runtime.Conversation.start(&rt.store, rt.root, choice, &diag) catch |e| {
+        if (e == error.Reported) try fail(err, diag.text);
+        return e;
     };
 }
 
-/// User-typed ids are echoed only when well-formed (20 lowercase hex characters).
-fn printableId(id: []const u8) []const u8 {
-    if (id.len != 20) return "<invalid id>";
-    for (id) |c| switch (c) {
-        '0'...'9', 'a'...'f' => {},
-        else => return "<invalid id>",
-    };
-    return id;
-}
-
-/// Loads the session's history. Tool calls a kill left without a result get
-/// `interrupted` results, and those at the end of the log are appended to it now, so
-/// the log itself is repaired before the new turn is written after it.
-fn replayInto(gpa: std.mem.Allocator, ha: std.mem.Allocator, sess: *session.Session, history: *std.ArrayList(chat.Message)) !void {
-    const bytes = try sess.logBytes(gpa);
-    defer gpa.free(bytes);
-    const h = try session.replay.load(ha, bytes);
-    try history.appendSlice(ha, h.messages);
-    if (h.repaired_tail == 0) return;
-    for (h.messages[h.messages.len - h.repaired_tail ..]) |m| try sess.append(.{ .message = m });
-    try sess.sync();
-}
-
-/// Sets `updated_ms` and `model`, and the title if the session has none yet.
-fn updateMeta(gpa: std.mem.Allocator, io: std.Io, sess: *session.Session, root: []const u8, model: []const u8, prompt: []const u8) !void {
-    var arena = std.heap.ArenaAllocator.init(gpa);
-    defer arena.deinit();
-    const ar = arena.allocator();
-    const now = std.Io.Timestamp.now(io, .real).toMilliseconds();
-    var meta: session.Meta = readMeta(ar, io, sess) orelse .{ .id = sess.id, .project_root = root, .created_ms = now, .updated_ms = now };
-    meta.updated_ms = now;
-    meta.model = model;
-    var title_buf: [title_chars * 4]u8 = undefined;
-    if (meta.title.len == 0) meta.title = makeTitle(&title_buf, prompt);
-    try sess.writeMeta(meta);
-}
-
-/// The session's `meta.json`, or null if it is missing or unreadable. Lives in `ar`.
-fn readMeta(ar: std.mem.Allocator, io: std.Io, sess: *session.Session) ?session.Meta {
-    const path = std.fs.path.join(ar, &.{ sess.dir_path, "meta.json" }) catch return null;
-    const text = std.Io.Dir.cwd().readFileAlloc(io, path, ar, .limited(1 << 20)) catch return null;
-    return std.json.parseFromSliceLeaky(session.Meta, ar, text, .{ .ignore_unknown_fields = true }) catch null;
-}
-
-/// The first `title_chars` characters of `prompt` on one line, as valid UTF-8:
-/// whitespace and control bytes become spaces, invalid bytes '?'.
-pub fn makeTitle(buf: *[title_chars * 4]u8, prompt: []const u8) []const u8 {
-    const p = std.mem.trim(u8, prompt, " \t\r\n");
-    var n: usize = 0;
-    var chars: usize = 0;
-    var i: usize = 0;
-    while (i < p.len and chars < title_chars) : (chars += 1) {
-        const len = std.unicode.utf8ByteSequenceLength(p[i]) catch 0;
-        if (len == 0 or i + len > p.len or !std.unicode.utf8ValidateSlice(p[i .. i + len])) {
-            buf[n] = '?';
-            n += 1;
-            i += 1;
-            continue;
-        }
-        if (len == 1) {
-            const c = p[i];
-            buf[n] = if (c < 0x20 or c == 0x7f) ' ' else c;
-        } else if (len == 2 and p[i] == 0xC2 and p[i + 1] <= 0x9f) {
-            buf[n] = ' '; // C1 control
-            n += 1;
-            i += 2;
-            continue;
-        } else @memcpy(buf[n..][0..len], p[i .. i + len]);
-        n += len;
-        i += len;
-    }
-    return buf[0..n];
-}
-
 /// The `agent.Surface` for one `cx ask` run.
 const Ui = union(enum) {
@@ -525,14 +416,4 @@ test "buildPrompt appends trimmed stdin on a new line and ignores blank stdin" {
 }
 
-test "makeTitle keeps 60 characters on one line as valid UTF-8" {
-    var buf: [title_chars * 4]u8 = undefined;
-    try std.testing.expectEqualStrings("fix the bug in x", makeTitle(&buf, "  fix the\nbug\tin x\n"));
-    const long = shared.text.repeat("é", 70);
-    const t = makeTitle(&buf, long);
-    try std.testing.expectEqual(@as(usize, 120), t.len);
-    try std.testing.expect(std.unicode.utf8ValidateSlice(t));
-    try std.testing.expectEqualStrings("a?b c ", makeTitle(&buf, "a\xffb\xc2\x9bc\x1b"));
-}
-
 test "SIGINT, SIGTERM and SIGHUP set the cancel flag once installed, and restore puts the old handlers back" {
     var before: [cancel_signals.len]std.posix.Sigaction = undefined;
diff --git a/src/cli/ask_test.zig b/src/cli/ask_test.zig
index f3612ae..16eaab0 100644
--- a/src/cli/ask_test.zig
+++ b/src/cli/ask_test.zig
@@ -4,4 +4,5 @@ const std = @import("std");
 const ask = @import("ask_cmd.zig");
 const session = @import("../session/session.zig");
+const runtime = @import("../runtime/runtime.zig");
 const shared = @import("../shared/shared.zig");
 
@@ -171,5 +172,5 @@ test "ask: usage, missing model, -c without a session, bad config, unknown provi
     const c = try h.ask_(&.{ "-c", "--model", "fake/m", "hi" }, null);
     try std.testing.expectEqual(@as(u8, 1), c.code);
-    try std.testing.expectEqualStrings("cx: " ++ ask.no_session_text ++ "\n", c.err);
+    try std.testing.expectEqualStrings("cx: " ++ runtime.conversation.no_session_text ++ "\n", c.err);
 
     const r = try h.ask_(&.{ "-r", "../../etc", "--model", "fake/m", "hi" }, null);
```

- [ ] **Step 8: Run everything, then commit**

Run: `task ci`
Expected: PASS; no test of `ask_test.zig` or `tests/e2e` needed another expectation.

```bash
git add src && git commit -m "feat(runtime): conversations and their cost, shared by cx ask and the UI"
```

### Task 4: Safe text, width, styles and wrapping

**Implements:** R5–R7 in part (R6: rows never wider than the terminal), R8, R9, R30 in part

**Files:**
- Create: `src/shared/sanitize.zig`, `src/ui/width_data.zig`, `src/ui/width.zig`, `src/ui/style.zig`, `src/ui/wrap.zig`, `src/ui/ui.zig`, `tests/fuzz/corpus/sanitize_terminal/nested.txt`
- Modify: `src/shared/shared.zig`, `src/all_tests.zig`, `src/fuzz_targets.zig`, `tests/fuzz/targets.json`, `THIRD_PARTY_NOTICES.md` (table)

**Interfaces:**
- Consumes: nothing from earlier tasks.
- Produces:
  - `shared.sanitize.Stream{}` with `feed(gpa, out: *std.ArrayList(u8), bytes) !void`, `finish(gpa, out) !void`; `strip(gpa, bytes) ![]u8`; `visible(gpa, bytes) ![]u8`
  - `width.unitAt(text, index) Unit{ len: usize, cols: u2 }`, `width.unitBefore(text, index) usize`, `width.columns(text) usize`, `width.prefix(text, max) []const u8`
  - `style.Color` (`default, red, green, yellow, blue, magenta, cyan, gray`), `style.Style{ fg, bold, dim, italic, underline, strike }` with `eql` and `with`, `style.Span{ text, style }`, `style.writeSpans(w, spans, color: bool) !void`
  - `wrap.wrap(arena, spans, Options{ width, first, rest, mode: .words|.exact }) ![]const Row{ spans, cols }`; `wrap.expandTabs(arena, text) ![]const u8` for one line

Everything in `src/ui/` below the app takes text that went through `sanitize`.

- [ ] **Step 1: Create `src/shared/sanitize.zig`, with its tests**

```zig
//! Makes text from models, tools, files and the user safe to write to a terminal.
//!
//! `Stream` takes text in pieces of any size and gives the same output for any split. Escape
//! sequences go as a whole, so does every other control character but line break and tab, and
//! so do the characters that reorder text (U+202A–U+202E, U+2066–U+2069). Invalid UTF-8
//! becomes U+FFFD. A sequence that does not end hides at most `max_sequence_bytes`, and never
//! anything after the next line break.
//!
//! `visible` shows controls instead of removing them, for text that the user approves.
const std = @import("std");

pub const max_sequence_bytes = 4096;

pub const Stream = struct {
    state: State = .ground,
    /// Bytes hidden by the sequence being skipped.
    hidden: usize = 0,
    /// The start of a character that the next piece completes.
    part: [4]u8 = undefined,
    part_len: u3 = 0,

    /// `string`: OSC, DCS, APC, PM or SOS, up to BEL or ST.
    const State = enum { ground, escape, escape_more, csi, string, string_escape };

    /// Appends the safe form of `bytes` to `out`.
    pub fn feed(self: *Stream, gpa: std.mem.Allocator, out: *std.ArrayList(u8), bytes: []const u8) !void {
        var i: usize = 0;
        while (i < bytes.len) {
            if (self.part_len == 0 and self.state == .ground) {
                // Plain ASCII in one go.
                const start = i;
                while (i < bytes.len and bytes[i] >= 0x20 and bytes[i] < 0x7f) i += 1;
                try out.appendSlice(gpa, bytes[start..i]);
                if (i == bytes.len) return;
            }
            const b = bytes[i];
            if (self.part_len > 0) {
                const need = std.unicode.utf8ByteSequenceLength(self.part[0]) catch unreachable;
                if (b & 0xc0 != 0x80) {
                    // Cut short: one U+FFFD, and `b` is looked at again.
                    self.part_len = 0;
                    try self.take(gpa, out, 0xfffd, 1);
                    continue;
                }
                self.part[self.part_len] = b;
                self.part_len += 1;
                i += 1;
                if (self.part_len < need) continue;
                self.part_len = 0;
                try self.take(gpa, out, std.unicode.utf8Decode(self.part[0..need]) catch 0xfffd, need);
                continue;
            }
            i += 1;
            const len = std.unicode.utf8ByteSequenceLength(b) catch {
                try self.take(gpa, out, 0xfffd, 1);
                continue;
            };
            if (len == 1) {
                try self.take(gpa, out, b, 1);
            } else {
                self.part[0] = b;
                self.part_len = 1;
            }
        }
    }

    /// The end of the text: a character that was cut off becomes U+FFFD.
    pub fn finish(self: *Stream, gpa: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        if (self.part_len > 0) {
            self.part_len = 0;
            try self.take(gpa, out, 0xfffd, 1);
        }
        self.* = .{};
    }

    fn take(self: *Stream, gpa: std.mem.Allocator, out: *std.ArrayList(u8), cp: u21, len: usize) !void {
        if (self.state != .ground) {
            self.hidden += len;
            if (cp == '\n' or self.hidden > max_sequence_bytes) self.state = .ground;
        }
        switch (self.state) {
            .ground => {},
            .escape, .escape_more => {
                if (cp == 0x1b) return self.enter(.escape);
                if (self.state == .escape) switch (cp) {
                    '[' => return self.go(.csi),
                    ']', 'P', 'X', '^', '_' => return self.go(.string),
                    else => {},
                };
                if (cp >= 0x20 and cp <= 0x2f) return self.go(.escape_more);
                self.state = .ground;
                if (cp > 0x2f and cp < 0x7f) return;
                // Not part of a sequence: judged like any other character.
            },
            .csi => {
                if (cp == 0x1b) return self.enter(.escape);
                if (cp >= 0x20 and cp <= 0x3f) return;
                self.state = .ground;
                if (cp >= 0x40 and cp < 0x7f) return;
            },
            .string => switch (cp) {
                0x07, 0x18, 0x1a, 0x9c => return self.go(.ground),
                0x1b => return self.go(.string_escape),
                else => return,
            },
            .string_escape => {
                if (cp == '\\') return self.go(.ground);
                // Any other sequence ends the string and starts here.
                self.state = .escape;
                return self.take(gpa, out, cp, 0);
            },
        }
        switch (cp) {
            0x1b => return self.enter(.escape),
            0x9b => return self.enter(.csi),
            0x90, 0x98, 0x9d, 0x9e, 0x9f => return self.enter(.string),
            else => {},
        }
        if (isRemoved(cp)) return;
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &buf) catch unreachable;
        try out.appendSlice(gpa, buf[0..n]);
    }

    fn enter(self: *Stream, state: State) void {
        self.state = state;
        self.hidden = 1;
    }
    fn go(self: *Stream, state: State) void {
        self.state = state;
    }
};

fn isControl(cp: u21) bool {
    return cp < 0x20 or (cp >= 0x7f and cp < 0xa0);
}
fn isReordering(cp: u21) bool {
    return (cp >= 0x202a and cp <= 0x202e) or (cp >= 0x2066 and cp <= 0x2069);
}
fn isRemoved(cp: u21) bool {
    return (isControl(cp) and cp != '\n' and cp != '\t') or isReordering(cp);
}

/// The safe form of a whole text. Caller owns it.
pub fn strip(gpa: std.mem.Allocator, bytes: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var s: Stream = .{};
    try s.feed(gpa, &out, bytes);
    try s.finish(gpa, &out);
    return out.toOwnedSlice(gpa);
}

/// `bytes` with control and reordering characters written out (`\x1b`, `\u{202e}`), and bytes
/// that are not UTF-8 as `\xff`. Line breaks and tabs stay: cx lays them out itself, and code
/// is full of them. Nothing is left out. Caller owns it.
pub fn visible(gpa: std.mem.Allocator, bytes: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const w = &out.writer;
    var i: usize = 0;
    while (i < bytes.len) {
        const n = std.unicode.utf8ByteSequenceLength(bytes[i]) catch 0;
        const cp: ?u21 = if (n == 0 or i + n > bytes.len) null else std.unicode.utf8Decode(bytes[i..][0..n]) catch null;
        if (cp) |c| {
            if (!isRemoved(c)) w.writeAll(bytes[i..][0..n]) catch return error.OutOfMemory else if (c < 0x80) w.print("\\x{x:0>2}", .{c}) catch return error.OutOfMemory else w.print("\\u{{{x}}}", .{c}) catch return error.OutOfMemory;
            i += n;
        } else {
            w.print("\\x{x:0>2}", .{bytes[i]}) catch return error.OutOfMemory;
            i += 1;
        }
    }
    return out.toOwnedSlice();
}

// ---------------------------------------------------------------- tests

fn expectStripped(want: []const u8, in: []const u8) !void {
    const gpa = std.testing.allocator;
    const whole = try strip(gpa, in);
    defer gpa.free(whole);
    try std.testing.expectEqualStrings(want, whole);
    for (0..in.len + 1) |cut| {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        var s: Stream = .{};
        try s.feed(gpa, &out, in[0..cut]);
        try s.feed(gpa, &out, in[cut..]);
        try s.finish(gpa, &out);
        try std.testing.expectEqualStrings(want, out.items);
    }
}

test "R8: sequences and controls go, text stays, for every split" {
    const cases = [_][2][]const u8{
        .{ "plain\ttext\n", "plain\ttext\n" },
        .{ "a red b", "a \x1b[1;31mred\x1b[0m b" },
        .{ "ab", "a\x1b]52;c;AAAA\x07b" },
        .{ "ab", "a\x1b]8;;http://x\x1b\\b" },
        .{ "ab", "a\x1bP+q544e\x1b\\b" },
        .{ "ab", "a\x1b[2J\x1b(Bb" },
        .{ "ab", "a\u{9b}31mb" },
        .{ "ab", "a\u{9d}0;title\u{9c}b" },
        .{ "a\nb", "a\r\nb" },
        .{ "ab", "a\x00\x08\x7f\u{85}b" },
        .{ "ab", "a\u{202e}\u{2066}b" },
        .{ "a\u{fffd}b", "a\xffb" },
        .{ "a\u{fffd}b", "a\xe6\x97b" },
        .{ "日本", "日本" },
        .{ "a\u{fffd}", "a\xe6\x97" },
        // Not finished: hidden to the end of the line only.
        .{ "a\nb", "a\x1b]0;never ends\nb" },
        .{ "a\nb", "a\x1b[31\nb" },
        .{ "a", "a\x1b" },
        .{ "日", "\x1b[3日" },
        // A string cut off by another sequence.
        .{ "x", "\x1b]0;t\x1b[31mx" },
    };
    for (cases) |c| try expectStripped(c[0], c[1]);
}

test "R8: an unfinished sequence hides at most 4,096 bytes" {
    const gpa = std.testing.allocator;
    const in = "\x1b]" ++ @as([max_sequence_bytes]u8, @splat('x')) ++ "seen";
    const out = try strip(gpa, in);
    defer gpa.free(out);
    try std.testing.expect(std.mem.endsWith(u8, out, "seen"));
    try std.testing.expect(in.len - out.len <= max_sequence_bytes + 1);
}

test "R14: visible writes controls out and keeps everything else" {
    const gpa = std.testing.allocator;
    const out = try visible(gpa, "rm \x1b[8m-rf\x7f\t\u{202e}日\xff\u{9b}\nend");
    defer gpa.free(out);
    try std.testing.expectEqualStrings("rm \\x1b[8m-rf\\x7f\t\\u{202e}日\\xff\\u{9b}\nend", out);
}

test "fuzz: sanitize_terminal" {
    const Probe = struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var buf: [2048]u8 = undefined;
            const in = buf[0..smith.slice(&buf)];
            const gpa = std.testing.allocator;
            const whole = try strip(gpa, in);
            defer gpa.free(whole);
            var it = (try std.unicode.Utf8View.init(whole)).iterator();
            while (it.nextCodepoint()) |cp| if (isRemoved(cp)) return error.ControlCharacterLeft;
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(gpa);
            var s: Stream = .{};
            for (in) |*b| try s.feed(gpa, &out, b[0..1]);
            try s.finish(gpa, &out);
            try std.testing.expectEqualStrings(whole, out.items);
            const shown = try visible(gpa, in);
            defer gpa.free(shown);
            for (shown) |b| if (b < 0x20 and b != '\n' and b != '\t') return error.ControlCharacterLeft;
        }
    };
    try std.testing.fuzz({}, Probe.run, .{ .corpus = &(@import("fuzz_seed").slices(.{
        "a\x1b[1;31mred\x1b[0m", "\x1b]52;c;AAAA\x07x", "\x1bP1\x1b\\\u{9b}2J", "\xe6\x97\n\x1b]never",
    }) ++ @import("fuzz_corpus").sanitize_terminal.*) });
}
```

- [ ] **Step 2: Create the width tables.** `src/ui/width_data.zig` is data; copy it exactly.

```zig
// Ported from vercel-labs/fx src/core/shared/unicode_display_data.zig (Apache-2.0).
//! Unicode 17.0 ranges for `width.zig`, made from EastAsianWidth.txt, emoji-data.txt and
//! emoji-variation-sequences.txt (https://www.unicode.org/Public/17.0.0/ucd/). Unicode data is
//! used under https://www.unicode.org/license.txt. Sorted, not overlapping.

pub const Range = struct { u21, u21 };

// zig fmt: off
/// Two columns: East Asian wide and fullwidth, and emoji shown as emoji by default.
pub const wide = [_]Range{
    .{ 0x1100, 0x115f }, .{ 0x231a, 0x231b }, .{ 0x2329, 0x232a }, .{ 0x23e9, 0x23ec },
    .{ 0x23f0, 0x23f0 }, .{ 0x23f3, 0x23f3 }, .{ 0x25fd, 0x25fe }, .{ 0x2614, 0x2615 },
    .{ 0x2630, 0x2637 }, .{ 0x2648, 0x2653 }, .{ 0x267f, 0x267f }, .{ 0x268a, 0x268f },
    .{ 0x2693, 0x2693 }, .{ 0x26a1, 0x26a1 }, .{ 0x26aa, 0x26ab }, .{ 0x26bd, 0x26be },
    .{ 0x26c4, 0x26c5 }, .{ 0x26ce, 0x26ce }, .{ 0x26d4, 0x26d4 }, .{ 0x26ea, 0x26ea },
    .{ 0x26f2, 0x26f3 }, .{ 0x26f5, 0x26f5 }, .{ 0x26fa, 0x26fa }, .{ 0x26fd, 0x26fd },
    .{ 0x2705, 0x2705 }, .{ 0x270a, 0x270b }, .{ 0x2728, 0x2728 }, .{ 0x274c, 0x274c },
    .{ 0x274e, 0x274e }, .{ 0x2753, 0x2755 }, .{ 0x2757, 0x2757 }, .{ 0x2795, 0x2797 },
    .{ 0x27b0, 0x27b0 }, .{ 0x27bf, 0x27bf }, .{ 0x2b1b, 0x2b1c }, .{ 0x2b50, 0x2b50 },
    .{ 0x2b55, 0x2b55 }, .{ 0x2e80, 0x2e99 }, .{ 0x2e9b, 0x2ef3 }, .{ 0x2f00, 0x2fd5 },
    .{ 0x2ff0, 0x303e }, .{ 0x3041, 0x3096 }, .{ 0x3099, 0x30ff }, .{ 0x3105, 0x312f },
    .{ 0x3131, 0x318e }, .{ 0x3190, 0x31e5 }, .{ 0x31ef, 0x321e }, .{ 0x3220, 0x3247 },
    .{ 0x3250, 0xa48c }, .{ 0xa490, 0xa4c6 }, .{ 0xa960, 0xa97c }, .{ 0xac00, 0xd7a3 },
    .{ 0xf900, 0xfaff }, .{ 0xfe10, 0xfe19 }, .{ 0xfe30, 0xfe52 }, .{ 0xfe54, 0xfe66 },
    .{ 0xfe68, 0xfe6b }, .{ 0xff01, 0xff60 }, .{ 0xffe0, 0xffe6 }, .{ 0x16fe0, 0x16fe4 },
    .{ 0x16ff0, 0x16ff6 }, .{ 0x17000, 0x18cd5 }, .{ 0x18cff, 0x18d1e }, .{ 0x18d80, 0x18df2 },
    .{ 0x1aff0, 0x1aff3 }, .{ 0x1aff5, 0x1affb }, .{ 0x1affd, 0x1affe }, .{ 0x1b000, 0x1b122 },
    .{ 0x1b132, 0x1b132 }, .{ 0x1b150, 0x1b152 }, .{ 0x1b155, 0x1b155 }, .{ 0x1b164, 0x1b167 },
    .{ 0x1b170, 0x1b2fb }, .{ 0x1d300, 0x1d356 }, .{ 0x1d360, 0x1d376 }, .{ 0x1f004, 0x1f004 },
    .{ 0x1f0cf, 0x1f0cf }, .{ 0x1f18e, 0x1f18e }, .{ 0x1f191, 0x1f19a }, .{ 0x1f1e6, 0x1f202 },
    .{ 0x1f210, 0x1f23b }, .{ 0x1f240, 0x1f248 }, .{ 0x1f250, 0x1f251 }, .{ 0x1f260, 0x1f265 },
    .{ 0x1f300, 0x1f320 }, .{ 0x1f32d, 0x1f335 }, .{ 0x1f337, 0x1f37c }, .{ 0x1f37e, 0x1f393 },
    .{ 0x1f3a0, 0x1f3ca }, .{ 0x1f3cf, 0x1f3d3 }, .{ 0x1f3e0, 0x1f3f0 }, .{ 0x1f3f4, 0x1f3f4 },
    .{ 0x1f3f8, 0x1f43e }, .{ 0x1f440, 0x1f440 }, .{ 0x1f442, 0x1f4fc }, .{ 0x1f4ff, 0x1f53d },
    .{ 0x1f54b, 0x1f54e }, .{ 0x1f550, 0x1f567 }, .{ 0x1f57a, 0x1f57a }, .{ 0x1f595, 0x1f596 },
    .{ 0x1f5a4, 0x1f5a4 }, .{ 0x1f5fb, 0x1f64f }, .{ 0x1f680, 0x1f6c5 }, .{ 0x1f6cc, 0x1f6cc },
    .{ 0x1f6d0, 0x1f6d2 }, .{ 0x1f6d5, 0x1f6d8 }, .{ 0x1f6dc, 0x1f6df }, .{ 0x1f6eb, 0x1f6ec },
    .{ 0x1f6f4, 0x1f6fc }, .{ 0x1f7e0, 0x1f7eb }, .{ 0x1f7f0, 0x1f7f0 }, .{ 0x1f90c, 0x1f93a },
    .{ 0x1f93c, 0x1f945 }, .{ 0x1f947, 0x1f9ff }, .{ 0x1fa70, 0x1fa7c }, .{ 0x1fa80, 0x1fa8a },
    .{ 0x1fa8e, 0x1fac6 }, .{ 0x1fac8, 0x1fac8 }, .{ 0x1facd, 0x1fadc }, .{ 0x1fadf, 0x1faea },
    .{ 0x1faef, 0x1faf8 }, .{ 0x20000, 0x2fffd }, .{ 0x30000, 0x3fffd },
};

/// One column as text, two when followed by U+FE0F.
pub const variation_bases = [_]Range{
    .{ 0x23, 0x23 }, .{ 0x2a, 0x2a }, .{ 0x30, 0x39 }, .{ 0xa9, 0xa9 },
    .{ 0xae, 0xae }, .{ 0x203c, 0x203c }, .{ 0x2049, 0x2049 }, .{ 0x2122, 0x2122 },
    .{ 0x2139, 0x2139 }, .{ 0x2194, 0x2199 }, .{ 0x21a9, 0x21aa }, .{ 0x231a, 0x231b },
    .{ 0x2328, 0x2328 }, .{ 0x23cf, 0x23cf }, .{ 0x23e9, 0x23f3 }, .{ 0x23f8, 0x23fa },
    .{ 0x24c2, 0x24c2 }, .{ 0x25aa, 0x25ab }, .{ 0x25b6, 0x25b6 }, .{ 0x25c0, 0x25c0 },
    .{ 0x25fb, 0x25fe }, .{ 0x2600, 0x2604 }, .{ 0x260e, 0x260e }, .{ 0x2611, 0x2611 },
    .{ 0x2614, 0x2615 }, .{ 0x2618, 0x2618 }, .{ 0x261d, 0x261d }, .{ 0x2620, 0x2620 },
    .{ 0x2622, 0x2623 }, .{ 0x2626, 0x2626 }, .{ 0x262a, 0x262a }, .{ 0x262e, 0x262f },
    .{ 0x2638, 0x263a }, .{ 0x2640, 0x2640 }, .{ 0x2642, 0x2642 }, .{ 0x2648, 0x2653 },
    .{ 0x265f, 0x2660 }, .{ 0x2663, 0x2663 }, .{ 0x2665, 0x2666 }, .{ 0x2668, 0x2668 },
    .{ 0x267b, 0x267b }, .{ 0x267e, 0x267f }, .{ 0x2692, 0x2697 }, .{ 0x2699, 0x2699 },
    .{ 0x269b, 0x269c }, .{ 0x26a0, 0x26a1 }, .{ 0x26a7, 0x26a7 }, .{ 0x26aa, 0x26ab },
    .{ 0x26b0, 0x26b1 }, .{ 0x26bd, 0x26be }, .{ 0x26c4, 0x26c5 }, .{ 0x26c8, 0x26c8 },
    .{ 0x26ce, 0x26cf }, .{ 0x26d1, 0x26d1 }, .{ 0x26d3, 0x26d4 }, .{ 0x26e9, 0x26ea },
    .{ 0x26f0, 0x26f5 }, .{ 0x26f7, 0x26fa }, .{ 0x26fd, 0x26fd }, .{ 0x2702, 0x2702 },
    .{ 0x2705, 0x2705 }, .{ 0x2708, 0x270d }, .{ 0x270f, 0x270f }, .{ 0x2712, 0x2712 },
    .{ 0x2714, 0x2714 }, .{ 0x2716, 0x2716 }, .{ 0x271d, 0x271d }, .{ 0x2721, 0x2721 },
    .{ 0x2728, 0x2728 }, .{ 0x2733, 0x2734 }, .{ 0x2744, 0x2744 }, .{ 0x2747, 0x2747 },
    .{ 0x274c, 0x274c }, .{ 0x274e, 0x274e }, .{ 0x2753, 0x2755 }, .{ 0x2757, 0x2757 },
    .{ 0x2763, 0x2764 }, .{ 0x2795, 0x2797 }, .{ 0x27a1, 0x27a1 }, .{ 0x27b0, 0x27b0 },
    .{ 0x27bf, 0x27bf }, .{ 0x2934, 0x2935 }, .{ 0x2b05, 0x2b07 }, .{ 0x2b1b, 0x2b1c },
    .{ 0x2b50, 0x2b50 }, .{ 0x2b55, 0x2b55 }, .{ 0x3030, 0x3030 }, .{ 0x303d, 0x303d },
    .{ 0x3297, 0x3297 }, .{ 0x3299, 0x3299 }, .{ 0x1f004, 0x1f004 }, .{ 0x1f170, 0x1f171 },
    .{ 0x1f17e, 0x1f17f }, .{ 0x1f202, 0x1f202 }, .{ 0x1f21a, 0x1f21a }, .{ 0x1f22f, 0x1f22f },
    .{ 0x1f237, 0x1f237 }, .{ 0x1f30d, 0x1f30f }, .{ 0x1f315, 0x1f315 }, .{ 0x1f31c, 0x1f31c },
    .{ 0x1f321, 0x1f321 }, .{ 0x1f324, 0x1f32c }, .{ 0x1f336, 0x1f336 }, .{ 0x1f378, 0x1f378 },
    .{ 0x1f37d, 0x1f37d }, .{ 0x1f393, 0x1f393 }, .{ 0x1f396, 0x1f397 }, .{ 0x1f399, 0x1f39b },
    .{ 0x1f39e, 0x1f39f }, .{ 0x1f3a7, 0x1f3a7 }, .{ 0x1f3ac, 0x1f3ae }, .{ 0x1f3c2, 0x1f3c2 },
    .{ 0x1f3c4, 0x1f3c4 }, .{ 0x1f3c6, 0x1f3c6 }, .{ 0x1f3ca, 0x1f3ce }, .{ 0x1f3d4, 0x1f3e0 },
    .{ 0x1f3ed, 0x1f3ed }, .{ 0x1f3f3, 0x1f3f3 }, .{ 0x1f3f5, 0x1f3f5 }, .{ 0x1f3f7, 0x1f3f7 },
    .{ 0x1f408, 0x1f408 }, .{ 0x1f415, 0x1f415 }, .{ 0x1f41f, 0x1f41f }, .{ 0x1f426, 0x1f426 },
    .{ 0x1f43f, 0x1f43f }, .{ 0x1f441, 0x1f442 }, .{ 0x1f446, 0x1f449 }, .{ 0x1f44d, 0x1f44e },
    .{ 0x1f453, 0x1f453 }, .{ 0x1f46a, 0x1f46a }, .{ 0x1f47d, 0x1f47d }, .{ 0x1f4a3, 0x1f4a3 },
    .{ 0x1f4b0, 0x1f4b0 }, .{ 0x1f4b3, 0x1f4b3 }, .{ 0x1f4bb, 0x1f4bb }, .{ 0x1f4bf, 0x1f4bf },
    .{ 0x1f4cb, 0x1f4cb }, .{ 0x1f4da, 0x1f4da }, .{ 0x1f4df, 0x1f4df }, .{ 0x1f4e4, 0x1f4e6 },
    .{ 0x1f4ea, 0x1f4ed }, .{ 0x1f4f7, 0x1f4f7 }, .{ 0x1f4f9, 0x1f4fb }, .{ 0x1f4fd, 0x1f4fd },
    .{ 0x1f508, 0x1f508 }, .{ 0x1f50d, 0x1f50d }, .{ 0x1f512, 0x1f513 }, .{ 0x1f549, 0x1f54a },
    .{ 0x1f550, 0x1f567 }, .{ 0x1f56f, 0x1f570 }, .{ 0x1f573, 0x1f579 }, .{ 0x1f587, 0x1f587 },
    .{ 0x1f58a, 0x1f58d }, .{ 0x1f590, 0x1f590 }, .{ 0x1f5a5, 0x1f5a5 }, .{ 0x1f5a8, 0x1f5a8 },
    .{ 0x1f5b1, 0x1f5b2 }, .{ 0x1f5bc, 0x1f5bc }, .{ 0x1f5c2, 0x1f5c4 }, .{ 0x1f5d1, 0x1f5d3 },
    .{ 0x1f5dc, 0x1f5de }, .{ 0x1f5e1, 0x1f5e1 }, .{ 0x1f5e3, 0x1f5e3 }, .{ 0x1f5e8, 0x1f5e8 },
    .{ 0x1f5ef, 0x1f5ef }, .{ 0x1f5f3, 0x1f5f3 }, .{ 0x1f5fa, 0x1f5fa }, .{ 0x1f610, 0x1f610 },
    .{ 0x1f687, 0x1f687 }, .{ 0x1f68d, 0x1f68d }, .{ 0x1f691, 0x1f691 }, .{ 0x1f694, 0x1f694 },
    .{ 0x1f698, 0x1f698 }, .{ 0x1f6ad, 0x1f6ad }, .{ 0x1f6b2, 0x1f6b2 }, .{ 0x1f6b9, 0x1f6ba },
    .{ 0x1f6bc, 0x1f6bc }, .{ 0x1f6cb, 0x1f6cb }, .{ 0x1f6cd, 0x1f6cf }, .{ 0x1f6e0, 0x1f6e5 },
    .{ 0x1f6e9, 0x1f6e9 }, .{ 0x1f6f0, 0x1f6f0 }, .{ 0x1f6f3, 0x1f6f3 },
};

/// No column of their own: marks (general categories Mn and Me, Unicode 15.1.0), format characters and
/// conjoining Hangul vowels and finals.
pub const zero = [_]Range{
    .{ 0x300, 0x36f }, .{ 0x483, 0x489 }, .{ 0x591, 0x5bd }, .{ 0x5bf, 0x5bf },
    .{ 0x5c1, 0x5c2 }, .{ 0x5c4, 0x5c5 }, .{ 0x5c7, 0x5c7 }, .{ 0x610, 0x61a },
    .{ 0x61c, 0x61c }, .{ 0x64b, 0x65f }, .{ 0x670, 0x670 }, .{ 0x6d6, 0x6dc },
    .{ 0x6df, 0x6e4 }, .{ 0x6e7, 0x6e8 }, .{ 0x6ea, 0x6ed }, .{ 0x711, 0x711 },
    .{ 0x730, 0x74a }, .{ 0x7a6, 0x7b0 }, .{ 0x7eb, 0x7f3 }, .{ 0x7fd, 0x7fd },
    .{ 0x816, 0x819 }, .{ 0x81b, 0x823 }, .{ 0x825, 0x827 }, .{ 0x829, 0x82d },
    .{ 0x859, 0x85b }, .{ 0x898, 0x89f }, .{ 0x8ca, 0x8e1 }, .{ 0x8e3, 0x902 },
    .{ 0x93a, 0x93a }, .{ 0x93c, 0x93c }, .{ 0x941, 0x948 }, .{ 0x94d, 0x94d },
    .{ 0x951, 0x957 }, .{ 0x962, 0x963 }, .{ 0x981, 0x981 }, .{ 0x9bc, 0x9bc },
    .{ 0x9c1, 0x9c4 }, .{ 0x9cd, 0x9cd }, .{ 0x9e2, 0x9e3 }, .{ 0x9fe, 0x9fe },
    .{ 0xa01, 0xa02 }, .{ 0xa3c, 0xa3c }, .{ 0xa41, 0xa42 }, .{ 0xa47, 0xa48 },
    .{ 0xa4b, 0xa4d }, .{ 0xa51, 0xa51 }, .{ 0xa70, 0xa71 }, .{ 0xa75, 0xa75 },
    .{ 0xa81, 0xa82 }, .{ 0xabc, 0xabc }, .{ 0xac1, 0xac5 }, .{ 0xac7, 0xac8 },
    .{ 0xacd, 0xacd }, .{ 0xae2, 0xae3 }, .{ 0xafa, 0xaff }, .{ 0xb01, 0xb01 },
    .{ 0xb3c, 0xb3c }, .{ 0xb3f, 0xb3f }, .{ 0xb41, 0xb44 }, .{ 0xb4d, 0xb4d },
    .{ 0xb55, 0xb56 }, .{ 0xb62, 0xb63 }, .{ 0xb82, 0xb82 }, .{ 0xbc0, 0xbc0 },
    .{ 0xbcd, 0xbcd }, .{ 0xc00, 0xc00 }, .{ 0xc04, 0xc04 }, .{ 0xc3c, 0xc3c },
    .{ 0xc3e, 0xc40 }, .{ 0xc46, 0xc48 }, .{ 0xc4a, 0xc4d }, .{ 0xc55, 0xc56 },
    .{ 0xc62, 0xc63 }, .{ 0xc81, 0xc81 }, .{ 0xcbc, 0xcbc }, .{ 0xcbf, 0xcbf },
    .{ 0xcc6, 0xcc6 }, .{ 0xccc, 0xccd }, .{ 0xce2, 0xce3 }, .{ 0xd00, 0xd01 },
    .{ 0xd3b, 0xd3c }, .{ 0xd41, 0xd44 }, .{ 0xd4d, 0xd4d }, .{ 0xd62, 0xd63 },
    .{ 0xd81, 0xd81 }, .{ 0xdca, 0xdca }, .{ 0xdd2, 0xdd4 }, .{ 0xdd6, 0xdd6 },
    .{ 0xe31, 0xe31 }, .{ 0xe34, 0xe3a }, .{ 0xe47, 0xe4e }, .{ 0xeb1, 0xeb1 },
    .{ 0xeb4, 0xebc }, .{ 0xec8, 0xece }, .{ 0xf18, 0xf19 }, .{ 0xf35, 0xf35 },
    .{ 0xf37, 0xf37 }, .{ 0xf39, 0xf39 }, .{ 0xf71, 0xf7e }, .{ 0xf80, 0xf84 },
    .{ 0xf86, 0xf87 }, .{ 0xf8d, 0xf97 }, .{ 0xf99, 0xfbc }, .{ 0xfc6, 0xfc6 },
    .{ 0x102d, 0x1030 }, .{ 0x1032, 0x1037 }, .{ 0x1039, 0x103a }, .{ 0x103d, 0x103e },
    .{ 0x1058, 0x1059 }, .{ 0x105e, 0x1060 }, .{ 0x1071, 0x1074 }, .{ 0x1082, 0x1082 },
    .{ 0x1085, 0x1086 }, .{ 0x108d, 0x108d }, .{ 0x109d, 0x109d }, .{ 0x1160, 0x11ff },
    .{ 0x135d, 0x135f }, .{ 0x1712, 0x1714 }, .{ 0x1732, 0x1733 }, .{ 0x1752, 0x1753 },
    .{ 0x1772, 0x1773 }, .{ 0x17b4, 0x17b5 }, .{ 0x17b7, 0x17bd }, .{ 0x17c6, 0x17c6 },
    .{ 0x17c9, 0x17d3 }, .{ 0x17dd, 0x17dd }, .{ 0x180b, 0x180f }, .{ 0x1885, 0x1886 },
    .{ 0x18a9, 0x18a9 }, .{ 0x1920, 0x1922 }, .{ 0x1927, 0x1928 }, .{ 0x1932, 0x1932 },
    .{ 0x1939, 0x193b }, .{ 0x1a17, 0x1a18 }, .{ 0x1a1b, 0x1a1b }, .{ 0x1a56, 0x1a56 },
    .{ 0x1a58, 0x1a5e }, .{ 0x1a60, 0x1a60 }, .{ 0x1a62, 0x1a62 }, .{ 0x1a65, 0x1a6c },
    .{ 0x1a73, 0x1a7c }, .{ 0x1a7f, 0x1a7f }, .{ 0x1ab0, 0x1ace }, .{ 0x1b00, 0x1b03 },
    .{ 0x1b34, 0x1b34 }, .{ 0x1b36, 0x1b3a }, .{ 0x1b3c, 0x1b3c }, .{ 0x1b42, 0x1b42 },
    .{ 0x1b6b, 0x1b73 }, .{ 0x1b80, 0x1b81 }, .{ 0x1ba2, 0x1ba5 }, .{ 0x1ba8, 0x1ba9 },
    .{ 0x1bab, 0x1bad }, .{ 0x1be6, 0x1be6 }, .{ 0x1be8, 0x1be9 }, .{ 0x1bed, 0x1bed },
    .{ 0x1bef, 0x1bf1 }, .{ 0x1c2c, 0x1c33 }, .{ 0x1c36, 0x1c37 }, .{ 0x1cd0, 0x1cd2 },
    .{ 0x1cd4, 0x1ce0 }, .{ 0x1ce2, 0x1ce8 }, .{ 0x1ced, 0x1ced }, .{ 0x1cf4, 0x1cf4 },
    .{ 0x1cf8, 0x1cf9 }, .{ 0x1dc0, 0x1dff }, .{ 0x200b, 0x200f }, .{ 0x202a, 0x202e },
    .{ 0x2060, 0x2064 }, .{ 0x2066, 0x206f }, .{ 0x20d0, 0x20f0 }, .{ 0x2cef, 0x2cf1 },
    .{ 0x2d7f, 0x2d7f }, .{ 0x2de0, 0x2dff }, .{ 0x302a, 0x302d }, .{ 0x3099, 0x309a },
    .{ 0xa66f, 0xa672 }, .{ 0xa674, 0xa67d }, .{ 0xa69e, 0xa69f }, .{ 0xa6f0, 0xa6f1 },
    .{ 0xa802, 0xa802 }, .{ 0xa806, 0xa806 }, .{ 0xa80b, 0xa80b }, .{ 0xa825, 0xa826 },
    .{ 0xa82c, 0xa82c }, .{ 0xa8c4, 0xa8c5 }, .{ 0xa8e0, 0xa8f1 }, .{ 0xa8ff, 0xa8ff },
    .{ 0xa926, 0xa92d }, .{ 0xa947, 0xa951 }, .{ 0xa980, 0xa982 }, .{ 0xa9b3, 0xa9b3 },
    .{ 0xa9b6, 0xa9b9 }, .{ 0xa9bc, 0xa9bd }, .{ 0xa9e5, 0xa9e5 }, .{ 0xaa29, 0xaa2e },
    .{ 0xaa31, 0xaa32 }, .{ 0xaa35, 0xaa36 }, .{ 0xaa43, 0xaa43 }, .{ 0xaa4c, 0xaa4c },
    .{ 0xaa7c, 0xaa7c }, .{ 0xaab0, 0xaab0 }, .{ 0xaab2, 0xaab4 }, .{ 0xaab7, 0xaab8 },
    .{ 0xaabe, 0xaabf }, .{ 0xaac1, 0xaac1 }, .{ 0xaaec, 0xaaed }, .{ 0xaaf6, 0xaaf6 },
    .{ 0xabe5, 0xabe5 }, .{ 0xabe8, 0xabe8 }, .{ 0xabed, 0xabed }, .{ 0xd7b0, 0xd7fb },
    .{ 0xfb1e, 0xfb1e }, .{ 0xfe00, 0xfe0f }, .{ 0xfe20, 0xfe2f }, .{ 0xfeff, 0xfeff },
    .{ 0xfff9, 0xfffb }, .{ 0x101fd, 0x101fd }, .{ 0x102e0, 0x102e0 }, .{ 0x10376, 0x1037a },
    .{ 0x10a01, 0x10a03 }, .{ 0x10a05, 0x10a06 }, .{ 0x10a0c, 0x10a0f }, .{ 0x10a38, 0x10a3a },
    .{ 0x10a3f, 0x10a3f }, .{ 0x10ae5, 0x10ae6 }, .{ 0x10d24, 0x10d27 }, .{ 0x10eab, 0x10eac },
    .{ 0x10efd, 0x10eff }, .{ 0x10f46, 0x10f50 }, .{ 0x10f82, 0x10f85 }, .{ 0x11001, 0x11001 },
    .{ 0x11038, 0x11046 }, .{ 0x11070, 0x11070 }, .{ 0x11073, 0x11074 }, .{ 0x1107f, 0x11081 },
    .{ 0x110b3, 0x110b6 }, .{ 0x110b9, 0x110ba }, .{ 0x110c2, 0x110c2 }, .{ 0x11100, 0x11102 },
    .{ 0x11127, 0x1112b }, .{ 0x1112d, 0x11134 }, .{ 0x11173, 0x11173 }, .{ 0x11180, 0x11181 },
    .{ 0x111b6, 0x111be }, .{ 0x111c9, 0x111cc }, .{ 0x111cf, 0x111cf }, .{ 0x1122f, 0x11231 },
    .{ 0x11234, 0x11234 }, .{ 0x11236, 0x11237 }, .{ 0x1123e, 0x1123e }, .{ 0x11241, 0x11241 },
    .{ 0x112df, 0x112df }, .{ 0x112e3, 0x112ea }, .{ 0x11300, 0x11301 }, .{ 0x1133b, 0x1133c },
    .{ 0x11340, 0x11340 }, .{ 0x11366, 0x1136c }, .{ 0x11370, 0x11374 }, .{ 0x11438, 0x1143f },
    .{ 0x11442, 0x11444 }, .{ 0x11446, 0x11446 }, .{ 0x1145e, 0x1145e }, .{ 0x114b3, 0x114b8 },
    .{ 0x114ba, 0x114ba }, .{ 0x114bf, 0x114c0 }, .{ 0x114c2, 0x114c3 }, .{ 0x115b2, 0x115b5 },
    .{ 0x115bc, 0x115bd }, .{ 0x115bf, 0x115c0 }, .{ 0x115dc, 0x115dd }, .{ 0x11633, 0x1163a },
    .{ 0x1163d, 0x1163d }, .{ 0x1163f, 0x11640 }, .{ 0x116ab, 0x116ab }, .{ 0x116ad, 0x116ad },
    .{ 0x116b0, 0x116b5 }, .{ 0x116b7, 0x116b7 }, .{ 0x1171d, 0x1171f }, .{ 0x11722, 0x11725 },
    .{ 0x11727, 0x1172b }, .{ 0x1182f, 0x11837 }, .{ 0x11839, 0x1183a }, .{ 0x1193b, 0x1193c },
    .{ 0x1193e, 0x1193e }, .{ 0x11943, 0x11943 }, .{ 0x119d4, 0x119d7 }, .{ 0x119da, 0x119db },
    .{ 0x119e0, 0x119e0 }, .{ 0x11a01, 0x11a0a }, .{ 0x11a33, 0x11a38 }, .{ 0x11a3b, 0x11a3e },
    .{ 0x11a47, 0x11a47 }, .{ 0x11a51, 0x11a56 }, .{ 0x11a59, 0x11a5b }, .{ 0x11a8a, 0x11a96 },
    .{ 0x11a98, 0x11a99 }, .{ 0x11c30, 0x11c36 }, .{ 0x11c38, 0x11c3d }, .{ 0x11c3f, 0x11c3f },
    .{ 0x11c92, 0x11ca7 }, .{ 0x11caa, 0x11cb0 }, .{ 0x11cb2, 0x11cb3 }, .{ 0x11cb5, 0x11cb6 },
    .{ 0x11d31, 0x11d36 }, .{ 0x11d3a, 0x11d3a }, .{ 0x11d3c, 0x11d3d }, .{ 0x11d3f, 0x11d45 },
    .{ 0x11d47, 0x11d47 }, .{ 0x11d90, 0x11d91 }, .{ 0x11d95, 0x11d95 }, .{ 0x11d97, 0x11d97 },
    .{ 0x11ef3, 0x11ef4 }, .{ 0x11f00, 0x11f01 }, .{ 0x11f36, 0x11f3a }, .{ 0x11f40, 0x11f40 },
    .{ 0x11f42, 0x11f42 }, .{ 0x13430, 0x13440 }, .{ 0x13447, 0x13455 }, .{ 0x16af0, 0x16af4 },
    .{ 0x16b30, 0x16b36 }, .{ 0x16f4f, 0x16f4f }, .{ 0x16f8f, 0x16f92 }, .{ 0x16fe4, 0x16fe4 },
    .{ 0x1bc9d, 0x1bc9e }, .{ 0x1bca0, 0x1bca3 }, .{ 0x1cf00, 0x1cf2d }, .{ 0x1cf30, 0x1cf46 },
    .{ 0x1d167, 0x1d169 }, .{ 0x1d173, 0x1d182 }, .{ 0x1d185, 0x1d18b }, .{ 0x1d1aa, 0x1d1ad },
    .{ 0x1d242, 0x1d244 }, .{ 0x1da00, 0x1da36 }, .{ 0x1da3b, 0x1da6c }, .{ 0x1da75, 0x1da75 },
    .{ 0x1da84, 0x1da84 }, .{ 0x1da9b, 0x1da9f }, .{ 0x1daa1, 0x1daaf }, .{ 0x1e000, 0x1e006 },
    .{ 0x1e008, 0x1e018 }, .{ 0x1e01b, 0x1e021 }, .{ 0x1e023, 0x1e024 }, .{ 0x1e026, 0x1e02a },
    .{ 0x1e08f, 0x1e08f }, .{ 0x1e130, 0x1e136 }, .{ 0x1e2ae, 0x1e2ae }, .{ 0x1e2ec, 0x1e2ef },
    .{ 0x1e4ec, 0x1e4ef }, .{ 0x1e8d0, 0x1e8d6 }, .{ 0x1e944, 0x1e94a }, .{ 0xe0001, 0xe0001 },
    .{ 0xe0020, 0xe007f }, .{ 0xe0100, 0xe01ef },
};
```

- [ ] **Step 3: Create `src/ui/width.zig`, with its tests**

```zig
//! Display width and the units a cursor moves over. A unit is one shown character: a base with
//! its marks, an emoji with modifier or joined emoji, or a pair of regional indicators (flag).
//! Expects the output of `shared.sanitize`: valid UTF-8 without control characters. Anything
//! else still gives a unit of at least one byte, so loops over text always end.
const std = @import("std");
const data = @import("width_data.zig");

pub const Unit = struct {
    /// Bytes; 0 only at the end of the text.
    len: usize,
    /// Columns: 0, 1 or 2.
    cols: u2,
};

pub fn unitAt(text: []const u8, index: usize) Unit {
    if (index >= text.len) return .{ .len = 0, .cols = 0 };
    const first = decode(text, index);
    var end = index + first.len;
    var cols: u2 = columnsOf(first.cp);
    // The most common case, and it cannot be the base of anything but marks.
    if (first.cp < 0x80 and (end >= text.len or text[end] < 0x80)) return .{ .len = 1, .cols = cols };
    if (isRegional(first.cp)) {
        const next = decode(text, end);
        if (next.len > 0 and isRegional(next.cp)) end += next.len;
        cols = 2;
    }
    var joined = false;
    while (end < text.len) {
        const next = decode(text, end);
        if (next.cp == 0xfe0f) {
            if (inRanges(first.cp, &data.variation_bases)) cols = 2;
        } else if (next.cp == 0x20e3) {
            cols = if (isKeycapBase(first.cp)) 2 else cols;
        } else if (next.cp >= 0x1f3fb and next.cp <= 0x1f3ff) {
            if (cols != 2) break; // a modifier alone is an emoji of its own
        } else if (joined) {
            if (!isEmojiLike(next.cp)) break;
            cols = 2;
        } else if (!inRanges(next.cp, &data.zero)) break;
        joined = next.cp == 0x200d and isEmojiLike(first.cp);
        end += next.len;
    }
    return .{ .len = end - index, .cols = cols };
}

/// Where the unit that ends at `index` starts. Walks from the start of the line, because what
/// belongs together is only known from the left.
pub fn unitBefore(text: []const u8, index: usize) usize {
    if (index == 0) return 0;
    if (text[index - 1] == '\n') return index - 1;
    var at = if (std.mem.lastIndexOfScalar(u8, text[0..index], '\n')) |nl| nl + 1 else 0;
    while (true) {
        const next = at + unitAt(text, at).len;
        if (next >= index) return at;
        at = next;
    }
}

/// Columns of one line of text.
pub fn columns(text: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const unit = unitAt(text, i);
        n += unit.cols;
        i += unit.len;
    }
    return n;
}

/// The longest start of `text` that fits `max` columns.
pub fn prefix(text: []const u8, max: usize) []const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const unit = unitAt(text, i);
        if (n + unit.cols > max) break;
        n += unit.cols;
        i += unit.len;
    }
    return text[0..i];
}

const Decoded = struct { cp: u21, len: usize };

fn decode(text: []const u8, index: usize) Decoded {
    if (index >= text.len) return .{ .cp = 0, .len = 0 };
    const n = std.unicode.utf8ByteSequenceLength(text[index]) catch return .{ .cp = 0xfffd, .len = 1 };
    if (index + n > text.len) return .{ .cp = 0xfffd, .len = 1 };
    return .{ .cp = std.unicode.utf8Decode(text[index..][0..n]) catch return .{ .cp = 0xfffd, .len = 1 }, .len = n };
}

fn columnsOf(cp: u21) u2 {
    if (cp < 0x20 or (cp >= 0x7f and cp < 0xa0)) return 0;
    if (cp < 0x300) return 1;
    if (inRanges(cp, &data.zero)) return 0;
    return if (inRanges(cp, &data.wide)) 2 else 1;
}

fn isRegional(cp: u21) bool {
    return cp >= 0x1f1e6 and cp <= 0x1f1ff;
}

fn isKeycapBase(cp: u21) bool {
    return cp == '#' or cp == '*' or (cp >= '0' and cp <= '9');
}

fn isEmojiLike(cp: u21) bool {
    return cp >= 0x2190 and (inRanges(cp, &data.wide) or inRanges(cp, &data.variation_bases));
}

fn inRanges(cp: u21, ranges: []const data.Range) bool {
    var lo: usize = 0;
    var hi: usize = ranges.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (cp < ranges[mid][0]) hi = mid else if (cp > ranges[mid][1]) lo = mid + 1 else return true;
    }
    return false;
}

test "R6: one unit per shown character, with its columns" {
    const Case = struct { []const u8, u2 };
    for ([_]Case{
        .{ "a", 1 },
        .{ "é", 1 },
        .{ "e\u{301}", 1 },
        .{ "日", 2 },
        .{ "ｱ", 1 },
        .{ "한", 2 },
        .{ "\u{1112}\u{1161}\u{11ab}", 2 },
        .{ "😀", 2 },
        .{ "👍🏽", 2 },
        .{ "👩‍💻", 2 },
        .{ "👨‍👩‍👧‍👦", 2 },
        .{ "🇯🇵", 2 },
        .{ "❤️", 2 },
        .{ "❤", 1 },
        .{ "❤︎", 1 },
        .{ "1️⃣", 2 },
        .{ "🏳️‍🌈", 2 },
        .{ "ก็", 1 },
        .{ "\u{200b}", 0 },
        .{ "\u{301}", 0 },
    }) |c| {
        errdefer std.debug.print("unit: {s}\n", .{c[0]});
        try std.testing.expectEqual(Unit{ .len = c[0].len, .cols = c[1] }, unitAt(c[0], 0));
        // The same in front of other text.
        var buf: [64]u8 = undefined;
        const more = try std.fmt.bufPrint(&buf, "{s}x", .{c[0]});
        try std.testing.expectEqual(c[0].len, unitAt(more, 0).len);
    }
    // Two flags are two units; an odd regional indicator stands alone.
    try std.testing.expectEqual(@as(usize, 8), unitAt("🇯🇵🇩🇪", 0).len);
    try std.testing.expectEqual(@as(usize, 6), columns("🇯🇵🇩🇪🇯"));
}

test "unitBefore undoes unitAt, also over a line break" {
    const text = "a👩‍💻\ne\u{301}🇯🇵🇩🇪";
    var starts: [16]usize = undefined;
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (n += 1) {
        starts[n] = i;
        i += unitAt(text, i).len;
    }
    while (n > 0) {
        n -= 1;
        i = unitBefore(text, i);
        try std.testing.expectEqual(starts[n], i);
    }
}

test "prefix never splits a unit; broken bytes do not stop the loops" {
    try std.testing.expectEqualStrings("a", prefix("a日b", 2));
    try std.testing.expectEqualStrings("a日", prefix("a日b", 3));
    try std.testing.expectEqual(@as(usize, 3), columns("\xff\xe6\x97"));
}
```

- [ ] **Step 4: Create `src/ui/style.zig`, with its tests**

```zig
//! Styled text and how it is written. Colours are the terminal's own 16 (R9); with colour off
//! only bold, dim, italic, underline and strikethrough are written.
const std = @import("std");

pub const Color = enum(u4) { default, red, green, yellow, blue, magenta, cyan, gray };

pub const Style = packed struct(u16) {
    fg: Color = .default,
    bold: bool = false,
    dim: bool = false,
    italic: bool = false,
    underline: bool = false,
    strike: bool = false,
    _: u7 = 0,

    pub fn eql(a: Style, b: Style) bool {
        return @as(u16, @bitCast(a)) == @as(u16, @bitCast(b));
    }

    /// `self` with everything that `over` sets.
    pub fn with(self: Style, over: Style) Style {
        var s: Style = @bitCast(@as(u16, @bitCast(self)) | (@as(u16, @bitCast(over)) & ~@as(u16, 0xf)));
        s.fg = if (over.fg == .default) self.fg else over.fg;
        return s;
    }
};

/// `text` is sanitized (`shared.sanitize`).
pub const Span = struct { text: []const u8, style: Style = .{} };

/// Writes the spans, each change of style as one SGR sequence, and ends in the default style.
pub fn writeSpans(w: *std.Io.Writer, spans: []const Span, color: bool) !void {
    var now: Style = .{};
    for (spans) |s| {
        if (s.text.len == 0) continue;
        try change(w, &now, s.style, color);
        try w.writeAll(s.text);
    }
    try change(w, &now, .{}, color);
}

fn change(w: *std.Io.Writer, now: *Style, wanted: Style, color: bool) !void {
    var to = wanted;
    if (!color) to.fg = .default;
    if (now.eql(to)) return;
    now.* = to;
    try w.writeAll("\x1b[0");
    if (to.bold) try w.writeAll(";1");
    if (to.dim) try w.writeAll(";2");
    if (to.italic) try w.writeAll(";3");
    if (to.underline) try w.writeAll(";4");
    if (to.strike) try w.writeAll(";9");
    switch (to.fg) {
        .default => {},
        .gray => try w.writeAll(";90"),
        else => |c| try w.print(";{d}", .{30 + @as(u8, @backingInt(c))}),
    }
    try w.writeByte('m');
}

test "R9: one sequence per change, and no colour when it is off" {
    var buf: [128]u8 = undefined;
    const spans = [_]Span{ .{ .text = "a" }, .{ .text = "b", .style = .{ .fg = .red, .bold = true } }, .{ .text = "" }, .{ .text = "c", .style = .{ .fg = .red, .bold = true } }, .{ .text = "d", .style = .{ .fg = .gray } } };
    var w: std.Io.Writer = .fixed(&buf);
    try writeSpans(&w, &spans, true);
    try std.testing.expectEqualStrings("a\x1b[0;1;31mbc\x1b[0;90md\x1b[0m", w.buffered());
    w = .fixed(&buf);
    try writeSpans(&w, &spans, false);
    try std.testing.expectEqualStrings("a\x1b[0;1mbc\x1b[0md", w.buffered());
}

test "with keeps what the other style does not set" {
    const s = (Style{ .fg = .red, .dim = true }).with(.{ .bold = true });
    try std.testing.expect(s.eql(.{ .fg = .red, .dim = true, .bold = true }));
    try std.testing.expectEqual(Color.blue, s.with(.{ .fg = .blue }).fg);
}
```

- [ ] **Step 5: Create `src/ui/wrap.zig`, with its tests**

```zig
//! Lays styled text out in rows of at most `width` columns. Breaks at spaces, or inside a word
//! that is longer than a row. A line break starts a new row; a tab fills up to the next multiple
//! of 4 columns. A character wider than a whole row becomes `?`.
const std = @import("std");
const width_mod = @import("width.zig");
const style = @import("style.zig");
const Span = style.Span;

pub const Row = struct { spans: []const Span, cols: usize };

pub const Options = struct {
    width: usize,
    /// In front of the first row and of every other row. Dropped when wider than half a row.
    first: []const Span = &.{},
    rest: []const Span = &.{},
    /// `exact` breaks only where a row is full and keeps every space: code, commands, diffs.
    mode: enum { words, exact } = .words,
};

pub const tab_columns = 4;

/// Always at least one row. Rows point into `spans` and `arena`.
pub fn wrap(arena: std.mem.Allocator, spans: []const Span, opts: Options) ![]const Row {
    const width = @max(opts.width, 1);
    var b: Builder = .{ .arena = arena, .opts = opts, .width = width, .first_cols = prefixColumns(opts.first, width), .rest_cols = prefixColumns(opts.rest, width) };
    try b.startRow(true);
    for (spans) |s| {
        var i: usize = 0;
        while (i < s.text.len) {
            if (s.text[i] == '\n') {
                try b.endRow();
                try b.startRow(false);
                i += 1;
                continue;
            }
            if (s.text[i] == '\t') {
                const n = @min(tab_columns - (b.cols - b.prefix_cols) % tab_columns, b.room());
                try b.put("    "[0..n], s.style, n, true);
                i += 1;
                continue;
            }
            const unit = width_mod.unitAt(s.text, i);
            const text = s.text[i..][0..unit.len];
            i += unit.len;
            if (unit.cols > b.room()) try b.put("?", s.style, 1, false) else try b.put(text, s.style, unit.cols, text[0] == ' ');
        }
    }
    try b.endRow();
    return b.rows.items;
}

/// `text`, one line, with its tabs as spaces, as `wrap` would show them.
pub fn expandTabs(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, text, '\t') == null) return arena.dupe(u8, text);
    var out: std.ArrayList(u8) = .empty;
    var cols: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == '\t') {
            const n = tab_columns - cols % tab_columns;
            try out.appendSlice(arena, "    "[0..n]);
            cols += n;
            i += 1;
            continue;
        }
        const unit = width_mod.unitAt(text, i);
        try out.appendSlice(arena, text[i..][0..unit.len]);
        cols += unit.cols;
        i += unit.len;
    }
    return out.items;
}

/// 0 for a prefix that leaves less than half of the row: it is dropped.
fn prefixColumns(prefix: []const Span, width: usize) usize {
    var n: usize = 0;
    for (prefix) |p| n += width_mod.columns(p.text);
    return if (n * 2 <= width) n else 0;
}

const Builder = struct {
    arena: std.mem.Allocator,
    opts: Options,
    width: usize,
    first_cols: usize,
    rest_cols: usize,
    rows: std.ArrayList(Row) = .empty,
    row: std.ArrayList(Span) = .empty,
    cols: usize = 0,
    prefix_cols: usize = 0,
    prefix_spans: usize = 0,
    /// Where the row can be broken: after this many spans, the last of them cut to `break_len`
    /// bytes. 0 spans: nowhere.
    break_spans: usize = 0,
    break_len: usize = 0,
    break_cols: usize = 0,

    /// Columns that every row has for text.
    fn room(b: *const Builder) usize {
        return b.width - @max(b.first_cols, b.rest_cols);
    }

    fn startRow(b: *Builder, first: bool) !void {
        b.row = .empty;
        b.break_spans = 0;
        b.cols = if (first) b.first_cols else b.rest_cols;
        b.prefix_cols = b.cols;
        if (b.cols > 0) try b.row.appendSlice(b.arena, if (first) b.opts.first else b.opts.rest);
        b.prefix_spans = b.row.items.len;
    }

    fn endRow(b: *Builder) !void {
        try b.rows.append(b.arena, .{ .spans = b.row.items, .cols = b.cols });
    }

    fn put(b: *Builder, text: []const u8, s: style.Style, cols: usize, space: bool) !void {
        if (b.cols + cols > b.width) {
            if (space and b.opts.mode == .words) {
                // The break takes the place of the space.
                return b.mark(true);
            }
            try b.breakRow(cols);
        }
        // Nothing but the text of one span can be joined without copying.
        if (b.row.items.len > b.prefix_spans) {
            const last = &b.row.items[b.row.items.len - 1];
            if (last.style.eql(s) and last.text.ptr + last.text.len == text.ptr) {
                last.text.len += text.len;
                b.cols += cols;
                return b.mark(space);
            }
        }
        try b.row.append(b.arena, .{ .text = text, .style = s });
        b.cols += cols;
        b.mark(space);
    }

    fn mark(b: *Builder, space: bool) void {
        if (!space or b.opts.mode == .exact) return;
        b.break_spans = b.row.items.len;
        b.break_len = if (b.break_spans == 0) 0 else b.row.items[b.break_spans - 1].text.len;
        b.break_cols = b.cols;
    }

    /// Ends the row at its last space and moves the word after it to a new row, where `next`
    /// more columns must fit. Without such a space, or for a word longer than a row, ends it here.
    fn breakRow(b: *Builder, next: usize) !void {
        const whole = b.break_spans <= b.prefix_spans or b.rest_cols + (b.cols - b.break_cols) + next > b.width;
        const at = if (whole) b.row.items.len else b.break_spans;
        var tail: std.ArrayList(Span) = .empty;
        if (!whole) {
            const last = &b.row.items[at - 1];
            if (last.text.len > b.break_len) try tail.append(b.arena, .{ .text = last.text[b.break_len..], .style = last.style });
            last.text.len = b.break_len;
        }
        try tail.appendSlice(b.arena, b.row.items[at..]);
        const tail_cols = if (whole) 0 else b.cols - b.break_cols;
        if (!whole) {
            b.row.items.len = at;
            b.cols = b.break_cols;
        }
        try b.endRow();
        try b.startRow(false);
        try b.row.appendSlice(b.arena, tail.items);
        b.cols += tail_cols;
    }
};

// ---------------------------------------------------------------- tests

fn expectRows(want: []const []const u8, text: []const u8, opts: Options) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const rows = try wrap(arena.allocator(), &.{.{ .text = text }}, opts);
    var got: std.Io.Writer.Allocating = .init(arena.allocator());
    for (rows) |r| {
        for (r.spans) |s| try got.writer.writeAll(s.text);
        try got.writer.writeByte('|');
    }
    var wanted: std.Io.Writer.Allocating = .init(arena.allocator());
    for (want) |r| try wanted.writer.print("{s}|", .{r});
    try std.testing.expectEqualStrings(wanted.written(), got.written());
}

test "breaks at spaces, inside long words, at line breaks" {
    try expectRows(&.{""}, "", .{ .width = 5 });
    try expectRows(&.{ "one ", "two ", "three" }, "one two three", .{ .width = 5 });
    try expectRows(&.{ "abcde", "fgh i" }, "abcdefgh i", .{ .width = 5 });
    try expectRows(&.{ "ab ", "cdefg", "hij" }, "ab cdefghij", .{ .width = 5 });
    try expectRows(&.{ "abcde", "f" }, "abcde f", .{ .width = 5 });
    try expectRows(&.{ "a", "", "b" }, "a\n\nb", .{ .width = 5 });
    try expectRows(&.{ "a b", " c" }, "a b c", .{ .width = 3, .mode = .exact });
}

test "prefixes, tabs and wide characters" {
    try expectRows(&.{ "- one ", "  two" }, "one two", .{ .width = 6, .first = &.{.{ .text = "- " }}, .rest = &.{.{ .text = "  " }} });
    try expectRows(&.{ "a   b", "    c" }, "a\tb\n\tc", .{ .width = 8 });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("日本    x   y", try expandTabs(arena.allocator(), "日本\tx\ty"));
    try expectRows(&.{ "日本", "語" }, "日本語", .{ .width = 5 });
    try expectRows(&.{ "?", "a" }, "日a", .{ .width = 1 });
    // Later rows have less room than the first: the long word breaks where it is.
    try expectRows(&.{ "a bcd", "> efg", "> h" }, "a bcdefgh", .{ .width = 5, .rest = &.{.{ .text = "> " }} });
    // A prefix that leaves too little room goes.
    try expectRows(&.{ "abc", "d" }, "abcd", .{ .width = 3, .first = &.{.{ .text = "> " }}, .rest = &.{.{ .text = "> " }} });
}

test "R6: no row is wider than asked, and no character is lost" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = "日本語 e\u{301}e\u{301} 👩‍💻👨‍👩‍👧‍👦 🇯🇵🇩🇪 averyveryverylongword\tx ❤️ 1️⃣ end of it 한국어";
    for ([_][]const u8{ text, "a" ++ text }) |t| for (1..200) |w| for ([_]@FieldType(Options, "mode"){ .words, .exact }) |mode| {
        const rows = try wrap(a, &.{ .{ .text = t[0..10] }, .{ .text = t[10..], .style = .{ .bold = true } } }, .{ .width = w, .mode = mode, .rest = &.{.{ .text = "> " }} });
        var marks: usize = 0;
        for (rows) |r| {
            var cols: usize = 0;
            for (r.spans) |s| {
                cols += width_mod.columns(s.text);
                marks += std.mem.count(u8, s.text, "e\u{301}");
            }
            try std.testing.expectEqual(r.cols, cols);
            try std.testing.expect(cols <= w);
        }
        try std.testing.expectEqual(@as(usize, 2), marks);
        _ = arena.reset(.retain_capacity);
    };
}
```

- [ ] **Step 6: Create the module's front door, `src/ui/ui.zig`**

```zig
//! The inline terminal UI behind `cx` without a subcommand.
const std = @import("std");

test {
    _ = @import("width.zig");
    _ = @import("style.zig");
    _ = @import("wrap.zig");
}
```

- [ ] **Step 7: Register the modules and the fuzz target**

```diff
diff --git a/src/all_tests.zig b/src/all_tests.zig
index 7aad0d8..0c4ffd2 100644
--- a/src/all_tests.zig
+++ b/src/all_tests.zig
@@ -10,3 +10,4 @@ test {
     _ = @import("shared/shared.zig");
     _ = @import("tools/tools.zig");
+    _ = @import("ui/ui.zig");
 }
diff --git a/src/fuzz_targets.zig b/src/fuzz_targets.zig
index a77c382..412efa2 100644
--- a/src/fuzz_targets.zig
+++ b/src/fuzz_targets.zig
@@ -22,3 +22,4 @@ test {
     _ = @import("tools/search/search_fuzz.zig");
     _ = @import("tools/html_md.zig");
+    _ = @import("shared/sanitize.zig");
 }
diff --git a/src/shared/shared.zig b/src/shared/shared.zig
index 4017e56..43e4609 100644
--- a/src/shared/shared.zig
+++ b/src/shared/shared.zig
@@ -8,4 +8,5 @@ pub const net = @import("net.zig");
 pub const deadlines = @import("deadlines.zig");
 pub const process = @import("process.zig");
+pub const sanitize = @import("sanitize.zig");
 
 test {
@@ -19,3 +20,4 @@ test {
     _ = @import("deadlines.zig");
     _ = @import("process.zig");
+    _ = @import("sanitize.zig");
 }
diff --git a/tests/fuzz/targets.json b/tests/fuzz/targets.json
index 4643eeb..a121f2e 100644
--- a/tests/fuzz/targets.json
+++ b/tests/fuzz/targets.json
@@ -20,4 +20,5 @@
   {"name": "gitignore_parse", "module": "cx", "test": "fuzz: gitignore_parse", "iterations": 200000},
   {"name": "html_to_markdown", "module": "cx", "test": "fuzz: html_to_markdown", "iterations": 300000},
-  {"name": "sse_frames", "module": "cx", "test": "fuzz: sse_frames", "iterations": 500000}
+  {"name": "sse_frames", "module": "cx", "test": "fuzz: sse_frames", "iterations": 500000},
+  {"name": "sanitize_terminal", "module": "cx", "test": "fuzz: sanitize_terminal", "iterations": 300000}
 ] }
```

Create the corpus file and add the notice:

```bash
mkdir -p tests/fuzz/corpus/sanitize_terminal
printf 'a\033]0;t\033[31mx\302\2332J\nend' > tests/fuzz/corpus/sanitize_terminal/nested.txt
echo '| `src/ui/width_data.zig` | `src/core/shared/unicode_display_data.zig` (wide and emoji-presentation ranges merged; emoji sequences dropped; `zero` is cx-only) |' >> THIRD_PARTY_NOTICES.md
```

- [ ] **Step 8: Run the tests and the fuzz target, then commit**

Run: `zig build test -Dtest-filter="ui." && zig build fuzz -Dfuzz-target=sanitize_terminal --fuzz=100K && task ci`
Expected: PASS

```bash
git add src tests THIRD_PARTY_NOTICES.md && git commit -m "feat(ui): terminal-safe text, display width, styles and wrapping"
```

### Task 5: The terminal and its keys

**Implements:** R4 (settings restored), R24 and R25 (what a key or paste is), R30 (`key_decode`)

**Files:**
- Create: `src/ui/keys.zig`, `src/ui/tty.zig`, `tests/e2e/pty.zig`, `tests/fuzz/corpus/key_decode/cut_marker.txt`
- Modify: `src/ui/ui.zig`, `src/fuzz_targets.zig`, `tests/fuzz/targets.json`, `build.zig` (module `pty`)

**Interfaces:**
- Consumes: nothing from earlier tasks.
- Produces:
  - `keys.Decoder{}`: `next(in: *[]const u8) ?Event`, `escPending() bool`, `pasting() bool`, `flush() ?Event`; `keys.Event = union(enum) { key: Key, paste_start, paste: []const u8, paste_end }`; `keys.Key{ code: Code, ctrl, alt, shift }` with `isCtrl(c: u21) bool`, `plain() bool`; `keys.Code = union(enum) { char: u21, enter, tab, backspace, delete, esc, up, down, left, right, home, end, page_up, page_down }`; `keys.esc_wait_ms = 25`. Ctrl-J is `char 'j'` with `ctrl`.
  - `tty.Tty.open(in, out) !Tty`, `close()`, `poll(timeout_ms: ?u32) !Ready{ input, closed }`, `read(buf) usize`, `write(bytes) error{TerminalGone}!void`, `size() Size{ cols: u16, rows: u16 }`, `wakeUp()`, `takeResized() bool`, `stopRequested() bool`
  - `tty.usable(io, env) bool`, `tty.emergencyRestore() void`
  - test module `pty`: `Pty.open(cols, rows) !Pty{ master, slave }`, `close`, `resize`, `read(buf) ![]u8`, `write`, `settings() !termios`

- [ ] **Step 1: Create the pseudo-terminal for tests, `tests/e2e/pty.zig`**

```zig
//! A pseudo-terminal for tests. Needs no libc on Linux; macOS programs always have it.
const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;

const darwin = struct {
    extern "c" fn posix_openpt(flags: c_int) c_int;
    extern "c" fn grantpt(fd: c_int) c_int;
    extern "c" fn unlockpt(fd: c_int) c_int;
    extern "c" fn ptsname(fd: c_int) ?[*:0]u8;
};
const set_size: c_ulong = if (builtin.os.tag == .linux) 0x5414 else 0x80087467;

pub const Pty = struct {
    /// The test's end. Non-blocking.
    master: posix.fd_t,
    /// The program's end.
    slave: posix.fd_t,

    pub fn open(cols: u16, rows: u16) !Pty {
        const flags: posix.O = .{ .ACCMODE = .RDWR, .NOCTTY = true, .CLOEXEC = true };
        var name_buf: [32]u8 = undefined;
        var master: posix.fd_t = undefined;
        const name: [*:0]const u8 = if (builtin.os.tag == .linux) name: {
            master = try posix.openatZ(posix.AT.FDCWD, "/dev/ptmx", flags, 0);
            var unlock: c_int = 0;
            var n: c_uint = 0;
            if (posix.errno(std.os.linux.ioctl(master, std.os.linux.T.IOCSPTLCK, @intFromPtr(&unlock))) != .SUCCESS) return error.PtyUnavailable;
            if (posix.errno(std.os.linux.ioctl(master, std.os.linux.T.IOCGPTN, @intFromPtr(&n))) != .SUCCESS) return error.PtyUnavailable;
            break :name try std.fmt.bufPrintSentinel(&name_buf, "/dev/pts/{d}", .{n}, 0);
        } else name: {
            master = darwin.posix_openpt(@bitCast(flags));
            if (master < 0 or darwin.grantpt(master) != 0 or darwin.unlockpt(master) != 0) return error.PtyUnavailable;
            break :name darwin.ptsname(master) orelse return error.PtyUnavailable;
        };
        const p: Pty = .{ .master = master, .slave = try posix.openatZ(posix.AT.FDCWD, name, flags, 0) };
        const fl = posix.system.fcntl(master, posix.F.GETFL, @as(usize, 0));
        if (posix.errno(posix.system.fcntl(master, posix.F.SETFL, @as(usize, @intCast(fl)) | @as(u32, @bitCast(posix.O{ .NONBLOCK = true })))) != .SUCCESS) return error.PtyUnavailable;
        try p.resize(cols, rows);
        return p;
    }

    pub fn close(p: Pty) void {
        _ = posix.system.close(p.master);
        _ = posix.system.close(p.slave);
    }

    /// Does not signal anyone: the program is not in the terminal's session.
    pub fn resize(p: Pty, cols: u16, rows: u16) !void {
        var ws: posix.winsize = .{ .row = rows, .col = cols, .xpixel = 0, .ypixel = 0 };
        const rc = if (builtin.os.tag == .linux) std.os.linux.ioctl(p.master, set_size, @intFromPtr(&ws)) else std.c.ioctl(p.master, @bitCast(@as(c_uint, set_size)), &ws);
        if (posix.errno(rc) != .SUCCESS) return error.PtyUnavailable;
    }

    /// What the program wrote; empty when there is nothing now.
    pub fn read(p: Pty, buf: []u8) ![]u8 {
        // After the program has ended, Linux reports an error instead of the end.
        const n = posix.read(p.master, buf) catch |e| switch (e) {
            error.WouldBlock, error.InputOutput => return buf[0..0],
            else => return e,
        };
        return buf[0..n];
    }

    /// Types `bytes`.
    pub fn write(p: Pty, bytes: []const u8) !void {
        var left = bytes;
        while (left.len > 0) {
            const rc = posix.system.write(p.master, left.ptr, left.len);
            switch (posix.errno(rc)) {
                .SUCCESS => left = left[@intCast(rc)..],
                .INTR => {},
                .AGAIN => {
                    var fds = [_]posix.pollfd{.{ .fd = p.master, .events = posix.POLL.OUT, .revents = 0 }};
                    if (try posix.poll(&fds, 10_000) == 0) return error.PtyFull;
                },
                else => return error.PtyClosed,
            }
        }
    }

    /// The terminal's settings, without the bit that the macOS driver sets by itself when it
    /// goes back to reading lines.
    pub fn settings(p: Pty) !posix.termios {
        var t = try posix.tcgetattr(p.slave);
        t.lflag.PENDIN = false;
        return t;
    }
};
```

- [ ] **Step 2: Create `src/ui/keys.zig`, with its tests**

```zig
//! Turns terminal input into keys and pastes. A sequence may arrive in any number of pieces;
//! the result does not depend on where it was cut. Bytes that mean nothing to cx are dropped.
//!
//! An `ESC` byte alone can be the Esc key or the start of a sequence: after `esc_wait_ms`
//! without another byte, the caller calls `flush`. Every longer sequence waits for its end,
//! because a paste marker that was cut must never turn into typed keys.
const std = @import("std");

pub const esc_wait_ms = 25;
/// Longer sequences are dropped whole.
pub const max_sequence_bytes = 32;

pub const Code = union(enum) { char: u21, enter, tab, backspace, delete, esc, up, down, left, right, home, end, page_up, page_down };
pub const Key = struct {
    code: Code,
    ctrl: bool = false,
    alt: bool = false,
    shift: bool = false,

    /// `c` with Ctrl and nothing else.
    pub fn isCtrl(k: Key, c: u21) bool {
        return k.ctrl and !k.alt and k.code == .char and k.code.char == c;
    }
    pub fn plain(k: Key) bool {
        return !k.ctrl and !k.alt and !k.shift;
    }
};

pub const Event = union(enum) {
    key: Key,
    paste_start,
    /// Raw bytes, valid until the next call. A paste can come in many of them.
    paste: []const u8,
    paste_end,
};

const paste_end_marker = "\x1b[201~";

pub const Decoder = struct {
    state: State = .ground,
    buf: [max_sequence_bytes]u8 = undefined,
    len: usize = 0,

    /// `csi` holds the bytes after `ESC [` in `buf`; `skip` drops a sequence that is too long;
    /// `utf8` holds the start of a character; `paste` a part of the end marker.
    const State = enum { ground, esc, csi, ss3, skip, utf8, paste };

    /// The next event of `in`, which loses the bytes it used. Null: all of `in` is used.
    pub fn next(d: *Decoder, in: *[]const u8) ?Event {
        while (in.len > 0) {
            if (d.state == .paste) {
                if (d.pasteEvent(in)) |e| return e;
                continue;
            }
            const b = in.*[0];
            in.* = in.*[1..];
            switch (d.state) {
                .ground => if (d.ground(b, false)) |k| return .{ .key = k },
                .esc => switch (b) {
                    0x1b => return .{ .key = .{ .code = .esc } }, // the second one may start a sequence
                    '[' => d.begin(.csi),
                    'O' => d.begin(.ss3),
                    else => {
                        d.state = .ground;
                        if (d.ground(b, true)) |k| return .{ .key = k };
                    },
                },
                .ss3 => {
                    d.state = .ground;
                    if (b < 0x20 or b >= 0x7f) d.again(in) else if (finalKey(b)) |c| return .{ .key = .{ .code = c } };
                },
                .csi, .skip => switch (b) {
                    0x20...0x3f => {
                        if (d.len == d.buf.len) d.state = .skip;
                        if (d.state == .skip) continue;
                        d.buf[d.len] = b;
                        d.len += 1;
                    },
                    0x40...0x7e => {
                        const known = d.state == .csi;
                        d.state = .ground;
                        if (!known) continue;
                        if (b == '~' and std.mem.eql(u8, d.buf[0..d.len], "200")) {
                            d.begin(.paste);
                            return .paste_start;
                        }
                        if (csiKey(d.buf[0..d.len], b)) |k| return .{ .key = k };
                    },
                    // Cut off by something else.
                    else => {
                        d.state = .ground;
                        d.again(in);
                    },
                },
                .utf8 => {
                    if (b & 0xc0 != 0x80) {
                        d.state = .ground;
                        d.again(in);
                        continue;
                    }
                    d.buf[d.len] = b;
                    d.len += 1;
                    const need = std.unicode.utf8ByteSequenceLength(d.buf[0]) catch unreachable;
                    if (d.len < need) continue;
                    d.state = .ground;
                    const cp = std.unicode.utf8Decode(d.buf[0..need]) catch continue;
                    if (cp >= 0xa0) return .{ .key = .{ .code = .{ .char = cp } } };
                },
                .paste => unreachable,
            }
        }
        return null;
    }

    /// An `ESC` waits for its next byte.
    pub fn escPending(d: *const Decoder) bool {
        return d.state == .esc;
    }

    /// Between `paste_start` and `paste_end`.
    pub fn pasting(d: *const Decoder) bool {
        return d.state == .paste;
    }

    /// No byte came for `esc_wait_ms`: a waiting `ESC` is the Esc key.
    pub fn flush(d: *Decoder) ?Event {
        if (d.state != .esc) return null;
        d.state = .ground;
        return .{ .key = .{ .code = .esc } };
    }

    fn begin(d: *Decoder, state: State) void {
        d.state = state;
        d.len = 0;
    }

    /// Gives the last byte back, for the new state to judge.
    fn again(_: *Decoder, in: *[]const u8) void {
        in.* = (in.ptr - 1)[0 .. in.len + 1];
    }

    fn ground(d: *Decoder, b: u8, alt: bool) ?Key {
        switch (b) {
            0x1b => d.state = .esc,
            '\r' => return .{ .code = .enter, .alt = alt },
            '\t' => return .{ .code = .tab, .alt = alt },
            0x08, 0x7f => return .{ .code = .backspace, .alt = alt },
            0x00...0x07, '\n', 0x0b, 0x0c, 0x0e...0x1a => return .{ .code = .{ .char = @as(u21, b) + 0x60 }, .ctrl = true, .alt = alt },
            0x1c...0x1f => {},
            0x20...0x7e => return .{ .code = .{ .char = b }, .alt = alt },
            else => {
                const n = std.unicode.utf8ByteSequenceLength(b) catch return null;
                std.debug.assert(n > 1);
                d.begin(.utf8);
                d.buf[0] = b;
                d.len = 1;
            },
        }
        return null;
    }

    fn pasteEvent(d: *Decoder, in: *[]const u8) ?Event {
        const bytes = in.*;
        if (d.len == 0) {
            const esc = std.mem.indexOfScalar(u8, bytes, 0x1b) orelse bytes.len;
            in.* = bytes[esc..];
            if (esc > 0) return .{ .paste = bytes[0..esc] };
        }
        while (in.len > 0 and d.len < paste_end_marker.len and in.*[0] == paste_end_marker[d.len]) {
            d.len += 1;
            in.* = in.*[1..];
        }
        if (d.len == paste_end_marker.len) {
            d.begin(.ground);
            return .paste_end;
        }
        if (in.len == 0) return null;
        // Not the marker after all: what was held back is text.
        const held = paste_end_marker[0..d.len];
        d.len = 0;
        return .{ .paste = held };
    }
};

fn finalKey(b: u8) ?Code {
    return switch (b) {
        'A' => .up,
        'B' => .down,
        'C' => .right,
        'D' => .left,
        'H' => .home,
        'F' => .end,
        'M' => .enter,
        else => null,
    };
}

fn csiKey(params: []const u8, final: u8) ?Key {
    var nums: [3]u32 = @splat(0);
    var it = std.mem.splitScalar(u8, params, ';');
    var n: usize = 0;
    while (it.next()) |p| : (n += 1) {
        if (n == nums.len) return null;
        // `1:3` (kitty) carries an event type after the number.
        const num = p[0 .. std.mem.indexOfScalar(u8, p, ':') orelse p.len];
        nums[n] = if (num.len == 0) 0 else std.fmt.parseInt(u32, num, 10) catch return null;
    }
    const code: Code = switch (final) {
        'Z' => return .{ .code = .tab, .shift = true },
        'u' => codeOf(nums[0]) orelse return null,
        '~' => switch (nums[0]) {
            1, 7 => .home,
            4, 8 => .end,
            3 => .delete,
            5 => .page_up,
            6 => .page_down,
            27 => {
                // xterm's modifyOtherKeys: 27 ; modifiers ; character ~
                const code = codeOf(nums[2]) orelse return null;
                return withModifiers(code, nums[1]);
            },
            else => return null,
        },
        else => finalKey(final) orelse return null,
    };
    return withModifiers(code, nums[1]);
}

fn codeOf(cp: u32) ?Code {
    return switch (cp) {
        13, 57414 => .enter,
        9 => .tab,
        27 => .esc,
        8, 127 => .backspace,
        0x20...0x7e => .{ .char = @intCast(cp) },
        // Private use: keys cx does not know.
        0xe000...57413, 57415...0xf8ff => null,
        else => if (cp >= 0xa0 and cp <= 0x10ffff and std.unicode.utf8ValidCodepoint(@intCast(cp))) .{ .char = @intCast(cp) } else null,
    };
}

fn withModifiers(code: Code, param: u32) Key {
    const bits = if (param == 0) 0 else param - 1;
    return .{ .code = code, .shift = bits & 1 != 0, .alt = bits & 2 != 0, .ctrl = bits & 4 != 0 };
}

// ---------------------------------------------------------------- tests

/// The events of `pieces` as text, with neighbouring paste pieces joined.
fn trace(gpa: std.mem.Allocator, pieces: []const []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    var d: Decoder = .{};
    var in_paste = false;
    for (pieces) |p| {
        var in = p;
        while (d.next(&in)) |e| try show(&out.writer, e, &in_paste);
    }
    if (d.flush()) |e| try show(&out.writer, e, &in_paste);
    return out.toOwnedSlice();
}

fn show(w: *std.Io.Writer, e: Event, in_paste: *bool) !void {
    switch (e) {
        .paste_start => in_paste.* = true,
        .paste_end => in_paste.* = false,
        else => {},
    }
    switch (e) {
        .paste_start => try w.writeAll("<"),
        .paste => |t| try w.writeAll(t),
        .paste_end => try w.writeAll("> "),
        .key => |k| {
            if (in_paste.*) return error.KeyInsidePaste;
            if (k.ctrl) try w.writeAll("C-");
            if (k.alt) try w.writeAll("A-");
            if (k.shift) try w.writeAll("S-");
            switch (k.code) {
                .char => |c| try w.print("{u} ", .{c}),
                else => try w.print("{t} ", .{k.code}),
            }
        },
    }
}

test "R24, R25: sequences, whole and cut anywhere" {
    const gpa = std.testing.allocator;
    const cases = [_][2][]const u8{
        .{ "aé日", "a é 日 " },
        .{ "\r\n\t\x7f\x08", "enter C-j tab backspace backspace " },
        .{ "\x01\x03\x1a", "C-a C-c C-z " },
        .{ "\x1b[A\x1b[B\x1bOC\x1bOD", "up down right left " },
        .{ "\x1b[1;5C\x1b[1;3D\x1b[3~\x1b[1~\x1bOF", "C-right A-left delete home end " },
        .{ "\x1bb\x1b\r\x1b\x7f", "A-b A-enter A-backspace " },
        .{ "\x1b[13;2u\x1b[27;2;13~\x1b[97;5u", "S-enter S-enter C-a " },
        .{ "\x1b[Z\x1b[5~\x1b[99~\x1b[?1;2cx", "S-tab page_up x " },
        .{ "\x1b", "esc " },
        .{ "\x1b\x1b", "esc esc " },
        .{ "\x1b[200~a\ny\x1b[A\x1b\x1b[201~y", "<a\ny\x1b[A\x1b> y " },
        .{ "\x1b[31\rx\xffy\xe6z", "enter x y z " },
        .{ "\x1b[" ++ @as([40]u8, @splat('1')) ++ "~x", "x " },
    };
    for (cases) |c| {
        errdefer std.debug.print("input: {any}\n", .{c[0]});
        const whole = try trace(gpa, &.{c[0]});
        defer gpa.free(whole);
        try std.testing.expectEqualStrings(c[1], whole);
        for (0..c[0].len + 1) |cut| {
            const parts = try trace(gpa, &.{ c[0][0..cut], c[0][cut..] });
            defer gpa.free(parts);
            try std.testing.expectEqualStrings(c[1], parts);
        }
    }
}

test "only a lone ESC is flushed" {
    var d: Decoder = .{};
    var in: []const u8 = "\x1b[20";
    try std.testing.expect(d.next(&in) == null);
    try std.testing.expect(!d.escPending() and d.flush() == null);
    in = "0~y";
    try std.testing.expect(d.next(&in).? == .paste_start and d.pasting());
    try std.testing.expectEqualStrings("y", d.next(&in).?.paste);
}

test "fuzz: key_decode" {
    const Probe = struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var buf: [512]u8 = undefined;
            const in = buf[0..smith.slice(&buf)];
            const gpa = std.testing.allocator;
            const whole = try trace(gpa, &.{in});
            defer gpa.free(whole);
            var pieces: [512][]const u8 = undefined;
            for (in, 0..) |*b, i| pieces[i] = b[0..1];
            const bytes = try trace(gpa, pieces[0..in.len]);
            defer gpa.free(bytes);
            try std.testing.expectEqualStrings(whole, bytes);
        }
    };
    try std.testing.fuzz({}, Probe.run, .{ .corpus = &(@import("fuzz_seed").slices(.{
        "\x1b[200~x\x1b[201~", "\x1b[1;5C\x1bOA",
        "\x1b[27;2;13~é",
        "\x1b\x1b[\x1b[A",
    }) ++ @import("fuzz_corpus").key_decode.*) });
}
```

- [ ] **Step 3: Create `src/ui/tty.zig`, with its tests**

```zig
//! The terminal: raw mode, size, input, signals, and putting everything back.
//!
//! One `Tty` at a time, because signal handlers and the panic hook must find it. A first SIGINT,
//! SIGTERM or SIGHUP only sets `stopRequested`; a second one restores the terminal and exits.
const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;

pub const Size = struct { cols: u16, rows: u16 };
pub const Ready = struct { input: bool = false, closed: bool = false };

const enter_text = "\x1b[?2004h";
/// End of a synchronized update, paste mode off, default style, cursor shown.
const leave_text = "\x1b[?2026l\x1b[?2004l\x1b[0m\x1b[?25h";

const stop_signals = [_]posix.SIG{ .INT, .TERM, .HUP };

/// What the handlers need. `active` is set last and cleared first.
var active: std.atomic.Value(bool) = .init(false);
var shared_in: posix.fd_t = undefined;
var shared_out: posix.fd_t = undefined;
var shared_wake: posix.fd_t = undefined;
var shared_settings: posix.termios = undefined;
var stop_count: std.atomic.Value(u8) = .init(0);
var resized: std.atomic.Value(bool) = .init(false);

pub const Tty = struct {
    in: posix.fd_t,
    out: posix.fd_t,
    /// Anything written to `wake[1]` ends a `poll`. Both ends are non-blocking.
    wake: [2]posix.fd_t,
    old_actions: [stop_signals.len + 1]posix.Sigaction,

    /// Switches the terminal to raw mode and pastes on.
    pub fn open(in: posix.fd_t, out: posix.fd_t) !Tty {
        std.debug.assert(!active.load(.acquire));
        shared_settings = try posix.tcgetattr(in);
        var t: Tty = .{ .in = in, .out = out, .wake = try wakePipe(), .old_actions = undefined };
        errdefer for (t.wake) |fd| {
            _ = posix.system.close(fd);
        };
        shared_in = in;
        shared_out = out;
        shared_wake = t.wake[1];
        stop_count.store(0, .monotonic);
        resized.store(false, .monotonic);
        active.store(true, .release);
        errdefer active.store(false, .release);
        const stop: posix.Sigaction = .{ .handler = .{ .handler = onStop }, .mask = posix.sigemptyset(), .flags = 0 };
        for (stop_signals, t.old_actions[0..stop_signals.len]) |sig, *old| posix.sigaction(sig, &stop, old);
        const winch: posix.Sigaction = .{ .handler = .{ .handler = onResize }, .mask = posix.sigemptyset(), .flags = posix.SA.RESTART };
        posix.sigaction(.WINCH, &winch, &t.old_actions[stop_signals.len]);
        errdefer t.restoreSignals();
        try posix.tcsetattr(in, .NOW, raw(shared_settings));
        errdefer posix.tcsetattr(in, .NOW, shared_settings) catch {};
        try t.write(enter_text);
        return t;
    }

    /// Puts the terminal and the signal handlers back. Input that nobody read is dropped, so
    /// that the rest of a paste does not reach the shell.
    pub fn close(t: *Tty) void {
        t.write(leave_text) catch {};
        active.store(false, .release);
        // Not `.FLUSH`: it waits until the terminal has read all output, which may be never.
        dropInput(t.in);
        posix.tcsetattr(t.in, .NOW, shared_settings) catch {};
        t.restoreSignals();
        for (t.wake) |fd| _ = posix.system.close(fd);
        t.* = undefined;
    }

    fn restoreSignals(t: *Tty) void {
        for (stop_signals, t.old_actions[0..stop_signals.len]) |sig, *old| posix.sigaction(sig, old, null);
        posix.sigaction(.WINCH, &t.old_actions[stop_signals.len], null);
    }

    /// Waits for input, `wakeUp`, a signal, or `timeout_ms` (null: no limit).
    pub fn poll(t: *Tty, timeout_ms: ?u32) !Ready {
        var fds = [_]posix.pollfd{
            .{ .fd = t.in, .events = posix.POLL.IN, .revents = 0 },
            .{ .fd = t.wake[0], .events = posix.POLL.IN, .revents = 0 },
        };
        _ = try posix.poll(&fds, if (timeout_ms) |ms| std.math.lossyCast(i32, ms) else -1);
        if (fds[1].revents != 0) {
            var buf: [64]u8 = undefined;
            while ((posix.read(t.wake[0], &buf) catch 0) == buf.len) {}
        }
        const r = fds[0].revents;
        const input = r & posix.POLL.IN != 0;
        return .{ .input = input, .closed = !input and r & (posix.POLL.HUP | posix.POLL.ERR | posix.POLL.NVAL) != 0 };
    }

    /// Only after `poll` reported input. 0: the terminal is gone.
    pub fn read(t: *Tty, buf: []u8) usize {
        return posix.read(t.in, buf) catch 0;
    }

    pub fn write(t: *Tty, bytes: []const u8) error{TerminalGone}!void {
        return writeAll(t.out, bytes);
    }

    /// The terminal's size; 80 by 24 when it does not say.
    pub fn size(t: *const Tty) Size {
        var ws: posix.winsize = .{ .row = 0, .col = 0, .xpixel = 0, .ypixel = 0 };
        const rc = if (builtin.os.tag == .linux)
            std.os.linux.ioctl(t.out, std.os.linux.T.IOCGWINSZ, @intFromPtr(&ws))
        else
            std.c.ioctl(t.out, 0x40087468, &ws);
        if (posix.errno(rc) != .SUCCESS or ws.col == 0 or ws.row == 0) return .{ .cols = 80, .rows = 24 };
        return .{ .cols = ws.col, .rows = ws.row };
    }

    /// Ends the current or next `poll`. For any thread.
    pub fn wakeUp(t: *const Tty) void {
        wakeFd(t.wake[1]);
    }

    /// Whether the size may have changed since the last call.
    pub fn takeResized(_: *Tty) bool {
        return resized.swap(false, .acq_rel);
    }

    /// A signal asked cx to end.
    pub fn stopRequested(_: *const Tty) bool {
        return stop_count.load(.acquire) > 0;
    }
};

/// Both are terminals, and one that understands more than text.
pub fn usable(io: std.Io, env: *const std.process.Environ.Map) bool {
    const term = env.get("TERM") orelse return false;
    if (term.len == 0 or std.mem.eql(u8, term, "dumb")) return false;
    const in = std.Io.File.stdin().isTty(io) catch false;
    return in and (std.Io.File.stdout().isTty(io) catch false);
}

/// For the panic hook and the second signal: never blocks, allocates or fails.
pub fn emergencyRestore() void {
    if (!active.swap(false, .acq_rel)) return;
    _ = posix.system.tcsetattr(shared_in, .NOW, &shared_settings);
    var fds = [_]posix.pollfd{.{ .fd = shared_out, .events = posix.POLL.OUT, .revents = 0 }};
    if (posix.errno(posix.system.poll(&fds, fds.len, 0)) == .SUCCESS and fds[0].revents & posix.POLL.OUT != 0)
        _ = posix.system.write(shared_out, "\r\n" ++ leave_text, leave_text.len + 2);
}

fn onStop(_: posix.SIG) callconv(.c) void {
    if (stop_count.fetchAdd(1, .acq_rel) > 0) {
        emergencyRestore();
        if (builtin.link_libc) std.c._exit(1);
        std.process.exit(1);
    }
    wakeFd(shared_wake);
}

fn onResize(_: posix.SIG) callconv(.c) void {
    resized.store(true, .release);
    wakeFd(shared_wake);
}

fn wakeFd(fd: posix.fd_t) void {
    // A full pipe wakes as well.
    _ = posix.system.write(fd, "w", 1);
}

fn raw(settings: posix.termios) posix.termios {
    var r = settings;
    r.iflag.BRKINT = false;
    r.iflag.ICRNL = false;
    r.iflag.INLCR = false;
    r.iflag.IGNCR = false;
    r.iflag.INPCK = false;
    r.iflag.ISTRIP = false;
    r.iflag.IXON = false;
    r.oflag.OPOST = false;
    r.cflag.CSIZE = .CS8;
    r.lflag.ECHO = false;
    r.lflag.ICANON = false;
    r.lflag.IEXTEN = false;
    r.lflag.ISIG = false;
    r.cc[@backingInt(posix.V.MIN)] = 1;
    r.cc[@backingInt(posix.V.TIME)] = 0;
    return r;
}

fn dropInput(fd: posix.fd_t) void {
    const in_queue = 0; // TCIFLUSH on Linux
    if (builtin.os.tag == .linux) {
        _ = std.os.linux.ioctl(fd, 0x540b, in_queue); // TCFLSH
    } else {
        var which: c_int = 1; // FREAD
        _ = std.c.ioctl(fd, @bitCast(@as(c_uint, 0x80047410)), &which); // TIOCFLUSH
    }
}

fn wakePipe() ![2]posix.fd_t {
    var fds: [2]posix.fd_t = undefined;
    if (posix.errno(posix.system.pipe(&fds)) != .SUCCESS) return error.SystemResources;
    for (fds) |fd| {
        _ = posix.system.fcntl(fd, posix.F.SETFD, @as(usize, posix.FD_CLOEXEC));
        _ = posix.system.fcntl(fd, posix.F.SETFL, @as(usize, @as(u32, @bitCast(posix.O{ .NONBLOCK = true }))));
    }
    return fds;
}

fn writeAll(fd: posix.fd_t, bytes: []const u8) error{TerminalGone}!void {
    var left = bytes;
    while (left.len > 0) {
        const rc = posix.system.write(fd, left.ptr, left.len);
        switch (posix.errno(rc)) {
            .SUCCESS => left = left[@intCast(rc)..],
            .INTR => {},
            .AGAIN => {
                var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.OUT, .revents = 0 }};
                _ = posix.poll(&fds, -1) catch return error.TerminalGone;
            },
            else => return error.TerminalGone,
        }
    }
}

// ---------------------------------------------------------------- tests

const Pty = @import("pty").Pty;

test "R4: raw mode, size, wake-ups and signals; close puts everything back" {
    const p = try Pty.open(100, 30);
    defer p.close();
    const before = try p.settings();
    var handlers: [2]posix.Sigaction = undefined;
    posix.sigaction(.TERM, null, &handlers[0]);

    var t = try Tty.open(p.slave, p.slave);
    const during = try p.settings();
    try std.testing.expect(!during.lflag.ICANON and !during.lflag.ECHO and !during.lflag.ISIG);
    try std.testing.expectEqual(Size{ .cols = 100, .rows = 30 }, t.size());

    try std.testing.expect(!(try t.poll(0)).input);
    try p.write("\x03x");
    try std.testing.expect((try t.poll(10_000)).input);
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("\x03x", buf[0..t.read(&buf)]);

    t.wakeUp();
    try std.testing.expect(!(try t.poll(null)).input);
    try posix.raise(.WINCH);
    _ = try t.poll(null);
    try std.testing.expect(t.takeResized() and !t.takeResized());
    try std.testing.expect(!t.stopRequested());
    try posix.raise(.TERM);
    _ = try t.poll(null);
    try std.testing.expect(t.stopRequested());

    t.close();
    var screen: [128]u8 = undefined;
    const want = enter_text ++ leave_text;
    var n: usize = 0;
    while (n < want.len) { // Linux may give one write at a time
        var fds = [_]posix.pollfd{.{ .fd = p.master, .events = posix.POLL.IN, .revents = 0 }};
        if (try posix.poll(&fds, 10_000) == 0) break;
        n += (try p.read(screen[n..])).len;
    }
    try std.testing.expectEqualStrings(want, screen[0..n]);
    try std.testing.expectEqual(before, try p.settings());
    posix.sigaction(.TERM, null, &handlers[1]);
    try std.testing.expectEqual(handlers[0].handler.handler, handlers[1].handler.handler);
}

test "emergencyRestore works once, and does nothing without a terminal" {
    emergencyRestore();
    const p = try Pty.open(80, 24);
    defer p.close();
    const before = try p.settings();
    var t = try Tty.open(p.slave, p.slave);
    emergencyRestore();
    try std.testing.expectEqual(before, try p.settings());
    t.restoreSignals();
    for (t.wake) |fd| _ = posix.system.close(fd);
}

test "R4: close does not wait for the terminal to read, and drops input nobody read" {
    const p = try Pty.open(80, 24);
    defer p.close();
    var t = try Tty.open(p.slave, p.slave);
    try t.write("nobody reads this");
    try p.write("rest of a paste\n");
    try std.testing.expect((try t.poll(1000)).input);
    t.close();
    var fds = [_]posix.pollfd{.{ .fd = p.slave, .events = posix.POLL.IN, .revents = 0 }};
    try std.testing.expectEqual(@as(usize, 0), try posix.poll(&fds, 0));
}
```

- [ ] **Step 4: Register both, the fuzz target and the test module**

```diff
diff --git a/build.zig b/build.zig
index bde3664..80ff4e7 100644
--- a/build.zig
+++ b/build.zig
@@ -59,8 +59,10 @@ pub fn build(b: *std.Build) void {
     const fuzz_seed = b.createModule(.{ .root_source_file = b.path("src/fuzz_seed.zig"), .target = target, .optimize = optimize });
     const fixtures = b.createModule(.{ .root_source_file = b.path("tests/fixtures/fixtures.zig"), .target = target, .optimize = optimize });
+    const pty = b.createModule(.{ .root_source_file = b.path("tests/e2e/pty.zig"), .target = target, .optimize = optimize });
     for ([_]*std.Build.Module{ exe_mod, test_mod }) |m| {
         m.addImport("fuzz_corpus", fuzz_corpus);
         m.addImport("fuzz_seed", fuzz_seed);
         m.addImport("fixtures", fixtures);
+        m.addImport("pty", pty);
     }
 
diff --git a/src/fuzz_targets.zig b/src/fuzz_targets.zig
index 412efa2..511cc93 100644
--- a/src/fuzz_targets.zig
+++ b/src/fuzz_targets.zig
@@ -23,3 +23,4 @@ test {
     _ = @import("tools/html_md.zig");
     _ = @import("shared/sanitize.zig");
+    _ = @import("ui/keys.zig");
 }
diff --git a/src/ui/ui.zig b/src/ui/ui.zig
index c0fc9fa..da746c7 100644
--- a/src/ui/ui.zig
+++ b/src/ui/ui.zig
@@ -6,3 +6,5 @@ test {
     _ = @import("style.zig");
     _ = @import("wrap.zig");
+    _ = @import("keys.zig");
+    _ = @import("tty.zig");
 }
diff --git a/tests/fuzz/targets.json b/tests/fuzz/targets.json
index a121f2e..320bf19 100644
--- a/tests/fuzz/targets.json
+++ b/tests/fuzz/targets.json
@@ -21,4 +21,5 @@
   {"name": "html_to_markdown", "module": "cx", "test": "fuzz: html_to_markdown", "iterations": 300000},
   {"name": "sse_frames", "module": "cx", "test": "fuzz: sse_frames", "iterations": 500000},
-  {"name": "sanitize_terminal", "module": "cx", "test": "fuzz: sanitize_terminal", "iterations": 300000}
+  {"name": "sanitize_terminal", "module": "cx", "test": "fuzz: sanitize_terminal", "iterations": 300000},
+  {"name": "key_decode", "module": "cx", "test": "fuzz: key_decode", "iterations": 300000}
 ] }
```

```bash
mkdir -p tests/fuzz/corpus/key_decode
printf '\033[200~a\033[20\033[201~\033[1;3D\303' > tests/fuzz/corpus/key_decode/cut_marker.txt
```

- [ ] **Step 5: Run the tests, then commit**

Run: `zig build test -Dtarget=x86_64-linux 2>&1 | grep 'src.*error:'`
Expected: no output. It compiles the tests for Linux; macOS cannot run them, so the command itself fails.

Run: `zig build test -Dtest-filter="ui." && zig build fuzz -Dfuzz-target=key_decode --fuzz=100K && task ci`
Expected: PASS

```bash
git add src tests build.zig && git commit -m "feat(ui): raw terminal, signals and key decoding"
```

### Task 6: The live region, checked by a terminal emulator

**Implements:** R5, R7 (painting); R31 in part (the emulator)

**Files:**
- Create: `tests/e2e/vt.zig`, `src/ui/live.zig`
- Modify: `src/ui/ui.zig`, `build.zig` (module `vt` and its own tests)

**Interfaces:**
- Consumes: `wrap.Row`, `style.writeSpans`, `width.unitAt` (Task 4), `tty.Size` (Task 5).
- Produces:
  - `live.Live.init(gpa, color: bool) Live`, `deinit()`, `frame(finished: []const Row, rows: []const Row, cursor: ?Cursor, size: Size) !?[]const u8`, `erase(size) ![]const u8`; `live.Cursor{ row, col }` counts from the region's first row. Rows must be wrapped to at most `size.cols - 1` columns and the region to at most `size.rows - 1` rows: `frame` does not cut them.
  - test module `vt`: `Vt.init(gpa, cols, rows, unit_at) !Vt`, `feed(bytes) !void`, `resize(cols, rows) !void`, `screen(gpa) ![]u8`, `all(gpa) ![]u8`, fields `row`, `col`, `cursor_shown`, `paste_mode`, `in_update`, `unexpected`, `raw: std.ArrayList(u8)`

- [ ] **Step 1: Create the emulator, `tests/e2e/vt.zig`, with its tests**

```zig
//! A small terminal emulator for tests: a screen with scrollback that re-wraps its lines when
//! the width changes, as kitty, Ghostty, iTerm2 and VTE do. Knows only the sequences cx may
//! write; any other one is counted in `unexpected`.
//!
//! Text at the end of the input waits for what follows, because the next piece may belong to
//! its last character. Every frame of cx ends in a sequence, so nothing waits for long.
const std = @import("std");

pub const Unit = struct { len: usize, cols: u2 };
/// How wide the character at an index is; the tests pass cx's own measure.
pub const UnitAt = *const fn (text: []const u8, index: usize) Unit;

const Cell = struct {
    bytes: [40]u8 = undefined,
    len: u8 = 0,
    /// 0: the second half of a wide character.
    cols: u2 = 1,
};
const Line = struct {
    cells: std.ArrayList(Cell) = .empty,
    /// The text goes on in the next line.
    wrapped: bool = false,
};

pub const Vt = struct {
    gpa: std.mem.Allocator,
    unit_at: UnitAt,
    cols: usize,
    rows: usize,
    /// Scrollback and screen. The screen is the last `rows` lines, or all if there are fewer.
    lines: std.ArrayList(Line) = .empty,
    top: usize = 0,
    /// On the screen, from 0.
    row: usize = 0,
    col: usize = 0,
    pending: std.ArrayList(u8) = .empty,
    /// Everything written so far.
    raw: std.ArrayList(u8) = .empty,

    cursor_shown: bool = true,
    paste_mode: bool = false,
    in_update: bool = false,
    unexpected: usize = 0,

    pub fn init(gpa: std.mem.Allocator, cols: usize, rows: usize, unit_at: UnitAt) !Vt {
        var v: Vt = .{ .gpa = gpa, .unit_at = unit_at, .cols = cols, .rows = rows };
        errdefer v.deinit();
        try v.fill();
        return v;
    }

    pub fn deinit(v: *Vt) void {
        for (v.lines.items) |*l| l.cells.deinit(v.gpa);
        v.lines.deinit(v.gpa);
        v.pending.deinit(v.gpa);
        v.raw.deinit(v.gpa);
    }

    pub fn feed(v: *Vt, bytes: []const u8) !void {
        try v.raw.appendSlice(v.gpa, bytes);
        try v.pending.appendSlice(v.gpa, bytes);
        var i: usize = 0;
        const p = v.pending.items;
        while (i < p.len) {
            const n = try v.one(p[i..]) orelse break;
            i += n;
        }
        v.pending.replaceRangeAssumeCapacity(0, i, "");
    }

    /// Handles what `p` starts with and returns its length; null: more bytes are needed.
    fn one(v: *Vt, p: []const u8) !?usize {
        switch (p[0]) {
            0x1b => {
                if (p.len < 2) return null;
                if (p[1] != '[') {
                    v.unexpected += 1;
                    return 2;
                }
                var end: usize = 2;
                while (end < p.len and p[end] < 0x40) end += 1;
                if (end == p.len) return null;
                try v.csi(p[2..end], p[end]);
                return end + 1;
            },
            '\r' => v.col = 0,
            '\n' => try v.lineFeed(),
            0x00...0x09, 0x0b, 0x0c, 0x0e...0x1a, 0x1c...0x1f, 0x7f => v.unexpected += 1,
            else => {
                // The run of text up to the next control byte.
                const run = for (p, 0..) |b, i| {
                    if (b < 0x20 or b == 0x7f) break p[0..i];
                } else return null;
                var i: usize = 0;
                while (i < run.len) {
                    const unit = v.unit_at(run, i);
                    try v.put(run[i..][0..unit.len], unit.cols);
                    i += unit.len;
                }
                return run.len;
            },
        }
        return 1;
    }

    fn csi(v: *Vt, params: []const u8, final: u8) !void {
        if (params.len > 0 and params[0] == '?') {
            const on = final == 'h';
            if (!on and final != 'l') {
                v.unexpected += 1;
                return;
            }
            const mode = std.fmt.parseInt(u32, params[1..], 10) catch 0;
            switch (mode) {
                25 => v.cursor_shown = on,
                2004 => v.paste_mode = on,
                2026 => v.in_update = on,
                else => v.unexpected += 1, // the alternate screen among them
            }
            return;
        }
        if (final == 'm') return;
        const n = if (params.len == 0) 0 else std.fmt.parseInt(usize, params, 10) catch {
            v.unexpected += 1;
            return;
        };
        switch (final) {
            'A' => v.row -|= @max(n, 1),
            'B' => v.row = @min(v.row + @max(n, 1), v.rows - 1),
            'C' => v.col = @min(v.col + @max(n, 1), v.cols - 1),
            'D' => v.col -|= @max(n, 1),
            'J' => {
                if (n != 0) {
                    v.unexpected += 1;
                    return;
                }
                v.cut(v.top + v.row, v.col);
                for (v.top + v.row + 1..v.lines.items.len) |i| v.cut(i, 0);
            },
            'K' => if (n == 0) v.cut(v.top + v.row, v.col) else {
                v.unexpected += 1;
            },
            else => v.unexpected += 1,
        }
    }

    fn cut(v: *Vt, line: usize, col: usize) void {
        const l = &v.lines.items[line];
        l.wrapped = false;
        if (col < l.cells.items.len) l.cells.items.len = col;
    }

    fn put(v: *Vt, text: []const u8, cols: u2) !void {
        if (cols == 0) return;
        if (v.col + cols > v.cols) {
            v.lines.items[v.top + v.row].wrapped = true;
            v.col = 0;
            try v.lineFeed();
        }
        const l = &v.lines.items[v.top + v.row];
        while (l.cells.items.len < v.col + cols) try l.cells.append(v.gpa, blank());
        var cell: Cell = .{ .len = @intCast(@min(text.len, 40)), .cols = cols };
        @memcpy(cell.bytes[0..cell.len], text[0..cell.len]);
        l.cells.items[v.col] = cell;
        if (cols == 2) l.cells.items[v.col + 1] = .{ .cols = 0 };
        v.col += cols;
    }

    fn blank() Cell {
        var c: Cell = .{ .len = 1 };
        c.bytes[0] = ' ';
        return c;
    }

    fn lineFeed(v: *Vt) !void {
        if (v.row + 1 < v.rows) {
            v.row += 1;
            return;
        }
        try v.lines.append(v.gpa, .{});
        v.top += 1;
    }

    fn fill(v: *Vt) !void {
        while (v.lines.items.len < v.top + v.rows) try v.lines.append(v.gpa, .{});
    }

    /// Changes the size and re-wraps all lines. The cursor stays on its character.
    pub fn resize(v: *Vt, cols: usize, rows: usize) !void {
        const at = v.top + v.row;
        // Empty lines below the cursor are not content.
        var used = v.lines.items.len;
        while (used > at + 1 and v.lines.items[used - 1].cells.items.len == 0) used -= 1;

        var new: std.ArrayList(Line) = .empty;
        var new_at: usize = 0;
        var new_col: usize = 0;
        var fresh = true;
        for (v.lines.items[0..used], 0..) |*l, i| {
            if (fresh) try new.append(v.gpa, .{});
            fresh = !l.wrapped;
            var x: usize = 0;
            // The cursor can stand past the text.
            const len = if (i == at) @max(l.cells.items.len, v.col + 1) else l.cells.items.len;
            while (x < len) {
                const cell = if (x < l.cells.items.len) l.cells.items[x] else blank();
                var to = &new.items[new.items.len - 1];
                if (to.cells.items.len + cell.cols > cols) {
                    to.wrapped = true;
                    try new.append(v.gpa, .{});
                    to = &new.items[new.items.len - 1];
                }
                if (i == at and (x == v.col or (cell.cols == 2 and x + 1 == v.col))) {
                    new_at = new.items.len - 1;
                    new_col = to.cells.items.len;
                }
                if (x < l.cells.items.len) {
                    try to.cells.append(v.gpa, cell);
                    if (cell.cols == 2) try to.cells.append(v.gpa, .{ .cols = 0 });
                }
                x += cell.cols;
            }
        }
        for (v.lines.items) |*l| l.cells.deinit(v.gpa);
        v.lines.deinit(v.gpa);
        v.lines = new;
        v.cols = cols;
        v.rows = rows;
        v.top = new.items.len -| rows;
        if (new_at < v.top) v.top = new_at;
        v.row = new_at - v.top;
        v.col = @min(new_col, cols - 1);
        // Lines below the screen would be lost, as in a real terminal.
        while (v.lines.items.len > v.top + rows) {
            var l = v.lines.pop().?;
            l.cells.deinit(v.gpa);
        }
        try v.fill();
    }

    /// The screen, one line per row, without spaces at the ends of rows. Caller owns it.
    pub fn screen(v: *const Vt, gpa: std.mem.Allocator) ![]u8 {
        return v.render(gpa, v.top, false);
    }

    /// Scrollback and screen, with wrapped lines joined and empty lines at the end cut.
    pub fn all(v: *const Vt, gpa: std.mem.Allocator) ![]u8 {
        const t = try v.render(gpa, 0, true);
        defer gpa.free(t);
        return gpa.dupe(u8, std.mem.trimEnd(u8, t, "\n"));
    }

    fn render(v: *const Vt, gpa: std.mem.Allocator, from: usize, join: bool) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        for (v.lines.items[from..]) |l| {
            const start = out.items.len;
            for (l.cells.items) |*c| try out.appendSlice(gpa, c.bytes[0..c.len]);
            if (join and l.wrapped) continue;
            while (out.items.len > start and out.items[out.items.len - 1] == ' ') out.items.len -= 1;
            try out.append(gpa, '\n');
        }
        return out.toOwnedSlice(gpa);
    }
};

// ---------------------------------------------------------------- tests

fn ascii(_: []const u8, _: usize) Unit {
    return .{ .len = 1, .cols = 1 };
}

fn expectScreen(v: *const Vt, want: []const u8) !void {
    const got = try v.screen(std.testing.allocator);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings(want, got);
}

test "text, scrolling, erasing, and a sequence cut in two" {
    var v = try Vt.init(std.testing.allocator, 5, 3, ascii);
    defer v.deinit();
    try v.feed("ab\r\ncdefgh\r\nxyz\x1b");
    try v.feed("[m");
    try expectScreen(&v, "cdefg\nh\nxyz\n");
    const all = try v.all(std.testing.allocator);
    defer std.testing.allocator.free(all);
    try std.testing.expectEqualStrings("ab\ncdefgh\nxyz", all);
    try v.feed("\x1b[2A\r\x1b[2C\x1b[J");
    try expectScreen(&v, "cd\n\n\n");
    try std.testing.expectEqual(@as(usize, 0), v.unexpected);
    try v.feed("\x1b[?1049h\x1b[2J\x1b]0;t\x07\x1b[1;3r\x07\x1b[m");
    try std.testing.expect(v.unexpected >= 5);
}

test "resize re-wraps lines and keeps the cursor on its character" {
    var v = try Vt.init(std.testing.allocator, 10, 3, ascii);
    defer v.deinit();
    try v.feed("one\r\nabcdefgh\r\nxy\x1b[A\r\x1b[6C\x1b[m");
    try v.resize(4, 3);
    try expectScreen(&v, "abcd\nefgh\nxy\n");
    try std.testing.expectEqual([2]usize{ 1, 2 }, .{ v.row, v.col });
    try v.resize(10, 4);
    try expectScreen(&v, "one\nabcdefgh\nxy\n\n");
    try std.testing.expectEqual([2]usize{ 1, 6 }, .{ v.row, v.col });
}
```

- [ ] **Step 2: Create `src/ui/live.zig`, with its tests**

```zig
//! The live region: the rows at the bottom that cx repaints. Finished rows are written above it
//! once and then belong to the terminal.
//!
//! `frame` returns bytes; the caller writes them. A region row never fills the terminal's last
//! column, so the terminal does not wrap one by itself. When the window changes its width, most
//! terminals wrap the old rows again; `Live` repeats that with the widths it remembers, to find
//! the region's first row.
const std = @import("std");
const style = @import("style.zig");
const width = @import("width.zig");
const Row = @import("wrap.zig").Row;
const Size = @import("tty.zig").Size;

pub const Cursor = struct { row: usize, col: usize };

pub const Live = struct {
    gpa: std.mem.Allocator,
    color: bool,
    out: std.Io.Writer.Allocating,
    /// The columns of each character of the painted rows; `ends` has the end of each row.
    cells: std.ArrayList(u8) = .empty,
    ends: std.ArrayList(usize) = .empty,
    cursor: Cursor = .{ .row = 0, .col = 0 },
    painted_cols: u16 = 0,
    /// The painted rows and cursor as bytes, to skip a frame that changes nothing.
    last: std.ArrayList(u8) = .empty,

    pub fn init(gpa: std.mem.Allocator, color: bool) Live {
        return .{ .gpa = gpa, .color = color, .out = .init(gpa) };
    }

    pub fn deinit(l: *Live) void {
        l.out.deinit();
        l.cells.deinit(l.gpa);
        l.ends.deinit(l.gpa);
        l.last.deinit(l.gpa);
        l.* = undefined;
    }

    /// What to write so that `finished` goes to the scrollback and `rows` is the region, or null
    /// when the screen already shows that. `rows` has at least one row; with a null `cursor` the
    /// cursor stays hidden. Valid until the next call.
    pub fn frame(l: *Live, finished: []const Row, rows: []const Row, cursor: ?Cursor, size: Size) !?[]const u8 {
        std.debug.assert(rows.len > 0);
        const w = &l.out.writer;

        l.out.clearRetainingCapacity();
        try l.body(w, rows, cursor);
        const same_place = l.painted_cols == size.cols;
        if (finished.len == 0 and same_place and std.mem.eql(u8, l.last.items, l.out.written())) return null;
        l.last.clearRetainingCapacity();
        try l.last.appendSlice(l.gpa, l.out.written());

        const up = l.rowsAbove(size);
        l.out.clearRetainingCapacity();
        try w.writeAll("\x1b[?2026h\x1b[?25l\r");
        if (up > 0) try w.print("\x1b[{d}A", .{up});
        try w.writeAll("\x1b[J");
        for (finished) |r| {
            try style.writeSpans(w, r.spans, l.color);
            try w.writeAll("\r\n");
        }
        try w.writeAll(l.last.items);
        try w.writeAll("\x1b[?2026l");

        try l.remember(rows);
        const at: Cursor = cursor orelse .{ .row = rows.len - 1, .col = 0 };
        l.cursor = at;
        l.painted_cols = size.cols;
        return l.out.written();
    }

    /// Removes the region and leaves the cursor where it began.
    pub fn erase(l: *Live, size: Size) ![]const u8 {
        const up = l.rowsAbove(size);
        l.out.clearRetainingCapacity();
        const w = &l.out.writer;
        try w.writeByte('\r');
        if (up > 0) try w.print("\x1b[{d}A", .{up});
        try w.writeAll("\x1b[J\x1b[?25h");
        l.ends.clearRetainingCapacity();
        l.cells.clearRetainingCapacity();
        l.last.clearRetainingCapacity();
        l.cursor = .{ .row = 0, .col = 0 };
        return l.out.written();
    }

    fn body(l: *Live, w: *std.Io.Writer, rows: []const Row, cursor: ?Cursor) !void {
        for (rows, 0..) |r, i| {
            if (i > 0) try w.writeAll("\r\n");
            try style.writeSpans(w, r.spans, l.color);
        }
        try w.writeByte('\r');
        const c = cursor orelse return;
        if (rows.len - 1 > c.row) try w.print("\x1b[{d}A", .{rows.len - 1 - c.row});
        if (c.col > 0) try w.print("\x1b[{d}C", .{c.col});
        try w.writeAll("\x1b[?25h");
    }

    fn remember(l: *Live, rows: []const Row) !void {
        l.cells.clearRetainingCapacity();
        l.ends.clearRetainingCapacity();
        for (rows) |r| {
            for (r.spans) |s| {
                var i: usize = 0;
                while (i < s.text.len) {
                    const unit = width.unitAt(s.text, i);
                    i += unit.len;
                    if (unit.cols > 0) try l.cells.append(l.gpa, unit.cols);
                }
            }
            try l.ends.append(l.gpa, l.cells.items.len);
        }
    }

    /// Rows from the region's first one to the cursor, on a terminal of this size.
    fn rowsAbove(l: *const Live, size: Size) usize {
        if (l.ends.items.len == 0) return 0;
        var n = l.cursor.row;
        if (size.cols != l.painted_cols) {
            n = 0;
            for (0..l.cursor.row) |r| n += wrappedAt(l.rowCells(r), size.cols, null);
            n += wrappedAt(l.rowCells(l.cursor.row), size.cols, l.cursor.col) - 1;
        }
        return @min(n, size.rows - 1);
    }

    fn rowCells(l: *const Live, row: usize) []const u8 {
        const start = if (row == 0) 0 else l.ends.items[row - 1];
        return l.cells.items[start..l.ends.items[row]];
    }
};

/// How many rows a line takes at `cols` columns: all of it, or up to the cursor at `until`.
fn wrappedAt(cells: []const u8, cols: u16, until: ?usize) usize {
    var rows: usize = 1;
    var x: usize = 0;
    var at: usize = 0;
    for (cells) |c| {
        if (until) |u| if (at >= u) break;
        if (x + c > cols) {
            rows += 1;
            x = 0;
        }
        x += c;
        at += c;
    }
    // The cursor stands on the cell after the text it was counted to.
    if (until != null and x + 1 > cols) rows += 1;
    return rows;
}

// ---------------------------------------------------------------- tests

const vt = @import("vt");
const shared = @import("../shared/shared.zig");
const wrap = @import("wrap.zig").wrap;

fn unitAt(text: []const u8, index: usize) vt.Unit {
    const u = width.unitAt(text, index);
    return .{ .len = u.len, .cols = u.cols };
}

const Screen = struct {
    arena: std.heap.ArenaAllocator,
    live: Live,
    term: vt.Vt,

    fn init(cols: u16, rows: u16) !Screen {
        return .{ .arena = .init(std.testing.allocator), .live = .init(std.testing.allocator, true), .term = try .init(std.testing.allocator, cols, rows, unitAt) };
    }
    fn deinit(s: *Screen) void {
        s.arena.deinit();
        s.live.deinit();
        s.term.deinit();
    }
    fn layout(s: *Screen, text: []const u8) ![]const Row {
        if (text.len == 0) return &.{};
        return wrap(s.arena.allocator(), &.{.{ .text = text }}, .{ .width = s.term.cols - 1 });
    }
    fn paint(s: *Screen, finished: []const u8, region: []const u8, cursor: ?Cursor) !bool {
        const size: Size = .{ .cols = @intCast(s.term.cols), .rows = @intCast(s.term.rows) };
        const bytes = try s.live.frame(try s.layout(finished), try s.layout(region), cursor, size) orelse return false;
        try s.term.feed(bytes);
        return true;
    }
    fn expect(s: *Screen, want: []const u8) !void {
        const got = try s.term.all(std.testing.allocator);
        defer std.testing.allocator.free(got);
        try std.testing.expectEqualStrings(want, got);
        try std.testing.expectEqual(@as(usize, 0), s.term.unexpected);
        try std.testing.expect(!s.term.in_update);
    }
};

test "R5: finished rows go above the region once, in order, also past the screen" {
    var s = try Screen.init(20, 5);
    defer s.deinit();
    try std.testing.expect(try s.paint("", "> \nfooter", .{ .row = 0, .col = 2 }));
    try s.expect(">\nfooter");
    try std.testing.expectEqual([2]usize{ 0, 2 }, .{ s.term.row, s.term.col });
    try std.testing.expect(!try s.paint("", "> \nfooter", .{ .row = 0, .col = 2 }));
    try std.testing.expect(try s.paint("1\n2\n3\n4", "open\n> x\nfooter", .{ .row = 1, .col = 3 }));
    try std.testing.expect(try s.paint("5", "> \nfooter", .{ .row = 0, .col = 2 }));
    try std.testing.expect(try s.paint("6", "> \nfooter", null));
    try std.testing.expect(!s.term.cursor_shown);
    try s.expect("1\n2\n3\n4\n5\n6\n>\nfooter");
    try s.term.feed(try s.live.erase(.{ .cols = 20, .rows = 5 }));
    try s.expect("1\n2\n3\n4\n5\n6");
    try std.testing.expect(s.term.cursor_shown);
}

test "R7: one region and all finished text after every change of width" {
    const region = "a reply that is still open 日本語日本語 and goes on e\u{301}👩‍💻\n> some typed text, quite long too\nfooter with a model name";
    const finished = "finished one\nfinished 日本語 two";
    for ([_]u16{ 100, 41, 40, 33, 25 }) |from| for ([_]u16{ 20, 21, 27, 40, 99, 120 }) |to| for ([_]usize{ 0, 7, 19 }) |col| {
        var s = try Screen.init(from, 30);
        defer s.deinit();
        errdefer std.debug.print("from {d} to {d}, cursor {d}\n", .{ from, to, col });
        _ = try s.paint(finished, region, null);
        const rows = try s.layout(region);
        _ = try s.paint("", region, .{ .row = rows.len / 2, .col = col });
        // Two changes before the next frame count as one.
        try s.term.resize(70, 30);
        try s.term.resize(to, 30);
        _ = try s.paint("", "> new\nfooter", .{ .row = 0, .col = 5 });
        try s.expect(finished ++ "\n> new\nfooter");
    };
}

test "a region that no longer fits does not move above the screen" {
    var s = try Screen.init(60, 6);
    defer s.deinit();
    _ = try s.paint("", shared.text.repeat("0123456789012345678901234567890123456789\n", 4) ++ "end", .{ .row = 4, .col = 0 });
    try s.term.resize(20, 6);
    _ = try s.paint("", "end", .{ .row = 0, .col = 0 });
    try std.testing.expectEqual([2]usize{ 0, 0 }, .{ s.term.row, s.term.col });
    try std.testing.expectEqual(@as(usize, 0), s.term.unexpected);
}
```

- [ ] **Step 3: Register them**

```diff
diff --git a/build.zig b/build.zig
index 80ff4e7..af5a4c9 100644
--- a/build.zig
+++ b/build.zig
@@ -60,4 +60,5 @@ pub fn build(b: *std.Build) void {
     const fixtures = b.createModule(.{ .root_source_file = b.path("tests/fixtures/fixtures.zig"), .target = target, .optimize = optimize });
     const pty = b.createModule(.{ .root_source_file = b.path("tests/e2e/pty.zig"), .target = target, .optimize = optimize });
+    const vt = b.createModule(.{ .root_source_file = b.path("tests/e2e/vt.zig"), .target = target, .optimize = optimize });
     for ([_]*std.Build.Module{ exe_mod, test_mod }) |m| {
         m.addImport("fuzz_corpus", fuzz_corpus);
@@ -65,4 +66,5 @@ pub fn build(b: *std.Build) void {
         m.addImport("fixtures", fixtures);
         m.addImport("pty", pty);
+        m.addImport("vt", vt);
     }
 
@@ -82,4 +84,5 @@ pub fn build(b: *std.Build) void {
     test_step.dependOn(&run_unit.step);
     test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "fuzz_seed", .root_module = fuzz_seed })).step);
+    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "vt", .root_module = vt })).step);
 
     const fuzz_mod = b.createModule(.{ .root_source_file = b.path("src/fuzz_targets.zig"), .target = target, .optimize = optimize });
diff --git a/src/ui/ui.zig b/src/ui/ui.zig
index da746c7..dfc9fb1 100644
--- a/src/ui/ui.zig
+++ b/src/ui/ui.zig
@@ -8,3 +8,4 @@ test {
     _ = @import("keys.zig");
     _ = @import("tty.zig");
+    _ = @import("live.zig");
 }
```

- [ ] **Step 4: Run the tests, then check that R7's test can fail**

Run: `zig build test`
Expected: PASS

Change `if (size.cols != l.painted_cols) {` in `rowsAbove` to `if (false) {` and run `zig build test -Dtest-filter=R7`.
Expected: FAIL in "R7: one region and all finished text after every change of width". Undo the change.

- [ ] **Step 5: Commit**

Run: `task ci`
Expected: PASS

```bash
git add src tests build.zig && git commit -m "feat(ui): the live region, tested against a terminal emulator"
```

### Task 7: Markdown and code colours

**Implements:** R17, R18, R30 in part

**Files:**
- Create: `src/ui/block_parse.zig`, `src/ui/highlight.zig`, `src/ui/markdown.zig`, `tests/fuzz/corpus/markdown_render/nested.txt`
- Modify: `src/ui/ui.zig`, `src/fuzz_targets.zig`, `tests/fuzz/targets.json`, `THIRD_PARTY_NOTICES.md` (table)

**Interfaces:**
- Consumes: `wrap.wrap`, `wrap.Row`, `style.Span`, `style.Style`, `width.columns`, `width.prefix` (Task 4).
- Produces:
  - `markdown.Stream.init(gpa)`, `deinit()`, `feed(arena, text, width, rows: *std.ArrayList(Row)) !void`, `finish(arena, width, rows) !void`, `open(arena, width) ![]const Row`, `reset()`. `text` is sanitized. `finish` also resets.
  - `highlight.find(label) ?*const Lang`, `highlight.highlight(arena, lang: ?*const Lang, state: *State, line) ![]const Span`, `highlight.State`

- [ ] **Step 1: Create `src/ui/block_parse.zig`, with its test**

```zig
// Ported from vercel-labs/fx src/core/agent/presentation/block_parse.zig (Apache-2.0).
//! What a line of markdown starts. Only the block types that `markdown.zig` renders.
const std = @import("std");

const blanks = " \t";

pub const CodeFence = struct {
    marker: u8,
    /// Number of marker characters in the run; a closing fence needs at least this many.
    run: usize,
    /// Leading spaces before the fence, stripped from the block's code lines.
    indent: usize,
};

pub fn isBlank(line: []const u8) bool {
    return std.mem.trim(u8, line, blanks).len == 0;
}

pub fn indentOf(line: []const u8) usize {
    return line.len - std.mem.trimStart(u8, line, blanks).len;
}

/// Parses an opening or closing fence of three or more backticks or tildes, allowing any
/// leading spaces so fences inside list items are recognized.
pub fn parseCodeFence(line: []const u8) ?CodeFence {
    const indent = indentOf(line);
    if (indent >= line.len) return null;
    const marker = line[indent];
    if (marker != '`' and marker != '~') return null;
    var i = indent;
    while (i < line.len and line[i] == marker) i += 1;
    const run = i - indent;
    if (run < 3) return null;
    // "```x```" is a code span, not a fence.
    if (marker == '`' and std.mem.indexOfScalar(u8, line[i..], '`') != null) return null;
    return .{ .marker = marker, .run = run, .indent = indent };
}

/// True when `line` closes a block opened by `open`: same marker, a run at least as long, and
/// nothing but whitespace after it.
pub fn closesCodeFence(line: []const u8, open: CodeFence) bool {
    const fence = parseCodeFence(line) orelse return false;
    if (fence.marker != open.marker or fence.run < open.run) return false;
    return isBlank(line[fence.indent + fence.run ..]);
}

pub fn codeFenceLanguage(line: []const u8, fence: CodeFence) []const u8 {
    const info = std.mem.trim(u8, line[fence.indent + fence.run ..], blanks);
    return info[0 .. std.mem.indexOfAny(u8, info, " \t{,") orelse info.len];
}

/// Strips up to `indent` leading spaces or tabs so code inside an indented list item renders
/// flush with the fence.
pub fn stripFenceIndent(line: []const u8, indent: usize) []const u8 {
    return line[@min(indent, indentOf(line))..];
}

pub const Header = struct { level: usize, content: []const u8 };

/// ATX heading: up to three leading spaces, one to six `#`, a space, then content with any
/// closing `#` run removed.
pub fn parseHeader(line: []const u8) ?Header {
    const start = indentOf(line);
    if (start > 3) return null;
    var level: usize = 0;
    while (level < 6 and start + level < line.len and line[start + level] == '#') level += 1;
    if (level == 0) return null;
    const marker_end = start + level;
    if (marker_end < line.len and line[marker_end] != ' ') return null;
    const content = std.mem.trim(u8, line[marker_end..], blanks);
    const open = std.mem.trimEnd(u8, content, "#");
    if (open.len == 0 or open.len == content.len) return .{ .level = level, .content = open };
    return .{ .level = level, .content = if (open[open.len - 1] == ' ') std.mem.trimEnd(u8, open, blanks) else content };
}

pub const ListItem = struct {
    indent: usize,
    /// The number with its `.` or `)`; empty for an unordered item.
    number: []const u8,
    content: []const u8,
};

/// Accepts `-`, `*` and `+` plus a literal bullet, and numbers of at most nine digits.
pub fn parseListItem(line: []const u8) ?ListItem {
    const indent = indentOf(line);
    const rest = line[indent..];
    if (rest.len == 0) return null;
    var len: usize = 0;
    if (rest[0] == '-' or rest[0] == '*' or rest[0] == '+') {
        len = 1;
    } else if (std.mem.startsWith(u8, rest, "•")) {
        len = "•".len;
    } else {
        while (len < rest.len and std.ascii.isDigit(rest[len])) len += 1;
        if (len == 0 or len > 9 or len == rest.len or (rest[len] != '.' and rest[len] != ')')) return null;
        len += 1;
    }
    if (len >= rest.len or (rest[len] != ' ' and rest[len] != '\t')) return null;
    return .{ .indent = indent, .number = if (std.ascii.isDigit(rest[0])) rest[0..len] else "", .content = std.mem.trimStart(u8, rest[len..], blanks) };
}

pub const Task = struct { done: bool, content: []const u8 };

pub fn parseTask(content: []const u8) ?Task {
    if (content.len < 4 or content[0] != '[' or content[2] != ']' or content[3] != ' ') return null;
    return switch (content[1]) {
        ' ' => .{ .done = false, .content = content[4..] },
        'x', 'X' => .{ .done = true, .content = content[4..] },
        else => null,
    };
}

/// The line without one `>` and the space after it, or null.
pub fn stripQuote(line: []const u8) ?[]const u8 {
    const rest = std.mem.trimStart(u8, line, " ");
    if (rest.len == 0 or rest[0] != '>') return null;
    return if (rest.len > 1 and rest[1] == ' ') rest[2..] else rest[1..];
}

pub fn isHorizontalRule(line: []const u8) bool {
    const trimmed = std.mem.trim(u8, line, blanks);
    if (trimmed.len < 3 or std.mem.indexOfScalar(u8, "-*_", trimmed[0]) == null) return false;
    var count: usize = 0;
    for (trimmed) |c| {
        if (c == trimmed[0]) count += 1 else if (c != ' ' and c != '\t') return false;
    }
    return count >= 3;
}

pub fn isPipeLine(line: []const u8) bool {
    for (line, 0..) |c, i| if (c == '|' and (i == 0 or line[i - 1] != '\\')) return true;
    return false;
}

/// The line between a table's head and its rows.
pub fn isSeparatorLine(line: []const u8) bool {
    var dash = false;
    for (line) |c| switch (c) {
        '-' => dash = true,
        '|', ':', ' ', '\t' => {},
        else => return false,
    };
    return dash and isPipeLine(line);
}

test "fences, headings, items, tasks, quotes, rules, tables" {
    const t = std.testing;
    const f = parseCodeFence("  ```zig title").?;
    try t.expectEqual(CodeFence{ .marker = '`', .run = 3, .indent = 2 }, f);
    try t.expectEqualStrings("zig", codeFenceLanguage("  ```zig title", f));
    try t.expect(closesCodeFence("````  ", f) and !closesCodeFence("``` x", f) and !closesCodeFence("~~~", f));
    try t.expect(parseCodeFence("```a```") == null and parseCodeFence("``") == null);
    try t.expectEqualStrings("Title", parseHeader("## Title ##").?.content);
    try t.expectEqualStrings("C#", parseHeader("# C#").?.content);
    try t.expect(parseHeader("#no") == null and parseHeader("#######") == null);
    try t.expectEqualStrings("12)", parseListItem("  12) x").?.number);
    try t.expectEqualStrings("x", parseListItem("* x").?.content);
    try t.expect(parseListItem("-x") == null and parseListItem("1.") == null and parseListItem("1234567890. x") == null);
    try t.expect(parseTask("[x] a").?.done and !parseTask("[ ] a").?.done and parseTask("[a] b") == null);
    try t.expectEqualStrings("> b", stripQuote("> > b").?);
    try t.expect(isHorizontalRule("- - -") and isHorizontalRule("***") and !isHorizontalRule("--") and !isHorizontalRule("-a-"));
    try t.expect(isSeparatorLine("|:--|--:|") and !isSeparatorLine("---") and !isSeparatorLine("| a |"));
    try t.expect(isPipeLine("a | b") and !isPipeLine("a \\| b"));
}
```

- [ ] **Step 2: Create `src/ui/highlight.zig`, with its tests**

```zig
// Ported from vercel-labs/fx src/core/agent/presentation/code_highlight_languages.zig (Apache-2.0).
//! Colours for code, line by line. The keyword lists come from fx; the tokenizer is cx's own,
//! because cx colours lines as they arrive.
const std = @import("std");
const style = @import("style.zig");
const Span = style.Span;
const Style = style.Style;

const keyword: Style = .{ .fg = .magenta };
const literal: Style = .{ .fg = .yellow };
const string: Style = .{ .fg = .green };
const comment: Style = .{ .fg = .gray };
const name: Style = .{ .fg = .blue };
const variable: Style = .{ .fg = .cyan };

const Kind = enum { code, json, yaml, shell, markdown, diff };

pub const Lang = struct {
    /// Word lists are separated by spaces.
    names: []const u8,
    kind: Kind = .code,
    line_comment: []const u8 = "",
    /// `/* */`
    block_comment: bool = false,
    quotes: []const u8 = "\"'",
    /// A quote whose string may go over lines.
    long_quote: []const u8 = "",
    keywords: []const u8 = "",
    literals: []const u8 = "true false null",
};

const langs = [_]Lang{
    .{ .names = "zig zon", .line_comment = "//", .literals = "true false null undefined", .keywords = "const var fn pub return if else while for switch struct enum union error try catch orelse and or comptime defer errdefer inline extern export packed test break continue unreachable anytype void usize u8 u16 u32 u64 i32 i64 bool type" },
    .{ .names = "rust rs", .line_comment = "//", .block_comment = true, .quotes = "\"", .literals = "true false None Some Ok Err", .keywords = "fn let mut pub struct enum impl trait use mod crate return if else match for in while loop break continue async await move where self Self super const static ref dyn unsafe as type" },
    .{ .names = "go golang", .line_comment = "//", .block_comment = true, .long_quote = "`", .literals = "true false nil iota", .keywords = "package import func var const type struct interface return if else for range switch case default go defer select chan map break continue fallthrough" },
    .{ .names = "ts js jsx tsx mjs cjs javascript typescript", .line_comment = "//", .block_comment = true, .long_quote = "`", .literals = "true false null undefined NaN", .keywords = "const let var function class interface type enum export import from default return if else for of in while do switch case break continue try catch finally throw async await new extends implements public private protected readonly static this typeof instanceof as yield delete void" },
    .{ .names = "python py python3", .line_comment = "#", .long_quote = "\"\"\" '''", .literals = "True False None", .keywords = "def class return if elif else for while in is not and or import from as try except finally with lambda async await pass raise yield match case break continue global nonlocal del assert" },
    .{ .names = "c h cpp c++ cc cxx hpp", .line_comment = "//", .block_comment = true, .literals = "true false NULL nullptr", .keywords = "auto break case char class const constexpr continue default delete do double else enum explicit extern float for friend goto if inline int long namespace new operator override private protected public return short signed sizeof static struct switch template this throw try catch typedef typename union unsigned using virtual void volatile while bool" },
    .{ .names = "json jsonc json5", .kind = .json, .line_comment = "//", .quotes = "\"" },
    .{ .names = "yaml yml", .kind = .yaml, .line_comment = "#", .literals = "true false null yes no on off" },
    .{ .names = "sh bash zsh shell console shellscript", .kind = .shell, .line_comment = "#", .literals = "", .keywords = "if then elif else fi for in while until do done case esac function return export local" },
    .{ .names = "md markdown mdx", .kind = .markdown },
    .{ .names = "diff patch", .kind = .diff },
};

pub fn find(label: []const u8) ?*const Lang {
    var buf: [16]u8 = undefined;
    if (label.len == 0 or label.len > buf.len) return null;
    const lower = std.ascii.lowerString(&buf, label);
    for (&langs) |*l| if (hasWord(l.names, lower)) return l;
    return null;
}

/// What a line leaves open for the next one.
pub const State = union(enum) { none, block_comment, long_string: []const u8 };

/// The spans of one line without its line break. They point into `line`.
pub fn highlight(arena: std.mem.Allocator, lang: ?*const Lang, state: *State, line: []const u8) ![]const Span {
    var t: Tokens = .{ .arena = arena, .line = line };
    const l = lang orelse {
        try t.put(line.len, .{});
        return t.spans.items;
    };
    switch (l.kind) {
        .diff => {
            const s: Style = if (line.len == 0) .{} else switch (line[0]) {
                '+' => .{ .fg = .green },
                '-' => .{ .fg = .red },
                '@' => .{ .fg = .cyan },
                else => .{},
            };
            try t.put(line.len, s);
        },
        .markdown => try markdown(&t),
        else => try code(&t, l, state),
    }
    return t.spans.items;
}

const Tokens = struct {
    arena: std.mem.Allocator,
    line: []const u8,
    at: usize = 0,
    spans: std.ArrayList(Span) = .empty,

    /// Styles everything up to `end`.
    fn put(t: *Tokens, end: usize, s: Style) !void {
        if (end <= t.at) return;
        const text = t.line[t.at..end];
        t.at = end;
        if (t.spans.items.len > 0) {
            const last = &t.spans.items[t.spans.items.len - 1];
            if (last.style.eql(s)) {
                last.text.len += text.len;
                return;
            }
        }
        try t.spans.append(t.arena, .{ .text = text, .style = s });
    }
    fn rest(t: *const Tokens) []const u8 {
        return t.line[t.at..];
    }
};

fn code(t: *Tokens, l: *const Lang, state: *State) !void {
    switch (state.*) {
        .none => {},
        .block_comment => {
            const end = std.mem.indexOf(u8, t.line, "*/") orelse return t.put(t.line.len, comment);
            try t.put(end + 2, comment);
        },
        .long_string => |q| {
            const end = closing(t.line, 0, q) orelse return t.put(t.line.len, string);
            try t.put(end, string);
        },
    }
    state.* = .none;

    // The next word is a command (shell).
    var command = l.kind == .shell;
    while (t.at < t.line.len) {
        const r = t.rest();
        const b = r[0];
        const after_blank = t.at == 0 or t.line[t.at - 1] == ' ' or t.line[t.at - 1] == '\t';
        if (l.line_comment.len > 0 and std.mem.startsWith(u8, r, l.line_comment) and (l.line_comment[0] != '#' or after_blank)) {
            return t.put(t.line.len, comment);
        }
        if (l.block_comment and std.mem.startsWith(u8, r, "/*")) {
            const end = std.mem.indexOfPos(u8, t.line, t.at + 2, "*/") orelse {
                state.* = .block_comment;
                return t.put(t.line.len, comment);
            };
            try t.put(end + 2, comment);
            continue;
        }
        if (longQuote(l, r)) |q| {
            const end = closing(t.line, t.at + q.len, q) orelse {
                state.* = .{ .long_string = q };
                return t.put(t.line.len, string);
            };
            try t.put(end, string);
            continue;
        }
        if (std.mem.indexOfScalar(u8, l.quotes, b) != null) {
            const end = closing(t.line, t.at + 1, r[0..1]) orelse t.line.len;
            const is_key = l.kind == .json and std.mem.startsWith(u8, std.mem.trimStart(u8, t.line[end..], " \t"), ":");
            try t.put(end, if (is_key) name else string);
            command = false;
            continue;
        }
        if (l.kind == .shell) {
            if (b == '$') {
                try t.put(t.at + variableLen(r), variable);
                command = std.mem.startsWith(u8, r, "$(");
                continue;
            }
            if (std.mem.indexOfScalar(u8, "|;&(", b) != null) {
                try t.put(t.at + 1, .{});
                command = true;
                continue;
            }
            if (b == '-' and after_blank) {
                try t.put(t.at + wordLen(r, "-"), literal);
                continue;
            }
        }
        if (std.ascii.isDigit(b)) {
            try t.put(t.at + wordLen(r, "."), if (l.kind == .shell) .{} else literal);
            command = false;
            continue;
        }
        if (std.ascii.isAlphabetic(b) or b == '_' or b == '@') {
            const len = 1 + wordLen(r[1..], if (l.kind == .shell) "-./" else if (l.kind == .yaml) "-" else "");
            const word = r[0..len];
            const after = r[len..];
            const s: Style = if (l.kind == .yaml and std.mem.startsWith(u8, after, ":") and (after.len == 1 or after[1] == ' '))
                name
            else if (hasWord(l.keywords, word) and (l.kind != .shell or command))
                keyword
            else if (hasWord(l.literals, word))
                literal
            else if (command or (l.kind == .code and std.mem.startsWith(u8, after, "(")))
                name
            else
                .{};
            try t.put(t.at + len, s);
            command = command and s.eql(keyword);
            continue;
        }
        if (b != ' ' and b != '\t') command = false;
        try t.put(t.at + 1, .{});
    }
}

fn markdown(t: *Tokens) !void {
    const trimmed = std.mem.trimStart(u8, t.line, " ");
    if (trimmed.len > 0 and trimmed[0] == '#') return t.put(t.line.len, keyword);
    if (trimmed.len > 0 and trimmed[0] == '>') return t.put(t.line.len, comment);
    if (trimmed.len > 1 and trimmed[1] == ' ' and std.mem.indexOfScalar(u8, "-*+", trimmed[0]) != null) try t.put(t.line.len - trimmed.len + 1, name);
    while (std.mem.indexOfScalarPos(u8, t.line, t.at, '`')) |open| {
        const close = std.mem.indexOfScalarPos(u8, t.line, open + 1, '`') orelse break;
        try t.put(open, .{});
        try t.put(close + 1, string);
    }
    try t.put(t.line.len, .{});
}

fn longQuote(l: *const Lang, r: []const u8) ?[]const u8 {
    var it = std.mem.tokenizeScalar(u8, l.long_quote, ' ');
    while (it.next()) |q| if (std.mem.startsWith(u8, r, q)) return q;
    return null;
}

/// The index after the next `q` that has no backslash before it.
fn closing(line: []const u8, from: usize, q: []const u8) ?usize {
    var i = from;
    while (i + q.len <= line.len) : (i += 1) {
        if (line[i] == '\\') i += 1 else if (std.mem.startsWith(u8, line[i..], q)) return i + q.len;
    }
    return null;
}

/// `$name`, `${name}`, `$1`, or the `$` alone.
fn variableLen(r: []const u8) usize {
    if (r.len < 2) return 1;
    if (r[1] == '{') return if (std.mem.indexOfScalar(u8, r, '}')) |e| e + 1 else r.len;
    if (std.mem.indexOfScalar(u8, "(?#@*!$", r[1]) != null) return 2;
    return 1 + wordLen(r[1..], "");
}

/// Letters, digits, `_` and `extra`.
fn wordLen(r: []const u8, extra: []const u8) usize {
    for (r, 0..) |b, i| if (!std.ascii.isAlphanumeric(b) and b != '_' and std.mem.indexOfScalar(u8, extra, b) == null) return i;
    return r.len;
}

fn hasWord(list: []const u8, word: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, list, ' ');
    while (it.next()) |w| if (std.mem.eql(u8, w, word)) return true;
    return false;
}

// ---------------------------------------------------------------- tests

test "R18: every language has at least two token classes and keeps the text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const cases = [_][2][]const u8{
        .{ "zig", "pub fn main() void { return 1; } // end" },
        .{ "rust", "let mut x = \"a\";" },
        .{ "go", "func main() { x := `raw` }" },
        .{ "ts", "const a = 'b';" },
        .{ "JS", "return null;" },
        .{ "python", "def f(): return None  # no" },
        .{ "c", "int x = 0x1F; /* y */" },
        .{ "cpp", "class A { bool b = true; };" },
        .{ "json", "{\"key\": \"value\", \"n\": 1}" },
        .{ "yaml", "key: \"value\" # why" },
        .{ "bash", "git commit -m \"x\" | grep $HOME" },
        .{ "markdown", "- some `code` here" },
        .{ "diff", "+a" },
    };
    for (cases) |c| {
        errdefer std.debug.print("language: {s}\n", .{c[0]});
        var st: State = .none;
        const spans = try highlight(arena.allocator(), find(c[0]).?, &st, c[1]);
        var classes: std.EnumSet(style.Color) = .empty;
        var at: usize = 0;
        for (spans) |s| {
            if (s.style.fg != .default) classes.insert(s.style.fg);
            try std.testing.expect(s.text.ptr == c[1].ptr + at);
            at += s.text.len;
        }
        try std.testing.expectEqual(c[1].len, at);
        try std.testing.expect(classes.count() >= @as(usize, if (std.mem.eql(u8, c[0], "diff")) 1 else 2));
    }
    var st: State = .none;
    const plain = try highlight(arena.allocator(), find("cobol"), &st, "MOVE 1 TO X");
    try std.testing.expect(plain.len == 1 and plain[0].style.eql(.{}));
}

test "comments and strings go on over lines" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var st: State = .none;
    _ = try highlight(a, find("c"), &st, "x /* a");
    try std.testing.expect(st == .block_comment);
    const mid = try highlight(a, find("c"), &st, "int b */ int c");
    try std.testing.expect(mid[0].style.eql(comment) and mid[2].style.eql(keyword) and st == .none);
    _ = try highlight(a, find("py"), &st, "x = '''a");
    const end = try highlight(a, find("py"), &st, "def ''' + 1");
    try std.testing.expectEqualStrings("def '''", end[0].text);
}
```

- [ ] **Step 3: Create `src/ui/markdown.zig`, with its tests.** In the fixtures, `{b:…}` is bold, `i` italic, `u` underline, `s` strikethrough, then the first three letters of the colour.

```zig
//! Markdown to rows, while it arrives.
//!
//! `Stream` works on whole lines, so its result does not depend on how the text was cut. A
//! block is finished when a line shows that it is: a blank line, the start of another block, or
//! the end of a table. Code is finished line by line. Takes sanitized text.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const bp = @import("block_parse.zig");
const highlight = @import("highlight.zig");
const style = @import("style.zig");
const width_mod = @import("width.zig");
const wrap_mod = @import("wrap.zig");
const Row = wrap_mod.Row;
const Span = style.Span;
const Style = style.Style;

/// A block that grows over this is ended, and so is a line.
pub const max_block_bytes = 64 << 10;
/// Quotes in quotes, and emphasis in emphasis, beyond this are shown as text.
const max_depth = 8;

const faint: Style = .{ .fg = .gray };
const code_style: Style = .{ .fg = .cyan };

const Kind = enum { none, paragraph, item, quote, table_head, table, code, heading, rule };

pub const Stream = struct {
    gpa: std.mem.Allocator,
    /// The open block's lines, each with its `\n`, then the line that is not complete yet.
    buf: std.ArrayList(u8) = .empty,
    line_start: usize = 0,
    /// Up to here the open line has no `\n`.
    searched: usize = 0,
    kind: Kind = .none,
    /// The block finished last, to decide on the space before the next.
    previous: Kind = .none,
    blank_before: bool = false,
    fence: bp.CodeFence = undefined,
    lang: ?*const highlight.Lang = null,
    code_state: highlight.State = .none,
    depth: usize = 0,

    const Out = struct { arena: std.mem.Allocator, width: usize, rows: *std.ArrayList(Row) };

    pub fn init(gpa: std.mem.Allocator) Stream {
        return .{ .gpa = gpa };
    }
    pub fn deinit(s: *Stream) void {
        s.buf.deinit(s.gpa);
    }

    /// Drops the open block and starts over.
    pub fn reset(s: *Stream) void {
        s.buf.clearRetainingCapacity();
        s.* = .{ .gpa = s.gpa, .buf = s.buf, .depth = s.depth };
    }

    /// Adds `text` and appends the rows of every block that is now finished. The rows live in
    /// `arena` and have at most `width` columns.
    pub fn feed(s: *Stream, arena: std.mem.Allocator, text: []const u8, width: usize, rows: *std.ArrayList(Row)) std.mem.Allocator.Error!void {
        const out: Out = .{ .arena = arena, .width = width, .rows = rows };
        var left = text;
        while (left.len > 0) {
            // No more than one line's limit at a time, so that the cut below is always the same.
            const room = max_block_bytes + 1 - (s.buf.items.len - s.line_start);
            const n = @min(left.len, room);
            try s.buf.appendSlice(s.gpa, left[0..n]);
            left = left[n..];
            try s.lines(out);
        }
    }

    /// The text is complete: the open block is finished as it is.
    pub fn finish(s: *Stream, arena: std.mem.Allocator, width: usize, rows: *std.ArrayList(Row)) std.mem.Allocator.Error!void {
        const out: Out = .{ .arena = arena, .width = width, .rows = rows };
        if (s.buf.items.len > s.line_start) {
            try s.buf.append(s.gpa, '\n');
            try s.lines(out);
        }
        try s.end(out);
        s.reset();
    }

    /// The open block as it looks so far.
    pub fn open(s: *const Stream, arena: std.mem.Allocator, width: usize) ![]const Row {
        var rows: std.ArrayList(Row) = .empty;
        if (s.buf.items.len == 0) return rows.items;
        var copy = s.*;
        copy.gpa = arena;
        copy.buf = try s.buf.clone(arena);
        try copy.finish(arena, width, &rows);
        return rows.items;
    }

    /// Handles every complete line of `buf`.
    fn lines(s: *Stream, out: Out) !void {
        while (true) {
            const from = @max(s.searched, s.line_start);
            const nl = std.mem.indexOfScalarPos(u8, s.buf.items, from, '\n') orelse {
                s.searched = s.buf.items.len;
                if (s.buf.items.len - s.line_start <= max_block_bytes) return;
                // Too long for one line: end it at a character.
                var cut = s.line_start + max_block_bytes;
                while (s.buf.items[cut] & 0xc0 == 0x80) cut -= 1;
                try s.buf.insert(s.gpa, cut, '\n');
                s.searched = cut;
                continue;
            };
            try s.line(out, nl);
            s.searched = s.line_start;
        }
    }

    /// The line from `line_start` to the `\n` at `nl` is complete. Afterwards `buf` starts with
    /// the open block, and `line_start` is after it.
    fn line(s: *Stream, out: Out, nl: usize) !void {
        const l = s.buf.items[s.line_start..nl];
        if (s.kind == .code) {
            if (bp.closesCodeFence(l, s.fence)) {
                s.previous = .code;
                s.kind = .none;
            } else try s.codeLine(out, bp.stripFenceIndent(l, s.fence.indent));
            return s.drop(nl + 1);
        }
        const starts = s.startOf(l);
        const goes_on = switch (s.kind) {
            .paragraph => starts == .paragraph or starts == .table_head,
            .item => starts == .paragraph or starts == .table_head,
            .quote => starts == .quote,
            .table_head => bp.isSeparatorLine(l) or starts == .paragraph or starts == .table_head,
            .table => bp.isPipeLine(l),
            else => false,
        };
        if (goes_on) {
            if (s.kind == .table_head) s.kind = if (bp.isSeparatorLine(l)) .table else .paragraph;
            s.line_start = nl + 1;
            if (s.line_start >= max_block_bytes) try s.end(out);
            return;
        }
        const line_len = nl + 1 - s.line_start;
        if (s.kind != .none) try s.end(out); // `buf` now starts with this line
        const this = s.buf.items[0 .. line_len - 1];
        switch (starts) {
            .none => s.blank_before = true,
            .code => {
                s.fence = bp.parseCodeFence(this).?;
                s.lang = highlight.find(bp.codeFenceLanguage(this, s.fence));
                s.code_state = .none;
                try s.space(out, .code);
                s.kind = .code;
            },
            .heading, .rule => {
                s.kind = starts;
                s.line_start = line_len;
                return s.end(out);
            },
            else => {
                s.kind = starts;
                s.line_start = line_len;
                if (line_len >= max_block_bytes) try s.end(out);
                return;
            },
        }
        s.drop(line_len);
    }

    fn startOf(s: *const Stream, l: []const u8) Kind {
        if (bp.isBlank(l)) return .none;
        if (bp.parseCodeFence(l) != null) return .code;
        if (bp.parseHeader(l) != null) return .heading;
        if (bp.isHorizontalRule(l)) return .rule;
        if (bp.parseListItem(l) != null) return .item;
        if (s.depth < max_depth and bp.stripQuote(l) != null) return .quote;
        if (bp.isPipeLine(l)) return .table_head;
        return .paragraph;
    }

    fn drop(s: *Stream, n: usize) void {
        s.buf.replaceRangeAssumeCapacity(0, n, "");
        s.line_start = 0;
    }

    /// Renders the open block and removes it from `buf`.
    fn end(s: *Stream, out: Out) !void {
        const kind = s.kind;
        s.kind = .none;
        if (kind == .none or kind == .code) return s.drop(s.line_start);
        const text = try out.arena.dupe(u8, std.mem.trimEnd(u8, s.buf.items[0..s.line_start], "\n"));
        s.drop(s.line_start);
        try s.space(out, kind);
        try s.render(out, kind, text);
        s.previous = kind;
    }

    /// One empty row between blocks, but none between list items that follow each other.
    fn space(s: *Stream, out: Out, kind: Kind) !void {
        const tight = !s.blank_before and s.previous != .heading and kind != .heading and
            s.previous != .code and kind != .code and s.previous != .table and kind != .table;
        s.blank_before = false;
        if (s.previous == .none or tight) return;
        try out.rows.append(out.arena, .{ .spans = &.{}, .cols = 0 });
    }

    fn render(s: *Stream, out: Out, kind: Kind, text: []const u8) !void {
        const a = out.arena;
        switch (kind) {
            .none, .code => unreachable,
            .rule => {
                const line_text = "────────────────────────────────────────";
                try out.rows.append(a, .{ .spans = try a.dupe(Span, &.{.{ .text = width_mod.prefix(line_text, out.width), .style = faint }}), .cols = @min(40, out.width) });
            },
            .heading => {
                const h = bp.parseHeader(text).?;
                try emit(out, try inlines(a, h.content, .{ .bold = true, .underline = h.level == 1 }), &.{}, &.{});
            },
            .paragraph, .table_head => {
                // A paragraph of a list item keeps its place under the item.
                const indent = if (s.previous == .item) @min(bp.indentOf(text), 12) else 0;
                const pre = try spaces(a, indent);
                try emit(out, try inlines(a, try joined(a, text), .{}), pre, pre);
            },
            .item => {
                const item = bp.parseListItem(text).?;
                const task = bp.parseTask(item.content);
                const indent = (try spaces(a, @min(item.indent, 12)))[0].text;
                const marker = if (item.number.len > 0) item.number else "•";
                const box = if (task) |t| (if (t.done) "[x] " else "[ ] ") else "";
                const first = try a.dupe(Span, &.{ .{ .text = indent }, .{ .text = try std.fmt.allocPrint(a, "{s} {s}", .{ marker, box }), .style = faint } });
                const rest = try spaces(a, indent.len + width_mod.columns(first[1].text));
                const content = if (task) |t| t.content else item.content;
                try emit(out, try inlines(a, try joined(a, content), .{}), first, rest);
            },
            .quote => {
                var inner: std.ArrayList(u8) = .empty;
                var it = std.mem.splitScalar(u8, text, '\n');
                while (it.next()) |l| {
                    try inner.appendSlice(a, bp.stripQuote(l) orelse l);
                    try inner.append(a, '\n');
                }
                var sub: Stream = .{ .gpa = a, .depth = s.depth + 1 };
                var rows: std.ArrayList(Row) = .empty;
                const bar = out.width >= 4;
                const w = if (bar) out.width - 2 else out.width;
                try sub.feed(a, inner.items, w, &rows);
                try sub.finish(a, w, &rows);
                for (rows.items) |r| try out.rows.append(a, if (bar) .{ .spans = try std.mem.concat(a, Span, &.{ &.{.{ .text = "│ ", .style = faint }}, r.spans }), .cols = r.cols + 2 } else r);
            },
            .table => try table(out, text),
        }
    }

    fn codeLine(s: *Stream, out: Out, l: []const u8) !void {
        const text = try out.arena.dupe(u8, l);
        const pre = try spaces(out.arena, 2 + @min(s.fence.indent, 12));
        const spans = try highlight.highlight(out.arena, s.lang, &s.code_state, text);
        try out.rows.appendSlice(out.arena, try wrap_mod.wrap(out.arena, spans, .{ .width = out.width, .first = pre, .rest = pre, .mode = .exact }));
    }
};

fn emit(out: Stream.Out, spans: []const Span, first: []const Span, rest: []const Span) !void {
    try out.rows.appendSlice(out.arena, try wrap_mod.wrap(out.arena, spans, .{ .width = out.width, .first = first, .rest = rest }));
}

fn spaces(a: std.mem.Allocator, n: usize) ![]const Span {
    const text = try a.alloc(u8, n);
    @memset(text, ' ');
    return a.dupe(Span, &.{.{ .text = text }});
}

/// The lines of a paragraph as one: a line break stays only after two spaces or a backslash.
fn joined(a: std.mem.Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| {
        const trimmed = std.mem.trim(u8, l, " \t");
        if (it.peek() == null) {
            try out.appendSlice(a, trimmed);
        } else if (std.mem.endsWith(u8, trimmed, "\\") and !std.mem.endsWith(u8, trimmed, "\\\\")) {
            try out.appendSlice(a, trimmed[0 .. trimmed.len - 1]);
            try out.append(a, '\n');
        } else {
            try out.appendSlice(a, trimmed);
            try out.append(a, if (std.mem.endsWith(u8, l, "  ")) '\n' else ' ');
        }
    }
    return out.items;
}

// ---------------------------------------------------------------- tables

const Cell = struct { spans: []const Span, cols: usize };

fn table(out: Stream.Out, text: []const u8) !void {
    const a = out.arena;
    var rows: std.ArrayList([]const Cell) = .empty;
    var aligns: []const []const u8 = &.{};
    var columns: usize = 0;
    var it = std.mem.splitScalar(u8, text, '\n');
    var n: usize = 0;
    while (it.next()) |l| : (n += 1) {
        const texts = try cellTexts(a, l);
        if (n == 1) {
            aligns = texts;
            continue;
        }
        const cells = try a.alloc(Cell, texts.len);
        for (texts, cells) |t, *c| {
            const spans = try inlines(a, t, .{ .bold = n == 0 });
            var cols: usize = 0;
            for (spans) |s| cols += width_mod.columns(s.text);
            c.* = .{ .spans = spans, .cols = cols };
        }
        columns = @max(columns, cells.len);
        try rows.append(a, cells);
    }
    // Columns are two apart. Too many for the width: show the source.
    const gap = 2;
    if (columns == 0 or columns * (3 + gap) > out.width + gap) {
        return out.rows.appendSlice(a, try wrap_mod.wrap(a, &.{.{ .text = text }}, .{ .width = out.width }));
    }
    const widths = try a.alloc(usize, columns);
    @memset(widths, 1);
    for (rows.items) |cells| for (cells, widths[0..cells.len]) |c, *w| {
        w.* = @max(w.*, c.cols);
    };
    shrink(widths, out.width - (columns - 1) * gap);

    for (rows.items, 0..) |cells, r| {
        const wrapped = try a.alloc([]const Row, cells.len);
        var height: usize = 1;
        for (cells, wrapped, widths[0..cells.len]) |c, *w, cols| {
            w.* = try wrap_mod.wrap(a, c.spans, .{ .width = cols });
            height = @max(height, w.len);
        }
        for (0..height) |h| {
            var spans: std.ArrayList(Span) = .empty;
            var at: usize = 0;
            var target: usize = 0;
            for (wrapped, 0..) |lines, c| {
                if (h < lines.len) {
                    const spare = widths[c] -| lines[h].cols;
                    const al = if (c < aligns.len) aligns[c] else "";
                    const right = std.mem.endsWith(u8, al, ":");
                    const left = if (!right) 0 else if (std.mem.startsWith(u8, al, ":")) spare / 2 else spare;
                    if (lines[h].cols > 0) {
                        try spans.appendSlice(a, try spaces(a, target + left - at));
                        try spans.appendSlice(a, lines[h].spans);
                        at = target + left + lines[h].cols;
                    }
                }
                target += widths[c] + gap;
            }
            try out.rows.append(a, .{ .spans = spans.items, .cols = at });
        }
        if (r > 0) continue;
        var total: usize = (columns - 1) * gap;
        for (widths) |w| total += w;
        const bar = try a.alloc([3]u8, total);
        @memset(bar, "─".*);
        try out.rows.append(a, .{ .spans = try a.dupe(Span, &.{.{ .text = std.mem.sliceAsBytes(bar), .style = faint }}), .cols = total });
    }
}

/// Takes columns from the widest until the sum fits.
fn shrink(widths: []usize, room: usize) void {
    while (true) {
        var sum: usize = 0;
        var widest: usize = 0;
        var second: usize = 0;
        for (widths, 0..) |w, i| {
            sum += w;
            if (w > widths[widest]) widest = i;
        }
        if (sum <= room) return;
        for (widths, 0..) |w, i| if (i != widest) {
            second = @max(second, w);
        };
        const least = if (second < widths[widest]) second else widths[widest] - 1;
        widths[widest] = @max(least, widths[widest] -| (sum - room));
    }
}

fn cellTexts(a: std.mem.Allocator, l: []const u8) ![]const []const u8 {
    var t = std.mem.trim(u8, l, " \t");
    if (std.mem.startsWith(u8, t, "|")) t = t[1..];
    if (std.mem.endsWith(u8, t, "|") and !std.mem.endsWith(u8, t, "\\|")) t = t[0 .. t.len - 1];
    var cells: std.ArrayList([]const u8) = .empty;
    var start: usize = 0;
    for (t, 0..) |c, i| if (c == '|' and (i == 0 or t[i - 1] != '\\')) {
        try cells.append(a, std.mem.trim(u8, t[start..i], " \t"));
        start = i + 1;
    };
    try cells.append(a, std.mem.trim(u8, t[start..], " \t"));
    return cells.items;
}

// ---------------------------------------------------------------- text inside a block

/// Emphasis, code, links and escapes of one block. Linear in the length of `text` for a fixed
/// `max_depth`: a search that failed is not repeated.
fn inlines(a: std.mem.Allocator, text: []const u8, base: Style) ![]const Span {
    var p: Inline = .{ .arena = a, .text = text, .mark = try a.alloc(u32, text.len) };
    p.markLiterals();
    try p.range(0, text.len, base, 0);
    return p.spans.items;
}

const Inline = struct {
    arena: std.mem.Allocator,
    text: []const u8,
    /// For each byte: 0 plain; 1 a backslash that escapes the next one; else the end of the
    /// code span or address that starts here.
    mark: []u32,
    spans: std.ArrayList(Span) = .empty,

    const max_ticks = 16;
    const max_link_text = 1000;
    const max_link_url = 2000;

    fn markLiterals(p: *Inline) void {
        @memset(p.mark, 0);
        const t = p.text;
        // Run lengths that have no closing run in the rest of the text.
        var unclosed: [max_ticks + 1]bool = @splat(false);
        var i: usize = 0;
        while (i < t.len) {
            if (t[i] == '\\' and i + 1 < t.len and isPunctuation(t[i + 1])) {
                p.mark[i] = 1;
                i += 2;
            } else if (t[i] == '`') {
                const n = run(t, i);
                if (n <= max_ticks and !unclosed[n]) {
                    if (closingRun(t, i + n, n)) |close| {
                        p.mark[i] = @intCast(close + n);
                        i = close + n;
                        continue;
                    }
                    unclosed[n] = true;
                }
                i += n;
            } else if (std.mem.startsWith(u8, t[i..], "http://") or std.mem.startsWith(u8, t[i..], "https://")) {
                const end = std.mem.indexOfAnyPos(u8, t, i, " \n\t<>)]`\"") orelse t.len;
                p.mark[i] = @intCast(end);
                i = end;
            } else i += 1;
        }
    }

    fn isPunctuation(b: u8) bool {
        return b > ' ' and b < 0x7f and !std.ascii.isAlphanumeric(b);
    }

    fn closingRun(t: []const u8, from: usize, n: usize) ?usize {
        var i = from;
        while (std.mem.indexOfScalarPos(u8, t, i, '`')) |at| {
            const len = run(t, at);
            if (len == n) return at;
            i = at + len;
        }
        return null;
    }

    fn run(t: []const u8, at: usize) usize {
        var n: usize = 1;
        while (at + n < t.len and t[at + n] == t[at]) n += 1;
        return n;
    }

    fn put(p: *Inline, from: usize, to: usize, s: Style) !void {
        if (to > from) try p.spans.append(p.arena, .{ .text = p.text[from..to], .style = s });
    }

    fn range(p: *Inline, start: usize, end: usize, s: Style, depth: usize) std.mem.Allocator.Error!void {
        const t = p.text;
        var plain = start;
        var i = start;
        // Emphasis marks with no closing mark in the rest of this range: * ** _ __ ~~
        var unclosed: [5]bool = @splat(false);
        while (i < end) {
            const m = p.mark[i];
            if (m == 1) {
                try p.put(plain, i, s);
                plain = i + 1;
                i += 2;
                continue;
            }
            if (m > 1) {
                if (t[i] == '`' and m <= end) {
                    try p.put(plain, i, s);
                    const n = run(t, i);
                    var from = i + n;
                    var to = m - n;
                    // "`` `a` ``" has spaces around it to keep the ticks apart.
                    if (to - from > 2 and t[from] == ' ' and t[to - 1] == ' ') {
                        from += 1;
                        to -= 1;
                    }
                    try p.put(from, to, s.with(code_style));
                    plain = m;
                }
                i = @min(m, end);
                continue;
            }
            switch (t[i]) {
                '*', '_', '~' => {
                    const n = run(t, i);
                    const want: usize = if (n >= 2) 2 else 1;
                    const slot: usize = switch (t[i]) {
                        '*' => want - 1,
                        '_' => want + 1,
                        else => 4,
                    };
                    if (depth < max_depth and !unclosed[slot] and (t[i] != '~' or n == 2) and opens(t, i, n, end)) {
                        if (p.closer(i + want, end, t[i], want)) |close| {
                            try p.put(plain, i, s);
                            const over: Style = if (t[i] == '~') .{ .strike = true } else if (want == 2) .{ .bold = true } else .{ .italic = true };
                            try p.range(i + want, close, s.with(over), depth + 1);
                            i = close + want;
                            plain = i;
                            continue;
                        }
                        unclosed[slot] = true;
                    }
                    i += n;
                },
                '[', '!' => {
                    if (p.link(i, end)) |l| {
                        try p.put(plain, i, s);
                        if (depth < max_depth) try p.range(l.text[0], l.text[1], s.with(.{ .underline = true }), depth + 1) else try p.put(l.text[0], l.text[1], s);
                        if (l.url[1] > l.url[0] and !std.mem.eql(u8, t[l.text[0]..l.text[1]], t[l.url[0]..l.url[1]])) {
                            try p.spans.append(p.arena, .{ .text = " (", .style = faint });
                            try p.put(l.url[0], l.url[1], faint);
                            try p.spans.append(p.arena, .{ .text = ")", .style = faint });
                        }
                        i = l.end;
                        plain = i;
                    } else i += 1;
                },
                else => i += 1,
            }
        }
        try p.put(plain, end, s);
    }

    fn opens(t: []const u8, i: usize, n: usize, end: usize) bool {
        if (i + n >= end or std.ascii.isWhitespace(t[i + n])) return false;
        return t[i] != '_' or i == 0 or !std.ascii.isAlphanumeric(t[i - 1]);
    }

    /// Where `want` marks `c` close what opened before `from`.
    fn closer(p: *const Inline, from: usize, end: usize, c: u8, want: usize) ?usize {
        const t = p.text;
        var i = from;
        while (i < end) {
            if (p.mark[i] == 1) {
                i += 2;
            } else if (p.mark[i] > 1) {
                i = p.mark[i];
            } else if (t[i] != c) {
                i += 1;
            } else {
                const n = @min(run(t, i), end - i);
                const fits = if (want == 2) n >= 2 else n != 2;
                const after = i + n >= t.len or !std.ascii.isAlphanumeric(t[i + n]);
                if (fits and i > from and !std.ascii.isWhitespace(t[i - 1]) and (c != '_' or after)) return i + n - want;
                i += n;
            }
        }
        return null;
    }

    const Link = struct { text: [2]usize, url: [2]usize, end: usize };

    /// `[text](url)` or `![text](url)` at `at`.
    fn link(p: *const Inline, at: usize, end: usize) ?Link {
        const t = p.text;
        const open = if (t[at] == '!') at + 1 else at;
        if (open >= end or t[open] != '[') return null;
        var nested: usize = 0;
        var i = open + 1;
        const close = while (i < @min(end, open + max_link_text)) : (i += 1) {
            if (p.mark[i] == 1) i += 1 else if (t[i] == '[') nested += 1 else if (t[i] == ']') {
                if (nested == 0) break i;
                nested -= 1;
            }
        } else return null;
        if (close + 1 >= end or t[close + 1] != '(') return null;
        i = close + 2;
        nested = 0;
        const last = while (i < @min(end, close + max_link_url)) : (i += 1) {
            if (t[i] == '(') nested += 1 else if (t[i] == ')') {
                if (nested == 0) break i;
                nested -= 1;
            } else if (t[i] == '\n') return null;
        } else return null;
        // A title after the address is left out.
        const url_end = std.mem.indexOfScalarPos(u8, t[0..last], close + 2, ' ') orelse last;
        return .{ .text = .{ open + 1, close }, .url = .{ close + 2, url_end }, .end = last + 1 };
    }
};

// ---------------------------------------------------------------- tests

/// Rows as text: `{b:…}` marks a style, for tests.
fn show(gpa: std.mem.Allocator, pieces: []const []const u8, width: usize) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var s = Stream.init(gpa);
    defer s.deinit();
    var rows: std.ArrayList(Row) = .empty;
    for (pieces) |p| try s.feed(arena.allocator(), p, width, &rows);
    try s.finish(arena.allocator(), width, &rows);
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    for (rows.items) |r| {
        var cols: usize = 0;
        for (r.spans) |sp| {
            cols += width_mod.columns(sp.text);
            const st = sp.style;
            const marks = [_]struct { bool, []const u8 }{ .{ st.bold, "b" }, .{ st.italic, "i" }, .{ st.underline, "u" }, .{ st.strike, "s" } };
            var styled = st.fg != .default;
            for (marks) |m| styled = styled or m[0];
            if (!styled) {
                try out.writer.writeAll(sp.text);
                continue;
            }
            try out.writer.writeByte('{');
            for (marks) |m| if (m[0]) try out.writer.writeAll(m[1]);
            if (st.fg != .default) try out.writer.writeAll(@tagName(st.fg)[0..3]);
            try out.writer.print(":{s}}}", .{sp.text});
        }
        if (cols != r.cols or cols > width) return error.WrongWidth;
        try out.writer.writeByte('\n');
    }
    return out.toOwnedSlice();
}

const fixtures = [_][2][]const u8{
    .{ "# One\ntext *a* **b** ***c*** _d_ ~~e~~ `f*g*`\n## Two ##", "{bu:One}\n\ntext {i:a} {b:b} {bi:c} {i:d} {s:e} {cya:f*g*}\n\n{b:Two}\n" },
    .{ "one\ntwo  \nthree\\\nfour\n\nfive", "one two\nthree\nfour\n\nfive\n" },
    .{ "see [the docs](http://x.y/a_b_c \"t\") and https://z.w/_q_ or [http://a](http://a)", "see {u:the docs}{gra: (}{gra:http://x.y/a_b_c}{gra:)} and https://z.w/_q_ or {u:http://a}\n" },
    .{ "snake_case_name 2 * 3 * 4 \\*no\\* **open `a ** b`", "snake_case_name 2 * 3 * 4 *no* **open {cya:a ** b}\n" },
    .{ "- a\n- b\n  more\n  - c\n\n1. x\n2) y\n- [ ] t\n- [x] d", "{gra:• }a\n{gra:• }b more\n  {gra:• }c\n\n{gra:1. }x\n{gra:2) }y\n{gra:• [ ] }t\n{gra:• [x] }d\n" },
    .{ "> a **b**\n> - c\n> > d\n\ne", "{gra:│ }a {b:b}\n{gra:│ }{gra:• }c\n{gra:│ }{gra:│ }d\n\ne\n" },
    .{ "a\n\n---\nb", "a\n\n{gra:────────────────────────────────────────}\nb\n" },
    .{ "```zig\nconst a = 1;\n\n  x\n```\nafter", "  {mag:const} a = {yel:1};\n  \n    x\n\nafter\n" },
    .{ "- i\n  ```\n  code\n    in\n  ```", "{gra:• }i\n\n    code\n      in\n" },
    .{ "```\nnever closed\n", "  never closed\n" },
    .{ "| a | bb |\n|--:|:-:|\n| 1 | `x` |\n| 22 | a\\|b |\nend", " {b:a}  {b:bb}\n{gra:───────}\n 1   {cya:x}\n22  a|b\n\nend\n" },
    .{ "not a | table\nat all", "not a | table at all\n" },
};

test "R17: every element, whole and cut at every byte" {
    const gpa = std.testing.allocator;
    for (fixtures) |f| {
        errdefer std.debug.print("source:\n{s}\n", .{f[0]});
        const whole = try show(gpa, &.{f[0]}, 100);
        defer gpa.free(whole);
        try std.testing.expectEqualStrings(f[1], whole);
        for (0..f[0].len + 1) |cut| {
            const parts = try show(gpa, &.{ f[0][0..cut], f[0][cut..] }, 100);
            defer gpa.free(parts);
            try std.testing.expectEqualStrings(whole, parts);
        }
    }
}

test "R6: tables and lists stay inside narrow widths" {
    const gpa = std.testing.allocator;
    const t = "| name | what it does |\n|---|---|\n| 日本語日本語 | a long text with many words |\n\n1. a list item with 日本語日本語\n> > deep quote of some length";
    for (1..60) |w| gpa.free(try show(gpa, &.{t}, w));
}

test "R17: a finished block comes out at once, the open one only from open()" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var s = Stream.init(gpa);
    defer s.deinit();
    var rows: std.ArrayList(Row) = .empty;
    try s.feed(a, "one\n\ntwo **b", 40, &rows);
    try std.testing.expectEqual(@as(usize, 1), rows.items.len);
    const open = try s.open(a, 40);
    try std.testing.expectEqual(@as(usize, 2), open.len); // the empty row, then the text
    try std.testing.expectEqualStrings("two **b", open[1].spans[0].text);
    try s.feed(a, "**\n```\nx = 1\ny", 40, &rows);
    try std.testing.expectEqual(@as(usize, 5), rows.items.len);
    s.reset();
    try std.testing.expectEqual(@as(usize, 0), (try s.open(a, 40)).len);
}

test "a block or line over the limit is ended, at the same place for any cut" {
    const gpa = std.testing.allocator;
    const long = try gpa.alloc(u8, 2 * max_block_bytes + 100);
    defer gpa.free(long);
    for (long, 0..) |*b, i| b.* = "日"[i % 3];
    const text = long[0 .. long.len - long.len % 3];
    const whole = try show(gpa, &.{text}, 50);
    defer gpa.free(whole);
    const parts = try show(gpa, &.{ text[0..70_001], text[70_001..] }, 50);
    defer gpa.free(parts);
    try std.testing.expectEqualStrings(whole, parts);
    for (long, 0..) |*b, i| b.* = if (i % 100 == 99) '\n' else 'x';
    gpa.free(try show(gpa, &.{long}, 50));
}

test "emphasis marks without an end cost linear time" {
    const gpa = std.testing.allocator;
    const n = max_block_bytes - 8;
    const text = try gpa.alloc(u8, n);
    defer gpa.free(text);
    for ([_][]const u8{ " *a", "_a ", "**a ", "`a", "[", "![a](", "*a**b", "~~a " }) |p| {
        for (text, 0..) |*b, i| b.* = p[i % p.len];
        const t0 = std.Io.Timestamp.now(std.testing.io, .awake).toMilliseconds();
        gpa.free(try show(gpa, &.{text}, 80));
        const ms = std.Io.Timestamp.now(std.testing.io, .awake).toMilliseconds() - t0;
        errdefer std.debug.print("{s}: {d} ms\n", .{ p, ms });
        try std.testing.expect(ms < 5_000);
    }
}

test "fuzz: markdown_render" {
    const Probe = struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var buf: [1024]u8 = undefined;
            const gpa = std.testing.allocator;
            const width = smith.valueRangeAtMost(u8, 1, 100);
            const in = buf[0..smith.slice(&buf)];
            const text = try shared.sanitize.strip(gpa, in);
            defer gpa.free(text);
            const whole = try show(gpa, &.{text}, width);
            defer gpa.free(whole);
            const cut = if (text.len == 0) 0 else smith.index(text.len);
            const parts = try show(gpa, &.{ text[0..cut], text[cut..] }, width);
            defer gpa.free(parts);
            try std.testing.expectEqualStrings(whole, parts);
        }
    };
    try std.testing.fuzz({}, Probe.run, .{ .corpus = &(@import("fuzz_seed").slices(.{
        "# a\n- b\n> c\n```zig\nfn\n", "|a|b|\n|-|-|\n|c|", "**a *b* `c` [d](e)**",
    }) ++ @import("fuzz_corpus").markdown_render.*) });
}
```

- [ ] **Step 4: Register them, the corpus file and the notices**

```diff
diff --git a/THIRD_PARTY_NOTICES.md b/THIRD_PARTY_NOTICES.md
index 9c9bc80..f1f679f 100644
--- a/THIRD_PARTY_NOTICES.md
+++ b/THIRD_PARTY_NOTICES.md
@@ -21,2 +21,4 @@ Each ported file starts with `// Ported from vercel-labs/fx <path> (Apache-2.0).
 | `src/tools/search/search_fuzz.zig` | `regex_compile` target from `src/core/regex/regex_fuzz.zig` (adapted as `regex_compile_match`; adds `gitignore_parse`) |
 | `src/ui/width_data.zig` | `src/core/shared/unicode_display_data.zig` (wide and emoji-presentation ranges merged; emoji sequences dropped; `zero` is cx-only) |
+| `src/ui/block_parse.zig` | `src/core/agent/presentation/block_parse.zig` (footnotes, definitions, setext headings and indented code dropped; one list parser; helpers from `text_util.zig` replaced) |
+| `src/ui/highlight.zig` | keyword lists from `src/core/agent/presentation/code_highlight_languages.zig` (some words added; the tokenizer is cx-only) |
diff --git a/src/fuzz_targets.zig b/src/fuzz_targets.zig
index 511cc93..ae1fbde 100644
--- a/src/fuzz_targets.zig
+++ b/src/fuzz_targets.zig
@@ -24,3 +24,4 @@ test {
     _ = @import("shared/sanitize.zig");
     _ = @import("ui/keys.zig");
+    _ = @import("ui/markdown.zig");
 }
diff --git a/src/ui/ui.zig b/src/ui/ui.zig
index dfc9fb1..374784f 100644
--- a/src/ui/ui.zig
+++ b/src/ui/ui.zig
@@ -9,3 +9,6 @@ test {
     _ = @import("tty.zig");
     _ = @import("live.zig");
+    _ = @import("block_parse.zig");
+    _ = @import("highlight.zig");
+    _ = @import("markdown.zig");
 }
diff --git a/tests/fuzz/targets.json b/tests/fuzz/targets.json
index 320bf19..e3d32d4 100644
--- a/tests/fuzz/targets.json
+++ b/tests/fuzz/targets.json
@@ -22,4 +22,5 @@
   {"name": "sse_frames", "module": "cx", "test": "fuzz: sse_frames", "iterations": 500000},
   {"name": "sanitize_terminal", "module": "cx", "test": "fuzz: sanitize_terminal", "iterations": 300000},
-  {"name": "key_decode", "module": "cx", "test": "fuzz: key_decode", "iterations": 300000}
+  {"name": "key_decode", "module": "cx", "test": "fuzz: key_decode", "iterations": 300000},
+  {"name": "markdown_render", "module": "cx", "test": "fuzz: markdown_render", "iterations": 200000}
 ] }
```

```bash
mkdir -p tests/fuzz/corpus/markdown_render
printf '(> > | a | \xe6\x97\xa5 |\n> > |--:|---|\n> > | **x | y** |\n- [x] a\n  ```c\n  /* b\n' > tests/fuzz/corpus/markdown_render/nested.txt
```

- [ ] **Step 5: Run the tests, then commit**

Run: `zig build test -Dtest-filter="ui." && zig build fuzz -Dfuzz-target=markdown_render --fuzz=50K && task ci`
Expected: PASS

```bash
git add src tests THIRD_PARTY_NOTICES.md && git commit -m "feat(ui): streamed markdown with highlighted code"
```

### Task 8: Composer text, lists and file completion

**Implements:** R6 (composer rows), R24, R25 (pasted text), R26; R27 in part (the list); R11 in part (Esc closes the completion list first)

**Files:**
- Create: `src/tools/file_list.zig`, `src/ui/editor.zig`, `src/ui/picker.zig`, `src/ui/complete.zig`
- Modify: `src/tools/tools.zig` (export, tests), `src/ui/ui.zig`

**Interfaces:**
- Consumes: `keys.Key`, `keys.Decoder` (Task 5); `live.Cursor` (Task 6); `wrap.Row`, `width.*`, `style.Span`, `shared.sanitize.strip` (Task 4).
- Produces:
  - `tools.projectFiles(arena, gpa, io, env, root, cwd, cancel: *const std.atomic.Value(bool)) ![]const []const u8`
  - `editor.Editor.init(gpa)`, `deinit`, `key(k) !Result` (`handled`, `ignored`, `too_long`), `insert(text) !Result`, `set(text) !void`, `clear()`, `remember(prompt) !void`, `clearHistory()`, `view(arena, width, max_rows) !View{ rows, cursor }`, fields `text: std.ArrayList(u8)`, `cursor: usize`; `editor.cleanPaste(gpa, raw) ![]u8`; `editor.max_bytes`
  - `picker.Picker.init(gpa, title, items: []const Item) !Picker`, `deinit`, `key(k) !Outcome` (`open`, `ignored`, `closed`, `chosen: usize`), `rows(arena, width, max_rows) ![]const Row`; `picker.Item{ label, detail }`, `picker.listRows(arena, items, selected, width, max_rows)`, `picker.cut(arena, spans, width) !Row`, `picker.oneLine(arena, text)`
  - `complete.Complete{}`: `files: ?[]const []const u8`, `update(*const Editor)`, `isOpen()`, `key(*Editor, k) !bool`, `rows(arena, width, limit)`

- [ ] **Step 1: Create `src/tools/file_list.zig`, with its test, and export it**

```zig
//! The project's files by name, for the UI's `@` completion. Same rules as `glob`: ignored
//! files, `.git` and cx's private state are left out, and symlinks are not followed.
const std = @import("std");
const walk = @import("search/walk.zig");
const state_guard = @import("state_guard.zig");

pub const max_files = 50_000;
pub const max_path_bytes = 8 << 20;

/// Paths as a tool call from `cwd` would name them, in the order of the walk, at most
/// `max_files` and `max_path_bytes`. Ends early when `cancel` is set. All memory is `arena`'s.
pub fn projectFiles(arena: std.mem.Allocator, gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, root: []const u8, cwd: []const u8, cancel: *const std.atomic.Value(bool)) ![]const []const u8 {
    const guard = try state_guard.Guard.init(arena, io, env);
    var w = walk.Walker.init(arena, gpa, io, root, "");
    w.guard = &guard;
    w.cancel = cancel;
    const below = if (std.mem.startsWith(u8, cwd, root)) std.mem.trim(u8, cwd[root.len..], "/") else "";
    var up: std.ArrayList(u8) = .empty;
    if (below.len > 0) for (0..std.mem.count(u8, below, "/") + 1) |_| try up.appendSlice(arena, "../");

    var files: std.ArrayList([]const u8) = .empty;
    var bytes: usize = 0;
    while (try w.next()) |e| {
        if (e.kind != .file) continue;
        const here = below.len == 0 or (std.mem.startsWith(u8, e.rel, below) and e.rel.len > below.len and e.rel[below.len] == '/');
        const path = if (below.len == 0) try arena.dupe(u8, e.rel) else if (here) try arena.dupe(u8, e.rel[below.len + 1 ..]) else try std.mem.concat(arena, u8, &.{ up.items, e.rel });
        bytes += path.len;
        if (files.items.len == max_files or bytes > max_path_bytes) break;
        try files.append(arena, path);
    }
    return files.items;
}

test "R26: files as seen from the cwd, without ignored and private ones" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "src/ui", "out", "home/sessions" }) |d| try tmp.dir.createDirPath(io, d);
    for ([_][]const u8{ "src/ui/a.zig", "src/main.zig", "top.md", "out/x", "home/auth.json", "home/sessions/s" }) |f| try tmp.dir.writeFile(io, .{ .sub_path = f, .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".gitignore", .data = "out/\n" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("CX_HOME", try std.fs.path.join(a, &.{ root, "home" }));
    var cancel: std.atomic.Value(bool) = .init(false);

    const has = struct {
        fn has(list: []const []const u8, want: []const u8) bool {
            for (list) |p| if (std.mem.eql(u8, p, want)) return true;
            return false;
        }
    }.has;
    const all = try projectFiles(a, gpa, io, &env, root, root, &cancel);
    try std.testing.expect(all.len == 4 and has(all, "src/ui/a.zig") and has(all, "top.md") and has(all, ".gitignore"));
    const sub = try projectFiles(a, gpa, io, &env, root, try std.fs.path.join(a, &.{ root, "src" }), &cancel);
    try std.testing.expect(sub.len == 4 and has(sub, "ui/a.zig") and has(sub, "main.zig") and has(sub, "../top.md"));
    cancel.store(true, .release);
    try std.testing.expectEqual(@as(usize, 0), (try projectFiles(a, gpa, io, &env, root, root, &cancel)).len);
}
```

```diff
diff --git a/src/tools/tools.zig b/src/tools/tools.zig
index a6f4303..48ef1fe 100644
--- a/src/tools/tools.zig
+++ b/src/tools/tools.zig
@@ -18,4 +18,5 @@ pub const shell_tool = @import("shell_tool.zig");
 pub const web_tools = @import("web_tools.zig");
 pub const html_md = @import("html_md.zig");
+pub const projectFiles = @import("file_list.zig").projectFiles;
 
 pub const Context = tool.Context;
@@ -130,4 +131,5 @@ test {
     _ = @import("file_tools.zig");
     _ = @import("state_guard.zig");
+    _ = @import("file_list.zig");
     _ = @import("patch.zig");
     _ = @import("preview.zig");
```

- [ ] **Step 2: Create `src/ui/editor.zig`, with its tests**

```zig
//! The composer's text: editing, the cursor, earlier prompts, and its rows on screen. The text
//! is always sanitized (`shared.sanitize`): the decoder gives no control characters, and pastes
//! go through `cleanPaste`.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const keys = @import("keys.zig");
const style = @import("style.zig");
const width_mod = @import("width.zig");
const Row = @import("wrap.zig").Row;
const Cursor = @import("live.zig").Cursor;
const Span = style.Span;

pub const max_bytes = 256 << 10;
pub const max_history = 200;
pub const max_history_bytes = 1 << 20;

pub const Result = enum { handled, ignored, too_long };

pub const Editor = struct {
    gpa: std.mem.Allocator,
    text: std.ArrayList(u8) = .empty,
    /// A byte index between two characters.
    cursor: usize = 0,
    /// The column that Up and Down try to keep.
    goal: ?usize = null,
    /// Earlier prompts, oldest first.
    history: std.ArrayList([]u8) = .empty,
    history_bytes: usize = 0,
    /// The prompt shown instead of the draft, and that draft.
    browsing: ?usize = null,
    draft: []u8 = &.{},

    pub fn init(gpa: std.mem.Allocator) Editor {
        return .{ .gpa = gpa };
    }

    pub fn deinit(e: *Editor) void {
        e.text.deinit(e.gpa);
        e.gpa.free(e.draft);
        e.clearHistory();
        e.history.deinit(e.gpa);
        e.* = undefined;
    }

    pub fn clear(e: *Editor) void {
        e.text.clearRetainingCapacity();
        e.cursor = 0;
        e.goal = null;
        e.stopBrowsing();
    }

    /// Replaces the text; the cursor goes to its end.
    pub fn set(e: *Editor, text: []const u8) !void {
        std.debug.assert(text.len <= max_bytes);
        e.clear();
        try e.text.appendSlice(e.gpa, text);
        e.cursor = text.len;
    }

    /// Puts `text` in at the cursor, all of it or nothing.
    pub fn insert(e: *Editor, text: []const u8) !Result {
        if (text.len > max_bytes -| e.text.items.len) return .too_long;
        try e.text.insertSlice(e.gpa, e.cursor, text);
        e.cursor += text.len;
        e.changed();
        return .handled;
    }

    /// Replaces the bytes from `start` to the cursor.
    pub fn replace(e: *Editor, start: usize, text: []const u8) !Result {
        if (e.text.items.len - (e.cursor - start) + text.len > max_bytes) return .too_long;
        e.remove(start, e.cursor);
        return e.insert(text);
    }

    /// Remembers a sent prompt, unless the composer could not hold it: one from `cx ask` can be
    /// longer. The same one twice in a row counts once.
    pub fn remember(e: *Editor, prompt: []const u8) !void {
        if (e.history.items.len > 0 and std.mem.eql(u8, e.history.items[e.history.items.len - 1], prompt)) return;
        if (prompt.len == 0 or prompt.len > max_bytes) return;
        while (e.history.items.len == max_history or e.history_bytes + prompt.len > max_history_bytes) {
            const old = e.history.orderedRemove(0);
            e.history_bytes -= old.len;
            e.gpa.free(old);
        }
        const copy = try e.gpa.dupe(u8, prompt);
        errdefer e.gpa.free(copy);
        try e.history.append(e.gpa, copy);
        e.history_bytes += copy.len;
        e.stopBrowsing();
    }

    pub fn clearHistory(e: *Editor) void {
        for (e.history.items) |h| e.gpa.free(h);
        e.history.clearRetainingCapacity();
        e.history_bytes = 0;
        e.browsing = null;
    }

    /// Handles an editing key. Enter alone, Esc, Tab, Page Up and Page Down, and the Ctrl keys
    /// that do not edit are `ignored`.
    pub fn key(e: *Editor, k: keys.Key) !Result {
        const t = e.text.items;
        const word = k.ctrl or k.alt;
        switch (k.code) {
            .char => |c| {
                if (k.ctrl and !k.alt) switch (c) {
                    'a' => e.move(e.lineStart()),
                    'e' => e.move(e.lineEnd()),
                    'b' => e.move(width_mod.unitBefore(t, e.cursor)),
                    'f' => e.move(e.cursor + width_mod.unitAt(t, e.cursor).len),
                    'j' => return e.insert("\n"),
                    'w' => e.remove(e.blankBefore(), e.cursor),
                    'u' => e.remove(e.lineStart(), e.cursor),
                    'k' => {
                        const end = e.lineEnd();
                        e.remove(e.cursor, if (end == e.cursor) @min(end + 1, t.len) else end);
                    },
                    else => return .ignored,
                } else if (k.alt) switch (c) {
                    'b' => e.move(e.wordBefore()),
                    'f' => e.move(e.wordAfter()),
                    'd' => e.remove(e.cursor, e.wordAfter()),
                    else => return .ignored,
                } else {
                    var buf: [4]u8 = undefined;
                    const n = std.unicode.utf8Encode(c, &buf) catch return .ignored;
                    var out: std.ArrayList(u8) = .empty;
                    defer out.deinit(e.gpa);
                    // A typed character can be a bidirectional control.
                    var s: shared.sanitize.Stream = .{};
                    try s.feed(e.gpa, &out, buf[0..n]);
                    return e.insert(out.items);
                }
            },
            .enter => return if (k.alt or k.shift or k.ctrl) e.insert("\n") else .ignored,
            .backspace => e.remove(if (word) e.wordBefore() else width_mod.unitBefore(t, e.cursor), e.cursor),
            .delete => e.remove(e.cursor, if (word) e.wordAfter() else e.cursor + width_mod.unitAt(t, e.cursor).len),
            .left => e.move(if (word) e.wordBefore() else width_mod.unitBefore(t, e.cursor)),
            .right => e.move(if (word) e.wordAfter() else e.cursor + width_mod.unitAt(t, e.cursor).len),
            .home => e.move(e.lineStart()),
            .end => e.move(e.lineEnd()),
            .up => {
                const start = e.lineStart();
                if (start == 0) return e.older();
                e.vertical(lineStartAt(t, start - 1));
            },
            .down => {
                const end = e.lineEnd();
                if (end == t.len) return e.newer();
                e.vertical(end + 1);
            },
            .tab, .esc, .page_up, .page_down => return .ignored,
        }
        return .handled;
    }

    fn changed(e: *Editor) void {
        e.goal = null;
        e.stopBrowsing();
    }

    fn stopBrowsing(e: *Editor) void {
        e.browsing = null;
        e.gpa.free(e.draft);
        e.draft = &.{};
    }

    fn move(e: *Editor, to: usize) void {
        e.cursor = to;
        e.goal = null;
    }

    fn remove(e: *Editor, from: usize, to: usize) void {
        if (from == to) return;
        e.text.replaceRangeAssumeCapacity(from, to - from, "");
        e.cursor = from;
        e.changed();
    }

    fn lineStartAt(t: []const u8, at: usize) usize {
        return if (std.mem.lastIndexOfScalar(u8, t[0..at], '\n')) |nl| nl + 1 else 0;
    }
    fn lineStart(e: *const Editor) usize {
        return lineStartAt(e.text.items, e.cursor);
    }
    fn lineEnd(e: *const Editor) usize {
        return std.mem.indexOfScalarPos(u8, e.text.items, e.cursor, '\n') orelse e.text.items.len;
    }

    /// To the goal column of the line that starts at `start`.
    fn vertical(e: *Editor, start: usize) void {
        const t = e.text.items;
        const goal = e.goal orelse width_mod.columns(t[e.lineStart()..e.cursor]);
        const end = std.mem.indexOfScalarPos(u8, t, start, '\n') orelse t.len;
        e.cursor = start + width_mod.prefix(t[start..end], goal).len;
        e.goal = goal;
    }

    fn older(e: *Editor) !Result {
        const at = e.browsing orelse e.history.items.len;
        if (at == 0) return .handled;
        if (e.browsing == null) e.draft = try e.gpa.dupe(u8, e.text.items);
        try e.show(at - 1, e.history.items[at - 1]);
        return .handled;
    }

    fn newer(e: *Editor) !Result {
        const at = e.browsing orelse return .handled;
        if (at + 1 < e.history.items.len) {
            try e.show(at + 1, e.history.items[at + 1]);
        } else {
            try e.show(null, e.draft);
            e.stopBrowsing();
        }
        return .handled;
    }

    fn show(e: *Editor, at: ?usize, text: []const u8) !void {
        try e.text.ensureTotalCapacity(e.gpa, text.len);
        e.text.clearRetainingCapacity();
        e.text.appendSliceAssumeCapacity(text);
        e.cursor = text.len;
        e.goal = null;
        e.browsing = at;
    }

    /// Letters, digits, `_` and everything that is not ASCII make a word.
    fn inWord(b: u8) bool {
        return std.ascii.isAlphanumeric(b) or b == '_' or b >= 0x80;
    }
    fn wordBefore(e: *const Editor) usize {
        const t = e.text.items;
        var i = e.cursor;
        while (i > 0 and !inWord(t[i - 1])) i -= 1;
        while (i > 0 and inWord(t[i - 1])) i -= 1;
        return i;
    }
    fn wordAfter(e: *const Editor) usize {
        const t = e.text.items;
        var i = e.cursor;
        while (i < t.len and !inWord(t[i])) i += 1;
        while (i < t.len and inWord(t[i])) i += 1;
        return i;
    }
    fn blankBefore(e: *const Editor) usize {
        const t = e.text.items;
        var i = e.cursor;
        while (i > 0 and std.ascii.isWhitespace(t[i - 1])) i -= 1;
        while (i > 0 and !std.ascii.isWhitespace(t[i - 1])) i -= 1;
        return i;
    }

    pub const View = struct { rows: []const Row, cursor: Cursor };

    /// The rows of the text at `width` columns, at most `max_rows`, with the cursor's among them.
    pub fn view(e: *const Editor, arena: std.mem.Allocator, width: usize, max_rows: usize) !View {
        const t = e.text.items;
        const mark = 2;
        const room = @max(width, mark + 2) - mark;
        // Where each row starts and ends.
        var ranges: std.ArrayList([2]usize) = .empty;
        var cursor: Cursor = .{ .row = 0, .col = mark };
        var start: usize = 0;
        var col: usize = 0;
        var i: usize = 0;
        while (true) {
            const unit: width_mod.Unit = if (i < t.len and t[i] == '\t') .{ .len = 1, .cols = 1 } else width_mod.unitAt(t, i);
            if (i < t.len and t[i] != '\n' and col + unit.cols > room) {
                try ranges.append(arena, .{ start, i });
                start = i;
                col = 0;
            }
            if (i == e.cursor) cursor = .{ .row = ranges.items.len, .col = mark + col };
            if (i == t.len) break;
            if (t[i] == '\n') {
                try ranges.append(arena, .{ start, i });
                start = i + 1;
                col = 0;
                i += 1;
                continue;
            }
            col += unit.cols;
            i += unit.len;
        }
        try ranges.append(arena, .{ start, t.len });

        const top = (cursor.row + 1) -| @max(max_rows, 1);
        const shown = ranges.items[top..@min(top + @max(max_rows, 1), ranges.items.len)];
        const rows = try arena.alloc(Row, shown.len);
        for (rows, shown, top..) |*r, range, n| {
            const text = try arena.dupe(u8, t[range[0]..range[1]]);
            // One column in the composer, so that the cursor can be counted.
            std.mem.replaceScalar(u8, text, '\t', ' ');
            const spans = try arena.dupe(Span, &.{ .{ .text = if (n == 0) "> " else "  ", .style = .{ .fg = .cyan } }, .{ .text = text } });
            r.* = .{ .spans = spans, .cols = mark + width_mod.columns(text) };
        }
        cursor.row -= top;
        return .{ .rows = rows, .cursor = cursor };
    }
};

/// Pasted bytes as text: terminals send line breaks as `\r`. Caller owns it.
pub fn cleanPaste(gpa: std.mem.Allocator, raw: []const u8) ![]u8 {
    var lines: std.ArrayList(u8) = .empty;
    defer lines.deinit(gpa);
    try lines.ensureTotalCapacity(gpa, raw.len);
    for (raw, 0..) |b, i| {
        if (b == '\n' and i > 0 and raw[i - 1] == '\r') continue;
        lines.appendAssumeCapacity(if (b == '\r') '\n' else b);
    }
    return shared.sanitize.strip(gpa, lines.items);
}

// ---------------------------------------------------------------- tests

/// Types `input` as a terminal would send it.
fn typeBytes(e: *Editor, input: []const u8) !void {
    var d: keys.Decoder = .{};
    var in = input;
    while (d.next(&in)) |ev| if (ev == .key) {
        _ = try e.key(ev.key);
    };
}

test "R24: keys and the text and cursor they give" {
    const left = "\x1b[D";
    const cases = [_]struct { in: []const u8, want: []const u8 }{
        .{ .in = "abc" ++ left ++ "X", .want = "abX|c" },
        .{ .in = "日e\u{301}👩‍💻" ++ left ++ left ++ "|", .want = "日||e\u{301}👩‍💻" },
        .{ .in = "日e\u{301}👩‍💻\x7f\x7f", .want = "日|" },
        .{ .in = "one two\x1bb\x1bb\x1bf!", .want = "one!| two" },
        .{ .in = "one two.x\x17", .want = "one |" },
        .{ .in = "one two.x\x1b\x7f", .want = "one two.|" },
        .{ .in = "one two\x1b[1;5D\x0b", .want = "one |" },
        .{ .in = "a\nbc" ++ left ++ "\x15", .want = "a\n|c" },
        .{ .in = "a\x1b\rb\x1b[13;2uc\nd", .want = "a\nb\nc\nd|" },
        .{ .in = "a\nb\x01\x1b[3~\x01\x1b[D\x0b", .want = "a|" },
        .{ .in = "abcd\nx\nabcd\x1b[A\x1b[A!", .want = "abcd!|\nx\nabcd" },
        .{ .in = "abcd\nx\x01\x1b[A\x05\x1b[B!", .want = "abcd\nx!|" },
        .{ .in = "\x7f\x17\x15\x0b\x1b[3~" ++ left ++ "\x1b[C", .want = "|" },
        .{ .in = "a\u{202e}b", .want = "ab|" },
    };
    for (cases) |c| {
        errdefer std.debug.print("keys: {any}\n", .{c.in});
        var e = Editor.init(std.testing.allocator);
        defer e.deinit();
        try typeBytes(&e, c.in);
        var buf: [128]u8 = undefined;
        const got = try std.fmt.bufPrint(&buf, "{s}|{s}", .{ e.text.items[0..e.cursor], e.text.items[e.cursor..] });
        try std.testing.expectEqualStrings(c.want, got);
    }
}

test "R24: earlier prompts, the draft, and the limits" {
    const gpa = std.testing.allocator;
    var e = Editor.init(gpa);
    defer e.deinit();
    for ([_][]const u8{ "one", "two\nlines", "two\nlines" }) |p| try e.remember(p);
    try e.set("draft");
    try typeBytes(&e, "\x1b[A");
    try std.testing.expectEqualStrings("two\nlines", e.text.items);
    try typeBytes(&e, "\x1b[A\x1b[A\x1b[A");
    try std.testing.expectEqualStrings("one", e.text.items);
    try typeBytes(&e, "\x1b[B\x1b[B");
    try std.testing.expectEqualStrings("draft", e.text.items);
    // Editing a recalled prompt makes it the draft.
    try typeBytes(&e, "\x1b[A!\x1b[B");
    try std.testing.expectEqualStrings("two\nlines!", e.text.items);

    const big = try gpa.alloc(u8, max_bytes);
    defer gpa.free(big);
    @memset(big, 'x');
    e.clear();
    try std.testing.expectEqual(Result.handled, try e.insert(big));
    try std.testing.expectEqual(Result.too_long, try e.insert("y"));
    try std.testing.expectEqual(max_bytes, e.text.items.len);
    for (0..max_history + 5) |i| {
        var buf: [8]u8 = undefined;
        try e.remember(try std.fmt.bufPrint(&buf, "{d}", .{i}));
    }
    try std.testing.expectEqual(@as(usize, max_history), e.history.items.len);
    for (0..8) |i| {
        big[0] = @intCast('a' + i);
        try e.remember(big);
    }
    try std.testing.expect(e.history_bytes <= max_history_bytes);
}

test "R24: a message that the composer cannot hold is not recalled" {
    const gpa = std.testing.allocator;
    var e = Editor.init(gpa);
    defer e.deinit();
    const big = try gpa.alloc(u8, max_bytes + 1);
    defer gpa.free(big);
    @memset(big, 'x');
    try e.remember("short");
    try e.remember(big);
    _ = try e.key(.{ .code = .up });
    try std.testing.expectEqualStrings("short", e.text.items);
    try e.remember(big[0..max_bytes]);
    _ = try e.key(.{ .code = .up });
    try std.testing.expectEqual(max_bytes, e.text.items.len);
    try std.testing.expectEqual(.too_long, try e.insert("y"));
}

test "R25: a paste keeps its lines" {
    const t = try cleanPaste(std.testing.allocator, "a\r\nb\rc\n\x1b[31md\te");
    defer std.testing.allocator.free(t);
    try std.testing.expectEqualStrings("a\nb\nc\nd\te", t);
}

test "R6: the view has the cursor's row, and no row is too wide" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var e = Editor.init(std.testing.allocator);
    defer e.deinit();
    const empty = try e.view(a, 20, 10);
    try std.testing.expect(empty.rows.len == 1 and empty.cursor.col == 2);
    _ = try e.insert("abcdef");
    var v = try e.view(a, 6, 10);
    try std.testing.expectEqualStrings("ef", v.rows[1].spans[1].text);
    try std.testing.expectEqual(Cursor{ .row = 1, .col = 4 }, v.cursor);
    // At the end of a full row the cursor stays on it.
    e.clear();
    _ = try e.insert("abcd");
    v = try e.view(a, 6, 10);
    try std.testing.expectEqual(Cursor{ .row = 0, .col = 6 }, v.cursor);
    e.clear();
    for (0..100) |_| _ = try e.insert("日本語\tabc\n");
    for (4..60) |w| {
        v = try e.view(a, w, 10);
        try std.testing.expect(v.rows.len == 10 and v.cursor.row == 9 and v.cursor.col == 2);
        for (v.rows) |r| try std.testing.expect(r.cols <= w);
    }
}
```

- [ ] **Step 3: Create `src/ui/picker.zig`, with its tests**

```zig
//! A list to choose from, narrowed by typing, and the fuzzy match behind it and `@` completion.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const keys = @import("keys.zig");
const style = @import("style.zig");
const width_mod = @import("width.zig");
const Row = @import("wrap.zig").Row;
const Span = style.Span;

pub const max_filter_bytes = 256;

pub const Item = struct { label: []const u8, detail: []const u8 = "" };

pub const Outcome = union(enum) {
    open,
    /// Not a key for the list.
    ignored,
    closed,
    /// An index into `items`.
    chosen: usize,
};

pub const Picker = struct {
    gpa: std.mem.Allocator,
    /// Holds the items and the matches.
    arena: std.heap.ArenaAllocator,
    title: []const u8,
    items: []const Item,
    filter: std.ArrayList(u8) = .empty,
    /// Indices into `items`, best first.
    matches: std.ArrayList(u32) = .empty,
    selected: usize = 0,

    /// Copies and sanitizes the items. `title` is not copied.
    pub fn init(gpa: std.mem.Allocator, title: []const u8, items: []const Item) !Picker {
        var p: Picker = .{ .gpa = gpa, .arena = .init(gpa), .title = title, .items = &.{} };
        errdefer p.deinit();
        const a = p.arena.allocator();
        const copy = try a.alloc(Item, items.len);
        for (items, copy) |i, *c| c.* = .{ .label = try oneLine(a, i.label), .detail = try oneLine(a, i.detail) };
        p.items = copy;
        try p.update();
        return p;
    }

    pub fn deinit(p: *Picker) void {
        p.filter.deinit(p.gpa);
        p.matches.deinit(p.gpa);
        p.arena.deinit();
        p.* = undefined;
    }

    pub fn key(p: *Picker, k: keys.Key) !Outcome {
        switch (k.code) {
            .esc => return .closed,
            .enter, .tab => return if (p.selected < p.matches.items.len) .{ .chosen = p.matches.items[p.selected] } else .open,
            .up => p.selected -|= 1,
            .down => p.selected = @min(p.selected + 1, p.matches.items.len -| 1),
            .page_up => p.selected -|= 8,
            .page_down => p.selected = @min(p.selected + 8, p.matches.items.len -| 1),
            .backspace => {
                p.filter.items.len = width_mod.unitBefore(p.filter.items, p.filter.items.len);
                try p.update();
            },
            .char => |c| {
                if (k.ctrl or k.alt) return .ignored;
                var buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(c, &buf) catch return .open;
                const text = try shared.sanitize.strip(p.gpa, buf[0..n]);
                defer p.gpa.free(text);
                if (p.filter.items.len + text.len > max_filter_bytes) return .open;
                try p.filter.appendSlice(p.gpa, text);
                try p.update();
            },
            else => return .ignored,
        }
        return .open;
    }

    fn update(p: *Picker) !void {
        p.selected = 0;
        const labels = try p.gpa.alloc([]const u8, p.items.len);
        defer p.gpa.free(labels);
        for (p.items, labels) |i, *l| l.* = i.label;
        try p.matches.resize(p.gpa, p.items.len);
        p.matches.items.len = best(p.filter.items, labels, p.matches.items).len;
    }

    /// The title with the filter, then at most `max_rows - 1` items around the chosen one.
    pub fn rows(p: *const Picker, arena: std.mem.Allocator, width: usize, max_rows: usize) ![]const Row {
        var out: std.ArrayList(Row) = .empty;
        const typed = if (p.filter.items.len > 0) p.filter.items else "type to filter";
        try out.append(arena, try cut(arena, &.{
            .{ .text = p.title, .style = .{ .bold = true } },
            .{ .text = "  " },
            .{ .text = typed, .style = if (p.filter.items.len > 0) .{} else .{ .fg = .gray } },
        }, width));
        const labels = try arena.alloc(Item, p.matches.items.len);
        for (p.matches.items, labels) |m, *l| l.* = p.items[m];
        if (labels.len == 0) try out.append(arena, try cut(arena, &.{.{ .text = "  no match", .style = .{ .fg = .gray } }}, width));
        try out.appendSlice(arena, try listRows(arena, labels, p.selected, width, max_rows -| 1));
        return out.items;
    }
};

/// At most `max_rows` rows of `items`, the selected one among them.
pub fn listRows(arena: std.mem.Allocator, items: []const Item, selected: usize, width: usize, max_rows: usize) ![]const Row {
    const n = @min(items.len, max_rows);
    const top = @min((selected + 1) -| n, items.len - n);
    const out = try arena.alloc(Row, n);
    for (out, items[top..][0..n], top..) |*r, item, i| {
        const on = i == selected;
        r.* = try cut(arena, &.{
            .{ .text = if (on) "❯ " else "  ", .style = .{ .fg = .cyan } },
            .{ .text = item.label, .style = if (on) .{ .fg = .cyan } else .{} },
            .{ .text = if (item.detail.len > 0) "  " else "" },
            .{ .text = item.detail, .style = .{ .fg = .gray } },
        }, width);
    }
    return out;
}

/// The spans as one row, cut at `width`.
pub fn cut(arena: std.mem.Allocator, spans: []const Span, width: usize) !Row {
    var out: std.ArrayList(Span) = .empty;
    var cols: usize = 0;
    for (spans) |s| {
        const text = width_mod.prefix(s.text, width - cols);
        if (text.len > 0) try out.append(arena, .{ .text = text, .style = s.style });
        cols += width_mod.columns(text);
        if (text.len < s.text.len) break;
    }
    return .{ .spans = out.items, .cols = cols };
}

/// Safe text without line breaks and tabs.
pub fn oneLine(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    const t = try shared.sanitize.strip(arena, text);
    for (t) |*b| if (b.* == '\n' or b.* == '\t') {
        b.* = ' ';
    };
    return t;
}

/// The best matches of `pattern` among `texts`, best first, at most `out.len`. Equal ones keep
/// their order; an empty pattern matches everything.
pub fn best(pattern: []const u8, texts: []const []const u8, out: []u32) []u32 {
    var scores: [64]i32 = undefined;
    if (pattern.len == 0) {
        const n = @min(texts.len, out.len);
        for (out[0..n], 0..) |*o, i| o.* = @intCast(i);
        return out[0..n];
    }
    // Only the first `scores.len` are ranked; more are not worth showing in order.
    const cap = @min(out.len, scores.len);
    var n: usize = 0;
    for (texts, 0..) |t, i| {
        const s = score(pattern, t) orelse continue;
        if (n == cap and (cap == 0 or s <= scores[n - 1])) continue;
        var at = if (n < cap) n else n - 1;
        while (at > 0 and scores[at - 1] < s) : (at -= 1) {
            scores[at] = scores[at - 1];
            out[at] = out[at - 1];
        }
        scores[at] = s;
        out[at] = @intCast(i);
        if (n < cap) n += 1;
    }
    return out[0..n];
}

/// How well `text` has the letters of `pattern` in order, or null when it does not. Letters
/// that follow each other, start a word, or are in the last part of a path count more.
fn score(pattern: []const u8, text: []const u8) ?i32 {
    const base = if (std.mem.lastIndexOfScalar(u8, text, '/')) |s| s + 1 else 0;
    const in_base = walk(pattern, text, base);
    const anywhere = walk(pattern, text, 0);
    const s = if (in_base) |b| @max(b + 20, anywhere orelse b) else anywhere orelse return null;
    return s - @as(i32, @intCast(@min(text.len, 200) / 8));
}

fn walk(pattern: []const u8, text: []const u8, from: usize) ?i32 {
    var total: i32 = 0;
    var at = from;
    var last: ?usize = null;
    for (pattern) |p| {
        const c = std.ascii.toLower(p);
        // After a letter that fits, prefer the next one, then one that starts a word.
        var found: ?usize = null;
        var i = at;
        while (i < text.len) : (i += 1) if (std.ascii.toLower(text[i]) == c) {
            if (found == null) found = i;
            if (startsWord(text, i)) {
                found = i;
                break;
            }
            if (i == at and last != null) break;
        };
        // The word start may leave no room for the rest of the pattern: take the first then.
        const f = found orelse return if (from < text.len) plainWalk(pattern, text, from) else null;
        total += 1;
        if (last != null and f == last.? + 1) total += 8;
        if (startsWord(text, f)) total += 6;
        last = f;
        at = f + 1;
    }
    return total;
}

fn plainWalk(pattern: []const u8, text: []const u8, from: usize) ?i32 {
    var at = from;
    for (pattern) |p| {
        while (at < text.len and std.ascii.toLower(text[at]) != std.ascii.toLower(p)) at += 1;
        if (at == text.len) return null;
        at += 1;
    }
    return 1;
}

fn startsWord(text: []const u8, i: usize) bool {
    return i == 0 or !std.ascii.isAlphanumeric(text[i - 1]) or (std.ascii.isUpper(text[i]) and std.ascii.isLower(text[i - 1]));
}

// ---------------------------------------------------------------- tests

test "R26: fuzzy matches, best first" {
    const texts = [_][]const u8{ "domain/mailer.zig", "src/main.zig", "README.md", "src/ui/markdown.zig", "src/agent/instructions.zig" };
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "mai", "src/main.zig" },  .{ "md", "README.md" },                     .{ "uimark", "src/ui/markdown.zig" },
        .{ "MAIN", "src/main.zig" }, .{ "agins", "src/agent/instructions.zig" }, .{ "main.zig", "src/main.zig" },
    };
    for (cases) |c| {
        errdefer std.debug.print("pattern: {s}\n", .{c[0]});
        var out: [8]u32 = undefined;
        const got = best(c[0], &texts, &out);
        try std.testing.expect(got.len > 0);
        try std.testing.expectEqualStrings(c[1], texts[got[0]]);
    }
    var out: [2]u32 = undefined;
    try std.testing.expectEqual(@as(usize, 0), best("zzz", &texts, &out).len);
    try std.testing.expectEqualSlices(u32, &.{ 0, 1 }, best("", &texts, &out));
    try std.testing.expectEqual(@as(usize, 2), best("i", &texts, &out).len);
}

test "R27: filtering, moving and choosing" {
    var p = try Picker.init(std.testing.allocator, "model", &.{ .{ .label = "a/one" }, .{ .label = "a/two\x1b[31m", .detail = "x\ny" }, .{ .label = "b/three" } });
    defer p.deinit();
    const key = struct {
        fn key(q: *Picker, c: keys.Code) !Outcome {
            return q.key(.{ .code = c });
        }
    }.key;
    _ = try key(&p, .down);
    _ = try key(&p, .down);
    _ = try key(&p, .down);
    try std.testing.expectEqual(Outcome{ .chosen = 2 }, try key(&p, .enter));
    _ = try key(&p, .{ .char = 'a' });
    try std.testing.expectEqual(@as(usize, 0), p.selected);
    _ = try key(&p, .{ .char = 't' });
    _ = try key(&p, .{ .char = 'w' });
    try std.testing.expectEqual(Outcome{ .chosen = 1 }, try key(&p, .enter));
    _ = try key(&p, .{ .char = 'z' });
    try std.testing.expectEqual(Outcome.open, try key(&p, .enter));
    for (0..6) |_| _ = try key(&p, .backspace);
    try std.testing.expectEqual(@as(usize, 3), p.matches.items.len);
    try std.testing.expectEqual(Outcome.closed, try key(&p, .esc));
    try std.testing.expectEqual(Outcome.ignored, try p.key(.{ .code = .{ .char = 'c' }, .ctrl = true }));

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    p.selected = 2;
    const rows = try p.rows(arena.allocator(), 10, 3);
    try std.testing.expectEqual(@as(usize, 3), rows.len);
    try std.testing.expectEqualStrings("b/three", rows[2].spans[1].text);
    for (rows) |r| try std.testing.expect(r.cols <= 10);
    try std.testing.expectEqualStrings("x y", p.items[1].detail);
}
```

- [ ] **Step 4: Create `src/ui/complete.zig`, with its tests**

```zig
//! `@` completion: finds the word at the cursor and lists the files that fit it.
const std = @import("std");
const keys = @import("keys.zig");
const picker = @import("picker.zig");
const Editor = @import("editor.zig").Editor;
const Row = @import("wrap.zig").Row;

pub const max_rows = 8;

/// The `@word` that ends at the cursor: the index of its `@`, and what follows it.
pub const Mention = struct { at: usize, query: []const u8 };

pub fn mention(text: []const u8, cursor: usize) ?Mention {
    var i = cursor;
    while (i > 0 and !std.ascii.isWhitespace(text[i - 1])) i -= 1;
    if (i == cursor or text[i] != '@') return null;
    return .{ .at = i, .query = text[i + 1 .. cursor] };
}

pub const Complete = struct {
    /// Sanitized paths; null until the walk has ended.
    files: ?[]const []const u8 = null,
    matches: [max_rows]u32 = undefined,
    len: usize = 0,
    selected: usize = 0,
    /// The `@` whose list the user closed.
    closed: ?usize = null,

    /// Call after every change of the text or the files.
    pub fn update(c: *Complete, e: *const Editor) void {
        c.len = 0;
        c.selected = 0;
        const m = mention(e.text.items, e.cursor) orelse {
            c.closed = null;
            return;
        };
        if (c.closed == m.at) return;
        const files = c.files orelse return;
        c.len = picker.best(m.query, files, &c.matches).len;
    }

    pub fn isOpen(c: *const Complete) bool {
        return c.len > 0;
    }

    /// True when the open list used the key.
    pub fn key(c: *Complete, e: *Editor, k: keys.Key) !bool {
        if (!c.isOpen() or !k.plain()) return false;
        switch (k.code) {
            .up => c.selected -|= 1,
            .down => c.selected = @min(c.selected + 1, c.len - 1),
            .esc => {
                c.closed = mention(e.text.items, e.cursor).?.at;
                c.update(e);
            },
            .enter, .tab => {
                const m = mention(e.text.items, e.cursor).?;
                const path = c.files.?[c.matches[c.selected]];
                // Too long for the composer: nothing is put in.
                if (try e.replace(m.at, path) == .handled) _ = try e.insert(" ");
                c.update(e);
            },
            else => return false,
        }
        return true;
    }

    pub fn rows(c: *const Complete, arena: std.mem.Allocator, width: usize, limit: usize) ![]const Row {
        var items: [max_rows]picker.Item = undefined;
        for (c.matches[0..c.len], items[0..c.len]) |m, *i| i.* = .{ .label = c.files.?[m] };
        return picker.listRows(arena, items[0..c.len], c.selected, width, limit);
    }
};

test "R26: the word at the cursor" {
    const cases = [_]struct { []const u8, ?usize, []const u8 }{
        .{ "@", 0, "" },       .{ "see @src/m", 4, "src/m" }, .{ "a@b", null, "" },
        .{ "@a b", null, "" }, .{ "x\n@y", 2, "y" },          .{ "", null, "" },
    };
    for (cases) |c| {
        const m = mention(c[0], c[0].len);
        try std.testing.expectEqual(c[1], if (m) |x| x.at else null);
        if (m) |x| try std.testing.expectEqualStrings(c[2], x.query);
    }
}

test "R26, R11: choose a file, close the list, and no list before the files are known" {
    var e = Editor.init(std.testing.allocator);
    defer e.deinit();
    var c: Complete = .{};
    _ = try e.insert("read @mai");
    c.update(&e);
    try std.testing.expect(!c.isOpen() and !try c.key(&e, .{ .code = .tab }));
    c.files = &.{ "src/main.zig", "src/mainly.zig", "x" };
    c.update(&e);
    try std.testing.expectEqual(@as(usize, 2), c.len);
    try std.testing.expect(try c.key(&e, .{ .code = .esc }));
    try std.testing.expect(!c.isOpen());
    // Stays closed for this word.
    _ = try e.insert("n");
    c.update(&e);
    try std.testing.expect(!c.isOpen());
    _ = try e.insert(" @mai");
    c.update(&e);
    try std.testing.expect(try c.key(&e, .{ .code = .down }));
    try std.testing.expect(try c.key(&e, .{ .code = .tab }));
    try std.testing.expectEqualStrings("read @main src/mainly.zig ", e.text.items);
    try std.testing.expect(!c.isOpen());
}
```

- [ ] **Step 5: Register them**

```diff
diff --git a/src/ui/ui.zig b/src/ui/ui.zig
index 374784f..e80c612 100644
--- a/src/ui/ui.zig
+++ b/src/ui/ui.zig
@@ -12,3 +12,6 @@ test {
     _ = @import("highlight.zig");
     _ = @import("markdown.zig");
+    _ = @import("editor.zig");
+    _ = @import("picker.zig");
+    _ = @import("complete.zig");
 }
```

- [ ] **Step 6: Run the tests, then commit**

Run: `zig build test -Dtest-filter="R26" && zig build test -Dtest-filter="ui." && task ci`
Expected: PASS

```bash
git add src && git commit -m "feat(ui): composer, pickers and @file completion"
```

### Task 9: Diffs, tool cards and permission text

**Implements:** R19, R20 (the card), R14 in part (what a prompt shows)

**Files:**
- Create: `src/ui/diff.zig`, `src/ui/cards.zig`
- Modify: `src/ui/ui.zig`

**Interfaces:**
- Consumes: `tools.Preview`, `tools.preview_mod.File` (Task 2); `shared.sanitize.strip`, `visible`, `wrap.wrap`, `wrap.expandTabs`, `style.*` (Task 4); `picker.cut`, `picker.oneLine` (Task 8).
- Produces:
  - `diff.lines(arena, old, new) ![]const diff.Line{ kind: same|removed|added|gap, number, text, open_end }` (`open_end`: no line break after it)
  - `cards.mainArg(arena, call: chat.ToolCall) ![]const u8`
  - `cards.changes(arena, preview: tools.Preview) !cards.Changes`: at most 40 lines, copied, and the count of the rest
  - `cards.card(arena, cards.Finished{ name, arg, status, elapsed_ms, content, changes: ?Changes }, width) ![]const Row`
  - `cards.effect(arena, call, preview: ?tools.Preview, width) ![]const Row`: all of it; the caller hides what does not fit
  - `cards.duration(arena, ms) ![]const u8`, `cards.max_diff_lines = 40`, `cards.max_output_lines = 5`

- [ ] **Step 1: Create `src/ui/diff.zig`, with its tests**

```zig
//! Which lines changed between two texts.
const std = @import("std");

/// Unchanged lines shown around a change.
pub const context_lines = 2;
/// With more changes than this between two common parts, all of it counts as replaced.
const max_edits = 1000;
/// And so it is after this many equal lines were compared: a file of nothing but line breaks
/// would hold up the UI.
const max_compared = 10_000_000;

pub const Line = struct {
    kind: enum { same, removed, added, gap },
    /// In the old text for `removed`, else in the new one. From 1; 0 for a `gap`.
    number: usize = 0,
    text: []const u8 = "",
    /// The text ends here without a line break.
    open_end: bool = false,
};

/// The changed lines with some context, in order; a `gap` stands for unchanged lines left out.
/// Empty when the texts are the same: a missing line break at the end makes a line different.
/// Lines point into `old` and `new`.
pub fn lines(arena: std.mem.Allocator, old: []const u8, new: []const u8) ![]const Line {
    const a = try split(arena, old);
    const b = try split(arena, new);
    var head: usize = 0;
    while (head < a.len and head < b.len and std.mem.eql(u8, a[head], b[head])) head += 1;
    var tail: usize = 0;
    while (tail < a.len - head and tail < b.len - head and std.mem.eql(u8, a[a.len - 1 - tail], b[b.len - 1 - tail])) tail += 1;

    // For every line of `a` and `b`: is it in both?
    const same_a = try arena.alloc(bool, a.len);
    const same_b = try arena.alloc(bool, b.len);
    @memset(same_a, true);
    @memset(same_b, true);
    try middle(arena, a[head .. a.len - tail], b[head .. b.len - tail], same_a[head .. a.len - tail], same_b[head .. b.len - tail]);

    var all: std.ArrayList(Line) = .empty;
    var i: usize = 0;
    var j: usize = 0;
    while (i < a.len or j < b.len) {
        if (i < a.len and !same_a[i]) {
            try all.append(arena, .{ .kind = .removed, .number = i + 1, .text = bare(a[i]), .open_end = open(a[i]) });
            i += 1;
        } else if (j < b.len and !same_b[j]) {
            try all.append(arena, .{ .kind = .added, .number = j + 1, .text = bare(b[j]), .open_end = open(b[j]) });
            j += 1;
        } else {
            try all.append(arena, .{ .kind = .same, .number = j + 1, .text = bare(b[j]), .open_end = open(b[j]) });
            i += 1;
            j += 1;
        }
    }
    return withoutFar(arena, all.items);
}

fn withoutFar(arena: std.mem.Allocator, all: []const Line) ![]const Line {
    const near = try arena.alloc(bool, all.len);
    @memset(near, false);
    for (all, 0..) |l, i| if (l.kind != .same) {
        @memset(near[i -| context_lines..@min(all.len, i + context_lines + 1)], true);
    };
    var out: std.ArrayList(Line) = .empty;
    for (all, near, 0..) |l, n, i| {
        if (n) {
            if (i > 0 and !near[i - 1] and out.items.len > 0) try out.append(arena, .{ .kind = .gap });
            try out.append(arena, l);
        }
    }
    return out.items;
}

/// Lines with their line breaks, so that comparing them compares those too.
fn split(arena: std.mem.Allocator, text: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        const end = if (std.mem.indexOfScalarPos(u8, text, i, '\n')) |n| n + 1 else text.len;
        try out.append(arena, text[i..end]);
        i = end;
    }
    return out.items;
}

fn open(line: []const u8) bool {
    return line[line.len - 1] != '\n';
}

fn bare(line: []const u8) []const u8 {
    return if (open(line)) line else line[0 .. line.len - 1];
}

/// Myers' shortest edit script: clears `same_a` and `same_b` where a line is not in both.
fn middle(arena: std.mem.Allocator, a: []const []const u8, b: []const []const u8, same_a: []bool, same_b: []bool) !void {
    @memset(same_a, false);
    @memset(same_b, false);
    if (a.len == 0 or b.len == 0) return;
    const limit: usize = @min(a.len + b.len, max_edits);
    const mid: isize = @intCast(limit + 1);
    // Furthest x on each diagonal k = x - y, and its history per number of edits.
    const v = try arena.alloc(u32, 2 * limit + 3);
    @memset(v, 0);
    var trace: std.ArrayList([]const u32) = .empty;
    const n: isize = @intCast(a.len);
    const m: isize = @intCast(b.len);
    var compared: usize = 0;
    const edits = search: for (0..limit + 1) |d| {
        const di: isize = @intCast(d);
        try trace.append(arena, try arena.dupe(u32, v[@intCast(mid - di)..@intCast(mid + di + 1)]));
        var k = -di;
        while (k <= di) : (k += 2) {
            const down = k == -di or (k != di and at(v, mid + k - 1) < at(v, mid + k + 1));
            var x: isize = if (down) at(v, mid + k + 1) else at(v, mid + k - 1) + 1;
            while (x < n and x - k < m and std.mem.eql(u8, a[@intCast(x)], b[@intCast(x - k)])) : (x += 1) compared += 1;
            v[@intCast(mid + k)] = @intCast(x);
            if (x >= n and x - k >= m) break :search d;
            if (compared > max_compared) return;
        }
    } else return; // too different: everything stays marked as changed

    var x = n;
    var y = m;
    var d = edits;
    while (true) : (d -= 1) {
        const di: isize = @intCast(d);
        // `trace[d]` holds the diagonals -d..d as they were before step d.
        const t = trace.items[d];
        const k = x - y;
        const down = k == -di or (k != di and at(t, di + k - 1) < at(t, di + k + 1));
        const from: isize = if (d == 0) 0 else if (down) at(t, di + k + 1) else at(t, di + k - 1) + 1;
        while (x > from) {
            x -= 1;
            y -= 1;
            same_a[@intCast(x)] = true;
            same_b[@intCast(y)] = true;
        }
        if (d == 0) return;
        if (down) y -= 1 else x -= 1;
    }
}

fn at(v: []const u32, i: isize) isize {
    return if (i < 0 or i >= v.len) -1 else v[@intCast(i)];
}

// ---------------------------------------------------------------- tests

fn show(arena: std.mem.Allocator, old: []const u8, new: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (try lines(arena, old, new)) |l| {
        try out.append(arena, switch (l.kind) {
            .same => ' ',
            .removed => '-',
            .added => '+',
            .gap => '~',
        });
        if (l.number > 0) try out.print(arena, "{d}{s}", .{ l.number, l.text });
        if (l.open_end) try out.append(arena, '$');
        try out.append(arena, '|');
    }
    return out.items;
}

test "R19: changes with context and numbers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const cases = [_][3][]const u8{
        .{ "a\nb\n", "a\nb\n", "" },
        .{ "", "x\ny\n", "+1x|+2y|" },
        .{ "x\n", "", "-1x|" },
        .{ "a\nb\nc\nd\ne\nf\n", "a\nb\nc\nX\ne\nf\n", " 2b| 3c|-4d|+4X| 5e| 6f|" },
        .{ "1\n2\n3\n4\n5\n6\n7\n8\n9\n", "0\n1\n2\n3\n4\n5\n6\n7\n8\n", "+10| 21| 32|~| 87| 98|-99|" },
        .{ "a\nb\nc\na\nb\nb\na\n", "c\nb\na\nb\na\nc\n", "-1a|-2b| 1c|+2b| 3a| 4b|-6b| 5a|+6c|" },
        .{ "no break", "no break\n", "-1no break$|+1no break|" },
        .{ "x\ny\n", "a\nz\ny", "-1x|-2y|+1a|+2z|+3y$|" },
        .{ "a\nb", "c\nb", "-1a|+1c| 2b$|" },
        .{ "", "\n", "+1|" },
    };
    for (cases) |c| try std.testing.expectEqualStrings(c[2], try show(arena.allocator(), c[0], c[1]));
}

test "the result gives both texts back, for random and for very different texts" {
    var prng = std.Random.DefaultPrng.init(7);
    const r = prng.random();
    for (0..300) |round| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var texts: [2]std.ArrayList(u8) = .{ .empty, .empty };
        const big = round == 0;
        for (&texts, 0..) |*t, which| for (0..if (big) 3000 else r.uintLessThan(usize, 20)) |i| {
            if (big) try t.print(a, "{d}-{d}\n", .{ which, i }) else try t.print(a, "{d}\n", .{r.uintLessThan(u8, 4)});
        };
        const old = try split(a, texts[0].items);
        const new = try split(a, texts[1].items);
        var i: usize = 0;
        var j: usize = 0;
        for (try lines(a, texts[0].items, texts[1].items)) |l| switch (l.kind) {
            .gap => {},
            .removed => {
                while (i < l.number - 1) : (i += 1) {
                    try std.testing.expectEqualStrings(old[i], new[j]);
                    j += 1;
                }
                i += 1;
            },
            .added, .same => {
                while (j < l.number - 1) : (j += 1) {
                    try std.testing.expectEqualStrings(old[i], new[j]);
                    i += 1;
                }
                if (l.kind == .same) i += 1;
                j += 1;
            },
        };
        try std.testing.expectEqual(old.len - i, new.len - j);
    }
}
```

- [ ] **Step 2: Create `src/ui/cards.zig`, with its tests**

```zig
//! What the transcript says about a tool call, and what a permission prompt shows of one.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const tools = @import("../tools/tools.zig");
const diff = @import("diff.zig");
const picker = @import("picker.zig");
const style = @import("style.zig");
const wrap_mod = @import("wrap.zig");
const chat = shared.chat;
const Row = wrap_mod.Row;
const Span = style.Span;
const Style = style.Style;

pub const max_diff_lines = 40;
pub const max_output_lines = 5;
const max_line_bytes = 2000;

const faint: Style = .{ .fg = .gray };

/// The argument that says what a call is about, on one line; empty when there is none.
pub fn mainArg(arena: std.mem.Allocator, call: chat.ToolCall) ![]const u8 {
    const args = parse(arena, call.args_json) orelse return "";
    const key = mainKey(args.object) orelse {
        // `shell` with a background job.
        const action = args.object.get("action") orelse return "";
        const id = args.object.get("id") orelse return "";
        if (action != .string or id != .integer) return "";
        return picker.oneLine(arena, try std.fmt.allocPrint(arena, "{s} job {d}", .{ action.string, id.integer }));
    };
    const text = args.object.get(key).?.string;
    if (!std.mem.eql(u8, key, "patch")) return picker.oneLine(arena, cutBytes(firstLine(text)));
    // The files a patch names.
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| for ([_][]const u8{ "*** Add File: ", "*** Update File: ", "*** Delete File: " }) |p| if (std.mem.startsWith(u8, l, p)) {
        if (out.items.len > 0) try out.appendSlice(arena, ", ");
        try out.appendSlice(arena, std.mem.trim(u8, l[p.len..], " \r"));
    };
    return picker.oneLine(arena, cutBytes(out.items));
}

/// Parsed the way `Registry.execute` does it, so both see the same arguments.
fn parse(arena: std.mem.Allocator, json: []const u8) ?std.json.Value {
    const v = std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{}) catch return null;
    return if (v == .object) v else null;
}

fn mainKey(args: std.json.ObjectMap) ?[]const u8 {
    for ([_][]const u8{ "command", "patch", "pattern", "path", "url", "question", "handle" }) |k| {
        if (args.get(k)) |v| if (v == .string) return k;
    }
    return null;
}

fn firstLine(text: []const u8) []const u8 {
    const t = std.mem.trimStart(u8, text, "\n");
    return t[0 .. std.mem.indexOfScalar(u8, t, '\n') orelse t.len];
}

/// Enough for any row; a cut character becomes U+FFFD when the text is sanitized.
fn cutBytes(text: []const u8) []const u8 {
    return text[0..@min(text.len, max_line_bytes)];
}

/// What a card shows of a preview: a copy of at most `max_diff_lines` lines.
pub const Changes = struct {
    files: []const File,
    /// Lines left out.
    hidden: usize,

    pub const File = struct { title: []const u8, lines: []const diff.Line };
};

pub fn changes(arena: std.mem.Allocator, preview: tools.Preview) !Changes {
    var scratch = std.heap.ArenaAllocator.init(arena);
    defer scratch.deinit();
    var files: std.ArrayList(Changes.File) = .empty;
    var left: usize = max_diff_lines;
    var hidden: usize = 0;
    if (!preview.texts) return .{ .files = &.{}, .hidden = 0 };
    for (preview.files) |f| {
        const all = try diff.lines(scratch.allocator(), f.old, f.new);
        const kept = try arena.alloc(diff.Line, @min(left, all.len));
        for (kept, all[0..kept.len]) |*to, l| to.* = .{ .kind = l.kind, .number = l.number, .text = try arena.dupe(u8, cutBytes(l.text)), .open_end = l.open_end };
        if (left > 0) try files.append(arena, .{
            .title = if (preview.files.len > 1 or f.kind != .changed or f.real.len > 0) try fileTitle(arena, f, .strip) else "",
            .lines = kept,
        });
        left -= kept.len;
        hidden += all.len - kept.len;
        _ = scratch.reset(.retain_capacity);
    }
    return .{ .files = files.items, .hidden = hidden };
}

pub const Finished = struct {
    name: []const u8,
    /// From `mainArg`.
    arg: []const u8,
    status: chat.ToolStatus,
    elapsed_ms: u64,
    content: []const u8,
    /// Shown when the call is `ok`.
    changes: ?Changes = null,
};

/// One finished call: a line with its status, then its diff or the output worth seeing. The
/// rows do not point into `f`.
pub fn card(arena: std.mem.Allocator, f: Finished, width: usize) ![]const Row {
    var rows: std.ArrayList(Row) = .empty;
    const mark: struct { []const u8, style.Color, []const u8 } = switch (f.status) {
        .ok => .{ "✓ ", .green, "" },
        .failed => .{ "✗ ", .red, "failed, " },
        .denied => .{ "✗ ", .red, "denied, " },
        .cancelled, .interrupted => .{ "– ", .yellow, "cancelled, " },
    };
    const name = try picker.oneLine(arena, f.name);
    const time = try std.fmt.allocPrint(arena, "  ({s}{s})", .{ mark[2], try duration(arena, f.elapsed_ms) });
    // The status and time stay, the argument is cut.
    const fixed = (picker.cut(arena, &.{ .{ .text = mark[0] }, .{ .text = name }, .{ .text = time } }, 1000) catch unreachable).cols;
    const arg = try picker.cut(arena, &.{ .{ .text = "  " }, .{ .text = try arena.dupe(u8, f.arg) } }, width -| fixed);
    const head = try std.mem.concat(arena, Span, &.{
        &.{ .{ .text = mark[0], .style = .{ .fg = mark[1] } }, .{ .text = name, .style = .{ .bold = true } } },
        arg.spans,
        &.{.{ .text = time, .style = faint }},
    });
    try rows.append(arena, try picker.cut(arena, head, width));

    if (f.status == .ok) if (f.changes) |c| {
        for (c.files) |file| {
            if (file.title.len > 0) try rows.append(arena, try picker.cut(arena, &.{ .{ .text = "  " }, .{ .text = try arena.dupe(u8, file.title), .style = faint } }, width));
            const digits = numberWidth(file.lines);
            for (file.lines) |l| try rows.append(arena, try picker.cut(arena, try diffSpans(arena, l, digits, .strip), width));
        }
        if (c.hidden > 0) try rows.append(arena, try note(arena, "    … {d} more lines", .{c.hidden}, width));
        return rows.items;
    };
    if (f.status == .ok and !std.mem.eql(u8, f.name, "shell")) return rows.items;
    if (f.status == .cancelled or f.status == .interrupted) return rows.items;

    const text = std.mem.trim(u8, try shared.sanitize.strip(arena, f.content), "\n");
    if (text.len == 0) return rows.items;
    const total = std.mem.count(u8, text, "\n") + 1;
    // A command's end says how it went; an error message begins with what matters.
    const skip = if (std.mem.eql(u8, f.name, "shell")) total -| max_output_lines else 0;
    const more = total -| max_output_lines;
    if (skip > 0) try rows.append(arena, try note(arena, "    … {d} more lines (Ctrl-O shows all)", .{more}, width));
    var it = std.mem.splitScalar(u8, text, '\n');
    var i: usize = 0;
    while (it.next()) |l| : (i += 1) {
        if (i < skip) continue;
        if (i == skip + max_output_lines) break;
        const flat = try wrap_mod.expandTabs(arena, cutBytes(l));
        try rows.append(arena, try picker.cut(arena, &.{ .{ .text = "    " }, .{ .text = flat, .style = faint } }, width));
    }
    if (skip == 0 and more > 0) try rows.append(arena, try note(arena, "    … {d} more lines (Ctrl-O shows all)", .{more}, width));
    return rows.items;
}

/// Everything a call would do, with control characters written out: all of it, wrapped.
pub fn effect(arena: std.mem.Allocator, call: chat.ToolCall, preview: ?tools.Preview, width: usize) ![]const Row {
    var rows: std.ArrayList(Row) = .empty;
    if (preview) |p| {
        for (p.files) |file| {
            try put(arena, &rows, &.{.{ .text = try fileTitle(arena, file, .visible), .style = .{ .bold = true } }}, &.{}, width);
            if (!p.texts) continue;
            const ls = try diff.lines(arena, file.old, file.new);
            const digits = numberWidth(ls);
            for (ls) |l| {
                const spans = try diffSpans(arena, l, digits, .visible);
                try put(arena, &rows, spans[1..], spans[0..1], width);
            }
            if (ls.len == 0) try put(arena, &rows, &.{.{ .text = "no line changes", .style = faint }}, &.{}, width);
        }
        if (p.texts) return rows.items;
        try put(arena, &rows, &.{.{ .text = "too large to compare; the whole call:", .style = faint }}, &.{}, width);
    }
    const args = parse(arena, call.args_json) orelse {
        try put(arena, &rows, &.{.{ .text = try shared.sanitize.visible(arena, call.args_json) }}, &.{}, width);
        return rows.items;
    };
    const main = mainKey(args.object);
    if (main) |k| try put(arena, &rows, &.{.{ .text = try shared.sanitize.visible(arena, args.object.get(k).?.string) }}, &.{}, width);
    var it = args.object.iterator();
    while (it.next()) |e| {
        if (main) |k| if (std.mem.eql(u8, k, e.key_ptr.*)) continue;
        const value = switch (e.value_ptr.*) {
            .string => |s| s,
            else => |v| try std.json.Stringify.valueAlloc(arena, v, .{}),
        };
        try put(arena, &rows, &.{
            .{ .text = try std.fmt.allocPrint(arena, "{s}: ", .{try shared.sanitize.visible(arena, e.key_ptr.*)}), .style = faint },
            .{ .text = try shared.sanitize.visible(arena, value) },
        }, &.{}, width);
    }
    return rows.items;
}

fn put(arena: std.mem.Allocator, rows: *std.ArrayList(Row), spans: []const Span, first: []const Span, width: usize) !void {
    const blank = try arena.alloc(Span, first.len);
    for (first, blank) |f, *b| {
        const t = try arena.alloc(u8, f.text.len);
        @memset(t, ' ');
        b.* = .{ .text = t };
    }
    try rows.appendSlice(arena, try wrap_mod.wrap(arena, spans, .{ .width = width, .first = first, .rest = blank, .mode = .exact }));
}

const Safe = enum {
    strip,
    visible,

    fn of(s: Safe, arena: std.mem.Allocator, text: []const u8) ![]const u8 {
        return if (s == .strip) shared.sanitize.strip(arena, text) else shared.sanitize.visible(arena, text);
    }
};

fn fileTitle(arena: std.mem.Allocator, f: tools.preview_mod.File, safe: Safe) ![]const u8 {
    return std.fmt.allocPrint(arena, "{s} {s}{s}{s}{s}", .{
        switch (f.kind) {
            .created => "new file",
            .changed => "change",
            .deleted => "delete",
            .moved => "move",
        },
        try withReal(arena, f.path, f.real, safe),
        if (f.to.len > 0) " to " else "",
        try safe.of(arena, f.to),
        if (f.real_to.len > 0) try withReal(arena, "", f.real_to, safe) else "",
    });
}

/// A path that a symlink leads somewhere else is shown with the file it really names.
fn withReal(arena: std.mem.Allocator, path: []const u8, real: []const u8, safe: Safe) ![]const u8 {
    if (real.len == 0) return safe.of(arena, path);
    return std.fmt.allocPrint(arena, "{s} (really {s})", .{ try safe.of(arena, path), try safe.of(arena, real) });
}

/// The line number, then the sign and the text.
fn diffSpans(arena: std.mem.Allocator, l: diff.Line, digits: usize, safe: Safe) ![]const Span {
    if (l.kind == .gap) return arena.dupe(Span, &.{ .{ .text = "    " }, .{ .text = "⋯", .style = faint } });
    const number = try std.fmt.allocPrint(arena, "{[n]d: >[w]} ", .{ .n = l.number, .w = digits + 2 });
    const sign: []const u8, const s: Style = switch (l.kind) {
        .removed => .{ "- ", .{ .fg = .red } },
        .added => .{ "+ ", .{ .fg = .green } },
        .same => .{ "  ", .{} },
        .gap => unreachable,
    };
    const flat = try wrap_mod.expandTabs(arena, try safe.of(arena, l.text));
    return arena.dupe(Span, &.{
        .{ .text = number, .style = faint },
        .{ .text = sign, .style = s },
        .{ .text = flat, .style = s },
        .{ .text = if (l.open_end and l.kind != .same) " (no line break at the end)" else "", .style = faint },
    });
}

fn numberWidth(ls: []const diff.Line) usize {
    var max: usize = 1;
    for (ls) |l| max = @max(max, l.number);
    return std.math.log10_int(max) + 1;
}

fn note(arena: std.mem.Allocator, comptime fmt: []const u8, args: anytype, width: usize) !Row {
    return picker.cut(arena, &.{.{ .text = try std.fmt.allocPrint(arena, fmt, args), .style = faint }}, width);
}

/// `340 ms`, `1.2 s`, `2 min 05 s`.
pub fn duration(arena: std.mem.Allocator, ms: u64) ![]const u8 {
    if (ms < 1000) return std.fmt.allocPrint(arena, "{d} ms", .{ms});
    if (ms < 60_000) return std.fmt.allocPrint(arena, "{d}.{d} s", .{ ms / 1000, ms % 1000 / 100 });
    return std.fmt.allocPrint(arena, "{d} min {d:0>2} s", .{ ms / 60_000, ms % 60_000 / 1000 });
}

// ---------------------------------------------------------------- tests

fn shown(arena: std.mem.Allocator, rows: []const Row) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (rows) |r| {
        for (r.spans) |s| try out.appendSlice(arena, s.text);
        try out.append(arena, '\n');
    }
    return out.items;
}

const TestArena = struct {
    var arena: std.heap.ArenaAllocator = undefined;
    fn init() std.mem.Allocator {
        arena = .init(std.testing.allocator);
        return arena.allocator();
    }
};

test "R20: cards say how a call went, with five lines of output at most" {
    const a = TestArena.init();
    defer TestArena.arena.deinit();
    const call: chat.ToolCall = .{ .id = "1", .name = "shell", .args_json = "{\"command\":\"npm test\\nx\"}" };
    const arg = try mainArg(a, call);
    try std.testing.expectEqualStrings("npm test", arg);
    const ok = try card(a, .{ .name = "shell", .arg = arg, .status = .ok, .elapsed_ms = 1234, .content = "1\n2\n3\n4\n5\na\t6\n\x1b[31m7\n" }, 80);
    try std.testing.expectEqualStrings("✓ shell  npm test  (1.2 s)\n    … 2 more lines (Ctrl-O shows all)\n    3\n    4\n    5\n    a   6\n    7\n", try shown(a, ok));
    const bad = try card(a, .{ .name = "read", .arg = "a/very/long/path/to/a/file.zig", .status = .failed, .elapsed_ms = 3, .content = "no such file" }, 40);
    try std.testing.expectEqualStrings("✗ read  a/very/long/path  (failed, 3 ms)\n    no such file\n", try shown(a, bad));
    const quiet = try card(a, .{ .name = "read", .arg = "x", .status = .ok, .elapsed_ms = 65_000, .content = "a lot" }, 40);
    try std.testing.expectEqualStrings("✓ read  x  (1 min 05 s)\n", try shown(a, quiet));
    for (ok) |r| try std.testing.expect(r.cols <= 80);
    try std.testing.expectEqualStrings("a, b", try mainArg(a, .{ .id = "", .name = "apply_patch", .args_json = "{\"patch\":\"*** Begin Patch\\n*** Add File: a\\n+x\\n*** Delete File: b\\n*** End Patch\"}" }));
    try std.testing.expectEqualStrings("stop job 2", try mainArg(a, .{ .id = "", .name = "shell", .args_json = "{\"action\":\"stop\",\"id\":2}" }));
    try std.testing.expectEqualStrings("", try mainArg(a, .{ .id = "", .name = "x", .args_json = "[1" }));
}

test "R19: diffs on cards: signs, colours, several files, and forty lines at most" {
    const a = TestArena.init();
    defer TestArena.arena.deinit();
    const edit = try card(a, .{ .name = "edit", .arg = "f", .status = .ok, .elapsed_ms = 1, .content = "", .changes = try changes(a, .{ .files = &.{.{ .kind = .changed, .path = "f", .old = "a\nb\n", .new = "a\n\tc\n" }} }) }, 80);
    try std.testing.expectEqualStrings("✓ edit  f  (1 ms)\n  1   a\n  2 - b\n  2 +     c\n", try shown(a, edit));
    const end = try shown(a, try effect(a, .{ .id = "", .name = "edit", .args_json = "{}" }, .{ .files = &.{.{ .kind = .changed, .path = "f", .real = "/o\x1b/g", .old = "x\ty\n", .new = "x\ty" }} }, 60));
    try std.testing.expectEqualStrings("change f (really /o\\x1b/g)\n  1 - x   y\n  1 + x   y (no line break at the end)\n", end);
    const large = try shown(a, try effect(a, .{ .id = "", .name = "write", .args_json = "{\"path\":\"f\",\"content\":\"x\"}" }, .{ .texts = false, .files = &.{.{ .kind = .moved, .path = "f", .to = "g", .real_to = "/o/g", .old = "", .new = "" }} }, 60));
    try std.testing.expectEqualStrings("move f to g (really /o/g)\ntoo large to compare; the whole call:\nf\ncontent: x\n", large);
    try std.testing.expectEqual(style.Color.red, edit[2].spans[1].style.fg);
    try std.testing.expectEqual(style.Color.green, edit[3].spans[1].style.fg);

    const hundred = shared.text.repeat("x\n", 100);
    const long = try shown(a, try card(a, .{ .name = "write", .arg = "f", .status = .ok, .elapsed_ms = 1, .content = "", .changes = try changes(a, .{ .files = &.{.{ .kind = .created, .path = "f", .old = "", .new = hundred }} }) }, 80));
    try std.testing.expect(std.mem.endsWith(u8, long, "  40 + x\n    … 60 more lines\n"));

    const patch = try shown(a, try card(a, .{ .name = "apply_patch", .arg = "", .status = .ok, .elapsed_ms = 1, .content = "", .changes = try changes(a, .{ .files = &.{
        .{ .kind = .created, .path = "n", .old = "", .new = "1\n" },
        .{ .kind = .moved, .path = "o", .to = "p", .old = "1\n", .new = "2\n" },
        .{ .kind = .deleted, .path = "d", .old = "1\n", .new = "" },
    } }) }, 80));
    for ([_][]const u8{ "new file n\n", "move o to p\n", "  delete d\n", "  1 - 1\n  1 + 2\n" }) |want| try std.testing.expect(std.mem.indexOf(u8, patch, want) != null);
}

test "R14: the prompt shows every argument and every control character" {
    const a = TestArena.init();
    defer TestArena.arena.deinit();
    const shell = try shown(a, try effect(a, .{ .id = "", .name = "shell", .args_json = "{\"background\":true,\"command\":\"ls\\u001b[8m;\\nrm -rf \\u202ex\"}" }, null, 30));
    try std.testing.expectEqualStrings("ls\\x1b[8m;\nrm -rf \\u{202e}x\nbackground: true\n", shell);
    try std.testing.expectEqualStrings("{not json\\x07\n", try shown(a, try effect(a, .{ .id = "", .name = "shell", .args_json = "{not json\x07" }, null, 30)));
    const edit = try effect(a, .{ .id = "", .name = "edit", .args_json = "{}" }, .{ .files = &.{.{ .kind = .changed, .path = "a\x1b", .old = "x\n", .new = "a long line\x07 that wraps\n" }} }, 20);
    try std.testing.expectEqualStrings("change a\\x1b\n  1 - x\n  1 + a long line\\x0\n    7 that wraps\n", try shown(a, edit));
    for (edit) |r| try std.testing.expect(r.cols <= 20);
}
```

- [ ] **Step 3: Register them**

```diff
diff --git a/src/ui/ui.zig b/src/ui/ui.zig
index e80c612..a9c755f 100644
--- a/src/ui/ui.zig
+++ b/src/ui/ui.zig
@@ -15,3 +15,5 @@ test {
     _ = @import("picker.zig");
     _ = @import("complete.zig");
+    _ = @import("diff.zig");
+    _ = @import("cards.zig");
 }
```

- [ ] **Step 4: Run the tests, then commit**

Run: `zig build test -Dtest-filter="R19" && zig build test -Dtest-filter="ui." && task ci`
Expected: PASS

```bash
git add src && git commit -m "feat(ui): diffs, tool cards and permission text"
```

### Task 10: The bridge between the turn and the UI

**Implements:** R11 (cancel ends every wait), R21 (retries are reported), R14 and R16 in part (asking and answering)

**Files:**
- Create: `src/ui/bridge.zig`
- Modify: `src/ui/ui.zig`

**Interfaces:**
- Consumes: `agent.Surface`, `agent.Decision`, `agent.TurnResult.Status`, `tools.Asker`, `tools.Preview`, `tools.outputHandle` (Tasks 1, 2); `cards.mainArg`, `cards.changes`, `cards.Finished` (Task 9); `chat.FinishReason.cutOff`.
- Produces:
  - `bridge.Bridge.init(gpa, io, bridge.Wake{ ctx, f }, cancel: *std.atomic.Value(bool)) Bridge`, `deinit`, `surface() agent.Surface`
  - main task: `drain(out: *std.ArrayList(Item)) !?Outcome`, `answer(seq, Answer{ allow, deny, text }) !bool`
  - turn's task, last: `turnEnded(Outcome{ status | err })`
  - `bridge.Item{ arena, what: What }` with `deinit`; `What`: `text`, `thinking`, `reply_end: ?[]const u8`, `retry`, `failure`, `tool_start{ id, name, arg }`, `tool_end: ToolEnd{ id, card, handle }`, `usage{ record, context_tokens }`, `permission{ seq, call, preview }`, `question{ seq, text, options }`

**Know this first:** an item belongs to the queue as soon as `push` succeeds. Code that waits for an answer afterwards must not free it on an error; that is why `pushPermission` and `pushQuestion` are functions of their own.

- [ ] **Step 1: Create `src/ui/bridge.zig`, with its tests**

```zig
//! Between the task that runs a turn and the main task, which owns the terminal. The turn's
//! task reports through an `agent.Surface`; the main task takes what was reported with `drain`
//! and answers questions with `answer`.
//!
//! The queue is bounded, and a full one makes the turn wait. So the main task must never wait
//! for the turn without draining.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const agent = @import("../agent/agent.zig");
const gateway = @import("../gateway/gateway.zig");
const tools = @import("../tools/tools.zig");
const cards = @import("cards.zig");
const chat = shared.chat;

pub const max_items = 1024;
pub const max_bytes = 4 << 20;
/// Of a result whose whole output is stored in the session.
pub const max_stored_output_bytes = 64 << 10;
/// Of any other result; also the most that Ctrl-O prints.
pub const max_output_bytes = 8 << 20;
const max_message_bytes = 4096;
const wait_slice_ms = 50;

pub const ToolEnd = struct {
    id: []const u8,
    card: cards.Finished,
    /// Where the session has the whole output, when `card.content` does not.
    handle: ?[]const u8,
};

pub const What = union(enum) {
    text: std.ArrayList(u8),
    /// The model sends reasoning.
    thinking,
    /// The model step's text is complete. Says why when it was cut off.
    reply_end: ?[]const u8,
    /// The reply starts over.
    retry: gateway.event.Retry,
    failure: []const u8,
    tool_start: struct { id: []const u8, name: []const u8, arg: []const u8 },
    tool_end: ToolEnd,
    usage: struct { record: chat.Usage, context_tokens: u64 },
    /// Waits for `answer` with this `seq`.
    permission: struct { seq: u64, call: chat.ToolCall, preview: ?tools.Preview },
    question: struct { seq: u64, text: []const u8, options: []const []const u8 },
};

/// One report with everything it points to.
pub const Item = struct {
    arena: std.heap.ArenaAllocator,
    what: What,
    size: usize = 0,

    pub fn deinit(i: *Item) void {
        i.arena.deinit();
    }
};

pub const Outcome = union(enum) {
    status: agent.TurnResult.Status,
    /// `runTurn` failed: the session could not be written, or no memory.
    err: anyerror,
};

pub const Answer = union(enum) { allow, deny, text: []const u8 };

pub const Wake = struct {
    ctx: *anyopaque,
    f: *const fn (*anyopaque) void,
};

pub const Bridge = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    wake: Wake,
    /// The turn's cancel flag.
    cancel: *std.atomic.Value(bool),
    mutex: std.Io.Mutex = .init,
    // Under `mutex`:
    items: std.ArrayList(Item) = .empty,
    bytes: usize = 0,
    ended: ?Outcome = null,
    seq: u64 = 0,
    /// The request that waits for an answer.
    waiting: ?u64 = null,
    given: ?Answer = null,
    // Of the turn's task:
    /// Reset only while nobody waits for it.
    answered: std.Io.Event = .unset,
    /// Kept for the tool that asked; freed at the next question.
    last_text: []u8 = &.{},
    /// The changes of the call that was allowed last, for its card.
    allowed: ?struct { id: []u8, arena: std.heap.ArenaAllocator, changes: cards.Changes } = null,

    /// `cancel` and what `wake` points to must outlive the bridge.
    pub fn init(gpa: std.mem.Allocator, io: std.Io, wake: Wake, cancel: *std.atomic.Value(bool)) Bridge {
        return .{ .gpa = gpa, .io = io, .wake = wake, .cancel = cancel };
    }

    /// After the turn's task has ended.
    pub fn deinit(b: *Bridge) void {
        for (b.items.items) |*i| i.deinit();
        b.items.deinit(b.gpa);
        b.dropGiven();
        b.gpa.free(b.last_text);
        b.forgetAllowed();
        b.* = undefined;
    }

    pub fn surface(b: *Bridge) agent.Surface {
        return .{
            .ctx = b,
            .onEventFn = onEvent,
            .onToolStartFn = onToolStart,
            .onToolResultFn = onToolResult,
            .onToolFinishFn = onToolFinish,
            .onUsageFn = onUsage,
            .askPermissionFn = askPermission,
            .asker = .{ .ctx = b, .askFn = askQuestion },
        };
    }

    // ------------------------------------------------------------ main task

    /// Moves everything reported so far to `out`, in order; the caller frees each item. Returns
    /// how the turn ended once it has, after its last item.
    pub fn drain(b: *Bridge, out: *std.ArrayList(Item)) !?Outcome {
        b.mutex.lockUncancelable(b.io);
        defer b.mutex.unlock(b.io);
        try out.appendSlice(b.gpa, b.items.items);
        b.items.clearRetainingCapacity();
        b.bytes = 0;
        defer b.ended = null;
        return b.ended;
    }

    /// Answers the request `seq`. False when nobody waits for it any more.
    pub fn answer(b: *Bridge, seq: u64, a: Answer) !bool {
        b.mutex.lockUncancelable(b.io);
        defer b.mutex.unlock(b.io);
        if (b.waiting != seq or b.given != null) return false;
        b.given = if (a == .text) .{ .text = try b.gpa.dupe(u8, a.text) } else a;
        b.answered.set(b.io);
        return true;
    }

    // ------------------------------------------------------------ turn's task

    /// The last call for a turn.
    pub fn turnEnded(b: *Bridge, o: Outcome) void {
        b.mutex.lockUncancelable(b.io);
        b.ended = o;
        b.mutex.unlock(b.io);
        b.wake.f(b.wake.ctx);
    }

    fn of(ctx: *anyopaque) *Bridge {
        return @ptrCast(@alignCast(ctx));
    }

    fn onEvent(ctx: *anyopaque, ev: gateway.Event) anyerror!void {
        const b = of(ctx);
        var item = b.new();
        errdefer item.deinit();
        const a = item.arena.allocator();
        item.what = switch (ev) {
            .text_delta => |t| if (t.len == 0) return else text: {
                var list: std.ArrayList(u8) = .empty;
                try list.appendSlice(a, t);
                break :text .{ .text = list };
            },
            .reasoning_delta => .thinking,
            .finish => |f| .{ .reply_end = if (f.cutOff()) |why| try a.dupe(u8, why) else null },
            .retry => |r| .{ .retry = .{ .attempt = r.attempt, .delay_ms = r.delay_ms, .reason = try dupeCut(a, r.reason) } },
            .failure => |f| .{ .failure = try dupeCut(a, f.message) },
            .tool_call_start, .tool_call_delta, .tool_call_end, .usage => return,
        };
        try b.push(&item);
    }

    fn onToolStart(ctx: *anyopaque, call: chat.ToolCall) anyerror!void {
        const b = of(ctx);
        var item = b.new();
        errdefer item.deinit();
        const a = item.arena.allocator();
        item.what = .{ .tool_start = .{ .id = try a.dupe(u8, call.id), .name = try dupeCut(a, call.name), .arg = try mainArg(b, a, call) } };
        try b.push(&item);
    }

    fn onToolResult(_: *anyopaque, _: chat.ToolResult) anyerror!void {}

    /// May run on several tasks at once. Out of memory, the card is missing; the result is safe.
    fn onToolFinish(ctx: *anyopaque, call: chat.ToolCall, r: chat.ToolResult, elapsed_ms: u64) void {
        const b = of(ctx);
        var item = b.new();
        b.toolEnd(&item, call, r, elapsed_ms) catch item.deinit();
    }

    fn toolEnd(b: *Bridge, item: *Item, call: chat.ToolCall, r: chat.ToolResult, elapsed_ms: u64) !void {
        const a = item.arena.allocator();
        const handle = tools.outputHandle(r.content);
        const most: usize = if (handle == null) max_output_bytes else max_stored_output_bytes;
        item.what = .{ .tool_end = .{
            .id = try a.dupe(u8, call.id),
            .handle = if (handle) |h| try a.dupe(u8, h) else null,
            .card = .{
                .name = try dupeCut(a, call.name),
                .arg = try mainArg(b, a, call),
                .status = r.status,
                .elapsed_ms = elapsed_ms,
                .content = try a.dupe(u8, r.content[0..@min(r.content.len, most)]),
            },
        } };
        // Only calls that ask have one, and those run alone.
        if (b.allowed) |x| if (std.mem.eql(u8, x.id, call.id)) {
            const files = try a.alloc(cards.Changes.File, x.changes.files.len);
            for (files, x.changes.files) |*to, f| {
                const lines = try a.dupe(@TypeOf(f.lines[0]), f.lines);
                for (lines) |*l| l.text = try a.dupe(u8, l.text);
                to.* = .{ .title = try a.dupe(u8, f.title), .lines = lines };
            }
            item.what.tool_end.card.changes = .{ .files = files, .hidden = x.changes.hidden };
        };
        try b.push(item);
    }

    fn onUsage(ctx: *anyopaque, record: chat.Usage, context_tokens: u64) void {
        const b = of(ctx);
        var item = b.new();
        item.what = .{ .usage = .{ .record = record, .context_tokens = context_tokens } };
        b.push(&item) catch item.deinit();
    }

    fn askPermission(ctx: *anyopaque, call: chat.ToolCall, preview: ?tools.Preview) agent.Decision {
        const b = of(ctx);
        b.forgetAllowed();
        const a = b.permission(call, preview) catch |e| {
            // Without memory for the question nobody can allow the call.
            if (e == error.Canceled) b.cancel.store(true, .release);
            return .deny;
        };
        if (a != .allow) return .deny;
        if (preview) |p| b.rememberAllowed(call.id, p) catch {};
        return .allow;
    }

    fn permission(b: *Bridge, call: chat.ToolCall, preview: ?tools.Preview) !Answer {
        try b.pushPermission(call, preview);
        return b.wait();
    }

    fn pushPermission(b: *Bridge, call: chat.ToolCall, preview: ?tools.Preview) !void {
        var item = b.new();
        errdefer item.deinit();
        const a = item.arena.allocator();
        item.what = .{ .permission = .{
            .seq = b.request(),
            .call = .{ .id = try a.dupe(u8, call.id), .name = try a.dupe(u8, call.name), .args_json = try a.dupe(u8, call.args_json) },
            .preview = if (preview) |p| copy: {
                const files = try a.dupe(tools.preview_mod.File, p.files);
                for (files) |*f| inline for (.{ "path", "to", "real", "real_to", "old", "new" }) |n| {
                    @field(f, n) = try a.dupe(u8, @field(f, n));
                };
                break :copy .{ .files = files, .texts = p.texts };
            } else null,
        } };
        try b.push(&item);
    }

    fn askQuestion(ctx: *anyopaque, text: []const u8, options: []const []const u8) anyerror![]const u8 {
        const b = of(ctx);
        try b.pushQuestion(text, options);
        const a = try b.wait();
        b.gpa.free(b.last_text);
        b.last_text = if (a == .text) @constCast(a.text) else &.{};
        return b.last_text;
    }

    fn pushQuestion(b: *Bridge, text: []const u8, options: []const []const u8) !void {
        var item = b.new();
        errdefer item.deinit();
        const a = item.arena.allocator();
        const list = try a.alloc([]const u8, options.len);
        for (list, options) |*to, o| to.* = try a.dupe(u8, o);
        item.what = .{ .question = .{ .seq = b.request(), .text = try a.dupe(u8, text), .options = list } };
        try b.push(&item);
    }

    /// The number of a new request. Only one waits at a time.
    fn request(b: *Bridge) u64 {
        b.mutex.lockUncancelable(b.io);
        defer b.mutex.unlock(b.io);
        b.answered.reset();
        b.seq += 1;
        b.waiting = b.seq;
        return b.seq;
    }

    /// The answer to the last `request`. `error.Canceled` when the turn was cancelled meanwhile.
    fn wait(b: *Bridge) error{Canceled}!Answer {
        defer {
            b.mutex.lockUncancelable(b.io);
            b.waiting = null;
            b.dropGiven();
            b.mutex.unlock(b.io);
        }
        while (!b.cancel.load(.acquire)) {
            b.answered.waitTimeout(b.io, .{ .duration = .{ .raw = .fromMilliseconds(wait_slice_ms), .clock = .awake } }) catch |e| switch (e) {
                error.Timeout => continue,
                error.Canceled => return error.Canceled,
            };
            b.mutex.lockUncancelable(b.io);
            defer b.mutex.unlock(b.io);
            defer b.given = null;
            return b.given.?;
        }
        return error.Canceled;
    }

    fn dropGiven(b: *Bridge) void {
        if (b.given) |g| if (g == .text) b.gpa.free(g.text);
        b.given = null;
    }

    fn rememberAllowed(b: *Bridge, id: []const u8, p: tools.Preview) !void {
        var arena = std.heap.ArenaAllocator.init(b.gpa);
        errdefer arena.deinit();
        const summary = try cards.changes(arena.allocator(), p);
        const own = try b.gpa.dupe(u8, id);
        b.allowed = .{ .id = own, .arena = arena, .changes = summary };
    }

    fn forgetAllowed(b: *Bridge) void {
        if (b.allowed) |*x| {
            x.arena.deinit();
            b.gpa.free(x.id);
        }
        b.allowed = null;
    }

    fn new(b: *Bridge) Item {
        return .{ .arena = .init(b.gpa), .what = .thinking };
    }

    /// Takes over `item` unless it fails. Waits while the queue is full, also after a cancel:
    /// the main task goes on draining.
    fn push(b: *Bridge, item: *Item) !void {
        // A wait here must not use up a cancel that the turn has to see.
        const was = b.io.swapCancelProtection(.blocked);
        defer _ = b.io.swapCancelProtection(was);
        item.size = item.arena.queryCapacity();
        while (!try b.tryPush(item)) b.io.sleep(.fromMilliseconds(2), .awake) catch unreachable; // blocked
        b.wake.f(b.wake.ctx);
    }

    fn tryPush(b: *Bridge, item: *Item) !bool {
        b.mutex.lockUncancelable(b.io);
        defer b.mutex.unlock(b.io);
        const n = b.items.items.len;
        if (n > 0 and b.bytes + item.size > max_bytes) return false;
        if (n > 0) {
            const last = &b.items.items[n - 1];
            if (item.what == .thinking and last.what == .thinking) {
                item.deinit();
                return true;
            }
            if (item.what == .text and last.what == .text) {
                const before = last.arena.queryCapacity();
                try last.what.text.appendSlice(last.arena.allocator(), item.what.text.items);
                b.bytes += last.arena.queryCapacity() - before;
                item.deinit();
                return true;
            }
        }
        if (n == max_items) return false;
        try b.items.append(b.gpa, item.*);
        b.bytes += item.size;
        return true;
    }
};

fn dupeCut(a: std.mem.Allocator, text: []const u8) ![]const u8 {
    return a.dupe(u8, text[0..@min(text.len, max_message_bytes)]);
}

/// Parses the arguments outside the item: they can be a whole file.
fn mainArg(b: *Bridge, a: std.mem.Allocator, call: chat.ToolCall) ![]const u8 {
    var scratch = std.heap.ArenaAllocator.init(b.gpa);
    defer scratch.deinit();
    return a.dupe(u8, try cards.mainArg(scratch.allocator(), call));
}

// ---------------------------------------------------------------- tests

const Harness = struct {
    b: Bridge,
    cancel: std.atomic.Value(bool) = .init(false),
    wakes: std.atomic.Value(u32) = .init(0),
    got: std.ArrayList(Item) = .empty,

    fn init() !*Harness {
        const h = try std.testing.allocator.create(Harness);
        h.* = .{ .b = undefined };
        h.b = .init(std.testing.allocator, std.testing.io, .{ .ctx = h, .f = wakeUp }, &h.cancel);
        return h;
    }
    fn deinit(h: *Harness) void {
        for (h.got.items) |*i| i.deinit();
        h.got.deinit(std.testing.allocator);
        h.b.deinit();
        std.testing.allocator.destroy(h);
    }
    fn wakeUp(ctx: *anyopaque) void {
        const h: *Harness = @ptrCast(@alignCast(ctx));
        _ = h.wakes.fetchAdd(1, .acq_rel);
    }
    /// Drains until there are `n` items.
    fn until(h: *Harness, n: usize) !void {
        for (0..1000) |_| {
            _ = try h.b.drain(&h.got);
            if (h.got.items.len >= n) return;
            try std.testing.io.sleep(.fromMilliseconds(5), .awake);
        }
        return error.NothingCame;
    }
};

test "reports come in order; text and reasoning are joined; the end comes last" {
    const h = try Harness.init();
    defer h.deinit();
    const s = h.b.surface();
    for ([_]gateway.Event{ .{ .reasoning_delta = "a" }, .{ .reasoning_delta = "b" }, .{ .text_delta = "x" }, .{ .text_delta = "" }, .{ .text_delta = "y" }, .{ .usage = .{} }, .{ .finish = .length } }) |ev| try s.onEvent(ev);
    const long = try std.testing.allocator.alloc(u8, max_stored_output_bytes + 10);
    defer std.testing.allocator.free(long);
    @memset(long, 'a');
    s.onToolFinish(.{ .id = "1", .name = "read", .args_json = "{\"path\":\"p\"}" }, .{ .call_id = "1", .name = "read", .content = long, .status = .ok }, 7);
    h.b.turnEnded(.{ .status = .done });
    const end = try h.b.drain(&h.got);
    try std.testing.expectEqual(agent.TurnResult.Status.done, end.?.status);
    try std.testing.expectEqual(null, try h.b.drain(&h.got));
    const i = h.got.items;
    try std.testing.expectEqual(@as(usize, 4), i.len);
    try std.testing.expect(i[0].what == .thinking);
    try std.testing.expectEqualStrings("xy", i[1].what.text.items);
    try std.testing.expect(i[2].what.reply_end != null);
    const t = i[3].what.tool_end;
    try std.testing.expectEqualStrings("p", t.card.arg);
    try std.testing.expectEqual(long.len, t.card.content.len); // not stored elsewhere, so whole
    try std.testing.expectEqual(@as(u64, 7), t.card.elapsed_ms);
    try std.testing.expect(h.wakes.load(.acquire) > 0);
}

test "a full queue makes the turn wait, and nothing is lost" {
    const h = try Harness.init();
    defer h.deinit();
    const Producer = struct {
        fn run(b: *Bridge) anyerror!void {
            const big = try std.testing.allocator.alloc(u8, max_bytes + 1);
            defer std.testing.allocator.free(big);
            @memset(big, 'b');
            const s = b.surface();
            try s.onEvent(.{ .text_delta = big }); // larger than the limit: alone
            for (0..3 * max_items) |i| {
                try s.onEvent(.{ .finish = .stop });
                if (i == 10) b.cancel.store(true, .release); // goes on after a cancel
            }
            b.turnEnded(.{ .status = .cancelled });
        }
    };
    var fut = try std.testing.io.concurrent(Producer.run, .{&h.b});
    defer fut.cancel(std.testing.io) catch {};
    for (0..5000) |_| {
        if (try h.b.drain(&h.got)) |_| break;
        try std.testing.io.sleep(.fromMilliseconds(2), .awake);
    } else return error.NeverEnded;
    try std.testing.expectEqual(@as(usize, 3 * max_items + 1), h.got.items.len);
    try std.testing.expectEqual(@as(usize, max_bytes + 1), h.got.items[0].what.text.items.len);
}

test "R14, R16: answers reach the one that asked, and only that one" {
    const h = try Harness.init();
    defer h.deinit();
    const s = h.b.surface();
    const io = std.testing.io;
    const call: chat.ToolCall = .{ .id = "7", .name = "edit", .args_json = "{\"path\":\"f\"}" };
    const preview: tools.Preview = .{ .files = &.{.{ .kind = .changed, .path = "f", .real = "/r", .old = "a\n", .new = "b\n" }} };

    var ask = try io.concurrent(agent.Surface.askPermission, .{ s, call, preview });
    try h.until(1);
    const p = h.got.items[0].what.permission;
    try std.testing.expectEqualStrings("b\n", p.preview.?.files[0].new);
    try std.testing.expectEqualStrings("/r", p.preview.?.files[0].real);
    try std.testing.expect(!try h.b.answer(p.seq + 1, .allow));
    try std.testing.expect(try h.b.answer(p.seq, .allow));
    try std.testing.expectEqual(agent.Decision.allow, ask.await(io));
    try std.testing.expect(!try h.b.answer(p.seq, .deny)); // too late
    s.onToolFinish(call, .{ .call_id = "7", .name = "edit", .content = "ok", .status = .ok }, 1);
    try h.until(2);
    try std.testing.expectEqual(@as(usize, 2), h.got.items[1].what.tool_end.card.changes.?.files[0].lines.len);

    for ([_][]const u8{ "blue", "red" }) |text| {
        const n = h.got.items.len;
        var q = try io.concurrent(tools.Asker.ask, .{ s.asker.?, "which?", &[_][]const u8{ "red", "blue" } });
        try h.until(n + 1);
        const it = h.got.items[n].what.question;
        try std.testing.expectEqualStrings("blue", it.options[1]);
        try std.testing.expect(try h.b.answer(it.seq, .{ .text = text }));
        try std.testing.expectEqualStrings(text, try q.await(io));
    }
}

test "R11: a cancel ends the wait for an answer" {
    const h = try Harness.init();
    defer h.deinit();
    const s = h.b.surface();
    const io = std.testing.io;
    var ask = try io.concurrent(agent.Surface.askPermission, .{ s, chat.ToolCall{ .id = "1", .name = "shell", .args_json = "{}" }, null });
    try h.until(1);
    h.cancel.store(true, .release);
    try std.testing.expectEqual(agent.Decision.deny, ask.await(io));
    try std.testing.expect(!try h.b.answer(h.got.items[0].what.permission.seq, .allow));
    try std.testing.expectError(error.Canceled, s.asker.?.ask("q", &.{}));

    // The task itself is cancelled: the turn has to hear of it.
    h.cancel.store(false, .release);
    var again = try io.concurrent(agent.Surface.askPermission, .{ s, chat.ToolCall{ .id = "1", .name = "shell", .args_json = "{}" }, null });
    try h.until(3);
    try std.testing.expectEqual(agent.Decision.deny, again.cancel(io));
    try std.testing.expect(h.cancel.load(.acquire));
}
```

- [ ] **Step 2: Register it**

```diff
diff --git a/src/ui/ui.zig b/src/ui/ui.zig
index a9c755f..3f19faf 100644
--- a/src/ui/ui.zig
+++ b/src/ui/ui.zig
@@ -17,3 +17,4 @@ test {
     _ = @import("diff.zig");
     _ = @import("cards.zig");
+    _ = @import("bridge.zig");
 }
```

- [ ] **Step 3: Run the tests often, then commit**

Run: `for i in $(seq 1 50); do zig build test -Dtest-filter="ui.bridge" || break; done && task ci`
Expected: 50 passes, and `task ci` passes.

```bash
git add src && git commit -m "feat(ui): bounded bridge from the turn to the UI"
```

### Task 11: The app: start, turns, footer, exit

**Implements:** R1, R2, R3, R4, R5, R6, R7, R10, R11, R12, R21, R22, R23 (footer), R28, R29 (start), R31

Permission requests are denied and questions get an empty answer until Task 12.

**Files:**
- Create: `src/ui/footer.zig`, `src/ui/view.zig`, `src/ui/app.zig`, `src/ui/run.zig`, `src/cli/ui_cmd.zig`, `tests/e2e/term.zig`, `tests/e2e/ui.zig`
- Modify: `src/ui/ui.zig`, `src/cli/cli.zig` (`run`), `src/cli/help.zig` (`text`), `src/main.zig` (panic handler), `src/gateway/stream.zig` (`Gateway.busy`), `src/runtime/runtime.zig` (`Runtime.busy`), `build.zig` (modules of the e2e tests), `tests/e2e/e2e.zig`

**Interfaces:**
- Consumes: `Bridge` (Task 10), `cards` (Task 9), `Editor`, `Complete`, `picker.cut` (Task 8), `markdown.Stream` (Task 7), `Live.frame`, `Live.erase` (Task 6), `Tty`, `keys.Decoder` (Task 5), `runtime.Conversation.start`, `runtime.Ledger` (Task 3), `FetchJobs.busy` (Task 1).
- Produces:
  - `ui.run(ui.Options{ gpa, io, env, cont, resume_id, model, in, out, cwd, load }, err: *std.Io.Writer) !u8`, `ui.tty`
  - `app.App`: `init(gpa, size)`, `input(keys.Event, now)`, `loaded(model, now)`, `resumed(*Conversation)`, `report(*const bridge.Item, now)`, `turnEnded(bridge.Outcome, now)`, `note(text, style)`, `frame(arena, now) !Frame`, `wroteFinished()`, `nextChange(now) ?u32`, `actions: std.ArrayList(Action{ send, cancel, quit, answer })`; `app.Harness` for tests
  - `view.Heights`, `view.fit(want, max) Heights`; `footer.row(arena, model, ledger, width)`, `footer.money(arena, pico)`, `footer.tokens(arena, n)`
  - `Gateway.busy() bool`, `Runtime.busy() bool`
  - `tests/e2e/term.zig` `Term`: `start(p, args)`, `startSized`, `send`, `see`, `gone`, `count`, `all`, `resize`, `signal`, `exit() !u8`

**Know this first:**
- `App` does no I/O and starts nothing. It puts what it wants into `actions`, and `run.zig` does it. That keeps the state machine testable with a made-up clock.
- The main task must never wait for the turn without draining the bridge (`waitForTurn`).
- `conv.history` belongs to the turn's task while a turn runs. The main task touches only `conv.ledger`.

- [ ] **Step 1: Let the gateway and the runtime say whether freeing them would wait**

```diff
diff --git a/src/gateway/stream.zig b/src/gateway/stream.zig
index f9348a9..5bb14a4 100644
--- a/src/gateway/stream.zig
+++ b/src/gateway/stream.zig
@@ -103,4 +103,10 @@ pub const Gateway = struct {
     }
 
+    /// Whether `deinit` would have to wait.
+    pub fn busy(self: *Gateway) bool {
+        self.reapFinishedOrphans();
+        return self.orphans.items.len > 0;
+    }
+
     pub fn run(self: *Gateway, req: event.Request, model_ref: []const u8, sink: event.Sink, cancel: *const std.atomic.Value(bool)) !Outcome {
         self.reapFinishedOrphans();
@@ -1181,4 +1187,5 @@ test "an attempt that ignores cancellation is left behind, not waited for" {
     try std.testing.expect(nowAwake(io) - t0 < 1000);
     try std.testing.expectEqual(@as(usize, 1), h.gw.orphans.items.len);
+    try std.testing.expect(h.gw.busy());
     // Let it go; `deinit` (deferred above) reaps it, and the attempt never reaches the network.
     stuck.release.store(1, .release);
diff --git a/src/runtime/runtime.zig b/src/runtime/runtime.zig
index e98f202..c3f43ca 100644
--- a/src/runtime/runtime.zig
+++ b/src/runtime/runtime.zig
@@ -90,4 +90,9 @@ pub const Runtime = struct {
     }
 
+    /// Whether a request that was stopped has not ended yet, so that `deinit` would wait.
+    pub fn busy(self: *Runtime) bool {
+        return self.gw.busy() or self.tool_state.fetches.busy(self.io);
+    }
+
     /// Kills background shell jobs, waits for abandoned model attempts, then frees
     /// everything. Close any session first: tools that use it have ended by then.
@@ -145,4 +150,5 @@ test "initWith loads project config, finds the root, and deinit frees everything
     try std.testing.expectEqualStrings(home, rt.home);
     try std.testing.expect(rt.registry.find("read") != null);
+    try std.testing.expect(!rt.busy());
     try std.testing.expect(!rt.cancel.load(.acquire));
     try std.testing.expect(std.mem.indexOf(u8, warn.buffered(), "cx: warning: ") != null);
```

- [ ] **Step 2: Create `src/ui/footer.zig`, with its test**

```zig
//! The last row: model, mode, context use and cost. Also how tokens and money are written.
const std = @import("std");
const gateway = @import("../gateway/gateway.zig");
const runtime = @import("../runtime/runtime.zig");
const picker = @import("picker.zig");
const style = @import("style.zig");
const Row = @import("wrap.zig").Row;
const Span = style.Span;

const faint: style.Style = .{ .fg = .gray };

/// `model` is empty while there is none, null while cx still loads.
pub fn row(arena: std.mem.Allocator, model: ?[]const u8, ledger: ?*const runtime.Ledger, width: usize) !Row {
    const name = if (model) |m| (if (m.len > 0) m else "no model") else "loading…";
    const used = if (ledger) |l| l.context_tokens else null;
    const context = if (used != null and model != null and model.?.len > 0)
        try std.fmt.allocPrint(arena, "context {d}%", .{percent(used.?, window(model.?))})
    else
        "context –";
    return picker.cut(arena, &.{
        .{ .text = try picker.oneLine(arena, name), .style = .{ .fg = .cyan } },
        .{ .text = " · ask · ", .style = faint },
        .{ .text = context, .style = faint },
        .{ .text = " · ", .style = faint },
        .{ .text = try cost(arena, model orelse "", ledger), .style = faint },
    }, width);
}

fn window(model: []const u8) u64 {
    const ref = gateway.models.splitRef(model) catch return gateway.models.lookup("", "").context_window;
    return gateway.models.lookup(ref.provider, ref.model).context_window;
}

fn percent(used: u64, all: u64) u64 {
    return (used *| 100) / @max(all, 1);
}

/// The session's cost; tokens when nothing has a price; a `+` when only a part has one.
fn cost(arena: std.mem.Allocator, model: []const u8, ledger: ?*const runtime.Ledger) ![]const u8 {
    const t = if (ledger) |l| l.total() else null;
    if (t == null or ledger.?.rows.items.len == 0)
        return if (gateway.prices.cost(model, .{}) != null) "$0.00" else "0 tokens";
    if (!t.?.priced) return std.fmt.allocPrint(arena, "{s} tokens", .{try tokens(arena, t.?.row.usage.input_tokens +| t.?.row.usage.output_tokens)});
    return std.fmt.allocPrint(arena, "{s}{s}", .{ try money(arena, t.?.row.cost), if (t.?.row.unpriced) "+" else "" });
}

/// From 10^-12 dollars: `$1.24`, and four digits below ten cents.
pub fn money(arena: std.mem.Allocator, pico: u64) ![]const u8 {
    const ten_thousandths = (pico +| 50_000_000) / 100_000_000;
    if (ten_thousandths < 1000) return if (pico == 0) "$0.00" else std.fmt.allocPrint(arena, "$0.{d:0>4}", .{ten_thousandths});
    const cents = (pico +| 5_000_000_000) / 10_000_000_000;
    return std.fmt.allocPrint(arena, "${d}.{d:0>2}", .{ cents / 100, cents % 100 });
}

/// `950`, `12.3k`, `4.5M`.
pub fn tokens(arena: std.mem.Allocator, n: u64) ![]const u8 {
    if (n < 1000) return std.fmt.allocPrint(arena, "{d}", .{n});
    if (n < 1_000_000) return std.fmt.allocPrint(arena, "{d}.{d}k", .{ n / 1000, n % 1000 / 100 });
    return std.fmt.allocPrint(arena, "{d}.{d}M", .{ n / 1_000_000, n % 1_000_000 / 100_000 });
}

test "R22, R23: the footer" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var l = runtime.Ledger.init(std.testing.allocator);
    defer l.deinit();
    const expect = struct {
        fn f(al: std.mem.Allocator, model: ?[]const u8, ledger: *const runtime.Ledger, want: []const u8) !void {
            var out: std.ArrayList(u8) = .empty;
            for ((try row(al, model, ledger, 100)).spans) |s| try out.appendSlice(al, s.text);
            try std.testing.expectEqualStrings(want, out.items);
        }
    }.f;
    try expect(a, null, &l, "loading… · ask · context – · 0 tokens");
    try expect(a, "", &l, "no model · ask · context – · 0 tokens");
    try expect(a, "anthropic/claude-sonnet-5-5", &l, "anthropic/claude-sonnet-5-5 · ask · context – · $0.00");
    try l.add("fake/m", .{ .input_tokens = 60_000, .output_tokens = 4_000 }, 64_000);
    try expect(a, "fake/m", &l, "fake/m · ask · context 50% · 64.0k tokens");
    try l.add("anthropic/claude-sonnet-5-5", .{ .input_tokens = 1_000_000 }, 500_000);
    const t = l.total().row.cost;
    try expect(a, "anthropic/claude-sonnet-5-5", &l, try std.fmt.allocPrint(a, "anthropic/claude-sonnet-5-5 · ask · context 50% · {s}+", .{try money(a, t)}));
    try std.testing.expectEqualStrings("$0.0012", try money(a, 1_200_000_000));
    try std.testing.expectEqualStrings("$12.35", try money(a, 12_345_000_000_000));
    try std.testing.expectEqualStrings("4.5M", try tokens(a, 4_540_000));
    try std.testing.expectEqual(@as(usize, 10), (try row(a, "fake/m", &l, 10)).cols);
}
```

- [ ] **Step 3: Create `src/ui/view.zig`, with its test**

```zig
//! How many rows each part of the live region gets.
const std = @import("std");

/// From top to bottom.
pub const Heights = struct {
    /// The open block of the reply. Loses its first rows.
    reply: usize = 0,
    /// An empty row under the transcript.
    space: usize = 0,
    tools: usize = 0,
    status: usize = 0,
    queued: usize = 0,
    notice: usize = 0,
    /// What a permission or question prompt says, and the row or rows that take the answer.
    prompt: usize = 0,
    answer: usize = 0,
    composer: usize = 0,
    /// A picker or the completion list.
    list: usize = 0,
    footer: usize = 0,

    pub fn total(h: Heights) usize {
        var n: usize = 0;
        inline for (comptime std.meta.fieldNames(Heights)) |f| n += @field(h, f);
        return n;
    }
};

/// `want`, made smaller until it has at most `max` rows. `max` is at least 2.
pub fn fit(want: Heights, max: usize) Heights {
    var h = want;
    const steps = [_]struct { []const u8, usize }{
        .{ "space", 0 },  .{ "reply", 0 },    .{ "tools", 1 },  .{ "list", 1 },
        .{ "prompt", 1 }, .{ "composer", 1 }, .{ "notice", 0 }, .{ "queued", 0 },
        .{ "tools", 0 },  .{ "list", 0 },     .{ "prompt", 0 }, .{ "status", 0 },
        .{ "footer", 0 }, .{ "answer", 1 },
    };
    inline for (steps) |s| {
        const over = h.total() -| max;
        const field = &@field(h, s[0]);
        field.* -= @min(over, field.* -| s[1]);
    }
    return h;
}

test "R6: parts shrink in order and the composer and footer stay" {
    const want: Heights = .{ .reply = 12, .space = 1, .tools = 3, .status = 1, .queued = 1, .composer = 10, .list = 8, .footer = 1 };
    try std.testing.expectEqual(want, fit(want, 37));
    try std.testing.expectEqual(@as(usize, 2), fit(want, 26).reply);
    const h = fit(want, 8);
    try std.testing.expectEqual(Heights{ .tools = 1, .status = 1, .queued = 1, .composer = 3, .list = 1, .footer = 1 }, h);
    const tiny = fit(want, 5);
    try std.testing.expectEqual(Heights{ .tools = 1, .status = 1, .composer = 1, .list = 1, .footer = 1 }, tiny);
    const prompt: Heights = .{ .reply = 4, .space = 1, .tools = 1, .status = 1, .queued = 1, .notice = 1, .prompt = 60, .answer = 2, .footer = 1 };
    try std.testing.expectEqual(Heights{ .prompt = 1, .answer = 2, .status = 1, .footer = 1 }, fit(prompt, 5));
    for (2..70) |max| try std.testing.expect(fit(prompt, max).total() <= max and fit(want, max).total() <= max);
}
```

- [ ] **Step 4: Create `src/ui/app.zig`, with its tests**

```zig
//! The UI's state: what keys, the turn's reports and the clock do to it, and how it looks.
//! Does no I/O and starts nothing: the loop in `run.zig` carries out `actions` and writes frames.
//! Times are milliseconds of a clock that only runs forward.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const runtime = @import("../runtime/runtime.zig");
const bridge = @import("bridge.zig");
const cards = @import("cards.zig");
const editor_mod = @import("editor.zig");
const footer = @import("footer.zig");
const keys = @import("keys.zig");
const markdown = @import("markdown.zig");
const picker = @import("picker.zig");
const style = @import("style.zig");
const view = @import("view.zig");
const wrap_mod = @import("wrap.zig");
const Complete = @import("complete.zig").Complete;
const Cursor = @import("live.zig").Cursor;
const Row = wrap_mod.Row;
const Size = @import("tty.zig").Size;
const Span = style.Span;

pub const no_model_text = "no model is set: choose one with /model, or set \"model\" in the config";
const min_size: Size = .{ .cols = 20, .rows = 6 };
const max_composer_rows = 10;
const notice_ms = 4000;
const quit_window_ms = 2000;
/// Raw bytes of one paste; with more it cannot fit the composer.
const max_paste_bytes = 2 * editor_mod.max_bytes;
/// Finished rows kept back while the terminal is too small.
const max_held_rows = 10_000;

const faint: style.Style = .{ .fg = .gray };
const blank: Row = .{ .spans = &.{}, .cols = 0 };

pub const Action = union(enum) {
    /// Run a turn. The text belongs to whoever takes the action.
    send: []u8,
    cancel,
    quit,
    answer: struct { seq: u64, answer: bridge.Answer },
};

pub const Frame = struct { finished: []const Row, rows: []const Row, cursor: ?Cursor };

pub const App = struct {
    gpa: std.mem.Allocator,
    size: Size,
    phase: enum { loading, idle, running } = .loading,
    /// Taken by the loop after every call.
    actions: std.ArrayList(Action) = .empty,

    // The transcript: rows that the next frame writes for good.
    out: std.heap.ArenaAllocator,
    finished: std.ArrayList(Row) = .empty,
    /// What the last finished row belongs to, for the empty rows between parts.
    last: Kind = .none,

    // The reply that arrives.
    md: markdown.Stream,
    clean: shared.sanitize.Stream = .{},
    /// A block of this step is in the transcript.
    step_written: bool = false,

    // What runs.
    tools: std.ArrayList(Running) = .empty,
    doing: enum { waiting, thinking, writing } = .waiting,
    since: i64 = 0,
    /// Why and how the model request is tried again; owned.
    retry: ?[]u8 = null,

    editor: editor_mod.Editor,
    complete: Complete = .{},
    paste: std.ArrayList(u8) = .empty,
    paste_too_long: bool = false,
    /// Sent when the turn, or loading, ends; owned.
    queued: ?[]u8 = null,
    notice: ?Notice = null,
    /// Until then a second Ctrl-C quits.
    quit_until: i64 = std.math.minInt(i64),

    /// Null while loading; owned.
    model: ?[]u8 = null,
    /// The open session's; borrowed.
    ledger: ?*runtime.Ledger = null,

    const Kind = enum { none, user, reply, card, note };
    const Running = struct { id: []u8, label: []u8, since: i64 };
    const Notice = struct { text: []const u8, until: i64 };

    pub fn init(gpa: std.mem.Allocator, size: Size) App {
        return .{ .gpa = gpa, .size = size, .out = .init(gpa), .md = .init(gpa), .editor = .init(gpa) };
    }

    pub fn deinit(app: *App) void {
        for (app.actions.items) |a| if (a == .send) app.gpa.free(a.send);
        app.actions.deinit(app.gpa);
        app.out.deinit();
        app.md.deinit();
        app.clearTools();
        app.tools.deinit(app.gpa);
        app.setRetry(null);
        app.editor.deinit();
        app.paste.deinit(app.gpa);
        if (app.queued) |q| app.gpa.free(q);
        if (app.model) |m| app.gpa.free(m);
        app.* = undefined;
    }

    // ------------------------------------------------------------ input

    pub fn input(app: *App, ev: keys.Event, now: i64) !void {
        switch (ev) {
            .key => |k| try app.key(k, now),
            .paste_start => {
                app.paste.clearRetainingCapacity();
                app.paste_too_long = false;
            },
            .paste => |bytes| {
                if (app.paste.items.len + bytes.len > max_paste_bytes) app.paste_too_long = true;
                if (!app.paste_too_long) try app.paste.appendSlice(app.gpa, bytes);
            },
            .paste_end => {
                defer app.paste.clearAndFree(app.gpa);
                if (app.paste_too_long) return app.say(too_long_text, now);
                const text = try editor_mod.cleanPaste(app.gpa, app.paste.items);
                defer app.gpa.free(text);
                try app.edited(try app.editor.insert(text), now);
            },
        }
    }

    fn key(app: *App, k: keys.Key, now: i64) !void {
        if (try app.complete.key(&app.editor, k)) return;
        if (k.code == .esc) return app.stop();
        if (k.isCtrl('c')) return app.interrupt(now);
        if (k.isCtrl('d') and app.editor.text.items.len == 0) {
            if (app.phase != .running) try app.actions.append(app.gpa, .quit);
            return;
        }
        if (k.code == .enter and k.plain()) return app.submit(now);
        try app.edited(try app.editor.key(k), now);
    }

    const too_long_text = "that does not fit: the composer holds 256 KiB";

    fn edited(app: *App, r: editor_mod.Result, now: i64) !void {
        if (r == .too_long) app.say(too_long_text, now);
        app.complete.update(&app.editor);
    }

    /// Esc: ends the turn. Before cx has loaded, takes the waiting message back.
    fn stop(app: *App) !void {
        switch (app.phase) {
            .running => try app.actions.append(app.gpa, .cancel),
            .loading => try app.takeBack(),
            .idle => {},
        }
    }

    fn interrupt(app: *App, now: i64) !void {
        if (app.phase == .running or app.queued != null) return app.stop();
        if (app.editor.text.items.len > 0) {
            app.editor.clear();
            app.complete.update(&app.editor);
            return;
        }
        if (now < app.quit_until) return app.actions.append(app.gpa, .quit);
        app.quit_until = now + quit_window_ms;
        app.notice = .{ .text = "press Ctrl-C again to quit", .until = app.quit_until };
    }

    fn submit(app: *App, now: i64) !void {
        const text = app.editor.text.items;
        if (shared.chat.isBlank(text)) return;
        if (app.phase != .idle) {
            if (app.queued != null) return app.say("a message is already queued", now);
            app.queued = try app.gpa.dupe(u8, text);
        } else {
            if (app.model.?.len == 0) return app.say(no_model_text, now);
            try app.start(text, now);
        }
        try app.editor.remember(text);
        app.editor.clear();
        app.complete.update(&app.editor);
    }

    /// Starts a turn with a copy of `text`.
    fn start(app: *App, text: []const u8, now: i64) !void {
        const own = try app.gpa.dupe(u8, text);
        errdefer app.gpa.free(own);
        try app.actions.append(app.gpa, .{ .send = own });
        try app.user(text);
        app.phase = .running;
        app.step_written = false;
        app.working(.waiting, now);
    }

    /// The queued message goes back into the composer, before what was typed since.
    fn takeBack(app: *App) !void {
        const q = app.queued orelse return;
        app.queued = null;
        defer app.gpa.free(q);
        const draft = app.editor.text.items;
        if (q.len + 1 + draft.len > editor_mod.max_bytes)
            return app.note("the queued message was not sent; the Up key brings it back", .{ .fg = .yellow });
        const both = try std.mem.concat(app.gpa, u8, if (draft.len > 0) &.{ q, "\n", draft } else &.{q});
        defer app.gpa.free(both);
        try app.editor.set(both);
        app.complete.update(&app.editor);
    }

    /// `text` is static.
    fn say(app: *App, text: []const u8, now: i64) void {
        app.notice = .{ .text = text, .until = now + notice_ms };
    }

    // ------------------------------------------------------------ what happened

    /// cx has loaded; `model` is empty when none is set.
    pub fn loaded(app: *App, model: []const u8, now: i64) !void {
        app.model = try app.gpa.dupe(u8, model);
        app.phase = .idle;
        if (app.queued == null) return;
        if (model.len == 0) {
            try app.takeBack();
            return app.say(no_model_text, now);
        }
        try app.sendQueued(now);
    }

    /// For the Up key: a message of an earlier run, as it would be typed.
    fn recall(app: *App, text: []const u8) !void {
        const t = try shared.sanitize.strip(app.gpa, text);
        defer app.gpa.free(t);
        if (!std.mem.startsWith(u8, t, "/")) return app.editor.remember(t);
        const typed = try std.mem.concat(app.gpa, u8, &.{ "/", t });
        defer app.gpa.free(typed);
        try app.editor.remember(typed);
    }

    /// Shows where a session that was opened again stands. The model gets all of its history.
    pub fn resumed(app: *App, conv: *runtime.Conversation) !void {
        app.ledger = &conv.ledger;
        const all = conv.history.items;
        var last_user: ?usize = null;
        for (all, 0..) |m, i| if (m.role == .user) {
            last_user = i;
            try app.recall(m.text);
        };
        const at = last_user orelse return app.note("the session is empty", faint);
        if (at > 0) try app.noteFmt("{d} earlier messages", .{at}, faint);
        const prompt = try shared.sanitize.strip(app.gpa, all[at].text);
        defer app.gpa.free(prompt);
        try app.user(prompt);
        var i = all.len;
        while (i > at) : (i -= 1) if (all[i - 1].role == .assistant and !shared.chat.isBlank(all[i - 1].text)) {
            var rows: std.ArrayList(Row) = .empty;
            const text = try shared.sanitize.strip(app.gpa, all[i - 1].text);
            defer app.gpa.free(text);
            try app.md.feed(app.out.allocator(), text, app.width(), &rows);
            try app.md.finish(app.out.allocator(), app.width(), &rows);
            return app.add(.reply, rows.items);
        };
    }

    fn sendQueued(app: *App, now: i64) !void {
        const q = app.queued orelse return;
        app.queued = null;
        defer app.gpa.free(q);
        try app.start(q, now);
    }

    /// Something the turn reported. The caller frees `item` afterwards.
    pub fn report(app: *App, item: *const bridge.Item, now: i64) !void {
        switch (item.what) {
            .thinking => app.working(.thinking, now),
            .text => |t| {
                app.working(.writing, now);
                var text: std.ArrayList(u8) = .empty;
                defer text.deinit(app.gpa);
                try app.clean.feed(app.gpa, &text, t.items);
                var rows: std.ArrayList(Row) = .empty;
                try app.md.feed(app.out.allocator(), text.items, app.width(), &rows);
                try app.replyRows(rows.items);
            },
            .reply_end => |why| {
                try app.endReply();
                if (why) |w| try app.noteFmt("the reply is incomplete: {s}", .{w}, .{ .fg = .yellow });
                app.working(.waiting, now);
            },
            .retry => |r| {
                app.md.reset();
                app.clean = .{};
                if (app.step_written) try app.note("the reply starts over", .{ .fg = .yellow });
                app.step_written = false;
                app.working(.waiting, now);
                const reason = try shared.sanitize.strip(app.gpa, r.reason);
                defer app.gpa.free(reason);
                var buf: [32]u8 = undefined;
                var fba: std.heap.FixedBufferAllocator = .init(&buf);
                app.setRetry(try std.fmt.allocPrint(app.gpa, "retry {d} in {s}: {s}", .{ r.attempt, try cards.duration(fba.allocator(), r.delay_ms), reason }));
            },
            .failure => |text| {
                try app.endReply();
                try app.noteFmt("error: {s}", .{text}, .{ .fg = .red });
            },
            .tool_start => |t| {
                var arena = std.heap.ArenaAllocator.init(app.gpa);
                defer arena.deinit();
                const name = try picker.oneLine(arena.allocator(), t.name);
                const id = try app.gpa.dupe(u8, t.id);
                errdefer app.gpa.free(id);
                const label = try std.fmt.allocPrint(app.gpa, "{s}  {s}", .{ name, t.arg });
                errdefer app.gpa.free(label);
                try app.tools.append(app.gpa, .{ .id = id, .label = label, .since = now });
            },
            .tool_end => |t| {
                for (app.tools.items, 0..) |r, i| if (std.mem.eql(u8, r.id, t.id)) {
                    app.gpa.free(r.id);
                    app.gpa.free(r.label);
                    _ = app.tools.orderedRemove(i);
                    break;
                };
                if (app.tools.items.len == 0) app.working(.waiting, now);
                try app.add(.card, try cards.card(app.out.allocator(), t.card, app.width()));
            },
            .usage => |u| if (app.ledger) |l| try l.add(app.model.?, u.record, u.context_tokens),
            .permission => |p| try app.actions.append(app.gpa, .{ .answer = .{ .seq = p.seq, .answer = .deny } }),
            .question => |q| try app.actions.append(app.gpa, .{ .answer = .{ .seq = q.seq, .answer = .{ .text = "" } } }),
        }
    }

    pub fn turnEnded(app: *App, o: bridge.Outcome, now: i64) !void {
        try app.endReply();
        app.clearTools();
        app.setRetry(null);
        app.phase = .idle;
        switch (o) {
            .status => |s| switch (s) {
                .done => return app.sendQueued(now),
                .cancelled => try app.note("cancelled", .{ .fg = .yellow }),
                .failed, .denied_noninteractive => {},
            },
            .err => |e| try app.noteFmt("error: the turn stopped: {t}", .{e}, .{ .fg = .red }),
        }
        try app.takeBack();
    }

    fn working(app: *App, doing: @TypeOf(app.doing), now: i64) void {
        app.setRetry(null);
        if (app.doing == doing and doing != .waiting) return;
        app.doing = doing;
        app.since = now;
    }

    fn setRetry(app: *App, text: ?[]u8) void {
        if (app.retry) |r| app.gpa.free(r);
        app.retry = text;
    }

    fn clearTools(app: *App) void {
        for (app.tools.items) |t| {
            app.gpa.free(t.id);
            app.gpa.free(t.label);
        }
        app.tools.clearRetainingCapacity();
    }

    // ------------------------------------------------------------ transcript

    fn add(app: *App, kind: Kind, rows: []const Row) !void {
        if (rows.len == 0) return;
        const a = app.out.allocator();
        if (app.last != .none and (app.last != kind or kind == .user)) try app.finished.append(a, blank);
        try app.finished.appendSlice(a, rows);
        app.last = kind;
    }

    fn replyRows(app: *App, rows: []const Row) !void {
        try app.add(.reply, rows);
        if (rows.len > 0) app.step_written = true;
    }

    /// The step's text is complete, or as complete as it gets.
    fn endReply(app: *App) !void {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(app.gpa);
        try app.clean.finish(app.gpa, &text);
        app.clean = .{};
        var rows: std.ArrayList(Row) = .empty;
        const a = app.out.allocator();
        try app.md.feed(a, text.items, app.width(), &rows);
        try app.md.finish(a, app.width(), &rows);
        try app.replyRows(rows.items);
        app.step_written = false;
    }

    fn user(app: *App, text: []const u8) !void {
        const a = app.out.allocator();
        try app.add(.user, try wrap_mod.wrap(a, &.{.{ .text = try a.dupe(u8, text), .style = .{ .bold = true } }}, .{
            .width = app.width(),
            .first = &.{.{ .text = "> ", .style = .{ .fg = .cyan } }},
            .rest = &.{.{ .text = "  " }},
        }));
    }

    /// A line from cx itself. `text` may hold anything.
    pub fn note(app: *App, text: []const u8, s: style.Style) !void {
        const a = app.out.allocator();
        try app.add(.note, try wrap_mod.wrap(a, &.{.{ .text = try shared.sanitize.strip(a, text), .style = s }}, .{ .width = app.width() }));
    }

    fn noteFmt(app: *App, comptime fmt: []const u8, args: anytype, s: style.Style) !void {
        const text = try std.fmt.allocPrint(app.gpa, fmt, args);
        defer app.gpa.free(text);
        try app.note(text, s);
    }

    // ------------------------------------------------------------ drawing

    /// One column stays free, so that the terminal never wraps a row.
    fn width(app: *const App) usize {
        return @max(app.size.cols, min_size.cols) - 1;
    }

    /// What to show now. Rows live in `arena` or until `wroteFinished`.
    pub fn frame(app: *App, arena: std.mem.Allocator, now: i64) !Frame {
        if (app.size.cols < min_size.cols or app.size.rows < min_size.rows) {
            const rows = try wrap_mod.wrap(arena, &.{.{ .text = "cx: terminal too small" }}, .{ .width = app.size.cols -| 1 });
            return .{ .finished = if (app.finished.items.len > max_held_rows) app.finished.items else &.{}, .rows = rows[0..@min(rows.len, @max(app.size.rows, 2) - 1)], .cursor = null };
        }
        const w = app.width();
        const max_rows = app.size.rows - 1;
        var reply: []const Row = &.{};
        if (app.phase == .running) {
            reply = try app.md.open(arena, w);
            if (reply.len > 0 and app.last != .none and app.last != .reply) reply = try std.mem.concat(arena, Row, &.{ &.{blank}, reply });
        }
        const tools = try arena.alloc(Row, app.tools.items.len);
        for (tools, app.tools.items) |*r, t| r.* = try progress(arena, t.label, t.since, now, w);
        const composer = try app.editor.view(arena, w, max_composer_rows);
        const notice = if (app.notice) |n| n.until > now else false;

        const h = view.fit(.{
            .reply = @min(reply.len, app.size.rows / 2),
            .space = @intFromBool(app.last != .none or reply.len > 0),
            .tools = tools.len,
            .status = @intFromBool(app.phase == .running and (tools.len == 0 or app.retry != null)),
            .queued = @intFromBool(app.queued != null),
            .notice = @intFromBool(notice),
            .composer = composer.rows.len,
            .list = app.complete.len,
            .footer = 1,
        }, max_rows);

        var rows: std.ArrayList(Row) = .empty;
        try rows.appendSlice(arena, reply[reply.len - h.reply ..]);
        if (h.space > 0) try rows.append(arena, blank);
        try rows.appendSlice(arena, tools[0..h.tools]);
        if (h.status > 0) try rows.append(arena, try progress(arena, app.retry orelse switch (app.doing) {
            .waiting => "waiting for the model",
            .thinking => "thinking",
            .writing => "writing",
        }, app.since, now, w));
        if (h.queued > 0) try rows.append(arena, try picker.cut(arena, &.{ .{ .text = "queued: ", .style = .{ .fg = .yellow } }, .{ .text = try picker.oneLine(arena, app.queued.?), .style = faint } }, w));
        if (h.notice > 0) try rows.append(arena, try picker.cut(arena, &.{.{ .text = app.notice.?.text, .style = .{ .fg = .yellow } }}, w));
        const shown = if (h.composer < composer.rows.len) try app.editor.view(arena, w, h.composer) else composer;
        const cursor: Cursor = .{ .row = rows.items.len + shown.cursor.row, .col = shown.cursor.col };
        try rows.appendSlice(arena, shown.rows);
        if (h.list > 0) try rows.appendSlice(arena, try app.complete.rows(arena, w, h.list));
        if (h.footer > 0) try rows.append(arena, try footer.row(arena, app.model, app.ledger, w));
        return .{ .finished = app.finished.items, .rows = rows.items, .cursor = cursor };
    }

    /// The `finished` rows of the last frame are on the terminal.
    pub fn wroteFinished(app: *App) void {
        app.finished = .empty;
        _ = app.out.reset(.{ .retain_with_limit = 1 << 20 });
    }

    /// When the frame changes without any input: milliseconds from `now`, or null.
    pub fn nextChange(app: *const App, now: i64) ?u32 {
        var at: ?i64 = null;
        if (app.notice) |n| if (n.until > now) {
            at = n.until;
        };
        if (app.phase == .running) {
            at = @min(at orelse std.math.maxInt(i64), nextSecond(app.since, now));
            for (app.tools.items) |t| at = @min(at.?, nextSecond(t.since, now));
        }
        return if (at) |t| std.math.lossyCast(u32, t - now) else null;
    }
};

fn nextSecond(since: i64, now: i64) i64 {
    return since + (@divFloor(now - since, 1000) + 1) * 1000;
}

/// `label` and the whole seconds since `since`; the seconds are never cut off.
fn progress(arena: std.mem.Allocator, label: []const u8, since: i64, now: i64, width: usize) !Row {
    const time = try std.fmt.allocPrint(arena, "  {d} s", .{@divFloor(@max(now - since, 0), 1000)});
    const left = try picker.cut(arena, &.{ .{ .text = "• ", .style = .{ .fg = .cyan } }, .{ .text = label, .style = faint } }, width - time.len);
    return picker.cut(arena, try std.mem.concat(arena, Span, &.{ left.spans, &.{.{ .text = time, .style = faint }} }), width);
}

// ---------------------------------------------------------------- tests

pub const Harness = struct {
    app: App,
    arena: std.heap.ArenaAllocator,
    now: i64 = 1_000_000,
    /// Everything that was finished, one line per row.
    transcript: std.ArrayList(u8) = .empty,

    pub fn init() Harness {
        return .{ .app = .init(std.testing.allocator, .{ .cols = 60, .rows = 20 }), .arena = .init(std.testing.allocator) };
    }
    pub fn deinit(h: *Harness) void {
        h.app.deinit();
        h.arena.deinit();
    }
    pub fn typed(h: *Harness, input: []const u8) !void {
        var d: keys.Decoder = .{};
        var left = input;
        while (d.next(&left)) |ev| try h.app.input(ev, h.now);
        if (d.escPending()) if (d.flush()) |ev| try h.app.input(ev, h.now);
    }
    pub fn event(h: *Harness, what: bridge.What) !void {
        const item: bridge.Item = .{ .arena = undefined, .what = what };
        try h.app.report(&item, h.now);
    }
    pub fn text(h: *Harness, t: []const u8) !void {
        var list: std.ArrayList(u8) = .empty;
        try list.appendSlice(h.arena.allocator(), t);
        try h.event(.{ .text = list });
    }
    /// The live region, after moving finished rows to `transcript`.
    pub fn screen(h: *Harness) ![]const u8 {
        const a = h.arena.allocator();
        const f = try h.app.frame(a, h.now);
        for (f.finished) |r| try line(a, &h.transcript, r);
        if (f.finished.len > 0) h.app.wroteFinished();
        var out: std.ArrayList(u8) = .empty;
        for (f.rows) |r| try line(a, &out, r);
        for (f.rows) |r| try std.testing.expect(r.cols < h.app.size.cols);
        try std.testing.expect(f.rows.len < h.app.size.rows);
        return out.items;
    }
    fn line(a: std.mem.Allocator, out: *std.ArrayList(u8), r: Row) !void {
        for (r.spans) |s| try out.appendSlice(a, s.text);
        try out.append(a, '\n');
    }
    pub fn has(h: *Harness, text_: []const u8) !void {
        const s = try h.screen();
        if (std.mem.indexOf(u8, s, text_) != null) return;
        std.debug.print("not on screen: {s}\n{s}", .{ text_, s });
        return error.NotOnScreen;
    }
    pub fn action(h: *Harness) ?Action {
        return if (h.app.actions.items.len > 0) h.app.actions.orderedRemove(0) else null;
    }
    pub fn sent(h: *Harness, want: []const u8) !void {
        const a = h.action() orelse return error.NothingSent;
        defer std.testing.allocator.free(a.send);
        try std.testing.expectEqualStrings(want, a.send);
    }
};

test "R3, R10, R29: messages wait for loading and for the turn" {
    var h = Harness.init();
    defer h.deinit();
    try h.typed("one\r");
    try h.has("queued: one");
    try h.has("loading…");
    try std.testing.expectEqual(null, h.action());
    try h.app.loaded("fake/m", h.now);
    try h.sent("one");
    try h.typed("two\rthree\r");
    try h.has("a message is already queued\n> three\n");
    try h.app.turnEnded(.{ .status = .done }, h.now);
    try h.sent("two");
    try h.typed("\x7f\x7f\x7f\x7f\x7ffour\rdraft");
    try h.app.turnEnded(.{ .status = .cancelled }, h.now);
    try std.testing.expectEqualStrings("four\ndraft", h.app.editor.text.items);
    _ = try h.screen();
    try std.testing.expectEqualStrings("> one\n\n> two\n\ncancelled\n", h.transcript.items);

    var none = Harness.init();
    defer none.deinit();
    try none.typed("hi\r");
    try none.app.loaded("", none.now);
    try none.has(no_model_text[0..20]);
    try std.testing.expectEqualStrings("hi", none.app.editor.text.items);
    try none.typed("\r");
    try std.testing.expectEqual(null, none.action());
}

test "R12: Ctrl-C clears, then quits within two seconds; Ctrl-D quits; Esc stops a turn" {
    var h = Harness.init();
    defer h.deinit();
    try h.app.loaded("fake/m", h.now);
    try h.typed("x\x03");
    try std.testing.expectEqual(@as(usize, 0), h.app.editor.text.items.len);
    try h.typed("\x03");
    try h.has("press Ctrl-C again to quit");
    h.now += 2001;
    try h.typed("\x03");
    try std.testing.expectEqual(null, h.action());
    h.now += 100;
    try h.typed("\x03");
    try std.testing.expect(h.action().? == .quit);
    try h.typed("\x04");
    try std.testing.expect(h.action().? == .quit);
    try h.typed("a\x04"); // not empty
    try std.testing.expectEqual(null, h.action());
    try h.typed("\r");
    try h.sent("a");
    try h.typed("\x1b");
    try std.testing.expect(h.action().? == .cancel);
    try h.typed("\x04");
    try std.testing.expectEqual(null, h.action());
}

test "R21: progress counts whole seconds; a reply that starts over says so" {
    var h = Harness.init();
    defer h.deinit();
    try h.app.loaded("fake/m", h.now);
    try h.typed("go\r");
    try h.sent("go");
    try h.has("waiting for the model  0 s");
    try std.testing.expectEqual(@as(?u32, 1000), h.app.nextChange(h.now));
    h.now += 999;
    try h.has("waiting for the model  0 s");
    try std.testing.expectEqual(@as(?u32, 1), h.app.nextChange(h.now));
    h.now += 1;
    try h.has("waiting for the model  1 s");
    try h.event(.thinking);
    try h.has("thinking  0 s");
    try h.text("First block.\n\nSecond");
    try h.has("Second\n\n• writing  0 s");
    try h.event(.{ .retry = .{ .attempt = 1, .delay_ms = 1500, .reason = "transport" } });
    try h.has("• retry 1 in 1.5 s: transport  0 s");
    try h.text("All of it.");
    try h.event(.{ .reply_end = null });
    try h.event(.{ .tool_start = .{ .id = "1", .name = "shell", .arg = "sleep 9" } });
    h.now += 3000;
    try h.has("• shell  sleep 9  3 s");
    try h.event(.{ .tool_end = .{ .id = "1", .handle = null, .card = .{ .name = "shell", .arg = "sleep 9", .status = .ok, .elapsed_ms = 3000, .content = "" } } });
    try h.event(.{ .failure = "no\x1b[2J more" });
    try h.app.turnEnded(.{ .status = .failed }, h.now);
    try std.testing.expectEqual(null, h.app.nextChange(h.now));
    _ = try h.screen();
    try std.testing.expectEqualStrings("> go\n\nFirst block.\n\nthe reply starts over\n\nAll of it.\n\n✓ shell  sleep 9  (3.0 s)\n\nerror: no more\n", h.transcript.items);
}

test "R7, R24: small terminals, and a composer of many lines" {
    var h = Harness.init();
    defer h.deinit();
    try h.app.loaded("fake/m", h.now);
    try h.app.note("kept", .{});
    h.app.size = .{ .cols = 15, .rows = 20 };
    try std.testing.expectEqualStrings("cx: terminal \ntoo small\n", try h.screen());
    try std.testing.expectEqual(@as(usize, 0), h.transcript.items.len);
    h.app.size = .{ .cols = 30, .rows = 8 };
    try h.typed("\x1b[200~" ++ shared.text.repeat("line\r", 100) ++ "\x1b[201~");
    _ = try h.screen(); // checks the height
    try std.testing.expectEqualStrings("kept\n", h.transcript.items);
    try std.testing.expectEqual(null, h.action());
    try h.typed("\x1b[200~" ++ shared.text.repeat("x", editor_mod.max_bytes) ++ "\x1b[201~");
    try h.has("that does not fit");
}
```

- [ ] **Step 5: Create `src/ui/run.zig`, with its test, and open the front door**

```zig
//! Runs the UI: one loop owns the terminal and the `App`. Loading and each turn run on tasks of
//! their own, which reach the loop through `Load` and the `Bridge`, and wake it.
const std = @import("std");
const builtin = @import("builtin");
const shared = @import("../shared/shared.zig");
const config = @import("../config/config.zig");
const agent = @import("../agent/agent.zig");
const runtime = @import("../runtime/runtime.zig");
const app_mod = @import("app.zig");
const bridge = @import("bridge.zig");
const keys = @import("keys.zig");
const picker = @import("picker.zig");
const App = app_mod.App;
const Bridge = bridge.Bridge;
const Live = @import("live.zig").Live;
const Tty = @import("tty.zig").Tty;

/// At most 60 frames a second; what the user types is shown at once.
const frame_ms = 16;
/// How long the exit waits for loading to end.
const load_grace_ms = 500;

pub const Options = struct {
    /// Must be thread-safe.
    gpa: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    cont: bool = false,
    resume_id: ?[]const u8 = null,
    model: ?[]const u8 = null,
    in: std.posix.fd_t = 0,
    out: std.posix.fd_t = 1,
    /// Null: the process's.
    cwd: ?[]const u8 = null,
    /// Does what needs the disk, after the first frame. Tests replace it.
    load: *const fn (*Load) anyerror!void = Load.run,
};

/// Opens the UI and returns the exit code. Messages for after the UI go to `err`.
pub fn run(o: Options, err: *std.Io.Writer) !u8 {
    const ui = try o.gpa.create(Ui);
    defer o.gpa.destroy(ui);
    ui.* = .{
        .o = o,
        .tty = Tty.open(o.in, o.out) catch |e| {
            try err.print("cx: could not set up the terminal: {t}\n", .{e});
            return 1;
        },
        .app = undefined,
        .live = .init(o.gpa, if (o.env.get("NO_COLOR")) |v| v.len == 0 else true),
        .frame_arena = .init(o.gpa),
        .load = .{ .o = &ui.o, .arena = .init(o.gpa) },
    };
    ui.app = .init(o.gpa, ui.tty.size());
    ui.main() catch |e| {
        ui.code = 1;
        if (e != error.TerminalGone) ui.failed = e;
    };
    return ui.leave(err);
}

/// Builds the runtime and opens a session if one was asked for.
pub const Load = struct {
    o: *const Options,
    arena: std.heap.ArenaAllocator,
    tty: ?*const Tty = null,
    done: std.atomic.Value(bool) = .init(false),
    // Valid once `done` is set:
    rt: ?*runtime.Runtime = null,
    conv: ?*runtime.Conversation = null,
    /// Empty when none is set.
    model: []const u8 = "",
    /// Lines for the transcript.
    warnings: []const u8 = "",
    /// Why cx cannot start.
    failure: ?[]const u8 = null,

    fn task(l: *Load) void {
        l.o.load(l) catch |e| {
            l.failure = std.fmt.allocPrint(l.arena.allocator(), "could not start: {t}", .{e}) catch "out of memory";
        };
        l.done.store(true, .release);
        l.tty.?.wakeUp();
    }

    pub fn run(l: *Load) anyerror!void {
        const o = l.o;
        const a = l.arena.allocator();
        const cwd = o.cwd orelse try shared.paths.cwdAlloc(a, o.io);
        var warn: std.Io.Writer.Allocating = .init(a);
        const rt = runtime.Runtime.initWith(o.gpa, o.io, o.env, cwd, &warn.writer) catch |e| {
            if (e != error.ConfigInvalid) return e;
            // `lastError` belongs to this thread.
            l.failure = try a.dupe(u8, config.lastError());
            return;
        };
        l.rt = rt;
        l.warnings = warn.written();
        var diag: runtime.conversation.Diag = .{};
        const choice: ?runtime.Conversation.Choice = if (o.cont) .newest else if (o.resume_id) |id| .{ .id = id } else null;
        if (choice) |c| l.conv = runtime.Conversation.start(&rt.store, rt.root, c, &diag) catch |e| {
            if (e != error.Reported) return e;
            l.failure = try a.dupe(u8, diag.text);
            return;
        };
        // As in `cx ask`: the option, the session's model, the config, the environment.
        const recorded = if (l.conv) |c| c.recorded_model else "";
        l.model = try a.dupe(u8, o.model orelse if (recorded.len > 0) recorded else rt.cfg.model orelse o.env.get("CX_MODEL") orelse "");
    }
};

const Ui = struct {
    o: Options,
    tty: Tty,
    app: App,
    live: Live,
    frame_arena: std.heap.ArenaAllocator,
    decoder: keys.Decoder = .{},
    /// When the last byte of input came.
    input_at: i64 = 0,
    painted_at: i64 = std.math.minInt(i64) / 2,
    quitting: bool = false,
    code: u8 = 0,
    failed: ?anyerror = null,

    load: Load,
    loading: ?std.Io.Future(void) = null,
    loaded: bool = false,

    /// Both set once loaded.
    rt: ?*runtime.Runtime = null,
    bridge: ?Bridge = null,
    /// The open session. While a turn runs, its task may set it before its first report.
    conv: ?*runtime.Conversation = null,
    turn: ?std.Io.Future(void) = null,

    fn now(ui: *const Ui) i64 {
        return std.Io.Timestamp.now(ui.o.io, .awake).toMilliseconds();
    }

    fn main(ui: *Ui) !void {
        try ui.paint();
        if (builtin.mode == .debug and ui.o.env.get("CX_TEST_PANIC") != null) @panic("test");
        ui.load.tty = &ui.tty;
        ui.loading = ui.o.io.concurrent(Load.task, .{&ui.load}) catch none: {
            Load.task(&ui.load);
            break :none null;
        };
        var typed = false;
        var dirty = false;
        while (!ui.quitting) {
            const ready = try ui.tty.poll(ui.timeout(dirty));
            if (ui.tty.stopRequested()) {
                ui.code = 1;
                return;
            }
            if (ready.closed) return error.TerminalGone;
            if (ready.input) {
                try ui.readInput();
                typed = true;
            }
            if (ui.decoder.escPending() and ui.now() - ui.input_at >= keys.esc_wait_ms) {
                if (ui.decoder.flush()) |ev| try ui.app.input(ev, ui.now());
                typed = true;
            }
            if (ui.tty.takeResized()) {
                ui.app.size = ui.tty.size();
                typed = true;
            }
            if (!ui.loaded and ui.load.done.load(.acquire)) try ui.finishLoading();
            if (ui.bridge != null) try ui.drain();
            try ui.act();
            // The rest of a paste comes first.
            dirty = ui.decoder.pasting() or (!typed and ui.now() - ui.painted_at < frame_ms);
            if (dirty) continue;
            typed = false;
            try ui.paint();
        }
        try ui.paint();
    }

    /// How long nothing happens without input.
    fn timeout(ui: *Ui, dirty: bool) ?u32 {
        const t = ui.now();
        var ms = ui.app.nextChange(t);
        if (ui.decoder.escPending()) ms = @min(ms orelse keys.esc_wait_ms, keys.esc_wait_ms);
        if (dirty) ms = @min(ms orelse frame_ms, frame_ms);
        return ms;
    }

    fn readInput(ui: *Ui) !void {
        var buf: [16 << 10]u8 = undefined;
        const n = ui.tty.read(&buf);
        if (n == 0) return error.TerminalGone;
        const t = ui.now();
        ui.input_at = t;
        var left: []const u8 = buf[0..n];
        while (ui.decoder.next(&left)) |ev| try ui.app.input(ev, t);
    }

    fn paint(ui: *Ui) !void {
        ui.painted_at = ui.now();
        defer _ = ui.frame_arena.reset(.retain_capacity);
        const f = try ui.app.frame(ui.frame_arena.allocator(), ui.painted_at);
        if (try ui.live.frame(f.finished, f.rows, f.cursor, ui.app.size)) |bytes| try ui.tty.write(bytes);
        if (f.finished.len > 0) ui.app.wroteFinished();
    }

    fn finishLoading(ui: *Ui) !void {
        ui.loaded = true;
        if (ui.loading) |*f| f.await(ui.o.io);
        const l = &ui.load;
        ui.rt = l.rt;
        ui.conv = l.conv;
        if (l.failure != null) {
            ui.code = 1;
            ui.quitting = true;
            return;
        }
        ui.bridge = .init(ui.o.gpa, ui.o.io, .{ .ctx = &ui.tty, .f = wake }, &l.rt.?.cancel);
        var lines = std.mem.tokenizeScalar(u8, l.warnings, '\n');
        while (lines.next()) |line| try ui.app.note(line, .{ .fg = .yellow });
        if (ui.conv) |c| try ui.app.resumed(c);
        try ui.app.loaded(l.model, ui.now());
    }

    fn wake(ctx: *anyopaque) void {
        const t: *const Tty = @ptrCast(@alignCast(ctx));
        t.wakeUp();
    }

    fn drain(ui: *Ui) !void {
        var items: std.ArrayList(bridge.Item) = .empty;
        defer {
            for (items.items) |*i| i.deinit();
            items.deinit(ui.o.gpa);
        }
        const ended = try ui.bridge.?.drain(&items);
        // First, because the bridge says it only once, and leaving waits for a turn that runs.
        if (ended != null) {
            ui.turn.?.await(ui.o.io);
            ui.turn = null;
        }
        for (items.items) |*i| {
            if (ui.conv) |c| ui.app.ledger = &c.ledger;
            try ui.app.report(i, ui.now());
        }
        if (ended) |o| {
            try ui.app.turnEnded(o, ui.now());
        }
    }

    fn act(ui: *Ui) !void {
        while (ui.app.actions.items.len > 0) switch (ui.app.actions.orderedRemove(0)) {
            .send => |prompt| try ui.startTurn(prompt),
            .cancel => ui.rt.?.cancel.store(true, .release),
            .quit => ui.quitting = true,
            .answer => |a| _ = try ui.bridge.?.answer(a.seq, a.answer),
        };
    }

    /// Takes over `prompt`.
    fn startTurn(ui: *Ui, prompt: []u8) !void {
        errdefer ui.o.gpa.free(prompt);
        const model = try ui.o.gpa.dupe(u8, ui.app.model.?);
        errdefer ui.o.gpa.free(model);
        ui.rt.?.cancel.store(false, .release);
        ui.turn = ui.o.io.concurrent(turnTask, .{ ui, prompt, model }) catch |e| {
            try ui.app.turnEnded(.{ .err = e }, ui.now());
            ui.o.gpa.free(prompt);
            ui.o.gpa.free(model);
            return;
        };
    }

    fn turnTask(ui: *Ui, prompt: []u8, model: []u8) void {
        defer ui.o.gpa.free(prompt);
        defer ui.o.gpa.free(model);
        const b = &ui.bridge.?;
        b.turnEnded(ui.runTurn(b, prompt, model) catch |e| .{ .err = e });
    }

    fn runTurn(ui: *Ui, b: *Bridge, prompt: []const u8, model: []const u8) !bridge.Outcome {
        const rt = ui.rt.?;
        const surface = b.surface();
        if (ui.conv == null) {
            var diag: runtime.conversation.Diag = .{};
            ui.conv = runtime.Conversation.start(&rt.store, rt.root, .{ .new = model }, &diag) catch |e| {
                if (e != error.Reported) return e;
                try surface.onEvent(.{ .failure = .{ .kind = .internal, .message = diag.text } });
                return .{ .status = .failed };
            };
        }
        const conv = ui.conv.?;
        var turn: agent.Turn = .{
            .gpa = ui.o.gpa,
            .io = ui.o.io,
            .env = ui.o.env,
            .cfg = &rt.cfg,
            .gw = &rt.gw,
            .registry = &rt.registry,
            .session = conv.sess,
            .history = &conv.history,
            .history_arena = conv.arena.allocator(),
            .surface = surface,
            .cancel = &rt.cancel,
            .model_ref = model,
            .root = rt.root,
            .cwd = rt.cwd,
            .yes = false,
            .tool_state = &rt.tool_state,
            .net = &rt.net,
        };
        const r = agent.runTurn(&turn, prompt);
        conv.updateMeta(model, prompt) catch |e| {
            var buf: [100]u8 = undefined;
            const text = std.fmt.bufPrint(&buf, "could not update the session's title and time: {t}", .{e}) catch unreachable;
            surface.onEvent(.{ .failure = .{ .kind = .internal, .message = text } }) catch {};
        };
        return .{ .status = (try r).status };
    }

    /// Stops what runs, puts the terminal back and frees everything. Returns the exit code.
    fn leave(ui: *Ui, err: *std.Io.Writer) !u8 {
        if (!ui.waitForLoad()) {
            // It may hang on the disk for good. It wrote nothing that must be completed, and its
            // session lock ends with the process.
            ui.closeTty(null);
            try err.flush();
            std.process.exit(ui.code);
        }
        if (ui.rt) |rt| rt.cancel.store(true, .release);
        if (ui.turn) |*t| {
            ui.waitForTurn();
            t.await(ui.o.io);
        }
        var id_buf: [32]u8 = undefined;
        var id: ?[]const u8 = null;
        if (ui.conv) |c| {
            if (ui.load.failure == null) id = std.fmt.bufPrint(&id_buf, "{s}", .{c.sess.id}) catch null;
            c.close();
        }
        ui.closeTty(id);
        if (ui.load.failure) |text| try message(ui.o.gpa, err, text);
        if (ui.failed) |e| try err.print("cx: the UI stopped: {t}\n", .{e});
        try err.flush();

        if (ui.bridge) |*b| b.deinit();
        ui.app.deinit();
        ui.live.deinit();
        ui.frame_arena.deinit();
        ui.load.arena.deinit();
        if (ui.rt) |rt| {
            _ = rt.tool_state.resetSession(ui.o.io);
            if (rt.busy()) std.process.exit(ui.code);
            rt.deinit();
        }
        return ui.code;
    }

    fn closeTty(ui: *Ui, session_id: ?[]const u8) void {
        if (ui.live.erase(ui.tty.size())) |bytes| ui.tty.write(bytes) catch {} else |_| {}
        if (session_id) |id| {
            var buf: [64]u8 = undefined;
            ui.tty.write(std.fmt.bufPrint(&buf, "session: {s}\r\n", .{id}) catch "") catch {};
        }
        ui.tty.close();
    }

    /// False when loading does not end in time.
    fn waitForLoad(ui: *Ui) bool {
        if (ui.loaded or ui.load.tty == null) return true;
        const end = ui.now() + load_grace_ms;
        while (!ui.load.done.load(.acquire)) {
            const left = end - ui.now();
            if (left <= 0) return false;
            _ = ui.tty.poll(@intCast(@min(left, 20))) catch {};
        }
        if (ui.loading) |*f| f.await(ui.o.io);
        ui.rt = ui.load.rt;
        ui.conv = ui.load.conv;
        return true;
    }

    /// The turn's task can wait for room in the queue, so this goes on draining.
    fn waitForTurn(ui: *Ui) void {
        while (true) {
            var items: std.ArrayList(bridge.Item) = .empty;
            const ended = ui.bridge.?.drain(&items) catch null;
            for (items.items) |*i| i.deinit();
            items.deinit(ui.o.gpa);
            if (ended != null) return;
            ui.o.io.sleep(.fromMilliseconds(5), .awake) catch {};
        }
    }
};

/// `text` may quote a config file.
fn message(gpa: std.mem.Allocator, err: *std.Io.Writer, text: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    try err.print("cx: {s}\n", .{try picker.oneLine(arena.allocator(), text)});
}

// ---------------------------------------------------------------- tests

const Pty = @import("pty").Pty;

test "R8: a message about the config has no control or direction characters" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try message(std.testing.allocator, &out.writer, "provider a\u{9b}31mRED\u{202e}b\x1b[2J:\nbad");
    try std.testing.expectEqualStrings("cx: provider aREDb: bad\n", out.written());
}

test "R3: the first frame is on the terminal before anything is loaded" {
    const Fake = struct {
        var pty: Pty = undefined;
        var seen: bool = false;
        fn load(l: *Load) anyerror!void {
            var buf: [4096]u8 = undefined;
            seen = std.mem.indexOf(u8, try pty.read(&buf), "loading") != null;
            l.failure = "stop here";
        }
    };
    const pty = try Pty.open(80, 24);
    defer pty.close();
    Fake.pty = pty;
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    var buf: [200]u8 = undefined;
    var err: std.Io.Writer = .fixed(&buf);
    const code = try run(.{ .gpa = std.testing.allocator, .io = std.testing.io, .env = &env, .in = pty.slave, .out = pty.slave, .load = Fake.load }, &err);
    try std.testing.expectEqual(@as(u8, 1), code);
    try std.testing.expect(Fake.seen);
    try std.testing.expectEqualStrings("cx: stop here\n", err.buffered());
}
```

```diff
diff --git a/src/ui/ui.zig b/src/ui/ui.zig
index 3f19faf..4114772 100644
--- a/src/ui/ui.zig
+++ b/src/ui/ui.zig
@@ -1,4 +1,9 @@
 //! The inline terminal UI behind `cx` without a subcommand.
 const std = @import("std");
+const run_mod = @import("run.zig");
+pub const tty = @import("tty.zig");
+
+pub const Options = run_mod.Options;
+pub const run = run_mod.run;
 
 test {
@@ -18,3 +23,7 @@ test {
     _ = @import("cards.zig");
     _ = @import("bridge.zig");
+    _ = @import("footer.zig");
+    _ = @import("view.zig");
+    _ = @import("app.zig");
+    _ = @import("run.zig");
 }
```

- [ ] **Step 6: Run the unit tests**

Run: `zig build test -Dtest-filter="ui."`
Expected: PASS

- [ ] **Step 7: Create `src/cli/ui_cmd.zig`, start the UI from the command line, and restore the terminal on a panic**

```zig
//! `cx` without a subcommand: its options and the check for a terminal.
const std = @import("std");
const ui = @import("../ui/ui.zig");

pub const Args = struct {
    cont: bool = false,
    resume_id: ?[]const u8 = null,
    model: ?[]const u8 = null,
};

pub const ParseError = error{ MissingValue, UnknownOption, ConflictingOptions };

/// `first` and `rest` are the whole command line after `cx`.
pub fn parse(first: []const u8, rest: []const []const u8) ParseError!Args {
    var a: Args = .{};
    var arg: ?[]const u8 = first;
    var i: usize = 0;
    while (arg) |x| : (arg = next(rest, &i)) {
        if (is(x, "-c", "--continue")) {
            a.cont = true;
        } else if (is(x, "-r", "--resume")) {
            a.resume_id = next(rest, &i) orelse return error.MissingValue;
        } else if (is(x, "--model", "--model")) {
            a.model = next(rest, &i) orelse return error.MissingValue;
        } else return error.UnknownOption;
    }
    if (a.cont and a.resume_id != null) return error.ConflictingOptions;
    return a;
}

pub fn errorText(e: ParseError) []const u8 {
    return switch (e) {
        error.MissingValue => "--model and --resume need a value",
        error.UnknownOption => "unknown option. Run cx --help.",
        error.ConflictingOptions => "use --continue or --resume, not both",
    };
}

fn is(arg: []const u8, short: []const u8, long: []const u8) bool {
    return std.mem.eql(u8, arg, short) or std.mem.eql(u8, arg, long);
}

fn next(rest: []const []const u8, i: *usize) ?[]const u8 {
    if (i.* == rest.len) return null;
    defer i.* += 1;
    return rest[i.*];
}

pub fn usable(init: std.process.Init) bool {
    return ui.tty.usable(init.io, init.environ_map);
}

pub fn run(init: std.process.Init, a: Args) !u8 {
    var buf: [1024]u8 = undefined;
    var err = std.Io.File.stderr().writerStreaming(init.io, &buf);
    defer err.interface.flush() catch {};
    return ui.run(.{
        .gpa = init.gpa,
        .io = init.io,
        .env = init.environ_map,
        .cont = a.cont,
        .resume_id = a.resume_id,
        .model = a.model,
    }, &err.interface);
}

test "R2: options of the UI" {
    const a = try parse("--model", &.{ "p/m", "-r", "abc" });
    try std.testing.expectEqualStrings("p/m", a.model.?);
    try std.testing.expectEqualStrings("abc", a.resume_id.?);
    try std.testing.expect((try parse("-c", &.{})).cont);
    try std.testing.expectError(error.MissingValue, parse("-r", &.{}));
    try std.testing.expectError(error.ConflictingOptions, parse("-c", &.{ "-r", "x" }));
    try std.testing.expectError(error.UnknownOption, parse("--yes", &.{}));
    try std.testing.expectError(error.UnknownOption, parse("-c", &.{"hello"}));
}
```

```diff
diff --git a/src/cli/cli.zig b/src/cli/cli.zig
index 076bc81..99373a7 100644
--- a/src/cli/cli.zig
+++ b/src/cli/cli.zig
@@ -4,4 +4,5 @@ pub const auth_cmd = @import("auth_cmd.zig");
 pub const ask_cmd = @import("ask_cmd.zig");
 pub const sinks = @import("sinks.zig");
+pub const ui_cmd = @import("ui_cmd.zig");
 
 /// Most arguments any subcommand but `ask` takes; more is a usage error.
@@ -29,5 +30,5 @@ pub fn run(init: std.process.Init) !u8 {
     var it = init.minimal.args.iterate();
     _ = it.next(); // argv[0]
-    const first = it.next() orelse return printOut(io, help.text, 0);
+    const first = it.next() orelse return if (ui_cmd.usable(init)) ui_cmd.run(init, .{}) else printOut(io, help.text, 0);
     if (std.mem.eql(u8, first, "--version") or std.mem.eql(u8, first, "-V")) {
         return printOut(io, help.version ++ "\n", 0);
@@ -60,4 +61,17 @@ pub fn run(init: std.process.Init) !u8 {
         return code;
     }
+    if (first.len > 1 and first[0] == '-') {
+        const rest = collectArgs(init.gpa, &it, max_args) catch &.{};
+        defer init.gpa.free(rest);
+        const a = ui_cmd.parse(first, rest) catch |e| {
+            try w.interface.print("cx: {s}\n", .{ui_cmd.errorText(e)});
+            try w.interface.flush();
+            return 1;
+        };
+        if (ui_cmd.usable(init)) return ui_cmd.run(init, a);
+        try w.interface.writeAll("cx: the interactive UI needs a terminal; use cx ask\n");
+        try w.interface.flush();
+        return 1;
+    }
     try w.interface.print("cx: unknown command '{s}'. Run cx --help.\n", .{first});
     try w.interface.flush();
@@ -110,3 +124,4 @@ test {
     _ = @import("ask_cmd.zig");
     _ = @import("sinks.zig");
+    _ = @import("ui_cmd.zig");
 }
diff --git a/src/cli/help.zig b/src/cli/help.zig
index de7ae8f..9738135 100644
--- a/src/cli/help.zig
+++ b/src/cli/help.zig
@@ -8,4 +8,5 @@ pub const text =
     \\
     \\Usage:
+    \\  cx [-c | -r <id>] [--model <p/m>]   Open the interactive UI
     \\  cx ask [options] "<prompt>"   Run one headless turn
     \\  cx auth login <provider>      Sign in (chatgpt, copilot, google-cloud) or store an API key
@@ -15,5 +16,5 @@ pub const text =
     \\  cx --help                     Print this help
     \\
-    \\ask options:
+    \\ask options (--model, -c and -r also without ask):
     \\  --json            Emit NDJSON events
     \\  --model <p/m>     provider/model, e.g. anthropic/claude-sonnet-5-5
diff --git a/src/main.zig b/src/main.zig
index ed7b283..3a5629a 100644
--- a/src/main.zig
+++ b/src/main.zig
@@ -1,4 +1,13 @@
 const std = @import("std");
 const cli = @import("cli/cli.zig");
+const ui = @import("ui/ui.zig");
+
+pub const panic = std.debug.FullPanic(onPanic);
+
+/// Puts the terminal back first, so that the message can be read.
+fn onPanic(msg: []const u8, first_trace_addr: ?usize) noreturn {
+    ui.tty.emergencyRestore();
+    std.debug.defaultPanic(msg, first_trace_addr);
+}
 
 pub fn main(init: std.process.Init) !void {
```

- [ ] **Step 8: Create the test driver `tests/e2e/term.zig`**

```diff
diff --git a/build.zig b/build.zig
index af5a4c9..09ed0bc 100644
--- a/build.zig
+++ b/build.zig
@@ -107,4 +107,7 @@ pub fn build(b: *std.Build) void {
     if (fileExists(b, "tests/e2e/e2e.zig")) {
         const e2e_mod = b.createModule(.{ .root_source_file = b.path("tests/e2e/e2e.zig"), .target = target, .optimize = optimize });
+        e2e_mod.addImport("pty", pty);
+        e2e_mod.addImport("vt", vt);
+        e2e_mod.addImport("width", b.createModule(.{ .root_source_file = b.path("src/ui/width.zig"), .target = target, .optimize = optimize }));
         const e2e_tests = b.addTest(.{ .root_module = e2e_mod });
         const run_e2e = b.addRunArtifact(e2e_tests);
diff --git a/tests/e2e/e2e.zig b/tests/e2e/e2e.zig
index e59dba0..e729cc6 100644
--- a/tests/e2e/e2e.zig
+++ b/tests/e2e/e2e.zig
@@ -297,3 +297,4 @@ test "mock: keeps serving after a malformed request and a connection without one
 test {
     _ = @import("providers.zig");
+    _ = @import("ui.zig");
 }
```

```zig
//! Runs cx on a pseudo-terminal and shows its output in the emulator.
const std = @import("std");
const H = @import("harness.zig");
const Pty = @import("pty").Pty;
const vt = @import("vt");
const Vt = vt.Vt;
const width = @import("width");

const io = std.testing.io;
const gpa = std.testing.allocator;

pub const wait_ms = 10_000;

pub fn nowMs() i64 {
    return std.Io.Timestamp.now(io, .awake).toMilliseconds();
}

fn unitAt(text: []const u8, i: usize) vt.Unit {
    const u = width.unitAt(text, i);
    return .{ .len = u.len, .cols = u.cols };
}

pub const Term = struct {
    pty: Pty,
    vt: Vt,
    child: std.process.Child,
    ended: bool = false,

    pub fn start(p: *H.Project, args: []const []const u8) !*Term {
        return startSized(p, args, 80, 24);
    }

    pub fn startSized(p: *H.Project, args: []const []const u8, cols: u16, rows: u16) !*Term {
        if (p.env.get("TERM") == null) try p.env.put("TERM", "xterm-256color");
        const argv = try p.arena.allocator().alloc([]const u8, args.len + 1);
        argv[0] = p.bin;
        @memcpy(argv[1..], args);
        const t = try gpa.create(Term);
        errdefer gpa.destroy(t);
        const pty = try Pty.open(cols, rows);
        errdefer pty.close();
        const slave: std.Io.File = .{ .handle = pty.slave, .flags = .{ .nonblocking = false } };
        t.* = .{ .pty = pty, .vt = try .init(gpa, cols, rows, unitAt), .child = undefined };
        errdefer t.vt.deinit();
        t.child = try std.process.spawn(io, .{
            .argv = argv,
            .cwd = .{ .path = p.repo },
            .environ_map = &p.env,
            .stdin = .{ .file = slave },
            .stdout = .{ .file = slave },
            .stderr = .{ .file = slave },
        });
        return t;
    }

    pub fn deinit(t: *Term) void {
        if (!t.ended) t.child.kill(io);
        t.vt.deinit();
        t.pty.close();
        gpa.destroy(t);
    }

    /// Reads what there is, waiting a moment when there is nothing.
    fn pump(t: *Term) !void {
        var buf: [16 << 10]u8 = undefined;
        const got = try t.pty.read(&buf);
        if (got.len == 0) return io.sleep(.fromMilliseconds(5), .awake);
        try t.vt.feed(got);
        try std.testing.expectEqual(@as(usize, 0), t.vt.unexpected);
    }

    pub fn send(t: *Term, bytes: []const u8) !void {
        try t.pty.write(bytes);
    }

    /// Until the screen has `text`.
    pub fn see(t: *Term, text: []const u8) !void {
        return t.until(text, true);
    }

    /// Until the screen no longer has `text`.
    pub fn gone(t: *Term, text: []const u8) !void {
        return t.until(text, false);
    }

    fn until(t: *Term, text: []const u8, want: bool) !void {
        const end = nowMs() + wait_ms;
        while (true) {
            const s = try t.vt.screen(gpa);
            defer gpa.free(s);
            if (!t.vt.in_update and (std.mem.indexOf(u8, s, text) != null) == want) return;
            if (nowMs() > end) {
                std.debug.print("{s} on screen: {s}\n----\n{s}----\n", .{ if (want) "not" else "still", text, s });
                return error.Timeout;
            }
            try t.pump();
        }
    }

    /// The exit code. Reads what cx writes until it ends.
    pub fn exit(t: *Term) !u8 {
        // cx blocks when nobody reads, so a thread waits for its end while this one reads.
        const Waiter = struct {
            var term: anyerror!std.process.Child.Term = undefined;
            fn run(child: *std.process.Child, done: *std.atomic.Value(bool)) void {
                term = H.waitBounded(child, wait_ms);
                done.store(true, .release);
            }
        };
        var done: std.atomic.Value(bool) = .init(false);
        const thread = try std.Thread.spawn(.{}, Waiter.run, .{ &t.child, &done });
        while (!done.load(.acquire)) try t.pump();
        thread.join();
        t.ended = true;
        for (0..5) |_| try t.pump();
        return switch (try Waiter.term) {
            .exited => |c| c,
            else => error.KilledBySignal,
        };
    }

    pub fn signal(t: *Term, sig: std.posix.SIG) !void {
        try std.posix.kill(t.child.id.?, sig);
    }

    /// As a terminal window does: the emulator first, then the program hears of it.
    pub fn resize(t: *Term, cols: u16, rows: u16) !void {
        try t.vt.resize(cols, rows);
        try t.pty.resize(cols, rows);
        try t.signal(.WINCH);
    }

    /// Everything above and on the screen. Caller owns it.
    pub fn all(t: *const Term) ![]u8 {
        return t.vt.all(gpa);
    }

    /// `text` appears exactly `n` times in scrollback and screen.
    pub fn count(t: *const Term, text: []const u8, n: usize) !void {
        const s = try t.all();
        defer gpa.free(s);
        if (std.mem.count(u8, s, text) == n) return;
        std.debug.print("want {d} times: {s}\n----\n{s}\n----\n", .{ n, text, s });
        return error.WrongCount;
    }
};
```

- [ ] **Step 9: Create the scenarios in `tests/e2e/ui.zig`**

```zig
//! The interactive UI on a pseudo-terminal, against the fake provider.
const std = @import("std");
const H = @import("harness.zig");
const term = @import("term.zig");
const Term = term.Term;

const io = std.testing.io;
const gpa = std.testing.allocator;
const expect = std.testing.expect;

/// Shown once cx has loaded.
const ready = "fake/m · ask";

fn contains(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

/// Starts cx and waits until it can run turns.
fn open(p: *H.Project, args: []const []const u8) !*Term {
    const t = try Term.start(p, args);
    errdefer t.deinit();
    try t.see(ready);
    return t;
}

/// Until no turn runs: every turn shows what it does, or asks.
fn idle(t: *Term) !void {
    try t.gone("• ");
}

/// Ctrl-D, and the terminal is as it was.
fn quit(t: *Term) !void {
    try idle(t);
    try t.send("\x04");
    try std.testing.expectEqual(@as(u8, 0), try t.exit());
    try restored(t);
}

fn restored(t: *Term) !void {
    try expect(t.vt.cursor_shown and !t.vt.paste_mode and !t.vt.in_update);
    const s = try t.pty.settings();
    try expect(s.lflag.ECHO and s.lflag.ICANON and s.lflag.ISIG and s.oflag.OPOST);
}

test "R1: what cx does without a usable terminal" {
    const p = try H.Project.init("");
    defer p.deinit();
    const piped = try p.run(&.{}, "");
    try std.testing.expectEqual(@as(u8, 0), piped.code);
    try expect(contains(piped.stdout, "Usage:"));
    for ([_][]const []const u8{ &.{"-c"}, &.{ "-r", "x" }, &.{ "--model", "fake/m" } }) |args| {
        const r = try p.run(args, "");
        try std.testing.expectEqual(@as(u8, 1), r.code);
        try std.testing.expectEqualStrings("cx: the interactive UI needs a terminal; use cx ask\n", r.stderr);
    }
    try p.env.put("TERM", "dumb");
    const t = try Term.start(p, &.{});
    defer t.deinit();
    try std.testing.expectEqual(@as(u8, 0), try t.exit());
    const all = try t.all();
    defer gpa.free(all);
    try expect(contains(all, "Usage:"));
}

test "R2, R12, R22: a turn, its cost and context, quitting, and going on with the session" {
    const p = try H.Project.init("{\"text\":\"Hello **you**.\",\"usage\":{\"input_tokens\":12000,\"output_tokens\":800}}\n{\"text\":\"Again.\"}\n{\"text\":\"Third.\"}\n");
    defer p.deinit();
    {
        const t = try open(p, &.{});
        defer t.deinit();
        try quit(t);
    }
    try std.testing.expectError(error.FileNotFound, p.sessionDir());
    {
        const t = try open(p, &.{});
        defer t.deinit();
        try t.see("context –");
        try t.send("first\r");
        try t.see("Hello you.");
        try t.see("context 10% · 12.8k tokens");
        try t.send("xyz\x03");
        try t.gone("xyz");
        try t.send("\x03");
        try t.see("press Ctrl-C again to quit");
        try t.send("\x03");
        try std.testing.expectEqual(@as(u8, 0), try t.exit());
        try restored(t);
        try t.see("session: ");
        try t.gone("· ask ·");
    }
    const id = std.fs.path.basename(try p.sessionDir());
    for ([_][]const []const u8{ &.{"-c"}, &.{ "-r", id, "--model", "fake/other" } }, [_][]const u8{ "fake/m", "fake/other" }) |args, model| {
        const t = try Term.start(p, args);
        defer t.deinit();
        try t.see(model);
        try t.send("more\r");
        try t.see(if (model.len == 6) "Again." else "Third.");
        try quit(t);
    }
    var lines = std.mem.splitScalar(u8, std.mem.trim(u8, try p.fakeLog(), "\n"), '\n');
    _ = lines.next();
    const second = lines.next().?;
    try expect(contains(second, "first") and contains(second, "Hello **you**."));
    try expect(contains(lines.next().?, "\"model\":\"other\""));
}

test "R3, R10: typing and sending while the config is still being read" {
    const p = try H.Project.init("{\"text\":\"Done.\"}\n");
    defer p.deinit();
    const fifo = try std.fs.path.join(p.arena.allocator(), &.{ p.home, "config.jsonc" });
    try std.testing.expectEqual(@as(u8, 0), (try p.runRaw(&.{ "mkfifo", fifo })).code);
    const t = try Term.start(p, &.{});
    defer t.deinit();
    try t.see("loading…");
    try t.send("early\r");
    try t.see("queued: early");
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = fifo, .data = "{}", .flags = .{ .truncate = false } });
    try t.see("Done.");
    try idle(t);
    try t.count("> early", 1);
    try quit(t);
}

test "R3: quitting while loading hangs" {
    const p = try H.Project.init("");
    defer p.deinit();
    const fifo = try std.fs.path.join(p.arena.allocator(), &.{ p.home, "config.jsonc" });
    try std.testing.expectEqual(@as(u8, 0), (try p.runRaw(&.{ "mkfifo", fifo })).code);
    const t = try Term.start(p, &.{});
    defer t.deinit();
    try t.see("loading…");
    try quit(t);
}

test "R4, R29: the terminal is put back after errors, signals and a panic" {
    const p = try H.Project.init("{\"sleep_ms\":20000,\"text\":\"late\"}\n");
    defer p.deinit();
    {
        const t = try Term.start(p, &.{"-c"});
        defer t.deinit();
        try std.testing.expectEqual(@as(u8, 1), try t.exit());
        try restored(t);
        try t.see("cx: no session to continue in this project");
    }
    for ([_]std.posix.SIG{ .TERM, .HUP, .INT }) |sig| {
        const t = try open(p, &.{});
        defer t.deinit();
        try t.signal(sig);
        try std.testing.expectEqual(@as(u8, 1), try t.exit());
        try restored(t);
    }
    {
        const t = try open(p, &.{});
        defer t.deinit();
        try t.send("go\r");
        try t.see("waiting for the model");
        try t.signal(.TERM);
        try std.testing.expectEqual(@as(u8, 1), try t.exit());
        try restored(t);
        try expect(contains(try p.sessionLog(), "{\"turn_end\":{\"status\":\"cancelled\"}}"));
    }
    try p.env.put("CX_CONFIG_CONTENT", "{\"max_steps\":\"many\"}");
    {
        const t = try Term.start(p, &.{});
        defer t.deinit();
        try std.testing.expectEqual(@as(u8, 1), try t.exit());
        try restored(t);
        try t.see("max_steps");
    }
    // The project's config is not trusted: its text may steer no terminal.
    try p.env.put("CX_CONFIG_CONTENT", "{\"model\":\"fake/m\"}");
    try p.writeFile("cx.jsonc", "{\"provider\":{\"a\u{9b}31mRED\u{202e}b\":{\"location\":\"no/pe\"}}}");
    {
        const t = try Term.start(p, &.{});
        defer t.deinit();
        try std.testing.expectEqual(@as(u8, 1), try t.exit());
        try restored(t);
        try t.see("aREDb");
        for ([_][]const u8{ "\u{9b}", "\u{202e}" }) |bad| try expect(!contains(t.vt.raw.items, bad));
    }
    try p.writeFile("cx.jsonc", "{}");
    try p.env.put("CX_TEST_PANIC", "1");
    const t = try Term.start(p, &.{});
    defer t.deinit();
    try std.testing.expectError(error.KilledBySignal, t.exit());
    try restored(t);
}

/// 60 numbered paragraphs.
const long_reply = blk: {
    @setEvalBranchQuota(10_000);
    var s: []const u8 = "{\"text\":\"";
    for (0..60) |i| s = s ++ std.fmt.comptimePrint("line {d:0>2} of the long reply\\n\\n", .{i});
    break :blk s ++ "\"}\n";
};

test "R5, R7, R9: long replies are in the scrollback once, also after resizes" {
    const p = try H.Project.init(long_reply ++ "{\"text\":\"Second.\"}\n");
    defer p.deinit();
    try p.env.put("NO_COLOR", "1");
    const t = try Term.startSized(p, &.{}, 100, 24);
    defer t.deinit();
    try t.see(ready);
    try t.send("go\r");
    try t.see("line 59");
    try idle(t);
    for ([_]u16{ 40, 120 }) |cols| {
        try t.resize(cols, 24);
        try t.send("x");
        try t.see("> x");
        try t.send("\x7f");
        try t.gone("> x");
        try t.count("· ask ·", 1);
    }
    try t.resize(15, 24);
    try t.see("too small");
    try t.resize(100, 24);
    try t.see(ready);
    try t.count("· ask ·", 1);
    const all = try t.all();
    defer gpa.free(all);
    var at: usize = 0;
    for (0..60) |i| {
        var buf: [40]u8 = undefined;
        const line = try std.fmt.bufPrint(&buf, "line {d:0>2} of the long reply", .{i});
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, all, line));
        at = std.mem.indexOfPos(u8, all, at, line) orelse return error.OutOfOrder;
    }
    try t.send("again\r");
    try t.see("Second.");
    for ([_][]const u8{ "\x1b[?1049h", "\x1b[?47h", "r\x1b", "\x1b[38", "\x1b[48" }) |never| try expect(!contains(t.vt.raw.items, never));
    // SGR with a colour: `ESC [ 0 ; … 3x m`.
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, t.vt.raw.items, i, "\x1b[0;")) |sgr| {
        const end = std.mem.indexOfScalarPos(u8, t.vt.raw.items, sgr, 'm').?;
        var params = std.mem.splitScalar(u8, t.vt.raw.items[sgr + 2 .. end], ';');
        while (params.next()) |n| try expect(try std.fmt.parseInt(u8, n, 10) < 30);
        i = end;
    }
    try quit(t);
}

test "R10, R11: a queued message, and Esc while the model does not answer" {
    const p = try H.Project.init("{\"sleep_ms\":700,\"text\":\"One.\"}\n{\"sleep_ms\":20000,\"text\":\"never\"}\n{\"text\":\"Three.\"}\n");
    defer p.deinit();
    const t = try open(p, &.{});
    defer t.deinit();
    try t.send("first\r");
    try t.see("waiting for the model");
    try t.send("second\r");
    try t.see("queued: second");
    try t.see("One.");
    try t.gone("queued: second");
    try t.see("waiting for the model");
    try t.send("third\r");
    try t.see("queued: third");
    const pressed = term.nowMs();
    try t.send("\x1b");
    try t.see("cancelled");
    try expect(term.nowMs() - pressed < 500);
    try t.see("> third");
    try t.send("\r");
    try t.see("Three.");
    try idle(t);
    try expect(contains(try p.fakeLog(), "\"last_user\":\"third\""));
    try quit(t);
}

test "R8, R21: a reply that starts over, a failed turn, and escape sequences in replies" {
    const p = try H.Project.init("{\"text\":\"Half done.\\n\\nMore \",\"fail\":{\"status\":503,\"retry_after_ms\":10}}\n" ++
        "{\"text\":\"Whole \\u001b]52;c;AAAA\\u0007\\u001b[2Jreply.\"}\n{\"fail\":{\"status\":400}}\n");
    defer p.deinit();
    const t = try open(p, &.{});
    defer t.deinit();
    try t.send("go\r");
    try t.see("Whole reply.");
    try t.see("Half done.");
    try t.see("the reply starts over");
    try expect(!contains(t.vt.raw.items, "\x1b]52") and !contains(t.vt.raw.items, "\x1b[2J"));
    try idle(t);
    try t.send("bad\r");
    try t.see("error: ");
    try quit(t);
}

test "R28: going on with a session shows its last exchange" {
    const p = try H.Project.init("{\"text\":\"Old reply.\"}\n{\"text\":\"Newest reply.\"}\n{\"text\":\"Now.\"}\n");
    defer p.deinit();
    for ([_][]const []const u8{ &.{ "ask", "old" }, &.{ "ask", "-c", "newest" } }) |args| try std.testing.expectEqual(@as(u8, 0), (try p.run(args, null)).code);
    const t = try open(p, &.{"-c"});
    defer t.deinit();
    try t.see("2 earlier messages");
    try t.see("> newest");
    try t.see("Newest reply.");
    try t.count("Old reply.", 0);
    try t.send("\x1b[A\x1b[A");
    try t.see("> old");
    try t.send("\x03go\r");
    try t.see("Now.");
    var lines = std.mem.splitBackwardsScalar(u8, std.mem.trim(u8, try p.fakeLog(), "\n"), '\n');
    const last = lines.next().?;
    for ([_][]const u8{ "old", "Old reply.", "newest", "Newest reply.", "go" }) |text| try expect(contains(last, text));
    try quit(t);
}
```

- [ ] **Step 10: Run everything, then commit**

Run: `zig build && task test:e2e && task ci`
Expected: PASS; run `task test:e2e` five times, a test that fails once is a bug.

```bash
git add build.zig src tests && git commit -m "feat(ui): cx opens the inline UI and runs turns"
```

### Task 12: Permission and question prompts, Ctrl-O

**Implements:** R11 (Esc at a prompt), R14, R15, R16, R20 (Ctrl-O), R25 (pastes answer nothing), R19 (end to end)

**Files:**
- Create: `src/ui/prompt.zig`
- Modify: `src/ui/app.zig`, `src/ui/run.zig`, `src/ui/ui.zig`
- Test: `src/ui/prompt.zig`, `src/ui/app.zig`, `tests/e2e/ui.zig`

**Interfaces:**
- Consumes: `bridge.What.permission`, `question`, `Bridge.answer` (Task 10); `cards.effect` (Task 9); `Editor` (Task 8); `Session.blobSize`, `Session.readBlob`.
- Produces:
  - `prompt.Prompt.init(gpa, item: *bridge.Item)`, `armed(now)`, `key(k) !Outcome`, `paste(text) !Outcome`, `body(arena, width)`, `shown(arena, width, height)`, `answer(arena, width, height)`; `prompt.guard_ms = 300`
  - `App.promptShown(now) bool`, `App.output(bytes, size)`, `Frame.prompt: bool`, `Action.read_output: []u8`

**Know this first (R15 is a safety rule):** a key answers a prompt only if it was read at least 300 ms after the frame with the prompt was written. Three things keep that true:
- `paint` reads everything that is already typed right after it wrote the first frame with the prompt, and counts it as typed at that moment, however long the next loop takes.
- A prompt that leaves the screen, because the terminal became too small, has to be shown again and waits again.
- A paste belongs to whatever was open when it began.

- [ ] **Step 1: Create `src/ui/prompt.zig`, with its tests**

```zig
//! A question the turn waits for: may this call run, or one that the model asks.
//!
//! Only input that came well after the prompt was on the screen can answer it. Whoever types
//! when it appears did not mean it.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const tools = @import("../tools/tools.zig");
const bridge = @import("bridge.zig");
const cards = @import("cards.zig");
const keys = @import("keys.zig");
const picker = @import("picker.zig");
const style = @import("style.zig");
const wrap_mod = @import("wrap.zig");
const Cursor = @import("live.zig").Cursor;
const Editor = @import("editor.zig").Editor;
const Row = wrap_mod.Row;

/// From the first frame that shows the prompt until a key can answer it.
pub const guard_ms = 300;
pub const max_answer_rows = 5;

const faint: style.Style = .{ .fg = .gray };

pub const Outcome = union(enum) {
    nothing,
    allow,
    deny,
    /// Valid until the prompt is freed.
    text: []const u8,
    /// Print all of it.
    show_all,
    too_long,
};

pub const Prompt = struct {
    /// The bridge item's: holds the request.
    arena: std.heap.ArenaAllocator,
    seq: u64,
    ask: union(enum) {
        permission: struct { call: shared.chat.ToolCall, preview: ?tools.Preview },
        question: struct { text: []const u8, options: []const []const u8 },
    },
    /// When it was first seen on the terminal; null while it is not there.
    shown_at: ?i64 = null,
    selected: ?usize = null,
    /// The free answer to a question.
    editor: Editor,
    /// The body laid out for a width: a diff of a large file is not made again for every frame.
    laid: std.heap.ArenaAllocator,
    laid_rows: []const Row = &.{},
    laid_for: struct { width: usize = 0, selected: ?usize = null } = .{},

    /// Takes the memory of `item`, which is a permission or a question. `item` stays valid to free.
    pub fn init(gpa: std.mem.Allocator, item: *bridge.Item) Prompt {
        defer item.arena = .init(gpa);
        return .{
            .arena = item.arena,
            .seq = switch (item.what) {
                .permission => |p| p.seq,
                .question => |q| q.seq,
                else => unreachable,
            },
            .ask = switch (item.what) {
                .permission => |p| .{ .permission = .{ .call = p.call, .preview = p.preview } },
                .question => |q| .{ .question = .{ .text = q.text, .options = q.options } },
                else => unreachable,
            },
            .editor = .init(gpa),
            .laid = .init(gpa),
        };
    }

    pub fn deinit(p: *Prompt) void {
        p.editor.deinit();
        p.laid.deinit();
        p.arena.deinit();
        p.* = undefined;
    }

    /// Whether input read at `now` may answer.
    pub fn armed(p: *const Prompt, now: i64) bool {
        return if (p.shown_at) |t| now - t >= guard_ms else false;
    }

    /// A key that may answer. Esc and Ctrl-C are the caller's.
    pub fn key(p: *Prompt, k: keys.Key) !Outcome {
        if (k.isCtrl('o')) return .show_all;
        const q = switch (p.ask) {
            .permission => {
                if (!k.ctrl and !k.alt and k.code == .char) {
                    if (k.code.char == 'y') return .allow;
                    if (k.code.char == 'n') return .deny;
                }
                return .nothing;
            },
            .question => |q| q,
        };
        const typed = std.mem.trim(u8, p.editor.text.items, &std.ascii.whitespace);
        if (k.code == .enter and k.plain()) {
            if (p.selected) |i| return .{ .text = q.options[i] };
            return if (typed.len > 0) .{ .text = p.editor.text.items } else .nothing;
        }
        if ((k.code == .up or k.code == .down) and q.options.len > 0 and (typed.len == 0 or p.selected != null)) {
            const last = q.options.len - 1;
            p.selected = if (p.selected) |i| (if (k.code == .up) i -| 1 else @min(i + 1, last)) else if (k.code == .up) last else 0;
            p.editor.clear();
            return .nothing;
        }
        const r = try p.editor.key(k);
        p.choose();
        return if (r == .too_long) .too_long else .nothing;
    }

    pub fn paste(p: *Prompt, text: []const u8) !Outcome {
        const r = try p.editor.insert(text);
        p.choose();
        return if (r == .too_long) .too_long else .nothing;
    }

    /// A typed number selects its option.
    fn choose(p: *Prompt) void {
        const n = std.fmt.parseInt(usize, std.mem.trim(u8, p.editor.text.items, " "), 10) catch 0;
        p.selected = if (n >= 1 and n <= p.ask.question.options.len) n - 1 else null;
    }

    /// All of it, in `arena`.
    pub fn body(p: *const Prompt, arena: std.mem.Allocator, width: usize) ![]const Row {
        var rows: std.ArrayList(Row) = .empty;
        switch (p.ask) {
            .permission => |x| {
                try rows.append(arena, try picker.cut(arena, &.{
                    .{ .text = "Allow ", .style = .{ .fg = .yellow } },
                    .{ .text = try picker.oneLine(arena, x.call.name), .style = .{ .fg = .yellow, .bold = true } },
                    .{ .text = "?", .style = .{ .fg = .yellow } },
                }, width));
                try rows.appendSlice(arena, try cards.effect(arena, x.call, x.preview, width));
            },
            .question => |q| {
                try rows.appendSlice(arena, try wrap_mod.wrap(arena, &.{.{ .text = try shared.sanitize.strip(arena, q.text), .style = .{ .bold = true } }}, .{ .width = width }));
                for (q.options, 1..) |o, n| {
                    const on = p.selected == n - 1;
                    const mark = try std.fmt.allocPrint(arena, "{s}{d}. ", .{ if (on) "❯ " else "  ", n });
                    try rows.appendSlice(arena, try wrap_mod.wrap(arena, &.{.{ .text = try shared.sanitize.strip(arena, o), .style = if (on) .{ .fg = .cyan } else .{} }}, .{
                        .width = width,
                        .first = try arena.dupe(style.Span, &.{.{ .text = mark, .style = .{ .fg = .cyan } }}),
                        .rest = &.{.{ .text = "     " }},
                    }));
                }
            },
        }
        return rows.items;
    }

    /// The laid out body. Valid until the next call.
    pub fn rowsFor(p: *Prompt, width: usize) ![]const Row {
        if (p.laid_rows.len == 0 or p.laid_for.width != width or p.laid_for.selected != p.selected) {
            p.laid_rows = &.{};
            _ = p.laid.reset(.retain_capacity);
            p.laid_rows = try p.body(p.laid.allocator(), width);
            p.laid_for = .{ .width = width, .selected = p.selected };
        }
        return p.laid_rows;
    }

    /// The first rows of the body in `height` rows, the last of which says what is missing.
    pub fn shown(p: *Prompt, arena: std.mem.Allocator, width: usize, height: usize) ![]const Row {
        const all = try p.rowsFor(width);
        if (all.len <= height or height == 0) return all[0..@min(all.len, height)];
        const hidden = try std.fmt.allocPrint(arena, "{d} more lines, Ctrl-O shows all", .{all.len - (height - 1)});
        const row = try picker.cut(arena, &.{.{ .text = hidden, .style = .{ .fg = .yellow, .bold = true } }}, width);
        return std.mem.concat(arena, Row, &.{ all[0 .. height - 1], &.{row} });
    }

    pub fn answerHeight(p: *const Prompt, arena: std.mem.Allocator, width: usize) !usize {
        return if (p.ask == .permission) 1 else (try p.editor.view(arena, width, max_answer_rows)).rows.len + 1;
    }

    /// How to answer, in `height` rows, at least 1. Null: no cursor.
    pub fn answer(p: *const Prompt, arena: std.mem.Allocator, width: usize, height: usize) !struct { rows: []const Row, cursor: ?Cursor } {
        if (p.ask == .permission) {
            const row = try picker.cut(arena, &.{
                .{ .text = "y", .style = .{ .bold = true } },
                .{ .text = " allow · ", .style = faint },
                .{ .text = "n", .style = .{ .bold = true } },
                .{ .text = " deny · ", .style = faint },
                .{ .text = "Esc", .style = .{ .bold = true } },
                .{ .text = " stop the turn", .style = faint },
            }, width);
            return .{ .rows = try arena.dupe(Row, &.{row}), .cursor = null };
        }
        const v = try p.editor.view(arena, width, @max(height, 2) - 1);
        if (height < 2) return .{ .rows = v.rows, .cursor = v.cursor };
        const text = if (p.ask.question.options.len > 0) "type an answer, or choose with a number or the arrow keys; Enter sends" else "type an answer; Enter sends";
        const hint = try picker.cut(arena, &.{.{ .text = text, .style = faint }}, width);
        return .{ .rows = try std.mem.concat(arena, Row, &.{ v.rows, &.{hint} }), .cursor = v.cursor };
    }
};

// ---------------------------------------------------------------- tests

fn made(what: bridge.What) Prompt {
    var item: bridge.Item = .{ .arena = .init(std.testing.allocator), .what = what };
    return .init(std.testing.allocator, &item);
}

test "R14, R15: only y and n answer, and only 300 ms after the prompt was seen" {
    var p = made(.{ .permission = .{ .seq = 3, .call = .{ .id = "1", .name = "shell", .args_json = "{\"command\":\"a\\nb\\nc\\nd\"}" }, .preview = null } });
    defer p.deinit();
    try std.testing.expect(!p.armed(1_000_000));
    p.shown_at = 1000;
    try std.testing.expect(!p.armed(1299) and p.armed(1300));
    for ([_]keys.Key{ .{ .code = .enter }, .{ .code = .{ .char = 'Y' } }, .{ .code = .{ .char = 'y' }, .alt = true }, .{ .code = .tab } }) |k| try std.testing.expect(try p.key(k) == .nothing);
    try std.testing.expect(try p.key(.{ .code = .{ .char = 'y' } }) == .allow);
    try std.testing.expect(try p.key(.{ .code = .{ .char = 'n' } }) == .deny);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqual(@as(usize, 5), (try p.shown(arena.allocator(), 40, 10)).len);
    const cut = try p.shown(arena.allocator(), 40, 3);
    try std.testing.expectEqualStrings("3 more lines, Ctrl-O shows all", cut[2].spans[0].text);
}

test "R16: answers by number, by arrow keys and in words" {
    const options = [_][]const u8{ "red", "blue" };
    const char = struct {
        fn f(c: u21) keys.Key {
            return .{ .code = .{ .char = c } };
        }
    }.f;
    const enter: keys.Key = .{ .code = .enter };
    var p = made(.{ .question = .{ .seq = 1, .text = "Which?", .options = &options } });
    defer p.deinit();
    try std.testing.expect(try p.key(enter) == .nothing);
    _ = try p.key(char('2'));
    try std.testing.expectEqualStrings("blue", (try p.key(enter)).text);
    _ = try p.key(char('0')); // "20" is no option, so it is the answer
    try std.testing.expectEqualStrings("20", (try p.key(enter)).text);
    p.editor.clear();
    p.selected = null;
    _ = try p.key(.{ .code = .down });
    try std.testing.expectEqualStrings("red", (try p.key(enter)).text);
    _ = try p.key(.{ .code = .down });
    _ = try p.key(.{ .code = .down });
    try std.testing.expectEqualStrings("blue", (try p.key(enter)).text);
    _ = try p.key(char('g'));
    _ = try p.paste("reen\n");
    try std.testing.expectEqualStrings("green\n", (try p.key(enter)).text);
}
```

- [ ] **Step 2: Use it in the app, with the tests**

```diff
diff --git a/src/ui/app.zig b/src/ui/app.zig
index 23923c5..3c90aac 100644
--- a/src/ui/app.zig
+++ b/src/ui/app.zig
@@ -12,4 +12,5 @@ const keys = @import("keys.zig");
 const markdown = @import("markdown.zig");
 const picker = @import("picker.zig");
+const prompt_mod = @import("prompt.zig");
 const style = @import("style.zig");
 const view = @import("view.zig");
@@ -39,8 +40,17 @@ pub const Action = union(enum) {
     cancel,
     quit,
+    /// Text belongs to whoever takes the action.
     answer: struct { seq: u64, answer: bridge.Answer },
+    /// Read this output from the session and pass it to `App.output`. Owned as well.
+    read_output: []u8,
 };
 
-pub const Frame = struct { finished: []const Row, rows: []const Row, cursor: ?Cursor };
+pub const Frame = struct {
+    finished: []const Row,
+    rows: []const Row,
+    cursor: ?Cursor,
+    /// The prompt is on it.
+    prompt: bool = false,
+};
 
 pub const App = struct {
@@ -77,4 +87,11 @@ pub const App = struct {
     queued: ?[]u8 = null,
     notice: ?Notice = null,
+    /// Takes the composer's place while the turn waits.
+    prompt: ?prompt_mod.Prompt = null,
+    /// The question that was open, and could be answered, when the paste that is coming in began.
+    /// Null: the paste goes to the composer, whatever is open when it ends.
+    paste_to: ?u64 = null,
+    /// The call that ended last, for Ctrl-O.
+    last_call: ?LastCall = null,
     /// Until then a second Ctrl-C quits.
     quit_until: i64 = std.math.minInt(i64),
@@ -88,4 +105,10 @@ pub const App = struct {
     const Running = struct { id: []u8, label: []u8, since: i64 };
     const Notice = struct { text: []const u8, until: i64 };
+    const LastCall = struct {
+        arena: std.heap.ArenaAllocator,
+        title: []const u8,
+        content: []const u8,
+        handle: ?[]const u8,
+    };
 
     pub fn init(gpa: std.mem.Allocator, size: Size) App {
@@ -94,5 +117,9 @@ pub const App = struct {
 
     pub fn deinit(app: *App) void {
-        for (app.actions.items) |a| if (a == .send) app.gpa.free(a.send);
+        for (app.actions.items) |a| switch (a) {
+            .send, .read_output => |t| app.gpa.free(t),
+            .answer => |x| if (x.answer == .text) app.gpa.free(x.answer.text),
+            .cancel, .quit => {},
+        };
         app.actions.deinit(app.gpa);
         app.out.deinit();
@@ -102,4 +129,6 @@ pub const App = struct {
         app.setRetry(null);
         app.editor.deinit();
+        app.closePrompt();
+        if (app.last_call) |*l| l.arena.deinit();
         app.paste.deinit(app.gpa);
         if (app.queued) |q| app.gpa.free(q);
@@ -116,4 +145,5 @@ pub const App = struct {
                 app.paste.clearRetainingCapacity();
                 app.paste_too_long = false;
+                app.paste_to = if (app.prompt) |*p| (if (p.ask == .question and p.armed(now)) p.seq else null) else null;
             },
             .paste => |bytes| {
@@ -126,4 +156,8 @@ pub const App = struct {
                 const text = try editor_mod.cleanPaste(app.gpa, app.paste.items);
                 defer app.gpa.free(text);
+                if (app.prompt) |*p| if (app.paste_to == p.seq) {
+                    if (try p.paste(text) == .too_long) app.say(too_long_text, now);
+                    return;
+                };
                 try app.edited(try app.editor.insert(text), now);
             },
@@ -132,7 +166,9 @@ pub const App = struct {
 
     fn key(app: *App, k: keys.Key, now: i64) !void {
+        if (app.prompt != null) return app.promptKey(k, now);
         if (try app.complete.key(&app.editor, k)) return;
         if (k.code == .esc) return app.stop();
         if (k.isCtrl('c')) return app.interrupt(now);
+        if (k.isCtrl('o')) return app.showOutput(now);
         if (k.isCtrl('d') and app.editor.text.items.len == 0) {
             if (app.phase != .running) try app.actions.append(app.gpa, .quit);
@@ -143,4 +179,71 @@ pub const App = struct {
     }
 
+    /// Input that comes too early is taken for part of the draft.
+    fn promptKey(app: *App, k: keys.Key, now: i64) !void {
+        const p = &app.prompt.?;
+        if (k.code == .esc or k.isCtrl('c')) return app.stop();
+        if (!p.armed(now)) {
+            if (k.code == .char and !k.ctrl and !k.alt) try app.edited(try app.editor.key(k), now);
+            return;
+        }
+        const answer: bridge.Answer = switch (try p.key(k)) {
+            .nothing => return,
+            .too_long => return app.say(too_long_text, now),
+            .show_all => return app.add(.note, try p.body(app.out.allocator(), app.width())),
+            .allow => .allow,
+            .deny => .deny,
+            .text => |t| .{ .text = try shared.sanitize.strip(app.gpa, t) },
+        };
+        errdefer if (answer == .text) app.gpa.free(answer.text);
+        if (answer == .text) try app.user(answer.text);
+        try app.actions.append(app.gpa, .{ .answer = .{ .seq = p.seq, .answer = answer } });
+        app.closePrompt();
+    }
+
+    fn closePrompt(app: *App) void {
+        if (app.prompt) |*p| p.deinit();
+        app.prompt = null;
+    }
+
+    /// Ctrl-O: all of the last call's output. What the card has is not all when it is stored.
+    fn showOutput(app: *App, now: i64) !void {
+        const l = if (app.last_call) |*l| l else return app.say("no tool has run yet", now);
+        if (l.handle) |h| {
+            const own = try app.gpa.dupe(u8, h);
+            errdefer app.gpa.free(own);
+            return app.actions.append(app.gpa, .{ .read_output = own });
+        }
+        try app.output(l.content, l.content.len);
+    }
+
+    /// Prints the output of the last call; `size` is what the session has of it.
+    pub fn output(app: *App, bytes: []const u8, size: u64) !void {
+        const l = if (app.last_call) |*l| l else return;
+        const a = app.out.allocator();
+        try app.noteFmt("output of {s}:", .{l.title}, .{ .bold = true });
+        const text = std.mem.trimEnd(u8, try shared.sanitize.strip(a, bytes), "\n");
+        try app.add(.note, try wrap_mod.wrap(a, &.{.{ .text = if (text.len > 0) text else "(none)" }}, .{
+            .width = app.width(),
+            .first = &.{.{ .text = "  " }},
+            .rest = &.{.{ .text = "  " }},
+            .mode = .exact,
+        }));
+        if (size > bytes.len) try app.noteFmt("only the first {d} of {d} bytes are shown", .{ bytes.len, size }, .{ .fg = .yellow });
+    }
+
+    fn rememberCall(app: *App, t: bridge.ToolEnd) !void {
+        var arena = std.heap.ArenaAllocator.init(app.gpa);
+        errdefer arena.deinit();
+        const a = arena.allocator();
+        const call: LastCall = .{
+            .title = try std.fmt.allocPrint(a, "{s}  {s}", .{ t.card.name, t.card.arg }),
+            .content = if (t.handle == null) try a.dupe(u8, t.card.content) else "",
+            .handle = if (t.handle) |h| try a.dupe(u8, h) else null,
+            .arena = arena,
+        };
+        if (app.last_call) |*l| l.arena.deinit();
+        app.last_call = call;
+    }
+
     const too_long_text = "that does not fit: the composer holds 256 KiB";
 
@@ -153,5 +256,8 @@ pub const App = struct {
     fn stop(app: *App) !void {
         switch (app.phase) {
-            .running => try app.actions.append(app.gpa, .cancel),
+            .running => {
+                app.closePrompt(); // the turn stops waiting by itself
+                try app.actions.append(app.gpa, .cancel);
+            },
             .loading => try app.takeBack(),
             .idle => {},
@@ -273,5 +379,5 @@ pub const App = struct {
 
     /// Something the turn reported. The caller frees `item` afterwards.
-    pub fn report(app: *App, item: *const bridge.Item, now: i64) !void {
+    pub fn report(app: *App, item: *bridge.Item, now: i64) !void {
         switch (item.what) {
             .thinking => app.working(.thinking, now),
@@ -325,8 +431,11 @@ pub const App = struct {
                 if (app.tools.items.len == 0) app.working(.waiting, now);
                 try app.add(.card, try cards.card(app.out.allocator(), t.card, app.width()));
+                try app.rememberCall(t);
             },
             .usage => |u| if (app.ledger) |l| try l.add(app.model.?, u.record, u.context_tokens),
-            .permission => |p| try app.actions.append(app.gpa, .{ .answer = .{ .seq = p.seq, .answer = .deny } }),
-            .question => |q| try app.actions.append(app.gpa, .{ .answer = .{ .seq = q.seq, .answer = .{ .text = "" } } }),
+            .permission, .question => {
+                app.closePrompt();
+                app.prompt = .init(app.gpa, item);
+            },
         }
     }
@@ -336,4 +445,5 @@ pub const App = struct {
         app.clearTools();
         app.setRetry(null);
+        app.closePrompt();
         app.phase = .idle;
         switch (o) {
@@ -428,4 +538,6 @@ pub const App = struct {
     pub fn frame(app: *App, arena: std.mem.Allocator, now: i64) !Frame {
         if (app.size.cols < min_size.cols or app.size.rows < min_size.rows) {
+            // Nobody can answer what is not there.
+            if (app.prompt) |*p| p.shown_at = null;
             const rows = try wrap_mod.wrap(arena, &.{.{ .text = "cx: terminal too small" }}, .{ .width = app.size.cols -| 1 });
             return .{ .finished = if (app.finished.items.len > max_held_rows) app.finished.items else &.{}, .rows = rows[0..@min(rows.len, @max(app.size.rows, 2) - 1)], .cursor = null };
@@ -440,4 +552,5 @@ pub const App = struct {
         const tools = try arena.alloc(Row, app.tools.items.len);
         for (tools, app.tools.items) |*r, t| r.* = try progress(arena, t.label, t.since, now, w);
+        const open = app.prompt != null;
         const composer = try app.editor.view(arena, w, max_composer_rows);
         const notice = if (app.notice) |n| n.until > now else false;
@@ -446,10 +559,12 @@ pub const App = struct {
             .reply = @min(reply.len, app.size.rows / 2),
             .space = @intFromBool(app.last != .none or reply.len > 0),
-            .tools = tools.len,
-            .status = @intFromBool(app.phase == .running and (tools.len == 0 or app.retry != null)),
-            .queued = @intFromBool(app.queued != null),
+            .tools = if (open) 0 else tools.len, // the question itself
+            .status = @intFromBool(!open and app.phase == .running and (tools.len == 0 or app.retry != null)),
+            .queued = @intFromBool(!open and app.queued != null),
             .notice = @intFromBool(notice),
-            .composer = composer.rows.len,
-            .list = app.complete.len,
+            .prompt = if (app.prompt) |*p| (try p.rowsFor(w)).len else 0,
+            .answer = if (app.prompt) |*p| try p.answerHeight(arena, w) else 0,
+            .composer = if (open) 0 else composer.rows.len,
+            .list = if (open) 0 else app.complete.len,
             .footer = 1,
         }, max_rows);
@@ -466,4 +581,12 @@ pub const App = struct {
         if (h.queued > 0) try rows.append(arena, try picker.cut(arena, &.{ .{ .text = "queued: ", .style = .{ .fg = .yellow } }, .{ .text = try picker.oneLine(arena, app.queued.?), .style = faint } }, w));
         if (h.notice > 0) try rows.append(arena, try picker.cut(arena, &.{.{ .text = app.notice.?.text, .style = .{ .fg = .yellow } }}, w));
+        if (app.prompt) |*p| {
+            try rows.appendSlice(arena, try p.shown(arena, w, h.prompt));
+            const answer = try p.answer(arena, w, h.answer);
+            const at: ?Cursor = if (answer.cursor) |c| .{ .row = rows.items.len + c.row, .col = c.col } else null;
+            try rows.appendSlice(arena, answer.rows);
+            if (h.footer > 0) try rows.append(arena, try footer.row(arena, app.model, app.ledger, w));
+            return .{ .finished = app.finished.items, .rows = rows.items, .cursor = at, .prompt = true };
+        }
         const shown = if (h.composer < composer.rows.len) try app.editor.view(arena, w, h.composer) else composer;
         const cursor: Cursor = .{ .row = rows.items.len + shown.cursor.row, .col = shown.cursor.col };
@@ -474,4 +597,12 @@ pub const App = struct {
     }
 
+    /// The last frame, with the prompt, is on the terminal. True the first time.
+    pub fn promptShown(app: *App, now: i64) bool {
+        const p = if (app.prompt) |*p| p else return false;
+        if (p.shown_at != null) return false;
+        p.shown_at = now;
+        return true;
+    }
+
     /// The `finished` rows of the last frame are on the terminal.
     pub fn wroteFinished(app: *App) void {
@@ -528,5 +659,12 @@ pub const Harness = struct {
     }
     pub fn event(h: *Harness, what: bridge.What) !void {
-        const item: bridge.Item = .{ .arena = undefined, .what = what };
+        var item: bridge.Item = .{ .arena = .init(std.testing.allocator), .what = what };
+        defer item.deinit();
+        // As from the bridge: nothing of the item may be used after it is freed.
+        if (what == .tool_end) {
+            const c = &item.what.tool_end.card;
+            c.arg = try item.arena.allocator().dupe(u8, c.arg);
+            c.content = try item.arena.allocator().dupe(u8, c.content);
+        }
         try h.app.report(&item, h.now);
     }
@@ -542,4 +680,5 @@ pub const Harness = struct {
         for (f.finished) |r| try line(a, &h.transcript, r);
         if (f.finished.len > 0) h.app.wroteFinished();
+        if (f.prompt) _ = h.app.promptShown(h.now);
         var out: std.ArrayList(u8) = .empty;
         for (f.rows) |r| try line(a, &out, r);
@@ -671,2 +810,120 @@ test "R7, R24: small terminals, and a composer of many lines" {
     try h.has("that does not fit");
 }
+
+test "R14, R15, R25: early input goes to the draft, and the answer comes later" {
+    var h = Harness.init();
+    defer h.deinit();
+    try h.app.loaded("fake/m", h.now);
+    try h.typed("go\r");
+    try h.sent("go");
+    const call: shared.chat.ToolCall = .{ .id = "1", .name = "shell", .args_json = "{\"command\":\"rm \\u001b[8mx\"}" };
+    try h.event(.{ .permission = .{ .seq = 9, .call = call, .preview = null } });
+    try h.typed("y\r"); // before it is painted
+    try h.has("Allow shell?\nrm \\x1b[8mx\ny allow");
+    h.now += 299;
+    try h.typed("y\r");
+    try std.testing.expectEqual(null, h.action());
+    // A paste that began in time to be early, cut everywhere.
+    var d: keys.Decoder = .{};
+    for ("\x1b[200~y\ry\x1b[201~", 0..) |b, i| {
+        if (i == 8) h.now += 400;
+        var one: []const u8 = &.{b};
+        while (d.next(&one)) |ev| try h.app.input(ev, h.now);
+    }
+    try std.testing.expectEqual(null, h.action());
+    try h.typed("\r\x1b[200~y\x1b[201~");
+    try std.testing.expectEqual(null, h.action());
+    try h.typed("y");
+    const a = h.action().?.answer;
+    try std.testing.expectEqual(@as(u64, 9), a.seq);
+    try std.testing.expect(a.answer == .allow);
+    try h.has("> yyy\n  yy\n");
+
+    // Esc stops the turn at any time.
+    try h.event(.{ .permission = .{ .seq = 10, .call = call, .preview = null } });
+    try h.typed("\x1b");
+    try std.testing.expect(h.action().? == .cancel);
+    try h.has("> yyy\n");
+}
+
+test "R15: a paste belongs to the question that was open when it began" {
+    var h = Harness.init();
+    defer h.deinit();
+    try h.app.loaded("fake/m", h.now);
+    try h.typed("go\r");
+    try h.sent("go");
+    const options = [_][]const u8{ "red", "blue" };
+    var d: keys.Decoder = .{};
+    const feed = struct {
+        fn f(x: *Harness, dec: *keys.Decoder, bytes: []const u8) !void {
+            var left = bytes;
+            while (dec.next(&left)) |ev| try x.app.input(ev, x.now);
+        }
+    }.f;
+    try feed(&h, &d, "\x1b[200~1"); // before there is a question
+    for ([_]u64{ 1, 2 }) |seq| {
+        try h.event(.{ .question = .{ .seq = seq, .text = "Which?", .options = &options } });
+        _ = try h.screen();
+        h.now += 1000;
+        try feed(&h, &d, "\x1b[201~\r");
+        try std.testing.expectEqual(null, h.action());
+        try std.testing.expectEqual(null, h.app.prompt.?.selected);
+        if (seq == 1) try feed(&h, &d, "\x1b[200~1"); // for the first question, ends in the second
+    }
+    try std.testing.expectEqualStrings("11", h.app.editor.text.items);
+    try feed(&h, &d, "\x1b[200~2\x1b[201~\r");
+    const a = h.action().?.answer;
+    defer std.testing.allocator.free(a.answer.text);
+    try std.testing.expectEqualStrings("blue", a.answer.text);
+}
+
+test "R14, R15: a prompt that went off the screen cannot be answered" {
+    var h = Harness.init();
+    defer h.deinit();
+    try h.app.loaded("fake/m", h.now);
+    try h.typed("go\r");
+    try h.sent("go");
+    try h.event(.{ .permission = .{ .seq = 1, .call = .{ .id = "1", .name = "shell", .args_json = "{\"command\":\"" ++ shared.text.repeat("l\\n", 60) ++ "\"}" }, .preview = null } });
+    _ = try h.screen();
+    h.now += 1000;
+    h.app.size = .{ .cols = 10, .rows = 20 };
+    _ = try h.screen();
+    try h.typed("y");
+    try std.testing.expectEqual(null, h.action());
+    h.app.size = .{ .cols = 20, .rows = 6 };
+    try h.has("Allow shell?\nl\n60 more lines, Ctrl");
+    h.now += 1000;
+    try h.typed("\x0f"); // Ctrl-O
+    _ = try h.screen();
+    try std.testing.expectEqual(@as(usize, 60), std.mem.count(u8, h.transcript.items, "\nl"));
+}
+
+test "R16, R20: a question keeps the draft, and Ctrl-O prints a call's output" {
+    var h = Harness.init();
+    defer h.deinit();
+    try h.app.loaded("fake/m", h.now);
+    try h.typed("\x0f");
+    try h.has("no tool has run yet");
+    try h.typed("go\rdraft");
+    try h.sent("go");
+    const options = [_][]const u8{ "red", "blue" };
+    try h.event(.{ .question = .{ .seq = 4, .text = "Which?", .options = &options } });
+    try h.has("Which?\n  1. red\n  2. blue\n> \n");
+    h.now += 300;
+    try h.typed("2");
+    try h.has("❯ 2. blue\n> 2\n");
+    try h.typed("\r");
+    const a = h.action().?.answer;
+    defer std.testing.allocator.free(a.answer.text);
+    try std.testing.expectEqualStrings("blue", a.answer.text);
+    try h.has("> draft");
+    try h.event(.{ .tool_end = .{ .id = "1", .handle = null, .card = .{ .name = "shell", .arg = "ls", .status = .ok, .elapsed_ms = 1, .content = "1\n2\n3\n4\n5\n6\n7" } } });
+    try h.typed("\x0f");
+    _ = try h.screen();
+    try std.testing.expect(std.mem.endsWith(u8, h.transcript.items, "output of shell  ls:\n  1\n  2\n  3\n  4\n  5\n  6\n  7\n"));
+    try h.event(.{ .tool_end = .{ .id = "1", .handle = "b0123456789abcdef", .card = .{ .name = "shell", .arg = "ls", .status = .ok, .elapsed_ms = 1, .content = "cut" } } });
+    try h.typed("\x0f");
+    const r = h.action().?.read_output;
+    defer std.testing.allocator.free(r);
+    try std.testing.expectEqualStrings("b0123456789abcdef", r);
+}
```

- [ ] **Step 3: Carry out the new actions, and read early input after the first frame**

```diff
diff --git a/src/ui/run.zig b/src/ui/run.zig
index 0df17a7..4b5ac93 100644
--- a/src/ui/run.zig
+++ b/src/ui/run.zig
@@ -120,4 +120,6 @@ const Ui = struct {
     input_at: i64 = 0,
     painted_at: i64 = std.math.minInt(i64) / 2,
+    /// Look for news without waiting for a wake-up.
+    recheck: bool = false,
     quitting: bool = false,
     code: u8 = 0,
@@ -150,5 +152,6 @@ const Ui = struct {
         var dirty = false;
         while (!ui.quitting) {
-            const ready = try ui.tty.poll(ui.timeout(dirty));
+            const ready = try ui.tty.poll(if (ui.recheck) 0 else ui.timeout(dirty));
+            ui.recheck = false;
             if (ui.tty.stopRequested()) {
                 ui.code = 1;
@@ -157,5 +160,5 @@ const Ui = struct {
             if (ready.closed) return error.TerminalGone;
             if (ready.input) {
-                try ui.readInput();
+                try ui.readInput(ui.now());
                 typed = true;
             }
@@ -189,9 +192,9 @@ const Ui = struct {
     }
 
-    fn readInput(ui: *Ui) !void {
+    /// `t` is when the input counts as typed.
+    fn readInput(ui: *Ui, t: i64) !void {
         var buf: [16 << 10]u8 = undefined;
         const n = ui.tty.read(&buf);
         if (n == 0) return error.TerminalGone;
-        const t = ui.now();
         ui.input_at = t;
         var left: []const u8 = buf[0..n];
@@ -205,4 +208,13 @@ const Ui = struct {
         if (try ui.live.frame(f.finished, f.rows, f.cursor, ui.app.size)) |bytes| try ui.tty.write(bytes);
         if (f.finished.len > 0) ui.app.wroteFinished();
+        if (!f.prompt) return;
+        // What was typed until now was not meant for the prompt, so read it before time goes on.
+        const t = ui.now();
+        if (ui.app.promptShown(t)) while (true) {
+            const ready = try ui.tty.poll(0);
+            ui.recheck = true; // the poll may have used up a wake-up
+            if (!ready.input) break;
+            try ui.readInput(t);
+        };
     }
 
@@ -256,8 +268,34 @@ const Ui = struct {
             .cancel => ui.rt.?.cancel.store(true, .release),
             .quit => ui.quitting = true,
-            .answer => |a| _ = try ui.bridge.?.answer(a.seq, a.answer),
+            .answer => |a| {
+                defer if (a.answer == .text) ui.o.gpa.free(a.answer.text);
+                _ = try ui.bridge.?.answer(a.seq, a.answer);
+            },
+            .read_output => |handle| {
+                defer ui.o.gpa.free(handle);
+                try ui.readOutput(handle);
+            },
         };
     }
 
+    fn readOutput(ui: *Ui, handle: []const u8) !void {
+        const sess = (ui.conv orelse return).sess;
+        var all: std.ArrayList(u8) = .empty;
+        defer all.deinit(ui.o.gpa);
+        const size = sess.blobSize(handle) catch |e| return ui.unreadable(e);
+        while (all.items.len < @min(size, bridge.max_output_bytes)) {
+            const part = sess.readBlob(ui.o.gpa, handle, all.items.len, bridge.max_output_bytes - all.items.len) catch |e| return ui.unreadable(e);
+            defer ui.o.gpa.free(part);
+            if (part.len == 0) break;
+            try all.appendSlice(ui.o.gpa, part);
+        }
+        try ui.app.output(all.items, size);
+    }
+
+    fn unreadable(ui: *Ui, e: anyerror) !void {
+        var buf: [100]u8 = undefined;
+        try ui.app.note(std.fmt.bufPrint(&buf, "could not read the stored output: {t}", .{e}) catch unreachable, .{ .fg = .red });
+    }
+
     /// Takes over `prompt`.
     fn startTurn(ui: *Ui, prompt: []u8) !void {
```

```diff
diff --git a/src/ui/ui.zig b/src/ui/ui.zig
index 4114772..8d93ff5 100644
--- a/src/ui/ui.zig
+++ b/src/ui/ui.zig
@@ -25,4 +25,5 @@ test {
     _ = @import("footer.zig");
     _ = @import("view.zig");
+    _ = @import("prompt.zig");
     _ = @import("app.zig");
     _ = @import("run.zig");
```

- [ ] **Step 4: Run the unit tests**

Run: `zig build test -Dtest-filter="ui."`
Expected: PASS

- [ ] **Step 5: Add the scenarios**

```diff
diff --git a/tests/e2e/ui.zig b/tests/e2e/ui.zig
index c8d8924..c3ee4c0 100644
--- a/tests/e2e/ui.zig
+++ b/tests/e2e/ui.zig
@@ -303,2 +303,179 @@ test "R28: going on with a session shows its last exchange" {
     try quit(t);
 }
+
+/// Waits out the time in which a new prompt takes no answer.
+fn settle() !void {
+    try io.sleep(.fromMilliseconds(350), .awake);
+}
+
+test "R14, R19: y writes the file, n does not, Enter does nothing; the diff is on the card" {
+    const write = "{\"tool_calls\":[{\"name\":\"write\",\"args\":{\"path\":\"a.txt\",\"content\":\"one\\n2\\nthree\\n\"}}]}\n";
+    const p = try H.Project.init("{\"tool_calls\":[{\"name\":\"read\",\"args\":{\"path\":\"a.txt\"}}]}\n" ++ write ++ write ++ "{\"text\":\"Finished.\"}\n");
+    defer p.deinit();
+    try p.writeFile("a.txt", "one\ntwo\nthree\n");
+    const t = try open(p, &.{});
+    defer t.deinit();
+    try t.send("go\r");
+    try t.see("Allow write?");
+    try t.see("- two");
+    try t.see("+ 2");
+    try settle();
+    try t.send("\r\rn");
+    try t.see("denied, ");
+    try std.testing.expectEqualStrings("one\ntwo\nthree\n", try p.readFile("a.txt"));
+    try t.see("Allow write?");
+    try settle();
+    try t.send("y");
+    try t.see("Finished.");
+    try std.testing.expectEqualStrings("one\n2\nthree\n", try p.readFile("a.txt"));
+    // Once, on the card of the call that ran.
+    try t.count("- two", 1);
+    try t.count("+ 2", 1);
+    try expect(try p.sessionLogHasLine(&.{ "\"denied\"", "write" }));
+    try quit(t);
+}
+
+test "R14, R15, R25: what is typed early, and pastes, approve nothing" {
+    const p = try H.Project.init("{\"sleep_ms\":500,\"tool_calls\":[{\"name\":\"shell\",\"args\":{\"command\":\"echo \\u001b[8m ran > ran.txt\"}}]}\n{\"text\":\"Finished.\"}\n");
+    defer p.deinit();
+    const t = try open(p, &.{});
+    defer t.deinit();
+    try t.send("go\r");
+    try t.see("waiting");
+    try t.send("yyyy");
+    try t.see("> yyyy");
+    try t.see("Allow shell?");
+    try t.see("echo \\x1b[8m ran > ran.txt");
+    try settle();
+    try t.send("\x1b[200~y\ry\r\x1b[201~");
+    try io.sleep(.fromMilliseconds(300), .awake);
+    try expect(!try p.fileExists("ran.txt"));
+    try t.send("n");
+    try t.see("Finished.");
+    try t.see("> yyyyy\n  y\n");
+    try expect(!try p.fileExists("ran.txt"));
+    try idle(t);
+    try t.send("\x03");
+    try t.gone("yyyyy");
+    try quit(t);
+}
+
+test "R14, R20: a long command, Ctrl-O, and the output of a call that fails" {
+    comptime var command: []const u8 = "";
+    comptime for (1..60) |i| {
+        command = command ++ std.fmt.comptimePrint("echo out{d:0>2}\\n", .{i});
+    };
+    const p = try H.Project.init("{\"tool_calls\":[{\"name\":\"shell\",\"args\":{\"command\":\"" ++ command ++ "exit 3\"}}]}\n{\"text\":\"Finished.\"}\n");
+    defer p.deinit();
+    const t = try open(p, &.{});
+    defer t.deinit();
+    try t.send("go\r");
+    try t.see("more lines, Ctrl-O shows all");
+    try t.count("exit 3", 0);
+    try settle();
+    try t.send("\x0f");
+    try t.see("exit 3");
+    try t.count("echo out30", 1);
+    try t.send("y");
+    try t.see("Finished.");
+    try t.see("more lines (Ctrl-O shows all)");
+    try t.count("out30", 1);
+    try t.send("\x0f");
+    try t.see("\n  [exit code 3]");
+    try t.count("output of shell", 1);
+    try t.count("\n  out30", 1);
+    try quit(t);
+}
+
+test "R8: what a tool prints steers no terminal, on its card or with Ctrl-O" {
+    const p = try H.Project.init("{\"tool_calls\":[{\"name\":\"shell\",\"args\":{\"command\":\"printf 'a\\\\033]52;c;AAAA\\\\007b\\\\033[2Jc\\\\n'\"}}]}\n{\"text\":\"Finished.\"}\n");
+    defer p.deinit();
+    const t = try open(p, &.{});
+    defer t.deinit();
+    try t.send("go\r");
+    try t.see("Allow shell?");
+    try settle();
+    try t.send("y");
+    try t.see("Finished.");
+    try t.see("    abc");
+    try t.send("\x0f");
+    try t.see("output of shell");
+    for ([_][]const u8{ "\x1b]", "\x1b[2J" }) |bad| try expect(!contains(t.vt.raw.items, bad));
+    try quit(t);
+}
+
+test "R20: Ctrl-O reads output that only the session has" {
+    const p = try H.Project.init("{\"tool_calls\":[{\"name\":\"shell\",\"args\":{\"command\":\"seq 1 20000\"}}]}\n{\"text\":\"Finished.\"}\n");
+    defer p.deinit();
+    const t = try open(p, &.{});
+    defer t.deinit();
+    try t.send("go\r");
+    try t.see("Allow shell?");
+    try settle();
+    try t.send("y");
+    try t.see("Finished.");
+    try t.count("\n  10000\n", 0);
+    try t.send("\x0f");
+    try t.see("  20000");
+    try t.count("\n  10000\n", 1);
+    try quit(t);
+}
+
+test "R11: Esc stops a running command and a permission prompt in time" {
+    const p = try H.Project.init("{\"tool_calls\":[{\"name\":\"shell\",\"args\":{\"command\":\"echo $$ > pid; sleep 30\"}}]}\n" ++
+        "{\"tool_calls\":[{\"name\":\"shell\",\"args\":{\"command\":\"true\"}},{\"name\":\"read\",\"args\":{\"path\":\"x\"}}]}\n");
+    defer p.deinit();
+    defer p.killGroupFromPidFile("pid");
+    const t = try open(p, &.{});
+    defer t.deinit();
+    try t.send("go\r");
+    try t.see("Allow shell?");
+    try settle();
+    try t.send("y");
+    try p.waitForFile("pid", term.wait_ms);
+    try t.see("• shell");
+    const first = term.nowMs();
+    try t.send("\x1b");
+    try t.see("– shell  echo $$");
+    try expect(term.nowMs() - first < 500);
+    try expect(H.groupGoneWithin(try p.readPidFile("pid"), 2000));
+    try t.see("\ncancelled\n"); // the turn has ended
+    try t.send("again\r");
+    try t.see("Allow shell?");
+    const second = term.nowMs();
+    try t.send("\x1b");
+    try t.gone("Allow shell?");
+    try t.see("– read");
+    try t.count("(cancelled, ", 3);
+    try expect(term.nowMs() - second < 500);
+    const log = try p.sessionLog();
+    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, log, "{\"turn_end\":{\"status\":\"cancelled\"}}"));
+    try expect(!contains(log, "\"denied\""));
+    try quit(t);
+}
+
+test "R16: questions are answered by number, with the arrow keys and in words" {
+    const ask = "{\"tool_calls\":[{\"name\":\"question\",\"args\":{\"question\":\"Which colour?\",\"options\":[\"red\",\"blue\",\"green\"]}}]}\n";
+    const p = try H.Project.init(ask ++ ask ++ ask ++ "{\"text\":\"Finished.\"}\n");
+    defer p.deinit();
+    const t = try open(p, &.{});
+    defer t.deinit();
+    try t.send("go\rmy draft");
+    for ([_][]const u8{ "2", "\x1b[B", "dark red" }, [_][]const u8{ "> blue", "> red", "> dark red" }) |keys, shown| {
+        try t.see("2. blue");
+        try settle();
+        try t.send(keys);
+        try settle();
+        try t.send("\r");
+        try t.see(shown);
+    }
+    try t.see("Finished.");
+    try t.see("> my draft");
+    var lines = std.mem.splitBackwardsScalar(u8, std.mem.trim(u8, try p.fakeLog(), "\n"), '\n');
+    const last = lines.next().?;
+    for ([_][]const u8{ "\"text\":\"blue\"", "\"text\":\"red\"", "\"text\":\"dark red\"" }) |a| try expect(contains(last, a));
+    try idle(t);
+    try t.send("\x03");
+    try t.gone("my draft");
+    try quit(t);
+}
```

- [ ] **Step 6: Run everything, then commit**

Run: `zig build && task test:e2e && task ci`
Expected: PASS

```bash
git add src tests && git commit -m "feat(ui): permission and question prompts, Ctrl-O for whole outputs"
```

### Task 13: Commands, the pickers and the list of files

**Implements:** R26 (the walk), R27, R28 (`/resume`), R29 (`/model` without a model, a used session)

**Files:**
- Create: `src/ui/commands.zig`
- Modify: `src/ui/app.zig`, `src/ui/run.zig`, `src/ui/ui.zig`
- Test: `src/ui/commands.zig`, `src/ui/app.zig`, `tests/e2e/ui.zig`

**Interfaces:**
- Consumes: `picker.Picker` and the completion list (Task 8); `session.Store.list`, `runtime.Ledger`, `gateway.models.table` (Task 3 and before); `tools.State.resetSession` (Task 2); `tools.projectFiles`; `App.resumed` (Task 11).
- Produces:
  - `commands.parse(text) ?Command`, `commands.message(text)`, `commands.costText(arena, ledger)`, `commands.modelItems(arena)`, `commands.sessionItems(arena, list, now_ms)`, `commands.help_text`
  - `App.chooseSession(list, now_ms, now)`, `App.sessionClosed(jobs)`, `App.sessionOpened(conv)`, `App.setFiles(files)`; `Action.clear`, `Action.list_sessions`, `Action.open_session: []u8`

**Know this first:**
- A turn uses the session that is open. `/resume` and `hi` can arrive in one read, and then the turn starts before the list of sessions would open. So `chooseSession` refuses while a turn runs, and `act` never closes a session then.
- `/resume` opens the other session before it closes the current one, so a session that another cx holds changes nothing.
- The walk borrows the runtime. cx sets its cancel flag when it leaves and waits at most 500 ms; a walk that hangs on the disk cannot be freed around, so cx then stops the background jobs and exits the process directly. The terminal is restored first in both cases.

- [ ] **Step 1: Create `src/ui/commands.zig`, with its tests**

```zig
//! The composer's `/` commands: which text is one, and what `/help`, `/cost` and the lists say.
const std = @import("std");
const gateway = @import("../gateway/gateway.zig");
const runtime = @import("../runtime/runtime.zig");
const session = @import("../session/session.zig");
const footer = @import("footer.zig");
const picker = @import("picker.zig");

pub const Command = union(enum) {
    /// The model named after it; null opens the list.
    model: ?[]const u8,
    clear,
    @"resume",
    cost,
    help,
    quit,
    /// Looks like a command and is none.
    unknown,
};

pub const unknown_text = "no such command: /help lists them, and // sends a message that starts with /";

/// Null when `text` is a message.
pub fn parse(text: []const u8) ?Command {
    if (text.len == 0 or text[0] != '/' or std.mem.startsWith(u8, text, "//")) return null;
    var words = std.mem.tokenizeAny(u8, text[1..], &std.ascii.whitespace);
    const name = words.next() orelse return .unknown;
    const arg = words.next();
    if (words.next() != null) return .unknown;
    if (std.mem.eql(u8, name, "model")) return .{ .model = arg };
    if (arg != null) return .unknown;
    inline for (.{ "clear", "resume", "cost", "help", "quit" }) |n| if (std.mem.eql(u8, name, n)) return @field(Command, n);
    return .unknown;
}

/// What is sent for a message: `//` at its start stands for `/`.
pub fn message(text: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, text, "//")) text[1..] else text;
}

pub const help_text =
    \\/model [provider/model]  choose the model for the next turns
    \\/clear                   start a new session
    \\/resume                  go on with another session of this project
    \\/cost                    tokens and estimated cost of this session
    \\/help                    this list
    \\/quit                    leave cx
    \\
    \\Enter sends. Alt-Enter, Shift-Enter or Ctrl-J starts a new line.
    \\@ completes the names of project files.
    \\Up and Down at the first and last line bring back earlier messages.
    \\Esc stops the turn. Ctrl-C does too, or clears the text; twice quits. Ctrl-D quits.
    \\Ctrl-O prints the whole output of the last tool, or all of a permission prompt.
;

/// Tokens and cost per model and in total.
pub fn costText(arena: std.mem.Allocator, ledger: ?*const runtime.Ledger) ![]const u8 {
    const l = ledger orelse return "no tokens used yet";
    if (l.rows.items.len == 0) return "no tokens used yet";
    var out: std.ArrayList(u8) = .empty;
    for (l.rows.items) |r| try costLine(arena, &out, r.model, r);
    if (l.rows.items.len > 1) try costLine(arena, &out, "total", l.total().row);
    try out.print(arena, "Costs are estimates from the list prices of {s}.", .{gateway.prices.as_of});
    return out.items;
}

fn costLine(arena: std.mem.Allocator, out: *std.ArrayList(u8), name: []const u8, r: runtime.Ledger.Row) !void {
    const u = r.usage;
    try out.print(arena, "{s}: {s} in", .{ name, try footer.tokens(arena, u.input_tokens) });
    if (u.cache_read_tokens > 0 or u.cache_write_tokens > 0)
        try out.print(arena, " ({s} from the cache, {s} written to it)", .{ try footer.tokens(arena, u.cache_read_tokens), try footer.tokens(arena, u.cache_write_tokens) });
    try out.print(arena, ", {s} out, ", .{try footer.tokens(arena, u.output_tokens)});
    if (r.cost == 0 and r.unpriced) try out.appendSlice(arena, "no price\n") else try out.print(arena, "{s}{s}\n", .{ try footer.money(arena, r.cost), if (r.unpriced) " and a part without a price" else "" });
}

/// Every model of the table, as `provider/model`.
pub fn modelItems(arena: std.mem.Allocator) ![]const picker.Item {
    const out = try arena.alloc(picker.Item, gateway.models.table.len);
    for (gateway.models.table, out) |m, *o| o.* = .{
        .label = try std.fmt.allocPrint(arena, "{s}/{s}", .{ m.provider, m.id }),
        .detail = try std.fmt.allocPrint(arena, "{s} context", .{try footer.tokens(arena, m.context_window)}),
    };
    return out;
}

/// `now_ms` is wall clock time, as in the summaries.
pub fn sessionItems(arena: std.mem.Allocator, list: []const session.Summary, now_ms: i64) ![]const picker.Item {
    const out = try arena.alloc(picker.Item, list.len);
    for (list, out) |s, *o| o.* = .{
        .label = if (s.title.len > 0) s.title else "(no title)",
        .detail = try age(arena, now_ms - s.updated_ms),
    };
    return out;
}

fn age(arena: std.mem.Allocator, ms: i64) ![]const u8 {
    const minutes: u64 = @intCast(@divFloor(@max(ms, 0), 60_000));
    if (minutes < 1) return "just now";
    if (minutes < 60) return std.fmt.allocPrint(arena, "{d} min ago", .{minutes});
    if (minutes < 24 * 60) return std.fmt.allocPrint(arena, "{d} h ago", .{minutes / 60});
    const days = minutes / (24 * 60);
    return std.fmt.allocPrint(arena, "{d} day{s} ago", .{ days, if (days == 1) "" else "s" });
}

test "R27: commands, messages, and words that are no command" {
    for ([_][]const u8{ "hello", "//x", "a /clear", " /clear", "" }) |t| try std.testing.expectEqual(null, parse(t));
    for ([_][]const u8{ "/", "/nope", "/clear now", "/model a b", "/usr/bin/x" }) |t| try std.testing.expect(parse(t).? == .unknown);
    try std.testing.expect(parse("/clear\n").? == .clear);
    try std.testing.expect(parse("/resume").? == .@"resume");
    try std.testing.expectEqual(null, parse("/model").?.model);
    try std.testing.expectEqualStrings("a/b", parse("/model a/b ").?.model.?);
    try std.testing.expectEqualStrings("/x", message("//x"));
    for (std.meta.fieldNames(Command)) |n| if (!std.mem.eql(u8, n, "unknown")) try std.testing.expect(std.mem.indexOf(u8, help_text, n) != null);
}

test "R27: /cost per model and in total; ages of sessions" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var l = runtime.Ledger.init(std.testing.allocator);
    defer l.deinit();
    try std.testing.expectEqualStrings("no tokens used yet", try costText(a, &l));
    try l.add("fake/m", .{ .input_tokens = 1500, .output_tokens = 20 }, 1);
    try l.add("anthropic/claude-sonnet-5-5", .{ .input_tokens = 1_000_000, .cache_read_tokens = 500_000 }, 1);
    const t = try costText(a, &l);
    try std.testing.expect(std.mem.startsWith(u8, t, "fake/m: 1.5k in, 20 out, no price\nanthropic/claude-sonnet-5-5: 1.0M in (500.0k from the cache, 0 written to it), 0 out, $"));
    try std.testing.expect(std.mem.indexOf(u8, t, "\ntotal: 1.0M in") != null);
    try std.testing.expect(std.mem.indexOf(u8, t, " and a part without a price\n") != null);
    for ([_]i64{ -5, 61_000, 7_300_000, 90_000_000, 200_000_000 }, [_][]const u8{ "just now", "1 min ago", "2 h ago", "1 day ago", "2 days ago" }) |ms, want| try std.testing.expectEqualStrings(want, try age(a, ms));
    try std.testing.expect((try modelItems(a)).len == gateway.models.table.len);
}
```

- [ ] **Step 2: Use it in the app, with the tests**

```diff
diff --git a/src/ui/app.zig b/src/ui/app.zig
index 3c90aac..6296bf8 100644
--- a/src/ui/app.zig
+++ b/src/ui/app.zig
@@ -4,7 +4,10 @@
 const std = @import("std");
 const shared = @import("../shared/shared.zig");
+const gateway = @import("../gateway/gateway.zig");
 const runtime = @import("../runtime/runtime.zig");
+const session = @import("../session/session.zig");
 const bridge = @import("bridge.zig");
 const cards = @import("cards.zig");
+const commands = @import("commands.zig");
 const editor_mod = @import("editor.zig");
 const footer = @import("footer.zig");
@@ -25,4 +28,7 @@ pub const no_model_text = "no model is set: choose one with /model, or set \"mod
 const min_size: Size = .{ .cols = 20, .rows = 6 };
 const max_composer_rows = 10;
+const max_picker_rows = 10;
+/// Most sessions that `/resume` offers.
+pub const max_sessions = 50;
 const notice_ms = 4000;
 const quit_window_ms = 2000;
@@ -44,4 +50,10 @@ pub const Action = union(enum) {
     /// Read this output from the session and pass it to `App.output`. Owned as well.
     read_output: []u8,
+    /// Close the session; the next message starts a new one.
+    clear,
+    /// Pass the project's other sessions to `App.chooseSession`.
+    list_sessions,
+    /// Open this one instead of the current one. Owned.
+    open_session: []u8,
 };
 
@@ -89,4 +101,6 @@ pub const App = struct {
     /// Takes the composer's place while the turn waits.
     prompt: ?prompt_mod.Prompt = null,
+    /// The list that `/model` or `/resume` opened. It takes the composer's place too.
+    list: ?List = null,
     /// The question that was open, and could be answered, when the paste that is coming in began.
     /// Null: the paste goes to the composer, whatever is open when it ends.
@@ -105,4 +119,9 @@ pub const App = struct {
     const Running = struct { id: []u8, label: []u8, since: i64 };
     const Notice = struct { text: []const u8, until: i64 };
+    const List = struct {
+        picker: picker.Picker,
+        /// Of the sessions, in the order of the items; null for models.
+        ids: ?[]const []const u8,
+    };
     const LastCall = struct {
         arena: std.heap.ArenaAllocator,
@@ -118,7 +137,7 @@ pub const App = struct {
     pub fn deinit(app: *App) void {
         for (app.actions.items) |a| switch (a) {
-            .send, .read_output => |t| app.gpa.free(t),
+            .send, .read_output, .open_session => |t| app.gpa.free(t),
             .answer => |x| if (x.answer == .text) app.gpa.free(x.answer.text),
-            .cancel, .quit => {},
+            .cancel, .quit, .clear, .list_sessions => {},
         };
         app.actions.deinit(app.gpa);
@@ -130,4 +149,5 @@ pub const App = struct {
         app.editor.deinit();
         app.closePrompt();
+        app.closeList();
         if (app.last_call) |*l| l.arena.deinit();
         app.paste.deinit(app.gpa);
@@ -167,4 +187,5 @@ pub const App = struct {
     fn key(app: *App, k: keys.Key, now: i64) !void {
         if (app.prompt != null) return app.promptKey(k, now);
+        if (app.list != null) return app.listKey(k);
         if (try app.complete.key(&app.editor, k)) return;
         if (k.code == .esc) return app.stop();
@@ -246,4 +267,5 @@ pub const App = struct {
     }
 
+    const turn_runs_text = "not while a turn runs; Esc stops it";
     const too_long_text = "that does not fit: the composer holds 256 KiB";
 
@@ -280,4 +302,5 @@ pub const App = struct {
         const text = app.editor.text.items;
         if (shared.chat.isBlank(text)) return;
+        if (commands.parse(text)) |c| return app.command(c, now);
         if (app.phase != .idle) {
             if (app.queued != null) return app.say("a message is already queued", now);
@@ -292,6 +315,89 @@ pub const App = struct {
     }
 
-    /// Starts a turn with a copy of `text`.
-    fn start(app: *App, text: []const u8, now: i64) !void {
+    fn command(app: *App, c: commands.Command, now: i64) !void {
+        switch (c) {
+            .unknown => return app.say(commands.unknown_text, now),
+            .model, .clear, .@"resume" => {
+                if (app.phase == .loading) return app.say("cx is still loading", now);
+                if (app.phase == .running) return app.say(turn_runs_text, now);
+            },
+            .cost, .help, .quit => {},
+        }
+        var arena = std.heap.ArenaAllocator.init(app.gpa);
+        defer arena.deinit();
+        const a = arena.allocator();
+        switch (c) {
+            .unknown => unreachable,
+            .model => |name| if (name) |n| {
+                const bad = if (gateway.models.splitRef(n)) |_| false else |_| true;
+                if (bad) return app.say("a model is named provider/model, for example anthropic/claude-sonnet-5-5", now);
+                try app.setModel(n);
+            } else {
+                app.list = .{ .picker = try .init(app.gpa, "Model", try commands.modelItems(a)), .ids = null };
+            },
+            .clear => try app.actions.append(app.gpa, .clear),
+            .@"resume" => try app.actions.append(app.gpa, .list_sessions),
+            .cost => try app.note(try commands.costText(a, app.ledger), .{}),
+            .help => try app.note(commands.help_text, .{}),
+            .quit => try app.actions.append(app.gpa, .quit),
+        }
+        app.editor.clear();
+        app.complete.update(&app.editor);
+    }
+
+    fn setModel(app: *App, name: []const u8) !void {
+        const own = try app.gpa.dupe(u8, name);
+        app.gpa.free(app.model.?);
+        app.model = own;
+        try app.noteFmt("model: {s}", .{name}, faint);
+    }
+
+    /// Opens the list of `/resume`. `now_ms` is wall clock time.
+    pub fn chooseSession(app: *App, list: []const session.Summary, now_ms: i64, now: i64) !void {
+        // A message that came right behind the command has started a turn, which uses the session.
+        if (app.phase != .idle) return app.say(turn_runs_text, now);
+        if (list.len == 0) return app.say("this project has no other session", now);
+        var arena = std.heap.ArenaAllocator.init(app.gpa);
+        defer arena.deinit();
+        var p = try picker.Picker.init(app.gpa, "Session", try commands.sessionItems(arena.allocator(), list, now_ms));
+        errdefer p.deinit();
+        const ids = try p.arena.allocator().alloc([]const u8, list.len);
+        for (ids, list) |*id, s| id.* = try p.arena.allocator().dupe(u8, s.id);
+        app.list = .{ .picker = p, .ids = ids };
+    }
+
+    fn listKey(app: *App, k: keys.Key) !void {
+        const l = &app.list.?;
+        if (k.isCtrl('c')) return app.closeList();
+        switch (try l.picker.key(k)) {
+            .open, .ignored => {},
+            .closed => app.closeList(),
+            .chosen => |i| {
+                defer app.closeList();
+                const ids = l.ids orelse return app.setModel(l.picker.items[i].label);
+                const own = try app.gpa.dupe(u8, ids[i]);
+                errdefer app.gpa.free(own);
+                try app.actions.append(app.gpa, .{ .open_session = own });
+            },
+        }
+    }
+
+    fn closeList(app: *App) void {
+        if (app.list) |*l| l.picker.deinit();
+        app.list = null;
+    }
+
+    /// The session was closed, and `jobs` background jobs with it.
+    pub fn sessionClosed(app: *App, jobs: usize) !void {
+        app.ledger = null;
+        app.editor.clearHistory();
+        if (app.last_call) |*l| l.arena.deinit();
+        app.last_call = null;
+        if (jobs > 0) try app.noteFmt("{d} background job{s} stopped", .{ jobs, if (jobs == 1) "" else "s" }, faint);
+    }
+
+    /// Starts a turn with a copy of the message.
+    fn start(app: *App, typed: []const u8, now: i64) !void {
+        const text = commands.message(typed);
         const own = try app.gpa.dupe(u8, text);
         errdefer app.gpa.free(own);
@@ -336,4 +442,20 @@ pub const App = struct {
     }
 
+    /// The project's files for `@`; they stay valid until the next call.
+    pub fn setFiles(app: *App, files: []const []const u8) void {
+        app.complete.files = files;
+        app.complete.update(&app.editor);
+    }
+
+    /// `resumed`, for a session that takes the place of another one. Its model goes on with it.
+    pub fn sessionOpened(app: *App, conv: *runtime.Conversation) !void {
+        if (conv.recorded_model.len > 0) {
+            const own = try app.gpa.dupe(u8, conv.recorded_model);
+            app.gpa.free(app.model.?);
+            app.model = own;
+        }
+        try app.resumed(conv);
+    }
+
     /// For the Up key: a message of an earlier run, as it would be typed.
     fn recall(app: *App, text: []const u8) !void {
@@ -552,5 +674,5 @@ pub const App = struct {
         const tools = try arena.alloc(Row, app.tools.items.len);
         for (tools, app.tools.items) |*r, t| r.* = try progress(arena, t.label, t.since, now, w);
-        const open = app.prompt != null;
+        const open = app.prompt != null or app.list != null;
         const composer = try app.editor.view(arena, w, max_composer_rows);
         const notice = if (app.notice) |n| n.until > now else false;
@@ -566,5 +688,5 @@ pub const App = struct {
             .answer = if (app.prompt) |*p| try p.answerHeight(arena, w) else 0,
             .composer = if (open) 0 else composer.rows.len,
-            .list = if (open) 0 else app.complete.len,
+            .list = if (app.list) |*l| @min(@max(l.picker.matches.items.len, 1) + 1, max_picker_rows) else if (open) 0 else app.complete.len,
             .footer = 1,
         }, max_rows);
@@ -589,4 +711,9 @@ pub const App = struct {
             return .{ .finished = app.finished.items, .rows = rows.items, .cursor = at, .prompt = true };
         }
+        if (app.list) |*l| {
+            try rows.appendSlice(arena, try l.picker.rows(arena, w, h.list));
+            if (h.footer > 0) try rows.append(arena, try footer.row(arena, app.model, app.ledger, w));
+            return .{ .finished = app.finished.items, .rows = rows.items, .cursor = null };
+        }
         const shown = if (h.composer < composer.rows.len) try app.editor.view(arena, w, h.composer) else composer;
         const cursor: Cursor = .{ .row = rows.items.len + shown.cursor.row, .col = shown.cursor.col };
@@ -928,2 +1055,76 @@ test "R16, R20: a question keeps the draft, and Ctrl-O prints a call's output" {
     try std.testing.expectEqualStrings("b0123456789abcdef", r);
 }
+
+test "R27: commands act, refuse while a turn runs, and are never sent" {
+    var h = Harness.init();
+    defer h.deinit();
+    try h.typed("/clear\r");
+    try h.has("cx is still loading");
+    try h.typed("\x03");
+    try h.app.loaded("fake/m", h.now);
+    try h.typed("/nope\r");
+    try h.has("no such command");
+    try h.has("> /nope");
+    try h.typed("\x03/clear\r");
+    try std.testing.expect(h.action().? == .clear);
+    try h.typed("/resume\r");
+    try std.testing.expect(h.action().? == .list_sessions);
+    try h.typed("/model nope\r");
+    try h.has("a model is named provider/model");
+    try h.typed("\x03/model x/y\r");
+    try h.has("x/y · ask");
+    try h.typed("/model\r");
+    try h.has("Model  type to filter");
+    try h.typed("opus-5-5");
+    try h.has("❯ ");
+    try h.typed("\r");
+    try std.testing.expect(std.mem.indexOf(u8, h.app.model.?, "opus-5-5") != null);
+    try h.typed("/cost\r");
+    try h.typed("/help\r");
+    _ = try h.screen();
+    try std.testing.expect(std.mem.indexOf(u8, h.transcript.items, "no tokens used yet\n") != null);
+    try std.testing.expect(std.mem.indexOf(u8, h.transcript.items, "Ctrl-D quits") != null);
+    try h.typed("//x\r");
+    try h.sent("/x");
+    try h.typed("/model\r");
+    try h.has("not while a turn runs");
+    try h.typed("\x03"); // stops the turn
+    try std.testing.expect(h.action().? == .cancel);
+    try h.app.turnEnded(.{ .status = .cancelled }, h.now);
+    // A queued message comes back as it was typed, not as a command.
+    try h.typed("\x03go\r//quit\r");
+    try h.sent("go");
+    try h.has("queued: //quit");
+    try h.typed("\x1b");
+    try std.testing.expect(h.action().? == .cancel);
+    try h.app.turnEnded(.{ .status = .cancelled }, h.now);
+    try h.has("> //quit");
+    try h.typed("\x03/quit\r");
+    try std.testing.expect(h.action().? == .quit);
+    try std.testing.expectEqual(null, h.action());
+}
+
+test "R27, R11: the list of sessions; Esc only closes it" {
+    var h = Harness.init();
+    defer h.deinit();
+    try h.app.loaded("fake/m", h.now);
+    try h.app.chooseSession(&.{}, 0, h.now);
+    try h.has("no other session");
+    const list = [_]session.Summary{ .{ .id = "aa", .title = "first", .updated_ms = 0 }, .{ .id = "bb", .title = "", .updated_ms = 60_000 } };
+    try h.app.chooseSession(&list, 120_000, h.now);
+    try h.has("❯ first  2 min ago\n  (no title)  1 min ago\n");
+    try h.typed("\x1b");
+    try h.has("> \n");
+    try std.testing.expectEqual(null, h.action());
+    try h.typed("/resume\rhi\r"); // in one read
+    try std.testing.expect(h.action().? == .list_sessions);
+    try h.sent("hi");
+    try h.app.chooseSession(&list, 120_000, h.now);
+    try std.testing.expectEqual(null, h.app.list);
+    try h.app.turnEnded(.{ .status = .done }, h.now);
+    try h.app.chooseSession(&list, 120_000, h.now);
+    try h.typed("\x1b[B\r");
+    const a = h.action().?.open_session;
+    defer std.testing.allocator.free(a);
+    try std.testing.expectEqualStrings("bb", a);
+}
diff --git a/src/ui/ui.zig b/src/ui/ui.zig
index 8d93ff5..11c2eca 100644
--- a/src/ui/ui.zig
+++ b/src/ui/ui.zig
@@ -26,4 +26,5 @@ test {
     _ = @import("view.zig");
     _ = @import("prompt.zig");
+    _ = @import("commands.zig");
     _ = @import("app.zig");
     _ = @import("run.zig");
```

- [ ] **Step 3: Carry out the new actions, and list the files in the background**

```diff
diff --git a/src/ui/run.zig b/src/ui/run.zig
index 4b5ac93..6376fc5 100644
--- a/src/ui/run.zig
+++ b/src/ui/run.zig
@@ -7,4 +7,6 @@ const config = @import("../config/config.zig");
 const agent = @import("../agent/agent.zig");
 const runtime = @import("../runtime/runtime.zig");
+const session = @import("../session/session.zig");
+const tools = @import("../tools/tools.zig");
 const app_mod = @import("app.zig");
 const bridge = @import("bridge.zig");
@@ -18,6 +20,6 @@ const Tty = @import("tty.zig").Tty;
 /// At most 60 frames a second; what the user types is shown at once.
 const frame_ms = 16;
-/// How long the exit waits for loading to end.
-const load_grace_ms = 500;
+/// How long the exit waits for loading, and for the list of files.
+const grace_ms = 500;
 
 pub const Options = struct {
@@ -110,4 +112,29 @@ pub const Load = struct {
 };
 
+/// Lists the project's files for `@`.
+const Walk = struct {
+    arena: std.heap.ArenaAllocator,
+    files: []const []const u8 = &.{},
+    cancel: std.atomic.Value(bool) = .init(false),
+    done: std.atomic.Value(bool) = .init(false),
+    future: std.Io.Future(void) = undefined,
+
+    fn task(w: *Walk, ui: *const Ui) void {
+        w.list(ui) catch {}; // then there is nothing to complete
+        w.done.store(true, .release);
+        ui.tty.wakeUp();
+    }
+
+    fn list(w: *Walk, ui: *const Ui) !void {
+        const a = w.arena.allocator();
+        const rt = ui.rt.?;
+        const all = try tools.projectFiles(a, ui.o.gpa, ui.o.io, ui.o.env, rt.root, rt.cwd, &w.cancel);
+        var kept: std.ArrayList([]const u8) = .empty;
+        // A name with control characters could not be shown or typed as it is.
+        for (all) |f| if (std.mem.eql(u8, f, try shared.sanitize.strip(a, f)) and std.mem.indexOfAny(u8, f, "\n\t") == null) try kept.append(a, f);
+        w.files = kept.items;
+    }
+};
+
 const Ui = struct {
     o: Options,
@@ -136,4 +163,7 @@ const Ui = struct {
     conv: ?*runtime.Conversation = null,
     turn: ?std.Io.Future(void) = null,
+    walk: ?*Walk = null,
+    /// What the completion list points into.
+    files: ?std.heap.ArenaAllocator = null,
 
     fn now(ui: *const Ui) i64 {
@@ -173,4 +203,5 @@ const Ui = struct {
             if (!ui.loaded and ui.load.done.load(.acquire)) try ui.finishLoading();
             if (ui.bridge != null) try ui.drain();
+            if (ui.walk) |w| if (w.done.load(.acquire)) ui.finishWalk();
             try ui.act();
             // The rest of a paste comes first.
@@ -235,4 +266,27 @@ const Ui = struct {
         if (ui.conv) |c| try ui.app.resumed(c);
         try ui.app.loaded(l.model, ui.now());
+        ui.startWalk();
+    }
+
+    /// Without it there is no completion, and nothing else is lost.
+    fn startWalk(ui: *Ui) void {
+        if (ui.walk != null) return;
+        const w = ui.o.gpa.create(Walk) catch return;
+        w.* = .{ .arena = .init(ui.o.gpa) };
+        w.future = ui.o.io.concurrent(Walk.task, .{ w, ui }) catch {
+            w.arena.deinit();
+            return ui.o.gpa.destroy(w);
+        };
+        ui.walk = w;
+    }
+
+    fn finishWalk(ui: *Ui) void {
+        const w = ui.walk.?;
+        ui.walk = null;
+        w.future.await(ui.o.io);
+        ui.app.setFiles(w.files);
+        if (ui.files) |*f| f.deinit();
+        ui.files = w.arena;
+        ui.o.gpa.destroy(w);
     }
 
@@ -260,4 +314,5 @@ const Ui = struct {
         if (ended) |o| {
             try ui.app.turnEnded(o, ui.now());
+            ui.startWalk(); // it may have made files
         }
     }
@@ -276,14 +331,54 @@ const Ui = struct {
                 try ui.readOutput(handle);
             },
+            .clear => {
+                if (ui.turn != null) continue; // it uses the session
+                if (ui.conv) |c| c.close();
+                ui.conv = null;
+                try ui.app.sessionClosed(ui.rt.?.tool_state.resetSession(ui.o.io));
+                try ui.app.note("new session", .{ .fg = .gray });
+            },
+            .list_sessions => try ui.listSessions(),
+            .open_session => |id| {
+                defer ui.o.gpa.free(id);
+                if (ui.turn == null) try ui.openSession(id);
+            },
         };
     }
 
+    fn listSessions(ui: *Ui) !void {
+        var arena = std.heap.ArenaAllocator.init(ui.o.gpa);
+        defer arena.deinit();
+        const rt = ui.rt.?;
+        // One more, because the open session is not offered.
+        const all = rt.store.list(arena.allocator(), rt.root, app_mod.max_sessions + 1) catch |e| return ui.failure("could not list the sessions", e);
+        var others: std.ArrayList(session.Summary) = .empty;
+        for (all) |s| {
+            if (ui.conv) |c| if (std.mem.eql(u8, s.id, c.sess.id)) continue;
+            if (others.items.len < app_mod.max_sessions) try others.append(arena.allocator(), s);
+        }
+        try ui.app.chooseSession(others.items, std.Io.Timestamp.now(ui.o.io, .real).toMilliseconds(), ui.now());
+    }
+
+    /// The current session stays open unless the other one could be opened.
+    fn openSession(ui: *Ui, id: []const u8) !void {
+        const rt = ui.rt.?;
+        var diag: runtime.conversation.Diag = .{};
+        const conv = runtime.Conversation.start(&rt.store, rt.root, .{ .id = id }, &diag) catch |e| {
+            if (e != error.Reported) return e;
+            return ui.app.note(diag.text, .{ .fg = .red });
+        };
+        if (ui.conv) |c| c.close();
+        ui.conv = conv;
+        try ui.app.sessionClosed(rt.tool_state.resetSession(ui.o.io));
+        try ui.app.sessionOpened(conv);
+    }
+
     fn readOutput(ui: *Ui, handle: []const u8) !void {
         const sess = (ui.conv orelse return).sess;
         var all: std.ArrayList(u8) = .empty;
         defer all.deinit(ui.o.gpa);
-        const size = sess.blobSize(handle) catch |e| return ui.unreadable(e);
+        const size = sess.blobSize(handle) catch |e| return ui.failure("could not read the stored output", e);
         while (all.items.len < @min(size, bridge.max_output_bytes)) {
-            const part = sess.readBlob(ui.o.gpa, handle, all.items.len, bridge.max_output_bytes - all.items.len) catch |e| return ui.unreadable(e);
+            const part = sess.readBlob(ui.o.gpa, handle, all.items.len, bridge.max_output_bytes - all.items.len) catch |e| return ui.failure("could not read the stored output", e);
             defer ui.o.gpa.free(part);
             if (part.len == 0) break;
@@ -293,7 +388,7 @@ const Ui = struct {
     }
 
-    fn unreadable(ui: *Ui, e: anyerror) !void {
-        var buf: [100]u8 = undefined;
-        try ui.app.note(std.fmt.bufPrint(&buf, "could not read the stored output: {t}", .{e}) catch unreachable, .{ .fg = .red });
+    fn failure(ui: *Ui, what: []const u8, e: anyerror) !void {
+        var buf: [200]u8 = undefined;
+        try ui.app.note(std.fmt.bufPrint(&buf, "{s}: {t}", .{ what, e }) catch what, .{ .fg = .red });
     }
 
@@ -369,4 +464,5 @@ const Ui = struct {
         }
         if (ui.rt) |rt| rt.cancel.store(true, .release);
+        if (ui.walk) |w| w.cancel.store(true, .release);
         if (ui.turn) |*t| {
             ui.waitForTurn();
@@ -379,11 +475,18 @@ const Ui = struct {
             c.close();
         }
+        const walk_ended = ui.waitForWalk();
         ui.closeTty(id);
         if (ui.load.failure) |text| try message(ui.o.gpa, err, text);
         if (ui.failed) |e| try err.print("cx: the UI stopped: {t}\n", .{e});
         try err.flush();
+        if (!walk_ended) {
+            // It hangs on the disk and uses the runtime, so nothing can be freed but the jobs.
+            _ = ui.rt.?.tool_state.resetSession(ui.o.io);
+            std.process.exit(ui.code);
+        }
 
         if (ui.bridge) |*b| b.deinit();
         ui.app.deinit();
+        if (ui.files) |*f| f.deinit();
         ui.live.deinit();
         ui.frame_arena.deinit();
@@ -409,5 +512,5 @@ const Ui = struct {
     fn waitForLoad(ui: *Ui) bool {
         if (ui.loaded or ui.load.tty == null) return true;
-        const end = ui.now() + load_grace_ms;
+        const end = ui.now() + grace_ms;
         while (!ui.load.done.load(.acquire)) {
             const left = end - ui.now();
@@ -421,4 +524,15 @@ const Ui = struct {
     }
 
+    fn waitForWalk(ui: *Ui) bool {
+        const w = ui.walk orelse return true;
+        const end = ui.now() + grace_ms;
+        while (!w.done.load(.acquire)) {
+            if (ui.now() > end) return false;
+            ui.o.io.sleep(.fromMilliseconds(5), .awake) catch {};
+        }
+        ui.finishWalk();
+        return true;
+    }
+
     /// The turn's task can wait for room in the queue, so this goes on draining.
     fn waitForTurn(ui: *Ui) void {
```

- [ ] **Step 4: Run the unit tests**

Run: `zig build test -Dtest-filter="ui."`
Expected: PASS

- [ ] **Step 5: Add the scenarios**

```diff
diff --git a/tests/e2e/ui.zig b/tests/e2e/ui.zig
index c3ee4c0..871038c 100644
--- a/tests/e2e/ui.zig
+++ b/tests/e2e/ui.zig
@@ -480,2 +480,179 @@ test "R16: questions are answered by number, with the arrow keys and in words" {
     try quit(t);
 }
+
+test "R27: /clear forgets what was read, stops jobs and starts a new session" {
+    const edit = "{\"tool_calls\":[{\"name\":\"edit\",\"args\":{\"path\":\"a.txt\",\"old_string\":\"one\",\"new_string\":\"two\"}}]}\n";
+    const p = try H.Project.init("{\"tool_calls\":[{\"name\":\"read\",\"args\":{\"path\":\"a.txt\"}},{\"name\":\"shell\",\"args\":{\"command\":\"echo $$ > pid; exec sleep 60\",\"background\":true}}]}\n{\"text\":\"Started.\"}\n" ++
+        edit ++ "{\"text\":\"Finished.\"}\n");
+    defer p.deinit();
+    defer p.killGroupFromPidFile("pid");
+    try p.writeFile("a.txt", "one\n");
+    const t = try open(p, &.{});
+    defer t.deinit();
+    try t.send("go\r");
+    try t.see("Allow shell?");
+    try settle();
+    try t.send("y");
+    try t.see("Started.");
+    try p.waitForFile("pid", term.wait_ms);
+    try idle(t);
+    try t.send("/clear\r");
+    try t.see("1 background job stopped");
+    try t.see("new session");
+    try expect(H.groupGoneWithin(try p.readPidFile("pid"), 3000));
+    try t.send("change it\r");
+    try t.see("Allow edit?");
+    try settle();
+    try t.send("y");
+    try t.see("Finished.");
+    try t.see("✗ edit");
+    try std.testing.expectEqualStrings("one\n", try p.readFile("a.txt"));
+    // The new session's request starts with its own message.
+    var lines = std.mem.splitBackwardsScalar(u8, std.mem.trim(u8, try p.fakeLog(), "\n"), '\n');
+    try expect(!contains(lines.next().?, "Started."));
+    try quit(t);
+}
+
+test "R27: commands are never sent, and /model is refused while a turn runs" {
+    const p = try H.Project.init("{\"sleep_ms\":60000,\"text\":\"never\"}\n{\"text\":\"Finished.\",\"usage\":{\"input_tokens\":1500,\"output_tokens\":20}}\n");
+    defer p.deinit();
+    const t = try open(p, &.{});
+    defer t.deinit();
+    try t.send("/nope\r");
+    try t.see("no such command");
+    try t.send("\x03/help\r");
+    try t.see("/resume ");
+    try t.send("go\r");
+    try t.see("waiting for the model");
+    try t.send("/model\r");
+    try t.see("not while a turn runs");
+    try t.send("\x1b");
+    try t.see("\ncancelled\n");
+    try t.send("\x03//x\r");
+    try t.see("Finished.");
+    try idle(t);
+    try t.send("/cost\r");
+    try t.see("fake/m: 1.5k in, 20 out, no price");
+    const log = try p.fakeLog();
+    try expect(contains(log, "\"/x\"") and !contains(log, "//x"));
+    for ([_][]const u8{ "/nope", "/help", "/model", "/cost" }) |c| try expect(!contains(log, c));
+    try t.send("/quit\r");
+    try std.testing.expectEqual(@as(u8, 0), try t.exit());
+    try restored(t);
+}
+
+test "R27, R28, R29: /resume, and a session that another cx uses" {
+    const p = try H.Project.init("{\"text\":\"First reply.\"}\n{\"text\":\"Second reply.\"}\n{\"text\":\"Third reply.\"}\n{\"text\":\"Fourth reply.\"}\n");
+    defer p.deinit();
+    const t = try open(p, &.{});
+    defer t.deinit();
+    try t.send("/resume\r");
+    try t.see("no other session");
+    try t.send("first\r");
+    try t.see("First reply.");
+    try idle(t);
+    try t.send("/clear\r");
+    try t.see("new session");
+    try t.send("second\r");
+    try t.see("Second reply.");
+    try idle(t);
+    {
+        // Holds the second session: -c takes the one used last, once this one lets it go.
+        try t.send("/resume\r");
+        try t.see("❯ first");
+        try t.send("\r");
+        try t.gone("❯ first");
+        try t.count("First reply.", 2);
+        const other = try open(p, &.{"-c"});
+        defer other.deinit();
+        try other.see("Second reply.");
+        try t.send("/resume\r");
+        try t.see("❯ second");
+        try t.send("\r");
+        try t.see("in use");
+        try quit(other);
+    }
+    // The first one is still open, with its history.
+    try t.send("more\r");
+    try t.see("Third reply.");
+    var lines = std.mem.splitBackwardsScalar(u8, std.mem.trim(u8, try p.fakeLog(), "\n"), '\n');
+    const last = lines.next().?;
+    for ([_][]const u8{ "first", "First reply.", "more" }) |x| try expect(contains(last, x));
+    try expect(!contains(last, "Second reply."));
+    try quit(t);
+}
+
+test "R27: a message sent right behind /resume starts a turn, not a choice of sessions" {
+    const p = try H.Project.init("{\"text\":\"Old.\"}\n{\"text\":\"One.\"}\n{\"sleep_ms\":1500,\"text\":\"Two.\"}\n{\"text\":\"Three.\"}\n");
+    defer p.deinit();
+    try std.testing.expectEqual(@as(u8, 0), (try p.run(&.{ "ask", "old" }, null)).code);
+    const t = try open(p, &.{});
+    defer t.deinit();
+    try t.send("first\r");
+    try t.see("One.");
+    try idle(t);
+    try t.send("/resume\rhi\r");
+    try t.see("> hi");
+    try t.see("not while a turn runs");
+    try t.send("\r"); // would choose, if there were a list
+    try t.see("Two.");
+    try idle(t);
+    try t.send("more\r");
+    try t.see("Three.");
+    var lines = std.mem.splitBackwardsScalar(u8, std.mem.trim(u8, try p.fakeLog(), "\n"), '\n');
+    try expect(contains(lines.next().?, "first"));
+    try quit(t);
+}
+
+test "R29: without a model the prompt is kept until /model names one" {
+    const p = try H.Project.init("{\"text\":\"Finished.\"}\n");
+    defer p.deinit();
+    try p.env.put("CX_CONFIG_CONTENT", "{}");
+    const t = try Term.start(p, &.{});
+    defer t.deinit();
+    try t.see("no model");
+    try t.send("hello\r");
+    try t.see("/model");
+    try t.see("> hello");
+    try t.send("\x15/model fake/m\r");
+    try t.see(ready);
+    try t.send("hello\r");
+    try t.see("Finished.");
+    try quit(t);
+}
+
+test "R26: @ offers project files and Tab inserts one" {
+    const p = try H.Project.init("{\"text\":\"Finished.\"}\n");
+    defer p.deinit();
+    try p.writeFile("src/main.zig", "");
+    try p.writeFile("out/main.o", "");
+    try p.writeFile(".gitignore", "out/\n");
+    const t = try open(p, &.{});
+    defer t.deinit();
+    try t.send("look at @mai");
+    try t.see("❯ src/main.zig");
+    try t.count("main.o", 0);
+    try t.send("\t");
+    try t.gone("❯ ");
+    try t.send("\r");
+    try t.see("Finished.");
+    try expect(contains(try p.fakeLog(), "src/main.zig"));
+    try quit(t);
+}
+
+test "R26: typing, turns and quitting do not wait for the list of files" {
+    const p = try H.Project.init("{\"text\":\"Finished.\"}\n");
+    defer p.deinit();
+    try p.writeFile("main.zig", ""); // with a list of files, Enter would choose it
+    // Opening it blocks until somebody writes, which nobody does.
+    try std.testing.expectEqual(@as(u8, 0), (try p.runRaw(&.{ "mkfifo", ".gitignore" })).code);
+    const t = try open(p, &.{});
+    defer t.deinit();
+    try t.send("see @ma");
+    try t.see("> see @ma");
+    try t.send("\r");
+    try t.see("Finished.");
+    const before = term.nowMs();
+    try quit(t);
+    try expect(term.nowMs() - before < 2000);
+}
```

- [ ] **Step 6: Run everything, then commit**

Run: `zig build && task test:e2e && task ci`
Expected: PASS

```bash
git add src tests && git commit -m "feat(ui): commands, model and session pickers, project files for @"
```

### Task 14: Composer and start-up scenarios, user documentation

**Implements:** R24, R25, R29 (end to end), R31

**Files:**
- Create: `docs/ui.md`
- Modify: `README.md`, `Taskfile.yml`
- Test: `tests/e2e/ui.zig`

**Interfaces:**
- Consumes: the finished UI (Tasks 11 to 13).
- Produces: nothing that other code uses.

- [ ] **Step 1: Add the last scenarios**

```diff
diff --git a/tests/e2e/ui.zig b/tests/e2e/ui.zig
index 871038c..f7fdd2c 100644
--- a/tests/e2e/ui.zig
+++ b/tests/e2e/ui.zig
@@ -657,2 +657,46 @@ test "R26: typing, turns and quitting do not wait for the list of files" {
     try expect(term.nowMs() - before < 2000);
 }
+
+test "R24, R25: lines, pastes and earlier prompts in the composer" {
+    const p = try H.Project.init("{\"text\":\"One.\"}\n{\"text\":\"Two.\"}\n");
+    defer p.deinit();
+    const t = try open(p, &.{});
+    defer t.deinit();
+    try t.send("first\x1b\rsecond");
+    try t.see("> first\n  second\n");
+    try t.send("\r");
+    try t.see("One.");
+    try idle(t);
+    try t.send("\x1b[200~a\ny\n\x1b[201~");
+    try t.see("> a\n  y\n");
+    try settle();
+    const before = try p.fakeLog();
+    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, std.mem.trim(u8, before, "\n"), "\n") + 1);
+    try expect(contains(before, "\"first\\nsecond\""));
+    try t.send("\x03");
+    try t.gone("> a");
+    try t.send("\x1b[A");
+    try t.see("> first\n  second\n");
+    try t.send("!\r");
+    try t.see("Two.");
+    try expect(contains(try p.fakeLog(), "\"first\\nsecond!\""));
+    try quit(t);
+}
+
+test "R29: an unknown session ends cx, a missing key does not" {
+    const p = try H.Project.init("");
+    defer p.deinit();
+    {
+        const t = try Term.start(p, &.{ "-r", "nope" });
+        defer t.deinit();
+        try std.testing.expectEqual(@as(u8, 1), try t.exit());
+        try restored(t);
+        try t.see("cx: ");
+    }
+    const t = try Term.start(p, &.{ "--model", "anthropic/claude-sonnet-5-5" });
+    defer t.deinit();
+    try t.see("anthropic/claude-sonnet-5-5 · ask");
+    try t.send("go\r");
+    try t.see("ANTHROPIC_API_KEY, run `cx auth login");
+    try quit(t);
+}
```

- [ ] **Step 2: Run them**

Run: `zig build && task test:e2e`
Expected: PASS. They describe what Tasks 8 and 11 built, so a failure is a bug there: fix it there, not in the scenario.

- [ ] **Step 3: Write `docs/ui.md`**

```markdown
# The interactive UI

`cx` in a terminal opens it. It needs a model: set `model` in `~/.cx/config.jsonc`, start with `--model provider/model`, or choose one with `/model`. `cx -c` continues the newest session of the project and `cx -r <id>` a given one.

cx does not take over the screen. Finished replies and tool results are ordinary terminal output, so scrolling, searching and copying work as always. Only the last lines change: what the model does now, the text you type, and a footer with the model, the permission mode, how full the context is, the tokens, and the estimated cost.

Without a terminal, or with `TERM=dumb`, `cx` prints its help. Use `cx ask` in scripts.

## Keys

| Key | What it does |
|---|---|
| Enter | sends the message. While a turn runs, the message waits for its end. |
| Alt-Enter, Ctrl-J, Shift-Enter | starts a new line. Not every terminal reports Shift-Enter. |
| `@` | completes the names of project files. Tab or Enter chooses, Esc closes the list. |
| Up, Down | at the first and last line, earlier messages of this session |
| Ctrl-A, Ctrl-E, Ctrl-W, Ctrl-U, Ctrl-K | start of line, end of line, delete a word, delete to the start, delete to the end |
| Esc | stops the turn. A waiting message comes back into the composer. |
| Ctrl-C | stops the turn; without one, it clears the text; twice with no text, it quits |
| Ctrl-D | quits when the composer is empty |
| Ctrl-O | prints the whole output of the last tool, up to 8 MiB |

## Commands

| Command | What it does |
|---|---|
| `/model` | a list of models; `/model provider/model` takes any model, also one that is not in the list |
| `/clear` | starts a new session, and stops background jobs |
| `/resume` | a list of the project's other sessions |
| `/cost` | tokens and estimated cost per model |
| `/help` | commands and keys |
| `/quit` | quits |

To send a message that starts with `/`, type `//`.

Costs are estimates from list prices that are part of cx. Models without a price, and subscriptions, show tokens only.

## Permission prompts

Before a tool changes something, cx shows what it would do: the diff of an edit, or the whole command. `y` allows it once, `n` denies it, Esc stops the turn. When it does not fit on the screen, cx says how many lines are missing, and Ctrl-O prints all of them.

A key answers only when the prompt has been on the screen for 300 ms. What you type before that goes into the composer, and a paste never answers a prompt. Control characters in commands and file names are shown as text, for example `\x1b`.

`NO_COLOR=1` turns colours off.
```

- [ ] **Step 4: Name the UI in the README, and let `task run` open it**

````diff
diff --git a/README.md b/README.md
index 48be883..25181bf 100644
--- a/README.md
+++ b/README.md
@@ -4,5 +4,5 @@
 > **cx is in active development and is not ready for use yet.** Features are missing, some providers have not been tested against the real service, and commands, config and session files can change without notice. There are no releases.
 
-cx is a lightweight, zero-dependency agentic coding harness written in Zig 0.17.1. It runs headless turns against configured model providers from the command line, with sessions, permission prompts, and credentials kept local under `~/.cx/`. It sends no telemetry.
+cx is a lightweight, zero-dependency agentic coding harness written in Zig 0.17.1. It works in your terminal, interactively or one headless turn at a time, with the model providers you configure, and with sessions, permission prompts, and credentials kept local under `~/.cx/`. It sends no telemetry.
 
 ## Quick start
@@ -37,5 +37,11 @@ cx auth list
 `cx auth login google-cloud` needs `CX_GOOGLE_CLOUD_CLIENT_ID` and `CX_GOOGLE_CLOUD_CLIENT_SECRET`. Google Cloud also works without it: cx falls back to the Application Default Credentials file from `gcloud auth application-default login`, then to `gcloud auth print-access-token`.
 
-Run a turn:
+Open the interactive UI in your project ([docs/ui.md](docs/ui.md) has its keys and commands):
+
+```sh
+cx --model anthropic/claude-sonnet-5-5
+```
+
+Or run one turn without it:
 
 ```sh
@@ -62,5 +68,5 @@ git diff | cx ask --model anthropic/claude-haiku-5-5 "review this diff"
 ```
 
-Without `--yes`, a tool call that needs permission is denied, because nobody can answer the prompt. Exit codes: `0` done, `2` a tool was denied for want of `--yes`, `1` anything else.
+Without `--yes`, `cx ask` denies a tool call that needs permission, because nobody can answer the prompt. Exit codes: `0` done, `2` a tool was denied for want of `--yes`, `1` anything else.
 
 Set a default model in `~/.cx/config.jsonc` (`{"model": "anthropic/claude-sonnet-5-5"}`) to drop `--model`. Project config goes in `cx.jsonc` or `.cx/config.jsonc`. It cannot set credentials, provider endpoints or Google Cloud projects, or `full-access` mode.
diff --git a/Taskfile.yml b/Taskfile.yml
index 226aaf8..fa80bbc 100644
--- a/Taskfile.yml
+++ b/Taskfile.yml
@@ -9,8 +9,8 @@ tasks:
     cmds: [zig build -Doptimize=ReleaseSmall]
   run:
-    desc: "Run cx: task run -- <args>"
+    desc: "Run cx: task run [-- <args>]"
     cmds:
-      - '{{if not .CLI_ARGS}}echo "usage: task run -- <cx args>" >&2; exit 2{{end}}'
-      - zig build run -- {{.CLI_ARGS}}
+      - zig build
+      - zig-out/bin/cx {{.CLI_ARGS}}
   test:
     desc: Unit tests
````

- [ ] **Step 5: Run everything**

Run: `task ci`
Expected: PASS. `task bench` warns that the binary grew by about 160 KB since the baseline (1.2 MB in all, of 5 MiB): that is this milestone. Leave `scripts/size-baseline.txt` as it is unless the owner asks for a new baseline.

- [ ] **Step 6: Look at it, in a terminal, against the fake provider**

```bash
dir=$(mktemp -d) && mkdir "$dir/repo" && cd "$dir/repo" && git init -q
printf '%s\n' '{"text":"# Hello\n\nI will make **a file**.","tool_calls":[{"name":"write","args":{"path":"a.txt","content":"one\ntwo\n"}}]}' '{"text":"Done: `a.txt` has two lines."}' > "$dir/script"
CX_HOME="$dir/home" CX_NO_KEYCHAIN=1 CX_FAKE_SCRIPT="$dir/script" CX_FAKE_STATE="$dir/state" CX_CONFIG_CONTENT='{"model":"fake/m"}' "$OLDPWD/zig-out/bin/cx"
```

`$OLDPWD` is the repository if you start there. Expected: after `hi` and Enter the reply, then the prompt with the new file; `y` writes it; the window's scrollback has everything once.

- [ ] **Step 7: Commit**

```bash
git add docs/ui.md README.md Taskfile.yml tests && git commit -m "docs: the interactive UI; test(e2e): composer and start-up"
```
