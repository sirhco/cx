# cx Live Area and Tool Summaries Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use orchestration:sdd (recommended), orchestration:sdd-slim (mechanical low-risk work), or orchestration:exec-plan (separate session) to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A running turn in the terminal UI shows one status row with the turn's time and tokens and its running tools with their full argument. Each built-in tool's card carries a short count (`+42 −7`, `120 lines`, `exit 0`). A turn that ran tools ends with one `done in …` line.

**Architecture:**
1. The line diff moves from `src/ui/diff.zig` to `src/shared/line_diff.zig`; the UI re-exports it.
2. A tool may return `tools.Shown{ summary, change }` beside its text. It travels from `tools.Output` through the registry, the agent loop's slot, `Surface.onToolFinish` (new parameter) and `LockedSurface` to the bridge, which copies it into `cards.Finished`. `chat.ToolResult` does not change, so nothing reaches the session log or the provider.
3. The built-in tools fill in `Shown` from counts they have; `edit`, `write` and `apply_patch` count lines with `line_diff.compare`.
4. `cards.card` shows the summary on the first line.
5. A new `src/ui/turn_stats.zig` keeps the turn's totals and builds the status row, the running-tool rows and the end-of-turn line; `App` calls it.

**Tech Stack:** Zig 0.17.1 std only, go-task v3, the repository's `TestUi`, the e2e harness and the fake provider.

**Spec:** `docs/orchestration/specs/2026-12-21-cx-live-area-design.md` (R1–R9).

**Base:** branch `live-area` from `main` at the commit that adds this plan. Before Task 1, run `task ci` in the working tree (expected: exit 0).

## Global Constraints

- Zig `0.17.1` only; no dependencies (`build.zig.zon` `.dependencies = .{}`).
- No source file over 1,500 lines (`scripts/check-file-size.sh`). Files near the cap that this plan touches: `src/ui/app.zig` 1,339; `src/tools/patch.zig` 1,256; `tests/e2e/ui.zig` 1,112; `src/ui/cards.zig` 1,081; `src/ui/bridge.zig` 1,060. New UI state and rows go in `src/ui/turn_stats.zig`; new tool helpers in `src/tools/summary.zig`.
- Cross-module imports only through front doors (`scripts/check-boundaries.sh`): `src/tools` reaches the diff through `src/shared/shared.zig`; `src/ui` and `src/agent` reach `Shown` through `src/tools/tools.zig`.
- No network or blocking disk I/O added; `cx --help`/`--version` start time unchanged (≤ 5 ms median).
- Every buffer and list has a hard cap: a summary is at most 64 bytes; a `Change` names at most 64 paths; the turn's path map holds at most 4,096 paths.
- A summary is written by cx from numbers and fixed words only: never text from a file, command output, a URL, or the model. It is never sent to the model and never written to the session log. `chat.ToolResult` gets no new field.
- A `std.Io` `error.Canceled` is never swallowed. No `else` prong on an exhaustive switch over an error set.
- Tests never touch the real Keychain, `~/.cx`, real providers or the network; they use the fake provider, a temp `CX_HOME` and `CX_NO_KEYCHAIN=1`.
- Test names carry `LA R<n>` (for example `test "LA R2: edit's summary counts added and removed lines"`).
- Commit messages end with the line `Claude-Session: https://claude.ai/code/session_013kg9L3isTJdk8x68gw6yuv`.
- `task ci` exits 0 before every commit.

## Spec Coverage

| Requirement | Task(s) |
|---|---|
| R1: a tool's summary and change reach the UI, never the provider or the session log | Task 1 |
| R2: the built-in tools' summaries | Task 2 (edit, write, apply_patch), Task 3 (read, read_tool_result, grep, glob, shell, web_fetch) |
| R3: the summary on a card's first line, cut after the argument | Task 4 |
| R4: the turn status row | Task 5 |
| R5: running-tool rows, up to 2 rows each | Task 5 |
| R6: small regions: 1 row each and `+ n more running` | Task 5 |
| R7: the end-of-turn line | Task 6 |
| R8: the turn's counts | Task 6 |
| R9: `docs/ui.md` | Task 6 |

---

### Task 1: A tool's `Shown` travels beside its result to the card

**Implements:** R1

**Files:**
- Move: `src/ui/diff.zig` → `src/shared/line_diff.zig` (`git mv`, content unchanged)
- Create: `src/ui/diff.zig` — a re-export of `shared.line_diff`, so `cards.zig` compiles unchanged
- Create: `src/tools/summary.zig` — `lines`, `plural`, `addedRemoved`, `size`, `cut`, and their tests
- Create: `src/ui/shown_test.zig` — `Rig` (a fake-provider turn through `LockedSurface` into a `Bridge`) and the LA R1 end-to-end test
- Modify: `src/shared/shared.zig` — the exports and the `test { … }` block
- Modify: `src/tools/tool.zig` — new `Change`, `Shown`, `max_summary_bytes`, `max_change_paths` before `pub const Output`; `Output` gains `shown`
- Modify: `src/tools/tools.zig` — exports after `pub const Output = tool.Output;` and the `test { … }` block
- Modify: `src/tools/registry.zig` — `Registry.execute` (about lines 39–79) becomes `execute` + `executeShown` + `executeInto`; new top-level `Executed`; a new LA R1 test at the end
- Modify: `src/agent/surface.zig` — `Surface.onToolFinishFn` (about line 56) and `Surface.onToolFinish` (about line 103)
- Modify: `src/agent/loop.zig` — `Slot` (about line 379), `settle` (about line 545), `runOne` (about line 632), `fixedResults` (about line 678)
- Modify: `src/agent/loop_test.zig` — the two `Seen.finish` test callbacks (about lines 693 and 727)
- Modify: `src/agent/gate.zig` — `S.finish` in the test "R8: without memory for the decision …" (about line 702)
- Modify: `src/subagent/child_surface.zig` — `ChildSurface.onToolFinish` (about line 151), `LockedSurface.onToolFinish` (about line 306), and the call in the test "M3b R24: a child's text is not shown …" (about line 401)
- Modify: `src/acp/surface.zig` — `TurnSurface.onToolFinish` (about line 204) and the nine `onToolFinish(` calls in its tests
- Modify: `src/ui/cards.zig` — `Finished` (about line 230)
- Modify: `src/ui/bridge.zig` — the imports, `Bridge.onToolFinish` and `Bridge.toolEnd` (about lines 233–268), a new `dupeChange` after `dupeCut` (about line 541), and the five `onToolFinish(` calls in its tests
- Modify: `src/ui/ui.zig` — the `test { … }` block
- Unchanged on purpose: `cx ask` (`src/cli/ask_cmd.zig` builds its `agent.Surface` without `onToolFinishFn`) and `src/workflow/report.zig` (no `onToolFinishFn` either): they ignore `Shown` without an edit.
- Test: `src/tools/summary.zig`, `src/tools/registry.zig`, `src/ui/shown_test.zig`; the moved R19 tests in `src/shared/line_diff.zig`, unchanged

**Interfaces:**
- Consumes:
  - `pub fn compare(arena: std.mem.Allocator, old: []const u8, new: []const u8, budget: *Budget) !Walk`, `pub const Budget = struct { left: u64 = 1 << 26 }`, `pub const Line = struct { kind: enum { same, removed, added, gap }, number: usize = 0, text: []const u8 = "", open_end: bool = false }`, `pub const Walk` with `pub fn next(w: *Walk) ?Line`, `pub fn lines(arena, old, new) ![]const Line`, `pub const context_lines = 2` (all in `src/ui/diff.zig` today);
  - `pub fn execute(self: *const Registry, ctx: *Context, call: chat.ToolCall) chat.ToolResult` (`src/tools/registry.zig`);
  - `onToolFinishFn: ?*const fn (*anyopaque, call: chat.ToolCall, result: chat.ToolResult, elapsed_ms: u64) void = null` and `pub fn onToolFinish(self: Surface, call: chat.ToolCall, result: chat.ToolResult, elapsed_ms: u64) void` (`src/agent/surface.zig`);
  - `pub const LockedSurface = struct { shared: *Shared, io: std.Io, pub fn surface(l: *LockedSurface) agent.Surface }`, `pub const Shared = struct { parent: agent.Surface, parent_session: *session.Session, … }` (`subagent.child_surface`);
  - `pub fn init(gpa: std.mem.Allocator, io: std.Io, wake: Wake, cancel: *std.atomic.Value(bool)) Bridge`, `pub fn surface(b: *Bridge) agent.Surface`, `pub fn drain(b: *Bridge, out: *std.ArrayList(Item)) !?Outcome`, `pub fn answer(b: *Bridge, seq: u64, a: Answer) !bool`, `pub const ToolEnd = struct { id, card: cards.Finished, handle }` (`src/ui/bridge.zig`);
  - `pub fn oneLine(arena: std.mem.Allocator, text: []const u8) ![]const u8` (`src/ui/picker.zig`);
  - `chat.ToolResult = struct { call_id, name, content, status: ToolStatus = .ok }` (`src/shared/chat.zig`), `pub fn logBytes(self: *Session, gpa: std.mem.Allocator) ![]u8` (`session.Session`).
- Produces (Tasks 2–6 rely on these names):
  - `shared.line_diff` (the moved file; same declarations as `src/ui/diff.zig` had);
  - `tools.Change = struct { added: u32 = 0, removed: u32 = 0, paths: []const []const u8 = &.{} }`, `tools.Shown = struct { summary: []const u8 = "", change: ?Change = null }`, `tools.max_summary_bytes = 64`, `tools.max_change_paths = 64`; `tools.Output.shown: Shown = .{}`;
  - `tools.Executed = struct { result: chat.ToolResult, shown: tools.Shown = .{} }` and `Registry.executeShown(self: *const Registry, ctx: *Context, call: chat.ToolCall) Executed` (the `Shown` of an `ok` call only; `execute` keeps its signature and result);
  - `Surface.onToolFinishFn: ?*const fn (*anyopaque, call: chat.ToolCall, result: chat.ToolResult, elapsed_ms: u64, shown: tools.Shown) void` and `Surface.onToolFinish(self, call, result, elapsed_ms: u64, shown: tools.Shown) void`;
  - `tools.summary.lines(arena, n: usize) error{OutOfMemory}![]const u8`, `tools.summary.plural(arena, n: usize, comptime one: []const u8, comptime many: []const u8) error{OutOfMemory}![]const u8`, `tools.summary.addedRemoved(arena, added: u32, removed: u32) error{OutOfMemory}![]const u8`, `tools.summary.size(arena, bytes: u64) error{OutOfMemory}![]const u8`, `tools.summary.cut(s: []const u8) []const u8`;
  - `cards.Finished.summary: []const u8 = ""` and `cards.Finished.change: ?tools.Change = null`, set by the bridge's `toolEnd` (summary cut to 64 bytes at a UTF-8 boundary, then `picker.oneLine`; at most 64 paths, each copied into the item's arena). The card's rendering does not change in this task.

- [ ] **Step 1: Write the failing tests**

Create `src/tools/summary.zig` with only its header, imports and tests:

```zig
//! LA R1, R2: the short counts a tool's card shows (`+42 −7`, `120 lines`, `exit 0`). Every
//! summary is made here from numbers and fixed words, never from a file, a command's output, a
//! URL or the model's text. It goes to the terminal only: never to the model, never to the
//! session log.
const std = @import("std");
const tool = @import("tool.zig");

const T = std.testing;

test "LA R2: the summary helpers write counts, plurals and sizes" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try T.expectEqualStrings("1 line", try lines(a, 1));
    try T.expectEqualStrings("0 lines", try lines(a, 0));
    try T.expectEqualStrings("120 lines", try lines(a, 120));
    try T.expectEqualStrings("1 file", try plural(a, 1, "file", "files"));
    try T.expectEqualStrings("3 files", try plural(a, 3, "file", "files"));
    try T.expectEqualStrings("+42 \u{2212}7", try addedRemoved(a, 42, 7));
    try T.expectEqualStrings("+0 \u{2212}0", try addedRemoved(a, 0, 0));
    for ([_]struct { u64, []const u8 }{
        .{ 0, "0 B" },          .{ 950, "950 B" },        .{ 999, "999 B" },
        .{ 1000, "1 KB" },      .{ 34_500, "34 KB" },     .{ 999_999, "999 KB" },
        .{ 1_000_000, "1.0 MB" }, .{ 1_234_567, "1.2 MB" }, .{ 10_500_000, "10.5 MB" },
    }) |c| try T.expectEqualStrings(c[1], try size(a, c[0]));
}

test "LA R1: a summary is cut to 64 bytes, never inside a character" {
    // 3 bytes, then 30 three-byte characters: 93 bytes.
    const long = "+1 " ++ "\u{2212}" ** 30;
    const c = cut(long);
    try T.expect(std.unicode.utf8ValidateSlice(c));
    // 3 + 20 × 3; one more character would make 66.
    try T.expectEqual(@as(usize, 63), c.len);
    try T.expectEqualStrings("short", cut("short"));
    try T.expectEqual(@as(usize, 64), cut("x" ** 70).len);
}
```

In `src/tools/registry.zig`, at the end of the file, add:

```zig
test "LA R1: executeShown gives an ok call's Shown beside its result, and nothing for another call" {
    const Probe = struct {
        fn ok(_: *Context, _: std.json.Value) anyerror!Output {
            return .{ .text = "done", .shown = .{ .summary = "2 lines", .change = .{ .added = 1, .paths = &.{"a.zig"} } } };
        }
        fn failed(_: *Context, _: std.json.Value) anyerror!Output {
            return .{ .text = "no", .status = .failed, .shown = .{ .summary = "2 lines" } };
        }
    };
    const t = try TestEnv.init(1024);
    defer t.deinit();
    const list = [_]Tool{
        .{ .name = "ok", .description = "", .schema_json = "{}", .effect = .read, .run = Probe.ok },
        .{ .name = "no", .description = "", .schema_json = "{}", .effect = .read, .run = Probe.failed },
        .{ .name = "boom", .description = "", .schema_json = "{}", .effect = .read, .run = failingTool },
    };
    const reg = Registry.init(&list);
    const e = reg.executeShown(&t.ctx, .{ .id = "1", .name = "ok", .args_json = "{}" });
    try std.testing.expectEqual(chat.ToolStatus.ok, e.result.status);
    try std.testing.expectEqualStrings("done", e.result.content);
    try std.testing.expectEqualStrings("2 lines", e.shown.summary);
    try std.testing.expectEqual(@as(u32, 1), e.shown.change.?.added);
    try std.testing.expectEqualStrings("a.zig", e.shown.change.?.paths[0]);
    // `execute` gives the same result.
    try std.testing.expectEqualStrings("done", reg.execute(&t.ctx, .{ .id = "2", .name = "ok", .args_json = "{}" }).content);
    // A failed result, a tool error and an unknown tool: no summary, whatever the tool set.
    for ([_][]const u8{ "no", "boom", "missing" }) |name| {
        const x = reg.executeShown(&t.ctx, .{ .id = "3", .name = name, .args_json = "{}" });
        try std.testing.expectEqual(chat.ToolStatus.failed, x.result.status);
        try std.testing.expectEqualStrings("", x.shown.summary);
        try std.testing.expect(x.shown.change == null);
    }
}
```

Create `src/ui/shown_test.zig`:

```zig
//! LA R1, R2: what a tool shows reaches the terminal's card through the agent loop,
//! `LockedSurface` (as the terminal's turns report) and the bridge, and goes nowhere else: not
//! into the session log, not to the provider.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const agent = @import("../agent/agent.zig");
const auth = @import("../auth/auth.zig");
const config = @import("../config/config.zig");
const gateway = @import("../gateway/gateway.zig");
const permissions = @import("../permissions/permissions.zig");
const session = @import("../session/session.zig");
const subagent = @import("../subagent/subagent.zig");
const tools = @import("../tools/tools.zig");
const bridge = @import("bridge.zig");
const chat = shared.chat;

const T = std.testing;

/// A turn of the fake provider in a throwaway project (`repo/`, with `home/` as `CX_HOME`),
/// reporting through `LockedSurface` to a bridge. Heap-allocated: its fields point at each other.
const Rig = struct {
    arena: std.heap.ArenaAllocator,
    tmp: std.testing.TmpDir,
    root: []const u8,
    env: std.process.Environ.Map,
    cfg: config.Config,
    net: shared.net.Client,
    creds: auth.credentials.Credentials,
    gw: gateway.Gateway,
    store: session.Store,
    sess: *session.Session,
    state: tools.State,
    registry: tools.Registry,
    perms: permissions.State,
    history: std.ArrayList(chat.Message),
    gauge: chat.Gauge,
    cancel: std.atomic.Value(bool),
    b: bridge.Bridge,
    shared_: subagent.child_surface.Shared,
    locked: subagent.child_surface.LockedSurface,
    t: agent.Turn,
    got: std.ArrayList(bridge.Item),

    fn init(script: []const u8, list: []const tools.Tool) !*Rig {
        const gpa = T.allocator;
        const io = T.io;
        const r = try gpa.create(Rig);
        errdefer gpa.destroy(r);
        r.arena = .init(gpa);
        errdefer r.arena.deinit();
        const a = r.arena.allocator();
        r.tmp = T.tmpDir(.{});
        errdefer r.tmp.cleanup();
        try r.tmp.dir.createDirPath(io, "repo/.git");
        try r.tmp.dir.createDirPath(io, "home");
        try r.tmp.dir.writeFile(io, .{ .sub_path = "script.jsonl", .data = script });
        const base = try r.tmp.dir.realPathFileAlloc(io, ".", a);
        r.root = try std.fs.path.join(a, &.{ base, "repo" });
        const home = try std.fs.path.join(a, &.{ base, "home" });
        r.env = .init(a);
        try r.env.put("CX_HOME", home);
        try r.env.put("CX_NO_KEYCHAIN", "1");
        try r.env.put("PATH", "/usr/bin:/bin");
        try r.env.put("CX_FAKE_SCRIPT", try std.fs.path.join(a, &.{ base, "script.jsonl" }));
        try r.env.put("CX_FAKE_LOG", try std.fs.path.join(a, &.{ base, "fake.log" }));
        r.cfg = .{ .model = "fake/m" };
        r.net = try shared.net.Client.init(gpa, io, &r.env);
        r.creds = auth.credentials.Credentials.init(gpa, io, &r.env, home, &r.cfg, &r.net);
        r.gw = gateway.Gateway.init(gpa, io, &r.env, &r.cfg, &r.net, &r.creds);
        r.store = session.Store.init(gpa, io, home);
        r.sess = try r.store.create(r.root, "fake/m");
        r.state = tools.State.init(gpa);
        r.registry = tools.Registry.init(list);
        r.perms = .init(gpa, io, .{ .home = home, .places = try tools.targets.places(a, io, &r.env, r.root) });
        r.history = .empty;
        r.gauge = .{};
        r.cancel = .init(false);
        r.got = .empty;
        r.b = .init(gpa, io, .{ .ctx = r, .f = noWake }, &r.cancel);
        r.shared_ = .{ .parent = r.b.surface(), .parent_session = r.sess };
        r.locked = .{ .shared = &r.shared_, .io = io };
        r.t = .{
            .gpa = gpa,
            .io = io,
            .env = &r.env,
            .cfg = &r.cfg,
            .gw = &r.gw,
            .registry = &r.registry,
            .session = r.sess,
            .history = &r.history,
            .history_arena = a,
            .surface = r.locked.surface(),
            .cancel = &r.cancel,
            .model_ref = "fake/m",
            .root = r.root,
            .cwd = r.root,
            .yes = false,
            .tool_state = &r.state,
            .permissions = &r.perms,
            .net = &r.net,
            .gauge = &r.gauge,
        };
        return r;
    }

    fn deinit(r: *Rig) void {
        const io = T.io;
        for (r.got.items) |*i| i.deinit();
        r.got.deinit(T.allocator);
        r.b.deinit();
        r.perms.deinit();
        r.state.deinit(io);
        r.sess.close();
        r.gw.deinit();
        r.creds.deinit();
        r.net.deinit();
        r.tmp.cleanup();
        r.arena.deinit();
        T.allocator.destroy(r);
    }

    fn noWake(_: *anyopaque) void {}

    /// Runs the turn, allowing the first `asks` permission requests, and drains the bridge.
    fn run(r: *Rig, asks: usize) !agent.TurnResult.Status {
        const io = T.io;
        var fut = try io.concurrent(agent.runTurn, .{ &r.t, "go" });
        defer _ = fut.cancel(io) catch {};
        for (0..asks) |_| {
            const seq = asked: for (0..2000) |_| {
                _ = try r.b.drain(&r.got);
                for (r.got.items) |*i| if (i.what == .permission) {
                    const seq = i.what.permission.seq;
                    i.what = .thinking; // seen
                    break :asked seq;
                };
                try io.sleep(.fromMilliseconds(5), .awake);
            } else return error.NothingAsked;
            try T.expect(try r.b.answer(seq, .allow));
        }
        const status = (try fut.await(io)).status;
        _ = try r.b.drain(&r.got);
        return status;
    }

    /// The `tool_end` item of the call of `name`.
    fn toolEnd(r: *Rig, name: []const u8) !bridge.ToolEnd {
        for (r.got.items) |i| if (i.what == .tool_end and std.mem.eql(u8, i.what.tool_end.card.name, name)) return i.what.tool_end;
        return error.NoCard;
    }
};

const marker = "summary-marker";
const marked_path = "src/marked-path.zig";

fn shownTool(_: *tools.Context, _: std.json.Value) anyerror!tools.Output {
    return .{ .text = "ran", .shown = .{ .summary = marker, .change = .{ .added = 3, .removed = 1, .paths = &.{marked_path} } } };
}

test "LA R1: a tool's Shown reaches the card through the loop, LockedSurface and the bridge, and neither the session nor the provider" {
    const list = [_]tools.Tool{.{ .name = "probe", .description = "", .schema_json = "{}", .effect = .read, .run = shownTool }};
    const r = try Rig.init(
        \\{"tool_calls":[{"name":"probe","args":{}}]}
        \\{"text":"done"}
        \\
    , &list);
    defer r.deinit();
    try T.expectEqual(agent.TurnResult.Status.done, try r.run(0));

    const end = try r.toolEnd("probe");
    try T.expectEqual(chat.ToolStatus.ok, end.card.status);
    try T.expectEqualStrings(marker, end.card.summary);
    const change = end.card.change.?;
    try T.expectEqual(@as(u32, 3), change.added);
    try T.expectEqual(@as(u32, 1), change.removed);
    try T.expectEqual(@as(usize, 1), change.paths.len);
    try T.expectEqualStrings(marked_path, change.paths[0]);

    // The model got the tool's text, and only that.
    var results: usize = 0;
    for (r.history.items) |m| if (m.tool_result) |res| {
        try T.expectEqualStrings("ran", res.content);
        results += 1;
    };
    try T.expectEqual(@as(usize, 1), results);
    const log = try r.sess.logBytes(T.allocator);
    defer T.allocator.free(log);
    try T.expect(std.mem.indexOf(u8, log, "\"ran\"") != null);
    try T.expect(std.mem.indexOf(u8, log, marker) == null);
    try T.expect(std.mem.indexOf(u8, log, "marked-path") == null);
    const sent = try r.tmp.dir.readFileAlloc(T.io, "fake.log", r.arena.allocator(), .limited(1 << 20));
    try T.expect(sent.len > 0);
    try T.expect(std.mem.indexOf(u8, sent, marker) == null);
    try T.expect(std.mem.indexOf(u8, sent, "marked-path") == null);

    // `chat.ToolResult`, which the session writes by reflection, has no new field.
    const fields = std.meta.fields(chat.ToolResult);
    try T.expectEqual(@as(usize, 4), fields.len);
    inline for (fields, [_][]const u8{ "call_id", "name", "content", "status" }) |f, want| try T.expectEqualStrings(want, f.name);
}
```

In `src/ui/ui.zig`, in the `test { … }` block, add `_ = @import("shown_test.zig");` after `_ = @import("bridge.zig");`.

- [ ] **Step 2: Run them to verify they fail**

Run: `zig build test -Dtest-filter="LA R1" --summary failures`
Expected: FAIL to compile, with errors such as `error: use of undeclared identifier 'cut'` in `src/tools/summary.zig`, `error: no field named 'shown' in struct 'tool.Output'` and `error: no field or member function named 'executeShown' in 'registry.Registry'`.

- [ ] **Step 3: Move the line diff to `shared`**

Run:

```bash
git mv src/ui/diff.zig src/shared/line_diff.zig
```

Create `src/ui/diff.zig`:

```zig
//! The line diff of the cards. It lives in `shared.line_diff` (LA R1), where the tools count
//! lines with it too, so that a card's diff and its summary agree.
const line_diff = @import("../shared/shared.zig").line_diff;

pub const context_lines = line_diff.context_lines;
pub const Line = line_diff.Line;
pub const Budget = line_diff.Budget;
pub const Walk = line_diff.Walk;
pub const lines = line_diff.lines;
pub const compare = line_diff.compare;
```

In `src/shared/shared.zig`, after `pub const model_ref = @import("model_ref.zig");` add:

```zig
/// Which lines changed between two texts: the cards' diff and the tools' counts (LA R1).
pub const line_diff = @import("line_diff.zig");
```

and in its `test { … }` block, after `_ = @import("model_ref.zig");`, add `_ = @import("line_diff.zig");`. (`src/ui/ui.zig` keeps `_ = @import("diff.zig");`.)

- [ ] **Step 4: Add `Shown`, `Change` and `Output.shown`; export them**

In `src/tools/tool.zig`, replace

```zig
pub const Output = struct {
    text: []const u8,
    status: chat.ToolStatus = .ok,
};
```

with

```zig
/// LA R1: what a finished call changed in files, for the terminal.
pub const Change = struct {
    added: u32 = 0,
    removed: u32 = 0,
    /// From the project's root when below it, else absolute; at most `max_change_paths` (the
    /// lines of more are counted in `added` and `removed`, their paths not named).
    paths: []const []const u8 = &.{},
};

/// LA R1: what the terminal shows of a call besides its result. It never reaches the model or
/// the session log: `chat.ToolResult` does not hold it.
pub const Shown = struct {
    /// Numbers and fixed words only (`summary.zig`), at most `max_summary_bytes`; "" for none.
    summary: []const u8 = "",
    change: ?Change = null,
};

pub const max_summary_bytes = 64;
pub const max_change_paths = 64;

pub const Output = struct {
    text: []const u8,
    status: chat.ToolStatus = .ok,
    /// LA R1: for the terminal only, in `Context.arena`. The registry drops it from a call that
    /// is not `ok`.
    shown: Shown = .{},
};
```

In `src/tools/tools.zig`, after `pub const Output = tool.Output;` add:

```zig
/// LA R1: what a tool gives the terminal beside its result, and the helpers that write it.
pub const Shown = tool.Shown;
pub const Change = tool.Change;
pub const max_summary_bytes = tool.max_summary_bytes;
pub const max_change_paths = tool.max_change_paths;
pub const summary = @import("summary.zig");
pub const Executed = registry.Executed;
```

and in its `test { … }` block, after `_ = @import("tool.zig");`, add `_ = @import("summary.zig");`.

- [ ] **Step 5: Write the summary helpers**

In `src/tools/summary.zig`, between `const tool = @import("tool.zig");` and `const T = std.testing;`, add:

```zig
/// `1 line`, `<n> lines`.
pub fn lines(arena: std.mem.Allocator, n: usize) error{OutOfMemory}![]const u8 {
    return plural(arena, n, "line", "lines");
}

/// `1 <one>`, else `<n> <many>`. The words are fixed at compile time.
pub fn plural(arena: std.mem.Allocator, n: usize, comptime one: []const u8, comptime many: []const u8) error{OutOfMemory}![]const u8 {
    if (n == 1) return "1 " ++ one;
    return std.fmt.allocPrint(arena, "{d} " ++ many, .{n});
}

/// `+<added> −<removed>`, the minus is U+2212.
pub fn addedRemoved(arena: std.mem.Allocator, added: u32, removed: u32) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(arena, "+{d} \u{2212}{d}", .{ added, removed });
}

/// `950 B`; whole kilobytes of 1000 bytes from 1000 B (`34 KB`); megabytes with one decimal
/// from 1,000,000 B (`1.2 MB`).
pub fn size(arena: std.mem.Allocator, bytes: u64) error{OutOfMemory}![]const u8 {
    if (bytes < 1000) return std.fmt.allocPrint(arena, "{d} B", .{bytes});
    if (bytes < 1_000_000) return std.fmt.allocPrint(arena, "{d} KB", .{bytes / 1000});
    const tenths = bytes / 100_000;
    return std.fmt.allocPrint(arena, "{d}.{d} MB", .{ tenths / 10, tenths % 10 });
}

/// `s` cut to at most `tool.max_summary_bytes`, never inside a UTF-8 sequence.
pub fn cut(s: []const u8) []const u8 {
    if (s.len <= tool.max_summary_bytes) return s;
    var n: usize = tool.max_summary_bytes;
    while (n > 0 and s[n] & 0xC0 == 0x80) n -= 1;
    return s[0..n];
}
```

- [ ] **Step 6: The registry gives the `Shown` beside the result**

In `src/tools/registry.zig`, after `const FetchJobs = tool_mod.FetchJobs;` add:

```zig
/// LA R1: a call's result, and what its tool gave the terminal alone.
pub const Executed = struct { result: chat.ToolResult, shown: tool_mod.Shown = .{} };
```

Replace the whole of `Registry.execute` (from `pub fn execute(self: *const Registry, ctx: *Context, call: chat.ToolCall) chat.ToolResult {` to its closing brace; keep its doc comment above it) with:

```zig
    pub fn execute(self: *const Registry, ctx: *Context, call: chat.ToolCall) chat.ToolResult {
        var shown: tool_mod.Shown = .{};
        return self.executeInto(ctx, call, &shown);
    }

    /// LA R1: `execute`, with the `Shown` of an `ok` call (in `ctx.arena`) beside the result. A
    /// call that is not `ok` has none, whatever its tool set. The `Shown` is not in the result,
    /// so neither the model nor the session gets it.
    pub fn executeShown(self: *const Registry, ctx: *Context, call: chat.ToolCall) Executed {
        var shown: tool_mod.Shown = .{};
        const result = self.executeInto(ctx, call, &shown);
        return .{ .result = result, .shown = shown };
    }

    fn executeInto(self: *const Registry, ctx: *Context, call: chat.ToolCall, shown: *tool_mod.Shown) chat.ToolResult {
        const tool = self.find(call.name) orelse {
            const name = tool_mod.sanitized(ctx.arena, call.name, max_name_in_message);
            return fail(ctx, call, std.fmt.allocPrint(ctx.arena, "unknown tool '{s}'", .{name}) catch "unknown tool");
        };
        if (call.args_json.len > max_args_bytes)
            return fail(ctx, call, std.fmt.allocPrint(ctx.arena, "invalid arguments: larger than {d} bytes", .{max_args_bytes}) catch "invalid arguments: too large");
        const args = std.json.parseFromSliceLeaky(std.json.Value, ctx.arena, call.args_json, .{}) catch
            return fail(ctx, call, "invalid arguments: not valid JSON");
        if (args != .object) return fail(ctx, call, "invalid arguments: expected a JSON object");
        ctx.arg_error = "";
        ctx.call_name = call.name;
        ctx.call_id = call.id;
        const was = ctx.io.swapCancelProtection(.unblocked);
        if (builtin.mode == .debug) faultForTest(ctx, call.name);
        const ran = tool.run(ctx, args);
        // Storing the output must not be what notices a cancel: it would hide it.
        _ = ctx.io.swapCancelProtection(.blocked);
        defer _ = ctx.io.swapCancelProtection(was);
        const out = ran catch |e| {
            if (e == error.Canceled or e == error.Cancelled) {
                if (e == error.Canceled) ctx.task_canceled = true;
                return .{ .call_id = call.id, .name = call.name, .content = cancelled_text, .status = .cancelled };
            }
            if (e == error.InvalidArguments) return fail(ctx, call, if (ctx.arg_error.len > 0) ctx.arg_error else "invalid arguments");
            if (e == error.PathDenied) {
                const r = fail(ctx, call, if (ctx.arg_error.len > 0) ctx.arg_error else "denied");
                return .{ .call_id = r.call_id, .name = r.name, .content = r.content, .status = .denied };
            }
            return fail(ctx, call, std.fmt.allocPrint(ctx.arena, "{s} failed: {t}", .{ call.name, e }) catch "tool failed");
        };
        const content = capOutput(ctx, out.text) catch |e| unstoredPreview(ctx, out.text, e);
        // LA R2: a failed, denied or cancelled call has no summary.
        if (out.status == .ok) shown.* = out.shown;
        return .{ .call_id = call.id, .name = call.name, .content = content, .status = out.status };
    }
```

- [ ] **Step 7: The surface and the loop carry it**

In `src/agent/surface.zig`, replace the `onToolFinishFn` field and its doc comment with:

```zig
    /// Optional. Called once for every call of a step as soon as it has its result, also when
    /// it did not run (`elapsed_ms` 0). Calls that run together report from their own tasks,
    /// so unlike the others this one must be thread-safe. `result` is valid during the call.
    /// `shown` (LA R1): what the tool gave the terminal besides its result, valid during the
    /// call; empty for a call that did not run or is not `ok`. It is for the user's eyes only.
    onToolFinishFn: ?*const fn (*anyopaque, call: chat.ToolCall, result: chat.ToolResult, elapsed_ms: u64, shown: tools.Shown) void = null,
```

and replace `Surface.onToolFinish` with:

```zig
    pub fn onToolFinish(self: Surface, call: chat.ToolCall, result: chat.ToolResult, elapsed_ms: u64, shown: tools.Shown) void {
        if (self.onToolFinishFn) |f| f(self.ctx, call, result, elapsed_ms, shown);
    }
```

In `src/agent/loop.zig`, in `Slot`, after `result: chat.ToolResult = undefined,` add:

```zig
    /// LA R1: what the tool gave the terminal, in `arena`; never in the history or the session.
    shown: tools.Shown = .{},
```

In `settle`, replace `t.surface.onToolFinish(call, slot.result, 0);` with `t.surface.onToolFinish(call, slot.result, 0, .{});`.

Replace `runOne` with:

```zig
/// Runs one call into `slot`. Never fails: the registry turns every error into a result.
fn runOne(t: *Turn, call: chat.ToolCall, slot: *Slot) void {
    var ctx = context(t, slot.arena.allocator());
    if (slot.judged) |*j| j.apply(&ctx);
    const start = nowMs(t.io);
    const ran = t.registry.executeShown(&ctx, call);
    slot.result = ran.result;
    slot.shown = ran.shown;
    // M3b R22: a prepared task that the registry refused before `run` gives back its ticket here.
    if (t.spawner) |s| if (std.mem.eql(u8, call.name, "task")) s.finished(call.id);
    // `ctx` points into them, the result does not.
    slot.freeFacts();
    if (ctx.task_canceled) t.cancel.store(true, .release);
    t.surface.onToolFinish(call, slot.result, @intCast(@max(0, nowMs(t.io) - start)), slot.shown);
}
```

In `fixedResults`, replace `t.surface.onToolFinish(c, r.*, 0);` with `t.surface.onToolFinish(c, r.*, 0, .{});`.

In `src/agent/loop_test.zig`, change both test callbacks:
- `fn finish(_: *anyopaque, call: chat.ToolCall, r: chat.ToolResult, _: u64) void {` (in the test with `"slow"`/`"fast"`) → `fn finish(_: *anyopaque, call: chat.ToolCall, r: chat.ToolResult, _: u64, _: tools.Shown) void {`
- `fn finish(_: *anyopaque, _: chat.ToolCall, r: chat.ToolResult, _: u64) void {` (in "R20: calls of a reply that was cut off report their end") → `fn finish(_: *anyopaque, _: chat.ToolCall, r: chat.ToolResult, _: u64, _: tools.Shown) void {`

In `src/agent/gate.zig`, in the test "R8: without memory for the decision the call does not run, and the model is told", change `fn finish(_: *anyopaque, call: chat.ToolCall, _: chat.ToolResult, _: u64) void {` → `fn finish(_: *anyopaque, call: chat.ToolCall, _: chat.ToolResult, _: u64, _: tools.Shown) void {`.

- [ ] **Step 8: `LockedSurface` forwards it; `ChildSurface` and `cx acp` ignore it**

In `src/subagent/child_surface.zig`:
- `ChildSurface.onToolFinish`: `fn onToolFinish(ctx: *anyopaque, call: chat.ToolCall, result: chat.ToolResult, _: u64) void {` → `fn onToolFinish(ctx: *anyopaque, call: chat.ToolCall, result: chat.ToolResult, _: u64, _: tools.Shown) void {` (a child's calls reach the UI as task-card lines, without summaries).
- Replace `LockedSurface.onToolFinish` with:

```zig
    fn onToolFinish(ctx: *anyopaque, call: chat.ToolCall, r: chat.ToolResult, elapsed_ms: u64, shown: tools.Shown) void {
        const l: *LockedSurface = @ptrCast(@alignCast(ctx));
        // LA R1: the terminal's turns report through here; `shown` goes on as it is.
        l.shared.parent.onToolFinish(call, r, elapsed_ms, shown);
    }
```

In `src/acp/surface.zig`, `TurnSurface.onToolFinish`: `fn onToolFinish(ctx: *anyopaque, call: chat.ToolCall, result: chat.ToolResult, _: u64) void {` → `fn onToolFinish(ctx: *anyopaque, call: chat.ToolCall, result: chat.ToolResult, _: u64, _: tools.Shown) void {` (the editor gets no summary: R1 changes nothing of `cx acp`).

- [ ] **Step 9: The card holds the summary and the change; the bridge sets them**

In `src/ui/cards.zig`, replace `Finished` with:

```zig
pub const Finished = struct {
    name: []const u8,
    /// From `mainArg`.
    arg: []const u8,
    status: chat.ToolStatus,
    elapsed_ms: u64,
    content: []const u8,
    /// Shown when the call is `ok`.
    changes: ?Changes = null,
    /// LA R1: the tool's summary: one printable line of at most `tools.max_summary_bytes`; ""
    /// for none.
    summary: []const u8 = "",
    /// LA R1: the files the call changed, with its added and removed lines; null for none.
    change: ?tools.Change = null,
};
```

In `src/ui/bridge.zig`, after `const task_cards = @import("task_cards.zig");` add `const picker = @import("picker.zig");`. Replace `Bridge.onToolFinish` and `Bridge.toolEnd` with:

```zig
    /// May run on several tasks at once. Out of memory, the card is missing; the result is safe.
    fn onToolFinish(ctx: *anyopaque, call: chat.ToolCall, r: chat.ToolResult, elapsed_ms: u64, shown: tools.Shown) void {
        const b = of(ctx);
        // Only calls that ask have changes, and those run alone. A later call may have the same
        // id, so they go with the first one that ends.
        const own = if (b.allowed) |x| std.mem.eql(u8, x.id, call.id) else false;
        defer if (own) b.forgetAllowed();
        var item = b.new();
        b.toolEnd(&item, call, r, elapsed_ms, shown) catch item.deinit();
    }

    fn toolEnd(b: *Bridge, item: *Item, call: chat.ToolCall, r: chat.ToolResult, elapsed_ms: u64, shown: tools.Shown) !void {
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
                // LA R1: one printable line of at most 64 bytes, and the paths, in the item.
                .summary = try picker.oneLine(a, tools.summary.cut(shown.summary)),
                .change = try dupeChange(a, shown.change),
            },
        } };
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
```

After `fn dupeCut(…)` add:

```zig
/// LA R1: `c` with at most `tools.max_change_paths` paths, each in `a`.
fn dupeChange(a: std.mem.Allocator, c: ?tools.Change) !?tools.Change {
    const x = c orelse return null;
    const paths = try a.alloc([]const u8, @min(x.paths.len, tools.max_change_paths));
    for (paths, x.paths[0..paths.len]) |*to, p| to.* = try a.dupe(u8, p);
    return .{ .added = x.added, .removed = x.removed, .paths = paths };
}
```

- [ ] **Step 10: Pass an empty `Shown` in the tests that call `Surface.onToolFinish`**

Every test call of the method ends in `}, <elapsed>)`. Run:

```bash
perl -pi -e 's/(onToolFinish\(.*\}, )(\d+)\)/$1$2, .{})/' src/ui/bridge.zig src/acp/surface.zig src/subagent/child_surface.zig
grep -n "onToolFinish(" src/ui/bridge.zig src/acp/surface.zig src/subagent/child_surface.zig | grep -v "fn onToolFinish" | grep -v "parent.onToolFinish(call, r, elapsed_ms, shown)" | grep -vc ", .{})"
```

Expected: the `grep -vc` prints `0`; the edited calls are the five in `bridge.zig` (`…, 7, .{});`, `…, 1, .{});`, the two `switch` prongs `…, 1, .{}),` and `…, 0, .{}),`, and `…, 1, .{});`), the nine in `acp/surface.zig` and the one in `child_surface.zig` (`…, 3, .{});`).

- [ ] **Step 11: Run the tests to verify they pass**

Run: `zig build test -Dtest-filter="LA R1" --summary failures`
Expected: PASS: "LA R1: a summary is cut to 64 bytes, never inside a character", "LA R1: executeShown gives an ok call's Shown beside its result, and nothing for another call", "LA R1: a tool's Shown reaches the card through the loop, LockedSurface and the bridge, and neither the session nor the provider".
Run: `zig build test -Dtest-filter="LA R2: the summary helpers" --summary failures`
Expected: PASS.
Run: `zig build test -Dtest-filter="R19" --summary failures`
Expected: PASS, the moved diff tests among them ("R19: changes with context and numbers", "R19: the changes turn the old text into the new one, with any budget", "R19: the work and the memory of a comparison are bounded").
Run: `zig build test -Dtest-filter="R14, R16" --summary failures` and `zig build test -Dtest-filter="M3b R2" --summary failures`
Expected: PASS (the bridge's card diff test, the LockedSurface and child-surface tests, unedited but for the `.{}` argument).
Run: `wc -l src/ui/bridge.zig src/agent/loop.zig src/tools/registry.zig src/ui/shown_test.zig`
Expected: each under 1,500 (`bridge.zig` about 1,075).

- [ ] **Step 12: Run `task ci` and commit**

Run: `timeout 2400 task ci`
Expected: exit 0 (`scripts/check-boundaries.sh` passes: `src/ui/diff.zig` and the tools reach the diff through `src/shared/shared.zig`; `src/ui/shown_test.zig` imports only front doors).

```bash
git add src/shared/line_diff.zig src/shared/shared.zig src/ui/diff.zig src/tools/summary.zig src/tools/tool.zig src/tools/tools.zig src/tools/registry.zig src/agent/surface.zig src/agent/loop.zig src/agent/loop_test.zig src/agent/gate.zig src/subagent/child_surface.zig src/acp/surface.zig src/ui/cards.zig src/ui/bridge.zig src/ui/shown_test.zig src/ui/ui.zig
git commit -m "feat(tools, agent, ui): a tool's Shown reaches the card beside its result, never the model or the session (LA R1)

The line diff moves to shared.line_diff; the UI re-exports it.

Claude-Session: https://claude.ai/code/session_013kg9L3isTJdk8x68gw6yuv"
```

---

### Task 2: `edit`, `write` and `apply_patch` count the lines they change

**Implements:** R2 (edit, write, apply_patch; the budget case)

**Files:**
- Create: `src/tools/summary_test.zig` — the LA R2 tests of the built-in tools (Task 3 adds to it)
- Modify: `src/tools/summary.zig` — new `File`, `How`, `ofChange`, `ofChangeWith`, `projectPath` and the private `changeOf`, `Counts`, `count`; the budget test
- Modify: `src/tools/file_tools.zig` — imports, `runWrite` (about line 318), `runEdit` (about line 387), new `replacedText` after `readAlloc` (about line 91)
- Modify: `src/tools/patch.zig` — imports, `runApplyPatch` (about line 669), new `max_replaced_bytes`, `changedFiles`, `changedFilesWith`, `removesLinkOnly` and `shownOf` after it; an LA R2 test at the end of its tests
- Modify: `src/tools/tools.zig` — the `test { … }` block
- Modify: `src/ui/shown_test.zig` — the LA R2 test of an edit that asked
- Test: `src/tools/summary_test.zig`, `src/tools/summary.zig`, `src/tools/patch.zig`, `src/ui/shown_test.zig`

**Interfaces:**
- Consumes:
  - From Task 1: `shared.line_diff.compare(arena: std.mem.Allocator, old: []const u8, new: []const u8, budget: *Budget) !Walk`, `Walk.next(w: *Walk) ?Line` (`Line.kind: enum { same, removed, added, gap }`), `line_diff.Budget = struct { left: u64 = 1 << 26 }` (a comparison that uses it up sets `left` to 0 and counts the rest as replaced); `tool.Shown`, `tool.Change`, `tool.max_change_paths`; `summary.addedRemoved`, `summary.plural`; `Registry.executeShown(...) Executed`; `Rig` in `src/ui/shown_test.zig` (`init(script, list) !*Rig`, `run(asks) !agent.TurnResult.Status`, `toolEnd(name) !bridge.ToolEnd`, fields `tmp`, `root`).
  - `pub const EditPlan = union(enum) { failed: Output, ok: struct { path: []const u8, abs: []const u8, old: []const u8, applied: edit_apply.Applied } }`; `pub const WritePlan = union(enum) { failed: Output, ok: struct { path: []const u8, abs: []const u8, content: []const u8, exists: bool } }`; `pub fn readAlloc(ctx: *Context, abs: []const u8, path: []const u8) ![]u8`; `pub fn append(ctx: *tool.Context, text: []const u8, files: []const tool.WrittenFile, gone: []const []const u8, patch: bool) tool.Output` (`diagnose.zig`).
  - `pub const Step = struct { op: Op, abs: []const u8, abs_dest: []const u8 = "", content: []const u8 = "", owned: bool = false, old: []const u8 = "", replaces: bool = false, read_len: usize = 0 }`, `fn opPath(op: Op) []const u8`, `pub fn plan(ctx: *Context, args: std.json.Value) !Plan` (`Plan = union(enum) { failed: Output, ok: []Step }`), `pub fn freeSteps(ctx: *Context, steps: []const Step) void`, `pub const max_plan_bytes = 64 << 20` (what one call holds: the plan counts `read_len + content.len` per step, and `read_len` is 0 for an Add, whose replaced file it does not read) (`patch.zig`).
  - `pub fn open(ctx: *Context, abs: []const u8, path: []const u8) !std.Io.File` (`file_tools.zig`); `pub fn readOpenAlloc(io: std.Io, file: File, gpa: std.mem.Allocator, limit: usize) ![]u8` (`shared.regular_file`; `error.StreamTooLong` past `limit`); `preview.ofStep` gives a Delete of a symlink `old = ""` (only the link goes).
  - `cards.Changes = struct { files: []const File, hidden: usize }`, `Changes.File = struct { title: []const u8, lines: []const diff.Line }` (`src/ui/cards.zig`); the preview's old/new texts for `edit` are the file and `applied.text` (`preview.ofEdit`).
- Produces:
  - `summary.File = struct { abs: []const u8, old: ?[]const u8, new: []const u8 }` (`old` null: not known, so the call's summary is `changed`), `summary.How = enum { edit, created, patch }`;
  - `summary.ofChange(ctx: *tool.Context, files: []const File, how: How) tool.Shown` and `summary.ofChangeWith(ctx, files, how, budget: *line_diff.Budget) tool.Shown`: `+<a> −<r>` (edit, and a write that replaced its file), `new, +<lines>` (a write that created it), `<n> files +<a> −<r>` / `1 file +<a> −<r>` (apply_patch, `n` = operations); over the budget, or when an old text is not known: summary `changed` and `change = .{ .paths = … }` with zero counts; out of memory: `.{}`;
  - `summary.projectPath(root: []const u8, abs: []const u8) []const u8`;
  - `file_tools.replacedText(ctx: *Context, abs: []const u8, path: []const u8, limit: usize) error{Canceled}!?[]const u8` (null when it cannot be read or is larger than `limit`);
  - `patch.max_replaced_bytes = max_plan_bytes` and `patch.changedFilesWith(ctx: *Context, steps: []const Step, limit: usize) error{Canceled}!?[]const summary.File`: the files an Add replaces are read only while their bytes together with the plan's stay within `limit`;
  - an `ok` `edit`, `write` and `apply_patch` call's `Output.shown`. Its `change.paths` are from the project's root (`f.txt`), one per changed file; an `apply_patch` move names its source path.

- [ ] **Step 1: Write the failing tests**

Create `src/tools/summary_test.zig`:

```zig
//! LA R2: the summaries of the built-in tools, through the registry as the agent loop calls them.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const tool = @import("tool.zig");
const registry = @import("registry.zig");
const file_tools = @import("file_tools.zig");
const chat = shared.chat;

const T = std.testing;
const TestEnv = registry.TestEnv;
const Registry = registry.Registry;

/// Runs one call and checks its status and summary; a call without a summary has no change either.
fn expectShown(t: *TestEnv, reg: *const Registry, name: []const u8, args: []const u8, status: chat.ToolStatus, want: []const u8) !void {
    const e = reg.executeShown(&t.ctx, .{ .id = "1", .name = name, .args_json = args });
    errdefer std.debug.print("{s} {s}: {t} \"{s}\"\n{s}\n", .{ name, args, e.result.status, e.shown.summary, e.result.content });
    try T.expectEqual(status, e.result.status);
    try T.expectEqualStrings(want, e.shown.summary);
    if (want.len == 0) try T.expect(e.shown.change == null);
}

fn read(t: *TestEnv, reg: *const Registry, path: []const u8) !void {
    const args = try std.json.Stringify.valueAlloc(t.ctx.arena, .{ .path = path }, .{});
    try T.expectEqual(chat.ToolStatus.ok, reg.execute(&t.ctx, .{ .id = "r", .name = "read", .args_json = args }).status);
}

test "LA R2: edit's summary counts added and removed lines" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    const reg = Registry.init(&file_tools.list);
    try t.writeProjectFile("f.txt", "a\nb\nc\nd\n");
    try read(t, &reg, "f.txt");
    const e = reg.executeShown(&t.ctx, .{ .id = "1", .name = "edit", .args_json = "{\"path\":\"f.txt\",\"old_string\":\"b\\nc\\n\",\"new_string\":\"B\\nC\\nD\\n\"}" });
    try T.expectEqual(chat.ToolStatus.ok, e.result.status);
    try T.expectEqualStrings("+3 \u{2212}2", e.shown.summary);
    const c = e.shown.change.?;
    try T.expectEqual(@as(u32, 3), c.added);
    try T.expectEqual(@as(u32, 2), c.removed);
    try T.expectEqual(@as(usize, 1), c.paths.len);
    try T.expectEqualStrings("f.txt", c.paths[0]);
    // An absolute path is named from the project's root too.
    const abs = try std.fs.path.join(t.ctx.arena, &.{ t.root, "f.txt" });
    const args = try std.json.Stringify.valueAlloc(t.ctx.arena, .{ .path = abs, .old_string = "D\n", .new_string = "" }, .{});
    const e2 = reg.executeShown(&t.ctx, .{ .id = "2", .name = "edit", .args_json = args });
    try T.expectEqualStrings("+0 \u{2212}1", e2.shown.summary);
    try T.expectEqualStrings("f.txt", e2.shown.change.?.paths[0]);
    try T.expectEqualStrings("a\nB\nC\nd\n", try t.readProjectFile("f.txt"));
}

test "LA R2: write says new for a file it creates, and counts the lines of one it replaces" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    const reg = Registry.init(&file_tools.list);
    const e = reg.executeShown(&t.ctx, .{ .id = "1", .name = "write", .args_json = "{\"path\":\"d/new.txt\",\"content\":\"a\\nb\\nc\"}" });
    try T.expectEqual(chat.ToolStatus.ok, e.result.status);
    try T.expectEqualStrings("new, +3", e.shown.summary);
    try T.expectEqual(@as(u32, 3), e.shown.change.?.added);
    try T.expectEqual(@as(u32, 0), e.shown.change.?.removed);
    try T.expectEqualStrings("d/new.txt", e.shown.change.?.paths[0]);
    // Its own write counts as a read.
    try expectShown(t, &reg, "write", "{\"path\":\"d/new.txt\",\"content\":\"a\\nx\\nc\"}", .ok, "+1 \u{2212}1");
    try T.expectEqualStrings("a\nx\nc", try t.readProjectFile("d/new.txt"));
}

test "LA R2: apply_patch counts every file: <n> files +a −r, 1 file for one" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    const reg = Registry.init(&file_tools.list);
    try t.writeProjectFile("old.txt", "bye\n");
    try t.writeProjectFile("m.txt", "1\n2\n");
    try t.writeProjectFile("src.txt", "s\n");
    for ([_][]const u8{ "old.txt", "m.txt", "src.txt" }) |p| try read(t, &reg, p);
    const e = reg.executeShown(&t.ctx, .{ .id = "1", .name = "apply_patch", .args_json = "{\"patch\":\"*** Begin Patch\\n*** Add File: d/new.txt\\n+hi\\n*** Delete File: old.txt\\n*** Update File: m.txt\\n@@\\n-2\\n+two\\n*** Update File: src.txt\\n*** Move to: dst/moved.txt\\n@@\\n-s\\n+S\\n*** End Patch\"}" });
    try T.expectEqual(chat.ToolStatus.ok, e.result.status);
    // Add +1, delete −1, update +1 −1, move +1 −1.
    try T.expectEqualStrings("4 files +3 \u{2212}3", e.shown.summary);
    const c = e.shown.change.?;
    try T.expectEqual(@as(u32, 3), c.added);
    try T.expectEqual(@as(u32, 3), c.removed);
    try T.expectEqual(@as(usize, 4), c.paths.len);
    for ([_][]const u8{ "d/new.txt", "old.txt", "m.txt", "src.txt" }, c.paths) |want, got| try T.expectEqualStrings(want, got);
    try expectShown(t, &reg, "apply_patch", "{\"patch\":\"*** Begin Patch\\n*** Update File: d/new.txt\\n@@\\n-hi\\n+ho\\n*** End Patch\"}", .ok, "1 file +1 \u{2212}1");
}

test "LA R2: a failed edit, write or apply_patch has no summary" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    const reg = Registry.init(&file_tools.list);
    try t.writeProjectFile("f.txt", "x\n");
    // Not read first: each is refused.
    try expectShown(t, &reg, "edit", "{\"path\":\"f.txt\",\"old_string\":\"x\",\"new_string\":\"y\"}", .failed, "");
    try expectShown(t, &reg, "write", "{\"path\":\"f.txt\",\"content\":\"y\"}", .failed, "");
    try expectShown(t, &reg, "apply_patch", "{\"patch\":\"*** Begin Patch\\n*** Update File: f.txt\\n@@\\n-x\\n+y\\n*** End Patch\"}", .failed, "");
    try T.expectEqualStrings("x\n", try t.readProjectFile("f.txt"));
}

test "LA R2: apply_patch's delete of a symlink removes no lines, as its card shows none" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    const reg = Registry.init(&file_tools.list);
    try t.writeProjectFile("target.txt", "a\nb\n");
    try t.tmp.dir.symLink(t.ctx.io, "target.txt", "repo/link.txt", .{});
    try read(t, &reg, "link.txt");
    try expectShown(t, &reg, "apply_patch", "{\"patch\":\"*** Begin Patch\\n*** Delete File: link.txt\\n*** End Patch\"}", .ok, "1 file +0 \u{2212}0");
    try T.expectEqualStrings("a\nb\n", try t.readProjectFile("target.txt"));
}
```

At the end of `src/tools/patch.zig` (after its last test), add:

```zig
test "LA R2: apply_patch reads replaced files only within its byte cap; past it the summary is changed" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    const reg = Registry.init(&file_tools.list);
    try t.writeProjectFile("a.txt", "1\n2\n");
    try t.writeProjectFile("b.txt", "3\n");
    _ = reg.execute(&t.ctx, .{ .id = "1", .name = "read", .args_json = "{\"path\":\"a.txt\"}" });
    _ = reg.execute(&t.ctx, .{ .id = "2", .name = "read", .args_json = "{\"path\":\"b.txt\"}" });
    const args = try std.json.parseFromSliceLeaky(std.json.Value, t.ctx.arena, "{\"patch\":\"*** Begin Patch\\n*** Add File: a.txt\\n+x\\n*** Add File: b.txt\\n+y\\n*** End Patch\"}", .{});
    const steps = switch (try plan(&t.ctx, args)) {
        .failed => return error.PlanFailed,
        .ok => |x| x,
    };
    defer freeSteps(&t.ctx, steps);
    try std.testing.expect(steps[0].replaces and steps[1].replaces);
    // The plan holds 4 bytes (the two new texts); a.txt's 4 fit in 9, b.txt's 2 do not.
    const cut_off = (try changedFilesWith(&t.ctx, steps, 9)).?;
    try std.testing.expect(cut_off[0].old != null and cut_off[1].old == null);
    const over = shownOf(&t.ctx, cut_off);
    try std.testing.expectEqualStrings("changed", over.summary);
    try std.testing.expectEqual(@as(u32, 0), over.change.?.added);
    try std.testing.expectEqualStrings("a.txt", over.change.?.paths[0]);
    try std.testing.expectEqualStrings("b.txt", over.change.?.paths[1]);
    // Within the cap: a.txt −2 +1, b.txt −1 +1.
    try std.testing.expectEqualStrings("2 files +2 \u{2212}3", shownOf(&t.ctx, try changedFiles(&t.ctx, steps)).summary);
}
```

In `src/tools/summary.zig`, after the test "LA R1: a summary is cut to 64 bytes, never inside a character", add:

```zig
test "LA R2: a comparison over its budget gives changed, with the paths and no counts" {
    const t = try @import("registry.zig").TestEnv.init(32768);
    defer t.deinit();
    const abs = try std.fs.path.join(t.ctx.arena, &.{ t.root, "src/a.zig" });
    const files = [_]File{.{ .abs = abs, .old = "a\nb\nc\n", .new = "a\nx\nc\n" }};
    var small: line_diff.Budget = .{ .left = 10 };
    const over = ofChangeWith(&t.ctx, &files, .edit, &small);
    try T.expectEqualStrings("changed", over.summary);
    try T.expectEqual(@as(u32, 0), over.change.?.added);
    try T.expectEqual(@as(u32, 0), over.change.?.removed);
    try T.expectEqualStrings("src/a.zig", over.change.?.paths[0]);
    // With the whole budget: the counts.
    try T.expectEqualStrings("+1 \u{2212}1", ofChange(&t.ctx, &files, .edit).summary);
    try T.expectEqualStrings("/elsewhere/b.zig", projectPath(t.root, "/elsewhere/b.zig"));
}
```

In `src/ui/shown_test.zig`, at the end, add:

```zig
test "LA R2: an edit that asked shows the same added and removed lines in its diff as in its summary" {
    const r = try Rig.init(
        \\{"tool_calls":[{"name":"read","args":{"path":"f.txt"}}]}
        \\{"tool_calls":[{"name":"edit","args":{"path":"f.txt","old_string":"b\nc\n","new_string":"B\nC\nD\n"}}]}
        \\{"text":"done"}
        \\
    , &tools.file_tools.list);
    defer r.deinit();
    try r.tmp.dir.writeFile(T.io, .{ .sub_path = "repo/f.txt", .data = "a\nb\nc\nd\n" });
    // The read runs without a question; the edit asks once.
    try T.expectEqual(agent.TurnResult.Status.done, try r.run(1));
    const end = try r.toolEnd("edit");
    try T.expectEqual(chat.ToolStatus.ok, end.card.status);
    var added: u32 = 0;
    var removed: u32 = 0;
    for (end.card.changes.?.files) |f| for (f.lines) |l| switch (l.kind) {
        .added => added += 1,
        .removed => removed += 1,
        .same, .gap => {},
    };
    try T.expectEqual(@as(u32, 3), added);
    try T.expectEqual(@as(u32, 2), removed);
    try T.expectEqual(added, end.card.change.?.added);
    try T.expectEqual(removed, end.card.change.?.removed);
    try T.expectEqualStrings("+3 \u{2212}2", end.card.summary);
    try T.expectEqualStrings("f.txt", end.card.change.?.paths[0]);
}
```

In `src/tools/tools.zig`, in the `test { … }` block, after `_ = @import("summary.zig");`, add `_ = @import("summary_test.zig");`.

- [ ] **Step 2: Run them to verify they fail**

Run: `zig build test -Dtest-filter="LA R2" --summary failures`
Expected: FAIL to compile: `error: use of undeclared identifier 'line_diff'` (and `'File'`, `'ofChangeWith'`) in `src/tools/summary.zig`. (Once those exist, without Step 4 the tool tests fail on `expected "+3 −2", found ""`.)

- [ ] **Step 3: Count lines with `line_diff`**

In `src/tools/summary.zig`, replace `const tool = @import("tool.zig");` with:

```zig
const tool = @import("tool.zig");
const line_diff = @import("../shared/shared.zig").line_diff;
```

and after `pub fn cut(…)` add:

```zig
/// LA R2: a file that a call changed, with its text before and after ("" for none). `old` is
/// null when it could not be had (unreadable, or past a cap): the call's summary is `changed`.
pub const File = struct { abs: []const u8, old: ?[]const u8, new: []const u8 };

/// LA R2: which words the summary uses.
pub const How = enum { edit, created, patch };

/// LA R2: the `Shown` of an `ok` call that changed `files`: `+<a> −<r>` for `edit` (and a
/// `write` that replaced its file), `new, +<lines>` for a `write` that created it, `<n> files
/// +<a> −<r>` for `apply_patch`. The lines are those `line_diff.compare` finds, as for the
/// card's diff, under one budget for the call. Over the budget, or with an old text not known:
/// `changed`, with the paths and no counts. Out of memory: nothing (the result stands).
pub fn ofChange(ctx: *tool.Context, files: []const File, how: How) tool.Shown {
    var budget: line_diff.Budget = .{};
    return ofChangeWith(ctx, files, how, &budget);
}

/// `ofChange` with the caller's budget.
pub fn ofChangeWith(ctx: *tool.Context, files: []const File, how: How, budget: *line_diff.Budget) tool.Shown {
    return changeOf(ctx, files, how, budget) catch .{};
}

fn changeOf(ctx: *tool.Context, files: []const File, how: How, budget: *line_diff.Budget) error{OutOfMemory}!tool.Shown {
    const paths = try ctx.arena.alloc([]const u8, @min(files.len, tool.max_change_paths));
    for (paths, files[0..paths.len]) |*p, f| p.* = projectPath(ctx.root, f.abs);
    // A text that is not known cannot be counted: then the call's counts are not known either.
    for (files) |f| if (f.old == null) {
        budget.left = 0;
    };
    var added: u32 = 0;
    var removed: u32 = 0;
    for (files) |f| {
        if (budget.left == 0) break;
        const c = try count(ctx.gpa, f.old.?, f.new, budget);
        added +|= c.added;
        removed +|= c.removed;
    }
    if (budget.left == 0) return .{ .summary = "changed", .change = .{ .paths = paths } };
    const counts = try addedRemoved(ctx.arena, added, removed);
    return .{
        .summary = switch (how) {
            .edit => counts,
            .created => try std.fmt.allocPrint(ctx.arena, "new, +{d}", .{added}),
            .patch => try std.fmt.allocPrint(ctx.arena, "{s} {s}", .{ try plural(ctx.arena, files.len, "file", "files"), counts }),
        },
        .change = .{ .added = added, .removed = removed, .paths = paths },
    };
}

const Counts = struct { added: u32 = 0, removed: u32 = 0 };

/// The added and removed lines between `old` and `new`. The comparison's memory (up to about
/// 10 MB) is `gpa`'s and is given back.
fn count(gpa: std.mem.Allocator, old: []const u8, new: []const u8, budget: *line_diff.Budget) error{OutOfMemory}!Counts {
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    var walk = try line_diff.compare(scratch.allocator(), old, new, budget);
    var c: Counts = .{};
    while (walk.next()) |l| switch (l.kind) {
        .added => c.added +|= 1,
        .removed => c.removed +|= 1,
        .same, .gap => {},
    };
    return c;
}

/// `abs` from `root` when it is below it, else `abs`.
pub fn projectPath(root: []const u8, abs: []const u8) []const u8 {
    if (abs.len > root.len + 1 and std.mem.startsWith(u8, abs, root) and abs[root.len] == '/') return abs[root.len + 1 ..];
    return abs;
}
```

- [ ] **Step 4: `edit`, `write` and `apply_patch` set their summaries**

In `src/tools/file_tools.zig`, after `const state_guard = @import("state_guard.zig");` add `const summary = @import("summary.zig");`. After `pub fn readAlloc(…)` add:

```zig
/// LA R2: the text that a `write` or an `apply_patch` Add replaces, for the card's counts, in
/// `ctx.arena`; null when it cannot be read or is larger than `limit` bytes (then the summary is
/// `changed`). Only a cancel fails: the call's own checks come after.
pub fn replacedText(ctx: *Context, abs: []const u8, path: []const u8, limit: usize) error{Canceled}!?[]const u8 {
    const file = open(ctx, abs, path) catch |e| {
        if (e == error.Canceled) return error.Canceled;
        return null;
    };
    defer file.close(ctx.io);
    return regular_file.readOpenAlloc(ctx.io, file, ctx.arena, limit) catch |e| {
        if (e == error.Canceled) return error.Canceled;
        return null;
    };
}
```

Replace `runWrite` with:

```zig
fn runWrite(ctx: *Context, args: std.json.Value) anyerror!Output {
    const a = switch (try planWrite(ctx, args)) {
        .failed => |o| return o,
        .ok => |p| p,
    };
    // LA R2: what it replaces, read before the write.
    const old: ?[]const u8 = if (a.exists) try replacedText(ctx, a.abs, a.path, max_file_bytes) else "";
    writeFileAtomic(ctx, a.abs, a.content) catch |e| switch (e) {
        error.DanglingSymlink => return failed(ctx, "refusing to write {s}: it is a symlink to a missing file", .{a.path}),
        error.NotRegularFile => return notRegular(ctx, a.path),
        else => return e,
    };
    try ctx.reads.record(ctx.io, a.abs, a.content);
    const text = try std.fmt.allocPrint(ctx.arena, "wrote {d} bytes to {s}", .{ a.content.len, a.path });
    var out = diagnose.append(ctx, text, &.{.{ .abs = a.abs, .text = a.content }}, &.{}, false);
    out.shown = summary.ofChange(ctx, &.{.{ .abs = a.abs, .old = old, .new = a.content }}, if (a.exists) .edit else .created);
    return out;
}
```

In `runEdit`, replace its last two statements

```zig
    // Before the deferred free of `applied.text`.
    return diagnose.append(ctx, text, &.{.{ .abs = a.abs, .text = applied.text }}, &.{}, false);
```

with

```zig
    // Before the deferred free of `applied.text`.
    var out = diagnose.append(ctx, text, &.{.{ .abs = a.abs, .text = applied.text }}, &.{}, false);
    out.shown = summary.ofChange(ctx, &.{.{ .abs = a.abs, .old = a.old, .new = applied.text }}, .edit);
    return out;
```

In `src/tools/patch.zig`, after `const diagnose = @import("diagnose.zig");` add `const summary_mod = @import("summary.zig");` (`summary` is already the name of the `A`/`D`/`M`/`R` line writer here). Replace `runApplyPatch` with:

```zig
fn runApplyPatch(ctx: *Context, args: std.json.Value) anyerror!Output {
    const steps = switch (try plan(ctx, args)) {
        .failed => |o| return o,
        .ok => |x| x,
    };
    defer freeSteps(ctx, steps);
    // LA R2: before the writes, while every old text can be had.
    const changed = try changedFiles(ctx, steps);

    var out: std.Io.Writer.Allocating = .init(ctx.arena);
    for (steps, 0..) |*s, i| {
        writeStep(ctx, s) catch |e| return stopped(ctx, steps, i, e, false);
        if (builtin.is_test and s.abs_dest.len > 0) if (test_before_remove) |hook| hook(ctx.io);
        if (s.abs_dest.len > 0) removeMoved(ctx, s.abs) catch |e| return stopped(ctx, steps, i, e, true);
        if (i > 0) try out.writer.writeByte('\n');
        try summary(&out.writer, s.op);
    }
    // M4a R21: every step was written. Before the deferred `freeSteps`.
    var files: std.ArrayList(tool.WrittenFile) = .empty;
    var gone: std.ArrayList([]const u8) = .empty;
    patchWritten(ctx.arena, steps, &files, &gone) catch return .{ .text = out.written(), .shown = shownOf(ctx, changed) };
    var result = diagnose.append(ctx, out.written(), files.items, gone.items, true);
    result.shown = shownOf(ctx, changed);
    return result;
}

/// LA R2: the most bytes one call holds for its counts: the plan's texts and the files its Adds
/// replace, together. The same cap as the plan's.
pub const max_replaced_bytes = max_plan_bytes;

/// LA R2: each step's file with its text before and after, as the card's diff has them (a
/// move: its source, with the text it gets; a deleted symlink: no lines). Null when out of
/// memory.
fn changedFiles(ctx: *Context, steps: []const Step) error{Canceled}!?[]const summary_mod.File {
    return changedFilesWith(ctx, steps, max_replaced_bytes);
}

/// `changedFiles` under `limit` bytes. The plan does not hold the text of a file that an Add
/// replaces, so that one is read here, but only while the plan's bytes and those read stay
/// within `limit`; past it, and for a file that cannot be read, `old` is null (the summary
/// is then `changed`).
pub fn changedFilesWith(ctx: *Context, steps: []const Step, limit: usize) error{Canceled}!?[]const summary_mod.File {
    var held: usize = 0;
    for (steps) |s| held +|= s.read_len + s.content.len;
    const files = ctx.arena.alloc(summary_mod.File, steps.len) catch return null;
    for (steps, files) |s, *f| {
        const old: ?[]const u8 = switch (s.op) {
            .add => if (!s.replaces) "" else if (held >= limit) null else try file_tools.replacedText(ctx, s.abs, opPath(s.op), limit - held),
            .delete => if (try removesLinkOnly(ctx, s.abs)) "" else s.old,
            .update => s.old,
        };
        if (s.op == .add) if (old) |o| {
            held += o.len;
        };
        f.* = .{ .abs = s.abs, .old = old, .new = s.content };
    }
    return files;
}

/// A Delete of a symlink removes the link, not the file it leads to (as `preview.ofStep`).
fn removesLinkOnly(ctx: *Context, abs: []const u8) error{Canceled}!bool {
    const st = std.Io.Dir.cwd().statFile(ctx.io, abs, .{ .follow_symlinks = false }) catch |e| {
        if (e == error.Canceled) return error.Canceled;
        return false;
    };
    return st.kind == .sym_link;
}

/// LA R2: `<n> files +a −r` for the written steps; nothing when they could not be listed.
fn shownOf(ctx: *Context, changed: ?[]const summary_mod.File) tool.Shown {
    return summary_mod.ofChange(ctx, changed orelse return .{}, .patch);
}
```

(A delete's `content` is `""`, its `old` the file: it counts its lines as removed. `file_tools.zig` already imports `regular_file`, which `replacedText` uses.)

- [ ] **Step 5: Run the tests to verify they pass**

Run: `zig build test -Dtest-filter="LA R2" --summary failures`
Expected: PASS: the five tool tests in `summary_test.zig`, "LA R2: apply_patch reads replaced files only within its byte cap; past it the summary is changed", "LA R2: a comparison over its budget gives changed, with the paths and no counts", "LA R2: an edit that asked shows the same added and removed lines in its diff as in its summary", and "LA R2: the summary helpers write counts, plurals and sizes".
Run: `zig build test -Dtest-filter="apply_patch" --summary failures` and `zig build test -Dtest-filter="write" --summary failures`
Expected: PASS (the existing patch and write tests: texts and statuses unchanged).
Run: `wc -l src/tools/patch.zig src/tools/file_tools.zig src/tools/summary.zig src/tools/summary_test.zig`
Expected: each under 1,500 (`patch.zig` about 1,345).

- [ ] **Step 6: Run `task ci` and commit**

Run: `timeout 2400 task ci`
Expected: exit 0.

```bash
git add src/tools/summary.zig src/tools/summary_test.zig src/tools/file_tools.zig src/tools/patch.zig src/tools/tools.zig src/ui/shown_test.zig
git commit -m "feat(tools): edit, write and apply_patch count the lines they change, as the card's diff does (LA R2)

Claude-Session: https://claude.ai/code/session_013kg9L3isTJdk8x68gw6yuv"
```

---

### Task 3: The other built-in tools' summaries

**Implements:** R2 (read, read_tool_result, grep, glob, shell, web_fetch; failed, denied and cancelled calls)

**Files:**
- Modify: `src/tools/summary.zig` — new `lineCount`, `ofPage`, `grepped`, `globbed`, `exited`, `job`, `jobExited`, `fetched`, and their test
- Modify: `src/tools/file_tools.zig` — `runRead` (about line 211)
- Modify: `src/tools/meta_tools.zig` — imports, `runReadToolResult` (about line 150)
- Modify: `src/tools/search_tools.zig` — imports, `globWith` (about line 162), `grepWith` (about line 367)
- Modify: `src/tools/shell_tool.zig` — imports, `run` (about line 44)
- Modify: `src/tools/web_tools.zig` — imports, `runFetch` (about line 39), a new LA R2 test after "non-HTML bodies: text, binary, truncated"
- Modify: `src/tools/summary_test.zig` — the LA R2 tests of read, read_tool_result, grep, glob and shell
- Test: `src/tools/summary_test.zig`, `src/tools/summary.zig`, `src/tools/web_tools.zig`

**Interfaces:**
- Consumes:
  - From Task 1: `summary.lines`, `summary.plural`, `summary.size`; `Registry.executeShown(...) Executed`; `tool.Output.shown`.
  - From Task 2: `expectShown(t: *TestEnv, reg: *const Registry, name, args, status: chat.ToolStatus, want: []const u8) !void` in `src/tools/summary_test.zig`.
  - `runRead`'s `first`, `last` (`usize`, lines shown), `bytes`; `runReadToolResult`'s `page_out: tool.Prefix` (`text`, `consumed`); `globWith`'s `hits: std.ArrayList(Hit)`; `grepWith`'s `s.results: usize`; `ShellJobs.Status` with `running: bool`, `exit_code: ?u8`; `shared.process.run`'s result with `exit_code: ?u8`, `timed_out: bool`, `cancelled: bool`; job ids `u32`; `net.WebResponse = struct { status: u16, body: []u8, … }`; `TestEnv.sess.putBlob(text) ![]const u8`; `shared.net.Loopback`, `Script.serve`, `watchdog` (in `web_tools.zig`'s tests).
- Produces:
  - `summary.lineCount(text: []const u8) usize`; `summary.ofPage(arena, text: []const u8) error{OutOfMemory}![]const u8` (`empty`, `binary`, `<n> lines`); `summary.grepped(arena, n: usize)` (`no matches`, `1 match`, `<n> matches`); `summary.globbed(arena, n: usize)` (`no files`, `1 file`, `<n> files`); `summary.exited(arena, code: u8)` (`exit <code>`); `summary.job(arena, id: u32, comptime state: []const u8)` (`job <id> <state>`); `summary.jobExited(arena, id: u32, code: u8)` (`job <id> exit <code>`); `summary.fetched(arena, status: u16, bytes: u64)` (`<status> · <size>`); all `error{OutOfMemory}![]const u8`.
  - The `Output.shown.summary` of `read`, `read_tool_result`, `grep`, `glob`, `shell` and `web_fetch` (no `change`). A shell job that a signal ended answers `job <id> killed` to `action=status` (R2 names only `running` and `exit <code>`).

- [ ] **Step 1: Write the failing tests**

In `src/tools/summary.zig`, after the test "LA R2: a comparison over its budget gives changed, with the paths and no counts", add:

```zig
test "LA R2: the words of read, grep, glob, shell and web_fetch" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try T.expectEqual(@as(usize, 0), lineCount(""));
    try T.expectEqual(@as(usize, 2), lineCount("a\nb"));
    try T.expectEqual(@as(usize, 2), lineCount("a\nb\n"));
    try T.expectEqualStrings("empty", try ofPage(a, ""));
    try T.expectEqualStrings("binary", try ofPage(a, "a\x00b"));
    try T.expectEqualStrings("1 line", try ofPage(a, "a\n"));
    try T.expectEqualStrings("no matches", try grepped(a, 0));
    try T.expectEqualStrings("1 match", try grepped(a, 1));
    try T.expectEqualStrings("12 matches", try grepped(a, 12));
    try T.expectEqualStrings("no files", try globbed(a, 0));
    try T.expectEqualStrings("1 file", try globbed(a, 1));
    try T.expectEqualStrings("7 files", try globbed(a, 7));
    try T.expectEqualStrings("exit 0", try exited(a, 0));
    try T.expectEqualStrings("job 2 started", try job(a, 2, "started"));
    try T.expectEqualStrings("job 2 exit 3", try jobExited(a, 2, 3));
    try T.expectEqualStrings("200 \u{00b7} 34 KB", try fetched(a, 200, 34_500));
}
```

In `src/tools/summary_test.zig`, after `const file_tools = @import("file_tools.zig");` add:

```zig
const meta_tools = @import("meta_tools.zig");
const search_tools = @import("search_tools.zig");
const shell_tool = @import("shell_tool.zig");
```

and at the end of the file add:

```zig
test "LA R2: read and read_tool_result count the lines they return, or say binary or empty" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    const list = file_tools.list ++ meta_tools.list;
    const reg = Registry.init(&list);
    try t.writeProjectFile("three.txt", "a\nb\nc");
    try t.writeProjectFile("one.txt", "a\n");
    try t.writeProjectFile("bin", "ab\x00cd");
    try t.writeProjectFile("empty", "");
    try expectShown(t, &reg, "read", "{\"path\":\"three.txt\"}", .ok, "3 lines");
    try expectShown(t, &reg, "read", "{\"path\":\"three.txt\",\"offset\":2,\"limit\":1}", .ok, "1 line");
    try expectShown(t, &reg, "read", "{\"path\":\"one.txt\"}", .ok, "1 line");
    try expectShown(t, &reg, "read", "{\"path\":\"bin\"}", .ok, "binary");
    try expectShown(t, &reg, "read", "{\"path\":\"empty\"}", .ok, "empty");
    try expectShown(t, &reg, "read", "{\"path\":\"missing\"}", .failed, "");
    const h = try t.sess.putBlob("x\ny\nz\n");
    try expectShown(t, &reg, "read_tool_result", try std.fmt.allocPrint(t.ctx.arena, "{{\"handle\":\"{s}\"}}", .{h}), .ok, "3 lines");
    try expectShown(t, &reg, "read_tool_result", try std.fmt.allocPrint(t.ctx.arena, "{{\"handle\":\"{s}\",\"offset\":6}}", .{h}), .ok, "empty");
    const bin = try t.sess.putBlob("a\x00b");
    try expectShown(t, &reg, "read_tool_result", try std.fmt.allocPrint(t.ctx.arena, "{{\"handle\":\"{s}\"}}", .{bin}), .ok, "binary");
    try expectShown(t, &reg, "read_tool_result", "{\"handle\":\"b0123456789abcdef\"}", .failed, "");
}

test "LA R2: grep counts its matches and glob its files" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    const reg = Registry.init(&search_tools.list);
    try t.writeProjectFile("a.txt", "main\nmain\nother\n");
    try t.writeProjectFile("b.txt", "main\n");
    try expectShown(t, &reg, "grep", "{\"pattern\":\"main\"}", .ok, "3 matches");
    try expectShown(t, &reg, "grep", "{\"pattern\":\"other\"}", .ok, "1 match");
    try expectShown(t, &reg, "grep", "{\"pattern\":\"absent\"}", .ok, "no matches");
    try expectShown(t, &reg, "grep", "{\"pattern\":\"a{2}\"}", .failed, "");
    try expectShown(t, &reg, "glob", "{\"pattern\":\"*.txt\"}", .ok, "2 files");
    try expectShown(t, &reg, "glob", "{\"pattern\":\"a.*\"}", .ok, "1 file");
    try expectShown(t, &reg, "glob", "{\"pattern\":\"*.zig\"}", .ok, "no files");
    try expectShown(t, &reg, "glob", "{\"pattern\":\"*\",\"path\":\"missing\"}", .failed, "");
}

test "LA R2: shell says how a command ended and what a background job does; denied and cancelled calls say nothing" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    const reg = Registry.init(&.{shell_tool.tool});
    try expectShown(t, &reg, "shell", "{\"command\":\"exit 4\"}", .ok, "exit 4");
    try expectShown(t, &reg, "shell", "{\"command\":\"true\"}", .ok, "exit 0");
    try expectShown(t, &reg, "shell", "{\"command\":\"sleep 30\",\"timeout_ms\":200}", .ok, "timed out");
    try expectShown(t, &reg, "shell", "{\"command\":\"kill -9 $$\"}", .ok, "killed");
    try expectShown(t, &reg, "shell", "{\"command\":\"sleep 30\",\"background\":true}", .ok, "job 1 started");
    try expectShown(t, &reg, "shell", "{\"action\":\"status\",\"id\":1}", .ok, "job 1 running");
    try expectShown(t, &reg, "shell", "{\"action\":\"stop\",\"id\":1}", .ok, "job 1 stopped");
    try expectShown(t, &reg, "shell", "{\"command\":\"exit 3\",\"background\":true}", .ok, "job 2 started");
    for (0..500) |_| {
        const e = reg.executeShown(&t.ctx, .{ .id = "s", .name = "shell", .args_json = "{\"action\":\"status\",\"id\":2}" });
        if (!std.mem.eql(u8, e.shown.summary, "job 2 running")) break;
        try t.ctx.io.sleep(.fromMilliseconds(10), .awake);
    }
    try expectShown(t, &reg, "shell", "{\"action\":\"status\",\"id\":2}", .ok, "job 2 exit 3");
    try expectShown(t, &reg, "shell", "{\"action\":\"status\",\"id\":9}", .failed, "");
    t.ctx.refused = true;
    try expectShown(t, &reg, "shell", "{\"command\":\"true\"}", .denied, "");
    t.ctx.refused = false;
    t.cancel.store(true, .release);
    try expectShown(t, &reg, "shell", "{\"command\":\"sleep 30\"}", .cancelled, "");
}
```

In `src/tools/web_tools.zig`, after the test "non-HTML bodies: text, binary, truncated", add:

```zig
test "LA R2: web_fetch's summary is the HTTP status and the body's size" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    t.cfg.web_fetch.allow_private = true;
    const io = t.ctx.io;
    var dog = try io.concurrent(watchdog, .{io});
    defer dog.cancel(io);
    var lb = try shared.net.Loopback.listen(io);
    defer lb.deinit(io);
    var targets: [8]?[]u8 = @splat(null);
    defer for (targets) |tg| if (tg) |x| std.testing.allocator.free(x);
    var fut = try io.concurrent(Script.serve, .{ &lb, io, &[_][]const u8{
        "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: 11\r\nConnection: close\r\n\r\n<h1>Hi</h1>",
        "HTTP/1.1 404 Not Found\r\nContent-Type: text/plain\r\nContent-Length: 7\r\nConnection: close\r\n\r\nmissing",
    }, &targets });
    defer fut.cancel(io);
    const reg = Registry.init(&.{web_fetch});
    for ([_][]const u8{ "/", "/gone" }, [_][]const u8{ "200 \u{00b7} 11 B", "404 \u{00b7} 7 B" }) |path, want| {
        const args = try std.fmt.allocPrint(t.ctx.arena, "{{\"url\":\"http://127.0.0.1:{d}{s}\"}}", .{ lb.port(), path });
        const e = reg.executeShown(&t.ctx, .{ .id = "1", .name = "web_fetch", .args_json = args });
        try std.testing.expectEqual(chat.ToolStatus.ok, e.result.status);
        try std.testing.expectEqualStrings(want, e.shown.summary);
    }
    // A refused fetch has none.
    t.cfg.web_fetch.allow_private = false;
    const f = reg.executeShown(&t.ctx, .{ .id = "2", .name = "web_fetch", .args_json = "{\"url\":\"http://127.0.0.1:1/\"}" });
    try std.testing.expectEqual(chat.ToolStatus.failed, f.result.status);
    try std.testing.expectEqualStrings("", f.shown.summary);
}
```

- [ ] **Step 2: Run them to verify they fail**

Run: `zig build test -Dtest-filter="LA R2" --summary failures`
Expected: FAIL to compile: `error: use of undeclared identifier 'lineCount'` (and `'ofPage'`, `'grepped'`, `'globbed'`, `'exited'`, `'job'`, `'jobExited'`, `'fetched'`) in `src/tools/summary.zig`. (Once those exist, without Step 4 the tool tests fail with `expected "3 lines", found ""`.)

- [ ] **Step 3: Write the helpers**

In `src/tools/summary.zig`, after `pub fn projectPath(…)` add:

```zig
/// LA R2: the lines of `text`; a last one without a line break counts.
pub fn lineCount(text: []const u8) usize {
    return std.mem.countScalar(u8, text, '\n') + @intFromBool(text.len > 0 and text[text.len - 1] != '\n');
}

/// LA R2: `read_tool_result`'s page: `empty`, `binary` (it has a NUL byte), or its lines.
pub fn ofPage(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
    if (text.len == 0) return "empty";
    if (std.mem.indexOfScalar(u8, text, 0) != null) return "binary";
    return lines(arena, lineCount(text));
}

/// LA R2: `grep`'s `no matches`, `1 match`, `<n> matches`.
pub fn grepped(arena: std.mem.Allocator, n: usize) error{OutOfMemory}![]const u8 {
    if (n == 0) return "no matches";
    return plural(arena, n, "match", "matches");
}

/// LA R2: `glob`'s `no files`, `1 file`, `<n> files`.
pub fn globbed(arena: std.mem.Allocator, n: usize) error{OutOfMemory}![]const u8 {
    if (n == 0) return "no files";
    return plural(arena, n, "file", "files");
}

/// LA R2: a shell command's `exit <code>`.
pub fn exited(arena: std.mem.Allocator, code: u8) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(arena, "exit {d}", .{code});
}

/// LA R2: `job <id> <state>`; `state` is a fixed word (`started`, `running`, `stopped`, `killed`).
pub fn job(arena: std.mem.Allocator, id: u32, comptime state: []const u8) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(arena, "job {d} " ++ state, .{id});
}

/// LA R2: `job <id> exit <code>`.
pub fn jobExited(arena: std.mem.Allocator, id: u32, code: u8) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(arena, "job {d} exit {d}", .{ id, code });
}

/// LA R2: `web_fetch`'s `<http status> · <size>`.
pub fn fetched(arena: std.mem.Allocator, status: u16, bytes: u64) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(arena, "{d} \u{00b7} {s}", .{ status, try size(arena, bytes) });
}
```

- [ ] **Step 4: The tools set their summaries**

In `src/tools/file_tools.zig`, in `runRead`, replace

```zig
    if (std.mem.indexOfScalar(u8, bytes[0..@min(bytes.len, binary_probe_bytes)], 0) != null)
        return .{ .text = try std.fmt.allocPrint(ctx.arena, "binary file ({d} bytes)", .{bytes.len}) };
    if (bytes.len == 0) return .{ .text = "(empty file)" };
```

with

```zig
    if (std.mem.indexOfScalar(u8, bytes[0..@min(bytes.len, binary_probe_bytes)], 0) != null)
        return .{ .text = try std.fmt.allocPrint(ctx.arena, "binary file ({d} bytes)", .{bytes.len}), .shown = .{ .summary = "binary" } };
    if (bytes.len == 0) return .{ .text = "(empty file)", .shown = .{ .summary = "empty" } };
```

and its last line `return .{ .text = out.written() };` with

```zig
    // LA R2: the lines it returns.
    return .{ .text = out.written(), .shown = .{ .summary = summary.lines(ctx.arena, last - first + 1) catch "" } };
```

In `src/tools/meta_tools.zig`, after `const tool = @import("tool.zig");` add `const summary = @import("summary.zig");`, and replace the last line of `runReadToolResult` with:

```zig
    return .{
        .text = try std.fmt.allocPrint(ctx.arena, "{s}\n[bytes {d}-{d} of {d}]{s}", .{ page_out.text, start, end, total, more }),
        // LA R2: of the page, not of its footer.
        .shown = .{ .summary = summary.ofPage(ctx.arena, page_out.text) catch "" },
    };
```

In `src/tools/search_tools.zig`, after `const state_guard = @import("state_guard.zig");` add `const summary = @import("summary.zig");`. In `globWith`, replace its last line `return .{ .text = out.written() };` with:

```zig
    return .{ .text = out.written(), .shown = .{ .summary = summary.globbed(ctx.arena, hits.items.len) catch "" } };
```

In `grepWith`, replace its last line `return .{ .text = out.written() };` with:

```zig
    return .{ .text = out.written(), .shown = .{ .summary = summary.grepped(ctx.arena, s.results) catch "" } };
```

In `src/tools/shell_tool.zig`, after `const state_guard = @import("state_guard.zig");` add `const summary = @import("summary.zig");`. In `run`:
- replace `return .{ .text = try std.fmt.allocPrint(ctx.arena, "stopped job {d}", .{id}) };` with

```zig
            return .{ .text = try std.fmt.allocPrint(ctx.arena, "stopped job {d}", .{id}), .shown = .{ .summary = summary.job(ctx.arena, id, "stopped") catch "" } };
```

- replace `return .{ .text = try std.fmt.allocPrint(ctx.arena, "job {d}: {s}\n{s}", .{ id, state, s.output_tail }) };` with

```zig
        const job_shown = if (s.running)
            summary.job(ctx.arena, id, "running")
        else if (s.exit_code) |c|
            summary.jobExited(ctx.arena, id, c)
        else
            summary.job(ctx.arena, id, "killed");
        return .{ .text = try std.fmt.allocPrint(ctx.arena, "job {d}: {s}\n{s}", .{ id, state, s.output_tail }), .shown = .{ .summary = job_shown catch "" } };
```

- replace `return .{ .text = try std.fmt.allocPrint(ctx.arena, "started job {d}; use shell action=status id={d} to see its output, action=stop id={d} to end it", .{ id, id, id }) };` with

```zig
        return .{
            .text = try std.fmt.allocPrint(ctx.arena, "started job {d}; use shell action=status id={d} to see its output, action=stop id={d} to end it", .{ id, id, id }),
            .shown = .{ .summary = summary.job(ctx.arena, id, "started") catch "" },
        };
```

- replace the final `return .{ .text = …, .status = if (r.cancelled) .cancelled else .ok, };` with

```zig
    // LA R2: a cancelled run has none (the registry drops it too).
    const shown: []const u8 = if (r.cancelled)
        ""
    else if (r.timed_out)
        "timed out"
    else if (r.exit_code) |c|
        summary.exited(ctx.arena, c) catch ""
    else
        "killed";
    return .{
        .text = try std.mem.concat(ctx.arena, u8, &.{ r.output, if (r.truncated) "\n[output capped at 1 MiB]" else "", tail }),
        .status = if (r.cancelled) .cancelled else .ok,
        .shown = .{ .summary = shown },
    };
```

In `src/tools/web_tools.zig`, after `const html_md = @import("html_md.zig");` add `const summary = @import("summary.zig");`, and in `runFetch` replace `return .{ .text = try render(ctx, url, &res, limit) };` with:

```zig
        // LA R2: the status and the bytes received, before any conversion.
        return .{ .text = try render(ctx, url, &res, limit), .shown = .{ .summary = summary.fetched(ctx.arena, res.status, res.body.len) catch "" } };
```

- [ ] **Step 5: Run the tests to verify they pass**

Run: `zig build test -Dtest-filter="LA R2" --summary failures`
Expected: PASS, Task 2's tests among them and the four new ones ("LA R2: the words of read, grep, glob, shell and web_fetch", "… read and read_tool_result …", "… grep counts its matches and glob its files", "… shell says how a command ended …", "… web_fetch's summary is the HTTP status and the body's size").
Run: `zig build test -Dtest-filter="read" --summary failures`, `zig build test -Dtest-filter="grep" --summary failures`, `zig build test -Dtest-filter="background job" --summary failures`, `zig build test -Dtest-filter="web_fetch" --summary failures`
Expected: PASS (the existing tests: the texts the model gets are unchanged).
Run: `wc -l src/tools/summary.zig src/tools/summary_test.zig src/tools/web_tools.zig src/tools/search_tools.zig`
Expected: each under 1,500.

- [ ] **Step 6: Run `task ci` and commit**

Run: `timeout 2400 task ci`
Expected: exit 0.

```bash
git add src/tools/summary.zig src/tools/summary_test.zig src/tools/file_tools.zig src/tools/meta_tools.zig src/tools/search_tools.zig src/tools/shell_tool.zig src/tools/web_tools.zig
git commit -m "feat(tools): read, read_tool_result, grep, glob, shell and web_fetch set their summaries (LA R2)

Claude-Session: https://claude.ai/code/session_013kg9L3isTJdk8x68gw6yuv"
```

---

### Task 4: The summary on a card's first line

**Implements:** R3

**Files:**
- Modify: `src/ui/cards.zig` — `card` (the block from `const name = try picker.oneLine(arena, f.name);` to the `const head = …` concat, about lines 251-260); a new test after the test "R20: cards say how a call went, with five lines of output at most"
- Test: `src/ui/cards.zig`

**Interfaces:**
- Consumes:
  - `cards.Finished` after Task 1: `name: []const u8`, `arg: []const u8`, `status: chat.ToolStatus`, `elapsed_ms: u64`, `content: []const u8`, `changes: ?Changes = null`, `summary: []const u8 = ""` (at most 64 bytes, already passed through `picker.oneLine` by the bridge), `change: ?tools.Change = null` (Task 1);
  - `fn cutMarked(arena: std.mem.Allocator, spans: []const Span, width: usize) !Row` (`src/ui/cards.zig`, private: `picker.cut`, and a row that does not hold all of the text ends in `…`; width 0 gives no spans);
  - `width_mod.columns(text: []const u8) usize` (`src/ui/width.zig`);
  - test helpers in `src/ui/cards.zig`: `fn shown(arena: std.mem.Allocator, rows: []const Row) ![]const u8`, `TestArena.init() std.mem.Allocator` / `TestArena.arena.deinit()`, `fn doomed(arena: std.mem.Allocator) !std.heap.FixedBufferAllocator`.
- Produces:
  - `cards.card(arena: std.mem.Allocator, f: Finished, width: usize) ![]const Row` (signature unchanged): with `f.summary` not empty, the first row is `<mark><name>  <arg>  <summary>  (<status, ><time>)`; the summary is plain text (not dim), copied into `arena`. Without a summary the card is byte for byte as before.

- [ ] **Step 1: Write the failing test**

In `src/ui/cards.zig`, after the test "R20: cards say how a call went, with five lines of output at most", add:

```zig
test "LA R3: a card's summary sits between the argument and the time; the argument is cut first, then the summary" {
    const a = TestArena.init();
    defer TestArena.arena.deinit();
    const f: Finished = .{ .name = "edit", .arg = "src/foo.zig", .status = .ok, .elapsed_ms = 12, .content = "", .summary = "+42 \u{2212}7" };
    try std.testing.expectEqualStrings("✓ edit  src/foo.zig  +42 −7  (12 ms)\n", try shown(a, try card(a, f, 80)));
    // 30 columns: the argument is cut, the summary is whole.
    try std.testing.expectEqualStrings("✓ edit  src/…  +42 −7  (12 ms)\n", try shown(a, try card(a, f, 30)));
    // No room for the argument: then the summary is cut; the mark, the name and the time stay.
    try std.testing.expectEqualStrings("✓ edit  +4…  (12 ms)\n", try shown(a, try card(a, f, 20)));
    for ([_]usize{ 80, 30, 20, 15, 10 }) |w| for (try card(a, f, w)) |r| try std.testing.expect(r.cols <= w);

    // Without a summary the card is as it was.
    var plain = f;
    plain.summary = "";
    try std.testing.expectEqualStrings("✓ edit  src/foo.zig  (12 ms)\n", try shown(a, try card(a, plain, 80)));
    try std.testing.expectEqualStrings("✓ edit  src/foo.zig  (12 ms)\n", try shown(a, try card(a, plain, 30)));
    try std.testing.expectEqualStrings("✓ edit  sr…  (12 ms)\n", try shown(a, try card(a, plain, 20)));

    // A shell card keeps its output under the line with the summary.
    const shell = try card(a, .{ .name = "shell", .arg = "make", .status = .ok, .elapsed_ms = 1234, .content = "built\n[exit code 0]", .summary = "exit 0" }, 80);
    try std.testing.expectEqualStrings("✓ shell  make  exit 0  (1.2 s)\n    built\n    [exit code 0]\n", try shown(a, shell));

    // The rows do not point into the summary they were made from.
    var from = try doomed(a);
    const d = from.allocator();
    const rows = try card(a, .{ .name = "read", .arg = "a.zig", .status = .ok, .elapsed_ms = 3, .content = "", .summary = try d.dupe(u8, "120 lines") }, 80);
    @memset(from.buffer, 'U');
    try std.testing.expectEqualStrings("✓ read  a.zig  120 lines  (3 ms)\n", try shown(a, rows));
}
```

- [ ] **Step 2: Run the test to verify it fails**

Run: `zig build test -Dtest-filter="LA R3" --summary failures`
Expected: FAIL: `expected "✓ edit  src/foo.zig  +42 −7  (12 ms)\n", found "✓ edit  src/foo.zig  (12 ms)\n"` (Task 1 added the field; nothing draws it yet).

- [ ] **Step 3: Draw the summary**

In `src/ui/cards.zig` `card`, replace

```zig
    const name = try picker.oneLine(arena, f.name);
    const time = try std.fmt.allocPrint(arena, "  ({s}{s})", .{ mark[2], try duration(arena, f.elapsed_ms) });
    // The status and time stay, the argument is cut.
    const fixed = width_mod.columns(mark[0]) + width_mod.columns(name) + width_mod.columns(time);
    const arg = try cutMarked(arena, &.{ .{ .text = "  " }, .{ .text = try arena.dupe(u8, f.arg) } }, width -| fixed);
    const head = try std.mem.concat(arena, Span, &.{
        &.{ .{ .text = mark[0], .style = .{ .fg = mark[1] } }, .{ .text = name, .style = .{ .bold = true } } },
        arg.spans,
        &.{.{ .text = time, .style = faint }},
    });
```

with

```zig
    const name = try picker.oneLine(arena, f.name);
    const time = try std.fmt.allocPrint(arena, "  ({s}{s})", .{ mark[2], try duration(arena, f.elapsed_ms) });
    // The mark, the name and the time stay; the argument is cut first, then the summary (LA R3).
    const fixed = width_mod.columns(mark[0]) + width_mod.columns(name) + width_mod.columns(time);
    const sum_spans = [_]Span{ .{ .text = "  " }, .{ .text = try arena.dupe(u8, f.summary) } };
    const sum_in: []const Span = if (f.summary.len > 0) &sum_spans else &.{};
    const sum_cols: usize = if (f.summary.len > 0) width_mod.columns("  ") + width_mod.columns(f.summary) else 0;
    const arg = try cutMarked(arena, &.{ .{ .text = "  " }, .{ .text = try arena.dupe(u8, f.arg) } }, width -| (fixed + sum_cols));
    const sum = try cutMarked(arena, sum_in, width -| (fixed + arg.cols));
    const head = try std.mem.concat(arena, Span, &.{
        &.{ .{ .text = mark[0], .style = .{ .fg = mark[1] } }, .{ .text = name, .style = .{ .bold = true } } },
        arg.spans,
        sum.spans,
        &.{.{ .text = time, .style = faint }},
    });
```

(`cutMarked` copies the `Span` values into `arena`, so nothing points at `sum_spans`. With an empty `sum_in` it returns no spans, so a card without a summary is built exactly as before.)

- [ ] **Step 4: Run the tests to verify they pass**

Run: `zig build test -Dtest-filter="LA R3" --summary failures`
Expected: PASS.
Run: `zig build test -Dtest-filter="R20" --summary failures` and `zig build test -Dtest-filter="R19" --summary failures`
Expected: PASS (cards without a summary are unchanged).
Run: `wc -l src/ui/cards.zig`
Expected: under 1,150.

- [ ] **Step 5: Run `task ci` and commit**

Run: `timeout 2400 task ci`
Expected: exit 0.

```bash
git add src/ui/cards.zig
git commit -m "feat(ui): a card's first line shows the tool's summary between the argument and the time (LA R3)

Claude-Session: https://claude.ai/code/session_013kg9L3isTJdk8x68gw6yuv"
```

---

### Task 5: The turn's status row and the running-tool rows

**Implements:** R4, R5, R6

**Files:**
- Create: `src/ui/turn_stats.zig`
- Modify: `src/ui/ui.zig` — the `test` block (add `_ = @import("turn_stats.zig");` after `_ = @import("task_cards.zig");`)
- Modify: `src/ui/app.zig` — imports (add `turn_stats`); `App` (new field `turn`, after `retry`); `App.deinit`; `App.command`, the `.compact` branch; `App.start`; `App.report`, the `.usage` branch; `App.turnEnded`; new `fn newTurn`, `fn endTurn` (after `fn working`); `App.frame` (the `live` rows, `view.fit`'s `.tools` and `.status`, and the rows for tools and status); `App.nextChange`; remove `fn progress` (end of file)
- Modify: `src/ui/view.zig` — `Heights` (field order: `status` before `tools`, as drawn); a new test
- Modify: `src/ui/app_test.zig` — tests "R21: progress counts whole seconds; a reply that starts over says so" and "R8: pieces of one reply are one text, and cut messages are made whole" (their status-row lines); a new test
- Test: `src/ui/turn_stats.zig`, `src/ui/app_test.zig`, `src/ui/view.zig`

**Interfaces:**
- Consumes:
  - `footer.tokens(arena: std.mem.Allocator, n: u64) ![]const u8` (`src/ui/footer.zig`; `1234` → `"1.2k"`);
  - `picker.cut(arena: std.mem.Allocator, spans: []const Span, width: usize) !Row` (`src/ui/picker.zig`; copies the `Span` values, points into their texts);
  - `width_mod.columns(text: []const u8) usize`, `width_mod.prefix(text: []const u8, max: usize) []const u8` (`src/ui/width.zig`);
  - `task_cards.liveRow(arena: std.mem.Allocator, line: []const u8, width: usize) !Row` (`"    <line>"`, dim) and `task_cards.Store.last(s: *const Store, id: []const u8) ?[]const u8` (`src/ui/task_cards.zig`);
  - `view.fit(want: Heights, max: usize) Heights` (`src/ui/view.zig`; shrink order: `space`, `reply`, `tools` to 1, `list` to 1, `prompt` to 1, `composer` to 1, `notice`, `queued`, `tools` to 0, `list`, `prompt`, `status`, `footer`, `answer` to 1);
  - `chat.Usage{ input_tokens: u64 = 0, output_tokens: u64 = 0, cache_read_tokens, cache_write_tokens }` (`src/shared/chat.zig`);
  - `bridge.What.usage: struct { record: chat.Usage, context_tokens: u64, model: ?[]const u8 = null }`, `bridge.What.tool_start: struct { id, name, arg: []const u8 }` (`src/ui/bridge.zig`);
  - in `App`: `tools: std.ArrayList(Running)` with `const Running = struct { id: []u8, label: []u8, since: i64 }` (label `"<name>  <arg>"`), `doing`, `since`, `retry: ?[]u8`, `task_lines: task_cards.Store`, `fn working(app: *App, doing: @TypeOf(app.doing), now: i64) void`, `fn nextSecond(since: i64, now: i64) i64`, `max_rows = app.size.rows - 1`;
  - `Harness` (`src/ui/test_ui.zig`): `init() Harness` (60×20), `deinit`, `now: i64`, `typed(input) !void`, `event(what: bridge.What) !void`, `text(t) !void`, `screen() ![]const u8`, `has(text) !void`, `sent(want) !void`, `app: App`.
- Produces (`src/ui/turn_stats.zig`; Task 6 extends `Turn`):
  - `pub const min_wide_rows = 10;`
  - `pub const Turn = struct { gpa: std.mem.Allocator, since: i64, tokens: u64 = 0, … }` with `pub fn start(gpa: std.mem.Allocator, now: i64) Turn`, `pub fn deinit(t: *Turn) void`, `pub fn usage(t: *Turn, model_ref: []const u8, u: chat.Usage) void` (adds `input_tokens + output_tokens`; Task 6 adds the cost). The tokens part of a row or line shows only when `tokens > 0`: `agent.loop.logUsage` reports an all-zero `Usage` when the provider reported none;
  - `pub const Running = struct { label: []const u8, since: i64, line: ?[]const u8 = null };`
  - `pub fn duration(arena: std.mem.Allocator, ms: i64) ![]const u8` — `12 s`, `1m 12s`, `1h 02m`;
  - `pub fn statusRow(arena: std.mem.Allocator, t: *const Turn, activity: []const u8, now: i64, width: usize) !Row`;
  - `pub fn toolRowsWanted(running: []const Running, now: i64, width: usize, region: usize) usize`;
  - `pub fn toolRows(arena: std.mem.Allocator, running: []const Running, now: i64, width: usize, region: usize, max: usize) ![]const Row`;
  - `App.turn: ?turn_stats.Turn = null` (set by `newTurn` when a turn or `/compact` starts, cleared by `endTurn` in `turnEnded`; `turn.since` is the turn's start, `App.since` stays the activity's), `fn newTurn(app: *App, now: i64) void`, `fn endTurn(app: *App) void`.

- [ ] **Step 1: Write the failing `turn_stats` tests**

Create `src/ui/turn_stats.zig` with only the tests for now:

```zig
// ---------------------------------------------------------------- tests

fn shown(arena: std.mem.Allocator, rows: []const Row) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (rows) |r| {
        for (r.spans) |s| try out.appendSlice(arena, s.text);
        try out.append(arena, '\n');
    }
    return out.items;
}

test "LA R4: the turn's time: seconds, then minutes, then hours" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { i64, []const u8 }{
        .{ -5, "0 s" },           .{ 0, "0 s" },           .{ 12_000, "12 s" },       .{ 59_999, "59 s" },
        .{ 60_000, "1m 00s" },    .{ 72_000, "1m 12s" },   .{ 3_599_999, "59m 59s" }, .{ 3_600_000, "1h 00m" },
        .{ 3_725_000, "1h 02m" }, .{ 90_000_000, "25h 00m" },
    }) |c| try std.testing.expectEqualStrings(c[1], try duration(a, c[0]));
}

test "LA R4: the status row: the activity, the turn's time, and its tokens once there are some" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var t = Turn.start(std.testing.allocator, 1_000);
    defer t.deinit();
    const row = struct {
        fn row(ar: std.mem.Allocator, turn: *const Turn, activity: []const u8, now: i64, width: usize) ![]const u8 {
            return shown(ar, &.{try statusRow(ar, turn, activity, now, width)});
        }
    }.row;
    try std.testing.expectEqualStrings("• thinking · 12 s\n", try row(a, &t, "thinking", 13_000, 60));
    // A provider that reported nothing gives an all-zero report: still no tokens part.
    t.usage("fake/m", .{});
    try std.testing.expectEqualStrings("• thinking · 12 s\n", try row(a, &t, "thinking", 13_000, 60));
    t.usage("fake/m", .{ .input_tokens = 1_000, .output_tokens = 234 });
    try std.testing.expectEqualStrings("• thinking · 12 s · 1.2k tokens\n", try row(a, &t, "thinking", 13_000, 60));
    try std.testing.expectEqualStrings("• writing · 1m 12s · 1.2k tokens\n", try row(a, &t, "writing", 73_000, 60));
    try std.testing.expectEqualStrings("• waiting for the model · 1h 02m · 1.2k tokens\n", try row(a, &t, "waiting for the model", 3_726_000, 60));
    // Reports add up; the cached tokens are part of the input already.
    t.usage("fake/m", .{ .input_tokens = 500, .output_tokens = 266, .cache_read_tokens = 400 });
    try std.testing.expectEqual(@as(u64, 2_000), t.tokens);
    // Narrow: the activity is cut, the time and the tokens stay.
    try std.testing.expectEqualStrings("• thinkin · 12 s · 2.0k tokens\n", try row(a, &t, "thinking", 13_000, 30));
    for (1..60) |w| try std.testing.expect((try statusRow(a, &t, "waiting for the model", 3_726_000, w)).cols <= w);
}

test "LA R5: a long command goes on in a second row that starts with ↳ and ends in …" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const long = [_]Running{.{ .label = "shell  " ++ "x" ** 200, .since = 0 }};
    try std.testing.expectEqual(@as(usize, 2), toolRowsWanted(&long, 3_000, 60, 20));
    const rows = try toolRows(a, &long, 3_000, 60, 20, 2);
    try std.testing.expectEqualStrings("  • shell  " ++ "x" ** 44 ++ "  3 s\n    ↳ " ++ "x" ** 53 ++ "…\n", try shown(a, rows));
    for (rows) |r| try std.testing.expectEqual(@as(usize, 60), r.cols);
    // With one row: cut with …, and the seconds stay.
    try std.testing.expectEqualStrings("  • shell  " ++ "x" ** 43 ++ "…  3 s\n", try shown(a, try toolRows(a, &long, 3_000, 60, 20, 1)));
    // A short one has one row, with its own seconds.
    const short = [_]Running{.{ .label = "read  a.zig", .since = 1_000 }};
    try std.testing.expectEqual(@as(usize, 1), toolRowsWanted(&short, 3_000, 60, 20));
    try std.testing.expectEqualStrings("  • read  a.zig  2 s\n", try shown(a, try toolRows(a, &short, 3_000, 60, 20, 1)));
    // M3b R24: a task's last finished call goes under its row.
    const task = [_]Running{.{ .label = "task  Find · explore", .since = 0, .line = "✓ grep  login" }};
    try std.testing.expectEqual(@as(usize, 2), toolRowsWanted(&task, 0, 60, 20));
    try std.testing.expectEqualStrings("  • task  Find · explore  0 s\n    ✓ grep  login\n", try shown(a, try toolRows(a, &task, 0, 60, 20, 2)));
    for (1..70) |w| for (try toolRows(a, &long, 3_000, w, 20, 2)) |r| try std.testing.expect(r.cols <= w);
}

test "LA R6: fewer than 10 rows give each tool one row; tools that do not fit are + n more running" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const running = [_]Running{
        .{ .label = "shell  " ++ "x" ** 200, .since = 0 },
        .{ .label = "read  b", .since = 0 },
        .{ .label = "read  c", .since = 0 },
        .{ .label = "read  d", .since = 0 },
    };
    const one_row = "  • shell  " ++ "x" ** 43 ++ "…  0 s\n";
    // A region of 9 rows: one row each, and three rows hold two tools and the count.
    try std.testing.expectEqual(@as(usize, 4), toolRowsWanted(&running, 0, 60, 9));
    try std.testing.expectEqualStrings(one_row ++ "  • read  b  0 s\n  + 2 more running\n", try shown(a, try toolRows(a, &running, 0, 60, 9, 3)));
    // A region of 10: the long one wants two rows; five rows hold all, four hold one row each.
    try std.testing.expectEqual(@as(usize, 5), toolRowsWanted(&running, 0, 60, 10));
    try std.testing.expectEqual(@as(usize, 5), (try toolRows(a, &running, 0, 60, 10, 5)).len);
    try std.testing.expectEqualStrings(one_row ++ "  • read  b  0 s\n  • read  c  0 s\n  • read  d  0 s\n", try shown(a, try toolRows(a, &running, 0, 60, 10, 4)));
    // One row: only the count. None: nothing.
    try std.testing.expectEqualStrings("  + 4 more running\n", try shown(a, try toolRows(a, &running, 0, 60, 9, 1)));
    try std.testing.expectEqual(@as(usize, 0), (try toolRows(a, &running, 0, 60, 9, 0)).len);
    try std.testing.expectEqual(@as(usize, 0), (try toolRows(a, &.{}, 0, 60, 9, 3)).len);
}
```

In `src/ui/ui.zig`, in the `test` block, after `_ = @import("task_cards.zig");` add:

```zig
    _ = @import("turn_stats.zig");
```

- [ ] **Step 2: Run the tests to verify they fail**

Run: `zig build test -Dtest-filter="LA R" --summary failures`
Expected: FAIL to compile in `src/ui/turn_stats.zig`: `use of undeclared identifier 'std'` (then `'Row'`, `'Turn'`, `'duration'`, …).

- [ ] **Step 3: Write `turn_stats`**

Put this at the top of `src/ui/turn_stats.zig`, above the tests:

```zig
//! LA: the turn that runs, for the live region. Its time and tokens make the status row (R4); the
//! running tools get their rows here (R5, R6). No I/O; rows live in the caller's arena.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const footer = @import("footer.zig");
const picker = @import("picker.zig");
const style = @import("style.zig");
const task_cards = @import("task_cards.zig");
const width_mod = @import("width.zig");
const Row = @import("wrap.zig").Row;
const Span = style.Span;
const chat = shared.chat;

const faint: style.Style = .{ .fg = .gray };
const bullet: style.Style = .{ .fg = .cyan };

/// R6: in a live region of fewer rows, each running tool gets one row.
pub const min_wide_rows = 10;

/// R5: in front of a tool's row, and of the row that goes on with its argument.
const head = "  ";
const mark = "• ";
const head_cols = 4;
const on = "    ";
const on_mark = "↳ ";
const on_cols = 6;

pub const Turn = struct {
    gpa: std.mem.Allocator,
    /// When the turn started. R4's time counts from here, also while it compacts or retries;
    /// `App.since` is the activity's.
    since: i64,
    /// Input plus output tokens of the turn's usage reports, a compaction's too (R4, R8). While
    /// 0 the status row has no tokens part: a provider that reports none sends zeros.
    tokens: u64 = 0,

    pub fn start(gpa: std.mem.Allocator, now: i64) Turn {
        return .{ .gpa = gpa, .since = now };
    }

    pub fn deinit(t: *Turn) void {
        t.* = undefined;
    }

    /// One `usage` item of the turn; `model_ref` is the model it was for.
    pub fn usage(t: *Turn, model_ref: []const u8, u: chat.Usage) void {
        _ = model_ref; // the cost comes with LA R8
        t.tokens +|= u.input_tokens +| u.output_tokens;
    }
};

/// One running tool, as `App` has it; borrowed.
pub const Running = struct {
    /// `<name>  <argument>`, one line.
    label: []const u8,
    since: i64,
    /// M3b R24: a task's last finished call, under its rows when there is room.
    line: ?[]const u8 = null,
};

/// R4: `12 s` under a minute, `1m 12s` under an hour, then `1h 02m`.
pub fn duration(arena: std.mem.Allocator, ms: i64) ![]const u8 {
    const s: u64 = @intCast(@divFloor(@max(ms, 0), 1000));
    if (s < 60) return std.fmt.allocPrint(arena, "{d} s", .{s});
    if (s < 3600) return std.fmt.allocPrint(arena, "{d}m {d:0>2}s", .{ s / 60, s % 60 });
    return std.fmt.allocPrint(arena, "{d}h {d:0>2}m", .{ s / 3600, s % 3600 / 60 });
}

/// R4: `• <activity> · <turn time> · <tokens> tokens`, the tokens only when there are some. The
/// activity is cut first.
pub fn statusRow(arena: std.mem.Allocator, t: *const Turn, activity: []const u8, now: i64, width: usize) !Row {
    const time = try duration(arena, now - t.since);
    const tail = if (t.tokens == 0)
        try std.fmt.allocPrint(arena, " · {s}", .{time})
    else
        try std.fmt.allocPrint(arena, " · {s} · {s} tokens", .{ time, try footer.tokens(arena, t.tokens) });
    const left = try picker.cut(arena, &.{ .{ .text = mark, .style = bullet }, .{ .text = activity, .style = faint } }, width -| width_mod.columns(tail));
    return picker.cut(arena, try std.mem.concat(arena, Span, &.{ left.spans, &.{.{ .text = tail, .style = faint }} }), width);
}

/// R5, R6: the rows the running tools would take. In a region of fewer than `min_wide_rows`
/// rows one each; else one or two for the label, and one for a task's line.
pub fn toolRowsWanted(running: []const Running, now: i64, width: usize, region: usize) usize {
    var n: usize = 0;
    for (running) |r| n += wanted(r, now, width, region >= min_wide_rows);
    return n;
}

/// R5, R6: the running tools in at most `max` rows. When they all fit, each has the rows it
/// wants. Else, when each can have one, each gets one, and the rows left over go to the first
/// ones. Else the last row is `  + <n> more running`.
pub fn toolRows(arena: std.mem.Allocator, running: []const Running, now: i64, width: usize, region: usize, max: usize) ![]const Row {
    var out: std.ArrayList(Row) = .empty;
    if (max == 0 or running.len == 0) return out.items;
    const wide = region >= min_wide_rows;
    if (toolRowsWanted(running, now, width, region) <= max) {
        for (running) |r| try rowsOf(arena, &out, r, now, width, wanted(r, now, width, wide));
    } else if (running.len <= max) {
        var extra = max - running.len;
        for (running) |r| {
            const more = @min(wanted(r, now, width, wide) - 1, extra);
            extra -= more;
            try rowsOf(arena, &out, r, now, width, 1 + more);
        }
    } else {
        for (running[0 .. max - 1]) |r| try rowsOf(arena, &out, r, now, width, 1);
        const rest = try std.fmt.allocPrint(arena, "  + {d} more running", .{running.len - (max - 1)});
        try out.append(arena, try picker.cut(arena, &.{.{ .text = rest, .style = faint }}, width));
    }
    return out.items;
}

fn seconds(since: i64, now: i64) u64 {
    return @intCast(@divFloor(@max(now - since, 0), 1000));
}

/// Of `  <s> s`.
fn timeCols(since: i64, now: i64) usize {
    var n = seconds(since, now);
    var cols: usize = "  0 s".len;
    while (n >= 10) : (n /= 10) cols += 1;
    return cols;
}

fn wanted(r: Running, now: i64, width: usize, wide: bool) usize {
    if (!wide) return 1;
    const room = width -| (head_cols + timeCols(r.since, now));
    const label: usize = if (width_mod.columns(r.label) <= room) 1 else 2;
    return label + @intFromBool(r.line != null);
}

/// `text` in at most `cols` columns; text that is cut ends in `…`.
fn cutEnd(arena: std.mem.Allocator, text: []const u8, cols: usize) ![]const u8 {
    if (width_mod.columns(text) <= cols) return text;
    if (cols == 0) return "";
    return std.mem.concat(arena, u8, &.{ width_mod.prefix(text, cols - 1), "…" });
}

/// The first `n` (at least 1) rows of `r`: its label and seconds, the rest of a long label after
/// `↳`, then a task's line.
fn rowsOf(arena: std.mem.Allocator, out: *std.ArrayList(Row), r: Running, now: i64, width: usize, n: usize) !void {
    const time = try std.fmt.allocPrint(arena, "  {d} s", .{seconds(r.since, now)});
    const room = width -| (head_cols + time.len);
    const fits = width_mod.columns(r.label) <= room;
    const goes_on = !fits and n >= 2;
    const first = if (fits or goes_on) width_mod.prefix(r.label, room) else try cutEnd(arena, r.label, room);
    try out.append(arena, try picker.cut(arena, &.{
        .{ .text = head },
        .{ .text = mark, .style = bullet },
        .{ .text = first, .style = faint },
        .{ .text = time, .style = faint },
    }, width));
    var left = n - 1;
    if (goes_on) {
        const rest = try cutEnd(arena, r.label[first.len..], width -| on_cols);
        try out.append(arena, try picker.cut(arena, &.{ .{ .text = on }, .{ .text = on_mark, .style = faint }, .{ .text = rest, .style = faint } }, width));
        left -= 1;
    }
    if (left > 0) {
        if (r.line) |l| try out.append(arena, try task_cards.liveRow(arena, l, width));
    }
}
```

- [ ] **Step 4: Run the tests to verify they pass**

Run: `zig build test -Dtest-filter="LA R" --summary failures`
Expected: PASS (`LA R3` from Task 4 too).

- [ ] **Step 5: Write the failing `App` and `view` tests**

In `src/ui/app_test.zig`, test "R21: progress counts whole seconds; a reply that starts over says so", replace

```zig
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
```

with

```zig
    // LA R4: the turn's time, not the activity's.
    try h.has("• waiting for the model · 0 s");
    try std.testing.expectEqual(@as(?u32, 1000), h.app.nextChange(h.now));
    h.now += 999;
    try h.has("• waiting for the model · 0 s");
    try std.testing.expectEqual(@as(?u32, 1), h.app.nextChange(h.now));
    h.now += 1;
    try h.has("• waiting for the model · 1 s");
    try h.event(.thinking);
    try h.has("• thinking · 1 s");
    try h.text("First block.\n\nSecond");
    try h.has("Second\n\n• writing · 1 s");
    try h.event(.{ .retry = .{ .attempt = 1, .delay_ms = 1500, .reason = "transport" } });
    try h.has("• retry 1 in 1.5 s: transport · 1 s");
    try h.text("All of it.");
    try h.event(.{ .reply_end = null });
    try h.event(.{ .tool_start = .{ .id = "1", .name = "shell", .arg = "sleep 9" } });
    h.now += 3000;
    // LA R4, R5: the status row stays while a tool runs; the tool's row is under it, with its own seconds.
    try h.has("• waiting for the model · 4 s\n  • shell  sleep 9  3 s\n");
```

In test "R8: pieces of one reply are one text, and cut messages are made whole", replace

```zig
    try h.has("• retry 2 in 1 min 01 s: a b caf\u{fffd}  0 s\n");
```

with

```zig
    try h.has("• retry 2 in 1 min 01 s: a b caf\u{fffd} · 0 s\n");
```

Append to `src/ui/app_test.zig`:

```zig
test "LA R4, R6: the status row stays while tools run; in 8 rows each tool gets one row, then + 2 more running" {
    var h = Harness.init();
    defer h.deinit();
    try h.app.loaded("fake/m", h.now);
    try h.typed("go\r");
    try h.sent("go");
    for ([_][]const u8{ "1", "2", "3", "4" }, [_][]const u8{ "a", "b", "c", "d" }) |id, arg| try h.event(.{ .tool_start = .{ .id = id, .name = "read", .arg = arg } });
    h.now += 2000;
    try h.has("• waiting for the model · 2 s\n  • read  a  2 s\n  • read  b  2 s\n  • read  c  2 s\n  • read  d  2 s\n");
    // A composer of three lines, and 8 rows for the region.
    try h.typed("\x1b[200~x\ry\rz\x1b[201~");
    h.app.size = .{ .cols = 60, .rows = 9 };
    const s = try h.screen();
    errdefer std.debug.print("{s}", .{s});
    try std.testing.expect(std.mem.startsWith(u8, s, "• waiting for the model · 2 s\n  • read  a  2 s\n  • read  b  2 s\n  + 2 more running\n> x\n  y\n  z\nfake/m"));
    // The turn's end ends its rows.
    try h.app.turnEnded(.{ .status = .done }, h.now);
    try std.testing.expect(h.app.turn == null);
    try std.testing.expectEqual(null, h.app.nextChange(h.now));
}
```

In `src/ui/view.zig`, append:

```zig
test "LA R6: four tools in eight rows: the composer and the footer keep theirs, the status row stays, the tools get three" {
    const want: Heights = .{ .space = 1, .status = 1, .tools = 4, .composer = 3, .footer = 1 };
    try std.testing.expectEqual(Heights{ .status = 1, .tools = 3, .composer = 3, .footer = 1 }, fit(want, 8));
}
```

- [ ] **Step 6: Run them to verify they fail**

Run: `zig build test -Dtest-filter="LA R4, R6" --summary failures`
Expected: FAIL to compile `src/ui/app_test.zig`: `no field named 'turn' in struct 'app.App'`. (Once it compiles, "R21: progress" would fail with `not on screen: • waiting for the model · 0 s`: the screen still shows `• waiting for the model  0 s`.)
(The new `view.zig` test passes on its own: `fit` does not change; it pins the row counts the `App` test relies on.)

- [ ] **Step 7: Wire `turn_stats` into `App` and `view`**

In `src/ui/view.zig` `Heights`, replace

```zig
    tools: usize = 0,
    status: usize = 0,
```

with

```zig
    /// LA R4: the turn's status row, with the running tools' rows under it (R5).
    status: usize = 0,
    tools: usize = 0,
```

In `src/ui/app.zig`, after `const task_cards = @import("task_cards.zig");` add:

```zig
const turn_stats = @import("turn_stats.zig");
```

In `App`, after

```zig
    /// Why and how the model request is tried again; owned.
    retry: ?[]u8 = null,
```

add

```zig
    /// LA R4: the turn (or `/compact`) that runs; null while none does. Its `since` is the turn's
    /// start; `since` above is the activity's.
    turn: ?turn_stats.Turn = null,
```

In `App.deinit`, after `app.setRetry(null);` add:

```zig
        app.endTurn();
```

In `App.command`, the `.compact` branch, replace

```zig
                app.step_written = false;
                app.working(.compacting, now);
```

with

```zig
                app.step_written = false;
                app.newTurn(now);
                app.working(.compacting, now);
```

In `App.start`, replace

```zig
        app.step_written = false;
        app.working(.waiting, now);
    }
```

with

```zig
        app.step_written = false;
        app.newTurn(now);
        app.working(.waiting, now);
    }
```

In `App.report`, replace

```zig
            .usage => |u| if (app.ledger) |l| try l.add(u.model orelse app.model.?, u.record, u.context_tokens),
```

with

```zig
            .usage => |u| {
                // LA R4, R8: a compaction's usage (with its own model) counts toward the turn.
                if (app.turn) |*turn| turn.usage(u.model orelse app.model.?, u.record);
                if (app.ledger) |l| try l.add(u.model orelse app.model.?, u.record, u.context_tokens);
            },
```

In `App.turnEnded`, replace

```zig
        try app.endReply();
        app.clearTools();
```

with

```zig
        try app.endReply();
        app.endTurn();
        app.clearTools();
```

After `fn working` add:

```zig
    /// LA R4: a turn, or a compaction, starts now.
    fn newTurn(app: *App, now: i64) void {
        app.endTurn();
        app.turn = turn_stats.Turn.start(app.gpa, now);
    }

    fn endTurn(app: *App) void {
        if (app.turn) |*turn| turn.deinit();
        app.turn = null;
    }
```

In `App.frame`, replace

```zig
        var live: std.ArrayList(Row) = .empty;
        for (app.tools.items) |t| {
            try live.append(arena, try progress(arena, t.label, t.since, now, w));
            // M3b R24: a running task's last finished call, under its row.
            if (app.task_lines.last(t.id)) |line| try live.append(arena, try task_cards.liveRow(arena, line, w));
        }
        const tools = live.items;
```

with

```zig
        // LA R5: the running tools, a task with its last finished call (M3b R24).
        const tools = try arena.alloc(turn_stats.Running, app.tools.items.len);
        for (app.tools.items, tools) |t, *r| r.* = .{ .label = t.label, .since = t.since, .line = app.task_lines.last(t.id) };
```

replace

```zig
            .tools = if (open) 0 else tools.len, // the question itself
            .status = @intFromBool(!open and app.phase == .running and (tools.len == 0 or (app.retry != null and !crowded))),
```

with

```zig
            .tools = if (open) 0 else turn_stats.toolRowsWanted(tools, now, w, max_rows), // the question itself
            // LA R4: always while a turn runs; only a stuck turn with tools in few rows leaves the room to the notice.
            .status = @intFromBool(!open and app.phase == .running and app.turn != null and !(crowded and tools.len > 0)),
```

and replace

```zig
        try rows.appendSlice(arena, tools[0..h.tools]);
        if (h.status > 0) try rows.append(arena, try progress(arena, app.retry orelse switch (app.doing) {
            .waiting => "waiting for the model",
            .thinking => "thinking",
            .writing => "writing",
            .compacting => "compacting…",
        }, app.since, now, w));
```

with

```zig
        if (h.status > 0) try rows.append(arena, try turn_stats.statusRow(arena, &app.turn.?, app.retry orelse switch (app.doing) {
            .waiting => "waiting for the model",
            .thinking => "thinking",
            .writing => "writing",
            .compacting => "compacting…",
        }, now, w));
        // LA R5, R6: under the status row.
        try rows.appendSlice(arena, try turn_stats.toolRows(arena, tools, now, w, max_rows, h.tools));
```

In `App.nextChange`, replace

```zig
            at = @min(at orelse std.math.maxInt(i64), nextSecond(app.since, now));
```

with

```zig
            at = @min(at orelse std.math.maxInt(i64), nextSecond(app.since, now));
            // LA R4: the turn's seconds, once a second as the others.
            if (app.turn) |turn| at = @min(at.?, nextSecond(turn.since, now));
```

At the end of `src/ui/app.zig`, remove `fn progress` (no caller is left):

```zig
/// `label` and the whole seconds since `since`; the seconds are never cut off.
fn progress(arena: std.mem.Allocator, label: []const u8, since: i64, now: i64, width: usize) !Row {
    const time = try std.fmt.allocPrint(arena, "  {d} s", .{@divFloor(@max(now - since, 0), 1000)});
    const left = try picker.cut(arena, &.{ .{ .text = "• ", .style = .{ .fg = .cyan } }, .{ .text = label, .style = faint } }, width - time.len);
    return picker.cut(arena, try std.mem.concat(arena, Span, &.{ left.spans, &.{.{ .text = time, .style = faint }} }), width);
}
```

- [ ] **Step 8: Run the tests to verify they pass**

Run: `zig build test -Dtest-filter="LA R" --summary failures`
Expected: PASS.
Run: `zig build test -Dtest-filter="R21: progress" --summary failures`, then `-Dtest-filter="R8: pieces"`, `-Dtest-filter="R11:"`, `-Dtest-filter="M3b R24"`, `-Dtest-filter="R2, R21: /compact"`, `-Dtest-filter="R6: parts shrink"`, `-Dtest-filter="out of memory at any point"`
Expected: PASS each (the stuck-turn notice still shows at 20×6 and 40×7; `M3b R24` finds `• task  Find auth · explore  2 s\n    ✓ grep  login\n` inside the indented row).
Run: `wc -l src/ui/app.zig src/ui/turn_stats.zig src/ui/app_test.zig`
Expected: `src/ui/app.zig` under 1,365; none over 1,500.

- [ ] **Step 9: Run `task ci` and commit**

Run: `timeout 2400 task ci`
Expected: exit 0. (e2e checks `waiting for the model`, `• read  a.txt`, `• shell` and `idle`'s `• ` still match: the rows still hold them.)

```bash
git add src/ui/turn_stats.zig src/ui/ui.zig src/ui/app.zig src/ui/app_test.zig src/ui/view.zig
git commit -m "feat(ui): one status row with the turn's time and tokens; running tools under it, two rows each (LA R4-R6)

Claude-Session: https://claude.ai/code/session_013kg9L3isTJdk8x68gw6yuv"
```

---

### Task 6: The turn's counts, its last line, and the docs

**Implements:** R7, R8, R9

**Files:**
- Modify: `src/ui/turn_stats.zig` — imports; new `max_paths`; `Turn` (new fields, `deinit`, `usage`, new `toolEnded`, `addPath`); new `End`, `endOf`, `doneLine`, `fn changesFiles`; new tests
- Modify: `src/ui/app.zig` — `App.report`, the `.tool_end` branch; `App.turnEnded` (the `app.endTurn();` that Task 5 put there); new `fn closeTurn` (after `fn endTurn`)
- Modify: `src/ui/app_test.zig` — test "R21: progress counts whole seconds; a reply that starts over says so" (its transcript); a new test
- Modify: `tests/e2e/ui.zig` — a new test at the end
- Modify: `docs/ui.md` — a new section `## While a turn runs` before `## Project hooks`
- Modify: `src/cli/help.zig` — a new docs test
- Test: `src/ui/turn_stats.zig`, `src/ui/app_test.zig`, `tests/e2e/ui.zig`, `src/cli/help.zig`

**Interfaces:**
- Consumes:
  - from Task 5: `turn_stats.Turn{ gpa, since, tokens }`, `Turn.start`, `Turn.deinit`, `Turn.usage(t: *Turn, model_ref: []const u8, u: chat.Usage) void`, `turn_stats.duration(arena: std.mem.Allocator, ms: i64) ![]const u8`, `App.turn: ?turn_stats.Turn`, `fn endTurn(app: *App) void`;
  - from Task 1: `cards.Finished.change: ?tools.Change` with `tools.Change = struct { added: u32 = 0, removed: u32 = 0, paths: []const []const u8 = &.{} }` (at most 64 paths; over the diff budget `added`/`removed` are 0 and the paths are there); `cards.Finished.summary`;
  - `gateway.prices.cost(model_ref: []const u8, u: chat.Usage) ?u64` (10⁻¹² dollars; null without a price), as `runtime.Ledger.add` uses it (`src/gateway/prices.zig`; `anthropic/claude-sonnet-5-5`: input 2,000,000, output 10,000,000 micro-dollars per million);
  - `footer.money(arena: std.mem.Allocator, pico: u64) ![]const u8` (`4e10` → `"$0.0400"`), `footer.tokens(arena, n: u64) ![]const u8`;
  - `bridge.Outcome = union(enum) { status: agent.TurnResult.Status, err: anyerror }`, `TurnResult.Status = enum { done, cancelled, failed, denied_noninteractive, blocked }` (`src/agent/loop.zig`);
  - `bridge.ToolEnd = struct { id: []const u8, card: cards.Finished, handle: ?[]const u8 }`;
  - `App.note(app: *App, text: []const u8, s: style.Style) !void` (wraps and sanitises; copies), `faint: style.Style = .{ .fg = .gray }` (`src/ui/app.zig`);
  - e2e: `H.Project.init(script_jsonl: []const u8) !*Project`, `Project.writeFile(p, rel, data) !void`, `Project.readFile(p, rel) ![]u8`, `Term.startSized(p: *H.Project, args: []const []const u8, cols: u16, rows: u16) !*Term`, `Term.send`, `Term.see` (the screen), `Term.count(text, n) !void` (scrollback and screen), `quit(t: *Term) !void` (`tests/e2e/ui.zig`); fake steps `{"sleep_ms", "usage", "tool_calls", "text"}` (`src/gateway/fake.zig` `Step`).
- Produces (`src/ui/turn_stats.zig`):
  - `pub const max_paths = 4096;`
  - `Turn` gains `tools: u32 = 0`, `paths: std.StringHashMapUnmanaged(void) = .empty` (keys owned by `gpa`), `more_paths: u32 = 0`, `added: u64 = 0`, `removed: u64 = 0`, `cost: u64 = 0` (10⁻¹² dollars), `unpriced: bool = false`;
  - `pub fn toolEnded(t: *Turn, f: cards.Finished) !void`;
  - `Turn.usage(t: *Turn, model_ref: []const u8, u: chat.Usage) void` now adds `gateway.prices.cost(model_ref, u)` or sets `unpriced`;
  - `pub const End = enum { done, stopped, failed };`, `pub fn endOf(o: bridge.Outcome) End`;
  - `pub fn doneLine(arena: std.mem.Allocator, t: *const Turn, end: End, now: i64) !?[]const u8` — null when `t.tools == 0`;
  - `fn closeTurn(app: *App, o: bridge.Outcome, now: i64) !void` in `App`.

- [ ] **Step 1: Write the failing `turn_stats` tests**

Append to `src/ui/turn_stats.zig`:

```zig
fn finished(name: []const u8, status: chat.ToolStatus, change: @FieldType(cards.Finished, "change")) cards.Finished {
    return .{ .name = name, .arg = "", .status = status, .elapsed_ms = 1, .content = "", .change = change };
}

test "LA R7, R8: the line at the end, with each part only when it has something" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var t = Turn.start(std.testing.allocator, 0);
    defer t.deinit();
    // No tool: no line.
    t.usage("fake/m", .{ .input_tokens = 10 });
    try std.testing.expectEqual(null, try doneLine(a, &t, .done, 5_000));

    var one = Turn.start(std.testing.allocator, 0);
    defer one.deinit();
    try one.toolEnded(finished("shell", .ok, null));
    try std.testing.expectEqualStrings("done in 5 s · 1 tool", (try doneLine(a, &one, .done, 5_000)).?);
    // An all-zero report (the provider reported none): no tokens part, and no cost either.
    one.usage("anthropic/claude-sonnet-5-5", .{});
    try std.testing.expectEqualStrings("done in 5 s · 1 tool", (try doneLine(a, &one, .done, 5_000)).?);
    try one.toolEnded(finished("write", .ok, .{ .added = 3, .paths = &.{"new.zig"} }));
    try std.testing.expectEqualStrings("done in 5 s · 2 tools · 1 file changed +3 \u{2212}0", (try doneLine(a, &one, .done, 5_000)).?);

    var all = Turn.start(std.testing.allocator, 0);
    defer all.deinit();
    try all.toolEnded(finished("edit", .ok, .{ .added = 10, .removed = 2, .paths = &.{"src/a.zig"} }));
    try all.toolEnded(finished("edit", .ok, .{ .added = 4, .removed = 1, .paths = &.{"src/a.zig"} }));
    try all.toolEnded(finished("write", .ok, .{ .added = 3, .paths = &.{"src/b.zig"} }));
    // Counted as tools, not as changes: a failed edit, a tool that writes no files, a task.
    try all.toolEnded(finished("edit", .failed, .{ .added = 99, .removed = 99, .paths = &.{"src/c.zig"} }));
    try all.toolEnded(finished("mcp_x", .ok, .{ .added = 99, .removed = 99, .paths = &.{"src/d.zig"} }));
    try all.toolEnded(finished("task", .ok, null));
    try std.testing.expectEqualStrings("done in 1m 12s · 6 tools · 2 files changed +17 \u{2212}3", (try doneLine(a, &all, .done, 72_000)).?);
    all.usage("anthropic/claude-sonnet-5-5", .{ .input_tokens = 10_000, .output_tokens = 2_000 });
    const line = "6 tools · 2 files changed +17 \u{2212}3 · 12.0k tokens · $0.0400";
    try std.testing.expectEqualStrings("done in 1m 12s · " ++ line, (try doneLine(a, &all, .done, 72_000)).?);
    try std.testing.expectEqualStrings("stopped after 3 s · " ++ line, (try doneLine(a, &all, .stopped, 3_000)).?);
    try std.testing.expectEqualStrings("failed after 1h 02m · " ++ line, (try doneLine(a, &all, .failed, 3_725_000)).?);
    // A report without a price, such as a compaction's by another model: the tokens stay, the cost goes.
    all.usage("fake/small", .{ .input_tokens = 900, .output_tokens = 100 });
    try std.testing.expectEqualStrings("done in 1m 12s · 6 tools · 2 files changed +17 \u{2212}3 · 13.0k tokens", (try doneLine(a, &all, .done, 72_000)).?);
    try std.testing.expect(all.unpriced);
}

test "LA R8: at most 4096 paths are kept; more are counted, not named" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var t = Turn.start(std.testing.allocator, 0);
    defer t.deinit();
    const paths = try a.alloc([]const u8, max_paths + 2);
    for (paths, 0..) |*p, i| p.* = try std.fmt.allocPrint(a, "f{d}", .{i});
    try t.toolEnded(finished("apply_patch", .ok, .{ .added = 1, .paths = paths }));
    // A path that is kept is not counted again.
    try t.toolEnded(finished("edit", .ok, .{ .added = 1, .paths = paths[0..1] }));
    try std.testing.expectEqual(@as(u32, max_paths), t.paths.count());
    try std.testing.expectEqual(@as(u32, 2), t.more_paths);
    try std.testing.expectEqualStrings("done in 0 s · 2 tools · 4098 files changed +2 \u{2212}0", (try doneLine(a, &t, .done, 0)).?);
}

test "LA R8: out of memory while paths are added leaks nothing" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(gpa: std.mem.Allocator) !void {
            var t = Turn.start(gpa, 0);
            defer t.deinit();
            try t.toolEnded(finished("apply_patch", .ok, .{ .added = 2, .paths = &.{ "a", "b", "a" } }));
            try std.testing.expectEqual(@as(u32, 2), t.paths.count());
        }
    }.run, .{});
}

test "LA R7: how the turn ended names its line" {
    try std.testing.expectEqual(End.done, endOf(.{ .status = .done }));
    try std.testing.expectEqual(End.stopped, endOf(.{ .status = .cancelled }));
    for ([_]bridge.Outcome{ .{ .status = .failed }, .{ .status = .blocked }, .{ .status = .denied_noninteractive }, .{ .err = error.OutOfMemory } }) |o|
        try std.testing.expectEqual(End.failed, endOf(o));
}
```

- [ ] **Step 2: Run them to verify they fail**

Run: `zig build test -Dtest-filter="LA R" --summary failures`
Expected: FAIL to compile in `src/ui/turn_stats.zig`: `use of undeclared identifier 'cards'` (then `no member named 'toolEnded'`, `'doneLine'`, `'max_paths'`, `'End'`, `'endOf'`, `'bridge'`).

- [ ] **Step 3: Count the turn and write its line**

In `src/ui/turn_stats.zig`, replace the module comment

```zig
//! LA: the turn that runs, for the live region. Its time and tokens make the status row (R4); the
//! running tools get their rows here (R5, R6). No I/O; rows live in the caller's arena.
```

with

```zig
//! LA: the turn that runs. Its time and tokens make the status row (R4); the running tools get
//! their rows here (R5, R6); what it did makes its last line (R7, R8). No I/O; rows and text live
//! in the caller's arena.
```

after `const footer = @import("footer.zig");` add

```zig
const gateway = @import("../gateway/gateway.zig");
const bridge = @import("bridge.zig");
const cards = @import("cards.zig");
```

after `pub const min_wide_rows = 10;` add

```zig
/// R8: changed paths that the turn names; more are counted in `more_paths`.
pub const max_paths = 4096;
```

In `Turn`, replace

```zig
    /// Input plus output tokens of the turn's usage reports, a compaction's too (R4, R8). While
    /// 0 the status row has no tokens part: a provider that reports none sends zeros.
    tokens: u64 = 0,

    pub fn start(gpa: std.mem.Allocator, now: i64) Turn {
        return .{ .gpa = gpa, .since = now };
    }

    pub fn deinit(t: *Turn) void {
        t.* = undefined;
    }

    /// One `usage` item of the turn; `model_ref` is the model it was for.
    pub fn usage(t: *Turn, model_ref: []const u8, u: chat.Usage) void {
        _ = model_ref; // the cost comes with LA R8
        t.tokens +|= u.input_tokens +| u.output_tokens;
    }
};
```

with

```zig
    /// Input plus output tokens of the turn's usage reports, a compaction's too (R4, R8). While
    /// 0 the status row and the last line have no tokens part, and the last line no cost.
    tokens: u64 = 0,
    /// R8: finished calls; a task is one, its children are not added.
    tools: u32 = 0,
    /// R8: the distinct paths that `ok` edits, writes and patches changed; keys owned by `gpa`.
    /// At most `max_paths`; a path past them is counted in `more_paths` each time it comes.
    paths: std.StringHashMapUnmanaged(void) = .empty,
    more_paths: u32 = 0,
    added: u64 = 0,
    removed: u64 = 0,
    /// 10^-12 dollars, from `gateway.prices.cost` as `runtime.Ledger.add` has it.
    cost: u64 = 0,
    /// A report had no price: the last line leaves the cost out.
    unpriced: bool = false,

    pub fn start(gpa: std.mem.Allocator, now: i64) Turn {
        return .{ .gpa = gpa, .since = now };
    }

    pub fn deinit(t: *Turn) void {
        var it = t.paths.keyIterator();
        while (it.next()) |k| t.gpa.free(k.*);
        t.paths.deinit(t.gpa);
        t.* = undefined;
    }

    /// One `usage` item of the turn; `model_ref` is the model it was for.
    pub fn usage(t: *Turn, model_ref: []const u8, u: chat.Usage) void {
        t.tokens +|= u.input_tokens +| u.output_tokens;
        if (gateway.prices.cost(model_ref, u)) |c| t.cost +|= c else t.unpriced = true;
    }

    /// R8: one finished call. An `ok` edit, write or patch adds its paths and its lines; the
    /// summary text is never read.
    pub fn toolEnded(t: *Turn, f: cards.Finished) !void {
        t.tools +|= 1;
        if (f.status != .ok or !changesFiles(f.name)) return;
        const c = f.change orelse return;
        t.added +|= c.added;
        t.removed +|= c.removed;
        for (c.paths) |p| try t.addPath(p);
    }

    fn addPath(t: *Turn, p: []const u8) !void {
        if (t.paths.contains(p)) return;
        if (t.paths.count() >= max_paths) {
            t.more_paths +|= 1;
            return;
        }
        try t.paths.ensureUnusedCapacity(t.gpa, 1);
        t.paths.putAssumeCapacityNoClobber(try t.gpa.dupe(u8, p), {});
    }
};

/// R8: the tools whose `ok` calls change files.
fn changesFiles(name: []const u8) bool {
    for ([_][]const u8{ "edit", "write", "apply_patch" }) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

/// R7: how the line starts.
pub const End = enum { done, stopped, failed };

pub fn endOf(o: bridge.Outcome) End {
    return switch (o) {
        .status => |s| switch (s) {
            .done => .done,
            .cancelled => .stopped,
            .failed, .denied_noninteractive, .blocked => .failed,
        },
        .err => .failed,
    };
}

/// R7: `done in 1m 12s · 3 tools · 2 files changed +12 −3 · 4.5k tokens · $0.0400`; a part
/// with nothing to count is left out, the cost also when a report had no price. Null for a turn
/// that ran no tool.
pub fn doneLine(arena: std.mem.Allocator, t: *const Turn, end: End, now: i64) !?[]const u8 {
    if (t.tools == 0) return null;
    var out: std.ArrayList(u8) = .empty;
    const lead = switch (end) {
        .done => "done in",
        .stopped => "stopped after",
        .failed => "failed after",
    };
    try out.print(arena, "{s} {s} · {d} {s}", .{ lead, try duration(arena, now - t.since), t.tools, if (t.tools == 1) "tool" else "tools" });
    const files = t.paths.count() +| t.more_paths;
    if (files > 0) try out.print(arena, " · {d} {s} +{d} \u{2212}{d}", .{ files, if (files == 1) "file changed" else "files changed", t.added, t.removed });
    if (t.tokens > 0) {
        try out.print(arena, " · {s} tokens", .{try footer.tokens(arena, t.tokens)});
        if (!t.unpriced) try out.print(arena, " · {s}", .{try footer.money(arena, t.cost)});
    }
    return out.items;
}
```

(The names `tools`, `paths` and `cost` are fields, so they do not clash with anything; the functions' parameters are called `running`, not `tools`.)

- [ ] **Step 4: Run the tests to verify they pass**

Run: `zig build test -Dtest-filter="LA R" --summary failures`
Expected: PASS.

- [ ] **Step 5: Write the failing `App` tests**

In `src/ui/app_test.zig`, test "R21: progress counts whole seconds; a reply that starts over says so", replace

```zig
    try std.testing.expectEqualStrings("> go\n\nFirst block.\n\nthe reply starts over\n\nAll of it.\n\n✓ shell  sleep 9  (3.0 s)\n\nerror: no more\n", h.transcript.items);
```

with

```zig
    // LA R7: the turn ran a tool, so its last line says how long it took and how it ended.
    try std.testing.expectEqualStrings("> go\n\nFirst block.\n\nthe reply starts over\n\nAll of it.\n\n✓ shell  sleep 9  (3.0 s)\n\nerror: no more\nfailed after 4 s · 1 tool\n", h.transcript.items);
```

Append to `src/ui/app_test.zig`:

```zig
test "LA R7, R8: a turn with tools ends with one dim line: a task as one, two files, a compaction's tokens; without tools, none" {
    var h = Harness.init();
    defer h.deinit();
    // Wide enough for the line in one row.
    h.app.size = .{ .cols = 100, .rows = 20 };
    try h.app.loaded("fake/m", h.now);
    // No tool: no line, also when the turn is stopped.
    try h.typed("one\r");
    try h.sent("one");
    try h.text("Hi.");
    try h.event(.{ .usage = .{ .record = .{ .input_tokens = 100, .output_tokens = 5 }, .context_tokens = 105 } });
    try h.app.turnEnded(.{ .status = .done }, h.now);
    try h.typed("two\r");
    try h.sent("two");
    try h.app.turnEnded(.{ .status = .cancelled }, h.now);
    _ = try h.screen();
    try std.testing.expect(std.mem.indexOf(u8, h.transcript.items, "done in") == null);
    try std.testing.expect(std.mem.indexOf(u8, h.transcript.items, "stopped after") == null);

    try h.typed("three\r");
    try h.sent("three");
    try h.event(.{ .tool_start = .{ .id = "t1", .name = "task", .arg = "Find · explore" } });
    try h.event(.{ .child = .{ .task_id = "t1", .line = "✓ edit  x.zig" } });
    try h.event(.{ .tool_end = .{ .id = "t1", .handle = null, .card = .{ .name = "task", .arg = "Find · explore", .status = .ok, .elapsed_ms = 5, .content = "task_id: 0123456789abcdef0123\nagent: explore\nstatus: done\n\nDone." } } });
    try h.event(.{ .tool_end = .{ .id = "e1", .handle = null, .card = .{ .name = "edit", .arg = "a.zig", .status = .ok, .elapsed_ms = 1, .content = "", .summary = "+2 \u{2212}1", .change = .{ .added = 2, .removed = 1, .paths = &.{"a.zig"} } } } });
    try h.event(.{ .tool_end = .{ .id = "e2", .handle = null, .card = .{ .name = "edit", .arg = "a.zig", .status = .ok, .elapsed_ms = 1, .content = "", .summary = "+1 \u{2212}0", .change = .{ .added = 1, .paths = &.{"a.zig"} } } } });
    try h.event(.{ .tool_end = .{ .id = "w1", .handle = null, .card = .{ .name = "write", .arg = "b.zig", .status = .ok, .elapsed_ms = 1, .content = "", .summary = "new, +3", .change = .{ .added = 3, .paths = &.{"b.zig"} } } } });
    try h.event(.{ .tool_end = .{ .id = "e3", .handle = null, .card = .{ .name = "edit", .arg = "c.zig", .status = .failed, .elapsed_ms = 1, .content = "no match", .change = .{ .added = 9, .removed = 9, .paths = &.{"c.zig"} } } } });
    // A compaction in the turn: its usage counts.
    try h.event(.compacting);
    try h.event(.{ .usage = .{ .record = .{ .input_tokens = 2_000, .output_tokens = 100 }, .context_tokens = 0, .model = "fake/small" } });
    try h.event(.{ .compacted = .{ .before = 2_000, .after = 500, .model = "fake/small", .fallback = null } });
    try h.event(.{ .usage = .{ .record = .{ .input_tokens = 900, .output_tokens = 100 }, .context_tokens = 1_000 } });
    h.now += 12_000;
    try h.app.turnEnded(.{ .status = .done }, h.now);
    // Dim, as cx's other lines about a turn.
    const last = h.app.finished.items[h.app.finished.items.len - 1];
    try std.testing.expect(last.spans[0].style.fg == .gray);
    _ = try h.screen();
    try std.testing.expect(std.mem.endsWith(u8, h.transcript.items, "\ndone in 12 s · 5 tools · 2 files changed +6 \u{2212}1 · 3.1k tokens\n"));
    try std.testing.expect(h.app.turn == null);
}
```

- [ ] **Step 6: Run them to verify they fail**

Run: `zig build test -Dtest-filter="LA R7, R8: a turn with tools" --summary failures`
Expected: FAIL: `error.TestUnexpectedResult` at the `endsWith` (no line is written yet).
Run: `zig build test -Dtest-filter="R21: progress" --summary failures`
Expected: FAIL: the transcript ends `error: no more\n`, without `failed after 4 s · 1 tool\n`.

- [ ] **Step 7: Count in `App` and write the line**

In `src/ui/app.zig` `App.report`, the `.tool_end` branch, replace

```zig
                if (app.tools.items.len == 0) app.working(.waiting, now);
                const is_task = std.mem.eql(u8, t.card.name, "task");
```

with

```zig
                if (app.tools.items.len == 0) app.working(.waiting, now);
                // LA R8: every finished call; a task's children come as `.child`, not here.
                if (app.turn) |*turn| try turn.toolEnded(t.card);
                const is_task = std.mem.eql(u8, t.card.name, "task");
```

In `App.turnEnded`, replace

```zig
        try app.endReply();
        app.endTurn();
        app.clearTools();
```

with

```zig
        try app.endReply();
        try app.closeTurn(o, now);
        app.clearTools();
```

After `fn endTurn` add:

```zig
    /// LA R7: after the turn's last output, one dim line when it ran a tool; the turn is over
    /// either way. Before the queued message starts the next turn, and before cx's own
    /// `cancelled` or error line.
    fn closeTurn(app: *App, o: bridge.Outcome, now: i64) !void {
        var turn = app.turn orelse return;
        app.turn = null;
        defer turn.deinit();
        var arena = std.heap.ArenaAllocator.init(app.gpa);
        defer arena.deinit();
        if (try turn_stats.doneLine(arena.allocator(), &turn, turn_stats.endOf(o), now)) |text| try app.note(text, faint);
    }
```

- [ ] **Step 8: Run the tests to verify they pass**

Run: `zig build test -Dtest-filter="LA R" --summary failures`
Expected: PASS.
Run: `zig build test -Dtest-filter="R21: progress" --summary failures`, then `-Dtest-filter="M3b R24"`, `-Dtest-filter="out of memory at any point"`, `-Dtest-filter="R3, R10, R29"`
Expected: PASS each.
Run: `wc -l src/ui/app.zig src/ui/turn_stats.zig src/ui/app_test.zig`
Expected: `src/ui/app.zig` under 1,380; none over 1,500.

- [ ] **Step 9: Write the e2e test**

Append to `tests/e2e/ui.zig`:

```zig
test "LA: a turn with a shell command and an edit shows the counts and the done line" {
    const read = "{\"sleep_ms\":1000,\"usage\":{\"input_tokens\":1000,\"output_tokens\":200},\"tool_calls\":[{\"name\":\"read\",\"args\":{\"path\":\"a.txt\"}}]}\n";
    const shell = "{\"sleep_ms\":1500,\"tool_calls\":[{\"name\":\"shell\",\"args\":{\"command\":\"ls\"}}]}\n";
    const edit = "{\"tool_calls\":[{\"name\":\"edit\",\"args\":{\"path\":\"a.txt\",\"old_string\":\"two\",\"new_string\":\"2\"}}]}\n";
    const p = try H.Project.init(read ++ shell ++ edit ++ "{\"text\":\"Finished.\",\"usage\":{\"input_tokens\":1500,\"output_tokens\":300}}\n");
    defer p.deinit();
    try p.writeFile("a.txt", "one\ntwo\nthree\n");
    // `auto`: reading, `ls` and an edit in the project run without a question.
    const t = try Term.startSized(p, &.{ "--mode", "auto" }, 100, 40);
    defer t.deinit();
    try t.see("fake/m · build · auto");
    try t.send("go\r");
    // LA R4: the turn's time; its tokens once the first step has reported them (the footer has
    // `% · 1.2k tokens`, so `s · ` is the status row's).
    try t.see("• waiting for the model · ");
    try t.see("s · 1.2k tokens");
    try t.see("Finished.");
    // LA R3: each card's summary between its argument and its time.
    try t.see("✓ read  a.txt  3 lines  (");
    try t.see("✓ shell  ls  exit 0  (");
    try t.see("✓ edit  a.txt  +1 \u{2212}1  (");
    // LA R7, R8: three tools, one file, both steps' tokens; fake/m has no price, so no cost.
    try t.see("done in ");
    try t.see(" · 3 tools · 1 file changed +1 \u{2212}1 · 3.0k tokens");
    try t.count("done in ", 1);
    try std.testing.expectEqualStrings("one\n2\nthree\n", try p.readFile("a.txt"));
    try quit(t);
}
```

Run: `zig build && CX_BIN=$PWD/zig-out/bin/cx zig build e2e -Dtest-filter="LA: a turn"`
Expected: PASS. (Noise in the log: "the session log has 1 times, not 2" / "want 2 times: Finished." and a "failed command" line come from `tests/e2e/term.zig`'s negative self-tests.)
Run: `wc -l tests/e2e/ui.zig`
Expected: under 1,150.

- [ ] **Step 10: Write the failing docs test**

Append to `src/cli/help.zig`:

```zig
test "LA R9: docs/ui.md describes the status row, the running tools, the card summary and the turn's last line" {
    const gpa = std.testing.allocator;
    const doc = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "docs/ui.md", gpa, .limited(1 << 20));
    defer gpa.free(doc);
    for ([_][]const u8{
        "## While a turn runs",
        "`• thinking · 1m 12s · 4.5k tokens`",
        "continues on a second row that starts with `↳`",
        "the last row says `+ 2 more running`",
        "`✓ edit  src/foo.zig  +42 −7  (12 ms)`",
        "`done in 1m 12s · 3 tools · 2 files changed +12 −3 · 4.5k tokens · $0.0400`",
    }) |want| {
        errdefer std.debug.print("docs/ui.md does not say: {s}\n", .{want});
        try std.testing.expect(std.mem.indexOf(u8, doc, want) != null);
    }
}
```

Run: `zig build test -Dtest-filter="LA R9" --summary failures`
Expected: FAIL: `docs/ui.md does not say: ## While a turn runs`.

- [ ] **Step 11: Write the docs**

In `docs/ui.md`, after the paragraph

```markdown
Costs are estimates from list prices that are part of cx. Models without a price, and subscriptions, show tokens only.
```

and before `## Project hooks`, add:

```markdown
## While a turn runs

The row above the composer says what the turn does and how long it has run: `• thinking · 1m 12s · 4.5k tokens`. What it does is `waiting for the model`, `thinking`, `writing`, `compacting…`, or when and why the request is tried again. The time counts from the start of the turn, also while cx compacts or tries again: seconds under a minute (`12 s`), then minutes (`1m 12s`), then hours (`1h 02m`). The tokens are the input and output tokens of the turn's model requests, a compaction's too; they show once there are some. While a permission prompt or a question is open, the prompt takes the place of this row and of the tools' rows, as before.

Each tool that runs has its row under it, with its own seconds: `  • shell  zig build test  3 s`. A command or path that does not fit continues on a second row that starts with `↳`, and what does not fit there ends in `…`. When the window has fewer than 10 rows for this, each tool gets one row. When the tools do not all fit, the last row says `+ 2 more running`. The composer and the footer keep their rows.

When a call ends, its card says how it went: `✓ edit  src/foo.zig  +42 −7  (12 ms)`. The summary between the path or command and the time is cx's own, made only from numbers: the lines that `edit`, `write` (`new, +12` for a new file) and `apply_patch` (`2 files +12 −3`) added and removed, the lines that `read` returned (`120 lines`, `binary`, `empty`), the matches of `grep`, the files of `glob`, how a command ended (`exit 0`, `killed`, `timed out`, `job 2 started`), and the status and size of a `web_fetch` (`200 · 34 KB`). A call that failed, was denied or was stopped has none, and neither do MCP tools, `todo`, `question`, `skill` and `task`. The summary is not sent to the model and not written to the session. In a narrow window the path or command is cut first, then the summary.

A turn that ran a tool ends with one grey line: `done in 1m 12s · 3 tools · 2 files changed +12 −3 · 4.5k tokens · $0.0400`. A stopped turn says `stopped after`, a failed one `failed after`. A part with nothing to count is left out, and so is the cost when one of the turn's models has no price. A `task` counts as one tool. The files are the distinct files that edits, writes and patches changed, with the lines they added and removed.
```

Run: `zig build test -Dtest-filter="LA R9" --summary failures`
Expected: PASS.

- [ ] **Step 12: Run `task ci` and commit**

Run: `timeout 2400 task ci`
Expected: exit 0.

```bash
git add src/ui/turn_stats.zig src/ui/app.zig src/ui/app_test.zig tests/e2e/ui.zig docs/ui.md src/cli/help.zig
git commit -m "feat(ui): a turn that ran tools ends with one line of its time, tools, changed files, tokens and cost (LA R7-R9)

Claude-Session: https://claude.ai/code/session_013kg9L3isTJdk8x68gw6yuv"
```
